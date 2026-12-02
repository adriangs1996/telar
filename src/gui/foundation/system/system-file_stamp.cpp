module telar.gui.foundation.system;

import std;
import telar.sys.posix;
import telar.platform.primitives;
import telar.base.ds;

namespace telar::gui::inline foundation::inline system {

  ds::Option<FileStamp> FileStamp::read(std::string_view path, FileSymlinks symlinks) noexcept {
    struct stat status{};
    const auto result = symlinks == FileSymlinks::follow ? runtime::statPath(path, status) : runtime::lstatPath(path, status);
    if (result != 0) {
      return {};
    }

#ifdef __APPLE__
    const auto modified = status.st_mtimespec;
#else
    const auto modified = status.st_mtim;
#endif

    return FileStamp{.size = static_cast<std::uint64_t>(status.st_size), .modified_seconds = modified.tv_sec, .modified_nanoseconds = modified.tv_nsec, .kind = static_cast<std::uint32_t>(status.st_mode & static_cast<mode_t>(S_IFMT))};
  }

}
