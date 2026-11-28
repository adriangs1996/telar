#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cstddef>
#include <string_view>
#include <vector>

import telar.testing;
import telar.gui.application.tests.session_fixture;
import telar.gui.application;
import telar.client;
import telar.wire.clipboard;
import telar.gui.foundation.core;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

namespace {

  using telar::testing::check;
  using namespace telar;
  using namespace telar::gui;
  using namespace telar::gui::application::tests::session_fixture;

  namespace attachments = application::terminal::attachments;

  constexpr AttachmentTarget target{.pane_id = 1, .pane_generation = 1};
  constexpr std::string_view path = "/run/user/1000/telar/attachments/telar-clipboard-1.png";

  // The session's first pane, which asked for bracketed paste.
  void bracketedPane(TestSession<SystemAllocator>& client, Transport& transport) {
    openFirstPane(client, transport);
    FrameBody frame;

    frame.pane_id = 1;
    frame.frame_id = 1;
    frame.cols = frame.rows = 1;
    frame.scroll.total_rows = 1;
    frame.input_modes.bracketed_paste = true;
    deliverSingleCell(client, frame);
  }

  // The image goes to the pane's machine a chunk per answer, and its path is pasted to the pane.
  void stagesAndPastesThePath() {
    SystemAllocator memory;
    Transport transport;
    TestSession<SystemAllocator> client{memory, transport};

    bracketedPane(client, transport);
    const std::vector<std::byte> png(attachment_chunk_bytes + 3, std::byte{5});

    check(attachments::stages(client) && attachments::stage(client, target, png), "a runtime that stages images takes one");
    const auto first = transport.last<StageAttachment>();

    check(first.transfer_id == 0 && first.offset == 0 && first.total_bytes == png.size() && first.bytes.size() == attachment_chunk_bytes, "the first chunk starts the transfer");
    check(!attachments::stage(client, target, png), "a second image waits for the first");
    deliver(client, AttachmentStaged{.request_id = first.request_id, .transfer_id = first.request_id, .received = attachment_chunk_bytes});
    const auto second = transport.last<StageAttachment>();

    check(second.request_id != first.request_id && second.transfer_id == first.request_id && second.offset == attachment_chunk_bytes && second.bytes.size() == 3, "the next chunk goes once the first arrived");
    const auto before = transport.sent.size();

    deliver(client, AttachmentStaged{.request_id = second.request_id, .transfer_id = first.request_id, .received = png.size(), .path = path});
    check(transport.inputSince(before) == "\x1b[200~/run/user/1000/telar/attachments/telar-clipboard-1.png\x1b[201~", "the path is pasted to the agent");
    check(attachments::stage(client, target, png), "a staged image lets another go");
  }

  // A chunk the runtime refuses ends the staging and tells the person.
  void refusalsAreReported() {
    SystemAllocator memory;
    Transport transport;
    TestSession<SystemAllocator> client{memory, transport};

    bracketedPane(client, transport);
    const std::vector<std::byte> png(16, std::byte{5});

    check(attachments::stage(client, target, png), "a runtime that stages images takes one");
    const auto request = transport.last<StageAttachment>().request_id;
    const auto before = transport.sent.size();

    check(deliver(client, RequestFailed{.request_id = request, .code = FailureCode::resource_limit, .message = "Another image is being staged"}) == application::Change::notification, "a refused chunk is reported");
    check(application::notifications::center(client).items().size() == 1 && transport.inputSince(before).empty(), "nothing is pasted for a refused image");
    check(attachments::stage(client, target, png), "a refused image lets another go");
    client.disconnected();
    client.connected(1, handshake::current_dialect);
    check(attachments::stage(client, target, png), "an image on its way ends with the connection");
  }

  // A runtime before the staging is never asked.
  void olderRuntimesAreNotAsked() {
    SystemAllocator memory;
    Transport transport;
    TestSession<SystemAllocator> client{memory, transport};

    openFirstPane(client, transport, handshake::Dialect::cqp00015);
    const std::vector<std::byte> png(16, std::byte{5});

    check(!attachments::stages(client) && !attachments::stage(client, target, png) && transport.count(ClientTag::stage_attachment) == 0, "an older runtime is not asked to stage");
  }

  const telar::testing::Case case_stages{"attachment_staging_session.stages_and_pastes_the_path", stagesAndPastesThePath};
  const telar::testing::Case case_refusals{"attachment_staging_session.refusals_are_reported", refusalsAreReported};
  const telar::testing::Case case_older{"attachment_staging_session.older_runtimes_are_not_asked", olderRuntimesAreNotAsked};

}
