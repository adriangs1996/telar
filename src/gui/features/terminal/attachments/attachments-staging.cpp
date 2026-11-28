module telar.gui.features.terminal.attachments;

import std;
import telar.wire.clipboard;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::gui::features::terminal::attachments {

  AttachmentStaging::AttachmentStaging(Memory& memory) noexcept
      : png_(memory) {}

  bool AttachmentStaging::begin(AttachmentTarget target, std::span<const std::byte> png) {
    if (active() || png.empty() || png.size() > attachment_max_bytes) {
      return false;
    }

    png_.append(png, attachment_max_bytes);
    target_ = target;

    return true;
  }

  ds::Option<StageAttachment> AttachmentStaging::next() const noexcept {
    if (!active() || in_flight_ != 0 || offset_ >= png_.size()) {
      return ds::none;
    }

    const auto rest = png_.unsignedBytes().subspan(offset_);

    return StageAttachment{.transfer_id = transfer_, .offset = offset_, .total_bytes = png_.size(), .bytes = rest.first(std::min(rest.size(), attachment_chunk_bytes))};
  }

  void AttachmentStaging::asked(std::uint64_t request_id) noexcept {
    in_flight_ = request_id;
    if (transfer_ == 0) {
      transfer_ = request_id;
    }
  }

  AttachmentStaging::Settled AttachmentStaging::receive(const AttachmentStaged& reply) noexcept {
    if (!active() || in_flight_ == 0 || reply.request_id != in_flight_) {
      return {};
    }

    const auto expected = std::min<std::uint64_t>(offset_ + attachment_chunk_bytes, png_.size());
    const Settled settled{.outcome = Outcome::failed, .target = target_};

    if (reply.transfer_id != transfer_ || reply.received != expected || (expected == png_.size()) == reply.path.empty()) {
      reset();
      return settled;
    }

    in_flight_ = 0;
    offset_ = reply.received;
    if (offset_ < png_.size()) {
      return {.outcome = Outcome::advanced, .target = target_};
    }

    reset();

    return {.outcome = Outcome::staged, .target = settled.target};
  }

  ds::Option<AttachmentTarget> AttachmentStaging::fail(std::uint64_t request_id) noexcept {
    if (!active() || in_flight_ == 0 || request_id != in_flight_) {
      return ds::none;
    }

    const auto target = target_;

    reset();

    return target;
  }

  void AttachmentStaging::reset() noexcept {
    png_.clear();
    target_ = {};
    transfer_ = 0;
    offset_ = 0;
    in_flight_ = 0;
  }

  bool AttachmentStaging::active() const noexcept {
    return png_.size() != 0;
  }

}
