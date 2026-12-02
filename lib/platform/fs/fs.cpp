module telar.platform.fs;

import std;
import telar.sys.posix;
import telar.tbc;
import telar.platform.error;
import telar.base.ds;
import telar.base.text;
#ifdef __linux__
import telar.sys.linux_api;
#endif
#ifdef __APPLE__
import telar.sys.apple;
#endif

namespace telar::runtime {
  namespace {

    constexpr mode_t private_directory_mode = 0700;
    constexpr mode_t private_file_mode = 0600;

    // Fills `bytes` from `descriptor`, retrying interrupted reads; false when the file ends early or
    // holds more than `bytes`.
    bool readExactly(int descriptor, std::span<std::byte> bytes) noexcept {
      std::size_t offset = 0;

      while (offset < bytes.size()) {
        const auto count = sys::read(descriptor, bytes.subspan(offset));
        if (count < 0 && sys::lastError() == EINTR) {
          continue;
        }

        if (count <= 0) {
          return false;
        }

        offset += static_cast<std::size_t>(count);
      }

      ds::Array<std::byte, 1> extra{};

      for (;;) {
        const auto count = sys::read(descriptor, extra.viewMut());
        if (count >= 0 || sys::lastError() != EINTR) {
          return count == 0;
        }
      }
    }

    constexpr std::size_t temporary_name_bytes = 64;

    // Writes .telar-write-<16 random hexadecimal digits>.tmp to the zeroed `name`, which keeps
    // its terminating NUL.
    void randomTemporaryName(ds::Array<char, temporary_name_bytes>& name) noexcept {
      constexpr std::string_view prefix = ".telar-write-";
      constexpr std::string_view suffix = ".tmp";
      ds::Array<std::uint8_t, sizeof(std::uint64_t)> nonce{};
      const auto output = name.viewMut();

      randomBytes(std::as_writable_bytes(nonce.viewMut()));
      std::ranges::copy(prefix, output.begin());
      const auto digits = encodeLowerHex(nonce.view(), output.subspan(prefix.size()));

      std::ranges::copy(suffix, output.subspan(prefix.size() + digits.size()).begin());
    }

    // A descriptor of `directory` itself, which a DirectoryStream reads.
    FileDescriptor openCurrentDirectory(int directory) noexcept {
      return FileDescriptor{openAtPath(directory, ".", combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC))};
    }

  }

  void createPrivateDirectory(std::string_view path) {
    if (path.empty() || path.front() != '/' || path.size() >= PATH_MAX || path.contains('\0')) {
      throw SystemError{"Invalid absolute private directory", EINVAL};
    }

    for (std::size_t index = 1; index <= path.size(); ++index) {
      if (index != path.size() && path[index] != '/') {
        continue;
      }

      const auto created = mkdirPath(path.substr(0, index), private_directory_mode);
      if (created != 0 && sys::lastError() != EEXIST) {
        throw SystemError{"Create private directory"};
      }
    }

    const FileDescriptor directory{openPath(path, combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC, O_NOFOLLOW))};
    struct stat state{};
    const bool opened = directory && sys::fstat(directory.get(), state) == 0;
    if (!opened) {
      throw SystemError{"Open private directory"};
    }

    if (state.st_uid != ::geteuid()) {
      throw SystemError{"Private directory belongs to another user", EACCES};
    }

    [[tbc::unsafe("directory is the descriptor this function owns, checked open above")]] const auto restricted = ::fchmod(directory.get(), private_directory_mode);
    if (restricted != 0) {
      throw SystemError{"Restrict private directory permissions"};
    }
  }

  FileDescriptor openPrivateParent(std::string_view file_path) {
    const auto separator = file_path.rfind('/');
    if (file_path.empty() || file_path.front() != '/' || file_path.size() >= PATH_MAX || separator == file_path.size() - 1 || file_path.contains('\0')) {
      throw SystemError{"invalid absolute runtime file path", EINVAL};
    }

    FileDescriptor parent{openPath(file_path.substr(0, std::max<std::size_t>(separator, 1)), combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC))};
    struct stat state{};
    const bool opened = parent && sys::fstat(parent.get(), state) == 0;
    if (!opened) {
      throw SystemError{"open runtime file directory"};
    }

    constexpr mode_t writable_by_others = 0022;
    if (state.st_uid != ::geteuid() || (state.st_mode & writable_by_others) != 0) {
      throw SystemError{"runtime directory must be owned by the user and not writable by others", EACCES};
    }

    return parent;
  }

  DirectoryStream::DirectoryStream(int directory)
      : DirectoryStream(openCurrentDirectory(directory)) {}

  DirectoryStream::DirectoryStream(FileDescriptor iterator)
      : stream_(nullptr) {
    if (!iterator) {
      throw SystemError{"Open directory iterator"};
    }

    [[tbc::unsafe("iterator is an open descriptor, checked above, which the stream takes when fdopendir succeeds")]] {
      stream_ = ::fdopendir(iterator.get());
    }

    if (stream_ == nullptr) {
      throw SystemError{"Create directory iterator"};
    }

    iterator.release();
  }

  DirectoryStream::~DirectoryStream() {
    [[tbc::unsafe("stream_ is the open stream the constructor checked non-null, and only this object closes it")]] {
      ::closedir(stream_);
    }
  }

  int DirectoryStream::descriptor() const noexcept {
    [[tbc::unsafe("stream_ is the open stream the constructor checked non-null, closed only by the destructor")]] {
      return ::dirfd(stream_);
    }
  }

  const dirent* DirectoryStream::next() {
    for (;;) {
      sys::setLastError(0);
      [[tbc::unsafe("stream_ is the open stream the constructor checked non-null, closed only by the destructor")]] const auto* entry = ::readdir(stream_); // NOLINT(concurrency-mt-unsafe): readdir is unsafe only on a stream that another thread reads too, and this stream is the object's own
      if (entry == nullptr) {
        if (sys::lastError() != 0) {
          throw SystemError{"Read directory entry"};
        }

        return nullptr;
      }

      const std::string_view name{std::data(entry->d_name)};
      if (name != "." && name != "..") {
        return entry;
      }
    }
  }

  tbc::val_a<ds::Option<std::string_view>> readRegularFile(std::string_view path, tbc::val_a<std::span<char>> buffer) noexcept {
    const FileDescriptor file{openPath(path, combineFlags(O_RDONLY, O_NONBLOCK, O_CLOEXEC, O_NOCTTY))};
    struct stat status{};
    const bool opened = file && sys::fstat(file.get(), status) == 0;
    if (!opened || !S_ISREG(status.st_mode)) {
      return ds::none;
    }

    std::size_t length = 0;

    while (length < buffer.size()) {
      const auto count = sys::read(file.get(), std::as_writable_bytes(buffer.subspan(length)));
      if (count > 0) {
        length += static_cast<std::size_t>(count);
      } else if (count == 0) {
        break;
      } else if (sys::lastError() != EINTR) {
        return ds::none;
      }
    }

    return std::string_view{buffer.data(), length};
  }

  FileDescriptor openBeneath(int root, std::string_view path, OpenMode mode) {
    if (path.empty() || path.front() == '/' || path.size() >= PATH_MAX || path.contains('\0')) {
      throw SystemError{"Invalid package-relative path", EINVAL};
    }

    FileDescriptor parent;

    for (;;) {
      const auto separator = path.find('/');
      const auto component = path.substr(0, separator);
      if (component.empty() || component == "." || component == "..") {
        throw SystemError{"Invalid package-relative component", EINVAL};
      }

      const auto selected_flags = separator == std::string_view::npos ? mode.flags : combineFlags(O_RDONLY, O_DIRECTORY);
      FileDescriptor selected{openAtPath(parent ? parent.get() : root, component, combineFlags(selected_flags, O_NOFOLLOW, O_NONBLOCK, O_NOCTTY, O_CLOEXEC), mode.permissions)};
      if (!selected) {
        throw SystemError{"Open package-relative file"};
      }

      if (separator == std::string_view::npos) {
        return selected;
      }

      parent = std::move(selected);
      path.remove_prefix(separator + 1);
    }
  }

  PrivateFile openPrivateFile(int directory, std::string_view name, std::size_t limit) {
    if (name.empty() || name.size() >= PATH_MAX || name.contains('\0')) {
      throw SystemError{"Invalid private file path", EINVAL};
    }

    FileDescriptor file{openAtPath(directory, name, combineFlags(O_RDONLY, O_NOFOLLOW, O_NONBLOCK, O_CLOEXEC))};
    if (!file) {
      if (sys::lastError() == ENOENT) {
        return PrivateFile{.file = FileDescriptor{}};
      }

      throw SystemError{"Open private file"};
    }

    constexpr mode_t shared_permissions = 0077;
    struct stat state{};
    const auto examined = sys::fstat(file.get(), state);
    if (examined != 0 || !S_ISREG(state.st_mode) || state.st_uid != ::geteuid() || (state.st_mode & shared_permissions) != 0) {
      throw SystemError{"Validate private file", EACCES};
    }

    if (state.st_size < 0 || std::cmp_greater(state.st_size, limit)) {
      throw SystemError{"Private file exceeds its limit", EFBIG};
    }

    return {.file = std::move(file), .size = static_cast<std::size_t>(state.st_size)};
  }

  void readPrivateFileBytes(int file, std::span<unsigned char> bytes) {
    if (!readExactly(file, std::as_writable_bytes(bytes))) {
      throw SystemError{"Private file changed while reading", EIO};
    }
  }

  template <Allocator Memory>
  bool readPrivateFile(int directory, std::string_view name, ds::Vec<unsigned char, Memory>& bytes, std::size_t limit) {
    const auto opened = openPrivateFile(directory, name, limit);
    if (!opened.file) {
      return false;
    }

    bytes.resize(opened.size);
    readPrivateFileBytes(opened.file.get(), bytes.viewMut());
    return true;
  }

  template bool readPrivateFile<Memory>(int directory, std::string_view name, ds::Vec<unsigned char, Memory>& bytes, std::size_t limit);
  template bool readPrivateFile<ConcurrentMemory>(int directory, std::string_view name, ds::Vec<unsigned char, ConcurrentMemory>& bytes, std::size_t limit);
  template bool readPrivateFile<SystemAllocator>(int directory, std::string_view name, ds::Vec<unsigned char, SystemAllocator>& bytes, std::size_t limit);
  template bool readPrivateFile<BudgetAllocator<SystemAllocator>>(int directory, std::string_view name, ds::Vec<unsigned char, BudgetAllocator<SystemAllocator>>& bytes, std::size_t limit);
  template bool readPrivateFile<ErasingAllocator<Memory>>(int directory, std::string_view name, ds::Vec<unsigned char, ErasingAllocator<Memory>>& bytes, std::size_t limit);
  template bool readPrivateFile<ErasingAllocator<ConcurrentMemory>>(int directory, std::string_view name, ds::Vec<unsigned char, ErasingAllocator<ConcurrentMemory>>& bytes, std::size_t limit);

  FileReadError::FileReadError(FileReadFailure failure) noexcept
      : failure_(failure) {}

  FileReadFailure FileReadError::failure() const noexcept {
    return failure_;
  }

  const char* FileReadError::what() const noexcept {
    return failure_ == FileReadFailure::invalid_size ? "Source must be a bounded regular file" : "Source changed while reading";
  }

  std::size_t boundedFileSize(int descriptor, std::size_t maximum_bytes) { // NOLINT(bugprone-easily-swappable-parameters): a descriptor and a byte count, which no caller confuses
    struct stat metadata{};
    const auto examined = sys::fstat(descriptor, metadata);
    if (examined != 0 || !S_ISREG(metadata.st_mode) || metadata.st_size < 0 || std::cmp_greater(metadata.st_size, maximum_bytes)) {
      throw FileReadError{FileReadFailure::invalid_size};
    }

    return static_cast<std::size_t>(metadata.st_size);
  }

  void readFileBytes(int descriptor, std::span<char> bytes) {
    if (!readExactly(descriptor, std::as_writable_bytes(bytes))) {
      throw FileReadError{FileReadFailure::changed};
    }
  }

  FileDescriptor openSourceFile(std::string_view path) {
    FileDescriptor file{openPath(path, combineFlags(O_RDONLY, O_CLOEXEC, O_NONBLOCK, O_NOFOLLOW, O_NOCTTY))};
    if (!file) {
      throw SystemError{"Open source file"};
    }

    return file;
  }

  template <Allocator Memory>
  ds::String<Memory> readFileContents(Memory& memory, int descriptor, std::size_t maximum_bytes) {
    const auto size = boundedFileSize(descriptor, maximum_bytes);
    ds::String<Memory> source{memory};

    source.resize(size);
    readFileBytes(descriptor, source.viewMut());
    return source;
  }

  template <Allocator Memory>
  tbc::val_a<ds::String<Memory>> readFile(tbc::mut_a<Memory> memory, std::string_view path, std::size_t maximum_bytes) {
    const auto file = openSourceFile(path);

    return readFileContents(memory, file.get(), maximum_bytes);
  }

  template ds::String<Memory> readFileContents<Memory>(Memory& memory, int descriptor, std::size_t maximum_bytes);
  template ds::String<ConcurrentMemory> readFileContents<ConcurrentMemory>(ConcurrentMemory& memory, int descriptor, std::size_t maximum_bytes);
  template ds::String<SystemAllocator> readFileContents<SystemAllocator>(SystemAllocator& memory, int descriptor, std::size_t maximum_bytes);
  template ds::String<BudgetAllocator<SystemAllocator>> readFileContents<BudgetAllocator<SystemAllocator>>(BudgetAllocator<SystemAllocator>& memory, int descriptor, std::size_t maximum_bytes);
  template ds::String<RecyclingAllocator<Memory>> readFileContents<RecyclingAllocator<Memory>>(RecyclingAllocator<Memory>& memory, int descriptor, std::size_t maximum_bytes);
  template ds::String<Memory> readFile<Memory>(Memory& memory, std::string_view path, std::size_t maximum_bytes);
  template ds::String<ConcurrentMemory> readFile<ConcurrentMemory>(ConcurrentMemory& memory, std::string_view path, std::size_t maximum_bytes);
  template ds::String<SystemAllocator> readFile<SystemAllocator>(SystemAllocator& memory, std::string_view path, std::size_t maximum_bytes);
  template ds::String<BudgetAllocator<SystemAllocator>> readFile<BudgetAllocator<SystemAllocator>>(BudgetAllocator<SystemAllocator>& memory, std::string_view path, std::size_t maximum_bytes);
  template ds::String<RecyclingAllocator<Memory>> readFile<RecyclingAllocator<Memory>>(RecyclingAllocator<Memory>& memory, std::string_view path, std::size_t maximum_bytes);

  int renameAt(int source_directory, std::string_view source, int destination_directory, std::string_view destination, RenameMode mode) noexcept {
    if (source.contains('\0') || destination.contains('\0')) {
      sys::setLastError(EINVAL);
      return -1;
    }

    if (source.size() >= PATH_MAX || destination.size() >= PATH_MAX) {
      sys::setLastError(ENAMETOOLONG);
      return -1;
    }

    ds::Array<char, PATH_MAX> terminated_source{};
    ds::Array<char, PATH_MAX> terminated_destination{};

    std::ranges::copy(source, terminated_source.viewMut().begin());
    std::ranges::copy(destination, terminated_destination.viewMut().begin());

#ifdef __APPLE__
    const auto flags = mode == RenameMode::create_only ? static_cast<unsigned>(RENAME_EXCL) : 0U;

    [[tbc::unsafe("terminated_source and terminated_destination start zeroed and leave a trailing NUL")]] {
      return ::renameatx_np(source_directory, terminated_source.data(), destination_directory, terminated_destination.data(), flags);
    }
#else
    // glibc's renameat2 and musl, which declares none, both reach this kernel call. No libc
    // header reaches this unit, so __GLIBC__ cannot tell them apart here.
    const unsigned flags = mode == RenameMode::create_only ? RENAME_NOREPLACE : 0;

    [[tbc::unsafe("terminated_source and terminated_destination start zeroed and leave a trailing NUL; renameat2 takes the five arguments passed")]] {
      return static_cast<int>(::syscall(SYS_renameat2, source_directory, terminated_source.data(), destination_directory, terminated_destination.data(), flags));
    }
#endif
  }

  std::size_t resolvePath(std::string_view directory, std::string_view path, std::span<char> resolved) noexcept {
    std::size_t length = 0;

    for (auto remaining : {directory, path}) {
      while (!remaining.empty()) {
        const auto end = remaining.find('/');
        const auto component = end == std::string_view::npos ? remaining : std::string_view{remaining.data(), end};
        if (component == "..") {
          const auto slash = std::string_view{resolved.data(), length}.rfind('/');

          length = slash == std::string_view::npos ? 0 : slash;
        } else if (!component.empty() && component != ".") {
          resolved[length++] = '/';
          std::ranges::copy(component, resolved.subspan(length).begin());
          length += component.size();
        }

        if (end == std::string_view::npos) {
          break;
        }

        remaining.remove_prefix(end + 1);
      }
    }

    if (length == 0) {
      resolved[length++] = '/';
    }

    return length;
  }

  std::string_view workingDirectory(std::span<char, PATH_MAX> buffer) {
    [[tbc::unsafe("getcwd writes at most buffer.size() bytes, a NUL among them, to the buffer")]] const auto* const resolved = ::getcwd(buffer.data(), buffer.size());
    if (resolved == nullptr) {
      throw SystemError{"Resolve working directory"};
    }

    return buffer.data();
  }

  template <Allocator Memory>
  void resolveRelativePath(ds::String<Memory>& path, std::string_view directory) {
    if (path.empty() || path.view().front() == '/') {
      return;
    }

    ds::String<Memory> resolved{path.memory()};

    resolved.resize(directory.size() + path.size() + 2);
    resolved.resize(resolvePath(directory, path, resolved.viewMut()));
    path = std::move(resolved);
  }

  template <Allocator Memory>
  void resolveAbsolutePath(ds::String<Memory>& path) {
    if (path.view().starts_with('/')) {
      return;
    }

    ds::Array<char, PATH_MAX> directory{};

    resolveRelativePath(path, workingDirectory(directory.viewMut()));
  }

  template void resolveRelativePath<Memory>(ds::String<Memory>& path, std::string_view directory);
  template void resolveRelativePath<ConcurrentMemory>(ds::String<ConcurrentMemory>& path, std::string_view directory);
  template void resolveRelativePath<SystemAllocator>(ds::String<SystemAllocator>& path, std::string_view directory);
  template void resolveRelativePath<BudgetAllocator<SystemAllocator>>(ds::String<BudgetAllocator<SystemAllocator>>& path, std::string_view directory);
  template void resolveAbsolutePath<Memory>(ds::String<Memory>& path);
  template void resolveAbsolutePath<ConcurrentMemory>(ds::String<ConcurrentMemory>& path);
  template void resolveAbsolutePath<SystemAllocator>(ds::String<SystemAllocator>& path);
  template void resolveAbsolutePath<BudgetAllocator<SystemAllocator>>(ds::String<BudgetAllocator<SystemAllocator>>& path);

  TemporaryDirectory::TemporaryDirectory(std::string_view pattern) {
    if (pattern.empty() || pattern.front() != '/' || !pattern.ends_with("XXXXXX") || pattern.size() >= path_.size() || pattern.contains('\0')) {
      throw SystemError{"Invalid temporary directory pattern", EINVAL};
    }

    std::ranges::copy(pattern, path_.viewMut().begin());
    path_.atMut(pattern.size()) = '\0';
    [[tbc::unsafe("path_ ends with the NUL written above, and mkdtemp rewrites only the XXXXXX checked before it")]] const auto* const created = ::mkdtemp(path_.dataMut());
    if (created == nullptr) {
      throw SystemError{"Create temporary directory"};
    }

    const std::string_view created_path{path_.data(), pattern.size()};

    directory_.reset(openPath(created_path, combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC)));
    [[tbc::unsafe("fchmod acts on directory_, checked open above")]] const bool prepared = directory_ && sys::fstat(directory_.get(), identity_) == 0 && ::fchmod(directory_.get(), private_directory_mode) == 0;
    if (!prepared) {
      const auto error = sys::lastError();

      rmdirPath(created_path);
      throw SystemError{"Open temporary directory", error};
    }

    length_ = pattern.size();
  }

  TemporaryDirectory::~TemporaryDirectory() {
    removeContents(directory_.get());
    struct stat current{};

    if (lstatPath(path(), current) == 0 && current.st_dev == identity_.st_dev && current.st_ino == identity_.st_ino) {
      rmdirPath(path());
    }
  }

  int TemporaryDirectory::descriptor() const noexcept {
    return directory_.get();
  }

  std::string_view TemporaryDirectory::path() const noexcept {
    return {path_.data(), length_};
  }

  void TemporaryDirectory::removeContents(int directory) noexcept { // NOLINT(misc-no-recursion): descends the temporary tree, one open directory per level
    try {
      DirectoryStream iterator{directory};

      while (const auto* entry = iterator.next()) {
        const std::string_view name{std::data(entry->d_name)};
        const FileDescriptor child{openAtPath(directory, name, combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC))};
        if (child) {
          removeContents(child.get());
        }

        unlinkAtPath(directory, name, child ? AT_REMOVEDIR : 0);
      }
    } catch (...) { // NOLINT(bugprone-empty-catch): removal is best effort, and the destructor that calls it cannot fail
    }
  }

  int writeDescriptor(int descriptor, std::span<const std::uint8_t> bytes) noexcept {
    while (!bytes.empty()) {
      const auto count = sys::write(descriptor, std::as_bytes(bytes));
      if (count < 0 && sys::lastError() == EINTR) {
        continue;
      }

      if (count <= 0) {
        return count == 0 ? EIO : sys::lastError();
      }

      bytes = bytes.subspan(static_cast<std::size_t>(count));
    }

    return 0;
  }

  int writePrivateFile(int directory, std::string_view name, std::span<const std::uint8_t> bytes, PrivateFileMode mode) noexcept {
    if (name.empty() || name.size() > NAME_MAX || name.contains('\0') || name.contains('/') || name == "." || name == "..") {
      return EINVAL;
    }

    constexpr unsigned maximum_attempts = 8;

    for (unsigned attempt = 0; attempt < maximum_attempts; ++attempt) {
      ds::Array<char, temporary_name_bytes> temporary{};

      randomTemporaryName(temporary);
      const std::string_view temporary_name{temporary.data()};
      FileDescriptor file{openAtPath(directory, temporary_name, combineFlags(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), private_file_mode)};
      if (!file) {
        if (sys::lastError() == EEXIST) {
          continue;
        }

        return sys::lastError();
      }

      const int written = writeDescriptor(file.get(), bytes);
      [[tbc::unsafe("file is the descriptor this loop owns, checked open above")]] const bool synced = written == 0 && ::fsync(file.get()) == 0;
      if (!synced) {
        const int failure = written != 0 ? written : sys::lastError();

        file.reset();
        unlinkAtPath(directory, temporary_name);
        return failure;
      }

      file.reset();

      const int renamed = renameAt(directory, temporary_name, directory, name, mode);
      if (renamed != 0) {
        const int failure = sys::lastError();

        unlinkAtPath(directory, temporary_name);
        return failure;
      }

      return 0;
    }

    return EEXIST;
  }

  FileDescriptor openLockFile(int directory, std::string_view name) noexcept {
    // XNU can fail openat(O_CREAT) with ENOENT while another process creates the same name;
    // the name exists by then, so the next attempt opens it.
    constexpr unsigned maximum_attempts = 8;
    FileDescriptor file;

    for (unsigned attempt = 0; attempt < maximum_attempts && !file; ++attempt) {
      file.reset(openAtPath(directory, name, combineFlags(O_RDWR, O_CREAT, O_NOFOLLOW, O_NONBLOCK, O_CLOEXEC), private_file_mode));
      if (!file && sys::lastError() != ENOENT && sys::lastError() != EINTR) {
        break;
      }
    }

    return file;
  }

}
