# HTML blocks in panes

A program in a pane, an agent above all, shows an interactive HTML block in the
middle of its own output: a chart, a short form, a choice. The user works with
the block where it appears, or opens the same document in a pane of its own,
and every view and the agent see the same state.

The spike that tested this lives uncommitted on `main` (see "Spike" below). This
plan records what it settled and what is still open.

## Decided

### Rows tagged in the output, not an escape sequence

The program reserves the block's space itself: it prints N rows, row k holding
the tag `⟦t:<id> k/N⟧` (U+27E6, U+27E7). The window finds the tags in the rows it
draws and places the page over them, clipped to the tagged rows it can see.

An escape sequence (OSC 7780, which inline documents use today) cannot carry
this, because the output an agent writes does not reach the pty as written: a
tool's output goes through the agent's own renderer, and tmux, ssh or the
alternate screen drop or own the sequence. Text survives all of them. Because
the program owns the rows, it does not matter whether it draws on the primary
or the alternate screen: Claude Code in its fullscreen mode scrolls its own
view and the block follows.

- The tag stays short (about 14 columns) so it never wraps: a wrapped tag is
  not found.
- telar measures N: `telar html put` asks an attached window to load the page
  off screen at the pane's width and returns the rows its body needs (about
  550 ms). Without a window it falls back to a default, and a page taller than
  N rows scrolls inside.
- Outside telar the N rows read as N lines of tags. Programs print them only
  inside a telar pane (`TELAR_PANE_ID` set).
- OSC 7780 stays for documents telar prints itself (`telar render`), where it
  measures the height and stays invisible elsewhere.

### The runtime issues the id, valid across the runtime

`telar html put` registers the HTML with the runtime, which answers with a
random id (60 bits, 12 base32 characters) and the rows to print. Any pane of
that runtime renders the id wherever its tag shows up: the same document in two
panes, or `cat` of an agent's log in another pane, both work. An id from
another runtime, or an unknown one, renders nothing and the tags stay as text.

The id is not a secret: it only keeps arbitrary text from matching a document
by chance. Registering needs the runtime's socket, so whoever registers is
already the user. Binding ids to panes would not stop a malicious process from
registering and printing tags in its own pane, and would break the cases above.

### Versioned HTML, reloaded in place

Publishing a new version of an id reloads every view of it. State survives the
reload (next section), so the agent can update a document while the user is in
the middle of using it.

### State shared through the runtime

Chromium cannot draw one page in two places, so every view is its own page.
They share state through the runtime instead of mirroring DOM events:

- The runtime keeps, per document, its HTML with a version and a key-value
  state, bounded per document.
- The page gets a minimal bridge (QWebChannel): `telar.state.get`, `set` and
  `subscribe`. Nothing else; no network, files or clipboard.
- The user and the agent both read and write. Every write carries its origin
  (`user` or `agent`) and reaches every view and every watcher.
- The agent writes with `telar html set <id>` (key and value, or a JSON patch)
  and follows the user's writes with `telar html watch <id>`.
- The bridge holds back a write to the field that has focus until the user
  leaves it, so the agent never types over the user.
- Concurrent writes resolve last-write-wins per key.
- State and version survive the page's reload and the runtime's restart, like
  the scrollback.

DOM state the page does not keep in the bridge (scroll, an unbound input) is
not shared. The skill that teaches agents to write these documents has to say
so.

### Where each part lives

- **Runtime:** the registry of documents (HTML, version, state), their
  lifetime, the fan-out of state changes to clients and watchers.
- **CLI:** `telar html put`, `set`, `watch`, `open`.
- **Window:** finds the tags in the rows it draws, asks the runtime for the
  document by id, keeps one page per (pane, id) and places it. Finding the tags
  runs on the rows that changed only, behind a byte prefilter, with the result
  cached per row revision; it sits on the drawing path.

### Pages and memory

Every live page is a Chromium renderer of about 100 MB. The window keeps alive
the pages it shows plus about four recent ones; any other closes and its block
shows a still capture of its last frame. A block that shows again gets a new
page, filled from the state in the runtime, so only what lived outside the
bridge is lost.

### Documents are kept for good

The runtime keeps every document (HTML, versions and state) with the history,
where it can be searched later. Nothing drops it on its own, so the CLI needs a
way to list them with their size and delete them.

### WebEngine ships with telar

The package always carries Qt WebEngine. Chromium starts only with the first
block, so a session without blocks pays 16 ms at start. The managed Qt
(`telar_prepare_qt`) has to provide WebEngine; today it does not.

### A document opens as a pane

`telar html open <id>` opens a pane whose content is the page: it splits,
moves and closes like any pane, and shares state with every block of the same
id. A large document, a design for instance, lives there; the conversation
keeps a short block that leads to it.

### Copy and history read one line per block

Copying, or indexing for history search, turns a block's N tagged rows into
one line with its title, `[HTML: <title> · t:<id>]`, so a search finds the
block by its title.

### Interaction

- A block takes no input until a click: the first click focuses it, the next
  ones reach the page. Until then the wheel and the keys go to the program
  under it.
- A focused block shows a focus border; Esc or a click outside returns focus
  to the terminal.
- When a block is drawn in a pane other than the one that registered it, its
  frame names the origin (`from pane 3 · claude`).
- The page is sandboxed: no plugins, no remote or file access from local
  content, no clipboard, a CSP of `default-src 'none'` with inline styles and
  scripts and `data:` images.

## Spike

Uncommitted on `main`, built in `out/spike` against an official Qt 6.12 with
WebEngine (the managed Qt has none):

- `src/gui/ui/app/panes/terminal/terminal_item.cpp`: `scanHtmlSlots`, which finds
  the tags in the drawn rows and exposes `htmlSlots`.
- `src/gui/ui/app/panes/documents/InlineDocuments.qml`: the page pool, the
  slots placed and clipped over the rows, focus and Esc.
- `src/runtime/terminal/text_reader/text_reader.cpp`: `spikeMarkers`, the first
  attempt (one marker, rows folded open); the tagged rows replace it.
- `src/gui/main.cpp`: `QtWebEngineQuick::initialize()` and an in-app driver for
  screenshots and synthetic input.
- `src/gui/CMakeLists.txt`, `src/gui/cmake/qt.cmake`: `TELAR_SPIKE_QT_PREFIX`.

What it showed:

| Check | Result |
| --- | --- |
| Claude Code, fullscreen, 14 tagged rows mid-answer | The page covers them and follows Claude's own scroll |
| Block half past Claude's sticky header | Clipped below the header, page aligned |
| Click, p99 button, Esc, typing | First click focuses, second acts; Esc returns focus; keys reach Claude |
| Same tags in zsh, primary screen | Works the same |
| Wheel over an unfocused block | Reaches the terminal or the program |
| Wheel over a focused block | Stays in the page, even with a few pixels of overflow |
| Form state while scrolling away and back | Kept |
| Folded marker (first attempt), Claude Code inline | Three copies: the input box while typing, the prompt's echo, the answer |
| Folded marker, fullscreen Claude Code | Nothing: the alternate screen has no rows to fold |

Costs measured, with the CPU saturated by unrelated processes, so compare
rows rather than read the numbers alone:

| | With 3 blocks | Text only |
| --- | --- | --- |
| Frame p50 / p95 | 28.6 / 66 ms | 26.2 / 49 ms |
| Frame p99 / max | 180 / 388 ms | 61 / 83 ms |
| Render, sync to swap, p95 | 35 ms | 35 ms |

- Chromium starts one renderer process per page, about 100 MB each.
- `QtWebEngineQuick::initialize()` costs 16 ms; a page's first load about
  550 ms.

## Open

Nothing at the moment.
