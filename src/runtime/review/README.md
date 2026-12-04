# review

The review of a change set: which files and hunks changed between two states of a repository,
which hunks the person has viewed, and the comments they wrote on them. It hides git (every call
through `HardenedGit`), the review database (`review.db`, beside `history.db`), and the
`telar render` child that turns a comment's Markdown into a document.

| Module | What it hides |
|---|---|
| `diff` | `git diff -z --raw [--numstat] -p -U0` read into files, hunks with stable ids, runs, word ranges, whitespace-only hunks, moves, and the patch of one hunk |
| `flags` | The flags of each file: `flags.lua`'s predicates and the configuration's, run in a disposable Lua machine |
| `store` | `review.db`: viewed hunk ids and comments, by review key |
| `service` | A source's syntax (`uncommitted`, `worktree:NAME`, `A..B`, `pr:N`) and its checked revs, the files' hunks it keeps between requests, and the prompts; it owns the three above and answers the editor's and the clients' requests |
| `worker` | The service's thread, as the runtime's thread sees it: requests in order, results handed back |

Each request reads the change set again, from one `git diff -z --raw --numstat --no-abbrev
--histogram -M`: its files, the blobs they hold and their counts. A file's hunks are kept, at most
16 MiB of them, under its raw record and paths and, for a file of the worktree git did not hash, its
device, inode, size and times; a file written less than 2 seconds ago is never kept, as git's racy
check would not trust its stat. The files no kept hunks name are read with one `git diff -p` of
those paths alone (of every path when they are all missing, or their names pass 64 KiB), so an
unchanged file is diffed once.

An `open` reads one file's hunks: the path it names, else the first file of the lens by group and
path (flags, which need every hunk, are not known yet). It answers with `open` and that file's
`file` at once, their summary `partial`, the hunks numbered among those read, and asks the runtime
to send `complete` next: the worker then reads every file, the next one among them, in the one git
diff above, and sends `summary` with the totals and the files in the lens's order, then each pane's
file again, with every hunk's index in the whole review, its moves and the files' flags. An open
that names no path and finds that file all viewed reads every file before it answers, as the first
unseen hunk may be anywhere. Every other request (`file`, `viewed`, `stage`, comments, the lens's
query) reads every file, from the cache when it can: its answer carries the totals and indices.

One worker thread owns the change sets, the database and the child processes. The runtime's
thread hands it the editor's requests and the clients' queries, one at a time, with what only the
runtime knows (worktrees, agents), and delivers what it answers.

A comment's severity and its suggestion come from the document `telar render` made of it, which
the store keeps: the first alert sets the severity (`[!CAUTION]` blocker, `[!WARNING]` should
fix, `[!NOTE]` and `[!TIP]` note), the first code block whose info string is `suggestion` the
lines to put in place of the comment's. The runtime decodes that document, it parses no
Markdown. A card carries both, with the lines the suggestion replaces and the file's extension,
which names the language the window colours them in; a file of the change set counts its open
blockers.

Each time it reads the change set, never on a cursor move or a key: a hunk whose removed and added lines
are equal but for spaces is `whitespace`; a whole run of at least 3 non-blank removed lines whose
trimmed text is added unchanged as a whole run elsewhere in the change set is a move, found by
hashing every run and checking each pair of equal hashes line by line; and `flags` runs the
predicates over each file. Flags are cached by the configuration's text, the profile and every
file's path, status, modes and hunk ids, so a request that reads the same change set runs no
Lua. Flagged files come first in the lens, by flag count.

## The editor's side

The editor's review lives in `integrations/nvim/lua/telar/review.lua` (module `telar.review`,
embedded like the other modules). The runtime and the module speak JSON objects, one per call.

### Lua to the runtime

`vim.rpcnotify(vim.g.telar_channel, "telar_review", json)`, one string of at most 64 KiB. `op` says
what it asks:

| `op` | Fields | Answer |
|---|---|---|
| `open` | `source` (`uncommitted` when empty), `cwd`, `path` (optional: open on this file) | `open`, then the `file` it opens; the runtime then asks `complete` when the summary is `partial` |
| `file` | `key`, `path` | `file` |
| `complete` | `key`: the runtime asks it for the editor after an `open` read in part | `summary` with `files`, and `file` for each pane that shows the review |
| `viewed` | `key`, `path`, `id`, `viewed` (bool) | `file` for that path, `summary` |
| `stage` | `key`, `path`, `id`, `unstage` (bool) | `file` for that path, or `notify` |
| `comment` | `key`, `path`, `from`, `to` (new lines, from 1), `source` (Markdown), `parent` (id, a reply), `edit` (id, replaces its source) | `file`, `summary`, or `notify` |
| `delete` | `key`, `id` | `file`, `summary` |
| `fix` | `key`, `ask` (optional: `{ path, from, to, question }`, the question of `<leader>ra` on those lines) | `agents`, or `notify` |
| `review_agent` | `key` | `agents` |
| `send` | `key`, `pane`, `generation`, `purpose` and `ask` as the `agents` call gave them | `file` for every file with a sent comment, `notify` |
| `new_agent` | `key`, `provider`, `purpose`, `ask` | `notify` |
| `new_reviewer` | `key`, `provider` (one of `reviewers`): starts it restricted, with the review prompt | `notify` |
| `accept`, `dismiss` | `key`, `id` (a draft of the open thread) | `file`, `summary` |
| `applied` | `key`, `id`: `<leader>rp` put that comment's suggestion in the buffer | `file`, `summary`; the comment is `applied` |
| `open_thread` | `key`, `id` (the thread's root): `]t`, `[t` or a click opened it | nothing: the window's cards of the threads that closed and opened, `open` flag set on the new one |
| `expand` | `key`, `id`: `<leader>ro` expands or collapses the open thread | `file` with its `rows`: a collapsed thread takes its header row |
| `show_all` | `key`, `id`: `<leader>rO` shows the open thread in the document view over the pane | nothing: the window gets the thread's cards with the `show` flag |
| `symbols` | `key`, `path`, `symbols` (`{ [hunk id] = name }`): the function, class or method tree-sitter found each hunk in, sent when the file is placed and they differ from the last sent | nothing: the window gets the file's hunk headers again, each name after its `@@` range. A name is valid UTF-8 of at most 200 bytes, without control bytes; a pane keeps 512 |

Every id is a string: hunk ids are 16 lowercase hex digits; comment ids are decimal.

### The runtime to Lua

`__telar_review(json)`, a global the bootstrap defines, which requires `telar.review` and calls
`receive(json)`. `kind` says what it carries:

- `open`: `{ key, source, label, root, readonly, base, files = [File], hunks, viewed, pending, path?, line? }`.
  `root` is the worktree's absolute path; `files` are in lens order (flagged, the most flags first; then code, tests, docs, folded; by path).
  `path`/`line` are where to open: the file and new line of the first unseen hunk, unless the
  request named a path. Lua lists buffers for the changed files and opens the selected buffer in
  the current window. The runtime follows with its `file`. Selecting another buffer asks for
  that file's hunks and comments.
- `file`: `{ key, path, head?, base?, status?, hunks = [Hunk], comments = [Comment], summary = Summary }`.
  One call places everything for that file. In a read-only review, Lua loads `head:path` into the
  review buffer, or an empty buffer for `status = "deleted"`. The runtime uses the same commit for
  the diff and comment anchors. Working-tree reviews open `root/path`.
  - `Hunk = { id, index, old_start, old_count, new_start, new_count, viewed, staged, turn?, lines = [[mark, text]], words = [[line, from, to]], whitespace?, moves? }`:
    `index` counts from 1 across the review; `mark` is `" "`, `"-"` or `"+"`; `words` index `lines`
    from 0, bytes `from` to `to` of that line's text. `turn` is the turn of the agent that wrote
    the hunk, from 1 (see "Turns"); `]T` `[T` step through the file's hunks by it. `whitespace`
    is `true` when the hunk changes only spaces: Lua folds it with the unchanged lines. `moves =
    [{ first, count, removed, path, line }]`: lines `first` (from 0) to `first + count` of `lines`
    moved; `removed` is the side that took them away, whose rows Lua dims, and `path`/`line` the
    other side's file and first line (new line for the removed side, old line for the added side).
  - `Comment = { id, parent?, from, to, author, state, to_label?, source, rows, suggestion?, anchored? }`:
    `author` is `you` for the person's own; `state` is `pending`, `sent`, `draft`, `accepted`,
    `dismissed`, `outdated` or `applied`; `rows` is the estimate the runtime reserves for its card,
    before the window measures it. A thread's slot takes the sum of its comments' `rows` (replies
    may give 0). `suggestion` is the lines of the comment's first `suggestion` block, from its
    rendered document; `anchored` the lines `from` to `to` as the file holds them, only while
    they still hash as when the comment was written. `<leader>rp` puts `suggestion` in their place
    when the buffer holds `anchored`, else says `Those lines changed since the suggestion.`
  - `File` (in `open`) = `{ path, old_path?, group, status, added, removed, binary, folded, too_large, hunks, viewed }`, flagged first:
    Lua reads `path`, `folded` to skip a file with `]f` `[f`, and `too_large`: such a file comes
    with no hunks, says `diff too large, gs opens it side by side`, and `gs` reads its base
    (`base:old_path`, else `base:path`) from git.
- `summary`: `Summary = { key, hunks, viewed, pending, partial?, files? }` for the whole review (`key` may be left
  out inside `file` and `open`). `partial` is `true` while only some files were read: `hunks` and
  `viewed` count those, and each hunk's `index` its place among them. `files`, sent by `complete`,
  replaces the `open`'s list.
- `notify`: `{ message, level }` (`info`, `warn`, `error`): Lua calls `vim.notify`.
- `agents`: `{ key, title, purpose (fix, review or ask), ask?, reviewers = [{ provider, label }], rows = [{ pane, generation, provider, status, worktree, last_event, busy }], left_out, providers = [names] }`:
  Lua asks with `vim.ui.select` (title `title`, followed by `· N agents in other worktrees are not
  listed` when `left_out` is not 0, since `vim.ui.select` has no footer); a busy row says `busy ·
  the prompt would land mid-turn` and cannot be picked; the last choice, while `providers` is not
  empty, is `New agent…`, which asks for a provider among `providers` and sends `new_agent`. A
  picked row sends `send`. Both carry `purpose` and `ask` back. `reviewers`, listed first by
  their `label`, come only for `review_agent`: one per installed CLI telar starts restricted to
  reading and `telar review` (`claude`, `pi`), a provider that did not write the change first; a
  pick sends `new_reviewer`. For a `pr:N` review they
  are all it lists: `rows` and `providers` are empty, and a `send` or `new_agent` whose purpose
  is `review` is refused.

  Why a busy row cannot be picked (issue #30, §11.1, checked in the code): `telar agent prompt`
  and the review's `send` are both a `SendPaneText` with `mode = prompt`, which the runtime
  (`AgentService::sendText`) refuses only for a `blocked` agent (`agent_blocked`), a pane a
  window focuses and a spent prompt budget. A `working` agent is neither refused nor queued by
  telar: the text is typed into its pane at once, a paste and Enter while its turn runs, so it
  lands mid-turn, and what the agent makes of it is the provider's own. `--interrupt` stops the
  turn first.
- `measured`: `{ id, slot, rows }`: the window measured a slot (`slot` is `card` or `hunk`; `id` is
  the number of its group name: the comment id or the hunk index); Lua sets that slot's rows to
  `rows`. `kind` is taken by the call itself, hence `slot`.
- `action`: `{ id, slot, action }`: a click on a card (`slot = "card"`, `id` a comment id) or a hunk
  header (`slot = "hunk"`, `id` the hunk's index, as its slot is named); `action` is `open`, `reply`, `edit`, `delete`,
  `expand`, `show_all`, `accept`, `dismiss`, `apply` or `toggle_viewed`. Lua runs what the matching key runs.

### Slots

Lua reserves rows for what the window draws, and never writes their text into the grid:

- A hunk header: one virtual line above the hunk's first line (above the removed lines, at the
  deletion point for a hunk that only removes), made of one cell `{ " ", "TelarReviewHunk_<index>" }`.
- A comment thread: `rows` virtual lines under its last line, each one cell `{ " ", "TelarReviewSlot_<id>" }`
  with the thread's root comment id.

A hunk header and the removed lines of its first run share one extmark (id: the hunk's index;
a thread's is `0x40000000` plus its id), because Neovim does not keep the order of virtual lines
of different marks on one line. The header row then holds the window's `textoff` of blank cells
before its slot cell, as removed lines draw their own gutter with `virt_lines_leftcol`.

Each group is defined with the editor's background (`bg` of `Normal`) and nothing else. The runtime
finds those cells in the grid and tells the window where each slot is; its column is the window's
text offset. Whenever a slot's rows change, Lua tells the runtime how many it keeps with
`vim.rpcnotify(vim.g.telar_channel, "telar_slot", group, rows)`: a slot the grid's top cuts then
says how many of its rows are hidden above it (`hidden_above`), and the window draws the bottom
of its card there. A card the bottom cuts shows its top.

## Turns

Each hunk can name the turn of the agent that wrote it. The runtime hands the worker every tool
line of an agent whose tool writes files (`» Edit src/main.cpp`, not a shell's `» Bash …`), and
the worker writes that file's blob with `git hash-object -w` into its repository's object
database, where `git gc` prunes it: one snapshot for each turn and file, which the turn's last
write replaces and its end (`finished`) takes again. A hunk is the turn's whose snapshot, the
oldest first, first holds its new lines with the line on each side of them. The hunk header's
author is `t1`, `t2`… or `unknown` (a shell, a person, or anything else wrote it); a worktree with
no snapshot names none. The snapshots live in memory: a runtime restart forgets them.
