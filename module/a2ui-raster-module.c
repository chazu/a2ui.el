/* a2ui-raster-module.c --- Native raster primitives for a2ui -*- c-file-style: "gnu" -*- */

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

/* An Emacs dynamic module with the hot drawing primitives of
   a2ui-raster.el, pixel for pixel the same.  a2ui-raster.el calls it
   when a raster is attached to a target (`a2ui-raster-attach'); see
   that file and docs/design/canvas.md, section 4.

   A target is either
   - a canvas image spec, from Emacs 32 on: the pixels are the
     canvas's own buffer, from env->canvas_data, fetched again on
     every call and never kept, since a resize frees it; or
   - a buffer made by `a2ui-raster-module-buffer', owned by this
     module, which tests and benchmarks draw into on any Emacs.

   Coordinates arrive already rounded the way the Lisp primitives
   round them, so the arithmetic here is the Lisp's, step for step.
   Every primitive clips to the target.

   Build it with M-x a2ui-raster-module-compile, or by hand:

     cc -O2 -fPIC -shared -I/path/to/emacs/include \
        -o a2ui-raster-module.so a2ui-raster-module.c -lm

   with the suffix of `module-file-suffix'.  Without Emacs 32's
   emacs-module.h only the buffer targets work.  */

#include <emacs-module.h>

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

/* Bump with a2ui-raster.el's `a2ui-raster--module-version' whenever
   the Lisp interface changes.  */
#define A2UI_RASTER_MODULE_VERSION 1

int plugin_is_GPL_compatible;

static emacs_value Qnil, Qt, Qerror, Qlist, Qcons, Qcdr, Qplist_get,
  Qdata_width, Qdata_height, Quser_ptr, Qvector, Qinteger, Qfloat;

/* A module-owned pixel buffer.  */
typedef struct
{
  ptrdiff_t width, height;
  uint32_t px[];
} buffer;

/* Saved pixels, from `a2ui-raster-module-save'.  */
typedef struct
{
  ptrdiff_t width, height;
  uint32_t px[];
} saved;

/* What a call draws into: its pixels, fetched for this call only.  */
typedef struct
{
  ptrdiff_t width, height;
  uint32_t *px;
} target;

static void
buffer_free (void *p)
{
  free (p);
}

static void
saved_free (void *p)
{
  free (p);
}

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
  emacs_value type = env->type_of (env, v);
  if (env->eq (env, type, Qinteger))
    {
      intmax_t i = env->extract_integer (env, v);
      *out = (double) i;
    }
  else
    *out = env->extract_float (env, v);
  return !pending (env);
}

static bool
is_user_ptr (emacs_env *env, emacs_value v, void (*fin) (void *))
{
  return (env->eq (env, env->type_of (env, v), Quser_ptr)
          && env->get_user_finalizer (env, v) == fin);
}

static bool
is_vector (emacs_env *env, emacs_value v)
{
  return env->eq (env, env->type_of (env, v), Qvector);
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

/* Resolve V to the pixels it names, for this call only.  */
static bool
resolve (emacs_env *env, emacs_value v, target *t)
{
  if (is_user_ptr (env, v, buffer_free))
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
      /* canvas_get makes the canvas, or resizes it, to the spec's
         size, so the size read afterwards is the buffer's.  */
      uint32_t *px = env->canvas_data (env, v);
      if (!px)
        {
          fail (env, "Not a canvas");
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
      if (w < 0 || h < 0)
        {
          fail (env, "Canvas size is negative");
          return false;
        }
      t->width = w;
      t->height = h;
      t->px = px;
      return true;
    }
#endif
  fail (env, "Not an a2ui raster module target");
  return false;
}

/* Drawing, as in a2ui-raster.el.  */

static inline void
span (target *t, intmax_t x0, intmax_t x1, intmax_t y, uint32_t colour)
{
  if (y < 0 || y >= t->height || x0 >= t->width || x1 < 0)
    return;
  if (x0 < 0)
    x0 = 0;
  if (x1 > t->width - 1)
    x1 = t->width - 1;
  uint32_t *row = t->px + y * t->width;
  for (intmax_t x = x0; x <= x1; x++)
    row[x] = colour;
}

static void
fill (target *t, intmax_t x0, intmax_t y0, intmax_t x1, intmax_t y1,
      uint32_t colour)
{
  if (x0 > x1)
    return;
  if (y0 < 0)
    y0 = 0;
  if (y1 > t->height - 1)
    y1 = t->height - 1;
  for (intmax_t y = y0; y <= y1; y++)
    span (t, x0, x1, y, colour);
}

static inline intmax_t
imax (intmax_t a, intmax_t b)
{
  return a > b ? a : b;
}

static inline intmax_t
imin (intmax_t a, intmax_t b)
{
  return a < b ? a : b;
}

static inline intmax_t
iabs (intmax_t a)
{
  return a < 0 ? -a : a;
}

/* `a2ui-raster-line', from floored ends, SIZE the brush width.  */
static void
line (target *t, intmax_t x0, intmax_t y0, intmax_t x1, intmax_t y1,
      uint32_t colour, intmax_t size)
{
  intmax_t w = t->width, h = t->height;
  intmax_t lo = -(size / 2), hi = lo + size - 1;
  bool xmajor = iabs (x1 - x0) >= iabs (y1 - y0);
  intmax_t u0 = xmajor ? x0 : y0, u1 = xmajor ? x1 : y1;
  intmax_t v0 = xmajor ? y0 : x0, v1 = xmajor ? y1 : x1;
  intmax_t su = u1 < u0 ? -1 : 1, sv = v1 < v0 ? -1 : 1;
  intmax_t du = iabs (u1 - u0), dv = iabs (v1 - v0);
  intmax_t ulimit = xmajor ? w : h;
  intmax_t ifrom = imax (0, su > 0 ? -hi - u0 : u0 - (ulimit - 1 - lo));
  intmax_t ito = imin (du, su > 0 ? (ulimit - 1 - lo) - u0 : u0 + hi);
  if (ifrom > ito)
    return;
  intmax_t twice = 2 * imax (du, 1);
  intmax_t num = 2 * ifrom * dv + imax (du, 1);
  intmax_t q = num / twice, rem = num % twice;
  for (intmax_t i = ifrom; i <= ito; i++)
    {
      intmax_t u = u0 + su * i, v = v0 + sv * q;
      if (size == 1)
        {
          if (xmajor)
            {
              if (v >= 0 && v < h)
                t->px[u + v * w] = colour;
            }
          else if (v >= 0 && v < w)
            t->px[v + u * w] = colour;
        }
      else
        {
          intmax_t x = xmajor ? u : v, y = xmajor ? v : u;
          for (intmax_t row = y + lo; row <= y + hi; row++)
            span (t, x + lo, x + hi, row, colour);
        }
      rem += 2 * dv;
      if (rem >= twice)
        {
          rem -= twice;
          q++;
        }
    }
}

/* A disc or ring stamp: spans DY X0 X1, as `a2ui-raster--make-stamp'
   makes them.  */
typedef struct
{
  intmax_t reach;
  ptrdiff_t count;
  intmax_t *spans;
} stamp;

static bool
make_stamp (double radius, bool ring, double thickness, stamp *s)
{
  double outer = pow (radius + 0.5, 2.0);
  bool has_inner = ring && radius - thickness > -0.5;
  double inner = has_inner ? pow (radius - thickness + 0.5, 2.0) : 0;
  intmax_t reach = (intmax_t) floor (radius + 0.5);
  s->reach = reach < 0 ? 0 : reach;
  s->count = 0;
  s->spans = NULL;
  if (reach < 0)
    return true;
  s->spans = malloc (sizeof (intmax_t) * 6 * (2 * reach + 1));
  if (!s->spans)
    return false;
  for (intmax_t dy = -reach; dy <= reach; dy++)
    {
      intmax_t half = (intmax_t) floor (sqrt (outer - (double) (dy * dy)));
      if (has_inner && (double) (dy * dy) <= inner)
        {
          intmax_t hole = (intmax_t) floor (sqrt (inner - (double) (dy * dy)));
          if (hole < half)
            {
              intmax_t *p = s->spans + 3 * s->count;
              p[0] = dy; p[1] = -half; p[2] = -(hole + 1);
              p[3] = dy; p[4] = hole + 1; p[5] = half;
              s->count += 2;
            }
        }
      else
        {
          intmax_t *p = s->spans + 3 * s->count;
          p[0] = dy; p[1] = -half; p[2] = half;
          s->count += 1;
        }
    }
  return true;
}

static void
draw_stamp (target *t, intmax_t cx, intmax_t cy, const stamp *s,
            uint32_t colour)
{
  for (ptrdiff_t k = 0; k < s->count; k++)
    {
      const intmax_t *p = s->spans + 3 * k;
      span (t, cx + p[1], cx + p[2], cy + p[0], colour);
    }
}

/* The polygon of `a2ui-raster-polygon'.  */
typedef struct
{
  double ylo, yhi, xlo, xhi;
} edge;

static intmax_t
first_pixel (double e)
{
  return (intmax_t) ceil (e - 0.5);
}

static int
compare_doubles (const void *a, const void *b)
{
  double x = *(const double *) a, y = *(const double *) b;
  return x < y ? -1 : x > y ? 1 : 0;
}

static void
add_edge (edge *edges, ptrdiff_t *n, double ax, double ay, double bx,
          double by)
{
  if (ay < by)
    edges[(*n)++] = (edge) { ay, by, ax, bx };
  else if (ay > by)
    edges[(*n)++] = (edge) { by, ay, bx, ax };
}

static void
polygon (target *t, const double *xy, const bool *breaks, ptrdiff_t n,
         uint32_t colour)
{
  /* XY holds N points; BREAKS[i] says point I starts a new run.  */
  edge *edges = malloc (sizeof (edge) * (n + 1));
  double *xs = malloc (sizeof (double) * (n + 1));
  if (!edges || !xs)
    {
      free (edges);
      free (xs);
      return;
    }
  ptrdiff_t count = 0, first = -1, prev = -1;
  for (ptrdiff_t i = 0; i <= n; i++)
    {
      if (i < n && !breaks[i])
        {
          if (prev >= 0)
            add_edge (edges, &count, xy[2 * prev], xy[2 * prev + 1],
                      xy[2 * i], xy[2 * i + 1]);
          if (first < 0)
            first = i;
          prev = i;
        }
      else
        {
          if (prev >= 0 && first >= 0 && prev != first)
            add_edge (edges, &count, xy[2 * prev], xy[2 * prev + 1],
                      xy[2 * first], xy[2 * first + 1]);
          first = -1;
          prev = -1;
          /* A break point is not a vertex.  */
        }
    }
  if (count > 0)
    {
      double top = edges[0].ylo, bottom = edges[0].yhi;
      for (ptrdiff_t k = 1; k < count; k++)
        {
          if (edges[k].ylo < top)
            top = edges[k].ylo;
          if (edges[k].yhi > bottom)
            bottom = edges[k].yhi;
        }
      intmax_t y0 = imax (0, first_pixel (top));
      intmax_t y1 = imin (t->height - 1, first_pixel (bottom) - 1);
      for (intmax_t y = y0; y <= y1; y++)
        {
          double yc = (double) y + 0.5;
          ptrdiff_t m = 0;
          for (ptrdiff_t k = 0; k < count; k++)
            {
              const edge *e = &edges[k];
              if (e->ylo <= yc && yc < e->yhi)
                xs[m++] = e->xlo + ((yc - e->ylo) * (e->xhi - e->xlo))
                                   / (e->yhi - e->ylo);
            }
          qsort (xs, m, sizeof (double), compare_doubles);
          for (ptrdiff_t k = 0; k + 1 < m; k += 2)
            {
              intmax_t x0 = first_pixel (xs[k]);
              intmax_t x1 = first_pixel (xs[k + 1]) - 1;
              if (x0 <= x1)
                span (t, x0, x1, y, colour);
            }
        }
    }
  free (edges);
  free (xs);
}

/* Lisp entry points.  ARGS[0] is always the target.  */

#define TARGET_OR_NIL(t)                        \
  target t;                                     \
  if (!resolve (env, args[0], &t))              \
    return Qnil

static emacs_value
Fbuffer (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t w, h;
  if (!get_int (env, args[0], &w) || !get_int (env, args[1], &h))
    return Qnil;
  if (w < 0 || h < 0 || (w > 0 && h > (PTRDIFF_MAX / 4) / w))
    return fail (env, "Bad raster buffer size");
  buffer *b = calloc (1, sizeof (buffer) + sizeof (uint32_t) * w * h);
  if (!b)
    return fail (env, "Out of memory for a raster buffer");
  b->width = w;
  b->height = h;
  return env->make_user_ptr (env, buffer_free, b);
}

static emacs_value
Fversion (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) args; (void) data;
  return env->make_integer (env, A2UI_RASTER_MODULE_VERSION);
}

static emacs_value
Fcanvas_supported (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                   void *data)
{
  (void) nargs; (void) args; (void) data;
  return canvas_supported (env) ? Qt : Qnil;
}

static emacs_value
Fsize (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  TARGET_OR_NIL (t);
  emacs_value pair[2] = { env->make_integer (env, t.width),
                          env->make_integer (env, t.height) };
  return env->funcall (env, Qcons, 2, pair);
}

/* (a2ui-raster-module-read TARGET VECTOR): copy TARGET into VECTOR.  */
static emacs_value
Fread (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  TARGET_OR_NIL (t);
  ptrdiff_t n = t.width * t.height;
  if (env->vec_size (env, args[1]) != n || pending (env))
    return fail (env, "Raster vector size mismatch");
  for (ptrdiff_t i = 0; i < n; i++)
    {
      env->vec_set (env, args[1], i, env->make_integer (env, t.px[i]));
      if (pending (env))
        return Qnil;
    }
  return args[1];
}

/* (a2ui-raster-module-write TARGET VECTOR): copy VECTOR into TARGET.  */
static emacs_value
Fwrite (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  TARGET_OR_NIL (t);
  ptrdiff_t n = t.width * t.height;
  if (env->vec_size (env, args[1]) != n || pending (env))
    return fail (env, "Raster vector size mismatch");
  for (ptrdiff_t i = 0; i < n; i++)
    {
      intmax_t p;
      if (!get_int (env, env->vec_get (env, args[1], i), &p))
        return Qnil;
      t.px[i] = (uint32_t) p;
    }
  return Qt;
}

/* (a2ui-raster-module-copy FROM TO): copy FROM's pixels into TO.  */
static emacs_value
Fcopy (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  target from, to;
  if (!resolve (env, args[0], &from) || !resolve (env, args[1], &to))
    return Qnil;
  if (from.width != to.width || from.height != to.height)
    return fail (env, "Raster targets differ in size");
  /* Fetch FROM again: resolving TO may have made a canvas, and
     canvas_get frees unused canvases when it makes one.  */
  if (!resolve (env, args[0], &from))
    return Qnil;
  memmove (to.px, from.px, sizeof (uint32_t) * to.width * to.height);
  return Qt;
}

static emacs_value
Fclear (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t colour;
  if (!get_int (env, args[1], &colour))
    return Qnil;
  TARGET_OR_NIL (t);
  ptrdiff_t n = t.width * t.height;
  for (ptrdiff_t i = 0; i < n; i++)
    t.px[i] = (uint32_t) colour;
  return Qt;
}

/* (a2ui-raster-module-fill TARGET X0 Y0 X1 Y1 COLOUR): pixels X0 to
   X1 of rows Y0 to Y1, all included.  */
static emacs_value
Ffill (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t x0, y0, x1, y1, colour;
  if (!get_int (env, args[1], &x0) || !get_int (env, args[2], &y0)
      || !get_int (env, args[3], &x1) || !get_int (env, args[4], &y1)
      || !get_int (env, args[5], &colour))
    return Qnil;
  TARGET_OR_NIL (t);
  fill (&t, x0, y0, x1, y1, (uint32_t) colour);
  return Qt;
}

/* (a2ui-raster-module-line TARGET X0 Y0 X1 Y1 COLOUR SIZE).  */
static emacs_value
Fline (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t x0, y0, x1, y1, colour, size;
  if (!get_int (env, args[1], &x0) || !get_int (env, args[2], &y0)
      || !get_int (env, args[3], &x1) || !get_int (env, args[4], &y1)
      || !get_int (env, args[5], &colour) || !get_int (env, args[6], &size))
    return Qnil;
  if (size < 1)
    return fail (env, "Line width must be at least 1");
  TARGET_OR_NIL (t);
  line (&t, x0, y0, x1, y1, (uint32_t) colour, size);
  return Qt;
}

/* (a2ui-raster-module-polyline TARGET POINTS COLOUR SIZE): POINTS is
   a vector of integers X Y X Y ..., a nil in it breaking the line.  */
static emacs_value
Fpolyline (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t colour, size;
  if (!get_int (env, args[2], &colour) || !get_int (env, args[3], &size))
    return Qnil;
  if (size < 1)
    return fail (env, "Line width must be at least 1");
  ptrdiff_t n = env->vec_size (env, args[1]);
  if (pending (env))
    return Qnil;
  TARGET_OR_NIL (t);
  /* LAST: 0 none, 1 a single point so far, 2 a line.  */
  int last = 0;
  intmax_t lx = 0, ly = 0;
  ptrdiff_t i = 0;
  while (i < n)
    {
      emacs_value v = env->vec_get (env, args[1], i);
      if (pending (env))
        return Qnil;
      if (!env->is_not_nil (env, v))
        {
          if (last == 1)
            line (&t, lx, ly, lx, ly, (uint32_t) colour, size);
          last = 0;
          i++;
          continue;
        }
      intmax_t x, y;
      if (i + 1 >= n)
        return fail (env, "Polyline point without a y");
      if (!get_int (env, v, &x)
          || !get_int (env, env->vec_get (env, args[1], i + 1), &y))
        return Qnil;
      i += 2;
      if (last != 0)
        {
          line (&t, lx, ly, x, y, (uint32_t) colour, size);
          last = 2;
        }
      else
        last = 1;
      lx = x;
      ly = y;
    }
  if (last == 1)
    line (&t, lx, ly, lx, ly, (uint32_t) colour, size);
  return Qt;
}

static bool
get_stamp (emacs_env *env, emacs_value radius, emacs_value thickness,
           stamp *s)
{
  double r, th = 0;
  if (!get_number (env, radius, &r))
    return false;
  bool ring = env->is_not_nil (env, thickness);
  if (ring && !get_number (env, thickness, &th))
    return false;
  if (!make_stamp (r, ring, th, s))
    {
      fail (env, "Out of memory for a stamp");
      return false;
    }
  return true;
}

/* (a2ui-raster-module-stamp TARGET X Y RADIUS COLOUR THICKNESS): a
   disc, or a ring THICKNESS wide when that is non-nil.  */
static emacs_value
Fstamp (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t x, y, colour;
  if (!get_int (env, args[1], &x) || !get_int (env, args[2], &y)
      || !get_int (env, args[4], &colour))
    return Qnil;
  stamp s;
  if (!get_stamp (env, args[3], args[5], &s))
    return Qnil;
  target t;
  if (resolve (env, args[0], &t))
    draw_stamp (&t, x, y, &s, (uint32_t) colour);
  free (s.spans);
  return pending (env) ? Qnil : Qt;
}

/* (a2ui-raster-module-stamps TARGET POINTS RADIUS COLOUR THICKNESS):
   the same at each point of POINTS, a vector X Y X Y ... */
static emacs_value
Fstamps (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t colour;
  if (!get_int (env, args[3], &colour))
    return Qnil;
  ptrdiff_t n = env->vec_size (env, args[1]);
  if (pending (env))
    return Qnil;
  if (n % 2)
    return fail (env, "Stamp points must come in pairs");
  stamp s;
  if (!get_stamp (env, args[2], args[4], &s))
    return Qnil;
  target t;
  if (resolve (env, args[0], &t))
    for (ptrdiff_t i = 0; i < n; i += 2)
      {
        intmax_t x, y;
        if (!get_int (env, env->vec_get (env, args[1], i), &x)
            || !get_int (env, env->vec_get (env, args[1], i + 1), &y))
          break;
        draw_stamp (&t, x, y, &s, (uint32_t) colour);
      }
  free (s.spans);
  return pending (env) ? Qnil : Qt;
}

/* (a2ui-raster-module-polygon TARGET POINTS COLOUR): POINTS is a
   vector of numbers X Y X Y ..., a nil in it starting another run.  */
static emacs_value
Fpolygon (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t colour;
  if (!get_int (env, args[2], &colour))
    return Qnil;
  ptrdiff_t n = env->vec_size (env, args[1]);
  if (pending (env))
    return Qnil;
  double *xy = malloc (sizeof (double) * 2 * (n + 1));
  bool *breaks = malloc (sizeof (bool) * (n + 1));
  if (!xy || !breaks)
    {
      free (xy);
      free (breaks);
      return fail (env, "Out of memory for a polygon");
    }
  ptrdiff_t m = 0, i = 0;
  bool ok = true;
  while (ok && i < n)
    {
      emacs_value v = env->vec_get (env, args[1], i);
      if (pending (env))
        ok = false;
      else if (!env->is_not_nil (env, v))
        {
          breaks[m] = true;
          xy[2 * m] = xy[2 * m + 1] = 0;
          m++;
          i++;
        }
      else if (i + 1 >= n)
        {
          fail (env, "Polygon point without a y");
          ok = false;
        }
      else
        {
          ok = (get_number (env, v, &xy[2 * m])
                && get_number (env, env->vec_get (env, args[1], i + 1),
                               &xy[2 * m + 1]));
          breaks[m] = false;
          m++;
          i += 2;
        }
    }
  target t;
  if (ok && resolve (env, args[0], &t))
    polygon (&t, xy, breaks, m, (uint32_t) colour);
  free (xy);
  free (breaks);
  return pending (env) ? Qnil : Qt;
}

/* (a2ui-raster-module-cells TARGET X Y WIDTH HEIGHT COLUMNS COLOURS):
   `a2ui-raster-cells'.  */
static emacs_value
Fcells (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  double x, y, width, height;
  intmax_t columns;
  if (!get_number (env, args[1], &x) || !get_number (env, args[2], &y)
      || !get_number (env, args[3], &width)
      || !get_number (env, args[4], &height)
      || !get_int (env, args[5], &columns))
    return Qnil;
  ptrdiff_t n = env->vec_size (env, args[6]);
  if (pending (env))
    return Qnil;
  if (columns <= 0)
    return Qt;
  intmax_t rows = n / columns;
  if (rows <= 0)
    return Qt;
  uint32_t *colours = malloc (sizeof (uint32_t) * (rows * columns));
  if (!colours)
    return fail (env, "Out of memory for cells");
  for (ptrdiff_t i = 0; i < rows * columns; i++)
    {
      intmax_t c;
      if (!get_int (env, env->vec_get (env, args[6], i), &c))
        {
          free (colours);
          return Qnil;
        }
      colours[i] = (uint32_t) c;
    }
  target t;
  if (resolve (env, args[0], &t))
    {
      intmax_t x0 = imax (0, first_pixel (x));
      intmax_t x1 = imin (t.width - 1, first_pixel (x + width) - 1);
      intmax_t y0 = imax (0, first_pixel (y));
      intmax_t y1 = imin (t.height - 1, first_pixel (y + height) - 1);
      if (x0 <= x1 && y0 <= y1)
        {
          intmax_t *column = malloc (sizeof (intmax_t) * (x1 - x0 + 1));
          if (!column)
            fail (env, "Out of memory for cells");
          else
            {
              for (intmax_t px = x0; px <= x1; px++)
                {
                  intmax_t c = (intmax_t) floor
                    ((((double) px + 0.5) - x) * (double) columns / width);
                  column[px - x0] = imax (0, imin (columns - 1, c));
                }
              for (intmax_t py = y0; py <= y1; py++)
                {
                  intmax_t r = (intmax_t) floor
                    ((((double) py + 0.5) - y) * (double) rows / height);
                  r = imax (0, imin (rows - 1, r));
                  uint32_t *out = t.px + py * t.width;
                  const uint32_t *in = colours + r * columns;
                  for (intmax_t px = x0; px <= x1; px++)
                    out[px] = in[column[px - x0]];
                }
              free (column);
            }
        }
    }
  free (colours);
  return pending (env) ? Qnil : Qt;
}

/* (a2ui-raster-module-save TARGET X Y WIDTH HEIGHT): the pixels of
   that region, which lies inside TARGET, kept by the module.  */
static emacs_value
Fsave (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t x, y, w, h;
  if (!get_int (env, args[1], &x) || !get_int (env, args[2], &y)
      || !get_int (env, args[3], &w) || !get_int (env, args[4], &h))
    return Qnil;
  TARGET_OR_NIL (t);
  if (w < 0 || h < 0 || x < 0 || y < 0 || x + w > t.width
      || y + h > t.height)
    return fail (env, "Saved region is outside the raster");
  saved *s = malloc (sizeof (saved) + sizeof (uint32_t) * w * h);
  if (!s)
    return fail (env, "Out of memory for a saved region");
  s->width = w;
  s->height = h;
  for (intmax_t row = 0; row < h; row++)
    memcpy (s->px + row * w, t.px + (y + row) * t.width + x,
            sizeof (uint32_t) * w);
  return env->make_user_ptr (env, saved_free, s);
}

/* (a2ui-raster-module-restore TARGET SAVED X Y WIDTH HEIGHT): put
   SAVED, from `a2ui-raster-module-save' or a vector of pixels, back
   at X, Y, clipped to TARGET.  */
static emacs_value
Frestore (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
  (void) nargs; (void) data;
  intmax_t x, y, w, h;
  if (!get_int (env, args[2], &x) || !get_int (env, args[3], &y)
      || !get_int (env, args[4], &w) || !get_int (env, args[5], &h))
    return Qnil;
  if (w < 0 || h < 0)
    return fail (env, "Bad saved region size");
  uint32_t *px = NULL;
  bool owned = false;
  if (is_user_ptr (env, args[1], saved_free))
    {
      saved *s = env->get_user_ptr (env, args[1]);
      if (pending (env))
        return Qnil;
      if (s->width != w || s->height != h)
        return fail (env, "Saved region size mismatch");
      px = s->px;
    }
  else if (!pending (env) && is_vector (env, args[1]))
    {
      if (env->vec_size (env, args[1]) != w * h)
        return fail (env, "Saved region size mismatch");
      px = malloc (sizeof (uint32_t) * (w * h + 1));
      if (!px)
        return fail (env, "Out of memory for a saved region");
      owned = true;
      for (ptrdiff_t i = 0; i < w * h; i++)
        {
          intmax_t p;
          if (!get_int (env, env->vec_get (env, args[1], i), &p))
            {
              free (px);
              return Qnil;
            }
          px[i] = (uint32_t) p;
        }
    }
  else
    return fail (env, "Not a saved region");
  target t;
  if (resolve (env, args[0], &t))
    for (intmax_t row = 0; row < h; row++)
      {
        intmax_t yy = y + row;
        if (yy < 0 || yy >= t.height)
          continue;
        for (intmax_t i = 0; i < w; i++)
          {
            intmax_t xx = x + i;
            if (xx >= 0 && xx < t.width)
              t.px[xx + yy * t.width] = px[i + row * w];
          }
      }
  if (owned)
    free (px);
  return pending (env) ? Qnil : Qt;
}

/* (a2ui-raster-module-saved-pixels SAVED): SAVED as a vector.  */
static emacs_value
Fsaved_pixels (emacs_env *env, ptrdiff_t nargs, emacs_value *args,
               void *data)
{
  (void) nargs; (void) data;
  if (!is_user_ptr (env, args[0], saved_free))
    return pending (env) ? Qnil : fail (env, "Not a saved region");
  saved *s = env->get_user_ptr (env, args[0]);
  if (pending (env))
    return Qnil;
  ptrdiff_t n = s->width * s->height;
  emacs_value *items = malloc (sizeof (emacs_value) * (n + 1));
  if (!items)
    return fail (env, "Out of memory");
  for (ptrdiff_t i = 0; i < n; i++)
    items[i] = env->make_integer (env, s->px[i]);
  emacs_value v = env->funcall (env, Qvector, n, items);
  free (items);
  return v;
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
  Qcons = global (env, "cons");
  Qcdr = global (env, "cdr");
  Qplist_get = global (env, "plist-get");
  Qdata_width = global (env, ":data-width");
  Qdata_height = global (env, ":data-height");
  Quser_ptr = global (env, "user-ptr");
  Qvector = global (env, "vector");
  Qinteger = global (env, "integer");
  Qfloat = global (env, "float");

  defun (env, "a2ui-raster-module-version", 0, 0, Fversion,
         "Return the version of a2ui's raster module's interface.");
  defun (env, "a2ui-raster-module-canvas-supported", 0, 0,
         Fcanvas_supported,
         "Return t when the raster module can draw into canvas images.");
  defun (env, "a2ui-raster-module-buffer", 2, 2, Fbuffer,
         "Return a new WIDTH by HEIGHT pixel buffer owned by the module."
         "\n\n(fn WIDTH HEIGHT)");
  defun (env, "a2ui-raster-module-size", 1, 1, Fsize,
         "Return (WIDTH . HEIGHT) of TARGET.\n\n(fn TARGET)");
  defun (env, "a2ui-raster-module-read", 2, 2, Fread,
         "Copy TARGET's pixels into VECTOR and return it."
         "\n\n(fn TARGET VECTOR)");
  defun (env, "a2ui-raster-module-write", 2, 2, Fwrite,
         "Copy VECTOR's pixels into TARGET.\n\n(fn TARGET VECTOR)");
  defun (env, "a2ui-raster-module-copy", 2, 2, Fcopy,
         "Copy FROM's pixels into TO, a target of the same size."
         "\n\n(fn FROM TO)");
  defun (env, "a2ui-raster-module-clear", 2, 2, Fclear,
         "Fill TARGET with COLOUR.\n\n(fn TARGET COLOUR)");
  defun (env, "a2ui-raster-module-fill", 6, 6, Ffill,
         "Fill pixels X0 to X1 of rows Y0 to Y1 of TARGET with COLOUR."
         "\n\n(fn TARGET X0 Y0 X1 Y1 COLOUR)");
  defun (env, "a2ui-raster-module-line", 7, 7, Fline,
         "Draw a line SIZE wide in TARGET, as `a2ui-raster-line'."
         "\n\n(fn TARGET X0 Y0 X1 Y1 COLOUR SIZE)");
  defun (env, "a2ui-raster-module-polyline", 4, 4, Fpolyline,
         "Draw a polyline in TARGET, as `a2ui-raster-polyline'."
         "\n\n(fn TARGET POINTS COLOUR SIZE)");
  defun (env, "a2ui-raster-module-stamp", 6, 6, Fstamp,
         "Draw a disc, or a ring THICKNESS wide, in TARGET."
         "\n\n(fn TARGET X Y RADIUS COLOUR THICKNESS)");
  defun (env, "a2ui-raster-module-stamps", 5, 5, Fstamps,
         "Draw a disc, or a ring THICKNESS wide, at each of POINTS."
         "\n\n(fn TARGET POINTS RADIUS COLOUR THICKNESS)");
  defun (env, "a2ui-raster-module-polygon", 3, 3, Fpolygon,
         "Fill a polygon in TARGET, as `a2ui-raster-polygon'."
         "\n\n(fn TARGET POINTS COLOUR)");
  defun (env, "a2ui-raster-module-cells", 7, 7, Fcells,
         "Fill a grid of cells in TARGET, as `a2ui-raster-cells'."
         "\n\n(fn TARGET X Y WIDTH HEIGHT COLUMNS COLOURS)");
  defun (env, "a2ui-raster-module-save", 5, 5, Fsave,
         "Return a copy of a region of TARGET, kept by the module."
         "\n\n(fn TARGET X Y WIDTH HEIGHT)");
  defun (env, "a2ui-raster-module-restore", 6, 6, Frestore,
         "Put SAVED back into TARGET at X, Y."
         "\n\n(fn TARGET SAVED X Y WIDTH HEIGHT)");
  defun (env, "a2ui-raster-module-saved-pixels", 1, 1, Fsaved_pixels,
         "Return the pixels of SAVED as a vector.\n\n(fn SAVED)");

  emacs_value feature = env->intern (env, "a2ui-raster-module");
  env->funcall (env, env->intern (env, "provide"), 1, &feature);
  return pending (env) ? 3 : 0;
}

/* a2ui-raster-module.c ends here */
