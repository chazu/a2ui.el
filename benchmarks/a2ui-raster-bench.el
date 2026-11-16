;;; a2ui-raster-bench.el --- Pixel-buffer benchmarks for a2ui -*- lexical-binding: t; -*-

;;; Commentary:

;; Times the cases of docs/design/canvas.md section 4 on a 640 by 320
;; raster and prints the milliseconds per operation.  Run it from the
;; project root through Eldev, so the package is on the load path:
;;
;;   eldev -p exec -l benchmarks/a2ui-raster-bench.el '(a2ui-raster-bench-main)'
;;
;; Every a2ui-raster function, and this file's, is byte-compiled in
;; memory first, so the numbers are for byte code even when the
;; sources were loaded.  Two cases are not library operations but
;; references for the design: alpha-blending each dot's pixels, which
;; is why the library only draws opaque, pre-mixed colours, and
;; encoding the vector as a BGRA string, which is why the canvas gets
;; the vector itself.
;;
;; Reference machine (Apple Silicon, Emacs 31.1, byte code, no native
;; compilation), 2026-11-16:
;;
;;   clear                                      0.05 ms
;;   fill 640x320 as 40x20 cells                2.6 ms
;;   20,000 opaque 3x3 dots (disc, radius 1)    7.8 ms   (target < 10)
;;   20,000 rings, radius 3                    16.5 ms
;;   1,000-segment polyline                     2.3 ms
;;   1,000-segment polyline, width 2            7.8 ms
;;   polygon, 1,000-vertex area                12.8 ms
;;   save and restore a 24x24 region            0.02 ms
;;   20,000 3x3 dots alpha-blended (reference) 30 ms
;;   copy-sequence of the pixels                0.27 ms
;;   pixels to a BGRA string (reference)       23 ms
;;   to-ppm                                    17 ms

;;; Code:

(require 'a2ui-raster)
(require 'benchmark)
(require 'bytecomp)
(require 'cl-lib)

(defconst a2ui-raster-bench--width 640 "Width of the benchmark raster.")
(defconst a2ui-raster-bench--height 320 "Height of the benchmark raster.")

(defun a2ui-raster-bench--compile ()
  "Byte-compile every a2ui-raster function that is not compiled yet."
  (let ((byte-compile-warnings nil))
    (mapatoms
     (lambda (sym)
       (when (and (fboundp sym)
                  (string-prefix-p "a2ui-raster" (symbol-name sym))
                  (not (macrop sym))
                  (not (compiled-function-p (indirect-function sym))))
         (byte-compile sym))))))

(defun a2ui-raster-bench--points (n seed)
  "Return N pseudo-random points in the raster, from SEED."
  (let ((state seed) (points nil))
    (dotimes (_ n)
      (setq state (% (+ (* state 1103515245) 12345) 2147483648))
      (push (cons (% state a2ui-raster-bench--width)
                  (% (/ state 1024) a2ui-raster-bench--height))
            points))
    points))

(defun a2ui-raster-bench--series (n)
  "Return N + 1 points of a wavy series across the raster."
  (cl-loop for i to n
           collect (cons (* i (/ (float (1- a2ui-raster-bench--width)) n))
                         (+ 160 (* 120 (sin (* i 0.37))) (* 30 (cos (* i 2.1)))))))

(defun a2ui-raster-bench--blend-dots (raster points colour alpha)
  "Alpha-blend a 3 by 3 dot of COLOUR at ALPHA at each of POINTS in RASTER.
This is the read-modify-write the library avoids."
  (let* ((pixels (a2ui-raster-pixels raster))
         (w (a2ui-raster-width raster))
         (h (a2ui-raster-height raster))
         (a (round (* alpha 256)))
         (b (- 256 a))
         (cr (* a (logand (ash colour -16) 255)))
         (cg (* a (logand (ash colour -8) 255)))
         (cb (* a (logand colour 255))))
    (dolist (p points)
      (cl-loop for y from (max 0 (1- (cdr p))) to (min (1- h) (1+ (cdr p)))
               do (cl-loop for x from (max 0 (1- (car p))) to (min (1- w) (1+ (car p)))
                           do (let* ((i (+ x (* y w)))
                                     (old (aref pixels i)))
                                (aset pixels i
                                      (logior #xFF000000
                                              (ash (ash (+ cr (* b (logand (ash old -16) 255))) -8) 16)
                                              (ash (ash (+ cg (* b (logand (ash old -8) 255))) -8) 8)
                                              (ash (+ cb (* b (logand old 255))) -8)))))))))

(defun a2ui-raster-bench--bgra (raster)
  "Return RASTER's pixels as a unibyte BGRA string."
  (let* ((pixels (a2ui-raster-pixels raster))
         (out (make-string (* 4 (length pixels)) 0)))
    (dotimes (i (length pixels))
      (let ((p (aref pixels i)) (k (* 4 i)))
        (aset out k (logand p 255))
        (aset out (+ k 1) (logand (ash p -8) 255))
        (aset out (+ k 2) (logand (ash p -16) 255))
        (aset out (+ k 3) (logand (ash p -24) 255))))
    out))

(defun a2ui-raster-bench--cells (raster)
  "Fill RASTER as a 40 by 20 grid of cells, each a different colour."
  (let ((cw (/ (a2ui-raster-width raster) 40))
        (ch (/ (a2ui-raster-height raster) 20)))
    (dotimes (row 20)
      (dotimes (col 40)
        (a2ui-raster-fill-rect raster (* col cw) (* row ch) cw ch
                               (logior #xFF000000 (* 4111 (+ col (* 40 row)))))))))

(defmacro a2ui-raster-bench--time (label runs &rest body)
  "Print LABEL and the mean milliseconds of RUNS runs of BODY.
One more run first warms up."
  (declare (indent 2))
  `(progn
     ,@body
     (garbage-collect)
     (let ((elapsed (car (benchmark-run ,runs ,@body))))
       (princ (format "  %-42s %8.2f ms\n" ,label (/ (* 1000 elapsed) ,runs))))))

(defun a2ui-raster-bench-run ()
  "Run every case once and print the timings."
  (let* ((w a2ui-raster-bench--width)
         (h a2ui-raster-bench--height)
         (r (a2ui-raster-create w h #xFFFFFFFF))
         (ink (a2ui-raster-colour "#268bd2"))
         (dots (a2ui-raster-bench--points 20000 7))
         (series (a2ui-raster-bench--series 1000))
         (area (append series (list (cons (1- w) (1- h)) (cons 0 (1- h)))))
         (gc-cons-threshold (* 64 1024 1024)))
    (princ (format "a2ui-raster, %dx%d, %s\n" w h
                   (if (compiled-function-p (symbol-function 'a2ui-raster-disc))
                       "byte code" "INTERPRETED")))
    (a2ui-raster-bench--time "clear" 50
      (a2ui-raster-clear r #xFFFFFFFF))
    (a2ui-raster-bench--time "fill 640x320 as 40x20 cells" 10
      (a2ui-raster-bench--cells r))
    (a2ui-raster-bench--time "20,000 opaque 3x3 dots (disc, radius 1)" 10
      (dolist (p dots) (a2ui-raster-disc r (car p) (cdr p) 1 ink)))
    (a2ui-raster-bench--time "20,000 rings, radius 3" 5
      (dolist (p dots) (a2ui-raster-ring r (car p) (cdr p) 3 ink)))
    (a2ui-raster-bench--time "1,000-segment polyline" 10
      (a2ui-raster-polyline r series ink))
    (a2ui-raster-bench--time "1,000-segment polyline, width 2" 5
      (a2ui-raster-polyline r series ink 2))
    (a2ui-raster-bench--time "polygon, 1,000-vertex area" 5
      (a2ui-raster-polygon r area ink))
    (a2ui-raster-bench--time "save and restore a 24x24 region" 100
      (a2ui-raster-restore-region r (a2ui-raster-save-region r 300 150 24 24)))
    (a2ui-raster-bench--time "20,000 3x3 dots alpha-blended (reference)" 5
      (a2ui-raster-bench--blend-dots r dots ink 0.5))
    (a2ui-raster-bench--time "copy-sequence of the pixels" 50
      (ignore (copy-sequence (a2ui-raster-pixels r))))
    (a2ui-raster-bench--time "pixels to a BGRA string (reference)" 5
      (a2ui-raster-bench--bgra r))
    (a2ui-raster-bench--time "to-ppm" 5
      (a2ui-raster-to-ppm r))))

(defun a2ui-raster-bench-main ()
  "Compile the raster functions and run the benchmarks."
  (a2ui-raster-bench--compile)
  (a2ui-raster-bench-run))

(provide 'a2ui-raster-bench)
;;; a2ui-raster-bench.el ends here
