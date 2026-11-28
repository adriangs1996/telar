// A clipboard image pasted into an agent's pane of another machine, staged on that machine a
// chunk at a time. An agent reads the clipboard of the machine it runs on, which there holds
// no image; given the path of a file that holds it, the agent takes it as a pasted image.
export module telar.gui.features.terminal.attachments:staging;

import std;

import :catalog;
import telar.base.memory.allocators;
import telar.wire.clipboard;
import telar.wire.vocabulary;
import telar.base.ds;

export namespace telar::gui::features::terminal::attachments {

  // One image at a time, one chunk in flight: the runtime answers each before the next goes,
  // which keeps a large image from crowding the pane's input on the connection.
  class AttachmentStaging {
  public:
    enum class Outcome : std::uint8_t {
      // The reply is not the one this staging waits for.
      ignored,
      // A chunk arrived; the next is due.
      advanced,
      // The image arrived whole: the reply names its path.
      staged,
      // The reply broke the sequence, and the staging ended.
      failed,
    };

    struct Settled {
      Outcome outcome = Outcome::ignored;
      AttachmentTarget target;
    };

    explicit AttachmentStaging(Memory& memory) noexcept;

    // Takes a copy of `png` to stage for the agent of `target`; false while another is staged.
    bool begin(AttachmentTarget target, std::span<const std::byte> png);

    // The request for the next chunk, with no request id: none while one is in flight or none
    // is staged. Its bytes borrow the staging's copy until the next change.
    [[nodiscard]] ds::Option<StageAttachment> next() const noexcept;
    void asked(std::uint64_t request_id) noexcept;

    Settled receive(const AttachmentStaged& reply) noexcept;
    // Ends the staging when `request_id` is the chunk in flight, and says whose it was.
    [[nodiscard]] ds::Option<AttachmentTarget> fail(std::uint64_t request_id) noexcept;
    void reset() noexcept;

    [[nodiscard]] bool active() const noexcept;

  private:
    SensitiveBytes<Memory> png_;
    AttachmentTarget target_;
    std::uint64_t transfer_ = 0;
    std::uint64_t offset_ = 0;
    std::uint64_t in_flight_ = 0;
  };

}
