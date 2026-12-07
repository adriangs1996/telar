module;

module telar.runtime.core.client_control;

import telar.runtime.transport.connection;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime {

  RuntimeClipboardReader::Result RuntimeClipboardReader::observe(const Request& /*request*/) noexcept {
    return clipboard::read(runtime_clipboard_max_bytes);
  }

  void RuntimeClipboardReader::stop() noexcept {}

}
