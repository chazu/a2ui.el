;;; a2ui-canvas-layout-test.el --- Tests for the canvas layout -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for `a2ui-canvas-layout'.  They lay surfaces out with the
;; fixed-width fake measurer, so they need neither the native module
;; nor a display.
;;
;; Each basic-catalog fixture in fixtures/catalog/ is laid out at
;; widths 320 and 800 and compared with golden/canvas/NAME-WIDTH.eld.
;; Run with A2UI_UPDATE_GOLDEN=1 to rewrite the golden files.

;;; Code:

(require 'ert)
(require 'a2ui-core)
(require 'a2ui-canvas-layout)

(defconst a2ui-canvas-layout-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "The directory of this file.")

(defconst a2ui-canvas-layout-test--fonts
  '(:prose ("Sans" normal normal 14) :code ("Mono" normal normal 13))
  "Fonts of the test layouts.
With the fake measurer, a prose character is 7 px wide and a line is
17 px high.")

(defun a2ui-canvas-layout-test--session (messages)
  "Return a session with MESSAGES, JSON strings or objects, applied."
  (let ((session (a2ui-session-create :name "test" :send-action-fn #'ignore)))
    (dolist (m messages) (a2ui-apply-message session m))
    session))

(defun a2ui-canvas-layout-test--surface (components &optional data)
  "Return a basic-catalog surface \"s\" with COMPONENTS and DATA (JSON)."
  (a2ui-session-surface
   (a2ui-canvas-layout-test--session
    (delq nil
          (list (format "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":%S}}"
                        a2ui-basic-catalog-id)
                (format "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":%s}}"
                        components)
                (and data
                     (format "{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"s\",\"value\":%s}}"
                             data)))))
   "s"))

(defun a2ui-canvas-layout-test--layout (surface width)
  "Lay SURFACE out at WIDTH with the fake measurer and the test fonts."
  (a2ui-canvas-layout-surface surface width
                              :measure (a2ui-canvas-layout-fixed-measurer)
                              :fonts a2ui-canvas-layout-test--fonts))

(defun a2ui-canvas-layout-test--box (layout key)
  "Return the box of the node with KEY in LAYOUT."
  (a2ui-canvas-node-box (a2ui-canvas-layout-find (plist-get layout :root) key)))

;;;; Goldens

(defun a2ui-canvas-layout-test--dump (layout)
  "Return LAYOUT as the text of a golden file."
  (let ((print-escape-newlines t) (print-escape-nonascii nil)
        (print-length nil) (print-level nil)
        boxes)
    (when (plist-get layout :root)
      (a2ui-canvas-layout-walk
       (plist-get layout :root)
       (lambda (n) (push (list (a2ui-canvas-node-key n) (a2ui-canvas-node-type n)
                               (a2ui-canvas-node-box n))
                         boxes))))
    (cl-flet ((section (name items)
                (concat "(" name
                        (mapconcat (lambda (item) (concat "\n " (prin1-to-string item))) items "")
                        ")\n")))
      (concat (prin1-to-string (list :width (plist-get layout :width)
                                     :height (plist-get layout :height)))
              "\n"
              (section ":boxes" (nreverse boxes))
              (section ":interactive" (plist-get layout :interactive))
              (section ":ops" (append (plist-get layout :ops) nil))))))

(defun a2ui-canvas-layout-test--golden (name text)
  "Compare TEXT with golden file canvas/NAME, or rewrite it on request."
  (let ((file (expand-file-name (concat "golden/canvas/" name) a2ui-canvas-layout-test--dir))
        (coding-system-for-write 'utf-8-unix)
        (coding-system-for-read 'utf-8-unix))
    (if (getenv "A2UI_UPDATE_GOLDEN")
        (progn (make-directory (file-name-directory file) t)
               (with-temp-file file (insert text)))
      (should (equal text (with-temp-buffer
                            (insert-file-contents file)
                            (buffer-string)))))))

(defun a2ui-canvas-layout-test--basic-fixtures ()
  "Return the files of fixtures/catalog/ that use the basic catalog."
  (seq-filter
   (lambda (file)
     (with-temp-buffer
       (insert-file-contents file)
       (search-forward a2ui-basic-catalog-id nil t)))
   (directory-files (expand-file-name "fixtures/catalog/" a2ui-canvas-layout-test--dir)
                    t "\\.jsonl\\'")))

(defmacro a2ui-canvas-layout-test--define-goldens ()
  "Define a golden test for each basic-catalog fixture."
  `(progn
     ,@(mapcar
        (lambda (file)
          (let ((name (file-name-base file)))
            `(ert-deftest ,(intern (format "a2ui-canvas-layout-golden/%s" name)) ()
               ,(format "Boxes and draw list of fixtures/catalog/%s.jsonl." name)
               (let ((surface (a2ui-session-surface
                               (a2ui-canvas-layout-test--session (a2ui-read-jsonl ,file))
                               "s")))
                 (dolist (width '(320 800))
                   (a2ui-canvas-layout-test--golden
                    (format "%s-%d.eld" ,name width)
                    (a2ui-canvas-layout-test--dump
                     (a2ui-canvas-layout-test--layout surface width))))))))
        (a2ui-canvas-layout-test--basic-fixtures))))

(a2ui-canvas-layout-test--define-goldens)

(ert-deftest a2ui-canvas-layout-goldens-cover-the-basic-catalog ()
  "The golden tests cover the basic catalog's layout components."
  (let ((names (mapcar #'file-name-base (a2ui-canvas-layout-test--basic-fixtures))))
    (dolist (name '("Column" "Row" "List" "Card" "Divider" "Text"
                    "Button" "TextField" "CheckBox"))
      (should (member name names)))
    (should-not (member "Chart" names))))

;;;; The fake measurer

(ert-deftest a2ui-canvas-layout-fixed-measurer ()
  (let ((m (a2ui-canvas-layout-fixed-measurer)))
    ;; 14 px: 7 px a character, 17 px a line, baseline at 14
    (should (equal (funcall m "hello" "Sans 14px" 0) [35 17 14 1]))
    (should (equal (funcall m "" "Sans 14px" 0) [0 17 14 1]))
    (should (equal (funcall m "a\nbcd" "Sans 14px" 0) [21 34 14 2]))
    ;; Wraps at spaces: 10 characters a line at 70 px
    (should (equal (funcall m "aaaa bbbb cccc" "Sans 14px" 70) [63 34 14 2]))
    ;; A long word breaks anywhere
    (should (equal (funcall m "abcdefghijklmnopqrstuvwxy" "Sans 14px" 70) [70 51 14 3]))
    ;; The size comes from the font
    (should (equal (funcall m "ab" "Sans Bold 20px" 0) [20 25 20 1]))))

;;;; Fonts

(ert-deftest a2ui-canvas-layout-font-strings ()
  (should (equal (a2ui-canvas-layout-font-string '("Sans" normal normal 13)) "Sans 13px"))
  (should (equal (a2ui-canvas-layout-font-string '("DejaVu Sans" bold italic 18))
                 "DejaVu Sans Bold Italic 18px"))
  (should (equal (a2ui-canvas-layout-font-string '("Iosevka" semi-bold oblique 12))
                 "Iosevka Semi-Bold Oblique 12px")))

(ert-deftest a2ui-canvas-layout-face-fonts ()
  "A face gives a family, weight, slant and pixel size, also in batch."
  (let ((spec (a2ui-canvas-layout-face-spec 'fixed-pitch nil "Monospace")))
    (should (stringp (nth 0 spec)))
    (should (symbolp (nth 1 spec)))
    (should (symbolp (nth 2 spec)))
    (should (and (integerp (nth 3 spec)) (> (nth 3 spec) 0))))
  (should (string-match-p "[0-9]+px\\'" (a2ui-canvas-layout-face-font 'bold)))
  (let ((fonts (a2ui-canvas-layout-default-fonts)))
    (should (plist-get fonts :prose))
    (should (plist-get fonts :code))))

(ert-deftest a2ui-canvas-layout-heading-fonts ()
  "Headings are bold prose, scaled; captions keep the prose font."
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},
                     {\"id\":\"a\",\"component\":\"Text\",\"text\":\"Big\",\"variant\":\"h1\"},
                     {\"id\":\"b\",\"component\":\"Text\",\"text\":\"Small\",\"variant\":\"caption\"}]")
                  800))
         (ops (mapcar #'cdr (plist-get layout :ops))))
    (should (equal (aref (nth 0 ops) 4) "Sans Bold 18px"))
    (should (equal (aref (nth 1 ops) 4) "Sans 14px"))
    ;; The caption's colour is the theme's shadow colour
    (should (equal (aref (nth 1 ops) 5)
                   (plist-get a2ui-canvas-layout-default-theme :shadow)))))

;;;; Layout

(ert-deftest a2ui-canvas-layout-row-wraps ()
  "A Row whose children do not fit stacks them as a column."
  (let* ((surface (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Row\",\"children\":[\"a\",\"b\"]},
                     {\"id\":\"a\",\"component\":\"Text\",\"text\":\"aaaaaaaaaaaaaaaaaaaa\"},
                     {\"id\":\"b\",\"component\":\"Text\",\"text\":\"bbbbbbbbbbbbbbbbbbbb\"}]"))
         (wide (a2ui-canvas-layout-test--layout surface 800))
         (narrow (a2ui-canvas-layout-test--layout surface 320)))
    ;; 20 characters are 140 px; two plus a 12 px gap fit in 776
    (should (equal (a2ui-canvas-layout-test--box wide "a@") [12 12 140 17]))
    (should (equal (a2ui-canvas-layout-test--box wide "b@") [164 12 140 17]))
    (should (= (plist-get wide :height) 41))
    ;; They need 292 px.  At 320 the inner width is 296, so they fit.
    ;; At 300 it is 276, so they stack.
    (let ((tight (a2ui-canvas-layout-test--layout surface 300)))
      (should (equal (a2ui-canvas-layout-test--box tight "a@") [12 12 276 17]))
      (should (equal (a2ui-canvas-layout-test--box tight "b@") [12 37 276 17]))
      (should (a2ui-canvas-layout--prop (plist-get tight :root) :wrapped)))
    (should-not (a2ui-canvas-layout--prop (plist-get narrow :root) :wrapped))))

(ert-deftest a2ui-canvas-layout-row-wraps-fixture ()
  "The Row fixture's two fields share a line at 800 and stack at 320."
  (let ((surface (a2ui-session-surface
                  (a2ui-canvas-layout-test--session
                   (a2ui-read-jsonl (expand-file-name "fixtures/catalog/Row.jsonl"
                                                      a2ui-canvas-layout-test--dir)))
                  "s")))
    (let ((wide (a2ui-canvas-layout-test--layout surface 800)))
      (should (= (aref (a2ui-canvas-layout-test--box wide "f1@") 1)
                 (aref (a2ui-canvas-layout-test--box wide "f2@") 1))))
    (let ((narrow (a2ui-canvas-layout-test--layout surface 320)))
      (should (< (aref (a2ui-canvas-layout-test--box narrow "f1@") 1)
                 (aref (a2ui-canvas-layout-test--box narrow "f2@") 1)))
      (should (= (aref (a2ui-canvas-layout-test--box narrow "f1@") 0)
                 (aref (a2ui-canvas-layout-test--box narrow "f2@") 0))))))

(ert-deftest a2ui-canvas-layout-row-weights-and-justify ()
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"w\",\"j\"]},
                     {\"id\":\"w\",\"component\":\"Row\",\"children\":[\"a\",\"b\",\"c\"]},
                     {\"id\":\"a\",\"component\":\"Text\",\"text\":\"ab\"},
                     {\"id\":\"b\",\"component\":\"Text\",\"text\":\"cd\",\"weight\":1},
                     {\"id\":\"c\",\"component\":\"Text\",\"text\":\"ef\",\"weight\":3},
                     {\"id\":\"j\",\"component\":\"Row\",\"justify\":\"end\",\"children\":[\"d\"]},
                     {\"id\":\"d\",\"component\":\"Text\",\"text\":\"gh\"}]")
                  424)))
    ;; Inner width 400: a takes 14, the gaps 24, and b and c share 362
    (should (equal (a2ui-canvas-layout-test--box layout "a@") [12 12 14 17]))
    (should (equal (a2ui-canvas-layout-test--box layout "b@") [38 12 90 17]))
    (should (equal (a2ui-canvas-layout-test--box layout "c@") [140 12 271 17]))
    ;; justify end puts the child at the right edge
    (should (equal (a2ui-canvas-layout-test--box layout "d@") [398 37 14 17]))))

(ert-deftest a2ui-canvas-layout-text-wraps ()
  "Text wraps at the available width to the expected line count."
  (let* ((text (string-join (make-list 20 "word") " "))
         (surface (a2ui-canvas-layout-test--surface
                   (format "[{\"id\":\"root\",\"component\":\"Text\",\"text\":%S}]" text))))
    ;; 99 characters.  At 320, 296 px hold 42 characters: 8 words a line
    (let* ((layout (a2ui-canvas-layout-test--layout surface 320))
           (root (plist-get layout :root)))
      (should (= (a2ui-canvas-layout--prop root :lines) 3))
      (should (equal (a2ui-canvas-node-box root) [12 12 296 51])))
    ;; At 800, 776 px hold 110 characters: one line
    (should (= (a2ui-canvas-layout--prop
                (plist-get (a2ui-canvas-layout-test--layout surface 800) :root) :lines)
               1))))

(ert-deftest a2ui-canvas-layout-max-width ()
  (let ((surface (a2ui-canvas-layout-test--surface
                  "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"x\"}]")))
    (should (= (plist-get (a2ui-canvas-layout-test--layout surface 2000) :width) 960))
    (let ((a2ui-canvas-max-width 500))
      (should (= (plist-get (a2ui-canvas-layout-test--layout surface 2000) :width) 500)))
    (should (= (plist-get (a2ui-canvas-layout-test--layout surface 320) :width) 320))))

(ert-deftest a2ui-canvas-layout-card ()
  "A Card insets its child by padding and border, and paints a rounded rect."
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Card\",\"child\":\"t\"},
                     {\"id\":\"t\",\"component\":\"Text\",\"text\":\"hi\"}]")
                  320))
         (first (aref (plist-get layout :ops) 0)))
    (should (equal (a2ui-canvas-layout-test--box layout "root@") [12 12 296 43]))
    (should (equal (a2ui-canvas-layout-test--box layout "t@") [25 25 270 17]))
    (should (equal (car first) [12 12 296 43]))
    (should (eq (aref (cdr first) 0) 'rrect))))

(ert-deftest a2ui-canvas-layout-templates-and-keys ()
  "Template children get keys with their item scope; hidden ones go."
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"List\",\"children\":{\"path\":\"/items\",\"componentId\":\"item\"}},
                     {\"id\":\"item\",\"component\":\"Text\",\"text\":{\"path\":\"name\"},\"visible\":{\"path\":\"on\"}}]"
                   "{\"items\":[{\"name\":\"a\",\"on\":true},{\"name\":\"b\",\"on\":false},{\"name\":\"c\",\"on\":true}]}")
                  320))
         keys)
    (a2ui-canvas-layout-walk (plist-get layout :root)
                             (lambda (n) (push (a2ui-canvas-node-key n) keys)))
    (should (equal (nreverse keys) '("root@" "item@/items/0" "item@/items/2")))))

(ert-deftest a2ui-canvas-layout-markdown-spans ()
  "Markdown in Text becomes a rich op with spans."
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"**b** *i* `c` [l](https://x.org)\"}]")
                  800))
         (op (cdr (aref (plist-get layout :ops) 0)))
         (accent (plist-get a2ui-canvas-layout-default-theme :accent)))
    (should (eq (aref op 0) 'rich))
    (should (equal (aref op 6) "b i c l"))
    (should (equal (aref op 7)
                   (vector [0 1 (:weight bold)]
                           [2 3 (:slant italic)]
                           [4 5 (:family "Mono")]
                           (vector 6 7 (list :colour accent :underline t :link "https://x.org")))))))

(ert-deftest a2ui-canvas-layout-interactive-boxes ()
  "Interactive components are listed in document order with their boxes."
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"f\",\"row\"]},
                     {\"id\":\"f\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/n\"}},
                     {\"id\":\"row\",\"component\":\"Row\",\"children\":[\"c\",\"b\"]},
                     {\"id\":\"c\",\"component\":\"CheckBox\",\"label\":\"Ok\",\"value\":true},
                     {\"id\":\"bl\",\"component\":\"Text\",\"text\":\"Go\"},
                     {\"id\":\"b\",\"component\":\"Button\",\"child\":\"bl\",\"action\":{\"event\":{\"name\":\"go\"}}}]"
                   "{\"n\":\"Ada\"}")
                  320))
         (interactive (plist-get layout :interactive)))
    (should (equal (mapcar (lambda (i) (list (nth 0 i) (nth 1 i))) interactive)
                   '(("f@" "TextField") ("c@" "CheckBox") ("b@" "Button"))))
    ;; A TextField's box is its field, under its label
    (should (equal (nth 2 (nth 0 interactive)) [12 33 296 29]))
    ;; A CheckBox and a Button keep their natural widths
    (should (equal (nth 2 (nth 1 interactive)) [12 70 38 29]))
    (should (equal (nth 2 (nth 2 interactive)) [62 70 38 29]))))

(ert-deftest a2ui-canvas-layout-ops-carry-boxes ()
  "Every op's box lies within the surface."
  (dolist (file (a2ui-canvas-layout-test--basic-fixtures))
    (let* ((surface (a2ui-session-surface
                     (a2ui-canvas-layout-test--session (a2ui-read-jsonl file)) "s"))
           (layout (a2ui-canvas-layout-test--layout surface 320)))
      (seq-doseq (entry (plist-get layout :ops))
        (pcase-let ((`[,x ,y ,w ,h] (car entry)))
          (should (and (>= x 0) (>= y 0) (>= w 0) (>= h 0)))
          (should (<= (+ x w) (plist-get layout :width)))
          (should (<= (+ y h) (plist-get layout :height))))))))

(ert-deftest a2ui-canvas-layout-no-root ()
  (let ((layout (a2ui-canvas-layout-test--layout
                 (a2ui-canvas-layout-test--surface
                  "[{\"id\":\"x\",\"component\":\"Text\",\"text\":\"x\"}]")
                 320)))
    (should-not (plist-get layout :root))
    (should (= (plist-get layout :height) 0))
    (should (equal (plist-get layout :ops) []))))

(ert-deftest a2ui-canvas-layout-no-placeholders ()
  "Every basic-catalog fixture lays out with no placeholder."
  (dolist (file (a2ui-canvas-layout-test--basic-fixtures))
    (let* ((surface (a2ui-session-surface
                     (a2ui-canvas-layout-test--session (a2ui-read-jsonl file)) "s"))
           (layout (a2ui-canvas-layout-test--layout surface 320)))
      (a2ui-canvas-layout-walk (plist-get layout :root)
                               (lambda (n) (should-not (equal (a2ui-canvas-node-type n) "placeholder"))))
      (seq-doseq (entry (plist-get layout :ops))
        (let ((op (cdr entry)))
          (should-not (and (eq (aref op 0) 'text)
                           (let ((case-fold-search nil))
                             (string-match-p "\\`\\[[A-Z][A-Za-z]*\\]\\'" (aref op 6))))))))))

(ert-deftest a2ui-canvas-layout-svg-path ()
  "SVG path data becomes absolute M, L, C and Z commands."
  (should (equal (a2ui-canvas-layout-svg-path "M1 2 l3 4 H10 v-2 h-1 V1 z m1,1 2 2")
                 '((M 1.0 2.0) (L 4.0 6.0) (L 10.0 6.0) (L 10.0 4.0) (L 9.0 4.0)
                   (L 9.0 1.0) (Z) (M 2.0 3.0) (L 4.0 5.0))))
  ;; Compact numbers: signs and dots separate them.
  (should (equal (a2ui-canvas-layout-svg-path "M1-2.5.5.5L.5-1e1")
                 '((M 1.0 -2.5) (L 0.5 0.5) (L 0.5 -10.0))))
  ;; A quadratic becomes a cubic; S and T mirror the last control.
  (should (equal (a2ui-canvas-layout-svg-path "M0 0Q3 3 6 0T12 0")
                 '((M 0.0 0.0) (C 2.0 2.0 4.0 2.0 6.0 0.0) (C 8.0 -2.0 10.0 -2.0 12.0 0.0))))
  (should (equal (a2ui-canvas-layout-svg-path "M0 0C1 1 2 1 3 0s2-1 3 0")
                 '((M 0.0 0.0) (C 1.0 1.0 2.0 1.0 3.0 0.0) (C 4.0 -1.0 5.0 -1.0 6.0 0.0))))
  ;; A half circle is two quarter-turn cubics that end at the arc's end.
  (let ((arc (a2ui-canvas-layout-svg-path "M0 0A5 5 0 0 1 10 0")))
    (should (= (length arc) 3))
    (should (equal (last (car (last arc)) 2) '(10.0 0.0)))
    (should (< (abs (- (nth 5 (nth 1 arc)) 5)) 1e-9))
    (should (< (abs (- (nth 6 (nth 1 arc)) -5)) 1e-9)))
  ;; Flags may touch: "a1 1 0 00 1 1".
  (should (= (length (a2ui-canvas-layout-svg-path "M0 0a1 1 0 001 1")) 2))
  (should-not (a2ui-canvas-layout-svg-path "M0 0 L1"))
  (should-not (a2ui-canvas-layout-svg-path "1 2")))

(ert-deftest a2ui-canvas-layout-icon-svg-path ()
  "An Icon with an svgPath is a path op scaled from 24 px to a line."
  (let* ((layout (a2ui-canvas-layout-test--layout
                  (a2ui-canvas-layout-test--surface
                   "[{\"id\":\"root\",\"component\":\"Icon\",\"name\":{\"svgPath\":\"M0 0L24 24Z\"}}]")
                  320))
         (entry (aref (plist-get layout :ops) 0)))
    ;; A line of the test font is 17 px high.
    (should (equal (car entry) [12 12 17 17]))
    (should (equal (cdr entry)
                   (vector 'path [M 12.0 12.0 L 29.0 29.0 Z]
                           (plist-get a2ui-canvas-layout-default-theme :foreground) nil 0)))))

(ert-deftest a2ui-canvas-layout-modal-card ()
  "An open Modal is a card over a scrim, and only it takes input."
  (let* ((surface (a2ui-session-surface
                   (a2ui-canvas-layout-test--session
                    (a2ui-read-jsonl (expand-file-name "fixtures/catalog/Modal.jsonl"
                                                       a2ui-canvas-layout-test--dir)))
                   "s"))
         (closed (a2ui-canvas-layout-test--layout surface 800))
         (open (a2ui-canvas-layout-surface surface 800
                                           :measure (a2ui-canvas-layout-fixed-measurer)
                                           :fonts a2ui-canvas-layout-test--fonts
                                           :modal '(:key "modal@" :id "modal" :content "dialog" :scope nil)))
         (card (plist-get open :modal))
         (box (a2ui-canvas-node-box card))
         (ops (plist-get open :ops))
         (n (length (plist-get closed :ops))))
    ;; The surface's own ops come first, unchanged, then the scrim.
    (should (equal (cl-subseq ops 0 n) (plist-get closed :ops)))
    (should (equal (aref ops n)
                   (cons (vector 0 0 800 (plist-get open :height))
                         (vector 'rect 0 0 800 (plist-get open :height)
                                 (plist-get a2ui-canvas-layout-default-theme :scrim)))))
    ;; The card is centred, 480 px wide, and taller surfaces grow.
    (should (equal (aref box 2) 480))
    (should (= (aref box 0) 160))
    (should (>= (plist-get open :height) (+ (aref box 3) 24)))
    (should (equal (mapcar #'car (plist-get open :interactive))
                   '("name@" "save@" "modal@/close")))
    ;; Everything it holds is inside it.
    (dolist (entry (plist-get open :interactive))
      (pcase-let ((`[,x ,y ,w ,h] (nth 2 entry)))
        (should (and (>= x (aref box 0)) (>= y (aref box 1))
                     (<= (+ x w) (+ (aref box 0) (aref box 2)))
                     (<= (+ y h) (+ (aref box 1) (aref box 3)))))))))

(provide 'a2ui-canvas-layout-test)
;;; a2ui-canvas-layout-test.el ends here
