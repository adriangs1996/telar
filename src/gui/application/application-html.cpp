module telar.gui.application;

import std;

import telar.gui.features.html;
import telar.wire.clients;
import telar.wire.html;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::gui::application::html {

  namespace feature = features::html;

  std::uint64_t revision(const Session& session) noexcept {
    return feature::revision(session.html);
  }

  const Document* document(const Session& session, std::uint64_t id) noexcept {
    return feature::document(session.html, id);
  }

  void want(Session& session, std::uint64_t id) {
    if (!session.speaks(ClientTag::read_html)) {
      return;
    }

    if (const auto read = feature::want(session.html, id)) {
      if (const auto asked = session.link.ask(*read)) {
        feature::reading(session.html, id, *asked);
      }
    }
  }

  void write(Session& session, std::uint64_t id, std::span<const HtmlEntry> entries) {
    if (session.speaks(ClientTag::write_html_state) && !entries.empty()) {
      static_cast<void>(session.link.ask(feature::write(id, entries)));
    }
  }

  std::uint64_t shown(const Session& session, std::uint64_t pane_id) noexcept {
    return feature::shown(session.html, pane_id);
  }

  const ds::Option<Asked>& measuring(const Session& session) noexcept {
    return feature::measuring(session.html);
  }

  void measured(Session& session, std::uint16_t rows) {
    if (const auto reply = feature::measured(session.html, rows)) {
      session.link.send(*reply);
    }
  }

  void connected(Session& session) {
    feature::reset(session.html);
    if (session.speaks(ClientTag::watch_html)) {
      static_cast<void>(session.link.ask(WatchHtml{.id = 0, .watch = true}));
    }
  }

  Change receive(Session& session, const HtmlDocument& message) {
    return feature::receive(session.html, message) ? Change::html : Change::none;
  }

  Change receive(Session& session, const HtmlChanged& message) {
    const auto changed = feature::receive(session.html, message);
    if (changed == feature::Changed::none) {
      return Change::none;
    }

    // A copy the change left behind is read again for the views that show it.
    if (changed != feature::Changed::removed) {
      want(session, message.id);
    }

    return Change::html;
  }

  Change receive(Session& session, const HtmlPane& message) {
    feature::show(session.html, message.pane_id, message.id);
    want(session, message.id);
    return Change::html;
  }

  ds::Option<Change> fail(Session& session, const RequestFailed& message) {
    return feature::fail(session.html, message.request_id) ? ds::Option{Change::html} : ds::none;
  }

  bool command(Session& session, const ClientCommand& message) {
    if (message.action == ClientAction::html_measure) {
      return feature::measure(session.html, message);
    }

    const auto id = html_tag::parseId(message.text);

    return id && *id != 0 && workbench::splitHtml(session, *id);
  }

}
