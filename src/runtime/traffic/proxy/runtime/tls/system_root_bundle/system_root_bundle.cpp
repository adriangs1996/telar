module telar.runtime.traffic.proxy.runtime.tls.system_root_bundle;

import telar.sys.posix;
import telar.platform.error;
import telar.platform.fs;

namespace telar::runtime {

  SystemRootBundle::SystemRootBundle(ConcurrentMemory& memory)
      : bytes_(memory, maximum_bytes + 1) {
    const auto storage = bytes_.appendUninitialized(maximum_bytes + 1);
    const auto destination = ds::asCharsMut(storage);

    for (const auto path : paths) {
      const auto contents = readRegularFile(path, destination);
      if (contents && contents->size() <= maximum_bytes) {
        bytes_.truncate(contents->size());
        return;
      }
    }

    throw SystemError{"Read system PEM root bundle", ENOENT};
  }

  std::span<const std::uint8_t> SystemRootBundle::bytes() const noexcept {
    return bytes_.readable();
  }

}
