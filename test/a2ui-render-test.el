;;; a2ui-render-test.el --- Tests for the renderer-neutral helpers -*- lexical-binding: t; -*-

;;; Commentary:

;; Unit tests for `a2ui-render'.  They build surfaces from protocol
;; messages and call the helpers directly, with no renderer mounted.

;;; Code:

(require 'ert)
(require 'a2ui-core)
(require 'a2ui-render)

(defvar a2ui-render-test--sent nil
  "Outbound messages of the last test session, newest first.")

(defun a2ui-render-test--errors ()
  "Return the error messages sent from the last test session."
  (delq nil (mapcar (lambda (m) (and (hash-table-p (gethash "error" m))
                                     (gethash "message" (gethash "error" m))))
                    a2ui-render-test--sent)))

(defun a2ui-render-test--surface (components &optional data)
  "Return a basic-catalog surface with COMPONENTS and DATA (JSON strings)."
  (setq a2ui-render-test--sent nil)
  (let ((session (a2ui-session-create
                  :name "test"
                  :send-action-fn (lambda (msg _meta) (push msg a2ui-render-test--sent)))))
    (a2ui-apply-message session (format "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":%S}}"
                                        a2ui-basic-catalog-id))
    (a2ui-apply-message session (format "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":%s}}"
                                        components))
    (when data
      (a2ui-apply-message session (format "{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"s\",\"value\":%s}}"
                                          data)))
    (should-not (a2ui-render-test--errors))
    (a2ui-session-surface session "s")))

(defun a2ui-render-test--c (surface id)
  "Return component ID of SURFACE."
  (a2ui-surface-component surface id))

;;;; Components and children

(ert-deftest a2ui-render-key-and-visibility ()
  (let ((s (a2ui-render-test--surface
            "[{\"id\":\"a\",\"component\":\"Text\",\"text\":\"x\"},
              {\"id\":\"b\",\"component\":\"Text\",\"text\":\"x\",\"visible\":false},
              {\"id\":\"c\",\"component\":\"Text\",\"text\":\"x\",\"visible\":{\"path\":\"/on\"}},
              {\"id\":\"d\",\"component\":\"Text\",\"text\":\"x\",\"visible\":{\"path\":\"on\"}}]"
            "{\"on\":true,\"items\":[{\"on\":false}]}")))
    (should (equal (a2ui-render-key (a2ui-render-test--c s "a") nil) "a@"))
    (should (equal (a2ui-render-key (a2ui-render-test--c s "a") "/items/0") "a@/items/0"))
    (should (a2ui-render-visible-p (a2ui-render-test--c s "a") s nil))
    (should-not (a2ui-render-visible-p (a2ui-render-test--c s "b") s nil))
    (should (a2ui-render-visible-p (a2ui-render-test--c s "c") s nil))
    ;; A relative binding resolves in the item's scope
    (should-not (a2ui-render-visible-p (a2ui-render-test--c s "d") s "/items/0"))))

(ert-deftest a2ui-render-child-ids-and-templates ()
  (let* ((s (a2ui-render-test--surface
             "[{\"id\":\"col\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},
               {\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/items\"}},
               {\"id\":\"map\",\"component\":\"List\",\"children\":{\"componentId\":\"row\",\"path\":\"/byName/\"}},
               {\"id\":\"row\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]"
             "{\"items\":[{\"name\":\"x\"},{\"name\":\"y\"}],\"byName\":{\"a/b~c\":1}}"))
         (seen nil))
    (should (equal (a2ui-render-child-ids (a2ui-render-test--c s "col") s "/scope")
                   '(("a" . "/scope") ("b" . "/scope"))))
    (let ((a2ui-render-template-function (lambda (path items) (push (cons path items) seen))))
      (should (equal (a2ui-render-child-ids (a2ui-render-test--c s "list") s nil)
                     '(("row" . "/items/0") ("row" . "/items/1")))))
    ;; The template function hears of the list it went through
    (should (equal (car (car seen)) "/items"))
    (should (= (length (cdr (car seen))) 2))
    ;; Map keys are escaped as pointer segments, and a trailing slash goes
    (should (equal (a2ui-render-template-scopes
                    s (gethash "children" (a2ui-render-test--c s "map")) nil)
                   '("/byName/a~1b~0c")))
    (should-not (a2ui-render-child-ids (a2ui-render-test--c s "row") s nil))))

(ert-deftest a2ui-render-template-reads-nothing ()
  "Listing a template's items is not a read of the list's contents."
  (let* ((s (a2ui-render-test--surface
             "[{\"id\":\"list\",\"component\":\"List\",\"children\":{\"componentId\":\"t\",\"path\":\"/items\"}},
               {\"id\":\"t\",\"component\":\"Text\",\"text\":\"x\"}]"
             "{\"items\":[1,2,3]}"))
         (reads nil)
         (a2ui--read-function (lambda (path) (push path reads))))
    (should (= 3 (length (a2ui-render-child-ids (a2ui-render-test--c s "list") s nil))))
    (should-not reads)))

(ert-deftest a2ui-render-some-descendant ()
  (let ((s (a2ui-render-test--surface
            "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"card\",\"tabs\"]},
              {\"id\":\"card\",\"component\":\"Card\",\"child\":\"t\"},
              {\"id\":\"t\",\"component\":\"Text\",\"text\":\"x\"},
              {\"id\":\"tabs\",\"component\":\"Tabs\",\"tabs\":[{\"title\":\"A\",\"child\":\"f\"}]},
              {\"id\":\"f\",\"component\":\"TextField\",\"label\":\"F\",\"value\":{\"path\":\"/f\"}},
              {\"id\":\"loop\",\"component\":\"Column\",\"children\":[\"loop\"]}]")))
    (should (equal (gethash "id" (a2ui-render-some-descendant
                                  (lambda (c) (equal (gethash "component" c) "TextField"))
                                  (a2ui-render-test--c s "root") s nil))
                   "f"))
    (should-not (a2ui-render-some-descendant
                 (lambda (c) (equal (gethash "component" c) "TextField"))
                 (a2ui-render-test--c s "card") s nil))
    ;; A cycle is visited once and ends
    (should-not (a2ui-render-some-descendant #'ignore (a2ui-render-test--c s "loop") s nil))))

;;;; Strings, Markdown and labels

(ert-deftest a2ui-render-strings-and-label-text ()
  (let ((s (a2ui-render-test--surface
            "[{\"id\":\"a\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/n\"}},
              {\"id\":\"b\",\"component\":\"TextField\",\"label\":\"Why?\"},
              {\"id\":\"c\",\"component\":\"TextField\",\"label\":\"To:\"},
              {\"id\":\"d\",\"component\":\"TextField\",\"label\":\"\"}]"
            "{\"n\":42}")))
    (should (equal (a2ui-render-string (a2ui-render-test--c s "a") "value" s nil) "42"))
    (should (equal (a2ui-render-string (a2ui-render-test--c s "d") "value" s nil) ""))
    (should (equal (a2ui-render-label-text (a2ui-render-test--c s "a") s nil) "Name:"))
    (should (equal (a2ui-render-label-text (a2ui-render-test--c s "b") s nil) "Why?"))
    (should (equal (a2ui-render-label-text (a2ui-render-test--c s "c") s nil) "To:"))
    (should-not (a2ui-render-label-text (a2ui-render-test--c s "d") s nil))))

(ert-deftest a2ui-render-markdown ()
  (let ((s (a2ui-render-markdown "## Head\n  - **b** *i* `c` [l](https://x.y)")))
    (should (equal (substring-no-properties s) "Head\n  • b i c l"))
    (should (eq (get-text-property 0 'face s) 'a2ui-heading-2))
    (should (memq 'bold (ensure-list (get-text-property 9 'face s))))
    (should (memq 'italic (ensure-list (get-text-property 11 'face s))))
    (should (memq 'a2ui-code (ensure-list (get-text-property 13 'face s))))
    (should (memq 'a2ui-link (ensure-list (get-text-property 15 'face s))))
    (should (equal (get-text-property 15 'help-echo s) "https://x.y")))
  ;; FACE replaces heading faces and lies beneath the rest
  (let ((s (a2ui-render-markdown "# T **b**" 'a2ui-caption)))
    (should (equal (substring-no-properties s) "T b"))
    (should (memq 'a2ui-caption (ensure-list (get-text-property 0 'face s))))
    (should (memq 'bold (get-text-property 2 'face s)))
    (should (memq 'a2ui-caption (get-text-property 2 'face s))))
  (should (equal (a2ui-render-plain "**x** and [y](z)") "x and y")))

;;;; Block Markdown

(defun a2ui-render-test--faces-at (string text)
  "Return the faces of STRING at the first occurrence of TEXT."
  (ensure-list (get-text-property (string-search text string) 'face string)))

(defun a2ui-render-test--blocks (&rest lines)
  "Return the plain text of the block Markdown LINES, a list of lines."
  (split-string (substring-no-properties
                 (a2ui-render-markdown-blocks (string-join lines "\n")))
                "\n"))

(ert-deftest a2ui-render-markdown-blocks-paragraphs ()
  ;; Lines keep their breaks, blank runs become one, and the ends go.
  (should (equal (a2ui-render-test--blocks "" "One **b**" "  two." "" "" "" "Three" "")
                 '("One b" "two." "" "Three")))
  (let ((s (a2ui-render-markdown-blocks "One **b** and *i*")))
    (should (memq 'bold (a2ui-render-test--faces-at s "b")))
    (should (memq 'italic (a2ui-render-test--faces-at s "i"))))
  (should (equal (a2ui-render-markdown-blocks "") "")))

(ert-deftest a2ui-render-markdown-blocks-nested-lists ()
  (should (equal (a2ui-render-test--blocks
                  "- one"
                  "- two"
                  "  - nested"
                  "    * deeper"
                  "  more of two"
                  "+ three"
                  "after the list"
                  ""
                  "Paragraph")
                 '("• one"
                   "• two"
                   "  ◦ nested"
                   "    ▪ deeper"
                   "  more of two"
                   "• three"
                   "  after the list"
                   ""
                   "Paragraph")))
  ;; Four-space nesting shows two spaces deep, and a blank line
  ;; keeps a list loose.
  (should (equal (a2ui-render-test--blocks "- a" "" "    - b" "" "- c")
                 '("• a" "" "  ◦ b" "" "• c"))))

(ert-deftest a2ui-render-markdown-blocks-numbered-lists ()
  ;; Items count on from the first number, at each depth.
  (should (equal (a2ui-render-test--blocks
                  "3. three"
                  "1. four"
                  "   1) sub one"
                  "   1) sub two"
                  "      - bullet"
                  "   go on with four"
                  "1. five")
                 '("3. three"
                   "4. four"
                   "   1) sub one"
                   "   2) sub two"
                   "      ▪ bullet"
                   "   go on with four"
                   "5. five")))
  ;; A paragraph ends the list, so the next one starts again.
  (should (equal (a2ui-render-test--blocks "1. a" "" "Text" "" "1. b")
                 '("1. a" "" "Text" "" "1. b"))))

(ert-deftest a2ui-render-markdown-blocks-quotes ()
  (let ((s (a2ui-render-markdown-blocks "> Quoted **b**\n> - item\n>\n> > deeper\n\nAfter")))
    (should (equal (split-string (substring-no-properties s) "\n")
                   '("│ Quoted b" "│ • item" "│" "│ │ deeper" "" "After")))
    (should (memq 'a2ui-quote (a2ui-render-test--faces-at s "│")))
    (should (memq 'a2ui-quote (a2ui-render-test--faces-at s "Quoted")))
    ;; Inline faces win over the quote's.
    (should (equal (a2ui-render-test--faces-at s "b\n") '(bold a2ui-quote)))
    (should-not (memq 'a2ui-quote (a2ui-render-test--faces-at s "After")))))

(ert-deftest a2ui-render-markdown-blocks-headings ()
  (let ((s (a2ui-render-markdown-blocks
            "# One\n## Two ##\n###### Six *i*\n####### Seven\n#Not\n- item\n# Ends the list\n  more")))
    (should (equal (split-string (substring-no-properties s) "\n")
                   '("One" "Two" "Six i" "####### Seven" "#Not" "• item" "Ends the list" "more")))
    (should (eq (get-text-property 0 'face s) 'a2ui-heading-1))
    (should (memq 'a2ui-heading-2 (a2ui-render-test--faces-at s "Two")))
    ;; Levels past 5 share the h5 face, as in Text.
    (should (memq 'a2ui-heading-5 (a2ui-render-test--faces-at s "Six")))
    (should (memq 'italic (a2ui-render-test--faces-at s "i\n")))
    (should-not (get-text-property (string-search "#Not" s) 'face s))))

(ert-deftest a2ui-render-markdown-blocks-fenced-code ()
  (let ((s (a2ui-render-markdown-blocks
            "Before\n```elisp\n(setq x \"**not bold**\")\n\n  (foo)\n```\n- item\n  ~~~\n  [not a link](x)\n  ~~~\nAfter")))
    (should (equal (split-string (substring-no-properties s) "\n")
                   '("Before"
                     "  (setq x \"**not bold**\")"
                     ""
                     "    (foo)"
                     "• item"
                     "    [not a link](x)"
                     "After")))
    ;; Code is in a2ui-code, with no inline Markdown.
    (should (equal (a2ui-render-test--faces-at s "(setq") '(a2ui-code)))
    (should (equal (a2ui-render-test--faces-at s "[not") '(a2ui-code)))
    (should-not (get-text-property (string-search "  (setq" s) 'face s)))
  ;; A fence that never closes runs to the end.
  (should (equal (a2ui-render-test--blocks "```" "*a*" "b")
                 '("  *a*" "  b"))))

(ert-deftest a2ui-render-markdown-blocks-inline-in-list-items ()
  (let ((s (a2ui-render-markdown-blocks
            "- **strong** and *em*\n  - `code` and [a link](https://x.y)\n1. __also__ [two](https://z)")))
    (should (equal (substring-no-properties s)
                   "• strong and em\n  ◦ code and a link\n1. also two"))
    (should (memq 'bold (a2ui-render-test--faces-at s "strong")))
    (should (memq 'italic (a2ui-render-test--faces-at s "em")))
    (should (memq 'a2ui-code (a2ui-render-test--faces-at s "code")))
    (should (memq 'a2ui-link (a2ui-render-test--faces-at s "a link")))
    (should (equal (get-text-property (string-search "a link" s) 'help-echo s) "https://x.y"))
    (should (memq 'bold (a2ui-render-test--faces-at s "also")))
    (should (equal (get-text-property (string-search "two" s) 'help-echo s) "https://z"))))

(ert-deftest a2ui-render-faces-for-tone-and-variant ()
  (should (eq (a2ui-render-tone-face "warning") 'a2ui-tone-warning))
  (should-not (a2ui-render-tone-face "loud"))
  (should-not (a2ui-render-tone-face nil))
  (should (eq (a2ui-render-variant-face "h3") 'a2ui-heading-3))
  (should (eq (a2ui-render-variant-face "caption") 'a2ui-caption))
  (should-not (a2ui-render-variant-face "body"))
  (should (facep 'a2ui-heading-1))
  (should (facep 'a2ui-tone-muted)))

(ert-deftest a2ui-render-icons-and-labels ()
  (let ((s (a2ui-render-test--surface
            "[{\"id\":\"b\",\"component\":\"Button\",\"child\":\"r\",\"action\":{\"event\":{\"name\":\"x\"}}},
              {\"id\":\"r\",\"component\":\"Row\",\"children\":[\"i\",\"t\"]},
              {\"id\":\"i\",\"component\":\"Icon\",\"name\":\"check\"},
              {\"id\":\"j\",\"component\":\"Icon\",\"name\":\"nope\"},
              {\"id\":\"k\",\"component\":\"Icon\",\"name\":{\"path\":\"/missing\"}},
              {\"id\":\"t\",\"component\":\"Text\",\"text\":\"**Save** now\"},
              {\"id\":\"cb\",\"component\":\"CheckBox\",\"label\":\"x\",\"value\":false}]")))
    (should (equal (a2ui-render-icon (a2ui-render-test--c s "i") s nil) "✓"))
    (should (equal (a2ui-render-icon (a2ui-render-test--c s "j") s nil) "[nope]"))
    (should (equal (a2ui-render-icon (a2ui-render-test--c s "k") s nil) "◆"))
    (should (equal (a2ui-render-label s "r" nil) "✓ Save now"))
    (should (equal (a2ui-render-label s "t" nil) "Save now"))
    (should (equal (a2ui-render-label s "cb" nil) "[CheckBox]"))
    (should (equal (a2ui-render-label s "absent" nil) "…"))
    (should (equal (a2ui-render-label s nil nil) "…"))))

;;;; Checks, failures and writes

(defconst a2ui-render-test--form
  "[{\"id\":\"name\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/name\"},
     \"checks\":[{\"condition\":{\"call\":\"required\",\"args\":{\"value\":{\"path\":\"/name\"}}},\"message\":\"Need a name.\"}]},
    {\"id\":\"zip\",\"component\":\"TextField\",\"label\":\"Zip\",\"value\":{\"path\":\"/zip\"},
     \"validationRegexp\":\"^[0-9]{5}$\"},
    {\"id\":\"odd\",\"component\":\"TextField\",\"label\":\"Odd\",\"value\":{\"path\":\"/odd\"},
     \"validationRegexp\":\"^(?=a)a$\"},
    {\"id\":\"go\",\"component\":\"Button\",\"child\":\"go-t\",\"action\":{\"event\":{\"name\":\"go\"}},
     \"checks\":[{\"condition\":{\"call\":\"required\",\"args\":{\"value\":{\"path\":\"/name\"}}},\"message\":\"Fill the form.\"}]},
    {\"id\":\"go-t\",\"component\":\"Text\",\"text\":\"Go\"}]"
  "A form whose inputs have checks.")

(ert-deftest a2ui-render-failures-wait-until-touched ()
  (let* ((s (a2ui-render-test--surface a2ui-render-test--form "{\"zip\":\"12\"}"))
         (name (a2ui-render-test--c s "name"))
         (zip (a2ui-render-test--c s "zip")))
    ;; A fresh form shows no failures
    (should-not (a2ui-render-shown-failures name s nil))
    (should-not (a2ui-render-text-field-failures zip s nil))
    (should-not (a2ui-render-touched-p s "/zip"))
    ;; Editing a field shows its own failures, and only its own
    (a2ui-render-write s "/zip" "123")
    (should (equal (a2ui-get s "/zip") "123"))
    (should (a2ui-render-touched-p s "/zip"))
    (should (equal (a2ui-render-text-field-failures zip s nil) '("Invalid format.")))
    (should-not (a2ui-render-shown-failures name s nil))
    (a2ui-render-write s "/zip" "12345")
    (should-not (a2ui-render-text-field-failures zip s nil))
    ;; A blocked submit shows every input's failures
    (should (equal (a2ui-render-submit-failures (a2ui-render-test--c s "go") s nil)
                   '("Fill the form.")))
    (should (equal (a2ui-render-shown-failures name s nil) '("Need a name.")))
    ;; FAILURES-FN replaces the checks
    (should (equal (a2ui-render-shown-failures name s nil (lambda () '("custom")))
                   '("custom")))))

(ert-deftest a2ui-render-submit-passes ()
  (let ((s (a2ui-render-test--surface a2ui-render-test--form "{\"name\":\"Ann\"}")))
    (should-not (a2ui-render-submit-failures (a2ui-render-test--c s "go") s nil))
    ;; Nothing was touched, so the inputs stay quiet
    (should-not (a2ui-render-touched-p s nil))))

(ert-deftest a2ui-render-unsupported-regexp-passes-and-reports ()
  (let* ((s (a2ui-render-test--surface a2ui-render-test--form "{\"odd\":\"b\"}"))
         (odd (a2ui-render-test--c s "odd")))
    (a2ui-render-touch s :all)
    (should-not (a2ui-render-text-field-failures odd s nil))
    (should (seq-some (lambda (m) (string-match-p "look" m)) (a2ui-render-test--errors)))
    (should (a2ui-render-regexp-matches-p s "x" "^[a-c]+$" "abc"))
    (should-not (a2ui-render-regexp-matches-p s "x" "^[a-c]+$" "abd"))))

(ert-deftest a2ui-render-write-announces-field-edits ()
  (let* ((s (a2ui-render-test--surface a2ui-render-test--form))
         (session (a2ui-surface-session s))
         (fn (lambda () nil))
         (heard nil))
    (setf (a2ui-session-on-change-fn session)
          (lambda (id) (push (cons id a2ui-render-writing) heard)))
    ;; A field edit names the field, its failures and its host
    (a2ui-render-write s "/name" "Ann" "name@" fn 'host)
    (should (equal (car heard) (list "s" s "/name" "name@" fn 'host)))
    ;; Other writes announce nothing
    (a2ui-render-write s "/name" "Bob")
    (should (equal (car heard) '("s")))
    (should (equal (a2ui-get s "/name") "Bob"))
    ;; No path, no write
    (setq heard nil)
    (a2ui-render-write s nil "x" "k")
    (should-not heard)
    (should-not a2ui-render-writing)))

(ert-deftest a2ui-render-canonical-path ()
  (should (equal (a2ui-render-canonical-path "/a/b") "/a/b"))
  (should (equal (a2ui-render-canonical-path "a//b/") "/a/b"))
  (should (equal (a2ui-render-canonical-path "/") "/"))
  (should (equal (a2ui-render-canonical-path "") "/")))

;;;; Modals

(ert-deftest a2ui-render-modal-placement ()
  (let ((s (a2ui-render-test--surface
            "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"m1\",\"m2\",\"m3\",\"shared\"]},
              {\"id\":\"m1\",\"component\":\"Modal\",\"trigger\":\"b1\",\"content\":\"body\"},
              {\"id\":\"b1\",\"component\":\"Button\",\"child\":\"lbl\",\"action\":{\"event\":{\"name\":\"x\"}}},
              {\"id\":\"m2\",\"component\":\"Modal\",\"trigger\":\"txt\",\"content\":\"body\"},
              {\"id\":\"txt\",\"component\":\"Text\",\"text\":\"More\"},
              {\"id\":\"m3\",\"component\":\"Modal\",\"trigger\":\"shared\",\"content\":\"body\"},
              {\"id\":\"shared\",\"component\":\"Button\",\"child\":\"lbl\",\"action\":{\"event\":{\"name\":\"x\"}}},
              {\"id\":\"m4\",\"component\":\"Modal\",\"trigger\":\"missing\",\"content\":\"body\"},
              {\"id\":\"lbl\",\"component\":\"Text\",\"text\":\"Open\"},
              {\"id\":\"body\",\"component\":\"Text\",\"text\":\"Hi\"}]")))
    (should (eq (a2ui-render-modal-placement (a2ui-render-test--c s "m1") s) 'button))
    (should (eq (a2ui-render-modal-placement (a2ui-render-test--c s "m2") s) 'beside))
    (should (eq (a2ui-render-modal-placement (a2ui-render-test--c s "m3") s) 'elsewhere))
    (should (eq (a2ui-render-modal-placement (a2ui-render-test--c s "m4") s) 'beside))
    (should (eq (a2ui-render-modal-of s "b1") (a2ui-render-test--c s "m1")))
    (should (eq (a2ui-render-modal-of s "shared") (a2ui-render-test--c s "m3")))
    (should-not (a2ui-render-modal-of s "lbl"))
    (should (a2ui-render-has-parent-p s "shared" (a2ui-render-test--c s "m3")))
    (should-not (a2ui-render-has-parent-p s "b1" (a2ui-render-test--c s "m1")))))

;;;; Input values

(ert-deftest a2ui-render-input-values ()
  (should (equal (a2ui-render-selection ["a" 1]) '("a" "1")))
  (should (equal (a2ui-render-selection "a") '("a")))
  (should-not (a2ui-render-selection nil))
  (should (eql (a2ui-render-slider-step 0 100 50) 5))
  (should (eql (a2ui-render-slider-step 0 10 3) 1))
  (should (eql (a2ui-render-slider-step 0 5 3) 0.25))
  (should (eql (a2ui-render-slider-step 0 1.0 0.5) 0.05))
  (should (eql (a2ui-render-tidy-number (+ 0.1 0.2)) 0.3))
  (should (eql (a2ui-render-tidy-number 7) 7)))

(ert-deftest a2ui-render-datetime ()
  (let ((kind (lambda (json) (a2ui-render-datetime-kind (a2ui-json-parse json)))))
    (should (eq (funcall kind "{}") 'date))
    (should (eq (funcall kind "{\"enableTime\":true}") 'time))
    (should (eq (funcall kind "{\"enableDate\":true,\"enableTime\":true}") 'datetime)))
  (let ((time (a2ui-render-parse-datetime "2026-03-04T05:06:07")))
    (should (equal (format-time-string "%F %T" time) "2026-03-04 05:06:07")))
  (let ((time (a2ui-render-parse-datetime "2026-03-04")))
    (should (equal (format-time-string "%F %T" time) "2026-03-04 00:00:00")))
  (let ((time (a2ui-render-parse-datetime "09:30")))
    (should (equal (format-time-string "%H:%M %F" time)
                   (concat "09:30 " (format-time-string "%F")))))
  (should-not (a2ui-render-parse-datetime "soon"))
  (should (equal (nth 1 (assq 'datetime a2ui-render-datetime-formats)) "%Y-%m-%dT%H:%M:%S")))

;;;; Old names

(ert-deftest a2ui-render-old-vui-names ()
  "The vui names of moved helpers still work, as obsolete aliases."
  (require 'a2ui-vui)
  (dolist (pair '((a2ui-vui-key . a2ui-render-key)
                  (a2ui-vui-child-ids . a2ui-render-child-ids)
                  (a2ui-vui-label . a2ui-render-label)
                  (a2ui-vui-markdown . a2ui-render-markdown)
                  (a2ui-vui-tone-face . a2ui-render-tone-face)
                  (a2ui-vui-read-datetime . a2ui-render-read-datetime)
                  (a2ui-vui--string . a2ui-render-string)))
    (should (eq (indirect-function (car pair)) (indirect-function (cdr pair))))
    (should (get (car pair) 'byte-obsolete-info)))
  (should (eq (symbol-value 'a2ui-vui-icons) a2ui-render-icons)))

(provide 'a2ui-render-test)
;;; a2ui-render-test.el ends here
