#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cstddef>
#include <cstdint>
#include <span>
#include <string_view>
#include <vector>

import telar.testing;
import telar.testing.test_memory;
import telar.gui.features.terminal.attachments;
import telar.gui.foundation.core;
import telar.wire.clipboard;

namespace {

  using telar::testing::check;
  using namespace telar;
  using namespace telar::gui;
  using namespace telar::gui::features::terminal::attachments;

  constexpr AttachmentTarget target{.pane_id = 3, .pane_generation = 2};

  std::vector<std::byte> image(std::size_t size) {
    return std::vector<std::byte>(size, std::byte{7});
  }

  // An image goes a chunk at a time, each after the runtime answered the one before, and the
  // last answer names the file.
  void chunksGoOneAtATime() {
    telar::testing::TestMemory memory;
    AttachmentStaging staging{memory};
    const auto png = image(attachment_chunk_bytes + 5);

    check(!staging.next(), "nothing is due before an image is staged");
    check(staging.begin(target, png) && staging.active(), "an image starts staging");
    check(!staging.begin(target, png), "a second image waits for the first");
    auto chunk = staging.next();

    check(chunk && chunk->transfer_id == 0 && chunk->offset == 0 && chunk->total_bytes == png.size() && chunk->bytes.size() == attachment_chunk_bytes, "the first chunk starts the transfer");
    staging.asked(11);
    check(!staging.next(), "one chunk is in flight at a time");
    check(staging.receive(AttachmentStaged{.request_id = 12, .transfer_id = 11, .received = attachment_chunk_bytes}).outcome == AttachmentStaging::Outcome::ignored, "another request's answer is not this staging's");

    const auto advanced = staging.receive(AttachmentStaged{.request_id = 11, .transfer_id = 11, .received = attachment_chunk_bytes});

    check(advanced.outcome == AttachmentStaging::Outcome::advanced && advanced.target == target, "a chunk that arrived makes the next due");
    chunk = staging.next();
    check(chunk && chunk->transfer_id == 11 && chunk->offset == attachment_chunk_bytes && chunk->bytes.size() == 5, "a later chunk names its transfer and where it goes");
    staging.asked(13);

    const auto staged = staging.receive(AttachmentStaged{.request_id = 13, .transfer_id = 11, .received = png.size(), .path = "/run/telar/attachments/telar-clipboard-x.png"});

    check(staged.outcome == AttachmentStaging::Outcome::staged && staged.target == target && !staging.active(), "the last answer ends the staging");
  }

  // An answer out of sequence, and a failed chunk, end the staging.
  void brokenSequencesEnd() {
    telar::testing::TestMemory memory;
    AttachmentStaging staging{memory};
    const auto png = image(16);

    check(staging.begin(target, png), "an image starts staging");
    staging.asked(1);
    check(staging.receive(AttachmentStaged{.request_id = 1, .transfer_id = 1, .received = 16}).outcome == AttachmentStaging::Outcome::failed && !staging.active(), "a whole image without a path breaks the sequence");

    check(staging.begin(target, png), "a staging that ended takes another image");
    staging.asked(2);
    check(staging.receive(AttachmentStaged{.request_id = 2, .transfer_id = 2, .received = 8}).outcome == AttachmentStaging::Outcome::failed, "a count other than the chunk's breaks the sequence");

    check(staging.begin(target, png), "a staging that ended takes another image");
    staging.asked(3);
    check(!staging.fail(4) && staging.active(), "another request's failure is not this staging's");
    check(staging.fail(3) == target && !staging.active(), "a failed chunk ends the staging");
    check(!staging.begin(target, {}) && !staging.begin(target, image(attachment_max_bytes + 1)), "an empty or oversized image is not staged");
  }

  const telar::testing::Case case_chunks{"attachment_staging.chunks_go_one_at_a_time", chunksGoOneAtATime};
  const telar::testing::Case case_broken{"attachment_staging.broken_sequences_end", brokenSequencesEnd};

}
