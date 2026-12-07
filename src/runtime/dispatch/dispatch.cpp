module telar.runtime.dispatch;

namespace telar::runtime::dispatch {

  DiskError::DiskError(FailureCode code, std::string_view message) noexcept
      : code_(code),
        length_(static_cast<std::uint8_t>(std::min(message.size(), maximum_message))) {
    std::ranges::copy(message.substr(0, length_), text_.viewMut().begin());
  }

  FailureCode DiskError::code() const noexcept {
    return code_;
  }

  std::string_view DiskError::message() const noexcept {
    return {text_.data(), length_};
  }

}
