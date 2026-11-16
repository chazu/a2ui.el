;;; a2ui-examples-test.el --- The examples still render and run -*- lexical-binding: t; -*-

;;; Commentary:

;; Each example in examples/ is driven as a user would: the forms are
;; replayed and their gated buttons pressed, the saved release
;; checklist is recalled, and the Kubernetes rollout is played to the
;; end along each of its decisions, the live chart is fed and
;; clicked, and the live canvas charts are fed with canvas stubbed in
;; and out.  None of them may draw a validation error.  The canvas
;; probe needs an Emacs 32 GUI frame, so here it only has to bow out
;; cleanly.

;;; Code:

(require 'ert)
(require 'a2ui)

(eval-and-compile
  (defconst a2ui-examples-test--root
    (expand-file-name ".." (file-name-directory (macroexp-file-name)))
    "The repository root.")
  (load (expand-file-name "examples/k8s-rollout.el" a2ui-examples-test--root) nil t)
  (load (expand-file-name "examples/live-chart.el" a2ui-examples-test--root) nil t)
  (load (expand-file-name "examples/live-canvas-chart.el" a2ui-examples-test--root) nil t)
  (load (expand-file-name "examples/canvas-probe.el" a2ui-examples-test--root) nil t))

(defun a2ui-examples-test--settle (buffer)
  "Wait until BUFFER has no render pending."
  (let ((root (vui-get-instance buffer)))
    (while (and root (vui-instance-render-timer root)) (sleep-for 0.01))))

(defun a2ui-examples-test--press (buffer key)
  "Press the widget at KEY in BUFFER."
  (with-current-buffer buffer
    (a2ui-examples-test--settle buffer)
    (should (vui-goto-key key))
    (vui-activate)
    (a2ui-examples-test--settle buffer)))

(defmacro a2ui-examples-test--with-session (spec &rest body)
  "Run BODY with a session bound as SPEC says: (SESSION SENT ERRORS).
SENT collects outbound actions and ERRORS outbound errors, newest first."
  (declare (indent 1) (debug t))
  (pcase-let ((`(,session ,sent ,errors) spec))
    `(let* ((a2ui-log-messages nil)
            (,sent nil)
            (,errors nil)
            (,session (a2ui-session-create
                       :name "example"
                       :directory a2ui-examples-test--root
                       :send-action-fn (lambda (m _)
                                         (if (gethash "error" m) (push m ,errors) (push m ,sent))))))
       (a2ui-vui-attach ,session)
       (unwind-protect (progn ,@body)
         (dolist (id (a2ui-session-surface-ids ,session))
           (when-let* ((buffer (car (a2ui-vui--view ,session id))))
             (kill-buffer buffer)))))))

(defun a2ui-examples-test--replay (session file)
  "Replay examples/FILE into SESSION."
  (dolist (m (a2ui-read-jsonl (expand-file-name (concat "examples/" file) a2ui-examples-test--root)))
    (a2ui-apply-message session m)))

(ert-deftest a2ui-examples-intake-form ()
  (a2ui-examples-test--with-session (session sent errors)
    (a2ui-examples-test--replay session "intake-form.jsonl")
    (let ((buffer (car (a2ui-vui--view session "intake")))
          (surface (a2ui-session-surface session "intake")))
      ;; The agent couldn't guess the reviewer, so Start waits for one.
      (a2ui-examples-test--press buffer "start@")
      (should-not sent)
      (a2ui-set surface "/cache/reviewer" "@ada")
      (a2ui-examples-test--press buffer "start@")
      (let ((context (gethash "context" (gethash "action" (car sent)))))
        (should (equal (gethash "reviewer" context) "@ada"))
        (should (equal (gethash "strategy" context) ["inproc"]))
        (should (equal (gethash "budget" context) 64))
        (should (= (length (gethash "sites" context)) 3))))
    (should-not errors)))

(ert-deftest a2ui-examples-release-checklist ()
  (a2ui-examples-test--with-session (session sent errors)
    (a2ui-examples-test--replay session "release-checklist.jsonl")
    (let ((buffer (car (a2ui-vui--view session "release")))
          (surface (a2ui-session-surface session "release")))
      (a2ui-examples-test--press buffer "release_btn@")
      (should-not sent)
      (dolist (check '("tests" "lint" "header" "changelog_file" "readme" "tree"))
        (a2ui-set surface (concat "/checks/" check) t))
      (a2ui-examples-test--press buffer "release_btn@")
      (should (equal (gethash "version" (gethash "context" (gethash "action" (car sent)))) "0.2.0")))
    (should-not errors)))

(ert-deftest a2ui-examples-saved-release-checklist ()
  ;; .a2ui/release.json is the release checklist with its data cleared,
  ;; saved by save_a2ui.  Its components must not drift from the example.
  (a2ui-examples-test--with-session (session sent errors)
    (let ((a2ui-library-directory ".a2ui"))
      (should (equal (a2ui-library-recall session "release") "release"))
      (let ((saved (a2ui-session-surface session "release"))
            (example (a2ui-session-create :name "example")))
        (a2ui-examples-test--replay example "release-checklist.jsonl")
        (should (equal (a2ui-json-encode (a2ui-library--snapshot saved nil))
                       (a2ui-json-encode
                        (let ((s (a2ui-library--snapshot (a2ui-session-surface example "release") nil)))
                          (puthash "data" (a2ui-surface-data saved) (gethash "surface" s))
                          s))))
        (should (equal (a2ui-get saved "/commits") []))
        (should (eq (a2ui-get saved "/checks/tests") :false))))
    (should-not sent)
    (should-not errors)))

(defun a2ui-examples-test--rollout (decide)
  "Play the rollout example to its end, choosing with DECIDE at a pause.
DECIDE is called with the run and its surface buffer.  Return the run."
  (let ((run nil))
    (a2ui-examples-test--with-session (session sent errors)
      (let ((a2ui-k8s-tick-seconds nil)
            (a2ui-k8s--defer #'funcall))
        (setq run (a2ui-k8s-start session))
        (let ((buffer (car (a2ui-vui--view session a2ui-k8s--surface))))
          (a2ui-examples-test--press buffer "start@")
          (should (eq (a2ui-k8s-run-phase run) 'rolling))
          (dotimes (_ 200)
            (unless (eq (a2ui-k8s-run-phase run) 'done)
              (a2ui-k8s--tick run)
              (when (eq (a2ui-k8s-run-phase run) 'decision)
                (funcall decide run buffer))))))
      (ignore sent)
      (should-not errors))
    run))

(defun a2ui-examples-test--steps (run)
  "Return the statuses of RUN's plan steps by id."
  (mapcar (lambda (s) (cons (plist-get s :id) (plist-get s :status))) (a2ui-k8s-run-steps run)))

(ert-deftest a2ui-examples-rollout-accept-fix ()
  (let ((run (a2ui-examples-test--rollout
              (lambda (run buffer)
                (let ((w (a2ui-k8s-run-world run)))
                  ;; Let the user think: the drain stays blocked meanwhile.
                  (dotimes (_ 6) (a2ui-k8s--tick run))
                  (should (> (a2ui-k8s-world-blocked w) 0))
                  (should (string-match-p "OOMKilled" (a2ui-k8s-run-pause-reason run)))
                  ;; RET on the crashing pod describes it.
                  (let ((name (a2ui-k8s-pod-name (a2ui-k8s--crashing-pod run))))
                    (with-current-buffer buffer
                      (a2ui-examples-test--settle buffer)
                      (goto-char (point-min))
                      (search-forward name)
                      (goto-char (match-beginning 0)))
                    (with-current-buffer buffer (vui-activate))
                    (should (equal (a2ui-k8s-run-detail-pod run) name)))
                  (a2ui-examples-test--press buffer "fix@/accept"))))))
    (let ((w (a2ui-k8s-run-world run)))
      (should (eq (a2ui-k8s-run-phase run) 'done))
      (should (a2ui-k8s-run-fixed run))
      (should (equal (a2ui-k8s-rs-limit (a2ui-k8s-world-target w)) 768))
      (should (seq-every-p (lambda (p) (eq (a2ui-k8s-pod-rs p) (a2ui-k8s-world-target w)))
                           (a2ui-k8s-world-pods w)))
      (should (a2ui-k8s-world-drained w))
      (should (seq-every-p (lambda (s) (equal (cdr s) "✓")) (a2ui-examples-test--steps run))))))

(ert-deftest a2ui-examples-rollout-roll-back ()
  (let ((run (a2ui-examples-test--rollout
              (lambda (_run buffer) (a2ui-examples-test--press buffer "undo@")))))
    (should (eq (a2ui-k8s-run-phase run) 'done))
    (should (a2ui-k8s-run-rolled-back run))
    (should (equal (a2ui-k8s-rs-image (a2ui-k8s-world-target (a2ui-k8s-run-world run))) "2.13.4"))
    (should (equal (alist-get 'rollback (a2ui-examples-test--steps run)) "✓"))))

(ert-deftest a2ui-examples-rollout-resume-then-roll-back ()
  ;; Resuming as is buys three more restarts; then the agent asks again.
  (let* ((pauses 0)
         (run (a2ui-examples-test--rollout
               (lambda (_run buffer)
                 (cl-incf pauses)
                 (a2ui-examples-test--press buffer (if (= pauses 1) "resume@" "undo@"))))))
    (should (= pauses 2))
    (should (a2ui-k8s-run-rolled-back run))
    (should (eq (a2ui-k8s-run-phase run) 'done))))

;;;; Live chart

(ert-deftest a2ui-examples-live-chart ()
  (a2ui-examples-test--with-session (session sent errors)
    (let ((a2ui-live-chart-tick-seconds nil)
          (a2ui-live-chart--defer #'funcall)
          (a2ui-chart-max-redraws-per-second 1e9))
      (let* ((run (a2ui-live-chart-start session))
             (surface (a2ui-session-surface session a2ui-live-chart--surface))
             (buffer (car (a2ui-vui--view session a2ui-live-chart--surface))))
        (dotimes (_ 60) (a2ui-live-chart-tick run))
        (a2ui-examples-test--settle buffer)
        (should (= (length (a2ui-get surface "/latency")) 180))
        ;; pod-b runs hot, and its errors are charted.
        (should (> (length (a2ui-get surface "/errors")) 0))
        (with-current-buffer buffer
          (should (string-search "Running · 60 samples" (buffer-string)))
          ;; In batch Emacs the charts are tables; a row sends its datum.
          (should (string-search "p95 latency by pod" (buffer-string))))
        (a2ui-examples-test--press buffer "latency@/row/0")
        (should (string-match-p "\\`pod-a at 0.5s: p95 [0-9]+ ms, within the objective\\.\\'"
                                (a2ui-get surface "/answer")))
        (a2ui-examples-test--press buffer "errors@/row/0")
        (should (string-match-p "\\`pod-b has had [0-9]+ errors" (a2ui-get surface "/answer")))
        ;; Paused, it samples nothing; stopped, it is done.
        (a2ui-examples-test--press buffer "pause@")
        (a2ui-live-chart-tick run)
        (should (= (a2ui-live-chart-run-tick run) 60))
        (a2ui-examples-test--press buffer "stop@")
        (should (a2ui-live-chart-run-stopped run))
        (ignore sent)))
    (should-not errors)))

;;;; Live canvas chart

(defvar a2ui-examples-test--clock 0.0
  "The time the live canvas example sees.")

(defmacro a2ui-examples-test--with-live-canvas (spec canvas &rest body)
  "Run BODY on the live canvas example, ticked by hand.
SPEC is (RUN SURFACE BUFFER REFRESHED ERRORS).  The frame shows SVG,
and canvas images too when CANVAS is non-nil; REFRESHED collects the
canvas specs refreshed, newest first.  Every chart is drawn on every
change, as a hybrid where canvas is in.  The example's clock, for its
one-second windows, is `a2ui-examples-test--clock', which starts at 100."
  (declare (indent 2))
  (pcase-let ((`(,run ,surface ,buffer ,refreshed ,errors) spec))
    `(let ((,refreshed nil))
       (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'always)
                 ((symbol-function 'a2ui-emacs-chart-canvas-p)
                  (lambda () (and ,canvas (not (eq a2ui-chart-renderer 'svg)))))
                 ((symbol-function 'a2ui-emacs--canvas-refresh)
                  (lambda (spec) (push spec ,refreshed))))
         (a2ui-examples-test--with-session (session sent ,errors)
           (let* ((a2ui-live-canvas-chart-hz nil)
                  (a2ui-live-canvas-chart-seconds nil)
                  (a2ui-examples-test--clock 100.0)
                  (a2ui-live-canvas-chart--now (lambda () a2ui-examples-test--clock))
                  (a2ui-chart-renderer 'canvas)
                  (a2ui-chart-max-redraws-per-second 1e9)
                  (a2ui-chart-canvas-max-fps 1e9)
                  (,run (a2ui-live-canvas-chart-start session))
                  (,surface (a2ui-session-surface session a2ui-live-canvas-chart--surface))
                  (,buffer (car (a2ui-vui--view session a2ui-live-canvas-chart--surface))))
             (ignore sent)
             (unwind-protect (progn ,@body)
               (a2ui-live-canvas-chart--stop ,run))))))))

(defun a2ui-examples-test--live-canvas-ticks (run buffer n)
  "Tick RUN N times, letting BUFFER render after each."
  (dotimes (_ n)
    (a2ui-live-canvas-chart-tick run)
    (a2ui-examples-test--settle buffer)))

(ert-deftest a2ui-examples-live-canvas-chart ()
  (a2ui-examples-test--with-live-canvas (run surface buffer refreshed errors) t
    (a2ui-examples-test--live-canvas-ticks run buffer 3)
    ;; The data slides and moves through `a2ui-set', at full size.
    (should (= (length (a2ui-get surface "/line")) 1000))
    (should (= (length (a2ui-get surface "/scatter")) 5000))
    (should (= (length (a2ui-get surface "/area")) 120))
    (should (equal (gethash "t" (aref (a2ui-get surface "/line") 999))
                   (1- (a2ui-live-canvas-chart-run-sample run))))
    ;; All three are hybrids, refreshed on every tick.
    (dolist (key '("line@" "scatter@" "area@"))
      (should (eq (a2ui-emacs--chart-mode (a2ui-emacs--chart-state surface key)) 'canvas)))
    (should (>= (length refreshed) 9))
    ;; Every stage of every chart was timed, and the render once a tick.
    (let ((totals (a2ui-live-canvas-chart-run-totals run)))
      (pcase-dolist (`(,title ,_ ,_) a2ui-live-canvas-chart--charts)
        (should (eq (gethash title (a2ui-live-canvas-chart-run-modes run)) 'canvas))
        (should (= (cdr (gethash (cons 'write title) totals)) 3))
        (dolist (stage '(scene paint refresh))
          (should (>= (cdr (gethash (cons stage title) totals)) 3))))
      (should (>= (cdr (gethash '(render) totals)) 3)))
    ;; A second later the header line shows the rates and costs.
    ;; (`format-mode-line' gives "" in batch, so the header is made directly.)
    (with-current-buffer buffer
      (should (equal header-line-format '(:eval (a2ui-live-canvas-chart--header))))
      (should (string-suffix-p "live-canvas  │ measuring…" (a2ui-live-canvas-chart--header))))
    (setq a2ui-examples-test--clock 101.0)
    (a2ui-live-canvas-chart--roll run a2ui-examples-test--clock)
    (let ((header (with-current-buffer buffer (a2ui-live-canvas-chart--header))))
      (should (string-match-p "line 3 fps canvas  scatter 3 fps canvas  area 3 fps canvas" header))
      (should (string-match-p "ms/frame write [0-9.]+ render [0-9.]+ scene [0-9.]+ paint [0-9.]+ refresh [0-9.]+\\'"
                              header)))
    (let ((report (a2ui-live-canvas-chart-report-text run)))
      (should (string-match-p "^5,000-point scatter +canvas +[0-9.]+ +[0-9.]+ +[0-9.]+ +[0-9.]+ +[0-9.]+$" report)))
    ;; Stopped, it feeds nothing more and times nothing more.
    (a2ui-live-canvas-chart-stop)
    (a2ui-live-canvas-chart-tick run)
    (should (= (a2ui-live-canvas-chart-run-tick run) 3))
    (should-not (advice-member-p #'a2ui-live-canvas-chart--around-scene 'a2ui-chart-scene))
    (should-not errors)))

(ert-deftest a2ui-examples-live-canvas-chart-without-canvas ()
  ;; Without canvas images (Emacs 29 to 31) the charts are SVG.
  (a2ui-examples-test--with-live-canvas (run surface buffer refreshed errors) nil
    (a2ui-examples-test--live-canvas-ticks run buffer 1)
    (dolist (key '("line@" "scatter@" "area@"))
      (should (eq (a2ui-emacs--chart-mode (a2ui-emacs--chart-state surface key)) 'svg)))
    (should (eq (gethash "5,000-point scatter" (a2ui-live-canvas-chart-run-modes run)) 'svg))
    (should-not refreshed)
    (should-not errors)))

(ert-deftest a2ui-examples-canvas-probe-without-canvas ()
  ;; Batch Emacs never has a frame that shows images, even on an
  ;; Emacs 32 GUI build, so the probe says why and does nothing.
  (should (a2ui-canvas-probe--unavailable-reason))
  (when-let* ((old (get-buffer a2ui-canvas-probe--buffer))) (kill-buffer old))
  (should-not (call-interactively #'a2ui-canvas-probe))
  (should-not (get-buffer a2ui-canvas-probe--buffer))
  (should-not (get-buffer a2ui-canvas-probe--report-buffer)))

(ert-deftest a2ui-examples-canvas-probe-report ()
  ;; One line per question, in order; unanswered ones are SKIP.
  (let ((text (a2ui-canvas-probe--report
               '((fps-640x320 pass "31.0 fps")
                 (scale-first-draw fail "you answered n" "image-size (160 . 80)"))
               '(("Emacs" . "32.0.50")))))
    (should (string-prefix-p "a2ui canvas probe report" text))
    (should (string-search "Emacs: 32.0.50\n" text))
    (should (string-search "FAIL  :scale 0.5 survives the first draw\n      you answered n\n      image-size (160 . 80)\n" text))
    (should (string-search "PASS  canvas-refresh from a 33 ms timer reaches 27 fps at 640x320\n      31.0 fps\n" text))
    (should (string-search "SKIP  alpha shows on a canvas\n" text))
    (should (= (cl-count-if (lambda (line) (string-match-p "\\`\\(PASS\\|FAIL\\|SKIP\\)  " line))
                            (split-string text "\n"))
               (length a2ui-canvas-probe--questions)))))

(provide 'a2ui-examples-test)
;;; a2ui-examples-test.el ends here
