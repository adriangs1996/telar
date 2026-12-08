export module telar.runtime.resources.completion.deliver_words;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.completion.shell_words;
import telar.runtime.resources.completion.words;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.editor;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::completion {

  // Sends the words, and the specs, the completion's threads found to the client that asked. A
  // reply the wire refuses fails its request alone; a client that cannot take even that is let go.
  struct DeliverWords {
    using Triggers = dispatch::Triggers<dispatch::OnFinished<WordResult>, dispatch::OnFinished<ShellCompletionResult>>;
    using Announces = dispatch::Announces<state::memory::events::ClientUnreachable>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::Clients>, dispatch::Calls<ConcurrentMemory>>;

    template <typename Announce>
    [[tbc::generic]] inline static void run(resources::Clients& clients, ConcurrentMemory& memory, const WordResult& result, const Announce& announce) {
      auto* client = clients.find(result.client);
      if (client == nullptr) {
        return;
      }

      try {
        if (result.spec) {
          client->connection.send(CommandSpec{.request_id = result.request, .command = result.command, .state = result.spec_state, .digest = result.digest, .source = result.source, .expansion = result.expansion});
          return;
        }

        send(*client, memory, result.request, result.words.view(), result.truncated);
      } catch (const EncodingError& error) {
        fail(*client, RequestFailed{.request_id = result.request, .code = FailureCode::internal, .message = error.what()}, announce);
      } catch (...) {
        fail(*client, exhausted(result.request), announce);
      }
    }

    template <typename Announce>
    [[tbc::generic]] inline static void run(resources::Clients& clients, ConcurrentMemory& memory, const ShellCompletionResult& result, const Announce& announce) {
      shell(clients, memory, {.client = result.client, .request = result.request}, result.words.view(), result.truncated, announce);
    }

    // A shell's words, or none for a request let go to make room.
    template <typename Announce>
    [[tbc::generic]] inline static void shell(resources::Clients& clients, ConcurrentMemory& memory, ShellCompletionAsked asked, std::span<const ShellWord> found, bool truncated, const Announce& announce) {
      auto* client = clients.find(asked.client);
      if (client == nullptr) {
        return;
      }

      try {
        send(*client, memory, asked.request, found, truncated);
      } catch (...) {
        fail(*client, exhausted(asked.request), announce);
      }
    }

  private:
    static void send(state::memory::ClientSession& client, ConcurrentMemory& memory, std::uint64_t request, std::span<const Word> found, bool truncated);

    [[nodiscard]] static RequestFailed exhausted(std::uint64_t request) noexcept;

    template <typename Announce>
    [[tbc::generic]] inline static void fail(state::memory::ClientSession& client, const RequestFailed& failure, const Announce& announce) {
      if (!client.connection.trySend(failure)) {
        announce(state::memory::events::ClientUnreachable{.client = client.id});
      }
    }
  };

}
