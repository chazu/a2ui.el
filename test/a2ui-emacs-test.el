;;; a2ui-emacs-test.el --- Tests for the Emacs catalog -*- lexical-binding: t; -*-

;;; Commentary:

;; Interaction tests for the Emacs catalog's components.  Their render
;; snapshots are in a2ui-vui-test.el (fixtures/catalog/).

;;; Code:

(require 'ert)
(require 'a2ui)
(require 'a2ui-vui-test)

(defun a2ui-emacs-test--face-at (text face)
  "Return non-nil when FACE is on the first occurrence of TEXT in the buffer."
  (goto-char (point-min))
  (and (search-forward text nil t)
       (memq face (flatten-tree (get-text-property (match-beginning 0) 'face)))))

(ert-deftest a2ui-emacs-section-folds ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Section"))
    (let ((surface (a2ui-session-surface session "s")))
      (should-not (string-search "Hidden" (a2ui-vui-test--text buffer)))
      (a2ui-vui-test--press "shut@")
      (a2ui-vui-test--settle buffer)
      (should (string-search "▾ Advanced\n  Hidden" (a2ui-vui-test--text buffer)))
      ;; TAB on a heading folds too.
      (should (vui-goto-key "open@"))
      (call-interactively (key-binding (kbd "TAB")))
      (a2ui-vui-test--settle buffer)
      (should-not (string-search "Shown by default" (a2ui-vui-test--text buffer)))
      ;; A bound section writes its state.
      (a2ui-vui-test--press "bound@")
      (should (eq (a2ui-get surface "/folded") t)))))

(ert-deftest a2ui-emacs-table-select-and-act ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Table"))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-vui-test--press "pick@/select/0")
      (should (equal (a2ui-get surface "/chosen") ["search" "billing"]))
      (a2ui-vui-test--settle buffer)
      (a2ui-vui-test--press "pick@/select/1")
      (should (equal (a2ui-get surface "/chosen") ["billing"]))
      (a2ui-vui-test--settle buffer)
      ;; RET on a row: paths in the action resolve against that row.
      (a2ui-vui-test--press "pick@/row/1")
      (let ((action (car (a2ui-vui-test--actions))))
        (should (equal (gethash "name" action) "open"))
        (should (equal (gethash "sourceComponentId" action) "pick"))
        (should (equal (gethash "service" (gethash "context" action)) "search"))))))

(ert-deftest a2ui-emacs-table-single-selection ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                "[{\"id\":\"root\",\"component\":\"Table\",\"columns\":[{\"label\":\"N\",\"key\":\"n\"}],\"rows\":{\"path\":\"/r\"},\"selectable\":\"single\",\"selection\":{\"path\":\"/sel\"}}]"
                                                "{\"r\":[{\"n\":\"a\"},{\"n\":\"b\"}]}"
                                                a2ui-emacs-catalog-id))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-vui-test--press "root@/select/1")
      (should (equal (a2ui-get surface "/sel") 1))
      (a2ui-vui-test--settle buffer)
      (should (string-search "(•) b" (a2ui-vui-test--text buffer))))))

(ert-deftest a2ui-emacs-diff ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Diff"))
    (should (a2ui-emacs-test--face-at "replicas: 5" 'diff-added))
    (should (a2ui-emacs-test--face-at "replicas: 3" 'diff-removed))
    (a2ui-vui-test--press "root@/accept")
    (a2ui-vui-test--press "root@/reject")
    (should (equal (mapcar (lambda (a) (list (gethash "name" a) (gethash "sourceComponentId" a)))
                           (a2ui-vui-test--actions))
                   '(("apply" "root") ("discard" "root"))))))

(ert-deftest a2ui-emacs-code ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Code"))
    (should (a2ui-emacs-test--face-at "def" 'font-lock-keyword-face))
    (should (a2ui-emacs-test--face-at "defun" 'font-lock-keyword-face))
    (goto-char (point-min))
    (search-forward "plain text")
    (should-not (get-text-property (match-beginning 0) 'face))))

(ert-deftest a2ui-emacs-code-only-trusts-major-modes ()
  (should (eq (a2ui-emacs--mode-for "python") 'python-mode))
  (should (eq (a2ui-emacs--mode-for "elisp") 'emacs-lisp-mode))
  ;; LANGUAGE-mode is only used when it is a major mode.
  (should (eq (a2ui-emacs--mode-for "css") 'css-mode))
  (should-not (a2ui-emacs--mode-for "server"))
  (should-not (a2ui-emacs--mode-for "auto-fill"))
  (should-not (a2ui-emacs--mode-for "no-such-language")))

(ert-deftest a2ui-emacs-picker ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Picker"))
    (let ((surface (a2ui-session-surface session "s")) (offered nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt collection &rest _)
                   (push (cons prompt (all-completions "" collection)) offered)
                   (if (string-prefix-p "Environment" prompt) "prod" "US"))))
        (a2ui-vui-test--press "env@")
        (a2ui-vui-test--press "none@"))
      (should (equal (reverse offered) '(("Environment: " "staging" "prod") ("Region: " "Europe" "US"))))
      (should (equal (a2ui-get surface "/env") "prod"))
      (should (equal (a2ui-get surface "/region") "us")))))

(ert-deftest a2ui-emacs-file-ref ()
  (let ((dir (make-temp-file "a2ui-emacs" t)))
    (unwind-protect
        (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "FileRef"))
          (setf (a2ui-session-directory session) dir)
          (with-temp-file (expand-file-name "a2ui-core.el" dir)
            (dotimes (i 50) (insert (format "line %d\n" (1+ i)))))
          (a2ui-vui-test--press "line@")
          (let ((visited (get-file-buffer (expand-file-name "a2ui-core.el" dir))))
            (should visited)
            (with-current-buffer visited
              (should (= (line-number-at-pos) 42))
              (should (looking-at "line 42")))
            (kill-buffer visited)))
      (delete-directory dir t))))

(ert-deftest a2ui-emacs-org-text ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "OrgText"))
    (should (a2ui-emacs-test--face-at "Release notes" 'org-level-1))
    (should (a2ui-emacs-test--face-at "three" 'bold))
    (should (a2ui-emacs-test--face-at "Project page" 'org-link))))

(ert-deftest a2ui-emacs-markdown-is-found-by-type ()
  ;; naur.el looks for a renderer of "Markdown" in any catalog table.
  (should (gethash "Markdown" (gethash 'emacs a2ui-vui--renderers)))
  (should (string-search "Markdown: text:str"
                         (a2ui-catalog-digest (a2ui-catalog 'emacs)))))

(ert-deftest a2ui-emacs-markdown-bound-text ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Markdown"))
    (let ((text (a2ui-vui-test--text buffer)))
      (should (string-search "Theory\n\nThe core idea" text))
      (should (string-search "• Parse blocks\n  ◦ then inline spans\n• Render" text))
      (should (string-search "1. First\n2. Second" text))
      (should (string-search "│ Quoted prose" text))
      (should (string-search "  (message \"hi\")" text)))
    (should (a2ui-emacs-test--face-at "Theory" 'a2ui-heading-1))
    (should (a2ui-emacs-test--face-at "core" 'bold))
    (should (a2ui-emacs-test--face-at "blocks" 'italic))
    (should (a2ui-emacs-test--face-at "inline" 'a2ui-code))
    (should (a2ui-emacs-test--face-at "spans" 'a2ui-link))
    (should (equal (get-text-property (match-beginning 0) 'help-echo) "https://example.com"))
    (should (a2ui-emacs-test--face-at "Quoted" 'a2ui-quote))
    (should (a2ui-emacs-test--face-at "(message" 'a2ui-code))
    ;; A change to the bound text renders again.
    (a2ui-apply-message session "{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/prose\",\"value\":\"- new\\n  - nested\"}}")
    (a2ui-vui-test--settle buffer)
    (should (equal (a2ui-vui-test--text buffer) "• new\n  ◦ nested"))))

;;;; Tones and gauges

(ert-deftest a2ui-emacs-table-tones-bars-and-sparklines ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                "[{\"id\":\"root\",\"component\":\"Table\",\"rows\":{\"path\":\"/r\"},\"columns\":[{\"label\":\"Pod\",\"key\":\"pod\",\"toneKey\":\"tone\"},{\"label\":\"Mem\",\"key\":\"mem\",\"display\":\"bar\",\"max\":512},{\"label\":\"Trend\",\"key\":\"trend\",\"display\":\"sparkline\",\"min\":0,\"max\":8},{\"label\":\"Note\",\"key\":\"note\",\"display\":\"bar\"}]}]"
                                                "{\"r\":[{\"pod\":\"ok-pod\",\"tone\":\"success\",\"mem\":256,\"trend\":[0,4,8],\"note\":\"n/a\"},{\"pod\":\"bad-pod\",\"tone\":\"nonsense\",\"mem\":600,\"trend\":[8,null,0],\"note\":0.5}]}"
                                                a2ui-emacs-catalog-id))
    (let ((text (a2ui-vui-test--text buffer)))
      ;; A bar is scaled to the column's max and clamped; a sparkline
      ;; to its min and max, with a gap for null.
      (should (string-search "ok-pod  ████░░░░ ▁▅█" text))
      (should (string-search "bad-pod ████████ █ ▁" text))
      ;; A cell that isn't a number shows as text.
      (should (string-search "n/a" text)))
    (should (a2ui-emacs-test--face-at "ok-pod" 'a2ui-tone-success))
    ;; An unknown tone is ignored.
    (goto-char (point-min))
    (search-forward "bad-pod")
    (should-not (get-text-property (match-beginning 0) 'face))))

(ert-deftest a2ui-emacs-gauges ()
  (should (equal (a2ui-emacs-bar 0.5 4) "██░░"))
  (should (equal (a2ui-emacs-bar 2 4) "████"))
  (should (equal (a2ui-emacs-bar -1 4) "░░░░"))
  (should (equal (a2ui-emacs-sparkline [1 2 "x" 3]) "▁▅ █"))
  (should (equal (a2ui-emacs-sparkline [5 5]) "▄▄"))
  (should (equal (a2ui-emacs-sparkline []) ""))
  (should (eq (get-text-property 0 'face (a2ui-emacs-sparkline [1 2] nil nil 'a2ui-tone-error))
              'a2ui-tone-error)))

;;;; Text tone and visibility

(ert-deftest a2ui-emacs-text-tone ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"b\"]},{\"id\":\"a\",\"component\":\"Text\",\"text\":\"Healthy\",\"tone\":\"success\"},{\"id\":\"b\",\"component\":\"Text\",\"variant\":\"h3\",\"text\":\"Status\",\"tone\":{\"path\":\"/tone\"}}]"
                                                "{\"tone\":\"error\"}"
                                                a2ui-emacs-catalog-id))
    (should (a2ui-emacs-test--face-at "Healthy" 'a2ui-tone-success))
    ;; A bound tone keeps the variant's face beneath it.
    (should (a2ui-emacs-test--face-at "Status" 'a2ui-tone-error))
    (should (a2ui-emacs-test--face-at "Status" 'a2ui-heading-3))
    (a2ui-set (a2ui-session-surface session "s") "/tone" "warning")
    (a2ui-vui-refresh (a2ui-session-surface session "s"))
    (a2ui-vui-test--settle buffer)
    (should (a2ui-emacs-test--face-at "Status" 'a2ui-tone-warning))))

(ert-deftest a2ui-emacs-visible ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"top\",\"card\",\"row\"]},{\"id\":\"top\",\"component\":\"Text\",\"text\":\"Always\"},{\"id\":\"card\",\"component\":\"Card\",\"child\":\"inner\",\"visible\":{\"path\":\"/show\"}},{\"id\":\"inner\",\"component\":\"Text\",\"text\":\"Decision\"},{\"id\":\"row\",\"component\":\"Row\",\"children\":[\"x\",\"y\",\"z\"]},{\"id\":\"x\",\"component\":\"Text\",\"text\":\"X\"},{\"id\":\"y\",\"component\":\"Text\",\"text\":\"Y\",\"visible\":false},{\"id\":\"z\",\"component\":\"Text\",\"text\":\"Z\"}]"
                                                "{\"show\":false}"
                                                a2ui-emacs-catalog-id))
    (let ((surface (a2ui-session-surface session "s")))
      ;; A hidden child takes no room, and its children go with it.
      (should (equal (a2ui-vui-test--text buffer) "Always\nX  Z"))
      (a2ui-set surface "/show" t)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (should (string-search "Decision" (a2ui-vui-test--text buffer)))
      (should-not (a2ui-vui-test--errors)))))

;;;; Diff hunks and Ediff

(defconst a2ui-emacs-test--two-hunks
  "--- a/x.txt\n+++ b/x.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n@@ -8,3 +8,4 @@\n eight\n-nine\n+NINE\n+nine and a half\n ten\n"
  "A diff of `a2ui-emacs-test--ten' with two hunks.")

(defconst a2ui-emacs-test--ten
  "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
  "Ten lines.")

(ert-deftest a2ui-emacs-diff-apply ()
  (should (equal (a2ui-emacs-diff-apply a2ui-emacs-test--ten a2ui-emacs-test--two-hunks)
                 "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nNINE\nnine and a half\nten\n"))
  (should (equal (a2ui-emacs-diff-apply a2ui-emacs-test--ten a2ui-emacs-test--two-hunks '(1))
                 "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nNINE\nnine and a half\nten\n"))
  ;; Lines that moved are found nearby, as patch does.
  (should (equal (a2ui-emacs-diff-apply (concat "zero\n" a2ui-emacs-test--ten) a2ui-emacs-test--two-hunks '(0))
                 (concat "zero\none\nTWO\nthree\n" (substring a2ui-emacs-test--ten 14))))
  ;; A pure insertion goes after its line.
  (should (equal (a2ui-emacs-diff-apply "a\nb\n" "@@ -1,0 +2,1 @@\n+inserted\n") "a\ninserted\nb\n"))
  (should-error (a2ui-emacs-diff-apply "nothing like it\n" a2ui-emacs-test--two-hunks) :type 'a2ui-error))

(ert-deftest a2ui-emacs-diff-hunk-selection ()
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                "[{\"id\":\"root\",\"component\":\"Diff\",\"file\":\"x.txt\",\"diff\":{\"path\":\"/d\"},\"selection\":{\"path\":\"/hunks\"},\"acceptAction\":{\"event\":{\"name\":\"apply\",\"context\":{\"hunks\":{\"path\":\"/hunks\"}}}}}]"
                                                (format "{\"d\":%s}" (a2ui-json-encode a2ui-emacs-test--two-hunks))
                                                a2ui-emacs-catalog-id))
    (let ((surface (a2ui-session-surface session "s")))
      ;; Unset means every hunk.
      (should (string-search "[X] @@ -1,3" (a2ui-vui-test--text buffer)))
      (should (string-search "2 of 2 hunks" (a2ui-vui-test--text buffer)))
      (a2ui-vui-test--press "root@/hunk/0")
      (should (equal (a2ui-get surface "/hunks") [1]))
      (a2ui-vui-test--settle buffer)
      (should (string-search "[ ] @@ -1,3" (a2ui-vui-test--text buffer)))
      (should (string-search "1 of 2 hunks" (a2ui-vui-test--text buffer)))
      ;; The hunk left out is dimmed.
      (should (a2ui-emacs-test--face-at "+TWO" 'a2ui-emacs-hunk-off))
      (should-not (a2ui-emacs-test--face-at "+NINE" 'a2ui-emacs-hunk-off))
      (a2ui-vui-test--press "root@/hunk/0")
      (should (equal (a2ui-get surface "/hunks") [0 1]))
      (a2ui-vui-test--settle buffer)
      (a2ui-vui-test--press "root@/accept")
      (should (equal (gethash "hunks" (gethash "context" (car (a2ui-vui-test--actions)))) [0 1]))
      ;; No file on disk, so no Ediff.
      (should-not (vui-goto-key "root@/ediff")))))

(ert-deftest a2ui-emacs-diff-ediff-edits ()
  (let ((dir (make-temp-file "a2ui-emacs" t)))
    (unwind-protect
        (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                      "[{\"id\":\"root\",\"component\":\"Diff\",\"file\":\"x.txt\",\"diff\":{\"path\":\"/d\"},\"edited\":{\"path\":\"/mine\"}}]"
                                                      (format "{\"d\":%s}" (a2ui-json-encode a2ui-emacs-test--two-hunks))
                                                      a2ui-emacs-catalog-id))
          (setf (a2ui-session-directory session) dir)
          (with-temp-file (expand-file-name "x.txt" dir) (insert a2ui-emacs-test--ten))
          (a2ui-vui-refresh (a2ui-session-surface session "s"))
          (a2ui-vui-test--settle buffer)
          ;; The file exists, so Ediff is offered.
          (should (vui-goto-key "root@/ediff"))
          (let* ((surface (a2ui-session-surface session "s"))
                 (proposed (a2ui-emacs-diff-apply a2ui-emacs-test--ten a2ui-emacs-test--two-hunks))
                 (mine (string-replace "TWO" "Two" proposed)))
            ;; What quitting Ediff does with an edit to the proposed copy.
            (a2ui-emacs-diff-edited surface "/mine" a2ui-emacs-test--ten mine "x.txt")
            (a2ui-vui-test--settle buffer)
            (should (string-search "+Two" (a2ui-get surface "/mine")))
            (should (string-search "+++ b/x.txt" (a2ui-get surface "/mine")))
            ;; The Diff now shows the user's edit, and it applies.
            (should (string-search "Edited by you in Ediff" (a2ui-vui-test--text buffer)))
            (should (string-search "+Two" (a2ui-vui-test--text buffer)))
            (should (equal (a2ui-emacs-diff-apply a2ui-emacs-test--ten (a2ui-get surface "/mine")) mine))
            ;; The file itself is untouched.
            (should (equal (with-temp-buffer (insert-file-contents (expand-file-name "x.txt" dir)) (buffer-string))
                           a2ui-emacs-test--ten))))
      (delete-directory dir t))))

(ert-deftest a2ui-emacs-ediff-trusts-only-major-modes ()
  (should (eq (a2ui-emacs--file-mode "a.py") 'python-mode))
  (should-not (a2ui-emacs--file-mode "a.unknown-extension")))

;;;; Chart

(defconst a2ui-emacs-test--chart
  "[{\"id\":\"root\",\"component\":\"Chart\",\"data\":{\"path\":\"/rows\"},\"spec\":{\"mark\":\"point\",\"encoding\":{\"x\":{\"field\":\"a\",\"type\":\"quantitative\"},\"y\":{\"field\":\"b\",\"type\":\"quantitative\"},\"color\":{\"field\":\"pod\",\"type\":\"nominal\"}}},\"action\":{\"event\":{\"name\":\"inspect\",\"context\":{\"service\":{\"path\":\"/service\"}}}}}]"
  "Components of a surface with one Chart of points bound to /rows.")

(defconst a2ui-emacs-test--chart-data
  "{\"service\":\"search\",\"rows\":[{\"a\":1,\"b\":10,\"pod\":\"x\"},{\"a\":2,\"b\":20,\"pod\":\"x\"},{\"a\":3,\"b\":15,\"pod\":\"y\"}]}"
  "The data model of `a2ui-emacs-test--chart'.")

(defmacro a2ui-emacs-test--with-chart (spec &rest body)
  "Run BODY with the test Chart shown, in a frame that shows SVG.
SPEC is (SESSION BUFFER SURFACE); see `a2ui-vui-test--with-surface'."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'always)
             ;; Redraw on every change; the throttle has its own test.
             (a2ui-chart-max-redraws-per-second 1e9)
             (a2ui-chart-canvas-max-fps 1e9))
     (a2ui-vui-test--with-surface (,(nth 0 spec) ,(nth 1 spec)
                                   (a2ui-vui-test--surface-messages
                                    a2ui-emacs-test--chart a2ui-emacs-test--chart-data a2ui-emacs-catalog-id))
       (let ((,(nth 2 spec) (a2ui-session-surface ,(nth 0 spec) "s")))
         ,@body))))

(defun a2ui-emacs-test--chart-scene (surface)
  "Return the scene SURFACE's Chart \"root\" shows."
  (plist-get (a2ui-emacs--chart-result (a2ui-emacs--chart-state surface "root@")) :scene))

(ert-deftest a2ui-emacs-chart-validation-is-reported ()
  ;; Through the tools, as an agent sees it: the render is refused and
  ;; every spec error comes back with its path.
  (let* ((a2ui-tools-host-functions nil)
         (host (a2ui-tools-host-create :name "test"))
         (result nil))
    (a2ui-tools-call host "render_a2ui"
                     (a2ui-json-parse "{\"surfaceId\":\"c\",\"components\":[{\"id\":\"root\",\"component\":\"Chart\",\"spec\":{\"mark\":\"arc\",\"encoding\":{\"x\":{\"field\":\"a\",\"aggregate\":\"median\"}},\"facet\":{}}}]}")
                     (lambda (r) (setq result (a2ui-json-parse r))))
    (should (equal (gethash "status" result) "invalid"))
    (let ((errors (append (gethash "errors" result) nil)))
      (should (seq-find (lambda (e) (string-match-p "/components/0/spec/facet: Chart spec key \"facet\" is not supported" e))
                        errors))
      (should (seq-find (lambda (e) (string-match-p "/components/0/spec/mark: Mark \"arc\" is not supported" e)) errors))
      (should (seq-find (lambda (e) (string-match-p "/components/0/spec/encoding/x/aggregate: aggregate \"median\"" e))
                        errors)))
    (should-not (a2ui-surface-component (a2ui-session-surface (a2ui-tools-host-session host) "c") "root"))
    ;; Literal rows are checked on arrival too.
    (a2ui-tools-call host "render_a2ui"
                     (a2ui-json-parse "{\"surfaceId\":\"c\",\"components\":[{\"id\":\"root\",\"component\":\"Chart\",\"data\":[{\"a\":1},3],\"spec\":{\"mark\":\"point\",\"encoding\":{\"x\":{\"field\":\"a\",\"type\":\"quantitative\"},\"y\":{\"field\":\"a\",\"type\":\"quantitative\"}}}}]}")
                     (lambda (r) (setq result (a2ui-json-parse r))))
    (should (equal (gethash "status" result) "invalid"))
    (should (string-match-p "/components/0/data: Chart data rows must be objects; row 1 is a number"
                            (aref (gethash "errors" result) 0)))))

(ert-deftest a2ui-emacs-chart-bound-data-errors ()
  ;; Errors in bound data are found when they come, and reported once.
  (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                a2ui-emacs-test--chart "{\"rows\":\"nope\"}" a2ui-emacs-catalog-id))
    (should (string-search "Chart data must be an array of row objects" (a2ui-vui-test--text buffer)))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-set surface "/rows" (a2ui-json-parse "[{\"a\":1,\"b\":2,\"pod\":\"x\"},7]"))
      (a2ui-vui-test--settle buffer)
      (a2ui-vui-test--settle buffer))
    (should (string-search "row 1 is a number" (a2ui-vui-test--text buffer)))
    (should (equal (mapcar (lambda (e) (list (gethash "path" e) (gethash "message" e))) (a2ui-vui-test--errors))
                   '(("/components/root/data" "Chart data must be an array of row objects")
                     ("/components/root/data" "Chart data rows must be objects; row 1 is a number"))))))

(ert-deftest a2ui-emacs-chart-redraw-is-throttled ()
  (let* ((clock 100.0)
         (a2ui-chart--now (lambda () clock))
         (a2ui-chart-max-redraws-per-second 4)
         (a2ui-chart-fallback-rows 100)
         (a2ui-emacs--chart-builds 0)
         (timers nil))
    (cl-letf (((symbol-function 'a2ui-emacs--chart-schedule)
               (lambda (seconds fn) (push (cons seconds fn) timers) 'timer)))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    a2ui-emacs-test--chart a2ui-emacs-test--chart-data
                                                    a2ui-emacs-catalog-id))
        (let ((surface (a2ui-session-surface session "s"))
              (builds a2ui-emacs--chart-builds))
          (should (string-match-p "^3 +15 +y$" (a2ui-vui-test--text buffer)))
          ;; Rendering again with the same data reuses what was drawn.
          (a2ui-vui-refresh surface)
          (a2ui-vui-test--settle buffer)
          (should (= a2ui-emacs--chart-builds builds))
          ;; A burst of appends within the interval draws nothing new and
          ;; leaves one timer, however many renders it causes.
          (dotimes (i 50)
            (a2ui-apply-message
             session (format "{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/rows/%d\",\"value\":{\"a\":%d,\"b\":%d,\"pod\":\"z\"}}}"
                             (+ 3 i) (+ 4 i) i))
            (a2ui-vui-test--settle buffer))
          (should (= a2ui-emacs--chart-builds builds))
          (should (= (length timers) 1))
          (should (< (abs (- (caar timers) 0.25)) 1e-9))
          (should-not (string-match-p "^53 +49 +z$" (a2ui-vui-test--text buffer)))
          ;; When the interval is up the timer draws the last update.
          (setq clock 100.3)
          (funcall (cdar timers))
          (a2ui-vui-test--settle buffer)
          (should (= a2ui-emacs--chart-builds (1+ builds)))
          (should (string-match-p "^53 +49 +z$" (a2ui-vui-test--text buffer)))
          ;; Past the interval, a change is drawn at once.
          (setq clock 101.0)
          (a2ui-set surface "/rows/0/b" 11)
          (a2ui-vui-test--settle buffer)
          (should (= a2ui-emacs--chart-builds (+ 2 builds)))
          (should (= (length timers) 1)))))))

(ert-deftest a2ui-emacs-chart-other-edits-do-not-redraw ()
  ;; The chart reads its data through the data model, so a write
  ;; elsewhere leaves its input, and its image, as they were.
  (let ((a2ui-emacs--chart-builds 0))
    (a2ui-emacs-test--with-chart (session buffer surface)
      (let ((builds a2ui-emacs--chart-builds))
        (a2ui-set surface "/service" "billing")
        (a2ui-vui-test--settle buffer)
        (should (= a2ui-emacs--chart-builds builds))))))

(ert-deftest a2ui-emacs-chart-image-and-click ()
  (a2ui-emacs-test--with-chart (session buffer surface)
    (should (vui-goto-key "root@"))
    (let* ((image (get-text-property (point) 'display))
           (scene (a2ui-emacs-test--chart-scene surface))
           (spots (plist-get scene :hotspots))
           (spot (nth 2 spots))
           (map (get-text-property (point) 'keymap)))
      (should (eq (car-safe image) 'image))
      (should (eq (plist-get (cdr image) :type) 'svg))
      (should (equal (plist-get (cdr image) :scale) 1))
      (should-not (plist-get (cdr image) :width))
      (should (= (length (plist-get (cdr image) :map)) 3))
      (should (eq (nth 1 (car (plist-get (cdr image) :map))) 'a2ui-chart))
      ;; A click on a mark hit-tests the image and sends the datum.
      (let ((event `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0) nil
                              (,(plist-get spot :x) . ,(plist-get spot :y)) (10 . 10)))))
        (funcall (lookup-key map [a2ui-chart mouse-1]) event)
        ;; A click between marks does nothing.
        (funcall (lookup-key map [mouse-1])
                 `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0) nil (0 . 0) (10 . 10)))))
      (let ((actions (a2ui-vui-test--actions)))
        (should (= (length actions) 1))
        (let ((context (gethash "context" (car actions))))
          (should (equal (gethash "name" (car actions)) "inspect"))
          (should (equal (gethash "service" context) "search"))
          (should (equal (a2ui-json-encode (gethash "datum" context)) "{\"a\":3,\"b\":15,\"pod\":\"y\"}"))))
      ;; The clicked datum is focused and outlined.
      (should (eql (a2ui-vui-local surface "root@/focus" nil) 2)))))

(ert-deftest a2ui-emacs-chart-keyboard ()
  (a2ui-emacs-test--with-chart (session buffer surface)
    (cl-flet ((key (k)
                (a2ui-vui-test--settle buffer)
                (should (vui-goto-key "root@"))
                (let ((messages nil))
                  (cl-letf (((symbol-function 'message)
                             (lambda (fmt &rest args) (push (apply #'format-message fmt args) messages))))
                    (call-interactively (lookup-key (get-text-property (point) 'keymap) (kbd k))))
                  (car messages)))
              (focus () (a2ui-vui-local surface "root@/focus" nil)))
      ;; RET with nothing focused focuses the first datum and sends nothing.
      (a2ui-vui-test--press "root@")
      (should (eql (focus) 0))
      (should-not (a2ui-vui-test--actions))
      (should (equal (key "n") "a: 2, b: 20, pod: x"))
      (should (eql (focus) 1))
      ;; Down goes to the nearest datum in the next series.
      (key "<down>")
      (should (eql (focus) 2))
      (key "<up>")
      (should (eql (focus) 1))
      (key "<end>")
      (should (eql (focus) 2))
      (key "<right>")
      (should (eql (focus) 2))
      (key "<home>")
      (should (eql (focus) 0))
      (should (equal (key "?") "a: 1, b: 10, pod: x"))
      (a2ui-vui-test--settle buffer)
      (a2ui-vui-test--press "root@")
      (should (equal (a2ui-json-encode (gethash "datum" (gethash "context" (car (a2ui-vui-test--actions)))))
                     "{\"a\":1,\"b\":10,\"pod\":\"x\"}"))
      ;; Focus past the end of new data is cleared.
      (key "<end>")
      (a2ui-set surface "/rows" (a2ui-json-parse "[{\"a\":1,\"b\":10,\"pod\":\"x\"}]"))
      (a2ui-vui-test--settle buffer)
      (should-not (focus)))))

(ert-deftest a2ui-emacs-chart-hit ()
  (let ((spots (list (list :shape '(rect (0 . 0) . (10 . 10)))
                     (list :shape '(circle (8 . 8) . 3)))))
    (should (= (a2ui-chart-hit spots 2 2) 0))
    ;; The later hotspot is on top.
    (should (= (a2ui-chart-hit spots 8 9) 1))
    (should-not (a2ui-chart-hit spots 20 20))))

(ert-deftest a2ui-emacs-chart-fallback ()
  ;; A frame that cannot show SVG gets a table, and a sparkline for one
  ;; uncoloured line.
  (dolist (stubs (list (list #'ignore #'always) (list #'always #'ignore)))
    (cl-letf (((symbol-function 'display-images-p) (car stubs))
              ((symbol-function 'image-type-available-p) (cadr stubs)))
      (should-not (a2ui-emacs-chart-graphical-p))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--catalog "Chart"))
        (let ((text (a2ui-vui-test--text buffer)))
          (should (string-search "p95 latency\nms ▁▁▁▅█\nMinute ms\n1      120" text))
          (should-not (get-text-property (point-min) 'display)))
        ;; A row's first cell sends the action with the row's datum.
        (a2ui-vui-test--press "builds@/row/4")
        (let ((context (gethash "context" (car (a2ui-vui-test--actions)))))
          (should (equal (gethash "view" context) "builds"))
          (should (equal (a2ui-json-encode (gethash "datum" context))
                         "{\"stage\":\"deploy\",\"status\":\"ok\",\"sum_n\":5}"))))))
  ;; Past `a2ui-chart-fallback-rows' the rest are counted.
  (let ((a2ui-chart-fallback-rows 2))
    (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                  a2ui-emacs-test--chart a2ui-emacs-test--chart-data
                                                  a2ui-emacs-catalog-id))
      (should (string-search "… and 1 more rows" (a2ui-vui-test--text buffer))))))

(ert-deftest a2ui-emacs-chart-resize ()
  ;; A chart as wide as its window is drawn again when the width changes.
  (let ((refreshed nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'a2ui-vui-refresh) (lambda (s) (push s refreshed))))
        (a2ui-emacs--chart-watch-width 'surface)
        (should (memq #'a2ui-emacs--chart-resized window-size-change-functions))
        (setq a2ui-emacs--chart-window-width -1)
        (a2ui-emacs--chart-resized (selected-window))
        (should (equal refreshed '(surface)))
        ;; A change of height alone leaves the charts alone.
        (a2ui-emacs--chart-resized (selected-window))
        (should (equal refreshed '(surface)))))))

;;;; Chart on a canvas

(defvar a2ui-emacs-test--refreshed nil
  "The canvas specs refreshed, newest first, while canvas is stubbed in.")

(defvar a2ui-emacs-test--canvas t
  "Whether `a2ui-emacs-chart-canvas-p' is stubbed to say yes.")

(defmacro a2ui-emacs-test--with-canvas (spec &rest body)
  "Run BODY with the test Chart shown, with canvas images stubbed in.
SPEC is (SESSION BUFFER SURFACE), as for `a2ui-emacs-test--with-chart'.
`a2ui-emacs-test--refreshed' collects the specs refreshed, and
`a2ui-emacs-test--canvas' says whether canvas is available.  The
native raster module is never used, so rasters hold the pixels."
  (declare (indent 1))
  `(let ((a2ui-emacs-test--refreshed nil)
         (a2ui-raster-module-inhibit t)
         (a2ui-emacs-test--canvas t)
         (a2ui-chart-renderer 'auto))
     (cl-letf (((symbol-function 'a2ui-emacs-chart-canvas-p)
                (lambda () (and a2ui-emacs-test--canvas (not (eq a2ui-chart-renderer 'svg)))))
               ((symbol-function 'a2ui-emacs--canvas-refresh)
                (lambda (spec) (push spec a2ui-emacs-test--refreshed))))
       (a2ui-emacs-test--with-chart ,spec ,@body))))

(defun a2ui-emacs-test--points (n)
  "Return N rows for the test Chart, as parsed JSON."
  (a2ui-json-parse
   (concat "["
           (mapconcat (lambda (i) (format "{\"a\":%d,\"b\":%d,\"pod\":\"%s\"}"
                                          i (% (* i 37) 1000) (if (cl-evenp i) "x" "y")))
                      (number-sequence 1 n) ",")
           "]")))

(defun a2ui-emacs-test--chart-state (surface)
  "Return the state of SURFACE's Chart \"root\"."
  (a2ui-emacs--chart-state surface "root@"))

(defun a2ui-emacs-test--displays ()
  "Return the display properties of the Chart \"root\" in this buffer, in order."
  (should (vui-goto-key "root@"))
  (let ((pos (point)) (end (point-max)) (out nil))
    (while (< pos end)
      (let ((display (get-text-property pos 'display))
            (next (next-single-property-change pos 'display nil end)))
        (when display (push display out))
        (setq pos next)))
    (nreverse out)))

(ert-deftest a2ui-emacs-chart-canvas-dense ()
  ;; A dense chart is a hybrid: three lines of frame slices around one
  ;; canvas, built by hand.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (a2ui-set surface "/rows" (a2ui-emacs-test--points 3000))
    (a2ui-vui-test--settle buffer)
    (let* ((state (a2ui-emacs-test--chart-state surface))
           (label (a2ui-emacs--chart-label state))
           (spec (a2ui-emacs--chart-canvas-spec state))
           (displays (a2ui-emacs-test--displays))
           (canvases (seq-filter (lambda (d) (eq (plist-get (cdr-safe d) :type) 'canvas)) displays))
           (slices (seq-filter (lambda (d) (eq (car-safe (car-safe d)) 'slice)) displays)))
      (should (eq (a2ui-emacs--chart-mode state) 'canvas))
      (should (= (length (split-string label "\n")) 3))
      ;; The newlines have no line spacing.
      (should (eql (get-text-property (string-search "\n" label) 'line-spacing label) 0))
      ;; One canvas, the very spec the state keeps, as built by hand.
      (should (= (length canvases) 1))
      (should (eq (car canvases) spec))
      (let ((id (plist-get (cdr spec) :id)))
        (should (symbolp id))
        (should-not (eq id (intern-soft (symbol-name id)))))
      (should (equal (plist-get (cdr spec) :scale) 1))
      (should (eq (plist-get (cdr spec) :data) (a2ui-raster-pixels (a2ui-emacs--chart-raster state))))
      (should (= (plist-get (cdr spec) :data-width) (a2ui-raster-width (a2ui-emacs--chart-raster state))))
      ;; Four slices of one frame SVG, without a map.
      (should (= (length slices) 4))
      (let ((frame (cadr (car slices))))
        (should (eq (plist-get (cdr frame) :type) 'svg))
        (should-not (plist-get (cdr frame) :map))
        (should (seq-every-p (lambda (d) (eq (cadr d) frame)) slices)))
      ;; A hover map in canvas pixels, at most `a2ui-chart-max-marks' areas.
      (let ((map (plist-get (cdr spec) :map)))
        (should map)
        (should (<= (length map) a2ui-chart-max-marks))
        (should (eq (nth 1 (car map)) 'a2ui-chart)))
      ;; The canvas was refreshed once, with its pixels.
      (should (equal a2ui-emacs-test--refreshed (list spec)))
      ;; Rendering the same input again changes nothing.
      (setq a2ui-emacs-test--refreshed nil)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (should-not a2ui-emacs-test--refreshed)
      (should (eq (a2ui-emacs--chart-canvas-spec state) spec))
      (should (equal (a2ui-emacs--chart-label state) label))
      (should (eq (car (seq-filter (lambda (d) (eq (plist-get (cdr-safe d) :type) 'canvas))
                                   (a2ui-emacs-test--displays)))
                  spec)))))

(ert-deftest a2ui-emacs-chart-canvas-auto-rule ()
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (let ((state (a2ui-emacs-test--chart-state surface)))
      ;; 500 points are SVG in `auto'...
      (a2ui-set surface "/rows" (a2ui-emacs-test--points 500))
      (a2ui-vui-test--settle buffer)
      (should (eq (a2ui-emacs--chart-mode state) 'svg))
      (should (eq (plist-get (cdr (car (a2ui-emacs-test--displays))) :type) 'svg))
      (should-not a2ui-emacs-test--refreshed)
      ;; ...and a hybrid with the renderer set to `canvas'.
      (setq a2ui-chart-renderer 'canvas)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (should (eq (a2ui-emacs--chart-mode state) 'canvas))
      (should (memq (a2ui-emacs--chart-canvas-spec state) (a2ui-emacs-test--displays)))
      ;; `svg' turns canvas off.
      (setq a2ui-chart-renderer 'svg)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (should (eq (a2ui-emacs--chart-mode state) 'svg)))))

(ert-deftest a2ui-emacs-chart-canvas-raster-limit ()
  ;; On a canvas 12,000 points draw; without one they are today's error.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (let ((state (a2ui-emacs-test--chart-state surface)))
      (a2ui-set surface "/rows" (a2ui-emacs-test--points 12000))
      (a2ui-vui-test--settle buffer)
      (should (eq (a2ui-emacs--chart-mode state) 'canvas))
      (should-not (string-search "marks" (a2ui-vui-test--text buffer)))
      (should (= (length (plist-get (a2ui-emacs-test--chart-scene surface) :hotspots)) 12000))
      (setq a2ui-emacs-test--canvas nil)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (should (string-search "Chart would draw 12000 marks; at most 5000" (a2ui-vui-test--text buffer))))))

(ert-deftest a2ui-emacs-chart-canvas-click ()
  ;; A click on the canvas hit-tests it, offset into the chart, and
  ;; sends the datum; a click on a slice of the frame sends nothing.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (setq a2ui-chart-renderer 'canvas)
    (a2ui-vui-refresh surface)
    (a2ui-vui-test--settle buffer)
    (let* ((state (a2ui-emacs-test--chart-state surface))
           (scene (a2ui-emacs-test--chart-scene surface))
           (spot (nth 2 (plist-get scene :hotspots)))
           (canvas (plist-get scene :canvas))
           (spec (a2ui-emacs--chart-canvas-spec state))
           (frame (a2ui-emacs--chart-frame-image state))
           (x (- (plist-get spot :x) (nth 0 canvas)))
           (y (- (plist-get spot :y) (nth 1 canvas)))
           (map (progn (should (vui-goto-key "root@")) (get-text-property (point) 'keymap)))
           (click (lambda (image x y)
                    (funcall (lookup-key map [a2ui-chart mouse-1])
                             `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0)
                                        ,image (,x . ,y) (10 . 10)))))))
      ;; On the frame, at the datum's chart coordinates: nothing.
      (funcall click frame (plist-get spot :x) (plist-get spot :y))
      (should-not (a2ui-vui-test--actions))
      (funcall click spec x y)
      (let ((actions (a2ui-vui-test--actions)))
        (should (= (length actions) 1))
        (should (equal (a2ui-json-encode (gethash "datum" (gethash "context" (car actions))))
                       "{\"a\":3,\"b\":15,\"pod\":\"y\"}")))
      (should (eql (a2ui-vui-local surface "root@/focus" nil) 2)))))

(ert-deftest a2ui-emacs-chart-canvas-keyboard-focus ()
  ;; Keys work through the lazy tooltips, and focus is a ring painted
  ;; into the canvas: moving it puts the pixels under the old ring back.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (setq a2ui-chart-renderer 'canvas)
    (a2ui-vui-refresh surface)
    (a2ui-vui-test--settle buffer)
    (let* ((state (a2ui-emacs-test--chart-state surface))
           (scene (a2ui-emacs-test--chart-scene surface))
           (raster (a2ui-emacs--chart-raster state))
           (spec (a2ui-emacs--chart-canvas-spec state))
           (label (a2ui-emacs--chart-label state))
           (plain (copy-sequence (a2ui-raster-pixels raster))))
      (cl-flet ((key (k)
                  (a2ui-vui-test--settle buffer)
                  (should (vui-goto-key "root@"))
                  (let ((messages nil))
                    (cl-letf (((symbol-function 'message)
                               (lambda (fmt &rest args) (push (apply #'format-message fmt args) messages))))
                      (call-interactively (lookup-key (get-text-property (point) 'keymap) (kbd k))))
                    (a2ui-vui-test--settle buffer)
                    (car messages))))
        (setq a2ui-emacs-test--refreshed nil)
        (should (equal (key "n") "a: 1, b: 10, pod: x"))
        (should (eql (a2ui-vui-local surface "root@/focus" nil) 0))
        ;; The ring is painted and the canvas refreshed, in place.
        (should-not (equal (a2ui-raster-pixels raster) plain))
        (should (equal a2ui-emacs-test--refreshed (list spec)))
        (should (eq (a2ui-emacs--chart-canvas-spec state) spec))
        (should (equal (a2ui-emacs--chart-label state) label))
        (a2ui-vui-test--press "root@")
        (should (equal (a2ui-json-encode (gethash "datum" (gethash "context" (car (a2ui-vui-test--actions)))))
                       "{\"a\":1,\"b\":10,\"pod\":\"x\"}"))
        ;; The next datum: the old ring is gone, as if never painted.
        (should (equal (key "n") "a: 2, b: 20, pod: x"))
        (let ((expected (a2ui-raster-create (a2ui-raster-width raster) (a2ui-raster-height raster))))
          (fillarray (a2ui-raster-pixels expected) 0)
          (cl-replace (a2ui-raster-pixels expected) plain)
          (a2ui-chart-paint-focus scene expected 1 nil)
          (should (equal (a2ui-raster-pixels raster) (a2ui-raster-pixels expected))))
        (should (= (length a2ui-emacs-test--refreshed) 2))))))

(ert-deftest a2ui-emacs-chart-canvas-theme-switch ()
  ;; A new theme rebuilds the frame and repaints the canvas.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (setq a2ui-chart-renderer 'canvas)
    (a2ui-vui-refresh surface)
    (a2ui-vui-test--settle buffer)
    (let* ((state (a2ui-emacs-test--chart-state surface))
           (theme (a2ui-chart-theme))
           (frame (a2ui-emacs--chart-frame-image state))
           (spec (a2ui-emacs--chart-canvas-spec state))
           (label (a2ui-emacs--chart-label state))
           (pixels (copy-sequence (a2ui-raster-pixels (a2ui-emacs--chart-raster state)))))
      (setq a2ui-emacs-test--refreshed nil)
      (cl-letf (((symbol-function 'a2ui-chart-theme)
                 (lambda (&optional _)
                   (append (list :fg "#f0e0d0" :bg "#102030") theme))))
        (a2ui-emacs--chart-theme-changed)
        (a2ui-vui-test--settle buffer))
      (should-not (eq (a2ui-emacs--chart-frame-image state) frame))
      (should-not (eq (a2ui-emacs--chart-canvas-spec state) spec))
      (should-not (equal (a2ui-emacs--chart-label state) label))
      (should-not (equal (a2ui-raster-pixels (a2ui-emacs--chart-raster state)) pixels))
      (should (equal a2ui-emacs-test--refreshed (list (a2ui-emacs--chart-canvas-spec state))))
      (should (memq (a2ui-emacs--chart-canvas-spec state) (a2ui-emacs-test--displays))))))

(ert-deftest a2ui-emacs-chart-canvas-width-clamp ()
  ;; A chart that may be a hybrid is no wider than its window.
  (let ((c (a2ui-json-parse "{\"id\":\"c\",\"width\":800}"))
        (spec (a2ui-json-parse "{}")))
    (cl-letf (((symbol-function 'a2ui-emacs--chart-room) (lambda () 300)))
      (pcase-let ((`(,w1 ,_ ,_ ,fit1) (a2ui-emacs--chart-size c nil nil spec t))
                  (`(,w2 ,_ ,_ ,fit2) (a2ui-emacs--chart-size c nil nil spec t '(auto))))
        (should (= w2 (round (* 300 (/ w1 800.0)))))
        (should-not fit1)
        (should fit2)))))

;;;;; HiDPI supersampling

(defvar a2ui-emacs-test--probes 0
  "How many times the canvas :scale probe ran, while stubbed.")

(defvar native-comp-enable-subr-trampolines)

(defmacro a2ui-emacs-test--with-hidpi (factor keeps &rest body)
  "Run BODY with `frame-scale-factor' FACTOR and the :scale probe saying KEEPS.
The probe cache starts empty and `a2ui-emacs-test--probes' counts
the probes.  Primitives are stubbed without native trampolines,
which byte code does not need and which fail to build on some hosts."
  (declare (indent 2))
  `(let ((a2ui-emacs--canvas-scale-probes nil)
         (a2ui-emacs-test--probes 0)
         (native-comp-enable-subr-trampolines nil))
     (cl-letf (((symbol-function 'frame-scale-factor) (lambda (&optional _) ,factor))
               ((symbol-function 'a2ui-emacs--canvas-scale-probe)
                (lambda () (cl-incf a2ui-emacs-test--probes) ,keeps)))
       ,@body)))

(defun a2ui-emacs-test--canvas-output (surface buffer)
  "Return what SURFACE's hybrid Chart in BUFFER shows, comparable across runs.
That is the canvas spec without its :id and :data, the raster's size
and pixels, the frame SVG, and the label with the spec's id taken out."
  (a2ui-vui-test--settle buffer)
  (let* ((state (a2ui-emacs-test--chart-state surface))
         (spec (a2ui-emacs--chart-canvas-spec state))
         (raster (a2ui-emacs--chart-raster state)))
    (list (cl-loop for (k v) on (cdr spec) by #'cddr
                   unless (memq k '(:id :data)) append (list k v))
          (a2ui-raster-width raster) (a2ui-raster-height raster)
          (copy-sequence (a2ui-raster-pixels raster))
          (a2ui-emacs--chart-frame-svg state)
          (replace-regexp-in-string (regexp-quote (symbol-name (plist-get (cdr spec) :id))) "ID"
                                    (substring-no-properties (a2ui-emacs--chart-label state))))))

(ert-deftest a2ui-emacs-chart-canvas-hidpi ()
  ;; Where a logical pixel is 2 device pixels and canvases keep
  ;; :scale, the canvas is twice the size, shown at :scale 0.5; the
  ;; hover map and clicks stay in logical pixels.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (a2ui-emacs-test--with-hidpi 2.0 t
      (setq a2ui-chart-renderer 'canvas)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (let* ((state (a2ui-emacs-test--chart-state surface))
             (result (a2ui-emacs--chart-result state))
             (scene (plist-get result :scene))
             (canvas (plist-get scene :canvas))
             (cw (- (nth 2 canvas) (nth 0 canvas)))
             (ch (- (nth 3 canvas) (nth 1 canvas)))
             (spec (a2ui-emacs--chart-canvas-spec state))
             (raster (a2ui-emacs--chart-raster state))
             (spot (nth 2 (plist-get scene :hotspots)))
             (x (- (plist-get spot :x) (nth 0 canvas)))
             (y (- (plist-get spot :y) (nth 1 canvas)))
             (bg (a2ui-raster-colour (plist-get scene :bg))))
        (should (eq (a2ui-emacs--chart-mode state) 'canvas))
        (should (= a2ui-emacs-test--probes 1))
        (should (eql (plist-get result :scale) 2))
        ;; Double the data, shown at half.
        (should (= (plist-get (cdr spec) :data-width) (* 2 cw)))
        (should (= (plist-get (cdr spec) :data-height) (* 2 ch)))
        (should (equal (plist-get (cdr spec) :scale) 0.5))
        (should (= (a2ui-raster-width raster) (* 2 cw)))
        (should (eq (plist-get (cdr spec) :data) (a2ui-raster-pixels raster)))
        (should (equal a2ui-emacs-test--refreshed (list spec)))
        ;; The hover map is in logical pixels: the scene's own, inside
        ;; the canvas as shown.
        (let ((map (plist-get (cdr spec) :map)))
          (should map)
          (should (equal map (a2ui-chart-hover-map scene (plist-get result :hover-cell)
                                                   a2ui-chart-max-marks)))
          (dolist (area map)
            (should (< (car (cddr (car area))) cw))
            (should (< (cdr (cddr (car area))) ch))))
        ;; The datum at logical (x, y) is painted around canvas (2x, 2y):
        ;; an outlined point, whose ring is more than 12 pixels across
        ;; there (about 7 at :scale 1), inside twice its hit radius.
        (let* ((r (* 2 (cddr (plist-get spot :shape))))
               (inked (cl-loop for dx from (- r) to r
                               unless (= bg (aref (a2ui-raster-pixels raster)
                                                  (+ (* 2 x) dx (* 2 y 2 cw))))
                               collect dx)))
          (should-not (memql 0 inked))
          (should (< (car inked) 0 (car (last inked))))
          (should (>= (- (car (last inked)) (car inked)) 12)))
        ;; ...and a click at logical (x, y) on the canvas sends it.
        (should (vui-goto-key "root@"))
        (funcall (lookup-key (get-text-property (point) 'keymap) [a2ui-chart mouse-1])
                 `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0)
                            ,spec (,x . ,y) (10 . 10))))
        (let ((actions (a2ui-vui-test--actions)))
          (should (= (length actions) 1))
          (should (equal (a2ui-json-encode (gethash "datum" (gethash "context" (car actions))))
                         "{\"a\":3,\"b\":15,\"pod\":\"y\"}")))
        ;; The focus ring is painted at 2x and the canvas refreshed.
        (a2ui-vui-test--settle buffer)
        (should (eql (a2ui-emacs--chart-canvas-focus state) 2))
        (should (seq-contains-p (a2ui-raster-pixels raster)
                                (a2ui-raster-colour (plist-get scene :focus-colour))))
        ;; The probe ran once for this type of frame.
        (a2ui-set surface "/rows" (a2ui-emacs-test--points 40))
        (a2ui-vui-test--settle buffer)
        (should-not (eq (a2ui-emacs--chart-canvas-spec state) spec))
        (should (equal (plist-get (cdr (a2ui-emacs--chart-canvas-spec state)) :scale) 0.5))
        (should (= a2ui-emacs-test--probes 1))))))

(ert-deftest a2ui-emacs-chart-canvas-hidpi-off ()
  ;; When the probe fails, or a logical pixel is one device pixel, the
  ;; canvas is C5's: 1 canvas pixel per logical pixel, at :scale 1.
  (let ((plain nil))
    (a2ui-emacs-test--with-canvas (session buffer surface)
      (a2ui-emacs-test--with-hidpi 1.0 t
        (setq a2ui-chart-renderer 'canvas)
        (a2ui-vui-refresh surface)
        (setq plain (a2ui-emacs-test--canvas-output surface buffer))
        ;; At a factor of 1 there is nothing to probe.
        (should (= a2ui-emacs-test--probes 0))))
    (should (equal (plist-get (car plain) :scale) 1))
    (a2ui-emacs-test--with-canvas (session buffer surface)
      (a2ui-emacs-test--with-hidpi 2.0 nil
        (setq a2ui-chart-renderer 'canvas)
        (a2ui-vui-refresh surface)
        (should (equal (a2ui-emacs-test--canvas-output surface buffer) plain))
        (should (= a2ui-emacs-test--probes 1))
        (a2ui-vui-refresh surface)
        (a2ui-vui-test--settle buffer)
        (should (= a2ui-emacs-test--probes 1))))))

(ert-deftest a2ui-emacs-chart-canvas-scale-probe ()
  ;; On NS the probe says no without trying, until a fixed version.
  (let ((tried nil)
        (native-comp-enable-subr-trampolines nil))
    (cl-letf (((symbol-function 'framep) (lambda (_) 'ns))
              ((symbol-function 'image-size) (lambda (&rest _) (setq tried t) '(2 . 2)))
              ((symbol-function 'image-flush) #'ignore)
              ((symbol-function 'a2ui-emacs--canvas-refresh) #'ignore))
      (let ((a2ui-emacs--canvas-ns-scale-fixed-in nil))
        (should-not (a2ui-emacs--canvas-scale-probe))
        (should-not tried))
      (let ((a2ui-emacs--canvas-ns-scale-fixed-in "999.1"))
        (should-not (a2ui-emacs--canvas-scale-probe)))
      (let ((a2ui-emacs--canvas-ns-scale-fixed-in "29.1"))
        (should (a2ui-emacs--canvas-scale-probe))
        (should tried))))
  ;; Elsewhere it measures a 4 by 4 canvas at :scale 0.5, before and
  ;; after a refresh.
  (let ((native-comp-enable-subr-trampolines nil))
    (cl-letf (((symbol-function 'framep) (lambda (_) 'pgtk))
              ((symbol-function 'image-flush) #'ignore))
      (let ((sizes nil))
        (cl-letf (((symbol-function 'image-size) (lambda (&rest _) (pop sizes)))
                  ((symbol-function 'a2ui-emacs--canvas-refresh)
                   (lambda (spec)
                     (should (equal (plist-get (cdr spec) :scale) 0.5))
                     (should (= (plist-get (cdr spec) :data-width) 4)))))
          (setq sizes (list '(2 . 2) '(2 . 2)))
          (should (a2ui-emacs--canvas-scale-probe))
          (setq sizes (list '(2 . 2) '(4 . 4)))
          (should-not (a2ui-emacs--canvas-scale-probe))))
      (cl-letf (((symbol-function 'image-size) (lambda (&rest _) (error "No window system"))))
        (should-not (a2ui-emacs--canvas-scale-probe)))))
  ;; The answer is kept per type of frame.
  (let ((a2ui-emacs--canvas-scale-probes nil) (calls 0) (type 'x)
        (native-comp-enable-subr-trampolines nil))
    (cl-letf (((symbol-function 'framep) (lambda (_) type))
              ((symbol-function 'a2ui-emacs--canvas-scale-probe)
               (lambda () (cl-incf calls) (eq type 'pgtk))))
      (should-not (a2ui-emacs--canvas-keeps-scale-p))
      (should-not (a2ui-emacs--canvas-keeps-scale-p))
      (should (= calls 1))
      (setq type 'pgtk)
      (should (a2ui-emacs--canvas-keeps-scale-p))
      (should (a2ui-emacs--canvas-keeps-scale-p))
      (should (= calls 2)))))

(ert-deftest a2ui-emacs-chart-canvas-refresh-for-real ()
  ;; Only where Emacs has canvas images: a2ui's own spec refreshes.
  (skip-unless (fboundp 'canvas-refresh))
  (let ((raster (a2ui-raster-create 4 3 #xFF102030)))
    (a2ui-emacs--canvas-refresh (a2ui-emacs--canvas-spec raster nil))))

;;;; The native raster module

(defvar a2ui-emacs-test--buffers nil
  "Canvas spec -> the module buffer standing in for its canvas.")

(defmacro a2ui-emacs-test--with-module-buffers (&rest body)
  "Run BODY with canvases drawn through the native raster module.
Each canvas spec gets a module buffer of its size in
`a2ui-emacs-test--buffers', made when a raster is first attached to
it, and the raster draws into that buffer as it would into a canvas."
  (declare (indent 0))
  `(let ((a2ui-emacs-test--buffers (make-hash-table :test 'eq))
         (a2ui-raster-module-inhibit nil)
         (attach (symbol-function 'a2ui-raster-attach)))
     (cl-letf (((symbol-function 'a2ui-raster-module-canvas-p) #'always)
               ((symbol-function 'a2ui-raster-attach)
                (lambda (raster spec &optional discard)
                  (funcall attach raster
                           (or (gethash spec a2ui-emacs-test--buffers)
                               (puthash spec (a2ui-raster-module-buffer
                                              (plist-get (cdr spec) :data-width)
                                              (plist-get (cdr spec) :data-height))
                                        a2ui-emacs-test--buffers))
                           discard))))
       ,@body)))

(defun a2ui-emacs-test--module-p ()
  "Return non-nil when the native raster module is compiled and loaded."
  (let ((a2ui-raster-module-inhibit nil))
    (and (a2ui-raster-module-load t) (a2ui-raster-module-p))))

(defun a2ui-emacs-test--canvas-pixels (spec)
  "Return the pixels of SPEC's stand-in canvas buffer."
  (let ((buffer (gethash spec a2ui-emacs-test--buffers)))
    (should buffer)
    (a2ui-raster-module-read buffer (make-vector (* (plist-get (cdr spec) :data-width)
                                                    (plist-get (cdr spec) :data-height))
                                                 nil))))

(defun a2ui-emacs-test--expected (scene raster focus)
  "Return the pixels of SCENE painted in Lisp, RASTER's size, with FOCUS ringed."
  (let ((r (a2ui-raster-create (a2ui-raster-width raster) (a2ui-raster-height raster))))
    (a2ui-chart-paint scene r)
    (a2ui-chart-paint-focus scene r focus nil)
    (a2ui-raster-pixels r)))

(ert-deftest a2ui-emacs-canvas-refresh-reload ()
  ;; A canvas reloads its :data, unless the module drew into it.
  (defvar native-comp-enable-subr-trampolines)
  (let ((calls nil)
        (spec (list 'image :type 'canvas))
        (native-comp-enable-subr-trampolines nil))
    (cl-letf (((symbol-function 'canvas-refresh) (lambda (&rest args) (push args calls))))
      (a2ui-emacs--canvas-refresh spec)
      (cl-letf (((symbol-function 'a2ui-raster-module-target-p) (lambda (s) (eq s spec))))
        (a2ui-emacs--canvas-refresh spec)))
    (should (equal calls (list (list spec nil) (list spec t))))))

(ert-deftest a2ui-emacs-canvas-paint-without-module ()
  ;; Without the module, PAINT draws the vector and the spec reloads it.
  (let ((a2ui-raster-module-inhibit t)
        (raster (a2ui-raster-create 2 1 0))
        (refreshed nil) (calls nil))
    (cl-letf (((symbol-function 'a2ui-emacs--canvas-refresh) (lambda (spec) (push spec refreshed))))
      (a2ui-emacs--canvas-paint raster 'spec nil
                                (lambda (all) (push all calls) (a2ui-raster-clear raster 3))))
    (should (equal calls '(nil)))
    (should (equal refreshed '(spec)))
    (should (equal (a2ui-raster-pixels raster) [3 3]))
    (should-not (a2ui-raster-target raster))))

(ert-deftest a2ui-emacs-canvas-paint-falls-back ()
  ;; When the module fails part way, RASTER is detached and drawn
  ;; again, all of it, in Lisp, quietly; the canvas reloads it.
  (let ((raster (a2ui-raster-create 2 1 0))
        (refreshed nil) (calls nil)
        (messages (with-current-buffer (messages-buffer) (buffer-size))))
    (cl-letf (((symbol-function 'a2ui-emacs--canvas-refresh)
               (lambda (spec) (push (cons spec (a2ui-raster-module-target-p spec)) refreshed)))
              ((symbol-function 'a2ui-raster-module-canvas-p) #'always)
              ((symbol-function 'a2ui-raster-attach)
               (lambda (r target &optional _)
                 (setf (a2ui-raster-target r) target)
                 (puthash target r a2ui-raster--attached)
                 t)))
      ;; The target is no target: the module, or its absence, signals.
      (a2ui-emacs--canvas-paint raster (list 'broken) nil
                                (lambda (all)
                                  (push all calls)
                                  (a2ui-raster-clear raster 3)
                                  (a2ui-raster-fill-rect raster 1 0 1 1 4))))
    (should (equal calls '(t nil)))
    (should (equal refreshed '(((broken)))))
    (should (equal (a2ui-raster-pixels raster) [3 4]))
    (should-not (a2ui-raster-target raster))
    (should (= messages (with-current-buffer (messages-buffer) (buffer-size))))))

(ert-deftest a2ui-emacs-chart-canvas-module ()
  ;; With the module, a hybrid chart's pixels go into its canvas (a
  ;; module buffer here), not the raster's vector, through a new scene,
  ;; focus moves and the hover map's new spec; a failure falls back.
  (skip-unless (a2ui-emacs-test--module-p))
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (a2ui-emacs-test--with-module-buffers
      (setq a2ui-chart-renderer 'canvas)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (let* ((state (a2ui-emacs-test--chart-state surface))
             (scene (a2ui-emacs-test--chart-scene surface))
             (raster (a2ui-emacs--chart-raster state))
             (spec (a2ui-emacs--chart-canvas-spec state))
             (stale (copy-sequence (a2ui-raster-pixels raster))))
        (should (eq (a2ui-raster-target raster) (gethash spec a2ui-emacs-test--buffers)))
        (should (equal (a2ui-emacs-test--canvas-pixels spec)
                       (a2ui-emacs-test--expected scene raster nil)))
        (should (equal a2ui-emacs-test--refreshed (list spec)))
        (cl-flet ((key (k)
                    (a2ui-vui-test--settle buffer)
                    (should (vui-goto-key "root@"))
                    (cl-letf (((symbol-function 'message) #'ignore))
                      (call-interactively (lookup-key (get-text-property (point) 'keymap) (kbd k))))
                    (a2ui-vui-test--settle buffer)))
          ;; Focus moves draw the ring into the canvas.
          (key "n")
          (key "n")
          (should (equal (a2ui-emacs-test--canvas-pixels spec)
                         (a2ui-emacs-test--expected scene raster 1)))
          (should (equal (a2ui-raster-pixels raster) stale))
          (should (= (length a2ui-emacs-test--refreshed) 3))
          ;; A new spec over the same raster takes the canvas's pixels.
          (let ((new (a2ui-emacs--canvas-spec raster nil)))
            (setf (a2ui-emacs--chart-canvas-spec state) new)
            (a2ui-emacs--chart-paint state nil 1 1)
            (should (eq (a2ui-raster-target raster) (gethash new a2ui-emacs-test--buffers)))
            (should (equal (a2ui-emacs-test--canvas-pixels new)
                           (a2ui-emacs-test--expected scene raster 1)))
            (should (eq (car a2ui-emacs-test--refreshed) new))
            (setf (a2ui-emacs--chart-canvas-spec state) spec))
          ;; The module failing part way falls back to Lisp for good.
          (cl-letf (((symbol-function 'a2ui-raster-module-restore)
                     (lambda (&rest _) (error "Broken"))))
            (key "n"))
          (should-not (a2ui-raster-target raster))
          (should (equal (a2ui-raster-pixels raster)
                         (a2ui-emacs-test--expected scene raster 2))))))))

(ert-deftest a2ui-emacs-sparkline-pixels-module ()
  ;; With the module, a pixel sparkline draws into its canvas.
  (skip-unless (a2ui-emacs-test--module-p))
  (a2ui-emacs-test--with-sparklines
    (a2ui-emacs-test--with-module-buffers
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    "[{\"id\":\"root\",\"component\":\"Sparkline\",\"label\":\"CPU\",\"values\":{\"path\":\"/v\"}}]"
                                                    "{\"v\":[0,4,null,8,2]}"
                                                    a2ui-emacs-catalog-id))
        (let* ((surface (a2ui-session-surface session "s"))
               (state (gethash "root@" (gethash surface a2ui-emacs--sparklines)))
               (raster (a2ui-emacs--spark-raster state))
               (spec (a2ui-emacs--spark-spec state))
               (expected (a2ui-emacs-sparkline-paint (a2ui-raster-create 16 5) '(0 4 nil 8 2)
                                                     nil nil 1 0)))
          (should (a2ui-raster-target raster))
          (should (equal (a2ui-emacs-test--canvas-pixels spec) (a2ui-raster-pixels expected)))
          (should (equal a2ui-emacs-test--refreshed (list spec))))))))

;;;; Live charts on a canvas

(defvar a2ui-emacs-test--clock 100.0
  "The time `a2ui-chart--now' gives under `a2ui-emacs-test--with-clock'.")

(defvar a2ui-emacs-test--timers nil
  "Timers scheduled under `a2ui-emacs-test--with-clock', as (DUE SECONDS FUNCTION).")

(defvar a2ui-emacs-test--flushed nil
  "The images flushed, newest first, under `a2ui-emacs-test--with-clock'.")

(defmacro a2ui-emacs-test--with-clock (&rest body)
  "Run BODY on a fake clock, with chart timers and image flushes recorded.
The clock starts at 100; `a2ui-emacs-test--advance' moves it and runs
the timers that fall due."
  (declare (indent 0))
  `(let ((a2ui-emacs-test--clock 100.0)
         (a2ui-emacs-test--timers nil)
         (a2ui-emacs-test--flushed nil)
         (a2ui-chart--now (lambda () a2ui-emacs-test--clock)))
     (cl-letf (((symbol-function 'a2ui-emacs--chart-schedule)
                (lambda (seconds fn)
                  (let ((timer (list (+ a2ui-emacs-test--clock seconds) seconds fn)))
                    (push timer a2ui-emacs-test--timers)
                    timer)))
               ((symbol-function 'a2ui-emacs--image-flush)
                (lambda (image) (push image a2ui-emacs-test--flushed))))
       ,@body)))

(defun a2ui-emacs-test--advance (to buffer)
  "Move the clock to TO, running each timer due by then, in order.
Each runs with the clock at its due time, and BUFFER is settled after it."
  (let ((runs 0) next)
    (while (setq next (car (sort (seq-filter (lambda (timer) (<= (car timer) to))
                                             a2ui-emacs-test--timers)
                                 #'car-less-than-car)))
      (should (< (cl-incf runs) 1000))
      (setq a2ui-emacs-test--timers (delq next a2ui-emacs-test--timers)
            a2ui-emacs-test--clock (max a2ui-emacs-test--clock (car next)))
      (funcall (nth 2 next))
      (a2ui-vui-test--settle buffer)))
  (setq a2ui-emacs-test--clock to))

(defun a2ui-emacs-test--append (session i)
  "Append row I, past the test Chart's three, through SESSION's data model."
  (a2ui-apply-message
   session (format "{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"s\",\"path\":\"/rows/%d\",\"value\":{\"a\":%d,\"b\":%d,\"pod\":\"z\"}}}"
                   (+ 3 i) (+ 4 i) (% i 20))))

(defun a2ui-emacs-test--map (state)
  "Return the hover map of STATE's canvas spec."
  (plist-get (cdr (a2ui-emacs--chart-canvas-spec state)) :map))

(defun a2ui-emacs-test--shown-canvas ()
  "Return the canvas spec the Chart \"root\" shows in this buffer."
  (seq-find (lambda (d) (eq (plist-get (cdr-safe d) :type) 'canvas)) (a2ui-emacs-test--displays)))

(defun a2ui-emacs-test--make-live (session buffer state from)
  "Stream rows to SESSION's chart, STATE, from time FROM until it is live.
Rows come every 10 ms, so each hybrid build waits for its timer.
Return the time of the last row, once the last timer has drawn it."
  (let ((i 0) (now from))
    (while (not (a2ui-emacs--chart-live state))
      (cl-incf i)
      (setq now (+ from (* 0.01 i)))
      (a2ui-emacs-test--advance now buffer)
      (a2ui-emacs-test--append session (1- i))
      (a2ui-vui-test--settle buffer)
      (should (< i 50)))
    ;; Draw the last row, but stay short of the hover delay.
    (a2ui-emacs-test--advance (+ now 0.1) buffer)
    (+ now 0.1)))

(ert-deftest a2ui-emacs-chart-canvas-live-burst ()
  ;; A hybrid is redrawn at most `a2ui-chart-canvas-max-fps' times a
  ;; second, the last data is drawn, and while rows stream in the canvas
  ;; has no hover map: it gets one 0.5 s after the last build.
  (let ((a2ui-emacs--chart-builds 0))
    (a2ui-emacs-test--with-clock
      (a2ui-emacs-test--with-canvas (session buffer surface)
        (let ((a2ui-chart-max-redraws-per-second 4)
              (a2ui-chart-canvas-max-fps 30)
              (state (a2ui-emacs-test--chart-state surface))
              (maps nil))
          (setq a2ui-chart-renderer 'canvas)
          (a2ui-emacs-test--advance 101.0 buffer)
          (a2ui-vui-refresh surface)
          (a2ui-vui-test--settle buffer)
          (should (eq (a2ui-emacs--chart-mode state) 'canvas))
          ;; Drawn once, at rest: a map at once.
          (should (a2ui-emacs-test--map state))
          (let ((builds a2ui-emacs--chart-builds))
            (dotimes (i 50)
              (a2ui-emacs-test--advance (+ 101.0 (* 0.01 (1+ i))) buffer)
              (a2ui-emacs-test--append session i)
              (a2ui-vui-test--settle buffer)
              (push (a2ui-emacs-test--map state) maps))
            ;; The first build the timer makes drops the map.
            (should-not (seq-some #'identity (seq-take maps 45)))
            (a2ui-emacs-test--advance 101.6 buffer)
            (should (<= (- a2ui-emacs--chart-builds builds) (+ 1 (* 50 0.01 30))))
            (should (> (- a2ui-emacs--chart-builds builds) 10))
            (should (a2ui-emacs--chart-live state))
            ;; The last row is drawn.
            (should (= (length (plist-get (a2ui-emacs-test--chart-scene surface) :hotspots)) 53))
            (should (string-search "[{\"a\":53,\"b\":9,\"pod\":\"z\"}]"
                                   (a2ui-json-encode (vector (plist-get (car (last (plist-get (a2ui-emacs-test--chart-scene surface) :hotspots))) :datum)))))
            (should-not (a2ui-emacs-test--map state))
            ;; 0.5 s after the last build, a new spec with a map, shown.
            (let ((built (a2ui-emacs--chart-built state))
                  (spec (a2ui-emacs--chart-canvas-spec state))
                  (label (a2ui-emacs--chart-label state)))
              (a2ui-emacs-test--advance (+ built 0.45) buffer)
              (should (eq (a2ui-emacs--chart-canvas-spec state) spec))
              (setq a2ui-emacs-test--refreshed nil)
              (a2ui-emacs-test--advance (+ built 0.55) buffer)
              (let ((new (a2ui-emacs--chart-canvas-spec state)))
                (should-not (eq new spec))
                (should (a2ui-emacs-test--map state))
                (should (eq (plist-get (cdr new) :data) (plist-get (cdr spec) :data)))
                (should-not (equal (a2ui-emacs--chart-label state) label))
                (should (equal a2ui-emacs-test--refreshed (list new)))
                (should (eq (a2ui-emacs-test--shown-canvas) new)))
              (should (= (- a2ui-emacs--chart-builds builds)
                         (progn (a2ui-emacs-test--advance 105.0 buffer)
                                (- a2ui-emacs--chart-builds builds)))))))))))

(ert-deftest a2ui-emacs-chart-canvas-goes-live ()
  ;; In `auto', a chart under `a2ui-chart-canvas-min-marks' is SVG until
  ;; two builds in a row wait for the throttle timer; then it is a
  ;; hybrid, and stays one.
  (a2ui-emacs-test--with-clock
    (a2ui-emacs-test--with-canvas (session buffer surface)
      (let ((a2ui-chart-max-redraws-per-second 4)
            (a2ui-chart-canvas-max-fps 30)
            (state (a2ui-emacs-test--chart-state surface))
            (seen nil))
        (cl-flet ((update (time i)
                    (a2ui-emacs-test--advance time buffer)
                    (let ((builds a2ui-emacs--chart-builds))
                      (a2ui-emacs-test--append session i)
                      (a2ui-vui-test--settle buffer)
                      (unless (= builds a2ui-emacs--chart-builds)
                        (push (a2ui-emacs--chart-mode state) seen)))))
          (should (eq (a2ui-emacs--chart-mode state) 'svg))
          ;; A row a second is drawn at once, and is not live.
          (dotimes (i 3) (update (+ 101.0 i) i))
          (should (equal seen '(svg svg svg)))
          (should (= (a2ui-emacs--chart-timer-builds state) 0))
          ;; Rows every 0.1 s outrun the 0.25 s SVG throttle.
          (setq seen nil)
          (let ((builds a2ui-emacs--chart-builds) (modes nil))
            (dotimes (i 12)
              (a2ui-emacs-test--advance (+ 104.0 (* 0.1 (1+ i))) buffer)
              (unless (= builds a2ui-emacs--chart-builds)
                (push (cons (a2ui-emacs--chart-timer-builds state) (a2ui-emacs--chart-mode state)) modes)
                (setq builds a2ui-emacs--chart-builds))
              (a2ui-emacs-test--append session (+ 3 i))
              (a2ui-vui-test--settle buffer))
            ;; The first row is drawn at once; the next two builds wait.
            (setq modes (nreverse modes))
            (should (equal (seq-take modes 3) '((0 . svg) (1 . svg) (2 . canvas)))))
          (should (a2ui-emacs--chart-live state))
          (should (memq (a2ui-emacs--chart-canvas-spec state) (a2ui-emacs-test--displays)))
          ;; When rows stop, it stays a hybrid, and gets its hover map.
          (a2ui-emacs-test--advance 110.0 buffer)
          (a2ui-vui-refresh surface)
          (a2ui-vui-test--settle buffer)
          (should (eq (a2ui-emacs--chart-mode state) 'canvas))
          (should (a2ui-emacs-test--map state))
          ;; A later row, drawn at once, keeps it a hybrid.
          (update 120.0 15)
          (should (eq (a2ui-emacs--chart-mode state) 'canvas))
          (should (< (length (plist-get (a2ui-emacs-test--chart-scene surface) :hotspots))
                     a2ui-chart-canvas-min-marks)))))))

(ert-deftest a2ui-emacs-chart-canvas-dense-hysteresis ()
  ;; A dense hybrid becomes SVG again only below 80% of the threshold.
  (a2ui-emacs-test--with-canvas (session buffer surface)
    (let ((state (a2ui-emacs-test--chart-state surface)))
      (dolist (step '((3000 . canvas) (1800 . canvas) (1500 . svg) (1800 . svg) (2100 . canvas)))
        (a2ui-set surface "/rows" (a2ui-emacs-test--points (car step)))
        (a2ui-vui-test--settle buffer)
        (should (equal (cons (car step) (a2ui-emacs--chart-mode state)) step))))))

(ert-deftest a2ui-emacs-chart-canvas-live-label ()
  ;; While live, an update that only moves marks repaints and refreshes
  ;; the same canvas under the same label; one that changes the frame
  ;; (here the y ticks) makes a new frame image, flushes the old one,
  ;; and changes the label.
  (a2ui-emacs-test--with-clock
    (a2ui-emacs-test--with-canvas (session buffer surface)
      (let* ((a2ui-chart-canvas-max-fps 30)
             (state (a2ui-emacs-test--chart-state surface))
             (now (progn (setq a2ui-chart-renderer 'canvas)
                         (a2ui-emacs-test--advance 101.0 buffer)
                         (a2ui-vui-refresh surface)
                         (a2ui-vui-test--settle buffer)
                         (a2ui-emacs-test--make-live session buffer state 101.0)))
             (spec (a2ui-emacs--chart-canvas-spec state))
             (label (a2ui-emacs--chart-label state))
             (frame (a2ui-emacs--chart-frame-image state))
             (pixels (copy-sequence (a2ui-raster-pixels (a2ui-emacs--chart-raster state))))
             (builds a2ui-emacs--chart-builds))
        (should-not (a2ui-emacs-test--map state))
        (should (eq (a2ui-emacs-test--shown-canvas) spec))
        ;; Marks only: row 0 moves within the domain.
        (setq a2ui-emacs-test--refreshed nil a2ui-emacs-test--flushed nil)
        (a2ui-emacs-test--advance (+ now 0.1) buffer)
        (a2ui-set surface "/rows/0/b" 12)
        (a2ui-vui-test--settle buffer)
        (should (= a2ui-emacs--chart-builds (1+ builds)))
        (should-not (equal (a2ui-raster-pixels (a2ui-emacs--chart-raster state)) pixels))
        (should (equal (a2ui-emacs--chart-label state) label))
        (should (eq (a2ui-emacs--chart-canvas-spec state) spec))
        (should (eq (a2ui-emacs--chart-frame-image state) frame))
        (should (equal a2ui-emacs-test--refreshed (list spec)))
        (should-not a2ui-emacs-test--flushed)
        (should (eq (a2ui-emacs-test--shown-canvas) spec))
        ;; A y domain that moves the ticks changes the frame.
        (setq a2ui-emacs-test--refreshed nil)
        (a2ui-emacs-test--advance (+ now 0.2) buffer)
        (a2ui-set surface "/rows/0/b" 100000)
        (a2ui-vui-test--settle buffer)
        (should-not (eq (a2ui-emacs--chart-frame-image state) frame))
        (should (equal a2ui-emacs-test--flushed (list frame)))
        (should-not (equal (a2ui-emacs--chart-label state) label))
        (should (= (length a2ui-emacs-test--refreshed) 1))
        (should (eq (a2ui-emacs-test--shown-canvas) (a2ui-emacs--chart-canvas-spec state)))
        ;; A write elsewhere in the data model draws nothing.
        (setq a2ui-emacs-test--refreshed nil builds a2ui-emacs--chart-builds)
        (a2ui-emacs-test--advance (+ now 0.3) buffer)
        (a2ui-set surface "/service" "billing")
        (a2ui-vui-test--settle buffer)
        (should (= a2ui-emacs--chart-builds builds))
        (should-not a2ui-emacs-test--refreshed)))))

(ert-deftest a2ui-emacs-chart-svg-flushes-old-images ()
  ;; An SVG chart flushes the image each redraw replaces, so a live
  ;; chart does not fill the image cache.
  (a2ui-emacs-test--with-clock
    (a2ui-emacs-test--with-chart (session buffer surface)
      (let* ((state (a2ui-emacs-test--chart-state surface))
             (image (a2ui-emacs--chart-image state)))
        (should image)
        (a2ui-emacs-test--advance 101.0 buffer)
        (a2ui-set surface "/rows/0/b" 12)
        (a2ui-vui-test--settle buffer)
        (should-not (eq (a2ui-emacs--chart-image state) image))
        (should (equal a2ui-emacs-test--flushed (list image)))))))

;;;; Heatmap

(defconst a2ui-emacs-test--heatmap
  "[{\"id\":\"root\",\"component\":\"Heatmap\",\"values\":{\"path\":\"/m\"},\"rows\":{\"path\":\"/days\"},\"columns\":[\"a\",\"b\",\"c\"],\"action\":{\"event\":{\"name\":\"cell\",\"context\":{\"view\":\"desks\"}}}}]"
  "Components of a surface with one Heatmap bound to /m, rows labelled from /days.")

(defconst a2ui-emacs-test--heatmap-data
  "{\"m\":[[1,2,3],[4,null,6]],\"days\":[\"Mon\",\"Tue\"]}"
  "The data model of `a2ui-emacs-test--heatmap'.")

(defmacro a2ui-emacs-test--with-heatmap (spec &rest body)
  "Run BODY with the test Heatmap shown, in a frame that shows SVG.
SPEC is (SESSION BUFFER SURFACE); see `a2ui-vui-test--with-surface'.
Canvas images are stubbed in while `a2ui-emacs-test--canvas' is
non-nil, and `a2ui-emacs-test--refreshed' collects the specs refreshed."
  (declare (indent 1))
  `(let ((a2ui-emacs-test--refreshed nil)
         (a2ui-emacs-test--canvas nil)
         (a2ui-chart-renderer 'auto))
     (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'always)
               ((symbol-function 'a2ui-emacs-chart-canvas-p)
                (lambda () (and a2ui-emacs-test--canvas (not (eq a2ui-chart-renderer 'svg)))))
               ((symbol-function 'a2ui-emacs--canvas-refresh)
                (lambda (spec) (push spec a2ui-emacs-test--refreshed)))
               (a2ui-chart-max-redraws-per-second 1e9)
               (a2ui-chart-canvas-max-fps 1e9))
       (a2ui-vui-test--with-surface (,(nth 0 spec) ,(nth 1 spec)
                                     (a2ui-vui-test--surface-messages
                                      a2ui-emacs-test--heatmap a2ui-emacs-test--heatmap-data
                                      a2ui-emacs-catalog-id))
         (let ((,(nth 2 spec) (a2ui-session-surface ,(nth 0 spec) "s")))
           ,@body)))))

(defun a2ui-emacs-test--big-matrix ()
  "Return a 300 by 200 matrix, as parsed JSON."
  (a2ui-json-parse
   (a2ui-json-encode (vconcat (cl-loop for r below 300
                                       collect (vconcat (cl-loop for c below 200
                                                                 collect (% (+ (* 3 r) c) 97))))))))

(defun a2ui-emacs-test--heatmap-key (buffer key)
  "Press KEY on the Heatmap \"root\" in BUFFER; return the message it shows."
  (a2ui-vui-test--settle buffer)
  (should (vui-goto-key "root@"))
  (let ((messages nil))
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format-message fmt args) messages))))
      (call-interactively (lookup-key (get-text-property (point) 'keymap) (kbd key))))
    (car messages)))

(defun a2ui-emacs-test--cells-sent ()
  "Return the context.cell of every action sent, as JSON text."
  (mapcar (lambda (a) (a2ui-json-encode (gethash "cell" (gethash "context" a))))
          (a2ui-vui-test--actions)))

(ert-deftest a2ui-emacs-heatmap-validation-is-reported ()
  ;; Every message comes back from render_a2ui for a literal matrix.
  (let* ((a2ui-tools-host-functions nil)
         (a2ui-heatmap-max-cells 6)
         (host (a2ui-tools-host-create :name "test"))
         (result nil))
    (pcase-dolist (`(,values ,path ,message)
                   '(("\"nope\"" "values" "Heatmap values must be an array of rows, each an array of numbers or null; they are a string")
                     ("[[1],2]" "values" "Heatmap rows must be arrays of numbers or null; row 1 is a number")
                     ("[[1,2],[3,\"x\"]]" "values" "Heatmap values must be numbers or null; row 1, column 1 is a string")
                     ("[[1,2,3],[4],[5]]" "values" "Heatmap has 9 cells; at most 6; downsample on your side")
                     ("[[1]],\"rows\":[\"a\",2]" "rows" "Heatmap rows must be an array of strings")))
      (a2ui-tools-call host "render_a2ui"
                       (a2ui-json-parse (format "{\"surfaceId\":\"h\",\"components\":[{\"id\":\"root\",\"component\":\"Heatmap\",\"values\":%s}]}"
                                                values))
                       (lambda (r) (setq result (a2ui-json-parse r))))
      (should (equal (gethash "status" result) "invalid"))
      (should (equal (aref (gethash "errors" result) 0)
                     (format "VALIDATION_FAILED /components/0/%s: %s" path message))))
    (should-not (a2ui-surface-component (a2ui-session-surface (a2ui-tools-host-session host) "h") "root"))))

(ert-deftest a2ui-emacs-heatmap-bound-errors ()
  ;; Errors in bound values are found when they come, and reported once.
  (a2ui-emacs-test--with-heatmap (session buffer surface)
    (a2ui-set surface "/m" (a2ui-json-parse "[[1,\"x\"]]"))
    (a2ui-vui-test--settle buffer)
    (a2ui-vui-refresh surface)
    (a2ui-vui-test--settle buffer)
    (should (string-search "row 0, column 1 is a string" (a2ui-vui-test--text buffer)))
    (a2ui-set surface "/m" "nope")
    (a2ui-vui-test--settle buffer)
    (should (equal (mapcar (lambda (e) (list (gethash "path" e) (gethash "message" e))) (a2ui-vui-test--errors))
                   '(("/components/root/values" "Heatmap values must be numbers or null; row 0, column 1 is a string")
                     ("/components/root/values" "Heatmap values must be an array of rows, each an array of numbers or null; they are a string"))))
    ;; Fixed data draws again.
    (a2ui-set surface "/m" (a2ui-json-parse "[[1]]"))
    (a2ui-vui-test--settle buffer)
    (should-not (string-search "Heatmap values" (a2ui-vui-test--text buffer)))))

(ert-deftest a2ui-emacs-heatmap-svg-averaged ()
  ;; Without canvas a 300×200 matrix is block-averaged SVG, with a
  ;; caption, at most `a2ui-chart-max-marks' cells and one area each.
  (a2ui-emacs-test--with-heatmap (session buffer surface)
    (a2ui-set surface "/m" (a2ui-emacs-test--big-matrix))
    (a2ui-vui-test--settle buffer)
    (let* ((state (a2ui-emacs--chart-state surface "root@"))
           (scene (plist-get (a2ui-emacs--chart-result state) :scene))
           (image (progn (should (vui-goto-key "root@")) (get-text-property (point) 'display)))
           (svg (plist-get (cdr image) :data)))
      (should (eq (a2ui-emacs--chart-mode state) 'svg))
      (should (eq (plist-get (cdr image) :type) 'svg))
      (should (equal (plist-get scene :captions) '("averaged from 300×200 to 75×50 cells")))
      (should (string-search "averaged from 300×200 to 75×50 cells" svg))
      (should (<= (length (plist-get scene :hotspots)) a2ui-chart-max-marks))
      (should (= (length (plist-get (cdr image) :map)) (* 75 50)))
      (should (eq (nth 1 (car (plist-get (cdr image) :map))) 'a2ui-chart))
      (should-not a2ui-emacs-test--refreshed))))

(ert-deftest a2ui-emacs-heatmap-canvas ()
  ;; With canvas the same matrix is a hybrid, every cell scaled to
  ;; pixels, nearest neighbour.
  (a2ui-emacs-test--with-heatmap (session buffer surface)
    (setq a2ui-emacs-test--canvas t)
    (a2ui-set surface "/m" (a2ui-emacs-test--big-matrix))
    (a2ui-vui-test--settle buffer)
    (let* ((state (a2ui-emacs--chart-state surface "root@"))
           (scene (plist-get (a2ui-emacs--chart-result state) :scene))
           (spec (a2ui-emacs--chart-canvas-spec state))
           (raster (a2ui-emacs--chart-raster state))
           (canvas (plist-get scene :canvas))
           (plot (plist-get scene :plot))
           (lut (cdr (a2ui-chart-heatmap-lut (a2ui-chart-theme))))
           (displays (a2ui-emacs-test--displays)))
      (should (eq (a2ui-emacs--chart-mode state) 'canvas))
      (should (equal (a2ui-chart-heatmap-size scene) '(300 . 200)))
      (should-not (plist-get scene :captions))
      (should (= (length (split-string (a2ui-emacs--chart-label state) "\n")) 3))
      (should (equal (seq-filter (lambda (d) (eq (plist-get (cdr-safe d) :type) 'canvas)) displays)
                     (list spec)))
      (should (eq (plist-get (cdr spec) :data) (a2ui-raster-pixels raster)))
      (should (= (a2ui-raster-width raster) (- (nth 2 canvas) (nth 0 canvas))))
      (should (plist-get (cdr spec) :map))
      (should (<= (length (plist-get (cdr spec) :map)) a2ui-chart-max-marks))
      (should (equal a2ui-emacs-test--refreshed (list spec)))
      ;; The pixel under the plot's centre is its cell's colour.
      (let* ((x (/ (+ (nth 0 plot) (nth 2 plot)) 2.0)) (y (/ (+ (nth 1 plot) (nth 3 plot)) 2.0))
             (px (floor (- x (nth 0 canvas)))) (py (floor (- y (nth 1 canvas))))
             (i (a2ui-chart-heatmap-hit scene (+ (nth 0 canvas) px 0.5) (+ (nth 1 canvas) py 0.5))))
        (should (= (aref (a2ui-raster-pixels raster) (+ px (* py (a2ui-raster-width raster))))
                   (aref lut (a2ui-chart--heat-entry (% (+ (* 3 (/ i 200)) (% i 200)) 97) 0 96)))))
      ;; The same input again changes nothing; new values repaint.
      (setq a2ui-emacs-test--refreshed nil)
      (a2ui-vui-refresh surface)
      (a2ui-vui-test--settle buffer)
      (should-not a2ui-emacs-test--refreshed)
      (a2ui-set surface "/m/0/0" 50)
      (a2ui-vui-test--settle buffer)
      (should (= (length a2ui-emacs-test--refreshed) 1)))))

(ert-deftest a2ui-emacs-heatmap-canvas-live ()
  ;; Values that outrun the throttle make a Heatmap live, through the
  ;; Chart's machinery: an update repaints the same canvas under the
  ;; same label, without a hover map until the values stop.
  (a2ui-emacs-test--with-clock
    (a2ui-emacs-test--with-heatmap (session buffer surface)
      (setq a2ui-emacs-test--canvas t)
      (let ((a2ui-chart-canvas-max-fps 30)
            (state (a2ui-emacs--chart-state surface "root@"))
            (i 0) (now 101.0))
        (a2ui-emacs-test--advance now buffer)
        (a2ui-vui-refresh surface)
        (a2ui-vui-test--settle buffer)
        (should (eq (a2ui-emacs--chart-mode state) 'canvas))
        (should (a2ui-emacs-test--map state))
        ;; Within the range, so the frame stays the same.
        (while (not (a2ui-emacs--chart-live state))
          (cl-incf i)
          (setq now (+ 101.0 (* 0.01 i)))
          (a2ui-emacs-test--advance now buffer)
          (a2ui-set surface "/m/1/1" (+ 2 (% i 4)))
          (a2ui-vui-test--settle buffer)
          (should (< i 50)))
        (setq now (+ now 0.1))
        (a2ui-emacs-test--advance now buffer)
        (let ((spec (a2ui-emacs--chart-canvas-spec state))
              (label (a2ui-emacs--chart-label state))
              (pixels (copy-sequence (a2ui-raster-pixels (a2ui-emacs--chart-raster state)))))
          (should-not (a2ui-emacs-test--map state))
          (setq a2ui-emacs-test--refreshed nil)
          (a2ui-emacs-test--advance (+ now 0.1) buffer)
          (a2ui-set surface "/m/1/1" 5.5)
          (a2ui-vui-test--settle buffer)
          (should-not (equal (a2ui-raster-pixels (a2ui-emacs--chart-raster state)) pixels))
          (should (eq (a2ui-emacs--chart-canvas-spec state) spec))
          (should (equal (a2ui-emacs--chart-label state) label))
          (should (equal a2ui-emacs-test--refreshed (list spec)))
          (should-not (a2ui-emacs-test--map state))
          ;; Idle, it gets a map of cells again.
          (a2ui-emacs-test--advance (+ now 1.0) buffer)
          (should (equal (mapcar (lambda (a) (plist-get (nth 2 a) 'help-echo)) (a2ui-emacs-test--map state))
                         '("Mon, a: 1" "Mon, b: 2" "Mon, c: 3" "Tue, a: 4" "Tue, b: 5.5" "Tue, c: 6"))))))))

(ert-deftest a2ui-emacs-heatmap-click-and-keys ()
  (dolist (canvas '(nil t))
    (ert-info ((if canvas "canvas" "svg") :prefix "Drawn as: ")
      (a2ui-emacs-test--with-heatmap (session buffer surface)
        (setq a2ui-emacs-test--canvas canvas)
        (a2ui-vui-refresh surface)
        (a2ui-vui-test--settle buffer)
        (let* ((state (a2ui-emacs--chart-state surface "root@"))
               (scene (plist-get (a2ui-emacs--chart-result state) :scene))
               (geometry (plist-get scene :heatmap))
               (origin (if canvas (plist-get scene :canvas) '(0 0)))
               (image (if canvas
                          (a2ui-emacs--chart-canvas-spec state)
                        (progn (should (vui-goto-key "root@")) (get-text-property (point) 'display))))
               (map (progn (should (vui-goto-key "root@")) (get-text-property (point) 'keymap)))
               (click (lambda (img r c)
                        ;; At the centre of cell R, C, in the image's pixels.
                        (let ((x (round (- (+ (plist-get geometry :x0) (* (+ c 0.5) (plist-get geometry :cw)))
                                           (nth 0 origin))))
                              (y (round (- (+ (plist-get geometry :y0) (* (+ r 0.5) (plist-get geometry :ch)))
                                           (nth 1 origin)))))
                          (funcall (lookup-key map [a2ui-chart mouse-1])
                                   `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0)
                                              ,img (,x . ,y) (10 . 10))))))))
          (should (eq (a2ui-emacs--chart-mode state) (if canvas 'canvas 'svg)))
          (when canvas
            ;; A click on the frame sends nothing.
            (funcall click (a2ui-emacs--chart-frame-image state) 0 1)
            (should-not (a2ui-vui-test--actions)))
          ;; A click sends context.cell, with the labels, and focuses it.
          (funcall click image 0 1)
          (should (equal (a2ui-emacs-test--cells-sent)
                         '("{\"row\":0,\"column\":1,\"value\":2,\"rowLabel\":\"Mon\",\"columnLabel\":\"b\"}")))
          (should (equal (gethash "view" (gethash "context" (car (a2ui-vui-test--actions)))) "desks"))
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 1))
          ;; The arrow keys move by cell, and stop at the edges.
          (should (equal (a2ui-emacs-test--heatmap-key buffer "<down>") "Tue, b: no value"))
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 4))
          (a2ui-emacs-test--heatmap-key buffer "<right>")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 5))
          (a2ui-emacs-test--heatmap-key buffer "<right>")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 5))
          (a2ui-emacs-test--heatmap-key buffer "<up>")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 2))
          (a2ui-emacs-test--heatmap-key buffer "<left>")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 1))
          ;; n and p go row by row, <home> and <end> to the ends.
          (a2ui-emacs-test--heatmap-key buffer "n")
          (a2ui-emacs-test--heatmap-key buffer "n")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 3))
          (a2ui-emacs-test--heatmap-key buffer "p")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 2))
          (a2ui-emacs-test--heatmap-key buffer "<end>")
          (should (equal (a2ui-emacs-test--heatmap-key buffer "?") "Tue, c: 6"))
          (a2ui-emacs-test--heatmap-key buffer "<home>")
          (should (eql (a2ui-vui-local surface "root@/focus" nil) 0))
          ;; RET sends the focused cell.
          (a2ui-vui-test--settle buffer)
          (a2ui-vui-test--press "root@")
          (should (equal (car (last (a2ui-emacs-test--cells-sent)))
                         "{\"row\":0,\"column\":0,\"value\":1,\"rowLabel\":\"Mon\",\"columnLabel\":\"a\"}"))
          ;; On a canvas, focus is painted into the raster.
          (when canvas
            (should (eql (a2ui-emacs--chart-canvas-focus state) 0))
            (should (a2ui-emacs--chart-canvas-saved state))))))))

(ert-deftest a2ui-emacs-heatmap-text ()
  ;; Where SVG cannot show, the matrix is shade characters.
  (let ((a2ui-chart-max-redraws-per-second 1e9))
    (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                  a2ui-emacs-test--heatmap a2ui-emacs-test--heatmap-data
                                                  a2ui-emacs-catalog-id))
      (should (equal (a2ui-vui-test--text buffer) " ░▒\n▓·█\n1 … 6"))
      (let ((surface (a2ui-session-surface session "s")))
        (a2ui-set surface "/m" (a2ui-json-parse "[[]]"))
        (a2ui-vui-test--settle buffer)
        (should (equal (a2ui-vui-test--text buffer) "No data to draw"))
        (a2ui-set surface "/m" nil)
        (a2ui-vui-test--settle buffer)
        (should (equal (a2ui-vui-test--text buffer) "Waiting for data…"))))))

;;;; Pixel sparklines

(defmacro a2ui-emacs-test--with-sparklines (&rest body)
  "Run BODY with sparklines drawn in pixels and canvas images stubbed in.
A character is 2 by 5 pixels, the ink is 1 (2 in a tone) over 0, and
`a2ui-emacs-test--refreshed' collects the specs refreshed.
`a2ui-emacs-test--canvas' says whether canvas is available.  The
native raster module is never used, so rasters hold the pixels."
  (declare (indent 0))
  `(let ((a2ui-emacs-test--refreshed nil)
         (a2ui-raster-module-inhibit t)
         (a2ui-emacs-test--canvas t)
         (a2ui-emacs-sparkline-style 'pixels))
     (cl-letf (((symbol-function 'a2ui-emacs-canvas-p) (lambda () a2ui-emacs-test--canvas))
               ((symbol-function 'a2ui-emacs--canvas-refresh)
                (lambda (spec) (push spec a2ui-emacs-test--refreshed)))
               ((symbol-function 'a2ui-emacs--sparkline-cell) (lambda () '(2 . 5)))
               ((symbol-function 'a2ui-emacs--sparkline-colours)
                (lambda (face) (cons (if face 2 1) 0))))
       ,@body)))

(defun a2ui-emacs-test--picture (raster)
  "Return RASTER as rows of `.' (0), `#' (1) and `o' (2)."
  (let ((w (a2ui-raster-width raster)) (pixels (a2ui-raster-pixels raster)))
    (mapconcat (lambda (y)
                 (apply #'string
                        (cl-loop for x below w
                                 collect (pcase (aref pixels (+ x (* y w))) (0 ?.) (1 ?#) (2 ?o) (_ ??)))))
               (number-sequence 0 (1- (a2ui-raster-height raster)))
               "\n")))

(defun a2ui-emacs-test--sparkline-canvases ()
  "Return the canvas specs displayed in this buffer, in order."
  (let ((pos (point-min)) (out nil))
    (while (< pos (point-max))
      (let ((display (get-text-property pos 'display))
            (next (next-single-property-change pos 'display nil (point-max))))
        (when (eq (plist-get (cdr-safe display) :type) 'canvas) (push display out))
        (setq pos next)))
    (nreverse out)))

(defun a2ui-emacs-test--sparkline-echo (spec)
  "Return the help text of the label displaying SPEC in this buffer."
  (let ((pos (text-property-any (point-min) (point-max) 'display spec)))
    (should pos)
    (funcall (get-text-property pos 'help-echo) nil (current-buffer) pos)))

(ert-deftest a2ui-emacs-sparkline-paint ()
  ;; Five values on 10 by 5 pixels: each in the middle of its two
  ;; columns, 0 at the bottom and 8 at the top, a gap for nil.
  (let ((raster (a2ui-raster-create 10 5 #xFF123456)))
    (a2ui-emacs-sparkline-paint raster '(0 4 nil 8 2) nil nil 1 0)
    (should (equal (a2ui-emacs-test--picture raster)
                   (string-join '(".......#.."
                                  "........#."
                                  "...#....#."
                                  "..#......#"
                                  ".#........")
                                "\n")))
    ;; Equal values are half way up; a value between gaps is a dot.
    (a2ui-emacs-sparkline-paint raster '(3 nil 3 nil 3) nil nil 2 0)
    (should (equal (a2ui-emacs-test--picture raster)
                   (string-join '(".........."
                                  ".........."
                                  ".o...o...o"
                                  ".........."
                                  "..........")
                                "\n")))
    ;; LO and HI clamp; no numbers is blank.
    (a2ui-emacs-sparkline-paint raster '(-5 20) 0 10 1 0)
    (should (equal (aref (a2ui-raster-pixels raster) (+ 2 (* 4 10))) 1))
    (should (equal (aref (a2ui-raster-pixels raster) 7) 1))
    (a2ui-emacs-sparkline-paint raster '(nil nil) nil nil 1 0)
    (should (cl-every #'zerop (a2ui-raster-pixels raster)))))

(ert-deftest a2ui-emacs-sparkline-pixels ()
  ;; With `pixels', a Sparkline is one canvas, a character per value
  ;; (at least 8) wide; new values repaint it under the same label.
  (a2ui-emacs-test--with-sparklines
    (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                  "[{\"id\":\"root\",\"component\":\"Sparkline\",\"label\":\"CPU\",\"values\":{\"path\":\"/v\"}}]"
                                                  "{\"v\":[0,4,null,8,2]}"
                                                  a2ui-emacs-catalog-id))
      (let* ((surface (a2ui-session-surface session "s"))
             (canvases (a2ui-emacs-test--sparkline-canvases))
             (spec (car canvases))
             (state (gethash "root@" (gethash surface a2ui-emacs--sparklines)))
             (raster (a2ui-emacs--spark-raster state))
             (text (a2ui-vui-test--text buffer)))
        (should (= (length canvases) 1))
        (should (eq spec (a2ui-emacs--spark-spec state)))
        (should (equal (plist-get (cdr spec) :scale) 1))
        (should (eq (plist-get (cdr spec) :data) (a2ui-raster-pixels raster)))
        (should (= (a2ui-raster-width raster) 16))
        (should (= (a2ui-raster-height raster) 5))
        (should (= (length (a2ui-emacs--spark-label state)) 8))
        (should (string-search "CPU" text))
        (should-not (string-search "▁" text))
        (should (equal (a2ui-emacs-test--picture raster)
                       (string-join '("...........#...."
                                      "............#..."
                                      "....#........#.."
                                      "..##..........#."
                                      ".#..............")
                                    "\n")))
        (should (equal a2ui-emacs-test--refreshed (list spec)))
        (should (equal (a2ui-emacs-test--sparkline-echo spec) "first 0, last 2, min 0, max 8"))
        ;; New values: the same spec, raster and text, repainted.
        (setq a2ui-emacs-test--refreshed nil)
        (a2ui-set surface "/v" (a2ui-json-parse "[8,6,4,2,0]"))
        (a2ui-vui-test--settle buffer)
        (should (equal (a2ui-emacs-test--sparkline-canvases) (list spec)))
        (should (eq (car (a2ui-emacs-test--sparkline-canvases)) spec))
        (should (eq (a2ui-emacs--spark-raster state) raster))
        (should (equal (a2ui-vui-test--text buffer) text))
        (should (equal a2ui-emacs-test--refreshed (list spec)))
        (should (= (aref (a2ui-raster-pixels raster) 1) 1))
        (should (equal (a2ui-emacs-test--sparkline-echo spec) "first 8, last 0, min 0, max 8"))
        ;; The same values again draw nothing.
        (setq a2ui-emacs-test--refreshed nil)
        (a2ui-vui-refresh surface)
        (a2ui-vui-test--settle buffer)
        (should-not a2ui-emacs-test--refreshed)
        ;; More values than columns: a wider canvas, a new spec and label.
        (a2ui-set surface "/v" (a2ui-json-parse "[1,2,3,4,5,6,7,8,9,10]"))
        (a2ui-vui-test--settle buffer)
        (let ((new (a2ui-emacs-test--sparkline-canvases)))
          (should (= (length new) 1))
          (should-not (eq (car new) spec))
          (should (= (plist-get (cdr (car new)) :data-width) 20))
          (should (= (length (a2ui-emacs--spark-label state)) 10)))))))

(ert-deftest a2ui-emacs-sparkline-pixels-tone-and-fallback ()
  ;; The tone colours the line; without canvas, or with the default
  ;; style, a Sparkline is text.
  (a2ui-emacs-test--with-sparklines
    (let ((messages (a2ui-vui-test--surface-messages
                     "[{\"id\":\"root\",\"component\":\"Sparkline\",\"tone\":\"error\",\"values\":[1,2,null,3]}]"
                     nil a2ui-emacs-catalog-id)))
      (a2ui-vui-test--with-surface (session buffer messages)
        (let ((canvases (a2ui-emacs-test--sparkline-canvases)))
          (should (= (length canvases) 1))
          (should (memq 2 (append (plist-get (cdr (car canvases)) :data) nil)))
          (should-not (memq 1 (append (plist-get (cdr (car canvases)) :data) nil)))))
      (setq a2ui-emacs-test--canvas nil a2ui-emacs-test--refreshed nil)
      (a2ui-vui-test--with-surface (session buffer messages)
        (should (string-search "▁▅ █" (a2ui-vui-test--text buffer)))
        (should-not (a2ui-emacs-test--sparkline-canvases)))
      (setq a2ui-emacs-test--canvas t a2ui-emacs-sparkline-style 'text)
      (a2ui-vui-test--with-surface (session buffer messages)
        (should (string-search "▁▅ █" (a2ui-vui-test--text buffer)))
        (should-not (a2ui-emacs-test--sparkline-canvases)))
      (should-not a2ui-emacs-test--refreshed))))

(ert-deftest a2ui-emacs-sparkline-pixels-table ()
  ;; A 50-row table updating once a second keeps its text: each cell
  ;; keeps its canvas, which is repainted.
  (a2ui-emacs-test--with-sparklines
    (cl-flet ((data (tick)
                (format "{\"r\":[%s]}"
                        (mapconcat (lambda (i)
                                     (format "{\"pod\":\"pod-%d\",\"trend\":[%s]}" i
                                             (mapconcat (lambda (j) (number-to-string (% (* (+ i j tick) 7) 11)))
                                                        (number-sequence 0 9) ",")))
                                   (number-sequence 1 50) ","))))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    "[{\"id\":\"root\",\"component\":\"Table\",\"rows\":{\"path\":\"/r\"},\"selectable\":\"single\",\"selection\":{\"path\":\"/sel\"},\"rowKey\":\"pod\",\"columns\":[{\"label\":\"Pod\",\"key\":\"pod\"},{\"label\":\"Trend\",\"key\":\"trend\",\"display\":\"sparkline\",\"min\":0,\"max\":10}]}]"
                                                    (data 0)
                                                    a2ui-emacs-catalog-id))
        (let* ((surface (a2ui-session-surface session "s"))
               (specs (a2ui-emacs-test--sparkline-canvases))
               (text (a2ui-vui-test--text buffer))
               (pixels (mapcar (lambda (s) (copy-sequence (plist-get (cdr s) :data))) specs)))
          (should (= (length specs) 50))
          (should (= (length (delete-dups (copy-sequence specs))) 50))
          (should (= (length a2ui-emacs-test--refreshed) 50))
          (dolist (tick '(1 2 3))
            (setq a2ui-emacs-test--refreshed nil)
            (a2ui-set surface "/r" (gethash "r" (a2ui-json-parse (data tick))))
            (a2ui-vui-test--settle buffer)
            (should (equal (a2ui-vui-test--text buffer) text))
            (should (equal (a2ui-emacs-test--sparkline-canvases) specs))
            (should (cl-every #'eq (a2ui-emacs-test--sparkline-canvases) specs))
            (should (= (length a2ui-emacs-test--refreshed) 50)))
          (should-not (equal (mapcar (lambda (s) (plist-get (cdr s) :data)) specs) pixels))
          ;; A selected row keeps its canvas.
          (a2ui-set surface "/sel" "pod-3")
          (a2ui-vui-test--settle buffer)
          (should (cl-every #'eq (a2ui-emacs-test--sparkline-canvases) specs)))))))

;;;; Diagram

(defconst a2ui-emacs-test--diagram-svg
  "<svg width=\"62pt\" height=\"116pt\"\n viewBox=\"0.00 0.00 62.00 116.00\" xmlns=\"http://www.w3.org/2000/svg\">\n<g/>\n</svg>\n"
  "The SVG of the canned two-node diagram.")

(defconst a2ui-emacs-test--diagram-map
  "<map id=\"%1\" name=\"%1\">\n<area shape=\"rect\" id=\"node1\" href=\"build\" title=\"Build it\" alt=\"\" coords=\"0,0,62,36\"/>\n<area shape=\"rect\" id=\"node2\" href=\"test\" title=\"test\" alt=\"\" coords=\"0,80,62,116\"/>\n</map>\n"
  "The image map of the canned two-node diagram.")

(defun a2ui-emacs-test--diagram-components (source &optional extra)
  "Return components of a surface with one Diagram of SOURCE (JSON).
EXTRA, JSON text, is added to the Diagram's props."
  (format "[{\"id\":\"root\",\"component\":\"Diagram\",\"source\":%s,\"action\":{\"event\":{\"name\":\"open\",\"context\":{\"view\":\"pipeline\"}}}%s}]"
          source (if extra (concat "," extra) "")))

(defmacro a2ui-emacs-test--with-diagram (spec &rest body)
  "Run BODY with a fresh diagram cache holding the canned drawing.
SPEC is (SOURCE): the canned drawing is SOURCE drawn with the current
theme.  dot is never run: `a2ui-diagram--start' fails the test."
  (declare (indent 1))
  `(let ((a2ui-diagram--cache (make-hash-table :test 'equal))
         (a2ui-diagram--lru nil)
         (a2ui-diagram--jobs (make-hash-table :test 'equal))
         (a2ui-diagram--queue nil)
         (a2ui-diagram--running 0)
         (a2ui-diagram-runs 0)
         (a2ui-emacs--diagram-images (make-hash-table :test 'equal)))
     (cl-letf (((symbol-function 'a2ui-diagram-program) (lambda () "/fake/dot"))
               ((symbol-function 'a2ui-diagram--start)
                (lambda (&rest _) (ert-fail "dot must not run"))))
       (when ,(car spec)
         (a2ui-diagram--remember (a2ui-diagram-key ,(car spec) (a2ui-emacs--diagram-args))
                                 (list :svg a2ui-emacs-test--diagram-svg :width 62.0 :height 116.0
                                       :areas (a2ui-diagram-parse-map a2ui-emacs-test--diagram-map))))
       ,@body)))

(defun a2ui-emacs-test--area-point (area)
  "Return (X . Y) inside the image map AREA, a rect."
  (pcase-let ((`((rect (,x0 . ,y0) . (,x1 . ,y1)) . ,_) area))
    (cons (/ (+ x0 x1) 2) (/ (+ y0 y1) 2))))

(ert-deftest a2ui-emacs-diagram-validation ()
  ;; A literal source is checked when it arrives: a local file read by
  ;; an attribute is refused before dot could run.
  (a2ui-emacs-test--with-diagram (nil)
    (let* ((a2ui-tools-host-functions nil)
           (host (a2ui-tools-host-create :name "test"))
           (result nil))
      (a2ui-tools-call host "render_a2ui"
                       (a2ui-json-parse "{\"surfaceId\":\"d\",\"components\":[{\"id\":\"root\",\"component\":\"Diagram\",\"language\":\"d2\",\"source\":\"digraph {\\n a [image=\\\"/etc/passwd\\\"]; b [shape=epsf, shapefile=\\\"/etc/hosts\\\"] }\"}]}")
                       (lambda (r) (setq result (a2ui-json-parse r))))
      (should (equal (gethash "status" result) "invalid"))
      (should (equal (append (gethash "errors" result) nil)
                     '("VALIDATION_FAILED /components/0/language: language \"d2\" is not supported yet; use \"dot\" (Graphviz)"
                       "VALIDATION_FAILED /components/0/source: line 2: Graphviz attribute \"image\" is not allowed: it reads files; draw with labels, shapes and colours instead"
                       "VALIDATION_FAILED /components/0/source: line 2: Graphviz shape \"epsf\" is not allowed: it reads a file"
                       "VALIDATION_FAILED /components/0/source: line 2: Graphviz attribute \"shapefile\" is not allowed: it reads files; draw with labels, shapes and colours instead")))
      (should-not (a2ui-surface-component (a2ui-session-surface (a2ui-tools-host-session host) "d") "root"))
      (should (= a2ui-diagram-runs 0)))))

(ert-deftest a2ui-emacs-diagram-bound-source-refused ()
  ;; A bound source is checked when it is drawn, and dot never sees it.
  (a2ui-emacs-test--with-diagram (nil)
    (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                  (a2ui-emacs-test--diagram-components "{\"path\":\"/g\"}")
                                                  "{\"g\":\"digraph { a [label=\\\"image\\\", image=\\\"/etc/passwd\\\"] }\"}"
                                                  a2ui-emacs-catalog-id))
      (let ((text (a2ui-vui-test--text buffer)))
        (should (string-search "line 1: Graphviz attribute \"image\" is not allowed: it reads files" text))
        (should (string-search "digraph { a [label=\"image\", image=\"/etc/passwd\"] }" text)))
      (should (equal (mapcar (lambda (e) (gethash "path" e)) (a2ui-vui-test--errors))
                     '("/components/root/source")))
      (should (= a2ui-diagram-runs 0)))))

(ert-deftest a2ui-emacs-diagram-image-and-click ()
  (a2ui-emacs-test--with-diagram ("digraph { build -> test }")
    (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'always))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    (a2ui-emacs-test--diagram-components
                                                     "\"digraph { build -> test }\"" "\"width\":124")
                                                    nil a2ui-emacs-catalog-id))
        (let ((surface (a2ui-session-surface session "s")))
          (should (vui-goto-key "root@"))
          (let* ((image (get-text-property (point) 'display))
                 (props (cdr image))
                 (map (plist-get props :map))
                 (keymap (get-text-property (point) 'keymap))
                 (scale (image-compute-scaling-factor image-scaling-factor)))
            (should (eq (plist-get props :type) 'svg))
            (should (equal (plist-get props :scale) 1))
            (should (equal (plist-get props :original-map) map))
            (should (= (length map) 2))
            (should (equal (cdr (car map)) '(a2ui-diagram (help-echo "Build it" pointer hand))))
            ;; 124 pixels wide: the map is scaled from the viewBox's 62.
            (should (equal (car (nth 1 map))
                           (a2ui-diagram-scale-shape '(rect (0 . 80) . (62 . 116)) (/ (round (* 124 scale)) 62.0))))
            (should (string-search (format "width=\"%d\"" (round (* 124 scale))) (plist-get props :data)))
            ;; A click on a node sends its id.
            (let ((xy (a2ui-emacs-test--area-point (nth 1 map))))
              (funcall (lookup-key keymap [a2ui-diagram mouse-1])
                       `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0) nil ,xy (10 . 10)))))
            ;; A click between nodes does nothing.
            (funcall (lookup-key keymap [mouse-1])
                     `(mouse-1 (,(selected-window) ,(point) (0 . 0) 0 nil ,(point) (0 . 0) nil (1 . 1000) (10 . 10))))
            (let ((actions (a2ui-vui-test--actions)))
              (should (= (length actions) 1))
              (should (equal (gethash "name" (car actions)) "open"))
              (should (equal (a2ui-json-encode (gethash "context" (car actions)))
                             "{\"view\":\"pipeline\",\"nodeId\":\"test\"}")))
            (should (eql (a2ui-vui-local surface "root@/focus" nil) 1))
            ;; The focused node is outlined.
            (a2ui-vui-test--settle buffer)
            (should (vui-goto-key "root@"))
            (should (string-search "<polygon fill=\"none\" stroke="
                                   (plist-get (cdr (get-text-property (point) 'display)) :data)))))))))

(ert-deftest a2ui-emacs-diagram-keyboard ()
  (a2ui-emacs-test--with-diagram ("digraph { build -> test }")
    (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'always))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    (a2ui-emacs-test--diagram-components "\"digraph { build -> test }\"")
                                                    nil a2ui-emacs-catalog-id))
        (let ((surface (a2ui-session-surface session "s")))
          (cl-flet ((key (k)
                      (a2ui-vui-test--settle buffer)
                      (should (vui-goto-key "root@"))
                      (let ((messages nil))
                        (cl-letf (((symbol-function 'message)
                                   (lambda (fmt &rest args) (push (apply #'format-message fmt args) messages))))
                          (call-interactively (lookup-key (get-text-property (point) 'keymap) (kbd k))))
                        (car messages)))
                    (focus () (a2ui-vui-local surface "root@/focus" nil)))
            ;; RET with nothing focused focuses the first node.
            (a2ui-vui-test--press "root@")
            (should (eql (focus) 0))
            (should-not (a2ui-vui-test--actions))
            (should (equal (key "n") "test"))
            (should (eql (focus) 1))
            (key "<right>")
            (should (eql (focus) 1))
            (should (equal (key "p") "Build it"))
            (key "<left>")
            (should (eql (focus) 0))
            (a2ui-vui-test--settle buffer)
            (a2ui-vui-test--press "root@")
            (should (equal (gethash "nodeId" (gethash "context" (car (a2ui-vui-test--actions))))
                           "build"))))))))

(ert-deftest a2ui-emacs-diagram-fallback ()
  ;; Without SVG: the source as Code, then a button per node.
  (a2ui-emacs-test--with-diagram ("digraph { build -> test }")
    (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'ignore))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    (a2ui-emacs-test--diagram-components "\"digraph { build -> test }\"")
                                                    nil a2ui-emacs-catalog-id))
        (should (string-search "digraph { build -> test }\nNodes:\nbuild\ntest" (a2ui-vui-test--text buffer)))
        (should-not (get-text-property (point-min) 'display))
        (a2ui-vui-test--press "root@/node/1")
        (should (equal (gethash "nodeId" (gethash "context" (car (a2ui-vui-test--actions)))) "test"))
        (should-not (a2ui-vui-test--errors)))))
  ;; Without an action the nodes are plain names; while dot runs, the
  ;; source shows with a note.
  (a2ui-emacs-test--with-diagram (nil)
    (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'ignore)
              ((symbol-function 'a2ui-diagram--start) #'ignore))
      (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                    "[{\"id\":\"root\",\"component\":\"Diagram\",\"source\":\"digraph { x }\"}]"
                                                    nil a2ui-emacs-catalog-id))
        (should (string-search "digraph { x }\nDrawing diagram…" (a2ui-vui-test--text buffer)))))))

(ert-deftest a2ui-emacs-diagram-missing-dot ()
  (let ((a2ui-diagram--found nil)
        (a2ui-diagram-dot-program "a2ui-no-such-dot-program"))
    (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                  (a2ui-emacs-test--diagram-components "\"digraph { a -> b }\"")
                                                  nil a2ui-emacs-catalog-id))
      (should (string-search (concat a2ui-diagram-missing-text "\ndigraph { a -> b }")
                             (a2ui-vui-test--text buffer)))
      (should (a2ui-emacs-test--face-at "Graphviz" 'a2ui-error))
      (should (equal (mapcar (lambda (e) (list (gethash "path" e) (gethash "message" e))) (a2ui-vui-test--errors))
                     (list (list "/components/root/source" a2ui-diagram-missing-message)))))))

(ert-deftest a2ui-emacs-diagram-dot-fails-late ()
  ;; dot fails after the render: the error shows in place and goes to
  ;; the agent once; the same Diagram sent again reports it again.
  (let* ((script (make-temp-file "a2ui-fake-dot-" nil ".sh"
                                 "#!/bin/sh\necho 'Error: syntax error in line 1 near }' >&2\nexit 1\n"))
         (a2ui-diagram-dot-program script)
         (a2ui-diagram--found nil)
         (a2ui-diagram--cache (make-hash-table :test 'equal))
         (a2ui-diagram--lru nil)
         (a2ui-diagram--jobs (make-hash-table :test 'equal))
         (a2ui-diagram--queue nil)
         (a2ui-diagram--running 0)
         (components (a2ui-emacs-test--diagram-components "\"digraph { a -> }\"")))
    (set-file-modes script #o755)
    (unwind-protect
        (a2ui-vui-test--with-surface (session buffer (a2ui-vui-test--surface-messages
                                                      components nil a2ui-emacs-catalog-id))
          (let ((deadline (+ (float-time) 10)))
            (while (and (> (hash-table-count a2ui-diagram--jobs) 0) (< (float-time) deadline))
              (accept-process-output nil 0.02)))
          (a2ui-vui-test--settle buffer)
          (should (string-search "dot failed:\nError: syntax error in line 1 near }\ndigraph { a -> }"
                                 (a2ui-vui-test--text buffer)))
          (let ((expected '(("/components/root/source" "dot failed: Error: syntax error in line 1 near }")))
                (errors (lambda () (mapcar (lambda (e) (list (gethash "path" e) (gethash "message" e)))
                                           (a2ui-vui-test--errors)))))
            (should (equal (funcall errors) expected))
            (a2ui-surface-refresh)
            (a2ui-vui-test--settle buffer)
            (should (equal (funcall errors) expected))
            (a2ui-apply-message session (format "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":%s}}"
                                                components))
            (a2ui-vui-test--settle buffer)
            (should (equal (funcall errors) (append expected expected)))))
      (delete-file script))))

;;;; Catalog

(ert-deftest a2ui-emacs-catalog-is-a-superset ()
  (let* ((session (a2ui-session-create :catalogs '(emacs)))
         (sent nil))
    (setf (a2ui-session-send-action-fn session) (lambda (m _) (push m sent)))
    (a2ui-apply-message session (format "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":%S}}"
                                        a2ui-emacs-catalog-id))
    (a2ui-apply-message session "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"call\":\"formatString\",\"args\":{\"value\":\"n=${/n}\"}}},{\"id\":\"t\",\"component\":\"Tabs\",\"tabs\":[{\"title\":\"A\",\"child\":\"d\"}]},{\"id\":\"d\",\"component\":\"Diff\",\"diff\":\"\"},{\"id\":\"b\",\"component\":\"Blink\"}]}}")
    (let ((surface (a2ui-session-surface session "s")))
      ;; Basic components and functions work beside the Emacs ones.
      (a2ui-set surface "/n" 3)
      (should (equal (a2ui-resolve-prop (a2ui-surface-component surface "root") "text" surface) "n=3"))
      (should (a2ui-surface-component surface "d"))
      (should (a2ui-surface-component surface "t"))
      (should-not (a2ui-surface-component surface "b"))
      (should (string-match-p "Unknown component type Blink"
                              (gethash "message" (gethash "error" (car sent))))))))

(ert-deftest a2ui-emacs-digest ()
  (let ((basic (a2ui-catalog-digest (a2ui-catalog 'basic)))
        (emacs (a2ui-catalog-digest (a2ui-catalog 'emacs))))
    (should (string-match-p "^Table: columns:" emacs))
    (should (string-match-p "^TextField: label:str" emacs))
    (should (string-match-p "^Tabs: tabs:\\[{title:str child:id}]  (only the selected" emacs))
    (should (string-match-p "^Modal: trigger:id content:id  (" emacs))
    (should (string-match-p "^Functions: required(value:any)" emacs))
    (should (string-match-p (concat "^" (regexp-quote "Chart: spec:{mark|layer,encoding,data?,transform?,title?} data?:path|[objects] ")) emacs))
    (should (string-match-p "clicking a mark sends action with context.datum)$" emacs))
    (should (string-match-p "Sparkline, Chart, Heatmap and Diagram" emacs))
    (should (string-match-p
             (concat "^" (regexp-quote "Heatmap: values:path|[[numbers]] min?:num max?:num columns?:strs rows?:strs title?:str width?:num height?:num action?:action  (a grid of numbers drawn as coloured cells, row 0 at the top: matrices, occupancy, spectrograms; up to 250000 cells; null is a gap; colours come from the theme; clicking a cell sends action with context.cell {row,column,value})") "$")
             emacs))
    (should (string-match-p (concat "^" (regexp-quote "Diagram: source:str language?:dot width?:num action?:action  (a Graphviz graph")) emacs))
    (should (string-match-p "clicking a node sends action with context.nodeId)$" emacs))
    (let ((diagram (gethash "Diagram" (gethash "components" (a2ui-catalog-schema (a2ui-catalog 'emacs))))))
      (should diagram)
      (should (equal (gethash "required" (car (last (append (gethash "allOf" diagram) nil))))
                     ["component" "source"])))
    (let ((chart (gethash "Chart" (gethash "components" (a2ui-catalog-schema (a2ui-catalog 'emacs))))))
      (should chart)
      (should (equal (gethash "required" (car (last (append (gethash "allOf" chart) nil))))
                     ["component" "spec"])))
    ;; A digest is several times smaller than the schema it describes.
    (dolist (c '(basic emacs))
      (should (< (* 5 (length (a2ui-catalog-digest (a2ui-catalog c))))
                 (length (a2ui-json-encode (gethash "components" (a2ui-catalog-schema (a2ui-catalog c))))))))
    (should (< (length basic) (length emacs)))))

(ert-deftest a2ui-emacs-top-catalogs ()
  (let ((session (a2ui-session-create :catalogs '(basic emacs))))
    (should (equal (mapcar #'a2ui-catalog-name (a2ui-session-top-catalogs session)) '(emacs)))))

(provide 'a2ui-emacs-test)
;;; a2ui-emacs-test.el ends here
