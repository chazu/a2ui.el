;;; canvas-probe.el --- Probe Emacs 32 canvas images by hand -*- lexical-binding: t; -*-

;;; Commentary:

;; Ticket C1 of docs/design/canvas.md.  The canvas design rests on
;; questions that only a real Emacs 32 GUI frame can answer, mostly on
;; the NS (macOS) port.  This script asks them:
;;
;;   (load "/path/to/a2ui.el/examples/canvas-probe.el")
;;   M-x a2ui-canvas-probe
;;
;; It needs nothing else from a2ui.  It fills one buffer with a case per
;; question and walks through them.  Visual questions are put to you as
;; y/n questions in the minibuffer; measurable ones are measured.  At
;; the end, a report buffer has one PASS, FAIL or SKIP line per
;; question, with the measured values under it.  C-g stops the probe
;; early and still writes the report, with SKIP for what was not asked.
;;
;; The questions:
;; 1. Does :scale 0.5 survive the first draw, and later
;;    `canvas-refresh' calls?  (On NS the code suggests it does not.)
;; 2. Do :map areas give a hand pointer and a help-echo on a canvas,
;;    and is a function-valued help-echo on one area called again on
;;    each mouse motion?
;; 3. What does `posn-object-x-y' give for a click, and is `posn-image'
;;    `eq' to the spec?
;; 4. Is a three-line sliced layout (a frame SVG cut around a canvas)
;;    seamless, also with `line-spacing' 0.2 and with text scaled +1?
;; 5. Does alpha show?
;; 6. What rate does `canvas-refresh' reach from a 33 ms timer at
;;    640x320 and 1280x640?
;;
;; Keep tooltips on (`tooltip-mode'), and keep your hands off the
;; keyboard and mouse during the frame-rate runs, which take three
;; seconds each.
;;
;; Without canvas images (before Emacs 32, a build without them, or a
;; terminal frame), the command says so and does nothing.

;;; Code:

(require 'cl-lib)
(require 'face-remap)
(require 'seq)

(declare-function canvas-refresh "image.c" (image &optional reload-data))

(defconst a2ui-canvas-probe--buffer "*a2ui canvas probe*"
  "The buffer holding the cases.")

(defconst a2ui-canvas-probe--report-buffer "*a2ui canvas probe report*"
  "The buffer the report is written to.")

(defconst a2ui-canvas-probe--questions
  '((scale-first-draw . ":scale 0.5 survives the first draw")
    (scale-refresh . ":scale 0.5 survives later canvas-refresh calls")
    (map-hover . ":map areas on a canvas give a hand pointer and help-echo")
    (echo-seen . "a function help-echo on one area updates as the mouse moves (seen)")
    (echo-calls . "a function help-echo on one area is called again on motion (counted)")
    (posn-image . "posn-image of a click is eq to the canvas spec")
    (posn-object-x-y . "posn-object-x-y of a click is in canvas pixels")
    (slices-plain . "a three-line sliced layout is seamless")
    (slices-line-spacing . "a three-line sliced layout is seamless with line-spacing 0.2")
    (slices-text-scale . "a three-line sliced layout is seamless with text-scale-adjust +1")
    (fps-640x320 . "canvas-refresh from a 33 ms timer reaches 27 fps at 640x320")
    (fps-1280x640 . "canvas-refresh from a 33 ms timer reaches 27 fps at 1280x640")
    (alpha . "alpha shows on a canvas"))
  "The questions, in report order, as (ID . STATEMENT).
PASS means the statement held.")

(defconst a2ui-canvas-probe--min-fps 27
  "The frame rate that counts as keeping up with a 33 ms timer.")

(defconst a2ui-canvas-probe--fps-seconds 3
  "How long each frame-rate run lasts, in seconds.")

;; Opaque ARGB colours.
(defconst a2ui-canvas-probe--blue #xFF2B5CA8)
(defconst a2ui-canvas-probe--light #xFF8FB3E8)
(defconst a2ui-canvas-probe--red #xFFD62728)
(defconst a2ui-canvas-probe--green #xFF2CA02C)
(defconst a2ui-canvas-probe--teal #xFF138D90)
(defconst a2ui-canvas-probe--white #xFFFFFFFF)

(defvar a2ui-canvas-probe--results nil
  "The answers so far, newest first, as (ID STATUS DETAIL...).
STATUS is `pass' or `fail'; each DETAIL is a string.")

(defvar a2ui-canvas-probe--echo-log nil
  "The canvas positions the function help-echo was called at, newest first.")

;;;; Availability

(defun a2ui-canvas-probe--unavailable-reason ()
  "Return why this frame cannot run the probe, or nil when it can.
`image-type-available-p' alone is not enough: it is t in batch on a
GUI build, so the frame must also be able to show images."
  (cond ((not (fboundp 'canvas-refresh))
         "this Emacs has no `canvas-refresh' (canvas images are new in Emacs 32)")
        ((not (image-type-available-p 'canvas))
         "this Emacs has no canvas image type")
        ((not (display-images-p))
         "this frame cannot show images (run it in an Emacs 32 GUI frame)")))

;;;; Pixels and specs

(defun a2ui-canvas-probe--rect (pixels width x y w h colour)
  "Fill the W by H rectangle at X, Y of PIXELS with COLOUR.
PIXELS is a raster WIDTH pixels wide.  The rectangle is clipped to it.
Return PIXELS."
  (let ((x0 (max 0 x)) (y0 (max 0 y))
        (x1 (min width (+ x w))) (y1 (min (/ (length pixels) width) (+ y h))))
    (cl-loop for row from y0 below y1
             do (cl-loop for i from (+ (* row width) x0) below (+ (* row width) x1)
                         do (aset pixels i colour)))
    pixels))

(defun a2ui-canvas-probe--spec (width height pixels &rest props)
  "Return a fresh canvas spec of WIDTH by HEIGHT showing PIXELS.
PROPS are added to it, and :scale 1, :ascent center and
:transform-smoothing nil unless PROPS give them.  The spec is built by
hand, as the design says: `create-image' would add :scale default.
Every spec gets an uninterned :id, so no two are `equal'."
  (dolist (default '((:scale . 1) (:ascent . center) (:transform-smoothing)))
    (unless (plist-member props (car default))
      (setq props (append props (list (car default) (cdr default))))))
  (append (list 'image :type 'canvas :id (make-symbol "a2ui-canvas-probe")
                :data-width width :data-height height :data pixels)
          props))

(defun a2ui-canvas-probe--refresh (spec)
  "Copy SPEC's :data into its canvas and redraw it."
  (canvas-refresh spec t))

(defun a2ui-canvas-probe--size (spec)
  "Return SPEC's `image-size' in pixels, or the error it signals."
  (condition-case err (image-size spec t) (error err)))

(defun a2ui-canvas-probe--image (spec &optional face)
  "Return a one-character string displaying SPEC, in FACE if given."
  (propertize " " 'display spec 'rear-nonsticky t 'face face))

;;;; The cases

(defun a2ui-canvas-probe--scale-pattern (pixels width k fill)
  "Paint the :scale test pattern into PIXELS, WIDTH pixels wide.
K is canvas pixels per logical pixel; FILL is the background.  The
pattern is a red border and cross, 2 logical pixels thick, and a green
square in the bottom-right quarter, so a picture clipped to its
top-left quarter shows at a glance."
  (let* ((height (/ (length pixels) width))
         (b (* 2 k))
         (red a2ui-canvas-probe--red))
    (fillarray pixels fill)
    (dolist (r `((0 0 ,width ,b) (0 ,(- height b) ,width ,b)
                 (0 0 ,b ,height) (,(- width b) 0 ,b ,height)
                 (,(- (/ width 2) k) 0 ,b ,height) (0 ,(- (/ height 2) k) ,width ,b)))
      (apply #'a2ui-canvas-probe--rect pixels width (append r (list red))))
    (a2ui-canvas-probe--rect pixels width (- width (* 30 k)) (- height (* 30 k))
                             (* 20 k) (* 20 k) a2ui-canvas-probe--green)))

(defun a2ui-canvas-probe--echo (&rest _)
  "Return the help-echo of hover area B, and log where the mouse is.
The position is the mouse's, in the hovered image's pixels."
  (let* ((mouse (mouse-pixel-position))
         (posn (and (cadr mouse) (posn-at-x-y (cadr mouse) (cddr mouse) (car mouse))))
         (xy (and posn (posn-object-x-y posn))))
    (push xy a2ui-canvas-probe--echo-log)
    (format "a2ui probe: area B (a function help-echo), call %d, at %S"
            (length a2ui-canvas-probe--echo-log) xy)))

(defun a2ui-canvas-probe--hover-spec ()
  "Return a 320x80 canvas with two :map areas, A and B."
  (let* ((w 320) (h 80) (half (/ w 2))
         (pixels (make-vector (* w h) a2ui-canvas-probe--light)))
    (a2ui-canvas-probe--rect pixels w half 0 half h a2ui-canvas-probe--blue)
    (a2ui-canvas-probe--spec
     w h pixels
     :map `(((rect . ((0 . 0) . (,half . ,h))) a2ui-probe-a
             (help-echo "a2ui probe: area A (a string help-echo)" pointer hand))
            ((rect . ((,half . 0) . (,w . ,h))) a2ui-probe-b
             (help-echo a2ui-canvas-probe--echo pointer hand))))))

(defconst a2ui-canvas-probe--target '(60 . 30)
  "The canvas pixel at the centre of the click target.")

(defun a2ui-canvas-probe--click-spec ()
  "Return a 240x80 canvas with a red 11x11 square at the click target."
  (let* ((w 240) (h 80) (pixels (make-vector (* w h) a2ui-canvas-probe--blue)))
    (a2ui-canvas-probe--rect pixels w (- (car a2ui-canvas-probe--target) 5)
                             (- (cdr a2ui-canvas-probe--target) 5) 11 11
                             a2ui-canvas-probe--red)
    (a2ui-canvas-probe--spec w h pixels)))

(defun a2ui-canvas-probe--alpha-spec ()
  "Return a 240x60 canvas: red at alpha 255, 128 and 0, left to right."
  (let* ((w 240) (h 60) (third (/ w 3)) (pixels (make-vector (* w h) 0)))
    (a2ui-canvas-probe--rect pixels w 0 0 third h #xFFCC0000)
    (a2ui-canvas-probe--rect pixels w third 0 third h #x80CC0000)
    (a2ui-canvas-probe--rect pixels w (* 2 third) 0 third h #x00CC0000)
    (a2ui-canvas-probe--spec w h pixels)))

(defconst a2ui-canvas-probe--grid 20
  "The spacing of the white grid lines in the sliced layout.")

(defun a2ui-canvas-probe--frame-image (width height)
  "Return the frame image of the sliced layout, WIDTH by HEIGHT.
It is blue with a white grid, as an SVG when SVG is available, as the
design's frame is, and as a canvas otherwise."
  (let ((g a2ui-canvas-probe--grid))
    (if (image-type-available-p 'svg)
        (create-image
         (concat
          (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d' shape-rendering='crispEdges'><rect width='%d' height='%d' fill='#2b5ca8'/>"
                  width height width height)
          (mapconcat (lambda (x) (format "<rect x='%d' y='0' width='1' height='%d' fill='#ffffff'/>" x height))
                     (number-sequence 0 (1- width) g) "")
          (mapconcat (lambda (y) (format "<rect x='0' y='%d' width='%d' height='1' fill='#ffffff'/>" y width))
                     (number-sequence 0 (1- height) g) "")
          "</svg>")
         'svg t :scale 1 :ascent 'center)
      (a2ui-canvas-probe--spec width height
                               (a2ui-canvas-probe--grid-pixels width height 0 0)))))

(defun a2ui-canvas-probe--grid-pixels (width height x0 y0)
  "Return WIDTH by HEIGHT pixels of the frame's grid, as seen from X0, Y0.
The grid lines fall where the frame's do, so they line up across a
seam when the tiles are placed right."
  (let ((pixels (make-vector (* width height) a2ui-canvas-probe--blue))
        (g a2ui-canvas-probe--grid))
    (dotimes (x width)
      (when (zerop (mod (+ x x0) g))
        (a2ui-canvas-probe--rect pixels width x 0 1 height a2ui-canvas-probe--white)))
    (dotimes (y height)
      (when (zerop (mod (+ y y0) g))
        (a2ui-canvas-probe--rect pixels width 0 y width 1 a2ui-canvas-probe--white)))
    pixels))

(defun a2ui-canvas-probe--slices ()
  "Return the sliced layout of design §5 for the current buffer.
The value is (LABEL WIDTH ROW-HEIGHTS).  LABEL is three lines: a slice
of the frame, then a slice, the canvas and a slice, then a slice.  The
top and bottom strips are exactly one default line tall, the minimum
the design allows, and the newlines inside LABEL have `line-spacing' 0."
  (let* ((strip (max 1 (ceiling (default-line-height))))
         (cw 240) (ch 120) (x0 40) (x1 (+ x0 cw)) (w (+ x1 40))
         (y0 strip) (y1 (+ y0 ch)) (h (+ y1 strip))
         (frame (a2ui-canvas-probe--frame-image w h))
         (canvas (a2ui-canvas-probe--spec cw ch (a2ui-canvas-probe--grid-pixels cw ch x0 y0)))
         (nl (propertize "\n" 'line-spacing 0))
         (slice (lambda (x y sw sh)
                  (a2ui-canvas-probe--image (list (list 'slice x y sw sh) frame)))))
    (list (concat (funcall slice 0 0 w y0) nl
                  (funcall slice 0 y0 x0 ch) (a2ui-canvas-probe--image canvas)
                  (funcall slice x1 y0 (- w x1) ch) nl
                  (funcall slice 0 y1 w (- h y1)))
          w (list y0 ch (- h y1)))))

;;;; The probe buffer

(defun a2ui-canvas-probe--heading (n title text)
  "Insert section N with TITLE and TEXT; return a marker at its start."
  (prog1 (copy-marker (point))
    (insert (propertize (format "%d. %s" n title) 'face 'bold) "\n"
            text "\n\n")))

(defun a2ui-canvas-probe--setup ()
  "Fill the probe buffer with the cases and return them as a plist."
  (let ((buffer (get-buffer-create a2ui-canvas-probe--buffer))
        (cases nil))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (kill-all-local-variables)
        (text-scale-set 0)
        (insert (propertize "a2ui canvas probe" 'face 'bold)
                " (docs/design/canvas.md, ticket C1)\n"
                "Answer in the minibuffer.  C-g stops and writes a partial report.\n\n")
        (let* ((w 160) (h 80)
               (ref-pixels (make-vector (* w h) 0))
               (big-pixels (make-vector (* 4 w h) 0))
               (ref (a2ui-canvas-probe--spec w h ref-pixels))
               (big (a2ui-canvas-probe--spec (* 2 w) (* 2 h) big-pixels :scale 0.5)))
          (a2ui-canvas-probe--scale-pattern ref-pixels w 1 a2ui-canvas-probe--blue)
          (a2ui-canvas-probe--scale-pattern big-pixels (* 2 w) 2 a2ui-canvas-probe--blue)
          (setq cases
                (list :scale (a2ui-canvas-probe--heading
                              1 ":scale"
                              "Left: 160x80 at :scale 1.  Right: 320x160 at :scale 0.5, the same pattern\nat twice the pixels.  Both should look the same.")
                      :ref ref :ref-pixels ref-pixels :big big :big-pixels big-pixels))
          (insert (a2ui-canvas-probe--image ref) "  " (a2ui-canvas-probe--image big) "\n\n"))
        (let ((hover (a2ui-canvas-probe--hover-spec)))
          (setq cases
                (append cases
                        (list :hover (a2ui-canvas-probe--heading
                                      2 "Hover"
                                      "Two :map areas: A (light, left) has a string help-echo, B (dark, right)\na function help-echo that counts its calls.")
                              :hover-spec hover)))
          (insert (a2ui-canvas-probe--image hover) "\n\n"))
        (let ((click (a2ui-canvas-probe--click-spec)))
          (setq cases
                (append cases
                        (list :click (a2ui-canvas-probe--heading
                                      3 "Clicks"
                                      (format "The red square is centred on canvas pixel %S."
                                              a2ui-canvas-probe--target))
                              :click-spec click)))
          (insert (a2ui-canvas-probe--image click) "\n\n"))
        (setq cases
              (append cases
                      (list :slices (a2ui-canvas-probe--heading
                                     4 "Sliced layout"
                                     "A blue frame with a white grid, cut into five slices over three lines\naround a canvas that continues the grid.  Seamless means no gaps, no\nlines of background and no broken grid lines."))))
        (let ((start (point-marker)))
          (insert (car (a2ui-canvas-probe--slices)))
          (setq cases (append cases (list :slices-start start
                                          :slices-end (point-marker))))
          (insert "\n\n"))
        (let ((alpha (a2ui-canvas-probe--alpha-spec)))
          (setq cases
                (append cases
                        (list :alpha (a2ui-canvas-probe--heading
                                      5 "Alpha"
                                      "Red at alpha 255, 128 and 0, left to right, over a gold background."))))
          (insert (a2ui-canvas-probe--image alpha '(:background "gold")) "\n\n"))
        (setq cases
              (append cases
                      (list :fps (a2ui-canvas-probe--heading
                                  6 "Frame rate"
                                  "A white bar moves across each canvas, refreshed from a 33 ms timer."))))
        (dolist (size '((640 . 320) (1280 . 640)))
          (let* ((pixels (make-vector (* (car size) (cdr size)) a2ui-canvas-probe--blue))
                 (spec (a2ui-canvas-probe--spec (car size) (cdr size) pixels))
                 (start (point-marker)))
            (insert (a2ui-canvas-probe--image spec) "\n\n")
            (setq cases (append cases (list (car size) (list spec pixels start))))))
        (goto-char (point-min))
        (setq buffer-read-only t)))
    (switch-to-buffer buffer)
    (delete-other-windows)
    cases))

;;;; Running it

(defun a2ui-canvas-probe--record (id status &rest details)
  "Record STATUS (`pass' or `fail') for question ID, with DETAILS."
  (push (cons id (cons status (delq nil details))) a2ui-canvas-probe--results))

(defun a2ui-canvas-probe--ask (id prompt &rest details)
  "Ask PROMPT as a y/n question and record the answer for ID with DETAILS."
  (let ((yes (y-or-n-p prompt)))
    (apply #'a2ui-canvas-probe--record id (if yes 'pass 'fail)
           (format "you answered %s" (if yes "y" "n"))
           details)))

(defun a2ui-canvas-probe--show (marker)
  "Scroll the selected window to MARKER and redisplay."
  (set-window-start (selected-window) marker)
  (set-window-point (selected-window) marker)
  (redisplay t))

(defun a2ui-canvas-probe--read-click (prompt)
  "Read events with PROMPT until a mouse click; return it.
Return nil when a key is pressed instead."
  (let (event)
    (while (progn (setq event (read-event prompt))
                  (cond ((eq event ?\C-g) (signal 'quit nil))
                        ((not (consp event)) (setq event nil))
                        ((memq 'click (event-modifiers event)) nil)
                        (t t))))
    event))

(defun a2ui-canvas-probe--wait (seconds)
  "Let timers run and redisplay happen for SECONDS, discarding input."
  (let ((end (+ (float-time) seconds)) event)
    (while (< (float-time) end)
      (setq event (read-event nil nil (max 0.001 (- end (float-time)))))
      (when (eq event ?\C-g) (signal 'quit nil)))))

(defun a2ui-canvas-probe--fps (spec pixels width)
  "Refresh SPEC from a 33 ms timer and return the measurements.
PIXELS, WIDTH pixels wide, is its :data.  Each tick moves a white bar
and calls `canvas-refresh' with RELOAD-DATA.  The value is a plist:
:fps (ticks per second), :ticks, :refresh-ms (mean time in
`canvas-refresh'), :worst-ms and :redisplays per second."
  (let* ((height (/ (length pixels) width))
         (ticks 0) (in-refresh 0.0) (worst 0.0) (redisplays 0)
         (count (lambda (&rest _) (cl-incf redisplays)))
         ;; A late repeating timer skips the missed ticks instead of
         ;; running them back to back without a redisplay between.
         (timer-max-repeats 1)
         (start (float-time))
         (timer (run-at-time
                 0 0.033
                 (lambda ()
                   (fillarray pixels a2ui-canvas-probe--blue)
                   (a2ui-canvas-probe--rect pixels width (mod (* 8 ticks) width) 0 20 height
                                            a2ui-canvas-probe--white)
                   (let ((t0 (float-time)))
                     (a2ui-canvas-probe--refresh spec)
                     (let ((dt (- (float-time) t0)))
                       (cl-incf in-refresh dt)
                       (setq worst (max worst dt))))
                   (cl-incf ticks)))))
    (add-hook 'pre-redisplay-functions count)
    (unwind-protect (a2ui-canvas-probe--wait a2ui-canvas-probe--fps-seconds)
      (cancel-timer timer)
      (remove-hook 'pre-redisplay-functions count))
    (let ((elapsed (- (float-time) start)))
      (list :fps (/ ticks elapsed) :ticks ticks
            :refresh-ms (/ (* 1000 in-refresh) (max ticks 1))
            :worst-ms (* 1000 worst)
            :redisplays (/ redisplays elapsed)))))

(defun a2ui-canvas-probe--rebuild-slices (cases)
  "Replace the sliced layout in CASES with one built for the buffer now.
Return the measured row heights and widths as a detail string."
  (let ((start (plist-get cases :slices-start))
        (end (plist-get cases :slices-end))
        (inhibit-read-only t)
        layout)
    (save-excursion
      (goto-char start)
      (delete-region start end)
      (insert (car (setq layout (a2ui-canvas-probe--slices))))
      (set-marker end (point)))
    (a2ui-canvas-probe--show (plist-get cases :slices))
    (let ((window (selected-window)) rows widths)
      (save-excursion
        (goto-char start)
        (dotimes (_ 3)
          (let ((size (window-text-pixel-size window (line-beginning-position)
                                              (line-end-position))))
            (push (car size) widths)
            (push (cdr size) rows))
          (forward-line 1)))
      (format "rows measure %S px for slices %S; widths %S px for %d (default-line-height %s)"
              (nreverse rows) (nth 2 layout) (nreverse widths) (nth 1 layout)
              (default-line-height)))))

(defun a2ui-canvas-probe--run (cases)
  "Walk through CASES, recording the answers."
  ;; 1. :scale
  (let ((ref (plist-get cases :ref)) (big (plist-get cases :big))
        (size (lambda (what spec) (format "image-size of the %s canvas: %S" what (a2ui-canvas-probe--size spec)))))
    (a2ui-canvas-probe--show (plist-get cases :scale))
    (a2ui-canvas-probe--ask
     'scale-first-draw
     "1. Do both images match: same size, red border on all 4 sides, red cross, green square? "
     (funcall size ":scale 1" ref) (funcall size ":scale 0.5" big))
    (let ((fills (list a2ui-canvas-probe--green a2ui-canvas-probe--blue a2ui-canvas-probe--teal)))
      (dotimes (i 9)
        (let ((fill (nth (mod i 3) fills)))
          (a2ui-canvas-probe--scale-pattern (plist-get cases :ref-pixels) 160 1 fill)
          (a2ui-canvas-probe--scale-pattern (plist-get cases :big-pixels) 320 2 fill)
          (a2ui-canvas-probe--refresh ref)
          (a2ui-canvas-probe--refresh big)
          (a2ui-canvas-probe--wait 0.1))))
    (a2ui-canvas-probe--ask
     'scale-refresh
     "1. After 9 refreshes (fill now teal), do both images still match? "
     (funcall size ":scale 0.5" big)))
  ;; 2. Hover
  (a2ui-canvas-probe--show (plist-get cases :hover))
  (a2ui-canvas-probe--ask
   'map-hover
   "2. Over area A (left), does the pointer become a hand and a tooltip say \"area A\"? "
   (format "tooltip-mode %s" (if (bound-and-true-p tooltip-mode) "on" "off")))
  (setq a2ui-canvas-probe--echo-log nil)
  (a2ui-canvas-probe--ask
   'echo-seen
   "2. Move slowly within area B (right) for a few seconds.  Did its tooltip's call count and position change? ")
  (let* ((log a2ui-canvas-probe--echo-log)
         (distinct (length (delete-dups (delq nil (copy-sequence log))))))
    (a2ui-canvas-probe--record
     'echo-calls (if (>= distinct 3) 'pass 'fail)
     (format "%d calls at %d distinct positions while you moved within B" (length log) distinct)
     (and log (format "last positions: %S" (seq-take log 5)))))
  ;; 3. Clicks
  (a2ui-canvas-probe--show (plist-get cases :click))
  (let* ((spec (plist-get cases :click-spec))
         (event (a2ui-canvas-probe--read-click
                 "3. Click the centre of the red square (any key skips) "))
         (posn (and event (event-start event))))
    (when posn
      (let ((image (posn-image posn))
            (xy (posn-object-x-y posn))
            (target a2ui-canvas-probe--target))
        (a2ui-canvas-probe--record
         'posn-image (if (eq image spec) 'pass 'fail)
         (cond ((eq image spec) nil)
               ((equal image spec) "posn-image is equal to the spec but not eq")
               (image (format "posn-image is another image: %.200S" image))
               (t "the click was not on an image"))
         (format "posn-area %S, posn-object-width-height %S"
                 (posn-area posn) (posn-object-width-height posn)))
        (a2ui-canvas-probe--record
         'posn-object-x-y
         (if (and (consp xy) (<= (abs (- (car xy) (car target))) 6)
                  (<= (abs (- (cdr xy) (cdr target))) 6))
             'pass 'fail)
         (format "posn-object-x-y %S for the target at %S (6 px tolerance)" xy target)
         (format "posn-x-y %S" (posn-x-y posn))))))
  ;; 4. Sliced layout
  (let ((detail (a2ui-canvas-probe--rebuild-slices cases)))
    (a2ui-canvas-probe--ask
     'slices-plain "4. Is the sliced picture seamless: no gaps, no stray lines, grid unbroken? "
     detail))
  (setq-local line-spacing 0.2)
  (let ((detail (a2ui-canvas-probe--rebuild-slices cases)))
    (a2ui-canvas-probe--ask
     'slices-line-spacing "4. With line-spacing 0.2 now, is the sliced picture still seamless? "
     detail))
  (kill-local-variable 'line-spacing)
  ;; `text-scale-set' does what `text-scale-adjust' +1 does, without
  ;; its transient keymap.
  (text-scale-set 1)
  (unwind-protect
      (let ((detail (a2ui-canvas-probe--rebuild-slices cases)))
        (a2ui-canvas-probe--ask
         'slices-text-scale "4. With the text scaled +1 now, is the sliced picture still seamless? "
         detail))
    (text-scale-set 0)
    (a2ui-canvas-probe--rebuild-slices cases))
  ;; 5. Alpha
  (a2ui-canvas-probe--show (plist-get cases :alpha))
  (a2ui-canvas-probe--ask
   'alpha "5. Is the middle third paler or orange, and the right third plain gold? ")
  ;; 6. Frame rate
  (dolist (size '((640 . 320) (1280 . 640)))
    (pcase-let* ((`(,spec ,pixels ,start) (plist-get cases (car size)))
                 (id (intern (format "fps-%dx%d" (car size) (cdr size)))))
      (a2ui-canvas-probe--show start)
      (message "6. Measuring the frame rate at %dx%d for %d s; hands off..."
               (car size) (cdr size) a2ui-canvas-probe--fps-seconds)
      (let ((m (a2ui-canvas-probe--fps spec pixels (car size))))
        (a2ui-canvas-probe--record
         id (if (>= (plist-get m :fps) a2ui-canvas-probe--min-fps) 'pass 'fail)
         (format "%.1f fps (%d ticks); canvas-refresh %.2f ms mean, %.2f ms worst; %.1f redisplays/s"
                 (plist-get m :fps) (plist-get m :ticks) (plist-get m :refresh-ms)
                 (plist-get m :worst-ms) (plist-get m :redisplays))))))
  (message nil))

;;;; The report

(defun a2ui-canvas-probe--environment ()
  "Return what the report should say about this Emacs, as (LABEL . VALUE)."
  `(("Emacs" . ,(format "%s (%s)%s" emacs-version system-configuration
                        (if (bound-and-true-p emacs-repository-version)
                            (format ", commit %s" emacs-repository-version) "")))
    ("window-system" . ,(format "%S" window-system))
    ("frame-scale-factor" . ,(if (fboundp 'frame-scale-factor)
                                 (format "%S" (frame-scale-factor))
                               "n/a"))
    ("image-scaling-factor" . ,(format "%S" image-scaling-factor))
    ("default-line-height" . ,(format "%S" (default-line-height)))
    ("svg" . ,(format "%S" (image-type-available-p 'svg)))
    ("date" . ,(format-time-string "%F %R"))))

(defun a2ui-canvas-probe--report (results environment)
  "Return the report text for RESULTS and ENVIRONMENT.
RESULTS is a list of (ID STATUS DETAIL...), newest first; a question
with no result is SKIP.  ENVIRONMENT is a list of (LABEL . VALUE)."
  (concat
   "a2ui canvas probe report (docs/design/canvas.md, ticket C1)\n\n"
   (mapconcat (lambda (e) (format "%s: %s\n" (car e) (cdr e))) environment "")
   "\n"
   (mapconcat
    (lambda (q)
      (let* ((r (alist-get (car q) results))
             (status (if r (car r) 'skip)))
        (concat (format "%-4s  %s\n" (upcase (symbol-name status)) (cdr q))
                (mapconcat (lambda (d) (concat "      " d "\n")) (cdr r) ""))))
    a2ui-canvas-probe--questions "")))

(defun a2ui-canvas-probe--write-report ()
  "Write the report buffer from the results so far and show it."
  (let ((buffer (get-buffer-create a2ui-canvas-probe--report-buffer))
        (text (a2ui-canvas-probe--report a2ui-canvas-probe--results
                                         (a2ui-canvas-probe--environment))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min))
        (special-mode)))
    (pop-to-buffer buffer)
    buffer))

;;;###autoload
(defun a2ui-canvas-probe ()
  "Probe this frame's canvas images and write a report.
Opens a buffer with one case per question of ticket C1 in
docs/design/canvas.md, asks you about what only eyes can judge,
measures the rest, and writes a pass/fail line per question to the
buffer \"*a2ui canvas probe report*\".  Return that buffer, or nil
when this Emacs has no canvas images, which it says."
  (interactive)
  (if-let* ((reason (a2ui-canvas-probe--unavailable-reason)))
      (progn (message "a2ui-canvas-probe: %s; nothing to probe" reason)
             nil)
    (setq a2ui-canvas-probe--results nil)
    (let ((cases (a2ui-canvas-probe--setup)))
      (condition-case nil
          (with-current-buffer a2ui-canvas-probe--buffer
            (a2ui-canvas-probe--run cases))
        (quit (message "a2ui-canvas-probe stopped; the report has the answers so far"))))
    (a2ui-canvas-probe--write-report)))

(provide 'canvas-probe)
;;; canvas-probe.el ends here
