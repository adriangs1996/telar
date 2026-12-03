// Functions tbc lowers to tbc-core, with what the verified checker decides of each (EXPECT) and the
// arguments the differential test runs them with (RUN): the native program, compiled with telar's
// flags, and tbc-core's interpreter must agree on every accepted function. A rejected function
// marked UB reaches undefined behavior in tbc-core's semantics with those arguments; the checker
// rejects more than that, as Rust's borrow checker does.

// EXPECT: sum accepted
// RUN: sum 3 4
// RUN: sum 2147483647 1
int sum(int a, int b) {
  return a + b;
}

// EXPECT: narrow accepted
// RUN: narrow 300
// RUN: narrow -129
signed char narrow(int value) {
  signed char small = static_cast<signed char>(value);

  small += 1;
  return small;
}

// A divisor the checker knows nothing of may be -1, and the minimum divided by -1 is undefined.
// EXPECT: quotient rejected
// UB: quotient -2147483648 -1
int quotient(int a, int b) {
  return a / b + a % b;
}

// EXPECT: halve accepted
// RUN: halve 17
// RUN: halve -17
// RUN: halve -2147483648
int halve(int a) {
  return a / 2 + a % 2;
}

// EXPECT: by_zero accepted
// RUN: by_zero 5
unsigned by_zero(unsigned a) {
  unsigned zero = 0;

  return a / zero;
}

// EXPECT: flag accepted
// RUN: flag 1
// RUN: flag 0
bool flag(bool start) {
  bool value = start;

  value += 1;
  value *= 2;
  return value;
}

// Falling off the end of a function that returns a value is undefined.
// EXPECT: falls rejected
// UB: falls 0
int falls(int x) {
  if (x != 0) {
    return 1;
  }
}

// EXPECT: collatz accepted
// RUN: collatz 27
// RUN: collatz 1
int collatz(int n) {
  int steps = 0;

  while (n != 1) {
    if (n % 2 == 0) {
      n = n / 2;
    } else {
      n = 3 * n + 1;
    }
    ++steps;
  }
  return steps;
}

// EXPECT: loops accepted
// RUN: loops 10
// RUN: loops 0
long loops(long count) {
  long total = 0;

  for (long i = 0; i < count; ++i) {
    if (i == 7) {
      break;
    }
    if (i % 3 == 0) {
      continue;
    }
    total += i;
  }

  long down = count;

  do {
    total -= 1;
    down = down - 1;
  } while (down > 0);
  return total;
}

// EXPECT: logic accepted
// RUN: logic 1 2
// RUN: logic 0 5
// RUN: logic -3 -3
int logic(int a, int b) {
  bool both = a > 0 && b > 0;
  bool either = a == b || b > 3;

  return (both ? 10 : 0) + (either ? 1 : 0) + (!both ? 100 : 0);
}

// EXPECT: through_reference accepted
// RUN: through_reference 5
int through_reference(int start) {
  int value = start;
  int& alias = value;

  alias = alias * 2;
  return value;
}

// EXPECT: through_pointer accepted
// RUN: through_pointer 5 6
int through_pointer(int a, int b) {
  int first = a;
  int second = b;
  int* pointer = &first;

  *pointer += 10;
  pointer = &second;
  *pointer += 100;
  return first + second;
}

// EXPECT: shared_readers accepted
// RUN: shared_readers 4
int shared_readers(int start) {
  int value = start;
  const int& first = value;
  const int& second = value;

  return first + second + value;
}

// The write to `value` ends `alias`, which is read after it.
// EXPECT: write_ends_reference rejected
// UB: write_ends_reference 0
int write_ends_reference(int start) {
  int value = start;
  int& alias = value;

  value = 1;
  return alias;
}

// Reading `value` while `alias` may write it is what Rust rejects. Tree Borrows lets a `&mut` that
// has not been written through survive a foreign read, so this one reaches no undefined behavior:
// the checker is stricter than the semantics, as the borrow checker is.
// EXPECT: read_freezes_reference rejected
int read_freezes_reference(int start) {
  int value = start;
  int* alias = &value;
  int copy = value;

  *alias = copy;
  return value;
}

// The second `&mut` is written while the first is used after it.
// EXPECT: two_unique rejected
// UB: two_unique 0
int two_unique(int start) {
  int value = start;
  int* first = &value;
  int* second = &value;

  *second = 2;
  return *first;
}

// The pointer outlives the block of its referent.
// EXPECT: dangling rejected
// UB: dangling 0
int dangling(int start) {
  int* pointer = &start;
  {
    int value = start;

    pointer = &value;
  }
  return *pointer;
}

// EXPECT: uninitialized rejected
// UB: uninitialized 0
int uninitialized(int flag) {
  int value;

  if (flag != 0) {
    value = 1;
  }
  return value;
}

// A call of another function of the unit, which the interpreter runs too.
// EXPECT: calls accepted
// RUN: calls 3
// RUN: calls 2147483647
int calls(int a) {
  return sum(a, a);
}

// A reference parameter is its referent, passed in and borrowed on entry.
// EXPECT: increments accepted
void increments(int& value) {
  value = value + 1;
}

// A method reaches its object through the integer fields it names, each borrowed on entry: `&mut`
// in a method that may write them, `&` in a const one.
struct Tally {
  int count = 0;
  int total = 0;

  // EXPECT: Tally::add accepted
  void add(int value) {
    ++count;
    total = total + value;
  }

  // EXPECT: Tally::sum accepted
  [[nodiscard]] int sum() const {
    return total;
  }

  // A signed division by a field: -1 is a count it may hold.
  // EXPECT: Tally::mean rejected
  // UB: Tally::mean -1 -2147483648
  [[nodiscard]] int mean() const {
    return count == 0 ? 0 : total / count;
  }

  // EXPECT: Tally::addTwice accepted
  void addTwice(int value) {
    add(value);
    add(value);
  }
};

// An object that borrows nothing is storage tbc-core holds without seeing into it: what it does it
// does in the calls it is given to, `&` for a const method and `&mut` otherwise.
struct Cell {
  int value = 0;

  // EXPECT: Cell::set accepted
  void set(int next) {
    value = next;
  }

  // EXPECT: Cell::get accepted
  [[nodiscard]] int get() const {
    return value;
  }
};

// EXPECT: usesCell accepted
int usesCell(int start) {
  Cell cell;

  cell.set(start);
  return cell.get();
}

// A callee is given each `&mut` with nothing else reaching its referent: one local passed twice,
// once by `&mut`, is rejected, as Rust rejects `two(&mut x, &x)`.
// EXPECT: two accepted
void two(int& target, const int& source) {
  target = source;
}

// EXPECT: passesTwice rejected
void passesTwice(int start) {
  int value = start;

  two(value, value);
}

// A trivial default constructor leaves the object indeterminate: a method that reads it is given
// a referent without a value, which the checker rejects.
struct Pair {
  int first;
  int second;

  // EXPECT: Pair::sum accepted
  [[nodiscard]] int sum() const {
    return first + second;
  }
};

// EXPECT: readsIndeterminate rejected
int readsIndeterminate() {
  Pair pair;

  return pair.sum();
}

// A union's members share their bytes, so a method that names one lowers through an opaque call
// (approximate in tbc-verify, excluded from call-free frame attributes).
struct Either {
  union {
    int whole;
    unsigned part;
  } value;

  // EXPECT: Either::pun approximate
  [[nodiscard]] unsigned pun() const {
    return value.part;
  }
};

// Methods of classes with virtual bases or virtual functions lower through opaque calls so they
// are approximate in tbc-verify and never marked call-free.
struct Shared {
  int count;
};

struct Derived : virtual Shared {
  int own;

  // EXPECT: Derived::base approximate
  [[nodiscard]] int base() const {
    return count;
  }
};

struct Shape {
  int sides;

  // EXPECT: Shape::kind accepted
  [[nodiscard]] virtual int kind() const {
    return 1;
  }

  // EXPECT: Shape::edges approximate
  [[nodiscard]] int edges() const {
    return sides;
  }
};

// A local with a non-trivial destructor emits an explicit destructor call on scope exit.
struct Guard {
  int depth;

  // EXPECT: Guard::~Guard approximate
  ~Guard() {
    depth = 0;
  }
};

// EXPECT: guarded approximate
int guarded(int value) {
  Guard guard;

  return value;
}

// A volatile access lowers through an opaque call so it is not treated as a plain read.
// EXPECT: readsVolatile approximate
int readsVolatile(volatile int& value) {
  return value;
}

// A call of a constexpr function outside a constant expression is a call the code makes: it is
// lowered as one, not folded to its value.
// EXPECT: triple accepted
// RUN: triple 5
constexpr int triple(int value) {
  return value * 3;
}

// EXPECT: tripledFour accepted
// RUN: tripledFour 1
int tripledFour(int value) {
  return triple(4) + value;
}

// Bitwise and shift operations match native C++ semantics, with oversized shifts trapping.
// EXPECT: bitwise accepted
// RUN: bitwise 240 15
// RUN: bitwise -7 42
int bitwise(int a, int b) {
  return ((a & b) | (a ^ b)) + (~a);
}

// EXPECT: shifts accepted
// RUN: shifts 3 4
// RUN: shifts -16 2
// RUN: shifts 1 32
int shifts(int a, int k) {
  return (a << k) + (a >> k);
}

// Guarded signed division proves the divisor cannot be -1 along the taken branch.
// EXPECT: guarded_div accepted
// RUN: guarded_div -2147483648 2
// RUN: guarded_div 17 -1
int guarded_div(int a, int b) {
  if (b <= 0) {
    return 0;
  }
  return a / b + a % b;
}

// Widening a narrower unsigned integer to a wider signed type proves it cannot be -1.
// EXPECT: widened_div accepted
// RUN: widened_div -2147483648 3
// RUN: widened_div 42 0
int widened_div(int a, unsigned short b) {
  int d = b;
  return a / d;
}

// Switch cases lower natively without synthetic opaque calls.
// EXPECT: switch_val accepted
// RUN: switch_val 0
// RUN: switch_val 2
// RUN: switch_val 99
int switch_val(int x) {
  switch (x) {
  case 0:
    return 10;
  case 1:
  case 2:
    return 20;
  default:
    return -1;
  }
}

// IEEE-754 floating-point arithmetic, comparisons, and casts lower natively.
// EXPECT: float_math accepted
// RUN: float_math 3 4
// RUN: float_math -5 2
int float_math(int a, int b) {
  double x = static_cast<double>(a) * 1.5;
  double y = static_cast<double>(b) + 0.5;
  double z = -(x - y);
  return (z > 0.0) ? static_cast<int>(z) : static_cast<int>(-z);
}

// Plain local structs flatten into per-field locals with native Tree Borrows.
// EXPECT: flat_struct accepted
// RUN: flat_struct 3 4
int flat_struct(int a, int b) {
  Pair p{a, b};
  int& ref = p.first;
  ref += 10;
  return p.first + p.second;
}

// Constant-indexed small local arrays flatten into per-element locals.
// EXPECT: flat_array accepted
// RUN: flat_array 5
int flat_array(int a) {
  int arr[3] = {a, a + 1, a + 2};
  arr[1] += 10;
  return arr[0] + arr[1] + arr[2];
}

// Struct parameters whose uses are all plain field accesses explode into per-field borrows.
// EXPECT: sum_pair accepted
int sum_pair(const Pair& p) {
  return p.first + p.second;
}

// Views borrowing an owning local lower to real tbc-core references: using a view after mutating
// its owner is rejected by Tree Borrows and reaches UB in tbc-core.
#include <string_view>

struct OwnedText {
  int len = 0;

  // EXPECT: OwnedText::view approximate
  [[nodiscard]] std::string_view view() const {
    return {};
  }

  // EXPECT: OwnedText::append accepted
  void append(int n) {
    len += n;
  }
};

// OwnedText::append explodes `this->len` while `text` stays a whole-object borrow target for `v`,
// so `view_borrow_ok` is approximate (not rejected), whereas `view_borrow_invalidated` is rejected.
// EXPECT: view_borrow_ok approximate
int view_borrow_ok(int n) {
  OwnedText text;
  auto v = text.view();
  int sz = static_cast<int>(v.size());
  text.append(n);
  return sz;
}

// EXPECT: view_borrow_invalidated rejected
int view_borrow_invalidated(int n) {
  OwnedText text;
  auto v = text.view();
  text.append(n);
  return static_cast<int>(v.size());
}

// Binary32 float is not modeled as binary64: it lowers through opaque calls (approximate).
// EXPECT: float32_round approximate
int float32_round(int value) {
  float f = static_cast<float>(value);
  return static_cast<int>(f);
}

// Narrow float-to-int conversions saturate to the destination width, matching -fno-strict-float-cast-overflow.
// EXPECT: double_to_u8 accepted
// RUN: double_to_u8 256
// RUN: double_to_u8 -5
// RUN: double_to_u8 42
unsigned char double_to_u8(int value) {
  return static_cast<unsigned char>(static_cast<double>(value));
}

// EXPECT: double_to_i8 accepted
// RUN: double_to_i8 200
// RUN: double_to_i8 -200
// RUN: double_to_i8 -17
signed char double_to_i8(int value) {
  return static_cast<signed char>(static_cast<double>(value));
}

// Exhaustive enum switch without default continues past the switch for unnamed enum values.
enum class Color : int {
  Red = 0,
  Blue = 1,
};

// EXPECT: enum_switch_fallthrough accepted
// RUN: enum_switch_fallthrough 0
// RUN: enum_switch_fallthrough 1
// RUN: enum_switch_fallthrough 99
int enum_switch_fallthrough(int raw) {
  Color c = static_cast<Color>(raw);

  switch (c) {
  case Color::Red:
    return 10;
  case Color::Blue:
    return 20;
  }

  return 42;
}

// Because an unnamed enum value falls through, a variable initialized only in the named cases is
// uninitialized after the switch and must be rejected.
// EXPECT: enum_switch_uninit rejected
// UB: enum_switch_uninit 99
int enum_switch_uninit(int raw) {
  Color c = static_cast<Color>(raw);
  int out;

  switch (c) {
  case Color::Red:
    out = 10;
    break;
  case Color::Blue:
    out = 20;
    break;
  }

  return out;
}

// `if consteval` takes its runtime (`else`) branch at runtime, never the constant-evaluation branch.
// EXPECT: runtime_if_consteval accepted
// RUN: runtime_if_consteval
int runtime_if_consteval() {
  int x = 1;
  if consteval {
    x = 2;
  } else {
    x = 3;
  }
  return x;
}

// `if ! consteval` takes its `then` branch at runtime.
// EXPECT: runtime_if_not_consteval accepted
// RUN: runtime_if_not_consteval
int runtime_if_not_consteval() {
  int x = 1;
  if !consteval {
    x = 3;
  } else {
    x = 2;
  }
  return x;
}

// IEEE-754 binary64 return values are preserved across calls; unsupported non-scalar returns are approximate.
// EXPECT: return_double accepted
double return_double() {
  return 7.5;
}

// EXPECT: call_return_double accepted
// RUN: call_return_double
int call_return_double() {
  return static_cast<int>(return_double());
}

// EXPECT: return_float32 approximate
float return_float32() {
  return 7.5f;
}

// GNU omitted-middle `?:` evaluates its first operand exactly once.
// EXPECT: gnu_elvis accepted
// RUN: gnu_elvis 5
// RUN: gnu_elvis 0
int gnu_elvis(int fallback) {
  int n = 0;
  int a = (++n ?: fallback);
  return 10 * n + a;
}

// Cross-function calls with scope exits, shadowing, and side-effect ordering.
// EXPECT: step_value accepted
// RUN: step_value 4
int step_value(int x) {
  return x * 2 + 1;
}

// EXPECT: nested_scopes_and_calls accepted
// RUN: nested_scopes_and_calls 3
// RUN: nested_scopes_and_calls -2
int nested_scopes_and_calls(int x) {
  int total = 0;
  {
    int local = step_value(x);
    total += local;
  }
  {
    int local = step_value(total);
    if (local > 0) {
      int inner = local - x;
      total += inner;
    } else {
      total -= local;
    }
  }
  return total;
}

// Cross-function double arithmetic and comparison.
// EXPECT: scale_double accepted
double scale_double(int x) {
  return static_cast<double>(x) * 1.25 + 0.5;
}

// EXPECT: call_scale_double accepted
// RUN: call_scale_double 4
// RUN: call_scale_double -3
int call_scale_double(int x) {
  double v = scale_double(x);
  return v >= 0.0 ? static_cast<int>(v * 10.0) : static_cast<int>(-v * 10.0);
}

// Non-scalar struct return is explicitly marked approximate rather than silently returning 0 as accepted.
// EXPECT: return_pair_struct approximate
Pair return_pair_struct(int a, int b) {
  return Pair{a, b};
}

// C++23 sequences compound-assignment RHS before reading the LHS destination.
// EXPECT: compound_assign_rhs_mutates_lhs accepted
// RUN: compound_assign_rhs_mutates_lhs 1
// RUN: compound_assign_rhs_mutates_lhs 7
int compound_assign_rhs_mutates_lhs(int x) {
  x += (x = 5);
  return x;
}

// EXPECT: compound_shl_rhs_mutates_lhs accepted
// RUN: compound_shl_rhs_mutates_lhs 1
int compound_shl_rhs_mutates_lhs(int x) {
  x <<= (x = 3);
  return x;
}

// Wide shift counts must be range-checked at their original width before narrowing to the LHS width.
// EXPECT: shift_left_wide_count accepted
// RUN: shift_left_wide_count 1 3
// RUN: shift_left_wide_count 1 4294967296
// RUN: shift_left_wide_count 1 -1
int shift_left_wide_count(int x, long long n) {
  return x << n;
}

// EXPECT: shift_right_wide_count accepted
// RUN: shift_right_wide_count 16 2
// RUN: shift_right_wide_count 16 4294967296
// RUN: shift_right_wide_count 16 -1
int shift_right_wide_count(int x, long long n) {
  return x >> n;
}

// EXPECT: compound_shift_wide_count accepted
// RUN: compound_shift_wide_count 1 4
// RUN: compound_shift_wide_count 1 4294967296
// RUN: compound_shift_wide_count 1 -1
int compound_shift_wide_count(int x, long long n) {
  x <<= n;
  return x;
}

// Binding a reference to a non-tracked lvalue (conditional operator) cannot silently copy into a
// fresh slot while claiming accepted precision.
// EXPECT: conditional_ref_assign approximate
int conditional_ref_assign(int flag, int a, int b) {
  int& r = flag ? a : b;
  r = 9;
  return a;
}

// Binding a const reference to a materialized prvalue temporary legitimately creates a fresh slot.
// EXPECT: const_ref_materialized_temp accepted
// RUN: const_ref_materialized_temp 3 4
int const_ref_materialized_temp(int a, int b) {
  const int& r = a + b;
  return r;
}

// Stateful function-local static and thread_local initializers run once per process/thread, not per call.
// EXPECT: static_local_init_side_effect approximate
int static_local_init_side_effect(int x) {
  static int a = ++x;
  (void)a;
  return x;
}

// EXPECT: thread_local_init_side_effect approximate
int thread_local_init_side_effect(int x) {
  thread_local int a = ++x;
  (void)a;
  return x;
}

// Lossy value substitutions (32-bit float literal, nullptr, non-flattened array) must be
// approximate by construction rather than silently returning 0 as accepted.
// EXPECT: float32_literal_approximate approximate
int float32_literal_approximate(int x) {
  float f = 1.5f;
  (void)f;
  return x;
}

// EXPECT: null_ptr_approximate approximate
int null_ptr_approximate(int x) {
  const int* p = nullptr;
  (void)p;
  return x;
}

// C1: C++ sequences the left operand of `<<` / `>>` before the right operand.
// EXPECT: shift_left_rhs_mutates_lhs accepted
// RUN: shift_left_rhs_mutates_lhs 3
int shift_left_rhs_mutates_lhs(int x) {
  return x << (x = 1);
}

// EXPECT: shift_right_rhs_mutates_lhs accepted
// RUN: shift_right_rhs_mutates_lhs 12
int shift_right_rhs_mutates_lhs(int x) {
  return x >> (x = 1);
}

// C2: A reference bound through `*p` must not silently follow later pointer reassignment.
// EXPECT: ref_bound_through_reassigned_ptr approximate
// FRAME: ref_bound_through_reassigned_ptr no
int ref_bound_through_reassigned_ptr(int a, int b) {
  int* p = &a;
  int& r = *p;
  p = &b;
  return r;
}

// C3: Nested aggregate initialization must not silently substitute zero.
struct FlatPair {
  int a;
  int b;
};

struct FlatOuter {
  FlatPair p;
};

// EXPECT: make_flat_pair approximate
FlatPair make_flat_pair(int x) {
  return FlatPair{x, x + 1};
}

// EXPECT: nested_aggregate_functional_init accepted
// RUN: nested_aggregate_functional_init 3
int nested_aggregate_functional_init(int x) {
  FlatOuter o{FlatPair{x, x + 2}};
  return o.p.a + o.p.b;
}

// EXPECT: nested_aggregate_opaque_init approximate
// FRAME: nested_aggregate_opaque_init no
int nested_aggregate_opaque_init(int x) {
  FlatOuter o{make_flat_pair(x)};
  return o.p.a;
}

// C4: Constant-initialized locals usable in constant expressions must use Clang's evaluated value.
// EXPECT: consteval_vs_runtime accepted
constexpr int consteval_vs_runtime() {
  if consteval {
    return 7;
  }
  return 9;
}

// EXPECT: const_init_local_via_ref accepted
// RUN: const_init_local_via_ref
int const_init_local_via_ref() {
  const int c = consteval_vs_runtime();
  const int& r = c;
  return r;
}

// C5: Calling a static member through an object expression still evaluates the object expression.
struct StaticHelper {
  // EXPECT: StaticHelper::noop accepted
  static int noop() {
    return 0;
  }
};

// EXPECT: static_member_object_effect accepted
// RUN: static_member_object_effect 3
int static_member_object_effect(int x) {
  StaticHelper h;
  (void)(x++, h).noop();
  return x;
}

// C6: Variably modified declarations (VLAs and VLA type aliases) must not drop bound side effects.
// EXPECT: vla_decl_side_effect approximate
// FRAME: vla_decl_side_effect no
int vla_decl_side_effect(int x) {
  int arr[++x];
  (void)arr;
  return x;
}

// EXPECT: vla_alias_side_effect approximate
// FRAME: vla_alias_side_effect no
int vla_alias_side_effect(int x) {
  using Arr = int[++x];
  (void)sizeof(Arr);
  return x;
}

// C8: Clang cleanup attributes have observable scope-exit effects and must not be accepted/framed.
inline int g_cleanup_seen = 0;

// EXPECT: record_cleanup approximate
void record_cleanup(int* p) {
  g_cleanup_seen = *p;
}

// EXPECT: cleanup_attr_side_effect approximate
// FRAME: cleanup_attr_side_effect no
int cleanup_attr_side_effect(int x) {
  int local __attribute__((cleanup(record_cleanup))) = x;
  return local;
}

// C9: Temporary destructors at full-expression boundaries must not be silently dropped.
inline int g_temp_dtor_count = 0;

struct PingTemp {
  int v;

  // EXPECT: PingTemp::PingTemp approximate
  // FRAME: PingTemp::PingTemp no
  explicit PingTemp(int n)
      : v(n) {}

  // EXPECT: PingTemp::~PingTemp approximate
  ~PingTemp() {
    g_temp_dtor_count += v;
  }
};

// EXPECT: temp_dtor_full_expr approximate
// FRAME: temp_dtor_full_expr no
int temp_dtor_full_expr(int x) {
  PingTemp{x};
  return x;
}

// C10: Constructors with member initializers must not claim accepted/frame without storing fields.
struct CtorStore {
  int x;

  // EXPECT: CtorStore::CtorStore approximate
  // FRAME: CtorStore::CtorStore no
  explicit CtorStore(int v)
      : x(v) {}
};

// C11: Caller and callee must agree on exploded record argument signatures.
// EXPECT: sum_flat_pair accepted
int sum_flat_pair(const FlatPair& p) {
  return p.a + p.b;
}

// EXPECT: pass_flat_pair accepted
// RUN: pass_flat_pair 3 7
int pass_flat_pair(int a, int b) {
  FlatPair p{a, b};
  return sum_flat_pair(p);
}

// C12: Non-tracked lvalue reference call arguments must not silently copy into a fresh slot.
// EXPECT: set_ref_pair accepted
void set_ref_pair(int& dst, int& other) {
  dst = 9;
  (void)other;
}

// EXPECT: call_cond_ref_arg approximate
// FRAME: call_cond_ref_arg no
int call_cond_ref_arg(int which, int a, int b) {
  set_ref_pair(which ? a : b, a);
  return a;
}

// C13: Virtual dispatch through a base reference must not lower as a direct call to the base method.
struct VirtBase {
  // EXPECT: VirtBase::f accepted
  virtual int f() const {
    return 1;
  }
};

struct VirtDerived : VirtBase {
  // EXPECT: VirtDerived::f accepted
  int f() const override {
    return 2;
  }
};

// EXPECT: call_virtual_through_base approximate
// FRAME: call_virtual_through_base no
int call_virtual_through_base(const VirtBase& b) {
  return b.f();
}

// I1 + Composed: forward goto crossing a scope with an active RAII guard must be approximate.
// EXPECT: goto_skips_raii_guard approximate
// FRAME: goto_skips_raii_guard no
int goto_skips_raii_guard(int x) {
  {
    Guard g{x};
    if (x > 0) {
      goto done;
    }
    x += g.depth;
  }
done:
  return x;
}

// I2: while condition variable is scoped per iteration.
// EXPECT: while_cond_var_per_iteration accepted
// RUN: while_cond_var_per_iteration 4
int while_cond_var_per_iteration(int n) {
  int sum = 0;
  while (int k = n) {
    sum += k;
    --n;
  }
  return sum;
}

// I4: [[assume(...)]] and UB-contract function attributes mark approximate; [[likely]] stays exact.
// EXPECT: assume_attr_stmt approximate
// FRAME: assume_attr_stmt no
int assume_attr_stmt(int x) {
  [[assume(x > 0)]];
  return x;
}

// EXPECT: pure_attr_func approximate
// FRAME: pure_attr_func no
__attribute__((pure)) int pure_attr_func(int x) {
  return x + 1;
}

// EXPECT: likely_attr_stmt accepted
// RUN: likely_attr_stmt 5
// RUN: likely_attr_stmt -2
int likely_attr_stmt(int x) {
  if (x > 0) [[likely]] {
    return x + 1;
  }
  return 0;
}

// Composed: nested aggregate constructed with functional cast and passed to a callee.
// EXPECT: sum_flat_outer accepted
int sum_flat_outer(const FlatOuter& o) {
  return o.p.a + o.p.b;
}

// EXPECT: pass_nested_flat_outer accepted
// RUN: pass_nested_flat_outer 3 7
int pass_nested_flat_outer(int a, int b) {
  FlatOuter o{FlatPair{a, b}};
  return sum_flat_outer(o);
}

// Unified caller/callee `this` lowering: field-free methods take no `this` parameter,
// field-using methods match flattened receivers and fail closed on opaque receivers,
// and non-exploded methods put `this` after regular parameters.
struct FieldFree {
  // EXPECT: FieldFree::get accepted
  [[nodiscard]] int get(int k) const {
    return k * 2;
  }
};

// EXPECT: call_field_free_ref accepted
int call_field_free_ref(const FieldFree& s, int k) {
  return s.get(k);
}

// EXPECT: wrap_field_free_ref accepted
// RUN: wrap_field_free_ref 5
// RUN: wrap_field_free_ref -7
int wrap_field_free_ref(int k) {
  FieldFree s;
  return call_field_free_ref(s, k);
}

// EXPECT: field_free_receiver_effect accepted
// RUN: field_free_receiver_effect 4
int field_free_receiver_effect(int x) {
  FieldFree s;
  return (++x, s).get(x);
}

struct FieldBox {
  int a;
  int b;

  // EXPECT: FieldBox::sum_with accepted
  [[nodiscard]] int sum_with(int k) const {
    return a + b + k;
  }
};

// EXPECT: call_field_box_local accepted
// RUN: call_field_box_local 3 4 5
int call_field_box_local(int a, int b, int k) {
  FieldBox box{a, b};
  return box.sum_with(k);
}

// EXPECT: call_field_box_ref approximate
// FRAME: call_field_box_ref no
int call_field_box_ref(const FieldBox& box, int k) {
  return box.sum_with(k);
}

struct NonExplodedConst {
  // EXPECT: NonExplodedConst::triple_arg accepted
  [[nodiscard]] int triple_arg(int k) const {
    (void)this;
    return k * 3;
  }
};

// EXPECT: call_non_exploded_const_ref accepted
int call_non_exploded_const_ref(const NonExplodedConst& s, int k) {
  return s.triple_arg(k);
}

// EXPECT: wrap_non_exploded_const_ref accepted
// RUN: wrap_non_exploded_const_ref 4
// RUN: wrap_non_exploded_const_ref -6
int wrap_non_exploded_const_ref(int k) {
  NonExplodedConst s;
  return call_non_exploded_const_ref(s, k);
}

// Constant-initialized `constexpr double` emits the evaluated binary64 (`if consteval` true);
// non-representable constant-initialized locals fail closed as approximate.
// EXPECT: consteval_double accepted
constexpr double consteval_double() {
  if consteval {
    return 7.0;
  }
  return 9.0;
}

// EXPECT: constexpr_double_if_consteval accepted
// RUN: constexpr_double_if_consteval 1
// RUN: constexpr_double_if_consteval -3
int constexpr_double_if_consteval(int x) {
  constexpr double d = consteval_double();
  return static_cast<int>(d + static_cast<double>(x));
}

// EXPECT: consteval_float32 approximate
constexpr float consteval_float32() {
  if consteval {
    return 7.0f;
  }
  return 9.0f;
}

// EXPECT: constexpr_float32_approx approximate
// FRAME: constexpr_float32_approx no
int constexpr_float32_approx(int x) {
  constexpr float f = consteval_float32();
  return static_cast<int>(f) + x;
}

// EXPECT: consteval_pair approximate
constexpr FlatPair consteval_pair() {
  if consteval {
    return {7, 1};
  }
  return {9, 2};
}

// EXPECT: constexpr_struct_approx approximate
// FRAME: constexpr_struct_approx no
int constexpr_struct_approx(int x) {
  constexpr FlatPair p = consteval_pair();
  return p.a + x;
}

// Typed operand conversions at call arguments and assignments (dereferenced refs, width changes, bool).
// EXPECT: combine_typed_args accepted
int combine_typed_args(unsigned char a, long long b, bool flag) {
  return static_cast<int>(a) + static_cast<int>(b) + (flag ? 10 : 0);
}

// EXPECT: call_typed_conversions accepted
// RUN: call_typed_conversions 300
// RUN: call_typed_conversions -5
// RUN: call_typed_conversions 0
int call_typed_conversions(int x) {
  const int& ref = x;
  const unsigned char narrow = static_cast<unsigned char>(ref);
  const long long wide = static_cast<long long>(ref) * 2;
  const bool nonzero = ref != 0;
  return combine_typed_args(narrow, wide, nonzero);
}

// A [[tbc::shared]] class destructor still takes unique `this` for `__tbc_dtor_fields`.
struct [[clang::annotate("tbc::shared")]] SharedDtor {
  int state = 0;

  // EXPECT: SharedDtor::~SharedDtor approximate
  ~SharedDtor() {
    (void)state;
  }
};

// Overloaded assignment operators sequence RHS before LHS (C++17 [expr.ass]).
struct AssignOrder {
  // EXPECT: AssignOrder::operator= accepted
  int operator=(int rhs) const {
    (void)this;
    return rhs;
  }
};

enum class AssignTag : int {
};

// EXPECT: operator+= accepted
int operator+=(AssignTag lhs, int rhs) {
  return static_cast<int>(lhs) * 10 + rhs;
}

// A precise receiver is a place without side effects, so only the RHS's are observable.
// EXPECT: overloaded_assign_rhs_first accepted
// RUN: overloaded_assign_rhs_first 4
// RUN: overloaded_assign_rhs_first -2
int overloaded_assign_rhs_first(int x) {
  AssignOrder a;
  const int r = (a = (x = x + 3, x));
  return x * 100 + r;
}

// LHS first would return 1191 for 4; RHS first returns 1547.
// EXPECT: overloaded_compound_assign_rhs_first accepted
// RUN: overloaded_compound_assign_rhs_first 4
// RUN: overloaded_compound_assign_rhs_first -2
int overloaded_compound_assign_rhs_first(int x) {
  const int r = (static_cast<AssignTag>(x = x * 2) += (x = x + 3, x));
  return x * 100 + r;
}

// Static const locals with non-trivial destructors register __cxa_atexit and must not be framed.
struct StaticConstDtor {
  int v = 1;

  // EXPECT: StaticConstDtor::StaticConstDtor approximate
  constexpr StaticConstDtor() = default;

  // EXPECT: StaticConstDtor::~StaticConstDtor approximate
  ~StaticConstDtor() {
    (void)v;
  }
};

// EXPECT: static_const_dtor_approx approximate
// FRAME: static_const_dtor_approx no
int static_const_dtor_approx(int x) {
  static const StaticConstDtor guard;
  (void)guard;
  return x + 1;
}
