export module telar.platform.daemon;

import std;

import telar.base.memory.allocators;
import telar.platform.paths;
import telar.platform.process;

import telar.platform.primitives;
import telar.sys.posix;

// Interface: telar_platform/daemon.cppm
export {
  namespace telar::runtime::cli {

    [[tbc::unchecked("path is a NUL-terminated string")]] FileDescriptor openStartLog(const char* path) noexcept;
    [[tbc::unchecked("executable and log_path are NUL-terminated strings, and arguments a null-terminated array of NUL-terminated strings")]] pid_t spawnDaemon(const char* executable, char* const* arguments, const char* log_path);

    template <Allocator Memory>
    pid_t launchDaemon(Memory& memory, const ServerOptions& options, const RuntimePaths<Memory>& paths, const ExecutablePath& executable);

  }
}

// The allocators the template above is built for, in daemon.cpp: those of RuntimePaths.
namespace telar::runtime::cli {

  extern template pid_t launchDaemon<Memory>(Memory&, const ServerOptions&, const RuntimePaths<Memory>&, const ExecutablePath&);
  extern template pid_t launchDaemon<ConcurrentMemory>(ConcurrentMemory&, const ServerOptions&, const RuntimePaths<ConcurrentMemory>&, const ExecutablePath&);
  extern template pid_t launchDaemon<SystemAllocator>(SystemAllocator&, const ServerOptions&, const RuntimePaths<SystemAllocator>&, const ExecutablePath&);
  extern template pid_t launchDaemon<BudgetAllocator<SystemAllocator>>(BudgetAllocator<SystemAllocator>&, const ServerOptions&, const RuntimePaths<BudgetAllocator<SystemAllocator>>&, const ExecutablePath&);
  extern template pid_t launchDaemon<SynchronizedAllocator<BudgetAllocator<SystemAllocator>>>(SynchronizedAllocator<BudgetAllocator<SystemAllocator>>&, const ServerOptions&, const RuntimePaths<SynchronizedAllocator<BudgetAllocator<SystemAllocator>>>&, const ExecutablePath&);

}
