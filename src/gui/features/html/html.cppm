// The HTML documents agents show in panes: what the window knows of each, as the runtime last told
// it, the rows of a terminal that a document's tags reserve, and what the runtime asked the window
// to do with one.
export module telar.gui.features.html;

import std;

import telar.base.memory.allocators;
import telar.wire.clients;
import telar.wire.html;
import telar.wire.vocabulary;
import telar.base.ds;
import telar.tbc;

namespace telar::gui::features::html {
  struct Access;
}

export namespace telar::gui::features::html {

  // A key of a document's state, its value as JSON and who wrote it last.
  struct StateEntry {
    explicit StateEntry(tbc::mut_a<Memory> memory);

    ds::String<Memory> key;
    ds::String<Memory> value;
    HtmlOrigin origin = HtmlOrigin::agent;
  };

  // A document as the window keeps it, copied out of the replies that carried it. `loaded` once a
  // read answered; `missing` when the runtime does not keep it, as for a tag of another runtime.
  struct Document {
    explicit Document(tbc::mut_a<Memory> memory);

    std::uint64_t id = 0;
    std::uint64_t version = 0;
    std::uint64_t revision = 0;
    std::uint64_t pane_id = 0;
    ds::String<Memory> title;
    ds::String<Memory> html;
    ds::Vec<StateEntry, Memory> state;
    bool loaded = false;
    bool missing = false;
  };

  // What a change did to a document a view shows: its page to reload, or keys of its state.
  enum class Changed : std::uint8_t {
    none,
    page,
    state,
    removed,
  };

  // The block one document's tags reserve among the rows a terminal draws, in rows of the view:
  // where its first row would be, whether or not it shows, the rows of it that show and its column.
  struct Slot {
    std::uint64_t id = 0;
    std::int64_t first_row = 0;
    std::int64_t low = 0;
    std::int64_t high = 0;
    std::uint16_t rows = 0;
    std::size_t column = 0;
  };

  // The character a tag starts with, which a row holds before it is read as text: a row without it
  // holds no tag.
  inline constexpr char32_t tag_lead = U'⟦';

  // Reads the tag of row `row`, whose text is `line` and the column of each of its bytes `columns`,
  // into `slots`: a tag of a block already there widens it. The rows of one document printed twice,
  // as an agent's tool output and its reply, are two blocks.
  void scanRow(std::string_view line, std::span<const std::uint16_t> columns, std::int64_t row, ds::Vec<Slot, Memory>& slots);

  // A command the runtime routed to the window on a document, which it answers later.
  struct Asked {
    ClientRoute route{};
    std::uint64_t request_id = 0;
    ClientAction action = ClientAction::html_measure;
    std::uint64_t pane_id = 0;
    std::uint64_t document = 0;
  };

  class State {
  public:
    explicit State(tbc::mut_a<Memory> memory);

  private:
    friend struct Access;

    // Grows with every change the window keeps, so a view knows to read again.
    std::uint64_t revision_ = 0;

    // A window shows a few documents at once: they are looked up in order.
    ds::Vec<Document, Memory> documents_;
    // The reads in flight, by request.
    ds::Map<std::uint64_t, std::uint64_t, Memory> reading_;
    // The pane each html pane shows.
    ds::Map<std::uint64_t, std::uint64_t, Memory> panes_;
    ds::Option<Asked> measuring_;
  };

  // Grows with every change the window keeps, so a view knows to read again.
  [[nodiscard]] std::uint64_t revision(const State& state) noexcept;

  // The connection began again: what the window knew may have changed.
  void reset(State& state) noexcept;

  // Document `id`, once the window read it; null before, or for one the runtime does not keep.
  [[nodiscard]] const Document* document(const State& state, std::uint64_t id) noexcept;

  // The read of document `id` to send, when the window does not know it and is not reading it.
  [[nodiscard]] ds::Option<ReadHtml> want(State& state, std::uint64_t id);

  // The read sent as request `request_id`.
  void reading(State& state, std::uint64_t id, std::uint64_t request_id);

  // A read answered: whether the document is one the window waited for.
  bool receive(State& state, const HtmlDocument& message);

  // A document changed: what it did to the window's copy. A new page, or a state the window missed
  // a change of, leaves the copy to be read again: `want` gives that read.
  [[nodiscard]] Changed receive(State& state, const HtmlChangeBody& change);

  // The read failed: the runtime does not keep the document. Whether the request was a read.
  bool fail(State& state, std::uint64_t request_id);

  // A page wrote `entries` of document `id`: the write to send, as the person's.
  [[nodiscard]] WriteHtmlState write(std::uint64_t id, std::span<const HtmlEntry> entries) noexcept;

  // Pane `pane_id` shows document `id`.
  void show(State& state, std::uint64_t pane_id, std::uint64_t id);

  // The document an html pane shows; 0 for a pane of another kind.
  [[nodiscard]] std::uint64_t shown(const State& state, std::uint64_t pane_id) noexcept;

  // The runtime asks the window to measure a document; false when one is measured already or the
  // command names no document.
  bool measure(State& state, const ClientCommand& command);

  // The measure the window owes; none when it owes none.
  [[nodiscard]] const ds::Option<Asked>& measuring(const State& state) noexcept;

  // The answer to the measure owed, `rows` of the pane's cells, or failed with none.
  [[nodiscard]] ds::Option<CompleteClientCommand> measured(State& state, std::uint16_t rows);

}

namespace telar::gui::features::html {
  struct Access {
    static constexpr ds::Vec<Document, Memory>& documents(State& state) noexcept {
      return state.documents_;
    }

    static constexpr const ds::Vec<Document, Memory>& documents(const State& state) noexcept {
      return state.documents_;
    }

    static constexpr ds::Map<std::uint64_t, std::uint64_t, Memory>& reading(State& state) noexcept {
      return state.reading_;
    }

    static constexpr ds::Map<std::uint64_t, std::uint64_t, Memory>& panes(State& state) noexcept {
      return state.panes_;
    }

    static constexpr const ds::Map<std::uint64_t, std::uint64_t, Memory>& panes(const State& state) noexcept {
      return state.panes_;
    }

    static constexpr ds::Option<Asked>& measuring(State& state) noexcept {
      return state.measuring_;
    }

    static constexpr const ds::Option<Asked>& measuring(const State& state) noexcept {
      return state.measuring_;
    }

    static constexpr std::uint64_t& revision(State& state) noexcept {
      return state.revision_;
    }

    static constexpr std::uint64_t revision(const State& state) noexcept {
      return state.revision_;
    }
  };
}
