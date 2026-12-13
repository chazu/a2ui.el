;;; a2ui-renderer-test.el --- Tests for renderer selection and inline canvas surfaces -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for story R10 of docs/canvas-renderer.md: `a2ui-renderer',
;; the dispatcher behind `a2ui-show-surface' and
;; `a2ui-vui-insert-surface', inline canvas surfaces in other buffers,
;; and `a2ui-surface-toggle-renderer'.  The batch frame cannot show
;; canvases, so the canvas is "available" only where a test stubs
;; `a2ui-canvas-unavailable-reason'.  The module and `canvas-refresh'
;; are stubbed as in test/a2ui-canvas-view-test.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui)
(require 'a2ui-canvas)
(require 'a2ui-canvas-view-test)
(require 'a2ui-canvas-input-test)

(defmacro a2ui-renderer-test--with-canvas (&rest body)
  "Run BODY as if the frame could show canvases, with the module stubbed.
Buffers that BODY makes are killed afterwards."
  (declare (indent 0) (debug t))
  `(a2ui-canvas-view-test--with-stubs
     (let ((a2ui-log-messages nil)
           (a2ui-canvas-input-test--sent nil)
           (before (buffer-list)))
       (cl-letf (((symbol-function 'a2ui-canvas-unavailable-reason) #'ignore)
                 ((symbol-function 'display-buffer) #'ignore))
         (unwind-protect
             (save-window-excursion ,@body)
           (dolist (buffer (buffer-list))
             (unless (memq buffer before)
               (kill-buffer buffer))))))))

(defun a2ui-renderer-test--session ()
  "Return a session with the test form as surface \"s\", vui attached.
The surface is not shown."
  (let ((session (a2ui-vui-attach (a2ui-canvas-input-test--session)))
        (a2ui-vui-auto-show nil))
    (dolist (m (a2ui-canvas-input-test--form-messages))
      (a2ui-apply-message session m))
    session))

(defun a2ui-renderer-test--value (session path)
  "Return the data model value at PATH of SESSION's surface \"s\"."
  (a2ui-get (a2ui-session-surface session "s") path))

;;;; Choosing

(ert-deftest a2ui-renderer-choose ()
  ;; The batch frame is not graphical: no canvas.
  (should (a2ui-canvas-unavailable-reason))
  (should-not (a2ui-canvas-available-p))
  (let ((a2ui-renderer 'auto)) (should (eq (a2ui-choose-renderer) 'vui)))
  (let ((a2ui-renderer 'vui)) (should (eq (a2ui-choose-renderer) 'vui)))
  ;; `canvas' falls back to vui, and says why.
  (let ((a2ui-renderer 'canvas)
        (said nil))
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args) (setq said (apply #'format-message format args)))))
      (should (eq (a2ui-choose-renderer) 'vui)))
    (should (string-match-p "not available (the frame is not graphical)" said)))
  ;; With a canvas, `auto' and `canvas' take it, and `vui' does not.
  (cl-letf (((symbol-function 'a2ui-canvas-unavailable-reason) #'ignore))
    (should (a2ui-canvas-available-p))
    (let ((a2ui-renderer 'auto)) (should (eq (a2ui-choose-renderer) 'canvas)))
    (let ((a2ui-renderer 'canvas)) (should (eq (a2ui-choose-renderer) 'canvas)))
    (let ((a2ui-renderer 'vui)) (should (eq (a2ui-choose-renderer) 'vui)))))

(ert-deftest a2ui-renderer-old-names ()
  (should (eq (indirect-function 'a2ui-show-surface) (indirect-function 'a2ui-display-surface)))
  (should (eq (indirect-function 'a2ui-vui-insert-surface)
              (indirect-function 'a2ui-insert-surface))))

;;;; Without a canvas

(ert-deftest a2ui-renderer-without-canvas-uses-vui ()
  (let ((a2ui-log-messages nil)
        (before (buffer-list)))
    (cl-letf (((symbol-function 'display-buffer) #'ignore))
      (unwind-protect
          (let* ((session (a2ui-renderer-test--session))
                 (buffer (a2ui-show-surface session "s")))
            (should (eq (car (a2ui-vui--view session "s")) buffer))
            (should-not (buffer-local-value 'a2ui-canvas--view buffer))
            (should (eq (a2ui-render-surface-buffer session "s") buffer))
            (with-temp-buffer
              (let ((instance (a2ui-vui-insert-surface session "s")))
                (should (vui-instance-p instance))
                (should (consp (a2ui-render-inline-bounds instance)))
                (should-not a2ui-canvas--inline-views))))
        (dolist (buffer (buffer-list))
          (unless (memq buffer before) (kill-buffer buffer)))))))

;;;; With a canvas

(ert-deftest a2ui-renderer-show-surface-mounts-canvas ()
  (a2ui-renderer-test--with-canvas
    (let* ((session (a2ui-renderer-test--session))
           (buffer (a2ui-show-surface session "s"))
           (view (buffer-local-value 'a2ui-canvas--view buffer)))
      (should view)
      (should (eq (a2ui-canvas-view session "s") view))
      (should (equal (buffer-name buffer) "*a2ui: s*"))
      (with-current-buffer buffer
        (should (derived-mode-p 'a2ui-canvas-mode))
        (should a2ui-surface-mode))
      (should (a2ui-canvas-view-strips view))
      ;; vui does not mount it too.
      (should-not (a2ui-vui--view session "s"))
      (should (eq (a2ui-render-surface-buffer session "s") buffer))
      ;; A change goes to the canvas, and vui shows no other buffer.
      (let ((buffers (buffer-list)))
        (a2ui-apply-message session (a2ui-canvas-view-test--message
                                     "updateDataModel" "\"path\":\"/name\",\"value\":\"Bo\""))
        (should (timerp (a2ui-canvas-view-timer view)))
        (should-not (a2ui-vui--view session "s"))
        (should (equal (buffer-list) buffers)))
      ;; Showing it again keeps its buffer.
      (should (eq (a2ui-show-surface session "s") buffer)))))

(ert-deftest a2ui-renderer-new-surface-shows-on-canvas ()
  ;; vui's change listener shows a new surface through the dispatcher.
  (a2ui-renderer-test--with-canvas
    (let ((a2ui-vui-auto-show t)
          (session (a2ui-vui-attach (a2ui-canvas-input-test--session))))
      (dolist (m (a2ui-canvas-input-test--form-messages))
        (a2ui-apply-message session m))
      (should (a2ui-canvas-view session "s"))
      (should-not (a2ui-vui--view session "s")))))

(ert-deftest a2ui-renderer-insert-surface-inserts-strips ()
  (a2ui-renderer-test--with-canvas
    (let ((session (a2ui-renderer-test--session)))
      (with-current-buffer (get-buffer-create "*a2ui-renderer-test chat*")
        (insert "before\n")
        (let* ((view (a2ui-vui-insert-surface session "s" (point) '(gptel ignore)))
               (bounds (a2ui-render-inline-bounds view)))
          (insert "after")
          (should (a2ui-canvas-view-p view))
          (should (memq view a2ui-canvas--inline-views))
          (should-not (a2ui-canvas-view session "s"))
          (should-not (a2ui-vui--view session "s"))
          ;; The strips sit between the text before and after.
          (should (equal bounds (cons 8 (cdr bounds))))
          (should (string-prefix-p "before\n" (buffer-string)))
          (should (string-suffix-p "\nafter" (buffer-string)))
          (should (equal (buffer-substring-no-properties (cdr bounds) (point-max)) "after"))
          ;; One read-only line per strip, showing its spec.
          (let ((specs (a2ui-canvas-view-test--specs view)))
            (should specs)
            (should (= (count-lines (car bounds) (cdr bounds)) (length specs)))
            (goto-char (car bounds))
            (dolist (spec specs)
              (should (eq (get-text-property (point) 'display) spec))
              (should (get-text-property (point) 'read-only))
              (should (eq (get-text-property (point) 'a2ui-canvas-view) view))
              (should (get-text-property (point) 'gptel))
              (forward-line 1)))
          (should-not (get-text-property (cdr bounds) 'read-only))
          ;; The canvas keys work on the strips, and only there.
          (goto-char (car bounds))
          (should (eq (key-binding (kbd "TAB")) #'a2ui-canvas-focus-next))
          (should (eq (key-binding (kbd "C-c C-t")) #'a2ui-surface-toggle-renderer))
          (should-not (eq (key-binding (kbd "g")) #'revert-buffer))
          (goto-char (point-max))
          (should-not (eq (key-binding (kbd "TAB")) #'a2ui-canvas-focus-next))
          ;; The rest of the buffer stays editable.
          (insert "!")
          (goto-char (point-min))
          (insert ">")
          (should (equal (a2ui-render-inline-bounds view)
                         (cons 9 (1+ (cdr bounds)))))
          ;; vui sees that the canvas shows it inline.
          (should (eq (a2ui-canvas--shows session "s") 'inline))
          (should (a2ui-render-shown-p session "s"))
          (should-not (a2ui-render-surface-buffer session "s")))))))

(ert-deftest a2ui-renderer-inline-updates-and-input ()
  (a2ui-renderer-test--with-canvas
    (let ((session (a2ui-renderer-test--session)))
      (with-current-buffer (get-buffer-create "*a2ui-renderer-test chat*")
        (insert "prompt> ")
        (let* ((view (a2ui-insert-surface session "s" (point-max)))
               (start (car (a2ui-render-inline-bounds view))))
          ;; In mid-line, the surface starts on a line of its own.
          (should (a2ui-canvas-view-newline view))
          (should (eq (char-after start) ?\n))
          ;; A data change renders the inline view again.
          (a2ui-apply-message session (a2ui-canvas-view-test--message
                                       "updateDataModel" "\"path\":\"/name\",\"value\":\"Bo\""))
          (should (timerp (a2ui-canvas-view-timer view)))
          (a2ui-canvas-render view)
          ;; TAB with point on the surface moves the focus.  Point
          ;; follows it, and stays on the surface.
          (goto-char (1+ start))
          (a2ui-canvas-focus-next)
          (should (equal (a2ui-canvas-view-focus view) "name@"))
          (should (eq (get-text-property (point) 'a2ui-canvas-view) view))
          ;; A focused field is edited through the strips' keymap, not
          ;; through a mode of the whole buffer.
          (should-not a2ui-canvas-field-mode)
          (should (eq (key-binding (kbd "x")) #'a2ui-canvas-field-edit))
          (let ((this-original-command #'self-insert-command)
                (last-command-event ?x))
            (a2ui-canvas-field-edit))
          (should (equal (a2ui-renderer-test--value session "/name") "Box"))
          (goto-char (point-max))
          (should-not (eq (key-binding (kbd "x")) #'a2ui-canvas-field-edit))
          ;; A click on the Send button sends its action.
          (set-window-buffer (selected-window) (current-buffer))
          (let* ((box (a2ui-canvas-input-test--box view "send@"))
                 (xy (a2ui-canvas-input-test--centre box))
                 (event (a2ui-canvas-input-test--event view 'mouse-1 (car xy) (cdr xy))))
            ;; The posn's position is on the strip, as Emacs gives it.
            (setf (nth 1 (nth 1 event)) (1+ start)
                  (nth 5 (nth 1 event)) (1+ start))
            (should (eq (a2ui-canvas--event-view event) view))
            (a2ui-canvas-mouse-click event))
          (should (equal (gethash "name" (car (a2ui-canvas-input-test--actions))) "send")))))))

(ert-deftest a2ui-renderer-inline-wheel-over-control ()
  ;; Over a control of an inline surface, the wheel and the mouse
  ;; events that the canvas does not use run what they run in the
  ;; chat buffer.
  (a2ui-renderer-test--with-canvas
    (let ((session (a2ui-renderer-test--session)))
      (with-current-buffer (get-buffer-create "*a2ui-renderer-test chat*")
        (insert "prompt> ")
        (let* ((view (a2ui-insert-surface session "s" (point-max)))
               (start (car (a2ui-render-inline-bounds view)))
               (xy (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "send@")))
               (chat-map (make-sparse-keymap))
               (scrolled nil)
               (chat nil))
          (set-window-buffer (selected-window) (current-buffer))
          (keymap-set chat-map "<mouse-3>" (lambda (e) (interactive "e") (push (car e) chat)))
          (use-local-map chat-map)
          (cl-flet ((event (type)
                      (let ((event (a2ui-canvas-input-test--event view type (car xy) (cdr xy))))
                        ;; The posn's position is on the strip, as Emacs gives it.
                        (setf (nth 1 (nth 1 event)) (1+ start)
                              (nth 5 (nth 1 event)) (1+ start))
                        event)))
            ;; The keymap of the inline text, also while a field is
            ;; edited.
            (a2ui-canvas-input-test--check-area-keys (a2ui-canvas-view-keymap view))
            (goto-char (1+ start))
            (a2ui-canvas-set-focus view "name@")
            (should (a2ui-canvas-view-field-key view))
            (a2ui-canvas-input-test--check-area-keys (a2ui-canvas-view-keymap view))
            (should (eq (key-binding [a2ui-canvas-area wheel-down] nil nil
                                     (event-start (event 'wheel-down)))
                        #'a2ui-canvas-mouse-pass-through))
            (cl-letf (((symbol-function 'mwheel-scroll)
                       (lambda (event &rest _) (interactive (list last-input-event))
                         (push event scrolled))))
              (dolist (type '(wheel-down wheel-up S-wheel-down double-wheel-down))
                (a2ui-canvas-mouse-pass-through (event type))))
            (should (equal (mapcar #'car (reverse scrolled))
                           '(wheel-down wheel-up S-wheel-down wheel-down)))
            (should (eq (posn-window (event-start (car scrolled))) (selected-window)))
            ;; mouse-3 runs the chat buffer's own command.
            (a2ui-canvas-mouse-pass-through (event 'mouse-3))
            (should (equal chat '(mouse-3)))))))))

(ert-deftest a2ui-renderer-inline-surface-deleted ()
  (a2ui-renderer-test--with-canvas
    (let ((session (a2ui-renderer-test--session)))
      (with-current-buffer (get-buffer-create "*a2ui-renderer-test chat*")
        (insert "a\n")
        (let ((view (a2ui-insert-surface session "s")))
          (insert "b")
          (a2ui-delete-surface session "s")
          (a2ui-canvas-render view)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         "a\nSurface s was deleted.\nb"))
          (should-not a2ui-canvas--inline-views)
          (should-not (a2ui-render-inline-bounds view)))))))

(ert-deftest a2ui-renderer-inline-text-removed ()
  ;; An inline view whose text went from its buffer is forgotten.
  (a2ui-renderer-test--with-canvas
    (let ((session (a2ui-renderer-test--session)))
      (with-current-buffer (get-buffer-create "*a2ui-renderer-test chat*")
        (let ((view (a2ui-insert-surface session "s")))
          (let ((inhibit-read-only t)) (erase-buffer))
          (should-not (a2ui-canvas--session-inline-views session))
          (should-not a2ui-canvas--inline-views)
          (should-not (a2ui-render-shown-p session "s"))
          (a2ui-canvas-render view)
          (should (equal (buffer-string) "")))))))

;;;; Toggling

(ert-deftest a2ui-renderer-toggle-keeps-data-model ()
  (a2ui-renderer-test--with-canvas
    (let* ((session (a2ui-renderer-test--session))
           (buffer (a2ui-show-surface session "s"))
           (view (buffer-local-value 'a2ui-canvas--view buffer)))
      (with-current-buffer buffer
        ;; Type in the field on the canvas.
        (a2ui-canvas-set-focus view "name@")
        (let ((this-original-command #'self-insert-command)
              (last-command-event ?!))
          (a2ui-canvas-field-edit))
        (should (equal (a2ui-renderer-test--value session "/name") "Ada!"))
        ;; To vui, in the same buffer.
        (a2ui-surface-toggle-renderer)
        (should (eq (current-buffer) buffer))
        (should (eq (car (a2ui-vui--view session "s")) buffer))
        (should-not (a2ui-canvas-view session "s"))
        (should-not a2ui-canvas--view)
        (should-not (buffer-live-p (a2ui-canvas-view-field view)))
        (should a2ui-surface-mode)
        (should (equal (a2ui-renderer-test--value session "/name") "Ada!"))
        (should (string-match-p "Ada!" (buffer-substring-no-properties (point-min) (point-max))))
        (should (eq (a2ui-render-surface-buffer session "s") buffer))
        ;; A change re-renders vui, and makes no canvas view.
        (a2ui-apply-message session (a2ui-canvas-view-test--message
                                     "updateDataModel" "\"path\":\"/agree\",\"value\":true"))
        (should-not (a2ui-canvas-view session "s"))
        ;; Back to the canvas, still in the same buffer.
        (a2ui-surface-toggle-renderer)
        (let ((new (a2ui-canvas-view session "s")))
          (should new)
          (should-not (eq new view))
          (should (eq a2ui-canvas--view new))
          (should (derived-mode-p 'a2ui-canvas-mode))
          (should a2ui-surface-mode)
          (should-not (a2ui-vui--view session "s"))
          (should (a2ui-canvas-view-strips new))
          ;; Only the focus is lost.
          (should-not (a2ui-canvas-view-focus new)))
        (should (equal (a2ui-renderer-test--value session "/name") "Ada!"))
        (should (eq (a2ui-renderer-test--value session "/agree") t))))))

(ert-deftest a2ui-renderer-toggle-to-canvas-needs-canvas ()
  (let ((a2ui-log-messages nil)
        (before (buffer-list)))
    (cl-letf (((symbol-function 'display-buffer) #'ignore))
      (unwind-protect
          (let* ((session (a2ui-renderer-test--session))
                 (buffer (a2ui-show-surface session "s")))
            (with-current-buffer buffer
              (should-error (a2ui-surface-toggle-renderer) :type 'user-error)
              (should (eq (car (a2ui-vui--view session "s")) buffer))))
        (dolist (buffer (buffer-list))
          (unless (memq buffer before) (kill-buffer buffer)))))
    (with-temp-buffer
      (should-error (a2ui-surface-toggle-renderer) :type 'user-error))))

(ert-deftest a2ui-renderer-toggle-inline ()
  (a2ui-renderer-test--with-canvas
    (let ((session (a2ui-renderer-test--session)))
      (with-current-buffer (get-buffer-create "*a2ui-renderer-test chat*")
        (insert "a\n")
        (let* ((view (a2ui-insert-surface session "s" nil '(gptel ignore)))
               (start (car (a2ui-render-inline-bounds view))))
          (insert "b")
          ;; Canvas strips to vui text, in the same place.
          (goto-char start)
          (a2ui-surface-toggle-renderer)
          (should-not a2ui-canvas--inline-views)
          (let ((instance (a2ui-canvas--vui-inline-at start)))
            (should instance)
            (should (= (car (a2ui-render-inline-bounds instance)) start))
            (should (get-text-property start 'gptel))
            (should (string-prefix-p "a\n" (buffer-string)))
            (should (string-suffix-p "\nb" (buffer-string)))
            ;; And back to canvas strips.
            (goto-char start)
            (a2ui-surface-toggle-renderer)
            (should-not (a2ui-canvas--vui-inline-at start))
            (let ((new (car a2ui-canvas--inline-views)))
              (should new)
              (should (equal (a2ui-canvas-view-properties new) '(gptel ignore)))
              (should (= (car (a2ui-render-inline-bounds new)) start))
              (should (string-suffix-p "\nb" (buffer-string))))))))))

(provide 'a2ui-renderer-test)
;;; a2ui-renderer-test.el ends here
