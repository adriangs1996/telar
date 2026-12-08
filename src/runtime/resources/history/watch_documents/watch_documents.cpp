module telar.runtime.resources.history.watch_documents;

import std;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::runtime::resources::history {

  void WatchDocuments::run(state::memory::ClientSession& client, const telar::WatchHtml& request) {
    client.watches_html = request.watch ? ds::Option<std::uint64_t>{request.id} : ds::Option<std::uint64_t>{};
    client.connection.send(RequestCompleted{.request_id = request.request_id});
  }

  void PublishDocuments::run(resources::Clients& clients, const state::memory::events::WorkerAnswered& answer) noexcept {
    const bool stores = answer.request == ClientTag::put_html || answer.request == ClientTag::write_html_state || answer.request == ClientTag::remove_html;
    if (!stores || answer.payload.empty() || answer.payload.front() != static_cast<Byte>(ServerTag::html_stored)) {
      return;
    }

    try {
      // The entries of the largest write, decoded.
      ds::Array<Byte, HtmlWireLimits::entries * sizeof(HtmlEntry)> decoded{};
      DecodeStorage storage{decoded.viewMut()};
      const auto stored = Codec::decode<HtmlStored>(answer.payload, storage);

      clients.tellHtmlWatchers(HtmlChanged{stored.stored});
    } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): the writer encoded the reply; one that does not decode tells nobody, as a reply lost would
    }
  }

}
