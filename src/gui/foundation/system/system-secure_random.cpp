module telar.gui.foundation.system;

import std;

import telar.platform.primitives;

namespace telar::gui::inline foundation::inline system {

  void SecureRandom::fill(std::span<std::uint8_t> output) noexcept {
    runtime::randomBytes(std::as_writable_bytes(output));
  }

}
