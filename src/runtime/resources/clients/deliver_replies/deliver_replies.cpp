module telar.runtime.resources.clients.deliver_replies;
import telar.base.ds;
import telar.wire.editor;

namespace telar::runtime::resources::clients {

  void DeliverReplies::deliverEditor(const PaneStore& panes, state::memory::ClientSession& client, std::span<const Byte> payload) {
    constexpr std::size_t decode_scratch_bytes = 256;
    ds::Array<Byte, decode_scratch_bytes> scratch{};
    DecodeStorage storage{scratch.viewMut()};
    auto reply = Codec::decode<EditorOpened>(payload, storage);
    const auto* source = livePane(panes, {.id = client.editor_source, .generation = client.editor_generation});
    const auto* target = livePane(panes, {.id = reply.pane_id, .generation = reply.pane_generation});
    if (source == nullptr ||
        (reply.outcome == EditorOutcome::opened && (target == nullptr || target->location.workspace.id != source->location.workspace.id || target->location.tab_id != source->location.tab_id))) {
      reply.outcome = EditorOutcome::failed;
    }

    client.editor_source = 0;
    client.connection.send(reply);
  }

}
