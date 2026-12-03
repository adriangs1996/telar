// The instantiations of telar::ds that lib/tbc/formal/TbcHeap proves, lowered by
// `tbc-lint --emit-heap` with the build's flags (cmake/scripts/heap.cmake): each is instantiated
// here, so its lowering and those of the functions it calls are this unit's. SystemAllocator's
// methods, which Box's, Vec's and String's calls reach, are lowered from their own unit, allocators.cpp.
import telar.base.ds;
import telar.base.memory.allocators;

template class telar::ds::Option<int>;
template int& telar::ds::Option<int>::emplace<int>(int&&);

template class telar::ds::Box<int, telar::SystemAllocator>;
template telar::ds::Box<int, telar::SystemAllocator> telar::ds::makeBox<int, telar::SystemAllocator, int>(telar::SystemAllocator&, int&&);

// Box's defaulted constructor is defined where it is used, which the explicit instantiation does not do.
inline telar::ds::Box<int, telar::SystemAllocator> emptyBox() {
  telar::ds::Box<int, telar::SystemAllocator> box;

  return box;
}

template class telar::ds::Vec<int, telar::SystemAllocator>;
template int& telar::ds::Vec<int, telar::SystemAllocator>::emplace<int>(int&&);

// Vec::retain is a template over its predicate: this one keeps the positive values. `decltype(sizeof(int))`
// is std::size_t, which this unit does not import.
struct KeepPositive {
  bool operator()(const int& value) const noexcept {
    return value > 0;
  }
};

template decltype(sizeof(int)) telar::ds::Vec<int, telar::SystemAllocator>::retain<KeepPositive>(KeepPositive);

template class telar::ds::String<telar::SystemAllocator>;
