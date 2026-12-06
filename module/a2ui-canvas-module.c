/* a2ui-canvas-module.c --- Cairo and Pango painter for a2ui's canvas renderer -*- c-file-style: "gnu" -*- */

/* Copyright (C) 2026 Chaz Straney

   Author: Chaz Straney <chaz.straney@gmail.com>
   URL: https://github.com/chazu/a2ui.el
   SPDX-License-Identifier: GPL-3.0-or-later

   This file is not part of GNU Emacs.

   This program is free software; you can redistribute it and/or modify
   it under the terms of the GNU General Public License as published by
   the Free Software Foundation, either version 3 of the License, or
   (at your option) any later version.

   This program is distributed in the hope that it will be useful,
   but WITHOUT ANY WARRANTY; without even the implied warranty of
   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
   GNU General Public License for more details.

   You should have received a copy of the GNU General Public License
   along with this program.  If not, see <https://www.gnu.org/licenses/>.  */

/* An Emacs dynamic module that measures text with Pango and paints a
   draw list with Cairo, for the canvas renderer of
   docs/canvas-renderer.md (sections 3 and 10).  Lisp owns the scene,
   the layout, focus and input; this module keeps no scene.

   A draw list is a vector of op vectors.  Coordinates and sizes are
   logical pixels, and the module multiplies them by SCALE.  Colours
   are ARGB fixnums (#xAARRGGBB): an alpha byte of 0 is transparent.

     [rect X Y W H FILL]
     [rrect X Y W H RADIUS FILL STROKE LINE-WIDTH]  FILL, STROKE: or nil
     [line X1 Y1 X2 Y2 COLOUR LINE-WIDTH]
     [path CMDS FILL STROKE LINE-WIDTH]   CMDS: [M x y L x y C x1 y1 x2 y2 x y Z]
     [text X Y WIDTH FONT COLOUR STRING ANGLE]  WIDTH 0: no wrapping
     [rich X Y WIDTH FONT COLOUR STRING SPANS]
     [marks KIND COLOUR SIZE COORDS STROKE LINE-WIDTH]
     [gradient X Y W H STOPS X1 Y1 X2 Y2]
     [image X Y W H HANDLE RADIUS]
     [svg X Y W H HANDLE]
     [clip X Y W H]  [unclip]
     [translate DX DY]  [untranslate]

   A text's ANGLE, when given and not nil, turns the text by that many
   degrees about X Y, clockwise on screen.  A rich op has no ANGLE.
   `marks' paints many marks as one path: KIND `dot' is a circle of radius SIZE at each X Y pair
   of the vector COORDS, and KIND `bar' a rect at each X Y W H quad
   (SIZE is not used).  COLOUR fills them; STROKE and LINE-WIDTH, both
   optional, stroke them.  Marks that overlap are filled once.
   `gradient' fills its rect with a linear gradient.  STOPS is a
   vector of OFFSET COLOUR pairs, OFFSET from 0 to 1.  X1 Y1 X2 Y2,
   optional and 0 0 1 0 by default (left to right), give the ends of
   the gradient as fractions of the rect.  `image' paints HANDLE
   scaled to its rect, with corners of RADIUS.  HANDLE is a decoded
   image from `a2ui-canvas-image', scaled smoothly, or a buffer from
   `a2ui-canvas-buffer', scaled by nearest neighbour.  `svg' paints HANDLE, from
   `a2ui-canvas-svg', fitted to its rect; it needs a module built with
   librsvg (A2UI_HAVE_RSVG).

   A rich op is a text op with styled runs.  SPANS is a vector of
   [START END ATTRS], where START and END are character indices into
   STRING, and ATTRS is a plist with any of these keys:

     :colour ARGB          the text's colour
     :background ARGB      the colour behind the text
     :weight SYMBOL        an Emacs face weight, such as bold or light
     :slant SYMBOL         italic, oblique (reverse- forms too) or normal
     :underline t-or-ARGB  a single underline, in the colour if given
     :strike-through t-or-ARGB
     :family STRING        a font family
     :scale NUMBER         the size against FONT's size
     :link ID              ignored here: Lisp maps clicks to it

   Later spans win where spans overlap.  Other keys are ignored.

   Clips and translations nest: each unclip or untranslate closes the
   innermost open clip or translate, and it must be of its own kind.
   FONT is a Pango font description string, such as "Sans Bold 13px".

   A target is a canvas image spec (Emacs 32 and later, through
   env->canvas_data) or a buffer from `a2ui-canvas-buffer'.  The
   module fetches a canvas's pixels again on every call and never
   keeps the pointer, because a resize frees it.  Every call that
   writes checks the size it is given against the target's size.

   Cairo's ARGB32 format is premultiplied and native-endian, the
   format of the canvas pixels, so the module paints in place.

   `a2ui-canvas-image' decodes the bytes of an image into a handle,
   a user pointer whose finalizer frees the pixels.  Cairo decodes
   PNG.  When the module is built with -DA2UI_HAVE_PIXBUF and
   gdk-pixbuf, it decodes JPEG, GIF (the first frame), WebP and the
   other formats of gdk-pixbuf's loaders too.  An `image' op scales
   the image to fill its box, and rounds its corners by RADIUS.

   Build it with `make canvas-module' at the top of the repository, or
   with M-x a2ui-canvas-module-compile.  */

#include <emacs-module.h>

#include <cairo.h>
#include <pango/pangocairo.h>
#ifdef A2UI_HAVE_PIXBUF
# include <gdk-pixbuf/gdk-pixbuf.h>
#endif
#ifdef A2UI_HAVE_RSVG
# include <librsvg/rsvg.h>
#endif

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined EMACS_MAJOR_VERSION && EMACS_MAJOR_VERSION >= 32
# define A2UI_CANVAS 1
#else
# define A2UI_CANVAS 0
#endif

/* Bump with a2ui-canvas.el's `a2ui-canvas--module-version' whenever
   the Lisp interface changes.  */
#define A2UI_CANVAS_MODULE_VERSION 3

/* The largest side of a module buffer, in device pixels.  */
#define MAX_SIDE 32768

/* The most font descriptions kept; the cache is emptied when full.  */
#define MAX_FONTS 256

/* The most pixels of a decoded image.  */
#define MAX_IMAGE_PIXELS (8192 * 8192)

/* The deepest nesting of clips and translations in one draw list.  */
#define MAX_DEPTH 64

int plugin_is_GPL_compatible;

static emacs_value Qnil, Qt, Qerror, Qlist, Qvector, Qcar, Qcdr, Qcons,
  Qplist_get, Qsymbol_name, Qdata_width, Qdata_height, Quser_ptr, Qinteger,
  Qstring, Qrect, Qrrect, Qline, Qpath, Qtext, Qrich, Qclip, Qunclip,
  Qtranslate, Quntranslate, Qmarks, Qgradient, Qimage, Qsvg, Qdot, Qbar,
  QM, QL, QC, QZ,
  Kcolour, Kbackground, Kweight, Kslant, Kunderline, Kstrike_through,
  Kfamily, Kscale;

static PangoFontMap *fontmap;
static PangoContext *measure_context;
static GHashTable *fonts;

/* A module-owned pixel buffer.  */
typedef struct
{
  int width, height;
  uint32_t px[];
} buffer;

/* What a call paints into: its pixels, fetched for this call only.  */
typedef struct
{
  int width, height;
  uint32_t *px;
} target;

static void
buffer_free (void *p)
{
  free (p);
}

/* A decoded image is a Cairo ARGB32 image surface.  */
static void
image_free (void *p)
{
  cairo_surface_destroy (p);
}

#ifdef A2UI_HAVE_RSVG
/* An SVG handle is a user pointer to an RsvgHandle.  */
static void
svg_free (void *p)
{
  g_object_unref (p);
}
#endif

/* Errors and arguments.  */

static bool
pending (emacs_env *env)
{
  return env->non_local_exit_check (env) != emacs_funcall_exit_return;
}

static emacs_value
fail (emacs_env *env, const char *message)
{
  if (!pending (env))
    {
      emacs_value text = env->make_string (env, message, strlen (message));
      emacs_value data = env->funcall (env, Qlist, 1, &text);
      if (!pending (env))
        env->non_local_exit_signal (env, Qerror, data);
    }
  return Qnil;
}

static bool
get_int (emacs_env *env, emacs_value v, intmax_t *out)
{
  *out = env->extract_integer (env, v);
  return !pending (env);
}

/* A number, integer or float, as a double.  */
static bool
get_number (emacs_env *env, emacs_value v, double *out)
{
  if (env->eq (env, env->type_of (env, v), Qinteger))
    *out = (double) env->extract_integer (env, v);
  else
    *out = env->extract_float (env, v);
  if (pending (env))
    return false;
  if (!isfinite (*out))
    {
      fail (env, "Not a finite number");
      return false;
    }
  return true;
}

/* An ARGB colour, or none when V is nil and NONE is given.  */
static bool
get_colour (emacs_env *env, emacs_value v, uint32_t *out, bool *none)
{
  if (none)
    {
      *none = !env->is_not_nil (env, v);
      if (*none)
        return true;
    }
  intmax_t c;
  if (!get_int (env, v, &c))
    return false;
  *out = (uint32_t) c;
  return true;
}

/* STRING as a new NUL-terminated UTF-8 string, which the caller
   frees, or NULL with an error pending.  */
static char *
get_string (emacs_env *env, emacs_value v)
{
  ptrdiff_t n = 0;
  if (!env->copy_string_contents (env, v, NULL, &n))
    return NULL;
  char *s = malloc (n);
  if (!s)
    {
      fail (env, "Out of memory");
      return NULL;
    }
  if (!env->copy_string_contents (env, v, s, &n))
    {
      free (s);
      return NULL;
    }
  return s;
}

static emacs_value
make_vector (emacs_env *env, int n, emacs_value *items)
{
  return env->funcall (env, Qvector, n, items);
}

/* Targets.  */

static bool
canvas_supported (emacs_env *env)
{
#if A2UI_CANVAS
  return env->size >= (ptrdiff_t) sizeof (struct emacs_env_32);
#else
  (void) env;
  return false;
#endif
}

static bool
is_buffer (emacs_env *env, emacs_value v)
{
  return (env->eq (env, env->type_of (env, v), Quser_ptr)
          && env->get_user_finalizer (env, v) == buffer_free);
}

#ifdef A2UI_HAVE_RSVG
/* The RsvgHandle V holds, or NULL when V is no SVG handle.  */
static RsvgHandle *
svg_handle (emacs_env *env, emacs_value v)
{
  if (env->eq (env, env->type_of (env, v), Quser_ptr)
      && env->get_user_finalizer (env, v) == svg_free)
    return env->get_user_ptr (env, v);
  return NULL;
}
#endif

/* Resolve V to its pixels and size, for this call only.  */
static bool
resolve (emacs_env *env, emacs_value v, target *t)
{
  if (is_buffer (env, v))
    {
      buffer *b = env->get_user_ptr (env, v);
      if (pending (env))
        return false;
      t->width = b->width;
      t->height = b->height;
      t->px = b->px;
      return true;
    }
  if (pending (env))
    return false;
#if A2UI_CANVAS
  if (canvas_supported (env))
    {
      /* canvas_data makes the canvas, or resizes it, to the spec's
         size, so the size read afterwards is the pixel buffer's.  */
      uint32_t *px = env->canvas_data (env, v);
      if (pending (env))
        return false;
      if (!px)
        {
          fail (env, "Not a canvas, or not displayed yet");
          return false;
        }
      emacs_value plist = env->funcall (env, Qcdr, 1, &v);
      if (pending (env))
        return false;
      emacs_value wargs[2] = { plist, Qdata_width };
      emacs_value hargs[2] = { plist, Qdata_height };
      intmax_t w, h;
      if (!get_int (env, env->funcall (env, Qplist_get, 2, wargs), &w)
          || !get_int (env, env->funcall (env, Qplist_get, 2, hargs), &h))
        return false;
      if (w <= 0 || h <= 0 || w > MAX_SIDE || h > MAX_SIDE)
        {
          fail (env, "Canvas size out of range");
          return false;
        }
      t->width = w;
      t->height = h;
      t->px = px;
      return true;
    }
#endif
  fail (env, "Not an a2ui canvas target");
  return false;
}

/* Resolve V, and check that it is W by H device pixels.  */
static bool
resolve_sized (emacs_env *env, emacs_value v, emacs_value w, emacs_value h,
               target *t)
{
  intmax_t width, height;
  if (!get_int (env, w, &width) || !get_int (env, h, &height))
    return false;
  if (!resolve (env, v, t))
    return false;
  if (width != t->width || height != t->height)
    {
      fail (env, "Size does not match the target's size");
      return false;
    }
  return true;
}

static cairo_surface_t *
surface_of (target *t)
{
  return cairo_image_surface_create_for_data ((unsigned char *) t->px,
                                              CAIRO_FORMAT_ARGB32,
                                              t->width, t->height,
                                              t->width * 4);
}

/* Text.  */

/* The font description FONT names, kept in a cache.  */
static PangoFontDescription *
font_for (const char *font)
{
  PangoFontDescription *desc = g_hash_table_lookup (fonts, font);
  if (desc)
    return desc;
  if (g_hash_table_size (fonts) >= MAX_FONTS)
    g_hash_table_remove_all (fonts);
  desc = pango_font_description_from_string (font);
  g_hash_table_insert (fonts, g_strdup (font), desc);
  return desc;
}

/* Grey anti-aliasing (the subpixel order of the screen is unknown)
   and slight hinting.  Metrics are not hinted, so text measures the
   same at every scale.  */
static void
set_font_options (PangoContext *context)
{
  cairo_font_options_t *fo = cairo_font_options_create ();
  cairo_font_options_set_antialias (fo, CAIRO_ANTIALIAS_GRAY);
  cairo_font_options_set_hint_style (fo, CAIRO_HINT_STYLE_SLIGHT);
  cairo_font_options_set_hint_metrics (fo, CAIRO_HINT_METRICS_OFF);
  pango_cairo_context_set_font_options (context, fo);
  cairo_font_options_destroy (fo);
}

/* Rich text.  */

/* Emacs face weights and their Pango weights.  */
static const struct
{
  const char *name;
  PangoWeight weight;
} weights[] = {
  { "thin", PANGO_WEIGHT_THIN },
  { "ultra-light", PANGO_WEIGHT_ULTRALIGHT },
  { "extra-light", PANGO_WEIGHT_ULTRALIGHT },
  { "light", PANGO_WEIGHT_LIGHT },
  { "semi-light", PANGO_WEIGHT_SEMILIGHT },
  { "demi-light", PANGO_WEIGHT_SEMILIGHT },
  { "book", PANGO_WEIGHT_BOOK },
  { "normal", PANGO_WEIGHT_NORMAL },
  { "regular", PANGO_WEIGHT_NORMAL },
  { "medium", PANGO_WEIGHT_MEDIUM },
  { "semi-bold", PANGO_WEIGHT_SEMIBOLD },
  { "demi-bold", PANGO_WEIGHT_SEMIBOLD },
  { "demibold", PANGO_WEIGHT_SEMIBOLD },
  { "bold", PANGO_WEIGHT_BOLD },
  { "extra-bold", PANGO_WEIGHT_ULTRABOLD },
  { "ultra-bold", PANGO_WEIGHT_ULTRABOLD },
  { "heavy", PANGO_WEIGHT_HEAVY },
  { "black", PANGO_WEIGHT_HEAVY },
  { "ultra-heavy", PANGO_WEIGHT_ULTRAHEAVY },
};

/* The name of symbol V as a new string, or NULL with an error
   pending.  The caller frees it.  */
static char *
symbol_name (emacs_env *env, emacs_value v)
{
  emacs_value name = env->funcall (env, Qsymbol_name, 1, &v);
  if (pending (env))
    return NULL;
  return get_string (env, name);
}

/* Insert ATTR over bytes START to END of LIST.  */
static void
insert_attr (PangoAttrList *list, PangoAttribute *attr, guint start,
             guint end)
{
  attr->start_index = start;
  attr->end_index = end;
  pango_attr_list_insert (list, attr);
}

/* Insert the colour ARGB as a foreground (or, with BACKGROUND, a
   background) colour, with its alpha when it is not opaque.  */
static void
insert_colour (PangoAttrList *list, uint32_t argb, bool background,
               guint start, guint end)
{
  guint16 r = ((argb >> 16) & 255) * 257, g = ((argb >> 8) & 255) * 257,
    b = (argb & 255) * 257, a = ((argb >> 24) & 255) * 257;
  insert_attr (list, (background ? pango_attr_background_new (r, g, b)
                      : pango_attr_foreground_new (r, g, b)),
               start, end);
  if (a != 65535)
    insert_attr (list, (background ? pango_attr_background_alpha_new (a)
                        : pango_attr_foreground_alpha_new (a)),
                 start, end);
}

/* Insert a line, an underline or a strike-through, from VALUE: t, or
   an ARGB colour for the line.  */
static bool
insert_line (emacs_env *env, PangoAttrList *list, emacs_value value,
             bool underline, guint start, guint end)
{
  insert_attr (list, (underline
                      ? pango_attr_underline_new (PANGO_UNDERLINE_SINGLE)
                      : pango_attr_strikethrough_new (TRUE)),
               start, end);
  if (env->eq (env, env->type_of (env, value), Qinteger))
    {
      uint32_t c;
      if (!get_colour (env, value, &c, NULL))
        return false;
      guint16 r = ((c >> 16) & 255) * 257, g = ((c >> 8) & 255) * 257,
        b = (c & 255) * 257;
      insert_attr (list, (underline ? pango_attr_underline_color_new (r, g, b)
                          : pango_attr_strikethrough_color_new (r, g, b)),
                   start, end);
    }
  return !pending (env);
}

/* Insert the attributes of plist ATTRS over bytes START to END.  */
static bool
insert_attrs (emacs_env *env, PangoAttrList *list, emacs_value attrs,
              guint start, guint end)
{
  emacs_value tail = attrs;
  while (env->is_not_nil (env, tail))
    {
      emacs_value key = env->funcall (env, Qcar, 1, &tail);
      if (pending (env))
        return false;
      tail = env->funcall (env, Qcdr, 1, &tail);
      if (pending (env))
        return false;
      emacs_value value = env->funcall (env, Qcar, 1, &tail);
      if (pending (env))
        return false;
      tail = env->funcall (env, Qcdr, 1, &tail);
      if (pending (env))
        return false;
      if (!env->is_not_nil (env, value))
        continue;
      if (env->eq (env, key, Kcolour) || env->eq (env, key, Kbackground))
        {
          uint32_t c;
          if (!get_colour (env, value, &c, NULL))
            return false;
          insert_colour (list, c, env->eq (env, key, Kbackground), start, end);
        }
      else if (env->eq (env, key, Kweight) || env->eq (env, key, Kslant))
        {
          char *name = symbol_name (env, value);
          if (!name)
            return false;
          if (env->eq (env, key, Kweight))
            {
              for (size_t i = 0; i < G_N_ELEMENTS (weights); i++)
                if (!strcmp (name, weights[i].name))
                  {
                    insert_attr (list, pango_attr_weight_new (weights[i].weight),
                                 start, end);
                    break;
                  }
            }
          else
            {
              const char *s = name;
              if (!strncmp (s, "reverse-", 8))
                s += 8;
              PangoStyle style = (!strcmp (s, "italic") ? PANGO_STYLE_ITALIC
                                  : !strcmp (s, "oblique") ? PANGO_STYLE_OBLIQUE
                                  : PANGO_STYLE_NORMAL);
              insert_attr (list, pango_attr_style_new (style), start, end);
            }
          free (name);
        }
      else if (env->eq (env, key, Kunderline)
               || env->eq (env, key, Kstrike_through))
        {
          if (!insert_line (env, list, value, env->eq (env, key, Kunderline),
                            start, end))
            return false;
        }
      else if (env->eq (env, key, Kfamily))
        {
          if (!env->eq (env, env->type_of (env, value), Qstring))
            continue;
          char *family = get_string (env, value);
          if (!family)
            return false;
          insert_attr (list, pango_attr_family_new (family), start, end);
          free (family);
        }
      else if (env->eq (env, key, Kscale))
        {
          double scale;
          if (!get_number (env, value, &scale))
            return false;
          if (scale > 0)
            insert_attr (list, pango_attr_scale_new (scale), start, end);
        }
    }
  return true;
}

/* Give layout L the attributes of SPANS, a vector of [START END
   ATTRS] over the characters of TEXT.  */
static bool
apply_spans (emacs_env *env, PangoLayout *l, const char *text,
             emacs_value spans)
{
  ptrdiff_t n = env->vec_size (env, spans);
  if (pending (env))
    return false;
  glong length = g_utf8_strlen (text, -1);
  PangoAttrList *list = pango_attr_list_new ();
  for (ptrdiff_t i = 0; i < n; i++)
    {
      emacs_value span = env->vec_get (env, spans, i);
      if (pending (env))
        break;
      ptrdiff_t size = env->vec_size (env, span);
      if (pending (env))
        break;
      if (size < 3)
        {
          fail (env, "A span is [START END ATTRS]");
          break;
        }
      intmax_t from, to;
      if (!get_int (env, env->vec_get (env, span, 0), &from)
          || !get_int (env, env->vec_get (env, span, 1), &to))
        break;
      from = from < 0 ? 0 : from > length ? length : from;
      to = to < from ? from : to > length ? length : to;
      if (from == to)
        continue;
      guint start = g_utf8_offset_to_pointer (text, from) - text;
      guint end = g_utf8_offset_to_pointer (text, to) - text;
      if (!insert_attrs (env, list, env->vec_get (env, span, 2), start, end))
        break;
    }
  if (!pending (env))
    pango_layout_set_attributes (l, list);
  pango_attr_list_unref (list);
  return !pending (env);
}

static PangoLayout *
make_layout (PangoContext *context, const char *font, const char *text,
             double width)
{
  PangoLayout *l = pango_layout_new (context);
  pango_layout_set_font_description (l, font_for (font));
  if (width > 0)
    {
      pango_layout_set_width (l, (int) lround (width * PANGO_SCALE));
      pango_layout_set_wrap (l, PANGO_WRAP_WORD_CHAR);
    }
  pango_layout_set_text (l, text, -1);
  return l;
}

/* The layout of TEXT FONT WIDTH, styled by SPANS unless SPANS is
   NULL or nil; *TEXTP gets the text, which the caller frees.  */
static PangoLayout *
measure_layout (emacs_env *env, emacs_value text_v, emacs_value font_v,
                emacs_value width_v, emacs_value *spans, char **textp)
{
  double width;
  if (!get_number (env, width_v, &width))
    return NULL;
  char *text = get_string (env, text_v);
  if (!text)
    return NULL;
  char *font = get_string (env, font_v);
  if (!font)
    {
      free (text);
      return NULL;
    }
  PangoLayout *l = make_layout (measure_context, font, text, width);
  free (font);
  if (spans && env->is_not_nil (env, *spans)
      && !apply_spans (env, l, text, *spans))
    {
      g_object_unref (l);
      free (text);
      return NULL;
    }
  *textp = text;
  return l;
}

/* [W H BASELINE LINES] of layout L.  */
static emacs_value
metrics (emacs_env *env, PangoLayout *l)
{
  int w, h;
  pango_layout_get_pixel_size (l, &w, &h);
  int base = PANGO_PIXELS (pango_layout_get_baseline (l));
  int lines = pango_layout_get_line_count (l);
  emacs_value v[4] = { env->make_integer (env, w), env->make_integer (env, h),
                       env->make_integer (env, base),
                       env->make_integer (env, lines) };
  return make_vector (env, 4, v);
}

/* (a2ui-canvas-measure TEXT FONT WIDTH) => [W H BASELINE LINES] */
static emacs_value
Fmeasure (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  char *text;
  PangoLayout *l = measure_layout (env, args[0], args[1], args[2], NULL, &text);
  if (!l)
    return Qnil;
  emacs_value v = metrics (env, l);
  g_object_unref (l);
  free (text);
  return v;
}

/* (a2ui-canvas-measure-rich TEXT SPANS FONT WIDTH) => [W H BASELINE LINES] */
static emacs_value
Fmeasure_rich (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  char *text;
  PangoLayout *l = measure_layout (env, args[0], args[2], args[3], &args[1],
                                   &text);
  if (!l)
    return Qnil;
  emacs_value v = metrics (env, l);
  g_object_unref (l);
  free (text);
  return v;
}

/* (a2ui-canvas-index-at TEXT FONT WIDTH X Y &optional SPANS)
   => a character index */
static emacs_value
Findex_at (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) data;
  double x, y;
  if (!get_number (env, args[3], &x) || !get_number (env, args[4], &y))
    return Qnil;
  char *text;
  PangoLayout *l = measure_layout (env, args[0], args[1], args[2],
                                   n > 5 ? &args[5] : NULL, &text);
  if (!l)
    return Qnil;
  int index, trailing;
  pango_layout_xy_to_index (l, (int) lround (x * PANGO_SCALE),
                            (int) lround (y * PANGO_SCALE),
                            &index, &trailing);
  glong chars = g_utf8_pointer_to_offset (text, text + index) + trailing;
  glong length = g_utf8_strlen (text, -1);
  if (chars > length)
    chars = length;
  g_object_unref (l);
  free (text);
  return env->make_integer (env, chars);
}

/* (a2ui-canvas-caret TEXT FONT WIDTH INDEX) => [X Y H] */
static emacs_value
Fcaret (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  intmax_t index;
  if (!get_int (env, args[3], &index))
    return Qnil;
  char *text;
  PangoLayout *l = measure_layout (env, args[0], args[1], args[2], NULL, &text);
  if (!l)
    return Qnil;
  glong length = g_utf8_strlen (text, -1);
  if (index < 0)
    index = 0;
  if (index > length)
    index = length;
  int byte = g_utf8_offset_to_pointer (text, index) - text;
  PangoRectangle strong;
  pango_layout_get_cursor_pos (l, byte, &strong, NULL);
  g_object_unref (l);
  free (text);
  emacs_value v[3] = {
    env->make_float (env, (double) strong.x / PANGO_SCALE),
    env->make_float (env, (double) strong.y / PANGO_SCALE),
    env->make_float (env, (double) strong.height / PANGO_SCALE)
  };
  return make_vector (env, 3, v);
}

/* Painting.  */

static void
set_colour (cairo_t *cr, uint32_t argb)
{
  cairo_set_source_rgba (cr, ((argb >> 16) & 255) / 255.0,
                         ((argb >> 8) & 255) / 255.0, (argb & 255) / 255.0,
                         ((argb >> 24) & 255) / 255.0);
}

static void
rounded (cairo_t *cr, double x, double y, double w, double h, double r)
{
  r = fmin (r, fmin (w, h) / 2);
  if (r <= 0)
    {
      cairo_rectangle (cr, x, y, w, h);
      return;
    }
  cairo_new_sub_path (cr);
  cairo_arc (cr, x + w - r, y + r, r, -G_PI / 2, 0);
  cairo_arc (cr, x + w - r, y + h - r, r, 0, G_PI / 2);
  cairo_arc (cr, x + r, y + h - r, r, G_PI / 2, G_PI);
  cairo_arc (cr, x + r, y + r, r, G_PI, 3 * G_PI / 2);
  cairo_close_path (cr);
}

/* Fill and stroke the current path, from the op's FILL, STROKE and
   LINE-WIDTH fields, then drop it.  */
static bool
fill_stroke (emacs_env *env, cairo_t *cr, emacs_value fill_v,
             emacs_value stroke_v, emacs_value width_v)
{
  uint32_t fill = 0, stroke = 0;
  bool no_fill, no_stroke;
  double width = 0;
  if (!get_colour (env, fill_v, &fill, &no_fill)
      || !get_colour (env, stroke_v, &stroke, &no_stroke)
      || (!no_stroke && !get_number (env, width_v, &width)))
    {
      cairo_new_path (cr);
      return false;
    }
  if (!no_fill)
    {
      set_colour (cr, fill);
      cairo_fill_preserve (cr);
    }
  if (!no_stroke && width > 0)
    {
      set_colour (cr, stroke);
      cairo_set_line_width (cr, width);
      cairo_stroke_preserve (cr);
    }
  cairo_new_path (cr);
  return true;
}

/* Read the numbers of fields FROM to FROM + COUNT - 1 of OP.  */
static bool
numbers (emacs_env *env, emacs_value op, ptrdiff_t size, int from, int count,
         double *out)
{
  if (from + count > size)
    {
      fail (env, "Too few fields in a draw op");
      return false;
    }
  for (int i = 0; i < count; i++)
    if (!get_number (env, env->vec_get (env, op, from + i), &out[i]))
      return false;
  return true;
}

/* Build the path of CMDS, a vector such as [M x y L x y C ... Z].  */
static bool
build_path (emacs_env *env, cairo_t *cr, emacs_value cmds)
{
  ptrdiff_t len = env->vec_size (env, cmds);
  if (pending (env))
    return false;
  ptrdiff_t i = 0;
  while (i < len)
    {
      emacs_value k = env->vec_get (env, cmds, i++);
      double p[6];
      int need;
      if (env->eq (env, k, QM) || env->eq (env, k, QL))
        need = 2;
      else if (env->eq (env, k, QC))
        need = 6;
      else if (env->eq (env, k, QZ))
        need = 0;
      else
        {
          fail (env, "Unknown path command");
          return false;
        }
      if (!numbers (env, cmds, len, i, need, p))
        return false;
      i += need;
      if (env->eq (env, k, QM))
        cairo_move_to (cr, p[0], p[1]);
      else if (env->eq (env, k, QL))
        cairo_line_to (cr, p[0], p[1]);
      else if (env->eq (env, k, QC))
        cairo_curve_to (cr, p[0], p[1], p[2], p[3], p[4], p[5]);
      else
        cairo_close_path (cr);
    }
  return true;
}

/* Paint a text op, or with RICH a rich op.  */
static bool
paint_text (emacs_env *env, cairo_t *cr, PangoContext *context,
            emacs_value op, ptrdiff_t size, bool rich)
{
  double p[3];
  uint32_t colour;
  if (size < (rich ? 8 : 7))
    {
      fail (env, "Too few fields in a draw op");
      return false;
    }
  if (!numbers (env, op, size, 1, 3, p)
      || !get_colour (env, env->vec_get (env, op, 5), &colour, NULL))
    return false;
  char *font = get_string (env, env->vec_get (env, op, 4));
  if (!font)
    return false;
  char *text = get_string (env, env->vec_get (env, op, 6));
  if (!text)
    {
      free (font);
      return false;
    }
  double angle = 0;
  if (!rich && size > 7 && env->is_not_nil (env, env->vec_get (env, op, 7))
      && !get_number (env, env->vec_get (env, op, 7), &angle))
    {
      free (font);
      free (text);
      return false;
    }
  PangoLayout *l = make_layout (context, font, text, p[2]);
  if (rich && !apply_spans (env, l, text, env->vec_get (env, op, 7)))
    {
      g_object_unref (l);
      free (font);
      free (text);
      return false;
    }
  set_colour (cr, colour);
  cairo_save (cr);
  cairo_translate (cr, p[0], p[1]);
  if (angle != 0)
    cairo_rotate (cr, angle * G_PI / 180);
  cairo_move_to (cr, 0, 0);
  pango_cairo_show_layout (cr, l);
  cairo_new_path (cr);
  cairo_restore (cr);
  g_object_unref (l);
  free (font);
  free (text);
  return true;
}

/* Whether V is a decoded image from `a2ui-canvas-image'.  */
static bool
is_image (emacs_env *env, emacs_value v)
{
  return (env->eq (env, env->type_of (env, v), Quser_ptr)
          && env->get_user_finalizer (env, v) == image_free
          && !pending (env));
}

/* The image surface of handle V, or NULL with an error pending.  */
static cairo_surface_t *
image_of (emacs_env *env, emacs_value v)
{
  if (!is_image (env, v))
    {
      if (!pending (env))
        fail (env, "Not an a2ui canvas image");
      return NULL;
    }
  cairo_surface_t *s = env->get_user_ptr (env, v);
  return pending (env) ? NULL : s;
}

/* [marks KIND COLOUR SIZE COORDS STROKE LINE-WIDTH] */
static bool
paint_marks (emacs_env *env, cairo_t *cr, emacs_value op, ptrdiff_t size)
{
  if (size < 5)
    {
      fail (env, "Too few fields in a draw op");
      return false;
    }
  emacs_value kind = env->vec_get (env, op, 1);
  emacs_value coords = env->vec_get (env, op, 4);
  bool dot = env->eq (env, kind, Qdot);
  if (!dot && !env->eq (env, kind, Qbar))
    {
      fail (env, "Unknown kind of marks");
      return false;
    }
  double radius = 0;
  if (dot && !get_number (env, env->vec_get (env, op, 3), &radius))
    return false;
  ptrdiff_t n = env->vec_size (env, coords);
  if (pending (env))
    return false;
  int step = dot ? 2 : 4;
  if (n % step != 0)
    {
      fail (env, "Marks coordinates do not come in whole marks");
      return false;
    }
  for (ptrdiff_t i = 0; i < n; i += step)
    {
      double p[4];
      if (!numbers (env, coords, n, i, step, p))
        {
          cairo_new_path (cr);
          return false;
        }
      if (dot)
        {
          cairo_new_sub_path (cr);
          cairo_arc (cr, p[0], p[1], radius, 0, 2 * G_PI);
        }
      else
        cairo_rectangle (cr, p[0], p[1], p[2], p[3]);
    }
  return fill_stroke (env, cr, env->vec_get (env, op, 2),
                      size > 5 ? env->vec_get (env, op, 5) : Qnil,
                      size > 6 ? env->vec_get (env, op, 6) : Qnil);
}

/* [gradient X Y W H STOPS X1 Y1 X2 Y2] */
static bool
paint_gradient (emacs_env *env, cairo_t *cr, emacs_value op, ptrdiff_t size)
{
  double p[4], d[4] = { 0, 0, 1, 0 };
  if (!numbers (env, op, size, 1, 4, p))
    return false;
  if (size < 6)
    {
      fail (env, "Too few fields in a draw op");
      return false;
    }
  if (size >= 10 && !numbers (env, op, size, 6, 4, d))
    return false;
  emacs_value stops = env->vec_get (env, op, 5);
  ptrdiff_t n = env->vec_size (env, stops);
  if (pending (env))
    return false;
  if (n % 2 != 0)
    {
      fail (env, "Gradient stops do not come in pairs");
      return false;
    }
  cairo_pattern_t *pattern
    = cairo_pattern_create_linear (p[0] + d[0] * p[2], p[1] + d[1] * p[3],
                                   p[0] + d[2] * p[2], p[1] + d[3] * p[3]);
  for (ptrdiff_t i = 0; i < n; i += 2)
    {
      double offset;
      uint32_t c;
      if (!get_number (env, env->vec_get (env, stops, i), &offset)
          || !get_colour (env, env->vec_get (env, stops, i + 1), &c, NULL))
        {
          cairo_pattern_destroy (pattern);
          return false;
        }
      cairo_pattern_add_color_stop_rgba (pattern, offset,
                                         ((c >> 16) & 255) / 255.0,
                                         ((c >> 8) & 255) / 255.0,
                                         (c & 255) / 255.0,
                                         ((c >> 24) & 255) / 255.0);
    }
  cairo_rectangle (cr, p[0], p[1], p[2], p[3]);
  cairo_set_source (cr, pattern);
  cairo_fill (cr);
  cairo_pattern_destroy (pattern);
  return true;
}

/* [image X Y W H HANDLE RADIUS]: scale HANDLE to fill the box.  A
   decoded image from `a2ui-canvas-image' is scaled smoothly, and a
   buffer from `a2ui-canvas-buffer' by nearest neighbour.  */
static bool
paint_image (emacs_env *env, cairo_t *cr, emacs_value op, ptrdiff_t size)
{
  double p[4], radius = 0;
  if (!numbers (env, op, size, 1, 4, p))
    return false;
  if (size < 6)
    {
      fail (env, "Too few fields in a draw op");
      return false;
    }
  if (size > 6 && env->is_not_nil (env, env->vec_get (env, op, 6))
      && !get_number (env, env->vec_get (env, op, 6), &radius))
    return false;
  emacs_value handle = env->vec_get (env, op, 5);
  bool decoded = is_image (env, handle);
  if (pending (env))
    return false;
  if (!decoded && !is_buffer (env, handle))
    {
      if (!pending (env))
        fail (env, "Not an image handle");
      return false;
    }
  cairo_surface_t *s;
  if (decoded)
    {
      s = cairo_surface_reference (image_of (env, handle));
      if (pending (env))
        return false;
    }
  else
    {
      buffer *b = env->get_user_ptr (env, handle);
      if (pending (env))
        return false;
      s = cairo_image_surface_create_for_data ((unsigned char *) b->px,
                                               CAIRO_FORMAT_ARGB32, b->width,
                                               b->height, b->width * 4);
    }
  int iw = cairo_image_surface_get_width (s);
  int ih = cairo_image_surface_get_height (s);
  if (iw <= 0 || ih <= 0 || p[2] <= 0 || p[3] <= 0)
    {
      cairo_surface_destroy (s);
      return true;
    }
  cairo_save (cr);
  rounded (cr, p[0], p[1], p[2], p[3], radius);
  cairo_clip (cr);
  cairo_translate (cr, p[0], p[1]);
  cairo_scale (cr, p[2] / iw, p[3] / ih);
  cairo_set_source_surface (cr, s, 0, 0);
  cairo_pattern_set_filter (cairo_get_source (cr),
                            decoded ? CAIRO_FILTER_GOOD : CAIRO_FILTER_NEAREST);
  cairo_pattern_set_extend (cairo_get_source (cr), CAIRO_EXTEND_PAD);
  cairo_rectangle (cr, 0, 0, iw, ih);
  cairo_fill (cr);
  cairo_restore (cr);
  cairo_surface_destroy (s);
  return true;
}

/* [svg X Y W H HANDLE] */
static bool
paint_svg (emacs_env *env, cairo_t *cr, emacs_value op, ptrdiff_t size)
{
  double p[4];
  if (!numbers (env, op, size, 1, 4, p))
    return false;
  if (size < 6)
    {
      fail (env, "Too few fields in a draw op");
      return false;
    }
#ifdef A2UI_HAVE_RSVG
  RsvgHandle *h = svg_handle (env, env->vec_get (env, op, 5));
  if (!h)
    {
      if (!pending (env))
        fail (env, "Not an SVG handle");
      return false;
    }
  RsvgRectangle viewport = { p[0], p[1], p[2], p[3] };
  GError *error = NULL;
  cairo_save (cr);
  cairo_new_path (cr);
  gboolean ok = rsvg_handle_render_document (h, cr, &viewport, &error);
  cairo_restore (cr);
  if (!ok)
    {
      fail (env, error ? error->message : "Cannot render the SVG");
      if (error)
        g_error_free (error);
      return false;
    }
  return true;
#else
  (void) cr;
  fail (env, "This canvas module was built without librsvg");
  return false;
#endif
}

/* Paint one OP.  STACK holds the kinds of open clips and translations
   (Qclip or Qtranslate), *DEPTH of them.  */
static bool
paint_op (emacs_env *env, cairo_t *cr, PangoContext *context,
          emacs_value op, emacs_value *stack, int *depth)
{
  ptrdiff_t size = env->vec_size (env, op);
  if (pending (env))
    return false;
  if (size < 1)
    {
      fail (env, "Empty draw op");
      return false;
    }
  emacs_value k = env->vec_get (env, op, 0);
  double p[6];
  uint32_t colour;
#define FIELD(j) ((j) < size ? env->vec_get (env, op, j) : Qnil)
  if (env->eq (env, k, Qrect))
    {
      if (!numbers (env, op, size, 1, 4, p)
          || !get_colour (env, FIELD (5), &colour, NULL))
        return false;
      set_colour (cr, colour);
      cairo_rectangle (cr, p[0], p[1], p[2], p[3]);
      cairo_fill (cr);
    }
  else if (env->eq (env, k, Qrrect))
    {
      if (!numbers (env, op, size, 1, 5, p))
        return false;
      rounded (cr, p[0], p[1], p[2], p[3], p[4]);
      return fill_stroke (env, cr, FIELD (6), FIELD (7), FIELD (8));
    }
  else if (env->eq (env, k, Qline))
    {
      if (!numbers (env, op, size, 1, 4, p)
          || !get_colour (env, FIELD (5), &colour, NULL)
          || !get_number (env, FIELD (6), &p[4]))
        return false;
      set_colour (cr, colour);
      cairo_set_line_width (cr, p[4]);
      cairo_move_to (cr, p[0], p[1]);
      cairo_line_to (cr, p[2], p[3]);
      cairo_stroke (cr);
    }
  else if (env->eq (env, k, Qpath))
    {
      if (!build_path (env, cr, FIELD (1)))
        {
          cairo_new_path (cr);
          return false;
        }
      return fill_stroke (env, cr, FIELD (2), FIELD (3), FIELD (4));
    }
  else if (env->eq (env, k, Qtext))
    return paint_text (env, cr, context, op, size, false);
  else if (env->eq (env, k, Qrich))
    return paint_text (env, cr, context, op, size, true);
  else if (env->eq (env, k, Qmarks))
    return paint_marks (env, cr, op, size);
  else if (env->eq (env, k, Qgradient))
    return paint_gradient (env, cr, op, size);
  else if (env->eq (env, k, Qimage))
    return paint_image (env, cr, op, size);
  else if (env->eq (env, k, Qsvg))
    return paint_svg (env, cr, op, size);
  else if (env->eq (env, k, Qclip) || env->eq (env, k, Qtranslate))
    {
      bool clip = env->eq (env, k, Qclip);
      if (!numbers (env, op, size, 1, clip ? 4 : 2, p))
        return false;
      if (*depth >= MAX_DEPTH)
        {
          fail (env, "Clips and translations nest too deep");
          return false;
        }
      stack[(*depth)++] = clip ? Qclip : Qtranslate;
      cairo_save (cr);
      if (clip)
        {
          cairo_rectangle (cr, p[0], p[1], p[2], p[3]);
          cairo_clip (cr);
        }
      else
        cairo_translate (cr, p[0], p[1]);
    }
  else if (env->eq (env, k, Qunclip) || env->eq (env, k, Quntranslate))
    {
      emacs_value kind = env->eq (env, k, Qunclip) ? Qclip : Qtranslate;
      if (*depth == 0 || !env->eq (env, stack[*depth - 1], kind))
        {
          fail (env, "Unbalanced unclip or untranslate");
          return false;
        }
      (*depth)--;
      cairo_restore (cr);
    }
  else
    {
      fail (env, "Unknown draw op");
      return false;
    }
#undef FIELD
  return !pending (env);
}

/* (a2ui-canvas-paint TARGET W H SCALE OPS &optional CLIP) */
static emacs_value
Fpaint (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) data;
  double scale, clip[4];
  if (!get_number (env, args[3], &scale))
    return Qnil;
  if (scale <= 0)
    return fail (env, "SCALE must be positive");
  ptrdiff_t len = env->vec_size (env, args[4]);
  if (pending (env))
    return Qnil;
  bool clipped = n > 5 && env->is_not_nil (env, args[5]);
  if (clipped && !numbers (env, args[5], env->vec_size (env, args[5]), 0, 4,
                           clip))
    return Qnil;

  target t;
  if (!resolve_sized (env, args[0], args[1], args[2], &t))
    return Qnil;
  cairo_surface_t *s = surface_of (&t);
  cairo_t *cr = cairo_create (s);
  cairo_scale (cr, scale, scale);
  if (clipped)
    {
      cairo_rectangle (cr, clip[0], clip[1], clip[2], clip[3]);
      cairo_clip (cr);
    }
  PangoContext *context = pango_font_map_create_context (fontmap);
  pango_cairo_update_context (cr, context);
  set_font_options (context);

  emacs_value stack[MAX_DEPTH];
  int depth = 0;
  for (ptrdiff_t i = 0; i < len; i++)
    if (!paint_op (env, cr, context, env->vec_get (env, args[4], i),
                   stack, &depth))
      break;

  g_object_unref (context);
  cairo_destroy (cr);
  cairo_surface_flush (s);
  cairo_surface_destroy (s);
  return pending (env) ? Qnil : Qt;
}

/* Images.  */

typedef struct
{
  const unsigned char *data;
  size_t length, pos;
} reader;

static cairo_status_t
read_bytes (void *closure, unsigned char *out, unsigned int n)
{
  reader *r = closure;
  if (r->length - r->pos < n)
    return CAIRO_STATUS_READ_ERROR;
  memcpy (out, r->data + r->pos, n);
  r->pos += n;
  return CAIRO_STATUS_SUCCESS;
}

/* A surface decoded from PNG DATA, or NULL.  */
static cairo_surface_t *
decode_png (const unsigned char *data, size_t length)
{
  static const unsigned char magic[8] = { 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };
  if (length < 8 || memcmp (data, magic, 8) != 0)
    return NULL;
  reader r = { data, length, 0 };
  cairo_surface_t *s = cairo_image_surface_create_from_png_stream (read_bytes, &r);
  if (cairo_surface_status (s) != CAIRO_STATUS_SUCCESS)
    {
      cairo_surface_destroy (s);
      return NULL;
    }
  /* Make sure the format is ARGB32, which the painter expects.  */
  if (cairo_image_surface_get_format (s) != CAIRO_FORMAT_ARGB32)
    {
      int w = cairo_image_surface_get_width (s);
      int h = cairo_image_surface_get_height (s);
      cairo_surface_t *argb = cairo_image_surface_create (CAIRO_FORMAT_ARGB32, w, h);
      cairo_t *cr = cairo_create (argb);
      cairo_set_source_surface (cr, s, 0, 0);
      cairo_paint (cr);
      cairo_destroy (cr);
      cairo_surface_destroy (s);
      s = argb;
    }
  return s;
}

#ifdef A2UI_HAVE_PIXBUF
/* A surface decoded by gdk-pixbuf from DATA, or NULL.  */
static cairo_surface_t *
decode_pixbuf (const unsigned char *data, size_t length)
{
  GdkPixbufLoader *loader = gdk_pixbuf_loader_new ();
  GdkPixbuf *pb = NULL;
  if (gdk_pixbuf_loader_write (loader, data, length, NULL)
      && gdk_pixbuf_loader_close (loader, NULL))
    pb = gdk_pixbuf_loader_get_pixbuf (loader);
  else
    gdk_pixbuf_loader_close (loader, NULL);
  cairo_surface_t *s = NULL;
  if (pb && gdk_pixbuf_get_colorspace (pb) == GDK_COLORSPACE_RGB
      && gdk_pixbuf_get_bits_per_sample (pb) == 8)
    {
      int w = gdk_pixbuf_get_width (pb), h = gdk_pixbuf_get_height (pb);
      int channels = gdk_pixbuf_get_n_channels (pb);
      int stride = gdk_pixbuf_get_rowstride (pb);
      bool alpha = gdk_pixbuf_get_has_alpha (pb);
      const guchar *src = gdk_pixbuf_read_pixels (pb);
      if (w > 0 && h > 0 && (double) w * h <= MAX_IMAGE_PIXELS
          && channels >= (alpha ? 4 : 3))
        {
          s = cairo_image_surface_create (CAIRO_FORMAT_ARGB32, w, h);
          if (cairo_surface_status (s) != CAIRO_STATUS_SUCCESS)
            {
              cairo_surface_destroy (s);
              s = NULL;
            }
          else
            {
              cairo_surface_flush (s);
              unsigned char *dst = cairo_image_surface_get_data (s);
              int dstride = cairo_image_surface_get_stride (s);
              for (int y = 0; y < h; y++)
                {
                  const guchar *in = src + (size_t) y * stride;
                  uint32_t *out = (uint32_t *) (dst + (size_t) y * dstride);
                  for (int x = 0; x < w; x++, in += channels)
                    {
                      unsigned a = alpha ? in[3] : 255;
                      /* Cairo's ARGB32 is premultiplied.  */
                      unsigned r = (in[0] * a + 127) / 255;
                      unsigned g = (in[1] * a + 127) / 255;
                      unsigned b = (in[2] * a + 127) / 255;
                      out[x] = (a << 24) | (r << 16) | (g << 8) | b;
                    }
                }
              cairo_surface_mark_dirty (s);
            }
        }
    }
  g_object_unref (loader);
  return s;
}
#endif

/* (a2ui-canvas-image BYTES) => a handle, or nil */
static emacs_value
Fimage (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  ptrdiff_t size = 0;
  if (!env->copy_string_contents (env, args[0], NULL, &size))
    return Qnil;
  unsigned char *bytes = malloc (size);
  if (!bytes)
    return fail (env, "Out of memory");
  if (!env->copy_string_contents (env, args[0], (char *) bytes, &size))
    {
      free (bytes);
      return Qnil;
    }
  /* SIZE counts the terminating NUL.  */
  size_t length = size > 0 ? (size_t) size - 1 : 0;
  cairo_surface_t *s = decode_png (bytes, length);
#ifdef A2UI_HAVE_PIXBUF
  if (!s)
    s = decode_pixbuf (bytes, length);
#endif
  free (bytes);
  if (!s)
    return Qnil;
  if ((double) cairo_image_surface_get_width (s)
      * cairo_image_surface_get_height (s) > MAX_IMAGE_PIXELS)
    {
      cairo_surface_destroy (s);
      return Qnil;
    }
  return env->make_user_ptr (env, image_free, s);
}

/* (a2ui-canvas-image-formats) => the list of formats decoded */
static emacs_value
Fimage_formats (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) args, (void) data;
  emacs_value formats[4];
  int count = 0;
  formats[count++] = env->intern (env, "png");
#ifdef A2UI_HAVE_PIXBUF
  formats[count++] = env->intern (env, "jpeg");
  formats[count++] = env->intern (env, "gif");
  formats[count++] = env->intern (env, "webp");
#endif
  return env->funcall (env, Qlist, count, formats);
}

/* Buffers and files.  */

/* (a2ui-canvas-buffer W H &optional PIXELS) */
static emacs_value
Fbuffer (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) data;
  intmax_t w, h;
  if (!get_int (env, args[0], &w) || !get_int (env, args[1], &h))
    return Qnil;
  if (w <= 0 || h <= 0 || w > MAX_SIDE || h > MAX_SIDE)
    return fail (env, "Buffer size out of range");
  bool filled = n > 2 && env->is_not_nil (env, args[2]);
  if (filled)
    {
      ptrdiff_t len = env->vec_size (env, args[2]);
      if (pending (env))
        return Qnil;
      if (len != w * h)
        return fail (env, "PIXELS must have W times H pixels");
    }
  buffer *b = calloc (1, sizeof *b + (size_t) w * h * sizeof (uint32_t));
  if (!b)
    return fail (env, "Out of memory");
  b->width = w;
  b->height = h;
  if (filled)
    for (ptrdiff_t i = 0; i < w * h; i++)
      {
        intmax_t c = env->extract_integer (env, env->vec_get (env, args[2], i));
        if (pending (env))
          {
            free (b);
            return Qnil;
          }
        /* Cairo's pixels are premultiplied by their alpha.  */
        uint32_t a = (c >> 24) & 255;
        uint32_t r = (((c >> 16) & 255) * a + 127) / 255;
        uint32_t g = (((c >> 8) & 255) * a + 127) / 255;
        uint32_t bl = ((c & 255) * a + 127) / 255;
        b->px[i] = (a << 24) | (r << 16) | (g << 8) | bl;
      }
  return env->make_user_ptr (env, buffer_free, b);
}

/* (a2ui-canvas-svg STRING) => a handle */
static emacs_value
Fsvg (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
#ifdef A2UI_HAVE_RSVG
  char *text = get_string (env, args[0]);
  if (!text)
    return Qnil;
  GError *error = NULL;
  RsvgHandle *h = rsvg_handle_new_from_data ((const guint8 *) text,
                                             strlen (text), &error);
  free (text);
  if (!h)
    {
      emacs_value v = fail (env, error ? error->message : "Cannot parse the SVG");
      if (error)
        g_error_free (error);
      return v;
    }
  rsvg_handle_set_dpi (h, 96);
  return env->make_user_ptr (env, svg_free, h);
#else
  (void) args;
  return fail (env, "This canvas module was built without librsvg");
#endif
}

/* (a2ui-canvas-image-size HANDLE) => (W . H)
   A decoded image's size is in integer pixels; a buffer's or an
   SVG's is in floats.  */
static emacs_value
Fimage_size (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  double w, h;
  if (is_image (env, args[0]))
    {
      cairo_surface_t *s = image_of (env, args[0]);
      if (!s)
        return Qnil;
      emacs_value wh[2] = {
        env->make_integer (env, cairo_image_surface_get_width (s)),
        env->make_integer (env, cairo_image_surface_get_height (s))
      };
      return env->funcall (env, Qcons, 2, wh);
    }
  if (pending (env))
    return Qnil;
  if (is_buffer (env, args[0]))
    {
      buffer *b = env->get_user_ptr (env, args[0]);
      if (pending (env))
        return Qnil;
      w = b->width;
      h = b->height;
    }
  else
    {
#ifdef A2UI_HAVE_RSVG
      RsvgHandle *svg = svg_handle (env, args[0]);
      if (!svg)
        return pending (env) ? Qnil : fail (env, "Not an image handle");
      if (!rsvg_handle_get_intrinsic_size_in_pixels (svg, &w, &h))
        {
          gboolean has_box;
          RsvgRectangle box;
          rsvg_handle_get_intrinsic_dimensions (svg, NULL, NULL, NULL, NULL,
                                                &has_box, &box);
          if (!has_box)
            return fail (env, "The SVG has no size");
          w = box.width;
          h = box.height;
        }
#else
      return pending (env) ? Qnil : fail (env, "Not an image handle");
#endif
    }
  emacs_value v[2] = { env->make_float (env, w), env->make_float (env, h) };
  return env->funcall (env, Qcons, 2, v);
}

/* (a2ui-canvas-write-png TARGET W H FILE) */
static emacs_value
Fwrite_png (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  char *file = get_string (env, args[3]);
  if (!file)
    return Qnil;
  target t;
  if (!resolve_sized (env, args[0], args[1], args[2], &t))
    {
      free (file);
      return Qnil;
    }
  cairo_surface_t *s = surface_of (&t);
  cairo_status_t status = cairo_surface_write_to_png (s, file);
  cairo_surface_destroy (s);
  free (file);
  if (status != CAIRO_STATUS_SUCCESS)
    return fail (env, cairo_status_to_string (status));
  return Qt;
}

/* (a2ui-canvas-pixel TARGET X Y) => the ARGB pixel, premultiplied */
static emacs_value
Fpixel (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) data;
  intmax_t x, y;
  if (!get_int (env, args[1], &x) || !get_int (env, args[2], &y))
    return Qnil;
  target t;
  if (!resolve (env, args[0], &t))
    return Qnil;
  if (x < 0 || y < 0 || x >= t.width || y >= t.height)
    return fail (env, "Pixel outside the target");
  return env->make_integer (env, t.px[y * t.width + x]);
}

static emacs_value
Fversion (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) args, (void) data;
  return env->make_integer (env, A2UI_CANVAS_MODULE_VERSION);
}

static emacs_value
Fsvg_supported (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) env, (void) n, (void) args, (void) data;
#ifdef A2UI_HAVE_RSVG
  return Qt;
#else
  return Qnil;
#endif
}

static emacs_value
Fcanvas_supported (emacs_env *env, ptrdiff_t n, emacs_value *args, void *data)
{
  (void) n, (void) args, (void) data;
  return canvas_supported (env) ? Qt : Qnil;
}

/* Initialisation.  */

static void
defun (emacs_env *env, const char *name, ptrdiff_t min, ptrdiff_t max,
       emacs_value (*fn) (emacs_env *, ptrdiff_t, emacs_value *, void *),
       const char *doc)
{
  emacs_value args[2] = {
    env->intern (env, name),
    env->make_function (env, min, max, fn, doc, NULL)
  };
  env->funcall (env, env->intern (env, "defalias"), 2, args);
}

static emacs_value
global (emacs_env *env, const char *name)
{
  return env->make_global_ref (env, env->intern (env, name));
}

static void
font_free (gpointer p)
{
  pango_font_description_free (p);
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
  if (runtime->size < (ptrdiff_t) sizeof (*runtime))
    return 1;
  emacs_env *env = runtime->get_environment (runtime);
  if (env->size < (ptrdiff_t) sizeof (struct emacs_env_25))
    return 2;

  Qnil = global (env, "nil");
  Qt = global (env, "t");
  Qerror = global (env, "error");
  Qlist = global (env, "list");
  Qvector = global (env, "vector");
  Qcar = global (env, "car");
  Qcdr = global (env, "cdr");
  Qcons = global (env, "cons");
  Qplist_get = global (env, "plist-get");
  Qsymbol_name = global (env, "symbol-name");
  Qstring = global (env, "string");
  Qdata_width = global (env, ":data-width");
  Qdata_height = global (env, ":data-height");
  Quser_ptr = global (env, "user-ptr");
  Qinteger = global (env, "integer");
  Qrect = global (env, "rect");
  Qrrect = global (env, "rrect");
  Qline = global (env, "line");
  Qpath = global (env, "path");
  Qtext = global (env, "text");
  Qrich = global (env, "rich");
  Qclip = global (env, "clip");
  Qunclip = global (env, "unclip");
  Qtranslate = global (env, "translate");
  Quntranslate = global (env, "untranslate");
  Qmarks = global (env, "marks");
  Qgradient = global (env, "gradient");
  Qimage = global (env, "image");
  Qsvg = global (env, "svg");
  Qdot = global (env, "dot");
  Qbar = global (env, "bar");
  QM = global (env, "M");
  QL = global (env, "L");
  QC = global (env, "C");
  QZ = global (env, "Z");
  Kcolour = global (env, ":colour");
  Kbackground = global (env, ":background");
  Kweight = global (env, ":weight");
  Kslant = global (env, ":slant");
  Kunderline = global (env, ":underline");
  Kstrike_through = global (env, ":strike-through");
  Kfamily = global (env, ":family");
  Kscale = global (env, ":scale");

  fontmap = pango_cairo_font_map_get_default ();
  measure_context = pango_font_map_create_context (fontmap);
  set_font_options (measure_context);
  fonts = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, font_free);

  defun (env, "a2ui-canvas-module-version", 0, 0, Fversion,
         "Return the version of a2ui's canvas module's interface.");
  defun (env, "a2ui-canvas-module-canvas-supported", 0, 0, Fcanvas_supported,
         "Return t when the canvas module can paint into canvas images.");
  defun (env, "a2ui-canvas-measure", 3, 3, Fmeasure,
         "Return [W H BASELINE LINES] of TEXT in FONT, in logical pixels.\n"
         "FONT is a Pango font description string.  WIDTH is the width\n"
         "to wrap at, or 0 for no wrapping.\n\n(fn TEXT FONT WIDTH)");
  defun (env, "a2ui-canvas-measure-rich", 4, 4, Fmeasure_rich,
         "Return [W H BASELINE LINES] of TEXT styled by SPANS, in FONT.\n"
         "SPANS is a vector of [START END ATTRS], as in a rich draw op.\n"
         "FONT and WIDTH are as for `a2ui-canvas-measure'.\n\n"
         "(fn TEXT SPANS FONT WIDTH)");
  defun (env, "a2ui-canvas-index-at", 5, 6, Findex_at,
         "Return the character index of TEXT nearest to X, Y.\n"
         "TEXT, FONT and WIDTH are as for `a2ui-canvas-measure'.  SPANS,\n"
         "when non-nil, styles TEXT as in a rich draw op.\n\n"
         "(fn TEXT FONT WIDTH X Y &optional SPANS)");
  defun (env, "a2ui-canvas-caret", 4, 4, Fcaret,
         "Return [X Y H] of a caret before character INDEX of TEXT.\n"
         "TEXT, FONT and WIDTH are as for `a2ui-canvas-measure'.\n\n"
         "(fn TEXT FONT WIDTH INDEX)");
  defun (env, "a2ui-canvas-paint", 5, 6, Fpaint,
         "Paint the draw list OPS into TARGET, W by H device pixels.\n"
         "SCALE is device pixels per logical pixel.  CLIP, a vector\n"
         "[X Y W H] in logical pixels, limits the paint.  Return t.\n"
         "See module/a2ui-canvas-module.c for the ops.\n\n"
         "(fn TARGET W H SCALE OPS &optional CLIP)");
  defun (env, "a2ui-canvas-image", 1, 1, Fimage,
         "Decode the image in the unibyte string BYTES; return a handle.\n"
         "Return nil when no decoder knows the format.  PNG always\n"
         "decodes; see `a2ui-canvas-image-formats' for the others.\n"
         "The handle is freed by the garbage collector.\n\n(fn BYTES)");
  defun (env, "a2ui-canvas-image-formats", 0, 0, Fimage_formats,
         "Return the list of image formats `a2ui-canvas-image' decodes.");
  defun (env, "a2ui-canvas-module-svg-supported", 0, 0, Fsvg_supported,
         "Return t when the canvas module was built with librsvg.");
  defun (env, "a2ui-canvas-buffer", 2, 3, Fbuffer,
         "Return a new W by H pixel buffer owned by the canvas module.\n"
         "PIXELS, a vector of W times H ARGB fixnums row by row, fills\n"
         "it; without it, it is transparent.  A buffer is a target of\n"
         "`a2ui-canvas-paint' and the handle of an `image' op."
         "\n\n(fn W H &optional PIXELS)");
  defun (env, "a2ui-canvas-svg", 1, 1, Fsvg,
         "Parse the SVG document STRING, and return a handle for `svg' ops.\n"
         "Signal an error when it does not parse, or when the module was\n"
         "built without librsvg (see `a2ui-canvas-module-svg-supported')."
         "\n\n(fn STRING)");
  defun (env, "a2ui-canvas-image-size", 1, 1, Fimage_size,
         "Return (W . H), the size of image HANDLE in logical pixels.\n"
         "HANDLE is a decoded image from `a2ui-canvas-image', a buffer\n"
         "from `a2ui-canvas-buffer' or a handle from `a2ui-canvas-svg'."
         "\n\n(fn HANDLE)");
  defun (env, "a2ui-canvas-write-png", 4, 4, Fwrite_png,
         "Write TARGET, W by H device pixels, to FILE as a PNG."
         "\n\n(fn TARGET W H FILE)");
  defun (env, "a2ui-canvas-pixel", 3, 3, Fpixel,
         "Return the premultiplied ARGB pixel at X, Y of TARGET."
         "\n\n(fn TARGET X Y)");

  emacs_value feature = env->intern (env, "a2ui-canvas-module");
  env->funcall (env, env->intern (env, "provide"), 1, &feature);
  return 0;
}
