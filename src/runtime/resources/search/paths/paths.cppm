module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.search.paths;

import std;
import telar.runtime.dispatch;
import telar.tbc;
import telar.runtime.workers.request_worker;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.runtime.terminal.control;
import telar.runtime.resources.search.paths.path_index;
import telar.base.memory.allocators;
import telar.runtime.state.memory.clients;
import telar.runtime.host.event_loop;
import telar.runtime.host.signals;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/path_service.cppm
export {
  namespace telar::runtime::resources::search {

    // Kept whole: tests instantiate it with their own fake Index and Memory (path_service_test's GatedPathIndex).
    template <ConcurrentAllocator Memory, typename Index = resources::search::paths::PathIndex>
      requires resources::search::paths::PathSearchIndex<Index, Memory>
    class [[tbc::generic]] Paths {
    public:
      // Its slots, which the loop fills and its index's threads answer.
      static constexpr std::string_view owner = "search";
      static constexpr dispatch::Place place = dispatch::Place::memory;

      inline explicit Paths(Memory& memory)
          : memory_(memory),
            slots_() {}

      inline ~Paths() {
        stop();
      }

      Paths(const Paths&) = delete;
      Paths& operator=(const Paths&) = delete;
      Paths(Paths&&) = delete;
      Paths& operator=(Paths&&) = delete;

      inline void stop() noexcept {
        for (auto& slot : slots_.viewMut()) {
          if (slot) {
            slot.getMut().index.stop();
          }
        }
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return completion_.descriptor();
      }

      inline void submit(std::uint64_t client, const FindPaths& request) {
        auto& slot = acquire(client);

        slot.used = ++clock_;
        slot.rebuild |= request.refresh || slot.wanted.root.view() != request.root;
        slot.wanted.assign(request);
        slot.pending = true;
        advance(slot);
      }

      template <typename Reply>
      inline bool tryQuery(std::uint64_t client, const FindPaths& request, Reply& reply) {
        auto* slot = findMut(client);
        if (slot == nullptr || slot->building || slot->querying || slot->rebuild || !slot->index.canQueryInline(request)) {
          return false;
        }

        slot->used = ++clock_;
        slot->wanted.assign(request);
        slot->index.queryPublished(request, reply);
        return true;
      }

      template <typename Consumer>
      inline void collect(const Consumer& consume) {
        completion_.drain();
        for (auto& owned : slots_.viewMut()) {
          if (!owned) {
            continue;
          }

          auto& slot = owned.getMut();

          // Each completion captures the slot's fields it changes, apart from the worker it is handed
          // to, as a Rust 2021 closure captures disjoint fields.
          slot.build_worker.collect([&building = slot.building, &pending = slot.pending, &answered_partial = slot.answered_partial, &querying = slot.querying](bool) {
            building = false;
            pending |= answered_partial && !querying;
          });

          slot.query_worker.collect([&querying = slot.querying, &answered_partial = slot.answered_partial, &pending = slot.pending, &index = std::as_const(slot.index), rebuild = slot.rebuild, abandoned = slot.abandoned, client = slot.client, &consume](const resources::search::paths::PathQueryTask<Memory, Index>::Result& result) {
            querying = false;
            answered_partial = !result.complete;
            if (!result.complete && index.complete() && !rebuild) {
              pending = true;
            }

            if (!abandoned) {
              consume(client, ClientTag::find_paths, result.payload);
            }
          });

          if (slot.abandoned) {
            if (!slot.building && !slot.querying) {
              owned.reset();
            }
          } else {
            advance(slot);
          }
        }
      }

      inline void cancel(std::uint64_t client) noexcept {
        for (auto& slot : slots_.viewMut()) {
          if (!slot || slot->client != client) {
            continue;
          }

          slot.getMut().abandoned = true;
          slot.getMut().index.stop();
          completion_.notify();
          return;
        }
      }

    private:
      struct Slot {
        inline explicit Slot(Memory& memory, CompletionSignal& completion, std::uint64_t owner)
            : client(owner),
              index(memory),
              build_worker(&completion, std::in_place, index),
              query_worker(&completion, std::in_place, memory, index) {}

        // The workers keep the slot's index, so the slot stays where it was built.
        Slot(const Slot&) = delete;
        Slot& operator=(const Slot&) = delete;
        Slot(Slot&&) = delete;
        Slot& operator=(Slot&&) = delete;
        ~Slot() = default;

        std::uint64_t client;
        std::uint64_t used = 0;
        resources::search::paths::OwnedPathQuery wanted;
        bool pending = false;
        bool rebuild = false;
        bool building = false;
        bool querying = false;
        bool answered_partial = false;
        bool abandoned = false;
        Index index;
        tbc::val_self<ObservationWorker<resources::search::paths::PathBuildTask<Index>>> build_worker;
        tbc::val_self<ObservationWorker<resources::search::paths::PathQueryTask<Memory, Index>>> query_worker;
      };

      inline Slot* findMut(std::uint64_t client) noexcept {
        for (auto& slot : slots_.viewMut()) {
          if (slot && !slot->abandoned && slot->client == client) {
            return &slot.getMut();
          }
        }

        return nullptr;
      }

      inline Slot& acquire(std::uint64_t client) {
        if (auto* slot = findMut(client)) {
          return *slot;
        }

        ds::Box<Slot, Memory>* selected = nullptr;

        for (auto& slot : slots_.viewMut()) {
          if (!slot) {
            selected = &slot;
            break;
          }

          if (!slot->building && !slot->querying && (selected == nullptr || slot->used < (*selected)->used)) {
            selected = &slot;
          }
        }

        if (selected == nullptr) {
          throw RequestError{FailureCode::resource_limit, "Every path picker slot is busy"};
        }

        selected->reset();
        *selected = ds::makeBox<Slot>(memory_, memory_, completion_, client);
        return selected->getMut();
      }

      inline static void advance(Slot& slot) {
        if (slot.rebuild) {
          if (slot.building || slot.querying) {
            slot.index.stop();
            return;
          }

          slot.index.reset(slot.wanted.root.view());
          slot.rebuild = false;
          slot.answered_partial = false;
          slot.building = slot.build_worker.submit(true);
        }

        if (slot.pending && !slot.querying) {
          slot.querying = slot.query_worker.submit(slot.wanted);
          slot.pending = !slot.querying;
        }
      }

      Memory& memory_;
      CompletionSignal completion_;
      ds::Array<ds::Box<Slot, Memory>, 4> slots_;
      std::uint64_t clock_ = 0;
    };

    template <ConcurrentAllocator Memory>
    Paths(Memory& memory) -> Paths<Memory>;

  }
}
