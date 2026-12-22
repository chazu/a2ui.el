;;; a2ui-canvas-view-test.el --- Tests for the canvas view and its strips -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for the view part of `a2ui-canvas': the surface buffer, its
;; strips, the theme from faces and the render loop.  They need
;; neither the native module nor a display: `a2ui-canvas-paint' and
;; `canvas-refresh' are stubbed and record their calls, and text is
;; measured with the fixed-width fake measurer.  The batch frame is
;; not graphic, so a surface takes `a2ui-canvas-max-width'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui-core)
(require 'a2ui-canvas)

(defconst a2ui-canvas-view-test--fonts
  '(:prose ("Sans" normal normal 14) :code ("Mono" normal normal 13))
  "Fonts of the test views: a prose line is 17 px high.")

(defvar a2ui-canvas-view-test--painted nil
  "The specs painted since the test started, newest first.")

(defvar a2ui-canvas-view-test--refreshed nil
  "The specs refreshed since the test started, newest first.")

(defun a2ui-canvas-view-test--message (kind body)
  "Return a v0.9 message of KIND for surface \"s\" with BODY, a JSON string."
  (format "{\"version\":\"v0.9\",%S:{\"surfaceId\":\"s\"%s}}"
          kind (if body (concat "," body) "")))

(defun a2ui-canvas-view-test--session (count)
  "Return a session whose surface \"s\" is a Column of COUNT bound Texts.
Text tN shows the data model's /tN."
  (let ((session (a2ui-session-create :name "test" :send-action-fn #'ignore))
        (ids (mapcar (lambda (i) (format "t%d" i)) (number-sequence 1 count))))
    (dolist (m (list (a2ui-canvas-view-test--message
                      "createSurface" (format "\"catalogId\":%S" a2ui-basic-catalog-id))
                     (a2ui-canvas-view-test--message
                      "updateComponents"
                      (format "\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[%s]},%s]"
                              (mapconcat (lambda (id) (format "%S" id)) ids ",")
                              (mapconcat (lambda (id)
                                           (format "{\"id\":%S,\"component\":\"Text\",\"text\":{\"path\":\"/%s\"}}"
                                                   id id))
                                         ids ",")))
                     (a2ui-canvas-view-test--message
                      "updateDataModel"
                      (format "\"value\":{%s}"
                              (mapconcat (lambda (id) (format "%S:\"text %s\"" id id))
                                         ids ",")))))
      (a2ui-apply-message session m))
    session))

(defmacro a2ui-canvas-view-test--with-stubs (&rest body)
  "Run BODY with the original Emacs style and stubbed canvas calls.
Paints and refreshes are recorded, strips are 32 px tall, and text is
measured by the fake measurer.  Canvas buffers made by BODY are
killed afterwards."
  (declare (indent 0) (debug t))
  `(let ((a2ui-canvas-style 'emacs)
         (a2ui-canvas-view-test--painted nil)
         (a2ui-canvas-view-test--refreshed nil)
         (a2ui-canvas-strip-height 32)
         (a2ui-canvas-measure-function (a2ui-canvas-layout-fixed-measurer))
         (before (buffer-list)))
     (cl-letf (((symbol-function 'a2ui-canvas-paint)
                (lambda (spec &rest _) (push spec a2ui-canvas-view-test--painted) t))
               ((symbol-function 'canvas-refresh)
                (lambda (spec &rest _) (push spec a2ui-canvas-view-test--refreshed) nil))
               ((symbol-function 'a2ui-canvas-layout-default-fonts)
                (lambda (&rest _) a2ui-canvas-view-test--fonts)))
       (unwind-protect
           (progn ,@body)
         (dolist (buffer (buffer-list))
           (unless (memq buffer before)
             (when (buffer-local-value 'a2ui-canvas--view buffer)
               (kill-buffer buffer))))))))

(defun a2ui-canvas-view-test--mount (session)
  "Mount SESSION's surface \"s\", render it, and return its view."
  (let* ((buffer (a2ui-canvas-mount session "s"))
         (view (buffer-local-value 'a2ui-canvas--view buffer)))
    (a2ui-canvas-render view)
    view))

(defun a2ui-canvas-view-test--reset ()
  "Forget the recorded paints and refreshes."
  (setq a2ui-canvas-view-test--painted nil
        a2ui-canvas-view-test--refreshed nil))

(defun a2ui-canvas-view-test--specs (view)
  "Return the specs of VIEW's strips, in order."
  (mapcar #'car (a2ui-canvas-view-strips view)))

(defun a2ui-canvas-view-test--expected-strips (view)
  "Return the number of strips VIEW's layout height needs."
  (ceiling (plist-get (a2ui-canvas-view-layout view) :height) a2ui-canvas-strip-height))

;;;; Strips

(ert-deftest a2ui-canvas-view-strips ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((view (a2ui-canvas-view-test--mount (a2ui-canvas-view-test--session 8)))
           (layout (a2ui-canvas-view-layout view))
           (height (plist-get layout :height))
           (specs (a2ui-canvas-view-test--specs view))
           (ids (mapcar (lambda (spec) (plist-get (cdr spec) :id)) specs))
           (count (length specs)))
      ;; 8 lines of 17 px with 8 px gaps and 12 px margins: 216 px,
      ;; cut into 32 px strips.
      (should (= height 216))
      (should (= count 7))
      (should (= count (a2ui-canvas-view-test--expected-strips view)))
      (should (= (a2ui-canvas-view-width view) a2ui-canvas-max-width))
      ;; Each spec is a canvas with a fresh uninterned :id.
      (dolist (spec specs)
        (should (eq (car spec) 'image))
        (should (eq (plist-get (cdr spec) :type) 'canvas))
        (should (eq (plist-get (cdr spec) :ascent) 'center))
        (should (eql (plist-get (cdr spec) :scale) 1))
        (should (= (plist-get (cdr spec) :data-width) a2ui-canvas-max-width)))
      (should (= (length (delete-dups (copy-sequence ids))) count))
      (dolist (id ids)
        (should (symbolp id))
        (should-not (eq id (intern-soft (symbol-name id)))))
      ;; The last strip is shorter.
      (should (equal (mapcar (lambda (spec) (plist-get (cdr spec) :data-height)) specs)
                     '(32 32 32 32 32 32 24)))
      (should (equal (mapcar (lambda (strip) (nth 1 strip)) (a2ui-canvas-view-strips view))
                     '(0 32 64 96 128 160 192)))
      ;; Every strip is painted and refreshed once.
      (should (= (length a2ui-canvas-view-test--painted) count))
      (should (= (length a2ui-canvas-view-test--refreshed) count))
      ;; Each strip starts with an opaque background rect.
      (pcase-dolist (`(,_spec ,y0 ,ops) (append (a2ui-canvas-view-strips view) nil))
        (should (eq (aref (aref ops 0) 0) 'rect))
        (should (= (logand (aref (aref ops 0) 5) #xFF000000) #xFF000000))
        (should (equal (aref ops 1) `[translate 0 ,(- y0)]))
        (should (equal (aref ops (1- (length ops))) [untranslate])))
      ;; The buffer: one line per strip, showing its spec.
      (with-current-buffer (a2ui-canvas-view-buffer view)
        (should (equal (buffer-name) "*a2ui: s*"))
        (should (derived-mode-p 'a2ui-canvas-mode))
        (should (derived-mode-p 'special-mode))
        (should a2ui-surface-mode)
        (should (eql line-spacing 0))
        (should truncate-lines)
        (should (= (count-lines (point-min) (point-max)) count))
        (goto-char (point-min))
        (dolist (spec specs)
          (should (eq (get-text-property (point) 'display) spec))
          (forward-line 1))
        ;; A text frame shows the placeholder text under the strips.
        (should (string-match-p "needs a graphic frame"
                                (buffer-substring-no-properties
                                 (point-min) (line-end-position 1))))))))

(ert-deftest a2ui-canvas-view-data-change-repaints-touched-strips ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((session (a2ui-canvas-view-test--session 8))
           (view (a2ui-canvas-view-test--mount session))
           (specs (a2ui-canvas-view-test--specs view)))
      (a2ui-canvas-view-test--reset)
      ;; A burst of changes schedules one render.
      (a2ui-apply-message session (a2ui-canvas-view-test--message
                                   "updateDataModel" "\"path\":\"/t5\",\"value\":\"changed\""))
      (let ((timer (a2ui-canvas-view-timer view)))
        (should (timerp timer))
        (a2ui-apply-message session (a2ui-canvas-view-test--message
                                     "updateDataModel" "\"path\":\"/t5\",\"value\":\"changed!\""))
        (should (eq (a2ui-canvas-view-timer view) timer)))
      (should-not a2ui-canvas-view-test--refreshed)
      (a2ui-canvas-render view)
      (should-not (a2ui-canvas-view-timer view))
      ;; t5's box is [12 112 W 17]: it meets the strips from 96 and
      ;; from 128, and only those are painted and refreshed.
      (let ((box (a2ui-canvas-node-box
                  (a2ui-canvas-layout-find (plist-get (a2ui-canvas-view-layout view) :root)
                                           "t5@"))))
        (should (= (aref box 1) 112)))
      (should (equal (a2ui-canvas-view-test--specs view) specs))
      (should (equal a2ui-canvas-view-test--refreshed (list (nth 4 specs) (nth 3 specs))))
      (should (equal a2ui-canvas-view-test--painted a2ui-canvas-view-test--refreshed))
      ;; Rendering again with nothing changed repaints nothing.
      (a2ui-canvas-view-test--reset)
      (a2ui-canvas-render view)
      (should-not a2ui-canvas-view-test--refreshed))))

(ert-deftest a2ui-canvas-view-height-change ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((session (a2ui-canvas-view-test--session 8))
           (view (a2ui-canvas-view-test--mount session))
           (specs (a2ui-canvas-view-test--specs view)))
      ;; Two more Texts: 266 px, so 9 strips.  The full strips above
      ;; the old end keep their specs; the old short last one is new.
      (a2ui-apply-message
       session (a2ui-canvas-view-test--message
                "updateComponents"
                "\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t1\",\"t2\",\"t3\",\"t4\",\"t5\",\"t6\",\"t7\",\"t8\",\"t9\",\"t10\"]},{\"id\":\"t9\",\"component\":\"Text\",\"text\":\"nine\"},{\"id\":\"t10\",\"component\":\"Text\",\"text\":\"ten\"}]"))
      (a2ui-canvas-view-test--reset)
      (a2ui-canvas-render view)
      (let ((grown (a2ui-canvas-view-test--specs view)))
        (should (= (length grown) (a2ui-canvas-view-test--expected-strips view)))
        (should (= (length grown) 9))
        (should (cl-every #'eq (seq-take grown 6) (seq-take specs 6)))
        (should-not (memq (nth 6 grown) specs))
        (with-current-buffer (a2ui-canvas-view-buffer view)
          (should (= (count-lines (point-min) (point-max)) 9)))
        ;; Dropping them again drops strips at the end.
        (a2ui-apply-message
         session (a2ui-canvas-view-test--message
                  "updateComponents"
                  "\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t1\",\"t2\",\"t3\"]}]"))
        (a2ui-canvas-render view)
        (let ((shrunk (a2ui-canvas-view-test--specs view)))
          (should (= (length shrunk) (a2ui-canvas-view-test--expected-strips view)))
          (should (eq (car shrunk) (car grown)))
          (with-current-buffer (a2ui-canvas-view-buffer view)
            (should (= (count-lines (point-min) (point-max)) (length shrunk)))))))))

(ert-deftest a2ui-canvas-view-paint-failure-is-retried ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((session (a2ui-canvas-view-test--session 8))
           (view (a2ui-canvas-view-test--mount session))
           (buffer (a2ui-canvas-view-buffer view))
           (specs (a2ui-canvas-view-test--specs view))
           (paint (symbol-function 'a2ui-canvas-paint))
           (failed nil))
      ;; Two more Texts give 9 strips: strips 6, 7 and 8 are new.
      (a2ui-apply-message
       session (a2ui-canvas-view-test--message
                "updateComponents"
                "\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t1\",\"t2\",\"t3\",\"t4\",\"t5\",\"t6\",\"t7\",\"t8\",\"t9\",\"t10\"]},{\"id\":\"t9\",\"component\":\"Text\",\"text\":\"nine\"},{\"id\":\"t10\",\"component\":\"Text\",\"text\":\"ten\"}]"))
      (a2ui-canvas-view-test--reset)
      ;; The first paint of a new strip fails, as the module's paint
      ;; of a canvas that is not displayed does.  No error escapes.
      (cl-letf (((symbol-function 'a2ui-canvas-paint)
                 (lambda (spec &rest args)
                   (if (or failed (memq spec specs))
                       (apply paint spec args)
                     (setq failed spec)
                     (error "Not a canvas, or not displayed yet")))))
        (a2ui-canvas-render view))
      (let ((strips (a2ui-canvas-view-strips view)))
        (should (= (length strips) 9))
        (should (eq failed (car (aref strips 6))))
        (should-not (nth 2 (aref strips 6)))
        (should-not (memq failed a2ui-canvas-view-test--refreshed))
        ;; The strips after the failing one are painted.
        (dolist (i '(7 8))
          (should (nth 2 (aref strips i)))
          (should (memq (car (aref strips i)) a2ui-canvas-view-test--refreshed)))
        ;; When a window shows the buffer, a window change schedules a
        ;; render, though the width and the scale stay the same, and
        ;; that render paints the failed strip only.
        (a2ui-canvas-view-test--reset)
        (save-window-excursion
          (set-window-buffer (selected-window) buffer)
          (cl-letf (((symbol-function 'a2ui-canvas--window)
                     (lambda (b) (car (get-buffer-window-list b nil t))))
                    ((symbol-function 'a2ui-canvas--width)
                     (lambda (v _window) (a2ui-canvas-view-width v))))
            (should-not (a2ui-canvas-view-timer view))
            (a2ui-canvas--window-changed (selected-window))
            (should (timerp (a2ui-canvas-view-timer view)))
            (a2ui-canvas-render view)
            (should (equal a2ui-canvas-view-test--refreshed (list failed)))
            (should (nth 2 (aref strips 6)))
            ;; With every strip painted, a window change renders nothing.
            (a2ui-canvas--window-changed (selected-window))
            (should-not (a2ui-canvas-view-timer view))))))))

(ert-deftest a2ui-canvas-view-width-change ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((view (a2ui-canvas-view-test--mount (a2ui-canvas-view-test--session 8)))
           (specs (a2ui-canvas-view-test--specs view)))
      ;; A new width gives every strip a new spec.
      (let ((a2ui-canvas-max-width 400))
        (a2ui-canvas-view-test--reset)
        (a2ui-canvas-render view))
      (let ((narrow (a2ui-canvas-view-test--specs view)))
        (should (= (a2ui-canvas-view-width view) 400))
        (should (= (length a2ui-canvas-view-test--refreshed) (length narrow)))
        (dolist (spec narrow)
          (should-not (memq spec specs))
          (should (= (plist-get (cdr spec) :data-width) 400)))))))

(ert-deftest a2ui-canvas-view-theme-change-repaints-all ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((view (a2ui-canvas-view-test--mount (a2ui-canvas-view-test--session 8)))
           (specs (a2ui-canvas-view-test--specs view)))
      (a2ui-canvas-view-test--reset)
      (puthash '("x" "Sans 14px" 0) [1 1 1 1] a2ui-canvas-layout--cache)
      (run-hook-with-args 'enable-theme-functions 'a2ui-canvas-view-test)
      ;; The measure cache is cleared, and a render is scheduled.
      (should-not (gethash '("x" "Sans 14px" 0) a2ui-canvas-layout--cache))
      (should (timerp (a2ui-canvas-view-timer view)))
      (a2ui-canvas-render view)
      (should (equal (a2ui-canvas-view-test--specs view) specs))
      (should (= (length a2ui-canvas-view-test--refreshed) (length specs)))
      (should (equal (sort (copy-sequence a2ui-canvas-view-test--refreshed)
                           (lambda (a b) (< (cl-position a specs) (cl-position b specs))))
                     specs))
      ;; Disabling a theme does the same.
      (a2ui-canvas-view-test--reset)
      (run-hook-with-args 'disable-theme-functions 'a2ui-canvas-view-test)
      (a2ui-canvas-render view)
      (should (= (length a2ui-canvas-view-test--refreshed) (length specs)))
      ;; So does a text scale change in the surface's buffer.
      (a2ui-canvas-view-test--reset)
      (with-current-buffer (a2ui-canvas-view-buffer view)
        (run-hooks 'text-scale-mode-hook))
      (a2ui-canvas-render view)
      (should (= (length a2ui-canvas-view-test--refreshed) (length specs))))))

(ert-deftest a2ui-canvas-view-delete-surface-kills-buffer ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((session (a2ui-canvas-view-test--session 3))
           (view (a2ui-canvas-view-test--mount session))
           (buffer (a2ui-canvas-view-buffer view)))
      (should (eq (a2ui-canvas-view session "s") view))
      (a2ui-apply-message session (a2ui-canvas-view-test--message "deleteSurface" nil))
      (should (timerp (a2ui-canvas-view-timer view)))
      (a2ui-canvas-render view)
      (should-not (buffer-live-p buffer))
      (should-not (a2ui-canvas-view session "s"))
      (should-not (a2ui-canvas-view-timer view)))))

(ert-deftest a2ui-canvas-view-kill-buffer-cancels-render ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((session (a2ui-canvas-view-test--session 3))
           (view (a2ui-canvas-view-test--mount session)))
      (a2ui-apply-message session (a2ui-canvas-view-test--message
                                   "updateDataModel" "\"path\":\"/t1\",\"value\":\"x\""))
      (should (timerp (a2ui-canvas-view-timer view)))
      (kill-buffer (a2ui-canvas-view-buffer view))
      (should-not (a2ui-canvas-view-timer view))
      (should-not (a2ui-canvas-view session "s"))
      ;; A later change for the surface is ignored.
      (a2ui-apply-message session (a2ui-canvas-view-test--message
                                   "updateDataModel" "\"path\":\"/t1\",\"value\":\"y\""))
      (should-not (a2ui-canvas-view-timer view)))))

(ert-deftest a2ui-canvas-view-chains-on-change ()
  (a2ui-canvas-view-test--with-stubs
    (let* ((seen nil)
           (session (a2ui-canvas-view-test--session 2)))
      (setf (a2ui-session-on-change-fn session) (lambda (id) (push id seen)))
      (a2ui-canvas-view-test--mount session)
      (a2ui-apply-message session (a2ui-canvas-view-test--message
                                   "updateDataModel" "\"path\":\"/t1\",\"value\":\"x\""))
      (should (equal seen '("s")))
      ;; Mounting again keeps the buffer and the listener.
      (should (eq (a2ui-canvas-mount session "s")
                  (a2ui-canvas-view-buffer (a2ui-canvas-view session "s")))))))

;;;; Theme and scale

(ert-deftest a2ui-canvas-view-colours ()
  (should (= (a2ui-canvas--colour "#102030") #xFF102030))
  (should (= (a2ui-canvas--colour "#ffffff") #xFFFFFFFF))
  (should (= (a2ui-canvas--colour "rgb:10/20/30") #xFF102030))
  (should-not (a2ui-canvas--colour "unspecified-bg"))
  (should-not (a2ui-canvas--colour nil))
  (should (= (a2ui-canvas--mix #xFF000000 #xFFFFFFFF 0.5) #xFF808080))
  (should (= (a2ui-canvas--mix #xFF102030 #xFF000000 0) #xFF102030)))

(ert-deftest a2ui-canvas-view-theme-from-faces ()
  (cl-letf* ((a2ui-canvas-style 'emacs)
             (colours '((default :background "#000000") (default :foreground "#ffffff")
                        (link :foreground "#00ff00") (error :foreground "#ff0000")
                        (region :background "#0000ff")))
             ((symbol-function 'face-attribute)
              (lambda (face attribute &rest _)
                (or (nth 2 (cl-find-if (lambda (e) (and (eq (nth 0 e) face)
                                                        (eq (nth 1 e) attribute)))
                                       colours))
                    'unspecified))))
    (let ((theme (a2ui-canvas-theme)))
      (should (= (plist-get theme :background) #xFF000000))
      (should (= (plist-get theme :foreground) #xFFFFFFFF))
      (should (= (plist-get theme :accent) #xFF00FF00))
      (should (= (plist-get theme :error) #xFFFF0000))
      (should (= (plist-get theme :region) #xFF0000FF))
      (should (= (plist-get theme :on-accent) #xFF000000))
      ;; Cards are the background moved 3.5% towards the foreground.
      (should (= (plist-get theme :surface) #xFF090909))
      (should (= (plist-get theme :border) #xFF2E2E2E))
      ;; Faces without a colour fall back to the default theme.
      (should (= (plist-get theme :warning)
                 (plist-get a2ui-canvas-layout-default-theme :warning)))
      (dolist (key '(:background :foreground :surface :border :accent :on-accent
                     :shadow :error :success :warning :hover :region :cursor))
        (should (natnump (plist-get theme key)))))))

(ert-deftest a2ui-canvas-view-hidpi ()
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'frame-scale-factor) (lambda (&rest _) 2.0)))
    (let ((a2ui-canvas-hidpi t))
      (should (= (a2ui-canvas--scale nil) 2.0)))
    (let ((a2ui-canvas-hidpi nil))
      (should (eql (a2ui-canvas--scale nil) 1)))
    (let ((a2ui-canvas-hidpi 'auto))
      (cl-letf (((symbol-function 'window-system) (lambda (&rest _) 'ns)))
        (should (eql (a2ui-canvas--scale nil) 1)))))
  ;; A 2x strip has twice the pixels and shows at its logical size.
  (let ((spec (a2ui-canvas--spec 300 128 2.0)))
    (should (= (plist-get (cdr spec) :data-width) 600))
    (should (= (plist-get (cdr spec) :data-height) 256))
    (should (= (plist-get (cdr spec) :scale) 0.5)))
  (let ((spec (a2ui-canvas--spec 300 128 1)))
    (should (= (plist-get (cdr spec) :data-width) 300))
    (should (eql (plist-get (cdr spec) :scale) 1))))

(ert-deftest a2ui-canvas-view-strip-ops ()
  ;; Ops are cut by box; a strip gets every op that meets it.
  (let* ((ops (vector (cons [0 0 10 10] [rect 0 0 10 10 1])
                      (cons [0 30 10 10] [rect 0 30 10 10 2])
                      (cons [0 60 10 10] [rect 0 60 10 10 3])))
         (strip (a2ui-canvas--strip-ops ops 32 100 32 #xFFFFFFFF)))
    (should (equal strip [[rect 0 0 100 32 #xFFFFFFFF] [translate 0 -32]
                          [rect 0 30 10 10 2] [rect 0 60 10 10 3] [untranslate]]))))

(provide 'a2ui-canvas-view-test)
;;; a2ui-canvas-view-test.el ends here
