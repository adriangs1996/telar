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
never reaches undefined behavior when it runs on its arguments.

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
| 4 | The test `tbc.certify`, which a tree registers where Lean is installed, and `just certify` check every lowered function of the lifetime scope with the proven checker and fail on a rejection: 789 certified, 0 rejected, 13671 outside tbc-core. It found two functions that divided by a variable that could be -1, now divisions by constants | most of telar is still outside tbc-core: methods that use `this` other than through fields of plain data (4966), parameters (2969) and results (1901) that are neither integers nor records of plain data, constructors, destructors and lambdas (1771), defaulted functions (1181); the certificate is computed by the Lean analysis, not handed over by `tbc`; a certified function is not one the `safety` check accepts, as a call of a C function is opaque to tbc-core; the test runs where Lean is installed, which CI's telar jobs do not do yet |
| 5 | A hand-written Lean model of part of `ds` proven against lists, options and text (`formal/TbcDs`), over raw storage where an access past the capacity, reading or destroying an empty slot and constructing over a value are undefined. `Vec`: `push`, `pop`, `operator[]`, `insert` (grown storage, relocation, move assignment), `remove`, `truncate`, `reserve`, `resize`, `extend`, `shrinkToFit`, `retain`, `clone`, `operator==` and the destructor. `Option`: `reset`, `emplace`, `get`, `take` and both assignments. `Box`: `makeBox`, `drop`, `get`, move assignment, whose use-after-free on a list's own tail the review found and this fixed. `String`: `push`, `append`, `remove`, `replace` and `operator[]`, its bytes, its NUL and its inline tag; `replace` reads the text after it moves the bytes, so its theorem rests on `overlapsStorage`. `Map`: a lookup loads every group within the control bytes, the sentinel and its 7 copies included, and reads only constructed entries, whatever slots `match` reports among the full ones; it ends, as the triangular strides visit every group of a power of two (`tri_surj`), at a group with the empty slot one in eight keeps; it finds every key the map holds (`locate_finds`), as insertion into the first free slot of the key's probe under the key's byte (`add_inv`) and removal, which empties a slot only where every group holding it holds another empty slot (`erase_inv`), keep each key behind groups with no empty slot, from fresh storage on (`fresh_inv`) | the correspondence with the C++ is by inspection; not modeled: `Vec`'s move constructor, move assignment and `back`, `Option`'s constructors and comparisons, `Box`'s raw hand-overs, `String`'s other operations, its union layout and the order in which it releases storage, `Map`'s growth, taken to rebuild by insertion into fresh storage, its iterator, and that one slot in eight stays empty, which `growthOf` keeps and a lookup's end after insertions needs; that `match` reports every full slot with the key's byte, and the removal test's bit operations, taken as `EraseEmpties`; the writes of insertion and removal carry no undefined behavior in the model, so only the invariants they keep are proven, and keys are not proven unique; `Group`'s bit operations; allocation and its failure, deallocation, exceptions, `size_t`, arguments that alias the object; a `String` text must lie within its bytes, not its NUL, slack or tag, nor begin before its storage and run into it; `String`'s growth doubles the capacity, so one past half the maximum throws although the result would fit; `Array`, `Function`, `ByteQueue`, `Cell` and the allocators are not modeled; the exit criterion, that the only axioms are Qt, the system and libc, is far: nothing composes these models with `Func.check_sound` |
| 6 | `Send`/`Sync`/`'static` checked by `tbc` at parameters marked `spawns` or `sends`, at `std::thread`'s and `std::jthread`'s constructors, and at `std::async`, `QtConcurrent::run`, `QThreadPool::start` and `QThread::create`; an unsafe region lifts `'static`, as `spawn_unchecked` does, not `Send`. A Lean model of structured spawn and join as a partition of ownership (`formal/TbcConc/Race.lean`, `accepts_raceFree`): each child takes moved locations, may read shared ones no one writes while they run, and accesses atomics; a program the checker accepts has no two concurrent conflicting accesses to a plain location. `Rc`'s shared count is a race it rejects, `Arc`'s atomic count one it accepts. A class marked `shares`, as `ds::Arc`, is `Send` and `Sync` only when its arguments are both | a task that borrows its owner by a mutable reference, in an unsafe region, asks the owner only for `Send`, as `&mut T` is, though the owner goes on using it beside the task: that the members both use are synchronized is the class's `Sync` argument, which no check reads, and a class template not marked `shares` asks each argument for the trait asked of it, never `Sync` of an argument for its own `Send`, as `Mutex<T>` is `Sync` when `T` is `Send`; the theorem has no types, `Send` or `Sync` in it, and no executions: it is close to the definition of a race; the link from tbc's C++ check to the model is trusted, and the check is stricter, as a spawned task may not borrow at all; a queued `invokeMethod`, a `QObject` moved to another thread and its signals are not checked; detached threads, nested spawns, mutexes, orderings other than sequential consistency and interior mutability are not modeled; threads are not in tbc-core |
| 7 | A lemma toward `noalias` on reference parameters (`formal/TbcCore/NoAlias.lean`, `Func.noalias`): when the prologue borrows a reference parameter's hidden referent and nothing else does, every pointer to the referent in every state of every run carries that borrow's tag | it speaks of pointers, not accesses, and assumes the body never names the referent, which no check enforces; the caller's half, that nothing else reaches the referent during the call, is the protector tbc-core does not model; so nothing is emitted, though Clang could, as `__restrict` on a definition's reference parameter gives `noalias` and keeps the mangling; no benchmarks |
| 8 | The test `tbc.safety`, and a step of the macOS Release job of CI, keep the units of `docs/build/safety-scope.txt`, all 1302 of telar's lifetime scope, free of any report of the `safety` check, the headers they instantiate included. The raw operations of `ds`, the allocators, `ByteQueue`, `SensitiveText`, `BoundedText`, the wire codec's encoders and the window's animation lanes are in `[[tbc::unsafe("...")]]` regions, each with the invariant it rests on, as Rust's `std` does. A class a thread borrows declares `[[tbc::send]]` or `[[tbc::sync]]` only with a comment that says, member by member, how each access from another thread is synchronized, as `unsafe impl Sync` is argued; a private helper whose safety is its caller's, as `Vec::relocate`, and a call that takes a raw pointer back, as `Box::fromRaw`, `spanOver` and the C allocators' `release`, are `[[tbc::unchecked("...")]]`, so calling one is itself an unsafe operation. A unit migrated is added to the list | a `std::variant` that crosses threads, as `ExtendedActionDescription` and `ColorName::Value` in a client's generation, is declared `Send` for want of a `ds` variant (D9), so that each alternative is `Send` is a comment's argument that no check reads; the `LimitNotices` a generation keeps are taken to view literals, as `SystemError`'s `const char*` is; a Lua `Vm`, and the `ComponentConfiguration` that keeps its state, are `Send` because a state runs on one thread at a time, which the window's Lua host gives by queued calls that no check sees; a worker's service that its owner calls beside the worker, as the history's, and the proxy the control backend reaches through `ProxyControl`, are asked only for `Send`, so their `Sync` is a comment's argument that no check reads, and so is each `ObservationService`'s promise that its `stop` is safe beside a running `observe`; a standard view held by a class that crosses threads, as the `std::span` of arguments in `SuggestionOptions`, is declared `Send` and `Sync` for want of a `ds` view; the `const char*` that `SystemError` and `SocketError` keep is taken to be a literal, and a C string passed to an unchecked function is argued at each call, some 150 regions that a `CStr` type made from a literal or a terminated `ds::String` would replace; an `ObservationWorker`'s completion signal and the name resolver's notifications rest on the declaration order of their owners, which no check sees, as each is given in a member initializer, where a region cannot go; the list was measured on macOS, and the step runs there only; the regions are listed by the source, not by a report the build writes; a function marked whole also turns off the check that a constructor gives every field a value, so constructors mark their bodies |

The parity suite runs with the rest of the corpus. From `lib/tbc`, with the pinned toolchain:

```sh
python3 tests/spec_runner.py --compiler=../../.toolchain/llvm-*/bin/clang++ \
  --linter=out/release/tbc-lint --plugin=out/release/tbc-plugin.so \
  --sysroot="$(xcrun --show-sdk-path)" --mode=all --case 'parity.*'
```
