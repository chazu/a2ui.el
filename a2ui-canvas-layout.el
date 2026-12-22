;;; a2ui-canvas-layout.el --- Layout and draw list of the canvas renderer -*- lexical-binding: t; -*-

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

;; The pure part of the canvas renderer (docs/canvas-renderer.md,
;; sections 2, 3.3 and 4).  `a2ui-canvas-layout-surface' takes a
;; surface and a width, and does three steps:
;;
;; 1. It builds a tree of nodes from the surface's components, with
;;    the shared helpers of `a2ui-render'.
;; 2. It lays the tree out.  Each node gets a box [X Y W H] in logical
;;    pixels and a key, the same key that `a2ui-render-key' gives.
;; 3. It emits a draw list for the module's `a2ui-canvas-paint'.  Each
;;    entry is (BOX . OP), where BOX bounds what OP paints, so a view
;;    can cut the list into strips.
;;
;; The layout measures text with a measurer function, called as
;; (MEASURE TEXT FONT WIDTH) and returning [W H BASELINE LINES], as
;; the module's `a2ui-canvas-measure' does.  WIDTH 0 means no
;; wrapping.  Tests pass `a2ui-canvas-layout-fixed-measurer', so they
;; run without the module.
;;
;; Theme colours are a plist argument (see
;; `a2ui-canvas-layout-default-theme'), so this file reads no colours
;; from faces.  Fonts are a plist argument too.  Its default comes
;; from the faces `variable-pitch' (prose) and `fixed-pitch' (code),
;; through `a2ui-canvas-layout-face-spec'.
;;
;; Charts, Heatmaps and Diagrams (section 9 of the design) use the
;; module's `marks', `gradient', `image' and `svg' ops, and text with
;; an ANGLE.  A Diagram the module cannot paint is a native image on
;; a buffer line of its own: the result's :slots list those lines.
;;
;; Styled text is a `rich' op:
;;
;;   [rich X Y WIDTH FONT COLOUR TEXT SPANS]
;;
;; SPANS is a vector of [START END ATTRS].  START and END are
;; character indices into TEXT.  ATTRS is a plist with any of
;; :colour, :background, :weight, :slant, :underline,
;; :strike-through, :family, :scale and :link (see the module's
;; source for their values).  Markdown in Text gives spans through
;; `a2ui-canvas-layout-spans'.  Text that a major mode fontified gives
;; spans through `a2ui-canvas-layout-font-lock-spans', which resolves
;; each `face' property to ATTRS, so the canvas shows the user's own
;; font-lock colours.  A measurer that takes a fourth argument gets
;; the spans of rich text, so the module measures it with its styles.
;;
;; Other catalogs lay out their components through
;; `a2ui-canvas-layout-builders'.  A builder returns a node made of
;; the node types this file lays out.  Besides the basic catalog's,
;; they are Link (inline text that can take focus), Indent, Bar, Spark
;; and Table.  A node with a :focus prop takes focus as that type, and
;; its :activate prop, a function of no arguments, is what RET, SPC
;; and a click do.
;;
;; Widgets that take input in pieces (the options of a ChoicePicker,
;; the buttons and the track of a Slider, the titles of Tabs) have
;; parts: see `a2ui-canvas-layout-node-part'.  Each part has its own key,
;; the key vui gives the same piece, so the focus order matches
;; vui's.  An open Modal is laid out as a card over the surface, and
;; then only the card takes input.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'color)
(require 'dom)
(require 'a2ui-core)
(require 'a2ui-render)
(require 'a2ui-raster)
(require 'a2ui-chart)
(require 'a2ui-diagram)

(declare-function a2ui-canvas-measure "a2ui-canvas-module" (text font width))
(declare-function a2ui-canvas-measure-rich "a2ui-canvas-module" (text spans font width))

(defcustom a2ui-canvas-max-width 960
  "The largest width of a canvas surface, in logical pixels.
A wider window shows the surface at this width, left-aligned, so
long lines stay readable."
  :type 'natnum
  :group 'a2ui-canvas)

;;;; Metrics, theme and fonts

(defconst a2ui-canvas-layout-metrics
  '(:margin 12 :gap 8 :row-gap 12
    :card-padding 12 :card-radius 8 :border 1
    :divider-margin 4
    :button-padding-x 12 :button-padding-y 6 :button-radius 6
    :field-padding-x 8 :field-padding-y 6 :field-radius 4 :field-width 200
    :field-gap 4 :long-text-lines 3
    :check-size 16 :check-gap 8 :check-radius 3
    :option-gap 4 :chip-padding-x 10 :chip-padding-y 4 :chip-gap 8
    :slider-width 240 :slider-track 4 :slider-thumb 7
    :tab-padding-x 12 :tab-padding-y 6 :tab-indicator 2
    :icon-viewbox 24 :image-radius 4
    :modal-width 480 :modal-padding 16 :modal-radius 10
    :indent 16 :table-gap 16 :table-row-gap 4
    :bar-width 160 :table-bar-width 64 :bar-thickness 8
    :spark-step 8 :spark-min-width 24 :spark-max-width 240)
  "Spacing of the canvas layout, in logical pixels.")

(defconst a2ui-canvas-layout-image-heights
  '(("icon" . 24) ("avatar" . 40) ("smallFeature" . 120) ("mediumFeature" . 240)
    ("largeFeature" . 360) ("header" . 200))
  "The largest height of an Image, in logical pixels, for each variant.
An Image without a known variant is a mediumFeature.")

(defvar a2ui-canvas-layout--metrics nil "Spacing overrides for this layout.")
(defvar a2ui-canvas-layout--compact nil "Whether this layout uses narrow spacing.")

(defun a2ui-canvas-layout--metric (name)
  "Return the metric NAME of `a2ui-canvas-layout-metrics'."
  (or (plist-get a2ui-canvas-layout--metrics name)
      (plist-get a2ui-canvas-layout-metrics name)))

(defconst a2ui-canvas-layout-default-theme
  '(:background #xFFFFFFFF :foreground #xFF1F1F1F
    :surface #xFFF6F6F6 :border #xFFD2D2D2
    :accent #xFF2F5FD0 :on-accent #xFFFFFFFF
    :shadow #xFF7A7A7A :error #xFFC62828
    :success #xFF2E7D32 :warning #xFFB26A00
    :scrim #x66000000 :hover #xFFE3EAF6)
  "A light theme for the canvas layout.
Colours are ARGB fixnums.  The keys are :background, :foreground,
:surface (cards, buttons), :border, :accent (primary buttons, links,
checked boxes), :on-accent (text on the accent colour), :shadow
\(captions, labels), :error, :success, :warning, :scrim (the
translucent cover under an open Modal) and :hover (the mark under
the mouse, and selected Table rows).  The view supplies the active canvas style.")

(defconst a2ui-canvas-layout-heading-scales
  '(("h1" . 1.3) ("h2" . 1.2) ("h3" . 1.1) ("h4" . 1.0) ("h5" . 1.0))
  "Text variants that are headings, and the size of each against prose.
The sizes match the faces `a2ui-heading-1' to `a2ui-heading-5'.")

(defconst a2ui-canvas-layout--pango-weights
  '((thin . "Thin") (ultra-light . "Ultra-Light") (extra-light . "Ultra-Light")
    (light . "Light") (semi-light . "Semi-Light") (demi-light . "Semi-Light")
    (book . "Book") (medium . "Medium") (semi-bold . "Semi-Bold")
    (demi-bold . "Semi-Bold") (demibold . "Semi-Bold") (bold . "Bold")
    (extra-bold . "Ultra-Bold") (ultra-bold . "Ultra-Bold")
    (heavy . "Heavy") (black . "Heavy") (ultra-heavy . "Ultra-Heavy"))
  "Emacs face weights and their Pango names.  Normal has no name.")

(defun a2ui-canvas-layout-font-string (spec)
  "Return the Pango font description string of font SPEC.
SPEC is (FAMILY WEIGHT SLANT PIXELS), where WEIGHT and SLANT are
face attribute values, such as `bold' and `italic'."
  (pcase-let ((`(,family ,weight ,slant ,px) spec))
    (string-join (delq nil (list family
                                 (cdr (assq weight a2ui-canvas-layout--pango-weights))
                                 (pcase slant
                                   ((or 'italic 'reverse-italic) "Italic")
                                   ((or 'oblique 'reverse-oblique) "Oblique"))
                                 (format "%dpx" px)))
                 " ")))

(defun a2ui-canvas-layout-face-spec (face &optional frame family)
  "Return the font spec (FAMILY WEIGHT SLANT PIXELS) of FACE on FRAME.
The family, weight and slant are FACE's, with inheritance.  The
pixel size comes from `font-info' of FACE's font on a graphic frame,
and from its :height elsewhere.  FAMILY is the family to use when
FACE has none."
  (let* ((fam (face-attribute face :family frame t))
         (weight (face-attribute face :weight frame t))
         (slant (face-attribute face :slant frame t))
         (font (and (display-graphic-p frame) (face-font face frame)))
         (info (and font (ignore-errors (font-info font frame))))
         (height (face-attribute face :height frame t)))
    (list (if (and (stringp fam) (not (string-empty-p fam))) fam (or family "Sans"))
          (if (and weight (symbolp weight) (not (eq weight 'unspecified))) weight 'normal)
          (if (and slant (symbolp slant) (not (eq slant 'unspecified))) slant 'normal)
          (cond ((and info (natnump (aref info 2)) (> (aref info 2) 0)) (aref info 2))
                ((and (integerp height) (>= height 50)) (round height 10))
                (t 13)))))

(defun a2ui-canvas-layout-face-font (face &optional frame family)
  "Return the Pango font description string of FACE on FRAME.
FAMILY is the family to use when FACE has none."
  (a2ui-canvas-layout-font-string (a2ui-canvas-layout-face-spec face frame family)))

(defun a2ui-canvas-layout-default-fonts (&optional frame)
  "Return the fonts plist of the canvas layout from the faces on FRAME.
Prose comes from `variable-pitch', code from `fixed-pitch'."
  (list :prose (a2ui-canvas-layout-face-spec 'variable-pitch frame "Sans")
        :code (a2ui-canvas-layout-face-spec 'fixed-pitch frame "Monospace")))

;;;; Measurers

(defun a2ui-canvas-layout-fixed-measurer (&optional ratio)
  "Return a measurer with a fixed width per character, for tests.
A character of a font of N pixels is N times RATIO (default 0.5)
pixels wide, rounded down.  A line is N + N/4 pixels high, and the
baseline is at N.  Text wraps at spaces, and a word longer than a
line breaks anywhere.  Each newline starts a line.  The spans of
rich text change nothing."
  (let ((ratio (or ratio 0.5)))
    (lambda (text font width &optional _spans)
      (let* ((px (if (string-match "\\([0-9]+\\)px\\'" font)
                     (string-to-number (match-string 1 font))
                   14))
             (cw (max 1 (floor (* px ratio))))
             (lh (+ px (/ px 4)))
             (limit (and (> width 0) (max 1 (/ width cw))))
             (lines 0) (widest 0))
        (dolist (para (split-string text "\n"))
          (let ((len 0))
            (dolist (word (split-string para " "))
              (let ((wl (length word)))
                (cond ((or (null limit) (= len 0) (<= (+ len 1 wl) limit))
                       (setq len (if (= len 0) wl (+ len 1 wl))))
                      (t (setq widest (max widest len) lines (1+ lines) len wl)))
                ;; A word longer than a line breaks anywhere.
                (while (and limit (> len limit))
                  (setq widest (max widest limit) lines (1+ lines) len (- len limit)))))
            (setq widest (max widest len) lines (1+ lines))))
        (vector (* widest cw) (* lines lh) px lines)))))

(defvar a2ui-canvas-layout--cache (make-hash-table :test 'equal)
  "Measurements of the module, keyed by (TEXT FONT WIDTH SPANS).")

(defvar a2ui-canvas-layout--scenes)

(defun a2ui-canvas-layout-clear-cache ()
  "Forget every cached text measurement, as after a theme change.
The charts laid out with them are forgotten too."
  (clrhash a2ui-canvas-layout--cache)
  (clrhash a2ui-canvas-layout--scenes))

(defun a2ui-canvas-layout-module-measure (text font width &optional spans)
  "Measure TEXT in FONT at WIDTH with the module, through a cache.
SPANS, a vector of [START END ATTRS], styles TEXT as in a rich op."
  (let ((key (list text font width spans)))
    (or (gethash key a2ui-canvas-layout--cache)
        (puthash key (if (and spans (> (length spans) 0))
                         (a2ui-canvas-measure-rich text spans font width)
                       (a2ui-canvas-measure text font width))
                 a2ui-canvas-layout--cache))))

;;;; SVG paths

;; An Icon may give its shape as {"svgPath": D}, SVG path data in a
;; 24 by 24 view box.  The module's `path' op knows M, L, C and Z in
;; absolute coordinates, so the parser turns every SVG command into
;; those: relative ones become absolute, H and V become L, S, Q and T
;; become C, and an arc becomes one C per quarter turn.

(defun a2ui-canvas-layout--arc (x1 y1 rx ry angle large sweep x2 y2)
  "Return the cubic segments of an SVG arc from X1 Y1 to X2 Y2.
RX, RY, ANGLE (degrees), LARGE and SWEEP are the arc's parameters,
as in SVG's A command.  Each segment is a list (C1X C1Y C2X C2Y X Y).
A zero radius gives a straight segment."
  (cond
   ((and (= x1 x2) (= y1 y2)) nil)
   ((or (= rx 0) (= ry 0)) (list (list x1 y1 x2 y2 x2 y2)))
   (t
    (let* ((rx (abs rx)) (ry (abs ry))
           (phi (degrees-to-radians angle))
           (cs (cos phi)) (sn (sin phi))
           (dx (/ (- x1 x2) 2.0)) (dy (/ (- y1 y2) 2.0))
           (x1p (+ (* cs dx) (* sn dy)))
           (y1p (- (* cs dy) (* sn dx)))
           (lam (+ (/ (* x1p x1p) (* rx rx)) (/ (* y1p y1p) (* ry ry)))))
      (when (> lam 1)
        (setq rx (* rx (sqrt lam)) ry (* ry (sqrt lam))))
      (let* ((num (- (* rx rx ry ry) (* rx rx y1p y1p) (* ry ry x1p x1p)))
             (den (+ (* rx rx y1p y1p) (* ry ry x1p x1p)))
             (coef (* (if (eq large sweep) -1 1)
                      (if (> den 0) (sqrt (max 0 (/ num den))) 0)))
             (cxp (* coef (/ (* rx y1p) ry)))
             (cyp (* coef (- (/ (* ry x1p) rx))))
             (cx (+ (- (* cs cxp) (* sn cyp)) (/ (+ x1 x2) 2.0)))
             (cy (+ (* sn cxp) (* cs cyp) (/ (+ y1 y2) 2.0)))
             (angle-of (lambda (ux uy vx vy)
                         (atan (- (* ux vy) (* uy vx)) (+ (* ux vx) (* uy vy)))))
             (ux (/ (- x1p cxp) rx)) (uy (/ (- y1p cyp) ry))
             (vx (/ (- (- x1p) cxp) rx)) (vy (/ (- (- y1p) cyp) ry))
             (theta (funcall angle-of 1 0 ux uy))
             (delta (funcall angle-of ux uy vx vy)))
        (cond ((and (not sweep) (> delta 0)) (setq delta (- delta (* 2 float-pi))))
              ((and sweep (< delta 0)) (setq delta (+ delta (* 2 float-pi)))))
        (let* ((n (max 1 (ceiling (/ (abs delta) (/ float-pi 2)))))
               (step (/ delta n))
               (k (* (/ 4.0 3) (tan (/ step 4))))
               (point (lambda (a)
                        (list (+ cx (* rx (cos a) cs) (- (* ry (sin a) sn)))
                              (+ cy (* rx (cos a) sn) (* ry (sin a) cs)))))
               (slope (lambda (a)
                        (list (- (+ (* rx (sin a) cs) (* ry (cos a) sn)))
                              (+ (- (* rx (sin a) sn)) (* ry (cos a) cs)))))
               segments)
          (dotimes (i n)
            (let* ((a (+ theta (* i step))) (b (+ a step))
                   (p0 (funcall point a)) (p3 (funcall point b))
                   (d0 (funcall slope a)) (d3 (funcall slope b)))
              (push (list (+ (nth 0 p0) (* k (nth 0 d0))) (+ (nth 1 p0) (* k (nth 1 d0)))
                          (- (nth 0 p3) (* k (nth 0 d3))) (- (nth 1 p3) (* k (nth 1 d3)))
                          (if (= i (1- n)) x2 (nth 0 p3)) (if (= i (1- n)) y2 (nth 1 p3)))
                    segments)))
          (nreverse segments)))))))

(defun a2ui-canvas-layout-svg-path (d)
  "Return SVG path data D as a list of absolute commands, or nil.
Each command is (M X Y), (L X Y), (C X1 Y1 X2 Y2 X Y) or (Z).
Malformed data gives nil."
  (let ((pos 0) (len (length d)) (cmd nil) (out nil)
        (x 0.0) (y 0.0) (sx 0.0) (sy 0.0)
        (cubic nil) (quad nil))
    (cl-labels
        ((skip () (while (and (< pos len) (memq (aref d pos) '(?\s ?\t ?\n ?\r ?,)))
                    (cl-incf pos)))
         (num ()
           (skip)
           (if (and (< pos len)
                    (eq (string-match "[-+]?\\(?:[0-9]+\\.?[0-9]*\\|\\.[0-9]+\\)\\(?:[eE][-+]?[0-9]+\\)?"
                                      d pos)
                        pos))
               (prog1 (float (string-to-number (match-string 0 d)))
                 (setq pos (match-end 0)))
             (throw 'bad nil)))
         (flag ()
           (skip)
           (if (and (< pos len) (memq (aref d pos) '(?0 ?1)))
               (prog1 (eq (aref d pos) ?1) (cl-incf pos))
             (throw 'bad nil)))
         (emit (&rest c) (push c out)))
      (catch 'bad
        (while (progn (skip) (< pos len))
          (let ((ch (aref d pos)))
            (cond ((memq ch '(?M ?m ?L ?l ?H ?h ?V ?v ?C ?c ?S ?s ?Q ?q ?T ?t ?A ?a ?Z ?z))
                   (setq cmd ch)
                   (cl-incf pos))
                  ((null cmd) (throw 'bad nil))))
          (let* ((rel (and (>= cmd ?a) (<= cmd ?z)))
                 (ox (if rel x 0)) (oy (if rel y 0))
                 (next-cubic nil) (next-quad nil))
            (pcase (upcase cmd)
              (?M (setq x (+ ox (num)) y (+ oy (num)) sx x sy y)
                  (emit 'M x y)
                  ;; Further pairs after a move are lines.
                  (setq cmd (if rel ?l ?L)))
              (?L (setq x (+ ox (num)) y (+ oy (num)))
                  (emit 'L x y))
              (?H (setq x (+ ox (num))) (emit 'L x y))
              (?V (setq y (+ oy (num))) (emit 'L x y))
              (?C (let* ((x1 (+ ox (num))) (y1 (+ oy (num)))
                         (x2 (+ ox (num))) (y2 (+ oy (num))))
                    (setq x (+ ox (num)) y (+ oy (num)) next-cubic (cons x2 y2))
                    (emit 'C x1 y1 x2 y2 x y)))
              (?S (let* ((x1 (if cubic (- (* 2 x) (car cubic)) x))
                         (y1 (if cubic (- (* 2 y) (cdr cubic)) y))
                         (x2 (+ ox (num))) (y2 (+ oy (num))))
                    (setq x (+ ox (num)) y (+ oy (num)) next-cubic (cons x2 y2))
                    (emit 'C x1 y1 x2 y2 x y)))
              ((or ?Q ?T)
               (let* ((q (if (eq (upcase cmd) ?Q)
                             (let ((qx (+ ox (num)))) (cons qx (+ oy (num))))
                           (if quad (cons (- (* 2 x) (car quad)) (- (* 2 y) (cdr quad)))
                             (cons x y))))
                      (x0 x) (y0 y))
                 (setq x (+ ox (num)) y (+ oy (num)) next-quad q)
                 (emit 'C (+ x0 (* (/ 2.0 3) (- (car q) x0))) (+ y0 (* (/ 2.0 3) (- (cdr q) y0)))
                       (+ x (* (/ 2.0 3) (- (car q) x))) (+ y (* (/ 2.0 3) (- (cdr q) y)))
                       x y)))
              (?A (let* ((rx (num)) (ry (num)) (angle (num)) (large (flag)) (sweep (flag))
                         (x0 x) (y0 y))
                    (setq x (+ ox (num)) y (+ oy (num)))
                    (dolist (seg (a2ui-canvas-layout--arc x0 y0 rx ry angle large sweep x y))
                      (apply #'emit 'C seg))))
              (?Z (setq x sx y sy cmd nil)
                  (emit 'Z)))
            (setq cubic next-cubic quad next-quad)))
        (nreverse out)))))

(defun a2ui-canvas-layout--icon-path-cmds (commands x y scale)
  "Return COMMANDS of `a2ui-canvas-layout-svg-path' as a path op's vector.
Each point is multiplied by SCALE and moved by X and Y."
  (vconcat
   (mapcan (lambda (c)
             (cons (car c)
                   (cl-loop for v in (cdr c) for i from 0
                            collect (/ (fround (* 100 (+ (if (cl-evenp i) x y) (* v scale))))
                                       100))))
           commands)))

;;;; Nodes

(cl-defstruct (a2ui-canvas-node (:constructor a2ui-canvas-node--make) (:copier nil))
  "One component laid out on a canvas."
  type id key component scope children box props)

(defvar a2ui-canvas-layout--measure nil "The measurer of the current layout.")
(defvar a2ui-canvas-layout--theme nil "The theme plist of the current layout.")
(defvar a2ui-canvas-layout--fonts nil "The fonts plist of the current layout.")
(defvar a2ui-canvas-layout--local nil
  "The view state function of the current layout, or nil.
It is called as (FN KEY DEFAULT), as `a2ui-vui-local' is with a
surface.")
(defvar a2ui-canvas-layout--images nil
  "The image function of the current layout, or nil.
See `a2ui-canvas-layout-surface'.")
(defvar a2ui-canvas-layout--rich nil
  "Non-nil when the measurer of the current layout takes spans.")

(defun a2ui-canvas-layout--prop (node prop)
  "Return PROP of NODE's props plist."
  (plist-get (a2ui-canvas-node-props node) prop))

(defun a2ui-canvas-layout--set (node prop value)
  "Set PROP of NODE's props plist to VALUE, and return VALUE."
  (setf (a2ui-canvas-node-props node)
        (plist-put (a2ui-canvas-node-props node) prop value))
  value)

(defun a2ui-canvas-layout--colour (role)
  "Return the theme colour of ROLE, or ROLE itself when it is a colour.
ROLE is a key of the theme plist, or an ARGB fixnum."
  (if (integerp role)
      role
    (or (plist-get a2ui-canvas-layout--theme role)
        (plist-get a2ui-canvas-layout-default-theme role)
        (and (eq role :table-ink) (a2ui-canvas-layout--colour :foreground)))))

(defun a2ui-canvas-layout--font (&optional variant role weight)
  "Return the font string for Text VARIANT, in the fonts ROLE (default :prose).
WEIGHT, a face weight such as `bold', replaces the font's weight."
  (let* ((fonts a2ui-canvas-layout--fonts)
         (special (pcase variant
                    ("h1" (or (and a2ui-canvas-layout--compact (plist-get fonts :compact-title))
                              (plist-get fonts :title)))
                    ((or "h2" "h3") (plist-get fonts :heading))
                    ("caption" (plist-get fonts :caption))))
         (spec (or special (plist-get fonts (or role :prose))
                   (and (eq role :org) (plist-get fonts :code))
                   (plist-get fonts :prose)
                   (list (if (eq role :code) "Monospace" "Sans") 'normal 'normal 13)))
         (scale (unless special (cdr (assoc variant a2ui-canvas-layout-heading-scales)))))
    (a2ui-canvas-layout-font-string
     (cond (scale (list (nth 0 spec) 'bold (nth 2 spec) (round (* scale (nth 3 spec)))))
           (weight (list (nth 0 spec) weight (nth 2 spec) (nth 3 spec)))
           (t spec)))))

(defun a2ui-canvas-layout--measure (text font &optional width spans)
  "Return the measure of TEXT in FONT wrapped at WIDTH.
A nil WIDTH means no wrapping.  Any other WIDTH is at least 1.
SPANS, the spans of rich text, go to a measurer that takes them."
  (if (and spans a2ui-canvas-layout--rich (> (length spans) 0))
      (funcall a2ui-canvas-layout--measure text font (if width (max 1 width) 0) spans)
    (funcall a2ui-canvas-layout--measure text font (if width (max 1 width) 0))))

(defconst a2ui-canvas-layout-interactive-types
  '("Button" "TextField" "CheckBox" "ChoicePicker" "DateTimeInput" "ModalClose"
    "Chart" "Heatmap" "Diagram")
  "Node types that take focus and clicks as one whole.
Other nodes take them in parts: see `a2ui-canvas-layout-node-interactive'.
A Chart, Heatmap or Diagram that shows a message in its place is a
Text node, so it takes no focus.")

(defconst a2ui-canvas-layout--inline-types
  '("Button" "CheckBox" "Icon" "Link" "Image" "placeholder" "Bar" "Spark")
  "Node types that keep their natural width when given more.")

(defun a2ui-canvas-layout--local (key default)
  "Return the view state at KEY of the current layout, or DEFAULT."
  (if a2ui-canvas-layout--local
      (funcall a2ui-canvas-layout--local key default)
    default))

(defun a2ui-canvas-layout--line-height (font)
  "Return the height of one line of FONT."
  (aref (a2ui-canvas-layout--measure "" font) 1))

(defun a2ui-canvas-layout--field-height (font)
  "Return the height of a one-line field in FONT, padding included."
  (+ (a2ui-canvas-layout--line-height font)
     (* 2 (a2ui-canvas-layout--metric :field-padding-y))))

;;;;; Building the tree

(defun a2ui-canvas-layout--tone-colour (tone)
  "Return the theme role for TONE, a string from an agent, or nil."
  (pcase tone
    ("success" :success) ("warning" :warning) ("error" :error) ("muted" :shadow)))

(defun a2ui-canvas-layout--face-attrs (faces url)
  "Return span attributes for FACES of Markdown text linking to URL."
  (let (attrs)
    (dolist (face faces)
      (pcase face
        ('bold (setq attrs (plist-put attrs :weight 'bold)))
        ('italic (setq attrs (plist-put attrs :slant 'italic)))
        ('a2ui-code
         (setq attrs (plist-put attrs :family
                                (car (or (plist-get a2ui-canvas-layout--fonts :code)
                                         '("Monospace"))))))
        ('a2ui-quote
         (unless (plist-get attrs :colour)
           (setq attrs (plist-put attrs :colour (a2ui-canvas-layout--colour :shadow)))))
        ('a2ui-link
         (setq attrs (plist-put attrs :colour (a2ui-canvas-layout--colour :accent)))
         (setq attrs (plist-put attrs :underline t))
         (when url (setq attrs (plist-put attrs :link url))))
        ((pred symbolp)
         (when (string-match "\\`a2ui-heading-\\([1-5]\\)\\'" (symbol-name face))
           (setq attrs (plist-put attrs :weight 'bold))
           (let ((scale (cdr (assoc (concat "h" (match-string 1 (symbol-name face)))
                                    a2ui-canvas-layout-heading-scales))))
             (unless (= scale 1.0) (setq attrs (plist-put attrs :scale scale))))))))
    attrs))

(defun a2ui-canvas-layout-spans (string)
  "Return the vector of [START END ATTRS] spans of Markdown STRING.
STRING is a result of `a2ui-render-markdown'.  Runs with no style
give no span."
  (let ((pos 0) (len (length string)) spans)
    (while (< pos len)
      (let* ((next (next-property-change pos string len))
             (faces (flatten-tree (get-text-property pos 'face string)))
             (attrs (a2ui-canvas-layout--face-attrs
                     faces (get-text-property pos 'help-echo string))))
        (when attrs (push (vector pos next attrs) spans))
        (setq pos next)))
    (vconcat (nreverse spans))))

;;;;; Faces as span attributes

(defun a2ui-canvas-layout-colour (spec &optional frame)
  "Return colour SPEC as an opaque ARGB fixnum, or nil.
SPEC is a colour name or a colour spec such as \"#rrggbb\".  It is
parsed with `color-values-from-color-spec' first, which needs no
frame, and with `color-values' on FRAME after that."
  (when (and (stringp spec) (not (string-prefix-p "unspecified" spec)))
    (when-let* ((rgb (or (color-values-from-color-spec spec)
                         (ignore-errors (color-values spec frame)))))
      (logior #xFF000000
              (ash (ash (nth 0 rgb) -8) 16)
              (ash (ash (nth 1 rgb) -8) 8)
              (ash (nth 2 rgb) -8)))))

(defun a2ui-canvas-layout--face-value (face attribute)
  "Return ATTRIBUTE of FACE, with inheritance, or `unspecified'.
FACE is a value of the `face' text property: a face name, an
anonymous face plist, a (foreground-color . COLOUR) pair, or a list
of those, where the first face that specifies ATTRIBUTE wins."
  (cond
   ((null face) 'unspecified)
   ((symbolp face)
    (or (and (facep face) (ignore-errors (face-attribute face attribute nil t)))
        'unspecified))
   ((keywordp (car-safe face))
    (if (plist-member face attribute)
        (plist-get face attribute)
      (a2ui-canvas-layout--face-value (plist-get face :inherit) attribute)))
   ((memq (car-safe face) '(foreground-color background-color))
    (if (eq attribute (if (eq (car face) 'foreground-color) :foreground :background))
        (cdr face)
      'unspecified))
   ((proper-list-p face)
    (cl-loop for f in face
             for value = (a2ui-canvas-layout--face-value f attribute)
             unless (eq value 'unspecified) return value
             finally return 'unspecified))
   (t 'unspecified)))

(defun a2ui-canvas-layout--line-attr (value)
  "Return the span value of an :underline or :strike-through VALUE.
It is t, an ARGB colour, or nil when VALUE draws no line."
  (cond ((memq value '(nil unspecified)) nil)
        ((stringp value) (or (a2ui-canvas-layout-colour value) t))
        ((keywordp (car-safe value))
         (or (a2ui-canvas-layout-colour (plist-get value :color)) t))
        (t t)))

(defun a2ui-canvas-layout--rgb (colour)
  "Return the RGB components of ARGB integer COLOUR as fractions."
  (mapcar (lambda (shift) (/ (logand (ash colour shift) 255) 255.0)) '(-16 -8 0)))

(defun a2ui-canvas-layout-face-attrs (face)
  "Return the span attributes of FACE, a value of the `face' property.
The plist has the keys of a rich op's ATTRS: :colour and :background
as ARGB fixnums, :weight and :slant when they are not normal,
:underline and :strike-through, :family, and :scale from a relative
:height.  Attributes FACE leaves unspecified are left out, so the
text keeps the colour and font of its op."
  (let (attrs)
    (cl-flet ((value (attribute) (a2ui-canvas-layout--face-value face attribute)))
      (let ((fg (a2ui-canvas-layout-colour (value :foreground)))
            (bg (a2ui-canvas-layout-colour (value :background))))
        ;; An editor face can have dark ink on a dark canvas, or the reverse.
        (unless (and (or fg bg)
                     (memq (plist-get a2ui-canvas-layout--theme :style)
                           '(relay proof-sheet afterburn))
                     (< (a2ui-chart--contrast
                         (a2ui-canvas-layout--rgb (or fg (a2ui-canvas-layout--colour :foreground)))
                         (a2ui-canvas-layout--rgb (or bg (a2ui-canvas-layout--colour :background))))
                        4.5))
          (when fg (setq attrs (plist-put attrs :colour fg)))
          (when bg (setq attrs (plist-put attrs :background bg)))))
      (let ((weight (value :weight)))
        (unless (memq weight '(nil unspecified normal regular))
          (setq attrs (plist-put attrs :weight weight))))
      (let ((slant (value :slant)))
        (unless (memq slant '(nil unspecified normal))
          (setq attrs (plist-put attrs :slant slant))))
      (when-let* ((line (a2ui-canvas-layout--line-attr (value :underline))))
        (setq attrs (plist-put attrs :underline line)))
      (when-let* ((line (a2ui-canvas-layout--line-attr (value :strike-through))))
        (setq attrs (plist-put attrs :strike-through line)))
      (let ((family (value :family)))
        (when (and (stringp family) (not (string-empty-p family)))
          (setq attrs (plist-put attrs :family family))))
      (let ((height (value :height)))
        (when (and (floatp height) (> height 0) (/= height 1.0))
          (setq attrs (plist-put attrs :scale height)))))
    attrs))

(defun a2ui-canvas-layout-face-colour (face)
  "Return FACE's foreground as an ARGB fixnum, or nil when it has none."
  (plist-get (a2ui-canvas-layout-face-attrs face) :colour))

(defun a2ui-canvas-layout--link-at (pos string)
  "Return the link target of STRING at POS, or nil.
Org's fontification puts it in the `htmlize-link' property."
  (plist-get (get-text-property pos 'htmlize-link string) :uri))

(defun a2ui-canvas-layout-font-lock-spans (string)
  "Return the spans of STRING's `face' properties, a vector.
STRING is text a major mode fontified, as `a2ui-emacs-fontify'
returns it.  Each run of one face becomes [START END ATTRS], with
ATTRS from `a2ui-canvas-layout-face-attrs'; runs with no attributes
give no span, and neighbouring runs with the same attributes give
one.  A run that links somewhere, as an Org link does, gets the
target as its :link."
  (let ((pos 0) (len (length string)) spans)
    (while (< pos len)
      (let* ((next (min (next-single-property-change pos 'face string len)
                        (next-single-property-change pos 'htmlize-link string len)))
             (attrs (a2ui-canvas-layout-face-attrs (get-text-property pos 'face string)))
             (link (a2ui-canvas-layout--link-at pos string)))
        (when link (setq attrs (plist-put attrs :link link)))
        (when attrs
          (if (and spans (= (aref (car spans) 1) pos) (equal (aref (car spans) 2) attrs))
              (aset (car spans) 1 next)
            (push (vector pos next attrs) spans)))
        (setq pos next)))
    (vconcat (nreverse spans))))

(defun a2ui-canvas-layout-rich-text (string &optional role colour)
  "Return the props of a Text node showing fontified STRING.
The props are :string, :font in the fonts ROLE (default :code),
:colour, COLOUR, a theme role or ARGB colour (default :foreground),
and :spans from STRING's faces when it has any.  Pass them to
`a2ui-canvas-layout-node' or `a2ui-canvas-layout-part'."
  (let ((spans (a2ui-canvas-layout-font-lock-spans string)))
    (append (list :string (substring-no-properties string)
                  :font (a2ui-canvas-layout--font nil (or role :code))
                  :colour (or colour :foreground))
            (and (> (length spans) 0) (list :spans spans)))))

;;;;; Nodes of other catalogs

(defvar a2ui-canvas-layout-builders nil
  "Builders of the nodes of component types of other catalogs.
An alist of (TYPE . FUNCTION).  FUNCTION is called as (FUNCTION C
SURFACE SCOPE ANCESTORS) for component C of TYPE, and returns its
node, or nil to show nothing.  ANCESTORS are the (ID . SCOPE) pairs
of C and the components above it: pass them to
`a2ui-canvas-layout-build' for C's children.  A type with no builder
shows as a placeholder.")

(defun a2ui-canvas-layout-node (type c scope &rest props)
  "Return a node of TYPE for component C in SCOPE, with PROPS.
Its key is C's key.  See `a2ui-canvas-layout-builders'."
  (apply #'a2ui-canvas-layout--node type c scope props))

(defun a2ui-canvas-layout-part (type key &rest props)
  "Return a node of TYPE for a part of a component, with PROPS.
A part has KEY, the key of its component or of its own control,
and no component, so it has no weight in a Row.  Give it a :focus
type and an :activate function to make it a control."
  (a2ui-canvas-node--make :type type :key key :props props))

(defun a2ui-canvas-layout-text (key string &optional colour font)
  "Return a Text part with KEY showing STRING.
COLOUR is a theme role or an ARGB colour (default :foreground), and
FONT a font string (default the prose font)."
  (a2ui-canvas-layout-part "Text" key :string string
                           :font (or font (a2ui-canvas-layout--font))
                           :colour (or colour :foreground)))

(defun a2ui-canvas-layout-font (&optional variant role weight)
  "Return the font string of the current layout for Text VARIANT.
ROLE defaults to :prose.  Styles can also supply :code and :body.
WEIGHT replaces the font's weight.  Call this from a builder."
  (a2ui-canvas-layout--font variant role weight))

(defun a2ui-canvas-layout-table-font (role)
  "Return the font for table ROLE, one of header, numeric or text."
  (let* ((style (plist-get a2ui-canvas-layout--theme :style))
         (numeric (and style (eq role 'numeric)))
         (header (eq role 'header))
         (key (if numeric :code :prose))
         (spec (plist-get a2ui-canvas-layout--fonts key)))
    (if (and style spec)
        (let* ((size (nth 3 spec))
               (compact a2ui-canvas-layout--compact)
               (ratio (cond (numeric (if compact (/ 12.0 14) (/ 13.0 14)))
                            ((memq style '(relay afterburn)) (if (or compact header) (/ 12.0 13) 1))
                            (header (if compact 0.8 (/ 13.0 15)))
                            (compact (/ 13.0 15))
                            (t 1))))
          (a2ui-canvas-layout-font-string
           (list (car spec) (if header 'bold (nth 1 spec)) (nth 2 spec)
                 (min size (max 12 (round (* size ratio)))))))
      (a2ui-canvas-layout--font nil :prose (and header 'bold)))))

(defun a2ui-canvas-layout-tone-colour (tone)
  "Return the theme role of TONE, a tone string from an agent, or nil."
  (a2ui-canvas-layout--tone-colour tone))

(defun a2ui-canvas-layout-metric (name)
  "Return the spacing NAME of `a2ui-canvas-layout-metrics'."
  (a2ui-canvas-layout--metric name))

(defun a2ui-canvas-layout-build (surface id scope ancestors)
  "Return the node tree of component ID on SURFACE in SCOPE, or nil.
ANCESTORS are as a builder gets them."
  (a2ui-canvas-layout--build surface id scope ancestors))

(defun a2ui-canvas-layout--node (type c scope &rest props)
  "Return a node of TYPE for component C in SCOPE, with PROPS."
  (a2ui-canvas-node--make :type type :id (and c (gethash "id" c))
                          :key (and c (a2ui-render-key c scope))
                          :component c :scope scope :props props))

(defun a2ui-canvas-layout--text-node (type c scope string font colour)
  "Return a text-like node of TYPE for C in SCOPE showing STRING."
  (a2ui-canvas-layout--node type c scope :string string :font font :colour colour))

(defun a2ui-canvas-layout--children (c surface scope ancestors)
  "Return the nodes of C's children on SURFACE in SCOPE.
ANCESTORS are the (ID . SCOPE) pairs above C."
  (delq nil (mapcar (pcase-lambda (`(,id . ,cscope))
                      (a2ui-canvas-layout--build surface id cscope ancestors))
                    (a2ui-render-child-ids c surface scope))))

(defun a2ui-canvas-layout--build (surface id scope &optional ancestors)
  "Return the node tree of component ID on SURFACE in SCOPE, or nil.
A missing or hidden component gives nil, and so does one that is its
own ancestor in ANCESTORS, the (ID . SCOPE) pairs above it."
  (let ((c (and (stringp id) (a2ui-surface-component surface id)))
        (here (cons id scope)))
    (when (and c (not (member here ancestors))
               (a2ui-render-visible-p c surface scope))
      (let ((ancestors (cons here ancestors))
            (type (gethash "component" c)))
        (pcase type
          ((or "Column" "Row" "List")
           (let ((node (a2ui-canvas-layout--node
                        (if (or (equal type "Row")
                                (and (equal type "List")
                                     (equal (gethash "direction" c) "horizontal")))
                            "Row"
                          "Column")
                        c scope
                        :justify (gethash "justify" c) :align (gethash "align" c))))
             (setf (a2ui-canvas-node-children node)
                   (a2ui-canvas-layout--children c surface scope ancestors))
             node))
          ("Card"
           (let ((node (a2ui-canvas-layout--node "Card" c scope))
                 (child (a2ui-canvas-layout--build surface (gethash "child" c) scope ancestors)))
             (setf (a2ui-canvas-node-children node) (and child (list child)))
             node))
          ("Divider"
           (a2ui-canvas-layout--node "Divider" c scope
                                     :vertical (equal (gethash "axis" c) "vertical")))
          ("Text"
           (let* ((variant (gethash "variant" c))
                  (md (a2ui-render-markdown (a2ui-render-string c "text" surface scope)))
                  (spans (a2ui-canvas-layout-spans md))
                  (node (a2ui-canvas-layout--text-node
                         "Text" c scope (substring-no-properties md)
                         (a2ui-canvas-layout--font
                          variant (when (or (null variant) (equal variant "body")) :body))
                         (or (a2ui-canvas-layout--tone-colour
                              (a2ui-resolve-prop c "tone" surface scope))
                             (cond ((equal variant "caption") :shadow)
                                   ((assoc variant a2ui-canvas-layout-heading-scales)
                                    (or (a2ui-canvas-layout--colour :heading) :foreground))
                                   (t :foreground))))))
             (when (> (length spans) 0) (a2ui-canvas-layout--set node :spans spans))
             node))
          ("Icon"
           (let* ((name (a2ui-resolve-prop c "name" surface scope))
                  (svg (and (hash-table-p name) (gethash "svgPath" name)))
                  (commands (and (stringp svg) (a2ui-canvas-layout-svg-path svg))))
             (if commands
                 (a2ui-canvas-layout--node "Icon" c scope :commands commands
                                           :font (a2ui-canvas-layout--font))
               (a2ui-canvas-layout--text-node "Icon" c scope (a2ui-render-icon c surface scope)
                                              (a2ui-canvas-layout--font) :foreground))))
          ("ChoicePicker" (a2ui-canvas-layout--choice-picker c surface scope))
          ("Slider" (a2ui-canvas-layout--slider c surface scope))
          ("DateTimeInput" (a2ui-canvas-layout--date-time c surface scope))
          ("Tabs" (a2ui-canvas-layout--tabs c surface scope ancestors))
          ("Image" (a2ui-canvas-layout--image c surface scope))
          ("Video" (a2ui-canvas-layout--media c surface scope "▶" "Video"))
          ("AudioPlayer" (a2ui-canvas-layout--media c surface scope "♪" "Audio"))
          ("Button"
           (let ((failures (a2ui-check-failures c surface scope))
                 (variant (gethash "variant" c)))
             (a2ui-canvas-layout--node
              "Button" c scope
              :label (a2ui-render-label surface (gethash "child" c) scope)
              :font (a2ui-canvas-layout--font)
              :variant (if (member variant '("primary" "borderless")) (intern variant) 'default)
              :inactive (and failures (not (a2ui-render-modal-of surface id)) t))))
          ("CheckBox"
           (a2ui-canvas-layout--node
            "CheckBox" c scope
            :label (a2ui-render-string c "label" surface scope)
            :font (a2ui-canvas-layout--font)
            :checked (a2ui-true-p (a2ui-resolve-prop c "value" surface scope))))
          ("TextField"
           (let* ((variant (gethash "variant" c))
                  (value (a2ui-render-string c "value" surface scope)))
             (a2ui-canvas-layout--node
              "TextField" c scope
              :label (or (a2ui-render-label-text c surface scope) "")
              :value (if (equal variant "obscured") (make-string (length value) ?•) value)
              :long (equal variant "longText")
              :failures (a2ui-render-text-field-failures c surface scope)
              :font (a2ui-canvas-layout--font))))
          ("Modal"
           (pcase (a2ui-render-modal-placement c surface)
             ('elsewhere nil)
             ('button (a2ui-canvas-layout--build surface (gethash "trigger" c) scope ancestors))
             (_
              ;; The trigger is no Button, so an Open button beside
              ;; it opens the Modal, as in vui.
              (let ((row (a2ui-canvas-layout--node "Row" c scope))
                    (trigger (a2ui-canvas-layout--build surface (gethash "trigger" c)
                                                        scope ancestors)))
                (setf (a2ui-canvas-node-children row)
                      (delq nil (list trigger
                                      (a2ui-canvas-layout--button
                                       c scope "/open" "Open" (list 'modal c)))))
                row))))
          ("Chart" (a2ui-canvas-layout--build-chart c surface scope))
          ("Heatmap" (a2ui-canvas-layout--build-heatmap c surface scope))
          ("Diagram" (a2ui-canvas-layout--build-diagram c surface scope))
          (_
           (if-let* ((builder (cdr (assoc type a2ui-canvas-layout-builders))))
               (funcall builder c surface scope ancestors)
             (a2ui-canvas-layout--text-node "placeholder" c scope (format "[%s]" type)
                                            (a2ui-canvas-layout--font) :shadow))))))))

(defun a2ui-canvas-layout--button (c scope suffix label command)
  "Return a Button node for C in SCOPE that runs COMMAND, not C's action.
Its key is C's key followed by SUFFIX, and it shows LABEL.  COMMAND
is a list that the view runs when the Button is pressed: (modal
MODAL) opens Modal component MODAL in SCOPE, (url URL) opens URL,
\(show-image URL) fetches the image at URL, and (close) closes the
open Modal."
  (a2ui-canvas-node--make :type "Button" :id (gethash "id" c)
                          :key (concat (a2ui-render-key c scope) suffix)
                          :component c :scope scope
                          :props (list :label label :font (a2ui-canvas-layout--font)
                                       :variant 'default :command command)))

(defun a2ui-canvas-layout--link (c scope label url)
  "Return a Link node for C in SCOPE that shows LABEL and opens URL."
  (a2ui-canvas-layout--node "Link" c scope :label label :string label
                            :font (a2ui-canvas-layout--font) :colour :accent :underline t
                            :focus "Link" :command (list 'url url)))

(defun a2ui-canvas-layout--media (c surface scope glyph kind)
  "Return the node of media component C on SURFACE in SCOPE, a link.
GLYPH marks the link, labelled KIND when C has no description.
Without a URL it is a line of text."
  (let ((url (a2ui-render-string c "url" surface scope))
        (description (a2ui-render-string c "description" surface scope)))
    (if (string-empty-p url)
        (a2ui-canvas-layout--text-node (gethash "component" c) c scope
                                       (format "%s %s (no address)" glyph kind)
                                       (a2ui-canvas-layout--font) :shadow)
      (a2ui-canvas-layout--link c scope
                                (format "%s %s" glyph (if (string-empty-p description)
                                                          kind
                                                        description))
                                url))))

(defun a2ui-canvas-layout--image (c surface scope)
  "Return the node of Image C on SURFACE in SCOPE.
The image function of the layout says what to show: the picture, a
line that says it is loading, a link with a button that fetches it,
or only a link, as in vui."
  (let* ((url (a2ui-render-string c "url" surface scope))
         (description (a2ui-render-string c "description" surface scope))
         (label (if (string-empty-p description) "Image" description))
         (variant (gethash "variant" c))
         (found (and (not (string-empty-p url)) a2ui-canvas-layout--images
                     (funcall a2ui-canvas-layout--images url)))
         (font (a2ui-canvas-layout--font)))
    (pcase found
      (`(image ,handle ,w ,h)
       (a2ui-canvas-layout--node
        "Image" c scope :handle handle :image-width w :image-height h :label label
        :max-height (or (cdr (assoc variant a2ui-canvas-layout-image-heights)) 240)
        :radius (pcase variant
                  ("avatar" 'round) ("icon" 0) (_ (a2ui-canvas-layout--metric :image-radius)))))
      ('loading
       (a2ui-canvas-layout--text-node "Image" c scope (format "▣ %s (loading…)" label) font :shadow))
      (_
       (cond
        ((string-empty-p url)
         (a2ui-canvas-layout--text-node "Image" c scope (format "▣ %s (no address)" label)
                                        font :shadow))
        ((eq found 'ask)
         (let ((row (a2ui-canvas-node--make :type "Row" :id (gethash "id" c)
                                            :key (concat (a2ui-render-key c scope) "/row")
                                            :component c :scope scope)))
           (setf (a2ui-canvas-node-children row)
                 (list (a2ui-canvas-layout--link c scope (format "▣ %s" label) url)
                       (a2ui-canvas-layout--button c scope "/show" "show"
                                                   (list 'show-image url))))
           row))
        (t (a2ui-canvas-layout--link c scope (format "▣ %s" label) url)))))))

(defun a2ui-canvas-layout--choice-picker (c surface scope)
  "Return the node of ChoicePicker C on SURFACE in SCOPE.
A single choice in the checkbox style is a menu field.  Several
choices are check boxes, and the chips style shows chips.  A
filterable picker with check boxes or chips has a filter field
first, and shows only the options whose label holds its text."
  (let* ((key (a2ui-render-key c scope))
         (selected (a2ui-render-selection (a2ui-resolve-prop c "value" surface scope)))
         (options (cl-loop for o across (let ((os (gethash "options" c))) (if (vectorp os) os []))
                           when (hash-table-p o)
                           collect (cons (a2ui-stringify (gethash "value" o))
                                         (a2ui-render-string o "label" surface scope))))
         (multi (equal (gethash "variant" c) "multipleSelection"))
         (style (cond ((equal (gethash "displayStyle" c) "chips") 'chips)
                      (multi 'checks)
                      (t 'menu)))
         (filterable (and (not (eq style 'menu)) (a2ui-true-p (gethash "filterable" c))))
         (filter (if filterable (a2ui-canvas-layout--local (concat key "/filter") "") "")))
    (a2ui-canvas-layout--node
     "ChoicePicker" c scope
     :label (or (a2ui-render-label-text c surface scope) "")
     :style style :multi multi :options options :selected selected
     :shown (if (string-empty-p filter)
                options
              (cl-remove-if-not (lambda (o) (string-search (downcase filter) (downcase (cdr o))))
                                options))
     :filterable filterable :filter filter
     :failures (a2ui-render-shown-failures c surface scope)
     :font (a2ui-canvas-layout--font))))

(defun a2ui-canvas-layout--slider (c surface scope)
  "Return the node of Slider C on SURFACE in SCOPE."
  (let* ((lo (or (a2ui-number (gethash "min" c)) 0))
         (hi (or (a2ui-number (gethash "max" c)) 100))
         (value (or (a2ui-number (a2ui-resolve-prop c "value" surface scope)) lo)))
    (a2ui-canvas-layout--node
     "Slider" c scope
     :label (or (a2ui-render-label-text c surface scope) "")
     :lo lo :hi hi :value value :step (a2ui-render-slider-step lo hi value)
     :failures (a2ui-render-shown-failures c surface scope)
     :font (a2ui-canvas-layout--font))))

(defun a2ui-canvas-layout--date-time (c surface scope)
  "Return the node of DateTimeInput C on SURFACE in SCOPE."
  (let* ((kind (a2ui-render-datetime-kind c))
         (value (a2ui-render-string c "value" surface scope))
         (time (and (not (string-empty-p value)) (a2ui-render-parse-datetime value))))
    (a2ui-canvas-layout--node
     "DateTimeInput" c scope
     :label (or (a2ui-render-label-text c surface scope) "")
     :value (cond (time (format-time-string (nth 2 (assq kind a2ui-render-datetime-formats)) time))
                  ((string-empty-p value) "Pick…")
                  (t value))
     :empty (string-empty-p value)
     :glyph (if (eq kind 'time) "◷" "▦")
     :failures (a2ui-render-shown-failures c surface scope)
     :font (a2ui-canvas-layout--font))))

(defun a2ui-canvas-layout--tabs (c surface scope ancestors)
  "Return the node of Tabs C on SURFACE in SCOPE, below ANCESTORS.
Its only child is the selected tab's, which is view state."
  (let* ((tabs (cl-remove-if-not #'hash-table-p
                                 (let ((ts (gethash "tabs" c))) (and (vectorp ts) (append ts nil)))))
         (key (a2ui-render-key c scope))
         (selected (let ((n (a2ui-canvas-layout--local key 0)))
                     (min (if (natnump n) n 0) (max 0 (1- (length tabs)))))))
    (if (null tabs)
        (a2ui-canvas-layout--text-node "Tabs" c scope "No tabs" (a2ui-canvas-layout--font) :shadow)
      (let ((node (a2ui-canvas-layout--node
                   "Tabs" c scope
                   :titles (mapcar (lambda (tab) (a2ui-render-string tab "title" surface scope)) tabs)
                   :selected selected :font (a2ui-canvas-layout--font)))
            (child (a2ui-canvas-layout--build surface (gethash "child" (nth selected tabs))
                                              scope ancestors)))
        (setf (a2ui-canvas-node-children node) (and child (list child)))
        node))))

;;;;; Layout

(defun a2ui-canvas-layout-node-part (node key)
  "Return the part of NODE whose key is KEY, or nil.
A part is (KEY ROLE BOX PLIST): one interactive piece of a node, such
as an option of a ChoicePicker or the + button of a Slider."
  (assoc key (a2ui-canvas-layout--prop node :parts)))

(defun a2ui-canvas-layout-node-interactive (node)
  "Return the (KEY TYPE BOX) entries of NODE itself, not of its children.
A node with parts gives one entry per part, with NODE's type.  Any
other node that takes focus (see `a2ui-canvas-layout-focus-type')
gives one entry, for its :hit box when it has one and its box
otherwise."
  (if (plist-member (a2ui-canvas-node-props node) :parts)
      (let ((type (a2ui-canvas-node-type node)))
        (mapcar (lambda (part) (list (nth 0 part) type (nth 2 part)))
                (a2ui-canvas-layout--prop node :parts)))
    (when-let* ((type (a2ui-canvas-layout-focus-type node)))
      (list (list (a2ui-canvas-node-key node) type
                  (or (a2ui-canvas-layout--prop node :hit) (a2ui-canvas-node-box node)))))))

(defun a2ui-canvas-layout--image-size (node w)
  "Return (W . H), the size the picture of Image NODE takes in width W.
The picture keeps its aspect ratio, is never made larger, and is at
most its variant's height."
  (let* ((iw (max 1 (a2ui-canvas-layout--prop node :image-width)))
         (ih (max 1 (a2ui-canvas-layout--prop node :image-height)))
         (scale (min 1.0 (/ (float (max 1 w)) iw)
                     (/ (float (a2ui-canvas-layout--prop node :max-height)) ih))))
    (cons (max 1 (round (* iw scale))) (max 1 (round (* ih scale))))))

(defun a2ui-canvas-layout--choice-natural (node font)
  "Return the natural width of ChoicePicker NODE in FONT."
  (let ((label (a2ui-canvas-layout--text-width (a2ui-canvas-layout--prop node :label) font))
        (shown (a2ui-canvas-layout--prop node :shown))
        (field (a2ui-canvas-layout--metric :field-width)))
    (max label
         (if (a2ui-canvas-layout--prop node :filterable) field 0)
         (pcase (a2ui-canvas-layout--prop node :style)
           ('menu field)
           ('checks (apply #'max 0 (mapcar (lambda (o)
                                             (+ (a2ui-canvas-layout--metric :check-size)
                                                (a2ui-canvas-layout--metric :check-gap)
                                                (a2ui-canvas-layout--text-width (cdr o) font)))
                                           shown)))
           ('chips (+ (cl-loop for o in shown
                               sum (+ (a2ui-canvas-layout--text-width (cdr o) font)
                                      (* 2 (a2ui-canvas-layout--metric :chip-padding-x))))
                      (* (a2ui-canvas-layout--metric :chip-gap) (max 0 (1- (length shown))))))))))

(defun a2ui-canvas-layout--text-width (string font)
  "Return the unwrapped width of STRING in FONT."
  (aref (a2ui-canvas-layout--measure string font) 0))

(defun a2ui-canvas-layout--natural (node)
  "Return the width NODE takes when nothing limits it."
  (or (a2ui-canvas-layout--prop node :natural)
      (let ((kids (a2ui-canvas-node-children node))
            (font (a2ui-canvas-layout--prop node :font)))
        (a2ui-canvas-layout--set
         node :natural
         (pcase (a2ui-canvas-node-type node)
           ("Column" (apply #'max 0 (mapcar #'a2ui-canvas-layout--natural kids)))
           ("Row" (+ (apply #'+ (mapcar #'a2ui-canvas-layout--natural kids))
                     (* (or (a2ui-canvas-layout--prop node :gap) (a2ui-canvas-layout--metric :row-gap))
                        (max 0 (1- (length kids))))))
           ("Card" (+ (* 2 (+ (a2ui-canvas-layout--metric :card-padding)
                              (a2ui-canvas-layout--metric :border)))
                      (apply #'max 0 (mapcar #'a2ui-canvas-layout--natural kids))))
           ("Divider" (if (a2ui-canvas-layout--prop node :vertical)
                          (1+ (* 2 (a2ui-canvas-layout--metric :divider-margin)))
                        0))
           ("Button" (+ (* 2 (a2ui-canvas-layout--metric :button-padding-x))
                        (a2ui-canvas-layout--text-width (a2ui-canvas-layout--prop node :label) font)))
           ("CheckBox" (+ (a2ui-canvas-layout--metric :check-size)
                          (a2ui-canvas-layout--metric :check-gap)
                          (a2ui-canvas-layout--text-width (a2ui-canvas-layout--prop node :label) font)))
           ((or "TextField" "DateTimeInput")
            (max (a2ui-canvas-layout--metric :field-width)
                 (a2ui-canvas-layout--text-width (a2ui-canvas-layout--prop node :label) font)))
           ("ChoicePicker" (a2ui-canvas-layout--choice-natural node font))
           ("Slider" (max (a2ui-canvas-layout--metric :slider-width)
                          (a2ui-canvas-layout--text-width (a2ui-canvas-layout--prop node :label) font)))
           ((and "Tabs" (guard (a2ui-canvas-layout--prop node :titles)))
            (max (cl-loop for title in (a2ui-canvas-layout--prop node :titles)
                          sum (+ (a2ui-canvas-layout--text-width title font)
                                 (* 2 (a2ui-canvas-layout--metric :tab-padding-x))))
                 (apply #'max 0 (mapcar #'a2ui-canvas-layout--natural kids))))
           ((and "Image" (guard (a2ui-canvas-layout--prop node :handle)))
            (car (a2ui-canvas-layout--image-size node a2ui-canvas-max-width)))
           ((and "Icon" (guard (a2ui-canvas-layout--prop node :commands)))
            (a2ui-canvas-layout--line-height font))
           ((or "Chart" "Heatmap") (or (a2ui-canvas-layout--prop node :width) 400))
           ("Diagram" (or (a2ui-canvas-layout--prop node :width)
                          (round (* (plist-get (a2ui-canvas-layout--prop node :entry) :width)
                                    (/ 4.0 3)))))
           ("Indent" (+ (a2ui-canvas-layout--prop node :indent)
                        (apply #'max 0 (mapcar #'a2ui-canvas-layout--natural kids))))
           ((or "Bar" "Spark") (a2ui-canvas-layout--prop node :width))
           ("Table" (a2ui-canvas-layout--table-natural node))
           (_ (aref (a2ui-canvas-layout--measure (a2ui-canvas-layout--prop node :string) font nil
                                                 (a2ui-canvas-layout--prop node :spans))
                    0)))))))

(defun a2ui-canvas-layout--shift (node dx dy)
  "Move NODE and everything under it by DX and DY."
  (let ((box (a2ui-canvas-node-box node)))
    (setf (a2ui-canvas-node-box node)
          (vector (+ (aref box 0) dx) (+ (aref box 1) dy) (aref box 2) (aref box 3))))
  (let ((move (lambda (b) (vector (+ (aref b 0) dx) (+ (aref b 1) dy) (aref b 2) (aref b 3)))))
    (dolist (prop '(:hit :track))
      (when-let* ((b (a2ui-canvas-layout--prop node prop)))
        (a2ui-canvas-layout--set node prop (funcall move b))))
    (when-let* ((boxes (a2ui-canvas-layout--prop node :failure-boxes)))
      (a2ui-canvas-layout--set node :failure-boxes (mapcar move boxes)))
    (when-let* ((parts (a2ui-canvas-layout--prop node :parts)))
      (a2ui-canvas-layout--set node :parts
                               (mapcar (pcase-lambda (`(,key ,role ,box . ,rest))
                                         `(,key ,role ,(funcall move box) . ,rest))
                                       parts)))
    (when-let* ((rule (a2ui-canvas-layout--prop node :rule-y)))
      (a2ui-canvas-layout--set node :rule-y (+ rule dy))))
  (dolist (kid (a2ui-canvas-node-children node))
    (a2ui-canvas-layout--shift kid dx dy)))

(defun a2ui-canvas-layout--set-height (node h)
  "Make NODE's box H high."
  (aset (a2ui-canvas-node-box node) 3 h))

(defun a2ui-canvas-layout--inline-p (node)
  "Return non-nil when NODE keeps its natural width."
  (member (a2ui-canvas-node-type node) a2ui-canvas-layout--inline-types))

(defun a2ui-canvas-layout--stack (kids x y w align &optional gap)
  "Place KIDS one under another from X Y in width W; return the height.
ALIGN is the Column's `align': start, center and end keep each child
at its natural width; stretch, the default, gives every child but
inline ones the whole width.  GAP is the space between children,
by default the metric :gap."
  (let ((gap (or gap (a2ui-canvas-layout--metric :gap))) (top y))
    (dolist (kid kids)
      (let* ((own (or (member align '("start" "center" "end"))
                      (a2ui-canvas-layout--inline-p kid)))
             (kw (if own (min w (a2ui-canvas-layout--natural kid)) w))
             (dx (pcase align ("center" (/ (- w kw) 2)) ("end" (- w kw)) (_ 0))))
        (setq y (+ y (a2ui-canvas-layout--place kid (+ x dx) y kw) gap))))
    (if kids (- y top gap) 0)))

(defun a2ui-canvas-layout--weight (node)
  "Return NODE's component weight, or nil when it has none."
  (let ((weight (and (a2ui-canvas-node-component node)
                     (gethash "weight" (a2ui-canvas-node-component node)))))
    (and (numberp weight) (> weight 0) weight)))

(defun a2ui-canvas-layout--row (node x y w)
  "Place Row NODE's children at X Y in width W; return the height.
Children sit on one line, by weight or at their natural width.  When
their natural widths do not fit, they stack as in a Column."
  (let* ((kids (a2ui-canvas-node-children node))
         (n (length kids))
         (gap (or (a2ui-canvas-layout--prop node :gap) (a2ui-canvas-layout--metric :row-gap)))
         (naturals (mapcar #'a2ui-canvas-layout--natural kids))
         (total (+ (apply #'+ naturals) (* gap (max 0 (1- n))))))
    (cond
     ((null kids) 0)
     ((> total w)
      (a2ui-canvas-layout--set node :wrapped t)
      (a2ui-canvas-layout--stack kids x y w nil))
     (t
      (let* ((weights (mapcar #'a2ui-canvas-layout--weight kids))
             (wsum (apply #'+ (delq nil (copy-sequence weights))))
             (fixed (cl-loop for nat in naturals for wt in weights unless wt sum nat))
             (spare (- w fixed (* gap (1- n))))
             (widths (if (> wsum 0)
                         (cl-loop for nat in naturals for wt in weights
                                  collect (if wt (floor (* spare wt) wsum) nat))
                       naturals))
             (leftover (if (> wsum 0) 0 (- w total)))
             (justify (a2ui-canvas-layout--prop node :justify))
             (start (pcase justify
                      ("center" (/ leftover 2)) ("end" leftover)
                      ("spaceAround" (/ leftover (* 2 n)))
                      ("spaceEvenly" (/ leftover (1+ n)))
                      (_ 0)))
             (step (+ gap (pcase justify
                            ("spaceBetween" (if (> n 1) (/ leftover (1- n)) 0))
                            ("spaceAround" (/ leftover n))
                            ("spaceEvenly" (/ leftover (1+ n)))
                            (_ 0))))
             (cx (+ x start))
             (height 0))
        (cl-loop for kid in kids for kw in widths
                 do (setq height (max height (a2ui-canvas-layout--place kid cx y kw)))
                 (setq cx (+ cx kw step)))
        (let ((align (a2ui-canvas-layout--prop node :align)))
          (dolist (kid kids)
            (let ((kh (aref (a2ui-canvas-node-box kid) 3)))
              (pcase align
                ("center" (a2ui-canvas-layout--shift kid 0 (/ (- height kh) 2)))
                ("end" (a2ui-canvas-layout--shift kid 0 (- height kh)))
                ("start" nil)
                (_ (a2ui-canvas-layout--set-height kid height))))))
        height)))))

(defun a2ui-canvas-layout--place (node x y w)
  "Give NODE and its children boxes from X Y in width W; return its height."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (kids (a2ui-canvas-node-children node))
         (h
          (pcase (a2ui-canvas-node-type node)
            ("Column" (a2ui-canvas-layout--stack kids x y w (a2ui-canvas-layout--prop node :align)
                                                 (a2ui-canvas-layout--prop node :gap)))
            ("Row" (a2ui-canvas-layout--row node x y w))
            ("Card"
             (let ((inset (+ (a2ui-canvas-layout--metric :card-padding)
                             (a2ui-canvas-layout--metric :border))))
               (+ (* 2 inset)
                  (if kids (a2ui-canvas-layout--place (car kids) (+ x inset) (+ y inset)
                                                      (- w (* 2 inset)))
                    0))))
            ("Divider"
             (if (a2ui-canvas-layout--prop node :vertical)
                 (aref (a2ui-canvas-layout--measure "" (a2ui-canvas-layout--font)) 1)
               (1+ (* 2 (a2ui-canvas-layout--metric :divider-margin)))))
            ("Button"
             (let* ((px (a2ui-canvas-layout--metric :button-padding-x))
                    (m (a2ui-canvas-layout--measure (a2ui-canvas-layout--prop node :label)
                                                    font (- w (* 2 px)))))
               (a2ui-canvas-layout--set node :lines (aref m 3))
               (+ (aref m 1) (* 2 (a2ui-canvas-layout--metric :button-padding-y)))))
            ("CheckBox"
             (let ((m (a2ui-canvas-layout--measure
                       (a2ui-canvas-layout--prop node :label) font
                       (- w (a2ui-canvas-layout--metric :check-size)
                          (a2ui-canvas-layout--metric :check-gap)))))
               (a2ui-canvas-layout--set node :label-height (aref m 1))
               (max (a2ui-canvas-layout--metric :check-size) (aref m 1))))
            ("TextField" (a2ui-canvas-layout--text-field node x y w))
            ("ChoicePicker" (a2ui-canvas-layout--place-choice node x y w))
            ("Slider" (a2ui-canvas-layout--place-slider node x y w))
            ("DateTimeInput" (a2ui-canvas-layout--place-date node x y w))
            ((and "Tabs" (guard (a2ui-canvas-layout--prop node :titles)))
             (a2ui-canvas-layout--place-tabs node x y w))
            ((and "Image" (guard (a2ui-canvas-layout--prop node :handle)))
             (let ((size (a2ui-canvas-layout--image-size node w)))
               (setq w (car size))
               (cdr size)))
            ((and "Icon" (guard (a2ui-canvas-layout--prop node :commands)))
             (setq w (min w (a2ui-canvas-layout--line-height font)))
             w)
            ("Chart" (a2ui-canvas-layout--place-chart node x y w))
            ("Heatmap" (a2ui-canvas-layout--place-heatmap node x y w))
            ("Diagram" (a2ui-canvas-layout--place-diagram node w))
            ("Indent"
             (let ((indent (min (a2ui-canvas-layout--prop node :indent) (max 0 (1- w)))))
               (if kids (a2ui-canvas-layout--place (car kids) (+ x indent) y (- w indent)) 0)))
            ((or "Bar" "Spark") (aref (a2ui-canvas-layout--measure "" font) 1))
            ("Table" (a2ui-canvas-layout--table node x y w))
            (_
             (let ((m (a2ui-canvas-layout--measure (a2ui-canvas-layout--prop node :string) font w
                                                   (a2ui-canvas-layout--prop node :spans))))
               (a2ui-canvas-layout--set node :lines (aref m 3))
               (a2ui-canvas-layout--set node :baseline (aref m 2))
               (aref m 1))))))
    (setf (a2ui-canvas-node-box node)
          (vector x y (or (a2ui-canvas-layout--prop node :box-width) w) h))
    h))

(defun a2ui-canvas-layout--text-field (node x y w)
  "Lay out TextField NODE at X Y in width W; return its height.
The label is above the field, and the failures under it.  The
field's own box is NODE's :hit."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (px (a2ui-canvas-layout--metric :field-padding-x))
         (py (a2ui-canvas-layout--metric :field-padding-y))
         (gap (a2ui-canvas-layout--metric :field-gap))
         (label (a2ui-canvas-layout--prop node :label))
         (label-h (if (string-empty-p label) 0
                    (+ gap (aref (a2ui-canvas-layout--measure label font w) 1))))
         (line-h (aref (a2ui-canvas-layout--measure "" font) 1))
         (value (a2ui-canvas-layout--measure (a2ui-canvas-layout--prop node :value)
                                             font (- w (* 2 px))))
         (inner (if (a2ui-canvas-layout--prop node :long)
                    (max (aref value 1) (* line-h (a2ui-canvas-layout--metric :long-text-lines)))
                  line-h))
         (field-h (+ inner (* 2 py)))
         (fy (+ y label-h))
         (cy (+ fy field-h)))
    (a2ui-canvas-layout--set node :label-height (max 0 (- label-h gap)))
    (a2ui-canvas-layout--set node :hit (vector x fy w field-h))
    (a2ui-canvas-layout--set
     node :failure-boxes
     (mapcar (lambda (failure)
               (let ((fh (aref (a2ui-canvas-layout--measure failure font w) 1)))
                 (prog1 (vector x (+ cy gap) w fh)
                   (setq cy (+ cy gap fh)))))
             (a2ui-canvas-layout--prop node :failures)))
    (- cy y)))

(defun a2ui-canvas-layout--label-above (node w)
  "Lay out the :label of NODE above it in width W.
Set NODE's :label-height, and return the height the label and the
gap under it take, 0 for no label."
  (let* ((label (a2ui-canvas-layout--prop node :label))
         (h (if (string-empty-p label) 0
              (aref (a2ui-canvas-layout--measure label (a2ui-canvas-layout--prop node :font) w) 1))))
    (a2ui-canvas-layout--set node :label-height h)
    (if (> h 0) (+ h (a2ui-canvas-layout--metric :field-gap)) 0)))

(defun a2ui-canvas-layout--failures-below (node x y w)
  "Lay out the :failures of NODE under it, from X Y in width W.
Set NODE's :failure-boxes, and return the Y under the last one."
  (let ((font (a2ui-canvas-layout--prop node :font))
        (gap (a2ui-canvas-layout--metric :field-gap)))
    (a2ui-canvas-layout--set
     node :failure-boxes
     (mapcar (lambda (failure)
               (let ((fh (aref (a2ui-canvas-layout--measure failure font w) 1)))
                 (prog1 (vector x (+ y gap) w fh)
                   (setq y (+ y gap fh)))))
             (a2ui-canvas-layout--prop node :failures)))
    y))

(defun a2ui-canvas-layout--place-choice (node x y w)
  "Lay out ChoicePicker NODE at X Y in width W; return its height.
A menu's field is NODE's :hit.  The filter field, the check boxes and
the chips are its :parts."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (key (a2ui-canvas-node-key node))
         (cy (+ y (a2ui-canvas-layout--label-above node w)))
         (field-h (a2ui-canvas-layout--field-height font))
         (gap (a2ui-canvas-layout--metric :option-gap))
         (shown (a2ui-canvas-layout--prop node :shown))
         (style (a2ui-canvas-layout--prop node :style))
         parts)
    (when (a2ui-canvas-layout--prop node :filterable)
      (push (list (concat key "/filter") 'filter
                  (vector x cy (min w (a2ui-canvas-layout--metric :field-width)) field-h) nil)
            parts)
      (setq cy (+ cy field-h gap)))
    (pcase style
      ('menu
       (a2ui-canvas-layout--set node :hit (vector x cy w field-h))
       (setq cy (+ cy field-h)))
      ('checks
       (let ((size (a2ui-canvas-layout--metric :check-size))
             (cgap (a2ui-canvas-layout--metric :check-gap)))
         (dolist (o shown)
           (let* ((m (a2ui-canvas-layout--measure (cdr o) font (- w size cgap)))
                  (h (max size (aref m 1))))
             (push (list (concat key "/" (car o)) 'option (vector x cy w h)
                         (list :value (car o) :label (cdr o) :label-height (aref m 1)))
                   parts)
             (setq cy (+ cy h gap))))
         (when shown (setq cy (- cy gap)))))
      ('chips
       (let ((ch (+ (a2ui-canvas-layout--line-height font)
                    (* 2 (a2ui-canvas-layout--metric :chip-padding-y))))
             (cgap (a2ui-canvas-layout--metric :chip-gap))
             (cx x))
         (dolist (o shown)
           (let ((cw (min w (+ (a2ui-canvas-layout--text-width (cdr o) font)
                               (* 2 (a2ui-canvas-layout--metric :chip-padding-x))))))
             (when (and (> cx x) (> (+ cx cw) (+ x w)))
               (setq cx x cy (+ cy ch cgap)))
             (push (list (concat key "/" (car o)) 'option (vector cx cy cw ch)
                         (list :value (car o) :label (cdr o)))
                   parts)
             (setq cx (+ cx cw cgap))))
         (when shown (setq cy (+ cy ch))))))
    ;; A menu has no filter (`completing-read' filters), so no parts.
    (unless (eq style 'menu)
      (a2ui-canvas-layout--set node :parts (nreverse parts)))
    (- (a2ui-canvas-layout--failures-below node x cy w) y)))

(defun a2ui-canvas-layout--place-slider (node x y w)
  "Lay out Slider NODE at X Y in width W; return its height.
A row holds a - button, the track, a + button and the value.  The
three are NODE's :parts, and the track is its :track too."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (key (a2ui-canvas-node-key node))
         (cy (+ y (a2ui-canvas-layout--label-above node w)))
         (bh (a2ui-canvas-layout--field-height font))
         (gap (a2ui-canvas-layout--metric :gap))
         (vw (apply #'max (mapcar (lambda (v) (a2ui-canvas-layout--text-width (a2ui-stringify v) font))
                                  (list (a2ui-canvas-layout--prop node :lo)
                                        (a2ui-canvas-layout--prop node :hi)
                                        (a2ui-canvas-layout--prop node :value)))))
         (tx (+ x bh gap))
         (px (max (+ tx 1 gap) (- (+ x w) vw gap bh)))
         (track (vector tx cy (- px gap tx) bh)))
    (a2ui-canvas-layout--set node :track track)
    (a2ui-canvas-layout--set
     node :parts
     (list (list (concat key "-") 'minus (vector x cy bh bh) nil)
           (list key 'value track nil)
           (list (concat key "+") 'plus (vector px cy bh bh) nil)))
    (- (a2ui-canvas-layout--failures-below node x (+ cy bh) w) y)))

(defun a2ui-canvas-layout--place-date (node x y w)
  "Lay out DateTimeInput NODE at X Y in width W; return its height.
The field is NODE's :hit."
  (let* ((cy (+ y (a2ui-canvas-layout--label-above node w)))
         (fh (a2ui-canvas-layout--field-height (a2ui-canvas-layout--prop node :font))))
    (a2ui-canvas-layout--set node :hit (vector x cy w fh))
    (- (a2ui-canvas-layout--failures-below node x (+ cy fh) w) y)))

(defun a2ui-canvas-layout--place-tabs (node x y w)
  "Lay out Tabs NODE at X Y in width W; return its height.
The titles wrap onto more lines when they do not fit.  Each is one
of NODE's :parts.  A rule under them is at NODE's :rule-y, and the
selected tab's child is under the rule."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (key (a2ui-canvas-node-key node))
         (pad-x (a2ui-canvas-layout--metric :tab-padding-x))
         (th (+ (a2ui-canvas-layout--line-height font)
                (* 2 (a2ui-canvas-layout--metric :tab-padding-y))))
         (selected (a2ui-canvas-layout--prop node :selected))
         (cx x) (cy y) parts)
    (cl-loop for title in (a2ui-canvas-layout--prop node :titles)
             for i from 0
             do (let ((tw (min w (+ (a2ui-canvas-layout--text-width title font) (* 2 pad-x)))))
                  (when (and (> cx x) (> (+ cx tw) (+ x w)))
                    (setq cx x cy (+ cy th)))
                  (push (list (format "%s/tab/%d" key i) 'tab (vector cx cy tw th)
                              (list :index i :title title :selected (= i selected)))
                        parts)
                  (setq cx (+ cx tw))))
    (setq cy (+ cy th))
    (a2ui-canvas-layout--set node :parts (nreverse parts))
    (a2ui-canvas-layout--set node :rule-y cy)
    (setq cy (1+ cy))
    (when-let* ((kid (car (a2ui-canvas-node-children node))))
      (let ((gap (a2ui-canvas-layout--metric :gap)))
        (setq cy (+ cy gap (a2ui-canvas-layout--place kid x (+ cy gap) w)))))
    (- cy y)))

;;;;; Tables

;; A Table node has its cells as children, row by row, :ncols to a
;; row.  With :header, the first row is a header with a rule under
;; it.  :aligns gives each column's alignment, and :selected the
;; indices of the body rows to mark.

(defun a2ui-canvas-layout--table-columns (node)
  "Return the natural width of each column of Table NODE, a list."
  (let* ((kids (vconcat (a2ui-canvas-node-children node)))
         (ncols (max 1 (or (a2ui-canvas-layout--prop node :ncols) 1))))
    (cl-loop for i below ncols
             collect (cl-loop for k from i below (length kids) by ncols
                              maximize (a2ui-canvas-layout--natural (aref kids k)) into most
                              finally return (or most 0)))))

(defun a2ui-canvas-layout--table-natural (node)
  "Return the width Table NODE takes when nothing limits it."
  (let ((columns (a2ui-canvas-layout--table-columns node)))
    (+ (apply #'+ columns)
       (* (a2ui-canvas-layout--metric :table-gap) (max 0 (1- (length columns)))))))

(defun a2ui-canvas-layout--table (node x y w)
  "Lay out Table NODE's cells at X Y in width W; return the height.
Each column is as wide as its widest cell.  When the columns do not
fit, each one shrinks by the same share, and their cells wrap.
NODE's :row-boxes gets the box of each row, and :rule-y the top of
the rule under the header."
  (let* ((kids (vconcat (a2ui-canvas-node-children node)))
         (ncols (max 1 (or (a2ui-canvas-layout--prop node :ncols) 1)))
         (nrows (ceiling (length kids) ncols))
         (naturals (a2ui-canvas-layout--table-columns node))
         (sum (apply #'+ naturals))
         (preferred (a2ui-canvas-layout--metric :table-gap))
         (gap (if (and (> ncols 1) (plist-get a2ui-canvas-layout--theme :style))
                  (min preferred (max 6 (/ (- w sum) (1- ncols))))
                preferred))
         (row-gap (a2ui-canvas-layout--metric :table-row-gap))
         (room (max ncols (- w (* gap (1- ncols)))))
         (widths (if (<= sum room)
                     naturals
                   (mapcar (lambda (n) (max 1 (floor (* n room) sum))) naturals)))
         (aligns (a2ui-canvas-layout--prop node :aligns))
         (cy y) rows)
    (dotimes (r nrows)
      (let ((cx x) (height 0))
        (cl-loop for cw in widths for i from 0
                 for k = (+ (* r ncols) i)
                 when (< k (length kids))
                 do (let* ((kid (aref kids k))
                           (kw (min cw (a2ui-canvas-layout--natural kid)))
                           (dx (pcase (nth i aligns)
                                 ("right" (- cw kw)) ("center" (/ (- cw kw) 2)) (_ 0))))
                      (setq height (max height (a2ui-canvas-layout--place kid (+ cx dx) cy kw))))
                 do (setq cx (+ cx cw gap)))
        (push (vector x cy w height) rows)
        (setq cy (+ cy height row-gap))
        (when (and (= r 0) (a2ui-canvas-layout--prop node :header))
          (a2ui-canvas-layout--set node :rule-y cy)
          (setq cy (+ cy 1 row-gap)))))
    (a2ui-canvas-layout--set node :row-boxes (nreverse rows))
    (if (> nrows 0) (- cy y row-gap) 0)))

;;;;; Draw list

(defun a2ui-canvas-layout--spark-ops (node)
  "Return the (BOX . OP) entries of Spark NODE: a line per pair of values.
Values that are not numbers leave a gap, and a number between two
gaps is a short dash."
  (pcase-let* ((`[,x ,y ,w ,h] (a2ui-canvas-node-box node))
               (box (a2ui-canvas-node-box node))
               (values (vconcat (a2ui-canvas-layout--prop node :values)))
               (n (length values))
               (numbers (seq-filter #'numberp values))
               (lo (or (a2ui-canvas-layout--prop node :lo) (and numbers (apply #'min numbers)) 0))
               (hi (or (a2ui-canvas-layout--prop node :hi) (and numbers (apply #'max numbers)) 0))
               (colour (a2ui-canvas-layout--colour (a2ui-canvas-layout--prop node :colour)))
               (pad 2)
               (step (if (> n 1) (/ (float (- w 3)) (1- n)) 0))
               (out nil))
    (cl-flet ((px (i) (+ x 1.5 (* i step)))
              (py (v) (+ y pad (* (- h (* 2 pad))
                                  (- 1 (if (> hi lo) (max 0.0 (min 1.0 (/ (float (- v lo)) (- hi lo)))) 0.5))))))
      (dotimes (i n)
        (let ((v (aref values i))
              (next (and (< (1+ i) n) (aref values (1+ i))))
              (prev (and (> i 0) (aref values (1- i)))))
          (when (numberp v)
            (cond ((numberp next)
                   (push (cons box (vector 'line (px i) (py v) (px (1+ i)) (py next) colour 1.5)) out))
                  ((not (numberp prev))
                   (push (cons box (vector 'line (- (px i) 1.5) (py v) (+ (px i) 1.5) (py v) colour 1.5))
                         out)))))))
    (nreverse out)))

(defun a2ui-canvas-layout--emit-card (node emit)
  "Draw NODE's card with the current style through EMIT."
  (pcase-let* ((box (a2ui-canvas-node-box node))
               (`[,x ,y ,w ,h] box)
               (style (plist-get a2ui-canvas-layout--theme :style))
               (accent (a2ui-canvas-layout--colour :accent))
               (border (a2ui-canvas-layout--colour :border))
               (surface (a2ui-canvas-layout--colour :surface)))
    (pcase style
      ('margin (funcall emit box (vector 'rect x y (min w 3) h accent)))
      ('proof-sheet
       (funcall emit box (vector 'rect x y w h surface))
       (funcall emit box (vector 'rect x y w 2 (a2ui-canvas-layout--colour :foreground)))
       (funcall emit box (vector 'rect x (+ y h -1) w 1 border)))
      ('afterburn
       (let ((right (+ x w)) (bottom (+ y h)) (cut (min 12 (/ w 2) (/ h 2))))
         (funcall emit box (vector 'path
                                   (vector 'M x y 'L (- right cut) y 'L right (+ y cut)
                                           'L right bottom 'L (+ x cut) bottom
                                           'L x (- bottom cut) 'Z)
                                   surface accent 2))
         (funcall emit box (vector 'rect x y (min w 6) (- h cut) accent))
         (when (> w 76)
           (dotimes (i 5)
             (let ((left (- right 26 (* 8 i))))
               (funcall emit box (vector 'line left (+ y 8) (+ left 4) y accent 4)))))))
      (_
       (funcall emit box (vector 'rrect x y w h (a2ui-canvas-layout--metric :card-radius)
                                 surface border (a2ui-canvas-layout--metric :border)))
       (when (eq style 'relay)
         (funcall emit box (vector 'rect x y (min 4 w) h accent)))))))

(defun a2ui-canvas-layout--table-background (rows header half emit)
  "Paint alternating ROWS or rules, with HEADER rows and HALF the gap via EMIT."
  (let ((head (a2ui-canvas-layout--colour :table-head))
        (stripe (a2ui-canvas-layout--colour :stripe))
        (rule (a2ui-canvas-layout--colour :rule)))
    (when (or head stripe rule)
      (cl-loop for (row . rest) on rows for i from 0
               for fill = (if (< i header) head (and (cl-evenp i) stripe))
               do (pcase-let ((`[,x ,y ,w ,h] row))
                    (when fill
                      (let ((box (vector x (- y half) w (+ h half half))))
                        (funcall emit box (vconcat [rect] box (list fill)))))
                    (when (and rule rest (>= i header))
                      (let ((line (+ y h half)))
                        (funcall emit (vector x line w 1) (vector 'rect x line w 1 rule)))))))))

(defun a2ui-canvas-layout--emit-node (node emit)
  "Call EMIT with BOX and OP for each op that paints NODE and its children."
  (pcase-let* ((`[,x ,y ,w ,h] (a2ui-canvas-node-box node))
               (box (a2ui-canvas-node-box node))
               (font (a2ui-canvas-layout--prop node :font))
               (fg (a2ui-canvas-layout--colour :foreground))
               (border (a2ui-canvas-layout--colour :border)))
    (pcase (a2ui-canvas-node-type node)
      ("Card" (a2ui-canvas-layout--emit-card node emit))
      ("Divider"
       (let ((m (a2ui-canvas-layout--metric :divider-margin)))
         (if (a2ui-canvas-layout--prop node :vertical)
             (funcall emit (vector (+ x m) y 1 h) (vector 'rect (+ x m) y 1 h border))
           (funcall emit (vector x (+ y m) w 1) (vector 'rect x (+ y m) w 1 border)))))
      ((and "Icon" (guard (a2ui-canvas-layout--prop node :commands)))
       (funcall emit box (vector 'path (a2ui-canvas-layout--icon-path-cmds
                                        (a2ui-canvas-layout--prop node :commands) x y
                                        (/ (float w) (a2ui-canvas-layout--metric :icon-viewbox)))
                                 fg nil 0)))
      ((and "Image" (guard (a2ui-canvas-layout--prop node :handle)))
       (let ((radius (a2ui-canvas-layout--prop node :radius)))
         (funcall emit box (vector 'image x y w h (a2ui-canvas-layout--prop node :handle)
                                   (if (eq radius 'round) (/ (min w h) 2.0) radius)))))
      ("ChoicePicker" (a2ui-canvas-layout--emit-choice node emit))
      ("Slider" (a2ui-canvas-layout--emit-slider node emit))
      ("DateTimeInput" (a2ui-canvas-layout--emit-date node emit))
      ((and "Tabs" (guard (a2ui-canvas-layout--prop node :titles)))
       (a2ui-canvas-layout--emit-tabs node emit))
      ("ModalCard"
       (let ((radius (a2ui-canvas-layout--metric :modal-radius)))
         (funcall emit (a2ui-canvas-layout--prop node :scrim)
                  (vconcat [rect] (a2ui-canvas-layout--prop node :scrim)
                           (list (a2ui-canvas-layout--colour :scrim))))
         (funcall emit box (vector 'rrect x y w h radius (a2ui-canvas-layout--colour :background)
                                   border 1))))
      ("ModalClose"
       (let* ((label (a2ui-canvas-layout--prop node :label))
              (tw (a2ui-canvas-layout--text-width label font))
              (lh (a2ui-canvas-layout--line-height font)))
         (funcall emit box (vector 'text (+ x (/ (- w tw) 2)) (+ y (/ (- h lh) 2)) 0 font
                                   (a2ui-canvas-layout--colour :shadow) label))))
      ((or "Text" "Icon" "placeholder" "Link"
           (and (or "Image" "Video" "AudioPlayer" "Tabs")
                (guard (a2ui-canvas-layout--prop node :string))))
       (let* ((colour (a2ui-canvas-layout--colour (a2ui-canvas-layout--prop node :colour)))
              (string (a2ui-canvas-layout--prop node :string))
              (spans (or (a2ui-canvas-layout--prop node :spans)
                         (and (a2ui-canvas-layout--prop node :underline)
                              (> (length string) 0)
                              (vector (vector 0 (length string) '(:underline t)))))))
         (funcall emit box (if spans
                               (vector 'rich x y w font colour string spans)
                             (vector 'text x y w font colour string)))))
      ("Bar"
       (let* ((thick (min h (a2ui-canvas-layout--metric :bar-thickness)))
              (by (+ y (/ (- h thick) 2)))
              (fraction (max 0.0 (min 1.0 (float (or (a2ui-canvas-layout--prop node :fraction) 0)))))
              (filled (round (* w fraction)))
              (bar (vector x by w thick)))
         (funcall emit bar (vector 'rect x by w thick (or (a2ui-canvas-layout--colour :track) border)))
         (when (> filled 0)
           (funcall emit bar (vector 'rect x by filled thick
                                     (a2ui-canvas-layout--colour
                                      (or (a2ui-canvas-layout--prop node :colour) :accent)))))
         (when-let* ((n (a2ui-canvas-layout--prop node :segments))
                     ((memq (plist-get a2ui-canvas-layout--theme :style) '(relay afterburn)))
                     ((<= (* n 6) w)))
           (cl-loop for i from 1 below n
                    do (funcall emit bar (vector 'rect (+ x (/ (* i w) n) -1) by 2 thick
                                                 (a2ui-canvas-layout--colour :background)))))))
      ("Spark"
       (pcase-dolist (`(,b . ,op) (a2ui-canvas-layout--spark-ops node))
         (funcall emit b op)))
      ("Table"
       (let ((rows (a2ui-canvas-layout--prop node :row-boxes))
             (half (/ (a2ui-canvas-layout--metric :table-row-gap) 2))
             (header (if (a2ui-canvas-layout--prop node :header) 1 0)))
         (a2ui-canvas-layout--table-background rows header half emit)
         (dolist (r (a2ui-canvas-layout--prop node :selected))
           (when-let* ((row (nth (+ r header) rows)))
             (pcase-let ((`[,rx ,ry ,rw ,rh] row))
               (funcall emit (vector rx (- ry half) rw (+ rh half half))
                        (vector 'rect rx (- ry half) rw (+ rh half half)
                                (or (a2ui-canvas-layout--colour :selection)
                                    (a2ui-canvas-layout--colour :hover)))))))
         (when-let* ((rule (a2ui-canvas-layout--prop node :rule-y)))
           (funcall emit (vector x rule w 1) (vector 'rect x rule w 1 border)))))
      ("Button"
       (let* ((variant (a2ui-canvas-layout--prop node :variant))
              (inactive (a2ui-canvas-layout--prop node :inactive))
              (px (a2ui-canvas-layout--metric :button-padding-x))
              (py (a2ui-canvas-layout--metric :button-padding-y))
              (radius (a2ui-canvas-layout--metric :button-radius))
              (colour (cond (inactive (a2ui-canvas-layout--colour :shadow))
                            ((eq variant 'primary) (a2ui-canvas-layout--colour :on-accent))
                            ((eq variant 'borderless) (a2ui-canvas-layout--colour :accent))
                            (t fg))))
         (pcase variant
           ('primary
            (funcall emit box (vector 'rrect x y w h radius
                                      (if inactive (or (a2ui-canvas-layout--colour :disabled) border)
                                        (a2ui-canvas-layout--colour :accent))
                                      nil 0)))
           ('default
            (funcall emit box (vector 'rrect x y w h radius
                                      (a2ui-canvas-layout--colour :surface) border 1))))
         (funcall emit (vector (+ x px) (+ y py) (- w (* 2 px)) (- h (* 2 py)))
                  (vector 'text (+ x px) (+ y py) (- w (* 2 px)) font colour
                          (a2ui-canvas-layout--prop node :label)))))
      ("CheckBox"
       (let* ((size (a2ui-canvas-layout--metric :check-size))
              (gap (a2ui-canvas-layout--metric :check-gap))
              (checked (a2ui-canvas-layout--prop node :checked))
              (tick (vector x y size size)))
         (funcall emit tick (vector 'rrect x y size size (a2ui-canvas-layout--metric :check-radius)
                                    (a2ui-canvas-layout--colour (if checked :accent :background))
                                    (if checked nil border) (if checked 0 1)))
         (when checked
           (funcall emit tick
                    (vector 'path (vector 'M (+ x 4) (+ y 8) 'L (+ x 7) (+ y 11) 'L (+ x 12) (+ y 5))
                            nil (a2ui-canvas-layout--colour :on-accent) 2)))
         (let ((lx (+ x size gap)) (lw (- w size gap)))
           (funcall emit (vector lx y lw (a2ui-canvas-layout--prop node :label-height))
                    (vector 'text lx y lw font fg (a2ui-canvas-layout--prop node :label))))))
      ("TextField"
       (let* ((label-h (a2ui-canvas-layout--prop node :label-height))
              (hit (a2ui-canvas-layout--prop node :hit))
              (px (a2ui-canvas-layout--metric :field-padding-x))
              (py (a2ui-canvas-layout--metric :field-padding-y))
              (inner (vector (+ (aref hit 0) px) (+ (aref hit 1) py)
                             (- (aref hit 2) (* 2 px)) (- (aref hit 3) (* 2 py)))))
         (when (> label-h 0)
           (funcall emit (vector x y w label-h)
                    (vector 'text x y w font (a2ui-canvas-layout--colour :shadow)
                            (a2ui-canvas-layout--prop node :label))))
         (funcall emit hit (vector 'rrect (aref hit 0) (aref hit 1) (aref hit 2) (aref hit 3)
                                   (a2ui-canvas-layout--metric :field-radius)
                                   (a2ui-canvas-layout--colour :background)
                                   (a2ui-canvas-layout--colour
                                    (if (a2ui-canvas-layout--prop node :failures) :error :border))
                                   1))
         ;; The clip and the text it encloses share one box, so a
         ;; strip that holds one holds all three.
         (funcall emit inner (vconcat [clip] inner))
         (funcall emit inner (vector 'text (aref inner 0) (aref inner 1) (aref inner 2) font fg
                                     (a2ui-canvas-layout--prop node :value)))
         (funcall emit inner (vector 'unclip))
         (cl-loop for failure in (a2ui-canvas-layout--prop node :failures)
                  for fbox in (a2ui-canvas-layout--prop node :failure-boxes)
                  do (funcall emit fbox
                              (vector 'text (aref fbox 0) (aref fbox 1) (aref fbox 2) font
                                      (a2ui-canvas-layout--colour :error) failure)))))
      ((or "Chart" "Heatmap") (a2ui-canvas-layout--emit-chart node emit))
      ("Diagram"
       (when-let* ((handle (a2ui-canvas-layout--prop node :svg-handle)))
         (funcall emit box (vector 'svg x y w h handle)))))
    (dolist (kid (a2ui-canvas-node-children node))
      (a2ui-canvas-layout--emit-node kid emit))))

(defun a2ui-canvas-layout--emit-label (node emit)
  "Call EMIT for the label above NODE, if it has one."
  (pcase-let ((`[,x ,y ,w ,_] (a2ui-canvas-node-box node))
              (lh (a2ui-canvas-layout--prop node :label-height)))
    (when (and lh (> lh 0))
      (funcall emit (vector x y w lh)
               (vector 'text x y w (a2ui-canvas-layout--prop node :font)
                       (a2ui-canvas-layout--colour :shadow) (a2ui-canvas-layout--prop node :label))))))

(defun a2ui-canvas-layout--emit-failures (node emit)
  "Call EMIT for the failure messages under NODE."
  (cl-loop for failure in (a2ui-canvas-layout--prop node :failures)
           for fbox in (a2ui-canvas-layout--prop node :failure-boxes)
           do (funcall emit fbox
                       (vector 'text (aref fbox 0) (aref fbox 1) (aref fbox 2)
                               (a2ui-canvas-layout--prop node :font)
                               (a2ui-canvas-layout--colour :error) failure))))

(defun a2ui-canvas-layout--emit-field (node emit box text colour &optional glyph)
  "Call EMIT for a one-line field of NODE in BOX that shows TEXT in COLOUR.
GLYPH, when non-nil, is a short string at the field's right end.
The field's border shows NODE's failures."
  (pcase-let* ((`[,x ,y ,w ,h] box)
               (font (a2ui-canvas-layout--prop node :font))
               (px (a2ui-canvas-layout--metric :field-padding-x))
               (py (a2ui-canvas-layout--metric :field-padding-y))
               (gw (if glyph (+ px (a2ui-canvas-layout--text-width glyph font)) 0))
               (inner (vector (+ x px) (+ y py) (max 1 (- w (* 2 px) gw)) (max 1 (- h (* 2 py))))))
    (funcall emit box (vector 'rrect x y w h (a2ui-canvas-layout--metric :field-radius)
                              (a2ui-canvas-layout--colour :background)
                              (a2ui-canvas-layout--colour
                               (if (a2ui-canvas-layout--prop node :failures) :error :border))
                              1))
    (funcall emit inner (vconcat [clip] inner))
    (funcall emit inner (vector 'text (aref inner 0) (aref inner 1) 0 font colour text))
    (funcall emit inner (vector 'unclip))
    (when glyph
      (let ((gx (- (+ x w) gw)))
        (funcall emit (vector gx y (- gw px) h)
                 (vector 'text gx (+ y py) 0 font (a2ui-canvas-layout--colour :shadow) glyph))))))

(defun a2ui-canvas-layout--emit-check (emit box label-height font label checked)
  "Call EMIT for a check box in BOX with LABEL in FONT, ticked when CHECKED.
LABEL-HEIGHT is the height of the label's lines."
  (pcase-let* ((`[,x ,y ,w ,_] box)
               (size (a2ui-canvas-layout--metric :check-size))
               (gap (a2ui-canvas-layout--metric :check-gap))
               (tick (vector x y size size)))
    (funcall emit tick (vector 'rrect x y size size (a2ui-canvas-layout--metric :check-radius)
                               (a2ui-canvas-layout--colour (if checked :accent :background))
                               (if checked nil (a2ui-canvas-layout--colour :border))
                               (if checked 0 1)))
    (when checked
      (funcall emit tick
               (vector 'path (vector 'M (+ x 4) (+ y 8) 'L (+ x 7) (+ y 11) 'L (+ x 12) (+ y 5))
                       nil (a2ui-canvas-layout--colour :on-accent) 2)))
    (let ((lx (+ x size gap)) (lw (- w size gap)))
      (funcall emit (vector lx y lw label-height)
               (vector 'text lx y lw font (a2ui-canvas-layout--colour :foreground) label)))))

(defun a2ui-canvas-layout--emit-choice (node emit)
  "Call EMIT for each op that paints ChoicePicker NODE."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (selected (a2ui-canvas-layout--prop node :selected))
         (options (a2ui-canvas-layout--prop node :options)))
    (a2ui-canvas-layout--emit-label node emit)
    (when (eq (a2ui-canvas-layout--prop node :style) 'menu)
      (let ((chosen (cdr (assoc (car selected) options))))
        (a2ui-canvas-layout--emit-field
         node emit (a2ui-canvas-layout--prop node :hit)
         (or chosen "Choose…")
         (a2ui-canvas-layout--colour (if chosen :foreground :shadow))
         "▾")))
    (pcase-dolist (`(,_key ,role ,box ,plist) (a2ui-canvas-layout--prop node :parts))
      (pcase role
        ('filter
         (let ((filter (a2ui-canvas-layout--prop node :filter)))
           (a2ui-canvas-layout--emit-field
            node emit box (if (string-empty-p filter) "Filter…" filter)
            (a2ui-canvas-layout--colour (if (string-empty-p filter) :shadow :foreground))
            "⌕")))
        ('option
         (let ((on (member (plist-get plist :value) selected)))
           (if (eq (a2ui-canvas-layout--prop node :style) 'chips)
               (pcase-let ((`[,x ,y ,w ,h] box))
                 (funcall emit box (vector 'rrect x y w h (or (a2ui-canvas-layout--metric :chip-radius)
                                                                   (/ h 2.0))
                                           (a2ui-canvas-layout--colour (if on :accent :surface))
                                           (if on nil (a2ui-canvas-layout--colour :border))
                                           (if on 0 1)))
                 (funcall emit box (vconcat [clip] box))
                 (funcall emit box (vector 'text (+ x (a2ui-canvas-layout--metric :chip-padding-x))
                                           (+ y (a2ui-canvas-layout--metric :chip-padding-y)) 0 font
                                           (a2ui-canvas-layout--colour (if on :on-accent :foreground))
                                           (plist-get plist :label)))
                 (funcall emit box (vector 'unclip)))
             (a2ui-canvas-layout--emit-check emit box (plist-get plist :label-height) font
                                             (plist-get plist :label) on))))))
    (a2ui-canvas-layout--emit-failures node emit)))

(defun a2ui-canvas-layout--slider-fraction (node)
  "Return where Slider NODE's value lies between its ends, from 0 to 1."
  (let ((lo (a2ui-canvas-layout--prop node :lo))
        (hi (a2ui-canvas-layout--prop node :hi))
        (value (a2ui-canvas-layout--prop node :value)))
    (if (> hi lo) (min 1.0 (max 0.0 (/ (float (- value lo)) (- hi lo)))) 0.0)))

(defun a2ui-canvas-layout--emit-slider (node emit)
  "Call EMIT for each op that paints Slider NODE."
  (let* ((font (a2ui-canvas-layout--prop node :font))
         (fg (a2ui-canvas-layout--colour :foreground))
         (accent (a2ui-canvas-layout--colour :accent))
         (py (a2ui-canvas-layout--metric :field-padding-y)))
    (a2ui-canvas-layout--emit-label node emit)
    (pcase-dolist (`(,_key ,role ,box ,_) (a2ui-canvas-layout--prop node :parts))
      (pcase-let ((`[,x ,y ,w ,h] box))
        (pcase role
          ((or 'minus 'plus)
           (let* ((glyph (if (eq role 'minus) "−" "+"))
                  (tw (a2ui-canvas-layout--text-width glyph font)))
             (funcall emit box (vector 'rrect x y w h (a2ui-canvas-layout--metric :button-radius)
                                       (a2ui-canvas-layout--colour :surface)
                                       (a2ui-canvas-layout--colour :border) 1))
             (funcall emit box (vector 'text (+ x (max 0 (/ (- w tw) 2))) (+ y py) 0 font fg glyph))
             (when (eq role 'plus)
               (let ((vx (+ x w (a2ui-canvas-layout--metric :gap)))
                     (text (a2ui-stringify (a2ui-canvas-layout--prop node :value))))
                 (funcall emit (vector vx y (a2ui-canvas-layout--text-width text font) h)
                          (vector 'text vx (+ y py) 0 font fg text))))))
          ('value
           (let* ((thick (a2ui-canvas-layout--metric :slider-track))
                  (r (a2ui-canvas-layout--metric :slider-thumb))
                  (mid (+ y (/ h 2.0)))
                  (cx (+ x r (* (a2ui-canvas-layout--slider-fraction node) (max 0 (- w (* 2 r)))))))
             (funcall emit box (vector 'rrect x (- mid (/ thick 2.0)) w thick (/ thick 2.0)
                                       (a2ui-canvas-layout--colour :border) nil 0))
             (when (> cx x)
               (funcall emit box (vector 'rrect x (- mid (/ thick 2.0)) (- cx x) thick (/ thick 2.0)
                                         accent nil 0)))
             (funcall emit box (vector 'rrect (- cx r) (- mid r) (* 2 r) (* 2 r) r accent
                                       (a2ui-canvas-layout--colour :background) 2)))))))
    (a2ui-canvas-layout--emit-failures node emit)))

(defun a2ui-canvas-layout--emit-date (node emit)
  "Call EMIT for each op that paints DateTimeInput NODE."
  (a2ui-canvas-layout--emit-label node emit)
  (a2ui-canvas-layout--emit-field
   node emit (a2ui-canvas-layout--prop node :hit) (a2ui-canvas-layout--prop node :value)
   (a2ui-canvas-layout--colour (if (a2ui-canvas-layout--prop node :empty) :shadow :foreground))
   (a2ui-canvas-layout--prop node :glyph))
  (a2ui-canvas-layout--emit-failures node emit))

(defun a2ui-canvas-layout--emit-tabs (node emit)
  "Call EMIT for the titles and the rule of Tabs NODE, not its child."
  (pcase-let* ((`[,x ,_ ,w ,_] (a2ui-canvas-node-box node))
               (font (a2ui-canvas-layout--prop node :font))
               (pad-x (a2ui-canvas-layout--metric :tab-padding-x))
               (pad-y (a2ui-canvas-layout--metric :tab-padding-y))
               (bar (a2ui-canvas-layout--metric :tab-indicator))
               (rule (a2ui-canvas-layout--prop node :rule-y)))
    (pcase-dolist (`(,_key ,_role ,box ,plist) (a2ui-canvas-layout--prop node :parts))
      (pcase-let ((`[,bx ,by ,bw ,bh] box)
                  (on (plist-get plist :selected)))
        (funcall emit box (vector 'text (+ bx pad-x) (+ by pad-y) (max 1 (- bw (* 2 pad-x))) font
                                  (a2ui-canvas-layout--colour (if on :foreground :shadow))
                                  (plist-get plist :title)))
        (when on
          (let ((under (vector bx (- (+ by bh) bar) bw bar)))
            (funcall emit under (vconcat [rect] under
                                         (list (a2ui-canvas-layout--colour :accent))))))))
    (funcall emit (vector x rule w 1)
             (vector 'rect x rule w 1 (a2ui-canvas-layout--colour :border)))))

(defun a2ui-canvas-layout-focus-type (node)
  "Return the type NODE takes focus as, or nil when it takes none.
That is its :focus prop, or its type when that is one of
`a2ui-canvas-layout-interactive-types'.  Other nodes may share the
key of a node that takes focus, as the parts of one component do.
A node with :parts takes focus in its parts: see
`a2ui-canvas-layout-node-interactive'.  A Chart, Heatmap or Diagram
that shows a message in its place is a Text node, and takes no focus."
  (or (a2ui-canvas-layout--prop node :focus)
      (car (member (a2ui-canvas-node-type node) a2ui-canvas-layout-interactive-types))))

(defun a2ui-canvas-layout-walk (node fn)
  "Call FN on NODE and every node under it, in document order."
  (funcall fn node)
  (dolist (kid (a2ui-canvas-node-children node))
    (a2ui-canvas-layout-walk kid fn)))

(defun a2ui-canvas-layout-find (node key)
  "Return the node under NODE (or NODE itself) whose key is KEY, or nil."
  (catch 'found
    (a2ui-canvas-layout-walk node (lambda (n) (when (equal (a2ui-canvas-node-key n) key)
                                                (throw 'found n))))
    nil))

;;;; Charts, Heatmaps and Diagrams

;; Section 9 of the design.  A Chart's scene from `a2ui-chart-scene'
;; is SVG nodes: rect, circle, line, path, text, g (with a clip path)
;; and a linear gradient, the vocabulary `a2ui-chart-svg' writes.
;; `a2ui-canvas-layout-chart-ops' turns them into draw ops in chart
;; pixels, text included, and the draw list puts them between a
;; translate to the chart's box and an untranslate.  A run of many
;; like circles or bars is one `marks' op.  A Heatmap is the frame of
;; its scene as ops, around one `image' op of a module buffer that
;; `a2ui-chart-heatmap-paint' paints.  A Diagram is one `svg' op of
;; Graphviz's SVG; when the module cannot paint SVG, it is a native
;; image on a buffer line of its own, listed in the layout's :slots.
;;
;; Scenes and their ops are cached per surface and component key, so
;; a new layout of an unchanged chart builds nothing.

(declare-function a2ui-canvas-buffer "a2ui-canvas-module" (w h &optional pixels))
(declare-function a2ui-canvas-svg "a2ui-canvas-module" (string))
(declare-function a2ui-canvas-module-svg-supported "a2ui-canvas-module" ())

(defcustom a2ui-canvas-dense-marks 50
  "The fewest like marks in a row that a chart paints as one `marks' op.
A run of at least this many sibling circles of one radius and
colour, or of rects of one colour without a stroke, is painted as
one op."
  :type 'natnum
  :group 'a2ui-canvas)

(defvar a2ui-canvas-layout-raster-function #'a2ui-canvas-layout-raster-handle
  "Function that turns an `a2ui-raster' into the handle of an `image' op.")

(defvar a2ui-canvas-layout-svg-function #'a2ui-canvas-layout-module-svg
  "Function that turns SVG text into the handle of an `svg' op, or nil.
Nil means that the module cannot paint the SVG.  A Diagram is then a
native image on a buffer line of its own: see :slots in
`a2ui-canvas-layout-surface'.")

(defvar a2ui-canvas-layout-redraw-function nil
  "Function the layout calls with no arguments when late content arrives.
A Diagram's drawing comes from `dot' after the layout asked for it.
A view binds this to schedule its next render.")

(defvar a2ui-canvas-layout--scenes (make-hash-table :test 'eq :weakness 'key)
  "Surface -> table of (TYPE . KEY) -> (INPUT . RESULT), the last chart built.")

(defvar a2ui-canvas-layout--svg-handles (make-hash-table :test 'equal)
  "SVG text -> its module handle, for the Diagrams drawn lately.")

(defun a2ui-canvas-layout-raster-handle (raster)
  "Return a module buffer holding RASTER's pixels, or RASTER without a module."
  (if (fboundp 'a2ui-canvas-buffer)
      (a2ui-canvas-buffer (a2ui-raster-width raster) (a2ui-raster-height raster)
                          (a2ui-raster-pixels raster))
    raster))

(defun a2ui-canvas-layout-module-svg (svg)
  "Return the module's handle of SVG text, or nil when it cannot paint it.
That is when the module is not loaded, was built without librsvg, or
cannot parse SVG.  Handles are cached by text."
  (when (and (fboundp 'a2ui-canvas-module-svg-supported)
             (a2ui-canvas-module-svg-supported))
    (or (gethash svg a2ui-canvas-layout--svg-handles)
        (when-let* ((handle (ignore-errors (a2ui-canvas-svg svg))))
          (when (> (hash-table-count a2ui-canvas-layout--svg-handles) 50)
            (clrhash a2ui-canvas-layout--svg-handles))
          (puthash svg handle a2ui-canvas-layout--svg-handles)))))

;;;;; Boxes

(defun a2ui-canvas-layout--bbox (points)
  "Return the box [X Y W H] around POINTS, a list of (X . Y)."
  (let ((x0 (car (car points))) (y0 (cdr (car points))) (x1 nil) (y1 nil))
    (setq x1 x0 y1 y0)
    (dolist (p points)
      (setq x0 (min x0 (car p)) x1 (max x1 (car p))
            y0 (min y0 (cdr p)) y1 (max y1 (cdr p))))
    (vector x0 y0 (- x1 x0) (- y1 y0))))

(defun a2ui-canvas-layout--grow (box d)
  "Return BOX grown by D on every side."
  (vector (- (aref box 0) d) (- (aref box 1) d) (+ (aref box 2) d d) (+ (aref box 3) d d)))

(defun a2ui-canvas-layout--intersect (box clip)
  "Return the part of BOX inside CLIP, a box; nil CLIP means all of it.
Boxes that do not meet give an empty box at CLIP's nearest edge."
  (if (null clip)
      box
    (let* ((x0 (max (aref box 0) (aref clip 0)))
           (y0 (max (aref box 1) (aref clip 1)))
           (x1 (min (+ (aref box 0) (aref box 2)) (+ (aref clip 0) (aref clip 2))))
           (y1 (min (+ (aref box 1) (aref box 3)) (+ (aref clip 1) (aref clip 3))))
           (x0 (min x0 (+ (aref clip 0) (aref clip 2))))
           (y0 (min y0 (+ (aref clip 1) (aref clip 3)))))
      (vector x0 y0 (max 0 (- x1 x0)) (max 0 (- y1 y0))))))

(defun a2ui-canvas-layout--union (a b)
  "Return the box around boxes A and B."
  (let ((x0 (min (aref a 0) (aref b 0))) (y0 (min (aref a 1) (aref b 1))))
    (vector x0 y0
            (- (max (+ (aref a 0) (aref a 2)) (+ (aref b 0) (aref b 2))) x0)
            (- (max (+ (aref a 1) (aref a 3)) (+ (aref b 1) (aref b 3))) y0))))

(defun a2ui-canvas-layout--offset (box dx dy)
  "Return BOX moved by DX and DY."
  (vector (+ (aref box 0) dx) (+ (aref box 1) dy) (aref box 2) (aref box 3)))

;;;;; SVG nodes to ops

(defvar a2ui-canvas-layout--chart-defs nil
  "The clip paths and gradients met so far, an alist.
Each entry is (ID clip . [X Y W H]) or (ID gradient . [STOPS X1 Y1 X2 Y2]).")

(defvar a2ui-canvas-layout--svg-colours (make-hash-table :test 'equal)
  "(SPEC . OPACITY) -> ARGB colour, for the colours charts use.")

(defun a2ui-canvas-layout--svg-colour (spec &optional opacity)
  "Return SVG colour SPEC at OPACITY (1 by default) as ARGB, or nil.
Nil means none: SPEC is nil, \"none\", or not a colour."
  (unless (or (null spec) (member spec '("none" "transparent")))
    (let ((key (cons spec opacity)))
      (or (gethash key a2ui-canvas-layout--svg-colours)
          (when-let* ((rgb (or (color-values-from-color-spec spec)
                               (ignore-errors (color-values spec)))))
            (puthash key
                     (logior (ash (round (* 255 (min 1.0 (max 0.0 (or opacity 1.0))))) 24)
                             (ash (ash (nth 0 rgb) -8) 16)
                             (ash (ash (nth 1 rgb) -8) 8)
                             (ash (nth 2 rgb) -8))
                     a2ui-canvas-layout--svg-colours))))))

(defun a2ui-canvas-layout--num (node attribute &optional default)
  "Return NODE's ATTRIBUTE as a number, or DEFAULT when it has none."
  (let ((v (dom-attr node attribute)))
    (if v (string-to-number v) default)))

(defun a2ui-canvas-layout--unescape (string)
  "Return STRING with the XML escapes `a2ui-chart--escape' writes undone."
  (replace-regexp-in-string
   "&\\(amp\\|lt\\|gt\\|quot\\);"
   (lambda (m) (pcase m ("&amp;" "&") ("&lt;" "<") ("&gt;" ">") (_ "\"")))
   string t t))

(defun a2ui-canvas-layout--paint-colour (node attribute inherit)
  "Return NODE's ATTRIBUTE colour as ARGB with its opacity, or nil.
A missing fill is INHERIT's :fill, as the SVG's groups give it; a
missing stroke is none."
  (a2ui-canvas-layout--svg-colour
   (or (dom-attr node attribute) (and (eq attribute 'fill) (plist-get inherit :fill)))
   (a2ui-canvas-layout--num node 'opacity)))

(defun a2ui-canvas-layout--stroke (node)
  "Return NODE's stroke width when it has a stroke, else 0."
  (if (member (dom-attr node 'stroke) '(nil "none")) 0
    (a2ui-canvas-layout--num node 'stroke-width 1)))

(defun a2ui-canvas-layout--chart-error (node)
  "Signal that chart NODE is outside the canvas's vocabulary."
  (signal 'a2ui-chart-error
          (list (format "Cannot draw a chart node on the canvas: %s"
                        (let ((print-length 4) (print-level 3)) (prin1-to-string node))))))

(defun a2ui-canvas-layout--path-cmds (node)
  "Return path NODE's data as (CMDS . POINTS) for a `path' op.
CMDS is a vector such as [M x y L x y C x1 y1 x2 y2 x y Z], and
POINTS the (X . Y) it goes through.  Only absolute M, L, C and Z
are read; anything else signals."
  (let ((d (or (dom-attr node 'd) "")) (pos 0) (command nil) (want 0)
        (numbers nil) (cmds nil) (points nil))
    (while (string-match "[ \t\n,]*\\([MLCZ]\\|[-+]?[0-9]*\\.?[0-9]+\\(?:[eE][-+]?[0-9]+\\)?\\)" d pos)
      (unless (= (match-beginning 0) pos) (a2ui-canvas-layout--chart-error node))
      (setq pos (match-end 0))
      (let ((token (match-string 1 d)))
        (cond
         ((member token '("M" "L" "C" "Z"))
          (when numbers (a2ui-canvas-layout--chart-error node))
          (setq command token want (pcase token ("C" 6) ("Z" 0) (_ 2)))
          (when (equal token "Z") (push 'Z cmds)))
         ((or (null command) (= want 0)) (a2ui-canvas-layout--chart-error node))
         (t
          (push (string-to-number token) numbers)
          (when (= (length numbers) want)
            (push (intern command) cmds)
            (let ((ns (nreverse numbers)))
              (dolist (n ns) (push n cmds))
              (cl-loop for (x y) on ns by #'cddr do (push (cons x y) points)))
            ;; More pairs after a moveto are linetos.
            (when (equal command "M") (setq command "L"))
            (setq numbers nil))))))
    (unless (or (= pos (length d)) (string-match-p "\\`[ \t\n,]*\\'" (substring d pos)))
      (a2ui-canvas-layout--chart-error node))
    (when numbers (a2ui-canvas-layout--chart-error node))
    (cons (vconcat (nreverse cmds)) (nreverse points))))

(defun a2ui-canvas-layout--rotation (node)
  "Return (ANGLE CX CY) of NODE's transform rotate(), or nil."
  (let ((transform (dom-attr node 'transform)))
    (when transform
      (if (string-match "\\`rotate(\\([-+0-9.eE]+\\)\\(?:[ ,]+\\([-+0-9.eE]+\\)[ ,]+\\([-+0-9.eE]+\\)\\)?)\\'"
                        transform)
          (list (string-to-number (match-string 1 transform))
                (string-to-number (or (match-string 2 transform) "0"))
                (string-to-number (or (match-string 3 transform) "0")))
        (a2ui-canvas-layout--chart-error node)))))

(defun a2ui-canvas-layout--text-op (node inherit)
  "Return (BOX . OP) for text NODE, with the attributes INHERIT gives.
X Y of the node is the baseline at the anchor; the op's is the top
left of the text, turned about the node's rotation."
  (let* ((string (a2ui-canvas-layout--unescape
                  (mapconcat (lambda (c) (if (stringp c) c "")) (dom-children node) "")))
         (size (or (a2ui-canvas-layout--num node 'font-size)
                   (plist-get inherit :font-size) 11))
         (weight (if (equal (or (dom-attr node 'font-weight) (plist-get inherit :font-weight))
                            "bold")
                     'bold 'normal))
         (family (or (dom-attr node 'font-family) (plist-get inherit :font-family)
                     (car (plist-get a2ui-canvas-layout--fonts :prose)) "Sans"))
         (font (a2ui-canvas-layout-font-string (list family weight 'normal (round size))))
         (m (a2ui-canvas-layout--measure string font))
         (w (aref m 0)) (h (aref m 1))
         (x (a2ui-canvas-layout--num node 'x 0))
         (y (a2ui-canvas-layout--num node 'y 0))
         (left (- x (pcase (dom-attr node 'text-anchor) ("middle" (/ w 2.0)) ("end" w) (_ 0))))
         (top (- y (aref m 2)))
         (colour (or (a2ui-canvas-layout--paint-colour node 'fill inherit)
                     (a2ui-canvas-layout--colour :foreground)))
         (rotation (a2ui-canvas-layout--rotation node)))
    (if (or (null rotation) (= (car rotation) 0))
        (cons (vector left top w h) (vector 'text left top 0 font colour string))
      (pcase-let* ((`(,angle ,cx ,cy) rotation)
                   (a (degrees-to-radians angle))
                   (turn (lambda (px py)
                           (cons (+ cx (- (* (- px cx) (cos a)) (* (- py cy) (sin a))))
                                 (+ cy (* (- px cx) (sin a)) (* (- py cy) (cos a))))))
                   (corner (funcall turn left top)))
        (cons (a2ui-canvas-layout--bbox
               (list corner (funcall turn (+ left w) top)
                     (funcall turn left (+ top h)) (funcall turn (+ left w) (+ top h))))
              (vector 'text (car corner) (cdr corner) 0 font colour string angle))))))

(defun a2ui-canvas-layout--gradient-op (node id)
  "Return (BOX . OP) filling rect NODE with the gradient ID, or signal."
  (let* ((def (or (cdr (assoc id a2ui-canvas-layout--chart-defs))
                  (a2ui-canvas-layout--chart-error node)))
         (x (a2ui-canvas-layout--num node 'x 0)) (y (a2ui-canvas-layout--num node 'y 0))
         (w (a2ui-canvas-layout--num node 'width 0)) (h (a2ui-canvas-layout--num node 'height 0)))
    (unless (eq (car def) 'gradient) (a2ui-canvas-layout--chart-error node))
    (cons (vector x y w h) (vconcat (vector 'gradient x y w h) (cdr def)))))

(defun a2ui-canvas-layout--define (node)
  "Remember NODE, a clipPath or a linearGradient, by its id."
  (let ((id (dom-attr node 'id)))
    (pcase (dom-tag node)
      ('clipPath
       (let ((rect (car (dom-children node))))
         (unless (and id (= (length (dom-children node)) 1) (eq (dom-tag rect) 'rect))
           (a2ui-canvas-layout--chart-error node))
         (push (cons id (cons 'clip (vector (a2ui-canvas-layout--num rect 'x 0)
                                            (a2ui-canvas-layout--num rect 'y 0)
                                            (a2ui-canvas-layout--num rect 'width 0)
                                            (a2ui-canvas-layout--num rect 'height 0))))
               a2ui-canvas-layout--chart-defs)))
      ('linearGradient
       (let ((stops nil))
         (dolist (stop (dom-children node))
           (unless (eq (dom-tag stop) 'stop) (a2ui-canvas-layout--chart-error node))
           (let ((offset (or (dom-attr stop 'offset) "0")))
             (push (* (string-to-number offset) (if (string-suffix-p "%" offset) 0.01 1)) stops)
             (push (or (a2ui-canvas-layout--svg-colour
                        (dom-attr stop 'stop-color) (a2ui-canvas-layout--num stop 'stop-opacity))
                       0)
                   stops)))
         (push (cons id (cons 'gradient
                              (vector (vconcat (nreverse stops))
                                      (a2ui-canvas-layout--num node 'x1 0)
                                      (a2ui-canvas-layout--num node 'y1 0)
                                      (a2ui-canvas-layout--num node 'x2 1)
                                      (a2ui-canvas-layout--num node 'y2 0))))
               a2ui-canvas-layout--chart-defs))))))

(defun a2ui-canvas-layout--shape-op (node inherit)
  "Return (BOX . OP) painting NODE, a rect, circle, line, path or text."
  (let ((stroke (a2ui-canvas-layout--paint-colour node 'stroke inherit))
        (width (a2ui-canvas-layout--stroke node)))
    (pcase (dom-tag node)
      ('rect
       (let ((fill (dom-attr node 'fill))
             (x (a2ui-canvas-layout--num node 'x 0)) (y (a2ui-canvas-layout--num node 'y 0))
             (w (a2ui-canvas-layout--num node 'width 0)) (h (a2ui-canvas-layout--num node 'height 0)))
         (cond
          ((and fill (string-match "\\`url(#\\(.*\\))\\'" fill))
           (a2ui-canvas-layout--gradient-op node (match-string 1 fill)))
          ((and (null stroke) (not (equal fill "none")))
           (cons (vector x y w h)
                 (vector 'rect x y w h (or (a2ui-canvas-layout--paint-colour node 'fill inherit) 0))))
          (t
           (cons (a2ui-canvas-layout--grow (vector x y w h) (/ width 2.0))
                 (vector 'rrect x y w h 0 (a2ui-canvas-layout--paint-colour node 'fill inherit)
                         stroke width))))))
      ('circle
       (let ((cx (a2ui-canvas-layout--num node 'cx 0)) (cy (a2ui-canvas-layout--num node 'cy 0))
             (r (a2ui-canvas-layout--num node 'r 0)))
         (cons (a2ui-canvas-layout--grow (vector (- cx r) (- cy r) (* 2 r) (* 2 r)) (/ width 2.0))
               (vector 'rrect (- cx r) (- cy r) (* 2 r) (* 2 r) r
                       (a2ui-canvas-layout--paint-colour node 'fill inherit) stroke width))))
      ('line
       (let ((x1 (a2ui-canvas-layout--num node 'x1 0)) (y1 (a2ui-canvas-layout--num node 'y1 0))
             (x2 (a2ui-canvas-layout--num node 'x2 0)) (y2 (a2ui-canvas-layout--num node 'y2 0)))
         (cons (a2ui-canvas-layout--grow
                (a2ui-canvas-layout--bbox (list (cons x1 y1) (cons x2 y2))) (/ (max width 1) 2.0))
               (vector 'line x1 y1 x2 y2 (or stroke 0) width))))
      ('path
       (pcase-let ((`(,cmds . ,points) (a2ui-canvas-layout--path-cmds node)))
         (cons (if points
                   (a2ui-canvas-layout--grow (a2ui-canvas-layout--bbox points) (/ width 2.0))
                 (vector 0 0 0 0))
               (vector 'path cmds (a2ui-canvas-layout--paint-colour node 'fill inherit)
                       stroke width))))
      ('text (a2ui-canvas-layout--text-op node inherit))
      (_ (a2ui-canvas-layout--chart-error node)))))

(defun a2ui-canvas-layout--mark-signature (node)
  "Return what NODE shares with the marks it may be painted with, or nil.
Circles of one radius and look share it, and so do rects of one
plain fill without a stroke."
  (and (consp node) (null (dom-children node))
       (pcase (dom-tag node)
         ('circle (cons 'circle (seq-remove (lambda (a) (memq (car a) '(cx cy)))
                                            (dom-attributes node))))
         ('rect (and (zerop (a2ui-canvas-layout--stroke node))
                     (not (string-prefix-p "url(" (or (dom-attr node 'fill) "")))
                     (cons 'rect (seq-remove (lambda (a) (memq (car a) '(x y width height)))
                                             (dom-attributes node))))))))

(defun a2ui-canvas-layout--marks-op (run inherit)
  "Return (BOX . OP), one `marks' op painting RUN, like nodes, with INHERIT."
  (let* ((first (car run))
         (fill (a2ui-canvas-layout--paint-colour first 'fill inherit)))
    (if (eq (dom-tag first) 'circle)
        (let* ((r (a2ui-canvas-layout--num first 'r 0))
               (stroke (a2ui-canvas-layout--paint-colour first 'stroke inherit))
               (width (a2ui-canvas-layout--stroke first))
               (points (mapcar (lambda (n) (cons (a2ui-canvas-layout--num n 'cx 0)
                                                 (a2ui-canvas-layout--num n 'cy 0)))
                               run)))
          (cons (a2ui-canvas-layout--grow (a2ui-canvas-layout--bbox points) (+ r (/ width 2.0)))
                (vector 'marks 'dot fill r
                        (vconcat (cl-loop for (x . y) in points nconc (list x y)))
                        stroke width)))
      (let ((coords nil) (box nil))
        (dolist (n run)
          (let ((b (vector (a2ui-canvas-layout--num n 'x 0) (a2ui-canvas-layout--num n 'y 0)
                           (a2ui-canvas-layout--num n 'width 0) (a2ui-canvas-layout--num n 'height 0))))
            (setq box (if box (a2ui-canvas-layout--union box b) b))
            (setq coords (nconc (nreverse (append b nil)) coords))))
        (cons box (vector 'marks 'bar fill 0 (vconcat (nreverse coords))))))))

(defun a2ui-canvas-layout--chart-walk (nodes inherit clip emit)
  "Call EMIT with BOX and OP for each op of chart NODES, siblings.
INHERIT is the plist of attributes the enclosing groups give: :fill,
:font-family, :font-size and :font-weight.  CLIP, a box or nil, is
the enclosing clip, which every box is cut to."
  (while nodes
    (let* ((node (car nodes))
           (sig (a2ui-canvas-layout--mark-signature node))
           (run (and sig (cl-loop for n in nodes
                                  while (equal (a2ui-canvas-layout--mark-signature n) sig)
                                  collect n))))
      (cond
       ((>= (length run) (max 1 a2ui-canvas-dense-marks))
        (let ((entry (a2ui-canvas-layout--marks-op run inherit)))
          (funcall emit (a2ui-canvas-layout--intersect (car entry) clip) (cdr entry)))
        (setq nodes (nthcdr (length run) nodes)))
       (t
        (pcase (and (consp node) (dom-tag node))
          ((or 'clipPath 'linearGradient) (a2ui-canvas-layout--define node))
          ('defs (dolist (d (dom-children node)) (a2ui-canvas-layout--define d)))
          ('g
           (let ((inner inherit))
             (dolist (attr '(fill font-family font-size font-weight))
               (when-let* ((v (dom-attr node attr)))
                 (setq inner (plist-put (copy-sequence inner)
                                        (intern (concat ":" (symbol-name attr)))
                                        (if (eq attr 'font-size) (string-to-number v) v)))))
             (if-let* ((ref (dom-attr node 'clip-path)))
                 (let* ((def (and (string-match "\\`url(#\\(.*\\))\\'" ref)
                                  (cdr (assoc (match-string 1 ref) a2ui-canvas-layout--chart-defs))))
                        (rect (if (eq (car def) 'clip) (cdr def)
                                (a2ui-canvas-layout--chart-error node)))
                        (box (a2ui-canvas-layout--intersect rect clip)))
                   (funcall emit box (vconcat [clip] rect))
                   (a2ui-canvas-layout--chart-walk (dom-children node) inner box emit)
                   (funcall emit box [unclip]))
               (a2ui-canvas-layout--chart-walk (dom-children node) inner clip emit))))
          (_
           (let ((entry (a2ui-canvas-layout--shape-op node inherit)))
             (funcall emit (a2ui-canvas-layout--intersect (car entry) clip) (cdr entry)))))
        (setq nodes (cdr nodes)))))))

(defun a2ui-canvas-layout-chart-ops (nodes &optional inherit)
  "Return the draw ops of chart NODES, a list of (BOX . OP) in chart pixels.
NODES are SVG nodes of a scene from `a2ui-chart-scene' or
`a2ui-chart-heatmap-scene'.  INHERIT is a plist of what the scene's
root group gives: :fill, :font-family and :font-size.  Each rect,
circle, line, path and text gives one op, but a run of at least
`a2ui-canvas-dense-marks' like circles or bars gives one `marks' op.
A group with a clip path gives a clip and an unclip around its
children's ops, and every box in it is cut to the clip.  Clip paths
and gradients give no op.  Signal `a2ui-chart-error' on a node
outside that vocabulary.  It must be called inside a layout, which
measures the text."
  (let ((a2ui-canvas-layout--chart-defs nil) (out nil))
    (a2ui-canvas-layout--chart-walk nodes inherit nil (lambda (box op) (push (cons box op) out)))
    (nreverse out)))

;;;;; Building and caching

(defun a2ui-canvas-layout--chart-theme ()
  "Return the chart theme of the current layout.
It is the theme's :chart, or else `a2ui-chart-theme' of the faces."
  (or (plist-get a2ui-canvas-layout--theme :chart) (a2ui-chart-theme)))

(defun a2ui-canvas-layout--chart-font ()
  "Return (FAMILY . PIXELS), the font of charts in the current layout."
  (let ((spec (or (plist-get a2ui-canvas-layout--fonts :prose) '("Sans" normal normal 13))))
    (cons (nth 0 spec) (max 6 (round (* 0.85 (nth 3 spec)))))))

(defun a2ui-canvas-layout--number-prop (c prop surface scope)
  "Return C's PROP on SURFACE in SCOPE when it is a number, else nil."
  (let ((v (a2ui-resolve-prop c prop surface scope)))
    (and (numberp v) v)))

(defun a2ui-canvas-layout--clamp (lo hi n)
  "Return N, at least LO and at most HI."
  (max lo (min hi n)))

(defun a2ui-canvas-layout--title (c surface scope)
  "Return C's title prop on SURFACE in SCOPE as a string, or nil when empty."
  (let ((v (a2ui-resolve-prop c "title" surface scope)))
    (and v (not (equal v "")) (a2ui-stringify v))))

(defun a2ui-canvas-layout--message (c scope message role)
  "Return a Text node for C in SCOPE showing MESSAGE in the colour of ROLE."
  (a2ui-canvas-layout--text-node "Text" c scope message (a2ui-canvas-layout--font) role))

(defun a2ui-canvas-layout--same-input-p (a b)
  "Return non-nil when chart inputs A and B draw the same.
Their first two elements are JSON; the rest are compared with `equal'."
  (and (a2ui-json-equal (car a) (car b))
       (a2ui-json-equal (cadr a) (cadr b))
       (equal (cddr a) (cddr b))))

(defun a2ui-canvas-layout--cached (node input build)
  "Return BUILD's result for INPUT, cached for NODE's surface and key.
BUILD is called with no arguments when INPUT differs from the input
of the last result cached for NODE."
  (let* ((surface (a2ui-canvas-layout--prop node :surface))
         (table (or (gethash surface a2ui-canvas-layout--scenes)
                    (puthash surface (make-hash-table :test 'equal) a2ui-canvas-layout--scenes)))
         (key (cons (a2ui-canvas-node-type node) (a2ui-canvas-node-key node)))
         (entry (gethash key table)))
    (if (and entry (a2ui-canvas-layout--same-input-p (car entry) input))
        (cdr entry)
      (let ((result (condition-case err (funcall build)
                      (a2ui-chart-error (list :error (cadr err))))))
        (puthash key (cons (append (list (a2ui-json-copy (car input)) (a2ui-json-copy (cadr input)))
                                   (cddr input))
                           result)
                 table)
        result))))

(defun a2ui-canvas-layout--build-chart (c surface scope)
  "Return the node of Chart C on SURFACE in SCOPE.
A Chart that cannot be drawn yet is a Text node saying why."
  (let* ((spec (gethash "spec" c))
         (data (a2ui-resolve-prop c "data" surface scope))
         (values (and (hash-table-p spec) (a2ui-chart--get (a2ui-chart--get spec "data") "values")))
         (title (a2ui-canvas-layout--title c surface scope)))
    (cond
     ((not (hash-table-p spec)) (a2ui-canvas-layout--message c scope "Chart needs a spec" :error))
     ((and data (not (vectorp data)))
      (a2ui-canvas-layout--message c scope "Chart data must be an array of row objects" :error))
     ((and (null data) (not (vectorp values)))
      (a2ui-canvas-layout--message c scope "Waiting for data…" :shadow))
     (t
      (a2ui-canvas-layout--node
       "Chart" c scope :surface surface :spec spec :data data :title title :label (or title "")
       :width (or (a2ui-canvas-layout--number-prop c "width" surface scope)
                  (and (numberp (gethash "width" spec)) (gethash "width" spec)))
       :height (or (a2ui-canvas-layout--number-prop c "height" surface scope)
                   (and (numberp (gethash "height" spec)) (gethash "height" spec))))))))

(defun a2ui-canvas-layout--heatmap-labels (c prop surface scope)
  "Return Heatmap C's PROP on SURFACE in SCOPE as a vector of strings, or nil."
  (let ((v (a2ui-resolve-prop c prop surface scope)))
    (and (vectorp v)
         (vconcat (mapcar (lambda (x) (if (stringp x) x (a2ui-chart--string x))) v)))))

(defun a2ui-canvas-layout--build-heatmap (c surface scope)
  "Return the node of Heatmap C on SURFACE in SCOPE."
  (let ((values (a2ui-resolve-prop c "values" surface scope))
        (title (a2ui-canvas-layout--title c surface scope)))
    (if (null values)
        (a2ui-canvas-layout--message c scope "Waiting for data…" :shadow)
      (a2ui-canvas-layout--node
       "Heatmap" c scope :surface surface :values values :title title :label (or title "")
       :columns (a2ui-canvas-layout--heatmap-labels c "columns" surface scope)
       :rows (a2ui-canvas-layout--heatmap-labels c "rows" surface scope)
       :min (a2ui-canvas-layout--number-prop c "min" surface scope)
       :max (a2ui-canvas-layout--number-prop c "max" surface scope)
       :width (a2ui-canvas-layout--number-prop c "width" surface scope)
       :height (a2ui-canvas-layout--number-prop c "height" surface scope)))))

(defun a2ui-canvas-layout--diagram-args ()
  "Return dot's theme arguments for the current layout."
  (let ((spec (or (plist-get a2ui-canvas-layout--fonts :prose) '("Sans" normal normal 13))))
    (a2ui-diagram-theme-args (a2ui-canvas-layout--chart-theme) (nth 0 spec) (* 0.75 (nth 3 spec)))))

(defun a2ui-canvas-layout--build-diagram (c surface scope)
  "Return the node of Diagram C on SURFACE in SCOPE.
A Diagram whose drawing is not cached yet asks `dot' for it, and
calls `a2ui-canvas-layout-redraw-function' when it is drawn."
  (let* ((value (a2ui-resolve-prop c "source" surface scope))
         (source (and value (a2ui-stringify value)))
         (problems (a2ui-diagram-validate source (gethash "language" c))))
    (cond
     ((or (null source) (string-empty-p source))
      (a2ui-canvas-layout--message c scope "Waiting for the diagram source…" :shadow))
     (problems (a2ui-canvas-layout--message c scope (mapconcat #'cdr problems "\n") :error))
     (t
      (let* ((redraw a2ui-canvas-layout-redraw-function)
             (entry (a2ui-diagram-get source (a2ui-canvas-layout--diagram-args) surface
                                      (and redraw (lambda () (funcall redraw))))))
        (cond
         ((plist-get entry :error) (a2ui-canvas-layout--message c scope (plist-get entry :shown) :error))
         ((null entry) (a2ui-canvas-layout--message c scope "Drawing diagram…" :shadow))
         (t (a2ui-canvas-layout--node
             "Diagram" c scope :surface surface :entry entry :label ""
             :width (a2ui-canvas-layout--number-prop c "width" surface scope)))))))))

;;;;; Placing

(defun a2ui-canvas-layout--chart-size (node w)
  "Return (WIDTH . HEIGHT) of Chart or Heatmap NODE given W pixels."
  (let* ((width (a2ui-canvas-layout--prop node :width))
         (height (a2ui-canvas-layout--prop node :height))
         (cw (max 1 (min w (a2ui-canvas-layout--clamp 100 2000 (or width w))))))
    (cons (round cw)
          (round (a2ui-canvas-layout--clamp
                  80 1500 (or height (a2ui-canvas-layout--clamp 160 400 (/ cw 2.0))))))))

(defun a2ui-canvas-layout--become-message (node message)
  "Turn NODE into a Text node showing MESSAGE as an error."
  (setf (a2ui-canvas-node-type node) "Text"
        (a2ui-canvas-node-props node)
        (list :string message :font (a2ui-canvas-layout--font) :colour :error)))

(defun a2ui-canvas-layout--place-chart (node x y w)
  "Lay out Chart NODE at X Y in width W; return its height.
NODE gets the :scene and the :chart-ops it shows, from the cache when
its input is unchanged.  A chart that cannot be drawn becomes a Text
node with the error."
  (pcase-let* ((`(,cw . ,ch) (a2ui-canvas-layout--chart-size node w))
               (`(,family . ,fs) (a2ui-canvas-layout--chart-font))
               (theme (a2ui-canvas-layout--chart-theme))
               (spec (a2ui-canvas-layout--prop node :spec))
               (data (a2ui-canvas-layout--prop node :data))
               (title (a2ui-canvas-layout--prop node :title))
               (result
                (a2ui-canvas-layout--cached
                 node (list spec data cw ch fs family title theme)
                 (lambda ()
                   (if-let* ((problems (a2ui-chart-validate-data spec data)))
                       (list :error (car problems))
                     (let ((scene (a2ui-chart-scene spec data cw ch theme
                                                    :title title :font-size fs :font-family family)))
                       (list :scene scene
                             :ops (a2ui-canvas-layout-chart-ops
                                   (plist-get scene :nodes)
                                   (list :fill (plist-get scene :fg) :font-family family
                                         :font-size fs)))))))))
    (if (plist-get result :error)
        (progn (a2ui-canvas-layout--become-message node (plist-get result :error))
               (a2ui-canvas-layout--place node x y w))
      (a2ui-canvas-layout--set node :scene (plist-get result :scene))
      (a2ui-canvas-layout--set node :chart-ops (plist-get result :ops))
      (a2ui-canvas-layout--set node :box-width cw)
      ch)))

(defun a2ui-canvas-layout--place-heatmap (node x y w)
  "Lay out Heatmap NODE at X Y in width W; return its height.
Its cells are one `image' op of a module buffer, painted by
`a2ui-chart-heatmap-paint', inside the ops of its frame."
  (pcase-let* ((`(,cw . ,ch) (a2ui-canvas-layout--chart-size node w))
               (`(,family . ,fs) (a2ui-canvas-layout--chart-font))
               (theme (a2ui-canvas-layout--chart-theme))
               (values (a2ui-canvas-layout--prop node :values))
               (columns (a2ui-canvas-layout--prop node :columns))
               (rows (a2ui-canvas-layout--prop node :rows))
               (lo (a2ui-canvas-layout--prop node :min))
               (hi (a2ui-canvas-layout--prop node :max))
               (title (a2ui-canvas-layout--prop node :title))
               (result
                (a2ui-canvas-layout--cached
                 node (list values nil columns rows cw ch fs family title theme lo hi)
                 (lambda ()
                   (cond
                    ((a2ui-chart-heatmap-validate values)
                     (list :error (car (a2ui-chart-heatmap-validate values))))
                    ((cl-every (lambda (row) (and (vectorp row) (zerop (length row)))) values)
                     (list :error "No data to draw"))
                    (t
                     (let* ((scene (a2ui-chart-heatmap-scene
                                    values cw ch theme :title title :font-size fs :font-family family
                                    :columns columns :rows rows :min lo :max hi :canvas t))
                            (canvas (plist-get scene :canvas))
                            (rw (max 1 (- (nth 2 canvas) (nth 0 canvas))))
                            (rh (max 1 (- (nth 3 canvas) (nth 1 canvas))))
                            (raster (a2ui-raster-create rw rh)))
                       (a2ui-chart-heatmap-paint (plist-put (copy-sequence scene) :mark-nodes nil)
                                                 raster)
                       (list :scene scene
                             :ops (cons (cons (vector (nth 0 canvas) (nth 1 canvas) rw rh)
                                              (vector 'image (nth 0 canvas) (nth 1 canvas) rw rh
                                                      (funcall a2ui-canvas-layout-raster-function raster)
                                                      0))
                                        (a2ui-canvas-layout-chart-ops
                                         (append (plist-get scene :mark-nodes)
                                                 (plist-get scene :frame-nodes))
                                         (list :fill (plist-get scene :fg) :font-family family
                                               :font-size fs)))))))))))
    (if (plist-get result :error)
        (progn (a2ui-canvas-layout--become-message node (plist-get result :error))
               (when (equal (plist-get result :error) "No data to draw")
                 (a2ui-canvas-layout--set node :colour :shadow))
               (a2ui-canvas-layout--place node x y w))
      (a2ui-canvas-layout--set node :scene (plist-get result :scene))
      (a2ui-canvas-layout--set node :chart-ops (plist-get result :ops))
      (a2ui-canvas-layout--set node :box-width cw)
      ch)))

(defun a2ui-canvas-layout--place-diagram (node w)
  "Lay out Diagram NODE in width W; return its height.
NODE gets :spots, its node areas scaled to its box, and either an
:svg-handle for an `svg' op or a :native image spec."
  (let* ((entry (a2ui-canvas-layout--prop node :entry))
         (ew (max 1 (plist-get entry :width)))
         (eh (max 1 (plist-get entry :height)))
         (prop (a2ui-canvas-layout--prop node :width))
         (dw (max 1 (round (min w (if prop (a2ui-canvas-layout--clamp 50 2000 prop)
                                     (* ew (/ 4.0 3)))))))
         (dh (max 1 (round (* dw (/ (float eh) ew)))))
         (k (/ (float dw) ew))
         (spots (vconcat (mapcar (lambda (area)
                                   (list :shape (a2ui-diagram-scale-shape (plist-get area :shape) k)
                                         :area area))
                                 (plist-get entry :areas))))
         (svg (a2ui-diagram-svg entry dw dh))
         (handle (funcall a2ui-canvas-layout-svg-function svg)))
    (a2ui-canvas-layout--set node :spots spots)
    (a2ui-canvas-layout--set node :box-width dw)
    (a2ui-canvas-layout--set node :native-height dh)
    (if handle
        (a2ui-canvas-layout--set node :svg-handle handle)
      (a2ui-canvas-layout--set
       node :native
       (list 'image :type 'svg :data svg :scale 1 :ascent 'center
             :map (mapcar (lambda (spot)
                            (list (plist-get spot :shape) 'a2ui-canvas-area
                                  (list 'pointer 'hand
                                        'help-echo (plist-get (plist-get spot :area) :title))))
                          spots))))
    dh))

(defun a2ui-canvas-layout--emit-chart (node emit)
  "Call EMIT for the ops of Chart or Heatmap NODE, inside a translate.
The translate and untranslate have the box around all the ops, so a
strip that holds one of the ops holds both."
  (let* ((box (a2ui-canvas-node-box node))
         (x (aref box 0)) (y (aref box 1))
         (ops (mapcar (lambda (entry)
                        (cons (a2ui-canvas-layout--offset (car entry) x y) (cdr entry)))
                      (a2ui-canvas-layout--prop node :chart-ops)))
         (outer (seq-reduce (lambda (acc entry) (a2ui-canvas-layout--union acc (car entry)))
                            ops box)))
    (funcall emit outer (vector 'translate x y))
    (pcase-dolist (`(,b . ,op) ops) (funcall emit b op))
    (funcall emit outer [untranslate])))

;;;;; Data under the pointer and the focus

(defun a2ui-canvas-layout-chart-p (node)
  "Return non-nil when NODE is a Chart, Heatmap or Diagram that shows data."
  (and node (member (a2ui-canvas-node-type node) '("Chart" "Heatmap" "Diagram")) t))

(defun a2ui-canvas-layout-datum-count (node)
  "Return how many data chart-like NODE shows: hotspots, cells or nodes."
  (pcase (a2ui-canvas-node-type node)
    ("Chart" (length (plist-get (a2ui-canvas-layout--prop node :scene) :hotspots)))
    ("Heatmap" (let ((size (a2ui-chart-heatmap-size (a2ui-canvas-layout--prop node :scene))))
                 (* (car size) (cdr size))))
    ("Diagram" (length (a2ui-canvas-layout--prop node :spots)))
    (_ 0)))

(defun a2ui-canvas-layout-datum-at (node x y)
  "Return the index of the datum of chart-like NODE at X Y, or nil.
X and Y are surface pixels.  The test is `a2ui-chart-hit' on the
Chart's hotspots, `a2ui-chart-heatmap-hit' on the Heatmap's cells, or
`a2ui-chart-hit' on the Diagram's node areas, at X and Y less the
corner of NODE's box."
  (let* ((box (a2ui-canvas-node-box node))
         (cx (- x (aref box 0))) (cy (- y (aref box 1)))
         (scene (a2ui-canvas-layout--prop node :scene)))
    (pcase (a2ui-canvas-node-type node)
      ("Chart" (a2ui-chart-hit (plist-get scene :hotspots) cx cy))
      ("Heatmap" (a2ui-chart-heatmap-hit scene cx cy))
      ("Diagram" (a2ui-chart-hit (a2ui-canvas-layout--prop node :spots) cx cy)))))

(defun a2ui-canvas-layout-datum-ring (node index colour)
  "Return (BOX . OP) outlining datum INDEX of chart-like NODE in COLOUR, or nil.
The box and op are in surface pixels, 2 pixels wide."
  (let* ((box (a2ui-canvas-node-box node))
         (ox (aref box 0)) (oy (aref box 1))
         (scene (a2ui-canvas-layout--prop node :scene))
         (shape (pcase (a2ui-canvas-node-type node)
                  ("Chart" (plist-get (nth index (plist-get scene :hotspots)) :shape))
                  ("Heatmap" (plist-get (a2ui-chart--heat-spot scene index) :shape))
                  ("Diagram" (let ((spots (a2ui-canvas-layout--prop node :spots)))
                               (and (< -1 index (length spots))
                                    (plist-get (aref spots index) :shape)))))))
    (pcase shape
      (`(rect (,x0 . ,y0) . (,x1 . ,y1))
       (let ((b (vector (+ ox x0 -1) (+ oy y0 -1) (+ 2 (- x1 x0)) (+ 2 (- y1 y0)))))
         (cons (a2ui-canvas-layout--grow b 1)
               (vector 'rrect (aref b 0) (aref b 1) (aref b 2) (aref b 3) 0 nil colour 2))))
      (`(circle (,cx . ,cy) . ,r)
       (cons (a2ui-canvas-layout--grow (vector (+ ox cx (- r)) (+ oy cy (- r)) (* 2 r) (* 2 r)) 1)
             (vector 'rrect (+ ox cx (- r)) (+ oy cy (- r)) (* 2 r) (* 2 r) r nil colour 2)))
      (`(poly . ,coords)
       (let ((points (cl-loop for (x y) on (append coords nil) by #'cddr
                              collect (cons (+ ox x) (+ oy y)))))
         (when points
           (cons (a2ui-canvas-layout--grow (a2ui-canvas-layout--bbox points) 1)
                 (vector 'path
                         (vconcat (cl-loop for p in points for first = t then nil
                                           nconc (list (if first 'M 'L) (car p) (cdr p)))
                                  [Z])
                         nil colour 2))))))))

;;;; Entry point

(defun a2ui-canvas-layout--modal (surface modal width height)
  "Return the card of open MODAL on SURFACE, laid out, and the new height.
The surface under it is WIDTH by HEIGHT.  The value is (NODE . H):
NODE is a ModalCard node whose children are the content and the
close button, centred on a surface H high.  H is HEIGHT, or more
when the card needs it.  MODAL is as for `a2ui-canvas-layout-surface'."
  (let* ((margin (a2ui-canvas-layout--metric :margin))
         (pad (a2ui-canvas-layout--metric :modal-padding))
         (inset 8)
         (font (a2ui-canvas-layout--font))
         (cs (+ (a2ui-canvas-layout--line-height font) 4))
         (cw (max 1 (min (- width (* 2 margin)) (a2ui-canvas-layout--metric :modal-width))))
         (key (plist-get modal :key))
         (component (a2ui-surface-component surface (plist-get modal :id)))
         (content (a2ui-canvas-layout--build surface (plist-get modal :content)
                                             (plist-get modal :scope)))
         (ch (if content (a2ui-canvas-layout--place content 0 0 (max 1 (- cw (* 2 pad)))) 0))
         (card-h (+ inset cs inset ch pad))
         (total (max height (+ card-h (* 2 margin))))
         (cx (/ (- width cw) 2))
         (cy (/ (- total card-h) 2))
         (close (a2ui-canvas-node--make
                 :type "ModalClose" :id (plist-get modal :id) :key (concat key "/close")
                 :component component :scope (plist-get modal :scope)
                 :box (vector (- (+ cx cw) inset cs) (+ cy inset) cs cs)
                 :props (list :label "✕" :font font :command '(close))))
         (card (a2ui-canvas-node--make
                :type "ModalCard" :id (plist-get modal :id) :key (concat key "/card")
                :component component :scope (plist-get modal :scope)
                :box (vector cx cy cw card-h)
                :props (list :scrim (vector 0 0 width total)))))
    (when content
      (a2ui-canvas-layout--shift content (+ cx pad) (+ cy inset cs inset)))
    (setf (a2ui-canvas-node-children card) (delq nil (list content close)))
    (cons card total)))

(defun a2ui-canvas-layout--interactive (root)
  "Return the (KEY TYPE BOX) entries under ROOT, in document order."
  (let (out)
    (a2ui-canvas-layout-walk
     root (lambda (n) (dolist (entry (a2ui-canvas-layout-node-interactive n))
                        (push entry out))))
    (nreverse out)))

(cl-defun a2ui-canvas-layout-surface (surface width &key measure theme fonts local images modal)
  "Lay out SURFACE at WIDTH logical pixels and return its draw list.
The width is at most `a2ui-canvas-max-width'.  MEASURE is the
measurer, called as (MEASURE TEXT FONT WIDTH) for [W H BASELINE
LINES]; it defaults to the module's, through a cache.  THEME is a
plist of ARGB colours (see `a2ui-canvas-layout-default-theme', the
default).  FONTS is a plist with :prose and :code font specs (see
`a2ui-canvas-layout-face-spec'); it defaults to
`a2ui-canvas-layout-default-fonts'.

LOCAL, when non-nil, gives view state, such as the selected tab: it
is called as (LOCAL KEY DEFAULT).  IMAGES, when non-nil, says what an
Image shows: it is called with the image's URL and returns (image
HANDLE W H) for a decoded picture W by H pixels, `loading', `ask'
for a link and a button that fetches it, or nil for a link only.
Without it, an Image is a link.  MODAL, when non-nil, is the open
Modal, a plist with :key (the key of its Modal component), :id (that
component's id), :content (the id of its content) and :scope.  The
Modal's card is drawn centred over a scrim that covers the surface.

The result is a plist:

  :width W :height H  the size of the surface
  :root NODE          the root `a2ui-canvas-node', or nil when the
                      surface has no root component yet
  :ops OPS            a vector of (BOX . OP); BOX is [X Y W H] and
                      bounds what OP paints
  :interactive LIST   (KEY TYPE BOX) for each interactive component,
                      or each part with a :focus type, in document
                      order, for focus and hit testing; while a
                      Modal is open, only those of its card
  :modal NODE         the ModalCard node of the open Modal, or nil
  :slots LIST         (Y H SPEC X) for each native image that takes a
                      buffer line of its own, by Y: a Diagram the
                      module cannot paint, whose image SPEC is H high
                      and starts X pixels from the left.  While a
                      Modal is open, there are none, so that no
                      native line cuts through its card

A measurer that takes four arguments also gets the spans of rich
text, as (MEASURE TEXT FONT WIDTH SPANS)."
  (let* ((a2ui-canvas-layout--measure (or measure #'a2ui-canvas-layout-module-measure))
         (a2ui-canvas-layout--rich (let ((arity (func-arity a2ui-canvas-layout--measure)))
                                     (or (eq (cdr arity) 'many) (>= (cdr arity) 4))))
         (a2ui-canvas-layout--theme (or theme a2ui-canvas-layout-default-theme))
         (a2ui-canvas-layout--fonts (or fonts (a2ui-canvas-layout-default-fonts)))
         (a2ui-canvas-layout--local local)
         (a2ui-canvas-layout--images images)
         (width (max 1 (min width a2ui-canvas-max-width)))
         (a2ui-canvas-layout--compact (and (plist-get theme :style) (< width 560)))
         (a2ui-canvas-layout--metrics
          (append (when a2ui-canvas-layout--compact
                    '(:margin 12 :table-gap 9 :spark-step 5 :row-gap 9
                      :button-padding-x 9 :bar-width 126))
                  (plist-get theme :metrics)))
         (margin (a2ui-canvas-layout--metric :margin))
         (root (a2ui-canvas-layout--build surface "root" nil))
         (height (if root
                     (+ (* 2 margin)
                        (a2ui-canvas-layout--place root margin margin (max 1 (- width (* 2 margin)))))
                   0))
         (card (and root modal
                    (let ((placed (a2ui-canvas-layout--modal surface modal width height)))
                      (setq height (cdr placed))
                      (car placed))))
         ops slots)
    (when root
      (a2ui-canvas-layout--emit-node root (lambda (box op) (push (cons box op) ops)))
      (when card
        (a2ui-canvas-layout--emit-node card (lambda (box op) (push (cons box op) ops))))
      (unless card
        (a2ui-canvas-layout-walk
         root (lambda (n)
                (when-let* ((spec (a2ui-canvas-layout--prop n :native)))
                  (let ((box (a2ui-canvas-node-box n)))
                    (push (list (aref box 1) (a2ui-canvas-layout--prop n :native-height)
                                spec (aref box 0))
                          slots)))))))
    (list :width width :height height :root root :modal card
          :ops (vconcat (nreverse ops))
          :interactive (and root (a2ui-canvas-layout--interactive (or card root)))
          :slots (sort (nreverse slots) (lambda (a b) (< (car a) (car b)))))))

(provide 'a2ui-canvas-layout)
;;; a2ui-canvas-layout.el ends here
