;;; a2ui-raster.el --- Pixel buffers drawn in Lisp -*- lexical-binding: t; -*-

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

;; A raster is a WIDTH by HEIGHT grid of pixels held in a vector of
;; fixnums, row by row from the top left, each pixel an opaque ARGB
;; colour #xFFRRGGBB.  That vector is what an Emacs 32 canvas image
;; takes as its `:data' (docs/design/canvas.md).  This library only
;; draws into it: nothing here touches buffers, frames or canvases,
;; and it runs on Emacs 29 and later.
;;
;; - `a2ui-raster-create' makes a raster and `a2ui-raster-clear' fills
;;   it with one colour.
;; - `a2ui-raster-colour' turns a hex colour, with an opacity over a
;;   background, into an opaque pixel value.  Drawing never blends:
;;   mix translucent colours with the background once, here.
;; - `a2ui-raster-fill-rect', `a2ui-raster-hline', `a2ui-raster-vline',
;;   `a2ui-raster-line', `a2ui-raster-polyline', `a2ui-raster-disc',
;;   `a2ui-raster-ring' and `a2ui-raster-polygon' draw.
;; - `a2ui-raster-save-region' and `a2ui-raster-restore-region' keep
;;   and put back a rectangle of pixels, to undo a focus ring.
;; - `a2ui-raster-discs' draws many discs or rings of one size, and
;;   `a2ui-raster-cells' fills an area with a grid of coloured cells,
;;   as a heatmap is drawn.
;; - `a2ui-raster-to-ppm' encodes a raster as a binary PPM image.
;;
;; Every primitive clips to the raster: drawing partly or wholly
;; outside it is not an error.  Coordinates may be integers or floats,
;; read as follows.
;;
;; - A point names a pixel: (X, Y) is the pixel whose top left corner
;;   is at (floor X, floor Y).  Lines, polylines, discs, rings, hlines
;;   and vlines are drawn through points.
;; - A rectangle or polygon is an area: it covers the pixels whose
;;   centres are inside it.  A rectangle from 0 to 8 covers pixels 0
;;   to 7, as in SVG.
;;
;; The native module.  module/a2ui-raster-module.c is a dynamic module
;; with the same primitives in C, pixel for pixel.  It is optional:
;; `a2ui-raster-module-compile' builds it with the user's C compiler
;; and loads it, and `a2ui-raster-module-auto-load' loads it in later
;; sessions.  A raster attached to a target with `a2ui-raster-attach'
;; draws through the module into the target instead of its vector.
;; The target is an Emacs 32 canvas image spec, whose own pixel buffer
;; the module writes (so the canvas is refreshed without reloading
;; :data), or a buffer from `a2ui-raster-module-buffer', which tests
;; and benchmarks use on any Emacs.  Without the module, before Emacs
;; 32, or for a raster never attached, everything is drawn in Lisp, as
;; before.

;;; Code:

(require 'cl-lib)

(defgroup a2ui-raster nil
  "Pixel buffers for a2ui's canvas images."
  :group 'a2ui
  :prefix "a2ui-raster-")

(cl-defstruct (a2ui-raster
               (:constructor a2ui-raster--make (width height pixels))
               (:copier nil))
  "A WIDTH by HEIGHT grid of opaque ARGB pixels, in the vector PIXELS.
TARGET, when non-nil, is where the native module draws instead; see
`a2ui-raster-attach'.  PIXELS is then out of date until
`a2ui-raster-sync' or `a2ui-raster-detach'."
  (width 0 :read-only t :type integer)
  (height 0 :read-only t :type integer)
  (pixels nil :read-only t :type vector)
  (target nil))

;; Defined by module/a2ui-raster-module.c, once it is loaded.
(declare-function a2ui-raster-module-version nil ())
(declare-function a2ui-raster-module-canvas-supported nil ())
(declare-function a2ui-raster-module-buffer nil (width height))
(declare-function a2ui-raster-module-size nil (target))
(declare-function a2ui-raster-module-read nil (target vector))
(declare-function a2ui-raster-module-write nil (target vector))
(declare-function a2ui-raster-module-copy nil (from to))
(declare-function a2ui-raster-module-clear nil (target colour))
(declare-function a2ui-raster-module-fill nil (target x0 y0 x1 y1 colour))
(declare-function a2ui-raster-module-line nil (target x0 y0 x1 y1 colour size))
(declare-function a2ui-raster-module-polyline nil (target points colour size))
(declare-function a2ui-raster-module-stamp nil (target x y radius colour thickness))
(declare-function a2ui-raster-module-stamps nil (target points radius colour thickness))
(declare-function a2ui-raster-module-polygon nil (target points colour))
(declare-function a2ui-raster-module-cells nil (target x y width height columns colours))
(declare-function a2ui-raster-module-save nil (target x y width height))
(declare-function a2ui-raster-module-restore nil (target saved x y width height))
(declare-function a2ui-raster-module-saved-pixels nil (saved))

(defun a2ui-raster-create (width height &optional colour)
  "Return a new WIDTH by HEIGHT raster filled with COLOUR.
COLOUR is a pixel value, by default opaque black."
  (unless (and (natnump width) (natnump height))
    (signal 'wrong-type-argument (list 'natnump (if (natnump width) height width))))
  (a2ui-raster--make width height (make-vector (* width height) (or colour #xFF000000))))

(defun a2ui-raster-clear (raster colour)
  "Fill RASTER with COLOUR, a pixel value, and return RASTER."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-clear target colour)
      (fillarray (a2ui-raster-pixels raster) colour)))
  raster)

;;;; Colours

(defun a2ui-raster--rgb (colour)
  "Return COLOUR as a list of 8-bit red, green and blue.
COLOUR is a colour string or a pixel value."
  (cond ((integerp colour)
         (list (logand (ash colour -16) 255) (logand (ash colour -8) 255) (logand colour 255)))
        ((and (stringp colour) (color-values-from-color-spec colour))
         (mapcar (lambda (v) (round v 257)) (color-values-from-color-spec colour)))
        (t (error "Not a hex colour: %S" colour))))

(defun a2ui-raster-colour (colour &optional opacity background)
  "Return COLOUR as an opaque pixel value #xFFRRGGBB.
COLOUR is a hex string such as \"#rrggbb\" or \"#rgb\", or a pixel
value.  With OPACITY, a number from 0 to 1, COLOUR is mixed with
BACKGROUND, a colour of the same kinds, by default black: the result
is what COLOUR at OPACITY looks like drawn over BACKGROUND."
  (let* ((part (if opacity (min 1.0 (max 0.0 (float opacity))) 1.0))
         (fg (a2ui-raster--rgb colour))
         (rgb (if (= part 1.0)
                  fg
                (cl-mapcar (lambda (f b) (round (+ (* part f) (* (- 1 part) b))))
                           fg (a2ui-raster--rgb (or background #xFF000000))))))
    (logior #xFF000000 (ash (nth 0 rgb) 16) (ash (nth 1 rgb) 8) (nth 2 rgb))))

;;;; Spans

(defsubst a2ui-raster--span (pixels width height x0 x1 y colour)
  "Fill pixels X0 to X1 of row Y in PIXELS, clipped to WIDTH by HEIGHT.
X0, X1 and Y are integers, and X0 is not more than X1."
  (when (and (< -1 y height) (< x0 width) (>= x1 0))
    (let ((row (* y width)))
      (cl-loop for i from (+ row (max x0 0)) to (+ row (min x1 (1- width)))
               do (aset pixels i colour)))))

(defun a2ui-raster-hline (raster x0 x1 y colour)
  "Draw a horizontal line in RASTER from point (X0, Y) to (X1, Y) in COLOUR.
Both ends are drawn, in either order."
  (let ((x0 (floor x0)) (x1 (floor x1)) (y (floor y))
        (target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-fill target (min x0 x1) y (max x0 x1) y colour)
      (a2ui-raster--span (a2ui-raster-pixels raster) (a2ui-raster-width raster)
                         (a2ui-raster-height raster)
                         (min x0 x1) (max x0 x1) y colour))))

(defun a2ui-raster-vline (raster x y0 y1 colour)
  "Draw a vertical line in RASTER from point (X, Y0) to (X, Y1) in COLOUR.
Both ends are drawn, in either order."
  (let ((pixels (a2ui-raster-pixels raster))
        (width (a2ui-raster-width raster))
        (x (floor x))
        (y0 (floor y0)) (y1 (floor y1))
        (target (a2ui-raster-target raster)))
    (cond
     (target (a2ui-raster-module-fill target x (min y0 y1) x (max y0 y1) colour))
     ((< -1 x width)
      (cl-loop for y from (max (min y0 y1) 0) to (min (max y0 y1) (1- (a2ui-raster-height raster)))
               do (aset pixels (+ x (* y width)) colour))))))

(defun a2ui-raster--first-pixel (edge)
  "Return the first pixel whose centre is not left of EDGE."
  (if (integerp edge) edge (ceiling (- edge 0.5))))

(defun a2ui-raster-fill-rect (raster x y width height colour)
  "Fill the area of RASTER from (X, Y), WIDTH wide and HEIGHT high, with COLOUR.
The area covers the pixels whose centres are inside it."
  (let ((pixels (a2ui-raster-pixels raster))
        (w (a2ui-raster-width raster))
        (h (a2ui-raster-height raster))
        (x0 (a2ui-raster--first-pixel x))
        (x1 (1- (a2ui-raster--first-pixel (+ x width))))
        (y0 (a2ui-raster--first-pixel y))
        (y1 (1- (a2ui-raster--first-pixel (+ y height))))
        (target (a2ui-raster-target raster)))
    (cond (target (a2ui-raster-module-fill target x0 y0 x1 y1 colour))
          ((<= x0 x1)
           (cl-loop for row from (max y0 0) to (min y1 (1- h))
                    do (a2ui-raster--span pixels w h x0 x1 row colour))))))

;;;; Lines

(defun a2ui-raster--brush (width)
  "Return the offset of the first pixel of a square brush WIDTH wide."
  (- (/ width 2)))

(defun a2ui-raster-line (raster x0 y0 x1 y1 colour &optional width)
  "Draw a line in RASTER from point (X0, Y0) to (X1, Y1) in COLOUR.
WIDTH, by default 1, is rounded to a whole number of pixels: each
pixel of the line is then the top left of a WIDTH by WIDTH square,
moved up and left by half of WIDTH, rounded down.  Both ends are
drawn.  Only the part of the line near RASTER is visited, so long
lines that leave it cost no more than short ones."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-line target (floor x0) (floor y0) (floor x1) (floor y1) colour
                                 (max 1 (round (or width 1))))
      (a2ui-raster--line raster x0 y0 x1 y1 colour width))))

(defun a2ui-raster--line (raster x0 y0 x1 y1 colour width)
  "Draw the line of `a2ui-raster-line' into RASTER's vector.
X0, Y0, X1, Y1, COLOUR and WIDTH are as for that function."
  (let* ((pixels (a2ui-raster-pixels raster))
         (w (a2ui-raster-width raster))
         (h (a2ui-raster-height raster))
         (size (max 1 (round (or width 1))))
         (lo (a2ui-raster--brush size))
         (hi (+ lo size -1))
         (x0 (floor x0)) (y0 (floor y0)) (x1 (floor x1)) (y1 (floor y1))
         (xmajor (>= (abs (- x1 x0)) (abs (- y1 y0))))
         ;; Walk along the major axis U, from U0 to U1, while the minor
         ;; axis V moves from V0 to V1.
         (u0 (if xmajor x0 y0)) (u1 (if xmajor x1 y1))
         (v0 (if xmajor y0 x0)) (v1 (if xmajor y1 x1))
         (su (if (< u1 u0) -1 1)) (sv (if (< v1 v0) -1 1))
         (du (abs (- u1 u0))) (dv (abs (- v1 v0)))
         (ulimit (if xmajor w h))
         ;; Step I draws pixel U = U0 + SU*I, V = V0 + SV*Q with Q the
         ;; rounding of I*DV/DU, half rounding away from the start.
         ;; Only steps whose brush can reach the raster are walked.
         (ifrom (max 0 (if (> su 0) (- (- hi) u0) (- u0 (- ulimit 1 lo)))))
         (ito (min du (if (> su 0) (- (- ulimit 1 lo) u0) (- u0 (- hi))))))
    (when (<= ifrom ito)
      (let* ((twice (* 2 (max du 1)))
             (num (+ (* 2 ifrom dv) (max du 1)))
             (q (/ num twice))
             (rem (% num twice)))
        (cl-loop for i from ifrom to ito
                 do (let ((u (+ u0 (* su i)))
                          (v (+ v0 (* sv q))))
                      (if (= size 1)
                          (if xmajor
                              (when (< -1 v h) (aset pixels (+ u (* v w)) colour))
                            (when (< -1 v w) (aset pixels (+ v (* u w)) colour)))
                        (let ((x (if xmajor u v)) (y (if xmajor v u)))
                          (cl-loop for row from (+ y lo) to (+ y hi)
                                   do (a2ui-raster--span pixels w h (+ x lo) (+ x hi) row colour)))))
                    (setq rem (+ rem (* 2 dv)))
                    (when (>= rem twice)
                      (setq rem (- rem twice) q (1+ q))))))))

(defun a2ui-raster-polyline (raster points colour &optional width)
  "Draw lines in RASTER through POINTS in COLOUR, WIDTH pixels wide.
POINTS is a list of (X . Y) points; a nil in it breaks the line, so
the next point starts a new one.  A run of a single point draws that
point.  WIDTH is as for `a2ui-raster-line'."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-polyline target (a2ui-raster--module-points points #'floor)
                                     colour (max 1 (round (or width 1))))
      (a2ui-raster--polyline raster points colour width))))

(defun a2ui-raster--module-points (points &optional round)
  "Return POINTS, a list of (X . Y) and nils, as a vector for the module.
The vector holds X Y X Y ..., each passed through ROUND if given,
with a nil where POINTS has one."
  (let ((out (make-vector (* 2 (length points)) nil)) (i 0))
    (dolist (point points)
      (if (null point)
          (setq i (1+ i))
        (aset out i (if round (funcall round (car point)) (car point)))
        (aset out (1+ i) (if round (funcall round (cdr point)) (cdr point)))
        (setq i (+ i 2))))
    (if (= i (length out)) out (substring out 0 i))))

(defun a2ui-raster--polyline (raster points colour width)
  "Draw the lines of `a2ui-raster-polyline' into RASTER's vector.
POINTS, COLOUR and WIDTH are as for that function."
  (let ((last nil))
    (dolist (point points)
      (cond ((null point)
             (when (eq (car-safe last) 'single)
               (a2ui-raster-line raster (cadr last) (cddr last) (cadr last) (cddr last)
                                 colour width))
             (setq last nil))
            ((null last) (setq last (cons 'single point)))
            (t (let ((from (if (eq (car last) 'single) (cdr last) last)))
                 (a2ui-raster-line raster (car from) (cdr from) (car point) (cdr point)
                                   colour width)
                 (setq last point)))))
    (when (eq (car-safe last) 'single)
      (a2ui-raster-line raster (cadr last) (cddr last) (cadr last) (cddr last) colour width))))

;;;; Discs and rings

(defvar a2ui-raster--discs (make-hash-table :test #'eql)
  "Stamps for discs, keyed by radius.
A stamp is a vector: its reach, the most any pixel is from the centre
along either axis, then three numbers per span, DY X0 X1, for the
pixels from X0 to X1 in the row DY below the centre.")

(defvar a2ui-raster--rings (make-hash-table :test #'equal)
  "Stamps for rings, keyed by (RADIUS . WIDTH); see `a2ui-raster--discs'.")

(defun a2ui-raster--make-stamp (radius &optional thickness)
  "Return a new stamp of a disc of RADIUS, or a ring THICKNESS wide.
A pixel at offset (DX, DY) from the centre is in the disc when DX² +
DY² is at most (RADIUS + 1/2)², and in the ring when it is also more
than (RADIUS - THICKNESS + 1/2)²."
  (let* ((outer (expt (+ radius 0.5) 2))
         (inner (and thickness (> (- radius thickness) -0.5)
                     (expt (+ (- radius thickness) 0.5) 2)))
         (reach (floor (+ radius 0.5)))
         (spans nil))
    (cl-loop
     for dy from (- reach) to reach
     do (let ((half (floor (sqrt (- outer (* dy dy))))))
          (if (and inner (<= (* dy dy) inner))
              ;; The hole is the pixels at most INNER from the centre;
              ;; the ring is either side of it.
              (let ((hole (floor (sqrt (- inner (* dy dy))))))
                (when (< hole half)
                  (push (list dy (- half) (- (1+ hole))) spans)
                  (push (list dy (1+ hole) half) spans)))
            (push (list dy (- half) half) spans))))
    (apply #'vector (max reach 0) (apply #'nconc (nreverse spans)))))

(defun a2ui-raster--draw-stamp (raster cx cy stamp colour)
  "Draw STAMP in RASTER centred on point (CX, CY) in COLOUR."
  (let* ((pixels (a2ui-raster-pixels raster))
         (w (a2ui-raster-width raster))
         (h (a2ui-raster-height raster))
         (cx (floor cx)) (cy (floor cy))
         (reach (aref stamp 0))
         (i 1) (n (length stamp)))
    (if (and (>= (- cx reach) 0) (< (+ cx reach) w)
             (>= (- cy reach) 0) (< (+ cy reach) h))
        ;; Wholly inside: no clipping.
        (let ((centre (+ cx (* cy w))))
          (while (< i n)
            (let ((k (+ centre (* (aref stamp i) w) (aref stamp (1+ i))))
                  (end (+ centre (* (aref stamp i) w) (aref stamp (+ i 2)))))
              (while (<= k end)
                (aset pixels k colour)
                (setq k (1+ k))))
            (setq i (+ i 3))))
      (while (< i n)
        (let ((y (+ cy (aref stamp i)))
              (x0 (+ cx (aref stamp (1+ i))))
              (x1 (+ cx (aref stamp (+ i 2)))))
          (when (and (< -1 y h) (< x0 w) (>= x1 0))
            (let ((row (* y w)))
              (cl-loop for k from (+ row (max x0 0)) to (+ row (min x1 (1- w)))
                       do (aset pixels k colour)))))
        (setq i (+ i 3))))))

(defsubst a2ui-raster--stamp (radius width)
  "Return the stamp of a disc of RADIUS, or a ring WIDTH wide when WIDTH."
  (if width
      (let ((key (cons radius width)))
        (or (gethash key a2ui-raster--rings)
            (puthash key (a2ui-raster--make-stamp radius width) a2ui-raster--rings)))
    (or (gethash radius a2ui-raster--discs)
        (puthash radius (a2ui-raster--make-stamp radius) a2ui-raster--discs))))

(defun a2ui-raster-disc (raster cx cy radius colour)
  "Fill a disc of RADIUS in RASTER centred on point (CX, CY) in COLOUR.
The disc holds the pixels whose offset (DX, DY) from the centre has
DX² + DY² at most (RADIUS + 1/2)²: radius 0 is one pixel and radius 1
a 3 by 3 square."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-stamp target (floor cx) (floor cy) radius colour nil)
      (a2ui-raster--draw-stamp raster cx cy (a2ui-raster--stamp radius nil) colour))))

(defun a2ui-raster-ring (raster cx cy radius colour &optional width)
  "Draw a ring of RADIUS in RASTER centred on point (CX, CY) in COLOUR.
The ring is the disc of RADIUS, as for `a2ui-raster-disc', less the
disc of RADIUS - WIDTH; WIDTH defaults to 1."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-stamp target (floor cx) (floor cy) radius colour (or width 1))
      (a2ui-raster--draw-stamp raster cx cy (a2ui-raster--stamp radius (or width 1)) colour))))

(defun a2ui-raster-discs (raster points radius colour &optional width)
  "Draw a disc of RADIUS in RASTER at each of POINTS, in COLOUR.
POINTS is a list of (X . Y) centres.  With WIDTH, draw rings that
wide instead.  The discs and rings are those of `a2ui-raster-disc'
and `a2ui-raster-ring', drawn in one go."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-stamps target (a2ui-raster--module-points points #'floor)
                                   radius colour width)
      (let ((stamp (a2ui-raster--stamp radius width)))
        (dolist (point points)
          (a2ui-raster--draw-stamp raster (car point) (cdr point) stamp colour))))))

;;;; Polygons

(defun a2ui-raster-polygon (raster points colour)
  "Fill the polygon through POINTS in RASTER with COLOUR.
POINTS is a list of (X . Y) vertices, each run closed back to its
first vertex; a nil in it starts another run, so one polygon can
have holes.  A pixel is filled when its centre is inside under the
even-odd rule: a ray from it crosses the edges an odd number of times."
  (let ((target (a2ui-raster-target raster)))
    (if target
        (a2ui-raster-module-polygon target (a2ui-raster--module-points points) colour)
      (a2ui-raster--polygon raster points colour))))

(defun a2ui-raster--polygon (raster points colour)
  "Fill the polygon of `a2ui-raster-polygon' in RASTER's vector.
POINTS and COLOUR are as for that function."
  (let ((edges nil) (first nil) (prev nil))
    ;; Each edge is (YLO YHI XLO . XHI), with YLO above YHI.  Level
    ;; edges never cross a row's centre, so they are left out.
    (cl-flet ((edge (a b)
                (cond ((< (cdr a) (cdr b)) (push (cl-list* (cdr a) (cdr b) (car a) (car b)) edges))
                      ((> (cdr a) (cdr b)) (push (cl-list* (cdr b) (cdr a) (car b) (car a)) edges)))))
      (dolist (point (append points '(nil)))
        (if point
            (progn (when prev (edge prev point))
                   (unless first (setq first point))
                   (setq prev point))
          (when (and prev first (not (eq prev first)))
            (edge prev first))
          (setq first nil prev nil))))
    (when edges
      (setq edges (sort edges (lambda (a b) (< (car a) (car b)))))
      (let* ((pixels (a2ui-raster-pixels raster))
             (w (a2ui-raster-width raster))
             (h (a2ui-raster-height raster))
             (bottom (cl-loop for e in edges maximize (cadr e)))
             (active nil))
        (cl-loop
         for y from (max 0 (a2ui-raster--first-pixel (caar edges)))
         to (min (1- h) (1- (a2ui-raster--first-pixel bottom)))
         do (let ((yc (+ y 0.5)))
              ;; An edge crosses the row when YLO <= YC < YHI.
              (while (and edges (<= (caar edges) yc))
                (push (pop edges) active))
              (setq active (cl-delete-if (lambda (e) (<= (cadr e) yc)) active))
              (let ((xs (sort (cl-loop for (ylo yhi xlo . xhi) in active
                                       collect (+ xlo (/ (* (- yc ylo) (- xhi xlo))
                                                         (float (- yhi ylo)))))
                              #'<)))
                (while (cdr xs)
                  (let ((x0 (a2ui-raster--first-pixel (car xs)))
                        (x1 (1- (a2ui-raster--first-pixel (cadr xs)))))
                    (when (<= x0 x1)
                      (a2ui-raster--span pixels w h x0 x1 y colour)))
                  (setq xs (cddr xs))))))))))

;;;; Cells

(defun a2ui-raster-cells (raster x y width height columns colours)
  "Fill the area of RASTER from (X, Y), WIDTH by HEIGHT, with cells.
COLOURS is a vector of pixel values, row by row, COLUMNS to a row;
its length over COLUMNS, rounded down, is the number of rows.  The
cells share the area out evenly: each pixel whose centre is inside
it takes the colour of the cell its centre is in, so a cell may be
any number of pixels, or none, as with nearest-neighbour scaling."
  (let* ((target (a2ui-raster-target raster))
         (rows (if (> columns 0) (/ (length colours) columns) 0)))
    (cond
     ((or (<= columns 0) (<= rows 0)))
     (target (a2ui-raster-module-cells target x y width height columns colours))
     (t
      (let* ((pixels (a2ui-raster-pixels raster))
             (w (a2ui-raster-width raster))
             (x0 (max 0 (a2ui-raster--first-pixel x)))
             (x1 (min (1- w) (1- (a2ui-raster--first-pixel (+ x width)))))
             (y0 (max 0 (a2ui-raster--first-pixel y)))
             (y1 (min (1- (a2ui-raster-height raster))
                      (1- (a2ui-raster--first-pixel (+ y height))))))
        (when (and (<= x0 x1) (<= y0 y1))
          (let ((column (make-vector (- x1 x0 -1) 0)))
            (cl-loop for px from x0 to x1
                     do (aset column (- px x0)
                              (max 0 (min (1- columns)
                                          (floor (/ (* (- (+ px 0.5) x) columns)
                                                    (float width)))))))
            (cl-loop
             for py from y0 to y1
             do (let ((base (* columns (max 0 (min (1- rows)
                                                   (floor (/ (* (- (+ py 0.5) y) rows)
                                                             (float height)))))))
                      (k (* py w)))
                  (cl-loop for px from x0 to x1
                           do (aset pixels (+ k px)
                                    (aref colours (+ base (aref column (- px x0)))))))))))))))

;;;; Regions

(defun a2ui-raster-save-region (raster x y width height)
  "Return a copy of RASTER's pixels from (X, Y), WIDTH wide and HEIGHT high.
X, Y, WIDTH and HEIGHT are integers.  The region is clipped to RASTER.
Pass the result to `a2ui-raster-restore-region' to put the pixels
back; treat it as opaque."
  (let* ((w (a2ui-raster-width raster))
         (x0 (max x 0)) (y0 (max y 0))
         (x1 (min (+ x width) w)) (y1 (min (+ y height) (a2ui-raster-height raster)))
         (cw (max 0 (- x1 x0))) (ch (max 0 (- y1 y0)))
         (pixels (a2ui-raster-pixels raster))
         (target (a2ui-raster-target raster)))
    (list x0 y0 cw ch
          (if target
              (a2ui-raster-module-save target x0 y0 cw ch)
            (let ((saved (make-vector (* cw ch) 0)))
              (dotimes (row ch)
                (let ((from (+ x0 (* (+ y0 row) w))) (to (* row cw)))
                  (dotimes (i cw)
                    (aset saved (+ to i) (aref pixels (+ from i))))))
              saved)))))

(defun a2ui-raster-restore-region (raster region)
  "Put REGION, from `a2ui-raster-save-region', back into RASTER.
The pixels go back where they were saved from, clipped to RASTER."
  (pcase-let ((`(,x0 ,y0 ,cw ,ch ,saved) region)
              (pixels (a2ui-raster-pixels raster))
              (w (a2ui-raster-width raster))
              (h (a2ui-raster-height raster))
              (target (a2ui-raster-target raster)))
    (cond (target
           (a2ui-raster-module-restore target saved x0 y0 cw ch)
           (setq ch 0))
          ((not (vectorp saved))
           ;; Saved by the module, from a raster since detached.
           (setq saved (a2ui-raster-module-saved-pixels saved))))
    (dotimes (row ch)
      (let ((y (+ y0 row)))
        (when (< -1 y h)
          (dotimes (i cw)
            (let ((x (+ x0 i)))
              (when (< -1 x w)
                (aset pixels (+ x (* y w)) (aref saved (+ i (* row cw))))))))))))

;;;; Encoding

(defun a2ui-raster-to-ppm (raster)
  "Return RASTER as a binary PPM (P6) image, in a unibyte string."
  (a2ui-raster-sync raster)
  (let* ((pixels (a2ui-raster-pixels raster))
         (n (length pixels))
         (header (format "P6\n%d %d\n255\n" (a2ui-raster-width raster) (a2ui-raster-height raster)))
         (start (length header))
         (out (make-string (+ start (* 3 n)) 0)))
    (dotimes (i start) (aset out i (aref header i)))
    (dotimes (i n)
      (let ((p (aref pixels i)) (k (+ start (* 3 i))))
        (aset out k (logand (ash p -16) 255))
        (aset out (+ k 1) (logand (ash p -8) 255))
        (aset out (+ k 2) (logand p 255))))
    out))

;;;; The native module

(defcustom a2ui-raster-module-auto-load t
  "Whether to load the native raster module when it has been compiled.
When non-nil, the first canvas drawn in a session loads the module
that `a2ui-raster-module-compile' wrote, if that file exists.  When
it does not exist, or cannot be loaded, canvases are drawn in Lisp,
quietly."
  :type 'boolean)

(defcustom a2ui-raster-module-compile-flags '("-O2" "-fPIC" "-shared")
  "Flags `a2ui-raster-module-compile' gives the C compiler.
The include directory of emacs-module.h, the output file, the source
and \"-lm\" are added to them."
  :type '(repeat string))

(defcustom a2ui-raster-module-include-directories nil
  "Directories to look in first for emacs-module.h.
`a2ui-raster-module-compile' then tries the include directories near
this Emacs's executable, `source-directory''s src, and the usual
system ones.  Canvas support needs the header of Emacs 32 or later."
  :type '(repeat directory))

(defvar a2ui-raster-module-inhibit nil
  "When non-nil, never draw through the native module.")

(defconst a2ui-raster--module-version 1
  "The interface version the native module must report.
It is A2UI_RASTER_MODULE_VERSION in module/a2ui-raster-module.c; a
module built from another version is not used.")

(defconst a2ui-raster--directory
  (and (or load-file-name buffer-file-name)
       (file-name-directory (or load-file-name buffer-file-name)))
  "The directory a2ui-raster was loaded from.")

(defvar a2ui-raster--module-tried nil
  "Non-nil once the module has been looked for this session.")

(defvar a2ui-raster--attached (make-hash-table :test #'eq :weakness 'key)
  "Targets the module draws into, each to the raster attached to it.")

(defun a2ui-raster--directory ()
  "Return the directory of a2ui's files, which holds module/."
  (or a2ui-raster--directory
      (let ((file (locate-library "a2ui-raster")))
        (and file (file-name-directory file)))
      default-directory))

(defun a2ui-raster-module-file ()
  "Return the file the native module is compiled to, or nil.
It is nil when this Emacs cannot load modules."
  (and (bound-and-true-p module-file-suffix)
       (expand-file-name (concat "a2ui-raster-module" module-file-suffix)
                         (a2ui-raster--directory))))

(defun a2ui-raster-module-load (&optional noerror)
  "Load the compiled native module, and return non-nil if it is loaded.
Signal an error when it cannot be loaded, unless NOERROR."
  (or (featurep 'a2ui-raster-module)
      (let ((file (a2ui-raster-module-file)))
        (condition-case err
            (cond ((not (and file (fboundp 'module-load)))
                   (error "This Emacs cannot load dynamic modules"))
                  ((not (file-exists-p file))
                   (error "No native module at %s; see `a2ui-raster-module-compile'" file))
                  (t (module-load file)
                     (featurep 'a2ui-raster-module)))
          (error (unless noerror (signal (car err) (cdr err)))
                 nil)))))

(defun a2ui-raster-module-p ()
  "Return non-nil when the native module is loaded and can be used.
It is loaded the first time here when `a2ui-raster-module-auto-load'
is non-nil and the compiled file exists."
  (and (not a2ui-raster-module-inhibit)
       (or (featurep 'a2ui-raster-module)
           (and a2ui-raster-module-auto-load
                (not a2ui-raster--module-tried)
                (progn (setq a2ui-raster--module-tried t)
                       (a2ui-raster-module-load t))))
       (fboundp 'a2ui-raster-module-version)
       (eql (a2ui-raster-module-version) a2ui-raster--module-version)))

(defun a2ui-raster-module-canvas-p ()
  "Return non-nil when the native module can draw into canvas images.
That needs Emacs 32 or later and a module built against its
emacs-module.h."
  (and (>= emacs-major-version 32)
       (a2ui-raster-module-p)
       (a2ui-raster-module-canvas-supported)))

(defun a2ui-raster--canvas-spec-p (target)
  "Return non-nil when TARGET looks like a canvas image spec."
  (and (eq (car-safe target) 'image)
       (eq (plist-get (cdr target) :type) 'canvas)))

(defun a2ui-raster-attach (raster target &optional discard)
  "Make RASTER draw through the native module into TARGET, if it can.
TARGET is a canvas image spec of RASTER's size, or a buffer of that
size from `a2ui-raster-module-buffer'.  The pixels go along: from
the target RASTER was attached to, or else from its vector, unless
DISCARD says they need not, as when everything is about to be
drawn again.  Return non-nil when RASTER now draws into TARGET.
Return nil, and change nothing, when the module is not loaded, when
TARGET is a canvas and `a2ui-raster-module-canvas-p' is nil, or when
the module cannot use TARGET."
  (let ((old (a2ui-raster-target raster)))
    (cond
     ((and old (eq old target) (a2ui-raster-module-p)) t)
     ((not (if (a2ui-raster--canvas-spec-p target)
               (a2ui-raster-module-canvas-p)
             (a2ui-raster-module-p)))
      nil)
     ((condition-case nil
          (progn
            (unless (equal (a2ui-raster-module-size target)
                           (cons (a2ui-raster-width raster) (a2ui-raster-height raster)))
              (error "Size mismatch"))
            (cond (discard)
                  (old (a2ui-raster-module-copy old target))
                  ;; A canvas showing the vector already has its pixels:
                  ;; Emacs copies :data in when it makes the canvas, and
                  ;; the vector is never drawn without a reload after.
                  ((eq (plist-get (cdr-safe target) :data) (a2ui-raster-pixels raster)))
                  (t (a2ui-raster-module-write target (a2ui-raster-pixels raster))))
            t)
        (error nil))
      (when old (remhash old a2ui-raster--attached))
      (puthash target raster a2ui-raster--attached)
      (setf (a2ui-raster-target raster) target)
      t))))

(defun a2ui-raster-sync (raster)
  "Bring RASTER's vector up to date with its target, if it has one.
Return RASTER."
  (let ((target (a2ui-raster-target raster)))
    (when target
      (a2ui-raster-module-read target (a2ui-raster-pixels raster))))
  raster)

(defun a2ui-raster-detach (raster &optional discard)
  "Make RASTER draw into its own vector again, and return RASTER.
The target's pixels are copied back into the vector first, unless
DISCARD; then the vector is out of date, and must be drawn again."
  (let ((target (a2ui-raster-target raster)))
    (when target
      (unwind-protect
          (unless discard (a2ui-raster-sync raster))
        (remhash target a2ui-raster--attached)
        (setf (a2ui-raster-target raster) nil))))
  raster)

(defun a2ui-raster-module-target-p (target)
  "Return non-nil when a raster draws into TARGET through the module.
Then TARGET's pixels are newer than its raster's vector, so a canvas
TARGET is refreshed without reloading its :data."
  (and (gethash target a2ui-raster--attached) t))

;;;;; Compiling it

(defun a2ui-raster-module--header-version (directory)
  "Return the Emacs major version of DIRECTORY's emacs-module.h, or nil."
  (let ((file (expand-file-name "emacs-module.h" directory)))
    (and (file-readable-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (if (re-search-forward "^#define EMACS_MAJOR_VERSION \\([0-9]+\\)" nil t)
               (string-to-number (match-string 1))
             0)))))

(defun a2ui-raster-module--include-directory ()
  "Return the directory of the emacs-module.h to compile against, or nil.
The first one of this Emacs's major version wins; failing that, the
first one found."
  (let* ((near (cl-loop for dir = (directory-file-name invocation-directory)
                        then (file-name-directory (directory-file-name dir))
                        repeat 5
                        while dir
                        collect (expand-file-name "include" dir)))
         (dirs (append a2ui-raster-module-include-directories
                       near
                       (and (bound-and-true-p source-directory)
                            (list (expand-file-name "src" source-directory)))
                       '("/opt/homebrew/include" "/usr/local/include"
                         "/opt/local/include" "/usr/include")))
         (found (cl-loop for dir in dirs
                         for version = (a2ui-raster-module--header-version dir)
                         when version collect (cons dir version))))
    (car (or (cl-find emacs-major-version found :key #'cdr)
             (car found)))))

(declare-function compilation-mode "compile" (&optional name-of-mode))

(defun a2ui-raster-module-compile ()
  "Compile a2ui's native raster module, and load it.
The C compiler is $CC, or else cc, gcc or clang, given
`a2ui-raster-module-compile-flags' and the directory of
emacs-module.h (see `a2ui-raster-module-include-directories').  The
module is written next to a2ui's Lisp files, named for
`module-file-suffix', and loaded.  It is then used for canvas
images on Emacs 32 and later; on older Emacsen it loads but is
not used.  With `a2ui-raster-module-auto-load', later sessions load
it too.  A module loaded already stays in use until Emacs restarts."
  (interactive)
  (let* ((output (or (a2ui-raster-module-file)
                     (user-error "This Emacs cannot load dynamic modules")))
         (dir (a2ui-raster--directory))
         (source (expand-file-name "module/a2ui-raster-module.c" dir))
         (cc (or (getenv "CC")
                 (cl-find-if #'executable-find '("cc" "gcc" "clang"))
                 (user-error "No C compiler found: install one, or set CC")))
         (include (or (a2ui-raster-module--include-directory)
                      (user-error "No emacs-module.h found: add its directory to `a2ui-raster-module-include-directories'")))
         (temp (concat output ".new"))
         (command (append (split-string-and-unquote cc)
                          a2ui-raster-module-compile-flags
                          (list (concat "-I" include) "-o" temp source "-lm")))
         (loaded (featurep 'a2ui-raster-module)))
    (unless (file-exists-p source)
      (user-error "The module's source is missing: %s" source))
    (require 'compile)
    (with-current-buffer (get-buffer-create "*a2ui raster module*")
      (let ((inhibit-read-only t)
            (default-directory dir))
        (erase-buffer)
        (compilation-mode)
        (insert (format "Compiling a2ui's raster module against %s\n"
                        (expand-file-name "emacs-module.h" include))
                (mapconcat #'shell-quote-argument command " ") "\n")
        (unless (eql 0 (apply #'call-process (car command) nil t t (cdr command)))
          (insert "Compilation failed\n")
          (display-buffer (current-buffer))
          (user-error "Compiling a2ui's raster module failed; see *a2ui raster module*"))
        ;; Rename over the old file, never write into it: a loaded
        ;; module stays mapped.
        (rename-file temp output t)
        (insert "Compiled " output "\n")))
    (cond (loaded
           (message "Compiled %s; restart Emacs to use the new module" output))
          ((a2ui-raster-module-load)
           (message "Compiled and loaded %s%s" output
                    (if (a2ui-raster-module-canvas-p) ""
                      " (canvases need Emacs 32 and its emacs-module.h)"))))
    output))

(provide 'a2ui-raster)
;;; a2ui-raster.el ends here
