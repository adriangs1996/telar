module telar.runtime.review.diff;

import std;
import telar.base.memory.allocators;
import telar.base.ds;
import telar.base.text;
import telar.wire.review;

namespace telar::runtime {

  namespace {

    // The next NUL-ended record of `output`, taken from it; none when no NUL is left.
    ds::Option<std::string_view> record(std::string_view& output) noexcept {
      const auto end = output.find('\0');
      if (end == std::string_view::npos) {
        return ds::none;
      }

      const auto taken = output.substr(0, end);

      output.remove_prefix(end + 1);
      return taken;
    }

    // The next line of `text`, without its newline, taken from it.
    std::string_view line(std::string_view& text) noexcept {
      const auto end = text.find('\n');
      const auto taken = text.substr(0, end);

      text.remove_prefix(end == std::string_view::npos ? text.size() : end + 1);
      return taken;
    }

    ReviewStatus statusOf(char letter) noexcept {
      switch (letter) {
      case 'A':
      case 'C':
        return ReviewStatus::added;
      case 'D':
        return ReviewStatus::deleted;
      case 'R':
        return ReviewStatus::renamed;
      case 'T':
        return ReviewStatus::type_changed;
      default:
        return ReviewStatus::modified;
      }
    }

    // `a[,b]` of a hunk header: a start and a count, which is one when it is left out.
    bool range(std::string_view text, std::uint32_t& start, std::uint32_t& count) noexcept {
      const auto comma = text.find(',');
      const auto first = parseExact<std::uint32_t>(text.substr(0, comma));
      const auto second = comma == std::string_view::npos ? ds::Option<std::uint32_t>{1} : parseExact<std::uint32_t>(text.substr(comma + 1));

      if (!first || !second) {
        return false;
      }

      start = *first;
      count = *second;
      return true;
    }

    // `@@ -a,b +c,d @@ ...`.
    bool header(std::string_view text, ReviewHunk& hunk) noexcept {
      if (!text.starts_with("@@ -")) {
        return false;
      }

      text.remove_prefix(4);

      const auto space = text.find(' ');
      if (space == std::string_view::npos || space + 1 >= text.size() || text[space + 1] != '+') {
        return false;
      }

      const auto rest = text.substr(space + 2);
      const auto end = rest.find(' ');

      return range(text.substr(0, space), hunk.old_start, hunk.old_count) && end != std::string_view::npos && range(rest.substr(0, end), hunk.new_start, hunk.new_count);
    }

    bool wordByte(char byte) noexcept {
      return (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') || (byte >= '0' && byte <= '9') || byte == '_' || static_cast<unsigned char>(byte) >= 0x80;
    }

    // Where the bytes two lines share from their start end, backed off to the start of the word
    // the first difference is in.
    std::size_t sharedPrefix(std::string_view one, std::string_view other) noexcept {
      std::size_t shared = 0;

      while (shared < one.size() && shared < other.size() && one[shared] == other[shared]) {
        ++shared;
      }

      const bool split = shared < one.size() && shared < other.size() && shared > 0 && wordByte(one[shared - 1]) && (wordByte(one[shared]) || wordByte(other[shared]));
      if (split) {
        while (shared > 0 && wordByte(one[shared - 1])) {
          --shared;
        }
      }

      return shared;
    }

    // How many bytes two lines share at their end, never into `prefix`, backed off to the end of
    // the word the last difference is in.
    std::size_t sharedSuffix(std::string_view one, std::string_view other, std::size_t prefix) noexcept {
      std::size_t shared = 0;

      while (shared + prefix < one.size() && shared + prefix < other.size() && one[one.size() - 1 - shared] == other[other.size() - 1 - shared]) {
        ++shared;
      }

      const auto at = [](std::string_view text, std::size_t from_end) {
        return text[text.size() - 1 - from_end];
      };

      const bool split = shared > 0 && shared + prefix < one.size() && shared + prefix < other.size() && wordByte(at(one, shared - 1)) && (wordByte(at(one, shared)) || wordByte(at(other, shared)));

      if (split) {
        while (shared > 0 && wordByte(at(one, shared - 1))) {
          --shared;
        }
      }

      return shared;
    }

    bool space(char byte) noexcept {
      return byte == ' ' || byte == '\t' || byte == '\r' || byte == '\v' || byte == '\f';
    }

    std::string_view trimmed(std::string_view text) noexcept {
      while (!text.empty() && space(text.front())) {
        text.remove_prefix(1);
      }

      while (!text.empty() && space(text.back())) {
        text.remove_suffix(1);
      }

      return text;
    }

    // A file mode as git's raw record writes it, in octal; zero for anything else.
    std::uint32_t octal(std::string_view text) noexcept {
      std::uint32_t value = 0;

      for (const char digit : text) {
        if (digit < '0' || digit > '7') {
          return 0;
        }

        value = value * 8 + static_cast<std::uint32_t>(digit - '0');
      }

      return value;
    }

    // The bytes of a hunk's lines of one kind that are not spaces, one after another.
    struct Spaceless {
      const ChangeSet& set;
      std::span<const ReviewLine> lines;
      ReviewLineKind kind;
      std::size_t line = 0;
      std::size_t at = 0;

      // The next byte, or -1 past the last.
      int next() noexcept {
        for (; line < lines.size(); ++line) {
          const auto text = lines[line].kind == kind ? set.text(lines[line].text) : std::string_view{};

          while (at < text.size()) {
            const char byte = text[at++];

            if (!space(byte)) {
              return static_cast<unsigned char>(byte);
            }
          }

          at = 0;
        }

        return -1;
      }
    };

    // Lines `first` to `first + count` of a hunk, trimmed, blank ones left out, one after another.
    struct Block {
      std::uint64_t hash = 0;
      std::uint32_t hunk = 0;
      std::uint32_t first_line = 0;
      std::uint32_t line_count = 0;
      // The run it is a side of: a run's removed lines are not moved to its added ones.
      std::uint32_t run = 0;
      bool removed = false;
      // Its first line in its file: the old one for removed lines, the new one for added ones.
      std::uint32_t line = 0;
      ReviewText path;
      bool paired = false;
    };

    bool sameBlock(const ChangeSet& set, const Block& one, const Block& other) {
      const auto one_lines = set.lines(set.allHunks()[one.hunk]).subspan(one.first_line, one.line_count);
      const auto other_lines = set.lines(set.allHunks()[other.hunk]).subspan(other.first_line, other.line_count);
      std::size_t at = 0;

      for (const auto& kept : one_lines) {
        const auto text = trimmed(set.text(kept.text));
        if (text.empty()) {
          continue;
        }

        while (at < other_lines.size() && trimmed(set.text(other_lines[at].text)).empty()) {
          ++at;
        }

        if (at == other_lines.size() || trimmed(set.text(other_lines[at].text)) != text) {
          return false;
        }

        ++at;
      }

      while (at < other_lines.size() && trimmed(set.text(other_lines[at].text)).empty()) {
        ++at;
      }

      return at == other_lines.size();
    }

  }

  ChangeSet::ChangeSet(ConcurrentMemory& memory)
      : memory_(memory),
        text_(memory),
        files_(memory),
        hunks_(memory),
        lines_(memory),
        moves_(memory) {}

  void ChangeSet::clear() noexcept {
    text_.clear();
    files_.clear();
    hunks_.clear();
    lines_.clear();
    moves_.clear();
    truncated_ = false;
  }

  ReviewText ChangeSet::keep(std::string_view piece) {
    const ReviewText kept{.offset = static_cast<std::uint32_t>(text_.size()), .size = static_cast<std::uint32_t>(piece.size())};

    text_.extend(std::span<const char>{piece});
    return kept;
  }

  std::string_view ChangeSet::text(ReviewText piece) const noexcept {
    return std::string_view{text_.data(), text_.size()}.substr(piece.offset, piece.size);
  }

  bool ChangeSet::parse(std::string_view output) {
    clear();
    if (output.empty()) {
      return true;
    }

    return parseRecords(output) && parsePatch(output);
  }

  // The raw records, then the numstat ones, then an empty record before the patch.
  bool ChangeSet::parseRecords(std::string_view& output) {
    while (output.starts_with(':')) {
      const auto status = record(output);
      const auto path = status ? record(output) : ds::none;
      if (!path || status->size() < 2) {
        return false;
      }

      const char letter = status->back() >= '0' && status->back() <= '9' ? (*status)[status->find_last_of(' ') + 1] : status->back();
      // A rename or a copy names where the file was, then where it is.
      const bool moved = letter == 'R' || letter == 'C';
      const auto target = moved ? record(output) : path;

      if (!target) {
        return false;
      }

      if (files_.size() == ReviewLimits::files) {
        truncated_ = true;
        continue;
      }

      // `:old new old-blob new-blob status`.
      const bool modes = status->size() >= 14;
      ReviewFile file{.path = keep(*target), .status = statusOf(letter), .old_mode = modes ? octal(status->substr(1, 6)) : 0, .new_mode = modes ? octal(status->substr(8, 6)) : 0};

      if (letter == 'R') {
        file.old_path = keep(*path);
      }

      files_.push(file);
    }

    for (std::size_t index = 0;; ++index) {
      auto counts = record(output);
      if (!counts || counts->empty()) {
        break;
      }

      // A rename names its paths in records of their own after the counts.
      if (counts->ends_with('\t')) {
        static_cast<void>(record(output));
        static_cast<void>(record(output));
      }

      if (index >= files_.size()) {
        continue;
      }

      auto& file = files_.atMut(index);
      const auto tab = counts->find('\t');
      const auto added = counts->substr(0, tab);
      const auto rest = tab == std::string_view::npos ? std::string_view{} : counts->substr(tab + 1);
      const auto removed = rest.substr(0, rest.find('\t'));

      file.binary = added == "-" && removed == "-";
      file.added = parseExact<std::uint32_t>(added).valueOr(0);
      file.removed = parseExact<std::uint32_t>(removed).valueOr(0);
    }

    return true;
  }

  void ChangeSet::finishHunk(std::size_t file, ReviewHunk& hunk, std::uint64_t path_hash) {
    auto id = path_hash;

    for (const auto& kept : lines(hunk)) {
      constexpr ds::Array<char, 3> markers{' ', '-', '+'};
      const char marker = markers[std::to_underlying(kept.kind)];

      id = fnv1a64(std::string_view{&marker, 1}, id);
      id = fnv1a64(text(kept.text), id);
      id = fnv1a64("\n", id);
    }

    Spaceless removed{.set = *this, .lines = lines(hunk), .kind = ReviewLineKind::removed};
    Spaceless added{.set = *this, .lines = lines(hunk), .kind = ReviewLineKind::added};
    int one = 0;
    int other = 0;

    do {
      one = removed.next();
      other = added.next();
    } while (one == other && one != -1);

    hunk.id = id;
    hunk.whitespace = one == other;
    hunks_.push(hunk);
    ++files_.atMut(file).hunk_count;
  }

  bool ChangeSet::parsePatch(std::string_view patch) {
    constexpr auto none = std::numeric_limits<std::size_t>::max();
    std::size_t section = 0;
    // The file whose section is read, or none past the files the records named.
    std::size_t file = none;
    std::uint64_t path_hash = 0;
    std::size_t file_bytes = 0;
    ReviewHunk hunk;
    std::uint32_t old_left = 0;
    std::uint32_t new_left = 0;
    bool in_hunk = false;

    const auto kept = [&] {
      return file != none && !files_[file].too_large;
    };

    const auto close = [&] {
      if (in_hunk && kept()) {
        finishHunk(file, hunk, path_hash);
      }

      in_hunk = false;
    };

    while (!patch.empty()) {
      const auto text = line(patch);

      if (in_hunk && (old_left > 0 || new_left > 0) && !text.empty() && (text[0] == ' ' || text[0] == '-' || text[0] == '+')) {
        const auto kind = text[0] == ' ' ? ReviewLineKind::context : text[0] == '-' ? ReviewLineKind::removed : ReviewLineKind::added;

        if (kind != ReviewLineKind::added) {
          old_left -= old_left > 0 ? 1 : 0;
        }

        if (kind != ReviewLineKind::removed) {
          new_left -= new_left > 0 ? 1 : 0;
        }

        file_bytes += text.size();
        if (kept() && file_bytes > ReviewLimits::file_hunk_bytes) {
          // What the file kept goes: it shows none of its hunks rather than some.
          const auto first = files_[file].first_hunk;

          files_.atMut(file).too_large = true;
          files_.atMut(file).hunk_count = 0;
          hunks_.truncate(first);
          lines_.truncate(hunks_.empty() ? 0 : hunks_.back().first_line + hunks_.back().line_count);
        }

        if (kept()) {
          const auto piece = keep(text.substr(1));

          lines_.push({.kind = kind, .text = piece});
          ++hunk.line_count;
        }

        continue;
      }

      if (text.starts_with('\\')) {
        if (in_hunk && kept() && !lines_.empty()) {
          lines_.atMut(lines_.size() - 1).newline = false;
        }

        continue;
      }

      if (text.starts_with("diff --git ")) {
        close();
        file = section < files_.size() ? section : none;
        ++section;
        file_bytes = 0;
        if (file != none) {
          files_.atMut(file).first_hunk = static_cast<std::uint32_t>(hunks_.size());
          path_hash = fnv1a64(this->text(files_[file].path));
          path_hash = fnv1a64(std::string_view{"\0", 1}, path_hash);
        }

        continue;
      }

      if (text.starts_with("Binary files ") && file != none) {
        files_.atMut(file).binary = true;
        continue;
      }

      if (text.starts_with("@@ ")) {
        close();
        hunk = {};
        if (!header(text, hunk)) {
          return false;
        }

        hunk.first_line = static_cast<std::uint32_t>(lines_.size());
        old_left = hunk.old_count;
        new_left = hunk.new_count;
        in_hunk = true;
      }
    }

    close();
    return true;
  }

  void ChangeSet::addUntracked(std::string_view path, std::string_view content) {
    if (files_.size() == ReviewLimits::files) {
      truncated_ = true;
      return;
    }

    ReviewFile file{.path = keep(path), .status = ReviewStatus::added, .first_hunk = static_cast<std::uint32_t>(hunks_.size())};

    file.binary = content.contains('\0');
    if (file.binary) {
      files_.push(file);
      return;
    }

    if (content.size() > ReviewLimits::file_hunk_bytes) {
      file.too_large = true;
      file.added = static_cast<std::uint32_t>(std::ranges::count(content, '\n'));
      files_.push(file);
      return;
    }

    ReviewHunk hunk{.old_start = 0, .old_count = 0, .new_start = 1, .first_line = static_cast<std::uint32_t>(lines_.size())};

    while (!content.empty()) {
      const bool ended = content.contains('\n');
      const auto text = line(content);

      const auto piece = keep(text);

      lines_.push({.kind = ReviewLineKind::added, .newline = ended, .text = piece});
      ++hunk.line_count;
    }

    hunk.new_count = hunk.line_count;
    file.added = hunk.line_count;
    files_.push(file);
    if (hunk.line_count > 0) {
      auto path_hash = fnv1a64(path);

      path_hash = fnv1a64(std::string_view{"\0", 1}, path_hash);
      finishHunk(files_.size() - 1, hunk, path_hash);
    }
  }

  void ChangeSet::classify(std::span<const std::string_view> folded) {
    for (auto& file : files_.viewMut()) {
      const auto path = text(file.path);

      file.folded = file.binary || std::ranges::find(folded, path) != folded.end();
      file.group = file.folded ? ReviewGroup::folded : groupOf(path);
      if (file.folded) {
        // A folded file sends no content.
        file.hunk_count = 0;
      }
    }
  }

  void ChangeSet::flag(std::size_t file, std::string_view names, std::uint32_t count) {
    const auto kept = keep(names);

    files_.atMut(file).flags = kept;
    files_.atMut(file).flag_count = count;
  }

  void ChangeSet::order() {
    const std::string_view all{text_.data(), text_.size()};

    std::ranges::stable_sort(files_.viewMut(), [&](const ReviewFile& one, const ReviewFile& other) {
      if (one.flag_count != other.flag_count) {
        return one.flag_count > other.flag_count;
      }

      if (one.group != other.group) {
        return one.group < other.group;
      }

      return all.substr(one.path.offset, one.path.size) < all.substr(other.path.offset, other.path.size);
    });
  }

  void ChangeSet::findMoves() {
    moves_.clear();

    ds::Vec<Block, ConcurrentMemory> blocks{memory_};
    ds::Vec<ReviewRun, ConcurrentMemory> runs{memory_};
    std::uint32_t run_number = 0;

    for (const auto& file : files_.view()) {
      for (std::uint32_t place = 0; place < file.hunk_count; ++place) {
        const auto index = file.first_hunk + place;
        const auto& hunk = hunks_[index];
        const auto kept = lines(hunk);

        const auto add = [&](std::uint32_t first, std::uint32_t count, bool removed, std::uint32_t line) {
          std::uint64_t hash = fnv1a64_basis;
          std::uint32_t full = 0;

          for (const auto& one : kept.subspan(first, count)) {
            const auto piece = trimmed(text(one.text));

            if (!piece.empty()) {
              hash = fnv1a64(piece, hash);
              hash = fnv1a64("\n", hash);
              ++full;
            }
          }

          if (full >= ReviewLimits::moved_lines) {
            blocks.push({.hash = hash, .hunk = index, .first_line = first, .line_count = count, .run = run_number, .removed = removed, .line = line, .path = file.path});
          }
        };

        runsOf(kept, hunk.new_start, runs);
        for (const auto& run : runs.view()) {
          // The old line of the run's first: the hunk's first, past the old lines before it.
          auto old_line = hunk.old_start;

          for (std::uint32_t before = 0; before < run.first_line; ++before) {
            old_line += kept[before].kind != ReviewLineKind::added ? 1U : 0U;
          }

          ++run_number;
          if (run.removed > 0) {
            add(run.first_line, run.removed, true, old_line);
          }

          if (run.added > 0) {
            add(run.first_line + run.removed, run.added, false, run.new_start);
          }
        }
      }
    }

    std::ranges::stable_sort(blocks.viewMut(), {}, &Block::hash);

    // Each removed block goes with the first added block of the same lines elsewhere; equal
    // hashes are checked line by line, and a few at most, so crafted collisions cost little.
    constexpr std::size_t most_tries = 8;
    auto all = blocks.viewMut();

    for (std::size_t group = 0, end = 0; group < all.size(); group = end) {
      end = group;
      while (end < all.size() && all[end].hash == all[group].hash) {
        ++end;
      }

      for (std::size_t one = group; one < end; ++one) {
        const Block removed = all[one];
        std::size_t tries = 0;

        for (std::size_t other = group; removed.removed && other < end && tries < most_tries; ++other) {
          const Block added = all[other];

          if (added.removed || added.paired || added.run == removed.run) {
            continue;
          }

          ++tries;
          if (!sameBlock(*this, removed, added)) {
            continue;
          }

          all[other].paired = true;
          moves_.push({.hunk = removed.hunk, .first_line = removed.first_line, .line_count = removed.line_count, .removed = true, .path = added.path, .line = added.line});
          moves_.push({.hunk = added.hunk, .first_line = added.first_line, .line_count = added.line_count, .removed = false, .path = removed.path, .line = removed.line});
          break;
        }
      }
    }

    std::ranges::sort(moves_.viewMut(), [](const ReviewMove& one, const ReviewMove& other) {
      return one.hunk != other.hunk ? one.hunk < other.hunk : one.first_line < other.first_line;
    });
  }

  std::span<const ReviewMove> ChangeSet::moves(const ReviewHunk& hunk) const noexcept {
    const auto index = static_cast<std::uint32_t>(&hunk - hunks_.data());
    const auto [first, last] = std::ranges::equal_range(moves_.view(), index, {}, &ReviewMove::hunk);

    return {first, last};
  }

  std::span<const ReviewFile> ChangeSet::files() const noexcept {
    return files_.view();
  }

  std::span<const ReviewHunk> ChangeSet::hunks(const ReviewFile& file) const noexcept {
    return hunks_.view().subspan(file.first_hunk, file.hunk_count);
  }

  std::span<const ReviewHunk> ChangeSet::allHunks() const noexcept {
    return hunks_.view();
  }

  std::span<const ReviewLine> ChangeSet::lines(const ReviewHunk& hunk) const noexcept {
    return lines_.view().subspan(hunk.first_line, hunk.line_count);
  }

  const ReviewFile* ChangeSet::find(std::string_view path) const noexcept {
    for (const auto& file : files_.view()) {
      if (text(file.path) == path) {
        return &file;
      }
    }

    return nullptr;
  }

  bool ChangeSet::truncated() const noexcept {
    return truncated_;
  }

  std::uint32_t ChangeSet::added() const noexcept {
    std::uint32_t total = 0;

    for (const auto& file : files_.view()) {
      total += file.added;
    }

    return total;
  }

  std::uint32_t ChangeSet::removed() const noexcept {
    std::uint32_t total = 0;

    for (const auto& file : files_.view()) {
      total += file.removed;
    }

    return total;
  }

  ReviewGroup groupOf(std::string_view path) noexcept {
    const auto slash = path.find_last_of('/');
    const auto name = slash == std::string_view::npos ? path : path.substr(slash + 1);
    const bool in_tests = path.starts_with("tests/") || path.contains("/tests/");

    if (in_tests || name.contains("_test.") || name.contains(".test.") || name.contains("_spec.")) {
      return ReviewGroup::tests;
    }

    if (name.ends_with(".md") || path.starts_with("docs/") || path.contains("/docs/")) {
      return ReviewGroup::docs;
    }

    return ReviewGroup::code;
  }

  std::string_view groupName(ReviewGroup group) noexcept {
    constexpr ds::Array<std::string_view, 4> names{"code", "tests", "docs", "folded"};

    return names[std::to_underlying(group)];
  }

  std::string_view statusName(ReviewStatus status) noexcept {
    constexpr ds::Array<std::string_view, 5> names{"added", "modified", "deleted", "renamed", "type_changed"};

    return names[std::to_underlying(status)];
  }

  void runsOf(std::span<const ReviewLine> lines, std::uint32_t new_start, ds::Vec<ReviewRun, ConcurrentMemory>& runs) {
    runs.clear();

    // A hunk that only removes names the line before it.
    bool adds = false;

    for (const auto& kept : lines) {
      adds = adds || kept.kind != ReviewLineKind::removed;
    }

    auto next = adds ? new_start : new_start + 1;
    ReviewRun* run = nullptr;

    for (std::uint32_t index = 0; index < lines.size(); ++index) {
      const auto kind = lines[index].kind;
      if (kind == ReviewLineKind::context) {
        run = nullptr;
        ++next;
        continue;
      }

      if (run == nullptr || (kind == ReviewLineKind::removed && run->added > 0)) {
        run = &runs.push({.first_line = index, .new_start = next});
      }

      if (kind == ReviewLineKind::removed) {
        ++run->removed;
      } else {
        ++run->added;
        ++next;
      }
    }
  }

  void wordsOf(const ChangeSet& set, std::span<const ReviewLine> lines, const ReviewRun& run, ds::Vec<ReviewWord, ConcurrentMemory>& words) {
    if (run.removed == 0 || run.removed != run.added) {
      return;
    }

    for (std::uint32_t index = 0; index < run.removed; ++index) {
      const auto old_line = run.first_line + index;
      const auto new_line = run.first_line + run.removed + index;
      const auto old_text = set.text(lines[old_line].text);
      const auto new_text = set.text(lines[new_line].text);

      if (old_text.size() > ReviewLimits::word_line_bytes || new_text.size() > ReviewLimits::word_line_bytes || old_text == new_text) {
        continue;
      }

      const auto prefix = sharedPrefix(old_text, new_text);
      const auto suffix = sharedSuffix(old_text, new_text, prefix);

      if (prefix + suffix < old_text.size()) {
        words.push({.line = old_line, .from = static_cast<std::uint32_t>(prefix), .to = static_cast<std::uint32_t>(old_text.size() - suffix)});
      }

      if (prefix + suffix < new_text.size()) {
        words.push({.line = new_line, .from = static_cast<std::uint32_t>(prefix), .to = static_cast<std::uint32_t>(new_text.size() - suffix)});
      }
    }
  }

  void patchOf(const ChangeSet& set, const ReviewFile& file, const ReviewHunk& hunk, ds::String<ConcurrentMemory>& patch) {
    const auto path = set.text(file.path);
    const bool created = file.status == ReviewStatus::added;
    const bool gone = file.status == ReviewStatus::deleted;
    const auto number = [&](std::uint32_t value) {
      ds::Array<char, 16> digits{};
      const auto written = std::to_chars(digits.viewMut().data(), digits.viewMut().data() + digits.size(), value);

      patch.append(std::string_view{digits.data(), static_cast<std::size_t>(written.ptr - digits.data())});
    };

    const auto counts = [&](std::uint32_t start, std::uint32_t count) {
      number(start);
      patch.push(',');
      number(count);
    };

    patch.clear();
    patch.append("diff --git a/");
    patch.append(path);
    patch.append(" b/");
    patch.append(path);
    patch.push('\n');
    if (created) {
      patch.append("new file mode 100644\n");
    } else if (gone) {
      patch.append("deleted file mode 100644\n");
    }

    patch.append(created ? "--- /dev/null\n" : "--- a/");
    if (!created) {
      patch.append(path);
      patch.push('\n');
    }

    patch.append(gone ? "+++ /dev/null\n" : "+++ b/");
    if (!gone) {
      patch.append(path);
      patch.push('\n');
    }

    patch.append("@@ -");
    counts(hunk.old_start, hunk.old_count);
    patch.append(" +");
    counts(hunk.new_start, hunk.new_count);
    patch.append(" @@\n");

    for (const auto& kept : set.lines(hunk)) {
      constexpr ds::Array<char, 3> markers{' ', '-', '+'};

      patch.push(markers[std::to_underlying(kept.kind)]);
      patch.append(set.text(kept.text));
      patch.push('\n');
      if (!kept.newline) {
        patch.append("\\ No newline at end of file\n");
      }
    }
  }

}
