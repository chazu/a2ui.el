# a2ui.el — Generative UI for Emacs: Design

Oct 19, 2026 · @Chaz Straney

## Summary

**a2ui.el** lets any agent that speaks A2UI draw interactive, native Emacs UI: forms, lists, cards and pickers rendered in a buffer and bound to live data. It is three layers with one job each:

- **A2UI core** (`a2ui-core.el`): the protocol as pure data. Surfaces, components, data models, functions, validation. No UI, no network.
- **vui renderer** (`a2ui-vui.el`): turns a surface into a vui.el component tree and routes user input back into the data model and out as actions.
- **AG-UI transport** (`a2ui-agui.el`): an SSE client for AG-UI agents that pulls A2UI payloads out of the run stream and sends actions back as the next run.

A second, optional renderer came later: the **canvas renderer** (`a2ui-canvas.el`) draws a whole surface as pixels into Emacs 32 canvas images, with a C module. See [Canvas renderer layer](#canvas-renderer-layer-a2ui-canvasel).

v0.1 is "simple but useful" when one AG-UI agent can show a form in Emacs, the user fills it in with normal editing keys, presses a button, and the agent receives the values. Everything beyond that loop is later.

## Goals and non-goals

The library renders agent-declared UI safely and natively; it does not run agents, and it never evaluates agent-supplied code.

**Goals**

- Render A2UI v0.9.x surfaces in Emacs buffers with progressive updates as messages stream in.
- Two-way binding: inputs write the local data model immediately; actions carry resolved values to the agent.
- Keyboard-first: every control reachable with TAB / RET and normal editing keys; theme-aware faces.
- A transport-neutral core, so MCP, ACP or a local gptel tool can feed the same renderer later.
- One working AG-UI transport out of the box.
- An Emacs-native catalog (org tables, diffs, collapsible sections, completing-read pickers) alongside a subset of the basic catalog.

**Non-goals for v0.1**

- Agent-writes-elisp UI. That is a separate, unsandboxed mode and stays out of this library.
- Pixel-faithful rendering of the basic catalog. Image, Video and AudioPlayer degrade to links.
- Hosting MCP Apps (HTML in iframes); possible later via xwidget-webkit, not designed here.
- Being an agent chat client. Hosts like agent-shell or gptel own the transcript; this library owns surfaces.

## Architecture

Three Emacs packages in one repo, layered so that each depends only on the one below it: the transport feeds the core, the core feeds the renderer, and no layer reaches past its neighbour.

&#91;embedded content: a2ui.el architecture · 3 layers, pluggable transports\]

Messages flow down from agent to buffer; actions flow back up the same path. Other transports plug in beside AG-UI and feed the same core.

| File | Depends on | Size target |
| --- | --- | --- |
| `a2ui-core.el` | Emacs 29.1 (native JSON) | \~800 lines |
| `a2ui-vui.el` | core, vui.el | \~600 lines + catalog files |
| `a2ui-agui.el` | core, curl | \~500 lines |
| `a2ui.el` | all three; user commands and defaults | \~150 lines |
| `a2ui-render.el` | core; what components mean for any renderer | |
| `a2ui-canvas.el`, `a2ui-canvas-layout.el` | core, render, vui; the canvas renderer | |
| `module/a2ui-canvas-module.c` | Cairo, Pango; built on the user's machine | |

## Core protocol layer (a2ui-core.el)

The core is a pure state machine: `(a2ui-apply-message SESSION MSG)` mutates surface state and returns the ids of surfaces that changed. It knows nothing about buffers or HTTP, so it is fully testable in batch Emacs.

**Data structures**

```elisp
(cl-defstruct a2ui-session
  surfaces          ; hash: surfaceId -> a2ui-surface
  catalogs          ; hash: catalogId -> a2ui-catalog
  send-action-fn    ; (lambda (action metadata)) supplied by the transport
  on-change-fn)     ; (lambda (surface-id)) supplied by the renderer

(cl-defstruct a2ui-surface
  id catalog-id theme send-data-model
  components        ; hash: componentId -> alist (parsed JSON)
  data              ; the data model, parsed JSON (hash tables / vectors)
  errors)           ; validation errors not yet reported
```

JSON is parsed with `json-parse-string` using `:object-type 'hash-table` and `:array-type 'array`, so JSON Pointer maps cleanly onto `gethash` and `aref`.

**Message application**

| Message | Core behaviour |
| --- | --- |
| `createSurface` | Error if the id exists; else create with catalog, theme, `sendDataModel`. Unknown catalog → report `error` to agent. |
| `updateComponents` | Upsert each component by `id`. Missing `root` is legal; renderer waits. |
| `updateDataModel` | Upsert at `path` (default `/`); omitted `value` removes the key, or sets an array slot to nil. |
| `deleteSurface` | Remove surface; notify renderer to unmount. |

Each message is checked for a `version` field and dispatched through a per-version table, so v1.0 can be added without touching v0.9 code.

**JSON Pointer**

- `a2ui-pointer-get DATA PATH SCOPE` and `a2ui-pointer-set`, RFC 6901 escaping (`~0`, `~1`).
- Relative paths (no leading `/`) resolve against SCOPE, the item path of the current list template, for example `/employees/2`.
- Set creates intermediate objects; a non-numeric segment on an array is an error.
- Missing data resolves to nil and renders as empty, which is what makes progressive rendering work.

**Dynamic values and functions**

`a2ui-resolve VALUE SCOPE` handles the three `Dynamic*` forms: a literal, `{path}`, or a `FunctionCall` (`{call, args}`), recursively. Functions live in a registry keyed by catalog:

```elisp
(a2ui-define-function basic required (value)
  (not (or (null value) (equal value "") (equal value []))))
```

v0.1 implements `required`, `regex`, `length`, `numeric`, `email`, `and`, `or`, `not`, `formatString`, `formatNumber`, `formatDate` and `openUrl` (via `browse-url`). `formatString` gets a small parser for `${...}` with nesting and `\${` escapes.

**Checks and validation**

- `checks` on an input yield a list of failing messages; on a Button any failure disables it.
- Incoming components are checked against the catalog (known type, `ComponentId` references) before they are stored. Failures are sent back as `{"error": {"code": "VALIDATION_FAILED", "surfaceId", "path", "message"}}` so the LLM can self-correct.

**Outbound messages**

`a2ui-dispatch-action SURFACE COMPONENT` resolves the action's `context` against the current data model and builds `{name, surfaceId, sourceComponentId, timestamp, context}`. If the surface has `sendDataModel`, the full data model goes in metadata. It then calls the session's `send-action-fn`; the core never knows which transport is behind it.

## Renderer layer (a2ui-vui.el)

Each surface is one vui component that re-renders from `root` whenever the core reports a change; vui's reconciliation decides what actually moves in the buffer. The renderer owns no protocol state; it reads the core's surface and writes back only through core functions.

**Mounting**

```elisp
(vui-defcomponent a2ui-surface-view (session surface-id)
  :state ((tick 0))   ; bumped by the session's on-change-fn
  :render
  (let ((s (a2ui-session-surface session surface-id)))
    (if-let ((root (a2ui-surface-component s "root")))
        (a2ui-vui-render s root nil)       ; nil = root scope
      (vui-text "Waiting for agent…" :face 'shadow))))
```

`a2ui-vui-show-surface` mounts this into a buffer named `*a2ui: <surfaceId>*`. `a2ui-show-surface` calls it when vui is the renderer (see [Canvas renderer layer](#canvas-renderer-layer-a2ui-canvasel)). Transport callbacks arrive on process filters, so the change hook re-enters vui through `vui-with-async-context`.

**Component dispatch**

`a2ui-vui-render SURFACE COMPONENT SCOPE` looks up the component's type in the surface's catalog and calls its render function with the component alist, the surface and the scope. Unknown types and dangling child ids render a dim `[unknown: Type]` placeholder and queue a validation error, rather than breaking the whole surface.

Render functions are registered with a macro so catalogs stay declarative:

```elisp
(a2ui-define-component basic "TextField" (c surface scope)
  (let ((path (a2ui-binding-path c 'value scope)))
    (vui-field :value (a2ui-get surface path)
               :on-change (lambda (v) (a2ui-set surface path v))
               :label (a2ui-resolve-prop c 'label surface scope))))
```

**Children and templates**

- A static `children` array renders each id in order.
- A template `{path, componentId}` maps over the array at `path` and renders the template once per item, with scope set to `path/N`, so relative bindings inside it resolve per row.
- vui keys each templated child by `componentId` plus index, so reordering and appending rows don't redraw the whole list.

**Two-way binding**

Input widgets call `a2ui-set` on change, which writes the core's data model and fires the change hook; every component bound to that path re-renders. Nothing goes over the network on a keystroke. Checks run on render, and failing messages show under the field in an error face.

**Actions**

A Button with `action.event` calls `a2ui-dispatch-action`. One with `action.functionCall` runs the registered local function, for example `openUrl`. A Button whose checks fail renders with an inactive face and ignores RET, with its failing message shown as `help-echo` and in the echo area on attempt.

**Progressive rendering**

No root yet means a placeholder. Missing children render as placeholders. Unresolved data renders empty. The surface fills in as `updateComponents` and `updateDataModel` arrive, which is what A2UI's adjacency list is designed for.

**Faces and theme**

Components use a small set of `a2ui-*` faces inheriting from standard ones (`button`, `widget-field`, `error`, `shadow`, `bold`). `theme.primaryColor` is ignored by default (Emacs themes win); `theme.agentDisplayName` shows in the header line so the user always knows which agent drew the surface.

## Canvas renderer layer (a2ui-canvas.el)

Dec 5, 2026. The full design and the prototype's measurements are in the canvas renderer design, story S-a3a1 (intended path `docs/canvas-renderer.md`). This section records what was built.

**The layers**

```
a2ui-core.el            sessions, data model, actions, checks
a2ui-render.el          what components mean, for any renderer
a2ui-vui.el             the text renderer, the fallback
a2ui-canvas.el          the canvas renderer: views, strips, theme, input
a2ui-canvas-layout.el   surface -> node tree -> boxes -> draw list
module/a2ui-canvas-module.c   Pango measure, Cairo paint, images, SVG
a2ui.el                 the choice of renderer, and the dispatcher
```

Lisp owns the scene, the layout, the focus and the input. The module measures text and paints a draw list, and keeps no state between calls. A surface is a stack of canvas strips, one per buffer line, each `a2ui-canvas-strip-height` logical pixels tall. A render lays the surface out again, cuts the draw list into strips, and repaints only the strips whose ops changed. The surface is at most `a2ui-canvas-max-width` pixels wide. `a2ui-canvas-hidpi` paints at the screen's scale where the backend keeps `:scale`.

**Building the module**

`make canvas-module` in a checkout, or `M-x a2ui-canvas-module-compile`, compiles `module/a2ui-canvas-module.c` with `pkg-config --cflags --libs cairo pangocairo`. They add gdk-pixbuf (`-DA2UI_HAVE_PIXBUF`) and librsvg (`-DA2UI_HAVE_RSVG`) when `pkg-config` finds them. The module goes next to the Lisp files as `a2ui-canvas-module` plus `module-file-suffix`, and loads on first use. Eldev ships `module/` as source. No binary is packaged. CI has no module, so the tests stub `a2ui-canvas-paint` and `canvas-refresh`, and module tests skip.

**Choosing a renderer**

`a2ui-canvas-available-p` is true when the frame is graphical, Emacs has canvas images and `canvas-refresh`, and the module is loaded at the interface version Lisp expects. `a2ui-canvas-unavailable-reason` names the first of these that fails. The user option `a2ui-renderer` is `auto` (canvas when available, else vui), `canvas` (canvas, with a message and vui when it is not available) or `vui`. `a2ui-choose-renderer` applies it.

**The dispatcher**

`a2ui.el` holds two dispatchers. Every caller goes through them, so agent-shell, gptel, the MCP tools, AG-UI and rat-kingdom get the chosen renderer with no change of their own:

- `a2ui-display-surface` shows a surface in a buffer of its own. A surface that a renderer shows already keeps its buffer and renderer. Otherwise it calls `a2ui-canvas-show-surface` or `a2ui-vui-show-surface`. `a2ui-show-surface` is an alias.
- `a2ui-insert-surface` shows a surface inside another buffer, at a position. It calls `a2ui-canvas-insert-surface` or `a2ui-vui-insert-inline`. `a2ui-vui-insert-surface` is an alias. It returns a canvas view or a vui instance, and the generic function `a2ui-render-inline-bounds` gives the region of either.

`a2ui-vui.el` defines both aliases, with autoloads to `a2ui`, so code that loads only `a2ui-vui` keeps working.

**Two listeners, one owner per surface**

Both renderers chain onto the session's `on-change-fn`, as `a2ui-vui-attach` always did, and each ignores the surfaces it did not mount. The dispatcher attaches vui in any case, because vui's listener shows new surfaces: it calls the session's `display-fn`, or `a2ui-show-surface`. The renderers tell each other what they show through `a2ui-render-view-functions` in `a2ui-render.el`. Each function returns the buffer of a renderer's own view of a surface, `inline` when the renderer shows it only inside other buffers, or nil. vui's listener does not show a surface that another renderer shows. `a2ui-render-surface-buffer` finds a surface's buffer in either renderer, for `a2ui-list-surfaces` and `a2ui-goto-waiting`.

**Inline surfaces**

In a chat buffer, `a2ui-canvas-insert-surface` puts the strips between two markers as read-only lines. The lines carry the view as their `a2ui-canvas-view` property, and a keymap as their `keymap` property: `a2ui-canvas-mode-map` without its `special-mode` parent, whose keys such as `g` and `q` would act on the whole chat buffer. While a field is edited, the keymap also has the keys of `a2ui-canvas-field-mode-map`, instead of a minor mode that would take every key of the buffer. A render replaces the region, and keeps point and each window's point and start before the region, at the same line in it, or at the same distance after it. Point follows the focus only when it is in the region already, so an agent's update does not pull point out of the prompt. An inline view whose text is gone from its buffer is forgotten. One whose surface is deleted leaves a line that says so. Inline surfaces have no hover mark, because the chat buffer does not track the mouse.

**Switching renderers**

`a2ui-surface-toggle-renderer` (`C-c C-t` in both renderers' surface buffers and on inline strips) mounts the surface in the other renderer, in the same buffer or at the same place in a chat. The data model lives in the core, and view state (the selected tab, a ChoicePicker's filter, a chart's focused datum) lives in vui's store, which both renderers read. So only the focus is lost. A surface buffer changes its major mode (`a2ui-canvas-mode` and `vui-mode`), which kills buffer-local variables. Hooks that must stay, such as AG-UI's state viewer's `kill-buffer-hook`, are marked `permanent-local-hook`. The switch to the canvas needs a frame that can show it, and says why when it cannot.

**Known losses**

Text inside a canvas surface is pixels. isearch, `occur`, the region and screen readers (VoiceOver cannot read a canvas) do not work there. IME composition in fields shows the composed text at the caret on NS, but needs more checks. `M-w` copies the focused component's text, and `C-c C-t` switches one surface to vui.

**Tests**

`test/a2ui-renderer-test.el` covers the choice, the old names, vui when the canvas is unavailable, and, with `a2ui-canvas-unavailable-reason` stubbed to nil: `a2ui-show-surface` mounting the canvas, a new surface shown on the canvas through vui's listener, inline strips with their properties and keys, inline updates, focus, field editing and clicks, a deleted surface, removed text, and switching both ways, in a buffer and inline, with the data model kept. On an Emacs 32 NS frame with the module, a script outside the tests checked the same paths with real canvases on Dec 5, 2026: every strip painted, and both switches worked.

### Canvas renderer: benchmarks

Dec 5, 2026. Two scripts repeat the measurements of the design's prototype (sections 1.1 and 1.2 of the canvas renderer design) against the real layout and module. Each prints a table in the format of its section.

- `benchmarks/a2ui-canvas-bench.el` times the batch cases. Run `make canvas-module`, then `eldev emacs --batch -l benchmarks/a2ui-canvas-bench.el`. Without the module, it says so and exits with status 1. Its surface is the prototype's scene in the basic catalog, laid out at 800 px. The scene has 50 components, 55 draw ops and 36 text runs, and is 646 px tall.
- `M-x a2ui-canvas-surface-bench` in `examples/canvas-surface.el` times the GUI cases on the demo surface, at 1x and 2x. With `A2UI_CANVAS_BENCH` set to a directory, it writes `bench.txt` there and exits. The commentary gives the shell command. The demo surface is 840 by 830 px in 7 strips.

Both scripts byte-compile the a2ui functions in memory first, so the numbers are for byte code, as the prototype's were. The machine is the prototype's: Emacs 32.0.50 (emacs-plus@32, NS, Apple Silicon, `frame-scale-factor` 2.0). The prose font in batch is "Sans Serif 13px". This check did not find out whether this Emacs build has the NS canvas patch. So the GUI table compares with the prototype's stock column. Over four batch runs and two GUI runs, most numbers stayed within 5%. The batch cases that lay out again varied by up to 20%: the warm layout took 0.26 to 0.32 ms.

**Batch (section 1.1), this machine against the prototype**

| Step | Prototype 1x | Here 1x (800x646) | Prototype 2x | Here 2x (1600x1292) |
| --- | --- | --- | --- | --- |
| Layout, cold measure cache | 1.1 to 1.4 ms (29 calls) | 0.5 ms (46 calls) | same | same |
| Layout, warm cache | 0.06 ms | 0.32 ms | same | same |
| Measure all runs, one call each | 0.22 ms (35 runs) | 0.22 ms (36 runs) | same | same |
| Measure all runs, one batched call | 0.21 ms | not in the module | same | same |
| C: full paint, text included | 0.59 ms | 0.63 ms | 0.89 ms | 0.88 ms |
| C: hover (relayout, ops in the damage rect, clipped paint) | 0.09 ms | 0.29 ms | 0.09 ms | 0.30 ms |
| C: hover, the renderer's way (strip ops, paint one 128 px strip) | none | 0.45 ms | none | 0.52 ms |
| C: keystroke in a field (relayout, clipped paint) | 0.07 ms | 0.36 ms | 0.08 ms | 0.38 ms |

**On the real frame (section 1.2), this machine against the prototype's stock column**

Each time covers the work, `canvas-refresh` and `(redisplay t)`. The prototype's whole-surface figures are for one 1600x1442 canvas. The renderer has no whole-surface canvas, so its rows about one are left out.

| Step | Prototype, stock 2x | Here 1x (840x830 device) | Here 2x (1680x1660 device) |
| --- | --- | --- | --- |
| Full paint: lay out, paint and refresh every strip | 36 ms (one canvas, no layout) | 16.6 ms | 36.2 ms |
| Refresh only, every strip | 34 ms (13.5 ms at 1x, 800x721) | 14.5 ms | 32.8 ms |
| Refresh only, one strip | none | 3.1 ms | 5.7 ms |
| Redisplay, nothing changed | 0.05 ms | 0.05 ms | 0.02 ms |
| Hover: repaint and refresh the strip of one Button | 7.3 ms | 2.7 ms | 5.9 ms |
| Data change: lay out, repaint and refresh one strip | none | 4.6 ms | 8.0 ms |
| Keystroke in a field: edit, repaint and refresh its strip | 34 ms (one canvas) | 5.0 ms | 8.5 ms |
| Scroll one line through the strips | 0.4 ms | 1.5 ms | 1.6 ms |
| A 30 Hz timer, full repaint per tick, 60 ticks | 2.09 s | 1.99 s | 2.17 s |
| A 30 Hz timer, one data change per tick, 60 ticks | none | 1.97 s | 1.98 s |

**What got slower than the prototype, and why**

- A warm layout takes 0.32 ms against 0.06 ms. The prototype walked a ready tree of plists with literal strings. The real layout builds its node tree from the A2UI components on every layout. It resolves each prop and binding, parses the Markdown of each Text into spans, and finds labels, check failures and keys through `a2ui-render`. Timed alone, the build is about 60% of a warm layout, placing 25% and emitting the draw list 15%. The scene also has 50 components against 40. The batch hover and keystroke cases lay out again, so they are slower by the same 0.25 ms. Their clipped paints take 0.01 to 0.02 ms, as in the prototype. In the renderer, a hover does not lay out again: it repaints the strip from the last layout.
- Scrolling one line takes 1.5 ms against 0.4 ms. That is mostly a difference in the measurement. The prototype called `scroll-up` ten times on a short buffer and ignored the errors, so some runs did nothing. Here, the prototype's method scrolls in 6 of 10 runs. The prototype also had no mode line, no cursor and no hot-spot maps. With all of that copied, this surface scrolls in 0.46 ms. The example scrolls in every run, alternately up and down, and that costs 1.2 ms a run in the same conditions. This check did not find why a run that scrolls back up costs more.
- The 30 Hz timer with a full repaint per tick takes 2.17 s at 2x against 2.09 s. The canvases here have 21% more device pixels, and each tick lays the surface out. Per device pixel, the refresh is faster than in the prototype: about 12 ns against 14.5 ns at 2x, and 21 ns against 23 ns at 1x.
- A keystroke in a field costs 8.5 ms at 2x. That is faster than the prototype's keystroke on one whole-surface canvas (34 ms), but above the design's estimate of about 7 ms with strips. The hover row shows the strip itself costs 5.9 ms. The other 2.6 ms is Lisp: the command loop and the hidden field buffer, the write to the data model and its checks, a layout of the 41-component demo surface, and the strip ops of all 7 strips, compared with `equal`.

Everything else is as fast as in the prototype, or faster. The cold layout is about twice as fast as the prototype's. Both modules cache font descriptions, and this check did not find the cause. The full paint and the measurements are the same within noise. The conclusions of the design stand: the NS refresh, not the paint or the layout, is most of each frame, and strips keep a hover or a keystroke under 9 ms at 2x.

## Catalogs

v0.1 ships two catalogs: most of the A2UI basic catalog, so existing agents work unchanged, and a small Emacs catalog that is the reason to use this library over a web renderer. The client advertises both in `supportedCatalogIds`.

**Basic catalog mapping** (`https://a2ui.org/specification/v0_9/catalogs/basic/catalog.json`)

| Component | Emacs rendering | v0.1 |
| --- | --- | --- |
| Text | `vui-text`; simple Markdown → faces; `variant` h1–h3 → heading faces | Yes |
| Column, Card | Children stacked; Card adds a thin rule and indent | Yes |
| Row | Children joined on one line; wraps to a column when too wide | Yes |
| List | Column with optional bullets; templates over data | Yes |
| Divider | A rule line in `shadow` face | Yes |
| Button | `vui-button`; `primary` variant in bold | Yes |
| TextField | `vui-field`; multi-line variants open an indirect edit buffer | Yes |
| CheckBox | `vui-checkbox` | Yes |
| ChoicePicker | `vui-select` (single) or checkboxes (multi) | Yes |
| Slider | Numeric field with `-` / `+` keys, range from props | Yes |
| DateTimeInput | Field that opens `org-read-date` | Yes |
| Tabs | Tab titles as buttons; only the selected child rendered | Yes |
| Modal | Child surface in a popup window | Yes |
| Icon | A small glyph table, else the icon name in brackets | Yes |
| Image | Inline image when `display-images-p` and URL is fetchable; else a link | Yes |
| Video, AudioPlayer | Link opened with `browse-url` | Yes (as links) |

**Emacs catalog** (`https://github.com/chazu/a2ui.el/catalogs/emacs/v0.1`)

These reuse A2UI's component and binding model; only the types are new. Each one maps an agent's intent onto something Emacs already does well.

| Component | Props | Rendering |
| --- | --- | --- |
| Section | `title`, `child`, `collapsed` | magit-section style fold with TAB |
| Table | `columns`, `rows` (bound list), `selectable` | vtable, with row selection written to a bound path; a column's `toneKey` colours cells, `display` draws numbers as bars or sparklines |
| Diff | `diff` (unified text), `file`, `selection`, `edited` | `diff-mode` fontification, read-only; optional Accept / Reject actions; per-hunk toggles; Ediff against the file |
| Code | `text`, `language` | Fontified with the language's major mode |
| Picker | `options` (bound list), `value` | Button that opens `completing-read`; writes the choice |
| FileRef | `path`, `line` | Button that visits the file at the line |
| Progress | `value`, `min`, `max`, `label`, `text`, `tone` | A bar of block characters and a percentage or the given text |
| Sparkline | `values` (bound list), `min`, `max`, `label`, `text`, `tone` | One line of `▁▂▃▄▅▆▇█`, a gap for null |
| OrgText | `text` | Org markup rendered with org faces, read-only |
| Markdown | `text` | Block Markdown, read-only: paragraphs, bullet and numbered lists nested by indentation, block quotes, ATX headings and fenced code blocks (in `a2ui-code`, with no inline Markdown). Each line's inline Markdown goes through Text's `a2ui-render-markdown`, so links act as Text's do. `a2ui-render-markdown-blocks` makes one propertized string, and the canvas shows it as a Text node with spans |

The catalog is a JSON Schema file (with matching `$id` and `catalogId`) shipped in the package, so agents can be prompted with it, and the core's validator uses it too.

Chart and Diagram join this catalog as specified in [Charts, diagrams, schema interrupts, shared state and AG-UI tools](#charts-diagrams-schema-interrupts-shared-state-and-ag-ui-tools). Heatmap joins it as specified in [docs/design/canvas.md](docs/design/canvas.md) §3.2; see [Heatmap: built](#heatmap-built).

| Component | Props | Rendering |
| --- | --- | --- |
| Chart | `spec` (Vega-Lite subset), `data` (bound list), `width`, `height`, `title`, `action` | SVG with clickable marks; a canvas hybrid on Emacs 32 when dense or live; a table as text |
| Heatmap | `values` (bound matrix), `min`, `max`, `columns`, `rows`, `width`, `height`, `title`, `action` | A canvas hybrid on Emacs 32; block-averaged SVG elsewhere; shade characters as text. Clicks and RET send `context.cell` |
| Diagram | `source` (DOT), `language`, `width`, `action` | Graphviz SVG with clickable nodes; the source as text |

## Transport layer (a2ui-agui.el)

The AG-UI adapter is an SSE client plus an event reducer: it POSTs a `RunAgentInput`, folds the event stream into a thread, and forwards any A2UI payload it finds to the core. Actions go back as the input of the next run.

**HTTP and SSE**

- A `curl --no-buffer -N` subprocess via `make-process`, POSTing JSON and reading `text/event-stream`. A process filter splits frames on blank lines and parses each `data:` line with `json-parse-string`. This avoids url.el's poor streaming support; `plz` with a `:filter` is an acceptable alternative.
- One process per run. `C-g` in the surface buffer, or `a2ui-agui-abort`, kills it.
- Headers (auth tokens) come from a per-agent config that can read `auth-source`.

**Run state**

```elisp
(cl-defstruct a2ui-agui-agent
  url headers thread-id
  messages        ; transcript as AG-UI message objects
  state           ; shared state doc; STATE_SNAPSHOT replaces, STATE_DELTA patches
  tools           ; frontend tools advertised in RunAgentInput
  session         ; the a2ui-session it feeds
  run-process)
```

**Event reducer**

| Event | Handling |
| --- | --- |
| `RUN_STARTED` / `RUN_FINISHED` / `RUN_ERROR` | Mode-line status; errors to `*a2ui-log*` and the echo area |
| `TEXT_MESSAGE_*` | Accumulated into `messages`; optionally echoed to a host transcript via hook |
| `TOOL_CALL_START` / `ARGS` / `END` | Args deltas concatenated; on END, if the tool is `render_a2ui`, the args are applied to the core |
| `TOOL_CALL_RESULT` | Scanned for an A2UI payload (see below) |
| `STATE_SNAPSHOT` / `STATE_DELTA` | Stored; deltas applied with a small RFC 6902 implementation. Mirrored into the agent's surfaces and shown by `a2ui-agui-show-state`; see [Shared state](#4-shared-state) |
| `MESSAGES_SNAPSHOT` | Replaces `messages` |
| `ACTIVITY_*`, `CUSTOM` | Checked for A2UI payloads; else ignored |
| everything else | Logged, ignored |

**Where A2UI rides**

Two paths, both supported:

1. **Frontend tool (preferred).** The client declares a `render_a2ui` tool in `RunAgentInput.tools` whose argument is a list of A2UI messages. The agent "calls" it; Emacs renders. This is pure AG-UI with no vendor conventions, and it works with any framework adapter that supports frontend tools.
2. **Interception.** For agents built with CopilotKit's A2UI middleware, the adapter recognises A2UI operations inside tool results, activity content or a `CUSTOM` event named `a2ui`, and forwards them. The exact shapes are pinned by fixture tests against the CopilotKit and `@ag-ui/a2ui-toolkit` outputs.

**Sending actions back**

The session's `send-action-fn` starts a new run. For path 1, the action JSON becomes the result of the pending `render_a2ui` tool call, so the agent sees it as the tool's answer. For path 2, it is sent the way the agent's middleware expects; that encoder is a variable (`a2ui-agui-action-encoder`) because it differs between stacks. `sendDataModel` metadata rides in `forwardedProps`.

**Interrupts**

If `RUN_FINISHED` carries an interrupt outcome, v0.1 renders each interrupt as a simple A2UI surface (its message plus approve / reject buttons) and resumes with the `resume` array. That reuses the renderer instead of inventing separate approval UI. Interrupts with a `responseSchema` get a generated form; see [Schema interrupts](#3-schema-interrupts).

## Host integration and public API

In v0.1 each surface gets its own buffer, displayed through `display-buffer` so users control placement with `display-buffer-alist`. Inline surfaces inside another package's transcript are a v0.2 goal, behind the same API.

**User commands**

| Command | What it does |
| --- | --- |
| `a2ui-agui-connect` | Prompt for an agent (from `a2ui-agui-agents`), start a thread |
| `a2ui-agui-send` | Send a user message to the current agent; surfaces appear as it responds |
| `a2ui-agui-abort` | Kill the running run |
| `a2ui-list-surfaces` | tabulated-list of live surfaces; RET to visit, `d` to delete |
| `a2ui-show-log` | Raw protocol log: every message in and out, as pretty JSON |
| `a2ui-replay-file` | Feed a `.jsonl` file of A2UI messages into a local session, no agent needed |

Keys in a surface buffer: TAB / S-TAB between controls, RET to activate, `g` to re-render, `q` to bury, `C-c C-k` to delete the surface and tell the agent.

**Programmatic API (for other packages)**

```elisp
;; Create a session with your own transport
(a2ui-session-create :send-action-fn #'my-send
                     :catalogs '(basic emacs))

;; Feed it messages from anywhere: MCP tool results, ACP, a gptel tool
(a2ui-apply-message session msg)

;; Render a surface into a buffer you own (v0.2: at a marker)
(a2ui-show-surface session "contact_form_1")

;; Extend the Emacs catalog
(a2ui-define-component emacs "Magit" (c surface scope) ...)
(a2ui-define-function emacs "projectRoot" () (project-root (project-current)))
```

**Configuration**

```elisp
(setq a2ui-agui-agents
      '(("local-adk" :url "http://localhost:8000/agent")
        ("work"      :url "https://agents.example.com/run"
                     :headers (("Authorization" . a2ui-auth-from-authinfo)))))
```

The split matters most here: agent-shell, gptel or a home-grown orchestrator can use `a2ui-core` and `a2ui-vui` without ever loading the AG-UI adapter.

## Example: an agent asks for deploy parameters

One full loop through all three layers, using the frontend-tool path. The user asks an agent to deploy a service; the agent needs a target and a replica count before it can act.

1. The user runs `a2ui-agui-send` with "deploy the billing service". The adapter POSTs `RunAgentInput` with the thread's messages and `tools: [render_a2ui]`.
2. The agent streams `RUN_STARTED`, a short `TEXT_MESSAGE_*` ("I need a couple of details"), then a `render_a2ui` tool call whose args stream in as `TOOL_CALL_ARGS` deltas.
3. On `TOOL_CALL_END` the adapter parses the args and applies each message to the core:

   ```json
   {"version":"v0.9","createSurface":{"surfaceId":"deploy_params","catalogId":"https://github.com/chazu/a2ui.el/catalogs/emacs/v0.1"}}
   {"version":"v0.9","updateComponents":{"surfaceId":"deploy_params","components":[
     {"id":"root","component":"Column","children":["env","replicas","diff","go"]},
     {"id":"env","component":"Picker","label":"Environment","options":{"path":"/envs"},"value":{"path":"/form/env"}},
     {"id":"replicas","component":"TextField","label":"Replicas","value":{"path":"/form/replicas"},
      "checks":[{"call":"numeric","args":{"value":{"path":"/form/replicas"},"min":1,"max":20},"message":"1–20"}]},
     {"id":"diff","component":"Diff","diff":{"path":"/plan"}},
     {"id":"go_label","component":"Text","text":"Deploy"},
     {"id":"go","component":"Button","child":"go_label","variant":"primary",
      "action":{"event":{"name":"deploy","context":{"env":{"path":"/form/env"},"replicas":{"path":"/form/replicas"}}}}}]}}
   {"version":"v0.9","updateDataModel":{"surfaceId":"deploy_params","value":{"envs":["staging","prod"],"form":{"env":"staging","replicas":"3"},"plan":"--- a/values.yaml\n+++ b/values.yaml\n..."}}}
   ```
4. The renderer mounts `*a2ui: deploy_params*`: a picker, a validated field, a fontified diff and a Deploy button. The run finishes with the tool call still unanswered.
5. The user picks `prod`, types `5`. Each edit updates `/form/...` locally; no network traffic.
6. RET on Deploy: the core resolves the context and builds `{"action":{"name":"deploy","surfaceId":"deploy_params","sourceComponentId":"go","context":{"env":"prod","replicas":"5"},...}}`.
7. The adapter starts a new run whose messages include that action as the result of the pending `render_a2ui` call. The agent carries on with the deploy and may update the same surface, for example replacing the button with a progress Text.

## Testing

Most of the library is tested without a display or a network, because the core is pure and both the renderer and transport have replayable inputs.

- **Core unit tests** (ERT or buttercup, batch Emacs): JSON Pointer get/set including escapes and relative scopes; each message type; upsert and delete semantics; every v0.1 function; `formatString` parsing edge cases; validation error shapes.
- **Spec conformance fixtures**: the example streams from the A2UI spec and the a2ui-project samples, checked into `test/fixtures/*.jsonl`, replayed through the core with expected final state.
- **Render snapshots**: replay a fixture into a vui-mounted buffer and compare `buffer-string` (plus a face summary) to a golden file. Includes progressive cases: components before root, missing data, dangling child ids.
- **Interaction tests**: drive the rendered buffer with `execute-kbd-macro` (type into a field, RET on a button) and assert the captured outbound action.
- **Transport tests**: recorded SSE streams (`*.sse`) fed into the process filter, split at awkward byte boundaries, asserting the event reducer's state and the A2UI messages forwarded. One recording each from a frontend-tool agent and a CopilotKit A2UI agent.
- **Live smoke test** (manual, CI-optional): the A2UI restaurant-finder sample agent behind an AG-UI endpoint, end to end.

## Risks and open questions

The biggest risks are layout in a text buffer and the unstandardised parts of the A2UI-over-AG-UI binding; both are contained by keeping the core spec-pure and the edges configurable.

| Risk or question | Impact | Mitigation |
| --- | --- | --- |
| Row and nested layouts in a text buffer | Wide rows wrap badly; agents designed for phones look odd | Check vui's layout primitives first; fall back Row → Column under a width threshold; steer agents to the Emacs catalog |
| Re-render cost on each keystroke in large surfaces | Typing lag in long templated lists | Rely on vui reconciliation and keyed children; benchmark a 500-row template in milestone 2 |
| How actions return over AG-UI is not standardised | Works with one stack, breaks with another | Frontend-tool path as default; `a2ui-agui-action-encoder` for others; fixture tests per stack |
| A2UI v1.0 is a candidate | Message or catalog changes | Version-keyed dispatch from day one; track the evolution guide |
| Embedding a surface inside another buffer (agent-shell transcript) | vui demos mount to their own buffer | Done with `vui-mount-inline`; opt-in per host (see the implementation notes) |
| Agent spoofs identity via `agentDisplayName` | User trusts a surface from the wrong agent | Header line shows the configured agent name, not the theme field, unless the user opts in |
| Untrusted URLs in Image, Video, `openUrl` | Unexpected network access | Ask before fetching or opening external URLs; allowlist per agent |

**Open questions**

- Should the Emacs catalog be one catalog, or `basic` plus an extension? A2UI negotiates by catalog id, so mixing needs a decision.
- Does vui expose enough of widget.el for multi-line fields and inactive buttons, or do those need small upstream patches?
- Is ACP (agent-shell) a better second transport than MCP for the people most likely to use this?

## Milestones

Four milestones, each ending in something a user can run; the first needs no agent at all.

1. **Core + replay.** `a2ui-core.el` complete for v0.9 messages, pointers, functions and validation; `a2ui-replay-file` renders spec fixtures with Text, Column, Row, Card, Button, TextField and CheckBox.
   - Done when: the spec's contact-form stream renders, edits update the data model, and the button emits the correct action into the log.
2. **Full basic catalog subset + render tests.** Remaining v0.1 basic components, list templates with relative scopes, checks and disabled buttons, golden-file and interaction tests, a 500-row performance check.
   - Done when: every "Yes" row in the basic catalog table passes its snapshot test.
3. **AG-UI transport.** SSE client, event reducer, frontend-tool path, actions as tool results, interrupts as surfaces, recorded-stream tests.
   - Done when: the deploy example runs end to end against a real AG-UI agent.
4. **Emacs catalog + first release.** Section, Table, Diff, Code, Picker, FileRef, OrgText; the catalog JSON Schema published; docs and a demo GIF; MELPA submission.
   - Done when: an agent prompted with the Emacs catalog produces a surface that uses at least three of its components.

After v0.1: inline surfaces at a marker for agent-shell and gptel, an MCP adapter, Tabs and Modal, and the interception path for CopilotKit-style agents if it isn't already covered.

## Implementation notes

Findings from milestone 1 that refine the design above.

- **vui version.** The renderer needs vui.el from MELPA (the 2026 snapshot); the `1.4.0` tag on MELPA-stable predates the external-update API it uses. Eldev pulls from `melpa-unstable`.
- **Rows.** vui's `hstack` cannot set multi-line children side by side, but `vui-flex :wrap` can, by composing the row as text: buttons keep working, editable widgets do not. So a Row is laid out with `vui-flex` (wrapping when too wide), unless something under it is a TextField, CheckBox or ChoicePicker, in which case it stacks as a Column. A justified row of one-line children uses an unwrapped flex, since vui ignores `:justify` when wrapping. The contact form's name row stacks; the spec's track list and data grid stay side by side.
- **Checks.** The v0.9 schema wraps a check as `{condition, message}`, but the spec's own contact-form example puts `call`/`args` on the rule itself. Both shapes are accepted.
- **Outbound messages.** `send-action-fn` receives the whole client-to-server envelope (`{"version", "action"}` or `{"version", "error"}`) plus metadata, so validation errors reach the agent the same way actions do.
- **Versions.** `v0.9` and `v0.9.1` share a handler; the wire format is the same. A message without `version` is treated as v0.9.
- **Regex.** `regex` checks and `validationRegexp` use JavaScript syntax; a translator covers classes, shorthand escapes, groups, alternation, quantifiers and anchors. Lookaround is reported as an error.
- **One package for now.** Eldev builds a single package from `a2ui.el`, so only it carries `Package-Requires`. Splitting into `a2ui-core` / `a2ui-vui` packages is a MELPA-recipe decision for milestone 4.

Milestone 2:

- **Conformance fixtures.** The 44 examples from the spec's basic catalog (`test/fixtures/examples/`) and one fixture per v0.1 component (`test/fixtures/catalog/`) each get a snapshot test: buffer text plus a summary of the `a2ui-*` faces, against `test/golden/`. Only `37_native-grid`, which uses custom components, may report errors. `A2UI_UPDATE_GOLDEN=1 eldev test` rewrites the goldens.
- **Failures wait until touched.** An input's failing checks stay hidden until the user edits it, or until a Button's checks block a submit, which reveals them all. A fresh form no longer opens covered in "required" errors.
- **Inputs.** Single ChoicePicker is a `vui-select` (completing-read); multiple selection is a checkbox per option, laid out in a row for `chips`. Slider is `[-] [value] [+]` with a gauge: `-`/`+` (or arrow keys) on the value step by about a twentieth of the range and RET reads an exact number, clamped. A typed field was avoided because a re-render would rewrite partial input such as `0.`. DateTimeInput is a button that opens `org-read-date` and writes `YYYY-MM-DD`, `HH:MM:SS` or `YYYY-MM-DDTHH:MM:SS` (local time, no zone, like a browser's `datetime-local`), honouring `min`/`max`. `longText` shows the text with an Edit button that opens an `a2ui-edit-mode` buffer (C-c C-c saves, C-c C-k cancels).
- **Media.** Image, Video and AudioPlayer render as links (`a2ui-open-url`: http(s) only, confirmed first). Inline images remain "later".
- **Performance.** `benchmarks/a2ui-bench.el` renders N templated rows of Text plus TextField and types into one. Measured on Emacs 31.1: 500 rows (1000 lines) take ~30 ms to render first and ~60–70 ms per keystroke; 1000 rows take ~90 ms and ~155 ms. Building the vnodes is ~10 ms per 500 rows and linear; the rest is vui's reconciliation, so a per-row memoized component is the lever if long surfaces need it. *Update (0.1.2):* a memoized row doesn't help, since vui patches in place only at the root and otherwise erases and rewrites the buffer, inserting every widget again. Instead each view records the data paths its render read (`a2ui--read-function`), and a keystroke in a TextField renders a view again only when the view reads the edited path (apart from that field's own value and checks), the field's shown failures change, or a templated list over the path changes size. Typing into the 1000-row list takes ~1 ms; when a Text mirrors the field (the benchmark's mirrored run), the full render remains, ~60 ms at 500 rows and ~135 ms at 1000.

Milestone 3 (AG-UI transport, `a2ui-agui.el`):

- **The ecosystem already fixes the A2UI-over-AG-UI binding**, so the transport follows it rather than the sketch above. The frontend tool is `render_a2ui` with the AG-UI toolkits' schema, `{surfaceId, components, data}`, not a list of A2UI messages; the client turns a call into createSurface / updateComponents / updateDataModel. Args holding `a2ui_operations` or `messages` arrays are accepted too.
- **Three ways in.** (1) `render_a2ui` calls, applied on TOOL_CALL_END. (2) `ACTIVITY_SNAPSHOT` / `ACTIVITY_DELTA` with activityType `a2ui-surface` and `content.a2ui_operations`, as the AG-UI A2UI middleware emits; snapshots are cumulative and resend createSurface, which the client skips for existing surfaces. Status-only snapshots (`building`, `retrying`, `failed`) become transcript lines. (3) Tool results whose content is `{"a2ui_operations": [...]}`. The toolkits' basic catalog id (`…/v0_9/basic_catalog.json`) is an alias of the basic catalog.
- **Actions.** AG-UI requires every frontend tool call to be answered before the thread continues, so an open render is answered `{"status":"rendered","surfaceIds":[…]}` before anything new joins the history. A user action is then written as the middleware would write it: an assistant `log_a2ui_event` tool call plus a tool result `User performed action "deploy" on surface … Context: {…}`. Behind that middleware, set `a2ui-agui-action-encoding` (or an agent's `:action-encoding`) to `forwarded-props` to send `forwardedProps.a2uiAction.userAction` instead. `sendDataModel` rides as `forwardedProps.a2uiClientDataModel`.
- **Capabilities** go where CopilotKit puts them: context entries for the catalog list ("A2UI catalog capabilities"), a usage guide for `render_a2ui`, and the component schema (`a2ui-agui-advertise-schema`), plus `forwardedProps.a2uiCatalogAvailable`.
- **Self-correction.** A render that fails validation is answered with `{"status":"failed","errors":[…]}` in an immediate follow-up run, up to `a2ui-agui-render-retries` (2) times in a row. The core now sends validation errors about incoming messages every time; only render-time errors are reported once.
- **Interrupts** become a surface with Approve / Reject; the run resumes with `resume: [{interruptId, status: "resolved", payload: {approved: bool}}]` once every interrupt has an answer.
- **curl.** The URL and headers go to `curl --config -` on stdin, so tokens stay out of `ps`; the body goes through a private temp file. `--fail-with-body` turns HTTP errors into a status line with the server's message. A stream that closes without RUN_FINISHED is reported as truncated. `*_CHUNK` events are expanded into start/content/end.
- **Test agents** live in `examples/agents/`: `deploy_agent.py` (scripted, on the official `ag-ui-protocol` SDK) plays the deploy example including a prod-deploy interrupt; `llm_agent.py` bridges AG-UI to OpenAI chat completions with the client's tools and context; `drive-deploy.el` plays the user in batch Emacs and can record each run's SSE stream. Every RunAgentInput it sent validated against the AG-UI 1.0 JSON Schema (`spec/1.0/schema.json`). The recordings are `test/fixtures/agui/scripted/`; `middleware.sse` follows the middleware's documented event shapes.

Milestone 4 (Emacs catalog and release prep):

- **One superset catalog.** `https://github.com/chazu/a2ui.el/catalogs/emacs/v0.1` holds the basic components plus Section, Table, Diff, Code, Picker, FileRef and OrgText, so one surface can mix them. Tabs and Modal are left out until the renderer draws them, so agents are never offered what only renders as a placeholder. `catalogs/emacs/catalog.json` is generated by `scripts/build-emacs-catalog.py` from the basic catalog. In code the catalog *extends* `basic` (`:parent`): it inherits the basic functions and renderers, and `a2ui-session-top-catalogs` describes only it, since the basic catalog is inside it. Loading `a2ui-emacs` adds it to `a2ui-default-catalogs`.
- **Digests, not schemas.** `a2ui-catalog-digest` writes a line per component (`TextField: label:str value?:str variant?:longText|...`) plus the functions, from the schema; a component may carry its own `x-a2ui-digest` line, as every Emacs component does, to explain behaviour in a few words. The basic digest is ~670 tokens and the Emacs one ~875, against ~4,400 and ~5,500 for the JSON. AG-UI runs now send the digest (`a2ui-agui-catalog-detail`, `schema` restores the middleware's format), and `render_a2ui` defaults to the most capable catalog.
- **Components.** Section folds with RET or TAB, keeping its state in the data model when `collapsed` is bound and in renderer-local state otherwise. Table renders through `vui-table`; selection writes `rowKey` values (or indices), and `rowAction` resolves its context against the row, so an agent can say `{"path": "name"}` once for every row. Diff, Code and OrgText are fontified in a temp buffer by the right major mode with mode hooks delayed (no language servers), cached; Code only trusts a listed language or a major mode derived from `prog-mode`, `text-mode` or `conf-mode`, so an agent cannot toggle an arbitrary `*-mode`. OrgText strips the markup Org hides, leaving the prose with Org's faces. FileRef resolves relative paths against the session's new `directory`.
- **Release prep.** GPL-3.0 LICENSE, README, CHANGELOG, Maintainer/SPDX headers, a GitHub Actions matrix (Emacs 29.1–snapshot) on Eldev, and a MELPA recipe in `recipes/a2ui` (`:files (:defaults "catalogs")`). The package tarball holds the six libraries and both catalogs; installed with `package-install-file` into a clean Emacs it finds its catalogs and renders `examples/code-review.jsonl`. `while-let` (Emacs 30) was replaced to keep the 29.1 minimum honest.
- **Done-check, against Claude.** `examples/agents/claude_agent.py` bridges AG-UI to the Claude Code CLI (`claude -p`, tools, settings and hooks off): the client's context becomes the system prompt and a structured `{say, render?}` reply becomes a real `render_a2ui` call. `examples/agents/drive-catalog.el` asks for a reviewable change without naming components, counts the Emacs component types drawn, then presses Approve. With the first digest Sonnet used only Diff (and Text, TextField): the digest said how each component works but not when to reach for it. After adding a purpose to each Emacs line and the catalog's description as a header (~80 tokens), two runs out of two used Diff, Section and OrgText, rendered valid on the first try, and answered the Approve action by updating the same surface. A run cost about $0.01–0.03 after the first ($0.20, cache creation).
- **Open (at the time):** the demo GIF and MELPA submission; the GIF was made later (see below).

Host integrations (after milestone 4):

- **One tool layer.** `a2ui-tools.el` defines render_a2ui, update_a2ui, a2ui_catalog and a2ui_await_action once. A *host* is a conversation's session plus an optional DELIVER function; a button press goes to a waiting a2ui_await_action first, then to DELIVER, else it is queued for the next await. Results are compact JSON (`{"status":"shown",...}` or `{"status":"invalid","errors":[...],"hint":...}`), and the catalog digest is fetched on demand (`a2ui-tools-catalog-in-description` puts it in the description instead). The four tool definitions cost under 3 KB. The AG-UI client now reuses the layer's render conversion and action text.
- **gptel** (`a2ui-gptel.el`): native `gptel-make-tool` tools, `:async` so a2ui_await_action can wait without freezing Emacs; gptel decodes arguments to plists, which `a2ui-tools-from-lisp` turns into the core's hash tables. Presses are typed into the chat buffer and sent (after any request in flight). Verified against gptel's own argument mapping in tests, and live with Ollama's qwen2.5-coder 7B: the tool loop, errors and retries worked, but the model nested components and later wrote tool calls as text; a capable model is needed for the full round trip.
- **MCP** (`a2ui-mcp.el`): a Streamable-HTTP MCP server on 127.0.0.1 with plain JSON responses, one endpoint per host (`/mcp/TOKEN`), Origin checked against DNS rebinding. Because Emacs owns the socket, a2ui_await_action holds its HTTP response until the user acts, which is how a terminal agent learns of presses. Verified live with Claude Code 2.1 (`claude -p --mcp-config`) and Codex 0.163 (`codex exec`; it needs `default_tools_approval_mode = "approve"` since exec never prompts).
- **agent-shell** (`a2ui-agent-shell.el`): an `agent-shell-mcp-servers` entry whose url lambda (run in the shell buffer when it starts) makes that shell's host and endpoint; presses become the shell's next prompt via `agent-shell-insert`, or its prompt queue when busy. A permission responder approves `mcp__a2ui__*` tools only, chained before any existing one. Verified live in batch Emacs: a real agent-shell running claude-agent-acp drew the surface, the Approve press arrived as a prompt, Claude answered. Codex through agent-shell's codex-acp is expected to work the same way but was not run.
- **Repairs.** Models, small ones especially, wrap props in a `props` object and write children inline; `a2ui-tools-normalize-components` hoists them into the flat list before validation.

Completing the design (after host integrations):

- **Tabs** keep the selected tab as view state, like a Section without a binding, so switching sends nothing; titles are buttons and `<left>`/`<right>` on a title step through them. View state moved from `a2ui-emacs` into the renderer (`a2ui-vui-local`).
- **Modal.** Any Button that is some Modal's `trigger` opens that Modal's content in a popup buffer (`*a2ui: SURFACE/MODAL*`, shown with `a2ui-vui-modal-display-action`); the press sends nothing, since the agent didn't ask to hear about it. The spec's movie card lists the trigger in its content *and* in the Modal, so a Modal draws its trigger only when no other component shows it; a trigger that isn't a Button gets an `[Open]` button beside it. The popup re-renders with the surface and edits in it write the same data model. Both are now in the Emacs catalog, with digest lines saying how they behave.
- **Images** show inline in graphical frames: `data:` URLs at once, http(s) images after a `show` button asks (or at once with `a2ui-vui-inline-images` t, or for hosts in `a2ui-vui-image-hosts`). Fetches are async, capped at `a2ui-vui-image-max-bytes`, cached by URL, and must decode as an image; anything else stays a link.
- **`a2ui-list-surfaces`** lists the live surfaces of every session the renderer knows. Deleting a surface (there or with `C-c C-k`) now ends any `a2ui_await_action` waiting on it with `{"status":"closed"}`, which is how a tool host's agent is told; AG-UI has no message for it.
- **Stricter validation, from live runs.** Through OpenRouter, Qwen3-Coder wrote `"action": {"event": "decide"}` and `{"bind": "/reason"}`. Both passed validation and gave a button that did nothing, or sent `{"bind": …}` as the value. Action-typed props are now checked (`event.name` a string, `context` an object of dynamic values; or `functionCall.call`), and so is every `Dynamic*` prop: an object must be `{path}` or `{call}`. With those errors Qwen fixes its surface and completes the round trip.
- **gptel details.** gptel marks every object argument `additionalProperties: false`, which would forbid any key in `render_a2ui`'s free-form `data`. The gptel adapter passes such arguments as JSON text and parses them back. gptel also has no open request while tools run, so "busy" now checks `gptel--fsm-last` as well. Otherwise a press during a tool call could start a second request. `a2ui_await_action` returns at once, rather than waiting out its timeout, for a surface that doesn't exist or whose last render failed. A model that calls render and await together in one turn then learns of the failure.
- **Live results.**
  - gptel via OpenRouter: Claude Haiku 5.5 passed on both paths, carrying the bound reason. Qwen3-Coder passed after self-correcting. GPT-4o-mini finished one run in two.
  - agent-shell with Claude Code: the earlier review prompt passed again. A release review asking for tabs and a rollback Modal got Tabs, Modal, Table, Diff and OrgText, valid on the first try, and the Approve press came back as the next prompt.
- **Inline surfaces.** vui's `vui-mount-inline` renders a component into a managed region of any buffer, which is the marker-based mounting the risk table asked to prototype.
  - `a2ui-vui-insert-surface` mounts a framed, live surface view there; it re-renders with the surface like modals do.
  - widget.el refuses every edit outside a field once a buffer has widgets, which would freeze a chat. An advice on `widget-before-change` lets edits through in buffers with inline surfaces, unless they touch a surface's own text.
  - Caller properties (`gptel ignore`) are put back on the region after every render, from the view's `:on-mount`/`:on-update`.
  - A session's new `display-fn` decides where new surfaces go.
  - gptel (`a2ui-gptel-inline-surfaces`) draws them below the response once it ends. If the model is waiting in `a2ui_await_action`, its response cannot end, so pending surfaces open in their own buffers.
  - agent-shell (`a2ui-agent-shell-inline-surfaces`) draws them above the prompt on `turn-complete`, between plain newlines, because the transcript and prompt are read-only. It then moves `comint-last-prompt` past them.
  - Live: Haiku through gptel drew the form in the chat, and the press inside it went back as the next message. Claude through agent-shell drew a review above the prompt, and the Approve press inside the shell came back as the next prompt.
- **Demo GIF.** `scripts/demo-gif.el` drives the real renderer through `examples/code-review.jsonl` in batch Emacs: a blocked Merge, unfolding Context, picking a reviewer, and the action going out. Each step's text, cursor, echo area and a class for each character's faces are recorded. `scripts/demo-gif.py` draws them as an Emacs window and ImageMagick makes `docs/demo.gif`. It needs no display, so the GIF can be rebuilt whenever the renderer changes. `scripts/example-gifs.el` records the examples the same way, scrolling the rollout's tall surface like a window, into `examples/images/`.
- **Tones, gauges and visibility.** Building the rollout example meant drawing bars and sparklines as text and adding and removing components to show a card, so these became catalog features.
  - `tone` (`success`, `warning`, `error`, `muted`) maps to faces inheriting `success`, `warning`, `error` and `shadow`, so it follows the user's theme. Text, Progress and Sparkline take it as a prop; a Table column names the row field holding each cell's tone (`toneKey`).
  - A Table column's `display` draws a number as a bar (`min`..`max`, 0..1 by default) or an array as a sparkline. The agent sends numbers, not glyphs.
  - Any component takes `visible`, usually bound. A hidden component renders as nil, and containers drop nil children, so it takes no room. A2UI v0.9 has no such property: `visible` and `tone` are in the Emacs catalog's schema only, and a basic-catalog renderer would ignore them.
- **Diff hunks and Ediff.** With a `selection` binding, each hunk gets a toggle and the chosen indices are written there, unset meaning all; hunks left out are dimmed. When `file` exists, `[Ediff]` compares it with the selected hunks applied, using a small applier that finds moved lines nearby as `patch` does. Neither buffer is the file, which is never changed. When Ediff quits, an edit to the proposed copy is written to the `edited` binding as a unified diff from `diff -u`, and the Diff shows it. The agent reads both bindings through its Accept action's context, like any other value.
- **Knowing when an agent waits.** A host's waiters change only through `a2ui-tools--set-waiters`, which keeps a list of waiting hosts and runs `a2ui-waiting-change-hook`; a new wait also runs `a2ui-waiting-functions`. `a2ui.el` uses them for a mode line construct in `global-mode-string` and a message, or a desktop notification, when the surface isn't visible. A wait whose client has gone (MCP) isn't counted. AG-UI interrupts don't go through `a2ui_await_action`; since the schema-interrupts story they are counted through `a2ui-waiting-add` (see [Schema interrupts](#3-schema-interrupts)).
- **Recall with data.** `recall_a2ui` takes `data`, whose top-level keys replace the saved ones, so recalling and filling in a saved UI is one call. The saved file is not changed.
- **Still open:** MELPA submission, once the repository is public.


## Charts, diagrams, schema interrupts, shared state and AG-UI tools

Nov 15, 2026 · spec for the next stories. Schema interrupts (part 3) and the external waits of the groundwork are built; see [Built](#schema-interrupts-built). So are the AG-UI frontend tools (part 5); see [Built](#ag-ui-frontend-tools-built). So is the Chart (part 1), with the validators, `EXTRA` and JSON helpers of the groundwork; see [Built](#chart-built). So is the Diagram (part 2), with the late errors of the groundwork; see [Built](#diagram-built). So is the shared state (part 4), with the reserved paths of the groundwork; see [Built](#shared-state-built). All five parts are built.

This section specifies five additions. Later stories implement exactly what it says. Each part gives the JSON shapes, what is supported and what is refused, the error the agent receives, and the limits and fallbacks. Where it disagrees with an earlier section, this section wins.

1. **Chart** (`a2ui-chart.el`): a Vega-Lite subset drawn as SVG in Lisp.
2. **Diagram** (`a2ui-diagram.el`): Graphviz `dot` source drawn by a sandboxed `dot` process.
3. **Schema interrupts** (`a2ui-agui.el`): an interrupt's `responseSchema` becomes a form.
4. **Shared state** (`a2ui-agui.el`): a state viewer, and the state mirrored read-only into surfaces.
5. **AG-UI frontend tools** (`a2ui-agui.el`): update, save, list and recall over AG-UI.

### Groundwork

Several parts need the same small additions. Each lands with the first story that uses it.

| Addition | File | Behaviour |
| --- | --- | --- |
| `(a2ui-define-validator CATALOG TYPE (COMPONENT PATH) BODY...)` | `a2ui-core.el` | Registers a check for one component type in a new `validators` slot of `a2ui-catalog`, found through the catalog's ancestors as functions are. `a2ui--validate-component` calls it after its generic checks, with the component and its path (`/components/N`). BODY returns a list of `(PATH . MESSAGE)`. As today, a component with errors is not stored, and each error is sent as `VALIDATION_FAILED`. |
| `(a2ui-dispatch-action SURFACE COMPONENT &optional SCOPE EXTRA)` | `a2ui-core.el` | EXTRA, an object, is merged into the resolved context after resolution, and its keys win. It is never resolved, so a datum holding a `"path"` key stays data. |
| `a2ui-json-equal`, `a2ui-json-copy` | `a2ui-core.el` | Moved from `a2ui-agui--json-equal` and `a2ui-agui--json-copy`, which stay as aliases. |
| `reserved-paths` slot of `a2ui-session`, and `a2ui-change-path` | `a2ui-core.el` | Data paths the agent and the user may not write. See [Shared state](#4-shared-state). |
| `(a2ui-waiting-add KEY SESSION SURFACE-ID)`, `(a2ui-waiting-remove KEY)` | `a2ui-tools.el` | Waits that are not `a2ui_await_action`. See [Schema interrupts](#3-schema-interrupts). |
| Late errors | `a2ui-tools.el`, `a2ui-agui.el` | Errors reported after a tool call has returned. See [Diagram](#2-diagram). |

**Images with hotspots.** Chart and Diagram both show an SVG image with clickable areas, built the same way so the areas line up on Emacs 29 and later:

- The image is created with `:scale 1` and no `:width`, `:height`, `:max-width` or `:max-height`. The SVG itself carries the wanted size in device pixels: the logical size times `(image-compute-scaling-factor image-scaling-factor)`. Emacs 30 recomputes `:map` from `:original-map` only by the ratio of the shown size to the unscaled size. Here that ratio is 1, so the map stays as given, and Emacs 29 uses it as given. Map coordinates are therefore the SVG's own pixels.
- Every area of a Chart has the hotspot id `a2ui-chart`, and every area of a Diagram `a2ui-diagram`. Each area's plist holds `help-echo` (its tooltip text) and `pointer hand`. The image string's keymap binds `[a2ui-chart mouse-1]` (or `[a2ui-diagram mouse-1]`). The command hit-tests `(posn-object-x-y (event-start EVENT))` against the cached geometry, topmost area first, to find what was clicked. One binding per image, rather than one per hotspot, keeps the keymap small at 5,000 marks.
- The image is the label of a `vui-button` with `:no-decoration t`, so TAB reaches it and its `:keymap` carries the keys given below. The label text is `[chart TITLE HASH]` (or `[diagram HASH]`) with the image as its `display` property, as Image does, so vui redraws it when the image changes.

### 1. Chart

A chart drawn from a subset of Vega-Lite, a grammar models already write well. It lives in the Emacs catalog, in a new file `a2ui-chart.el` that `a2ui-emacs.el` requires, so it renders wherever the catalog is offered. The SVG is built in Lisp with `svg.el` and shown with `create-image`. Nothing external runs, nothing is fetched, and nothing in the spec is evaluated.

**Properties**

| Prop | Schema | Meaning |
| --- | --- | --- |
| `spec` (required) | `{"type": "object"}`, a literal only | The Vega-Lite subset below. |
| `data` | `DynamicValue` | An array of row objects, usually `{"path": ...}`. When it resolves to an array, even an empty one, it wins over `spec.data.values`. |
| `width` | `DynamicNumber` | Pixels, clamped to 100–2000. By default, the width of the window showing the surface. |
| `height` | `DynamicNumber` | Pixels, clamped to 80–1500. By default, half the width, clamped to 160–400. |
| `title` | `DynamicString` | Shown above the plot. It wins over `spec.title`. |
| `action` | `Action` | Sent when a mark is clicked or RET is pressed on it. See [Interaction](#chart-interaction). |

`spec` is literal for two reasons. The core treats an object in a `Dynamic*` prop as a binding or a function call, so a spec object cannot be dynamic. A literal spec can also be checked in full when it arrives. To change it, the agent sends the component again with `update_a2ui`. What moves is the data.

The default width is the body width in pixels of the window showing the surface's buffer: `get-buffer-window` in the selected frame, else the selected window. It is less the indent and two columns, and at most 1200. When no window shows the surface (batch, or before display), it is `(a2ui-vui-width - indent) × frame-char-width`. The width is computed on every render, so `g` after a resize refits the chart.

```json
{"id": "latency", "component": "Chart", "title": "p95 latency",
 "data": {"path": "/latency"},
 "spec": {"mark": {"type": "line", "point": true},
          "encoding": {"x": {"field": "t", "type": "temporal", "title": "Time"},
                       "y": {"field": "ms", "type": "quantitative", "title": "ms"},
                       "color": {"field": "pod", "type": "nominal"}}},
 "action": {"event": {"name": "inspect", "context": {"service": {"path": "/service"}}}}}
```

**Spec keys.** A spec has `mark` or `layer`, never both, as in Vega-Lite.

| Key | Accepted |
| --- | --- |
| `mark` | A mark name, or `{"type": name, ...}` with the mark properties below |
| `encoding` | The channels below |
| `layer` | 1 to 4 unit specs, each `{mark, encoding?, transform?}`. They share the chart's data and scales. There is no nesting. |
| `data` | `{"values": [row objects]}` only. The `data` prop wins over it. |
| `transform` | An array of `{"filter": predicate}` |
| `title` | A string, or `{"text": string}` |
| `width`, `height` | A number, or `"container"` (the default size). The props win. |
| `$schema`, `description`, `name` | Accepted and not used, since they do not change the drawing |

In a layered spec, the top-level `encoding` is shared: each layer's channels are merged over it, channel by channel, as in Vega-Lite. The top-level `transform` runs first, then the layer's.

**Marks.** `bar`, `line`, `area`, `point`, `rect` (heatmap cells) and `rule`. Mark properties:

| Property | Marks | Meaning |
| --- | --- | --- |
| `type` | all | The mark name |
| `color` | all | A theme colour name: `success`, `warning`, `error`, `muted`, or `category1` to `category8` |
| `opacity` | all | 0 to 1. Defaults: area 0.7, point 0.8, the rest 1. |
| `filled` | point | Fill the circle. Default false, an outline. |
| `size` | point | Area in px². Default 30. |
| `strokeWidth` | line, rule, point | Pixels. Default 2 for line, 1 for rule and point. |
| `point` | line, area | `true` draws a point at each vertex |
| `tooltip` | all | `true` puts every field of the datum in its tooltip, not just the encoded ones |

**Channels.** `x` and `y` (all marks), `x2` and `y2` (rule and rect only), `color`, `size` (point only), and `tooltip` (a field definition or an array of them). A channel definition may hold these properties:

| Property | Accepted |
| --- | --- |
| `field` | A string. Dots reach into nested objects, as in Vega-Lite, and `\.` is a literal dot. Not needed with `aggregate: "count"`. |
| `type` | `quantitative`, `temporal`, `ordinal`, `nominal`. When omitted, the Vega-Lite defaults apply: quantitative with `aggregate` or `bin`, temporal with `timeUnit`, otherwise nominal. |
| `aggregate` | `count`, `sum`, `mean` (and its alias `average`), `min`, `max`. The layer's rows are grouped by every non-aggregated field in it, tooltip fields included, as in Vega-Lite. |
| `bin` | `true` (at most 10 bins) or `{"maxbins": N}` with N from 2 to 100. Bin edges are steps of 1, 2 or 5 × 10ᵏ. |
| `timeUnit` | `year`, `yearmonth`, `yearmonthdate`, `yearmonthdatehours`, `month`, `date`, `day`, `hours`, each also with a `utc` prefix |
| `title` | The axis or legend title. `axis.title` and `legend.title` win over it. |
| `scale` | `{"domain", "zero", "type"}`, described below |
| `axis` | `{"title": string or null}`, or `null` for no axis |
| `legend` | `{"title": string or null}`, or `null` for no legend |
| `sort` | Band (ordinal or nominal) `x` and `y` only: `"ascending"`, `"descending"`, `null` (data order), an array of values in order, or `"x"`, `"-x"`, `"y"`, `"-y"` to sort by the other channel's value |
| `stack` | On the quantitative channel of `bar` and `area`: `"zero"` (the default when `color` splits the marks) or `null`/`false`, meaning overlaid areas and overlapping bars |
| `datum` | On `x`, `y`, `x2` and `y2` of a `rule` only: a constant number, or an ISO 8601 date for a temporal axis. Use it for thresholds. |
| `value` | On `color` only: a theme colour name, as for the mark's `color` |

`timeUnit` is cheap, so it is in. It truncates with `decode-time` and `encode-time` in `a2ui-time-zone` (nil means local time), or in UTC with the `utc` prefix. `month`, `date`, `day` and `hours` are cyclic and draw as an ordinal axis: Jan–Dec, 1–31, Sun–Sat and 0–23. The others draw as a time axis.

`scale` takes three keys:

- `domain`: `[min, max]` for a quantitative or temporal scale (dates as ISO strings or epoch milliseconds), or the array of values for a band, in order.
- `zero`: as in Vega-Lite, true by default for an unbinned quantitative `x` or `y` with no `domain`, and false otherwise. A log scale ignores it.
- `type`: `linear` or `log` for quantitative, `time` for temporal, and `band` for ordinal and nominal, or for the categories of a quantitative `x` or `y` of a bar or rect. A type that does not suit the field's type is an error.

**Mark rules.**

- Bars are vertical when `x` is the band and horizontal when `y` is, as in Vega-Lite. A bar on two continuous axes is `max(2, min(20, plot width / (2 × distinct x)))` pixels wide, centred on its value.
- A `rect` needs `x` and `y` as bands (ordinal, nominal, a cyclic `timeUnit`, or binned quantitative), or continuous extents through `x2` and `y2`.
- A `rule` takes `x` alone (a vertical line across the plot), `y` alone (a horizontal line), `x`, `y` and `x2` (a horizontal segment), `x`, `y` and `y2` (a vertical one), or all four.
- Lines break at invalid values. An area fills down to zero, or to the series below it when stacked.
- When `color` is a quantitative field, it uses the sequential ramp described below and has a gradient legend.

**Transforms.** Only `{"filter": P}`, where P is one field predicate, or `{"and": [P...]}`, `{"or": [P...]}` or `{"not": P}` built from them. A field predicate is `{"field": F}` plus exactly one of these:

- `equal`: JSON equality, comparing times when the field is temporal.
- `lt`, `lte`, `gt`, `gte`: numbers by value, ISO dates as times, other strings lexicographically.
- `range`: `[lo, hi]`, inclusive, either end `null`.
- `oneOf`: an array of values.
- `valid`: `true` keeps rows whose field is neither null nor NaN.

A string predicate is a Vega expression, and expressions are never evaluated.

**Data.**

- Rows are objects. Values a channel cannot use are skipped, row by row:
  - a missing or null field;
  - a non-number on a quantitative channel;
  - a value that does not parse as a time (ISO 8601 or epoch milliseconds) on a temporal channel;
  - a value of 0 or less on a log scale.

  A caption under the chart says so ("4 rows without valid values not drawn"). This is not an error, as in Vega-Lite.
- Which rows are drawn: the `data` prop's when it resolves to an array, even an empty one, so the bound path wins. While it resolves to nil (the data has not arrived), the rows are `spec.data.values`, which an agent can use as initial data. With neither, the chart shows "Waiting for data…" in `shadow`. This is progressive rendering, not an error. A `data` that resolves to anything else (a string, an object) is a render-time error: `Chart data must be an array of row objects`.

**What the action sends.**

- The datum of a mark is its row, unchanged, when the layer has no aggregation.
- An aggregated mark's datum holds its group-by fields plus the results, named `op_field` as in Vega-Lite (`sum_bytes`, `mean_ms`), with `count` for a count.
- A binned field gives `field` (the bin start) and `field_end`.
- A field with a `timeUnit` gives the truncated time as an ISO 8601 string.

#### Chart validation

A literal spec is checked when the component arrives, through `a2ui-define-validator`, so the agent gets every error in the same reply as its render. Anything outside the subset is an error naming what is supported, and nothing is silently ignored. Paths continue the component's path, for example `/components/3/spec/encoding/x/aggregate`. The messages:

| Case | Message |
| --- | --- |
| Unknown top-level key | `Chart spec key "facet" is not supported; use mark or layer, encoding, data, transform, title, width, height` |
| Both `mark` and `layer`, or neither | `A chart spec has either mark or layer` |
| `layer` too long, nested or malformed | `layer holds 1 to 4 specs, each {mark, encoding, transform}; nested layers, facet, concat and repeat are not supported` |
| A layer with its own `data` | `Layers share the chart's data; move data to the top level or the data prop` |
| Unknown mark | `Mark "arc" is not supported; use bar, line, area, point, rect or rule` |
| Unknown mark property | `Mark property "interpolate" is not supported; use type, color, opacity, filled, size, strokeWidth, point or tooltip` |
| Unknown channel | `Encoding channel "theta" is not supported; use x, y, x2, y2, color, size or tooltip` |
| Channel on the wrong mark | `size works only with point marks`; `x2 and y2 work only with rule and rect marks`; `datum works only on the position channels of a rule` |
| Missing position channel | `A bar needs x and y` (and so on for each mark; a rule needs x or y) |
| Unknown channel property | `Encoding property "format" is not supported; use field, type, aggregate, bin, timeUnit, title, scale, axis, legend, sort, stack, datum or value` |
| A `field` missing where needed | `x needs a field (or aggregate "count")` |
| Unknown `type` | `type "geojson" is not supported; use quantitative, temporal, ordinal or nominal` |
| Unknown `aggregate` | `aggregate "median" is not supported; use count, sum, mean, min or max` |
| Bad `bin` | `bin takes true or {"maxbins": N} with N from 2 to 100` |
| Unknown `timeUnit` | `timeUnit "week" is not supported; use year, yearmonth, yearmonthdate, yearmonthdatehours, month, date, day or hours, optionally with a utc prefix` |
| Unknown `scale` key | `scale "range" is not supported; scale takes domain, zero and type, and colours come from the user's theme` |
| Unknown scale `type` | `scale type "sqrt" is not supported; use linear, log, time or band` |
| Scale type against field type | `scale type "time" needs a temporal field` |
| Unknown `axis` or `legend` key | `axis takes only title (or null for no axis)` |
| Bad `sort` or `stack` | `sort takes "ascending", "descending", null, an array of values, or "x", "-x", "y", "-y"`; `stack takes "zero" or null` |
| A CSS colour | `Colour "#ff0000" is not supported: colours come from the user's theme; use a tone (success, warning, error, muted) or category1 to category8` |
| `data.url` or `data.name` | `data.url is not supported: charts never fetch; put rows in data.values or bind the data prop to a path` |
| Another transform | `transform "calculate" is not supported; use filter with a field predicate, e.g. {"filter": {"field": "status", "equal": "failed"}}` |
| A string filter | `Filter expressions are not evaluated; use a field predicate, e.g. {"field": "ms", "gt": 100}` |
| Bad predicate | `A filter predicate is {"field"} plus one of equal, lt, lte, gt, gte, range, oneOf, valid; or and, or, not of predicates` |
| `params`, `selection` | `"params" is not supported: charts have no selections; clicking a mark sends the action with context.datum` |
| `config`, `autosize`, `padding`, `background`, `projection`, `resolve` | `"config" is not supported: layout and colours come from Emacs and the user's theme` |
| `spec.data.values` rows that are not objects | `Chart data rows must be objects; row 3 is a number` |
| `spec.data.values` over the row limit | `Chart data has 80000 rows; at most 50000; aggregate or filter on your side` |

Errors that depend on bound data are found at render time. They are reported once each, through `a2ui-report-validation-error` at `/components/ID/data`, and the chart's place shows the message in `a2ui-error`:

- `Chart data must be an array of row objects`
- `Chart data rows must be objects; row 3 is a number`
- `Chart data has 80000 rows; at most 50000; aggregate or filter on your side`
- `Field "latency" is in none of the 120 rows; their fields are t, ms, pod`
- `Chart would draw 12000 marks; at most 5000; aggregate (aggregate, bin or timeUnit) or filter first`

**Limits.**

| Limit | Default | Beyond it |
| --- | --- | --- |
| `a2ui-chart-max-rows` | 50,000 | An error (above) |
| `a2ui-chart-max-marks` | 5,000 | Line and area series are downsampled. Every other mark type is an error. |
| Colour categories | 8 palette colours | Colours repeat cyclically, as with Vega-Lite's category10. The legend shows at most 20 entries, then `+N more`. |
| Band categories on an axis | none | Labels are cut to the band's width with `…`, and every n-th label is shown when they would overlap |

Marks are counted after transforms and aggregation, across layers: a bar segment, point, cell or rule counts 1, and a line or area counts its points. A line or area series with more points than twice the plot width in pixels is downsampled per pixel column. The first, minimum, maximum and last point of each column are kept, in order, so the shape survives. Hotspots go on the kept points, and a caption says `downsampled from N points`.

#### Chart rendering

**Theme colours.** `a2ui-chart-theme` returns a plist `(:fg :bg :axis :grid :focus :tones :categories :ramp)` of hex colours, derived as follows:

1. `fg` and `bg` are the `default` face's `:foreground` and `:background`, from `(face-attribute FACE ATTR nil t)`. Unspecified values fall back to black on white. Colours become RGB with `color-name-to-rgb`, or `color-values` where that fails.
2. The theme is light when `bg`'s WCAG relative luminance is above 0.5.
3. `axis` is the `shadow` face's foreground when it resolves and has a contrast of at least 2 against `bg`. Otherwise it is `fg` mixed 55% with `bg`.
4. `grid` is `fg` mixed 12% with `bg`.
5. `focus` is the `cursor` face's background, or `fg` without one.
6. `tones` maps `success`, `warning`, `error` and `muted` to the foregrounds of `a2ui-tone-success`, `a2ui-tone-warning`, `a2ui-tone-error` and `a2ui-tone-muted`.
7. `categories` takes the foregrounds of these faces, in this order: `font-lock-keyword-face`, `font-lock-string-face`, `font-lock-function-name-face`, `font-lock-type-face`, `font-lock-constant-face`, `font-lock-variable-name-face`, `font-lock-builtin-face`, `a2ui-tone-success`, `a2ui-tone-warning`, `a2ui-tone-error`, `font-lock-preprocessor-face`, `font-lock-comment-face`. A colour is kept when all of these hold, and selection stops at 8:
   - it resolves (inheritance followed);
   - its WCAG contrast against `bg` is at least 2.0;
   - its CIEDE2000 difference (`color-cie-de2000` on `color-srgb-to-lab`) from `fg` is at least 10, so it does not read as body text;
   - its difference from every colour already kept is at least 12.
8. With fewer than 8, colours are added from a fixed list under the same contrast and distance tests. On a light theme the list is `#0072B2 #D55E00 #009E73 #CC79A7 #E69F00 #56B4E9 #8B6D2F #6A5ACD`, and on a dark one `#56B4E9 #E69F00 #4FD1A5 #F28C6B #E3A6CF #9DB2FF #F0E442 #C9A27E`. Both are Okabe–Ito based. If 8 still aren't found, the distance test is dropped and the list repeats.
9. `ramp`, used for quantitative colour, is 9 steps interpolated in CIE Lab from `category1` mixed 15% with `bg`, up to `category1`.

A mark with no `color` channel uses `category1`. Text uses `fg` and the `default` face's family. The font size is `round(0.8 × default-font-height × scaling factor)` pixels. Text widths are estimated as characters × 0.6 × font size, for layout only. Axis lines and ticks use `axis`, and gridlines use `grid`. Nothing fills the background, so the buffer's background shows. Themes are cached, keyed by the colours they were made from. `enable-theme-functions` and `disable-theme-functions` clear the cache and refresh (`a2ui-vui-refresh`) every live surface showing a Chart or a Diagram, so a theme switch redraws them.

**Layout.**

- There is 8 px of padding all round. The title takes a row when present.
- Y tick labels are right-aligned, and the y axis title is rotated −90° at the left. X tick labels and the x title go below the plot.
- Legends go on the right, at most 30% of the width, or below the plot when the chart is narrower than 360 px.
- Quantitative axes:
  - They have about one tick per 40 px, at least 2, with steps of 1, 2 or 5 × 10ᵏ.
  - The domain extends to the nearest ticks unless `scale.domain` fixes it.
  - Labels of 10,000 or more use `k`, `M` and `G` (`12k`, `1.5M`). Smaller labels show the step's decimals.
  - A log axis puts its ticks at powers of 10.
- Time ticks take their unit from the span:

  | Span | Unit | Label format |
  | --- | --- | --- |
  | under 2 hours | minutes | `%H:%M` |
  | under 2 days | hours | `%H:%M` |
  | under 60 days | days | `%b %d` |
  | under 2 years | months | `%b %Y` |
  | longer | years | `%Y` |

- Bands have 10% padding. A quantitative `y` draws horizontal gridlines.

**Tooltips.**

- The fields shown are those of `encoding.tooltip` when it is given. Otherwise they are every encoded field (`x`, `y`, `color`, `size`, `x2`, `y2`). With `mark.tooltip: true`, they are every field of the datum.
- Each field shows as `Title: value`.
- Numbers show at most 4 decimals, and times as `%Y-%m-%d %H:%M` in `a2ui-time-zone`.
- In `help-echo` the pairs are joined by newlines, and in the echo area by `, `.

**Hotspots.**

| Mark | Hotspot |
| --- | --- |
| bar segment | its rectangle |
| rect | its cell |
| point | a circle of its radius plus 2 px, at least 5 px |
| line or area | a 5 px circle on each vertex that is kept |
| rule | none (rules are reference lines) |

At most `a2ui-chart-max-marks` hotspots are made.

**Live data.**

- The renderer keeps, per surface and component key, the last input drawn: a deep copy (`a2ui-json-copy`) of the spec, rows, size, theme and focus. With it, it keeps the image, the scene geometry and the time it was built.
- A render whose input is `a2ui-json-equal` to that reuses the image.
- A different input builds a new image, unless the last build was less than `1 / a2ui-chart-max-redraws-per-second` seconds ago (default 4 a second, so 0.25 s). In that case the old image is shown, and one timer (never more than one per chart) calls `a2ui-vui-refresh` on the surface when the interval is up. The last update is therefore always drawn.
- The render reads `data` through `a2ui-get`. The renderer's read tracking therefore re-renders the surface when the bound path changes, and a TextField edit elsewhere does not.
- The clock is `a2ui-chart--now`, a variable, so tests can drive it.

#### Chart interaction

| Key or event | Effect |
| --- | --- |
| `mouse-1` on a hotspot | Focus that datum, then send `action` with it |
| `RET` | Send `action` with the focused datum. With none focused, focus the first datum and show its tooltip, and send nothing. |
| `n`, `<right>` | Focus the next datum and show its tooltip in the echo area |
| `p`, `<left>` | Focus the previous datum |
| `<down>`, `<up>` | The datum nearest in x in the next or previous series (by colour), for lines, areas, stacked bars and points. Elsewhere, the same as `n` and `p`. |
| `<home>`, `<end>` | The first or last datum |
| `?` | Show the focused datum's tooltip again |

- **Datum order.** Layers come in order. Within a layer, data go by series in legend order, then by screen x, then by screen y. Rules are not data points.
- **Focus.** It is renderer-local view state (`a2ui-vui-local`, keyed by the component key), so moving it sends nothing. It is drawn as a 2 px outline in the theme's `focus` colour around the mark, or as a ring around a line's vertex. Moving focus re-encodes the SVG from the cached scene, without the redraw throttle. When new data leave the focused index past the end, focus is cleared.
- **Sending.** The action goes through `(a2ui-dispatch-action SURFACE CHART SCOPE (a2ui-obj "datum" DATUM))`, so the agent receives `context.datum` beside its own context keys. The datum goes under its own key rather than at the top level, so its fields cannot collide with the agent's context keys.
- **No action.** Without an `action`, a click or RET only focuses and shows the tooltip.

#### Chart fallback

A frame that cannot show SVG gets text instead. The test is `(not (and (display-images-p) (image-type-available-p 'svg)))`, which is true in batch Emacs and on terminals. The text is:

1. the title in bold;
2. a Sparkline, when the chart has one layer whose mark is `line` or `area`, with no `color` channel and a quantitative `y`. Its values are `y` in `x` order, and its label is the `y` title;
3. a table (`vui-table`) of the data as the chart would draw it, after transforms and aggregation. Its columns are the encoded fields in the order `x`, `y`, `color`, `size`, `x2`, `y2`, then the tooltip fields, titled as on the axes. It shows the first `a2ui-chart-fallback-rows` (20) rows in drawing order, then `… and N more rows`. When the chart has an `action`, each row's first cell is a button that sends it with that row's datum.

Errors are reported the same way in both forms. The golden snapshot tests exercise the fallback. The SVG scene builder is tested directly, since `svg.el` works in batch.

**Customization.** These are the defaults:

| Option | Default |
| --- | --- |
| `a2ui-chart-max-redraws-per-second` | 4 |
| `a2ui-chart-max-marks` | 5000 |
| `a2ui-chart-max-rows` | 50000 |
| `a2ui-chart-fallback-rows` | 20 |

#### Chart: built

Nov 15, 2026. Built as specified above. The renderer is `a2ui-chart.el`; the component is in `a2ui-emacs.el` (section "Chart"), so `a2ui-chart.el` still touches no buffers or windows. Where the spec left a choice open, or the code differs:

- **Groundwork.** `a2ui-define-validator` and `a2ui-catalog-validator` are in `a2ui-core.el`. A validator runs after the generic checks of a known type, and also for any type in a catalog without a schema. `a2ui-dispatch-action` takes `EXTRA`. `a2ui-json-equal` and `a2ui-json-copy` are in the core, and `a2ui-agui--json-equal` and `a2ui-agui--json-copy` are aliases of them.
- **Validation.** The Chart validator reports `a2ui-chart-validate-spec`'s problems under `/components/N/spec`. When the spec is valid and `data` is a literal array, the data checks (row shapes, the row limit, fields in none of the rows) run on arrival too, at `/components/N/data`. Bound data is checked when it is drawn and reported at `/components/ID/data`, as specified.
- **Renderer additions.** Each hotspot also carries `:cells` (its formatted values by channel, and by title for tooltip fields) and `:vals` (its raw channel values). A scene also carries `:columns`, the text table's `(KEY . TITLE)` columns, and `:sparkline`, `(LABEL . VALUES)` when the chart is one uncoloured line or area with a quantitative `y`. `a2ui-chart-hit` hit-tests hotspots, topmost first. `a2ui-chart--now` is a variable holding a function (default `float-time`). `a2ui-chart-max-redraws-per-second` and `a2ui-chart-fallback-rows` are in `a2ui-chart.el`.
- **Images.** `create-image` gets `:original-map` equal to `:map` as well. Otherwise Emacs 30 computes it with `image-size`, which needs a graphical frame. The button has the `default` face and no `help-echo` of its own, so the areas' tooltips show.
- **Clicks.** `[mouse-1]` and `[a2ui-chart mouse-1]` both run the hit-test, and the matching `down-mouse-1` events are ignored, so `mouse-1-click-follows-link` cannot turn a click between marks into a button press. A click between marks does nothing. RET, and anything else that activates the button, is the button's `on-click`.
- **`<down>` and `<up>`** go to the nearest datum in x in the adjacent series of the same layer. When there is none, as in a chart with one series, they act as `n` and `p`. `p` with nothing focused focuses the last datum.
- **Throttle.** The state is kept per surface (weakly) and component key, in `a2ui-emacs--charts`. The input is the spec, rows, size, font size and family, title, theme and whether the frame is graphical. Data errors are cached like scenes, so bad data is not checked again within the interval either. The timer is made through `a2ui-emacs--chart-schedule`, which tests replace.
- **Default width.** This is the window showing the buffer being rendered (`get-buffer-window`, selected frame). Without one, it is the `a2ui-vui-width` formula; the selected window is not used, since it may be unrelated to the surface. A chart using the default width adds a buffer-local `window-size-change-functions` hook. It refreshes the buffer's charted surfaces when a window's body width changes, and not on a change of height.
- **Fallback.** The text comes from a scene laid out at 800 × 400 pixels. The sparkline is labelled with `y`'s axis title. Captions (rows not drawn, downsampling) follow the table in `shadow`. A chart with no rows shows "No data to draw". An empty first cell in a row with an action shows `·`, so the button can be reached.
- **Themes.** `enable-theme-functions` and `disable-theme-functions` clear the palette cache and refresh every surface that has drawn a chart.
- **Example.** `examples/live-chart.el` is a scripted load test. It appends one row per pod per sample to two Charts, and answers `inspect` with what it knows about the datum.
- **Tests.** `test/a2ui-emacs-test.el` covers: spec and literal-data errors returned by `render_a2ui`; bound-data errors reported once; the throttle with a fake clock and timer, through a burst of 50 `updateDataModel` appends; a write elsewhere not rebuilding; the image, its map and a click sending `context.datum`; keyboard focus and RET; focus cleared by shorter data; hit-testing; the fallback with `display-images-p` or `image-type-available-p` stubbed, and the row limit; resizing; and the catalog and digest. `test/a2ui-core-test.el` covers validators, `EXTRA` and the JSON helpers. `test/fixtures/catalog/Chart.jsonl` is a golden snapshot of the fallback, and `test/a2ui-examples-test.el` drives the example. The digest grew by about 125 tokens, to about 1,300.
- **Further design.** Canvas images for charts on Emacs 32: [docs/design/canvas.md](docs/design/canvas.md).

#### Chart: canvas

Nov 16, 2026. On Emacs 32, where canvas images exist, a dense Chart is drawn as a *hybrid*: an SVG frame of text around a canvas painted in Lisp, or by an optional native module (C11). The design, its measurements and the plan are in [docs/design/canvas.md](docs/design/canvas.md). Elsewhere, and on Emacs 29–31 and tty, nothing changes. Built so far:

- **Pixels (C2, C4).** `a2ui-raster.el` is a pure pixel-buffer library. `a2ui-chart-paint` paints a scene's `:mark-nodes` into a raster, `a2ui-chart-paint-focus` moves the focus ring, and `a2ui-chart-hover-map` makes a grid image map. The scene's frame and marks come from `a2ui-chart-scene` with `:canvas` (C3).
- **Choosing (C5).** `a2ui-emacs-chart-canvas-p` is true when the frame shows SVG, `canvas` is an available image type, `canvas-refresh` exists and `a2ui-chart-renderer` is not `svg`. Then, in `auto`, a chart is built as a hybrid scene with lazy tooltips and the mark limit `a2ui-chart-max-raster-marks` (50,000). It is kept when it has more than `a2ui-chart-canvas-min-marks` (2,000) hotspots, that is marks after downsampling. Otherwise the chart is built again as today's SVG. A chart with too few rows to have that many marks (rows × layers) skips the hybrid build. With `canvas`, every chart is a hybrid. So a 12,000-point scatter draws on Emacs 32 and gives the 5,000-mark error elsewhere. The canvas settings (renderer, strip minimum, thresholds and hover cell) are part of the chart's input, so changing them redraws. Liveness and the 80% hysteresis came with C6 (below).
- **The label.** Three lines: a slice of the frame above the canvas; slices left and right of the canvas image; a slice below. The newlines have `line-spacing` 0, empty slices are left out, and the strip minimum is `default-line-height`. The text reads `[chart`, ` canvas `, `TITLE canvas FRAMEHASH ID]` over the three lines. ID names the canvas spec, so a new spec always changes the text, and vui re-inserts it. The frame image is `create-image` of the frame SVG with `:scale 1 :ascent center` and no map. It is made again only when the frame SVG string changes.
- **The spec.** Built by hand by `a2ui-emacs--canvas-spec`: `:id` a fresh uninterned symbol, `:data` the raster's own vector, `:scale 1`, `:ascent center`, `:transform-smoothing nil` and `:map` the hover map (cells of `a2ui-chart-canvas-hover-cell` logical pixels, at most `a2ui-chart-max-marks` areas). Static charts get a new spec, and a new map, per build; live ones keep theirs (C6). The raster is reused while its size is the same. `canvas-refresh` is only called through `a2ui-emacs--canvas-refresh`: once per build, and once per focus move.
- **Width.** While canvas is usable, a chart with an explicit width is clamped to the window's room (`a2ui-emacs--chart-room`, which the default width also uses) and watches the window width, so line 2 never wraps.
- **Interaction.** The keymap is the SVG one. A click hit-tests only when `posn-image` is `eq` to the canvas spec, with the canvas origin added to `posn-object-x-y`; clicks on the frame do nothing. `?`, `n` and the rest echo through `a2ui-chart-hotspot-echo`, for both kinds of hotspot. Focus is painted into the raster, saving the pixels under the ring and putting them back when it moves, so the label stays the same.
- **State.** `a2ui-emacs--chart` gains `mode` (`svg` or `canvas`), `raster`, `canvas-spec`, `canvas-scene`, `canvas-focus`, `canvas-saved`, `frame-svg`, `frame-image`, `frame-hash` and `label`. Theme changes and resizes reach it through the existing hooks, since the theme and size are in the input.
- **Live (C6).** A hybrid's redraw throttle is `1 / a2ui-chart-canvas-max-fps` (30) instead of `a2ui-chart-max-redraws-per-second` (4). The state counts consecutive builds made by the throttle timer (`timed`, `timer-builds`): after two, the chart is `live` for the life of its state, and `a2ui-emacs--chart-build` makes it a hybrid whatever its marks (in `auto`, while canvas is usable). A dense hybrid stays one down to 80% of `a2ui-chart-canvas-min-marks` (build argument `hybrid`). A build made by the timer, or for a live chart, carries `:live t`. Painting such a result keeps the canvas spec (`eq`) when the raster size is unchanged and the spec has no map, so a marks-only update repaints, refreshes once and leaves the label `equal`. A spec with a map is replaced by one without. A changed frame SVG makes a new frame image and label in every case. One hover timer per chart (`hover-timer`, through `a2ui-emacs--chart-schedule`) waits until the last build is 0.5 s old by `a2ui-chart--now`, rescheduling itself while builds keep coming, then installs a new spec with a map over the same raster, relabels, refreshes the canvas and the surface. The throttle and the hover timer treat 1 ms short of their interval as due, so a timer that fires on time is not put off by float rounding (a fake clock would otherwise loop).
- **Image cache.** A replaced image is `image-flush`ed (frame `t`, so batch is safe) through `a2ui-emacs--image-flush`, unless it is `equal` to its replacement. That covers the hybrid's frame image and, after the C6 check, the SVG path too: every SVG redraw (data or focus) made a new image with new `:data`, a new cache key, so a live SVG chart at 4 fps left about 1,200 unshown images per 5 minutes until `image-cache-eviction-delay` cleared them. Old canvas specs are not flushed: Emacs frees their buffers on the next canvas allocation, as §7 of the design says.
- **HiDPI (C8).** When `frame-scale-factor` is above 1 (NS, pgtk) and canvases keep `:scale` across `canvas-refresh`, the raster is twice the canvas rect each way, painted with `a2ui-chart-paint`'s SCALE 2 (coordinates, line widths and radii doubled; `a2ui-chart-paint-focus` takes the same SCALE), and the spec shows it at `:scale 0.5`. The scene, the hover map and clicks stay in logical pixels, which are the image's pixels as shown. `a2ui-emacs--canvas-scale` gives the factor, which is part of the canvas input. `a2ui-emacs--canvas-scale-probe` decides whether `:scale` is kept, and `a2ui-emacs--canvas-keeps-scale-p` caches its answer per frame type (`framep`). The probe measures a 4×4 canvas at `:scale 0.5` with `image-size` before and after a refresh, and any error means no. On NS it says no without measuring until `a2ui-emacs--canvas-ns-scale-fixed-in` names a released version, because `ns_image_reset` drops the transform (canvas.md §1, §11.1). When the probe fails, the output is C5's: `:scale 1`, one canvas pixel per logical pixel. The tests stub `frame-scale-factor` and the probe, with `native-comp-enable-subr-trampolines` bound to nil.
- **Not yet confirmed.** The C1 probe has not been run on an Emacs 32 build, so `posn-image` being `eq` to the spec, seamless slices and `:map` on a canvas are untested on screen.
- **Tests.** `test/a2ui-emacs-test.el` stubs `a2ui-emacs-chart-canvas-p` and `a2ui-emacs--canvas-refresh` (`a2ui-emacs-test--with-canvas`). It checks a 3,000-point hybrid's label and spec, the `auto` rule at 500 points and with `canvas` and `svg`, 12,000 points with and without canvas, no refresh when re-rendered with the same input, a click on the canvas and on the frame, keys with the ring painted and put back, a theme switch, and the width clamp. One test calls the real `canvas-refresh` and is skipped where it does not exist. C6 tests run on a fake clock (`a2ui-emacs-test--with-clock`: `a2ui-chart--now` bound, `a2ui-emacs--chart-schedule` and `a2ui-emacs--image-flush` recorded, and `a2ui-emacs-test--advance` firing due timers in order): 50 appends at 10 ms make at most 16 builds and draw the last row, a 3-row chart in `auto` turns hybrid on the second timer build and stays one, the 80% hysteresis, a live marks-only update keeps the label and refreshes once, a tick change makes a new label and flushes the old frame, no map while rows stream and one 0.5 s after, an unrelated data write builds nothing, and the SVG path flushes the image it replaces.
- **Pixel sparklines (C10).** `a2ui-emacs-sparkline-style` is `text` by default, and then nothing changes. With `pixels` and `a2ui-emacs-canvas-p` (display images, the `canvas` image type and `canvas-refresh`; no SVG needed), a Sparkline and a Table `sparkline` cell are a canvas one character tall (`default-font-height`) and a character wide per value, at least 8 (`default-font-width`). The line is 1 px in the tone's theme colour, or `:fg`, over `:bg`; each value sits in the middle of its share of the width, nulls are gaps, and a lone value is a dot (`a2ui-emacs-sparkline-paint`). State is per surface and key in `a2ui-emacs--sparklines` (a Table cell's key is `TABLE/spark/ROW/COLUMN`): the raster, the spec and the label are kept while the size is the same, so new values or colours repaint and refresh the canvas under the same label. The label is the spec's serial padded with dots to the column count, so it lines up as text would and a new spec is new text. Its `help-echo` is a function that reads the values last drawn: first, last, min and max. A selected Table row keeps the image. Theme changes refresh these surfaces too. Tests stub `a2ui-emacs-canvas-p`, `a2ui-emacs--canvas-refresh`, `a2ui-emacs--sparkline-cell` and `a2ui-emacs--sparkline-colours` (`a2ui-emacs-test--with-sparklines`): the pixels of a 5-value case, one spec kept across updates, a new one for a wider series, the tone, the text fallbacks, and a 50-row table whose text does not change over three updates.
- **Native raster module (C11).** Built at the user's request, whatever C7 says. `module/a2ui-raster-module.c` is a GPL-compatible dynamic module with `a2ui-raster.el`'s primitives in C, pixel for pixel: clear, filled spans (rects, hlines, vlines), lines, polylines with breaks, disc and ring stamps one at a time or a batch of them, polygons, cells, and saving and restoring regions. It never ships compiled. `M-x a2ui-raster-module-compile` builds it, as jinx and vterm do: `$CC`, or else `cc`, `gcc` or `clang`, with `a2ui-raster-module-compile-flags` and the first `emacs-module.h` of this Emacs's major version it finds (`a2ui-raster-module-include-directories`, then the `include` directories above `invocation-directory`, `source-directory`'s `src`, and the system ones). It writes `a2ui-raster-module` plus `module-file-suffix` next to `a2ui-raster.el`, renaming over any old file, and loads it. With `a2ui-raster-module-auto-load` (t), a later session loads that file the first time a canvas is drawn on Emacs 32, quietly doing nothing when there is no file. Eldev ships `module/` as source, and so does the MELPA recipe; CI never compiles it.
  - **When it is used.** A raster draws through the module while it is attached to a target (`a2ui-raster-attach`; the struct gains a `target` slot), and every primitive then calls the module instead of writing its vector. `a2ui-emacs--canvas-paint` attaches a chart's or sparkline's raster to its canvas spec only when `a2ui-raster-module-canvas-p` holds: Emacs 32 or later, the module loaded at the interface version Lisp expects, built against Emacs 32's `emacs-module.h` (a module built against an older header loads but says no), and `a2ui-raster-module-inhibit` nil. The module calls `env->canvas_data` on every call and never keeps the pointer, checks it for NULL and reads `:data-width` and `:data-height` from the spec after it. `a2ui-emacs--canvas-refresh` then refreshes with RELOAD-DATA nil, since the canvas is newer than the raster's vector (`a2ui-raster-module-target-p`). Moving to a new spec over the same raster, such as the idle hover map's, copies the old canvas's pixels across in C; a whole repaint skips the copy.
  - **Fallback.** Without the module, before Emacs 32, or when inhibited, everything is as before, with no message. If the module signals while painting, the raster is detached, its stale vector is painted again whole in Lisp (scene and focus ring), and the spec reloads it, quietly. The Lisp primitives keep their speed except for the target check: 20,000 single discs take 8.8 ms against 8.2 before.
  - **Numbers** (byte code, Emacs 31.1, module buffers standing in for canvases): a 5,000-point line chart paints in 2.1 ms against 8.0 in Lisp, a 5,000-point scatter in 5.6 against 7.1 (the painter's walk over the nodes is most of it), a 1,000-vertex area polygon in 0.8 against 13, and 20,000 discs in one batch in 2.1 against 7.5. `a2ui-raster-bench-module` prints the table, and skips when the module does not load. This does not change the C7 conclusion: the scene, not the paint, is what misses 30 fps above about 2,000 live points.
  - **Tests.** Module tests `skip-unless` it is compiled and loads. They draw into module buffers (`a2ui-raster-module-buffer`), so they run on Emacs 31: every exact-picture raster test again through the module, both raster goldens and every chart marks golden byte for byte, the focus ring at scale 2, 640 × 320 cases of every primitive against Lisp, attach, sync and detach, and regions saved one way and restored the other. In `a2ui-emacs`, `a2ui-emacs-test--with-module-buffers` gives each canvas spec a module buffer, which checks a hybrid chart's pixels through a new scene, focus moves, a new spec and a failure part way, and a pixel sparkline's. The refresh's RELOAD-DATA and the fallback are tested without the module. One test draws into a real canvas and needs Emacs 32. The existing canvas helpers bind `a2ui-raster-module-inhibit`, so their rasters keep the pixels.

**Live benchmark (C7).** `examples/live-canvas-chart.el` (`M-x a2ui-example-live-canvas-chart`) feeds three Charts through `a2ui-set` from a 30 Hz timer: a 1,000-point line that slides 4 samples a tick, a 5,000-point scatter that moves 250 of its points a tick, and a 120-sample area that slides 1. Each is 640 pixels wide (320 high, the area 100) with a fixed y domain. The header line shows, for the last second, each chart's fps and whether it was drawn as a hybrid or SVG, and the milliseconds per render of the surface of five stages: the data write (`a2ui-set`), the vui render, the scene (`a2ui-chart-scene`), the paint (`a2ui-chart-paint`) and the refresh (`a2ui-emacs--canvas-refresh`). Advice times each stage without the stages inside it, so the render is what is left after the scenes, paints and refreshes it runs, and the five add up. After `a2ui-live-canvas-chart-seconds` (30) the feed stops and `*a2ui live canvas report*` gives the same costs per chart since the start, with the Emacs version, window system, `frame-scale-factor` and whether the code is native. On Emacs 29–31 the charts stay SVG, at most 4 times a second.

`benchmarks/a2ui-raster-bench.el` gains `a2ui-raster-bench-live`, which `a2ui-raster-bench-main` also runs. It times the stages batch Emacs can time, for each of the example's charts drawn alone, and then runs the example for 20 ticks with canvas stubbed in, every tick drawn, and prints its report. `test/a2ui-examples-test.el` runs the example with canvas stubbed in (three hybrids, the data at full size, every stage of every chart timed, the header and the report) and stubbed out (three SVG charts, no refresh).

Stage costs in ms per build of one chart: byte code, Emacs 31.1 in batch, Apple Silicon, 640 × 320 (a canvas of about 573 × 249), Nov 16, 2026. The 5,000-point line draws 1,751 marks after downsampling. The NS columns are the example's report on an Emacs 32 GUI build.

| Stage | 1k line | 5k line | 1k scatter | 5k scatter | NS GUI, 1k line | NS GUI, 5k scatter |
| --- | --- | --- | --- | --- | --- | --- |
| write (`a2ui-set`) | 0.00 | 0.00 | 0.00 | 0.00 | pending the user's run | pending the user's run |
| input check (`a2ui-json-equal` of equal rows, the worst case) | 0.28 | 1.42 | 0.29 | 1.42 | (in render) | (in render) |
| input copy (`a2ui-json-copy`) | 0.26 | 1.24 | 0.23 | 1.17 | (in render) | (in render) |
| scene, lazy tooltips | 5.8 | 20.3 | 7.6 | 45.2 | pending the user's run | pending the user's run |
| frame SVG string | 0.05 | 0.06 | 0.05 | 0.06 | (in render) | (in render) |
| paint | 3.6 | 7.8 | 1.8 | 7.0 | pending the user's run | pending the user's run |
| hover map (only once idle) | 1.2 | 2.3 | 1.2 | 2.2 | not timed | not timed |
| `canvas-refresh` | not in batch | not in batch | not in batch | not in batch | pending the user's run | pending the user's run |

The example as a whole, per render of its surface of three charts, fed at 30 Hz:

| | Batch, canvas stubbed in, every tick drawn | NS GUI |
| --- | --- | --- |
| render, less the scenes, paints and refreshes | 10.9 ms | pending the user's run |
| scene + paint: line, scatter, area | 6.9 + 3.7, 43 + 7.1, 1.0 + 0.6 ms | pending the user's run |
| refresh, all three | a stub | pending the user's run |
| frames a second | 13.7, bound by the CPU (about 73 ms a render) | pending the user's run |

This agrees with the stages timed alone. Batch cannot show the real `canvas-refresh`, the redisplay that follows it, or the frame rate on screen; those, and the NS columns, wait for a run of the example on the user's Emacs 32 NS build. No GUI number has been measured here.

**Deciding C11 and a scene fast path.** With the budget at 33 ms a frame (30 fps), read the report of an NS run for each chart that shows under 27 fps:
- Its pixel cost is paint + refresh: the work a native module (C11) would do in C, writing straight into the canvas and refreshing with RELOAD-DATA nil, which also skips the copy of the vector that refresh does now. Its scene cost is scene + input copy, which a scene fast path would cut (keep the records between frames, map only the scales again, and replace the deep copy with a data-model version counter; canvas.md §8).
- **C11 is warranted** only when the pixel cost is the larger of the two and the frame without it fits: the frame's total less the pixel cost is under 33 ms.
- **A scene fast path is warranted** when the scene cost is the larger, or when the frame's total less the pixel cost is still over 33 ms, since then C11 alone cannot reach 30 fps.
- When both are needed, the scene fast path comes first, as it is the larger.

What the batch numbers already say: the pixel stage is never what misses 30 fps. Paint is at most 7.8 ms at 5,000 points, while the scene is 20 ms for the 5,000-point line and 45 ms for the 5,000-point scatter. The scatter misses 30 fps even with free pixels, so C11 would not rescue it. At 1,000 points a chart's scene, paint and copy take about 10 ms and fit. So on batch evidence C11 was not needed, and a scene fast path is the follow-up for live charts above about 2,000 points, as canvas.md §8 predicted. Two things in the NS run could change that: a `canvas-refresh` that costs more than the scene at 640 × 320, which would make the pixel cost the larger and argue for C11, or redisplay costs large enough that neither fix reaches 30 fps, which would call for a lower `a2ui-chart-canvas-max-fps` instead. C11 has since been built anyway, at the user's request, as an opt-in module (above).

#### Heatmap: built

Nov 16, 2026. Ticket C9 of [docs/design/canvas.md](docs/design/canvas.md), built as §3.2 there specifies. The library is in `a2ui-chart.el` ("Frames" and "Heatmaps"), and the component in `a2ui-emacs.el` (section "Heatmap"), after Chart's. Where the spec left a choice open, or the code differs:

- **Frame.** `a2ui-chart-frame-scene` lays out a frame of two band axes (`:labels` vectors, `:title`), an optional ramp legend (`:lo`, `:hi`) and captions around an empty plot, with `a2ui-chart--layout`, `a2ui-chart--draw-axes` and the legend and title code that Chart uses (now `a2ui-chart--frame-extras`). Its band channels have the band indices as their domain and a new `labels` slot for the tick text, so repeated labels are fine. On such an axis a tick is drawn only where a label is, since a 250,000-column matrix has a band per fraction of a pixel. Charts never set `labels`, and every chart golden is unchanged.
- **Scene.** `a2ui-chart-heatmap-scene` returns a frame scene plus `:heatmap` (the matrix, the plot origin, the cell size, the ramp ends and the lookup table). Cells are indexed row by row everywhere: `a2ui-chart-heatmap-hit`, `-cell` (the `context.cell` object), `-cell-text` and `-size`. Without a canvas the matrix is averaged in square blocks of K × K, the least K that gives at most `a2ui-chart-max-marks` cells (300 × 200 becomes 75 × 50), drawn as `<rect>`s in a `crispEdges` group, with one hotspot each, so the SVG path's image, map and focus outline are Chart's own. The caption is `averaged from R×C to R'×C' cells`, rows first. With a canvas there are no hotspots, and `a2ui-chart-paint`, `a2ui-chart-paint-focus` and `a2ui-chart-hover-map` hand a Heatmap scene to `a2ui-chart-heatmap-paint`, the cell's outline and `a2ui-chart--heat-hover-map`.
- **Colours.** `a2ui-chart-heatmap-lut` interpolates the theme's `:ramp` to 256 entries, hex and ARGB, cached per theme. A value's entry is `round(255 × (v − lo) / (hi − lo))`, clamped, or 128 when the ends meet. Null is the theme's `:grid`. The default ends are the least and greatest value of the whole matrix, before averaging, so colours mean the same in every view.
- **Painting.** O(pixels): the colour of each cell is looked up once, the cell column of each pixel column once, and then each pixel row copies from them. The axis line and the labelled ticks are painted over the cells with the Chart painter.
- **Hover.** Cells are grouped in blocks of 2ⁿ cells each way until a block is at least `a2ui-chart-canvas-hover-cell` pixels each way, then doubled on the smaller side until at most `a2ui-chart-max-marks` blocks remain. A one-cell block shows the cell's text; a bigger one its rows, columns and mean, as `Mon–Thu, columns 8–15: 12.5 (mean)`.
- **Text.** At most 20 rows by 60 columns, averaged per axis. A gap is `·`, since the lowest shade is a space. Then `lo … hi` and the caption, in `shadow`.
- **Component.** The state is an `a2ui-emacs--chart` in `a2ui-emacs--charts`, so theme changes and resizes reach it. `a2ui-emacs--chart-draw` takes an optional build function; the Heatmap's input is `(VALUES [COLUMNS ROWS] W H FS FAMILY TITLE THEME GRAPHICAL CANVAS MIN MAX)`, keeping the title at index 6 for the hover timer. Where canvas is usable (`a2ui-emacs-chart-canvas-p`, so `a2ui-chart-renderer` `svg` turns it off) every Heatmap is a hybrid, whatever its size, through `a2ui-emacs--chart-canvas`; the C6 throttle, liveness and idle hover map apply unchanged. Values are validated in the build, so only a new input is checked, and errors go to `/components/ID/values`, each once. An empty matrix shows `No data to draw`.
- **Keys.** The arrow keys move by cell and stop at the edges; `n` and `p` step row by row; `<home>` and `<end>`; `?` echoes `ROW, COLUMN: VALUE`, rows and columns named by their labels or as `row 3`. RET and clicks send the action with `context.cell` = `{row, column, value}` plus `rowLabel` and `columnLabel` when given; for an averaged cell, the block's first row and column and its mean.
- **Validator.** A literal `values` gets the two messages of §3.2 (plus `Heatmap rows must be arrays of numbers or null; row 2 is a number` and `Heatmap values must be an array of rows, each an array of numbers or null; they are a string`), and literal `columns` or `rows` that are not arrays of strings are refused. Only the first problem in the matrix is reported. The cell count pads short rows to the longest.
- **Tests.** `test/a2ui-chart-test.el`: the messages, averaging, the lookup table, a 300 × 200 matrix as averaged SVG, labels and fills, tick thinning, the painter at scale 1 and 2 against a hit test of every pixel, the focus ring, the hover map and the shade grid. `test/a2ui-emacs-test.el`: every message through `render_a2ui`, bound errors once, 300 × 200 as averaged SVG with canvas off and as a hybrid with canvas stubbed in, clicks (on the canvas and on the frame) and keys on both paths, a live Heatmap keeping its spec and label, and the text. `test/fixtures/catalog/Heatmap.jsonl` is the text golden. The digest line adds about 90 tokens.

### 2. Diagram

A graph written in Graphviz's DOT language and drawn by `dot`, in the Emacs catalog, from a new file `a2ui-diagram.el` that `a2ui-emacs.el` requires.

**Properties**

| Prop | Schema | Meaning |
| --- | --- | --- |
| `source` (required) | `DynamicString` | The graph, e.g. `digraph { build -> test -> deploy }` |
| `language` | `{"type": "string", "enum": ["dot"], "default": "dot"}` | Only `dot` for now |
| `width` | `DynamicNumber` | Pixels, clamped to 50–2000. By default, the graph's natural size, shrunk to fit the window like a Chart's default width. |
| `action` | `Action` | Sent when a node is clicked or RET is pressed on it, with `context.nodeId` |

**Validation.** Static when `source` is a literal, and at render time, reported once, when it is bound.

| Case | Message |
| --- | --- |
| `language` other than `dot` | `language "d2" is not supported yet; use "dot" (Graphviz)` |
| Source over `a2ui-diagram-max-source` (100,000 characters) | `Diagram source is 182000 characters; at most 100000` |
| An attribute that reads files: `image`, `imagepath`, `shapefile`, `fontpath`, `stylesheet` | `Graphviz attribute "image" is not allowed: it reads files; draw with labels, shapes and colours instead` |
| `shape=epsf` or `shape=custom`, which read a `shapefile` | `Graphviz shape "epsf" is not allowed: it reads a file` |
| `<IMG>` in an HTML-like label | `<IMG> in HTML labels is not allowed: it reads files` |
| A link attribute: `URL`, `href`, `target`, and their `edge`, `head`, `tail` and `label` forms (`edgeURL`, `headhref`, `labeltarget`, ...) | `Graphviz attribute "URL" is not allowed: links are not followed; clicking a node sends the action with context.nodeId` |
| `dpi`, `resolution`, `rotate`, `landscape`, or a non-numeric `orientation` | `Graphviz attribute "dpi" is not allowed: the client sets the size and orientation` |

D2 is a later extension. It would add `"d2"` to the enum and run the `d2` binary with the same process rules. Until then `"d2"` is refused as above.

The attribute check scans DOT's tokens, not raw text, so a label that merely mentions `image` passes:

- `//` and `/* */` comments, and lines starting with `#`, are skipped.
- Double-quoted strings are unescaped (`\"`) and joined across `+`.
- HTML strings `<...>` nest.
- An ID (bare, numeral or quoted) followed by `=` is an attribute name.

Names are compared case-insensitively, which is stricter than Graphviz. An HTML string matching `<\s*img\b` (case-insensitive) is refused. Each message gives the source line.

The forbidden attributes come from Graphviz's attribute list:

- `image` and `shapefile` load files through `safefile`.
- `imagepath` and `fontpath` set where files are looked for.
- `stylesheet` makes the SVG refer to a file.
- The link attributes would put URLs in the output.
- `dpi`, `resolution` and the rotations change the coordinates the image map relies on.

**Running dot.**

- `a2ui-diagram-dot-program` (`"dot"`) is found with `executable-find`. It runs through `make-process` with a `:command` list, so no shell is involved, using `:connection-type 'pipe`, `:noquery t` and stderr to its own buffer.
- `default-directory` is a fresh directory from `(make-temp-file "a2ui-dot-" t)`. The source is written there as `input.dot`, and the outputs are `out.svg` and `out.map`. The directory is deleted when the process ends or is killed.
- The arguments, with the theme as defaults that the source's own attributes override:

  ```
  -Gdpi=72 -NURL=\N -Gbgcolor=transparent
  -Gfontname=FAMILY -Nfontname=FAMILY -Efontname=FAMILY
  -Gfontsize=PT -Nfontsize=PT -Efontsize=PT
  -Gfontcolor=FG -Nfontcolor=FG -Efontcolor=FG
  -Ncolor=FG -Ecolor=EDGE -Gcolor=AXIS
  -Tsvg -o out.svg -Tcmapx -o out.map input.dot
  ```

  These values come from `a2ui-chart-theme`:
  - FAMILY is the `default` face's family, and PT is its `:height` / 10.
  - FG and AXIS are the theme's `fg` and `axis`.
  - EDGE is `fg` mixed 70% with `bg`.
  - `-Gcolor` colours cluster borders.

  `-NURL=\N` is needed because `-Tcmapx` writes an area only for an object with a URL or tooltip. It gives every node an area whose `href` is the node's name. Agents cannot set `URL` themselves, so it is never overridden. `-Gdpi=72` makes the map's pixels equal the SVG's viewBox units. Checked against Graphviz 15.0.0: a two-node graph of 62 × 188 pt gives areas within 0–62 × 0–188, and a test pins this.
- **The environment is `process-environment` plus `SERVER_NAME=a2ui.el`, with `GV_FILE_PATH` removed.** This departs from the plan, which was to point `GV_FILE_PATH` at an empty directory, because Graphviz's sources and changelog show it would break every diagram:
  - Graphviz 6.0.1 removed the `$GV_FILE_PATH` sandbox.
  - Since then `dot` refuses to run when the variable is set. `lib/common/input.c` prints `$GV_FILE_PATH environment variable set; exiting` / `This sandboxing mechanism is no longer supported` and exits 1. This was checked against 15.0.0.
  - `SERVER_NAME` alone does the job. With it set, `safefile` in `lib/common/utils.c` refuses every image and shapefile load ("file loading is disabled because the environment contains SERVER_NAME=…"). It does so in current Graphviz, and in versions before 6.0.1 when `GV_FILE_PATH` is unset.
  - `--filepath=` (Graphviz 11+) would allow loads from a directory again, so it is never passed.

  The attribute refusal above is a second, independent layer, and the one that tells the agent what went wrong.
- **Limits.**
  - `dot` is killed after `a2ui-diagram-timeout` (10 s), with the error `dot took longer than 10 seconds; simplify the graph`.
  - An `out.svg` over `a2ui-diagram-max-output` (5 MB) is an error.
  - At most 2 `dot` processes run at once, and the rest queue in order.
  - One process runs per cache key.
- **Cache.**
  - The key is the SHA-1 of the source and the theme arguments. Width is not in the key, since it changes only how the SVG is shown.
  - Entries hold the SVG text, the areas and the natural size, or the error.
  - The cache is LRU, with 50 entries.
  - Errors are cached as well, so re-rendering a broken graph does not run `dot` again until the source or the theme changes.

**Showing it.**

- While `dot` runs, the Diagram shows `Drawing diagram…` in `shadow`. When `dot` finishes, the cache is filled and the surface is refreshed.
- The natural size is the SVG's viewBox in pixels (× 4/3).
- The shown width is `width` when given, else the natural width shrunk to fit the window. It is never enlarged by default. The height keeps the aspect ratio.
- The SVG root's `width` and `height` attributes are rewritten to the shown size × scaling factor, so the image needs no transform (see [Images with hotspots](#groundwork)).

**The image map.**

- Areas are read from `out.map` with a regexp over `<area shape="poly|rect|circle" ... href="..." title="..." coords="..."/>`. `href` and `title` are XML-unescaped.
- Coordinates are scaled by shown width / viewBox width into Emacs's `(rect . ((X0 . Y0) . (X1 . Y1)))`, `(circle . ((X . Y) . R))` and `(poly . [X0 Y0 ...])` forms.
- `href` is the node id, and `title` (the node's tooltip, by default its label) is the `help-echo`.
- Edges and clusters have no areas.

**Keys.**

| Key or event | Effect |
| --- | --- |
| `mouse-1` on a node | Send `action` with that node |
| `RET` | Send `action` with the focused node |
| `n`, `<right>` | Focus the next node, in `dot`'s map order, and echo its title |
| `p`, `<left>` | Focus the previous node |

The focused node is outlined by appending a 2 px `<polygon>` in the theme's `focus` colour to a copy of the SVG. The action is `(a2ui-dispatch-action SURFACE DIAGRAM SCOPE (a2ui-obj "nodeId" ID))`.

**Fallback.** In a frame without SVG, `dot` still runs, for the map. The Diagram shows the source in a Code block, followed by `Nodes:` and one button per node, which sends the action when there is one, or plain node names when there isn't.

**Errors.** Each error shows in place and reaches the agent as a `VALIDATION_FAILED` error at `/components/ID/source`:

| Case | In place | Message to the agent |
| --- | --- | --- |
| `dot` not found (checked with `executable-find`, cached for 60 s) | "Graphviz `dot` is not installed, so this diagram cannot be drawn." in `a2ui-error`, then the source in a Code block | `Diagram cannot be drawn: Graphviz is not installed on the user's machine; show the structure another way (Table, List or Code)` |
| `dot` exits non-zero | "dot failed:" and the first 20 lines of its stderr in `a2ui-error`, then the source in a Code block | `dot failed: STDERR`, where STDERR is the first 500 characters of stderr with whitespace collapsed |
| Timeout or oversized output | The message, then the source in a Code block | The same message |

Warnings on a zero exit are ignored.

**Late errors.** `dot` finishes after the render that started it. Its errors come too late for that tool call's result, so each transport routes them:

- **Tool hosts** (`a2ui-tools.el`): an error envelope that arrives while no tool call is collecting errors is added to the host's `failed` entry for its surface. Then `a2ui_await_action` on that surface returns `{"status": "invalid", ...}` at once, and a pending one is answered with it. `save_a2ui` also refuses that surface. These errors are not passed to DELIVER, so the user's chat isn't interrupted.
- **AG-UI** (`a2ui-agui.el`): such an error is attributed to the latest `render_a2ui` (or `update_a2ui`) call that touched its surface. If that call is unanswered, the error goes into its `{"status": "failed", ...}` answer. If the run has already finished and retries remain (`a2ui-agui-render-retries`), the follow-up run starts at once, as after a failed render.

#### Diagram: built

Nov 15, 2026. Built as specified above, with the late errors of the groundwork. The engine is `a2ui-diagram.el`: validation, the `dot` runner with its queue and cache, map parsing and SVG sizing. The component is in `a2ui-emacs.el` (section "Diagram"), as Chart's is. Where the spec left a choice open, or the code differs:

- **Validation.**
  - Each message starts with its line: `line 3: Graphviz attribute "image" is not allowed: ...`. The name is quoted as the source writes it.
  - `href`, `url` or `target` followed by `=` inside an HTML string is refused as a link too, with the link message. An HTML table cell's `HREF` would otherwise give the map an area whose `href` is not a node.
  - `a2ui-diagram-get` runs the same check before it starts `dot`. A caller that skips the component's check still cannot run a refused source.
  - The validator reports `language` at `/components/N/language` and source problems at `/components/N/source`. A bound source that fails the check shows the messages in `a2ui-error` above the source, and `dot` does not run.
- **The process.**
  - `dot` writes its outputs to files, so its process buffer holds only stderr. There is no separate `:stderr` pipe, whose output can arrive after the process's sentinel has run.
  - `GV_FILE_PATH` is unset by a bare `"GV_FILE_PATH"` entry in `process-environment`, Emacs's notation for an unset variable. Any `SERVER_NAME` already there is replaced.
  - A `make-process` failure is cached as `dot could not run: ...`. Too much SVG is `dot's SVG is N bytes; at most M; simplify the graph`.
  - `a2ui-diagram-max-processes` (2) and `a2ui-diagram-cache-size` (50) are options. A job keeps one callback per waiter; the component's waiter is its surface, so two Diagrams of the same graph refresh it once.
  - A missing `dot` is not cached with the drawings. Only the `executable-find` result is kept, for 60 s, keyed by `a2ui-diagram-dot-program`.
  - PT is `:height` / 10 only when the `default` face's height is an integer of at least 50. Batch Emacs has none, so `dot` keeps its own size there.
- **The map.** Areas are kept when they have an `href`. Only nodes have one, since agents cannot set links and `-NURL=\N` sets one per node. Areas are not filtered by their `id`, which a node's own `id` attribute changes. A focused `rect` is outlined as a four-point polygon and a `circle` as a 24-point one. The 2 px stroke is converted to viewBox units.
- **Showing it.** The default width is the natural width, at most `a2ui-emacs--chart-default-width`. Such a Diagram is redrawn when its window's width changes, as a Chart is. Images are kept by SVG, size and focus, so moving focus back does not make a new one. A theme change refreshes surfaces that have shown a Diagram. Their theme arguments change, so `dot` runs again.
- **Fallback.** While `dot` runs, the source shows with `Drawing diagram…` below it. Nodes are listed by name (the area's `href`), with the tooltip as `help-echo`.
- **Errors reported again.** `a2ui--report-error` reports each error once per surface, for good. A Diagram reports each of its errors once per component object. When the agent sends the same broken Diagram again, the error is cleared from the surface's list and reported again, so the new render fails as well.
- **Late errors, tool hosts.** `a2ui-tools--late-error` adds the error to the surface's `failed` entry and answers awaits on that surface with `a2ui-tools--failed-result`, the result `a2ui_await_action` gives for a failed surface. The error is still echoed. An error about no surface, or about an unknown one, is only echoed. A new render or update of the surface clears its `failed` entry as before.
- **Late errors, AG-UI.** The agent's `surface-calls` slot maps each surface to the latest `render_a2ui` call that touched it, or `update_a2ui` call naming it. A late error is added once to that call's `:errors` when the call is unanswered. When the run has finished, `a2ui-agui--late-retry` counts a retry and starts the follow-up run, or sets `continue` if the stream is still open. When the run is still going, `RUN_FINISHED` sends it as for any failed render. An answered call, such as an `update_a2ui` run in Emacs, gets the error in the status line only.
- **Tests.**
  - `test/a2ui-diagram-test.el` covers:
    - every refused attribute, shape and `<IMG>`, the language and the size limit;
    - tokenizer edge cases: comments, `#` lines, quoted and joined names, escaped quotes, HTML labels, and line numbers;
    - the command line and environment, and the theme arguments;
    - map parsing and scaling, and SVG sizing with the focus outline;
    - fake `dot` scripts for the sandbox (the directory, `SERVER_NAME`, no `GV_FILE_PATH`, the directory deleted), failure, timeout, oversized output, the cache and its LRU, and the queue;
    - a missing binary;
    - live runs of the real `dot`: two nodes whose areas lie within the viewBox, and a golden SVG and map (`test/golden/diagram/pipeline.svg`), compared only against Graphviz 15.0.0.
  - `test/a2ui-emacs-test.el` covers:
    - refusal through `render_a2ui` and of a bound source, before `dot` runs;
    - the image, its map and a node click;
    - the keys;
    - the fallback, with and without an action, and while `dot` runs;
    - a missing `dot`;
    - a `dot` failure reported late, once, and again for a resent component;
    - the digest.
  - `test/a2ui-hosts-test.el` and `test/a2ui-agui-test.el` cover late errors in each transport.
  - Diagram has no `fixtures/catalog/` snapshot, since what it shows depends on an asynchronous `dot`.

### 3. Schema interrupts

AG-UI interrupts arrive in `RUN_FINISHED` as `outcome: {"type": "interrupt", "interrupts": [...]}`. Each interrupt is `{id, reason, message?, toolCallId?, responseSchema?, expiresAt?, metadata?, subagentRunId?}`. Each one still gets its own surface, `a2ui-agui-interrupt-ID`. The surface now uses the agent's default catalog (`a2ui-agui--default-catalog-id`, the Emacs catalog when it is loaded) rather than the basic one.

**Without a `responseSchema`**, the surface keeps its Approve and Reject buttons. Approve resumes with `{"interruptId": ID, "status": "resolved", "payload": {"approved": true}}`, and Reject with the same but `false`.

This departs from the plan, which was to send Reject as a cancellation. The AG-UI spec says a denial is not a separate status, and is expressed in the payload, e.g. `{approved: false}`. `cancelled` means the user abandoned the request without meaningful input. Closing the surface sends that (below).

**With a `responseSchema`**, the surface is a form generated from the schema.

```
root: Column
  title        Text h3   schema.title, or "AGENT needs your input"
  message      Text      interrupt.message (Markdown), when present
  reason       Text caption   "Reason: REASON"
  expires      Text caption   "Answer by HH:MM", when expiresAt parses
  about        Text caption   schema.description, when present
  ...fields
  errors       Text tone error, text {"path": "/errors"}, visible {"path": "/hasErrors"}
  buttons      Row [submit (primary, event "submit"), cancel (event "cancel")]
```

Both buttons' context is `{"interruptId": ID}`. The fields' values live under `/form`, at the property's JSON Pointer: property `a.b` is `/form/a/b`, escaped per RFC 6901. Properties appear in the order the schema lists them, which is the order Emacs's JSON hash tables keep. A field's label is its `title`, or else its property name, followed by ` *` when it is required. Its `description` becomes a caption Text after it.

| Schema | Component | Initial value | In the payload |
| --- | --- | --- | --- |
| `boolean` | CheckBox `{label, value}` | `default`, else false | true or false |
| `enum` (of any scalar type), or `string` with `enum` | ChoicePicker `{label, variant: "mutuallyExclusive", options: [{label: V, value: V}], value}`, with V stringified | `[default]`, else `[]` | The enum member whose string matched, with its original JSON type. Omitted when none is chosen. |
| `string` with `format` `date`, `date-time` or `time` | DateTimeInput with `enableDate`, both, or `enableTime` | `default`, else `""` | The string |
| `string` | TextField `{label, value}`, `variant` `longText` when `maxLength` > 200 and `obscured` when `writeOnly` is true, else `shortText` | `default`, else `""` | The string. `""` is omitted when optional. |
| `number` or `integer` with inclusive `minimum` and `maximum` | Slider `{label, min, max, value}` | `default`, else `minimum` | The number, rounded for `integer` |
| `number` or `integer` otherwise | TextField `{label, value, variant: "number"}` | `default` as a string, else `""` | `string-to-number` of the text. `""` is omitted when optional. |
| `array` whose `items` has `enum` | ChoicePicker `{variant: "multipleSelection", ...}` | `default`, else `[]` | The chosen members, in enum order |
| `object` with `properties` | Section `{title, child}` around a Column of its fields. With only the basic catalog, a Card around a Column whose first child is an h4 title Text. | — | An object of its fields. Omitted when optional and nothing in it is set. |
| A schema with `const` | Nothing is shown | — | The constant |
| `readOnly: true` | Text `**Label**: default` | — | `default`, when given |
| Anything else | TextField `{label: "Label (JSON)", variant: "longText"}` | `default` as JSON, else `""` | The parsed JSON. `""` is omitted when optional. |

Some schema keywords need special handling:

- **Nullable types.** A `type` of `[T, "null"]` is treated as T. When the field is empty, its value is `null` if the field is required, and omitted otherwise.
- **Annotations are ignored**, as JSON Schema allows: `$schema`, `$id`, `$comment`, `examples`, `deprecated`, and unknown `format` values on strings.
- **Unsupported keywords degrade.** A subschema using `oneOf`, `anyOf`, `allOf`, `not`, `if`/`then`/`else`, `$ref` or `$defs`, `prefixItems`, `patternProperties`, or `additionalProperties` without `properties`, gets the JSON TextField. So does an array whose items are objects or lack `enum`, and a schema with neither `type` nor `enum`. Only that subschema degrades, not the whole form.
- **Size limits.** Sections nest at most 4 deep, and deeper subtrees become JSON fields. A form of more than 100 fields becomes a single JSON field for the whole payload.
- **A root that is not an object** becomes a single field, and the payload is its bare value.

**Checks.** Each field gets checks built from the basic catalog's functions. The Submit button gets all of them, so it is disabled until the form is valid, and a blocked press reveals every failure (existing behaviour). With P the field's path and L its label:

| Schema | Check condition | Message |
| --- | --- | --- |
| required | `{"call": "required", "args": {"value": {"path": P}}}` | `L is required` |
| `minLength` / `maxLength` | `{"call": "length", "args": {"value", "min", "max"}}` | `L must be N to M characters` (or `at least N`, `at most M`) |
| `pattern` | `{"call": "regex", "args": {"value", "pattern"}}` (a search, as JSON Schema's `pattern` is) | `L must match PATTERN` |
| `format: "email"` | `{"call": "email", ...}` | `L must be an email address` |
| number TextField | `{"call": "numeric", "args": {"value", "min"?, "max"?}}` | `L must be a number` (`from A to B`) |
| integer TextField | the numeric check, plus `regex` `^-?[0-9]+$` | `L must be a whole number` |
| `minItems` / `maxItems` | `{"call": "length", ...}` over the value | `Choose N to M` |

The check on an optional field is wrapped so that an empty field passes: `{"call": "or", "args": {"values": [{"call": "not", "args": {"value": {"call": "required", "args": {"value": {"path": P}}}}}, CHECK]}}`.

**Submit.** The press is handled locally, as interrupt surfaces are today, by the surface-id prefix:

1. The payload is built from `/form` as the table says.
2. The payload is validated against the schema keywords listed above, plus:
   - `exclusiveMinimum` and `exclusiveMaximum`;
   - `multipleOf`;
   - `enum` membership;
   - JSON fields that do not parse.

   Clients should validate before submitting, says AG-UI, and this catches what the checks can't.
3. On failure, the messages are written, joined by newlines, to `/errors`, and `/hasErrors` is set to true. The surface stays and nothing is sent.
4. On success the answer is recorded as `{"interruptId": ID, "status": "resolved", "payload": PAYLOAD}`.

**Cancel**, and deleting an unanswered interrupt surface (`C-c C-k`, or `d` in `a2ui-list-surfaces`), records `{"interruptId": ID, "status": "cancelled"}`. As the spec asks, there is no payload. A deletion is noticed by an `on-change-fn` that `a2ui-agui-create` installs on the agent's session. The function sees an interrupt surface vanish while its interrupt has no answer.

**Resuming.**

- **All at once.** Once every interrupt from the `RUN_FINISHED` has an answer, the client starts one run with `resume`: the answers, in the interrupts' order, on the same `threadId`. This is how it works now. AG-UI does not allow partial resumes, so none is ever sent.
- **Expiry.**
  - When `expiresAt` parses, a timer fires at that moment. If the interrupt is still unanswered then, the client drops all of the agent's pending interrupts. A resume past `expiresAt` is forbidden, and a partial one is too.
  - Their surfaces are deleted (this does not count as a cancel), the transcript says `[request ID expired]`, and the agent's status returns to `idle`.
  - An `expiresAt` that does not parse is ignored.
- **A new message while interrupts are pending.** AG-UI requires every run on the thread to resume them.
  - `a2ui-agui-send` asks `Cancel N pending request(s) from AGENT and send?`. On yes, one run carries the message and a `resume` in which every unanswered interrupt is `cancelled` and answered ones keep their answers. On no, nothing is sent.
  - The function `a2ui-agui-send-message` takes an optional CANCEL-PENDING argument to do the same. Without it, it signals `user-error`.
- **An action on another surface while interrupts are pending.** It is not sent, and the echo area says `a2ui: answer AGENT's pending request first (M-x a2ui-goto-waiting)`.

**Pending interrupts count as waiting.**

- `a2ui-tools.el` gains `(a2ui-waiting-add KEY SESSION SURFACE-ID)` and `(a2ui-waiting-remove KEY)`. They keep an alist of external waits, KEY → `(SESSION SURFACE-ID START)`.
- Adding a wait runs `a2ui-waiting-functions` with the session and surface id, then `a2ui-waiting-change-hook`. Removing one runs the change hook.
- `a2ui-waiting` returns these together with the `a2ui_await_action` waits, newest first by start time. Waiters gain a start time as their fourth element for this.
- So the mode line, the off-screen notice and `a2ui-goto-waiting` all see interrupts.
- When an interrupt surface is shown, the client calls `(a2ui-waiting-add (list 'agui AGENT ID) SESSION SURFACE-ID)`.
- The wait is removed when any of these happens:
  - the interrupt is answered (Submit, Approve, Reject, Cancel, or closing the surface);
  - it expires;
  - it is cancelled by sending a new message;
  - the run is aborted;
  - a run starts on that agent without resuming it, or the run that resumes it ends.

#### Schema interrupts: built

Nov 15, 2026. Built as specified above, in `a2ui-agui.el` (section "Interrupts") and `a2ui-tools.el` (`a2ui-waiting-add`, `a2ui-waiting-remove`). Where the spec left a choice open, or the code differs:

- **Field tree.** `a2ui-agui--form` turns the schema into a tree of plists (`:kind`, `:path`, `:id`, `:name`, `:label`, `:required`, `:nullable`, `:type`, `:schema`, `:children`). The agent keeps it per interrupt (`forms` slot) to build the payload on Submit. Kinds: `boolean`, `choice`, `multi`, `date`, `text`, `slider`, `number`, `json`, `object`, `const`, `readonly`.
- **Ids.** A field's component id is `f` followed by its pointer below `/form` (`f/limits/cpu`). Its caption is `ID#about`. A Section's Column is `ID#col`, and with the basic catalog the Card's title is `ID#title`. A root that is not an object is the field `f` at `/form`, labelled `Answer`; so is the whole-payload JSON field of a form over 100 fields.
- **Depth.** The root object is depth 0, and objects at depths 1 to 4 are sections. An object at depth 5 is a JSON field.
- **Empty values.** An empty optional field is left out, including an optional multiple choice with nothing chosen (its `minItems` check passes while empty). An optional object is left out when every field in it is empty, a false CheckBox or nothing chosen. Constants and read-only fields don't count, and a Slider always counts as set. A required nullable field gets no `required` check, and is sent as `null` when empty.
- **Optional objects.** Required checks of the fields inside an optional object are not put on Submit, so an untouched optional object doesn't block it. If the object is partly filled in, Submit's own validation reports them.
- **Submit validation** reports, in field order: `L is required`, the length, pattern and email messages of the check table, `L must be at least A` / `at most B` / `A to B`, `L must be more than A` / `less than B` (exclusive bounds), `L must be a multiple of M`, `L must be one of ...`, `L must be a number`, `L must be a whole number`, `Choose N to M` and `L is not valid JSON`.
- **Answering.** `a2ui-agui--answer` records the entry, removes the wait, deletes the surface and resumes once nothing is unanswered. Deleting the surface runs the agent session's `on-change-fn`, which finds the interrupt already answered. `a2ui-agui--drop-interrupts` clears the pending list before it deletes surfaces, so a drop is never taken for a cancel.
- **Abort.** `a2ui-agui-abort` (now taking an optional AGENT) drops pending interrupts even when no run is in progress, since an interrupt ends its run. The agent's status returns to `idle`.
- **Basic `length`.** It counts an array's items, so `minItems`/`maxItems` checks work on a multiple ChoicePicker.
- **Waits.** `a2ui-waiting` sorts `a2ui_await_action` waits and external waits together by start time, newest first. An await's waiter list entry gained START as its fourth element.
- **Tests** (`test/a2ui-agui-test.el`): the form for a schema using every row of the table, in the Emacs and basic catalogs; payload shapes; submit validation; a bare root; degrading to JSON, deep nesting and the 100-field limit; cancel and close; approve and reject; several interrupts; waiting with the mode line and `a2ui-goto-waiting`; held-back actions and cancel-and-send; expiry; and the recorded fixture `test/fixtures/agui/schema-interrupt.sse`.

### 4. Shared state

The agent's AG-UI state is kept up to date already: `STATE_SNAPSHOT` replaces it, and `STATE_DELTA` patches it with `a2ui-agui-json-patch`, all or nothing. It is sent back in each `RunAgentInput.state`. Two things are new: a viewer, and a read-only mirror inside the agent's surfaces. The client never changes the state, so the AG-UI concerns about conflicting writes from both sides don't arise.

**The viewer.** `M-x a2ui-agui-show-state` shows the current agent's state. It is a read-only surface `a2ui-agui-state` in the agent's session, in the default catalog. With `a2ui-agui-auto-show-state` (default nil) set to t, it opens on an agent's first `STATE_SNAPSHOT` or `STATE_DELTA`. Its data model holds a display copy of the state at `/state`, and it is built like this:

| Value at pointer P (key K) | Component, with id `s` + P (e.g. `s/plan/steps`) |
| --- | --- |
| The whole state | `root`: a Column of an h3 Text `AGENT state`, a caption `Updated HH:MM:SS`, and the top-level keys |
| Object | Section `{title: "K {n}", child}`, with a Column of its keys as the child. Collapsed from depth 2 on. A Section has no binding, so its fold state is renderer-local and survives updates. |
| Non-empty array whose elements are all objects | Section `"K [n]"` around a Table. The Table's `rows` are `{"path": P}`. Its columns are the union of the keys of the first 50 rows, in the order first seen, at most 8, each labelled with its key. Nested values become compact JSON cut to 40 characters in the display copy. At most 500 rows are shown, then a note. |
| Array of 2 or more numbers | Sparkline `{label: K, values: {"path": P}, text: last value}` |
| Other array | Text `**K**: [JSON]`, cut to 200 characters |
| Scalar | Text `**K**: value`. A string is cut to 200 characters, or to its first line plus ` (N lines)`. |
| Empty object or array | Text `**K**: {}` or `**K**: []` |

- The viewer has at most 1000 components. Deeper parts become `… (N more keys; the state is too large to show in full)`.
- Without the Emacs catalog, Sections become Cards and Tables become Text.
- After each state event, the viewer, if it is open, is rebuilt at most once per `a2ui-agui-state-refresh-seconds` (0.5). The timer fires on the trailing edge, so the latest state is always shown.
- A rebuild clears the components, then sends `updateComponents` and `updateDataModel "/"`, as a render replacement does.
- The viewer has no inputs or buttons. Closing it only deletes it, and the command opens it again.

**Mirroring the state into surfaces.**

- Every surface in an AG-UI agent's session, except the viewer and the interrupt surfaces, has `/agui/state` in its data model: a deep copy (`a2ui-json-copy`) of the agent's state.
- It is written after every `STATE_SNAPSHOT` and `STATE_DELTA`, to every such surface. It is also written after operations are applied to a surface: `createSurface`, any `updateDataModel`, `render_a2ui`, `update_a2ui` and `recall_a2ui`. A data update at `/` therefore cannot wipe it.
- It is not throttled. Agents batch their state events, and Charts throttle their own redraws.
- A Table, Chart, Sparkline or list template bound under `/agui/state` therefore follows the state live:

```json
{"id": "pods", "component": "Table", "rows": {"path": "/agui/state/deploy/pods"},
 "columns": [{"label": "Pod", "key": "name"}, {"label": "Ready", "key": "ready"}]}
{"id": "lat", "component": "Chart", "data": {"path": "/agui/state/deploy/latency"},
 "spec": {"mark": "line", "encoding": {"x": {"field": "t", "type": "temporal"},
                                       "y": {"field": "ms", "type": "quantitative"}}}}
```

**Reserved, both ways.** The session's new `reserved-paths` slot is set to `("/agui")` by `a2ui-agui-create`.

- **The agent cannot write it.**
  - A `updateDataModel` at `/agui` or below is refused with `VALIDATION_FAILED` at `/updateDataModel/path`: `"/agui" is reserved: the client mirrors your shared AG-UI state at /agui/state; change it with STATE_SNAPSHOT or STATE_DELTA`. The operation is skipped.
  - A `value` at `/` holding an `agui` key, as `render_a2ui`'s `data` can, gets the same error at `/updateDataModel/value/agui`. That key is dropped, and the rest is applied.
  - `recall_a2ui` data with an `agui` key is refused the same way.
- **The user cannot write it.**
  - `a2ui-set` refuses a path at or below a reserved path, and the echo area says `a2ui: /agui/state mirrors the agent's state and can't be edited`.
  - `updateComponents` refuses, with `VALIDATION_FAILED`, any component whose two-way binding is an absolute path under `/agui`. Those bindings are the `value` of TextField, CheckBox, ChoicePicker, Slider, DateTimeInput and Picker, and every `DataBinding` prop (Table `selection`, Diff `selection` and `edited`). The message is `Inputs can't bind under /agui, which mirrors the agent's state; bind a path of your own`.
  - A relative binding inside a template over `/agui/state` resolves only at render time. A write through it gets the echo-area refusal, not an error.
- **Only the mirror writes it.** The mirror writes through an internal setter that bypasses the reservation.

**Surfaces being edited.**

- The mirror writes only `/agui/state`, so no other path, and no field the user is typing in, is touched.
- While it notifies, the core binds the new variable `a2ui-change-path` to `"/agui/state"`. With it set, the renderer's change handler passes `(SURFACE "/agui/state" nil nil nil)` to the views as the write, as a field edit does. Views whose last render read nothing under `/agui` are then not rendered again (`a2ui-vui--unaffected-p`).
- A view that does show the state re-renders like any agent data update, keeping field contents, which live in the data model.

**Outbound.**

- `a2uiClientDataModel` metadata drops the `agui` key, since the agent has its own state.
- `save_a2ui` drops `agui` from the saved data.
- The render guide sent as context gains one sentence (about 30 tokens): `Your shared state is mirrored read-only at /agui/state in every surface: bind Tables and Charts there for live views; never write /agui.`

#### Shared state: built

Nov 15, 2026. Built as specified above, in `a2ui-agui.el` (section "Shared state"), with the reserved paths in `a2ui-core.el` (section "Reserved paths") and the change path in `a2ui-vui.el`. Where the spec left a choice open, or the code differs:

- **Reserved paths in the core.** The core knows nothing of AG-UI. `a2ui-reserved-path-messages` maps a reserved path to its three messages (`:agent`, `:input`, `:user`), and `a2ui-agui.el` adds the `/agui` entry with the spec's wording. The helpers are `a2ui-reserved-path` (the reserved path a path is at or below), `a2ui-data-without-reserved` (for metadata and `save_a2ui`), `a2ui-write-reserved` (the mirror's setter: no check, no notification) and `a2ui-notify-path` (notifies with `a2ui-change-path` bound). Relative paths are resolved before the check, so `keep/x` is `/keep/x`.
- **Two-way bindings.** A DataBinding prop is found from the catalog schema: `a2ui--ref-shape` has a new shape, `binding`, for `$ref`s ending `/DataBinding`. Inputs' `value` is checked by type (`a2ui--input-types`). A component with ordinary validation errors reports only those.
- **When the mirror is written.** A new core hook, `a2ui-apply-functions`, runs with the session and the changed surface ids after each message is applied and before the renderer is told. `a2ui-agui.el` finds the agent through a weak session-to-agent table and writes the mirror there, so a new surface or a data update at `/` is drawn once, with the state. `a2ui-library-recall` runs the hook too, since it puts the surface in place without a message.
- **`recall_a2ui` data** naming `agui` fails the whole call with the agent message, rather than dropping the key: the call has no separate error channel.
- **Rendering.** The renderer's change handler describes a notification under `a2ui-change-path` as the write `(SURFACE PATH nil nil nil)`, and passes it to modals and inline views as well. It never shows a surface that isn't shown: without that, a surface whose buffer was killed (not deleted) would pop up again on every delta.
- **Viewer ids.** Helper components add a suffix starting with `~` to the value's id: `s/P~keys` (an object's Column), `s/P~table`, `s/P~rows` and `s/P~note` (a long table), `s/P~title` (a Card's title, basic catalog), and `ID~more` for a container's note. Escaped pointers only use `~0` and `~1`, so these never clash with a key. The root's note is `root~more`.
- **Viewer layout.** Top-level keys are depth 1, so Sections are folded from their children on. Values are laid out breadth first, keeping room for one note per container with keys still to lay out, so the viewer never passes 1000 components and what is cut is the deepest part. A state that isn't an object is shown as one value named `state`; an empty one as the caption `The state is empty.`. Without the Emacs catalog, an object is a Card holding a Column whose first child is a Text `**K** {n}`, an array of objects is a Text `**K** [n]: JSON`, and numbers are a Text like other arrays.
- **Display copy.** `/state` holds only what is bound: each Table's rows (the first 500, with only the shown columns, nested values as JSON cut to 40 characters) and each Sparkline's numbers. Everything else is in the Texts.
- **Throttle.** A state event rebuilds an open viewer at once when the last build is at least `a2ui-agui-state-refresh-seconds` old. Otherwise one timer is set for the rest of the interval, and it builds from the state as it is then. `a2ui-agui--clock` and `a2ui-agui--schedule` let tests drive it.
- **Opening and closing.** `a2ui-agui-show-state` (taking an optional AGENT) creates the surface if needed, builds it at once and, when the renderer is loaded, shows it with `a2ui-show-surface`. Its buffer gets a local `kill-buffer-hook` that deletes the surface, so killing the buffer closes it as `C-c C-k` does. `a2ui-agui-auto-show-state` opens it on an agent's first state event only; once closed, it stays closed.
- **A failed patch** leaves the state, the mirror and the viewer as they were: `a2ui-agui-json-patch` is all or nothing, and the reducer reports the event as bad.
- **Example.** `examples/agents/state_agent.py` draws a Chart and a Table bound under `/agui/state` and then only streams `STATE_DELTA` appends; `examples/agents/drive-state.el` plays it in batch Emacs. Checked live: the chart's 18 rows and the viewer arrived through deltas alone.
- **Tests:** viewer components for a sample state in both catalogs, and the caps (rows, columns, cells, strings, 1000 components, breadth first) in `test/a2ui-agui-test.el`; a snapshot then deltas shown in the viewer, through to the buffer; the throttle on a fake clock; auto-show; the mirror after snapshot, delta, render and a data update at `/`; a Table and a Chart bound to the state following a delta, while a surface showing nothing of the state is not rendered again; reserved paths for the agent, the user and inputs, through the tools, `save_a2ui`, `recall_a2ui` and the metadata. The core's rules have their own tests in `test/a2ui-core-test.el`.

### 5. AG-UI frontend tools

**Declared.** `RunAgentInput.tools` holds, in order:

1. `render_a2ui`, unchanged, with the AG-UI toolkits' schema;
2. `update_a2ui`, `save_a2ui`, `list_a2ui` and `recall_a2ui`;
3. `a2ui_catalog`, only when `a2ui-agui-catalog-detail` is nil.

The definitions in item 2 come from `(a2ui-tools-specs HOST NAMES)`. They are the same names, descriptions and parameter schemas that gptel and MCP get, as `{name, description, parameters}`. `a2ui-agui-tools` (a list of names, default all four) lets a user trim them. They add about 1.8 KB, roughly 450 tokens, per run. `a2ui_await_action` is never declared, because over AG-UI a button press arrives as the next run.

**Whether `a2ui_catalog` is exposed.** It is exposed only when `a2ui-agui-catalog-detail` is nil. With `digest` or `schema`, every run's context already carries the catalog, so the tool would spend its definition on every run to repeat it. With nil, only the catalog ids go out, and the tool is the model's one way to learn the components. Its result is then the digest, or the schemas of the components named, as with other hosts.

**Executed locally.**

- Each agent gets an `a2ui-tools-host` over its own session. `a2ui-tools-host-create` gains a `:session` argument. When it is given, the session's `send-action-fn` and `on-change-fn` are left to AG-UI. `a2ui-tools-host-functions` is not run again either, since the session was announced through `a2ui-agui-session-functions`.
- `a2ui-agui--outbound` puts error envelopes into `a2ui-tools--errors` while a tool call is collecting them (`(listp a2ui-tools--errors)`), as `a2ui-tools--outbound` does. Otherwise it handles them as today.
- On `TOOL_CALL_END` for one of these tools:
  1. The client parses the arguments (empty is `{}`).
  2. It runs `(a2ui-tools-call HOST NAME ARGS CALLBACK)`, which is synchronous for these tools.
  3. It appends the result at once as `{"id", "role": "tool", "toolCallId", "content": RESULT}`.

  The tool message follows the assistant message holding the call, as AG-UI requires.
- The call is marked answered, and its result is kept. If a later `MESSAGES_SNAPSHOT` lacks the result, `a2ui-agui--answer-pending` adds it again before the next run.
- Arguments that don't parse are answered `{"status": "error", "error": "update_a2ui arguments: ..."}`.

**Results** are the strings other hosts receive:

| Tool | Result |
| --- | --- |
| `update_a2ui`, `recall_a2ui` | `{"status": "shown", "surfaceId"}`, or `{"status": "invalid", "surfaceId", "errors": [...], "hint"}` |
| `save_a2ui` | `{"status": "saved", "name", "file"}` |
| `list_a2ui` | `{"status": "ok", "uis": [{name, description}...]}` |
| `a2ui_catalog` | The digest text, or JSON of the named schemas |
| any, on failure | `{"status": "error", "error": "..."}` |

**Reserved surface ids.** Ids starting with `a2ui-agui-` belong to the client's interrupt and state surfaces. `render_a2ui`, `update_a2ui`, `save_a2ui` and `recall_a2ui` with such an id are answered `{"status": "error", "error": "Surface ids starting a2ui-agui- are reserved for the client"}`.

**When the client starts another run.** After a `RUN_FINISHED` without interrupts, the client starts a follow-up run when either of these holds:

- `list_a2ui` was called in the run, since the model asked for something it needs;
- an `update_a2ui`, `save_a2ui` or `recall_a2ui` call failed (or a `render_a2ui`, as now), and retries remain under the shared `a2ui-agui-render-retries` count.

Otherwise the client waits for the user, as it does after a render. Rendering, updating, saving and recalling are things the model does for the user, and the user's next action is what moves the thread on.

Recalled surfaces belong to the agent's session, so their buttons start runs like any other surface's. The library directory is the session's directory, the `default-directory` when the agent was connected. The render guide gains: `update_a2ui changes part of a surface; save_a2ui, list_a2ui and recall_a2ui keep named UIs across conversations. They run in Emacs and answer at once.` README's sentence "AG-UI currently exposes only its existing render tool" changes with that story.

#### AG-UI frontend tools: built

Nov 15, 2026. Built as specified above, in `a2ui-agui.el` (`a2ui-agui--tools`, `a2ui-agui--run-tool`) and `a2ui-tools.el` (`a2ui-tools-host-create :session`). Where the spec left a choice open, or the code differs:

- **Host.** The agent struct has a `host` slot, made in `a2ui-agui-create` over the agent's session. The session's directory is the `default-directory` at creation, so that is where the library is found.
- **Order.** `a2ui-agui--local-tools` gives the names in the spec's order, those of `a2ui-agui-tools` and then `a2ui_catalog` when `a2ui-agui-catalog-detail` is nil. Each definition is `(a2ui-tools-specs HOST (list NAME))`, so `a2ui-tools-specs`' own order (catalog before save) doesn't leak. A call is run in Emacs only when its tool is declared now; any other name is left to the agent.
- **Guide.** The sentence is appended to the render guide only while `a2ui-agui-tools` is non-nil.
- **Results.** A call keeps its result as `:result` and is marked `:answered`. `a2ui-agui--answer-pending` answers any ended, unanswered call that has a `:result`, before a render's own answer. A MESSAGES_SNAPSHOT that holds the call but not its answer clears `:answered`, so the result is added again; one that drops the call too leaves it answered, so no orphan result is sent. Arguments that are JSON but not an object are an error too: `{"status": "error", "error": "NAME arguments: arguments must be an object"}`.
- **Reserved ids.** A `render_a2ui` with a reserved `surfaceId` applies nothing and keeps the error as its `:result`, answered before the next run like any render. Operations in `a2ui_operations` or `messages` arguments are not checked.
- **Follow-up runs.** The agent's `run-tools` slot lists `(NAME . FAILED)` for the calls run in Emacs during the current run; `a2ui-agui-run` clears it. A result is failed when its status is `invalid` or `error`. After `list_a2ui` the next run starts without counting a retry; after a failure it counts one, shared with renders. The status line reads `[sending errors back to the agent]` (it read `render errors`).
- **Tests** (`test/a2ui-agui-test.el`): the declared tools per `a2ui-agui-catalog-detail` and `a2ui-agui-tools`, compared with `a2ui-tools-specs`; render, update, save and catalog in one run with their results in the next RunAgentInput; the follow-up after `list_a2ui`; recall into the agent's session; handler errors, unparsable arguments and reserved ids answered as errors, with the retry limit; a reserved render; and a snapshot that drops a result. Validation against the AG-UI 1.0 schema is not added.

### Catalog digest

`scripts/build-emacs-catalog.py` adds both components to `EMACS`, with these schemas and digest lines. The catalog `description` lists them after Sparkline. They add about 170 tokens to the Emacs digest, which becomes about 1,370 tokens, and the README's figure changes with them.

- **Chart:**
  - `spec` is `{"type": "object", "description": "A Vega-Lite subset: mark or layer, encoding, data.values, filter transforms, title."}`.
  - `data` is `ref("DynamicValue", ...)`.
  - `width` and `height` are `ref("DynamicNumber")`.
  - `title` is `ref("DynamicString")`.
  - `action` is `ref("Action")`.
  - `spec` is required.
- **Diagram:**
  - `source` is `ref("DynamicString")`.
  - `language` is `{"type": "string", "enum": ["dot"], "default": "dot"}`.
  - `width` is `ref("DynamicNumber")`.
  - `action` is `ref("Action")`.
  - `source` is required.

```
Chart: spec:{mark|layer,encoding,data?,transform?,title?} data?:path|[objects] width?:num height?:num title?:str action?:action  (a chart drawn from a Vega-Lite subset: marks bar|line|area|point|rect|rule; channels x y x2 y2 color size tooltip with field, type, aggregate count|sum|mean|min|max, bin, timeUnit, scale{domain,zero,type}, axis/legend{title}; transform: filter by field only; colours come from the theme; bind data to a path for live updates; clicking a mark sends action with context.datum)
Diagram: source:str language?:dot width?:num action?:action  (a Graphviz graph from dot source, e.g. "digraph{build->test->deploy}": flows, dependencies, state machines; no image, URL or file attributes; clicking a node sends action with context.nodeId)
```

Heatmap came later (canvas C9), after Chart in `EMACS` and in the description list. `values`, `columns` and `rows` are `ref("DynamicValue")`; `min`, `max`, `width` and `height` `ref("DynamicNumber")`; `title` `ref("DynamicString")`; `action` `ref("Action")`; `values` is required. Its line brings the Emacs digest to about 1,500 tokens:

```
Heatmap: values:path|[[numbers]] min?:num max?:num columns?:strs rows?:strs title?:str width?:num height?:num action?:action  (a grid of numbers drawn as coloured cells, row 0 at the top: matrices, occupancy, spectrograms; up to 250000 cells; null is a gap; colours come from the theme; clicking a cell sends action with context.cell {row,column,value})
```

### Stories

Each story lands with its tests and keeps `eldev test`, `eldev lint` and byte-compilation clean:

1. **Groundwork:**
   - validators;
   - `EXTRA` in `a2ui-dispatch-action`;
   - JSON helpers;
   - external waits.
2. **Chart:**
   - validator unit tests, one per error row;
   - scene tests for aggregation, bins, `timeUnit`, stacking, layers, downsampling and the mark limit;
   - theme derivation against fixed light and dark face sets;
   - hit-testing and keyboard focus;
   - the throttle on a fake clock;
   - golden tests of the fallback;
   - the digest lines.
3. **Diagram:**
   - attribute refusal, with tokenizer edge cases (comments, quoted names, `+` joins, HTML labels);
   - the `dot` command line and environment (no `GV_FILE_PATH`, `SERVER_NAME` set);
   - map parsing and scaling against a pinned two-node graph;
   - a fake `dot` for failure, timeout and a missing binary;
   - late errors in both transports;
   - live tests skipped when `dot` is absent.
4. **Schema interrupts:**
   - the form generated for a schema covering every row of the table;
   - payload building and submit validation;
   - the exact resume shapes for submit, cancel, close, approve and reject;
   - expiry;
   - cancel-and-send;
   - waiting, added and removed;
   - a recorded SSE fixture of an interrupt with a `responseSchema`.
5. **Shared state:**
   - viewer components for a sample state;
   - throttled rebuilds;
   - the mirror after snapshot, delta and render;
   - reserved-path refusals for agent and user;
   - unaffected views not re-rendered.
6. **Frontend tools:**
   - `RunAgentInput.tools` per `a2ui-agui-catalog-detail`;
   - tool results in the history;
   - the follow-up run rules;
   - reserved ids;
   - a RunAgentInput validated against the AG-UI 1.0 schema, as in milestone 3.
