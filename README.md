# a2ui.el

Let AI agents draw native, interactive UI in Emacs: forms, tables, diffs and pickers, rendered in a buffer and bound to live data.

**SLOP WARNING** As of the time of writing, this project is little more than slop. Nothing more than slop, honestly. Any and all feedback is welcome, as are PRs of reasonable size and scope. While I hope to work on this project enough to justify polishing it, at present the reader/user should not expect any hand-crafted code or even serious agentic refactoring. Just slop. Load-bearing slop.

[![CI](https://github.com/chazu/a2ui.el/actions/workflows/test.yml/badge.svg)](https://github.com/chazu/a2ui.el/actions/workflows/test.yml)
[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)

[A2UI](https://a2ui.org) is a protocol in which an agent describes UI as JSON (components, a data model, actions) instead of writing code. a2ui.el renders those surfaces with [vui.el](https://github.com/d12frosted/vui.el). You fill them in with normal editing keys, and the agent gets your answers when you press a button. Nothing the agent sends is ever evaluated as code.

![An agent runs a Kubernetes rollout through one live surface in Emacs: pods and telemetry update each second, the new pods run out of memory, the agent pauses with a decision card, the patch is accepted and the rollout completes](examples/images/k8s-rollout.gif)

*`examples/k8s-rollout.el`: a scripted agent drives a simulated cluster through one surface, recorded from the real renderer. In Emacs, faces come from your theme. [More examples, with GIFs](examples/README.md).*

## Features

- **The A2UI v0.9 basic catalog**: Text with Markdown, Column, Row, List, Card, Divider, Icon, Button, TextField (including multi-line, edited in its own buffer), CheckBox, ChoicePicker, Slider, DateTimeInput (using `org-read-date`), Tabs and Modal (its content opens in a popup window). Images show inline in graphical frames, after asking before anything is fetched; Video and AudioPlayer appear as links.
- **An Emacs catalog**: the basic components plus:
  - Section (folds)
  - Table (row selection, row actions, coloured cells, and numbers drawn as bars or sparklines)
  - Diff (fontified by `diff-mode`, with Accept/Reject; you can pick hunks, or edit the change in Ediff)
  - Code (fontified by the language's major mode)
  - Picker (`completing-read`), FileRef and OrgText
  - Markdown (block Markdown: paragraphs, nested bullet and numbered lists, block quotes, headings and fenced code blocks, with Text's inline Markdown and links in each line)
  - Progress and Sparkline
  - Chart (a Vega-Lite subset drawn as SVG in your theme's colours; it redraws as its bound data changes, a click or RET on a mark sends the agent that datum, and where images can't show it is a table. On Emacs 32, dense charts draw on a canvas)
  - Heatmap (a grid of numbers, up to 250,000 cells, drawn as coloured cells in your theme's ramp: on a canvas on Emacs 32, otherwise as SVG averaged down to 5,000 cells, and as shade characters where images can't show. The arrow keys move between cells, and a click or RET sends the agent the cell's row, column and value)
  - Diagram (Graphviz DOT drawn by `dot` in your theme's colours; a click or RET on a node sends the agent its name, and where images can't show it is the source and a list of nodes. `dot` runs sandboxed, and sources that would read files are refused)
- **Status colours and conditional parts**: Text, Progress, Sparkline and Table cells take a `tone` (`success`, `warning`, `error` or `muted`) drawn with your theme's faces. Any component takes `visible`, bound to data, so an agent can show or hide parts of a surface without resending it.
- **Live binding**: inputs write to the data model as you type, and checks run as you go. A field's errors show once you've touched it, or after a blocked submit. Charts, diagrams and tables bound to data redraw as an agent streams updates into it.
- **Works with the agents you already use**: gptel (native tools), agent-shell (Claude Code, Codex and other ACP agents), Claude Code or Codex in a terminal (through an MCP server inside Emacs), and any [AG-UI](https://docs.ag-ui.com) agent. See [Connecting an agent](#connecting-an-agent).
- **Feedback for the model**: invalid surfaces come back to it as compact errors so it can fix them. AG-UI interrupts become forms generated from their `responseSchema`, or Approve/Reject surfaces without one.
- **Token-efficient prompting**: models get a compact catalog digest of about 1,500 tokens, only when they ask for it, instead of a 5,000-token JSON Schema. `update_a2ui` changes part of a surface without resending it.
- **Saved UIs**: agents can save named surfaces in a repository folder, list them, and recall them in a later conversation with their field values intact, or with new values filled in.
- **Knowing when an agent waits**: while an agent waits for your button press or an AG-UI interrupt waits for your answer, the mode line says so, and you're told if its surface is off screen. `M-x a2ui-goto-waiting` takes you there.
- **No agent required**: `a2ui-replay-file` renders a file of A2UI messages.
- **Pixel surfaces on Emacs 32 (optional)**: with a small native module, a whole surface draws as anti-aliased pixels on canvas images, with a choice of styles and Retina output where Emacs supports it. Without the module, or in a terminal, surfaces stay text. See [The canvas renderer](#the-canvas-renderer-emacs-32).

## Requirements

- Emacs 29.1 or later
- [vui.el](https://github.com/d12frosted/vui.el) from MELPA. **NOTE** The older `1.4.0` on MELPA-stable is not enough. When I have tidied this project up enough to not be an embarrassing slop-bucket, I will ask the maintainer for a new release. Until then, don't use melpa-stable.
- `curl` 7.76 or later, for talking to AG-UI agents
- Optional, for [the canvas renderer](#the-canvas-renderer-emacs-32): Emacs 32 with canvas images in a graphical frame, a C compiler, `pkg-config`, and the development files of Cairo and Pango
- For a given agent: [gptel](https://github.com/karthink/gptel), [agent-shell](https://github.com/xenodium/agent-shell), Claude Code or Codex, as below

## Installation

### straight.el + use-package

```elisp
(use-package a2ui
  :straight (a2ui :type git :host github :repo "chazu/a2ui.el"
                  :files (:defaults "catalogs")))
```

### use-package from MELPA (once accepted)

```elisp
(use-package a2ui :ensure t)
```

### Manually

Clone the repository, install `vui` from MELPA, then:

```elisp
(add-to-list 'load-path "/path/to/a2ui.el")
(require 'a2ui)
```

The `catalogs/` directory must sit next to the `.el` files.

## Quick start

Render a surface without any agent:

```
M-x a2ui-replay-file RET examples/code-review.jsonl RET
M-x a2ui-show-log
```

Press `[Merge]` without picking a reviewer and the button refuses. Pick one, press it again, and the action appears in `*a2ui-log*`.

## Examples

[examples/README.md](examples/README.md) has a GIF and a description of each. None of them need an agent or an API key.

- **A Kubernetes rollout, live** (`examples/k8s-rollout.el`, shown above). A scripted agent runs a simulated rollout through one surface that updates every second: pods, telemetry with sparklines, the PodDisruptionBudget and events. When the new pods run out of memory, it pauses and asks you what to do.
- **Asking questions with a form** (`examples/intake-form.jsonl`). Instead of asking five questions in prose, an agent shows a form with its guesses filled in, and gets the whole spec back in one action.
- **A saved release checklist** (`examples/release-checklist.jsonl`, saved as `.a2ui/release.json`). An agent working in this repository can recall it and fill it in from `git log`.
- **A live chart** (`examples/live-chart.el`). A scripted agent streams a load test into two Charts bound to the data model; click a point and it tells you about it.
- **A code review** (`examples/code-review.jsonl`), the Quick start surface.

```elisp
(load "/path/to/a2ui.el/examples/k8s-rollout.el")
M-x a2ui-example-k8s-rollout
M-x a2ui-replay-file RET examples/intake-form.jsonl RET
```

## Connecting an agent

gptel, MCP clients, and agent-shell get the same seven tools:

| Tool | What it does |
|---|---|
| `render_a2ui` | Show or replace a surface (`surfaceId`, flat `components`, `data`) |
| `update_a2ui` | Change some components or data paths of a surface |
| `a2ui_catalog` | The compact component list, or the full schema of named components |
| `a2ui_await_action` | Wait for the user's next button press |
| `save_a2ui` | Save a live surface and its current data under a name |
| `list_a2ui` | List saved UI names and descriptions |
| `recall_a2ui` | Restore a saved UI into this conversation, optionally replacing some of its data |

Surfaces open in their own buffers, or inside the gptel chat or agent-shell buffer (see [Where surfaces appear](#where-surfaces-appear)). A button press reaches the model in one of two ways:
- as the result of a pending `a2ui_await_action`, when the model is waiting;
- otherwise as your next message, in hosts that take messages (gptel, agent-shell).

You don't need to name components in your request. "Show me something to review this change with" is enough: the model reads the catalog and picks.

### Saving and recalling UIs

Ask the agent: *"Create a deploy form and save it as `deploy` so I can use it again."*
In a later conversation, ask: *"Bring back my deploy form"* or *"What UIs have I saved?"*
The agent uses `render_a2ui`, then `save_a2ui`; later it can discover names with
`list_a2ui` and open one with `recall_a2ui`.

By default, files live in `.a2ui/NAME.json` at the agent session's project root
(its working directory when there is no project). The folder is created on the
first save. Names contain letters, digits, hyphens or underscores and start with
a letter or digit. For example:

```json
{"surfaceId":"deploy-form","name":"deploy","description":"Deploy target and replica count"}
```

Pass that object to `save_a2ui`. To recall it, pass `{"name":"deploy"}` to
`recall_a2ui`; optionally add `"surfaceId":"another-form"` to open a separate
copy, and `"data":{...}` to replace the saved values of the top-level keys it
names, so one call can recall a form and fill it in. Saving an existing name requires `"overwrite":true`.

The JSON stores the components, catalog, theme, and **current field values**.
Review those values before committing saved UIs to Git. It does not store
conversation history or host credentials. Recall restores those saved values;
later edits remain in memory until saved again. Buttons send actions to the
conversation that recalled the UI, using its usual delivery or await mechanism.
Relative file references resolve from that conversation's working directory.
Invalid or unsupported files are reported without replacing the live surface.

Customize `a2ui-library-directory` to change the folder. An absolute path selects
a shared library, including a folder in the a2ui.el checkout:

```elisp
(setq a2ui-library-directory "/path/to/a2ui.el/saved-uis")
```

The files contain declarative JSON; recall never evaluates Lisp. These tools
are available through gptel, MCP, agent-shell and AG-UI. Over AG-UI they are
frontend tools that run in Emacs, and the library is the one for the
`default-directory` you connected from.

### gptel

```elisp
(use-package a2ui
  :after gptel
  :config
  (require 'a2ui-gptel)
  (a2ui-gptel-enable))     ; adds the A2UI tools to gptel-tools
```

Ask for UI in any gptel chat buffer, e.g. *"Show me a form to collect the deploy target and replica count."* When you press a button, the press is typed into the chat as `User performed action "…" … Context: {…}` and sent, so the model answers in the conversation. Set `a2ui-gptel-send-actions` to nil to have the model wait in `a2ui_await_action` instead. Each chat buffer has its own surfaces.

You can turn the tools on or off per buffer from gptel's tool menu (category `a2ui`). Small local models often skip `a2ui_catalog` and guess component shapes. Setting `a2ui-tools-catalog-in-description` to t puts the digest in the tool description, at about 1,500 tokens per request.

Use a model that calls tools reliably. These were checked live with `examples/agents/drive-gptel.el`, through OpenRouter:
- Claude Haiku 5.5 got it right on the first try, both waiting in `a2ui_await_action` and taking the press as a chat message.
- Qwen3-Coder fixed its surfaces from the validation errors, then finished.
- GPT-4o-mini finished one run in two.
- A 7B Ollama model ran the tools but often wrote its calls as text.

To draw surfaces in the chat itself, set `a2ui-gptel-inline-surfaces` to t. Each surface appears below the response that drew it and stays live. gptel leaves it out of what it sends, and the rest of the chat stays editable. If the model waits in `a2ui_await_action` instead of ending its response, the surface opens in its own buffer, since the chat can't change mid-response.

### agent-shell (Claude Code, Codex, …)

```elisp
(use-package a2ui
  :after agent-shell
  :config
  (require 'a2ui-agent-shell)
  (a2ui-agent-shell-setup))  ; before starting shells
```

`a2ui-agent-shell-setup` adds an a2ui MCP server to `agent-shell-mcp-servers`. Every shell started afterwards gets its own endpoint, so its surfaces and button presses stay with it. Ask for UI as usual. When you press a button, the press is submitted to that shell as your next prompt, or queued if the agent is busy.

Set `a2ui-agent-shell-inline-surfaces` to t to draw surfaces in the shell buffer, above the prompt, when the agent's turn ends.

The setup also installs a permission responder that approves a2ui's own tools, which draw UI, report your clicks, and save or recall JSON files in the configured UI library. Every other permission request is still asked as usual. Set `a2ui-agent-shell-auto-approve` to nil to be asked each time. This was verified with Claude Code through `claude-agent-acp`. Other ACP agents that accept HTTP MCP servers get the same tools.

### Claude Code in a terminal

Start the endpoint in Emacs, then register it with Claude Code once:

```
M-x a2ui-mcp-start          ; shows and copies the URL
claude mcp add --transport http a2ui http://127.0.0.1:PORT/mcp/TOKEN
```

To skip permission prompts for the a2ui tools, add `"mcp__a2ui"` to `permissions.allow` in `~/.claude/settings.json`.

A terminal agent can't receive messages from Emacs, so it learns of button presses through `a2ui_await_action`. Ask it to wait for you (*"…then wait for my decision"*), or press the button and then tell it to continue. Verified with Claude Code 2.1 (`claude -p`, Sonnet): it drew the surface, waited, and reported the choice.

The port and token change with every Emacs session unless you pin them:

```elisp
(setq a2ui-mcp-port 7841
      a2ui-mcp-token "3f9c0a7e5d1b42c8a6e0")  ; any private hex string
```

### Codex in a terminal

Use the same endpoint:

```
M-x a2ui-mcp-start
codex mcp add a2ui --url http://127.0.0.1:PORT/mcp/TOKEN
```

Then, in `~/.codex/config.toml`, let Codex use the tools without asking and give `a2ui_await_action` time to wait:

```toml
[mcp_servers.a2ui]
url = "http://127.0.0.1:PORT/mcp/TOKEN"
default_tools_approval_mode = "approve"
tool_timeout_sec = 300
```

Without `default_tools_approval_mode`, `codex exec` refuses MCP tool calls, since it never prompts. Verified with Codex 0.163 (`codex exec`): it called `a2ui_catalog`, rendered the review, waited and reported the choice.

### AG-UI agents

```elisp
(setq a2ui-agui-agents
      '(("local" :url "http://127.0.0.1:8770/")
        ("work"  :url "https://agents.example.com/run"
                 :headers (("Authorization" . a2ui-agui-auth-from-authinfo)))))
```

```
M-x a2ui-agui-send RET deploy the billing service RET
```

The client declares `render_a2ui` to the agent, sends the catalog digest as context, and handles the AG-UI A2UI middleware's activity events. Behind that middleware, set `a2ui-agui-action-encoding` to `forwarded-props`.

It also declares `update_a2ui`, `save_a2ui`, `list_a2ui` and `recall_a2ui` as frontend tools, with the definitions other hosts get, and `a2ui_catalog` when `a2ui-agui-catalog-detail` is nil. They run in Emacs, and their results go into the history at once, so the next run carries them. After `list_a2ui`, or a call that failed, the next run starts by itself; otherwise the agent waits for you, as after a render. `a2ui-agui-tools` trims the list.

When a run ends in interrupts, each one opens its own surface:
- An interrupt with a `responseSchema` gets a form built from the schema. Booleans become checkboxes, enums become pickers, strings become text fields (dates become date pickers), numbers with a `minimum` and a `maximum` become sliders, and nested objects become sections. Anything the form can't express, such as `oneOf` or `$ref`, becomes a field where you type JSON. Labels come from `title`, help text from `description`, starting values from `default`, and required fields are marked `*`.
- Submit stays disabled until the form passes its checks (required fields, lengths, patterns, number ranges). The answer goes back with numbers as numbers and lists as lists. Cancel, or closing the surface with `C-c C-k`, tells the agent you declined.
- An interrupt without a schema shows Approve and Reject; Reject answers `{"approved": false}`.

The agent resumes once every interrupt has an answer. Until then they count as waiting: the mode line shows them and `M-x a2ui-goto-waiting` takes you to them. While they wait, buttons on the agent's other surfaces aren't sent, and `a2ui-agui-send` asks before cancelling them to send your message. An interrupt with an `expiresAt` is dropped when that time passes, and `a2ui-agui-abort` drops pending ones.

The agent's shared state (`STATE_SNAPSHOT`, `STATE_DELTA`) is mirrored read-only at `/agui/state` in each of its surfaces, and the render guide tells the agent so. A Table, Chart, Sparkline or list bound there follows the state live, without the agent sending data updates:

```json
{"id": "lat", "component": "Chart", "data": {"path": "/agui/state/latency"},
 "spec": {"mark": "line", "encoding": {"x": {"field": "t", "type": "quantitative"},
                                       "y": {"field": "ms", "type": "quantitative"}}}}
```

Only the state events change `/agui`. An agent's data update there is refused with an error saying why, inputs can't bind there, and you can't edit it. It is left out of the data model sent with actions and of saved UIs.

`M-x a2ui-agui-show-state` shows the state itself, read-only: a foldable section per object, a table per array of objects, a sparkline per array of numbers, and text for the rest. It follows the state, rebuilding at most every `a2ui-agui-state-refresh-seconds`, and shows at most 1000 components and 500 rows per table. Set `a2ui-agui-auto-show-state` to open it on an agent's first state event.

`examples/agents/` has test agents, each run with `uv run`:
- `deploy_agent.py` is scripted and needs no API key.
- `state_agent.py` is scripted too: it draws a chart bound to its state, then streams `STATE_DELTA` appends, and the chart follows.
- `llm_agent.py` is backed by OpenAI.
- `claude_agent.py` uses your Claude Code login through `claude -p`.

The `drive-*.el` files next to them play the user in batch Emacs against each host:
- `drive-gptel.el` for gptel
- `drive-agent-shell.el` for agent-shell
- `drive-mcp.el` for Claude Code or Codex in a terminal
- `drive-deploy.el`, `drive-catalog.el` and `drive-state.el` for AG-UI agents

## Where surfaces appear

**In the main editing area (the default).** Each new surface gets a standalone buffer named `*a2ui: SURFACE-ID*`. It uses the largest ordinary window in the selected frame, leaving side windows such as agent-shell alone. If an ordinary window already shows that surface, it is reused. Display does not move keyboard focus. `a2ui-vui-display-action` controls this behavior; explicit `display-buffer-alist` rules take precedence. This is the same for every host: gptel, agent-shell, Claude Code or Codex in a terminal, and AG-UI agents. `a2ui-list-surfaces` brings back one you closed. With `a2ui-vui-auto-show` set to nil, new surfaces aren't shown anywhere until you open them from that list.

**Inside the conversation (optional).** Both inline options default to `nil`. Enable one explicitly to draw surfaces inside the conversation:

| Option | Where the surface appears |
|---|---|
| `a2ui-gptel-inline-surfaces` | In the gptel chat buffer, below the response that drew it, once that response is done. gptel leaves it out of what it sends. If the model waits in `a2ui_await_action` instead of ending its response, the surface opens in its own buffer, since the chat can't change mid-response. |
| `a2ui-agent-shell-inline-surfaces` | In the agent-shell buffer, above the prompt, when the agent's turn ends. |

```elisp
(setq a2ui-gptel-inline-surfaces t
      a2ui-agent-shell-inline-surfaces t)
```

An inline surface is as live as one in its own buffer: fields, buttons and data updates work, and the text around it stays editable. A surface can show in both places at once, and the copies stay in sync.

**Modals** always open their content in a popup window, `*a2ui: SURFACE-ID/MODAL-ID*`, wherever the surface itself is. `a2ui-vui-modal-display-action` says how the popup is displayed.

**Anywhere else.** A session's `display-fn`, called with the id of each new surface, decides where it goes; the inline options above are built on it. `a2ui-insert-surface` draws a live surface at a position in any buffer (see [For package authors](#for-package-authors)).

Each of these places uses the renderer that `a2ui-renderer` chooses (see below).

## The canvas renderer (Emacs 32)

a2ui.el has two renderers. The vui renderer draws a surface as text, and works everywhere. The canvas renderer draws a whole surface as pixels into Emacs 32 canvas images. A small C module measures text with Pango and paints with Cairo. Lisp does the layout, the focus and the input. The canvas style controls colours, fonts and spacing. Both renderers use the same data model, actions and checks.

**Build the module.** The module is never shipped compiled. In a checkout, run:

```sh
make canvas-module
```

Or run `M-x a2ui-canvas-module-compile` in Emacs. Both need a C compiler, `pkg-config`, and the development files of Cairo and Pango. When `pkg-config` finds gdk-pixbuf, Images can also be JPEG, GIF and WebP. When it finds librsvg, Diagrams paint on the canvas too. On macOS with Homebrew, `brew install cairo pango gdk-pixbuf librsvg pkg-config` gives all of them. The module is written next to a2ui's Lisp files, and loads the next time a surface is shown. After you update a2ui.el, build the module again.

**Choose the renderer.** `a2ui-renderer` decides which renderer shows a new surface:

| Value | Renderer |
|---|---|
| `auto` (default) | The canvas when the frame can show it, else vui |
| `canvas` | The canvas, with a message that says why when it falls back to vui |
| `vui` | Always vui |

The canvas needs Emacs 32 with canvas images, a graphical frame and the module, at the right version. `(a2ui-canvas-unavailable-reason)` tells you what is missing. The choice applies everywhere: surface buffers, and inline surfaces in gptel and agent-shell. An inline canvas surface is a stack of read-only lines in the chat buffer, and its keys work while point is on it.

**Choose a canvas style.** Run `M-x a2ui-canvas-set-style` to change open and future canvas surfaces for this session. The command keeps field values and keyboard focus. It also updates inline canvases. To save a choice, customize `a2ui-canvas-style` or add `(setopt a2ui-canvas-style 'afterburn)` after loading a2ui.

| Style | Appearance |
|---|---|
| `relay` (default) | Compact monospaced text, cyan controls, striped tables and a dark background |
| `afterburn` | Orange controls and headings on near-black, cyan focus, pink errors and clipped card corners |
| `margin` | Your Emacs faces and a thin vertical rule in place of each card border |
| `proof-sheet` | Warm paper, serif prose, ruled tables and more space between controls |
| `emacs` | The original face colours, fonts, rounded cards and spacing |

The four new styles draw keyboard focus outside a control and pointer hover inside it. Below 560 logical pixels, they reduce spacing and shorten sparklines. Text scaling still works. Canvas styles leave the vui text renderer unchanged.

**Switch one surface.** `C-c C-t` (`a2ui-surface-toggle-renderer`) shows the surface at point in the other renderer, in the same buffer or the same place in a chat. The data model is kept, so only the focus is lost. `M-x a2ui-surface-toggle-renderer` does the same in an inline vui surface.

**Keys on a canvas surface.**

| Key | Action |
|---|---|
| `TAB` / `S-TAB` | Move the focus between controls |
| `RET` / `SPC` | Press a Button or toggle a CheckBox. `RET` also opens a picker or a date prompt |
| Arrow keys | Step a Slider, switch Tabs, move between options |
| Typing | Edits the focused TextField in place, with the usual editing keys |
| `C-c '` | Edit the focused field in a buffer of its own, for long text |
| `M-w` | Copy the text of the focused component |
| `ESC` | Close an open Modal |
| `C-c C-t` | Show the surface with vui |
| Mouse | A click acts as `RET` does on what is under it |

**What you lose on a canvas.** Text inside a canvas surface is pixels, not buffer text. So isearch, `occur`, the region and screen readers do not work inside it. `M-w` copies the text of the focused component. `C-c C-t` shows the surface as text with vui when you need the rest.

**Options.**

| Option | Default | Purpose |
|---|---|---|
| `a2ui-renderer` | `auto` | Which renderer shows new surfaces: `auto`, `canvas` or `vui` |
| `a2ui-canvas-style` | `relay` | Style for inline and standalone canvases |
| `a2ui-canvas-hidpi` | `auto` | Paint at the screen's scale for sharp text on HiDPI screens. `auto` turns it on for Cairo builds (GTK, pgtk) and off on macOS, whose Emacs shows a scaled canvas at the wrong size. Set it to `t` on an Emacs that has the fix |
| `a2ui-canvas-max-width` | `960` | The widest a surface gets, in logical pixels. A wider window shows it at this width |
| `a2ui-canvas-strip-height` | `128` | The height of one canvas strip, in logical pixels. A change repaints only the strips it touches |
| `a2ui-canvas-module-compile-flags` | `-O2 -fPIC -shared` | Flags `a2ui-canvas-module-compile` gives the compiler |

## Configuration

```elisp
(use-package a2ui
  :straight (a2ui :type git :host github :repo "chazu/a2ui.el"
                  :files (:defaults "catalogs"))
  :custom
  (a2ui-vui-width 72)
  (a2ui-confirm-open-url t)
  (a2ui-agui-catalog-detail 'digest)
  (a2ui-agent-shell-inline-surfaces nil)
  (a2ui-gptel-inline-surfaces nil)
  :config
  (setq a2ui-agui-agents '(("local" :url "http://127.0.0.1:8770/"))))
```

## Usage

| Command | What it does |
|---|---|
| `a2ui-gptel-enable` | Add the A2UI tools to `gptel-tools` |
| `a2ui-agent-shell-setup` | Give agent-shell agents the A2UI tools |
| `a2ui-mcp-start` / `a2ui-mcp-stop` | Run the MCP endpoint for Claude Code or Codex in a terminal |
| `a2ui-agui-connect` | Start a thread with an agent from `a2ui-agui-agents`, or with a URL |
| `a2ui-agui-send` | Send a message to the current agent; surfaces appear as it answers |
| `a2ui-agui-abort` | Stop the running request, and drop interrupts waiting for an answer |
| `a2ui-agui-show-state` | Show the current agent's shared state, live and read-only |
| `a2ui-list-surfaces` | Every live surface; `RET` shows one, `d` deletes it |
| `a2ui-goto-waiting` | Go to the surface an agent is waiting on, including an AG-UI interrupt; clicking the mode line's "a2ui: waiting" does the same |
| `a2ui-replay-file` | Feed a `.jsonl` file of A2UI messages into a local session |
| `a2ui-show-log` | Every A2UI message in and out, as pretty JSON |
| `a2ui-agui-show-log` | Raw AG-UI traffic, one event per line |

In a vui surface buffer:

| Key | Action |
|---|---|
| `TAB` / `S-TAB` | Move between controls |
| `RET` | Activate a button, checkbox, picker or link; fold a Section; pick a tab |
| `<left>` / `<right>` | Previous or next tab (point on a tab title) |
| `-` / `+` | Step a Slider (point on its value) |
| `g` | Re-render |
| `q` | Bury the buffer |
| `C-c C-k` | Delete the surface; a model waiting in `a2ui_await_action` is told it was closed, and an AG-UI interrupt is cancelled |
| `C-c C-t` | Show the surface in the other renderer: see [The canvas renderer](#the-canvas-renderer-emacs-32) |

In a long-text edit buffer, `C-c C-c` saves and `C-c C-k` cancels. A Modal's popup closes with `C-c C-k` (or `C-c C-c`); edits in it go to the surface's data like any other.

## Customization

| Option | Default | Purpose |
|---|---|---|
| `a2ui-tools-catalog-in-description` | `nil` | Put the catalog digest in `render_a2ui`'s description instead of on demand |
| `a2ui-library-directory` | `".a2ui"` | Saved UI folder, relative to the session's project root; an absolute path selects a shared library |
| `a2ui-tools-await-timeout` | `120` | Seconds `a2ui_await_action` waits by default |
| `a2ui-waiting-indicator` | `t` | Show "a2ui: waiting" in the mode line while an agent waits for you |
| `a2ui-waiting-notify` | `echo` | When an agent starts waiting on a surface you can't see: `echo` a message, send a `desktop` notification, or `nil` |
| `a2ui-gptel-send-actions` | `t` | Send button presses to the gptel chat as messages |
| `a2ui-gptel-inline-surfaces` | `nil` | Draw surfaces in the gptel chat buffer |
| `a2ui-agent-shell-inline-surfaces` | `nil` | Draw surfaces in the agent-shell buffer |
| `a2ui-agent-shell-auto-approve` | `t` | Approve a2ui's own tools in agent-shell |
| `a2ui-mcp-port`, `a2ui-mcp-token` | `0`, `nil` | Pin the `a2ui-mcp-start` endpoint across sessions |
| `a2ui-agui-agents` | `nil` | Agents as `(NAME :url URL :headers ALIST [:action-encoding ...])` |
| `a2ui-agui-action-encoding` | `messages` | `messages` writes actions into the history; `forwarded-props` suits agents behind the AG-UI A2UI middleware |
| `a2ui-agui-catalog-detail` | `digest` | Catalog info per run: `digest`, `schema` or `nil` (ids only) |
| `a2ui-agui-default-catalog-id` | `nil` | Catalog for `render_a2ui` calls without one; `nil` uses the most capable catalog |
| `a2ui-agui-render-retries` | `2` | Times in a row a failed render or tool call is sent straight back |
| `a2ui-agui-tools` | all four | Which of `update_a2ui`, `save_a2ui`, `list_a2ui` and `recall_a2ui` AG-UI agents get |
| `a2ui-agui-curl-program` | `"curl"` | The curl executable |
| `a2ui-renderer` | `auto` | `auto` draws surfaces on canvas images where the frame can show them, `canvas` says why when it can't, `vui` always draws text |
| `a2ui-canvas-style` | `relay` | [Canvas style](#the-canvas-renderer-emacs-32) |
| `a2ui-canvas-hidpi`, `a2ui-canvas-max-width`, `a2ui-canvas-strip-height` | `auto`, `960`, `128` | The canvas renderer's scale, widest surface and strip height (see [The canvas renderer](#the-canvas-renderer-emacs-32)) |
| `a2ui-vui-width` | `60` | Width of rules and wrapped rows |
| `a2ui-vui-field-width` | `30` | Width of text fields |
| `a2ui-vui-display-action` | main editing area | Where standalone surfaces appear; `display-buffer-alist` rules take precedence |
| `a2ui-vui-auto-show` | `t` | Display new surfaces at once |
| `a2ui-vui-inline-images` | `ask` | Images: `ask` before fetching, `t` fetch at once, `nil` links only |
| `a2ui-vui-image-hosts` | `nil` | Hosts whose images are fetched without asking |
| `a2ui-vui-image-max-bytes` | 5 MB | Largest image fetched |
| `a2ui-vui-modal-display-action` | below, fitted | How a Modal's popup is displayed |
| `a2ui-trust-agent-display-name` | `nil` | Show the surface's own `agentDisplayName` instead of the configured agent name |
| `a2ui-confirm-open-url` | `t` | Ask before opening a URL; only http(s) is ever opened |
| `a2ui-time-zone` | `nil` | Zone for `formatDate`; `nil` means local time |
| `a2ui-emacs-language-modes` | (alist) | Major modes for Code components |
| `a2ui-emacs-bar-width`, `a2ui-emacs-table-bar-width` | `20`, `8` | Width of Progress bars, and of bars in Table cells |
| `a2ui-emacs-sparkline-style` | `text` | `pixels` draws Sparklines and Table sparkline cells as a line of pixels on Emacs 32 |
| `a2ui-heatmap-max-cells` | `250000` | The most cells a Heatmap accepts; more is an error asking the agent to downsample |
| `a2ui-diagram-dot-program` | `"dot"` | The Graphviz program that draws Diagrams |
| `a2ui-diagram-timeout`, `a2ui-diagram-max-source`, `a2ui-diagram-max-output` | `10`, `100000`, 5 MB | Seconds `dot` may run, characters of source, and bytes of SVG a Diagram allows |
| `a2ui-log-messages`, `a2ui-agui-log-events` | `t` | Whether to keep the logs |

## For package authors

To offer the A2UI tools in another host, make an `a2ui-tools-host` and pass tool calls to `a2ui-tools-call`; `a2ui-gptel.el` is a short example. The protocol core and the renderer don't depend on any host, so any transport can feed them:

```elisp
(let ((session (a2ui-session-create
                :name "my-agent"
                :send-action-fn (lambda (message _metadata)
                                  (my-send-to-agent (a2ui-json-encode message))))))
  (a2ui-vui-attach session)               ; show surfaces as they appear
  (a2ui-apply-message session json-text)  ; feed messages from anywhere
  (a2ui-insert-surface session "form")    ; or draw one at point, in any buffer
  (a2ui-catalog-digest (a2ui-catalog 'emacs)))  ; for the model's prompt
```

`a2ui-show-surface` and `a2ui-insert-surface` pick the renderer through `a2ui-renderer`. The old name `a2ui-vui-insert-surface` is the same function. `a2ui-insert-surface` returns a vui instance or a canvas view, and `(a2ui-render-inline-bounds VIEW)` gives the region of either. `a2ui-vui-show-surface`, `a2ui-vui-insert-inline`, `a2ui-canvas-show-surface` and `a2ui-canvas-insert-surface` use one renderer directly.

New components and functions are registered per catalog:

```elisp
(a2ui-define-component emacs "Magit" (c surface scope) ...)
(a2ui-define-function emacs "projectRoot" () (project-root (project-current)))
```

To act when an agent starts waiting for the user (an `alert`, a sound, a tab-bar badge), add a function to `a2ui-waiting-functions`; it is called with the agent's session and the surface id it waits on. `a2ui-waiting-change-hook` runs whenever a wait starts or ends, and `(a2ui-waiting)` lists the current waits. A transport whose waits aren't `a2ui_await_action` calls, as AG-UI interrupts aren't, reports them with `(a2ui-waiting-add KEY SESSION SURFACE-ID)` and `(a2ui-waiting-remove KEY)`.

The files:

| File | Role |
|---|---|
| `a2ui-core.el` | A2UI as pure data: sessions, surfaces, JSON Pointer, functions, validation |
| `a2ui-render.el` | What components mean, for any renderer: children, labels, Markdown, checks, writes |
| `a2ui-vui.el` | The vui.el renderer and the basic catalog's components |
| `a2ui-canvas.el` | The canvas renderer: the module loader, surface buffers and inline strips, theme, focus and input |
| `a2ui-canvas-layout.el` | The canvas renderer's layout: surface to boxes to a draw list |
| `module/a2ui-canvas-module.c` | The native module: Pango text measurement and Cairo painting |
| `a2ui-emacs.el` | The Emacs catalog |
| `a2ui-tools.el` | The A2UI tools, defined once for every host |
| `a2ui-gptel.el` | gptel adapter |
| `a2ui-mcp.el` | MCP server (HTTP) inside Emacs |
| `a2ui-agent-shell.el` | agent-shell adapter |
| `a2ui-agui.el` | The AG-UI client |
| `a2ui.el` | User commands, logs, and the choice of renderer |

`DESIGN.md` explains the architecture and the decisions behind it.

## Development

```sh
eldev test                         # ERT: units, snapshots, interaction, AG-UI streams
A2UI_UPDATE_GOLDEN=1 eldev test    # rewrite render snapshots after a deliberate change
eldev lint && eldev lint doc       # package-lint and checkdoc
eldev compile --warnings-as-errors
python3 scripts/build-emacs-catalog.py   # regenerate catalogs/emacs/catalog.json
eldev -p emacs --batch -l scripts/demo-gif.el -f a2ui-demo-gif-frames && python3 scripts/demo-gif.py   # docs/demo.gif
eldev -p emacs --batch -l scripts/example-gifs.el -f a2ui-example-gifs && python3 scripts/demo-gif.py docs/{k8s-rollout,intake-form,release-checklist}-frames.json   # examples/images/
eldev -p emacs --batch -l scripts/save-release-ui.el -f a2ui-save-release-ui   # .a2ui/release.json from the example
```

`benchmarks/a2ui-bench.el` times rendering and typing into large surfaces. After `make canvas-module`, `eldev emacs --batch -l benchmarks/a2ui-canvas-bench.el` times the canvas renderer's layout and paint, and `M-x a2ui-canvas-surface-bench` in `examples/canvas-surface.el` times it on a GUI frame (see DESIGN.md). The `examples/agents/drive-*.el` files play the user against live agents in batch Emacs. `drive-gptel.el` takes `A2UI_GPTEL_BACKEND` (`ollama` or `openrouter`), `A2UI_GPTEL_MODEL` and `A2UI_GPTEL_CHAT`; `drive-agent-shell.el` takes `A2UI_PROMPT`.

## License

GPL-3.0-or-later; see [LICENSE](LICENSE). The A2UI basic catalog and spec examples under `catalogs/basic/` and `test/fixtures/examples/` are Apache-2.0, from the [A2UI project](https://github.com/google/A2UI).

## Changelog

See [CHANGELOG.md](CHANGELOG.md).
