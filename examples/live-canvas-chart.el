;;; live-canvas-chart.el --- Three Charts fed at 30 Hz, timed stage by stage -*- lexical-binding: t; -*-

;;; Commentary:

;; The end-to-end benchmark of docs/design/canvas.md (ticket C7), as
;; something to watch.  Three Charts are fed by a timer at 30 Hz
;; through `a2ui-set', the way local Lisp or a backend streaming
;; updateDataModel would feed them:
;;
;;   - a 1,000-point line, a window that slides four samples a tick;
;;   - a 5,000-point scatter, of which 250 points move each tick;
;;   - a 120-sample area, sparkline style, that slides one a tick.
;;
;;   (load "/path/to/a2ui.el/examples/live-canvas-chart.el")
;;   M-x a2ui-example-live-canvas-chart
;;
;; The header line shows, for the last second, the frames per second
;; each chart was drawn at, whether it was a hybrid (canvas) or SVG,
;; and the milliseconds per frame (per render of the surface) of each
;; stage: the data write (`a2ui-set'), the vui render (what is left of
;; it after the next three), the scene (`a2ui-chart-scene'), the paint
;; (`a2ui-chart-paint') and the canvas refresh
;; (`a2ui-emacs--canvas-refresh').  Each stage is timed on its own,
;; without the stages inside it, so the five add up.
;;
;; On Emacs 32 with canvas images the dense scatter is a hybrid at
;; once, and the line and the area become hybrids when they turn out
;; to be live (`a2ui-chart-renderer' `auto'), drawn up to
;; `a2ui-chart-canvas-max-fps' times a second.  Without canvas they
;; stay SVG, drawn at most `a2ui-chart-max-redraws-per-second' (4)
;; times a second.
;;
;; After `a2ui-live-canvas-chart-seconds' the feed stops and the
;; per-chart totals are shown in *a2ui live canvas report*, ready to
;; paste into DESIGN.md's Canvas table.  M-x a2ui-live-canvas-chart-stop
;; stops it early, and killing the surface's buffer stops it too.

;;; Code:

(require 'a2ui)
(require 'cl-lib)

(declare-function vui--rerender-instance "vui" (instance))
(declare-function vui-instance-buffer "vui" (instance))

(defvar a2ui-live-canvas-chart-hz 30
  "Ticks a second, or nil to tick only when told (tests).")

(defvar a2ui-live-canvas-chart-seconds 30
  "Seconds the feed runs before it stops and reports, or nil for no end.")

(defvar a2ui-live-canvas-chart--now #'float-time
  "Function returning the time in seconds, for windows and run length.
The header's statistics cover one-second windows by it, and the run
stops by it.  Tests bind it; stages are always timed with `float-time'.")

(defconst a2ui-live-canvas-chart--surface "live-canvas")
(defconst a2ui-live-canvas-chart--report-buffer "*a2ui live canvas report*")

(defconst a2ui-live-canvas-chart--charts
  ;; (TITLE PATH SIZE)
  '(("1,000-point line" "/line" 1000)
    ("5,000-point scatter" "/scatter" 5000)
    ("120-sample area" "/area" 120))
  "The charts, their data paths and their row counts.")

(defconst a2ui-live-canvas-chart--line-step 4 "Samples the line slides a tick.")
(defconst a2ui-live-canvas-chart--scatter-step 250 "Scatter points moved a tick.")

(defconst a2ui-live-canvas-chart--stages '(write render scene paint refresh)
  "The stages timed, in the order they are shown.")

(cl-defstruct (a2ui-live-canvas-chart-run (:constructor a2ui-live-canvas-chart--run) (:copier nil))
  session buffer timer stopped
  (tick 0) (seed 20261116)
  line scatter area                     ; the rows, as vectors
  (sample 0)                            ; the next line and area sample
  (moved 0)                             ; the next scatter point to move
  started                               ; when the totals started
  (first-tick 0)                        ; the tick they started at
  window-start                          ; when the window of the header began
  (window (make-hash-table :test 'equal)) ; (STAGE . CHART) -> (SECONDS . COUNT), this second
  (totals (make-hash-table :test 'equal)) ; the same, since the start
  (modes (make-hash-table :test 'equal))  ; CHART -> `canvas' or `svg', as last drawn
  header)                               ; the header line's statistics

(defvar a2ui-live-canvas-chart--current nil
  "The run on screen.")

;;;; Data

(defun a2ui-live-canvas-chart--rand (run)
  "Return the next pseudo-random float in [0, 1) of RUN."
  (setf (a2ui-live-canvas-chart-run-seed run)
        (mod (+ (* (a2ui-live-canvas-chart-run-seed run) 1103515245) 12345) 2147483648))
  (/ (a2ui-live-canvas-chart-run-seed run) 2147483648.0))

(defun a2ui-live-canvas-chart--line-row (run i)
  "Return sample I of RUN's line."
  (a2ui-obj "t" i "v" (+ 50 (* 25 (sin (/ i 40.0))) (* 12 (sin (/ i 7.3)))
                         (* 8 (- (a2ui-live-canvas-chart--rand run) 0.5)))))

(defun a2ui-live-canvas-chart--area-row (run i)
  "Return sample I of RUN's area."
  (a2ui-obj "t" i "v" (+ 40 (* 30 (+ 0.5 (* 0.5 (sin (/ i 15.0)))))
                         (* 10 (a2ui-live-canvas-chart--rand run)))))

(defun a2ui-live-canvas-chart--scatter-row (run k)
  "Return scatter point K of RUN at this tick: one of two drifting clusters."
  (let* ((tick (a2ui-live-canvas-chart-run-tick run))
         (spread (lambda () (* 12 (- (+ (a2ui-live-canvas-chart--rand run)
                                        (a2ui-live-canvas-chart--rand run)
                                        (a2ui-live-canvas-chart--rand run))
                                     1.5))))
         (cx (if (cl-oddp k) (+ 30 (* 10 (cos (/ tick 50.0)))) 70))
         (cy (if (cl-oddp k) (+ 40 (* 10 (sin (/ tick 50.0)))) (+ 60 (* 15 (sin (/ tick 30.0)))))))
    (a2ui-obj "x" (min 100 (max 0 (+ cx (funcall spread))))
              "y" (min 100 (max 0 (+ cy (funcall spread)))))))

(defun a2ui-live-canvas-chart--slide (rows new)
  "Return ROWS less as many rows at the front as NEW has, then NEW."
  (vconcat (cl-subseq rows (min (length rows) (length new))) new))

(defun a2ui-live-canvas-chart--advance (run)
  "Move RUN's data on by one tick."
  (cl-incf (a2ui-live-canvas-chart-run-tick run))
  (let ((line nil) (area nil))
    (dotimes (_ a2ui-live-canvas-chart--line-step)
      (push (a2ui-live-canvas-chart--line-row run (a2ui-live-canvas-chart-run-sample run)) line)
      (when (null area)
        (push (a2ui-live-canvas-chart--area-row run (a2ui-live-canvas-chart-run-sample run)) area))
      (cl-incf (a2ui-live-canvas-chart-run-sample run)))
    (setf (a2ui-live-canvas-chart-run-line run)
          (a2ui-live-canvas-chart--slide (a2ui-live-canvas-chart-run-line run) (nreverse line))
          (a2ui-live-canvas-chart-run-area run)
          (a2ui-live-canvas-chart--slide (a2ui-live-canvas-chart-run-area run) area)))
  (let ((scatter (copy-sequence (a2ui-live-canvas-chart-run-scatter run))))
    (dotimes (_ a2ui-live-canvas-chart--scatter-step)
      (let ((k (a2ui-live-canvas-chart-run-moved run)))
        (aset scatter k (a2ui-live-canvas-chart--scatter-row run k))
        (setf (a2ui-live-canvas-chart-run-moved run) (% (1+ k) (length scatter)))))
    (setf (a2ui-live-canvas-chart-run-scatter run) scatter)))

(defun a2ui-live-canvas-chart--fill (run)
  "Give RUN full windows of data to start from."
  (let ((line (make-vector 1000 nil)) (area (make-vector 120 nil)) (scatter (make-vector 5000 nil)))
    (dotimes (i 1000)
      (aset line i (a2ui-live-canvas-chart--line-row run i))
      (when (< i 120) (aset area i (a2ui-live-canvas-chart--area-row run (+ i 880)))))
    (dotimes (k 5000) (aset scatter k (a2ui-live-canvas-chart--scatter-row run k)))
    (setf (a2ui-live-canvas-chart-run-line run) line
          (a2ui-live-canvas-chart-run-area run) area
          (a2ui-live-canvas-chart-run-scatter run) scatter
          (a2ui-live-canvas-chart-run-sample run) 1000)))

(defun a2ui-live-canvas-chart--components ()
  "Return the surface's components, as JSON."
  (a2ui-json-parse
   "[
 {\"id\":\"root\",\"component\":\"Column\",\"children\":[\"title\",\"line\",\"scatter\",\"area\"]},
 {\"id\":\"title\",\"component\":\"Text\",\"variant\":\"h3\",\"text\":\"Three charts at 30 Hz (fps and stage costs in the header line)\"},
 {\"id\":\"line\",\"component\":\"Chart\",\"title\":\"1,000-point line\",\"width\":640,\"height\":320,\"data\":{\"path\":\"/line\"},
  \"spec\":{\"mark\":\"line\",
           \"encoding\":{\"x\":{\"field\":\"t\",\"type\":\"quantitative\",\"title\":\"Sample\"},
                       \"y\":{\"field\":\"v\",\"type\":\"quantitative\",\"title\":\"Value\",\"scale\":{\"domain\":[0,100]}}}}},
 {\"id\":\"scatter\",\"component\":\"Chart\",\"title\":\"5,000-point scatter\",\"width\":640,\"height\":320,\"data\":{\"path\":\"/scatter\"},
  \"spec\":{\"mark\":{\"type\":\"point\",\"filled\":true,\"size\":9},
           \"encoding\":{\"x\":{\"field\":\"x\",\"type\":\"quantitative\",\"scale\":{\"domain\":[0,100]}},
                       \"y\":{\"field\":\"y\",\"type\":\"quantitative\",\"scale\":{\"domain\":[0,100]}}}}},
 {\"id\":\"area\",\"component\":\"Chart\",\"title\":\"120-sample area\",\"width\":640,\"height\":100,\"data\":{\"path\":\"/area\"},
  \"spec\":{\"mark\":\"area\",
           \"encoding\":{\"x\":{\"field\":\"t\",\"type\":\"quantitative\",\"axis\":null},
                       \"y\":{\"field\":\"v\",\"type\":\"quantitative\",\"axis\":null,\"scale\":{\"domain\":[0,100]}}}}}]"))

;;;; Timing

(defvar a2ui-live-canvas-chart--stack nil
  "The stages being timed, innermost first, each (STAGE . CHILD-SECONDS).")

(defvar a2ui-live-canvas-chart--owners (make-hash-table :test 'eq :weakness 'key)
  "Scenes, and the pixel vectors painted from them, -> their chart's title.")

(defun a2ui-live-canvas-chart--add (table key seconds)
  "Add SECONDS, one more time, to KEY of TABLE."
  (let ((cell (or (gethash key table) (puthash key (cons 0.0 0) table))))
    (setcar cell (+ (car cell) seconds))
    (setcdr cell (1+ (cdr cell)))))

(defun a2ui-live-canvas-chart--time (stage chart fn &rest args)
  "Call FN with ARGS, and record its time as STAGE of CHART.
Only the time spent outside the stages timed inside it is recorded,
so a render's time leaves out its scenes, paints and refreshes."
  (let ((run a2ui-live-canvas-chart--current))
    (if (or (null run) (a2ui-live-canvas-chart-run-stopped run))
        (apply fn args)
      (let ((frame (cons stage 0.0))
            (start (float-time)))
        (push frame a2ui-live-canvas-chart--stack)
        (unwind-protect (apply fn args)
          (pop a2ui-live-canvas-chart--stack)
          (let ((total (- (float-time) start)))
            (when a2ui-live-canvas-chart--stack
              (cl-incf (cdr (car a2ui-live-canvas-chart--stack)) total))
            (let ((self (- total (cdr frame))))
              (a2ui-live-canvas-chart--add (a2ui-live-canvas-chart-run-window run) (cons stage chart) self)
              (a2ui-live-canvas-chart--add (a2ui-live-canvas-chart-run-totals run) (cons stage chart) self))))))))

(defun a2ui-live-canvas-chart--ours (title)
  "Return TITLE when it is one of this example's charts' titles."
  (and (assoc title a2ui-live-canvas-chart--charts) title))

(defun a2ui-live-canvas-chart--around-scene (fn spec rows width height theme &rest keys)
  "Time FN, `a2ui-chart-scene', on SPEC, ROWS, WIDTH, HEIGHT, THEME and KEYS."
  (if-let* ((chart (a2ui-live-canvas-chart--ours (plist-get keys :title)))
            (run a2ui-live-canvas-chart--current))
      (let ((scene (apply #'a2ui-live-canvas-chart--time 'scene chart fn spec rows width height theme keys)))
        (puthash scene chart a2ui-live-canvas-chart--owners)
        (puthash chart (if (plist-get keys :canvas) 'canvas 'svg) (a2ui-live-canvas-chart-run-modes run))
        scene)
    (apply fn spec rows width height theme keys)))

(defun a2ui-live-canvas-chart--around-paint (fn scene raster &rest more)
  "Time FN, `a2ui-chart-paint', on SCENE, RASTER and MORE."
  (if-let* ((chart (gethash scene a2ui-live-canvas-chart--owners)))
      (progn
        (puthash (a2ui-raster-pixels raster) chart a2ui-live-canvas-chart--owners)
        (apply #'a2ui-live-canvas-chart--time 'paint chart fn scene raster more))
    (apply fn scene raster more)))

(defun a2ui-live-canvas-chart--around-refresh (fn spec)
  "Time FN, `a2ui-emacs--canvas-refresh', on SPEC."
  (if-let* ((chart (gethash (plist-get (cdr spec) :data) a2ui-live-canvas-chart--owners)))
      (a2ui-live-canvas-chart--time 'refresh chart fn spec)
    (funcall fn spec)))

(defun a2ui-live-canvas-chart--around-render (fn instance)
  "Time FN, vui's re-render, of INSTANCE."
  (let ((run a2ui-live-canvas-chart--current))
    (if (and run (eq (vui-instance-buffer instance) (a2ui-live-canvas-chart-run-buffer run)))
        (a2ui-live-canvas-chart--time 'render nil fn instance)
      (funcall fn instance))))

(defconst a2ui-live-canvas-chart--advice
  '((a2ui-chart-scene . a2ui-live-canvas-chart--around-scene)
    (a2ui-chart-paint . a2ui-live-canvas-chart--around-paint)
    (a2ui-emacs--canvas-refresh . a2ui-live-canvas-chart--around-refresh)
    (vui--rerender-instance . a2ui-live-canvas-chart--around-render))
  "The functions timed, and the advice that times them.")

(defun a2ui-live-canvas-chart--instrument (on)
  "Time the stages when ON, and stop timing them otherwise."
  (pcase-dolist (`(,symbol . ,advice) a2ui-live-canvas-chart--advice)
    (if on
        (advice-add symbol :around advice)
      (advice-remove symbol advice))))

;;;; Statistics

(defun a2ui-live-canvas-chart--sum (table stage &optional count)
  "Return the seconds of STAGE in TABLE, over every chart.
With COUNT, return the number of times instead."
  (let ((sum 0))
    (maphash (lambda (key cell)
               (when (eq (car key) stage)
                 (cl-incf sum (if count (cdr cell) (car cell)))))
             table)
    sum))

(defun a2ui-live-canvas-chart--short (title)
  "Return the last word of chart TITLE."
  (car (last (split-string title))))

(defun a2ui-live-canvas-chart--statistics (run seconds)
  "Return the header statistics of RUN's window, SECONDS long."
  (let* ((window (a2ui-live-canvas-chart-run-window run))
         (frames (max 1 (a2ui-live-canvas-chart--sum window 'render t))))
    (concat
     (mapconcat (lambda (chart)
                  (let ((title (car chart)))
                    (format "%s %.0f fps %s" (a2ui-live-canvas-chart--short title)
                            (/ (cdr (gethash (cons 'scene title) window '(0 . 0))) seconds)
                            (gethash title (a2ui-live-canvas-chart-run-modes run) "-"))))
                a2ui-live-canvas-chart--charts "  ")
     "  │ ms/frame "
     (mapconcat (lambda (stage)
                  (format "%s %.1f" stage
                          (/ (* 1000 (a2ui-live-canvas-chart--sum window stage)) frames)))
                a2ui-live-canvas-chart--stages " "))))

(defun a2ui-live-canvas-chart--roll (run now)
  "Turn RUN's window into its header statistics once a second has passed by NOW."
  (let ((seconds (- now (a2ui-live-canvas-chart-run-window-start run))))
    (when (>= seconds 1)
      (setf (a2ui-live-canvas-chart-run-header run) (a2ui-live-canvas-chart--statistics run seconds)
            (a2ui-live-canvas-chart-run-window-start run) now)
      (clrhash (a2ui-live-canvas-chart-run-window run))
      (when (buffer-live-p (a2ui-live-canvas-chart-run-buffer run))
        (with-current-buffer (a2ui-live-canvas-chart-run-buffer run)
          (force-mode-line-update))))))

(defun a2ui-live-canvas-chart--header ()
  "Return the header line of the example's buffer."
  (concat (a2ui-vui--header-line)
          (if-let* ((run a2ui-live-canvas-chart--current)
                    (stats (a2ui-live-canvas-chart-run-header run)))
              (concat "  │ " stats)
            "  │ measuring…")))

(defun a2ui-live-canvas-chart-report-text (run)
  "Return the per-chart stage costs of RUN since it started, as text."
  (let* ((totals (a2ui-live-canvas-chart-run-totals run))
         (elapsed (max 1e-6 (- (or (a2ui-live-canvas-chart-run-stopped run) (funcall a2ui-live-canvas-chart--now))
                               (a2ui-live-canvas-chart-run-started run))))
         (frames (a2ui-live-canvas-chart--sum totals 'render t))
         (mean (lambda (key)
                 (let ((cell (gethash key totals)))
                   (if (and cell (> (cdr cell) 0))
                       (format "%7.2f" (/ (* 1000 (car cell)) (cdr cell)))
                     "      -")))))
    (concat
     "a2ui live canvas report\n\n"
     (format "Emacs %s, %s, frame-scale-factor %s, %s\n"
             emacs-version (or window-system "batch")
             (if (fboundp 'frame-scale-factor) (frame-scale-factor) "-")
             (if (and (fboundp 'subr-native-elisp-p)
                      (subr-native-elisp-p (symbol-function 'a2ui-raster-disc)))
                 "native code" "byte code or interpreted"))
     (let ((ticks (- (a2ui-live-canvas-chart-run-tick run) (a2ui-live-canvas-chart-run-first-tick run))))
       (format "%.1f s, %d ticks (%.1f Hz), %d renders (%.1f a second)\n"
               elapsed ticks (/ ticks elapsed) frames (/ frames elapsed)))
     (format "render, without the stages below: %s ms a render\n\n"
             (string-trim (funcall mean '(render))))
     "chart                   mode    fps   write   scene   paint refresh  (ms each)\n"
     (mapconcat (lambda (chart)
                  (let ((title (car chart)))
                    (format "%-22s  %-6s %5.1f %s %s %s %s"
                            title (gethash title (a2ui-live-canvas-chart-run-modes run) "-")
                            (/ (cdr (gethash (cons 'scene title) totals '(0 . 0))) elapsed)
                            (funcall mean (cons 'write title))
                            (funcall mean (cons 'scene title))
                            (funcall mean (cons 'paint title))
                            (funcall mean (cons 'refresh title)))))
                a2ui-live-canvas-chart--charts "\n")
     "\n")))

(defun a2ui-live-canvas-chart-restart-totals (run)
  "Start RUN's totals again from now, as after a warm-up."
  (clrhash (a2ui-live-canvas-chart-run-totals run))
  (setf (a2ui-live-canvas-chart-run-started run) (funcall a2ui-live-canvas-chart--now)
        (a2ui-live-canvas-chart-run-first-tick run) (a2ui-live-canvas-chart-run-tick run)))

(defun a2ui-live-canvas-chart-report ()
  "Show the stage costs of the current or last run."
  (interactive)
  (unless a2ui-live-canvas-chart--current (user-error "No live canvas chart has run"))
  (with-current-buffer (get-buffer-create a2ui-live-canvas-chart--report-buffer)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (a2ui-live-canvas-chart-report-text a2ui-live-canvas-chart--current)))
    (display-buffer (current-buffer))))

;;;; Running

(defun a2ui-live-canvas-chart-tick (run)
  "Move RUN's data on by one tick and write it to the charts with `a2ui-set'."
  (unless (a2ui-live-canvas-chart-run-stopped run)
    (if (not (buffer-live-p (a2ui-live-canvas-chart-run-buffer run)))
        (a2ui-live-canvas-chart--stop run)
      (a2ui-live-canvas-chart--advance run)
      (let ((surface (a2ui-session-surface (a2ui-live-canvas-chart-run-session run)
                                           a2ui-live-canvas-chart--surface)))
        (pcase-dolist (`(,title ,path ,_) a2ui-live-canvas-chart--charts)
          (a2ui-live-canvas-chart--time
           'write title #'a2ui-set surface path
           (pcase path
             ("/line" (a2ui-live-canvas-chart-run-line run))
             ("/scatter" (a2ui-live-canvas-chart-run-scatter run))
             (_ (a2ui-live-canvas-chart-run-area run))))))
      (let ((now (funcall a2ui-live-canvas-chart--now)))
        (a2ui-live-canvas-chart--roll run now)
        (when (and a2ui-live-canvas-chart-seconds
                   (>= (- now (a2ui-live-canvas-chart-run-started run)) a2ui-live-canvas-chart-seconds))
          (a2ui-live-canvas-chart--stop run)
          (a2ui-live-canvas-chart-report))))))

(defun a2ui-live-canvas-chart--stop (run)
  "Stop RUN's feed and its timing."
  (when (timerp (a2ui-live-canvas-chart-run-timer run))
    (cancel-timer (a2ui-live-canvas-chart-run-timer run)))
  (unless (a2ui-live-canvas-chart-run-stopped run)
    (setf (a2ui-live-canvas-chart-run-stopped run) (funcall a2ui-live-canvas-chart--now)))
  (setf (a2ui-live-canvas-chart-run-timer run) nil)
  (a2ui-live-canvas-chart--instrument nil))

(defun a2ui-live-canvas-chart-stop ()
  "Stop the live canvas chart's feed; its report stays."
  (interactive)
  (when a2ui-live-canvas-chart--current
    (a2ui-live-canvas-chart--stop a2ui-live-canvas-chart--current)))

(defun a2ui-live-canvas-chart-start (&optional session)
  "Start the three charts on SESSION, a new one by default; return the run."
  (when a2ui-live-canvas-chart--current
    (a2ui-live-canvas-chart--stop a2ui-live-canvas-chart--current))
  (let* ((run (a2ui-live-canvas-chart--run))
         (session (or session
                      (let ((s (a2ui-session-create :name "live-canvas")))
                        (a2ui-vui-attach s)
                        s)))
         (send (lambda (type body)
                 (puthash "surfaceId" a2ui-live-canvas-chart--surface body)
                 (a2ui-apply-message session (a2ui-obj "version" "v0.9" type body)))))
    (setf (a2ui-live-canvas-chart-run-session run) session
          a2ui-live-canvas-chart--current run)
    (a2ui-live-canvas-chart--fill run)
    (funcall send "createSurface" (a2ui-obj "catalogId" a2ui-emacs-catalog-id))
    (funcall send "updateComponents" (a2ui-obj "components" (a2ui-live-canvas-chart--components)))
    (let ((buffer (car (a2ui-vui--view session a2ui-live-canvas-chart--surface))))
      (setf (a2ui-live-canvas-chart-run-buffer run) buffer)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (setq header-line-format '(:eval (a2ui-live-canvas-chart--header)))
          (add-hook 'kill-buffer-hook
                    (lambda () (a2ui-live-canvas-chart--stop run)) nil t))))
    (a2ui-live-canvas-chart--instrument t)
    (setf (a2ui-live-canvas-chart-run-started run) (funcall a2ui-live-canvas-chart--now)
          (a2ui-live-canvas-chart-run-window-start run) (funcall a2ui-live-canvas-chart--now))
    (when a2ui-live-canvas-chart-hz
      (setf (a2ui-live-canvas-chart-run-timer run)
            (run-at-time 0 (/ 1.0 a2ui-live-canvas-chart-hz)
                         #'a2ui-live-canvas-chart-tick run)))
    run))

(defun a2ui-example-live-canvas-chart ()
  "Show three charts fed at 30 Hz, with their frame rates and stage costs."
  (interactive)
  (a2ui-live-canvas-chart-start)
  nil)

(provide 'live-canvas-chart)
;;; live-canvas-chart.el ends here
