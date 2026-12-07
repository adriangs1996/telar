import std;
import telar.runtime.dispatch;
import telar.testing;
import telar.wire.vocabulary;
import telar.wire.history;
import telar.wire.runtime;
import telar.platform.error;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  // A memory table the resource "panes" owns, a disk table the resource "history" owns.
  struct Table {
    static constexpr std::string_view owner = "panes";
    static constexpr dispatch::Place place = dispatch::Place::memory;
    int rows = 0;
  };

  struct Store {
    static constexpr std::string_view owner = "history";
    static constexpr dispatch::Place place = dispatch::Place::disk;
    int entries = 0;
  };

  struct Typed {};

  struct Exited {
    int pane = 0;
  };

  struct PtyOutput {};

  struct PipeOutput {};

  struct PipeError {};

  struct Search {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<QueryHistory>, WatchHistory>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Store>>;

    static int run(Store& store, int entries) {
      store.entries += entries;
      return store.entries;
    }
  };

  struct Read {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<PtyOutput>, dispatch::OnEvent<Typed>, dispatch::OnInterval<100, dispatch::Phase::serve>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Table>>;
  };

  struct Pipes {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<RuntimeStop>, dispatch::OnReadable<PipeOutput>, dispatch::OnReadable<PipeError>, dispatch::OnEvent<Exited>, dispatch::OnInterval<10>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<Table>>;
  };

  struct Observe {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Exited>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

  // The workers' part of a request the loop takes first.
  struct Tail {
    using Triggers = dispatch::Triggers<dispatch::OnPassed<QueryHistoryWorkspaces>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

  // Only the loop passes a request on.
  struct Hand {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Passes<QueryHistoryWorkspaces>>;
  };

  struct HandAway {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Passes<QueryHistoryWorkspaces>>;
  };

  using SearchEntry = dispatch::Entry<"history", Search>;
  using ReadEntry = dispatch::Entry<"panes", Read>;
  using PipesEntry = dispatch::Entry<"panes", Pipes>;
  using ObserveEntry = dispatch::Entry<"agents", Observe>;

  void testDeclarationsRead() {
    static_assert(std::tuple_size_v<SearchEntry::Messages> == 2);
    static_assert(std::tuple_size_v<PipesEntry::Sources> == 2);
    static_assert(ReadEntry::interval == 100 && ObserveEntry::interval == 0);
    static_assert(SearchEntry::resource == "history" && SearchEntry::thread == dispatch::Thread::history);
  }

  // Owner and place hold for the entries above; a writer that does not own its table, or a loop
  // entry that borrows disk state, would not.
  struct Stray {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Store>>;
  };

  void testChecks() {
    static_assert(dispatch::detail::Checked<SearchEntry>::placed && dispatch::detail::Checked<SearchEntry>::owned);
    static_assert(dispatch::detail::Checked<ReadEntry>::placed && dispatch::detail::Checked<PipesEntry>::owned);
    static_assert(!dispatch::detail::Checked<dispatch::Entry<"panes", Stray>>::placed);
    static_assert(!dispatch::detail::Checked<dispatch::Entry<"panes", Stray>>::owned);
    static_assert(dispatch::detail::Checked<dispatch::Entry<"history", Hand>>::owned);
    static_assert(!dispatch::detail::Checked<dispatch::Entry<"history", HandAway>>::owned);
  }

  void testRequests() {
    using List = dispatch::EntryList<SearchEntry, PipesEntry>;
    static_assert(!List::covers_every_request);
    std::string_view entry;
    std::string_view message;
    const auto consume = [&]<typename Entry, typename Message> {
      entry = Entry::resource;
      message = clientTagName(MessageSchema<Message>::tag);
    };

    check(List::request(ClientTag::query_history, consume) && entry == "history" && message == clientTagName(ClientTag::query_history));
    check(List::request(MessageSchema<RuntimeStop>::tag, consume) && entry == "panes");
    check(!List::request(MessageSchema<QueryHistoryWorkspaces>::tag, consume));

    // A passed request is not a client's: only the workers find it.
    using Passing = dispatch::EntryList<SearchEntry, dispatch::Entry<"history", Tail>>;
    entry = {};
    check(!Passing::request(MessageSchema<QueryHistoryWorkspaces>::tag, consume) && entry.empty());
    check(Passing::passed(MessageSchema<QueryHistoryWorkspaces>::tag, consume) && entry == "history");
    check(!Passing::passed(ClientTag::query_history, consume));

    // The worker of a request is its entry's resource's: the one it was passed on to, first.
    using Handing = dispatch::EntryList<dispatch::Entry<"panes", Hand>, SearchEntry, dispatch::Entry<"files", Tail>>;
    static_assert(Handing::resourceOf<QueryHistoryWorkspaces>() == "files");
    static_assert(Handing::resourceOf<QueryHistory>() == "history");
    static_assert(Handing::resourceOf<RuntimeStop>().empty());
  }

  void testSources() {
    using List = dispatch::EntryList<ReadEntry, PipesEntry, ObserveEntry>;
    static_assert(List::source_count == 3 && List::source_bits == 2);
    static_assert(List::source<PtyOutput> == 0 && List::source<PipeOutput> == 1 && List::source<PipeError> == 2);

    const auto token = List::token<PipeError>(41);
    std::size_t seen = 0;
    const auto consume = [&]<typename Entry, typename Source> {
      seen = List::source<Source>;
      check(std::same_as<Entry, PipesEntry>);
    };

    check(List::identity(token) == 41);
    check(List::readable(token, consume) && seen == 2);
  }

  void testEvents() {
    using List = dispatch::EntryList<ReadEntry, PipesEntry, ObserveEntry>;
    static_assert(List::listeners<Exited> == 2 && List::listeners<Typed> == 1);
    static_assert(List::nearest_interval == 10);

    int heard = 0;

    List::announce<Exited>([&]<typename Entry> {
      heard += std::same_as<Entry, PipesEntry> ? 1 : 10;
    });

    check(heard == 11);
    int beats = 0;

    // Each phase runs its own entries: the refresh before the serve.
    List::intervals<dispatch::Phase::refresh>([&]<typename Entry> {
      beats = (beats * 1000) + static_cast<int>(Entry::interval);
    });

    List::intervals<dispatch::Phase::serve>([&]<typename Entry> {
      beats = (beats * 1000) + static_cast<int>(Entry::interval);
    });

    check(beats == 10100);
  }

  // A resource the composition instantiates over a type it picks.
  template <typename Loop>
  struct Launcher {
    Loop loop{};
    int launched = 0;
  };

  // The composition lends each grant; the entry reaches only what it declared.
  struct World {
    Table table{};
    Store store{};
    Launcher<long> launcher{};

    template <typename Grant>
    auto& lend() noexcept {
      if constexpr (std::same_as<Grant, dispatch::Writes<Table>> || std::same_as<Grant, dispatch::Reads<Table>>) {
        return table;
      } else if constexpr (std::same_as<Grant, dispatch::Calls<dispatch::Of<Launcher>>>) {
        return launcher;
      } else {
        return store;
      }
    }
  };

  // Each grant is an argument of its own, in the order the access declares them.
  struct Copy {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Table>, dispatch::Reads<Store>>;

    static int run(Table& table, const Store& store) {
      table.rows = store.entries;
      return table.rows;
    }
  };

  using CopyEntry = dispatch::Entry<"panes", Copy>;

  // An entry that borrows the instance the world built runs as a template over it.
  struct Launch {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<Launcher>>, dispatch::Writes<Table>>;

    template <typename Built>
    static int run(Built& launcher, Table& table) {
      table.rows = ++launcher.launched;
      return table.rows;
    }
  };

  using LaunchEntry = dispatch::Entry<"panes", Launch>;

  // Called on another thread it would not compile: an instance of the composition has no place.
  // Counters any entry of the loop adds to, and only those of the loop.
  struct Tally {
    int frames = 0;
  };

  struct Count {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Counts<Tally>>;
  };

  struct CountAway {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Counts<Tally>>;
  };

  struct LaunchAway {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<Typed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<Launcher>>>;
  };

  // An entry runs with the access it declared, lent by the world that owns the state.
  void testRun() {
    World world;

    check(SearchEntry::run(world, 2) == 2 && SearchEntry::run(world, 3) == 5 && world.store.entries == 5);
    static_assert(SearchEntry::runs_with<World, int> && !SearchEntry::runs_with<World, const char*>);
    check(CopyEntry::run(world) == 5 && world.table.rows == 5);
    check(LaunchEntry::run(world) == 1 && LaunchEntry::run(world) == 2 && world.launcher.launched == 2);
    static_assert(dispatch::detail::Checked<LaunchEntry>::owned && !dispatch::detail::Checked<dispatch::Entry<"panes", LaunchAway>>::owned);
    static_assert(dispatch::detail::Checked<dispatch::Entry<"agents", Count>>::owned && !dispatch::detail::Checked<dispatch::Entry<"history", CountAway>>::owned);
  }

  // An operation of a disk state returns what it threw as the failure its request is answered
  // with, its text copied and cut to what an error holds, and nothing it meets leaves it.
  void testDiskFailures() {
    using dispatch::onDisk;

    check(onDisk([] {
      return 7;
    }) == 7);
    const auto refused = onDisk([] {
      throw telar::runtime::RequestError{telar::FailureCode::permission_denied, "not yours"};
    });
    check(!refused && refused.error().code() == telar::FailureCode::permission_denied && refused.error().message() == "not yours");
    const auto failed = onDisk([] {
      throw telar::runtime::SystemError{"open history database", 2};
    });
    check(!failed && failed.error().code() == telar::FailureCode::internal && failed.error().message() == "open history database");
    const auto exhausted = onDisk([] {
      throw std::bad_alloc{};
    });
    check(!exhausted && exhausted.error().code() == telar::FailureCode::resource_limit);
    const auto unknown = onDisk([] {
      throw 1;
    });
    check(!unknown && unknown.error().code() == telar::FailureCode::internal);

    const std::string long_text(400, 'x');
    const dispatch::DiskError cut{telar::FailureCode::internal, long_text};
    check(cut.message().size() == 160 && cut.message() == std::string_view{long_text}.substr(0, 160));
  }

  const telar::testing::Case case_declarations{"dispatch.declarations", testDeclarationsRead};
  const telar::testing::Case case_checks{"dispatch.checks", testChecks};
  const telar::testing::Case case_requests{"dispatch.requests", testRequests};
  const telar::testing::Case case_sources{"dispatch.sources", testSources};
  const telar::testing::Case case_events{"dispatch.events", testEvents};
  const telar::testing::Case case_run{"dispatch.run", testRun};
  const telar::testing::Case case_disk_failures{"dispatch.disk_failures", testDiskFailures};

}
