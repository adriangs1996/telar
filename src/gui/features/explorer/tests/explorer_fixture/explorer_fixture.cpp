module;
#include <cctype>

module telar.gui.features.explorer.tests.explorer_fixture;

import std;
import telar.testing;
import telar.config.client;
import telar.gui.features.explorer;
import telar.gui.foundation.keys;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.review;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::gui::features::explorer::tests::explorer_fixture {

  Explorer::Explorer() {
    state.lists_worktrees = true;
    remote.lists_worktrees = true;
    disk.root = "/home/dev/telar";
    disk.branch = "lifetime-speed";
    disk.home = "/home/dev";
    changes = {
        {.path = ".github/", .unstaged = FileState::untracked},
        {.path = "docs/remote.md", .staged = FileState::added, .added = 20},
        {.path = "docs/usage.md", .unstaged = FileState::modified, .added = 12, .removed = 7},
        {.path = "out/", .unstaged = FileState::ignored},
    };
    far.root = "/home/ops/site";
    far.branch = "release";
    far.home = "/home/ops";
    far.files["/home/ops"] = {{"logs", true}, {"site", true}, {"deploy.sh", false, 300, 15}};
    far.files["/home/ops/logs"] = {{"app.log", false, 9000, 25}, {"db.log", false, 4000, 35}};
    far.files["/home/ops/site"] = {{"index.html", false, 700, 45}, {"latest", false, 0, 55, true}};
    far.files["/var/log"] = {{"syslog", false, 80000, 55}};
    far.changes = {{.path = "index.html", .unstaged = FileState::modified, .added = 3, .removed = 1}};
    // In the order the runtime lists: directories first, each group by name.
    files["/home/dev/telar"] = {{".github", true}, {"assets", true}, {"docs", true}, {"out", true}, {"src", true}, {".gitignore", false, 5, 10}, {"justfile", false, 8300, 20}, {"README.md", false, 5500, 30}};
    files["/home/dev/telar/docs"] = {{"images", true}, {"agents.md", false, 6500, 40}, {"remote.md", false, 6300, 50}, {"usage.md", false, 7739, 60}};
    files["/home/dev/telar/docs/images"] = {{"window.png", false, 2500000, 70}};
    files["/home/dev/telar/assets"] = {{"logo.svg", false, 6500, 80}};
    files["/home/dev/telar/src"] = {{"main.cpp", false, 900, 90}};
    files["/home/dev"] = {{"telar", true}, {"notes.txt", false, 12, 5}};
    sizes["/home/dev/telar"] = {{"assets", 6800000}, {"docs", 3800000}, {"src", 120000}, {".github", 4096}, {"out", 21000000000}};
    panes = {
        PaneFact{.id = 11, .number = 1, .kind = PaneKind::agent, .title = "Claude Code", .cwd = "/home/dev/telar"},
        PaneFact{.id = 12, .number = 2, .kind = PaneKind::editor, .title = "nvim", .cwd = "/home/dev/telar/src"},
        PaneFact{.id = 13, .number = 3, .kind = PaneKind::shell, .title = "zsh", .cwd = "/home/dev/telar/docs"},
    };
  }

  std::uint64_t Explorer::here() const {
    return view.windows.empty() ? machine : window(view).machine;
  }

  State& Explorer::cache(std::uint64_t of) {
    return of == box ? remote : state;
  }

  const State& Explorer::cache(std::uint64_t of) const {
    return of == box ? remote : state;
  }

  Disk& Explorer::diskOf(std::uint64_t of) {
    return of == box ? far : disk;
  }

  Context Explorer::context() const {
    return context(here());
  }

  void Explorer::enroll() const {
    const auto keep = [&](std::string_view piece) {
      const Slice slice{.offset = static_cast<std::uint32_t>(roster_text.size()), .size = static_cast<std::uint32_t>(piece.size())};

      roster_text += piece;
      return slice;
    };

    roster_text.clear();
    roster.clear();
    for (const auto& pane : panes) {
      roster.push_back({.machine = shown, .id = pane.id, .number = pane.number, .kind = pane.kind, .title = keep(pane.title), .cwd = keep(pane.cwd), .workspace = keep("telar"), .buffer = keep(pane.buffer)});
    }

    for (const auto& pane : apart) {
      roster.push_back({.machine = pane.machine, .id = pane.id, .number = pane.number, .kind = pane.kind, .title = keep(pane.title), .cwd = keep(pane.cwd), .workspace = keep(pane.workspace), .buffer = keep(pane.buffer), .state = keep(pane.state)});
    }
  }

  Context Explorer::context(std::uint64_t of) const {
    const auto& known = machines[of - 1];

    enroll();

    return {
        .panes = panes,
        .focused = focused,
        .workspace = "/home/dev/telar",
        .home = of == box ? std::string_view{far.home} : std::string_view{disk.home},
        .machine = known.label,
        .local = known.local,
        .now = now,
        .reach = known.reach,
        .host = of,
        .shown = shown,
        .machines = machines,
        .edited = {.text = edited_text, .files = edited},
        .roster = {.text = roster_text, .panes = roster},
    };
  }

  void Explorer::hold(std::uint64_t of, std::uint64_t pane, std::string_view path, bool modified) {
    edited.push_back({.machine = of, .pane = pane, .offset = static_cast<std::uint32_t>(edited_text.size()), .size = static_cast<std::uint32_t>(path.size()), .modified = modified});
    edited_text += path;
  }

  void Explorer::answer() {
    for (const auto& known : machines) {
      if (known.reach == Reach::answers) {
        answer(known.id);
      }
    }

    settle();
  }

  void Explorer::answer(std::uint64_t of) {
    auto& state = cache(of);
    auto& disk = diskOf(of);
    auto& files = disk.files;
    auto& sizes = disk.sizes;
    // A thing is asked for once: an explorer that asks without end fails here, not the runtime.
    const auto limit = requests + 256;

    while (const auto wanted = need(view, state, of)) {
      const auto request = ++requests;

      ++asked_of[of - 1];

      telar::testing::check(request < limit, "what was answered is not asked for again");
      const std::string path{wanted->path};

      asked(state, *wanted, request);
      switch (wanted->kind) {
      case NeedKind::listing: {
        const auto found = files.find(path);
        if (found == files.end()) {
          telar::testing::check(fail(state, RequestFailed{.request_id = request, .code = FailureCode::invalid_request, .message = "no such directory"}));
          break;
        }

        std::vector<DirectoryEntry> entries;

        for (const auto& listed : found->second) {
          entries.push_back({.name = listed.name, .kind = kindOf(listed), .directory = listed.directory, .size = listed.size, .identity = {.inode = 100 + entries.size(), .modified_seconds = listed.modified}});
        }

        telar::testing::check(receive(state, DirectoryContents{.request_id = request, .path = path, .total = static_cast<std::uint32_t>(entries.size()), .entries = entries}));
        break;
      }
      case NeedKind::sizes: {
        std::vector<DirectorySize> measured;

        for (const auto& [name, bytes] : sizes[path]) {
          measured.push_back({.name = name, .bytes = bytes, .complete = true});
        }

        telar::testing::check(receive(state, DirectorySizes{.request_id = request, .path = path, .sizes = measured}));
        break;
      }
      case NeedKind::changes: {
        // The machine that shows says so of any path, as its tests were written; the other one
        // only of what is below its repository.
        const bool inside = disk.repository && (of == machine || path.starts_with(disk.root));

        telar::testing::check(receive(state, RepositoryChanges{.request_id = request, .path = path, .root = inside ? std::string_view{disk.root} : std::string_view{}, .branch = disk.branch, .base = disk.base, .ahead = disk.ahead, .changes = inside ? std::span<const FileChange>{disk.changes} : std::span<const FileChange>{}}));
        break;
      }
      case NeedKind::inspection:
        // A path the disk lists as a directory, or that leads to one, is a directory, and one
        // said to be gone is nothing; any other is a file, as the tests of files were written.
        if (gone.contains(path)) {
          telar::testing::check(receive(state, FileInspection{.request_id = request}));
          break;
        }

        if (files.contains(path) || std::ranges::any_of(files, [&](const auto& listed) {
              return listed.first.starts_with(path + "/");
            })) {
          telar::testing::check(receive(state, FileInspection{.request_id = request, .path = path, .kind = FileKind::directory, .identity = {.inode = inspected_inode, .modified_seconds = 77}}));
          break;
        }

        telar::testing::check(receive(state, FileInspection{.request_id = request, .path = path, .size = 7739, .identity = {.inode = inspected_inode, .modified_seconds = 77}, .text = "# Usage\n", .commit = "31d2299b4000000000000000000000000000000f", .committed_seconds = 1794096000, .subject = "Describe the usage", .diff = path.ends_with("usage.md") ? std::string_view{"@@ -1,2 +1,2 @@\n-old\n+new\n context\n"} : std::string_view{}}));
        break;
      case NeedKind::search:
        telar::testing::check(receive(state, found(request, path, std::string{wanted->text}, true, of)));
        break;
      case NeedKind::home:
        telar::testing::check(receive(state, HomeLocated{.request_id = request, .path = disk.home}));
        break;
      case NeedKind::touches:
        telar::testing::check(receive(state, FileTouches{.request_id = request, .path = "/", .touches = disk.touches}));
        break;
      case NeedKind::worktrees: {
        const bool inside = disk.repository && path.starts_with(disk.root);

        telar::testing::check(receive(state, RepositoryWorktrees{.request_id = request, .path = path, .worktrees = inside ? std::span<const RepositoryWorktree>{disk.worktrees} : std::span<const RepositoryWorktree>{}}));
        break;
      }
      case NeedKind::review:
        if (!disk.repository || !path.starts_with(disk.root)) {
          telar::testing::check(fail(state, RequestFailed{.request_id = request, .code = FailureCode::invalid_request, .message = "not in a git repository"}));
          break;
        }

        telar::testing::check(receive(state, ReviewChangeSet{.request_id = request, .source = "uncommitted", .label = "uncommitted", .root = disk.root, .files = disk.review, .evidence = disk.evidence}));
        break;
      }

      settle();
    }
  }

  void Explorer::settle() {
    for (const auto& known : machines) {
      if (known.id == shown && follow(view, context(known.id), known.id)) {
        rebuild(view, cache(known.id), context(known.id), known.id);
      } else {
        absorb(view, cache(known.id), context(known.id), known.id);
      }
    }
  }

  bool Explorer::matches(std::string_view path, std::string_view query) {
    std::size_t next = 0;

    for (const char letter : path) {
      if (next < query.size() && std::tolower(static_cast<unsigned char>(letter)) == std::tolower(static_cast<unsigned char>(query[next]))) {
        ++next;
      }
    }

    return next == query.size();
  }

  void Explorer::gather(std::vector<std::pair<std::string, bool>>& paths, const std::string& directory, const std::string& prefix, std::string_view query, std::uint64_t of) const {
    const auto& files = of == box ? far.files : disk.files;
    const auto listed = files.find(directory);
    if (listed == files.end()) {
      return;
    }

    for (const auto& entry : listed->second) {
      const auto relative = prefix + entry.name;

      if (matches(relative, query)) {
        paths.emplace_back(relative, entry.directory);
      }

      if (entry.directory) {
        gather(paths, directory + "/" + entry.name, relative + "/", query, of);
      }
    }
  }

  PathResults Explorer::found(std::uint64_t request, const std::string& root, const std::string& query, bool complete, std::uint64_t of) {
    std::vector<std::pair<std::string, bool>> paths;

    gather(paths, root, {}, query, of);
    std::ranges::sort(paths);
    found_root = root;
    found_paths.clear();
    found_matches.clear();

    const auto whole = std::min(paths.size(), search_limit);
    const auto count = complete ? whole : whole / 2;

    for (std::size_t index = 0; index < count; ++index) {
      found_paths.push_back(paths[index].first);
    }

    for (std::size_t index = 0; index < count; ++index) {
      found_matches.push_back({.path = found_paths[index], .kind = paths[index].second ? PathKind::directory : PathKind::file});
    }

    return {.request_id = request, .root = found_root, .scanned = static_cast<std::uint32_t>(paths.size()), .complete = complete, .truncated = paths.size() > whole, .matches = found_matches};
  }

  void Explorer::start(bool unfolded) {
    open(view, state, context(machine), machine);
    if (!unfolded && !view.windows.empty()) {
      view.windows.atMut(view.current).getMut().expanded.clear();
    }

    answer();
  }

  Action Explorer::type(std::string_view keys) {
    Action last;

    for (std::size_t index = 0; index < keys.size();) {
      KeyChord chord{.key = KeyChord::Key::character};
      const auto close = keys[index] == '<' ? keys.find('>', index) : std::string_view::npos;

      if (close != std::string_view::npos) {
        const auto name = keys.substr(index, close - index + 1);

        if (name == "<CR>") {
          chord.key = KeyChord::Key::enter;
        } else if (name.ends_with("-CR>")) {
          chord.key = KeyChord::Key::enter;
          chord.modifiers = static_cast<unsigned>(name[1] == 'C' ? KeyChord::Modifier::control : name[1] == 'M' ? KeyChord::Modifier::alt
                                                                                             : name[1] == 'S'   ? KeyChord::Modifier::shift
                                                                                                                : KeyChord::Modifier::super);
        } else if (name == "<Esc>") {
          chord.key = KeyChord::Key::escape;
        } else if (name == "<BS>") {
          chord.key = KeyChord::Key::backspace;
        } else {
          chord.character = KeyCharacter::pack(static_cast<std::uint32_t>(name[3]));
          chord.modifiers = static_cast<unsigned>(name[1] == 'C' ? KeyChord::Modifier::control : name[1] == 'M' ? KeyChord::Modifier::alt
                                                                                                                : KeyChord::Modifier::super);
        }

        index = close + 1;
      } else {
        chord.character = KeyCharacter::pack(static_cast<std::uint32_t>(static_cast<unsigned char>(keys[index])));
        ++index;
      }

      last = press(view, cache(here()), context(), chord);
      answer();
    }

    return last;
  }

  Action Explorer::enter(std::string_view text) {
    const auto action = submit(view, cache(here()), context(), text);

    answer();
    return action;
  }

  std::vector<std::string> Explorer::names() const {
    std::vector<std::string> result;
    const auto& listed = window(view);

    for (std::size_t index = 0; index < listed.rows.size(); ++index) {
      const auto seen = look(view, cache(here()), context(), {.window = view.current, .row = index});
      if (listed.rows[index].kind == RowKind::note && seen.name.view().ends_with(left_out)) {
        continue;
      }

      result.push_back(std::string{seen.lead.view()} + std::string{seen.name.view()} + (seen.directory ? "/" : ""));
    }

    return result;
  }

  std::string Explorer::leftOut() const {
    const auto& listed = window(view);
    if (listed.rows.empty() || listed.rows[listed.rows.size() - 1].kind != RowKind::note) {
      return {};
    }

    const auto seen = look(view, cache(here()), context(), {.window = view.current, .row = listed.rows.size() - 1});

    return seen.name.view().ends_with(left_out) ? std::string{seen.name.view()} : std::string{};
  }

  std::string Explorer::selected() const {
    return std::string{window(view).selected.view()};
  }

  RowLook Explorer::row(std::string_view name) const {
    const auto& listed = window(view);

    for (std::size_t index = 0; index < listed.rows.size(); ++index) {
      const auto seen = look(view, cache(here()), context(), {.window = view.current, .row = index});
      if (seen.name.view() == name) {
        return seen;
      }
    }

    telar::testing::check(false, "the row is listed");
    return {};
  }

  std::size_t Explorer::at(std::string_view name) const {
    return at(name, view.current);
  }

  std::size_t Explorer::at(std::string_view name, std::size_t window_index) const {
    const auto& listed = *view.windows[window_index];

    for (std::size_t index = 0; index < listed.rows.size(); ++index) {
      if (look(view, cache(listed.machine), context(listed.machine), {.window = window_index, .row = index}).name.view() == name) {
        return index;
      }
    }

    telar::testing::check(false, "the row is listed");
    return 0;
  }

  void Explorer::click(std::string_view name) {
    select(view, cache(here()), context(), {.window = view.current, .row = at(name)});
    answer();
  }

}
