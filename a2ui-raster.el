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

;;; Code:

(require 'cl-lib)

(cl-defstruct (a2ui-raster
               (:constructor a2ui-raster--make (width height pixels))
               (:copier nil))
  "A WIDTH by HEIGHT grid of opaque ARGB pixels, in the vector PIXELS."
  (width 0 :read-only t :type integer)
  (height 0 :read-only t :type integer)
  (pixels nil :read-only t :type vector))

(defun a2ui-raster-create (width height &optional colour)
  "Return a new WIDTH by HEIGHT raster filled with COLOUR.
COLOUR is a pixel value, by default opaque black."
  (unless (and (natnump width) (natnump height))
    (signal 'wrong-type-argument (list 'natnump (if (natnump width) height width))))
  (a2ui-raster--make width height (make-vector (* width height) (or colour #xFF000000))))

(defun a2ui-raster-clear (raster colour)
  "Fill RASTER with COLOUR, a pixel value, and return RASTER."
  (fillarray (a2ui-raster-pixels raster) colour)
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
  (let ((x0 (floor x0)) (x1 (floor x1)))
    (a2ui-raster--span (a2ui-raster-pixels raster) (a2ui-raster-width raster)
                       (a2ui-raster-height raster)
                       (min x0 x1) (max x0 x1) (floor y) colour)))

(defun a2ui-raster-vline (raster x y0 y1 colour)
  "Draw a vertical line in RASTER from point (X, Y0) to (X, Y1) in COLOUR.
Both ends are drawn, in either order."
  (let ((pixels (a2ui-raster-pixels raster))
        (width (a2ui-raster-width raster))
        (x (floor x))
        (y0 (floor y0)) (y1 (floor y1)))
    (when (< -1 x width)
      (cl-loop for y from (max (min y0 y1) 0) to (min (max y0 y1) (1- (a2ui-raster-height raster)))
               do (aset pixels (+ x (* y width)) colour)))))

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
        (y1 (1- (a2ui-raster--first-pixel (+ y height)))))
    (when (<= x0 x1)
      (cl-loop for row from (max y0 0) to (min y1 (1- h))
               do (a2ui-raster--span pixels w h x0 x1 row colour)))))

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

(defun a2ui-raster-disc (raster cx cy radius colour)
  "Fill a disc of RADIUS in RASTER centred on point (CX, CY) in COLOUR.
The disc holds the pixels whose offset (DX, DY) from the centre has
DX² + DY² at most (RADIUS + 1/2)²: radius 0 is one pixel and radius 1
a 3 by 3 square."
  (a2ui-raster--draw-stamp raster cx cy
                          (or (gethash radius a2ui-raster--discs)
                              (puthash radius (a2ui-raster--make-stamp radius)
                                       a2ui-raster--discs))
                          colour))

(defun a2ui-raster-ring (raster cx cy radius colour &optional width)
  "Draw a ring of RADIUS in RASTER centred on point (CX, CY) in COLOUR.
The ring is the disc of RADIUS, as for `a2ui-raster-disc', less the
disc of RADIUS - WIDTH; WIDTH defaults to 1."
  (let ((key (cons radius (or width 1))))
    (a2ui-raster--draw-stamp raster cx cy
                            (or (gethash key a2ui-raster--rings)
                                (puthash key (a2ui-raster--make-stamp radius (cdr key))
                                         a2ui-raster--rings))
                            colour)))

;;;; Polygons

(defun a2ui-raster-polygon (raster points colour)
  "Fill the polygon through POINTS in RASTER with COLOUR.
POINTS is a list of (X . Y) vertices, each run closed back to its
first vertex; a nil in it starts another run, so one polygon can
have holes.  A pixel is filled when its centre is inside under the
even-odd rule: a ray from it crosses the edges an odd number of times."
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
         (saved (make-vector (* cw ch) 0)))
    (dotimes (row ch)
      (let ((from (+ x0 (* (+ y0 row) w))) (to (* row cw)))
        (dotimes (i cw)
          (aset saved (+ to i) (aref pixels (+ from i))))))
    (list x0 y0 cw ch saved)))

(defun a2ui-raster-restore-region (raster region)
  "Put REGION, from `a2ui-raster-save-region', back into RASTER.
The pixels go back where they were saved from, clipped to RASTER."
  (pcase-let ((`(,x0 ,y0 ,cw ,ch ,saved) region)
              (pixels (a2ui-raster-pixels raster))
              (w (a2ui-raster-width raster))
              (h (a2ui-raster-height raster)))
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

(provide 'a2ui-raster)
;;; a2ui-raster.el ends here
