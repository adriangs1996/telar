export module telar.runtime.fuzzy_match;

import std;
import telar.base.memory.allocators;
import telar.base.ds;

// How well a path holds a query: each of the query's characters in order, scored by where they
// fall (consecutive, at the start of a name, after a gap), as the path pickers rank them.
export {
  namespace telar::runtime {

    template <Allocator Memory>
    class FuzzyMatch {
    public:
      explicit FuzzyMatch(Memory& memory);

      ds::Option<std::int32_t> score(std::string_view path, std::string_view query, std::span<std::uint16_t> positions = {});

    private:
      static char lower(char value) noexcept;

      static std::int32_t plus(std::int32_t value, int increment) noexcept;

      static constexpr std::size_t maximum_path = 1024;
      static constexpr std::size_t maximum_needle = 64;

      static int bonus(char previous, char value) noexcept;

      // Where each of the query's characters first matches in order, written to `positions` too when
      // it is not empty; false when the path does not hold the query.
      static bool firstMatches(std::string_view path, std::string_view query, ds::Array<std::uint16_t, maximum_needle>& matches, std::span<std::uint16_t> positions) noexcept;

      // Fills the score rows of every query prefix, both of them per character when `retain_rows`
      // keeps them for tracing, else two alternating.
      void align(std::string_view path, std::string_view query, const ds::Array<std::uint16_t, maximum_needle>& first_matches, const ds::Array<std::int32_t, maximum_path>& bonuses, bool retain_rows) noexcept;

      // Walks the retained rows back from the path's end to where the best alignment places each character.
      void trace(std::size_t path_size, std::span<const std::uint16_t> first_matches, std::span<std::uint16_t> positions) noexcept;

      std::span<std::int32_t> row(std::size_t index, bool best) noexcept;

      static constexpr int consecutive_score = 1000;
      static constexpr int name_bonus = 200;
      static constexpr int leading_gap = -5;
      static constexpr int inner_gap = -10;
      static constexpr int trailing_gap = -5;
      static constexpr auto minimum_score = std::numeric_limits<std::int32_t>::min();
      ds::Vec<std::int32_t, Memory> matrix_;
    };

    extern template class FuzzyMatch<SystemAllocator>;
    extern template class FuzzyMatch<ConcurrentMemory>;

  }
}
