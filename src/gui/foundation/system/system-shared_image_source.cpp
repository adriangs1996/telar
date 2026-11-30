module telar.gui.foundation.system;

import std;

import telar.sys.posix;
import telar.wire.vocabulary;
import telar.platform.primitives;
import telar.base.ds;

namespace telar::gui::inline foundation::inline system {

  namespace {

    bool sharedStorage(const struct stat& status) noexcept {
#ifdef __APPLE__
      // Darwin reports permission bits but no regular-file type for shm_open objects.
      return (status.st_mode & static_cast<mode_t>(S_IFMT)) == 0;
#else
      return S_ISREG(status.st_mode);
#endif
    }

    // A descriptor that stays open across exec is not kept, so a failure here only drops the image.
    bool closeOnExec(int descriptor) noexcept {
      try {
        runtime::setCloseOnExec(descriptor);
        return true;
      } catch (const std::exception&) {
        return false;
      }
    }

  }

  SharedImageSource::SharedImageSource(std::string_view name) {
    validateSharedImageName(name);
    constexpr std::size_t name_capacity = 32;
    constexpr mode_t nonprivate_permissions = 0077;
    ds::Array<char, name_capacity> terminated{};

    std::ranges::copy(name, terminated.viewMut().begin());
#ifdef __linux__
    constexpr int open_flags = O_RDONLY | O_NONBLOCK;
#else
    constexpr int open_flags = O_RDONLY;
#endif
    [[tbc::unsafe("a NUL ends terminated, the zeroed 32 bytes the name, validated at most 31 long, is copied into, and the descriptor shm_open returns is descriptor's to own")]] runtime::FileDescriptor descriptor{::shm_open(terminated.data(), open_flags, 0)};
    if (!descriptor) {
      return;
    }

    struct stat status{};
    [[tbc::unsafe("fstat writes only status, a local, about the descriptor this constructor holds")]] const auto inspected = ::fstat(descriptor.get(), &status) == 0;
    if (!inspected || !sharedStorage(status) || status.st_uid != ::geteuid() || (status.st_mode & nonprivate_permissions) != 0) {
      return;
    }

    const bool close_on_exec = closeOnExec(descriptor.get());
    [[tbc::unsafe("a NUL ends terminated, the zeroed 32 bytes the name, validated at most 31 long, is copied into")]] const bool unlinked = ::shm_unlink(terminated.data()) == 0;
    if (close_on_exec && unlinked) {
      descriptor_ = std::move(descriptor);
    }
  }

  bool SharedImageSource::read(std::span<std::uint8_t> destination) const noexcept {
    if (!descriptor_ || destination.empty()) {
      return false;
    }

    struct stat status{};
    [[tbc::unsafe("fstat writes only status, a local, about the descriptor this source owns")]] const auto inspected = ::fstat(descriptor_.get(), &status) == 0;
    if (!inspected || status.st_size < 0 || std::cmp_less(status.st_size, destination.size())) {
      return false;
    }

    // Kernel-mediated reads retain owned pixels and reject backing-store truncation
    // without dereferencing a peer-controlled mapping on the GUI thread.
    return runtime::GraphicsChildSharedMemory::read(descriptor_.get(), destination, 0);
  }

}
