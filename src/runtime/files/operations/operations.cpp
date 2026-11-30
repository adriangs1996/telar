module telar.runtime.files.operations;

import std;
import telar.tbc;
import telar.sys.posix;
import telar.platform.error;
import telar.platform.fs;
import telar.platform.paths;
import telar.platform.primitives;
import telar.platform.process;
import telar.runtime.files.entry;
import telar.runtime.transport.connection;
import telar.wire.files;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime {

  namespace {

    using Path = ds::String<ConcurrentMemory>;

    // What a copy reads and writes at a time, and the levels of a directory it follows.
    constexpr std::size_t copy_bytes = std::size_t{256} * 1024;
    constexpr std::size_t copy_depth = 64;
    constexpr mode_t permission_bits = 0777;
    constexpr mode_t private_directory = 0700;
    constexpr mode_t new_file = 0666;
    constexpr std::size_t git_output_bytes = std::size_t{16} * 1024;

    // An absolute path with no `..` in it, which is not the root.
    constexpr bool acceptable(std::string_view path) {
      if (!path.starts_with('/') || path.size() < 2 || path.size() > FileLimits::path_bytes || path.contains('\0')) {
        return false;
      }

      for (auto rest = path; !rest.empty();) {
        const auto end = rest.find('/');
        const auto component = rest.substr(0, end);
        if (component == "..") {
          return false;
        }

        rest.remove_prefix(end == std::string_view::npos ? rest.size() : end + 1);
      }

      return true;
    }

    constexpr std::string_view trimmed(std::string_view path) noexcept {
      while (path.size() > 1 && path.ends_with('/')) {
        path.remove_suffix(1);
      }

      return path;
    }

    constexpr std::string_view parentOf(std::string_view path) {
      path = trimmed(path);

      const auto slash = path.find_last_of('/');

      return slash == 0 || slash == std::string_view::npos ? std::string_view{"/"} : path.substr(0, slash);
    }

    constexpr std::string_view nameOf(std::string_view path) {
      path = trimmed(path);
      return path.substr(path.find_last_of('/') + 1);
    }

    ds::Option<struct stat> statOf(const Path& path) noexcept {
      struct stat status{};
      [[tbc::unsafe("path holds a NUL-terminated text, and lstat writes one stat into status")]] const auto listed = ::lstat(path.data(), &status);

      if (listed != 0) {
        return ds::none;
      }

      return status;
    }

    constexpr FileOutcome outcomeOf(int error) noexcept {
      if (error == ENOENT) {
        return FileOutcome::missing;
      }

      return error == EACCES || error == EPERM ? FileOutcome::refused : FileOutcome::failed;
    }

    // Removes what a copy that failed left behind: only what this runtime just wrote.
    [[tbc::unchecked("name is a NUL-terminated text")]] void removeCopy(int directory, const char* name, std::size_t depth) noexcept { // NOLINT(misc-no-recursion): a copy is copy_depth directories deep at most
      [[tbc::unsafe("removeCopy's precondition: name is NUL-terminated")]] const auto unlinked = ::unlinkat(directory, name, 0);

      if (unlinked == 0 || depth == copy_depth) {
        return;
      }

      [[tbc::unsafe("removeCopy's precondition: name is NUL-terminated; openat passes no mode without O_CREAT")]]
      FileDescriptor child{::openat(directory, name, combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
      if (!child) {
        return;
      }

      try {
        DirectoryStream stream{std::move(child)};

        while (const auto* entry = stream.next()) {
          [[tbc::unsafe("an entry's d_name is NUL-terminated")]] {
            removeCopy(stream.descriptor(), std::data(entry->d_name), depth + 1);
          }
        }
      } catch (const SystemError&) { // NOLINT(bugprone-empty-catch): what could not be listed stays, and the directory with it
      }

      [[tbc::unsafe("removeCopy's precondition: name is NUL-terminated")]] {
        ::unlinkat(directory, name, AT_REMOVEDIR);
      }
    }

    // What a copy carries down the directory it copies.
    struct Copy {
      std::span<Byte> buffer;
      const std::atomic<bool>& cancelled;
    };

    // One entry to copy: `name` of the directory `source`, as `made` of the directory `target`.
    struct EntryCopy {
      int source;
      const char* name;
      int target;
      const char* made;
    };

    [[tbc::unchecked("entry's name and made are NUL-terminated texts")]] int copyEntry(const EntryCopy& entry, std::size_t depth, const Copy& copy) noexcept;

    [[tbc::unchecked("entry's name and made are NUL-terminated texts")]] int copyLink(const EntryCopy& entry) noexcept {
      ds::Array<char, PATH_MAX> destination{};
      [[tbc::unsafe("copyLink's precondition: name is NUL-terminated; readlinkat writes at most destination.size() - 1 bytes into destination")]] const auto length = ::readlinkat(entry.source, entry.name, destination.viewMut().data(), destination.size() - 1);
      if (length < 0) {
        return sys::lastError();
      }

      // The last byte of destination, which readlinkat does not write, stays the NUL it was made with.
      [[tbc::unsafe("destination ends with a NUL, and copyLink's precondition: made is NUL-terminated")]] const auto linked = ::symlinkat(destination.data(), entry.target, entry.made);

      return linked != 0 ? sys::lastError() : 0;
    }

    constexpr mode_t permissionsOf(const struct stat& status) noexcept {
      return static_cast<mode_t>(status.st_mode & permission_bits);
    }

    [[tbc::unchecked("entry's name and made are NUL-terminated texts")]] int copyFile(const EntryCopy& entry, const struct stat& status, const Copy& copy) noexcept {
      [[tbc::unsafe("copyFile's precondition: name is NUL-terminated; openat passes no mode without O_CREAT")]]
      const FileDescriptor input{::openat(entry.source, entry.name, combineFlags(O_RDONLY, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
      [[tbc::unsafe("copyFile's precondition: made is NUL-terminated; openat is passed the mode O_CREAT reads")]]
      const FileDescriptor output{::openat(entry.target, entry.made, combineFlags(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), permissionsOf(status))}; // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
      if (!input || !output) {
        return sys::lastError();
      }

      for (;;) {
        if (copy.cancelled.load(std::memory_order_relaxed)) {
          return ECANCELED;
        }

        [[tbc::unsafe("read writes at most copy.buffer.size() bytes into copy.buffer")]] const auto read = ::read(input.get(), copy.buffer.data(), copy.buffer.size());
        if (read < 0 && sys::lastError() == EINTR) {
          continue;
        }

        if (read <= 0) {
          return read < 0 ? sys::lastError() : 0;
        }

        if (const int failure = writeDescriptor(output.get(), copy.buffer.first(static_cast<std::size_t>(read))); failure != 0) {
          return failure;
        }
      }
    }

    [[tbc::unchecked("entry's name and made are NUL-terminated texts")]] int copyDirectory(const EntryCopy& entry, const struct stat& status, std::size_t depth, const Copy& copy) noexcept { // NOLINT(misc-no-recursion): a copy is copy_depth directories deep at most
      if (depth == copy_depth) {
        return ELOOP;
      }

      // Writable while it is filled, whatever the source's own permissions.
      [[tbc::unsafe("copyDirectory's precondition: made is NUL-terminated")]] const auto made = ::mkdirat(entry.target, entry.made, permissionsOf(status) | private_directory);

      if (made != 0) {
        return sys::lastError();
      }

      [[tbc::unsafe("copyDirectory's precondition: name is NUL-terminated; openat passes no mode without O_CREAT")]]
      FileDescriptor from{::openat(entry.source, entry.name, combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
      [[tbc::unsafe("copyDirectory's precondition: made is NUL-terminated; openat passes no mode without O_CREAT")]]
      const FileDescriptor into{::openat(entry.target, entry.made, combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
      if (!from || !into) {
        return sys::lastError();
      }

      try {
        DirectoryStream stream{std::move(from)};

        while (const auto* listed = stream.next()) {
          const auto* const child = std::data(listed->d_name);
          [[tbc::unsafe("child is the entry's NUL-terminated d_name")]] const int failure = copyEntry({.source = stream.descriptor(), .name = child, .target = into.get(), .made = child}, depth + 1, copy);
          if (failure != 0) {
            return failure;
          }
        }
      } catch (const SystemError&) {
        return EIO;
      }

      return 0;
    }

    // Copies the file, link or directory of `entry`, where nothing has the name it makes. Returns
    // 0, or the error that stopped it; what it wrote by then stays for the caller to remove.
    [[tbc::unsafe("copyEntry's precondition, the one of the copies it calls: entry's name and made are NUL-terminated; fstatat writes one stat into status")]] int copyEntry(const EntryCopy& entry, std::size_t depth, const Copy& copy) noexcept { // NOLINT(misc-no-recursion): a copy is copy_depth directories deep at most
      struct stat status{};
      if (::fstatat(entry.source, entry.name, &status, AT_SYMLINK_NOFOLLOW) != 0) {
        return sys::lastError();
      }

      switch (kindOf(status.st_mode)) {
      case FileKind::link:
        return copyLink(entry);
      case FileKind::file:
        return copyFile(entry, status, copy);
      case FileKind::directory:
        return copyDirectory(entry, status, depth, copy);
      case FileKind::other:
        // A socket, a pipe or a device is not copied.
        return 0;
      }

      return 0;
    }

    // Copies `source` to `target`, which does not exist; nothing stays of a copy that failed.
    int copyPath(ConcurrentMemory& memory, const Path& source, const Path& target, const std::atomic<bool>& cancelled) {
      const Path source_parent{memory, parentOf(source.view())};
      const Path target_parent{memory, parentOf(target.view())};
      const Path source_name{memory, nameOf(source.view())};
      const Path target_name{memory, nameOf(target.view())};
      [[tbc::unsafe("source_parent holds a NUL-terminated text, and open passes no mode without O_CREAT")]]
      const FileDescriptor from{::open(source_parent.data(), combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      [[tbc::unsafe("target_parent holds a NUL-terminated text, and open passes no mode without O_CREAT")]]
      const FileDescriptor into{::open(target_parent.data(), combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      if (!from || !into) {
        return sys::lastError();
      }

      ds::Vec<Byte, ConcurrentMemory> buffer{memory};

      buffer.resize(copy_bytes);

      [[tbc::unsafe("source_name and target_name hold NUL-terminated texts")]] const int failure = copyEntry({.source = from.get(), .name = source_name.data(), .target = into.get(), .made = target_name.data()}, 0, {.buffer = buffer.viewMut(), .cancelled = cancelled});
      if (failure != 0 && failure != EEXIST) {
        [[tbc::unsafe("target_name holds a NUL-terminated text")]] {
          removeCopy(into.get(), target_name.data(), 0);
        }
      }

      return failure;
    }

    // Creates `path` and the directories above it that are missing, for this account alone.
    bool createDirectories(Path& path) noexcept {
      for (std::size_t slash = path.view().find('/', 1);; slash = path.view().find('/', slash + 1)) {
        const bool last = slash == std::string_view::npos;

        if (!last) {
          path.atMut(slash) = '\0';
        }

        // The NUL written at the slash ends the text there, within path's bytes.
        [[tbc::unsafe("path holds a NUL-terminated text")]] const bool made = ::mkdir(path.data(), private_directory) == 0 || sys::lastError() == EEXIST;

        if (!last) {
          path.atMut(slash) = '/';
        }

        if (!made || last) {
          return made;
        }
      }
    }

    // Where this account's trash keeps files: the one of its home, or the one of the volume
    // `top` is the root of, as macOS and the XDG trash specification place them.
    tbc::val_a<Path> trashFiles(tbc::mut_a<ConcurrentMemory> memory, std::string_view top) {
#ifdef __APPLE__
      Path directory{memory};

      if (top.empty()) {
        directory.assign(accountHome());
        directory.append("/.Trash");
      } else {
        ds::formatTo(directory, "{}/.Trashes/{}", top == "/" ? std::string_view{} : top, ::getuid());
      }

      return directory;
#else
      if (top.empty()) {
        [[tbc::unsafe("the name is a string literal")]] const auto data = process_environment.lookup("XDG_DATA_HOME");

        if (data.starts_with('/')) {
          Path directory{memory, data};

          directory.append("/Trash/files");
          return directory;
        }

        Path directory{memory};

        directory.assign(accountHome());
        directory.append("/.local/share/Trash/files");
        return directory;
      }

      Path directory{memory};

      ds::formatTo(directory, "{}/.Trash-{}/files", top == "/" ? std::string_view{} : top, ::getuid());
      return directory;
#endif
    }

    // The root of the volume `path` is on: the highest directory above it on the same device.
    tbc::val_a<Path> volumeOf(tbc::mut_a<ConcurrentMemory> memory, std::string_view path, dev_t device) {
      Path top{memory, parentOf(path)};

      while (top.view() != "/") {
        const Path above{memory, parentOf(top.view())};
        struct stat status{};
        [[tbc::unsafe("above holds a NUL-terminated text, and lstat writes one stat into status")]] const auto listed = ::lstat(above.data(), &status);

        if (listed != 0 || status.st_dev != device) {
          break;
        }

        top.assign(above.view());
      }

      return top;
    }

#ifndef __APPLE__
    // Where the XDG trash keeps what it knows of a file it holds at `kept`.
    tbc::val_a<Path> trashInfo(tbc::mut_a<ConcurrentMemory> memory, std::string_view kept) {
      constexpr std::string_view files = "/files/";
      Path info{memory};
      const auto at = kept.rfind(files);

      if (at != std::string_view::npos) {
        ds::formatTo(info, "{}/info/{}.trashinfo", kept.substr(0, at), kept.substr(at + files.size()));
      }

      return info;
    }

    // Records where `kept` came from, as the XDG trash specification asks: its path with the
    // bytes outside a URL's escaped, and when it was deleted.
    void writeTrashInfo(ConcurrentMemory& memory, std::string_view kept, std::string_view original) {
      constexpr std::string_view digits = "0123456789ABCDEF";
      constexpr unsigned nibble = 4;
      constexpr unsigned nibble_mask = 0xf;
      Path info = trashInfo(memory, kept);
      if (info.empty()) {
        return;
      }

      Path parent{memory, parentOf(info.view())};
      Path text{memory, "[Trash Info]\nPath="};

      for (const char character : original) {
        const auto byte = static_cast<unsigned char>(character);
        const bool plain = (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') || (byte >= '0' && byte <= '9') || std::string_view{"/-_.~"}.contains(character);

        if (plain) {
          text.push(character);
        } else {
          text.push('%');
          text.push(digits[byte >> nibble]);
          text.push(digits[byte & nibble_mask]);
        }
      }

      const auto now = std::chrono::floor<std::chrono::seconds>(std::chrono::system_clock::now());
      const std::time_t seconds = std::chrono::system_clock::to_time_t(now);
      std::tm local{};

      ::localtime_r(&seconds, &local);
      ds::formatTo(text, "\nDeletionDate={:04}-{:02}-{:02}T{:02}:{:02}:{:02}\n", local.tm_year + 1900, local.tm_mon + 1, local.tm_mday, local.tm_hour, local.tm_min, local.tm_sec); // NOLINT(cppcoreguidelines-avoid-magic-numbers,readability-magic-numbers): tm counts years from 1900 and months from zero

      if (!createDirectories(parent)) {
        return;
      }

      const FileDescriptor file{::open(info.data(), combineFlags(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), new_file)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      if (file) {
        static_cast<void>(::write(file.get(), text.data(), text.size()));
      }
    }
#endif

  }

  void besideName(ds::String<ConcurrentMemory>& candidate, std::string_view path, unsigned attempt) {
    path = trimmed(path);

    const auto name = nameOf(path);
    const auto dot = name.find_last_of('.');
    // A name that only starts with a dot has no extension.
    const auto stem = dot == std::string_view::npos || dot == 0 ? name.size() : dot;

    candidate.clear();
    ds::formatTo(candidate, "{}{}-{}{}", path.substr(0, path.size() - name.size()), name.substr(0, stem), attempt, name.substr(stem));
  }

  namespace {

    // Moves `source` to `kept`, or copies it there, under another name beside it while the name
    // is taken: `kept` ends as the name it took. Returns 0, or the error that stopped it.
    int intoTrash(ConcurrentMemory& memory, const Path& source, Path& kept, bool copy) {
      const Path wanted{memory, kept.view()};
      const std::atomic<bool> never{false};

      for (unsigned attempt = 0; attempt <= FileChanger::beside_attempts; ++attempt) {
        if (attempt != 0) {
          besideName(kept, wanted.view(), attempt);
        }

        int failure = 0;

        if (copy) {
          failure = copyPath(memory, source, kept, never);
        } else {
          [[tbc::unsafe("source and kept are Paths, ds::Strings whose bytes a NUL follows")]] const auto renamed = renameAt(AT_FDCWD, source.data(), AT_FDCWD, kept.data(), RenameMode::create_only);
          if (renamed != 0) {
            failure = sys::lastError();
          }
        }

        // A name that is taken is the one failure another name mends.
        if (failure != EEXIST && failure != ENOTEMPTY) {
          return failure;
        }
      }

      return EEXIST;
    }

  }

  FileChanger::FileChanger(ConcurrentMemory& memory)
      : memory_(memory),
        arriving_(memory),
        journal_(memory),
        output_(memory) {}

  void FileChanger::remember(Step step, std::string_view first, std::string_view second, std::uint64_t inode) {
    journal_.push({.step = step, .first = Path{memory_, first}, .second = Path{memory_, second}, .inode = inode});
  }

  ds::Option<FileChanger::Path> FileChanger::trash(std::string_view path, bool copy) const {
    const Path source{memory_, path};
    const auto status = statOf(source);
    if (!status || accountHome().empty()) {
      return ds::none;
    }

    // The trash of the home first; a file of another volume goes to that volume's.
    Path top{memory_};

    for (int volume = 0; volume < 2; ++volume) {
      Path files = trashFiles(memory_, top.view());
      if (!createDirectories(files)) {
        return ds::none;
      }

      Path kept{memory_};

      ds::formatTo(kept, "{}/{}", files.view(), nameOf(path));

      const int failure = intoTrash(memory_, source, kept, copy);
      if (failure == 0) {
#ifndef __APPLE__
        writeTrashInfo(memory_, kept.view(), path);
#endif
        return kept;
      }

      if (failure != EXDEV) {
        return ds::none;
      }

      top = volumeOf(memory_, path, status->st_dev);
    }

    return ds::none;
  }

  bool FileChanger::clear(Path& target, bool overwrite, bool& renamed) {
    if (overwrite) {
      const auto kept = trash(target.view(), false);
      if (!kept) {
        return false;
      }

      remember(Step::trashed, target.view(), kept->view(), 0);
      return true;
    }

    const Path wanted{memory_, target.view()};

    for (unsigned attempt = 1; attempt <= beside_attempts; ++attempt) {
      besideName(target, wanted.view(), attempt);
      if (!statOf(target)) {
        renamed = true;
        return true;
      }
    }

    return false;
  }

  int FileChanger::git(std::string_view directory, std::span<const std::string_view> arguments, const std::atomic<bool>& cancelled) {
    constexpr std::size_t maximum_words = 8;
    ds::Array<char, PATH_MAX> found{};
    // Kept: what looks a program up may read the environment again.
    [[tbc::unsafe("the name is a string literal")]] const Path path{memory_, process_environment.lookup("PATH")};

    output_.clear();
    if (arguments.size() >= maximum_words || path.empty() || !findExecutable({.path = path.view(), .program = "git"}, found.viewMut())) {
      return -1;
    }

    ds::Array<std::string_view, maximum_words> words{};

    words.atMut(0) = found.data();
    std::ranges::copy(arguments, words.viewMut().subspan(1).begin());

    try {
      Command command{memory_, Launch{.cwd = directory, .arguments = words.view().first(arguments.size() + 1)}, CommandPurpose::administration};
      CommandOutput<ConcurrentMemory> output{memory_, git_output_bytes, &cancelled};
      const int status = output.run(command, Clock::now() + git_time);

      output_.assign(output.text());
      return status;
    } catch (const SystemError&) {
      return -1;
    } catch (const RequestError&) {
      return -1;
    }
  }

  FileChanger::Applied FileChanger::create(const FileOperation& operation, bool overwrite) {
    Applied applied{.path = Path{memory_, trimmed(operation.target)}};
    bool renamed = false;
    if (!acceptable(operation.target) || (statOf(applied.path) && !clear(applied.path, overwrite, renamed))) {
      applied.outcome = FileOutcome::refused;
      return applied;
    }

    bool made = false;

    if (operation.kind == FileOperationKind::create_directory) {
      [[tbc::unsafe("applied.path holds a NUL-terminated text")]] {
        made = ::mkdir(applied.path.data(), permission_bits) == 0;
      }
    } else if (operation.kind == FileOperationKind::link) {
      // What the link says is written as it is: no path of this machine is read for it.
      const Path said{memory_, operation.source};

      [[tbc::unsafe("said and applied.path hold NUL-terminated texts")]] {
        made = !said.empty() && !operation.source.contains('\0') && ::symlinkat(said.data(), AT_FDCWD, applied.path.data()) == 0;
      }
    } else {
      [[tbc::unsafe("applied.path holds a NUL-terminated text, and open is passed the mode O_CREAT reads")]]
      const FileDescriptor file{::open(applied.path.data(), combineFlags(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), new_file)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic

      made = static_cast<bool>(file);
    }

    if (!made) {
      applied.outcome = outcomeOf(sys::lastError());
      return applied;
    }

    const auto status = statOf(applied.path);

    remember(Step::created, applied.path.view(), {}, status ? static_cast<std::uint64_t>(status->st_ino) : 0);
    applied.outcome = renamed ? FileOutcome::renamed : FileOutcome::done;
    return applied;
  }

  FileChanger::Applied FileChanger::transfer(const FileOperation& operation, bool overwrite) {
    const Path source{memory_, trimmed(operation.source)};
    Applied applied{.path = Path{memory_, trimmed(operation.target)}};
    const auto status = acceptable(operation.source) ? statOf(source) : ds::none;

    if (!status) {
      applied.outcome = acceptable(operation.source) ? FileOutcome::missing : FileOutcome::refused;
      return applied;
    }

    if (!names(*status, operation.identity)) {
      applied.outcome = FileOutcome::stale;
      return applied;
    }

    // A directory does not go inside itself.
    const bool inside = applied.path.view().starts_with(source.view()) && applied.path.view().substr(source.size()).starts_with('/');
    if (!acceptable(operation.target) || inside) {
      applied.outcome = FileOutcome::refused;
      return applied;
    }

    if (applied.path.view() == source.view()) {
      applied.outcome = FileOutcome::done;
      return applied;
    }

    bool renamed = false;
    if (statOf(applied.path) && !clear(applied.path, overwrite, renamed)) {
      applied.outcome = FileOutcome::refused;
      return applied;
    }

    const std::atomic<bool> never{false};
    int failure = 0;
    bool copied = operation.kind == FileOperationKind::copy;

    [[tbc::unsafe("source and applied.path are Paths, ds::Strings whose bytes a NUL follows")]] const bool moved = copied || renameAt(AT_FDCWD, source.data(), AT_FDCWD, applied.path.data(), RenameMode::create_only) == 0;
    if (!moved) {
      failure = sys::lastError();
      // Another volume takes a copy, and the source goes to the trash once the copy is whole.
      copied = failure == EXDEV;
    }

    if (copied) {
      failure = copyPath(memory_, source, applied.path, never);
    }

    if (failure != 0) {
      applied.outcome = outcomeOf(failure);
      return applied;
    }

    if (!copied) {
      remember(Step::moved, source.view(), applied.path.view(), static_cast<std::uint64_t>(status->st_ino));
    } else {
      const auto made = statOf(applied.path);

      remember(Step::created, applied.path.view(), {}, made ? static_cast<std::uint64_t>(made->st_ino) : 0);
      if (operation.kind == FileOperationKind::move) {
        if (const auto kept = trash(source.view(), false)) {
          remember(Step::trashed, source.view(), kept->view(), 0);
        }
      }
    }

    applied.outcome = renamed ? FileOutcome::renamed : FileOutcome::done;
    return applied;
  }

  FileChanger::Applied FileChanger::discard(const FileOperation& operation, const std::atomic<bool>& cancelled) {
    Applied applied{.path = Path{memory_, trimmed(operation.source)}};
    const auto status = acceptable(operation.source) ? statOf(applied.path) : ds::none;

    if (!status) {
      applied.outcome = acceptable(operation.source) ? FileOutcome::missing : FileOutcome::refused;
      return applied;
    }

    if (!names(*status, operation.identity)) {
      applied.outcome = FileOutcome::stale;
      return applied;
    }

    // What git is about to discard is kept in the trash first.
    const auto kept = trash(applied.path.view(), true);
    if (!kept) {
      applied.outcome = FileOutcome::refused;
      return applied;
    }

    const ds::Array<std::string_view, 3> arguments{"checkout", "--", nameOf(applied.path.view())};
    if (git(parentOf(applied.path.view()), arguments.view(), cancelled) != 0) {
      applied.outcome = FileOutcome::failed;
      return applied;
    }

    remember(Step::restored, applied.path.view(), kept->view(), 0);
    applied.outcome = FileOutcome::done;
    return applied;
  }

  FileChanger::Applied FileChanger::index(const FileOperation& operation, const std::atomic<bool>& cancelled) {
    Applied applied{.path = Path{memory_, trimmed(operation.source)}};

    if (!acceptable(operation.source)) {
      applied.outcome = FileOutcome::refused;
      return applied;
    }

    const auto name = nameOf(applied.path.view());
    const ds::Array<std::string_view, 3> add{"add", "--", name};
    const ds::Array<std::string_view, 4> reset{"reset", "-q", "--", name};
    const std::span<const std::string_view> arguments = operation.kind == FileOperationKind::stage ? std::span<const std::string_view>{add.view()} : std::span<const std::string_view>{reset.view()};

    applied.outcome = git(parentOf(applied.path.view()), arguments, cancelled) == 0 ? FileOutcome::done : FileOutcome::failed;
    return applied;
  }

  FileChanger::Applied FileChanger::apply(const FileOperation& operation, bool overwrite, const std::atomic<bool>& cancelled) {
    if (cancelled.load(std::memory_order_relaxed)) {
      // A link's source is what it says, and no path: its result is of its target.
      const bool made = operation.source.empty() || operation.kind == FileOperationKind::link;

      return {.outcome = FileOutcome::failed, .path = Path{memory_, made ? operation.target : operation.source}};
    }

    switch (operation.kind) {
    case FileOperationKind::create_file:
    case FileOperationKind::create_directory:
    case FileOperationKind::link:
      return create(operation, overwrite);
    case FileOperationKind::move:
    case FileOperationKind::copy:
      return transfer(operation, overwrite);
    case FileOperationKind::restore:
      return discard(operation, cancelled);
    case FileOperationKind::stage:
    case FileOperationKind::unstage:
      return index(operation, cancelled);
    case FileOperationKind::trash:
      break;
    }

    Applied applied{.path = Path{memory_, trimmed(operation.source)}};
    const auto status = acceptable(operation.source) ? statOf(applied.path) : ds::none;

    if (!status) {
      applied.outcome = acceptable(operation.source) ? FileOutcome::missing : FileOutcome::refused;
      return applied;
    }

    if (!names(*status, operation.identity)) {
      applied.outcome = FileOutcome::stale;
      return applied;
    }

    const auto kept = trash(applied.path.view(), false);
    if (!kept) {
      applied.outcome = FileOutcome::refused;
      return applied;
    }

    remember(Step::trashed, applied.path.view(), kept->view(), 0);
    applied.outcome = FileOutcome::done;
    return applied;
  }

  void FileChanger::change(const ChangeFiles& request, const std::atomic<bool>& cancelled, EncodedReply<ConcurrentMemory>& reply) {
    if (!request.joins) {
      journal_.clear();
    }

    // Every operation first, then the results: a result views its path, which stays where it is
    // once nothing more is kept.
    ds::Vec<Applied, ConcurrentMemory> applied{memory_};
    ds::Array<FileResult, FileLimits::maximum_results> results{};

    applied.reserve(request.operations.size());
    for (const auto& operation : request.operations) {
      // The directories above one it makes, where the request asks for them: they stay when the
      // change is taken back, as the ones a file written with them had made do.
      if (request.parents && operation.kind == FileOperationKind::create_directory && acceptable(operation.target)) {
        Path parent{memory_, parentOf(trimmed(operation.target))};

        static_cast<void>(createDirectories(parent));
      }

      applied.push(apply(operation, request.overwrite, cancelled));
    }

    for (std::size_t index = 0; index < applied.size(); ++index) {
      results.atMut(index) = {.outcome = applied[index].outcome, .path = applied[index].path.view()};
    }

    reply.send(FilesChanged{.request_id = request.request_id, .undoable = !journal_.empty(), .results = results.view().first(applied.size())});
  }

  FileOutcome FileChanger::revert(const Record& record) const {
    const auto first = statOf(record.first);
    const auto second = record.second.empty() ? ds::none : statOf(record.second);

    switch (record.step) {
    case Step::created:
      if (!first) {
        return FileOutcome::missing;
      }

      if (static_cast<std::uint64_t>(first->st_ino) != record.inode) {
        return FileOutcome::stale;
      }

      return trash(record.first.view(), false) ? FileOutcome::done : FileOutcome::refused;
    case Step::moved:
      if (!second) {
        return FileOutcome::missing;
      }

      if (static_cast<std::uint64_t>(second->st_ino) != record.inode) {
        return FileOutcome::stale;
      }

      [[tbc::unsafe("record's names are Paths, ds::Strings whose bytes a NUL follows")]] {
        return renameAt(AT_FDCWD, record.second.data(), AT_FDCWD, record.first.data(), RenameMode::create_only) == 0 ? FileOutcome::done : FileOutcome::refused;
      }

    case Step::trashed:
    case Step::restored:
      break;
    }

    if (!second) {
      return FileOutcome::missing;
    }

    // What git restored gives way to what it discarded; a trashed file returns only to a free name.
    const auto mode = record.step == Step::restored ? RenameMode::replace : RenameMode::create_only;
    [[tbc::unsafe("record's names are Paths, ds::Strings whose bytes a NUL follows")]] const auto returned = renameAt(AT_FDCWD, record.second.data(), AT_FDCWD, record.first.data(), mode);
    if (returned != 0) {
      return FileOutcome::refused;
    }

#ifndef __APPLE__
    const Path info = trashInfo(memory_, record.second.view());

    if (!info.empty()) {
      ::unlink(info.data());
    }
#endif

    return FileOutcome::done;
  }

  void FileChanger::undo(const UndoFileChanges& request, EncodedReply<ConcurrentMemory>& reply) {
    ds::Array<FileResult, FileLimits::maximum_results> results{};
    const auto count = std::min<std::size_t>(journal_.size(), results.size());

    for (std::size_t index = 0; index < count; ++index) {
      const auto& record = journal_[journal_.size() - 1 - index];

      results.atMut(index) = {.outcome = revert(record), .path = record.first.view()};
    }

    reply.send(FilesChanged{.request_id = request.request_id, .undoable = false, .results = results.view().first(count)});
    journal_.clear();
  }

  namespace {

    // How long a file may wait for its next chunk before it is taken for abandoned, and how
    // many arrive at once.
    constexpr std::chrono::minutes arriving_idle{15};
    constexpr std::size_t arriving_limit = 64;

    // Whether `partial` is a name this runtime gives a file arriving at `target`: beside it, and
    // made as `partialFor` makes them.
    constexpr bool partialOf(std::string_view partial, std::string_view target) {
      return acceptable(partial) && parentOf(partial) == parentOf(target) && arriving(nameOf(partial)) && nameOf(partial).size() > arriving_prefix.size();
    }

    // A name for the partial of `target` that nothing has: random, so two transfers to one
    // directory do not meet.
    void partialFor(Path& partial, std::string_view target) {
      constexpr std::size_t nonce_bytes = 8;
      ds::Array<Byte, nonce_bytes> nonce{};

      randomBytes(std::as_writable_bytes(nonce.viewMut()));
      partial.assign(parentOf(target));
      if (!partial.view().ends_with('/')) {
        partial.append("/");
      }

      partial.append(arriving_prefix);
      for (const auto byte : nonce) {
        ds::formatTo(partial, "{:02x}", byte);
      }
    }

  }

  void FileChanger::write(const WriteFile& request, EncodedReply<ConcurrentMemory>& reply) {
    if (!acceptable(request.target) || nameOf(request.target).size() > FileLimits::name_bytes) {
      throw RequestError{FailureCode::invalid_request, "A file arrives at a plain absolute path"};
    }

    Path partial{memory_, request.partial};
    FileDescriptor file;

    if (request.partial.empty()) {
      if (request.offset != 0) {
        throw RequestError{FailureCode::invalid_request, "The first bytes of a file go at its start"};
      }

      static_cast<void>(abandon(arriving_idle));
      if (arriving_.size() == arriving_limit) {
        throw RequestError{FailureCode::invalid_request, "Too many files arrive at once"};
      }

      if (Path parent{memory_, parentOf(request.target)}; request.parents && !createDirectories(parent)) {
        throw RequestError{FailureCode::invalid_request, "The directory the file goes in could not be made"};
      }

      partialFor(partial, request.target);
      // Exclusive: what exists is never written over, and a link there is not followed.
      [[tbc::unsafe("partial holds a NUL-terminated text, and open is passed the mode O_CREAT reads")]] {
        file = FileDescriptor{::open(partial.data(), combineFlags(O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW, O_CLOEXEC), new_file)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      }
    } else if (partialOf(request.partial, request.target)) {
      [[tbc::unsafe("partial holds a NUL-terminated text, and open passes no mode without O_CREAT")]] {
        file = FileDescriptor{::open(partial.data(), combineFlags(O_WRONLY, O_APPEND, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      }
    } else {
      throw RequestError{FailureCode::invalid_request, "That is no file arriving at this target"};
    }

    struct stat status{};
    [[tbc::unsafe("fstat writes one stat into status")]] const bool regular = file && ::fstat(file.get(), &status) == 0 && S_ISREG(status.st_mode);
    if (!regular) {
      throw RequestError{FailureCode::invalid_request, "The directory does not take the file that arrives"};
    }

    // A chunk that came twice, or out of turn, would leave a file that is not the one sent.
    if (std::cmp_not_equal(status.st_size, request.offset)) {
      throw RequestError{FailureCode::invalid_request, "The bytes do not go where the file that arrives ends"};
    }

    if (const int failure = writeDescriptor(file.get(), request.bytes); failure != 0) {
      throw RequestError{FailureCode::invalid_request, "The file that arrives could not be written"};
    }

    // The file is known as arriving until it ends, with when it last did.
    bool known = false;

    for (auto& waited : arriving_.viewMut()) {
      if (waited.partial.view() == partial.view()) {
        waited.touched = Clock::now();
        known = true;
      }
    }

    if (!known && arriving_.size() < arriving_limit) {
      arriving_.push({.partial = Path{memory_, partial.view()}, .touched = Clock::now()});
    }

    reply.send(FileWritten{.request_id = request.request_id, .partial = partial.view(), .size = request.offset + request.bytes.size()});
  }

  std::size_t FileChanger::abandon(std::chrono::milliseconds idle) {
    const auto now = Clock::now();
    const auto before = arriving_.size();

    arriving_.retain([&](const Arriving& file) {
      if (now - file.touched < idle) {
        return true;
      }

      [[tbc::unsafe("file.partial holds a NUL-terminated text")]] {
        ::unlink(file.partial.data());
      }

      return false;
    });

    return before - arriving_.size();
  }

  void FileChanger::end(const EndFileWrite& request, EncodedReply<ConcurrentMemory>& reply) {
    if (!acceptable(request.target) || !partialOf(request.partial, request.target)) {
      throw RequestError{FailureCode::invalid_request, "That is no file arriving at this target"};
    }

    const Path partial{memory_, request.partial};

    arriving_.retain([&](const Arriving& file) {
      return file.partial.view() != request.partial;
    });

    if (!request.keep) {
      // What a transfer that stopped left behind: only what this runtime wrote under that name.
      [[tbc::unsafe("partial holds a NUL-terminated text")]] {
        ::unlink(partial.data());
      }

      reply.send(FileWriteEnded{.request_id = request.request_id, .outcome = FileOutcome::done});
      return;
    }

    Path target{memory_, request.target};
    bool renamed = false;

    if (!statOf(partial)) {
      reply.send(FileWriteEnded{.request_id = request.request_id, .outcome = FileOutcome::missing});
      return;
    }

    // An arrival is a change of its own unless it joins the one before it.
    if (!request.joins) {
      journal_.clear();
    }

    if (statOf(target) && !clear(target, request.overwrite, renamed)) {
      reply.send(FileWriteEnded{.request_id = request.request_id, .outcome = FileOutcome::refused});
      return;
    }

    [[tbc::unsafe("partial and target are Paths, ds::Strings whose bytes a NUL follows")]] const auto published = renameAt(AT_FDCWD, partial.data(), AT_FDCWD, target.data(), RenameMode::create_only);
    if (published != 0) {
      reply.send(FileWriteEnded{.request_id = request.request_id, .outcome = outcomeOf(sys::lastError())});
      return;
    }

    const auto made = statOf(target);

    remember(Step::created, target.view(), {}, made ? static_cast<std::uint64_t>(made->st_ino) : 0);
    reply.send(FileWriteEnded{.request_id = request.request_id, .outcome = renamed ? FileOutcome::renamed : FileOutcome::done, .path = target.view()});
  }

  void FileChanger::commit(const CommitChanges& request, const std::atomic<bool>& cancelled, EncodedReply<ConcurrentMemory>& reply) {
    if (!request.path.starts_with('/')) {
      throw RequestError{FailureCode::invalid_request, "A commit needs an absolute directory"};
    }

    const ds::Array<std::string_view, 3> commit{"commit", "-m", request.message};
    if (git(request.path, commit.view(), cancelled) != 0) {
      throw RequestError{FailureCode::invalid_request, "git did not commit: nothing is staged, or a hook refused it"};
    }

    const ds::Array<std::string_view, 3> last{"log", "-1", "--format=%h%x09%s"};
    std::string_view name;
    std::string_view subject;

    if (git(request.path, last.view(), cancelled) == 0) {
      auto line = output_.view();

      line = line.substr(0, line.find('\n'));

      const auto tab = line.find('\t');
      // No tab is past any commit's name too.
      if (tab <= FileLimits::commit_bytes) {
        name = line.substr(0, tab);
        subject = line.substr(tab + 1, FileLimits::subject_bytes);
      }
    }

    reply.send(ChangesCommitted{.request_id = request.request_id, .commit = name, .subject = subject});
  }

}
