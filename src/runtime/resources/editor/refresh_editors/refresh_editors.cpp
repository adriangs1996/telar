module telar.runtime.resources.editor.refresh_editors;

import telar.runtime.resources.search.path_index;
import telar.runtime.resources.clipboard;
import telar.base.ds;

namespace telar::runtime::resources::editor {

  namespace {

    // Takes the reply to an editor's read of the clipboard as a terminal's response queue does.
    struct ClipboardAnswer {
      NvimEditor& editor;

      bool tryPush(std::span<const std::uint8_t> bytes) {
        return editor.answerClipboard(bytes);
      }

      template <typename Owner>
      bool tryPushOwned(std::span<const std::uint8_t> bytes, const Owner& /*owner*/) {
        return editor.answerClipboard(bytes);
      }
    };

  }

  void RefreshEditors::readClipboard(const control::Policy& policy, state::memory::Clients& clients, PaneRef<NvimBody> pane, bool asked, std::chrono::steady_clock::time_point now) {
    auto& clipboard = pane.body.clipboard;
    if (!asked && !pane.body.clipboard_read && !clipboard.cancellation()) {
      return;
    }

    resources::Clipboard::advance(clients, pane, now);
    if (asked) {
      pane.body.clipboard_read = true;
      clipboard.traditional("c;?", policy);
      resources::Clipboard::advance(clients, pane, now);
    }

    if (!pane.body.clipboard_read) {
      return;
    }

    if (clipboard.hasReply()) {
      ClipboardAnswer answer{pane.body.editor};

      pane.body.clipboard_read = !clipboard.publish(answer);
    } else if (!clipboard.route()) {
      pane.body.clipboard_read = !pane.body.editor.answerClipboard({});
    }
  }

  void RefreshEditors::tellWritten(state::memory::Clients& clients, PaneRef<NvimBody> pane) {
    const auto& written = pane.body.editor.written();
    const std::string_view text{written.text.data(), written.text.size()};
    ds::Array<std::string_view, max_nvim_open_files> paths{};
    std::size_t count = 0;

    for (const auto& slice : written.paths) {
      paths.atMut(count++) = slice.of(text);
    }

    const NvimFilesWritten message{.pane_id = pane.core.id, .paths = paths.view().first(count)};

    for (auto* client : clients.items()) {
      if (client != nullptr && client->role == ClientRole::interactive) {
        client->connection.send(message);
      }
    }

    pane.body.editor.forgetWritten();
  }

  void RefreshEditors::answerBuffers(state::memory::Clients& clients, ConcurrentMemory& memory, PaneRef<NvimBody> pane) {
    const auto& listed = pane.body.editor.buffers();
    // An answer to a query asked before the one waiting leaves that one waiting for its own.
    if (!pane.body.buffer_query || pane.body.buffer_query->request_id != listed.token) {
      return;
    }

    const auto query = std::exchange(pane.body.buffer_query, ds::none);
    auto* client = clients.find(query->client);
    if (client == nullptr || pane.core.cwd.view().empty()) {
      return;
    }

    struct Ranked {
      std::int32_t score = 0;
      std::uint32_t name = 0;
    };

    const std::string_view text{listed.text.data(), listed.text.size()};
    const auto wanted = query->query.view();
    const auto limit = std::min<std::size_t>(query->limit, FindPaths::maximum_limit);
    resources::search::FuzzyMatch<ConcurrentMemory> matcher{memory};
    ds::Array<Ranked, FindPaths::maximum_limit> ranked{};
    std::size_t count = 0;
    bool truncated = false;

    for (std::uint32_t index = 0; index < listed.names.size(); ++index) {
      // Without a query the names stay as Neovim gave them, the most recently used first.
      const auto score = wanted.empty() ? ds::Option<std::int32_t>{-static_cast<std::int32_t>(index)} : matcher.score(listed.names[index].of(text), wanted);
      if (!score) {
        continue;
      }

      auto place = std::min(count, limit);

      while (place > 0 && ranked[place - 1].score < *score) {
        --place;
      }

      if (place == limit) {
        truncated = true;
        continue;
      }

      truncated = truncated || count == limit;
      count = std::min(count + 1, limit);
      std::ranges::move_backward(ranked.viewMut().subspan(place, count - place - 1), ranked.viewMut().subspan(place + 1, count - place - 1).end());
      ranked.atMut(place) = {.score = *score, .name = index};
    }

    // A match marks at most one place for each byte of the query.
    constexpr std::size_t positions_each = FindPaths::maximum_query_bytes;
    ds::Array<std::uint16_t, FindPaths::maximum_limit * positions_each> positions{};
    ds::Array<PathMatch, FindPaths::maximum_limit> matches{};
    // Lent once: each match views its own piece of it.
    const auto marked = positions.viewMut();

    for (std::size_t index = 0; index < count; ++index) {
      const auto name = listed.names[ranked[index].name].of(text);
      const auto marks = marked.subspan(index * positions_each, std::min<std::size_t>(wanted.size(), positions_each));

      if (!wanted.empty()) {
        static_cast<void>(matcher.score(name, wanted, marks));
      }

      matches.atMut(index) = {.path = name, .kind = PathKind::file, .positions = wanted.empty() ? std::span<const std::uint16_t>{} : std::span<const std::uint16_t>{marks}};
    }

    client->connection.send(PathResults{.request_id = query->request_id, .root = pane.core.cwd.view(), .scanned = static_cast<std::uint32_t>(listed.names.size()), .complete = true, .truncated = truncated, .matches = matches.view().first(count)});
  }

}
