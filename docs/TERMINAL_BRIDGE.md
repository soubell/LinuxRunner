# Terminal bridge API

The terminal screen is a web view. The page (xterm.js by default,
`app/terminal/xterm-term-bridge.js`; Ghostty Web when built with
`USE_XTERM_RENDERER=0`, `app/terminal/term.js`) talks to the Objective-C
host through two channels:

- **Page → native:** `webkit.messageHandlers.<name>.postMessage(body)`.
  The bridge wraps this as `native.<name>(body)`.
- **Native → page:** functions on `window.exports`, called from Obj-C with
  `evaluateJavaScript` / `callBridge`.

There is no other JS interface. This file is the index; the code is the
authority (`app/Terminal.m`, `app/TerminalView.m`, the two bridge scripts).

## Page → native

Registered by `Terminal.m`:

| Handler | Body | Meaning |
| --- | --- | --- |
| `load` | — | Page finished loading; native starts the session. |
| `log` | string | Diagnostic log line from the page. |
| `sendInput` | string | Input for the guest (keystrokes, replies to queries). |
| `resize` | — | Terminal grid changed; native re-reads `getSize`. |
| `propUpdate` | `[name, value]` | Page property changed (e.g. `alternateScreen`). |

Registered by `TerminalView.m`:

| Handler | Body | Meaning |
| --- | --- | --- |
| `syncFocus` | — | Re-report keyboard focus state. |
| `focus` | — | Page requests keyboard focus. |
| `newScrollHeight` | number | Scrollback height for the native scrollbar. |
| `newScrollTop` | number | Scroll position for the native scrollbar. |
| `openLink` | string (URL) | Open the URL in the browser (see below). |
| `setClipboard` | string | Set the iOS pasteboard (see below). |
| `selectionChanged` | string | Current selection text (drives Copy availability). |
| `selectionEndpoints` | array / null | Selection end points for the drag handles. |

## Native → page (`window.exports`, xterm bridge)

| Function | Meaning |
| --- | --- |
| `write(data)` | Guest output to display. |
| `getSize()` | `[cols, rows]` of the grid. |
| `copy()` | Current selection text (native puts it on the pasteboard). |
| `selectAll()` / `clearSelection()` | Selection control. |
| `beginSelection(x, y)` / `extendSelection(x, y)` | Long-press selection. |
| `beginHandleDrag(which)` / `setSelectionEndpoint(x, y)` | Selection handle drags. |
| `setFocused(focused)` | Keyboard focus state. |
| `scrollToBottom()` / `newScrollTop(top)` | Scroll control. |
| `scrollGesture(deltaY, x, y)` | Drag on the alternate screen (wheel report or cursor keys). |
| `getCharacterSize()` | Cell size in points. |
| `clearScrollback()` | Drop scrollback. |
| `updateStyle(style)` | Font, colors, cursor, word-selection setting. |
| `setUserGesture(...)` / `setAccessibilityEnabled(enabled)` | Input/accessibility plumbing. |

## Guest-facing features built on the bridge

- **Clipboard (OSC 52, write-only).** A guest program can set the iOS
  clipboard by emitting `ESC ] 52 ; Pc ; Pd BEL/ST`, where `Pd` is the
  base64-encoded UTF-8 text (e.g. `printf '\e]52;c;%s\a' "$(printf hello | base64)"`;
  tmux and vim do this automatically with `set-clipboard on` / the
  clipboard provider). The bridge decodes it and calls `setClipboard`.
  Read requests (`Pd` = `?`) are answered with an empty string: guests
  cannot read the pasteboard.
- **Links.** OSC 8 hyperlinks and plain http(s) text links (WebLinksAddon)
  activate through `openLink`, which opens the URL with
  `UIApplication` (Safari). `window.open` is not used; it goes nowhere in
  the app's web view. Taps are resolved by the bridge itself
  (`linkUriAt` in the xterm bridge): xterm's linkifier activates from
  hover state, which a touch tap never produces, so the bridge maps the
  tapped cell to a link — OSC 8 via the cell's extended attributes,
  plain URLs by scanning the wrapped line group — and calls `openLink`.
  All paths share a short dedupe window so a link opens once.

Both features are wired in the xterm bridge. The Ghostty Web bridge does
not expose `setClipboard`/`openLink` yet.
