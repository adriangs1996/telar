module telar.gui.features.html;

import std;

import telar.base.memory.allocators;
import telar.wire.clients;
import telar.wire.html;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::gui::features::html {
  namespace {

    // Keeps the entries a change or a read gives in the document: an empty value removes its key.
    void keep(Document& document, std::span<const HtmlEntry> entries) {
      for (const auto& entry : entries) {
        std::size_t index = 0;

        while (index < document.state.size() && document.state[index].key.view() != entry.key) {
          ++index;
        }

        const bool kept = index < document.state.size();

        if (entry.value.empty()) {
          if (kept) {
            static_cast<void>(document.state.remove(index));
          }

          continue;
        }

        if (kept) {
          auto& found = document.state.atMut(index);

          found.value.assign(entry.value);
          found.origin = entry.origin;
          continue;
        }

        auto& added = document.state.push(StateEntry{document.state.memory()});

        added.key.assign(entry.key);
        added.value.assign(entry.value);
        added.origin = entry.origin;
      }
    }

    // The index of document `id` among the documents, or their count when it is none of them.
    [[nodiscard]] std::size_t indexOf(const ds::Vec<Document, Memory>& documents, std::uint64_t id) noexcept {
      std::size_t index = 0;

      while (index < documents.size() && documents[index].id != id) {
        ++index;
      }

      return index;
    }

    [[nodiscard]] Document* findMut(State& state, std::uint64_t id) noexcept {
      auto& documents = Access::documents(state);
      const auto index = indexOf(documents, id);

      return index == documents.size() ? nullptr : &documents.atMut(index);
    }

  }

  StateEntry::StateEntry(Memory& memory)
      : key(memory),
        value(memory) {}

  Document::Document(Memory& memory)
      : title(memory),
        html(memory),
        state(memory) {}

  State::State(Memory& memory)
      : documents_(memory),
        reading_(memory),
        panes_(memory) {}

  std::uint64_t revision(const State& state) noexcept {
    return Access::revision(state);
  }

  void reset(State& state) noexcept {
    Access::documents(state).clear();
    Access::reading(state).clear();
    Access::measuring(state).reset();
    ++Access::revision(state);
  }

  const Document* document(const State& state, std::uint64_t id) noexcept {
    const auto& documents = Access::documents(state);
    const auto index = indexOf(documents, id);

    return index == documents.size() || !documents[index].loaded ? nullptr : &documents[index];
  }

  ds::Option<ReadHtml> want(State& state, std::uint64_t id) {
    const auto* found = findMut(state, id);
    if (found != nullptr && (found->loaded || found->missing)) {
      return ds::none;
    }

    for (const auto& entry : Access::reading(state)) {
      if (entry.value == id) {
        return ds::none;
      }
    }

    if (found == nullptr) {
      auto& documents = Access::documents(state);

      documents.push(Document{documents.memory()}).id = id;
    }

    return ReadHtml{.id = id};
  }

  void reading(State& state, std::uint64_t id, std::uint64_t request_id) {
    Access::reading(state).assign(request_id, id);
  }

  bool receive(State& state, const HtmlDocument& message) {
    if (!Access::reading(state).remove(message.request_id)) {
      return false;
    }

    auto* document = findMut(state, message.id);
    if (document == nullptr) {
      return false;
    }

    document->version = message.version;
    document->revision = message.revision;
    document->pane_id = message.pane_id;
    document->title.assign(message.title);
    document->html.assign(message.html);
    document->state.clear();
    keep(*document, message.entries);
    document->loaded = true;
    document->missing = false;
    ++Access::revision(state);
    return true;
  }

  Changed receive(State& state, const HtmlChangeBody& change) {
    auto& documents = Access::documents(state);
    const auto index = indexOf(documents, change.id);
    if (index == documents.size() || !documents[index].loaded) {
      return Changed::none;
    }

    ++Access::revision(state);
    if (change.change == HtmlChange::removed) {
      static_cast<void>(documents.remove(index));
      return Changed::removed;
    }

    auto* document = &documents.atMut(index);

    // A change the copy already has, as one the window's read answered with.
    if (change.revision <= document->revision) {
      return Changed::none;
    }

    // A new page, or a change after one the window missed: the copy is read again.
    if (change.change == HtmlChange::page || change.revision != document->revision + 1) {
      document->loaded = false;
      return change.change == HtmlChange::page ? Changed::page : Changed::state;
    }

    keep(*document, change.entries);
    document->revision = change.revision;
    return Changed::state;
  }

  bool fail(State& state, std::uint64_t request_id) {
    const auto id = Access::reading(state).remove(request_id);
    if (!id) {
      return false;
    }

    if (auto* document = findMut(state, *id)) {
      document->missing = true;
    }

    return true;
  }

  WriteHtmlState write(std::uint64_t id, std::span<const HtmlEntry> entries) noexcept {
    return WriteHtmlState{.id = id, .entries = entries};
  }

  void show(State& state, std::uint64_t pane_id, std::uint64_t id) {
    Access::panes(state).assign(pane_id, id);
    ++Access::revision(state);
  }

  std::uint64_t shown(const State& state, std::uint64_t pane_id) noexcept {
    const auto* found = Access::panes(state).find(pane_id);

    return found == nullptr ? 0 : *found;
  }

  bool measure(State& state, const ClientCommand& command) {
    auto& measuring = Access::measuring(state);
    const auto document = html_tag::parseId(command.text);
    if (measuring || !document || *document == 0) {
      return false;
    }

    measuring = Asked{.route = command.route, .request_id = command.request_id, .action = command.action, .pane_id = command.target_id, .document = *document};
    ++Access::revision(state);
    return true;
  }

  const ds::Option<Asked>& measuring(const State& state) noexcept {
    return Access::measuring(state);
  }

  ds::Option<CompleteClientCommand> measured(State& state, std::uint16_t rows) {
    auto& measuring = Access::measuring(state);
    if (!measuring) {
      return ds::none;
    }

    CompleteClientCommand reply;

    reply.request_id = measuring->request_id;
    reply.route = measuring->route;
    reply.action = measuring->action;
    reply.target_id = measuring->pane_id;
    reply.status = rows == 0 ? ClientCommandStatus::failed : ClientCommandStatus::applied;
    reply.value = rows;
    measuring.reset();
    return reply;
  }

  void scanRow(std::string_view line, std::span<const std::uint16_t> columns, std::int64_t row, ds::Vec<Slot, Memory>& slots) {
    const auto tag = html_tag::find(line);
    if (!tag || tag->offset >= columns.size()) {
      return;
    }

    const auto first_row = row - (tag->row - 1);

    for (auto& slot : slots.viewMut()) {
      if (slot.id == tag->id && slot.first_row == first_row) {
        slot.low = std::min(slot.low, row);
        slot.high = std::max(slot.high, row);
        return;
      }
    }

    slots.push(Slot{.id = tag->id, .first_row = first_row, .low = row, .high = row, .rows = tag->rows, .column = columns[tag->offset]});
  }

}
