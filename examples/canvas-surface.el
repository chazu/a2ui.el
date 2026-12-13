;;; canvas-surface.el --- Show an A2UI surface on canvas strips (Emacs 32) -*- lexical-binding: t; -*-

;;; Commentary:

;; A manual check of the canvas view (docs/canvas-renderer.md, story
;; R4).  It shows a tall surface on canvas strips in a real Emacs 32
;; GUI frame, changes its data model once a second, and lets you
;; scroll it.
;;
;; It needs the canvas module: run `make canvas-module' in the
;; checkout first.  Then, in an Emacs 32 GUI with vui installed:
;;
;;   (load "/path/to/a2ui.el/examples/canvas-surface.el")
;;   M-x a2ui-canvas-surface-demo
;;
;; Or from a shell, in a new frame:
;;
;;   emacs -Q -L /path/to/a2ui.el -L /path/to/vui \
;;     -l /path/to/a2ui.el/examples/canvas-surface.el \
;;     -f a2ui-canvas-surface-demo
;;
;; What to look for:
;;
;; 1. The surface fills the window up to 960 px, as one strip per
;;    line, with no seams between strips.
;; 2. Its colours and fonts follow your theme.  M-x load-theme
;;    repaints it.
;; 3. The "Ticks" row counts up for 30 s.  Only its strip repaints.
;; 4. C-v, M-v and the mouse wheel scroll it like lines.  The wheel
;;    scrolls also when the pointer is over a control.
;; 5. Resizing the window lays it out again at the new width.
;; 6. TAB and S-TAB move a focus ring in the `link' colour between
;;    the Name field, the check box and the Send button.  RET or SPC
;;    toggles the check box or presses Send.  Send prints its action,
;;    with the name and the check box's value, in the echo area.
;; 7. The pointer is a hand over the field, the check box and the
;;    button, and each shows a tooltip.  The control under the
;;    pointer gets a mark in the `highlight' colour.  A click on it
;;    does what RET does.
;; 8. A click in the Name field puts a caret there.  Type, and use
;;    C-a, C-k, C-y, M-y, C-/ and C-SPC as in any buffer: the value
;;    changes as you type, and the region shows in the `region'
;;    colour.  TAB leaves the field, RET presses Send, and C-g leaves
;;    it.  Try a dead key (Option-e, then e) for the input method.
;;
;; With the environment variable A2UI_CANVAS_CHECK set to a
;; directory, the demo checks itself instead: it reads pixels back
;; from the strips, counts the strips that a data change refreshes,
;; scrolls, moves the focus, clicks, hovers and turns the wheel at
;; real window positions (from `posn-at-x-y'), writes check.log in that directory
;; and exits with status 0 when every check passed.  Each step has a time limit, and the
;; log is written after every step.
;;
;; M-x a2ui-canvas-surface-bench times the GUI cases of section 1.2
;; of the design on the same surface, on the real frame, at 1x and at
;; 2x.  It shows a table in that section's format in the buffer
;; *a2ui canvas bench*.  Each time covers the work, `canvas-refresh'
;; and `(redisplay t)', the whole cost the user waits for.  From a
;; shell, with the environment variable A2UI_CANVAS_BENCH set to a
;; directory, it writes the table to bench.txt there, prints it on
;; standard error, and exits:
;;
;;   R=$PWD; A2UI_CANVAS_BENCH=$(mktemp -d) emacs -Q -L $R \
;;     -L $R/.eldev/32.0/packages/vui-*/ \
;;     -l $R/examples/canvas-surface.el -f a2ui-canvas-surface-bench
;;
;; Use absolute paths: a GUI Emacs on macOS starts in the home
;; directory.  At 2x, a stock NS build loses the canvas's :scale and
;; shows the strips at double size, clipped (section 1.3 of the
;; design).  The times are still right.

;;; Code:

(require 'benchmark)
(require 'cl-lib)
(require 'json)
(require 'a2ui-core)
(require 'a2ui-canvas)

(declare-function canvas-refresh "image.c" (image &optional reload-data))
(declare-function a2ui-canvas-pixel "a2ui-canvas-module" (target x y))
(declare-function a2ui-canvas-measure "a2ui-canvas-module" (text font width))

(defconst a2ui-canvas-surface--rows 30
  "The number of key-value rows of the demo surface.")

(defun a2ui-canvas-surface--messages ()
  "Return the messages that build the demo surface \"demo\", as JSON strings."
  (let* ((rows (number-sequence 1 a2ui-canvas-surface--rows))
         (row-ids (mapcar (lambda (i) (format "row%d" i)) rows))
         (components
          (append
           `(((id . "root") (component . "Column")
              (children . ["title" "intro" "ticks" "form" ,@row-ids "done"]))
             ((id . "title") (component . "Text") (variant . "h1")
              (text . "Canvas surface"))
             ((id . "intro") (component . "Text")
              (text . "This surface is painted by a Cairo module into canvas strips, one per buffer line. Scroll it, resize the window, or load another theme."))
             ((id . "ticks") (component . "Text") (text . ((path . "/ticks"))))
             ((id . "form") (component . "Card") (child . "form-body"))
             ((id . "form-body") (component . "Column")
              (children . ["name" "agree" "send"]))
             ((id . "name") (component . "TextField") (label . "Name")
              (value . ((path . "/name"))))
             ((id . "agree") (component . "CheckBox") (label . "I agree")
              (value . ((path . "/agree"))))
             ((id . "send") (component . "Button") (child . "send-label")
              (variant . "primary")
              (action . ((event . ((name . "send")
                                   (context . ((name . ((path . "/name")))
                                               (agree . ((path . "/agree"))))))))))
             ((id . "send-label") (component . "Text") (text . "Send"))
             ((id . "done") (component . "Text") (variant . "caption")
              (text . "End of the surface.")))
           (mapcar (lambda (i)
                     `((id . ,(format "row%d" i)) (component . "Text")
                       (text . ((path . ,(format "/rows/%d" (1- i)))))))
                   rows))))
    (list
     (json-encode `((version . "v0.9")
                    (createSurface . ((surfaceId . "demo")
                                      (catalogId . ,a2ui-basic-catalog-id)))))
     (json-encode `((version . "v0.9")
                    (updateComponents . ((surfaceId . "demo")
                                         (components . ,(vconcat components))))))
     (json-encode `((version . "v0.9")
                    (updateDataModel
                     . ((surfaceId . "demo")
                        (value . ((ticks . "Ticks: 0") (name . "Ada") (agree . t)
                                  (rows . ,(vconcat
                                            (mapcar (lambda (i) (format "Row %d: value %d" i (* i i)))
                                                    rows))))))))))))

(defvar a2ui-canvas-surface--sent nil
  "The messages the demo session sent, newest first.")

(defun a2ui-canvas-surface--session ()
  "Return a session that holds the demo surface."
  (let ((session (a2ui-session-create
                  :name "canvas demo"
                  :send-action-fn (lambda (m &rest _)
                                    (push m a2ui-canvas-surface--sent)
                                    (message "Action: %s" (a2ui-json-encode m))))))
    (dolist (m (a2ui-canvas-surface--messages))
      (a2ui-apply-message session m))
    session))

(defun a2ui-canvas-surface--set (session path value)
  "Set PATH of SESSION's demo surface to VALUE, as an agent would."
  (a2ui-apply-message
   session (json-encode `((version . "v0.9")
                          (updateDataModel . ((surfaceId . "demo")
                                              (path . ,path) (value . ,value)))))))

;;;###autoload
(defun a2ui-canvas-surface-demo ()
  "Show the canvas demo surface in the selected window.
With A2UI_CANVAS_CHECK set, check it and exit (see the commentary)."
  (interactive)
  (unless (a2ui-canvas-available-p)
    (user-error "No canvas renderer here: it needs an Emacs 32 GUI frame and `make canvas-module'"))
  (let* ((session (a2ui-canvas-surface--session))
         (buffer (a2ui-canvas-mount session "demo")))
    (delete-other-windows)
    (switch-to-buffer buffer)
    (a2ui-canvas-render (buffer-local-value 'a2ui-canvas--view buffer))
    (if-let* ((dir (getenv "A2UI_CANVAS_CHECK")))
        (run-at-time 1 nil #'a2ui-canvas-surface--check session buffer dir)
      (let ((tick 0) timer)
        (setq timer (run-at-time 1 1 (lambda ()
                                       (cl-incf tick)
                                       (if (or (> tick 30) (not (buffer-live-p buffer)))
                                           (cancel-timer timer)
                                         (a2ui-canvas-surface--set
                                          session "/ticks" (format "Ticks: %d" tick))))))))
    buffer))

;;;; The self-check

(defvar a2ui-canvas-surface--log nil "The check's log lines, newest first.")
(defvar a2ui-canvas-surface--failed nil "Non-nil once a check failed.")

(defun a2ui-canvas-surface--say (dir fmt &rest args)
  "Log FMT with ARGS, and write the log to DIR/check.log now."
  (push (apply #'format fmt args) a2ui-canvas-surface--log)
  (make-directory dir t)
  (with-temp-file (expand-file-name "check.log" dir)
    (insert (mapconcat #'identity (reverse a2ui-canvas-surface--log) "\n") "\n")))

(defun a2ui-canvas-surface--expect (dir ok label &rest args)
  "Log LABEL with ARGS as PASS when OK, as FAIL otherwise, into DIR."
  (unless ok (setq a2ui-canvas-surface--failed t))
  (apply #'a2ui-canvas-surface--say dir (concat (if ok "PASS " "FAIL ") label) args))

(defun a2ui-canvas-surface--strip-colours (spec width height)
  "Return the distinct pixel colours of a sample grid of canvas SPEC.
WIDTH and HEIGHT are its device pixels."
  (let (colours)
    (cl-loop for y from 0 below height by 3
             do (cl-loop for x from 0 below width by 3
                         do (cl-pushnew (a2ui-canvas-pixel spec x y) colours)))
    colours))

(defun a2ui-canvas-surface--check (session buffer dir)
  "Check the demo surface of SESSION in BUFFER, log into DIR, and exit."
  (let ((guard (run-at-time 60 nil (lambda ()
                                     (a2ui-canvas-surface--say dir "FAIL time limit")
                                     (kill-emacs 3))))
        (view (buffer-local-value 'a2ui-canvas--view buffer))
        (window (get-buffer-window buffer)))
    (setq a2ui-canvas-surface--log nil a2ui-canvas-surface--failed nil)
    (condition-case err
        (let* ((strips (a2ui-canvas-view-strips view))
               (layout (a2ui-canvas-view-layout view))
               (scale (a2ui-canvas-view-scale view))
               (first (car (aref strips 0))))
          (a2ui-canvas-surface--say
           dir "Emacs %s, window-system %s, frame-scale-factor %s, hidpi %s, paint scale %s"
           emacs-version window-system
           (and (fboundp 'frame-scale-factor) (frame-scale-factor)) a2ui-canvas-hidpi scale)
          (a2ui-canvas-surface--say dir "surface %dx%d, window body %dx%d, %d strips of %d px"
                                    (plist-get layout :width) (plist-get layout :height)
                                    (window-body-width window t) (window-body-height window t)
                                    (length strips) a2ui-canvas-strip-height)
          ;; 1. Strips: count, fresh ids, painted pixels.
          (a2ui-canvas-surface--expect
           dir (= (length strips) (ceiling (plist-get layout :height) a2ui-canvas-strip-height))
           "strip count %d" (length strips))
          (a2ui-canvas-surface--expect
           dir (= (length (delete-dups (mapcar (lambda (s) (plist-get (cdar s) :id))
                                               (append strips nil))))
                  (length strips))
           "every strip has its own :id")
          (let* ((dw (plist-get (cdr first) :data-width))
                 (dh (plist-get (cdr first) :data-height))
                 (colours (a2ui-canvas-surface--strip-colours first dw dh))
                 (background (plist-get (a2ui-canvas-view-theme view) :background)))
            (a2ui-canvas-surface--expect
             dir (= (a2ui-canvas-pixel first 0 0) background)
             "strip 1 pixel (0,0) is the background #%08X" background)
            (a2ui-canvas-surface--expect
             dir (> (length colours) 2)
             "strip 1 holds painted text: %d colours sampled" (length colours)))
          (a2ui-canvas-surface--expect
           dir (equal (image-size first t) (cons (plist-get layout :width)
                                                 (min a2ui-canvas-strip-height
                                                      (plist-get layout :height))))
           "strip 1 shows at its logical size %S" (image-size first t))
          ;; 2. A data change refreshes only the strips it touches.
          (let ((refreshed nil))
            (cl-letf* ((real (symbol-function 'canvas-refresh))
                       ((symbol-function 'canvas-refresh)
                        (lambda (spec &rest args) (push spec refreshed) (apply real spec args))))
              (a2ui-canvas-surface--set session "/rows/20" "Row 21: changed")
              (a2ui-canvas-render view)
              (redisplay t))
            (a2ui-canvas-surface--expect
             dir (and refreshed (<= (length refreshed) 2))
             "a data change refreshed %d of %d strips" (length refreshed) (length strips)))
          ;; 3. Scrolling: strips are lines.
          (let ((before (window-start window)))
            (with-selected-window window
              (goto-char (point-min))
              (scroll-up 3)
              (redisplay t))
            (a2ui-canvas-surface--expect
             dir (= (with-current-buffer buffer
                      (line-number-at-pos (window-start window)))
                    4)
             "scrolled 3 strips: window starts at line %d (was at %d)"
             (with-current-buffer buffer (line-number-at-pos (window-start window)))
             before)
            (with-selected-window window
              (goto-char (point-max))
              (redisplay t)
              (a2ui-canvas-surface--expect
               dir (pos-visible-in-window-p (point-max) window)
               "the last strip shows after moving to the end")))
          ;; 4. Input at real window positions.
          (with-selected-window window
            (goto-char (point-min))
            (set-window-start window (point-min))
            (redisplay t)
            (a2ui-canvas-surface--check-input session view window dir)
            (a2ui-canvas-surface--check-field session view window dir))
          (when (fboundp 'proto-capture)
            (with-selected-window window
              (goto-char (point-min))
              (set-window-start window (point-min))
              (redisplay t)
              (sit-for 0.3)
              (a2ui-canvas-surface--say dir "capture top: %S"
                                        (funcall 'proto-capture (expand-file-name "top.png" dir)))
              (scroll-up 3)
              (redisplay t)
              (sit-for 0.3)
              (a2ui-canvas-surface--say dir "capture scrolled: %S"
                                        (funcall 'proto-capture (expand-file-name "scrolled.png" dir))))))
      (error (a2ui-canvas-surface--expect dir nil "error: %S" err)))
    (cancel-timer guard)
    (a2ui-canvas-surface--say dir (if a2ui-canvas-surface--failed "RESULT: FAIL" "RESULT: PASS"))
    (kill-emacs (if a2ui-canvas-surface--failed 1 0))))

(defun a2ui-canvas-surface--posn (view window key)
  "Return the posn of the centre of VIEW's interactive node KEY in WINDOW.
It comes from `posn-at-x-y', as for a real mouse event there.  On
Emacs 32 NS (checked 2026-12-05), `posn-at-point' gives Y below the
header line, but `posn-at-x-y' counts Y from the window's top, so
the header line's height is added."
  (let* ((box (nth 2 (assoc key (plist-get (a2ui-canvas-view-layout view) :interactive))))
         (x (+ (aref box 0) (/ (aref box 2) 2)))
         (y (+ (aref box 1) (/ (aref box 3) 2)))
         (line (floor y a2ui-canvas-strip-height))
         (top (with-current-buffer (window-buffer window)
                (save-excursion (goto-char (point-min))
                                (forward-line line)
                                (cdr (posn-x-y (posn-at-point (point) window)))))))
    (posn-at-x-y x (+ top (window-header-line-height window)
                      (- y (* line a2ui-canvas-strip-height)))
                 window)))

(defun a2ui-canvas-surface--check-input (session view window dir)
  "Check focus, clicks, hover and maps of SESSION's VIEW in WINDOW; log to DIR."
  (let ((keys (a2ui-canvas-focus-keys view))
        (surface (a2ui-session-surface session "demo")))
    (a2ui-canvas-surface--expect dir (equal keys '("name@" "agree@" "send@"))
                                 "focus order %S" keys)
    ;; TAB three times focuses Send and puts point on its strip.
    (dotimes (_ 3) (call-interactively (key-binding (kbd "TAB"))))
    (redisplay t)
    (let* ((box (nth 2 (assoc "send@" (plist-get (a2ui-canvas-view-layout view) :interactive))))
           (line (1+ (floor (aref box 1) a2ui-canvas-strip-height))))
      (a2ui-canvas-surface--expect
       dir (and (equal (a2ui-canvas-view-focus view) "send@")
                (= (line-number-at-pos (window-point window)) line))
       "TAB x3 focuses %S, point on line %d (strip line %d)"
       (a2ui-canvas-view-focus view) (line-number-at-pos (window-point window)) line))
    ;; A real posn over the Send button: its image is the strip, and
    ;; it is on the strip's hot spot.
    (let* ((posn (a2ui-canvas-surface--posn view window "send@"))
           (refreshed nil))
      (a2ui-canvas-surface--expect
       dir (and (posn-image posn)
                (seq-find (lambda (s) (eq (car s) (posn-image posn)))
                          (a2ui-canvas-view-strips view)))
       "posn-at-x-y over Send gives a strip as posn-image, area %S, object x-y %S"
       (posn-area posn) (posn-object-x-y posn))
      (let* ((xy (a2ui-canvas--event-xy view (list 'mouse-1 posn)))
             (box (nth 2 (assoc "send@" (plist-get (a2ui-canvas-view-layout view) :interactive)))))
        (a2ui-canvas-surface--expect
         dir (and xy (equal (a2ui-canvas-hit view (car xy) (cdr xy)) "send@"))
         "that posn is surface pixel %S, in Send's box %S" xy box))
      (let ((keys (if (posn-area posn) (vector (posn-area posn) 'mouse-1) [mouse-1])))
        (a2ui-canvas-surface--expect
         dir (eq (key-binding keys nil nil posn) #'a2ui-canvas-mouse-click)
         "a click there (%S) runs %S" keys (key-binding keys nil nil posn)))
      ;; Hover repaints only the strips of the button.
      (cl-letf* ((real (symbol-function 'canvas-refresh))
                 ((symbol-function 'canvas-refresh)
                  (lambda (spec &rest args) (push spec refreshed) (apply real spec args))))
        (a2ui-canvas-mouse-move (list 'mouse-movement posn))
        (redisplay t))
      (a2ui-canvas-surface--expect
       dir (and (equal (a2ui-canvas-view-hover view) "send@")
                refreshed (<= (length refreshed) 2))
       "hover on Send marks it, refreshing %d strips" (length refreshed))
      ;; A click sends the action with the context resolved.
      (setq a2ui-canvas-surface--sent nil)
      (a2ui-canvas-mouse-click (list 'mouse-1 posn))
      (let* ((action (and a2ui-canvas-surface--sent
                          (gethash "action" (car a2ui-canvas-surface--sent))))
             (context (and action (gethash "context" action))))
        (a2ui-canvas-surface--expect
         dir (and context (equal (gethash "name" context) "Ada")
                  (eq (gethash "agree" context) t))
         "a click on Send sends %s"
         (and action (a2ui-json-encode action)))))
    ;; A click on the check box toggles it.
    (a2ui-canvas-mouse-click (list 'mouse-1 (a2ui-canvas-surface--posn view window "agree@")))
    (a2ui-canvas-surface--expect dir (eq (a2ui-get surface "/agree") :false)
                                 "a click on the check box sets /agree to %S"
                                 (a2ui-get surface "/agree"))
    (a2ui-canvas-render view)
    (redisplay t)
    (a2ui-canvas-surface--check-wheel view window dir)))

(defun a2ui-canvas-surface--check-wheel (view window dir)
  "Check that the wheel over VIEW's Send button scrolls WINDOW; log to DIR.
Emacs reads the event as the command loop does, from
`unread-command-events', so it puts the hot spot's id before it.
The event is wheel-down, which shows later text.  Then the window
goes back to the top.

Emacs puts the prefix only before an event whose symbol has the
`event-kind' mouse-click.  Emacs gives that kind to wheel-down when
it makes the first real wheel event (make_lispy_event in keyboard.c).
Before that, the check gives the kind itself."
  (let ((kind (get 'wheel-down 'event-kind)))
    (unless kind
      (put 'wheel-down 'event-kind 'mouse-click))
    (a2ui-canvas-surface--say dir "event kind of wheel-down: %S, now %S"
                              kind (get 'wheel-down 'event-kind)))
  (let* ((posn (a2ui-canvas-surface--posn view window "send@"))
         (event (list 'wheel-down posn))
         (keys (let ((unread-command-events (list event)))
                 (read-key-sequence-vector nil)))
         (command (key-binding keys t nil posn))
         (before (window-start window)))
    (when (commandp command)
      (let ((last-input-event (aref keys (1- (length keys)))))
        (call-interactively command nil keys)))
    (redisplay t)
    (a2ui-canvas-surface--expect
     dir (and (equal (append keys nil) (list a2ui-canvas--area event))
              (eq command #'a2ui-canvas-mouse-pass-through)
              (> (window-start window) before))
     "a wheel event over Send (keys %s) runs %S and scrolls the window start from %d to %d"
     (key-description keys) command before (window-start window))
    (goto-char (point-min))
    (set-window-start window (point-min))
    (redisplay t)))

(defvar ns-working-text)

(defun a2ui-canvas-surface--check-field (session view window dir)
  "Check that SESSION's Name field in VIEW is edited in WINDOW; log to DIR.
The keys go through the real command loop, with `execute-kbd-macro'.
Each key is a macro of its own, so the value can be read after it,
and `this-command' is set before it, as the command loop leaves it."
  (let ((surface (a2ui-session-surface session "demo"))
        (kill-ring nil)
        (kill-ring-yank-pointer nil))
    ;; A click in the field focuses it and puts the caret there.
    (a2ui-canvas-mouse-click (list 'mouse-1 (a2ui-canvas-surface--posn view window "name@")))
    (redisplay t)
    (a2ui-canvas-surface--expect
     dir (and (equal (a2ui-canvas-view-focus view) "name@") a2ui-canvas-field-mode)
     "a click in Name focuses %S, field mode %S, keys: a runs %S, C-y runs %S"
     (a2ui-canvas-view-focus view) a2ui-canvas-field-mode
     (key-binding "a") (key-binding (kbd "C-y")))
    (let* ((keys '("C-e" "C-a" "C-k" "B" "o" "b" "C-a" "C-k" "C-y" "C-y" "C-/"))
           (values (mapcar (lambda (key)
                             (setq this-command last-command)
                             (execute-kbd-macro (kbd key))
                             (a2ui-get surface "/name"))
                           keys)))
      (redisplay t)
      (a2ui-canvas-surface--expect
       dir (equal values '("Ada" "Ada" "" "B" "Bo" "Bob" "Bob" "" "Bob" "BobBob" "Bob"))
       "keys %s give /name %S" (string-join keys " ") values))
    ;; The caret is painted where the module puts it.
    (let* ((node (gethash "name@" (a2ui-canvas-view-nodes view)))
           (font (a2ui-canvas-layout--prop node :font))
           (inner (a2ui-canvas--field-inner node))
           (caret (car (last (seq-filter (lambda (op) (eq (aref op 0) 'rect))
                                         (mapcar #'cdr (a2ui-canvas--field-decorations view))))))
           (y (+ (aref caret 2) (/ (aref caret 4) 2.0)))
           (strip (seq-find (lambda (s) (and (<= (nth 1 s) y)
                                             (< y (+ (nth 1 s) a2ui-canvas-strip-height))))
                            (a2ui-canvas-view-strips view)))
           (scale (a2ui-canvas-view-scale view))
           (pixel (a2ui-canvas-pixel (car strip) (floor (* scale (aref caret 1)))
                                     (floor (* scale (- y (nth 1 strip))))))
           (cursor (plist-get (a2ui-canvas-view-theme view) :cursor))
           (width (aref (a2ui-canvas-measure "Bob" font 0) 0)))
      (a2ui-canvas-surface--expect
       dir (and (= (- (aref caret 1) (aref inner 0)) width)
                (/= pixel (plist-get (a2ui-canvas-view-theme view) :background)))
       "caret at x %s (text width %s), pixel #%08X, cursor colour #%08X"
       (- (aref caret 1) (aref inner 0)) width pixel cursor))
    ;; Text an input method composes shows at the caret, not in the value.
    (let ((ns-working-text "´"))
      (call-interactively (key-binding [ns-put-working-text]))
      (a2ui-canvas-surface--expect
       dir (and (equal (aref (cdr (seq-find (lambda (e) (eq (aref (cdr e) 0) 'text))
                                            (a2ui-canvas--field-decorations view)))
                             6)
                       "Bob´")
                (equal (a2ui-get surface "/name") "Bob"))
       "composed text shows at the caret: [ns-put-working-text] runs %S"
       (key-binding [ns-put-working-text]))
      (redisplay t)
      (when (fboundp 'proto-capture)
        (sit-for 0.3)
        (a2ui-canvas-surface--say dir "capture field: %S"
                                  (funcall 'proto-capture (expand-file-name "field.png" dir))))
      (call-interactively (key-binding [ns-unput-working-text])))
    ;; TAB leaves the field for the check box.
    (setq this-command last-command)
    (execute-kbd-macro (kbd "TAB"))
    (a2ui-canvas-surface--expect
     dir (and (equal (a2ui-canvas-view-focus view) "agree@") (not a2ui-canvas-field-mode))
     "TAB leaves the field for %S, field mode %S"
     (a2ui-canvas-view-focus view) a2ui-canvas-field-mode)
    ;; RET in the field presses Send, the primary Button.
    (a2ui-canvas-set-focus view "name@")
    (setq a2ui-canvas-surface--sent nil)
    (execute-kbd-macro (kbd "RET"))
    (let ((action (and a2ui-canvas-surface--sent
                       (gethash "action" (car a2ui-canvas-surface--sent)))))
      (a2ui-canvas-surface--expect
       dir (and action (equal (gethash "name" (gethash "context" action)) "Bob")
                (equal (a2ui-canvas-view-focus view) "send@"))
       "RET in the field sends %s" (and action (a2ui-json-encode action))))))

;;;; The benchmark

(defun a2ui-canvas-surface--bench-compile ()
  "Byte-compile every a2ui and vui function that is not compiled yet.
So the times are for byte code even when the sources were loaded."
  (let ((byte-compile-warnings nil)
        (inhibit-message t))
    (mapatoms
     (lambda (sym)
       (when (and (fboundp sym)
                  (string-match-p "\\`\\(a2ui\\|vui\\)-" (symbol-name sym))
                  (not (macrop sym))
                  (not (autoloadp (symbol-function sym)))
                  (not (compiled-function-p (indirect-function sym))))
         (ignore-errors (byte-compile sym)))))))

(defun a2ui-canvas-surface--bench-ms (n fn)
  "Call FN, then `(redisplay t)', N times; return the milliseconds per call."
  (let ((r (benchmark-run n (funcall fn) (redisplay t))))
    (/ (* 1000.0 (car r)) n)))

(defun a2ui-canvas-surface--bench-timer (ticks fn)
  "Call FN from a 30 Hz timer TICKS times; return the seconds it took.
The loop between ticks lets Emacs redisplay, as the command loop does."
  (let ((count 0) (start (float-time)) timer)
    (setq timer (run-at-time 0 (/ 1.0 30)
                             (lambda ()
                               (funcall fn)
                               (when (>= (cl-incf count) ticks)
                                 (cancel-timer timer)))))
    (let ((k 0))
      (while (and (memq timer timer-list) (< (cl-incf k) 2000))
        (accept-process-output nil 0.005)
        (redisplay)))
    (cancel-timer timer)
    (- (float-time) start)))

(defun a2ui-canvas-surface--bench-scale (session view window)
  "Time the GUI cases on SESSION's VIEW in WINDOW at the current scale.
Return a plist: :rows, a list of (STEP . VALUE), where VALUE is
milliseconds or (seconds . S), and :strips, :device and :scale
for the table's header."
  (let* ((strips (a2ui-canvas-view-strips view))
         (all (lambda () (seq-doseq (s (a2ui-canvas-view-strips view))
                           (setf (nth 2 s) nil))))
         (flip nil)
         (tick 0)
         rows)
    (with-selected-window window
      (goto-char (point-min))
      (set-window-start window (point-min))
      (redisplay t)
      (push (cons "Full paint: lay out, paint and refresh every strip"
                  (a2ui-canvas-surface--bench-ms
                   10 (lambda () (funcall all) (a2ui-canvas-render view))))
            rows)
      (push (cons "Refresh only, every strip"
                  (a2ui-canvas-surface--bench-ms
                   10 (lambda () (seq-doseq (s (a2ui-canvas-view-strips view))
                                   (canvas-refresh (car s))))))
            rows)
      (push (cons "Refresh only, one strip"
                  (a2ui-canvas-surface--bench-ms
                   20 (lambda () (canvas-refresh (car (aref (a2ui-canvas-view-strips view) 0))))))
            rows)
      (push (cons "Redisplay, nothing changed"
                  (a2ui-canvas-surface--bench-ms 20 #'ignore))
            rows)
      (push (cons "Hover: repaint and refresh the strip of one Button"
                  (a2ui-canvas-surface--bench-ms
                   20 (lambda ()
                        (setf (a2ui-canvas-view-hover view)
                              (and (setq flip (not flip)) "send@"))
                        (a2ui-canvas--paint-changed view))))
            rows)
      (setf (a2ui-canvas-view-hover view) nil)
      (a2ui-canvas--paint-changed view)
      (push (cons "Data change: lay out, repaint and refresh one strip"
                  (a2ui-canvas-surface--bench-ms
                   20 (lambda ()
                        (a2ui-canvas-surface--set session "/ticks"
                                                  (format "Ticks: %d" (cl-incf tick)))
                        (a2ui-canvas-render view))))
            rows)
      ;; A keystroke in the Name field, through the command loop's
      ;; macro runner: type a character, then delete it.
      (a2ui-canvas-set-focus view "name@")
      (redisplay t)
      (push (cons "Keystroke in a field: edit, repaint and refresh its strip"
                  (a2ui-canvas-surface--bench-ms
                   20 (lambda ()
                        (setq this-command last-command)
                        (execute-kbd-macro (if (setq flip (not flip)) "x" (kbd "DEL"))))))
            rows)
      (a2ui-canvas-set-focus view nil)
      (goto-char (point-min))
      (set-window-start window (point-min))
      (redisplay t)
      (push (cons "Scroll one line through the strips"
                  (a2ui-canvas-surface--bench-ms
                   20 (lambda ()
                        (if (setq flip (not flip)) (scroll-up 1) (scroll-down 1)))))
            rows)
      (push (cons "A 30 Hz timer, full repaint per tick, 60 ticks"
                  (cons 'seconds
                        (a2ui-canvas-surface--bench-timer
                         60 (lambda () (funcall all) (a2ui-canvas-render view)))))
            rows)
      (push (cons "A 30 Hz timer, one data change per tick, 60 ticks"
                  (cons 'seconds
                        (a2ui-canvas-surface--bench-timer
                         60 (lambda ()
                              (a2ui-canvas-surface--set session "/ticks"
                                                        (format "Ticks: %d" (cl-incf tick)))
                              (a2ui-canvas-render view)))))
            rows))
    (let ((spec (cdar (aref strips 0))))
      (list :rows (nreverse rows)
            :strips (length strips)
            :scale (a2ui-canvas-view-scale view)
            :device (cons (plist-get spec :data-width)
                          (ceiling (* (a2ui-canvas-view-scale view)
                                      (plist-get (a2ui-canvas-view-layout view) :height))))))))

(defun a2ui-canvas-surface--bench-cell (value)
  "Format VALUE, milliseconds or (seconds . S), for the table."
  (pcase value
    (`(seconds . ,s) (format "%.2f s" s))
    ((pred (> 0.1)) (format "%.3f ms" value))
    ((pred (> 10)) (format "%.2f ms" value))
    (_ (format "%.1f ms" value))))

(defun a2ui-canvas-surface--bench-table (one two)
  "Return the table of the results ONE (at 1x) and TWO (at 2x)."
  (let ((head (lambda (r)
                (format "%gx (%d strips, %dx%d device)" (plist-get r :scale)
                        (plist-get r :strips)
                        (car (plist-get r :device)) (cdr (plist-get r :device))))))
    (concat
     (format "| Step | %s | %s |\n| --- | --- | --- |\n"
             (funcall head one) (funcall head two))
     (mapconcat (lambda (row)
                  (format "| %s | %s | %s |" (car row)
                          (a2ui-canvas-surface--bench-cell (cdr row))
                          (a2ui-canvas-surface--bench-cell
                           (cdr (assoc (car row) (plist-get two :rows))))))
                (plist-get one :rows)
                "\n")
     "\n")))

;;;###autoload
(defun a2ui-canvas-surface-bench ()
  "Time the GUI cases of the canvas renderer on the demo surface.
Show the table in *a2ui canvas bench*.  With A2UI_CANVAS_BENCH set
to a directory, write it to bench.txt there, print it on standard
error, and exit (see the commentary)."
  (interactive)
  (unless (a2ui-canvas-available-p)
    (user-error "No canvas renderer here: it needs an Emacs 32 GUI frame and `make canvas-module'"))
  (let ((dir (getenv "A2UI_CANVAS_BENCH")))
    (when dir
      (set-frame-size nil 840 760 t)
      (run-at-time 240 nil (lambda ()
                             (princ "a2ui-canvas-surface-bench: time limit\n"
                                    #'external-debugging-output)
                             (kill-emacs 3))))
    (run-at-time 1 nil #'a2ui-canvas-surface--bench-run dir)))

(defun a2ui-canvas-surface--bench-run (dir)
  "Run the benchmark at 1x and 2x; write the table into DIR when non-nil."
  (a2ui-canvas-surface--bench-compile)
  (let* ((text
          (condition-case err
              (let* ((session (a2ui-canvas-surface--session))
                     (buffer (a2ui-canvas-mount session "demo"))
                     (view (buffer-local-value 'a2ui-canvas--view buffer))
                     window results)
                (delete-other-windows)
                (switch-to-buffer buffer)
                (setq window (selected-window))
                (redisplay t)
                (dolist (hidpi '(nil t))
                  (setq a2ui-canvas-hidpi hidpi)
                  (a2ui-canvas-render view)
                  (redisplay t)
                  (push (a2ui-canvas-surface--bench-scale session view window) results))
                (setq a2ui-canvas-hidpi 'auto)
                (a2ui-canvas-render view)
                (setq results (nreverse results))
                (concat
                 (format "Emacs %s, window-system %s, frame-scale-factor %s, byte code %s\n"
                         emacs-version window-system
                         (and (fboundp 'frame-scale-factor) (frame-scale-factor))
                         (compiled-function-p (symbol-function 'a2ui-canvas-render)))
                 (format "Surface %dx%d logical, strips of %d px, window body %dx%d px\n\n"
                         (plist-get (a2ui-canvas-view-layout view) :width)
                         (plist-get (a2ui-canvas-view-layout view) :height)
                         a2ui-canvas-strip-height
                         (window-body-width window t) (window-body-height window t))
                 (a2ui-canvas-surface--bench-table (car results) (cadr results))))
            (error (format "ERROR %S\n" err)))))
    (if dir
        (progn
          (make-directory dir t)
          (with-temp-file (expand-file-name "bench.txt" dir) (insert text))
          (princ text #'external-debugging-output)
          (kill-emacs (if (string-prefix-p "ERROR" text) 1 0)))
      (with-current-buffer (get-buffer-create "*a2ui canvas bench*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert text))
        (display-buffer (current-buffer))))))

(provide 'canvas-surface)
;;; canvas-surface.el ends here
