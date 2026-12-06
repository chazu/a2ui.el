;;; canvas-widgets.el --- The basic catalog's input widgets on canvas strips (Emacs 32) -*- lexical-binding: t; -*-

;;; Commentary:

;; A manual check of story R7 of docs/canvas-renderer.md: ChoicePicker,
;; Slider, DateTimeInput, Tabs, Modal, Icon (with an SVG path), Image
;; (decoded by the module) and the media links, on canvas strips in a
;; real Emacs 32 GUI frame.
;;
;; It needs the canvas module: run `make canvas-module' in the
;; checkout first.  Then, from a shell, in a new frame:
;;
;;   emacs -Q -L /path/to/a2ui.el -L /path/to/vui \
;;     -l /path/to/a2ui.el/examples/canvas-widgets.el \
;;     -f a2ui-canvas-widgets-demo
;;
;; What to look for:
;;
;; 1. The picture (a red, green and blue band) shows at its size, with
;;    rounded corners, and the star Icon is drawn from its SVG path.
;; 2. TAB visits the tab titles, the menu, the options and chips, the
;;    Slider's -, track and +, the date, the Open button and the link,
;;    in that order.
;; 3. Left and right switch tabs, step the Slider, and move between
;;    options.  A click on the track sets the Slider there.
;; 4. RET on the menu or the date asks in the minibuffer, as vui does.
;; 5. "Open" dims the surface and shows a card in the middle.  TAB
;;    stays in the card.  ESC, the card's ✕ or a click on the dimmed
;;    part closes it.
;;
;; With the environment variable A2UI_CANVAS_CHECK set to a directory,
;; the demo checks itself instead, at real window positions (from
;; `posn-at-x-y'), writes check.log there and exits with status 0 when
;; every check passed.  If proto-capture is loaded (see
;; examples/canvas-surface.el), it also writes widgets.png and
;; modal.png screen captures there.

;;; Code:

(require 'cl-lib)
(require 'a2ui-core)
(require 'a2ui-canvas)

(declare-function a2ui-canvas-pixel "a2ui-canvas-module" (target x y))
(declare-function a2ui-canvas-buffer "a2ui-canvas-module" (w h))
(declare-function a2ui-canvas-write-png "a2ui-canvas-module" (target w h file))
(declare-function a2ui-canvas-paint "a2ui-canvas-module" (target w h scale ops &optional clip))
(declare-function a2ui-canvas-image-formats "a2ui-canvas-module" ())

(defconst a2ui-canvas-widgets--star
  "M12 17.27 18.18 21l-1.64-7.03L22 9.24l-7.19-.61L12 2 9.19 8.63 2 9.24l5.46 4.73L5.82 21z"
  "An SVG path of a star in a 24 px view box.")

(defun a2ui-canvas-widgets--picture ()
  "Return a data: URL of a 160 by 60 PNG with red, green and blue bands."
  (let ((target (a2ui-canvas-buffer 160 60))
        (file (make-temp-file "a2ui-widgets" nil ".png")))
    (unwind-protect
        (progn
          (a2ui-canvas-paint target 160 60 1
                             [[rect 0 0 160 20 #xFFE53935]
                              [rect 0 20 160 20 #xFF43A047]
                              [rect 0 40 160 20 #xFF1E88E5]])
          (a2ui-canvas-write-png target 160 60 file)
          (concat "data:image/png;base64,"
                  (base64-encode-string
                   (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file)
                     (buffer-string))
                   t)))
      (delete-file file))))

(defun a2ui-canvas-widgets--components ()
  "Return the components of the demo surface, as a JSON string."
  (format "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"tabs\",\"menu\",\"multi\",\"chips\",\"slider\",\"date\",\"modal\",\"media\"]},
 {\"id\":\"tabs\",\"component\":\"Tabs\",\"tabs\":[{\"title\":\"Picture\",\"child\":\"picture\"},{\"title\":\"Icons\",\"child\":\"icons\"}]},
 {\"id\":\"picture\",\"component\":\"Image\",\"url\":%S,\"description\":\"Bands\",\"variant\":\"smallFeature\"},
 {\"id\":\"icons\",\"component\":\"Row\",\"children\":[\"star\",\"mail\"]},
 {\"id\":\"star\",\"component\":\"Icon\",\"name\":{\"svgPath\":%S}},
 {\"id\":\"mail\",\"component\":\"Icon\",\"name\":\"mail\"},
 {\"id\":\"menu\",\"component\":\"ChoicePicker\",\"label\":\"Size\",\"options\":[{\"label\":\"Small\",\"value\":\"s\"},{\"label\":\"Large\",\"value\":\"l\"}],\"value\":{\"path\":\"/size\"}},
 {\"id\":\"multi\",\"component\":\"ChoicePicker\",\"label\":\"Toppings\",\"variant\":\"multipleSelection\",\"options\":[{\"label\":\"Cheese\",\"value\":\"cheese\"},{\"label\":\"Olives\",\"value\":\"olives\"}],\"value\":{\"path\":\"/toppings\"}},
 {\"id\":\"chips\",\"component\":\"ChoicePicker\",\"label\":\"Tags\",\"variant\":\"multipleSelection\",\"displayStyle\":\"chips\",\"options\":[{\"label\":\"urgent\",\"value\":\"u\"},{\"label\":\"later\",\"value\":\"l\"}],\"value\":{\"path\":\"/tags\"}},
 {\"id\":\"slider\",\"component\":\"Slider\",\"label\":\"Volume\",\"min\":0,\"max\":10,\"value\":{\"path\":\"/volume\"}},
 {\"id\":\"date\",\"component\":\"DateTimeInput\",\"label\":\"Day\",\"enableDate\":true,\"value\":{\"path\":\"/day\"}},
 {\"id\":\"modal\",\"component\":\"Modal\",\"trigger\":\"hint\",\"content\":\"dialog\"},
 {\"id\":\"hint\",\"component\":\"Text\",\"text\":\"A Modal:\"},
 {\"id\":\"dialog\",\"component\":\"Column\",\"children\":[\"dialog_t\",\"agree\"]},
 {\"id\":\"dialog_t\",\"component\":\"Text\",\"text\":\"Drawn in the canvas, over a scrim.\"},
 {\"id\":\"agree\",\"component\":\"CheckBox\",\"label\":\"Understood\",\"value\":{\"path\":\"/agree\"}},
 {\"id\":\"media\",\"component\":\"Video\",\"url\":\"https://example.com/clip.mp4\",\"description\":\"A clip\"}]"
          (a2ui-canvas-widgets--picture) a2ui-canvas-widgets--star))

(defun a2ui-canvas-widgets--session ()
  "Return a session whose surface \"widgets\" shows every widget."
  (let ((session (a2ui-session-create
                  :name "widgets"
                  :send-action-fn (lambda (m _) (message "Action: %S" m)))))
    (dolist (m (list (format "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"widgets\",\"catalogId\":%S}}"
                             a2ui-basic-catalog-id)
                     (format "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"widgets\",\"components\":%s}}"
                             (a2ui-canvas-widgets--components))
                     "{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"widgets\",\"value\":{\"size\":[\"l\"],\"toppings\":[\"cheese\"],\"tags\":[\"l\"],\"volume\":3,\"day\":\"2026-02-02\"}}}"))
      (a2ui-apply-message session m))
    session))

(defun a2ui-canvas-widgets-demo ()
  "Show the widgets demo surface in the selected window.
With A2UI_CANVAS_CHECK set, check it and exit (see the commentary)."
  (interactive)
  (unless (a2ui-canvas-available-p)
    (user-error "No canvas renderer here: it needs an Emacs 32 GUI frame and `make canvas-module'"))
  (let* ((session (a2ui-canvas-widgets--session))
         (buffer (a2ui-canvas-mount session "widgets")))
    (delete-other-windows)
    (switch-to-buffer buffer)
    (a2ui-canvas-render (buffer-local-value 'a2ui-canvas--view buffer))
    (when-let* ((dir (getenv "A2UI_CANVAS_CHECK")))
      (run-at-time 1 nil #'a2ui-canvas-widgets--check session buffer dir))
    buffer))

;;;; The self-check

(defvar a2ui-canvas-widgets--log nil "The check's log lines, newest first.")
(defvar a2ui-canvas-widgets--failed nil "Non-nil once a check failed.")

(defun a2ui-canvas-widgets--say (dir fmt &rest args)
  "Log FMT with ARGS, and write the log to DIR/check.log now."
  (push (apply #'format fmt args) a2ui-canvas-widgets--log)
  (make-directory dir t)
  (with-temp-file (expand-file-name "check.log" dir)
    (insert (mapconcat #'identity (reverse a2ui-canvas-widgets--log) "\n") "\n")))

(defun a2ui-canvas-widgets--expect (dir ok label &rest args)
  "Log LABEL with ARGS as PASS when OK, as FAIL otherwise, into DIR."
  (unless ok (setq a2ui-canvas-widgets--failed t))
  (apply #'a2ui-canvas-widgets--say dir (concat (if ok "PASS " "FAIL ") label) args))

(defun a2ui-canvas-widgets--posn (view window x y)
  "Return the posn of surface pixel X Y of VIEW in WINDOW.
See `a2ui-canvas-surface--posn' in examples/canvas-surface.el."
  (let* ((line (floor y a2ui-canvas-strip-height))
         (top (with-current-buffer (window-buffer window)
                (save-excursion (goto-char (point-min))
                                (forward-line line)
                                (cdr (posn-x-y (posn-at-point (point) window)))))))
    (ignore view)
    (posn-at-x-y x (+ top (window-header-line-height window)
                      (- y (* line a2ui-canvas-strip-height)))
                 window)))

(defun a2ui-canvas-widgets--click (view window x y)
  "Click surface pixel X Y of VIEW in WINDOW, as a real mouse-1 does."
  (a2ui-canvas-mouse-click (list 'mouse-1 (a2ui-canvas-widgets--posn view window x y)))
  (a2ui-canvas-render view)
  (redisplay t))

(defun a2ui-canvas-widgets--box (view key)
  "Return the box of interactive KEY of VIEW."
  (nth 2 (assoc key (plist-get (a2ui-canvas-view-layout view) :interactive))))

(defun a2ui-canvas-widgets--pixel (view x y)
  "Return the painted pixel at surface pixel X Y of VIEW."
  (let* ((scale (a2ui-canvas-view-scale view))
         (strip (aref (a2ui-canvas-view-strips view) (floor y a2ui-canvas-strip-height))))
    (a2ui-canvas-pixel (car strip) (floor (* x scale)) (floor (* (- y (nth 1 strip)) scale)))))

(defun a2ui-canvas-widgets--capture (dir name)
  "Write a screen capture DIR/NAME when proto-capture is loaded."
  (when (fboundp 'proto-capture)
    (redisplay t)
    (sit-for 0.3)
    (a2ui-canvas-widgets--say dir "capture %s: %S" name
                              (funcall 'proto-capture (expand-file-name name dir)))))

(defun a2ui-canvas-widgets--check (session buffer dir)
  "Check the widgets surface of SESSION in BUFFER, log into DIR, and exit."
  (let ((guard (run-at-time 60 nil (lambda ()
                                     (a2ui-canvas-widgets--say dir "FAIL time limit")
                                     (kill-emacs 3))))
        (view (buffer-local-value 'a2ui-canvas--view buffer))
        (window (get-buffer-window buffer))
        (surface (a2ui-session-surface session "widgets")))
    (setq a2ui-canvas-widgets--log nil a2ui-canvas-widgets--failed nil)
    (condition-case err
        (with-selected-window window
          (goto-char (point-min))
          (set-window-start window (point-min))
          (redisplay t)
          (a2ui-canvas-widgets--say dir "Emacs %s, window-system %s, module formats %S"
                                    emacs-version window-system (a2ui-canvas-image-formats))
          ;; 1. Every strip painted: the image and path ops paint.
          (a2ui-canvas-widgets--expect
           dir (cl-every (lambda (s) (nth 2 s)) (a2ui-canvas-view-strips view))
           "all %d strips painted" (length (a2ui-canvas-view-strips view)))
          (let* ((layout (a2ui-canvas-view-layout view))
                 (image (cl-loop for (box . op) across (plist-get layout :ops)
                                 when (eq (aref op 0) 'image) return box)))
            (a2ui-canvas-widgets--expect dir image "an image op at %S" image)
            (when image
              (let ((x (+ (aref image 0) (/ (aref image 2) 2))) (y (aref image 1)))
                (a2ui-canvas-widgets--expect
                 dir (= (a2ui-canvas-widgets--pixel view x (+ y 5)) #xFFE53935)
                 "the picture's top band is red: #%08X" (a2ui-canvas-widgets--pixel view x (+ y 5)))
                (a2ui-canvas-widgets--expect
                 dir (= (a2ui-canvas-widgets--pixel view x (+ y (aref image 3) -5)) #xFF1E88E5)
                 "the picture's bottom band is blue"))))
          (a2ui-canvas-widgets--capture dir "widgets.png")
          ;; 2. Focus order.
          (a2ui-canvas-widgets--say dir "focus order %S" (a2ui-canvas-focus-keys view))
          ;; 3. A click on the Slider's track sets it.
          (let* ((track (a2ui-canvas-widgets--box view "slider@")))
            (a2ui-canvas-widgets--click view window (+ (aref track 0) (aref track 2) -2)
                                        (+ (aref track 1) (/ (aref track 3) 2)))
            (a2ui-canvas-widgets--expect dir (equal (a2ui-get surface "/volume") 10)
                                         "a click at the track's end sets 10: %S"
                                         (a2ui-get surface "/volume"))
            (a2ui-canvas-left)
            (a2ui-canvas-render view)
            (a2ui-canvas-widgets--expect dir (equal (a2ui-get surface "/volume") 9)
                                         "left steps it to 9: %S" (a2ui-get surface "/volume")))
          ;; 4. A click on a chip toggles it.
          (let ((chip (a2ui-canvas-widgets--box view "chips@/u")))
            (a2ui-canvas-widgets--click view window (+ (aref chip 0) 5) (+ (aref chip 1) 5))
            (a2ui-canvas-widgets--expect dir (equal (a2ui-get surface "/tags") ["u" "l"])
                                         "a click on a chip selects it: %S"
                                         (a2ui-get surface "/tags")))
          ;; 5. Tabs switch with the arrows.
          (a2ui-canvas-set-focus view "tabs@/tab/0")
          (a2ui-canvas-right)
          (a2ui-canvas-widgets--expect
           dir (cl-loop for (_box . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
                        thereis (eq (aref op 0) 'path))
           "right shows the Icons tab, with the star's path")
          (redisplay t)
          (a2ui-canvas-widgets--expect
           dir (cl-every (lambda (s) (nth 2 s)) (a2ui-canvas-view-strips view))
           "the path op painted")
          ;; 6. The Modal: a click on Open, the scrim, ESC.
          (let* ((open (a2ui-canvas-widgets--box view "modal@/open"))
                 (background (plist-get (a2ui-canvas-view-theme view) :background)))
            (a2ui-canvas-widgets--click view window (+ (aref open 0) 4) (+ (aref open 1) 4))
            (redisplay t)
            (let* ((card (a2ui-canvas-node-box (plist-get (a2ui-canvas-view-layout view) :modal)))
                   (dim (a2ui-canvas-widgets--pixel view 2 2))
                   (inside (a2ui-canvas-widgets--pixel view (+ (aref card 0) 4) (+ (aref card 1) 20))))
              (a2ui-canvas-widgets--expect dir (a2ui-canvas-view-modal view) "Open opens the Modal")
              (a2ui-canvas-widgets--expect
               dir (< (logand dim 255) (logand background 255))
               "the scrim dims the surface: #%08X under #%08X" dim background)
              (a2ui-canvas-widgets--expect dir (= inside background)
                                           "the card is the background colour: #%08X" inside)
              (a2ui-canvas-widgets--expect
               dir (equal (a2ui-canvas-focus-keys view) '("agree@" "modal@/close"))
               "focus stays in the card: %S" (a2ui-canvas-focus-keys view))
              (a2ui-canvas-widgets--capture dir "modal.png")
              (a2ui-canvas-close-modal)
              (redisplay t)
              (a2ui-canvas-widgets--expect dir (not (a2ui-canvas-view-modal view)) "ESC closes it")
              (a2ui-canvas-widgets--expect dir (= (a2ui-canvas-widgets--pixel view 2 2) background)
                                           "the scrim is gone"))))
      (error (a2ui-canvas-widgets--expect dir nil "error: %S" err)))
    (cancel-timer guard)
    (a2ui-canvas-widgets--say dir (if a2ui-canvas-widgets--failed "RESULT: FAIL" "RESULT: PASS"))
    (kill-emacs (if a2ui-canvas-widgets--failed 1 0))))

(provide 'canvas-widgets)
;;; canvas-widgets.el ends here
