// The HTML documents agents show, as ui drives them: the pages to load over the rows their tags
// reserve and in html panes, the state their pages write, and the measures the runtime asks for.
export module telar.gui.application:html;

import std;

import :session;
import telar.gui.features.html;
import telar.wire.clients;
import telar.wire.html;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.base.ds;

export namespace telar::gui::application::html {

  using features::html::Asked;
  using features::html::Document;
  using features::html::Slot;
  using features::html::StateEntry;
  using features::html::tag_lead;
  using features::html::scanRow;

  using telar::HtmlEntry;
  using telar::HtmlOrigin;

  // Grows with every change of a document the window keeps, or of what it is asked.
  [[nodiscard]] std::uint64_t revision(const Session& session) noexcept;

  // Document `id`, once the window read it; null before, and for one the runtime does not keep.
  [[nodiscard]] const Document* document(const Session& session, std::uint64_t id) noexcept;

  // A view shows document `id`: the window reads it unless it knows it or reads it already.
  void want(Session& session, std::uint64_t id);

  // The page of document `id` wrote `entries`, as the person.
  void write(Session& session, std::uint64_t id, std::span<const HtmlEntry> entries);

  // The document html pane `pane_id` shows; 0 for a pane of another kind.
  [[nodiscard]] std::uint64_t shown(const Session& session, std::uint64_t pane_id) noexcept;

  // The measure the runtime asked of the window, which it owes until `measured`.
  [[nodiscard]] const ds::Option<Asked>& measuring(const Session& session) noexcept;

  // Answers the measure owed: the page takes `rows` of the pane's cells, or none could be measured.
  void measured(Session& session, std::uint16_t rows);

}

namespace telar::gui::application::html {

  // The session connected: the window follows every document's changes.
  void connected(Session& session);

  Change receive(Session& session, const HtmlDocument& message);
  Change receive(Session& session, const HtmlChanged& message);
  Change receive(Session& session, const HtmlPane& message);

  // A read of a document the runtime does not keep fails quietly: its tags stay text.
  [[nodiscard]] ds::Option<Change> fail(Session& session, const RequestFailed& message);

  // The runtime routed a command on a document: a measure is answered once the page measured; an
  // open splits the focused pane with an html pane. False for a command the window cannot run.
  bool command(Session& session, const ClientCommand& message);

}
