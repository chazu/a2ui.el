;;; live-chart.el --- A live chart fed by data-model updates -*- lexical-binding: t; -*-

;;; Commentary:

;; A scripted agent runs a simulated load test against three pods and
;; charts it as it goes.  There is no service and no model: the "agent"
;; is Lisp that speaks only A2UI messages and reacts to the actions you
;; send back.
;;
;;   (load "/path/to/a2ui.el/examples/live-chart.el")
;;   M-x a2ui-example-live-chart
;;
;; The agent sends its components once: a Chart of p95 latency by pod,
;; with a threshold rule, and a bar Chart of errors summed by pod, both
;; bound to the data model.  After that it only appends rows, one
;; updateDataModel per pod, twice a second, and the charts redraw as
;; the data arrives (at most `a2ui-chart-max-redraws-per-second' times
;; a second, always ending on the latest data).  Partway through, pod-b
;; starts to run hot.
;;
;; Click a point, or move to it with n and p (<up> and <down> change
;; pod) and press RET: the chart sends `inspect' with the point's row
;; as context.datum, and the agent answers below the chart.  Where
;; images cannot show, the charts are tables, and RET on a row's first
;; cell does the same.

;;; Code:

(require 'a2ui)
(require 'cl-lib)

(defvar a2ui-live-chart-tick-seconds 0.5
  "Seconds between samples, or nil to tick only when told (tests).")

(defvar a2ui-live-chart--defer (lambda (fn) (run-at-time 0 nil fn))
  "How an action's handler is run: later, outside the click.")

(defconst a2ui-live-chart--surface "load-test")
(defconst a2ui-live-chart--pods '("pod-a" "pod-b" "pod-c"))
(defconst a2ui-live-chart--samples 120
  "Samples a run takes before it stops on its own.")
(defconst a2ui-live-chart--slo 300
  "The p95 latency objective in milliseconds, drawn as a rule.")

(cl-defstruct (a2ui-live-chart-run (:constructor a2ui-live-chart--run) (:copier nil))
  session timer (tick 0) (seed 20261115) paused stopped (rows 0) (error-rows 0))

(defvar a2ui-live-chart--current nil
  "The load test on screen.")

(defun a2ui-live-chart--rand (run)
  "Return the next pseudo-random float in [0, 1) of RUN.
Each run has its own generator, so every run plays the same way."
  (setf (a2ui-live-chart-run-seed run)
        (mod (+ (* (a2ui-live-chart-run-seed run) 1103515245) 12345) 2147483648))
  (/ (a2ui-live-chart-run-seed run) 2147483648.0))

(defun a2ui-live-chart--send (run type body)
  "Send RUN's surface a message of TYPE with BODY."
  (puthash "surfaceId" a2ui-live-chart--surface body)
  (a2ui-apply-message (a2ui-live-chart-run-session run) (a2ui-obj "version" "v0.9" type body)))

(defun a2ui-live-chart--data (run path value)
  "Set PATH of RUN's data model to VALUE."
  (a2ui-live-chart--send run "updateDataModel" (a2ui-obj "path" path "value" value)))

(defun a2ui-live-chart--components ()
  "Return the surface's components, as JSON."
  (a2ui-json-parse
   (format "[
 {\"id\":\"root\",\"component\":\"Column\",\"children\":[\"title\",\"status\",\"latency\",\"errors\",\"answer\",\"buttons\"]},
 {\"id\":\"title\",\"component\":\"Text\",\"variant\":\"h3\",\"text\":\"Load test: checkout-api\"},
 {\"id\":\"status\",\"component\":\"Text\",\"variant\":\"caption\",\"text\":{\"path\":\"/status\"}},
 {\"id\":\"latency\",\"component\":\"Chart\",\"title\":\"p95 latency by pod\",\"data\":{\"path\":\"/latency\"},
  \"spec\":{\"layer\":[
    {\"mark\":{\"type\":\"line\",\"point\":true},
     \"encoding\":{\"x\":{\"field\":\"t\",\"type\":\"quantitative\",\"title\":\"Seconds\"},
                 \"y\":{\"field\":\"ms\",\"type\":\"quantitative\",\"title\":\"p95 (ms)\"},
                 \"color\":{\"field\":\"pod\",\"type\":\"nominal\",\"title\":\"Pod\"}}},
    {\"mark\":{\"type\":\"rule\",\"color\":\"error\"},\"encoding\":{\"y\":{\"datum\":%d}}}]},
  \"action\":{\"event\":{\"name\":\"inspect\",\"context\":{\"view\":\"latency\"}}}},
 {\"id\":\"errors\",\"component\":\"Chart\",\"title\":\"Errors by pod\",\"height\":160,\"data\":{\"path\":\"/errors\"},
  \"spec\":{\"mark\":\"bar\",
           \"encoding\":{\"x\":{\"field\":\"pod\",\"type\":\"nominal\",\"title\":\"Pod\"},
                       \"y\":{\"field\":\"n\",\"aggregate\":\"sum\",\"title\":\"Errors\"},
                       \"color\":{\"value\":\"warning\"}}},
  \"action\":{\"event\":{\"name\":\"inspect\",\"context\":{\"view\":\"errors\"}}}},
 {\"id\":\"answer\",\"component\":\"Text\",\"text\":{\"path\":\"/answer\"}},
 {\"id\":\"buttons\",\"component\":\"Row\",\"children\":[\"pause\",\"stop\"]},
 {\"id\":\"pause_label\",\"component\":\"Text\",\"text\":\"Pause or resume\"},
 {\"id\":\"pause\",\"component\":\"Button\",\"child\":\"pause_label\",\"action\":{\"event\":{\"name\":\"toggle\"}}},
 {\"id\":\"stop_label\",\"component\":\"Text\",\"text\":\"Stop\"},
 {\"id\":\"stop\",\"component\":\"Button\",\"child\":\"stop_label\",\"action\":{\"event\":{\"name\":\"stop\"}}}]"
           a2ui-live-chart--slo)))

(defun a2ui-live-chart--status (run)
  "Show RUN's progress."
  (a2ui-live-chart--data
   run "/status"
   (format "%s · %d samples · SLO p95 < %d ms"
           (cond ((a2ui-live-chart-run-stopped run) "Stopped")
                 ((a2ui-live-chart-run-paused run) "Paused")
                 (t "Running"))
           (a2ui-live-chart-run-tick run) a2ui-live-chart--slo)))

(defun a2ui-live-chart--latency (run pod)
  "Return POD's simulated p95 latency in RUN at this tick."
  (let* ((tick (a2ui-live-chart-run-tick run))
         (base (pcase pod ("pod-a" 140) ("pod-b" 160) (_ 150)))
         ;; pod-b's cache fills from tick 20 and it slows down.
         (heat (if (and (equal pod "pod-b") (> tick 20)) (* 7 (- tick 20)) 0)))
    (round (+ base heat (* 40 (a2ui-live-chart--rand run))))))

(defun a2ui-live-chart-tick (run)
  "Take one sample of every pod in RUN and append it to the charts' data.
Each pod's row is a separate update, as a streaming agent would send it."
  (unless (or (a2ui-live-chart-run-paused run) (a2ui-live-chart-run-stopped run))
    (cl-incf (a2ui-live-chart-run-tick run))
    (let ((seconds (* (a2ui-live-chart-run-tick run) (or a2ui-live-chart-tick-seconds 0.5))))
      (dolist (pod a2ui-live-chart--pods)
        (let ((ms (a2ui-live-chart--latency run pod)))
          (a2ui-live-chart--data run (format "/latency/%d" (a2ui-live-chart-run-rows run))
                                 (a2ui-obj "t" seconds "pod" pod "ms" ms))
          (cl-incf (a2ui-live-chart-run-rows run))
          (when (> ms 400)
            (a2ui-live-chart--data run (format "/errors/%d" (a2ui-live-chart-run-error-rows run))
                                   (a2ui-obj "pod" pod "n" 1 "t" seconds))
            (cl-incf (a2ui-live-chart-run-error-rows run))))))
    (a2ui-live-chart--status run)
    (when (>= (a2ui-live-chart-run-tick run) a2ui-live-chart--samples)
      (a2ui-live-chart--stop run))))

(defun a2ui-live-chart--stop (run)
  "Stop RUN's sampling."
  (when (timerp (a2ui-live-chart-run-timer run))
    (cancel-timer (a2ui-live-chart-run-timer run)))
  (setf (a2ui-live-chart-run-timer run) nil
        (a2ui-live-chart-run-stopped run) t)
  (a2ui-live-chart--status run))

(defun a2ui-live-chart--answer (datum view)
  "Return what the agent says about DATUM, a point clicked in VIEW."
  (if (equal view "errors")
      (format "%s has had %s errors (p95 above 400 ms) so far."
              (gethash "pod" datum) (gethash "sum_n" datum))
    (let ((ms (gethash "ms" datum)))
      (format "%s at %ss: p95 %s ms, %s."
              (gethash "pod" datum) (gethash "t" datum) ms
              (if (and (numberp ms) (> ms a2ui-live-chart--slo))
                  (format "over the %d ms objective; its cache is full and it is evicting" a2ui-live-chart--slo)
                "within the objective")))))

(defun a2ui-live-chart--handle (run name context)
  "Handle action NAME with CONTEXT on RUN."
  (pcase name
    ("inspect"
     (let ((datum (gethash "datum" context)))
       (when (hash-table-p datum)
         (a2ui-live-chart--data run "/answer" (a2ui-live-chart--answer datum (gethash "view" context))))))
    ("toggle"
     (unless (a2ui-live-chart-run-stopped run)
       (setf (a2ui-live-chart-run-paused run) (not (a2ui-live-chart-run-paused run)))
       (a2ui-live-chart--status run)))
    ("stop" (a2ui-live-chart--stop run))))

(defun a2ui-live-chart-start (&optional session)
  "Start the load test on SESSION, a new one by default; return the run."
  (when a2ui-live-chart--current (a2ui-live-chart--stop a2ui-live-chart--current))
  (let* ((run (a2ui-live-chart--run))
         (session (or session
                      (let ((s (a2ui-session-create :name "load-test-agent")))
                        (a2ui-vui-attach s)
                        s))))
    (setf (a2ui-live-chart-run-session run) session
          (a2ui-session-send-action-fn session)
          (lambda (message _metadata)
            (when-let* ((action (gethash "action" message)))
              (funcall a2ui-live-chart--defer
                       (lambda ()
                         (a2ui-live-chart--handle run (gethash "name" action)
                                                  (or (gethash "context" action) (a2ui-obj)))))))
          a2ui-live-chart--current run)
    (a2ui-live-chart--send run "createSurface" (a2ui-obj "catalogId" a2ui-emacs-catalog-id))
    (a2ui-live-chart--send run "updateComponents" (a2ui-obj "components" (a2ui-live-chart--components)))
    (a2ui-live-chart--send run "updateDataModel"
                           (a2ui-obj "value" (a2ui-obj "latency" [] "errors" []
                                                       "answer" "Click a point, or move with n and p and press RET.")))
    (a2ui-live-chart--status run)
    (when a2ui-live-chart-tick-seconds
      (setf (a2ui-live-chart-run-timer run)
            (run-at-time a2ui-live-chart-tick-seconds a2ui-live-chart-tick-seconds
                         #'a2ui-live-chart-tick run)))
    run))

(defun a2ui-example-live-chart ()
  "Show a load test charted live by a scripted agent."
  (interactive)
  (a2ui-live-chart-start)
  nil)

(provide 'live-chart)
;;; live-chart.el ends here
