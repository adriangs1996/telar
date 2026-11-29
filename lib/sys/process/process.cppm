module;
#include <csignal>
#include <pthread.h>
#include <sched.h>
#include <spawn.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif

// POSIX defines environ without a header that has to declare it, and Darwin's declare none.
extern "C" char** environ;

export module telar.sys.process;

// The C headers stay in this global module fragment only; importers reach their
// declarations through these using-declarations instead of including them.
export {
  // Processes and process groups.
  // POSIX's own name.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreserved-identifier"
  using ::_exit;
#pragma clang diagnostic pop
  using ::environ;
  using ::execv;
  using ::execve;
  using ::execvp;
  using ::fork;
  using ::getpgid;
  using ::getpgrp;
  using ::pid_t;
  using ::setsid;
  using ::waitpid;

  // Signals.
  using ::kill;
  using ::pthread_sigmask;
  using ::raise;
  using ::sigaction;
  using ::sigaddset;
  using ::sigemptyset;
  using ::sigfillset;
  using ::sigismember;
  using ::signal;
  using ::sigpending;
  using ::sigprocmask;
  using ::sigset_t;
  using ::sigwait;

  // posix_spawn.
  using ::posix_spawn;
  using ::posix_spawn_file_actions_addclose;
  using ::posix_spawn_file_actions_adddup2;
  using ::posix_spawn_file_actions_addopen;
  using ::posix_spawn_file_actions_destroy;
  using ::posix_spawn_file_actions_init;
  using ::posix_spawn_file_actions_t;
  using ::posix_spawnattr_destroy;
  using ::posix_spawnattr_init;
  using ::posix_spawnattr_setflags;
  using ::posix_spawnattr_setpgroup;
  using ::posix_spawnattr_setsigdefault;
  using ::posix_spawnattr_setsigmask;
  using ::posix_spawnattr_t;
  using ::posix_spawnp;

  // Resource limits.
  using ::getpriority;
  using ::getrlimit;
  using ::id_t;
  using ::rlim_t;
  using ::rlimit;
  using ::setpriority;
  using ::setrlimit;

  // Terminals and pseudo-terminals.
  using ::cfmakeraw;
  using ::openpty;
  using ::tcflush;
  using ::tcgetattr;
  using ::tcgetpgrp;
  using ::tcsetattr;
  using ::termios;
  using ::winsize;

  // Threads.
  using ::pthread_attr_destroy;
  using ::pthread_attr_init;
  using ::pthread_attr_setdetachstate;
  using ::pthread_attr_setstacksize;
  using ::pthread_attr_t;
  using ::pthread_create;
  using ::pthread_detach;
  using ::pthread_join;
  using ::pthread_mutex_lock;
  using ::pthread_mutex_t;
  using ::pthread_mutex_unlock;
  using ::pthread_self;
  using ::pthread_setname_np;
  using ::pthread_t;
  using ::sched_yield;
}

// Macros do not cross an import. Each one the tree reads is captured while the headers still
// define it, undefined, and exported under its own name, so `SIGTERM` reads the same to an
// importer that includes the header and to one that only imports this module.
// NOLINTNEXTLINE(cppcoreguidelines-macro-usage): an X-macro lists the C macros to capture, which no template can name
#define TELAR_SYS_SIGNALS(X) \
  X(NSIG)                    \
  X(SA_RESTART)              \
  X(SIGCHLD)                 \
  X(SIGCONT)                 \
  X(SIGHUP)                  \
  X(SIGINT)                  \
  X(SIGKILL)                 \
  X(SIGPIPE)                 \
  X(SIGQUIT)                 \
  X(SIGSTOP)                 \
  X(SIGTERM)                 \
  X(SIG_BLOCK)               \
  X(SIG_SETMASK)

// waitpid and posix_spawn.
// NOLINTNEXTLINE(cppcoreguidelines-macro-usage): an X-macro lists the C macros to capture, which no template can name
#define TELAR_SYS_SPAWN(X)  \
  X(POSIX_SPAWN_SETPGROUP)  \
  X(POSIX_SPAWN_SETSID)     \
  X(POSIX_SPAWN_SETSIGDEF)  \
  X(POSIX_SPAWN_SETSIGMASK) \
  X(WNOHANG)

// Terminal modes and the terminal ioctls.
// NOLINTNEXTLINE(cppcoreguidelines-macro-usage): an X-macro lists the C macros to capture, which no template can name
#define TELAR_SYS_TERMINALS(X) \
  X(ECHO)                      \
  X(ICANON)                    \
  X(ISIG)                      \
  X(TCIOFLUSH)                 \
  X(TCSAFLUSH)                 \
  X(TIOCGPGRP)                 \
  X(TIOCGWINSZ)                \
  X(TIOCSCTTY)                 \
  X(TIOCSWINSZ)                \
  X(VEOF)                      \
  X(VINTR)                     \
  X(VQUIT)                     \
  X(VSUSP)                     \
  X(_POSIX_VDISABLE)

// glibc declares these as enumerators and defines each macro as its own name.
// NOLINTNEXTLINE(cppcoreguidelines-macro-usage): an X-macro lists the C macros to capture, which no template can name
#define TELAR_SYS_ENUMERATORS(X) \
  X(PRIO_PROCESS)                \
  X(PTHREAD_CREATE_DETACHED)     \
  X(RLIMIT_NOFILE)

namespace telar::sys::captured {

#define TELAR_SYS_CAPTURE(name) inline constexpr auto name##_ = name;
  TELAR_SYS_SIGNALS(TELAR_SYS_CAPTURE)
  TELAR_SYS_SPAWN(TELAR_SYS_CAPTURE)
  // POSIX spells _POSIX_VDISABLE with a leading underscore.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreserved-identifier"
  TELAR_SYS_TERMINALS(TELAR_SYS_CAPTURE)
#pragma clang diagnostic pop
#ifndef __GLIBC__
  TELAR_SYS_ENUMERATORS(TELAR_SYS_CAPTURE)
#endif

  inline constexpr pthread_mutex_t mutex_initializer = PTHREAD_MUTEX_INITIALIZER;

  // The handlers other than SIG_DFL are integers cast to function pointers, which no constant
  // expression can hold.
  inline constexpr auto default_handler = SIG_DFL;
  [[tbc::unsafe("SIG_ERR is the integer -1 that signal's contract returns on failure, cast to a handler to be compared and never called")]] inline const auto error_handler = SIG_ERR;
  [[tbc::unsafe("SIG_IGN is the integer 1 that signal and sigaction take as the disposition that ignores a signal, cast to a handler to be stored or compared and never called")]] inline const auto ignore_handler = SIG_IGN;

}

#undef NSIG
#undef SA_RESTART
#undef SIGCHLD
#undef SIGCONT
#undef SIGHUP
#undef SIGINT
#undef SIGKILL
#undef SIGPIPE
#undef SIGQUIT
#undef SIGSTOP
#undef SIGTERM
#undef SIG_BLOCK
#undef SIG_SETMASK
#undef POSIX_SPAWN_SETPGROUP
#undef POSIX_SPAWN_SETSID
#undef POSIX_SPAWN_SETSIGDEF
#undef POSIX_SPAWN_SETSIGMASK
#undef WNOHANG
#undef ECHO
#undef ICANON
#undef ISIG
#undef TCIOFLUSH
#undef TCSAFLUSH
#undef TIOCGPGRP
#undef TIOCGWINSZ
#undef TIOCSCTTY
#undef TIOCSWINSZ
#undef VEOF
#undef VINTR
#undef VQUIT
#undef VSUSP
// The system header defines it.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreserved-macro-identifier"
#undef _POSIX_VDISABLE
#pragma clang diagnostic pop
#undef PRIO_PROCESS
#undef PTHREAD_CREATE_DETACHED
#undef RLIMIT_NOFILE
#undef PTHREAD_MUTEX_INITIALIZER
#undef SIG_DFL
#undef SIG_ERR
#undef SIG_IGN
#undef WIFEXITED
#undef WEXITSTATUS
#undef WTERMSIG

#define TELAR_SYS_CONSTANT(name) inline constexpr auto name = telar::sys::captured::name##_;
#ifdef __GLIBC__
#define TELAR_SYS_ENUMERATOR(name) using ::name;
#else
#define TELAR_SYS_ENUMERATOR TELAR_SYS_CONSTANT
#endif

export {
  TELAR_SYS_SIGNALS(TELAR_SYS_CONSTANT) // NOLINT(readability-identifier-naming): exported under the system's own names
  TELAR_SYS_SPAWN(TELAR_SYS_CONSTANT)   // NOLINT(readability-identifier-naming): exported under the system's own names
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wreserved-identifier"
  TELAR_SYS_TERMINALS(TELAR_SYS_CONSTANT) // NOLINT(bugprone-reserved-identifier,cert-dcl37-c,cert-dcl51-cpp,readability-identifier-naming): exported under the system's own names, _POSIX_VDISABLE among them
#pragma clang diagnostic pop
  TELAR_SYS_ENUMERATORS(TELAR_SYS_ENUMERATOR) // NOLINT(readability-identifier-naming): exported under the system's own names

  inline constexpr pthread_mutex_t PTHREAD_MUTEX_INITIALIZER = telar::sys::captured::mutex_initializer; // NOLINT(readability-identifier-naming): exported under the system's own names
  inline constexpr auto SIG_DFL = telar::sys::captured::default_handler;                                // NOLINT(readability-identifier-naming): exported under the system's own names
  inline const auto SIG_ERR = telar::sys::captured::error_handler;                                      // NOLINT(readability-identifier-naming): exported under the system's own names
  inline const auto SIG_IGN = telar::sys::captured::ignore_handler;                                     // NOLINT(readability-identifier-naming): exported under the system's own names

  // Darwin reads the status through its address, which no constant expression allows, so these
  // are defined in process.cpp, where the macros are.
  bool WIFEXITED(int status) noexcept;  // NOLINT(readability-identifier-naming): exported under the system's own names
  int WEXITSTATUS(int status) noexcept; // NOLINT(readability-identifier-naming): exported under the system's own names
  int WTERMSIG(int status) noexcept;    // NOLINT(readability-identifier-naming): exported under the system's own names
}

// Members that the headers reach through a macro have no name an importer can spell.
export namespace telar::sys {

  // The handler a sigaction installs, the member each libc wraps in a union behind sa_handler.
  [[tbc::unsafe("sa_handler and sa_sigaction share the union as two function pointers of one size, and sigaction reads sa_handler while SA_SIGINFO is clear")]] inline constexpr auto& signalHandler(struct sigaction& action) noexcept {
    return action.sa_handler;
  }

}
