;;; a2ui-canvas.el --- Canvas renderer for A2UI surfaces (Emacs 32) -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; Maintainer: Chaz Straney <chaz.straney@gmail.com>
;; URL: https://github.com/chazu/a2ui.el
;; Keywords: tools, multimedia
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; The canvas renderer draws a whole A2UI surface as pixels into
;; Emacs 32 canvas images (docs/canvas-renderer.md).  This file holds
;; the loader of the native module that measures text with Pango and
;; paints a draw list with Cairo, and the view: the surface buffer,
;; its strips, the theme from faces and the render loop.
;;
;; The view (sections 2, 6, 7 and 8 of the design):
;;
;; - `a2ui-canvas-show-surface' shows a surface in a buffer named
;;   *a2ui: ID*, in `a2ui-canvas-mode' with `a2ui-surface-mode' on.
;; - The surface is a stack of canvas images, one per buffer line,
;;   each `a2ui-canvas-strip-height' logical pixels tall.  Emacs
;;   scrolls them like lines.
;; - The session's `on-change-fn' marks the view dirty and schedules
;;   one render on a zero-delay timer.  The render lays the surface
;;   out again (`a2ui-canvas-layout-surface'), cuts the draw list
;;   into strips, and repaints and refreshes only the strips whose
;;   ops changed.
;; - The canvas style sets colours and fonts.  A theme change or
;;   a text scale change repaints every strip.
;; - `a2ui-canvas-insert-surface' puts the same strips inside another
;;   buffer, such as a chat buffer, as read-only lines with the
;;   surface's keys as their `keymap' property.
;; - `a2ui-surface-toggle-renderer' shows a surface with vui instead,
;;   in the same place, and back.  `a2ui-renderer', in `a2ui', chooses
;;   the renderer of a new surface.
;;
;; Input (section 5 of the design):
;;
;; - Focus is the key of one interactive node.  TAB and S-TAB move it
;;   in document order, the order of vui's buttons and fields.  A new
;;   layout keeps it by key.  A ring marks the focused node.
;;   Point stays on the line of its strip, so Emacs scrolls to it.
;; - RET and SPC press a Button or toggle a CheckBox, as a click does.
;;   RET also opens a menu ChoicePicker or a DateTimeInput's picker,
;;   as vui does.  The arrow keys step a Slider, switch Tabs, and move
;;   between a ChoicePicker's options.  A control of another catalog,
;;   such as a Diff's Accept button or a Section's heading, does what
;;   its :activate function does.  A click is hit-tested against the
;;   layout's boxes, at the pixel that `posn-image' and
;;   `posn-object-x-y' give.  A click on a Slider's track sets it.  A
;;   click on a link in styled text, such as an Org link in OrgText,
;;   opens the link.
;; - A Modal opens as a card over the surface, with a scrim under it.
;;   Focus stays in the card.  ESC, the card's close button and a
;;   click on the scrim close it.
;; - The mode sets `track-mouse', and a mouse movement marks the
;;   interactive node under the mouse.  Only the strips of the old
;;   and the new mark are repainted.
;; - Each strip's :map has a hot spot per interactive box, for the
;;   hand pointer and a tooltip.
;; - The focused TextField is edited in place.  A hidden buffer holds
;;   its value, point and mark, and `a2ui-canvas-field-mode' runs the
;;   editing commands there.  Each command writes the value to the
;;   data model, and the field is painted with a caret and the region.
;;
;; Charts, Heatmaps and Diagrams (section 9 of the design):
;;
;; - The layout paints them with draw ops, so a chart whose data
;;   changes repaints only the strips it covers.
;; - When one has focus, the keys of its vui commands in `a2ui-emacs'
;;   (n, p, the arrows, <home>, <end> and ?) move the focus between
;;   its data, which has a ring in the `link' colour, and RET sends
;;   its action for the focused datum.  A click sends it for the
;;   datum under the mouse, found as vui finds it, with
;;   `a2ui-chart-hit' or `a2ui-chart-heatmap-hit'.
;; - A Diagram the module cannot paint, because it was built without
;;   librsvg, is a native SVG image on a buffer line of its own,
;;   between two strips.  A strip then ends at the image's top, and
;;   the next starts at its bottom.
;;
;; The module's source is module/a2ui-canvas-module.c.  Build it with
;; `make canvas-module' in a checkout, or with
;; M-x a2ui-canvas-module-compile, which needs a C compiler,
;; pkg-config, and the development files of Cairo and Pango.  It is
;; written next to this file as a2ui-canvas-module plus
;; `module-file-suffix'.  No Lisp file may have that base name: `load'
;; tries the module suffix before .elc and .el.
;;
;; The module defines these functions.  Sizes are logical pixels,
;; except the W and H of a target, which are device pixels.
;;
;; - (a2ui-canvas-module-version): the interface version.
;; - (a2ui-canvas-measure TEXT FONT WIDTH) => [W H BASELINE LINES].
;;   FONT is a Pango font description string, such as "Sans 13px".
;;   WIDTH 0 means no wrapping.
;; - (a2ui-canvas-measure-rich TEXT SPANS FONT WIDTH) => the same, for
;;   TEXT styled by SPANS, a vector of [START END ATTRS] as in the
;;   `rich' op.
;; - (a2ui-canvas-index-at TEXT FONT WIDTH X Y &optional SPANS) => a
;;   character index.  SPANS styles TEXT as in a `rich' op.
;; - (a2ui-canvas-caret TEXT FONT WIDTH INDEX) => [X Y H].
;; - (a2ui-canvas-paint TARGET W H SCALE OPS &optional CLIP) paints
;;   the draw list OPS, scaled by SCALE.  The ops are listed in the
;;   module's source.
;; - (a2ui-canvas-image BYTES) decodes an image into a handle for an
;;   `image' op, or returns nil.  PNG always decodes; JPEG, GIF and
;;   WebP when the module was built with gdk-pixbuf (see
;;   (a2ui-canvas-image-formats)).
;; - (a2ui-canvas-buffer W H &optional PIXELS) makes a module-owned
;;   pixel buffer, a target for tests and benchmarks on any Emacs, and
;;   the handle of an `image' op.  PIXELS, ARGB fixnums, fill it.
;; - (a2ui-canvas-svg STRING) parses an SVG document with librsvg and
;;   returns the handle of an `svg' op.  It needs a module built with
;;   librsvg: see (a2ui-canvas-module-svg-supported).
;; - (a2ui-canvas-image-size HANDLE) => (W . H), for a handle of any
;;   of these three kinds.
;; - (a2ui-canvas-write-png TARGET W H FILE) and
;;   (a2ui-canvas-pixel TARGET X Y) read a target back.
;;
;; A TARGET is a canvas image spec or a module buffer.
;; `a2ui-canvas-available-p' tells whether a frame can show canvases
;; painted by the module.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'color)
(require 'mwheel)
(require 'face-remap)
(require 'a2ui-core)
(require 'a2ui-raster)
(require 'a2ui-canvas-layout)
(require 'a2ui-vui)
(require 'a2ui-emacs)

(defgroup a2ui-canvas nil
  "The canvas renderer of A2UI surfaces."
  :group 'a2ui
  :prefix "a2ui-canvas-")

;;;; The native module

(defcustom a2ui-canvas-module-auto-load t
  "Whether to load the native canvas module when it has been compiled.
When non-nil, `a2ui-canvas-module-p' loads the module that
`a2ui-canvas-module-compile' or `make canvas-module' wrote, the first
time it is called, if that file exists."
  :type 'boolean
  :group 'a2ui-canvas)

(defcustom a2ui-canvas-module-compile-flags '("-O2" "-fPIC" "-shared")
  "Flags `a2ui-canvas-module-compile' gives the C compiler.
The include directory of emacs-module.h, the flags pkg-config gives
for Cairo and Pango, the output file and the source are added to
them.  emacs-module.h is found as for the raster module: see
`a2ui-raster-module-include-directories'."
  :type '(repeat string)
  :group 'a2ui-canvas)

(defconst a2ui-canvas--module-version 3
  "The interface version the native canvas module must report.
It is A2UI_CANVAS_MODULE_VERSION in module/a2ui-canvas-module.c; a
module built from another version is not used.")

(defconst a2ui-canvas--module-packages '("cairo" "pangocairo")
  "The pkg-config packages the canvas module is built against.")

(defconst a2ui-canvas--module-svg-package "librsvg-2.0"
  "The pkg-config package that lets the canvas module paint SVG.
The module is built with it, and with -DA2UI_HAVE_RSVG, when
pkg-config finds it.")

(defconst a2ui-canvas--directory
  (and (or load-file-name buffer-file-name)
       (file-name-directory (or load-file-name buffer-file-name)))
  "The directory a2ui-canvas was loaded from.")

(defvar a2ui-canvas--module-tried nil
  "Non-nil once the module has been looked for this session.")

;; Defined by module/a2ui-canvas-module.c, once it is loaded.
(declare-function a2ui-canvas-module-version nil ())
(declare-function a2ui-canvas-module-canvas-supported nil ())
(declare-function a2ui-canvas-measure nil (text font width))
(declare-function a2ui-canvas-measure-rich nil (text spans font width))
(declare-function a2ui-canvas-index-at nil (text font width x y &optional spans))
(declare-function a2ui-canvas-caret nil (text font width index))
(declare-function a2ui-canvas-paint nil (target w h scale ops &optional clip))
(declare-function a2ui-canvas-buffer nil (w h &optional pixels))
(declare-function a2ui-canvas-svg nil (string))
(declare-function a2ui-canvas-image-size nil (handle))
(declare-function a2ui-canvas-module-svg-supported nil ())
(declare-function a2ui-canvas-write-png nil (target w h file))
(declare-function a2ui-canvas-pixel nil (target x y))
(declare-function a2ui-canvas-image nil (bytes))
(declare-function a2ui-canvas-image-formats nil ())

(defun a2ui-canvas--directory ()
  "Return the directory of a2ui's files, which holds module/."
  (or a2ui-canvas--directory
      (let ((file (locate-library "a2ui-canvas")))
        (and file (file-name-directory file)))
      default-directory))

(defun a2ui-canvas-module-file ()
  "Return the file the native canvas module is compiled to, or nil.
It is nil when this Emacs cannot load modules."
  (and (bound-and-true-p module-file-suffix)
       (expand-file-name (concat "a2ui-canvas-module" module-file-suffix)
                         (a2ui-canvas--directory))))

(defun a2ui-canvas-module-load (&optional noerror)
  "Load the compiled canvas module, and return non-nil if it is loaded.
Signal an error when it cannot be loaded, unless NOERROR."
  (or (featurep 'a2ui-canvas-module)
      (let ((file (a2ui-canvas-module-file)))
        (condition-case err
            (cond ((not (and file (fboundp 'module-load)))
                   (error "This Emacs cannot load dynamic modules"))
                  ((not (file-exists-p file))
                   (error "No canvas module at %s; see `a2ui-canvas-module-compile'"
                          file))
                  (t (module-load file)
                     (featurep 'a2ui-canvas-module)))
          (error (unless noerror (signal (car err) (cdr err)))
                 nil)))))

(defun a2ui-canvas-module-p ()
  "Return non-nil when the canvas module is loaded and its version matches.
It is loaded the first time here when `a2ui-canvas-module-auto-load'
is non-nil and the compiled file exists."
  (and (or (featurep 'a2ui-canvas-module)
           (and a2ui-canvas-module-auto-load
                (not a2ui-canvas--module-tried)
                (progn (setq a2ui-canvas--module-tried t)
                       (a2ui-canvas-module-load t))))
       (fboundp 'a2ui-canvas-module-version)
       (eql (a2ui-canvas-module-version) a2ui-canvas--module-version)))

(defun a2ui-canvas-unavailable-reason (&optional frame)
  "Return why FRAME cannot show canvas surfaces, a string, or nil if it can.
FRAME defaults to the selected frame.  See `a2ui-canvas-available-p'."
  (cond ((not (display-graphic-p frame)) "the frame is not graphical")
        ((not (image-type-available-p 'canvas))
         "this Emacs has no canvas images (they need Emacs 32)")
        ((not (fboundp 'canvas-refresh)) "this Emacs has no `canvas-refresh'")
        ((not (a2ui-canvas-module-p))
         "the canvas module is not built, or is of another version; \
run `make canvas-module' or M-x a2ui-canvas-module-compile")
        ((not (a2ui-canvas-module-canvas-supported))
         "the canvas module was built against an emacs-module.h without canvases")))

(defun a2ui-canvas-available-p (&optional frame)
  "Return non-nil when FRAME can show surfaces painted by the canvas module.
FRAME defaults to the selected frame.  That needs a graphical
frame, an Emacs with canvas images and `canvas-refresh', and the
canvas module, loaded, of the right version, and built against an
emacs-module.h with canvas support.  `a2ui-canvas-unavailable-reason'
tells which of these is missing."
  (null (a2ui-canvas-unavailable-reason frame)))

;;;;; Compiling it

(defconst a2ui-canvas--module-pixbuf "gdk-pixbuf-2.0"
  "The optional pkg-config package the module decodes JPEG, GIF and WebP with.")

(defun a2ui-canvas--pkg-config-flags ()
  "Return the C flags and libraries of Cairo and Pango, from pkg-config.
When pkg-config also finds gdk-pixbuf, its flags and
-DA2UI_HAVE_PIXBUF are added, and the module decodes more image
formats than PNG.  When pkg-config finds librsvg too, its flags and
-DA2UI_HAVE_RSVG are added, so the module can paint SVG."
  (unless (executable-find "pkg-config")
    (user-error "The canvas module needs pkg-config; install it"))
  (let ((pixbuf (eql 0 (call-process "pkg-config" nil nil nil "--exists"
                                     a2ui-canvas--module-pixbuf)))
        (svg (eql 0 (call-process "pkg-config" nil nil nil "--exists"
                                  a2ui-canvas--module-svg-package))))
    (condition-case err
        (append
         (and pixbuf '("-DA2UI_HAVE_PIXBUF"))
         (and svg (list "-DA2UI_HAVE_RSVG"))
         (split-string-and-unquote
          (mapconcat #'identity
                     (apply #'process-lines "pkg-config" "--cflags" "--libs"
                            (append a2ui-canvas--module-packages
                                    (and pixbuf (list a2ui-canvas--module-pixbuf))
                                    (and svg (list a2ui-canvas--module-svg-package))))
                     " ")))
      (error (user-error "Pkg-config found no Cairo or Pango development files: %s"
                         (error-message-string err))))))

(declare-function compilation-mode "compile" (&optional name-of-mode))

(defun a2ui-canvas-module-compile ()
  "Compile a2ui's native canvas module, and load it.
The C compiler is $CC, or else cc, gcc or clang.  It gets
`a2ui-canvas-module-compile-flags', the directory of emacs-module.h
\(see `a2ui-raster-module-include-directories'), and the flags of
Cairo and Pango from pkg-config, and those of librsvg when
pkg-config finds it, so Diagrams paint on the canvas.  The module is
written next to a2ui's Lisp files, named for `module-file-suffix',
and loaded.  It
paints canvas images on Emacs 32 and later, when built against
Emacs 32's emacs-module.h.  On older Emacsen it loads, and only
paints into its own buffers.  A module loaded already stays in use
until Emacs restarts."
  (interactive)
  (let* ((output (or (a2ui-canvas-module-file)
                     (user-error "This Emacs cannot load dynamic modules")))
         (dir (a2ui-canvas--directory))
         (source (expand-file-name "module/a2ui-canvas-module.c" dir))
         (cc (or (getenv "CC")
                 (cl-find-if #'executable-find '("cc" "gcc" "clang"))
                 (user-error "No C compiler found: install one, or set CC")))
         (include (or (a2ui-raster-module--include-directory)
                      (user-error "No emacs-module.h found: add its directory to `a2ui-raster-module-include-directories'")))
         (temp (concat output ".new"))
         (command (append (split-string-and-unquote cc)
                          a2ui-canvas-module-compile-flags
                          (list (concat "-I" include) "-o" temp source)
                          (a2ui-canvas--pkg-config-flags)
                          '("-lm")))
         (loaded (featurep 'a2ui-canvas-module)))
    (unless (file-exists-p source)
      (user-error "The module's source is missing: %s" source))
    (require 'compile)
    (with-current-buffer (get-buffer-create "*a2ui canvas module*")
      (let ((inhibit-read-only t)
            (default-directory dir))
        (erase-buffer)
        (compilation-mode)
        (insert (format "Compiling a2ui's canvas module against %s\n"
                        (expand-file-name "emacs-module.h" include))
                (mapconcat #'shell-quote-argument command " ") "\n")
        (unless (eql 0 (apply #'call-process (car command) nil t t (cdr command)))
          (insert "Compilation failed\n")
          (display-buffer (current-buffer))
          (user-error "Compiling a2ui's canvas module failed; see *a2ui canvas module*"))
        ;; Rename over the old file, never write into it: a loaded
        ;; module stays mapped.
        (rename-file temp output t)
        (insert "Compiled " output "\n")))
    (cond (loaded
           (message "Compiled %s; restart Emacs to use the new module" output))
          ((a2ui-canvas-module-load)
           (message "Compiled and loaded %s%s" output
                    (if (a2ui-canvas-module-canvas-supported) ""
                      " (canvases need Emacs 32 and its emacs-module.h)"))))
    output))

;;;; The view

(declare-function canvas-refresh "image.c" (image &optional reload-data))
(declare-function frame-scale-factor "frame.c" (&optional frame))

(defcustom a2ui-canvas-strip-height 128
  "The height of one canvas strip of a surface, in logical pixels.
A surface is a stack of strips, one per buffer line.  A change
repaints only the strips it touches, so smaller strips repaint less
on each change, and more strips cost more lines."
  :type 'natnum
  :group 'a2ui-canvas)

(defcustom a2ui-canvas-hidpi 'auto
  "Whether canvas surfaces paint at the frame's device scale.
When on, a strip is painted at `frame-scale-factor' and shown with
`:scale' set to its inverse, so text is sharp on a HiDPI (Retina)
screen.  When off, a strip is painted at 1x with `:scale' 1.

The value `auto' turns it on for Cairo builds (GTK, pgtk), and off
on NS (macOS): the NS port drops `:scale' on every canvas refresh,
so a 2x strip shows at double size, clipped.  Set it to t on an NS
Emacs that has the fix."
  :type '(choice (const :tag "On for Cairo builds, off on NS" auto)
                 (const :tag "Always" t)
                 (const :tag "Never" nil))
  :group 'a2ui-canvas)

(defvar a2ui-canvas-measure-function #'a2ui-canvas-layout-module-measure
  "The text measurer of canvas views.
It is called as (FN TEXT FONT WIDTH) and returns [W H BASELINE
LINES].  The default measures with the module, through a cache keyed
by (TEXT FONT WIDTH).  Tests bind it to
`a2ui-canvas-layout-fixed-measurer'.")

(cl-defstruct (a2ui-canvas-view (:constructor a2ui-canvas-view--make) (:copier nil))
  "The canvas view of one surface in its buffer.
STRIPS is a vector of (SPEC Y0 OPS): the canvas image spec of a
strip, its top in surface pixels, and the ops last painted into it.
WIDTH is the surface width in logical pixels, and SCALE the device
pixels per logical pixel the strips are painted at.  LAYOUT is the
last result of `a2ui-canvas-layout-surface', and NODES a table from
the key of each of its interactive nodes to the node.  FOCUS and
HOVER are the keys of the focused and the hovered node, or nil.
MODAL is the open Modal, drawn as a card over the surface, or nil:
a plist with :key, :id, :content and :scope, as
`a2ui-canvas-layout-surface' takes it, and :return, the key that had
focus before it opened.  THEME and FONTS are cached from the faces
until the next rebuild.

The other slots are for the TextField edited in place.  FIELD is the
hidden buffer that holds its value, point and mark, and FIELD-KEY
the key of the field, or nil when no field is edited.  FIELD-MODEL
is the value the field had in the data model when the hidden buffer
last took it or wrote it.  FIELD-SCROLL is how many pixels the text
is scrolled left so the caret shows, and FIELD-COMPOSING the text an
input method composes at point, or nil.

A strip whose OPS are (native . X) is a line that shows a native
image, SPEC, X pixels from the left, in place of canvas strips: see
:slots in `a2ui-canvas-layout-surface'.

FOCUS-LINE is the index of the strip that held the focused node the
last time point followed it.

An inline view shows its surface inside another buffer, such as a
chat buffer, between the markers START and END.  NEWLINE is non-nil
when its text starts with a newline, because it was put in the middle
of a line.  PROPERTIES is a plist of more text properties for its
text, and KEYMAP the keymap of its text.  A view of a buffer of its
own has nil START."
  session surface-id buffer width scale strips layout nodes
  focus hover modal timer theme fonts
  field field-key field-model (field-scroll 0) field-composing
  focus-line start end newline properties keymap)

(defvar a2ui-canvas--views (make-hash-table :test 'eq :weakness 'key)
  "Canvas views by session: a table from surface id to view.")

(defvar-local a2ui-canvas--view nil
  "The canvas view of the surface in this buffer.")
(put 'a2ui-canvas--view 'permanent-local t)

(defvar a2ui-canvas--inline (make-hash-table :test 'eq :weakness 'key)
  "Inline canvas views by session: a list of views.")

(defvar-local a2ui-canvas--inline-views nil
  "The inline canvas views in this buffer.")

(defun a2ui-canvas-view (session surface-id)
  "Return the live canvas view of SESSION's SURFACE-ID, or nil."
  (when-let* ((views (gethash session a2ui-canvas--views))
              (view (gethash surface-id views)))
    (if (buffer-live-p (a2ui-canvas-view-buffer view))
        view
      (remhash surface-id views)
      nil)))

;;;;; Theme

(defun a2ui-canvas--colour (spec &optional frame)
  "Return colour SPEC as an opaque ARGB fixnum, or nil.
See `a2ui-canvas-layout-colour', which does the work on FRAME."
  (a2ui-canvas-layout-colour spec frame))

(defun a2ui-canvas--face-colour (face attribute &optional frame)
  "Return the ARGB colour of FACE's ATTRIBUTE on FRAME, or nil.
The value is read with inheritance."
  (a2ui-canvas--colour (face-attribute face attribute frame t) frame))

(defun a2ui-canvas--mix (from to fraction)
  "Return ARGB colour FROM moved towards TO by FRACTION, opaque."
  (let ((result #xFF000000))
    (dolist (shift '(16 8 0) result)
      (let ((a (logand (ash from (- shift)) 255))
            (b (logand (ash to (- shift)) 255)))
        (setq result (logior result
                             (ash (round (+ a (* fraction (- b a)))) shift)))))))

(defun a2ui-canvas--face-theme (&optional frame)
  "Return the theme plist of canvas surfaces from the faces on FRAME.
The keys are those of `a2ui-canvas-layout-default-theme', plus
:hover, :region and :cursor.  A colour that a face leaves
unspecified comes from that default theme."
  (let* ((default a2ui-canvas-layout-default-theme)
         (bg (or (a2ui-canvas--face-colour 'default :background frame)
                 (plist-get default :background)))
         (fg (or (a2ui-canvas--face-colour 'default :foreground frame)
                 (plist-get default :foreground)))
         (theme (list :background bg :foreground fg
                      :surface (a2ui-canvas--mix bg fg 0.035)
                      :border (a2ui-canvas--mix bg fg 0.18)
                      :on-accent bg)))
    (pcase-dolist (`(,key ,face ,attribute ,fallback)
                   `((:accent link :foreground ,(plist-get default :accent))
                     (:shadow shadow :foreground ,(plist-get default :shadow))
                     (:error error :foreground ,(plist-get default :error))
                     (:success success :foreground ,(plist-get default :success))
                     (:warning warning :foreground ,(plist-get default :warning))
                     (:hover highlight :background ,(a2ui-canvas--mix bg fg 0.08))
                     (:region region :background ,(a2ui-canvas--mix bg fg 0.2))
                     (:cursor cursor :background ,fg)))
      (setq theme (plist-put theme key (or (a2ui-canvas--face-colour face attribute frame)
                                           fallback))))
    theme))

(defcustom a2ui-canvas-style 'relay
  "Style for standalone and inline canvas surfaces.
Use `a2ui-canvas-set-style' to change every open canvas.
The `emacs' style keeps the original layout and follows Emacs faces."
  :type '(choice (const relay) (const margin) (const proof-sheet)
                 (const afterburn) (const emacs))
  :initialize #'custom-initialize-default
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'a2ui-canvas-rebuild-all)
           (a2ui-canvas-rebuild-all)))
  :group 'a2ui-canvas)

(defconst a2ui-canvas--styles
  '((relay
     :background #xFF10191F :foreground #xFFE4EEF0 :surface #xFF17252D
     :border #xFF66818C :accent #xFF66D9EF :shadow #xFF9DB3BC
     :warning #xFFFFC05C :error #xFFFF8075 :success #xFF76D6A0
     :track #xFF405661 :stripe #xFF15242C :table-head #xFF233640 :disabled #xFF243740
     :metrics (:margin 14 :gap 9 :row-gap 10 :card-radius 0
               :button-padding-y 5 :button-radius 0 :field-radius 0 :check-radius 0
               :chip-radius 0 :bar-width 162 :table-gap 32 :table-row-gap 6 :spark-step 12))
    (margin
     :metrics (:margin 18 :gap 10 :row-gap 10 :card-padding 13 :button-radius 4
               :bar-thickness 4 :table-row-gap 7 :table-gap 39 :spark-step 12))
    (proof-sheet
     :background #xFFFBF8EF :foreground #xFF28251F :surface #xFFF4EFDF
     :border #xFF928975 :accent #xFF174E84 :shadow #xFF696252
     :warning #xFF924609 :error #xFFA13128 :success #xFF216448
     :rule #xFFE1DBCE :disabled #xFFE5DECD
     :metrics (:margin 28 :gap 14 :row-gap 13 :card-radius 0 :card-padding 18
               :button-padding-y 8 :button-radius 2 :field-radius 1 :check-radius 1
               :chip-radius 2 :bar-thickness 3 :table-gap 36 :table-row-gap 9 :spark-step 12))
    (afterburn
     :background #xFF050507 :foreground #xFFFFFFFF :surface #xFF171417
     :border #xFFAC9083 :accent #xFFFF781E :shadow #xFFD6C8C2
     :warning #xFFFFD94D :error #xFFFF699A :success #xFF68FFBD
     :focus #xFF54F9FF :heading #xFFFF812E :table-head #xFFFF781E
     :table-ink #xFF050507 :track #xFF563623 :stripe #xFF1C1410 :disabled #xFF392B26
     :metrics (:margin 16 :gap 10 :row-gap 12 :card-radius 0 :card-padding 14
               :button-radius 0 :field-radius 0 :check-radius 0 :chip-radius 0
               :bar-width 162 :bar-thickness 10 :table-gap 30 :table-row-gap 8 :spark-step 12)))
  "Canvas palettes and spacing overrides.  Margin inherits its palette.")

(defun a2ui-canvas-set-style (style)
  "Apply STYLE to all canvas views for this Emacs session."
  (interactive
   (list (intern (completing-read "Canvas style: " (cons 'emacs (mapcar #'car a2ui-canvas--styles))
                                 nil t nil nil (symbol-name a2ui-canvas-style)))))
  (unless (or (eq style 'emacs) (assq style a2ui-canvas--styles))
    (user-error "Unknown canvas style: %S" style))
  (setopt a2ui-canvas-style style))

(defun a2ui-canvas--chart-palette (theme)
  "Derive chart, heatmap and diagram colours from THEME."
  (a2ui-chart-theme
   (lambda (face attribute)
     (when-let* ((role (pcase face
                         ('default attribute)
                         ((or 'shadow 'a2ui-tone-muted) :shadow)
                         ('cursor :focus)
                         ('font-lock-keyword-face :accent)
                         ('a2ui-tone-success :success)
                         ('a2ui-tone-warning :warning)
                         ('a2ui-tone-error :error))))
       (format "#%06x" (logand #xFFFFFF (plist-get theme role)))))))

(defun a2ui-canvas-theme (&optional frame)
  "Return the active style's palette and layout settings for FRAME."
  (let* ((style a2ui-canvas-style)
         (preset (cdr (assq style a2ui-canvas--styles))))
    (if (null preset)
        (a2ui-canvas--face-theme frame)
      (let* ((faces (and (eq style 'margin) (a2ui-canvas--face-theme frame)))
             (theme (append (list :style style) preset faces nil))
             (bg (plist-get theme :background))
             (fg (plist-get theme :foreground))
             (accent (plist-get theme :accent)))
        (cl-flet ((ensure (role colour)
                    (unless (plist-member theme role)
                      (setq theme (plist-put theme role colour)))))
          (ensure :on-accent bg)
          (ensure :cursor fg)
          (ensure :focus fg)
          (ensure :region (a2ui-canvas--mix bg accent 0.3))
          (ensure :hover (a2ui-canvas--mix bg accent 0.7))
          (ensure :selection (a2ui-canvas--mix bg accent 0.15))
          (ensure :disabled (a2ui-canvas--mix bg fg 0.12)))
        (if faces theme
          (plist-put theme :chart (a2ui-canvas--chart-palette theme)))))))

(defun a2ui-canvas--style-fonts (frame)
  "Return unscaled font roles for the current canvas style on FRAME."
  (let* ((mac (eq system-type 'darwin))
         (mono (if mac "Menlo" "Monospace"))
         (sans (if mac "Helvetica Neue" "Sans"))
         (serif (if mac "Georgia" "Serif")))
    (pcase a2ui-canvas-style
      ('emacs (a2ui-canvas-layout-default-fonts frame))
      ('margin (append (a2ui-canvas-layout-default-fonts frame)
                       `(:caption (,mono normal normal 12))))
      ('proof-sheet
       `(:prose (,sans normal normal 15) :code (,mono normal normal 14)
         :body (,serif normal normal 17) :org (,serif normal normal 17)
         :title (,serif bold normal 27)
         :compact-title (,serif bold normal 21) :heading (,serif bold normal 20)
         :caption (,mono normal normal 12)))
      (_
       `(:prose (,mono normal normal 13) :code (,mono normal normal 13)
         :title (,mono bold normal 18) :caption (,mono bold normal 12))))))

(defun a2ui-canvas--fonts (&optional frame)
  "Return the fonts plist of the current buffer's surface on FRAME.
Scale the fonts of `a2ui-canvas-style' by
the buffer's `text-scale-mode-amount'."
  (let ((fonts (a2ui-canvas--style-fonts frame))
        (factor (if (and (bound-and-true-p text-scale-mode)
                         (/= text-scale-mode-amount 0))
                    (expt text-scale-mode-step text-scale-mode-amount)
                  1)))
    (if (eql factor 1)
        fonts
      (cl-loop for (key spec) on fonts by #'cddr
               append (list key (append (butlast spec)
                                        (list (max 1 (round (* factor (nth 3 spec)))))))))))

;;;;; Geometry

(defun a2ui-canvas--window (buffer)
  "Return the window whose width BUFFER's surface takes, or nil.
That is the selected window when it shows BUFFER, else another
window on a graphic frame that shows it.  Windows on text frames do
not count: there the buffer shows the strips' placeholder text."
  (let ((windows (seq-filter (lambda (w) (display-graphic-p (window-frame w)))
                             (get-buffer-window-list buffer nil t))))
    (if (memq (selected-window) windows) (selected-window) (car windows))))

(defun a2ui-canvas--width (view window)
  "Return the logical width VIEW's surface takes in WINDOW.
It is WINDOW's body width, at most `a2ui-canvas-max-width'.  Without
a window, it is VIEW's last width, or else that maximum."
  (max 1 (min a2ui-canvas-max-width
              (if window
                  (window-body-width window t)
                (or (a2ui-canvas-view-width view) a2ui-canvas-max-width)))))

(defun a2ui-canvas--hidpi-p (frame)
  "Return non-nil when strips on FRAME paint at the device scale.
See `a2ui-canvas-hidpi'."
  (and (display-graphic-p frame)
       (pcase a2ui-canvas-hidpi
         ('auto (and (featurep 'cairo) (not (eq (window-system frame) 'ns))))
         ('nil nil)
         (_ t))))

(defun a2ui-canvas--scale (frame)
  "Return the device pixels per logical pixel strips on FRAME paint at."
  (if (and (a2ui-canvas--hidpi-p frame) (fboundp 'frame-scale-factor))
      (let ((factor (frame-scale-factor frame)))
        (if (and (numberp factor) (> factor 0)) factor 1))
    1))

;;;;; Strips

(defun a2ui-canvas--spec (width height scale &optional map)
  "Return a fresh canvas spec for a strip of WIDTH by HEIGHT at SCALE.
WIDTH and HEIGHT are logical pixels.  The canvas has WIDTH times
SCALE by HEIGHT times SCALE device pixels, and shows at the logical
size.  Its :id is a new uninterned symbol, so the spec is never
`equal' to another one, and Emacs gives it a canvas of its own.
MAP, when non-nil, is the spec's :map of hot spots."
  (append (list 'image :type 'canvas
                :id (make-symbol "a2ui-strip")
                :data-width (ceiling (* width scale))
                :data-height (ceiling (* height scale))
                :scale (if (eql scale 1) 1 (/ 1.0 scale))
                :ascent 'center)
          (and map (list :map map))))

(defconst a2ui-canvas--area 'a2ui-canvas-area
  "The id of every hot spot in a strip's :map.
A click on a hot spot is the key sequence of this id and the
click.  `a2ui-canvas-area-map' holds the mouse events after the id,
and `a2ui-canvas-mode-map' binds the id to that keymap.")

(defun a2ui-canvas--help-echo (node &optional key)
  "Return the tooltip of interactive NODE, or of its part KEY.
It is NODE's :help-echo, else what the part or the command does,
else NODE's label or text, else its type."
  (let* ((part (and key (a2ui-canvas-layout-node-part node key)))
         (label (or (a2ui-canvas-layout--prop node :help-echo)
                    (pcase (nth 1 part)
                      ('option (plist-get (nth 3 part) :label))
                      ('tab (plist-get (nth 3 part) :title))
                      ('filter "Filter the options")
                      ('minus "Smaller")
                      ('plus "Larger")
                      ('value (format "%s to %s; click to set, ←/→ step, RET to type"
                                      (a2ui-canvas-layout--prop node :lo)
                                      (a2ui-canvas-layout--prop node :hi))))
                    (pcase (a2ui-canvas-layout--prop node :command)
                      (`(url ,url) url)
                      (`(close) "Close"))
                    (a2ui-canvas-layout--prop node :label)
                    (a2ui-canvas-layout--prop node :string)
                    "")))
    (if (string-empty-p label)
        (a2ui-canvas-node-type node)
      label)))

(defun a2ui-canvas--strip-map (view y0 width height)
  "Return the :map of VIEW's strip from Y0 to Y0 + HEIGHT, or nil.
It has one rect hot spot per interactive box that meets the strip,
in strip pixels, with the hand pointer and a tooltip.  WIDTH is the
strip's width."
  (let ((end (+ y0 height)) map)
    (pcase-dolist (`(,key ,_type ,box) (plist-get (a2ui-canvas-view-layout view) :interactive))
      (pcase-let ((`[,x ,y ,w ,h] box))
        (when (and (< y end) (> (+ y h) y0) (> w 0))
          (push (list (cons 'rect (cons (cons (max 0 x) (max 0 (- y y0)))
                                        (cons (min width (+ x w)) (min height (- (+ y h) y0)))))
                      a2ui-canvas--area
                      (list 'pointer 'hand
                            'help-echo (if-let* ((node (gethash key (a2ui-canvas-view-nodes view))))
                                           (a2ui-canvas--help-echo node key)
                                         "")))
                map))))
    (nreverse map)))

(defun a2ui-canvas--strip-ops (ops y0 width height background)
  "Return the ops of the strip from Y0 to Y0 + HEIGHT, a vector.
OPS is the layout's vector of (BOX . OP).  The strip's ops are an
opaque BACKGROUND rect of WIDTH by HEIGHT, then every op whose box
meets the strip, moved up by Y0."
  (let ((end (+ y0 height))
        (out (list `[translate 0 ,(- y0)]
                   `[rect 0 0 ,width ,height ,background])))
    (seq-doseq (entry ops)
      (let* ((box (car entry))
             (top (aref box 1))
             (bottom (+ top (max 1 (aref box 3)))))
        (when (and (< top end) (> bottom y0))
          (push (cdr entry) out))))
    (push [untranslate] out)
    (vconcat (nreverse out))))

(defun a2ui-canvas--placeholder (view index count)
  "Return the text under strip INDEX of COUNT strips of VIEW.
A text frame shows it in place of the strip's image."
  (if (= index 0)
      (format "[A2UI surface %s: it needs a graphic frame (part 1 of %d)]"
              (a2ui-canvas-view-surface-id view) count)
    (format "[part %d of %d]" (1+ index) count)))

(defun a2ui-canvas--strips-text (view)
  "Return the text of VIEW's strips, one line per strip.
Each line shows its strip's image, and has the strip's index as its
`a2ui-canvas-strip' property.  A surface without strips shows a
waiting message."
  (let* ((strips (a2ui-canvas-view-strips view))
         (count (length strips))
         (lines nil))
    (if (= count 0)
        (propertize "Waiting for agent…" 'face 'shadow)
      (dotimes (i count)
        (let ((strip (aref strips i)))
          (push (concat
                 (when (and (a2ui-canvas--native-p strip) (> (cdr (nth 2 strip)) 0))
                   (propertize " " 'display `(space :width (,(cdr (nth 2 strip))))
                               'a2ui-canvas-strip i 'rear-nonsticky t))
                 (propertize (a2ui-canvas--placeholder view i count)
                             'display (car strip)
                             'a2ui-canvas-strip i
                             'rear-nonsticky t))
                lines)))
      (mapconcat #'identity (nreverse lines) "\n"))))

(defun a2ui-canvas--insert-strips (view)
  "Put VIEW's strips in its buffer, one line per strip.
A view of a buffer of its own fills the buffer, and keeps point's
line.  An inline view replaces its region: see
`a2ui-canvas--insert-inline'."
  (if (a2ui-canvas-view-start view)
      (a2ui-canvas--insert-inline view)
    (let* ((inhibit-read-only t)
           (line (line-number-at-pos))
           (windows (mapcar (lambda (w) (cons w (with-current-buffer (window-buffer w)
                                                   (line-number-at-pos (window-start w)))))
                            (get-buffer-window-list (current-buffer) nil t))))
      (erase-buffer)
      (insert (a2ui-canvas--strips-text view))
      (goto-char (point-min))
      (forward-line (1- line))
      (pcase-dolist (`(,window . ,start) windows)
        (set-window-start window (save-excursion (goto-char (point-min))
                                                 (forward-line (1- start))
                                                 (point))
                          t)))))

(defun a2ui-canvas--native-p (strip)
  "Return non-nil when STRIP is a line with a native image, not a canvas."
  (eq (car-safe (nth 2 strip)) 'native))

(defun a2ui-canvas--cuts (height slots)
  "Return (Y0 H SLOT) for each line of a surface HEIGHT pixels high.
SLOTS are the layout's :slots, (Y H SPEC X) by Y.  Each slot is a
line of its own, and SLOT is it; the rest is cut into canvas strips
of at most `a2ui-canvas-strip-height' pixels, whose SLOT is nil.  A
slot that overlaps the one before it is left out."
  (let ((step (max 1 a2ui-canvas-strip-height)) (y 0) (cuts nil))
    (cl-flet ((fill-to (top)
                (while (< y top)
                  (let ((h (min step (- top y))))
                    (push (list y h nil) cuts)
                    (setq y (+ y h))))))
      (dolist (slot slots)
        (when (and (>= (car slot) y) (> (nth 1 slot) 0))
          (fill-to (car slot))
          (push (list y (nth 1 slot) slot) cuts)
          (setq y (+ y (nth 1 slot)))))
      (fill-to height))
    (nreverse cuts)))

(defun a2ui-canvas--strips (view width height scale)
  "Return the strips of VIEW's surface of WIDTH by HEIGHT at SCALE.
VIEW's layout is the new one, but its width and scale are the old.
A strip keeps its spec when the width, the scale, its top, its own
height and its :map stay the same.  Otherwise it gets a new spec,
whose ops are nil, so that it is painted.  A new map needs a new
spec, because the map is part of the key of Emacs's image cache.  A
slot of the layout is a native line, (SPEC Y0 (native . X))."
  (let* ((old (a2ui-canvas-view-strips view))
         (same (and (eql width (a2ui-canvas-view-width view))
                    (eql scale (a2ui-canvas-view-scale view))))
         (cuts (if (> height 0)
                   (a2ui-canvas--cuts height (plist-get (a2ui-canvas-view-layout view) :slots))
                 nil))
         (strips (make-vector (length cuts) nil)))
    (cl-loop
     for (y0 h slot) in cuts for i from 0
     do (let ((strip (and same old (< i (length old)) (aref old i))))
          (aset strips i
                (if slot
                    (let ((ops (cons 'native (nth 3 slot))))
                      (if (and strip (eql (nth 1 strip) y0) (equal (car strip) (nth 2 slot))
                               (equal (nth 2 strip) ops))
                          strip
                        (list (nth 2 slot) y0 ops)))
                  (let ((map (a2ui-canvas--strip-map view y0 width h)))
                    (if (and strip (not (a2ui-canvas--native-p strip))
                             (eql (nth 1 strip) y0)
                             (eql (plist-get (cdar strip) :data-height) (ceiling (* h scale)))
                             (equal (plist-get (cdar strip) :map) map))
                        strip
                      (list (a2ui-canvas--spec width h scale map) y0 nil)))))))
    strips))

(defun a2ui-canvas--strip-height (view index)
  "Return the height of strip INDEX of VIEW, in logical pixels."
  (let ((strips (a2ui-canvas-view-strips view)))
    (- (if (< (1+ index) (length strips))
           (nth 1 (aref strips (1+ index)))
         (plist-get (a2ui-canvas-view-layout view) :height))
       (nth 1 (aref strips index)))))

(defun a2ui-canvas--strip-index (view y)
  "Return the index of VIEW's strip that holds surface pixel row Y, or nil."
  (let ((strips (a2ui-canvas-view-strips view)) (found nil))
    (dotimes (i (length strips))
      (when (<= (nth 1 (aref strips i)) y) (setq found i)))
    found))

;;;;; Rendering

(defun a2ui-canvas--paint-strip (strip ops width height scale)
  "Paint OPS into STRIP, of WIDTH by HEIGHT logical pixels at SCALE.
Then refresh it on screen, and remember OPS as STRIP's ops.  If the
paint fails, STRIP's ops become nil, so that a later render paints
it again, and no error is signalled.  A strip whose canvas is not
displayed yet fails silently.  Other errors show a message."
  (let ((spec (car strip)))
    (condition-case err
        (progn
          ;; On Emacs 32 (NS GUI and batch, checked 2026-12-05),
          ;; `canvas_data' makes the canvas for a spec that was never
          ;; displayed, and its pixels stay when Emacs first shows it.
          ;; So this paint does not need the display.  The module
          ;; still signals "Not a canvas, or not displayed yet" when
          ;; `canvas_data' gives NULL, as section 1.4 of the design
          ;; says older builds do, and the handler below catches that.
          (a2ui-canvas-paint spec (ceiling (* width scale)) (ceiling (* height scale))
                             scale ops)
          (canvas-refresh spec)
          (setf (nth 2 strip) ops))
      (error
       (setf (nth 2 strip) nil)
       (unless (string-match-p "not displayed" (error-message-string err))
         (message "A2UI canvas: cannot paint a strip: %s"
                  (error-message-string err)))))))

(defun a2ui-canvas-render (view)
  "Render VIEW now: lay its surface out and repaint its changed strips.
When the surface was deleted, kill VIEW's buffer instead.  An inline
view puts a line saying so in place of its strips, and one whose
text is gone from its buffer is forgotten.

Each strip's ops are compared with `equal' to those last painted
into it, and only strips whose ops differ are painted and
refreshed.  New strips are put in the buffer and, when a window
shows it, displayed before they are painted, for builds that make a
canvas's pixels only when they first show it.  A strip whose paint
fails keeps nil ops, and the next render paints it."
  (when-let* ((timer (a2ui-canvas-view-timer view)))
    (cancel-timer timer)
    (setf (a2ui-canvas-view-timer view) nil))
  (let ((buffer (a2ui-canvas-view-buffer view)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((surface (a2ui-session-surface (a2ui-canvas-view-session view)
                                             (a2ui-canvas-view-surface-id view))))
          (cond ((not (a2ui-canvas-view-start view))
                 (if surface
                     (a2ui-canvas--render-surface view surface)
                   (kill-buffer buffer)))
                ((not (a2ui-canvas--inline-live-p view))
                 (a2ui-canvas--detach view))
                (surface (a2ui-canvas--render-surface view surface))
                (t (a2ui-canvas-remove-inline
                    view (propertize (format "Surface %s was deleted.\n"
                                             (a2ui-canvas-view-surface-id view))
                                     'face 'shadow)))))))))

(defun a2ui-canvas--render-surface (view surface)
  "Lay SURFACE out in VIEW, in its buffer, and repaint changed strips."
  (let* ((window (a2ui-canvas--window (current-buffer)))
         (frame (if window (window-frame window) (selected-frame)))
         (scale (a2ui-canvas--scale frame))
         (theme (or (a2ui-canvas-view-theme view)
                    (setf (a2ui-canvas-view-theme view) (a2ui-canvas-theme frame))))
         (fonts (or (a2ui-canvas-view-fonts view)
                    (setf (a2ui-canvas-view-fonts view) (a2ui-canvas--fonts frame))))
         (layout (let ((a2ui-canvas-layout-redraw-function
                        (lambda () (a2ui-canvas-schedule view))))
                   (a2ui-canvas-layout-surface
                    surface (a2ui-canvas--width view window)
                    :measure a2ui-canvas-measure-function
                    :theme theme :fonts fonts
                    :local (lambda (key default) (a2ui-vui-local surface key default))
                    :images (lambda (url) (a2ui-canvas--image-for surface url))
                    :modal (a2ui-canvas--live-modal view surface))))
         (width (plist-get layout :width))
         (height (plist-get layout :height))
         (old (a2ui-canvas-view-strips view))
         (nodes (make-hash-table :test 'equal))
         strips)
    (dolist (root (list (plist-get layout :root) (plist-get layout :modal)))
      (when root
        (a2ui-canvas-layout-walk
         root (lambda (node)
                (dolist (entry (a2ui-canvas-layout-node-interactive node))
                  (puthash (car entry) node nodes))))))
    (setf (a2ui-canvas-view-layout view) layout
          (a2ui-canvas-view-nodes view) nodes)
    (a2ui-canvas--field-update view)
    (setf strips (a2ui-canvas--strips view width height scale)
          (a2ui-canvas-view-width view) width
          (a2ui-canvas-view-scale view) scale
          (a2ui-canvas-view-strips view) strips)
    (unless (and old (= (length old) (length strips))
                 (cl-every #'eq old strips))
      (a2ui-canvas--insert-strips view)
      ;; Display the new strips before painting them.  Force it, so
      ;; pending input does not skip the redisplay.
      (when (and window (seq-some (lambda (s) (null (nth 2 s))) strips))
        (redisplay t)))
    (a2ui-canvas--paint-changed view)
    (a2ui-canvas--follow-focus view)
    (a2ui-canvas--update-keymap view)))

(defun a2ui-canvas--paint-changed (view)
  "Repaint the strips of VIEW whose ops changed since their last paint.
The ops are those of VIEW's last layout, then the hover mark and the
focus ring.  The layout is not done again."
  (let* ((layout (a2ui-canvas-view-layout view))
         (width (a2ui-canvas-view-width view))
         (scale (a2ui-canvas-view-scale view))
         (background (plist-get (a2ui-canvas-view-theme view) :background))
         (ops (vconcat (plist-get layout :ops) (a2ui-canvas--decorations view))))
    (let ((strips (a2ui-canvas-view-strips view)))
      (dotimes (i (length strips))
        (let ((strip (aref strips i)))
          (unless (a2ui-canvas--native-p strip)
            (let* ((y0 (nth 1 strip))
                   (h (a2ui-canvas--strip-height view i))
                   (strip-ops (a2ui-canvas--strip-ops ops y0 width h background)))
              (unless (equal strip-ops (nth 2 strip))
                (a2ui-canvas--paint-strip strip strip-ops width h scale)))))))))

(defun a2ui-canvas-schedule (view)
  "Render VIEW once, on a zero-delay timer.
More calls before the timer runs give no more renders."
  (unless (a2ui-canvas-view-timer view)
    (setf (a2ui-canvas-view-timer view)
          (run-at-time 0 nil #'a2ui-canvas-render view))))

(defun a2ui-canvas-rebuild (view)
  "Read VIEW's theme and fonts again, and repaint all its strips."
  (setf (a2ui-canvas-view-theme view) nil
        (a2ui-canvas-view-fonts view) nil)
  (seq-doseq (strip (a2ui-canvas-view-strips view))
    (setf (nth 2 strip) nil))
  (a2ui-canvas-schedule view))

(defun a2ui-canvas--buffer-views (buffer)
  "Return the canvas views in BUFFER: its own, and its inline views."
  (let ((own (buffer-local-value 'a2ui-canvas--view buffer)))
    (append (and own (list own))
            (buffer-local-value 'a2ui-canvas--inline-views buffer))))

(defun a2ui-canvas--all-views ()
  "Return every live canvas view, inline views included."
  (mapcan (lambda (buffer) (a2ui-canvas--buffer-views buffer)) (buffer-list)))

(defun a2ui-canvas-rebuild-all (&rest _)
  "Rebuild every canvas view, as after a theme change.
The cache of text measurements is cleared too."
  (a2ui-canvas-layout-clear-cache)
  (mapc #'a2ui-canvas-rebuild (a2ui-canvas--all-views)))

(defun a2ui-canvas--text-scale-changed ()
  "Rebuild the current buffer's canvas views after a text scale change."
  (mapc #'a2ui-canvas-rebuild (a2ui-canvas--buffer-views (current-buffer))))

(defun a2ui-canvas--window-changed (window)
  "Render the surfaces in WINDOW again if they need it.
That is when a surface's width or scale changed, or when a strip is
not painted, as after a paint that failed while the buffer was
hidden.  The surfaces are the view of WINDOW's buffer and its inline
views."
  (when-let* ((shown (a2ui-canvas--window (window-buffer window))))
    (dolist (view (a2ui-canvas--buffer-views (window-buffer window)))
      (unless (and (eql (a2ui-canvas--width view shown) (a2ui-canvas-view-width view))
                   (eql (a2ui-canvas--scale (window-frame shown))
                        (a2ui-canvas-view-scale view))
                   (not (seq-some (lambda (strip) (null (nth 2 strip)))
                                  (a2ui-canvas-view-strips view))))
        (a2ui-canvas-schedule view)))))

;;;;; Images

;; An Image follows the rules of vui's: `a2ui-vui-inline-images',
;; `a2ui-vui-image-hosts' and `a2ui-vui-image-max-bytes' decide what
;; is fetched, and vui's cache of fetched bytes is shared.  The
;; module decodes the bytes, and the handles are kept here by URL.

(defvar a2ui-canvas--images (make-hash-table :test 'equal)
  "Decoded images by URL: (TOKEN . RESULT).
TOKEN is the string of bytes RESULT was decoded from, or `data' for a
data: URL, whose bytes cannot change.  RESULT is (image HANDLE W H),
or nil when the bytes do not decode.")

(defconst a2ui-canvas--image-cache-size 64
  "How many decoded images to keep; the cache is emptied when full.")

(defun a2ui-canvas--decode-image (url token bytes)
  "Return (image HANDLE W H) for BYTES fetched from URL, or nil.
TOKEN is as in `a2ui-canvas--images'.  Bytes over
`a2ui-vui-image-max-bytes' are not decoded."
  (let ((hit (gethash url a2ui-canvas--images)))
    (if (and hit (eq (car hit) token))
        (cdr hit)
      (when (fboundp 'a2ui-canvas-image)
        (let ((result (when-let* (((stringp bytes))
                                  ((<= (length bytes) a2ui-vui-image-max-bytes))
                                  (handle (ignore-errors (a2ui-canvas-image bytes))))
                        (let ((size (a2ui-canvas-image-size handle)))
                          (list 'image handle (car size) (cdr size))))))
          (when (>= (hash-table-count a2ui-canvas--images) a2ui-canvas--image-cache-size)
            (clrhash a2ui-canvas--images))
          (puthash url (cons token result) a2ui-canvas--images)
          result)))))

(defun a2ui-canvas--image-arrived (surface)
  "Show the image fetched for SURFACE, in vui and on the canvas."
  (a2ui-vui-refresh surface)
  (mapc #'a2ui-canvas-schedule
        (a2ui-canvas--surface-views (a2ui-surface-session surface) (a2ui-surface-id surface))))

(defun a2ui-canvas--fetch-image (surface url)
  "Fetch the image at URL in the background, then render SURFACE again."
  (a2ui-vui--fetch-image url surface #'a2ui-canvas--image-arrived))

(defun a2ui-canvas--image-for (surface url)
  "Return what an Image of URL on SURFACE shows now.
The value is as `a2ui-canvas-layout-surface' takes it from its
image function: (image HANDLE W H), `loading', `ask' or nil.  An
http(s) URL that may be fetched without asking is fetched here."
  (when a2ui-vui-inline-images
    (cond
     ((string-prefix-p "data:" url)
      (a2ui-canvas--decode-image url 'data (and (not (eq (car (gethash url a2ui-canvas--images))
                                                         'data))
                                                (a2ui-vui--data-url-bytes url))))
     ((not (string-match-p "\\`https?://" url)) nil)
     (t
      (let ((data (a2ui-vui--cached-image url)))
        (cond ((stringp data) (a2ui-canvas--decode-image url data data))
              ((eq data 'loading) 'loading)
              ((eq data 'failed) nil)
              ((a2ui-vui--fetch-allowed-p url)
               (a2ui-canvas--fetch-image surface url)
               'loading)
              (t 'ask)))))))

;;;;; Input

;; Section 5.1 and 5.2 of the design.  Focus is the key of one
;; interactive node, and the focus order is the document order of
;; the layout's :interactive list, the order of vui's buttons and
;; fields.  Focus and hover survive a new layout by key.  Neither
;; lays the surface out again: they add ops on top of the layout's,
;; so only the strips those ops meet are repainted.

(defun a2ui-canvas--entry (view key)
  "Return the (KEY TYPE BOX) of interactive node KEY of VIEW, or nil."
  (and key (assoc key (plist-get (a2ui-canvas-view-layout view) :interactive))))

(defun a2ui-canvas--decorations (view)
  "Return the (BOX . OP) entries painted over VIEW's layout.
Draw hover inside the box and the focus ring outside it.
An active field also draws its text, region and caret."
  (let* ((theme (a2ui-canvas-view-theme view))
         (radius (or (plist-get (plist-get theme :metrics) :button-radius)
                     (a2ui-canvas-layout--metric :button-radius)))
         (offset (if (plist-get theme :style) 4 2))
         (focus (or (plist-get theme :focus) (plist-get theme :accent)
                    (plist-get a2ui-canvas-layout-default-theme :accent)))
         out)
    (when-let* ((entry (a2ui-canvas--entry view (a2ui-canvas-view-hover view))))
      (pcase-let ((`[,x ,y ,w ,h] (nth 2 entry)))
        (push (cons (nth 2 entry)
                    (vector 'rrect (+ x 1) (+ y 1) (- w 2) (- h 2) radius nil
                            (or (plist-get theme :hover) (plist-get theme :border)
                                (plist-get a2ui-canvas-layout-default-theme :border))
                            2))
              out)))
    (dolist (entry (a2ui-canvas--field-decorations view))
      (push entry out))
    (when-let* ((entry (a2ui-canvas--entry view (a2ui-canvas-view-focus view))))
      (pcase-let* ((`[,x ,y ,w ,h] (nth 2 entry))
                   (rx (- x offset)) (ry (- y offset))
                   (rw (+ w (* 2 offset))) (rh (+ h (* 2 offset))))
        (push (cons (vector (1- rx) (1- ry) (+ rw 2) (+ rh 2))
                    (vector 'rrect rx ry rw rh (if (zerop radius) 0 (+ radius 2)) nil
                            focus 2))
              out)))
    (when-let* ((node (a2ui-canvas-focused-node view))
                ((a2ui-canvas-layout-chart-p node))
                (index (a2ui-canvas--datum-focus view node))
                (ring (a2ui-canvas-layout-datum-ring node index focus)))
      (push ring out))
    (nreverse out)))

(defun a2ui-canvas--follow-focus (view &optional force)
  "Put point on the buffer line of the strip that holds VIEW's focus.
Emacs then scrolls the windows that show it to that line.  Without
FORCE, point moves only when that line changed since the last time.
In the buffer of an inline view, only a point that is in the
surface's region moves, unless FORCE."
  (when-let* ((entry (a2ui-canvas--entry view (a2ui-canvas-view-focus view)))
              (buffer (a2ui-canvas-view-buffer view))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (let ((line (or (a2ui-canvas--strip-index view (max 0 (aref (nth 2 entry) 1))) 0)))
        (when (or force (not (eql line (a2ui-canvas-view-focus-line view))))
          (setf (a2ui-canvas-view-focus-line view) line)
          (when-let* ((pos (a2ui-canvas--strip-pos view line)))
            (if (not (a2ui-canvas-view-start view))
                (progn
                  (goto-char pos)
                  (dolist (window (get-buffer-window-list buffer nil t))
                    (set-window-point window pos)))
              (let ((bounds (a2ui-canvas--bounds view)))
                (when (or force (a2ui-canvas--within-p bounds (point)))
                  (goto-char pos))
                (dolist (window (get-buffer-window-list buffer nil t))
                  (when (a2ui-canvas--within-p bounds (window-point window))
                    (set-window-point window pos)))))))))))

(defun a2ui-canvas--bounds (view)
  "Return (START . END), the positions of VIEW's text in its buffer.
That is the whole buffer for a view of a buffer of its own, and the
region of an inline view.  Call it in VIEW's buffer."
  (if-let* ((start (a2ui-canvas-view-start view)))
      (cons (marker-position start) (marker-position (a2ui-canvas-view-end view)))
    (cons (point-min) (point-max))))

(defun a2ui-canvas--within-p (bounds pos)
  "Return non-nil when POS is in BOUNDS, a (START . END) of positions."
  (and (car bounds) (<= (car bounds) pos) (< pos (cdr bounds))))

(defun a2ui-canvas--strip-pos (view index)
  "Return the position where strip INDEX of VIEW starts, or nil.
Call it in VIEW's buffer."
  (let ((bounds (a2ui-canvas--bounds view)))
    (and (car bounds)
         (text-property-any (car bounds) (cdr bounds) 'a2ui-canvas-strip index))))

(defun a2ui-canvas--current-view ()
  "Return the canvas view of the current buffer, laid out.
In a buffer with inline surfaces, that is the view at point.  Signal
a `user-error' when there is none."
  (let ((view (or a2ui-canvas--view
                  (get-text-property (point) 'a2ui-canvas-view)
                  (user-error "This buffer shows no canvas surface"))))
    (unless (a2ui-canvas-view-layout view)
      (a2ui-canvas-render view))
    view))

(defun a2ui-canvas--surface (view)
  "Return VIEW's surface, or signal a `user-error' when it was deleted."
  (or (a2ui-session-surface (a2ui-canvas-view-session view)
                            (a2ui-canvas-view-surface-id view))
      (user-error "Surface %s was deleted" (a2ui-canvas-view-surface-id view))))

(defun a2ui-canvas-focus-keys (view)
  "Return the keys of VIEW's interactive nodes in focus order."
  (mapcar #'car (plist-get (a2ui-canvas-view-layout view) :interactive)))

(defun a2ui-canvas-focused-node (view)
  "Return the node that has focus in VIEW, or nil."
  (and (a2ui-canvas-view-focus view)
       (a2ui-canvas-view-nodes view)
       (gethash (a2ui-canvas-view-focus view) (a2ui-canvas-view-nodes view))))

(defun a2ui-canvas-set-focus (view key)
  "Give interactive node KEY of VIEW the focus; nil takes it away.
Repaint the strips the focus ring left and the strips it meets now,
and put point on the line of the strip that holds the node.  A
TextField that gets the focus is edited in place, and one that loses
it is no longer (see `a2ui-canvas-field-mode')."
  (unless (equal key (a2ui-canvas-view-focus view))
    (setf (a2ui-canvas-view-focus view) key)
    (a2ui-canvas--field-update view)
    (a2ui-canvas--paint-changed view))
  (a2ui-canvas--follow-focus view t)
  (a2ui-canvas--update-keymap view))

(defun a2ui-canvas-focus-next (&optional n)
  "Move the focus to the Nth next interactive component.
The order is document order, and it wraps around.  A negative N
moves backward.  Without focus, it starts at the first component,
or at the last when moving backward."
  (interactive "p")
  (let* ((view (a2ui-canvas--current-view))
         (keys (or (a2ui-canvas-focus-keys view)
                   (user-error "Nothing on this surface takes focus")))
         (n (or n 1))
         (len (length keys))
         (i (cl-position (a2ui-canvas-view-focus view) keys :test #'equal)))
    (a2ui-canvas-set-focus view (nth (mod (cond (i (+ i n)) ((> n 0) (1- n)) (t n)) len)
                                     keys))))

(defun a2ui-canvas-focus-previous (&optional n)
  "Move the focus to the Nth previous interactive component.
See `a2ui-canvas-focus-next'."
  (interactive "p")
  (a2ui-canvas-focus-next (- (or n 1))))

;;;;;; Activation

(defun a2ui-canvas--path (c scope what)
  "Return the data path C's value is bound to in SCOPE.
Signal a `user-error' naming WHAT when C's value is not bound."
  (or (a2ui-binding-path c "value" scope)
      (user-error "This %s is not bound to the data model" what)))

(defun a2ui-canvas--open-url (url)
  "Open URL after asking, as vui's links do."
  (condition-case err
      (a2ui-open-url url)
    (a2ui-error (message "%s" (error-message-string err)))))

(defun a2ui-canvas--press (view node)
  "Press Button NODE of VIEW, as vui does.
A Modal's trigger opens the Modal and sends nothing.  A Button whose
checks fail sends nothing: it shows why, and from then on every
input shows its failures.  Any other Button runs its action, with
its context resolved in NODE's scope.  A Button the layout made
itself, such as a Modal's Open button, runs its :command instead."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node)))
    (pcase (a2ui-canvas-layout--prop node :command)
      (`(modal ,modal) (a2ui-canvas-open-modal view modal scope))
      (`(url ,url) (a2ui-canvas--open-url url))
      (`(show-image ,url)
       (when (y-or-n-p (format "Agent wants to show the image at %s; fetch it? " url))
         (a2ui-canvas--fetch-image surface url)
         (a2ui-canvas-render view)))
      (`(close) (a2ui-canvas--close-modal view))
      (_
       (if-let* ((modal (a2ui-render-modal-of surface (gethash "id" c))))
           (a2ui-canvas-open-modal view modal scope)
         (if-let* ((failures (a2ui-render-submit-failures c surface scope)))
             (progn
               (a2ui-canvas-schedule view)
               (message "%s" (string-join failures " ")))
           (a2ui-dispatch-action surface c scope)))))))

(defun a2ui-canvas--toggle (view node)
  "Toggle CheckBox NODE of VIEW, writing its new value to the data model."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (path (a2ui-canvas--path c scope "check box")))
    (a2ui-render-write surface path
                       (a2ui-bool (not (a2ui-true-p (a2ui-resolve-prop c "value" surface scope)))))))

;;;;;;; ChoicePicker

(defun a2ui-canvas--selected (surface c scope)
  "Return the values ChoicePicker C on SURFACE in SCOPE has selected now."
  (a2ui-render-selection (a2ui-resolve-prop c "value" surface scope)))

(defun a2ui-canvas--choose (view node value)
  "Choose option VALUE of ChoicePicker NODE of VIEW.
With several choices, it toggles VALUE and keeps the options'
order.  With one, VALUE becomes the choice."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (path (a2ui-canvas--path c scope "choice"))
         (selected (a2ui-canvas--selected surface c scope)))
    (a2ui-render-write
     surface path
     (vconcat (if (a2ui-canvas-layout--prop node :multi)
                  (cl-loop for (v . _) in (a2ui-canvas-layout--prop node :options)
                           when (if (equal v value) (not (member v selected)) (member v selected))
                           collect v)
                (list value))))))

(defun a2ui-canvas--choose-from-menu (view node)
  "Ask for the option of menu ChoicePicker NODE of VIEW, as vui does."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (path (a2ui-canvas--path c scope "choice"))
         (options (a2ui-canvas-layout--prop node :options))
         (label (a2ui-render-string c "label" surface scope))
         (choice (completing-read (format "%s: " (if (string-empty-p label) "Choose" label))
                                  (mapcar #'cdr options) nil t nil nil
                                  (cdr (assoc (car (a2ui-canvas--selected surface c scope))
                                              options))))
         (chosen (rassoc choice options)))
    (when chosen
      (a2ui-render-write surface path (vector (car chosen))))))

(defun a2ui-canvas--step-menu (view node n)
  "Choose the option N places after the current one of menu NODE of VIEW.
A negative N goes back.  The choice stops at the first and the last
option."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (options (a2ui-canvas-layout--prop node :options))
         (i (cl-position (car (a2ui-canvas--selected surface c scope)) options
                         :key #'car :test #'equal))
         (j (cond (i (+ i n)) ((> n 0) (1- n)) (t (+ (length options) n)))))
    (when options
      (a2ui-render-write surface (a2ui-canvas--path c scope "choice")
                         (vector (car (nth (max 0 (min (1- (length options)) j)) options)))))))

(defun a2ui-canvas--filter (view node)
  "Read the filter of ChoicePicker NODE of VIEW, and show only what matches."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (label (a2ui-render-string c "label" surface (a2ui-canvas-node-scope node)))
         (text (read-string (format "Filter %s: " (if (string-empty-p label) "options" label))
                            (a2ui-canvas-layout--prop node :filter))))
    (a2ui-vui-set-local surface (concat (a2ui-canvas-node-key node) "/filter") (string-trim text))
    (a2ui-canvas-render view)))

;;;;;;; Slider

(defun a2ui-canvas--slider-value (surface node)
  "Return the value of Slider NODE on SURFACE now."
  (or (a2ui-number (a2ui-resolve-prop (a2ui-canvas-node-component node) "value" surface
                                      (a2ui-canvas-node-scope node)))
      (a2ui-canvas-layout--prop node :lo)))

(defun a2ui-canvas--slider-set (view node value)
  "Set Slider NODE of VIEW to VALUE, kept between its ends."
  (let ((lo (a2ui-canvas-layout--prop node :lo))
        (hi (a2ui-canvas-layout--prop node :hi)))
    (a2ui-render-write (a2ui-canvas--surface view)
                       (a2ui-canvas--path (a2ui-canvas-node-component node)
                                          (a2ui-canvas-node-scope node) "slider")
                       (a2ui-render-tidy-number (min hi (max lo value))))))

(defun a2ui-canvas--slide (view node n)
  "Move Slider NODE of VIEW by N steps; a negative N moves it down."
  (let* ((value (a2ui-canvas--slider-value (a2ui-canvas--surface view) node))
         (step (a2ui-render-slider-step (a2ui-canvas-layout--prop node :lo)
                                        (a2ui-canvas-layout--prop node :hi) value)))
    (a2ui-canvas--slider-set view node (+ value (* n step)))))

(defun a2ui-canvas--slider-read (view node)
  "Ask for the value of Slider NODE of VIEW, as vui does."
  (let ((lo (a2ui-canvas-layout--prop node :lo))
        (hi (a2ui-canvas-layout--prop node :hi)))
    (a2ui-canvas--slider-set view node
                             (read-number (format "Value (%s–%s): " lo hi)
                                          (a2ui-canvas--slider-value (a2ui-canvas--surface view)
                                                                     node)))))

(defun a2ui-canvas-slider-value-at (node x)
  "Return the value of Slider NODE at surface pixel X on its track.
It is a whole number of steps from the low end."
  (pcase-let* ((`[,tx ,_ ,tw ,_] (a2ui-canvas-layout--prop node :track))
               (r (a2ui-canvas-layout--metric :slider-thumb))
               (lo (a2ui-canvas-layout--prop node :lo))
               (hi (a2ui-canvas-layout--prop node :hi))
               (fraction (min 1.0 (max 0.0 (/ (float (- x tx r)) (max 1 (- tw (* 2 r)))))))
               (step (a2ui-render-slider-step lo hi (a2ui-canvas-layout--prop node :value))))
    (if (and (numberp step) (> step 0))
        (+ lo (* step (round (/ (* fraction (- hi lo)) step))))
      lo)))

;;;;;;; DateTimeInput and Tabs

(defun a2ui-canvas--pick-date (view node)
  "Ask for the date or time of DateTimeInput NODE of VIEW, as vui does.
The picker is `org-read-date'.  A choice outside the input's min and
max is refused with a message."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (path (a2ui-canvas--path c scope "date input"))
         (kind (a2ui-render-datetime-kind c))
         (value (a2ui-render-string c "value" surface scope))
         (time (and (not (string-empty-p value)) (a2ui-render-parse-datetime value)))
         (lo (a2ui-stringify (a2ui-resolve-prop c "min" surface scope)))
         (hi (a2ui-stringify (a2ui-resolve-prop c "max" surface scope)))
         (label (a2ui-render-string c "label" surface scope))
         (iso (a2ui-render-read-datetime
               (format "%s: " (if (string-empty-p label) "Date" label)) kind time)))
    ;; ISO 8601 strings of one kind sort as their times do.
    (cond ((and (not (string-empty-p lo)) (string< iso lo))
           (message "Choose %s or later" lo))
          ((and (not (string-empty-p hi)) (string< hi iso))
           (message "Choose %s or earlier" hi))
          (t (a2ui-render-write surface path iso)))))

(defun a2ui-canvas--select-tab (view node index)
  "Show tab INDEX of Tabs NODE of VIEW, and focus its title.
INDEX wraps around.  The selected tab is view state, as in vui:
nothing goes to the agent."
  (let* ((surface (a2ui-canvas--surface view))
         (key (a2ui-canvas-node-key node))
         (n (mod index (max 1 (length (a2ui-canvas-layout--prop node :titles))))))
    (a2ui-vui-set-local surface key n)
    (a2ui-canvas-render view)
    (a2ui-canvas-set-focus view (format "%s/tab/%d" key n))))

;;;;;;; Modal

(defun a2ui-canvas-open-modal (view modal scope)
  "Open Modal component MODAL of VIEW's surface, its content in SCOPE.
The content shows on a card over the surface, under which a scrim
dims the rest.  Focus moves into the card and stays there until
\\[a2ui-canvas-close-modal] closes it."
  (setf (a2ui-canvas-view-modal view)
        (list :key (a2ui-render-key modal scope) :id (gethash "id" modal)
              :content (gethash "content" modal) :scope scope
              :return (a2ui-canvas-view-focus view))
        (a2ui-canvas-view-hover view) nil)
  (a2ui-canvas-render view)
  (a2ui-canvas-set-focus view (car (a2ui-canvas-focus-keys view))))

(defun a2ui-canvas--live-modal (view surface)
  "Return VIEW's open Modal, if SURFACE still has its Modal component.
Otherwise close it and return nil.  The content is read again, as
the agent may have changed it."
  (when-let* ((modal (a2ui-canvas-view-modal view)))
    (let ((c (a2ui-surface-component surface (plist-get modal :id))))
      (if (and c (equal (gethash "component" c) "Modal"))
          (plist-put modal :content (gethash "content" c))
        (setf (a2ui-canvas-view-modal view) nil)))))

(defun a2ui-canvas--close-modal (view)
  "Close VIEW's open Modal, and give focus back to what had it before.
Return non-nil when a Modal was open."
  (when-let* ((modal (a2ui-canvas-view-modal view)))
    (setf (a2ui-canvas-view-modal view) nil
          (a2ui-canvas-view-hover view) nil)
    (a2ui-canvas-render view)
    (let ((back (plist-get modal :return)))
      (a2ui-canvas-set-focus view (and (member back (a2ui-canvas-focus-keys view)) back)))
    t))

(defun a2ui-canvas-close-modal ()
  "Close the Modal open on this surface, if one is open."
  (interactive)
  (a2ui-canvas--close-modal (a2ui-canvas--current-view)))

;;;;;;; Dispatch

(defun a2ui-canvas--activate (view node &optional key)
  "Activate NODE of VIEW, or its part KEY, as RET does.
A node with an :activate function, such as a control of the Emacs
catalog, calls it, and VIEW renders again, for state the data model
does not hold.  Otherwise a Button is pressed, a link opened, a
CheckBox toggled, a menu or a date picker asks for a value, an
option is chosen, a Slider's buttons step it and its track asks for
a value, and a tab is shown.  A longText TextField opens its edit
buffer, and any other TextField is edited in place.  A Chart, Heatmap
or Diagram runs its vui command for RET on its focused datum."
  (if-let* ((activate (a2ui-canvas-layout--prop node :activate)))
      (progn (funcall activate)
             (a2ui-canvas-schedule view))
    (let ((part (and key (a2ui-canvas-layout-node-part node key))))
      (pcase (a2ui-canvas-node-type node)
        ((or "Button" "Link") (a2ui-canvas--press view node))
        ("ModalClose" (a2ui-canvas--close-modal view))
        ("CheckBox" (a2ui-canvas--toggle view node))
        ("TextField" (if (a2ui-canvas-layout--prop node :long)
                         (a2ui-canvas--edit-text view node)
                       (a2ui-canvas--field-update view)
                       (a2ui-canvas--paint-changed view)))
        ("ChoicePicker"
         (pcase (nth 1 part)
           ('option (a2ui-canvas--choose view node (plist-get (nth 3 part) :value)))
           ('filter (a2ui-canvas--filter view node))
           (_ (a2ui-canvas--choose-from-menu view node))))
        ("Slider"
         (pcase (nth 1 part)
           ('minus (a2ui-canvas--slide view node -1))
           ('plus (a2ui-canvas--slide view node 1))
           (_ (a2ui-canvas--slider-read view node))))
        ("DateTimeInput" (a2ui-canvas--pick-date view node))
        ("Tabs" (when part (a2ui-canvas--select-tab view node (plist-get (nth 3 part) :index))))
        ((or "Chart" "Heatmap" "Diagram")
         (funcall (cdr (a2ui-canvas--node-commands view node)))
         (a2ui-canvas--paint-changed view))
        (type (user-error "A %s cannot be used on the canvas yet; %s shows the surface in vui"
                          type (substitute-command-keys "\\[a2ui-surface-toggle-renderer]")))))))

(defun a2ui-canvas--activatable-p (node)
  "Return non-nil when a click on NODE activates it.
That is a node with an :activate function, or one of the types
`a2ui-canvas--activate' knows, but a TextField."
  (or (a2ui-canvas-layout--prop node :activate)
      (member (a2ui-canvas-node-type node)
              '("Button" "Link" "ModalClose" "CheckBox" "ChoicePicker" "Slider"
                "DateTimeInput" "Tabs"))))

(defun a2ui-canvas--pressable-p (node key)
  "Return non-nil when \\`SPC' activates NODE or its part KEY.
That is a node with an :activate function, a Button, a link, a
CheckBox, an option, a tab, and a Slider's - and + buttons: what a
press changes at once."
  (or (a2ui-canvas-layout--prop node :activate)
      (pcase (a2ui-canvas-node-type node)
        ((or "Button" "Link" "CheckBox" "ModalClose" "Tabs") t)
        ("ChoicePicker" (eq (nth 1 (a2ui-canvas-layout-node-part node key)) 'option))
        ("Slider" (memq (nth 1 (a2ui-canvas-layout-node-part node key)) '(minus plus))))))

(defun a2ui-canvas-activate ()
  "Activate the focused component, or the focused part of one.
A control of the Emacs catalog, such as a Section heading or a Diff
hunk toggle, does what a click on it does.  On a longText field, edit
its value in a buffer of its own.  See `a2ui-canvas--activate'."
  (interactive)
  (let* ((view (a2ui-canvas--current-view))
         (node (or (a2ui-canvas-focused-node view)
                   (user-error "Nothing has focus; TAB moves to a control"))))
    (a2ui-canvas--activate view node (a2ui-canvas-view-focus view))))

(defun a2ui-canvas-press ()
  "Press the focused Button or control, toggle the focused CheckBox or option.
It also shows the focused tab, and steps a Slider by its focused
- or + button.  When none of these has focus, scroll as \\`SPC'
does in `special-mode'."
  (interactive)
  (let* ((view (a2ui-canvas--current-view))
         (node (a2ui-canvas-focused-node view))
         (key (a2ui-canvas-view-focus view)))
    (if (and node (a2ui-canvas--pressable-p node key))
        (a2ui-canvas--activate view node key)
      (call-interactively #'scroll-up-command))))

;;;;;;; Arrow keys

(defun a2ui-canvas--arrow (n vertical fallback)
  "Move inside the focused Slider, ChoicePicker or Tabs by N.
VERTICAL is non-nil for the up and down keys, which Tabs leave
alone.  A Slider steps, a menu ChoicePicker chooses the next or the
previous option, focus moves between the options of other pickers,
and the next or the previous tab shows.  Elsewhere, call FALLBACK
interactively."
  (let* ((view (a2ui-canvas--current-view))
         (node (a2ui-canvas-focused-node view))
         (key (a2ui-canvas-view-focus view))
         (part (and node (a2ui-canvas-layout-node-part node key))))
    (pcase (and node (a2ui-canvas-node-type node))
      ;; Up raises a Slider, as right does.
      ("Slider" (a2ui-canvas--slide view node (if vertical (- n) n)))
      ((and "Tabs" (guard (and part (not vertical))))
       (a2ui-canvas--select-tab view node (+ n (plist-get (nth 3 part) :index))))
      ((and "ChoicePicker" (guard (null part)))
       (a2ui-canvas--step-menu view node n))
      ((and "ChoicePicker" (guard (eq (nth 1 part) 'option)))
       (let* ((keys (cl-loop for (k role) in (a2ui-canvas-layout--prop node :parts)
                             when (eq role 'option) collect k))
              (i (cl-position key keys :test #'equal)))
         (a2ui-canvas-set-focus view (nth (max 0 (min (1- (length keys)) (+ i n))) keys))))
      (_ (call-interactively fallback)))))

(defun a2ui-canvas-left ()
  "Step the focused Slider down, or go to the previous tab or option."
  (interactive)
  (a2ui-canvas--arrow -1 nil #'backward-char))

(defun a2ui-canvas-right ()
  "Step the focused Slider up, or go to the next tab or option."
  (interactive)
  (a2ui-canvas--arrow 1 nil #'forward-char))

(defun a2ui-canvas-up ()
  "Step the focused Slider up, or go to the previous option.
Elsewhere, move up a line."
  (interactive)
  (a2ui-canvas--arrow -1 t #'previous-line))

(defun a2ui-canvas-down ()
  "Step the focused Slider down, or go to the next option.
Elsewhere, move down a line."
  (interactive)
  (a2ui-canvas--arrow 1 t #'next-line))


(defun a2ui-canvas--node-text (view node)
  "Return the text of NODE of VIEW that \\[a2ui-canvas-copy] copies."
  (let ((c (a2ui-canvas-node-component node)))
    (if (equal (a2ui-canvas-node-type node) "TextField")
        (if (equal (gethash "variant" c) "obscured")
            (user-error "This field hides its text")
          (a2ui-render-string c "value" (a2ui-canvas--surface view)
                              (a2ui-canvas-node-scope node)))
      (let ((part (a2ui-canvas-layout-node-part node (a2ui-canvas-view-focus view))))
        (or (plist-get (nth 3 part) :label)
            (plist-get (nth 3 part) :title)
            (a2ui-canvas-layout--prop node :label)
            (a2ui-canvas-layout--prop node :string)
            "")))))

(defun a2ui-canvas-copy ()
  "Copy the text of the focused component to the kill ring.
That is a field's value, or the label of anything else."
  (interactive)
  (let* ((view (a2ui-canvas--current-view))
         (node (or (a2ui-canvas-focused-node view)
                   (user-error "Nothing has focus; TAB moves to a control")))
         (text (a2ui-canvas--node-text view node)))
    (kill-new text)
    (message "Copied %S" text)))

;;;;;; Mouse

(defun a2ui-canvas--event-view (event)
  "Return the canvas view under mouse EVENT, or nil.
That is the view of the buffer under EVENT, or the inline view at the
position under it."
  (let* ((posn (event-start event))
         (window (posn-window posn))
         (buffer (if (windowp window) (window-buffer window) (current-buffer)))
         (pos (posn-point posn)))
    (or (buffer-local-value 'a2ui-canvas--view buffer)
        (with-current-buffer buffer
          (and (integerp pos) (<= (point-min) pos) (< pos (point-max))
               (get-text-property pos 'a2ui-canvas-view))))))

(defun a2ui-canvas--event-xy (view event)
  "Return (X . Y), the surface pixel of VIEW under mouse EVENT, or nil.
The strip comes from `posn-image', and its top is added to
`posn-object-x-y'.  Nil means EVENT is on none of VIEW's strips."
  (let* ((posn (event-start event))
         (spec (posn-image posn))
         (xy (posn-object-x-y posn))
         (strip (and spec xy
                     (seq-find (lambda (s) (or (eq (car s) spec) (equal (car s) spec)))
                               (a2ui-canvas-view-strips view)))))
    (and strip (cons (+ (car xy) (if (a2ui-canvas--native-p strip) (cdr (nth 2 strip)) 0))
                     (+ (nth 1 strip) (cdr xy))))))

(defun a2ui-canvas-hit (view x y)
  "Return the key of the interactive node of VIEW at surface pixel X Y.
The deepest node wins, which is the last one in document order whose
box holds the pixel.  Nil means no interactive node is there."
  (let (hit)
    (pcase-dolist (`(,key ,_type ,box) (plist-get (a2ui-canvas-view-layout view) :interactive))
      (pcase-let ((`[,bx ,by ,bw ,bh] box))
        (when (and (<= bx x) (< x (+ bx bw)) (<= by y) (< y (+ by bh)))
          (setq hit key))))
    hit))

(defun a2ui-canvas--in-box-p (box x y)
  "Return non-nil when BOX holds surface pixel X Y."
  (pcase-let ((`[,bx ,by ,bw ,bh] box))
    (and (<= bx x) (< x (+ bx bw)) (<= by y) (< y (+ by bh)))))

(defun a2ui-canvas--span-at (spans index)
  "Return the :link of the span of SPANS that holds character INDEX, or nil."
  (cl-loop for span across spans
           when (and (<= (aref span 0) index) (< index (aref span 1)))
           thereis (plist-get (aref span 2) :link)))

(defun a2ui-canvas-link-at (view x y)
  "Return the link id of the text under surface pixel X Y of VIEW, or nil.
The text is that of a node whose spans carry a :link.  The module's
`a2ui-canvas-index-at' maps the pixel to a character index of the
wrapped text, and the index gives the span.  The index is the caret
place nearest the pixel, so the character before it counts too.
While a Modal is open, only the text in its card counts."
  (when-let* ((layout (a2ui-canvas-view-layout view))
              (root (or (plist-get layout :modal) (plist-get layout :root))))
    (catch 'found
      (a2ui-canvas-layout-walk
       root
       (lambda (node)
         (when-let* ((spans (a2ui-canvas-layout--prop node :spans))
                     ((cl-some (lambda (span) (plist-get (aref span 2) :link)) spans)))
           (pcase-let ((`[,bx ,by ,bw ,bh] (a2ui-canvas-node-box node)))
             (when (and (<= bx x) (< x (+ bx bw)) (<= by y) (< y (+ by bh)))
               (let ((index (a2ui-canvas-index-at (a2ui-canvas-layout--prop node :string)
                                                  (a2ui-canvas-layout--prop node :font)
                                                  bw (- x bx) (- y by) spans)))
                 (throw 'found (or (a2ui-canvas--span-at spans index)
                                   (a2ui-canvas--span-at spans (1- index))))))))))
      nil)))

(defun a2ui-canvas--follow-link (link)
  "Open LINK, a URL from a link span, after asking, as vui's links do."
  (condition-case err
      (a2ui-open-url link)
    (a2ui-error (message "%s" (error-message-string err)))))

(defun a2ui-canvas-mouse-click (event)
  "Focus and activate the component under the click EVENT.
The click does what RET does (see `a2ui-canvas--activate'), but a
click on a Slider's track sets the value under it, and a click in a
TextField puts its caret at the character under the mouse.  A click
on a datum of a Chart, Heatmap or Diagram sends its action.  While a
Modal is open, a click on the scrim around its card closes it.  A
click on a link in styled text opens the link.  A click anywhere
else does nothing."
  (interactive "e")
  (let ((window (posn-window (event-start event))))
    (when (and (windowp window) (window-live-p window))
      (select-window window)))
  (when-let* ((view (a2ui-canvas--event-view event))
              ((a2ui-canvas-view-layout view))
              (xy (a2ui-canvas--event-xy view event)))
    (let* ((key (a2ui-canvas-hit view (car xy) (cdr xy)))
           (node (and key (gethash key (a2ui-canvas-view-nodes view))))
           (card (plist-get (a2ui-canvas-view-layout view) :modal)))
      (cond
       ((and card (not (a2ui-canvas--in-box-p (a2ui-canvas-node-box card) (car xy) (cdr xy))))
        (a2ui-canvas--close-modal view))
       (node
        (a2ui-canvas-set-focus view key)
        (pcase (list (a2ui-canvas-node-type node) (nth 1 (a2ui-canvas-layout-node-part node key)))
          ((guard (a2ui-canvas-layout--prop node :activate))
           (a2ui-canvas--activate view node key))
          (`("TextField" ,_)
           (when (equal key (a2ui-canvas-view-field-key view))
             (a2ui-canvas--field-click view node (car xy) (cdr xy))))
          (`("Slider" value)
           (a2ui-canvas--slider-set view node (a2ui-canvas-slider-value-at node (car xy))))
          ((guard (a2ui-canvas-layout-chart-p node))
           (when-let* ((index (a2ui-canvas-layout-datum-at node (car xy) (cdr xy))))
             (a2ui-canvas--datum-act view node index)))
          (_ (when (a2ui-canvas--activatable-p node)
               (a2ui-canvas--activate view node key)))))
       (t
        (when-let* ((link (and (fboundp 'a2ui-canvas-index-at)
                               (a2ui-canvas-link-at view (car xy) (cdr xy)))))
          (a2ui-canvas--follow-link link)))))))

(defun a2ui-canvas-mouse-move (event)
  "Mark the interactive component under the mouse movement EVENT.
Only the strips of the old and the new mark are repainted, and
nothing happens while the mouse stays over the same component."
  (interactive "e")
  (when-let* ((view (a2ui-canvas--event-view event))
              ((a2ui-canvas-view-layout view)))
    (let* ((xy (a2ui-canvas--event-xy view event))
           (key (and xy (a2ui-canvas-hit view (car xy) (cdr xy)))))
      (unless (equal key (a2ui-canvas-view-hover view))
        (setf (a2ui-canvas-view-hover view) key)
        (a2ui-canvas--paint-changed view)))))

;; Emacs puts `a2ui-canvas-area' before each mouse event over a hot
;; spot of a strip.  The canvas binds only mouse-1, down-mouse-1 and
;; mouse-movement after that prefix.  The rule for all other mouse
;; events over a hot spot is this: they run the command that they have
;; without the prefix.  Thus the wheel scrolls over a control as it
;; does next to it, also with `pixel-scroll-precision-mode' or the
;; user's own bindings.  If an event has no command, it does nothing,
;; and Emacs shows no "is undefined" message.  Before the search goes
;; outside the prefix, it tries the plain click of a drag, double or
;; triple event after the prefix, as Emacs does.  Thus a drag or a
;; double click with mouse-1 on a control is still a click on it.

(defun a2ui-canvas--event-fallbacks (type)
  "Return event TYPE and the types Emacs tries when TYPE has no binding.
A triple event becomes a double one and then a plain one, and a drag
or a double event becomes a plain one.  A down event has no other
type."
  (let ((mods (event-modifiers type))
        (base (event-basic-type type))
        (types (list type)))
    (while (or (memq 'triple mods) (memq 'double mods) (memq 'drag mods))
      (setq mods (cond ((memq 'triple mods) (cons 'double (remq 'triple mods)))
                       ((memq 'double mods) (remq 'double mods))
                       (t (remq 'drag mods))))
      (push (event-convert-list (append (remq 'click mods) (list base))) types))
    (nreverse types)))

(defun a2ui-canvas--pass-through-binding (event)
  "Return (COMMAND . EVENT2) for mouse EVENT over a hot spot, or nil.
COMMAND is what EVENT2 runs.  EVENT2 is EVENT, or EVENT with a type
from `a2ui-canvas--event-fallbacks'.  The search looks first at the
explicit bindings after `a2ui-canvas-area', as Emacs does.  Then it
looks at the bindings without the prefix, at EVENT's position."
  (let ((posn (event-start event))
        (types (a2ui-canvas--event-fallbacks (car-safe event))))
    (cl-flet ((find (keys-fn accept-default)
                (cl-loop for type in types
                         for command = (key-binding (funcall keys-fn type)
                                                    accept-default nil posn)
                         when (and command (commandp command)
                                   (not (eq command #'a2ui-canvas-mouse-pass-through)))
                         return (cons command (cons type (cdr event))))))
      (or (find (lambda (type) (vector a2ui-canvas--area type)) nil)
          (find #'vector t)))))

(defun a2ui-canvas-mouse-pass-through (event)
  "Run the command that mouse EVENT has without the `a2ui-canvas-area' prefix.
The canvas binds this command after the prefix to all mouse events
that it does not use, for example the wheel.  If no command is
found, this command does nothing, and `last-command' stays as it
was.  See `a2ui-canvas--pass-through-binding' for the search."
  (interactive "e")
  (pcase (a2ui-canvas--pass-through-binding event)
    (`(,command . ,event2)
     (setq this-command command)
     (let ((last-input-event event2)
           (last-command-event event2))
       (call-interactively command nil (vector event2))))
    (_ (setq this-command last-command))))

;;;;;; Charts, Heatmaps and Diagrams

;; A chart-like node keeps the focus of its data where vui keeps it,
;; in the surface's view state at its key plus "/focus", so the
;; commands of `a2ui-emacs' work on it unchanged.  They move that
;; focus, and the canvas repaints the strips of the ring that marks
;; it.

(defvar a2ui-canvas-mode-map)

(defun a2ui-canvas--datum-key (node)
  "Return the view state key of the focused datum of chart-like NODE."
  (concat (a2ui-canvas-node-key node) "/focus"))

(defun a2ui-canvas--datum-focus (view node)
  "Return the index of the focused datum of chart-like NODE of VIEW, or nil."
  (when-let* ((surface (a2ui-session-surface (a2ui-canvas-view-session view)
                                             (a2ui-canvas-view-surface-id view))))
    (let ((index (a2ui-vui-local surface (a2ui-canvas--datum-key node) nil)))
      (and (integerp index) (< -1 index (a2ui-canvas-layout-datum-count node)) index))))

(defun a2ui-canvas--node-commands (view node)
  "Return (KEYMAP . RET-COMMAND) of chart-like NODE of VIEW.
They are the commands vui gives the same component, from
`a2ui-emacs--chart-commands', `a2ui-emacs--heatmap-commands' or
`a2ui-emacs--diagram-commands'."
  (let ((surface (a2ui-canvas--surface view))
        (c (a2ui-canvas-node-component node))
        (scope (a2ui-canvas-node-scope node))
        (fkey (a2ui-canvas--datum-key node))
        (scene (a2ui-canvas-layout--prop node :scene)))
    (pcase (a2ui-canvas-node-type node)
      ("Chart" (a2ui-emacs--chart-commands surface c scope fkey
                                           (vconcat (plist-get scene :hotspots))))
      ("Heatmap" (a2ui-emacs--heatmap-commands surface c scope fkey scene))
      ("Diagram" (a2ui-emacs--diagram-commands surface c scope fkey
                                               (a2ui-canvas-layout--prop node :spots))))))

(defun a2ui-canvas--command-map (view keymap)
  "Return the keys of KEYMAP, each running its command and then repainting VIEW.
Mouse events are left out: the canvas hit-tests clicks itself."
  (let ((map (make-sparse-keymap)))
    (map-keymap
     (lambda (event command)
       (unless (or (keymapp command) (not (commandp command))
                   (and (symbolp event) (string-match-p "mouse" (symbol-name event))))
         (define-key map (vector event)
                     (lambda ()
                       (interactive)
                       (call-interactively command)
                       (a2ui-canvas--paint-changed view)))))
     keymap)
    map))

(defun a2ui-canvas--update-keymap (view)
  "Give VIEW's buffer the keys of its focused node.
A focused Chart, Heatmap or Diagram adds its vui keys over
`a2ui-canvas-mode-map'; anything else leaves that map alone.  An
inline view puts the map on its text instead, as its `keymap'
property: see `a2ui-canvas--inline-keymap'."
  (let* ((node (a2ui-canvas-focused-node view))
         (buffer (a2ui-canvas-view-buffer view))
         (commands (and (a2ui-canvas-layout-chart-p node)
                        (a2ui-session-surface (a2ui-canvas-view-session view)
                                              (a2ui-canvas-view-surface-id view))
                        (a2ui-canvas--node-commands view node)))
         (keys (and commands (a2ui-canvas--command-map view (car commands)))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if (a2ui-canvas-view-start view)
            (a2ui-canvas--set-inline-keymap view keys)
          (use-local-map (if keys
                             (make-composed-keymap keys a2ui-canvas-mode-map)
                           a2ui-canvas-mode-map)))))))

(defun a2ui-canvas--datum-act (view node index)
  "Focus datum INDEX of chart-like NODE of VIEW, show it, and send the action.
That is what a click on the datum does in vui: the action's context
has the Chart's datum, the Heatmap's cell or the Diagram's nodeId."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (scene (a2ui-canvas-layout--prop node :scene)))
    (a2ui-vui-set-local surface (a2ui-canvas--datum-key node) index)
    (pcase (a2ui-canvas-node-type node)
      ("Chart"
       (let ((spot (nth index (plist-get scene :hotspots))))
         (message "%s" (a2ui-chart-hotspot-echo spot))
         (a2ui-emacs--chart-act surface c scope spot)))
      ("Heatmap"
       (message "%s" (a2ui-chart-heatmap-cell-text scene index))
       (a2ui-emacs--heatmap-act surface c scope scene index))
      ("Diagram"
       (let ((area (plist-get (aref (a2ui-canvas-layout--prop node :spots) index) :area)))
         (message "%s" (plist-get area :title))
         (a2ui-emacs--diagram-act surface c scope area))))
    (a2ui-canvas--paint-changed view)))

(defun a2ui-canvas-datum-at (view x y)
  "Return (KEY . INDEX) of the datum of VIEW at surface pixel X Y, or nil.
KEY is the Chart, Heatmap or Diagram there, and INDEX the datum's
index in its hotspots, cells or node areas."
  (when-let* ((key (a2ui-canvas-hit view x y))
              (node (gethash key (a2ui-canvas-view-nodes view)))
              ((a2ui-canvas-layout-chart-p node))
              (index (a2ui-canvas-layout-datum-at node x y)))
    (cons key index)))

;;;;;; Fields

;; Section 5.3 of the design.  The focused TextField is edited in
;; place.  A hidden buffer holds its value, point and mark, and
;; `a2ui-canvas-field-mode' sends the editing commands there through
;; `a2ui-canvas-field-edit'.  After each command the value goes to the
;; data model, and the field is painted from the hidden buffer, with
;; the caret and the region, over what the layout drew.  A longText
;; field is not edited in place: RET and C-c \\=' edit it in a buffer
;; of its own, as in vui.

(defconst a2ui-canvas-field-commands
  '(self-insert-command
    forward-char backward-char right-char left-char
    forward-word backward-word right-word left-word
    move-beginning-of-line move-end-of-line beginning-of-line end-of-line
    beginning-of-buffer end-of-buffer
    delete-char delete-forward-char delete-backward-char
    backward-delete-char-untabify
    kill-line kill-whole-line kill-word backward-kill-word
    kill-region kill-ring-save yank yank-pop
    undo undo-only undo-redo
    transpose-chars transpose-words
    upcase-word downcase-word capitalize-word
    set-mark-command exchange-point-and-mark mark-whole-buffer
    just-one-space delete-horizontal-space cycle-spacing)
  "The editing commands that run in the hidden buffer of a focused field.
While a TextField is edited in place, `a2ui-canvas-field-mode-map'
remaps them to `a2ui-canvas-field-edit'.  Other commands keep their
usual meaning.")

(defvar a2ui-canvas-field-mode-map
  (let ((map (make-keymap)))
    ;; Printing characters insert themselves, also those that
    ;; `special-mode' and `a2ui-canvas-mode' bind, such as q and SPC.
    ;; The remap below then sends them to the field.
    (set-char-table-range (nth 1 map) (cons ?\s ?~) #'self-insert-command)
    (set-char-table-range (nth 1 map) (cons 160 (max-char t)) #'self-insert-command)
    (dolist (command a2ui-canvas-field-commands)
      (define-key map (vector 'remap command) #'a2ui-canvas-field-edit))
    ;; Keys that the surface's modes bind to other commands.
    (define-key map (kbd "DEL") #'delete-backward-char)
    (define-key map (kbd "M-w") #'kill-ring-save)
    (define-key map (kbd "RET") #'a2ui-canvas-field-submit)
    (define-key map (kbd "C-g") #'a2ui-canvas-field-quit)
    ;; The NS port's input methods send the text they compose.
    (define-key map [ns-put-working-text] #'a2ui-canvas-field-put-working-text)
    (define-key map [ns-unput-working-text] #'a2ui-canvas-field-unput-working-text)
    map)
  "Keymap of `a2ui-canvas-field-mode'.")

(define-minor-mode a2ui-canvas-field-mode
  "Minor mode of a canvas surface buffer whose focused TextField is edited.
The canvas turns it on when a TextField gets the focus, and off when
the field loses it.  The editing commands of
`a2ui-canvas-field-commands' run in the field's hidden buffer, with
the same prefix argument.  Other commands keep their meaning, so
\\[execute-extended-command] still works.  TAB and S-TAB move to the
next and the previous control.  \\<a2ui-canvas-field-mode-map>\
\\[a2ui-canvas-field-submit] leaves the field and presses the
surface's primary Button, and \\[a2ui-canvas-field-quit] leaves it.

\\{a2ui-canvas-field-mode-map}"
  :lighter nil
  :keymap a2ui-canvas-field-mode-map)

(defun a2ui-canvas--field-node (view)
  "Return VIEW's focused node when it is a TextField edited in place.
A longText field is not, and gives nil."
  (when-let* ((node (a2ui-canvas-focused-node view)))
    (and (equal (a2ui-canvas-node-type node) "TextField")
         (not (a2ui-canvas-layout--prop node :long))
         node)))

(defun a2ui-canvas--field-value (view node)
  "Return the value of TextField NODE of VIEW, a string."
  (a2ui-render-string (a2ui-canvas-node-component node) "value"
                      (a2ui-canvas--surface view) (a2ui-canvas-node-scope node)))

(defun a2ui-canvas--field-buffer (view)
  "Return VIEW's hidden field buffer, made when it has none.
Its name starts with a space, so it is hidden, and undo is on."
  (let ((buffer (a2ui-canvas-view-field view)))
    (unless (buffer-live-p buffer)
      (setq buffer (generate-new-buffer " *a2ui-field*"))
      (with-current-buffer buffer
        (buffer-enable-undo))
      (setf (a2ui-canvas-view-field view) buffer))
    buffer))

(defun a2ui-canvas--field-text (buffer)
  "Return the text of field BUFFER, without properties."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun a2ui-canvas--field-load (buffer text &optional fresh)
  "Put TEXT in field BUFFER.
When FRESH, point goes to the end and the mark is deactivated.
Otherwise point stays where it was, or at the end when the text is
shorter.  Undo forgets what came before a change of the text."
  (with-current-buffer buffer
    (unless (equal text (a2ui-canvas--field-text buffer))
      (let ((pos (point)))
        (let ((buffer-undo-list t))
          (erase-buffer)
          (insert text))
        (goto-char (min pos (point-max))))
      (setq buffer-undo-list nil))
    (when fresh
      (goto-char (point-max))
      (deactivate-mark)
      (setq buffer-undo-list nil))))

(defun a2ui-canvas--field-update (view)
  "Make VIEW edit its focused TextField in place, or stop editing.
A field that just got the focus gets its value in the hidden buffer,
with point at the end.  When the data model's value of the edited
field changed since the hidden buffer took it or wrote it, as when
the agent sets it, the hidden buffer takes the new value.
`a2ui-canvas-field-mode' is on in VIEW's buffer exactly while a
field is edited.  An inline view does not turn that mode on, which
would take the keys of the whole buffer: its text's keymap has the
mode's keys instead."
  (let ((node (a2ui-canvas--field-node view))
        (buffer (a2ui-canvas-view-buffer view)))
    (if (null node)
        (setf (a2ui-canvas-view-field-key view) nil
              (a2ui-canvas-view-field-model view) nil
              (a2ui-canvas-view-field-scroll view) 0
              (a2ui-canvas-view-field-composing view) nil)
      (let ((key (a2ui-canvas-node-key node))
            (value (a2ui-canvas--field-value view node))
            (field (a2ui-canvas--field-buffer view)))
        (cond ((not (equal key (a2ui-canvas-view-field-key view)))
               (a2ui-canvas--field-load field value t)
               (setf (a2ui-canvas-view-field-key view) key
                     (a2ui-canvas-view-field-model view) value
                     (a2ui-canvas-view-field-scroll view) 0
                     (a2ui-canvas-view-field-composing view) nil))
              ((not (equal value (a2ui-canvas-view-field-model view)))
               (a2ui-canvas--field-load field value)
               (setf (a2ui-canvas-view-field-model view) value)))))
    (when (and (buffer-live-p buffer) (not (a2ui-canvas-view-start view)))
      (with-current-buffer buffer
        (let ((on (and node t)))
          (unless (eq on a2ui-canvas-field-mode)
            (a2ui-canvas-field-mode (if on 1 -1))))))))

(defun a2ui-canvas--field-commit (view node)
  "Write the text of VIEW's field NODE to the data model, and repaint.
The write goes through `a2ui-render-write', so the field's checks
show their failures as in vui.  Nothing is written when the text is
the value the data model holds.  A field whose value is bound to no
path keeps its text only in the hidden buffer."
  (let* ((text (a2ui-canvas--field-text (a2ui-canvas--field-buffer view)))
         (surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (path (a2ui-binding-path c "value" scope)))
    (setf (a2ui-canvas-view-field-composing view) nil)
    (when (and path (not (equal text (a2ui-canvas-view-field-model view))))
      (setf (a2ui-canvas-view-field-model view) text)
      (a2ui-render-write surface path text (a2ui-canvas-node-key node)
                         (lambda () (a2ui-render-text-field-failures c surface scope))
                         view))
    (a2ui-canvas-render view)))

(defun a2ui-canvas-field-edit (&optional arg)
  "Run the editing command of this key in the focused field.
The command is the one `a2ui-canvas-field-mode-map' remapped, and it
runs in the field's hidden buffer with the prefix argument ARG and
the same `last-command-event'.  `this-command' becomes that command,
so `yank-pop', `undo' and kill appending see it after it.  Then the
text goes to the data model and the field is painted again."
  (interactive "P")
  (let* ((view (a2ui-canvas--current-view))
         (node (or (a2ui-canvas--field-node view)
                   (user-error "No text field has focus")))
         (command (if (memq this-original-command '(nil a2ui-canvas-field-edit))
                      #'self-insert-command
                    this-original-command)))
    (setq this-command command)
    (unwind-protect
        (with-current-buffer (a2ui-canvas--field-buffer view)
          ;; The command loop deactivates the mark only in the
          ;; surface buffer, so do it here after a change.
          (setq deactivate-mark nil)
          (let ((current-prefix-arg arg))
            (call-interactively command))
          (when deactivate-mark
            (deactivate-mark)))
      (a2ui-canvas--field-commit view node))))

(defun a2ui-canvas--primary-button (view)
  "Return the first primary Button of VIEW's surface, or nil."
  (cl-loop for key in (a2ui-canvas-focus-keys view)
           for node = (gethash key (a2ui-canvas-view-nodes view))
           when (and node (equal (a2ui-canvas-node-type node) "Button")
                     (eq (a2ui-canvas-layout--prop node :variant) 'primary))
           return node))

(defun a2ui-canvas-field-submit ()
  "Leave the focused field, and press the surface's primary Button.
The focus moves to that Button.  Without a primary Button, the field
only loses the focus."
  (interactive)
  (let* ((view (a2ui-canvas--current-view))
         (primary (a2ui-canvas--primary-button view)))
    (a2ui-canvas-set-focus view (and primary (a2ui-canvas-node-key primary)))
    (when primary
      (a2ui-canvas--press view primary))))

(defun a2ui-canvas-field-quit ()
  "Leave the focused field.  Nothing else happens."
  (interactive)
  (a2ui-canvas-set-focus (a2ui-canvas--current-view) nil))

(defvar ns-working-text)                ; nsterm.m

(defun a2ui-canvas-field-put-working-text ()
  "Show the text the NS input method composes at the field's caret.
The text is not in the field's value until the input method commits
it, as a key event."
  (interactive)
  (let ((view (a2ui-canvas--current-view)))
    (setf (a2ui-canvas-view-field-composing view)
          (let ((text (bound-and-true-p ns-working-text)))
            (and (stringp text) (not (string-empty-p text)) text)))
    (a2ui-canvas--paint-changed view)))

(defun a2ui-canvas-field-unput-working-text ()
  "Stop showing the text the NS input method composes."
  (interactive)
  (let ((view (a2ui-canvas--current-view)))
    (setf (a2ui-canvas-view-field-composing view) nil)
    (a2ui-canvas--paint-changed view)))

;;;;;;; Caret and painting

(defun a2ui-canvas--module-text-p ()
  "Return non-nil when canvas views measure text with the module."
  (and (eq a2ui-canvas-measure-function #'a2ui-canvas-layout-module-measure)
       (fboundp 'a2ui-canvas-caret)
       (fboundp 'a2ui-canvas-index-at)))

(defun a2ui-canvas--caret (text font index)
  "Return [X Y H], the caret before character INDEX of TEXT in FONT.
The text is not wrapped.  The module's `a2ui-canvas-caret' gives it
when views measure with the module.  Otherwise it comes from
`a2ui-canvas-measure-function', as with the fake measurer of tests."
  (or (and (a2ui-canvas--module-text-p)
           (a2ui-canvas-caret text font 0 index))
      (let* ((before (substring text 0 (max 0 (min index (length text)))))
             (start (1+ (or (cl-position ?\n before :from-end t) -1)))
             (line-h (aref (funcall a2ui-canvas-measure-function "" font 0) 1)))
        (vector (aref (funcall a2ui-canvas-measure-function (substring before start) font 0) 0)
                (* line-h (cl-count ?\n before))
                line-h))))

(defun a2ui-canvas--index-at (text font x y)
  "Return the index of the character of unwrapped TEXT in FONT at X Y.
The module's `a2ui-canvas-index-at' gives it when views measure with
the module.  Otherwise it is the caret position nearest to X on the
line at Y."
  (or (and (a2ui-canvas--module-text-p)
           (a2ui-canvas-index-at text font 0 x y))
      (let (best best-off)
        (dotimes (i (1+ (length text)))
          (pcase-let* ((`[,cx ,cy ,ch] (a2ui-canvas--caret text font i))
                       (off (+ (abs (- cx x))
                               (if (and (<= cy y) (< y (+ cy ch))) 0 1.0e6))))
            (when (or (null best-off) (< off best-off))
              (setq best i best-off off))))
        best)))

(defun a2ui-canvas--field-inner (node)
  "Return [X Y W H], the box of the text inside TextField NODE."
  (let ((hit (a2ui-canvas-layout--prop node :hit))
        (px (a2ui-canvas-layout--metric :field-padding-x))
        (py (a2ui-canvas-layout--metric :field-padding-y)))
    (vector (+ (aref hit 0) px) (+ (aref hit 1) py)
            (max 1 (- (aref hit 2) (* 2 px))) (max 1 (- (aref hit 3) (* 2 py))))))

(defun a2ui-canvas--field-display (node text)
  "Return TEXT of field NODE as painted.
An obscured field shows a bullet for each character."
  (if (equal (gethash "variant" (a2ui-canvas-node-component node)) "obscured")
      (make-string (length text) ?•)
    text))

(defun a2ui-canvas--field-decorations (view)
  "Return the (BOX . OP) entries that paint the field VIEW edits.
They clip to the text box inside the field, fill it, and paint the
region in the `region' colour, the text of the hidden buffer with
the composed text at point, underlined, and the caret in the
`cursor' colour.
The text scrolls left so that the caret shows.  Every entry has the
text box as its box, so a strip that holds one holds all."
  (when-let* ((key (a2ui-canvas-view-field-key view))
              (node (gethash key (a2ui-canvas-view-nodes view)))
              ((a2ui-canvas-layout--prop node :hit))
              (buffer (a2ui-canvas-view-field view))
              ((buffer-live-p buffer)))
    (pcase-let* ((theme (a2ui-canvas-view-theme view))
                 (colour (lambda (role)
                           (or (plist-get theme role)
                               (plist-get a2ui-canvas-layout-default-theme role)
                               (plist-get theme :foreground))))
                 (font (a2ui-canvas-layout--prop node :font))
                 (inner (a2ui-canvas--field-inner node))
                 (`[,ix ,iy ,iw ,ih] inner)
                 (text (a2ui-canvas--field-text buffer))
                 (pt (with-current-buffer buffer (1- (point))))
                 (region (with-current-buffer buffer
                           (and (region-active-p) (/= (mark) (point))
                                (cons (1- (region-beginning)) (1- (region-end))))))
                 (composing (or (a2ui-canvas-view-field-composing view) ""))
                 (display (a2ui-canvas--field-display
                           node (concat (substring text 0 pt) composing (substring text pt))))
                 (shift (lambda (i) (if (> i pt) (+ i (length composing)) i)))
                 (caret (a2ui-canvas--caret display font (+ pt (length composing))))
                 (total (aref (funcall a2ui-canvas-measure-function display font 0) 0))
                 (scroll (min (a2ui-canvas-view-field-scroll view) (max 0 (- total iw -1))))
                 (cx (aref caret 0))
                 (out nil))
      (cond ((< cx scroll) (setq scroll cx))
            ((> cx (+ scroll iw -1)) (setq scroll (- cx iw -1))))
      (setf (a2ui-canvas-view-field-scroll view) scroll)
      (push (vconcat [clip] inner) out)
      (push (vector 'rect ix iy iw ih (funcall colour :background)) out)
      (when region
        (let ((from (a2ui-canvas--caret display font (funcall shift (car region))))
              (to (a2ui-canvas--caret display font (funcall shift (cdr region)))))
          (push (vector 'rect (+ ix (- (aref from 0) scroll)) (+ iy (aref from 1))
                        (max 1 (- (aref to 0) (aref from 0))) (aref from 2)
                        (funcall colour :region))
                out)))
      (push (vector 'text (- ix scroll) iy 0 font (funcall colour :foreground) display) out)
      ;; Composed text is underlined, as `ns-working-text-face' does.
      (unless (string-empty-p composing)
        (let* ((from (a2ui-canvas--caret display font pt))
               (y (+ iy (aref from 1) (aref from 2) -1)))
          (push (vector 'line (+ ix (- (aref from 0) scroll)) y (+ ix (- cx scroll)) y
                        (funcall colour :foreground) 1)
                out)))
      (push (vector 'rect (+ ix (- cx scroll)) (+ iy (aref caret 1)) 1 (aref caret 2)
                    (funcall colour :cursor))
            out)
      (push (vector 'unclip) out)
      (mapcar (lambda (op) (cons inner op)) (nreverse out)))))

(defun a2ui-canvas--field-click (view node x y)
  "Put the caret of VIEW's edited field NODE at surface pixel X Y.
The mark is deactivated, and the field painted again."
  (pcase-let* ((`[,ix ,iy ,_ ,_] (a2ui-canvas--field-inner node))
               (buffer (a2ui-canvas--field-buffer view))
               (display (a2ui-canvas--field-display node (a2ui-canvas--field-text buffer)))
               (index (a2ui-canvas--index-at display (a2ui-canvas-layout--prop node :font)
                                             (+ (- x ix) (a2ui-canvas-view-field-scroll view))
                                             (max 0 (- y iy)))))
    (with-current-buffer buffer
      (goto-char (1+ (max 0 (min index (buffer-size)))))
      (deactivate-mark))
    (a2ui-canvas--paint-changed view)))

;;;;;;; Edit buffer

(defun a2ui-canvas--edit-text (view node)
  "Edit the value of TextField NODE of VIEW in a buffer of its own.
This is vui's edit buffer, for longText fields.  The new text is
written to the data model on commit, unless the surface was deleted
meanwhile.  An obscured field cannot be edited there."
  (let* ((surface (a2ui-canvas--surface view))
         (c (a2ui-canvas-node-component node))
         (scope (a2ui-canvas-node-scope node))
         (path (a2ui-binding-path c "value" scope))
         (label (a2ui-render-string c "label" surface scope)))
    (when (equal (gethash "variant" c) "obscured")
      (user-error "This field hides its text"))
    (a2ui-vui-edit-text (if (string-empty-p label) (gethash "id" c) label)
                        (a2ui-canvas--field-value view node)
                        (lambda (text)
                          (when (eq surface (a2ui-session-surface
                                             (a2ui-surface-session surface)
                                             (a2ui-surface-id surface)))
                            (a2ui-render-write surface path text))))))

(defun a2ui-canvas-edit-text ()
  "Edit the focused text field's value in a buffer of its own.
This is the way to edit a longText field, as in vui.
\\<a2ui-edit-mode-map>\\[a2ui-edit-commit] there saves the text, \
and \\[a2ui-edit-abort] cancels."
  (interactive)
  (let* ((view (a2ui-canvas--current-view))
         (node (a2ui-canvas-focused-node view)))
    (unless (and node (equal (a2ui-canvas-node-type node) "TextField"))
      (user-error "No text field has focus; TAB moves to one"))
    (a2ui-canvas--edit-text view node)))

(defun a2ui-canvas--wheel-events ()
  "Return the wheel events that `a2ui-canvas-area-map' binds by name.
They are wheel-up, wheel-down, wheel-left and wheel-right.  Since
Emacs 30, `mouse-wheel-buttons' makes all wheel events into these.
Before Emacs 30, the events of `mouse-wheel-up-event' and its
relatives are bound too.  Each event comes plain, double and triple,
with no modifier, with C-, M-, S-, or two of them, and with each
modifier list of `mouse-wheel-scroll-amount'."
  (let ((bases (seq-filter
                #'symbolp
                (list 'wheel-up 'wheel-down 'wheel-left 'wheel-right
                      (bound-and-true-p mouse-wheel-up-event)
                      (bound-and-true-p mouse-wheel-down-event)
                      (bound-and-true-p mouse-wheel-left-event)
                      (bound-and-true-p mouse-wheel-right-event)
                      (bound-and-true-p mouse-wheel-up-alternate-event)
                      (bound-and-true-p mouse-wheel-down-alternate-event)
                      (bound-and-true-p mouse-wheel-left-alternate-event)
                      (bound-and-true-p mouse-wheel-right-alternate-event))))
        (mods (append '(() (control) (meta) (shift)
                        (control meta) (control shift) (meta shift))
                      (seq-filter #'listp
                                  (mapcar #'car-safe
                                          (bound-and-true-p mouse-wheel-scroll-amount)))))
        events)
    (dolist (base (delete-dups (delq nil bases)))
      (dolist (repeat '(() (double) (triple)))
        (dolist (mod mods)
          (push (event-convert-list (append mod repeat (list base))) events))))
    (delete-dups (nreverse events))))

(defvar a2ui-canvas-area-map
  (let ((map (define-keymap
               "<down-mouse-1>" #'ignore
               "<mouse-1>" #'a2ui-canvas-mouse-click
               "<mouse-movement>" #'a2ui-canvas-mouse-move)))
    ;; The default binding takes every other mouse event.  The wheel
    ;; events have their own bindings too, so `lookup-key' finds them.
    (define-key map [t] #'a2ui-canvas-mouse-pass-through)
    (dolist (event (a2ui-canvas--wheel-events))
      (define-key map (vector event) #'a2ui-canvas-mouse-pass-through))
    map)
  "Keymap of mouse events over a hot spot of a canvas strip.
Emacs puts `a2ui-canvas-area' before these events.  mouse-1,
down-mouse-1 and mouse-movement are the canvas's own.  All other
mouse events, the wheel included, run
`a2ui-canvas-mouse-pass-through', which runs the command they have
without the prefix.")

(defvar-keymap a2ui-canvas-mode-map
  :doc "Keymap of `a2ui-canvas-mode'.
Hot spots of a strip's :map prefix their mouse events with
`a2ui-canvas-area'.  The keys of `a2ui-canvas-area-map' come after
that prefix."
  "TAB" #'a2ui-canvas-focus-next
  "<backtab>" #'a2ui-canvas-focus-previous
  "S-<tab>" #'a2ui-canvas-focus-previous
  "RET" #'a2ui-canvas-activate
  "SPC" #'a2ui-canvas-press
  "<left>" #'a2ui-canvas-left
  "<right>" #'a2ui-canvas-right
  "<up>" #'a2ui-canvas-up
  "<down>" #'a2ui-canvas-down
  "<escape>" #'a2ui-canvas-close-modal
  "M-w" #'a2ui-canvas-copy
  "C-c '" #'a2ui-canvas-edit-text
  "C-c C-t" #'a2ui-surface-toggle-renderer
  "<down-mouse-1>" #'ignore
  "<mouse-1>" #'a2ui-canvas-mouse-click
  "<mouse-movement>" #'a2ui-canvas-mouse-move
  "<a2ui-canvas-area>" a2ui-canvas-area-map)

;;;;; Mounting

(defun a2ui-canvas--surface-views (session surface-id)
  "Return the live canvas views of SESSION's SURFACE-ID.
They are the view of its own buffer, if it has one, and its inline
views."
  (let ((own (a2ui-canvas-view session surface-id)))
    (append (and own (list own))
            (seq-filter (lambda (view) (equal (a2ui-canvas-view-surface-id view) surface-id))
                        (a2ui-canvas--session-inline-views session)))))

(defun a2ui-canvas--on-change (session surface-id)
  "Schedule a render of SESSION's SURFACE-ID, in each canvas view of it.
A surface no canvas view shows is left to other renderers."
  (mapc #'a2ui-canvas-schedule (a2ui-canvas--surface-views session surface-id)))

(defun a2ui-canvas-attach (session)
  "Make the canvas renderer a change listener of SESSION.
An existing `on-change-fn' keeps being called."
  (unless (gethash session a2ui-canvas--views)
    (puthash session (make-hash-table :test 'equal) a2ui-canvas--views)
    (let ((previous (a2ui-session-on-change-fn session)))
      (setf (a2ui-session-on-change-fn session)
            (lambda (surface-id)
              (when previous (funcall previous surface-id))
              (a2ui-canvas--on-change session surface-id)))))
  session)

(defun a2ui-canvas--detach (view)
  "Stop VIEW: cancel its render, kill its field buffer, and forget it.
Its text stays in its buffer."
  (when-let* ((timer (a2ui-canvas-view-timer view)))
    (cancel-timer timer)
    (setf (a2ui-canvas-view-timer view) nil))
  (when (buffer-live-p (a2ui-canvas-view-field view))
    (kill-buffer (a2ui-canvas-view-field view)))
  (let ((session (a2ui-canvas-view-session view)))
    (if (a2ui-canvas-view-start view)
        (progn
          (puthash session (delq view (gethash session a2ui-canvas--inline)) a2ui-canvas--inline)
          (when (buffer-live-p (a2ui-canvas-view-buffer view))
            (with-current-buffer (a2ui-canvas-view-buffer view)
              (setq a2ui-canvas--inline-views (delq view a2ui-canvas--inline-views)))))
      (when-let* ((views (gethash session a2ui-canvas--views)))
        (when (eq (gethash (a2ui-canvas-view-surface-id view) views) view)
          (remhash (a2ui-canvas-view-surface-id view) views))))))

(defun a2ui-canvas--teardown ()
  "Forget the current buffer's views, when the buffer is killed."
  (mapc #'a2ui-canvas--detach (a2ui-canvas--buffer-views (current-buffer))))

(defun a2ui-canvas-refresh (&rest _)
  "Render the surface in the current buffer again, repainting every strip."
  (interactive)
  (when a2ui-canvas--view
    (a2ui-canvas-rebuild a2ui-canvas--view)))

(define-derived-mode a2ui-canvas-mode special-mode "A2UI Canvas"
  "Major mode of buffers that show an A2UI surface on canvas strips.
Each buffer line is one strip of the surface.  \\`g' repaints it.
TAB and S-TAB move the focus, RET and SPC press a Button or toggle a
CheckBox, and a click does the same.  RET opens a menu or a date
picker, and the arrow keys step a Slider, switch Tabs and move
between options.  A focused TextField is edited in place with the
usual editing keys (see `a2ui-canvas-field-mode'), and
\\[a2ui-canvas-edit-text] edits a longText field in a buffer of its
own.  \\`M-w' copies the focused component's text,
\\[a2ui-canvas-close-modal] closes an open Modal, and
\\[a2ui-surface-toggle-renderer] shows the surface with vui instead.

\\{a2ui-canvas-mode-map}"
  (setq-local line-spacing 0
              track-mouse t
              truncate-lines t
              cursor-type nil
              cursor-in-non-selected-windows nil
              show-trailing-whitespace nil
              revert-buffer-function #'a2ui-canvas-refresh)
  (add-hook 'window-size-change-functions #'a2ui-canvas--window-changed nil t)
  (add-hook 'window-buffer-change-functions #'a2ui-canvas--window-changed nil t)
  (add-hook 'kill-buffer-hook #'a2ui-canvas--teardown nil t))

(defun a2ui-canvas--watch ()
  "Rebuild canvas views when the theme or a text scale changes."
  (add-hook 'enable-theme-functions #'a2ui-canvas-rebuild-all)
  (add-hook 'disable-theme-functions #'a2ui-canvas-rebuild-all)
  (add-hook 'text-scale-mode-hook #'a2ui-canvas--text-scale-changed))

(defun a2ui-canvas-mount-in (session surface-id buffer)
  "Mount SESSION's SURFACE-ID in BUFFER, on canvas strips, and return the view.
Whatever BUFFER showed before is erased.  BUFFER is not displayed,
and its first render is scheduled."
  (a2ui-canvas-attach session)
  (a2ui-canvas--watch)
  (let ((view (a2ui-canvas-view--make :session session :surface-id surface-id
                                      :buffer buffer)))
    (with-current-buffer buffer
      (a2ui-canvas-mode)
      (let ((inhibit-read-only t))
        (erase-buffer))
      (setq a2ui-canvas--view view
            a2ui-vui-session session
            a2ui-vui-surface-id surface-id)
      (a2ui-surface-mode 1)
      (setq-local revert-buffer-function #'a2ui-canvas-refresh))
    (puthash surface-id view (gethash session a2ui-canvas--views))
    (a2ui-canvas-schedule view)
    view))

(defun a2ui-canvas-mount (session surface-id)
  "Mount SESSION's SURFACE-ID in a canvas buffer, and return the buffer.
A surface that has a canvas view keeps its buffer.  The buffer is
not displayed, and its first render is scheduled."
  (a2ui-canvas-attach session)
  (if-let* ((view (a2ui-canvas-view session surface-id)))
      (a2ui-canvas-view-buffer view)
    (a2ui-canvas-view-buffer
     (a2ui-canvas-mount-in session surface-id
                           (get-buffer-create (a2ui-vui--buffer-name surface-id))))))

(defun a2ui-canvas-show-surface (session surface-id)
  "Display SURFACE-ID of SESSION on canvas strips, and return its buffer.
The buffer is mounted when needed, displayed with
`a2ui-vui-display-action', and rendered at once at its window's width.
`a2ui-show-surface' calls this when the canvas is the renderer."
  (let ((buffer (a2ui-canvas-mount session surface-id)))
    (display-buffer buffer a2ui-vui-display-action)
    (a2ui-canvas-render (buffer-local-value 'a2ui-canvas--view buffer))
    buffer))

;;;;; Inline surfaces

;; Section 8 of the design.  A surface inside a chat buffer (agent-shell,
;; gptel) is the same stack of strips, put in the buffer between two
;; markers as read-only lines.  The lines carry the view as their
;; `a2ui-canvas-view' property, and its keys as their `keymap'
;; property, so the keys of `a2ui-canvas-mode-map' work while point is
;; on the surface, and the rest of the buffer keeps its own keys.
;; There is no hover mark, because the chat buffer does not track the
;; mouse.

(defun a2ui-canvas--session-inline-views (session)
  "Return SESSION's live inline canvas views, and forget the dead ones."
  (let ((views (gethash session a2ui-canvas--inline)))
    (dolist (view views)
      (unless (a2ui-canvas--inline-live-p view)
        (a2ui-canvas--detach view)))
    (gethash session a2ui-canvas--inline)))

(defun a2ui-canvas--inline-live-p (view)
  "Return non-nil when inline VIEW's text is still in its buffer."
  (let ((buffer (a2ui-canvas-view-buffer view))
        (start (a2ui-canvas-view-start view)))
    (and (buffer-live-p buffer)
         (marker-position start)
         (with-current-buffer buffer
           (and (< (marker-position start) (point-max))
                (eq (get-text-property (marker-position start) 'a2ui-canvas-view) view))))))

(defun a2ui-canvas--inline-base-map ()
  "Return the keys of `a2ui-canvas-mode-map' without those of its parent.
The parent, `special-mode-map', has keys such as \\`g' and \\`q' that
would act on the whole chat buffer."
  (let ((map (copy-keymap a2ui-canvas-mode-map)))
    (set-keymap-parent map nil)
    map))

(defun a2ui-canvas--inline-keymap (view &optional keys)
  "Return the keymap of inline VIEW's text.
It is the keys of `a2ui-canvas-field-mode-map' while a field is
edited, then KEYS, the keys of a focused chart, then those of
`a2ui-canvas-mode-map'."
  (make-composed-keymap (delq nil (list (and (a2ui-canvas-view-field-key view)
                                             a2ui-canvas-field-mode-map)
                                        keys))
                        (a2ui-canvas--inline-base-map)))

(defun a2ui-canvas--set-inline-keymap (view keys)
  "Give inline VIEW's text its keymap, with KEYS over the usual ones.
Call it in VIEW's buffer."
  (let ((map (a2ui-canvas--inline-keymap view keys))
        (bounds (a2ui-canvas--bounds view)))
    (setf (a2ui-canvas-view-keymap view) map)
    (when (and (car bounds) (< (car bounds) (cdr bounds)))
      (with-silent-modifications
        (put-text-property (car bounds) (cdr bounds) 'keymap map)))))

(defun a2ui-canvas--insert-inline (view)
  "Replace inline VIEW's region with its strips, in its buffer.
The text starts with a newline when VIEW's NEWLINE is set, and ends
with one.  It is read-only and carries the view, its keymap and its
PROPERTIES.  Point and the windows' points and starts keep their
place: before the region, at the same line in it, or at the same
distance after it."
  (let* ((start (a2ui-canvas-view-start view))
         (end (a2ui-canvas-view-end view))
         (beg (marker-position start))
         (old (marker-position end))
         (text (concat (and (a2ui-canvas-view-newline view) "\n")
                       (a2ui-canvas--strips-text view)
                       "\n"))
         (inhibit-read-only t)
         (buffer-undo-list t)
         (windows (get-buffer-window-list (current-buffer) nil t)))
    (add-text-properties 0 (length text)
                         (append (list 'a2ui-canvas-view view
                                       'keymap (or (a2ui-canvas-view-keymap view)
                                                   (a2ui-canvas--inline-keymap view))
                                       'read-only t
                                       'rear-nonsticky t)
                                 (a2ui-canvas-view-properties view))
                         text)
    (cl-flet* ((where (pos)
                 (cond ((< pos beg) (cons 'before pos))
                       ((>= pos old) (cons 'after (- pos old)))
                       (t (cons 'in (cl-count ?\n (buffer-substring-no-properties beg pos))))))
               (back (place)
                 (pcase place
                   (`(before . ,pos) pos)
                   (`(after . ,distance) (+ (marker-position end) distance))
                   (`(in . ,lines) (save-excursion
                                     (goto-char beg)
                                     (forward-line lines)
                                     (min (point) (max beg (1- (marker-position end)))))))))
      (let ((point (where (point)))
            (places (mapcar (lambda (w) (list w (where (window-point w)) (where (window-start w))))
                            windows)))
        (delete-region beg old)
        (goto-char beg)
        (insert text)
        (set-marker start beg)
        (set-marker end (point))
        (goto-char (back point))
        (pcase-dolist (`(,window ,wpoint ,wstart) places)
          (set-window-point window (back wpoint))
          (set-window-start window (back wstart) t))))))

;;;###autoload
(defun a2ui-canvas-insert-surface (session surface-id &optional position properties)
  "Show SURFACE-ID of SESSION on canvas strips inside the current buffer.
The strips go at POSITION, point by default, as read-only lines, and
the rest of the buffer stays editable.  The surface is live, as in
its own buffer, and the keys of `a2ui-canvas-mode-map' work while
point is on it.  PROPERTIES, a plist, go on its text, e.g. (gptel
ignore) to keep it out of a gptel prompt.  Return the view;
`a2ui-render-inline-bounds' gives its region, and
`a2ui-canvas-remove-inline' removes it.  `a2ui-insert-surface' calls
this when the canvas is the renderer."
  (a2ui-canvas-attach session)
  (a2ui-canvas--watch)
  (let* ((pos (or position (point)))
         (view (a2ui-canvas-view--make
                :session session :surface-id surface-id :buffer (current-buffer)
                :start (copy-marker pos t) :end (copy-marker pos)
                :newline (save-excursion (goto-char pos) (not (bolp)))
                :properties properties)))
    (push view a2ui-canvas--inline-views)
    (push view (gethash session a2ui-canvas--inline))
    (add-hook 'window-size-change-functions #'a2ui-canvas--window-changed nil t)
    (add-hook 'window-buffer-change-functions #'a2ui-canvas--window-changed nil t)
    (add-hook 'kill-buffer-hook #'a2ui-canvas--teardown nil t)
    (a2ui-canvas--insert-inline view)
    (a2ui-canvas-render view)
    view))

(defun a2ui-canvas-remove-inline (view &optional text)
  "Remove inline VIEW from its buffer, and put TEXT in its place.
TEXT is nil or a string.  Return the position where the region
started, or nil when VIEW's buffer is dead."
  (a2ui-canvas--detach view)
  (let ((buffer (a2ui-canvas-view-buffer view))
        (start (a2ui-canvas-view-start view))
        (end (a2ui-canvas-view-end view)))
    (prog1 (when (and (buffer-live-p buffer) (marker-position start))
             (with-current-buffer buffer
               (let ((inhibit-read-only t)
                     (beg (marker-position start)))
                 (save-excursion
                   (delete-region beg (max beg (marker-position end)))
                   (goto-char beg)
                   (when text (insert text)))
                 beg)))
      (set-marker start nil)
      (set-marker end nil))))

(cl-defmethod a2ui-render-inline-bounds ((view a2ui-canvas-view))
  "Return (START . END), the region of inline canvas VIEW, or nil."
  (and (a2ui-canvas-view-start view)
       (a2ui-canvas--inline-live-p view)
       (cons (marker-position (a2ui-canvas-view-start view))
             (marker-position (a2ui-canvas-view-end view)))))

(defun a2ui-canvas--shows (session surface-id)
  "Tell `a2ui-render-view-functions' where the canvas shows SURFACE-ID of SESSION."
  (if-let* ((view (a2ui-canvas-view session surface-id)))
      (a2ui-canvas-view-buffer view)
    (and (seq-some (lambda (view) (equal (a2ui-canvas-view-surface-id view) surface-id))
                   (a2ui-canvas--session-inline-views session))
         'inline)))

(add-hook 'a2ui-render-view-functions #'a2ui-canvas--shows)

;;;;; Switching renderers

;; The data model and the view state (the selected tab, a filter, a
;; chart's focused datum) live in the core and in vui's store, which
;; both renderers read.  So a surface moves from one renderer to the
;; other with nothing lost but the focus.

(defun a2ui-canvas--vui-inline-at (pos)
  "Return the inline vui instance of an A2UI surface at POS, or nil."
  (seq-find (lambda (instance)
              (and (vui-instance-def instance)
                   (eq (vui-component-def-name (vui-instance-def instance))
                       'a2ui-vui-inline-view)
                   (pcase (vui--inline-bounds instance)
                     (`(,start . ,end) (and (<= start pos) (< pos end))))))
            (bound-and-true-p vui--inline-instances)))

(defun a2ui-canvas--require-available ()
  "Signal a `user-error' unless the selected frame can show canvases."
  (when-let* ((reason (a2ui-canvas-unavailable-reason)))
    (user-error "The canvas renderer is not available: %s" reason)))

;;;###autoload
(defun a2ui-surface-toggle-renderer ()
  "Show the surface here in the other renderer, in the same place.
A surface buffer on canvas strips shows the surface with vui, and a
vui surface buffer shows it on canvas strips.  Inside a chat buffer,
the inline surface at point switches the same way.  The data model
lives in the core, so its values stay.  Only the focus is lost.  The
switch to the canvas needs a frame that can show it: see
`a2ui-canvas-available-p'."
  (interactive)
  (let ((inline (and (not a2ui-canvas--view) (get-text-property (point) 'a2ui-canvas-view)))
        (vui-inline (a2ui-canvas--vui-inline-at (point))))
    (cond
     (a2ui-canvas--view
      (let* ((view a2ui-canvas--view)
             (session (a2ui-canvas-view-session view))
             (id (a2ui-canvas-view-surface-id view)))
        (a2ui-canvas--detach view)
        (when a2ui-canvas-field-mode (a2ui-canvas-field-mode -1))
        (setq a2ui-canvas--view nil)
        (let ((inhibit-read-only t))
          (erase-buffer))
        (a2ui-vui-mount session id (current-buffer))
        (message "Surface %s: vui" id)))
     (inline
      (let* ((session (a2ui-canvas-view-session inline))
             (id (a2ui-canvas-view-surface-id inline))
             (properties (a2ui-canvas-view-properties inline))
             (pos (a2ui-canvas-remove-inline inline)))
        (a2ui-vui-insert-inline session id pos properties)
        (message "Surface %s: vui" id)))
     (vui-inline
      (a2ui-canvas--require-available)
      (let* ((props (vui-instance-props vui-inline))
             (session (plist-get props :session))
             (id (plist-get props :surface-id))
             (pos (car (vui--inline-bounds vui-inline))))
        (vui-unmount vui-inline)
        (a2ui-canvas-insert-surface session id pos (plist-get props :properties))
        (message "Surface %s: canvas" id)))
     ((and a2ui-vui-session
           (eq (car (a2ui-vui--view a2ui-vui-session a2ui-vui-surface-id)) (current-buffer)))
      (a2ui-canvas--require-available)
      (let ((session a2ui-vui-session)
            (id a2ui-vui-surface-id)
            (buffer (current-buffer)))
        (vui-unmount buffer)
        (a2ui-canvas-render (a2ui-canvas-mount-in session id buffer))
        (message "Surface %s: canvas" id)))
     (t (user-error "No A2UI surface here")))))

(provide 'a2ui-canvas)
;;; a2ui-canvas.el ends here
