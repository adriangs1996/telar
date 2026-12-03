module telar.platform.process;

import std;
import telar.sys.posix;
import telar.sys.process;
import telar.platform.error;
import telar.base.ds;
#ifdef __APPLE__
import telar.sys.apple;
#endif
#ifdef __linux__
import telar.sys.linux_api;
#endif

namespace telar::runtime {
  namespace {

    // The status a shell gives a command it could not execute.
    constexpr int exec_failure_status = 127;

    // The descriptors a forked pane child works with before it executes the pane's command.
    struct ChildDescriptors {
      int terminal;
      int directory;
      int status_writer;
      int limit;
    };

    winsize windowSize(TerminalSize size) noexcept {
      return winsize{
          .ws_row = size.rows,
          .ws_col = size.cols,
          .ws_xpixel = static_cast<unsigned short>(std::min<unsigned>(std::numeric_limits<std::uint16_t>::max(), size.cols * size.cell_width_px)),
          .ws_ypixel = static_cast<unsigned short>(std::min<unsigned>(std::numeric_limits<std::uint16_t>::max(), size.rows * size.cell_height_px)),
      };
    }

    void moveAboveStandardStreams(FileDescriptor& descriptor) {
      if (descriptor.get() > STDERR_FILENO) {
        return;
      }

      [[tbc::unsafe("F_DUPFD_CLOEXEC takes one int, the lowest descriptor the copy may have")]] const int duplicated = ::fcntl(descriptor.get(), F_DUPFD_CLOEXEC, STDERR_FILENO + 1); // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
      if (duplicated < 0) {
        throw SystemError{"reserve child descriptor"};
      }

      descriptor.reset(duplicated);
    }

    [[noreturn]] void reportSpawnFailure(int descriptor) noexcept {
      const auto report = std::bit_cast<ds::Array<char, sizeof(int)>>(sys::lastError());
      std::size_t written = 0;

      while (written < report.size()) {
        const auto pending = report.view().subspan(written);
        [[tbc::unsafe("write reads at most pending.size() bytes of pending, a view of report")]] const auto count = ::write(descriptor, pending.data(), pending.size());
        if (count < 0 && sys::lastError() == EINTR) {
          continue;
        }

        if (count <= 0) {
          break;
        }

        written += static_cast<std::size_t>(count);
      }

      [[tbc::unsafe("only the forked child reports a spawn failure, and _exit ends it without running the exit handlers or flushing the streams it copied from the parent")]] {
        _exit(exec_failure_status);
      }
    }

    // The forked child: it takes the terminal as its controlling one and its standard streams,
    // keeps only the status pipe, and executes the command, or reports why it could not.
    [[tbc::unchecked("the caller is a forked child, and specification's executable is NUL-terminated and its arrays null-ended arrays of NUL-terminated strings, in its copy of the parent's memory")]] [[noreturn]] void runChild(const SpawnSpec& specification, ChildDescriptors descriptors) noexcept {
      [[tbc::unsafe("TIOCSCTTY takes an int, and setsid, fchdir and dup2 act on the forked child's own session and on descriptors the parent opened for it")]] {
        if (::setsid() < 0 || ::ioctl(descriptors.terminal, TIOCSCTTY, 0) < 0 || ::fchdir(descriptors.directory) < 0) { // NOLINT(cppcoreguidelines-pro-type-vararg): ioctl's C signature is variadic
          reportSpawnFailure(descriptors.status_writer);
        }

        for (int descriptor = STDIN_FILENO; descriptor <= STDERR_FILENO; ++descriptor) {
          if (::dup2(descriptors.terminal, descriptor) < 0) {
            reportSpawnFailure(descriptors.status_writer);
          }
        }
      }

      [[tbc::unsafe("runChild's precondition: the caller is a forked child, and runChild ends in execve or _exit")]] {
        closeChildDescriptors({.retained = descriptors.status_writer, .limit = descriptors.limit});
      }

      sigset_t signals{};

      [[tbc::unsafe("sigemptyset and pthread_sigmask write and read the sigset_t signals, and signal takes SIG_DFL, no handler")]] {
        sigemptyset(&signals);
        ::pthread_sigmask(SIG_SETMASK, &signals, nullptr);
        for (int signal_number = 1; signal_number < NSIG; ++signal_number) {
          static_cast<void>(::signal(signal_number, SIG_DFL));
        }
      }

      [[tbc::unsafe("runChild's precondition: specification's executable is NUL-terminated and its arrays null-ended, in the child's copy of the parent's memory")]] {
        ::execve(specification.executable, specification.arguments, specification.environment);
      }

      reportSpawnFailure(descriptors.status_writer);
    }

    // The error the child reported through the status pipe before it could execute, EIO for a
    // report cut short; none when the pipe closed empty at exec.
    ds::Option<int> spawnFailure(int reader) noexcept {
      ds::Array<char, sizeof(int)> report{};
      std::size_t received = 0;

      while (received < report.size()) {
        const auto pending = report.viewMut().subspan(received);
        [[tbc::unsafe("read writes at most pending.size() bytes into pending, a view of report")]] const auto count = ::read(reader, pending.data(), pending.size());
        if (count < 0 && sys::lastError() == EINTR) {
          continue;
        }

        if (count == 0) {
          break;
        }

        if (count < 0) {
          return sys::lastError();
        }

        received += static_cast<std::size_t>(count);
      }

      if (received == 0) {
        return ds::none;
      }

      return received == report.size() ? std::bit_cast<int>(report) : EIO;
    }

  }

  void closeChildDescriptors(RetainedDescriptor kept) noexcept {
    const int retained = kept.retained;
    const int descriptor_limit = kept.limit;

#ifdef __APPLE__
    // Only the forked child enumerates descriptors, so no other thread can open
    // one during the scan. proc_pidinfo copies kernel data into this stack buffer.
    constexpr std::size_t listed_descriptors = 1024;
    ds::Array<proc_fdinfo, listed_descriptors> descriptors{};
    [[tbc::unsafe("proc_pidinfo writes at most sizeof(descriptors) bytes into descriptors")]] const int bytes = ::proc_pidinfo(::getpid(), PROC_PIDLISTFDS, 0, descriptors.dataMut(), sizeof(descriptors));

    if (bytes > 0 && std::cmp_less(bytes, sizeof(descriptors)) && static_cast<std::size_t>(bytes) % sizeof(proc_fdinfo) == 0) {
      const auto count = static_cast<std::size_t>(bytes) / sizeof(proc_fdinfo);

      for (std::size_t index = 0; index < count; ++index) {
        const int descriptor = descriptors[index].proc_fd;
        if (descriptor <= STDERR_FILENO || descriptor == retained) {
          continue;
        }

        [[tbc::unsafe("the caller is a forked child that ends in execve or _exit, as the precondition says, so no FileDescriptor it copied closes the descriptor again")]] {
          ::close(descriptor);
        }
      }

      return;
    }
#else
    const auto first = static_cast<unsigned>(STDERR_FILENO + 1);
    const bool lower_closed = retained <= static_cast<int>(first) || ::syscall(SYS_close_range, first, static_cast<unsigned>(retained - 1), 0) == 0;
    const bool upper_closed = ::syscall(SYS_close_range, static_cast<unsigned>(retained + 1), std::numeric_limits<unsigned>::max(), 0) == 0;
    if (lower_closed && upper_closed) {
      return;
    }
#endif

    for (int descriptor = STDERR_FILENO + 1; descriptor < descriptor_limit; ++descriptor) {
      if (descriptor != retained) {
        [[tbc::unsafe("the caller is a forked child that ends in execve or _exit, as the precondition says, so no FileDescriptor it copied closes the descriptor again")]] {
          ::close(descriptor);
        }
      }
    }
  }

  PtyProcess::PtyProcess(const SpawnSpec& specification) {
    [[tbc::unsafe("PtyProcess' precondition: specification's cwd is NUL-terminated; open passes no mode without O_CREAT")]] FileDescriptor directory{::open(specification.cwd, combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
    if (!directory) {
      throw SystemError{"open pane working directory"};
    }

    moveAboveStandardStreams(directory);
    ds::Array<int, 2> pipe_descriptors{};
    [[tbc::unsafe("pipe writes two descriptors, the two ints pipe_descriptors holds")]] const int piped = ::pipe(pipe_descriptors.dataMut());

    if (piped < 0) {
      throw SystemError{"create spawn status pipe"};
    }

    FileDescriptor status_reader{pipe_descriptors[0]};
    FileDescriptor status_writer{pipe_descriptors[1]};

    moveAboveStandardStreams(status_reader);
    moveAboveStandardStreams(status_writer);
    setCloseOnExec(status_reader.get());
    setCloseOnExec(status_writer.get());

    int master = -1;
    int slave = -1;
    auto dimensions = windowSize(specification.size);
    [[tbc::unsafe("openpty writes one int into each of master and slave, and reads the winsize dimensions; it takes no name buffer and no termios")]] const int opened = ::openpty(&master, &slave, nullptr, nullptr, &dimensions);

    if (opened < 0) {
      throw SystemError{"open pseudoterminal"};
    }

    master_.reset(master);
    FileDescriptor slave_descriptor{slave};

    moveAboveStandardStreams(master_);
    moveAboveStandardStreams(slave_descriptor);
    master = master_.get();
    slave = slave_descriptor.get();
    setCloseOnExec(master);
    setCloseOnExec(slave);
    setNonblocking(master);
    [[tbc::unsafe("getdtablesize takes no argument and returns a count")]] const int descriptor_limit = getdtablesize();

    [[tbc::unsafe("the child runs only runChild, which ends in execve or _exit and never returns here")]] {
      process_id_ = ::fork();
    }

    if (process_id_ < 0) {
      throw SystemError{"fork pane process"};
    }

    if (process_id_ == 0) {
      [[tbc::unsafe("fork returned 0, so this is the child, and PtyProcess' precondition gives runChild's texts and arrays, which the child's copy of memory holds")]] {
        runChild(specification, {.terminal = slave, .directory = directory.get(), .status_writer = status_writer.get(), .limit = descriptor_limit});
      }
    }

    slave_descriptor.reset();
    status_writer.reset();
    if (const auto failure = spawnFailure(status_reader.get())) {
      [[tbc::unsafe("process_id_ is the child forked above and not reaped, so its id still names it; waitpid takes no status")]] {
        ::kill(process_id_, SIGKILL);
        while (::waitpid(process_id_, nullptr, 0) < 0 && sys::lastError() == EINTR) {
        }
      }

      process_id_ = -1;
      throw SystemError{"execute pane command", *failure};
    }
  }

  PtyProcess::~PtyProcess() {
    if (process_id_ <= 0 || exit_status_) {
      return;
    }

    shutdown();
    master_.reset();

    [[tbc::unsafe("process_id_ is a child this object forked and has not reaped, and waitpid takes no status")]] {
      while (::waitpid(process_id_, nullptr, 0) < 0 && sys::lastError() == EINTR) {
      }
    }
  }

  int PtyProcess::descriptor() const noexcept {
    return master_.get();
  }

  pid_t PtyProcess::processId() const noexcept {
    return process_id_;
  }

  void PtyProcess::resize(TerminalSize size) {
    auto dimensions = windowSize(size);
    [[tbc::unsafe("TIOCSWINSZ reads one winsize, dimensions, on the terminal this object owns")]] const int resized = ::ioctl(master_.get(), TIOCSWINSZ, &dimensions); // NOLINT(cppcoreguidelines-pro-type-vararg): ioctl's C signature is variadic

    if (resized < 0) {
      throw SystemError{"resize pseudoterminal"};
    }
  }

  ds::Option<pid_t> PtyProcess::foregroundProcessGroup() const noexcept {
    pid_t foreground = 0;
    [[tbc::unsafe("TIOCGPGRP writes one pid_t, foreground, from the terminal this object owns")]] const int asked = ::ioctl(master_.get(), TIOCGPGRP, &foreground); // NOLINT(cppcoreguidelines-pro-type-vararg): ioctl's C signature is variadic

    if (asked < 0 || foreground <= 0) {
      return ds::none;
    }

    return foreground;
  }

  void PtyProcess::signal(int signal_number) const noexcept {
    if (process_id_ > 0 && !exit_status_) {
      [[tbc::unsafe("process_id_ leads a session this object forked and has not reaped, so its group's id still names it")]] {
        ::kill(-process_id_, signal_number);
      }
    }
  }

  void PtyProcess::shutdown() const noexcept {
    if (process_id_ <= 0 || exit_status_) {
      return;
    }

    [[tbc::unsafe("process_id_ is a child this object forked and has not reaped, the foreground group is the terminal's own and not this process's, and tcflush acts on the terminal this object owns")]] {
      if (const auto foreground = foregroundProcessGroup(); foreground && *foreground != ::getpgrp()) {
        ::kill(-*foreground, SIGKILL);
      }

      ::kill(process_id_, SIGKILL);

      // Darwin can retain a dying session leader while unread terminal output drains.
      ::tcflush(master_.get(), TCIOFLUSH);
    }
  }

  ds::Option<int> PtyProcess::reap() noexcept {
    if (!exit_status_ && process_id_ > 0) {
      int status = 0;
      [[tbc::unsafe("waitpid writes one int into status, for the child this object forked")]] const auto reaped = ::waitpid(process_id_, &status, WNOHANG);

      if (reaped == process_id_) {
        exit_status_ = status;
      }
    }

    return exit_status_;
  }

}
