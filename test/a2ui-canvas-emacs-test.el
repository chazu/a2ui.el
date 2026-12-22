;;; a2ui-canvas-emacs-test.el --- Tests for the Emacs catalog on the canvas -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for the canvas layout of the Emacs catalog (the builders in
;; a2ui-emacs.el) and for the faces it turns into rich-text spans.
;; They need neither the native module nor a display: the layout
;; uses the fixed-width fake measurer, and the views use the stubs of
;; test/a2ui-canvas-view-test.el.  The module's own tests of rich text
;; are in test/a2ui-canvas-test.el.
;;
;; The fixtures whose layout does not depend on font-lock (Section,
;; Table, Picker, FileRef, Progress and Sparkline) have goldens in
;; golden/canvas/, as the basic catalog's do.  Rewrite them with
;; A2UI_UPDATE_GOLDEN=1.  Code, Diff and OrgText have none, because
;; their spans depend on the major modes of the Emacs that runs them.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'a2ui)
(require 'a2ui-emacs)
(require 'a2ui-canvas)
(require 'a2ui-canvas-layout-test)
(require 'a2ui-canvas-view-test)
(require 'a2ui-canvas-input-test)

(defconst a2ui-canvas-emacs-test--fixtures
  '("Section" "Table" "Diff" "Code" "OrgText" "Markdown" "Picker" "FileRef" "Progress" "Sparkline")
  "The Emacs catalog fixtures the canvas lays out.")

(defconst a2ui-canvas-emacs-test--golden-fixtures
  '("Section" "Table" "Markdown" "Picker" "FileRef" "Progress" "Sparkline")
  "The fixtures whose draw lists do not depend on font-lock.")

(defun a2ui-canvas-emacs-test--surface (name)
  "Return surface \"s\" of fixture catalog/NAME.jsonl."
  (a2ui-session-surface
   (a2ui-canvas-layout-test--session (a2ui-canvas-input-test--catalog name))
   "s"))

(defun a2ui-canvas-emacs-test--layout (name &optional width)
  "Lay out fixture NAME at WIDTH (default 320) with the fake measurer."
  (a2ui-canvas-layout-test--layout (a2ui-canvas-emacs-test--surface name) (or width 320)))

(defun a2ui-canvas-emacs-test--nodes (layout)
  "Return every node of LAYOUT, in document order."
  (let (nodes)
    (when (plist-get layout :root)
      (a2ui-canvas-layout-walk (plist-get layout :root) (lambda (n) (push n nodes))))
    (nreverse nodes)))

(defmacro a2ui-canvas-emacs-test--with-faces (faces &rest body)
  "Run BODY with FACES, a list of (FACE ATTRIBUTE VALUE), set.
Each attribute gets its old value back afterwards."
  (declare (indent 1) (debug t))
  `(let ((saved (mapcar (pcase-lambda (`(,face ,attribute ,_))
                          (list face attribute (face-attribute face attribute nil)))
                        ,faces)))
     (unwind-protect
         (progn
           (pcase-dolist (`(,face ,attribute ,value) ,faces)
             (set-face-attribute face nil attribute value))
           ,@body)
       (pcase-dolist (`(,face ,attribute ,value) saved)
         (set-face-attribute face nil attribute value)))))

;;;; Every fixture lays out

(ert-deftest a2ui-canvas-emacs-fixtures-have-no-placeholder ()
  (dolist (name a2ui-canvas-emacs-test--fixtures)
    (dolist (width '(320 800))
      (let* ((layout (a2ui-canvas-emacs-test--layout name width))
             (types (mapcar #'a2ui-canvas-node-type (a2ui-canvas-emacs-test--nodes layout))))
        (ert-info ((format "%s at %d" name width))
          (should (plist-get layout :root))
          (should (> (length (plist-get layout :ops)) 0))
          (should-not (member "placeholder" types))
          ;; No op draws the "[Type]" text of a placeholder.
          (seq-doseq (entry (plist-get layout :ops))
            (let ((op (cdr entry)))
              (when (memq (aref op 0) '(text rich))
                (should-not (string-match-p "\\`\\[[A-Z][A-Za-z]+\\]\\'" (aref op 6))))))
          ;; Every box lies inside the surface.
          (seq-doseq (entry (plist-get layout :ops))
            (pcase-let ((`[,x ,y ,w ,h] (car entry)))
              (should (<= 0 x (+ x w) (plist-get layout :width)))
              (should (<= 0 y (+ y h) (plist-get layout :height))))))))))

(defun a2ui-canvas-emacs-test--define-goldens ()
  "Define a golden test for each fixture that font-lock does not change."
  (dolist (name a2ui-canvas-emacs-test--golden-fixtures)
    (eval
     `(ert-deftest ,(intern (format "a2ui-canvas-emacs-golden/%s" name)) ()
        ,(format "Boxes and draw list of fixtures/catalog/%s.jsonl." name)
        (dolist (width '(320 800))
          (a2ui-canvas-layout-test--golden
           (format "%s-%d.eld" ,name width)
           (a2ui-canvas-layout-test--dump (a2ui-canvas-emacs-test--layout ,name width)))))
     t)))

(a2ui-canvas-emacs-test--define-goldens)

;;;; Faces as spans

(ert-deftest a2ui-canvas-emacs-code-spans-have-font-lock-colours ()
  ;; Batch Emacs leaves font-lock faces without colours, so give them some.
  (a2ui-canvas-emacs-test--with-faces '((font-lock-keyword-face :foreground "#a020f0")
                                        (font-lock-string-face :foreground "#8b2252"))
    (let* ((layout (a2ui-canvas-emacs-test--layout "Code"))
           (node (a2ui-canvas-layout-find (plist-get layout :root) "el@"))
           (string (a2ui-canvas-layout--prop node :string))
           (spans (a2ui-canvas-layout--prop node :spans))
           (keyword (a2ui-canvas-layout-colour "#a020f0"))
           (literal (a2ui-canvas-layout-colour "#8b2252")))
      (cl-flet ((colour-at (index)
                  (cl-loop for span across spans
                           when (and (<= (aref span 0) index) (< index (aref span 1)))
                           return (plist-get (aref span 2) :colour))))
        (should (equal string "(defun hello () \"Say hi.\" (message \"hi\"))"))
        ;; The colours are the faces' foregrounds, as ARGB fixnums.
        (should (eql keyword (a2ui-canvas-layout-colour
                              (face-attribute 'font-lock-keyword-face :foreground nil t))))
        (should (eql literal (a2ui-canvas-layout-colour
                              (face-attribute 'font-lock-string-face :foreground nil t))))
        (should (eql (colour-at (string-search "defun" string)) keyword))
        (should (eql (colour-at (string-search "\"hi\"" string)) literal))
        ;; The parenthesis has no face, so no span.
        (should-not (colour-at 0))
        ;; The text is in the code font, painted as a rich op.
        (should (equal (a2ui-canvas-layout--prop node :font) "Mono 13px"))
        (let ((op (cdr (seq-find (lambda (e) (and (eq (aref (cdr e) 0) 'rich)
                                                  (equal (aref (cdr e) 6) string)))
                                 (plist-get layout :ops)))))
          (should (equal (aref op 4) "Mono 13px"))
          (should (equal (aref op 7) spans)))
        ;; Text in no known language is plain text.
        (let ((plain (a2ui-canvas-layout-find (plist-get layout :root) "unknown@")))
          (should-not (a2ui-canvas-layout--prop plain :spans)))))))

(defface a2ui-canvas-emacs-test-bold '((t :foreground "#102030" :weight bold))
  "A face for the tests: a colour and a weight."
  :group 'a2ui)

(defface a2ui-canvas-emacs-test-plain '((t :foreground "#405060"))
  "A face for the tests: a colour."
  :group 'a2ui)

(defface a2ui-canvas-emacs-test-child '((t :inherit a2ui-canvas-emacs-test-plain :underline t))
  "A face for the tests: an underline, and the colour it inherits."
  :group 'a2ui)

(ert-deftest a2ui-canvas-emacs-face-attrs ()
  ;; A face name, with its weight.
  (should (equal (a2ui-canvas-layout-face-attrs 'a2ui-canvas-emacs-test-bold)
                 (list :colour #xFF102030 :weight 'bold)))
  ;; Inheritance.
  (should (equal (a2ui-canvas-layout-face-attrs 'a2ui-canvas-emacs-test-child)
                 (list :colour #xFF405060 :underline t)))
  ;; In a list of faces, the first that sets an attribute wins.
  (should (equal (a2ui-canvas-layout-face-attrs
                  '(a2ui-canvas-emacs-test-plain a2ui-canvas-emacs-test-bold))
                 (list :colour #xFF405060 :weight 'bold)))
  ;; An anonymous face, with inheritance.
  (should (equal (a2ui-canvas-layout-face-attrs
                  '(:background "#ffffff" :inherit a2ui-canvas-emacs-test-plain))
                 (list :colour #xFF405060 :background #xFFFFFFFF)))
  (should (equal (a2ui-canvas-layout-face-attrs '(foreground-color . "#010203"))
                 (list :colour #xFF010203)))
  ;; Lines, slants, families and relative heights.
  (should (equal (a2ui-canvas-layout-face-attrs
                  '(:underline (:color "#ff0000" :style wave) :strike-through t
                    :slant italic :family "Serif" :height 1.5))
                 (list :slant 'italic :underline #xFFFF0000 :strike-through t
                       :family "Serif" :scale 1.5)))
  ;; Nothing set, nothing unknown, no attributes.
  (should-not (a2ui-canvas-layout-face-attrs nil))
  (should-not (a2ui-canvas-layout-face-attrs 'a2ui-canvas-emacs-test-no-such-face))
  (should-not (a2ui-canvas-layout-face-attrs '(:weight normal :slant normal))))

(ert-deftest a2ui-canvas-emacs-font-lock-spans ()
  (let ((string (concat (propertize "if" 'face 'a2ui-canvas-emacs-test-plain)
                        " x "
                        (propertize "else" 'face 'a2ui-canvas-emacs-test-plain))))
    (should (equal (a2ui-canvas-layout-font-lock-spans string)
                   (vector (vector 0 2 '(:colour #xFF405060))
                           (vector 5 9 '(:colour #xFF405060))))))
  ;; Neighbouring runs with the same attributes give one span.
  (let ((string (concat (propertize "ab" 'face 'a2ui-canvas-emacs-test-plain)
                        (propertize "cd" 'face '(a2ui-canvas-emacs-test-plain)))))
    (should (equal (a2ui-canvas-layout-font-lock-spans string)
                   (vector (vector 0 4 '(:colour #xFF405060)))))))

(ert-deftest a2ui-canvas-emacs-org-link-span ()
  (let* ((layout (a2ui-canvas-emacs-test--layout "OrgText"))
         (node (a2ui-canvas-layout-find (plist-get layout :root) "root@"))
         (string (a2ui-canvas-layout--prop node :string))
         (start (string-search "Project page" string))
         (span (seq-find (lambda (s) (plist-get (aref s 2) :link))
                         (a2ui-canvas-layout--prop node :spans))))
    ;; Org's markup is hidden, and the link's text is its own span.
    (should (string-prefix-p "* Release notes\nShips three new components" string))
    (should span)
    (should (equal (plist-get (aref span 2) :link) "https://example.com"))
    (should (= (aref span 0) start))
    (should (= (aref span 1) (+ start (length "Project page"))))))

;;;; Markdown

(ert-deftest a2ui-canvas-emacs-markdown-text-and-spans ()
  (let* ((layout (a2ui-canvas-emacs-test--layout "Markdown"))
         (node (a2ui-canvas-layout-find (plist-get layout :root) "root@"))
         (string (a2ui-canvas-layout--prop node :string))
         (spans (append (a2ui-canvas-layout--prop node :spans) nil)))
    (cl-flet ((attrs-at (text)
                (let ((start (string-search text string)))
                  (aref (seq-find (lambda (s) (<= (aref s 0) start (1- (aref s 1)))) spans) 2))))
      (should (equal (a2ui-canvas-node-type node) "Text"))
      (should (string-prefix-p "Theory\n\nThe core idea" string))
      (should (string-search "• Parse blocks\n  ◦ then inline spans" string))
      (should (string-search "│ Quoted prose" string))
      (should (eq (plist-get (attrs-at "core") :weight) 'bold))
      (should (eq (plist-get (attrs-at "blocks") :slant) 'italic))
      (should (plist-get (attrs-at "inline") :family))
      (should (plist-get (attrs-at "(message") :family))
      ;; A link is a span with its target, as in Text.
      (should (equal (plist-get (attrs-at "spans") :link) "https://example.com"))
      (should (plist-get (attrs-at "Quoted") :colour)))))

;;;; Gauges

(ert-deftest a2ui-canvas-style-table-and-progress ()
  (dolist (style '(relay margin proof-sheet afterburn emacs))
    (let* ((a2ui-canvas-style style)
           (theme (a2ui-canvas-theme))
           (fonts (a2ui-canvas--fonts))
           (layout (lambda (name width)
                     (a2ui-canvas-layout-surface
                      (a2ui-canvas-emacs-test--surface name) width
                      :theme theme :fonts fonts :measure (a2ui-canvas-layout-fixed-measurer))))
           (bars (plist-get (funcall layout "Progress" 420) :ops)))
      ;; Only the six-pod gauge has a small integer range.
      (should (= (cl-count-if (lambda (entry) (eq (aref (cdr entry) 0) 'rect)) bars)
                 (if (memq style '(relay afterburn)) 11 6)))
      (dolist (width '(420 720))
        (let* ((table (funcall layout "Table" width))
               (ops (mapcar #'cdr (plist-get table :ops)))
               (head (seq-find (lambda (op) (and (eq (aref op 0) 'text)
                                                  (equal (aref op 6) "Service"))) ops)))
          (should (= (aref head 5) (or (plist-get theme :table-ink)
                                       (plist-get theme :foreground))))
          (when (eq style 'afterburn)
            (should (seq-some (lambda (op) (and (eq (aref op 0) 'rect)
                                                (= (aref op 5) #xFFFF781E))) ops)))
          (should (= (aref head 1) (if (or (= width 420) (eq style 'emacs))
                                       12 (plist-get (plist-get theme :metrics) :margin)))))))))

(ert-deftest a2ui-canvas-emacs-gauges-paint-rects-and-lines ()
  (let* ((layout (a2ui-canvas-emacs-test--layout "Progress"))
         (ops (mapcar #'cdr (plist-get layout :ops)))
         (rects (seq-filter (lambda (op) (eq (aref op 0) 'rect)) ops)))
    ;; A track and a fill per bar.  The first bar is a quarter full.
    (should (= (length rects) 6))
    (should (= (aref (nth 1 rects) 3) (/ (aref (nth 0 rects) 3) 4)))
    ;; Over the maximum is full, in the tone's colour.
    (should (= (aref (nth 5 rects) 3) (aref (nth 4 rects) 3)))
    (should (= (aref (nth 5 rects) 5) (plist-get a2ui-canvas-layout-default-theme :error)))
    (should (member "25%" (mapcar (lambda (op) (aref op 6))
                                  (seq-filter (lambda (op) (eq (aref op 0) 'text)) ops)))))
  (let* ((layout (a2ui-canvas-emacs-test--layout "Sparkline"))
         (lines (seq-filter (lambda (entry) (eq (aref (cdr entry) 0) 'line))
                            (plist-get layout :ops))))
    ;; p99 has five values, so four segments; 5xx has a gap and a
    ;; dash; the flat line has two segments.
    (should (= (length lines) 8))
    (dolist (entry lines)
      (pcase-let ((`[,x ,y ,w ,h] (car entry))
                  (op (cdr entry)))
        (should (<= x (min (aref op 1) (aref op 3)) (max (aref op 1) (aref op 3)) (+ x w)))
        (should (<= y (min (aref op 2) (aref op 4)) (max (aref op 2) (aref op 4)) (+ y h)))))))

;;;; Focus and activation

(ert-deftest a2ui-canvas-emacs-focus-order-matches-vui ()
  (dolist (name '("Section" "Table" "Diff" "Picker" "FileRef"))
    (ert-info (name)
      (a2ui-canvas-view-test--with-stubs
        (let ((a2ui-vui-auto-show t)
              (a2ui-log-messages nil)
              (session (a2ui-vui-attach (a2ui-canvas-input-test--session))))
          (save-window-excursion
            (dolist (m (a2ui-canvas-input-test--catalog name)) (a2ui-apply-message session m))
            (let* ((vui-buffer (car (a2ui-vui--view session "s")))
                   (vui-keys (a2ui-canvas-input-test--vui-order session))
                   (view (a2ui-canvas-view-test--mount session)))
              (unwind-protect
                  (progn
                    (should (> (length vui-keys) 1))
                    (should (equal (a2ui-canvas-focus-keys view) vui-keys)))
                (kill-buffer vui-buffer)))))))))

(defconst a2ui-canvas-emacs-test--diff
  "--- a/values.yaml\n+++ b/values.yaml\n@@ -1,2 +1,2 @@\n service: billing\n-replicas: 3\n+replicas: 5\n@@ -9,2 +9,2 @@\n port: 80\n-debug: true\n+debug: false\n"
  "A diff of two hunks to values.yaml.")

(defun a2ui-canvas-emacs-test--diff-messages ()
  "Return the messages of a Diff with a selection, Accept and Reject."
  (list (a2ui-canvas-view-test--message
         "createSurface" (format "\"catalogId\":%S" a2ui-emacs-catalog-id))
        (a2ui-canvas-view-test--message
         "updateComponents"
         "\"components\":[{\"id\":\"root\",\"component\":\"Diff\",\"file\":\"values.yaml\",
           \"diff\":{\"path\":\"/plan\"},\"selection\":{\"path\":\"/hunks\"},
           \"acceptAction\":{\"event\":{\"name\":\"apply\",\"context\":{\"hunks\":{\"path\":\"/hunks\"}}}},
           \"rejectAction\":{\"event\":{\"name\":\"discard\"}}}]")
        (a2ui-canvas-view-test--message
         "updateDataModel"
         (format "\"value\":{\"plan\":%s,\"hunks\":[1]}" (json-encode a2ui-canvas-emacs-test--diff)))))

(ert-deftest a2ui-canvas-emacs-diff-buttons-take-focus ()
  (let ((dir (make-temp-file "a2ui-canvas-diff" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "values.yaml" dir)
            (insert "service: billing\nreplicas: 3\n"))
          (a2ui-canvas-view-test--with-stubs
            (let ((a2ui-vui-auto-show t)
                  (a2ui-log-messages nil)
                  (a2ui-canvas-input-test--sent nil)
                  (session (a2ui-vui-attach
                            (a2ui-session-create
                             :name "test" :directory dir
                             :send-action-fn (lambda (m _) (push m a2ui-canvas-input-test--sent))))))
              (save-window-excursion
                (dolist (m (a2ui-canvas-emacs-test--diff-messages)) (a2ui-apply-message session m))
                (let* ((vui-buffer (car (a2ui-vui--view session "s")))
                       (vui-keys (a2ui-canvas-input-test--vui-order session))
                       (view (a2ui-canvas-view-test--mount session))
                       (surface (a2ui-session-surface session "s")))
                  (unwind-protect
                      (with-current-buffer (a2ui-canvas-view-buffer view)
                        ;; The hunk toggles, Accept, Reject and Ediff are in
                        ;; the focus order, in vui's order.
                        (should (equal (a2ui-canvas-focus-keys view)
                                       '("root@/hunk/0" "root@/hunk/1"
                                         "root@/accept" "root@/reject" "root@/ediff")))
                        (should (equal (a2ui-canvas-focus-keys view) vui-keys))
                        ;; The second hunk is selected; the count says so.
                        (should (seq-find (lambda (e) (and (eq (aref (cdr e) 0) 'text)
                                                           (equal (aref (cdr e) 6) "1 of 2 hunks")))
                                          (plist-get (a2ui-canvas-view-layout view) :ops)))
                        ;; RET on the first toggle selects that hunk too.
                        (a2ui-canvas-set-focus view "root@/hunk/0")
                        (a2ui-canvas-activate)
                        (should (equal (a2ui-get surface "/hunks") [0 1]))
                        (a2ui-canvas-render view)
                        ;; Accept sends its action with the selection.
                        (a2ui-canvas-set-focus view "root@/accept")
                        (a2ui-canvas-activate)
                        (let ((action (car (a2ui-canvas-input-test--actions))))
                          (should (equal (gethash "name" action) "apply"))
                          (should (equal (gethash "hunks" (gethash "context" action)) [0 1]))))
                    (kill-buffer vui-buffer))))))
          (delete-directory dir t))
      (when (file-directory-p dir) (delete-directory dir t)))))

(ert-deftest a2ui-canvas-emacs-section-folds ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Section"))
    (let ((surface (a2ui-session-surface (a2ui-canvas-view-session view) "s")))
      (cl-flet ((shown-p (key) (a2ui-canvas-layout-find
                                (plist-get (a2ui-canvas-view-layout view) :root) key)))
        (should (shown-p "open_body@"))
        (should-not (shown-p "shut_body@"))
        ;; Unfold the collapsed Section: view state, not the data model.
        (a2ui-canvas-set-focus view "shut@")
        (a2ui-canvas-activate)
        (a2ui-canvas-render view)
        (should (shown-p "shut_body@"))
        ;; A Section bound to the data model writes it.
        (a2ui-canvas-set-focus view "bound@")
        (a2ui-canvas-press)
        (should (eq (a2ui-get surface "/folded") t))
        (a2ui-canvas-render view)
        (should-not (shown-p "bound_body@"))
        ;; The heading shows whether it is folded.
        (should (string-prefix-p "▸ " (a2ui-canvas-layout--prop
                                      (gethash "bound@" (a2ui-canvas-view-nodes view))
                                      :string)))))))

(ert-deftest a2ui-canvas-emacs-table-select-and-row-action ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Table"))
    (let ((surface (a2ui-session-surface (a2ui-canvas-view-session view) "s")))
      ;; The selected row "search" is marked behind its cells.
      (let ((table (a2ui-canvas-layout-find (plist-get (a2ui-canvas-view-layout view) :root) "pick@")))
        (should (equal (a2ui-canvas-layout--prop table :selected) '(1))))
      ;; A click on the first row's mark selects it too.
      (let* ((xy (a2ui-canvas-input-test--centre
                  (a2ui-canvas-input-test--box view "pick@/select/0"))))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car xy) (cdr xy))))
      (should (equal (a2ui-canvas-view-focus view) "pick@/select/0"))
      (should (equal (a2ui-get surface "/chosen") ["search" "billing"]))
      ;; RET on a row's first cell runs the row action in its scope.
      (a2ui-canvas-render view)
      (a2ui-canvas-set-focus view "pick@/row/1")
      (a2ui-canvas-activate)
      (let ((action (car (a2ui-canvas-input-test--actions))))
        (should (equal (gethash "name" action) "open"))
        (should (equal (gethash "service" (gethash "context" action)) "search"))))))

(ert-deftest a2ui-canvas-emacs-picker-and-file-ref ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Picker"))
    (let ((surface (a2ui-session-surface (a2ui-canvas-view-session view) "s")))
      (should (equal (a2ui-canvas-layout--prop (gethash "env@" (a2ui-canvas-view-nodes view)) :label)
                     "staging"))
      (should (equal (a2ui-canvas-layout--prop (gethash "none@" (a2ui-canvas-view-nodes view)) :label)
                     "Select..."))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt collection &rest _)
                   (should (equal prompt "Region: "))
                   (should (equal collection '("Europe" "US")))
                   "US")))
        (a2ui-canvas-set-focus view "none@")
        (a2ui-canvas-activate))
      (should (equal (a2ui-get surface "/region") "us"))))
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "FileRef"))
    (let (visited)
      (cl-letf (((symbol-function 'a2ui-emacs-visit)
                 (lambda (_surface file line) (push (list file line) visited))))
        (a2ui-canvas-set-focus view "line@")
        (a2ui-canvas-activate)
        (let ((xy (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "labelled@"))))
          (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car xy) (cdr xy)))))
      (should (equal visited '(("DESIGN.md" nil) ("a2ui-core.el" 42))))
      ;; A FileRef is an underlined link.
      (let ((op (cdr (seq-find (lambda (e) (eq (aref (cdr e) 0) 'rich))
                               (plist-get (a2ui-canvas-view-layout view) :ops)))))
        (should (equal (aref op 7) [[0 15 (:underline t)]]))))))

(ert-deftest a2ui-canvas-emacs-link-click ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "OrgText"))
    (let* ((node (a2ui-canvas-layout-find (plist-get (a2ui-canvas-view-layout view) :root) "root@"))
           (string (a2ui-canvas-layout--prop node :string))
           (link (string-search "Project page" string))
           (box (a2ui-canvas-node-box node))
           (index 0)
           calls opened)
      (cl-letf (((symbol-function 'a2ui-canvas-index-at)
                 (lambda (&rest args) (push args calls) index))
                ((symbol-function 'a2ui-open-url)
                 (lambda (url) (push url opened))))
        ;; A click on the link's text opens its target.
        (setq index (+ link 3))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1
                                                                (+ (aref box 0) 5) (+ (aref box 1) 5)))
        (should (equal opened '("https://example.com")))
        ;; The module gets the node's text, font, width, the pixel in
        ;; the text, and the spans.
        (pcase-let ((`(,text ,font ,width ,x ,y ,spans) (car calls)))
          (should (equal text string))
          (should (equal font (a2ui-canvas-layout--prop node :font)))
          (should (= width (aref box 2)))
          (should (equal (list x y) '(5 5)))
          (should (equal spans (a2ui-canvas-layout--prop node :spans))))
        ;; Just past the link's end still counts; text elsewhere does not.
        (setq index (+ link (length "Project page")))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1
                                                                (+ (aref box 0) 5) (+ (aref box 1) 5)))
        (should (= (length opened) 2))
        (setq index 2)
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1
                                                                (+ (aref box 0) 5) (+ (aref box 1) 5)))
        (should (= (length opened) 2))))))

;;;; With the module

(ert-deftest a2ui-canvas-emacs-code-paints-font-lock-colours ()
  ;; The Code fixture, measured and painted by the module, shows the
  ;; keyword and string faces' colours in their own text.
  (skip-unless (and (a2ui-canvas-module-load t) (a2ui-canvas-module-p)))
  (a2ui-canvas-emacs-test--with-faces '((font-lock-keyword-face :foreground "#e00000")
                                        (font-lock-string-face :foreground "#0000e0"))
    (let* ((layout (a2ui-canvas-layout-surface
                    (a2ui-canvas-emacs-test--surface "Code") 600
                    :fonts '(:prose ("Sans" normal normal 14) :code ("Monospace" normal normal 16))))
           (node (a2ui-canvas-layout-find (plist-get layout :root) "el@"))
           (string (a2ui-canvas-layout--prop node :string))
           (font (a2ui-canvas-layout--prop node :font))
           (w (plist-get layout :width))
           (h (plist-get layout :height))
           (target (a2ui-canvas-buffer w h))
           (ops (vconcat (list `[rect 0 0 ,w ,h #xFFFFFFFF])
                         (mapcar #'cdr (plist-get layout :ops)))))
      (should (eq t (a2ui-canvas-paint target w h 1 ops)))
      (pcase-let ((`[,x ,y ,_ ,bh] (a2ui-canvas-node-box node)))
        (cl-flet ((column (text) (+ x (aref (a2ui-canvas-measure text font 0) 0)))
                  (find (x0 x1 pred)
                    (cl-loop for py from y below (+ y bh)
                             thereis (cl-loop for px from x0 below x1
                                              thereis (funcall pred (a2ui-canvas-pixel target px py))))))
          (let ((red (lambda (p) (and (> (logand (ash p -16) 255) 150)
                                      (< (logand (ash p -8) 255) 80) (< (logand p 255) 80))))
                (blue (lambda (p) (and (< (logand (ash p -16) 255) 80)
                                       (< (logand (ash p -8) 255) 80) (> (logand p 255) 150)))))
            ;; "defun" is red, "(message " is not.
            (should (find (column "(") (column "(defun") red))
            (should-not (find (column "(defun hello () \"Say hi.\" (") (column "(defun hello () \"Say hi.\" (message ")
                              red))
            ;; The string "hi" is blue.
            (let ((start (string-search "\"hi\"" string)))
              (should (find (column (substring string 0 start))
                            (column (substring string 0 (+ start 4)))
                            blue)))))))))

(provide 'a2ui-canvas-emacs-test)
;;; a2ui-canvas-emacs-test.el ends here
