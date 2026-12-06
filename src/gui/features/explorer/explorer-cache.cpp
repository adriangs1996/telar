module telar.gui.features.explorer;

import std;

import telar.base.memory.allocators;
import telar.base.text.utf8;
import telar.base.ds;
import telar.tbc;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.nvim;
import telar.wire.review;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::gui::features::explorer {

  namespace {

    // What the path search says git holds of a match, as the explorer names it.
    constexpr FileState stateOf(PathChange change) noexcept {
      switch (change) {
      case PathChange::none:
        return FileState::unchanged;
      case PathChange::modified:
        return FileState::modified;
      case PathChange::added:
        return FileState::added;
      case PathChange::deleted:
        return FileState::deleted;
      case PathChange::renamed:
        return FileState::renamed;
      case PathChange::untracked:
        return FileState::untracked;
      case PathChange::conflicted:
        return FileState::conflicted;
      }

      return FileState::unchanged;
    }

    tbc::val_a<Directory*> findMut(tbc::mut_a<State> state, std::string_view path) noexcept {
      for (auto& directory : state.directories.viewMut()) {
        if (directory->path.view() == path) {
          return &directory.getMut();
        }
      }

      return nullptr;
    }

    // The directory `path`, kept from now on. With the cache full, the one read longest ago that
    // waits for nothing gives it its place.
    tbc::mut_a<Directory> keep(tbc::mut_a<State> state, std::string_view path) {
      if (auto* known = findMut(state, path)) {
        return *known;
      }

      if (state.directories.size() >= ExplorerLimits::directories) {
        std::size_t oldest = state.directories.size();

        for (std::size_t index = 0; index < state.directories.size(); ++index) {
          const auto& directory = *state.directories[index];
          if (directory.listing == 0 && directory.measuring == 0 && (oldest == state.directories.size() || directory.used < state.directories[oldest]->used)) {
            oldest = index;
          }
        }

        if (oldest != state.directories.size()) {
          static_cast<void>(state.directories.remove(oldest));
        }
      }

      auto& directory = state.directories.push(ds::makeBox<Directory>(state.memory, state.memory)).getMut();

      directory.path.assign(path);
      directory.used = ++state.clock;
      return directory;
    }

    // The piece of `text` a listing keeps a path or a name in.
    tbc::val_a<std::string_view> sliceOf(tbc::ref_a<ds::Vec<char, Memory>> text, std::uint32_t offset, std::uint16_t size) noexcept {
      const auto part = text.view().subspan(offset, size);

      return {part.data(), part.size()};
    }

    void settle(State& state) noexcept {
      if (state.in_flight != 0) {
        --state.in_flight;
      }

      ++state.revision;
    }

    // Whether the entries past the ones a measure covered hold a directory.
    bool holdsUnmeasured(const Directory& directory) noexcept {
      return std::ranges::any_of(directory.entries.view().subspan(std::min<std::size_t>(directory.measured, directory.entries.size())), [](const Entry& entry) {
        return entry.kind == FileKind::directory;
      });
    }

    // The entry of `changes` for exactly `path`.
    tbc::val_a<const Change*> exact(tbc::ref_a<Repository> repository, std::string_view path) noexcept {
      const auto changes = repository.changes.view();
      const auto found = std::ranges::lower_bound(changes, path, {}, [&](const Change& change) {
        return repository.path(change);
      });

      return found != changes.end() && repository.path(*found) == path ? std::to_address(found) : nullptr;
    }

    constexpr bool changed(FileState state) noexcept {
      return state != FileState::unchanged && state != FileState::ignored;
    }

    // The inspection of `path`, in flight or answered.
    tbc::val_a<const Inspection*> inspectionOf(tbc::ref_a<State> state, std::string_view path) noexcept {
      for (const auto& inspection : state.inspections) {
        if (inspection->asked.view() == path) {
          return &inspection.get();
        }
      }

      return nullptr;
    }

    // A place for the inspection of `path`: with all of them taken, the one read longest ago that
    // waits for nothing gives it its own.
    tbc::mut_a<Inspection> keepInspection(tbc::mut_a<State> state, std::string_view path) {
      if (state.inspections.size() >= ExplorerLimits::inspections) {
        std::size_t oldest = state.inspections.size();

        for (std::size_t index = 0; index < state.inspections.size(); ++index) {
          const auto& inspection = *state.inspections[index];
          if (inspection.waiting == 0 && (oldest == state.inspections.size() || inspection.used < state.inspections[oldest]->used)) {
            oldest = index;
          }
        }

        if (oldest != state.inspections.size()) {
          static_cast<void>(state.inspections.remove(oldest));
        }
      }

      auto& inspection = state.inspections.push(ds::makeBox<Inspection>(state.memory, state.memory)).getMut();

      inspection.asked.assign(path);
      inspection.used = ++state.clock;
      return inspection;
    }

  }

  Directory::Directory(Memory& memory)
      : path(memory),
        names(memory),
        entries(memory) {}

  std::string_view Directory::name(const Entry& entry) const noexcept {
    const auto part = names.view().subspan(entry.name, entry.name_size);

    return {part.data(), part.size()};
  }

  bool Directory::whole() const noexcept {
    return listed && entries.size() >= std::min<std::size_t>(total, ExplorerLimits::entries);
  }

  Repository::Repository(Memory& memory)
      : asked(memory),
        root(memory),
        branch(memory),
        base(memory),
        text(memory),
        changes(memory) {}

  std::string_view Repository::path(const Change& change) const noexcept {
    return sliceOf(text, change.path, change.path_size);
  }

  Worktrees::Worktrees(Memory& memory)
      : asked(memory),
        text(memory),
        items(memory) {}

  std::string_view Worktrees::path(const Checkout& checkout) const noexcept {
    return sliceOf(text, checkout.path, checkout.path_size);
  }

  std::string_view Worktrees::branch(const Checkout& checkout) const noexcept {
    return sliceOf(text, checkout.branch, checkout.branch_size);
  }

  std::string_view Worktrees::head(const Checkout& checkout) const noexcept {
    return sliceOf(text, checkout.head, checkout.head_size);
  }

  std::string_view Worktrees::holder(std::string_view path) const noexcept {
    std::string_view deepest;

    for (const auto& checkout : items) {
      const auto top = this->path(checkout);

      deepest = top.size() > deepest.size() && within(path, top) ? top : deepest;
    }

    return deepest;
  }

  bool Worktrees::covers(std::string_view path) const noexcept {
    return asked.view() == path || !holder(path).empty();
  }

  Review::Review(Memory& memory)
      : asked(memory),
        root(memory),
        source(memory),
        label(memory),
        text(memory),
        files(memory),
        command(memory) {}

  std::string_view Review::path(const Reviewed& file) const noexcept {
    return sliceOf(text, file.path, file.path_size);
  }

  std::string_view Review::flags(const Reviewed& file) const noexcept {
    return sliceOf(text, file.flags, file.flags_size);
  }

  bool Review::covers(std::string_view path) const noexcept {
    return asked.view() == path;
  }

  Touches::Touches(Memory& memory)
      : text(memory),
        items(memory) {}

  std::string_view Touches::path(const Touch& touch) const noexcept {
    return sliceOf(text, touch.path, touch.path_size);
  }

  Search::Search(Memory& memory)
      : root(memory),
        query(memory),
        text(memory),
        matches(memory) {}

  std::string_view Search::path(const Match& match) const noexcept {
    return sliceOf(text, match.path, match.path_size);
  }

  bool Search::of(std::string_view directory, std::string_view text_asked) const noexcept {
    return (known || waiting != 0) && root.view() == directory && query.view() == text_asked;
  }

  Inspection::Inspection(Memory& memory)
      : asked(memory),
        path(memory),
        target(memory),
        text(memory),
        subject(memory),
        diff(memory) {}

  State::State(Memory& made_in)
      : memory(made_in),
        directories(made_in),
        repository(made_in),
        worktrees(made_in),
        review(made_in),
        inspections(made_in),
        search(made_in),
        touches(made_in),
        home(made_in),
        remembered(made_in),
        outcomes(made_in),
        committed(made_in),
        carrying(made_in),
        carried(made_in),
        docked(made_in) {}

  Docked::Docked(Memory& memory)
      : kept(memory) {}

  Carried::Carried(Memory& memory)
      : bytes(memory),
        text(memory) {}

  Remembered::Remembered(Memory& memory)
      : machine(memory),
        root(memory),
        selected(memory) {}

  Standing standing(const Repository& repository, std::string_view path, bool directory) noexcept {
    const auto root = repository.root.view();
    if (root.empty() || !path.starts_with(root) || path.size() <= root.size() || path[root.size()] != '/') {
      return {};
    }

    // Past the root and its slash, which the test above found there.
    auto relative = path;

    relative.remove_prefix(root.size() + 1);

    Standing result;

    // A directory git ignores or does not track is named once, with a slash: what is below it
    // stands as it does.
    for (auto slash = relative.find('/'); slash != std::string_view::npos; slash = relative.find('/', slash + 1)) {
      if (const auto* above = exact(repository, {relative.data(), slash + 1})) {
        result.ignored = above->unstaged == FileState::ignored;
        result.unstaged = above->unstaged;
        return result;
      }
    }

    if (!directory) {
      if (const auto* change = exact(repository, relative)) {
        result = {.staged = change->staged, .unstaged = change->unstaged, .added = change->added, .removed = change->removed, .ignored = change->unstaged == FileState::ignored};
      }

      return result;
    }

    // Its own entry, `name/`, sorts first among the paths below it.
    const auto changes = repository.changes.view();
    auto found = std::ranges::lower_bound(changes, relative, {}, [&](const Change& change) {
      return repository.path(change);
    });

    for (; found != changes.end(); ++found) {
      const auto below = repository.path(*found);
      if (!below.starts_with(relative) || below.size() <= relative.size() || below[relative.size()] != '/') {
        // `name.ext` sorts between `name` and `name/`.
        if (below.starts_with(relative)) {
          continue;
        }

        break;
      }

      if (below.size() == relative.size() + 1) {
        result.ignored = found->unstaged == FileState::ignored;
        result.unstaged = found->unstaged;
      }

      if (changed(found->staged) || changed(found->unstaged)) {
        ++result.below;
      }
    }

    return result;
  }

  tbc::val_a<const Directory*> find(tbc::ref_a<State> state, std::string_view path) noexcept {
    for (const auto& directory : state.directories) {
      if (directory->path.view() == path) {
        return &directory.get();
      }
    }

    return nullptr;
  }

  tbc::val_a<const Inspection*> inspected(tbc::ref_a<State> state, std::string_view path) noexcept {
    const auto* inspection = inspectionOf(state, path);

    return inspection != nullptr && inspection->known ? inspection : nullptr;
  }

  bool mayAsk(const State& state) noexcept {
    return state.in_flight < ExplorerLimits::in_flight;
  }

  bool lacks(const State& state, const Need& need) noexcept {
    switch (need.kind) {
    case NeedKind::listing: {
      const auto* directory = find(state, need.path);

      return directory == nullptr || (directory->listing == 0 && !directory->failed && (directory->stale || !directory->whole()));
    }
    case NeedKind::sizes: {
      const auto* directory = find(state, need.path);

      return directory != nullptr && directory->listed && !directory->stale && directory->listing == 0 && directory->measuring == 0 && holdsUnmeasured(*directory);
    }
    case NeedKind::changes:
      return state.repository.waiting == 0 && (!state.repository.known || state.repository.stale || state.repository.asked.view() != need.path);
    case NeedKind::inspection:
      return inspectionOf(state, need.path) == nullptr;
    case NeedKind::search:
      // One search at a time: another root or query replaces it, the same one is not asked twice.
      return !state.search.of(need.path, need.text);
    case NeedKind::home:
      return !state.located && state.locating == 0;
    case NeedKind::touches:
      return state.touches.waiting == 0 && (!state.touches.known || state.touches.stale);
    case NeedKind::worktrees:
      return state.lists_worktrees && state.worktrees.waiting == 0 && (!state.worktrees.known || state.worktrees.stale || !state.worktrees.covers(need.path));
    case NeedKind::review:
      return state.reviews && state.review.waiting == 0 && (!state.review.known || state.review.stale || !state.review.covers(need.path));
    }

    return false;
  }

  tbc::val_a<ListDirectory> listing(const State& state, tbc::val_a<std::string_view> path) noexcept {
    const auto* directory = find(state, path);
    const auto held = directory == nullptr || directory->stale || !directory->listed ? 0 : directory->entries.size();

    return {.path = path, .skip = static_cast<std::uint32_t>(held), .limit = FileLimits::maximum_entries};
  }

  tbc::val_a<MeasureDirectory> measure(const State& state, tbc::val_a<std::string_view> path) noexcept {
    const auto* directory = find(state, path);

    return {.path = path, .skip = directory == nullptr ? 0 : directory->measured, .limit = FileLimits::maximum_entries};
  }

  tbc::val_a<FindPaths> search(const State& state, tbc::val_a<Need> need) noexcept {
    return {.root = need.path, .query = need.text, .kind = PathKindFilter::any, .limit = FindPaths::maximum_limit, .refresh = state.search.stale};
  }

  void asked(State& state, const Need& need, std::uint64_t request_id) {
    if (need.kind == NeedKind::search) {
      // Its answers keep coming while the index is read, and a later query ends it: it is no
      // request to wait for before asking for more. What the query before it found goes now,
      // so nothing of another query shows under this one.
      state.search.root.assign(need.path);
      state.search.query.assign(need.text);
      state.search.text.clear();
      state.search.matches.clear();
      state.search.waiting = request_id;
      state.search.known = false;
      state.search.truncated = false;
      state.search.stale = false;
      ++state.revision;
      return;
    }

    if (need.kind == NeedKind::touches) {
      // Who touched what is asked beside what a window lists, and holds none of it back.
      state.touches.waiting = request_id;
      state.touches.stale = false;
      return;
    }

    switch (need.kind) {
    case NeedKind::listing:
      keep(state, need.path).listing = request_id;
      break;
    case NeedKind::sizes:
      keep(state, need.path).measuring = request_id;
      break;
    case NeedKind::changes:
      state.repository.asked.assign(need.path);
      state.repository.waiting = request_id;
      break;
    case NeedKind::worktrees:
      // What is held is of another repository: the answer is new, whatever it lists.
      state.worktrees.known = state.worktrees.known && state.worktrees.covers(need.path);
      state.worktrees.asked.assign(need.path);
      state.worktrees.waiting = request_id;
      break;
    case NeedKind::review:
      state.review.known = state.review.known && state.review.covers(need.path);
      state.review.asked.assign(need.path);
      state.review.waiting = request_id;
      break;
    case NeedKind::inspection: {
      auto& inspection = keepInspection(state, need.path);

      inspection.waiting = request_id;
      break;
    }
    case NeedKind::search:
      break;
    case NeedKind::home:
      state.locating = request_id;
      break;
    case NeedKind::touches:
      break;
    }

    ++state.in_flight;
  }

  void applying(State& state, std::uint64_t request_id, bool undo) noexcept {
    state.applying = request_id;
    state.undone = undo;
  }

  void committing(State& state, std::uint64_t request_id) noexcept {
    state.committing = request_id;
  }

  bool receive(State& state, const DirectoryContents& listing) {
    auto* directory = findMut(state, listing.path);
    if (directory == nullptr || directory->listing != listing.request_id) {
      return false;
    }

    // The first page replaces what was kept: of a first read, or of one that went stale.
    if (listing.skip == 0) {
      directory->entries.clear();
      directory->names.clear();
      directory->measured = 0;
      directory->attempts = 0;
      directory->yields = 0;
    }

    for (const auto& entry : listing.entries) {
      if (directory->entries.size() == ExplorerLimits::entries) {
        break;
      }

      directory->entries.push({
          .name = static_cast<std::uint32_t>(directory->names.size()),
          .name_size = static_cast<std::uint16_t>(entry.name.size()),
          .kind = entry.kind,
          .directory = entry.directory,
          .size = entry.size,
          .identity = entry.identity,
      });

      directory->names.extend(std::span<const char>{entry.name});
    }

    // A page that brought nothing ends the reading, whatever the total says.
    directory->total = listing.entries.empty() ? static_cast<std::uint32_t>(directory->entries.size()) : listing.total;
    directory->listed = true;
    directory->failed = false;
    directory->stale = false;
    directory->listing = 0;
    directory->used = ++state.clock;
    settle(state);
    return true;
  }

  bool receive(State& state, const DirectorySizes& sizes) {
    auto* directory = findMut(state, sizes.path);
    if (directory == nullptr || directory->measuring != sizes.request_id) {
      return false;
    }

    // The sizes come in the listing's order, one for each directory of the page measured.
    std::size_t next = directory->measured;
    bool unfinished = false;

    for (const auto& size : sizes.sizes) {
      unfinished = unfinished || !size.complete;
      for (std::size_t step = 0; step < directory->entries.size(); ++step) {
        const auto index = (next + step) % directory->entries.size();
        auto& entry = directory->entries.atMut(index);
        if (entry.kind == FileKind::directory && directory->name(entry) == size.name) {
          entry.size = size.bytes;
          entry.measured = true;
          entry.complete = size.complete;
          next = index + 1;
          break;
        }
      }
    }

    directory->measuring = 0;
    if (unfinished && directory->attempts < ExplorerLimits::measure_attempts) {
      // The page is asked again: the runtime ran out of time.
      ++directory->attempts;
    } else {
      directory->measured = static_cast<std::uint32_t>(std::min<std::size_t>(directory->entries.size(), std::size_t{directory->measured} + FileLimits::maximum_entries));
      directory->attempts = 0;
      directory->yields = 0;
    }

    settle(state);
    return true;
  }

  bool receive(State& state, const RepositoryChanges& changes) {
    auto& repository = state.repository;
    if (repository.waiting == 0 || repository.waiting != changes.request_id) {
      return false;
    }

    repository.root.assign(changes.root);
    repository.branch.assign(changes.branch);
    repository.base.assign(changes.base);
    repository.ahead = changes.ahead;
    repository.truncated = changes.truncated;
    repository.text.clear();
    repository.changes.clear();
    repository.staged = 0;
    repository.unstaged = 0;
    repository.untracked = 0;
    for (const auto& change : changes.changes) {
      repository.changes.push({
          .path = static_cast<std::uint32_t>(repository.text.size()),
          .path_size = static_cast<std::uint16_t>(change.path.size()),
          .staged = change.staged,
          .unstaged = change.unstaged,
          .added = change.added,
          .removed = change.removed,
      });

      repository.text.extend(std::span<const char>{change.path});
      repository.staged += changed(change.staged) ? 1 : 0;
      repository.untracked += change.unstaged == FileState::untracked ? 1 : 0;
      repository.unstaged += changed(change.unstaged) && change.unstaged != FileState::untracked ? 1 : 0;
    }

    std::ranges::sort(repository.changes.viewMut(), {}, [&](const Change& change) {
      return repository.path(change);
    });

    repository.known = true;
    repository.stale = false;
    repository.waiting = 0;
    settle(state);
    return true;
  }

  bool receive(State& state, const ReviewChangeSet& answer) {
    auto& review = state.review;
    if (review.waiting == 0 || review.waiting != answer.request_id) {
      return false;
    }

    review.known = true;
    review.stale = false;
    review.refused = false;
    review.waiting = 0;
    review.truncated = answer.truncated;
    review.root.assign(answer.root);
    review.source.assign(answer.source);
    review.label.assign(answer.label);
    review.ran = answer.evidence.hasValue();
    review.command.assign(review.ran ? answer.evidence->command : std::string_view{});
    review.exit_code = review.ran ? answer.evidence->exit_code : 0;
    review.finished = review.ran ? answer.evidence->finished : 0;
    review.changed = review.ran ? answer.evidence->changed : 0;
    review.text.clear();
    review.files.clear();

    auto& text = review.text;
    const auto keep = [&text](std::string_view piece) {
      const auto offset = static_cast<std::uint32_t>(text.size());

      text.extend(std::span<const char>{piece});
      return offset;
    };

    for (const auto& told : answer.files) {
      review.files.push({
          .path = keep(told.path),
          .path_size = static_cast<std::uint16_t>(std::min<std::size_t>(told.path.size(), std::numeric_limits<std::uint16_t>::max())),
          .status = told.status,
          .group = told.group,
          .added = told.added,
          .removed = told.removed,
          .hunks = told.hunks,
          .viewed = told.viewed,
          .blockers = told.blockers,
          .folded = told.folded,
          .flags = keep(told.flags),
          .flags_size = static_cast<std::uint16_t>(told.flags.size()),
      });
    }

    review.pending = static_cast<std::uint32_t>(std::ranges::count_if(answer.comments, [](const ReviewCommentRow& comment) {
      return comment.state == ReviewCommentState::pending;
    }));

    settle(state);
    return true;
  }

  bool receive(State& state, const ReviewChanged& changed) noexcept {
    if (!state.review.known || state.review.root.view() != changed.root) {
      return false;
    }

    state.review.stale = true;
    return true;
  }

  bool receive(State& state, const RepositoryWorktrees& answer) {
    auto& worktrees = state.worktrees;
    if (worktrees.waiting == 0 || worktrees.waiting != answer.request_id) {
      return false;
    }

    // An answer that lists what the one before it did builds no row again: it comes each time
    // a pane did something.
    const bool same = worktrees.known && worktrees.truncated == answer.truncated && std::ranges::equal(worktrees.items, answer.worktrees, [&](const Checkout& held, const RepositoryWorktree& told) {
      return held.main == told.main && held.locked == told.locked && held.prunable == told.prunable && worktrees.path(held) == told.path && worktrees.branch(held) == told.branch && worktrees.head(held) == told.head;
    });

    worktrees.known = true;
    worktrees.stale = false;
    worktrees.waiting = 0;
    if (same) {
      if (state.in_flight != 0) {
        --state.in_flight;
      }

      return true;
    }

    worktrees.truncated = answer.truncated;
    worktrees.text.clear();
    worktrees.items.clear();

    auto& text = worktrees.text;
    const auto keep = [&text](std::string_view piece) {
      const auto offset = static_cast<std::uint32_t>(text.size());

      text.extend(std::span<const char>{piece});
      return offset;
    };

    for (const auto& told : answer.worktrees) {
      worktrees.items.push({
          .path = keep(told.path),
          .path_size = static_cast<std::uint16_t>(told.path.size()),
          .branch = keep(told.branch),
          .branch_size = static_cast<std::uint16_t>(told.branch.size()),
          .head = keep(told.head),
          .head_size = static_cast<std::uint16_t>(told.head.size()),
          .main = told.main,
          .locked = told.locked,
          .prunable = told.prunable,
      });
    }

    settle(state);
    return true;
  }

  bool receive(State& state, const FileInspection& inspection) {
    Inspection* awaited = nullptr;

    for (auto& candidate : state.inspections.viewMut()) {
      if (candidate->waiting != 0 && candidate->waiting == inspection.request_id) {
        awaited = &candidate.getMut();
      }
    }

    if (awaited == nullptr) {
      return false;
    }

    auto& kept = *awaited;

    kept.path.assign(inspection.path);
    kept.kind = inspection.kind;
    kept.size = inspection.size;
    kept.identity = inspection.identity;
    kept.target.assign(inspection.target);
    kept.binary = inspection.binary;
    kept.truncated = inspection.truncated;
    kept.text.assign(inspection.text);
    kept.commit.assign(inspection.commit);
    kept.committed_seconds = inspection.committed_seconds;
    kept.subject.assign(inspection.subject);
    kept.diff.assign(inspection.diff);
    kept.known = true;
    kept.waiting = 0;
    if (state.in_flight != 0) {
      --state.in_flight;
    }

    ++state.previews;
    return true;
  }

  namespace {

    // A place for the answer to `request`, when a transfer waits for it.
    tbc::val_a<Carried*> keepCarried(tbc::mut_a<State> state, std::uint64_t request, CarriedKind kind) {
      if (!std::ranges::contains(state.carrying, request)) {
        return nullptr;
      }

      state.carrying.retain([&](std::uint64_t waited) {
        return waited != request;
      });

      auto& kept = state.carried.push(Carried{state.memory});

      kept.request = request;
      kept.kind = kind;
      return &kept;
    }

  }

  void carrying(State& state, std::uint64_t request_id) {
    state.carrying.push(request_id);
  }

  bool receive(State& state, const FileChunk& chunk) {
    auto* kept = keepCarried(state, chunk.request_id, CarriedKind::chunk);
    if (kept == nullptr) {
      return false;
    }

    kept->offset = chunk.offset;
    kept->size = chunk.size;
    kept->end = chunk.end;
    kept->bytes.extend(chunk.bytes);
    return true;
  }

  bool receive(State& state, const FileWritten& written) {
    auto* kept = keepCarried(state, written.request_id, CarriedKind::written);
    if (kept == nullptr) {
      return false;
    }

    kept->size = written.size;
    kept->text.assign(written.partial);
    return true;
  }

  bool receive(State& state, const FileWriteEnded& ended) {
    auto* kept = keepCarried(state, ended.request_id, CarriedKind::ended);
    if (kept == nullptr) {
      return false;
    }

    kept->outcome = ended.outcome;
    kept->text.assign(ended.path);
    // The directory it arrived in lists one entry more.
    if (!ended.path.empty()) {
      invalidate(state, ended.path.substr(0, std::max<std::size_t>(ended.path.find_last_of('/'), 1)));
      ++state.revision;
    }

    return true;
  }

  ds::Option<Carried> carried(State& state, std::uint64_t request_id) {
    for (std::size_t index = 0; index < state.carried.size(); ++index) {
      if (state.carried[index].request == request_id) {
        return state.carried.remove(index);
      }
    }

    return ds::none;
  }

  bool receive(State& state, const FilesChanged& changed) {
    // The source of a file that moved to another machine, sent to the trash once it arrived.
    if (auto* kept = keepCarried(state, changed.request_id, CarriedKind::trashed)) {
      kept->outcome = changed.results.empty() ? FileOutcome::failed : changed.results.front().outcome;
      // The path the runtime gave what it made: a directory that takes another name says which.
      if (!changed.results.empty()) {
        kept->text.assign(changed.results.front().path);
      }

      invalidate(state, {});
      ++state.revision;
      return true;
    }

    if (state.applying == 0 || state.applying != changed.request_id) {
      return false;
    }

    state.outcomes.clear();
    for (const auto& result : changed.results) {
      state.outcomes.push({.outcome = result.outcome, .path = ds::String<Memory>{state.memory, result.path}});
    }

    state.undoable = changed.undoable;
    state.applying = 0;
    state.error.assign({});
    ++state.settled;
    invalidate(state, {});
    ++state.revision;
    return true;
  }

  bool receive(State& state, const ChangesCommitted& committed) {
    if (state.committing == 0 || state.committing != committed.request_id) {
      return false;
    }

    state.committed.clear();
    ds::formatTo(state.committed, "{} {}", committed.commit, committed.subject);
    state.committing = 0;
    state.error.assign({});
    state.repository.stale = true;
    state.review.stale = state.review.known;
    ++state.settled;
    ++state.revision;
    return true;
  }

  bool receive(State& state, const HomeLocated& located) {
    if (state.locating == 0 || state.locating != located.request_id) {
      return false;
    }

    state.home.assign(located.path);
    state.located = true;
    state.locating = 0;
    settle(state);
    return true;
  }

  void recalling(State& state, std::uint64_t request_id) noexcept {
    state.recalling = request_id;
    state.recall = Recall::asked;
  }

  bool receive(State& state, const PlacesKept& kept) {
    if (state.recalling == 0 || state.recalling != kept.request_id) {
      return false;
    }

    state.remembered.clear();
    for (const auto& place : kept.places) {
      auto& remembered = state.remembered.push(Remembered{state.memory});

      remembered.letter = static_cast<char>(place.letter);
      remembered.machine.assign(place.machine);
      remembered.root.assign(place.root);
      remembered.selected.assign(place.selected);
    }

    state.remembered_jump = kept.jump;
    state.recalling = 0;
    state.recall = Recall::answered;
    return true;
  }

  void dock(State& state, std::uint64_t pane) {
    if (docked(state, pane) == nullptr) {
      state.docked.push(ds::makeBox<Docked>(state.memory, state.memory)).getMut().pane = pane;
      ++state.revision;
    }
  }

  bool receive(State& state, const ExplorerKept& kept) {
    for (auto& docked : state.docked.viewMut()) {
      if (docked->pane == kept.pane_id) {
        docked.getMut().kept.resize(Codec::encodedSize(kept));
        static_cast<void>(Codec::encode(kept, docked.getMut().kept.viewMut()));
        ++state.revision;
        return true;
      }
    }

    return false;
  }

  void undock(State& state, std::uint64_t pane) noexcept {
    if (state.docked.retain([pane](const ds::Box<Docked, Memory>& docked) {
          return docked->pane != pane;
        }) != 0) {
      ++state.revision;
    }
  }

  tbc::val_a<const Docked*> docked(tbc::ref_a<State> state, std::uint64_t pane) noexcept {
    for (const auto& docked : state.docked) {
      if (docked->pane == pane) {
        return &*docked;
      }
    }

    return nullptr;
  }

  bool receive(State& state, const FileTouches& answer) {
    auto& touches = state.touches;
    if (touches.waiting == 0 || touches.waiting != answer.request_id) {
      return false;
    }

    // An answer that says what the last one said changes nothing a window shows.
    const bool same = touches.known && touches.truncated == answer.truncated && std::ranges::equal(touches.items, answer.touches, [&](const Touch& held, const FileTouch& told) {
      return held.seconds == told.seconds && held.size == told.size && held.pane == told.pane_id && held.actor == told.actor && held.provider == told.provider && held.verb.view() == told.verb && touches.path(held) == told.path;
    });

    touches.waiting = 0;
    touches.known = true;
    if (same) {
      return true;
    }

    touches.text.clear();
    touches.items.clear();
    touches.truncated = answer.truncated;
    for (const auto& told : answer.touches) {
      Touch touch{.path = static_cast<std::uint32_t>(touches.text.size()), .path_size = static_cast<std::uint16_t>(told.path.size()), .actor = told.actor, .provider = told.provider, .pane = told.pane_id, .seconds = told.seconds, .size = told.size};

      touch.verb.assign(told.verb);
      touches.items.push(touch);
      touches.text.extend(std::span<const char>{told.path});
    }

    ++touches.revision;
    return true;
  }

  bool receive(State& state, const PathResults& results) {
    auto& search = state.search;
    if (results.request_id == 0 || results.request_id != search.waiting || results.root != search.root.view()) {
      return false;
    }

    search.text.clear();
    search.matches.clear();
    for (const auto& match : results.matches) {
      // A path too long for a row's text is left out; the runtime sends none that long.
      if (match.path.empty() || match.path.size() > std::numeric_limits<std::uint16_t>::max()) {
        continue;
      }

      search.matches.push({
          .path = static_cast<std::uint32_t>(search.text.size()),
          .path_size = static_cast<std::uint16_t>(match.path.size()),
          .directory = match.kind == PathKind::directory,
          .state = stateOf(match.change),
      });

      search.text.extend(std::span<const char>{match.path});
    }

    search.known = true;
    search.truncated = results.truncated;
    search.waiting = results.complete ? 0 : search.waiting;
    ++state.revision;
    return true;
  }

  namespace {

    // The runtime refused the listing or the sizes `request` asked of a directory: true when it
    // was one of them.
    bool failDirectory(State& state, std::uint64_t request) {
      bool ours = false;

      for (auto& directory : state.directories.viewMut()) {
        if (directory->listing == request) {
          directory.getMut().listing = 0;
          directory.getMut().failed = true;
          directory.getMut().listed = true;
          directory.getMut().stale = false;
          directory.getMut().entries.clear();
          directory.getMut().names.clear();
          directory.getMut().total = 0;
          ours = true;
        } else if (directory->measuring == request) {
          // The runtime refuses the sizes that gave way to a listing, and they are asked for
          // again; what it refuses each time is left as it is.
          directory.getMut().measuring = 0;
          if (directory->yields < ExplorerLimits::measure_yields) {
            ++directory.getMut().yields;
          } else {
            directory.getMut().measured = static_cast<std::uint32_t>(directory->entries.size());
          }

          ours = true;
        }
      }

      return ours;
    }

    // The repository's changes, the review, the worktrees and the inspections the runtime refused:
    // true when `request` asked for one of them.
    bool failListings(State& state, std::uint64_t request) {
      bool ours = false;

      if (state.repository.waiting == request) {
        state.repository.waiting = 0;
        state.repository.known = true;
        state.repository.stale = false;
        state.repository.root.clear();
        state.repository.changes.clear();
        ours = true;
      }

      // A review the runtime refused lists nothing, until the window asks again.
      if (request != 0 && state.review.waiting == request) {
        state.review.waiting = 0;
        state.review.known = true;
        state.review.stale = false;
        state.review.refused = true;
        state.review.root.clear();
        state.review.files.clear();
        ours = true;
      }

      // Worktrees the runtime refused are none, until the window asks again.
      if (request != 0 && state.worktrees.waiting == request) {
        state.worktrees.waiting = 0;
        state.worktrees.known = true;
        state.worktrees.stale = false;
        state.worktrees.items.clear();
        ours = true;
      }

      for (auto& inspection : state.inspections.viewMut()) {
        if (inspection->waiting == request) {
          inspection.getMut().waiting = 0;
          inspection.getMut().known = true;
          inspection.getMut().path.clear();
          ours = true;
        }
      }

      return ours;
    }

  }

  bool fail(State& state, const RequestFailed& failure) {
    const auto request = failure.request_id;

    // A failure that answers no request is none of the explorer's: what waits for no answer
    // would take it for its own.
    if (request == 0) {
      return false;
    }

    if (auto* kept = keepCarried(state, request, CarriedKind::failed)) {
      kept->text.assign(runtime::utf8Prefix(failure.message, ExplorerLimits::error_bytes));
      return true;
    }

    // A runtime that refused to say what it keeps keeps nothing to take.
    if (request != 0 && state.recalling == request) {
      state.recalling = 0;
      state.recall = Recall::answered;
      state.remembered.clear();
      state.remembered_jump = 0;
      return true;
    }

    // Touches the runtime refused are none, and are not asked again until a pane stirs.
    if (request != 0 && state.touches.waiting == request) {
      state.touches.waiting = 0;
      state.touches.known = true;
      return true;
    }

    // A search the runtime refused found nothing, and is not asked again as it is.
    if (request != 0 && state.search.waiting == request) {
      state.search.waiting = 0;
      state.search.known = true;
      state.search.text.clear();
      state.search.matches.clear();
      ++state.revision;
      return true;
    }

    bool ours = failDirectory(state, request);

    ours = failListings(state, request) || ours;

    // A runtime that does not say its home is not asked again: `~` stands for nothing there.
    if (request != 0 && state.locating == request) {
      state.locating = 0;
      state.located = true;
      ours = true;
    }

    if (ours) {
      settle(state);
      return true;
    }

    if (request == 0 || (state.applying != request && state.committing != request)) {
      return false;
    }

    state.applying = state.applying == request ? 0 : state.applying;
    state.committing = state.committing == request ? 0 : state.committing;
    state.error.assign(runtime::utf8Prefix(failure.message, ExplorerLimits::error_bytes));
    ++state.settled;
    ++state.revision;
    return true;
  }

  bool receive(State& state, const NvimFilesWritten& written) {
    if (written.paths.empty()) {
      invalidate(state, {});
    }

    for (const auto path : written.paths) {
      invalidate(state, path.substr(0, std::max<std::size_t>(path.find_last_of('/'), 1)));
    }

    ++state.revision;
    return true;
  }

  void relist(State& state, std::string_view path) noexcept {
    for (auto& directory : state.directories.viewMut()) {
      if (directory->path.view() == path && directory->listing == 0) {
        directory.getMut().stale = true;
        directory.getMut().failed = false;
      }
    }
  }

  void invalidate(State& state, std::string_view path) noexcept {
    for (auto& directory : state.directories.viewMut()) {
      if (path.empty() || directory->path.view() == path) {
        directory.getMut().stale = true;
        directory.getMut().failed = false;
      }
    }

    state.repository.stale = true;
    state.review.stale = state.review.known;
    // What a filter found may name what is gone: it is asked again.
    if (state.search.known || state.search.waiting != 0) {
      state.search.known = false;
      state.search.waiting = 0;
      state.search.stale = true;
    }

    stir(state);
    // A preview in flight is still answered; the ones kept are asked for again.
    state.inspections.retain([&](const ds::Box<Inspection, Memory>& inspection) {
      return inspection->waiting != 0 || (!path.empty() && !inspection->asked.view().starts_with(path));
    });
  }

  void stir(State& state) noexcept {
    state.touches.stale = state.touches.known;
    // A command may have added or removed a worktree, as `git worktree add` does.
    state.worktrees.stale = state.worktrees.known;
  }

  void reset(State& state) noexcept {
    state.touches.waiting = 0;
    state.touches.stale = state.touches.known;
    for (auto& directory : state.directories.viewMut()) {
      directory.getMut().listing = 0;
      directory.getMut().measuring = 0;
      directory.getMut().stale = true;
    }

    state.repository.waiting = 0;
    state.repository.stale = true;
    state.worktrees.waiting = 0;
    state.worktrees.stale = true;
    state.review.waiting = 0;
    state.review.stale = true;
    state.search.waiting = 0;
    state.search.known = false;
    state.locating = 0;
    // The runtime that answers next may keep other places, or none: it is asked again, and what
    // an answer not yet taken said stays to take.
    state.recalling = 0;
    state.recall = state.recall == Recall::answered ? Recall::answered : Recall::unasked;
    state.inspections.clear();
    state.applying = 0;
    state.committing = 0;
    state.in_flight = 0;
    // The runtime that answers next says again which panes are explorers.
    state.docked.clear();
    // What a transfer asked of the connection that ended is answered by none.
    state.carrying.clear();
    state.carried.clear();
    ++state.epoch;
  }

}
