// Template instantiations tbc lowers to tbc-heap (`tbc-lint --emit-heap`), with what the lowering makes
// of each (EXPECT): a function it lowers (heapfunc), or one it does not translate (unsupported), and
// the instructions its lowering must hold (HOLDS). tests/heap_lowering_test.py checks them, and that
// tbc-verify reads the result.
#include <cstddef>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <new>
#include <utility>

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

  // `p - n`: `p` plus the index negated in 64 bits, as Clang's `sub i64 0, n` feeds the GEP.
  // EXPECT: heapfunc Slot<int>::before(int *, unsigned long)
  // HOLDS: Slot<int>::before(int *, unsigned long) (assign (var 3) (binop sub (int 64 signed) (const 0) (copy (var 2)))) (live 4) (assign (var 4) (offset (copy (var 1)) (copy (var 3)) 4))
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
// see to be without effect: only the library's allocation failures' are trusted.
struct Far {
  Far() noexcept;
  ~Far();
};

// EXPECT: unsupported throwFar()
inline void throwFar() {
  throw Far{};
}

// An exception is the library's by its declaration, not by its spelling: a trivial class, one spelled
// `std::bad_alloc` in another namespace, and one derived from the library's are other exceptions.
struct Trivial {};

// EXPECT: unsupported throwTrivial()
inline void throwTrivial() {
  throw Trivial{};
}

namespace fake::std {
  struct bad_alloc {};
}

namespace fake {
  // EXPECT: unsupported fake::throwSpelled()
  inline void throwSpelled() {
    throw std::bad_alloc{};
  }
}

struct Derived : std::bad_alloc {};

// EXPECT: unsupported throwDerived()
inline void throwDerived() {
  throw Derived{};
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

// A record of scalars passed by value arrives as its scalars, which the callee stores into storage of
// its own, as Clang's entry stores the registers it is passed in; a prvalue argument is constructed in
// storage of the caller's own, which ends with the full-expression, and passed as its scalars.
struct Text {
  // EXPECT: heapfunc Text::Text(const char *, unsigned long)
  Text(const char* data, unsigned long size) noexcept
      : data_(data),
        size_(size) {}

  // EXPECT: heapfunc Text::size() const
  unsigned long size() const noexcept {
    return size_;
  }

  // EXPECT: heapfunc Text::operator[](unsigned long) const
  // HOLDS: Text::operator[](unsigned long) const (offset (copy (at 0 0 (ptr))) (copy (var 1)) 1)
  const char& operator[](unsigned long index) const noexcept {
    return data_[index];
  }

  const char* data_;
  unsigned long size_;
};

// EXPECT: heapfunc measured(Text)
// HOLDS: measured(Text) (params 2)
// HOLDS: measured(Text) (live 2) (live 3) (assign (var 3) (use (addr 2))) (assign (at 3 0 (ptr)) (use (copy (var 0)))) (assign (at 3 8 (int 64 unsigned)) (use (copy (var 1))))
// HOLDS: measured(Text) (call (var 4) _ZNK4Text4sizeEv (copy (var 3)))
inline unsigned long measured(Text text) {
  return text.size();
}

// EXPECT: heapfunc measureOne(const char *, unsigned long *)
// HOLDS: measureOne(const char *, unsigned long *) (live 2) (live 3) (assign (var 3) (use (addr 2)))
// HOLDS: measureOne(const char *, unsigned long *) (call _ _ZN4TextC1EPKcm (copy (var 3)) (copy (var 0)) (copy (var 4)))
// HOLDS: measureOne(const char *, unsigned long *) (call (var 5) _Z8measured4Text (copy (at 3 0 (ptr))) (copy (at 3 8 (int 64 unsigned)))) (assign (at 1 0 (int 64 unsigned)) (use (copy (var 5)))) (dead 2)
inline void measureOne(const char* data, unsigned long* out) {
  *out = measured({data, 1});
}

// A trivial copy of an object passes the object's scalars.
// EXPECT: heapfunc measureCopy(const Text &)
// HOLDS: measureCopy(const Text &) (call (var 1) _Z8measured4Text (copy (at 0 0 (ptr))) (copy (at 0 8 (int 64 unsigned))))
inline unsigned long measureCopy(const Text& text) {
  return measured(text);
}

// A record result is constructed at the slot its caller passes, first: a record variable's storage, a
// temporary's, or the caller's own result's.
// EXPECT: heapfunc textOf(const char *)
// HOLDS: textOf(const char *) (call _ _ZN4TextC1EPKcm (copy (var 0)) (copy (var 1)) (copy (var 2)))
inline Text textOf(const char* data) {
  return {data, 2};
}

// EXPECT: heapfunc forwarded(const char *)
// HOLDS: forwarded(const char *) (call _ _Z6textOfPKc (copy (var 0)) (copy (var 1)))
inline Text forwarded(const char* data) {
  return textOf(data);
}

// EXPECT: heapfunc kept(const char *)
// HOLDS: kept(const char *) (live 1) (live 2) (assign (var 2) (use (addr 1))) (call _ _Z6textOfPKc (copy (var 2)) (copy (var 0)))
inline unsigned long kept(const char* data) {
  const auto text = textOf(data);

  return text.size();
}

// A method's [] is a member call on its first operand; a temporary it is called on is materialized first.
// EXPECT: heapfunc firstOf(const char *)
// HOLDS: firstOf(const char *) (call _ _Z6textOfPKc (copy (var 2)) (copy (var 0))) (live 3) (assign (var 3) (cast (int 64 unsigned) (const 0))) (live 4) (call (var 4) _ZNK4TextixEm (copy (var 2)) (copy (var 3)))
inline char firstOf(const char* data) {
  return textOf(data)[0];
}

// A record variable of an inner block, outside any loop, ends with its block, which only its end or a
// return leaves.
// EXPECT: heapfunc nested(const char *, bool)
// HOLDS: nested(const char *, bool) (assign (var 2) (use (copy (var 6)))) (dead 4)) (goto 2))
inline unsigned long nested(const char* data, bool deep) {
  unsigned long size = 0;

  if (deep) {
    const auto text = textOf(data);

    size = text.size();
  }

  return size;
}

// One in a loop is not translated: a break or a continue would leave its block without ending it.
// EXPECT: unsupported looped(const char *, unsigned long)
inline unsigned long looped(const char* data, unsigned long count) {
  unsigned long total = 0;

  for (unsigned long index = 0; index < count; ++index) {
    const auto text = textOf(data);

    total += text.size();
  }

  return total;
}

// The variables of an if's init statement end with the if, after both of its branches.
// EXPECT: heapfunc initialized(const char *)
// HOLDS: initialized(const char *) (block ((dead 1)
inline unsigned long initialized(const char* data) {
  if (const auto text = textOf(data); text.size() > 1) {
    return text.size();
  }

  return 0;
}

// Nor is a record temporary in a try block, whose storage ends on the unwind edge too.
// EXPECT: unsupported triedTemporary(const char *)
inline unsigned long triedTemporary(const char* data) {
  try {
    return measured({data, 1});
  } catch (...) {
    return 0;
  }
}

// A record holding an array is not split into scalars.
struct Bytes {
  char values[4];
};

// EXPECT: unsupported byValueArray(Bytes)
inline char byValueArray(Bytes bytes) {
  return bytes.values[0];
}

// An aggregate's braces store each field at its offset into a temporary, which a trivial assignment
// copies over its target with memcpy, after the right operand is evaluated.
struct Triple {
  char* data;
  unsigned long size;
  unsigned long capacity;
};

// EXPECT: heapfunc assignTriple(Triple *, char *, unsigned long)
// HOLDS: assignTriple(Triple *, char *, unsigned long) (assign (at 4 0 (ptr)) (use (copy (var 1)))) (assign (at 4 8 (int 64 unsigned)) (use (copy (var 2))))
// HOLDS: assignTriple(Triple *, char *, unsigned long) (bitop or (int 64 unsigned) (copy (var 2)) (const 9223372036854775808))
// HOLDS: assignTriple(Triple *, char *, unsigned long) (call _ memmove (copy (var 0)) (copy (var 4)) (const 24)) (dead 3)
inline void assignTriple(Triple* target, char* data, unsigned long size) {
  *target = {.data = data, .size = size, .capacity = size | (1UL << 63U)};
}

struct Loaded {
  Loaded& operator=(const Loaded& other) noexcept;

  int value;
};

// EXPECT: unsupported assignLoaded(Loaded *, const Loaded &)
inline void assignLoaded(Loaded* target, const Loaded& source) {
  *target = source;
}

// `&`, `|` and `^` are tbc-heap's bitwise operations; an integer constant expression is its value.
template <unsigned long Mask>
struct Masked {
  // EXPECT: heapfunc Masked<240>::apply(unsigned long)
  // HOLDS: Masked<240>::apply(unsigned long) (bitop and (int 64 unsigned) (copy (var 0)) (const 18446744073709551375))
  // HOLDS: Masked<240>::apply(unsigned long) (bitop xor (int 64 unsigned)
  // HOLDS: Masked<240>::apply(unsigned long) (binop lt (int 64 unsigned) (copy (var 0)) (const 240))
  static unsigned long apply(unsigned long value) noexcept {
    return (value & ~Mask) ^ (value < Mask ? 1UL : 0UL);
  }
};

template struct Masked<240>;

// `a && b` and `a || b` test their right operand only when the left one does not decide; libc++'s
// assertions wrap their condition in __builtin_expect, which is the condition.
// EXPECT: heapfunc both(int *, bool)
// HOLDS: both(int *, bool) (assign (var 3) (ptrcmp ne (copy (var 0)) (null)))) (branch (copy (var 3)) 6 4)
// HOLDS: both(int *, bool) (block () (branch (copy (var 1)) 3 4))
// HOLDS: both(int *, bool) (assign (var 4) (cast (int 64 signed) (copy (var 2))))) (branch (copy (var 4)) 1 2)
inline bool both(int* pointer, bool flag) {
  if (__builtin_expect(static_cast<bool>(pointer != nullptr && flag), 1)) {
    return true;
  }

  return flag || pointer == nullptr;
}

// EXPECT: unsupported expectedCall(int)
inline bool expectedCall(int value) {
  return __builtin_expect(value, quiet(1)) != 0;
}

// `if (init; condition)` runs the init statement first; `p += n` advances a pointer; a reference variable
// designates what it is bound to; an array's name is its first element's address.
struct Buffer {
  char bytes[8];
  unsigned long used;
};

// EXPECT: heapfunc advanced(Buffer &, unsigned long)
// HOLDS: advanced(Buffer &, unsigned long) (assign (var 3) (offset (copy (var 0)) (const 0) 1)) (assign (var 2) (use (copy (var 3)))) (assign (var 2) (offset (copy (var 2)) (copy (var 1)) 1))
// HOLDS: advanced(Buffer &, unsigned long) (assign (at 4 8 (int 64 unsigned)) (use (copy (var 1))))
inline char* advanced(Buffer& buffer, unsigned long count) {
  char* cursor = buffer.bytes;

  cursor += count;
  if (auto& self = buffer; count < 8) {
    self.used = count;
  }

  return cursor;
}

// EXPECT: unsupported retreated(char *, unsigned long)
inline char* retreated(char* cursor, unsigned long count) {
  cursor -= count;
  return cursor;
}

// A default argument without effects is its expression at the call.
// EXPECT: heapfunc defaulted(unsigned long, unsigned long)
inline unsigned long defaulted(unsigned long value, unsigned long by = 2) noexcept {
  return value * by;
}

// EXPECT: heapfunc usesDefault(unsigned long)
// HOLDS: usesDefault(unsigned long) (assign (var 1) (cast (int 64 unsigned) (const 2))) (live 2) (call (var 2) _Z9defaultedmm (copy (var 0)) (copy (var 1)))
inline unsigned long usesDefault(unsigned long value) {
  return defaulted(value);
}

int defaultedCall(int value = quiet(2));

// EXPECT: unsupported usesEffectfulDefault()
inline int usesEffectfulDefault() {
  return defaultedCall();
}

// A field the constructor leaves to its trivial default construction writes nothing.
struct Holder {
  // EXPECT: heapfunc Holder::Holder(int *)
  // HOLDS: Holder::Holder(int *) (block ((assign (at 0 0 (ptr)) (use (copy (var 1))))) (ret))
  explicit Holder(int* owner) noexcept
      : owner_(owner) {}

  int* owner_;
  Triple storage_;
};

// memmove is one of tbc-heap's externals.
// EXPECT: heapfunc shifted(char *, unsigned long)
// HOLDS: shifted(char *, unsigned long) (call _ memmove
inline void shifted(char* bytes, unsigned long count) {
  std::memmove(bytes + 1, bytes, count);
}

// A default member initializer's `this` is the object the braces build, not the method's.
struct Defaulted {
  unsigned long first;
  unsigned long second = first + 1;
};

struct Builder {
  // EXPECT: unsupported Builder::build(unsigned long)
  unsigned long build(unsigned long value) {
    Defaulted made{value};

    return made.second;
  }

  unsigned long first;
};

// A record result's path that falls off the end is undefined, as any other result's.
// EXPECT: unsupported fallsOff(bool)
inline Triple fallsOff(bool given) {
  if (given) {
    return {nullptr, 0, 0};
  }
}

// A variable read before an argument that assigns it is held, as Clang's code holds what it loaded.
// EXPECT: unsupported combine(unsigned long, unsigned long)
unsigned long combine(unsigned long first, unsigned long second);

// EXPECT: heapfunc heldVariable(unsigned long, unsigned long *)
// HOLDS: heldVariable(unsigned long, unsigned long *) (assign (var 4) (use (copy (var 0)))) (live 5) (assign (var 5) (use (copy (var 4)))) (live 6) (assign (var 6) (cast (int 64 unsigned) (const 5))) (assign (var 4) (use (copy (var 6)))) (live 7) (call (var 7) _Z7combinemm (copy (var 5)) (copy (at 1 0 (int 64 unsigned))))
inline unsigned long heldVariable(unsigned long value, unsigned long* pointer) {
  if (value > 0) {
    unsigned long copy = value;

    return combine(copy, (copy = 5, *pointer));
  }

  return 0;
}

// A variable usable in constant expressions holds its initializer evaluated as a constant, where
// std::is_constant_evaluated() is true.
// EXPECT: heapfunc whichValue(unsigned long)
constexpr unsigned long whichValue(unsigned long value) {
  if (__builtin_is_constant_evaluated()) {
    return value + 1000;
  }

  return value;
}

// EXPECT: unsupported readValue(const unsigned long &)
unsigned long readValue(const unsigned long& value);

// EXPECT: heapfunc constantInitialized()
// HOLDS: constantInitialized() (live 0) (assign (var 0) (use (const 1005)))
inline unsigned long constantInitialized() {
  const unsigned long known = whichValue(5);

  return readValue(known);
}

// An unbraced substatement is a scope of its own: its variable's storage ends with it.
unsigned long* keepAddress(unsigned long*& kept, unsigned long* pointer);

// EXPECT: unsupported unbraced(bool)
inline unsigned long unbraced(bool given) {
  unsigned long* kept = nullptr;

  // clang-format off: unbraced is the case
  if (given)
    unsigned long value = 5, other = *keepAddress(kept, &value);
  // clang-format on

  return kept != nullptr ? *kept : 0;
}

// Of the library's exceptions only the allocation failures are trusted: std::nested_exception's
// constructor captures the current exception.
// EXPECT: unsupported throwNested()
inline void throwNested() {
  throw std::nested_exception{};
}

// __builtin_expect's expectation is a constant, which reads nothing.
// EXPECT: unsupported expectedRead(long, const long *)
inline bool expectedRead(long value, const long* hint) {
  return __builtin_expect(value, *hint) != 0;
}

// A libc++ trap's reason drops the line of its header.
// EXPECT: heapfunc trapped()
// HOLDS: trapped() (trap "libc++: header: what failed")
inline void trapped() {
  __builtin_verbose_trap("libc++", "header:12: what failed");
}

// Loops: the condition at a head, the body, back to the head; `continue` goes to the next test, after
// the increment of a `for`, and `break` past the loop. A unit compiled without -fno-finite-loops
// lowers none of them (tests/heap_lowering_test.py).
// EXPECT: heapfunc countDown(unsigned long)
// HOLDS: countDown(unsigned long) (branch (copy (var 4)) 2 3)
// HOLDS: countDown(unsigned long) (assign (var 0) (binop sub (int 64 unsigned) (copy (var 0)) (copy (var 5))))
// HOLDS: countDown(unsigned long) (assign (var 1) (binop add (int 64 unsigned) (copy (var 1)) (copy (var 6))))) (goto 1)
inline unsigned long countDown(unsigned long count) {
  unsigned long steps = 0;

  while (count != 0) {
    count -= 1;
    steps += 1;
  }

  return steps;
}

// EXPECT: heapfunc firstZero(const int *, unsigned long)
// HOLDS: firstZero(const int *, unsigned long) (assign (var 2) (binop add (int 64 unsigned) (copy (var 2)) (copy (var 9))))) (goto 1)
// HOLDS: firstZero(const int *, unsigned long) (branch (copy (var 6)) 3 5)
// HOLDS: firstZero(const int *, unsigned long) (branch (copy (var 8)) 6 4)
inline unsigned long firstZero(const int* values, unsigned long count) {
  for (unsigned long index = 0; index < count; index += 1) {
    if (values[index] > 0) {
      continue;
    }

    if (values[index] == 0) {
      return index;
    }

    break;
  }

  return count;
}

// `while (true)` jumps into its body, and only its return leaves it.
// EXPECT: heapfunc spin(const int *)
// HOLDS: spin(const int *) (branch (copy (var 4)) 2 3)
// HOLDS: spin(const int *) (assign (var 1) (binop add (int 64 unsigned) (copy (var 1)) (copy (var 5))))) (goto 1)
inline unsigned long spin(const int* values) {
  unsigned long index = 0;

  while (true) {
    if (values[index] == 0) {
      return index;
    }

    index += 1;
  }
}

// EXPECT: unsupported conditionVariable(int *)
inline int conditionVariable(int* values) {
  int found = 0;

  while (int value = *values) {
    found = value;
  }

  return found;
}

// Shifts of an unsigned integer, by an integer below its width: tbc-heap's, undefined past it. A signed
// one, or one whose operand promotes to int, is not translated; a constant one is its value.
// EXPECT: heapfunc shiftedRight(unsigned long, unsigned long)
// HOLDS: shiftedRight(unsigned long, unsigned long) (shift shr (int 64 unsigned) (copy (var 0)) (copy (var 1)))
inline unsigned long shiftedRight(unsigned long value, unsigned long count) {
  return value >> count;
}

// EXPECT: heapfunc shiftedLeft(unsigned int, int)
// HOLDS: shiftedLeft(unsigned int, int) (shift shl (int 32 unsigned) (copy (var 0)) (copy (var 1)))
inline unsigned shiftedLeft(unsigned value, int count) {
  return value << count;
}

// EXPECT: unsupported signedShift(int)
inline int signedShift(int value) {
  return value << 1;
}

// EXPECT: unsupported promotedShift(unsigned char)
inline int promotedShift(unsigned char value) {
  return value >> 1;
}

// EXPECT: heapfunc constantShift()
// HOLDS: constantShift() (ret (const 1024))
inline unsigned long constantShift() {
  return 1UL << 10;
}

// `~a` flips the bits, the `xor` with all ones Clang emits.
// EXPECT: heapfunc flipped(unsigned int)
// HOLDS: flipped(unsigned int) (bitop xor (int 32 unsigned) (copy (var 0)) (const -1))
inline unsigned flipped(unsigned value) {
  return ~value;
}

// An integer updated by one of its type: read, the operation, written back.
// EXPECT: heapfunc updated(unsigned long &, unsigned long)
// HOLDS: updated(unsigned long &, unsigned long) (assign (at 0 0 (int 64 unsigned)) (bitop and (int 64 unsigned) (copy (at 0 0 (int 64 unsigned))) (copy (var 1))))
// HOLDS: updated(unsigned long &, unsigned long) (assign (at 0 0 (int 64 unsigned)) (bitop or (int 64 unsigned) (copy (at 0 0 (int 64 unsigned))) (const 1)))
// HOLDS: updated(unsigned long &, unsigned long) (assign (at 0 0 (int 64 unsigned)) (bitop xor (int 64 unsigned) (copy (at 0 0 (int 64 unsigned))) (const 2)))
inline void updated(unsigned long& bits, unsigned long mask) {
  bits &= mask;
  bits |= 1UL;
  bits ^= 2UL;
}

// EXPECT: unsupported signedUpdate(int &)
inline void signedUpdate(int& value) {
  value += 1;
}

// EXPECT: unsupported narrowUpdate(unsigned char &)
inline void narrowUpdate(unsigned char& value) {
  value += 1;
}

// EXPECT: unsupported scaled(unsigned long &)
inline void scaled(unsigned long& value) {
  value *= 2;
}

// libc++'s countr_zero and countl_zero: zero bits, or the fallback at 0. Without one, at 0 they are
// undefined, which is not translated.
// EXPECT: heapfunc trailing(unsigned long)
// HOLDS: trailing(unsigned long) (count ctz (int 64 unsigned) (copy (var 0)) (const 64))
inline int trailing(unsigned long value) {
  return __builtin_ctzg(value, 64);
}

// EXPECT: heapfunc leading(unsigned long)
// HOLDS: leading(unsigned long) (count clz (int 64 unsigned) (copy (var 0)) (const 64))
inline int leading(unsigned long value) {
  return __builtin_clzg(value, 64);
}

// EXPECT: unsupported trailingUndefined(unsigned long)
inline int trailingUndefined(unsigned long value) {
  return __builtin_ctzg(value);
}

// A temporary of a statement's condition ends before its branch; one of a conditional inside an
// expression is not translated.
struct Range {
  int* data;
  unsigned long size;

  // EXPECT: heapfunc Range::at(unsigned long) const
  [[nodiscard]] int& at(unsigned long index) const noexcept {
    return data[index];
  }
};

// EXPECT: heapfunc rangeOf(int *)
inline Range rangeOf(int* data) noexcept {
  return Range{data, 1};
}

// EXPECT: heapfunc firstIsZero(int *)
// HOLDS: firstIsZero(int *) (dead 1)) (branch (copy (var 5)) 1 2)
inline bool firstIsZero(int* data) {
  if (rangeOf(data).at(0) == 0) {
    return true;
  }

  return false;
}

// EXPECT: unsupported firstOrTwo(int *)
inline int firstOrTwo(int* data) {
  return rangeOf(data).at(0) == 0 ? 1 : 2;
}

// A structured binding of a class is the member it binds; one through std::tuple_element is not
// translated.
// EXPECT: heapfunc dataOf(int *)
// HOLDS: dataOf(int *) (ret (copy (at 2 0 (ptr))))
inline int* dataOf(int* data) {
  auto [first, size] = rangeOf(data);

  return first;
}

// EXPECT: unsupported tupleFirst()
inline int tupleFirst() {
  auto [first, second] = std::pair<int, int>{1, 2};

  return first;
}

// The address of a constant global: its symbol, and its integer cells in an item of its own. A global
// that may be written, or whose value is not integers, is not translated.
inline constexpr unsigned char table[4] = {1, 2, 3, 4};

// EXPECT: heapfunc tableOf()
// HOLDS: tableOf() (ret (global table))
inline const unsigned char* tableOf() {
  return table;
}

// EXPECT: heapglobal table
// HOLDS: table (cells (0 (int 8 unsigned) 1) (1 (int 8 unsigned) 2) (2 (int 8 unsigned) 3) (3 (int 8 unsigned) 4))

inline int counter = 0;

// EXPECT: unsupported counterOf()
inline int* counterOf() {
  return &counter;
}

inline constexpr const int* nowhere = nullptr;

// EXPECT: heapfunc nowhereOf()
inline const int* const* nowhereOf() {
  return &nowhere;
}

// EXPECT: unsupported nowhere

struct Cell {
  mutable int value;
};

inline constexpr Cell cell{1};

// EXPECT: unsupported cellOf()
inline const Cell* cellOf() {
  return &cell;
}

// A weak or selectany definition: the linker may keep another unit's, of other bytes.
[[gnu::weak]] extern const int weakTable[2] = {1, 2};

// EXPECT: unsupported weakTableOf()
inline const int* weakTableOf() {
  return weakTable;
}

[[gnu::selectany]] extern const int anyTable[2] = {1, 2};

// EXPECT: unsupported anyTableOf()
inline const int* anyTableOf() {
  return anyTable;
}

// memset is one of tbc-heap's externals.
// EXPECT: heapfunc cleared(char *, unsigned long)
// HOLDS: cleared(char *, unsigned long) (call _ memset (copy (var 0)) (const 0) (copy (var 1)))
inline void cleared(char* bytes, unsigned long count) {
  std::memset(bytes, 0, count);
}

// An aggregate built in place from one value per field, as std::construct_at builds one; a trivial
// destructor's call ends each scalar, a non-trivial one is a call.
struct Two {
  int first;
  int second;
};

// EXPECT: heapfunc builtTwo(void *, int, int)
// HOLDS: builtTwo(void *, int, int) (assign (at 0 0 (int 32 signed)) (use (copy (var 1)))) (assign (at 0 4 (int 32 signed)) (use (copy (var 2))))
inline Two* builtTwo(void* storage, int first, int second) {
  return ::new (storage) Two(first, second);
}

// A field the list leaves out is value-initialized: 0.
// EXPECT: heapfunc builtHalf(void *, int)
// HOLDS: builtHalf(void *, int) (assign (at 0 4 (int 32 signed)) (use (const 0)))
inline Two* builtHalf(void* storage, int first) {
  return ::new (storage) Two(first);
}

// EXPECT: heapfunc endedTwo(Two *)
// HOLDS: endedTwo(Two *) (kill (at 0 0 (int 32 signed))) (kill (at 0 4 (int 32 signed)))
inline void endedTwo(Two* two) {
  two->~Two();
}

// EXPECT: heapfunc endedHeld(Held *)
// HOLDS: endedHeld(Held *) (call _ _ZN4HeldD1Ev (copy (var 0)))
inline void endedHeld(Held* held) {
  held->~Held();
}

// `std::move(x)` of a parameter designates the parameter.
// EXPECT: heapfunc stored(int *, int)
// HOLDS: stored(int *, int) (assign (at 0 0 (int 32 signed)) (use (copy (var 1))))
inline void stored(int* target, int value) {
  *target = std::move(value);
}

// So does `std::as_const(x)`.
// EXPECT: heapfunc storedConst(int *, int)
// HOLDS: storedConst(int *, int) (assign (at 0 0 (int 32 signed)) (use (copy (var 1))))
inline void storedConst(int* target, int value) {
  *target = std::as_const(value);
}

// An operator that is not a method, as a hidden friend, is a call of its operands in order.
struct Mark {
  // EXPECT: heapfunc operator==(const Mark &, const Mark &)
  friend inline bool operator==(const Mark& left, const Mark& right) noexcept {
    return left.at == right.at;
  }

  int at;
};

// A compound assignment that is not a method is rejected: its right operand is evaluated first.
// EXPECT: heapfunc operator+=(Mark &, int)
inline Mark& operator+=(Mark& mark, int step) noexcept {
  mark.at = step;
  return mark;
}

// EXPECT: unsupported advanced(Mark &, int)
inline void advanced(Mark& mark, int step) {
  mark += step;
}

// EXPECT: heapfunc sameMark(const Mark &, const Mark &)
// HOLDS: sameMark(const Mark &, const Mark &) (call (var 2) _ZeqRK4MarkS1_ (copy (var 0)) (copy (var 1)))
inline bool sameMark(const Mark& left, const Mark& right) {
  return left == right;
}

// A record variable left to its trivial default construction is storage of its own, uninitialized, as
// Clang's alloca is.
// EXPECT: heapfunc defaulted(int)
// HOLDS: defaulted(int) (live 1) (live 2) (assign (var 2) (use (addr 1))) (assign (at 2 0 (int 32 signed)) (use (copy (var 0))))
inline int defaulted(int value) {
  Two two;

  two.first = value;
  return two.first;
}

// A placement new copying a record by its trivial constructor is the source's bytes over the object's,
// the llvm.memcpy Clang emits.
// EXPECT: heapfunc copiedTwo(void *, const Two &)
// HOLDS: copiedTwo(void *, const Two &) (call _ memcpy (copy (var 0)) (copy (var 1)) (const 8))
inline Two* copiedTwo(void* storage, const Two& two) {
  return ::new (storage) Two(two);
}

// A field a constructor copies by its trivial constructor is the source's bytes over the field's.
struct Carried {
  // EXPECT: heapfunc Carried::Carried(const Carried &)
  // HOLDS: Carried::Carried(const Carried &) (live 3) (assign (var 3) (offset (copy (var 0)) (const 4) 1)) (call _ memcpy (copy (var 3)) (copy (var 2)) (const 8))
  Carried(const Carried& other) noexcept
      : marker_(other.marker_),
        two_(other.two_) {}

  int marker_;
  Two two_;
};

// `++p` and `--p` of a pointer whose value is discarded move it one element.
struct Cursor {
  // EXPECT: heapfunc Cursor::forward()
  // HOLDS: Cursor::forward() (assign (at 0 0 (ptr)) (offset (copy (at 0 0 (ptr))) (const 1) 4))
  void forward() noexcept {
    ++at_;
  }

  // EXPECT: heapfunc Cursor::backward()
  // HOLDS: Cursor::backward() (assign (at 0 0 (ptr)) (offset (copy (at 0 0 (ptr))) (const -1) 4))
  void backward() noexcept {
    at_--;
  }

  int* at_;
};

// `T(x)` of a converting constructor is the construction itself, at the result's pointer, as span's
// `iterator(data() + size())` is.
struct Wrapped {
  // EXPECT: heapfunc Wrapped::Wrapped(int *)
  explicit Wrapped(int* pointer) noexcept
      : pointer_(pointer) {}

  int* pointer_;
};

// EXPECT: heapfunc wrapped(int *)
// HOLDS: wrapped(int *) (call _ _ZN7WrappedC1EPi (copy (var 0)) (copy (var 1)))
inline Wrapped wrapped(int* pointer) {
  return Wrapped(pointer);
}

// EXPECT: unsupported mayThrow()
void mayThrow();

// A named return value whose destructor is not trivial is destroyed where an exception leaves the function
// once it is constructed, as Clang's cleanup does: a handler of the rest of the function, in a block of its
// own after the construction's.
// EXPECT: heapfunc guarded(int *)
// HOLDS: guarded(int *) (block ((call _ _ZN4HeldC1EPi (copy (var 0)) (copy (var 1)))) (goto 1))
// HOLDS: guarded(int *) (block ((call _ _Z8mayThrowv)) (ret) (unwind 2))
// HOLDS: guarded(int *) (block ((call _ _ZN4HeldD1Ev (copy (var 0)))) (resume))
inline Held guarded(int* pointer) {
  Held held{pointer};

  mayThrow();
  return held;
}

// The locals made after the variable end before the cleanup destroys it, the last first, as C++ ends them
// on an unwind before it destroys the variable.
// EXPECT: heapfunc guardedLate(int *)
// HOLDS: guardedLate(int *) (block ((dead 2) (call _ _ZN4HeldD1Ev (copy (var 0)))) (resume))
inline Held guardedLate(int* pointer) {
  Held held{pointer};
  int late = 5;

  held.pointer_ = &late;
  mayThrow();
  return held;
}

// Not in a noexcept function, whose unwinding ends in std::terminate.
// EXPECT: unsupported guardedQuietly(int *)
inline Held guardedQuietly(int* pointer) noexcept {
  Held held{pointer};

  mayThrow();
  return held;
}

// Nor inside a try, whose handler runs before the cleanup.
// EXPECT: unsupported guardedTried(int *)
inline Held guardedTried(int* pointer) {
  try {
    Held held{pointer};

    mayThrow();
    return held;
  } catch (...) {
    throw;
  }
}

// A defaulted default constructor, once used, is its fields' default initializers, as a written `T() {}`;
// another defaulted function's body, as a copy's, is not spelled.
struct Initialized {
  // EXPECT: heapfunc Initialized::Initialized()
  // HOLDS: Initialized::Initialized() (assign (at 0 0 (ptr)) (use (null))) (assign (at 0 8 (int 32 signed)) (use (const 3)))
  Initialized() noexcept = default;

  // EXPECT: unsupported Initialized::Initialized(const Initialized &)
  Initialized(const Initialized&) noexcept = default;

  int* pointer_ = nullptr;
  int count_ = 3;
};

// EXPECT: heapfunc initializedCount()
inline int initializedCount() {
  Initialized made;
  Initialized copied{made};

  return copied.count_;
}

// A trivial copy of a class without data is no code, as Clang's: [[no_unique_address]] may put the class at
// another object's address, whose byte a copy of one byte would change.
struct Empty {};

// EXPECT: heapfunc copiedEmpty(void *, const Empty &)
// HOLDS: copiedEmpty(void *, const Empty &) (block () (ret (copy (var 0))))
inline Empty* copiedEmpty(void* storage, const Empty& empty) {
  return ::new (storage) Empty(empty);
}

// EXPECT: heapfunc assignedEmpty(Empty &, const Empty &)
// HOLDS: assignedEmpty(Empty &, const Empty &) (block () (ret))
inline void assignedEmpty(Empty& target, const Empty& source) {
  target = source;
}

struct Tagged {
  // EXPECT: heapfunc Tagged::Tagged(const Empty &, int)
  // HOLDS: Tagged::Tagged(const Empty &, int) (block ((assign (at 0 0 (int 32 signed)) (use (copy (var 2))))) (ret))
  Tagged(const Empty& tag, int value) noexcept
      : value_(value),
        tag_(tag) {}

  int value_;
  [[no_unique_address]] Empty tag_;
};

// EXPECT: heapfunc tagged(const Empty &)
inline int tagged(const Empty& tag) {
  Tagged made(tag, 513);

  return made.value_;
}

// H1: Trivial record self-assignment must be well-defined (not UB under overlapping memcpy).
struct SingleInt {
  unsigned int x;
};

// EXPECT: heapfunc selfAssignRecord(unsigned int)
// HOLDS: selfAssignRecord(unsigned int) (call _ memmove
inline unsigned int selfAssignRecord(unsigned int value) {
  SingleInt a{value};

  a = a;
  return a.x;
}

// H2: Unsigned shift lowers to `(shift ...)` (UB on out-of-range without sanitizer) or guards with
// `(trap ...)` when `-fsanitize=shift` is active.
// EXPECT: heapfunc shiftByCount(unsigned int)
// HOLDS: shiftByCount(unsigned int) (shift shl (int 32 unsigned)
inline unsigned int shiftByCount(unsigned int count) {
  return 1u << count;
}
