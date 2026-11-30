// Template instantiations tbc lowers to tbc-heap (`tbc-lint --emit-heap`), with what the lowering makes
// of each (EXPECT): a function it lowers (heapfunc), or one it does not translate (unsupported), and
// the instructions its lowering must hold (HOLDS). tests/heap_lowering_test.py checks them, and that
// tbc-verify reads the result.
#include <cstddef>
#include <cstdlib>
#include <cstring>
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

  // Unsigned arithmetic wraps, as tbc-core's operations do; a division's divisor is a constant other
  // than 0.
  // EXPECT: heapfunc Slot<int>::scaled(unsigned long) const
  // HOLDS: Slot<int>::scaled(unsigned long) const (binop mul (int 64 unsigned) (copy (var 1)) (const 4))
  // HOLDS: Slot<int>::scaled(unsigned long) const (binop div (int 64 unsigned)
  unsigned long scaled(unsigned long count) const {
    return count * sizeof(Value) / 2 + count - 1;
  }

  // EXPECT: unsupported Slot<int>::divided(unsigned long, unsigned long) const
  unsigned long divided(unsigned long count, unsigned long by) const {
    return count / by;
  }

  // An element at a variable index, as the GEP Clang emits: the pointer, plus the index times 4.
  // EXPECT: heapfunc Slot<int>::at(int *, unsigned long)
  // HOLDS: Slot<int>::at(int *, unsigned long) (offset (copy (var 1)) (copy (var 2)) 4)
  Value& at(Value* values, unsigned long index) {
    return values[index];
  }

  // EXPECT: heapfunc Slot<int>::past(int *, unsigned long)
  // HOLDS: Slot<int>::past(int *, unsigned long) (offset (copy (var 1)) (copy (var 2)) 4)
  Value* past(Value* values, unsigned long count) {
    return values + count;
  }

  // EXPECT: unsupported Slot<int>::before(int *, unsigned long)
  Value* before(Value* values, unsigned long count) {
    return values - count;
  }

  // EXPECT: heapfunc Slot<int>::count()
  // HOLDS: Slot<int>::count() (assign (at 0 24 (int 64 unsigned)) (binop add (int 64 unsigned) (copy (at 0 24 (int 64 unsigned))) (const 1)))
  void count() {
    ++count_;
  }

  // Signed overflow is undefined without -fwrapv, which the expectations are lowered without; the test
  // lowers it with -fwrapv too, where it wraps.
  // EXPECT: unsupported Slot<int>::bump(int &)
  static void bump(Value& value) noexcept {
    ++value;
  }

  // A constant variable Clang reads as its value; a const variable that is not one is loaded.
  // EXPECT: heapfunc Slot<int>::capped(unsigned long) const
  // HOLDS: Slot<int>::capped(unsigned long) const (binop lt (int 64 unsigned) (copy (var 2)) (const 16))
  // HOLDS: Slot<int>::capped(unsigned long) const (ret (copy (var 2)))
  unsigned long capped(unsigned long count) const {
    const auto given = count;
    if (given < limit) {
      return limit;
    }

    return given;
  }

  // memcpy is one of tbc-heap's externals.
  // EXPECT: heapfunc Slot<int>::copied(int *)
  // HOLDS: Slot<int>::copied(int *) (call _ memcpy (copy (var 1)) (copy (var 2)) (const 4))
  void copied(Value* target) {
    std::memcpy(target, &value_, sizeof(Value));
  }

  // An argument read before a later one's call is held: Clang evaluates them left to right.
  // EXPECT: heapfunc Slot<int>::forward()
  // HOLDS: Slot<int>::forward() (assign (var 1) (use (copy (at 0 16 (ptr)))))
  // HOLDS: Slot<int>::forward() (copy (var 1)) (copy (var 2)))
  void forward() {
    relay(side_, side());
  }

  // EXPECT: heapfunc Slot<int>::relay(Side *, Side *)
  static void relay(Side* /*first*/, Side* /*second*/) noexcept {}

  // A parameter's storage lasts as long as its frame: its address may be passed.
  // EXPECT: heapfunc Slot<int>::moved(int)
  // HOLDS: Slot<int>::moved(int) (copy (var 0)) (addr 1))
  Value& moved(Value value) {
    return put(static_cast<Value&&>(value));
  }

  static constexpr unsigned long limit = 16;

  union {
    char empty_;
    Value value_;
  };

  bool full_ = false;
  Value& ref_;
  Side* side_;
  unsigned long count_;
};

// A trivially copyable record the ABI returns in registers, constructed at the caller's pointer as one
// returned in memory is. Its constructor writes the member of the anonymous union it names.
struct Pair {
  // EXPECT: heapfunc Pair::Pair()
  // HOLDS: Pair::Pair() (assign (at 0 0 (int 8 signed)) (use (const 0)))
  // HOLDS: Pair::Pair() (assign (at 0 4 (int 1 unsigned)) (use (const 0)))
  Pair() noexcept
      : empty_() {}

  union {
    char empty_;
    int value_;
  };

  bool full_ = false;
};

// The named return value is the result itself, at the caller's pointer, and its return does nothing
// more; a static_assert does nothing at run time.
// EXPECT: heapfunc paired()
// HOLDS: paired() (call _ _ZN4PairC1Ev (copy (var 0)))
// HOLDS: paired() (assign (at 0 4 (int 1 unsigned)) (use (const 1)))) (ret))
inline Pair paired() {
  static_assert(sizeof(Pair) == 8);

  Pair made;

  made.full_ = true;
  return made;
}

template struct Slot<int>;

// EXPECT: unsupported external(int)
// EXPECT: unsupported nothing()
// EXPECT: unsupported Side::twice(int)
// EXPECT: unsupported side()

int quiet(int value) noexcept;
void other();
void done(int* pointer);
int& bump(int* pointer);
void keep(const int& value, const int** out);
int pick(const int& value) noexcept;

// EXPECT: unsupported quiet(int)
// EXPECT: unsupported bump(int *)
// EXPECT: unsupported keep(const int &, const int **)
// EXPECT: unsupported pick(const int &)

// The right operand of `=` is read before the left operand's call.
// EXPECT: heapfunc assignOrder(int *)
// HOLDS: assignOrder(int *) (assign (var 1) (use (copy (at 0 0 (int 32 signed))))) (live 2) (call (var 2) _Z4bumpPi
// HOLDS: assignOrder(int *) (assign (at 2 0 (int 32 signed)) (use (copy (var 1))))
inline void assignOrder(int* pointer) {
  bump(pointer) = *pointer;
}

// A thrown class whose constructor or destructor has effects the lowering does not spell.
struct Loud {
  // EXPECT: heapfunc Loud::Loud()
  Loud() noexcept {
    static_cast<void>(quiet(7));
  }
};

struct Counted {
  int value = quiet(5);
};

struct Noisy {
  // EXPECT: heapfunc Noisy::~Noisy()
  ~Noisy() {
    static_cast<void>(quiet(9));
  }
};

// EXPECT: unsupported thrower()
inline void thrower() {
  throw Loud{};
}

// EXPECT: unsupported throwCounted()
inline void throwCounted() {
  throw Counted();
}

// EXPECT: unsupported throwNoisy()
inline void throwNoisy() {
  throw Noisy{};
}

// A constructor's function-try-block catches what its initializers throw and rethrows.
struct Guarded {
  // EXPECT: unsupported Guarded::Guarded(int *)
  explicit Guarded(int* pointer) try
      : value_(*pointer) {
    other();
  } catch (...) {
    std::free(pointer);
  }

  int value_;
};

// A polymorphic class's constructor stores its vtable pointer.
struct Poly {
  // EXPECT: unsupported Poly::Poly()
  Poly() noexcept
      : value_(1) {}

  virtual void act();

  int value_;
};

// Attributes Clang emits as facts LLVM may assume.
struct Narrow {
  // EXPECT: unsupported Narrow::set(int *)
  void set(int* value) __restrict__ {
    value_ = 1;
    *value = 2;
  }

  int value_;
};

// EXPECT: unsupported mallocLike(int *)
__attribute__((malloc)) inline int* mallocLike(int* pointer) {
  return pointer;
}

// EXPECT: unsupported unescaped(int *, int **)
inline void unescaped(__attribute__((noescape)) int* pointer, int** out) {
  *out = pointer;
}

// A block-scope extern is not a local; a cleanup function runs where the variable's scope ends.
// EXPECT: unsupported setShared()
inline void setShared() {
  extern int shared;

  shared = 1;
}

// EXPECT: unsupported cleaned()
inline int cleaned() {
  int value __attribute__((cleanup(done))) = 0;

  return value;
}

// A variable of a function-try-block's block ends before its handler, so its address may not escape.
// EXPECT: unsupported escape(int **)
inline void escape(int** out) try {
  int value = 1;

  *out = &value;
  other();
} catch (...) {
  **out = 2;
}

// A temporary bound to a reference in a try block ends on the unwind edge too.
// EXPECT: unsupported tempInTry(const int **, int *)
inline void tempInTry(const int** out, int* sink) {
  try {
    keep(1, out);
  } catch (...) {
    *sink = **out;
  }
}

// A return ends the temporaries of its full-expression with the frame, so none ends on another path.
// EXPECT: heapfunc returned(bool)
// HOLDS: returned(bool) (call _ _Z4keepRKiPPS_ (addr 3) (null)) (dead 3)) (ret (const 0))
inline int returned(bool early) {
  if (early) {
    return pick(1);
  }

  keep(2, nullptr);
  return 0;
}

// An exception class whose constructor and destructor another unit defines, which the lowering cannot
// see to be without effect: only a system library's are trusted.
struct Far {
  Far() noexcept;
  ~Far();
};

// EXPECT: unsupported throwFar()
inline void throwFar() {
  throw Far{};
}

// A record result is constructed at the caller's pointer, which a discarded call does not pass.
// EXPECT: unsupported discardPaired()
inline void discardPaired() {
  paired();
}

// A variable-length array's size is not a constant of the layout.
// EXPECT: unsupported vla(int, int (*)[n], unsigned long)
inline void* vla(int n, int (*pointer)[n], unsigned long index) {
  return pointer + index;
}
