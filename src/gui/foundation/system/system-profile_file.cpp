module telar.gui.foundation.system;

import std;
import telar.sys.posix;

import telar.platform.error;
import telar.machines;
import telar.platform.fs;
import telar.gui.foundation.text;
import telar.wire.vocabulary;
import telar.gui.foundation.core;
import telar.platform.primitives;
import telar.base.ds;

namespace telar::gui::inline foundation::inline system {

  namespace {

    // open(2) and flock(2) take their flags as an int; the bits are combined unsigned.
    template <std::same_as<int>... Flag>
    constexpr int combineFlags(Flag... flags) noexcept {
      return static_cast<int>((0U | ... | static_cast<unsigned>(flags)));
    }

    struct PrivateMode {
      static constexpr mode_t file = 0600;
      static constexpr mode_t shared = 0077;
    };

    void requirePrivateRegularFile(int descriptor) {
      struct stat state{};
      [[tbc::unsafe("fstat writes only state, a local; the kernel checks the descriptor")]] const auto failed = ::fstat(descriptor, &state) != 0;
      if (failed) {
        throw runtime::SystemError{"Inspect machine profile file"};
      }

      if (!S_ISREG(state.st_mode) || state.st_uid != ::geteuid() || (state.st_mode & PrivateMode::shared) != 0) {
        throw InsecureProfileFile{};
      }
    }

    runtime::FileDescriptor openProfileLockFile(int directory, std::string_view name) {
      try {
        try {
          return runtime::openBeneath(directory, name, {.flags = combineFlags(O_RDWR, O_CREAT, O_EXCL), .permissions = PrivateMode::file});
        } catch (const runtime::SystemError& error) {
          if (error.code() != EEXIST) {
            throw;
          }
        }

        return runtime::openBeneath(directory, name, {.flags = O_RDWR});
      } catch (const runtime::SystemError& error) {
        if (error.code() == ELOOP) {
          throw InsecureProfileFile{};
        }

        throw runtime::SystemError{"Open machine profile lock", error.code()};
      }
    }

    void waitForProfileLock(int descriptor, const std::stop_token& stop) {
      std::binary_semaphore cancellation{0};
      const std::stop_callback notify_stop{stop, [&cancellation] {
                                             cancellation.release();
                                           }};

      constexpr auto retry_interval = std::chrono::milliseconds{20};

      for (;;) {
        if (stop.stop_requested()) {
          throw ProfileOperationCancelled{};
        }

        [[tbc::unsafe("flock takes integers and touches no memory")]] const auto locked = ::flock(descriptor, combineFlags(LOCK_EX, LOCK_NB)) == 0;
        if (locked) {
          return;
        }

        if (sys::lastError() == EINTR) {
          continue;
        }

        if (sys::lastError() != EWOULDBLOCK) {
          throw runtime::SystemError{"Lock machine profiles"};
        }

        static_cast<void>(cancellation.try_acquire_for(retry_interval));
      }
    }

    class TemporaryProfileFile {
    public:
      explicit TemporaryProfileFile(int parent)
          : parent_(parent) {
        constexpr unsigned maximum_attempts = 8;

        for (unsigned attempt = 0; attempt < maximum_attempts; ++attempt) {
          generateName();
          try {
            file_ = runtime::openBeneath(parent_, name_.data(), {.flags = combineFlags(O_WRONLY, O_CREAT, O_EXCL), .permissions = PrivateMode::file});

            return;
          } catch (const runtime::SystemError& error) {
            if (error.code() != EEXIST) {
              throw runtime::SystemError{"Create temporary machine profile file", error.code()};
            }
          }
        }

        throw runtime::SystemError{"Create unique machine profile file", EEXIST};
      }

      ~TemporaryProfileFile() {
        if (!committed_) {
          [[tbc::unsafe("name_ is one byte longer than the name generateName writes into its zeroed array, so a NUL ends it")]] {
            ::unlinkat(parent_, name_.data(), 0);
          }
        }
      }

      TemporaryProfileFile(const TemporaryProfileFile&) = delete;
      TemporaryProfileFile& operator=(const TemporaryProfileFile&) = delete;
      TemporaryProfileFile(TemporaryProfileFile&&) = delete;
      TemporaryProfileFile& operator=(TemporaryProfileFile&&) = delete;

      [[tbc::unchecked("destination is a NUL-terminated string")]] void replace(const char* destination, std::string_view source) {
        if (const auto failure = runtime::writeDescriptor(file_.get(), byteView(source)); failure != 0) {
          throw runtime::SystemError{"Write machine profiles", failure};
        }

        [[tbc::unsafe("fsync takes the descriptor file_ owns and touches no memory")]] const auto synced = ::fsync(file_.get()) == 0;
        if (!synced) {
          throw runtime::SystemError{"Sync machine profiles"};
        }

        file_.reset();
        [[tbc::unsafe("name_ is one byte longer than the name generateName writes into its zeroed array, so a NUL ends it, and replace's precondition makes destination NUL-terminated")]] const auto renamed = ::renameat(parent_, name_.data(), parent_, destination) == 0;
        if (!renamed) {
          throw runtime::SystemError{"Replace machine profiles"};
        }

        committed_ = true;
      }

    private:
      static constexpr std::string_view prefix = ".telar-machine-profile-";
      static constexpr std::string_view hexadecimal = "0123456789abcdef";
      static constexpr std::size_t nonce_bytes = 16;
      static constexpr unsigned hexadecimal_bits = 4;

      void generateName() {
        ds::Array<std::uint8_t, nonce_bytes> nonce{};

        SecureRandom::fill(nonce.viewMut());

        std::ranges::copy(prefix, name_.viewMut().begin());
        auto position = prefix.size();

        for (const auto byte : nonce) {
          name_.atMut(position++) = hexadecimal[byte >> hexadecimal_bits];
          name_.atMut(position++) = hexadecimal[byte % hexadecimal.size()];
        }
      }

      int parent_;
      ds::Array<char, prefix.size() + (nonce_bytes * 2) + 1> name_{};
      runtime::FileDescriptor file_;
      bool committed_ = false;
    };

  }

  InsecureProfileFile::InsecureProfileFile()
      : std::runtime_error("InsecureFile") {}

  const char* ProfileOperationCancelled::what() const noexcept {
    return "Machine profile operation cancelled";
  }

  template <Allocator Memory>
  tbc::val_a<ds::Option<ds::Vec<Byte, Memory>>> readProfileSource(tbc::mut_a<Memory> memory, int directory, std::string_view name) {
    ds::Vec<Byte, Memory> bytes{memory};

    try {
      if (!runtime::readPrivateFile(directory, name, bytes, runtime::machines::MachineLimits::file_bytes)) {
        return ds::none;
      }
    } catch (const runtime::SystemError& error) {
      if (error.code() == EACCES || error.code() == ELOOP || error.code() == EISDIR) {
        throw InsecureProfileFile{};
      }

      throw;
    }

    return bytes;
  }

  template <Allocator Memory>
  tbc::val_a<ds::Option<ds::Vec<Byte, Memory>>> ProfileFileTransaction::read(tbc::mut_a<Memory> memory) const {
    return readProfileSource(memory, parent_.get(), name_.data());
  }

  template <Allocator Memory>
  tbc::val_a<ds::Option<ds::Vec<Byte, Memory>>> ProfileFile::read(tbc::mut_a<Memory> memory) const {
    return readProfileSource(memory, AT_FDCWD, path());
  }

  template tbc::val_a<ds::Option<ds::Vec<Byte, telar::Memory>>> readProfileSource<telar::Memory>(tbc::mut_a<telar::Memory> memory, int directory, std::string_view name);
  template tbc::val_a<ds::Option<ds::Vec<Byte, telar::ConcurrentMemory>>> readProfileSource<telar::ConcurrentMemory>(tbc::mut_a<telar::ConcurrentMemory> memory, int directory, std::string_view name);
  template tbc::val_a<ds::Option<ds::Vec<Byte, telar::Memory>>> ProfileFileTransaction::read<telar::Memory>(tbc::mut_a<telar::Memory> memory) const;
  template tbc::val_a<ds::Option<ds::Vec<Byte, telar::ConcurrentMemory>>> ProfileFileTransaction::read<telar::ConcurrentMemory>(tbc::mut_a<telar::ConcurrentMemory> memory) const;
  template tbc::val_a<ds::Option<ds::Vec<Byte, telar::Memory>>> ProfileFile::read<telar::Memory>(tbc::mut_a<telar::Memory> memory) const;
  template tbc::val_a<ds::Option<ds::Vec<Byte, telar::ConcurrentMemory>>> ProfileFile::read<telar::ConcurrentMemory>(tbc::mut_a<telar::ConcurrentMemory> memory) const;

  ProfileFile::ProfileFile(std::string_view path, std::stop_token stop)
      : stop_(std::move(stop)) {
    if (path.empty() || path.contains('\0') || path.ends_with('/')) {
      throw runtime::SystemError{"Invalid machine profile path", EINVAL};
    }

    BoundedText<PathLimits::path_bytes - 1> absolute;

    if (!path.starts_with('/')) {
      ds::Array<char, PathLimits::path_bytes> current{};
      [[tbc::unsafe("getcwd writes at most current.size() bytes, a NUL among them, into current")]] const auto* const resolved = ::getcwd(current.dataMut(), current.size());
      if (resolved == nullptr) {
        throw runtime::SystemError{"Resolve machine profile directory"};
      }

      absolute.append(current.data());
      absolute.append("/");
    }

    absolute.append(path);
    path_length_ = absolute.view().size();
    std::ranges::copy(absolute.view(), path_.viewMut().begin());
    name_offset_ = absolute.view().rfind('/') + 1;
    const auto name = absolute.view().substr(name_offset_);
    if (name == "." || name == ".." || name.size() > PathLimits::component_bytes) {
      throw runtime::SystemError{"Invalid machine profile file name", EINVAL};
    }
  }

  std::string_view ProfileFile::path() const noexcept {
    return {path_.data(), path_length_};
  }

  ProfileFileTransaction ProfileFile::lock() const {
    ds::Array<char, PathLimits::path_bytes> parent_path{};
    const auto parent_length = std::max<std::size_t>(1, name_offset_ - 1);

    std::copy_n(path_.begin(), parent_length, parent_path.dataMut());
    runtime::createPrivateDirectory({parent_path.data(), parent_length});
    auto parent = runtime::openPrivateParent(path());
    const auto name = path().substr(name_offset_);
    constexpr std::string_view lock_suffix = ".lock";
    BoundedText<PathLimits::component_bytes> lock_name;

    lock_name.append(name);
    lock_name.append(lock_suffix);
    auto held = openProfileLockFile(parent.get(), lock_name.view());

    requirePrivateRegularFile(held.get());
    waitForProfileLock(held.get(), stop_);

    return {std::move(parent), std::move(held), name};
  }

  ProfileFileTransaction::ProfileFileTransaction(runtime::FileDescriptor parent, runtime::FileDescriptor lock, std::string_view name)
      : parent_(std::move(parent)),
        lock_(std::move(lock)) {
    std::ranges::copy(name, name_.viewMut().begin());
  }

  void ProfileFileTransaction::replace(std::string_view source) const {
    TemporaryProfileFile temporary{parent_.get()};

    [[tbc::unsafe("the constructor copied at most component_bytes bytes into name_, a zeroed array one byte longer, so a NUL ends it")]] {
      temporary.replace(name_.data(), source);
    }
  }

}
