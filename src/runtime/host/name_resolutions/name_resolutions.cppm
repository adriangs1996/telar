export module telar.runtime.host.name_resolutions;

import std;
import telar.sys.socket;
import telar.sys.process;
import telar.sys.posix;

import telar.platform.net;
import telar.runtime.host.signals;

import telar.base.text;
import telar.platform.error;
import telar.platform.primitives;
import telar.platform.thread;
import telar.base.ds;

// Interface: proxy/system_resolver.cppm
export {
  namespace telar::runtime {

    struct ResolutionSummary {
      std::size_t found = 0;
      int error = 0;
    };

    class SystemNameResolver {
    public:
      [[tbc::unchecked("hostname is a NUL-terminated string")]] static ResolutionSummary resolve(const char* hostname, std::span<NetworkAddress> addresses) noexcept;
    };

  }
}

// Interface: proxy/name_resolutions.cppm
export {
  namespace telar::runtime {

    template <typename Resolver>
    concept HostnameResolver = requires(const char* hostname, std::span<NetworkAddress> addresses) {
      { Resolver::resolve(hostname, addresses) } noexcept -> std::same_as<ResolutionSummary>;
    };

    // Kept whole: tests instantiate it with their own fake Resolver (proxy_resolution_test's BlockingNameResolver).
    template <HostnameResolver Resolver>
    class [[tbc::generic]] NameResolutions {
    public:
      static constexpr std::size_t capacity = 64;
      static constexpr std::size_t maximum_addresses = 32;

      struct Result {
        ds::Array<NetworkAddress, maximum_addresses> addresses;
        ResolutionSummary summary;
      };

    private:
      enum class Phase : std::uint8_t {
        free,
        resolving,
        resolved,
      };

      struct Row {
        Phase phase = Phase::free;
        ds::Array<char, ProxyHostname::maximum_bytes + 1> hostname{};
        std::size_t length = 0;
        std::size_t waiters = 0;
        Result result;
      };

      static constexpr std::size_t maximum_subscribers = 128;

      struct [[tbc::shared]] State {
        pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
        ds::Array<Row, capacity> rows;
        ds::Array<CompletionSignal*, maximum_subscribers> subscribers{};
      };

      class Lock {
      public:
        inline Lock() noexcept {
          [[tbc::unsafe("state.mutex is a static mutex PTHREAD_MUTEX_INITIALIZER initialized and nothing destroys, and this thread does not hold it yet: no Lock outlives its scope or nests in another")]] {
            ::pthread_mutex_lock(&state.mutex);
          }
        }

        inline ~Lock() {
          [[tbc::unsafe("this thread locked state.mutex in the constructor of this Lock, which neither moves nor copies")]] {
            ::pthread_mutex_unlock(&state.mutex);
          }
        }

        Lock(const Lock&) = delete;
        Lock& operator=(const Lock&) = delete;
        Lock(Lock&&) = delete;
        Lock& operator=(Lock&&) = delete;
      };

    public:
      class Ticket {
      public:
        inline ~Ticket() {
          reset();
        }

        Ticket(const Ticket&) = delete;
        Ticket& operator=(const Ticket&) = delete;

        inline Ticket(Ticket&& other) noexcept
            : index_(std::exchange(other.index_, capacity)) {}

        Ticket& operator=(Ticket&& other) noexcept {
          if (this != &other) {
            reset();
            index_ = std::exchange(other.index_, capacity);
          }

          return *this;
        }

        inline bool collect(Result& result) const noexcept {
          const Lock lock;

          if (index_ == capacity || state.rows[index_].phase != Phase::resolved) {
            return false;
          }

          const auto& stored = state.rows[index_].result;

          result.summary = stored.summary;
          if (stored.summary.error == 0) {
            std::copy_n(stored.addresses.begin(), std::min(stored.summary.found, maximum_addresses), result.addresses.dataMut());
          }

          return true;
        }

        inline void reset() noexcept {
          if (index_ == capacity) {
            return;
          }

          const Lock lock;
          auto& row = state.rows.atMut(std::exchange(index_, capacity));
          if (--row.waiters == 0 && row.phase == Phase::resolved) {
            row.phase = Phase::free;
          }
        }

      private:
        friend class NameResolutions;

        inline explicit Ticket(std::size_t index) noexcept
            : index_(index) {}

        std::size_t index_;
      };

      class Notifications {
      public:
        inline explicit Notifications(CompletionSignal& signal) {
          const Lock lock;
          const auto subscribers = state.subscribers.viewMut();
          const auto available = std::ranges::find(subscribers, nullptr);
          if (available == subscribers.end()) {
            throw SystemError{"Too many proxy resolver subscribers", ENOSPC};
          }

          *available = &signal;
          index_ = static_cast<std::size_t>(available - subscribers.begin());
        }

        inline ~Notifications() {
          const Lock lock;

          state.subscribers.atMut(index_) = nullptr;
        }

        Notifications(const Notifications&) = delete;
        Notifications& operator=(const Notifications&) = delete;
        Notifications(Notifications&&) = delete;
        Notifications& operator=(Notifications&&) = delete;

      private:
        std::size_t index_ = 0;
      };

      inline static ds::Option<Ticket> request(std::string_view hostname) noexcept {
        if (!ProxyHostname::validTarget(hostname)) {
          return ds::none;
        }

        const Lock lock;
        ds::Option<std::size_t> available;

        for (std::size_t index = 0; index < state.rows.size(); ++index) {
          auto& row = state.rows.atMut(index);
          if (row.phase == Phase::free) {
            if (!available) {
              available = index;
            }
          } else if (asciiEqualIgnoreCase(hostname, std::string_view{row.hostname.data(), row.length})) {
            ++row.waiters;
            return Ticket{index};
          }
        }

        if (!available) {
          return ds::none;
        }

        auto& row = state.rows.atMut(*available);

        row.phase = Phase::resolving;
        row.length = hostname.size();
        std::copy(hostname.begin(), hostname.end(), row.hostname.dataMut());
        row.hostname.atMut(row.length) = '\0';
        row.waiters = 1;
        if (const auto error = start(row); error != 0) {
          row.result.summary = {.error = EAI_MEMORY};
          row.phase = Phase::resolved;
          notify();
        }

        return Ticket{*available};
      }

      inline static std::size_t pending() noexcept {
        const Lock lock;

        return std::ranges::count_if(state.rows, [](const auto& row) {
          return row.phase == Phase::resolving;
        });
      }

    private:
      // The thread is detached and takes the row it resolves, a row of the static state, which lives
      // as long as the process. While the row is resolving only the thread writes its result; the
      // others read it, under state.mutex, once the thread marked it resolved under the same mutex.
      inline static int start(Row& row) noexcept {
        pthread_attr_t attributes{};
        [[tbc::unsafe("pthread_attr_init initializes the attributes it is given")]] const int initialized = ::pthread_attr_init(&attributes);
        if (initialized != 0) {
          return initialized;
        }

        [[tbc::unsafe("attributes was initialized above and is destroyed once, after its last use; pthread_create writes the thread's id into thread and runs resolve, which is noexcept, on &row, a row of the static state that outlives any thread")]] {
          int error = ::pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
          if (error == 0) {
            error = ::pthread_attr_setstacksize(&attributes, worker_stack_bytes);
          }

          if (error == 0) {
            pthread_t thread{};

            error = ::pthread_create(&thread, &attributes, &resolve, &row);
          }

          ::pthread_attr_destroy(&attributes);
          return error;
        }
      }

      inline static void* resolve(void* context) noexcept {
        setThreadName("telar.proxy.dns");
        [[tbc::unsafe("start passes pthread_create &row, a Row of the static state, as the context it hands resolve")]] auto& row = *static_cast<Row*>(context);
#if TELAR_DEBUG
        const auto started = trace::now();
#endif
        [[tbc::unsafe("request wrote the hostname into row.hostname, one byte longer than its maximum, and a NUL after it")]] const auto summary = Resolver::resolve(row.hostname.data(), row.result.addresses.viewMut());
        const Lock lock;

        if (row.waiters == 0) {
          row.phase = Phase::free;
          return nullptr;
        }

        row.result.summary = summary;
        row.phase = Phase::resolved;
#if TELAR_DEBUG
        trace::record("proxy.resolveHostname", started, trace::now());
#endif
        notify();
        return nullptr;
      }

      inline static void notify() noexcept {
        for (auto* subscriber : state.subscribers) {
          if (subscriber != nullptr) {
            subscriber->notify();
          }
        }
      }

      static constexpr std::size_t worker_stack_bytes = std::size_t{512} * 1024;
      // Detached system resolver calls may outlive every proxy. Their rows have
      // process lifetime and never borrow a runtime allocator or service object.
      inline static constinit State state;
      static_assert(std::is_trivially_destructible_v<State>);
    };

  }
}
