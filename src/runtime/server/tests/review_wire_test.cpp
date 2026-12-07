#include <cstdlib>

import std;
import telar.testing;
import telar.platform.fs;
import telar.runtime.server.tests.protocol_peer;
import telar.runtime.server.tests.runtime_host;
import telar.wire.review;
import telar.wire.vocabulary;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  void git(const std::string& where, std::string_view arguments) {
    const auto command = std::format("cd '{}' && GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c user.name=telar -c user.email=telar@localhost {} > /dev/null", where, arguments);

    check(std::system(command.c_str()) == 0, command);
  }

  // A client reads a worktree's change set and files a comment on it, and is refused a line the
  // change set does not hold: `telar review --json` and `telar review comment`, end to end.
  void testAClientReadsAndCommentsOnAReview() {
    TemporaryDirectory home{"/tmp/telar-review-wire-XXXXXX"};
    const std::string root{home.path()};
    const std::string work = root + "/work";

    // The review's comments are this case's own.
    ::setenv("HOME", root.c_str(), 1);                        // NOLINT(concurrency-mt-unsafe): the runtime host starts after it, in this process
    ::setenv("XDG_STATE_HOME", (root + "/state").c_str(), 1); // NOLINT(concurrency-mt-unsafe): the runtime host starts after it, in this process
    ::setenv("XDG_DATA_HOME", (root + "/data").c_str(), 1);   // NOLINT(concurrency-mt-unsafe): the runtime host starts after it, in this process
    std::filesystem::create_directories(work);
    std::ofstream{work + "/notes.md"} << "one\ntwo\nthree\n";
    git(work, "init -q -b main");
    git(work, "add -A");
    git(work, "commit -q -m first");
    std::ofstream{work + "/notes.md"} << "one\n2\nthree\n";

    RuntimeHost host;
    ProtocolPeer coordinator{host.socket()};
    const auto read = coordinator.exchange<ReviewChangeSet>(QueryReview{.request_id = 1, .path = work, .source = ""});

    check(read.source == "uncommitted" && read.files.size() == 1 && read.files[0].path == "notes.md", "the change set lists the changed file");
    check(read.hunks.size() == 1 && read.hunks[0].new_start == 2 && read.comments.empty(), "with its one hunk");

    const auto commented = coordinator.exchange<ReviewCommented>(ReviewComment{.request_id = 2, .path = work, .target = ReviewCommentTarget::lines, .file = "notes.md", .from = 2, .to = 2, .pane_id = 7, .text = "**Two**, as a word"});
    const auto again = coordinator.exchange<ReviewChangeSet>(QueryReview{.request_id = 3, .path = work, .source = ""});

    check(commented.id != 0 && again.comments.size() == 1 && again.comments[0].id == commented.id, "the comment is filed");
    check(again.comments[0].state == ReviewCommentState::draft && again.comments[0].from == 2, "as a draft on its line");

    bool refused = false;

    try {
      static_cast<void>(coordinator.exchange<ReviewCommented>(ReviewComment{.request_id = 4, .path = work, .target = ReviewCommentTarget::lines, .file = "notes.md", .from = 90, .to = 90, .text = "far"}));
    } catch (const ProtocolFailure&) {
      refused = true;
    }

    check(refused, "a line the change set does not hold is refused");
  }

  const telar::testing::Case case_review{"review_wire.a_client_reads_and_comments_on_a_review", testAClientReadsAndCommentsOnAReview};

}
