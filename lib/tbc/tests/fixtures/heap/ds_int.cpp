// The instantiations of telar::ds that lib/tbc/formal/TbcHeap proves, lowered by
// `tbc-lint --emit-heap` with the build's flags (cmake/scripts/heap.cmake): each is instantiated
// here, so its lowering and those of the functions it calls are this unit's.
import telar.base.ds;

template class telar::ds::Option<int>;
template int& telar::ds::Option<int>::emplace<int>(int&&);
