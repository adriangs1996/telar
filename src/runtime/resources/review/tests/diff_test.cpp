import std;
import telar.testing;
import telar.testing.test_memory;
import telar.base.memory.allocators;
import telar.base.ds;
import telar.runtime.resources.review.tests.fixture;
import telar.runtime.resources.review.sessions.change_set;
import telar.wire.review;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;
  using review_tests::Fixture;
  using review_tests::Noise;
  using review_tests::output;

  std::string_view lineText(const resources::review::sessions::ChangeSet& set, const resources::review::sessions::ReviewHunk& hunk, std::size_t index) {
    return set.text(set.lines(hunk)[index].text);
  }

  // The fixture's change set: its files in their groups and order, its counts and its hunks.
  void readsTheFixture() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    resources::review::sessions::ChangeSet set{memory};

    check(set.parse(fixture.diff()), "the diff reads");
    set.classify({});
    set.order();

    const auto files = set.files();

    check(files.size() == 5, "five files");
    check(set.added() == 20 && set.removed() == 14, "+20 -14");
    check(set.allHunks().size() == 5, "five hunks");

    const std::array<std::string_view, 5> paths{"src/ring.hpp", "src/scrollback.cpp", "tests/scrollback_test.cpp", "docs/configuration.md", "assets/ref.png"};
    const std::array<ReviewGroup, 5> groups{ReviewGroup::code, ReviewGroup::code, ReviewGroup::tests, ReviewGroup::docs, ReviewGroup::folded};
    const std::array<std::uint32_t, 5> counts{1, 2, 1, 1, 0};

    for (std::size_t index = 0; index < files.size(); ++index) {
      check(set.text(files[index].path) == paths[index], paths[index]);
      check(files[index].group == groups[index], "its group");
      check(files[index].hunk_count == counts[index], "its hunks");
    }

    check(files[4].binary && files[4].folded, "the picture is binary and folded");

    const auto ring = set.hunks(files[0])[0];

    check(ring.new_start == 14 && ring.new_count == 6, "the ring's hunk starts on line 14");

    const auto trim = set.hunks(files[1])[0];
    const auto append = set.hunks(files[1])[1];

    check(trim.new_start == 22 && trim.new_count == 8, "trim's hunk starts on line 22, its two runs joined");
    check(append.new_start == 45, "append's hunk is on line 45");
    check(lineText(set, append, 1) == "    bytes_ += line.capacity();", "its added line");
  }

  // A hunk's id follows its text, not its place: moving it keeps it, changing it does not.
  void hunkIdsFollowText() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    resources::review::sessions::ChangeSet before{memory};
    resources::review::sessions::ChangeSet after{memory};

    check(before.parse(fixture.diff()));
    output(std::format("cd '{}' && printf '// one\\n// two\\n// three\\n' | cat - src/ring.hpp > ring && mv ring src/ring.hpp", fixture.worktree()));
    output(std::format("cd '{}' && perl -pi -e 's|^( *\\+\\+dropped;)|$1\\n    // counted|' src/scrollback.cpp", fixture.worktree()));
    check(after.parse(fixture.diff()));

    const auto ring_before = before.hunks(*before.find("src/ring.hpp"));
    const auto ring_after = after.hunks(*after.find("src/ring.hpp"));
    const auto trim_before = before.hunks(*before.find("src/scrollback.cpp"));
    const auto trim_after = after.hunks(*after.find("src/scrollback.cpp"));

    check(ring_after.size() == 2, "the lines on top are a hunk of their own");
    check(ring_after[1].id == ring_before[0].id && ring_after[1].new_start == 17, "the moved hunk keeps its id");
    check(trim_after[0].id != trim_before[0].id, "the changed hunk has a new one");
    check(trim_after[1].id == trim_before[1].id, "the other hunk keeps its own");
    check(after.allHunks().size() == 6, "six hunks in all");
  }

  // The runs of a hunk, and what changed word by word where a run replaces as many lines as it removes.
  void runsAndWords() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    resources::review::sessions::ChangeSet set{memory};
    ds::Vec<resources::review::sessions::ReviewRun, ConcurrentMemory> runs{memory};
    ds::Vec<resources::review::sessions::ReviewWord, ConcurrentMemory> words{memory};

    check(set.parse(fixture.diff()));

    const auto& file = *set.find("src/scrollback.cpp");
    const auto trim = set.hunks(file)[0];
    const auto append = set.hunks(file)[1];

    resources::review::sessions::runsOf(set.lines(trim), trim.new_start, runs);
    check(runs.size() == 2, "trim's hunk has two runs");
    check(runs[0].removed == 4 && runs[0].added == 5 && runs[0].new_start == 22, "the first replaces four lines with five");
    check(runs[1].removed == 0 && runs[1].added == 2 && runs[1].new_start == 28, "the second adds two from line 28");
    resources::review::sessions::wordsOf(set, set.lines(trim), runs[0], words);
    check(words.empty(), "runs of different lengths are not compared word by word");

    resources::review::sessions::runsOf(set.lines(append), append.new_start, runs);
    resources::review::sessions::wordsOf(set, set.lines(append), runs[0], words);
    check(words.size() == 2, "one changed word on each side");
    check(set.text(set.lines(append)[0].text).substr(words[0].from, words[0].to - words[0].from) == "size", "the old word");
    check(set.text(set.lines(append)[1].text).substr(words[1].from, words[1].to - words[1].from) == "capacity", "the new word");
  }

  // A line past ReviewLimits::word_line_bytes is not compared word by word; one at the limit is.
  void wordsSkipLongLines() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    ds::Vec<resources::review::sessions::ReviewRun, ConcurrentMemory> runs{memory};
    ds::Vec<resources::review::sessions::ReviewWord, ConcurrentMemory> words{memory};

    for (const std::size_t size : {resources::review::sessions::ReviewLimits::word_line_bytes, resources::review::sessions::ReviewLimits::word_line_bytes + 1}) {
      const std::string before(size, 'a');
      const auto after = std::string(size - 1, 'a') + "b";
      const auto diff = std::format(":100644 100644 1 2 M{}a.txt{}{}diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-{}\n+{}\n", '\0', '\0', '\0', before, after);
      resources::review::sessions::ChangeSet set{memory};

      check(set.parse(diff), "the diff reads");

      const auto hunk = set.allHunks()[0];

      resources::review::sessions::runsOf(set.lines(hunk), hunk.new_start, runs);
      words.clear();
      resources::review::sessions::wordsOf(set, set.lines(hunk), runs[0], words);
      check(words.size() == (size > resources::review::sessions::ReviewLimits::word_line_bytes ? 0U : 2U), std::format("a line of {} bytes: {} words", size, words.size()));
    }
  }

  // Without numstat's records, the hunks' lines count what each file added and removed, as
  // numstat does.
  void countsWithoutNumstat() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    resources::review::sessions::ChangeSet counted{memory};
    resources::review::sessions::ChangeSet read{memory};

    check(counted.parse(fixture.diff()) && read.parse(fixture.git(fixture.worktree(), "diff -z --raw -p -U0 --histogram --inter-hunk-context=3 --no-color --no-ext-diff --no-textconv -M main")), "both read");
    check(read.files().size() == counted.files().size() && read.added() == 20 && read.removed() == 14, "+20 -14");
    for (std::size_t index = 0; index < read.files().size(); ++index) {
      check(read.files()[index].added == counted.files()[index].added && read.files()[index].removed == counted.files()[index].removed, read.text(read.files()[index].path));
    }

    check(read.find("assets/ref.png")->binary, "the picture is binary");
  }

  // The patch of one hunk stages it, and its reverse unstages it.
  void patchesApply() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    resources::review::sessions::ChangeSet set{memory};
    ds::String<ConcurrentMemory> patch{memory};

    check(set.parse(fixture.diff("HEAD")));

    const auto& file = *set.find("src/scrollback.cpp");

    resources::review::sessions::patchOf(set, file, set.hunks(file)[1], patch);

    const auto path = std::format("{}/one.patch", fixture.directory.path());

    std::ofstream{path} << patch.view();
    output(std::format("cd '{}' && git apply --cached --unidiff-zero '{}'", fixture.worktree(), path));
    check(output(std::format("cd '{}' && git diff --cached --numstat", fixture.worktree())) == "1\t1\tsrc/scrollback.cpp\n", "one line staged");
    output(std::format("cd '{}' && git apply --cached --unidiff-zero -R '{}'", fixture.worktree(), path));
    check(output(std::format("cd '{}' && git diff --cached", fixture.worktree())).empty(), "nothing staged");
  }

  // A path is grouped by its name.
  void groupsByName() {
    check(resources::review::sessions::groupOf("src/a.cpp") == ReviewGroup::code);
    check(resources::review::sessions::groupOf("tests/a.cpp") == ReviewGroup::tests);
    check(resources::review::sessions::groupOf("lib/x/tests/a.cpp") == ReviewGroup::tests);
    check(resources::review::sessions::groupOf("src/a_test.go") == ReviewGroup::tests);
    check(resources::review::sessions::groupOf("web/a.test.ts") == ReviewGroup::tests);
    check(resources::review::sessions::groupOf("spec/a_spec.rb") == ReviewGroup::tests);
    check(resources::review::sessions::groupOf("README.md") == ReviewGroup::docs);
    check(resources::review::sessions::groupOf("docs/guide.txt") == ReviewGroup::docs);
    check(resources::review::sessions::groupOf("contests/a.cpp") == ReviewGroup::code);
  }

  // A file git does not track is one hunk of new lines.
  void untrackedFiles() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    resources::review::sessions::ChangeSet set{memory};

    check(set.parse(""));
    set.addUntracked("notes.txt", "one\ntwo\n");
    set.addUntracked("blob.bin", std::string_view{"a\0b", 3});
    set.classify({});

    const auto& notes = *set.find("notes.txt");

    check(notes.added == 2 && notes.hunk_count == 1, "two new lines");
    check(set.hunks(notes)[0].new_start == 1 && set.hunks(notes)[0].new_count == 2);
    check(set.find("blob.bin")->folded, "a binary one is folded");
  }

  // A block of 3 or more lines moved inside one file, into another indentation, is one move; 2
  // lines moved are not, and neither is a hunk whose lines differ but for spaces.
  void movesInOneFile() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Noise noise;
    const auto git = std::format("cd '{}' && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.hooksPath=/dev/null -c user.name=t -c user.email=t@t", noise.root());

    output(std::format("cd '{}' && printf 'int k0;\\nvoid moved(void) {{\\n  one();\\n  two();\\n}}\\nint k1;\\nint k2;\\nint k3;\\nint k4;\\nint k5;\\nint k6;\\nint pa;\\nint pb;\\n' > m.c && {} add m.c && {} commit -qm m -- m.c", noise.root(), git, git));
    output(std::format("cd '{}' && printf 'int k0;\\nint k1;\\nint pa;\\nint pb;\\nint k2;\\nint k3;\\nint k4;\\nint k5;\\nint k6;\\n  void moved(void) {{\\n    one();\\n    two();\\n  }}\\n' > m.c && true", noise.root()));

    resources::review::sessions::ChangeSet set{memory};

    check(set.parse(output(std::format("{} diff -z --raw --numstat -p -U0 --histogram --inter-hunk-context=3 --no-color --no-ext-diff --no-textconv -M HEAD -- m.c", git))), "the diff reads");
    set.findMoves();

    const auto hunks = set.allHunks();
    std::size_t moved = 0;

    for (const auto& hunk : hunks) {
      for (const auto& move : set.moves(hunk)) {
        ++moved;
        check(set.text(move.path) == "m.c" && move.line_count == 4 && move.first_line == (move.removed ? 0U : 2U), std::format("the 4 lines of the function: {} at {}", move.line_count, move.first_line));
        check(move.removed ? hunk.old_start == 2 && move.line == 10 : hunk.new_start == 10 && move.line == 2, std::format("each side names the other's line: {}", move.line));
      }

      check(!hunk.whitespace, "no hunk is whitespace only");
    }

    check(moved == 2, std::format("one move, seen from both sides, the 2 lines moved are not: {} of {} hunks", moved, hunks.size()));
  }

  const telar::testing::Case case_reads_fixture{"diff.readsTheFixture", readsTheFixture};
  const telar::testing::Case case_hunk_ids{"diff.hunkIdsFollowText", hunkIdsFollowText};
  const telar::testing::Case case_runs_words{"diff.runsAndWords", runsAndWords};
  const telar::testing::Case case_long_lines{"diff.wordsSkipLongLines", wordsSkipLongLines};
  const telar::testing::Case case_counts{"diff.countsWithoutNumstat", countsWithoutNumstat};
  const telar::testing::Case case_patches{"diff.patchesApply", patchesApply};
  const telar::testing::Case case_groups{"diff.groupsByName", groupsByName};
  const telar::testing::Case case_untracked{"diff.untrackedFiles", untrackedFiles};
  const telar::testing::Case case_moves{"diff.movesInOneFile", movesInOneFile};

}
