;;; a2ui-canvas-field-test.el --- Tests for TextFields edited in place on the canvas -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for TextField editing on canvas surfaces
;; (docs/canvas-renderer.md, section 5.3).  They run without the
;; native module and without a display, with the stubs of
;; test/a2ui-canvas-view-test.el, so the caret comes from the fake
;; measurer: a character of the 14 px test font is 7 px wide.  Keys
;; go through `execute-kbd-macro', so the real command loop looks
;; them up in the field's keymap and runs the remapped commands.  To
;; check the value after each key, each key is a keyboard macro of
;; its own (see `a2ui-canvas-field-test--type').

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui)
(require 'a2ui-canvas)
(require 'a2ui-canvas-view-test)
(require 'a2ui-canvas-input-test)

(defun a2ui-canvas-field-test--type (keys fn)
  "Run KEYS in the current buffer, and return FN's value after each.
KEYS is a `kbd' string, run as one keyboard macro, or a list of
them, each run as a keyboard macro of its own.  `execute-kbd-macro'
restores `this-command' when it returns, so the next macro would
see no `last-command'.  This sets `this-command' to the command just
run before each macro, as the command loop leaves it between keys."
  (mapcar (lambda (key)
            (setq this-command last-command)
            (execute-kbd-macro (kbd key))
            (funcall fn))
          (if (listp keys) keys (list keys))))

(defun a2ui-canvas-field-test--ops (view)
  "Return every op painted into VIEW's strips, in order."
  (cl-loop for strip across (a2ui-canvas-view-strips view)
           append (append (nth 2 strip) nil)))

(defun a2ui-canvas-field-test--texts (view)
  "Return the strings of the text ops painted into VIEW's strips."
  (delete-dups (cl-loop for op in (a2ui-canvas-field-test--ops view)
                        when (eq (aref op 0) 'text) collect (aref op 6))))

(defun a2ui-canvas-field-test--decoration (view type)
  "Return the field decorations of VIEW whose op is of TYPE."
  (cl-loop for (_box . op) in (a2ui-canvas--field-decorations view)
           when (eq (aref op 0) type) collect op))

(defun a2ui-canvas-field-test--node (view key)
  "Return the node KEY of VIEW."
  (gethash key (a2ui-canvas-view-nodes view)))

(defun a2ui-canvas-field-test--form (name)
  "Return the messages of the test form, with NAME as the value of /name."
  (append (a2ui-canvas-input-test--form-messages)
          (list (a2ui-canvas-view-test--message
                 "updateDataModel" (format "\"path\":\"/name\",\"value\":%S" name)))))

;;;; Editing commands

(ert-deftest a2ui-canvas-field-kill-yank-undo ()
  "Typing abc, then C-a C-k C-y C-y and C-/, through the wrapper."
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form ""))
    (let ((surface (a2ui-session-surface session "s"))
          (kill-ring nil)
          (kill-ring-yank-pointer nil))
      ;; TAB from no focus goes to the field, which is then edited.
      (execute-kbd-macro (kbd "TAB"))
      (should (equal (a2ui-canvas-view-focus view) "name@"))
      (should (equal (a2ui-canvas-view-field-key view) "name@"))
      (should a2ui-canvas-field-mode)
      ;; Printing keys, also those special-mode binds, and the editing
      ;; keys all reach the wrapper.
      (dolist (key '("a" "q" "SPC" "C-a" "C-k" "C-y" "M-y" "C-/" "DEL" "C-d" "M-w"
                     "C-w" "C-SPC" "C-f" "M-b" "C-t"))
        (should (eq (key-binding (kbd key)) #'a2ui-canvas-field-edit)))
      ;; Commands not remapped keep their meaning.
      (should (eq (key-binding (kbd "M-x")) #'execute-extended-command))
      (should (eq (key-binding (kbd "TAB")) #'a2ui-canvas-focus-next))
      (should (equal (a2ui-canvas-field-test--type
                      '("a" "b" "c" "C-a" "C-k" "C-y" "C-y" "C-/")
                      (lambda () (a2ui-get surface "/name")))
                     '("a" "ab" "abc" "abc" "" "abc" "abcabc" "abc")))
      (should (equal (car kill-ring) "abc"))
      ;; The commands ran in the hidden buffer, which holds the value
      ;; and point; the surface buffer did not change.
      (let ((field (a2ui-canvas-view-field view)))
        (should (equal (buffer-name field) " *a2ui-field*"))
        (with-current-buffer field
          (should (equal (buffer-string) "abc"))
          (should (= (point) 4))))
      (should (get-text-property (point-min) 'a2ui-canvas-strip))
      ;; The field is painted from the hidden buffer, with the caret
      ;; after the text: 3 characters of 7 px.
      (let ((inner (a2ui-canvas--field-inner (a2ui-canvas-field-test--node view "name@"))))
        (should (member "abc" (a2ui-canvas-field-test--texts view)))
        (should (equal (car (a2ui-canvas-field-test--decoration view 'text))
                       (vector 'text (aref inner 0) (aref inner 1) 0
                               (a2ui-canvas-layout-font-string '("Sans" normal normal 14))
                               (plist-get (a2ui-canvas-view-theme view) :foreground)
                               "abc")))
        (let ((caret (car (last (a2ui-canvas-field-test--decoration view 'rect)))))
          (should (= (aref caret 1) (+ (aref inner 0) 21)))
          (should (= (aref caret 3) 1))
          (should (eql (aref caret 5) (plist-get (a2ui-canvas-view-theme view) :cursor))))))))

(ert-deftest a2ui-canvas-field-prefix-and-region ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (let ((surface (a2ui-session-surface session "s"))
          (kill-ring nil)
          (kill-ring-yank-pointer nil)
          (transient-mark-mode t))
      (a2ui-canvas-set-focus view "name@")
      ;; Point starts at the end of the value.
      (with-current-buffer (a2ui-canvas-view-field view)
        (should (= (point) 4)))
      ;; A prefix argument reaches the command.
      (a2ui-canvas-field-test--type "C-u 3 z" #'ignore)
      (should (equal (a2ui-get surface "/name") "Adazzz"))
      (a2ui-canvas-field-test--type "M-2 DEL" #'ignore)
      (should (equal (a2ui-get surface "/name") "Adaz"))
      ;; C-SPC then C-a makes a region, painted in the region colour
      ;; from the start of the text to the old point.
      (a2ui-canvas-field-test--type "C-SPC C-a" #'ignore)
      (let ((inner (a2ui-canvas--field-inner (a2ui-canvas-field-test--node view "name@")))
            (region (seq-find (lambda (op) (eql (aref op 5) (plist-get (a2ui-canvas-view-theme view)
                                                                       :region)))
                              (a2ui-canvas-field-test--decoration view 'rect))))
        (should region)
        (should (= (aref region 1) (aref inner 0)))
        (should (= (aref region 3) 28)))
      ;; M-w copies the region; the value stays, and the mark goes.
      (a2ui-canvas-field-test--type "M-w" #'ignore)
      (should (equal (car kill-ring) "Adaz"))
      (should (equal (a2ui-get surface "/name") "Adaz"))
      (with-current-buffer (a2ui-canvas-view-field view)
        (should-not (region-active-p)))
      ;; A typed character deactivates the mark too.
      (a2ui-canvas-field-test--type "C-SPC C-e x" #'ignore)
      (should (equal (a2ui-get surface "/name") "Adazx"))
      (with-current-buffer (a2ui-canvas-view-field view)
        (should-not (region-active-p))))))

;;;; Checks

(ert-deftest a2ui-canvas-field-check-failure-under-field ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "TextField"))
    (let ((surface (a2ui-session-surface session "s"))
          (message "Enter a valid email."))
      ;; A fresh form shows no failure.
      (should-not (member message (a2ui-canvas-field-test--texts view)))
      (a2ui-canvas-set-focus view "checked@")
      (a2ui-canvas-field-test--type "x" #'ignore)
      (should (equal (a2ui-get surface "/email") "nopex"))
      ;; The failure shows under the field, in the error colour.
      (let* ((hit (a2ui-canvas-layout--prop (a2ui-canvas-field-test--node view "checked@") :hit))
             (op (seq-find (lambda (op) (and (eq (aref op 0) 'text) (equal (aref op 6) message)))
                           (a2ui-canvas-field-test--ops view))))
        (should op)
        (should (>= (aref op 2) (+ (aref hit 1) (aref hit 3))))
        (should (eql (aref op 5) (plist-get (a2ui-canvas-view-theme view) :error))))
      ;; A valid address makes it go away.
      (a2ui-canvas-field-test--type "C-a C-k a d a @ e x . o r g" #'ignore)
      (should (equal (a2ui-get surface "/email") "ada@ex.org"))
      (should-not (member message (a2ui-canvas-field-test--texts view))))))

(ert-deftest a2ui-canvas-field-number-validation ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "TextField"))
    ;; A number field with a pattern, as an agent would send it.
    (a2ui-apply-message
     session (a2ui-canvas-view-test--message
              "updateComponents"
              "\"components\":[{\"id\":\"number\",\"component\":\"TextField\",\"label\":\"Age\",\"variant\":\"number\",\"value\":{\"path\":\"/age\"},\"validationRegexp\":\"^[0-9]+$\"}]"))
    (a2ui-canvas-render view)
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-canvas-set-focus view "number@")
      (should a2ui-canvas-field-mode)
      ;; The value is written as typed, and the pattern is checked as
      ;; in vui.
      (a2ui-canvas-field-test--type "x" #'ignore)
      (should (equal (a2ui-get surface "/age") "36x"))
      (should (member "Invalid format." (a2ui-canvas-field-test--texts view)))
      (a2ui-canvas-field-test--type "DEL 7" #'ignore)
      (should (equal (a2ui-get surface "/age") "367"))
      (should-not (member "Invalid format." (a2ui-canvas-field-test--texts view))))))

;;;; Leaving the field

(ert-deftest a2ui-canvas-field-tab-leaves ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-canvas-set-focus view "name@")
      (a2ui-canvas-field-test--type "! TAB" #'ignore)
      (should (equal (a2ui-get surface "/name") "Ada!"))
      ;; TAB moved the focus to the check box, and the field is no
      ;; longer edited: q and SPC have their surface meanings again.
      (should (equal (a2ui-canvas-view-focus view) "agree@"))
      (should-not (a2ui-canvas-view-field-key view))
      (should-not a2ui-canvas-field-mode)
      (should-not (a2ui-canvas--field-decorations view))
      (should (eq (key-binding (kbd "SPC")) #'a2ui-canvas-press))
      ;; S-TAB goes back, and the field takes its value again.
      (execute-kbd-macro (kbd "<backtab>"))
      (should (equal (a2ui-canvas-view-focus view) "name@"))
      (should a2ui-canvas-field-mode)
      (with-current-buffer (a2ui-canvas-view-field view)
        (should (equal (buffer-string) "Ada!"))
        (should (= (point) 5))))))

(ert-deftest a2ui-canvas-field-ret-presses-primary ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (a2ui-canvas-set-focus view "name@")
    (should (eq (key-binding (kbd "RET")) #'a2ui-canvas-field-submit))
    (a2ui-canvas-field-test--type "C-a C-k B o b RET" #'ignore)
    ;; RET left the field for the primary Button, and pressed it with
    ;; the new value in its context.
    (should (equal (a2ui-canvas-view-focus view) "send@"))
    (should-not a2ui-canvas-field-mode)
    (let ((actions (a2ui-canvas-input-test--actions)))
      (should (= (length actions) 1))
      (should (equal (gethash "name" (car actions)) "send"))
      (should (equal (gethash "name" (gethash "context" (car actions))) "Bob"))))
  ;; Without a primary Button, RET only leaves the field.
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "TextField"))
    (a2ui-canvas-set-focus view "short@")
    (execute-kbd-macro (kbd "RET"))
    (should-not (a2ui-canvas-view-focus view))
    (should-not a2ui-canvas-field-mode)
    (should-not (a2ui-canvas-input-test--actions))))

(ert-deftest a2ui-canvas-field-c-g-leaves ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-canvas-set-focus view "name@")
      (should (eq (key-binding (kbd "C-g")) #'a2ui-canvas-field-quit))
      (execute-kbd-macro (kbd "C-g"))
      (should-not (a2ui-canvas-view-focus view))
      (should-not a2ui-canvas-field-mode)
      (should (equal (a2ui-get surface "/name") "Ada"))
      (should-not (a2ui-canvas-input-test--actions)))))

;;;; Painting and the mouse

(ert-deftest a2ui-canvas-field-obscured-bullets ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "TextField"))
    (let ((surface (a2ui-session-surface session "s")))
      (should-not (member "hunter2" (a2ui-canvas-field-test--texts view)))
      (a2ui-canvas-set-focus view "secret@")
      (a2ui-canvas-field-test--type "x" #'ignore)
      (should (equal (a2ui-get surface "/password") "hunter2x"))
      (let ((texts (a2ui-canvas-field-test--texts view)))
        (should (member (make-string 8 ?•) texts))
        (should-not (cl-some (lambda (text) (string-match-p "hunter" text)) texts)))
      ;; Its text cannot go to an edit buffer either.
      (should-error (a2ui-canvas-edit-text) :type 'user-error))))

(ert-deftest a2ui-canvas-field-click-places-point ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (let* ((surface (a2ui-session-surface session "s"))
           (box (a2ui-canvas-input-test--box view "name@"))
           (x (+ (aref box 0) (a2ui-canvas-layout--metric :field-padding-x) 8))
           (y (+ (aref box 1) (/ (aref box 3) 2))))
      ;; A click 8 px into the text is nearest the caret after "A".
      (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 x y))
      (should (equal (a2ui-canvas-view-focus view) "name@"))
      (with-current-buffer (a2ui-canvas-view-field view)
        (should (= (point) 2)))
      (a2ui-canvas-field-test--type "Z" #'ignore)
      (should (equal (a2ui-get surface "/name") "AZda"))
      ;; A click past the text puts point at the end.
      (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event
                                view 'mouse-1 (+ (aref box 0) (aref box 2) -2) y))
      (with-current-buffer (a2ui-canvas-view-field view)
        (should (= (point) 5))))))

(ert-deftest a2ui-canvas-field-scrolls-to-caret ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form ""))
    (a2ui-canvas-set-focus view "name@")
    (let* ((inner (a2ui-canvas--field-inner (a2ui-canvas-field-test--node view "name@")))
           (width (aref inner 2))
           ;; Twice as many 7 px characters as the field holds.
           (count (* 2 (/ width 7))))
      (with-current-buffer (a2ui-canvas-view-field view)
        (insert (make-string count ?m)))
      (a2ui-canvas--field-commit view (a2ui-canvas-field-test--node view "name@"))
      ;; The text scrolls left so the caret, at its end, is inside.
      (let ((scroll (a2ui-canvas-view-field-scroll view))
            (text (car (a2ui-canvas-field-test--decoration view 'text)))
            (caret (car (last (a2ui-canvas-field-test--decoration view 'rect)))))
        (should (> scroll 0))
        (should (= (aref text 1) (- (aref inner 0) scroll)))
        (should (<= (aref inner 0) (aref caret 1) (+ (aref inner 0) width -1))))
      ;; Back at the start, it scrolls back.
      (a2ui-canvas-field-test--type "C-a" #'ignore)
      (should (= (a2ui-canvas-view-field-scroll view) 0)))))

(ert-deftest a2ui-canvas-field-composing-text ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "caf"))
    (let ((surface (a2ui-session-surface session "s"))
          (ns-working-text "´"))
      (a2ui-canvas-set-focus view "name@")
      (should (eq (key-binding [ns-put-working-text]) #'a2ui-canvas-field-put-working-text))
      ;; The composed text shows at the caret, but is not the value.
      (a2ui-canvas-field-put-working-text)
      (should (equal (aref (car (a2ui-canvas-field-test--decoration view 'text)) 6) "caf´"))
      (should (equal (a2ui-get surface "/name") "caf"))
      ;; It is underlined, from the end of "caf" to the caret.
      (let ((inner (a2ui-canvas--field-inner (a2ui-canvas-field-test--node view "name@")))
            (line (car (a2ui-canvas-field-test--decoration view 'line))))
        (should line)
        (should (= (aref line 1) (+ (aref inner 0) 21)))
        (should (= (aref line 3) (+ (aref inner 0) 28))))
      ;; The input method takes it away and commits the character.
      (a2ui-canvas-field-unput-working-text)
      (a2ui-canvas-field-test--type "é" #'ignore)
      (should (equal (a2ui-get surface "/name") "café"))
      (should (equal (aref (car (a2ui-canvas-field-test--decoration view 'text)) 6) "café")))))

;;;; The data model and the field

(ert-deftest a2ui-canvas-field-agent-update ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (a2ui-canvas-set-focus view "name@")
    (a2ui-canvas-field-test--type "C-b" #'ignore)
    ;; The agent sets the value while the field is edited: the hidden
    ;; buffer takes it, and point stays where it was.
    (a2ui-apply-message
     session (a2ui-canvas-view-test--message
              "updateDataModel" "\"path\":\"/name\",\"value\":\"Grace\""))
    (a2ui-canvas-render view)
    (with-current-buffer (a2ui-canvas-view-field view)
      (should (equal (buffer-string) "Grace"))
      (should (= (point) 3)))
    (a2ui-canvas-field-test--type "!" #'ignore)
    (should (equal (a2ui-get (a2ui-session-surface session "s") "/name") "Gr!ace"))))

(ert-deftest a2ui-canvas-field-unbound-keeps-text ()
  (a2ui-canvas-input-test--with-view
      (view (list (a2ui-canvas-view-test--message
                   "createSurface" (format "\"catalogId\":%S" a2ui-basic-catalog-id))
                  (a2ui-canvas-view-test--message
                   "updateComponents"
                   "\"components\":[{\"id\":\"root\",\"component\":\"TextField\",\"label\":\"Note\",\"value\":\"hi\"}]")))
    (a2ui-canvas-set-focus view "root@")
    (a2ui-canvas-field-test--type "y o u" #'ignore)
    ;; No path to write to: the text stays in the field.
    (with-current-buffer (a2ui-canvas-view-field view)
      (should (equal (buffer-string) "hiyou")))
    (should (equal (aref (car (a2ui-canvas-field-test--decoration view 'text)) 6) "hiyou"))))

(ert-deftest a2ui-canvas-field-long-text-edit-buffer ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "TextField"))
    (let ((surface (a2ui-session-surface session "s"))
          (canvas (current-buffer)))
      ;; A longText field is not edited in place.
      (a2ui-canvas-set-focus view "long@")
      (should-not a2ui-canvas-field-mode)
      (should (eq (key-binding (kbd "C-c '")) #'a2ui-canvas-edit-text))
      ;; RET opens vui's edit buffer, and committing it writes the value.
      (a2ui-canvas-activate)
      (let ((edit (get-buffer "*a2ui-edit: Notes*")))
        (should (buffer-live-p edit))
        (with-current-buffer edit
          (should (equal (buffer-string) "First line\nSecond line"))
          (goto-char (point-max))
          (insert "\nThird line")
          (a2ui-edit-commit))
        (should-not (buffer-live-p edit)))
      (should (equal (a2ui-get surface "/notes") "First line\nSecond line\nThird line"))
      (with-current-buffer canvas
        (should-error (progn (a2ui-canvas-set-focus view "secret@")
                             (a2ui-canvas-set-focus view nil)
                             (a2ui-canvas-edit-text))
                      :type 'user-error)))))

(ert-deftest a2ui-canvas-field-buffer-killed-with-surface ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-field-test--form "Ada"))
    (a2ui-canvas-set-focus view "name@")
    (let ((field (a2ui-canvas-view-field view)))
      (should (buffer-live-p field))
      (kill-buffer (a2ui-canvas-view-buffer view))
      (should-not (buffer-live-p field)))))

(provide 'a2ui-canvas-field-test)
;;; a2ui-canvas-field-test.el ends here
