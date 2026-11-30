# Rust parity

This document fixes what `tbc` guarantees about the C++ it accepts, the same
guarantees safe Rust gives, and how each one is enforced and proven. It is the
specification the parity suite (`tests/spec/rust_parity.cpp`), the Lean model
(`formal/`) and the checks implement. [`rust-borrow-checker.md`](rust-borrow-checker.md)
catalogs Rust's rules; this document says which of them telar adopts and how.

## The guarantee

Safe Rust promises that code without `unsafe` has no undefined behavior,
provided the `unsafe` code it relies on is correct. telar makes the same promise
for its *safe C++*: every source in the scope of the `safety` check, outside
`[[tbc::unsafe("...")]]`.

The end state is a theorem in Lean, with no `sorry`:

> For every tbc-core program `P`, if the verified checker accepts `P` with its
> certificate, no execution of `P` under tbc-core's semantics reaches a state of
> undefined behavior, assuming only the listed axioms.

What it buys for the C++ program depends on what is trusted: that the lowering
gives the C++ function the semantics of its tbc-core form, and that LLVM honors
the attributes it is given. With those, the theorem gives memory safety and,
once tbc-core has threads, data-race freedom, and it justifies the optimization
attributes emitted for certified functions.

```
safe C++ ──Clang──▶ AST ──lowering (tbc)──▶ tbc-core ──checker (Lean → C)──▶ accepted + certificate
                                                                   │
                                      soundness theorem (Lean) ◀───┘
```

What is trusted, and therefore not proven: Clang's front end and LLVM's code
generation (as rustc trusts LLVM), the lowering from Clang's AST to tbc-core,
Lean's kernel and compiler, and the axioms about Qt, the operating system and
the C++ runtime. The heuristics of `lifetime_analysis.cpp` and the other
analyses are not trusted: they produce diagnostics and the certificate, and the
checker validates the certificate.

### What is guaranteed

| ID | Guarantee | Rust counterpart | Enforced by |
| --- | --- | --- | --- |
| G1 | Temporal: no access to storage that is dead, freed, or moved from | dangling references, use after free | loans and regions; `delete`/`free` are unsafe |
| G2 | Spatial: every access is in bounds or traps | bounds-checked indexing | `ds` and libc++'s hardened mode check in every build; a proof of a bound only removes a check. The hardened checks reach `ds`'s own `std::span`s, which cost a text-keyed `Map` lookup that misses about 40% in `ds-bench` and leave `history-store-bench` unchanged |
| G3 | Aliasing: an exclusive loan is not aliased, and shared storage is immutable except inside `[[tbc::shared]]` | `&mut T` is unique, `&T` is frozen outside `UnsafeCell` | exclusivity checks, Tree Borrows in the semantics |
| G4 | Validity: every value read is valid for its type: initialized, a `bool` that is 0 or 1, an enumeration's value within its range, a reference that is not null | invalid values | definite initialization, nullability, unsafe casts |
| G5 | No data races | `Send` and `Sync` | auto traits over field types, the thread boundary |
| G6 | Arithmetic is defined: it wraps, saturates or traps | wrapping in release, saturating `as`, panics on division by zero | compiler flags, `tbc-division-overflow` |
| G7 | No other undefined behavior of C++ | — | the safe subset and compiler flags |

An enumeration's value need not be one its enumerators name: a scoped
enumeration takes every value of its underlying type, so a `switch` over it
without a `default` can reach the end of a function. The build traps there.

### What is not guaranteed

As in Rust: leaks, deadlocks, traps and panics, logic errors, and incorrect
`unsafe` code. A trap is defined behavior: the process stops.

Rust also guarantees that a stack overflow hits a guard page rather than other
memory, with stack probes for large frames. On Linux the build adds
`-fstack-clash-protection`; on arm64 macOS clang ignores that flag, so a frame
larger than the guard page is a residual risk until `tbc` rejects such frames
in safe code.

## Decisions

| | Decision | Reason |
| --- | --- | --- |
| D1 | **Exceptions stay**, with Rust's `panic=unwind` meaning: every call may unwind, unwinding runs the destructors of live locals, and tbc-core models the unwind edge of every call. An exception never leaves a function that Qt, C or Objective-C calls (U12) | telar's production code throws in 2269 places and catches in 699; Rust's `catch_unwind` is safe, and unwind safety is a logic property, not a memory one. Forbidding exceptions would rewrite the program, not check it. Unwinding through a foreign frame is undefined in Rust too |
| D2 | **Moves relocate and leave the source moved**: a moved-from place may be assigned or destroyed, never read | C++ destroys moved-from objects; `ds` types keep a valid empty state after a move |
| D3 | **Signed arithmetic wraps** (`-fwrapv`); `ds` offers checked operations | Rust's release semantics |
| D4 | **Each template instantiation is checked** | Sufficient for the memory safety of the whole program; Rust checks generics once for modularity, not safety |
| D5 | **`unsafe` applies to a function definition, a compound statement, or a variable whose initializer needs it**, and states its reason | Rust's `unsafe` block and `unsafe fn`; C++ initializers of globals, fields and default arguments are outside any block |
| D6 | **A `QObject` is shared with interior mutability**, `&self`, not `&mut self` | Signals and QML bindings reenter an object while one of its methods runs |
| D7 | **Atomics are sequentially consistent first**, release/acquire second | The order RustBelt and RustBelt Relaxed followed |
| D8 | **Tree Borrows is part of the semantics from the start** | Adding the aliasing model later would redo the soundness proof |
| D9 | **The standard library is not modeled.** Safe code uses `telar::ds`; the standard types it does not replace yet are migrated, not modeled | The model of `std` is where the checks had holes; `ds` is the trusted core, as Rust's `core` and `alloc` are |

## The safe subset

Safe C++ is ordinary C++ minus the operations below. Each is allowed inside an
unsafe region and rejected outside it with `tbc-unsafe-operation`:

| ID | Operation | Why |
| --- | --- | --- |
| U1 | `new`, `delete`, placement `new`, `alloca` and variable-length arrays | ownership and storage the checker does not follow; `ds::Box` owns instead |
| U2 | `malloc`, `calloc`, `realloc`, `free`, `memcpy`, `memmove`, `memset` and the other C functions over raw memory | untyped writes and frees |
| U3 | `reinterpret_cast`, `const_cast`, a C-style or functional cast that performs either, a `static_cast` from `void*` or down a class hierarchy, `std::bit_cast` to a type with invalid values (`bool`, an enumeration, a pointer, a class holding one), and an integer converted to an enumeration without a fixed underlying type | type punning, invalid values, and mutation of shared storage |
| U4 | access to a member of a `union` | the active member is not tracked |
| U5 | pointer arithmetic: `+`, `-`, `++`, `--` and `[]` on a pointer | spatial safety comes from `ds` slices |
| U6 | dereference of a pointer the checker does not follow: `tbc::raw`, a pointer from an unsafe operation, or one into a container's storage (`data()`, `begin()`, `end()` outside a range-for) | Rust's raw pointer dereference |
| U7 | an explicit destructor call, `std::launder` | ends a lifetime the checker still sees live |
| U8 | `asm`, `setjmp`, `longjmp`, a C variadic function's definition or call, `[[assume]]`, `std::unreachable`, `__builtin_unreachable`, a reference to a packed field, a coroutine | control, memory or promises the checker does not see |
| U9 | a call to a function declared `[[tbc::unchecked("precondition")]]` | Rust's `unsafe fn`: the caller upholds the precondition |
| U10 | a call to a function with C language linkage, unless a project declaration gives it a contract | Rust's foreign functions are `unsafe`; a safe wrapper states the contract once |
| U11 | in a constructor, a read of a field before its initializer, a virtual call on the object, and `this` escaping before the body ends | the object is not whole yet |
| U12 | a function that Qt's meta-call, C or Objective-C calls and that is not `noexcept` | unwinding through a foreign frame is undefined |

A pointer the checker follows (a `T*` parameter, field or local that designates
borrowed storage, or a function pointer) is `Option<&T>`: dereferencing or
calling it needs a proof that it is not null (`tbc-nullable-dereference`). A
pointer parameter is not assumed non-null.

A global's dynamic initializer that reads another global of another unit, and a
thread that outlives `main`, depend on an order the language does not fix: a
safe global is `constinit`, or a function-local static.

Mutable globals that are not `Sync`, `mutable` fields and `const_cast` keep the
diagnostics they already have. A `thread_local` variable is not `'static`.

### Markers

- `[[tbc::unsafe("reason")]]` on a function definition, a compound statement or
  a variable: inside it, the unsafe operations are allowed. A function so marked
  is still safe to call; the marker says its body upholds the invariants itself.
- `[[tbc::unchecked("precondition")]]` on a function declaration: calling it is
  the unsafe operation U9.
- `[[tbc::send]]`, `[[tbc::sync]]`, `[[tbc::not_send]]`, `[[tbc::not_sync]]` on
  a class: declare its auto traits, as `unsafe impl Send` does. They are unsafe
  promises. On a class template a declared trait holds when every type argument
  has it, as `Vec<T>`'s does.
- `[[tbc::shares]]` on a class: it shares its type arguments between the threads
  that hold it, as `Arc<T>` does, so it is `Send` and `Sync` exactly when every
  type argument is both `Send` and `Sync`: a thread reads the value through a
  shared access, and the last owner may drop it on any thread. It owns as its
  arguments do, as a declared trait's class does. It is an unsafe promise, as
  `unsafe impl<T: Send + Sync> Send for Arc<T>` is; a negative trait declared
  beside it still wins. Every type argument is asked for both, the allocator of
  `ds::Arc<T, Memory>` too, where Rust asks `A: Send` for `Send` and `A: Sync`
  for `Sync`: stricter for an allocator that is only one of them, never looser.
- `[[tbc::spawns]]` on a parameter: the argument runs on another thread and may
  outlive the caller, so it must be `Send` and borrow only static storage, as
  `thread::spawn` requires `F: Send + 'static`. `[[tbc::sends]]` marks an argument
  that moves to another thread: it must be `Send`, and, until scoped threads are
  modeled, borrow nothing either. A constructor's parameters count as a
  function's do. `std::thread`'s and `std::jthread`'s constructors, `std::async`,
  `QtConcurrent::run`, `QThreadPool::start` and `tryStart`, and `QThread::create`
  spawn their arguments, but for the pool and the launch policy they are given.
  Inside an unsafe region a spawned argument may borrow, as Rust's unsafe
  `Builder::spawn_unchecked` lifts `'static`: the region's reason says why what it
  borrows outlives the task, as an owner that waits for it in its destructor. Any
  unsafe region lifts it for the spawns inside it, where Rust names
  `spawn_unchecked` at the call. The task must still be `Send`, and so must what it
  returns through a `std::future` or `QFuture`. Qt's implicitly shared value
  classes (`QString`, `QByteArray`, `QList`, `QImage`, ...) own their data through
  an atomic count and are `Send`, not `Sync`; `QVariant`, which may hold a type
  bound to its thread, is not among them, and a value made by `fromRawData` views
  data the rule takes it to own. The Qt calls are matched by their names without a
  Qt namespace; a build with `QT_NAMESPACE` is not recognized.
  `std::stop_token` and `std::stop_source` are `Send` and `Sync`.

### `Send` and `Sync`

They are inferred over the instantiated layout of a type:

- An arithmetic type and an enumeration are `Send` and `Sync`.
- `T&` and `T*` are `Send` when `T` is; `const T&` and `const T*` are `Send`
  when `T` is `Sync`. Both are `Sync` when `T` is.
- A class is `Send` (`Sync`) when every base and field is, and it declares no
  trait and holds no raw pointer field: a raw pointer makes it neither, as in Rust.
- A lambda's closure is a class whose fields are its captures.
- A class unsafe inside — one that declares a trait, an owner, a sharer, a shared
  type — has what it declares, as its type arguments do; an owner has both traits
  as its arguments do, as `Box<T>`; a sharer has both when its arguments are both
  `Send` and `Sync`, as `Arc<T>`; a shared type has neither. `ds::Function` holds its
  callable as bytes and declares neither, as `Box<dyn Fn>` has neither. Such a
  class borrows what its bases, its fields labeled with a lifetime and its fields
  other than raw pointers borrow, as a Rust type borrows through its lifetime
  parameters: a `ds::Vec` or `ds::Box` of a local arena is not `'static`. An
  unlabeled raw pointer is the class's promise, as `PhantomData` left out of a
  Rust type is.
- A function and a pointer to a member are `Send` and `Sync` and borrow nothing.
- A synchronization primitive is `Sync`, except an atomic of a pointer, which is
  as the pointer is. A `std::chrono` duration has its `Rep`'s traits and a time
  point its duration's, as each holds one count. Any other standard type, in
  `std` or a namespace nested in it, is neither, until migrated.

### Arithmetic

`-fwrapv` defines signed overflow as wrapping, and `-fno-strict-float-cast-overflow`
makes a float converted out of an integer's range saturate, NaN to zero, as
Rust's `as` does. The build traps a division by zero and a shift by the width or
more; Rust masks such a shift in release and panics in debug, and the build
takes the panic. A signed division or remainder of `MIN` by `-1` has no compiler
flag that traps it alone, so a signed `/` or `%` whose divisor is neither a
constant other than `-1` nor proven different from `-1` is
`tbc-division-overflow`. Rust accepts the division and panics; `tbc` asks for
the proof instead.

## The formal model

`formal/` is a Lean 4 project. It defines tbc-core, a MIR-like language:

- places: locals and the referents of reference locals;
- statements: assignment, `StorageLive`, `StorageDead`;
- terminators: goto, branch, return; a trap is the result of an operation;
- types: integers of any width and signedness, `&T` and `&mut T` to integers,
  to which the lowering maps enumerations with a fixed underlying type;
- calls of other functions with integers, `&` and `&mut` arguments.

A call is opaque: the semantics takes what each call of a run returns and
writes as a parameter, `Calls`, which may differ from call to call as a callee
with state does, and the theorem holds for every one. A `&` argument is a read
through the reference, and a `&mut` one a write of a value the callee chooses,
the strongest access it may make. The checker gives a callee what a certified
callee assumes of its parameters: every referent holds a value, and no referent
is passed twice when one of the times is `&mut`. A caller is then sound
whatever its callees do, provided that they reach no undefined behavior
themselves and touch the caller's memory only through what they are given; a
virtual call on `this`, whose override could touch fields it is not given, is
not lowered. Each function is proven on its own: that a caller and its callees
compose into a run without undefined behavior is not proven.

The lowering maps more of C++ onto this:

- a parameter `int&` or `const int&` is its referent's value passed in and
  borrowed `&mut` or `&` on entry, as Rust's `&mut i32` argument with its
  protector: valid, and touched by no one else until the call returns;
- a method reaches its object through the integer fields, nested or not, its
  body and the methods it calls on `this` name: each is a referent passed in and borrowed on
  entry, `&` in a const method and `&mut` otherwise, as `&self` and `&mut self`
  are, each field its own location as Tree Borrows keeps them; any other use of
  `this` leaves the method out;
- a call copies its values into temporaries first and passes its references
  after, as C++ computes every argument before the call begins and binding a
  reference accesses nothing;
- a method that names a field of a union, a reference or pointer field, a
  `mutable` field, or a field and one of its own fields, is left out;
- a call that never returns ends its path;
- an object of a record of plain data (integers, enumerations, floating values
  and records of them, with no pointer, reference, virtual function, standard
  type, or annotation that it manages what it holds) is storage tbc-core holds
  without seeing into it, a zero-bit integer: its constructor's call gives it its
  value, a trivial default constructor none, and its methods and operators are
  calls it is given to, `&` when const and `&mut` otherwise. Its destructor
  touches only its own bytes, so tbc-core omits it, and its storage's `dead`
  keeps every reference to it dead; a call of a destructor is not lowered. Any
  other class may borrow, as a view, a closure or a lock does, and is left out;
- a defaulted function, whose body the compiler writes, is left out.

Records and fields of other types, reborrows through a reference, the unwind
edges of calls, the `ds` primitives and threads are the next steps of the
language, each with its proof.

Its semantics is executable: one allocation per local, holding a value or
nothing, Tree Borrows tags and permissions on every pointer, and an explicit
state of undefined behavior.

The checker is a forward analysis whose result `Func.verify` validates, so the
states it validates may come from anywhere: the Lean analysis or `tbc` itself as
a certificate. `Func.check_sound` proves that a function the checker accepts
never reaches undefined behavior when it runs on its arguments. `Func.frame`
proves that one whose body makes no call touches no allocation but its own,
which justifies LLVM's `memory(argmem: readwrite)` on it, and
`Func.frame_nofree` that it ends the lifetime of none it did not make, which
justifies `nofree` (phase 7).

## Phases

| Phase | Content | Exit criterion |
| --- | --- | --- |
| 0 | Compiler flags, `ds` and libc++ checks in every build, the parity suite, this document | the arithmetic and language cases trap or are defined; the suite runs in CI |
| 1 | tbc-core in Lean, its executable semantics with Tree Borrows, the lowering from Clang | lowered fixtures run in the Lean interpreter with the results of the native binary |
| 2 | The safe subset, the markers, the `ds` primitives, closure loans, indirect calls, `Send`/`Sync` | every parity case rejected in safe code, accepted inside `unsafe` |
| 3 | The type system and its soundness for sequential programs, with `ds` as axioms | `theorem check_sound` without `sorry`; `#print axioms` lists only Lean's |
| 4 | The verified checker in the build | the build fails when the checker rejects a certificate |
| 5 | `ds` proven against its specification | the axioms are Qt, the operating system and libc |
| 6 | Concurrency: `Send`/`Sync` in the type system, atomics, `Mutex`, `Arc`, spawn | the data-race freedom theorem |
| 7 | Optimizations justified by Tree Borrows and emitted for certified functions | each attribute's transformation proven; benchmarks before and after |
| 8 | All of telar in the safe scope | the unsafe regions are a finite, audited list |

## Status

What each phase has, measured on the tree that introduced it:

| Phase | Done | Not done yet |
| --- | --- | --- |
| 0 | The flags of G6 and G7, `TELAR_CHECK` in `ds` and `ByteQueue`, libc++'s hardened mode, the safety attributes, this document | a test that each trap fires under `NDEBUG` |
| 1 | tbc-core, its executable semantics, the lowering (`tbc-lint --emit-core`), the differential test against the native build, which runs calls too | records and fields of other types than integers, the `ds` primitives in tbc-core |
| 2 | The `safety` check: U1 to U5, U7, U9, U10 (a C function is safe when the project defines it), U8 but packed fields, U11's uninitialized fields, U12 for C linkage; globals', fields' and default arguments' initializers and Objective-C methods; nullable pointer parameters, fields and call results; `Send`/`Sync`/`'static` at thread boundaries, conditional on type arguments; closure loans; indirect-call effects; all 144 parity cases and the 476 earlier ones pass | U6; U8's packed fields; U11's virtual calls and escaping `this`; U12 for Qt's meta-call and Objective-C; calls into `std`, which reach raw memory (`std::next`, `std::copy_n`, `std::span(p, n)`, `std::unique_ptr(&x)`) and need an allowlist; a sent value may not borrow, since scoped threads are not modeled; thread boundaries are `std::thread`'s and `std::jthread`'s constructors, `std::async`, `QtConcurrent::run`, `QThreadPool::start`, `QThread::create` and the parameters marked `spawns` or `sends`, so a boundary reached through a function pointer or a wrapper (`emplace_back` into a vector of threads, `make_unique<std::thread>`, an inherited constructor) is missed, as is a queued `invokeMethod`; a standard type such as `std::string`, in `std` or a namespace nested in it, is not `Send` until migrated, but for `std::chrono`'s durations and time points, so it cannot be a thread's argument; `ds` containers are not `'static` even over a static arena; the traits of a class nested in a class template do not follow the outer template's arguments; a closure's loans are followed only while it is a local initialized from the lambda, not once copied into a `Function`, assigned, wrapped or captured through an alias; nullability facts of fields are keyed by the field, not the object; a whole use of a partially initialized object is seen in the function, not through a capture, a base, an array, a nested aggregate or a user `operator=`; declarations in headers are checked only where a function uses them; Objective-C methods get only the syntactic rules; closure loans, nullability and field initialization run only under `safety` |
| 3 | `Func.check_sound`: a function the checker accepts reaches no undefined behavior, whatever its callees return and write, on Lean's three standard axioms only | protectors, reborrows and the tree of Tree Borrows; unwinding |
| 4 | The test `tbc.certify`, which a tree registers where Lean is installed, `just certify` and a step of CI's macOS Release job check every lowered function of the lifetime scope with the proven checker and fail on a rejection: 787 certified, 0 rejected, 13708 outside tbc-core. It found two functions that divided by a variable that could be -1, now divisions by constants | most of telar is still outside tbc-core: methods that use `this` other than through fields of plain data (4966), parameters (2969) and results (1901) that are neither integers nor records of plain data, constructors, destructors and lambdas (1771), defaulted functions (1181); the certificate is computed by the Lean analysis, not handed over by `tbc`; a certified function is not one the `safety` check accepts, as a call of a C function is opaque to tbc-core |
| 5 | The real C++ of `ds::Option<int>`, `ds::Box<int, SystemAllocator>` and parts of `ds::Vec<int, SystemAllocator>` and `ds::String<SystemAllocator>`, as Clang parses it, proven against that model (`formal/TbcHeap`). TbcHeap gives the core language `ds` lowers to a heap semantics: blocks of bytes as LLVM's memory (an integer's little-endian bytes, a pointer's eight with its provenance, read back whole; type punning reads the bytes), pointers with a tag, storage that `live` and `dead` begin and end, `kill` for a pseudo-destructor, traps, unwinding to a block's landing pad, and a call rule that proves a caller from its callees' triples. `tbc-lint --emit-heap` lowers, with the flags the build compiles it with, the instantiations `lib/tbc/tests/fixtures/heap/ds_int.cpp` makes and every function they call, libc++'s `std::construct_at`, `std::destroy_at`, `std::__destroy_at`, `std::exchange` and `std::__exchange` included, and, from their own unit `lib/base/memory/allocators/allocators.cpp`, `SystemAllocator::allocate` and `deallocate`, whose `malloc`, `free` and `posix_memalign` are TbcHeap's externals; the program is the fixture's items with what the other unit defines of what they call (`TbcHeap.mergeItems`). Beyond M1's constructs the lowering translates local variables (an address taken only of one in the function's outer block), comparisons of integers and of pointers, `sizeof` and `alignof`, a conditional's value, a scalar temporary bound to a reference, ended with its full-expression, a static method called through an object or a pointer, which is read, `throw T{}` of a default constructor that does not throw, `try`/`catch (...)` and `throw;` in its handler as a landing pad and `resume`, a record result constructed by its constructor at the caller's pointer, and constructors (their member initializers) and destructors (their body, the fields' destruction trivial) under their complete-object names; it now loads the pointer a reference field holds, where it read the field's own storage before, and it rejects, with the reason, any statement attribute but `[[likely]]`, `[[unlikely]]` and tbc's (as `[[assume]]`, which Clang emits as `llvm.assume`), a static call through an object whose evaluation has effects, an explicit object parameter, a function that does not return or that spells `nonnull`, `returns_nonnull`, `assume_aligned`, `const`, `pure` or a `restrict` parameter, and `_BitInt`, and it evaluates a `std::nullptr_t` a call computes. For `Vec` it also lowers the members of a class the fixture instantiates explicitly; `+`, `-`, `*`, `/` and `%` on integers, wrapping where the build defines signed overflow (`-fwrapv`) and dividing only by a nonzero constant; a pointer plus an integer, `[]` on a pointer, `++` and `--`; a `const` variable Clang folds to its value (`tryEmitAsConstant`); the named return value Clang constructs in the result (NRVO); a trivially copyable record returned in registers, through a result slot; `memcpy`, a TbcHeap external; anonymous unions of scalars in a constructor; and `static_assert`, skipped. Since the review it rejects, with the reason, a `restrict` method and the `malloc` and `noescape` attributes, a function-`try`-block on a constructor or destructor, a constructor or destructor of a polymorphic class, a block-scope `extern` and the `cleanup` attribute, a temporary in a `try` block, pointer arithmetic on a variable-length array, a discarded call whose result is a record, every function of a unit compiled without `-fno-strict-aliasing`, and a `throw` of a class whose constructor or destructor is not trivial, unless a system header declares the class and the unit does not define them (so `Option::unwrap` is no longer lowered: `std::bad_optional_access`'s defaulted constructor, which sets the vtable pointer, is not trivial); it evaluates an assignment's right side first when its left side has effects (`bump(p) = *p`), as C++17 sequences it; it no longer counts a variable of a `try` block as framed; a `return` no longer leaves its temporaries to end in the block after it, as the frame's end ends them; and `TbcHeap.mergeItems` fails when two units give one name different bodies. `tbc-verify print-lean` prints the result as `formal/TbcHeap/Lowered/DsInt.lean`, and the test `tbc.heap`, which builds the fixture and the proofs first, and a step of the macOS Release job of CI, fail when the lowering of the current code is not those terms (`tbc-verify match`). Over them, on Lean's three axioms (`formal/TbcHeap/OptionInt.lean`): `get` returns `this` exactly when `Opt.get` gives a value, which a load through it reads, traps exactly when `Opt.get` traps, and only reads; `reset` leaves its object modeled by what `Opt.reset` gives; `emplace<int>(int&&)`, proven from `reset`'s and `std::construct_at`'s triples, returns `this`, its object modeled by what `Opt.emplace` gives, holding the argument's value; `reset` and `emplace` change only the object's 8 bytes, up to permissions, and end with their locals dead; none throws, and only `get` traps. Over them too (`formal/TbcHeap/BoxInt.lean`), each composed through `call_rule` from its callees' triples: `SystemAllocator::allocate`, for an alignment no larger than `max_align_t`'s, returns what `malloc` gives, a fresh heap block or null, changing nothing else; `deallocate` frees through `free`; `allocateBytes` returns a fresh block or throws `std::bad_alloc` with nothing allocated; `makeBox<int>` on `malloc`'s success gives a `Box` modeled by `BoxM.make`, its value in a fresh heap block of 4 bytes holding the argument, the only block from the call's on alive, and on `malloc`'s null unwinds `std::bad_alloc` with every block as it was and none allocated, so nothing leaks (new specification: `BoxM.make` cannot fail), its `catch (...)` never entered as `construct_at<int>` never throws; `get` returns the value's block exactly when `BoxM.get` gives a value, traps exactly when it traps, and only reads; `drop`, the destructor and `reset` leave the `Box` modeled by what `BoxM.drop` gives, null, its allocator as it was, the value's block ended by `std::destroy_at` and freed, and nothing else below the call changed but the object's 16 bytes; move assignment from itself changes nothing, and from another `Box` apart from it leaves `this` modeled by what `BoxM.moveFrom` gives, holding the other's value, the other null and `this`'s old value freed, and the term calls `exchange` before `drop` (`moveAssign_takes_first`). Over `Vec<int, SystemAllocator>` (`formal/TbcHeap/VecInt.lean`, `VecGrow.lean`, `VecPush.lean`), each composed through `call_rule` and instantiated over the lowered program (`index_program`, `atMut_program`, `dtor_program`, `pop_program`, `reserve_program`, `push_program`), the `Vec` held by `VecAt`: its allocator's pointer at `+0`; at `+8` null when the capacity is 0, else a heap block of `4 * cap` bytes apart from the `Vec`'s, reached only through its root, whose slot `i` reads, as an `int`, the value `TbcDs`'s storage holds there; `size_` at `+16` and `capacity_` at `+24`; and `4 * cap` at most `PTRDIFF_MAX`. `operator[] const` and `atMut` return a pointer to slot `i`, which a load reads as `l[i]`, exactly when `Vec.get` gives a value, trap exactly when it traps, and only read. The destructor, through `release`, `deallocate` and `SystemAllocator::deallocate`, frees the storage, if any, and changes nothing else below the call but the `Vec`'s 32 bytes. `pop` leaves the `Vec` modeled by what `Vec.pop` gives, holding the list without its last value, and its `Option<int>` result that value or none, from `OptionInt`'s triples of `emplace` and `reset`. `reserve(c)` leaves it modeled by `Vec.reserve c`: with room, unchanged; else its values copied by `relocate`'s `memcpy` into a fresh heap block of `4 * c` bytes, the only block alive from the call's on, the old one freed. It throws `std::bad_array_new_length` when `4 * c` passes `PTRDIFF_MAX`, which `allocate` checks as Rust's `RawVec` does, and `std::bad_alloc` on `malloc`'s null, either way with the `Vec` as it was and nothing allocated; with room it only loads, so its storage stays the block it was. `pop` keeps the storage block too. `push(x)`, through `emplace<int>`, leaves it modeled by `Vec.push`, holding the list with `x` appended and returning its slot: in place with room, else in a fresh block of `grownCapacity`'s count (twice the capacity, at least one more than the size and 16), `x` constructed past the old values, which `relocate` copies after it, the old block freed; on `malloc`'s null it unwinds `std::bad_alloc`, and when the grown count's bytes pass `PTRDIFF_MAX` `std::bad_array_new_length`, either way with the `Vec` as it was and nothing allocated. The two unwinds are new specification: `TbcDs`'s `push` and `reserve` cannot fail. To lower `grownCapacity`, `std::max` over an initializer list became two comparisons in `lib/base/ds/ds.cppm`: the lowering rejects the initializer list, and nested `std::max` binds `minimum_capacity` to a reference. For `String` (`formal/TbcHeap/StringSpec.lean` to `StringInt.lean`, 5175 TbcHeap declarations on the three axioms) the lowering also translates a trivially copyable record of scalars passed by value, as its scalars, which the callee stores into storage of its own; record locals of the outer block and record temporaries, constructed by a constructor, a call returning the record or an aggregate's braces, and ended with their full-expression; a call returning a record at the slot it passes first; a method's `[]` and `()` as a member call; a trivial assignment of a class as `memcpy`; `&`, `|` and `^` (TbcHeap's `bitop`); `&&` and `||`, short-circuited; `__builtin_expect` as its value; an integer constant expression the other forms do not translate as its value (`~flag`, a template's argument, `numeric_limits::max()`); an array's decay to its first element; `if (init; condition)`; reference variables; `p += n` of a pointer; `{v}` of a scalar; a default argument without effects; a field left to its trivial default construction; and `memmove`, a TbcHeap external. Over the program, each composed through `call_rule`: `String(memory)` leaves an empty inline `String` (`Str.empty`), writing only its 32 bytes; `size`, `capacity`, `empty`, `data` and `view` return what the model holds and only load, the tag read inline as `23 - size` and on the heap as the top byte of `capacity | heap_flag` through the union's other member; the destructor frees the storage, if on the heap; `reserve` keeps the text, only loading within the capacity, else in storage of `Str.reserve`'s rounded capacity, the old freed; `push(c)` gives `Str.push`'s string, in place inline or on the heap, else through `grownCapacity` and `reallocate` in new storage, the inline→heap transition, the old storage freed and the new the only block alive above the call; `std::bad_array_new_length` where the model traps and `std::bad_alloc` on `malloc`'s null unwind with the `String` as it was and nothing allocated (new specification); neither reaches undefined behavior (`push_not_ub`, `reserve_not_ub`). The leaves are proven too: `Array<char, 24>`'s `operator[]`, `atMut`, `view`, `viewMut` and `data`, libc++'s `span` constructors, `size` and `operator[]` (hardening FAST's checks as traps), `string_view`'s constructors, `size`, `data` and `empty`, `to_address` and `tbc::raw`. To lower `grownCapacity`, `std::max` became one comparison in `lib/base/ds/ds.cppm`, as `Vec`'s did. A hand-written Lean model of part of `ds` proven against lists, options and text (`formal/TbcDs`), over raw storage where an access past the capacity, reading or destroying an empty slot and constructing over a value are undefined. `Vec`: `push`, `pop`, `operator[]`, `insert` (grown storage, relocation, move assignment), `remove`, `truncate`, `reserve`, `resize`, `extend`, `shrinkToFit`, `retain`, `clone`, `operator==` and the destructor. `Option`: `reset`, `emplace`, `get`, `take` and both assignments. `Box`: `makeBox`, `drop`, `get`, move assignment, whose use-after-free on a list's own tail the review found and this fixed. `String`: `push`, `append`, `remove`, `replace` and `operator[]`, its bytes, its NUL and its inline tag; `replace` reads the text after it moves the bytes, so its theorem rests on `overlapsStorage`. `Map`: a lookup loads every group within the control bytes, the sentinel and its 7 copies included, and reads only constructed entries, whatever slots `match` reports among the full ones; it ends, as the triangular strides visit every group of a power of two (`tri_surj`), at a group with the empty slot one in eight keeps; it finds every key the map holds (`locate_finds`), as insertion into the first free slot of the key's probe under the key's byte (`add_inv`) and removal, which empties a slot only where every group holding it holds another empty slot (`erase_inv`), keep each key behind groups with no empty slot, from fresh storage on (`fresh_inv`) | for the heap proofs, trusted: that `tbc-lint --emit-heap` lowers the AST as Clang's code generation compiles it (`this` and references as pointers, fields at their layout offsets, `std::move` and `std::forward` as the reference they are given, the reserved placement new as a store with no null check, a pseudo-destructor as `kill`, which ends the object's lifetime where the generated code does nothing, a call that unwinds out of a noexcept function as `std::terminate`, taken to stop the program, though a terminate handler runs first; `throw T{}` as the exception unwinding by its type's name, where the runtime's allocation of the exception object, whose failure terminates, and the object itself are not modeled; a `catch (...)` handler's `__cxa_begin_catch` and `__cxa_end_catch`; a static method's object read and discarded, as Clang's `EmitIgnoredExpr` does; a constructor as a function returning nothing, where Apple's arm64 ABI returns `this`, which no caller reads; and a record returned at the caller's pointer, first, as the Itanium ABI passes it; a trivially copyable record Clang returns in registers as one returned through a result slot, which on an unwind keeps what the callee wrote where Clang's code leaves the caller's object untouched; the NRVO variable as the result object; arguments evaluated left to right, as Clang does for the Itanium ABI; pointer arithmetic as the `inbounds` `getelementptr` Clang emits, `-fwrapv` or not (only `-fwrapv-pointer` drops `inbounds`), whose result outside its object is poison where `Mem.offset` is undefined outside `[0, size]` of a live block, so every offset TbcHeap defines is one the GEP computes, as no block is larger than `PTRDIFF_MAX`; a `const` variable as the constant Clang folds it to; and a `throw`'s exception type taken to construct and destroy with no effect, which the lowering checks is trivial or, for a class a system header declares, trusts of the library's bodies the unit does not have, as `std::bad_alloc`'s); that Clang and LLVM compile the C++ as TbcHeap runs it; that TbcHeap models C++, with the gaps `formal/TbcHeap/Memory.lean` names: bytes, which model `-fno-strict-aliasing`, stricter than LLVM where a byte is uninitialized, a pointer's byte is read as an integer or an integer other than zero as a pointer, which the lowering requires as it requires `-fwrapv` for signed arithmetic; sub-object bounds, `const` objects, alignment, and the `nonnull` and `dereferenceable` Clang gives `this` and every reference, so that binding one to null is defined here (`T& bind(T* p) { return *p; }`); and libc: `malloc`, `free`, `posix_memalign`, `memcpy` and `memmove` as `Extern.run` gives them; that a record of scalars passed by value reaches the callee as its scalars, where Clang coerces it to integer registers (`[2 x i64]` for a `string_view` on arm64) and LLVM keeps a pointer's provenance through them; that a trivial assignment of a class is `llvm.memcpy` of its bytes, as Clang emits it. `Extern.run` also gives no allocation more than `PTRDIFF_MAX` bytes, as LLVM's LangRef makes an object larger than the largest signed integer of the index type undefined ("Allocated Objects") and no 64-bit address space for user code holds one; the pointer arithmetic rests on it, and `Vec` no longer does, as its `allocate` refuses such a count itself. Three attributes Clang gives on its own the theorems take as a hypothesis or weaken for: a record result's pointer is `sret noalias`, so `makeBox`'s precondition keeps the result apart from its argument (`MakePre`), and `dead_on_unwind`, so on an unwind its bytes are poison and `MakePost` says nothing of them, as no theorem's unwind says of a result's bytes; and a destructor's `this` is `dead_on_return`, so `Box`'s `DtorPost` says nothing of the object's bytes after the call (`formal/TbcHeap/Memory.lean`). Not covered: `emplace`'s argument in the object's own block (`Disjoint` is per block, so `s.o.emplace(std::move(s.x))`, an `Option` and an `int` of one struct, is defined C++ no theorem covers); `Option`'s other members, which the lowering rejects or no theorem states, and its other instantiations; `Box`'s default and move constructors, `hasValue`, `getMut`, `fromRaw`, `intoRaw`, `operator*` and `operator->`, lowered without theorems, `intoShared` and the copy members, which the lowering rejects, and `allocate`'s `posix_memalign` path for an alignment over `max_align_t`'s; a `Box` whose `this` is not the root of a block, as a reborrow, since the theorems keep only a root's permission across calls; frames beyond memory for move assignment, whose post states the two `Box`es, the freed block, freshness and no live block of its own; the order of `exchange` and `drop` matters for a `Box` of a type that holds a `Box`, which is not lowered, as for `Box<int>` the other cannot live in the 4-byte value `drop` frees; `Vec`'s other members: `size`, `capacity`, `empty`, `frontMut`, `back`, `data`, `dataMut`, `begin`, `end`, `memory`, `truncate`, `clear`, both `resize`, `remove`, `shrinkToFit`, `copy` and both constructors are lowered without theorems; `insert`, `extend`, the `std::span` constructor, `front`, `view` and `viewMut` are lowered without theorems, `clone` (a named return value whose destructor is not trivial) and move assignment (a `for`) the lowering rejects; `Vec`'s other instantiations; a `Vec` whose `this` is not the root of a block; `pop`'s result in the `Vec`'s block or its storage's, or not the root of a block, which `PopPre` excludes as the proofs keep objects apart by block (`Option<int>` is returned in registers, so no `sret noalias` excludes it); `emplace`'s argument in the `Vec`'s own block or storage, as `v.emplace(std::move(v[0]))`, which `EmplacePre` excludes (`push` takes its argument by value, so `v.push(v[0])` is covered); the `Vec`'s allocator, whose `SystemAllocator` is stateless, beyond its pointer staying as it was; `String`'s other members: the constructor from text, move assignment, `memory`, `viewMut`, the conversion to `string_view`, `clear`, `dataMut`, `operator[]`, `atMut`, `truncate`, `resizeForOverwrite`, `assign`, `insert`, `remove`, `setSize`, `moveBytes` and `storageMut` are lowered without theorems; `append` (`+=` of an integer, and `copyShort`'s `>>` and word copies through `std::ranges::copy`), `resize` (`memset`), `pop` (an `Option<char>` from a temporary), `shrinkToFit` and `replace` (a record variable of an inner block), `overlapsStorage` (`std::bit_cast`), `std::min` (a comparator value-initialized), `clone` and the move constructor (a record field initialized) the lowering rejects; a `String` whose `this` is not the root of a block reached only through it (`Own`); `reallocate`'s text in the `String`'s block or storage, which `TextFrom` excludes, as only `append` and `replace` pass one; the allocator beyond its pointer; `String`'s other instantiations; `Map` in TbcHeap, which needs a group's 8 control bytes loaded as one `u64` (the bytes give it), its loops (`for`, `while`, which the lowering rejects) and shifts. For the hand-written models: the correspondence with the C++ is by inspection; not modeled: `Vec`'s move constructor, move assignment and `back`, `Option`'s constructors and comparisons, `Box`'s raw hand-overs, `String`'s other operations, its union layout and the order in which it releases storage, `Map`'s growth, taken to rebuild by insertion into fresh storage, its iterator, and that one slot in eight stays empty, which `growthOf` keeps and a lookup's end after insertions needs; that `match` reports every full slot with the key's byte, and the removal test's bit operations, taken as `EraseEmpties`; the writes of insertion and removal carry no undefined behavior in the model, so only the invariants they keep are proven, and keys are not proven unique; `Group`'s bit operations; allocation and its failure, deallocation, exceptions, `size_t`, arguments that alias the object; a `String` text must lie within its bytes, not its NUL, slack or tag, nor begin before its storage and run into it; `String`'s growth doubles the capacity, so one past half the maximum throws although the result would fit; `Array`, `Function`, `ByteQueue`, `Cell` and the allocators are not modeled; the exit criterion, that the only axioms are Qt, the system and libc, is far: nothing composes these models with `Func.check_sound` |
| 6 | `Send`/`Sync`/`'static` checked by `tbc` at parameters marked `spawns` or `sends`, at `std::thread`'s and `std::jthread`'s constructors, and at `std::async`, `QtConcurrent::run`, `QThreadPool::start` and `QThread::create`; an unsafe region lifts `'static`, as `spawn_unchecked` does, not `Send`. The data-race freedom theorem, in Lean on the three standard axioms (`formal/TbcConc/Typed`, `raceFree`): types `int`, `atomic`, `cell`, `mutex`, `arc`, `rc` and `&` with `Send` and `Sync` computed as Rust's auto traits are; a language of threads with their own variables over a shared heap, with plain reads and writes through a path of components, atomic adds, `lock` and `unlock` of a mutex whose guard reaches what it guards, `arc` clones and drops on an atomic count, `rc` clones and drops on a plain one, `&`s taken through a shared path, `spawn` of a closure whose captures are moved, and `join`, run by an executable small-step semantics that interleaves a pool of threads; a type checker whose boundary rule is tbc's, that every capture is `Send`. A well-typed program reaches no state where two threads each have an enabled step making a plain access to one location, one a write, and in every state it reaches a thread whose next statement is neither a `lock` nor a `join` can run it (`enabled`), so the steps the theorem quantifies over are the ones that run; the proof is an invariant of ownership over every reachable state, preserved by each step: a plain location is held for writing by one variable, or by one thread's clones of an `rc` or `&`s of a `cell`, or read only, and a free mutex holds what it guards, a held one leaves it to its single guard. Decided by the kernel: an `rc` cloned to a child while the parent keeps one, an `arc (cell int)`, a `&` to a `cell` and an `arc (mutex (rc int))` sent to a child are each ill-typed, only at the spawn, and each has a reachable state with a race, given by a schedule (for the last, on the `rc`'s count); an `arc (mutex int)` sent to a child is well-typed, and mid-run its child's step is a plain write of 7 under the lock while the parent's `lock` waits. A child never joined, and a child that spawns, are covered. `formal/TbcConc/Race.lean` (`accepts_raceFree`), the earlier untyped partition, is kept. A class marked `shares`, as `ds::Arc`, is `Send` and `Sync` only when its arguments are both | a task that borrows its owner by a mutable reference, in an unsafe region, asks the owner only for `Send`, as `&mut T` is, though the owner goes on using it beside the task: that the members both use are synchronized is the class's `Sync` argument, which no check reads, and a class template not marked `shares` asks each argument for the trait asked of it, never `Sync` of an argument for its own `Send`, as `Mutex<T>` is `Sync` when `T` is `Send`; the link from tbc's C++ check to the model is trusted (that tbc infers the traits as the model computes them, and that `ds::Arc`, `std::mutex` and `std::atomic` behave as their counterparts), and the check is stricter, as a spawned task may not borrow at all where the model accepts a `&` into an `arc` or at a leaked value; a queued `invokeMethod`, a `QObject` moved to another thread and its signals are not checked; the model leaves out orderings other than sequential consistency (an atomic is never a race by definition), scoped threads and borrowing a thread's variables (a `&` points into an `arc`, an `rc` or a fresh value that `new` of a `&T` leaks, never at a thread's variables; memory is never freed, so no lifetimes, `'static`, `&mut` or borrow checker), records and tuples (each type has one component at most), the `Send` half of `arc T`'s rule (every `Sync` type of the grammar is `Send`, so that conjunct never rejects, and the contents are never dropped with the last `arc`, the case it guards in Rust), values flowing between statements (`read` returns no value, `join` returns nothing, no statement moves a value between variables), moving a value into or out of a mutex, cell, `arc` or `rc` once built, `get_mut` and `try_unwrap`, writes to a `cell` other than of an integer, branches and loops, and progress: a well-typed program may block forever on a `lock` or a `join`; threads are not in tbc-core |
| 7 | A lemma toward `noalias` on reference parameters (`formal/TbcCore/NoAlias.lean`, `Func.noalias`): when the prologue borrows a reference parameter's hidden referent and nothing else does, every pointer to the referent in every state of every run carries that borrow's tag. The frame theorem (`formal/TbcCore/Frame.lean`, `Func.frame`): a function the checker accepts whose body makes no call, run inside any larger memory and with any callees, runs as it does alone, embedded: every step leaves every allocation that is not its own (its locals, among them the hidden referents of its reference parameters and of the fields of `this` it names) as it was, value, permissions and liveness, and its course, its traps and its result depend neither on them nor on its callees. So a load of another allocation moves across the call (`Func.frame_load`) and a store to one commutes with it (`Func.frame_store`). `Func.frame_nofree`: if besides no `StorageDead` of its body names a parameter local (`Func.keepsParams`), every allocation alive on entry that the call does not make, the rest of the program's or a referent its arguments designate, is alive after any number of its steps, so a pointer dereferenceable before the call is dereferenceable after it; the audit gives a function the checker accepts that ends its parameter's storage, which the hypothesis leaves out. All on the three standard axioms, and all in the model: that every C++ access such a function makes is an access through the argument pointer the lowering maps to a hidden referent is the lowering's, and trusted. `tbc-verify frame` lists the functions that meet both theorems' hypotheses under an ID that no other item of any unit gives another text, whatever its verdict, so a name two programs of one tree define is left out, and `certify.cmake` writes them to `certify/frame.txt`. A tree configured with `TELAR_EMIT_CERTIFIED_ATTRIBUTES` (`just certified-build`: build, certify, build again) loads `tbc-plugin.so` a second time as an LLVM pass plugin, which gives them `memory(argmem: readwrite, inaccessiblemem: write)` and `nofree`. `inaccessiblemem: write` is part of the memory attribute because a function's memory attribute must cover the calls of its body, and the build's traps, `llvm.ubsantrap` on a division by zero or on falling off a function's end, are declared `memory(inaccessiblemem: write)` by LLVM; tbc-core's trap ends the run and leaves every allocation as it was, and no code of the program reaches inaccessible memory, so the effect costs a caller nothing. A definition keeps the attributes only while the plugin lowers it, in the same compilation, to the certified text. A listed definition its unit cannot vouch for is an error of that unit, which names the function and the reason: its code, as LLVM sees it, calls anything but the traps and lifetime markers, names a global or makes a volatile or atomic access; LLVM holds it interposable (`isInterposable`, as under `-fsemantic-interposition`; an ODR copy, which `mayBeDerefined` would also count, is another copy of the same source, checked where it is compiled); or the unit is compiled with an option under which LLVM adds code after the pass: `-finstrument-functions`, whose calls at `-O2` come after it, `-pg`, `-mfentry`, XRay, sanitizer coverage, profile or gcov counters, `-fjmc`, or a sanitizer that instruments accesses. The lowering no longer lets the known causes through: a weak definition's ID names its unit, as an internal function's does, so it is never listed; a method of a class with a virtual function or a virtual base, a record whose destructor is not trivial, and a volatile access are unsupported; a call of a `constexpr` function outside a constant expression is lowered as the call the code makes, not folded to its value. A unit that only declares a certified function, or holds an inline copy of it, references a hidden marker symbol keyed by the hash of that text, which only the unit that certified it defines, so a list older than the code, or a definition in another image (a shared library's marker does not vouch for an executable's own definition), fails the link instead of miscompiling; a unit the plugin's frontend consumer skips (C, `TBC_PLUGIN_DISABLE`) gets nothing (`tests/frame_attributes_test.py`, which links on macOS's linker and, with `ld.lld`, ELF objects for Linux). In the Release tree (495 units) 403 functions are certified and 237 listed (the 19 fewer than before this review are 17 methods of polymorphic classes and 2 functions that called `std::numeric_limits<...>::max()`, which the lowering used to fold); every one keeps the attributes, and 201 of them are reached from 235 other units. Benchmarks, Release with ThinLTO, `out/bench` against `out/release-certified`, measured before this review with a list that also gave `nosync`: 3 runs of each binary alternated, 1-minute load 3.7 to 5.1 with a desktop app busy on one core, `history-store-bench --check` p50 per workload between 0.96 and 1.09 of the reference (`populate` 20.4 s against 21.2 s), `warm` 0.13 to 0.73 s in both builds, and `ds-bench` between 0.79 and 1.24, the noise of this machine. No gain is measured, and none is there to measure: with the list of this review, the instructions of both benchmarks are the same in both builds, `ds-bench`'s but for addresses and `history-store-bench`'s but for addresses and immediates, the offsets of constant data the markers shift. In a unit compiled alone the attribute does what it promises: a load of a global after a call of a listed method is forwarded from the store before it | `noalias`: its lemma speaks of pointers, not accesses, and assumes the body never names the referent, which no check enforces, and the caller's half, that nothing else reaches the referent during the call, is the protector tbc-core does not model, so it is not emitted, though Clang could, as `__restrict` on a definition's reference parameter gives `noalias` and keeps the mangling; `nosync`: tbc-core has no threads, so the model has nothing to prove it from, and it is not emitted, though the check of the code is the rule by which LLVM infers it; `nounwind`, without which a store before a call stays, as the callee might unwind to a handler that reads it, and which a call-free tbc-core function, having no unwinding, would justify the same way; `willreturn`, which needs termination; a function that makes calls, whose frame is the model's assumption about its callees and would follow from the frames of callees certified in turn; the lowering is trusted for every access being one through an argument pointer; a definition outside the lifetime scope that shares a listed name with one of another program fails the link of the units that call it, and so does a certified function changed before `just certified-build`'s first build, which uses the old list; LLVM assumes, as it does for its own inference, that an exported definition of an ELF shared library is not interposed at load time unless `-fsemantic-interposition` says so; why no listed function changes the benchmarks' code, whether ThinLTO already sees through the calls or no hot path makes them, was not traced; the ELF case links objects for Linux with `ld.lld` and does not run them |
| 8 | The test `tbc.safety`, and a step of the macOS Release job of CI, keep the units of `docs/build/safety-scope.txt`, all 1302 of telar's lifetime scope, free of any report of the `safety` check, the headers they instantiate included. The raw operations of `ds`, the allocators, `ByteQueue`, `SensitiveText`, `BoundedText`, the wire codec's encoders and the window's animation lanes are in `[[tbc::unsafe("...")]]` regions, each with the invariant it rests on, as Rust's `std` does. A class a thread borrows declares `[[tbc::send]]` or `[[tbc::sync]]` only with a comment that says, member by member, how each access from another thread is synchronized, as `unsafe impl Sync` is argued; a private helper whose safety is its caller's, as `Vec::relocate`, and a call that takes a raw pointer back, as `Box::fromRaw`, `spanOver` and the C allocators' `release`, are `[[tbc::unchecked("...")]]`, so calling one is itself an unsafe operation. A unit migrated is added to the list | a `std::variant` that crosses threads, as `ExtendedActionDescription` and `ColorName::Value` in a client's generation, is declared `Send` for want of a `ds` variant (D9), so that each alternative is `Send` is a comment's argument that no check reads; the `LimitNotices` a generation keeps are taken to view literals, as `SystemError`'s `const char*` is; a Lua `Vm`, and the `ComponentConfiguration` that keeps its state, are `Send` because a state runs on one thread at a time, which the window's Lua host gives by queued calls that no check sees; a worker's service that its owner calls beside the worker, as the history's, and the proxy the control backend reaches through `ProxyControl`, are asked only for `Send`, so their `Sync` is a comment's argument that no check reads, and so is each `ObservationService`'s promise that its `stop` is safe beside a running `observe`; a standard view held by a class that crosses threads, as the `std::span` of arguments in `SuggestionOptions`, is declared `Send` and `Sync` for want of a `ds` view; the `const char*` that `SystemError` and `SocketError` keep is taken to be a literal, and a C string passed to an unchecked function is argued at each call, some 150 regions that a `CStr` type made from a literal or a terminated `ds::String` would replace; an `ObservationWorker`'s completion signal and the name resolver's notifications rest on the declaration order of their owners, which no check sees, as each is given in a member initializer, where a region cannot go; the list was measured on macOS, and the step runs there only; the regions are listed by the source, not by a report the build writes; a function marked whole also turns off the check that a constructor gives every field a value, so constructors mark their bodies |

The parity suite runs with the rest of the corpus. From `lib/tbc`, with the pinned toolchain:

```sh
python3 tests/spec_runner.py --compiler=../../.toolchain/llvm-*/bin/clang++ \
  --linter=out/release/tbc-lint --plugin=out/release/tbc-plugin.so \
  --sysroot="$(xcrun --show-sdk-path)" --mode=all --case 'parity.*'
```
