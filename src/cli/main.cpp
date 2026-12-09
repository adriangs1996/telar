#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

import std;
import telar.sys.posix;

import telar.cli.commands.project_setup;
import telar.cli.session.runtime_observer;
import telar.cli.commands.history;
import telar.cli.session.server;
import telar.cli.commands.hook;
import telar.cli.commands.tab;
import telar.cli.commands.integration.settings;
import telar.cli.commands.window;
import telar.cli.commands.launch_commands;
import telar.cli.commands.plugin;
import telar.cli.commands.worktree;
import telar.cli.commands.worktree_git;
import telar.cli.console.render;
import telar.cli.commands.monitor;
import telar.cli.commands.review;
import telar.cli.commands.html;
import telar.cli.console.command_error;
import telar.platform.error;
import telar.base.memory.allocators;
import telar.cli.console.output;
import telar.cli.commands.hooks.command;
import telar.platform.paths;

namespace telar::runtime::cli {
  namespace {

    constexpr std::size_t memory_budget = std::size_t{2} * 1024 * 1024 * 1024;

    // A family or entry point this build does not implement yet.
    int unavailable(std::string_view family) {
      std::println(stderr, "telar: telar {} is not implemented by this telar yet", family);
      return 1;
    }

    int printSkill(std::span<char* const> words) {
      const auto text = integration::skillText(words.size() > 1 ? words[1] : "telar");
      if (!text) {
        throw std::invalid_argument{"UnknownSkill"};
      }

      [[tbc::unsafe("fwrite reads the text's own size bytes into stdout, the process's standard output")]] {
#pragma clang unsafe_buffer_usage begin
        static_cast<void>(std::fwrite(text->data(), 1, text->size(), stdout));
#pragma clang unsafe_buffer_usage end
      }

      return 0;
    }

    // `telar workspace`, which with --worktree creates the worktree it opens.
    int runWorkspace(Memory& memory, std::span<char* const> options) {
      const auto parsed = sessions::WorkspaceOptions::parse(options);
      if (parsed.worktree) {
        sessions::WorktreeOptions worktree;

        worktree.action = sessions::WorktreeOptions::Action::create;
        worktree.branch = parsed.worktree;
        worktree.title = parsed.name;
        worktree.directory = parsed.directory;
        worktree.socket = parsed.socket;
        worktree.json = parsed.json;
        return sessions::worktree(memory, worktree);
      }

      return sessions::workspace(memory, parsed);
    }

    int runFamily(Memory& memory, Family family, std::span<char* const> words) {
      const auto options = words.subspan(1);

      switch (family) {
      case Family::pane:
        return runPane(memory, pane_agents::parsePane(options));
      case Family::agent:
        return runAgent(memory, pane_agents::parseAgent(options));
      case Family::exec:
        return execution::run(memory, ExecutionOptions::parse(options));
      case Family::clipboard:
        return runtime_clipboard::run(memory, runtime_clipboard::Options::parse(options));
      case Family::render:
        return render_command::run(memory, render_command::RenderOptions::parse(options));
      case Family::file:
        return file_transfer::run(file_transfer::Options::parse(options));

      case Family::runtime:
        return runRuntime(memory, RuntimeOptions::parse(options));
      case Family::review:
        return review::run(memory, review::Options::parse(options));
      case Family::html:
        return html::run(memory, html::Options::parse(options));
      case Family::process:
      case Family::monitor:
        return monitor::run(memory, monitor::Options::parse(family, options));
      case Family::diagnostics:
        return diagnostics::run(memory, DiagnosticsOptions::parse(options));
      case Family::api:
        return api::run(memory, options);
      case Family::history:
        return history::run(memory, HistoryOptions::parse(options));
      case Family::project:
        return project_setup::run(memory, project_setup::Options::parse(options));
      case Family::repository:
        return repository::run(memory, RepositoryOptions::parse(options));
      case Family::machine:
        return runMachineCommand(memory, options);
      case Family::cli:
        return runCliCommand(options);
      case Family::completions:
        return runCompletionsCommand(memory, options);
      case Family::gui:
        return runWindowCommand(memory, options, true);
      case Family::hook:
        return runHook(memory, HookOptions::parse(options), process_environment);
      case Family::integration:
        return runIntegration(memory, IntegrationOptions::parse(options));
      case Family::client:
      case Family::sidebar:
      case Family::workspace_list:
      case Family::layout:
      case Family::notification:
      case Family::command:
      case Family::config:
        return runWindow(family, options);
      case Family::plugin:
        runPlugin(memory, PluginOptions::parse(options), process_environment);
        return 0;
      case Family::proxy: {
        if (!options.empty() && std::string_view{options.front()} == "watch") {
          auto parsed = RuntimeOptions::parse(options);

          parsed.proxy_only = true;
          return runRuntime(memory, parsed);
        }

        SynchronizedAllocator synchronized{memory};
        MemoryAdapter synchronized_memory{synchronized};
        ConcurrentMemory& shared = synchronized_memory;

        return runProxyTrust(shared, ProxyTrustOptions::parse(options), process_environment);
      }
      case Family::server:
        return runServerCommand(memory, words);
      case Family::workspace:
        return runWorkspace(memory, options);
      case Family::tab:
        return sessions::tab(memory, sessions::TabOptions::parse(options));
      case Family::worktree:
        return sessions::worktree(memory, sessions::WorktreeOptions::parse(options));
      // A window performs it: its words were read as a routed command before any family's.
      case Family::edit:
      case Family::count:
        break;
      }

      return unavailable(familyName(family));
    }

    int run(std::span<char* const> words);

    int runResolved(std::span<char* const> words) {
      try {
        return run(words);
      } catch (const std::invalid_argument& error) {
        const auto reference = helpReference(words);

        std::println(stderr, "telar: {}; see `{}`", error.what(), reference.cStr());
        return 1;
      }
    }

    int run(std::span<char* const> words) {
      if (const auto topic = findHelp(words)) {
        const auto text = helpText(*topic).valueOr(helpText({}).valueOr(""));

        [[tbc::unsafe("fwrite reads the text's own size bytes into stdout, the process's standard output")]] {
#pragma clang unsafe_buffer_usage begin
          static_cast<void>(std::fwrite(text.data(), 1, text.size(), stdout));
#pragma clang unsafe_buffer_usage end
        }

        return 0;
      }

      if (!words.empty() && (std::string_view{words.front()} == "--machine" || std::string_view{words.front()}.starts_with("--machine="))) {
        return dispatchMachine(words, runResolved);
      }

      if (!words.empty() && std::string_view{words.front()} == "dispatch-argv") {
        // The decoded words outlive the command they run.
        SystemAllocator system;
        BudgetAllocator budget{system, memory_budget};
        MemoryAdapter budget_memory{budget};

        return dispatchArguments(budget_memory, words.subspan(1), runResolved);
      }

      if (const auto routed = RoutedOptions::parse(words)) {
        return runRouted(*routed);
      }

      if (words.empty()) {
        SystemAllocator system;
        BudgetAllocator budget{system, memory_budget};
        MemoryAdapter budget_memory{budget};
        Memory& memory = budget_memory;

        return runWindowCommand(memory, words, false);
      }

      const std::string_view first = words.front();
      if (first == "--version" || first == "-V") {
        std::println("telar {}", version);
        return 0;
      }

      if (first == "--skill") {
        return printSkill(words);
      }

      SystemAllocator system;
      BudgetAllocator budget{system, memory_budget};
      MemoryAdapter budget_memory{budget};
      Memory& memory = budget_memory;

      // The GUI runs plugin actions through `telar plugin-worker`; the worker lives in the runtime.
      if (first == "plugin-worker") {
        execRuntime(memory, words);
      }

      if (first == "share-ports") {
        return runSharePorts(memory, words.subspan(1));
      }

      const auto family = parseFamily(first);
      if (!family) {
        return runWindowCommand(memory, words, false);
      }

      return runFamily(memory, *family, words);
    }

    // Prints the failure that ended a command on stderr, as each kind of failure reads.
    void reportFailure(const std::exception& error, std::span<char* const> words) {
      if (dynamic_cast<const std::invalid_argument*>(&error) != nullptr) {
        const auto reference = helpReference(words);

        std::println(stderr, "telar: {}; see `{}`", error.what(), reference.cStr());
      } else if (dynamic_cast<const CommandError*>(&error) != nullptr) {
        std::println(stderr, "error: {}", error.what());
      } else if (const auto* system = dynamic_cast<const SystemError*>(&error)) {
        std::println(stderr, "telar: {}: {}", error.what(), std::system_category().message(system->code()));
      } else {
        std::println(stderr, "telar: {}", error.what());
      }
    }

  }
}

auto main(int argc, char** argv) -> int {
  using namespace telar;
  using namespace telar::runtime;

  // main receives its arguments as the C array and count the C runtime gives it.
#pragma clang unsafe_buffer_usage begin
  const std::span<char* const> words = std::span<char* const>{argv, static_cast<std::size_t>(argc)}.subspan(argc > 0 ? 1 : 0);
#pragma clang unsafe_buffer_usage end

  try {
    return cli::run(words);
  } catch (const std::exception& error) {
    try {
      cli::reportFailure(error, words);
    } catch (const std::exception&) {
      // stderr refused the report too, and nothing is left to tell it to.
      return 1;
    }
  }

  return 1;
}
