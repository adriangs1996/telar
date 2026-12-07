import std;
import telar.testing;
import telar.testing.test_memory;
import telar.base.memory.allocators;
import telar.runtime.resources.files.moves;
import telar.runtime.transport.connection;
import telar.wire.files;
import telar.wire.vocabulary;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;
  using namespace telar::runtime::resources;
  using namespace telar::runtime::resources::files;

  std::vector<Byte> answer(ConcurrentMemory& memory, std::uint64_t request, std::span<const FileResult> results) {
    EncodedReply reply{memory};

    reply.send(FilesChanged{.request_id = request, .undoable = true, .results = results});
    return {reply.payload().begin(), reply.payload().end()};
  }

  // The moves an answer told, each as `from>to;`.
  std::string told(const Moves& moves, std::size_t count) {
    std::string text;

    for (std::size_t index = 0; index < count; ++index) {
      const auto move = moves.told(index);

      text += std::format("{}>{};", move.from, move.to);
    }

    return text;
  }

  // The moves of a change that were done are told with where each went, which is not always
  // where it was sent, and a file it deleted with nowhere; the others are not.
  void movesDoneAreTold() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    Moves moves{memory};
    const std::array operations{
        FileOperation{.kind = FileOperationKind::move, .source = "/work/a.txt", .target = "/work/b.txt"},
        FileOperation{.kind = FileOperationKind::trash, .source = "/work/old.txt"},
        FileOperation{.kind = FileOperationKind::move, .source = "/work/c.txt", .target = "/work/d.txt"},
        FileOperation{.kind = FileOperationKind::move, .source = "/work/e.txt", .target = "/work/f.txt"},
    };
    const std::array results{
        FileResult{.outcome = FileOutcome::done, .path = "/work/b.txt"},
        FileResult{.outcome = FileOutcome::done, .path = "/work/old.txt"},
        FileResult{.outcome = FileOutcome::renamed, .path = "/work/d 2.txt"},
        FileResult{.outcome = FileOutcome::stale, .path = "/work/e.txt"},
    };

    check(!moves.waiting());
    moves.asked(7, ChangeFiles{.request_id = 3, .operations = operations});
    check(moves.waiting());

    // Another client's answer, and another request's, say nothing of these.
    check(moves.answered(8, answer(memory, 3, results), false) == 0);
    check(moves.answered(7, answer(memory, 4, results), false) == 0);
    check(told(moves, moves.answered(7, answer(memory, 3, results), false)) == "/work/a.txt>/work/b.txt;/work/old.txt>;/work/c.txt>/work/d 2.txt;");
    // An answer is told once.
    check(moves.answered(7, answer(memory, 3, results), false) == 0);
  }

  // An undo tells the moves it took back, from where they had gone, and only once.
  void movesUndoneAreToldBack() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    Moves moves{memory};
    const std::array operations{
        FileOperation{.kind = FileOperationKind::move, .source = "/work/a.txt", .target = "/work/b.txt"},
        FileOperation{.kind = FileOperationKind::move, .source = "/work/c.txt", .target = "/work/d.txt"},
        FileOperation{.kind = FileOperationKind::trash, .source = "/work/e.txt"},
    };
    const std::array results{
        FileResult{.outcome = FileOutcome::done, .path = "/work/b.txt"},
        FileResult{.outcome = FileOutcome::done, .path = "/work/d.txt"},
        FileResult{.outcome = FileOutcome::done, .path = "/work/e.txt"},
    };
    // The undo's results, the last step first: the deleted file is back, one went back, the
    // other's place was taken. The file back from the trash has no buffer to follow it.
    const std::array undone{
        FileResult{.outcome = FileOutcome::done, .path = "/work/e.txt"},
        FileResult{.outcome = FileOutcome::refused, .path = "/work/c.txt"},
        FileResult{.outcome = FileOutcome::done, .path = "/work/a.txt"},
    };

    moves.asked(7, ChangeFiles{.request_id = 3, .operations = operations});
    check(moves.answered(7, answer(memory, 3, results), false) == 3);
    check(told(moves, moves.answered(7, answer(memory, 9, undone), true)) == "/work/b.txt>/work/a.txt;");
    check(moves.answered(7, answer(memory, 10, undone), true) == 0);
    check(!moves.waiting());
  }

  // A change that does not join the one before it is what an undo takes back, and no more are
  // kept than the bound.
  void movesKeptAreBounded() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    Moves moves{memory};
    const std::array first{FileOperation{.kind = FileOperationKind::move, .source = "/work/a.txt", .target = "/work/b.txt"}};
    const std::array second{FileOperation{.kind = FileOperationKind::move, .source = "/work/c.txt", .target = "/work/d.txt"}};
    const std::array first_done{FileResult{.outcome = FileOutcome::done, .path = "/work/b.txt"}};
    const std::array second_done{FileResult{.outcome = FileOutcome::done, .path = "/work/d.txt"}};
    const std::array undone{
        FileResult{.outcome = FileOutcome::done, .path = "/work/c.txt"},
        FileResult{.outcome = FileOutcome::done, .path = "/work/a.txt"},
    };

    moves.asked(7, ChangeFiles{.request_id = 3, .operations = first});
    check(moves.answered(7, answer(memory, 3, first_done), false) == 1);
    moves.asked(7, ChangeFiles{.request_id = 4, .operations = second});
    check(moves.answered(7, answer(memory, 4, second_done), false) == 1);
    check(told(moves, moves.answered(7, answer(memory, 5, undone), true)) == "/work/d.txt>/work/c.txt;");

    // With `joins` both go back.
    moves.asked(7, ChangeFiles{.request_id = 6, .operations = first});
    check(moves.answered(7, answer(memory, 6, first_done), false) == 1);
    moves.asked(7, ChangeFiles{.request_id = 7, .operations = second, .joins = true});
    check(moves.answered(7, answer(memory, 7, second_done), false) == 1);
    check(moves.answered(7, answer(memory, 8, undone), true) == 2);

    for (std::uint64_t request = 100; request < 100 + 2 * Moves::kept_moves; ++request) {
      moves.asked(7, ChangeFiles{.request_id = request, .operations = first, .joins = true});
    }

    // The oldest gave way: the first request's answer finds nothing, the last one's its move.
    check(moves.answered(7, answer(memory, 100, first_done), false) == 0);
    check(moves.answered(7, answer(memory, 99 + 2 * Moves::kept_moves, first_done), false) == 1);
  }

  // A change is held, a copy of its own, until every editor it waits for answered or is gone,
  // or its patience ran out; the oldest goes first.
  void changesWaitForTheEditors() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    HeldChanges held{memory};
    const auto now = HeldChanges::Clock::now();
    const std::array<std::uint64_t, 2> editors{4, 5};
    std::string source = "/work/a.txt";
    const std::array first{FileOperation{.kind = FileOperationKind::move, .source = source, .target = "/work/b.txt", .identity = {.inode = 9}}};
    const std::array second{FileOperation{.kind = FileOperationKind::trash, .source = "/work/old.txt"}};

    check(held.empty() && !held.next(now, editors));
    held.hold(7, ChangeFiles{.request_id = 3, .overwrite = true, .operations = first}, editors, now);
    held.hold(8, ChangeFiles{.request_id = 4, .operations = second}, editors, now);
    source = "/gone/elsewhere";
    check(!held.next(now, editors), "it waits for both editors");

    held.heard(4);
    check(!held.next(now, editors));
    held.heard(5);

    auto released = held.next(now, editors);

    check(released && released->client == 7 && released->request.request_id == 3 && released->request.overwrite && released->operations == 1);
    check(held.operation(0).source == "/work/a.txt" && held.operation(0).target == "/work/b.txt" && held.operation(0).identity.inode == 9, "what it holds is its own");
    check(held.operation(1).source.empty(), "past its operations there are none");
    held.pop();
    check(!held.next(now, editors), "an answer is of the oldest change that waits for it");

    // An editor that is gone is waited for no more, and one that does not answer for a while.
    const std::array<std::uint64_t, 1> left{5};

    check(!held.next(now, left));
    released = held.next(now + HeldChanges::patience, left);
    check(released && released->client == 8 && held.operation(0).source == "/work/old.txt");
    held.pop();
    check(held.empty());
    held.hold(9, ChangeFiles{.request_id = 5, .operations = second}, editors, now);
    check(held.next(now, {}) && held.next(now, {})->client == 9, "with no editor there is nothing to wait for");
  }

  const telar::testing::Case case_held{"moves.changes_wait_for_the_editors", changesWaitForTheEditors};
  const telar::testing::Case case_done{"moves.the_moves_done_are_told", movesDoneAreTold};
  const telar::testing::Case case_undone{"moves.the_moves_undone_are_told_back", movesUndoneAreToldBack};
  const telar::testing::Case case_bounded{"moves.the_moves_kept_are_bounded", movesKeptAreBounded};

}
