import telar.gui.features.explorer.tests.explorer_fixture;
import std;
import telar.testing;
import telar.base.ds;
import telar.config.client;
import telar.gui.features.explorer;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.review;
import telar.wire.vocabulary;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::gui;
  using namespace telar::gui::features::explorer;
  using telar::gui::features::explorer::tests::explorer_fixture::Explorer;
  using Names = std::vector<std::string>;

  std::uint32_t countOf(const Explorer& explorer, std::size_t lens) {
    return lenses(explorer.view, explorer.cache(explorer.here()), explorer.context())[lens].count;
  }

  void filter(Explorer& explorer, std::string_view text) {
    explorer.type("/");
    typed(explorer.view, explorer.cache(explorer.here()), explorer.context(), text);
    explorer.answer();
  }

  void testTheChangesAreTheOnesBelowTheRoot() {
    Explorer explorer;

    explorer.start();
    check(countOf(explorer, 1) == 3, "at the repository's top, every changed path");
    explorer.type("2gt");
    check(explorer.names() == Names{"Staged", "docs/remote.md", "Unstaged", "docs/usage.md", "Untracked", ".github/"});

    // In a directory of the repository: what changed below it, by its path from there.
    explorer.type("1gt:");
    explorer.enter("e docs");
    check(window(explorer.view).root.view() == "/home/dev/telar/docs" && countOf(explorer, 1) == 2, "the lens counts what its window's root holds");
    explorer.type("2gt");
    check(explorer.names() == Names{"Staged", "remote.md", "Unstaged", "usage.md"}, "and lists each by its path from that root");
    check(explorer.selected() == "/home/dev/telar/docs/remote.md", "a row is the file it names, whatever the root");
    explorer.type("j=");
    check(explorer.names() == Names{"Staged", "remote.md", "Unstaged", "usage.md", "@@ -1,2 +1,2 @@", "-old", "+new", " context"}, "whose diff unfolds below it");

    // A directory with nothing changed below it says none.
    explorer.type("1gt:");
    explorer.enter("e /home/dev/telar/src");
    check(countOf(explorer, 1) == 0);
    explorer.type("2gt");
    check(explorer.names().empty());

    // A directory whose name starts as a changed one's is not that one.
    explorer.files["/home/dev/telar/doc"] = {{"notes.md", false, 5, 5}};
    explorer.type("1gt:");
    explorer.enter("e /home/dev/telar/doc");
    check(window(explorer.view).root.view() == "/home/dev/telar/doc" && countOf(explorer, 1) == 0, "the root is a directory, not the start of a name");
  }

  void testAFilterNarrowsWhatWasTouched() {
    Explorer explorer;
    const auto now = explorer.now;

    explorer.disk.touches = {
        {.path = "/home/dev/telar/src/main.cpp", .actor = TouchActor::agent, .provider = AgentProvider::claude, .pane_id = 11, .verb = "Edit", .seconds = now - 40, .size = 2048},
        {.path = "/home/dev/telar/docs/usage.md", .actor = TouchActor::user, .pane_id = 13, .verb = "rg", .seconds = now - 360, .size = 512},
    };

    explorer.start();
    explorer.type("3gt");
    check(explorer.names() == Names{"src/main.cpp", "docs/usage.md"});
    filter(explorer, "USA");
    check(explorer.names() == Names{"docs/usage.md"}, "the filter narrows the list of touches, without regard to case");
    typed(explorer.view, explorer.state, explorer.context(), "zzz");
    explorer.answer();
    check(explorer.names() == Names{"no file touched lately matches"});
    cancel(explorer.view, explorer.state, explorer.context());
    check(explorer.names() == Names{"src/main.cpp", "docs/usage.md"});
  }

  void testThePanesAreTheOnesOfTheWindowsMachine() {
    Explorer explorer;

    explorer.apart = {
        {.machine = Explorer::machine, .id = 31, .number = 1, .kind = features::explorer::PaneKind::agent, .title = "Codex", .cwd = "/home/dev/site", .workspace = "site", .state = "blocked"},
        {.machine = Explorer::box, .id = 41, .number = 1, .kind = features::explorer::PaneKind::shell, .title = "bash", .cwd = "/home/ops/logs", .workspace = "ops"},
        {.machine = Explorer::box, .id = 42, .number = 2, .kind = features::explorer::PaneKind::editor, .title = "nvim", .cwd = "/home/ops/site", .workspace = "ops", .buffer = "/home/ops/site/index.html"},
    };

    explorer.start();
    check(countOf(explorer, 3) == 4, "the panes of every workspace of the machine, and none of another one");
    explorer.type("4gt");
    check(explorer.names() == Names{"Claude Code", "nvim", "zsh", "Codex"});
    check(explorer.row("Codex").note.view() == "site · /home/dev/site" && explorer.row("zsh").note.view() == "telar · /home/dev/telar/docs", "each with its workspace and where it is");
    explorer.type("G");

    auto pane = preview(explorer.view, explorer.state, explorer.context(), explorer.now);

    check(pane.name.view() == "1 Codex" && pane.path.view() == "site · macbook" && pane.fact_count == 3 && pane.facts[2].label == "State" && pane.facts[2].value.view() == "blocked", "the preview says what its agent is doing");

    auto action = explorer.type("<CR>");

    check(action.kind == ActionKind::focus_pane && action.pane == 31 && action.machine == Explorer::machine, "Enter focuses a pane of another workspace as one of the tab");

    // A window on another machine lists that machine's panes.
    explorer.type(":");
    explorer.enter("e box:~");
    check(explorer.here() == Explorer::box && countOf(explorer, 3) == 2);
    explorer.type("3gtgt");
    check(window(explorer.view).lens == Lens::panes && explorer.names() == Names{"bash", "nvim"}, "gt passes through the lens of panes there too");
    explorer.type("j");
    check(explorer.selected() == "/home/ops/site/index.html", "an editor is listed by the file it is on");
    pane = preview(explorer.view, explorer.remote, explorer.context(), explorer.now);
    check(pane.fact_count == 3 && pane.facts[1].label == "Directory" && pane.facts[2].label == "Buffer" && pane.facts[2].value.view() == "index.html", "which its preview says, from its directory");
    action = explorer.type("<CR>");
    check(action.kind == ActionKind::focus_pane && action.pane == 42 && action.machine == Explorer::box, "and Enter says which machine the pane is of");
    explorer.type("gT");
    check(window(explorer.view).lens == Lens::touched);

    explorer.type("4gt");
    filter(explorer, "BAS");
    check(explorer.names() == Names{"bash"}, "a filter narrows the panes by name or directory");
  }

  // The runtime lists flagged files first: they show under a title of their own, with a chip for
  // each flag, and the groups follow.
  void testFlaggedFilesComeFirstWithTheirChips() {
    Explorer explorer;

    explorer.state.reviews = true;
    explorer.disk.review = {
        {.path = ".github/workflows/ci.yml", .status = ReviewStatus::added, .group = ReviewGroup::code, .added = 4, .hunks = 1, .flags = "ci secret"},
        {.path = "src/ring_test.cpp", .status = ReviewStatus::modified, .group = ReviewGroup::tests, .added = 1, .hunks = 1, .flags = "test_removed"},
        {.path = "src/main.cpp", .status = ReviewStatus::modified, .group = ReviewGroup::code, .added = 6, .removed = 2, .hunks = 3},
        {.path = "docs/usage.md", .status = ReviewStatus::modified, .group = ReviewGroup::docs, .added = 2, .hunks = 1},
    };

    explorer.start();
    explorer.type("6gt");
    explorer.answer();
    check(explorer.names() == Names{"no build or test run in this worktree", "Flagged", ".github/workflows/ci.yml", "src/ring_test.cpp", "Code", "src/main.cpp", "Docs", "docs/usage.md"}, "flagged files first, under their own title");
    check(explorer.row("ci.yml").flags.view() == "ci secret" && explorer.row("ring_test.cpp").flags.view() == "test_removed", "each row names its flags");
    check(explorer.row("main.cpp").flags.view().empty(), "a file without a flag names none");
  }

  void testTheWorktreesAreTheOnesOfTheRootsRepository() {
    Explorer explorer;
    const std::string nested = "/home/dev/telar/.claude/worktrees/fix-panes";
    const std::string apart = "/home/dev/telar-wt/docs-pass";

    explorer.disk.worktrees = {
        {.path = "/home/dev/telar", .branch = "lifetime-speed", .head = "31d2299b4000", .main = true},
        {.path = nested, .branch = "fix-panes", .head = "8a1f00c2e911"},
        {.path = apart, .head = "31d2299b4000", .locked = true},
    };
    explorer.files[nested] = {{"src", true}, {"README.md", false, 5500, 30}};
    explorer.apart = {
        {.machine = Explorer::machine, .id = 31, .number = 4, .kind = features::explorer::PaneKind::agent, .title = "Codex", .cwd = nested + "/src", .workspace = "fix-panes", .state = "working"},
    };

    explorer.start();
    check(!lenses(explorer.view, explorer.state, explorer.context())[4].counted, "git is asked for them only once a window shows them");
    explorer.type("5gt");
    check(window(explorer.view).lens == Lens::worktrees && countOf(explorer, 4) == 3, "the fifth lens counts the worktrees of the repository");
    check(explorer.names() == Names{"telar/", "telar/.claude/worktrees/fix-panes/", "telar-wt/docs-pass/"}, "each by where it is from the directory that holds the repository's own, in the order git lists them");
    check(explorer.row("telar").note.view() == "lifetime-speed · here" && explorer.row("fix-panes").note.view() == "fix-panes" && explorer.row("docs-pass").note.view() == "detached 31d2299b4000 · locked", "with the branch it has out, or its commit, and what git says of it");

    // A pane counts in the deepest worktree its directory is in: the agent in the nested one,
    // the panes of the tab in the repository's own.
    const auto own = explorer.row("telar");
    const auto fixing = explorer.row("fix-panes");

    check(own.pane_count == 3 && fixing.pane_count == 1 && fixing.panes[0] == 4 && explorer.row("docs-pass").pane_count == 0, "the panes that work in each");

    // A command a pane ran, as `git worktree add` is, has git asked again.
    const std::string added = "/home/dev/telar-wt/hotfix";

    explorer.disk.worktrees.push_back({.path = added, .branch = "hotfix", .head = "c0ffee000000"});
    stir(explorer.state);
    explorer.answer();
    check(countOf(explorer, 4) == 4 && explorer.names().back() == "telar-wt/hotfix/", "a worktree added since shows once a pane did something");
    explorer.disk.worktrees.pop_back();
    stir(explorer.state);
    explorer.answer();

    // An answer that lists what the one before it did builds no row again.
    const auto revision = explorer.state.revision;

    stir(explorer.state);
    check(lacks(explorer.state, {.kind = NeedKind::worktrees, .path = "/home/dev/telar"}), "git is asked again");
    explorer.answer();
    check(explorer.state.revision == revision, "and the same list rebuilds nothing");

    // A second window below the root, on the lens too, takes the same list: it is of the same
    // repository.
    explorer.type(":");
    explorer.enter("vs docs");
    explorer.answer();
    explorer.type("5gt");
    explorer.answer();
    check(window(explorer.view).root.view() == "/home/dev/telar/docs" && explorer.names().size() == 3 && explorer.state.worktrees.asked.view() == "/home/dev/telar", "a second window lists them without asking git again");
    check(explorer.row("telar").note.view() == "lifetime-speed · here", "here is the worktree its own root is in");
    explorer.type("<C-w>w");
    check(explorer.names().size() == 3, "and the first one still lists them");
    explorer.type(":");
    explorer.enter("only");

    filter(explorer, "LIFE");
    check(explorer.names() == Names{"telar/"}, "a filter finds a worktree by its branch");
    cancel(explorer.view, explorer.state, explorer.context());

    // What changes the files or git's index of the repository is not done to a worktree.
    explorer.type("jdd");
    check(explorer.view.edits.empty(), "dd does not remove a worktree");
    check(explorer.type("ga").kind == ActionKind::none, "nor stages one");

    // gf opens an editor on it in a tab of its own; Enter goes there, in the tree.
    explorer.type("<Esc>");
    auto action = explorer.type("gf");

    check(action.kind == ActionKind::edit_directory && action.machine == Explorer::machine && explorer.view.text.view() == nested, "gf opens an editor on the worktree");
    explorer.type("<CR>");
    explorer.answer();
    check(window(explorer.view).root.view() == nested && window(explorer.view).lens == Lens::tree && explorer.names() == Names{"src/", "README.md"}, "Enter goes into the worktree, in the tree");

    // Outside a repository, and with a runtime that lists none, the lens says so.
    explorer.disk.repository = false;
    explorer.type(":");
    explorer.enter("e /home/dev");
    explorer.type("5gt");
    explorer.answer();
    check(explorer.names() == Names{"not in a git repository"});
    explorer.state.lists_worktrees = false;
    explorer.type("1gt5gt");
    check(explorer.names() == Names{"the runtime of this machine lists no worktrees"});
  }

  void testTheReviewListsWhatChangedByGroup() {
    Explorer explorer;

    explorer.state.reviews = true;
    explorer.disk.review = {
        {.path = "src/main.cpp", .status = ReviewStatus::modified, .group = ReviewGroup::code, .added = 6, .removed = 2, .hunks = 3, .viewed = 1},
        {.path = "src/ring_test.cpp", .status = ReviewStatus::added, .group = ReviewGroup::tests, .added = 40, .hunks = 1},
        {.path = "docs/usage.md", .status = ReviewStatus::modified, .group = ReviewGroup::docs, .added = 12, .removed = 7, .hunks = 2, .viewed = 2},
        {.path = "Cargo.lock", .status = ReviewStatus::modified, .group = ReviewGroup::folded, .added = 300, .removed = 280, .folded = true},
    };

    explorer.start();
    check(!lenses(explorer.view, explorer.state, explorer.context())[5].counted, "the runtime is asked for the review only once a window shows it");
    explorer.type("6gt");
    explorer.answer();
    check(window(explorer.view).lens == Lens::review && explorer.state.review.covers("/home/dev/telar"), "the sixth lens is the review of the repository");
    check(explorer.names() == Names{"no build or test run in this worktree", "Code", "src/main.cpp", "Tests", "src/ring_test.cpp", "Docs", "docs/usage.md", "Folded", "Cargo.lock"}, "its files by group, code first, as the runtime orders them, under what last built or tested the worktree");
    check(countOf(explorer, 5) == 2, "the lens counts the files with a hunk not viewed");

    const auto main = explorer.row("main.cpp");

    check(main.hunks == 3 && main.viewed == 1 && main.lines_added == 6 && main.lines_removed == 2 && explorer.row("ring_test.cpp").added, "each with its lines, its hunks and the ones viewed");

    // The last build or test command of a pane in the worktree: green when it passed, red when not.
    explorer.disk.evidence = ReviewEvidence{.command = "ctest -L review", .exit_code = 0, .finished = (explorer.now - 120) * 1000, .changed = 3};
    invalidate(explorer.state, "");
    explorer.answer();

    const auto passed = explorer.row("✓ ctest -L review · exit 0 · 2 min ago · 3 files changed since");

    check(passed.kind == RowKind::note && passed.tone == DiffTone::added, "a success, with how long ago and what changed since");
    explorer.disk.evidence = ReviewEvidence{.command = "make", .exit_code = 2, .finished = (explorer.now - 7200) * 1000, .changed = 1};
    invalidate(explorer.state, "");
    explorer.answer();
    check(explorer.row("✗ make · exit 2 · 2 h ago · 1 file changed since").tone == DiffTone::removed, "a failure");

    // Enter on a file opens a review tab on the path within its change set.
    check(explorer.selected() == "/home/dev/telar/src/main.cpp", "a row is the file of the worktree it names");

    auto action = explorer.type("<CR>");

    check(action.kind == ActionKind::review && explorer.view.text.view() == "uncommitted" && explorer.view.paths.size() == 1 && explorer.view.paths[0].view() == "src/main.cpp", "Enter opens the review on the relative path Git uses");

    // A file that changed has the runtime asked again.
    invalidate(explorer.state, "");
    check(lacks(explorer.state, {.kind = NeedKind::review, .path = "/home/dev/telar"}), "the review is read again");
    explorer.answer();

    // gr from the lens of changes reviews them; elsewhere it says where it works.
    explorer.type("2gt");
    action = explorer.type("gr");
    check(action.kind == ActionKind::review && window(explorer.view).lens == Lens::review && explorer.view.text.view() == "uncommitted" && explorer.view.paths.empty(), "gr on the changes reviews them all");
    explorer.type("1gt");
    check(explorer.type("gr").kind == ActionKind::none && explorer.view.message.view() == "gr reviews from the lens of changes or of worktrees", "the tree is not reviewed");

    // From the worktrees lens, gr reviews the selected worktree against where it branched.
    const std::string nested = "/home/dev/telar/.claude/worktrees/fix-panes";

    explorer.disk.worktrees = {
        {.path = "/home/dev/telar", .branch = "lifetime-speed", .head = "31d2299b4000", .main = true},
        {.path = nested, .branch = "fix-panes", .head = "8a1f00c2e911"},
        {.path = "/home/dev/telar-wt/docs-pass", .head = "31d2299b4000"},
    };
    explorer.files[nested] = {{"src", true}};
    explorer.type("5gt");
    explorer.answer();
    explorer.type("j");
    action = explorer.type("gr");
    check(action.kind == ActionKind::review_worktree && explorer.view.text.view() == "worktree:fix-panes" && window(explorer.view).root.view() == nested && window(explorer.view).lens == Lens::review, "gr on a worktree reviews its branch, from its root");
    explorer.type("5gt");
    explorer.answer();
    explorer.type("G");
    check(explorer.type("gr").kind == ActionKind::none && explorer.view.message.view() == "A detached worktree has no branch to review");

    // :review names the lens; a runtime that reviews nothing says so.
    explorer.type(":");
    explorer.enter("review");
    check(window(explorer.view).lens == Lens::review, ":review shows the lens");
    explorer.state.reviews = false;
    explorer.type("1gt6gt");
    check(explorer.names() == Names{"the runtime of this machine reviews nothing; update telar there"});
  }

  const telar::testing::Case case_changes{"lenses.the_changes_are_the_ones_below_the_root", testTheChangesAreTheOnesBelowTheRoot};
  const telar::testing::Case case_touched{"lenses.a_filter_narrows_what_was_touched", testAFilterNarrowsWhatWasTouched};
  const telar::testing::Case case_panes{"lenses.the_panes_are_the_ones_of_the_windows_machine", testThePanesAreTheOnesOfTheWindowsMachine};
  const telar::testing::Case case_review{"lenses.the_review_lists_what_changed_by_group", testTheReviewListsWhatChangedByGroup};
  const telar::testing::Case case_flagged{"lenses.flagged_files_come_first_with_their_chips", testFlaggedFilesComeFirstWithTheirChips};
  const telar::testing::Case case_worktrees{"lenses.the_worktrees_are_the_ones_of_the_roots_repository", testTheWorktreesAreTheOnesOfTheRootsRepository};

}
