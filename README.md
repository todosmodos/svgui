# svgui

A desktop UI described entirely by **one SVG file**, driven from Crystal.

The SVG is the UI: layout, look and every widget state are plain SVG + CSS. Crystal code only
wires behaviour to element ids. Rendering is done by librsvg and cairo into an SDL2 window — no
GUI toolkit, no browser engine, no Python.

```crystal
ui = SvgUi.new({{ read_file("#{__DIR__}/ui.svg") }})   # SVG embedded at compile time
ui.on_click("add") { ui.add_row("people", [ui.value("name"), ui.label("country")]) }
ui.on_change("country") { |value| puts "country: #{value}" }
ui.run("My app")
```

Status: working prototype. The demo (`src/demo.cr` + `src/ui.svg`) shows every widget.

![svgui demo: a form with text input, dropdown, radio buttons, checkboxes, buttons and a table, all drawn from one SVG](docs/screenshot.png)

## Features

- **Widgets in markup**: button, checkbox, radio group, text input, dropdown, table (sorting,
  wheel scrolling, scrollbar, row selection).
- **State as `data-*` attributes**, so the SVG's own CSS decides how hover, pressed, checked,
  focused, open and selected states look.
- **Raw input events** for the application: mouse move/down/up/wheel and key down/up/text.
- **HiDPI**: the window opens at SVG size × desktop scale (read from the X server, no D-Bus).
  Content scales with the window and stays sharp.
- **Partial redraws**: only changed areas are re-rendered and presented.
- **Headless mode** for tests and screenshots: the self-test drives every widget without a
  display and checks partial redraws against full renders pixel by pixel.

## Requirements

| | |
|---|---|
| OS | Linux with an X11 session. Wayland via XWayland should work but is untested. |
| Crystal | tested with 1.22.3, with `shards`; no shard dependencies |
| C toolchain | `gcc`, `libc6-dev` and `pkgconf` |

### Libraries

All are linked directly through small `lib` declarations in `src/libs.cr`; there are no shard
dependencies.

| Library | Used for | Debian 13 runtime package |
|---|---|---|
| librsvg 2.52+ | parse and render the SVG, element geometry for hit-testing | `librsvg2-2` |
| cairo | pixel buffers, clipping for partial redraws, PNG output | `libcairo2` |
| GLib/GObject | librsvg object and error handling | `libglib2.0-0t64` |
| SDL2 | window, mouse and keyboard input, cursors | `libsdl2-2.0-0` |
| libX11 | read the `Xft.dpi` X resource for the UI scale | `libx11-6` |
| libxml2 | the SVG document model (Crystal's `XML` module) | `libxml2` |
| PCRE2 | regular expressions used by Crystal | `libpcre2-8-0` |
| fonts | text in the SVG, resolved by fontconfig/Pango | e.g. `fonts-noto-core` |

The GUI bindings link directly to versioned runtime libraries. The Cairo, GLib
and librsvg development packages and Python are not required. Crystal's XML and
regular-expression bindings use `libxml2-dev` and `libpcre2-dev`; neither package
requires Python. The C linker toolchain is still required.

SDL2 itself links `libdbus-1`; svgui makes no D-Bus calls of its own.

### Installing on Debian 13 (trixie)

Debian ships Crystal 1.14; svgui was developed and tested with 1.22.3 from the upstream Crystal
repository. To add that repository (it includes `shards`; don't install Debian's `shards`
package alongside it):

```sh
sudo curl -fsSL -o /etc/apt/keyrings/crystal.asc https://download.opensuse.org/repositories/devel:/languages:/crystal/Debian_13/Release.key
printf 'Types: deb\nURIs: https://download.opensuse.org/repositories/devel:/languages:/crystal/Debian_13/\nSuites: /\nSigned-By: /etc/apt/keyrings/crystal.asc\n' | sudo tee /etc/apt/sources.list.d/crystal.sources
sudo apt update
```

Then install Crystal and the libraries:

```sh
sudo apt install --no-install-recommends crystal gcc libc6-dev pkgconf libxml2-dev libpcre2-dev librsvg2-2 libcairo2 libglib2.0-0t64 libxml2 libpcre2-8-0 libsdl2-2.0-0 libx11-6 fonts-noto-core
```

## Build and run

```sh
shards build --release
./bin/demo
```

| Option | |
|---|---|
| `--debug` | print events, hover changes, widget actions and per-frame timings to stderr |
| `--scale=N` | UI scale; overrides the detected one |
| `--selftest` | run headless checks and write PNG screenshots to the current directory |
| `--help` | show the options |

Demo shortcuts: Ctrl+N focuses the name field, Enter adds the person, Delete removes the
selected row, ↑/↓ move the selection, Ctrl+Q quits.

## Project layout

```
src/svg_ui.cr   the engine: widgets, events, rendering, hit-testing, scaling
src/libs.cr     C bindings: SDL2, cairo, librsvg, GObject, libX11, two libxml2 functions
src/ui.svg      the demo UI (markup + CSS)
src/demo.cr     the demo app, command-line options and the self-test
```

## Writing a UI

### Widgets

Any SVG element (usually a `<g>`) becomes a widget by its class. Children with the classes
below are found by the engine; everything else is free-form SVG.

| Class | Markup | Behaviour |
|---|---|---|
| `button` | `id` | click → `on_click(id)` |
| `checkbox` | `id`, `data-checked="true\|false"` | click toggles → `on_change(id, "true"/"false")` |
| `radio` | `data-group`, `data-value`, optional `data-checked="true"` | click checks it → `on_change(group, value)` |
| `input` | `id`; children `.box` (rect), `<text>` with a `.value` `<tspan>`; optional `.caret` and `.selection` rects and `.placeholder` | click focuses and places the caret; editing → `on_change(id, text)` (see below) |
| `dropdown` | `id`, `data-value`; children `.field` (with `.label`) and `.menu` containing `.option[data-value]` | choosing → `on_change(id, value)` |
| `table` | `id`, `data-rows` (visible rows), `data-row-height`; header texts `.th`; one `.row` template with `.cell` texts; optional `.track` + `.thumb` scrollbar | row click → `on_select(id) { \|row\| }`; header click sorts; wheel scrolls |

Rules:

- Elements later in the document are drawn on top, so put dropdowns last.
- Give widgets ids. Radios, dropdown parts, options and table rows get generated ids
  (`role-admin`, `country-field`, `country-de`, `people-row0`, `people-col0`).
- An optional `data-background="#rrggbb"` on the root `<svg>` colours the window area outside
  the drawing when the window's aspect ratio differs from the SVG's.

### Text inputs

```xml
<clipPath id="name-clip"><rect x="112" y="72" width="196" height="34"/></clipPath>
<g id="name" class="input">
  <rect class="box" x="110" y="72" width="200" height="34" rx="6"/>
  <rect class="selection" x="120" y="78" width="0" height="22"/>
  <text class="placeholder" x="120" y="95">Type a name…</text>
  <text x="120" y="95" xml:space="preserve" clip-path="url(#name-clip)"><tspan class="value"></tspan></text>
  <rect class="caret" x="120" y="79" width="1.5" height="20"/>
</g>
```

The engine positions the `.caret` and `.selection` rects (their `x`/`width`; `y` and `height`
come from the markup) and scrolls text that is wider than `.box` so the caret stays visible.
Show the caret only when focused, e.g. `.input .caret { visibility: hidden }` and
`.input[data-focused="true"] .caret { visibility: visible }`.

| Input | Effect |
|---|---|
| click, Shift+click | place the caret, extend the selection |
| drag | select |
| double-click, triple-click | select a word, select all |
| ←/→, Home/End | move the caret; with Shift, extend the selection; Ctrl+←/→ moves by word |
| Backspace, Delete | delete the selection or one character; with Ctrl, a word |
| Ctrl+A | select all |
| Ctrl+C, Ctrl+X, Ctrl+V | copy, cut, paste (system clipboard via SDL) |
| Tab, Enter, Escape | next input, leave the input, leave the input |
| typing | replaces the selection |

Character positions are measured with librsvg using the input's own font and CSS: copies of the
input's `<text>` element, one per caret position, are measured in a throwaway parse of the
document (librsvg has no per-glyph geometry), and cached until the text changes.

### Styling states

The engine sets these attributes; style them in the SVG's `<style>` with attribute selectors,
e.g. `.checkbox[data-checked="true"] .mark { display: inline; }`.

| Attribute | On |
|---|---|
| `data-hover`, `data-pressed` | the widget element under the pointer / being clicked |
| `data-checked` | checkboxes, radios |
| `data-focused`, `data-empty` | text inputs |
| `data-open` | dropdowns |
| `data-selected` | the chosen dropdown option, the selected table row |
| `data-odd`, `data-empty` | table rows (alternating rows, unused row slots) |

Put colours in CSS rather than presentation attributes (`fill="..."`), because CSS rules
override presentation attributes but not the other way round.

### Application API

| | |
|---|---|
| Events | `on_click(id)`, `on_change(id) { \|value\| }`, `on_select(table) { \|row\| }`, `on_mouse { \|e\| }`, `on_key { \|e\| }` |
| Values | `value(id)` (input text, dropdown value, or a radio group's value), `set_value(id, v)`, `label(dropdown)`, `checked?(id)`, `set_checked(id, b)`, `set_text(id, text)` |
| Tables | `rows`, `set_rows`, `add_row`, `remove_row`, `selected_row`, `selected_index`, `select_index` |
| Other | `focus(input)`, `typing?`, `node(id)` (the raw `XML::Node`), `quit`, `run(title, scale = nil)`, `debug = true` |

`MouseEvent` has `action` (move/down/up/wheel), `x`, `y` (window pixels), `button`, `wheel` and
`target` (id of the widget element under the pointer). `KeyEvent` has `action` (down/up/text),
`key` (SDL key name: `"A"`, `"Return"`, `"Up"`, …), `ctrl?`, `shift?`, `alt?` and `text`.
Key handlers run before the built-in widget handling; set `e.handled = true` to stop it.

## How it works

- **Rendering**: the document lives in memory as libxml2 XML. Each frame it is serialized and
  parsed by librsvg (about 1 ms), then rendered with cairo into the SDL window surface, fitted
  to the window with the aspect ratio kept.
- **Partial redraws**: every DOM change marks the nearest element with an id. The next frame
  clips rendering to that element's old and new areas and presents only those rectangles
  (`SDL_UpdateWindowSurfaceRects`). This assumes CSS state selectors style the element itself
  and its descendants, not its siblings.
- **Hit-testing**: librsvg reports each widget's bounding box in SVG units. Pointer positions
  are converted from window pixels to SVG units and tested against those boxes, topmost first.
  Boxes are re-measured only after changes that can move, show or hide things (open/close,
  show/hide, text inside a widget), not after hover or colour changes. Hit-tests use the frame
  currently on screen, so a burst of mouse events costs one redraw.
- **Scale**: `--scale=N`, else `$SVGUI_SCALE`, else the X resource `Xft.dpi` / 96 (the value GTK
  and Qt use on X11, read with libX11), else `$GDK_SCALE`, else 1.0. SDL's own DPI query is not
  used, because on X11 it derives DPI from the monitor's physical size, which is not the
  desktop's chosen scale.

Typical frame cost at 3× (1920×1830): a full redraw is about 15 ms of rendering, while a hover
change redraws only the affected areas in a few milliseconds (more on a busy machine; check
with `--debug`).

## Limitations

- Text inputs are single-line, with no undo and no IME composition (pre-edit) display.
- Tab moves only between text inputs; dropdowns have no keyboard navigation.
- Clicks are tested against bounding boxes, so the corners around round shapes also count.
- Every change re-renders the whole SVG inside the damaged areas; very large SVGs will be slower.
- No accessibility support.

## License

MIT (see [LICENSE](LICENSE)).

Contributions require a copyright assignment before they are merged; see
[CONTRIBUTING.md](CONTRIBUTING.md).
