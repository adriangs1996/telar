module;

module telar.cli.commands.plugin;

import telar.cli.console.command_error;
import telar.sys.posix;
import telar.platform.error;
import telar.platform.fs;
import telar.platform.primitives;
import telar.platform.process;
import telar.base.ds;
import telar.base.text;

namespace telar::runtime::cli {

  CommandError fileError(int code) {
    // readlink's EINVAL means the path is no link.
    return CommandError{code == EINVAL ? "NotLink" : sys::errorName(code)};
  }

  CliInstallOptions parseCliInstall(std::span<char* const> args) {
    if (args.empty()) {
      throw std::invalid_argument{"MissingCliAction"};
    }

    const std::string_view action = args[0];
    if (action != "install" && action != "uninstall" && action != "status") {
      throw std::invalid_argument{"UnknownCliAction"};
    }

    ds::Option<std::string_view> directory;
    Cursor cursor{args.subspan(1)};

    while (const auto word = cursor.next()) {
      if (*word != "--dir") {
        throw std::invalid_argument{"UnknownCliOption"};
      }

      if (directory) {
        throw std::invalid_argument{"DuplicateDirOption"};
      }

      directory = cursor.take("MissingDirPath");
    }

    return {.action = action, .directory = directory};
  }

  int runCliInstall(std::span<char* const> args) {
    const auto options = parseCliInstall(args);
    const auto action = options.action;
    const auto directory = options.directory;

    ds::Array<char, PATH_MAX> path_text{};
    const auto written = std::format_to_n(path_text.dataMut(), path_text.size() - 1, "{}/telar", directory.valueOr("/usr/local/bin"));
    if (static_cast<std::size_t>(written.size) >= path_text.size()) {
      throw std::invalid_argument{"PathTooLong"};
    }

    const char* const path = path_text.data();
    const ExecutablePath target;
    ds::Array<char, PATH_MAX> buffer{};
    const auto count = readlinkPath(path, buffer.viewMut());
    if (count < 0 && sys::lastError() != ENOENT) {
      if (sys::lastError() == EINVAL && action != "status") {
        std::println(stderr, "telar cli: {} exists and is not a symlink; refusing to replace it", path);
      }

      throw fileError(sys::lastError());
    }

    if (action == "status") {
      if (count < 0) {
        std::println(stdout, "telar cli: {} is not installed", path);
      } else {
        std::println(stdout, "telar cli: {} -> {}", path, std::string_view{buffer.data(), static_cast<std::size_t>(count)});
      }

      return 0;
    }

    const bool unlink_failed = count >= 0 && unlinkPath(path) != 0;
    if (unlink_failed) {
      throw fileError(sys::lastError());
    }

    if (action == "install") {
      [[tbc::unsafe("an ExecutablePath ends its path with a NUL, and so does path")]] const bool linked = ::symlink(target.cStr(), path) == 0;
      if (!linked) {
        const auto failure = sys::lastError();
        if (failure == EACCES || failure == EPERM) {
          std::println(stderr, "telar cli: cannot write {}; rerun with sudo or pass --dir ~/.local/bin", path);
        }

        throw fileError(failure);
      }

      std::println(stdout, "telar cli: installed {} -> {}", path, target.cStr());
    } else {
      std::println(stdout, "telar cli: removed {}", path);
    }

    return 0;
  }

  namespace {

    // The granted capabilities: the manifest's, or the requested ones, each
    // declared there and named once.
    plugins::Capabilities grantedCapabilities(const plugins::Manifest& manifest, const PluginOptions& options) {
      if (options.capability_count == 0) {
        return manifest.capabilities;
      }

      plugins::Capabilities granted;

      for (const auto capability : std::span{options.capabilities}.first(options.capability_count)) {
        if (!manifest.capabilities.contains(capability)) {
          throw std::runtime_error{"CapabilityNotDeclared"};
        }

        granted.insert(capability);
      }

      return granted;
    }

    template <Allocator Memory, EnvironmentLookup Environment>
    void executePlugin(Memory& memory, const PluginOptions& options, const Environment& environment) {
      if (options.action == PluginAction::untrust) {
        plugins::revokeTrust(memory, options.path, plugins::Paths::trust(memory, environment));
        constexpr std::string_view message = "telar plugin trust revoked\n";
        const auto written = writeDescriptor(STDOUT_FILENO, byteView(message));
        if (written != 0) {
          throw SystemError{"Write plugin command output", written};
        }

        return;
      }

      const auto package = plugins::PackageInspector::inspect(memory, options.path);
      ds::String<Memory> output{memory};

      switch (options.action) {
      case PluginAction::inspect:
        plugins::appendInspection(output, package);
        break;
      case PluginAction::install: {
        const auto destination = plugins::Paths::installation(memory, environment, package);

        plugins::PackageInstallation{memory}.install(package, destination);
        output.assign("telar plugin installed: ");
        output.append(destination);
        output.push('\n');
        break;
      }
      case PluginAction::trust:
        plugins::updateTrust(memory, package, grantedCapabilities(package.manifest, options), plugins::Paths::trust(memory, environment));
        output.assign("telar plugin trust updated\n");
        break;
      case PluginAction::untrust:
        break;
      }

      const auto written = writeDescriptor(STDOUT_FILENO, byteView(output));
      if (written != 0) {
        throw SystemError{"Write plugin command output", written};
      }
    }

  }

  template <EnvironmentLookup Environment>
  void runPlugin(Memory& memory, const PluginOptions& options, const Environment& environment) {
    try {
      executePlugin(memory, options, environment);
    } catch (const SystemError& error) {
      throw CommandError{sys::errorName(error.code())};
    } catch (const std::exception& error) {
      throw CommandError{error.what()};
    }
  }

  template <EnvironmentLookup Environment>
  int runProxyTrust(ConcurrentMemory& memory, const ProxyTrustOptions& options, const Environment& environment) {
    const auto directory = options.directory.empty() ? proxyAuthorityDirectory(memory, environment) : ds::String<ConcurrentMemory>{memory, options.directory};
    if (directory.empty() || directory.view().front() != '/') {
      std::println(stderr, "telar proxy trust: --ca-dir must be absolute");
      return 1;
    }

    const proxy_trust::Paths paths{memory, directory};
    ds::Option<proxy_trust::Backend> selected;

    if (!options.linux_backend.empty()) {
      selected = options.linux_backend == "trust" ? proxy_trust::Backend::trust : proxy_trust::Backend::update_ca_certificates;
    }

    // Only installation chooses a backend; status
    // and removal ignore --linux.
    if (options.action == ProxyTrustAction::install) {
#ifdef __APPLE__
      if (selected) {
        throw CommandError{"LinuxTrustFlagOnMacOS"};
      }
#elifdef __linux__
      if (!selected) {
        throw CommandError{"LinuxTrustBackendRequired"};
      }
#endif
    }

#ifdef __APPLE__
    selected.reset();
#endif
    const auto destination = paths.nativeDestination(memory, environment, selected);
    const TlsLibrary library{memory};
    [[tbc::unsafe("stdout is the standard output stream, which the CLI never closes")]] proxy_trust::SystemCommand command{memory, stdout};
    proxy_trust::Service service{memory, library, paths, command, destination};
    const auto current = service.inspect();
    const auto certificate = paths.file(AuthorityFiles::forKind(AuthorityKind::system_trust).certificate);
    const auto print_notice = [&] {
      std::println(stdout, "Firefox may use its own certificate store; import {} there if it does not honor OS trust.", certificate.data());
    };

    if (options.action == ProxyTrustAction::status) {
      std::println(stdout, "telar proxy trust: {} ({})", proxy_trust::statusName(current.status).data(), directory.data());
      if (current.record) {
        const auto& record = *current.record;

        std::println(stdout, "fingerprint: {}\nstore: {}", std::string_view{record.fingerprint.data(), record.fingerprint.size()}, record.store.view());
      }

      print_notice();
      return current.status == proxy_trust::Status::stale ? 1 : 0;
    }

    if (current.status == proxy_trust::Status::stale && !current.record) {
      const auto record = paths.file(proxy_trust::Record::filename);

      std::println(stdout, "telar proxy trust: invalid trust record ({})", record.data());
      return 1;
    }

    if (options.action == ProxyTrustAction::install) {
      if (current.status == proxy_trust::Status::installed) {
        std::println(stdout, "telar proxy trust: already installed ({})", directory.data());
      } else {
        const auto record = service.install(current.record);

        std::println(stdout, "telar proxy trust: installed {}", std::string_view{record.fingerprint.data(), record.fingerprint.size()});
      }

      print_notice();
      return 0;
    }

    if (!current.record) {
      std::println(stdout, "telar proxy trust: not installed ({})", directory.data());
      return 0;
    }

    service.uninstall(*current.record);
    std::println(stdout, "telar proxy trust: removed {}", std::string_view{current.record->fingerprint.data(), current.record->fingerprint.size()});
    return 0;
  }

  std::string_view clientActionName(ClientAction action) {
    return client_action_names.at(static_cast<std::size_t>(action));
  }

  void copyRange(std::string_view text) {
    const auto colon = text.find(':');
    if (colon == std::string_view::npos) {
      usage("InvalidCopyRange");
    }

    for (const auto point : {text.substr(0, colon), text.substr(colon + 1)}) {
      const auto comma = point.find(',');
      if (comma == std::string_view::npos) {
        usage("InvalidCopyRange");
      }

      number<std::uint16_t>(point.substr(0, comma), "InvalidCopyRange");
      number<std::uint32_t>(point.substr(comma + 1), "InvalidCopyRange");
    }
  }

  template int runProxyTrust<ProcessEnvironment>(ConcurrentMemory& memory, const ProxyTrustOptions& options, const ProcessEnvironment& environment);
  template void runPlugin<ProcessEnvironment>(Memory& memory, const PluginOptions& options, const ProcessEnvironment& environment);

  PluginOptions PluginOptions::parse(std::span<char* const> arguments) {
    if (arguments.size() < 2) {
      usage("MissingPluginArguments");
    }

    PluginOptions options{.action = parseAction(arguments[0]), .path = arguments[1]};

    for (std::size_t index = 2; index < arguments.size(); index += 2) {
      if (std::string_view{arguments[index]} != "--capability" || index + 1 >= arguments.size()) {
        usage("InvalidPluginArguments");
      }

      if (options.capability_count == options.capabilities.size()) {
        usage("TooManyPluginCapabilities");
      }

      options.capabilities.atMut(options.capability_count++) = plugins::Capabilities::parseName(arguments[index + 1]);
    }

    if (options.action != PluginAction::trust && options.capability_count != 0) {
      usage("InvalidPluginArguments");
    }

    return options;
  }

  PluginAction PluginOptions::parseAction(std::string_view action) {
    if (action == "inspect") {
      return PluginAction::inspect;
    }

    if (action == "install") {
      return PluginAction::install;
    }

    if (action == "trust") {
      return PluginAction::trust;
    }

    if (action == "untrust") {
      return PluginAction::untrust;
    }

    usage("UnknownPluginAction");
  }

  ProxyTrustOptions ProxyTrustOptions::parse(std::span<char* const> arguments) {
    if (arguments.size() < 2 || std::string_view{arguments[0]} != "trust") {
      usage("MissingProxyTrustAction");
    }

    ProxyTrustOptions options;
    const std::string_view action = arguments[1];
    if (action == "install") {
      options.action = ProxyTrustAction::install;
    } else if (action == "uninstall") {
      options.action = ProxyTrustAction::uninstall;
    } else if (action != "status") {
      usage("UnknownProxyTrustAction");
    }

    for (std::size_t index = 2; index < arguments.size(); index += 2) {
      const std::string_view option = arguments[index];
      if (option == "--ca-dir") {
        if (!options.directory.empty() || index + 1 >= arguments.size() || std::string_view{arguments[index + 1]}.empty()) {
          usage("InvalidProxyTrustDirectory");
        }

        options.directory = arguments[index + 1];
      } else if (option == "--linux") {
        const std::string_view backend = index + 1 < arguments.size() ? std::string_view{arguments[index + 1]} : std::string_view{};
        if (!options.linux_backend.empty() || (backend != "update-ca-certificates" && backend != "trust")) {
          usage("InvalidLinuxTrustBackend");
        }

        options.linux_backend = backend;
      } else {
        usage("UnknownProxyTrustOption");
      }
    }

    return options;
  }

  ds::Option<RoutedOptions> RoutedOptions::parse(Arguments words) {
    // `telar edit FILE[:LINE]` has no verb: the family is the action, and without --client the
    // window last typed in performs it.
    if (!words.empty() && std::string_view{words[0]} == "edit") {
      RoutedOptions self{.action = ClientAction::editor_open};
      Cursor cursor{words.subspan(1)};

      self.positionals(cursor);
      self.options(cursor);
      return self;
    }

    // `telar review [SOURCE]` opens the review in a window; with --json, or `comment`, it is the
    // runtime's, which the family's own parser reads.
    if (!words.empty() && std::string_view{words[0]} == "review") {
      const auto rest = words.subspan(1);
      const bool own = std::ranges::any_of(rest, [](const char* word) {
        return std::string_view{word} == "--json";
      }) || (!rest.empty() && std::string_view{rest[0]} == "comment");

      if (own) {
        return ds::none;
      }

      RoutedOptions self{.action = ClientAction::review_open};
      Cursor cursor{rest};

      self.positionals(cursor);
      self.options(cursor);
      return self;
    }

    if (words.size() < 2) {
      return ds::none;
    }

    const std::string_view group = words[0];
    const std::string_view verb = words[1];
    const bool nested = group == "client" && (verb == "open" || verb == "clipboard");
    const std::size_t consumed = nested ? 3 : 2;
    if (words.size() < consumed) {
      usage("MissingClientAction");
    }

    const auto action = parseAction(group, verb, nested ? std::string_view{words[2]} : std::string_view{});
    if (!action || excluded(*action, words.subspan(2))) {
      return ds::none;
    }

    RoutedOptions self{.action = *action};
    Cursor cursor{words.subspan(consumed)};

    self.positionals(cursor);
    self.options(cursor);
    if (self.client_id == 0) {
      usage("MissingClientId");
    }

    return self;
  }

  auto RoutedOptions::parseAction(std::string_view group, std::string_view verb, std::string_view nested) -> ds::Option<ClientAction> {
    constexpr std::size_t name_limit = 64;
    ds::Array<char, name_limit> bytes{};
    const auto written = nested.empty() ? std::format_to_n(bytes.dataMut(), bytes.size(), "{}_{}", group, verb) : std::format_to_n(bytes.dataMut(), bytes.size(), "{}_{}_{}", group, verb, nested);
    if (std::cmp_greater(written.size, name_limit)) {
      return ds::none;
    }

    const auto name = bytes.viewMut().first(static_cast<std::size_t>(written.size));

    std::ranges::replace(name, '-', '_');
    const auto actions = client_action_names.view();
    const auto found = std::ranges::find(actions, std::string_view{name.data(), name.size()});
    if (found == actions.end()) {
      return ds::none;
    }

    return static_cast<ClientAction>(found - actions.begin());
  }

  bool RoutedOptions::excluded(ClientAction action, Arguments rest) {
    const auto contains = [&](std::string_view word) {
      return std::ranges::any_of(rest, [&](const char* argument) {
        return word == argument;
      });
    };

    if (action == ClientAction::tab_create) {
      return contains("--background");
    }

    if (action == ClientAction::pane_focus) {
      return contains("--current") || contains("--direction");
    }

    return false;
  }

  namespace {

    // `FILE:LINE` names a line, when what follows the last colon is a number: the file is left
    // in `text` and the line goes to `line`.
    void placed(tbc::val_a<std::string_view>& text, std::int64_t& line) {
      const auto colon = text.rfind(':');
      if (colon == std::string_view::npos || colon == 0) {
        return;
      }

      if (const auto number = parseExact<std::uint32_t>(text.substr(colon + 1))) {
        line = *number;
        text = text.substr(0, colon);
      }
    }

  }

  void RoutedOptions::positionals(Cursor& cursor) {
    using enum ClientAction;

    switch (action) {
    case plugin_run:
      text = cursor.take("MissingPlugin");
      target_id = plugins::stableId(cursor.take("MissingPluginAction"));
      break;
    case plugin_disable:
    case plugin_enable:
    case plugin_get:
      text = cursor.take("MissingPlugin");
      break;
    case editor_open: {
      text = cursor.take("MissingFile");
      // An option where the file goes means there is none: `./--name` opens a file so named.
      if (text.starts_with("--")) {
        usage("MissingFile");
      }

      placed(text, value);
      break;
    }
    case review_open:
      // The source is optional: without one, what changed in the worktree.
      if (const auto rest = cursor.rest(); !rest.empty() && !std::string_view{rest[0]}.starts_with("--")) {
        text = cursor.take("MissingSource");
      }

      break;
    case layout_apply:
      text = cursor.take("MissingLayoutToken");
      break;
    case pane_copy:
      target_id = positive(cursor.take("MissingTarget"), "InvalidTarget");
      text = cursor.take("MissingCopyRange");
      copyRange(text);
      break;
    case client_clipboard_copy:
    case client_open_link:
      text = cursor.take("MissingText");
      break;
    case sidebar_resize: {
      const auto width = positive(cursor.take("MissingWidth"), "InvalidTarget");
      if (width > std::numeric_limits<std::uint16_t>::max()) {
        usage("InvalidWidth");
      }

      value = static_cast<std::int64_t>(width);
      break;
    }
    case pane_scroll:
      target_id = positive(cursor.take("MissingTarget"), "InvalidTarget");
      value = signedNumber<std::int32_t>(cursor.take("MissingScrollDelta"), "InvalidScrollDelta");
      break;
    case pane_resize:
      target_id = positive(cursor.take("MissingTarget"), "InvalidTarget");
      text = cursor.take("MissingPaneDirection");
      choice<PaneDirection>(text, "InvalidPaneDirection", pane_directions);
      break;
    case pane_split:
      target_id = positive(cursor.take("MissingTarget"), "InvalidTarget");
      text = cursor.take("MissingSplitAxis");
      if (text != "horizontal" && text != "vertical") {
        usage("InvalidSplitAxis");
      }

      break;
    case notification_dismiss:
    case pane_fullscreen:
    case pane_focus:
    case pane_close:
    case tab_select:
    case workspace_select:
      target_id = positive(cursor.take("MissingTarget"), "InvalidTarget");
      break;
    case tab_create:
    case tab_next:
    case tab_previous:
    case pane_create:
    case sidebar_get:
    case sidebar_show:
    case sidebar_hide:
    case workspace_list_expand:
    case workspace_list_collapse:
    case client_open_goto:
    case client_open_history:
    case client_copy_mode:
    case layout_get:
    case config_reload:
    case config_show:
    case plugin_list:
    // `telar html` asks the window for these itself.
    case html_measure:
    case html_open:
      break;
    }
  }

  void RoutedOptions::options(Cursor& cursor) {
    while (const auto word = cursor.next()) {
      const std::string_view arg = *word;
      if (arg == "--client" && client_id == 0) {
        client_id = positive(cursor.take("MissingClientId"), "InvalidTarget");
      } else if (arg == "--label" && action == ClientAction::tab_create && text.empty()) {
        text = cursor.take("MissingLabel");
      } else if (arg == "--section" && action == ClientAction::config_show && text.empty()) {
        text = cursor.take("MissingSection");
      } else if (arg == "--index" && action == ClientAction::config_show) {
        value = number<std::uint16_t>(cursor.take("MissingIndex"), "InvalidIndex");
      } else if (arg == "--json" && !json) {
        json = true;
      } else if (arg == "--socket" && socket == nullptr) {
        socket = cursor.take("MissingSocketPath").data();
      } else {
        usage("UnknownClientCommandOption");
      }
    }
  }

}
