module telar.runtime.resources.completion;

import std;
import telar.platform.paths;
import telar.runtime.transport.connection;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime::resources {

  Completion::Completion(tbc::mut_a<ConcurrentMemory> memory, tbc::val_a<std::string_view> configuration_directory, tbc::holds<const completion::ShellCompletionOptions&, tbc::lt::a> shell, tbc::holds<const completion::ShellCompletionOptions&, tbc::lt::a> remote) // NOLINT(bugprone-easily-swappable-parameters): the options of this machine's shell, then those of remote hosts
      : words_(memory, configuration_directory),
        shell_words_(memory, shell),
        remote_entries_(memory, remote),
        path_(process_environment.lookupOption("PATH").valueOr(std::string_view{"/usr/bin:/bin"})) {}

  ds::Option<completion::ShellCompletionAsked> Completion::completeWords(tbc::holds<const PaneStore&, tbc::lt::a> panes, state::memory::ClientSession& client, const CompleteWords& request) {
    // Words are completed for the shell of a terminal.
    const auto pane = asTerminal(static_cast<const Pane*>(panes.find(request.pane_id)));
    if (!pane) {
      throw RequestError{FailureCode::pane_not_found, "Could not complete words"};
    }

    // A remote shell's files, commands and branches are not this host's to read: its host's,
    // asked through the connection its session shares.
    if (pane->body.shell_state.remote) {
      return askRemote(pane->body, client, request);
    }

    const auto directory = pane->body.shell_zones && !pane->body.shell_zones->directory().empty() ? pane->body.shell_zones->directory() : std::string_view{pane->core.cwd};

    // The pane's own shell, in its directory and with its PATH; turned off, or a shell telar does
    // not know, the line has no words of its shell.
    if (request.provider == CompletionProvider::shell) {
      const auto shell = pane->body.shell_state.shell;
      if (!shell_words_.enabled() || shell == IntegratedShell::none) {
        client.connection.send(CompletionWords{.request_id = request.request_id, .truncated = false, .words = {}});
        return ds::none;
      }

      completion::ShellCompletionRequest asked{.client = client.id, .request = request.request_id, .pane = request.pane_id, .shell = shell, .line = {}, .directory = {}, .home = {}, .path = {}, .question = completion::ShellQuestion::line, .control = {}};

      asked.line.assign(request.prefix);
      asked.directory.assign(directory);
      asked.home.assign(processHome());
      asked.path.assign(pane->body.shell_zones && !pane->body.shell_zones->path().empty() ? pane->body.shell_zones->path() : path_);
      return shell_words_.request(asked);
    }

    auto asked = makeWordRequest(client, request.request_id, request.provider, request.prefix, pane->body);

    asked.directory.assign(directory);
    asked.home.assign(processHome());
    failDropped(client, words_.request(asked));
    return ds::none;
  }

  void Completion::requestSpec(tbc::holds<const PaneStore&, tbc::lt::a> panes, state::memory::ClientSession& client, const RequestCommandSpec& request) {
    // A command's spec is asked for the shell of a terminal.
    const auto pane = asTerminal(static_cast<const Pane*>(panes.find(request.pane_id)));
    if (!pane) {
      throw RequestError{FailureCode::pane_not_found, "Could not find a command spec"};
    }

    auto asked = makeWordRequest(client, request.request_id, CompletionProvider::command, request.command, pane->body);

    // A remote shell's commands are not this host's to find: the spec of any command it names.
    asked.remote = pane->body.shell_state.remote;
    asked.spec = true;
    asked.known_digest = request.known_digest;
    failDropped(client, words_.request(asked));
  }

  ds::Array<int, 3> Completion::descriptors() const noexcept {
    return {words_.descriptor(), shell_words_.descriptor(), remote_entries_.descriptor()};
  }

  ds::Option<completion::ShellCompletionAsked> Completion::askRemote(const TerminalBody& pane, state::memory::ClientSession& client, const CompleteWords& request) {
    // What the host answers: its files, its shell's words, and the words of every provider but
    // its ssh hosts, read there as this host's own are here.
    static constexpr ds::Array<std::pair<CompletionProvider, completion::ShellQuestion>, 14> questions{
        {
            {CompletionProvider::path, completion::ShellQuestion::paths},
            {CompletionProvider::directory, completion::ShellQuestion::directories},
            {CompletionProvider::executable, completion::ShellQuestion::executables},
            {CompletionProvider::shell, completion::ShellQuestion::line},
            {CompletionProvider::command, completion::ShellQuestion::provider},
            {CompletionProvider::branch, completion::ShellQuestion::provider},
            {CompletionProvider::reference, completion::ShellQuestion::provider},
            {CompletionProvider::remote, completion::ShellQuestion::provider},
            {CompletionProvider::stash, completion::ShellQuestion::provider},
            {CompletionProvider::process, completion::ShellQuestion::provider},
            {CompletionProvider::make_target, completion::ShellQuestion::provider},
            {CompletionProvider::just_recipe, completion::ShellQuestion::provider},
            {CompletionProvider::package_script, completion::ShellQuestion::provider},
            {CompletionProvider::compose_service, completion::ShellQuestion::provider},
        },
    };

    const auto known = questions.view();
    const auto asked = std::ranges::find(known, request.provider, &std::pair<CompletionProvider, completion::ShellQuestion>::first);
    const auto question = asked == known.end() ? ds::Option<completion::ShellQuestion>{} : ds::Option<completion::ShellQuestion>{asked->second};

    if (!question) {
      client.connection.send(CompletionWords{.request_id = request.request_id, .truncated = true, .words = {}});
      return ds::none;
    }

    // A session that shares no connection, or a host whose shell telar does not know, has no
    // words; once the connection closes, ssh finds no master and answers none either.
    auto& service = *question == completion::ShellQuestion::line ? shell_words_ : remote_entries_;
    const auto control = pane.shell_zones ? pane.shell_zones->remoteControl() : std::string_view{};
    const auto shell = pane.shell_zones ? pane.shell_zones->remoteShell() : IntegratedShell::none;
    if (!service.enabled() || control.empty() || (*question == completion::ShellQuestion::line && shell == IntegratedShell::none)) {
      client.connection.send(CompletionWords{.request_id = request.request_id, .truncated = false, .words = {}});
      return ds::none;
    }

    completion::ShellCompletionRequest shell_request{.client = client.id, .request = request.request_id, .pane = request.pane_id, .shell = shell, .line = {}, .directory = {}, .home = {}, .path = {}, .question = *question, .control = {}, .provider = request.provider};

    shell_request.line.assign(request.prefix);
    shell_request.directory.assign(pane.shell_zones->remoteDirectory());
    shell_request.home.assign(processHome());
    // ssh is this host's, on the PATH of the pane's own shell.
    shell_request.path.assign(pane.shell_zones->path().empty() ? std::string_view{path_} : pane.shell_zones->path());
    shell_request.control.assign(control);
    return service.request(shell_request);
  }

  tbc::val_a<completion::WordRequest> Completion::makeWordRequest(const state::memory::ClientSession& client, std::uint64_t request_id, CompletionProvider provider, std::string_view prefix, tbc::holds<const TerminalBody&, tbc::lt::a> pane) const {
    completion::WordRequest request{.client = client.id, .request = request_id, .provider = provider, .prefix = {}, .directory = {}, .home = {}, .path = {}};

    request.prefix.assign(prefix);
    request.path.assign(pane.shell_zones && !pane.shell_zones->path().empty() ? pane.shell_zones->path() : path_);
    request.shell = pane.shell_state.shell;
    if (pane.shell_zones) {
      request.names = pane.shell_zones->names();
    }

    return request;
  }

  void Completion::failDropped(state::memory::ClientSession& client, ds::Option<std::uint64_t> dropped) {
    // Every request is answered: the oldest one the service let go to make room fails.
    if (dropped) {
      client.connection.send(RequestFailed{.request_id = *dropped, .code = FailureCode::resource_limit, .message = "Too many completion requests are waiting"});
    }
  }

}
