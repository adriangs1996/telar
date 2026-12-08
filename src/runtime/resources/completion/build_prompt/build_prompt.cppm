export module telar.runtime.resources.completion.build_prompt;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.completion.suggestions.generator;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.client;
import telar.wire.editor;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::completion {

  // Builds the prompt of a suggestion from what a terminal shows, and passes the request to the
  // suggestions' worker (SuggestCommand). A suggestion that cannot be asked is answered here.
  struct BuildPrompt {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::SuggestCommand>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::panes::Screens>, dispatch::Calls<ConcurrentMemory>, dispatch::Passes<telar::SuggestCommand>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // The screen a suggestion reads: its last rows, as much of them as a prompt keeps.
    static constexpr std::size_t screen_bytes = 4096;
    static constexpr std::uint16_t screen_rows = 24;

    template <typename Pass>
    [[tbc::generic]] inline static void run(resources::panes::Screens& screens, ConcurrentMemory& memory, Pass& pass, state::memory::ClientSession& client, const telar::SuggestCommand& request) {
      if (!pass.available()) {
        client.connection.send(CommandSuggestion{.request_id = request.request_id, .status = SuggestionStatus::unavailable});
        return;
      }

      try {
        const auto read = screens.read(request.pane_id, memory, screen_bytes, screen_rows, [&](std::string_view cwd, std::string_view screen) {
          pass(client, request, RequestContext{.prompt = suggestions::suggestionPrompt(memory, {.cwd = cwd, .screen = screen, .request = request.text})});
        });

        if (read) {
          return;
        }
      } catch (const RequestError&) {   // NOLINT(bugprone-empty-catch): a pane gone or unreadable is a suggestion that failed, answered below
      } catch (const std::bad_alloc&) { // NOLINT(bugprone-empty-catch): so is a screen too large to read
      }

      client.connection.send(CommandSuggestion{.request_id = request.request_id, .status = SuggestionStatus::failed});
    }
  };

}
