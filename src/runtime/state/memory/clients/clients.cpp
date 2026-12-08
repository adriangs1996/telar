module telar.runtime.state.memory.clients;

import std;
import telar.base.ds;

namespace telar::runtime::state::memory {

  PendingClipboard::PendingClipboard(ConcurrentMemory& memory)
      : bytes_(memory) {}

  void PendingClipboard::replace(std::uint64_t pane, std::span<const Byte> bytes) {
    if (bytes.size() > capacity) {
      throw EncodingError{"Selection exceeds the clipboard limit"};
    }

    ds::Vec<Byte, ConcurrentMemory> replacement{bytes_.memory(), bytes};

    std::swap(bytes_, replacement);
    pane_ = pane;
    pending_ = true;
  }

  bool PendingClipboard::pending() const noexcept {
    return pending_;
  }

  PaneClipboard PendingClipboard::message() const noexcept {
    return {.pane_id = pane_, .bytes = bytes_};
  }

  void PendingClipboard::delivered() noexcept {
    pending_ = false;
  }

  SentDocuments::Item* SentDocuments::entry(std::uint64_t id) noexcept {
    for (std::size_t index = 0; index < count; ++index) {
      if (items[index].id == id) {
        return &items.atMut(index);
      }
    }

    if (count == items.size()) {
      return nullptr;
    }

    items.atMut(count) = Item{.id = id};
    return &items.atMut(count++);
  }

  void SentDocuments::erase(std::size_t index) noexcept {
    const auto stored = items.viewMut().first(count);

    std::ranges::move(stored.subspan(index + 1), stored.subspan(index).begin());
    --count;
  }

  bool SentDocuments::settled(Mark current) const noexcept {
    return mark == current;
  }

  void SentDocuments::settle(Mark current) noexcept {
    mark = current;
  }

  Attachment::Attachment(ConcurrentMemory& memory, GraphicsCreditBudget& budget, std::uint64_t pane, std::shared_ptr<PaneMedia> media)
      : pane_id(pane),
        frames(memory, pane),
        graphics(budget, pane, std::move(media)) {}

  ClientSession::ClientSession(ConcurrentMemory& memory, std::uint64_t session_id, FileDescriptor descriptor)
      : id(session_id),
        generation(session_id),
        connection(memory, std::move(descriptor)),
        attachments(memory),
        clipboard(memory),
        deferred_report(memory) {
    attachments.reserve(attachment_capacity);
  }

  std::size_t ClientSession::availableAttachmentSlot() const {
    std::uint64_t occupied = 0;

    for (const auto& entry : attachments) {
      occupied |= std::uint64_t{1} << entry->slot;
    }

    if (occupied == std::numeric_limits<std::uint64_t>::max()) {
      throw std::bad_alloc{};
    }

    return static_cast<std::size_t>(std::countr_zero(~occupied));
  }

  std::uint32_t ClientSession::observerBit() const noexcept {
    return event_identity == 0 ? 0 : std::uint32_t{1} << (event_identity % client_capacity);
  }

  const Attachment* ClientSession::attachment(std::uint64_t pane_id) const noexcept {
    for (const auto& entry : attachments) {
      if (entry->pane_id == pane_id) {
        return &entry.get();
      }
    }

    return nullptr;
  }

  Attachment* ClientSession::attachmentMut(std::uint64_t pane_id) noexcept {
    for (auto& entry : attachments.viewMut()) {
      if (entry->pane_id == pane_id) {
        return &entry.getMut();
      }
    }

    return nullptr;
  }

  ClientSession& requireClient(const Clients& clients, std::uint64_t identity) {
    auto* client = clients.find(identity);
    if (client == nullptr) {
      throw RequestError{FailureCode::invalid_request, "Client does not exist"};
    }

    return *client;
  }

}
