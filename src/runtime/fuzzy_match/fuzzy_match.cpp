module telar.runtime.fuzzy_match;

import std;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime {

  template <Allocator Memory>
  FuzzyMatch<Memory>::FuzzyMatch(Memory& memory)
      : matrix_(memory) {
    matrix_.resize(2 * maximum_needle * maximum_path);
  }

  template <Allocator Memory>
  ds::Option<std::int32_t> FuzzyMatch<Memory>::score(std::string_view path, std::string_view query, std::span<std::uint16_t> positions) {
    if (query.empty()) {
      return 0;
    }

    if (query.size() > maximum_needle || query.size() > path.size()) {
      return ds::none;
    }

    ds::Array<std::uint16_t, maximum_needle> first_matches; // NOLINT(cppcoreguidelines-pro-type-member-init): scored for every indexed path, and only the query's first matches are written and read
    if (!firstMatches(path, query, first_matches, positions)) {
      return ds::none;
    }

    if (path.size() > maximum_path) {
      return minimum_score / 2;
    }

    if (path.size() == query.size()) {
      return std::numeric_limits<std::int32_t>::max() / 2;
    }

    ds::Array<std::int32_t, maximum_path> bonuses; // NOLINT(cppcoreguidelines-pro-type-member-init): scored for every indexed path, and only the path's bonuses are written and read
    char previous = '/';
    // A letter matched in the file's own name counts more than one in a folder above it: a
    // search that starts with a folder's name still finds first the files named so.
    const auto name_start = path.find_last_of('/') + 1;

    for (std::size_t index = 0; index < path.size(); ++index) {
      bonuses.atMut(index) = bonus(previous, path[index]) + (index >= name_start ? name_bonus : 0);
      previous = path[index];
    }

    const bool retain_rows = !positions.empty();

    align(path, query, first_matches, bonuses, retain_rows);
    if (retain_rows) {
      trace(path.size(), first_matches.view().first(query.size()), positions);
    }

    return row(retain_rows ? query.size() - 1 : (query.size() - 1) % 2, true)[path.size() - 1];
  }

  template <Allocator Memory>
  bool FuzzyMatch<Memory>::firstMatches(std::string_view path, std::string_view query, ds::Array<std::uint16_t, maximum_needle>& matches, std::span<std::uint16_t> positions) noexcept {
    std::size_t offset = 0;

    for (std::size_t matched = 0; matched < query.size(); ++matched) {
      const char wanted = lower(query[matched]);

      while (offset < path.size() && lower(path[offset]) != wanted) {
        ++offset;
      }

      if (offset == path.size()) {
        return false;
      }

      matches.atMut(matched) = static_cast<std::uint16_t>(offset);
      if (!positions.empty()) {
        positions[matched] = matches[matched];
      }

      ++offset;
    }

    return true;
  }

  template <Allocator Memory>
  void FuzzyMatch<Memory>::align(std::string_view path, std::string_view query, const ds::Array<std::uint16_t, maximum_needle>& first_matches, const ds::Array<std::int32_t, maximum_path>& bonuses, bool retain_rows) noexcept {
    for (std::size_t index = 0; index < query.size(); ++index) {
      const auto current = retain_rows ? index : index % 2;
      std::size_t preceding = 0;

      if (retain_rows) {
        preceding = index == 0 ? 0 : index - 1;
      } else {
        preceding = 1 - current;
      }

      const auto ending = row(current, false);
      const auto best = row(current, true);
      const auto previous_ending = row(preceding, false);
      const auto previous_best = row(preceding, true);
      const int gap = index + 1 == query.size() ? trailing_gap : inner_gap;
      const char wanted = lower(query[index]);
      auto running = minimum_score;
      // Earlier columns cannot reach this query prefix; later columns leave too few bytes for its suffix.
      const auto alignment_end = path.size() - (query.size() - index - 1);

      for (std::size_t column = first_matches[index]; column < alignment_end; ++column) {
        if (lower(path[column]) != wanted) {
          ending[column] = minimum_score;
          running = plus(running, gap);
          best[column] = running;
          continue;
        }

        auto cell = minimum_score;

        if (index == 0) {
          cell = (static_cast<int>(column) * leading_gap) + bonuses[column];
        } else if (column != 0) {
          cell = std::max(plus(previous_best[column - 1], bonuses[column]), plus(previous_ending[column - 1], consecutive_score));
        }

        ending[column] = cell;
        running = std::max(cell, plus(running, gap));
        best[column] = running;
      }
    }
  }

  template <Allocator Memory>
  void FuzzyMatch<Memory>::trace(std::size_t path_size, std::span<const std::uint16_t> first_matches, std::span<std::uint16_t> positions) noexcept {
    bool required = false;
    std::size_t column = path_size;

    for (std::size_t index = first_matches.size(); index != 0;) {
      --index;
      while (column > first_matches[index]) {
        --column;
        const auto cell = row(index, false)[column];
        if (cell == minimum_score || (!required && cell != row(index, true)[column])) {
          continue;
        }

        required = index != 0 && column != 0 && cell == plus(row(index - 1, false)[column - 1], consecutive_score);
        positions[index] = static_cast<std::uint16_t>(column);
        break;
      }
    }
  }

  template <Allocator Memory>
  char FuzzyMatch<Memory>::lower(char value) noexcept {
    return value >= 'A' && value <= 'Z' ? static_cast<char>(value + ('a' - 'A')) : value;
  }

  template <Allocator Memory>
  std::int32_t FuzzyMatch<Memory>::plus(std::int32_t value, int increment) noexcept {
    return value == minimum_score ? minimum_score : value + increment;
  }

  template <Allocator Memory>
  int FuzzyMatch<Memory>::bonus(char previous, char value) noexcept {
    // A match that starts a path segment counts most, then one after a separator, a camel-case
    // hump and an extension.
    constexpr int segment_bonus = 900;
    constexpr int separator_bonus = 800;
    constexpr int camel_bonus = 700;
    constexpr int extension_bonus = 600;
    const char folded = lower(value);
    if ((folded < 'a' || folded > 'z') && (value < '0' || value > '9')) {
      return 0;
    }

    switch (previous) {
    case '/':
      return segment_bonus;
    case '-':
    case '_':
    case ' ':
      return separator_bonus;
    case '.':
      return extension_bonus;
    default:
      return previous >= 'a' && previous <= 'z' && value >= 'A' && value <= 'Z' ? camel_bonus : 0;
    }
  }

  template <Allocator Memory>
  std::span<std::int32_t> FuzzyMatch<Memory>::row(std::size_t index, bool best) noexcept {
    return matrix_.viewMut().subspan(((index * 2) + static_cast<unsigned>(best)) * maximum_path, maximum_path);
  }

  template class FuzzyMatch<SystemAllocator>;
  template class FuzzyMatch<ConcurrentMemory>;

}
