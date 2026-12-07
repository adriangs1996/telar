export module telar.runtime.dispatch;

import std;

import telar.base.ds;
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
  };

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

  // A descriptor of this source has data, or room to write.
  template <typename Source>
  struct OnReadable {};

  // The process received this signal.
  template <int Signal>
  struct OnSignal {};

  // Periodic work, at most this far apart. The loop sleeps until the nearest one.
  template <std::int64_t Milliseconds>
  struct OnInterval {};

  // A job of another thread finished with this result.
  template <typename Result>
  struct OnFinished {};

  // Another resource announced this fact.
  template <typename Event>
  struct OnEvent {};

  // The triggers of one entry; an entry may have several.
  template <typename... List>
  struct Triggers {};

  // The facts an entry announces, past tense.
  template <typename... Events>
  struct Announces {};

  // ---- Access: the state an entry borrows. It receives only what it declares.

  // Only an entry of the resource that owns `State` (`State::owner`) may write it.
  template <typename State>
  struct Writes {
    static constexpr bool writes = true;
  };

  template <typename State>
  struct Reads {};

  // Another resource's public interface, `resources/<r>/<r>.cppm`, called for an answer.
  template <typename Resource>
  struct Calls {
    static constexpr bool calls = true;
  };

  // The session of the client that sent the request, which its entry may write (a subscription).
  template <typename Session>
  struct RequestingClient {};

  namespace detail {

    template <typename Grant>
    struct Lent;

    template <typename State>
    struct Lent<Writes<State>> {
      using Type = State;
      using Reference = State&;
    };

    template <typename State>
    struct Lent<Reads<State>> {
      using Type = State;
      using Reference = const State&;
    };

    template <typename Resource>
    struct Lent<Calls<Resource>> {
      using Type = Resource;
      using Reference = Resource&;
    };

    template <typename Session>
    struct Lent<RequestingClient<Session>> {
      using Type = Session;
      using Reference = Session&;
    };

    // The index of `Wanted` among the grants, or their count when it is not one.
    template <typename Wanted, typename... Grants>
    consteval std::size_t positionOf() {
      std::size_t index = 0;
      std::size_t found = sizeof...(Grants);

      ((found = std::same_as<Wanted, Grants> && found == sizeof...(Grants) ? index : found, ++index), ...);
      return found;
    }

    template <typename Wanted, typename... Grants>
    inline constexpr std::size_t position = positionOf<Wanted, Grants...>();

  }

  // The borrows of one run: one reference per grant, taken from the composition that owns every
  // state (`world.template lend<Grant>()`). Built and dropped in the caller's frame, so the
  // optimizer sees through it to the fields the references name.
  template <typename... Grants>
  class [[tbc::hot_path]] Access {
  public:
    template <typename World>
    [[gnu::always_inline]] explicit constexpr Access(World& world) noexcept
        : borrows_{world.template lend<Grants>()...} {}

    template <typename State>
    [[nodiscard, gnu::always_inline]] constexpr State& write() const noexcept {
      return std::get<detail::position<Writes<State>, Grants...>>(borrows_);
    }

    template <typename State>
    [[nodiscard, gnu::always_inline]] constexpr const State& read() const noexcept {
      constexpr auto reads = detail::position<Reads<State>, Grants...>;

      if constexpr (reads < sizeof...(Grants)) {
        return std::get<reads>(borrows_);
      } else {
        return std::get<detail::position<Writes<State>, Grants...>>(borrows_);
      }
    }

    template <typename Resource>
    [[nodiscard, gnu::always_inline]] constexpr Resource& call() const noexcept {
      return std::get<detail::position<Calls<Resource>, Grants...>>(borrows_);
    }

    template <typename Session>
    [[nodiscard, gnu::always_inline]] constexpr Session& client() const noexcept {
      return std::get<detail::position<RequestingClient<Session>, Grants...>>(borrows_);
    }

  private:
    std::tuple<typename detail::Lent<Grants>::Reference...> borrows_;
  };

  // ---- Reading a declaration.

  namespace detail {

    template <typename List>
    struct Lists {
      using Messages = std::tuple<>;
      using Sources = std::tuple<>;
      using Events = std::tuple<>;
      static constexpr std::int64_t interval = 0;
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
      using Sources = std::tuple<>;
      using Events = std::tuple<>;
      static constexpr std::int64_t interval = 0;
    };

    template <typename... Requests>
    struct Of<OnRequest<Requests...>> : Of<void> {
      using Messages = std::tuple<Requested<Requests>...>;
    };

    template <typename Source>
    struct Of<OnReadable<Source>> : Of<void> {
      using Sources = std::tuple<Source>;
    };

    template <typename Event>
    struct Of<OnEvent<Event>> : Of<void> {
      using Events = std::tuple<Event>;
    };

    template <std::int64_t Milliseconds>
    struct Of<OnInterval<Milliseconds>> : Of<void> {
      static constexpr std::int64_t interval = Milliseconds;
    };

    template <typename... Tuples>
    using Joined = decltype(std::tuple_cat(std::declval<Tuples>()...));

    template <typename... List>
    struct Lists<Triggers<List...>> {
      using Messages = Joined<typename Of<List>::Messages...>;
      using Sources = Joined<typename Of<List>::Sources...>;
      using Events = Joined<typename Of<List>::Events...>;
      static constexpr std::int64_t interval = std::max({std::int64_t{0}, Of<List>::interval...});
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

  // An entry of the table: the folder of its resource and its declaration.
  template <FixedString Resource, typename Declaration>
  struct Entry {
    using Type = Declaration;
    static constexpr std::string_view resource{Resource.value.data(), Resource.value.size() - 1};
    static constexpr Thread thread = Declaration::thread;
    using Messages = typename detail::Lists<typename Declaration::Triggers>::Messages;
    using Sources = typename detail::Lists<typename Declaration::Triggers>::Sources;
    using Events = typename detail::Lists<typename Declaration::Triggers>::Events;
    using Grants = typename detail::GrantsOf<Declaration>::List;
    static constexpr std::int64_t interval = detail::Lists<typename Declaration::Triggers>::interval;

    // Runs the entry with the access it declared, lent by `world`, the state's owner.
    template <typename World, typename... Arguments>
    [[tbc::hot_path]] [[gnu::always_inline]] static constexpr decltype(auto) run(World& world, Arguments&&... arguments) {
      return Declaration::run(typename Declaration::Access{world}, std::forward<Arguments>(arguments)...);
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

    // The class of a state decides the thread: the loop borrows memory, the others disk.
    template <Thread Where, typename Grant>
    consteval bool placedOn() {
      if constexpr (requires { Placed<Grant>::place; }) {
        return (Placed<Grant>::place == Place::memory) == (Where == Thread::loop);
      } else {
        return true;
      }
    }

    // Only the owner writes a state; another resource is called through its interface, which
    // lives on the loop.
    template <typename Entry, typename Grant>
    consteval bool owned() {
      if constexpr (requires { Grant::writes; }) {
        return Lent<Grant>::Type::owner == Entry::resource;
      } else if constexpr (requires { Grant::calls; }) {
        return Entry::thread == Thread::loop;
      } else {
        return true;
      }
    }

    template <typename Entry, typename Grants = typename Entry::Grants>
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
      }(static_cast<typename Entry::Events*>(nullptr));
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
    [[gnu::always_inline]] inline static bool request(ClientTag tag, Consumer&& consume) {
      return (requestOf<Entries>(tag, consume) || ...);
    }

    // Whether a client whose first request is `tag` becomes a control client.
    [[nodiscard]] inline static bool control(ClientTag tag) noexcept {
      return controls[std::to_underlying(tag)];
    }

    [[nodiscard]] inline static Thread thread(ClientTag tag) noexcept {
      return threads[std::to_underlying(tag)];
    }

    // Whether `predicate.template operator()<Message, Thread>()` holds for every request.
    template <typename Predicate>
    static consteval bool everyRequest(Predicate predicate) {
      return (everyRequestOf<Entries>(predicate) && ...);
    }

    // ---- Readable sources: the poller's token carries the source's id beside an identity.

    static constexpr std::size_t source_count = (detail::size<typename Entries::Sources> + ... + 0);
    static constexpr unsigned source_bits = source_count <= 1 ? 1U : static_cast<unsigned>(std::bit_width(source_count - 1));
    static constexpr std::uint64_t maximum_identity = std::numeric_limits<std::uint64_t>::max() >> source_bits;

    // The id the table gives `Source`, in the order of the entries and of their triggers.
    template <typename Source>
    static constexpr std::size_t source = [] {
      std::size_t found = source_count;
      std::size_t index = 0;
      const auto visit = [&]<typename... Sources>(std::tuple<Sources...>*) {
        ([&] {
          if (std::same_as<Sources, Source> && found == source_count) {
            found = index;
          }

          ++index;
        }(),
            ...);
      };

      (visit(static_cast<typename Entries::Sources*>(nullptr)), ...);
      return found;
    }();

    template <typename Source>
    [[nodiscard]] static constexpr std::uint64_t token(std::uint64_t identity) noexcept {
      static_assert(source<Source> < source_count, "No entry reads this source");

      return (identity << source_bits) | source<Source>;
    }

    [[nodiscard]] static constexpr std::uint64_t identity(std::uint64_t token) noexcept {
      return token >> source_bits;
    }

    // Calls `consume.template operator()<Entry, Source>()` for the source a token names.
    template <typename Consumer>
    [[gnu::always_inline]] inline static bool readable(std::uint64_t token, Consumer&& consume) {
      const auto id = static_cast<std::size_t>(token & ((std::uint64_t{1} << source_bits) - 1));
      std::size_t index = 0;

      return (readableOf<Entries>(id, index, consume) || ...);
    }

    // ---- Events: delivered in place, with a fold over the entries that listen.

    template <typename Event, typename Consumer>
    [[gnu::always_inline]] inline static void announce(Consumer&& consume) {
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

    template <typename Consumer>
    [[gnu::always_inline]] inline static void intervals(Consumer&& consume) {
      (intervalOf<Entries>(consume), ...);
    }

  private:
    template <typename Entry, typename Consumer>
    [[gnu::always_inline]] inline static bool requestOf(ClientTag tag, Consumer& consume) {
      return [&]<typename... Requested>(std::tuple<Requested...>*) {
        return ((tag == MessageSchema<typename Requested::Type>::tag && (consume.template operator()<Entry, typename Requested::Type>(), true)) || ...);
      }(static_cast<typename Entry::Messages*>(nullptr));
    }

    template <typename Entry, typename Predicate>
    static consteval bool everyRequestOf(Predicate& predicate) {
      return []<typename... Requested>(Predicate& check, std::tuple<Requested...>*) {
        return (check.template operator()<typename Requested::Type, Entry::thread>() && ...);
      }(predicate, static_cast<typename Entry::Messages*>(nullptr));
    }

    template <typename Entry, typename Consumer>
    [[gnu::always_inline]] inline static bool readableOf(std::size_t id, std::size_t& index, Consumer& consume) {
      return [&]<typename... Sources>(std::tuple<Sources...>*) {
        return ((id == index++ && (consume.template operator()<Entry, Sources>(), true)) || ...);
      }(static_cast<typename Entry::Sources*>(nullptr));
    }

    template <typename Entry, typename Event, typename Consumer>
    [[gnu::always_inline]] inline static void announceTo(Consumer& consume) {
      if constexpr (detail::listens<Entry, Event>()) {
        consume.template operator()<Entry>();
      }
    }

    template <typename Entry, typename Consumer>
    [[gnu::always_inline]] inline static void intervalOf(Consumer& consume) {
      if constexpr (Entry::interval > 0) {
        consume.template operator()<Entry>();
      }
    }

    template <typename Entry, typename Fill>
    static constexpr void eachRequest(Fill& fill) {
      [&]<typename... Requested>(std::tuple<Requested...>*) {
        (fill(MessageSchema<typename Requested::Type>::tag, Requested::control, Entry::thread), ...);
      }(static_cast<typename Entry::Messages*>(nullptr));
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

}
