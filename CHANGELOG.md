# Changelog

## Unreleased

- Canvas surfaces now use Relay by default. Run `M-x a2ui-canvas-set-style` to choose Relay, Afterburn, Margin, Proof sheet or the original Emacs style. Customize `a2ui-canvas-style` to save the choice.

- New Markdown component in the Emacs catalog. Its `text`, literal or bound, is block Markdown: paragraphs, bullet and numbered lists nested by indentation, block quotes, `#` headings and fenced code blocks. Each line keeps Text's inline Markdown, so emphasis, code and links act as they do in Text. It draws on the canvas too. Packages can find it as a renderer for "Markdown" in `a2ui-vui--renderers`.

- Fix: when your init loaded `a2ui-agent-shell` or `a2ui-gptel` before `a2ui`, `render_a2ui` answered "shown" but no surface buffer opened, and agents got only the basic catalog. The same was true of `a2ui-mcp-start` and AG-UI agents when nothing had loaded `a2ui`. Each of these now loads `a2ui`, so new hosts show their surfaces and offer the Emacs catalog.
- New canvas renderer for Emacs 32. It draws a whole surface as pixels into canvas images, with a native module that measures text with Pango and paints with Cairo. Every component of the basic and Emacs catalogs draws on it, Modals included. Colours and fonts come from your faces. Build the module with `make canvas-module` or `M-x a2ui-canvas-module-compile`. Without the module, in a terminal or before Emacs 32, surfaces stay text, as before.
- The new option `a2ui-renderer` chooses the renderer: `auto` (the canvas where the frame can show it, else vui), `canvas` (says why when it falls back to vui) or `vui`. The choice applies to surface buffers, and to inline surfaces in gptel and agent-shell, which become read-only canvas lines in the chat.
- `C-c C-t` (`a2ui-surface-toggle-renderer`) shows the surface at point in the other renderer, in the same buffer or at the same place in a chat. The data model is kept, and only the focus is lost.
- Inside a canvas surface, isearch, the region and screen readers do not work, because its text is pixels. `M-w` copies the focused component's text, and `C-c C-t` shows the surface as text.
- In a canvas surface, the mouse wheel now scrolls also when the pointer is over a control, in a surface buffer and inline in a chat. Other mouse events over a control, such as mouse-2 and mouse-3, run what they run next to it, and no event shows "is undefined".
- New options for the canvas: `a2ui-canvas-hidpi`, `a2ui-canvas-max-width` and `a2ui-canvas-strip-height`.
- For package authors: `a2ui-show-surface` and `a2ui-insert-surface` pick the renderer. `a2ui-vui-insert-surface` is now another name for `a2ui-insert-surface`, which returns a vui instance or a canvas view. Use `a2ui-render-inline-bounds` for the region of either, not `vui--inline-bounds`. `a2ui-vui-show-surface` and `a2ui-vui-insert-inline` always use vui. `a2ui-render-view-functions` tells which renderer shows a surface.

## 0.4.0 (2026-11-15)

- An AG-UI agent's shared state is mirrored read-only at `/agui/state` in each of its surfaces, so a Table, Chart, Sparkline or list bound there follows `STATE_SNAPSHOT` and `STATE_DELTA` live. The agent can't write `/agui` (its updates there are refused with a `VALIDATION_FAILED` saying why), inputs can't bind there, and you can't edit it. It is left out of the data model sent with actions and of saved UIs. Views showing nothing of the state aren't rendered again when it changes.
- `M-x a2ui-agui-show-state` shows an agent's state as a read-only surface: a foldable section per object, a table per array of objects, a sparkline per array of numbers, text for the rest. It rebuilds at most every `a2ui-agui-state-refresh-seconds` (0.5), always ending on the latest state, and shows at most 1000 components and 500 rows per table. `a2ui-agui-auto-show-state` opens it on an agent's first state event.
- New example: `examples/agents/state_agent.py`, a scripted AG-UI agent whose chart follows its streamed state, with `drive-state.el` to play it in batch Emacs.
- Sessions take `reserved-paths`, data paths only the client writes (`a2ui-write-reserved`). `a2ui-apply-functions` runs after each message is applied, before the renderer draws it, and `a2ui-notify-path` tells the renderer that only one path changed.
- New Chart component in the Emacs catalog. It draws a Vega-Lite subset as SVG in your theme's colours: bar, line, area, point, rect and rule marks, with aggregation, bins, time units and filters. Its spec is checked in full on arrival, and every error goes back to the agent with its path. Bind `data` to a path and the chart redraws as the data changes, at most `a2ui-chart-max-redraws-per-second` times a second, always ending on the latest data. A click or RET on a mark sends the chart's action with the mark's row as `context.datum`. `n`/`p`, the arrow keys, `<home>`/`<end>` and `?` move between points and show their tooltips. A chart as wide as its window refits when the window is resized. In a terminal, or wherever SVG can't show, it is a table of the data as drawn, with a sparkline for a single line.
- New Diagram component in the Emacs catalog. It draws Graphviz DOT source with `dot` as SVG in your theme's colours, on a transparent background. A click or RET on a node sends the diagram's action with the node's name as `context.nodeId`, and `n`/`p` and the arrow keys move between nodes. `dot` runs asynchronously, without a shell, in an empty temporary directory, with `SERVER_NAME` set so Graphviz loads no files, and is killed after `a2ui-diagram-timeout` (10 s). At most two run at once, and drawings and errors are cached by source and theme. Sources using attributes that read files (`image`, `shapefile`, `imagepath`, `fontpath`, `stylesheet`, `epsf` and `custom` shapes, `<IMG>`), links (`URL`, `href`, `target` and their forms) or attributes that change the size or orientation are refused before `dot` runs, with the line in the error. Without `dot`, or when it fails, the error and the source show in place, and the agent is told. In a terminal it shows the source and a button per node.
- Errors that arrive after a tool call returned, such as a Diagram's `dot` failing, now reach the agent. For gptel, MCP and agent-shell they fail the surface, so `a2ui_await_action` on it returns them, at once or to a call already waiting, and `save_a2ui` refuses it. For AG-UI they go into the answer of the render that drew the surface, and a finished run is followed by a new one, within `a2ui-agui-render-retries`.
- New example: `examples/live-chart.el`, a scripted agent streaming a load test into live charts.
- `a2ui-define-validator` adds component-specific checks to a catalog, and `a2ui-dispatch-action` takes extra context that is never resolved. `a2ui-json-equal` and `a2ui-json-copy` are now public.
- AG-UI agents get `update_a2ui`, `save_a2ui`, `list_a2ui` and `recall_a2ui` as frontend tools beside `render_a2ui`, with the same definitions as gptel and MCP, and `a2ui_catalog` when `a2ui-agui-catalog-detail` is nil. They run in Emacs against the agent's session; each result, or error, goes into the history at once as a tool message. A failed call goes back to the agent at once (under `a2ui-agui-render-retries`), and so does `list_a2ui`. `a2ui-agui-tools` chooses which are declared. Surface ids starting `a2ui-agui-` are refused, as they belong to the client.
- `a2ui-tools-host-create` takes `:session`, to run the tools in a session a transport already made.
- AG-UI interrupts with a `responseSchema` open as a form generated from the schema: checkboxes, pickers, text, date and number fields, sliders and sections, with `title`, `description`, `default` and `required` honoured. Parts the form can't express (`oneOf`, `$ref` and the like) become JSON text fields. Submit runs the schema's checks first and answers with values of the schema's types; Cancel, or closing the surface, answers `cancelled`.
- Interrupt surfaces use the agent's default catalog, the Emacs catalog when it is loaded. Reject still answers `resolved` with `{"approved": false}`, as AG-UI asks.
- Pending AG-UI interrupts count as waiting: the mode line shows them, `a2ui-goto-waiting` goes to them, and `a2ui-waiting-change-hook` runs as they start and stop. They stop on an answer, when they expire (`expiresAt`), or on `a2ui-agui-abort`. While they wait, actions on the agent's other surfaces are held back, and `a2ui-agui-send` asks before cancelling them to send a message.
- `a2ui-waiting-add` and `a2ui-waiting-remove` let a transport report waits that aren't `a2ui_await_action` calls.
- The basic catalog's `length` counts an array's items.

## 0.3.0 (2026-11-11)

- Status colours: Text, the new Progress and Sparkline components, and Table cells (through a column's `toneKey`) take a `tone` of `success`, `warning`, `error` or `muted`, drawn with faces that follow your theme.
- Gauges: Progress draws a bar with a label and a percentage or text; Sparkline draws a series on one line. A Table column with `display` `bar` or `sparkline` draws numbers the same way.
- Any Emacs-catalog component takes `visible`, usually bound to data, to show or hide it without resending components.
- Diff can let you pick hunks (`selection`), and offers `[Ediff]` against the file when it exists. Edits you make there come back to the agent as a diff (`edited`). The file itself is never changed.
- While an agent waits in `a2ui_await_action`, the mode line shows "a2ui: waiting", and you get a message (or, with `a2ui-waiting-notify` set to `desktop`, a notification) when its surface is off screen. `a2ui-goto-waiting` takes you to it. Packages can use `a2ui-waiting-functions` and `a2ui-waiting-change-hook`.
- `recall_a2ui` takes `data`, replacing the saved values of the top-level keys it names, to recall and fill in a UI in one call.
- New examples: `examples/k8s-rollout.el` runs a simulated Kubernetes rollout through one live surface (pods, telemetry, PodDisruptionBudget, events, and a mid-run decision), `examples/intake-form.jsonl` asks an agent's clarifying questions as a form, and `examples/release-checklist.jsonl` is a release form also saved as `.a2ui/release.json` for recall.
- `examples/README.md` shows each example as a GIF recorded from the real renderer by `scripts/example-gifs.el`; the rollout is now the README's demo. The GIF recorder keeps editable fields' text, places non-ASCII characters on the grid, and wraps long lines as an Emacs window does.

## 0.2.1 (2026-11-07)

- Decode serialized JSON as text before embedding it in buffers or button-action messages, preserving non-ASCII field values over MCP and other transports on Emacs versions that return UTF-8 bytes.

## 0.2.0 (2026-11-07)

- Standalone surfaces prefer the main editing area, reusing an ordinary window without replacing side windows or moving focus. Customize `a2ui-vui-display-action` to change placement. Inline conversation rendering remains opt-in.

- Add `save_a2ui`, `list_a2ui`, and `recall_a2ui` to gptel, MCP, and agent-shell. Named JSON snapshots preserve components and current data across conversations in `.a2ui/` at the project root, configurable with `a2ui-library-directory`. Saves require explicit overwrite; recalls validate before replacing live surfaces and route actions to the recalling conversation.

## 0.1.2 (2026-10-20)

- Typing in a text field no longer renders the whole surface again on each key, unless something else on the surface shows the value. In a 1000-row form a keystroke went from ~150–300 ms to ~1 ms.
- A Row checks for editable widgets beneath it in linear time.
- The AG-UI client refuses a URL or header holding a line break, which would otherwise add a line to curl's config.
- A field that a surface shows twice (two Lists templating the same items) shows what is typed in either copy.
- A `validationRegexp` Emacs cannot run, such as one with lookahead, is reported to the agent and passes, instead of turning the field into an error.
- A Modal templated over a list shows the item whose trigger was pressed, not the first one opened.
- An `a2ui_await_action` whose MCP client gave up no longer takes the user's next action; it waits for the next await.
- AG-UI activity deltas apply only their new operations, so a resent data update no longer undoes what the user typed, and a long stream isn't validated over and over.
- A JSON Patch (STATE_DELTA, ACTIVITY_DELTA) that fails part way leaves the state as it was.
- Aborting an AG-UI run no longer reports a failed request first.
- agent-shell keeps surfaces that arrive before the shell's first prompt, and shows them at the next turn's end.
- Fetched images are kept to 50 MB, oldest first, and a failed fetch is tried again after a minute.
- The SSE parser scans each byte once, however many chunks an event arrives in.
- The protocol and AG-UI logs keep their last `a2ui-log-max-size` characters (2,000,000 by default).

## 0.1.1 (2026-10-20)

- OrgText keeps link descriptions on Emacs 29: Org 9.6 marks them with an `invisible` value it doesn't hide, and they were stripped with the link targets.
- Tests no longer depend on the local time zone, and the CI matrix (Emacs 29.1, 29.4, 30.1, snapshot, checkdoc on 30.1) passes. Emacs 32 lays out emoji such as ☀️ two columns wide, so one snapshot has an Emacs 32 golden.

## 0.1.0 (2026-10-20)

First release.

- A2UI v0.9 (and v0.9.1) protocol core: surfaces, data models, JSON Pointer with relative scopes, every basic-catalog function, validation errors returned to the agent.
- vui.el renderer for the whole basic catalog. Tabs switch locally, and a Modal's content opens in a popup window. Images show inline, asking before fetching (`a2ui-vui-inline-images`).
- Emacs catalog: Section, Table, Diff, Code, Picker, FileRef, OrgText, as a superset of the basic catalog.
- Catalog digests for token-efficient prompting.
- AG-UI client: SSE over curl, `render_a2ui` frontend tool, A2UI middleware activity snapshots, `a2ui_operations` tool results, actions, interrupts, automatic render retries.
- `a2ui-replay-file`, `a2ui-list-surfaces`, protocol and AG-UI logs.
- A demo GIF in the README, recorded from the real renderer by `scripts/demo-gif.el`.
- Host integrations sharing one tool layer (`a2ui-tools`: render_a2ui, update_a2ui, a2ui_catalog, a2ui_await_action):
  - gptel, as native async tools (`a2ui-gptel-enable`);
  - an MCP server inside Emacs, for Claude Code and Codex in a terminal (`a2ui-mcp-start`);
  - agent-shell, through that server, with button presses submitted as prompts and a2ui's tools auto-approved (`a2ui-agent-shell-setup`).
- Common model mistakes in components (a `props` wrapper, inline children) are repaired before validation.
- Validation checks the shape of actions and of dynamic values, so a string `event` or a `{"bind": …}` object comes back to the model as an error instead of a dead button.
- a2ui_await_action returns at once for a surface that doesn't exist or failed to render, and ends with `closed` when you delete the surface.
- Inline surfaces: `a2ui-vui-insert-surface` draws a live surface at a position in any buffer, which stays editable around it. `a2ui-gptel-inline-surfaces` and `a2ui-agent-shell-inline-surfaces` put surfaces in the chat or shell. A session's `display-fn` decides where new surfaces go.
- gptel: free-form object arguments (`data`) travel as JSON text, since gptel closes object schemas. A press waits while gptel runs tools, not only while a request is open.
