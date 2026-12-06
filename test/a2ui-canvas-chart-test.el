;;; a2ui-canvas-chart-test.el --- Tests for Charts, Heatmaps and Diagrams on the canvas -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for section 9 of docs/canvas-renderer.md: the interpreter
;; that turns a chart scene into draw ops, dense `marks', the Heatmap's
;; `image' op, Diagrams as `svg' ops or native image lines, hit
;; testing, keys and clicks.  Most run without the native module and
;; without a display, with the stubs of test/a2ui-canvas-view-test.el.
;; The tests at the end paint with the module, and skip without it
;; (or without librsvg, for SVG).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui)
(require 'a2ui-canvas)
(require 'a2ui-chart-test)
(require 'a2ui-canvas-view-test)
(require 'a2ui-canvas-input-test)

(defconst a2ui-canvas-chart-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst a2ui-canvas-chart-test--fonts
  '(:prose ("Sans" normal normal 14) :code ("Mono" normal normal 13))
  "The fonts of the test layouts.")

(defconst a2ui-canvas-chart-test--module-ops
  '(rect rrect line path text marks gradient image svg clip unclip translate untranslate)
  "The ops the module paints.")

(defmacro a2ui-canvas-chart-test--in-layout (&rest body)
  "Run BODY as inside a layout, with the fake measurer and test fonts."
  (declare (indent 0) (debug t))
  `(let ((a2ui-canvas-layout--measure (a2ui-canvas-layout-fixed-measurer))
         (a2ui-canvas-layout--theme a2ui-canvas-layout-default-theme)
         (a2ui-canvas-layout--fonts a2ui-canvas-chart-test--fonts))
     ,@body))

(defun a2ui-canvas-chart-test--leaves (nodes)
  "Return how many drawing nodes NODES hold, groups and definitions aside."
  (let ((n 0))
    (dolist (node nodes n)
      (pcase (dom-tag node)
        ('g (cl-incf n (a2ui-canvas-chart-test--leaves (dom-children node))))
        ((or 'clipPath 'linearGradient 'defs) nil)
        (_ (cl-incf n))))))

(defun a2ui-canvas-chart-test--scene-ops (scene)
  "Return the (BOX . OP) entries of SCENE's nodes, as a layout makes them."
  (a2ui-canvas-chart-test--in-layout
    (a2ui-canvas-layout-chart-ops (plist-get scene :nodes)
                                  (list :fill (plist-get scene :fg) :font-size 11
                                        :font-family "Sans"))))

(defun a2ui-canvas-chart-test--kind (entry)
  "Return the kind of op of ENTRY, a (BOX . OP)."
  (aref (cdr entry) 0))

;;;; The interpreter

(ert-deftest a2ui-canvas-chart-one-op-per-node ()
  ;; Every golden chart gives one op per node of its scene, of the
  ;; kinds the module paints, inside the box of the scene.
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((car golden) :prefix "Golden: ")
      (let* ((scene (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)))
             (ops (a2ui-canvas-chart-test--scene-ops scene))
             (drawing (seq-remove (lambda (e) (memq (a2ui-canvas-chart-test--kind e) '(clip unclip)))
                                  ops)))
        (should (= (length drawing) (a2ui-canvas-chart-test--leaves (plist-get scene :nodes))))
        (should (= (seq-count (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'clip)) ops)
                   (seq-count (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'unclip)) ops)))
        (dolist (entry ops)
          (should (memq (a2ui-canvas-chart-test--kind entry) a2ui-canvas-chart-test--module-ops))
          (let ((box (car entry)))
            (should (>= (aref box 2) 0))
            (should (>= (aref box 3) 0))
            (should (< (aref box 0) (plist-get scene :width)))
            (should (< (aref box 1) (plist-get scene :height)))))))))

(ert-deftest a2ui-canvas-chart-op-fields ()
  (let* ((golden (assoc "bar" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)))
         (ops (a2ui-canvas-chart-test--scene-ops scene))
         (texts (seq-filter (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'text)) ops)))
    ;; A bar is a rect in the series colour, opaque.
    (should (member '([48.55 184.32 78.26 13.68] . [rect 48.55 184.32 78.26 13.68 #xFF7B2FBF]) ops))
    ;; A gridline is a line, its box as thick as its stroke.
    (should (member '([43.7 197.5 348.8 1.0] . [line 44.2 198 392 198 #xFFE4E4E4 1]) ops))
    ;; The label "lint" is anchored in the middle at x 87.68, its
    ;; baseline at y 212.8: 4 characters of 5 px, a baseline of 11.
    (let ((lint (seq-find (lambda (e) (equal (aref (cdr e) 6) "lint")) texts)))
      (should (equal (cdr lint) [text 77.68 201.8 0 "Sans 11px" #xFF1A1A1A "lint"]))
      (should (equal (car lint) [77.68 201.8 20 13])))
    ;; The title is bold and larger; the y axis title is turned.
    (let ((title (seq-find (lambda (e) (equal (aref (cdr e) 6) "Builds by stage")) texts))
          (axis (seq-find (lambda (e) (equal (aref (cdr e) 6) "minutes")) texts)))
      (should (equal (aref (cdr title) 4) "Sans Bold 13px"))
      (should (= (length (cdr title)) 7))
      (should (equal (aref (cdr axis) 7) -90))
      ;; 7 characters, 35 px wide, turned about 16.8 115.9: the box is
      ;; 13 px wide and 35 px high, centred on the anchor.
      (pcase-let ((`[,x ,y ,w ,h] (car axis)))
        (should (< (abs (- x (- 16.8 11))) 1e-9))
        (should (< (abs (- w 13)) 1e-9))
        (should (< (abs (- h 35)) 1e-9))
        (should (< (abs (- (+ y (/ h 2)) 115.9)) 1e-9))))))

(ert-deftest a2ui-canvas-chart-gradient ()
  ;; The ramp legend's rect, filled with a gradient, is one gradient
  ;; op from the bottom (offset 0) to the top.
  (let* ((golden (assoc "heatmap" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)))
         (ops (a2ui-canvas-chart-test--scene-ops scene))
         (gradients (seq-filter (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'gradient)) ops)))
    (should (= (length gradients) 1))
    (pcase-let ((`[gradient ,x ,y ,w ,h ,stops ,x1 ,y1 ,x2 ,y2] (cdr (car gradients))))
      (should (equal (list x y w h) '(286.4 28.9 10 100)))
      (should (equal (list x1 y1 x2 y2) '(0 1 0 0)))
      (should (= (length stops) 18))
      (should (equal (seq-take stops 2) [0.0 #xFFEBE0F5]))
      (should (equal (seq-subseq stops 16) [1.0 #xFF7B2FBF])))))

(ert-deftest a2ui-canvas-chart-clip-groups ()
  ;; A group with a clip path gives a clip and an unclip around its
  ;; children, whose boxes are cut to the clip.
  (let* ((nodes (list (dom-node 'clipPath '((id . "c")) (dom-node 'rect '((x . "10") (y . "10") (width . "50") (height . "20"))))
                      (dom-node 'g '((clip-path . "url(#c)"))
                                (dom-node 'rect '((x . "0") (y . "0") (width . "100") (height . "100") (fill . "#ff0000")))
                                (dom-node 'circle '((cx . "200") (cy . "200") (r . "5") (fill . "#00ff00"))))))
         (ops (a2ui-canvas-chart-test--in-layout (a2ui-canvas-layout-chart-ops nodes))))
    (should (equal (mapcar #'a2ui-canvas-chart-test--kind ops) '(clip rect rrect unclip)))
    (should (equal (car (nth 0 ops)) [10 10 50 20]))
    (should (equal (cdr (nth 0 ops)) [clip 10 10 50 20]))
    (should (equal (car (nth 1 ops)) [10 10 50 20]))
    (should (equal (car (nth 3 ops)) [10 10 50 20]))
    ;; Outside the clip: an empty box at its corner.
    (should (= (aref (car (nth 2 ops)) 2) 0))
    (should (= (aref (car (nth 2 ops)) 3) 0)))
  ;; Nodes outside the vocabulary, and paths with relative commands,
  ;; are errors, not dropped marks.
  (a2ui-canvas-chart-test--in-layout
    (should-error (a2ui-canvas-layout-chart-ops (list (dom-node 'ellipse '((rx . "3")))))
                  :type 'a2ui-chart-error)
    (should-error (a2ui-canvas-layout-chart-ops (list (dom-node 'path '((d . "m 1 1 l 2 2")))))
                  :type 'a2ui-chart-error))
  ;; A path's implicit linetos and its curves are read.
  (let ((op (cdr (car (a2ui-canvas-chart-test--in-layout
                        (a2ui-canvas-layout-chart-ops
                         (list (dom-node 'path '((d . "M1,2 3,4 C 5 6 7 8 9 10 Z") (stroke . "#000000"))))))))))
    (should (equal (aref op 1) [M 1 2 L 3 4 C 5 6 7 8 9 10 Z]))))

(defun a2ui-canvas-chart-test--points (n)
  "Return the JSON rows of N points."
  (format "[%s]" (mapconcat (lambda (i) (format "{\"x\": %d, \"y\": %d}" i (% (* i 7) 23)))
                            (number-sequence 1 n) ",")))

(ert-deftest a2ui-canvas-chart-dense-marks ()
  ;; 200 filled points are one `marks' op of dots; 120 bars one of bars.
  (let* ((scene (a2ui-chart-test--scene
                 "{\"mark\": {\"type\": \"point\", \"filled\": true},
                   \"encoding\": {\"x\": {\"field\": \"x\", \"type\": \"quantitative\"},
                                  \"y\": {\"field\": \"y\", \"type\": \"quantitative\"}}}"
                 (a2ui-canvas-chart-test--points 200)))
         (ops (a2ui-canvas-chart-test--scene-ops scene))
         (marks (seq-filter (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'marks)) ops)))
    (should (= (length marks) 1))
    (pcase-let ((`[marks ,kind ,colour ,r ,coords ,_stroke ,_width] (cdr (car marks))))
      (should (eq kind 'dot))
      (should (integerp colour))
      (should (> r 0))
      (should (= (length coords) 400)))
    (should-not (seq-find (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'rrect)) ops))
    (should (= (length ops) (- (a2ui-canvas-chart-test--leaves (plist-get scene :nodes)) 199))))
  (let* ((scene (a2ui-chart-test--scene
                 "{\"mark\": \"bar\",
                   \"encoding\": {\"x\": {\"field\": \"x\", \"type\": \"ordinal\"},
                                  \"y\": {\"field\": \"y\", \"type\": \"quantitative\"}}}"
                 (a2ui-canvas-chart-test--points 120) 1200 300))
         (ops (a2ui-canvas-chart-test--scene-ops scene))
         (marks (seq-filter (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'marks)) ops)))
    (should (= (length marks) 1))
    (should (eq (aref (cdr (car marks)) 1) 'bar))
    (should (= (length (aref (cdr (car marks)) 4)) 480)))
  ;; Under the threshold, every mark is an op of its own.
  (let* ((a2ui-canvas-dense-marks 1000)
         (scene (a2ui-chart-test--scene
                 "{\"mark\": {\"type\": \"point\", \"filled\": true},
                   \"encoding\": {\"x\": {\"field\": \"x\", \"type\": \"quantitative\"},
                                  \"y\": {\"field\": \"y\", \"type\": \"quantitative\"}}}"
                 (a2ui-canvas-chart-test--points 200))))
    (should (= (seq-count (lambda (e) (eq (a2ui-canvas-chart-test--kind e) 'rrect))
                          (a2ui-canvas-chart-test--scene-ops scene))
               200))))

;;;; Charts on a surface

(defun a2ui-canvas-chart-test--messages (components &optional data)
  "Return the messages of surface \"s\" in the Emacs catalog.
COMPONENTS and DATA are JSON text."
  (append
   (list (a2ui-canvas-view-test--message "createSurface" (format "\"catalogId\":%S" a2ui-emacs-catalog-id))
         (a2ui-canvas-view-test--message "updateComponents" (concat "\"components\":" components)))
   (and data (list (a2ui-canvas-view-test--message "updateDataModel" (concat "\"value\":" data))))))

(defun a2ui-canvas-chart-test--chart (spec rows &optional extra)
  "Return components: a Text, then Chart \"c\" of SPEC over ROWS, JSON text.
EXTRA, JSON text, is added to the Chart's props."
  (format "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t\",\"c\"]},
            {\"id\":\"t\",\"component\":\"Text\",\"text\":\"Above the chart\"},
            {\"id\":\"c\",\"component\":\"Chart\",\"spec\":%s,\"data\":%s,\"width\":400,\"height\":240,
             \"action\":{\"event\":{\"name\":\"pick\"}}%s}]"
          spec (or rows "null") (if extra (concat "," extra) "")))

(defun a2ui-canvas-chart-test--node (view id)
  "Return the node of VIEW of component ID, outside any template."
  (a2ui-canvas-layout-find (plist-get (a2ui-canvas-view-layout view) :root) (concat id "@")))

(defmacro a2ui-canvas-chart-test--with-view (spec &rest body)
  "Run BODY with VIEW showing MESSAGES, as `a2ui-canvas-input-test--with-view'.
SPEC is (VIEW MESSAGES-FORM).  Times are read in UTC, as the chart
goldens are."
  (declare (indent 1) (debug t))
  `(let ((a2ui-time-zone t))
     (a2ui-canvas-input-test--with-view ,spec ,@body)))

(defun a2ui-canvas-chart-test--event (view kind x y)
  "Return a mouse event of KIND at surface pixel X Y of VIEW.
Its posn is on the strip or native line that holds Y."
  (let* ((index (a2ui-canvas--strip-index view y))
         (strip (and index (aref (a2ui-canvas-view-strips view) index)))
         (dx (if (a2ui-canvas--native-p strip) (cdr (nth 2 strip)) 0))
         (spec (car strip)))
    (should strip)
    (list kind (list (selected-window) (point-min) (cons x 0) 0 nil (point-min) '(0 . 0)
                     spec (cons (- x dx) (- y (nth 1 strip))) nil))))

(defun a2ui-canvas-chart-test--strips-meeting (view box)
  "Return the specs of VIEW's canvas strips that BOX meets."
  (let ((top (aref box 1)) (bottom (+ (aref box 1) (aref box 3))) (out nil)
        (strips (a2ui-canvas-view-strips view)))
    (dotimes (i (length strips) (nreverse out))
      (let ((y0 (nth 1 (aref strips i))))
        (when (and (not (a2ui-canvas--native-p (aref strips i)))
                   (< y0 bottom) (> (+ y0 (a2ui-canvas--strip-height view i)) top))
          (push (car (aref strips i)) out))))))

(ert-deftest a2ui-canvas-chart-in-layout ()
  (let ((golden (assoc "bar" a2ui-chart-test--goldens)))
    (a2ui-canvas-chart-test--with-view
        (view (a2ui-canvas-chart-test--messages
               (a2ui-canvas-chart-test--chart (nth 1 golden) (nth 2 golden))))
      (let* ((layout (a2ui-canvas-view-layout view))
             (node (a2ui-canvas-chart-test--node view "c"))
             (box (a2ui-canvas-node-box node))
             (ops (append (plist-get layout :ops) nil))
             (start (cl-position-if (lambda (e) (eq (aref (cdr e) 0) 'translate)) ops))
             (end (cl-position-if (lambda (e) (eq (aref (cdr e) 0) 'untranslate)) ops)))
        (should (equal (a2ui-canvas-node-type node) "Chart"))
        (should (equal (list (aref box 2) (aref box 3)) '(400 240)))
        ;; The chart's ops sit between a translate to its corner and an
        ;; untranslate, with the boxes of the surface.
        (should (equal (cdr (nth start ops)) (vector 'translate (aref box 0) (aref box 1))))
        (should (= (- end start 1)
                   (length (a2ui-canvas-layout--prop node :chart-ops))
                   (a2ui-canvas-chart-test--leaves
                    (plist-get (a2ui-canvas-layout--prop node :scene) :nodes))))
        (cl-loop for (b . op) in (seq-subseq ops (1+ start) end)
                 for (rb . rop) in (a2ui-canvas-layout--prop node :chart-ops)
                 do (should (eq op rop))
                 (should (equal b (a2ui-canvas-layout--offset rb (aref box 0) (aref box 1)))))
        ;; The Chart takes focus.
        (should (equal (assoc "c@" (plist-get layout :interactive)) (list "c@" "Chart" box)))
        ;; A second layout of the same chart reuses its scene.
        (let ((scene (a2ui-canvas-layout--prop node :scene)))
          (a2ui-canvas-render view)
          (should (eq (a2ui-canvas-layout--prop (a2ui-canvas-chart-test--node view "c") :scene)
                      scene)))))))

(ert-deftest a2ui-canvas-chart-messages ()
  ;; A Chart that cannot be drawn shows why, and takes no focus.
  (dolist (case '((nil "Waiting for data…" :shadow)
                  ("{\"rows\": {\"a\": 1}}" "Chart data must be an array of row objects" :error)
                  ("{\"rows\": [{\"a\": 1}, 7]}" "row 1 is a number" :error)))
    (ert-info ((format "%S" case) :prefix "Data: ")
      (a2ui-canvas-chart-test--with-view
          (view (a2ui-canvas-chart-test--messages
                 (a2ui-canvas-chart-test--chart
                  "{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"type\": \"nominal\"},
                     \"y\": {\"field\": \"a\", \"type\": \"quantitative\"}}}"
                  "{\"path\": \"/rows\"}")
                 (nth 0 case)))
        (let ((node (a2ui-canvas-chart-test--node view "c")))
          (should (equal (a2ui-canvas-node-type node) "Text"))
          (should (string-search (nth 1 case) (a2ui-canvas-layout--prop node :string)))
          (should (eq (a2ui-canvas-layout--prop node :colour) (nth 2 case)))
          (should-not (assoc "c@" (plist-get (a2ui-canvas-view-layout view) :interactive))))))))

(ert-deftest a2ui-canvas-chart-hit-matches-chart-hit ()
  ;; At every 5th pixel of each golden chart, the canvas finds the
  ;; datum `a2ui-chart-hit' finds at the same chart pixel.
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((car golden) :prefix "Golden: ")
      (a2ui-canvas-chart-test--with-view
          (view (a2ui-canvas-chart-test--messages
                 (a2ui-canvas-chart-test--chart (nth 1 golden) (nth 2 golden))))
        (let* ((node (a2ui-canvas-chart-test--node view "c"))
               (box (a2ui-canvas-node-box node))
               (spots (plist-get (a2ui-canvas-layout--prop node :scene) :hotspots))
               (hits 0))
          (cl-loop for y from 0 below 240 by 5
                   do (cl-loop for x from 0 below 400 by 5
                               do (let ((want (a2ui-chart-hit spots x y))
                                        (got (a2ui-canvas-datum-at view (+ x (aref box 0))
                                                                   (+ y (aref box 1)))))
                                    (when want (cl-incf hits))
                                    (should (equal got (and want (cons "c@" want)))))))
          ;; The centre of each hotspot is its own datum, or one drawn over it.
          (cl-loop for spot in spots for i from 0
                   do (let ((got (cdr (a2ui-canvas-datum-at view (+ (plist-get spot :x) (aref box 0))
                                                            (+ (plist-get spot :y) (aref box 1))))))
                        (should (equal got (a2ui-chart-hit spots (plist-get spot :x) (plist-get spot :y))))
                        (should (>= got i))))
          ;; Only the rule chart has no data to hit.
          (should (eq (> hits 0) (not (equal (car golden) "rule")))))))))

(ert-deftest a2ui-canvas-chart-click-and-keys ()
  (let ((golden (assoc "bar" a2ui-chart-test--goldens)))
    (a2ui-canvas-chart-test--with-view
        (view (a2ui-canvas-chart-test--messages
               (a2ui-canvas-chart-test--chart (nth 1 golden) (nth 2 golden))))
      (let* ((node (a2ui-canvas-chart-test--node view "c"))
             (box (a2ui-canvas-node-box node))
             (spots (plist-get (a2ui-canvas-layout--prop node :scene) :hotspots))
             (spot (nth 2 spots))
             (x (+ (aref box 0) (plist-get spot :x)))
             (y (+ (aref box 1) (plist-get spot :y))))
        ;; A click on the third bar focuses the chart and that bar, and
        ;; sends the action with its datum.
        (a2ui-canvas-mouse-click (a2ui-canvas-chart-test--event view 'mouse-1 x y))
        (should (equal (a2ui-canvas-view-focus view) "c@"))
        (let ((actions (a2ui-canvas-input-test--actions)))
          (should (= (length actions) 1))
          (should (equal (gethash "name" (car actions)) "pick"))
          (should (equal (a2ui-json-encode (gethash "datum" (gethash "context" (car actions))))
                         "{\"stage\":\"test\",\"minutes\":23}")))
        ;; The focused bar has a ring, painted on the strips it meets.
        (let ((ring (a2ui-canvas-layout-datum-ring node 2 (plist-get (a2ui-canvas-view-theme view) :accent))))
          (should ring)
          (should (member ring (a2ui-canvas--decorations view)))
          (dolist (spec (a2ui-canvas-chart-test--strips-meeting view (car ring)))
            (should (seq-contains-p (nth 2 (seq-find (lambda (s) (eq (car s) spec))
                                                     (a2ui-canvas-view-strips view)))
                                    (cdr ring)))))
        ;; A click between the bars sends nothing.
        (setq a2ui-canvas-input-test--sent nil)
        (a2ui-canvas-mouse-click (a2ui-canvas-chart-test--event view 'mouse-1 (+ (aref box 0) 2)
                                                                (+ (aref box 1) 2)))
        (should-not (a2ui-canvas-input-test--actions))
        ;; The chart's vui keys work while it has focus: n moves to the
        ;; next bar, and RET sends its datum.
        (let ((n (lookup-key (current-local-map) "n")))
          (should (commandp n))
          (call-interactively n))
        (should (= (a2ui-canvas--datum-focus view node) 3))
        (should (member (a2ui-canvas-layout-datum-ring node 3 (plist-get (a2ui-canvas-view-theme view) :accent))
                        (a2ui-canvas--decorations view)))
        (call-interactively (lookup-key (current-local-map) (kbd "<home>")))
        (should (= (a2ui-canvas--datum-focus view node) 0))
        (should (eq (lookup-key (current-local-map) (kbd "RET")) #'a2ui-canvas-activate))
        (a2ui-canvas-activate)
        (should (equal (a2ui-json-encode (gethash "datum" (gethash "context" (car (last (a2ui-canvas-input-test--actions))))))
                       "{\"stage\":\"lint\",\"minutes\":2.5}"))
        ;; TAB still moves the focus, and away from the chart its keys go.
        (should (eq (lookup-key (current-local-map) (kbd "TAB")) #'a2ui-canvas-focus-next))
        (a2ui-canvas-set-focus view nil)
        (should (eq (current-local-map) a2ui-canvas-mode-map))))))

(ert-deftest a2ui-canvas-chart-live-repaints-its-strips ()
  ;; New data repaints the strips the chart covers, and no others.
  (let ((spec "{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"k\", \"type\": \"nominal\", \"sort\": null},
                \"y\": {\"field\": \"v\", \"type\": \"quantitative\"}}}"))
    (a2ui-canvas-chart-test--with-view
        (view (a2ui-canvas-chart-test--messages
               (format "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"a\",\"c\",\"b\",\"d\",\"e\",\"f\"]},
                         {\"id\":\"a\",\"component\":\"Text\",\"text\":\"Above\"},
                         {\"id\":\"c\",\"component\":\"Chart\",\"spec\":%s,\"data\":{\"path\":\"/rows\"},\"height\":120},
                         {\"id\":\"b\",\"component\":\"Text\",\"text\":\"Below 1\"},
                         {\"id\":\"d\",\"component\":\"Text\",\"text\":\"Below 2\"},
                         {\"id\":\"e\",\"component\":\"Text\",\"text\":\"Below 3\"},
                         {\"id\":\"f\",\"component\":\"Text\",\"text\":{\"path\":\"/note\"}}]"
                       spec)
               "{\"rows\": [{\"k\": \"a\", \"v\": 1}, {\"k\": \"b\", \"v\": 2}], \"note\": \"Below 4\"}"))
      (let* ((surface (a2ui-session-surface (a2ui-canvas-view-session view) "s"))
             (box (car (seq-find (lambda (e) (eq (aref (cdr e) 0) 'translate))
                                 (plist-get (a2ui-canvas-view-layout view) :ops))))
             (chart-strips (a2ui-canvas-chart-test--strips-meeting view box)))
        (should (< (length chart-strips) (length (a2ui-canvas-view-strips view))))
        (dolist (rows '("[{\"k\": \"a\", \"v\": 3}, {\"k\": \"b\", \"v\": 2}]"
                        "[{\"k\": \"a\", \"v\": 3}, {\"k\": \"b\", \"v\": 5}, {\"k\": \"c\", \"v\": 4}]"))
          (a2ui-canvas-view-test--reset)
          (a2ui-set surface "/rows" (a2ui-json-parse rows))
          (a2ui-canvas-render view)
          (should a2ui-canvas-view-test--painted)
          (should (cl-subsetp a2ui-canvas-view-test--painted chart-strips :test #'eq)))
        ;; A change below the chart does not repaint it.
        (a2ui-canvas-view-test--reset)
        (a2ui-set surface "/note" "Below, changed")
        (a2ui-canvas-render view)
        (should a2ui-canvas-view-test--painted)
        (should-not (cl-intersection a2ui-canvas-view-test--painted chart-strips :test #'eq))))))

;;;; Heatmap

(ert-deftest a2ui-canvas-heatmap ()
  (a2ui-canvas-chart-test--with-view
      (view (a2ui-canvas-chart-test--messages
             "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"h\"]},
               {\"id\":\"h\",\"component\":\"Heatmap\",\"values\":[[1,2,3,4],[5,6,null,8],[9,10,11,12]],
                \"columns\":[\"a\",\"b\",\"c\",\"d\"],\"title\":\"Load\",\"width\":300,\"height\":200,
                \"action\":{\"event\":{\"name\":\"cell\"}}}]"))
    (let* ((node (a2ui-canvas-chart-test--node view "h"))
           (scene (a2ui-canvas-layout--prop node :scene))
           (box (a2ui-canvas-node-box node))
           (ops (a2ui-canvas-layout--prop node :chart-ops))
           (images (seq-filter (lambda (e) (eq (aref (cdr e) 0) 'image)) ops))
           (canvas (plist-get scene :canvas)))
      (should (equal (a2ui-canvas-node-type node) "Heatmap"))
      ;; The cells are one image op on the scene's canvas rect, painted
      ;; by the chart's own cell code into a raster (a module buffer when
      ;; the module is loaded), and the frame is ops around it.
      (should (= (length images) 1))
      (pcase-let ((`[image ,x ,y ,w ,h ,handle ,radius] (cdr (car images))))
        (should (equal (list x y w h radius)
                       (list (nth 0 canvas) (nth 1 canvas) (- (nth 2 canvas) (nth 0 canvas))
                             (- (nth 3 canvas) (nth 1 canvas)) 0)))
        (unless (featurep 'a2ui-canvas-module)
          (let ((expected (a2ui-raster-create w h)))
            (a2ui-chart-heatmap-paint (plist-put (copy-sequence scene) :mark-nodes nil) expected)
            (should (a2ui-raster-p handle))
            (should (equal (a2ui-raster-pixels handle) (a2ui-raster-pixels expected))))))
      (should (seq-find (lambda (e) (eq (aref (cdr e) 0) 'gradient)) ops))
      (should (seq-find (lambda (e) (and (eq (aref (cdr e) 0) 'text) (equal (aref (cdr e) 6) "Load"))) ops))
      ;; A click on a cell sends it, as `a2ui-chart-heatmap-hit' finds it.
      (let* ((geometry (plist-get scene :heatmap))
             (cx (+ (plist-get geometry :x0) (* 2.5 (plist-get geometry :cw))))
             (cy (+ (plist-get geometry :y0) (* 1.5 (plist-get geometry :ch)))))
        (should (equal (a2ui-canvas-datum-at view (+ (aref box 0) cx) (+ (aref box 1) cy))
                       (cons "h@" (a2ui-chart-heatmap-hit scene cx cy))))
        (a2ui-canvas-mouse-click (a2ui-canvas-chart-test--event
                                  view 'mouse-1 (+ (aref box 0) cx) (+ (aref box 1) cy)))
        (let ((cell (gethash "cell" (gethash "context" (car (a2ui-canvas-input-test--actions))))))
          (should (equal (gethash "row" cell) 1))
          (should (equal (gethash "column" cell) 2))))
      ;; The arrow keys move by cell.
      (call-interactively (lookup-key (current-local-map) (kbd "<right>")))
      (should (= (a2ui-canvas--datum-focus view node) 7)))))

;;;; Diagram

(defconst a2ui-canvas-chart-test--diagram-svg
  "<svg width=\"62pt\" height=\"116pt\"\n viewBox=\"0.00 0.00 62.00 116.00\" xmlns=\"http://www.w3.org/2000/svg\">\n<g/>\n</svg>\n"
  "The SVG of the canned two-node diagram.")

(defconst a2ui-canvas-chart-test--diagram-entry
  (list :svg a2ui-canvas-chart-test--diagram-svg :width 62.0 :height 116.0
        :areas (list (list :id "build" :title "Build it" :shape '(rect (0 . 0) . (62 . 36)))
                     (list :id "test" :title "test" :shape '(rect (0 . 80) . (62 . 116)))))
  "The canned drawing of a two-node diagram.")

(defun a2ui-canvas-chart-test--diagram ()
  "Return components: a Text, Diagram \"g\" with an action, and a Text."
  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t\",\"g\",\"u\"]},
    {\"id\":\"t\",\"component\":\"Text\",\"text\":\"Above\"},
    {\"id\":\"g\",\"component\":\"Diagram\",\"source\":\"digraph { build -> test }\",
     \"action\":{\"event\":{\"name\":\"open\"}}},
    {\"id\":\"u\",\"component\":\"Text\",\"text\":\"Below\"}]")

(defmacro a2ui-canvas-chart-test--with-diagram (spec &rest body)
  "Run BODY with VIEW showing the test Diagram, drawn by SVG-FUNCTION.
SPEC is (VIEW SVG-FUNCTION).  `dot' never runs: the drawing is canned."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'a2ui-diagram-get)
              (lambda (&rest _) a2ui-canvas-chart-test--diagram-entry)))
     (let ((a2ui-canvas-layout-svg-function ,(nth 1 spec)))
       (a2ui-canvas-chart-test--with-view
           (,(car spec) (a2ui-canvas-chart-test--messages (a2ui-canvas-chart-test--diagram)))
         ,@body))))

(defun a2ui-canvas-chart-test--click-node (view key area)
  "Click the middle of AREA, a node of the Diagram KEY of VIEW."
  (pcase-let* ((node (a2ui-canvas-chart-test--node view key))
               (box (a2ui-canvas-node-box node))
               (k (/ (aref box 2) 62.0))
               (`(rect (,x0 . ,y0) . (,x1 . ,y1)) (plist-get area :shape)))
    (a2ui-canvas-mouse-click
     (a2ui-canvas-chart-test--event view 'mouse-1
                                    (+ (aref box 0) (* k (/ (+ x0 x1) 2.0)))
                                    (+ (aref box 1) (* k (/ (+ y0 y1) 2.0)))))))

(ert-deftest a2ui-canvas-diagram-svg ()
  ;; With a module that paints SVG, a Diagram is one svg op, and a
  ;; click on a node sends the node's action.
  (a2ui-canvas-chart-test--with-diagram (view (lambda (svg) (list 'handle svg)))
    (let* ((layout (a2ui-canvas-view-layout view))
           (node (a2ui-canvas-chart-test--node view "g"))
           (box (a2ui-canvas-node-box node))
           (svgs (seq-filter (lambda (e) (eq (aref (cdr e) 0) 'svg)) (plist-get layout :ops))))
      (should (equal (a2ui-canvas-node-type node) "Diagram"))
      (should-not (plist-get layout :slots))
      (should (= (length svgs) 1))
      ;; Its natural size: the viewBox's points as pixels.
      (should (equal (aref box 2) (round (* 62 (/ 4.0 3)))))
      (should (equal (cdr (car svgs))
                     (vector 'svg (aref box 0) (aref box 1) (aref box 2) (aref box 3)
                             (list 'handle (a2ui-diagram-svg a2ui-canvas-chart-test--diagram-entry
                                                             (aref box 2) (aref box 3))))))
      (a2ui-canvas-chart-test--click-node view "g" (nth 1 (plist-get a2ui-canvas-chart-test--diagram-entry :areas)))
      (let ((actions (a2ui-canvas-input-test--actions)))
        (should (= (length actions) 1))
        (should (equal (gethash "name" (car actions)) "open"))
        (should (equal (gethash "nodeId" (gethash "context" (car actions))) "test")))
      (should (= (a2ui-canvas--datum-focus view node) 1))
      ;; p moves to the first node, RET sends it.
      (call-interactively (lookup-key (current-local-map) "p"))
      (a2ui-canvas-activate)
      (should (equal (gethash "nodeId" (gethash "context" (car (last (a2ui-canvas-input-test--actions)))))
                     "build")))))

(ert-deftest a2ui-canvas-diagram-native-line ()
  ;; Without SVG in the module, the Diagram is a native image on a
  ;; line of its own: the strip above ends at its top, the next starts
  ;; at its bottom.
  (a2ui-canvas-chart-test--with-diagram (view (lambda (_svg) nil))
    (let* ((layout (a2ui-canvas-view-layout view))
           (node (a2ui-canvas-chart-test--node view "g"))
           (box (a2ui-canvas-node-box node))
           (slots (plist-get layout :slots))
           (strips (append (a2ui-canvas-view-strips view) nil))
           (native (seq-filter #'a2ui-canvas--native-p strips)))
      (should-not (seq-find (lambda (e) (eq (aref (cdr e) 0) 'svg)) (plist-get layout :ops)))
      (should (= (length slots) 1))
      (should (= (length native) 1))
      (pcase-let ((`(,spec ,y0 ,ops) (car native)))
        (should (eq (plist-get (cdr spec) :type) 'svg))
        (should (equal (plist-get (cdr spec) :data)
                       (a2ui-diagram-svg a2ui-canvas-chart-test--diagram-entry (aref box 2) (aref box 3))))
        ;; Its map gives the nodes' tooltips.
        (should (equal (mapcar (lambda (area) (plist-get (nth 2 area) 'help-echo)) (plist-get (cdr spec) :map))
                       '("Build it" "test")))
        (should (= y0 (aref box 1)))
        (should (equal ops (cons 'native (aref box 0))))
        (let ((i (cl-position (car native) strips)))
          (should (= (+ (nth 1 (nth (1- i) strips)) (a2ui-canvas--strip-height view (1- i))) y0))
          (should (= (nth 1 (nth (1+ i) strips)) (+ y0 (aref box 3))))))
      ;; The heights of all lines add up to the surface's.
      (should (= (cl-loop for i below (length strips) sum (a2ui-canvas--strip-height view i))
                 (plist-get layout :height)))
      ;; The buffer shows it on its own line, after a space to its left.
      (goto-char (point-min))
      (should (text-property-search-forward 'display (car (car native)) #'eq))
      ;; A click on a node of the native image sends its action.
      (a2ui-canvas-chart-test--click-node view "g" (car (plist-get a2ui-canvas-chart-test--diagram-entry :areas)))
      (should (equal (gethash "nodeId" (gethash "context" (car (a2ui-canvas-input-test--actions))))
                     "build"))
      ;; Painting skips the native line.
      (a2ui-canvas-view-test--reset)
      (a2ui-canvas-rebuild view)
      (a2ui-canvas-render view)
      (should (= (length a2ui-canvas-view-test--painted) (1- (length strips))))
      (should-not (memq (car (car native)) a2ui-canvas-view-test--painted)))))

(ert-deftest a2ui-canvas-diagram-waiting ()
  ;; While dot draws, the Diagram says so, and its drawing schedules a
  ;; new render of the view.
  (let ((callback nil))
    (cl-letf (((symbol-function 'a2ui-diagram-get)
               (lambda (_source _args _waiter cb) (setq callback cb) nil)))
      (a2ui-canvas-chart-test--with-view
          (view (a2ui-canvas-chart-test--messages (a2ui-canvas-chart-test--diagram)))
        (let ((node (a2ui-canvas-chart-test--node view "g")))
          (should (equal (a2ui-canvas-node-type node) "Text"))
          (should (equal (a2ui-canvas-layout--prop node :string) "Drawing diagram…"))
          (should-not (assoc "g@" (plist-get (a2ui-canvas-view-layout view) :interactive)))
          (should (functionp callback))
          (should-not (a2ui-canvas-view-timer view))
          (funcall callback)
          (should (a2ui-canvas-view-timer view)))))))

;;;; With the module

(defun a2ui-canvas-chart-test--module-p ()
  "Return non-nil when the canvas module is compiled and loaded."
  (and (a2ui-canvas-module-load t) (a2ui-canvas-module-p)))

(ert-deftest a2ui-canvas-chart-module-paint ()
  ;; A golden chart's ops paint with the module: a bar's middle has
  ;; the bar's colour, and the background stays where nothing is.
  (skip-unless (a2ui-canvas-chart-test--module-p))
  (let* ((golden (assoc "bar" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)))
         (ops (let ((a2ui-canvas-layout--measure #'a2ui-canvas-layout-module-measure)
                    (a2ui-canvas-layout--theme a2ui-canvas-layout-default-theme)
                    (a2ui-canvas-layout--fonts a2ui-canvas-chart-test--fonts))
                (a2ui-canvas-layout-chart-ops (plist-get scene :nodes)
                                              (list :fill (plist-get scene :fg) :font-size 11))))
         (target (a2ui-canvas-buffer 400 240)))
    (should (eq t (a2ui-canvas-paint target 400 240 1
                                     (vconcat (list [rect 0 0 400 240 #xFFFFFFFF]) (mapcar #'cdr ops)))))
    (should (= (a2ui-canvas-pixel target 260 150) #xFF7B2FBF))
    (should (= (a2ui-canvas-pixel target 200 10) #xFFFFFFFF))
    ;; Dense marks and the Heatmap's image paint too.
    (let* ((dense (a2ui-chart-test--scene
                   "{\"mark\": {\"type\": \"point\", \"filled\": true},
                     \"encoding\": {\"x\": {\"field\": \"x\", \"type\": \"quantitative\"},
                                    \"y\": {\"field\": \"y\", \"type\": \"quantitative\"}}}"
                   (a2ui-canvas-chart-test--points 200)))
           (marks (cdr (seq-find (lambda (e) (eq (aref (cdr e) 0) 'marks))
                                 (a2ui-canvas-chart-test--scene-ops dense))))
           (target (a2ui-canvas-buffer 400 240)))
      (should (eq t (a2ui-canvas-paint target 400 240 1 (vector [rect 0 0 400 240 #xFFFFFFFF] marks))))
      (let ((coords (aref marks 4)))
        (should (/= (a2ui-canvas-pixel target (round (aref coords 0)) (round (aref coords 1)))
                    #xFFFFFFFF))))))

(ert-deftest a2ui-canvas-chart-module-diagram ()
  ;; Graphviz's SVG parses and paints in the diagram's box at the
  ;; device scale, and the layout makes it an svg op.
  (skip-unless (and (a2ui-canvas-chart-test--module-p) (a2ui-canvas-module-svg-supported)))
  (let* ((svg (with-temp-buffer
                (insert-file-contents (expand-file-name "golden/diagram/pipeline.svg"
                                                        a2ui-canvas-chart-test--dir))
                (buffer-string)))
         (handle (a2ui-canvas-layout-module-svg svg))
         (size (a2ui-canvas-image-size handle))
         (w (round (car size))) (h (round (cdr size)))
         (target (a2ui-canvas-buffer (* 2 w) (* 2 h))))
    (should handle)
    (should (eq handle (a2ui-canvas-layout-module-svg svg)))
    (should (> w 10))
    (should (eq t (a2ui-canvas-paint target (* 2 w) (* 2 h) 2
                                     (vector `[rect 0 0 ,w ,h #xFFFFFFFF] `[svg 0 0 ,w ,h ,handle]))))
    ;; Something other than the background is painted.
    (should (cl-loop for y below (* 2 h) by 3
                     thereis (cl-loop for x below (* 2 w) by 3
                                      thereis (/= (a2ui-canvas-pixel target x y) #xFFFFFFFF))))
    ;; Text that is no SVG gives no handle, so the Diagram falls back.
    (should-not (a2ui-canvas-layout-module-svg "not svg"))))

(provide 'a2ui-canvas-chart-test)
;;; a2ui-canvas-chart-test.el ends here
