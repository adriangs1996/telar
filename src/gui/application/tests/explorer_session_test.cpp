#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>

import telar.testing;
import telar.client;
import telar.gui.application.tests.session_fixture;
import telar.gui.application;
import telar.gui.features.explorer;
import telar.gui.foundation.keys;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.nvim;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.base.ds;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

namespace {

  using telar::testing::check;
  using namespace telar;
  using namespace telar::gui;
  using namespace telar::gui::application::tests::session_fixture;

  namespace explorer = application::explorer;

  constexpr explorer::Host host{.machine = 1, .name = "macbook", .home = "/home/dev", .local = true};
  // Another machine the window keeps: what `~` is there, only its runtime says.
  constexpr explorer::Host far{.machine = 2, .name = "box", .home = {}, .local = false};
  constexpr std::string_view root = "/work/project";

  explorer::KeyChord key(char character) {
    explorer::KeyChord chord{.key = explorer::KeyChord::Key::character};

    chord.character = KeyCharacter::pack(static_cast<std::uint32_t>(static_cast<unsigned char>(character)));
    return chord;
  }

  explorer::KeyChord control(char character) {
    auto chord = key(character);

    chord.modifiers = static_cast<unsigned>(explorer::KeyChord::Modifier::control);
    return chord;
  }

  // A window that keeps two machines, as ui drives the explorer on it: the session of the one it
  // shows, whose first pane is in a directory, with the explorer open there; and the session of
  // another one, which is linked or away. The runtime that shows speaks `dialect`.
  struct Fixture {
    explicit Fixture(handshake::Dialect dialect = handshake::current_dialect) {
      openFirstPane(client, transport, dialect);
      openFirstPane(box, box_transport);
      deliver(client, PaneCwd{.pane_id = 1, .cwd = root});
      application::workbench::focusPane(client, 1);
      check(explorer::available(client) && explorer::available(box), "a runtime that answers for files opens the explorer");
      observe();
      {
        const auto around = explorer::around(scene);

        explorer::open(view, client.explorer, explorer::contextOf(around, host.machine), host.machine);
      }

      static_cast<void>(refresh());
    }

    // What the explorer reads around the files: the panes that show, and the two machines.
    void observe() {
      explorer::clear(scene);
      explorer::observe(scene, client, host.machine);
      explorer::observe(scene, host, client);
      if (linked) {
        explorer::observe(scene, far, box);
      } else {
        explorer::observe(scene, far);
      }
    }

    [[nodiscard]] std::uint64_t here() const {
      return view.windows[view.current]->machine;
    }

    [[nodiscard]] TestSession<SystemAllocator>& session(std::uint64_t machine) {
      return machine == far.machine ? box : client;
    }

    [[nodiscard]] const TestSession<SystemAllocator>& session(std::uint64_t machine) const {
      return machine == far.machine ? box : client;
    }

    // The sessions kept what their runtimes answered: the windows of each machine take it in.
    bool refresh() {
      observe();

      const auto around = explorer::around(scene);
      const auto before = view.revision;

      // Where the tab that shows has the explorer, first: as a pane of it, or not.
      stood = explorer::host(client, view, explorer::contextOf(around, host.machine));
      static_cast<void>(explorer::refresh(client, view, explorer::contextOf(around, host.machine)));
      if (linked) {
        static_cast<void>(explorer::refresh(box, view, explorer::contextOf(around, far.machine)));
      } else {
        explorer::absorb(view, away, explorer::contextOf(around, far.machine), far.machine);
      }

      return view.revision != before;
    }

    // What an action asks: of the panes, which are of the session that shows, and of each runtime.
    explorer::Effect finish(const explorer::Action& action) {
      const auto around = explorer::around(scene);
      bool sent = explorer::send(client, view, explorer::contextOf(around, host.machine), action);

      if (linked) {
        sent = explorer::send(box, view, explorer::contextOf(around, far.machine), action) && sent;
      }

      const auto effect = sent ? explorer::deliver(client, view, explorer::contextOf(around, host.machine), action) : explorer::Effect::none;

      static_cast<void>(refresh());
      return effect;
    }

    // Carries the files on their way a step further on both machines, as the window does when
    // a runtime answered.
    bool carry() {
      observe();

      const auto around = explorer::around(scene);
      bool changed = false;

      for (int pass = 0; pass < 2; ++pass) {
        changed = explorer::carry(client, view, explorer::contextOf(around, host.machine), now_ms) || changed;
        if (linked) {
          changed = explorer::carry(box, view, explorer::contextOf(around, far.machine), now_ms) || changed;
        }
      }

      now_ms += 10;
      return changed;
    }

    // The file of the box pasted on the machine that shows, and its plan accepted.
    void pasteFromBox(char taken) {
      list();
      settle();
      splitToBox();
      static_cast<void>(press(taken));
      static_cast<void>(press(taken));
      if (taken == 'd') {
        check(deliver(box, FileInspection{.request_id = box_transport.last<InspectFile>().request_id, .path = "/home/ops/deploy.sh", .size = 300}) == application::Change::explorer);
        static_cast<void>(refresh());
      }

      static_cast<void>(strike(control('w')));
      static_cast<void>(press('h'));
      static_cast<void>(press('p'));
      static_cast<void>(run("w"));
      check(view.mode == explorer::Mode::plan && view.plan.size() == 1 && view.plan[0].source_machine == far.machine && view.plan[0].machine == host.machine);
      static_cast<void>(press('y'));
      check(view.transfers.size() == 1 && !view.writing);
    }

    explorer::Effect press(char character) {
      return strike(key(character));
    }

    explorer::Effect strike(explorer::KeyChord chord) {
      observe();

      const auto around = explorer::around(scene);
      const auto action = explorer::press(view, session(here()).explorer, explorer::contextOf(around, here()), chord);

      return finish(action);
    }

    explorer::Effect submit(std::string_view text) {
      observe();

      const auto around = explorer::around(scene);
      const auto action = explorer::submit(view, session(here()).explorer, explorer::contextOf(around, here()), text);

      return finish(action);
    }

    // `:` and a command, as typed.
    explorer::Effect run(std::string_view command) {
      static_cast<void>(press(':'));
      return submit(command);
    }

    // `:pin` over the panes, and what the runtime answers it: a pane that is the explorer,
    // beside the first one.
    void pin() {
      static_cast<void>(run("pin"));

      const auto asked = transport.last<CreateExplorerPane>();

      check(deliver(client, PaneKindNotice{.pane_id = explorer_pane, .kind = PaneKind::explorer}) == application::Change::explorer);
      deliver(client, PaneOpened{.request_id = asked.request_id, .pane_id = explorer_pane, .location = asked.location, .created = true, .pane_generation = 1});
      static_cast<void>(refresh());
    }

    void typed(std::string_view text) {
      observe();

      const auto around = explorer::around(scene);

      explorer::typed(view, session(here()).explorer, explorer::contextOf(around, here()), text);
      static_cast<void>(refresh());
    }

    void complete(std::string_view line) {
      observe();

      const auto around = explorer::around(scene);

      explorer::complete(view, session(here()).explorer, explorer::contextOf(around, here()), line);
      static_cast<void>(refresh());
    }

    void cancel() {
      observe();

      const auto around = explorer::around(scene);

      explorer::cancel(view, session(here()).explorer, explorer::contextOf(around, here()));
      static_cast<void>(refresh());
    }

    // The runtime lists the directory: one below it, and a file.
    void list() {
      const auto listing = transport.last<ListDirectory>();
      const ds::Array<DirectoryEntry, 2> entries{{
          {.name = "src", .kind = FileKind::directory, .directory = true, .identity = {.inode = 2, .modified_seconds = 5}},
          {.name = "README.md", .kind = FileKind::file, .size = 120, .identity = {.inode = 3, .modified_seconds = 10}},
      }};

      check(listing.path == root && listing.skip == 0);
      check(deliver(client, DirectoryContents{.request_id = listing.request_id, .path = root, .total = 2, .entries = entries.view()}) == application::Change::explorer);
      check(refresh(), "what the runtime listed shows");
    }

    // The runtime of the machine that shows answers what else its window asked: no repository,
    // nothing to measure.
    void settle() {
      check(deliver(client, RepositoryChanges{.request_id = transport.last<QueryChanges>().request_id, .path = root}) == application::Change::explorer);
      check(deliver(client, DirectorySizes{.request_id = transport.last<MeasureDirectory>().request_id, .path = root}) == application::Change::explorer);
      static_cast<void>(refresh());
    }

    // A second window, on the other machine: its runtime says its home, and lists it.
    void splitToBox() {
      static_cast<void>(run("vs box:~"));
      check(deliver(box, HomeLocated{.request_id = box_transport.last<LocateHome>().request_id, .path = "/home/ops"}) == application::Change::explorer);
      static_cast<void>(refresh());

      const auto listing = box_transport.last<ListDirectory>();
      const ds::Array<DirectoryEntry, 1> entries{{{.name = "deploy.sh", .kind = FileKind::file, .size = 300, .identity = {.inode = 9, .modified_seconds = 15}}}};

      check(listing.path == "/home/ops");
      check(deliver(box, DirectoryContents{.request_id = listing.request_id, .path = "/home/ops", .total = 1, .entries = entries.view()}) == application::Change::explorer);
      check(deliver(box, RepositoryChanges{.request_id = box_transport.last<QueryChanges>().request_id, .path = "/home/ops"}) == application::Change::explorer);
      static_cast<void>(refresh());
    }

    [[nodiscard]] explorer::RowLook row(std::size_t index) const {
      return row(0, index);
    }

    [[nodiscard]] explorer::RowLook row(std::size_t window, std::size_t index) const {
      const auto around = explorer::around(scene);
      const auto machine = view.windows[window]->machine;

      return explorer::look(view, linked || machine == host.machine ? session(machine).explorer : away, explorer::contextOf(around, machine), {.window = window, .row = index});
    }

    [[nodiscard]] explorer::HeaderLook header(std::size_t window) const {
      const auto around = explorer::around(scene);
      const auto machine = view.windows[window]->machine;

      return explorer::header(view, session(machine).explorer, explorer::contextOf(around, machine), window);
    }

    [[nodiscard]] explorer::StatusLook status() const {
      const auto around = explorer::around(scene);

      return explorer::status(view, session(here()).explorer, explorer::contextOf(around, here()), view.current);
    }

    SystemAllocator memory;
    Transport transport;
    Transport box_transport;
    TestSession<SystemAllocator> client{memory, transport};
    TestSession<SystemAllocator> box{memory, box_transport};
    explorer::View view{client.memory};
    explorer::Scene scene{client.memory};
    // The pane the runtime makes for the explorer, and what the last refresh found of it.
    static constexpr std::uint64_t explorer_pane = 2;
    explorer::Stood stood = explorer::Stood::same;
    // The cache of a machine with no session: it holds nothing.
    explorer::State away{client.memory};
    bool linked = true;
    std::uint64_t now_ms = 1000;
  };

  void theWindowAsksForWhatItShowsAndKeepsTheAnswers() {
    Fixture fixture;
    auto& transport = fixture.transport;

    check(transport.count(ClientTag::list_directory) == 1 && transport.count(ClientTag::query_changes) == 1, "the directory and what git says of it are asked for at once");
    check(transport.count(ClientTag::locate_home) == 1, "and the home of the account, once");
    fixture.list();
    check(fixture.row(0).name.view() == "src" && fixture.row(0).directory && fixture.row(1).name.view() == "README.md");
    check(transport.last<MeasureDirectory>().path == root, "its directories are measured once they are listed");

    // git answers: the file changed.
    const ds::Array<FileChange, 1> changes{{{.path = "README.md", .unstaged = FileState::modified, .added = 2, .removed = 1}}};

    check(deliver(fixture.client, RepositoryChanges{.request_id = transport.last<QueryChanges>().request_id, .path = root, .root = root, .branch = "main", .changes = changes.view()}) == application::Change::explorer);
    check(fixture.refresh());
    check(fixture.row(1).unstaged == FileState::modified && fixture.header(0).branch.view() == "main");

    // The selection moves to the file: its preview is asked for, and its answer builds no row again.
    static_cast<void>(fixture.press('j'));

    const auto inspect = transport.last<InspectFile>();
    const auto built = fixture.view.windows[0]->built;

    check(inspect.path == "/work/project/README.md");
    check(deliver(fixture.client, FileInspection{.request_id = inspect.request_id, .path = inspect.path, .size = 120, .text = "# Read me\n"}) == application::Change::explorer);
    check(fixture.refresh(), "the preview shows");
    check(fixture.view.windows[0]->built == built && explorer::previewText(fixture.view, fixture.client.explorer) == "# Read me\n");
    check(!fixture.refresh(), "with nothing new the window is left as it is");
    check(fixture.box_transport.count(ClientTag::locate_home) == 0 && fixture.box_transport.count(ClientTag::list_directory) == 0, "a machine with no window is asked for nothing");
  }

  void whoTouchedWhatIsAskedOfAMachineWithAWindowAndAgainWhenAPaneStirs() {
    Fixture fixture;
    auto& transport = fixture.transport;

    check(transport.count(ClientTag::query_touches) == 1 && transport.last<QueryTouches>().path == "/", "every touch the runtime keeps, asked once the window lists files");
    check(fixture.box_transport.count(ClientTag::query_touches) == 0, "a machine with no window is not asked");
    fixture.list();

    const ds::Array<FileTouch, 1> touches{{{.path = "/work/project/README.md", .actor = TouchActor::agent, .provider = AgentProvider::claude, .pane_id = 1, .verb = "Edit", .seconds = 10}}};

    check(deliver(fixture.client, FileTouches{.request_id = transport.last<QueryTouches>().request_id, .path = "/", .touches = touches.view()}) == application::Change::explorer);
    check(fixture.refresh(), "the chips show");
    check(fixture.row(1).actor_count == 1 && fixture.row(1).actors[0].tone == explorer::ActorTone::claude);
    static_cast<void>(fixture.refresh());
    check(transport.count(ClientTag::query_touches) == 1, "what was answered is not asked again while no pane does anything");

    // The pane's shell runs a command: what it touched is asked of the runtime again.
    check(deliver(fixture.client, PaneForeground{.pane_id = 1, .name = "rg"}) == application::Change::model);
    static_cast<void>(fixture.refresh());
    check(transport.count(ClientTag::query_touches) == 2);
    check(fixture.box_transport.count(ClientTag::query_touches) == 0);
  }

  void aSessionWithNoExplorerAsksNothingOfWhoTouchedWhat() {
    SystemAllocator memory;
    Transport transport;
    TestSession client{memory, transport};

    openFirstPane(client, transport);
    static_cast<void>(deliver(client, PaneForeground{.pane_id = 1, .name = "rg"}));
    check(transport.count(ClientTag::query_touches) == 0 && !client.explorer.touches.stale, "a pane that stirs with no explorer asks nothing, and marks nothing to ask");
  }

  void aDirectoryTheRuntimeRefusesIsNotAskedForAgain() {
    Fixture fixture;
    auto& transport = fixture.transport;
    const auto listing = transport.last<ListDirectory>();

    check(deliver(fixture.client, RequestFailed{.request_id = listing.request_id, .code = FailureCode::invalid_request, .message = "This account may not read the directory"}) == application::Change::explorer);
    check(fixture.refresh());
    check(fixture.row(0).kind == explorer::RowKind::note, "the window says so where the entries would be");
    static_cast<void>(fixture.refresh());
    check(transport.count(ClientTag::list_directory) == 1);
  }

  void aPlanIsSentWholeAndTakenBack() {
    Fixture fixture;
    auto& transport = fixture.transport;

    fixture.list();
    fixture.settle();
    // The preview of the file the selection moves to.
    static_cast<void>(fixture.press('j'));
    check(deliver(fixture.client, FileInspection{.request_id = transport.last<InspectFile>().request_id, .path = "/work/project/README.md", .size = 120}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    static_cast<void>(fixture.press('d'));
    static_cast<void>(fixture.press('d'));
    check(fixture.row(1).removed && transport.count(ClientTag::change_files) == 0, "a change typed asks the runtime for nothing");
    static_cast<void>(fixture.run("w"));
    check(fixture.view.mode == explorer::Mode::plan && transport.count(ClientTag::change_files) == 0, "nor does the plan, until it is accepted");
    static_cast<void>(fixture.press('y'));

    const auto sent = transport.last<ChangeFiles>();
    const auto listings = transport.count(ClientTag::list_directory);

    check(!sent.overwrite && sent.operations.size() == 1 && sent.operations[0].kind == FileOperationKind::trash && sent.operations[0].source == "/work/project/README.md");
    check(sent.operations[0].identity.inode == 3 && sent.operations[0].identity.modified_seconds == 10, "with the file the listing named, for the runtime to check it is still that one");
    check(fixture.box_transport.count(ClientTag::change_files) == 0, "a machine the plan does not touch is sent nothing");

    const ds::Array<FileResult, 1> results{{{.outcome = FileOutcome::done, .path = "/work/project/README.md"}}};

    check(deliver(fixture.client, FilesChanged{.request_id = sent.request_id, .undoable = true, .results = results.view()}) == application::Change::explorer);
    check(fixture.refresh());
    check(fixture.view.edits.empty() && transport.count(ClientTag::list_directory) == listings + 1, "the changes are written, and the directory is read again");
    static_cast<void>(fixture.press('u'));
    static_cast<void>(fixture.press('y'));
    check(transport.count(ClientTag::undo_file_changes) == 1 && fixture.box_transport.count(ClientTag::undo_file_changes) == 0, "u with nothing typed takes the plan back, where it was written, once a yes says so");
  }

  void aFilterAsksTheRuntimeForThePathsBelowTheRoot() {
    Fixture fixture;
    auto& transport = fixture.transport;

    fixture.list();
    // The runtime answers what else the window asked, so it may ask for more.
    fixture.settle();
    static_cast<void>(fixture.press('/'));
    check(transport.count(ClientTag::find_paths) == 0, "an empty filter asks for nothing");
    fixture.typed("read");

    const auto first = transport.last<FindPaths>();

    check(first.root == root && first.query == "read" && first.kind == PathKindFilter::any && first.limit == FindPaths::maximum_limit && !first.refresh, "with the window's root, and for files and directories");
    fixture.typed("read");
    check(transport.count(ClientTag::find_paths) == 1, "the same text is not asked for twice");
    fixture.typed("readm");

    const auto second = transport.last<FindPaths>();

    check(transport.count(ClientTag::find_paths) == 2 && second.query == "readm" && second.request_id != first.request_id, "a letter more replaces the query in flight");

    const ds::Array<PathMatch, 1> found{{{.path = "README.md", .kind = PathKind::file, .change = PathChange::modified}}};

    check(deliver(fixture.client, PathResults{.request_id = first.request_id, .root = root, .scanned = 2, .complete = true, .matches = found.view()}) != application::Change::explorer, "the answer to the older query is not the explorer's");
    static_cast<void>(fixture.refresh());
    check(fixture.row(0).kind == explorer::RowKind::note, "and nothing of it shows");
    check(deliver(fixture.client, PathResults{.request_id = second.request_id, .root = root, .scanned = 2, .complete = false, .matches = found.view()}) == application::Change::explorer);
    check(fixture.refresh());
    check(fixture.row(0).kind == explorer::RowKind::match && fixture.row(0).name.view() == "README.md" && fixture.row(0).unstaged == FileState::modified);
    check(fixture.status().filter.view() == "/readm 1 …", "what it found so far, while the runtime still searches");
    check(deliver(fixture.client, PathResults{.request_id = second.request_id, .root = root, .scanned = 2, .complete = true, .matches = found.view()}) == application::Change::explorer);
    check(fixture.refresh() && fixture.status().filter.view() == "/readm 1");

    // `<Tab>` on a directory the window does not hold asks the runtime for it.
    fixture.cancel();
    static_cast<void>(fixture.press(':'));

    const auto listings = transport.count(ClientTag::list_directory);

    fixture.complete("e src/c");
    check(transport.count(ClientTag::list_directory) == listings + 1 && transport.last<ListDirectory>().path == "/work/project/src");
  }

  void aWindowOnAnotherMachineAsksThatMachineAlone() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();

    const auto listings = transport.count(ClientTag::list_directory);

    static_cast<void>(fixture.run("vs box:~"));
    check(fixture.view.windows.size() == 2 && fixture.here() == far.machine && fixture.view.windows[1]->loading, "the window waits to know where ~ is there");
    check(box_transport.count(ClientTag::locate_home) == 1 && box_transport.count(ClientTag::list_directory) == 0, "its runtime is asked for its home first, and for nothing below it yet");
    check(deliver(fixture.box, HomeLocated{.request_id = box_transport.last<LocateHome>().request_id, .path = "/home/ops"}) == application::Change::explorer);
    check(fixture.refresh());
    check(fixture.view.windows[1]->root.view() == "/home/ops" && box_transport.last<ListDirectory>().path == "/home/ops" && box_transport.last<QueryChanges>().path == "/home/ops");
    check(transport.count(ClientTag::list_directory) == listings, "the machine that shows is asked for nothing of it");

    const ds::Array<DirectoryEntry, 1> entries{{{.name = "deploy.sh", .kind = FileKind::file, .size = 300, .identity = {.inode = 9, .modified_seconds = 15}}}};

    check(deliver(fixture.box, DirectoryContents{.request_id = box_transport.last<ListDirectory>().request_id, .path = "/home/ops", .total = 1, .entries = entries.view()}) == application::Change::explorer);
    check(fixture.refresh());
    check(fixture.row(1, 0).name.view() == "deploy.sh" && fixture.row(0, 0).name.view() == "src", "each window lists its own machine");
    check(fixture.header(1).machine.view() == "box" && !fixture.header(1).local && fixture.header(0).machine.view() == "macbook" && fixture.header(0).local);

    // A machine that is away says so, and is sent nothing.
    const auto sent = box_transport.sent.size();

    fixture.linked = false;
    check(fixture.refresh() && fixture.row(1, 0).kind == explorer::RowKind::note && fixture.row(1, 0).name.view() == "this machine is not connected");
    check(box_transport.sent.size() == sent);
  }

  void onePlanIsSentToEachMachineItTouches() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();
    fixture.splitToBox();

    // A file removed on each machine, and one plan for both.
    static_cast<void>(fixture.press('d'));
    static_cast<void>(fixture.press('d'));
    check(deliver(fixture.box, FileInspection{.request_id = box_transport.last<InspectFile>().request_id, .path = "/home/ops/deploy.sh", .size = 300}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    static_cast<void>(fixture.strike(control('w')));
    static_cast<void>(fixture.press('h'));
    check(fixture.here() == host.machine);
    static_cast<void>(fixture.press('j'));
    check(deliver(fixture.client, FileInspection{.request_id = transport.last<InspectFile>().request_id, .path = "/work/project/README.md", .size = 120}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    static_cast<void>(fixture.press('d'));
    static_cast<void>(fixture.press('d'));
    static_cast<void>(fixture.run("w"));
    check(fixture.view.mode == explorer::Mode::plan && fixture.view.plan.size() == 2 && fixture.view.plan[0].machine != fixture.view.plan[1].machine);
    static_cast<void>(fixture.press('y'));

    const auto near = transport.last<ChangeFiles>();
    const auto remote = box_transport.last<ChangeFiles>();

    check(near.operations.size() == 1 && near.operations[0].source == "/work/project/README.md");
    check(remote.operations.size() == 1 && remote.operations[0].source == "/home/ops/deploy.sh" && remote.operations[0].identity.inode == 9, "each runtime is sent the operations on its own files");

    const ds::Array<FileResult, 1> results{{{.outcome = FileOutcome::done}}};

    check(deliver(fixture.client, FilesChanged{.request_id = near.request_id, .undoable = true, .results = results.view()}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    check(fixture.view.writing && fixture.view.message.view() == ":w · 1 of 1 applied by the runtime · 1 machine still to answer");
    check(deliver(fixture.box, FilesChanged{.request_id = remote.request_id, .undoable = true, .results = results.view()}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    check(!fixture.view.writing && fixture.view.edits.empty() && fixture.view.message.view() == ":w · 2 of 2 applied by the runtime · u takes it back", "one line counts what both did");
    static_cast<void>(fixture.press('u'));
    static_cast<void>(fixture.press('y'));
    check(transport.count(ClientTag::undo_file_changes) == 1 && box_transport.count(ClientTag::undo_file_changes) == 1, "u takes it back on every machine it touched");
  }

  void aFileOfAnotherMachineIsHandedOnlyThere() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();
    fixture.splitToBox();

    const auto typed = transport.sent.size();

    static_cast<void>(fixture.strike({.key = explorer::KeyChord::Key::enter}));
    check(fixture.view.mode == explorer::Mode::question && fixture.view.message.view() == "It is on box and the pane on macbook · bring a copy there? [y/N]");
    static_cast<void>(fixture.press('@'));
    check(transport.sent.size() == typed && fixture.view.open, "a path of another machine is not typed at a pane of this one, nor mentioned there");
    static_cast<void>(fixture.press('y'));
    check(fixture.press('y') == explorer::Effect::copy && fixture.view.text.view() == "box:/home/ops/deploy.sh", "yy copies where it is");

    // gf opens it in an editor of its machine, from the pane focused there.
    fixture.pin();
    static_cast<void>(fixture.press('g'));
    static_cast<void>(fixture.press('f'));
    check(box_transport.count(ClientTag::create_nvim_pane) == 1 && box_transport.last<CreateNvimPane>().files.size() == 1 && box_transport.last<CreateNvimPane>().files[0] == "/home/ops/deploy.sh");
    check(transport.count(ClientTag::create_nvim_pane) == 0 && transport.count(ClientTag::nvim_open) == 0 && fixture.view.open, "and in none of the machine that shows");

    // While that machine can open no editor, here with a pane still to be made, it says so.
    static_cast<void>(fixture.press('g'));
    check(fixture.press('f') == explorer::Effect::none && box_transport.count(ClientTag::create_nvim_pane) == 1);
    check(fixture.view.message.view() == "No editor opens on box: its runtime has none, or no tab to put it in");
  }

  // Rows chosen together open in one editor beside the focused pane, when the tab has none: a
  // second split would wait behind the first.
  void filesChosenTogetherOpenInOneEditor() {
    Fixture fixture;
    auto& transport = fixture.transport;
    const auto listing = transport.last<ListDirectory>();
    const ds::Array<DirectoryEntry, 2> entries{{
        {.name = "a.md", .kind = FileKind::file, .size = 1, .identity = {.inode = 4, .modified_seconds = 1}},
        {.name = "b.md", .kind = FileKind::file, .size = 1, .identity = {.inode = 5, .modified_seconds = 1}},
    }};

    check(deliver(fixture.client, DirectoryContents{.request_id = listing.request_id, .path = root, .total = 2, .entries = entries.view()}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    static_cast<void>(fixture.press('V'));
    static_cast<void>(fixture.press('j'));
    static_cast<void>(fixture.press('g'));
    static_cast<void>(fixture.press('f'));

    const auto editor = transport.last<CreateNvimPane>();

    check(transport.count(ClientTag::create_nvim_pane) == 1 && editor.files.size() == 2 && editor.files[0] == "/work/project/a.md" && editor.files[1] == "/work/project/b.md", "one editor, on both files");
  }

  void aWindowOnAnotherMachineOpensAShellInTheTabThatMachineHasInView() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();
    fixture.splitToBox();

    // `s` on a file of the box: its runtime is asked for the shell, where the file is, and the
    // one of the machine that shows for none.
    const auto here = transport.count(ClientTag::create_pane);
    const auto there = box_transport.count(ClientTag::create_pane);

    check(fixture.press('s') == explorer::Effect::closed, "it leaves the panes in view, as when the shell opens here");
    check(box_transport.count(ClientTag::create_pane) == there + 1 && box_transport.last<CreatePane>().launch.cwd == "/home/ops");
    check(transport.count(ClientTag::create_pane) == here, "and none on the machine that shows");
  }

  void theLensOfPanesListsEveryTabOfAMachineAndFocusesThem() {
    Fixture fixture;
    auto& client = fixture.client;

    fixture.list();
    fixture.settle();

    // The runtime of the machine that shows lists a pane of another tab, which the window
    // never showed: it has a program, and no directory the window knows.
    const auto first = client.focusedPane()->location;
    auto other = first;

    other.tab_id = first.tab_id + 6;

    const ds::Array entries{
        PaneListEntry{.pane_id = 1, .pane_generation = client.focusedPane()->generation, .location = first, .foreground = "zsh", .shell = true},
        PaneListEntry{.pane_id = 9, .pane_generation = 4, .location = other, .foreground = "htop"},
    };

    deliver(client, PaneList{.revision = 2, .entries = entries});
    fixture.observe();
    {
      const auto around = explorer::around(fixture.scene);
      const auto& roster = around.roster;

      check(roster.panes.size() == 3 && roster.panes[0].id == 1 && roster.panes[0].machine == host.machine && roster.panes[0].number == 1, "the panes the session holds, as their tab numbers them");
      check(roster.panes[1].id == 9 && roster.panes[1].number == 1 && features::explorer::textOf(roster, roster.panes[1].title) == "htop" && features::explorer::textOf(roster, roster.panes[1].cwd).empty(), "then the ones its runtime lists, first of their own tab");
      check(roster.panes[2].machine == far.machine, "and the ones of the other machine, which are its own");
    }

    static_cast<void>(fixture.press('4'));
    static_cast<void>(fixture.press('g'));
    static_cast<void>(fixture.press('t'));
    check(fixture.view.windows[0]->rows.size() == 2, "the lens lists the panes of every tab of the window's machine");
    static_cast<void>(fixture.press('j'));
    check(fixture.strike({.key = explorer::KeyChord::Key::enter}) == explorer::Effect::closed && client.focusedPane()->id == 9 && client.focusedPane()->location.tab_id == other.tab_id, "Enter focuses a pane of another tab, which comes into view");

    // A window on the other machine lists that machine's panes, and Enter focuses one there.
    fixture.observe();
    {
      const auto around = explorer::around(fixture.scene);

      explorer::open(fixture.view, client.explorer, explorer::contextOf(around, host.machine), host.machine);
    }

    static_cast<void>(fixture.refresh());
    fixture.splitToBox();
    static_cast<void>(fixture.press('4'));
    static_cast<void>(fixture.press('g'));
    static_cast<void>(fixture.press('t'));
    check(fixture.view.windows[fixture.view.current]->machine == far.machine && fixture.view.windows[fixture.view.current]->rows.size() == 1 && fixture.view.windows[fixture.view.current]->rows[0].kind == features::explorer::RowKind::pane, "the lens is not refused on another machine");

    const auto focused = client.focusedPane()->id;

    check(fixture.strike({.key = explorer::KeyChord::Key::enter}) == explorer::Effect::closed && fixture.box.focusedPane()->id == 1 && client.focusedPane()->id == focused, "and the focus is given by the session of the pane's machine");
  }

  void asAPaneItStaysAndAPaneTakesWhatIsDroppedOnIt() {
    Fixture fixture;
    auto& transport = fixture.transport;

    fixture.list();
    fixture.settle();
    static_cast<void>(fixture.press('j'));

    // Over the panes a file handed over closes it; as a pane of the tab it stays, with the keys.
    static_cast<void>(fixture.run("pin"));

    const auto asked = transport.last<CreateExplorerPane>();

    check(asked.layout.windows.size() == 1 && asked.layout.windows[0].machine.empty() && asked.layout.windows[0].root == root && asked.layout.windows[0].selected == "/work/project/README.md", "the runtime is asked for a pane with the windows it has");
    check(!fixture.view.pinned && fixture.view.open && explorer::standing(fixture.client) == 0, "and it stays over the panes until the pane is there");
    check(deliver(fixture.client, PaneKindNotice{.pane_id = Fixture::explorer_pane, .kind = PaneKind::explorer}) == application::Change::explorer);
    deliver(fixture.client, PaneOpened{.request_id = asked.request_id, .pane_id = Fixture::explorer_pane, .location = asked.location, .created = true, .pane_generation = 1});
    static_cast<void>(fixture.refresh());
    check(fixture.stood == explorer::Stood::taken && fixture.view.pinned && fixture.view.focused && fixture.view.host == Fixture::explorer_pane && explorer::standing(fixture.client) == Fixture::explorer_pane);
    check(fixture.view.windows[0]->selected.view() == "/work/project/README.md" && fixture.client.focusedPane()->id == Fixture::explorer_pane, "with the windows it had, and the focus of the tab");
    check(fixture.scene.pane_count == 1 && fixture.scene.focused == 1, "its own pane is none it hands a file to: the one that had the focus is");

    auto typed = transport.sent.size();

    check(fixture.strike({.key = explorer::KeyChord::Key::enter}) == explorer::Effect::none && fixture.view.open, "what it hands a pane does not close it");
    check(transport.inputSince(typed) == "README.md ");

    // A row dragged out of it and let go over the pane is typed there as Enter types it.
    fixture.observe();
    typed = transport.sent.size();
    {
      const auto around = explorer::around(fixture.scene);
      const auto context = explorer::contextOf(around, host.machine);

      check(explorer::grab(fixture.view, fixture.client.explorer, context, {.window = 0, .row = 1}) == 1);
      check(fixture.finish(explorer::hand(fixture.view, fixture.client.explorer, context, 1)) == explorer::Effect::none && fixture.view.open);
    }

    check(transport.inputSince(typed) == "README.md " && fixture.view.dragged.empty());

    // A second one is not asked for where one stands.
    const auto panes = transport.count(ClientTag::create_explorer_pane);

    // Over the panes again its pane closes, and the next file handed over closes it.
    static_cast<void>(fixture.run("pin"));
    check(transport.count(ClientTag::create_explorer_pane) == panes && transport.last<ClosePane>().pane_id == Fixture::explorer_pane);
    check(!fixture.view.pinned && fixture.view.host == 0 && fixture.view.open && fixture.view.focused && explorer::standing(fixture.client) == 0, "over the panes, with the windows it had");
    deliver(fixture.client, PaneExited{.pane_id = Fixture::explorer_pane});
    static_cast<void>(fixture.refresh());
    check(fixture.stood == explorer::Stood::same && fixture.view.open && fixture.strike({.key = explorer::KeyChord::Key::enter}) == explorer::Effect::closed && !fixture.view.open);
  }

  // The runtime keeps where the windows of an explorer pane are: a window that finds the pane in
  // the tab it shows stands there, and tells the runtime when they move.
  void anExplorerPaneIsTakenWithTheWindowsItsRuntimeKeeps() {
    Fixture fixture;
    auto& transport = fixture.transport;

    fixture.list();
    fixture.settle();
    explorer::close(fixture.view);

    // A pane of the tab is an explorer, as the runtime says of one a session was restored with.
    const ds::Array<ExplorerWindow, 2> kept{{
        {.root = root, .selected = "/work/project/README.md", .sort = ExplorerSort::size, .follow = false, .hidden = true},
        {.machine = "box", .root = "/home/ops", .lens = ExplorerLens::changes},
    }};

    check(application::workbench::splitExplorer(fixture.client, {.windows = kept.view().first(1)}));

    const auto asked = transport.last<CreateExplorerPane>();

    check(deliver(fixture.client, PaneKindNotice{.pane_id = Fixture::explorer_pane, .kind = PaneKind::explorer}) == application::Change::explorer);
    check(deliver(fixture.client, ExplorerKept{.pane_id = Fixture::explorer_pane, .layout = {.windows = kept.view(), .current = 1, .side_by_side = true}}) == application::Change::explorer);
    deliver(fixture.client, PaneOpened{.request_id = asked.request_id, .pane_id = Fixture::explorer_pane, .location = asked.location, .created = true, .pane_generation = 1});

    const auto told = transport.count(ClientTag::keep_explorer);

    static_cast<void>(fixture.refresh());
    check(fixture.stood == explorer::Stood::taken && fixture.view.open && fixture.view.pinned && fixture.view.host == Fixture::explorer_pane && fixture.view.windows.size() == 2 && fixture.view.current == 1 && fixture.view.side_by_side);
    check(fixture.view.windows[0]->machine == host.machine && fixture.view.windows[0]->root.view() == root && fixture.view.windows[0]->selected.view() == "/work/project/README.md" && fixture.view.windows[0]->sort == ExplorerSort::size && fixture.view.windows[0]->hidden && !fixture.view.windows[0]->follow);
    check(fixture.view.windows[1]->machine == far.machine && fixture.view.windows[1]->root.view() == "/home/ops" && fixture.view.windows[1]->lens == ExplorerLens::changes, "each window on the machine its label names");
    check(transport.count(ClientTag::keep_explorer) == told, "what the runtime said is nothing to tell it");

    // A window that moves is told; a row selected is not, until the keys leave the explorer.
    static_cast<void>(fixture.strike(control('w')));
    static_cast<void>(fixture.press('h'));
    check(transport.count(ClientTag::keep_explorer) == told + 1 && transport.last<KeepExplorer>().pane_id == Fixture::explorer_pane && transport.last<KeepExplorer>().layout.current == 0 && transport.last<KeepExplorer>().layout.windows[1].machine == "box");
    static_cast<void>(fixture.press('k'));
    static_cast<void>(fixture.press('j'));
    check(transport.count(ClientTag::keep_explorer) == told + 1 && fixture.view.windows[0]->selected.view() != transport.last<KeepExplorer>().layout.windows[0].selected, "the row moved, and nothing was said");
    application::workbench::focusPane(fixture.client, 1);
    static_cast<void>(fixture.refresh());
    check(!fixture.view.focused && fixture.view.open && transport.count(ClientTag::keep_explorer) == told + 2);
    check(transport.last<KeepExplorer>().layout.windows[0].selected == fixture.view.windows[0]->selected.view(), "with the row it was on");

    // The pane is closed from outside the explorer: it closes with it.
    deliver(fixture.client, PaneExited{.pane_id = Fixture::explorer_pane});
    static_cast<void>(fixture.refresh());
    check(fixture.stood == explorer::Stood::left && !fixture.view.open && !fixture.view.pinned && fixture.view.host == 0 && explorer::docked(fixture.client.explorer, Fixture::explorer_pane) == nullptr);
  }

  // The lens of worktrees asks git for them once a window shows it, and `gf` opens an editor on
  // one in a tab of its own that works there.
  void theWorktreesAreAskedForAndOpenedInAnEditorTab() {
    Fixture fixture;
    auto& transport = fixture.transport;

    fixture.list();
    fixture.settle();
    check(transport.count(ClientTag::query_worktrees) == 0, "git is not asked for them before a window shows them");
    static_cast<void>(fixture.run("worktrees"));

    const auto asked = transport.last<QueryWorktrees>();
    const ds::Array<RepositoryWorktree, 2> listed{{
        {.path = root, .branch = "main", .head = "31d2299b4000", .main = true},
        {.path = "/work/project-fix", .branch = "fix", .head = "8a1f00c2e911"},
    }};

    check(transport.count(ClientTag::query_worktrees) == 1 && asked.path == root, "the worktrees of the root's repository");
    check(deliver(fixture.client, RepositoryWorktrees{.request_id = asked.request_id, .path = root, .worktrees = listed.view()}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    check(fixture.row(0).note.view() == "main · here" && fixture.row(1).name.view() == "project-fix" && fixture.row(1).note.view() == "fix");

    static_cast<void>(fixture.press('j'));
    static_cast<void>(fixture.press('g'));
    static_cast<void>(fixture.press('f'));

    const auto editor = transport.last<CreateNvimPane>();

    check(transport.count(ClientTag::create_nvim_pane) == 1 && editor.new_tab && editor.cwd == "/work/project-fix" && editor.files.size() == 1 && editor.files[0] == "/work/project-fix", "an editor in a tab of its own, that works in the worktree");
    check(transport.count(ClientTag::query_worktrees) == 1, "what git answered is not asked again");
  }

  // A runtime older than the lens of worktrees is asked for none, and keeps a window on it as
  // one on the tree.
  void anOlderRuntimeListsNoWorktreesAndKeepsTheTree() {
    Fixture fixture{handshake::Dialect::cqp00016};
    auto& transport = fixture.transport;

    fixture.list();
    fixture.settle();
    static_cast<void>(fixture.run("worktrees"));
    check(transport.count(ClientTag::query_worktrees) == 0 && fixture.row(0).name.view() == "the runtime of this machine lists no worktrees");
    fixture.pin();
    check(fixture.view.windows[0]->lens == ExplorerLens::worktrees && transport.last<CreateExplorerPane>().layout.windows[0].lens == ExplorerLens::tree, "the runtime is told the tree");
  }

  bool same(std::span<const Byte> left, std::span<const Byte> right) {
    return std::ranges::equal(left, right);
  }

  void aFileIsCarriedFromOneMachineToTheOther() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.pasteFromBox('y');

    const std::string target{fixture.view.transfers[0].directory.view()};
    const std::vector<Byte> first(200, Byte{'a'});
    const std::vector<Byte> second(100, Byte{'b'});
    const std::string partial = target + "/.telar-partial-0011223344556677";

    check(transport.count(ClientTag::change_files) == 0 && box_transport.count(ClientTag::change_files) == 0, "no runtime is given the copy as an operation");
    static_cast<void>(fixture.carry());

    // The source is asked for a chunk of the file that was listed, and only for one.
    const auto read = box_transport.last<ReadFile>();

    check(read.path == "/home/ops/deploy.sh" && read.identity.inode == 9 && read.offset == 0 && read.limit == FileLimits::chunk_bytes);
    static_cast<void>(fixture.carry());
    check(box_transport.count(ClientTag::read_file) == 1 && transport.count(ClientTag::write_file) == 0, "one request is in flight");
    check(deliver(fixture.box, FileChunk{.request_id = read.request_id, .offset = 0, .size = 300, .end = false, .bytes = first}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    // What one runtime read the other is given to write, and the next chunk waits for it.
    const auto write = transport.last<WriteFile>();

    check(write.target == target + "/deploy.sh" && write.partial.empty() && write.offset == 0 && !write.parents && same(write.bytes, first));
    check(box_transport.count(ClientTag::read_file) == 1, "the next chunk is not read before this one is written");
    check(deliver(fixture.client, FileWritten{.request_id = write.request_id, .partial = partial, .size = 200}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto next = box_transport.last<ReadFile>();

    check(box_transport.count(ClientTag::read_file) == 2 && next.offset == 200 && transport.count(ClientTag::write_file) == 1);
    check(deliver(fixture.box, FileChunk{.request_id = next.request_id, .offset = 200, .size = 300, .end = true, .bytes = second}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto last = transport.last<WriteFile>();

    check(transport.count(ClientTag::write_file) == 2 && last.partial == partial && last.offset == 200 && same(last.bytes, second), "the bytes arrive in the order they were read");
    check(deliver(fixture.client, FileWritten{.request_id = last.request_id, .partial = partial, .size = 300}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    // Whole, it takes its name: a change of its own on that machine, which u takes back.
    const auto end = transport.last<EndFileWrite>();

    check(end.keep && !end.overwrite && !end.joins && end.partial == partial && end.target == target + "/deploy.sh" && box_transport.count(ClientTag::read_file) == 2);
    check(deliver(fixture.client, FileWriteEnded{.request_id = end.request_id, .outcome = FileOutcome::done, .path = target + "/deploy.sh"}) == application::Change::explorer);
    check(fixture.carry() && fixture.view.transfers[0].phase == explorer::TransferPhase::arrived && fixture.view.message.view() == "deploy.sh arrived");
    check(box_transport.count(ClientTag::change_files) == 0, "a copy leaves its original");
    static_cast<void>(fixture.press('u'));
    static_cast<void>(fixture.press('y'));
    check(transport.count(ClientTag::undo_file_changes) == 1 && box_transport.count(ClientTag::undo_file_changes) == 0, "u takes it back where it arrived");
  }

  void aDirectoryIsCarriedAsItsTreeADirectoryAndAFileAtATime() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();
    static_cast<void>(fixture.run("vs box:~"));
    check(deliver(fixture.box, HomeLocated{.request_id = box_transport.last<LocateHome>().request_id, .path = "/home/ops"}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());

    const ds::Array<DirectoryEntry, 1> home{{{.name = "logs", .kind = FileKind::directory, .directory = true, .identity = {.inode = 7, .modified_seconds = 3}}}};

    check(deliver(fixture.box, DirectoryContents{.request_id = box_transport.last<ListDirectory>().request_id, .path = "/home/ops", .total = 1, .entries = home.view()}) == application::Change::explorer);
    check(deliver(fixture.box, RepositoryChanges{.request_id = box_transport.last<QueryChanges>().request_id, .path = "/home/ops"}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    static_cast<void>(fixture.press('y'));
    static_cast<void>(fixture.press('y'));
    static_cast<void>(fixture.strike(control('w')));
    static_cast<void>(fixture.press('h'));
    static_cast<void>(fixture.press('p'));
    static_cast<void>(fixture.run("w"));
    check(fixture.view.plan.size() == 1 && fixture.view.plan[0].directory && fixture.view.plan[0].source_machine == far.machine);
    static_cast<void>(fixture.press('y'));
    check(fixture.view.transfers.size() == 1 && fixture.view.transfers[0].tree);

    const std::string target{fixture.view.transfers[0].directory.view()};
    const auto listings = box_transport.count(ClientTag::list_directory);

    // Its directory is made where it goes, before anything of it is read.
    static_cast<void>(fixture.carry());

    const auto made = transport.last<ChangeFiles>();

    check(made.operations.size() == 1 && made.operations[0].kind == FileOperationKind::create_directory && made.operations[0].target == target + "/logs" && !made.joins);
    check(box_transport.count(ClientTag::list_directory) == listings && box_transport.count(ClientTag::read_file) == 0);

    const std::string root = target + "/logs";
    const ds::Array<FileResult, 1> created{{{.outcome = FileOutcome::done, .path = root}}};

    check(deliver(fixture.client, FilesChanged{.request_id = made.request_id, .undoable = true, .results = created.view()}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    // Then the machine it comes from lists it, as it is now.
    const auto listed = box_transport.last<ListDirectory>();
    const ds::Array<DirectoryEntry, 2> logs{{
        {.name = "a.log", .kind = FileKind::file, .size = 5, .identity = {.inode = 8, .modified_seconds = 4}},
        {.name = "latest", .kind = FileKind::link, .identity = {.inode = 9, .modified_seconds = 4}},
    }};

    check(box_transport.count(ClientTag::list_directory) == listings + 1 && listed.path == "/home/ops/logs" && listed.skip == 0);
    check(deliver(fixture.box, DirectoryContents{.request_id = listed.request_id, .path = "/home/ops/logs", .total = 2, .entries = logs.view()}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    // A link of it is read as what it says, and a link that says it is made below the tree: no
    // file is written for it.
    const auto says = box_transport.last<ReadFile>();
    const std::string_view text = "a.log";
    const std::vector<Byte> said(text.begin(), text.end());
    const auto writes = transport.count(ClientTag::write_file);

    check(says.path == "/home/ops/logs/latest" && says.link && says.identity.inode == 9);
    check(deliver(fixture.box, FileChunk{.request_id = says.request_id, .offset = 0, .size = said.size(), .end = true, .bytes = said}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto linked = transport.last<ChangeFiles>();
    const std::string latest = root + "/latest";
    const ds::Array<FileResult, 1> link_made{{{.outcome = FileOutcome::done, .path = latest}}};

    check(linked.operations.size() == 1 && linked.operations[0].kind == FileOperationKind::link && linked.operations[0].source == text && linked.operations[0].target == latest && linked.joins, "it joins the change that made the directory");
    check(transport.count(ClientTag::write_file) == writes);
    check(deliver(fixture.client, FilesChanged{.request_id = linked.request_id, .undoable = true, .results = link_made.view()}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    // A file of it is read with the identity that listing gave it, and written below the tree.
    const auto read = box_transport.last<ReadFile>();
    const std::vector<Byte> bytes(5, Byte{'l'});
    const std::string partial = root + "/.telar-partial-0011223344556677";

    check(read.path == "/home/ops/logs/a.log" && read.identity.inode == 8 && read.offset == 0 && !read.link);
    check(deliver(fixture.box, FileChunk{.request_id = read.request_id, .offset = 0, .size = 5, .end = true, .bytes = bytes}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto write = transport.last<WriteFile>();

    check(write.target == root + "/a.log" && same(write.bytes, bytes));
    check(deliver(fixture.client, FileWritten{.request_id = write.request_id, .partial = partial, .size = 5}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto end = transport.last<EndFileWrite>();

    check(end.keep && end.joins && end.target == root + "/a.log", "its name joins the change that made the directory, so u takes the tree back whole");
    check(deliver(fixture.client, FileWriteEnded{.request_id = end.request_id, .outcome = FileOutcome::done, .path = root + "/a.log"}) == application::Change::explorer);
    check(fixture.carry() && fixture.view.transfers[0].phase == explorer::TransferPhase::arrived && fixture.view.message.view() == "logs arrived · 1 file, 1 link");
    check(box_transport.count(ClientTag::change_files) == 0, "a copy leaves its original");
  }

  void aFileDraggedInIsCarriedToTheMachineOfTheWindowThatTakesIt() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();
    fixture.splitToBox();

    // A file of the machine the window runs on, let go on the window of the other one.
    const ds::Array<std::string_view, 1> paths{{"/home/dev/Desktop/notes.md"}};

    fixture.observe();
    {
      const auto around = explorer::around(fixture.scene);
      const auto context = explorer::contextOf(around, far.machine);

      check(explorer::bringIn(fixture.view, context, paths.view()) == 1 && fixture.view.dragged[0].machine == host.machine);
      explorer::drop(fixture.view, fixture.box.explorer, context, {.window = fixture.view.current, .row = 0, .copy = true});
    }

    check(fixture.view.edits.size() == 1 && fixture.view.edits[0].unidentified && fixture.view.edits[0].machine == far.machine && fixture.view.edits[0].path.view() == "/home/ops");
    static_cast<void>(fixture.refresh());

    // The runtime it is on says what it is: the one of the window that takes it knows nothing of it.
    const auto asked = transport.last<InspectFile>();

    check(asked.path == "/home/dev/Desktop/notes.md");
    check(box_transport.count(ClientTag::inspect_file) == 0 || box_transport.last<InspectFile>().path != asked.path);
    check(deliver(fixture.client, FileInspection{.request_id = asked.request_id, .path = "/home/dev/Desktop/notes.md", .size = 4, .identity = {.inode = 31, .modified_seconds = 6}}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    static_cast<void>(fixture.run("w"));
    check(fixture.view.mode == explorer::Mode::plan && fixture.view.plan.size() == 1 && fixture.view.plan[0].source_machine == host.machine && fixture.view.plan[0].machine == far.machine);
    static_cast<void>(fixture.press('y'));
    check(fixture.view.transfers.size() == 1 && !fixture.view.transfers[0].tree);
    static_cast<void>(fixture.carry());

    // It is read where it is, as its runtime said it was, and written on the other.
    const auto read = transport.last<ReadFile>();
    const std::vector<Byte> bytes(4, Byte{'n'});

    check(read.path == "/home/dev/Desktop/notes.md" && read.identity.inode == 31 && box_transport.count(ClientTag::read_file) == 0);
    check(deliver(fixture.client, FileChunk{.request_id = read.request_id, .offset = 0, .size = 4, .end = true, .bytes = bytes}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto write = box_transport.last<WriteFile>();

    check(write.target == "/home/ops/notes.md" && same(write.bytes, bytes) && transport.count(ClientTag::write_file) == 0);
  }

  void aMoveTrashesItsOriginalOnceTheCopyArrivedAndACancelRemovesIt() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.pasteFromBox('d');

    const std::string target{fixture.view.transfers[0].directory.view()};
    const std::vector<Byte> whole(300, Byte{'a'});
    const std::string partial = target + "/.telar-partial-0011223344556677";
    const ds::Array<FileResult, 1> done{{{.outcome = FileOutcome::done}}};

    static_cast<void>(fixture.carry());
    check(deliver(fixture.box, FileChunk{.request_id = box_transport.last<ReadFile>().request_id, .offset = 0, .size = 300, .end = true, .bytes = whole}) == application::Change::explorer);
    static_cast<void>(fixture.carry());
    check(deliver(fixture.client, FileWritten{.request_id = transport.last<WriteFile>().request_id, .partial = partial, .size = 300}) == application::Change::explorer);
    static_cast<void>(fixture.carry());
    check(box_transport.count(ClientTag::change_files) == 0, "the original is not touched while the copy has no name");
    check(deliver(fixture.client, FileWriteEnded{.request_id = transport.last<EndFileWrite>().request_id, .outcome = FileOutcome::done, .path = target + "/deploy.sh"}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto trash = box_transport.last<ChangeFiles>();

    check(trash.operations.size() == 1 && trash.operations[0].kind == FileOperationKind::trash && trash.operations[0].source == "/home/ops/deploy.sh" && trash.operations[0].identity.inode == 9 && !trash.joins);
    check(deliver(fixture.box, FilesChanged{.request_id = trash.request_id, .undoable = true, .results = done.view()}) == application::Change::explorer);
    check(fixture.carry() && fixture.view.transfers[0].phase == explorer::TransferPhase::arrived && !fixture.view.writing, "the answer is the transfer's, and no plan's");
    static_cast<void>(fixture.press('u'));
    static_cast<void>(fixture.press('y'));
    check(transport.count(ClientTag::undo_file_changes) == 1 && box_transport.count(ClientTag::undo_file_changes) == 1, "u takes the copy away and the original out of the trash");

    // A transfer cancelled removes what had arrived, and asks nothing more of the source.
    Fixture other;

    other.pasteFromBox('d');
    static_cast<void>(other.carry());
    check(deliver(other.box, FileChunk{.request_id = other.box_transport.last<ReadFile>().request_id, .offset = 0, .size = 300, .end = false, .bytes = std::span{whole}.first(200)}) == application::Change::explorer);
    static_cast<void>(other.carry());
    static_cast<void>(other.run("cancel!"));
    check(deliver(other.client, FileWritten{.request_id = other.transport.last<WriteFile>().request_id, .partial = partial, .size = 200}) == application::Change::explorer);
    static_cast<void>(other.carry());

    const auto dropped = other.transport.last<EndFileWrite>();

    check(!dropped.keep && dropped.partial == partial && other.box_transport.count(ClientTag::read_file) == 1 && other.box_transport.count(ClientTag::change_files) == 0);
    check(deliver(other.client, FileWriteEnded{.request_id = dropped.request_id, .outcome = FileOutcome::done}) == application::Change::explorer);
    check(other.carry() && other.view.transfers[0].phase == explorer::TransferPhase::cancelled && other.view.message.view() == "deploy.sh cancelled · nothing of it stays where it was going");

    // A runtime that refuses the read fails it, with what it said.
    Fixture refused;

    refused.pasteFromBox('y');
    static_cast<void>(refused.carry());
    check(deliver(refused.box, RequestFailed{.request_id = refused.box_transport.last<ReadFile>().request_id, .code = FailureCode::invalid_request, .message = "The file changed since it was listed"}) == application::Change::explorer);
    check(refused.carry() && refused.view.transfers[0].phase == explorer::TransferPhase::failed && refused.view.message.view() == "deploy.sh did not arrive: The file changed since it was listed");
    check(refused.transport.count(ClientTag::write_file) == 0 && refused.transport.count(ClientTag::end_file_write) == 0, "nothing had arrived to remove");
  }

  void aFileBroughtIsTypedAtThePaneOnceItIsWhole() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;
    const std::vector<Byte> whole(300, Byte{'a'});
    const std::string partial = "/home/dev/Downloads/telar/box/.telar-partial-0011223344556677";

    fixture.list();
    fixture.settle();
    fixture.splitToBox();
    static_cast<void>(fixture.strike({.key = explorer::KeyChord::Key::enter}));
    check(fixture.view.mode == explorer::Mode::question);
    static_cast<void>(fixture.press('y'));
    check(fixture.view.transfers.size() == 1 && fixture.view.transfers[0].kind == explorer::TransferKind::bring);
    static_cast<void>(fixture.carry());
    check(deliver(fixture.box, FileChunk{.request_id = box_transport.last<ReadFile>().request_id, .offset = 0, .size = 300, .end = true, .bytes = whole}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    // It goes below the downloads of the machine's home, in a directory of the machine it comes
    // from, which is made when it is missing.
    const auto write = transport.last<WriteFile>();

    check(write.target == "/home/dev/Downloads/telar/box/deploy.sh" && write.parents && write.bytes.size() == 300);
    check(deliver(fixture.client, FileWritten{.request_id = write.request_id, .partial = partial, .size = 300}) == application::Change::explorer);
    static_cast<void>(fixture.carry());

    const auto typed = transport.sent.size();

    check(deliver(fixture.client, FileWriteEnded{.request_id = transport.last<EndFileWrite>().request_id, .outcome = FileOutcome::renamed, .path = "/home/dev/Downloads/telar/box/deploy.1.sh"}) == application::Change::explorer);
    check(fixture.carry() && fixture.view.transfers[0].handed && transport.sent.size() == typed + 1, "the path it has is typed at the pane, once");

    const auto input = transport.last<PaneInput>();

    check(input.pane_id == 1 && std::string_view{reinterpret_cast<const char*>(input.bytes.data()), input.bytes.size()} == "~/Downloads/telar/box/deploy.1.sh ");
    static_cast<void>(fixture.carry());
    check(transport.sent.size() == typed + 1);
  }

  const telar::testing::Case case_asks{"explorer_session.the_window_asks_for_what_it_shows_and_keeps_the_answers", theWindowAsksForWhatItShowsAndKeepsTheAnswers};
  const telar::testing::Case case_filter{"explorer_session.a_filter_asks_the_runtime_for_the_paths_below_the_root", aFilterAsksTheRuntimeForThePathsBelowTheRoot};
  const telar::testing::Case case_touches{"explorer_session.who_touched_what_is_asked_of_a_machine_with_a_window_and_again_when_a_pane_stirs", whoTouchedWhatIsAskedOfAMachineWithAWindowAndAgainWhenAPaneStirs};
  const telar::testing::Case case_quiet{"explorer_session.a_session_with_no_explorer_asks_nothing_of_who_touched_what", aSessionWithNoExplorerAsksNothingOfWhoTouchedWhat};
  const telar::testing::Case case_refused{"explorer_session.a_directory_the_runtime_refuses_is_not_asked_for_again", aDirectoryTheRuntimeRefusesIsNotAskedForAgain};
  const telar::testing::Case case_plan{"explorer_session.a_plan_is_sent_whole_and_taken_back", aPlanIsSentWholeAndTakenBack};
  const telar::testing::Case case_far{"explorer_session.a_window_on_another_machine_asks_that_machine_alone", aWindowOnAnotherMachineAsksThatMachineAlone};
  const telar::testing::Case case_plans{"explorer_session.one_plan_is_sent_to_each_machine_it_touches", onePlanIsSentToEachMachineItTouches};
  const telar::testing::Case case_hand{"explorer_session.a_file_of_another_machine_is_handed_only_there", aFileOfAnotherMachineIsHandedOnlyThere};
  const telar::testing::Case case_together{"explorer_session.files_chosen_together_open_in_one_editor", filesChosenTogetherOpenInOneEditor};
  const telar::testing::Case case_shell_there{"explorer_session.a_window_on_another_machine_opens_a_shell_in_the_tab_that_machine_has_in_view", aWindowOnAnotherMachineOpensAShellInTheTabThatMachineHasInView};
  const telar::testing::Case case_roster{"explorer_session.the_lens_of_panes_lists_every_tab_of_a_machine_and_focuses_them", theLensOfPanesListsEveryTabOfAMachineAndFocusesThem};
  const telar::testing::Case case_beside{"explorer_session.as_a_pane_it_stays_and_a_pane_takes_what_is_dropped_on_it", asAPaneItStaysAndAPaneTakesWhatIsDroppedOnIt};
  const telar::testing::Case case_kept{"explorer_session.an_explorer_pane_is_taken_with_the_windows_its_runtime_keeps", anExplorerPaneIsTakenWithTheWindowsItsRuntimeKeeps};
  const telar::testing::Case case_worktrees{"explorer_session.the_worktrees_are_asked_for_and_opened_in_an_editor_tab", theWorktreesAreAskedForAndOpenedInAnEditorTab};
  const telar::testing::Case case_older_worktrees{"explorer_session.an_older_runtime_lists_no_worktrees_and_keeps_the_tree", anOlderRuntimeListsNoWorktreesAndKeepsTheTree};
  const telar::testing::Case case_carried{"explorer_session.a_file_is_carried_from_one_machine_to_the_other", aFileIsCarriedFromOneMachineToTheOther};

  void theMarksAreKeptByTheRuntimeOfTheMachineTheWindowRunsOn() {
    Fixture fixture;
    auto& transport = fixture.transport;
    auto& box_transport = fixture.box_transport;

    fixture.list();
    fixture.settle();
    check(transport.count(ClientTag::query_places) == 1 && box_transport.count(ClientTag::query_places) == 0, "the explorer that opens asks the runtime of its machine, once");
    static_cast<void>(fixture.press('m'));
    static_cast<void>(fixture.press('a'));
    check(transport.count(ClientTag::keep_places) == 0, "nothing is given before what is kept was read: it would replace it");

    // The window before this one left a mark and a step.
    const ds::Array<KeptPlace, 2> places{{{.letter = Byte{'Q'}, .root = "/srv/site", .selected = "/srv/site/index.html"}, {.root = "/srv"}}};

    check(deliver(fixture.client, PlacesKept{.request_id = transport.last<QueryPlaces>().request_id, .places = places.view(), .jump = 1}) == application::Change::explorer);
    static_cast<void>(fixture.refresh());
    check(fixture.view.marks.size() == 2 && fixture.view.jumps.size() == 1 && fixture.view.jump == 1);

    // The mark set meanwhile goes to the runtime with what it kept.
    const auto kept = transport.last<KeepPlaces>();

    check(transport.count(ClientTag::keep_places) == 1 && kept.places.size() == 3 && kept.jump == 1);
    check(kept.places[0].letter == Byte{'a'} && kept.places[0].machine.empty() && kept.places[1].letter == Byte{'Q'} && kept.places[1].root == "/srv/site" && kept.places[2].letter == Byte{0});

    // A key that only moves the cursor writes nothing; a mark does, once.
    static_cast<void>(fixture.press('j'));
    static_cast<void>(fixture.press('k'));
    static_cast<void>(fixture.refresh());
    check(transport.count(ClientTag::keep_places) == 1 && transport.count(ClientTag::query_places) == 1);
    static_cast<void>(fixture.press('m'));
    static_cast<void>(fixture.press('b'));
    static_cast<void>(fixture.refresh());
    check(transport.count(ClientTag::keep_places) == 2 && transport.last<KeepPlaces>().places.size() == 4 && box_transport.count(ClientTag::keep_places) == 0);
  }

  const telar::testing::Case case_places{"explorer_session.the_marks_are_kept_by_the_runtime_of_the_machine_the_window_runs_on", theMarksAreKeptByTheRuntimeOfTheMachineTheWindowRunsOn};
  const telar::testing::Case case_tree{"explorer_session.a_directory_is_carried_as_its_tree_a_directory_and_a_file_at_a_time", aDirectoryIsCarriedAsItsTreeADirectoryAndAFileAtATime};
  const telar::testing::Case case_dragged_in{"explorer_session.a_file_dragged_in_is_carried_to_the_machine_of_the_window_that_takes_it", aFileDraggedInIsCarriedToTheMachineOfTheWindowThatTakesIt};
  const telar::testing::Case case_moved{"explorer_session.a_move_trashes_its_original_once_the_copy_arrived_and_a_cancel_removes_it", aMoveTrashesItsOriginalOnceTheCopyArrivedAndACancelRemovesIt};
  const telar::testing::Case case_brought{"explorer_session.a_file_brought_is_typed_at_the_pane_once_it_is_whole", aFileBroughtIsTypedAtThePaneOnceItIsWhole};

}
