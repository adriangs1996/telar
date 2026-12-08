module;
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.clipboard;

import std;
import telar.runtime.dispatch;
import telar.tbc;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.vocabulary;
import telar.wire.clipboard;
import telar.wire.nvim;
import telar.wire.runtime;
import telar.platform.primitives;
import telar.runtime.terminal.control.clipboard;
import telar.runtime.transport.connection;
import telar.base.ds;
import telar.runtime.workers.request_worker;
import telar.wire.monitor;
import telar.runtime.terminal.control;
import telar.client;
import telar.clipboard;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/clipboard_service.cppm
export {
  namespace telar::runtime::resources {

    // Desktop clipboard routing between panes and their attached clients.
    class Clipboard {
    public:
      static bool eligible(const ClientSession& client, PaneRef<const TerminalBody> pane) noexcept;

      static void configure(const Clients& clients, PaneRef<TerminalBody> pane);

      static bool advance(Clients& clients, PaneRef<TerminalBody> pane, std::chrono::steady_clock::time_point now);

      static tbc::val_a<ds::Option<PaneRef<TerminalBody>>> complete(tbc::mut_a<PaneStore> panes, ClientSession& sender, const CompleteClipboardDesktop& completion);

      // An editor's reads go to the client that drives it, which Neovim answers for. Advances the
      // read under way: what was asked, what was settled and what was withdrawn reach the driver.
      static void advance(Clients& clients, PaneRef<NvimBody> pane, std::chrono::steady_clock::time_point now);

      // The driver's answer to an editor's read; false when it answers nothing asked of it.
      static bool completeEditor(tbc::mut_a<PaneStore> panes, ClientSession& sender, const CompleteClipboardDesktop& completion);

    private:
      static bool precedes(const ClientSession& candidate, const ClientSession& current, std::uint64_t pane) noexcept;
    };

  }
}

// Interface: runtime/runtime_clipboard_service.cppm
export {
  namespace telar::runtime::resources {

    class HostClipboardReader {
    public:
      using Request = bool;
      using Result = std::expected<clipboard::Content, clipboard::ReadError>;

      static Result observe(const Request& /*request*/) noexcept;

      void stop() noexcept;
    };

    // One bounded capture at a time. Pulling one chunk per request keeps a slow
    // consumer from filling the response queue or stalling terminal delivery.
    // Kept whole: tests instantiate it with their own fake Reader (runtime_clipboard_test's Reader).
    template <typename Reader = HostClipboardReader>
    class [[tbc::generic]] HostClipboard {
    public:
      static constexpr std::string_view owner = "clipboard";
      static constexpr dispatch::Place place = dispatch::Place::memory;

      using Clock = std::chrono::steady_clock;
      static constexpr auto transfer_timeout = std::chrono::seconds{30};

      // The reader is built in place on its worker from the arguments.
      template <typename... Arguments>
      inline explicit HostClipboard(Arguments&&... reader)
          : worker_(std::in_place, std::forward<Arguments>(reader)...) {}

      // A transfer whose owner left, closed or timed out ends before the request is weighed.
      inline void read(const Clients& clients, ClientSession& client, const ReadRuntimeClipboard& request) {
        expire(clients, Clock::now());

        if (request.transfer_id != 0) {
          if (pending_ || owner_ != client.id || generation_ != client.generation ||
              transfer_ != request.transfer_id || offset_ != request.offset) {
            throw RequestError{FailureCode::invalid_request, "Clipboard transfer is absent, expired or out of sequence"};
          }

          send(client, request.request_id);
          return;
        }

        if (pending_ || owner_ != 0 || !worker_.submit(true)) {
          throw RequestError{FailureCode::resource_limit, "A clipboard capture or transfer is already pending"};
        }

        owner_ = client.id;
        generation_ = client.generation;
        transfer_ = request.request_id;
        offset_ = 0;
        pending_ = true;
        expires_ = Clock::now() + transfer_timeout;
      }

      inline void collect(Clients& clients) {
        worker_.collect([&](Reader::Result& result) {
          pending_ = false;
          auto* client = clients.find(owner_);
          if (client == nullptr || client->generation != generation_ || client->connection.flags().closing || Clock::now() >= expires_) {
            clear();
            return;
          }

          try {
            if (!result) {
              const auto code = result.error() == clipboard::ReadError::content_too_large ? FailureCode::resource_limit : FailureCode::invalid_request;

              client->connection.send(RequestFailed{.request_id = transfer_, .code = code, .message = errorMessage(result.error())});
              clear();
              return;
            }

            content_ = std::move(*result);
            send(*client, transfer_);
          } catch (...) {
            clear();
            client->connection.closeImmediately();
          }
        });
      }

      inline void expire(const Clients& clients, Clock::time_point now) noexcept {
        if (!pending_ && owner_ != 0) {
          const auto* client = clients.find(owner_);
          if (now >= expires_ || client == nullptr || client->generation != generation_ || client->connection.flags().closing) {
            clear();
          }
        }
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

    private:
      inline static std::string_view errorMessage(clipboard::ReadError error) noexcept {
        if (error == clipboard::ReadError::content_too_large) {
          return "Clipboard exceeds clipboard.max_capture_bytes (33554432 bytes)";
        }

        return clipboard::errorMessage(error);
      }

      inline void send(ClientSession& client, std::uint64_t request) {
        const auto bytes = std::span<const Byte>{content_.bytes}.subspan(offset_);
        const auto part = bytes.first(std::min(bytes.size(), runtime_clipboard_chunk_bytes));

        client.connection.send(RuntimeClipboardChunk{.request_id = request, .transfer_id = transfer_, .offset = offset_, .total_bytes = content_.bytes.size(), .mime = content_.mime_type, .bytes = part});
        offset_ += part.size();
        if (offset_ == content_.bytes.size()) {
          clear();
        }
      }

      inline void clear() noexcept {
        // Captured bytes never enter history or checkpoints. Drop storage rather
        // than retaining a maximum-sized buffer between captures.
        content_ = {};
        owner_ = 0;
        generation_ = 0;
        transfer_ = 0;
        offset_ = 0;
      }

      ObservationWorker<Reader> worker_;
      clipboard::Content content_;
      std::uint64_t owner_ = 0;
      std::uint64_t generation_ = 0;
      std::uint64_t transfer_ = 0;
      std::size_t offset_ = 0;
      Clock::time_point expires_;
      bool pending_ = false;
    };

  }
}

export namespace telar::runtime::resources::clipboard {

  // The host's clipboard was read.
  struct ClipboardRead {};

}
