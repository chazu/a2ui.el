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
;; 4. C-v, M-v and the mouse wheel scroll it like lines.
;; 5. Resizing the window lays it out again at the new width.
;;
;; With the environment variable A2UI_CANVAS_CHECK set to a
;; directory, the demo checks itself instead: it reads pixels back
;; from the strips, counts the strips that a data change refreshes,
;; scrolls, writes check.log in that directory and exits with status
;; 0 when every check passed.  Each step has a time limit, and the
;; log is written after every step.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'a2ui-core)
(require 'a2ui-canvas)

(declare-function canvas-refresh "image.c" (image &optional reload-data))
(declare-function a2ui-canvas-pixel "a2ui-canvas-module" (target x y))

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
              (action . ((event . ((name . "send"))))))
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

(defun a2ui-canvas-surface--session ()
  "Return a session that holds the demo surface."
  (let ((session (a2ui-session-create
                  :name "canvas demo"
                  :send-action-fn (lambda (action &rest _) (message "Action: %S" action)))))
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

(provide 'canvas-surface)
;;; canvas-surface.el ends here
