module telar.gui.features.explorer;

import std;

import telar.base.memory.allocators;
import telar.base.text.utf8;
import telar.base.ds;
import telar.tbc;
import telar.wire.files;

namespace telar::gui::features::explorer {

  namespace {

    using Text = ds::String<Memory>;

    template <typename... Arguments>
    void report(View& view, Tone tone, std::format_string<Arguments...> format, Arguments&&... arguments) {
      Text text{view.memory};

      ds::formatTo(text, format, std::forward<Arguments>(arguments)...);
      say(view, text.view(), tone);
    }

    using Windows = ds::Vec<ds::Box<Window, Memory>, Memory>;
    using Edits = ds::Vec<Edit, Memory>;

    // The window `index` among `windows`. It borrows the windows alone, so a command keeps it
    // while it changes another field of the view.
    Window& windowAt(Windows& windows, std::size_t index) noexcept {
      return windows.atMut(index).getMut();
    }

    // A name in a directory.
    struct Child {
      std::string_view directory;
      std::string_view name;
    };

    void join(Text& path, const Child& child) {
      path.assign(child.directory);
      if (!child.directory.ends_with('/')) {
        path.push('/');
      }

      path.append(child.name);
    }

    bool holds(const ds::Vec<Text, Memory>& paths, std::string_view path) noexcept {
      return std::ranges::any_of(paths, [&](const Text& kept) {
        return kept.view() == path;
      });
    }

    void add(ds::Vec<Text, Memory>& paths, std::string_view path) {
      if (!holds(paths, path)) {
        paths.push(Text{paths.memory(), path});
      }
    }

    void drop(ds::Vec<Text, Memory>& paths, std::string_view path) {
      paths.retain([&](const Text& kept) {
        return kept.view() != path;
      });
    }

    constexpr bool selectable(RowKind kind) noexcept {
      return kind == RowKind::entry || kind == RowKind::added || kind == RowKind::change || kind == RowKind::pane || kind == RowKind::worktree || kind == RowKind::match || kind == RowKind::review;
    }

    // Whether a lens lists the files of the machine: the panes and the worktrees are no files.
    constexpr bool listsFiles(Lens lens) noexcept {
      return lens != Lens::panes && lens != Lens::worktrees;
    }

    // A row that names a file or a directory of the machine by its path.
    constexpr bool namesPath(RowKind kind) noexcept {
      return kind == RowKind::entry || kind == RowKind::change || kind == RowKind::match;
    }

    constexpr char lowered(char character) noexcept {
      return character >= 'A' && character <= 'Z' ? static_cast<char>(character - 'A' + 'a') : character;
    }

    // Whether `text` holds `part`, without regard to the case of ASCII letters.
    bool holdsFolded(std::string_view text, std::string_view part) noexcept {
      if (part.empty()) {
        return true;
      }

      const auto found = std::ranges::search(text, part, [](char left, char right) {
        return lowered(left) == lowered(right);
      });

      return !found.empty();
    }

    // The place of `directory` among the machine's directories.
    ds::Option<std::uint32_t> holderOf(const State& state, std::string_view path) noexcept {
      for (std::size_t index = 0; index < state.directories.size(); ++index) {
        if (state.directories[index]->path.view() == path) {
          return static_cast<std::uint32_t>(index);
        }
      }

      return ds::none;
    }

    const PaneFact* focusedPane(const Context& context) noexcept {
      const auto found = std::ranges::find(context.panes, context.focused, &PaneFact::id);

      return found == context.panes.end() ? nullptr : std::to_address(found);
    }

    // What building the rows of a window carries down the tree.
    // What is not on disk yet and shows among what is: the changes typed, and the files arriving
    // from another machine.
    struct Pending {
      const Edits& edits;
      const ds::Vec<Transfer, Memory>& transfers;
      // The keys a note names: the ones that list what it says is left out.
      const Keymap& keymap;
    };

    struct Build {
      Window& window;
      const Edits& edits;
      const ds::Vec<Transfer, Memory>& transfers;
      const State& state;
      // The entries of a directory in the window's order, reused at every level.
      ds::Vec<std::uint32_t, Memory> order;
    };

    std::uint32_t keepText(Window& window, std::string_view text) {
      const auto offset = static_cast<std::uint32_t>(window.text.size());

      window.text.extend(std::span<const char>{text});
      return offset;
    }

    constexpr std::uint32_t heightOf(RowKind kind) noexcept {
      switch (kind) {
      case RowKind::entry:
      case RowKind::added:
      case RowKind::change:
      case RowKind::pane:
      case RowKind::worktree:
      case RowKind::match:
      case RowKind::review:
        return RowHeights::entry;
      case RowKind::header:
        return RowHeights::header;
      case RowKind::note:
        return RowHeights::note;
      case RowKind::diff:
        return RowHeights::diff;
      }

      return RowHeights::entry;
    }

    // Where the row after `row` starts.
    constexpr std::uint32_t below(const Row& row) noexcept {
      return row.offset + heightOf(row.kind);
    }

    // Adds `row` to `window` below its last one, where that one ends.
    void place(Window& window, Row row) {
      row.offset = window.rows.empty() ? 0 : below(window.rows[window.rows.size() - 1]);
      window.rows.push(row);
    }

    // A row of `window` that shows `text`: `row` says its kind, its depth and what it stands for.
    void pushText(Window& window, Row row, std::string_view text) {
      row.text = keepText(window, text);
      row.text_size = static_cast<std::uint32_t>(text.size());
      place(window, row);
    }

    // The lines of a file's diff, below its row.
    void pushDiff(Window& window, std::string_view diff, std::uint8_t depth) {
      std::size_t lines = 0;

      while (!diff.empty() && lines < ViewLimits::diff_lines) {
        const auto end = diff.find('\n');
        const auto line = diff.substr(0, end);

        pushText(window, {.kind = RowKind::diff, .depth = depth, .tone = toneOf(line)}, line);
        diff.remove_prefix(end == std::string_view::npos ? diff.size() : end + 1);
        ++lines;
      }

      if (!diff.empty()) {
        pushText(window, {.kind = RowKind::note, .depth = depth}, "… the preview shows the rest");
      }
    }

    // The diff of the file at `path` below its row, when the window unfolds it and its runtime
    // has sent it.
    void pushUnfolded(Window& window, const State& state, std::string_view path, std::uint8_t depth) {
      if (!holds(window.diffs, path)) {
        return;
      }

      if (const auto* inspection = inspected(state, path)) {
        pushDiff(window, inspection->diff.view(), depth);
      }
    }

    // The rows of the changes not written that add an entry to `directory`.
    void pushAdded(Build& build, std::string_view directory, std::uint8_t depth) {
      for (const auto& edit : build.edits) {
        if ((edit.kind == EditKind::create || edit.kind == EditKind::paste) && edit.machine == build.window.machine && edit.path.view() == directory) {
          pushText(build.window, {.kind = RowKind::added, .depth = depth, .directory = edit.directory, .item = edit.id}, edit.name.view());
        }
      }

      // A file that arrives shows where it will be, until its directory is read again.
      for (const auto& transfer : build.transfers) {
        if (transfer.to == build.window.machine && !ended(transfer.phase) && transfer.directory.view() == directory) {
          pushText(build.window, {.kind = RowKind::added, .depth = depth, .directory = transfer.tree, .item = transfer.id | arriving_item}, transfer.name.view());
        }
      }
    }

    // A directory being listed: its place among the machine's, its path, how deep it is below
    // the window's root, and the size of the largest entry it lists.
    struct Level {
      std::uint32_t holder = 0;
      std::string_view path;
      std::uint8_t depth = 0;
      std::uint64_t largest = 1;
    };

    // Keeps in `build.order` the entries of the level that the window lists, and counts at its
    // root what it leaves out. Returns the size of the largest one kept.
    std::uint64_t keepListed(Build& build, const Directory& directory, const Level& level) {
      auto& window = build.window;
      std::uint64_t largest = 1;
      Text child{window.rows.memory()};

      for (std::size_t index = 0; index < directory.entries.size(); ++index) {
        const auto& entry = directory.entries[index];
        const auto name = directory.name(entry);

        join(child, {.directory = level.path, .name = name});

        const bool hidden = !window.hidden && name.starts_with('.');
        const bool ignored = !window.ignored && standing(build.state.repository, child.view(), entry.directory).ignored;

        if (level.depth == 0) {
          window.bytes += entry.size;
          window.hidden_entries += hidden ? 1 : 0;
          window.ignored_entries += ignored && !hidden ? 1 : 0;
        }

        // A filter keeps an unfolded directory to look below it, and drops it later if nothing
        // there matched.
        const bool unfolded = entry.directory && !window.filter.empty() && holds(window.expanded, child.view());

        if (hidden || ignored || (!unfolded && !holdsFolded(name, window.filter.view()))) {
          continue;
        }

        build.order.push(static_cast<std::uint32_t>(index));
        largest = std::max(largest, entry.size);
      }

      return largest;
    }

    // Orders the entries a level lists as the window sorts them: the runtime listed them by name.
    void sortListed(std::span<std::uint32_t> listed, const Directory& directory, Sort sort) {
      if (sort == Sort::name) {
        return;
      }

      std::ranges::stable_sort(listed, [&](std::uint32_t left, std::uint32_t right) {
        const auto& first = directory.entries[left];
        const auto& second = directory.entries[right];

        if (sort == Sort::size) {
          return first.size > second.size;
        }

        return std::pair{first.identity.modified_seconds, first.identity.modified_nanoseconds} > std::pair{second.identity.modified_seconds, second.identity.modified_nanoseconds};
      });
    }

    void walk(Build& build, std::string_view path, std::uint8_t depth);

    // The row of the entry `index` of a level, the diff it unfolds and, for a directory unfolded,
    // what is below it.
    void pushEntry(Build& build, const Level& level, std::uint32_t index) { // NOLINT(misc-no-recursion): a tree unfolds ViewLimits::depth directories deep at most
      constexpr std::uint64_t whole = 1000;
      const auto& directory = *build.state.directories[level.holder];
      const auto& entry = directory.entries[index];
      Text child{build.order.memory()};

      join(child, {.directory = level.path, .name = directory.name(entry)});

      const bool expanded = entry.directory && holds(build.window.expanded, child.view());

      place(
          build.window,
          {
              .kind = RowKind::entry,
              .depth = level.depth,
              .directory = entry.directory,
              .expanded = expanded,
              .share = static_cast<std::uint16_t>(entry.size * whole / level.largest),
              .holder = level.holder,
              .entry = index,
          }
      );

      if (!entry.directory) {
        pushUnfolded(build.window, build.state, child.view(), static_cast<std::uint8_t>(level.depth + 1));
      }

      const auto own = build.window.rows.size();

      if (expanded && std::cmp_less(level.depth + 1, ViewLimits::depth)) {
        walk(build, child.view(), static_cast<std::uint8_t>(level.depth + 1));
      }

      // An unfolded directory the filter kept only to look below it, where nothing matched.
      if (expanded && build.window.rows.size() == own && !holdsFolded(directory.name(entry), build.window.filter.view())) {
        build.window.rows.truncate(own - 1);
      }
    }

    void walk(Build& build, std::string_view path, std::uint8_t depth) { // NOLINT(misc-no-recursion): a tree unfolds ViewLimits::depth directories deep at most
      const auto holder = holderOf(build.state, path);
      if (!holder) {
        return;
      }

      const auto& directory = *build.state.directories[*holder];
      if (!directory.listed) {
        pushText(build.window, {.kind = RowKind::note, .depth = depth}, "reading…");
        return;
      }

      if (directory.failed) {
        pushText(build.window, {.kind = RowKind::note, .depth = depth}, "this account may not read it, or it is gone");
        return;
      }

      // The entries this level lists, in the window's order.
      const auto first = build.order.size();
      Level level{.holder = *holder, .path = path, .depth = depth};

      level.largest = keepListed(build, directory, level);
      sortListed(build.order.viewMut().subspan(first), directory, build.window.sort);
      for (std::size_t place = first; place < build.order.size(); ++place) {
        pushEntry(build, level, build.order[place]);
      }

      build.order.truncate(first);
      pushAdded(build, path, depth);
      if (!directory.whole()) {
        pushText(build.window, {.kind = RowKind::note, .depth = depth}, "reading more…");
      } else if (directory.total > directory.entries.size()) {
        Text more{build.order.memory()};

        ds::formatTo(more, "… {} more entries are not listed", directory.total - directory.entries.size());
        pushText(build.window, {.kind = RowKind::note, .depth = depth}, more.view());
      }
    }

    // The files the panes of the machine touched below the root, the newest first and each once:
    // a flat list of paths from the root, as what a filter finds.
    void buildTouched(Window& window, const State& state) {
      const auto& touches = state.touches;
      constexpr std::uint64_t whole = 1000;
      std::uint64_t largest = 1;

      window.loading = false;
      if (!touches.known) {
        pushText(window, {.kind = RowKind::note}, "asking who touched what…");
        return;
      }

      for (std::size_t index = 0; index < touches.items.size(); ++index) {
        const auto path = touches.path(touches.items[index]);
        const auto root = window.root.view();
        if (path == root || !within(path, root)) {
          continue;
        }

        const auto below = path.substr(root == "/" ? 1 : root.size() + 1);
        if (!holdsFolded(below, window.filter.view())) {
          continue;
        }

        // The newest touch of a file names it; the ones before it show in its preview.
        const bool named = std::ranges::any_of(touches.items.view().first(index), [&](const Touch& earlier) {
          return touches.path(earlier) == path;
        });

        if (!named) {
          largest = std::max(largest, touches.items[index].size);
          pushText(window, {.kind = RowKind::match, .item = static_cast<std::uint32_t>(index)}, below);
          // A filter lists the paths alone.
          if (window.filter.empty()) {
            pushUnfolded(window, state, path, 1);
          }
        }
      }

      // Each one's size against the largest of them, as the entries of a directory.
      for (auto& row : window.rows.viewMut()) {
        if (row.kind == RowKind::match) {
          row.share = static_cast<std::uint16_t>(touches.items[row.item].size * whole / largest);
        }
      }

      if (window.rows.empty()) {
        pushText(window, {.kind = RowKind::note}, window.filter.empty() ? "no pane touched a file below this directory lately" : "no file touched lately matches");
      }
    }

    // The paths the runtime found below the root for the window's filter, in the order it ranks
    // them: a flat list, built from its answer alone.
    void buildMatches(Window& window, const State& state) {
      const auto& search = state.search;

      window.matching = true;
      window.loading = false;
      if (!search.known || !search.of(window.root.view(), queryOf(window))) {
        pushText(window, {.kind = RowKind::note}, "searching…");
        return;
      }

      for (std::size_t index = 0; index < search.matches.size(); ++index) {
        const auto& match = search.matches[index];

        pushText(window, {.kind = RowKind::match, .directory = match.directory, .item = static_cast<std::uint32_t>(index)}, search.path(match));
      }

      if (search.matches.empty()) {
        pushText(window, {.kind = RowKind::note}, search.waiting != 0 ? "searching…" : "nothing below this directory matches");
      } else if (search.truncated) {
        pushText(window, {.kind = RowKind::note}, "… more match: a longer filter narrows them");
      }
    }

    // Entries of a kind the root leaves out: how many, what they are called, and the keys that
    // list them, when the map has some.
    struct LeftOut {
      std::uint32_t count = 0;
      std::string_view what;
      std::string_view keys;
    };

    // `3 dotfiles (g.)`: one part of the note of what the root leaves out.
    void appendLeftOut(Text& note, const LeftOut& left) {
      if (left.count == 0) {
        return;
      }

      ds::formatTo(note, "{}{} {}", note.empty() ? "" : " · ", left.count, left.what);
      if (!left.keys.empty()) {
        ds::formatTo(note, " ({})", left.keys);
      }
    }

    // The last row of a tree says how many entries of its root the window leaves out, as the
    // status line says which it lists.
    void pushLeftOut(Window& window, const Keymap& keymap) {
      if (!window.filter.empty() || (window.hidden_entries == 0 && window.ignored_entries == 0)) {
        return;
      }

      Text note{window.rows.memory()};

      appendLeftOut(note, {.count = window.hidden_entries, .what = window.hidden_entries == 1 ? "dotfile" : "dotfiles", .keys = keysOf(keymap, Command::toggle_hidden)});
      appendLeftOut(note, {.count = window.ignored_entries, .what = "ignored by git", .keys = keysOf(keymap, Command::toggle_ignored)});
      note.append(" not listed here");
      pushText(window, {.kind = RowKind::note}, note.view());
    }

    void buildTree(Window& window, const Pending& pending, const State& state) {
      const auto* root = find(state, window.root.view());

      window.loading = root == nullptr || !root->listed;
      if (root != nullptr && root->listed) {
        {
          Build build{.window = window, .edits = pending.edits, .transfers = pending.transfers, .state = state, .order = ds::Vec<std::uint32_t, Memory>{window.rows.memory()}};

          walk(build, root->path.view(), 0);
        }

        pushLeftOut(window, pending.keymap);
      }
    }

    constexpr bool isStaged(const Change& change) noexcept {
      return change.staged != FileState::unchanged && change.staged != FileState::ignored;
    }

    constexpr bool isUnstaged(const Change& change) noexcept {
      return change.unstaged != FileState::unchanged && change.unstaged != FileState::ignored && change.unstaged != FileState::untracked;
    }

    constexpr bool isUntracked(const Change& change) noexcept {
      return change.unstaged == FileState::untracked;
    }

    // What of a repository a window rooted at `root` holds: nothing of one it is outside of, all
    // of one it is the top of or above, else the paths below `prefix`, the root as the repository
    // names it.
    struct Part {
      bool any = false;
      std::string_view prefix;
    };

    tbc::val_a<Part> partOf(const Repository& repository, tbc::val_a<std::string_view> root) noexcept {
      const auto top = repository.root.view();

      if (top.empty() || root.empty()) {
        return {};
      }

      if (within(top, root)) {
        return {.any = true};
      }

      if (!within(root, top)) {
        return {};
      }

      // The root as the repository names it: what follows its top.
      root.remove_prefix(std::min(root.size(), top == "/" ? std::size_t{1} : top.size() + 1));
      return Part{.any = true, .prefix = root};
    }

    constexpr bool holds(const Part& part, std::string_view path) noexcept {
      if (!part.any || part.prefix.empty()) {
        return part.any;
      }

      return path.size() > part.prefix.size() && path.starts_with(part.prefix) && path[part.prefix.size()] == '/';
    }

    // How many changed paths of the repository are below the window's root: what its lens of
    // changes counts.
    std::uint32_t changesBelow(const Window& window, const State& state) noexcept {
      const auto& repository = state.repository;
      const auto part = partOf(repository, window.root.view());

      if (!part.any || part.prefix.empty()) {
        return part.any ? repository.staged + repository.unstaged + repository.untracked : 0;
      }

      std::uint32_t count = 0;

      for (const auto& change : repository.changes) {
        count += holds(part, repository.path(change)) ? 1 : 0;
      }

      return count;
    }

    // The changed paths of the repository below the window's root in three groups, as `git
    // status` lists them, each by its path from that root.
    void buildChanges(Window& window, const State& state) {
      const auto& repository = state.repository;
      // The root as it is now, kept apart from the window the rows are pushed to.
      const Text root{window.rows.memory(), window.root.view()};
      const auto part = partOf(repository, root.view());

      struct Group {
        std::string_view title;
        bool (&belongs)(const Change&) noexcept;
      };

      const ds::Array<Group, 3> groups{
          Group{.title = "Staged", .belongs = isStaged},
          Group{.title = "Unstaged", .belongs = isUnstaged},
          Group{.title = "Untracked", .belongs = isUntracked},
      };

      Text whole{window.rows.memory()};
      Text below{window.rows.memory()};

      window.loading = !repository.known;
      for (std::size_t place = 0; place < groups.size() && part.any; ++place) {
        const auto& group = groups[place];
        bool titled = false;

        for (std::size_t index = 0; index < repository.changes.size(); ++index) {
          const auto& change = repository.changes[index];
          const auto path = repository.path(change);
          if (!group.belongs(change) || !holds(part, path)) {
            continue;
          }

          // The path from the window's root: what the root holds of the repository's, or, from
          // a root above the repository, the way down to it first.
          join(whole, {.directory = repository.root.view(), .name = path});
          below.assign(whole.view().substr(root.view() == "/" ? 1 : root.size() + 1));
          if (!holdsFolded(below.view(), window.filter.view())) {
            continue;
          }

          if (!titled) {
            pushText(window, {.kind = RowKind::header}, group.title);
            titled = true;
          }

          pushText(window, {.kind = RowKind::change, .directory = path.ends_with('/'), .item = static_cast<std::uint32_t>(index)}, below.view());

          // Its diff unfolds once: a file the index and the working tree both changed shows it
          // in the working tree's group. A filter lists the paths alone.
          const bool once = place != 0 || !isUnstaged(change);

          if (once && !path.ends_with('/') && window.filter.empty()) {
            pushUnfolded(window, state, whole.view(), 1);
          }
        }
      }
    }

    // The panes of the window's machine, of every workspace of it: an editor by the file it is
    // on, another pane by its directory.
    void buildPanes(Window& window, const Context& context) {
      const auto& roster = context.roster;

      window.loading = false;
      for (std::size_t index = 0; index < roster.panes.size(); ++index) {
        const auto& pane = roster.panes[index];
        if (pane.machine != window.machine) {
          continue;
        }

        const auto title = textOf(roster, pane.title);
        const auto cwd = textOf(roster, pane.cwd);
        const auto buffer = textOf(roster, pane.buffer);

        if (holdsFolded(title, window.filter.view()) || holdsFolded(cwd, window.filter.view())) {
          pushText(window, {.kind = RowKind::pane, .item = static_cast<std::uint32_t>(index)}, buffer.empty() ? cwd : buffer);
        }
      }

      if (window.rows.empty()) {
        pushText(window, {.kind = RowKind::note}, window.filter.empty() ? "this machine has no pane" : "no pane matches");
      }
    }

    // The worktrees of the repository the window's root is in, as git lists them: each a
    // directory to go to, found by its path or its branch.
    void buildWorktrees(Window& window, const State& state) {
      const auto& worktrees = state.worktrees;

      if (!state.lists_worktrees) {
        window.loading = false;
        pushText(window, {.kind = RowKind::note}, "the runtime of this machine lists no worktrees");
        return;
      }

      // What the cache holds is of another repository until the answer for this root arrives.
      window.loading = !worktrees.known || !worktrees.covers(window.root.view());
      if (window.loading) {
        return;
      }

      for (std::size_t index = 0; index < worktrees.items.size(); ++index) {
        const auto& checkout = worktrees.items[index];
        const auto path = worktrees.path(checkout);

        if (holdsFolded(path, window.filter.view()) || holdsFolded(worktrees.branch(checkout), window.filter.view())) {
          pushText(window, {.kind = RowKind::worktree, .directory = true, .item = static_cast<std::uint32_t>(index)}, path);
        }
      }

      if (window.rows.empty()) {
        pushText(window, {.kind = RowKind::note}, worktrees.items.empty() ? "not in a git repository" : "no worktree matches");
      } else if (worktrees.truncated) {
        pushText(window, {.kind = RowKind::note}, "git lists more worktrees than shown");
      }
    }

    // The files of the review of the worktree the window's root is in, flagged files then code
    // first, as the runtime orders them: each a file to open at its first hunk not viewed.
    void buildReview(Window& window, const State& state) {
      const auto& review = state.review;

      if (!state.reviews) {
        window.loading = false;
        pushText(window, {.kind = RowKind::note}, "the runtime of this machine reviews nothing; update telar there");
        return;
      }

      window.loading = !review.known || !review.covers(window.root.view());
      if (window.loading) {
        return;
      }

      // What last built or tested the worktree comes first, in the tone of its exit; the
      // presentation writes it, with how long ago it was.
      if (!review.files.empty()) {
        const auto exited = review.exit_code == 0 ? DiffTone::added : DiffTone::removed;

        pushText(window, {.kind = RowKind::note, .tone = review.ran ? exited : DiffTone::context, .item = evidence_note}, {});
      }

      const auto listed = window.rows.size();
      // Flagged files come first, under a title of their own.
      constexpr ds::Array<std::string_view, 5> titles{"Code", "Tests", "Docs", "Folded", "Flagged"};
      constexpr std::size_t flagged = 4;
      std::size_t titled = titles.size();

      for (std::size_t index = 0; index < review.files.size(); ++index) {
        const auto& file = review.files[index];
        const auto path = review.path(file);

        if (!holdsFolded(path, window.filter.view())) {
          continue;
        }

        if (const auto group = file.flags_size > 0 ? flagged : static_cast<std::size_t>(file.group); group != titled && group < titles.size()) {
          pushText(window, {.kind = RowKind::header}, titles[group]);
          titled = group;
        }

        pushText(window, {.kind = RowKind::review, .item = static_cast<std::uint32_t>(index)}, path);
      }

      if (window.rows.size() == listed) {
        const std::string_view unlisted = review.files.empty() ? "nothing to review: no changes" : "no file matches";

        pushText(window, {.kind = RowKind::note}, review.refused ? "not in a git repository" : unlisted);
      } else if (review.truncated) {
        pushText(window, {.kind = RowKind::note}, "the review lists more files than shown");
      }
    }

    // The first row `window` may show with the row `last` whole in its room: as far above it as
    // fits. It walks the rows of one page, however many the window has.
    std::size_t topFor(const Window& window, std::size_t last) noexcept {
      const auto end = below(window.rows[last]);
      auto top = last;

      while (top > 0 && end - window.rows[top - 1].offset <= window.room) {
        --top;
      }

      return top;
    }

    // The rows of `window` that fit whole in its room from the first it shows: one at least.
    std::uint16_t fitting(const Window& window) noexcept {
      const auto start = window.rows[window.top].offset;
      const auto most = std::min<std::size_t>(window.rows.size(), window.top + std::numeric_limits<std::uint16_t>::max());
      auto end = window.top + 1;

      while (end < most && below(window.rows[end]) - start <= window.room) {
        ++end;
      }

      return static_cast<std::uint16_t>(end - window.top);
    }

    // Moves what the window shows so that it holds the selection, whole, and ends where its
    // rows end when they fill it.
    void reveal(Window& window) noexcept {
      if (window.rows.empty()) {
        window.top = 0;
        window.page = static_cast<std::uint16_t>(std::clamp<std::uint32_t>(window.room / RowHeights::entry, 1, std::numeric_limits<std::uint16_t>::max()));
        return;
      }

      const auto last = window.rows.size() - 1;
      const auto cursor = std::min(window.cursor, last);
      const auto before = window.top;

      window.top = std::min(window.top, last);
      if (cursor < window.top) {
        window.top = cursor;
        // The heading of its group comes with the first row below it.
        while (window.top > 0 && window.rows[window.top - 1].kind == RowKind::header) {
          --window.top;
        }
      } else {
        // What the list says below its last entry comes with that entry.
        auto shown = cursor;

        while (shown < last && window.rows[shown + 1].kind == RowKind::note) {
          ++shown;
        }

        if (below(window.rows[shown]) - window.rows[window.top].offset > window.room) {
          window.top = std::min(topFor(window, shown), cursor);
        }
      }

      // Room left below the last row: what shows starts as far up as fills it.
      if (below(window.rows[last]) - window.rows[window.top].offset < window.room) {
        window.top = std::min(window.top, topFor(window, last));
      }

      // A selection that moves inside what shows leaves the rows that fit as they were.
      if (window.top != before || window.page == 0) {
        window.page = fitting(window);
      }
    }

    // Puts the selection on `index` and remembers its path.
    void choose(Window& window, const State& state, const Context& context, std::size_t index) {
      if (window.rows.empty()) {
        window.cursor = 0;
        window.top = 0;
        return;
      }

      window.cursor = std::min(index, window.rows.size() - 1);

      Text path{window.rows.memory()};

      pathOf(path, window, state, context, window.rows[window.cursor]);
      window.selected.assign(path.view());
      reveal(window);
    }

    // The selectable row nearest to `index`, looking forward first.
    std::size_t nearest(const Window& window, std::size_t index) noexcept {
      for (std::size_t row = index; row < window.rows.size(); ++row) {
        if (selectable(window.rows[row].kind)) {
          return row;
        }
      }

      for (std::size_t row = std::min(index, window.rows.size()); row-- > 0;) {
        if (selectable(window.rows[row].kind)) {
          return row;
        }
      }

      return 0;
    }

    // What a window shows of a machine the cache at hand does not answer for, or cannot yet:
    // true when it showed that and there is nothing to build.
    bool buildsNothing(Window& window, const State& state, const Context& context) {
      // The cache is another machine's: whoever drives the explorer builds the window next,
      // with its own.
      if (window.machine != context.host) {
        window.built = Window::unbuilt;
        window.loading = true;
        return true;
      }

      window.built = state.revision;
      window.previewed = state.previews;
      window.touched = state.touches.revision;
      window.reached = context.reach;
      if (context.reach != Reach::answers) {
        // What a machine that went away last listed of the root stays in view, to be read: the
        // head and the status line say it is not what the machine holds now.
        const auto* root = context.reach == Reach::away ? find(state, window.root.view()) : nullptr;
        if (root != nullptr && root->listed && !root->failed) {
          return false;
        }

        window.loading = false;
        pushText(window, {.kind = RowKind::note}, context.reach == Reach::away ? "this machine is not connected" : "the runtime of this machine does not answer for files");
        return true;
      }

      // `~` stands for the home its runtime says, once it says it.
      if (window.root.view().starts_with('~')) {
        if (context.home.empty() && !state.located) {
          window.loading = true;
          return true;
        }

        const Text below{window.root.memory(), window.root.view().substr(1)};

        window.root.assign(context.home.empty() ? std::string_view{"/"} : context.home);
        window.root.append(below.view() == "/" ? std::string_view{} : below.view());
      }

      return false;
    }

    // Where `]a` is headed takes the selection once its directory is listed.
    void arrive(Window& window, const State& state, const Context& context) {
      if (window.wanted.empty()) {
        return;
      }

      Text listed{window.rows.memory()};

      for (const auto& row : window.rows) {
        if (row.kind != RowKind::entry) {
          continue;
        }

        pathOf(listed, window, state, context, row);
        if (listed.view() == window.wanted.view()) {
          window.selected.assign(window.wanted.view());
          window.wanted.clear();
          return;
        }
      }
    }

    void listWindow(Window& window, const Pending& pending, const State& state, const Context& context);

    // Unfolds the directories the tree shows folded, while `zR` goes on and the window has
    // unfolded fewer than it does so; it ends when none is left, or at that many. True when one
    // unfolded, whose listing the rows then lack.
    bool unfoldShown(Window& window, const State& state, const Context& context) {
      if (!window.unfolding || window.lens != Lens::tree || window.loading) {
        return false;
      }

      Text path{window.rows.memory()};
      bool unfolded = false;
      bool waits = false;

      for (std::size_t index = 0; index < window.rows.size(); ++index) {
        const auto row = window.rows[index];
        if (row.kind != RowKind::entry || !row.directory || std::cmp_greater_equal(row.depth + 1, ViewLimits::depth)) {
          continue;
        }

        pathOf(path, window, state, context, row);
        if (row.expanded) {
          // One unfolded whose listing is on its way may hold more to unfold.
          const auto* listed = find(state, path.view());

          waits = waits || listed == nullptr || !listed->listed;
          continue;
        }

        if (window.expanded.size() >= ViewLimits::unfolded) {
          window.unfolding = false;
          return unfolded;
        }

        add(window.expanded, path.view());
        unfolded = true;
      }

      window.unfolding = unfolded || waits;
      return unfolded;
    }

    // Builds the rows of a window, and again while `zR` unfolds what the listing just showed.
    void buildWindow(Window& window, const Pending& pending, const State& state, const Context& context) {
      listWindow(window, pending, state, context);
      while (unfoldShown(window, state, context)) {
        listWindow(window, pending, state, context);
      }
    }

    void listWindow(Window& window, const Pending& pending, const State& state, const Context& context) {
      const auto before = window.cursor;

      window.rows.clear();
      // The rows that fit are counted again once the new ones are laid.
      window.page = 0;
      window.text.clear();
      window.picked.clear();
      window.bytes = 0;
      window.hidden_entries = 0;
      window.ignored_entries = 0;
      window.matching = false;
      window.changes = window.machine == context.host ? changesBelow(window, state) : window.changes;
      if (buildsNothing(window, state, context)) {
        window.cursor = 0;
        window.top = 0;
        return;
      }

      switch (window.lens) {
      case Lens::tree:
        // A runtime that searches paths answers the filter; with one that does not, the filter
        // narrows what the window lists.
        if (state.finds && !queryOf(window).empty()) {
          buildMatches(window, state);
        } else {
          buildTree(window, pending, state);
        }

        break;
      case Lens::changes:
        buildChanges(window, state);
        break;
      case Lens::touched:
        buildTouched(window, state);
        break;
      case Lens::panes:
        buildPanes(window, context);
        break;
      case Lens::worktrees:
        buildWorktrees(window, state);
        break;
      case Lens::review:
        buildReview(window, state);
        break;
      }

      arrive(window, state, context);

      // The selection stays on its path; where the path is gone, near where it was.
      Text path{window.rows.memory()};
      std::size_t found = window.rows.size();

      if (!window.selected.empty()) {
        for (std::size_t index = 0; index < window.rows.size() && found == window.rows.size(); ++index) {
          if (selectable(window.rows[index].kind)) {
            pathOf(path, window, state, context, window.rows[index]);
            found = path.view() == window.selected.view() ? index : found;
          }
        }
      }

      if (found != window.rows.size()) {
        window.cursor = found;
      } else if (!window.loading) {
        // What a filter found is ranked: the best of it takes the selection.
        choose(window, state, context, nearest(window, window.matching ? 0 : before));
      }

      if (window.anchor && *window.anchor >= window.rows.size()) {
        window.anchor = ds::none;
      }

      reveal(window);
    }

    void rebuildCurrent(View& view, const State& state, const Context& context) {
      buildWindow(windowAt(view.windows, view.current), {.edits = view.edits, .transfers = view.transfers, .keymap = view.keymap}, state, context);
      ++view.revision;
    }

    // Keeps the changes as they are, for `u` to bring back. It takes the two fields it works on,
    // so the window a command reads stays borrowed across it.
    void remember(tbc::mut_a<ds::Vec<Edits, Memory>> history, const Edits& edits, tbc::mut_a<Memory> memory) {
      Edits kept{memory};

      for (const auto& edit : edits) {
        kept.push(edit.clone(memory));
      }

      history.push(std::move(kept));
      if (history.size() > ViewLimits::history) {
        static_cast<void>(history.remove(0));
      }
    }

    // A change more among `edits`, numbered with `next`.
    tbc::mut_a<Edit> addEdit(tbc::mut_a<Edits> edits, std::uint32_t& next, EditKind kind, std::uint64_t machine, std::string_view path) {
      auto& edit = edits.push(Edit{edits.memory()});

      edit.id = next++;
      edit.kind = kind;
      edit.machine = machine;
      edit.path.assign(path);
      return edit;
    }

    // What the listing says of the row's file, for the runtime to know it by. A row no listing
    // holds has none: the runtime is asked what the file is before the plan shows.
    void know(Edit& edit, const State& state, const Row& row) noexcept {
      if (row.kind == RowKind::entry && row.holder < state.directories.size() && row.entry < state.directories[row.holder]->entries.size()) {
        const auto& entry = state.directories[row.holder]->entries[row.entry];

        edit.identity = entry.identity;
        edit.size = entry.size;
      } else {
        edit.unidentified = true;
      }
    }

    // The path whose file a change needs known: what a paste brings, or what it changes.
    constexpr std::string_view subjectOf(const Edit& edit) noexcept {
      return edit.kind == EditKind::paste ? edit.source.view() : edit.path.view();
    }

    // The machine whose runtime knows the file a change names: where a paste comes from, or
    // where the change is made.
    constexpr std::uint64_t subjectMachine(const Edit& edit) noexcept {
      return edit.kind == EditKind::paste ? edit.source_machine : edit.machine;
    }

    // Gives each change on a file of `machine` that waits for it what its runtime said the file
    // is. A path the runtime could not read stays without: the runtime says it is missing when
    // the plan is applied. Returns how many of that machine still wait.
    std::size_t identify(Edits& edits, const State& state, std::uint64_t machine) noexcept {
      std::size_t waiting = 0;

      for (auto& edit : edits.viewMut()) {
        if (!edit.unidentified || subjectMachine(edit) != machine) {
          continue;
        }

        const auto* inspection = inspected(state, subjectOf(edit));
        if (inspection == nullptr) {
          ++waiting;
          continue;
        }

        edit.unidentified = false;
        if (!inspection->path.empty()) {
          edit.identity = inspection->identity;
          edit.size = inspection->size;
          // What was dragged in from outside is known as a directory only now.
          edit.directory = edit.kind == EditKind::paste ? inspection->kind == FileKind::directory : edit.directory;
          edit.link = edit.kind == EditKind::paste && inspection->kind == FileKind::link;
        }
      }

      return waiting;
    }

    // The directory a new entry or a paste goes in: the selected one when it is unfolded, else the
    // one the selection is in.
    void targetDirectory(Text& directory, const Window& window, const State& state, const Context& context) {
      if (window.rows.empty() || window.lens != Lens::tree) {
        directory.assign(window.root.view());
        return;
      }

      const auto& row = window.rows[window.cursor];

      pathOf(directory, window, state, context, row);
      if (directory.empty()) {
        directory.assign(window.root.view());
      } else if (!row.directory || (row.kind == RowKind::entry && !row.expanded) || (row.kind != RowKind::entry && row.kind != RowKind::match)) {
        // A directory the filter found takes what is put on it, as an unfolded one does.
        const Text parent{window.root.memory(), parentOf(directory.view())};

        directory.assign(parent.view());
      }
    }

    void pushJump(View& view) {
      const auto& window = windowAt(view.windows, view.current);

      view.jumps.truncate(std::min(view.jumps.size(), view.jump));

      auto& place = view.jumps.push(Place{view.memory});

      place.machine = window.machine;
      place.root.assign(window.root.view());
      place.selected.assign(window.selected.view());
      if (view.jumps.size() > ViewLimits::jumps) {
        static_cast<void>(view.jumps.remove(0));
      }

      view.jump = view.jumps.size();
      ++view.places;
    }

    // Where a window goes: the directory it roots itself at, what it selects there, and whether
    // the place it leaves is one to jump back to.
    struct Target {
      std::string_view root;
      std::string_view selected;
      bool jump = true;
    };

    // Roots the current window at the target.
    void go(View& view, const Target& target) {
      auto& window = windowAt(view.windows, view.current);
      const Text root{view.memory, target.root};
      const Text chosen{view.memory, target.selected};

      if (target.jump) {
        pushJump(view);
      }

      window.root.assign(root.view());
      window.selected.assign(chosen.view());
      // Where the selection was headed under the root it leaves is nowhere under this one.
      window.wanted.clear();
      window.follow = false;
      window.filter.clear();
      window.anchor = ds::none;
      window.lens = Lens::tree;
      window.cursor = 0;
      window.unfolding = false;
    }

    // `path` as the window means it: `~`, a path from the root, or an absolute one, with `.` and
    // `..` resolved.
    void resolve(Text& resolved, std::string_view argument, const Window& window, const Context& context) {
      Text joined{resolved.memory()};

      if (argument == "~" || argument.starts_with("~/")) {
        // A home the machine has not said yet is found when the window is built.
        if (context.home.empty()) {
          resolved.assign(argument);
          return;
        }

        joined.assign(context.home);
        joined.append(argument.substr(1));
      } else if (argument.starts_with('/')) {
        joined.assign(argument);
      } else {
        join(joined, {.directory = window.root.view(), .name = argument});
      }

      resolved.clear();
      for (auto rest = joined.view(); !rest.empty();) {
        const auto end = rest.find('/');
        const auto component = rest.substr(0, end);

        rest.remove_prefix(end == std::string_view::npos ? rest.size() : end + 1);
        if (component == "..") {
          const auto slash = resolved.view().find_last_of('/');

          resolved.truncate(slash == std::string_view::npos ? 0 : slash);
        } else if (!component.empty() && component != ".") {
          resolved.push('/');
          resolved.append(component);
        }
      }

      if (resolved.empty()) {
        resolved.assign("/");
      }
    }

    // How the window reaches the machine `id`; away for one it does not keep.
    constexpr Reach reachOf(const Context& context, std::uint64_t id) noexcept {
      if (id == context.host) {
        return context.reach;
      }

      for (const auto& machine : context.machines) {
        if (machine.id == id) {
          return machine.reach;
        }
      }

      return Reach::away;
    }

    // Whether the panes are of another machine than the one the window lists, where nothing of
    // them applies; says so.
    bool apart(View& view, const Context& context) {
      if (windowAt(view.windows, view.current).machine == context.shown) {
        return false;
      }

      report(view, Tone::error, "This window lists {} and the panes are of {}: go there with gm", context.machine, labelOf(context, context.shown));
      return true;
    }

    // What the window keeps of the machine a use case is on.
    tbc::val_a<const MachineFact*> hostOf(tbc::ref_a<Context> context) noexcept {
      const auto found = std::ranges::find(context.machines, context.host, &MachineFact::id);

      return found == context.machines.end() ? nullptr : std::to_address(found);
    }

    // The root of the workspace a window on another machine than the panes' acts in: the one
    // the tab that machine has in view is of. Empty where it has none.
    std::string_view workspaceThere(const Context& context) noexcept {
      const auto* host = hostOf(context);

      return host == nullptr || !host->workspace.starts_with('/') ? std::string_view{} : host->workspace;
    }

    // A window goes to another machine: what it had unfolded stays with the one it leaves, and
    // what a window had unfolded on the one it goes to returns.
    void changeMachine(ds::Vec<Folds, Memory>& folds, Window& window, std::uint64_t machine) {
      if (window.machine == machine) {
        return;
      }

      auto kept = folds.size();

      for (std::size_t index = 0; index < folds.size(); ++index) {
        kept = folds[index].machine == window.machine ? index : kept;
      }

      if (kept == folds.size()) {
        folds.push(Folds{folds.memory()}).machine = window.machine;
      }

      // They are few, and a window changes machine seldom: each path is written again.
      folds.atMut(kept).expanded.clear();
      for (const auto& path : window.expanded) {
        add(folds.atMut(kept).expanded, path.view());
      }

      window.expanded.clear();
      for (const auto& known : folds) {
        for (std::size_t index = 0; known.machine == machine && index < known.expanded.size(); ++index) {
          add(window.expanded, known.expanded[index].view());
        }
      }

      window.machine = machine;
      window.diffs.clear();
    }

    // Where the window that takes the keys last was on `machine`, if it was there.
    tbc::val_a<Place*> visitedOn(tbc::mut_a<ds::Vec<Place, Memory>> visited, std::uint64_t machine) noexcept {
      for (auto& place : visited.viewMut()) {
        if (place.machine == machine) {
          return &place;
        }
      }

      return nullptr;
    }

    // Takes the window that has the keys to another machine: to `path` there, or with none to
    // where it last was on it, or to its home. Its rows are built by whoever holds that
    // machine's cache: the one at hand is of the machine it leaves.
    void toMachine(View& view, std::uint64_t machine, std::string_view path) {
      Text root{view.memory, path};
      Text selected{view.memory};

      pushJump(view);
      {
        const auto& leaving = windowAt(view.windows, view.current);
        auto* known = visitedOn(view.visited, leaving.machine);
        if (known == nullptr) {
          known = &view.visited.push(Place{view.memory});
        }

        known->machine = leaving.machine;
        known->root.assign(leaving.root.view());
        known->selected.assign(leaving.selected.view());
      }

      if (root.empty()) {
        if (const auto* back = visitedOn(view.visited, machine)) {
          root.assign(back->root.view());
          selected.assign(back->selected.view());
        } else {
          root.assign("~");
        }
      } else if (!root.view().starts_with('/') && !root.view().starts_with('~')) {
        // A path that starts nowhere starts at the home, as a shell's would there.
        root.insert(0, "~/");
      }

      go(view, {.root = root.view(), .selected = selected.view(), .jump = false});

      auto& window = windowAt(view.windows, view.current);

      changeMachine(view.folds, window, machine);
      window.rows.clear();
      // The rows that fit are counted again once the new ones are laid.
      window.page = 0;
      window.text.clear();
      window.picked.clear();
      window.built = Window::unbuilt;
      window.loading = true;
      window.top = 0;
      ++view.revision;
    }

    // `gm`: the next machine whose runtime answers for files, around.
    void nextMachine(View& view, const Context& context) {
      const auto here = windowAt(view.windows, view.current).machine;
      const auto count = context.machines.size();
      std::size_t start = 0;

      for (std::size_t index = 0; index < count; ++index) {
        start = context.machines[index].id == here ? index : start;
      }

      for (std::size_t step = 1; step < count; ++step) {
        const auto& next = context.machines[(start + step) % count];
        if (next.reach == Reach::answers) {
          toMachine(view, next.id, {});
          report(view, Tone::info, "{} · {}", next.label, next.local ? "local" : "remote");
          return;
        }
      }

      say(view, "No other machine answers for files", Tone::error);
    }

    // The machine a path names before a colon, as `box:~/logs` does; none when what stands
    // there is no machine's label.
    tbc::val_a<const MachineFact*> machineNamed(tbc::ref_a<Context> context, std::string_view label) noexcept {
      for (const auto& machine : context.machines) {
        if (machine.label == label && !label.empty()) {
          return &machine;
        }
      }

      return nullptr;
    }

    // `:machine`: takes the window to the machine named, or with no name to the next one, as
    // `gm` does. A name that is no machine's is answered with the ones there are.
    void machineCommand(View& view, const Context& context, std::string_view label) {
      if (label.empty()) {
        nextMachine(view, context);
        return;
      }

      // A label may be given with its colon, as a path's start is.
      const auto* named = machineNamed(context, label.ends_with(':') ? label.substr(0, label.size() - 1) : label);
      if (named == nullptr) {
        Text listed{view.memory};

        for (const auto& machine : context.machines) {
          ds::formatTo(listed, "{}{}{}{}", listed.empty() ? "" : " · ", machine.label, machine.id == windowAt(view.windows, view.current).machine ? " (here)" : "", machine.reach == Reach::answers ? "" : " (away)");
        }

        report(view, Tone::error, "No machine is called {}: {}", label, listed.view());
      } else if (named->id != windowAt(view.windows, view.current).machine) {
        toMachine(view, named->id, {});
      }
    }

    // The paths of the rows a command acts on, into `view.paths`; the files alone when `files`.
    void gather(View& view, const State& state, const Context& context, bool files) {
      const auto& window = windowAt(view.windows, view.current);
      const auto rows = range(view, window);

      view.paths.clear();
      for (std::size_t index = rows.first; index <= rows.last && index < window.rows.size(); ++index) {
        const auto& row = window.rows[index];
        if (!chosen(view, window, index) || row.kind == RowKind::added || (files && row.directory)) {
          continue;
        }

        Text path{view.memory};

        pathOf(path, window, state, context, row);
        if (!path.empty()) {
          view.paths.push(std::move(path));
        }
      }
    }

    void leaveVisual(View& view) noexcept {
      if (view.mode == Mode::visual) {
        view.mode = Mode::normal;
      }

      windowAt(view.windows, view.current).anchor = ds::none;
      windowAt(view.windows, view.current).picked.clear();
    }

    // The paths gathered, as a person would type them at the pane, each with `prefix` before it.
    void typeFor(View& view, const Context& context, const PaneFact& pane, std::string_view prefix) {
      view.text.clear();
      for (const auto& path : view.paths) {
        view.text.append(prefix);
        appendTyped(view.text, path.view(), {.cwd = pane.cwd, .home = context.home, .shell = prefix.empty()});
        view.text.push(' ');
      }
    }

  }

  Edit::Edit(Memory& memory)
      : path(memory),
        name(memory),
        source(memory) {}

  tbc::val_a<Edit> Edit::clone(tbc::mut_a<Memory> memory) const {
    Edit copy{memory};

    copy.id = id;
    copy.kind = kind;
    copy.paste = paste;
    copy.directory = directory;
    copy.machine = machine;
    copy.path.assign(path.view());
    copy.name.assign(name.view());
    copy.source.assign(source.view());
    copy.source_machine = source_machine;
    copy.identity = identity;
    copy.size = size;
    copy.link = link;
    copy.unidentified = unidentified;
    return copy;
  }

  Yanked::Yanked(Memory& memory)
      : path(memory) {}

  PlanStep::PlanStep(Memory& memory)
      : source(memory),
        target(memory) {}

  Place::Place(Memory& memory)
      : root(memory),
        selected(memory),
        away(memory) {}

  Window::Window(Memory& memory)
      : root(memory),
        filter(memory),
        expanded(memory),
        diffs(memory),
        rows(memory),
        text(memory),
        selected(memory),
        wanted(memory),
        picked(memory),
        followed_cwd(memory),
        back_root(memory),
        back_selected(memory) {}

  Folds::Folds(Memory& memory)
      : expanded(memory) {}

  View::View(Memory& made_in)
      : memory(made_in),
        windows(memory),
        edits(memory),
        history(memory),
        yanked(memory),
        dragged(memory),
        left(memory),
        marks(memory),
        jumps(memory),
        draft(memory),
        prefill(memory),
        completion(memory),
        completing(memory),
        completing_in(memory),
        plan(memory),
        text(memory),
        paths(memory),
        awaited(memory),
        wrote(memory),
        seen(memory),
        visited(memory),
        folds(memory),
        transfers(memory),
        begun(memory),
        bringing(memory) {}

  DiffTone toneOf(std::string_view line) noexcept {
    if (line.starts_with("@@")) {
      return DiffTone::hunk;
    }

    if (line.starts_with('+')) {
      return DiffTone::added;
    }

    return line.starts_with('-') ? DiffTone::removed : DiffTone::context;
  }

  const Window& window(const View& view) noexcept {
    return *view.windows[view.current];
  }

  tbc::val_a<const Edit*> editOn(tbc::ref_a<View> view, EditKind kind, std::uint64_t machine, std::string_view path) noexcept {
    for (const auto& edit : view.edits) {
      if (edit.kind == kind && edit.machine == machine && edit.path.view() == path) {
        return &edit;
      }
    }

    return nullptr;
  }

  tbc::val_a<const Edit*> editOf(tbc::ref_a<View> view, const Row& row) noexcept {
    if (row.kind != RowKind::added) {
      return nullptr;
    }

    for (const auto& edit : view.edits) {
      if (edit.id == row.item) {
        return &edit;
      }
    }

    return nullptr;
  }

  bool selecting(const View& view) noexcept {
    return view.mode == Mode::visual || (view.mode == Mode::menu && view.menu.over == Mode::visual);
  }

  Range range(const View& view, const Window& window) noexcept {
    if (selecting(view) && window.anchor && &window == &explorer::window(view)) {
      return {.first = std::min(*window.anchor, window.cursor), .last = std::max(*window.anchor, window.cursor), .visual = true};
    }

    if (!window.picked.empty()) {
      const auto [first, last] = std::ranges::minmax(window.picked.view());

      return {.first = first, .last = last};
    }

    return {.first = window.cursor, .last = std::min(window.cursor + window.reach, std::max<std::size_t>(window.rows.size(), 1)) - 1};
  }

  bool chosen(const View& view, const Window& window, std::size_t row) noexcept {
    const auto rows = range(view, window);
    if (row < rows.first || row > rows.last || row >= window.rows.size() || !selectable(window.rows[row].kind)) {
      return false;
    }

    return rows.visual || window.picked.empty() || std::ranges::contains(window.picked, static_cast<std::uint32_t>(row));
  }

  tbc::val_a<std::string_view> queryOf(tbc::ref_a<Window> window) noexcept {
    auto text = window.filter.view();

    while (text.starts_with(' ')) {
      text.remove_prefix(1);
    }

    while (text.ends_with(' ')) {
      text.remove_suffix(1);
    }

    return runtime::utf8Prefix(text, ViewLimits::query_bytes);
  }

  tbc::val_a<std::string_view> nameOf(tbc::ref_a<Window> window, tbc::ref_a<State> state, const Row& row) noexcept {
    if (row.kind == RowKind::entry) {
      if (row.holder >= state.directories.size() || row.entry >= state.directories[row.holder]->entries.size()) {
        return {};
      }

      const auto& directory = *state.directories[row.holder];

      return directory.name(directory.entries[row.entry]);
    }

    const auto text = window.text.view().subspan(row.text, row.text_size);

    return {text.data(), text.size()};
  }

  void pathOf(ds::String<Memory>& path, const Window& window, const State& state, const Context& context, const Row& row) {
    path.clear();
    switch (row.kind) {
    case RowKind::entry:
      if (row.holder < state.directories.size()) {
        join(path, {.directory = state.directories[row.holder]->path.view(), .name = nameOf(window, state, row)});
      }

      break;
    case RowKind::change: {
      auto relative = nameOf(window, state, row);

      if (relative.ends_with('/')) {
        relative.remove_suffix(1);
      }

      // A changed path is listed by its path from the window's root.
      join(path, {.directory = window.root.view(), .name = relative});
      break;
    }
    case RowKind::match:
      // A match is a path from the root its window searched below.
      join(path, {.directory = window.root.view(), .name = nameOf(window, state, row)});
      break;
    case RowKind::pane:
      // The file an editor is on, or the directory another pane is in.
      if (row.item < context.roster.panes.size()) {
        const auto& pane = context.roster.panes[row.item];
        const auto buffer = textOf(context.roster, pane.buffer);

        path.assign(buffer.empty() ? textOf(context.roster, pane.cwd) : buffer);
      }

      break;
    case RowKind::worktree:
      if (row.item < state.worktrees.items.size()) {
        path.assign(state.worktrees.path(state.worktrees.items[row.item]));
      }

      break;
    case RowKind::review:
      if (row.item < state.review.files.size()) {
        join(path, {.directory = state.review.root.view(), .name = state.review.path(state.review.files[row.item])});
      }

      break;
    case RowKind::added:
    case RowKind::header:
    case RowKind::note:
    case RowKind::diff:
      break;
    }
  }

  namespace {

    // Moves the selection `delta` selectable rows, stopping at the ends.
    void moveBy(Window& window, const State& state, const Context& context, std::int64_t delta) {
      if (window.rows.empty()) {
        return;
      }

      auto index = window.cursor;
      const std::int64_t step = delta < 0 ? -1 : 1;

      for (auto left = delta < 0 ? -delta : delta; left > 0;) {
        const auto next = static_cast<std::int64_t>(index) + step;
        if (next < 0 || std::cmp_greater_equal(next, window.rows.size())) {
          break;
        }

        index = static_cast<std::size_t>(next);
        if (selectable(window.rows[index].kind)) {
          choose(window, state, context, index);
          --left;
        }
      }
    }

    // Moves the selection `delta` selectable rows and goes on from the other end past the last
    // or the first, as `n` and `N` go around the matches of a search.
    void moveAround(Window& window, const State& state, const Context& context, std::int64_t delta) {
      const auto count = static_cast<std::int64_t>(window.rows.size());
      const std::int64_t step = delta < 0 ? -1 : 1;
      auto index = static_cast<std::int64_t>(window.cursor);

      if (count <= 0) {
        return;
      }

      // Each row is looked at once at most for each step, so a list with nothing to select ends.
      for (auto left = delta < 0 ? -delta : delta; left > 0; --left) {
        for (std::int64_t seen = 0; seen < count; ++seen) {
          index = (index + step + count) % count;
          if (selectable(window.rows[static_cast<std::size_t>(index)].kind)) {
            break;
          }
        }
      }

      if (selectable(window.rows[static_cast<std::size_t>(index)].kind)) {
        choose(window, state, context, static_cast<std::size_t>(index));
      }
    }

    // The `number`th selectable row, from one; the last one for a number past it.
    void goToNumber(Window& window, const State& state, const Context& context, std::uint32_t number) {
      std::size_t last = window.rows.size();
      std::uint32_t seen = 0;

      for (std::size_t index = 0; index < window.rows.size(); ++index) {
        if (!selectable(window.rows[index].kind)) {
          continue;
        }

        last = index;
        if (++seen == number) {
          break;
        }
      }

      if (last != window.rows.size()) {
        choose(window, state, context, last);
      }
    }

    // The row of the directory that holds the selected one.
    ds::Option<std::size_t> parentRow(const Window& window) noexcept {
      if (window.rows.empty()) {
        return ds::none;
      }

      const auto depth = window.rows[window.cursor].depth;

      for (std::size_t index = window.cursor; index-- > 0;) {
        const auto& row = window.rows[index];
        if (row.kind == RowKind::entry && row.directory && row.depth < depth) {
          return index;
        }
      }

      return ds::none;
    }

    void setExpanded(View& view, const State& state, const Context& context, std::size_t index, bool expanded) {
      auto& window = windowAt(view.windows, view.current);
      if (index >= window.rows.size() || window.rows[index].kind != RowKind::entry || !window.rows[index].directory) {
        return;
      }

      Text path{view.memory};

      pathOf(path, window, state, context, window.rows[index]);
      if (expanded) {
        add(window.expanded, path.view());
      } else {
        // What is below it folds with it, and `zR` unfolds no more.
        window.unfolding = false;
        window.expanded.retain([&](const Text& kept) {
          return !within(kept.view(), path.view());
        });
      }

      rebuildCurrent(view, state, context);
    }

    // Whether the name `left` lists before `right`: without regard to case, then as written.
    constexpr bool nameBefore(std::string_view left, std::string_view right) noexcept {
      const auto folded = std::lexicographical_compare_three_way(left.begin(), left.end(), right.begin(), right.end(), [](char one, char other) {
        return lowered(one) <=> lowered(other);
      });

      return folded != 0 ? folded < 0 : left < right;
    }

    // Whether `left` lists before `right` in a tree: at the first name they differ in, a directory
    // before a file, then by name without regard to case.
    constexpr bool treeBefore(std::string_view left, std::string_view right) noexcept {
      while (!left.empty() && !right.empty()) {
        const auto left_end = std::min(left.find('/'), left.size());
        const auto right_end = std::min(right.find('/'), right.size());
        const std::string_view left_name{left.data(), left_end};
        const std::string_view right_name{right.data(), right_end};
        const bool left_directory = left_end < left.size();
        const bool right_directory = right_end < right.size();

        if (left_name != right_name) {
          if (left_directory != right_directory) {
            return left_directory;
          }

          return nameBefore(left_name, right_name);
        }

        left.remove_prefix(std::min(left.size(), left_end + 1));
        right.remove_prefix(std::min(right.size(), right_end + 1));
      }

      return left.empty() && !right.empty();
    }

    // The path a window is headed for among several: the nearest past where it is, in the
    // tree's order, and the one to go around to when none is past it.
    struct Heading {
      std::string_view from;
      int direction = 1;
      std::string_view next;
      std::string_view wrapped;
    };

    // Whether the tree of `window` lists `path`, a path below its root: nothing on the way to it
    // is a dotfile the window hides.
    bool listsBelow(const Window& window, std::string_view path) noexcept {
      const auto root = window.root.view();
      auto below = path;

      below.remove_prefix(std::min(path.size(), root == "/" ? 1 : root.size() + 1));
      while (!window.hidden && !below.empty()) {
        if (below.starts_with('.')) {
          return false;
        }

        const auto slash = below.find('/');

        below.remove_prefix(slash == std::string_view::npos ? below.size() : slash + 1);
      }

      return true;
    }

    // Takes `path` for where the window is headed when it is nearer that way than what it has.
    void consider(tbc::mut_a<Heading> heading, tbc::val_a<std::string_view> path) noexcept {
      const bool forward = heading.direction > 0;
      const bool past = forward ? treeBefore(heading.from, path) : treeBefore(path, heading.from);
      const auto nearer = [&](std::string_view held) {
        return held.empty() || (forward ? treeBefore(path, held) : treeBefore(held, path));
      };

      if (past && nearer(heading.next)) {
        heading.next = path;
      }

      if (nearer(heading.wrapped)) {
        heading.wrapped = path;
      }
    }

    // The selection goes to `target`, a path below the root, in the tree: the directories that
    // lead to it unfold, and it is selected once the one that holds it is listed.
    void head(View& view, const State& state, const Context& context, std::string_view target) {
      auto& window = windowAt(view.windows, view.current);
      const Text path{view.memory, target};
      const auto root = window.root.view();

      window.lens = Lens::tree;
      window.filter.clear();
      window.anchor = ds::none;
      for (auto slash = path.view().find('/', root == "/" ? 1 : root.size() + 1); slash != std::string_view::npos; slash = path.view().find('/', slash + 1)) {
        add(window.expanded, path.view().substr(0, slash));
      }

      window.selected.assign(path.view());
      window.wanted.assign(path.view());
      rebuildCurrent(view, state, context);
    }

    // `]c`, `[c`: the next or the previous path git says something of below the root, in the
    // tree's order, with the directories that lead to it unfolded as their listings come.
    void nextChange(View& view, const State& state, const Context& context, int direction) {
      const auto& window = windowAt(view.windows, view.current);
      const auto& repository = state.repository;
      const auto root = window.root.view();
      Heading heading{.from = window.wanted.empty() ? window.selected.view() : window.wanted.view(), .direction = direction};
      // The changes are paths from the repository's top: each is read below it, in a text that
      // outlives the one before it.
      ds::Vec<Text, Memory> paths{view.memory};

      for (const auto& change : repository.changes) {
        if (change.staged == FileState::ignored || change.unstaged == FileState::ignored) {
          continue;
        }

        auto relative = repository.path(change);
        if (relative.ends_with('/')) {
          relative.remove_suffix(1);
        }

        Text path{view.memory};

        join(path, {.directory = repository.root.view(), .name = relative});
        if (path.view() != root && within(path.view(), root) && listsBelow(window, path.view())) {
          paths.push(std::move(path));
        }
      }

      for (const auto& path : paths) {
        consider(heading, path.view());
      }

      const auto target = heading.next.empty() ? heading.wrapped : heading.next;
      if (target.empty()) {
        say(view, repository.known ? "Nothing changed below this directory" : "Asking git what changed: try again", Tone::error);
        return;
      }

      head(view, state, context, target);
    }

    // `]a`, `[a`: the next or the previous file an agent touched below the root, in the tree's
    // order, with the directories that lead to it unfolded as their listings come.
    void nextTouch(View& view, const State& state, const Context& context, int direction) {
      const auto& window = windowAt(view.windows, view.current);
      const auto& touches = state.touches;
      const auto root = window.root.view();
      Heading heading{.from = window.wanted.empty() ? window.selected.view() : window.wanted.view(), .direction = direction};

      for (const auto& touch : touches.items) {
        const auto path = touches.path(touch);
        if (touch.actor == TouchActor::agent && path != root && within(path, root)) {
          consider(heading, path);
        }
      }

      const auto target = heading.next.empty() ? heading.wrapped : heading.next;
      if (target.empty()) {
        say(view, touches.known ? "No agent touched a file below this directory lately" : "Asking who touched what: try again", Tone::error);
        return;
      }

      head(view, state, context, target);
    }

    void setLens(View& view, const State& state, const Context& context, Lens lens) {
      auto& window = windowAt(view.windows, view.current);

      window.lens = lens;
      window.filter.clear();
      window.anchor = ds::none;
      window.cursor = 0;
      window.selected.clear();
      rebuildCurrent(view, state, context);
    }

    // What a window that follows a pane selects: the file an editor is on, else the directory
    // the pane is in.
    constexpr std::string_view followedOf(const PaneFact* pane) noexcept {
      if (pane == nullptr) {
        return {};
      }

      return pane->kind == PaneKind::editor && pane->buffer.starts_with('/') ? pane->buffer : pane->cwd;
    }

    // Every directory from the window's root down to `target`, which is below it, is unfolded,
    // and `target` is chosen once the directory that holds it is listed, which may be later.
    void unfoldTo(Window& window, std::string_view target) {
      const auto root = window.root.view();

      for (auto slash = target.find('/', root == "/" ? 1 : root.size() + 1); slash != std::string_view::npos; slash = target.find('/', slash + 1)) {
        add(window.expanded, target.substr(0, slash));
      }

      window.selected.assign(target);
      window.wanted.assign(target);
    }

    // A window that follows the focused pane goes where its scope says, with the pane's
    // directory unfolded and chosen; with an editor, the file it is on chosen in its directory.
    void followPane(Window& window, const Context& context) {
      const auto* pane = focusedPane(context);
      const auto cwd = pane == nullptr ? std::string_view{} : pane->cwd;
      const auto target = followedOf(pane);
      auto root = cwd;

      if (window.scope != Scope::pane) {
        root = window.scope == Scope::machine ? context.home : context.workspace;
      }

      window.followed = context.focused;
      window.followed_cwd.assign(target);

      if (!root.starts_with('/')) {
        root = cwd.starts_with('/') ? cwd : context.home;
      }

      if (!root.starts_with('/')) {
        root = "/";
      }

      window.root.assign(root);
      window.lens = window.lens == Lens::panes ? Lens::panes : window.lens;
      if (!target.starts_with('/') || !within(target, root) || target == root) {
        return;
      }

      // The pane's own directory is unfolded too: what the pane is in shows below its row. An
      // editor's file has nothing to unfold.
      if (pane != nullptr && pane->kind != PaneKind::editor) {
        add(window.expanded, cwd);
      }

      unfoldTo(window, target);
    }

    // The rows a command acts on in the current window, as what `p` or a drop puts elsewhere.
    void take(ds::Vec<Yanked, Memory>& taken, const View& view, const State& state, const Context& context) {
      const auto& window = explorer::window(view);
      const auto rows = range(view, window);

      for (std::size_t index = rows.first; index <= rows.last && index < window.rows.size(); ++index) {
        const auto& row = window.rows[index];
        if (!chosen(view, window, index) || !namesPath(row.kind)) {
          continue;
        }

        auto& kept = taken.push(Yanked{taken.memory()});

        kept.machine = window.machine;
        kept.directory = row.directory;
        pathOf(kept.path, window, state, context, row);
        if (row.kind == RowKind::entry && row.holder < state.directories.size()) {
          const auto& entry = state.directories[row.holder]->entries[row.entry];

          kept.identity = entry.identity;
          kept.size = entry.size;
          kept.link = entry.kind == FileKind::link;
        }
      }
    }

    void yank(View& view, const State& state, const Context& context, PasteKind kind) {
      ds::Vec<Yanked, Memory> taken{view.memory};

      take(taken, view, state, context);
      view.yanked = std::move(taken);
      view.yank = kind;
    }

    // `dd`: the rows leave the listing. A row a change added is that change undone; any other is
    // removed when the plan is written, unless a `p` moves it somewhere first.
    void cut(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);
      const auto rows = range(view, window);
      std::size_t count = 0;

      remember(view.history, view.edits, view.memory);
      yank(view, state, context, PasteKind::move);
      for (std::size_t index = rows.first; index <= rows.last && index < window.rows.size(); ++index) {
        const auto& row = window.rows[index];

        if (!chosen(view, window, index)) {
          continue;
        }

        if (row.kind == RowKind::added) {
          const auto id = row.item;

          view.edits.retain([&](const Edit& edit) {
            return edit.id != id;
          });

          ++count;
          continue;
        }

        Text path{view.memory};

        pathOf(path, window, state, context, row);
        // A pane, or a worktree, which `git worktree remove` takes away and not a plan.
        if (path.empty() || row.kind == RowKind::pane || row.kind == RowKind::worktree) {
          continue;
        }

        // A rename or a restore of what goes away is moot.
        view.edits.retain([&](const Edit& edit) {
          return (edit.kind != EditKind::rename && edit.kind != EditKind::restore) || edit.machine != window.machine || edit.path.view() != path.view();
        });

        if (editOn(view, EditKind::remove, window.machine, path.view()) == nullptr) {
          auto& edit = addEdit(view.edits, view.next_edit, EditKind::remove, window.machine, path.view());

          edit.directory = row.directory;
          know(edit, state, row);
        }

        ++count;
      }

      leaveVisual(view);
      rebuildCurrent(view, state, context);
      report(view, Tone::info, "{} cut · :w sends {} to the trash · p elsewhere moves {}", count, count == 1 ? "it" : "them", count == 1 ? "it" : "them");
    }

    // What a paste or a drop puts in a directory of a machine, moved there or copied.
    struct Put {
      std::span<const Yanked> items;
      PasteKind kind = PasteKind::copy;
      std::uint64_t machine = 0;
      std::string_view directory;
    };

    // Whether `item` can go to `directory` of `machine`: not where it already is, when it is
    // moved, and never into itself. To another machine the window carries it, whatever it is.
    bool lands(const Yanked& item, const Put& where) noexcept {
      if (item.machine != where.machine) {
        return true;
      }

      if (where.kind == PasteKind::move && parentOf(item.path.view()) == where.directory) {
        return false;
      }

      return !within(where.directory, item.path.view());
    }

    // The changes to write that put them there: one for each that can go there.
    void put(Edits& edits, std::uint32_t& next, const Put& what) {
      for (const auto& item : what.items) {
        if (!lands(item, what)) {
          continue;
        }

        auto& edit = addEdit(edits, next, EditKind::paste, what.machine, what.directory);

        edit.paste = what.kind;
        edit.directory = item.directory;
        edit.name.assign(baseOf(item.path.view()));
        edit.source.assign(item.path.view());
        edit.source_machine = item.machine;
        edit.identity = item.identity;
        edit.size = item.size;
        edit.link = item.link;
        // What was taken from a row no listing holds is read before the plan shows.
        edit.unidentified = item.identity.inode == 0;
      }
    }

    // `p`: what was yanked or cut goes in the directory of the selection, as a change to write.
    void paste(View& view, const State& state, const Context& context) {
      const auto& window = windowAt(view.windows, view.current);

      if (view.yanked.empty()) {
        say(view, "Nothing yanked: yy or dd first", Tone::error);
        return;
      }

      if (view.edits.size() + view.yanked.size() > ViewLimits::edits) {
        say(view, "Too many changes not written: :w first", Tone::error);
        return;
      }

      // The lists of changes, of touches and of panes have no directory to take them.
      if (window.lens != Lens::tree) {
        report(view, Tone::error, "{} puts in the tree: {} goes there", keysOf(view.keymap, Command::paste), keysOf(view.keymap, Command::next_lens));
        return;
      }

      Text directory{view.memory};

      targetDirectory(directory, window, state, context);

      const Put where{.items = view.yanked.view(), .kind = view.yank, .machine = window.machine, .directory = directory.view()};
      const auto count = std::ranges::count_if(view.yanked, [&](const Yanked& item) {
        return lands(item, where);
      });

      if (count == 0) {
        say(view, "It is there already, or a directory would go into itself: nothing put", Tone::error);
        return;
      }

      remember(view.history, view.edits, view.memory);
      put(view.edits, view.next_edit, where);
      report(view, Tone::info, "{} to {} into {} · :w shows the plan", count, view.yank == PasteKind::move ? "move" : "copy", baseOf(directory.view()));
      // What was cut is moved once; another `p` copies it.
      view.yank = PasteKind::copy;
      rebuildCurrent(view, state, context);
    }

    // The changes typed on machines that answer, for the plan; how many wait on ones that do not.
    std::size_t leaveAway(Edits& planned, const Edits& edits, const Context& context) {
      std::size_t waiting = 0;

      for (const auto& edit : edits) {
        if (reachOf(context, edit.machine) == Reach::answers) {
          planned.push(edit.clone(planned.memory()));
        } else {
          ++waiting;
        }
      }

      return waiting;
    }

    // The plan of `edits`, in the order a runtime applies it: what is created, what moves and
    // what is copied, then what is removed and what git restores.
    void plan(View& view, const Edits& edits) {
      view.plan.clear();

      const auto step = [&](PlanVerb verb, const Edit& edit) -> PlanStep& {
        auto& made = view.plan.push(PlanStep{view.memory});

        made.verb = verb;
        made.directory = edit.directory;
        made.machine = edit.machine;
        made.identity = edit.identity;
        made.size = edit.size;
        made.link = edit.link;
        return made;
      };

      for (const auto& edit : edits) {
        if (edit.kind == EditKind::create && !edit.name.empty()) {
          join(step(PlanVerb::create, edit).target, {.directory = edit.path.view(), .name = edit.name.view()});
        }
      }

      for (const auto& edit : edits) {
        if (edit.kind == EditKind::rename) {
          auto& made = step(PlanVerb::move, edit);

          made.source.assign(edit.path.view());
          join(made.target, {.directory = parentOf(edit.path.view()), .name = edit.name.view()});
        } else if (edit.kind == EditKind::paste) {
          auto& made = step(edit.paste == PasteKind::move ? PlanVerb::move : PlanVerb::copy, edit);

          // From another machine the window carries it: no runtime does that as an operation.
          made.source_machine = edit.source_machine != 0 && edit.source_machine != edit.machine ? edit.source_machine : 0;
          made.source.assign(edit.source.view());
          join(made.target, {.directory = edit.path.view(), .name = edit.name.view()});
        }
      }

      for (const auto& edit : edits) {
        // What a paste moves away is not removed as well.
        const bool moved = std::ranges::any_of(edits, [&](const Edit& other) {
          return other.kind == EditKind::paste && other.paste == PasteKind::move && other.source_machine == edit.machine && other.source.view() == edit.path.view();
        });

        if (edit.kind == EditKind::remove && !moved) {
          step(PlanVerb::remove, edit).source.assign(edit.path.view());
        } else if (edit.kind == EditKind::restore) {
          step(PlanVerb::restore, edit).source.assign(edit.path.view());
        }
      }
    }

    void write(View& view, const State& state, const Context& context, bool overwrite) {
      if (view.edits.empty()) {
        say(view, "Nothing to write");
        return;
      }

      // A plan names each file as its runtime last read it, so it waits for the ones still
      // asked, on this machine or on another.
      static_cast<void>(identify(view.edits, state, context.host));

      const auto unread = std::ranges::count(view.edits, true, &Edit::unidentified);
      if (unread != 0) {
        report(view, Tone::info, "Reading {} of the files to change · :w again shows the plan", unread);
        return;
      }

      Edits planned{view.memory};
      const auto away = leaveAway(planned, view.edits, context);

      plan(view, planned);
      if (view.plan.empty()) {
        say(view, away == 0 ? std::string_view{"Nothing to write"} : std::string_view{"The changes are on a machine that does not answer: they wait"}, away == 0 ? Tone::info : Tone::error);
        return;
      }

      if (away != 0) {
        report(view, Tone::info, "{} change{} on a machine that does not answer and wait", away, away == 1 ? " is" : "s are");
      }

      view.overwrite = overwrite;
      view.mode = Mode::plan;
      ++view.revision;
    }

    // The machines the plan goes to, each once: the ones that are heard from before it ends, and
    // the ones `u` takes it back on when it is the plan of the changes typed.
    void send(View& view, bool written) {
      view.awaited.clear();
      view.written = {};
      for (const auto& step : view.plan) {
        if (step.source_machine == 0 && !std::ranges::contains(view.awaited, step.machine)) {
          view.awaited.push(step.machine);
        }
      }

      view.writing = written;
      if (written) {
        view.wrote.clear();
        view.wrote.extend(view.awaited.view());
      }
    }

    // `ga`, `gu`: git's index takes the rows, or lets go of them, at once.
    Action index(View& view, const State& state, const Context& context, PlanVerb verb) {
      const auto& window = windowAt(view.windows, view.current);

      // A worktree is a checkout of its own: its index is not the one of the window's root.
      if (window.lens == Lens::worktrees) {
        say(view, "A worktree's changes are staged from its tree: <CR> goes there", Tone::error);
        return {};
      }

      gather(view, state, context, false);
      view.plan.clear();
      for (const auto& path : view.paths) {
        auto& made = view.plan.push(PlanStep{view.memory});

        made.verb = verb;
        made.machine = window.machine;
        made.source.assign(path.view());
        if (view.plan.size() == FileLimits::maximum_operations) {
          break;
        }
      }

      leaveVisual(view);
      if (view.plan.empty()) {
        return {};
      }

      send(view, false);
      return {.kind = ActionKind::apply};
    }

    // The files with changes the index does not hold, among the rows chosen and below the
    // directories chosen: what `gX` restores. They are left in `view.paths`.
    void gatherUnstaged(View& view, const State& state, const Context& context) {
      const auto& repository = state.repository;
      ds::Vec<Text, Memory> found{view.memory};
      Text whole{view.memory};

      gather(view, state, context, false);
      for (const auto& change : repository.changes) {
        const auto relative = repository.path(change);
        if (!isUnstaged(change) || relative.ends_with('/')) {
          continue;
        }

        join(whole, {.directory = repository.root.view(), .name = relative});

        const bool chosen = std::ranges::any_of(view.paths, [&](const Text& path) {
          return within(whole.view(), path.view());
        });

        if (chosen) {
          found.push(Text{view.memory, whole.view()});
        }
      }

      view.paths = std::move(found);
    }

    void discard(View& view, const State& state, const Context& context) {
      const auto& window = windowAt(view.windows, view.current);

      if (window.lens == Lens::worktrees) {
        say(view, "A worktree's changes are discarded from its tree: <CR> goes there", Tone::error);
        return;
      }

      gatherUnstaged(view, state, context);
      leaveVisual(view);
      if (view.paths.empty()) {
        say(view, "Nothing unstaged to discard here", Tone::error);
        return;
      }

      remember(view.history, view.edits, view.memory);
      for (const auto& path : view.paths) {
        if (editOn(view, EditKind::restore, window.machine, path.view()) == nullptr && view.edits.size() < ViewLimits::edits) {
          addEdit(view.edits, view.next_edit, EditKind::restore, window.machine, path.view());
        }
      }

      rebuildCurrent(view, state, context);
      report(view, Tone::info, "git restore of {} pending · :w shows it before anything is touched", view.paths.size());
    }

    void startRename(View& view, const State& state, const Context& context, Caret caret) {
      const auto& window = windowAt(view.windows, view.current);
      if (window.rows.empty()) {
        return;
      }

      const auto& row = window.rows[window.cursor];
      if (row.kind != RowKind::entry && row.kind != RowKind::added && row.kind != RowKind::match) {
        say(view, "Only an entry of a directory is renamed", Tone::error);
        return;
      }

      view.inserting = row.kind == RowKind::added ? row.item : 0;
      view.caret = caret;
      // A match is a path from the root: its name is what follows the last slash.
      view.draft.assign(baseOf(nameOf(window, state, row)));
      if (row.kind != RowKind::added) {
        // A name already changed starts from what it was changed to.
        Text path{view.memory};

        pathOf(path, window, state, context, row);
        if (const auto* edit = editOn(view, EditKind::rename, window.machine, path.view())) {
          view.draft.assign(edit->name.view());
        }
      }

      view.mode = Mode::insert;
      ++view.revision;
    }

    void startCreate(View& view, const State& state, const Context& context, bool directory_asked) {
      auto& window = windowAt(view.windows, view.current);
      if (window.lens != Lens::tree) {
        say(view, "A new entry is typed in the tree", Tone::error);
        return;
      }

      if (view.edits.size() >= ViewLimits::edits) {
        say(view, "Too many changes not written: :w first", Tone::error);
        return;
      }

      Text directory{view.memory};

      targetDirectory(directory, window, state, context);
      remember(view.history, view.edits, view.memory);

      auto& added = addEdit(view.edits, view.next_edit, EditKind::create, window.machine, directory.view());
      const auto id = added.id;

      added.directory = directory_asked;
      view.inserting = id;
      view.caret = Caret::end;
      view.draft.clear();
      rebuildCurrent(view, state, context);

      // The selection goes to the row being typed.
      for (std::size_t index = 0; index < window.rows.size(); ++index) {
        if (window.rows[index].kind == RowKind::added && window.rows[index].item == id) {
          window.cursor = index;
        }
      }

      view.mode = Mode::insert;
    }

    // A name an entry can take: one component of a path, no longer than a file system allows.
    constexpr bool acceptable(std::string_view name) noexcept {
      return !name.empty() && !name.contains('/') && name != "." && name != ".." && name.size() <= FileLimits::name_bytes;
    }

    // What was typed for a name, without the slash that says it is a directory's.
    constexpr std::string_view nameTyped(std::string_view typed) noexcept {
      if (typed.ends_with('/')) {
        typed.remove_suffix(1);
      }

      return typed;
    }

    // The name typed for the row the change `id` adds: the change takes it, or goes with a name
    // an entry cannot take. False when no such change is left.
    bool nameAdded(View& view, std::uint32_t id, std::string_view typed) {
      const auto name = nameTyped(typed);
      Edit* found = nullptr;

      for (auto& edit : view.edits.viewMut()) {
        if (edit.id == id) {
          found = &edit;
        }
      }

      if (found == nullptr) {
        return false;
      }

      if (acceptable(name)) {
        found->name.assign(name);
        // A name that ends in a slash is a directory's, as is one asked for as a directory.
        found->directory = found->directory || (found->kind == EditKind::create && typed.ends_with('/'));
        return true;
      }

      view.edits.retain([&](const Edit& edit) {
        return edit.id != id;
      });

      say(view, typed.empty() ? "No name: nothing added" : "A name holds no slash: nothing added", typed.empty() ? Tone::info : Tone::error);
      return true;
    }

    // The name typed on the selected entry: a rename of it, unless it is the name it has.
    void renameSelected(View& view, const State& state, const Context& context, std::string_view typed) {
      const auto& window = windowAt(view.windows, view.current);
      if (window.rows.empty() || (window.rows[window.cursor].kind != RowKind::entry && window.rows[window.cursor].kind != RowKind::match)) {
        return;
      }

      const auto& row = window.rows[window.cursor];
      const auto name = nameTyped(typed);
      Text path{view.memory};

      pathOf(path, window, state, context, row);
      if (!acceptable(name)) {
        say(view, "A name holds no slash and is not empty: nothing renamed", Tone::error);
        return;
      }

      remember(view.history, view.edits, view.memory);
      view.edits.retain([&](const Edit& edit) {
        return edit.kind != EditKind::rename || edit.machine != window.machine || edit.path.view() != path.view();
      });

      if (name != baseOf(nameOf(window, state, row))) {
        auto& edit = addEdit(view.edits, view.next_edit, EditKind::rename, window.machine, path.view());

        edit.name.assign(name);
        edit.directory = row.directory;
        know(edit, state, row);
      }

      ++view.revision;
    }

    // The selection stays on the row the change `id` adds, which now has its name: it names no
    // path a listing would find it by, so it is kept by where it is.
    void stayOn(Window& window, std::uint32_t id) noexcept {
      for (std::size_t index = 0; index < window.rows.size(); ++index) {
        if (window.rows[index].kind == RowKind::added && window.rows[index].item == id) {
          window.cursor = index;
          window.selected.clear();
        }
      }
    }

    // The name typed ends insert mode: it is the change.
    void endInsert(View& view, const State& state, const Context& context, std::string_view typed) {
      view.mode = Mode::normal;
      if (view.inserting == 0) {
        renameSelected(view, state, context, typed);
        return;
      }

      const auto id = view.inserting;

      view.inserting = 0;
      if (nameAdded(view, id, typed)) {
        stayOn(windowAt(view.windows, view.current), id);
        rebuildCurrent(view, state, context);
      }
    }

    // A window more after the others, on what the window `index` shows.
    void cloneWindow(tbc::mut_a<Windows> windows, tbc::mut_a<Memory> memory, std::size_t index) {
      auto made = ds::makeBox<Window>(memory, memory);
      auto& window = made.getMut();
      const auto& from = windows[index].get();

      window.machine = from.machine;
      window.root.assign(from.root.view());
      window.lens = from.lens;
      window.scope = from.scope;
      window.follow = false;
      window.hidden = from.hidden;
      window.ignored = from.ignored;
      window.sort = from.sort;
      window.selected.assign(from.selected.view());
      window.page = from.page;
      window.room = from.room;
      for (const auto& path : from.expanded) {
        window.expanded.push(Text{memory, path.view()});
      }

      windows.push(std::move(made));
    }

    void split(View& view, const State& state, const Context& context, bool side_by_side) {
      if (view.windows.size() >= ViewLimits::windows) {
        say(view, "Three windows at most", Tone::error);
        return;
      }

      // The new window stands after the current one, and takes the keys.
      cloneWindow(view.windows, view.memory, view.current);
      view.side_by_side = view.windows.size() == 2 ? side_by_side : view.side_by_side;
      view.current = view.windows.size() - 1;
      buildWindow(windowAt(view.windows, view.current), {.edits = view.edits, .transfers = view.transfers, .keymap = view.keymap}, state, context);
      ++view.revision;
    }

    // The changes typed keep `q` from closing the last window, as Neovim's E37 does.
    Action quit(View& view, bool force, bool everything) {
      if (!everything && view.windows.size() > 1) {
        static_cast<void>(view.windows.remove(view.current));
        view.current = std::min(view.current, view.windows.size() - 1);
        ++view.revision;
        return {};
      }

      if (!view.edits.empty() && !force) {
        report(view, Tone::error, "E37: {} change{} not written (:w shows the plan, :q! discards {})", view.edits.size(), view.edits.size() == 1 ? "" : "s", view.edits.size() == 1 ? "it" : "them");
        return {};
      }

      if (force) {
        view.edits.clear();
        view.history.clear();
      }

      return {.kind = ActionKind::close};
    }

    // A mark in lower case is of the machine it was set on, and each machine has its own; one
    // in upper case keeps its machine, and there is one of each for all of them.
    constexpr bool marksMachine(std::string_view letter) noexcept {
      return letter.size() == 1 && letter.front() >= 'A' && letter.front() <= 'Z';
    }

    // The mark `letter` as a window on `machine` reads it.
    tbc::val_a<Place*> markOf(tbc::mut_a<ds::Vec<Place, Memory>> marks, std::string_view letter, std::uint64_t machine) noexcept {
      for (auto& mark : marks.viewMut()) {
        if (mark.letter.view() == letter && (marksMachine(letter) || mark.machine == machine)) {
          return &mark;
        }
      }

      return nullptr;
    }

    constexpr bool isLetter(std::string_view text) noexcept {
      return text.size() == 1 && ((text.front() >= 'a' && text.front() <= 'z') || (text.front() >= 'A' && text.front() <= 'Z'));
    }

    // Enter on the rows chosen: a directory alone is entered; files go to the focused pane as its
    // kind takes them.
    // What is on another machine than the panes' cannot be typed where the pane is: asks
    // whether to bring a copy of each row chosen there, which the pane takes once it is whole.
    // A directory is brought as its tree. False when no row chosen names a path.
    bool askToBring(View& view, const State& state, const Context& context, const PaneFact& pane) {
      ds::Vec<Yanked, Memory> taken{view.memory};

      take(taken, view, state, context);
      view.bringing.items = std::move(taken);
      if (view.bringing.items.empty()) {
        return false;
      }

      const auto count = view.bringing.items.size();

      view.bringing.to = context.shown;
      view.bringing.pane = pane.id;
      view.bringing.mention = pane.kind == PaneKind::agent;
      leaveVisual(view);
      view.asked = Asked::bring;
      view.mode = Mode::question;
      if (count == 1) {
        report(view, Tone::ask, "It is on {} and the pane on {} · bring a copy there? [y/N]", context.machine, labelOf(context, context.shown));
      } else {
        report(view, Tone::ask, "{} paths are on {} and the pane on {} · bring a copy of each there? [y/N]", count, context.machine, labelOf(context, context.shown));
      }

      return true;
    }

    Action reviewFile(View& view, const State& state);

    Action enter(View& view, const State& state, const Context& context) {
      const auto& window = windowAt(view.windows, view.current);
      if (window.rows.empty()) {
        return {};
      }

      const auto& row = window.rows[window.cursor];
      const auto rows = range(view, window);
      const bool single = rows.first == rows.last;

      if (row.kind == RowKind::added) {
        say(view, "It does not exist yet: :w first", Tone::error);
        return {};
      }

      if (row.kind == RowKind::pane && row.item < context.roster.panes.size()) {
        const auto& pane = context.roster.panes[row.item];

        return {.kind = ActionKind::focus_pane, .pane = pane.id, .machine = pane.machine};
      }

      if (row.kind == RowKind::review) {
        return reviewFile(view, state);
      }

      if (single && row.directory) {
        Text path{view.memory};

        pathOf(path, window, state, context, row);
        go(view, {.root = path.view()});
        rebuildCurrent(view, state, context);
        return {};
      }

      const auto* pane = focusedPane(context);
      if (pane == nullptr) {
        say(view, "No pane has the focus", Tone::error);
        return {};
      }

      // A path of this machine names nothing where the pane is: a copy brought there would.
      if (window.machine != context.shown) {
        if (pane->kind == PaneKind::editor || !askToBring(view, state, context, *pane)) {
          report(view, Tone::error, "It is on {} and the focused pane on {}: gf opens it there, yy copies where it is", context.machine, labelOf(context, context.shown));
        }

        return {};
      }

      gather(view, state, context, pane->kind == PaneKind::editor);
      leaveVisual(view);
      if (view.paths.empty()) {
        return {};
      }

      if (pane->kind == PaneKind::editor) {
        return {.kind = ActionKind::open, .pane = pane->id, .machine = window.machine};
      }

      typeFor(view, context, *pane, pane->kind == PaneKind::agent ? std::string_view{"@"} : std::string_view{});
      return {.kind = pane->kind == PaneKind::agent ? ActionKind::mention : ActionKind::insert, .pane = pane->id};
    }

    // `h`: folds the selected directory, or goes to the one that holds the row.
    void collapse(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      if (!window.rows.empty() && window.rows[window.cursor].expanded) {
        setExpanded(view, state, context, window.cursor, false);
      } else if (const auto parent = parentRow(window)) {
        choose(window, state, context, *parent);
      }
    }

    void toggleFold(View& view, const State& state, const Context& context) {
      const auto& window = windowAt(view.windows, view.current);

      if (!window.rows.empty()) {
        setExpanded(view, state, context, window.cursor, !window.rows[window.cursor].expanded);
      }
    }

    // `zc`: the directory folds; on what is in one, that one does, and takes the selection.
    void fold(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      if (!window.rows.empty() && window.rows[window.cursor].expanded) {
        setExpanded(view, state, context, window.cursor, false);
      } else if (const auto parent = parentRow(window)) {
        choose(window, state, context, *parent);
        setExpanded(view, state, context, *parent, false);
      }
    }

    void foldAll(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      window.expanded.clear();
      window.unfolding = false;
      say(view, "all folded");
      rebuildCurrent(view, state, context);
    }

    // `zR`: every directory of the tree unfolds, each as its listing shows it, until none is
    // left folded or the window has unfolded as many as it does so.
    void unfoldAll(View& view, const State& state, const Context& context) {
      const bool tree = windowAt(view.windows, view.current).lens == Lens::tree;

      say(view, tree ? "all unfolded" : "only the tree unfolds");

      auto& window = windowAt(view.windows, view.current);

      window.unfolding = tree;
      if (unfoldShown(window, state, context)) {
        rebuildCurrent(view, state, context);
      }
    }

    // `-`: the directory above, with the one it came from selected.
    void goUp(View& view, const State& state, const Context& context) {
      if (windowAt(view.windows, view.current).root.view() == "/") {
        return;
      }

      const Text child{view.memory, windowAt(view.windows, view.current).root.view()};

      go(view, {.root = parentOf(child.view()), .selected = child.view()});
      rebuildCurrent(view, state, context);
    }

    void rootAt(View& view, const State& state, const Context& context, std::string_view root) {
      go(view, {.root = root});
      rebuildCurrent(view, state, context);
    }

    // `gp`, `gw`, `gh`: the window follows the focused pane, rooted where `scope` says.
    void setScope(View& view, const State& state, const Context& context, Scope scope) {
      // On another machine than the panes' there is no pane to follow: `gh` goes to its home,
      // and `gp` and `gw` to the workspace of the tab that machine has in view.
      if (windowAt(view.windows, view.current).machine != context.shown) {
        if (scope == Scope::machine) {
          rootAt(view, state, context, context.home.empty() ? std::string_view{"~"} : context.home);
        } else if (const auto workspace = workspaceThere(context); !workspace.empty()) {
          rootAt(view, state, context, workspace);
        } else {
          static_cast<void>(apart(view, context));
        }

        return;
      }

      pushJump(view);

      auto& window = windowAt(view.windows, view.current);

      window.scope = scope;
      window.follow = true;
      window.lens = Lens::tree;
      followPane(window, context);
      rebuildCurrent(view, state, context);
    }

    void setMark(View& view, const Notation& letter) {
      const auto& window = windowAt(view.windows, view.current);

      if (!isLetter(letter.view())) {
        say(view, "A mark is a letter", Tone::error);
        return;
      }

      auto* mark = markOf(view.marks, letter.view(), window.machine);
      if (mark == nullptr) {
        if (view.marks.size() == ViewLimits::marks) {
          return;
        }

        mark = &view.marks.push(Place{view.memory});
      }

      // The row is what is marked: a directory, to be the root the mark goes to; a file, to be
      // selected where the window lists it now.
      const bool directory = !window.rows.empty() && window.rows[window.cursor].directory && namesPath(window.rows[window.cursor].kind) && !window.selected.empty();

      mark->letter = letter;
      mark->machine = window.machine;
      mark->away.clear();
      mark->root.assign(directory ? window.selected.view() : window.root.view());
      mark->selected.assign(directory ? std::string_view{} : window.selected.view());
      ++view.places;
      report(view, Tone::info, "mark '{} → {}", letter.view(), mark->selected.empty() ? mark->root.view() : mark->selected.view());
      ++view.revision;
    }

    // The window that has the keys was rooted on `machine`, which may be another than the one
    // it listed: its rows are built from the cache at hand when that is the machine's, and by
    // whoever holds the machine's cache otherwise.
    void place(View& view, const State& state, const Context& context, std::uint64_t machine) {
      changeMachine(view.folds, windowAt(view.windows, view.current), machine);
      rebuildCurrent(view, state, context);
    }

    void jumpToMark(View& view, const State& state, const Context& context, std::string_view letter) {
      const auto here = windowAt(view.windows, view.current).machine;
      const auto* mark = markOf(view.marks, letter, here);
      if (mark == nullptr) {
        // One of that letter set on another machine is that machine's.
        const auto* const other = std::ranges::find(view.marks, letter, [](const Place& place) {
          return place.letter.view();
        });

        if (other == view.marks.end()) {
          report(view, Tone::error, "E20: Mark not set: {}", letter);
        } else if (other->machine == 0) {
          report(view, Tone::error, "Mark {} is of {}, which is no machine of this window", letter, other->away.view());
        } else {
          report(view, Tone::error, "Mark {} is of {}: a mark in upper case keeps its machine", letter, labelOf(context, other->machine));
        }

        return;
      }

      // One the runtime kept from a window that had a machine this one has not.
      if (mark->machine == 0) {
        report(view, Tone::error, "Mark {} is of {}, which is no machine of this window", letter, mark->away.view());
        return;
      }

      const Text root{view.memory, mark->root.view()};
      const Text selected{view.memory, mark->selected.view()};
      const auto machine = mark->machine;

      pushJump(view);
      go(view, {.root = root.view(), .selected = selected.view(), .jump = false});
      place(view, state, context, machine);
    }

    // `<C-o>`, `<C-i>`: back and forward through the places the window was rooted at.
    void jump(View& view, const State& state, const Context& context, bool back) {
      const bool ended = back ? view.jump == 0 : view.jump + 1 >= view.jumps.size();
      if (ended) {
        say(view, back ? "At the oldest place" : "At the newest place");
        return;
      }

      // Going back from the newest place keeps where it was, to come forward to.
      if (back && view.jump == view.jumps.size()) {
        pushJump(view);
        --view.jump;
      }

      view.jump = back ? view.jump - 1 : view.jump + 1;
      ++view.places;
      // A step the runtime kept from a window that had a machine this one has not is stepped
      // over: the next one goes on from it.
      if (view.jumps[view.jump].machine == 0) {
        report(view, Tone::error, "That place is of {}, which is no machine of this window", view.jumps[view.jump].away.view());
        return;
      }

      const Text root{view.memory, view.jumps[view.jump].root.view()};
      const Text selected{view.memory, view.jumps[view.jump].selected.view()};

      const auto machine = view.jumps[view.jump].machine;

      go(view, {.root = root.view(), .selected = selected.view(), .jump = false});
      place(view, state, context, machine);
    }

    // `gt`, `gT`: the next or the previous lens, or the one a count names.
    void cycleLens(View& view, const State& state, const Context& context, const Stroke& stroke) {
      const auto lens = static_cast<std::size_t>(windowAt(view.windows, view.current).lens);
      auto next = (lens + (stroke.command == Command::next_lens ? 1 : lens_count - 1)) % lens_count;

      if (stroke.counted) {
        next = (stroke.count - 1) % lens_count;
      }

      setLens(view, state, context, static_cast<Lens>(next));
    }

    // `yy`, `yr`, `yn`: the rows are yanked, and their paths, as `command` writes them, are what
    // the clipboard takes.
    Action yankPaths(View& view, const State& state, const Context& context, Command command) {
      // The rows are taken for `p` by `yy` alone: a path or a name copied is text, no more.
      if (command == Command::yank) {
        yank(view, state, context, PasteKind::copy);
      }

      gather(view, state, context, false);
      view.text.clear();
      for (const auto& path : view.paths) {
        if (!view.text.empty()) {
          view.text.push('\n');
        }

        const bool here = windowAt(view.windows, view.current).machine == context.shown;

        if (command == Command::yank_name) {
          view.text.append(baseOf(path.view()));
        } else if (const auto* pane = focusedPane(context); command == Command::yank_relative && pane != nullptr && here) {
          appendTyped(view.text, path.view(), {.cwd = pane->cwd, .home = context.home, .shell = false});
        } else {
          // A path of another machine says which, as scp and rsync read it.
          if (!context.local) {
            view.text.append(context.machine);
            view.text.push(':');
          }

          view.text.append(path.view());
        }
      }

      leaveVisual(view);
      ++view.revision;
      if (view.paths.empty()) {
        return {};
      }

      if (view.paths.size() == 1) {
        report(view, Tone::info, "yanked: {} · p copies it here or in another window", view.text.view());
      } else {
        report(view, Tone::info, "{} paths yanked · p copies them here or in another window", view.paths.size());
      }

      return {.kind = ActionKind::copy};
    }

    // `u`: the last change typed is taken back; with none, the last plan the runtime applied.
    Action undo(View& view, const State& state, const Context& context) {
      if (view.history.empty()) {
        // The last plan is taken back on every machine it changed; one of this machine alone,
        // from before a window knew another, where its runtime says it can be.
        if (view.wrote.empty() && state.undoable) {
          view.wrote.push(context.host);
        }

        if (!view.wrote.empty()) {
          view.asked = Asked::undo;
          view.mode = Mode::question;
          say(view, "Take the last :w back? What it deleted returns from the trash [y/N]", Tone::ask);
          return {};
        }

        say(view, "Already at the oldest change");
        return {};
      }

      if (auto previous = view.history.pop()) {
        view.edits = std::move(previous.getMut());
      }

      rebuildCurrent(view, state, context);
      report(view, Tone::info, "undone · {} change{} not written", view.edits.size(), view.edits.size() == 1 ? "" : "s");
      return {};
    }

    void otherWindow(View& view, bool next) noexcept {
      view.current = (view.current + (next ? 1 : view.windows.size() - 1)) % view.windows.size();
      ++view.revision;
    }

    // `<C-w>h`, `j`, `k`, `l`: the window on that side, when the windows stand along it.
    void windowToward(View& view, Side side) {
      if (!toward(view, side)) {
        say(view, "No window that way");
      }
    }

    void onlyWindow(View& view) {
      auto kept = std::move(view.windows.atMut(view.current));

      view.windows.clear();
      view.windows.push(std::move(kept));
      view.current = 0;
      ++view.revision;
    }

    // `<C-w>T`: the explorer stands as a pane beside the panes of the tab, or over them again.
    // Whoever holds the tab makes the pane, or closes it.
    Action togglePin(const View& view) noexcept {
      return {.kind = view.pinned ? ActionKind::unpin : ActionKind::pin};
    }

    // `gr`: the review of what changed, from the lens of changes, or of the selected worktree
    // against where it branched, from the lens of worktrees. The window goes to its lens.
    Action review(View& view, const State& state, const Context& context) {
      const auto& window = windowAt(view.windows, view.current);

      if (!state.reviews) {
        say(view, "The runtime of this machine reviews nothing; update telar there", Tone::error);
        return {};
      }

      if (window.lens == Lens::worktrees) {
        if (window.rows.empty() || window.rows[window.cursor].kind != RowKind::worktree || window.rows[window.cursor].item >= state.worktrees.items.size()) {
          say(view, "gr reviews the selected worktree", Tone::error);
          return {};
        }

        const auto& checkout = state.worktrees.items[window.rows[window.cursor].item];
        const auto branch = state.worktrees.branch(checkout);

        if (branch.empty()) {
          say(view, "A detached worktree has no branch to review", Tone::error);
          return {};
        }

        view.text.assign("worktree:");
        view.text.append(branch);
        view.paths.clear();
        view.paths.push(Text{view.memory, state.worktrees.path(checkout)});
        go(view, {.root = view.paths[0].view()});
        setLens(view, state, context, Lens::review);
        return {.kind = ActionKind::review_worktree, .machine = window.machine};
      }

      if (window.lens != Lens::changes && window.lens != Lens::review) {
        say(view, "gr reviews from the lens of changes or of worktrees", Tone::error);
        return {};
      }

      view.text.assign("uncommitted");
      view.paths.clear();
      setLens(view, state, context, Lens::review);
      return {.kind = ActionKind::review, .machine = window.machine};
    }

    // Enter on a file opens a review tab on that path within the change set.
    Action reviewFile(View& view, const State& state) {
      const auto& window = windowAt(view.windows, view.current);
      const auto& row = window.rows[window.cursor];
      if (row.item >= state.review.files.size()) {
        return {};
      }

      view.text.assign(state.review.source.view());
      view.paths.clear();
      view.paths.push(Text{view.memory, state.review.path(state.review.files[row.item])});
      return {.kind = ActionKind::review, .machine = window.machine};
    }

    // `gf`: the files chosen open in the editor of the tab, at the place `where` names.
    Action openFiles(View& view, const State& state, const Context& context, NvimOpenIn where = NvimOpenIn::place) {
      const auto& window = windowAt(view.windows, view.current);

      // A worktree opens as a project does: an editor of its own, in a tab beside this one.
      if (!window.rows.empty() && window.rows[window.cursor].kind == RowKind::worktree) {
        pathOf(view.text, window, state, context, window.rows[window.cursor]);
        leaveVisual(view);
        return view.text.empty() ? Action{} : Action{.kind = ActionKind::edit_directory, .machine = window.machine};
      }

      gather(view, state, context, true);
      leaveVisual(view);
      if (view.paths.empty()) {
        say(view, "gf opens files; on a directory use <CR>, cd or s", Tone::error);
        return {};
      }

      // On the machine the files are on: an editor runs beside what it edits.
      return {.kind = ActionKind::open, .machine = windowAt(view.windows, view.current).machine, .in = where};
    }

    // `l`: unfolds a directory, then moves into it; on a file it opens it, as in a tree of Neovim.
    Action expand(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);
      if (window.rows.empty()) {
        return {};
      }

      const auto& row = window.rows[window.cursor];
      // A worktree is gone into, as a directory of the tree is; a file of the review opens in it.
      if (row.kind == RowKind::review) {
        return reviewFile(view, state);
      }

      if (row.kind == RowKind::worktree) {
        return enter(view, state, context);
      }

      if (row.kind != RowKind::entry || !row.directory) {
        // What `.` repeats then is the opening.
        view.last = Command::open;
        return openFiles(view, state, context);
      }

      if (!row.expanded) {
        setExpanded(view, state, context, window.cursor, true);
      } else {
        moveBy(window, state, context, 1);
      }

      return {};
    }

    // `cd`, `s`: the directory of the row, for the focused shell to go to or for a new one to
    // start in.
    // The directory of the selected row: its own, the one a file is in, or the window's root.
    void rowDirectory(Text& directory, const Window& window, const State& state, const Context& context) {
      directory.clear();
      if (window.rows.empty()) {
        return;
      }

      const auto& row = window.rows[window.cursor];

      pathOf(directory, window, state, context, row);
      if (!directory.empty() && !row.directory) {
        const Text parent{window.root.memory(), parentOf(directory.view())};

        directory.assign(parent.view());
      }
    }

    // Another window, on the directory of the selected row.
    void splitHere(View& view, const State& state, const Context& context) {
      const auto before = view.windows.size();
      Text directory{view.memory};

      rowDirectory(directory, windowAt(view.windows, view.current), state, context);
      split(view, state, context, true);
      if (view.windows.size() == before || directory.empty()) {
        return;
      }

      go(view, {.root = directory.view(), .jump = false});
      rebuildCurrent(view, state, context);
    }

    // The shell of the focused pane goes to the directory in `view.text`.
    Action shellTo(View& view, const Context& context) {
      const auto* pane = focusedPane(context);
      if (pane == nullptr || pane->kind != PaneKind::shell) {
        say(view, "cd is for a shell's pane; s opens one here", Tone::error);
        return {};
      }

      return {.kind = ActionKind::change_directory, .pane = pane->id};
    }

    Action toDirectory(View& view, const State& state, const Context& context, bool split) {
      const auto machine = windowAt(view.windows, view.current).machine;

      // A shell that opens is opened where the directory is, in the tab that machine has in
      // view; the shell of a pane of another machine cannot go there.
      if (machine != context.shown && !split) {
        static_cast<void>(apart(view, context));
        return {};
      }

      rowDirectory(view.text, windowAt(view.windows, view.current), state, context);
      if (view.text.empty()) {
        return {};
      }

      if (!split) {
        return shellTo(view, context);
      }

      if (machine != context.shown) {
        report(view, Tone::info, "a shell there, on {}", context.machine);
      }

      return {.kind = ActionKind::split, .machine = machine == context.shown ? 0 : machine};
    }

    // `@` from a window that is not on the machine that shows: the agent of the tab its own
    // machine has in view is the one mentioned to.
    Action mentionThere(View& view, const State& state, const Context& context) {
      const auto* host = hostOf(context);
      if (host == nullptr || host->agent == 0) {
        report(view, Tone::error, "No agent in the tab {} has in view to mention it to", context.machine);
        return {};
      }

      gather(view, state, context, false);
      leaveVisual(view);
      if (view.paths.empty()) {
        return {};
      }

      typeFor(view, context, {.id = host->agent, .kind = PaneKind::agent, .cwd = host->agent_cwd}, "@");
      report(view, Tone::info, "mentioned to the agent there, on {}", context.machine);
      return {.kind = ActionKind::mention, .pane = host->agent, .machine = context.host};
    }

    // `@`: the rows chosen, mentioned to the agent of the tab.
    Action mention(View& view, const State& state, const Context& context) {
      if (windowAt(view.windows, view.current).machine != context.shown) {
        return mentionThere(view, state, context);
      }

      const auto agent = std::ranges::find(context.panes, PaneKind::agent, &PaneFact::kind);
      if (agent == context.panes.end()) {
        say(view, "No agent in this tab to mention it to", Tone::error);
        return {};
      }

      gather(view, state, context, false);
      leaveVisual(view);
      if (view.paths.empty()) {
        return {};
      }

      typeFor(view, context, *agent, "@");
      return {.kind = ActionKind::mention, .pane = agent->id};
    }

    // `=`: the diff of each file chosen unfolds below its row, or folds.
    void toggleDiff(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      gather(view, state, context, true);
      for (const auto& path : view.paths) {
        if (holds(window.diffs, path.view())) {
          drop(window.diffs, path.view());
        } else {
          add(window.diffs, path.view());
        }
      }

      leaveVisual(view);
      rebuildCurrent(view, state, context);
    }

    // The command line opens with `prefill` typed.
    void startCommand(View& view, std::string_view prefill) {
      view.prefill.assign(prefill);
      view.mode = Mode::command;
      ++view.revision;
    }

    void startSearch(View& view) {
      view.prefill.assign(windowAt(view.windows, view.current).filter.view());
      view.mode = Mode::search;
      ++view.revision;
    }

    constexpr Sort sortAfter(Sort sort) noexcept {
      switch (sort) {
      case Sort::name:
        return Sort::size;
      case Sort::size:
        return Sort::modified;
      case Sort::modified:
        return Sort::name;
      }

      return Sort::name;
    }

    constexpr std::string_view sortSaid(Sort sort) noexcept {
      switch (sort) {
      case Sort::name:
        return "sorted by name, directories first";
      case Sort::size:
        return "sorted by size, the largest first";
      case Sort::modified:
        return "sorted by when they changed, the latest first";
      }

      return {};
    }

    void cycleSort(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      const auto sort = sortAfter(window.sort);

      window.sort = sort;
      say(view, sortSaid(sort));
      rebuildCurrent(view, state, context);
    }

    void toggleHidden(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      const bool hidden = !window.hidden;

      window.hidden = hidden;
      say(view, hidden ? "dotfiles listed" : "dotfiles left out");
      rebuildCurrent(view, state, context);
    }

    void toggleIgnored(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      const bool ignored = !window.ignored;

      window.ignored = ignored;
      say(view, ignored ? "what git ignores listed, dimmed" : "what git ignores left out");
      rebuildCurrent(view, state, context);
    }

    void refresh(View& view, State& state) {
      invalidate(state, {});
      say(view, "reading again");
      ++view.revision;
    }

    void toggleFollow(View& view, const State& state, const Context& context) {
      if (apart(view, context)) {
        return;
      }

      auto& window = windowAt(view.windows, view.current);

      window.follow = !window.follow;
      if (window.follow) {
        followPane(window, context);
        if (const auto* pane = focusedPane(context)) {
          report(view, Tone::info, "following pane {}", pane->number);
        }
      } else {
        say(view, "fixed here");
      }

      rebuildCurrent(view, state, context);
    }

    void startVisual(View& view) {
      auto& window = windowAt(view.windows, view.current);

      view.mode = Mode::visual;
      window.anchor = window.cursor;
      window.picked.clear();
      ++view.revision;
    }

    // Every row that can be chosen is picked, as the pointer picks them one by one.
    void selectAll(View& view) {
      auto& window = windowAt(view.windows, view.current);

      leaveVisual(view);
      for (std::size_t index = 0; index < window.rows.size(); ++index) {
        if (selectable(window.rows[index].kind)) {
          window.picked.push(static_cast<std::uint32_t>(index));
        }
      }

      ++view.revision;
    }

    void showHelp(View& view) noexcept {
      view.mode = Mode::help;
      ++view.revision;
    }

    // Escape leaves the selection, or else drops the filter.
    void escape(View& view, const State& state, const Context& context) {
      auto& window = windowAt(view.windows, view.current);

      if (view.mode == Mode::visual || !window.picked.empty()) {
        leaveVisual(view);
      } else if (!window.filter.empty()) {
        window.filter.clear();
        rebuildCurrent(view, state, context);
      }

      ++view.revision;
    }

    // The commands that take the selection to a path its directory may not list yet.
    constexpr bool heads(Command command) noexcept {
      return command == Command::next_touch || command == Command::previous_touch || command == Command::next_change || command == Command::previous_change;
    }

    Action runCommand(View& view, State& state, const Context& context, const Stroke& stroke) { // NOLINT(readability-function-size): one case per command, in one switch, is what makes a command without its case an error
      auto& window = windowAt(view.windows, view.current);
      const auto count = static_cast<std::int64_t>(stroke.count);
      const auto half = std::max<std::int64_t>(1, window.page / 2);

      // Where `]a` or `]c` was going is forgotten by any other command: the selection is the
      // person's.
      if (!heads(stroke.command)) {
        window.wanted.clear();
      }

      switch (stroke.command) {
      case Command::none:
      case Command::repeat:
        // `.` is another command by the time it gets here: `run` names the one it repeats.
        break;
      case Command::down:
        moveBy(window, state, context, count);
        break;
      case Command::up:
        moveBy(window, state, context, -count);
        break;
      case Command::next_match:
        moveAround(window, state, context, count);
        break;
      case Command::previous_match:
        moveAround(window, state, context, -count);
        break;
      case Command::top:
        goToNumber(window, state, context, stroke.counted ? stroke.count : 1);
        break;
      case Command::bottom:
        goToNumber(window, state, context, stroke.counted ? stroke.count : std::numeric_limits<std::uint32_t>::max());
        break;
      case Command::half_page_down:
        moveBy(window, state, context, half * count);
        break;
      case Command::half_page_up:
        moveBy(window, state, context, -half * count);
        break;
      case Command::collapse:
        collapse(view, state, context);
        break;
      case Command::expand:
        return expand(view, state, context);
      case Command::toggle_fold:
        toggleFold(view, state, context);
        break;
      case Command::unfold:
        setExpanded(view, state, context, window.cursor, true);
        break;
      case Command::fold:
        fold(view, state, context);
        break;
      case Command::fold_all:
        foldAll(view, state, context);
        break;
      case Command::unfold_all:
        unfoldAll(view, state, context);
        break;
      case Command::next_change:
        nextChange(view, state, context, 1);
        break;
      case Command::previous_change:
        nextChange(view, state, context, -1);
        break;
      case Command::next_touch:
        nextTouch(view, state, context, 1);
        break;
      case Command::previous_touch:
        nextTouch(view, state, context, -1);
        break;
      case Command::enter:
        return enter(view, state, context);
      case Command::parent:
        goUp(view, state, context);
        break;
      case Command::workspace_root:
        // From a window of another machine than the panes', the workspace its own machine has
        // in view.
        if (window.machine != context.shown && !workspaceThere(context).empty()) {
          rootAt(view, state, context, workspaceThere(context));
        } else if (!apart(view, context)) {
          rootAt(view, state, context, context.workspace.starts_with('/') ? context.workspace : context.home);
        }

        break;
      case Command::home:
        // A home the machine has not said yet is found when the window is built.
        rootAt(view, state, context, context.home.starts_with('/') ? context.home : std::string_view{"~"});
        break;
      case Command::next_machine:
        nextMachine(view, context);
        break;
      case Command::scope_pane:
        setScope(view, state, context, Scope::pane);
        break;
      case Command::scope_workspace:
        setScope(view, state, context, Scope::workspace);
        break;
      case Command::scope_machine:
        setScope(view, state, context, Scope::machine);
        break;
      case Command::mark:
        setMark(view, stroke.argument);
        break;
      case Command::jump_to_mark:
        jumpToMark(view, state, context, stroke.argument.view());
        break;
      case Command::jump_back:
        jump(view, state, context, true);
        break;
      case Command::jump_forward:
        jump(view, state, context, false);
        break;
      case Command::next_lens:
      case Command::previous_lens:
        cycleLens(view, state, context, stroke);
        break;
      case Command::rename:
        startRename(view, state, context, Caret::stem);
        break;
      case Command::rename_whole:
        startRename(view, state, context, Caret::all);
        break;
      case Command::rename_start:
        startRename(view, state, context, Caret::start);
        break;
      case Command::rename_end:
        startRename(view, state, context, Caret::end);
        break;
      case Command::create:
        startCreate(view, state, context, false);
        break;
      case Command::create_directory:
        startCreate(view, state, context, true);
        break;
      case Command::cut:
        cut(view, state, context);
        break;
      case Command::yank:
      case Command::yank_relative:
      case Command::yank_name:
        return yankPaths(view, state, context, stroke.command);
      case Command::paste:
        paste(view, state, context);
        break;
      case Command::undo:
        return undo(view, state, context);
      case Command::write:
        write(view, state, context, false);
        break;
      case Command::split_vertical:
        split(view, state, context, true);
        break;
      case Command::split_horizontal:
        split(view, state, context, false);
        break;
      case Command::next_window:
        otherWindow(view, true);
        break;
      case Command::previous_window:
        otherWindow(view, false);
        break;
      case Command::window_left:
        windowToward(view, Side::left);
        break;
      case Command::window_right:
        windowToward(view, Side::right);
        break;
      case Command::window_up:
        windowToward(view, Side::up);
        break;
      case Command::window_down:
        windowToward(view, Side::down);
        break;
      case Command::close_window:
        return quit(view, false, false);
      case Command::only_window:
        onlyWindow(view);
        break;
      case Command::split_here:
        splitHere(view, state, context);
        break;
      case Command::pin:
        return togglePin(view);
      case Command::open:
        return openFiles(view, state, context);
      case Command::open_split:
        return openFiles(view, state, context, NvimOpenIn::split);
      case Command::open_vertical:
        return openFiles(view, state, context, NvimOpenIn::vertical_split);
      case Command::open_tab:
        return openFiles(view, state, context, NvimOpenIn::tab);
      case Command::change_directory:
        return toDirectory(view, state, context, false);
      case Command::split_shell:
        return toDirectory(view, state, context, true);
      case Command::mention:
        return mention(view, state, context);
      case Command::toggle_diff:
        toggleDiff(view, state, context);
        break;
      case Command::stage:
        return index(view, state, context, PlanVerb::stage);
      case Command::unstage:
        return index(view, state, context, PlanVerb::unstage);
      case Command::discard:
        discard(view, state, context);
        break;
      case Command::commit:
        startCommand(view, "commit ");
        break;
      case Command::review:
        return review(view, state, context);
      case Command::cycle_sort:
        cycleSort(view, state, context);
        break;
      case Command::toggle_hidden:
        toggleHidden(view, state, context);
        break;
      case Command::toggle_ignored:
        toggleIgnored(view, state, context);
        break;
      case Command::refresh:
        refresh(view, state);
        break;
      case Command::toggle_follow:
        toggleFollow(view, state, context);
        break;
      case Command::visual:
        startVisual(view);
        break;
      case Command::select_all:
        selectAll(view);
        break;
      case Command::search:
        startSearch(view);
        break;
      case Command::command_line:
        startCommand(view, {});
        break;
      case Command::help:
        showHelp(view);
        break;
      case Command::quit:
        return quit(view, false, true);
      case Command::escape:
        escape(view, state, context);
        break;
      }

      return {};
    }

    // The commands `.` repeats: the ones that change something or hand something over.
    constexpr bool repeats(Command command) noexcept {
      constexpr ds::Array<Command, 17> repeated{
          Command::cut,
          Command::paste,
          Command::open,
          Command::open_split,
          Command::open_vertical,
          Command::open_tab,
          Command::mention,
          Command::stage,
          Command::unstage,
          Command::discard,
          Command::toggle_diff,
          Command::enter,
          Command::yank,
          Command::yank_relative,
          Command::yank_name,
          Command::change_directory,
          Command::split_shell,
      };

      return std::ranges::contains(repeated, command);
    }

    // The commands a count gives that many rows to, from the selected one.
    constexpr bool takesRows(Command command) noexcept {
      constexpr ds::Array<Command, 7> counted{Command::cut, Command::yank, Command::yank_relative, Command::yank_name, Command::stage, Command::unstage, Command::discard};

      return std::ranges::contains(counted, command);
    }

    // The commands that type a change of the files or ask git for one: what a window refuses
    // while its machine does not answer.
    constexpr bool changesFiles(Command command) noexcept {
      constexpr ds::Array<Command, 12> changing{
          Command::rename,
          Command::rename_whole,
          Command::rename_start,
          Command::rename_end,
          Command::create,
          Command::create_directory,
          Command::cut,
          Command::paste,
          Command::stage,
          Command::unstage,
          Command::discard,
          Command::commit,
      };

      return std::ranges::contains(changing, command);
    }

    // Runs a command that is not `.`, which `.` then repeats if it is one of those.
    Action dispatch(View& view, State& state, const Context& context, const Stroke& stroke) {
      if (changesFiles(stroke.command) && windowAt(view.windows, view.current).reached != Reach::answers) {
        report(view, Tone::error, "{} does not answer: what it lists is what it last said, and nothing changes there until it is back", context.machine);
        return {};
      }

      if (repeats(stroke.command)) {
        view.last = stroke.command;
      }

      if (takesRows(stroke.command)) {
        windowAt(view.windows, view.current).reach = stroke.counted ? std::max<std::uint32_t>(stroke.count, 1) : 1;
      }

      const auto action = runCommand(view, state, context, stroke);

      // The command may have closed the window it ran in.
      if (view.current < view.windows.size()) {
        windowAt(view.windows, view.current).reach = 1;
      }

      return action;
    }

    Action run(View& view, State& state, const Context& context, const Stroke& stroke) {
      if (stroke.command != Command::repeat) {
        return dispatch(view, state, context, stroke);
      }

      // `.`: the last command it repeats, with the count typed now. That one is never `.`.
      if (view.last == Command::none) {
        return {};
      }

      return dispatch(view, state, context, {.command = view.last, .count = stroke.count, .counted = stroke.counted});
    }

    // What follows the command's name on the command line.
    constexpr std::string_view argumentOf(std::string_view line) noexcept {
      const auto space = line.find(' ');
      if (space == std::string_view::npos) {
        return {};
      }

      line.remove_prefix(space);
      line.remove_prefix(std::min(line.find_first_not_of(' '), line.size()));
      return line;
    }

    // A line of the command line: the name of the command, and what follows it.
    struct Typed {
      std::string_view name;
      std::string_view argument;
    };

    // What a command that changed what shows ends with.
    Action changed(View& view) noexcept {
      ++view.revision;
      return {};
    }

    // The commands that take no argument and say themselves what they changed: `:w` and `:q`
    // with their marks, `:only` and `:pin`. None for another name.
    ds::Option<Action> plainCommand(View& view, const State& state, const Context& context, std::string_view name) {
      if (name == "w" || name == "write" || name == "wa" || name == "wq") {
        write(view, state, context, false);
        return changed(view);
      }

      if (name == "w!" || name == "wa!") {
        write(view, state, context, true);
        return changed(view);
      }

      if (name == "q" || name == "quit" || name == "close") {
        return quit(view, false, false);
      }

      if (name == "q!") {
        return quit(view, true, true);
      }

      if (name == "qa") {
        return quit(view, false, true);
      }

      if (name == "only") {
        onlyWindow(view);
        return Action{};
      }

      if (name == "pin") {
        return togglePin(view);
      }

      return ds::none;
    }

    // `:cd`: the shell of the focused pane goes to the directory named, as the window means
    // it, or with none to the window's root.
    Action cdCommand(View& view, const Context& context, std::string_view argument) {
      if (apart(view, context)) {
        return {};
      }

      const auto colon = argument.find(':');
      const auto* named = colon == std::string_view::npos ? nullptr : machineNamed(context, argument.substr(0, colon));
      if (named != nullptr && named->id != context.shown) {
        report(view, Tone::error, "That directory is on {} and the panes are of {}", named->label, labelOf(context, context.shown));
        return {};
      }

      const auto path = named == nullptr ? argument : argument.substr(colon + 1);

      resolve(view.text, path.empty() ? std::string_view{"."} : path, windowAt(view.windows, view.current), context);
      return shellTo(view, context);
    }

    constexpr ds::Option<Scope> scopeNamed(std::string_view name) noexcept {
      if (name == "pane") {
        return Scope::pane;
      }

      if (name == "workspace") {
        return Scope::workspace;
      }

      if (name == "machine") {
        return Scope::machine;
      }

      return ds::none;
    }

    // `:12`: the selection goes to that row, counted from one, as `12G` takes it.
    bool lineCommand(View& view, const State& state, const Context& context, std::string_view name) {
      constexpr std::uint32_t decimal = 10;
      constexpr std::uint32_t largest = 100000;
      const bool digits = !name.empty() && std::ranges::all_of(name, [](char letter) {
        return letter >= '0' && letter <= '9';
      });

      if (!digits) {
        return false;
      }

      std::uint32_t number = 0;

      for (const char digit : name) {
        number = std::min(largest, (number * decimal) + static_cast<std::uint32_t>(digit - '0'));
      }

      goToNumber(windowAt(view.windows, view.current), state, context, std::max<std::uint32_t>(1, number));
      return true;
    }

    // What the listings at hand say a path is.
    enum class Known : std::uint8_t {
      nothing,
      directory,
      file,
    };

    Known knownAs(const State& state, std::string_view path) noexcept {
      if (const auto* listed = find(state, path); listed != nullptr && listed->listed && !listed->failed) {
        return Known::directory;
      }

      const auto* parent = path == "/" ? nullptr : find(state, parentOf(path));
      if (parent == nullptr || !parent->listed || parent->failed) {
        return Known::nothing;
      }

      for (const auto& entry : parent->entries) {
        if (parent->name(entry) == baseOf(path)) {
          return entry.directory ? Known::directory : Known::file;
        }
      }

      return Known::nothing;
    }

    // Where a window was before `:e` took it somewhere.
    struct Back {
      std::uint64_t machine = 0;
      Text root;
      Text selected;
    };

    // The window was taken to a root no listing has said is a directory: it keeps where it was
    // until one does.
    void expect(Window& window, const Back& back, bool unknown) {
      window.opened = unknown;
      if (unknown) {
        window.back_machine = back.machine;
        window.back_root.assign(back.root.view());
        window.back_selected.assign(back.selected.view());
      }
    }

    // A file is shown in its directory, chosen there: below the window's root where it is, as
    // the root itself otherwise.
    void openFile(View& view, const State& state, const Context& context, std::string_view file) {
      const Text path{view.memory, file};
      const auto root = windowAt(view.windows, view.current).root.view();
      const bool below = root.starts_with('/') && root != path.view() && within(path.view(), root);

      if (below) {
        pushJump(view);
        windowAt(view.windows, view.current).follow = false;
        head(view, state, context, path.view());
        return;
      }

      go(view, {.root = parentOf(path.view()), .selected = path.view()});
      rebuildCurrent(view, state, context);
    }

    // `:e PATH` on the window's machine: a directory becomes its root, and a file is chosen in
    // its own. What no listing knows becomes the root until its listing says which it is.
    void openPath(View& view, const State& state, const Context& context, std::string_view target, const Back& back) {
      const auto known = knownAs(state, target);

      if (known == Known::file) {
        openFile(view, state, context, target);
        return;
      }

      go(view, {.root = target});
      expect(windowAt(view.windows, view.current), back, known == Known::nothing);
      rebuildCurrent(view, state, context);
    }

    // `:e!`, and `:e`, `:vs` and `:sp`, which take this window or a new one to a path; none for
    // another name.
    ds::Option<Action> goCommand(View& view, State& state, const Context& context, const Typed& typed) {
      const auto name = typed.name;

      if (name == "e!" && typed.argument.empty()) {
        view.edits.clear();
        view.history.clear();
        invalidate(state, {});
        say(view, "changes discarded · reading again");
        rebuildCurrent(view, state, context);
        return changed(view);
      }

      const bool splits = name == "vs" || name == "vsplit" || name == "sp" || name == "split";
      if (!splits && name != "e" && name != "edit") {
        return ds::none;
      }

      // `box:~/logs`: the path is of another machine, which the window goes to.
      const auto colon = typed.argument.find(':');
      const auto* named = colon == std::string_view::npos ? nullptr : machineNamed(context, typed.argument.substr(0, colon));
      const bool elsewhere = named != nullptr && named->id != windowAt(view.windows, view.current).machine;
      const auto path = named == nullptr ? typed.argument : typed.argument.substr(colon + 1);

      if (splits) {
        split(view, state, context, name.starts_with('v'));
      }

      // Where the window is, to return to when the path turns out to be nothing.
      const Back back{.machine = windowAt(view.windows, view.current).machine, .root = Text{view.memory, windowAt(view.windows, view.current).root.view()}, .selected = Text{view.memory, windowAt(view.windows, view.current).selected.view()}};

      if (named != nullptr && elsewhere) {
        toMachine(view, named->id, path.empty() ? std::string_view{"~"} : path);
        // What a path of another machine is, its own listing says.
        expect(windowAt(view.windows, view.current), back, !path.empty());
      } else if (!path.empty()) {
        Text target{view.memory};

        resolve(target, path, windowAt(view.windows, view.current), context);
        openPath(view, state, context, target.view(), back);
      }

      return changed(view);
    }

    constexpr ds::Option<Lens> lensNamed(std::string_view name) noexcept {
      if (name == "tree") {
        return Lens::tree;
      }

      if (name == "changes") {
        return Lens::changes;
      }

      if (name == "touched") {
        return Lens::touched;
      }

      if (name == "panes") {
        return Lens::panes;
      }

      if (name == "worktrees") {
        return Lens::worktrees;
      }

      if (name == "review") {
        return Lens::review;
      }

      return ds::none;
    }

    // The marks a window on this machine jumps to: its own, and the ones that keep a machine.
    void listMarks(View& view, const Context& context) {
      Text listed{view.memory};

      for (const auto& mark : view.marks) {
        const auto marked = mark.selected.empty() ? mark.root.view() : mark.selected.view();

        if (marksMachine(mark.letter.view())) {
          ds::formatTo(listed, "{}'{} {}:{}", listed.empty() ? "" : " · ", mark.letter.view(), mark.machine == 0 ? mark.away.view() : labelOf(context, mark.machine), marked);
        } else if (mark.machine == context.host) {
          ds::formatTo(listed, "{}'{} {}", listed.empty() ? "" : " · ", mark.letter.view(), marked);
        }
      }

      say(view, listed.empty() ? std::string_view{"No marks set"} : listed.view());
    }

    // `:cancel N` stops the transfer of that number, and `:cancel` the last one started that
    // still runs.
    void cancelTransfer(View& view, std::uint32_t number) {
      std::uint32_t id = number;

      for (const auto& transfer : view.transfers) {
        if (number == 0 && !ended(transfer.phase) && !transfer.stop) {
          id = std::max(id, transfer.id);
        }
      }

      if (id == 0 || !stopTransfer(view, id)) {
        say(view, number == 0 ? "No transfer to cancel" : "No transfer of that number runs", Tone::error);
        return;
      }

      report(view, Tone::info, "Transfer {} stopping: what had arrived is removed, and where it came from is not touched", id);
    }

    // The number a command is given, as `:cancel 3`; none for what is no number.
    constexpr ds::Option<std::uint32_t> numberOf(std::string_view text) noexcept {
      constexpr std::uint32_t decimal = 10;
      constexpr std::uint32_t largest = 1000000;
      std::uint32_t number = 0;

      if (text.empty() || text.size() > decimal) {
        return ds::none;
      }

      for (const char digit : text) {
        if (digit < '0' || digit > '9') {
          return ds::none;
        }

        number = std::min(largest, (number * decimal) + static_cast<std::uint32_t>(digit - '0'));
      }

      return number;
    }

    // The commands that change what the windows show; false for another name.
    bool showCommand(View& view, const State& state, const Context& context, std::string_view name) {
      if (const auto lens = lensNamed(name)) {
        setLens(view, state, context, *lens);
      } else if (name == "follow") {
        toggleFollow(view, state, context);
      } else if (name == "cancel!") {
        const auto stopped = stopTransfers(view, 0);

        if (stopped == 0) {
          say(view, "No transfer to cancel");
        } else {
          report(view, Tone::info, "{} transfer{} stopping: what had arrived is removed", stopped, stopped == 1 ? "" : "s");
        }
      } else if (name == "cancel") {
        cancelTransfer(view, 0);
      } else if (name == "marks") {
        listMarks(view, context);
      } else if (name == "help") {
        view.mode = Mode::help;
      } else {
        return false;
      }

      return true;
    }

    // Whether the command `name` goes to the directory it is given.
    constexpr bool takesPath(std::string_view name) noexcept {
      constexpr ds::Array<std::string_view, 7> names{"e", "edit", "cd", "vs", "vsplit", "sp", "split"};

      return std::ranges::contains(names, name);
    }

    // The entries of `listed` whose name starts with `stem`, the directories alone unless
    // `files`: how many, the start they all share, whether the last of them is a directory, and
    // the first of them for the line that lists them. One that starts with a dot is named only
    // by a stem that does.
    struct Candidates {
      std::size_t count = 0;
      std::string_view shared;
      bool directory = false;
      bool files = false;
      runtime::FixedText<ViewLimits::message_bytes> names;
    };

    void gatherCandidates(tbc::mut_a<Candidates> found, tbc::ref_a<Directory> listed, std::string_view stem) {
      ds::Array<char, ViewLimits::message_bytes> text{};
      std::size_t length = 0;

      for (const auto& entry : listed.entries) {
        const auto name = listed.name(entry);
        if ((!entry.directory && !found.files) || !name.starts_with(stem) || (name.starts_with('.') && !stem.starts_with('.'))) {
          continue;
        }

        found.directory = entry.directory;

        // What they share shrinks to what this one shares with the ones before it.
        const std::span shared{found.shared};
        const auto same = std::ranges::mismatch(shared, name).in1 - shared.begin();

        found.shared = found.count == 0 ? name : found.shared.substr(0, static_cast<std::size_t>(same));
        if (found.count++ < ViewLimits::candidates && length + name.size() + 3 <= text.size()) {
          const std::string_view after = entry.directory ? "/  " : "  ";

          std::ranges::copy(name, text.viewMut().subspan(length).begin());
          length += name.size();
          std::ranges::copy(after, text.viewMut().subspan(length).begin());
          length += after.size();
        }
      }

      found.names.assign({text.data(), length});
    }

    // What a command line holds up to the name being completed, and the start of that name.
    struct Stem {
      std::string_view kept;
      std::string_view stem;
    };

    // Completes the label of a machine: one that starts so gets its colon, several get the
    // start they share and are listed. False when no label starts so.
    bool completeMachine(View& view, const Context& context, const Stem& typed) {
      Text listed{view.memory};
      std::string_view shared;
      std::size_t count = 0;

      for (const auto& machine : context.machines) {
        if (!machine.label.starts_with(typed.stem) || machine.label.empty()) {
          continue;
        }

        const std::span common{shared};
        const auto same = std::ranges::mismatch(common, machine.label).in1 - common.begin();

        shared = count++ == 0 ? machine.label : shared.substr(0, static_cast<std::size_t>(same));
        ds::formatTo(listed, "{}:  ", machine.label);
      }

      if (count == 0) {
        return false;
      }

      view.completion.assign(typed.kept);
      view.completion.append(shared);
      if (count == 1) {
        view.completion.push(':');
        say(view, {});
      } else {
        say(view, listed.view());
      }

      ++view.completed;
      ++view.revision;
      return true;
    }

    // The names the command line takes, as `<Tab>` completes them.
    constexpr ds::Array<std::string_view, 33> command_names{
        "cancel",
        "cd",
        "changes",
        "close",
        "commit",
        "e",
        "e!",
        "edit",
        "follow",
        "help",
        "machine",
        "marks",
        "only",
        "panes",
        "pin",
        "q",
        "q!",
        "qa",
        "quit",
        "review",
        "scope",
        "sp",
        "split",
        "touched",
        "tree",
        "vs",
        "vsplit",
        "w",
        "w!",
        "wa",
        "wq",
        "worktrees",
        "write",
    };

    // Completes the name of a command: the one name that starts so, with a space after it, or
    // the names that do, listed.
    void completeName(View& view, std::string_view stem) {
      Text listed{view.memory};
      std::string_view only;
      std::size_t count = 0;

      for (const auto name : command_names) {
        if (name.starts_with(stem)) {
          only = name;
          ++count;
          ds::formatTo(listed, "{}{}", listed.empty() ? "" : "  ", name);
        }
      }

      if (count == 0) {
        say(view, "No command starts with that", Tone::error);
        return;
      }

      if (count != 1) {
        say(view, listed.view());
        return;
      }

      view.completion.assign(only);
      view.completion.push(' ');
      say(view, {});
      ++view.completed;
      ++view.revision;
    }

    // A message as it is meant: without the quotes a shell would take off around it.
    constexpr std::string_view unquoted(std::string_view text) noexcept {
      const bool quoted = text.size() >= 2 && (text.front() == '"' || text.front() == '\'') && text.back() == text.front();

      if (quoted) {
        text.remove_prefix(1);
        text.remove_suffix(1);
      }

      return text;
    }

    Action command(View& view, State& state, const Context& context, std::string_view line) {
      line.remove_prefix(std::min(line.find_first_not_of(" :"), line.size()));
      while (line.ends_with(' ')) {
        line.remove_suffix(1);
      }

      const Typed typed{.name = line.substr(0, line.find(' ')), .argument = argumentOf(line)};

      if (typed.name.empty()) {
        return {};
      }

      if (const auto done = plainCommand(view, state, context, typed.name)) {
        return *done;
      }

      if (const auto done = goCommand(view, state, context, typed)) {
        return *done;
      }

      if (typed.name == "commit") {
        if (typed.argument.empty()) {
          say(view, "A commit needs a message: :commit Describe the change", Tone::error);
          return {};
        }

        view.text.assign(unquoted(typed.argument));
        if (view.text.empty()) {
          say(view, "A commit needs a message: :commit Describe the change", Tone::error);
          return {};
        }

        return {.kind = ActionKind::commit, .machine = windowAt(view.windows, view.current).machine};
      }

      if (typed.name == "machine") {
        machineCommand(view, context, typed.argument);
        return changed(view);
      }

      if (typed.name == "cancel" && !typed.argument.empty()) {
        if (const auto number = numberOf(typed.argument); number && *number != 0) {
          cancelTransfer(view, *number);
        } else {
          say(view, "cancel takes the number of a transfer, or none for the last", Tone::error);
        }

        return changed(view);
      }

      if (typed.name == "cd") {
        ++view.revision;
        return cdCommand(view, context, typed.argument);
      }

      if (typed.name == "scope") {
        if (const auto scope = scopeNamed(typed.argument)) {
          setScope(view, state, context, *scope);
        } else {
          say(view, "scope pane, workspace or machine", Tone::error);
        }

        return changed(view);
      }

      if (lineCommand(view, state, context, typed.name)) {
        return changed(view);
      }

      if (!showCommand(view, state, context, typed.name)) {
        report(view, Tone::error, "E492: Not an editor command: {}", typed.name);
      }

      return changed(view);
    }

  }

  void open(View& view, const State& state, const Context& context, std::uint64_t machine) {
    view.open = true;
    view.mode = Mode::normal;
    clear(view.keys);
    if (view.windows.empty()) {
      auto& made = view.windows.push(ds::makeBox<Window>(view.memory, view.memory)).getMut();

      made.machine = machine;
      view.current = 0;
    }

    say(view, {});
    static_cast<void>(follow(view, context, machine));
    rebuild(view, state, context, machine);
  }

  bool reveal(View& view, const State& state, const Context& context, const Revealed& revealed) {
    const bool named = !revealed.path.empty();
    const auto slash = revealed.path.rfind('/');
    if (named && slash == std::string_view::npos) {
      return false;
    }

    // The directory of a file at the root is the root.
    const auto root = named ? revealed.path.substr(0, std::max<std::size_t>(slash, 1)) : revealed.directory;
    if (root.empty()) {
      return false;
    }

    if (!view.open) {
      open(view, state, context, context.host);
    } else if (view.mode != Mode::normal) {
      return false;
    }

    auto& window = windowAt(view.windows, view.current);

    // A file below where the window is stays in the tree it is part of: the window keeps its
    // root, and goes on following the pane when it did. One elsewhere fixes it at its directory.
    if (named && revealed.lens == Lens::tree && window.machine == context.host) {
      if (window.follow) {
        followPane(window, context);
      }

      if (window.root.view().starts_with('/') && within(revealed.path, window.root.view())) {
        window.lens = Lens::tree;
        window.filter.clear();
        unfoldTo(window, revealed.path);
        rebuildCurrent(view, state, context);
        return true;
      }
    }

    go(view, {.root = root, .selected = revealed.path});
    window.lens = revealed.lens;
    place(view, state, context, context.host);
    return true;
  }

  void close(View& view) noexcept {
    view.open = false;
    view.moving = false;
    view.mode = Mode::normal;
    clear(view.keys);
    ++view.revision;
  }

  tbc::val_a<std::string_view> textOf(tbc::ref_a<Roster> roster, Slice slice) noexcept {
    std::string_view text;

    if (slice.offset <= roster.text.size() && slice.size <= roster.text.size() - slice.offset) {
      text = roster.text;
      text.remove_prefix(slice.offset);
      text.remove_suffix(text.size() - slice.size);
    }

    return text;
  }

  tbc::val_a<std::string_view> labelOf(tbc::ref_a<Context> context, std::uint64_t id) noexcept {
    for (const auto& machine : context.machines) {
      if (machine.id == id) {
        return machine.label;
      }
    }

    return id == context.host ? context.machine : std::string_view{"another machine"};
  }

  namespace {

    // The number the window keeps the machine labelled `label` by: the one it runs on for no
    // label, and 0 for a machine it does not keep.
    std::uint64_t machineLabelled(const Context& context, std::string_view label) noexcept {
      for (const auto& machine : context.machines) {
        if (label.empty() ? machine.local : !machine.local && machine.label == label) {
          return machine.id;
        }
      }

      return 0;
    }

    // Whether the explorer has the mark `kept` is: of a letter in upper case there is one, and of
    // one in lower case one for each machine.
    bool hasMark(const View& view, const Place& kept) noexcept {
      return std::ranges::any_of(view.marks, [&](const Place& mark) {
        const bool there = mark.machine == kept.machine && mark.away.view() == kept.away.view();

        return mark.letter.view() == kept.letter.view() && (marksMachine(kept.letter.view()) || there);
      });
    }

    // The label a runtime keeps a place's machine by: none for the machine the window runs on.
    // Nothing for a machine the window no longer keeps, whose label it cannot say.
    tbc::val_a<ds::Option<std::string_view>> keptLabel(tbc::ref_a<Context> context, tbc::ref_a<Place> place) noexcept {
      if (place.machine == 0) {
        return place.away.view();
      }

      for (const auto& machine : context.machines) {
        if (machine.id == place.machine) {
          return machine.local ? std::string_view{} : machine.label;
        }
      }

      return ds::none;
    }

    // Whether a runtime takes the place, with `used` bytes of texts taken before it.
    bool keepable(const Place& place, std::string_view label, std::size_t used) noexcept {
      const auto bytes = label.size() + place.root.size() + place.selected.size();
      const bool sized = label.size() <= FileLimits::name_bytes && place.root.size() <= FileLimits::path_bytes && place.selected.size() <= FileLimits::path_bytes;

      return sized && !place.root.empty() && used + bytes <= FileLimits::places_bytes;
    }

  }

  void recall(View& view, State& state, const Context& context) {
    if (state.recall != Recall::answered) {
      return;
    }

    const bool had = !view.marks.empty() || !view.jumps.empty();
    const bool steps = view.jumps.empty();

    state.recall = Recall::taken;
    for (const auto& remembered : state.remembered) {
      Place place{view.memory};

      place.machine = machineLabelled(context, remembered.machine.view());
      if (place.machine == 0) {
        place.away.assign(remembered.machine.view());
      }

      place.root.assign(remembered.root.view());
      place.selected.assign(remembered.selected.view());
      if (remembered.letter == 0) {
        if (steps && view.jumps.size() < ViewLimits::jumps) {
          view.jumps.push(std::move(place));
        }

        continue;
      }

      place.letter.assign(std::string_view{&remembered.letter, 1});
      if (view.marks.size() < ViewLimits::marks && !hasMark(view, place)) {
        view.marks.push(std::move(place));
      }
    }

    if (steps) {
      view.jump = std::min<std::size_t>(state.remembered_jump, view.jumps.size());
    }

    state.remembered.clear();
    // What the explorer had before it read them is given to the runtime with them; what it
    // only read is what the runtime keeps already.
    ++view.places;
    if (!had) {
      view.places_kept = view.places;
    }

    ++view.revision;
  }

  bool configure(View& view, const ExplorerKeys& changes) {
    if (!rebind(view.keymap, changes)) {
      return false;
    }

    clear(view.keys);
    ++view.revision;
    return true;
  }

  bool unkept(const View& view) noexcept {
    return view.places != view.places_kept;
  }

  std::uint16_t keeping(tbc::mut_a<ds::Vec<KeptPlace, Memory>> places, tbc::ref_a<View> view, tbc::ref_a<Context> context) {
    std::size_t used = 0;

    places.clear();
    for (const auto& mark : view.marks) {
      const auto label = keptLabel(context, mark);
      if (!label || !keepable(mark, *label, used)) {
        continue;
      }

      used += label->size() + mark.root.size() + mark.selected.size();
      places.push({.letter = static_cast<Byte>(mark.letter.view().front()), .machine = *label, .root = mark.root.view(), .selected = mark.selected.view()});
    }

    // The newest steps that fit, counted back from the last.
    std::size_t first = view.jumps.size();

    while (first > 0) {
      const auto& step = view.jumps[first - 1];
      const auto label = keptLabel(context, step);
      if (!label || !keepable(step, *label, used)) {
        break;
      }

      used += label->size() + step.root.size() + step.selected.size();
      --first;
    }

    for (std::size_t index = first; index < view.jumps.size(); ++index) {
      const auto& step = view.jumps[index];

      places.push({.machine = keptLabel(context, step).valueOr({}), .root = step.root.view(), .selected = step.selected.view()});
    }

    return static_cast<std::uint16_t>(view.jump > first ? view.jump - first : 0);
  }

  void say(View& view, std::string_view text, Tone tone) {
    view.message.assign(runtime::utf8Prefix(text, ViewLimits::message_bytes));
    view.tone = tone;
  }

  void refuse(View& view, std::string_view text) {
    say(view, text, Tone::error);
    ++view.revision;
  }

  bool follow(View& view, const Context& context, std::uint64_t machine) {
    const auto target = followedOf(focusedPane(context));
    bool moved = false;

    for (auto& window : view.windows.viewMut()) {
      if (window->machine == machine && window->follow && (window->root.empty() || window->followed != context.focused || window->followed_cwd.view() != target)) {
        followPane(window.getMut(), context);
        moved = true;
      }
    }

    if (moved) {
      ++view.revision;
    }

    return moved;
  }

  void rebuild(View& view, const State& state, const Context& context, std::uint64_t machine) {
    for (auto& window : view.windows.viewMut()) {
      if (window->machine == machine) {
        buildWindow(window.getMut(), {.edits = view.edits, .transfers = view.transfers, .keymap = view.keymap}, state, context);
      }
    }

    ++view.revision;
  }

  namespace {

    // What became of a window `:e` took to a path no listing knew.
    enum class Opened : std::uint8_t {
      // Nothing yet, or a directory: the window is where it was sent.
      stays,
      // A file: it is chosen in its own directory.
      chosen,
      // Nothing is there: the window went back to where it was.
      returned,
    };

    // Settles such a window once its machine said what is at its root.
    Opened settleOpened(ds::Vec<Folds, Memory>& folds, Window& window, const State& state, std::uint64_t machine) {
      if (!window.opened || window.machine != machine || !window.root.view().starts_with('/')) {
        return Opened::stays;
      }

      const auto* root = find(state, window.root.view());
      if (root == nullptr || !root->listed) {
        return Opened::stays;
      }

      const auto* inspection = root->failed ? inspected(state, window.root.view()) : nullptr;
      if (root->failed && inspection == nullptr) {
        return Opened::stays;
      }

      window.opened = false;
      // A directory, read or not, is where the window was sent.
      if (inspection == nullptr || (!inspection->path.empty() && inspection->kind == FileKind::directory)) {
        return Opened::stays;
      }

      const bool nothing = inspection->path.empty();

      const Text asked{window.root.memory(), window.root.view()};

      if (nothing) {
        const Text root_before{window.root.memory(), window.back_root.view()};
        const Text selected_before{window.root.memory(), window.back_selected.view()};

        changeMachine(folds, window, window.back_machine);
        window.root.assign(root_before.view());
        window.selected.assign(selected_before.view());
      } else if (const Text before{window.root.memory(), window.back_root.view()}; window.back_machine == window.machine && before.view().starts_with('/') && within(asked.view(), before.view())) {
        // A file below where the window was is chosen there, in the tree, its directories
        // unfolded down to it.
        window.root.assign(before.view());
        for (auto slash = asked.view().find('/', before.view() == "/" ? 1 : before.size() + 1); slash != std::string_view::npos; slash = asked.view().find('/', slash + 1)) {
          add(window.expanded, asked.view().substr(0, slash));
        }

        window.selected.assign(asked.view());
        window.wanted.assign(asked.view());
      } else {
        window.root.assign(parentOf(asked.view()));
        window.selected.assign(asked.view());
      }

      window.cursor = 0;
      window.top = 0;
      window.built = Window::unbuilt;
      return nothing ? Opened::returned : Opened::chosen;
    }

  }

  void absorb(View& view, const State& state, const Context& context, std::uint64_t machine) {
    // What the runtime said of a file a change waits to know, and the directory `<Tab>` waits for.
    static_cast<void>(identify(view.edits, state, machine));
    for (std::size_t index = 0; index < view.windows.size(); ++index) {
      const Text asked{view.memory, view.windows[index]->root.view()};

      if (settleOpened(view.folds, view.windows.atMut(index).getMut(), state, machine) == Opened::returned) {
        report(view, Tone::error, "E: nothing is at {} on {}", asked.view(), context.machine);
        ++view.revision;
      }
    }

    if (!view.completing.empty() && view.completing_on == machine) {
      const Text line{view.memory, view.completing.view()};

      complete(view, state, context, line.view());
    }

    bool changed = false;

    for (auto& window : view.windows.viewMut()) {
      if (window->machine != machine) {
        continue;
      }

      // A preview that arrived changes no row but the ones a diff is unfolded below, and who
      // touched what changes the rows of its own lens alone: the chips of the others are read
      // again with what shows.
      const bool previewed = window->previewed != state.previews;
      const bool touched = window->touched != state.touches.revision;

      if (window->built != state.revision || window->reached != context.reach || (previewed && !window->diffs.empty()) || (touched && window->lens == Lens::touched)) {
        buildWindow(window.getMut(), {.edits = view.edits, .transfers = view.transfers, .keymap = view.keymap}, state, context);
        changed = true;
      } else if (previewed || touched) {
        window.getMut().previewed = state.previews;
        window.getMut().touched = state.touches.revision;
        changed = true;
      }
    }

    if (changed) {
      ++view.revision;
    }
  }

  namespace {

    // `kind` of `path`, when the cache of the machine lacks it and has not asked for it.
    tbc::val_a<ds::Option<Need>> lacking(const State& state, NeedKind kind, tbc::val_a<std::string_view> path) {
      const Need wanted{.kind = kind, .path = path};
      if (path.starts_with('/') && lacks(state, wanted)) {
        return wanted;
      }

      return ds::none;
    }

    // The listing, or the sizes, that the tree of a window lacks: of its root first, then of each
    // directory it unfolds below it.
    tbc::val_a<ds::Option<Need>> lackingBelow(tbc::ref_a<Window> window, const State& state, NeedKind kind) {
      if (auto wanted = lacking(state, kind, window.root.view())) {
        return wanted;
      }

      for (const auto& path : window.expanded) {
        if (!within(path.view(), window.root.view())) {
          continue;
        }

        if (auto wanted = lacking(state, kind, path.view())) {
          return wanted;
        }
      }

      return ds::none;
    }

    // The listings the windows of `machine` lack, or with `sizes` the sizes their trees do.
    tbc::val_a<ds::Option<Need>> treeNeed(tbc::ref_a<View> view, const State& state, std::uint64_t machine, bool sizes) {
      for (const auto& window : view.windows) {
        // Every lens that lists files reads the directories; the tree alone shows their sizes.
        const bool reads = sizes ? window->lens == Lens::tree : listsFiles(window->lens);
        if (window->machine != machine || !reads) {
          continue;
        }

        if (auto wanted = lackingBelow(*window, state, sizes ? NeedKind::sizes : NeedKind::listing)) {
          return wanted;
        }
      }

      return ds::none;
    }

    // The paths below the root that the filter of the window that takes the keys names, when its
    // runtime searches them. One search is kept, as one answer of git is.
    tbc::val_a<ds::Option<Need>> searchNeed(tbc::ref_a<View> view, const State& state, std::uint64_t machine) {
      if (!state.finds || view.current >= view.windows.size()) {
        return ds::none;
      }

      const auto& window = *view.windows[view.current];
      const Need wanted{.kind = NeedKind::search, .path = window.root.view(), .text = queryOf(window)};

      if (window.machine != machine || window.lens != Lens::tree || wanted.text.empty() || !lacks(state, wanted)) {
        return ds::none;
      }

      return wanted;
    }

    // What the runtime is asked of the files that changes name without a listing to know them by.
    tbc::val_a<ds::Option<Need>> identityNeed(tbc::ref_a<View> view, const State& state, std::uint64_t machine) {
      for (const auto& edit : view.edits) {
        if (!edit.unidentified || subjectMachine(edit) != machine) {
          continue;
        }

        if (auto wanted = lacking(state, NeedKind::inspection, subjectOf(edit))) {
          return wanted;
        }
      }

      return ds::none;
    }

    // What a root `:e` gave is, when its listing was refused: a file is no directory to list.
    tbc::val_a<ds::Option<Need>> openedNeed(tbc::ref_a<View> view, const State& state, std::uint64_t machine) {
      for (const auto& window : view.windows) {
        const auto* root = window->opened && window->machine == machine ? find(state, window->root.view()) : nullptr;
        if (root == nullptr || !root->listed || !root->failed) {
          continue;
        }

        if (auto wanted = lacking(state, NeedKind::inspection, window->root.view())) {
          return wanted;
        }
      }

      return ds::none;
    }

    // The directory a command line waits for to complete a path in it.
    tbc::val_a<ds::Option<Need>> completionNeed(tbc::ref_a<View> view, const State& state, std::uint64_t machine) {
      if (view.completing.empty() || view.completing_in.empty() || view.completing_on != machine) {
        return ds::none;
      }

      return lacking(state, NeedKind::listing, view.completing_in.view());
    }

    // The window of `machine` that git is asked about: the one that takes the keys when it is
    // on that machine, else the first that is; none when no window is.
    tbc::val_a<const Window*> windowOn(tbc::ref_a<View> view, std::uint64_t machine) noexcept {
      if (view.current < view.windows.size() && view.windows[view.current]->machine == machine) {
        return &view.windows[view.current].get();
      }

      for (const auto& window : view.windows) {
        if (window->machine == machine) {
          return &window.get();
        }
      }

      return nullptr;
    }

    // The window of `machine` on `lens` that git is asked about: the one that takes the keys when
    // it is one, else the first; none when no window is.
    tbc::val_a<const Window*> lensWindow(tbc::ref_a<View> view, std::uint64_t machine, Lens lens) noexcept {
      const auto lists = [&](const Window& window) {
        return window.machine == machine && window.lens == lens;
      };

      if (view.current < view.windows.size() && lists(*view.windows[view.current])) {
        return &view.windows[view.current].get();
      }

      for (const auto& window : view.windows) {
        if (lists(*window)) {
          return &window.get();
        }
      }

      return nullptr;
    }

    // The previews the windows of `machine` lack: of each selection, and of each diff unfolded.
    tbc::val_a<ds::Option<Need>> previewNeed(tbc::ref_a<View> view, const State& state, std::uint64_t machine) {
      for (const auto& window : view.windows) {
        if (window->machine != machine) {
          continue;
        }

        if (listsFiles(window->lens) && !window->rows.empty() && window->rows[window->cursor].kind != RowKind::added) {
          if (auto wanted = lacking(state, NeedKind::inspection, window->selected.view())) {
            return wanted;
          }
        }

        for (const auto& path : window->diffs) {
          if (auto wanted = lacking(state, NeedKind::inspection, path.view())) {
            return wanted;
          }
        }
      }

      return ds::none;
    }

  }

  tbc::val_a<ds::Option<Need>> need(tbc::ref_a<View> view, const State& state, std::uint64_t machine) {
    // A machine no window is on is asked only for what a command line completes of it.
    const auto* shows = windowOn(view, machine);
    const bool completes = !view.completing.empty() && view.completing_on == machine;
    if (shows == nullptr && !completes) {
      return ds::none;
    }

    // Where `~` is on the machine, once: a window may be waiting to go there.
    if (lacks(state, {.kind = NeedKind::home})) {
      return Need{.kind = NeedKind::home};
    }

    if (shows == nullptr) {
      return completionNeed(view, state, machine);
    }

    // What is typed is answered first: the filter, and the path a command line completes. Then
    // what each window lists, what git says, the previews, and the sizes last.
    if (auto wanted = searchNeed(view, state, machine)) {
      return wanted;
    }

    if (auto wanted = completionNeed(view, state, machine)) {
      return wanted;
    }

    if (auto wanted = treeNeed(view, state, machine, false)) {
      return wanted;
    }

    // What git says is asked for one window of the machine alone: the one that takes the keys,
    // or its first. One answer is kept of a machine: two of its windows in two repositories
    // would ask for theirs in turns, without end.
    if (auto wanted = lacking(state, NeedKind::changes, shows->root.view())) {
      return wanted;
    }

    // The worktrees of one window on their lens alone, for the same reason; and the review.
    if (const auto* listing = lensWindow(view, machine, Lens::worktrees)) {
      if (auto wanted = lacking(state, NeedKind::worktrees, listing->root.view())) {
        return wanted;
      }
    }

    if (const auto* listing = lensWindow(view, machine, Lens::review)) {
      if (auto wanted = lacking(state, NeedKind::review, listing->root.view())) {
        return wanted;
      }
    }

    if (auto wanted = openedNeed(view, state, machine)) {
      return wanted;
    }

    if (auto wanted = previewNeed(view, state, machine)) {
      return wanted;
    }

    if (auto wanted = identityNeed(view, state, machine)) {
      return wanted;
    }

    if (auto wanted = treeNeed(view, state, machine, true)) {
      return wanted;
    }

    // Last, who touched what: for the lens of it, and for the chips of the rows that list files.
    const bool lists = std::ranges::any_of(view.windows, [&](const ds::Box<Window, Memory>& window) {
      return window->machine == machine && listsFiles(window->lens);
    });

    if (lists && lacks(state, {.kind = NeedKind::touches})) {
      return Need{.kind = NeedKind::touches};
    }

    return ds::none;
  }

  namespace {

    // The command a line of the menu runs: the one its key runs.
    constexpr Command commandOf(MenuEntry entry) noexcept {
      switch (entry) {
      case MenuEntry::rule:
        return Command::none;
      case MenuEntry::hand:
        return Command::enter;
      case MenuEntry::open:
        return Command::open;
      case MenuEntry::mention:
        return Command::mention;
      case MenuEntry::rename:
        return Command::rename;
      case MenuEntry::new_file:
        return Command::create;
      case MenuEntry::new_directory:
        return Command::create_directory;
      case MenuEntry::cut:
      case MenuEntry::trash:
      case MenuEntry::drop_change:
        return Command::cut;
      case MenuEntry::copy:
        return Command::yank;
      case MenuEntry::paste:
        return Command::paste;
      case MenuEntry::copy_relative:
        return Command::yank_relative;
      case MenuEntry::shell_here:
        return Command::split_shell;
      case MenuEntry::change_directory:
        return Command::change_directory;
      case MenuEntry::window_here:
        return Command::split_here;
      case MenuEntry::diff:
        return Command::toggle_diff;
      case MenuEntry::stage:
        return Command::stage;
      case MenuEntry::unstage:
        return Command::unstage;
      case MenuEntry::discard:
        return Command::discard;
      case MenuEntry::new_window:
        return Command::split_vertical;
      case MenuEntry::write:
        return Command::write;
      }

      return Command::none;
    }

    void addLine(Menu& menu, MenuEntry entry, bool enabled = true) {
      if (menu.count < menu.items.size()) {
        menu.items.atMut(menu.count++) = {.entry = entry, .enabled = enabled};
      }
    }

    // The menu of a window, where no row is: what is added or put in its root.
    void fillWindow(Menu& menu, const View& view) {
      const bool tree = explorer::window(view).lens == Lens::tree;

      addLine(menu, MenuEntry::new_file, tree);
      addLine(menu, MenuEntry::new_directory, tree);
      addLine(menu, MenuEntry::paste, !view.yanked.empty());
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::new_window, view.windows.size() < ViewLimits::windows);
      addLine(menu, MenuEntry::write, !view.edits.empty());
    }

    // The menu of a row a change adds.
    void fillAdded(Menu& menu) {
      addLine(menu, MenuEntry::rename);
      addLine(menu, MenuEntry::drop_change);
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::write);
    }

    // The menu of an entry or of a changed path: toward the panes, the changes typed, where it
    // is, and what git does with it when it has changes.
    void fillRow(Menu& menu, const View& view, const State& state, const Context& context) {
      const auto& window = explorer::window(view);
      const auto& row = window.rows[window.cursor];
      const auto rows = range(view, window);
      const bool single = rows.first == rows.last;
      const bool tree = window.lens == Lens::tree;
      const auto* pane = focusedPane(context);
      const auto held = standing(state.repository, window.selected.view(), row.directory);

      addLine(menu, MenuEntry::hand);
      addLine(menu, MenuEntry::open, !row.directory);
      addLine(menu, MenuEntry::mention, std::ranges::contains(context.panes, PaneKind::agent, &PaneFact::kind));
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::rename, single && tree && (row.kind == RowKind::entry || row.kind == RowKind::match));
      addLine(menu, MenuEntry::new_file, tree);
      addLine(menu, MenuEntry::new_directory, tree);
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::cut);
      addLine(menu, MenuEntry::copy);
      addLine(menu, MenuEntry::paste, !view.yanked.empty());
      addLine(menu, MenuEntry::copy_relative);
      addLine(menu, MenuEntry::trash);
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::shell_here);
      addLine(menu, MenuEntry::change_directory, pane != nullptr && pane->kind == PaneKind::shell);
      addLine(menu, MenuEntry::window_here, view.windows.size() < ViewLimits::windows);
      if (held.staged != FileState::unchanged || held.unstaged != FileState::unchanged || held.below != 0) {
        addLine(menu, MenuEntry::rule);
        addLine(menu, MenuEntry::diff, !row.directory);
        addLine(menu, MenuEntry::stage);
        addLine(menu, MenuEntry::unstage);
        addLine(menu, MenuEntry::discard);
      }

      if (!view.edits.empty()) {
        addLine(menu, MenuEntry::rule);
        addLine(menu, MenuEntry::write);
      }
    }

    // The menu of a worktree: to go there, an editor or a shell on it, and its path.
    void fillWorktree(Menu& menu, const View& view, const Context& context) {
      const auto* pane = focusedPane(context);

      addLine(menu, MenuEntry::hand);
      addLine(menu, MenuEntry::open);
      addLine(menu, MenuEntry::mention, std::ranges::contains(context.panes, PaneKind::agent, &PaneFact::kind));
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::shell_here);
      addLine(menu, MenuEntry::change_directory, pane != nullptr && pane->kind == PaneKind::shell);
      addLine(menu, MenuEntry::window_here, view.windows.size() < ViewLimits::windows);
      addLine(menu, MenuEntry::rule);
      addLine(menu, MenuEntry::copy);
    }

    void closeMenu(View& view) noexcept {
      view.mode = view.menu.over;
      view.menu = {};
      ++view.revision;
    }

    // The line of the menu `step` lines from the current one that can be chosen, around its ends.
    void stepMenu(View& view, std::size_t step) noexcept {
      auto& menu = view.menu;

      for (std::size_t tried = 0; tried < menu.count; ++tried) {
        menu.current = (menu.current + step) % menu.count;
        if (menu.items[menu.current].entry != MenuEntry::rule && menu.items[menu.current].enabled) {
          break;
        }
      }

      ++view.revision;
    }

    Action runMenu(View& view, State& state, const Context& context, std::size_t line) {
      if (view.mode != Mode::menu || line >= view.menu.count) {
        return {};
      }

      const auto item = view.menu.items[line];
      if (item.entry == MenuEntry::rule || !item.enabled) {
        return {};
      }

      closeMenu(view);
      say(view, {});
      return run(view, state, context, {.command = commandOf(item.entry)});
    }

    // A key while the menu shows: it moves in it, runs its line, or closes it.
    Action menuKey(View& view, State& state, const Context& context, std::string_view key) {
      if (key == "j" || key == "<C-n>") {
        stepMenu(view, 1);
      } else if (key == "k" || key == "<C-p>") {
        stepMenu(view, view.menu.count - 1);
      } else if (key == "<CR>" || key == "l") {
        return runMenu(view, state, context, view.menu.current);
      } else if (key == "<Esc>" || key == "q" || key == "h") {
        closeMenu(view);
      }

      return {};
    }

    // Whether rows let go on `machine` are moved or copied there. On their own machine they move
    // unless a copy is asked for; to another they are copied unless a move is.
    PasteKind dropKind(std::span<const Yanked> dragged, std::uint64_t machine, const Drop& drop) noexcept {
      const bool across = std::ranges::any_of(dragged, [&](const Yanked& item) {
        return item.machine != machine;
      });

      if (across) {
        return drop.move ? PasteKind::move : PasteKind::copy;
      }

      return drop.copy ? PasteKind::copy : PasteKind::move;
    }

    // The directory that takes what is let go at `drop`: the row's own when it is one, the one a
    // file or a row a change adds is in, and the window's root for any other row or none.
    void dropDirectory(Text& directory, const View& view, const State& state, const Context& context, const Drop& drop) {
      const auto& window = *view.windows[drop.window];

      directory.assign(window.root.view());
      if (window.lens != Lens::tree || drop.row >= window.rows.size()) {
        return;
      }

      const auto& row = window.rows[drop.row];
      if (row.kind == RowKind::added) {
        if (const auto* edit = editOf(view, row)) {
          directory.assign(edit->path.view());
        }

        return;
      }

      if (row.kind != RowKind::entry && row.kind != RowKind::match) {
        return;
      }

      Text path{directory.memory()};

      pathOf(path, window, state, context, row);
      if (!path.empty()) {
        directory.assign(row.directory ? path.view() : parentOf(path.view()));
      }
    }

    // The row of the directory that holds the row `index`, in a tree.
    ds::Option<std::size_t> holderRow(const Window& window, std::size_t index) noexcept {
      const auto depth = window.rows[index].depth;

      while (index-- > 0) {
        const auto& row = window.rows[index];
        if (row.kind == RowKind::entry && row.directory && row.depth < depth) {
          return index;
        }
      }

      return ds::none;
    }

    // What moves is neither removed nor renamed where it was.
    void forget(Edits& edits, std::span<const Yanked> moved) {
      for (const auto& item : moved) {
        edits.retain([&](const Edit& edit) {
          return (edit.kind != EditKind::remove && edit.kind != EditKind::rename) || edit.machine != item.machine || edit.path.view() != item.path.view();
        });
      }
    }

  }

  namespace {

    // The answer to the question that waits. A yes to whether a copy of a file of another
    // machine is brought starts it; one to whether the last plan is taken back asks each machine
    // it changed to do so.
    Action answerQuestion(View& view, bool accepted) {
      const auto asked = std::exchange(view.asked, Asked::nothing);

      view.mode = Mode::normal;
      ++view.revision;
      switch (asked) {
      case Asked::nothing:
        break;
      case Asked::undo:
        if (!accepted) {
          say(view, "Left as it is");
          break;
        }

        view.awaited.clear();
        view.awaited.extend(view.wrote.view());
        view.written = {};
        say(view, {});
        return {.kind = ActionKind::undo};
      case Asked::bring:
        if (!accepted) {
          view.bringing.items.clear();
          say(view, "Not brought");
        } else if (const auto wanted = view.bringing.items.size(), started = bring(view); started == 0) {
          say(view, "Too many transfers wait: :cancel some first", Tone::error);
        } else if (started < wanted) {
          report(view, Tone::error, "Bringing {} of {}: too many transfers wait for the rest · :cancel stops them", started, wanted);
        } else if (started == 1) {
          say(view, "Bringing a copy · it is typed at the pane when it is whole · :cancel stops it");
        } else {
          report(view, Tone::info, "Bringing {} copies · each is typed at the pane when it is whole · :cancel stops them", started);
        }

        break;
      }

      return {};
    }

    // The answer to the plan of `:w`: a yes sends each runtime its part, and starts what the
    // window carries between machines.
    Action answerPlan(View& view, bool accepted) {
      view.mode = Mode::normal;
      ++view.revision;
      if (!accepted) {
        view.plan.clear();
        say(view, "Plan cancelled · the changes are still pending");
        return {};
      }

      send(view, true);

      const auto carried = carry(view);

      if (carried != 0) {
        // What is carried is no longer a change typed, which `u` would take back.
        view.history.clear();
        report(view, Tone::info, "{} file{} on the way between machines · :cancel stops {}", carried, carried == 1 ? "" : "s", carried == 1 ? "it" : "them");
      }

      // With nothing for a runtime to do, the plan ends here.
      if (view.awaited.empty()) {
        view.writing = false;
        view.plan.clear();
        return {};
      }

      return {.kind = ActionKind::apply, .overwrite = view.overwrite};
    }

  }

  namespace {

    // Whether a command only moves the selection, which a visual selection follows.
    constexpr bool moves(Command command) noexcept {
      return command == Command::down || command == Command::up || command == Command::top || command == Command::bottom || command == Command::half_page_down || command == Command::half_page_up || command == Command::next_match || command == Command::previous_match;
    }

  }

  Action press(View& view, State& state, const Context& context, KeyChord chord) {
    if (!view.open || view.windows.empty()) {
      return {};
    }

    const auto key = notation(chord);
    const auto text = key.view();

    if (view.mode == Mode::question) {
      return answerQuestion(view, text == "y" || text == "Y");
    }

    if (view.mode == Mode::plan) {
      // A yes applies it and a no leaves it: any other key is no answer, and the plan stays.
      const bool accepted = text == "y" || text == "Y";

      if (!accepted && text != "n" && text != "N" && text != "q" && text != "<Esc>") {
        return {};
      }

      return answerPlan(view, accepted);
    }

    if (view.mode == Mode::help) {
      view.mode = Mode::normal;
      ++view.revision;
      return {};
    }

    if (view.mode == Mode::menu) {
      return menuKey(view, state, context, text);
    }

    if (view.mode != Mode::normal && view.mode != Mode::visual) {
      return {};
    }

    const auto stroke = feed(view.keymap, view.keys, chord, view.mode == Mode::visual);

    ++view.revision;
    if (stroke.command == Command::none) {
      // Keys that name nothing say so, with the way to the ones that do.
      if (!stroke.unknown.view().empty()) {
        report(view, Tone::error, "{} does nothing here · {} shows the keys", stroke.unknown.view(), keysOf(view.keymap, Command::help));
      }

      return {};
    }

    say(view, {});

    const auto action = run(view, state, context, stroke);

    // A command of normal mode a selection borrowed ends the selection, unless it only moved.
    if (stroke.borrowed && view.mode == Mode::visual && !moves(stroke.command)) {
      leaveVisual(view);
    }

    return action;
  }

  void typed(View& view, const State& state, const Context& context, std::string_view text) {
    if (view.mode != Mode::search || view.windows.empty()) {
      return;
    }

    windowAt(view.windows, view.current).filter.assign(text);
    rebuildCurrent(view, state, context);
  }

  void step(View& view, const State& state, const Context& context, std::int64_t rows) {
    if (view.mode != Mode::search || view.windows.empty()) {
      return;
    }

    moveBy(windowAt(view.windows, view.current), state, context, rows);
    ++view.revision;
  }

  void climb(View& view, const State& state, const Context& context, const Climb& climbed) {
    if (climbed.window >= view.windows.size() || (view.mode != Mode::normal && view.mode != Mode::visual) || !climbed.directory.starts_with('/')) {
      return;
    }

    leaveVisual(view);
    view.current = climbed.window;
    if (windowAt(view.windows, view.current).root.view() != climbed.directory) {
      const Text from{view.memory, windowAt(view.windows, view.current).root.view()};
      const auto below = climbed.directory == "/" ? std::size_t{1} : climbed.directory.size() + 1;
      const bool under = within(from.view(), climbed.directory) && from.view().size() > below;

      // The directory it came down through is selected, as going up one selects it.
      go(view, {.root = climbed.directory, .selected = under ? from.view().substr(0, from.view().find('/', below)) : std::string_view{}});
    }

    rebuildCurrent(view, state, context);
  }

  Action submit(View& view, State& state, const Context& context, std::string_view text) {
    if (view.windows.empty()) {
      return {};
    }

    switch (view.mode) {
    case Mode::insert:
      endInsert(view, state, context, text);
      return {};
    case Mode::search:
      windowAt(view.windows, view.current).filter.assign(text);
      view.mode = Mode::normal;
      rebuildCurrent(view, state, context);
      return {};
    case Mode::command:
      view.mode = Mode::normal;
      view.completing.clear();
      view.completing_in.clear();
      return command(view, state, context, text);
    case Mode::normal:
    case Mode::visual:
    case Mode::plan:
    case Mode::help:
    case Mode::menu:
    case Mode::question:
      break;
    }

    return {};
  }

  std::uint64_t completedOn(const View& view, const Context& context, std::string_view line) {
    if (view.windows.empty()) {
      return context.host;
    }

    line.remove_prefix(std::min(line.find_first_not_of(" :"), line.size()));

    const auto typed = argumentOf(line);
    const auto colon = typed.find(':');
    const auto* named = colon == std::string_view::npos || !takesPath(line.substr(0, line.find(' '))) ? nullptr : machineNamed(context, typed.substr(0, colon));

    return named == nullptr ? window(view).machine : named->id;
  }

  namespace {

    // A path a command line names, to complete: the line, the path's part of it after the
    // label of a machine, the machine it is of, and the label alone when what is typed may be
    // the start of one.
    struct Completed {
      std::string_view line;
      std::string_view argument;
      std::uint64_t owner = 0;
      ds::Option<Stem> label;
      // Whether the command takes a file as it takes a directory: `:e` chooses one.
      bool files = false;
    };

    // The line waits for what `owner` is asked next: its home, with no directory, or `directory`.
    void awaitCompletion(View& view, const Completed& path, std::string_view directory) {
      view.completing.assign(path.line);
      view.completing_in.assign(directory);
      view.completing_on = path.owner;
    }

    // Completes the directory `path` names with what `state`, the cache of its machine, lists.
    void completePath(View& view, const State& state, const Context& context, const Completed& path) {
      // The line up to the last slash stays as it was typed; what follows it is completed.
      const auto slash = path.argument.rfind('/');
      const auto stem = path.argument.substr(slash == std::string_view::npos ? 0 : slash + 1);
      const auto above = slash == std::string_view::npos ? std::string_view{"."} : path.argument.substr(0, slash + 1);
      const bool here = path.owner == windowAt(view.windows, view.current).machine;
      // A path of another machine that starts nowhere starts at the home there, as the window
      // that goes to it does.
      Text from{view.memory, here || above.starts_with('/') || above.starts_with('~') ? std::string_view{} : std::string_view{"~/"}};
      Text directory{view.memory};

      from.append(above);
      resolve(directory, from.view(), windowAt(view.windows, view.current), context);
      // The home of a machine that has not said it yet is asked first, and the line waits.
      if (directory.view().starts_with('~')) {
        awaitCompletion(view, path, {});
        return;
      }

      const auto* listed = find(state, directory.view());
      const bool known = listed != nullptr && (listed->failed || listed->whole());
      Candidates found{.files = path.files};

      if (listed != nullptr && known) {
        gatherCandidates(found, *listed, stem);
      }

      if (found.count == 0 && path.label && completeMachine(view, context, *path.label)) {
        return;
      }

      if (!known) {
        // The runtime is asked for the directory, and the line is completed when it answers.
        awaitCompletion(view, path, directory.view());
        return;
      }

      if (found.count == 0) {
        say(view, path.files ? "Nothing there starts with that" : "No directory there starts with that", Tone::error);
        return;
      }

      view.completion.assign(path.line.substr(0, path.line.size() - stem.size()));
      view.completion.append(found.shared);
      if (found.count == 1) {
        // A directory is completed to be gone into; a file is the whole of what was meant.
        if (found.directory) {
          view.completion.push('/');
        }

        say(view, {});
      } else {
        report(view, Tone::info, "{}{}", found.names.view(), found.count > ViewLimits::candidates ? "…" : "");
      }

      ++view.completed;
      ++view.revision;
    }

  }

  void complete(View& view, const State& state, const Context& context, std::string_view line) {
    view.completing.clear();
    view.completing_in.clear();
    if (view.mode != Mode::command || view.windows.empty()) {
      return;
    }

    line.remove_prefix(std::min(line.find_first_not_of(" :"), line.size()));

    const auto typed = argumentOf(line);
    const auto name = line.substr(0, line.find(' '));

    if (name.size() == line.size()) {
      completeName(view, name);
      return;
    }

    if (!takesPath(name) && name != "machine") {
      return;
    }

    // What stands before a colon and a slash may be the start of a machine's label: `:machine`
    // takes nothing else, and a path does where no directory starts so.
    const auto colon = typed.find(':');
    const Stem label{.kept = line.substr(0, line.size() - typed.size()), .stem = typed};
    const bool labels = colon == std::string_view::npos && !typed.empty() && !typed.contains('/') && !typed.starts_with('~') && !typed.starts_with('.');

    if (name == "machine") {
      static_cast<void>(completeMachine(view, context, label));
      return;
    }

    // A path of another machine is completed by what that machine lists: with its cache, which
    // is the one given for a line that `completedOn` says is of it.
    const auto* named = colon == std::string_view::npos ? nullptr : machineNamed(context, typed.substr(0, colon));
    const auto owner = named == nullptr ? windowAt(view.windows, view.current).machine : named->id;
    if (owner == context.host) {
      // `:cd` goes to a directory alone; the others choose a file too.
      completePath(view, state, context, {.line = line, .argument = named == nullptr ? typed : typed.substr(colon + 1), .owner = owner, .label = labels ? ds::Option<Stem>{label} : ds::Option<Stem>{}, .files = name != "cd"});
    }
  }

  void cancel(View& view, const State& state, const Context& context) {
    if (view.windows.empty()) {
      return;
    }

    // A menu closes over what it opened on, selection and all.
    if (view.mode == Mode::menu) {
      closeMenu(view);
      return;
    }

    switch (view.mode) {
    case Mode::insert:
      // A new entry with no name yet is not added.
      if (view.inserting != 0) {
        const auto id = view.inserting;

        view.edits.retain([&](const Edit& edit) {
          return edit.id != id || !edit.name.empty();
        });

        view.inserting = 0;
      }

      break;
    case Mode::search:
      windowAt(view.windows, view.current).filter.clear();
      break;
    case Mode::plan:
      view.plan.clear();
      say(view, "Plan cancelled · the changes are still pending");
      break;
    case Mode::visual:
      leaveVisual(view);
      break;
    case Mode::command:
      view.completing.clear();
      view.completing_in.clear();
      break;
    case Mode::question:
      static_cast<void>(answerQuestion(view, false));
      break;
    case Mode::help:
    case Mode::menu:
    case Mode::normal:
      break;
    }

    view.mode = Mode::normal;
    clear(view.keys);
    rebuildCurrent(view, state, context);
  }

  void select(View& view, const State& state, const Context& context, const Pick& pick) {
    const auto window = pick.window;
    const auto row = pick.row;

    if (window >= view.windows.size() || view.mode == Mode::plan || view.mode == Mode::help || view.mode == Mode::menu) {
      return;
    }

    view.current = window;

    auto& chosen_window = windowAt(view.windows, view.current);
    if (row >= chosen_window.rows.size() || !selectable(chosen_window.rows[row].kind)) {
      ++view.revision;
      return;
    }

    if (pick.extend) {
      // From the selection up to the row, as a visual selection.
      chosen_window.anchor = chosen_window.anchor.valueOr(chosen_window.cursor);
      chosen_window.picked.clear();
      view.mode = Mode::visual;
    } else if (pick.toggle) {
      const auto picked = static_cast<std::uint32_t>(row);

      if (chosen_window.picked.empty()) {
        chosen_window.picked.push(static_cast<std::uint32_t>(chosen_window.cursor));
      }

      if (std::ranges::contains(chosen_window.picked, picked)) {
        chosen_window.picked.retain([&](std::uint32_t kept) {
          return kept != picked;
        });
      } else {
        chosen_window.picked.push(picked);
      }
    } else {
      leaveVisual(view);
    }

    choose(chosen_window, state, context, row);
    ++view.revision;
  }

  void click(View& view, const State& state, const Context& context, const Pick& pick) {
    const bool again = !pick.extend && !pick.toggle && pick.window == view.current && pick.window < view.windows.size() && window(view).cursor == pick.row;

    select(view, state, context, pick);
    if (!again || view.mode != Mode::normal || pick.row >= window(view).rows.size()) {
      return;
    }

    const auto row = window(view).rows[pick.row];

    if (row.kind == RowKind::entry && row.directory) {
      setExpanded(view, state, context, pick.row, !row.expanded);
      return;
    }

    // A file git says something of shows its diff below it, or hides it.
    const auto held = standing(state.repository, window(view).selected.view(), false);
    const bool changed = !held.ignored && (held.staged != FileState::unchanged || held.unstaged != FileState::unchanged);

    if (!row.directory && namesPath(row.kind) && changed) {
      toggleDiff(view, state, context);
    }
  }

  Action activate(View& view, State& state, const Context& context, const Pick& pick) {
    select(view, state, context, {.window = pick.window, .row = pick.row});
    if (pick.window >= view.windows.size() || pick.row >= windowAt(view.windows, view.current).rows.size() || view.mode != Mode::normal) {
      return {};
    }

    return run(view, state, context, {.command = Command::enter});
  }

  void toggle(View& view, const State& state, const Context& context, const Pick& pick) {
    select(view, state, context, {.window = pick.window, .row = pick.row});
    if (pick.window < view.windows.size() && pick.row < windowAt(view.windows, view.current).rows.size()) {
      setExpanded(view, state, context, pick.row, !windowAt(view.windows, view.current).rows[pick.row].expanded);
    }
  }

  void openMenu(View& view, const State& state, const Context& context, const Pick& pick) {
    if (view.mode == Mode::menu) {
      closeMenu(view);
    }

    if (pick.window >= view.windows.size() || (view.mode != Mode::normal && view.mode != Mode::visual)) {
      return;
    }

    const auto& asked = *view.windows[pick.window];
    const bool on_row = pick.row < asked.rows.size() && selectable(asked.rows[pick.row].kind);

    // A row outside the selection is selected first, as file managers do.
    if (on_row && (pick.window != view.current || !chosen(view, asked, pick.row))) {
      select(view, state, context, {.window = pick.window, .row = pick.row});
    } else if (pick.window != view.current) {
      leaveVisual(view);
      view.current = pick.window;
    }

    Menu menu{.over = view.mode};
    const auto& window = explorer::window(view);
    const auto kind = on_row ? window.rows[window.cursor].kind : RowKind::header;

    if (kind == RowKind::added) {
      fillAdded(menu);
    } else if (kind == RowKind::worktree) {
      fillWorktree(menu, view, context);
    } else if (namesPath(kind)) {
      fillRow(menu, view, state, context);
    } else {
      fillWindow(menu, view);
    }

    view.menu = menu;
    view.mode = Mode::menu;
    clear(view.keys);
    // On the first line that can be chosen.
    view.menu.current = view.menu.count - 1;
    stepMenu(view, 1);
  }

  Action chooseMenu(View& view, State& state, const Context& context, std::size_t line) {
    return runMenu(view, state, context, line);
  }

  std::size_t grab(View& view, const State& state, const Context& context, const Pick& pick) {
    view.dragged.clear();
    if (pick.window >= view.windows.size() || (view.mode != Mode::normal && view.mode != Mode::visual)) {
      return 0;
    }

    const auto& grabbed = *view.windows[pick.window];
    if (pick.row >= grabbed.rows.size()) {
      return 0;
    }

    // A row outside the selection is dragged alone, as file managers do.
    if (pick.window != view.current || !chosen(view, grabbed, pick.row)) {
      select(view, state, context, {.window = pick.window, .row = pick.row});
    }

    ds::Vec<Yanked, Memory> taken{view.memory};

    take(taken, view, state, context);
    view.dragged = std::move(taken);
    return view.dragged.size();
  }

  std::size_t bringIn(View& view, const Context& context, std::span<const std::string_view> paths) {
    const auto own = std::ranges::find(context.machines, true, &MachineFact::local);

    view.dragged.clear();
    if (own == context.machines.end() || (view.mode != Mode::normal && view.mode != Mode::visual)) {
      return 0;
    }

    for (const auto path : paths) {
      if (!path.starts_with('/') || path.size() > FileLimits::path_bytes || view.dragged.size() == ViewLimits::edits) {
        continue;
      }

      auto& item = view.dragged.push(Yanked{view.memory});

      item.machine = own->id;
      // A directory dragged in may end in a slash, which is no part of its name.
      item.path.assign(path.size() > 1 && path.ends_with('/') ? path.substr(0, path.size() - 1) : path);
    }

    return view.dragged.size();
  }

  Aim aim(const View& view, const State& state, const Context& context, const Drop& drop) {
    Aim result;

    if (view.dragged.empty() || drop.window >= view.windows.size()) {
      return result;
    }

    const auto& window = *view.windows[drop.window];
    Text directory{view.memory};

    dropDirectory(directory, view, state, context, drop);

    const Put where{.kind = dropKind(view.dragged.view(), window.machine, drop), .machine = window.machine, .directory = directory.view()};

    result.copy = where.kind == PasteKind::copy;
    result.count = static_cast<std::size_t>(std::ranges::count_if(view.dragged, [&](const Yanked& item) {
      return lands(item, where);
    }));

    if (window.lens == Lens::tree && drop.row < window.rows.size() && directory.view() != window.root.view()) {
      const auto& row = window.rows[drop.row];

      result.row = (row.kind == RowKind::entry || row.kind == RowKind::match) && row.directory ? ds::Option<std::size_t>{drop.row} : holderRow(window, drop.row);
    }

    return result;
  }

  void drop(View& view, const State& state, const Context& context, const Drop& drop) {
    ds::Vec<Yanked, Memory> landing{view.memory};

    if (drop.window >= view.windows.size()) {
      view.dragged.clear();
      return;
    }

    Text directory{view.memory};

    dropDirectory(directory, view, state, context, drop);

    const Put where{.kind = dropKind(view.dragged.view(), view.windows[drop.window]->machine, drop), .machine = view.windows[drop.window]->machine, .directory = directory.view()};

    for (auto& item : view.dragged.viewMut()) {
      if (lands(item, where)) {
        landing.push(std::move(item));
      }
    }

    view.dragged.clear();
    ++view.revision;
    if (landing.empty()) {
      say(view, "It is there already, or a directory would go into itself: nothing dropped", Tone::error);
      return;
    }

    if (view.edits.size() + landing.size() > ViewLimits::edits) {
      say(view, "Too many changes not written: :w first", Tone::error);
      return;
    }

    remember(view.history, view.edits, view.memory);
    leaveVisual(view);
    view.current = drop.window;
    if (where.kind == PasteKind::move) {
      forget(view.edits, landing.view());
    }

    put(view.edits, view.next_edit, {.items = landing.view(), .kind = where.kind, .machine = where.machine, .directory = directory.view()});

    auto& window = windowAt(view.windows, view.current);

    window.lens = Lens::tree;
    window.filter.clear();
    if (directory.view() != window.root.view()) {
      add(window.expanded, directory.view());
    }

    report(view, Tone::info, "{} to {} into {} · :w shows the plan", landing.size(), where.kind == PasteKind::move ? "move" : "copy", baseOf(directory.view()));
    // The window the rows left shows what the one that took them does.
    rebuild(view, state, context, where.machine);
  }

  void release(View& view) noexcept {
    view.dragged.clear();
  }

  Action hand(View& view, const State& state, const Context& context, std::uint64_t pane) {
    const bool dragging = !view.dragged.empty();
    const auto taker = std::ranges::find(context.panes, pane, &PaneFact::id);

    view.dragged.clear();
    if (!dragging || taker == context.panes.end() || view.windows.empty()) {
      return {};
    }

    // A path of this machine names nothing where the pane is: a copy brought there would, as
    // Enter asks. An editor edits where the file is.
    if (windowAt(view.windows, view.current).machine != context.shown) {
      if (taker->kind == PaneKind::editor || !askToBring(view, state, context, *taker)) {
        report(view, Tone::error, "It is on {} and the pane on {}: gf opens it there, yy copies where it is", context.machine, labelOf(context, context.shown));
      }

      ++view.revision;
      return {};
    }

    gather(view, state, context, taker->kind == PaneKind::editor);
    leaveVisual(view);
    ++view.revision;
    if (view.paths.empty()) {
      return {};
    }

    if (taker->kind == PaneKind::editor) {
      return {.kind = ActionKind::open, .pane = taker->id, .machine = windowAt(view.windows, view.current).machine};
    }

    typeFor(view, context, *taker, taker->kind == PaneKind::agent ? std::string_view{"@"} : std::string_view{});
    return {.kind = taker->kind == PaneKind::agent ? ActionKind::mention : ActionKind::insert, .pane = taker->id};
  }

  void pin(View& view, bool pinned) noexcept {
    view.pinned = pinned;
    // It takes the keys as it moves: the one who moved it is in it.
    view.focused = true;
    ++view.revision;
  }

  namespace {

    // FNV-1a, a step at a time: enough to tell one set of windows from the one before it.
    constexpr std::uint64_t mark_seed = 14695981039346656037ULL;
    constexpr std::uint64_t mark_prime = 1099511628211ULL;

    constexpr void mix(std::uint64_t& mark, std::uint64_t value) noexcept {
      constexpr unsigned byte_bits = 8;
      constexpr std::uint64_t byte_mask = 0xff;

      for (unsigned shift = 0; shift < sizeof(value) * byte_bits; shift += byte_bits) {
        mark = (mark ^ ((value >> shift) & byte_mask)) * mark_prime;
      }
    }

    constexpr void mix(std::uint64_t& mark, std::string_view text) noexcept {
      for (const auto character : text) {
        mark = (mark ^ static_cast<unsigned char>(character)) * mark_prime;
      }

      mix(mark, text.size());
    }

  }

  std::size_t keptWindows(tbc::mut_a<KeptWindows> windows, tbc::ref_a<View> view, tbc::ref_a<Context> context) noexcept {
    std::size_t count = 0;

    for (const auto& window : view.windows) {
      if (count == windows.size()) {
        break;
      }

      windows.atMut(count++) = {
          .machine = window->machine == context.host ? std::string_view{} : labelOf(context, window->machine),
          .root = window->root.view(),
          .selected = window->selected.view(),
          .lens = window->lens,
          .sort = window->sort,
          .scope = window->scope,
          .follow = window->follow,
          .hidden = window->hidden,
          .ignored = window->ignored,
      };
    }

    return count;
  }

  std::uint64_t keptMark(const View& view) noexcept {
    auto mark = mark_seed;

    mix(mark, view.current);
    mix(mark, static_cast<std::uint64_t>(view.side_by_side));
    for (const auto& window : view.windows) {
      constexpr unsigned flag_bits = 8;
      const auto listing = (static_cast<std::uint64_t>(std::to_underlying(window->lens)) << (2 * flag_bits)) | (static_cast<std::uint64_t>(std::to_underlying(window->sort)) << flag_bits) | std::to_underlying(window->scope);
      const auto flags = (static_cast<std::uint64_t>(window->follow) << 2U) | (static_cast<std::uint64_t>(window->hidden) << 1U) | static_cast<std::uint64_t>(window->ignored);

      mix(mark, window->machine);
      mix(mark, window->root.view());
      mix(mark, listing);
      mix(mark, flags);
    }

    return mark;
  }

  void restore(View& view, const Context& context, const ExplorerLayout& layout) {
    view.windows.clear();
    for (const auto& kept : layout.windows) {
      if (view.windows.size() == ViewLimits::windows) {
        break;
      }

      auto& window = view.windows.push(ds::makeBox<Window>(view.memory, view.memory)).getMut();
      // No label is the host; a label no machine has is 0, as `machineNamed` finds none for it.
      const auto* named = machineNamed(context, kept.machine);
      const auto known = named == nullptr ? std::uint64_t{0} : named->id;
      const auto machine = kept.machine.empty() ? context.host : known;
      // A place on a machine this window does not keep is no place it can show.
      const bool placed = machine != 0 && kept.root.starts_with('/');

      window.machine = machine == 0 ? context.host : machine;
      window.lens = kept.lens;
      window.sort = kept.sort;
      window.scope = kept.scope;
      window.hidden = kept.hidden;
      window.ignored = kept.ignored;
      window.follow = kept.follow || !placed;
      if (!placed) {
        continue;
      }

      const auto root = kept.root;

      window.root.assign(root);
      if (!within(kept.selected, root)) {
        continue;
      }

      // Every directory from the root down to the row selected is unfolded, to find it again.
      for (auto slash = kept.selected.find('/', root == "/" ? 1 : root.size() + 1); slash != std::string_view::npos; slash = kept.selected.find('/', slash + 1)) {
        add(window.expanded, kept.selected.substr(0, slash));
      }

      window.selected.assign(kept.selected);
      window.wanted.assign(kept.selected);
    }

    if (view.windows.empty()) {
      view.windows.push(ds::makeBox<Window>(view.memory, view.memory)).getMut().machine = context.host;
    }

    view.current = std::min<std::size_t>(layout.current, view.windows.size() - 1);
    view.side_by_side = layout.side_by_side;
    view.mode = Mode::normal;
    clear(view.keys);
    ++view.revision;
  }

  void focus(View& view, bool focused) noexcept {
    // Over the panes it has the keys while it shows.
    view.focused = focused || !view.pinned;
    ++view.revision;
  }

  bool toward(View& view, Side side) noexcept {
    if (view.windows.empty()) {
      return false;
    }

    // Its windows stand in a row or in a column; past the first and the last are the panes.
    const bool along = view.side_by_side ? side == Side::left || side == Side::right : side == Side::up || side == Side::down;
    const bool back = side == Side::left || side == Side::up;

    if (along && back && view.current > 0) {
      --view.current;
      ++view.revision;
      return true;
    }

    if (along && !back && view.current + 1 < view.windows.size()) {
      ++view.current;
      ++view.revision;
      return true;
    }

    return false;
  }

  std::uint32_t tall(RowKind kind) noexcept {
    return heightOf(kind);
  }

  void resize(View& view, const WindowRoom& shown) noexcept {
    if (shown.window < view.windows.size()) {
      auto& resized = view.windows.atMut(shown.window).getMut();

      resized.room = std::max(shown.room, RowHeights::entry);
      resized.page = 0;
      reveal(resized);
      ++view.revision;
    }
  }

  void scroll(View& view, const WindowRows& moved) noexcept {
    if (moved.window >= view.windows.size()) {
      return;
    }

    auto& scrolled = view.windows.atMut(moved.window).getMut();

    if (scrolled.rows.empty()) {
      return;
    }

    const auto last = static_cast<std::int64_t>(topFor(scrolled, scrolled.rows.size() - 1));

    scrolled.top = static_cast<std::size_t>(std::clamp<std::int64_t>(static_cast<std::int64_t>(scrolled.top) + moved.count, 0, last));
    scrolled.page = fitting(scrolled);
    ++view.revision;
  }

  namespace {

    // What the machine's cache had settled when the explorer last took it in.
    tbc::mut_a<Settled> seenOf(tbc::mut_a<ds::Vec<Settled, Memory>> seen, std::uint64_t machine) {
      for (auto& known : seen.viewMut()) {
        if (known.machine == machine) {
          return known;
        }
      }

      return seen.push({.machine = machine});
    }

    // Adds what a machine's runtime did with its part of the plan to what the others did.
    void count(Written& written, const State& state) noexcept {
      for (const auto& outcome : state.outcomes) {
        switch (outcome.outcome) {
        case FileOutcome::done:
          ++written.applied;
          break;
        case FileOutcome::renamed:
          ++written.applied;
          ++written.renamed;
          break;
        case FileOutcome::stale:
          ++written.stale;
          break;
        case FileOutcome::missing:
          ++written.missing;
          break;
        case FileOutcome::refused:
        case FileOutcome::failed:
          ++written.refused;
          break;
        }
      }

      written.undone = state.undone;
      written.undoable = written.undoable || state.undoable;
    }

  }

  void settle(View& view, const State& state, const Context& context, std::uint64_t machine) {
    auto& seen = seenOf(view.seen, machine);
    if (seen.count == state.settled) {
      return;
    }

    seen.count = state.settled;
    view.awaited.retain([&](std::uint64_t waited) {
      return waited != machine;
    });

    if (!state.error.view().empty()) {
      say(view, state.error.view(), Tone::error);
    } else if (!state.committed.empty() && state.outcomes.empty()) {
      report(view, Tone::info, "[{}] · committed by the runtime of {}", state.committed.view(), context.machine);
    } else {
      count(view.written, state);

      const auto text = outcomeText(view.written, view.awaited.size());

      say(view, text.view(), view.written.stale + view.written.missing + view.written.refused != 0 ? Tone::error : Tone::info);
      // The changes that were written on this machine are no longer pending.
      if (view.writing && !state.undone) {
        view.edits.retain([&](const Edit& edit) {
          return edit.machine != machine;
        });

        view.history.clear();
      }
    }

    // The plan ends once every machine it went to has answered.
    if (view.awaited.empty()) {
      view.writing = false;
      view.plan.clear();
    }

    rebuild(view, state, context, machine);
  }

  std::size_t operations(tbc::ref_a<View> view, std::uint64_t machine, tbc::mut_a<Operations> output) noexcept {
    std::size_t count = 0;

    for (const auto& step : view.plan) {
      // What comes from another machine is carried by the window, and is no operation of this one.
      if (step.machine != machine || step.source_machine != 0 || count == output.size()) {
        continue;
      }

      FileOperationKind kind = FileOperationKind::trash;

      switch (step.verb) {
      case PlanVerb::create:
        kind = step.directory ? FileOperationKind::create_directory : FileOperationKind::create_file;
        break;
      case PlanVerb::move:
        kind = FileOperationKind::move;
        break;
      case PlanVerb::copy:
        kind = FileOperationKind::copy;
        break;
      case PlanVerb::remove:
        kind = FileOperationKind::trash;
        break;
      case PlanVerb::restore:
        kind = FileOperationKind::restore;
        break;
      case PlanVerb::stage:
        kind = FileOperationKind::stage;
        break;
      case PlanVerb::unstage:
        kind = FileOperationKind::unstage;
        break;
      }

      output.atMut(count++) = {.kind = kind, .source = step.source.view(), .target = step.target.view(), .identity = step.identity};
    }

    return count;
  }

}
