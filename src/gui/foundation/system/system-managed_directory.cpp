module telar.gui.foundation.system;

import std;

import telar.sys.posix;
import telar.platform.error;
import telar.platform.fs;
import telar.platform.primitives;

namespace telar::gui::inline foundation::inline system {

  void prepareManagedDirectory(std::string_view path) {
    if (path.empty() || path.front() != '/' || path.contains('\0') || path.size() >= PathLimits::path_bytes) {
      throw std::invalid_argument{"Invalid managed runtime directory"};
    }

    constexpr mode_t owner_only = 0700;
    const auto failed = runtime::mkdirPath(path, owner_only) != 0;
    if (failed && sys::lastError() != EEXIST) {
      throw runtime::SystemError{"Create managed runtime directory"};
    }

    runtime::createPrivateDirectory(path);
  }

}
