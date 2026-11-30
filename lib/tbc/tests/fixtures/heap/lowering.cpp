// Template instantiations tbc lowers to tbc-heap (`tbc-lint --emit-heap`), with what the lowering makes
// of each (EXPECT): a function it lowers (heapfunc), or one it does not translate (unsupported), and
// the instructions its lowering must hold (HOLDS). tests/heap_lowering_test.py checks them, and that
// tbc-verify reads the result.
#include <cstddef>
#include <cstdlib>
#include <new>

int external(int value);
std::nullptr_t nothing();

struct Side {
  static int twice(int value) noexcept;
};

Side* side();

// A record returned through the caller's pointer: its destructor is not trivial.
struct Held {
  // EXPECT: heapfunc Held::Held(int *)
  // HOLDS: Held::Held(int *) (assign (at 0 0 (ptr)) (use (copy (var 1))))
  explicit Held(int* pointer) noexcept
      : pointer_(pointer) {}

  // EXPECT: heapfunc Held::~Held()
  // HOLDS: Held::~Held() (call _ free (copy (at 0 0 (ptr))))
  ~Held() {
    std::free(pointer_);
  }

  int* pointer_;
};

// EXPECT: heapfunc made(int *)
// HOLDS: made(int *) (call _ _ZN4HeldC1EPi (copy (var 0)) (copy (var 1)))
inline Held made(int* pointer) {
  return Held{pointer};
}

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

  // A local, a null comparison and a throw that unwinds out of the function.
  // EXPECT: heapfunc Slot<int>::allocate()
  // HOLDS: Slot<int>::allocate() (call (var 1) malloc (const 4))
  // HOLDS: Slot<int>::allocate() (ptrcmp eq (copy (var 1)) (null))
  // HOLDS: Slot<int>::allocate() (throw "std::bad_alloc")
  void* allocate() {
    void* storage = std::malloc(sizeof(Value));
    if (storage == nullptr) {
      throw std::bad_alloc{};
    }

    return storage;
  }

  // A handler that frees and throws again.
  // EXPECT: heapfunc Slot<int>::guarded(int *)
  // HOLDS: Slot<int>::guarded(int *) (unwind 2)
  // HOLDS: Slot<int>::guarded(int *) (call _ free (copy (var 1)))) (resume)
  void guarded(Value* pointer) {
    try {
      static_cast<void>(external(0));
    } catch (...) {
      std::free(pointer);
      throw;
    }
  }

  // A rethrow std::terminate would catch is not translated.
  // EXPECT: unsupported Slot<int>::swallowed()
  void swallowed() noexcept {
    try {
      static_cast<void>(external(0));
    } catch (...) {
      throw;
    }
  }

  // A temporary bound to a reference ends with its full-expression, and a variable whose address is
  // taken is in the outer block.
  // EXPECT: heapfunc Slot<int>::bound(int)
  // HOLDS: Slot<int>::bound(int) (call _ _ZN4SlotIiE4keepERiRKi (addr 2) (addr 3)) (dead 3)
  Value bound(Value value) {
    Value local = value;

    static_cast<void>(keep(local, 1));
    return local;
  }

  // EXPECT: heapfunc Slot<int>::keep(int &, const int &)
  // HOLDS: Slot<int>::keep(int &, const int &) (binop lt (int 32 signed) (copy (at 0 0 (int 32 signed))) (copy (at 1 0 (int 32 signed))))
  static Value keep(Value& first, const Value& second) noexcept {
    return first < second ? 1 : 2;
  }

  // A reference field holds a pointer, through which the store goes.
  // EXPECT: heapfunc Slot<int>::refSet(int)
  // HOLDS: Slot<int>::refSet(int) (assign (var 2) (use (copy (at 0 8 (ptr)))))
  // HOLDS: Slot<int>::refSet(int) (assign (at 2 0 (int 32 signed)) (use (copy (var 1))))
  void refSet(Value value) {
    ref_ = value;
  }

  // [[assume]] is emitted as llvm.assume, which tbc-heap would not make undefined.
  // EXPECT: unsupported Slot<int>::assumed(int) const
  Value assumed(Value value) const {
    [[assume(full_)]];
    return value;
  }

  // A static method called through a pointer an expression with effects gives.
  // EXPECT: unsupported Slot<int>::viaSide(int)
  Value viaSide(Value value) {
    return side()->twice(value);
  }

  // A static method called through a field: the pointer is read, then the method called.
  // EXPECT: heapfunc Slot<int>::viaField(int)
  // HOLDS: Slot<int>::viaField(int) (assign (var 2) (use (copy (at 0 16 (ptr)))))
  Value viaField(Value value) {
    return side_->twice(value);
  }

  // A std::nullptr_t a call computes is the call's, then null.
  // EXPECT: heapfunc Slot<int>::nullCall()
  // HOLDS: Slot<int>::nullCall() (call (var 1) _Z7nothingv)
  Value* nullCall() {
    return nothing();
  }

  // EXPECT: unsupported Slot<int>::explicitThis(const Slot<int> &)
  Value explicitThis(this const Slot& self) {
    return self.full_ ? 1 : 0;
  }

  // EXPECT: unsupported Slot<int>::never()
  [[noreturn]] void never() {}

  // EXPECT: unsupported Slot<int>::nonNull(int *)
  __attribute__((nonnull)) Value* nonNull(Value* pointer) {
    return pointer;
  }

  union {
    char empty_;
    Value value_;
  };

  bool full_ = false;
  Value& ref_;
  Side* side_;
};

template struct Slot<int>;

// EXPECT: unsupported external(int)
// EXPECT: unsupported nothing()
// EXPECT: unsupported Side::twice(int)
