export module telar.gui.features.explorer.tests.explorer_fixture;

import std;
import telar.base.memory.allocators;
import telar.base.ds;
import telar.config.client;
import telar.gui.features.explorer;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.review;
import telar.wire.vocabulary;

export namespace telar::gui::features::explorer::tests::explorer_fixture {

  using namespace telar::gui::features::explorer;

  // A file or a directory of the machine the fixture stands for.
  struct Listed {
    std::string name;
    bool directory = false;
    std::uint64_t size = 0;
    std::uint64_t modified = 0;
    bool link = false;
  };

  // What the runtime of a machine answers from: the directories it lists, what they weigh, and
  // what git says below the root of its repository.
  struct Disk {
    std::map<std::string, std::vector<Listed>> files;
    std::map<std::string, std::vector<std::pair<std::string, std::uint64_t>>> sizes;
    std::vector<FileChange> changes;
    // Who touched what there, the newest first, as its runtime tells it.
    std::vector<FileTouch> touches;
    // The worktrees git lists of its repository, the repository's own first.
    std::vector<RepositoryWorktree> worktrees;
    // The files of the review of the repository's uncommitted changes, in the runtime's order.
    std::vector<ReviewFileRow> review;
    // What last built or tested the worktree, none when nothing did.
    ds::Option<ReviewEvidence> evidence;
    bool repository = true;
    std::string root;
    std::string branch;
    // The branch that one is measured against, and how far ahead of it it is.
    std::string base;
    std::uint32_t ahead = 0;
    std::string home;
  };

  // An explorer in a window that keeps two machines, whose runtimes the fixture answers for: the
  // one it runs on and shows, `machine`, with the panes of its tab; and `box`, another one.
  // What the runtime says an entry of the fixture is.
  constexpr FileKind kindOf(const Listed& listed) noexcept {
    if (listed.link) {
      return FileKind::link;
    }

    return listed.directory ? FileKind::directory : FileKind::file;
  }

  struct Explorer {
    static constexpr std::uint64_t machine = 1;
    static constexpr std::uint64_t box = 2;

    Explorer();

    // The machine of the window that has the keys.
    [[nodiscard]] std::uint64_t here() const;

    // The cache of a machine, and what its runtime answers from.
    [[nodiscard]] State& cache(std::uint64_t of);

    [[nodiscard]] const State& cache(std::uint64_t of) const;

    [[nodiscard]] Disk& diskOf(std::uint64_t of);

    // What a use case reads around the files, on a window of the machine that has the keys or of
    // the one named.
    [[nodiscard]] Context context() const;

    // A pane of a tab that does not show: of another workspace of the machine that shows, or
    // of another machine.
    struct Apart {
      std::uint64_t machine = 0;
      std::uint64_t id = 0;
      std::uint16_t number = 0;
      PaneKind kind = PaneKind::shell;
      std::string title;
      std::string cwd;
      std::string workspace;
      std::string buffer;
      std::string state;
    };

    // The panes of every machine, as the window lists them: the ones of the tab that shows, of
    // the workspace `telar`, then the ones apart.
    void enroll() const;

    [[nodiscard]] Context context(std::uint64_t of) const;

    // An editor pane of a machine holds a file in a buffer, with changes not written or without.
    void hold(std::uint64_t of, std::uint64_t pane, std::string_view path, bool modified);

    // Answers what the explorer lacks, as the runtime of each machine that answers would, until
    // it lacks nothing.
    void answer();

    void answer(std::uint64_t of);

    // As the window does after each answer and when a session changed: a pane followed moves
    // the windows of the machine that shows, and the rows of each machine take in what its
    // cache was answered.
    void settle();

    // Whether the letters of `query` are in `path` in their order, whatever their case: what the
    // runtime's path search takes for a match.
    [[nodiscard]] static bool matches(std::string_view path, std::string_view query);

    // The paths below `directory` that match, from it, in the order of their names.
    void gather(std::vector<std::pair<std::string, bool>>& paths, const std::string& directory, const std::string& prefix, std::string_view query, std::uint64_t of = machine) const;

    // What the runtime's path search answers under `request`: the paths below `root` that match
    // `query`, `search_limit` of them at most, and the first half of those alone while it still
    // reads its index, when not `complete`.
    [[nodiscard]] PathResults found(std::uint64_t request, const std::string& root, const std::string& query, bool complete, std::uint64_t of = machine);

    // Opens the explorer and answers it. Opening unfolds the directory of the focused pane; the
    // tests of anything else start from the tree folded, so that directory is folded again
    // before anything is listed, unless `unfolded` asks for the explorer as it opens.
    void start(bool unfolded = false);

    // Types `keys`, each character a key, with `<CR>`, `<Esc>`, `<BS>`, `<C-x>`, `<D-x>` and
    // `<M-x>` spelled as Neovim does.
    Action type(std::string_view keys);

    Action enter(std::string_view text);

    // The names of the rows the current window lists, a directory's ending in a slash. The note
    // that ends a tree with what its root leaves out is no part of them: `leftOut` reads it.
    [[nodiscard]] std::vector<std::string> names() const;

    // What the last row of the tree says its root leaves out; empty when it leaves nothing out.
    [[nodiscard]] std::string leftOut() const;

    static constexpr std::string_view left_out = "not listed here";

    [[nodiscard]] std::string selected() const;

    [[nodiscard]] RowLook row(std::string_view name) const;

    // Where the row with `name` is in the listing of a window: the current one, or the one named.
    [[nodiscard]] std::size_t at(std::string_view name) const;

    [[nodiscard]] std::size_t at(std::string_view name, std::size_t window_index) const;

    // The pointer chooses the row named, in the current window.
    void click(std::string_view name);

    SystemAllocator upstream;
    telar::MemoryAdapter<SystemAllocator> adapter{upstream};
    telar::Memory& memory = adapter;
    // The cache of the machine that shows and of the other one, and the one view of both.
    State state{memory};
    State remote{memory};
    View view{memory};
    Disk disk;
    Disk far;
    // The machine that shows, by the names its tests know it by.
    std::map<std::string, std::vector<Listed>>& files = disk.files;
    std::map<std::string, std::vector<std::pair<std::string, std::uint64_t>>>& sizes = disk.sizes;
    std::vector<FileChange>& changes = disk.changes;
    bool& repository = disk.repository;
    // The machines the window keeps, the one whose panes show, and what was asked of each.
    std::vector<MachineFact> machines{
        {.id = machine, .label = "macbook", .local = true, .reach = Reach::answers},
        {.id = box, .label = "box", .local = false, .reach = Reach::answers},
    };
    std::uint64_t shown = machine;
    std::array<std::uint64_t, 2> asked_of{};
    // What the last answer of the path search views, and how many matches one carries.
    std::string found_root;
    std::vector<std::string> found_paths;
    std::vector<PathMatch> found_matches;
    std::size_t search_limit = FindPaths::maximum_limit;
    // The inode the runtime says a file it inspects has.
    std::uint64_t inspected_inode = 4242;
    // The paths the runtimes say nothing is at.
    std::set<std::string> gone;
    std::vector<PaneFact> panes;
    std::vector<Apart> apart;
    // The roster the contexts view, written again for each.
    mutable std::string roster_text;
    mutable std::vector<RosterPane> roster;
    // The files the editors hold, each path a piece of the text.
    std::string edited_text;
    std::vector<EditedFile> edited;
    std::uint64_t focused = 13;
    // The time the rows say how long ago against.
    std::uint64_t now = 1'000'000;
    std::uint64_t requests = 0;
  };

}
