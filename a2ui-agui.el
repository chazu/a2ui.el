;;; a2ui-agui.el --- AG-UI transport for A2UI surfaces -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; Maintainer: Chaz Straney <chaz.straney@gmail.com>
;; URL: https://github.com/chazu/a2ui.el
;; Keywords: tools, comm
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A client for AG-UI agents (https://docs.ag-ui.com) that feeds the
;; A2UI surfaces they produce into an `a2ui-core' session.  Each run is
;; a POST of a RunAgentInput answered by a Server-Sent Events stream,
;; read through a curl subprocess.  The event reducer keeps the thread's
;; messages and state, and picks A2UI out of three places:
;;
;; - calls to the frontend tool `render_a2ui', which this client
;;   declares in every run (args: surfaceId, components, data);
;; - ACTIVITY_SNAPSHOT / ACTIVITY_DELTA events of type `a2ui-surface',
;;   as the AG-UI A2UI middleware emits them;
;; - tool results whose content is {"a2ui_operations": [...]}.
;;
;; The client also declares update_a2ui, save_a2ui, list_a2ui and
;; recall_a2ui (and a2ui_catalog when no catalog goes in the context),
;; as `a2ui-tools' defines them.  It runs them itself against the
;; agent's session and puts each result straight into the history.
;;
;; A user action starts the next run.  By default it is written into
;; the history as a `log_a2ui_event' tool call and result, as the
;; middleware would; set `a2ui-agui-action-encoding' to
;; `forwarded-props' for agents behind that middleware.  Interrupts
;; are shown as surfaces: a form generated from the interrupt's
;; responseSchema, or Approve and Reject buttons without one.  While
;; they wait for answers they count as waiting (`a2ui-waiting').
;;
;; The agent's shared state (STATE_SNAPSHOT, STATE_DELTA) is mirrored
;; read-only at /agui/state in each of its surfaces, so Tables and
;; Charts bound there follow it live, and `a2ui-agui-show-state' shows
;; it in a surface of its own.
;;
;; This file depends only on `a2ui-core'; a renderer subscribes through
;; `a2ui-agui-session-functions'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'auth-source)
(require 'url-parse)
(require 'iso8601)
(require 'a2ui-core)
(require 'a2ui-tools)

(defgroup a2ui-agui nil
  "AG-UI transport for A2UI surfaces."
  :group 'a2ui
  :prefix "a2ui-agui-")

(defcustom a2ui-agui-agents nil
  "Agents to connect to, as (NAME . PLIST).
PLIST takes :url, the AG-UI endpoint, and optionally :headers, an
alist of (HEADER . VALUE) where VALUE is a string or a function
called with PLIST that returns one, such as
`a2ui-agui-auth-from-authinfo'.  :action-encoding overrides
`a2ui-agui-action-encoding' for this agent."
  :type '(alist :key-type string :value-type plist))

(defcustom a2ui-agui-curl-program "curl"
  "The curl executable used to talk to agents."
  :type 'string)

(defcustom a2ui-agui-action-encoding 'messages
  "How a user action reaches the agent.
`messages' appends a `log_a2ui_event' tool call and its result to
the history, which any agent can read.  `forwarded-props' sends
forwardedProps.a2uiAction, for agents behind the AG-UI A2UI
middleware, which turns it into those messages itself."
  :type '(choice (const messages) (const forwarded-props)))

(defcustom a2ui-agui-catalog-detail 'digest
  "How much of the catalog to put in each run's context.
The agent's model needs it to write valid components.  `digest' sends
a line per component (`a2ui-catalog-digest'), around 700 tokens for
the basic catalog; `schema' sends the JSON Schema, several times that,
as the AG-UI A2UI middleware expects; nil sends only the catalog ids."
  :type '(choice (const digest) (const schema) (const :tag "Ids only" nil)))

(defcustom a2ui-agui-default-catalog-id nil
  "Catalog id for surfaces created by `render_a2ui' calls without one.
nil means the session's most capable catalog, the Emacs catalog when
`a2ui-emacs' is loaded."
  :type '(choice (const :tag "Most capable" nil) string))

(defcustom a2ui-agui-render-retries 2
  "How many times in a row to send failed renders straight back.
When a `render_a2ui' call fails validation, or a tool of
`a2ui-agui-tools' fails, the errors are returned as its result at
once, so the agent can correct itself without the user having to act."
  :type 'natnum)

(defcustom a2ui-agui-tools '("update_a2ui" "save_a2ui" "list_a2ui" "recall_a2ui")
  "The `a2ui-tools' tools declared to agents beside `render_a2ui'.
They run in Emacs against the agent's session, and their results go
into the history at once.  The definitions are those other hosts get
from `a2ui-tools-specs'.  `a2ui_catalog' is declared as well when
`a2ui-agui-catalog-detail' is nil."
  :type '(set (const "update_a2ui") (const "save_a2ui")
              (const "list_a2ui") (const "recall_a2ui")))

(defcustom a2ui-agui-auto-show-state nil
  "Whether an agent's state viewer opens on its first state event.
See `a2ui-agui-show-state'."
  :type 'boolean)

(defcustom a2ui-agui-state-refresh-seconds 0.5
  "The least time between two rebuilds of an open state viewer.
State events in between are shown together when it is up."
  :type 'number)

(defvar a2ui-agui-session-functions nil
  "Abnormal hook run with each new agent's A2UI session.
A renderer adds itself here, e.g. `a2ui-vui-attach'.")

(defvar a2ui-agui-event-functions nil
  "Abnormal hook run with (AGENT DIRECTION OBJECT) for traffic.
DIRECTION is `out' for a RunAgentInput and `in' for an event.")

(defvar a2ui-agui-text-functions nil
  "Abnormal hook run with (AGENT ROLE TEXT) as messages stream in.
ROLE is \"assistant\" or \"user\" with a fragment of a message,
\"status\" with a line about the run, or \"end\" when a streamed
message ends.")

(defvar a2ui-agui-post-function #'a2ui-agui--curl-post
  "Function that sends a run: called with the agent and the JSON body.
It returns the process, or nil, and feeds the response to
`a2ui-agui-receive'.  Tests replace it.")

(defconst a2ui-agui-render-tool "render_a2ui"
  "Name of the frontend tool agents call to draw a surface.")

(defconst a2ui-agui-activity-type "a2ui-surface"
  "The AG-UI activity type that carries A2UI operations.")

(defconst a2ui-agui--interrupt-prefix "a2ui-agui-interrupt-"
  "Prefix of the ids of surfaces showing interrupts.")

(defconst a2ui-agui--reserved-prefix "a2ui-agui-"
  "Prefix of the surface ids the client keeps for itself.")

(defconst a2ui-agui--state-surface-id "a2ui-agui-state"
  "The id of the surface showing an agent's state.")

(defconst a2ui-agui--mirror-root "/agui"
  "The data path the client keeps in an agent's surfaces.")

(defconst a2ui-agui--mirror-path "/agui/state"
  "Where each surface of an agent holds a copy of the agent's state.")

(add-to-list 'a2ui-reserved-path-messages
             (list a2ui-agui--mirror-root
                   :agent "the client mirrors your shared AG-UI state at /agui/state; change it with STATE_SNAPSHOT or STATE_DELTA"
                   :input "Inputs can't bind under /agui, which mirrors the agent's state; bind a path of your own"
                   :user "/agui/state mirrors the agent's state and can't be edited"))

;;;; Agents

(cl-defstruct (a2ui-agui-agent (:constructor a2ui-agui--make) (:copier nil))
  "A connection to one AG-UI agent: a thread and its run state."
  name config thread-id session
  host                                  ; `a2ui-tools-host' over SESSION
  (messages nil)                        ; history, oldest first
  (state (make-hash-table :test 'equal))
  (tool-calls (make-hash-table :test 'equal)) ; id -> plist
  (activities (make-hash-table :test 'equal)) ; messageId -> content
  (applied (make-hash-table :test 'equal)) ; messageId -> operations applied
  interrupts                            ; pending interrupt objects
  resolutions                           ; interrupt id -> resume entry
  forms                                 ; interrupt id -> form field tree
  timers                                ; expiresAt timers of interrupts
  process run-id status
  (pending "")                          ; unparsed SSE text
  open-text open-tool                   ; ids of open *_CHUNK streams
  finished                              ; run ended with RUN_FINISHED/ERROR
  continue                              ; start another run on exit
  (retries 0)
  run-tools                             ; (NAME . FAILED) of local calls this run
  state-seen                            ; a state event has come
  state-built                           ; when the state viewer was last built
  state-timer                           ; pending rebuild of the state viewer
  surface-calls                         ; (SURFACE-ID . CALL-ID) of the latest render or update
  transcript)

(defvar a2ui-agui--session-agents (make-hash-table :test 'eq :weakness 'key)
  "Session -> the agent it belongs to.")

(defvar a2ui-agui-current-agent nil
  "The agent `a2ui-agui-send' talks to.")

(defun a2ui-agui--uuid ()
  "Return a random UUID string."
  (let ((hex (md5 (format "%s%s%s" (random) (float-time) (emacs-pid)))))
    (format "%s-%s-4%s-a%s-%s" (substring hex 0 8) (substring hex 8 12)
            (substring hex 13 16) (substring hex 17 20) (substring hex 20 32))))

(defun a2ui-agui-create (name config)
  "Return a new agent NAME configured by the plist CONFIG.
Its session is announced through `a2ui-agui-session-functions'."
  (let ((agent (a2ui-agui--make :name name :config config
                                :thread-id (a2ui-agui--uuid)
                                :status "idle")))
    ;; a2ui attaches the renderer to each new session and loads the
    ;; Emacs catalog.  a2ui requires this file, so load it here, not above.
    (require 'a2ui)
    (setf (a2ui-agui-agent-session agent)
          (a2ui-session-create
           :name name
           :send-action-fn (lambda (message metadata)
                             (a2ui-agui--outbound agent message metadata))
           ;; Closing an unanswered interrupt's surface cancels it.
           :on-change-fn (lambda (surface-id)
                           (a2ui-agui--interrupt-closed agent surface-id))))
    ;; The state mirror is the client's: see `a2ui-agui--mirror'.
    (setf (a2ui-session-reserved-paths (a2ui-agui-agent-session agent))
          (list a2ui-agui--mirror-root))
    (puthash (a2ui-agui-agent-session agent) agent a2ui-agui--session-agents)
    ;; The frontend tools of `a2ui-tools' run against the same session.
    (setf (a2ui-agui-agent-host agent)
          (a2ui-tools-host-create :name name :session (a2ui-agui-agent-session agent)))
    (run-hook-with-args 'a2ui-agui-session-functions (a2ui-agui-agent-session agent))
    agent))

(defun a2ui-agui--encoding (agent)
  "Return the action encoding AGENT uses."
  (or (plist-get (a2ui-agui-agent-config agent) :action-encoding)
      a2ui-agui-action-encoding))

(defun a2ui-agui-running-p (agent)
  "Return non-nil while AGENT has a run in progress."
  (process-live-p (a2ui-agui-agent-process agent)))

(defun a2ui-agui--status (agent status)
  "Set AGENT's STATUS string and refresh mode lines."
  (setf (a2ui-agui-agent-status agent) status)
  (force-mode-line-update t))

;;;; History

(defun a2ui-agui--message (agent id)
  "Return AGENT's history message ID, or nil."
  (seq-find (lambda (m) (equal (gethash "id" m) id)) (a2ui-agui-agent-messages agent)))

(defun a2ui-agui--add-message (agent message)
  "Append MESSAGE to AGENT's history and return it."
  (setf (a2ui-agui-agent-messages agent)
        (append (a2ui-agui-agent-messages agent) (list message)))
  message)

(defun a2ui-agui--text (agent role text)
  "Report TEXT from ROLE in AGENT's conversation."
  (run-hook-with-args 'a2ui-agui-text-functions agent role text))

(defun a2ui-agui--call (agent id)
  "Return the plist of AGENT's tool call ID."
  (gethash id (a2ui-agui-agent-tool-calls agent)))

(defun a2ui-agui--call-put (agent id prop value)
  "Set PROP of AGENT's tool call ID to VALUE."
  (puthash id (plist-put (a2ui-agui--call agent id) prop value)
           (a2ui-agui-agent-tool-calls agent)))

;;;; RunAgentInput

(defconst a2ui-agui--render-guide
  "Call render_a2ui to show the user UI in Emacs instead of asking in prose.  Args: surfaceId (reuse it to update that surface), components (flat array of {\"id\",\"component\":Type,...props}; one has id \"root\"; children are named by id; a Button's child is a Text id), data (initial data model; bind with {\"path\":\"/x\"}).  The result only confirms the render; a button press arrives later as a log_a2ui_event tool result with the action name and resolved context.  Your shared state is mirrored read-only at /agui/state in every surface: bind Tables and Charts there for live views; never write /agui."
  "How to use the render tool, sent as run context.")

(defconst a2ui-agui--tools-guide
  "update_a2ui changes part of a surface; save_a2ui, list_a2ui and recall_a2ui keep named UIs across conversations.  They run in Emacs and answer at once."
  "How to use the other frontend tools, added to the guide when declared.")

(defun a2ui-agui--render-tool ()
  "Return the `render_a2ui' frontend tool definition."
  (a2ui-obj
   "name" a2ui-agui-render-tool
   "description" "Render a dynamic A2UI v0.9 surface with structured parameters. Follow the A2UI render tool usage guide provided in context."
   "parameters"
   (a2ui-obj "type" "object"
             "properties"
             (a2ui-obj "surfaceId" (a2ui-obj "type" "string")
                       "components" (a2ui-obj "type" "array"
                                              "items" (a2ui-obj "type" "object")
                                              "description" "A2UI v0.9 component array (flat format). The root component must have id \"root\".")
                       "data" (a2ui-obj "type" "object"
                                        "description" "Initial data model for the surface. Written to the root path."))
             "required" ["surfaceId" "components"])))

(defun a2ui-agui--local-tools ()
  "Return the names of the tools this client runs itself, besides rendering."
  (append (seq-filter (lambda (name) (member name a2ui-agui-tools))
                      '("update_a2ui" "save_a2ui" "list_a2ui" "recall_a2ui"))
          (unless a2ui-agui-catalog-detail '("a2ui_catalog"))))

(defun a2ui-agui--tools (agent)
  "Return the frontend tools AGENT declares, as a vector of objects.
`render_a2ui' first, then the `a2ui-tools' definitions that other
hosts get, for `a2ui-agui--local-tools'."
  (vconcat
   (list (a2ui-agui--render-tool))
   (mapcar (lambda (spec)
             (a2ui-obj "name" (plist-get spec :name)
                       "description" (plist-get spec :description)
                       "parameters" (plist-get spec :parameters)))
           ;; In the order of `a2ui-agui--local-tools', a2ui_catalog last.
           (mapcan (lambda (name) (a2ui-tools-specs (a2ui-agui-agent-host agent) (list name)))
                   (a2ui-agui--local-tools)))))

(defun a2ui-agui--default-catalog-id (agent)
  "Return the catalog id `render_a2ui' calls of AGENT default to."
  (or a2ui-agui-default-catalog-id
      (a2ui-catalog-id (car (a2ui-session-top-catalogs (a2ui-agui-agent-session agent))))))

(defun a2ui-agui--context (agent)
  "Return the context entries AGENT sends: catalogs, guide, components.
Only catalogs no other one extends are described; the rest are
inside them.  See `a2ui-agui-catalog-detail'."
  (let* ((session (a2ui-agui-agent-session agent))
         (top (a2ui-session-top-catalogs session))
         (catalogs (append top (seq-difference (a2ui-session-catalog-list session) top))))
    (vconcat
     (list (a2ui-obj "description" "A2UI catalog capabilities: available catalog IDs and custom component definitions the client can render."
                     "value" (concat "Available A2UI catalog:\n"
                                     (mapconcat (lambda (c) (concat "- " (a2ui-catalog-id c)))
                                                catalogs "\n")))
           (a2ui-obj "description" "A2UI render tool usage guide — how to call render_a2ui with valid arguments."
                     "value" (if a2ui-agui-tools
                                 (concat a2ui-agui--render-guide "  " a2ui-agui--tools-guide)
                               a2ui-agui--render-guide)))
     (delq nil
           (mapcar (lambda (c)
                     (pcase a2ui-agui-catalog-detail
                       ('digest
                        (when-let* ((digest (a2ui-catalog-digest c)))
                          (a2ui-obj "description" "A2UI catalog digest — the components and functions you can use, one per line."
                                    "value" digest)))
                       ('schema
                        (when-let* ((schema (a2ui-catalog-schema c)))
                          (a2ui-obj "description" "A2UI Component Schema — available components for generating UI surfaces. Use these component names and properties when creating A2UI operations."
                                    "value" (a2ui-json-encode
                                             (a2ui-obj "catalogId" (a2ui-catalog-id c)
                                                       "components" (gethash "components" schema))))))))
                   top)))))

(defun a2ui-agui--outgoing-messages (agent)
  "Return AGENT's history as sent to the agent: activity messages dropped."
  (vconcat (seq-remove (lambda (m) (equal (gethash "role" m) "activity"))
                       (a2ui-agui-agent-messages agent))))

(defun a2ui-agui-run-input (agent &optional resume forwarded-props)
  "Return the RunAgentInput for AGENT's next run.
RESUME is a vector of resume entries; FORWARDED-PROPS an object."
  (let ((input (a2ui-obj "threadId" (a2ui-agui-agent-thread-id agent)
                         "runId" (a2ui-agui--uuid)
                         "protocolVersion" "1.0"
                         "state" (a2ui-agui-agent-state agent)
                         "messages" (a2ui-agui--outgoing-messages agent)
                         "tools" (a2ui-agui--tools agent)
                         "context" (a2ui-agui--context agent)
                         "forwardedProps" (let ((props (or forwarded-props (a2ui-obj))))
                                            (puthash "a2uiCatalogAvailable" t props)
                                            props))))
    (when resume (puthash "resume" resume input))
    input))

(defun a2ui-agui--answer-pending (agent)
  "Answer every unanswered frontend tool call in AGENT's history.
AG-UI requires each frontend tool call to be answered before the
thread continues.  A render is answered with its outcome; a call
that already has a result (a tool run in Emacs, whose answer a
MESSAGES_SNAPSHOT dropped) with that result."
  (maphash
   (lambda (id call)
     (when (and (plist-get call :ended)
                (not (plist-get call :answered))
                (or (plist-get call :result)
                    (equal (plist-get call :name) a2ui-agui-render-tool)))
       (let ((errors (plist-get call :errors)))
         (a2ui-agui--add-message
          agent (a2ui-obj "id" (a2ui-agui--uuid) "role" "tool" "toolCallId" id
                          "content" (or (plist-get call :result)
                                        (a2ui-json-encode
                                         (if errors
                                             (a2ui-obj "status" "failed"
                                                       "errors" (vconcat (reverse errors)))
                                           (a2ui-obj "status" "rendered"
                                                     "surfaceIds" (vconcat (plist-get call :surfaces))))))))
         (a2ui-agui--call-put agent id :answered t))))
   (a2ui-agui-agent-tool-calls agent)))

(cl-defun a2ui-agui-run (agent &key resume forwarded-props)
  "Start a run of AGENT, answering pending render calls first.
RESUME and FORWARDED-PROPS go into the RunAgentInput."
  (when (a2ui-agui-running-p agent)
    (user-error "Agent %s is still running; wait or `a2ui-agui-abort'"
                (a2ui-agui-agent-name agent)))
  (a2ui-agui--answer-pending agent)
  ;; A run that does not resume the pending interrupts ends them.
  (unless resume (a2ui-agui--drop-interrupts agent))
  (let ((input (a2ui-agui-run-input agent resume forwarded-props)))
    (setf (a2ui-agui-agent-run-id agent) (gethash "runId" input)
          (a2ui-agui-agent-pending agent) ""
          (a2ui-agui-agent-run-tools agent) nil
          (a2ui-agui-agent-finished agent) nil
          (a2ui-agui-agent-open-text agent) nil
          (a2ui-agui-agent-open-tool agent) nil)
    (a2ui-agui--status agent "running")
    (run-hook-with-args 'a2ui-agui-event-functions agent 'out input)
    (setf (a2ui-agui-agent-process agent)
          (funcall a2ui-agui-post-function agent (a2ui-json-encode input)))
    input))

(defun a2ui-agui-send-message (agent text &optional cancel-pending)
  "Send the user message TEXT to AGENT and start a run.
While AGENT has pending interrupts, AG-UI requires the run to resume
them: with CANCEL-PENDING, the unanswered ones are cancelled and the
answered ones keep their answers; without, this signals `user-error'."
  (when (a2ui-agui-running-p agent)
    (user-error "Agent %s is still running; wait or `a2ui-agui-abort'"
                (a2ui-agui-agent-name agent)))
  (let ((n (length (a2ui-agui--unanswered agent)))
        resume)
    (when (a2ui-agui-agent-interrupts agent)
      (unless cancel-pending
        (user-error "Agent %s has %d pending request(s); answer them first (M-x a2ui-goto-waiting)"
                    (a2ui-agui-agent-name agent) n))
      (setq resume (a2ui-agui--resume-entries agent))
      (a2ui-agui--drop-interrupts agent)
      (a2ui-agui--text agent "status" (format "[cancelled %d pending request(s)]" n)))
    ;; Pending calls are answered first: a tool result must follow the
    ;; assistant message that made the call.
    (a2ui-agui--answer-pending agent)
    (a2ui-agui--add-message agent (a2ui-obj "id" (a2ui-agui--uuid) "role" "user" "content" text))
    (a2ui-agui--text agent "user" text)
    (setf (a2ui-agui-agent-retries agent) 0)
    (a2ui-agui-run agent :resume resume)))

;;;; Outbound actions

(defalias 'a2ui-agui--action-text #'a2ui-tools-action-text)

(defun a2ui-agui--outbound (agent message metadata)
  "Handle MESSAGE, an outbound A2UI envelope, for AGENT.
METADATA is the transport metadata, holding the data model when the
surface asked for it."
  (cond
   ((gethash "error" message)
    (if (listp a2ui-tools--errors)
        ;; A tool of `a2ui-tools' is running and collects its errors.
        (push (a2ui-tools--error-text (gethash "error" message)) a2ui-tools--errors)
      (a2ui-agui--record-error agent (gethash "error" message))))
   ((gethash "action" message)
    (let ((action (gethash "action" message)))
      (if (string-prefix-p a2ui-agui--interrupt-prefix (gethash "surfaceId" action))
          (a2ui-agui--resolve-interrupt agent action)
        (a2ui-agui--send-action agent action metadata))))))

(defun a2ui-agui--send-action (agent action metadata)
  "Send ACTION, with METADATA, to AGENT as the start of a run.
Not while AGENT's interrupts wait for answers: that run would have to
resume them."
  (cond
   ((a2ui-agui-agent-interrupts agent)
    (message "a2ui: answer %s's pending request first (M-x a2ui-goto-waiting)"
             (a2ui-agui-agent-name agent)))
   ((a2ui-agui-running-p agent)
    (message "a2ui: %s is busy; try again when it finishes" (a2ui-agui-agent-name agent)))
   (t
    (let ((props (a2ui-obj)))
      (when-let* ((model (and metadata (gethash "a2uiClientDataModel" metadata))))
        (puthash "a2uiClientDataModel" model props))
      (a2ui-agui--answer-pending agent)
      (pcase (a2ui-agui--encoding agent)
        ('forwarded-props
         (puthash "a2uiAction" (a2ui-obj "userAction" action) props))
        (_
         (let ((id (a2ui-agui--uuid)))
           (a2ui-agui--add-message
            agent (a2ui-obj "id" (concat "a2ui-action-assistant-" id) "role" "assistant" "content" ""
                            "toolCalls" (vector (a2ui-obj "id" id "type" "function"
                                                          "function" (a2ui-obj "name" "log_a2ui_event"
                                                                               "arguments" (a2ui-json-encode action))))))
           (a2ui-agui--add-message
            agent (a2ui-obj "id" (concat "a2ui-action-result-" id) "role" "tool" "toolCallId" id
                            "content" (a2ui-agui--action-text action))))))
      (a2ui-agui--text agent "status" (format "[%s on %s]" (gethash "name" action)
                                              (gethash "surfaceId" action)))
      (setf (a2ui-agui-agent-retries agent) 0)
      (a2ui-agui-run agent :forwarded-props props)))))

(defvar a2ui-agui--current-call nil
  "The id of the `render_a2ui' call whose operations are being applied.")

(defun a2ui-agui--touched (agent surface-id call-id)
  "Note that AGENT's call CALL-ID rendered or updated SURFACE-ID."
  (when (stringp surface-id)
    (setf (alist-get surface-id (a2ui-agui-agent-surface-calls agent) nil nil #'equal) call-id)))

(defun a2ui-agui--record-error (agent error)
  "Note the A2UI ERROR object against AGENT's current render call.
An error that comes later, when no call is being applied (a Diagram
is drawn after its render), goes to the latest render_a2ui or
update_a2ui call that touched its surface, when that call is still
unanswered; if the run has finished, a follow-up run sends it."
  (let* ((text (format "[%s] %s: %s" (gethash "code" error)
                       (or (gethash "path" error) "") (gethash "message" error)))
         (late (null a2ui-agui--current-call))
         (id (or a2ui-agui--current-call
                 (alist-get (gethash "surfaceId" error) (a2ui-agui-agent-surface-calls agent)
                            nil nil #'equal)))
         (call (and id (a2ui-agui--call agent id))))
    (a2ui-agui--text agent "status" (format "[A2UI error: %s]" text))
    (when (and id (not (and late (plist-get call :answered))))
      (unless (and late (member text (plist-get call :errors)))
        (a2ui-agui--call-put agent id :errors (cons text (plist-get call :errors)))
        (when late (a2ui-agui--late-retry agent))))))

(defun a2ui-agui--late-retry (agent)
  "Send a late render error of AGENT back, if its run has finished.
A run still going sends it when it finishes, as for any failed
render; a finished one is followed by a new run at once, while
retries remain."
  (when (and (a2ui-agui-agent-finished agent)
             (not (a2ui-agui-agent-interrupts agent))
             (not (a2ui-agui-agent-continue agent))
             (not (equal (a2ui-agui-agent-status agent) "aborted"))
             (< (a2ui-agui-agent-retries agent) a2ui-agui-render-retries))
    (cl-incf (a2ui-agui-agent-retries agent))
    (a2ui-agui--text agent "status" "[sending errors back to the agent]")
    (if (a2ui-agui-running-p agent)
        ;; RUN_FINISHED came, but the stream has not closed yet.
        (setf (a2ui-agui-agent-continue agent) t)
      (a2ui-agui-run agent))))

;;;; Applying A2UI

(defun a2ui-agui--apply-operations (agent operations)
  "Apply the A2UI OPERATIONS, a sequence of messages, to AGENT's session.
A createSurface for a surface that exists is skipped: activity
snapshots and repeated renders resend it each time.  Return the ids
of the surfaces touched."
  (let ((session (a2ui-agui-agent-session agent)) touched)
    (seq-doseq (op operations)
      (when (hash-table-p op)
        (let ((create (gethash "createSurface" op)))
          (unless (and (hash-table-p create)
                       (a2ui-session-surface session (gethash "surfaceId" create)))
            (setq touched (append touched (a2ui-apply-message session op)))))))
    (delete-dups touched)))

(defun a2ui-agui--render-operations (agent args)
  "Return the A2UI operations that `render_a2ui' ARGS stand for in AGENT."
  (a2ui-tools-render-operations (a2ui-agui-agent-session agent) args
                                (a2ui-agui--default-catalog-id agent)))

(defun a2ui-agui--call-args (call)
  "Return the parsed arguments of CALL; empty arguments are {}."
  (a2ui-json-parse (let ((s (plist-get call :args)))
                     (if (string-empty-p s) "{}" s))))

(defun a2ui-agui--reserved-error (args)
  "Return the error result when ARGS name a reserved surface id, else nil."
  (let ((id (and (hash-table-p args) (gethash "surfaceId" args))))
    (when (and (stringp id) (string-prefix-p a2ui-agui--reserved-prefix id))
      (a2ui-tools--result "error" "error"
                          (format "Surface ids starting %s are reserved for the client"
                                  a2ui-agui--reserved-prefix)))))

(defun a2ui-agui--render (agent id)
  "Apply the finished `render_a2ui' call ID of AGENT."
  (let* ((call (a2ui-agui--call agent id))
         (a2ui-agui--current-call id))
    (condition-case err
        (let ((args (a2ui-agui--call-args call)))
          (if-let* ((refused (a2ui-agui--reserved-error args)))
              (progn (a2ui-agui--call-put agent id :result refused)
                     (a2ui-agui--text agent "status" (format "[render_a2ui refused: %s]"
                                                             (gethash "surfaceId" args))))
            (let ((surfaces (a2ui-agui--apply-operations
                             agent (a2ui-agui--render-operations agent args))))
              (a2ui-agui--call-put agent id :surfaces surfaces)
              (dolist (surface-id surfaces) (a2ui-agui--touched agent surface-id id))
              (a2ui-agui--text agent "status" (format "[surface %s]" (string-join surfaces ", "))))))
      ((a2ui-error json-error)
       (a2ui-agui--record-error
        agent (a2ui-obj "code" "INVALID_ARGUMENTS" "path" "/"
                        "message" (format "render_a2ui arguments: %s" (error-message-string err))))))))

(defun a2ui-agui--run-tool (agent id)
  "Run AGENT's finished call ID of an `a2ui-tools' tool, and answer it.
The tool runs in Emacs against AGENT's session, and its result is
appended to the history at once, after the assistant message that
made the call.  The result is kept, so that the call is answered
again if a MESSAGES_SNAPSHOT drops it."
  (let* ((call (a2ui-agui--call agent id))
         (name (plist-get call :name))
         (result
          (condition-case err
              (let ((args (a2ui-agui--call-args call)))
                (unless (hash-table-p args)
                  (signal 'a2ui-error (list "arguments must be an object")))
                (or (and (member name '("update_a2ui" "save_a2ui" "recall_a2ui"))
                         (a2ui-agui--reserved-error args))
                    (let (out)
                      (a2ui-tools-call (a2ui-agui-agent-host agent) name args
                                       (lambda (r) (setq out r)))
                      out)))
            ((a2ui-error json-error)
             (a2ui-tools--result "error" "error" (format "%s arguments: %s" name
                                                          (error-message-string err))))))
         (status (and (string-prefix-p "{" result)
                      (ignore-errors (gethash "status" (a2ui-json-parse result))))))
    (a2ui-agui--add-message agent (a2ui-obj "id" (a2ui-agui--uuid) "role" "tool"
                                            "toolCallId" id "content" result))
    (a2ui-agui--call-put agent id :result result)
    (a2ui-agui--call-put agent id :answered t)
    (when (equal name "update_a2ui")
      (a2ui-agui--touched agent (ignore-errors (gethash "surfaceId" (a2ui-agui--call-args call))) id))
    (push (cons name (and (member status '("invalid" "error")) t))
          (a2ui-agui-agent-run-tools agent))
    (a2ui-agui--text agent "status" (format "[%s: %s]" name (or status "done")))))

(defun a2ui-agui--operations-in (content)
  "Return the A2UI operations in tool result or activity CONTENT, or nil."
  (let ((obj (cond ((hash-table-p content) content)
                   ((and (stringp content) (string-match-p "a2ui_operations" content))
                    (ignore-errors (a2ui-json-parse content))))))
    (when (hash-table-p obj)
      (let ((ops (gethash "a2ui_operations" obj)))
        (and (vectorp ops) ops)))))

(defun a2ui-agui--activity (agent message-id content)
  "Show the a2ui-surface activity MESSAGE-ID of AGENT, now CONTENT.
Snapshots and deltas carry every operation so far; only those not
applied yet are, so a resent data update does not undo the user's
edits, and a long stream is not validated again and again."
  (puthash message-id content (a2ui-agui-agent-activities agent))
  (if-let* ((ops (a2ui-agui--operations-in content)))
      (let* ((done (gethash message-id (a2ui-agui-agent-applied agent)))
             (n (if (and (<= (length done) (length ops))
                         (cl-every #'a2ui-json-equal done ops))
                    (length done)
                  0)))
        (puthash message-id ops (a2ui-agui-agent-applied agent))
        (a2ui-agui--apply-operations agent (seq-drop ops n)))
    (pcase (and (hash-table-p content) (gethash "status" content))
      ("failed" (a2ui-agui--text agent "status"
                                 (format "[A2UI render failed: %s]"
                                         (a2ui-stringify (gethash "error" content)))))
      ("retrying" (a2ui-agui--text agent "status" "[A2UI render retrying]")))))

;;;; Interrupts

;; Each interrupt from a RUN_FINISHED gets a surface.  Without a
;; responseSchema it has Approve and Reject; with one, a form generated
;; from the schema (see `a2ui-agui--form-field').  Answers are kept
;; until every interrupt has one, then a single run resumes them all.

(defconst a2ui-agui--form-unsupported
  '("oneOf" "anyOf" "allOf" "not" "if" "then" "else" "$ref" "$defs"
    "prefixItems" "patternProperties")
  "Schema keywords whose subschema is answered as JSON text.")

(defconst a2ui-agui--form-max-depth 4
  "How deep sections nest in an interrupt form before JSON fields.")

(defconst a2ui-agui--form-max-fields 100
  "Fields in an interrupt form above which it is one JSON field.")

(defun a2ui-agui--has (object key)
  "Return non-nil when the JSON OBJECT has KEY, even with a null value."
  (not (eq (gethash key object 'absent) 'absent)))

(defun a2ui-agui--pointer-escape (segment)
  "Escape SEGMENT for a JSON Pointer (RFC 6901)."
  (string-replace "/" "~1" (string-replace "~" "~0" segment)))

(defun a2ui-agui--schema-type (schema)
  "Return (TYPE . NULLABLE) for SCHEMA's `type', or `bad'.
TYPE is nil when there is none; [T, \"null\"] is T, nullable."
  (let ((type (gethash "type" schema)))
    (cond ((null type) (cons nil nil))
          ((stringp type) (cons type nil))
          ((and (vectorp type) (= (length type) 1) (stringp (aref type 0)))
           (cons (aref type 0) nil))
          ((and (vectorp type) (= (length type) 2) (seq-contains-p type "null")
                (seq-every-p #'stringp type))
           (cons (seq-find (lambda (x) (not (equal x "null"))) type) t))
          (t 'bad))))

(defun a2ui-agui--scalar-p (value)
  "Return non-nil when the JSON VALUE is a string, number, boolean or null."
  (not (or (hash-table-p value) (vectorp value))))

(defun a2ui-agui--form-kind (schema type depth)
  "Return the kind of field for SCHEMA, of TYPE, at section DEPTH."
  (let ((enum (gethash "enum" schema))
        (items (gethash "items" schema)))
    (cond
     ((a2ui-agui--has schema "const") 'const)
     ((eq (gethash "readOnly" schema) t) 'readonly)
     ((seq-some (lambda (k) (a2ui-agui--has schema k)) a2ui-agui--form-unsupported) 'json)
     ((and (a2ui-agui--has schema "additionalProperties")
           (not (a2ui-agui--has schema "properties")))
      'json)
     ((eq type 'bad) 'json)
     ((and (vectorp enum) (> (length enum) 0) (seq-every-p #'a2ui-agui--scalar-p enum)
           (member (car type) '(nil "string" "number" "integer" "boolean")))
      'choice)
     (t
      (pcase (car type)
        ("boolean" 'boolean)
        ("string" (if (member (gethash "format" schema) '("date" "date-time" "time")) 'date 'text))
        ((or "number" "integer")
         (if (and (numberp (gethash "minimum" schema)) (numberp (gethash "maximum" schema)))
             'slider
           'number))
        ("array" (if (and (hash-table-p items) (vectorp (gethash "enum" items))
                          (seq-every-p #'a2ui-agui--scalar-p (gethash "enum" items)))
                     'multi
                   'json))
        ("object" (if (and (hash-table-p (gethash "properties" schema))
                           (<= depth a2ui-agui--form-max-depth))
                      'object
                    'json))
        (_ 'json))))))

(defun a2ui-agui--form-field (schema key segments required depth)
  "Return the field for SCHEMA, property KEY at SEGMENTS under /form.
REQUIRED says whether the parent requires it; DEPTH is how many
sections enclose it.  A field is a plist: :kind, :path, :id,
:name, :label, :required, :nullable, :schema, :type and, for an
object, :children."
  (let* ((s (if (hash-table-p schema) schema (a2ui-obj)))
         (type (a2ui-agui--schema-type s))
         (kind (if (hash-table-p schema) (a2ui-agui--form-kind s type depth) 'json))
         (pointer (concat "/form" (mapconcat (lambda (seg) (concat "/" (a2ui-agui--pointer-escape seg)))
                                             segments "")))
         (name (or (and (stringp (gethash "title" s)) (not (string-empty-p (gethash "title" s)))
                        (gethash "title" s))
                   key "Answer"))
         (field (list :kind kind :path pointer :id (concat "f" (substring pointer 5))
                      :name name
                      :label (concat name (if (eq kind 'json) " (JSON)" "") (if required " *" ""))
                      :required required
                      :nullable (and (consp type) (cdr type))
                      :type (and (consp type) (car type))
                      :schema s)))
    (when (eq kind 'object)
      (let ((req (append (gethash "required" s) nil)) children)
        (maphash (lambda (k v)
                   (push (a2ui-agui--form-field v k (append segments (list k))
                                                (and (member k req) t) (1+ depth))
                         children))
                 (gethash "properties" s))
        (setq field (plist-put field :children (nreverse children)))))
    field))

(defun a2ui-agui--form-count (field)
  "Return the number of input fields in FIELD."
  (if (eq (plist-get field :kind) 'object)
      (apply #'+ (mapcar #'a2ui-agui--form-count (plist-get field :children)))
    1))

(defun a2ui-agui--form (schema)
  "Return the root field of an interrupt form for the JSON SCHEMA.
A form with more than `a2ui-agui--form-max-fields' fields becomes a
single JSON field for the whole payload."
  (let ((root (a2ui-agui--form-field schema nil nil t 0)))
    (if (> (a2ui-agui--form-count root) a2ui-agui--form-max-fields)
        (a2ui-agui--form-field nil nil nil t 0)
      root)))

(defun a2ui-agui--form-initial (field)
  "Return the initial data model value of FIELD."
  (let* ((s (plist-get field :schema))
         (default (gethash "default" s 'absent))
         (given (not (eq default 'absent))))
    (pcase (plist-get field :kind)
      ('boolean (if (memq default '(t :false)) default :false))
      ('choice (if (and given default) (vector (a2ui-stringify default)) []))
      ('multi (if (vectorp default) (vconcat (mapcar #'a2ui-stringify default)) []))
      ((or 'text 'date) (if (stringp default) default ""))
      ('slider (if (numberp default) default (gethash "minimum" s)))
      ('number (if (numberp default) (a2ui-stringify default) ""))
      ('json (if given (a2ui-json-encode default) ""))
      ('object (let ((obj (a2ui-obj)))
                 (dolist (child (plist-get field :children) obj)
                   (unless (memq (plist-get child :kind) '(const readonly))
                     (puthash (car (last (a2ui-pointer-segments (plist-get child :path))))
                              (a2ui-agui--form-initial child) obj))))))))

(defun a2ui-agui--form-check (field condition message &optional optional)
  "Return a check of FIELD with CONDITION and MESSAGE.
OPTIONAL wraps CONDITION so that an empty field passes."
  (a2ui-obj "condition"
            (if optional
                (a2ui-obj "call" "or"
                          "args" (a2ui-obj "values"
                                           (vector (a2ui-obj "call" "not"
                                                             "args" (a2ui-obj "value" (a2ui-agui--form-required field)))
                                                   condition)))
              condition)
            "message" message))

(defun a2ui-agui--form-required (field)
  "Return the `required' call on FIELD's value."
  (a2ui-obj "call" "required" "args" (a2ui-obj "value" (a2ui-obj "path" (plist-get field :path)))))

(defun a2ui-agui--range-text (min max unit)
  "Describe the range MIN to MAX, either of which may be nil, with UNIT."
  (cond ((and min max) (format "%s to %s%s" (a2ui-stringify min) (a2ui-stringify max) unit))
        (min (format "at least %s%s" (a2ui-stringify min) unit))
        (t (format "at most %s%s" (a2ui-stringify max) unit))))

(defun a2ui-agui--form-checks (field &optional relaxed)
  "Return the Submit button's checks for FIELD and the fields in it.
RELAXED, inside an optional object, leaves out required checks, which
only apply when the object is filled in; Submit catches those."
  (let* ((s (plist-get field :schema))
         (kind (plist-get field :kind))
         (name (plist-get field :name))
         (value (a2ui-obj "path" (plist-get field :path)))
         (must (and (plist-get field :required) (not (plist-get field :nullable)) (not relaxed)))
         (opt (not must))
         checks)
    (cl-flet ((add (condition message) (push (a2ui-agui--form-check field condition message opt) checks)))
      (pcase kind
        ('object
         (dolist (child (plist-get field :children))
           (setq checks (append (reverse (a2ui-agui--form-checks
                                          child (or relaxed (not (plist-get field :required)))))
                                checks))))
        ((or 'text 'number 'date 'choice 'multi 'json)
         (when must
           (push (a2ui-obj "condition" (a2ui-agui--form-required field)
                           "message" (format "%s is required" name))
                 checks))
         (when (eq kind 'text)
           (let ((min (gethash "minLength" s)) (max (gethash "maxLength" s)))
             (when (or (numberp min) (numberp max))
               (add (a2ui-obj "call" "length" "args" (a2ui-obj "value" value "min" min "max" max))
                    (format "%s must be %s" name (a2ui-agui--range-text min max " characters")))))
           (when (stringp (gethash "pattern" s))
             (add (a2ui-obj "call" "regex" "args" (a2ui-obj "value" value "pattern" (gethash "pattern" s)))
                  (format "%s must match %s" name (gethash "pattern" s))))
           (when (equal (gethash "format" s) "email")
             (add (a2ui-obj "call" "email" "args" (a2ui-obj "value" value))
                  (format "%s must be an email address" name))))
         (when (eq kind 'number)
           (let ((min (gethash "minimum" s)) (max (gethash "maximum" s))
                 (args (a2ui-obj "value" value)))
             (when (numberp min) (puthash "min" min args))
             (when (numberp max) (puthash "max" max args))
             (add (a2ui-obj "call" "numeric" "args" args)
                  (concat name " must be a number"
                          (if (or (numberp min) (numberp max))
                              (concat " " (a2ui-agui--range-text (and (numberp min) min)
                                                                 (and (numberp max) max) ""))
                            "")))
             (when (equal (plist-get field :type) "integer")
               (add (a2ui-obj "call" "regex" "args" (a2ui-obj "value" value "pattern" "^-?[0-9]+$"))
                    (format "%s must be a whole number" name)))))
         (when (eq kind 'multi)
           (let ((min (gethash "minItems" s)) (max (gethash "maxItems" s)))
             (when (or (numberp min) (numberp max))
               (add (a2ui-obj "call" "length" "args" (a2ui-obj "value" value "min" min "max" max))
                    (concat "Choose " (a2ui-agui--range-text min max "")))))))))
    (nreverse checks)))

(defun a2ui-agui--options (values)
  "Return ChoicePicker options for the enum VALUES, stringified."
  (vconcat (mapcar (lambda (v) (let ((text (a2ui-stringify v)))
                                 (a2ui-obj "label" text "value" text)))
                   values)))

(defun a2ui-agui--form-components (field sections)
  "Return (IDS . COMPONENTS) showing FIELD.
IDS go in the parent Column.  SECTIONS non-nil means the catalog has
Section; otherwise an object is a titled Card."
  (let* ((id (plist-get field :id))
         (s (plist-get field :schema))
         (label (plist-get field :label))
         (value (a2ui-obj "path" (plist-get field :path)))
         (about (and (stringp (gethash "description" s))
                     (a2ui-obj "id" (concat id "#about") "component" "Text" "variant" "caption"
                               "text" (gethash "description" s))))
         (main
          (pcase (plist-get field :kind)
            ('boolean (list (a2ui-obj "id" id "component" "CheckBox" "label" label "value" value)))
            ('choice (list (a2ui-obj "id" id "component" "ChoicePicker" "label" label
                                     "variant" "mutuallyExclusive"
                                     "options" (a2ui-agui--options (gethash "enum" s))
                                     "value" value)))
            ('multi (list (a2ui-obj "id" id "component" "ChoicePicker" "label" label
                                    "variant" "multipleSelection"
                                    "options" (a2ui-agui--options (gethash "enum" (gethash "items" s)))
                                    "value" value)))
            ('date (let ((format (gethash "format" s)))
                     (list (a2ui-obj "id" id "component" "DateTimeInput" "label" label "value" value
                                     "enableDate" (a2ui-bool (not (equal format "time")))
                                     "enableTime" (a2ui-bool (not (equal format "date")))))))
            ('text (list (a2ui-obj "id" id "component" "TextField" "label" label "value" value
                                   "variant" (cond ((eq (gethash "writeOnly" s) t) "obscured")
                                                   ((and (numberp (gethash "maxLength" s))
                                                         (> (gethash "maxLength" s) 200))
                                                    "longText")
                                                   (t "shortText")))))
            ('slider (list (a2ui-obj "id" id "component" "Slider" "label" label "value" value
                                     "min" (gethash "minimum" s) "max" (gethash "maximum" s))))
            ('number (list (a2ui-obj "id" id "component" "TextField" "label" label "value" value
                                     "variant" "number")))
            ('json (list (a2ui-obj "id" id "component" "TextField" "label" label "value" value
                                   "variant" "longText")))
            ('readonly (list (a2ui-obj "id" id "component" "Text"
                                       "text" (format "**%s**: %s" (plist-get field :name)
                                                      (a2ui-stringify (gethash "default" s))))))
            ('const nil)
            ('object
             (let* ((col (concat id "#col"))
                    (title (concat id "#title"))
                    (parts (mapcar (lambda (c) (a2ui-agui--form-components c sections))
                                   (plist-get field :children)))
                    (ids (apply #'append (mapcar #'car parts)))
                    (inner (apply #'append (mapcar #'cdr parts))))
               (append
                (if sections
                    (list (a2ui-obj "id" id "component" "Section" "title" label "child" col)
                          (a2ui-obj "id" col "component" "Column" "children" (vconcat ids)))
                  (list (a2ui-obj "id" id "component" "Card" "child" col)
                        (a2ui-obj "id" col "component" "Column" "children" (vconcat (cons title ids)))
                        (a2ui-obj "id" title "component" "Text" "variant" "h4" "text" label)))
                inner))))))
    (if (null main)
        (cons nil nil)
      (cons (if about (list id (gethash "id" about)) (list id))
            (append main (and about (list about)))))))

;;;;; Building the payload

(defvar a2ui-agui--form-errors nil
  "Messages collected while an interrupt form's payload is built.")

(defun a2ui-agui--form-error (format-string &rest args)
  "Note a payload error, formatted from FORMAT-STRING and ARGS."
  (push (apply #'format format-string args) a2ui-agui--form-errors))

(defun a2ui-agui--form-empty (field)
  "Return what an empty FIELD contributes: null, omission or an error."
  (cond ((not (plist-get field :required)) 'omit)
        ((plist-get field :nullable) nil)
        (t (a2ui-agui--form-error "%s is required" (plist-get field :name)) 'omit)))

(defun a2ui-agui--check-string (field text)
  "Check TEXT against FIELD's string keywords."
  (let* ((s (plist-get field :schema))
         (name (plist-get field :name))
         (min (gethash "minLength" s)) (max (gethash "maxLength" s))
         (pattern (gethash "pattern" s)))
    (when (or (and (numberp min) (< (length text) min))
              (and (numberp max) (> (length text) max)))
      (a2ui-agui--form-error "%s must be %s" name
                             (a2ui-agui--range-text (and (numberp min) min) (and (numberp max) max)
                                                    " characters")))
    (when (and (stringp pattern)
               (not (ignore-errors (string-match-p (a2ui-js-regex-to-emacs pattern) text))))
      (a2ui-agui--form-error "%s must match %s" name pattern))
    (when (and (equal (gethash "format" s) "email")
               (not (string-match-p "\\`[^[:space:]@]+@[^[:space:]@]+\\.[^[:space:]@]+\\'" text)))
      (a2ui-agui--form-error "%s must be an email address" name))))

(defun a2ui-agui--check-number (field number)
  "Check NUMBER against FIELD's numeric keywords."
  (let* ((s (plist-get field :schema))
         (name (plist-get field :name))
         (num (lambda (k) (let ((v (gethash k s))) (and (numberp v) v))))
         (min (funcall num "minimum")) (max (funcall num "maximum"))
         (xmin (funcall num "exclusiveMinimum")) (xmax (funcall num "exclusiveMaximum"))
         (step (funcall num "multipleOf")))
    (when (or (and min (< number min)) (and max (> number max)))
      (a2ui-agui--form-error "%s must be %s" name (a2ui-agui--range-text min max "")))
    (when (and xmin (<= number xmin))
      (a2ui-agui--form-error "%s must be more than %s" name (a2ui-stringify xmin)))
    (when (and xmax (>= number xmax))
      (a2ui-agui--form-error "%s must be less than %s" name (a2ui-stringify xmax)))
    (when (and step (> step 0)
               (let ((q (/ (float number) step)))
                 (> (abs (- q (fround q))) 1e-9)))
      (a2ui-agui--form-error "%s must be a multiple of %s" name (a2ui-stringify step)))))

(defun a2ui-agui--enum-member (values text)
  "Return (MEMBER) for the member of VALUES whose string is TEXT, or nil."
  (seq-some (lambda (v) (and (equal (a2ui-stringify v) text) (list v))) values))

(defun a2ui-agui--form-blank-p (field value)
  "Return non-nil when VALUE, FIELD's payload, counts as not set."
  (or (eq value 'omit)
      (memq (plist-get field :kind) '(const readonly))
      (and (eq (plist-get field :kind) 'boolean) (eq value :false))
      (and (eq (plist-get field :kind) 'multi) (equal value []))
      (and (eq (plist-get field :kind) 'object) (hash-table-p value) (hash-table-empty-p value))))

(defun a2ui-agui--form-payload (field raw)
  "Return FIELD's payload from RAW, its value in the data model.
`omit' means the field is left out.  Problems are noted with
`a2ui-agui--form-error'."
  (let* ((s (plist-get field :schema))
         (name (plist-get field :name)))
    (pcase (plist-get field :kind)
      ('const (gethash "const" s))
      ('readonly (if (a2ui-agui--has s "default") (gethash "default" s) 'omit))
      ('boolean (a2ui-bool (a2ui-true-p raw)))
      ('choice
       (let ((text (and (vectorp raw) (> (length raw) 0) (aref raw 0))))
         (if (null text)
             (a2ui-agui--form-empty field)
           (if-let* ((member (a2ui-agui--enum-member (gethash "enum" s) text)))
               (car member)
             (a2ui-agui--form-error "%s must be one of %s" name
                                    (mapconcat #'a2ui-stringify (gethash "enum" s) ", "))
             'omit))))
      ('multi
       (let* ((values (gethash "enum" (gethash "items" s)))
              (chosen (append raw nil))
              (min (gethash "minItems" s)) (max (gethash "maxItems" s))
              (bad (seq-remove (lambda (text) (a2ui-agui--enum-member values text)) chosen))
              (result (vconcat (seq-filter (lambda (v) (member (a2ui-stringify v) chosen)) values))))
         (cond
          (bad (a2ui-agui--form-error "%s must be chosen from %s" name
                                      (mapconcat #'a2ui-stringify values ", "))
               'omit)
          ((= (length result) 0) (a2ui-agui--form-empty field))
          (t (when (or (and (numberp min) (< (length result) min))
                       (and (numberp max) (> (length result) max)))
               (a2ui-agui--form-error "Choose %s" (a2ui-agui--range-text (and (numberp min) min)
                                                                         (and (numberp max) max) "")))
             result))))
      ((or 'text 'date)
       (let ((text (a2ui-stringify raw)))
         (if (string-empty-p text)
             (a2ui-agui--form-empty field)
           (when (eq (plist-get field :kind) 'text) (a2ui-agui--check-string field text))
           text)))
      ('slider
       (let ((number (or (a2ui-number raw) (gethash "minimum" s))))
         (when (equal (plist-get field :type) "integer") (setq number (round number)))
         (a2ui-agui--check-number field number)
         number))
      ('number
       (let ((text (string-trim (a2ui-stringify raw))))
         (cond
          ((string-empty-p text) (a2ui-agui--form-empty field))
          ((not (a2ui-number text)) (a2ui-agui--form-error "%s must be a number" name) 'omit)
          ((and (equal (plist-get field :type) "integer")
                (not (string-match-p "\\`-?[0-9]+\\'" text)))
           (a2ui-agui--form-error "%s must be a whole number" name) 'omit)
          (t (let ((number (a2ui-number text)))
               (a2ui-agui--check-number field number)
               number)))))
      ('json
       (let ((text (string-trim (a2ui-stringify raw))))
         (if (string-empty-p text)
             (a2ui-agui--form-empty field)
           (condition-case nil
               (a2ui-json-parse text)
             (json-error (a2ui-agui--form-error "%s is not valid JSON" name) 'omit)))))
      ('object
       (let ((obj (a2ui-obj)) (blank t) (errors nil))
         (let ((a2ui-agui--form-errors nil))
           (dolist (child (plist-get field :children))
             (let* ((key (car (last (a2ui-pointer-segments (plist-get child :path)))))
                    (value (a2ui-agui--form-payload
                            child (and (hash-table-p raw) (gethash key raw)))))
               (unless (a2ui-agui--form-blank-p child value) (setq blank nil))
               (unless (eq value 'omit) (puthash key value obj))))
           (setq errors a2ui-agui--form-errors))
         (if (and blank (not (plist-get field :required)))
             'omit
           (setq a2ui-agui--form-errors (append errors a2ui-agui--form-errors))
           obj))))))

(defun a2ui-agui--form-submit (form surface)
  "Return (PAYLOAD . ERRORS) for the interrupt FORM shown on SURFACE.
ERRORS lists messages, oldest first; the payload counts only without."
  (let* ((a2ui-agui--form-errors nil)
         (payload (a2ui-agui--form-payload form (a2ui-get surface (plist-get form :path)))))
    (cons (if (eq payload 'omit) nil payload) (reverse a2ui-agui--form-errors))))

;;;;; Showing interrupts

(defun a2ui-agui--interrupt-surface-id (iid)
  "Return the id of the surface showing interrupt IID."
  (concat a2ui-agui--interrupt-prefix iid))

(defun a2ui-agui--interrupt-time (interrupt)
  "Return INTERRUPT's expiresAt as a Lisp time, or nil if it does not parse."
  (let ((text (gethash "expiresAt" interrupt)))
    (and (stringp text)
         (ignore-errors (encode-time (iso8601-parse text t))))))

(defun a2ui-agui--button (id label name variant iid)
  "Return a Button ID with LABEL sending event NAME about interrupt IID.
VARIANT is the button's style."
  (list (a2ui-obj "id" (concat id "-label") "component" "Text" "text" label)
        (a2ui-obj "id" id "component" "Button" "child" (concat id "-label")
                  "variant" variant
                  "action" (a2ui-obj "event" (a2ui-obj "name" name
                                                       "context" (a2ui-obj "interruptId" iid))))))

(defun a2ui-agui--interrupt-components (agent interrupt catalog)
  "Return (COMPONENTS . DATA) for AGENT's INTERRUPT surface in CATALOG.
DATA is the initial data model, or nil without a form."
  (let* ((iid (gethash "id" interrupt))
         (schema (gethash "responseSchema" interrupt))
         (message (gethash "message" interrupt))
         (reason (gethash "reason" interrupt)))
    (if (not (hash-table-p schema))
        (cons (append
               (list (a2ui-obj "id" "root" "component" "Column"
                               "children" ["title" "message" "buttons"])
                     (a2ui-obj "id" "title" "component" "Text" "variant" "h3"
                               "text" (format "%s asks you to confirm" (a2ui-agui-agent-name agent)))
                     (a2ui-obj "id" "message" "component" "Text"
                               "text" (or message (format "Reason: %s" reason)))
                     (a2ui-obj "id" "buttons" "component" "Row" "children" ["approve" "reject"]))
               (a2ui-agui--button "approve" "Approve" "approve" "primary" iid)
               (a2ui-agui--button "reject" "Reject" "reject" "default" iid))
              nil)
      (let* ((form (a2ui-agui--form schema))
             (specs (and catalog (a2ui-catalog-component-specs catalog)))
             (sections (and specs (gethash "Section" specs) t))
             (fields (if (eq (plist-get form :kind) 'object)
                         (let ((parts (mapcar (lambda (c) (a2ui-agui--form-components c sections))
                                              (plist-get form :children))))
                           (cons (apply #'append (mapcar #'car parts))
                                 (apply #'append (mapcar #'cdr parts))))
                       (a2ui-agui--form-components form sections)))
             (expires (a2ui-agui--interrupt-time interrupt))
             (header
              (delq nil
                    (list (a2ui-obj "id" "title" "component" "Text" "variant" "h3"
                                    "text" (or (and (stringp (gethash "title" schema)) (gethash "title" schema))
                                               (format "%s needs your input" (a2ui-agui-agent-name agent))))
                          (and (stringp message)
                               (a2ui-obj "id" "message" "component" "Text" "text" message))
                          (and (stringp reason)
                               (a2ui-obj "id" "reason" "component" "Text" "variant" "caption"
                                         "text" (format "Reason: %s" reason)))
                          (and expires
                               (a2ui-obj "id" "expires" "component" "Text" "variant" "caption"
                                         "text" (format-time-string "Answer by %H:%M" expires)))
                          (and (stringp (gethash "description" schema))
                               (a2ui-obj "id" "about" "component" "Text" "variant" "caption"
                                         "text" (gethash "description" schema))))))
             (submit (a2ui-agui--button "submit" "Submit" "submit" "primary" iid)))
        (puthash "checks" (vconcat (a2ui-agui--form-checks form)) (nth 1 submit))
        (setf (alist-get iid (a2ui-agui-agent-forms agent) nil nil #'equal) form)
        (cons (append
               (list (a2ui-obj "id" "root" "component" "Column"
                               "children" (vconcat (mapcar (lambda (c) (gethash "id" c)) header)
                                                   (car fields)
                                                   ["errors" "buttons"])))
               header
               (cdr fields)
               (list (a2ui-obj "id" "errors" "component" "Text" "tone" "error"
                               "text" (a2ui-obj "path" "/errors")
                               "visible" (a2ui-obj "path" "/hasErrors"))
                     (a2ui-obj "id" "buttons" "component" "Row" "children" ["submit" "cancel"]))
               submit
               (a2ui-agui--button "cancel" "Cancel" "cancel" "default" iid))
              (a2ui-obj "form" (a2ui-agui--form-initial form)
                        "errors" ""
                        "hasErrors" :false))))))

(defun a2ui-agui--show-interrupts (agent interrupts)
  "Show each of INTERRUPTS from AGENT as a surface.
An interrupt with a responseSchema gets a form; one without, Approve
and Reject buttons.  Each counts as waiting until it is answered."
  (a2ui-agui--drop-interrupts agent)
  (setf (a2ui-agui-agent-interrupts agent) (append interrupts nil))
  (let* ((session (a2ui-agui-agent-session agent))
         (catalog-id (a2ui-agui--default-catalog-id agent))
         (catalog (gethash catalog-id (a2ui-session-catalogs session))))
    (seq-doseq (interrupt interrupts)
      (let* ((iid (gethash "id" interrupt))
             (sid (a2ui-agui--interrupt-surface-id iid))
             (parts (a2ui-agui--interrupt-components agent interrupt catalog))
             (expires (a2ui-agui--interrupt-time interrupt)))
        (a2ui-agui--apply-operations
         agent
         (delq nil
               (list (a2ui-obj "version" "v0.9"
                               "createSurface" (a2ui-obj "surfaceId" sid "catalogId" catalog-id))
                     (and (cdr parts)
                          (a2ui-obj "version" "v0.9"
                                    "updateDataModel" (a2ui-obj "surfaceId" sid "path" "/" "value" (cdr parts))))
                     (a2ui-obj "version" "v0.9"
                               "updateComponents" (a2ui-obj "surfaceId" sid "components" (vconcat (car parts)))))))
        (when expires
          ;; A number is seconds from now for `run-at-time', and
          ;; `encode-time' can return a number, so pass the delay.
          (push (run-at-time (max 0 (float-time (time-subtract expires nil)))
                             nil #'a2ui-agui--expire agent iid)
                (a2ui-agui-agent-timers agent)))
        (a2ui-waiting-add (list 'agui agent iid) session sid))))
  (a2ui-agui--text agent "status" (format "[%d interrupt(s) waiting for you]" (length interrupts))))

(defun a2ui-agui--unanswered (agent)
  "Return AGENT's pending interrupts that have no answer yet."
  (seq-remove (lambda (i) (assoc (gethash "id" i) (a2ui-agui-agent-resolutions agent)))
              (a2ui-agui-agent-interrupts agent)))

(defun a2ui-agui--drop-interrupts (agent)
  "Forget AGENT's pending interrupts without answering them.
Their surfaces are deleted, their waits end and their timers stop."
  (let ((interrupts (a2ui-agui-agent-interrupts agent)))
    ;; Cleared first, so deleting the surfaces does not count as a cancel.
    (setf (a2ui-agui-agent-interrupts agent) nil
          (a2ui-agui-agent-resolutions agent) nil
          (a2ui-agui-agent-forms agent) nil)
    (mapc #'cancel-timer (a2ui-agui-agent-timers agent))
    (setf (a2ui-agui-agent-timers agent) nil)
    (dolist (i interrupts)
      (a2ui-waiting-remove (list 'agui agent (gethash "id" i)))
      (a2ui-delete-surface (a2ui-agui-agent-session agent)
                           (a2ui-agui--interrupt-surface-id (gethash "id" i))))))

(defun a2ui-agui--resume-entries (agent)
  "Return the resume array for AGENT's interrupts, in their order.
An interrupt without an answer is cancelled."
  (vconcat (mapcar (lambda (i)
                     (let ((iid (gethash "id" i)))
                       (or (cdr (assoc iid (a2ui-agui-agent-resolutions agent)))
                           (a2ui-obj "interruptId" iid "status" "cancelled"))))
                   (a2ui-agui-agent-interrupts agent))))

(defun a2ui-agui--answer (agent iid entry note)
  "Record ENTRY as the answer to AGENT's interrupt IID.
NOTE says how in the transcript.  The interrupt stops waiting and its
surface goes.  Once every interrupt has an answer, the run resumes."
  (when (and (seq-find (lambda (i) (equal (gethash "id" i) iid)) (a2ui-agui-agent-interrupts agent))
             (not (assoc iid (a2ui-agui-agent-resolutions agent))))
    (setf (alist-get iid (a2ui-agui-agent-resolutions agent) nil nil #'equal) entry)
    (a2ui-waiting-remove (list 'agui agent iid))
    (a2ui-delete-surface (a2ui-agui-agent-session agent) (a2ui-agui--interrupt-surface-id iid))
    (a2ui-agui--text agent "status" (format "[%s %s]" note iid))
    (unless (a2ui-agui--unanswered agent)
      (let ((resume (a2ui-agui--resume-entries agent)))
        (a2ui-agui--drop-interrupts agent)
        (a2ui-agui-run agent :resume resume)))))

(defun a2ui-agui--resolve-interrupt (agent action)
  "Handle the user's ACTION on an interrupt surface of AGENT.
Approve and Reject answer with {approved}; Submit with the form's
payload, once it is valid; Cancel with a cancellation."
  (let* ((iid (gethash "interruptId" (gethash "context" action)))
         (sid (a2ui-agui--interrupt-surface-id iid)))
    (pcase (gethash "name" action)
      ((and (or "approve" "reject") name)
       (let ((approved (equal name "approve")))
         (a2ui-agui--answer agent iid
                            (a2ui-obj "interruptId" iid "status" "resolved"
                                      "payload" (a2ui-obj "approved" (a2ui-bool approved)))
                            (if approved "approved" "rejected"))))
      ("cancel"
       (a2ui-agui--answer agent iid (a2ui-obj "interruptId" iid "status" "cancelled") "cancelled"))
      ("submit"
       (let ((form (cdr (assoc iid (a2ui-agui-agent-forms agent))))
             (surface (a2ui-session-surface (a2ui-agui-agent-session agent) sid)))
         (when (and form surface)
           (pcase-let ((`(,payload . ,errors) (a2ui-agui--form-submit form surface)))
             (if errors
                 (progn (a2ui-set surface "/errors" (string-join errors "\n"))
                        (a2ui-set surface "/hasErrors" t))
               (a2ui-agui--answer agent iid
                                  (a2ui-obj "interruptId" iid "status" "resolved" "payload" payload)
                                  "answered")))))))))

(defun a2ui-agui--interrupt-closed (agent surface-id)
  "Cancel AGENT's interrupt shown on SURFACE-ID if it was deleted unanswered."
  (when (and (string-prefix-p a2ui-agui--interrupt-prefix surface-id)
             (not (a2ui-session-surface (a2ui-agui-agent-session agent) surface-id)))
    (let ((iid (substring surface-id (length a2ui-agui--interrupt-prefix))))
      (a2ui-agui--answer agent iid (a2ui-obj "interruptId" iid "status" "cancelled") "cancelled"))))

(defun a2ui-agui--expire (agent iid)
  "Drop AGENT's pending interrupts if IID is still unanswered.
A resume past expiresAt is not allowed, nor a partial one."
  (when (seq-find (lambda (i) (equal (gethash "id" i) iid)) (a2ui-agui--unanswered agent))
    (a2ui-agui--drop-interrupts agent)
    (a2ui-agui--text agent "status" (format "[request %s expired]" iid))
    (a2ui-agui--status agent "idle")))

;;;; Shared state

;; The state is the agent's: STATE_SNAPSHOT replaces it and STATE_DELTA
;; patches it.  Each of the agent's surfaces but the client's own holds
;; a copy at /agui/state, which the session reserves, so neither the
;; agent's data updates nor the user can change it.

(defun a2ui-agui--mirrored-p (surface-id)
  "Return non-nil when SURFACE-ID holds a mirror of the state."
  (not (string-prefix-p a2ui-agui--reserved-prefix surface-id)))

(defun a2ui-agui--mirror (agent surface-ids)
  "Copy AGENT's state to /agui/state of SURFACE-IDS; return those written.
The client's own surfaces, the interrupts and the state viewer, are
left out.  Nothing is notified."
  (let ((session (a2ui-agui-agent-session agent))
        (state (a2ui-agui-agent-state agent))
        written)
    (dolist (id surface-ids)
      (when-let* ((surface (and (a2ui-agui--mirrored-p id) (a2ui-session-surface session id))))
        (a2ui-write-reserved surface a2ui-agui--mirror-path (a2ui-json-copy state))
        (push id written)))
    (nreverse written)))

(defun a2ui-agui--after-apply (session surface-ids)
  "Mirror the state into SURFACE-IDS of SESSION if an agent owns it.
Run from `a2ui-apply-functions', so a data update at / or a new
surface has the state before it is drawn."
  (when-let* ((agent (gethash session a2ui-agui--session-agents)))
    (a2ui-agui--mirror agent surface-ids)))

(add-hook 'a2ui-apply-functions #'a2ui-agui--after-apply)

(defun a2ui-agui--set-state (agent state)
  "Make STATE AGENT's state, mirror it, and show it in the viewer."
  (setf (a2ui-agui-agent-state agent) state)
  (let* ((session (a2ui-agui-agent-session agent))
         (written (a2ui-agui--mirror agent (a2ui-session-surface-ids session))))
    (a2ui-notify-path session written a2ui-agui--mirror-path))
  (if (and a2ui-agui-auto-show-state (not (a2ui-agui-agent-state-seen agent)))
      (progn (setf (a2ui-agui-agent-state-seen agent) t)
             (a2ui-agui-show-state agent))
    (setf (a2ui-agui-agent-state-seen agent) t)
    (a2ui-agui--state-refresh agent)))

;;;;; The state viewer

(defconst a2ui-agui-state-max-components 1000
  "The most components the state viewer has.")

(defconst a2ui-agui-state-max-rows 500
  "The most rows a table of the state viewer shows.")

(defconst a2ui-agui-state-max-columns 8
  "The most columns a table of the state viewer has.")

(defconst a2ui-agui-state-sample-rows 50
  "How many rows of a table give its columns.")

(defconst a2ui-agui-state-cell-chars 40
  "How long a nested value in a table cell is, as JSON.")

(defconst a2ui-agui-state-text-chars 200
  "How long a value shown as text is.")

(defvar a2ui-agui--clock #'float-time
  "Function returning the time now, in seconds; tests replace it.")

(defun a2ui-agui--schedule (seconds fn)
  "Call FN in SECONDS; return the timer."
  (run-at-time seconds nil fn))

(defun a2ui-agui--cut (text limit)
  "Return TEXT cut to LIMIT characters, the last one an ellipsis."
  (if (> (length text) limit)
      (concat (substring text 0 (1- limit)) "…")
    text))

(defun a2ui-agui--scalar-text (value)
  "Return the scalar VALUE as the state viewer shows it."
  (cond ((stringp value)
         (let ((lines (split-string value "\n")))
           (if (cdr lines)
               (format "%s (%d lines)" (a2ui-agui--cut (car lines) a2ui-agui-state-text-chars)
                       (length lines))
             (a2ui-agui--cut value a2ui-agui-state-text-chars))))
        (t (a2ui-json-encode value))))

(defun a2ui-agui--records-p (value)
  "Return non-nil when VALUE is a non-empty array of objects."
  (and (vectorp value) (> (length value) 0) (cl-every #'hash-table-p value)))

(defun a2ui-agui--numbers-p (value)
  "Return non-nil when VALUE is an array of 2 or more numbers."
  (and (vectorp value) (>= (length value) 2) (cl-every #'numberp value)))

(defun a2ui-agui--columns (rows)
  "Return the column keys of ROWS: the first rows' keys, in order seen."
  (let (keys)
    (cl-loop for row across rows for i below a2ui-agui-state-sample-rows
             do (maphash (lambda (k _) (unless (member k keys) (push k keys))) row))
    (seq-take (nreverse keys) a2ui-agui-state-max-columns)))

(defun a2ui-agui--display-rows (rows columns)
  "Return the first rows of ROWS with COLUMNS, nested values as short JSON."
  (vconcat
   (cl-loop for row across rows for i below a2ui-agui-state-max-rows
            collect (let ((out (a2ui-obj)))
                      (dolist (k columns out)
                        (let ((v (gethash k row)))
                          (puthash k (if (or (hash-table-p v) (vectorp v))
                                         (a2ui-agui--cut (a2ui-json-encode v) a2ui-agui-state-cell-chars)
                                       v)
                                   out)))))))

(cl-defstruct (a2ui-agui--box (:constructor a2ui-agui--box-make) (:copier nil))
  "A container of the state viewer whose children are being laid out."
  column                                ; the Column component
  children                              ; ids, newest first
  (pending 0)                           ; entries not laid out yet
  (dropped 0))                          ; entries left out for room

(defun a2ui-agui-state-view (title state emacs &optional time)
  "Return (COMPONENTS . DISPLAY) for a state viewer of STATE.
TITLE heads it, and TIME, by default now, is when it was updated.
EMACS non-nil means the Emacs catalog's Section, Table and Sparkline
may be used.  DISPLAY is the value the components read at /state.
Values are laid out breadth first, so when the viewer would pass
`a2ui-agui-state-max-components' it is the deepest parts that are
left out, each container saying how many keys it does not show."
  (let* ((components nil)
         (used 0)
         (display (a2ui-obj))
         (queue nil)
         (reserve 0)
         (boxes nil)
         (root (a2ui-obj "id" "root" "component" "Column"))
         (root-box (a2ui-agui--box-make :column root :children (list "updated" "title"))))
    (cl-labels
        ((emit (&rest pairs)
           (let ((c (apply #'a2ui-obj pairs)))
             (push c components)
             (cl-incf used)
             c))
         (text (id string &optional variant)
           (if variant
               (emit "id" id "component" "Text" "text" string "variant" variant)
             (emit "id" id "component" "Text" "text" string)))
         (show (pointer value)
           (setq display (a2ui-pointer-set display pointer value)))
         (open-box (column-id entries)
           (let ((box (a2ui-agui--box-make
                       :column (emit "id" column-id "component" "Column")
                       :pending (length entries))))
             (push box boxes)
             (when entries (cl-incf reserve))
             (dolist (e entries)
               (setq queue (nconc queue (list (append e (list box))))))
             box))
         (entries (pointer value depth)
           (let (out)
             (maphash (lambda (k v)
                        (push (list (concat pointer "/" (a2ui-agui--pointer-escape k)) k v depth) out))
                      value)
             (nreverse out)))
         (cost (value)
           (cond ((and (hash-table-p value) (> (hash-table-count value) 0)) (if emacs 2 3))
                 ((and emacs (a2ui-agui--records-p value))
                  (if (> (length value) a2ui-agui-state-max-rows) 4 2))
                 (t 1)))
         (lay-out (pointer key value depth box)
           (let ((id (concat "s" pointer))
                 (bold (format "**%s**" key)))
             (push id (a2ui-agui--box-children box))
             (cond
              ((and (hash-table-p value) (> (hash-table-count value) 0))
               (let ((heading (format "%s {%d}" key (hash-table-count value)))
                     (kids (entries pointer value (1+ depth))))
                 (if emacs
                     (let ((section (emit "id" id "component" "Section" "title" heading
                                          "child" (concat id "~keys"))))
                       (when (>= depth 2) (puthash "collapsed" t section))
                       (open-box (concat id "~keys") kids))
                   (emit "id" id "component" "Card" "child" (concat id "~keys"))
                   (let ((inner (open-box (concat id "~keys") kids)))
                     (setf (a2ui-agui--box-children inner) (list (concat id "~title")))
                     (text (concat id "~title") (format "**%s** {%d}" key (hash-table-count value)))))))
              ((hash-table-p value) (text id (concat bold ": {}")))
              ((and (vectorp value) (zerop (length value))) (text id (concat bold ": []")))
              ((and emacs (a2ui-agui--records-p value))
               (let* ((n (length value))
                      (columns (a2ui-agui--columns value))
                      (long (> n a2ui-agui-state-max-rows))
                      (section (emit "id" id "component" "Section"
                                     "title" (format "%s [%d]" key n)
                                     "child" (concat id (if long "~rows" "~table")))))
                 (when (>= depth 2) (puthash "collapsed" t section))
                 (emit "id" (concat id "~table") "component" "Table"
                       "rows" (a2ui-obj "path" (concat "/state" pointer))
                       "columns" (vconcat (mapcar (lambda (k) (a2ui-obj "label" k "key" k)) columns)))
                 (show pointer (a2ui-agui--display-rows value columns))
                 (when long
                   (emit "id" (concat id "~rows") "component" "Column"
                         "children" (vector (concat id "~table") (concat id "~note")))
                   (text (concat id "~note")
                         (format "Showing the first %d of %d rows." a2ui-agui-state-max-rows n)
                         "caption"))))
              ((and emacs (a2ui-agui--numbers-p value))
               (show pointer value)
               (emit "id" id "component" "Sparkline" "label" key
                     "values" (a2ui-obj "path" (concat "/state" pointer))
                     "text" (a2ui-json-encode (aref value (1- (length value))))))
              ((vectorp value)
               (text id (concat bold (if (a2ui-agui--records-p value) (format " [%d]" (length value)) "")
                                ": " (a2ui-agui--cut (a2ui-json-encode value)
                                                     a2ui-agui-state-text-chars))))
              (t (text id (concat bold ": " (a2ui-agui--scalar-text value))))))))
      (push root components)
      (setq used 1)
      (text "title" (format "%s state" title) "h3")
      (text "updated" (format-time-string "Updated %H:%M:%S" time) "caption")
      (push root-box boxes)
      (cond
       ((not (hash-table-p state))
        (setf (a2ui-agui--box-pending root-box) 1)
        (cl-incf reserve)
        (setq queue (list (list "" "state" state 1 root-box))))
       ((zerop (hash-table-count state))
        (push "empty" (a2ui-agui--box-children root-box))
        (text "empty" "The state is empty." "caption"))
       (t
        (let ((kids (entries "" state 1)))
          (setf (a2ui-agui--box-pending root-box) (length kids))
          (cl-incf reserve)
          (setq queue (mapcar (lambda (e) (append e (list root-box))) kids)))))
      ;; Breadth first, keeping room for a note in each box not done.
      (while queue
        (pcase-let* ((`(,pointer ,key ,value ,depth ,box) (car queue))
                     (opens (and (hash-table-p value) (> (hash-table-count value) 0)))
                     (after (+ reserve
                               (if (= (a2ui-agui--box-pending box) 1) -1 0)
                               (if opens 1 0))))
          (if (> (+ used (cost value) after) a2ui-agui-state-max-components)
              (progn
                (dolist (e queue) (cl-incf (a2ui-agui--box-dropped (nth 4 e))))
                (setq queue nil))
            (pop queue)
            (when (zerop (cl-decf (a2ui-agui--box-pending box)))
              (cl-decf reserve))
            (lay-out pointer key value depth box))))
      (dolist (box boxes)
        (let ((column (a2ui-agui--box-column box)))
          (when (> (a2ui-agui--box-dropped box) 0)
            (let ((id (concat (gethash "id" column) "~more")))
              (push id (a2ui-agui--box-children box))
              (text id (format "… (%d more keys; the state is too large to show in full)"
                               (a2ui-agui--box-dropped box))
                    "caption")))
          (puthash "children" (vconcat (reverse (a2ui-agui--box-children box))) column))))
    (cons (nreverse components) display)))

;;;;; Showing the viewer

(declare-function a2ui-show-surface "a2ui-vui" (session surface-id))

(defun a2ui-agui--state-build (agent)
  "Rebuild AGENT's state viewer from its state, if the viewer is open.
Like a render that replaces a surface, the old components are cleared
first."
  (setf (a2ui-agui-agent-state-built agent) (funcall a2ui-agui--clock))
  (let* ((session (a2ui-agui-agent-session agent))
         (sid a2ui-agui--state-surface-id)
         (surface (a2ui-session-surface session sid)))
    (when surface
      (let* ((specs (a2ui-catalog-component-specs (a2ui-surface-catalog surface)))
             (view (a2ui-agui-state-view (a2ui-agui-agent-name agent)
                                         (a2ui-agui-agent-state agent)
                                         (and specs (gethash "Section" specs) t))))
        (clrhash (a2ui-surface-components surface))
        (a2ui-agui--apply-operations
         agent
         (list (a2ui-obj "version" "v0.9"
                         "updateDataModel" (a2ui-obj "surfaceId" sid "path" "/"
                                                     "value" (a2ui-obj "state" (cdr view))))
               (a2ui-obj "version" "v0.9"
                         "updateComponents" (a2ui-obj "surfaceId" sid
                                                      "components" (vconcat (car view))))))))))

(defun a2ui-agui--state-refresh (agent)
  "Rebuild AGENT's open state viewer, at most once per refresh interval.
A rebuild due sooner waits on a timer for the rest of the interval,
and then shows the state as it is by then.  See
`a2ui-agui-state-refresh-seconds'."
  (when (and (a2ui-session-surface (a2ui-agui-agent-session agent) a2ui-agui--state-surface-id)
             (not (a2ui-agui-agent-state-timer agent)))
    (let* ((last (a2ui-agui-agent-state-built agent))
           (wait (if last
                     (- (+ last a2ui-agui-state-refresh-seconds) (funcall a2ui-agui--clock))
                   0)))
      (if (<= wait 0)
          (a2ui-agui--state-build agent)
        (setf (a2ui-agui-agent-state-timer agent)
              (a2ui-agui--schedule wait (lambda ()
                                          (setf (a2ui-agui-agent-state-timer agent) nil)
                                          (a2ui-agui--state-build agent))))))))

(defun a2ui-agui--state-buffer-killed ()
  "Delete the state viewer shown in the buffer being killed."
  (when-let* ((session (bound-and-true-p a2ui-vui-session)))
    (a2ui-delete-surface session a2ui-agui--state-surface-id)))

;; It stays when `a2ui-surface-toggle-renderer' changes the buffer's
;; major mode.
(put 'a2ui-agui--state-buffer-killed 'permanent-local-hook t)

;;;###autoload
(defun a2ui-agui-show-state (&optional agent)
  "Show the shared state of AGENT, by default the current agent.
The viewer is a read-only surface in the agent's session.  It follows
the state as it changes, and closing it deletes it."
  (interactive)
  (let* ((agent (or agent a2ui-agui-current-agent
                    (user-error "No AG-UI agent; connect with M-x a2ui-agui-connect")))
         (session (a2ui-agui-agent-session agent))
         (sid a2ui-agui--state-surface-id))
    (unless (a2ui-session-surface session sid)
      (a2ui-agui--apply-operations
       agent (list (a2ui-obj "version" "v0.9"
                             "createSurface" (a2ui-obj "surfaceId" sid
                                                       "catalogId" (a2ui-agui--default-catalog-id agent))))))
    (when-let* ((timer (a2ui-agui-agent-state-timer agent)))
      (when (timerp timer) (cancel-timer timer))
      (setf (a2ui-agui-agent-state-timer agent) nil))
    (a2ui-agui--state-build agent)
    (when (fboundp 'a2ui-show-surface)
      (with-current-buffer (a2ui-show-surface session sid)
        (add-hook 'kill-buffer-hook #'a2ui-agui--state-buffer-killed nil t)))
    agent))

;;;; Event reducer

(defun a2ui-agui--assistant (agent id)
  "Return AGENT's assistant message ID, creating it if needed."
  (or (a2ui-agui--message agent id)
      (a2ui-agui--add-message agent (a2ui-obj "id" id "role" "assistant"))))

(defun a2ui-agui--close-chunks (agent)
  "End AGENT's open TEXT_MESSAGE_CHUNK and TOOL_CALL_CHUNK streams."
  (when-let* ((id (a2ui-agui-agent-open-text agent)))
    (setf (a2ui-agui-agent-open-text agent) nil)
    (a2ui-agui--handle agent (a2ui-obj "type" "TEXT_MESSAGE_END" "messageId" id)))
  (when-let* ((id (a2ui-agui-agent-open-tool agent)))
    (setf (a2ui-agui-agent-open-tool agent) nil)
    (a2ui-agui--handle agent (a2ui-obj "type" "TOOL_CALL_END" "toolCallId" id))))

(defun a2ui-agui--handle-chunk (agent event)
  "Expand the *_CHUNK EVENT of AGENT into start, content and end events."
  (if (equal (gethash "type" event) "TEXT_MESSAGE_CHUNK")
      (let ((id (or (gethash "messageId" event) (a2ui-agui-agent-open-text agent))))
        (unless (equal id (a2ui-agui-agent-open-text agent))
          (a2ui-agui--close-chunks agent)
          (a2ui-agui--handle agent (a2ui-obj "type" "TEXT_MESSAGE_START" "messageId" id
                                             "role" (or (gethash "role" event) "assistant")))
          (setf (a2ui-agui-agent-open-text agent) id))
        (when (gethash "delta" event)
          (a2ui-agui--handle agent (a2ui-obj "type" "TEXT_MESSAGE_CONTENT" "messageId" id
                                             "delta" (gethash "delta" event)))))
    (let ((id (or (gethash "toolCallId" event) (a2ui-agui-agent-open-tool agent))))
      (unless (equal id (a2ui-agui-agent-open-tool agent))
        (a2ui-agui--close-chunks agent)
        (a2ui-agui--handle agent (a2ui-obj "type" "TOOL_CALL_START" "toolCallId" id
                                           "toolCallName" (gethash "toolCallName" event)
                                           "parentMessageId" (gethash "parentMessageId" event)))
        (setf (a2ui-agui-agent-open-tool agent) id))
      (when (gethash "delta" event)
        (a2ui-agui--handle agent (a2ui-obj "type" "TOOL_CALL_ARGS" "toolCallId" id
                                           "delta" (gethash "delta" event)))))))

(defconst a2ui-agui--chunk-neutral-events
  '("RAW" "ACTIVITY_SNAPSHOT" "ACTIVITY_DELTA" "REASONING_ENCRYPTED_VALUE"
    "TEXT_MESSAGE_CHUNK" "TOOL_CALL_CHUNK")
  "Events that do not close an open chunk stream.")

(defun a2ui-agui-handle-event (agent event)
  "Fold the AG-UI EVENT, a parsed object, into AGENT."
  (run-hook-with-args 'a2ui-agui-event-functions agent 'in event)
  (unless (member (gethash "type" event) a2ui-agui--chunk-neutral-events)
    (a2ui-agui--close-chunks agent))
  (a2ui-agui--handle agent event))

(defun a2ui-agui--handle (agent event)
  "Apply EVENT to AGENT, after chunk bookkeeping."
  (pcase (gethash "type" event)
    ("RUN_STARTED"
     (setf (a2ui-agui-agent-finished agent) nil)
     (a2ui-agui--status agent "running"))
    ("RUN_FINISHED" (a2ui-agui--run-finished agent event))
    ("RUN_ERROR"
     (setf (a2ui-agui-agent-finished agent) t)
     (a2ui-agui--status agent "error")
     (a2ui-agui--text agent "status" (format "[run failed: %s]" (gethash "message" event)))
     (message "a2ui: %s: %s" (a2ui-agui-agent-name agent) (gethash "message" event)))
    ("TEXT_MESSAGE_START"
     (let ((m (a2ui-agui--message agent (gethash "messageId" event))))
       (unless m
         (a2ui-agui--add-message agent (a2ui-obj "id" (gethash "messageId" event)
                                                 "role" (or (gethash "role" event) "assistant")
                                                 "content" "")))))
    ("TEXT_MESSAGE_CONTENT"
     (let ((m (a2ui-agui--assistant agent (gethash "messageId" event)))
           (delta (or (gethash "delta" event) "")))
       (puthash "content" (concat (or (gethash "content" m) "") delta) m)
       (a2ui-agui--text agent (or (gethash "role" m) "assistant") delta)))
    ("TEXT_MESSAGE_END"
     (a2ui-agui--text agent "end" ""))
    ((or "TEXT_MESSAGE_CHUNK" "TOOL_CALL_CHUNK") (a2ui-agui--handle-chunk agent event))
    ("TOOL_CALL_START"
     (let* ((id (gethash "toolCallId" event))
            (parent (or (gethash "parentMessageId" event) (concat "msg-" id)))
            (call (a2ui-obj "id" id "type" "function"
                            "function" (a2ui-obj "name" (gethash "toolCallName" event)
                                                 "arguments" "")))
            (m (a2ui-agui--assistant agent parent)))
       (puthash "toolCalls" (vconcat (gethash "toolCalls" m) (vector call)) m)
       (puthash id (list :name (gethash "toolCallName" event) :args "" :object call)
                (a2ui-agui-agent-tool-calls agent))))
    ("TOOL_CALL_ARGS"
     (let ((id (gethash "toolCallId" event)))
       (when (a2ui-agui--call agent id)
         (a2ui-agui--call-put agent id :args (concat (plist-get (a2ui-agui--call agent id) :args)
                                                     (or (gethash "delta" event) ""))))))
    ("TOOL_CALL_END"
     (when-let* ((id (gethash "toolCallId" event))
                 (call (a2ui-agui--call agent id)))
       (puthash "arguments" (plist-get call :args) (gethash "function" (plist-get call :object)))
       (a2ui-agui--call-put agent id :ended t)
       (cond ((equal (plist-get call :name) a2ui-agui-render-tool)
              (a2ui-agui--render agent id))
             ((member (plist-get call :name) (a2ui-agui--local-tools))
              (a2ui-agui--run-tool agent id)))))
    ("TOOL_CALL_RESULT"
     (let ((id (gethash "toolCallId" event))
           (content (gethash "content" event)))
       (a2ui-agui--add-message agent (a2ui-obj "id" (or (gethash "messageId" event) (a2ui-agui--uuid))
                                               "role" "tool" "toolCallId" id "content" content))
       (when (a2ui-agui--call agent id)
         (a2ui-agui--call-put agent id :answered t))
       (when-let* ((ops (a2ui-agui--operations-in content)))
         (a2ui-agui--apply-operations agent ops))))
    ("STATE_SNAPSHOT"
     (a2ui-agui--set-state agent (or (gethash "snapshot" event) (a2ui-obj))))
    ("STATE_DELTA"
     (a2ui-agui--set-state
      agent (a2ui-agui-json-patch (a2ui-agui-agent-state agent) (gethash "delta" event))))
    ("MESSAGES_SNAPSHOT"
     (setf (a2ui-agui-agent-messages agent)
           (seq-remove (lambda (m) (equal (gethash "role" m) "activity"))
                       (append (gethash "messages" event) nil)))
     ;; Calls the snapshot answers are answered.  A call run in Emacs
     ;; whose answer the snapshot dropped is answered again before the
     ;; next run, unless the snapshot dropped the call too.
     (let (answered made)
       (dolist (m (a2ui-agui-agent-messages agent))
         (if (equal (gethash "role" m) "tool")
             (push (gethash "toolCallId" m) answered)
           (seq-doseq (c (or (gethash "toolCalls" m) []))
             (when (hash-table-p c) (push (gethash "id" c) made)))))
       (maphash (lambda (id call)
                  (cond ((member id answered) (a2ui-agui--call-put agent id :answered t))
                        ((and (plist-get call :result) (member id made))
                         (a2ui-agui--call-put agent id :answered nil))))
                (a2ui-agui-agent-tool-calls agent))))
    ("ACTIVITY_SNAPSHOT"
     (when (equal (gethash "activityType" event) a2ui-agui-activity-type)
       (let* ((id (gethash "messageId" event))
              (old (gethash id (a2ui-agui-agent-activities agent)))
              (content (gethash "content" event)))
         (when (and (eq (gethash "replace" event) :false) (hash-table-p old) (hash-table-p content))
           (maphash (lambda (k v) (puthash k v old)) content)
           (setq content old))
         (a2ui-agui--activity agent id content))))
    ("ACTIVITY_DELTA"
     (when (equal (gethash "activityType" event) a2ui-agui-activity-type)
       (let ((id (gethash "messageId" event)))
         (a2ui-agui--activity agent id
                              (a2ui-agui-json-patch (or (gethash id (a2ui-agui-agent-activities agent))
                                                        (a2ui-obj))
                                                    (gethash "patch" event))))))
    (_ nil)))

(defun a2ui-agui--run-finished (agent event)
  "Handle RUN_FINISHED EVENT for AGENT: interrupts and render retries."
  (setf (a2ui-agui-agent-finished agent) t)
  (a2ui-agui--status agent "idle")
  (let ((outcome (gethash "outcome" event)))
    (if (and (hash-table-p outcome) (equal (gethash "type" outcome) "interrupt"))
        (progn (a2ui-agui--status agent "interrupted")
               (a2ui-agui--show-interrupts agent (gethash "interrupts" outcome)))
      ;; A render or tool call that failed goes straight back, and so
      ;; does a list_a2ui, which the model asked for to go on.
      (let ((tools (a2ui-agui-agent-run-tools agent))
            failed)
        (maphash (lambda (_id call)
                   (when (and (or (plist-get call :errors) (plist-get call :result))
                              (not (plist-get call :answered)))
                     (setq failed t)))
                 (a2ui-agui-agent-tool-calls agent))
        (when (rassq t tools) (setq failed t))
        (cond
         ((assoc "list_a2ui" tools)
          (a2ui-agui--text agent "status" "[sending the saved UIs to the agent]")
          (setf (a2ui-agui-agent-continue agent) t))
         ((and failed (< (a2ui-agui-agent-retries agent) a2ui-agui-render-retries))
          (cl-incf (a2ui-agui-agent-retries agent))
          (a2ui-agui--text agent "status" "[sending errors back to the agent]")
          (setf (a2ui-agui-agent-continue agent) t)))))))

;;;; Streaming

(defun a2ui-agui-sse-parse (pending chunk)
  "Split the SSE text PENDING plus CHUNK into complete events.
Return (EVENTS . REST): EVENTS lists the data strings of complete
events in order, and REST is the unfinished tail to pass as PENDING
next time.  Comments and fields other than `data' are ignored; an
event's `data' lines are joined with newlines."
  (let* ((text (concat pending (string-replace "\r" "" chunk)))
         ;; PENDING holds no blank line: search only where CHUNK joins
         ;; it, so a large event arriving in many chunks is scanned once
         (from (max 0 (1- (length pending))))
         (start 0) end events)
    (while (setq end (string-search "\n\n" text from))
      (let (data)
        (dolist (line (split-string (substring text start end) "\n"))
          (when (string-prefix-p "data:" line)
            (push (string-remove-prefix " " (substring line 5)) data)))
        (when data
          (push (string-join (nreverse data) "\n") events)))
      (setq start (+ end 2) from start))
    (cons (nreverse events) (substring text start))))

(defun a2ui-agui-receive (agent chunk)
  "Feed CHUNK of AGENT's response stream through the event reducer."
  (pcase-let ((`(,events . ,rest) (a2ui-agui-sse-parse (a2ui-agui-agent-pending agent) chunk)))
    (setf (a2ui-agui-agent-pending agent) rest)
    (dolist (data events)
      (condition-case err
          (a2ui-agui-handle-event agent (a2ui-json-parse data))
        (error (message "a2ui: bad AG-UI event from %s: %s"
                        (a2ui-agui-agent-name agent) (error-message-string err)))))))

(defun a2ui-agui--run-ended (agent exit-code error-text)
  "Finish AGENT's run after its stream closed with EXIT-CODE.
ERROR-TEXT is what curl or the server said on failure."
  (setf (a2ui-agui-agent-process agent) nil)
  (cond
   ((equal (a2ui-agui-agent-status agent) "aborted"))
   ((not (zerop exit-code))
    (a2ui-agui--status agent "error")
    (let ((text (string-trim (concat error-text "\n" (a2ui-agui-agent-pending agent)))))
      (a2ui-agui--text agent "status" (format "[request failed: %s]" text))
      (message "a2ui: %s: request failed: %s" (a2ui-agui-agent-name agent) text)))
   ((not (a2ui-agui-agent-finished agent))
    (a2ui-agui--status agent "error")
    (a2ui-agui--text agent "status" "[stream ended before the run finished]"))
   ((a2ui-agui-agent-continue agent)
    (setf (a2ui-agui-agent-continue agent) nil)
    (a2ui-agui-run agent))))

(defun a2ui-agui--curl-config (url headers)
  "Return a curl config for URL and the alist HEADERS, read from stdin.
Keeping headers off the command line keeps tokens out of `ps'."
  (let ((q (lambda (s)
             ;; A line break would end the option and start another
             (when (string-match-p "[\r\n]" s)
               (error "A URL or header holds a line break"))
             (concat "\"" (replace-regexp-in-string "[\"\\]" "\\\\\\&" s) "\""))))
    (concat (format "url = %s\n" (funcall q url))
            (mapconcat (lambda (h) (format "header = %s\n" (funcall q (format "%s: %s" (car h) (cdr h)))))
                       headers ""))))

(defun a2ui-agui--headers (config)
  "Return the request headers for agent CONFIG, values resolved."
  (append '(("Content-Type" . "application/json")
            ("Accept" . "text/event-stream"))
          (mapcar (lambda (h)
                    (cons (car h) (if (functionp (cdr h)) (funcall (cdr h) config) (cdr h))))
                  (plist-get config :headers))))

(defun a2ui-agui--curl-post (agent body)
  "POST BODY to AGENT's endpoint with curl; return the process."
  (let* ((config (a2ui-agui-agent-config agent))
         (file (make-temp-file "a2ui-agui-" nil ".json" body))
         (stderr (generate-new-buffer " *a2ui-agui-stderr*"))
         (proc (make-process
                :name (format "a2ui-agui-%s" (a2ui-agui-agent-name agent))
                :command (list a2ui-agui-curl-program "--silent" "--show-error" "--no-buffer"
                               "--fail-with-body" "--connect-timeout" "10"
                               "--data-binary" (concat "@" file) "--config" "-")
                :coding 'utf-8-unix
                :connection-type 'pipe
                :noquery t
                :stderr stderr
                :filter (lambda (_proc chunk) (a2ui-agui-receive agent chunk))
                :sentinel
                (lambda (proc _event)
                  (unless (process-live-p proc)
                    (ignore-errors (delete-file file))
                    (let ((text (if (buffer-live-p stderr)
                                    (with-current-buffer stderr (buffer-string))
                                  "")))
                      (when (buffer-live-p stderr) (kill-buffer stderr))
                      (a2ui-agui--run-ended agent (process-exit-status proc) text)))))))
    (process-send-string proc (a2ui-agui--curl-config (plist-get config :url)
                                                      (a2ui-agui--headers config)))
    (process-send-eof proc)
    proc))

;;;; JSON Patch

(defun a2ui-agui--patch-parent (doc segments)
  "Return the node in DOC holding the target of SEGMENTS."
  (let ((node doc))
    (dolist (seg (butlast segments) node)
      (setq node (cond ((hash-table-p node) (gethash seg node))
                       ((vectorp node) (aref node (string-to-number seg)))
                       (t (signal 'a2ui-error (list (format "No container at %s" seg)))))))))

(defun a2ui-agui--patch-put (doc segments value)
  "Return DOC with the node at SEGMENTS replaced by VALUE."
  (if (null segments)
      value
    (let ((parent (a2ui-agui--patch-parent doc segments))
          (key (car (last segments))))
      (if (hash-table-p parent)
          (puthash key value parent)
        (aset parent (string-to-number key) value))
      doc)))

(defun a2ui-agui--patch-add (doc segments value)
  "Return DOC with VALUE added at SEGMENTS, inserting into arrays."
  (let ((parent (and segments (a2ui-agui--patch-parent doc segments)))
        (key (car (last segments))))
    (if (vectorp parent)
        (let ((i (if (equal key "-") (length parent) (string-to-number key))))
          (a2ui-agui--patch-put doc (butlast segments)
                                (vconcat (seq-subseq parent 0 i) (vector value)
                                         (seq-subseq parent i))))
      (a2ui-agui--patch-put doc segments value))))

(defun a2ui-agui--patch-remove (doc segments)
  "Return DOC with the node at SEGMENTS removed, closing array gaps."
  (let ((parent (a2ui-agui--patch-parent doc segments))
        (key (car (last segments))))
    (if (hash-table-p parent)
        (progn (remhash key parent) doc)
      (let ((i (string-to-number key)))
        (a2ui-agui--patch-put doc (butlast segments)
                              (vconcat (seq-subseq parent 0 i) (seq-subseq parent (1+ i))))))))

(defalias 'a2ui-agui--json-equal #'a2ui-json-equal)
(defalias 'a2ui-agui--json-copy #'a2ui-json-copy)

(defun a2ui-agui-json-patch (doc patch)
  "Apply the RFC 6902 JSON PATCH, a vector of operations, to DOC.
Return the new document.  DOC is left as it was, also when an
operation fails: a patch applies whole or not at all."
  (setq doc (a2ui-json-copy doc))
  (seq-doseq (op patch)
    (let ((path (a2ui-pointer-segments (gethash "path" op)))
          (from (gethash "from" op)))
      (pcase (gethash "op" op)
        ("add" (setq doc (a2ui-agui--patch-add doc path (gethash "value" op))))
        ("remove" (setq doc (a2ui-agui--patch-remove doc path)))
        ("replace" (setq doc (a2ui-agui--patch-put doc path (gethash "value" op))))
        ("move" (let ((value (a2ui-pointer-get doc from)))
                  (setq doc (a2ui-agui--patch-add
                             (a2ui-agui--patch-remove doc (a2ui-pointer-segments from))
                             path value))))
        ("copy" (setq doc (a2ui-agui--patch-add
                           doc path (a2ui-json-parse (a2ui-json-encode (a2ui-pointer-get doc from))))))
        ("test" (unless (a2ui-json-equal (a2ui-pointer-get doc (gethash "path" op))
                                               (gethash "value" op))
                  (signal 'a2ui-error (list (format "JSON Patch test failed at %s"
                                                    (gethash "path" op))))))
        (other (signal 'a2ui-error (list (format "Unknown JSON Patch op %s" other)))))))
  doc)

;;;; Authentication

(defun a2ui-agui-auth-from-authinfo (config)
  "Return a bearer Authorization value for agent CONFIG from auth-source.
The secret is looked up by the host of CONFIG's :url."
  (let* ((host (url-host (url-generic-parse-url (plist-get config :url))))
         (secret (auth-source-pick-first-password :host host)))
    (unless secret
      (user-error "No auth-source entry for host %s" host))
    (concat "Bearer " secret)))

;;;; Transcript

(defface a2ui-agui-user '((t :inherit bold))
  "Face for the user's messages in an agent transcript." :group 'a2ui-agui)
(defface a2ui-agui-status '((t :inherit shadow))
  "Face for status lines in an agent transcript." :group 'a2ui-agui)

(defvar-local a2ui-agui--transcript-agent nil
  "The agent whose conversation this buffer shows.")

(define-derived-mode a2ui-agui-transcript-mode special-mode "A2UI-Agent"
  "Major mode for the transcript of a conversation with an AG-UI agent."
  (setq-local mode-line-process
              '(:eval (when a2ui-agui--transcript-agent
                        (format " [%s]" (a2ui-agui-agent-status a2ui-agui--transcript-agent)))))
  (visual-line-mode 1))

(defun a2ui-agui-transcript (agent)
  "Return AGENT's transcript buffer, creating it if needed."
  (let ((buffer (a2ui-agui-agent-transcript agent)))
    (unless (buffer-live-p buffer)
      (setq buffer (get-buffer-create (format "*a2ui-agent: %s*" (a2ui-agui-agent-name agent))))
      (with-current-buffer buffer
        (a2ui-agui-transcript-mode)
        (setq a2ui-agui--transcript-agent agent))
      (setf (a2ui-agui-agent-transcript agent) buffer))
    buffer))

(defun a2ui-agui--paragraph ()
  "Start a new paragraph at point, the end of a transcript."
  (unless (bobp)
    (delete-region (save-excursion (skip-chars-backward "\n") (point)) (point))
    (insert "\n\n")))

(defun a2ui-agui--transcript-insert (agent role text)
  "Append TEXT from ROLE to AGENT's transcript."
  (with-current-buffer (a2ui-agui-transcript agent)
    (let ((inhibit-read-only t)
          (follow (= (point) (point-max))))
      (save-excursion
        (goto-char (point-max))
        (pcase role
          ("user" (a2ui-agui--paragraph)
                  (insert (propertize (concat "> " text) 'face 'a2ui-agui-user)))
          ("status" (a2ui-agui--paragraph)
                    (insert (propertize text 'face 'a2ui-agui-status)))
          ("end" nil)
          (_ (when (memq (get-text-property (max (point-min) (1- (point))) 'face)
                         '(a2ui-agui-user a2ui-agui-status))
               (a2ui-agui--paragraph))
             (insert text))))
      (when follow (goto-char (point-max))))))

(add-hook 'a2ui-agui-text-functions #'a2ui-agui--transcript-insert)

;;;; Commands

(defun a2ui-agui--read-agent ()
  "Read an agent name from `a2ui-agui-agents', or a URL."
  (completing-read "Agent (name or URL): " (mapcar #'car a2ui-agui-agents)))

;;;###autoload
(defun a2ui-agui-connect (name)
  "Start a new thread with the agent NAME and make it current.
NAME is a key of `a2ui-agui-agents', or an AG-UI endpoint URL."
  (interactive (list (a2ui-agui--read-agent)))
  (let* ((config (or (cdr (assoc name a2ui-agui-agents))
                     (if (string-match-p "\\`https?://" name)
                         (list :url name)
                       (user-error "Unknown agent %s; see `a2ui-agui-agents'" name))))
         (agent (a2ui-agui-create name config)))
    (setq a2ui-agui-current-agent agent)
    (display-buffer (a2ui-agui-transcript agent))
    agent))

;;;###autoload
(defun a2ui-agui-send (text)
  "Send TEXT to the current agent; surfaces appear as it responds."
  (interactive (list (read-string (format "Message to %s: "
                                          (if a2ui-agui-current-agent
                                              (a2ui-agui-agent-name a2ui-agui-current-agent)
                                            "agent")))))
  (let* ((agent (or a2ui-agui-current-agent (call-interactively #'a2ui-agui-connect)))
         (n (length (a2ui-agui--unanswered agent))))
    (display-buffer (a2ui-agui-transcript agent))
    (if (or (zerop n)
            (y-or-n-p (format "Cancel %d pending request(s) from %s and send? "
                              n (a2ui-agui-agent-name agent))))
        (a2ui-agui-send-message agent text t)
      (message "a2ui: not sent"))))

(defun a2ui-agui-abort (&optional agent)
  "Stop AGENT's run, by default the current agent's.
Its pending interrupts are dropped unanswered."
  (interactive)
  (let* ((agent (or agent a2ui-agui-current-agent))
         (proc (and agent (a2ui-agui-agent-process agent)))
         (pending (and agent (a2ui-agui-agent-interrupts agent))))
    (when pending
      (a2ui-agui--drop-interrupts agent)
      (a2ui-agui--status agent "idle")
      (a2ui-agui--text agent "status" (format "[dropped %d pending request(s)]" (length pending))))
    (cond
     ((process-live-p proc)
      (setf (a2ui-agui-agent-finished agent) t)
      ;; Before deleting: the sentinel runs at once and reads it
      (a2ui-agui--status agent "aborted")
      (delete-process proc)
      (a2ui-agui--text agent "status" "[aborted]"))
     ((not pending) (message "No run in progress")))))

(provide 'a2ui-agui)
;;; a2ui-agui.el ends here
