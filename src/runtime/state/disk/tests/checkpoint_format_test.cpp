import std;
import telar.testing;
import telar.runtime.state.disk.saved_session;
import telar.wire.vocabulary;
import telar.wire.worktrees;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  // Encodes a checkpoint by hand, as a given release of telar wrote it.
  class Encoder {
  public:
    explicit Encoder(std::uint16_t version)
        : version_(version) {
      raw(state::disk::magic);
      integer(version);
      for (int counter = 0; counter < 4; ++counter) {
        integer(std::uint64_t{100});
      }
    }

    template <std::unsigned_integral Integer>
    Encoder& integer(Integer value) {
      for (std::size_t index = 0; index < sizeof(value); ++index) {
        bytes_.push_back(static_cast<Byte>(value >> (8 * index)));
      }

      return *this;
    }

    Encoder& raw(std::string_view text) {
      bytes_.insert(bytes_.end(), text.begin(), text.end());
      return *this;
    }

    Encoder& text16(std::string_view text) {
      integer(static_cast<std::uint16_t>(text.size()));
      return raw(text);
    }

    Encoder& kind(state::disk::Kind kind) {
      return integer(static_cast<Byte>(kind));
    }

    Encoder& workspace(std::uint64_t id, std::string_view label) {
      kind(state::disk::Kind::workspace).integer(id).text16("/tmp").text16("Workspace").integer(std::uint64_t{7}).text16(label);
      return *this;
    }

    // A pane as `version` wrote it: arguments in a 16-bit length before version 9, no title
    // before 2, the dropped flag of version 4, the in-pane flag from version 8 and what kind of
    // pane it is from version 11, the windows of an explorer from version 13 and what its agent
    // last said from version 14.
    Encoder& pane(std::uint64_t id, std::uint16_t count, std::string_view arguments, bool dropped = false, Byte pane_kind = 1, std::string_view explorer = {}, std::string_view final_message = {}) { // NOLINT(readability-function-size): one branch per version that changed the record
      kind(state::disk::Kind::pane).integer(id).integer(std::uint64_t{1}).integer(std::uint64_t{7}).text16("/tmp");
      integer(std::uint16_t{80}).integer(std::uint16_t{24}).integer(count);
      if (version_ >= 9) {
        integer(static_cast<std::uint32_t>(arguments.size())).raw(arguments);
      } else {
        text16(arguments);
      }

      integer(static_cast<Byte>(AgentProvider::claude)).text16("session-1");
      if (version_ >= 2) {
        text16("Title").integer(static_cast<Byte>(AgentTitleSource::manual));
      }

      if (version_ >= 8) {
        integer(Byte{1});
      }

      if (version_ == 4) {
        integer(Byte{dropped});
      }

      if (version_ >= 11) {
        integer(pane_kind);
      }

      if (version_ >= 13) {
        integer(static_cast<std::uint32_t>(explorer.size())).raw(explorer);
      }

      if (version_ >= 14) {
        text16(final_message);
      }

      return *this;
    }

    Encoder& worktree(std::uint64_t id) {
      kind(state::disk::Kind::worktree).integer(id).integer(std::uint64_t{2}).integer(std::uint64_t{1}).integer(std::uint64_t{0});
      integer(static_cast<Byte>(WorktreeOrigin::telar)).text16("/tmp/worktree").text16("feature").text16("main").text16("Title").text16("Brief");
      if (version_ >= 7) {
        text16("dispatcher");
      }

      if (version_ >= 10) {
        integer(Byte{0});
      }

      return *this;
    }

    std::span<const Byte> finish() {
      bytes_.push_back(static_cast<Byte>(state::disk::Kind::end));
      return bytes_;
    }

  private:
    std::uint16_t version_;
    std::vector<Byte> bytes_;
  };

  constexpr std::string_view cat{"/bin/cat\0", 9};

  struct Decoded {
    std::vector<state::disk::WorkspaceRecord> workspaces;
    std::vector<state::disk::PaneRecord> panes;
    std::vector<state::disk::WorktreeRecord> worktrees;
  };

  Decoded decode(std::span<const Byte> bytes) {
    Decoded decoded;
    state::disk::Reader reader{bytes};

    reader.read([&]<typename Record>(const Record& record) {
      if constexpr (std::same_as<Record, state::disk::WorkspaceRecord>) {
        decoded.workspaces.push_back(record);
      } else if constexpr (std::same_as<Record, state::disk::PaneRecord>) {
        decoded.panes.push_back(record);
      } else if constexpr (std::same_as<Record, state::disk::WorktreeRecord>) {
        decoded.worktrees.push_back(record);
      }
    });

    return decoded;
  }

  bool rejected(std::span<const Byte> bytes) {
    try {
      decode(bytes);
    } catch (const EncodingError&) {
      return true;
    }

    return false;
  }

  void testWorktreeRoundTrip() {
    ds::Array<Byte, 4096> buffer;
    state::disk::Writer writer{buffer.viewMut(), state::disk::Counters{}};
    CoordinatorReference coordinator{.pane_id = 3, .pane_generation = 4};

    coordinator.session_id.fill(9);
    writer.append(state::disk::WorktreeRecord{12, 5, RegisterWorktree{.source = 2, .created_by = 1, .origin = WorktreeOrigin::external, .path = "/tmp/worktree", .branch = "feature", .base = "main", .title = "A title", .brief = "A brief", .dispatched_from = "dispatcher", .coordinator = coordinator}});
    // A record after the worktree reads back only when the worktree's fields all did.
    writer.append(state::disk::WorkspaceRecord{5, "/tmp", "After", 6, "Shell"});
    const auto decoded = decode(writer.finish());

    check(decoded.worktrees.size() == 1 && decoded.workspaces.size() == 1 && decoded.workspaces.front().name == "After");
    const auto& record = decoded.worktrees.front();
    const auto& registration = record.registration;

    check(record.id == 12 && record.workspace == 5);
    check(registration.source == 2 && registration.created_by == 1 && registration.origin == WorktreeOrigin::external);
    check(registration.path == "/tmp/worktree" && registration.branch == "feature" && registration.base == "main");
    check(registration.title == "A title" && registration.brief == "A brief" && registration.dispatched_from == "dispatcher");
    check(registration.coordinator && registration.coordinator->session_id == coordinator.session_id);
    check(registration.coordinator->pane_id == 3 && registration.coordinator->pane_generation == 4);
  }

  void testOlderVersionsDecode() {
    for (const std::uint16_t version : {1, 3, 4, 7, 8}) {
      Encoder encoder{version};

      encoder.workspace(1, "Shell").pane(2, 1, cat);
      if (version == 4) {
        // Version 4 marked panes it had dropped; they are not restored.
        encoder.pane(3, 1, cat, true);
      }

      encoder.worktree(4);
      const auto decoded = decode(encoder.finish());

      check(decoded.workspaces.size() == 1 && decoded.workspaces.front().first_label == "Shell");
      check(decoded.panes.size() == 1, "a dropped pane was restored");
      const auto& pane = decoded.panes.front();

      check(pane.id == 2 && pane.cwd == "/tmp" && pane.argument_count == 1 && pane.arguments == cat);
      check(pane.provider == AgentProvider::claude && pane.session == "session-1");
      check(pane.title == (version >= 2 ? "Title" : ""));
      check(pane.in_pane == (version >= 8));
      check(decoded.worktrees.size() == 1 && decoded.worktrees.front().registration.branch == "feature");
      check(decoded.worktrees.front().registration.dispatched_from == (version >= 7 ? "dispatcher" : ""));
    }
  }

  std::vector<Byte> panes(std::uint64_t count) {
    std::vector<Byte> buffer(1024 * 1024);
    state::disk::Writer writer{buffer, state::disk::Counters{}};

    writer.append(state::disk::WorkspaceRecord{1, "/tmp", "Panes", 7, "Shell"});
    for (std::uint64_t id = 1; id <= count; ++id) {
      writer.append(state::disk::PaneRecord{id, 1, 7, "/tmp", 80, 24, 1, cat});
    }

    const auto bytes = writer.finish();

    return {bytes.begin(), bytes.end()};
  }

  // A pane says what it is from version 11: an editor is restored as one, a checkpoint from
  // before panes had kinds holds terminals, and a kind this runtime does not run is passed over
  // with the rest of the session intact.
  void testPaneKinds() {
    Encoder current{state::disk::current_version};
    constexpr std::string_view editor{"nvim\0--embed\0notes.md\0", 22};
    const auto decoded = decode(current.workspace(1, "Shells").pane(2, 3, editor, false, std::to_underlying(PaneKind::nvim)).pane(3, 1, cat).pane(4, 1, cat, false, 9).finish());

    check(decoded.panes.size() == 2 && decoded.panes[0].kind == PaneKind::nvim && decoded.panes[0].argument_count == 3 && decoded.panes[1].kind == PaneKind::terminal && decoded.panes[1].id == 3, "each pane as the kind it was, and the unknown one passed over");

    Encoder older{10};

    check(decode(older.workspace(1, "Shells").pane(2, 1, cat).finish()).panes.at(0).kind == PaneKind::terminal, "a pane of a checkpoint without kinds is a terminal");

    // An explorer is read with its windows; and a pane of a kind unknown is passed over with
    // whatever its record ends with, so the pane after it reads.
    Encoder windows{state::disk::current_version};
    constexpr std::string_view explorer{"explorer\0", 9};
    const auto stood = decode(windows.workspace(1, "Shells").pane(2, 1, explorer, false, std::to_underlying(PaneKind::explorer), "windows").pane(4, 1, cat, false, 9, "unknown").pane(5, 1, cat).finish());

    check(stood.panes.size() == 2 && stood.panes[0].kind == PaneKind::explorer && stood.panes[0].explorer.size() == 7 && stood.panes[1].id == 5 && stood.panes[1].explorer.empty(), "an explorer with its windows, and the pane after one passed over");

    Encoder before{12};

    check(decode(before.workspace(1, "Shells").pane(2, 1, cat).finish()).panes.at(0).explorer.empty(), "a pane of a checkpoint before explorers has no windows");

    // What a pane's agent last said ends its record, lines and all; a pane of a kind unknown is
    // passed over with it, and a checkpoint from before it was kept has none.
    Encoder said{state::disk::current_version};
    const auto spoken = decode(said.workspace(1, "Shells").pane(2, 1, cat, false, 1, {}, "Parser fixed.\nTwo tests added.").pane(4, 1, cat, false, 9, {}, "unknown").pane(5, 1, cat).finish());

    check(spoken.panes.size() == 2 && spoken.panes[0].final_message == "Parser fixed.\nTwo tests added." && spoken.panes[1].id == 5 && spoken.panes[1].final_message.empty(), "what an agent last said, and the pane after one passed over");

    Encoder silent{13};

    check(decode(silent.workspace(1, "Shells").pane(2, 1, cat).finish()).panes.at(0).final_message.empty(), "a pane of a checkpoint before final messages has none");

    Encoder control{state::disk::current_version};

    check(rejected(control.workspace(1, "Shells").pane(2, 1, cat, false, 1, {}, "bell\a").finish()), "a final message with a control byte was read");
  }

  void testPaneCap() {
    // A restore holds the panes a runtime can run, 256; a checkpoint with more is refused whole.
    check(decode(panes(256)).panes.size() == 256);
    check(rejected(panes(257)), "a checkpoint with more panes than a runtime holds was read");
  }

  void testMalformedPanesRejected() {
    const std::string many_arguments(65, '\0');

    const struct {
      std::string_view name;
      std::uint16_t count;
      std::string_view arguments;
    } panes[] = {
        {"more than 64 arguments", 65, many_arguments},
        {"separators that do not match the count", 2, cat},
        {"no arguments", 0, {}},
    };

    for (const auto& malformed : panes) {
      Encoder encoder{state::disk::current_version};

      encoder.workspace(1, "Shell").pane(2, malformed.count, malformed.arguments);
      check(rejected(encoder.finish()), malformed.name);
    }

    Encoder unknown{state::disk::current_version};

    unknown.workspace(1, "Shell").integer(Byte{9});
    check(rejected(unknown.finish()), "an unknown record kind");
  }

  void testPlacesRoundTrip() {
    ds::Array<Byte, 4096> buffer;
    state::disk::Writer writer{buffer.viewMut(), state::disk::Counters{}};
    const std::string_view payload = "places";
    std::vector<Byte> read;

    writer.append(state::disk::PlacesRecord{.payload = {reinterpret_cast<const Byte*>(payload.data()), payload.size()}}); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the bytes of a text
    writer.append(state::disk::WorkspaceRecord{5, "/tmp", "After", 6, "Shell"});

    const auto bytes = writer.finish();
    state::disk::Reader reader{bytes};
    std::size_t after = 0;

    reader.read([&]<typename Record>(const Record& record) {
      if constexpr (std::same_as<Record, state::disk::PlacesRecord>) {
        read.assign(record.payload.begin(), record.payload.end());
      } else if constexpr (std::same_as<Record, state::disk::WorkspaceRecord>) {
        ++after;
      }
    });

    check(read.size() == payload.size() && std::ranges::equal(read, payload, {}, [](Byte byte) {
      return static_cast<char>(byte);
    }),
        "the places read back as they were written");
    check(after == 1, "and the record after them reads");
  }

  // A record that cannot be written, such as a workspace whose path holds a NUL, is left out
  // alone: the records around it are kept, and the checkpoint still reads.
  void testInvalidRecordLeftOut() {
    using namespace std::string_view_literals;
    ds::Array<Byte, 4096> buffer;
    state::disk::Writer writer{buffer.viewMut(), state::disk::Counters{}};

    writer.append(state::disk::WorkspaceRecord{5, "/tmp", "Before", 6, "Shell"});
    writer.append(state::disk::WorkspaceRecord{7, "/tmp\0evil"sv, "Invalid", 8, "Shell"});
    writer.append(state::disk::WorkspaceRecord{9, "/tmp", "After", 10, "Shell"});

    const auto bytes = writer.finish();
    state::disk::Reader reader{bytes};
    std::vector<std::uint64_t> read;

    reader.read([&]<typename Record>(const Record& record) {
      if constexpr (std::same_as<Record, state::disk::WorkspaceRecord>) {
        read.push_back(record.id);
      }
    });

    check(read == std::vector<std::uint64_t>{5, 9} && writer.dropped() == 1);
  }

  const telar::testing::Case case_places_round_trip{"checkpoint_format.places_round_trip", testPlacesRoundTrip};
  const telar::testing::Case case_invalid_record_left_out{"checkpoint_format.invalid_record_left_out", testInvalidRecordLeftOut};
  const telar::testing::Case case_worktree_round_trip{"checkpoint_format.worktree_round_trip", testWorktreeRoundTrip};
  const telar::testing::Case case_older_versions_decode{"checkpoint_format.older_versions_decode", testOlderVersionsDecode};
  const telar::testing::Case case_pane_kinds{"checkpoint_format.pane_kinds", testPaneKinds};
  const telar::testing::Case case_pane_cap{"checkpoint_format.pane_cap", testPaneCap};
  const telar::testing::Case case_malformed_panes_rejected{"checkpoint_format.malformed_panes_rejected", testMalformedPanesRejected};

}
