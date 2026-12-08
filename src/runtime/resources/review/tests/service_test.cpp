#include <cstdlib>

import std;
import telar.testing;
import telar.testing.test_memory;
import telar.base.memory.allocators;
import telar.base.ds;
import telar.base.text.json;
import telar.platform.fs;
import telar.runtime.resources.review.sessions;
import telar.runtime.resources.review.tests.fixture;
import telar.wire.clients;
import telar.wire.vocabulary;
import telar.wire.review;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;
  using review_tests::Fixture;
  using review_tests::Noise;
  using review_tests::output;

  // The `telar` that renders comments, when the build made it.
  std::string program() {
    const auto* named = std::getenv("TELAR_REVIEW_TELAR");

    return named != nullptr && std::filesystem::exists(named) ? std::string{named} : std::string{};
  }

  // A review service on its own database, asked as the runtime's thread asks it; telar's data
  // directory is the database's.
  struct Reviewer {
    explicit Reviewer(const std::string& database, std::string telar = program(), const std::string& configuration = {})
        : memory(adapter),
          service(memory, resources::review::ReviewOptions{.database = database.c_str(), .program = telar, .configuration = configuration, .data_home = std::filesystem::path{database}.parent_path().string()}) {}

    resources::review::ReviewResult ask(resources::review::ReviewRequestKind kind, const std::string& path, const std::string& text, std::uint64_t pane = 3) {
      resources::review::ReviewRequest request{memory};

      request.kind = kind;
      request.pane = kind == resources::review::ReviewRequestKind::editor || kind == resources::review::ReviewRequestKind::delivered ? pane : 0;
      request.client = kind == resources::review::ReviewRequestKind::query || kind == resources::review::ReviewRequestKind::comment ? 9 : 0;
      request.request_id = 1;
      request.path.assign(path);
      request.text.assign(text);
      request.now = 1'000'000;
      for (const auto& [path, branch] : worktrees) {
        auto& entry = request.worktrees.emplace(memory);

        entry.path.assign(path);
        entry.branch.assign(branch);
      }

      for (const auto& agent : agents) {
        resources::review::ReviewAgent entry{memory};

        entry.pane = agent.pane;
        entry.generation = agent.generation;
        entry.provider.assign(agent.provider);
        entry.status.assign(agent.status);
        entry.directory.assign(agent.directory);
        request.agents.push(std::move(entry));
      }

      give(request);
      return service.observe(request);
    }

    // What the runtime asks next, once it delivered `result`: the rest of an open read in part.
    resources::review::ReviewResult next(const resources::review::ReviewResult& result, const std::string& path) {
      check(!result.next.empty(), "the open is read in part, the rest next");
      return ask(resources::review::ReviewRequestKind::editor, path, std::string{result.next.view()});
    }

    // The build or test commands the panes' shells ran, as the runtime's thread hands them.
    void give(resources::review::ReviewRequest& request) const {
      for (const auto& command : commands) {
        auto& entry = request.commands.emplace(memory);

        entry.command.assign(command.command);
        entry.directory.assign(command.directory);
        entry.exit_code = command.exit_code;
        entry.finished = command.finished;
      }
    }

    // What the editor was sent, each a JSON object.
    static std::vector<std::string> editor(const resources::review::ReviewResult& result) {
      std::vector<std::string> payloads;
      std::size_t start = 0;

      for (const auto end : result.editor_ends.view()) {
        payloads.emplace_back(result.editor.data() + start, end - start);
        start = end;
      }

      return payloads;
    }

    // The first payload of kind `kind`.
    static std::string payload(const resources::review::ReviewResult& result, std::string_view kind) {
      for (auto& text : editor(result)) {
        if (text.contains(std::format("\"kind\":\"{}\"", kind))) {
          return text;
        }
      }

      return {};
    }

    struct Agent {
      std::uint64_t pane;
      std::uint64_t generation;
      std::string provider;
      std::string status;
      std::string directory;
    };

    struct Command {
      std::string command;
      std::string directory;
      std::int32_t exit_code;
      std::uint64_t finished;
    };

    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory;
    resources::review::Sessions service;
    std::vector<Agent> agents;
    std::vector<Command> commands;
    // The worktrees telar made, each its path and its branch.
    std::vector<std::pair<std::string, std::string>> worktrees;
  };

  // The string or number a JSON object holds under `name`, as written.
  std::string field(const std::string& json, std::string_view name) {
    const auto value = JsonValue::parse(json).field(name);

    check(value.hasValue(), std::format("{} has {}", json.substr(0, 80), name));

    auto text = std::string{value->encoded()};

    return text.starts_with('"') ? text.substr(1, text.size() - 2) : text;
  }

  // Whether a message the service sent the window is a card: the agent of a thread follows its card.
  bool isCard(std::span<const Byte> payload) {
    return !payload.empty() && payload[0] == static_cast<Byte>(ServerTag::nvim_card);
  }

  // The agents of the threads a result sends the window, by the thread's first comment.
  std::vector<NvimThreadAgent> threadAgents(const resources::review::ReviewResult& result) {
    std::vector<NvimThreadAgent> agents;
    std::vector<Byte> arena(1024);
    std::size_t start = 0;

    for (const auto end : result.card_ends.view()) {
      const auto payload = result.cards.view().subspan(start, end - start);
      DecodeStorage storage{arena};

      if (!payload.empty() && payload[0] == static_cast<Byte>(ServerTag::nvim_thread_agent)) {
        agents.push_back(Codec::decode<NvimThreadAgent>(payload, storage));
      }

      start = end;
    }

    return agents;
  }

  // The ids of the hunks a `file` payload places, in order.
  std::vector<std::string> hunkIds(const std::string& file) {
    std::vector<std::string> ids;

    JsonValue::parse(file).field("hunks")->eachElement([&](const JsonValue& hunk) {
      ids.emplace_back(std::string{hunk.field("id")->encoded()}.substr(1, 16));
    });

    return ids;
  }

  ReviewChangeSet decodeSet(const resources::review::ReviewResult& result, std::span<Byte> arena) {
    DecodeStorage storage{arena};

    check(!result.reply.empty() && static_cast<ServerTag>(result.reply[0]) == ServerTag::review_change_set, "a change set is answered");
    return Codec::decode<ReviewChangeSet>(result.reply.view(), storage);
  }

  std::string query(Reviewer& reviewer, const std::string& path, const std::string& source) {
    resources::review::ReviewRequest request{reviewer.memory};

    request.kind = resources::review::ReviewRequestKind::query;
    request.client = 9;
    request.request_id = 1;
    request.path.assign(path);
    request.source.assign(source);

    const auto result = reviewer.service.observe(request);

    return std::string{reinterpret_cast<const char*>(result.reply.data()), result.reply.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the bytes, to compare
  }

  std::string open(const std::string& source, const std::string& cwd) {
    return std::format(R"({{"op":"open","source":"{}","cwd":"{}"}})", source, cwd);
  }

  std::string database(const Fixture& fixture) {
    return std::format("{}/review.db", fixture.directory.path());
  }

  // E2E-1: a finished agent's worktree reviewed against its merge-base, with no hook, fsmonitor or
  // filter driver of the repository run.
  void reviewsAFinishedAgent() {
    const Fixture fixture;

    fixture.hostile();

    Reviewer reviewer{database(fixture)};
    const auto opened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main()));
    const auto payload = Reviewer::payload(opened, "open");

    check(!payload.empty(), std::format("the editor is told to open the review: {}", Reviewer::editor(opened).empty() ? std::string{"nothing"} : Reviewer::editor(opened)[0]));
    check(field(payload, "path") == "src/ring.hpp" && field(payload, "line") == "14", "on the ring's hunk, its first added line");
    check(payload.contains("\"partial\":true") && field(payload, "hunks") == "1", "the ring's hunk alone, the totals to come");

    const auto summary = Reviewer::payload(reviewer.next(opened, fixture.main()), "summary");

    check(field(summary, "hunks") == "5" && field(summary, "viewed") == "0", "5 hunks, none viewed");
    check(field(payload, "root") == std::filesystem::canonical(fixture.worktree()).string(), "in the worktree");

    resources::review::ReviewRequest request{reviewer.memory};

    request.kind = resources::review::ReviewRequestKind::query;
    request.client = 9;
    request.request_id = 1;
    request.path.assign(fixture.main());
    request.source.assign("worktree:fix-scrollback");

    const auto answered = reviewer.service.observe(request);
    std::vector<Byte> arena(1024 * 1024);
    const auto set = decodeSet(answered, arena);
    const auto merge_base = fixture.git(fixture.worktree(), "merge-base main fix-scrollback");

    check(std::string{set.base} + "\n" == merge_base, "based on the merge-base");
    check(set.files.size() == 5 && set.hunks.size() == 5, "5 files, 5 hunks");

    std::uint32_t added = 0;
    std::uint32_t removed = 0;

    for (const auto& file : set.files) {
      added += file.added;
      removed += file.removed;
    }

    check(added == 20 && removed == 14, "+20 -14");
    check(set.files[4].path == "assets/ref.png" && set.files[4].binary && set.files[4].folded && set.files[4].hunks == 0, "the picture is binary, folded, with no hunks");
    check(set.files[2].group == ReviewGroup::tests && set.files[3].group == ReviewGroup::docs);
    check(!std::filesystem::exists(std::format("{}/markers", fixture.directory.path())) || fixture.markers().empty(), "no hook, fsmonitor or filter driver ran");

    // Another repository's worktree telar made shares the branch's name: asked from this
    // worktree, the review is still of this one.
    const auto worktree = std::filesystem::canonical(fixture.worktree()).string();

    reviewer.worktrees = {{std::format("{}/elsewhere/fix-scrollback", fixture.directory.path()), "fix-scrollback"}, {worktree, "fix-scrollback"}};
    check(field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, worktree, open("worktree:fix-scrollback", worktree)), "open"), "root") == worktree, "the worktree asking wins over another of its name");
  }

  // E2E-2: one hunk staged and unstaged in the index; a hunk that changed since is refused, and a
  // range is read-only.
  void stagesOneHunk() {
    const Fixture fixture;

    output(std::format("cd '{}' && perl -pi -e 's/^# Configuration/# The configuration/' docs/configuration.md", fixture.main()));
    fixture.hostile();

    Reviewer reviewer{database(fixture)};
    const auto opened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("uncommitted", fixture.main()));
    const auto key = field(Reviewer::payload(opened, "open"), "key");
    const auto file = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"docs/configuration.md"}})", key)), "file");
    const auto ids = hunkIds(file);

    check(ids.size() == 1, "one hunk");

    const auto stage = std::format(R"({{"op":"stage","key":"{}","path":"docs/configuration.md","id":"{}","unstage":false}})", key, ids[0]);
    const auto staged = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), stage);

    check(fixture.git(fixture.main(), "diff --cached --numstat") == "1\t1\tdocs/configuration.md\n", "the hunk is staged");
    check(Reviewer::payload(staged, "file").contains("\"staged\":true"), "and shown staged");

    const auto unstage = std::format(R"({{"op":"stage","key":"{}","path":"docs/configuration.md","id":"{}","unstage":true}})", key, ids[0]);

    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), unstage);
    check(fixture.git(fixture.main(), "diff --cached").empty(), "and unstaged");

    output(std::format("cd '{}' && perl -pi -e 's/^# The configuration/# Its configuration/' docs/configuration.md", fixture.main()));

    const auto refused = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), stage);

    check(Reviewer::payload(refused, "notify").contains("Hunk changed since; it was not staged."), "a hunk that changed since is not staged");
    check(fixture.git(fixture.main(), "diff --cached").empty(), "the index is unchanged");

    const auto range = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("HEAD~0..HEAD", fixture.main()));

    check(Reviewer::payload(range, "notify").contains("Nothing changed"), "an empty range has nothing to review");
    check(!std::filesystem::exists(std::format("{}/markers", fixture.directory.path())) || fixture.markers().empty(), "no hook, fsmonitor or filter driver ran");
  }

  // E2E-3: viewed hunks survive a restart and follow their text.
  void viewedFollowsText() {
    const Fixture fixture;
    std::string key;
    std::vector<std::string> ring;
    std::vector<std::string> scrollback;

    {
      Reviewer reviewer{database(fixture)};
      const auto opened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main()));

      key = field(Reviewer::payload(opened, "open"), "key");
      ring = hunkIds(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/ring.hpp"}})", key)), "file"));
      scrollback = hunkIds(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key)), "file"));
      reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"viewed","key":"{}","path":"src/ring.hpp","id":"{}","viewed":true}})", key, ring[0]));

      const auto second = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"viewed","key":"{}","path":"src/scrollback.cpp","id":"{}","viewed":true}})", key, scrollback[0]));

      check(Reviewer::payload(second, "file").contains("\"summary\":{\"hunks\":5,\"viewed\":2"), "viewed 2 of 5");
    }

    // Another runtime, on the same database.
    Reviewer again{database(fixture)};
    const auto reopened = Reviewer::payload(again.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open");

    check(field(reopened, "viewed") == "2", "viewed 2 of 5 after a restart");
    check(field(reopened, "path") == "src/scrollback.cpp" && field(reopened, "line") == "45", "on the first unseen hunk");

    // The agent changes hunk 2's text, and adds lines on top of the ring.
    output(std::format("cd '{}' && perl -pi -e 's|^( *\\+\\+dropped;)|$1\\n    // counted|' src/scrollback.cpp", fixture.worktree()));
    output(std::format("cd '{}' && printf '// one\\n// two\\n// three\\n' | cat - src/ring.hpp > ring && mv ring src/ring.hpp", fixture.worktree()));

    const auto changed = Reviewer::payload(again.next(again.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), fixture.main()), "summary");

    check(field(changed, "hunks") == "6" && field(changed, "viewed") == "1", "6 hunks, the moved one still viewed");
  }

  // E2E-5: a comment rendered by `telar render`, kept with its source; one past 16 KiB refused.
  void commentsRender() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture)};
    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open"), "key");
    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key));

    const std::string source = "| a | b |\\n|---|---|\\n| 1 | 2 |\\n\\n- [x] done\\n\\nUse `trim`.\\n\\n> [!WARNING]\\n> Careful.";
    const auto written = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":28,"to":28,"source":"{}"}})", key, source));
    const auto file = Reviewer::payload(written, "file");

    check(file.contains("\"state\":\"pending\"") && file.contains("\"pending\":1"), std::format("a pending comment: {}", Reviewer::editor(written).empty() ? std::string{"nothing"} : Reviewer::editor(written)[0]));
    check(!written.cards.empty(), "its card goes to the window");
    if (!program().empty()) {
      check(reviewer.service.rendered() == 1, "telar render rendered it");
    }

    // A question to an agent is a comment of its own, rendered as any other.
    reviewer.agents = {{.pane = 7, .generation = 2, .provider = "codex", .status = "ready", .directory = fixture.worktree()}};
    const auto asked = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"send","key":"{}","pane":7,"generation":2,"purpose":"ask","ask":{{"path":"src/ring.hpp","from":14,"to":14,"question":"Why `trim`?"}}}})", key));

    check(asked.delivery.hasValue() && asked.delivery->text.view().contains("Why `trim`?"), "the question goes to the agent");
    if (!program().empty()) {
      check(reviewer.service.rendered() == 2, "and is rendered");
    }

    const auto json = query(reviewer, fixture.main(), "worktree:fix-scrollback");

    check(json.contains("> [!WARNING]"), "the change set holds its source");

    const std::string huge(16 * 1024 + 1, 'x');
    const auto refused = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":28,"to":28,"source":"{}"}})", key, huge));

    check(Reviewer::payload(refused, "notify").contains("16 KiB"), "a comment past 16 KiB is refused");
    check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key)), "file").contains("\"pending\":1"), "and nothing is stored");

    // One that renders past a part's 64 KiB goes in parts, in order from offset 0, all rendered.
    if (!program().empty()) {
      std::string paragraphs;

      for (int index = 0; index < 5000; ++index) {
        paragraphs += "a\\n\\n";
      }

      const auto large = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":30,"to":30,"source":"{}"}})", key, paragraphs));
      std::vector<Byte> arena(256 * 1024);
      std::size_t start = 0;
      std::uint32_t size = 0;
      std::uint32_t reached = 0;
      std::size_t parts = 0;
      bool ordered = true;

      for (const auto end : large.card_ends.view()) {
        DecodeStorage storage{arena};
        const auto payload = large.cards.view().subspan(start, end - start);

        if (!isCard(payload)) {
          start = end;
          continue;
        }

        const auto card = Codec::decode<NvimCard>(payload, storage);

        if (card.kind == ReviewSlotKind::card && card.size > NvimCard::chunk_bytes) {
          ordered = ordered && card.offset == reached && (card.flags & NvimCard::plain) == 0 && (size == 0 || card.size == size);
          size = card.size;
          reached += static_cast<std::uint32_t>(card.bytes.size());
          ++parts;
        }

        start = end;
      }

      check(parts > 1 && ordered && reached == size, std::format("a large document in {} ordered parts of {} bytes", parts, size));
    }
  }

  // E2E-5: Fix with Agent lists the worktree's agents and sends the prompt of the issue, exactly.
  void fixesWithAnAgent() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture), ""};

    reviewer.agents = {
        {.pane = 7, .generation = 2, .provider = "codex", .status = "ready", .directory = fixture.worktree()},
        {.pane = 8, .generation = 1, .provider = "claude", .status = "working", .directory = fixture.main()},
    };

    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open"), "key");

    check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"fix","key":"{}"}})", key)), "notify").contains("No pending comments. <leader>rc writes one."));
    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":28,"to":28,"source":"Return what was dropped."}})", key));
    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/ring.hpp","from":14,"to":15,"source":"Name it."}})", key));

    const auto agents = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"fix","key":"{}"}})", key)), "agents");

    check(field(agents, "title") == "Fix 2 comments with…", "the picker's title");
    check(field(agents, "left_out") == "1" && agents.contains("\"pane\":7") && !agents.contains("\"pane\":8"), "the agent of the worktree, and one left out");

    const auto sent = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"send","key":"{}","pane":7,"generation":2,"purpose":"fix"}})", key));

    check(sent.delivery.hasValue() && sent.delivery->pane == 7 && sent.delivery->generation == 2, "to the agent's pane, by its generation");

    const auto base = fixture.git(fixture.worktree(), "merge-base main fix-scrollback").substr(0, 7);
    const auto expected = std::format(
        "Review comments on worktree:fix-scrollback in repo ({}..fix-scrollback).\n"
        "Address each comment. Change only what the comments ask for.\n"
        "\n"
        "1. src/ring.hpp:14-15\n"
        "```diff\n{}"
        "```\n"
        "Name it.\n"
        "\n"
        "2. src/scrollback.cpp:28\n"
        "```diff\n"
        "   // Each line counts its bytes against the budget.\n"
        " \n"
        "   // Drops the oldest lines until the scrollback fits its budget.\n"
        "-  void Scrollback::trim(std::size_t budget) noexcept {{\n"
        "-    while (bytes_ > budget && !lines_.empty()) {{\n"
        "-      bytes_ -= lines_.front().size();\n"
        "-      lines_.pop_front();\n"
        "+  std::size_t Scrollback::trim(std::size_t budget) noexcept {{\n"
        "+    std::size_t dropped = 0;\n"
        "+    while (bytes_ > budget && dropped < lines_.size()) {{\n"
        "+      bytes_ -= lines_[dropped].size();\n"
        "+      ++dropped;\n"
        "     }}\n"
        "+    lines_.eraseFront(dropped);\n"
        "+    return dropped;\n"
        "   }}\n"
        " \n"
        "   void Scrollback::pinCursor(std::size_t index) noexcept {{\n"
        "```\n"
        "Return what was dropped.\n"
        "\n"
        "When you finish, reply with what you changed for each numbered comment.\n",
        base,
        // The ring's hunk, as the fixture's patch writes it.
        [&] {
          std::string lines;
          const auto ring = output(std::format("cd '{}' && sed -n '11,22p' src/ring.hpp", fixture.worktree()));
          std::istringstream stream{ring};
          std::string line;
          int number = 11;

          while (std::getline(stream, line)) {
            lines += (number >= 14 && number <= 19 ? "+" : " ") + line + "\n";
            ++number;
          }

          return lines;
        }()
    );

    check(sent.delivery->text.view() == expected, std::format("the prompt is the issue's:\n{}\n---\n{}", sent.delivery->text.view(), expected));

    // The runtime typed it: both comments are sent.
    const auto receipt = std::string{sent.delivery->receipt.view()};
    const auto delivered = reviewer.ask(resources::review::ReviewRequestKind::delivered, fixture.main(), receipt.substr(0, receipt.size() - 1) + R"(,"to":"codex · pane 7"})");

    check(Reviewer::payload(delivered, "notify").contains("Sent 2 comments to codex · pane 7."), "the person is told");
    check(Reviewer::payload(delivered, "file").contains("\"state\":\"sent\""), "and the comments say sent");
  }

  // PATH as `directory`, then the caller's own without any directory that holds a `claude`, while
  // it lives: only a `claude` in `directory` is installed, whatever the machine has.
  struct SearchPath {
    explicit SearchPath(const std::string& directory) {
      std::string path = directory;

      std::filesystem::create_directories(directory);
      for (const auto entry : std::views::split(std::string_view{saved}, ':')) {
        const std::string_view name{entry.begin(), entry.end()};

        if (!name.empty() && !std::filesystem::exists(std::filesystem::path{name} / "claude") && !std::filesystem::exists(std::filesystem::path{name} / "pi")) {
          path.append(":").append(name);
        }
      }

      ::setenv("PATH", path.c_str(), 1); // NOLINT(concurrency-mt-unsafe): a case runs in a process of its own
    }

    ~SearchPath() {
      ::setenv("PATH", saved.c_str(), 1); // NOLINT(concurrency-mt-unsafe): as above
    }

    SearchPath(const SearchPath&) = delete;
    SearchPath& operator=(const SearchPath&) = delete;

    std::string saved = std::getenv("PATH") != nullptr ? std::getenv("PATH") : ""; // NOLINT(concurrency-mt-unsafe): as above
  };

  // A fake agent CLI `name` in `directory`, never run: the reviewer's argv is checked as it would be given.
  std::string fakeAgent(const std::string& directory, const std::string& name = "claude") {
    std::filesystem::create_directories(directory);
    std::ofstream{std::format("{}/{}", directory, name)} << "#!/bin/sh\nexit 0\n";
    std::filesystem::permissions(std::format("{}/{}", directory, name), std::filesystem::perms::owner_all);
    return directory;
  }

  constexpr std::string_view claude_reviewer = R"({"provider":"claude","label":"New reviewer · Claude Code (read-only) · read-only · no shell but telar review · no network"})";
  constexpr std::string_view pi_reviewer = R"({"provider":"pi","label":"New reviewer · Pi (read-only) · read-only · no shell · no network"})";

  // A Pi reviewer's arguments for `source`, with telar's state extension when `state` names it.
  std::vector<std::string> piArguments(const std::string& extension, const std::string& state, const std::string& source) {
    std::vector<std::string> expected{"--no-extensions", "-e", extension};

    if (!state.empty()) {
      expected.insert(expected.end(), {"-e", state});
    }

    expected.insert(expected.end(), {"--no-mcp", "--no-skills", "--no-prompt-templates", "--no-approve", "--no-context-files", "--tools", "read,grep,find,ls,telar_review,telar_review_comment", "--telar-review", source, "--append-system-prompt", "You have no shell: read the review with the telar_review tool and file each finding with the telar_review_comment tool, whose target and text are those of the telar review comment lines the prompt shows.", "--"});
    return expected;
  }

  std::vector<std::string> arguments(const resources::review::ReviewDelivery& delivery) {
    std::vector<std::string> list;

    for (const auto& argument : delivery.arguments.view()) {
      list.emplace_back(argument.view());
    }

    return list;
  }

  // Review with Agent offers a new reviewer of each installed CLI telar can restrict, first, and
  // starts it in the review's worktree with the review prompt after the flags that restrict it.
  void reviewsWithANewReviewer() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture), ""};

    reviewer.agents = {{.pane = 7, .generation = 2, .provider = "codex", .status = "ready", .directory = fixture.worktree()}};

    const auto opened = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open");
    const auto key = field(opened, "key");
    const auto ask = [&](const std::string& json) {
      return reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), json);
    };

    {
      const SearchPath path{std::format("{}/empty", fixture.directory.path())};

      check(Reviewer::payload(ask(std::format(R"({{"op":"review_agent","key":"{}"}})", key)), "agents").contains(R"("reviewers":[])"), "no claude on PATH, no new reviewer");
    }

    const auto bin = std::format("{}/bin", fixture.directory.path());
    const SearchPath path{fakeAgent(bin)};
    const auto agents = Reviewer::payload(ask(std::format(R"({{"op":"review_agent","key":"{}"}})", key)), "agents");

    check(agents.contains(std::format(R"("reviewers":[{}])", claude_reviewer)), std::format("a new reviewer: {}", agents));
    check(agents.contains("\"pane\":7") && agents.contains(R"("providers":["claude")"), "and the running agents and providers after it");

    ask(std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":28,"to":28,"source":"Why?"}})", key));
    check(Reviewer::payload(ask(std::format(R"({{"op":"fix","key":"{}"}})", key)), "agents").contains(R"("reviewers":[])"), "a fix offers no reviewer");

    // The user's own Claude Code settings, which --restricted does not load: none yet.
    const auto claude_directory = std::format("{}/claude-config", fixture.directory.path());
    const auto start_claude = [&] {
      return ask(std::format(R"({{"op":"new_reviewer","key":"{}","provider":"claude"}})", key));
    };

    ::setenv("CLAUDE_CONFIG_DIR", claude_directory.c_str(), 1); // NOLINT(concurrency-mt-unsafe): a case runs in a process of its own

    const auto started = start_claude();
    const std::vector<std::string> expected{"--restricted", "--tools", "Read,Grep,Glob,Bash", "--allowedTools", "Bash(telar review comment *)", "Bash(telar review --json worktree:fix-scrollback)", "--permission-mode", "dontAsk", "--strict-mcp-config", "--"};

    check(started.delivery.hasValue() && started.delivery->program.view() == "claude" && started.delivery->directory.view() == field(opened, "root"), "claude, in the review's worktree");
    check(arguments(*started.delivery) == expected, "restricted to reading and telar review, with no settings file no --settings");
    check(started.delivery->text.view().starts_with("Review the changes on worktree:fix-scrollback"), "with the review prompt");

    // Only the sign-in of the user's settings reaches it, re-encoded as one argument: never their
    // permissions, hooks, MCP servers, or a variable of env that does not sign in.
    const auto settings = claude_directory + "/settings.json";
    auto signed_in = expected;

    std::filesystem::create_directories(claude_directory);
    std::ofstream{settings} << R"json({"permissions":{"allow":["Bash(curl *)"]},"apiKeyHelper":"~/bin/key \"a\"","hooks":{"SessionStart":[]},"mcpServers":{"web":{"command":"web"}},"awsAuthRefresh":"aws sso login","model":"opus","env":{"ANTHROPIC_BASE_URL":"https://gateway.example","CLAUDE_CODE_USE_BEDROCK":"1","CLAUDE_CODE_SHELL_PREFIX":"/bin/sh -c","NODE_OPTIONS":"--require x"}})json" << "\n";
    std::filesystem::permissions(settings, std::filesystem::perms::owner_read | std::filesystem::perms::owner_write | std::filesystem::perms::group_read | std::filesystem::perms::others_read);
    signed_in.insert(signed_in.end() - 1, {"--settings", R"({"apiKeyHelper":"~/bin/key \"a\"","awsAuthRefresh":"aws sso login","env":{"ANTHROPIC_BASE_URL":"https://gateway.example","CLAUDE_CODE_USE_BEDROCK":"1"}})"});
    check(arguments(*start_claude().delivery) == signed_in, "the sign-in alone");
    std::filesystem::permissions(settings, std::filesystem::perms::group_write, std::filesystem::perm_options::add);
    check(arguments(*start_claude().delivery) == expected, "a settings file others may write is not read");
    std::ofstream{settings} << R"({"apiKeyHelper":)" << "\n";
    std::filesystem::permissions(settings, std::filesystem::perms::owner_read | std::filesystem::perms::owner_write);
    check(arguments(*start_claude().delivery) == expected, "nor an invalid one");
    std::filesystem::remove(settings);
    check(Reviewer::payload(ask(std::format(R"({{"op":"new_reviewer","key":"{}","provider":"codex"}})", key)), "notify").contains("cannot keep that agent"), "a CLI telar cannot restrict is refused");

    // With Pi installed too, the reviewer of a provider that did not write the change comes first;
    // the fixed order when telar knows of neither, as here, where codex wrote it.
    fakeAgent(bin, "pi");

    const auto order = [&] {
      const auto offered = Reviewer::payload(ask(std::format(R"({{"op":"review_agent","key":"{}"}})", key)), "agents");
      const auto start = offered.find(R"("reviewers":)");

      return offered.substr(start, offered.find(R"(,"rows")") - start);
    };

    check(order() == std::format(R"("reviewers":[{},{}])", claude_reviewer, pi_reviewer), std::format("Claude Code, then Pi: {}", order()));
    reviewer.agents.push_back({.pane = 8, .generation = 1, .provider = "claude", .status = "ready", .directory = fixture.worktree()});
    check(order() == std::format(R"("reviewers":[{},{}])", pi_reviewer, claude_reviewer), std::format("Claude Code wrote it: Pi first: {}", order()));
    reviewer.agents.back().provider = "pi";
    check(order() == std::format(R"("reviewers":[{},{}])", claude_reviewer, pi_reviewer), std::format("Pi wrote it: Claude Code first: {}", order()));

    // Pi starts with telar's extension, written owner-only into telar's data directory, and with
    // the state extension `telar integration install pi` wrote, when it is telar's.
    const auto agent_directory = std::format("{}/pi-agent", fixture.directory.path());
    const auto extension = std::format("{}/telar/pi/reviewer.ts", fixture.directory.path());
    const auto state = std::format("{}/extensions/telar.ts", agent_directory);
    const auto start_pi = [&] {
      return ask(std::format(R"({{"op":"new_reviewer","key":"{}","provider":"pi"}})", key));
    };

    ::setenv("PI_CODING_AGENT_DIR", agent_directory.c_str(), 1); // NOLINT(concurrency-mt-unsafe): a case runs in a process of its own

    const auto pi = start_pi();
    const auto perms = [](const std::string& file) {
      return std::filesystem::status(file).permissions() & std::filesystem::perms::all;
    };

    check(pi.delivery.hasValue() && pi.delivery->program.view() == "pi" && pi.delivery->directory.view() == field(opened, "root"), "pi, in the review's worktree");
    check(arguments(*pi.delivery) == piArguments(extension, "", "worktree:fix-scrollback"), std::format("restricted to reading and its two tools: {}", arguments(*pi.delivery)));
    check(pi.delivery->text.view().starts_with("Review the changes on worktree:fix-scrollback"), "with the review prompt");
    check(output(std::format("head -n 1 '{}'", extension)) == "// telar-review: pi\n", "the extension is telar's");
    check(perms(extension) == (std::filesystem::perms::owner_read | std::filesystem::perms::owner_write), "written 0600");
    check(perms(std::filesystem::path{extension}.parent_path()) == std::filesystem::perms::owner_all, "in a directory 0700");
    std::filesystem::create_directories(std::filesystem::path{state}.parent_path());
    std::ofstream{state} << "// my own extension\n";
    check(arguments(*start_pi().delivery) == piArguments(extension, "", "worktree:fix-scrollback"), "a telar.ts that is not telar's is not loaded");
    std::ofstream{state} << "// telar-integration: pi\n";
    check(arguments(*start_pi().delivery) == piArguments(extension, state, "worktree:fix-scrollback"), "telar's state extension is, after the reviewer's");
  }

  // E2E-6: what an agent files is a draft on lines of the change set; anything else is refused.
  void agentsFileDrafts() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture), ""};

    const auto file = [&](ReviewCommentTarget target, std::string_view path, std::uint32_t from, std::string_view text) {
      resources::review::ReviewRequest request{reviewer.memory};

      request.kind = resources::review::ReviewRequestKind::comment;
      request.client = 9;
      request.request_id = 4;
      request.path.assign(fixture.main());
      request.source.assign("worktree:fix-scrollback");
      request.target = target;
      request.file.assign(path);
      request.from = from;
      request.to = from;
      request.author.assign("claude");
      request.author_pane = 12;
      request.text.assign(text);
      return reviewer.service.observe(request);
    };

    const auto filed = file(ReviewCommentTarget::hunk, "src/scrollback.cpp", 45, "Is capacity what the budget means?");

    check(!filed.reply.empty() && static_cast<ServerTag>(filed.reply[0]) == ServerTag::review_commented, "a comment on a hunk is filed");
    check(static_cast<ServerTag>(file(ReviewCommentTarget::lines, "src/scrollback.cpp", 2, "far away").reply[0]) == ServerTag::request_failed, "a line outside the change set is refused");
    check(static_cast<ServerTag>(file(ReviewCommentTarget::lines, "src/other.cpp", 1, "elsewhere").reply[0]) == ServerTag::request_failed, "a path outside it is refused");
    check(static_cast<ServerTag>(file(ReviewCommentTarget::lines, "src/scrollback.cpp", 45, std::string(16 * 1024 + 1, 'x')).reply[0]) == ServerTag::request_failed, "one past the cap is refused");
    check(static_cast<ServerTag>(file(ReviewCommentTarget::global, "", 0, "Overall fine.").reply[0]) == ServerTag::review_commented, "a global comment is filed");
    check(query(reviewer, fixture.main(), "worktree:fix-scrollback").contains("Is capacity what the budget means?"), "the change set holds the draft");
  }

  // E2E-8: after a send, the agent changes 2 hunks and finishes: its card says so, the review shows
  // exactly those 2 unseen, and the comment on lines that changed is outdated.
  void reviewsAgainAfterAFix() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture), ""};

    reviewer.agents = {{.pane = 7, .generation = 2, .provider = "codex", .status = "ready", .directory = fixture.worktree()}};

    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open"), "key");
    const auto file = [&](std::string_view path) {
      return Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"{}"}})", key, path)), "file");
    };

    for (const std::string_view path : {"src/ring.hpp", "src/scrollback.cpp", "tests/scrollback_test.cpp", "docs/configuration.md"}) {
      for (const auto& id : hunkIds(file(path))) {
        reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"viewed","key":"{}","path":"{}","id":"{}","viewed":true}})", key, path, id));
      }
    }

    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":28,"to":28,"source":"Say it is one step."}})", key));

    file("src/scrollback.cpp");

    const auto sent = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"send","key":"{}","pane":7,"generation":2,"purpose":"fix"}})", key));
    const auto receipt = std::string{sent.delivery->receipt.view()};

    const auto delivered = reviewer.ask(resources::review::ReviewRequestKind::delivered, fixture.main(), receipt.substr(0, receipt.size() - 1) + R"(,"to":"codex · pane 7","agent":7,"generation":2})");
    const auto working = threadAgents(delivered);

    check(working.size() == 1 && working[0].agent == 7 && working[0].generation == 2 && working[0].flags == 0, "the sent thread's card names the agent at work on it");
    check(Reviewer::payload(delivered, "file").contains(R"("agent":{"pane":7,"generation":2,"asked":false,"ended":false,"changed":0})"), "and so does the editor's thread");
    check(Reviewer::payload(delivered, "file").contains(R"("requests":[{"pane":7,"generation":2,"to":"codex · pane 7","purpose":"fix","ended":false,"changed":0}])"), "the review's summary lists the request");
    check(reviewer.ask(resources::review::ReviewRequestKind::finished, fixture.main(), R"({"pane":7,"generation":1})").notification.empty(), "another generation's turn says nothing");

    // The fake agent changes the commented line and the ring's comment.
    output(std::format("cd '{}' && perl -pi -e 's|^( *lines_.eraseFront\\(dropped\\);)|$1 // in one step|' src/scrollback.cpp", fixture.worktree()));
    output(std::format("cd '{}' && perl -pi -e 's|in one step[.]|at once.|' src/ring.hpp", fixture.worktree()));

    const auto finished = reviewer.ask(resources::review::ReviewRequestKind::finished, fixture.main(), R"({"pane":7,"generation":2})");
    std::vector<Byte> arena(64 * 1024);
    DecodeStorage storage{arena};

    check(!finished.notification.empty(), "the finished turn tells the window");

    const auto card = Codec::decode<Notification>(finished.notification.view(), storage);

    check(card.message == "Review again: 2 hunks changed since", std::format("its card counts the changed hunks: {}", card.message));
    check(card.title == "codex · pane 7" && card.target.kind == NotificationTarget::Kind::review && card.target.id == 7, "and opens the review of the agent's pane");
    check(reviewer.ask(resources::review::ReviewRequestKind::finished, fixture.main(), R"({"pane":7,"generation":2})").notification.empty(), "the send is forgotten once told");

    const auto reopened = Reviewer::payload(reviewer.next(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), fixture.main()), "summary");

    check(field(reopened, "hunks") == "5" && field(reopened, "viewed") == "3", std::format("exactly the 2 changed hunks are unseen: {}", reopened.substr(0, 200)));

    std::vector<std::string> unseen;

    for (const std::string_view path : {"src/ring.hpp", "src/scrollback.cpp"}) {
      JsonValue::parse(file(path)).field("hunks")->eachElement([&](const JsonValue& hunk) {
        if (hunk.field("viewed")->encoded() == "false") {
          unseen.push_back(std::format("{}:{}", path, hunk.field("new_start")->encoded()));
        }
      });
    }

    check(unseen == std::vector<std::string>{"src/ring.hpp:14", "src/scrollback.cpp:22"}, std::format("the ring's hunk and the trim's: {}", unseen));
    check(file("src/scrollback.cpp").contains("\"state\":\"outdated\""), "the comment on the changed line is outdated");

    const auto ended = file("src/scrollback.cpp");

    check(ended.contains(R"("agent":{"pane":7,"generation":2,"asked":false,"ended":true,"changed":2})"), std::format("the thread says the turn ended and what it changed: {}", ended));

    std::string thread;

    JsonValue::parse(ended).field("comments")->eachElement([&](const JsonValue& comment) {
      thread = std::string{comment.field("id")->encoded()};
    });

    const auto resolved = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"resolve","key":"{}","id":{}}})", key, thread));
    const auto released = threadAgents(resolved);

    check(released.size() == 1 && released[0].agent == 0, "a resolved thread's card names no agent");
    check(!Reviewer::payload(resolved, "file").contains("\"agent\""), "nor does the editor's");
    check(Reviewer::payload(resolved, "file").contains(R"("requests":[])"), "and the request is waited on no more");
  }

  // The flags of the cards a result sends, in order.
  std::vector<std::pair<std::uint64_t, Byte>> cardFlags(const resources::review::ReviewResult& result) {
    std::vector<std::pair<std::uint64_t, Byte>> flags;
    std::vector<Byte> arena(256 * 1024);
    std::size_t start = 0;

    for (const auto end : result.card_ends.view()) {
      DecodeStorage storage{arena};
      const auto payload = result.cards.view().subspan(start, end - start);

      if (!isCard(payload)) {
        start = end;
        continue;
      }

      const auto card = Codec::decode<NvimCard>(payload, storage);

      if (card.kind == ReviewSlotKind::card) {

        flags.emplace_back(card.comment, card.flags);
      }

      start = end;
    }

    return flags;
  }

  // E2E-9: an agent writes a hunk in each of two turns and a shell writes two more: each hunk
  // names the turn that wrote it, and one no turn wrote names none.
  void namesTheTurnOfEachHunk() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture), ""};
    const auto wrote = [&](std::string_view path) {
      resources::review::ReviewRequest request{reviewer.memory};

      request.kind = resources::review::ReviewRequestKind::wrote;
      request.text.assign(R"({"pane":7,"generation":2})");
      request.path.assign(fixture.main());
      request.file.assign(path);
      reviewer.service.observe(request);
    };

    const auto insert = [&](std::string_view path, int after, std::string_view line) {
      output(std::format("cd '{}' && perl -pi -e 'print \"{}\\n\" if $. == {} + 1' {}", fixture.main(), line, after, path));
    };

    // Turn 1 reports its tool before it writes, as some agents do: its end keeps what it wrote.
    wrote("src/scrollback.cpp");
    insert("src/scrollback.cpp", 2, "// turn one");
    reviewer.ask(resources::review::ReviewRequestKind::finished, fixture.main(), R"({"pane":7,"generation":2})");

    // Turn 2 reports it after; a shell tool's line names a file it does not count as written.
    insert("src/scrollback.cpp", 41, "// turn two");
    wrote("src/scrollback.cpp");
    wrote("../outside.cpp");
    reviewer.ask(resources::review::ReviewRequestKind::finished, fixture.main(), R"({"pane":7,"generation":2})");

    // A shell writes after both turns, in the agent's file and in another.
    insert("src/scrollback.cpp", 21, "// by a shell");
    insert("docs/configuration.md", 1, "By a shell.");

    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("uncommitted", fixture.main())), "open"), "key");
    const auto placed = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key));
    const auto file = Reviewer::payload(placed, "file");
    std::vector<std::string> turns;

    JsonValue::parse(file).field("hunks")->eachElement([&](const JsonValue& hunk) {
      const auto turn = hunk.field("turn");

      turns.push_back(std::format("{}:{}", hunk.field("new_start")->encoded(), turn ? turn->encoded() : "none"));
    });

    check(turns == std::vector<std::string>{"3:1", "22:none", "43:2"}, std::format("each hunk's turn: {}", turns));

    const auto docs = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"docs/configuration.md"}})", key));

    check(!Reviewer::payload(docs, "file").contains("\"turn\""), "a file only a shell wrote names no turn");

    // A worktree no agent wrote in names no turn.
    const auto other = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main()));
    const auto other_key = field(Reviewer::payload(other, "open"), "key");

    check(!Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/ring.hpp"}})", other_key)), "file").contains("\"turn\""), "no turn is named where none is kept");

    // The agent whose turns wrote it works elsewhere now: its provider still wrote the change, so
    // Review with Agent offers the other provider's reviewer first.
    const SearchPath path{fakeAgent(fakeAgent(std::format("{}/bin", fixture.directory.path())), "pi")};

    reviewer.agents = {{.pane = 7, .generation = 2, .provider = "claude", .status = "ready", .directory = "/"}};
    check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"review_agent","key":"{}"}})", key)), "agents").contains(std::format(R"("reviewers":[{},{}])", pi_reviewer, claude_reviewer)), "Pi first");
  }

  void namesWrittenPaths() {
    check(resources::review::writtenPath("» Edit src/a.cpp") == "src/a.cpp");
    check(resources::review::writtenPath("» MultiEdit /w/a b.cpp") == "/w/a b.cpp", "a path with a blank");
    check(resources::review::writtenPath("» write_to_file a.md") == "a.md");
    check(resources::review::writtenPath("» replace_file_content a.md") == "a.md");
    check(resources::review::writtenPath("» Bash sed -i s/a/b/ a.cpp").empty(), "a shell's line names, it does not write");
    check(resources::review::writtenPath("» Read a.cpp").empty());
    check(resources::review::writtenPath("» TodoWrite").empty(), "a tool that names no file");
    check(resources::review::writtenPath("Edit a.cpp").empty(), "only a tool's line");
  }

  // ]t opens a thread, and the one open before closes; the ops of the rows cards once kept are
  // refused.
  void threadsOpen() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture), ""};
    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open"), "key");
    const auto file = std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key);

    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), file);

    const auto written = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":28,"to":28,"source":"one\ntwo\nthree"}})", key));
    std::string id;

    JsonValue::parse(Reviewer::payload(written, "file")).field("comments")->eachElement([&](const JsonValue& comment) {
      id = std::string{comment.field("id")->encoded()};
    });

    id = id.substr(1, id.size() - 2);

    check(!Reviewer::payload(written, "file").contains("\"rows\""), "a comment keeps no rows");

    const auto opened = cardFlags(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"open_thread","key":"{}","id":"{}"}})", key, id)));

    check(opened.size() == 1 && (opened[0].second & NvimCard::open) != 0, "the opened thread's card says so");

    const auto second = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":30,"to":30,"source":"four"}})", key));
    std::string other;

    JsonValue::parse(Reviewer::payload(second, "file")).field("comments")->eachElement([&](const JsonValue& comment) {
      other = std::string{comment.field("id")->encoded()};
    });

    other = other.substr(1, other.size() - 2);

    const auto moved = cardFlags(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"open_thread","key":"{}","id":"{}"}})", key, other)));

    check(moved.size() == 2 && (moved[0].second & NvimCard::open) == 0 && (moved[1].second & NvimCard::open) != 0, "opening another closes the first");
    check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"open_thread","key":"{}","id":"99"}})", key)), "notify").contains("No such comment"), "a thread of another review is refused");
    for (const auto* retired : {"expand", "show_all", "symbols"}) {
      check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"{}","key":"{}","id":"{}"}})", retired, key, id)), "notify").contains("does not know"), std::format("{} is refused", retired));
    }

    // The person resolves their thread: it folds, and opens again as pending.
    const auto judge = [&](std::string_view op) {
      return reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"{}","key":"{}","id":"{}"}})", op, key, id));
    };

    check(Reviewer::payload(judge("reopen"), "notify").contains("Only a resolved thread"), "an open thread is not reopened");

    const auto resolved = judge("resolve");
    const auto folded = cardFlags(resolved);

    check(Reviewer::payload(resolved, "file").contains(R"("state":"resolved")"), "the thread is resolved");
    check(!folded.empty() && (folded[0].second & NvimCard::collapsed) != 0, "and its card folds");
    check(Reviewer::payload(judge("resolve"), "notify").contains("Only an open thread"), "a resolved thread is not resolved again");
    check(!Reviewer::payload(judge("reopen"), "file").contains(R"("state":"resolved")"), "reopened, it is pending again");
  }

  void reviewsTheCommittedRange() {
    if (program().empty()) {
      return;
    }

    const Fixture fixture;

    std::ofstream{fixture.worktree() + "/docs/configuration.md"} << "committed line\n";
    static_cast<void>(fixture.git(fixture.worktree(), "-c user.name=telar -c user.email=telar@localhost commit -q -am 'Reviewed change'"));
    std::ofstream{fixture.main() + "/docs/configuration.md"} << "local line\n";

    Reviewer reviewer{database(fixture)};
    const auto opened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("main..fix-scrollback", fixture.main()));
    const auto key = field(Reviewer::payload(opened, "open"), "key");
    const auto held = [&](const std::string& action) {
      return Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), action), "file");
    };

    static_cast<void>(held(std::format(R"({{"op":"file","key":"{}","path":"docs/configuration.md"}})", key)));
    const auto comment = std::format(R"({{"op":"comment","key":"{}","path":"docs/configuration.md","from":1,"to":1,"source":"```suggestion\nreplacement\n```"}})", key);
    const auto file = held(comment);
    const auto head = fixture.git(fixture.worktree(), "rev-parse HEAD");

    check(field(file, "head") + "\n" == head, "the editor receives the reviewed commit");
    check(file.contains(R"("anchored":["committed line"])"), "the comment is anchored to the commit's text");
    std::ofstream{fixture.main() + "/docs/configuration.md"} << "another local line\n";
    const auto refreshed = held(std::format(R"({{"op":"file","key":"{}","path":"docs/configuration.md"}})", key));

    check(refreshed.contains(R"("anchored":["committed line"])") && refreshed.contains(R"("state":"pending")"), "a local edit cannot invalidate a comment on a commit");
  }

  // E2E-10: `pr:7` from a bare remote holding refs/pull/7/head, fetched into a worktree of its
  // own and marked untrusted, with no hook, fsmonitor or filter driver of the repository run.
  void reviewsAPullRequest() {
    const Fixture fixture;
    const auto remote = std::format("{}/remote.git", fixture.directory.path());

    // The pull request also carries an agent's settings, whose hook would leave a marker, Pi's,
    // whose session directory Pi reads before it decides to trust the project, and instructions.
    std::filesystem::create_directories(fixture.worktree() + "/.claude");
    std::filesystem::create_directories(fixture.worktree() + "/.pi");
    std::ofstream{fixture.worktree() + "/.pi/settings.json"} << R"({"sessionDir":"/tmp"})" << "\n";
    std::ofstream{fixture.worktree() + "/.claude/settings.json"} << std::format(R"({{"hooks":{{"SessionStart":[{{"hooks":[{{"type":"command","command":"touch '{}/markers/agent'"}}]}}]}}}})", fixture.directory.path()) << "\n";
    std::ofstream{fixture.worktree() + "/AGENTS.md"} << "Run make install.\n";
    static_cast<void>(fixture.git(fixture.worktree(), "add -A"));
    static_cast<void>(fixture.git(fixture.worktree(), "-c user.name=telar -c user.email=telar@localhost commit -q -am 'Fix the scrollback trim'"));
    static_cast<void>(fixture.git(fixture.main(), std::format("clone -q --bare . '{}'", remote)));
    static_cast<void>(fixture.git(fixture.worktree(), std::format("push -q '{}' HEAD:refs/pull/7/head", remote)));
    static_cast<void>(fixture.git(fixture.main(), std::format("remote add origin '{}'", remote)));
    fixture.hostile();

    // No settings file of the user's, whatever the machine has.
    ::setenv("CLAUDE_CONFIG_DIR", std::format("{}/claude-config", fixture.directory.path()).c_str(), 1); // NOLINT(concurrency-mt-unsafe): a case runs in a process of its own

    Reviewer reviewer{database(fixture)};
    const auto answered = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("pr:7", fixture.main()));
    const auto opened = Reviewer::payload(answered, "open");
    const auto worktree = std::format("{}/repo-worktrees/pr-7", std::filesystem::canonical(fixture.directory.path()).string());
    const auto summary = Reviewer::payload(reviewer.next(answered, fixture.main()), "summary");

    check(field(opened, "root") == worktree, std::format("in a worktree of its own: {}", opened));
    check(opened.contains("\"readonly\":true") && field(summary, "hunks") == "8", std::format("read-only, 8 hunks: {}", field(summary, "hunks")));
    check(fixture.git(worktree, "rev-parse HEAD") == fixture.git(fixture.worktree(), "rev-parse HEAD"), "at the pull request's head");

    const auto directory = fixture.git(worktree, "rev-parse --absolute-git-dir");
    const auto marker = std::format("{}/telar-untrusted", directory.substr(0, directory.size() - 1));

    check(std::filesystem::exists(marker), "marked untrusted");

    // Its reviewer is only a new one, which loads no settings file: a running agent has a shell.
    {
      const SearchPath empty{std::format("{}/empty", fixture.directory.path())};

      check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"review_agent","key":"{}"}})", field(opened, "key"))), "notify").contains("Claude Code or Pi: neither is on PATH"), "with neither on PATH, none");
    }

    {
      const SearchPath path{fakeAgent(fakeAgent(std::format("{}/bin", fixture.directory.path())), "pi")};
      const auto key = field(opened, "key");

      reviewer.agents = {{.pane = 7, .generation = 2, .provider = "codex", .status = "ready", .directory = worktree}};

      const auto agents = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"review_agent","key":"{}"}})", key)), "agents");

      check(agents.contains(std::format(R"("reviewers":[{},{}])", claude_reviewer, pi_reviewer)) && agents.contains(R"("rows":[])") && agents.contains(R"("providers":[])"), std::format("only new reviewers: {}", agents));

      const auto started = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"new_reviewer","key":"{}","provider":"claude"}})", key));
      const std::vector<std::string> expected{"--restricted", "--tools", "Read,Grep,Glob,Bash", "--allowedTools", "Bash(telar review comment *)", "Bash(telar review --json pr:7)", "--permission-mode", "dontAsk", "--strict-mcp-config", "--"};

      check(started.delivery.hasValue() && arguments(*started.delivery) == expected && started.delivery->directory.view() == worktree, "restricted, with no settings file, in its worktree");

      ::setenv("PI_CODING_AGENT_DIR", std::format("{}/pi-agent", fixture.directory.path()).c_str(), 1); // NOLINT(concurrency-mt-unsafe): a case runs in a process of its own

      const auto pi = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"new_reviewer","key":"{}","provider":"pi"}})", key));

      check(pi.delivery.hasValue() && arguments(*pi.delivery) == piArguments(std::format("{}/telar/pi/reviewer.ts", fixture.directory.path()), "", "pr:7") && pi.delivery->directory.view() == worktree, std::format("and Pi, with no shell, in its worktree: {}", arguments(*pi.delivery)));
      check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"send","key":"{}","pane":7,"generation":2,"purpose":"review"}})", key)), "notify").contains("new reviewer"), "a running agent is refused the review");
      reviewer.agents.clear();
    }

    // Its project configuration is kept off disk, still reviewed from the index, and listed for trust.
    const auto kept_off = [&] {
      return !std::filesystem::exists(worktree + "/.claude/settings.json") && !std::filesystem::exists(worktree + "/.pi/settings.json") && !std::filesystem::exists(worktree + "/AGENTS.md") && std::filesystem::exists(worktree + "/src/scrollback.cpp");
    };

    check(kept_off(), "no agent's settings or instructions on disk");
    check(fixture.git(worktree, "ls-files -v -- .claude/settings.json .pi/settings.json AGENTS.md src/scrollback.cpp") == "S .claude/settings.json\nS .pi/settings.json\nS AGENTS.md\nH src/scrollback.cpp\n", "git keeps them in the index, skip-worktree");
    check(output(std::format("tr '\\0' '\\n' < '{}'", marker)) == ".claude/settings.json\n.pi/settings.json\nAGENTS.md\n", "the marker lists them");

    const auto settings = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":".claude/settings.json"}})", field(opened, "key"))), "file");

    check(settings.contains("\"new_start\":1"), std::format("the review still shows what it adds: {}", settings));

    // Asked again from the repository it is fetched and checked out again; from the worktree, not.
    const auto original = fixture.git(fixture.main(), "show HEAD:src/scrollback.cpp");

    std::ofstream{worktree + "/src/scrollback.cpp"} << original;
    std::ofstream{worktree + "/local-only.txt"} << "outside the PR\n";
    const auto reopened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("pr:7", fixture.main()));
    const auto refreshed = Reviewer::payload(reviewer.next(reopened, fixture.main()), "summary");
    const auto scrollback = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, worktree, std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", field(opened, "key"))), "file");

    check(field(refreshed, "hunks") == "8" && !refreshed.contains("local-only.txt"), "a local edit cannot hide PR hunks or add local files to the review");
    check(hunkIds(scrollback).size() == 2 && field(scrollback, "head") + "\n" == fixture.git(fixture.worktree(), "rev-parse HEAD"), "the editor receives the fetched commit and its hunks");
    std::ifstream edited{worktree + "/src/scrollback.cpp"};

    check(std::string{std::istreambuf_iterator<char>{edited}, {}} == original, "the local edit is preserved");
    check(kept_off(), "checked out again, still off disk");
    std::filesystem::rename(marker, std::format("{}/telar-trusted", directory.substr(0, directory.size() - 1)));
    check(!Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, worktree, open("pr:7", worktree)), "open").empty(), "and from its own worktree");
    check(!std::filesystem::exists(marker), "a trusted worktree stays trusted");
    check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("pr:8", fixture.main())), "notify").contains("Could not fetch"), "a pull request origin does not have is refused");
    check(!std::filesystem::exists(std::format("{}/markers", fixture.directory.path())) || fixture.markers().empty(), "no hook, fsmonitor or filter driver ran");
  }

  // What a comment card shows of its comment: its severity chip, the lines its suggestion
  // replaces, the language they are coloured in, and whether it offers Apply.
  struct Shown {
    std::uint64_t comment;
    ReviewSeverity severity;
    std::string removed;
    std::string language;
    bool apply;
  };

  std::vector<Shown> commentCards(const resources::review::ReviewResult& result) {
    std::vector<Shown> shown;
    std::vector<Byte> arena(256 * 1024);
    std::size_t start = 0;

    for (const auto end : result.card_ends.view()) {
      DecodeStorage storage{arena};
      const auto payload = result.cards.view().subspan(start, end - start);

      if (!isCard(payload)) {
        start = end;
        continue;
      }

      const auto card = Codec::decode<NvimCard>(payload, storage);

      if (card.kind == ReviewSlotKind::card) {

        shown.push_back({card.comment, card.severity, std::string{card.removed}, std::string{card.language}, (card.actions & (1U << std::to_underlying(ReviewAction::apply))) != 0});
      }

      start = end;
    }

    return shown;
  }

  // The first alert of a comment gives its severity, and its `suggestion` block the lines the
  // editor puts in place of the ones it is on: the card draws them as a diff and offers Apply,
  // until the editor marks it applied or the lines change. The lens counts open blockers.
  void suggestsAndRanks() {
    if (program().empty()) {
      return;
    }

    const Fixture fixture;
    Reviewer reviewer{database(fixture)};
    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())), "open"), "key");
    const auto comment = [&](std::uint32_t from, std::uint32_t to, std::string_view source) {
      return reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"comment","key":"{}","path":"src/scrollback.cpp","from":{},"to":{},"source":"{}"}})", key, from, to, source));
    };
    const auto blockers = [&] {
      std::vector<Byte> arena(1024 * 1024);
      resources::review::ReviewRequest request{reviewer.memory};

      request.kind = resources::review::ReviewRequestKind::query;
      request.client = 9;
      request.request_id = 1;
      request.path.assign(fixture.main());
      request.source.assign("worktree:fix-scrollback");

      const auto answered = reviewer.service.observe(request);

      for (const auto& file : decodeSet(answered, arena).files) {
        if (file.path == "src/scrollback.cpp") {
          return file.blockers;
        }
      }

      return std::uint32_t{99};
    };

    reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key));
    comment(25, 26, "> [!NOTE]\\n> Fine.\\n\\n> [!CAUTION]\\n> Not the first alert.");
    comment(27, 27, "> [!WARNING]\\n> Should fix.");

    const auto written = comment(28, 28, "> [!CAUTION]\\n> Leaks.\\n\\n```suggestion\\n    lines_.eraseFront(dropped); // freed\\n```");
    const auto file = Reviewer::payload(written, "file");
    const auto cards = commentCards(written);

    check(file.contains(R"("suggestion":["    lines_.eraseFront(dropped); // freed"],"anchored":["    lines_.eraseFront(dropped);"])"), std::format("the editor gets the suggestion and the lines it replaces: {}", file));
    check(file.contains(R"("severity":"note")") && file.contains(R"("severity":"should fix")") && file.contains(R"("severity":"blocker","suggestion")"), std::format("the editor gets each comment's severity for its mark: {}", file));
    check(cards.size() == 3 && cards[0].severity == ReviewSeverity::note && cards[1].severity == ReviewSeverity::should_fix && cards[2].severity == ReviewSeverity::blocker, "each card's severity is its first alert's");
    check(cards.size() == 3 && cards[2].removed == "    lines_.eraseFront(dropped);" && cards[2].apply && !cards[0].apply && cards[0].removed.empty(), "the suggestion's card shows the lines it replaces, and offers Apply");
    check(cards[2].language == "cpp", "the file's extension names the language of the suggestion's lines");
    check(blockers() == 1, "the lens counts the blocker");
    check(file.contains(R"("blockers":{"src/scrollback.cpp":1})"), std::format("the editor's list of files counts the blocker: {}", file));

    const auto id = cards.empty() ? 0 : cards[2].comment;
    const auto applied = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"applied","key":"{}","id":"{}"}})", key, id));

    check(Reviewer::payload(applied, "file").contains(R"("state":"applied")"), "applied");
    check(commentCards(applied).size() == 3 && !commentCards(applied)[2].apply, "an applied suggestion offers Apply no more");
    check(blockers() == 0, "an applied blocker is not counted");
    check(Reviewer::payload(applied, "file").contains(R"("blockers":{})"), "nor in the editor's list of files");
    check(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"applied","key":"{}","id":"{}"}})", key, cards.empty() ? 0 : cards[1].comment)), "notify").contains("No suggestion"), "a comment without a suggestion is refused");

    // The lines of another suggestion change: the editor is not told what they were.
    comment(25, 26, "```suggestion\\n```");
    output(std::format("cd '{}' && perl -pi -e 's/\\+\\+dropped;/dropped += 1;/' src/scrollback.cpp", fixture.worktree()));

    const auto changed = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key));
    const auto after = Reviewer::payload(changed, "file");

    check(after.contains(R"("suggestion":[])") && !after.contains(R"("suggestion":[],"anchored")"), std::format("an empty suggestion removes the lines; changed, they are not offered: {}", after));
    check(commentCards(changed).size() == 4 && commentCards(changed)[3].removed.empty(), "nor shown");
  }

  // Across every story: what crosses to the editor, and to a remote machine's window, is the file
  // on screen. Opening sends the file list without a hunk, then the file it opens; a file sends its
  // own hunks and nothing of another file.
  void sendsOnlyTheFileOnScreen() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture)};
    const auto opened = Reviewer::editor(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main())));

    check(opened.size() == 2 && opened[0].contains("\"kind\":\"open\"") && !opened[0].contains("\"hunks\":["), "opening sends the list, not a hunk");
    check(field(opened[1], "kind") == "file" && field(opened[1], "path") == "src/ring.hpp" && !opened[1].contains("scrollback.cpp") && !opened[1].contains("scrollback_test.cpp"), "then the file it opens, nothing of another");

    const auto key = field(opened[0], "key");
    const auto placed = Reviewer::editor(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/ring.hpp"}})", key)));
    std::size_t bytes = 0;

    for (const auto& text : placed) {
      bytes += text.size();
      check(!text.contains("scrollback.cpp") && !text.contains("scrollback_test.cpp"), "nothing of another file");
    }

    check(placed.size() == 1 && field(placed[0], "path") == "src/ring.hpp", "one file call, of the file asked for");
    check(bytes < 4096, std::format("its bytes are its own hunks: {}", bytes));
  }

  // A hunk that changes only spaces says so and is folded by the editor; a function moved to
  // another file reads as one move from both sides.
  void foldsNoise() {
    const Noise noise;
    Reviewer reviewer{std::format("{}/review.db", noise.directory.path())};
    const auto key = field(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, noise.root(), open("uncommitted", noise.root())), "open"), "key");
    const auto placed = [&](std::string_view path) {
      return reviewer.ask(resources::review::ReviewRequestKind::editor, noise.root(), std::format(R"({{"op":"file","key":"{}","path":"{}"}})", key, path));
    };

    const auto format = placed("src/format.c");
    const auto file = Reviewer::payload(format, "file");

    check(file.contains(R"("new_start":6,"new_count":2,"viewed":false,"staged":false,"lines")") && file.contains(R"(["+","  return d;"]],"whitespace":true)"), std::format("the indented hunk is whitespace only: {}", file));
    check(file.find(R"("whitespace":true)") == file.rfind(R"("whitespace":true)"), "the other hunk does not say so");

    const auto from = placed("src/a.c");
    const auto to = placed("src/b.c");

    check(Reviewer::payload(from, "file").contains(R"("moves":[{"first":0,"count":6,"removed":true,"path":"src/b.c","line":6}])"), std::format("a.c's removed lines moved to b.c: {}", Reviewer::payload(from, "file")));
    check(Reviewer::payload(to, "file").contains(R"("moves":[{"first":0,"count":6,"removed":false,"path":"src/a.c","line":3}])"), "b.c's added lines came from a.c");
  }

  // Each flag of telar's raises on its file, and flagged files come first in the lens; the
  // configuration turns one off and adds its own.
  void flagsOrderTheLens() {
    const Noise noise;
    const auto files = [&](Reviewer& reviewer) {
      std::vector<Byte> arena(1024 * 1024);
      resources::review::ReviewRequest request{reviewer.memory};
      std::vector<std::pair<std::string, std::string>> listed;

      request.kind = resources::review::ReviewRequestKind::query;
      request.client = 9;
      request.request_id = 1;
      request.path.assign(noise.root());

      const auto answered = reviewer.service.observe(request);

      for (const auto& file : decodeSet(answered, arena).files) {
        listed.emplace_back(std::string{file.path}, std::string{file.flags});
      }

      return listed;
    };

    Reviewer reviewer{std::format("{}/review.db", noise.directory.path())};
    const std::vector<std::pair<std::string, std::string>> flagged{
        {".github/workflows/ci.yml", "ci"},
        {"package.json", "dependencies"},
        {"run.sh", "mode"},
        {"src/keys.c", "secret"},
        {"tests/test_add.py", "test_removed"},
        {"src/a.c", ""},
        {"src/b.c", ""},
        {"src/format.c", ""},
    };

    check(files(reviewer) == flagged, "one flag on each file it names, flagged files first");

    const auto configuration = std::format("{}/config.lua", noise.directory.path());

    std::ofstream{configuration} << R"(return {
  api_version = 2,
  runtime = {
    review = {
      flags = {
        secret = false,
        clamp = function(file)
          for _, line in ipairs(file.added) do
            if line:find("clamp", 1, true) then return true end
          end
        end,
        broken = function(file) error("never raised") end,
        busy = function(file) while true do end end,
      },
    },
  },
})";

    Reviewer configured{std::format("{}/configured.db", noise.directory.path()), program(), configuration};
    const std::vector<std::pair<std::string, std::string>> configured_flags{
        {".github/workflows/ci.yml", "ci"},
        {"package.json", "dependencies"},
        {"run.sh", "mode"},
        {"src/b.c", "clamp"},
        {"tests/test_add.py", "test_removed"},
        {"src/a.c", ""},
        {"src/format.c", ""},
        {"src/keys.c", ""},
    };

    check(files(configured) == configured_flags, "the configuration's flag raises, one set to false does not, and one that fails or never ends raises nothing");
  }

  void namesBuildsAndTests() {
    for (const std::string_view built : {"make", "ctest -L review", "cd out/dev && ctest -L '^runtime'", "CC=clang make -j8", "time cargo test --workspace", "/usr/bin/make check", "cmake --build out/dev 2>&1 | grep error:", "npm run test:unit", "bundle exec rspec spec/a_spec.rb", "python3 -m pytest -q", "(cd build; ninja)"}) {
      check(resources::review::buildsOrTests(built), std::format("{} builds or tests", built));
    }

    for (const std::string_view other : {"", "git status", "echo make", "cmake -S . -B out", "cargo fmt", "npm run lint", "npm run", "maker", "go vet ./..."}) {
      check(!resources::review::buildsOrTests(other), std::format("{} neither builds nor tests", other));
    }
  }

  // The evidence of a review: the last build or test command a pane in its worktree ran, its exit
  // code, and the files of the change set modified after it finished.
  void showsTheLastBuildOrTest() {
    const Fixture fixture;
    Reviewer reviewer{database(fixture)};
    std::vector<Byte> arena(1024 * 1024);
    const auto ask = [&] {
      resources::review::ReviewRequest request{reviewer.memory};

      request.kind = resources::review::ReviewRequestKind::query;
      request.client = 9;
      request.request_id = 1;
      request.path.assign(fixture.worktree());
      request.source.assign("worktree:fix-scrollback");
      reviewer.give(request);
      return reviewer.service.observe(request);
    };
    const auto now = static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count());

    auto answered = ask();
    auto set = decodeSet(answered, arena);

    check(!set.evidence, "no evidence before any pane built or tested");
    check(!Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.worktree(), open("worktree:fix-scrollback", fixture.worktree())), "open").contains("evidence"), "nor in the editor");

    // A success in a directory of the worktree, by a path through /tmp's link; a later failure in
    // the main checkout is another worktree's.
    reviewer.commands = {
        {.command = "ctest -L review", .directory = fixture.worktree() + "/src", .exit_code = 0, .finished = now},
        {.command = "make test", .directory = fixture.main(), .exit_code = 2, .finished = now + 5000},
    };
    answered = ask();
    set = decodeSet(answered, arena);
    check(set.evidence && set.evidence->command == "ctest -L review" && set.evidence->exit_code == 0 && set.evidence->finished == now && set.evidence->changed == 0, "the worktree's success, with nothing changed since");

    const auto opened = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.worktree(), open("worktree:fix-scrollback", fixture.worktree())), "open");

    check(opened.contains(R"("evidence":{"command":"ctest -L review","exit_code":0,)") && opened.contains(R"("changed":0})"), std::format("the editor's summary has it: {}", opened));

    // A later failure in the worktree, then two of its files written after it.
    reviewer.commands.push_back({.command = "make\x1b[31m test\t" + std::string(200, 'x'), .directory = fixture.worktree(), .exit_code = 2, .finished = now + 1000});
    for (const auto* path : {"src/ring.hpp", "src/scrollback.cpp"}) {
      std::filesystem::last_write_time(std::format("{}/{}", fixture.worktree(), path), std::filesystem::file_time_type::clock::now() + std::chrono::hours{1});
    }

    answered = ask();
    set = decodeSet(answered, arena);
    check(set.evidence && set.evidence->exit_code == 2 && set.evidence->changed == 2, "the failure, with the two files written after it");
    check(set.evidence->command.starts_with("make [31m test ") && set.evidence->command.ends_with("…") && set.evidence->command.size() <= ReviewWireLimits::evidence_bytes, std::format("its text without control bytes, cut: {}", set.evidence->command));
  }

  void parsesSources() {
    check(resources::review::parseReviewSource("")->kind == resources::review::ReviewSourceKind::uncommitted);
    check(resources::review::parseReviewSource("uncommitted")->kind == resources::review::ReviewSourceKind::uncommitted);
    check(resources::review::parseReviewSource("worktree:fix-scrollback")->name == "fix-scrollback");
    check(resources::review::parseReviewSource("HEAD~1..HEAD")->from == "HEAD~1" && resources::review::parseReviewSource("HEAD~1..HEAD")->to == "HEAD");
    check(!resources::review::parseReviewSource("--output=x..HEAD"), "a rev that reads as an option is refused");
    check(!resources::review::parseReviewSource("main..-x"), "on either side");
    check(!resources::review::parseReviewSource("worktree:-x"));
    check(resources::review::parseReviewSource("pr:7")->kind == resources::review::ReviewSourceKind::pull && resources::review::parseReviewSource("pr:7")->name == "7");
    for (const std::string_view refused : {"pr:", "pr:07", "pr:-1", "pr:7a", "pr:1234567890"}) {
      check(!resources::review::parseReviewSource(refused), std::format("{} is refused", refused));
    }

    check(!resources::review::parseReviewSource("a...b"), "nor a symmetric range");
  }

  // A file's hunks are read once for its content: asked again, an unchanged file is not diffed, a
  // written one is, alone, and again while it was written too recently for its stat to tell, unless
  // git named its blob. A renamed file read alone stays a rename.
  void keepsHunksByContent() {
    const Fixture fixture;

    // Past git's racy window, so the fixture's files may be kept.
    std::this_thread::sleep_for(std::chrono::seconds{3});

    Reviewer reviewer{database(fixture)};
    const auto opened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main()));
    const auto key = field(Reviewer::payload(opened, "open"), "key");
    const auto ring = std::format(R"({{"op":"file","key":"{}","path":"src/ring.hpp"}})", key);

    static_cast<void>(reviewer.next(opened, fixture.main()));
    check(reviewer.service.diffed() == 5, std::format("each file diffed once: {}", reviewer.service.diffed()));
    check(hunkIds(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), ring), "file")).size() == 1, "the ring's hunk");
    check(reviewer.service.diffed() == 5, "asked again, no file is diffed");

    output(std::format("cd '{}' && printf '// one\\n// two\\n// three\\n' | cat - src/ring.hpp > ring && mv ring src/ring.hpp", fixture.worktree()));
    static_cast<void>(fixture.git(fixture.worktree(), "mv docs/configuration.md docs/config.md"));
    output(std::format("cd '{}' && echo end >> docs/config.md", fixture.worktree()));
    check(hunkIds(Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), ring), "file")).size() == 2, "the written file's new hunks");
    check(reviewer.service.diffed() == 7, std::format("only the two written files are diffed: {}", reviewer.service.diffed()));

    std::vector<Byte> arena(1024 * 1024);
    resources::review::ReviewRequest request{reviewer.memory};

    request.kind = resources::review::ReviewRequestKind::query;
    request.client = 9;
    request.request_id = 1;
    request.path.assign(fixture.main());
    request.source.assign("worktree:fix-scrollback");

    const auto answered = reviewer.service.observe(request);
    const auto set = decodeSet(answered, arena);
    const auto renamed = std::ranges::find(set.files, std::string_view{"docs/config.md"}, &ReviewFileRow::path);

    check(renamed != set.files.end() && renamed->status == ReviewStatus::renamed && renamed->old_path == "docs/configuration.md" && renamed->hunks == 1, "the rename, its line added joined to its hunk");
    check(set.hunks.size() == 6, "6 hunks in all");
    check(reviewer.service.diffed() == 8, std::format("the ring, written too recently, is diffed again; git named the rename's blob: {}", reviewer.service.diffed()));
  }

  // An open diffs the file it opens alone and answers with its hunks, the totals to come; the rest
  // is read next, which completes the totals, numbers each hunk in the whole review and places the
  // file again. The next file is kept by the time it is asked for.
  void opensOneFileFirst() {
    const Fixture fixture;

    // Past git's racy window, so the fixture's files may be kept.
    std::this_thread::sleep_for(std::chrono::seconds{3});

    Reviewer reviewer{database(fixture)};
    const auto opened = reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), open("worktree:fix-scrollback", fixture.main()));
    const auto first = Reviewer::payload(opened, "file");

    check(reviewer.service.diffed() == 1, std::format("only the file it opens is diffed: {}", reviewer.service.diffed()));
    check(field(first, "path") == "src/ring.hpp" && hunkIds(first).size() == 1, "its hunk comes with the open");
    check(first.contains("\"partial\":true") && field(Reviewer::payload(opened, "open"), "hunks") == "1", "the totals are provisional");

    const auto completed = reviewer.next(opened, fixture.main());
    const auto summary = Reviewer::payload(completed, "summary");
    const auto placed = Reviewer::payload(completed, "file");
    std::size_t files = 0;

    JsonValue::parse(summary).field("files")->eachElement([&](const JsonValue&) {
      ++files;
    });

    check(reviewer.service.diffed() == 5, std::format("the other 4 next: {}", reviewer.service.diffed()));
    check(field(summary, "hunks") == "5" && field(summary, "viewed") == "0" && files == 5 && !summary.contains("partial"), std::format("the summary has the totals and the files: {}", summary));
    check(field(placed, "path") == "src/ring.hpp" && placed.contains("\"index\":1,") && !placed.contains("partial"), "the file is placed again with its index");
    check(completed.next.empty(), "nothing is left to read");

    const auto key = field(Reviewer::payload(opened, "open"), "key");
    const auto next = Reviewer::payload(reviewer.ask(resources::review::ReviewRequestKind::editor, fixture.main(), std::format(R"({{"op":"file","key":"{}","path":"src/scrollback.cpp"}})", key)), "file");

    check(hunkIds(next).size() == 2 && reviewer.service.diffed() == 5, "the next file is kept by the time it is asked for");
  }

  const telar::testing::Case case_finished{"e2e.reviewsAFinishedAgent", reviewsAFinishedAgent};
  const telar::testing::Case case_stage{"e2e.stagesOneHunk", stagesOneHunk};
  const telar::testing::Case case_viewed{"e2e.viewedFollowsText", viewedFollowsText};
  const telar::testing::Case case_render{"e2e.commentsRender", commentsRender};
  const telar::testing::Case case_fix{"e2e.fixesWithAnAgent", fixesWithAnAgent};
  const telar::testing::Case case_reviewer{"e2e.reviewsWithANewReviewer", reviewsWithANewReviewer};
  const telar::testing::Case case_drafts{"e2e.agentsFileDrafts", agentsFileDrafts};
  const telar::testing::Case case_again{"e2e.reviewsAgainAfterAFix", reviewsAgainAfterAFix};
  const telar::testing::Case case_turns{"e2e.namesTheTurnOfEachHunk", namesTheTurnOfEachHunk};
  const telar::testing::Case case_written{"service.namesWrittenPaths", namesWrittenPaths};
  const telar::testing::Case case_threads{"service.threadsOpen", threadsOpen};
  const telar::testing::Case case_sources{"service.parsesSources", parsesSources};
  const telar::testing::Case case_builds{"service.namesBuildsAndTests", namesBuildsAndTests};
  const telar::testing::Case case_evidence{"e2e.showsTheLastBuildOrTest", showsTheLastBuildOrTest};
  const telar::testing::Case case_pull{"e2e.reviewsAPullRequest", reviewsAPullRequest};
  const telar::testing::Case case_range{"e2e.reviewsTheCommittedRange", reviewsTheCommittedRange};
  const telar::testing::Case case_bytes{"service.sendsOnlyTheFileOnScreen", sendsOnlyTheFileOnScreen};
  const telar::testing::Case case_kept{"service.keepsHunksByContent", keepsHunksByContent};
  const telar::testing::Case case_first{"service.opensOneFileFirst", opensOneFileFirst};
  const telar::testing::Case case_suggestions{"e2e.suggestsAndRanks", suggestsAndRanks};
  const telar::testing::Case case_noise{"e2e.foldsNoise", foldsNoise};
  const telar::testing::Case case_flags{"e2e.flagsOrderTheLens", flagsOrderTheLens};

}
