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

;;;; Live charts (canvas C7)

;; The stages of a live hybrid Chart that batch Emacs can time, for
;; the charts of examples/live-canvas-chart.el: a line and a scatter
;; at 1,000 and 5,000 points and the 120-sample area, 640x320 (the
;; area 640x100), each chart drawn on its own:
;;
;;   write    `a2ui-set' of the rows, with nothing watching
;;   equal    `a2ui-json-equal' of the rows with an equal copy, the
;;            worst case of the input check of every render
;;   copy     `a2ui-json-copy' of the rows, which a build keeps
;;   scene    `a2ui-chart-scene' with :canvas and lazy tooltips
;;   frame    the frame SVG as a string
;;   paint    `a2ui-chart-paint' into the canvas raster
;;   hover    `a2ui-chart-hover-map', made only once a chart is idle
;;
;; Then the example itself runs for 20 ticks with canvas stubbed in,
;; its renders forced after each tick, and prints its own stage costs
;; (`a2ui-live-canvas-chart-report-text').  Its render is the vui
;; render without the scenes, paints and refreshes; its refresh is a
;; stub.  What batch cannot time is the real `canvas-refresh' and
;; redisplay: they need the Emacs 32 GUI run of the example.
;;
;;   eldev -p exec -l benchmarks/a2ui-raster-bench.el '(a2ui-raster-bench-live)'
;;
;; Reference machine, as above, ms per build of one chart:
;;
;;                    1k line  5k line  1k scatter  5k scatter  120 area
;;   write              0.00     0.00     0.00        0.00       0.00
;;   equal              0.28     1.42     0.29        1.42       0.04
;;   copy               0.26     1.24     0.23        1.17       0.03
;;   scene              5.8     20.3      7.6        45.2        0.9
;;   frame              0.05     0.06     0.05        0.06       0.01
;;   paint              3.6      7.8      1.8         7.0        0.65
;;   hover              1.2      2.3      1.2         2.2        0.23
;;
;; and the example: 10.9 ms of render a tick besides the charts' own
;; stages, 13.7 renders a second.  DESIGN.md (Chart: canvas) has the
;; table and what it decides.

(defun a2ui-raster-bench--examples ()
  "Return the examples directory, from this file or the project root."
  (expand-file-name "examples/"
                    (if-let* ((file (or load-file-name buffer-file-name)))
                        (expand-file-name ".." (file-name-directory file))
                      (or (locate-dominating-file default-directory "Eldev") default-directory))))

(declare-function a2ui-live-canvas-chart--components "live-canvas-chart")
(declare-function a2ui-live-canvas-chart--run "live-canvas-chart")
(declare-function a2ui-live-canvas-chart--line-row "live-canvas-chart" (run i))
(declare-function a2ui-live-canvas-chart--area-row "live-canvas-chart" (run i))
(declare-function a2ui-live-canvas-chart--scatter-row "live-canvas-chart" (run k))
(declare-function a2ui-live-canvas-chart-start "live-canvas-chart" (&optional session))
(declare-function a2ui-live-canvas-chart-tick "live-canvas-chart" (run))
(declare-function a2ui-live-canvas-chart--stop "live-canvas-chart" (run))
(declare-function a2ui-live-canvas-chart-report-text "live-canvas-chart" (run))
(declare-function a2ui-live-canvas-chart-restart-totals "live-canvas-chart" (run))
(declare-function a2ui-live-canvas-chart-run-buffer "live-canvas-chart" (run))
(declare-function vui-flush-sync "vui")
(defvar a2ui-live-canvas-chart-hz)
(defvar a2ui-live-canvas-chart-seconds)
(defvar a2ui-chart-renderer)
(defvar a2ui-chart-canvas-max-fps)
(defvar vui-render-delay)

(defun a2ui-raster-bench--load-live ()
  "Load the charts and the live canvas example, all byte-compiled."
  (require 'a2ui)
  (load (expand-file-name "live-canvas-chart.el" (a2ui-raster-bench--examples)) nil t)
  (let ((byte-compile-warnings nil))
    (mapatoms
     (lambda (sym)
       (when (and (fboundp sym)
                  (string-prefix-p "a2ui-" (symbol-name sym))
                  (not (macrop sym))
                  (not (autoloadp (symbol-function sym)))
                  (not (advice--p (symbol-function sym)))
                  (not (compiled-function-p (indirect-function sym))))
         (byte-compile sym))))))

(defun a2ui-raster-bench--live-spec (id)
  "Return the spec of the example's Chart ID."
  (gethash "spec" (seq-find (lambda (c) (equal (gethash "id" c) id))
                            (a2ui-live-canvas-chart--components))))

(defun a2ui-raster-bench--live-rows (kind n)
  "Return N rows of the example's KIND of chart: `line', `scatter' or `area'."
  (let ((run (a2ui-live-canvas-chart--run)))
    (vconcat (cl-loop for i below n
                      collect (pcase kind
                                ('line (a2ui-live-canvas-chart--line-row run i))
                                ('area (a2ui-live-canvas-chart--area-row run i))
                                (_ (a2ui-live-canvas-chart--scatter-row run i)))))))

(defun a2ui-raster-bench--live-case (label kind n height)
  "Time the stages of the example's KIND of chart over N rows, HEIGHT high.
LABEL names the case."
  (let* ((spec (a2ui-raster-bench--live-spec (symbol-name kind)))
         (rows (a2ui-raster-bench--live-rows kind n))
         (same (a2ui-json-copy rows))
         (theme (a2ui-chart-theme))
         (session (a2ui-session-create :name "bench"))
         (surface (progn
                    (a2ui-apply-message
                     session (a2ui-obj "version" "v0.9" "createSurface"
                                       (a2ui-obj "surfaceId" "s" "catalogId" a2ui-emacs-catalog-id)))
                    (a2ui-session-surface session "s")))
         (make (lambda ()
                 (a2ui-chart-scene spec rows 640 height theme
                                   :title label :font-size 11 :canvas t :strip-min 18
                                   :max-marks a2ui-chart-max-raster-marks :lazy-tooltips t)))
         (scene (funcall make))
         (canvas (plist-get scene :canvas))
         (raster (a2ui-raster-create (- (nth 2 canvas) (nth 0 canvas))
                                     (- (nth 3 canvas) (nth 1 canvas)))))
    (princ (format "%s (%d hotspots, canvas %dx%d)\n" label (length (plist-get scene :hotspots))
                   (a2ui-raster-width raster) (a2ui-raster-height raster)))
    (a2ui-raster-bench--time "write (a2ui-set)" 50
      (a2ui-set surface "/rows" rows))
    (a2ui-raster-bench--time "equal (a2ui-json-equal, worst case)" 10
      (a2ui-json-equal rows same))
    (a2ui-raster-bench--time "copy (a2ui-json-copy)" 10
      (a2ui-json-copy rows))
    (a2ui-raster-bench--time "scene (lazy tooltips)" 10
      (funcall make))
    (a2ui-raster-bench--time "frame SVG string" 10
      (a2ui-chart-svg-string (a2ui-chart-frame-svg scene)))
    (a2ui-raster-bench--time "paint" 10
      (a2ui-chart-paint scene raster))
    (a2ui-raster-bench--time "hover map (idle only)" 5
      (a2ui-chart-hover-map scene a2ui-chart-canvas-hover-cell a2ui-chart-max-marks))))

(defun a2ui-raster-bench--live-example (ticks)
  "Run the live canvas example for TICKS ticks with canvas stubbed in.
Every tick is drawn: each chart is a hybrid, 640 wide, the throttle
is off and the render is forced after the tick.  Print the example's report."
  (let ((a2ui-live-canvas-chart-hz nil)
        (a2ui-live-canvas-chart-seconds nil)
        (a2ui-chart-renderer 'canvas)
        (a2ui-chart-canvas-max-fps 1e9)
        (session (a2ui-session-create :name "bench"))
        (run nil))
    (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'always)
              ((symbol-function 'a2ui-emacs-chart-canvas-p) #'always)
              ((symbol-function 'a2ui-emacs--canvas-refresh) #'ignore)
              ((symbol-function 'a2ui-emacs--image-flush) #'ignore)
              ;; No window to fit: batch windows are a few pixels wide,
              ;; which would clamp the charts; they are 640 wide.
              ((symbol-function 'a2ui-emacs--chart-room) #'ignore))
      (a2ui-vui-attach session)
      (unwind-protect
          (progn
            (setq run (a2ui-live-canvas-chart-start session))
            (let ((tick (lambda ()
                          (a2ui-live-canvas-chart-tick run)
                          (with-current-buffer (a2ui-live-canvas-chart-run-buffer run)
                            (vui-flush-sync)))))
              ;; Warm up: the first renders make the rasters and frames.
              (dotimes (_ 3) (funcall tick))
              (garbage-collect)
              (a2ui-live-canvas-chart-restart-totals run)
              (dotimes (_ ticks) (funcall tick)))
            (a2ui-live-canvas-chart--stop run)
            (princ (a2ui-live-canvas-chart-report-text run)))
        (when run
          (a2ui-live-canvas-chart--stop run)
          (kill-buffer (a2ui-live-canvas-chart-run-buffer run)))))))

(defun a2ui-raster-bench-live ()
  "Time the batch-measurable stages of live hybrid charts, and print them."
  (a2ui-raster-bench--load-live)
  (let ((gc-cons-threshold (* 64 1024 1024)))
    (princ (format "\nLive chart stages, 640 wide, %s\n"
                   (if (compiled-function-p (symbol-function 'a2ui-chart-scene))
                       "byte code" "INTERPRETED")))
    (a2ui-raster-bench--live-case "1,000-point line" 'line 1000 320)
    (a2ui-raster-bench--live-case "5,000-point line" 'line 5000 320)
    (a2ui-raster-bench--live-case "1,000-point scatter" 'scatter 1000 320)
    (a2ui-raster-bench--live-case "5,000-point scatter" 'scatter 5000 320)
    (a2ui-raster-bench--live-case "120-sample area" 'area 120 100)
    (princ "\nThe example, 20 ticks, canvas stubbed in, refresh a stub\n\n")
    (a2ui-raster-bench--live-example 20)))

;;;; The native module (canvas C11)

;; The same cases drawn in Lisp and through the native module
;; (module/a2ui-raster-module.c), side by side.  The module draws into
;; a buffer of its own here, as it would into a canvas's pixels on
;; Emacs 32, so this runs on any Emacs where the module loads; without
;; it, the comparison says so and is skipped.  Compile it first:
;;
;;   eldev -p exec '(progn (require (quote a2ui-raster)) (a2ui-raster-module-compile))'
;;   eldev -p exec -l benchmarks/a2ui-raster-bench.el '(a2ui-raster-bench-module)'
;;
;; Reference machine, as above (Emacs 31.1, byte code; the module
;; built with cc -O2), 2026-11-16, ms per operation:
;;
;;                                               Lisp   module
;;   clear                                       0.06     0.01
;;   fill 640x320 as 40x20 cells (rects)         2.7      0.26
;;   fill 640x320 as 40x20 cells (cells)         3.6      0.05
;;   20,000 3x3 dots, one call each              8.8      4.8
;;   20,000 3x3 dots in one call                 7.5      2.1
;;   20,000 rings, radius 3, in one call        16.6      2.3
;;   1,000-segment polyline                      2.5      0.17
;;   1,000-segment polyline, width 2             8.7      0.28
;;   polygon, 1,000-vertex area                 13.1      0.81
;;   paint: 5,000-point line chart               8.0      2.1
;;   paint: 5,000-point scatter chart            7.1      5.6
;;
;; The pixels themselves cost the module next to nothing; what is left
;; is calling it, about 0.13 µs more per call than drawing the same
;; disc in one batch, and the painter's walk over the scene's nodes,
;; which is most of the scatter.  On Emacs 32 a canvas target adds a
;; `canvas_data' lookup and two `plist-get's to each call, and saves
;; the `canvas-refresh' copy of :data, a 640x320 vector, each frame.
;; Neither is measurable here.  The target check costs the Lisp path
;; about 0.6 ms on 20,000 single discs (8.2 ms before C11).

(declare-function a2ui-raster-module-buffer nil (width height))

(defun a2ui-raster-bench--pair (label runs w h draw)
  "Print LABEL with the mean ms of RUNS runs of DRAW in Lisp and the module.
DRAW takes a W by H raster: one plain, one attached to a module buffer."
  (let ((lisp (a2ui-raster-create w h #xFFFFFFFF))
        (module (a2ui-raster-create w h #xFFFFFFFF)))
    (a2ui-raster-attach module (a2ui-raster-module-buffer w h))
    (funcall draw lisp)
    (funcall draw module)
    (garbage-collect)
    (let ((a (car (benchmark-run runs (funcall draw lisp))))
          (b (car (benchmark-run runs (funcall draw module)))))
      (princ (format "  %-42s %8.2f %8.2f ms\n" label
                     (/ (* 1000 a) runs) (/ (* 1000 b) runs))))))

(defun a2ui-raster-bench--chart-scene (kind n)
  "Return a hybrid scene of the live example's KIND of chart over N rows."
  (a2ui-chart-scene (a2ui-raster-bench--live-spec (symbol-name kind))
                    (a2ui-raster-bench--live-rows kind n) 640 320 (a2ui-chart-theme)
                    :font-size 11 :canvas t :strip-min 18
                    :max-marks a2ui-chart-max-raster-marks :lazy-tooltips t))

(defun a2ui-raster-bench-module ()
  "Time the cases in Lisp and through the native module, and print them.
Print that they are skipped when the module cannot be loaded."
  (a2ui-raster-bench--compile)
  ;; Called through its symbol, so that its byte code runs.
  (funcall 'a2ui-raster-bench--module))

(defun a2ui-raster-bench--module ()
  "Do the work of `a2ui-raster-bench-module'."
  (if (not (let ((a2ui-raster-module-inhibit nil))
             (and (a2ui-raster-module-load t) (a2ui-raster-module-p))))
      (princ "\nNative module: not compiled or not loadable here, skipped\n")
    (let* ((a2ui-raster-module-inhibit nil)
           (w a2ui-raster-bench--width)
           (h a2ui-raster-bench--height)
           (ink (a2ui-raster-colour "#268bd2"))
           (dots (a2ui-raster-bench--points 20000 7))
           (series (a2ui-raster-bench--series 1000))
           (area (append series (list (cons (1- w) (1- h)) (cons 0 (1- h)))))
           (colours (apply #'vector (cl-loop for i below 800
                                             collect (logior #xFF000000 (* 4111 i)))))
           (gc-cons-threshold (* 64 1024 1024)))
      (princ (format "\nLisp against the native module, %dx%d, %s\n" w h
                     (if (compiled-function-p (symbol-function 'a2ui-raster-disc))
                         "byte code" "INTERPRETED")))
      (princ (format "  %-42s %8s %8s\n" "" "Lisp" "module"))
      (a2ui-raster-bench--pair "clear" 50 w h
                               (lambda (r) (a2ui-raster-clear r #xFFFFFFFF)))
      (a2ui-raster-bench--pair "fill 640x320 as 40x20 cells (rects)" 10 w h
                               #'a2ui-raster-bench--cells)
      (a2ui-raster-bench--pair "fill 640x320 as 40x20 cells (cells)" 10 w h
                               (lambda (r) (a2ui-raster-cells r 0 0 w h 40 colours)))
      (a2ui-raster-bench--pair "20,000 3x3 dots, one call each" 10 w h
                               (lambda (r) (dolist (p dots) (a2ui-raster-disc r (car p) (cdr p) 1 ink))))
      (a2ui-raster-bench--pair "20,000 3x3 dots in one call" 10 w h
                               (lambda (r) (a2ui-raster-discs r dots 1 ink)))
      (a2ui-raster-bench--pair "20,000 rings, radius 3, in one call" 5 w h
                               (lambda (r) (a2ui-raster-discs r dots 3 ink 1)))
      (a2ui-raster-bench--pair "1,000-segment polyline" 10 w h
                               (lambda (r) (a2ui-raster-polyline r series ink)))
      (a2ui-raster-bench--pair "1,000-segment polyline, width 2" 5 w h
                               (lambda (r) (a2ui-raster-polyline r series ink 2)))
      (a2ui-raster-bench--pair "polygon, 1,000-vertex area" 5 w h
                               (lambda (r) (a2ui-raster-polygon r area ink)))
      (a2ui-raster-bench--load-live)
      (dolist (kind '(line scatter))
        (let* ((scene (a2ui-raster-bench--chart-scene kind 5000))
               (canvas (plist-get scene :canvas)))
          (a2ui-raster-bench--pair (format "paint: 5,000-point %s chart" kind) 10
                                   (- (nth 2 canvas) (nth 0 canvas))
                                   (- (nth 3 canvas) (nth 1 canvas))
                                   (lambda (r) (a2ui-chart-paint scene r))))))))

(defun a2ui-raster-bench-main ()
  "Compile the raster functions and run the benchmarks.
The live chart stages follow the raster ones (see
`a2ui-raster-bench-live'), then Lisp against the native module (see
`a2ui-raster-bench-module'), which is skipped when it is not loadable."
  (a2ui-raster-bench--compile)
  (a2ui-raster-bench-run)
  (a2ui-raster-bench-live)
  (a2ui-raster-bench-module))

(provide 'a2ui-raster-bench)
;;; a2ui-raster-bench.el ends here
