module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.dispatch;

import std;
import telar.tbc;

import telar.base.diagnostics;
import telar.base.ds;
import telar.base.text.json;
import telar.platform.error;
import telar.platform.primitives;
import telar.vocabulary;
import telar.wire.runtime;
import telar.wire.vocabulary;

// The vocabulary an entry declares itself with and the table that runs every entry. An entry is
// anything that runs code of a resource: what triggers it, on which thread, and what state it
// borrows. Everything here is resolved at compile time: a tag or token picks a type, and the type
// picks the function, as the switch it replaces did. Nothing here names a resource.
export namespace telar::runtime::dispatch {

  // Where an entry runs. The loop owns the memory state; the workers and the history worker own
  // the disk state they were given, and reply through the loop.
  enum class Thread : std::uint8_t {
    loop,
    workers,
    history,
  };

  // Where a state lives, which decides the threads that may borrow it: memory dies with the
  // process and is the loop's, disk survives a restart and does I/O, off the loop.
  enum class Place : std::uint8_t {
    memory,
    disk,
    // State that synchronizes itself, which any thread borrows (a [[tbc::sync]] class).
    shared,
  };

  // How an operation of a disk state failed, in its signature (DiskResult) rather than thrown:
  // the code and the text its request is answered with, copied, so that it borrows nothing.
  class DiskError {
  public:
    DiskError(FailureCode code, std::string_view message) noexcept;

    [[nodiscard]] FailureCode code() const noexcept;
    [[nodiscard]] std::string_view message() const noexcept;

  private:
    static constexpr std::size_t maximum_message = 160;

    FailureCode code_;
    std::uint8_t length_ = 0;
    ds::Array<char, maximum_message> text_{};
  };

  template <typename Value = void>
  using DiskResult = std::expected<Value, DiskError>;

  // Runs `operation`, the work of a disk state, and returns what it threw as its failure, so
  // that nothing it meets leaves as an exception: a refused request keeps its code, a malformed
  // text is the request's, and memory running out is the request's budget.
  template <typename Operation>
  [[tbc::generic]] inline auto onDisk(Operation&& operation) noexcept -> DiskResult<std::invoke_result_t<Operation>> {
    try {
      if constexpr (std::is_void_v<std::invoke_result_t<Operation>>) {
        std::forward<Operation>(operation)();
        return {};
      } else {
        return std::forward<Operation>(operation)();
      }
    } catch (const RequestError& error) {
      return std::unexpected{DiskError{error.code(), error.what()}};
    } catch (const SystemError& error) {
      return std::unexpected{DiskError{FailureCode::internal, error.what()}};
    } catch (const JsonError& error) {
      return std::unexpected{DiskError{FailureCode::invalid_request, error.what()}};
    } catch (const std::bad_alloc&) {
      return std::unexpected{DiskError{FailureCode::resource_limit, "Background request exceeded its memory budget"}};
    } catch (...) {
      return std::unexpected{DiskError{FailureCode::internal, "Disk operation failed"}};
    }
  }

  // Answers `request` with the failure `done` reports, if it reports one: what an entry on a
  // disk state returns.
  template <typename Message, typename Reply>
  [[tbc::generic]] inline void answer(const DiskResult<>& done, const Message& request, Reply& reply) {
    if (!done) {
      reply.send(RequestFailed{.request_id = request.request_id, .code = done.error().code(), .message = done.error().message()});
    }
  }

  // ---- Triggers: what runs an entry. Every one starts with On.

  // A request whose client becomes a control client when it is its first one: it classifies an
  // undecided client and authorizes nothing.
  template <typename Message>
  struct Control {
    using Type = Message;
  };

  // A client sends one of these messages of lib/wire.
  template <typename... Messages>
  struct OnRequest {};

  // An entry of the loop that took one of these requests passed it on, now or later, to the
  // workers: their part runs there, after the loop's.
  template <typename... Requests>
  struct OnPassed {};

  // A descriptor of this source has data, or room to write.
  template <typename Source>
  struct OnReadable {};

  // The process received this signal.
  template <int Signal>
  struct OnSignal {};

  // When on each wake periodic work runs: what the workers and the panes gathered first, then
  // what follows from it, then what settles once all of it did (panes that exited let go, the
  // workers given their next job), then what reaches the clients, the clients served, and last
  // what starts for the next wake.
  enum class Phase : std::uint8_t {
    gather,
    refresh,
    settle,
    deliver,
    serve,
    start,
  };

  // Periodic work, at most this far apart, in its phase of every wake. The loop sleeps until the
  // nearest one, or until the soonest an entry's run returns.
  template <std::int64_t Milliseconds, Phase When = Phase::refresh>
  struct OnInterval {};

  // The interval of the work every wake runs: the loop wakes at least this often for it.
  inline constexpr std::int64_t each_wake_ms = 100;

  // The requests clients send, each run by its entry: lent to what reads a client's frames.
  struct Requests {};

  // A job of another thread finished with this result. The entry that reads the worker's
  // descriptor announces each result, which reaches these entries as an event does.
  template <typename Result>
  struct OnFinished {};

  // Another resource announced this fact.
  template <typename Event>
  struct OnEvent {};

  // Dispatch's own source: a worker finished, and what it answered goes back to the clients that
  // asked. No entry reads it; the loop delivers it.
  struct Finished {};

  // The triggers of one entry; an entry may have several.
  template <typename... List>
  struct Triggers {};

  // The facts an entry announces, past tense.
  template <typename... Events>
  struct Announces {};

  // ---- Access: the state an entry borrows. It receives only what it declares.

  // Only an entry of the resource that owns `State` (`State::owner`) may write it.
  template <typename Written>
  struct Writes {
    static constexpr bool writes = true;
    using State = Written;
  };

  template <typename State>
  struct Reads {};

  // Passes a request the loop took on to the entry of the workers that runs it (OnPassed): lent
  // as a callable of the client's session and the request.
  template <typename Request>
  struct Passes {
    static constexpr bool passes = true;
  };

  // Another resource's public interface, `resources/<r>/<r>.cppm`, called for an answer.
  template <typename Resource>
  struct Calls {
    static constexpr bool calls = true;
    using Callee = Resource;
  };

  // Counters for diagnostics alone, which any entry of the loop adds to: no resource owns them,
  // and nothing decides on what they hold.
  template <typename Counters>
  struct Counts {
    static constexpr bool counts = true;
  };

  // A resource the composition builds over types it picks, such as the event loop a test fakes:
  // `Calls<Of<R>>` names the template, and the world lends the one instance it built. The entry
  // that borrows it runs as a template over it.
  template <template <typename...> typename Resource>
  struct Of {};

  // The workers' queues: lent to let go of what a client that left still waits for there.
  struct Workers {};

  // The session of the client that sent the request, which its entry may write (a subscription).
  template <typename Session>
  struct RequestingClient {};

  // The grants an entry borrows for one run, in the order its run takes them: Writes<T> as T&,
  // Reads<T> as const T&, Calls<R> as R&, Counts<C> as C&, Passes<M> as a callable, RequestingClient<S> as S&. The world that owns every
  // state lends each (`world.template lend<Grant>()`) as an argument of its own, so the borrows
  // are distinct inputs, as a Rust struct of borrows is destructured.
  template <typename... Grants>
  struct Access {};

  // ---- Reading a declaration.

  namespace detail {

    template <typename List>
    struct Lists {
      using Messages = std::tuple<>;
      using Passed = std::tuple<>;
      using Sources = std::tuple<>;
      using Events = std::tuple<>;
      using Signals = std::tuple<>;
      static constexpr std::int64_t interval = 0;
      static constexpr Phase phase = Phase::refresh;
    };

    template <typename Message>
    struct Requested {
      using Type = Message;
      static constexpr bool control = false;
    };

    template <typename Message>
    struct Requested<Control<Message>> {
      using Type = Message;
      static constexpr bool control = true;
    };

    template <typename Trigger>
    struct Of {
      using Messages = std::tuple<>;
      using Passed = std::tuple<>;
      using Sources = std::tuple<>;
      using Events = std::tuple<>;
      using Signals = std::tuple<>;
      static constexpr std::int64_t interval = 0;
      static constexpr Phase phase = Phase::gather;
    };

    template <typename... Requests>
    struct Of<OnRequest<Requests...>> : Of<void> {
      using Messages = std::tuple<Requested<Requests>...>;
    };

    template <typename... Requests>
    struct Of<OnPassed<Requests...>> : Of<void> {
      using Passed = std::tuple<Requested<Requests>...>;
    };

    template <typename Source>
    struct Of<OnReadable<Source>> : Of<void> {
      using Sources = std::tuple<Source>;
    };

    template <typename Event>
    struct Of<OnEvent<Event>> : Of<void> {
      using Events = std::tuple<Event>;
    };

    template <typename Result>
    struct Of<OnFinished<Result>> : Of<void> {
      using Events = std::tuple<Result>;
    };

    template <int Signal>
    struct Of<OnSignal<Signal>> : Of<void> {
      using Signals = std::tuple<std::integral_constant<int, Signal>>;
    };

    template <std::int64_t Milliseconds, Phase When>
    struct Of<OnInterval<Milliseconds, When>> : Of<void> {
      static constexpr std::int64_t interval = Milliseconds;
      static constexpr Phase phase = When;
    };

    template <typename... Tuples>
    using Joined = decltype(std::tuple_cat(std::declval<Tuples>()...));

    template <typename... List>
    struct Lists<Triggers<List...>> {
      using Messages = Joined<typename Of<List>::Messages...>;
      using Passed = Joined<typename Of<List>::Passed...>;
      using Sources = Joined<typename Of<List>::Sources...>;
      using Events = Joined<typename Of<List>::Events...>;
      using Signals = Joined<typename Of<List>::Signals...>;
      static constexpr std::int64_t interval = std::max({std::int64_t{0}, Of<List>::interval...});
      // An entry has one interval: the phase is its.
      static constexpr Phase phase = std::max({Phase::gather, Of<List>::phase...});
    };

    template <typename Grants>
    struct Granted;

    template <typename... Grants>
    struct Granted<Access<Grants...>> {
      using List = std::tuple<Grants...>;
    };

    // An entry that declares no Access borrows nothing yet: its code still runs in the runtime
    // it is leaving.
    template <typename Entry>
    struct GrantsOf {
      using List = std::tuple<>;
    };

    template <typename Entry>
      requires requires { typename Entry::Access; }
    struct GrantsOf<Entry> : Granted<typename Entry::Access> {};

  }

  namespace detail {

    // Each grant as an argument of its own, in the order the access declares them: distinct
    // inputs, as a Rust struct of borrows is destructured. A grant lent by value (a view of a
    // table) is held here and passed as an lvalue, as a borrow is.
    template <typename Declaration, typename World, typename... Grants, typename... Arguments>
    [[tbc::hot_path]] [[gnu::always_inline]] constexpr decltype(auto) runLent(World& world, std::tuple<Grants...> /*grants*/, Arguments&&... arguments) {
      std::tuple<decltype(world.template lend<Grants>())...> borrows{world.template lend<Grants>()...};

      return std::apply([&](auto&... lent) -> decltype(auto) {
        return Declaration::run(lent..., std::forward<Arguments>(arguments)...);
      },
          borrows);
    }

    template <typename Declaration, typename World, typename Grants, typename... Arguments>
    struct Lendable : std::false_type {};

    template <typename Declaration, typename World, typename... Grants, typename... Arguments>
      requires requires(Arguments&&... arguments) { Declaration::run(std::declval<std::add_lvalue_reference_t<decltype(std::declval<World&>().template lend<Grants>())>>()..., std::forward<Arguments>(arguments)...); }
    struct Lendable<Declaration, World, std::tuple<Grants...>, Arguments...> : std::true_type {};

  }

  // An entry of the table: the folder of its resource and its declaration.
  template <FixedString Resource, typename Declaration>
  struct Entry {
    using Type = Declaration;
    static constexpr std::string_view resource{Resource.value.data(), Resource.value.size() - 1};
    static constexpr Thread thread = Declaration::thread;
    using Messages = detail::Lists<typename Declaration::Triggers>::Messages;
    using Passed = detail::Lists<typename Declaration::Triggers>::Passed;
    using Sources = detail::Lists<typename Declaration::Triggers>::Sources;
    using Events = detail::Lists<typename Declaration::Triggers>::Events;
    using Signals = detail::Lists<typename Declaration::Triggers>::Signals;
    using Grants = detail::GrantsOf<Declaration>::List;
    static constexpr std::int64_t interval = detail::Lists<typename Declaration::Triggers>::interval;
    static constexpr Phase phase = detail::Lists<typename Declaration::Triggers>::phase;

    // Whether the entry runs with the grants `World` lends and these arguments.
    template <typename World, typename... Arguments>
    static constexpr bool runs_with = detail::Lendable<Declaration, World, Grants, Arguments...>::value;

    // Runs the entry with the access it declared, lent by `world`, the state's owner.
    template <typename World, typename... Arguments>
    [[tbc::hot_path]] [[gnu::always_inline]] static constexpr decltype(auto) run(World& world, Arguments&&... arguments) {
      return detail::runLent<Declaration>(world, Grants{}, std::forward<Arguments>(arguments)...);
    }
  };

  namespace detail {

    template <typename Grant>
    struct Placed {
      static constexpr bool value = true;
    };

    template <typename State>
      requires requires { State::place; }
    struct Placed<Writes<State>> {
      static constexpr Place place = State::place;
    };

    template <typename State>
      requires requires { State::place; }
    struct Placed<Reads<State>> : Placed<Writes<State>> {};

    template <typename Resource>
      requires requires { Resource::place; }
    struct Placed<Calls<Resource>> : Placed<Writes<Resource>> {};

    // The class of a state decides the thread: the loop borrows memory, the others disk; any
    // borrows shared state.
    template <Thread Where, typename Grant>
    consteval bool placedOn() {
      if constexpr (requires { Placed<Grant>::place; }) {
        return Placed<Grant>::place == Place::shared || (Placed<Grant>::place == Place::memory) == (Where == Thread::loop);
      } else {
        return true;
      }
    }

    // Only the owner writes a state; another resource is called through its interface, which
    // lives on the loop unless it names its place.
    template <typename Entry, typename Grant>
    consteval bool owned() {
      if constexpr (requires { Grant::writes; }) {
        return Grant::State::owner == Entry::resource;
      } else if constexpr (requires { Grant::calls; }) {
        return requires { Grant::Callee::place; } || Entry::thread == Thread::loop;
      } else if constexpr (requires { Grant::counts; } || requires { Grant::passes; }) {
        return Entry::thread == Thread::loop;
      } else {
        return true;
      }
    }

    template <typename Entry, typename Grants = Entry::Grants>
    struct Checked;

    template <typename Entry, typename... Grants>
    struct Checked<Entry, std::tuple<Grants...>> {
      static constexpr bool placed = (placedOn<Entry::thread, Grants>() && ...);
      static constexpr bool owned = (detail::owned<Entry, Grants>() && ...);
    };

    template <typename Tuple>
    inline constexpr std::size_t size = std::tuple_size_v<Tuple>;

    template <typename Entry, typename Event>
    consteval bool listens() {
      return []<typename... Events>(std::tuple<Events...>*) {
        return (std::same_as<Events, Event> || ...);
      }(static_cast<Entry::Events*>(nullptr));
    }

  }

  // ---- The table: every entry, and what each trigger finds in it.

  template <typename... Entries>
  struct [[tbc::generic]] EntryList {
    // A request's tag is one byte: one slot for each value it can take.
    static constexpr std::size_t tag_values = 256;

    // Calls `consume.template operator()<Entry, Message>()` for the request `tag` names; false
    // when no entry takes it. Inlined into the caller, so the chain of comparisons lowers to the
    // jump table the switch it replaces was.
    template <typename Consumer>
    [[gnu::always_inline]] inline static bool request(ClientTag tag, Consumer consume) {
      return (requestOf<Entries, typename Entries::Messages>(tag, consume) || ...);
    }

    // As request, for the entry a request `tag` names was passed on to.
    template <typename Consumer>
    [[gnu::always_inline]] inline static bool passed(ClientTag tag, Consumer consume) {
      return (requestOf<Entries, typename Entries::Passed>(tag, consume) || ...);
    }

    // Whether a client whose first request is `tag` becomes a control client.
    [[nodiscard]] inline static bool control(ClientTag tag) noexcept {
      return controls[std::to_underlying(tag)];
    }

    [[nodiscard]] inline static Thread thread(ClientTag tag) noexcept {
      return threads[std::to_underlying(tag)];
    }

    // The folder of the resource whose entry runs `Message` off the loop: the one it was passed on
    // to, or the one that takes it. Empty for a message no entry takes.
    template <typename Message>
    static consteval std::string_view resourceOf() {
      std::string_view found;

      ((found = found.empty() && takes<typename Entries::Passed, Message>() ? Entries::resource : found), ...);
      ((found = found.empty() && takes<typename Entries::Messages, Message>() ? Entries::resource : found), ...);
      return found;
    }

    // Whether `predicate.template operator()<Message, Thread>()` holds for every request.
    template <typename Predicate>
    static consteval bool everyRequest(Predicate predicate) {
      return (everyRequestOf<Entries>(predicate) && ...);
    }

    // ---- Readable sources: the poller's token carries the source's id beside an identity.

    static constexpr std::size_t source_count = (detail::size<typename Entries::Sources> + ... + 0);
    // One id past the entries' is dispatch's own: Finished, which the loop delivers itself.
    static constexpr unsigned source_bits = static_cast<unsigned>(std::bit_width(source_count) == 0 ? 1 : std::bit_width(source_count));
    static constexpr std::uint64_t maximum_identity = std::numeric_limits<std::uint64_t>::max() >> source_bits;

    // The id the table gives `Source`, in the order of the entries and of their triggers.
    template <typename Source>
    static constexpr std::size_t source = [] {
      if constexpr (std::same_as<Source, Finished>) {
        return source_count;
      }

      std::size_t found = source_count + 1;
      std::size_t index = 0;
      const auto visit = [&]<typename... Sources>(std::tuple<Sources...>*) {
        ([&] {
          if (std::same_as<Sources, Source> && found == source_count + 1) {
            found = index;
          }

          ++index;
        }(),
            ...);
      };

      (visit(static_cast<Entries::Sources*>(nullptr)), ...);
      return found;
    }();

    template <typename Source>
    [[nodiscard]] static constexpr std::uint64_t token(std::uint64_t identity) noexcept {
      static_assert(source<Source> <= source_count, "No entry reads this source");

      return (identity << source_bits) | source<Source>;
    }

    [[nodiscard]] static constexpr std::uint64_t identity(std::uint64_t token) noexcept {
      return token >> source_bits;
    }

    // Whether a token names dispatch's own source, Finished.
    [[nodiscard]] static constexpr bool finished(std::uint64_t token) noexcept {
      return (token & ((std::uint64_t{1} << source_bits) - 1)) == source_count;
    }

    // Calls `consume.template operator()<Entry, Source>()` for the source a token names; false
    // for Finished, which no entry reads.
    template <typename Consumer>
    [[gnu::always_inline]] inline static bool readable(std::uint64_t token, Consumer consume) {
      const auto id = static_cast<std::size_t>(token & ((std::uint64_t{1} << source_bits) - 1));
      std::size_t index = 0;

      return (readableOf<Entries>(id, index, consume) || ...);
    }

    // ---- Signals: the process received one; each entry that waits for it runs.

    template <typename Consumer>
    [[gnu::always_inline]] inline static void signaled(int signal, Consumer consume) {
      (signaledOf<Entries>(signal, consume), ...);
    }

    // ---- Events: delivered in place, with a fold over the entries that listen.

    template <typename Event, typename Consumer>
    [[gnu::always_inline]] inline static void announce(Consumer consume) {
      (announceTo<Entries, Event>(consume), ...);
    }

    template <typename Event>
    static constexpr std::size_t listeners = (static_cast<std::size_t>(detail::listens<Entries, Event>()) + ... + 0);

    // ---- Intervals: the loop sleeps until the nearest one.

    static constexpr std::int64_t nearest_interval = [] {
      std::int64_t nearest = std::numeric_limits<std::int64_t>::max();

      ((nearest = Entries::interval > 0 ? std::min(nearest, Entries::interval) : nearest), ...);
      return nearest;
    }();

    // The periodic entries of one phase, in the order of the table.
    template <Phase When, typename Consumer>
    [[gnu::always_inline]] inline static void intervals(Consumer consume) {
      (intervalOf<Entries, When>(consume), ...);
    }

  private:
    // The request of `List` (an entry's Messages or Passed) that `tag` names.
    template <typename Entry, typename List, typename Consumer>
    [[gnu::always_inline]] inline static bool requestOf(ClientTag tag, Consumer& consume) {
      return [&]<typename... Requested>(std::tuple<Requested...>*) {
        return ((tag == MessageSchema<typename Requested::Type>::tag && (consume.template operator()<Entry, typename Requested::Type>(), true)) || ...);
      }(static_cast<List*>(nullptr));
    }

    template <typename List, typename Message>
    static consteval bool takes() {
      return []<typename... Requested>(std::tuple<Requested...>*) {
        return (std::same_as<typename Requested::Type, Message> || ...);
      }(static_cast<List*>(nullptr));
    }

    template <typename Entry, typename Predicate>
    static consteval bool everyRequestOf(Predicate& predicate) {
      return []<typename... Requested>(Predicate& check, std::tuple<Requested...>*) {
        return (check.template operator()<typename Requested::Type, Entry::thread>() && ...);
      }(predicate, static_cast<Entry::Messages*>(nullptr));
    }

    template <typename Entry, typename Consumer>
    [[gnu::always_inline]] inline static bool readableOf(std::size_t id, std::size_t& index, Consumer& consume) {
      return [&]<typename... Sources>(std::tuple<Sources...>*) {
        return ((id == index++ && (consume.template operator()<Entry, Sources>(), true)) || ...);
      }(static_cast<Entry::Sources*>(nullptr));
    }

    template <typename Entry, typename Consumer>
    [[gnu::always_inline]] inline static void signaledOf(int signal, Consumer& consume) {
      if constexpr (detail::size<typename Entry::Signals> != 0) {
        [&]<typename... Signals>(std::tuple<Signals...>*) {
          if (((signal == Signals::value) || ...)) {
            consume.template operator()<Entry>();
          }
        }(static_cast<Entry::Signals*>(nullptr));
      }
    }

    template <typename Entry, typename Event, typename Consumer>
    [[gnu::always_inline]] inline static void announceTo(Consumer& consume) {
      if constexpr (detail::listens<Entry, Event>()) {
        consume.template operator()<Entry>();
      }
    }

    template <typename Entry, Phase When, typename Consumer>
    [[gnu::always_inline]] inline static void intervalOf(Consumer& consume) {
      if constexpr (Entry::interval > 0 && Entry::phase == When) {
        consume.template operator()<Entry>();
      }
    }

    template <typename Entry, typename Fill>
    static constexpr void eachRequest(Fill& fill) {
      [&]<typename... Requested>(std::tuple<Requested...>*) {
        (fill(MessageSchema<typename Requested::Type>::tag, Requested::control, Entry::thread), ...);
      }(static_cast<Entry::Messages*>(nullptr));
    }

    struct Slots {
      ds::Array<std::uint8_t, tag_values> count{};
      ds::Array<bool, tag_values> control{};
      ds::Array<Thread, tag_values> thread{};
    };

    static constexpr Slots slots = [] {
      Slots result{};
      auto fill = [&](ClientTag tag, bool control, Thread thread) {
        const auto index = std::to_underlying(tag);

        ++result.count.atMut(index);
        result.control.atMut(index) = control;
        result.thread.atMut(index) = thread;
      };

      (eachRequest<Entries>(fill), ...);
      return result;
    }();

    static constexpr auto controls = slots.control;
    static constexpr auto threads = slots.thread;

  public:
    // Whether every request the wire names (clientTagName) has exactly one entry. The generated
    // table asserts it: one added to ClientTag without an entry does not compile, nor does one
    // two entries take.
    static constexpr bool covers_every_request = [] {
      for (std::size_t value = 0; value < tag_values; ++value) {
        const bool named = !clientTagName(static_cast<ClientTag>(value)).empty();
        if (slots.count.at(value) != (named ? 1 : 0)) {
          return false;
        }
      }

      return true;
    }();

    static_assert((detail::Checked<Entries>::placed && ...), "An entry on the loop borrows only memory state, one off the loop only disk state");
    static_assert((detail::Checked<Entries>::owned && ...), "Only the resource that owns a state writes it, and only the loop calls another resource");
  };

  // The poller the composition lends what watches descriptors: the token of a descriptor names
  // the source an entry reads (EntryList::token), beside the identity of what it watches, so the
  // loop finds the entry at compile time. Everything else goes to `Poller`.
  template <typename Poller, typename Table>
  class [[tbc::hot_path]] [[tbc::shared]] Polled {
  public:
    static constexpr std::size_t event_capacity = Poller::event_capacity;
    static constexpr std::uint64_t maximum_identity = Table::maximum_identity;

    explicit Polled(Poller& poller) noexcept
        : poller_(poller) {}

    template <typename Source>
    [[nodiscard]] static constexpr std::uint64_t token(std::uint64_t identity) noexcept {
      return Table::template token<Source>(identity);
    }

    [[nodiscard]] static constexpr std::uint64_t identity(std::uint64_t token) noexcept {
      return Table::identity(token);
    }

    inline void watch(int descriptor, std::uint64_t token) {
      poller_.watch(descriptor, token);
    }

    inline void readInterest(int descriptor, std::uint64_t token, bool enabled) {
      poller_.readInterest(descriptor, token, enabled);
    }

    inline void writeInterest(int descriptor, std::uint64_t token, bool enabled) {
      poller_.writeInterest(descriptor, token, enabled);
    }

    inline void remove(int descriptor) noexcept {
      poller_.remove(descriptor);
    }

    template <typename Events>
    inline tbc::val_a<std::span<const typename Events::element_type>> wait(std::chrono::nanoseconds timeout, tbc::val_a<Events> events) {
      return poller_.wait(timeout, events);
    }

    [[nodiscard]] inline Poller& native() noexcept {
      return poller_;
    }

  private:
    Poller& poller_;
  };

  // Runs what each entry waits for, with the state `World` lends (the composition, which owns
  // it): a ready descriptor, a signal, a client's request, an event an entry announced, and the
  // periodic work of each wake. `Table` is the entry table. `World` gives:
  // - `lender(identity)`: the grants of an entry, for the request of client `identity` (0 for none);
  // - `finished()`: a ready descriptor of its own (Finished) is collected;
  // - `stopping()`: whether the loop ends;
  // - `admit(identity, message, payload)`: whether a request runs now;
  // - `submit(identity, message)`: a request whose entry runs off the loop goes to its thread;
  // - `fail(identity, failure)` and `reach(limit)`: a request failed, and the limit it reached;
  // - `counters()`: the runtime's diagnostic counters.
  // A loop holds only the world: it is made where it runs.
  template <typename Table, typename World>
  class [[tbc::generic]] Loop {
  public:
    explicit Loop(tbc::mut_a<World> world) noexcept
        : world_(world) {}

    // Hands a ready event to the entries its source names; false once the world stops.
    template <typename Event>
    [[tbc::generic]] [[gnu::always_inline]] inline bool route(const Event& event) {
      if (event.kind == decltype(event.kind)::signal) {
        Table::signaled(event.descriptor, [&]<typename Entry> {
          auto lender = world_.lender(0);

          Entry::run(lender);
        });

        return !world_.stopping();
      }

      if (Table::finished(event.token)) {
        world_.finished();
        return true;
      }

      const auto identity = Table::identity(event.token);

      Table::readable(event.token, [&]<typename Entry, typename Source> {
        auto lender = world_.lender(0);

        if constexpr (Entry::template runs_with<decltype(lender), Source, std::uint64_t, const Event&>) {
          Entry::run(lender, Source{}, identity, event);
        } else {
          Entry::run(lender, Source{}, identity, event, announcer());
        }
      });

      return true;
    }

    // Runs the periodic entries of each phase of a wake; how long the loop may sleep after.
    [[tbc::generic]] [[gnu::always_inline]] inline std::chrono::nanoseconds wake(std::chrono::steady_clock::time_point now) {
      TELAR_TRACE("runtime.publish");
      // The longest a wake waits.
      constexpr auto idle_wait = std::chrono::milliseconds{100};
      std::chrono::nanoseconds timeout = std::chrono::milliseconds{std::min<std::int64_t>(idle_wait.count(), Table::nearest_interval)};

      timeout = std::min(timeout, phase<Phase::gather>(now));
      timeout = std::min(timeout, phase<Phase::refresh>(now));
      timeout = std::min(timeout, phase<Phase::settle>(now));
      timeout = std::min(timeout, phase<Phase::deliver>(now));
      timeout = std::min(timeout, phase<Phase::serve>(now));
      return std::min(timeout, phase<Phase::start>(now));
    }

    // Delivers a fact in place to each entry that listens. A worker's result is announced as an
    // event is (OnFinished); one its entry takes to write, as the review's, is handed on as it
    // came.
    template <typename Event>
    [[tbc::generic]] [[gnu::always_inline]] inline void announce(Event&& event) { // NOLINT(cppcoreguidelines-missing-std-forward): each listener in turn gets the same lvalue, so none may move it
      auto& announced = event;

      Table::template announce<std::remove_cvref_t<Event>>([&]<typename Entry> {
        auto lender = world_.lender(0);

        if constexpr (Entry::template runs_with<decltype(lender), decltype(announced)>) {
          Entry::run(lender, announced);
        } else {
          Entry::run(lender, announced, announcer());
        }
      });
    }

    // What an entry that announces is given to announce with: the world, shared with the grants
    // the entry holds, as each listener of the event borrows it in turn.
    struct [[tbc::shared]] Announcer {
      tbc::mut_a<World> world;

      template <typename Event>
      [[tbc::generic]] [[gnu::always_inline]] inline void operator()(Event&& event) const { // NOLINT(cppcoreguidelines-missing-std-forward): handed on as an lvalue, as announce takes it
        Loop{world}.announce(event);
      }
    };

    [[tbc::generic]] [[gnu::always_inline]] inline Announcer announcer() noexcept {
      return Announcer{world_};
    }

    // Runs the request a client sent by its entry: decoded, on the loop with what the entry
    // borrows or handed to its thread. A request that fails answers its client.
    [[tbc::generic]] inline void serve(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage) {
      TELAR_TRACE("runtime.dispatch");
      TELAR_DIAGNOSTIC(accumulate(world_.counters().client_messages));
      const bool recognized = Table::request(static_cast<ClientTag>(payload.front()), [&]<typename Entry, typename Message> {
        request<Entry, Message>(identity, payload, storage);
      });

      if (!recognized) {
        throw EncodingError{"Unknown request tag"};
      }
    }

    // What an entry that runs requests (Calls<Requests>) is lent.
    struct Requests {
      World& world;

      [[tbc::generic]] [[gnu::always_inline]] inline void run(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage) {
        Loop{world}.serve(identity, payload, storage);
      }
    };

  private:
    template <Phase When>
    [[tbc::generic]] [[gnu::always_inline]] inline std::chrono::nanoseconds phase(std::chrono::steady_clock::time_point now) {
      auto timeout = std::chrono::nanoseconds::max();

      Table::template intervals<When>([&]<typename Entry> {
        auto lender = world_.lender(0);
        const auto next = [&] {
          if constexpr (Entry::template runs_with<decltype(lender), std::chrono::steady_clock::time_point>) {
            return Entry::run(lender, now);
          } else {
            return Entry::run(lender, now, announcer());
          }
        };

        if constexpr (std::same_as<decltype(next()), void>) {
          next();
        } else {
          timeout = std::min(timeout, next());
        }
      });

      return timeout;
    }

    template <typename Entry, typename Message>
    [[tbc::generic]] inline void request(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage) {
      const auto message = [&] {
        TELAR_DIAGNOSTIC(TimedScope timing{world_.counters().decode});
        return Codec::decode<Message>(payload, storage);
      }();

      std::uint64_t request_id = 0;

      if constexpr (requires { message.request_id; }) {
        request_id = message.request_id;
      }

      try {
        if (!world_.admit(identity, message, payload)) {
          return;
        }

        if constexpr (Entry::thread == Thread::loop) {
          auto lender = world_.lender(identity);

          if constexpr (Entry::template runs_with<decltype(lender), const Message&>) {
            Entry::run(lender, message);
          } else {
            Entry::run(lender, message, announcer());
          }
        } else {
          world_.submit(identity, message);
        }
      } catch (const RequestError& error) {
        if (error.code() == FailureCode::resource_limit) {
          world_.reach(LimitReach{.name = "runtime.request_capacity", .route = "request"});
        }

        world_.fail(identity, RequestFailed{.request_id = request_id, .code = error.code(), .message = error.what()});
      } catch (const JsonError& error) {
        world_.fail(identity, RequestFailed{.request_id = request_id, .code = FailureCode::invalid_request, .message = error.what()});
      } catch (const SystemError& error) {
        world_.fail(identity, RequestFailed{.request_id = request_id, .code = FailureCode::spawn_failed, .message = error.what()});
      } catch (const std::bad_alloc&) {
        world_.reach(LimitReach{.name = "runtime.memory", .route = "request"});
        world_.fail(identity, RequestFailed{.request_id = request_id, .code = FailureCode::resource_limit, .message = "Runtime memory or capacity limit reached"});
      }
    }

    tbc::mut_a<World> world_;
  };

}
