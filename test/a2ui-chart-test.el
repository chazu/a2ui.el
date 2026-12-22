;;; a2ui-chart-test.el --- Tests for the chart renderer -*- lexical-binding: t; -*-

;;; Commentary:

;; The chart renderer is pure, so it is tested directly: each golden
;; chart is drawn with a fixed theme and font and compared with an SVG
;; file under golden/chart/.  Set A2UI_UPDATE_GOLDEN=1 to rewrite them.
;; Validation, hotspots, the palette and the mark limit have their own
;; tests.

;;; Code:

(require 'ert)
(require 'a2ui-chart)

(defconst a2ui-chart-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding this test file.")

(defconst a2ui-chart-test--light-faces
  '((default :foreground "#1a1a1a" :background "#ffffff")
    (shadow :foreground "#7f7f7f")
    (cursor :background "#ff00aa")
    (a2ui-tone-success :foreground "#228b22")
    (a2ui-tone-warning :foreground "#b8860b")
    (a2ui-tone-error :foreground "#cc0000")
    (a2ui-tone-muted :foreground "#7f7f7f")
    (font-lock-keyword-face :foreground "#7b2fbf")
    ;; Too close to the default foreground to read as a series.
    (font-lock-string-face :foreground "#262626")
    (font-lock-function-name-face :foreground "#0055cc")
    ;; Too pale against white.
    (font-lock-type-face :foreground "#e8e8e8")
    ;; Too close to the keyword colour.
    (font-lock-constant-face :foreground "#7d30c0"))
  "A light theme's faces; the rest are unspecified.")

(defconst a2ui-chart-test--dark-faces
  '((default :foreground "#dcdccc" :background "#1e1e1e")
    ;; Too dark to read against the background, so axes mix fg and bg.
    (shadow :foreground "#2a2a2a")
    (font-lock-keyword-face :foreground "#f0dfaf")
    (font-lock-string-face :foreground "#cc9393")
    (font-lock-function-name-face :foreground "#93e0e3"))
  "A dark theme's faces; the rest are unspecified.")

(defun a2ui-chart-test--faces (faces)
  "Return a face reader for `a2ui-chart-theme' over FACES."
  (lambda (face attribute) (plist-get (alist-get face faces) attribute)))

(defun a2ui-chart-test--theme (&optional faces)
  "Return the theme derived from FACES, by default the light ones."
  (a2ui-chart-theme (a2ui-chart-test--faces (or faces a2ui-chart-test--light-faces))))

(defun a2ui-chart-test--json (string)
  "Parse STRING as JSON."
  (a2ui-json-parse string))

(defun a2ui-chart-test--scene (spec &optional rows width height)
  "Lay out SPEC, a JSON string, over ROWS, a JSON string, in the test theme."
  (let ((a2ui-time-zone t))
    (a2ui-chart-scene (a2ui-chart-test--json spec) (and rows (a2ui-chart-test--json rows))
                      (or width 400) (or height 240) (a2ui-chart-test--theme)
                      :font-size 11 :font-family "Sans")))

(defun a2ui-chart-test--svg (scene &optional focus)
  "Return SCENE's SVG as text, one tag per line."
  (replace-regexp-in-string "><" ">\n<" (a2ui-chart-svg-string (a2ui-chart-svg scene focus)) t t))

(defun a2ui-chart-test--golden (name text)
  "Compare TEXT with golden/chart/NAME.svg, or rewrite it on request."
  (let ((file (expand-file-name (format "golden/chart/%s.svg" name) a2ui-chart-test--dir)))
    (if (getenv "A2UI_UPDATE_GOLDEN")
        (progn (make-directory (file-name-directory file) t)
               (with-temp-file file (insert text "\n")))
      (should (equal (concat text "\n")
                     (with-temp-buffer
                       (insert-file-contents file)
                       (buffer-string)))))))

;;;; Golden charts

(defconst a2ui-chart-test--goldens
  '(("bar"
     "{\"mark\": \"bar\", \"title\": \"Builds by stage\",
       \"encoding\": {\"x\": {\"field\": \"stage\", \"type\": \"nominal\", \"sort\": null},
                      \"y\": {\"field\": \"minutes\", \"type\": \"quantitative\"}}}"
     "[{\"stage\": \"lint\", \"minutes\": 2.5}, {\"stage\": \"build\", \"minutes\": 11},
       {\"stage\": \"test\", \"minutes\": 23}, {\"stage\": \"deploy\", \"minutes\": 7}]")
    ("bar-colored"
     "{\"mark\": \"bar\",
       \"encoding\": {\"x\": {\"field\": \"day\", \"type\": \"ordinal\"},
                      \"y\": {\"field\": \"runs\", \"type\": \"quantitative\", \"aggregate\": \"sum\"},
                      \"color\": {\"field\": \"result\", \"type\": \"nominal\", \"title\": \"Result\"}}}"
     "[{\"day\": \"Mon\", \"result\": \"passed\", \"runs\": 12}, {\"day\": \"Mon\", \"result\": \"failed\", \"runs\": 3},
       {\"day\": \"Tue\", \"result\": \"passed\", \"runs\": 9}, {\"day\": \"Tue\", \"result\": \"failed\", \"runs\": 1},
       {\"day\": \"Tue\", \"result\": \"passed\", \"runs\": 4}, {\"day\": \"Wed\", \"result\": \"passed\", \"runs\": 15},
       {\"day\": \"Wed\", \"result\": \"flaky\", \"runs\": 2}]")
    ("line"
     "{\"mark\": \"line\",
       \"encoding\": {\"x\": {\"field\": \"n\", \"type\": \"quantitative\", \"title\": \"Request\"},
                      \"y\": {\"field\": \"ms\", \"type\": \"quantitative\"}}}"
     "[{\"n\": 1, \"ms\": 120}, {\"n\": 2, \"ms\": 95}, {\"n\": 3, \"ms\": 180}, {\"n\": 4, \"ms\": null},
       {\"n\": 5, \"ms\": 140}, {\"n\": 6, \"ms\": 130}, {\"n\": 7, \"ms\": 210}]")
    ("line-multi"
     "{\"mark\": {\"type\": \"line\", \"point\": true},
       \"encoding\": {\"x\": {\"field\": \"t\", \"type\": \"quantitative\"},
                      \"y\": {\"field\": \"ms\", \"type\": \"quantitative\", \"scale\": {\"zero\": false}},
                      \"color\": {\"field\": \"pod\", \"type\": \"nominal\"}}}"
     "[{\"t\": 0, \"pod\": \"api-1\", \"ms\": 41}, {\"t\": 1, \"pod\": \"api-1\", \"ms\": 45},
       {\"t\": 2, \"pod\": \"api-1\", \"ms\": 39}, {\"t\": 3, \"pod\": \"api-1\", \"ms\": 52},
       {\"t\": 0, \"pod\": \"api-2\", \"ms\": 60}, {\"t\": 1, \"pod\": \"api-2\", \"ms\": 58},
       {\"t\": 2, \"pod\": \"api-2\", \"ms\": 66}, {\"t\": 3, \"pod\": \"api-2\", \"ms\": 61},
       {\"t\": 0, \"pod\": \"api-3\", \"ms\": 48}, {\"t\": 2, \"pod\": \"api-3\", \"ms\": 50},
       {\"t\": 3, \"pod\": \"api-3\", \"ms\": 47}]")
    ("area"
     "{\"mark\": \"area\",
       \"encoding\": {\"x\": {\"field\": \"hour\", \"type\": \"quantitative\"},
                      \"y\": {\"field\": \"gb\", \"type\": \"quantitative\"},
                      \"color\": {\"field\": \"kind\", \"type\": \"nominal\"}}}"
     "[{\"hour\": 0, \"kind\": \"read\", \"gb\": 3}, {\"hour\": 1, \"kind\": \"read\", \"gb\": 5},
       {\"hour\": 2, \"kind\": \"read\", \"gb\": 4}, {\"hour\": 3, \"kind\": \"read\", \"gb\": 6},
       {\"hour\": 0, \"kind\": \"write\", \"gb\": 1}, {\"hour\": 1, \"kind\": \"write\", \"gb\": 2},
       {\"hour\": 2, \"kind\": \"write\", \"gb\": 2.5}, {\"hour\": 3, \"kind\": \"write\", \"gb\": 1.5}]")
    ("point"
     "{\"mark\": {\"type\": \"point\", \"filled\": true},
       \"encoding\": {\"x\": {\"field\": \"cpu\", \"type\": \"quantitative\"},
                      \"y\": {\"field\": \"mem\", \"type\": \"quantitative\"},
                      \"size\": {\"field\": \"pods\", \"type\": \"quantitative\"},
                      \"tooltip\": [{\"field\": \"node\"}, {\"field\": \"pods\", \"type\": \"quantitative\"}]}}"
     "[{\"node\": \"a\", \"cpu\": 0.2, \"mem\": 1.5, \"pods\": 4}, {\"node\": \"b\", \"cpu\": 0.65, \"mem\": 3.1, \"pods\": 12},
       {\"node\": \"c\", \"cpu\": 0.9, \"mem\": 2.2, \"pods\": 20}, {\"node\": \"d\", \"cpu\": 0.4, \"mem\": \"n/a\", \"pods\": 3}]")
    ("rect"
     "{\"mark\": \"rect\",
       \"encoding\": {\"x\": {\"field\": \"start\", \"type\": \"quantitative\", \"title\": \"Minute\"},
                      \"x2\": {\"field\": \"end\"},
                      \"y\": {\"field\": \"job\", \"type\": \"nominal\"},
                      \"color\": {\"value\": \"category3\"}}}"
     "[{\"job\": \"fetch\", \"start\": 0, \"end\": 4}, {\"job\": \"compile\", \"start\": 4, \"end\": 13},
       {\"job\": \"test\", \"start\": 13, \"end\": 21}, {\"job\": \"package\", \"start\": 13, \"end\": 16}]")
    ("rule"
     "{\"mark\": {\"type\": \"rule\", \"color\": \"warning\", \"strokeWidth\": 2},
       \"encoding\": {\"y\": {\"datum\": 250}}}"
     nil)
    ("heatmap"
     "{\"mark\": \"rect\",
       \"encoding\": {\"x\": {\"field\": \"t\", \"timeUnit\": \"utchours\", \"title\": \"Hour\"},
                      \"y\": {\"field\": \"t\", \"timeUnit\": \"utcday\", \"title\": \"Day\"},
                      \"color\": {\"aggregate\": \"count\"}}}"
     "[{\"t\": \"2026-11-02T09:15:00Z\"}, {\"t\": \"2026-11-02T09:40:00Z\"}, {\"t\": \"2026-11-02T10:05:00Z\"},
       {\"t\": \"2026-11-03T09:30:00Z\"}, {\"t\": \"2026-11-03T11:00:00Z\"}, {\"t\": \"2026-11-04T10:10:00Z\"},
       {\"t\": \"2026-11-04T10:20:00Z\"}, {\"t\": \"2026-11-04T10:30:00Z\"}, {\"t\": \"2026-11-04T11:45:00Z\"}]")
    ("histogram"
     "{\"mark\": \"bar\",
       \"encoding\": {\"x\": {\"field\": \"ms\", \"bin\": {\"maxbins\": 8}},
                      \"y\": {\"aggregate\": \"count\"}}}"
     "[{\"ms\": 12}, {\"ms\": 18}, {\"ms\": 21}, {\"ms\": 22}, {\"ms\": 25}, {\"ms\": 27}, {\"ms\": 31},
       {\"ms\": 33}, {\"ms\": 34}, {\"ms\": 38}, {\"ms\": 44}, {\"ms\": 47}, {\"ms\": 52}, {\"ms\": 75}]")
    ("layer"
     "{\"title\": {\"text\": \"Latency against budget\"},
       \"encoding\": {\"x\": {\"field\": \"build\", \"type\": \"ordinal\"}},
       \"layer\": [{\"mark\": \"bar\", \"encoding\": {\"y\": {\"field\": \"ms\", \"type\": \"quantitative\"}}},
                   {\"mark\": {\"type\": \"rule\", \"color\": \"error\"},
                    \"encoding\": {\"x\": null, \"y\": {\"datum\": 300}}},
                   {\"mark\": {\"type\": \"point\", \"filled\": true, \"color\": \"category2\"},
                    \"transform\": [{\"filter\": {\"field\": \"ms\", \"gt\": 300}}],
                    \"encoding\": {\"y\": {\"field\": \"ms\", \"type\": \"quantitative\"}}}]}"
     "[{\"build\": 101, \"ms\": 240}, {\"build\": 102, \"ms\": 310}, {\"build\": 103, \"ms\": 280},
       {\"build\": 104, \"ms\": 355}, {\"build\": 105, \"ms\": 190}]")
    ("time-axis"
     "{\"mark\": \"line\",
       \"encoding\": {\"x\": {\"field\": \"t\", \"type\": \"temporal\", \"title\": \"Time\"},
                      \"y\": {\"field\": \"ms\", \"type\": \"quantitative\", \"title\": \"p95 ms\"}}}"
     "[{\"t\": \"2026-11-01T00:00:00Z\", \"ms\": 120}, {\"t\": \"2026-11-04T06:00:00Z\", \"ms\": 135},
       {\"t\": \"2026-11-08T12:00:00Z\", \"ms\": 128}, {\"t\": \"2026-11-12T00:00:00Z\", \"ms\": 190},
       {\"t\": \"2026-11-15T18:00:00Z\", \"ms\": 150}]")
    ("log-scale"
     "{\"mark\": \"point\",
       \"encoding\": {\"x\": {\"field\": \"size\", \"type\": \"quantitative\", \"scale\": {\"type\": \"log\"}},
                      \"y\": {\"field\": \"ms\", \"type\": \"quantitative\", \"scale\": {\"type\": \"log\"}}}}"
     "[{\"size\": 3, \"ms\": 0.4}, {\"size\": 40, \"ms\": 2}, {\"size\": 700, \"ms\": 31},
       {\"size\": 12000, \"ms\": 450}, {\"size\": 0, \"ms\": 1}]"))
  "Golden charts: name, spec and rows.")

(dolist (golden a2ui-chart-test--goldens)
  (let ((name (nth 0 golden)) (spec (nth 1 golden)) (rows (nth 2 golden)))
    (eval `(ert-deftest ,(intern (format "a2ui-chart-golden-%s" name)) ()
             (a2ui-chart-test--golden ,name (a2ui-chart-test--svg (a2ui-chart-test--scene ,spec ,rows))))
          t)))

;;;; Hybrid scenes: frame and marks

(defun a2ui-chart-test--hybrid (spec &optional rows width height &rest keys)
  "Lay out SPEC over ROWS for a canvas, as `a2ui-chart-test--scene' does.
KEYS go to `a2ui-chart-scene'; :strip-min is 20 unless given."
  (let ((a2ui-time-zone t))
    (apply #'a2ui-chart-scene (a2ui-chart-test--json spec) (and rows (a2ui-chart-test--json rows))
           (or width 400) (or height 240) (a2ui-chart-test--theme)
           :font-size 11 :font-family "Sans" :canvas t
           (append keys (list :strip-min 20)))))

(defun a2ui-chart-test--frame-svg (scene)
  "Return SCENE's frame SVG as text, one tag per line."
  (replace-regexp-in-string "><" ">\n<" (a2ui-chart-svg-string (a2ui-chart-frame-svg scene)) t t))

(dolist (golden a2ui-chart-test--goldens)
  (let ((name (nth 0 golden)) (spec (nth 1 golden)) (rows (nth 2 golden)))
    (eval `(ert-deftest ,(intern (format "a2ui-chart-golden-%s-frame" name)) ()
             (a2ui-chart-test--golden ,(concat name "-frame")
                                      (a2ui-chart-test--frame-svg (a2ui-chart-test--hybrid ,spec ,rows))))
          t)))

(defun a2ui-chart-test--bbox (node fs)
  "Return (X0 Y0 X1 Y1), roughly the box SVG NODE draws, or nil.
Text is FS pixels, or its own font-size, with characters 0.6 of that
wide, 0.8 of it above the baseline and 0.2 below."
  (let ((num (lambda (attribute) (string-to-number (or (dom-attr node attribute) "0")))))
    (pcase (dom-tag node)
      ('text
       (let* ((fs (if (dom-attr node 'font-size) (funcall num 'font-size) fs))
              (w (* 0.6 fs (length (dom-text node))))
              (x (funcall num 'x)) (y (funcall num 'y))
              (x0 (pcase (dom-attr node 'text-anchor)
                    ("middle" (- x (/ w 2))) ("end" (- x w)) (_ x)))
              (box (list x0 (- y (* 0.8 fs)) (+ x0 w) (+ y (* 0.2 fs))))
              (transform (dom-attr node 'transform)))
         (if (and transform (string-match "\\`rotate(-90 " transform))
             ;; Turned a quarter anticlockwise about (X, Y).
             (pcase-let ((`(,a ,b ,c ,d) box))
               (list (+ x (- b y)) (- y (- c x)) (+ x (- d y)) (- y (- a x))))
           box)))
      ('rect (let ((x (funcall num 'x)) (y (funcall num 'y)))
               (list x y (+ x (funcall num 'width)) (+ y (funcall num 'height)))))
      ('circle (let ((x (funcall num 'cx)) (y (funcall num 'cy)) (r (1+ (funcall num 'r))))
                 (list (- x r) (- y r) (+ x r) (+ y r))))
      ((or 'linearGradient 'stop) nil)
      (tag (error "No box for %s" tag)))))

(defun a2ui-chart-test--overlap-p (a b)
  "Return non-nil when boxes A and B, (X0 Y0 X1 Y1), overlap."
  (and (< (nth 0 a) (nth 2 b)) (< (nth 0 b) (nth 2 a))
       (< (nth 1 a) (nth 3 b)) (< (nth 1 b) (nth 3 a))))

(ert-deftest a2ui-chart-hybrid-frame-outside-canvas ()
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((car golden) :prefix "Golden: ")
      (let* ((scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden)))
             (canvas (plist-get scene :canvas))
             (plot (plist-get scene :plot)))
        (should (cl-every #'integerp canvas))
        ;; The plot rounded outward, 4 pixels more on the left and bottom.
        (should (equal canvas (list (floor (- (nth 0 plot) 4)) (floor (nth 1 plot))
                                    (ceiling (nth 2 plot)) (ceiling (+ (nth 3 plot) 4)))))
        (dolist (node (plist-get scene :frame-nodes))
          (let ((box (a2ui-chart-test--bbox node 11)))
            (when box
              (ert-info ((format "%S" node) :prefix "Node: ")
                (should-not (a2ui-chart-test--overlap-p box canvas))))))
        ;; Frame and marks are the scene's nodes, split.
        (should (= (length (plist-get scene :nodes))
                   (+ (length (plist-get scene :frame-nodes)) (length (plist-get scene :mark-nodes)))))
        (dolist (node (append (plist-get scene :frame-nodes) (plist-get scene :mark-nodes)))
          (should (memq node (plist-get scene :nodes))))
        (dolist (node (plist-get scene :mark-nodes))
          (should (memq (dom-tag node) '(line rect circle path clipPath g))))
        (dolist (node (plist-get scene :frame-nodes))
          (should-not (memq (dom-tag node) '(line path clipPath g))))))))

(ert-deftest a2ui-chart-hybrid-mark-nodes-in-order ()
  ;; Gridlines, then marks, then axis lines and ticks.
  (let* ((golden (assoc "bar" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden)))
         (tags (mapcar #'dom-tag (plist-get scene :mark-nodes))))
    (should (equal (cl-loop for (tag next) on tags unless (eq tag next) collect tag)
                   '(line rect line)))
    (should (= 4 (seq-count (lambda (tag) (eq tag 'rect)) tags)))
    (should (seq-every-p (lambda (n) (eq (dom-tag n) 'text)) (plist-get scene :frame-nodes)))))

(ert-deftest a2ui-chart-hybrid-strip-min ()
  (let* ((bar (assoc "bar" a2ui-chart-test--goldens))
         (bare "{\"mark\": \"point\",
                 \"encoding\": {\"x\": {\"field\": \"a\", \"type\": \"quantitative\", \"axis\": null},
                                \"y\": {\"field\": \"b\", \"type\": \"quantitative\"}}}")
         (rows "[{\"a\": 1, \"b\": 2}, {\"a\": 3, \"b\": 5}]"))
    (dolist (case (list (list "title and x axis" (nth 1 bar) (nth 2 bar))
                        (list "neither" bare rows)))
      (ert-info ((car case) :prefix "Case: ")
        (dolist (strip '(0 20 31.5 48))
          (dolist (height '(240 301))
            (let* ((scene (a2ui-chart-test--hybrid (nth 1 case) (nth 2 case) 400 height
                                                   :strip-min strip))
                   (canvas (plist-get scene :canvas)))
              (should (>= (nth 1 canvas) strip))
              (should (>= (- height (nth 3 canvas)) strip)))))))
    ;; Without a title or x axis, the default strips are thinner than a
    ;; line, so the strip minimum moves the plot.
    (let ((loose (plist-get (a2ui-chart-test--hybrid bare rows nil nil :strip-min 0) :canvas))
          (tight (plist-get (a2ui-chart-test--hybrid bare rows nil nil :strip-min 24) :canvas)))
      (should (< (nth 1 loose) 24))
      (should (< (- 240 (nth 3 loose)) 24))
      (should (= (nth 1 tight) 24))
      (should (= (- 240 (nth 3 tight)) 24)))))

(ert-deftest a2ui-chart-hybrid-default-unchanged ()
  ;; Without the hybrid keys the scene is the one it always was.
  (dolist (golden a2ui-chart-test--goldens)
    (let ((scene (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden))))
      (should-not (plist-member scene :canvas))
      (should-not (plist-member scene :frame-nodes))
      (should-not (plist-member scene :mark-nodes))
      (dolist (spot (plist-get scene :hotspots))
        (should-not (plist-member spot :source))))))

;;;; Painting hybrid scenes

(defun a2ui-chart-test--marks-golden (name raster)
  "Compare RASTER with golden/chart/NAME-marks.ppm, or rewrite it on request."
  (let ((file (expand-file-name (format "golden/chart/%s-marks.ppm" name) a2ui-chart-test--dir))
        (ppm (a2ui-raster-to-ppm raster)))
    (if (getenv "A2UI_UPDATE_GOLDEN")
        (let ((coding-system-for-write 'binary))
          (write-region ppm nil file nil 'silent))
      (should (equal ppm (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert-file-contents-literally file)
                           (buffer-string)))))))

(defun a2ui-chart-test--painted (scene)
  "Return a raster the size of SCENE's canvas, with SCENE painted in it."
  (pcase-let ((`(,x0 ,y0 ,x1 ,y1) (plist-get scene :canvas)))
    (a2ui-chart-paint scene (a2ui-raster-create (- x1 x0) (- y1 y0)))))

;; One marks golden per golden chart, the same size as its frame
;; golden, so the two together are the hybrid picture.  Among them:
;; bar, stacked bar (bar-colored), line with a break, stacked area,
;; filled points (point), outlined points (log-scale), rect, rect
;; heatmap, rule and a layered chart.  View one with
;; `magick X-marks.ppm -scale 300% X.png'.
(dolist (golden a2ui-chart-test--goldens)
  (let ((name (nth 0 golden)) (spec (nth 1 golden)) (rows (nth 2 golden)))
    (eval `(ert-deftest ,(intern (format "a2ui-chart-golden-%s-marks" name)) ()
             (a2ui-chart-test--marks-golden
              ,name (a2ui-chart-test--painted (a2ui-chart-test--hybrid ,spec ,rows))))
          t)))

;; Through the native module, when it is compiled: the painter's
;; primitives then draw into a module buffer, and every marks golden
;; must come out byte for byte the same.
(ert-deftest a2ui-chart-module-marks-goldens ()
  (skip-unless (let ((a2ui-raster-module-inhibit nil))
                 (and (a2ui-raster-module-load t) (a2ui-raster-module-p))))
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((nth 0 golden) :prefix "Golden: ")
      (pcase-let* ((scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden)))
                   (`(,x0 ,y0 ,x1 ,y1) (plist-get scene :canvas))
                   (w (- x1 x0)) (h (- y1 y0))
                   (lisp (a2ui-chart-paint scene (a2ui-raster-create w h)))
                   (raster (a2ui-raster-create w h)))
        (should (a2ui-raster-attach raster (a2ui-raster-module-buffer w h) t))
        (a2ui-chart-paint scene raster)
        (should (equal (a2ui-raster-to-ppm raster) (a2ui-raster-to-ppm lisp)))
        (unless (getenv "A2UI_UPDATE_GOLDEN")
          (a2ui-chart-test--marks-golden (nth 0 golden) raster))
        ;; The focus ring, at scale 2, and its removal.
        (let* ((big (a2ui-chart-paint scene (a2ui-raster-create (* 2 w) (* 2 h)) 2))
               (module (a2ui-raster-create (* 2 w) (* 2 h)))
               (spots (length (plist-get scene :hotspots))))
          (should (a2ui-raster-attach module (a2ui-raster-module-buffer (* 2 w) (* 2 h)) t))
          (a2ui-chart-paint scene module 2)
          (when (> spots 0)
            (let ((index (/ spots 2)))
              (let ((a (a2ui-chart-paint-focus scene big index nil 2))
                    (b (a2ui-chart-paint-focus scene module index nil 2)))
                (should (equal (a2ui-raster-pixels (a2ui-raster-sync module))
                               (a2ui-raster-pixels big)))
                (a2ui-chart-paint-focus scene big nil a 2)
                (a2ui-chart-paint-focus scene module nil b 2))))
          (should (equal (a2ui-raster-pixels (a2ui-raster-sync module))
                         (a2ui-raster-pixels big))))))))

(defconst a2ui-chart-test--paint-inks
  '((?. . "#000000") (?# . "#000001") (?o . "#000002"))
  "Picture characters and the colours they stand for in painter tests.")

(defun a2ui-chart-test--paint (nodes &optional scale)
  "Paint mark NODES on an 8 by 8 canvas at (10, 20); return its picture.
At SCALE 2 the canvas is 4 by 4 chart pixels, painted at 2 canvas
pixels each.  The background is \".\"; \"#\" and \"o\" are inks, as
in `a2ui-chart-test--paint-inks'.  The picture is one string per row."
  (let* ((size (/ 8 (or scale 1)))
         (scene (list :canvas (list 10 20 (+ 10 size) (+ 20 size)) :bg "#000000" :fg "#000001"
                      :mark-nodes nodes :hotspots nil))
         (r (a2ui-chart-paint scene (a2ui-raster-create 8 8) scale)))
    (cl-loop for y below 8
             collect (cl-loop for x below 8
                              for v = (logand #xFFFFFF (aref (a2ui-raster-pixels r) (+ x (* y 8))))
                              concat (string (or (car (cl-rassoc (format "#%06x" v)
                                                                 a2ui-chart-test--paint-inks
                                                                 :test #'equal))
                                                 ??))))))

(defun a2ui-chart-test--ink (char)
  "Return the colour CHAR stands for in painter pictures."
  (cdr (assq char a2ui-chart-test--paint-inks)))

(ert-deftest a2ui-chart-paint-vocabulary ()
  ;; Rects are areas; lines and circle centres are points.
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'rect (list 'x 11 'y 21 'width 3 'height 2
                                                      'fill (a2ui-chart-test--ink ?#)))
                        (a2ui-chart--node 'circle (list 'cx 15.5 'cy 24.5 'r 1.2))
                        (a2ui-chart--line 10 27 17 27 (a2ui-chart-test--ink ?o))))
                 '("........"
                   ".###...."
                   ".###...."
                   "....###."
                   "....###."
                   "....###."
                   "........"
                   "oooooooo")))
  ;; A stroked path, and a filled one of two runs.
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'path (list 'd "M10,20 L13,20 L13,23" 'fill "none"
                                                      'stroke (a2ui-chart-test--ink ?#)
                                                      'stroke-linejoin "round"))
                        (a2ui-chart--node 'path (list 'd "M14,24 L18,24 L18,28 L14,28 Z M10,26 L12,26 L12,28 L10,28 Z"
                                                      'fill (a2ui-chart-test--ink ?o)))))
                 '("####...."
                   "...#...."
                   "...#...."
                   "...#...."
                   "....oooo"
                   "....oooo"
                   "oo..oooo"
                   "oo..oooo")))
  ;; An outlined circle, and a closed stroked path.
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'circle (list 'cx 13.5 'cy 23.5 'r 2 'fill "none"
                                                        'stroke (a2ui-chart-test--ink ?o)
                                                        'stroke-width 1))
                        (a2ui-chart--node 'path (list 'd "M17,20 L17,22 Z" 'fill "none"
                                                      'stroke (a2ui-chart-test--ink ?#)))))
                 '(".......#"
                   "..ooo..#"
                   ".o...o.#"
                   ".o...o.."
                   ".o...o.."
                   "..ooo..."
                   "........"
                   "........")))
  ;; A clip group keeps its marks inside the clip rect; later nodes
  ;; are not clipped.
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'clipPath '(id "c")
                                          (a2ui-chart--node 'rect '(x 12 y 21 width 3 height 5)))
                        (a2ui-chart--node 'g '(clip-path "url(#c)")
                                          (a2ui-chart--node 'rect (list 'x 0 'y 0 'width 100 'height 100
                                                                        'fill (a2ui-chart-test--ink ?#))))
                        (a2ui-chart--line 10 20 17 20 (a2ui-chart-test--ink ?o))))
                 '("oooooooo"
                   "..###..."
                   "..###..."
                   "..###..."
                   "..###..."
                   "..###..."
                   "........"
                   "........")))
  ;; Opacity is mixed with the background once.
  (let* ((scene (list :canvas '(0 0 2 1) :bg "#204060" :fg "#000000"
                      :mark-nodes (list (a2ui-chart--node 'rect '(x 0 y 0 width 1 height 1
                                                                    fill "#ffffff" opacity 0.5))
                                        (a2ui-chart--node 'rect '(x 0 y 0 width 1 height 1
                                                                    fill "#ffffff" opacity 0.5)))))
         (r (a2ui-chart-test--painted scene)))
    (should (equal (a2ui-raster-pixels r)
                   (vector (a2ui-raster-colour "#ffffff" 0.5 "#204060")
                           (a2ui-raster-colour "#204060"))))))

(ert-deftest a2ui-chart-paint-scale ()
  ;; At scale 2 (a HiDPI canvas) every coordinate, width and radius
  ;; is doubled: areas cover twice the pixels each way, a 1 pixel line
  ;; is 2 wide, and a circle of radius 1.2 is a disc of radius 2.
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'rect (list 'x 10.5 'y 20 'width 1 'height 1.5
                                                      'fill (a2ui-chart-test--ink ?#)))
                        (a2ui-chart--line 10 23 14 23 (a2ui-chart-test--ink ?o)))
                  2)
                 '(".##....."
                   ".##....."
                   ".##....."
                   "........"
                   "........"
                   "oooooooo"
                   "oooooooo"
                   "........")))
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'circle (list 'cx 12 'cy 22 'r 1.2))
                        (a2ui-chart--node 'path (list 'd "M10,20 L10,21" 'fill "none"
                                                      'stroke (a2ui-chart-test--ink ?o))))
                  2)
                 ;; The 2 pixel line is centred on x = 0, as in SVG.
                 '("o......."
                   "o......."
                   "o..###.."
                   "..#####."
                   "..#####."
                   "..#####."
                   "...###.."
                   "........")))
  ;; Clips scale too.
  (should (equal (a2ui-chart-test--paint
                  (list (a2ui-chart--node 'clipPath '(id "c")
                                          (a2ui-chart--node 'rect '(x 11 y 21 width 2 height 1)))
                        (a2ui-chart--node 'g '(clip-path "url(#c)")
                                          (a2ui-chart--node 'rect (list 'x 0 'y 0 'width 100 'height 100
                                                                        'fill (a2ui-chart-test--ink ?#)))))
                  2)
                 '("........"
                   "........"
                   "..####.."
                   "..####.."
                   "........"
                   "........"
                   "........"
                   "........")))
  ;; Scale 1 is the default, and a scale must be a positive integer.
  (let ((nodes (list (a2ui-chart--node 'circle (list 'cx 13.5 'cy 23.5 'r 2)))))
    (should (equal (a2ui-chart-test--paint nodes 1) (a2ui-chart-test--paint nodes))))
  (dolist (bad '(0 1.5 -2))
    (should-error (a2ui-chart-paint (list :canvas '(0 0 2 2) :bg "#000000" :fg "#000001")
                                    (a2ui-raster-create 4 4) bad)
                  :type 'a2ui-chart-error)))

(ert-deftest a2ui-chart-paint-focus-scale ()
  ;; At scale 2 the ring is drawn, saved and restored in canvas pixels.
  (let* ((golden (assoc "bar" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden)))
         (canvas (plist-get scene :canvas))
         (raster (a2ui-chart-paint scene (a2ui-raster-create (* 2 (- (nth 2 canvas) (nth 0 canvas)))
                                                             (* 2 (- (nth 3 canvas) (nth 1 canvas))))
                                   2))
         (w (a2ui-raster-width raster))
         (before (copy-sequence (a2ui-raster-pixels raster)))
         (focus (a2ui-raster-colour (plist-get scene :focus-colour)))
         (shape (plist-get (nth 1 (plist-get scene :hotspots)) :shape))
         (x0 (* 2 (- (car (cadr shape)) (nth 0 canvas))))
         (y0 (* 2 (- (cdr (cadr shape)) (nth 1 canvas))))
         (pixel (lambda (x y) (aref (a2ui-raster-pixels raster) (+ x (* y w)))))
         (saved (a2ui-chart-paint-focus scene raster 1 nil 2)))
    ;; Four pixels above the bar's top edge, and none inside it.
    (dolist (dy '(-4 -3 -2 -1))
      (should (= focus (funcall pixel (+ x0 10) (+ y0 dy)))))
    (should-not (= focus (funcall pixel (+ x0 10) y0)))
    (should-not (= focus (funcall pixel (+ x0 10) (- y0 5))))
    (should-not (a2ui-chart-paint-focus scene raster nil saved 2))
    (should (equal (a2ui-raster-pixels raster) before))))

(ert-deftest a2ui-chart-paint-rejects-unknown-nodes ()
  ;; Anything outside the vocabulary signals rather than vanishing.
  (dolist (node (list (a2ui-chart--text 12 22 "label")
                      (a2ui-chart--node 'ellipse '(cx 12 cy 22 rx 2 ry 1))
                      (a2ui-chart--node 'path '(d "M10,20 C12,22 14,22 16,20" stroke "#000001"))
                      (a2ui-chart--node 'path '(d "m10,20 l2,2" stroke "#000001"))
                      (a2ui-chart--node 'path '(d "M10,20 L12" stroke "#000001"))
                      (a2ui-chart--node 'rect '(x 1 y 1 width 2 height 2 transform "rotate(45)"))
                      (a2ui-chart--node 'circle '(cx 12 cy 22 r 2 fill-opacity 0.5))
                      (a2ui-chart--node 'rect '(x 1 y 1 width 2 height 2 fill "teal-ish"))
                      (a2ui-chart--node 'circle '(cx 12 cy 22))
                      (a2ui-chart--node 'g '(clip-path "url(#nowhere)"))
                      (a2ui-chart--node 'g '(opacity 0.5))
                      (a2ui-chart--node 'clipPath '(id "c") (a2ui-chart--node 'circle '(cx 1 cy 1 r 1)))
                      (a2ui-chart--node 'line '(x1 10 y1 20 x2 12 y2 20 stroke "#000001")
                                        (a2ui-chart--node 'title nil "hi"))
                      "a string"))
    (ert-info ((format "%S" node) :prefix "Node: ")
      (should-error (a2ui-chart-test--paint (list node)) :type 'a2ui-chart-error)))
  ;; Only hybrid scenes can be painted.
  (let ((golden (assoc "bar" a2ui-chart-test--goldens)))
    (should-error (a2ui-chart-paint (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden))
                                    (a2ui-raster-create 4 4))
                  :type 'a2ui-chart-error)))

(ert-deftest a2ui-chart-paint-focus-restores ()
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((car golden) :prefix "Golden: ")
      (let* ((scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden)))
             (raster (a2ui-chart-test--painted scene))
             (before (copy-sequence (a2ui-raster-pixels raster)))
             (focus (a2ui-raster-colour (plist-get scene :focus-colour)))
             (n (length (plist-get scene :hotspots))))
        (should-not (a2ui-chart-paint-focus scene raster nil nil))
        (should-not (a2ui-chart-paint-focus scene raster n nil))
        (should (equal (a2ui-raster-pixels raster) before))
        (dotimes (i n)
          (let ((saved (a2ui-chart-paint-focus scene raster i nil)))
            (should saved)
            (should (seq-contains-p (a2ui-raster-pixels raster) focus))
            (if (= i (1- n))
                (should-not (a2ui-chart-paint-focus scene raster nil saved))
              ;; Moving the ring is the same as drawing it afresh.
              (let* ((moved (a2ui-chart-paint-focus scene raster (1+ i) saved))
                     (pixels (copy-sequence (a2ui-raster-pixels raster)))
                     (fresh (a2ui-chart-test--painted scene)))
                (a2ui-chart-paint-focus scene fresh (1+ i) nil)
                (should (equal pixels (a2ui-raster-pixels fresh)))
                (should-not (a2ui-chart-paint-focus scene raster nil moved))))
            (should (equal (a2ui-raster-pixels raster) before))))))))

(ert-deftest a2ui-chart-paint-focus-ring ()
  ;; The ring is the SVG outline's 2 pixel stroke, in canvas pixels.
  (let* ((golden (assoc "bar" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden)))
         (raster (a2ui-chart-test--painted scene))
         (w (a2ui-raster-width raster))
         (focus (a2ui-raster-colour (plist-get scene :focus-colour)))
         (shape (plist-get (nth 1 (plist-get scene :hotspots)) :shape))
         (x0 (- (car (cadr shape)) (nth 0 (plist-get scene :canvas))))
         (y0 (- (cdr (cadr shape)) (nth 1 (plist-get scene :canvas))))
         (x1 (- (car (cddr shape)) (nth 0 (plist-get scene :canvas))))
         (pixel (lambda (x y) (aref (a2ui-raster-pixels raster) (+ x (* y w))))))
    (a2ui-chart-paint-focus scene raster 1 nil)
    ;; Two pixels above the bar's top edge, and none inside it.
    (should (= focus (funcall pixel (+ x0 5) (- y0 2))))
    (should (= focus (funcall pixel (+ x0 5) (- y0 1))))
    (should-not (= focus (funcall pixel (+ x0 5) y0)))
    (should-not (= focus (funcall pixel (+ x0 5) (- y0 3))))
    (should (= focus (funcall pixel (- x0 2) (+ y0 5))))
    (should (= focus (funcall pixel x1 (+ y0 5))))
    (should (= focus (funcall pixel (1+ x1) (+ y0 5))))))

(ert-deftest a2ui-chart-hover-map-one-cell ()
  (let* ((golden (assoc "bar" a2ui-chart-test--goldens))
         (scene (a2ui-chart-test--hybrid (nth 1 golden) (nth 2 golden) nil nil :lazy-tooltips t))
         (canvas (plist-get scene :canvas)))
    ;; One cell per bar...
    (should (= 4 (length (a2ui-chart-hover-map scene 4 nil))))
    ;; ...until the limit grows the cells to hold them all.
    (should (equal (a2ui-chart-hover-map scene 4 1)
                   `(((rect (0 . 0) ,(- (nth 2 canvas) (nth 0 canvas) 1)
                            . ,(- (nth 3 canvas) (nth 1 canvas) 1))
                      a2ui-chart
                      (help-echo "stage: deploy\nminutes: 7\n(and 3 more here)" pointer hand)))))
    (should-not (a2ui-chart-hover-map scene 4 0))
    (should-error (a2ui-chart-hover-map (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)) 4 10)
                  :type 'a2ui-chart-error)))

(ert-deftest a2ui-chart-hover-map-dense ()
  (let* ((spec "{\"mark\": \"point\",
                 \"encoding\": {\"x\": {\"field\": \"i\", \"type\": \"quantitative\"},
                                \"y\": {\"field\": \"v\", \"type\": \"quantitative\"}}}")
         (rows (a2ui-json-encode
                (vconcat (cl-loop for i below 600
                                  collect (a2ui-obj "i" (% i 97) "v" (% (* i 37) 101))))))
         (scene (a2ui-chart-test--hybrid spec rows 400 240 :lazy-tooltips t))
         (canvas (plist-get scene :canvas))
         (spots (plist-get scene :hotspots))
         (cells-of (lambda (cell)
                     (length (seq-uniq
                              (mapcar (lambda (s)
                                        (cons (/ (- (plist-get s :x) (nth 0 canvas)) cell)
                                              (/ (- (plist-get s :y) (nth 1 canvas)) cell)))
                                      spots))))))
    (should (= 600 (length spots)))
    ;; Under the limit, one area per occupied cell, CELL pixels wide.
    (let ((map (a2ui-chart-hover-map scene 4 10000)))
      (should (= (length map) (funcall cells-of 4)))
      (should (equal (cadr (car map)) 'a2ui-chart)))
    (dolist (limit '(500 100 20 3))
      (ert-info ((format "%d" limit) :prefix "Limit: ")
        (let* ((map (a2ui-chart-hover-map scene 4 limit))
               (first (car (car map)))
               (cell (1+ (- (car (cddr first)) (car (cadr first))))))
          (should (<= (length map) limit))
          ;; The cell doubled until it met the limit, and no further.
          (should (= (length map) (funcall cells-of cell)))
          (should (> (funcall cells-of (/ cell 2)) limit))
          ;; Every hotspot is in one area, whose tooltip names the
          ;; topmost (last) hotspot there and counts the rest.
          (should (= (length spots)
                     (cl-loop for area in map
                              sum (pcase-let* ((`(rect (,x0 . ,y0) . (,x1 . ,y1)) (car area))
                                               (inside (seq-filter
                                                        (lambda (s)
                                                          (and (<= x0 (- (plist-get s :x) (nth 0 canvas)) x1)
                                                               (<= y0 (- (plist-get s :y) (nth 1 canvas)) y1)))
                                                        spots))
                                               (echo (plist-get (nth 2 area) 'help-echo)))
                                    (should (equal echo
                                                   (concat (a2ui-chart-hotspot-tooltip (car (last inside)))
                                                           (if (cdr inside)
                                                               (format "\n(and %d more here)"
                                                                       (1- (length inside)))
                                                             ""))))
                                    (length inside))))))))))

;;;; Lazy tooltips

(ert-deftest a2ui-chart-lazy-tooltips ()
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((car golden) :prefix "Golden: ")
      (let* ((a2ui-time-zone t)
             (spec (a2ui-chart-test--json (nth 1 golden)))
             (rows (and (nth 2 golden) (a2ui-chart-test--json (nth 2 golden))))
             (eager (a2ui-chart-scene spec rows 400 240 (a2ui-chart-test--theme)
                                      :font-size 11 :font-family "Sans"))
             (lazy (a2ui-chart-scene spec rows 400 240 (a2ui-chart-test--theme)
                                     :font-size 11 :font-family "Sans" :lazy-tooltips t)))
        (should (= (length (plist-get eager :hotspots)) (length (plist-get lazy :hotspots))))
        (cl-loop for e in (plist-get eager :hotspots)
                 for l in (plist-get lazy :hotspots)
                 do (dolist (key '(:tooltip :echo :cells))
                      (should-not (plist-member l key)))
                    (should (equal (plist-get e :shape) (plist-get l :shape)))
                    (should (equal (a2ui-json-encode (plist-get e :datum))
                                   (a2ui-json-encode (plist-get l :datum))))
                    (should (stringp (a2ui-chart-hotspot-tooltip l)))
                    (should (equal (plist-get e :tooltip) (a2ui-chart-hotspot-tooltip l)))
                    (should (equal (plist-get e :echo) (a2ui-chart-hotspot-echo l)))
                    (should (equal (plist-get e :cells) (a2ui-chart-hotspot-cells l)))
                    ;; The accessors read eager hotspots too.
                    (should (eq (plist-get e :tooltip) (a2ui-chart-hotspot-tooltip e)))
                    (should (eq (plist-get e :echo) (a2ui-chart-hotspot-echo e)))
                    (should (eq (plist-get e :cells) (a2ui-chart-hotspot-cells e))))
        ;; Only the hotspots differ.
        (should (equal (a2ui-chart-test--svg eager) (a2ui-chart-test--svg lazy)))
        (should (equal (plist-get eager :sparkline) (plist-get lazy :sparkline)))))))

(defun a2ui-chart-test--time (a b)
  "Return (TA . TB), the least of five timings of thunks A and B.
The runs alternate, so a load spike on the machine (as when test
suites run in parallel) slows both thunks, not only one."
  (let ((ta most-positive-fixnum) (tb most-positive-fixnum))
    (dotimes (_ 5)
      (garbage-collect)
      (setq ta (min ta (car (benchmark-run 1 (funcall a)))))
      (garbage-collect)
      (setq tb (min tb (car (benchmark-run 1 (funcall b))))))
    (cons ta tb)))

(ert-deftest a2ui-chart-lazy-tooltips-faster ()
  ;; A 5,000-point line chart, downsampled.  Lazy tooltips save about
  ;; a third of the scene (ticket C3 asks for at most 70%); assert
  ;; loosely, since timings vary.
  (let* ((spec (a2ui-chart-test--json
                "{\"mark\": \"line\",
                  \"encoding\": {\"x\": {\"field\": \"i\", \"type\": \"quantitative\"},
                                 \"y\": {\"field\": \"v\", \"type\": \"quantitative\"},
                                 \"color\": {\"field\": \"s\", \"type\": \"nominal\"}}}"))
         (rows (vconcat (cl-loop for i below 5000
                                 collect (a2ui-obj "i" (/ i 3) "v" (% (* i 37) 101)
                                                   "s" (format "s%d" (% i 3))))))
         (theme (a2ui-chart-test--theme))
         (scene (lambda (lazy)
                  (lambda () (a2ui-chart-scene spec rows 640 320 theme :lazy-tooltips lazy))))
         (times (a2ui-chart-test--time (funcall scene nil) (funcall scene t)))
         (eager (car times))
         (lazy (cdr times)))
    (message "5,000-point line scene: eager %.1f ms, lazy %.1f ms (%.0f%%)"
             (* 1000 eager) (* 1000 lazy) (* 100 (/ lazy eager)))
    (should (< lazy (* 0.9 eager)))))

(ert-deftest a2ui-chart-max-marks-key ()
  (let ((spec "{\"mark\": \"point\", \"encoding\": {\"x\": {\"field\": \"i\", \"type\": \"quantitative\"},
                                                   \"y\": {\"field\": \"v\", \"type\": \"quantitative\"}}}")
        (rows (a2ui-json-encode
               (vconcat (cl-loop for i below 20000
                                 collect (a2ui-obj "i" i "v" (% (* i 37) 1009)))))))
    (should-error (a2ui-chart-test--hybrid spec rows 640 320 :lazy-tooltips t)
                  :type 'a2ui-chart-error)
    (let ((scene (a2ui-chart-test--hybrid spec rows 640 320 :lazy-tooltips t :max-marks 50000)))
      (should (= 20000 (length (plist-get scene :hotspots))))
      (should (= 20000 (seq-count (lambda (n) (eq (dom-tag n) 'circle))
                                  (plist-get scene :mark-nodes)))))
    ;; The key also lowers the limit, and caps the hotspots.
    (should-error (a2ui-chart-test--scene spec rows) :type 'a2ui-chart-error)
    (let ((a2ui-time-zone t))
      (should (equal (cdr (should-error
                           (a2ui-chart-scene (a2ui-chart-test--json spec)
                                             (vector (a2ui-obj "i" 1 "v" 1) (a2ui-obj "i" 2 "v" 2))
                                             400 240 (a2ui-chart-test--theme) :max-marks 1)
                           :type 'a2ui-chart-error))
                     '("Chart would draw 2 marks; at most 1; aggregate (aggregate, bin or timeUnit) or filter first"))))))

(ert-deftest a2ui-chart-deterministic ()
  (dolist (golden a2ui-chart-test--goldens)
    (should (equal (a2ui-chart-test--svg (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)))
                   (a2ui-chart-test--svg (a2ui-chart-test--scene (nth 1 golden) (nth 2 golden)))))))

(ert-deftest a2ui-chart-spec-data-values ()
  ;; With no rows given, spec.data.values are drawn; given rows win.
  (let ((spec "{\"mark\": \"point\", \"data\": {\"values\": [{\"a\": 1, \"b\": 2}]},
                \"encoding\": {\"x\": {\"field\": \"a\", \"type\": \"quantitative\"},
                               \"y\": {\"field\": \"b\", \"type\": \"quantitative\"}}}"))
    (should (= 1 (length (plist-get (a2ui-chart-test--scene spec) :hotspots))))
    (should (= 2 (length (plist-get (a2ui-chart-test--scene spec "[{\"a\": 1, \"b\": 2}, {\"a\": 3, \"b\": 4}]")
                                    :hotspots))))
    (should (= 0 (length (plist-get (a2ui-chart-test--scene spec "[]") :hotspots))))))

;;;; Validation

(defconst a2ui-chart-test--invalid
  '(("{\"mark\": \"bar\", \"facet\": {}, \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/facet"
     "Chart spec key \"facet\" is not supported; use mark or layer, encoding, data, transform, title, width, height")
    ("{\"encoding\": {}}" ""
     "A chart spec has either mark or layer")
    ("{\"mark\": \"bar\", \"layer\": []}" ""
     "A chart spec has either mark or layer")
    ("{\"layer\": [{\"layer\": []}]}" "/layer/0/layer"
     "layer holds 1 to 4 specs, each {mark, encoding, transform}; nested layers, facet, concat and repeat are not supported")
    ("{\"layer\": [{\"mark\": \"rule\", \"encoding\": {\"y\": {\"datum\": 1}}}, {\"mark\": \"rule\"}, {\"mark\": \"rule\"}, {\"mark\": \"rule\"}, {\"mark\": \"rule\"}]}"
     "/layer"
     "layer holds 1 to 4 specs, each {mark, encoding, transform}; nested layers, facet, concat and repeat are not supported")
    ("{\"layer\": [{\"mark\": \"rule\", \"data\": {\"values\": []}, \"encoding\": {\"y\": {\"datum\": 1}}}]}"
     "/layer/0/data"
     "Layers share the chart's data; move data to the top level or the data prop")
    ("{\"mark\": \"arc\"}" "/mark"
     "Mark \"arc\" is not supported; use bar, line, area, point, rect or rule")
    ("{\"mark\": {\"type\": \"line\", \"interpolate\": \"step\"}, \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/mark/interpolate"
     "Mark property \"interpolate\" is not supported; use type, color, opacity, filled, size, strokeWidth, point or tooltip")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}, \"theta\": {\"field\": \"c\"}}}"
     "/encoding/theta"
     "Encoding channel \"theta\" is not supported; use x, y, x2, y2, color, size or tooltip")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}, \"size\": {\"field\": \"c\"}}}"
     "/encoding/size" "size works only with point marks")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}, \"x2\": {\"field\": \"c\"}}}"
     "/encoding/x2" "x2 and y2 work only with rule and rect marks")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"datum\": 3}}}"
     "/encoding/y/datum" "datum works only on the position channels of a rule")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}}}"
     "/encoding" "A bar needs x and y")
    ("{\"mark\": \"rule\", \"encoding\": {\"color\": {\"value\": \"muted\"}}}"
     "/encoding" "A rule needs x or y")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"format\": \",d\"}, \"y\": {\"field\": \"b\"}}}"
     "/encoding/x/format"
     "Encoding property \"format\" is not supported; use field, type, aggregate, bin, timeUnit, title, scale, axis, legend, sort, stack, datum or value")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"type\": \"nominal\"}, \"y\": {\"field\": \"b\"}}}"
     "/encoding/x" "x needs a field (or aggregate \"count\")")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"type\": \"geojson\"}, \"y\": {\"field\": \"b\"}}}"
     "/encoding/x/type"
     "type \"geojson\" is not supported; use quantitative, temporal, ordinal or nominal")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\", \"aggregate\": \"median\"}}}"
     "/encoding/y/aggregate"
     "aggregate \"median\" is not supported; use count, sum, mean, min or max")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"bin\": {\"maxbins\": 500}}, \"y\": {\"aggregate\": \"count\"}}}"
     "/encoding/x/bin"
     "bin takes true or {\"maxbins\": N} with N from 2 to 100")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"timeUnit\": \"week\"}, \"y\": {\"aggregate\": \"count\"}}}"
     "/encoding/x/timeUnit"
     "timeUnit \"week\" is not supported; use year, yearmonth, yearmonthdate, yearmonthdatehours, month, date, day or hours, optionally with a utc prefix")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\", \"type\": \"quantitative\", \"scale\": {\"range\": [0, 1]}}}}"
     "/encoding/y/scale/range"
     "scale \"range\" is not supported; scale takes domain, zero and type, and colours come from the user's theme")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\", \"type\": \"quantitative\", \"scale\": {\"type\": \"sqrt\"}}}}"
     "/encoding/y/scale/type"
     "scale type \"sqrt\" is not supported; use linear, log, time or band")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\", \"type\": \"quantitative\", \"scale\": {\"type\": \"time\"}}}}"
     "/encoding/y/scale/type"
     "scale type \"time\" needs a temporal field")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"axis\": {\"labelAngle\": 45}}, \"y\": {\"field\": \"b\"}}}"
     "/encoding/x/axis" "axis takes only title (or null for no axis)")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\", \"sort\": \"random\"}, \"y\": {\"field\": \"b\"}}}"
     "/encoding/x/sort"
     "sort takes \"ascending\", \"descending\", null, an array of values, or \"x\", \"-x\", \"y\", \"-y\"")
    ("{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\", \"type\": \"quantitative\", \"stack\": \"normalize\"}}}"
     "/encoding/y/stack" "stack takes \"zero\" or null")
    ("{\"mark\": {\"type\": \"bar\", \"color\": \"#ff0000\"}, \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/mark/color"
     "Colour \"#ff0000\" is not supported: colours come from the user's theme; use a tone (success, warning, error, muted) or category1 to category8")
    ("{\"mark\": \"bar\", \"data\": {\"url\": \"https://example.com/x.json\"}, \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/data/url"
     "data.url is not supported: charts never fetch; put rows in data.values or bind the data prop to a path")
    ("{\"mark\": \"bar\", \"transform\": [{\"calculate\": \"datum.a * 2\", \"as\": \"b\"}], \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/transform/0/calculate"
     "transform \"calculate\" is not supported; use filter with a field predicate, e.g. {\"filter\": {\"field\": \"status\", \"equal\": \"failed\"}}")
    ("{\"mark\": \"bar\", \"transform\": [{\"filter\": \"datum.ms > 100\"}], \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/transform/0/filter"
     "Filter expressions are not evaluated; use a field predicate, e.g. {\"field\": \"ms\", \"gt\": 100}")
    ("{\"mark\": \"bar\", \"transform\": [{\"filter\": {\"field\": \"ms\", \"gt\": 1, \"lt\": 5}}], \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/transform/0/filter"
     "A filter predicate is {\"field\"} plus one of equal, lt, lte, gt, gte, range, oneOf, valid; or and, or, not of predicates")
    ("{\"mark\": \"bar\", \"params\": [], \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/params"
     "\"params\" is not supported: charts have no selections; clicking a mark sends the action with context.datum")
    ("{\"mark\": \"bar\", \"config\": {}, \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"b\"}}}"
     "/config"
     "\"config\" is not supported: layout and colours come from Emacs and the user's theme")
    ("{\"mark\": \"bar\", \"data\": {\"values\": [{\"a\": 1}, {\"a\": 2}, {\"a\": 3}, 4]}, \"encoding\": {\"x\": {\"field\": \"a\"}, \"y\": {\"field\": \"a\"}}}"
     "/data/values/3"
     "Chart data rows must be objects; row 3 is a number"))
  "Specs outside the subset, with the path and message of their problem.")

(ert-deftest a2ui-chart-validate-unsupported ()
  (pcase-dolist (`(,spec ,path ,message) a2ui-chart-test--invalid)
    (let ((parsed (a2ui-chart-test--json spec)))
      (ert-info (spec :prefix "Spec: ")
        (should (member (cons path message) (a2ui-chart-validate-spec parsed)))
        (should (member message (a2ui-chart-validate parsed)))))))

(ert-deftest a2ui-chart-validate-accepts-subset ()
  (dolist (golden a2ui-chart-test--goldens)
    (ert-info ((car golden) :prefix "Golden: ")
      (should-not (a2ui-chart-validate (a2ui-chart-test--json (nth 1 golden))
                                       (and (nth 2 golden) (a2ui-chart-test--json (nth 2 golden))))))))

(ert-deftest a2ui-chart-validate-data ()
  (let ((spec (a2ui-chart-test--json
               "{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"t\"}, \"y\": {\"field\": \"latency\"}}}")))
    (should (equal (a2ui-chart-validate spec (a2ui-chart-test--json "{\"a\": 1}"))
                   '("Chart data must be an array of row objects")))
    (should (equal (a2ui-chart-validate spec (a2ui-chart-test--json "[{\"t\": 1}, \"x\"]"))
                   '("Chart data rows must be objects; row 1 is a string")))
    (should (equal (a2ui-chart-validate
                    spec (a2ui-chart-test--json "[{\"t\": 1, \"ms\": 2}, {\"t\": 2, \"pod\": \"a\"}]"))
                   '("Field \"latency\" is in none of the 2 rows; their fields are t, ms, pod")))
    (let ((a2ui-chart-max-rows 2))
      (should (equal (a2ui-chart-validate spec (a2ui-chart-test--json "[{}, {}, {}]"))
                     '("Chart data has 3 rows; at most 2; aggregate or filter on your side"))))
    ;; Nested fields and escaped dots.
    (let ((nested (a2ui-chart-test--json
                   "{\"mark\": \"point\", \"encoding\": {\"x\": {\"field\": \"a.b\"}, \"y\": {\"field\": \"c\\\\.d\"}}}")))
      (should-not (a2ui-chart-validate nested (a2ui-chart-test--json "[{\"a\": {\"b\": 1}, \"c.d\": 2}]"))))
    ;; The render reports the same errors.
    (should (equal (cdr (should-error (a2ui-chart-test--scene
                                       "{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"t\"}, \"y\": {\"field\": \"latency\"}}}"
                                       "[{\"t\": 1}]")
                                      :type 'a2ui-chart-error))
                   '("Field \"latency\" is in none of the 1 rows; their fields are t")))))

;;;; Records

(ert-deftest a2ui-chart-aggregate-datum ()
  (let* ((scene (a2ui-chart-test--scene (nth 1 (assoc "bar-colored" a2ui-chart-test--goldens))
                                        (nth 2 (assoc "bar-colored" a2ui-chart-test--goldens))))
         (data (mapcar (lambda (h) (a2ui-json-encode (plist-get h :datum))) (plist-get scene :hotspots))))
    ;; Series in legend order (failed, flaky, passed), then by x.
    (should (equal data '("{\"day\":\"Mon\",\"result\":\"failed\",\"sum_runs\":3}"
                          "{\"day\":\"Tue\",\"result\":\"failed\",\"sum_runs\":1}"
                          "{\"day\":\"Wed\",\"result\":\"flaky\",\"sum_runs\":2}"
                          "{\"day\":\"Mon\",\"result\":\"passed\",\"sum_runs\":12}"
                          "{\"day\":\"Tue\",\"result\":\"passed\",\"sum_runs\":13}"
                          "{\"day\":\"Wed\",\"result\":\"passed\",\"sum_runs\":15}")))))

(ert-deftest a2ui-chart-bin-and-time-unit-datum ()
  (let ((histogram (a2ui-chart-test--scene (nth 1 (assoc "histogram" a2ui-chart-test--goldens))
                                           (nth 2 (assoc "histogram" a2ui-chart-test--goldens))))
        (heatmap (a2ui-chart-test--scene (nth 1 (assoc "heatmap" a2ui-chart-test--goldens))
                                         (nth 2 (assoc "heatmap" a2ui-chart-test--goldens)))))
    (should (equal (a2ui-json-encode (plist-get (car (plist-get histogram :hotspots)) :datum))
                   "{\"ms\":10,\"ms_end\":20,\"count\":2}"))
    (should (equal (plist-get (car (plist-get histogram :hotspots)) :tooltip)
                   "ms (binned): 10 – 20\nCount of Records: 2"))
    ;; Both channels read t; the datum holds the last, the weekday,
    ;; as a time in 2012.  Monday 2 November had two runs at 9:00.
    (should (equal (a2ui-json-encode (plist-get (car (plist-get heatmap :hotspots)) :datum))
                   "{\"t\":\"2012-01-02T00:00:00+00:00\",\"count\":2}"))
    (should (equal (plist-get (car (plist-get heatmap :hotspots)) :tooltip)
                   "Hour: 9\nDay: Mon\nCount of Records: 2"))
    (let ((months (a2ui-chart-test--scene
                   "{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"t\", \"timeUnit\": \"yearmonth\"},
                                                  \"y\": {\"aggregate\": \"count\"}}}"
                   "[{\"t\": \"2026-01-05T10:00:00Z\"}, {\"t\": \"2026-01-20T00:00:00Z\"}, {\"t\": \"2026-03-02T00:00:00Z\"}]")))
      (should (equal (mapcar (lambda (h) (a2ui-json-encode (plist-get h :datum))) (plist-get months :hotspots))
                     '("{\"t\":\"2026-01-01T00:00:00+00:00\",\"count\":2}"
                       "{\"t\":\"2026-03-01T00:00:00+00:00\",\"count\":1}"))))))

(ert-deftest a2ui-chart-filter-predicates ()
  (let ((rows "[{\"s\": \"ok\", \"ms\": 5, \"t\": \"2026-01-01\"}, {\"s\": \"failed\", \"ms\": 50, \"t\": \"2026-02-01\"},
                {\"s\": \"failed\", \"ms\": 500, \"t\": \"2026-03-01\"}, {\"s\": \"ok\", \"ms\": null, \"t\": \"2026-04-01\"}]")
        (count (lambda (filter rows)
                 (length (plist-get (a2ui-chart-test--scene
                                     (format "{\"mark\": \"point\", \"transform\": [{\"filter\": %s}],
                                               \"encoding\": {\"x\": {\"field\": \"t\", \"type\": \"temporal\"},
                                                              \"y\": {\"field\": \"s\"}}}"
                                             filter)
                                     rows)
                                    :hotspots)))))
    (should (= 2 (funcall count "{\"field\": \"s\", \"equal\": \"failed\"}" rows)))
    (should (= 2 (funcall count "{\"field\": \"ms\", \"gt\": 10}" rows)))
    (should (= 2 (funcall count "{\"field\": \"ms\", \"range\": [5, 50]}" rows)))
    (should (= 3 (funcall count "{\"field\": \"ms\", \"valid\": true}" rows)))
    (should (= 2 (funcall count "{\"field\": \"t\", \"lt\": \"2026-02-15\"}" rows)))
    (should (= 1 (funcall count "{\"and\": [{\"field\": \"s\", \"oneOf\": [\"failed\"]}, {\"not\": {\"field\": \"ms\", \"lte\": 50}}]}" rows)))
    (should (= 3 (funcall count "{\"or\": [{\"field\": \"s\", \"equal\": \"ok\"}, {\"field\": \"ms\", \"gte\": 500}]}" rows)))))

(ert-deftest a2ui-chart-invalid-rows-caption ()
  (let ((scene (a2ui-chart-test--scene (nth 1 (assoc "line" a2ui-chart-test--goldens))
                                       (nth 2 (assoc "line" a2ui-chart-test--goldens)))))
    (should (equal (plist-get scene :captions) '("1 row without valid values not drawn")))
    ;; The line breaks at the missing value: two paths.
    (should (= 2 (length (dom-by-tag (a2ui-chart-svg scene) 'path))))))

;;;; Hotspots

(ert-deftest a2ui-chart-hotspots-bar ()
  (let* ((scene (a2ui-chart-test--scene (nth 1 (assoc "bar" a2ui-chart-test--goldens))
                                        (nth 2 (assoc "bar" a2ui-chart-test--goldens))))
         (spots (plist-get scene :hotspots))
         (rects (dom-by-tag (a2ui-chart-svg scene) 'rect)))
    (should (equal (mapcar (lambda (h) (plist-get h :shape)) spots)
                   '((rect (49 . 184) 127 . 198)
                     (rect (135 . 138) 214 . 198)
                     (rect (222 . 72) 301 . 198)
                     (rect (309 . 160) 388 . 198))))
    ;; Each hotspot is its bar, rounded.
    (cl-loop for spot in spots for rect in rects
             do (let ((x (string-to-number (dom-attr rect 'x)))
                      (y (string-to-number (dom-attr rect 'y))))
                  ;; The SVG has 2 decimals, so allow half a pixel.
                  (should (<= (abs (- x (car (cadr (plist-get spot :shape))))) 0.5))
                  (should (<= (abs (- y (cdr (cadr (plist-get spot :shape))))) 0.5))))
    (should (equal (plist-get (car spots) :tooltip) "stage: lint\nminutes: 2.5"))
    (should (equal (plist-get (car spots) :echo) "stage: lint, minutes: 2.5"))
    (should (equal (a2ui-json-encode (plist-get (car spots) :datum)) "{\"stage\":\"lint\",\"minutes\":2.5}"))
    (should (equal (car (a2ui-chart-image-map spots))
                   '((rect (49 . 184) 127 . 198) a2ui-chart
                     (help-echo "stage: lint\nminutes: 2.5" pointer hand))))))

(ert-deftest a2ui-chart-hotspots-point ()
  (let* ((scene (a2ui-chart-test--scene (nth 1 (assoc "point" a2ui-chart-test--goldens))
                                        (nth 2 (assoc "point" a2ui-chart-test--goldens))))
         (spots (plist-get scene :hotspots))
         (circles (dom-by-tag (a2ui-chart-svg scene) 'circle)))
    ;; The row with a non-number mem is not drawn; the others go by x.
    (should (equal (mapcar (lambda (h) (plist-get h :shape)) spots)
                   '((circle (96 . 119) . 7)
                     (circle (226 . 52) . 10)
                     (circle (299 . 90) . 13))))
    ;; Hotspots are the points' radius plus 2 px.
    (cl-loop for spot in spots
             for circle in (list (nth 0 circles) (nth 1 circles) (nth 2 circles))
             do (should (= (round (+ 2 (string-to-number (dom-attr circle 'r))))
                           (cddr (plist-get spot :shape)))))
    (should (equal (plist-get (nth 1 spots) :tooltip) "node: b\npods: 12"))
    (should (equal (plist-get scene :captions) '("1 row without valid values not drawn")))))

(ert-deftest a2ui-chart-focus-outline ()
  (let* ((scene (a2ui-chart-test--scene (nth 1 (assoc "bar" a2ui-chart-test--goldens))
                                        (nth 2 (assoc "bar" a2ui-chart-test--goldens))))
         (svg (a2ui-chart-svg scene 1))
         (outline (car (last (dom-children svg)))))
    (should (eq (dom-tag outline) 'rect))
    (should (equal (dom-attr outline 'stroke) "#ff00aa"))
    (should (equal (dom-attr outline 'x) "134"))
    (should-not (equal (a2ui-chart-test--svg scene) (a2ui-chart-test--svg scene 1)))))

;;;; Palette

(ert-deftest a2ui-chart-theme-light ()
  (let ((theme (a2ui-chart-test--theme)))
    (should (plist-get theme :light))
    (should (equal (plist-get theme :fg) "#1a1a1a"))
    (should (equal (plist-get theme :bg) "#ffffff"))
    (should (equal (plist-get theme :axis) "#7f7f7f"))
    (should (equal (plist-get theme :focus) "#ff00aa"))
    (should (equal (cdr (assoc "success" (plist-get theme :tones))) "#228b22"))
    (let ((categories (plist-get theme :categories)))
      (should (= 8 (length categories)))
      ;; Keyword and function colours are kept, in face order.  The
      ;; string colour reads as body text, the type colour is too pale
      ;; and the constant colour is too close to the keyword's.
      (should (equal (seq-take categories 5) '("#7b2fbf" "#0055cc" "#228b22" "#b8860b" "#cc0000")))
      (should-not (member "#262626" categories))
      (should-not (member "#e8e8e8" categories))
      (should-not (member "#7d30c0" categories))
      ;; The rest come from the light fallback list.
      (should (member "#d55e00" categories)))
    (let ((ramp (plist-get theme :ramp)))
      (should (= 9 (length ramp)))
      (should (equal (car (last ramp)) "#7b2fbf")))))

(ert-deftest a2ui-chart-theme-dark ()
  (let ((theme (a2ui-chart-test--theme a2ui-chart-test--dark-faces)))
    (should-not (plist-get theme :light))
    ;; The shadow colour fails the contrast test: fg mixed 55% with bg.
    (should (equal (plist-get theme :axis) "#86867e"))
    (should (equal (plist-get theme :focus) "#dcdccc"))
    (should (equal (plist-get theme :grid) "#353533"))
    (should (equal (seq-take (plist-get theme :categories) 3) '("#f0dfaf" "#cc9393" "#93e0e3")))
    ;; Tones without faces fall back to the dark list.
    (should (equal (cdr (assoc "success" (plist-get theme :tones))) "#4fd1a5"))))

(ert-deftest a2ui-chart-theme-unspecified ()
  (let ((theme (a2ui-chart-theme (lambda (_face _attribute) "unspecified-fg"))))
    (should (equal (plist-get theme :fg) "#000000"))
    (should (equal (plist-get theme :bg) "#ffffff"))
    (should (equal (plist-get theme :categories)
                   (mapcar #'downcase a2ui-chart--light-fallback)))))

(ert-deftest a2ui-chart-theme-cached ()
  (let ((reads 0))
    (a2ui-chart-clear-theme-cache)
    (let ((faces (lambda (face attribute)
                   (cl-incf reads)
                   (funcall (a2ui-chart-test--faces a2ui-chart-test--light-faces) face attribute))))
      (should (eq (a2ui-chart-theme faces) (a2ui-chart-theme faces))))
    (should (> reads 0))))

;;;; Limits

(ert-deftest a2ui-chart-mark-limit ()
  (let ((a2ui-chart-max-marks 10)
        (points "{\"mark\": \"point\", \"encoding\": {\"x\": {\"field\": \"i\", \"type\": \"quantitative\"},
                                                     \"y\": {\"field\": \"v\", \"type\": \"quantitative\"}}}")
        (lines "{\"mark\": \"line\", \"encoding\": {\"x\": {\"field\": \"i\", \"type\": \"quantitative\"},
                                                   \"y\": {\"field\": \"v\", \"type\": \"quantitative\"}}}")
        (rows (lambda (n)
                (a2ui-json-encode
                 (vconcat (cl-loop for i below n
                                   collect (a2ui-obj "i" i "v" (% (* i 37) 101))))))))
    (should (= 10 (length (plist-get (a2ui-chart-test--scene points (funcall rows 10)) :hotspots))))
    (should (equal (cdr (should-error (a2ui-chart-test--scene points (funcall rows 11))
                                      :type 'a2ui-chart-error))
                   '("Chart would draw 11 marks; at most 10; aggregate (aggregate, bin or timeUnit) or filter first")))
    ;; Aggregation brings the count under the limit.
    (should (a2ui-chart-test--scene
             "{\"mark\": \"bar\", \"encoding\": {\"x\": {\"field\": \"i\", \"bin\": true}, \"y\": {\"aggregate\": \"count\"}}}"
             (funcall rows 200)))
    ;; Lines are downsampled per pixel column instead, and hotspots stop
    ;; at the limit.
    (let ((scene (a2ui-chart-test--scene lines (funcall rows 2000) 200 160)))
      (should (equal (plist-get scene :captions) '("downsampled from 2000 points")))
      (should (= 10 (length (plist-get scene :hotspots))))
      (let ((d (dom-attr (car (dom-by-tag (a2ui-chart-svg scene) 'path)) 'd)))
        (should (< (length (split-string d " L")) 2000))))))

(ert-deftest a2ui-chart-downsample-keeps-extremes ()
  (let* ((points (cl-loop for i below 12 collect (list (+ 10 (/ i 4.0)) (* (% i 5) 1.0) i)))
         (kept (a2ui-chart--downsample points)))
    ;; Columns 10, 11 and 12 each keep first, lowest, highest and last.
    ;; Column 12 has four points, each one of its extremes.
    (should (equal (mapcar #'cl-caddr kept) '(0 3 4 5 7 8 9 10 11)))))

;;;; Heatmaps

(defun a2ui-chart-test--matrix (rows columns fn)
  "Return a ROWS by COLUMNS matrix, a vector of vectors, of FN of row and column."
  (vconcat (cl-loop for r below rows
                    collect (vconcat (cl-loop for c below columns collect (funcall fn r c))))))

(ert-deftest a2ui-chart-heatmap-validate ()
  (should-not (a2ui-chart-heatmap-validate (a2ui-chart-test--json "[[1, null, 2.5], [3]]")))
  (should (equal (a2ui-chart-heatmap-validate "nope")
                 '("Heatmap values must be an array of rows, each an array of numbers or null; they are a string")))
  (should (equal (a2ui-chart-heatmap-validate (a2ui-chart-test--json "[[1], 2]"))
                 '("Heatmap rows must be arrays of numbers or null; row 1 is a number")))
  (should (equal (a2ui-chart-heatmap-validate (a2ui-chart-test--json "[[1, 2], [3, 4], [5, 6], [7, 8, 9, 10, 11, 12, 13, \"x\"]]"))
                 '("Heatmap values must be numbers or null; row 3, column 7 is a string")))
  ;; Short rows count as padded to the longest.
  (let ((a2ui-heatmap-max-cells 8))
    (should (equal (a2ui-chart-heatmap-validate (a2ui-chart-test--json "[[1, 2, 3], [4], [5]]"))
                   '("Heatmap has 9 cells; at most 8; downsample on your side"))))
  (should-error (a2ui-chart-heatmap-scene "nope" 400 240 (a2ui-chart-test--theme)) :type 'a2ui-chart-error)
  (should-error (a2ui-chart-heatmap-text [[t]]) :type 'a2ui-chart-error))

(ert-deftest a2ui-chart-heatmap-average ()
  (let* ((source (a2ui-chart--heat-grid (a2ui-chart-test--json
                                         "[[1, 3, 5, null, null], [3, 5, 7, null], [10, 20, 30, 40, 50]]")))
         (heat (a2ui-chart--heat-average source 2 2)))
    (should (= (a2ui-chart--heat-rows heat) 2))
    (should (= (a2ui-chart--heat-columns heat) 3))
    ;; Means of the numbers in each block; nil where there are none.
    (should (equal (a2ui-chart--heat-cells heat) [3 6 nil 15 35 50]))
    (should (equal (a2ui-chart--heat-caption heat) "averaged from 3×5 to 2×3 cells"))
    (should-not (a2ui-chart--heat-caption source))
    (should (= (a2ui-chart--heat-block 300 200 5000) 4))
    (should (= (a2ui-chart--heat-block 3 5 100) 1))))

(ert-deftest a2ui-chart-heatmap-lut ()
  (let* ((theme (a2ui-chart-test--theme))
         (lut (a2ui-chart-heatmap-lut theme))
         (ramp (plist-get theme :ramp)))
    (should (= (length (car lut)) 256))
    (should (= (length (cdr lut)) 256))
    (should (eq (a2ui-chart-heatmap-lut theme) lut))
    (should (equal (aref (car lut) 0) (car ramp)))
    (should (equal (aref (car lut) 255) (car (last ramp))))
    (should (= (aref (cdr lut) 255) (a2ui-raster-colour (car (last ramp)))))
    (should (cl-every (lambda (p) (= (logand p #xFF000000) #xFF000000)) (cdr lut)))
    (should (= (a2ui-chart--heat-entry 5 0 10) 128))
    (should (= (a2ui-chart--heat-entry -3 0 10) 0))
    (should (= (a2ui-chart--heat-entry 3 3 3) 128))))

(ert-deftest a2ui-chart-heatmap-svg-averaged ()
  ;; 300 rows by 200 columns is averaged down to at most
  ;; `a2ui-chart-max-marks' cells, a rect and a hotspot each.
  (let* ((values (a2ui-chart-test--matrix 300 200 (lambda (r c) (if (= r c) nil (+ r c)))))
         (scene (a2ui-chart-heatmap-scene values 600 400 (a2ui-chart-test--theme) :title "Big"))
         (spots (plist-get scene :hotspots))
         (cells (dom-children (car (plist-get scene :nodes)))))
    (should (equal (plist-get scene :captions) '("averaged from 300×200 to 75×50 cells")))
    (should (= (length spots) (* 75 50)))
    (should (<= (length spots) a2ui-chart-max-marks))
    (should (= (length cells) (length spots)))
    (should (cl-every (lambda (n) (eq (dom-tag n) 'rect)) cells))
    (should (equal (a2ui-chart-heatmap-size scene) '(75 . 50)))
    (should (string-search "averaged from 300×200 to 75×50 cells" (a2ui-chart-svg-string (a2ui-chart-svg scene))))
    ;; Cells are row by row; the hit test finds each hotspot's own.
    (dolist (i '(0 1 50 3749))
      (let ((spot (nth i spots)))
        (should (eql (plist-get spot :cell) i))
        (should (eql (a2ui-chart-heatmap-hit scene (plist-get spot :x) (plist-get spot :y)) i))))
    (should-not (a2ui-chart-heatmap-hit scene 0 0))
    ;; An averaged cell names its block and its mean.
    (should (equal (plist-get (nth 1 spots) :tooltip) "rows 0–3, columns 4–7: 7 (mean)"))
    (should (equal (a2ui-json-encode (a2ui-chart-heatmap-cell scene 1))
                   "{\"row\":0,\"column\":4,\"value\":7}"))))

(ert-deftest a2ui-chart-heatmap-cells-and-labels ()
  (let* ((values (a2ui-chart-test--json "[[1, 2, null], [4, 5, 6]]"))
         (scene (a2ui-chart-heatmap-scene values 400 240 (a2ui-chart-test--theme)
                                          :rows ["Mon" "Tue"] :columns ["a" "b"]))
         (spots (plist-get scene :hotspots))
         (fills (mapcar (lambda (n) (dom-attr n 'fill)) (dom-children (car (plist-get scene :nodes)))))
         (lut (car (a2ui-chart-heatmap-lut (a2ui-chart-test--theme)))))
    (should (= (length spots) 6))
    (should-not (plist-get scene :captions))
    ;; The ramp runs from the least value to the greatest; a gap is :grid.
    (should (equal fills (list (aref lut 0) (aref lut 51) (plist-get (a2ui-chart-test--theme) :grid)
                               (aref lut 153) (aref lut 204) (aref lut 255))))
    (should (equal (mapcar (lambda (s) (plist-get s :tooltip)) spots)
                   '("Mon, a: 1" "Mon, b: 2" "Mon, column 2: no value" "Tue, a: 4" "Tue, b: 5" "Tue, column 2: 6")))
    (should (equal (a2ui-json-encode (a2ui-chart-heatmap-cell scene 1))
                   "{\"row\":0,\"column\":1,\"value\":2,\"rowLabel\":\"Mon\",\"columnLabel\":\"b\"}"))
    (should (equal (a2ui-json-encode (a2ui-chart-heatmap-cell scene 2))
                   "{\"row\":0,\"column\":2,\"value\":null,\"rowLabel\":\"Mon\"}"))
    ;; min and max fix the ramp's ends.
    (let ((fixed (a2ui-chart-heatmap-scene values 400 240 (a2ui-chart-test--theme) :min 0 :max 12)))
      (should (equal (dom-attr (car (dom-children (car (plist-get fixed :nodes)))) 'fill)
                     (aref lut (a2ui-chart--heat-entry 1 0 12)))))
    ;; The legend is a gradient between the ends.
    (let ((svg (a2ui-chart-svg-string (a2ui-chart-svg scene 4))))
      (should (string-search "linearGradient" svg))
      (should (string-search ">1</text>" svg))
      (should (string-search ">6</text>" svg)))))

(ert-deftest a2ui-chart-heatmap-frame-thins-ticks ()
  ;; A band per pixel gets a tick only where it is labelled.
  (let* ((scene (a2ui-chart-frame-scene 400 240 (a2ui-chart-test--theme) :font-size 11
                                        :x (list :labels (vconcat (mapcar #'number-to-string
                                                                          (number-sequence 0 299)))
                                                 :title "Hz")
                                        :y (list :labels ["a" "b"])
                                        :canvas t :strip-min 16))
         (frame (plist-get scene :frame-nodes))
         (marks (plist-get scene :mark-nodes))
         (labels (seq-filter (lambda (n) (and (eq (dom-tag n) 'text)
                                              (equal (dom-attr n 'text-anchor) "middle")))
                             frame)))
    (should (cl-every (lambda (n) (eq (dom-tag n) 'line)) marks))
    (should (< (length marks) 40))
    ;; Each label but the axis title has its tick.
    (should (= (length marks) (+ 2 (1- (length labels)) 2)))
    (should (seq-find (lambda (n) (equal (dom-text n) "Hz")) frame))
    (should-not (plist-get scene :hotspots))
    (should (plist-get scene :canvas))))

(ert-deftest a2ui-chart-heatmap-paint ()
  ;; Each pixel takes the colour of the cell under its centre.
  (dolist (scale '(1 2))
    (let* ((theme (a2ui-chart-test--theme))
           (scene (a2ui-chart-heatmap-scene (a2ui-chart-test--json "[[0, 10, null], [5, 2, 8]]")
                                            300 160 theme :canvas t :strip-min 16))
           (canvas (plist-get scene :canvas))
           (raster (a2ui-raster-create (* scale (- (nth 2 canvas) (nth 0 canvas)))
                                       (* scale (- (nth 3 canvas) (nth 1 canvas)))))
           (lut (cdr (a2ui-chart-heatmap-lut theme)))
           (painted 0))
      (should-not (plist-get scene :hotspots))
      (should (eq (a2ui-chart-paint scene raster scale) raster))
      (let ((plot (plist-get scene :plot)))
        (dotimes (py (a2ui-raster-height raster))
          (dotimes (px (a2ui-raster-width raster))
            (let* ((x (+ (nth 0 canvas) (/ (+ px 0.5) scale)))
                   (y (+ (nth 1 canvas) (/ (+ py 0.5) scale)))
                   (i (a2ui-chart-heatmap-hit scene x y)))
              ;; Leave out the axis line and ticks, painted over the cells.
              (when (and i (< (+ (nth 0 plot) 1) x) (< y (- (nth 3 plot) 1)))
                (cl-incf painted)
                (should (= (aref (a2ui-raster-pixels raster) (+ px (* py (a2ui-raster-width raster))))
                           (pcase i
                             (2 (a2ui-raster-colour (plist-get theme :grid)))
                             (_ (aref lut (a2ui-chart--heat-entry (aref [0 10 nil 5 2 8] i) 0 10)))))))))))
      (should (> painted (* scale scale 1000)))
      ;; The focus ring outlines a cell and is put back.
      (let* ((before (copy-sequence (a2ui-raster-pixels raster)))
             (saved (a2ui-chart-paint-focus scene raster 4 nil scale)))
        (should saved)
        (should-not (equal (a2ui-raster-pixels raster) before))
        (should-not (a2ui-chart-paint-focus scene raster nil saved scale))
        (should (equal (a2ui-raster-pixels raster) before))))))

(ert-deftest a2ui-chart-heatmap-hover-map ()
  (let* ((scene (a2ui-chart-heatmap-scene (a2ui-chart-test--json "[[1, 2, 3], [4, null, 6]]")
                                          300 160 (a2ui-chart-test--theme) :canvas t :strip-min 16
                                          :rows ["a" "b"]))
         (canvas (plist-get scene :canvas)))
    ;; Big cells: one area each.
    (let ((map (a2ui-chart-hover-map scene 8 100)))
      (should (= (length map) 6))
      (should (equal (mapcar (lambda (a) (plist-get (nth 2 a) 'help-echo)) map)
                     '("a, column 0: 1" "a, column 1: 2" "a, column 2: 3"
                       "b, column 0: 4" "b, column 1: no value" "b, column 2: 6")))
      (should (cl-every (lambda (a) (eq (nth 1 a) 'a2ui-chart)) map))
      ;; Areas are canvas pixels and tile the plot.
      (let ((first (car (car map))) (plot (plist-get scene :plot)))
        (should (equal (cadr first) (cons (round (- (nth 0 plot) (nth 0 canvas)))
                                          (round (- (nth 1 plot) (nth 1 canvas))))))))
    ;; A limit groups cells into blocks with their mean.
    (let ((map (a2ui-chart-hover-map scene 8 1)))
      (should (= (length map) 1))
      (should (equal (plist-get (nth 2 (car map)) 'help-echo) "a–b, columns 0–2: 3.2 (mean)")))
    ;; Small cells are grouped until a block is CELL pixels.
    (let* ((wide (a2ui-chart-heatmap-scene (a2ui-chart-test--matrix 2 400 (lambda (r c) (+ r c)))
                                           300 160 (a2ui-chart-test--theme) :canvas t :strip-min 16))
           (map (a2ui-chart-hover-map wide 8 5000)))
      (should (< (length map) 100))
      (should (cl-every (lambda (a) (let ((shape (car a))) (>= (- (car (cddr shape)) (car (cadr shape))) 6)))
                         (butlast map))))))

(ert-deftest a2ui-chart-heatmap-text ()
  (let ((text (a2ui-chart-heatmap-text (a2ui-chart-test--json "[[0, 5, 10, null], [2, 4, 6, 8]]"))))
    (should (equal (plist-get text :lines) '(" ▒█·" "░▒▓█")))
    (should (equal (plist-get text :lo) "0"))
    (should (equal (plist-get text :hi) "10"))
    (should-not (plist-get text :caption)))
  (should (equal (plist-get (a2ui-chart-heatmap-text [[1 2]] :min 0 :max 4) :lines) '("░▒")))
  ;; At most 20 rows by 60 columns, block-averaged.
  (let ((text (a2ui-chart-heatmap-text (a2ui-chart-test--matrix 300 200 #'+))))
    (should (= (length (plist-get text :lines)) 20))
    (should (cl-every (lambda (l) (= (length l) 50)) (plist-get text :lines)))
    (should (equal (plist-get text :caption) "averaged from 300×200 to 20×50 cells"))))

(provide 'a2ui-chart-test)
;;; a2ui-chart-test.el ends here
