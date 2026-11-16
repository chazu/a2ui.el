# Canvas images for a2ui charts (Emacs 32): design

Nov 16, 2026 · design only, no code yet. Path: `docs/design/canvas.md`.

This doc plans support for Emacs 32's new `canvas` image type (emacs-mirror commit `d5f515e4a3350079330c2e80f3681d140d649c88`, "New image type canvas"). SVG stays the default and the fallback. Canvas is an optional path, used only where it helps and only when `(image-type-available-p 'canvas)` is non-nil. Everything about the Emacs side is taken from the commit's source (`src/image.c`, `src/xdisp.c`, `src/nsimage.m`, `src/nsterm.m`, `lisp/image.el`, `doc/lispref/display.texi`, `doc/lispref/internals.texi`) and from the intro post at monadicsheep.org. Everything about a2ui is from this repository at 0.4.0.

## Decisions in brief

1. **No agent opt-in, and no new Chart props.** a2ui decides per chart. In `auto` mode a Chart is drawn as a *hybrid* when canvas is available and the chart is dense (more than `a2ui-chart-canvas-min-marks` marks, default 2000) or live (its data arrives faster than the SVG throttle allows). Otherwise it is SVG, exactly as today. A user option `a2ui-chart-renderer` (`auto`, `svg`, `canvas`) overrides this. The Chart's catalog entry and digest do not change.
2. **Hybrid layout.** One SVG holds the *frame*: title, tick labels, axis titles, legends and captions. One canvas holds the *plot*: background, gridlines, axis lines, ticks, marks and the focus ring. The two are tiled in the buffer with `(slice …)` display specs over three lines. Text never goes into the canvas.
3. **Rasterise in Lisp.** A new pure library `a2ui-raster.el` rasterises the scene's existing mark nodes into a reused fixnum vector, and the vector reaches the canvas through `:data` and `(canvas-refresh SPEC t)`. The library is the seam a module replaces: an optional C dynamic module (C11, built later at the user's request) draws the same pixels straight into the canvas on Emacs 32 when the user has compiled it. Measurements show the cost is in scene building, which a module does not remove.
4. **One new component, `Heatmap`,** for matrix data (a grid of numbers), where SVG is hopeless. It is drawn on a canvas when one is available, as block-averaged SVG cells otherwise, and as a shade-character grid in text.
5. **Interaction parity.** The keyboard commands are unchanged. Clicks hit-test the canvas. Hover uses a coarse grid of `:map` areas, at most `a2ui-chart-max-marks` of them, rebuilt when the chart is idle.
6. **HiDPI.** One canvas pixel is one SVG user unit, as SVG pixels are today. On NS (the user's port), reading the code shows that canvas images lose `:scale` on their first draw. So canvases there are 1× (2×2 device pixels per canvas pixel on Retina) until a probe confirms otherwise or Emacs is fixed.
7. **Fallback is today's behaviour.** On Emacs 29–31, on Emacs 32 without canvas, and on tty, nothing changes. Every ticket keeps the existing SVG and text goldens byte-identical.

---

## 1. What Emacs 32 provides, from the commit

**The spec.** `(image :type canvas :id SYMBOL :data-width W :data-height H [:data VEC-OR-UNIBYTE] [:file F])`. `canvas_format` (`src/image.c:5475`) recognises only `:type :id :file :data :data-width :data-height :ascent :margin :relief`. `parse_image_spec` skips keywords it does not know (`image.c:1535`, `goto maybe_done`), so the generic properties still apply: `:map`, `:scale`, `:pointer`, `:transform-smoothing`. The lispref text agrees: "Other image properties like `:scale`, `:margin`, `:relief`, `:transform-smoothing` and `:map` are supported."

**Identity, and three pitfalls for a2ui.**
- The canvas object is found by `eq` on the spec, through a weak hash table (`canvas_map`, `canvas_get` at `image.c:5664`). a2ui must therefore keep **the same spec object** across updates. vui must re-insert that object, not a copy.
- The image-cache key is the spec minus `:data` (`filter_image_spec`, `image.c:2283`), compared with `Fequal` (`search_image_cache`, `image.c:2265`). Two specs with the same `:id` and size are therefore `equal`, and one would show the other's pixels. a2ui must give **every spec a fresh `:id`**, made with `make-symbol`, which is unique under `equal`. `create-image` does this with `gensym` (`lisp/image.el`, the commit's only Lisp change).
- `create-image` also adds `:scale default`. With `image-scaling-factor` set to `auto` on a HiDPI X display, that would upscale the canvas. a2ui builds the spec by hand with `:scale 1`, as the SVG path already does (`a2ui-emacs.el:908`).

**Pixels.** ARGB32 is `#xAARRGGBB`. `:data` may be a vector of W×H fixnums or a unibyte string of 4×W×H bytes, little-endian (BGRA), byte-swapped on big-endian hosts (`canvas_apply_data`, `image.c:5567`). `(canvas-refresh SPEC t)` copies `:data` into the canvas's own buffer, bumps a refresh counter and calls `redraw_image_glyphs` (`xdisp.c:32916`). That function walks every window's current glyph matrix and redraws only the glyphs whose image is `EQ` to the spec. It modifies no buffer, so neither vui nor a full redisplay is involved. From a timer or a command, the next redisplay flips the double buffer, and no explicit `redisplay` is needed.

**Resizing.** Changing `:data-width` or `:data-height` on the same spec reallocates the buffer (`canvas_get`). a2ui does not do that. A new size gets a new spec, because the cache key changes anyway.

**Backends** (`canvas_prepare_for_display`, `image.c:5742`):

| Build | Update path | Alpha |
| --- | --- | --- |
| Cairo (GTK3, pgtk) | `memcpy` into the existing Cairo surface; the pattern (and its transform) is kept | Kept in the surface; the source notes it may not be honoured when drawn |
| X without Cairo, Android | per-pixel `PUT_PIXEL` into a new XImage, put into the existing pixmap | Dropped (RGB only) |
| **NS (macOS, the user's port)** | `ns_image_reset` (`nsimage.m:260`) releases the `EmacsImage` and makes a new one with `ns_image_for_XPM`, then `PUT_PIXEL` per pixel | Kept; drawn with source-over onto the face background (`nsterm.m:4335-4347`) |
| Others (w32) | Free and recreate the pixmap per refresh (slower) | Dropped |

**Consequence for a2ui:** always write opaque pixels (`#xFF……`) over an explicit background. Alpha is not portable.

**`:scale` and HiDPI on NS (important).** `lookup_image` loads the image and then calls `image_set_transform`, which on NS stores an `NSAffineTransform` in the `EmacsImage` (`nsimage.m:627`). A new canvas has `c->refresh = 2` and its image `img->refresh = 1`, so the first `prepare_image_for_display` already calls `canvas_prepare_for_display`. On NS that replaces the pixmap with a fresh `EmacsImage` whose `transform` is nil and `smoothing` is NO. `ns_draw_image` applies `img->transform` only when it is set (`nsterm.m:4335`). So **on NS, `:scale` (and `:rotation`) on a canvas is very likely lost from its first draw**: the image is drawn untransformed and clipped to the glyph's scaled box. Ticket C1 confirms this on a real build. Cairo keeps the transform, since it reuses the surface pattern. The NS backing scale applies to SVG only: `svg_load_image` pre-renders at `FRAME_SCALE_FACTOR` (`image.c:12815`), and `FRAME_SCALE_FACTOR` is 2 on Retina NS and pgtk (`frame.h:1057`). So today's chart SVG is crisp on Retina, and a W×H canvas shows each canvas pixel as 2×2 device pixels with nearest-neighbour scaling. Lisp can read the factor with `frame-scale-factor`, which Emacs 31.1 has.

**`:map` on a canvas.** Mouse highlighting reads `:map` from `img->spec` generically, so it works. Because the spec is the live object, mutating its `:map` in place would affect hover immediately, but it would also change the cache key and leave a stale cache entry. a2ui never mutates a shown spec. A new hover map means a new spec (sharing the same `:data` vector) and a new label.

**Batch and tty.** `canvas-refresh` works without a window system frame: Emacs's own `mod-test-canvas/vector-reload` calls it in batch, and the redraw is under `HAVE_WINDOW_SYSTEM`. On a GUI build, `image-type-available-p 'canvas` is also t in batch, since there is no library to load. So detection must check `display-images-p` too. A build without a window system may lack `canvas-refresh` altogether, so also check `fboundp`. Emacs 31.1 here gives `(image-type-available-p 'canvas)` ⇒ nil and `(fboundp 'canvas-refresh)` ⇒ nil.

**Dynamic modules.** `env->canvas_data (env, canvas)` returns `uint32_t *`, which is valid while the spec is alive and its size unchanged. It is in `module-env-32.h`, so a module needs Emacs 32's environment size. After writing, the module calls `canvas-refresh` with RELOAD-DATA nil.

**What the post adds.** Demos run at 20–60 fps: a 250×250 ball, a 960×720 "dots3d" at 60 fps from a C module. Canvas is not related to HTML canvas: there is no drawing API, and no GPU. Data passed as Lisp vectors goes through the GC, which a module avoids. The post says nothing about HiDPI, backends or `:map`.

## 2. Where SVG is weak today (measured)

The Chart pipeline today: data change → vui re-render of the surface → `a2ui-emacs--chart-draw` (throttled to `a2ui-chart-max-redraws-per-second` = 4, `a2ui-emacs.el:736`) → `a2ui-chart-scene` (`a2ui-chart.el:2348`) → `a2ui-chart-svg-string` → `create-image` → new label `[chart TITLE HASH]` → buffer edit → librsvg render → full redisplay of those lines.

Lisp-side cost, measured with `eldev -p emacs --batch` on Emacs 31.1 (byte-compiled; native-comp is broken on this machine) at 640×320, three series:

| Chart | `a2ui-chart-scene` | same, tooltips/cells stubbed out | SVG string | SVG size |
| --- | --- | --- | --- | --- |
| line, 1,000 rows | 19 ms | 6 ms | 0.3 ms | 17 KB |
| line, 5,000 rows (downsampled) | 62 ms | 40 ms | 0.9 ms | 62 KB |
| point, 1,000 | 13 ms | 8 ms | 13 ms | 109 KB |
| point, 5,000 | 73 ms | 48 ms | 27 ms | 536 KB |
| point, 20,000 (limit raised) | 294 ms | 189 ms | 89 ms | 2.1 MB |

librsvg's parse and render time comes on top. It cannot be measured in batch, but a 0.5–2 MB SVG of thousands of circles is slow to rasterise. Weaknesses:
- **Rate.** At most 4 fps by design, and every frame is a new image plus a buffer edit.
- **Density.** More than 5,000 non-line marks is an error (`a2ui-chart.el:2383`), and the SVG grows about 107 bytes per point.
- **Raster data.** A 200×100 matrix as Chart `rect` rows is 20,000 objects, which is over the mark limit.
- **Tooltip formatting** is 35–60% of the scene cost, spent on every datum whether or not it is ever hovered.

## 3. Scope and user-visible API

**Gets a canvas path:**
- **Chart, all marks** (`bar`, `line`, `area`, `point`, `rect`, `rule`), as one decision per chart: all layers go to the canvas, or none do. Per-layer mixing would need two canvases or SVG under a canvas, and Emacs cannot stack images.
- **Heatmap**, a new Emacs-catalog component (§3.2).
- **Pixel sparklines** (optional, last): the `Sparkline` component and Table `display: "sparkline"` cells, behind a user option whose default keeps the text.

**No canvas path:** Diagram. Graphviz produces SVG, and nothing about it is dense or live. Progress, Table and the rest stay as they are.

### 3.1 Chart: a2ui chooses

The agent cannot know whether the user's Emacs has canvas, and the catalog is the same for every client. So the choice is the client's, and the agent's JSON is unchanged.

| Option (new, in `a2ui-chart.el`) | Default | Meaning |
| --- | --- | --- |
| `a2ui-chart-renderer` | `auto` | `svg`: never canvas. `canvas`: hybrid for every chart whenever canvas is usable. `auto`: the rules below. |
| `a2ui-chart-canvas-min-marks` | 2000 | In `auto`, a chart whose marks (counted as `a2ui-chart--mark-count` does, after downsampling) exceed this is drawn as a hybrid |
| `a2ui-chart-max-raster-marks` | 50000 | The mark limit for non-line marks when the chart is drawn on a canvas. It replaces `a2ui-chart-max-marks` (5000) there. Rows are still capped by `a2ui-chart-max-rows`. |
| `a2ui-chart-canvas-max-fps` | 30 | The redraw throttle for hybrid charts, in place of `a2ui-chart-max-redraws-per-second` (4) |
| `a2ui-chart-canvas-hover-cell` | 8 | Hover grid cell size, in logical pixels (§6) |

The `auto` rule:
- A chart is **dense** when its mark count exceeds `a2ui-chart-canvas-min-marks`. With canvas usable, it is built with the raster limit, so the 5,000-mark error is not raised for it.
- A chart is **live** after two consecutive builds were triggered by the throttle timer. That means its data changed again before each 0.25 s interval was up.
- A chart that becomes live switches to the hybrid and stays hybrid for the life of its state (no flapping). A dense chart becomes SVG again only if its mark count falls below 80% of the threshold.

**Agent-visible difference:** a 12,000-point scatter renders on Emacs 32 and fails with the existing message (`Chart would draw 12000 marks; at most 5000; …`) elsewhere. The message is already actionable, and the user can raise `a2ui-chart-max-marks`. The digest is unchanged: it does not mention limits today, and advertising a client-dependent limit would be misleading.

### 3.2 Heatmap (new catalog component)

Matrix-shaped data (occupancy, confusion matrices, spectrograms, correlation grids) as a grid of numbers. Chart's `rect` mark wants one object per cell, which is about 5× larger JSON and is capped at 5,000 cells on SVG.

| Prop | Schema | Meaning |
| --- | --- | --- |
| `values` (required) | `DynamicValue` | An array of rows, each an array of numbers or null (a gap). Row 0 is drawn at the top. Rows shorter than the longest are padded with null. |
| `min`, `max` | `DynamicNumber` | The ends of the colour ramp. By default, the data's range. |
| `columns`, `rows` | `DynamicValue` | Optional arrays of strings that label the axes. By default, indices from 0. Every n-th label is shown when they would overlap, as for Chart bands. |
| `width`, `height` | `DynamicNumber` | As for Chart (clamps 100–2000 and 80–1500; width defaults to the window's) |
| `title` | `DynamicString` | Shown above |
| `action` | `Action` | Sent on a click or RET on a cell, with `context.cell` = `{"row": R, "column": C, "value": V}` (labels too, when given: `"rowLabel"`, `"columnLabel"`) |

- **Limits:** `a2ui-heatmap-max-cells`, default 250,000. Beyond it, a render-time error `Heatmap has 300000 cells; at most 250000; downsample on your side` at `/components/ID/values`. Non-numbers that are not null give `Heatmap values must be numbers or null; row 3, column 7 is a string`.
- **Colours:** the theme's `:ramp` (`a2ui-chart.el:825`), interpolated to a 256-entry ARGB lookup table. Null cells are the theme `:grid` colour. The legend is a gradient, as for Chart's quantitative colour.
- **Drawing:**
  - With canvas, a hybrid, each cell nearest-neighbour scaled to pixels, O(pixels).
  - SVG without canvas: block-averaged to at most `a2ui-chart-max-marks` cells, as `<rect>`s, with a caption `averaged from 300×200 to 70×47 cells`.
  - Text: a grid of ` ░▒▓█` at most 60 columns × 20 rows (block-averaged), then a `min … max` line, the title in bold, and the same caption.
- **Validator:** a literal `values` is checked on arrival (`a2ui-define-validator`); bound values are checked when drawn and reported once, as for Chart.
- **Catalog:** `scripts/build-emacs-catalog.py` adds `Heatmap` to `EMACS` and to the catalog `description` list, and `catalogs/emacs/catalog.json` is regenerated. The digest line:

```
Heatmap: values:path|[[numbers]] min?:num max?:num columns?:strs rows?:strs title?:str width?:num height?:num action?:action  (a grid of numbers drawn as coloured cells, row 0 at the top: matrices, occupancy, spectrograms; up to 250000 cells; null is a gap; colours come from the theme; clicking a cell sends action with context.cell {row,column,value})
```

## 4. Rendering: Lisp or a C module

**Measured Lisp pixel pushing** (byte-code, Emacs 31.1, Apple Silicon, a 640×320 fixnum vector; script in §10). Native-comp would be faster but is unmeasured here.

| Operation | ms per frame |
| --- | --- |
| clear (`fillarray`) | 0.06 |
| fill every pixel as 40×20 cells (heatmap) | 2.1 |
| 20,000 opaque 3×3 dots | 4.1 |
| 1,000-segment polyline (Bresenham, about 160k pixels) | 5.0 |
| 20,000 3×3 dots alpha-blended (read-modify-write) | 40 |
| `copy-sequence` of the vector | 0.16 |
| vector → unibyte BGRA string | 16 |

What follows from these:
- Lisp is fast enough for the pixels at 30 fps, as long as it draws **opaque, pre-mixed colours**. A mark's `opacity` is mixed with the background once, with `a2ui-chart--mix`. Overlaps then do not darken, which is acceptable for v1, and per-pixel blending is ten times slower.
- Use a **vector** for `:data`. A string costs 16 ms to build.
- **The bottleneck is the scene** (§2), not the pixels. A module that only rasterises would save about 5 ms out of 20–70 ms.

**What a module would cost:**
- A C compiler and `emacs-module.h` on the user's machine, since MELPA and ELPA cannot ship binaries. vterm and jinx compile on first use.
- A platform matrix: macOS arm64 and x86_64, Linux, Windows.
- It only works on Emacs 32 (`canvas_data` is in `module-env-32.h`).
- A crash class Lisp cannot have: the buffer pointer is invalid once the size changes.
- A second implementation to test, and CI cannot load it without a toolchain.

**Recommendation: Lisp by default.** `a2ui-raster.el` is pure, with no buffers and no canvas calls, and runs on Emacs 29+. Its functions take an `a2ui-raster` struct (width, height, pixel vector). That struct is the seam for the module.

**The module exists (C11, Nov 16, 2026).** It was planned to wait for C7 to show the pixel stage missing 30 fps (C7 showed the scene missing it instead), and was built anyway at the user's request. It is opt-in, and Lisp stays the default and the fallback:
- **Source.** `module/a2ui-raster-module.c`, GPL-compatible (`plugin_is_GPL_compatible`), with every primitive above except `colour` and `to-ppm`, plus a batch of discs or rings (`a2ui-raster-discs`) and cells (`a2ui-raster-cells`, nearest-neighbour cell scaling for heatmaps). Coordinates arrive rounded as the Lisp rounds them, and the C repeats the Lisp's arithmetic, so the pixels are identical; the tests check every exact picture and golden.
- **Compiling.** `M-x a2ui-raster-module-compile`, as jinx and vterm do: `$CC` or `cc`/`gcc`/`clang`, `a2ui-raster-module-compile-flags` (`-O2 -fPIC -shared`), `-lm`, and the directory of an `emacs-module.h` of this Emacs's major version (`a2ui-raster-module-include-directories`, the `include` directories above `invocation-directory`, `source-directory`'s `src`, then `/opt/homebrew/include`, `/usr/local/include`, `/opt/local/include`, `/usr/include`). The output is `a2ui-raster-module` plus `module-file-suffix` in a2ui's directory, renamed over any old one, then loaded. `a2ui-raster-module-auto-load` (t) loads it in later sessions. Packages ship `module/` as source only; nothing in CI compiles it.
- **When it is used.** A raster attached to a target (`a2ui-raster-attach`) draws through the module. The painters attach to a canvas spec only when `a2ui-raster-module-canvas-p`: Emacs 32 or later, the module loaded at the expected interface version, built against Emacs 32's header (`canvas_data` is in `module-env-32.h`; a module built against an older header loads but declines canvases), and `a2ui-raster-module-inhibit` nil. Each call fetches `env->canvas_data` again, checks it for NULL, reads the spec's `:data-width` and `:data-height` after it (`canvas_get` has just made the buffer that size), and never keeps the pointer. The canvas is then refreshed with RELOAD-DATA nil. A new spec over the same raster gets the old canvas's pixels by a copy in C.
- **Fallback.** Before Emacs 32, without a compiler, without a compiled module, or after the module signals part way (the raster is detached and painted again whole in Lisp, and the canvas reloads `:data`), the Lisp path runs, with no error and no message.
- **Measured** (byte code, Emacs 31.1, the module drawing into its own buffers): a 5,000-point line chart paints in 2.1 ms against 8.0 ms, a 5,000-point scatter in 5.6 ms against 7.1 ms (the painter's node walk dominates), a 1,000-vertex area in 0.8 ms against 13 ms. A call costs about 0.13 µs. On Emacs 32 a canvas target adds a `canvas_data` lookup per call and saves the refresh's copy of `:data`; neither is measured yet. `benchmarks/a2ui-raster-bench.el` (`a2ui-raster-bench-module`) has the table.

**How the painter gets geometry.** It reuses the scene. `a2ui-chart--draw` already emits marks as a small SVG vocabulary:
- `rect` (`x y width height fill opacity`);
- `circle` (`cx cy r`, `fill` or `stroke`/`stroke-width`);
- `path` whose `d` holds only `M`, `L` and `Z` (`a2ui-chart--path-data`, `a2ui-chart.el:2182`);
- `line`;
- a clip `g`.

The painter interprets exactly these nodes, so chart geometry has one source. Text nodes are never marks. Splitting the scene's nodes into frame and marks is ticket C3.

**Primitives in `a2ui-raster.el`:**
- `clear`, `fill-rect`, `hline` and `vline`;
- `line` (Bresenham with a square brush for widths over 1);
- `polyline` (with breaks);
- `disc` and `ring` (precomputed offset stamps per radius);
- `polygon` (an even-odd scanline fill, for areas);
- `save-region` and `restore-region` (for the focus ring);
- `colour`, from a hex string to ARGB, opaque and pre-mixed;
- `to-ppm`, binary P6, for goldens.

All clip to the raster.

## 5. Display: the hybrid frame

**Geometry.**
- The scene's `:plot` (`a2ui-chart.el:2470`) is in floats. In hybrid mode, the scene also returns `:canvas (X0 Y0 X1 Y1)` in integers: the plot rect rounded outward and inset by 4 px on the left and bottom, so that the axis lines and the 4 px tick marks are inside the canvas.
- The frame SVG holds every node except gridlines, axis lines, tick marks and marks. Nothing in the frame may draw inside the canvas rect.
- Marks are clipped to the canvas rect. A point on the domain edge can be cut by up to its radius; the "nice" domains make that rare.

**Buffer layout.** The label is three lines, each glyph an image or a slice of the one frame SVG F (`(slice X Y W H)` display specs, the mechanism of `insert-sliced-image`):

```
line 1:  [F slice 0,0      W × Y0]
line 2:  [F slice 0,Y0     X0 × CH] [CANVAS CW × CH] [F slice X1,Y0  (W−X1) × CH]
line 3:  [F slice 0,Y1     W × (H−Y1)]
```

**Rules that keep the tiles seamless:**
- Every image uses `:ascent 'center`. Lines 1 and 3 must be at least one default line tall (in device pixels). The layout takes a new `:strip-min` argument and grows the top padding and bottom margin to meet it. Otherwise the newline's font height opens a gap.
- Each newline in the label gets `line-spacing 0`, which overrides the buffer's and the frame's spacing.
- A slice of zero width or height is omitted.
- vui's vstack re-indents after every newline in a child's text (`vui--indent-lines`), so all three lines shift equally.
- In hybrid mode the chart width is clamped to the window body width whenever a window shows the buffer. A wrapped line 2 would break the picture.

**The label text** is `[chart TITLE canvas FRAMEHASH]`. It changes only when the frame SVG changes, so a marks-only update leaves the buffer untouched. vui re-inserts the same propertized string, and the canvas spec stays `eq`.

**The canvas spec**, built by hand:

```elisp
(list 'image :type 'canvas :id (make-symbol "a2ui-chart")
      :data-width CW :data-height CH :data PIXELS   ; the raster's vector, reused
      :scale 1 :ascent 'center :transform-smoothing nil
      :map HOVER-MAP)                              ; nil while live
```

The frame is `(create-image SVG 'svg t :scale 1 :ascent 'center)`, with no `:map`, so batch tests can make it.

## 6. Interaction

- **Clicks.** The keymap is the one in `a2ui-emacs--chart-commands` (`a2ui-emacs.el:847`): `[mouse-1]` and `[a2ui-chart mouse-1]` hit-test, and `down-mouse-1` is ignored. In hybrid mode the click command:
  1. checks that `(posn-image (event-start EVENT))` is `eq` to the canvas spec (clicks on the frame do nothing);
  2. adds the canvas offset `(X0 . Y0)` to `posn-object-x-y`;
  3. calls `a2ui-chart-hit` on the scene's hotspots (`a2ui-chart.el:2526`), whose shapes are in chart coordinates.

  A linear scan of 50,000 shapes per click takes a few milliseconds. A uniform-grid index is an optimisation to add only if measured. The action is `(a2ui-dispatch-action SURFACE C SCOPE (a2ui-obj "datum" DATUM))`, unchanged: the agent still gets `context.datum`. Heatmap sends `context.cell`.
- **Hover.** One map area per datum is unbounded for dense data, and `find_hot_spot` scans the map on every motion. Instead:
  - When the chart is static, or idle for 0.5 s, the plot is cut into cells of `a2ui-chart-canvas-hover-cell` logical pixels, grown until there are at most `a2ui-chart-max-marks` non-empty cells.
  - Each non-empty cell is one `rect` area with id `a2ui-chart`, `pointer hand`, and a `help-echo` of the topmost datum's tooltip, plus `\n(and N more here)` when the cell holds more than one datum. The tooltips are formatted only at that point (lazy tooltips, C3).
  - Installing a new map means a new canvas spec and a new label (§1). That happens only when idle, so the buffer edit is cheap.
  - While a chart is live, its spec has no `:map`, and hover shows nothing. Clicks and keys still work.
  - C1 tests a cheaper alternative: one plot-wide area whose `help-echo` is a function computing the nearest datum from `mouse-pixel-position`. If it updates on every motion on NS, it replaces the grid.
- **Keyboard.** The bindings are identical (`n`/`p`/`<right>`/`<left>`, `<down>`/`<up>` across series, `<home>`/`<end>`, `?`, RET; `a2ui-emacs.el:847-893`), as is the datum order. `show` uses a new accessor `a2ui-chart-hotspot-echo`, because hybrid hotspots carry no pre-formatted `:echo`.
- **Focus.** Focus is drawn into the canvas, not by re-encoding the SVG. The painter saves the pixels under the ring, draws a 2 px ring (`ring` for circles, a rect outline for bars and cells) in the theme's `:focus` colour, and calls `canvas-refresh`. Moving focus restores the saved pixels first, so no full repaint is needed. Focus stays renderer-local (`a2ui-vui-local`), as today.
- **Heatmap keys.** Arrow keys move by cell, `<home>`/`<end>` go to the first and last cell, and `n`/`p` step in row-major order. RET sends the action, and `?` shows `row, column: value`.

## 7. Theming, HiDPI, layout and resizing

- **Theme.** The colours come from the same `a2ui-chart-theme` plist (`a2ui-chart.el:762`). The canvas fills with `:bg`, the `default` face background, because alpha is not portable. Today's SVG fills nothing, so in a region with a different background (`hl-line`) the plot will show a box. That is accepted.
  - Colours become ARGB through `color-values-from-color-spec` for hex, not `color-values`, which approximates in batch.
  - The theme hooks (`a2ui-emacs--chart-theme-changed`, `a2ui-emacs.el:798`) already refresh every chart. A theme change alters the input, so the frame and the pixels are rebuilt.
- **Pixel units.** Sizes come from `a2ui-emacs--chart-size` (`a2ui-emacs.el:975`): the logical size times `(image-compute-scaling-factor image-scaling-factor)`. On X and Cairo HiDPI (factor 2) that is device pixels, and the canvas gets the same numbers, so it is crisp. On NS and pgtk with `(frame-scale-factor)` = 2, the frame SVG is pre-rendered at 2×, but the canvas is shown at 1 canvas pixel per logical pixel: crisp-edged 2×2 blocks, a little coarse next to the text.
- **Supersampling (C8).** Only where the backend keeps `:scale`: a canvas of 2·CW × 2·CH with `:scale 0.5`. The map and click coordinates are then logical, ×2 into canvas pixels. Gate it on `(frame-scale-factor)` > 1 and a capability test, so NS is off until Emacs carries the transform across `ns_image_reset`. That is a small upstream fix: copy `transform` and `smoothing` to the new `EmacsImage`, or re-run `image_set_transform`. See §11.
- **Resizing.** The existing hooks (`a2ui-emacs--chart-watch-width`, `a2ui-emacs.el:788`; `window-size-change-functions`) refresh the surface. A new size means a new scene, a new raster, a new canvas spec and a new label. The old spec becomes garbage, and Emacs frees its buffer on the next canvas allocation or `clear-image-cache` (`canvas_free_unused`, `image.c:5534`). Replaced frame SVGs are `image-flush`ed. C6 checks whether today's SVG path, which makes a new image every redraw, should flush too.

## 8. Live updates

The path stays the same: a data write → read tracking → vui re-render → the Chart render function. a2ui needs no new subscription mechanism. In hybrid mode, the render:

1. Computes the input as today: spec, rows, size, font, title, theme, graphical. The per-chart state in `a2ui-emacs--charts` (`a2ui-emacs.el:695`) gains `mode` (`svg` or `canvas`), `raster`, `canvas-spec`, `frame-nodes`, `frame-image`, `hover-timer` and `timer-builds`.
2. Reuses everything when the input is `a2ui-json-equal` to the last one.
3. Otherwise throttles through the same `a2ui-emacs--chart-draw` state machine, with an interval of `1 / a2ui-chart-canvas-max-fps`. The last change is always drawn, by one timer per chart, as today.
4. When a build is due:
   1. Builds the scene with lazy tooltips.
   2. If the frame nodes are `equal` to the last ones, keeps the frame image and the label. Otherwise it makes a new frame SVG, flushes the old one, and changes the label.
   3. Clears and paints the raster, re-applies focus, and calls `(a2ui-emacs--canvas-refresh SPEC)`, a wrapper around `canvas-refresh` with RELOAD-DATA t, which tests stub.
   4. Drops the hover map if one is shown, and (re)starts a 0.5 s idle timer that installs a new one.
5. Returns the same vnode. vui finds the text unchanged, and the canvas has already been redrawn by `canvas-refresh`. The render runs from vui's render timer, so redisplay follows on its own.

**Budget at 30 fps (33 ms).**
- Pixels: under 6 ms.
- Scene, with lazy tooltips: about 6 ms at 1,000 line points and about 40 ms at 5,000.
- A full re-render of a vui surface: unmeasured.
- `a2ui-json-copy` and `a2ui-json-equal` on the rows: unmeasured.

So the realistic target is **30 fps up to about 2,000 points**. Above that the throttle degrades gracefully. C7 measures this end to end and decides whether a scene fast path is needed. Such a path would keep the records between frames, re-map only the scales, and skip the deep copy in favour of a data-model version counter.

**Who drives 30 fps.** Not a model's tool calls. The producer is a backend sending AG-UI `STATE_DELTA` or `updateDataModel` over SSE, or local Lisp calling `a2ui-set` (`examples/live-chart.el`).

## 9. Feature detection and fallback

```elisp
(declare-function canvas-refresh "image.c" (image &optional reload-data))

(defun a2ui-emacs-chart-canvas-p ()
  "Return non-nil when this frame can show a Chart on a canvas."
  (and (not (eq a2ui-chart-renderer 'svg))
       (a2ui-emacs-chart-graphical-p)          ; display-images-p and svg (a2ui-emacs.el:762)
       (image-type-available-p 'canvas)
       (fboundp 'canvas-refresh)))
```

| Environment | Chart | Heatmap |
| --- | --- | --- |
| Emacs 32 GUI with canvas and SVG | hybrid when dense or live, else SVG | hybrid |
| Emacs 29–31 GUI, or 32 without canvas | SVG, as today (5,000-mark limit) | block-averaged SVG |
| No SVG (no librsvg), tty, batch | text, as today (`a2ui-emacs--chart-text`) | shade grid |

- A frame without SVG gets text even when it has canvas: the hybrid needs the frame SVG.
- `canvas-refresh` is called only through `a2ui-emacs--canvas-refresh`.
- `eldev compile --warnings-as-errors` stays clean on 29.1 because of `declare-function`.
- The library layer (save/recall) stores JSON only. Renderer state, canvas included, is never saved.

## 10. Testing

Run with `eldev test` (not plain `emacs --batch`; see the repository facts). The CI matrix is 29.1, 29.4, 30.1 and snapshot (`.github/workflows/test.yml`), and every test except one group must pass on all of them without canvas.

**Unit-testable everywhere (pure Lisp):**
- **`a2ui-raster`:**
  - exact vectors for tiny rasters (8×8): clipping at every edge, line octants, widths, discs and rings, polygon even-odd, save and restore;
  - goldens as binary PPM in `test/golden/raster/*.ppm`, rewritten with `A2UI_UPDATE_GOLDEN=1` as the chart SVG goldens are, and viewable in Preview or with `display`;
  - colour conversion from hex, with pre-mixed opacity.
- **The scene split:**
  - every existing golden in `test/golden/chart/` stays byte-identical, which proves the SVG path did not move;
  - new goldens: `NAME-frame.svg` and `NAME-marks.ppm` for each hybrid case;
  - the canvas rect and strip minimums;
  - lazy tooltips equal the eager ones.
- **The hover grid:** cell counts, the cap, topmost datum, "and N more".
- **Hit-testing** with the canvas offset.
- **The component, with stubs:**
  - `a2ui-emacs-chart-canvas-p` ⇒ t, and `a2ui-emacs--canvas-refresh` recording its calls;
  - the label's structure: 3 lines, slices, one canvas spec with a fresh uninterned `:id`;
  - spec `eq` and label `equal` across a data-only update, and both new on resize;
  - refresh count, and the throttle at `a2ui-chart-canvas-max-fps` with `a2ui-chart--now` bound and `a2ui-emacs--chart-schedule` stubbed (`test/a2ui-emacs-test.el` already does this);
  - the live switch after two timer builds, and no flapping;
  - the idle hover timer installs a map and a new spec;
  - a click event built with a posn whose image is the canvas spec sends `context.datum`, and a click on a frame slice sends nothing;
  - keyboard focus repaints the ring (check the saved and restored pixels in the vector).
- **Heatmap:** the validator and its messages; block-averaging; the shade-grid golden in `test/golden/catalog/Heatmap.txt`, through the existing catalog fixture mechanism (`test/fixtures/catalog/`); the digest line (`a2ui-emacs-digest`).

**Emacs 32 only** (`skip-unless (fboundp 'canvas-refresh)`, so likely skipped on CI if snapshot is built without a window system): one test passes a2ui's real spec to `canvas-refresh` and expects no error, as Emacs's `mod-test-canvas/vector-reload` does in batch.

**Not testable in batch, so manual, via scripts:**
- the pixels actually on screen;
- NS `:scale` behaviour;
- seamless slicing under `line-spacing` and `text-scale-adjust`;
- hover tooltips;
- frame rate;
- alpha.

`examples/canvas-probe.el` (C1) and `examples/live-canvas-chart.el` (C7) are run by hand on an Emacs 32 GUI build. Benchmarks go in `benchmarks/` (the §4 numbers came from a throwaway script that the C2 ticket turns into `benchmarks/a2ui-raster-bench.el`).

## 11. Risks and open questions

1. **NS drops `:scale` on canvases** (§1, from reading `canvas_prepare_for_display` and `ns_image_reset`). Impact: 1× canvases on Retina next to 2× text. Action: C1 confirms, and an upstream report and patch (carry `transform` and `smoothing` across `ns_image_reset`, `nsimage.m:260`) unblocks C8. Open: whether to send that patch.
2. **Seams in the sliced layout:** `line-spacing`, `text-scale-mode`, a different default font height in the surface buffer, a wrapped line 2, `display-line-numbers`, or a fringe or margin change. Mitigation: the strip minimums, `line-spacing 0` on the newlines, and the width clamp. C1 checks each case on NS. Fallback if seams cannot be avoided: give the canvas the full chart height and keep the frame on lines 1 and 3 only. Open: is there a case vui makes worse, such as a face or `line-prefix` on the label?
3. **The scene is the bottleneck,** not the pixels. Above about 2,000 live points, 30 fps is not reached. C7 measures, and a scene fast path is a follow-up, not part of this plan.
4. **Capability-dependent mark limit:** the same agent JSON renders on one client and errors on another. Accepted; the message tells the agent to aggregate. Open: should `a2ui_catalog` report the client's limits?
5. **Visual difference** between the hybrid and SVG: no antialiasing in v1, opaque overlaps, and a filled background. A live chart switching from SVG to canvas changes look once. Open: add a 2× supersampled AA pass for lines where the budget allows?
6. **Memory:** about 12 bytes per canvas pixel (an 8-byte fixnum in the vector, 4 in the canvas buffer) plus the backend pixmap. That is about 3.3 MB for 640×320, and 4× at HiDPI. Old specs are freed only after GC plus the next canvas allocation or `clear-image-cache`.
7. **Image-cache growth from frame SVGs** during long streams, and possibly from today's SVG path, which creates a new image per redraw. C6 adds `image-flush` and a check.
8. **Hover during streams** is off. Open: is that acceptable, or is the function-valued `help-echo` (C1) needed?
9. **The canvas API may change** before Emacs 32 is released (it is on master). Everything goes through `a2ui-emacs-chart-canvas-p`, `a2ui-emacs--canvas-refresh` and one spec builder, so a change touches three functions.
10. **No Emacs 32 here:** this machine has Emacs 31.1. C1, C7 and the manual checks need an Emacs 32 NS build (the user's).
11. **The C1 probe exists; its results are pending.** `examples/canvas-probe.el` adds `M-x a2ui-canvas-probe`. It puts one case per C1 question in a buffer, asks y/n about what needs eyes (`:scale 0.5` on first draw and after refreshes, `:map` hover, the seams with `line-spacing` 0.2 and with text scaled +1, alpha), and measures the rest: function `help-echo` calls per motion, `posn-image` `eq` and `posn-object-x-y` from a click, and `canvas-refresh` rate from a 33 ms timer at 640×320 and 1280×640. It writes `*a2ui canvas probe report*` with one PASS, FAIL or SKIP line per question. It has not been run on an Emacs 32 build, so none of the expectations in §1, §5 and §6 (NS dropping `:scale`, seamless slices, the function `help-echo`) is confirmed yet. Results are pending a run on the user's NS build. Paste the report here when it is done. Without canvas, the probe says so and exits (`test/a2ui-examples-test.el` checks this in batch).
12. **Raster conventions (C2, done).** `a2ui-raster.el` reads a *point* (lines, polylines, discs, rings, hlines, vlines) as the pixel containing it, `(floor x)`, and an *area* (rectangles, polygons) as the pixels whose centres it contains, as SVG does, so a rect from 0 to 8 covers pixels 0–7. A line of width W stamps a W×W square moved up and left by ⌊W/2⌋, so a width-2 line on the boundary x = 3 covers pixels 2–3, as the SVG stroke does. Discs hold the offsets with dx² + dy² ≤ (r + ½)², so radius 1 is a 3×3 dot. The painter (C4) should pass SVG coordinates unchanged. Measured with `benchmarks/a2ui-raster-bench.el` (byte code, Emacs 31.1): 20,000 3×3 dots 7.8 ms, a 1,000-segment polyline 2.3 ms (7.8 ms at width 2), a 1,000-vertex area polygon 12.8 ms. Open: no line caps or joins beyond the square brush, so wide polylines have square corners.
13. **Painter (C4, done).** `a2ui-chart-paint` reads the scene's `:mark-nodes` with the attributes `a2ui-chart--paint-attributes` lists per tag. Any other tag, attribute, child or path command (only absolute `M`, `L`, `Z`) signals `a2ui-chart-error`. A missing fill is the scene's `:fg`, as the SVG's enclosing `g` gives it. Hybrid scenes now carry `:bg`. An SVG circle of radius r becomes a raster disc of radius ⌊r⌋, and a stroke of width w a ring of radius ⌊r + w/2⌋. A clip `g` saves the pixels outside its clip rect and puts them back after its children. Rect strokes, such as the focus outline, are four bands centred on the edges as in SVG. `a2ui-chart-paint-focus` paints `a2ui-chart--focus-node`, so the ring matches the SVG outline. `a2ui-chart-hover-map` bins hotspot centres (`:x`, `:y`) into cells from the canvas origin, doubling the cell until at most LIMIT are occupied. Goldens: `test/golden/chart/NAME-marks.ppm` for every golden chart, the same 400×240 as `NAME-frame.svg`. Measured (byte code, Emacs 31.1, 640×320): 20,000 default-size points (7×7 discs) paint in 35 ms, a 1,000-point line in 5 ms and a 5,000-point line in 17 ms. The hover map for 20,000 points takes 9 ms.

## 12. Implementation plan

The tickets are in dependency order. Each is mergeable on its own and keeps `eldev test`, `eldev lint` and `eldev compile --warnings-as-errors` clean on Emacs 29.1 and later. Each leaves behaviour on Emacs 29–31 and tty unchanged, with existing goldens byte-identical, and adds a short note to DESIGN.md's new "Canvas" subsection (C5 creates it; earlier tickets append to this doc's §11 instead).

### C1. Canvas probe on an Emacs 32 GUI build
- **Scope:** a standalone script, with no a2ui runtime changes. It answers the open questions on the user's NS build:
  - Does `:scale 0.5` survive the first draw and later `canvas-refresh` calls?
  - Does `:map` hover and `help-echo` work on a canvas? Does a function-valued `help-echo` on one area update on each motion?
  - What does `posn-object-x-y` give, and is `posn-image` `eq` to the spec?
  - Are three-line sliced layouts seamless with `line-spacing` 0.2 and with `text-scale-adjust` +1?
  - What frame rate does `canvas-refresh` reach at 640×320 and 1280×640 from a 33 ms timer?
  - Does alpha show?
- **Files:** `examples/canvas-probe.el` (new); `docs/design/canvas.md` (results appended to §1 and §11).
- **Depends on:** nothing.
- **Acceptance:**
  - `M-x a2ui-canvas-probe` on Emacs 32 GUI opens a buffer with each case and writes a report buffer with a pass/fail line per question and the measured fps.
  - On Emacs without canvas, it says so and exits.
  - The results are recorded in this doc.

### C2. `a2ui-raster.el`: a pure pixel-buffer library
- **Scope:**
  - `cl-defstruct a2ui-raster` (width height pixels);
  - `a2ui-raster-create`, `-clear`, `-colour` (hex plus opacity over a background → opaque ARGB fixnum);
  - `-fill-rect`, `-hline`, `-vline`, `-line` (width ≥ 1), `-polyline` (nil breaks), `-disc`, `-ring`, `-polygon` (even-odd scanline);
  - `-save-region` and `-restore-region`;
  - `-to-ppm` (binary P6 unibyte string).

  Everything clips to the raster, and nothing touches buffers, frames or canvas. Required by nothing yet.
- **Files:** `a2ui-raster.el` (new, with the usual header and `Package-Requires` unchanged); `test/a2ui-raster-test.el` (new); `test/golden/raster/` (new, `.ppm`); `benchmarks/a2ui-raster-bench.el` (new, the §4 cases).
- **Depends on:** nothing.
- **Acceptance:**
  - exact-vector tests for 8×8 cases: each primitive at each edge, line octants, width 2, disc radii 1–5, a ring, an even-odd polygon, save and restore round-trip;
  - goldens regenerate with `A2UI_UPDATE_GOLDEN=1`;
  - the bench prints per-op ms, and 20,000 opaque 3×3 dots at 640×320 stays under 10 ms byte-compiled on the reference machine (recorded in the bench's commentary);
  - `eldev lint` (package, checkdoc) is clean.

### C3. Split the Chart scene into frame and marks, with lazy tooltips
- **Scope** (`a2ui-chart.el` only):
  - `a2ui-chart-scene` gains keys `:canvas` (non-nil: hybrid layout), `:strip-min` (pixels), `:max-marks` (default `a2ui-chart-max-marks`) and `:lazy-tooltips`.
  - In hybrid layout, the scene adds `:frame-nodes` (everything but gridlines, axis lines, tick marks and marks), `:mark-nodes` (gridlines, axis lines, ticks and marks, in draw order), and `:canvas (X0 Y0 X1 Y1)` (integers; the plot rounded outward plus a 4 px left and bottom inset), and enforces `:strip-min` on the top and bottom strips.
  - With `:lazy-tooltips`, hotspots omit `:tooltip`, `:echo` and `:cells`, and keep what is needed to compute them. New accessors `a2ui-chart-hotspot-tooltip`, `a2ui-chart-hotspot-echo` and `a2ui-chart-hotspot-cells` work for both kinds.
  - `a2ui-chart-frame-svg` encodes `:frame-nodes` like `a2ui-chart-svg`.
  - Hotspots are capped by `:max-marks`.
  - The default call (no new keys) returns exactly what it returns today.
- **Files:** `a2ui-chart.el`; `test/a2ui-chart-test.el`; `test/golden/chart/*-frame.svg` (new).
- **Depends on:** nothing.
- **Acceptance:**
  - all existing chart goldens are unchanged;
  - lazy accessors return strings `equal` to the eager `:tooltip`, `:echo` and `:cells` for every hotspot of the golden cases;
  - for each mark type there is a frame golden, and a check that no frame node lies inside `:canvas`;
  - `:strip-min` is honoured with and without a title and x axis;
  - a 20,000-point scatter builds with `:max-marks 50000`;
  - the scene time for a 5,000-point line chart with `:lazy-tooltips` is at most 70% of the eager time (assert loosely, or record it in the bench).

### C4. Paint a Chart scene into a raster
- **Scope** (`a2ui-chart.el`):
  - `a2ui-chart-paint SCENE RASTER`: clear to the theme `:bg`, then interpret `:mark-nodes` (rect, circle filled or stroked, line, path `M`/`L` stroke, `M`/`L`/`Z` fill, clip `g`) offset by the canvas origin, with opacity pre-mixed.
  - `a2ui-chart-paint-focus SCENE RASTER INDEX SAVED`: restore SAVED, save under the new ring, draw a 2 px ring or outline in `:focus`; return the new saved region.
  - `a2ui-chart-hover-map SCENE CELL LIMIT`: the grid map of §6, in canvas coordinates, ids `a2ui-chart`.
- **Files:** `a2ui-chart.el`; `test/a2ui-chart-test.el`; `test/golden/chart/*-marks.ppm` (new).
- **Depends on:** C2, C3.
- **Acceptance:**
  - a marks golden for bar, stacked bar, line with breaks, area, point (filled and outline), rect heatmap, rule and a layered chart;
  - focus ring paint and restore leaves the raster identical to before (`equal` vectors);
  - the hover map has at most LIMIT areas, its cell grows to meet the limit, and each tooltip names the topmost datum and "and N more";
  - the painter rejects (signals) a node shape outside the vocabulary, so a future change to `a2ui-chart--draw` cannot silently drop marks.

### C5. Hybrid Chart display for static charts
- **Scope** (`a2ui-emacs.el`, Chart section):
  - `a2ui-emacs-chart-canvas-p` and the `a2ui-emacs--canvas-refresh` wrapper, with `declare-function`;
  - the new options `a2ui-chart-renderer`, `a2ui-chart-canvas-min-marks`, `a2ui-chart-max-raster-marks` and `a2ui-chart-canvas-hover-cell` (`defcustom`s in `a2ui-chart.el`);
  - the `auto` rule for density (not liveness, which is C6);
  - the spec builder (§5) with `make-symbol` ids;
  - the three-line sliced label with `line-spacing 0` newlines, and the width clamp;
  - clicks gated on `posn-image`, with the canvas offset;
  - keyboard commands through the C3 accessors;
  - focus drawn into the canvas (C4);
  - a hover map built once per static draw;
  - the new state fields;
  - theme and resize, through the existing hooks.

  DESIGN.md gets a "Canvas" subsection under Chart that links to `docs/design/canvas.md` and records what was built.
- **Files:** `a2ui-emacs.el`; `a2ui-chart.el` (options); `test/a2ui-emacs-test.el`; `DESIGN.md`; `README.md` (one sentence under Chart: "On Emacs 32, dense charts draw on a canvas").
- **Depends on:** C4; read C1's results first if they exist.
- **Acceptance** (with `a2ui-emacs-chart-canvas-p` and `a2ui-emacs--canvas-refresh` stubbed):
  - a 3,000-point scatter renders as 3 lines, with exactly one canvas spec (uninterned `:id`, `:scale 1`, `:data` the raster vector);
  - a 500-point chart is still SVG in `auto` and hybrid with `a2ui-chart-renderer` set to `canvas`;
  - a 12,000-point scatter renders (no mark-limit error), and with canvas unavailable it gives today's error;
  - re-rendering with the same input calls refresh 0 times and keeps the label `equal`;
  - a click on the canvas sends `context.datum`, and a click on a slice sends nothing;
  - `n` then RET sends the focused datum, and the ring pixels change and are restored on the next `n`;
  - a theme switch rebuilds the frame and the pixels;
  - with the real functions on Emacs 31, every existing test passes unchanged.

### C6. Live hybrid charts
- **Scope:**
  - The throttle uses `1 / a2ui-chart-canvas-max-fps` in hybrid mode (new `a2ui-chart-canvas-max-fps`).
  - A marks-only change repaints and refreshes without changing the label; a frame change makes a new frame image (`image-flush` of the old one) and label.
  - The `auto` liveness rule: two consecutive timer-driven builds switch a chart to hybrid; it never switches back while live; the density hysteresis is 80%.
  - The hover map is removed on each live build, and a 0.5 s idle timer (through `a2ui-emacs--chart-schedule`) installs a new spec with a map.
  - Check whether the SVG path should `image-flush` replaced images, and do so if it grows the cache.
- **Files:** `a2ui-emacs.el`; `a2ui-chart.el` (option); `test/a2ui-emacs-test.el`; `DESIGN.md`.
- **Depends on:** C5.
- **Acceptance** (fake clock and schedule):
  - a burst of 50 `updateDataModel` appends at 10 ms spacing causes at most 1 + 50 × 0.01 × 30 builds and the last data is drawn;
  - a chart under 2,000 points switches to hybrid after the second timer-driven build and stays hybrid when updates stop;
  - a marks-only update leaves the label `equal` and calls refresh once;
  - a y-domain change that moves the ticks changes the label;
  - no map while updates arrive, and a map 0.5 s after the last one;
  - a write elsewhere in the data model does not rebuild (as today).

### C7. Live canvas example and end-to-end benchmark
- **Scope:**
  - `examples/live-canvas-chart.el`, after `examples/live-chart.el`: three Charts (1,000-point line, 5,000-point scatter, 120-sample sparkline-style area) fed by a timer at 30 Hz through `a2ui-set`, showing measured fps and per-stage ms (data write, vui render, scene, paint, refresh) in the header line.
  - A benchmark entry for the batch-measurable stages.
  - Record the numbers in DESIGN.md and decide, with data, whether C11 or a scene fast path is needed.
- **Files:** `examples/live-canvas-chart.el` (new); `benchmarks/a2ui-raster-bench.el`; `DESIGN.md`; `test/a2ui-examples-test.el` (a batch smoke test of the example with stubs).
- **Depends on:** C6.
- **Acceptance:**
  - the example runs on Emacs 32 GUI and degrades to SVG at 4 fps on Emacs 31;
  - the smoke test passes on all CI versions;
  - DESIGN.md has a table of measured stage costs at 1k and 5k points on the user's NS build.

### C8. HiDPI supersampling where the backend keeps `:scale`
- **Scope:**
  - When `(frame-scale-factor)` > 1 and a one-time capability probe says the transform survives refresh, use a canvas of `2·CW × 2·CH` with `:scale 0.5`, a raster at 2×, line widths and radii ×2, and map and click coordinates converted between logical and canvas pixels.
  - The probe result is cached per frame type.
  - On NS this stays off until the upstream fix (§11.1), with a version or feature check.
- **Files:** `a2ui-emacs.el`; `a2ui-chart.el` (paint scale); `test/a2ui-emacs-test.el`.
- **Depends on:** C5, and C1's findings.
- **Acceptance:**
  - with `frame-scale-factor` stubbed to 2 and the probe stubbed to pass, the spec has double data size and `:scale 0.5`, clicks at logical (x, y) hit the datum at canvas (2x, 2y), and the hover map is in logical coordinates;
  - with the probe failing, output equals C5's.

### C9. Heatmap component
- **Scope:** §3.2 in full:
  - props, validator and messages, limits;
  - a 256-entry ramp lookup table;
  - the hybrid renderer (a frame from band scales with labels plus a gradient legend, built with a new `a2ui-chart-frame-scene` that reuses `a2ui-chart--layout`, legends and axes; the canvas drawn with nearest-neighbour cell scaling);
  - the block-averaged SVG fallback with caption, and the shade-grid text fallback;
  - clicks, keys and `context.cell`;
  - live updates via C6's machinery;
  - catalog, digest and README token figure.
- **Files:** `a2ui-chart.el` (`a2ui-chart-heatmap-*`); `a2ui-emacs.el` (component and validator); `scripts/build-emacs-catalog.py`; `catalogs/emacs/catalog.json` (regenerated); `test/a2ui-chart-test.el`, `test/a2ui-emacs-test.el`; `test/golden/catalog/Heatmap.txt`; `test/fixtures/catalog/Heatmap.jsonl`; `README.md`; `DESIGN.md` (catalog table and digest section).
- **Depends on:** C6 (C5 for static only).
- **Acceptance:**
  - each validator message is returned by `render_a2ui` for a literal `values`, and bound errors are reported once;
  - a 300×200 matrix renders hybrid with stubs and as averaged SVG with canvas off (caption present, cells ≤ `a2ui-chart-max-marks`);
  - the text golden matches;
  - a click and RET send `context.cell` with row, column and value (and labels);
  - the arrow keys move by cell;
  - the digest test includes the line, and `python3 scripts/build-emacs-catalog.py` reproduces the committed catalog.

### C10. Pixel sparklines (optional)
- **Scope:**
  - A new option `a2ui-emacs-sparkline-style` (`text` by default, or `pixels`).
  - With `pixels` and canvas usable, the `Sparkline` component (`a2ui-emacs.el:607`) and Table sparkline cells (`a2ui-emacs.el:334`) draw a canvas one line tall and `(length values)` columns wide (at least 8 columns), with a 1 px line in the tone colour and gaps for null, and a `help-echo` of first, last, min and max.
  - Live updates repaint without changing the label.
  - Text otherwise.
- **Files:** `a2ui-emacs.el`; `test/a2ui-emacs-test.el`.
- **Depends on:** C2, C5.
- **Acceptance:**
  - with the default, output is identical to today (goldens unchanged);
  - with `pixels` and stubs, one canvas spec per sparkline, the same spec across value updates, and correct pixels for a 5-value case;
  - in a 50-row table updating once a second, labels do not change.

### C11. Native raster module (done, opt-in; built at the user's request rather than on C7's numbers; see §4)
- **Scope:**
  - `module/a2ui-raster-module.c` implementing points, rects and polylines straight into `canvas_data`, refreshed with RELOAD-DATA nil;
  - an opt-in `a2ui-raster-module-compile` (jinx-style, with `module-file-suffix` and the user's compiler);
  - `a2ui-raster.el` dispatches to it when it is loaded and `(>= emacs-major-version 32)`;
  - the Lisp path stays the default and the fallback.
- **Files:** `module/` (new); `a2ui-raster.el`; `Eldev` (exclude `module/` from the package or ship the source); `test/a2ui-raster-test.el` (module tests `skip-unless` it is loadable).
- **Depends on:** C7.
- **Acceptance:**
  - module and Lisp painters produce identical vectors for every C2 golden;
  - Emacs without a compiler, or before 32, uses Lisp with no error;
  - nothing about the module is required by CI.
