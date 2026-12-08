module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.server.worker_lane;

import std;
import telar.runtime.dispatch;
import telar.runtime.dispatch.entry_table;
import telar.tbc;
import telar.runtime.workers.background_executor;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.base.memory.allocators;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/worker_lane.cppm
export {
  namespace telar::runtime {

    // Runs the entry of the request `payload` encodes on `resource`, which lends what the entry
    // declared; false when no entry of the workers runs there. Kept here: the resource is any of
    // the workers'.
    template <typename Resource>
    [[tbc::generic]] inline bool runWorkerEntry(Resource& resource, std::span<Byte> decode, std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      if (payload.empty()) {
        return false;
      }

      bool ran = false;
      const auto tag = static_cast<ClientTag>(payload.front());
      // A request the loop passed on is the workers' part of an entry of the loop.
      const auto find = [tag](const auto& run) {
        return dispatch::Entries::passed(tag, run) || dispatch::Entries::request(tag, run);
      };

      find([&]<typename Entry, typename Message> {
        if constexpr (Entry::thread == dispatch::Thread::workers && Entry::template runs_with<Resource, const Message&, EncodedReply<ConcurrentMemory>&, const RequestContext&>) {
          DecodeStorage storage{decode};

          const auto message = Codec::decode<Message>(payload, storage);

          // An entry on a disk state returns its failure, which its request is answered with.
          if constexpr (std::is_void_v<decltype(Entry::run(resource, message, reply, context))>) {
            Entry::run(resource, message, reply, context);
          } else {
            dispatch::answer(Entry::run(resource, message, reply, context), message, reply);
          }

          ran = true;
        }
      });

      return ran;
    }

    // A worker's requests, decoded and run by their entries on the resource that lends what they
    // declared: the entry table picks the entry, so no tag is matched by hand.
    // Kept whole: the resource is any of the workers', which the pool names.
    template <typename Resource>
    class [[tbc::generic]] WorkerLane {
    public:
      inline WorkerLane(ConcurrentMemory& memory, Resource& resource, std::size_t decode_bytes)
          : resource_(resource),
            decode_(memory) {
        decode_.resize(decode_bytes);
      }

      inline void process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context = {}) {
        if (!runWorkerEntry(resource_, decode_.viewMut(), payload, reply, context)) {
          throw RequestError{FailureCode::invalid_request, "Not a request this worker answers"};
        }
      }

      // The worker's turns with no request, and its stop, are the resource's when it has them.
      inline void idle() noexcept
        requires requires(Resource& resource) { resource.idle(); }
      {
        resource_.idle();
      }

      inline void stop() noexcept
        requires requires(Resource& resource) { resource.stop(); }
      {
        resource_.stop();
      }

    private:
      Resource& resource_;
      ds::Vec<Byte, ConcurrentMemory> decode_;
    };

  }
}
