;;; a2ui-agui-test.el --- Tests for the AG-UI transport -*- lexical-binding: t; -*-

;;; Commentary:

;; Recorded SSE streams are fed through the event reducer, split at
;; awkward boundaries, and the run inputs the client would send are
;; checked.  fixtures/agui/scripted/ was recorded from
;; examples/agents/deploy_agent.py with examples/agents/drive-deploy.el;
;; fixtures/agui/middleware.sse follows the event shapes of the AG-UI
;; A2UI middleware.  One test drives a real curl-shaped subprocess.

;;; Code:

(require 'ert)
(require 'a2ui-agui)
;; For `a2ui-goto-waiting' and the Emacs catalog's Section.
(require 'a2ui)
(require 'a2ui-vui-test)

(defconst a2ui-agui-test--dir
  (expand-file-name "fixtures/agui" (file-name-directory (or load-file-name buffer-file-name))))

(defun a2ui-agui-test--read (name)
  "Return the text of fixture NAME."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (insert-file-contents (expand-file-name name a2ui-agui-test--dir)))
    (buffer-string)))

(defun a2ui-agui-test--feed (agent text &optional sizes)
  "Feed TEXT to AGENT in chunks cycling through SIZES (default 1-13)."
  (let ((sizes (or sizes '(1 2 3 5 8 13))) (i 0) (k 0))
    (while (< i (length text))
      (let ((n (min (nth (% k (length sizes)) sizes) (- (length text) i))))
        (a2ui-agui-receive agent (substring text i (+ i n)))
        (setq i (+ i n) k (1+ k))))))

(defvar a2ui-agui-test--inputs nil
  "Run inputs sent in the current test, newest first.")

(defmacro a2ui-agui-test--with-agent (spec &rest body)
  "Run BODY with an agent whose runs replay recorded streams.
SPEC is (AGENT FIXTURES [CONFIG]): each run consumes the next of the
fixture files FIXTURES, fed in small chunks."
  (declare (indent 1))
  (let ((queue (make-symbol "queue")))
    `(let* ((,queue (copy-sequence ,(nth 1 spec)))
            (a2ui-agui-test--inputs nil)
            (a2ui-agui-session-functions nil)
            (a2ui-agui-text-functions nil)
            (a2ui-message-functions nil)
            (a2ui-agui-catalog-detail nil)
            (a2ui-tools--external-waits nil)
            (a2ui-waiting-functions nil)
            (a2ui-waiting-change-hook nil)
            (a2ui-agui-post-function
             (lambda (agent body)
               (push (a2ui-json-parse body) a2ui-agui-test--inputs)
               (when-let* ((fixture (pop ,queue)))
                 (a2ui-agui-test--feed agent (a2ui-agui-test--read fixture)))
               (a2ui-agui--run-ended agent 0 "")
               nil))
            (,(car spec) (a2ui-agui-create "test" ,(or (nth 2 spec) '(list :url "http://agent")))))
       ,@body)))

(defun a2ui-agui-test--roles (input)
  "Return the roles of INPUT's messages."
  (mapcar (lambda (m) (gethash "role" m)) (gethash "messages" input)))

(defun a2ui-agui-test--last-input ()
  "Return the most recent run input."
  (car a2ui-agui-test--inputs))

(defun a2ui-agui-test--event (agent json)
  "Feed the single event JSON to AGENT."
  (a2ui-agui-receive agent (concat "data: " json "\n\n")))

;;;; SSE

(ert-deftest a2ui-agui-sse-framing ()
  (let ((parsed (a2ui-agui-sse-parse "" ": comment\n\nevent: x\ndata: {\"a\":\ndata: 1}\nid: 7\n\ndata:{\"b\":2}\n\ndata: {\"c\"")))
    (should (equal (car parsed) '("{\"a\":\n1}" "{\"b\":2}")))
    (should (equal (cdr parsed) "data: {\"c\""))
    (should (equal (car (a2ui-agui-sse-parse (cdr parsed) ":3}\r\n\r\n")) '("{\"c\":3}")))))

(ert-deftest a2ui-agui-chunking-does-not-matter ()
  (let ((whole nil) (split nil))
    (dolist (sizes '((100000) (1) (7 3 11)))
      (a2ui-agui-test--with-agent (agent nil)
        (a2ui-agui-test--feed agent (a2ui-agui-test--read "scripted/deploy-1.sse") sizes)
        (let ((summary (list (a2ui-json-encode (vconcat (a2ui-agui-agent-messages agent)))
                             (a2ui-session-surface-ids (a2ui-agui-agent-session agent)))))
          (if whole (setq split (cons summary split)) (setq whole summary)))))
    (dolist (s split) (should (equal s whole)))))

;;;; The deploy example, recorded from deploy_agent.py

(ert-deftest a2ui-agui-deploy-render ()
  (a2ui-agui-test--with-agent (agent '("scripted/deploy-1.sse"))
    (a2ui-agui-send-message agent "deploy the billing service")
    (let* ((input (a2ui-agui-test--last-input))
           (session (a2ui-agui-agent-session agent))
           (surface (a2ui-session-surface session "deploy_params")))
      ;; What the client sent.
      (should (equal (gethash "protocolVersion" input) "1.0"))
      (should (equal (a2ui-agui-test--roles input) '("user")))
      (should (equal (gethash "name" (aref (gethash "tools" input) 0)) "render_a2ui"))
      (let ((catalogs (gethash "value" (aref (gethash "context" input) 0))))
        (should (string-prefix-p "Available A2UI catalog:\n- " catalogs))
        (should (string-search a2ui-basic-catalog-id catalogs)))
      (should (eq (gethash "a2uiCatalogAvailable" (gethash "forwardedProps" input)) t))
      ;; What came back: text, a rendered surface, a pending call.
      (should surface)
      (should (a2ui-surface-component surface "go"))
      (should (equal (a2ui-get surface "/form/replicas") "3"))
      (should (equal (a2ui-agui-agent-status agent) "idle"))
      (let ((assistant (seq-find (lambda (m) (equal (gethash "role" m) "assistant"))
                                 (a2ui-agui-agent-messages agent))))
        (should (equal (gethash "content" assistant) "I need a couple of details before I deploy billing."))
        (should (equal (gethash "name" (gethash "function" (aref (gethash "toolCalls" assistant) 0)))
                       "render_a2ui"))))))

(ert-deftest a2ui-agui-deploy-action-interrupt-resume ()
  (a2ui-agui-test--with-agent (agent '("scripted/deploy-1.sse" "scripted/deploy-2.sse" "scripted/deploy-3.sse"))
    (a2ui-agui-send-message agent "deploy the billing service")
    (let* ((session (a2ui-agui-agent-session agent))
           (surface (a2ui-session-surface session "deploy_params")))
      (a2ui-set surface "/form/env" ["prod"])
      (a2ui-set surface "/form/replicas" "5")
      (a2ui-dispatch-action surface (a2ui-surface-component surface "go"))
      ;; The action run: the render call answered, then the action.
      (let* ((input (a2ui-agui-test--last-input))
             (messages (gethash "messages" input)))
        (should (equal (a2ui-agui-test--roles input) '("user" "assistant" "tool" "assistant" "tool")))
        (should (equal (gethash "toolCallId" (aref messages 2))
                       (gethash "id" (aref (gethash "toolCalls" (aref messages 1)) 0))))
        (should (a2ui-agui--json-equal
                 (a2ui-json-parse (gethash "content" (aref messages 2)))
                 (a2ui-json-parse "{\"status\":\"rendered\",\"surfaceIds\":[\"deploy_params\"]}")))
        (let* ((call (aref (gethash "toolCalls" (aref messages 3)) 0))
               (args (a2ui-json-parse (gethash "arguments" (gethash "function" call)))))
          (should (equal (gethash "name" (gethash "function" call)) "log_a2ui_event"))
          (should (equal (gethash "name" args) "deploy"))
          (should (equal (gethash "replicas" (gethash "context" args)) "5"))
          (should (equal (gethash "toolCallId" (aref messages 4)) (gethash "id" call)))
          (should (string-match-p "\\`User performed action \"deploy\" on surface \"deploy_params\" (component: go)\\. Context: "
                                  (gethash "content" (aref messages 4))))))
      ;; The run ended in an interrupt, shown as a surface.
      (should (equal (a2ui-agui-agent-status agent) "interrupted"))
      (let* ((iid (gethash "id" (car (a2ui-agui-agent-interrupts agent))))
             (isurface (a2ui-session-surface session (concat "a2ui-agui-interrupt-" iid))))
        (should isurface)
        (should (equal (gethash "text" (a2ui-surface-component isurface "message"))
                       "Deploy billing to prod with 5 replicas?"))
        (a2ui-dispatch-action isurface (a2ui-surface-component isurface "approve"))
        (should-not (a2ui-session-surface session (concat "a2ui-agui-interrupt-" iid)))
        (let ((resume (aref (gethash "resume" (a2ui-agui-test--last-input)) 0)))
          (should (equal (gethash "interruptId" resume) iid))
          (should (equal (gethash "status" resume) "resolved"))
          (should (eq (gethash "approved" (gethash "payload" resume)) t))))
      ;; The resumed run updated the same surface.
      (should (equal (gethash "children" (a2ui-surface-component surface "root")) ["title" "status"]))
      (should (equal (gethash "text" (a2ui-surface-component surface "status")) "✓ Deployed billing to prod."))
      (should (equal (a2ui-agui-agent-status agent) "idle"))
      (should (= 3 (length a2ui-agui-test--inputs))))))

(ert-deftest a2ui-agui-reject-interrupt ()
  (a2ui-agui-test--with-agent (agent '("scripted/deploy-1.sse" "scripted/deploy-2.sse" nil))
    (a2ui-agui-send-message agent "deploy the billing service")
    (let ((surface (a2ui-session-surface (a2ui-agui-agent-session agent) "deploy_params")))
      (a2ui-dispatch-action surface (a2ui-surface-component surface "go")))
    (let* ((iid (gethash "id" (car (a2ui-agui-agent-interrupts agent))))
           (isurface (a2ui-session-surface (a2ui-agui-agent-session agent)
                                           (concat "a2ui-agui-interrupt-" iid))))
      (a2ui-dispatch-action isurface (a2ui-surface-component isurface "reject"))
      (let ((resume (aref (gethash "resume" (a2ui-agui-test--last-input)) 0)))
        (should (eq (gethash "approved" (gethash "payload" resume)) :false))))))

(ert-deftest a2ui-agui-user-message-answers-pending-first ()
  (a2ui-agui-test--with-agent (agent '("scripted/deploy-1.sse" nil))
    (a2ui-agui-send-message agent "deploy the billing service")
    (a2ui-agui-send-message agent "never mind")
    ;; The open render is answered before the new user message.
    (should (equal (a2ui-agui-test--roles (a2ui-agui-test--last-input))
                   '("user" "assistant" "tool" "user")))))

(ert-deftest a2ui-agui-forwarded-props-encoding ()
  (a2ui-agui-test--with-agent (agent '("scripted/deploy-1.sse" nil)
                                     (list :url "http://agent" :action-encoding 'forwarded-props))
    (a2ui-agui-send-message agent "deploy the billing service")
    (let ((surface (a2ui-session-surface (a2ui-agui-agent-session agent) "deploy_params")))
      (a2ui-dispatch-action surface (a2ui-surface-component surface "go")))
    (let* ((input (a2ui-agui-test--last-input))
           (action (gethash "userAction" (gethash "a2uiAction" (gethash "forwardedProps" input)))))
      (should (equal (gethash "name" action) "deploy"))
      (should (equal (gethash "surfaceId" action) "deploy_params"))
      (should (equal (gethash "sourceComponentId" action) "go"))
      (should (equal (a2ui-agui-test--roles input) '("user" "assistant" "tool"))))))

(ert-deftest a2ui-agui-send-data-model ()
  (a2ui-agui-test--with-agent (agent '(nil))
    (a2ui-agui--apply-operations
     agent (list (a2ui-json-parse (format "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":%S,\"sendDataModel\":true}}"
                                          a2ui-basic-catalog-id))))
    (let ((surface (a2ui-session-surface (a2ui-agui-agent-session agent) "s")))
      (a2ui-set surface "/x" 1)
      (a2ui-dispatch-action surface (a2ui-json-parse "{\"id\":\"b\",\"action\":{\"event\":{\"name\":\"go\"}}}")))
    (should (equal (a2ui-json-encode (gethash "a2uiClientDataModel" (gethash "forwardedProps" (a2ui-agui-test--last-input))))
                   "{\"version\":\"v0.9\",\"surfaces\":{\"s\":{\"x\":1}}}"))))

;;;; Middleware-style streams

(ert-deftest a2ui-agui-middleware-stream ()
  (a2ui-agui-test--with-agent (agent nil)
    (let ((errors nil))
      (cl-letf (((symbol-function 'a2ui-agui--record-error)
                 (lambda (_agent err) (push err errors))))
        (a2ui-agui-test--feed agent (a2ui-agui-test--read "middleware.sse")))
      ;; Repeated createSurface in cumulative snapshots is not an error.
      (should-not errors))
    (let* ((session (a2ui-agui-agent-session agent))
           (hotels (a2ui-session-surface session "hotels"))
           (flights (a2ui-session-surface session "flights")))
      ;; The toolkits' basic catalog id resolves to the basic catalog.
      (should (eq (a2ui-surface-catalog hotels) (a2ui-catalog 'basic)))
      (should (equal (a2ui-get hotels "/items/1/name") "Cliff House"))
      (should (equal (a2ui-get flights "/summary") "2 flights found"))
      ;; Chunks were expanded into messages.
      (let ((m1 (a2ui-agui--message agent "m1")))
        (should (equal (gethash "content" m1) "Looking up hotels."))
        (should (equal (gethash "name" (gethash "function" (aref (gethash "toolCalls" m1) 0)))
                       "generate_a2ui")))
      (let ((m2 (a2ui-agui--message agent "m2")))
        (should (equal (gethash "arguments" (gethash "function" (aref (gethash "toolCalls" m2) 0)))
                       "{\"to\":\"SFO\"}")))
      ;; State snapshot and JSON Patch delta.
      (should (equal (a2ui-json-encode (a2ui-agui-agent-state agent))
                     "{\"trip\":{\"city\":\"Lisbon\",\"nights\":3,\"tags\":[\"quiet\",\"sea\"]}}"))
      (should (equal (a2ui-agui-agent-status agent) "idle")))))

(ert-deftest a2ui-agui-activity-delta-and-status ()
  (a2ui-agui-test--with-agent (agent nil)
    (let ((said nil))
      (let ((a2ui-agui-text-functions (list (lambda (_a _r text) (push text said)))))
        (a2ui-agui-test--event agent "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"a\",\"activityType\":\"a2ui-surface\",\"content\":{\"status\":\"failed\",\"error\":\"no luck\"}}"))
      (should (member "[A2UI render failed: no luck]" said)))
    (a2ui-agui-test--event
     agent (format "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"a\",\"activityType\":\"a2ui-surface\",\"content\":{\"a2ui_operations\":[{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"d\",\"catalogId\":%S}}]}}"
                   a2ui-basic-catalog-id))
    (a2ui-agui-test--event
     agent "{\"type\":\"ACTIVITY_DELTA\",\"messageId\":\"a\",\"activityType\":\"a2ui-surface\",\"patch\":[{\"op\":\"add\",\"path\":\"/a2ui_operations/-\",\"value\":{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"d\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hi\"}]}}}]}")
    (should (a2ui-surface-component (a2ui-session-surface (a2ui-agui-agent-session agent) "d") "root"))))

(ert-deftest a2ui-agui-activity-applies-new-operations-only ()
  ;; Each delta carries every operation so far; a data update the user
  ;; has since edited over is not applied again.
  (a2ui-agui-test--with-agent (agent nil)
    (a2ui-agui-test--event
     agent (format "{\"type\":\"ACTIVITY_SNAPSHOT\",\"messageId\":\"a\",\"activityType\":\"a2ui-surface\",\"content\":{\"a2ui_operations\":[{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"d\",\"catalogId\":%S}},{\"version\":\"v0.9\",\"updateDataModel\":{\"surfaceId\":\"d\",\"path\":\"/name\",\"value\":\"Al\"}}]}}"
                   a2ui-basic-catalog-id))
    (let ((surface (a2ui-session-surface (a2ui-agui-agent-session agent) "d")))
      (a2ui-set surface "/name" "Bob")
      (a2ui-agui-test--event
       agent "{\"type\":\"ACTIVITY_DELTA\",\"messageId\":\"a\",\"activityType\":\"a2ui-surface\",\"patch\":[{\"op\":\"add\",\"path\":\"/a2ui_operations/-\",\"value\":{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"d\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/name\"}}]}}}]}")
      (should (a2ui-surface-component surface "root"))
      (should (equal (a2ui-get surface "/name") "Bob")))))

;;;; Render failures go back to the agent

(defun a2ui-agui-test--render-stream (call-id components)
  "Return an SSE run calling render_a2ui as CALL-ID with COMPONENTS JSON."
  (mapconcat (lambda (e) (concat "data: " e "\n\n"))
             (list "{\"type\":\"RUN_STARTED\",\"threadId\":\"t\",\"runId\":\"r\"}"
                   (format "{\"type\":\"TOOL_CALL_START\",\"toolCallId\":%S,\"toolCallName\":\"render_a2ui\",\"parentMessageId\":\"p-%s\"}" call-id call-id)
                   (format "{\"type\":\"TOOL_CALL_ARGS\",\"toolCallId\":%S,\"delta\":%S}" call-id
                           (format "{\"surfaceId\":\"s\",\"components\":%s}" components))
                   (format "{\"type\":\"TOOL_CALL_END\",\"toolCallId\":%S}" call-id)
                   "{\"type\":\"RUN_FINISHED\",\"threadId\":\"t\",\"runId\":\"r\"}")
             ""))

(ert-deftest a2ui-agui-render-errors-retry ()
  (let ((bad "[{\"id\":\"root\",\"component\":\"Blink\"}]")
        (good "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"ok\"}]")
        (dir (make-temp-file "a2ui-agui-test" t)))
    (unwind-protect
        (let ((a2ui-agui-test--dir dir))
          (with-temp-file (expand-file-name "bad1.sse" dir) (insert (a2ui-agui-test--render-stream "c1" bad)))
          (with-temp-file (expand-file-name "bad2.sse" dir) (insert (a2ui-agui-test--render-stream "c2" bad)))
          (with-temp-file (expand-file-name "bad3.sse" dir) (insert (a2ui-agui-test--render-stream "c3" bad)))
          (with-temp-file (expand-file-name "good.sse" dir) (insert (a2ui-agui-test--render-stream "c4" good)))
          (a2ui-agui-test--with-agent (agent '("bad1.sse" "bad2.sse" "bad3.sse" "good.sse"))
            (a2ui-agui-send-message agent "draw")
            ;; Two automatic retries, then it waits for the user.
            (should (= 3 (length a2ui-agui-test--inputs)))
            (let* ((input (a2ui-agui-test--last-input))
                   (tool (car (last (append (gethash "messages" input) nil))))
                   (content (a2ui-json-parse (gethash "content" tool))))
              (should (equal (gethash "toolCallId" tool) "c2"))
              (should (equal (gethash "status" content) "failed"))
              (should (string-match-p "Unknown component type Blink" (aref (gethash "errors" content) 0))))
            ;; The third failure is answered with the next user message.
            (a2ui-agui-send-message agent "try again")
            (let ((roles (a2ui-agui-test--roles (a2ui-agui-test--last-input))))
              (should (equal (last roles 3) '("assistant" "tool" "user"))))
            (should (a2ui-surface-component (a2ui-session-surface (a2ui-agui-agent-session agent) "s") "root"))))
      (delete-directory dir t))))

(ert-deftest a2ui-agui-late-errors ()
  ;; An error that comes after the render was applied (a Diagram is
  ;; drawn later) goes into that render's answer.  The run has
  ;; finished, so a follow-up run takes it at once.
  (let ((good "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"ok\"}]")
        (dir (make-temp-file "a2ui-agui-test" t)))
    (unwind-protect
        (let ((a2ui-agui-test--dir dir))
          (with-temp-file (expand-file-name "good.sse" dir) (insert (a2ui-agui-test--render-stream "c1" good)))
          (a2ui-agui-test--with-agent (agent '("good.sse"))
            (a2ui-agui-send-message agent "draw")
            (should (= 1 (length a2ui-agui-test--inputs)))
            (let ((surface (a2ui-session-surface (a2ui-agui-agent-session agent) "s")))
              (a2ui-report-validation-error surface "/components/root/source" "dot failed: syntax error")
              (should (= 2 (length a2ui-agui-test--inputs)))
              (let* ((tool (car (last (append (gethash "messages" (a2ui-agui-test--last-input)) nil))))
                     (content (a2ui-json-parse (gethash "content" tool))))
                (should (equal (gethash "toolCallId" tool) "c1"))
                (should (equal (gethash "status" content) "failed"))
                (should (equal (gethash "errors" content)
                               ["[VALIDATION_FAILED] /components/root/source: dot failed: syntax error"])))
              (should (= 1 (a2ui-agui-agent-retries agent)))
              ;; Once answered, a later error has nowhere to go.
              (a2ui-report-validation-error surface "/components/root/source" "dot failed: again")
              (should (= 2 (length a2ui-agui-test--inputs))))))
      (delete-directory dir t))))

;;;; Frontend tools run in Emacs

(defun a2ui-agui-test--tool-stream (&rest calls)
  "Return an SSE run making CALLS, each (ID NAME ARGS-JSON), in one message."
  (mapconcat (lambda (e) (concat "data: " e "\n\n"))
             (append
              (list "{\"type\":\"RUN_STARTED\",\"threadId\":\"t\",\"runId\":\"r\"}")
              (mapcan (pcase-lambda (`(,id ,name ,args))
                        (list (format "{\"type\":\"TOOL_CALL_START\",\"toolCallId\":%S,\"toolCallName\":%S,\"parentMessageId\":\"p-%s\"}"
                                      id name (car (car calls)))
                              (format "{\"type\":\"TOOL_CALL_ARGS\",\"toolCallId\":%S,\"delta\":%S}" id args)
                              (format "{\"type\":\"TOOL_CALL_END\",\"toolCallId\":%S}" id)))
                      calls)
              (list "{\"type\":\"RUN_FINISHED\",\"threadId\":\"t\",\"runId\":\"r\"}"))
             ""))

(defmacro a2ui-agui-test--with-tools (spec &rest body)
  "Run BODY with an agent whose runs replay the SSE strings STREAMS.
SPEC is (AGENT STREAMS).  The agent's library is a fresh directory."
  (declare (indent 1))
  (let ((dir (make-symbol "dir")) (names (make-symbol "names")))
    `(let* ((,dir (make-temp-file "a2ui-agui-tools" t))
            (a2ui-library-directory (expand-file-name "lib" ,dir))
            (default-directory (file-name-as-directory ,dir))
            (a2ui-default-catalogs '(basic))
            (,names (let ((i 0))
                      (mapcar (lambda (stream)
                                (when stream
                                  (let ((name (format "%d.sse" (cl-incf i))))
                                    (with-temp-file (expand-file-name name ,dir) (insert stream))
                                    name)))
                              ,(nth 1 spec)))))
       (unwind-protect
           (let ((a2ui-agui-test--dir ,dir))
             (a2ui-agui-test--with-agent (,(car spec) ,names)
               ,@body))
         (delete-directory ,dir t)))))

(defun a2ui-agui-test--result (input call-id)
  "Return the parsed result of CALL-ID in INPUT's messages, or nil."
  (when-let* ((m (seq-find (lambda (m) (equal (gethash "toolCallId" m) call-id))
                           (gethash "messages" input))))
    (a2ui-json-parse (gethash "content" m))))

(defconst a2ui-agui-test--hello
  "{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/msg\"}}],\"data\":{\"msg\":\"hello\"}}")

(ert-deftest a2ui-agui-tools-declared ()
  (a2ui-agui-test--with-agent (agent nil)
    (let* ((tools (gethash "tools" (a2ui-agui-run-input agent)))
           (specs (a2ui-tools-specs (a2ui-agui-agent-host agent))))
      (should (equal (mapcar (lambda (tool) (gethash "name" tool)) tools)
                     '("render_a2ui" "update_a2ui" "save_a2ui" "list_a2ui" "recall_a2ui" "a2ui_catalog")))
      ;; The very definitions other hosts get.
      (seq-doseq (tool (seq-drop tools 1))
        (let ((spec (seq-find (lambda (s) (equal (plist-get s :name) (gethash "name" tool))) specs)))
          (should (equal (gethash "description" tool) (plist-get spec :description)))
          (should (equal (a2ui-json-encode (gethash "parameters" tool))
                         (a2ui-json-encode (plist-get spec :parameters))))))
      (should (string-search "save_a2ui, list_a2ui and recall_a2ui"
                             (gethash "value" (aref (a2ui-agui--context agent) 1)))))
    ;; The catalog is in the context, so its tool is left out.
    (let ((a2ui-agui-catalog-detail 'digest))
      (should (equal (mapcar (lambda (tool) (gethash "name" tool))
                             (gethash "tools" (a2ui-agui-run-input agent)))
                     '("render_a2ui" "update_a2ui" "save_a2ui" "list_a2ui" "recall_a2ui"))))
    (let ((a2ui-agui-tools '("list_a2ui")) (a2ui-agui-catalog-detail 'schema))
      (should (equal (mapcar (lambda (tool) (gethash "name" tool))
                             (gethash "tools" (a2ui-agui-run-input agent)))
                     '("render_a2ui" "list_a2ui"))))))

(ert-deftest a2ui-agui-tools-run-in-emacs ()
  (a2ui-agui-test--with-tools
      (agent (list
              ;; Several calls in one run: render, update, save, catalog.
              (a2ui-agui-test--tool-stream
               (list "c1" "render_a2ui" a2ui-agui-test--hello)
               (list "c2" "update_a2ui" "{\"surfaceId\":\"s\",\"data\":[{\"path\":\"/msg\",\"value\":\"updated\"}]}")
               (list "c3" "save_a2ui" "{\"surfaceId\":\"s\",\"name\":\"greet\",\"description\":\"A greeting\"}")
               (list "c4" "a2ui_catalog" ""))
              (a2ui-agui-test--tool-stream (list "c5" "list_a2ui" ""))
              ;; The follow-up run after list_a2ui.
              (a2ui-agui-test--tool-stream
               (list "c6" "recall_a2ui" "{\"name\":\"greet\",\"surfaceId\":\"s2\",\"data\":{\"msg\":\"recalled\"}}"))
              nil))
    (let ((session (a2ui-agui-agent-session agent)))
      (a2ui-agui-send-message agent "draw")
      ;; Rendering, updating and saving wait for the user.
      (should (= 1 (length a2ui-agui-test--inputs)))
      (should (equal (a2ui-get (a2ui-session-surface session "s") "/msg") "updated"))
      (should (file-exists-p (expand-file-name "greet.json" a2ui-library-directory)))
      ;; The tools' results are in the history already, the render's not yet.
      (should (equal (mapcar (lambda (m) (gethash "toolCallId" m))
                             (seq-filter (lambda (m) (equal (gethash "role" m) "tool"))
                                         (a2ui-agui-agent-messages agent)))
                     '("c2" "c3" "c4")))
      (a2ui-agui-send-message agent "what is saved?")
      (let ((input (car (last a2ui-agui-test--inputs 2))))
        (should (equal (a2ui-agui-test--roles input) '("user" "assistant" "tool" "tool" "tool" "tool" "user")))
        ;; Every call is answered after the assistant message making them.
        (should (equal (mapcar (lambda (m) (gethash "toolCallId" m)) (seq-subseq (gethash "messages" input) 2 6))
                       '("c2" "c3" "c4" "c1")))
        (should (equal (gethash "status" (a2ui-agui-test--result input "c1")) "rendered"))
        (should (equal (a2ui-json-encode (a2ui-agui-test--result input "c2"))
                       "{\"status\":\"shown\",\"surfaceId\":\"s\"}"))
        (let ((saved (a2ui-agui-test--result input "c3")))
          (should (equal (gethash "status" saved) "saved"))
          (should (equal (gethash "name" saved) "greet")))
        (should (string-search "Text"
                               (gethash "content" (seq-find (lambda (m) (equal (gethash "toolCallId" m) "c4"))
                                                            (gethash "messages" input))))))
      ;; list_a2ui starts a follow-up run carrying its result.
      (should (= 3 (length a2ui-agui-test--inputs)))
      (let ((listed (a2ui-agui-test--result (a2ui-agui-test--last-input) "c5")))
        (should (equal (gethash "status" listed) "ok"))
        (should (equal (a2ui-json-encode (gethash "uis" listed))
                       "[{\"name\":\"greet\",\"description\":\"A greeting\"}]")))
      ;; recall_a2ui drew the saved surface in the agent's session.
      (let ((recalled (a2ui-session-surface session "s2")))
        (should recalled)
        (should (eq (a2ui-surface-session recalled) session))
        (should (equal (a2ui-get recalled "/msg") "recalled"))
        (should (a2ui-surface-component recalled "root")))
      (should (= 3 (length a2ui-agui-test--inputs)))
      (a2ui-agui-send-message agent "thanks")
      (should (equal (a2ui-json-encode (a2ui-agui-test--result (a2ui-agui-test--last-input) "c6"))
                     "{\"status\":\"shown\",\"surfaceId\":\"s2\"}")))))

(ert-deftest a2ui-agui-tools-errors-go-back ()
  (a2ui-agui-test--with-tools
      (agent (list
              (a2ui-agui-test--tool-stream
               (list "e1" "update_a2ui" "{\"surfaceId\":\"nowhere\",\"data\":[{\"path\":\"/x\",\"value\":1}]}")
               (list "e2" "recall_a2ui" "{\"name\":\"missing\"}")
               (list "e3" "save_a2ui" "{\"surfaceId\":")
               (list "e4" "update_a2ui" "{\"surfaceId\":\"a2ui-agui-state\",\"data\":[]}"))
              (a2ui-agui-test--tool-stream
               (list "e5" "render_a2ui" a2ui-agui-test--hello)
               (list "e6" "update_a2ui" "{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Blink\"}]}"))
              (a2ui-agui-test--tool-stream
               (list "e7" "update_a2ui" "{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Blink\"}]}"))
              nil))
    (a2ui-agui-send-message agent "go")
    ;; Failures go straight back, up to `a2ui-agui-render-retries' times.
    (should (= 3 (length a2ui-agui-test--inputs)))
    (let ((input (nth 1 a2ui-agui-test--inputs)))
      (should (equal (gethash "status" (a2ui-agui-test--result input "e1")) "invalid"))
      (let ((recall (a2ui-agui-test--result input "e2")))
        (should (equal (gethash "status" recall) "error"))
        (should (stringp (gethash "error" recall))))
      (let ((save (a2ui-agui-test--result input "e3")))
        (should (equal (gethash "status" save) "error"))
        (should (string-prefix-p "save_a2ui arguments: " (gethash "error" save))))
      (should (equal (a2ui-json-encode (a2ui-agui-test--result input "e4"))
                     "{\"status\":\"error\",\"error\":\"Surface ids starting a2ui-agui- are reserved for the client\"}")))
    ;; A component the catalog lacks is reported by the handler.
    (let ((update (a2ui-agui-test--result (a2ui-agui-test--last-input) "e6")))
      (should (equal (gethash "status" update) "invalid"))
      (should (string-match-p "Blink" (aref (gethash "errors" update) 0))))
    ;; The third failure waits for the user, and the agent's own
    ;; messages are not reported as A2UI errors.
    (should (equal (a2ui-agui-agent-status agent) "idle"))
    (should (equal (a2ui-json-encode
                    (gethash "text" (a2ui-surface-component
                                     (a2ui-session-surface (a2ui-agui-agent-session agent) "s") "root")))
                   "{\"path\":\"/msg\"}"))))

(ert-deftest a2ui-agui-tools-reserved-render ()
  (a2ui-agui-test--with-tools
      (agent (list (a2ui-agui-test--tool-stream
                    (list "r1" "render_a2ui"
                          "{\"surfaceId\":\"a2ui-agui-interrupt-x\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hi\"}]}"))
                   nil))
    (let ((a2ui-agui-render-retries 0))
      (a2ui-agui-send-message agent "go"))
    (should-not (a2ui-session-surface (a2ui-agui-agent-session agent) "a2ui-agui-interrupt-x"))
    (a2ui-agui-send-message agent "again")
    (should (equal (gethash "status" (a2ui-agui-test--result (a2ui-agui-test--last-input) "r1")) "error"))))

(ert-deftest a2ui-agui-tools-snapshot-keeps-results ()
  (a2ui-agui-test--with-tools (agent (list nil))
    (a2ui-agui-test--feed agent (a2ui-agui-test--tool-stream (list "l1" "list_a2ui" "")))
    ;; A snapshot that has the call but not its answer.
    (a2ui-agui-test--event agent "{\"type\":\"MESSAGES_SNAPSHOT\",\"messages\":[{\"id\":\"u\",\"role\":\"user\",\"content\":\"hi\"},{\"id\":\"p-l1\",\"role\":\"assistant\",\"toolCalls\":[{\"id\":\"l1\",\"type\":\"function\",\"function\":{\"name\":\"list_a2ui\",\"arguments\":\"\"}}]}]}")
    (a2ui-agui-send-message agent "more")
    (should (equal (a2ui-agui-test--roles (a2ui-agui-test--last-input)) '("user" "assistant" "tool" "user")))
    (should (equal (gethash "status" (a2ui-agui-test--result (a2ui-agui-test--last-input) "l1")) "ok"))))

;;;; Other events

(ert-deftest a2ui-agui-messages-snapshot ()
  (a2ui-agui-test--with-agent (agent nil)
    (a2ui-agui-test--event agent "{\"type\":\"TOOL_CALL_START\",\"toolCallId\":\"c\",\"toolCallName\":\"render_a2ui\"}")
    (a2ui-agui-test--event agent "{\"type\":\"MESSAGES_SNAPSHOT\",\"messages\":[{\"id\":\"u\",\"role\":\"user\",\"content\":\"hi\"},{\"id\":\"act\",\"role\":\"activity\",\"activityType\":\"x\",\"content\":{}},{\"id\":\"t\",\"role\":\"tool\",\"toolCallId\":\"c\",\"content\":\"done\"}]}")
    (should (equal (mapcar (lambda (m) (gethash "id" m)) (a2ui-agui-agent-messages agent)) '("u" "t")))
    (should (plist-get (a2ui-agui--call agent "c") :answered))))

(ert-deftest a2ui-agui-run-error ()
  (a2ui-agui-test--with-agent (agent nil)
    (a2ui-agui-test--event agent "{\"type\":\"RUN_ERROR\",\"message\":\"boom\",\"code\":\"X\"}")
    (should (equal (a2ui-agui-agent-status agent) "error"))))

(ert-deftest a2ui-agui-truncated-stream ()
  (a2ui-agui-test--with-agent (agent nil)
    (a2ui-agui-test--event agent "{\"type\":\"RUN_STARTED\",\"threadId\":\"t\",\"runId\":\"r\"}")
    (a2ui-agui--run-ended agent 0 "")
    (should (equal (a2ui-agui-agent-status agent) "error"))))

(ert-deftest a2ui-agui-json-patch ()
  (let ((doc (a2ui-json-parse "{\"a\":[1,2,3],\"b\":{\"c\":1}}")))
    (setq doc (a2ui-agui-json-patch doc (a2ui-json-parse
                                         "[{\"op\":\"add\",\"path\":\"/a/1\",\"value\":9},
                                           {\"op\":\"remove\",\"path\":\"/a/0\"},
                                           {\"op\":\"move\",\"from\":\"/b/c\",\"path\":\"/d\"},
                                           {\"op\":\"copy\",\"from\":\"/a\",\"path\":\"/e\"},
                                           {\"op\":\"test\",\"path\":\"/d\",\"value\":1.0},
                                           {\"op\":\"replace\",\"path\":\"/e/0\",\"value\":\"x\"}]")))
    (should (equal (a2ui-json-encode doc) "{\"a\":[9,2,3],\"b\":{},\"d\":1,\"e\":[\"x\",2,3]}"))
    (should-error (a2ui-agui-json-patch doc (a2ui-json-parse "[{\"op\":\"test\",\"path\":\"/d\",\"value\":2}]"))
                  :type 'a2ui-error)
    ;; A patch that fails part way leaves the document as it was.
    (should-error (a2ui-agui-json-patch doc (a2ui-json-parse
                                             "[{\"op\":\"replace\",\"path\":\"/d\",\"value\":5},
                                               {\"op\":\"test\",\"path\":\"/d\",\"value\":6}]")))
    (should (equal (a2ui-json-encode doc) "{\"a\":[9,2,3],\"b\":{},\"d\":1,\"e\":[\"x\",2,3]}"))))

(ert-deftest a2ui-agui-curl-config-quoting ()
  (should (equal (a2ui-agui--curl-config "http://h/x" '(("Authorization" . "Bearer a\"b\\c")))
                 "url = \"http://h/x\"\nheader = \"Authorization: Bearer a\\\"b\\\\c\"\n"))
  ;; A line break cannot smuggle in another option.
  (should-error (a2ui-agui--curl-config "http://h/x" '(("X" . "a\noutput = /tmp/x")))))

(ert-deftest a2ui-agui-header-functions ()
  (let ((headers (a2ui-agui--headers (list :url "http://h" :headers '(("X-Token" . (lambda (c) (plist-get c :url))))))))
    (should (equal (cdr (assoc "X-Token" headers)) "http://h"))
    (should (equal (cdr (assoc "Accept" headers)) "text/event-stream"))))

;;;; Interrupts with a responseSchema

(defconst a2ui-agui-test--schema
  "{\"title\": \"Deploy settings\",
    \"description\": \"Choose how to deploy.\",
    \"type\": \"object\",
    \"required\": [\"notify\", \"env\", \"replicas\"],
    \"properties\": {
      \"notify\": {\"type\": \"boolean\", \"title\": \"Notify team\", \"default\": true},
      \"env\": {\"type\": \"string\", \"enum\": [\"staging\", \"prod\"], \"description\": \"Where to deploy\"},
      \"level\": {\"enum\": [1, 2, 3]},
      \"when\": {\"type\": \"string\", \"format\": \"date\"},
      \"at\": {\"type\": \"string\", \"format\": \"date-time\"},
      \"note\": {\"type\": \"string\", \"maxLength\": 500},
      \"token\": {\"type\": \"string\", \"writeOnly\": true},
      \"email\": {\"type\": \"string\", \"format\": \"email\"},
      \"replicas\": {\"type\": \"integer\", \"minimum\": 1, \"maximum\": 10, \"default\": 3},
      \"timeout\": {\"type\": \"number\", \"exclusiveMinimum\": 0},
      \"count\": {\"type\": \"integer\"},
      \"regions\": {\"type\": \"array\", \"items\": {\"enum\": [\"us\", \"eu\", \"ap\"]}, \"minItems\": 1},
      \"limits\": {\"type\": \"object\", \"title\": \"Limits\",
                   \"properties\": {\"cpu\": {\"type\": \"number\", \"minimum\": 0, \"maximum\": 8},
                                    \"memory\": {\"type\": \"string\"}}},
      \"kind\": {\"const\": \"deploy\"},
      \"owner\": {\"type\": \"string\", \"readOnly\": true, \"default\": \"ops\"},
      \"extra\": {\"type\": \"object\", \"additionalProperties\": true},
      \"choice\": {\"oneOf\": [{\"type\": \"string\"}, {\"type\": \"number\"}]},
      \"maybe\": {\"type\": [\"string\", \"null\"]}}}"
  "A responseSchema using every construct an interrupt form handles.")

(defun a2ui-agui-test--interrupt (agent &rest interrupts)
  "Finish AGENT's run with INTERRUPTS, JSON object strings."
  (a2ui-agui-test--event
   agent (format "{\"type\":\"RUN_FINISHED\",\"threadId\":\"t\",\"runId\":\"r\",\"outcome\":{\"type\":\"interrupt\",\"interrupts\":[%s]}}"
                 ;; One line: a line break would end the SSE data field.
                 (replace-regexp-in-string "\n" " " (string-join interrupts ",")))))

(defun a2ui-agui-test--schema-interrupt (id schema &optional extra)
  "Return an interrupt ID asking for SCHEMA, with EXTRA JSON members."
  (format "{\"id\":%S,\"reason\":\"input_required\",\"message\":\"Settings?\",\"responseSchema\":%s%s}"
          id schema (if extra (concat "," extra) "")))

(defun a2ui-agui-test--isurface (agent id)
  "Return the surface showing AGENT's interrupt ID."
  (a2ui-session-surface (a2ui-agui-agent-session agent) (concat "a2ui-agui-interrupt-" id)))

(defun a2ui-agui-test--press (surface button)
  "Press BUTTON on SURFACE."
  (a2ui-dispatch-action surface (a2ui-surface-component surface button)))

(defun a2ui-agui-test--resume ()
  "Return the resume array of the last run input."
  (gethash "resume" (a2ui-agui-test--last-input)))

(defun a2ui-agui-test--type (surface id)
  "Return the component type of SURFACE's component ID."
  (gethash "component" (a2ui-surface-component surface id)))

(ert-deftest a2ui-agui-schema-form-components ()
  (let ((a2ui-default-catalogs '(basic emacs)))
    (a2ui-agui-test--with-agent (agent '(nil))
      (a2ui-agui-send-message agent "deploy")
      (a2ui-agui-test--interrupt agent (a2ui-agui-test--schema-interrupt "i1" a2ui-agui-test--schema))
      (let* ((s (a2ui-agui-test--isurface agent "i1"))
             (c (lambda (id) (a2ui-surface-component s id)))
             (prop (lambda (id prop) (gethash prop (funcall c id)))))
        (should (eq (a2ui-surface-catalog s) (a2ui-catalog 'emacs)))
        ;; Header, in order, then fields, errors and buttons.
        (should (equal (append (funcall prop "root" "children") nil)
                       '("title" "message" "reason" "about"
                         "f/notify" "f/env" "f/env#about" "f/level" "f/when" "f/at" "f/note"
                         "f/token" "f/email" "f/replicas" "f/timeout" "f/count" "f/regions"
                         "f/limits" "f/owner" "f/extra" "f/choice" "f/maybe" "errors" "buttons")))
        (should (equal (funcall prop "title" "text") "Deploy settings"))
        (should (equal (funcall prop "reason" "text") "Reason: input_required"))
        (should (equal (funcall prop "about" "text") "Choose how to deploy."))
        ;; Each schema construct and its component.
        (should (equal (a2ui-agui-test--type s "f/notify") "CheckBox"))
        (should (equal (funcall prop "f/notify" "label") "Notify team *"))
        (should (eq (a2ui-get s "/form/notify") t))
        (should (equal (a2ui-agui-test--type s "f/env") "ChoicePicker"))
        (should (equal (funcall prop "f/env" "variant") "mutuallyExclusive"))
        (should (equal (funcall prop "f/env" "label") "env *"))
        (should (equal (a2ui-json-encode (funcall prop "f/env" "options"))
                       "[{\"label\":\"staging\",\"value\":\"staging\"},{\"label\":\"prod\",\"value\":\"prod\"}]"))
        (should (equal (funcall prop "f/env#about" "text") "Where to deploy"))
        (should (equal (a2ui-get s "/form/env") []))
        (should (equal (funcall prop "f/level" "label") "level"))
        (should (equal (gethash "value" (aref (funcall prop "f/level" "options") 1)) "2"))
        (should (equal (a2ui-agui-test--type s "f/when") "DateTimeInput"))
        (should (eq (funcall prop "f/when" "enableTime") :false))
        (should (eq (funcall prop "f/at" "enableTime") t))
        (should (eq (funcall prop "f/at" "enableDate") t))
        (should (equal (funcall prop "f/note" "variant") "longText"))
        (should (equal (funcall prop "f/token" "variant") "obscured"))
        (should (equal (funcall prop "f/email" "variant") "shortText"))
        (should (equal (a2ui-agui-test--type s "f/replicas") "Slider"))
        (should (equal (list (funcall prop "f/replicas" "min") (funcall prop "f/replicas" "max")) '(1 10)))
        (should (equal (a2ui-get s "/form/replicas") 3))
        (should (equal (funcall prop "f/timeout" "variant") "number"))
        (should (equal (a2ui-get s "/form/timeout") ""))
        (should (equal (funcall prop "f/regions" "variant") "multipleSelection"))
        (should (equal (a2ui-agui-test--type s "f/limits") "Section"))
        (should (equal (funcall prop "f/limits" "title") "Limits"))
        (should (equal (funcall prop "f/limits#col" "children") ["f/limits/cpu" "f/limits/memory"]))
        (should (equal (a2ui-agui-test--type s "f/limits/cpu") "Slider"))
        (should (equal (a2ui-get s "/form/limits/cpu") 0))
        (should-not (funcall c "f/kind"))
        (should (equal (funcall prop "f/owner" "text") "**owner**: ops"))
        ;; Unsupported schemas degrade to JSON text, field by field.
        (should (equal (funcall prop "f/extra" "label") "extra (JSON)"))
        (should (equal (funcall prop "f/extra" "variant") "longText"))
        (should (equal (funcall prop "f/choice" "label") "choice (JSON)"))
        (should (equal (funcall prop "f/maybe" "variant") "shortText"))
        ;; The checks gate Submit.
        (let ((messages (mapcar (lambda (check) (gethash "message" check))
                                (funcall prop "submit" "checks"))))
          (should (member "env is required" messages))
          (should (member "email must be an email address" messages))
          (should (member "count must be a whole number" messages))
          (should (member "Choose at least 1" messages))
          ;; An optional field's checks pass while it is empty.
          (should (equal (a2ui-check-failures (funcall c "submit") s)
                         '("env is required")))
          (a2ui-set s "/form/env" ["prod"])
          (a2ui-set s "/form/email" "nope")
          (should (equal (a2ui-check-failures (funcall c "submit") s)
                         '("email must be an email address"))))
        (should (equal (a2ui-json-encode (funcall prop "errors" "visible")) "{\"path\":\"/hasErrors\"}"))
        (should (eq (a2ui-get s "/hasErrors") :false))))))

(ert-deftest a2ui-agui-schema-form-basic-catalog ()
  ;; Without Section, an object is a Card with a title.
  (let ((a2ui-default-catalogs '(basic)))
    (a2ui-agui-test--with-agent (agent '(nil))
      (a2ui-agui-send-message agent "deploy")
      (a2ui-agui-test--interrupt agent (a2ui-agui-test--schema-interrupt "i1" a2ui-agui-test--schema))
      (let ((s (a2ui-agui-test--isurface agent "i1")))
        (should (eq (a2ui-surface-catalog s) (a2ui-catalog 'basic)))
        (should (equal (a2ui-agui-test--type s "f/limits") "Card"))
        (should (equal (gethash "children" (a2ui-surface-component s "f/limits#col"))
                       ["f/limits#title" "f/limits/cpu" "f/limits/memory"]))
        (should (equal (gethash "variant" (a2ui-surface-component s "f/limits#title")) "h4"))))))

(ert-deftest a2ui-agui-schema-submit-payload ()
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "deploy")
    (a2ui-agui-test--interrupt agent (a2ui-agui-test--schema-interrupt "i1" a2ui-agui-test--schema))
    (let ((s (a2ui-agui-test--isurface agent "i1")))
      (a2ui-set s "/form/env" ["prod"])
      (a2ui-set s "/form/level" ["2"])
      (a2ui-set s "/form/note" "hi")
      (a2ui-set s "/form/replicas" 4.0)
      (a2ui-set s "/form/timeout" "2.5")
      (a2ui-set s "/form/count" "7")
      (a2ui-set s "/form/regions" ["eu" "us"])
      (a2ui-set s "/form/limits/cpu" 2)
      (a2ui-set s "/form/extra" "{\"a\": [1]}")
      (a2ui-set s "/form/choice" "1")
      (a2ui-set s "/form/email" "a@b.co")
      (a2ui-agui-test--press s "submit"))
    (should-not (a2ui-agui-test--isurface agent "i1"))
    (let* ((resume (a2ui-agui-test--resume))
           (entry (aref resume 0))
           (payload (gethash "payload" entry)))
      (should (= (length resume) 1))
      (should (equal (gethash "interruptId" entry) "i1"))
      (should (equal (gethash "status" entry) "resolved"))
      (should (a2ui-agui--json-equal
               payload
               (a2ui-json-parse "{\"notify\":true,\"env\":\"prod\",\"level\":2,\"note\":\"hi\",\"email\":\"a@b.co\",
                                  \"replicas\":4,\"timeout\":2.5,\"count\":7,\"regions\":[\"us\",\"eu\"],
                                  \"limits\":{\"cpu\":2},\"kind\":\"deploy\",\"owner\":\"ops\",
                                  \"extra\":{\"a\":[1]},\"choice\":1}")))
      ;; Numbers as numbers, an enum member with its own type, arrays as arrays.
      (should (integerp (gethash "replicas" payload)))
      (should (integerp (gethash "level" payload)))
      (should (floatp (gethash "timeout" payload)))
      (should (vectorp (gethash "regions" payload))))
    (should (equal (a2ui-agui-agent-interrupts agent) nil))))

(ert-deftest a2ui-agui-schema-submit-validation ()
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "deploy")
    (a2ui-agui-test--interrupt agent (a2ui-agui-test--schema-interrupt "i1" a2ui-agui-test--schema))
    (let ((s (a2ui-agui-test--isurface agent "i1")))
      (a2ui-set s "/form/count" "1.5")
      (a2ui-set s "/form/timeout" "0")
      (a2ui-set s "/form/email" "nope")
      (a2ui-set s "/form/extra" "{")
      (a2ui-agui-test--press s "submit")
      ;; Nothing is sent; the surface shows why.
      (should (= 1 (length a2ui-agui-test--inputs)))
      (should (eq (a2ui-get s "/hasErrors") t))
      (should (equal (split-string (a2ui-get s "/errors") "\n")
                     '("env is required" "email must be an email address" "timeout must be more than 0"
                       "count must be a whole number" "extra is not valid JSON")))
      (should (a2ui-agui-test--isurface agent "i1")))))

(ert-deftest a2ui-agui-schema-root-not-object ()
  ;; A bare schema is one field, and the payload its bare value.
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "go")
    (a2ui-agui-test--interrupt
     agent (a2ui-agui-test--schema-interrupt "n" "{\"type\":\"number\",\"exclusiveMinimum\":0,\"multipleOf\":0.5}"))
    (let ((s (a2ui-agui-test--isurface agent "n")))
      (should (equal (gethash "children" (a2ui-surface-component s "root"))
                     ["title" "message" "reason" "f" "errors" "buttons"]))
      (should (equal (gethash "label" (a2ui-surface-component s "f")) "Answer *"))
      (a2ui-set s "/form" "0.7")
      (a2ui-agui-test--press s "submit")
      (should (equal (a2ui-get s "/errors") "Answer must be a multiple of 0.5"))
      (a2ui-set s "/form" "1.5")
      (a2ui-agui-test--press s "submit"))
    (should (equal (gethash "payload" (aref (a2ui-agui-test--resume) 0)) 1.5))))

(ert-deftest a2ui-agui-schema-unsupported-degrades ()
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "go")
    ;; A $ref root, too deep sections, and object items: JSON text.
    (a2ui-agui-test--interrupt
     agent (a2ui-agui-test--schema-interrupt
            "j" "{\"type\":\"object\",\"properties\":{
                   \"a\":{\"$ref\":\"#/$defs/x\"},
                   \"rows\":{\"type\":\"array\",\"items\":{\"type\":\"object\"}},
                   \"d1\":{\"type\":\"object\",\"properties\":{\"d2\":{\"type\":\"object\",\"properties\":{
                     \"d3\":{\"type\":\"object\",\"properties\":{\"d4\":{\"type\":\"object\",\"properties\":{
                       \"d5\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}}}}}}}}}}}}}"))
    (let ((s (a2ui-agui-test--isurface agent "j")))
      (should (equal (gethash "label" (a2ui-surface-component s "f/a")) "a (JSON)"))
      (should (equal (gethash "label" (a2ui-surface-component s "f/rows")) "rows (JSON)"))
      (should (equal (gethash "label" (a2ui-surface-component s "f/d1/d2/d3/d4/d5")) "d5 (JSON)"))
      (should-not (a2ui-surface-component s "f/d1/d2/d3/d4/d5/x"))
      (a2ui-set s "/form/a" "[1, {\"b\": null}]")
      (a2ui-set s "/form/d1/d2/d3/d4/d5" "{\"x\": \"y\"}")
      (a2ui-agui-test--press s "submit"))
    (let ((payload (gethash "payload" (aref (a2ui-agui-test--resume) 0))))
      (should (equal (a2ui-json-encode payload)
                     "{\"a\":[1,{\"b\":null}],\"d1\":{\"d2\":{\"d3\":{\"d4\":{\"d5\":{\"x\":\"y\"}}}}}}"))))
  ;; Over 100 fields: the whole payload is one JSON field.
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "go")
    (a2ui-agui-test--interrupt
     agent (a2ui-agui-test--schema-interrupt
            "big" (format "{\"type\":\"object\",\"properties\":{%s}}"
                          (mapconcat (lambda (i) (format "\"p%d\":{\"type\":\"string\"}" i))
                                     (number-sequence 1 101) ","))))
    (let ((s (a2ui-agui-test--isurface agent "big")))
      (should (equal (gethash "label" (a2ui-surface-component s "f")) "Answer (JSON) *"))
      (should-not (a2ui-surface-component s "f/p1")))))

(ert-deftest a2ui-agui-schema-cancel-and-close ()
  (a2ui-agui-test--with-agent (agent '(nil nil nil))
    (a2ui-agui-send-message agent "go")
    (a2ui-agui-test--interrupt agent (a2ui-agui-test--schema-interrupt "c" "{\"type\":\"string\"}"))
    (a2ui-agui-test--press (a2ui-agui-test--isurface agent "c") "cancel")
    (should (equal (a2ui-json-encode (a2ui-agui-test--resume))
                   "[{\"interruptId\":\"c\",\"status\":\"cancelled\"}]"))
    ;; Closing an unanswered interrupt's surface cancels it too.
    (a2ui-agui-test--interrupt agent "{\"id\":\"k\",\"reason\":\"confirmation\"}")
    (a2ui-delete-surface (a2ui-agui-agent-session agent) "a2ui-agui-interrupt-k")
    (should (equal (a2ui-json-encode (a2ui-agui-test--resume))
                   "[{\"interruptId\":\"k\",\"status\":\"cancelled\"}]"))
    (should (= 3 (length a2ui-agui-test--inputs)))))

(ert-deftest a2ui-agui-interrupt-without-schema ()
  (let ((a2ui-default-catalogs '(basic emacs)))
    (a2ui-agui-test--with-agent (agent '(nil nil nil))
      (a2ui-agui-send-message agent "go")
      (a2ui-agui-test--interrupt agent "{\"id\":\"a\",\"reason\":\"confirmation\",\"message\":\"Deploy?\"}")
      (let ((s (a2ui-agui-test--isurface agent "a")))
        ;; The agent's default catalog, and the two buttons.
        (should (eq (a2ui-surface-catalog s) (a2ui-catalog 'emacs)))
        (should (equal (gethash "children" (a2ui-surface-component s "buttons")) ["approve" "reject"]))
        (a2ui-agui-test--press s "approve"))
      (should (equal (a2ui-json-encode (a2ui-agui-test--resume))
                     "[{\"interruptId\":\"a\",\"status\":\"resolved\",\"payload\":{\"approved\":true}}]"))
      ;; Reject is a resolution with approved false, not a cancellation.
      (a2ui-agui-test--interrupt agent "{\"id\":\"b\",\"reason\":\"confirmation\"}")
      (a2ui-agui-test--press (a2ui-agui-test--isurface agent "b") "reject")
      (should (equal (a2ui-json-encode (a2ui-agui-test--resume))
                     "[{\"interruptId\":\"b\",\"status\":\"resolved\",\"payload\":{\"approved\":false}}]")))))

(ert-deftest a2ui-agui-multiple-interrupts ()
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "go")
    (a2ui-agui-test--interrupt agent
                               "{\"id\":\"one\",\"reason\":\"confirmation\"}"
                               (a2ui-agui-test--schema-interrupt "two" "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\"}}}")
                               "{\"id\":\"three\",\"reason\":\"confirmation\"}")
    (a2ui-agui-test--press (a2ui-agui-test--isurface agent "three") "reject")
    (let ((s (a2ui-agui-test--isurface agent "two")))
      (a2ui-set s "/form/n" "12")
      (a2ui-agui-test--press s "submit"))
    ;; Not resumed until every interrupt has an answer.
    (should (= 1 (length a2ui-agui-test--inputs)))
    (should (equal (a2ui-agui--unanswered agent) (list (car (a2ui-agui-agent-interrupts agent)))))
    (a2ui-agui-test--press (a2ui-agui-test--isurface agent "one") "approve")
    (should (= 2 (length a2ui-agui-test--inputs)))
    ;; One resume, in the interrupts' order.
    (should (equal (a2ui-json-encode (a2ui-agui-test--resume))
                   (concat "[{\"interruptId\":\"one\",\"status\":\"resolved\",\"payload\":{\"approved\":true}},"
                           "{\"interruptId\":\"two\",\"status\":\"resolved\",\"payload\":{\"n\":12}},"
                           "{\"interruptId\":\"three\",\"status\":\"resolved\",\"payload\":{\"approved\":false}}]")))))

(ert-deftest a2ui-agui-interrupts-wait ()
  (a2ui-agui-test--with-agent (agent '(nil nil nil))
    (let* ((changes 0) (started nil)
           (session (a2ui-agui-agent-session agent))
           (a2ui-waiting-change-hook (list (lambda () (cl-incf changes))))
           (a2ui-waiting-functions (list (lambda (session id) (push (cons session id) started)))))
      (a2ui-agui-send-message agent "go")
      (should-not (a2ui-waiting))
      (a2ui-agui-test--interrupt agent "{\"id\":\"one\",\"reason\":\"confirmation\"}"
                                 (a2ui-agui-test--schema-interrupt "two" "{\"type\":\"string\"}"))
      ;; Both wait, and each start was announced.
      (should (= changes 2))
      (should (equal (sort (mapcar #'cdr started) #'string<)
                     '("a2ui-agui-interrupt-one" "a2ui-agui-interrupt-two")))
      (should (equal (sort (mapcar #'cdr (a2ui-waiting)) #'string<)
                     '("a2ui-agui-interrupt-one" "a2ui-agui-interrupt-two")))
      (should (eq (car (car (a2ui-waiting))) session))
      ;; The mode line counts them.
      (should (string-match-p "a2ui: 2 waiting" (a2ui--waiting-mode-line)))
      ;; An answer ends that wait only.
      (a2ui-agui-test--press (a2ui-agui-test--isurface agent "one") "approve")
      (should (= changes 3))
      (should (equal (mapcar #'cdr (a2ui-waiting)) '("a2ui-agui-interrupt-two")))
      ;; The last answer resumes the run, and nothing waits.
      (a2ui-set (a2ui-agui-test--isurface agent "two") "/form" "x")
      (a2ui-agui-test--press (a2ui-agui-test--isurface agent "two") "submit")
      (should-not (a2ui-waiting))
      (should (= changes 4))
      ;; Aborting drops pending interrupts and their waits.
      (a2ui-agui-test--interrupt agent "{\"id\":\"three\",\"reason\":\"confirmation\"}")
      (should (a2ui-waiting))
      (let ((inputs (length a2ui-agui-test--inputs)))
        (a2ui-agui-abort agent)
        (should-not (a2ui-waiting))
        (should-not (a2ui-agui-test--isurface agent "three"))
        (should (= inputs (length a2ui-agui-test--inputs)))
        (should (equal (a2ui-agui-agent-status agent) "idle"))))))

(ert-deftest a2ui-agui-interrupts-goto-waiting ()
  (a2ui-agui-test--with-agent (agent '(nil))
    (let ((a2ui-vui-auto-show nil)
          (session (a2ui-agui-agent-session agent))
          buffer)
      (a2ui-vui-attach session)
      (a2ui-agui-send-message agent "go")
      (a2ui-agui-test--interrupt agent "{\"id\":\"g\",\"reason\":\"confirmation\",\"message\":\"Go?\"}")
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (a2ui-goto-waiting)
            (setq buffer (window-buffer (selected-window)))
            (should (equal (buffer-local-value 'a2ui-vui-surface-id buffer) "a2ui-agui-interrupt-g")))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest a2ui-agui-interrupts-block-other-runs ()
  (a2ui-agui-test--with-agent (agent '(nil nil))
    (a2ui-agui-send-message agent "go")
    (a2ui-agui--apply-operations
     agent (list (a2ui-json-parse (format "{\"version\":\"v0.9\",\"createSurface\":{\"surfaceId\":\"s\",\"catalogId\":%S}}"
                                          a2ui-basic-catalog-id))))
    (a2ui-agui-test--interrupt agent "{\"id\":\"one\",\"reason\":\"confirmation\"}"
                               "{\"id\":\"two\",\"reason\":\"confirmation\"}")
    (a2ui-agui-test--press (a2ui-agui-test--isurface agent "one") "approve")
    ;; An action on another surface is not sent.
    (let (said)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
        (a2ui-dispatch-action (a2ui-session-surface (a2ui-agui-agent-session agent) "s")
                              (a2ui-json-parse "{\"id\":\"b\",\"action\":{\"event\":{\"name\":\"go\"}}}")))
      (should (equal said '("a2ui: answer test's pending request first (M-x a2ui-goto-waiting)"))))
    (should (= 1 (length a2ui-agui-test--inputs)))
    ;; A message needs consent to cancel what is unanswered.
    (should-error (a2ui-agui-send-message agent "never mind") :type 'user-error)
    (a2ui-agui-send-message agent "never mind" t)
    (let ((input (a2ui-agui-test--last-input)))
      (should (equal (a2ui-json-encode (gethash "resume" input))
                     (concat "[{\"interruptId\":\"one\",\"status\":\"resolved\",\"payload\":{\"approved\":true}},"
                             "{\"interruptId\":\"two\",\"status\":\"cancelled\"}]")))
      (should (equal (car (last (a2ui-agui-test--roles input))) "user")))
    (should-not (a2ui-waiting))
    (should-not (a2ui-agui-test--isurface agent "two"))))

(ert-deftest a2ui-agui-interrupt-expiry ()
  (a2ui-agui-test--with-agent (agent '(nil))
    (a2ui-agui-send-message agent "go")
    (let ((soon (format-time-string "%FT%T.%3NZ" (time-add nil 0.05) t))
          (said nil))
      (let ((a2ui-agui-text-functions (list (lambda (_a _r text) (push text said)))))
        (a2ui-agui-test--interrupt
         agent (a2ui-agui-test--schema-interrupt "e" "{\"type\":\"string\"}"
                                                 (format "\"expiresAt\":%S" soon))
         "{\"id\":\"other\",\"reason\":\"confirmation\",\"expiresAt\":\"not a time\"}")
        (should (string-prefix-p "Answer by " (gethash "text" (a2ui-surface-component
                                                                (a2ui-agui-test--isurface agent "e")
                                                                "expires"))))
        (should (a2ui-waiting))
        (sleep-for 0.2))
      ;; Every pending interrupt is dropped, without a resume.
      (should (member "[request e expired]" said))
      (should-not (a2ui-agui-test--isurface agent "e"))
      (should-not (a2ui-agui-test--isurface agent "other"))
      (should-not (a2ui-waiting))
      (should (= 1 (length a2ui-agui-test--inputs)))
      (should (equal (a2ui-agui-agent-status agent) "idle")))))

(ert-deftest a2ui-agui-schema-interrupt-recorded ()
  ;; A whole run ending in an interrupt with a responseSchema.
  (a2ui-agui-test--with-agent (agent '("schema-interrupt.sse" nil))
    (a2ui-agui-send-message agent "roll out billing")
    (should (equal (a2ui-agui-agent-status agent) "interrupted"))
    (let ((s (a2ui-agui-test--isurface agent "settings-1")))
      (should (equal (gethash "text" (a2ui-surface-component s "title")) "Rollout settings"))
      (should (equal (gethash "text" (a2ui-surface-component s "message")) "How should billing roll out?"))
      (should (equal (a2ui-get s "/form/replicas") 5))
      (a2ui-set s "/form/strategy" ["canary"])
      (a2ui-set s "/form/regions" ["ap" "us"])
      (a2ui-agui-test--press s "submit"))
    (let ((input (a2ui-agui-test--last-input)))
      (should (equal (a2ui-json-encode (gethash "resume" input))
                     "[{\"interruptId\":\"settings-1\",\"status\":\"resolved\",\"payload\":{\"strategy\":\"canary\",\"replicas\":5,\"regions\":[\"us\",\"ap\"],\"dryRun\":false}}]"))
      (should (equal (gethash "threadId" input) (a2ui-agui-agent-thread-id agent))))))

;;;; A real subprocess

(ert-deftest a2ui-agui-subprocess ()
  "Run the curl code path against a stand-in that prints a fixture."
  (skip-unless (executable-find "sh"))
  (let* ((dir (make-temp-file "a2ui-agui-curl" t))
         (script (expand-file-name "fake-curl" dir))
         (config (expand-file-name "config" dir))
         (a2ui-agui-curl-program script)
         (a2ui-agui-session-functions nil)
         (a2ui-agui-text-functions nil)
         (a2ui-message-functions nil)
         (a2ui-agui-catalog-detail nil))
    (unwind-protect
        (progn
          (with-temp-file script
            (insert "#!/bin/sh\n"
                    ;; Keep the config curl reads from stdin; find the body file.
                    "cat > " (shell-quote-argument config) "\n"
                    "for a in \"$@\"; do case \"$a\" in @*) cp \"${a#@}\" "
                    (shell-quote-argument (expand-file-name "body" dir)) ";; esac; done\n"
                    "cat " (shell-quote-argument (expand-file-name "scripted/deploy-1.sse" a2ui-agui-test--dir)) "\n"))
          (set-file-modes script #o755)
          (let ((agent (a2ui-agui-create "proc" (list :url "http://example.test/agent"
                                                      :headers '(("Authorization" . "Bearer secret"))))))
            (a2ui-agui-send-message agent "deploy the billing service")
            (let ((deadline (+ (float-time) 10)))
              (while (and (a2ui-agui-running-p agent) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (equal (a2ui-agui-agent-status agent) "idle"))
            (should (a2ui-session-surface (a2ui-agui-agent-session agent) "deploy_params"))
            (let ((text (with-temp-buffer (insert-file-contents config) (buffer-string))))
              (should (string-match-p "url = \"http://example.test/agent\"" text))
              (should (string-match-p "header = \"Authorization: Bearer secret\"" text))
              (should (string-match-p "header = \"Accept: text/event-stream\"" text)))
            (should (equal (gethash "threadId" (with-temp-buffer
                                                 (insert-file-contents (expand-file-name "body" dir))
                                                 (a2ui-json-parse (buffer-string))))
                           (a2ui-agui-agent-thread-id agent)))))
      (delete-directory dir t))))

(ert-deftest a2ui-agui-subprocess-http-error ()
  (skip-unless (executable-find "sh"))
  (let* ((dir (make-temp-file "a2ui-agui-curl" t))
         (script (expand-file-name "fake-curl" dir))
         (a2ui-agui-curl-program script)
         (a2ui-agui-session-functions nil)
         (a2ui-agui-text-functions nil)
         (a2ui-agui-catalog-detail nil)
         (said nil))
    (unwind-protect
        (progn
          (with-temp-file script
            (insert "#!/bin/sh\ncat >/dev/null\necho '{\"detail\":\"bad input\"}'\n"
                    "echo 'curl: (22) The requested URL returned error: 422' >&2\nexit 22\n"))
          (set-file-modes script #o755)
          (let ((a2ui-agui-text-functions (list (lambda (_a _r text) (push text said))))
                (agent (a2ui-agui-create "proc" (list :url "http://example.test/agent"))))
            (a2ui-agui-send-message agent "hi")
            (let ((deadline (+ (float-time) 10)))
              (while (and (a2ui-agui-running-p agent) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (equal (a2ui-agui-agent-status agent) "error"))
            (should (seq-some (lambda (s) (string-match-p "422.*bad input" (replace-regexp-in-string "\n" " " s)))
                              said))))
      (delete-directory dir t))))

;;;; Shared state

(defun a2ui-agui-test--by-id (components)
  "Return a table of COMPONENTS by id."
  (let ((table (make-hash-table :test 'equal)))
    (dolist (c components table) (puthash (gethash "id" c) c table))))

(defun a2ui-agui-test--prop (table id prop)
  "Return PROP of component ID in TABLE, vectors as lists."
  (let ((v (gethash prop (gethash id table))))
    (if (vectorp v) (append v nil) v)))

(defconst a2ui-agui-test--state
  "{\"plan\":{\"goal\":\"ship\",\"steps\":[{\"name\":\"build\",\"done\":true,\"meta\":{\"a\":1}},{\"name\":\"test\",\"done\":false,\"owner\":\"kim\"}]},\"latency\":[12,15,11],\"tags\":[\"a\",\"b\"],\"notes\":\"line one\\nline two\",\"count\":3,\"empty\":{},\"none\":[],\"deep\":{\"inner\":{\"x\":1}},\"a/b\":null}"
  "A sample agent state with a value of each kind.")

(ert-deftest a2ui-agui-state-view-components ()
  (pcase-let* ((`(,components . ,display)
                (a2ui-agui-state-view "agent" (a2ui-json-parse a2ui-agui-test--state) t '(0 0)))
               (c (a2ui-agui-test--by-id components)))
    (should (equal (a2ui-agui-test--prop c "root" "children")
                   '("title" "updated" "s/plan" "s/latency" "s/tags" "s/notes" "s/count"
                     "s/empty" "s/none" "s/deep" "s/a~1b")))
    (should (equal (a2ui-agui-test--prop c "title" "text") "agent state"))
    (should (equal (a2ui-agui-test--prop c "title" "variant") "h3"))
    (should (string-match-p "\\`Updated [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\'"
                            (a2ui-agui-test--prop c "updated" "text")))
    ;; An object is a Section of its keys, folded from depth 2 on.
    (should (equal (a2ui-agui-test--prop c "s/plan" "component") "Section"))
    (should (equal (a2ui-agui-test--prop c "s/plan" "title") "plan {2}"))
    (should-not (a2ui-agui-test--prop c "s/plan" "collapsed"))
    (should (equal (a2ui-agui-test--prop c "s/plan~keys" "children") '("s/plan/goal" "s/plan/steps")))
    (should (eq (a2ui-agui-test--prop c "s/deep/inner" "collapsed") t))
    ;; An array of objects is a Section around a Table bound to the
    ;; display copy, its columns the rows' keys in order seen.
    (should (equal (a2ui-agui-test--prop c "s/plan/steps" "title") "steps [2]"))
    (should (eq (a2ui-agui-test--prop c "s/plan/steps" "collapsed") t))
    (should (equal (a2ui-agui-test--prop c "s/plan/steps" "child") "s/plan/steps~table"))
    (should (equal (gethash "path" (a2ui-agui-test--prop c "s/plan/steps~table" "rows")) "/state/plan/steps"))
    (should (equal (mapcar (lambda (col) (gethash "key" col)) (a2ui-agui-test--prop c "s/plan/steps~table" "columns"))
                   '("name" "done" "meta" "owner")))
    (should (equal (a2ui-pointer-get display "/plan/steps/0/meta") "{\"a\":1}"))
    (should (equal (a2ui-pointer-get display "/plan/steps/1/owner") "kim"))
    ;; Numbers are a Sparkline; other values are text.
    (should (equal (a2ui-agui-test--prop c "s/latency" "component") "Sparkline"))
    (should (equal (gethash "path" (a2ui-agui-test--prop c "s/latency" "values")) "/state/latency"))
    (should (equal (a2ui-agui-test--prop c "s/latency" "text") "11"))
    (should (equal (a2ui-pointer-get display "/latency") [12 15 11]))
    (should (equal (a2ui-agui-test--prop c "s/tags" "text") "**tags**: [\"a\",\"b\"]"))
    (should (equal (a2ui-agui-test--prop c "s/notes" "text") "**notes**: line one (2 lines)"))
    (should (equal (a2ui-agui-test--prop c "s/count" "text") "**count**: 3"))
    (should (equal (a2ui-agui-test--prop c "s/empty" "text") "**empty**: {}"))
    (should (equal (a2ui-agui-test--prop c "s/none" "text") "**none**: []"))
    (should (equal (a2ui-agui-test--prop c "s/a~1b" "text") "**a/b**: null"))
    ;; Nothing is an input.
    (should-not (seq-find (lambda (x) (member (gethash "component" x) '("TextField" "Button" "CheckBox")))
                          components))
    ;; Every child named exists.
    (dolist (x components)
      (dolist (child (append (and (gethash "child" x) (list (gethash "child" x)))
                             (gethash "children" x) nil))
        (should (gethash child c)))))
  ;; Without the Emacs catalog: Cards, and text for tables.
  (pcase-let* ((`(,components . ,_) (a2ui-agui-state-view "agent" (a2ui-json-parse a2ui-agui-test--state) nil))
               (c (a2ui-agui-test--by-id components)))
    (should-not (seq-find (lambda (x) (member (gethash "component" x) '("Section" "Table" "Sparkline")))
                          components))
    (should (equal (a2ui-agui-test--prop c "s/plan" "component") "Card"))
    (should (equal (car (a2ui-agui-test--prop c "s/plan~keys" "children")) "s/plan~title"))
    (should (equal (a2ui-agui-test--prop c "s/plan~title" "text") "**plan** {2}"))
    (should (string-prefix-p "**steps** [2]: [{\"name\":\"build\"" (a2ui-agui-test--prop c "s/plan/steps" "text")))
    (should (equal (a2ui-agui-test--prop c "s/latency" "text") "**latency**: [12,15,11]"))))

(ert-deftest a2ui-agui-state-view-caps ()
  ;; Rows, columns, cells and strings.
  (let* ((rows (vconcat (cl-loop for i below 600
                                 collect (let ((row (a2ui-obj "nested" (a2ui-obj "long" (make-string 80 ?x)))))
                                           (dotimes (k 9) (puthash (format "k%d" k) i row))
                                           row))))
         (state (a2ui-obj "rows" rows "text" (make-string 300 ?y)))
         (view (a2ui-agui-state-view "agent" state t))
         (c (a2ui-agui-test--by-id (car view)))
         (shown (a2ui-pointer-get (cdr view) "/rows")))
    (should (= (length shown) 500))
    (should (= (length (a2ui-agui-test--prop c "s/rows~table" "columns")) 8))
    (should (= (length (gethash "nested" (aref shown 0))) 40))
    (should (string-suffix-p "…" (gethash "nested" (aref shown 0))))
    (should (equal (a2ui-agui-test--prop c "s/rows" "child") "s/rows~rows"))
    (should (equal (a2ui-agui-test--prop c "s/rows~note" "text") "Showing the first 500 of 600 rows."))
    (should (= (length (a2ui-agui-test--prop c "s/text" "text")) (+ (length "**text**: ") 200))))
  ;; At most 1000 components; what does not fit is counted.
  (let* ((state (a2ui-obj)))
    (dotimes (i 1200) (puthash (format "key%04d" i) i state))
    (let* ((components (car (a2ui-agui-state-view "agent" state t)))
           (c (a2ui-agui-test--by-id components))
           (children (a2ui-agui-test--prop c "root" "children"))
           (note (a2ui-agui-test--prop c "root~more" "text")))
      (should (<= (length components) a2ui-agui-state-max-components))
      (should (equal (car (last children)) "root~more"))
      (should (string-match "\\`… (\\([0-9]+\\) more keys; the state is too large to show in full)\\'" note))
      (should (= (+ (string-to-number (match-string 1 note)) (- (length children) 3)) 1200))))
  ;; Breadth first: a later shallow key is shown before deep ones.
  (let* ((big (a2ui-obj)) (state (a2ui-obj "big" big "small" 1)))
    (dotimes (i 2000) (puthash (format "k%d" i) i big))
    (let* ((components (car (a2ui-agui-state-view "agent" state t)))
           (c (a2ui-agui-test--by-id components)))
      (should (= (length components) a2ui-agui-state-max-components))
      (should (gethash "s/small" c))
      (should (string-prefix-p "… (" (a2ui-agui-test--prop c "s/big~keys~more" "text")))
      (should-not (gethash "root~more" c)))))

(defmacro a2ui-agui-test--with-state (spec &rest body)
  "Run BODY with an Emacs-catalog agent and a fake clock.
SPEC is (AGENT CLOCK TIMERS): CLOCK is a variable holding the time,
and TIMERS collects (SECONDS . FUNCTION) of scheduled rebuilds,
newest first.  Surface buffers made meanwhile are killed after."
  (declare (indent 1))
  (let ((before (make-symbol "before")))
    `(let* ((a2ui-default-catalogs '(basic emacs))
            (a2ui-agui-auto-show-state nil)
            (a2ui-agui-state-refresh-seconds 0.5)
            (a2ui-vui-auto-show t)
            (,(nth 1 spec) 100.0)
            (,(nth 2 spec) nil)
            (a2ui-agui--clock (lambda () ,(nth 1 spec)))
            (,before (buffer-list)))
       (cl-letf (((symbol-function 'a2ui-agui--schedule)
                  (lambda (seconds fn) (push (cons seconds fn) ,(nth 2 spec)) 'timer)))
         (unwind-protect
             (a2ui-agui-test--with-agent (,(car spec) nil)
               ,@body)
           (dolist (b (buffer-list))
             (unless (memq b ,before) (kill-buffer b))))))))

(defun a2ui-agui-test--state-event (agent type json)
  "Feed AGENT a state event of TYPE carrying JSON."
  (a2ui-agui-test--event agent (format "{\"type\":%S,%s}" type json)))

(defun a2ui-agui-test--viewer (agent)
  "Return AGENT's state viewer surface, or nil."
  (a2ui-session-surface (a2ui-agui-agent-session agent) "a2ui-agui-state"))

(ert-deftest a2ui-agui-state-snapshot-then-deltas ()
  (a2ui-agui-test--with-state (agent clock timers)
    (a2ui-agui-test--state-event agent "STATE_SNAPSHOT"
                                 "\"snapshot\":{\"phase\":\"rolling\",\"pods\":[{\"name\":\"api-1\",\"ready\":true}]}")
    ;; Nothing is shown until asked.
    (should-not (a2ui-agui-test--viewer agent))
    (a2ui-agui-show-state agent)
    (let* ((viewer (a2ui-agui-test--viewer agent))
           (buffer (car (a2ui-vui--view (a2ui-agui-agent-session agent) "a2ui-agui-state"))))
      (should (equal (a2ui-catalog-id (a2ui-surface-catalog viewer)) a2ui-emacs-catalog-id))
      (should (= (length (a2ui-get viewer "/state/pods")) 1))
      (a2ui-vui-test--settle buffer)
      (should (string-search "test state" (a2ui-vui-test--text buffer)))
      (should (string-search "api-1" (a2ui-vui-test--text buffer)))
      (should (string-search "phase: rolling" (a2ui-vui-test--text buffer)))
      ;; Deltas, once the interval is past, are shown at once.
      (setq clock 101.0)
      (a2ui-agui-test--state-event agent "STATE_DELTA"
                                   "\"delta\":[{\"op\":\"add\",\"path\":\"/pods/-\",\"value\":{\"name\":\"api-2\",\"ready\":false}}]")
      (should (= (length (a2ui-get viewer "/state/pods")) 2))
      (setq clock 102.0)
      (a2ui-agui-test--state-event agent "STATE_DELTA"
                                   "\"delta\":[{\"op\":\"replace\",\"path\":\"/phase\",\"value\":\"done\"}]")
      (a2ui-vui-test--settle buffer)
      (should (string-search "api-2" (a2ui-vui-test--text buffer)))
      (should (string-search "phase: done" (a2ui-vui-test--text buffer)))
      (should-not (string-search "rolling" (a2ui-vui-test--text buffer)))
      (should-not timers)
      ;; A delta that fails leaves the state, and the viewer, as they were.
      (setq clock 103.0)
      (a2ui-agui-test--state-event agent "STATE_DELTA"
                                   "\"delta\":[{\"op\":\"test\",\"path\":\"/phase\",\"value\":\"x\"}]")
      (should (equal (gethash "text" (a2ui-surface-component viewer "s/phase")) "**phase**: done"))
      (should (equal (gethash "phase" (a2ui-agui-agent-state agent)) "done"))
      ;; Closing the viewer deletes it, and state events then leave it.
      (kill-buffer buffer)
      (should-not (a2ui-agui-test--viewer agent))
      (setq clock 104.0)
      (a2ui-agui-test--state-event agent "STATE_SNAPSHOT" "\"snapshot\":{\"n\":1}")
      (should-not (a2ui-agui-test--viewer agent))
      ;; The command opens it again.
      (a2ui-agui-show-state agent)
      (should (equal (gethash "text" (a2ui-surface-component (a2ui-agui-test--viewer agent) "s/n"))
                     "**n**: 1")))))

(ert-deftest a2ui-agui-state-refresh-is-throttled ()
  (a2ui-agui-test--with-state (agent clock timers)
    (let ((builds 0))
      (cl-letf* ((build (symbol-function 'a2ui-agui--state-build))
                 ((symbol-function 'a2ui-agui--state-build)
                  (lambda (a) (cl-incf builds) (funcall build a))))
        ;; No viewer: no rebuilds.
        (a2ui-agui-test--state-event agent "STATE_SNAPSHOT" "\"snapshot\":{\"n\":0}")
        (should (= builds 0))
        (a2ui-agui-show-state agent)
        (should (= builds 1))
        ;; A burst within the interval: one timer, for the rest of it.
        (dotimes (i 5)
          (setq clock (+ 100.1 (* i 0.05)))
          (a2ui-agui-test--state-event
           agent "STATE_DELTA" (format "\"delta\":[{\"op\":\"replace\",\"path\":\"/n\",\"value\":%d}]" (1+ i))))
        (should (= builds 1))
        (should (= (length timers) 1))
        (should (< (abs (- (caar timers) 0.4)) 1e-9))
        (should (equal (gethash "text" (a2ui-surface-component (a2ui-agui-test--viewer agent) "s/n"))
                       "**n**: 0"))
        ;; Meanwhile the mirror is not throttled.
        (should (= (gethash "n" (a2ui-agui-agent-state agent)) 5))
        ;; On the trailing edge the latest state is shown.
        (setq clock 100.5)
        (funcall (cdar timers))
        (should (= builds 2))
        (should (string-search "**n**: 5" (gethash "text" (a2ui-surface-component (a2ui-agui-test--viewer agent) "s/n"))))
        ;; Past the interval, a change is shown at once.
        (setq clock 101.2)
        (a2ui-agui-test--state-event agent "STATE_DELTA" "\"delta\":[{\"op\":\"replace\",\"path\":\"/n\",\"value\":6}]")
        (should (= builds 3))
        (should (= (length timers) 1))))))

(ert-deftest a2ui-agui-state-auto-show ()
  (a2ui-agui-test--with-state (agent clock timers)
    (let ((a2ui-agui-auto-show-state t))
      (a2ui-agui-test--state-event agent "STATE_DELTA" "\"delta\":[{\"op\":\"add\",\"path\":\"/n\",\"value\":1}]")
      (should (a2ui-agui-test--viewer agent))
      (should (car (a2ui-vui--view (a2ui-agui-agent-session agent) "a2ui-agui-state")))
      ;; Only the first time: once closed, it stays closed.
      (a2ui-delete-surface (a2ui-agui-agent-session agent) "a2ui-agui-state")
      (setq clock 105.0)
      (a2ui-agui-test--state-event agent "STATE_SNAPSHOT" "\"snapshot\":{\"n\":2}")
      (should-not (a2ui-agui-test--viewer agent)))))

(ert-deftest a2ui-agui-state-mirror ()
  (a2ui-agui-test--with-agent (agent nil)
    (let ((session (a2ui-agui-agent-session agent)))
      (should (equal (a2ui-session-reserved-paths session) '("/agui")))
      (a2ui-agui-test--state-event agent "STATE_SNAPSHOT" "\"snapshot\":{\"n\":1}")
      ;; A render: the new surface has the state, beside its data.
      (a2ui-agui-receive agent (a2ui-agui-test--render-stream "c1" "[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/agui/state/n\"}}]"))
      (let ((surface (a2ui-session-surface session "s")))
        (should (= (a2ui-get surface "/agui/state/n") 1))
        ;; A delta reaches it, as a copy.
        (a2ui-agui-test--state-event agent "STATE_DELTA" "\"delta\":[{\"op\":\"replace\",\"path\":\"/n\",\"value\":2}]")
        (should (= (a2ui-get surface "/agui/state/n") 2))
        (should-not (eq (a2ui-get surface "/agui/state") (a2ui-agui-agent-state agent)))
        ;; A data update at / cannot wipe it.
        (a2ui-apply-message session (a2ui-obj "version" "v0.9"
                                              "updateDataModel" (a2ui-obj "surfaceId" "s" "path" "/"
                                                                          "value" (a2ui-obj "x" 1))))
        (should (= (a2ui-get surface "/x") 1))
        (should (= (a2ui-get surface "/agui/state/n") 2)))
      ;; The client's own surfaces hold no mirror.
      (a2ui-apply-message session (a2ui-obj "version" "v0.9"
                                            "createSurface" (a2ui-obj "surfaceId" "a2ui-agui-interrupt-i"
                                                                      "catalogId" a2ui-basic-catalog-id)))
      (a2ui-agui-test--state-event agent "STATE_SNAPSHOT" "\"snapshot\":{\"n\":3}")
      (should-not (a2ui-get (a2ui-session-surface session "a2ui-agui-interrupt-i") "/agui"))
      ;; The render guide tells the agent.
      (should (string-search "mirrored read-only at /agui/state"
                             (gethash "value" (aref (gethash "context" (a2ui-agui-run-input agent)) 1)))))))

(defun a2ui-agui-test--renders (fn)
  "Call FN and return the ids of the surfaces whose root it rendered."
  (let* ((seen nil)
         (counter (lambda (surface id &optional _scope)
                    (when (equal id "root") (push (a2ui-surface-id surface) seen)))))
    (advice-add 'a2ui-vui-render :before counter)
    (unwind-protect (funcall fn)
      (advice-remove 'a2ui-vui-render counter))
    (delete-dups seen)))

(ert-deftest a2ui-agui-state-bound-table-and-chart ()
  (a2ui-agui-test--with-state (agent clock timers)
    (let ((session (a2ui-agui-agent-session agent))
          (a2ui-chart-max-redraws-per-second 1e9))
      (cl-letf (((symbol-function 'a2ui-emacs-chart-graphical-p) #'ignore))
        (a2ui-vui-attach session)
        (a2ui-agui-test--state-event
         agent "STATE_SNAPSHOT"
         "\"snapshot\":{\"pods\":[{\"name\":\"api-1\",\"ready\":true}],\"latency\":[{\"t\":1,\"ms\":10},{\"t\":2,\"ms\":12}]}")
        (a2ui-agui-receive
         agent (a2ui-agui-test--render-stream
                "c1" (concat "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"pods\",\"lat\"]},"
                             "{\"id\":\"pods\",\"component\":\"Table\",\"rows\":{\"path\":\"/agui/state/pods\"},\"columns\":[{\"label\":\"Pod\",\"key\":\"name\"},{\"label\":\"Ready\",\"key\":\"ready\"}]},"
                             "{\"id\":\"lat\",\"component\":\"Chart\",\"data\":{\"path\":\"/agui/state/latency\"},\"spec\":{\"mark\":\"point\",\"encoding\":{\"x\":{\"field\":\"t\",\"type\":\"quantitative\"},\"y\":{\"field\":\"ms\",\"type\":\"quantitative\"}}}}]")))
        ;; Another surface shows nothing of the state.
        (a2ui-agui-receive
         agent (string-replace
                "\\\"surfaceId\\\":\\\"s\\\"" "\\\"surfaceId\\\":\\\"u\\\""
                (a2ui-agui-test--render-stream "c2" "[{\"id\":\"root\",\"component\":\"Text\",\"text\":{\"path\":\"/x\"}}]")))
        (let ((buffer (car (a2ui-vui--view session "s")))
              (other (car (a2ui-vui--view session "u"))))
          (should (buffer-live-p other))
          (a2ui-vui-test--settle buffer)
          (should (string-search "api-1" (a2ui-vui-test--text buffer)))
          (should (string-match-p "^2 +12$" (a2ui-vui-test--text buffer)))
          (should (equal (a2ui-agui-test--renders
                          (lambda ()
                            (a2ui-agui-test--state-event
                             agent "STATE_DELTA"
                             "\"delta\":[{\"op\":\"add\",\"path\":\"/pods/-\",\"value\":{\"name\":\"api-2\",\"ready\":false}},{\"op\":\"add\",\"path\":\"/latency/-\",\"value\":{\"t\":3,\"ms\":99}}]")
                            (a2ui-vui-test--settle buffer)
                            (a2ui-vui-test--settle other)))
                         '("s")))
          (should (string-search "api-2" (a2ui-vui-test--text buffer)))
          (should (string-match-p "^3 +99$" (a2ui-vui-test--text buffer))))))))

(ert-deftest a2ui-agui-state-reserved-for-agent-and-user ()
  (a2ui-agui-test--with-tools (agent nil)
    (let* ((session (a2ui-agui-agent-session agent))
           (host (a2ui-agui-agent-host agent))
           (call (lambda (name json)
                   (let (out)
                     (a2ui-tools-call host name (a2ui-json-parse json) (lambda (r) (setq out r)))
                     (a2ui-json-parse out)))))
      (a2ui-agui-test--state-event agent "STATE_SNAPSHOT" "\"snapshot\":{\"n\":1}")
      ;; render_a2ui data with an agui key: that key goes, with an error.
      (a2ui-agui-receive agent (string-replace
                                "\\\"components" "\\\"data\\\":{\\\"agui\\\":{\\\"state\\\":0},\\\"x\\\":1},\\\"components"
                                (a2ui-agui-test--render-stream "c1" "[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"hi\"}]")))
      (let ((surface (a2ui-session-surface session "s")))
        (should (= (a2ui-get surface "/x") 1))
        (should (= (a2ui-get surface "/agui/state/n") 1))
        (should (equal (plist-get (a2ui-agui--call agent "c1") :errors)
                       '("[VALIDATION_FAILED] /updateDataModel/value/agui: \"/agui\" is reserved: the client mirrors your shared AG-UI state at /agui/state; change it with STATE_SNAPSHOT or STATE_DELTA")))
        ;; Saved without it; recalled with the live state, and recall
        ;; data can't name it.
        (let* ((result (funcall call "save_a2ui" "{\"surfaceId\":\"s\",\"name\":\"ui\"}"))
               (saved (progn
                        (should (equal (gethash "status" result) "saved"))
                        (with-temp-buffer
                          (insert-file-contents (gethash "file" result))
                          (a2ui-json-parse (buffer-string))))))
          (should (equal (hash-table-keys (gethash "data" (gethash "surface" saved))) '("x"))))
        (let ((result (funcall call "recall_a2ui" "{\"name\":\"ui\",\"surfaceId\":\"r\",\"data\":{\"agui\":{}}}")))
          (should (equal (gethash "status" result) "error"))
          (should (string-search "is reserved: the client mirrors" (gethash "error" result))))
        (should (equal (gethash "status" (funcall call "recall_a2ui" "{\"name\":\"ui\",\"surfaceId\":\"r\"}")) "shown"))
        (should (= (a2ui-get (a2ui-session-surface session "r") "/agui/state/n") 1))
        ;; update_a2ui under /agui is refused.
        (let ((result (funcall call "update_a2ui" "{\"surfaceId\":\"s\",\"data\":[{\"path\":\"/agui/state/n\",\"value\":9}]}")))
          (should (equal (gethash "status" result) "invalid"))
          (should (string-search "\"/agui\" is reserved" (aref (gethash "errors" result) 0))))
        (should (= (a2ui-get surface "/agui/state/n") 1))
        ;; Inputs can't bind there.
        (let ((result (funcall call "update_a2ui" "{\"surfaceId\":\"s\",\"components\":[{\"id\":\"f\",\"component\":\"TextField\",\"label\":\"N\",\"value\":{\"path\":\"/agui/state/n\"}}]}")))
          (should (equal (gethash "status" result) "invalid"))
          (should (string-search "Inputs can't bind under /agui, which mirrors the agent's state"
                                 (aref (gethash "errors" result) 0))))
        ;; The user can't edit it.
        (let (shown)
          (cl-letf (((symbol-function 'message) (lambda (fmt &rest args) (setq shown (apply #'format fmt args)))))
            (a2ui-set surface "/agui/state/n" 5))
          (should (equal shown "a2ui: /agui/state mirrors the agent's state and can't be edited")))
        (should (= (a2ui-get surface "/agui/state/n") 1))
        ;; What goes out with an action leaves it out.
        (let ((metadata (progn (setf (a2ui-surface-send-data-model surface) t)
                               (a2ui--metadata surface))))
          (should (equal (hash-table-keys (gethash "s" (gethash "surfaces" (gethash "a2uiClientDataModel" metadata))))
                         '("x"))))))))

(provide 'a2ui-agui-test)
;;; a2ui-agui-test.el ends here
