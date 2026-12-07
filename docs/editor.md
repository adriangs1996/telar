# Edit in a native Neovim pane

An editor pane runs Neovim on the runtime's machine and draws it in the window, without a
terminal between them. The runtime starts `nvim --embed`, is its only UI, and sends the window
what Neovim shows; the window draws it with the painter its terminals use and with its own
surfaces. On a remote machine the editor runs there, beside the files, and only what changed
on its screen crosses the connection.

![An editor pane showing a source file](images/telar-editor.png)

Open one from the palette with **New editor** or **New editor tab**, or with the prefix and
`e` or `E`. In a configuration the actions are `telar.action.new_editor()` and
`telar.action.new_editor_tab()`. The editor starts in the directory of the focused pane. The
pane's header says the file it shows, and its status line the mode it is in.

## Open a file in it

```sh
telar edit src/main.cpp:42
```

`telar edit FILE[:LINE]` shows the file in the editor pane of a tab and gives that pane the
focus. The tab is the one of the pane the command runs in; a tab without an editor pane gets
one beside it. From outside a pane, `--client ID` names the window, and without it the window
last typed in takes the request.

In a worktree, `telar worktree exec BRANCH -- telar edit FILE` opens the file in an editor
pane of a new tab of that worktree.

A file path clicked in a terminal opens the same way when the tab has an editor pane. A tab
without one opens the link as before: in the editor `editor` or `$EDITOR` names.

## What the window draws itself

Neovim leaves these to its UI, and the window draws each as one of its own surfaces:

- The command line, for `:`, a search or a prompt, with the menu that completes it. Its text
  keeps the highlights Neovim gives it, as a prompt that colors what is typed asks for.

  ![The command line with its completion menu](images/telar-editor-cmdline.png)

- The completion menu while typing. A click on an entry takes it. An entry that says its kind,
  as a language server's do, shows it by its icon, and the letters typed of each word are
  marked.

  ![The completion menu, each entry with its kind's icon](images/telar-editor-completion.png)
- The status line of the whole editor, while `laststatus` is 3, as lualine and telar's own
  configuration set it: what the configuration puts there, drawn over its row in telar's type
  and flat, on the editor's own background. Its sections on a background of their own keep
  their color and are parted by space, their icons are drawn with the bundled symbols, and a
  line that opens with the name of the mode writes it in the theme's color for that mode.
  telar's configuration opens the line with the mode, which the window writes on a faint
  block of the mode's color; a theme whose mauve is its accent draws visual mode in its
  magenta. Then where the file is: its worktree, its branch and its name, which the window
  marks with its type's icon, in the color of a warning while it has changes. A review of the
  file follows, with its hunk, what was viewed, what is pending and what last built or tested
  the worktree. The last side says the agent of the file's worktree that needs you most:
  `needs input`, `failed`, `done` or `working`, in that order, with how many others work
  there; a click goes to its pane, or lists them. Then the file's errors and warnings, and
  where the cursor is. A narrow editor shows less, step by step: the review's evidence goes
  first, then the branch, then the worktree and the agent keep their icons, and last the mode
  its letter.

  The bootstrap keeps what the line says for any line to read: `vim.b.telar_worktree`, the
  name of the worktree's directory; `vim.b.telar_branch`, read from its `HEAD` and again when
  the editor gets the focus back; and `vim.b.telar_agents`, the agents working in it, each
  with its `pane`, `provider` and `status`, the one that needs you most first. A `statusline`
  your layer sets takes the place of it all, and the window marks the name of the file there
  as well, unless an icon of the line is before it. What Neovim says of a macro being
  recorded, of a command half typed and of the ruler is written on the line too, before its
  last side.

  ![lualine's status line, drawn natively](images/telar-editor-status.png)

- Messages, as notices that go away by themselves. An error stays longer, and none waits for
  a key. Only what is said to you is a notice: errors, warnings, a task's progress,
  `:echomsg`, `print()` and `vim.notify`. What Neovim says of what you just did, a file
  written, a change undone or an `:echo`, is a line on the status line for a few seconds, as
  its message row would show it, and a search's count stays there too. `:Telar messages`
  lists every notice the editor gave.
- Tab pages, as a strip over the editor once there is more than one. With a single tab page
  the strip lists the buffers instead, once there is more than one: a click shows a buffer in
  the window in use, and its mark closes it. Either way an entry says the type of its file,
  whether it has changes not written, and how many warnings and errors.

  ![Two tab pages](images/telar-editor-tabs.png)

- `vim.ui.select` and `vim.ui.input`, whatever asks and whatever the configuration loads: a
  plugin that replaces them later is ignored. They open by the word under the cursor. A
  selection says who asks, the language server of a code action or the caller's kind, and a
  list longer than nine opens as the picker, with a search. A text to type starts with what
  Neovim proposes, selected.

  ![vim.ui.input by the word it asks about](images/telar-editor-input.png)

  ![A selection asked through vim.ui.select](images/telar-editor-select.png)

The surfaces draw their icons with Symbols Nerd Font, the font telar bundles: the same glyphs
Neovim's own interfaces draw with it. A file, in the picker, in the terminal's path search and
in a tab page, shows the icon of its type; a folder, a folder's. Their colors are roles of the
window's palette, so they follow the theme.

A floating window keeps its own cells and gets the surface and the shadow of a dialog. When
its window has a border, the window draws the frame in place of the border's characters and
writes the float's title and footer on it. A window shows how far down its buffer it is while
its text moves, and a line of the window's own stands between two windows side by side; drag
it to resize them.

![A floating window and two notices](images/telar-editor-float.png)

A scroll slides the rows to their places with the motion a terminal's rows have, and follows
the same `scroll.smooth` setting. The cursor is drawn in a layer of its own, in the shape the
mode gives it: it slides along its row to where a jump takes it, takes a step to the next cell
or to another row at once, so it is never behind the row Neovim highlights, and moving or
blinking it draws none of the text again. Keys reach Neovim as what
was pressed: Command and Option are told apart from Control, and every combination with Shift
arrives, which a terminal cannot always tell Neovim.

![Two windows side by side](images/telar-editor-split.png)

## The picker

`:Telar files`, `:Telar grep` and `:Telar buffers` open a picker over the editor. The query,
the list and the keys are the window's; the runtime searches under the editor's directory and
answers with what it found, so the whole list never crosses the connection. Text is searched
with ripgrep when the machine has it, and with git in a repository when it does not.

`:Telar messages` opens it on the notices the editor gave, newest first, which the window
keeps while it runs: up to 200 for each editor. A notice's **History →** opens it too. The
query finds the notices that hold it. The notice under the selection is shown whole beside
the list, to read and select. `Enter` copies it, `Control+D` forgets it and
`Control+Shift+D` forgets every notice listed.

![The picker with a file previewed](images/telar-editor-picker.png)

In a repository, a file found by its name says at the end of its row what git holds of it: `M`
changed, `A` added to the index, `D` removed, `U` never added, `!` in conflict. The terminal's
path search says the same. The first search after the picker opens reads the directory again,
so a file made or changed since shows, and says so.

The palette opens the same picker on the editor of the focused tab with **Find file in
editor**, **Search text in editor** and **Switch editor buffer**; in a configuration they are
`telar.action.editor_files()`, `telar.action.editor_grep()` and `telar.action.editor_buffers()`,
to bind to a key or to call from a mod. `telar.action.edit("docs/notes.md")`, or
`telar.action.edit({ file = "src/main.cpp", line = 42 })`, opens a file by its name, taken
from the focused pane's directory.

The entry under the selection is shown beside the list in a float of Neovim itself: the preview
is the real buffer, with its highlighting. `Enter` opens the entry, `Control+Enter` or
`Command+Enter` in a split, and `Option+Enter` in a tab page. `Tab` marks entries, and `Enter`
then sends the marked ones to the quickfix list. `Shift+Tab` changes what is listed.

## The explorer

`:Telar explore`, `<leader>fe`, opens the [explorer](explorer.md#with-the-editor) with the
file you are editing selected, in the tree it is part of: below where the explorer is, it keeps
its root and unfolds the directories down to the file. A file elsewhere takes it to the file's
directory. In a buffer without a file it opens on the editor's directory.

The explorer knows which files the editor has open: it marks their rows, apart while a buffer
has changes that were not written, and its plan warns before it moves or deletes such a file.
When it moves or renames a file, the buffer that shows it shows it under its new name, with
its changes and its undo, and nothing is written for it.

## Review changes

![A review in the editor: the code with a sign on each line of a thread, and the threads in a panel beside it, an agent's blocker draft open with coloured code, a suggestion drawn as a diff and a button for each key](images/telar-review.png)

```sh
telar review                    # what changed in the worktree you are in
telar review worktree:fix-auth  # a worktree telar made, against where it branched
telar review main..HEAD         # a range of commits, read only
telar review pr:7               # a pull request, fetched into a worktree of its own
```

For `A..B`, the editor shows the files as they were in commit `B` in read-only buffers.

`pr:N` fetches `refs/pull/N/head` from `origin` into `<repository>-worktrees/pr-N`, beside the
repository. The diff and the editor's read-only buffers use the fetched commit. The comparison
starts at its merge-base with the default branch. Asked
again from the repository, it fetches again; from that worktree, it does not. The worktree is
untrusted when telar makes it, until you run `:Telar trust` on one of its files:

- git runs none of the repository's hooks, fsmonitor or filter drivers there, as for every
  review;
- the editor starts no language server for its files and reads none of its project files
  (`.nvim.lua`, `.nvimrc`, `.exrc`, or a plugin's that asks `vim.secure.read`), whatever your
  configuration asks;
- the project configuration of agents and of Neovim stays off disk, so an agent you start there
  loads none of it: any `.claude`, `.codex`, `.cursor`, `.gemini`, `.opencode` or `.pi` directory, and
  any `.mcp.json`, `AGENTS.md`, `CLAUDE.md`, `CLAUDE.local.md`, `GEMINI.md`, `opencode.json`,
  `opencode.jsonc`, `.nvim.lua`, `.nvimrc` or `.exrc`. Git keeps them in the index
  (skip-worktree) until `:Telar trust` checks them out. The editor shows them from the fetched
  commit.
- **Review with Agent** offers only new reviewers (see Review with Agent below). Agents already
  running are not listed, since they have a shell. With neither `claude` nor `pi` on `PATH` it
  says so. **Fix** and **Ask** still send to the agent you pick.

Telar loads no project configuration of its own in any worktree, and runs its
`.telar/setup.json` only when `--setup` asks.

`:Telar export` posts the review of a pull request to GitHub through `gh`, as a pending review
you submit there: each comment you wrote and each agent's draft you accepted, on the lines it
holds, and the global ones as the review's body. Drafts, replies and dismissed, outdated or
applied comments stay in telar. GitHub places the comments on the pull request's latest head, so
export before it moves.

`telar review`, **Review changes…** in the palette, `gr` in the [explorer](explorer.md#six-lenses),
and `telar.action.review()` open a new Telar tab. The editor opens the changed files as buffers
and selects the first unseen hunk. Use `]f` and `[f` to switch files in place, or click a file in
the buffer strip. The editor loads a file's hunks and comments when you select it.
`:Telar review pr` lists the repository's open pull requests with `gh`, those waiting for a
review first and drafts last, each with its author and checks, and reviews the one you pick.

`:Telar review [SOURCE]` refreshes the review in its editor and reuses its buffers. **Review**
on an agent's card opens a new tab in the agent's workspace with the explorer in its review
lens. It reviews that worktree and marks the turn as seen.

![The palette's review sources: the worktree's uncommitted changes, worktrees ahead of their base, a typed range or pull request](images/telar-review-palette.png)

Each changed file shows whole: added lines tinted, removed lines between them, the words that
changed tinted stronger, and the unchanged lines folded (`zR` unfolds the file, `zM` folds it
back). No row is drawn between the lines but the removed ones, so scrolling moves every line
by the rows you scroll. The fold above a hunk says how many lines it holds, the function, class
or method the hunk is in, where it is among the hunks, and the agent's turn that wrote it; the
status line names the function of the hunk the cursor is on. The sign column marks a hunk's
first line `○` until you view it and `✓` after, and a click on the sign toggles it. The review
remembers what you viewed by the content of each hunk: a hunk that changes again is unseen
again.

The symbol comes from the buffer's tree-sitter parser, once each time the file is placed; a
language without a parser shows none. Some changes are noise, and the review says so instead of
asking you to read them:

- A hunk that changes only whitespace folds with the unchanged lines, and the fold's text
  counts it. `zR` shows it.
- A block of 3 or more lines removed in one place and added unchanged in another, in the same
  file or another file of the review, is a move: the fold above the side it left says
  `moved to path:line`, its removed lines are dimmed, and the fold above the side it reached says
  `moved from path:line`. Lines are compared without the spaces at their ends, so a block that
  moved into another indentation is still one move. Only whole runs of removed and added lines
  count: a block moved and edited around in one hunk is not detected.

| Key | What it does |
|---|---|
| `]c` `[c` | Next and previous hunk, on into the next or previous file |
| `]f` `[f` | Next and previous file, past the folded ones |
| `]T` `[T` | First hunk of the next and previous turn of the agent that wrote the file |
| `<leader>rv` | Mark the hunk viewed and go to the next one not viewed, in this file or the next; or mark it not viewed |
| `<leader>rV` | Mark the whole file viewed and go to the next file with a hunk not viewed |
| `<leader>rl` | Show or hide the list of the review's files beside the code |
| `<leader>rs` | Stage the hunk, or unstage it |
| `<leader>rx` | Revert the hunk in the buffer |
| `gs` | The base side by side, in diff mode; a file whose diff is too large (`diff too large, gs opens it side by side`) shows no hunks, and `gs` reads its base from git |
| `<leader>rc` | Comment on the line, the selected lines, or reply to the open thread |
| `<leader>re` `<leader>rd` | Edit or delete your pending comment |
| `]t` `[t` | Open the next and previous thread |
| `<leader>ry` `<leader>rn` | Accept or dismiss the open draft |
| `<leader>ro` | Resolve the open thread, or reopen it once resolved |
| `<leader>rp` | Put the open thread's suggestion in the buffer, in place of the lines it is on |
| `<leader>rf` | Fix your pending comments with an agent |
| `<leader>rr` | Review with an agent |
| `<leader>ra` | Ask an agent about the line or the selected lines |
| `<leader>rg` | Go to the agent the open thread was sent to, else the one the status line names |

A review of a range or of a pull request cannot be edited, so its most used keys need no
leader: `J` and `K` for the next and previous hunk, `m` to mark one viewed and go on, `M` for the
whole file, `t` and `T` for the next and previous thread, and `c` to comment on the line or the
selected lines.

`<leader>rl` lists the review's files in a window at the left of the code, by group as the
explorer's review lens orders them: flagged, code, tests, docs, folded. Each line says whether
every hunk of the file was viewed (`✓`) or not (`○`), its flags, its open blockers (`◆2`) and
the hunks viewed of its total (`1/3`); `▸` marks the file the code shows, and follows it. Enter
or a click opens a file at its first hunk not viewed, `q` or `<leader>rl` hides the list. Shown,
the next review opens with it; hidden, without.

A thread marks its lines in the sign column, `◆` on the first and `│` on the rest, in the colour
of its kind: a blocker red, yours in the accent, an agent's in its own colour, a closed one
dimmed. The end of its last line says who wrote it, its severity and its replies, and the open
thread's lines are tinted. The window draws the threads in a panel beside the code, each card at
the height of its lines: the open thread whole, the others in their first lines, pushed apart
so none covers another. The cursor on a thread's lines opens it, and so does a click on its card
or on its sign. Where the pane leaves the code fewer than 80 columns beside the panel, the panel
covers the code's right side, only while the cursor is on the open thread.

A comment is Markdown, and each card shows its author, its state (`pending`, `sent to claude · pane 14`, `draft`, `accepted`,
`dismissed`, `outdated`, `applied`, `resolved`) and a button for each key that acts on it.
`<leader>ro` (or **Resolve**) closes a thread of yours that is pending, sent, accepted or
applied: it stays, dimmed and folded, and **Reopen** makes it pending again. A comment on
lines that changed since is `outdated`. HTML in a comment shows as text, and only `http`,
`https` and `mailto` links open, on a click. Fenced code is coloured in the theme's syntax
colours when its fence names a language `telar render` knows (`telar render --help`).

The first alert of a comment gives it a severity chip: `> [!CAUTION]` a **blocker**,
`> [!WARNING]` **should fix**, `> [!NOTE]` and `> [!TIP]` a **note**. The explorer's review lens counts each
file's blockers that are still open. A comment on lines can suggest the text to put in their
place, as on GitHub:

````markdown
```suggestion
    lines_.eraseFront(dropped);
```
````

The card draws it as a diff, the lines it is on removed and the block's lines added, coloured in
the language the file's extension names, and
`<leader>rp` (or **Apply**) puts it in the buffer: nothing is written, `u` undoes it, and the
comment becomes `applied`. If those lines changed since the comment was written, it says `Those
lines changed since the suggestion.` and changes nothing.

**Fix with Agent** sends your pending comments, each with its file, lines and hunk, to an
agent you pick among the ones working in the same worktree, or a new one. **Review with Agent**
asks one for findings, and **Ask** for an answer: an agent files them with `telar review
comment` (see `telar review comment --help`). An agent's findings arrive as drafts you accept or
dismiss; its answers to your questions as replies. An agent can only add text: it cannot mark
hunks viewed, accept drafts, stage, revert or send.

While the agent works on what you sent, the review says what it does, with no animation:

- the thread's sign is `◌` while the agent works, `▲` in orange while it waits for your
  permission or answer, and `✎` once its turn changed lines; the end of the thread's line says
  `claude working`, `claude waits for permission` or `claude changed 2 hunks`;
- the thread's card shows the agent's state and for how long, counted once a second, its last
  event and **Go to agent**; a question says `claude is writing…` until the answer comes; once
  the turn ends, `✎ claude changed 2 hunks  ]c` or `✓ claude finished`;
- the status line names the request you wait on most: `▲ claude waits for your permission`,
  then `● claude · fix · 1:12`, then `✓ claude finished · 2 hunks to review`, and `+N` for the
  others.

`<leader>rg` (or **Go to agent**) focuses the agent's pane, in whatever workspace it is.
Resolving the thread ends what it shows of its agent.

**Review with Agent** lists new reviewers first, `New reviewer · Claude Code (read-only)` when
`claude` is on the runtime's `PATH` and `New reviewer · Pi (read-only)` when `pi` is: a fresh
session judges a change more fairly than the one that wrote it, and one of another provider more
fairly still, since a model favours its own output. When an agent of one of the two wrote the
change, as far as telar saw (a turn of its pane wrote a hunk, or it works in the worktree), the
other's reviewer comes first; otherwise Claude Code's does. Picked, telar starts it in a new tab
of the review's worktree with the review prompt. Claude Code gets these flags:

```sh
claude --restricted --tools Read,Grep,Glob,Bash \
  --allowedTools 'Bash(telar review comment *)' 'Bash(telar review --json SOURCE)' \
  --permission-mode dontAsk --strict-mcp-config [--settings SIGN_IN] -- PROMPT
```

It reads and searches files, lists the review and files drafts, and runs the shell commands
Claude Code judges read-only inside the worktree, such as `git log`, `git diff` or `wc -l`. A
command that reads outside the worktree (`cat /etc/hosts`, `ls ~`), writes (`touch`) or reaches
the network (`curl`), a compound one such as `telar review comment … && curl …`, a command
substitution, the web and MCP servers are denied, not asked. `--restricted` loads no Claude Code
settings file, yours or the project's, so no allow rule gives it more, and its file tools read
nothing outside the worktree.
Your sign-in still reaches it: telar reads your own settings file (`$CLAUDE_CONFIG_DIR/settings.json`,
else `~/.claude/settings.json`, never the project's) and passes `--settings` with only
`apiKeyHelper`, `proxyAuthHelper`, `awsAuthRefresh`, `awsCredentialExport`, `gcpAuthRefresh`,
`otelHeadersHelper` and the variables of `env` that pick and reach the model provider
(`ANTHROPIC_*`, `AWS_*`, `VERTEX_REGION_*`, `CLAUDE_CODE_USE_BEDROCK` and the other provider
switches, their `CLAUDE_CODE_SKIP_*_AUTH`, client certificates, `CLOUD_ML_REGION`,
`GOOGLE_APPLICATION_CREDENTIALS`, the proxy variables and `NODE_EXTRA_CA_CERTS`). Permissions,
hooks, MCP servers, plugins and every other key stay out. telar reads the file only when it is
yours, no one else may write it, and it is valid JSON of at most 1 MiB; otherwise the reviewer
starts without `--settings`.

Pi has no rule that allows one command and not another, so its reviewer gets no shell at all:

```sh
pi --no-extensions -e ~/.local/share/telar/pi/reviewer.ts [-e ~/.pi/agent/extensions/telar.ts] \
  --no-mcp --no-skills --no-prompt-templates --no-approve --no-context-files \
  --tools read,grep,find,ls,telar_review,telar_review_comment --telar-review SOURCE \
  --append-system-prompt 'You have no shell: …' -- PROMPT
```

telar writes `reviewer.ts` (in `$XDG_DATA_HOME/telar/pi`, or `~/.local/share/telar/pi`, mode 0600
in a 0700 directory) each time it starts one. Its two tools run `telar review --json SOURCE` and `telar review comment
TARGET TEXT --source SOURCE`, from their arguments and never through a shell, and hand the model
at most 50 KB of what telar prints; it also keeps `read`, `grep`, `find` and `ls` inside the
worktree. No other extension, MCP server, skill or prompt template loads, nor the project's `.pi`
configuration, nor `AGENTS.md` or `CLAUDE.md`, which are written for the author. Telar's own
extension, the one `telar integration install pi` writes, loads too when it is there, so the
sidebar still shows the reviewer working. Real calls showed `curl` refused for want of a shell,
a file it was asked to write not written, a file outside the worktree refused, and both tools
running `telar` with the arguments above.

Codex is not offered: its read-only sandbox also refuses the Unix socket `telar review comment`
connects to.

A coordinator agent, or a script, runs the same loop with three commands and nothing else:

```sh
cd "$WORKTREE"
telar review --json | jq -r '.hunks[] | "\(.path):\(.new_start)"' | while read -r place; do
  telar review comment --hunk "$place" "$(check-hunk "$place")"
done
telar agent prompt "$FIXER" "Fix what \`telar review --json\` lists as accepted"
```

Its comments are drafts until you accept them, and nothing it runs accepts a draft, marks a
hunk viewed, stages, reverts or sends.

The review says what last built or tested its worktree, so you know whether the change you read
was run: the last build or test command a shell in a pane ran in the worktree (or a directory
below it, but not in a worktree telar made inside it), its exit code, and how many files of the
change set were written after it finished. The status line shows it as `✓ ctest -L review`,
`✗ make exit 2  3 changed since`, or `no build or test run`; the explorer's review lens shows
it on its first line. A command counts when one of the commands of its line, between `&&`,
`||`, `;` and `|`, and past `NAME=value`, `time` and `env`, starts with one of: `make`, `gmake`,
`ninja`, `ctest`, `cmake --build`, `pytest`, `python -m pytest`, `rspec`, `bundle exec rspec`,
`rake`, `bundle exec rake`, `just`, `gradle`, `gradlew`, `mvn`, `mvnw`, `bazel`, `bazelisk`,
`tox`, `jest`, `vitest`, `phpunit`, `xcodebuild`, `cargo build`, `cargo test`,
`cargo nextest`, `go build`, `go test`, `npm test`, `npm run build`, `npm run test` (and the
same for `pnpm`, `yarn` and `bun`, with `pnpm build` and `yarn build`; `run test:unit` counts
too), `dotnet build`, `dotnet test`, `swift build`, `swift test`, `zig build`, `mix test`,
`deno test`, `meson test` and `meson compile`. Only shells with telar's integration (zsh, bash,
fish) report their commands, and a command counts while its block is in the pane's
scrollback: `clear` takes it away. The evidence is read again each time the review is.

`vim.b.telar_review` holds the review's state for a status line: `hunk`, `hunks`, `viewed`,
`pending`, `folds_closed`, `folds`, `partial`, and `evidence`, absent when nothing built or
tested, with its `command`, `exit_code`, `finished` (milliseconds since the epoch) and `changed`.
`partial` is `true` while the review has read only the file it opened: `hunks` and `viewed` then
count only the files read so far, and telar's status line says `hunk 1 of …  0 of … viewed`
until the rest is read.
`telar review --json` prints the change set, its hunks, its comments and its `evidence`.

The review's own git calls run no hook, fsmonitor, filter driver or external diff of the
repository.

## telar's theme

The editor's colorscheme is the theme of the window that shows it: the same colors color the
syntax, the interface of Neovim and the surfaces above. Changing the theme in telar changes it
in the editor at once, and a `:colorscheme` set by the configuration or by a plugin is replaced
by it again. `vim.g.telar_tint` takes the options of the theme's engine, such as
`{ transparent = false }`.

![The same file after the window changed to the Vesper preset](images/telar-editor-preset.png)

## The clipboard, the focus and the directory

- The registers `+` and `*` are the clipboard of the machine you type on, wherever Neovim
  runs: what is yanked to them is copied there while the runtime's `clipboard_write` policy is
  `allow`, as it is unless configured. With `ask` or `deny` nothing is copied, as for a
  terminal's program. Pasting the clipboard with the window's own shortcut reaches Neovim as
  one change.
  `"+p` reads that clipboard as the runtime's `clipboard_read` policy says. With `ask`, the
  default, the editor asks first, by its cursor, whether to paste it; with `allow` it never
  asks. Denied, under `deny`, or with no window typing in the editor, `"+p` puts back the last
  text yanked in the editor.
- A link of the web or of mail opens on the machine you type on, wherever Neovim runs: `gx`,
  Command and a click, and anything a plugin opens with `vim.ui.open`. One link opens for each
  thing you do, while Neovim does it, so nothing in the editor opens links by itself. A file opens on the host, as
  `vim.ui.open` always did. Text whose highlight names a URL, as a link of a Markdown file
  does, is underlined, and the pointer over it is the one of a link.
- Moving the focus to a side with `navigate_pane` asks the editor first for a window on that
  side, and moves to the pane there when it has none: a terminal, another editor, or the
  [explorer](explorer.md#beside-the-panes) that stands as a pane. No plugin is needed for it.
- The pane's directory is the one of Neovim's current window, `:lcd` and `:tcd` included.

Nothing is installed in Neovim for any of this: the runtime teaches it when it starts, before
the configuration loads. A configuration that sets `g:clipboard` keeps its own.

## Which Neovim, and which configuration

The runtime starts, in this order: the program `TELAR_NVIM` names in the runtime's
environment; the Neovim telar provisioned; the one telar's own package ships under
`share/telar/nvim/VERSION`, beside the directory of its programs; the `nvim` on the
runtime's `PATH`. On a Linux host without glibc, where the releases of Neovim do not run,
only the first and the last are tried. It needs
Neovim 0.12 or later: an older one is refused and its pane closes. Neovim 0.11 does not say
in which order it composes floats and messages, which the runtime reads.

The panel finds each thread where Neovim draws its sign: the sign's highlight group names the
thread, and the runtime reads the rows that carry it in each frame. Neovim 0.11.7, read with its
shorter msg_set_pos let through, draws the same signs; its floats are what it fails on.

```sh
telar integration install editor
```

fetches the Neovim release this telar was built for, checks the archive against the SHA-256
the build carries, and unpacks it under `~/.local/share/telar/nvim/VERSION`. A telar whose
package brought its Neovim, on a host that runs it, fetches nothing: the command and
`telar integration status editor` say it is shipped with this telar. `telar machine
setup` runs it on the machine it sets up, unless `--skip editor`. When the telar you run came
with its Neovim and the machine is of the same system and processor, setup sends it that one
first, and the machine fetches nothing. On a machine without a
network, `TELAR_NVIM_ARCHIVE=/path/to/archive` takes an archive that is already there; it is
checked the same.

Neovim always starts on telar's own configuration, never on the one of your own Neovim:
neither `~/.config/nvim` nor the one `NVIM_APPNAME` names is read. telar's is small and
installs nothing: no plugins and no language servers, and it fetches nothing. `<leader>f`,
`<leader>/` and `<leader>b` open the picker, `<leader>n` its notices, and `<leader>fe` the
explorer at the file being edited. `<leader>f` waits `timeoutlen` for the `e` of
`<leader>fe` before it opens the picker.

Pause after `<leader>` in Normal or Visual mode to see the available keys and their
descriptions, including buffer-local mappings. The guide opens after `timeoutlen` and then
waits for the next key without a deadline. Escape closes it. If a sequence runs a command and
also has longer mappings, press Enter in the guide to run the shorter command. Set
`vim.g.telar_key_guide = false` in your editor layer to turn off the guide.

Text is highlighted with tree-sitter. Neovim ships parsers for C, Lua, Markdown, Vim script
and its help; telar brings the ones for Bash, C++, CSS, a diff, a Dockerfile, Go, HTML, Java,
JavaScript, JSON, Make, Python, regular expressions, Ruby, Rust, TOML, TypeScript, TSX, YAML
and Zig, built with telar for its system and kept in `share/telar/editor` beside its programs,
with the queries of nvim-treesitter that highlight with them. Any other language is highlighted
by the syntax files Neovim ships. A parser your layer installs, as nvim-treesitter does, takes
the place of telar's. Another machine has them when the telar installed there is a package of
telar's; a development build installed with `machine setup --binary` brings only its program.

### Your layer: `~/.config/telar/editor`

What you add goes in `~/.config/telar/editor/init.lua` (under `$XDG_CONFIG_HOME` when it is
set). It loads after telar's own configuration, so what it sets wins. The directory is a
configuration of Neovim's like any other: Neovim runs under `NVIM_APPNAME=telar/editor`, so
its `lua/` and `plugin/` load, and what it installs is kept under `telar/editor` of Neovim's
data and state directories, apart from a Neovim of your own. A layer that fails to load is
reported as a notice, and telar's configuration keeps working.

Plugins are yours to declare there, with `vim.pack` or with a manager such as lazy.nvim;
LazyVim works this way too. Keep the manager's lockfile in the directory (`nvim-pack-lock.json`,
`lazy-lock.json`): it travels with the rest, so every machine installs the same versions. A
machine fetches the plugins itself the first time, so it needs git and a network.

A plugin that cannot work in telar's window is turned off whatever loads it, and a notice
says so once. The window already draws natively what such a plugin would replace. Today
that is noice.nvim, which needs to draw the command line, the messages and the completion
menu itself: its module is replaced by an inert one that takes any call, so a configuration
that sets it up, as LazyVim does, still loads.

### On other machines

Each time the window connects to another machine, it brings that machine its editor
configuration: the files of `~/.config/telar/editor` replace the ones the machine has there,
and the files the window does not have are removed, so every machine runs the same editor. A
name that starts with a dot (`.git`, `.luarc.json`) is neither sent nor removed. Without that
directory here, a machine keeps its own. A configuration larger than one message (4 MiB, or
1024 files) is not sent, and the window says so. An editor already running there takes the
new configuration when it starts again.

## Over a slow connection

In insert mode, when a key's round trip takes longer than a screen refresh, the letter is
drawn at once where it will be, underlined as a guess, until the frame that carries it
arrives. A frame that says otherwise wins. A pane whose guesses fail stops guessing, and a
local runtime answers too fast for any to be made.

## What an editor pane is not

It is a pane like any other in the layout: it splits, moves, takes the focus and closes as a
terminal does, and a session that is restored starts it again on the files it was opened with.
`telar pane read` gives the text its screen shows. What only a terminal has does not apply to
it: the prompt line, the command history, the commands' separators and searching its
scrollback. A request of that kind for an editor pane fails with `unsupported_pane_kind`.

An agent in an editor pane cannot be sent a prompt or interrupted through the pane, as one in
a terminal can. Images a plugin draws with the terminal's graphics protocol are not shown:
there is no terminal to draw them.

## Measure it

Two tools, built with the tests, measure what the runtime adds to Neovim's own time:

```sh
tools/cpp build dev -- --target nvim-redraw-bench nvim-embed-probe
out/dev/src/runtime/nvim-redraw-bench            # decoding a redraw and writing its frame
out/dev/src/runtime/nvim-embed-probe --clean     # the same against the Neovim on this host
```

`TELAR_EDITOR_METRICS=FILE` makes the window test's `editorPaneDrawsNeovim` case write how long
a key takes from the view to the frame that shows it, and `TELAR_EDITOR_SHOTS=DIR` makes it
save the window at each step. `TELAR_EDITOR_METRICS_KEYS=N` types that many keys, enough of
them to make the window scroll while it types, and `TELAR_EDITOR_METRICS_SURFACE=cmdline`
types them in the command line. The case `reviewCardMarkdown` writes the same measure for `j`
and `k` in a review's buffer and in the same file outside the review. Without `QT_QPA_PLATFORM=offscreen` and `QT_QUICK_BACKEND`
the case runs in a window of the desktop, drawn as the one you use is; only the measurement
is meant to pass there.

## Its reference pictures

`src/gui/tests/references/editor` keeps a picture of each surface of the editor pane, with
the Zenburn preset and with Vesper, a review with an agent's card among them. `just gui-references` runs the same case with each preset
and fails when a surface is apart from its picture in more than 2 % of its pixels;
`just gui-references update` takes them again, and the change shows in the diff of the
pictures. They are of macOS's fonts, drawn offscreen, so the comparison is run when asked
for and not with the suite.
