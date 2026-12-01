module telar.plugins;

import telar.tbc;
import std;
import telar.sys.posix;
import telar.base.text.utf8;
import telar.platform.error;
import telar.platform.primitives;
import telar.base.ds;

namespace telar::runtime::plugins {
  namespace {

    void hashLength(PackageHashing hashing, std::uint64_t length) {
      if (hashing.update == nullptr) {
        throw std::invalid_argument{"Plugin package hashing has no functions"};
      }

      constexpr auto byte_bits = static_cast<unsigned>(std::numeric_limits<std::uint8_t>::digits);
      ds::Array<char, sizeof(length)> encoded{};

      for (std::size_t index = 0; index < encoded.size(); ++index) {
        encoded.atMut(index) = static_cast<char>(length & std::numeric_limits<std::uint8_t>::max());
        length >>= byte_bits;
      }

      hashing.update(hashing.hash, {encoded.data(), encoded.size()});
    }

    template <Allocator Memory>
    PackageDigest digest(Memory& memory, int directory, PackageHashing hashing) {
      if (hashing.update == nullptr || hashing.finish == nullptr) {
        throw std::invalid_argument{"Plugin package hashing has no functions"};
      }

      using namespace std::string_view_literals;
      // The terminating NUL is part of the hashed domain.
      constexpr std::string_view domain = "telar-plugin-package-v1\0"sv;
      const PackageFiles files{memory, directory};

      hashing.update(hashing.hash, domain);
      std::size_t total = 0;

      for (const auto& entry : files.entries()) {
        if (entry.directory) {
          continue;
        }

        const auto file = openBeneath(directory, entry.path, {.flags = O_RDONLY});
        const auto bytes = readFileContents(memory, file.get(), PackageLimits::total_bytes - total - 1);

        total += bytes.size();
        hashLength(hashing, entry.path.size());
        hashing.update(hashing.hash, entry.path);
        hashLength(hashing, bytes.size());
        hashing.update(hashing.hash, bytes);
      }

      return hashing.finish(hashing.hash);
    }

    template <Allocator Memory>
    ds::String<Memory> required(ds::String<Memory> path) {
      if (path.empty()) {
        throw std::invalid_argument{"Home directory unavailable for plugins"};
      }

      return path;
    }

    unsigned hex(char byte) {
      constexpr unsigned letter_value = 10;

      if (byte >= '0' && byte <= '9') {
        return static_cast<unsigned>(byte - '0');
      }

      if (byte >= 'a' && byte <= 'f') {
        return static_cast<unsigned>(byte - 'a') + letter_value;
      }

      if (byte >= 'A' && byte <= 'F') {
        return static_cast<unsigned>(byte - 'A') + letter_value;
      }

      throw std::invalid_argument{"Invalid plugin digest"};
    }

  }

  // Capabilities

  void Capabilities::insert(Capability capability) {
    if (contains(capability)) {
      throw std::invalid_argument{"DuplicateCapability"};
    }

    bits_ |= bit(capability);
  }

  Capability Capabilities::parseName(std::string_view name) {
    for (std::size_t index = 0; index < capability_names.size(); ++index) {
      if (capability_names[index] == name) {
        return static_cast<Capability>(index);
      }
    }

    throw std::invalid_argument{"UnknownCapability"};
  }

  std::string_view Capabilities::name(Capability capability) noexcept {
    return capability_names[static_cast<std::size_t>(capability)];
  }

  template <Allocator Memory>
  Capabilities Capabilities::parse(Memory& memory, const JsonValue& value) {
    Capabilities result;
    ds::String<Memory> text{memory};

    value.eachElement([&](const JsonValue& element) {
      element.string(text);
      result.insert(parseName(text));
    });

    return result;
  }

  // Identity

  bool validEntrypoint(std::string_view path) noexcept {
    if (path.empty() || path.front() == '/') {
      return false;
    }

    for (;;) {
      const auto separator = path.find_first_of("/\\");
      const auto part = separator == std::string_view::npos ? path : std::string_view{path.data(), separator};
      if (part.empty() || part == "." || part == "..") {
        return false;
      }

      if (separator == std::string_view::npos) {
        return true;
      }

      path.remove_prefix(separator + 1);
    }
  }

  // Manifest

  template <Allocator Memory>
  struct Manifest::Wire {
    explicit Wire(Memory& memory)
        : id(memory),
          version(memory),
          entry(memory),
          url(memory),
          revision(memory),
          actions(memory),
          capabilities(memory) {}

    void read(Memory& memory, const JsonValue& root) {
      JsonFields fields{memory, root, field_names};

      api_version = number(fields.required("api_version"));
      fields.required("id").string(id);
      fields.required("version").string(version);
      fields.required("entry").string(entry);
      JsonFields origin{memory, fields.required("source"), source_names};

      origin.required("url").string(url);
      origin.required("revision").string(revision);
      for (auto [name, list] : {std::pair{"actions", std::ref(actions)}, std::pair{"capabilities", std::ref(capabilities)}}) {
        if (const auto& value = fields.optional(name)) {
          value->eachElement([&](const JsonValue& element) {
            element.string(list.get().emplace(memory));
          });
        }
      }
    }

    [[nodiscard]] Manifest validate() const {
      constexpr std::uint64_t manifest_api = 1;
      if (api_version != manifest_api) {
        throw std::invalid_argument{"IncompatibleManifestApi"};
      }

      if (!validIdentifier(id) || id.size() > PackageLimits::id_bytes) {
        throw std::invalid_argument{"InvalidPluginId"};
      }

      if (version.empty() || version.size() > PackageLimits::version_bytes) {
        throw std::invalid_argument{"InvalidVersion"};
      }

      if (!validEntrypoint(entry) || entry.size() > PackageLimits::entry_bytes) {
        throw std::invalid_argument{"InvalidEntrypoint"};
      }

      if (url.empty() || url.size() > PackageLimits::source_bytes) {
        throw std::invalid_argument{"InvalidSource"};
      }

      if (revision.empty() || revision.size() > PackageLimits::revision_bytes) {
        throw std::invalid_argument{"InvalidRevision"};
      }

      if (actions.size() > PackageLimits::actions) {
        throw std::invalid_argument{"TooManyActions"};
      }

      Manifest manifest;

      manifest.id.assign(id);
      manifest.version.assign(version);
      manifest.entry.assign(entry);
      manifest.source.assign(url);
      manifest.revision.assign(revision);
      for (const auto& name : actions) {
        if (!validIdentifier(name) || name.size() > PackageLimits::action_bytes) {
          throw std::invalid_argument{"InvalidActionName"};
        }

        for (const auto& previous : std::span{manifest.actions}.first(manifest.action_count)) {
          if (previous.view() == name) {
            throw std::invalid_argument{"DuplicateAction"};
          }
        }

        manifest.actions.atMut(manifest.action_count++).assign(name);
      }

      for (const auto& name : capabilities) {
        manifest.capabilities.insert(Capabilities::parseName(name));
      }

      return manifest;
    }

    // A JSON number as a typed read of a u16 takes it.
    static std::uint64_t number(const JsonValue& value) {
      const auto text = value.encoded();
      if (text.empty() || (text.front() != '-' && (text.front() < '0' || text.front() > '9'))) {
        throw std::invalid_argument{"UnexpectedToken"};
      }

      std::uint16_t result = 0;
      const auto* const end = std::to_address(text.end());
      const auto parsed = std::from_chars(text.data(), end, result);
      if (parsed.ec == std::errc::result_out_of_range) {
        throw std::invalid_argument{"Overflow"};
      }

      if (parsed.ec == std::errc::invalid_argument || parsed.ptr != end) {
        throw std::invalid_argument{"InvalidNumber"};
      }

      return result;
    }

    std::uint64_t api_version = 0;
    ds::String<Memory> id;
    ds::String<Memory> version;
    ds::String<Memory> entry;
    ds::String<Memory> url;
    ds::String<Memory> revision;
    ds::Vec<ds::String<Memory>, Memory> actions;
    ds::Vec<ds::String<Memory>, Memory> capabilities;
  };

  // std.json's scanner: input that stops inside a string or an open object or
  // array ran out; anything else malformed is a syntax error.
  const char* Manifest::syntaxFailure(std::string_view text) noexcept {
    std::size_t depth = 0;
    bool in_string = false;
    bool escaped = false;

    for (const char byte : text) {
      if (in_string) {
        escaped = !escaped && byte == '\\';
        in_string = escaped || byte != '"';
      } else if (byte == '"') {
        in_string = true;
      } else if (byte == '{' || byte == '[') {
        ++depth;
      } else if ((byte == '}' || byte == ']') && depth != 0) {
        --depth;
      }
    }

    return in_string || depth != 0 || text.find_first_not_of(" \t\r\n") == std::string_view::npos ? "UnexpectedEndOfInput" : "SyntaxError";
  }

  // std.json's typed-read errors for JsonFields' refusals.
  const char* Manifest::fieldFailure(std::string_view message) noexcept {
    if (message == "Missing JSON field") {
      return "MissingField";
    }

    if (message == "Unknown JSON field") {
      return "UnknownField";
    }

    if (message == "Duplicate JSON field") {
      return "DuplicateField";
    }

    return message.data();
  }

  template <Allocator Memory>
  Manifest Manifest::parse(Memory& memory, std::string_view bytes) {
    if (bytes.size() > PackageLimits::manifest_bytes) {
      throw std::invalid_argument{"ManifestTooLarge"};
    }

    ds::Option<JsonValue> root;

    try {
      validateUtf8(bytes);
      root = JsonValue::parse(bytes);
    } catch (const std::exception&) {
      throw std::invalid_argument{syntaxFailure(bytes)};
    }

    Wire<Memory> wire{memory};

    try {
      wire.read(memory, *root);
    } catch (const JsonError&) {
      throw std::invalid_argument{"UnexpectedToken"};
    } catch (const std::invalid_argument& error) {
      throw std::invalid_argument{fieldFailure(error.what())};
    }

    return wire.validate();
  }

  // Inspection

  void appendInspection(ds::String<Memory>& output, const Package& package) {
    const auto& manifest = package.manifest;

    output.append("id: ");
    output.append(manifest.id.view());
    output.append("\nversion: ");
    output.append(manifest.version.view());
    output.append("\nsource: ");
    output.append(manifest.source.view());
    output.append("\nrevision: ");
    output.append(manifest.revision.view());
    output.append("\ndigest: ");
    appendLowerHex(output, package.digest);
    output.append("\nactions:");
    for (const auto& action : std::span{manifest.actions}.first(manifest.action_count)) {
      output.push(' ');
      output.append(action.view());
    }

    output.append("\ncapabilities:");
    for (unsigned index = 0; index < static_cast<unsigned>(Capability::count); ++index) {
      const auto capability = static_cast<Capability>(index);
      if (manifest.capabilities.contains(capability)) {
        output.push(' ');
        output.append(Capabilities::name(capability));
      }
    }

    output.push('\n');
  }

  // Package files

  template <Allocator Memory>
  PackageFiles<Memory>::PackageFiles(Memory& memory, int directory)
      : memory_(memory),
        entries_(memory) {
    ds::String<Memory> prefix{memory};
    DirectoryStream iterator{directory};

    scan(iterator, prefix);
    std::ranges::sort(entries_.viewMut(), [](const auto& first, const auto& second) {
      return first.path < second.path;
    });
  }

  template <Allocator Memory>
  auto PackageFiles<Memory>::entries() const noexcept -> std::span<const Entry> {
    return entries_;
  }

  template <Allocator Memory>
  void PackageFiles<Memory>::scan(DirectoryStream& iterator, ds::String<Memory>& prefix) { // NOLINT(misc-no-recursion): descends the package's tree, which PackageLimits::files and PATH_MAX bound
    const auto directory = iterator.descriptor();
    if (directory < 0) {
      throw SystemError{"Read plugin package directory descriptor"};
    }

    while (const auto* entry = iterator.next()) {
      if (entries_.size() == PackageLimits::files) {
        throw std::invalid_argument{"Too many plugin package entries"};
      }

      const char* const name = std::data(entry->d_name);
      struct stat status{};
      [[tbc::unsafe("name is the entry's NUL-terminated d_name, which lives until the next read of the stream, and fstatat writes only status")]] const auto inspected = ::fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW);
      if (inspected != 0) {
        throw SystemError{"Inspect plugin package entry"};
      }

      if (!S_ISREG(status.st_mode) && !S_ISDIR(status.st_mode)) {
        throw std::invalid_argument{"Unsupported plugin package file"};
      }

      const auto parent_length = prefix.size();

#ifdef __APPLE__
      prefix.append(std::string_view{name, entry->d_namlen});
#else
      prefix.append(name);
#endif
      if (prefix.size() >= PATH_MAX) {
        throw std::invalid_argument{"Plugin package path exceeds its limit"};
      }

      entries_.push({ds::String<Memory>{memory_, prefix}, S_ISDIR(status.st_mode)});
      if (S_ISDIR(status.st_mode)) {
        [[tbc::unsafe("name is the entry's NUL-terminated d_name, and openat reads no variadic mode without O_CREAT")]] FileDescriptor child{::openat(directory, name, combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC, O_NOFOLLOW))}; // NOLINT(cppcoreguidelines-pro-type-vararg): openat's C signature is variadic
        if (!child) {
          throw SystemError{"Open plugin package directory"};
        }

        prefix.push('/');
        DirectoryStream children{std::move(child)};

        scan(children, prefix);
      }

      prefix.resize(parent_length);
    }
  }

  // Package copy

  namespace {

    template <Allocator Memory>
    void copyFiles(Memory& memory, const FileDescriptor& source, int destination) {
      const PackageFiles files{memory, source.get()};
      std::size_t total = 0;

      for (const auto& entry : files.entries()) {
        if (entry.directory) {
          [[tbc::unsafe("the entry's path is a String, whose bytes end in a NUL")]] const auto created = ::mkdirat(destination, entry.path.data(), S_IRWXU);
          if (created != 0) {
            throw SystemError{"Create plugin package directory"};
          }

          continue;
        }

        const auto original = openBeneath(source.get(), entry.path, {.flags = O_RDONLY});
        const auto contents = readFileContents(memory, original.get(), PackageLimits::total_bytes - total - 1);

        total += contents.size();
        constexpr mode_t private_file_mode = 0600;
        const auto copied = openBeneath(destination, entry.path, {.flags = combineFlags(O_WRONLY, O_CREAT, O_EXCL), .permissions = private_file_mode});
#pragma clang unsafe_buffer_usage begin
        [[tbc::unsafe("a byte may alias a character, and the span covers the string's size characters")]] const std::span<const std::uint8_t> bytes{reinterpret_cast<const std::uint8_t*>(contents.data()), contents.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the file takes the text as bytes, which a byte may alias
#pragma clang unsafe_buffer_usage end
        const auto error = writeDescriptor(copied.get(), bytes);
        if (error != 0) {
          throw SystemError{"Write plugin package file", error};
        }
      }
    }

  }

  template <Allocator Memory>
  Package copyPackage(Memory& memory, const Package& package, int destination, std::string_view path, Package (*inspect)(Memory& memory, std::string_view path)) {
    if (inspect == nullptr) {
      throw std::invalid_argument{"Plugin package copy has no inspector"};
    }

    ds::String<Memory> source_path{memory, package.root.view()};
    [[tbc::unsafe("source_path is a String, whose bytes end in a NUL")]] FileDescriptor source{telarOpenDirectoryNoFollow(source_path.data())};
    if (!source) {
      throw SystemError{"Open plugin package source"};
    }

    copyFiles(memory, source, destination);

    auto copied = inspect(memory, path);
    if (copied.manifest.id.view() != package.manifest.id.view() || copied.digest != package.digest) {
      throw std::invalid_argument{"Plugin changed while copying its package"};
    }

    return copied;
  }

  // Package inspection

  template <Allocator Memory>
  Package inspectConfiguredPackage(Memory& memory, ConfiguredPath configured, PackageHashing hashing) {
    ds::String<Memory> resolved{memory, configured.path};

    resolveRelativePath(resolved, configured.directory);
    return inspectPackage(memory, resolved, hashing);
  }

  template <Allocator Memory>
  Package inspectPackage(Memory& memory, std::string_view path, PackageHashing hashing) {
    if (path.empty() || path.size() >= PATH_MAX || path.contains('\0')) {
      throw std::invalid_argument{"Invalid plugin package path"};
    }

    ds::Array<char, PATH_MAX> terminated{};

    std::ranges::copy(path, terminated.viewMut().begin());
    terminated.atMut(path.size()) = '\0';
    ds::Array<char, PATH_MAX> canonical{};
    [[tbc::unsafe("terminated ends in the NUL written past the path above, and canonical holds the PATH_MAX bytes realpath writes at most")]] const auto* const resolved = ::realpath(terminated.data(), canonical.dataMut());
    if (resolved == nullptr) {
      throw SystemError{"Resolve plugin package"};
    }

    [[tbc::unsafe("canonical is the NUL-terminated path realpath wrote, and open reads no variadic mode without O_CREAT")]] const FileDescriptor directory{::open(canonical.data(), combineFlags(O_RDONLY, O_DIRECTORY, O_CLOEXEC, O_NOFOLLOW))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
    if (!directory) {
      throw SystemError{"Open plugin package"};
    }

    const auto manifest_file = openBeneath(directory.get(), "plugin.json", {.flags = O_RDONLY});
    const auto source = readFileContents(memory, manifest_file.get(), PackageLimits::manifest_bytes - 1);
    Package package;

    package.root.assign(canonical.data());
    package.manifest = Manifest::parse(memory, source);
    const auto entry = openBeneath(directory.get(), package.manifest.entry.view(), {.flags = O_RDONLY});

    readFileContents(memory, entry.get(), Limits::entry_bytes - 1);
    package.digest = digest(memory, directory.get(), hashing);
    return package;
  }

  // Package installation

  PackageInstallation::PackageInstallation(Memory& memory) noexcept
      : memory_(memory) {}

  void PackageInstallation::install(const Package& package, std::string_view destination) {
    ds::String<Memory> path{memory_, destination};

    resolveAbsolutePath(path);
    [[tbc::unsafe("path is a ds::String, whose bytes a NUL follows")]] const bool installed = existing(package, path.data());
    if (installed) {
      return;
    }

    const auto separator = path.view().rfind('/');
    ds::String<Memory> parent{memory_, std::string_view{path}.substr(0, separator)};

    createPrivateDirectory(parent);
    const auto directory = openPrivateParent(path);

    parent.append("/.telar-plugin-XXXXXX");
    constexpr mode_t private_directory_mode = 0700;
    TemporaryDirectory staging{parent}; // NOLINT(misc-const-correctness): the staging directory is written through its descriptor, a mutation tbc sees through the handle
    [[tbc::unsafe("staged_package is a string literal")]] const auto created = ::mkdirat(staging.descriptor(), staged_package, private_directory_mode);
    if (created != 0) {
      throw SystemError{"Create plugin installation staging directory"};
    }

    const auto copied = openBeneath(staging.descriptor(), staged_package, {.flags = combineFlags(O_RDONLY, O_DIRECTORY)});
    ds::String<Memory> staged_path{memory_, staging.path()};

    staged_path.push('/');
    staged_path.append(staged_package);
    PackageCopy{memory_}.copy(package, copied.get(), staged_path);

    [[tbc::unsafe("staged_package is a string literal, and the name is the tail of path, a ds::String whose bytes a NUL follows")]] const auto published = renameAt(staging.descriptor(), staged_package, directory.get(), std::string_view{path}.substr(separator + 1).data(), RenameMode::create_only);
    if (published != 0) {
      [[tbc::unsafe("path is a ds::String, whose bytes a NUL follows")]] const bool raced = sys::lastError() == EEXIST && existing(package, path.data());
      if (raced) {
        return;
      }

      throw SystemError{"Publish plugin installation"};
    }
  }

  bool PackageInstallation::existing(const Package& package, const char* path) {
    struct stat state{};
    [[tbc::unsafe("existing's precondition: path is NUL-terminated; lstat writes only state")]] const auto inspected = ::lstat(path, &state);
    if (inspected != 0) {
      if (sys::lastError() == ENOENT) {
        return false;
      }

      throw SystemError{"Inspect plugin installation target"};
    }

    if (!S_ISDIR(state.st_mode)) {
      throw std::invalid_argument{"Plugin installation target is not a directory"};
    }

    const auto installed = PackageInspector::inspect(memory_, path);
    if (installed.digest != package.digest) {
      throw std::invalid_argument{"Plugin installation target has a different digest"};
    }

    return true;
  }

  // Specifications

  std::span<const ConfiguredPlugin> Specifications::configured() const noexcept {
    return std::span{entries}.first(count);
  }

  // Package registry

  template <Allocator Memory>
  void registerPackages(ds::Vec<Package, Memory>& packages, Memory& memory, std::string_view directory, std::span<const ConfiguredPlugin> specifications, Package (*inspect)(Memory& memory, std::string_view directory, std::string_view path)) {
    if (inspect == nullptr) {
      throw std::invalid_argument{"Plugin registration has no inspector"};
    }

    for (const auto& specification : specifications) {
      if (!specification.enabled) {
        continue;
      }

      if (packages.size() == PackageLimits::configured) {
        throw std::invalid_argument{"Too many configured plugins"};
      }

      auto package = inspect(memory, directory, specification.path.view());

      for (const auto& existing : packages) {
        if (existing.manifest.id.view() == package.manifest.id.view()) {
          throw std::invalid_argument{"Duplicate plugin ID"};
        }

        if (stableId(existing.manifest.id.view()) == stableId(package.manifest.id.view())) {
          throw std::invalid_argument{"Plugin ID hash collision"};
        }
      }

      packages.push(std::move(package));
    }
  }

  // Paths

  template <Allocator Memory>
  ds::String<Memory> Paths::trustFile(ds::String<Memory> home) {
    auto path = required(std::move(home));

    path.append("/trust.json");
    return path;
  }

  tbc::val_a<ds::String<Memory>> Paths::installationDirectory(tbc::val_a<ds::String<Memory>> data, const Package& package) {
    auto path = required(std::move(data));

    path.append("/telar/plugins/");
    path.append(package.manifest.id.view());
    path.push('/');
    appendLowerHex(path, package.digest);
    return path;
  }

  // Trust store

  std::span<const TrustGrant> TrustStore::grants() const noexcept {
    return std::span{grants_}.first(count_);
  }

  template <Allocator Memory>
  TrustStore TrustStore::load(Memory& memory, std::string_view path) {
    ds::Vec<unsigned char, Memory> bytes{memory};
    if (!readPrivateFile(AT_FDCWD, path, bytes, PackageLimits::trust_bytes - 1)) {
      return {};
    }

    [[tbc::unsafe("a character may alias a byte, and the view covers the vector's size bytes")]] const std::string_view text{reinterpret_cast<const char*>(bytes.data()), bytes.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the trust store is text read as bytes, which char may alias

    return parse(memory, text);
  }

  template <Allocator Memory>
  TrustStore TrustStore::parse(Memory& memory, std::string_view bytes) {
    validateUtf8(bytes);
    JsonFields root{memory, JsonValue::parse(bytes), root_fields};
    if (!SchemaVersion<Memory>::isOne(memory, root.required("version"))) {
      throw std::invalid_argument{"Incompatible plugin trust store"};
    }

    TrustStore store;

    root.required("grants").eachElement([&](const JsonValue& value) {
      if (store.count_ == PackageLimits::grants) {
        throw std::invalid_argument{"Too many plugin trust grants"};
      }

      JsonFields fields{memory, value, grant_fields};
      auto& grant = store.grants_.atMut(store.count_);

      grant.plugin.assign(fields.string("plugin"));
      if (!validIdentifier(grant.plugin.view())) {
        throw std::invalid_argument{"Invalid trusted plugin ID"};
      }

      for (const auto& existing : std::span{store.grants_}.first(store.count_)) {
        if (existing.plugin.view() == grant.plugin.view()) {
          throw std::invalid_argument{"Duplicate plugin trust grant"};
        }
      }

      grant.digest = parseDigest(fields.string("digest"));
      grant.capabilities = Capabilities::parse(memory, fields.required("capabilities"));
      ++store.count_;
    });

    return store;
  }

  Capabilities TrustStore::granted(std::string_view id, const PackageDigest& digest) const noexcept {
    for (const auto& grant : std::span{grants_}.first(count_)) {
      if (stableId(grant.plugin.view()) == stableId(id) && grant.digest == digest) {
        return grant.capabilities;
      }
    }

    return {};
  }

  void TrustStore::upsert(const Manifest& manifest, const PackageDigest& digest, Capabilities capabilities) {
    for (auto& entry : grants_.viewMut().first(count_)) {
      if (entry.plugin.view() == manifest.id.view()) {
        entry.digest = digest;
        entry.capabilities = capabilities;
        return;
      }
    }

    if (count_ == grants_.size()) {
      throw std::invalid_argument{"Too many plugin trust grants"};
    }

    auto& entry = grants_.atMut(count_++);

    entry.plugin = manifest.id;
    entry.digest = digest;
    entry.capabilities = capabilities;
  }

  bool TrustStore::revoke(std::string_view id) {
    if (!validIdentifier(id)) {
      throw std::invalid_argument{"Invalid plugin ID"};
    }

    for (std::size_t index = 0; index < count_; ++index) {
      if (grants_[index].plugin.view() != id) {
        continue;
      }

      for (std::size_t next = index + 1; next < count_; ++next) {
        grants_.atMut(next - 1) = grants_[next];
      }

      --count_;
      return true;
    }

    return false;
  }

  namespace {

    // The names of the granted capabilities, as a JSON array's elements.
    void appendCapabilities(ds::String<Memory>& output, Capabilities capabilities) {
      bool first = true;

      for (unsigned value = 0; value < static_cast<unsigned>(Capability::count); ++value) {
        const auto capability = static_cast<Capability>(value);
        if (!capabilities.contains(capability)) {
          continue;
        }

        if (!first) {
          output.push(',');
        }

        appendJsonText(output, Capabilities::name(capability));
        first = false;
      }
    }

  }

  tbc::val_a<ds::String<Memory>> TrustStore::json(tbc::mut_a<Memory> memory) const {
    ds::String<Memory> output{memory, R"({"version":1,"grants":[)"};

    for (std::size_t index = 0; index < count_; ++index) {
      if (index != 0) {
        output.push(',');
      }

      const auto& entry = grants_[index];

      output.append("{\"plugin\":");
      appendJsonText(output, entry.plugin.view());
      output.append(R"(,"digest":")");
      appendLowerHex(output, entry.digest);
      output.append(R"(","capabilities":[)");
      appendCapabilities(output, entry.capabilities);
      output.append("]}");
    }

    output.append("]}\n");
    if (output.size() > PackageLimits::trust_bytes) {
      throw std::length_error{"Plugin trust store exceeds its limit"};
    }

    return output;
  }

  PackageDigest TrustStore::parseDigest(std::string_view text) {
    PackageDigest digest;
    if (text.size() != digest.size() * 2) {
      throw std::invalid_argument{"Invalid plugin digest"};
    }

    for (std::size_t index = 0; index < digest.size(); ++index) {
      digest.atMut(index) = static_cast<std::uint8_t>((hex(text[2 * index]) << 4U) | hex(text[(2 * index) + 1]));
    }

    return digest;
  }

  // Trust update

  void saveTrust(Memory& memory, const TrustStore& store, ds::String<Memory> path) {
    const auto contents = store.json(memory);

    resolveAbsolutePath(path);
    const auto separator = path.view().rfind('/');

    createPrivateDirectory(std::string_view{path}.substr(0, separator));
    const auto parent = openPrivateParent(path);
#pragma clang unsafe_buffer_usage begin
    [[tbc::unsafe("a byte may alias a character, and the span covers the string's size characters")]] const std::span<const std::uint8_t> bytes{reinterpret_cast<const std::uint8_t*>(contents.data()), contents.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the file takes the text as bytes, whose size the string gives
#pragma clang unsafe_buffer_usage end
    const auto written = writePrivateFile(parent.get(), std::string_view{path}.substr(separator + 1), bytes, PrivateFileMode::replace);
    if (written != 0) {
      throw SystemError{"Replace plugin trust store", written};
    }
  }

  void updateTrust(Memory& memory, const Package& package, Capabilities capabilities, ds::String<Memory> path) {
    auto store = TrustStore::load(memory, path);

    store.upsert(package.manifest, package.digest, capabilities);
    saveTrust(memory, store, std::move(path));
  }

  void revokeTrust(Memory& memory, std::string_view id, ds::String<Memory> path) {
    auto store = TrustStore::load(memory, path);

    store.revoke(id);
    saveTrust(memory, store, std::move(path));
  }

  // Instantiations

  template Capabilities Capabilities::parse<Memory>(Memory& memory, const JsonValue& value);
  template Capabilities Capabilities::parse<ConcurrentMemory>(ConcurrentMemory& memory, const JsonValue& value);

  template Manifest Manifest::parse<Memory>(Memory& memory, std::string_view bytes);
  template Manifest Manifest::parse<ConcurrentMemory>(ConcurrentMemory& memory, std::string_view bytes);

  template class PackageFiles<Memory>;
  template class PackageFiles<ConcurrentMemory>;

  template Package copyPackage<Memory>(Memory& memory, const Package& package, int destination, std::string_view path, Package (*inspect)(Memory& memory, std::string_view path));
  template Package copyPackage<ConcurrentMemory>(ConcurrentMemory& memory, const Package& package, int destination, std::string_view path, Package (*inspect)(ConcurrentMemory& memory, std::string_view path));

  template Package inspectConfiguredPackage<Memory>(Memory& memory, ConfiguredPath configured, PackageHashing hashing);
  template Package inspectConfiguredPackage<ConcurrentMemory>(ConcurrentMemory& memory, ConfiguredPath configured, PackageHashing hashing);
  template Package inspectPackage<Memory>(Memory& memory, std::string_view path, PackageHashing hashing);
  template Package inspectPackage<ConcurrentMemory>(ConcurrentMemory& memory, std::string_view path, PackageHashing hashing);

  template void registerPackages<Memory>(ds::Vec<Package, Memory>& packages, Memory& memory, std::string_view directory, std::span<const ConfiguredPlugin> specifications, Package (*inspect)(Memory& memory, std::string_view directory, std::string_view path));
  template void registerPackages<ConcurrentMemory>(ds::Vec<Package, ConcurrentMemory>& packages, ConcurrentMemory& memory, std::string_view directory, std::span<const ConfiguredPlugin> specifications, Package (*inspect)(ConcurrentMemory& memory, std::string_view directory, std::string_view path));

  template ds::String<Memory> Paths::trustFile<Memory>(ds::String<Memory> home);
  template ds::String<ConcurrentMemory> Paths::trustFile<ConcurrentMemory>(ds::String<ConcurrentMemory> home);

  template TrustStore TrustStore::load<Memory>(Memory& memory, std::string_view path);
  template TrustStore TrustStore::load<ConcurrentMemory>(ConcurrentMemory& memory, std::string_view path);
  template TrustStore TrustStore::parse<Memory>(Memory& memory, std::string_view bytes);
  template TrustStore TrustStore::parse<ConcurrentMemory>(ConcurrentMemory& memory, std::string_view bytes);

}
