module telar.platform.thread;

import std;
import telar.sys.process;
#ifdef __APPLE__
import telar.sys.apple;
#endif
#ifdef __linux__
import telar.sys.linux_api;
#endif

namespace telar::runtime {

  std::uint64_t currentThreadId() noexcept {
#ifdef __APPLE__
    std::uint64_t identity = 0;

    [[tbc::unsafe("a null thread is the calling one, and the call writes only identity, a local")]] {
      ::pthread_threadid_np(nullptr, &identity);
    }

    return identity;
#else
    return static_cast<std::uint64_t>(::gettid());
#endif
  }

  void setThreadName(ThreadName name) noexcept {
    [[tbc::unsafe("ThreadName's constructor proved at compile time that its text ends in a NUL, and a constant text lives as long as the program")]] {
#ifdef __APPLE__
      ::pthread_setname_np(name.text());
#else
      ::pthread_setname_np(::pthread_self(), name.text());
#endif
    }
  }

}
