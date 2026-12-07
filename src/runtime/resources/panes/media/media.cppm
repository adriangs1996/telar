module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.panes.media;

import std;
import telar.runtime.dispatch;
import telar.tbc;

import telar.runtime.history.event;
import telar.runtime.workers.request_worker;

import telar.runtime.resources.history;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.wire.nvim;
import telar.wire.files;
import telar.runtime.terminal.kitty;
import telar.runtime.terminal.control;
#if (TELAR_DIAGNOSTICS)
#endif

import telar.runtime.agents.description_generator;

import telar.runtime.terminal.graphics.synchronizer;
import telar.runtime.resources.panes;

import telar.config.core;
import telar.base.memory.allocators;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.terminal.graphics.pane_media;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.host.event_loop;
import telar.runtime.terminal.graphics_storage;
import telar.runtime.transport.connection;
import telar.base.diagnostics;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/media_service.cppm
export {
  namespace telar::runtime {

    // Decodes pane media on a worker. The model, the clients and the pane service are lent to each call.
    template <EventLoop Poller, typename Limits, HistoryEventSink History = DiscardedHistory>
    class [[tbc::generic]] MediaService {
      using Processor = MediaProcessor;
      using Panes = resources::Panes<Poller, History>;

    public:
      explicit MediaService(tbc::mut_a<Poller> poller, tbc::mut_a<Limits> limits);

      void start(RuntimeModel& model, const Clients& clients, Panes& service);

      void collect(RuntimeModel& model, Clients& clients, Panes& service);

      void updateReadInterest(PaneRef<TerminalBody> pane);

      void finish(RuntimeModel& model) noexcept;

      int descriptor() const noexcept;

    private:
      static bool wanted(const Clients& clients, std::uint64_t pane, ImageKey key, bool shared) noexcept;

      // The request shares the model's retired media, and so what that media keeps: region `a`.
      static void enqueueRetired(tbc::mut_a<RuntimeModel> model, tbc::mut_a<typename Processor::Request> request) noexcept;

      void apply(RuntimeModel& model, Clients& clients, Panes& service, const Processor::Result& result);

      static void stageTransfers(Clients& clients, [[maybe_unused]] diagnostics::RuntimeCounters& metrics, std::uint64_t pane, const GraphicsStorage<MediaAllocator<ConcurrentMemory>>& storage);

      void reportLimits(const GraphicsLimits& graphics, MediaTerminal& terminal);

      // Each client attached to the pane is sent the pane's images whole again.
      static void requestGraphicsSnapshots(std::span<ClientSession* const> clients, std::uint64_t pane) {
        for (auto* client : clients) {
          if (auto* attachment = client == nullptr ? nullptr : client->attachmentMut(pane)) {
            attachment->graphics.requestSnapshot();
          }
        }
      }

      tbc::mut_a<Poller> poller_;
      tbc::mut_a<Limits> limits_;
      ObservationWorker<Processor> worker_;
      std::size_t next_slot_ = 0;
      bool pending_ = false;
    };

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline MediaService<Poller, Limits, History>::MediaService(tbc::mut_a<Poller> poller, tbc::mut_a<Limits> limits)
        : poller_(poller),
          limits_(limits),
          worker_(std::in_place) {}

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::start(RuntimeModel& model, const Clients& clients, Panes& service) {
      if (pending_) {
        return;
      }

      Processor::Request request;

      enqueueRetired(model, request);
      const auto panes = model.panes.items();

      for (std::size_t visited = 0; visited < panes.size() && request.count < request.entries.size(); ++visited) {
        const auto pane = asTerminal(panes[next_slot_++ % panes.size()]);
        if (!pane) {
          continue;
        }

        if (pane->body.media->failed()) {
          if (!pane->core.output_closed) {
            service.failOutput(*pane);
          }

          continue;
        }

        if (!pane->body.media->busy()) {
          pane->body.media->discardUnwantedTransfers([&](ImageKey key, bool shared) {
            return wanted(clients, pane->core.id, key, shared);
          });
        }

        if (pane->body.media->seal()) {
          request.entries.atMut(request.count++) = {.pane = pane->core.id, .generation = pane->core.generation, .media = pane->body.media};
        }

        updateReadInterest(*pane);
      }

      if (request.count != 0) {
        pending_ = worker_.submit(request);
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::collect(RuntimeModel& model, Clients& clients, Panes& service) {
      if (pending_) {
        worker_.collect([&](const Processor::Result& result) {
          apply(model, clients, service, result);
        });
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::updateReadInterest(PaneRef<TerminalBody> pane) {
      if (pane.core.output_closed) {
        return;
      }

      const bool paused = pane.body.terminal.hasPendingControl() || pane.body.media->holdsRead(TerminalBody::read_buffer_size);
      if (paused != pane.core.read_paused) {
        poller_.readInterest(pane.body.process->descriptor(), Poller::template token<resources::panes::Pty>(pane.core.event_identity), !paused);
        pane.core.read_paused = paused;
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::finish(RuntimeModel& model) noexcept {
      for (auto* stored : model.panes.items()) {
        const auto pane = asTerminal(stored); // NOLINT(misc-const-correctness): the pane's media is cancelled through its shared handle, a mutation tbc sees through the pane
        if (pane) {
          pane->body.media->cancel();
        }
      }

      for (auto media = model.retired_media; media; media = media->retiredNextMut()) {
        media->cancel();
      }

      for (;;) {
        worker_.wait([&](const Processor::Result& result) {
          pending_ = false;
          for (const auto& entry : std::span{result.entries}.first(result.count)) {
            entry.media->complete();
          }
        });

        Processor::Request request;

        enqueueRetired(model, request);
        for (auto* stored : model.panes.items()) {
          const auto pane = asTerminal(stored); // NOLINT(misc-const-correctness): the pane's media is sealed through its shared handle, a mutation tbc sees through the pane

          if (request.count == request.entries.size()) {
            break;
          }

          if (pane && pane->body.media->seal()) {
            request.entries.atMut(request.count++) = {.pane = pane->core.id, .generation = pane->core.generation, .media = pane->body.media};
          }
        }

        if (request.count == 0) {
          return;
        }

        pending_ = worker_.submit(request);
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline int MediaService<Poller, Limits, History>::descriptor() const noexcept {
      return worker_.descriptor();
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline bool MediaService<Poller, Limits, History>::wanted(const Clients& clients, std::uint64_t pane, ImageKey key, bool shared) noexcept {
      return std::ranges::any_of(clients.items(), [&](const ClientSession* client) {
        const auto* attachment = client == nullptr ? nullptr : client->attachment(pane);

        return attachment != nullptr && attachment->graphics.wantsImage(key, shared);
      });
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::enqueueRetired(tbc::mut_a<RuntimeModel> model, tbc::mut_a<Processor::Request> request) noexcept {
      auto* link = &model.retired_media;

      while (*link && request.count < request.entries.size()) {
        auto& media = **link;
        if (media.idle()) {
          auto next = std::move(media.retiredNextMut());

          *link = std::move(next);
          --model.retired_media_count;
          continue;
        }

        if (media.seal()) {
          request.entries.atMut(request.count++).media = *link;
        }

        link = &media.retiredNextMut();
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::apply(RuntimeModel& model, Clients& clients, Panes& service, const Processor::Result& result) {
      pending_ = false;
      for (const auto& entry : std::span{result.entries}.first(result.count)) {
        entry.media->complete();
        TELAR_DIAGNOSTIC(model.metrics.media.merge(entry.metrics));
      }

      for (const auto& entry : std::span{result.entries}.first(result.count)) {
        const auto pane = asTerminal(findPane(model.panes, {.id = entry.pane, .generation = entry.generation}));
        if (!pane) {
          continue;
        }

        if (entry.media->failed()) {
          service.failOutput(*pane);
          continue;
        }

        if (entry.reset) {
          requestGraphicsSnapshots(clients.items(), pane->core.id);
        }

        if (auto* terminal = pane->body.media->terminal()) {
          reportLimits(model.graphics_limits, *terminal);
          stageTransfers(clients, model.metrics, pane->core.id, terminal->graphics());
        }

        if (!pane->core.output_closed) {
          service.flushInput(*pane);
        }

        updateReadInterest(*pane);
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::stageTransfers(Clients& clients, [[maybe_unused]] diagnostics::RuntimeCounters& metrics, std::uint64_t pane, const GraphicsStorage<MediaAllocator<ConcurrentMemory>>& storage) {
      if (storage.revision() == 0) {
        return;
      }

      for (auto* client : clients.items()) {
        if (auto* attachment = client == nullptr ? nullptr : client->attachmentMut(pane)) {
          attachment->graphics.stageAtMediaBoundary(storage);
          TELAR_DIAGNOSTIC(metrics.graphics.merge(attachment->graphics.takeCounters()));
        }
      }
    }

    template <EventLoop Poller, typename Limits, HistoryEventSink History>
    inline void MediaService<Poller, Limits, History>::reportLimits(const GraphicsLimits& graphics, MediaTerminal& terminal) {
      auto& storage = terminal.graphicsMut();
      if (const auto images = storage.takeTrimmedImages()) {
        limits_.report(LimitReach{.name = "graphics.images_per_screen", .noun = "images", .value = graphics_image_count, .requested = images});
      }

      if (const auto placements = storage.takeTrimmedPlacements()) {
        limits_.report(LimitReach{.name = "graphics.placements_per_screen", .noun = "placements", .value = graphics_placement_count, .requested = placements});
      }

      const auto uploads = terminal.takeUploadLimits();
      if (uploads.chunks) {
        limits_.report(LimitReach{.name = "graphics.max_chunks_per_image", .noun = "chunks", .value = GraphicsLimits::maximum_chunks_per_image});
      }

      if (uploads.bytes) {
        limits_.report(LimitReach{.name = "graphics.max_image_bytes_per_screen", .noun = "bytes", .value = graphics.screenBytes()});
      }
    }

  }
}

export namespace telar::runtime::resources::panes {

  // The media worker answered.
  struct MediaProcessed {};

  // The media as the panes' entries call it, with the model, the clients and the panes the
  // composition binds.
  template <typename Media, typename Panes>
  struct [[tbc::generic]] MediaWork {
    tbc::mut_a<Media> media;
    tbc::mut_a<RuntimeModel> model;
    tbc::mut_a<state::memory::Clients> clients;
    tbc::mut_a<Panes> panes;

    inline void collect() {
      media.collect(model, clients, panes);
    }

    inline void start() {
      media.start(model, clients, panes);
    }

    // How much more a terminal reads follows what its clients took of its frames.
    inline void updateReadInterest(PaneRef<TerminalBody> pane) {
      media.updateReadInterest(pane);
    }
  };

}
