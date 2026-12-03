// The instantiation of telar::ds::Map that lib/tbc/formal/TbcHeap proves, lowered by
// `tbc-lint --emit-heap` with the build's flags (cmake/scripts/heap.cmake) into a program of its own,
// TbcHeap/Lowered/MapInt.lean. Its hash is this file's: ds's default Hash seeds each hash with the
// address of a global, which tbc-heap's pointers do not have, so the proofs take the hash as any
// function of the key and this one is the key's bits.
import telar.base.ds;
import telar.base.memory.allocators;

struct KeyBits {
  unsigned long long operator()(int key) const noexcept {
    return static_cast<unsigned long long>(key);
  }
};

template class telar::ds::Map<int, int, telar::SystemAllocator, KeyBits>;

// Map::retain is a template over its predicate: this one keeps the entries whose value is positive.
// `decltype(sizeof(int))` is std::size_t, which this unit does not import.
struct KeepPositive {
  bool operator()(const int& /*key*/, int& value) const noexcept {
    return value > 0;
  }
};

template decltype(sizeof(int)) telar::ds::Map<int, int, telar::SystemAllocator, KeyBits>::retain<KeepPositive>(KeepPositive);

// Map::Iterator's operator== is a friend defined in the class, which the explicit instantiation does not
// define: a loop over a Map defines it where it compares its iterator with end(), as this does.
inline bool atEnd(const telar::ds::Map<int, int, telar::SystemAllocator, KeyBits>& map) {
  return map.begin() == map.end();
}
