;;; a2ui-hosts-test.el --- Tests for the tool layer and its hosts -*- lexical-binding: t; -*-

;;; Commentary:

;; The shared A2UI tools, the MCP server (over real HTTP, through
;; curl), the gptel adapter (through gptel's own argument handling) and
;; the agent-shell adapter (with agent-shell's functions stubbed).

;;; Code:

(require 'ert)
(require 'a2ui)
(require 'a2ui-agent-shell)
(require 'a2ui-gptel)
(require 'gptel)

(defvar agent-shell-mcp-servers)
(defvar agent-shell-permission-responder-function)
(defvar gptel--fsm-last)
(defvar comint-last-prompt)

(defun a2ui-hosts-test--host (&optional deliver)
  "Return a host, without a renderer, that delivers with DELIVER."
  (let ((a2ui-tools-host-functions nil))
    (a2ui-tools-host-create :name "test" :deliver deliver)))

(defun a2ui-hosts-test--call (host name json)
  "Call tool NAME of HOST with JSON arguments; return the result string."
  (let (result)
    (a2ui-tools-call host name (a2ui-json-parse json) (lambda (r) (setq result r)))
    result))

(defconst a2ui-hosts-test--form
  "{\"surfaceId\":\"f\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"name\",\"go\"]},{\"id\":\"name\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/name\"}},{\"id\":\"go_l\",\"component\":\"Text\",\"text\":\"Go\"},{\"id\":\"go\",\"component\":\"Button\",\"child\":\"go_l\",\"action\":{\"event\":{\"name\":\"submit\",\"context\":{\"name\":{\"path\":\"/name\"}}}}}],\"data\":{\"name\":\"Ada\"}}"
  "render_a2ui arguments for a small form.")

(defun a2ui-hosts-test--press (host surface-id button)
  "Press BUTTON on HOST's surface SURFACE-ID."
  (let ((surface (a2ui-session-surface (a2ui-tools-host-session host) surface-id)))
    (a2ui-dispatch-action surface (a2ui-surface-component surface button))))

;;;; Tools

(ert-deftest a2ui-hosts-render ()
  (let ((host (a2ui-hosts-test--host)))
    (should (equal (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
                   "{\"status\":\"shown\",\"surfaceId\":\"f\"}"))
    (let ((surface (a2ui-session-surface (a2ui-tools-host-session host) "f")))
      (should (equal (a2ui-get surface "/name") "Ada"))
      ;; The most capable catalog is the default.
      (should (eq (a2ui-surface-catalog surface) (a2ui-catalog 'emacs))))
    ;; Rendering again replaces the surface's components.
    (a2ui-hosts-test--call host "render_a2ui" "{\"surfaceId\":\"f\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"done\"}]}")
    (let ((surface (a2ui-session-surface (a2ui-tools-host-session host) "f")))
      (should (a2ui-surface-component surface "root"))
      (should-not (a2ui-surface-component surface "name")))))

(ert-deftest a2ui-hosts-render-invalid ()
  (let* ((host (a2ui-hosts-test--host))
         (result (a2ui-json-parse (a2ui-hosts-test--call host "render_a2ui"
                                                         "{\"surfaceId\":\"x\",\"components\":[{\"id\":\"root\",\"component\":\"Blink\"}]}"))))
    (should (equal (gethash "status" result) "invalid"))
    (should (string-match-p "Unknown component type Blink" (aref (gethash "errors" result) 0)))
    (should (string-match-p "a2ui_catalog" (gethash "hint" result)))))

(ert-deftest a2ui-hosts-render-bad-action ()
  ;; A string event is a common slip; the button could never fire.
  (let* ((host (a2ui-hosts-test--host))
         (result (a2ui-json-parse
                  (a2ui-hosts-test--call
                   host "render_a2ui"
                   "{\"surfaceId\":\"c\",\"components\":[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"l\",\"action\":{\"event\":\"decide\"}},{\"id\":\"l\",\"component\":\"Text\",\"text\":\"Go\"}]}"))))
    (should (equal (gethash "status" result) "invalid"))
    (should (string-match-p "/action: Expected an action like {\"event\": {\"name\""
                            (aref (gethash "errors" result) 0)))))

(ert-deftest a2ui-hosts-render-bad-binding ()
  ;; Only {path} and {call} objects are dynamic values.
  (let* ((host (a2ui-hosts-test--host))
         (result (a2ui-json-parse
                  (a2ui-hosts-test--call
                   host "render_a2ui"
                   "{\"surfaceId\":\"c\",\"components\":[{\"id\":\"root\",\"component\":\"Button\",\"child\":\"l\",\"action\":{\"event\":{\"name\":\"go\",\"context\":{\"why\":{\"bind\":\"/why\"},\"ok\":{\"path\":\"/ok\"}}}}},{\"id\":\"l\",\"component\":\"Text\",\"text\":{\"bind\":\"/label\"}}]}")))
         (errors (append (gethash "errors" result) nil)))
    (should (= 2 (length errors)))
    (should (seq-find (lambda (e) (string-match-p "/action/event/context/why: Expected a literal" e)) errors))
    (should (seq-find (lambda (e) (string-match-p "/text: Expected a literal" e)) errors))))

(ert-deftest a2ui-hosts-await-without-a-surface ()
  (let ((host (a2ui-hosts-test--host)))
    ;; No such surface: no point waiting.
    (should (string-match-p "No surface nope"
                            (a2ui-hosts-test--call host "a2ui_await_action" "{\"surfaceId\":\"nope\"}")))
    ;; A rejected render: the press cannot come, so say so at once.
    (a2ui-hosts-test--call host "render_a2ui" "{\"surfaceId\":\"f\",\"components\":[{\"id\":\"root\",\"component\":\"Blink\"}]}")
    (let ((result (a2ui-json-parse (a2ui-hosts-test--call host "a2ui_await_action" "{\"surfaceId\":\"f\"}"))))
      (should (equal (gethash "status" result) "invalid"))
      (should (string-match-p "Blink" (aref (gethash "errors" result) 0))))
    ;; Fixed, the await waits again.
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (should-not (a2ui-hosts-test--call host "a2ui_await_action" "{\"surfaceId\":\"f\"}"))
    (should (= 1 (length (a2ui-tools-host-waiters host))))))

(ert-deftest a2ui-hosts-normalize ()
  (let* ((host (a2ui-hosts-test--host))
         (result (a2ui-hosts-test--call
                  host "render_a2ui"
                  "{\"surfaceId\":\"n\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"props\":{\"children\":[{\"id\":\"t\",\"component\":\"Text\",\"text\":\"hi\"},{\"id\":\"b\",\"component\":\"Button\",\"child\":{\"id\":\"bl\",\"component\":\"Text\",\"text\":\"Go\"},\"action\":{\"event\":{\"name\":\"go\"}}}]}}]}")))
    (should (equal result "{\"status\":\"shown\",\"surfaceId\":\"n\"}"))
    (let ((surface (a2ui-session-surface (a2ui-tools-host-session host) "n")))
      (should (equal (gethash "children" (a2ui-surface-component surface "root")) ["t" "b"]))
      (should (equal (gethash "child" (a2ui-surface-component surface "b")) "bl"))
      (should (a2ui-surface-component surface "bl")))))

(ert-deftest a2ui-hosts-update ()
  (let ((host (a2ui-hosts-test--host)))
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (should (equal (a2ui-hosts-test--call
                    host "update_a2ui"
                    "{\"surfaceId\":\"f\",\"components\":[{\"id\":\"go_l\",\"component\":\"Text\",\"text\":\"Send\"}],\"data\":[{\"path\":\"/name\",\"value\":\"Grace\"},{\"path\":\"/extra\",\"value\":1},{\"path\":\"/extra\"}]}")
                   "{\"status\":\"shown\",\"surfaceId\":\"f\"}"))
    (let ((surface (a2ui-session-surface (a2ui-tools-host-session host) "f")))
      (should (equal (a2ui-get surface "/name") "Grace"))
      (should (eq (gethash "extra" (a2ui-surface-data surface) 'absent) 'absent))
      (should (equal (gethash "text" (a2ui-surface-component surface "go_l")) "Send"))
      (should (a2ui-surface-component surface "name")))
    (should (string-match-p "No surface nope"
                            (a2ui-hosts-test--call host "update_a2ui" "{\"surfaceId\":\"nope\"}")))))

(ert-deftest a2ui-hosts-catalog ()
  (let ((host (a2ui-hosts-test--host)))
    (should (string-match-p "^Table: " (a2ui-hosts-test--call host "a2ui_catalog" "{}")))
    (let ((schemas (a2ui-json-parse (a2ui-hosts-test--call host "a2ui_catalog" "{\"components\":[\"Diff\",\"Nope\"]}"))))
      (should (hash-table-p (gethash "Diff" schemas)))
      (should (equal (gethash "Nope" schemas) "unknown component")))))

(ert-deftest a2ui-hosts-actions-delivery ()
  ;; With DELIVER and no waiter, actions go to DELIVER.
  (let* ((delivered nil)
         (host (a2ui-hosts-test--host (lambda (text) (push text delivered)))))
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (a2ui-hosts-test--press host "f" "go")
    (should (equal delivered '("User performed action \"submit\" on surface \"f\" (component: go). Context: {\"name\":\"Ada\"}")))
    ;; A waiting a2ui_await_action takes it instead.
    (let (awaited)
      (a2ui-tools-call host "a2ui_await_action" (a2ui-json-parse "{\"surfaceId\":\"f\"}") (lambda (r) (setq awaited r)))
      (should-not awaited)
      (a2ui-hosts-test--press host "f" "go")
      (should (string-match-p "action \"submit\"" awaited))
      (should (= 1 (length delivered))))))

(ert-deftest a2ui-hosts-await-queue-and-timeout ()
  (let ((host (a2ui-hosts-test--host)))
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (let ((inhibit-message t)) (a2ui-hosts-test--press host "f" "go"))
    ;; Without DELIVER the action waits for a2ui_await_action.
    (should (string-match-p "action \"submit\"" (a2ui-hosts-test--call host "a2ui_await_action" "{}")))
    (let (result)
      (a2ui-tools-call host "a2ui_await_action" (a2ui-json-parse "{\"timeoutSeconds\":0.05}") (lambda (r) (setq result r)))
      (sleep-for 0.2)
      (should (string-match-p "\"status\":\"waiting\"" result))
      (should-not (a2ui-tools-host-waiters host)))))

(ert-deftest a2ui-hosts-await-caller-gone ()
  ;; An await whose client gave up does not take the next press.
  (let ((host (a2ui-hosts-test--host))
        (live t)
        abandoned)
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (let ((a2ui-tools-caller-live-p (lambda () live)))
      (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") (lambda (r) (setq abandoned r))))
    (setq live nil)
    (let ((inhibit-message t)) (a2ui-hosts-test--press host "f" "go"))
    (should-not abandoned)
    (should-not (a2ui-tools-host-waiters host))
    (should (string-match-p "action \"submit\"" (a2ui-hosts-test--call host "a2ui_await_action" "{}")))))

(ert-deftest a2ui-hosts-await-ends-when-closed ()
  (let ((host (a2ui-hosts-test--host))
        result)
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") (lambda (r) (setq result r)))
    (should-not result)
    (a2ui-delete-surface (a2ui-tools-host-session host) "f")
    (should (string-match-p "\"status\":\"closed\"" result))
    (should-not (a2ui-tools-host-waiters host))))

(ert-deftest a2ui-hosts-late-errors ()
  ;; An error that comes after the render returned (a Diagram is drawn
  ;; later) fails the surface: a pending await gets it, so does the
  ;; next one, and save_a2ui refuses.  The chat is not interrupted.
  (let* ((delivered nil)
         (host (a2ui-hosts-test--host (lambda (text) (push text delivered))))
         (surface nil)
         result)
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (setq surface (a2ui-session-surface (a2ui-tools-host-session host) "f"))
    (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") (lambda (r) (setq result r)))
    (should-not result)
    (let ((inhibit-message t))
      (a2ui-report-validation-error surface "/components/root/source" "dot failed: syntax error"))
    (let ((answer (a2ui-json-parse result)))
      (should (equal (gethash "status" answer) "invalid"))
      (should (equal (gethash "errors" answer)
                     ["VALIDATION_FAILED /components/root/source: dot failed: syntax error"])))
    (should-not (a2ui-tools-host-waiters host))
    (should-not delivered)
    (should (string-match-p "\"status\":\"invalid\".*dot failed"
                            (a2ui-hosts-test--call host "a2ui_await_action" "{\"surfaceId\":\"f\"}")))
    (should (string-match-p "Fix the failed render"
                            (a2ui-hosts-test--call host "save_a2ui" "{\"surfaceId\":\"f\",\"name\":\"x\"}")))
    ;; An error about no surface in particular changes nothing.
    (let ((inhibit-message t))
      (a2ui--send-error (a2ui-tools-host-session host) nil "INVALID_MESSAGE" "bad"))
    (should (= 1 (length (alist-get "f" (a2ui-tools-host-failed host) nil nil #'equal))))
    ;; Rendering again clears it.
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (should-not (alist-get "f" (a2ui-tools-host-failed host) nil nil #'equal))))

(defun a2ui-hosts-test--waiting-p (host &optional surface-id)
  "Return non-nil when HOST's agent waits, on SURFACE-ID when given."
  (seq-find (pcase-lambda (`(,session . ,id))
              (and (eq session (a2ui-tools-host-session host))
                   (or (null surface-id) (equal id surface-id))))
            (a2ui-waiting)))

(ert-deftest a2ui-hosts-waiting-signal ()
  (let ((host (a2ui-hosts-test--host))
        (started nil)
        (a2ui-waiting-notify nil)
        result)
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (let ((a2ui-waiting-functions (list (lambda (session id) (push (cons session id) started)))))
      (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") (lambda (r) (setq result r))))
    (should (equal started (list (cons (a2ui-tools-host-session host) "f"))))
    (should (a2ui-hosts-test--waiting-p host "f"))
    ;; The mode line says so.
    (should (memq 'a2ui--waiting-mode-line-construct global-mode-string))
    (should (string-match-p "a2ui: .*waiting" (a2ui--waiting-mode-line)))
    (let ((a2ui-waiting-indicator nil))
      (should (equal (a2ui--waiting-mode-line) "")))
    ;; The press ends the wait.
    (a2ui-hosts-test--press host "f" "go")
    (should result)
    (should-not (a2ui-hosts-test--waiting-p host))
    ;; So does a timeout, and a closed surface.
    (a2ui-tools-call host "a2ui_await_action" (a2ui-json-parse "{\"timeoutSeconds\":0.05}") #'ignore)
    (should (a2ui-hosts-test--waiting-p host))
    (sleep-for 0.2)
    (should-not (a2ui-hosts-test--waiting-p host))
    (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") #'ignore)
    (a2ui-delete-surface (a2ui-tools-host-session host) "f")
    (should-not (a2ui-hosts-test--waiting-p host))))

(ert-deftest a2ui-hosts-waiting-caller-gone ()
  ;; An await whose client gave up is not shown as waiting.
  (let ((host (a2ui-hosts-test--host))
        (live t)
        (a2ui-waiting-notify nil))
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (let ((a2ui-tools-caller-live-p (lambda () live)))
      (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") #'ignore))
    (should (a2ui-hosts-test--waiting-p host))
    (setq live nil)
    (should-not (a2ui-hosts-test--waiting-p host))))

(ert-deftest a2ui-hosts-waiting-notify-and-goto ()
  (let* ((a2ui-tools-host-functions (list #'a2ui-vui-attach))
         (a2ui-vui-auto-show nil)
         (a2ui-log-messages nil)
         (host (a2ui-tools-host-create :name "Helper"))
         (a2ui-waiting-notify 'echo)
         (shown nil))
    (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
    (let ((buffer nil))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            ;; The surface is off screen, so the user is told.
            (cl-letf (((symbol-function 'message)
                       (lambda (fmt &rest args) (push (apply #'format fmt args) shown))))
              (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") #'ignore))
            (should (string-match-p "Helper is waiting for you on f" (car shown)))
            (a2ui-goto-waiting)
            (setq buffer (window-buffer (selected-window)))
            (should (equal (buffer-local-value 'a2ui-vui-surface-id buffer) "f"))
            ;; On screen, the next wait says nothing.
            (setq shown nil)
            (cl-letf (((symbol-function 'message)
                       (lambda (fmt &rest args) (push (apply #'format fmt args) shown))))
              (a2ui-tools-call host "a2ui_await_action" (a2ui-obj "surfaceId" "f") #'ignore))
            (should-not shown))
        (a2ui-delete-surface (a2ui-tools-host-session host) "f")
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest a2ui-hosts-from-lisp ()
  (let ((v (a2ui-tools-from-lisp '(:a [1 (:b :json-false)] :c :null :d ((x . 1))))))
    (should (equal (a2ui-json-encode v) "{\"a\":[1,{\"b\":false}],\"c\":null,\"d\":{\"x\":1}}"))))

(ert-deftest a2ui-hosts-specs-are-small ()
  (let ((size (length (a2ui-json-encode (vconcat (mapcar (lambda (s) (a2ui-obj "name" (plist-get s :name)
                                                                               "description" (plist-get s :description)
                                                                               "parameters" (plist-get s :parameters)))
                                                         (a2ui-tools-specs nil)))))))
    ;; Keep the seven tools compact; the catalog comes on demand.
    (should (< size 4800))))

;;;; MCP over HTTP

(defun a2ui-hosts-test--http (method url &optional body headers)
  "Send METHOD to URL with BODY and HEADERS via curl; return (STATUS . BODY).
Emacs keeps serving requests while it waits."
  (let* ((out (generate-new-buffer " *curl*"))
         (proc (make-process :name "curl" :buffer out :noquery t :sentinel #'ignore
                             :command (append (list "curl" "-s" "-o" "-" "-w" "\n%{http_code}" "-X" method url
                                                    "-H" "Content-Type: application/json")
                                              (mapcan (lambda (h) (list "-H" h)) headers)
                                              (when body (list "--data-binary" body)))))
         (deadline (+ (float-time) 10)))
    (while (and (process-live-p proc) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (with-current-buffer out
      (prog1 (let* ((text (buffer-string))
                    (nl (string-search "\n" text (max 0 (- (length text) 5)))))
               (cons (string-to-number (substring text (1+ nl))) (substring text 0 nl)))
        (kill-buffer out)))))

(defmacro a2ui-hosts-test--with-mcp (spec &rest body)
  "Run BODY with an MCP endpoint; SPEC is (HOST URL)."
  (declare (indent 1))
  `(let* ((a2ui-tools-host-functions nil)
          (,(car spec) (a2ui-tools-host-create :name "mcp-test"))
          (,(cadr spec) (a2ui-mcp-register ,(car spec))))
     (unwind-protect (progn ,@body)
       (a2ui-mcp-unregister ,(cadr spec)))))

(defun a2ui-hosts-test--rpc (url method &optional params id)
  "Call METHOD with PARAMS at URL as JSON-RPC request ID; return the reply."
  (let ((reply (a2ui-hosts-test--http
                "POST" url (a2ui-json-encode (a2ui-obj "jsonrpc" "2.0" "id" (or id 1) "method" method
                                                       "params" (or params (a2ui-obj)))))))
    (should (= (car reply) 200))
    (a2ui-json-parse (cdr reply))))

(ert-deftest a2ui-hosts-mcp-handshake ()
  (skip-unless (executable-find "curl"))
  (a2ui-hosts-test--with-mcp (host url)
    (let ((init (gethash "result" (a2ui-hosts-test--rpc url "initialize"
                                                        (a2ui-obj "protocolVersion" "2025-03-26"
                                                                  "capabilities" (a2ui-obj)
                                                                  "clientInfo" (a2ui-obj "name" "t" "version" "1"))))))
      (should (equal (gethash "protocolVersion" init) "2025-03-26"))
      (should (hash-table-p (gethash "tools" (gethash "capabilities" init)))))
    (should (= 202 (car (a2ui-hosts-test--http "POST" url "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"))))
    (let ((tools (gethash "tools" (gethash "result" (a2ui-hosts-test--rpc url "tools/list")))))
      (should (equal (mapcar (lambda (tool) (gethash "name" tool)) tools)
                     '("render_a2ui" "update_a2ui" "a2ui_catalog" "a2ui_await_action"
                       "save_a2ui" "list_a2ui" "recall_a2ui")))
      (should (equal (gethash "type" (gethash "inputSchema" (aref tools 0))) "object")))
    (should (= 405 (car (a2ui-hosts-test--http "GET" url))))
    (should (= 404 (car (a2ui-hosts-test--http "POST" (concat url "00") "{}"))))
    (should (= 403 (car (a2ui-hosts-test--http "POST" url "{}" '("Origin: https://evil.example")))))
    (should (equal (gethash "code" (gethash "error" (a2ui-hosts-test--rpc url "frobnicate"))) -32601))))

(ert-deftest a2ui-hosts-mcp-unicode-action ()
  (skip-unless (executable-find "curl"))
  (a2ui-hosts-test--with-mcp (host url)
    (let ((args (a2ui-json-parse a2ui-hosts-test--form)))
      (puthash "name" "Zoë 日本語 🐈" (gethash "data" args))
      (a2ui-hosts-test--rpc url "tools/call" (a2ui-obj "name" "render_a2ui" "arguments" args)))
    (a2ui-hosts-test--press host "f" "go")
    (let* ((reply (a2ui-hosts-test--rpc url "tools/call"
                                      (a2ui-obj "name" "a2ui_await_action" "arguments" (a2ui-obj))))
           (text (gethash "text" (aref (gethash "content" (gethash "result" reply)) 0))))
      (should (string-match-p "Zoë 日本語 🐈" text))
      (let ((context (a2ui-json-parse (substring text (+ (string-search "Context: " text) 9)))))
        (should (equal (gethash "name" context) "Zoë 日本語 🐈"))))))

(ert-deftest a2ui-hosts-mcp-fixed-token ()
  (let ((a2ui-tools-host-functions nil))
    (let ((url (a2ui-mcp-register (a2ui-tools-host-create :name "fixed") "c0ffee")))
      (unwind-protect (should (string-suffix-p "/mcp/c0ffee" url))
        (a2ui-mcp-unregister url)))
    (should-error (a2ui-mcp-register (a2ui-tools-host-create :name "bad") "not hex") :type 'a2ui-error)))

(ert-deftest a2ui-hosts-mcp-tools-call-and-await ()
  (skip-unless (executable-find "curl"))
  (a2ui-hosts-test--with-mcp (host url)
    (let ((result (gethash "result" (a2ui-hosts-test--rpc url "tools/call"
                                                          (a2ui-obj "name" "render_a2ui"
                                                                    "arguments" (a2ui-json-parse a2ui-hosts-test--form))))))
      (should (eq (gethash "isError" result) :false))
      (should (equal (gethash "text" (aref (gethash "content" result) 0)) "{\"status\":\"shown\",\"surfaceId\":\"f\"}")))
    ;; a2ui_await_action holds the HTTP response until the button is pressed.
    (let* ((out (generate-new-buffer " *await*"))
           (proc (make-process :name "curl-await" :buffer out :noquery t :sentinel #'ignore
                               :command (list "curl" "-s" "-X" "POST" url "-H" "Content-Type: application/json"
                                              "--data-binary"
                                              (a2ui-json-encode (a2ui-obj "jsonrpc" "2.0" "id" 7 "method" "tools/call"
                                                                          "params" (a2ui-obj "name" "a2ui_await_action"
                                                                                             "arguments" (a2ui-obj "surfaceId" "f")))))))
           (deadline (+ (float-time) 5)))
      (while (and (null (a2ui-tools-host-waiters host)) (< (float-time) deadline))
        (accept-process-output nil 0.02))
      (should (process-live-p proc))
      (a2ui-hosts-test--press host "f" "go")
      (while (and (process-live-p proc) (< (float-time) deadline))
        (accept-process-output nil 0.02))
      (let ((reply (with-current-buffer out (a2ui-json-parse (buffer-string)))))
        (should (equal (gethash "id" reply) 7))
        (should (string-match-p "User performed action \"submit\""
                                (gethash "text" (aref (gethash "content" (gethash "result" reply)) 0)))))
      (kill-buffer out))))

;;;; gptel

(defun a2ui-hosts-test--eventually (pred)
  "Return PRED's value once non-nil, letting timers run for up to 2s."
  (let ((deadline (+ (float-time) 2)) value)
    (while (and (not (setq value (funcall pred))) (< (float-time) deadline))
      (sleep-for 0.01))
    value))

(defun a2ui-hosts-test--gptel-call (tool json)
  "Run gptel TOOL with JSON args the way gptel does; return the result."
  (let ((args (gptel--json-read-string json))
        result)
    (apply (gptel-tool-function tool) (lambda (r) (setq result r))
           (gptel--map-tool-args tool args))
    result))

(ert-deftest a2ui-hosts-gptel-tools ()
  (let* ((a2ui-tools-host-functions nil)
         (tools (a2ui-gptel-tools))
         (render (seq-find (lambda (tool) (equal (gptel-tool-name tool) "render_a2ui")) tools)))
    (should (equal (mapcar #'gptel-tool-name tools)
                   '("render_a2ui" "update_a2ui" "a2ui_catalog" "a2ui_await_action"
                     "save_a2ui" "list_a2ui" "recall_a2ui")))
    (should (gptel-tool-async render))
    (with-temp-buffer
      (should (equal (a2ui-hosts-test--gptel-call render a2ui-hosts-test--form)
                     "{\"status\":\"shown\",\"surfaceId\":\"f\"}"))
      (let ((surface (a2ui-session-surface (a2ui-tools-host-session (a2ui-gptel-host)) "f")))
        (should (equal (a2ui-get surface "/name") "Ada"))))))

(ert-deftest a2ui-hosts-gptel-data-as-text ()
  ;; gptel closes every object argument, so free-form data is JSON text.
  (let* ((a2ui-tools-host-functions nil)
         (render (car (a2ui-gptel-tools)))
         (data (seq-find (lambda (a) (equal (plist-get a :name) "data")) (gptel-tool-args render))))
    (should (equal (format "%s" (plist-get data :type)) "string"))
    (with-temp-buffer
      (should (equal (a2ui-hosts-test--gptel-call
                      render
                      (a2ui-json-encode
                       (a2ui-obj "surfaceId" "f"
                                 "components" (gethash "components" (a2ui-json-parse a2ui-hosts-test--form))
                                 "data" "{\"name\":\"Lin\"}")))
                     "{\"status\":\"shown\",\"surfaceId\":\"f\"}"))
      (should (equal (a2ui-get (a2ui-session-surface (a2ui-tools-host-session (a2ui-gptel-host)) "f") "/name")
                     "Lin")))))

(ert-deftest a2ui-hosts-gptel-busy-while-tools-run ()
  ;; While tools run gptel has no request open, only a live state machine.
  (with-temp-buffer
    (setq-local gptel--fsm-last (gptel-make-fsm :state 'TOOL :info (list :buffer (current-buffer))))
    (should (a2ui-gptel--busy-p (current-buffer)))
    (setf (gptel-fsm-state gptel--fsm-last) 'DONE)
    (should-not (a2ui-gptel--busy-p (current-buffer)))))

(ert-deftest a2ui-hosts-gptel-sends-actions ()
  (let* ((a2ui-tools-host-functions nil)
         (render (car (a2ui-gptel-tools)))
         (sent nil))
    (with-temp-buffer
      (setq-local gptel-mode t)
      (insert "### hello\n")
      (a2ui-hosts-test--gptel-call render a2ui-hosts-test--form)
      (cl-letf (((symbol-function 'gptel-send) (lambda (&rest _) (push (buffer-string) sent))))
        (a2ui-hosts-test--press (a2ui-gptel-host) "f" "go"))
      (should (= 1 (length sent)))
      (should (string-match-p "\\`### hello\nUser performed action \"submit\"" (car sent))))))

(ert-deftest a2ui-hosts-gptel-inline ()
  (let ((a2ui-tools-host-functions '(a2ui-vui-attach))
        (a2ui-vui-auto-show t)
        (a2ui-gptel-inline-surfaces t)
        (render (car (a2ui-gptel-tools))))
    (with-temp-buffer
      (setq-local gptel-mode t)
      (insert "### show a form\n")
      ;; While a response is in progress the surface waits for its end.
      (setq-local gptel--fsm-last (gptel-make-fsm :state 'TOOL :info (list :buffer (current-buffer))))
      (a2ui-hosts-test--gptel-call render a2ui-hosts-test--form)
      (should (equal a2ui-gptel--pending '("f")))
      (should-not (a2ui-vui--view (a2ui-tools-host-session (a2ui-gptel-host)) "f"))
      (insert "Here is the form.")
      (let ((end (point-max)))
        (insert "\n\n### ")
        (setf (gptel-fsm-state gptel--fsm-last) 'DONE)
        (run-hook-with-args 'gptel-post-response-functions 1 end))
      (should-not a2ui-gptel--pending)
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-match-p "Here is the form\\.\n┌─ f\nName: Ada *\n\\[Go]\n└─\n\n\n### \\'" text)))
      ;; gptel leaves the surface out of the prompt.
      (goto-char (point-min))
      (search-forward "Name:")
      (should (eq (get-text-property (point) 'gptel) 'ignore))
      ;; Not busy: a new surface shows at once, at the end.
      (a2ui-hosts-test--gptel-call render "{\"surfaceId\":\"g\",\"components\":[{\"id\":\"root\",\"component\":\"Text\",\"text\":\"later\"}]}")
      (should (a2ui-hosts-test--eventually
               (lambda () (string-match-p "┌─ g\nlater\n└─\n\\'"
                                          (buffer-substring-no-properties (point-min) (point-max)))))))))

(ert-deftest a2ui-hosts-gptel-inline-await ()
  ;; A model that waits never ends its response: the surface opens apart.
  (let* ((a2ui-tools-host-functions '(a2ui-vui-attach))
         (a2ui-vui-auto-show t)
         (a2ui-gptel-inline-surfaces t)
         (tools (a2ui-gptel-tools))
         (await (seq-find (lambda (tool) (equal (gptel-tool-name tool) "a2ui_await_action")) tools)))
    (with-temp-buffer
      (setq-local gptel-mode t)
      (setq-local gptel--fsm-last (gptel-make-fsm :state 'TOOL :info (list :buffer (current-buffer))))
      (a2ui-hosts-test--gptel-call (car tools) a2ui-hosts-test--form)
      (should (equal a2ui-gptel--pending '("f")))
      (save-window-excursion
        (a2ui-hosts-test--gptel-call await "{\"surfaceId\":\"f\"}"))
      (should-not a2ui-gptel--pending)
      (let ((buffer (car (a2ui-vui--view (a2ui-tools-host-session (a2ui-gptel-host)) "f"))))
        (should (buffer-live-p buffer))
        (kill-buffer buffer)))))

(ert-deftest a2ui-hosts-gptel-enable ()
  (let ((gptel-tools nil)
        (a2ui-tools-host-functions nil))
    (a2ui-gptel-enable)
    (a2ui-gptel-enable)
    (should (= 7 (length gptel-tools)))))

;;;; agent-shell

(ert-deftest a2ui-hosts-agent-shell-permissions-from-nothing ()
  (let ((agent-shell-permission-responder-function nil)
        (agent-shell-mcp-servers nil))
    (put 'a2ui-agent-shell--chain-responder 'installed nil)
    (a2ui-agent-shell-setup)
    (should (functionp agent-shell-permission-responder-function))))

(ert-deftest a2ui-hosts-agent-shell-permissions ()
  (let* ((agent-shell-permission-responder-function (lambda (_p) 'previous))
         (agent-shell-mcp-servers nil)
         (answered nil)
         (permission (lambda (title)
                       (list (cons :tool-call (list (cons :title title)))
                             (cons :options (list (list (cons :kind "allow_once") (cons :option-id "ok"))))
                             (cons :respond (lambda (id) (setq answered id)))))))
    (a2ui-agent-shell-setup)
    (a2ui-agent-shell-setup)
    (should (eq t (funcall agent-shell-permission-responder-function
                           (funcall permission "mcp__a2ui__render_a2ui"))))
    (should (equal answered "ok"))
    ;; Anything else goes to the responder that was there before.
    (setq answered nil)
    (should (eq 'previous (funcall agent-shell-permission-responder-function (funcall permission "Bash"))))
    (should-not answered)))

(ert-deftest a2ui-hosts-agent-shell ()
  (let ((agent-shell-mcp-servers '(((name . "other") (command . "x"))))
        (a2ui-tools-host-functions nil)
        (inserted nil) (queued nil) (busy nil))
    (a2ui-agent-shell-setup)
    (a2ui-agent-shell-setup)
    (should (equal (mapcar (lambda (s) (alist-get 'name s)) agent-shell-mcp-servers) '("a2ui" "other")))
    ;; A real buffer: temp buffers skip `kill-buffer-hook'.
    (with-current-buffer (generate-new-buffer "*agent-shell test*")
      (cl-letf (((symbol-function 'agent-shell-cwd) (lambda () "/tmp/project/"))
                ((symbol-function 'shell-maker-busy) (lambda () busy))
                ((symbol-function 'agent-shell-insert) (lambda (&rest args) (push args inserted)))
                ((symbol-function 'agent-shell--prompt-queue-enqueue) (lambda (&rest args) (push args queued))))
        ;; agent-shell calls the url function in the shell buffer.
        (let* ((url (funcall (alist-get 'url (car agent-shell-mcp-servers))))
               (host (gethash (car (last (split-string url "/"))) a2ui-mcp--hosts)))
          (should (string-match-p "\\`http://127\\.0\\.0\\.1:[0-9]+/mcp/[0-9a-f]+\\'" url))
          (should (equal url (a2ui-agent-shell-url)))
          (should (equal (a2ui-session-directory (a2ui-tools-host-session host)) "/tmp/project/"))
          (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
          (a2ui-hosts-test--press host "f" "go")
          (should (equal (plist-get (car inserted) :submit) t))
          (should (string-match-p "action \"submit\"" (plist-get (car inserted) :text)))
          (setq busy t)
          (a2ui-hosts-test--press host "f" "go")
          (should (string-match-p "action \"submit\"" (plist-get (car queued) :prompt)))
          (should (= 1 (length inserted)))
          (kill-buffer (current-buffer))
          (should-not (gethash (car (last (split-string url "/"))) a2ui-mcp--hosts)))))))

(ert-deftest a2ui-hosts-agent-shell-inline ()
  (let ((a2ui-tools-host-functions '(a2ui-vui-attach))
        (a2ui-vui-auto-show t)
        (a2ui-agent-shell-inline-surfaces t)
        (busy t) (on-turn nil))
    (with-current-buffer (generate-new-buffer "*agent-shell inline test*")
      (unwind-protect
          (cl-letf (((symbol-function 'agent-shell-cwd) (lambda () "/tmp/project/"))
                    ((symbol-function 'shell-maker-busy) (lambda () busy))
                    ((symbol-function 'agent-shell-subscribe-to)
                     (lambda (&rest args) (setq on-turn (plist-get args :on-event)))))
            ;; A transcript in read-only text, then the prompt.
            (let ((inhibit-read-only t))
              (insert (propertize "Agent> drew a form\n" 'read-only t))
              (let ((start (point)))
                (insert (propertize "Agent> " 'read-only t 'front-sticky '(read-only) 'rear-nonsticky t))
                (setq-local comint-last-prompt (cons (copy-marker start) (copy-marker (point) t)))))
            (let* ((url (a2ui-agent-shell-url))
                   (host (gethash (car (last (split-string url "/"))) a2ui-mcp--hosts)))
              (a2ui-hosts-test--call host "render_a2ui" a2ui-hosts-test--form)
              (should (equal a2ui-agent-shell--pending '("f")))
              (should on-turn)
              ;; The turn ends: the surface goes above the prompt.
              (setq busy nil)
              (funcall on-turn nil)
              (should (string-match-p "\\`Agent> drew a form\n\n┌─ f\nName: Ada *\n\\[Go]\n└─\n\nAgent> \\'"
                                      (buffer-substring-no-properties (point-min) (point-max))))
              (should (equal (buffer-substring-no-properties (car comint-last-prompt) (point-max)) "Agent> "))
              ;; It still works, and so does typing after the prompt.
              (vui-goto-key "name@")
              (should (widget-field-at (point)))
              (goto-char (point-max))
              (insert "next question")
              (should (string-suffix-p "Agent> next question" (buffer-string)))))
        (kill-buffer (current-buffer))))))

(provide 'a2ui-hosts-test)
;;; a2ui-hosts-test.el ends here
