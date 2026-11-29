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
`[[tbc::unsafe]]`.

The end state is a theorem in Lean, with no `sorry`:

> For every tbc-core program `P`, if the verified checker accepts `P` with its
> certificate, no execution of `P` under tbc-core's semantics reaches a state of
> undefined behavior, assuming only the listed axioms.

Two corollaries follow: memory safety with data-race freedom, and the validity
of every optimization attribute emitted from the checker's result.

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
| G2 | Spatial: every access is in bounds or traps | bounds-checked indexing | `ds` checks in every build (`TELAR_CHECK`); `bounds` proves the redundant ones away |
| G3 | Aliasing: an exclusive loan is not aliased, and shared storage is immutable except inside `[[tbc::shared]]` | `&mut T` is unique, `&T` is frozen outside `UnsafeCell` | exclusivity checks, Tree Borrows in the semantics |
| G4 | Validity: every value read is valid for its type: initialized, a valid `bool` or enumerator, a reference that is not null | invalid values | definite initialization, nullability, unsafe casts |
| G5 | No data races | `Send` and `Sync` | auto traits over field types, the spawn contract |
| G6 | Arithmetic is defined: it wraps or traps | wrapping in release, panics on division by zero | `-fwrapv`, trapping sanitizers, `tbc-division-overflow` |
| G7 | No other undefined behavior of C++ | — | the safe subset and compiler flags |

### What is not guaranteed

As in Rust: leaks, deadlocks, traps and panics, logic errors, stack overflow,
and incorrect `unsafe` code. A trap is defined behavior: the process stops.

## Decisions

| | Decision | Reason |
| --- | --- | --- |
| D1 | **Exceptions stay**, with Rust's `panic=unwind` meaning: every call may unwind, unwinding runs the destructors of live locals, and tbc-core models the unwind edge of every call | telar's production code throws in 2269 places and catches in 699; Rust's `catch_unwind` is safe, and unwind safety is a logic property, not a memory one. Forbidding exceptions would rewrite the program, not check it |
| D2 | **Moves relocate and leave the source moved**: a moved-from place may be assigned or destroyed, never read | C++ destroys moved-from objects; `ds` types keep a valid empty state after a move |
| D3 | **Signed arithmetic wraps** (`-fwrapv`); `ds` offers checked operations | Rust's release semantics |
| D4 | **Each template instantiation is checked** | Sufficient for the memory safety of the whole program; Rust checks generics once for modularity, not safety |
| D5 | **`unsafe` applies to a function body or a compound statement** and states its reason | Rust's `unsafe` block and `unsafe fn` |
| D6 | **A `QObject` is shared with interior mutability**, `&self`, not `&mut self` | Signals and QML bindings reenter an object while one of its methods runs |
| D7 | **Atomics are sequentially consistent first**, release/acquire second | The order RustBelt and RustBelt Relaxed followed |
| D8 | **Tree Borrows is part of the semantics from the start** | Adding the aliasing model later would redo the soundness proof |
| D9 | **The standard library is not modeled.** Safe code uses `telar::ds`; the standard types it does not replace yet are migrated, not modeled | The model of `std` is where the checks had holes; `ds` is the trusted core, as Rust's `core` and `alloc` are |

## The safe subset

Safe C++ is ordinary C++ minus the operations below. Each is allowed inside an
unsafe region and rejected outside it with `tbc-unsafe-operation`:

| ID | Operation | Why |
| --- | --- | --- |
| U1 | `new`, `delete`, placement `new` | ownership the checker does not follow; `ds::Box` owns instead |
| U2 | `malloc`, `calloc`, `realloc`, `free`, `memcpy`, `memmove`, `memset` and the other C functions over raw memory | untyped writes and frees |
| U3 | `reinterpret_cast`, `const_cast`, and a C-style or functional cast that performs either | type punning and mutation of shared storage |
| U4 | access to a member of a `union` | the active member is not tracked |
| U5 | pointer arithmetic: `+`, `-`, `++`, `--` and `[]` on a pointer | spatial safety comes from `ds` slices |
| U6 | dereference of a pointer the checker does not follow (`tbc::raw`, a pointer from an unsafe operation) | Rust's raw pointer dereference |
| U7 | an explicit destructor call, `std::launder` | ends a lifetime the checker still sees live |
| U8 | `asm`, `setjmp`, `longjmp`, a C variadic function's definition | control or memory the checker does not see |
| U9 | a call to a function declared `[[tbc::unchecked("precondition")]]` | Rust's `unsafe fn`: the caller upholds the precondition |

A pointer the checker follows (`T*` parameter, field or local that designates
borrowed storage) is `Option<&T>`: dereferencing it needs a proof that it is not
null (`tbc-nullable-dereference`). A pointer parameter is not assumed non-null.

Mutable globals that are not `Sync`, `mutable` fields and `const_cast` keep the
diagnostics they already have.

### Markers

- `[[tbc::unsafe("reason")]]` on a function definition or a compound statement:
  inside it, the unsafe operations are allowed. A function so marked is still
  safe to call; the marker says its body upholds the invariants itself.
- `[[tbc::unchecked("precondition")]]` on a declaration: calling it is the
  unsafe operation U9.
- `[[tbc::send]]`, `[[tbc::sync]]`, `[[tbc::not_send]]`, `[[tbc::not_sync]]` on
  a class: override the inferred auto trait, as `unsafe impl Send` does. They
  are unsafe promises.
- `[[tbc::spawns]]` on a parameter: the argument runs on another thread, so it
  must be `Send` and own or borrow only static storage, as `thread::spawn`
  requires `F: Send + 'static`.

### `Send` and `Sync`

They are inferred over the instantiated layout of a type:

- A scalar, an enumeration and a function pointer are `Send` and `Sync`.
- `T&` and `T*` are `Send` when `T` is; `const T&` and `const T*` are `Send`
  when `T` is `Sync`. Both are `Sync` when `T` is.
- A class is `Send` (`Sync`) when every base and field is, unless it carries a
  marker. A `[[tbc::shared]]` class is not `Sync` unless it is also marked
  `[[tbc::sync]]`, as `Cell` is not and `Mutex` is.
- A lambda's closure is a class whose fields are its captures.
- A pointer field of a class that is unsafe inside (a `[[tbc::owner]]` or
  `[[tbc::shared]]` class) makes it neither `Send` nor `Sync` unless the class
  is marked, as a raw pointer does in Rust.

### Arithmetic

`-fwrapv` defines signed overflow as wrapping, and the build traps a division by
zero, a shift by the width or more, and a float converted out of an integer's
range. A signed division or remainder of `MIN` by `-1` has no compiler flag
that traps it alone, so a signed `/` or `%` whose divisor is neither a constant
other than `-1` nor proven different from `-1` is `tbc-division-overflow`.

## The formal model

`formal/` is a Lean 4 project. It defines tbc-core, a MIR-like language:

- places: locals, fields, dereferences and indices;
- statements: assignment, `StorageLive`, `StorageDead`, drop, call;
- terminators: goto, switch, return, trap, and the unwind edge of a call;
- types: scalars, `&'r T`, `&'r mut T`, aggregates, and the `ds` types as
  primitives with their own semantics;
- signatures with region parameters, outlives bounds and `Send`/`Sync`.

Its semantics is executable: a heap of allocations of bytes that may be
uninitialized, Tree Borrows tags on every pointer, and an explicit state of
undefined behavior. A data race is undefined behavior, so a theorem that no
execution reaches it implies data-race freedom.

The type system is declarative. Soundness is proven for it; the checker is an
algorithm that validates a certificate (the regions and the loans live at each
point) against the type system's constraints, and is proven to accept only
well-typed programs. The checker is compiled to C and runs in the build.

## Phases

| Phase | Content | Exit criterion |
| --- | --- | --- |
| 0 | Compiler flags, `ds` checks in every build, the parity suite, this document | the arithmetic and language cases trap or are defined; the suite runs in CI |
| 1 | tbc-core in Lean, its executable semantics with Tree Borrows, the lowering from Clang | lowered fixtures run in the Lean interpreter with the results of the native binary |
| 2 | The safe subset, the markers, the `ds` primitives, closure loans, indirect calls, `Send`/`Sync` | every parity case rejected in safe code, accepted inside `unsafe` |
| 3 | The type system and its soundness for sequential programs, with `ds` as axioms | `theorem soundness` without `sorry`; `#print axioms` lists only `ds` |
| 4 | The verified checker in the build | the build fails when the checker rejects a certificate |
| 5 | `ds` proven against its specification | the axioms are Qt, the operating system and libc |
| 6 | Concurrency: `Send`/`Sync` in the type system, atomics, `Mutex`, `Arc`, spawn | the data-race freedom theorem |
| 7 | Optimizations justified by Tree Borrows and emitted for certified functions | each attribute's transformation proven; benchmarks before and after |
| 8 | All of telar in the safe scope | the unsafe regions are a finite, audited list |

## Status

The parity suite records each guarantee's cases as `implemented` or `pending`;
`python3 tests/spec_runner.py --mode all --case 'parity.*'` lists what remains.
