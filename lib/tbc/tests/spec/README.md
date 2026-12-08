# Project-derived lifetime specifications

These are implemented regressions and pending implementation targets for `tbc`.
They are reduced, compile-only C++23 examples based on `src/runtime`,
`src/gui` and projects under `lib/`. The table below names the trees and headers as they were
when each fixture was written (`runtime-cpp` and `gui-cpp` are the former names of `src/runtime`
and `src/gui`, and most headers are modules today); a case's `// SOURCE:` line names the
current file. They do not include those projects or
require Qt, SQLite, FreeType, HarfBuzz, the protocol generators, or a running GUI.
The trusted stubs include proposed foreign-library contracts; these examples do
not independently validate those libraries' behavior.

Every negative example is intentionally valid C++ syntax. Never link or run these
fixtures: some contain dangling accesses, null risks, or uninitialized reads.
Other rejections express our proposed access policy rather than undefined
behavior in ordinary C++.

## Per-case contract

Each `CASE` / `END CASE` block contains:

| Field | Meaning |
| --- | --- |
| `CASE` | Stable, unique case identifier. |
| `PAIR` | A group containing both accepted and rejected examples of one obligation. A group may have more than two cases. |
| `SOURCE` | Existing project path and the symbol/pattern that motivated the reduction; the file must still name it. One the code no longer has reads `historical: <symbol>`, with the file it lived in or its successor. This is provenance, not a claim that the source has a bug. |
| `STATUS` | `implemented` is a required regression test; `pending` is an unimplemented acceptance criterion. |
| `CONTRACT` | The lifetime, ownership, effect, or access promise being tested. |
| `SCENARIO` | What happens, why it is accepted/rejected, and where the primary diagnostic belongs. |

A fixture whose first line is `// CHECKS: lifetime,bounds,safety` runs the linter with those
checks; any other runs its default checks, lifetime and bounds.

An inline `// expected-error [tbc-code]` requires exactly one error with that code
on that line. A block without markers requires **zero primary tbc diagnostics**.
Unexpected, missing, duplicated, or incorrectly located diagnostics fail strict
comparison. Notes are permitted but their wording and locations are not yet part
of the assertion. There is no message-substring match that can accidentally
accept a different rule's warning.

The corpus contains **641 cases in 293 groups**: 320 accepted and 321 rejected
examples. All 641 cases are implemented regressions (`0` pending). The original 58 cases are supplemented by 74 inference cases,
42 pointer and lambda cases, 51 standard-library cases, 22 third-party library
cases, 60 storage-place cases, 2 system-macro cases, 2 elided-contract cases,
4 retention-path cases, 3 static-result cases, 2 opaque-constructor cases, 18 elision, self-field and labeled-field cases, 2 deduced-result cases, 73 declaration cases, 10 cross-unit cases, 12 constness cases, 8 shorthand cases, 4 exclusive-aliasing cases (`aliasing.cpp`), 34 borrow-rule, move, drop-check, outlives, and soundness cases (`borrow_rules.cpp`), and 157 Rust parity cases (`rust_parity.cpp`).

## Verifier migration gate

In the standalone TBC build with tests and Lean enabled, build the `spec-verify`
target to compare all corpus cases without running the legacy borrow analysis.
Use `spec_runner.py --verify /path/to/tbc-verify --linter /path/to/tbc-lint`
with `--case PATTERN` to narrow the report (and `--sysroot` when needed).

An accepted case matches only if its emitted bodies are all precisely accepted.
A negative case also needs a precise rejection of the body enclosing each
expected diagnostic line. Skipped bodies, lossy lowering, and diagnostics with
no enclosing lowered body are reported separately from verdict disagreements.
Any gap makes the target fail. This is a function-verdict comparison, not a
check of diagnostic codes, a proof of the lowering, or a proof that callees
outside the case meet their contracts.

## Source inventory

| Fixture | Cases | Project evidence and intended distinction |
| --- | ---: | --- |
| `core.cpp` | 4 | Native references annotated with `tbc::view` and source-backed lexer tokens: direct and aliased returns. |
| `inference.cpp` | 74 | Native helper returns, aggregates, descriptor copies versus references, recursive calls, constructors, receiver/output writes declared by labels, default arguments, per-call substitution, explicit declaration contracts, modeled helper invalidation, and environment borrows that end at a call into the project. A cleared container drops its previous loans; a call result reads the receiver before that call overwrites it; receiver fields share a declared region with method results and retain arguments cumulatively. A constructor's fields hold nothing on entry, so a throwing path constructs nothing; base initializers and inheriting constructors write the base's fields; an object that borrows its own fields must be neither copyable nor movable, as Rust requires `Pin`; a function's address is static storage; a structured binding names part of its decomposed object. |
| `pointers.cpp` | 42 | `runtime-cpp` JSON nodes, agent manifests, hook settings, server options, TLS and flow streams, and HTTP/1 sinks, and `gui-cpp` session fixtures: reads and writes through pointers act on the pointee, a pointer parameter's pointee contents are a separate input, a by-value parameter is a local copy, and lambdas copy or reference their captures. Reading a reference field yields its referent's contents, wrappers holding references reach the buffer the innermost stream designates, an aggregate's reference member is bound to its initializer, and a callee's writes and reads through a pointer parameter reach the argument's pointee.  A member pointer selects a field inside its object. A C function's or function pointer's pointer borrows only arguments of its pointee type, otherwise it is an unchecked resource like a raw FFI pointer. Every read through a pointer needs a live pointee, wherever it appears. An operation through a pointer that borrows nothing, as a raw one, invalidates nothing. |
| `standard_library.cpp` | 51 | `runtime-cpp`, `gui-cpp`, and `lib/ebnf` uses of `std::optional`, smart pointers, iterators, algorithms, `std::exchange`, `std::get_if`, maps, `std::function`, converting wrappers, initializer-list range loops, moved owners, and container insertion. Views lend their referent, iterators their pointee, and owners their storage or a copy of their contents; a moved owner hands its object to the destination. Inserted pointers, views emplaced from pointers, and copied iterator ranges keep their dependencies; insertion positions are not stored. A range algorithm's iterator points into its range, not into the value it searches for. Releasing a unique owner makes borrows of its object unchecked, an optional owner hands over what it holds, and a range adaptor over a view views the adapted range. `std::make_unique`, `std::make_shared` and `std::allocate_shared` keep what their type's constructor keeps. A `std::reference_wrapper` designates the object it wraps, as a reference does, whether it is built from it, made by `std::ref` or `std::cref`, or emplaced into a container. |
| `system_library.cpp` | 22 | Qt uses in `gui-cpp` and the runtime's C codecs: a library type with a trivial destructor is a view; an owner holds borrows only through its type arguments; a library container lends its storage and copies its elements; compiled library code and non-container owners' pointers are outside the analysis; constant-evaluated results borrow what their expression borrows; a C struct's pointers are raw and keep no borrow, stored in a field or carried in its value. A non-const method of a library type lends it exclusively, as a project type's does: growth ends the views of a container's storage, and a copy-on-write detach ends those of the shared buffer. |
| `places.cpp` | 60 | `gui-cpp` session panes, launch arguments, and history queries, `runtime-cpp` plugin workers, JSON nodes, hook settings, HTTP/2 streams, workspace tabs, frame headers, observation results, and proxy slot callbacks: a borrow reaches a level and a path of fields inside its variable. Growth moves element slots and whatever an element owns inline, such as a short string, but not objects owned through pointers; clearing destroys every level. Mutating a nested node, an owned object, or one field directly leaves its siblings, its parent, and the pointers that designate it valid; a method or a callee known by its declaration borrows its whole input, as Rust's `&mut` does, and a returned reference may designate any part of its argument. An object's contents are held per field: assigning, clearing, or rebuilding one field replaces only what that field held. Assigning an object is not a use of what it held. Inside a lambda, `this` is the captured object, so a callback's field effects land in that object, not in the closure, and a closure keeps those fields for its caller. A call uses everything it receives, and a sequence container's structural operations do not read what its elements borrow. A branch on which alternative a variant holds empties it where no remaining alternative can borrow. The reference one evaluation of a call returns is one part, whose fields stay apart, as a Rust reborrow's do. A call through a reference or a pointer never ends that variable's own borrows, nor, through a function of one argument that returns a part a variable lends, that variable's; a call through a local pointer to that part does not reborrow the variable, so it ends the variable's own borrows too, which Rust would keep. An aggregate that keeps a mutable pointer to a place and a view of the same place holds two conflicting borrows. |
| `declarations.cpp` | 73 | `telar-base` limits, allocators and `makeOwned`, the runtime's callbacks, handlers and services, and config notices: a static field holds only static storage; a call through a `TBC_SHARED` type, or through a pointer or reference it returns, invalidates nothing; a `TBC_CONSTRUCTS` factory keeps what the constructor it forwards to keeps; an object keeps only its class template's own parameters, not a method's callback; a labeled reference kept in value fields keeps what the argument holds; a method called on `this` borrows every field; a field keeps a shared sibling only in a pinned object; a labeled output parameter lends to a result of its region; a parameter passed by value is the callee's own copy; a shared object stays valid whatever a call does to the inputs that keep it, or to an object that keeps it; a pinned shared field stays valid across calls that mutate its object, while an assignable one may be replaced (pending); a call through a receiver's own reference field, or through what its unique_ptr holds, invalidates other borrows of the object, not the receiver's; a static input takes only static storage, checked at the argument, and a static field supplies static results; what a reference to const designates is never invalidated through it; a pointer passed through `tbc::raw` carries no borrow; a constructor template keeps by its declaration; a self or static field declares no lifetime of its class; an abstract shared type is shared through a reference to it, and each type derived from it carries its own mark; a release through its virtual deallocate invalidates the released block, read before the releasing call, as a by-value argument of it, or in a later round, while a method that releases borrows its whole receiver, so a loop over the receiver's slots ends at the release; a place found through a borrow of a shared object that another object holds, past a field the shared type does not have, is storage it handed out, while growth there still ends the borrows of the object that owns it; a result in a class region that refers to a shared object is the region's one field referring to one, so mutating the input or an object that keeps that object leaves it and the input's other parts valid, whether the input is an argument or the receiver, while replacing a field still ends the views of the text it owns; a reference labeled `tbc::holds` lends what its referent holds and never the referent, as `&Pane<'a>` does. |
| `shorthands.cpp` | 8 | `tbc/view.hpp`'s shorthands: `ref_a`, `mut_a` and `val_a` carry the contracts of `view<const T&, lt::a>`, `view<T&, lt::a>` and `view<T, lt::a>`, regions stay independent across `ref_a` and `ref_b`, and `val_static` takes only static storage. |
| `system_macros.cpp` | 2 | GoogleTest assertions in `lib/ebnf/tests`: an expression spelled by a system macro cannot carry a project contract, while a project expression passed as a macro argument still can. |
| `ebnf.cpp` | 4 | `lib/ebnf/parser/parser.cppm`, `node`, `parse`, and `parseRule`: `string_view` text persists in recursively nested vectors of AST children. Moving/copying AST ownership does not deep-copy source text. |
| `runtime_buffers.cpp` | 8 | `memory/byte_queue.hpp`: growth can deallocate storage and compaction can change element identity. `memory/retained_stream.hpp::read` returns caller-destination storage, not receiver storage. Appended uninitialized bytes require writes before reads. |
| `runtime_sqlite.cpp` | 6 | `history/database.cpp`: `Statement::text` exposes `sqlite3_column_text`, `next` steps, `reset` resets, destruction finalizes, and text/blob bind uses `SQLITE_TRANSIENT`. `history/result_rows.hpp` copies text before retaining rows. |
| `runtime_ownership.cpp` | 9 | `memory/allocator.hpp`: `AllocationDeleter` retains an allocator pointer used during destruction; `Owned` is a custom-deleter unique pointer. `platform/request_queue.hpp::take` moves the value and resets the old optional slot. `ds/containers.hpp::Box`, marked TBC_OWNER, is read as the standard unique owner: its value outlives the vector of boxes growing, `reset` destroys it, and `intoRaw` hands it to an owner the analysis does not see. |
| `gui_fonts.cpp` | 7 | `fonts/face.hpp/.cpp`: a foreign font face retains its font bytes; `shape` resets the HarfBuzz buffer and exposes glyph arrays; `rasterize` reuses the FreeType glyph slot. Copying values differs from retaining those views. Distinct faces have distinct scratch resources. |
| `gui_history.cpp` | 4 | `history/page_storage.hpp`: decoded text is copied into owned strings; compatible row-vector swaps transfer allocation ownership rather than destroying elements. A view follows the transferred storage's new owner. |
| `callbacks.cpp` | 7 | GUI machine-profile workers use owning request fields; runtime `OwnedPathQuery::assign` copies root/query text. Compare retained captures with synchronous layout callbacks and context-bounded queued invocation in `ui/kit/cell_scene/window_images.cpp`. A lifetime guard for one context does not protect unrelated captures. |
| `contracts.cpp` | 31 | Contrast a result tied to region `a` with an independent `b` input, and a function allowed to return either of two `a` inputs. Check an out-of-line method's elided result against its receiver. A `static_storage` result outlives a dying argument at the call site, and its definition may return only literals or static objects. Retain the modeled/unmodeled call-boundary requirements. A constructor without a visible body retains the arguments whose parameters share a region with a field of its class, or, with no labeled field, every argument that can lend. An unannotated declaration follows Rust's lifetime elision, and its out-of-line definition is checked against it, except for an override of a library virtual; a deduced return type is no contract. A field labeled `lt::self` borrows only its pinned object, and those internal borrows survive calls that mutate it and may carry a region the object already keeps; what a labeled field owns is in its region. |
| `control_flow.cpp` | 8 | Conditional ByteQueue growth and allocator cleanup during exceptions motivate CFG-sensitive checks. One invalidating path is enough if it reaches a use; an early return or an owned copy can remove the conflict. `PtyResponseQueue::append` and `Reply::publish`: one retaining path is enough too, whatever value selects it, while separate copying and retaining functions are checked apart. An owner retained beside a view keeps alive only the object it owns. |
| `cross_unit.cpp` | 10 | `JsonNode<Memory>` in `lib/base/text/json`, whose accessors and explicit instantiations live in the implementation unit, the CLI's `HistoryPathVisitor`, and the proxy relay's `FlowStream`s over `SocketStream`: a call into a function another unit defines is known by its declaration, as every call is. A const lookup or count ends no borrow of its receiver, while a lookup for mutable access, an append and a truncation do, recursive or not; a virtual call and a final override are bound by the same declaration; wrappers lent to a call keep their own references to their streams whether or not a checked unit defines the streams' reads and writes, and two wrappers over one stream overlap. |
| `constness.cpp` | 12 | `JsonNode::find`, `DropChannel::take` and `SlotIndexes::forEach` in `lib/base`, and the GUI's library item overrides: a project type never overloads a method on constness, member templates included, while an rvalue-receiver overload and an override, whose signature its base chose, are not such overloads. Shared access lends shared everything its object reaches, except a shared type, a synchronization primitive, an opaque C object, or a pointer taken out through `tbc::raw`. |
| `access_validity.cpp` | 4 | Glyph bitmap row slicing and allocator null checks motivate bounds/nullability requirements in addition to borrow lifetimes. Unproven bounds are not a claim that every runtime index is actually invalid. |
| `aliasing.cpp` | 4 | Local NLL shared-vs-mutable aliasing, overlapping exclusive borrows, and derived reborrows. |
| `borrow_rules.cpp` | 34 | Derived reborrow parent suspension, two-phase borrows, disjoint struct fields, two independent objects keeping the same mutable reference, use-after-move and partial field moves, drop-check declaration order, explicit outlives (`TBC_OUTLIVES`, `tbc::outlives`), Freeze/immutability soundness (`mutable` fields, `const_cast`, mutable globals, conflicting redeclarations), definite local initialization, post-increment/modulo/bitmask bounds, and nullable field guards. |
| `rust_parity.cpp` | 151 | The guarantees G1 to G7 of `docs/rust-parity.md`, one pair per obligation over containers shaped as `telar::ds`'s: what safe Rust rejects beside the closest code it accepts. The unsafe operations are rejected outside `[[tbc::unsafe("...")]]` and accepted inside it; closures hold loans of what they capture, calls through function pointers have their pointee's effects, spawned tasks are `Send` and borrow only static storage, pointer parameters are nullable, and so is a local pointer copied from a source not proven non-null but a standard search's position, and signed division proves it cannot overflow. |

### Deliberate reductions and preconditions

These are adaptations, not verbatim production APIs. For example,
`spec::retained_stream::read` omits the irrelevant stream offset, `font_face`
returns a span of simplified glyph values, and all modeled history pages use
compatible allocators. Actual font parsing, SQL execution, queue emptiness,
allocation contents, and thread scheduling are not exercised.

A modeled potentially invalidating operation is conservative. `ByteQueue::reserve`
only reallocates if capacity is insufficient; a future checker can accept a
proven no-op reservation. The negative example deliberately supplies no such
capacity proof. The compaction example similarly models the path that actually
compacts, not a guarantee that every call must move bytes.

The history swap model refers to vector row allocations. It does **not** assert
that every string-view into an arbitrary small-string-optimized command buffer
survives every swap. The actual operation's allocator checks and the exact
referenced resource remain part of the contract.

A fixture whose cases call into other translation units keeps them in
`units/<fixture>/`: the runner checks the fixture and each `.cpp` there in one
run, which shows that the bodies those units define change nothing for their
callers. A diagnostic in a companion unit belongs to no case and fails the run.

Exclusive-aliasing, move-semantics, drop-check, outlives, soundness, bounds, and
nullability rules are all active parts of the specification corpus.

## Lifetime syntax in the examples

Examples use [`include/tbc/view.hpp`](../../include/tbc/view.hpp), documented in
[`docs/contracts.md`](../../docs/contracts.md). There are no macros, external
traits, or strings naming parameters. `support.hpp` defines reusable aliases:

```cpp
using text_a = tbc::view<std::string_view, tbc::lt::a>;
using text_b = tbc::view<std::string_view, tbc::lt::b>;
```

The main contrast in `contracts.cpp` is now visible in the signature:

```cpp
text_a wrongReturnOrigin(text_a source, text_b other) {
  return other; // Expected linter error: no b-outlives-a relationship.
}

text_a correctReturnOrigin(text_a first, text_a second) {
  return first.size() > second.size() ? first : second;
}
```

Sharing `a` allows either input to be returned; it does not identify an allocation
or require identical owner lifetimes. Regions must be instantiated per call.
Using `b` declares an independent variable, not an automatic outlives bound.

`core.alias_argument` also shows elision without any explicit label:

```cpp
tbc::view<const int &> aliasArgument(tbc::view<const int &> input) {
  const auto &alias = input;
  return alias;
}
```

The intended elision rule links the single borrowed input to the borrowed
result. In `runtime_buffers.cpp`, explicit `a` links the output to destination
bytes while `b` can describe the stream receiver. In `ebnf.cpp`, an aggregate
result annotated with `a` carries source-dependent views through nested nodes.
The owning-copy counterparts return ordinary owning C++ types instead.

`view<T, region>` is an alias for `T`. Calls and native methods remain ordinary
C++; compiler acceptance does not prove the lifetime relationship. The aliases
remain available in Clang's spelled types before canonicalization. Inference,
return-region checks, elided ones included, and supported elision are
implemented. Explicit
outlives bounds and the other pending effects are not.

### Operation effects are still requirements, not a finished interface

A lifetime label cannot alone express that a method reallocates, a callback is
retained, or a destructor consults an allocator. Those requirements remain in
`CONTRACT` and `SCENARIO`, with the same expected diagnostics and pending states.
Opaque helper declarations are not silently trusted just because their types
are annotated. They still need analyzable bodies or a separately designed
boundary/effect model.

The observer is a visible non-retaining helper with a borrowed-reference
parameter. Its stub does not traverse aggregate contents. Deep-use, invalidation,
initialization, and foreign-boundary interpretation remain acceptance targets,
not functionality smuggled in through a private annotation language.

## Diagnostics

| Code | Required rejection |
| --- | --- |
| `tbc-dangling-borrow` | An escaping or retained dependency outlives its source storage. |
| `tbc-invalidated-borrow` | An operation destroys, replaces, reuses, or invalidates storage whose old view is still required. |
| `tbc-uninitialized-read` | Read access occurs before required initialization. |
| `tbc-destructor-dependency` | An owner/deleter can outlive a resource it requires during destruction. |
| `tbc-escaping-capture` | Deferred retained captures cannot satisfy their referents' lifetime requirements. |
| `tbc-contract-violation` | A checked implementation does not implement its declared lifetime/effect contract. |
| `tbc-missing-contract` | A borrow-sensitive call has neither an analyzable body nor an explicit trusted effect contract. |
| `tbc-unproven-bounds` | The safe profile cannot establish an indexed access's bounds. |
| `tbc-nullable-dereference` | Dereference without a required non-null proof. |
| `tbc-conflicting-borrow` | Creation of a borrow that conflicts with a live overlapping exclusive or shared loan. |
| `tbc-conflicting-access` | Direct access (or parent access during an active reborrow) that conflicts with a live loan. |
| `tbc-use-after-move` | Reads or uses a non-Copy value or moved field after ownership was moved out. |
| `tbc-mutable-member` | Plain `mutable` field on a non-`TBC_SHARED` class outside synchronization primitives. |
| `tbc-const-cast` | Unaudited `const_cast` outside `tbc::raw(...)` or system C FFI boundaries. |
| `tbc-mutable-global` | Access to an unsynchronized non-`const` global variable. |

All diagnostic codes above have implemented paired regressions in the corpus.
`tbc-ambiguous-lifetime` is also emitted for ambiguous declaration-only elision.

## Running the corpus

From `lib/tbc`, after configuring and building Debug:

```sh
ctest --preset debug -L spec
```

The default suite separates three obligations:

1. `tbc-spec-runner` tests the parser and exact diagnostic comparator, including
   missing/duplicate/wrong-location errors and false positives on accepted cases.
2. `tbc-spec-validate` validates metadata, unique IDs, provenance paths,
   positive/negative pairing, and C++23 syntax for every fixture.
3. `tbc-spec-implemented` requires exact behavior for cases explicitly marked
   implemented. It does not promote pending cases to successes.

Syntax checking uses the configured compiler and SDK. Analysis uses the built
`tbc-lint`, with compiler-provided stack-address warnings disabled so they cannot
substitute for our own diagnostics. The linter's error limit is disabled so files
with more than 20 expected errors can be compared exactly. Sources are never
linked or executed. A
compiler error, linter crash, timeout, unassigned tbc diagnostic, or wrong error
severity is a harness failure, not an expected pending result.

To exercise **all desired diagnostics**, including pending cases:

```sh
cmake --build --preset debug --target spec-check
```

This target is intentionally red until every expected behavior is implemented.
It prints missing and unexpected diagnostics separately, using exact source
lines and codes. Do not mark the whole target `WILL_FAIL`, invert its exit code
in CI, or blanket-update expected output to make it green.

To work on one group without requiring other features:

```sh
python3 tests/spec_runner.py \
  --compiler clang++ \
  --linter out/debug/tbc-lint \
  --mode all --case 'gui.shape_*'
```

On macOS, add `--sysroot "$(xcrun --sdk macosx --show-sdk-path)"` when needed.
The runner still analyzes the containing translation units, but compares only
selected cases. A case pattern matching nothing is an error.

When a contract is implemented, run both accepted and rejected cases in strict
mode, then change their `STATUS` to `implemented`. Syntax validity and a missing
warning on the negative case are not implementation success.

### Remaining gap

The alias-return, explicit return-origin, and source-backed AST groups now have
paired implemented regressions. `inference.cpp` exercises automatic contracts
with no return annotations, including retained and escaping variants.

Strict mode still fails on pending access-policy checks, foreign scratch-buffer
invalidation, callback retention, allocator dependencies, and other unimplemented
requirements. Matching pending positive cases is not evidence those features
work. Promote a pair only after both its acceptance and exact rejection checks
pass.
