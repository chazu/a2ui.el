;;; drive-state.el --- Watch state_agent.py's live chart -*- lexical-binding: t; -*-

;;; Commentary:

;; Plays the user against examples/agents/state_agent.py in batch
;; Emacs: asks for the load test, opens the state viewer, and prints
;; the surface and the viewer as the agent's STATE_DELTA events stream
;; in.  Batch Emacs draws the Chart as its text table, so the rows
;; growing are what shows the chart following the state.
;;
;;   STEPS=8 uv run examples/agents/state_agent.py &
;;   eldev -p emacs --batch -l examples/agents/drive-state.el \
;;     -f a2ui-drive-state http://127.0.0.1:8771/
;;
;; Exits non-zero if the chart did not follow the state.

;;; Code:

(require 'a2ui)

(defun a2ui-drive-state--settle (buffer)
  "Wait until the vui root in BUFFER has no render pending."
  (let ((root (vui-get-instance buffer))
        (deadline (+ (float-time) 5)))
    (while (and root (vui-instance-render-timer root) (< (float-time) deadline))
      (sleep-for 0.01))))

(defun a2ui-drive-state--text (buffer)
  "Return BUFFER's text once its renders are done."
  (a2ui-drive-state--settle buffer)
  (with-current-buffer buffer (buffer-substring-no-properties (point-min) (point-max))))

(defun a2ui-drive-state ()
  "Run the shared state example against the URL in `command-line-args-left'."
  (let* ((url (pop command-line-args-left))
         (a2ui-agui-agents `(("state" :url ,url)))
         (a2ui-agui-state-refresh-seconds 0.5)
         (agent (a2ui-agui-connect "state"))
         (session (a2ui-agui-agent-session agent))
         (deadline (+ (float-time) 120))
         (samples nil))
    (a2ui-agui-send-message agent "watch the load test")
    (while (and (not (a2ui-session-surface session "load_test")) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (a2ui-agui-show-state agent)
    (while (and (a2ui-agui-running-p agent) (< (float-time) deadline))
      (accept-process-output nil 0.25)
      (let ((n (length (gethash "latency" (a2ui-agui-agent-state agent)))))
        (unless (eql n (car samples)) (push n samples))))
    (sleep-for 0.6)                     ; the viewer's last trailing rebuild
    (accept-process-output nil 0.1)
    (let* ((surface (a2ui-session-surface session "load_test"))
           (buffer (car (a2ui-vui--view session "load_test")))
           (viewer (car (a2ui-vui--view session "a2ui-agui-state")))
           (rows (length (a2ui-get surface "/agui/state/latency"))))
      (princ (format "--- load_test\n%s\n" (a2ui-drive-state--text buffer)))
      (princ (format "--- state viewer\n%s\n" (a2ui-drive-state--text viewer)))
      (princ (format "--- samples seen while streaming: %s\n" (reverse samples)))
      (princ (format "--- %d rows at /agui/state/latency; status %s\n"
                     rows (a2ui-agui-agent-status agent)))
      (unless (and (> rows 3) (> (length samples) 2)
                   (equal (a2ui-agui-agent-status agent) "idle")
                   (string-search "pod-b" (a2ui-drive-state--text buffer)))
        (kill-emacs 1)))))

(provide 'drive-state)
;;; drive-state.el ends here
