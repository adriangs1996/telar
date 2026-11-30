// Template instantiations tbc lowers to tbc-heap (`tbc-lint --emit-heap`), with what the lowering makes
// of each (EXPECT): a function it lowers (heapfunc), or one it does not translate (unsupported), and
// the instructions its lowering must hold (HOLDS). tests/heap_lowering_test.py checks them, and that
// tbc-verify reads the result.
#include <new>

int external(int value);

template <typename Value>
struct Slot {
  // EXPECT: heapfunc Slot<int>::get() const
  // HOLDS: Slot<int>::get() const (trap "check: full_")
  // HOLDS: Slot<int>::get() const (offset (copy (var 0)) (const 0) 1)
  const Value& get() const noexcept {
    if (!full_) [[unlikely]] {
      __builtin_verbose_trap("check", "full_");
    }

    return value_;
  }

  // EXPECT: heapfunc Slot<int>::put(int &&)
  // HOLDS: Slot<int>::put(int &&) (assign (at 2 0 (int 32 signed)) (use (copy (at 1 0 (int 32 signed)))))
  // HOLDS: Slot<int>::put(int &&) (assign (at 0 4 (int 1 unsigned)) (use (const 1)))
  Value& put(Value&& value) {
    clear();
    ::new (static_cast<void*>(&value_)) Value(static_cast<Value&&>(value));
    full_ = true;
    return value_;
  }

  // A call that may throw, out of a noexcept function, unwinds into std::terminate.
  // EXPECT: heapfunc Slot<int>::clear()
  // HOLDS: Slot<int>::clear() (kill (at 1 0 (int 32 signed)))
  // HOLDS: Slot<int>::clear() (unwind
  // HOLDS: Slot<int>::clear() (trap "std::terminate")
  void clear() noexcept {
    if (full_) {
      (&value_)->~Value();
      full_ = false;
      static_cast<void>(external(0));
    }
  }

  // EXPECT: unsupported Slot<int>::sum(int) const
  Value sum(Value extra) const {
    Value total = value_ + extra;

    return total;
  }

  // EXPECT: unsupported Slot<int>::spin() const
  void spin() const {
    while (full_) {
      static_cast<void>(value_);
    }
  }

  // EXPECT: unsupported Slot<int>::make()
  Value* make() {
    return new Value(1);
  }

  union {
    char empty_;
    Value value_;
  };

  bool full_ = false;
};

template struct Slot<int>;

// EXPECT: unsupported external(int)
