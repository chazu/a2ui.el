;;; a2ui-canvas-bench.el --- Batch benchmarks of the canvas renderer -*- lexical-binding: t; -*-

;;; Commentary:

;; Times the batch cases of section 1.1 of the canvas renderer design
;; (docs/canvas-renderer.md) against the real layout and the real
;; canvas module, and prints a table in that section's format.  Run it
;; from the project root through Eldev, after `make canvas-module':
;;
;;   eldev emacs --batch -l benchmarks/a2ui-canvas-bench.el
;;
;; Loaded so, the file runs `a2ui-canvas-bench-main' and exits.  When
;; the module is not built, it says so and exits with status 1.
;;
;; The surface is the prototype's scene (story S-a3a1) in the basic
;; catalog: a heading, a wrapped paragraph, Tabs with three titles, a
;; Card with three TextFields and two CheckBoxes, a Row of three
;; Buttons, a Card with eight rows of two Texts, and a caption.  It is
;; laid out at 800 logical pixels with the default theme and the
;; fonts of the faces `variable-pitch' and `fixed-pitch'.  Paints go
;; into module buffers, so no display is needed.
;;
;; Every a2ui function that is not compiled yet is byte-compiled in
;; memory first, so the numbers are for byte code, as the prototype's
;; were.  The cases:
;;
;; - Layout, cold: `a2ui-canvas-layout-surface' with the measure cache
;;   cleared before each run.  Warm: with the cache full.
;; - Measure all runs: one `a2ui-canvas-measure' (or -rich) call for
;;   each text op of the draw list, with no cache.  The module has no
;;   batched call: the prototype found it gained 4%, and the design
;;   dropped it.
;; - Full paint: the whole draw list, text included, over an opaque
;;   background, into a buffer of the surface's size at 1x and 2x.
;; - Hover: lay out again (warm), add the hover mark the view paints
;;   over the "Dry run" Button, keep the ops whose boxes meet the
;;   damage rect (the Button's box, 2 px larger), and paint them
;;   clipped to it.  This is the prototype's case.  The renderer
;;   itself repaints the whole strip that holds the Button; the next
;;   row times that strip, as `a2ui-canvas--strip-ops' cuts it.
;; - Keystroke: write a new value to the Service field's path, lay
;;   out again, and paint the ops in the field's box clipped to it.

;;; Code:

(require 'benchmark)
(require 'bytecomp)
(require 'cl-lib)
(require 'json)
(require 'a2ui-core)
(require 'a2ui-canvas-layout)
(require 'a2ui-canvas)

;; Defined by module/a2ui-canvas-module.c, once it is loaded.
(declare-function a2ui-canvas-measure nil (text font width))
(declare-function a2ui-canvas-measure-rich nil (text spans font width))
(declare-function a2ui-canvas-paint nil (target w h scale ops &optional clip))
(declare-function a2ui-canvas-buffer nil (w h &optional pixels))

(defconst a2ui-canvas-bench--width 800
  "The width of the benchmark surface, in logical pixels.")

(defun a2ui-canvas-bench--messages ()
  "Return the messages that build the benchmark surface \"bench\"."
  (let* ((history
          (cl-loop for i below 8
                   append
                   `(((id . ,(format "h%d" i)) (component . "Row")
                      (justify . "spaceBetween")
                      (children . [,(format "h%d-n" i) ,(format "h%d-s" i)]))
                     ((id . ,(format "h%d-n" i)) (component . "Text")
                      (text . ,(format "v2.%d.%d  by deploy-bot, %d h ago"
                                       (- 40 i) (% (* 7 i) 10) (1+ (* 3 i)))))
                     ((id . ,(format "h%d-s" i)) (component . "Text")
                      (variant . "caption")
                      (text . ,(if (= i 2) "rolled back" "ok"))))))
         (button (lambda (id label &optional primary)
                   `(((id . ,id) (component . "Button") (child . ,(concat id "-label"))
                      ,@(and primary '((variant . "primary")))
                      (action . ((event . ((name . ,id))))))
                     ((id . ,(concat id "-label")) (component . "Text") (text . ,label)))))
         (components
          (append
           `(((id . "root") (component . "Column")
              (children . ["title" "intro" "tabs" "target" "buttons" "history" "footer"]))
             ((id . "title") (component . "Text") (variant . "h1")
              (text . "Deploy checkout-api"))
             ((id . "intro") (component . "Text")
              (text . "The agent prepared a deployment. Check the parameters, pick a strategy and press Deploy. Nothing runs until you confirm; Dry run shows the plan only."))
             ((id . "tabs") (component . "Tabs")
              (tabs . [((title . "Parameters") (child . "tab-params"))
                       ((title . "Plan") (child . "tab-plan"))
                       ((title . "History") (child . "tab-history"))]))
             ((id . "tab-params") (component . "Text") (text . "Edit the parameters below."))
             ((id . "tab-plan") (component . "Text") (text . "The plan shows after a dry run."))
             ((id . "tab-history") (component . "Text") (text . "See the recent deploys below."))
             ((id . "target") (component . "Card") (child . "target-body"))
             ((id . "target-body") (component . "Column")
              (children . ["target-title" "f-service" "f-region" "f-replicas"
                           "c-canary" "c-notify"]))
             ((id . "target-title") (component . "Text") (variant . "h3") (text . "Target"))
             ((id . "f-service") (component . "TextField") (label . "Service")
              (value . ((path . "/service"))))
             ((id . "f-region") (component . "TextField") (label . "Region")
              (value . ((path . "/region"))))
             ((id . "f-replicas") (component . "TextField") (label . "Replicas")
              (value . ((path . "/replicas"))))
             ((id . "c-canary") (component . "CheckBox")
              (label . "Canary first (5% of traffic)") (value . ((path . "/canary"))))
             ((id . "c-notify") (component . "CheckBox")
              (label . "Notify on-call") (value . ((path . "/notify"))))
             ((id . "buttons") (component . "Row")
              (children . ["b-deploy" "b-dry" "b-cancel"])))
           (funcall button "b-deploy" "Deploy" t)
           (funcall button "b-dry" "Dry run")
           (funcall button "b-cancel" "Cancel")
           `(((id . "history") (component . "Card") (child . "history-body"))
             ((id . "history-body") (component . "Column")
              (children . ["history-title" ,@(cl-loop for i below 8 collect (format "h%d" i))]))
             ((id . "history-title") (component . "Text") (variant . "h3")
              (text . "Recent deploys")))
           history
           '(((id . "footer") (component . "Text") (variant . "caption")
              (text . "Drawn by the canvas renderer."))))))
    (list
     (json-encode `((version . "v0.9")
                    (createSurface . ((surfaceId . "bench")
                                      (catalogId . ,a2ui-basic-catalog-id)))))
     (json-encode `((version . "v0.9")
                    (updateComponents . ((surfaceId . "bench")
                                         (components . ,(vconcat components))))))
     (json-encode `((version . "v0.9")
                    (updateDataModel
                     . ((surfaceId . "bench")
                        (value . ((service . "checkout-api") (region . "us-east-1")
                                  (replicas . "3") (canary . t) (notify . :json-false))))))))))

(defun a2ui-canvas-bench-surface ()
  "Return the benchmark surface, in a new session."
  (let ((session (a2ui-session-create :name "canvas bench")))
    (dolist (m (a2ui-canvas-bench--messages))
      (a2ui-apply-message session m))
    (a2ui-session-surface session "bench")))

(defun a2ui-canvas-bench--compile ()
  "Byte-compile every a2ui function that is not compiled yet."
  (let ((byte-compile-warnings nil)
        (inhibit-message t))
    (mapatoms
     (lambda (sym)
       (when (and (fboundp sym)
                  (string-prefix-p "a2ui-" (symbol-name sym))
                  (not (macrop sym))
                  (not (autoloadp (symbol-function sym)))
                  (not (compiled-function-p (indirect-function sym))))
         (ignore-errors (byte-compile sym)))))))

(defmacro a2ui-canvas-bench--time (n &rest body)
  "Run BODY N times and return the milliseconds per run."
  (declare (indent 1))
  `(let ((r (benchmark-run ,n ,@body)))
     (/ (* 1000.0 (car r)) ,n)))

(defvar a2ui-canvas-bench--fonts nil
  "The fonts of the benchmark's layouts, read from the faces once.
A view caches its fonts in the same way.")

(defun a2ui-canvas-bench--layout (surface &optional measure)
  "Lay SURFACE out at the benchmark width, with MEASURE if given."
  (a2ui-canvas-layout-surface surface a2ui-canvas-bench--width
                              :measure (or measure #'a2ui-canvas-layout-module-measure)
                              :theme a2ui-canvas-layout-default-theme
                              :fonts (or a2ui-canvas-bench--fonts
                                         (setq a2ui-canvas-bench--fonts
                                               (a2ui-canvas-layout-default-fonts)))))

(defun a2ui-canvas-bench--paint-ops (layout)
  "Return the draw list of LAYOUT over an opaque background, a vector."
  (vconcat (list (vector 'rect 0 0 (plist-get layout :width) (plist-get layout :height)
                         (plist-get a2ui-canvas-layout-default-theme :background)))
           (mapcar #'cdr (plist-get layout :ops))))

(defun a2ui-canvas-bench--box (layout key)
  "Return the box of interactive KEY in LAYOUT."
  (nth 2 (assoc key (plist-get layout :interactive))))

(defun a2ui-canvas-bench--meets-p (a b)
  "Return non-nil when boxes A and B overlap."
  (and (< (aref a 0) (+ (aref b 0) (aref b 2))) (< (aref b 0) (+ (aref a 0) (aref a 2)))
       (< (aref a 1) (+ (aref b 1) (aref b 3))) (< (aref b 1) (+ (aref a 1) (aref a 3)))))

(defun a2ui-canvas-bench--damaged (entries damage)
  "Return the ops of ENTRIES, (BOX . OP), whose box meets DAMAGE, a vector."
  (let (out)
    (seq-doseq (entry entries)
      (when (a2ui-canvas-bench--meets-p (car entry) damage)
        (push (cdr entry) out)))
    (vconcat (nreverse out))))

(defun a2ui-canvas-bench--grow (box d)
  "Return BOX made D pixels larger on each side."
  (vector (- (aref box 0) d) (- (aref box 1) d) (+ (aref box 2) (* 2 d)) (+ (aref box 3) (* 2 d))))

(defun a2ui-canvas-bench--hover-entry (box)
  "Return the (BOX . OP) of the hover mark the view paints over BOX."
  (pcase-let ((`[,x ,y ,w ,h] box))
    (cons box (vector 'rrect (+ x 1) (+ y 1) (- w 2) (- h 2)
                      (a2ui-canvas-layout--metric :button-radius) nil
                      (plist-get a2ui-canvas-layout-default-theme :hover) 2))))

(defun a2ui-canvas-bench--text-runs (layout)
  "Return the text runs of LAYOUT's draw list, as measure arguments.
Each is (TEXT FONT WIDTH SPANS)."
  (let (runs)
    (seq-doseq (entry (plist-get layout :ops))
      (let ((op (cdr entry)))
        (pcase (aref op 0)
          ('text (push (list (aref op 6) (aref op 4) (aref op 3) nil) runs))
          ('rich (push (list (aref op 6) (aref op 4) (aref op 3) (aref op 7)) runs)))))
    (nreverse runs)))

(defun a2ui-canvas-bench--ms (ms)
  "Format MS milliseconds for the table."
  (cond ((< ms 0.1) (format "%.3f ms" ms))
        ((< ms 10) (format "%.2f ms" ms))
        (t (format "%.1f ms" ms))))

(defun a2ui-canvas-bench-run ()
  "Run the benchmark cases, and return the table's rows and facts.
The result is a plist: :rows is a list of (STEP MS-1X MS-2X), where
MS-2X is nil when the step does not depend on the scale, and the
other keys describe the surface."
  (let* ((surface (a2ui-canvas-bench-surface))
         (w a2ui-canvas-bench--width)
         (calls 0)
         (counting (lambda (text font width &optional spans)
                     (unless (gethash (list text font width spans) a2ui-canvas-layout--cache)
                       (cl-incf calls))
                     (a2ui-canvas-layout-module-measure text font width spans)))
         layout rows)
    ;; Layout, cold and warm.
    (a2ui-canvas-layout-clear-cache)
    (setq layout (a2ui-canvas-bench--layout surface counting))
    (let ((cold (a2ui-canvas-bench--time 20
                  (a2ui-canvas-layout-clear-cache)
                  (a2ui-canvas-bench--layout surface)))
          (warm (a2ui-canvas-bench--time 200 (a2ui-canvas-bench--layout surface))))
      (push (list (format "Layout, cold measure cache (%d measure calls)" calls) cold nil) rows)
      (push (list "Layout, warm cache" warm nil) rows))
    ;; Measurement alone.
    (let* ((runs (a2ui-canvas-bench--text-runs layout))
           (ms (a2ui-canvas-bench--time 50
                 (dolist (run runs)
                   (pcase-let ((`(,text ,font ,width ,spans) run))
                     (if spans
                         (a2ui-canvas-measure-rich text spans font width)
                       (a2ui-canvas-measure text font width)))))))
      (push (list (format "Measure all %d runs, one call each" (length runs)) ms nil) rows)
      (push (list "Measure all runs, one batched call" 'none 'none) rows))
    (let* ((h (plist-get layout :height))
           (ops (a2ui-canvas-bench--paint-ops layout))
           (dry (a2ui-canvas-bench--box layout "b-dry@"))
           (dry-damage (a2ui-canvas-bench--grow dry 2))
           (strip-h a2ui-canvas-strip-height)
           (strip-y0 (* strip-h (floor (aref dry 1) strip-h)))
           (strip-hh (min strip-h (- h strip-y0)))
           (full (list "C: full paint, text included"))
           (hover (list "C: hover (relayout, ops in the damage rect, clipped paint)"))
           (strip (list (format "C: hover, the renderer's way (strip ops, paint one %d px strip)"
                                strip-h)))
           (key (list "C: keystroke in a field (relayout, clipped paint)")))
      (dolist (scale '(1 2))
        (let ((buffer (a2ui-canvas-buffer (* scale w) (* scale h)))
              (strip-buffer (a2ui-canvas-buffer (* scale w) (* scale strip-hh)))
              (flip nil)
              (i 0))
          (push (a2ui-canvas-bench--time 50
                  (a2ui-canvas-paint buffer (* scale w) (* scale h) scale ops))
                full)
          (push (a2ui-canvas-bench--time 200
                  (let* ((l (a2ui-canvas-bench--layout surface))
                         (entries (if (setq flip (not flip))
                                      (vconcat (plist-get l :ops)
                                               (list (a2ui-canvas-bench--hover-entry dry)))
                                    (plist-get l :ops))))
                    (a2ui-canvas-paint buffer (* scale w) (* scale h) scale
                                       (vconcat (list (vector 'rect (aref dry-damage 0)
                                                              (aref dry-damage 1)
                                                              (aref dry-damage 2)
                                                              (aref dry-damage 3)
                                                              (plist-get a2ui-canvas-layout-default-theme
                                                                         :background)))
                                                (a2ui-canvas-bench--damaged entries dry-damage))
                                       dry-damage)))
                hover)
          (push (a2ui-canvas-bench--time 200
                  (let* ((l (a2ui-canvas-bench--layout surface))
                         (entries (if (setq flip (not flip))
                                      (vconcat (plist-get l :ops)
                                               (list (a2ui-canvas-bench--hover-entry dry)))
                                    (plist-get l :ops))))
                    (a2ui-canvas-paint strip-buffer (* scale w) (* scale strip-hh) scale
                                       (a2ui-canvas--strip-ops
                                        entries strip-y0 w strip-hh
                                        (plist-get a2ui-canvas-layout-default-theme :background)))))
                strip)
          (push (a2ui-canvas-bench--time 100
                  (a2ui-set surface "/service" (format "checkout-api-%d" (cl-incf i)))
                  (let* ((l (a2ui-canvas-bench--layout surface))
                         (damage (a2ui-canvas-bench--grow
                                  (a2ui-canvas-bench--box l "f-service@") 2)))
                    (a2ui-canvas-paint buffer (* scale w) (* scale h) scale
                                       (a2ui-canvas-bench--damaged (plist-get l :ops) damage)
                                       damage)))
                key)
          (a2ui-set surface "/service" "checkout-api")))
      (dolist (row (list full hover strip key))
        (let ((row (reverse row)))
          (push (list (car row) (nth 1 row) (nth 2 row)) rows)))
      (list :rows (nreverse rows)
            :width w :height h
            :components (hash-table-count (a2ui-surface-components surface))
            :ops (length (plist-get layout :ops))
            :runs (length (a2ui-canvas-bench--text-runs layout))
            :fonts (plist-get (a2ui-canvas-layout-default-fonts) :prose)))))

(defun a2ui-canvas-bench-table (result)
  "Return the table of RESULT, from `a2ui-canvas-bench-run', as a string."
  (let* ((w (plist-get result :width))
         (h (plist-get result :height))
         (cell (lambda (ms) (if (eq ms 'none) "not in the module" (a2ui-canvas-bench--ms ms)))))
    (concat
     (format "| Step | 1x (%dx%d) | 2x (%dx%d) |\n| --- | --- | --- |\n"
             w h (* 2 w) (* 2 h))
     (mapconcat (pcase-lambda (`(,step ,one ,two))
                  (format "| %s | %s | %s |" step (funcall cell one)
                          (if two (funcall cell two) "same")))
                (plist-get result :rows)
                "\n")
     "\n")))

(defun a2ui-canvas-bench-main ()
  "Run the canvas benchmark and print its table.
Exit with status 1 and a message when the canvas module is not built."
  (unless (a2ui-canvas-module-p)
    (princ (format "a2ui-canvas-bench: the canvas module is not loaded (%s).\n\
Build it first with `make canvas-module' in the checkout, then run again.\n"
                   (or (a2ui-canvas-module-file) "this Emacs cannot load modules"))
           #'external-debugging-output)
    (kill-emacs 1))
  (a2ui-canvas-bench--compile)
  (let ((result (a2ui-canvas-bench-run)))
    (princ (format "Emacs %s, %s, byte code: %s, prose font %S\n"
                   emacs-version system-configuration
                   (compiled-function-p (symbol-function 'a2ui-canvas-layout-surface))
                   (plist-get result :fonts)))
    (princ (format "Surface %dx%d logical: %d components, %d draw ops, %d text runs\n\n"
                   (plist-get result :width) (plist-get result :height)
                   (plist-get result :components) (plist-get result :ops)
                   (plist-get result :runs)))
    (princ (a2ui-canvas-bench-table result))))

;; Run when this file is the target of -l in a batch Emacs.
(when (and noninteractive load-file-name
           (member (file-name-nondirectory load-file-name)
                   (mapcar #'file-name-nondirectory command-line-args)))
  (a2ui-canvas-bench-main)
  (kill-emacs 0))

(provide 'a2ui-canvas-bench)
;;; a2ui-canvas-bench.el ends here
