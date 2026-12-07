// The files the changes of the clients moved.
export module telar.runtime.resources.files.moves;

import std;

import telar.wire.files;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

export namespace telar::runtime::resources::files {

  // A file a change moved: where it was, and where it is; nowhere, `to` empty, for one it deleted.
  struct Move {
    std::string_view from;
    std::string_view to;
  };

  // The moves and deletions the clients asked the files worker for, kept from a request until
  // its answer says which of them were done, so the runtime can tell what shows those files, its
  // editors, where they went. The runtime's thread owns it: the worker answers as it did, and never sees it.
  class Moves {
  public:
    static constexpr std::string_view owner = "files";

    // The moves kept, waiting for their answer or for the undo that takes them back. One that
    // finds no room takes the place of the oldest.
    static constexpr std::size_t kept_moves = 256;

    explicit Moves(ConcurrentMemory& memory);

    // Keeps what `request` moves. One that does not join the change before it starts a change:
    // an undo no longer takes back what the client moved before.
    void asked(std::uint64_t client, const ChangeFiles& request);

    // Whether an answer may say that something moved.
    [[nodiscard]] bool waiting() const noexcept;

    // How many moves the payload of a client's FilesChanged says were made: those of its
    // ChangeFiles that were done, or with `undone` those its undo took back, from where they
    // had gone. A deletion taken back is not told: the file is where it was. None for a payload that is no FilesChanged.
    [[nodiscard]] std::size_t answered(std::uint64_t client, std::span<const Byte> payload, bool undone);

    // One of the moves the last answer told, until the next call.
    [[nodiscard]] Move told(std::size_t index) const noexcept;

  private:
    enum class State : std::uint8_t {
      asked,
      // Done, and told by the call that runs.
      told,
      done,
      undone,
      gone,
    };

    struct Kept {
      explicit Kept(ConcurrentMemory& memory);

      std::uint64_t client = 0;
      // The request whose answer says what became of it.
      std::uint64_t request = 0;
      // Its place among the operations of the request, which is its result's among the answer's.
      std::uint8_t operation = 0;
      State state = State::asked;
      // Sent to the trash, not moved.
      bool deleted = false;
      ds::String<ConcurrentMemory> from;
      ds::String<ConcurrentMemory> to;
    };

    // Forgets what was undone or failed, and what the last call told.
    void settle();
    void change(std::uint64_t client, const FilesChanged& answer);
    void undo(std::uint64_t client, const FilesChanged& answer);
    // Lists in `told_` the moves the call that runs made known.
    void tell(State made);

    ConcurrentMemory& memory_;
    // The oldest first.
    ds::Vec<Kept, ConcurrentMemory> kept_;
    // The places in `kept_` of the moves the last answer told.
    ds::Vec<std::uint32_t, ConcurrentMemory> told_;
  };

  // A change that waits no more, without its operations, and the client that asked for it.
  struct ReleasedChange {
    std::uint64_t client = 0;
    ChangeFiles request;
    std::size_t operations = 0;
  };

  // The changes that move files, held before the files worker runs them until the editors were
  // told what they move, so a language server updates what names those files while they are
  // still where it knew them. Each is a copy of its own, released once every editor it waits for
  // answered or is gone, or once `patience` ran out, the oldest first.
  class HeldChanges {
  public:
    using Clock = std::chrono::steady_clock;
    static constexpr std::string_view owner = "files";

    static constexpr auto patience = std::chrono::seconds{3};

    explicit HeldChanges(ConcurrentMemory& memory);

    // Holds `request` of `client` until each of `editors` answered.
    void hold(std::uint64_t client, const ChangeFiles& request, std::span<const std::uint64_t> editors, Clock::time_point now);

    // The editor answered the oldest change that waits for it.
    void heard(std::uint64_t editor) noexcept;

    // The oldest change, once it waits for none of the editors there are now, `present`, or its
    // patience ran out; none while it waits. `operation` reads its operations, and `pop` forgets
    // it once it was run.
    [[nodiscard]] ds::Option<ReleasedChange> next(Clock::time_point now, std::span<const std::uint64_t> present);
    [[nodiscard]] FileOperation operation(std::size_t index) const;
    void pop();

    [[nodiscard]] bool empty() const noexcept;

  private:
    // Where a path of an operation is in the change's text.
    struct Piece {
      std::uint32_t offset = 0;
      std::uint32_t size = 0;
    };

    struct Held {
      explicit Held(ConcurrentMemory& memory);

      std::uint64_t client = 0;
      std::uint64_t request = 0;
      bool overwrite = false;
      bool joins = false;
      bool parents = false;
      Clock::time_point deadline;
      ds::Vec<char, ConcurrentMemory> text;
      // The operations without their paths, which `sources` and `targets` name in `text`.
      ds::Vec<FileOperation, ConcurrentMemory> operations;
      ds::Vec<Piece, ConcurrentMemory> sources;
      ds::Vec<Piece, ConcurrentMemory> targets;
      ds::Vec<std::uint64_t, ConcurrentMemory> editors;
    };

    ConcurrentMemory& memory_;
    // The oldest first.
    ds::Vec<Held, ConcurrentMemory> held_;
  };

}
