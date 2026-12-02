import std;
import telar.testing;
import telar.testing.test_memory;
import telar.base.memory.allocators;
import telar.base.ds;
import telar.platform.fs;
import telar.runtime.review.diff;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  // What a shell command printed; the case fails when it fails.
  std::string output(const std::string& command) {
    static int runs = 0;
    const auto file = std::format("/tmp/telar-review-output-{}-{}", std::chrono::steady_clock::now().time_since_epoch().count(), ++runs);

    check(std::system(std::format("{} > '{}'", command, file).c_str()) == 0, command);

    std::ifstream stream{file};
    std::string text{std::istreambuf_iterator<char>{stream}, {}};

    std::remove(file.c_str());
    return text;
  }

  // The fixture's worktree, the fake agent's patch applied, in a directory of its own.
  struct Fixture {
    TemporaryDirectory directory{"/tmp/telar-review-XXXXXX"};

    Fixture() {
      const auto* tool = std::getenv("TELAR_REVIEW_FIXTURE_TOOL");

      check(tool != nullptr, "the fixture tool is named");
      output(std::format("'{}' '{}' --git-only", tool, directory.path()));
    }

    [[nodiscard]] std::string worktree() const {
      return std::format("{}/fix-scrollback", directory.path());
    }

    [[nodiscard]] std::string diff(std::string_view base = "main") const {
      return output(std::format("cd '{}' && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git diff -z --raw --numstat -p -U0 --histogram --inter-hunk-context=3 --no-color --no-ext-diff --no-textconv -M {}", worktree(), base));
    }
  };

  std::string_view lineText(const ChangeSet& set, const ReviewHunk& hunk, std::size_t index) {
    return set.text(set.lines(hunk)[index].text);
  }

  // The fixture's change set: its files in their groups and order, its counts and its hunks.
  void readsTheFixture() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    ChangeSet set{memory};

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
    ChangeSet before{memory};
    ChangeSet after{memory};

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
    ChangeSet set{memory};
    ds::Vec<ReviewRun, ConcurrentMemory> runs{memory};
    ds::Vec<ReviewWord, ConcurrentMemory> words{memory};

    check(set.parse(fixture.diff()));

    const auto& file = *set.find("src/scrollback.cpp");
    const auto trim = set.hunks(file)[0];
    const auto append = set.hunks(file)[1];

    runsOf(set.lines(trim), trim.new_start, runs);
    check(runs.size() == 2, "trim's hunk has two runs");
    check(runs[0].removed == 4 && runs[0].added == 5 && runs[0].new_start == 22, "the first replaces four lines with five");
    check(runs[1].removed == 0 && runs[1].added == 2 && runs[1].new_start == 28, "the second adds two from line 28");
    wordsOf(set, set.lines(trim), runs[0], words);
    check(words.empty(), "runs of different lengths are not compared word by word");

    runsOf(set.lines(append), append.new_start, runs);
    wordsOf(set, set.lines(append), runs[0], words);
    check(words.size() == 2, "one changed word on each side");
    check(set.text(set.lines(append)[0].text).substr(words[0].from, words[0].to - words[0].from) == "size", "the old word");
    check(set.text(set.lines(append)[1].text).substr(words[1].from, words[1].to - words[1].from) == "capacity", "the new word");
  }

  // The patch of one hunk stages it, and its reverse unstages it.
  void patchesApply() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    const Fixture fixture;
    ChangeSet set{memory};
    ds::String<ConcurrentMemory> patch{memory};

    check(set.parse(fixture.diff("HEAD")));

    const auto& file = *set.find("src/scrollback.cpp");

    patchOf(set, file, set.hunks(file)[1], patch);

    const auto path = std::format("{}/one.patch", fixture.directory.path());

    std::ofstream{path} << patch.view();
    output(std::format("cd '{}' && git apply --cached --unidiff-zero '{}'", fixture.worktree(), path));
    check(output(std::format("cd '{}' && git diff --cached --numstat", fixture.worktree())) == "1\t1\tsrc/scrollback.cpp\n", "one line staged");
    output(std::format("cd '{}' && git apply --cached --unidiff-zero -R '{}'", fixture.worktree(), path));
    check(output(std::format("cd '{}' && git diff --cached", fixture.worktree())).empty(), "nothing staged");
  }

  // A path is grouped by its name.
  void groupsByName() {
    check(groupOf("src/a.cpp") == ReviewGroup::code);
    check(groupOf("tests/a.cpp") == ReviewGroup::tests);
    check(groupOf("lib/x/tests/a.cpp") == ReviewGroup::tests);
    check(groupOf("src/a_test.go") == ReviewGroup::tests);
    check(groupOf("web/a.test.ts") == ReviewGroup::tests);
    check(groupOf("spec/a_spec.rb") == ReviewGroup::tests);
    check(groupOf("README.md") == ReviewGroup::docs);
    check(groupOf("docs/guide.txt") == ReviewGroup::docs);
    check(groupOf("contests/a.cpp") == ReviewGroup::code);
  }

  // A file git does not track is one hunk of new lines.
  void untrackedFiles() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    ChangeSet set{memory};

    check(set.parse(""));
    set.addUntracked("notes.txt", "one\ntwo\n");
    set.addUntracked("blob.bin", std::string_view{"a\0b", 3});
    set.classify({});

    const auto& notes = *set.find("notes.txt");

    check(notes.added == 2 && notes.hunk_count == 1, "two new lines");
    check(set.hunks(notes)[0].new_start == 1 && set.hunks(notes)[0].new_count == 2);
    check(set.find("blob.bin")->folded, "a binary one is folded");
  }

  const telar::testing::Case case_reads_fixture{"diff.readsTheFixture", readsTheFixture};
  const telar::testing::Case case_hunk_ids{"diff.hunkIdsFollowText", hunkIdsFollowText};
  const telar::testing::Case case_runs_words{"diff.runsAndWords", runsAndWords};
  const telar::testing::Case case_patches{"diff.patchesApply", patchesApply};
  const telar::testing::Case case_groups{"diff.groupsByName", groupsByName};
  const telar::testing::Case case_untracked{"diff.untrackedFiles", untrackedFiles};

}
