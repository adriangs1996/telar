import TbcCore.Semantics

/-!
# The memory of tbc-heap

tbc-heap is the core language the C++ of `telar::ds` lowers into, a conservative extension of
tbc-core that does not change it: it reuses tbc-core's integer types, operations, Tree Borrows
permissions and `Res`, and nothing tbc-core proves depends on it.

## What it models

- **Blocks.** Memory is a map from block ids to blocks. A block is a local of a frame or an
  allocation of the heap; it has a size in bytes, is alive or not, and holds bytes.
- **Bytes**, as LLVM's memory: each byte is uninitialized, one of an integer's, or the `i`-th of a
  pointer's eight, which keeps the pointer's block, offset and tag. A store writes exactly the bytes of
  its type's width: an integer in two's complement, little endian, as the targets telar builds for are;
  a pointer as its eight bytes; null as eight zeros. A load of an integer reads the bytes it covers,
  whatever stores wrote them, so type punning through a union, which `-fno-strict-aliasing` leaves to
  the bytes, reads what C++ reads: the top byte of a `size_t` read as a `char` is its high 8 bits. A
  load of a pointer needs its eight bytes whole and in order, or eight zeros for null. On purpose this
  is stricter than LLVM, never laxer: reading an uninitialized byte, a pointer's byte as an integer, an
  integer other than zero as a pointer, or a `bool` byte other than 0 or 1 is undefined here, where
  LLVM gives poison or an integer. It is a model of `-fno-strict-aliasing` only: with strict aliasing
  LLVM may reorder a store past another of a different type to the same bytes, which a later load here
  sees in order. The lowering rejects a unit compiled without the flag.
- **Pointers** carry their block, a byte offset and a tag. Arithmetic stays within `[0, size]` of a
  live block, else it is undefined; `null + 0` is `null`. Clang emits it as an `inbounds` GEP, with or
  without `-fwrapv` (only `-fwrapv-pointer` drops it), whose result outside its object is poison: an
  offset defined here is one the GEP computes, as no block is larger than `PTRDIFF_MAX` (`Extern.run`). `==` and `!=` are defined for two nulls,
  for null and a pointer into a live block, for two pointers into one live block (by offset), and
  for pointers into two live blocks when both point inside them (not one past the end). `<` and `<=`
  are defined only for two pointers into one live block: with null they are undefined.
- **Lifetimes.** A block is alive from its allocation until it ends: a local's at `dead`, at the
  next `live` of the same local, which begins its next lifetime in a new block, or when its frame
  returns or unwinds; a heap block at `free`. Every local but a parameter starts dead, until `live`.
  Any access through a pointer into a dead block is undefined, and so is arithmetic or a comparison
  on one, also when the local it was lives again: in a loop, a pointer to the previous iteration's
  local is dead.
- **Tree Borrows**, as tbc-core models it (Villani et al., PLDI 2025, Fig. 4, unprotected tags), but
  with one permission per tag per block instead of per byte. The intent is that this only adds
  undefined behavior, a block's permission having seen the accesses to all of its bytes; that is
  not proven. A local is accessed through its root tag 0, and so is the heap, as Rust's raw pointers
  are.
- **Externals** as semantics: `malloc`, `free`, `posix_memalign`, `memcpy`, `memmove`, `memset`; see
  `Extern.run`.
- **Constant globals.** The memory names the block of each global by its symbol (`Mem.globals`), which
  no step changes; `(global ID)` is its address, through the root. The lowering emits a global whose
  address a function takes only when it is `const`, constant-initialized and of integers, with its cells
  (`Global`); a theorem takes as a hypothesis that the block holds them (`GlobalAt` of
  `TbcHeap/MapSpec.lean`), as the loader placed them.
- **Shifts and counts of zero bits** (`Rvalue.shift`, `Rvalue.count`): LLVM's `shl` and `lshr` on the
  bits, undefined for a shift by the width or more, as C++ makes it, where LLVM gives poison; `cttz` and
  `ctlz` with the fallback `__builtin_ctzg` and `__builtin_clzg` select at 0.

## What it leaves out

Integer-to-pointer casts, alignment, `volatile`, concurrency, protected tags, retags below the root,
globals that are not constant, and every library function but the six externals.

Gaps make it more permissive than C++, and the lowering must not rely on any:

- **Sub-object bounds.** An offset is bounded by the block, not by the array or sub-object the
  pointer came from: reading `s.b` through `(char*)&s.a + 4` is defined here, undefined in C++.
- **`const` objects.** A block has no mutability, so a store into an object defined `const` is
  defined here, a constant global's too: `GlobalAt` gives `empty_group`'s block a local's permissions
  (`Own`), so a store into it is defined here, where the loader maps it read-only and the store faults.
  The `Map` theorems therefore do not show that no call writes `empty_group` while `mask_` is 0, which the
  C++ does not do. Making a constant global's block read-only here (a frozen root, under which every
  write is undefined) needs every frame relation the global crosses (`Keeps`, `KeepsOut`, `Loads`,
  `KeepsBut`, `StringGrow`'s `Kp`, `MapUpdate`'s `Same`, `MapLocate`'s frames, and the conjunctions of
  `memcpy_ok` and `memset_ok`) to keep a frozen block as they keep `Own`, which re-proves every
  construction of them; not done. tbc mitigates it: it rejects every cast that removes `const` outside
  `tbc::raw` (`tbc-const-cast`), so checked code has no pointer to write such an object through.
- **Alignment.** A pointer has no address, so an access through a misaligned one, undefined in C++,
  is defined here. Nor does the lowering check it: a pointer converted to one of a stricter alignment,
  as `static_cast<int*>` of an allocation's `void*`, is the same pointer, so `*(int*)(bytes + 1)` is
  defined here. A check would need each block's alignment, which a block does not carry.
- **What Clang tells LLVM of a pointer.** A reference parameter or result and `this` are `nonnull` and
  `dereferenceable` in Clang's code, so binding one to null or to a dead object is undefined there; here
  a reference is a pointer, and `T& bind(T* p) { return *p; }` is defined on null. The lowering rejects
  the attributes a function spells (`nonnull`, `returns_nonnull`, `assume_aligned`, `const`, `pure`,
  `malloc`, `noescape`, `restrict` parameters and `this`, `[[assume]]`), not the ones Clang gives every
  reference. Two more it gives on its own, which the theorems carry as hypotheses or weaken for: a
  record result's pointer is `sret noalias`, so a call whose arguments reach the result's object is
  undefined there (the preconditions keep the result apart, `MakePre`), and `dead_on_unwind`, so on an
  unwind its bytes are poison there, where here they hold what the callee wrote; and a destructor's
  `this` is `dead_on_return`, so LLVM may drop its stores to the object (`DtorPost` says nothing of its
  bytes). A record returned in registers is constructed here at the caller's pointer, where Clang's
  code writes the callee's own storage and copies it only on a return. So a theorem's unwind says
  nothing of a result's bytes (`MakePost`).
- **Exceptions.** `throw T{}` unwinds by the type's name; the exception object, its allocation, and its
  constructor and destructor, run by the runtime when a handler ends, are not modeled. The lowering
  accepts only `std::bad_alloc` and `std::bad_array_new_length` of a system header's `::std`, matched by
  their declaration and named canonically, whose constructors and destructors, which the unit does not
  have (in libc++abi), are taken to have no effect.

The proofs about `ds` (`TbcHeap/Option.lean`, `TbcHeap/OptionInt.lean`, `TbcHeap/BoxInt.lean`, which
also reads the kind, size and permissions of a block `malloc` gives, `fresh_heap`, and `TbcHeap/VecInt.lean`,
`VecGrow.lean`, `VecPush.lean`, `StringSpec.lean` to `StringInt.lean`, and `MapSpec.lean` to
`MapProgram.lean`, and the rest of the public API's, `OptionRest.lean`, `BoxRest.lean`, `MoveClone.lean`, `Vec*.lean`,
`String*.lean` and `Map*.lean`, through the shared steps of `Flow.lean`, whose `memset_ok` of `MapGrow.lean` and the word `Group::load` reads, `bits_read_word8`
of `MapBits.lean`, are proven from the bytes) state and use memory only through the lemmas of this file, of
`TbcHeap/Write.lean` and the memory lemmas of `TbcHeap/Semantics.lean` (`read_*`, `load_*`, `store_*`,
`alloc_*`, `Root`, `Own`, `Fresh` and the frame lemmas), never through the definitions of `Mem.read`,
`Mem.alloc` or a block's bytes; `memcpy_ok` and `memmove_ok` in `TbcHeap/Exec.lean`, which state what
the copy reads, and `param_block` in `TbcHeap/Run.lean`, what a parameter's block reads on entry, are proven
from the bytes, as are two steps that unfold a definition: `StringGrow.lean` unfolds `Mem.alloc` and
`StringCopy.lean` a block's `Blk.put`. A read depends only on the bytes it covers (`Blk.get_congr`),
reads back what a store wrote (`Blk.get_put_same`), and a byte of an unsigned integer reads as its
little-endian byte (`read_byte_of_read`).

## What is trusted

That `tbc` lowers the C++ into this language faithfully; that Clang and LLVM compile the C++ as this
semantics runs it; that libc's `malloc`, `free`, `posix_memalign`, `memcpy`, `memmove` and `memset` do
what `Extern.run` says; that the program is loaded with each constant global's block holding the
cells its initializer gives, which the lowering reads from Clang's constant evaluator; and that a loop,
which the lowering translates only under `-fno-finite-loops`, is one LLVM may not assume ends, as Clang
then emits no `mustprogress`. Two of the lowering's translations rest on the ABI rather than on the C++: a
trivially copyable record of scalars passed by value (`std::string_view`, `std::span`) is passed here as
its scalars, each of its own type, which the callee stores into storage of its own, where Clang coerces
it to integer registers (`[2 x i64]` on arm64) and LLVM is trusted to carry a pointer's provenance
through them, and the padding of such a by-value record, which its scalars do not carry, is
uninitialized in the callee's storage here, where the registers carry the caller's bytes; and a trivial
assignment of a class, and a trivial copy or move construction of one (a field's or a placement new's), is
a `memcpy` of its bytes, as Clang emits `llvm.memcpy` for it, but for a class without data, which is copied
by no code: Clang's `EmitAggregateCopy` leaves an empty class out, and the lowering emits nothing for it. The library code lowered is libc++'s in hardening mode FAST, the
build's, whose checks it keeps as traps.

The theorems cover one target: the terms macOS on arm64 lowers to with the build's flags, which
`tbc-verify match` checks of Release and of Debug with the sanitizers (CI's two macOS jobs) and of the
tree it runs in (the test `tbc.heap`); the three lower to the same terms. The lowering rejects a target
that is not little-endian with 64-bit pointers, which the bytes above assume, or not of the Itanium C++
ABI, whose names, `this`, result pointer and argument order it reads;
another target may lower to other terms, which then do not match: `char` is signed on Apple's arm64 and
unsigned on aarch64 Linux.
-/

namespace TbcHeap

open TbcCore (IntTy BinOp Perm AccessKind Res Tag update)

/-- The type of a cell, a load or a store: an integer, or a pointer. `bool` is `int 1 unsigned`,
one byte holding 0 or 1. -/
inductive MemTy where
  | int (ty : IntTy)
  | ptr
  deriving DecidableEq, Repr, Inhabited

/-- How many bytes a cell of the type takes: at least one. -/
def MemTy.width : MemTy → Nat
  | .int ty => max 1 ((ty.bits + 7) / 8)
  | .ptr => 8

theorem MemTy.width_pos (ty : MemTy) : 0 < ty.width := by
  cases ty
  · exact Nat.lt_of_lt_of_le Nat.zero_lt_one (Nat.le_max_left _ _)
  · decide

/-- `int32_t`, `bool`. -/
abbrev i32 : MemTy := .int ⟨32, true⟩
abbrev bool : MemTy := .int ⟨1, false⟩

inductive Value where
  | int (n : Int)
  /-- A pointer `off` bytes into `block`, accessing it through `tag`. -/
  | ptr (block : Nat) (off : Nat) (tag : Tag)
  | null
  deriving DecidableEq, Repr, Inhabited

/-- Whether a value is one of the type: a store of any other is undefined. -/
def MemTy.admits : MemTy → Value → Bool
  | .int ty, .int n => ty.holds n
  | .ptr, .ptr .. => true
  | .ptr, .null => true
  | _, _ => false

/-- A pointer `n` bytes further, for stating where a field is; not an operation of the language. -/
def Value.shift : Value → Nat → Value
  | .ptr b off t, n => .ptr b (off + n) t
  | v, _ => v

inductive BlockKind where
  | «local»
  | heap
  deriving DecidableEq, Repr, Inhabited

/-- A byte of memory: one of an integer's, or the `i`-th of the eight of a pointer, which keeps the
pointer's block, offset and tag. -/
inductive Byte where
  | int (n : Nat)
  | ptr (block off : Nat) (tag : Tag) (i : Nat)
  deriving DecidableEq, Repr, Inhabited

structure Blk where
  alive : Bool
  kind : BlockKind
  /-- In bytes. -/
  size : Nat
  /-- Each byte, if initialized. -/
  bytes : Nat → Option Byte
  perms : Tag → Option Perm

/-- A fresh block: alive, every byte uninitialized, its root tag active. -/
def Blk.fresh (kind : BlockKind) (size : Nat) : Blk :=
  { alive := true, kind, size, bytes := fun _ => none, perms := fun t => if t = 0 then some .active else none }

structure Mem where
  blocks : Nat → Blk
  /-- The next fresh block. -/
  next : Nat
  /-- The block of each global, by its symbol, as the program was loaded: no step changes it. -/
  globals : String → Option Nat := fun _ => none

/-- No block from `n` on is alive. -/
def Mem.DeadFrom (m : Mem) (n : Nat) : Prop := ∀ b, n ≤ b → (m.blocks b).alive = false

/-- No block from `next` on is alive: a fresh one is new. -/
def Mem.Fresh (m : Mem) : Prop := m.DeadFrom m.next

def Mem.set (m : Mem) (b : Nat) (a : Blk) : Mem := { m with blocks := update m.blocks b a }

/-- A fresh block at `next`. -/
@[simp] theorem Mem.set_same (m : Mem) (b : Nat) (a : Blk) : (m.set b a).blocks b = a := by
  simp [Mem.set, update]

@[simp] theorem Mem.set_other (m : Mem) {b b' : Nat} (a : Blk) (ne : b' ≠ b) : (m.set b a).blocks b' = m.blocks b' := by
  simp [Mem.set, update, ne]

@[simp] theorem Mem.set_next (m : Mem) (b : Nat) (a : Blk) : (m.set b a).next = m.next := rfl

/-- The memory before a run: no block alive. -/
def Mem.empty : Mem :=
  { blocks := fun _ => { alive := false, kind := .«local», size := 0, bytes := fun _ => none, perms := fun _ => none },
    next := 0 }

theorem Mem.empty_fresh : Mem.empty.Fresh := fun _ _ => rfl

def Mem.alloc (m : Mem) (a : Blk) : Mem := { m with blocks := update m.blocks m.next a, next := m.next + 1 }

@[simp] theorem Mem.alloc_next (m : Mem) (a : Blk) : (m.alloc a).next = m.next + 1 := rfl

theorem Mem.alloc_same (m : Mem) (a : Blk) : (m.alloc a).blocks m.next = a := by
  simp [Mem.alloc, update]

theorem Mem.alloc_other (m : Mem) (a : Blk) {b : Nat} (ne : b ≠ m.next) : (m.alloc a).blocks b = m.blocks b := by
  simp [Mem.alloc, update, ne]

/-- The block ends: it is dead, and every access through a pointer into it is undefined. -/
def Mem.endBlock (m : Mem) (b : Nat) : Mem := m.set b { m.blocks b with alive := false }

@[simp] theorem Mem.endBlock_next (m : Mem) (b : Nat) : (m.endBlock b).next = m.next := rfl

theorem Mem.endBlock_other (m : Mem) {b b' : Nat} (ne : b' ≠ b) : (m.endBlock b).blocks b' = m.blocks b' :=
  Mem.set_other _ _ ne

/-! ## Results -/

theorem bind_ok {α β : Type} {x : Res α} {f : α → Res β} {y : β} (h : (x >>= f) = .ok y) :
    ∃ a, x = .ok a ∧ f a = .ok y := by
  cases x with
  | ok a => exact ⟨a, rfl, h⟩
  | trap => simp at h
  | ub => simp at h

theorem ofOption_ok {α : Type} {x : Option α} {a : α} (h : Res.ofOption x = .ok a) : x = some a := by
  cases x with
  | some b => simp only [Res.ofOption, Res.ok.injEq] at h; rw [h]
  | none => simp [Res.ofOption] at h

theorem pure_ok {α : Type} {a b : α} (h : (pure a : Res α) = .ok b) : a = b := by
  simp only [Res.pure_eq, Res.ok.injEq] at h; exact h

/-! ## Bytes -/

/-- Byte `i` of a value of `ty`: an integer's two's complement in its width, little endian; a pointer's
`i`-th byte; a null pointer's bytes are zeros. `none` for a value not of the type, which no store writes. -/
def MemTy.encode : MemTy → Value → Nat → Option Byte
  | .int ty, .int n, i => some (.int ((n % (2 : Int) ^ (8 * (MemTy.int ty).width)).toNat / 256 ^ i % 256))
  | .ptr, .ptr b off t, i => some (.ptr b off t i)
  | .ptr, .null, _ => some (.int 0)
  | _, _, _ => none

/-- The unsigned integer the `n` bytes from `off` hold, little endian, when each is an integer's byte,
below 256. -/
def Blk.intAt (a : Blk) (off : Nat) : Nat → Option Nat
  | 0 => some 0
  | n + 1 =>
    match a.bytes off, a.intAt (off + 1) n with
    | some (.int x), some r => if x < 256 then some (x + 256 * r) else none
    | _, _ => none

/-- The value of `ty` whose two's complement in `w` bytes is `N`, when `ty` holds it: a `bool` byte other
than 0 or 1 is none, as Clang's range metadata on its loads makes it undefined. -/
def _root_.TbcCore.IntTy.ofBytes (ty : IntTy) (w N : Nat) : Option Value :=
  let v : Int := if ty.signed ∧ 2 ^ (ty.bits - 1) ≤ N then (N : Int) - 2 ^ (8 * w) else N
  if ty.holds v then some (.int v) else none

/-- The pointer the 8 bytes from `off` hold: its 8 bytes in order, or 8 zeros for null. -/
def Blk.ptrAt (a : Blk) (off : Nat) : Option Value :=
  match a.bytes off with
  | some (.ptr b o t 0) => haveI := Nat.decidableBallLT 8 fun i _ => a.bytes (off + i) = some (.ptr b o t i)
    if ∀ i < 8, a.bytes (off + i) = some (.ptr b o t i) then some (.ptr b o t) else none
  | _ => if a.intAt off 8 = some 0 then some .null else none

/-- The value of type `ty` the bytes from `off` hold, if they hold one. -/
def Blk.get (a : Blk) (off : Nat) : MemTy → Option Value
  | .int ty => (a.intAt off (MemTy.int ty).width).bind (ty.ofBytes (MemTy.int ty).width)
  | .ptr => a.ptrAt off

/-- What `intAt` reads depends only on the bytes it reads. -/
theorem Blk.intAt_congr {a a' : Blk} : ∀ (n : Nat) {off off' : Nat},
    (∀ i < n, a'.bytes (off' + i) = a.bytes (off + i)) → a'.intAt off' n = a.intAt off n
  | 0, _, _, _ => rfl
  | n + 1, off, off', h => by
    have h0 : a'.bytes off' = a.bytes off := by simpa using h 0 (by omega)
    have hr := Blk.intAt_congr (a := a) (a' := a') n (off := off + 1) (off' := off' + 1) fun i hi => by
      have := h (i + 1) (by omega)
      rwa [show off' + (i + 1) = off' + 1 + i by omega, show off + (i + 1) = off + 1 + i by omega] at this
    simp only [Blk.intAt, h0, hr]

/-- What a load of `ty` reads depends only on the `ty.width` bytes it reads. -/
theorem Blk.get_congr {a a' : Blk} {off off' : Nat} {ty : MemTy}
    (h : ∀ i < ty.width, a'.bytes (off' + i) = a.bytes (off + i)) : a'.get off' ty = a.get off ty := by
  cases ty with
  | int ty => simp only [Blk.get, Blk.intAt_congr _ h]
  | ptr =>
    have h8 : ∀ i < 8, a'.bytes (off' + i) = a.bytes (off + i) := h
    have h0 : a'.bytes off' = a.bytes off := by simpa using h8 0 (by omega)
    have hall : ∀ X : Nat → Option Byte, (∀ i < 8, a'.bytes (off' + i) = X i) ↔ (∀ i < 8, a.bytes (off + i) = X i) :=
      fun X => ⟨fun hx i hi => (h8 i hi).symm.trans (hx i hi), fun hx i hi => (h8 i hi).trans (hx i hi)⟩
    simp only [Blk.get, Blk.ptrAt, h0, Blk.intAt_congr 8 h8, hall]

/-- Two blocks with the same bytes read the same. -/
theorem Blk.get_of_bytes {a a' : Blk} (e : a.bytes = a'.bytes) (off : Nat) (ty : MemTy) : a.get off ty = a'.get off ty :=
  Blk.get_congr fun i _ => by rw [e]

/-- The block with the bytes `[off, off + w)` uninitialized. -/
def Blk.erase (a : Blk) (off w : Nat) : Blk :=
  { a with bytes := fun o => if off ≤ o ∧ o < off + w then none else a.bytes o }

/-- The block with the bytes of `v`, of type `ty`, at `off`: exactly `ty.width` bytes change. -/
def Blk.put (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : Blk :=
  { a with bytes := fun o => if off ≤ o ∧ o < off + ty.width then ty.encode v (o - off) else a.bytes o }

/-- What a load of `ty` through `p` reads, regardless of permissions: `none` when the load is
undefined for any reason but its tag. Representation relations state memory through it. -/
def Mem.read (m : Mem) (p : Value) (ty : MemTy) : Option Value :=
  match p with
  | .ptr b off _ =>
    if (m.blocks b).alive = true ∧ off + ty.width ≤ (m.blocks b).size then (m.blocks b).get off ty else none
  | _ => none

/-! ## Access -/

/-- An access through tag `t`, as tbc-core's `Alloc.access`: the tag and the root make a child
access, every other tag a foreign one. A dead block or a tag without permission is undefined. -/
def Blk.access (a : Blk) (t : Tag) (k : AccessKind) : Option Blk :=
  if a.alive then
    match a.perms t, a.perms 0 with
    | some p, some p0 =>
      match p.child k, p0.child k with
      | some p', some p0' =>
        some { a with perms := fun u =>
          if u = t then some p' else if u = 0 then some p0' else (a.perms u).map (Perm.foreign k) }
      | _, _ => none
    | _, _ => none
  else
    none

/-- Tag `t` may read the block. -/
def Blk.CanRead (a : Blk) (t : Tag) : Prop :=
  ∃ pt p0, a.perms t = some pt ∧ a.perms 0 = some p0 ∧ pt ≠ .disabled ∧ p0 ≠ .disabled

/-- `p` is a pointer into a live block whose tag may read it. -/
def Mem.CanRead (m : Mem) (p : Value) : Prop :=
  ∃ b off t, p = .ptr b off t ∧ (m.blocks b).alive = true ∧ (m.blocks b).CanRead t

/-- Block `b` is alive, of `n` bytes, and its root tag is active: its owner reads and writes it
through the root. -/
def Mem.Root (m : Mem) (b n : Nat) : Prop :=
  (m.blocks b).alive = true ∧ (m.blocks b).size = n ∧ (m.blocks b).perms 0 = some .active

/-- The block, offset and tag of a pointer to `w` bytes in a live block, or undefined. -/
def Mem.range (m : Mem) (p : Value) (w : Nat) : Res (Nat × Nat × Tag) :=
  match p with
  | .ptr b off t => if (m.blocks b).alive = true ∧ off + w ≤ (m.blocks b).size then .ok (b, off, t) else .ub
  | _ => .ub

def Mem.load (m : Mem) (p : Value) (ty : MemTy) : Res (Mem × Value) := do
  let (b, off, t) ← m.range p ty.width
  let a ← Res.ofOption ((m.blocks b).access t .read)
  let v ← Res.ofOption ((m.blocks b).get off ty)
  pure (m.set b a, v)

def Mem.store (m : Mem) (p : Value) (ty : MemTy) (v : Value) : Res Mem :=
  if ty.admits v then do
    let (b, off, t) ← m.range p ty.width
    let a ← Res.ofOption ((m.blocks b).access t .write)
    pure (m.set b (a.put off ty v))
  else .ub

/-- A pseudo-destructor: the object of `ty` at `p`, which must be alive, ends, its bytes
uninitialized, as `Slot.destroy` of `TbcDs/Option.lean`. It is a write. -/
def Mem.kill (m : Mem) (p : Value) (ty : MemTy) : Res Mem := do
  let (b, off, t) ← m.range p ty.width
  let _ ← Res.ofOption ((m.blocks b).get off ty)
  let a ← Res.ofOption ((m.blocks b).access t .write)
  pure (m.set b (a.erase off ty.width))

/-! ## Pointers -/

/-- `p + i * scale`: within `[0, size]` of a live block; `null + 0` is `null`. -/
def Mem.offset (m : Mem) (p : Value) (i : Int) (scale : Nat) : Res Value :=
  match p with
  | .null => if i = 0 then .ok .null else .ub
  | .ptr b off t =>
    let o : Int := off + i * scale
    if (m.blocks b).alive = true ∧ 0 ≤ o ∧ o ≤ (m.blocks b).size then .ok (.ptr b o.toNat t) else .ub
  | .int _ => .ub

/-- `p == q`. Into one live block, by offset; into two, defined only when both point inside them,
not one past the end, where C++ leaves it unspecified. -/
def Mem.ptrEq (m : Mem) : Value → Value → Res Bool
  | .null, .null => .ok true
  | .null, .ptr b _ _ | .ptr b _ _, .null => if (m.blocks b).alive = true then .ok false else .ub
  | .ptr b o _, .ptr b' o' _ =>
    if (m.blocks b).alive = true ∧ (m.blocks b').alive = true then
      if b = b' then .ok (o = o')
      else if o < (m.blocks b).size ∧ o' < (m.blocks b').size then .ok false else .ub
    else .ub
  | _, _ => .ub

/-- A comparison of pointers, 1 or 0: `<` and `<=` only within one live block. -/
def Mem.ptrCmp (m : Mem) (op : BinOp) (p q : Value) : Res Int :=
  match op, p, q with
  | .eq, p, q => do pure (if ← m.ptrEq p q then 1 else 0)
  | .ne, p, q => do pure (if ← m.ptrEq p q then 0 else 1)
  | .lt, .ptr b o _, .ptr b' o' _ =>
    if b = b' ∧ (m.blocks b).alive = true then .ok (if o < o' then 1 else 0) else .ub
  | .le, .ptr b o _, .ptr b' o' _ =>
    if b = b' ∧ (m.blocks b).alive = true then .ok (if o ≤ o' then 1 else 0) else .ub
  | _, _, _ => .ub

/-! ## Externals -/

/-- `PTRDIFF_MAX`: no object is larger, so that the difference of two pointers into it fits. -/
def ptrdiffMax : Nat := 2 ^ 63 - 1

/-- Whether the `k`-th `malloc` of a run, of `n` bytes, succeeds: the environment's choice, as
tbc-core's `Calls` is. A theorem that quantifies over it holds whatever `malloc` does. -/
abbrev Oracle := Nat → Nat → Bool

/-- The bytes `[off, off + n)` of `a` hold the byte `x`. -/
def Blk.fill (a : Blk) (off n x : Nat) : Blk :=
  { a with bytes := fun o => if off ≤ o ∧ o < off + n then some (.int x) else a.bytes o }

/-- The bytes `[doff, doff + n)` of `d` hold a copy of `[soff, soff + n)` of `s`, byte by byte, a
pointer's bytes keeping their provenance. -/
def Blk.copyFrom (d : Blk) (doff : Nat) (s : Blk) (soff n : Nat) : Blk :=
  { d with bytes := fun o => if doff ≤ o ∧ o < doff + n then s.bytes (soff + (o - doff)) else d.bytes o }

inductive Extern where
  | malloc
  | free
  | posixMemalign
  | memcpy
  | memmove
  | memset
  deriving DecidableEq, Repr, Inhabited

def Extern.ofName : String → Option Extern
  | "malloc" => some .malloc
  | "free" => some .free
  | "posix_memalign" => some .posixMemalign
  | "memcpy" => some .memcpy
  | "memmove" => some .memmove
  | "memset" => some .memset
  | _ => none

/-- A power of two and a multiple of `sizeof(void*)`: an alignment `posix_memalign` takes. -/
def alignmentOk (a : Nat) : Bool := a % 8 == 0 && a != 0 && (a &&& (a - 1)) == 0

/-- `EINVAL` and `ENOMEM`, as Linux and macOS number them. -/
def einval : Int := 22
def enomem : Int := 12

/-- An external on its arguments, `k` mallocs into a run: the memory after it, the mallocs made, and
what it returns.

- `malloc n`: as the oracle says, a fresh uninitialized heap block of `n` bytes, `n ≤ PTRDIFF_MAX`,
  accessed through its root; or null. No allocation is larger: LLVM's LangRef ("Allocated Objects")
  makes an object larger than the largest signed integer of the index type undefined, and a 64-bit
  address space for user code (at most 2^57 bytes) holds none; the pointer arithmetic above rests on it.
- `free p`: null does nothing; the start of a live heap block ends it, as a write through `p`'s tag;
  anything else is undefined.
- `posix_memalign p a n`: an alignment that is not a power of two multiple of 8 returns `EINVAL`;
  else, as the oracle says, a fresh uninitialized heap block of `n` bytes whose start is stored, as a
  pointer, through `p`, and 0; or `ENOMEM`, `*p` unchanged. Alignment itself is not modeled.
- `memcpy d s n`: both ranges in live blocks, not overlapping; a read through `s`, a write through
  `d`; returns `d`.
- `memmove d s n`: both ranges in live blocks, which may overlap; a read through `s`, then a write
  through `d` of the bytes the source held before it; returns `d`.
- `memset d c n`: the range in a live block; a write through `d` of `n` bytes, each `c` converted to
  `unsigned char`, as C's memset and LLVM's llvm.memset; returns `d`.

Any other argument list is undefined. -/
def Extern.run (o : Oracle) (k : Nat) (m : Mem) : Extern → List Value → Res (Mem × Nat × Option Value)
  | .malloc, [.int n] =>
    if 0 ≤ n then
      if o k n.toNat ∧ n.toNat ≤ ptrdiffMax then
        .ok (m.alloc (Blk.fresh .heap n.toNat), k + 1, some (.ptr m.next 0 0))
      else .ok (m, k + 1, some .null)
    else .ub
  | .posixMemalign, [p, .int a, .int n] =>
    if 0 ≤ a ∧ 0 ≤ n then
      if alignmentOk a.toNat then
        if o k n.toNat ∧ n.toNat ≤ ptrdiffMax then do
          let m' ← (m.alloc (Blk.fresh .heap n.toNat)).store p .ptr (.ptr m.next 0 0)
          pure (m', k + 1, some (.int 0))
        else .ok (m, k + 1, some (.int enomem))
      else .ok (m, k, some (.int einval))
    else .ub
  | .free, [.null] => .ok (m, k, none)
  | .free, [.ptr b 0 t] =>
    if (m.blocks b).kind = .heap then do
      let a ← Res.ofOption ((m.blocks b).access t .write)
      pure (m.set b { a with alive := false }, k, none)
    else .ub
  | .memcpy, [d, s, .int n] =>
    if 0 ≤ n then do
      let n := n.toNat
      let (bd, od, td) ← m.range d n
      let (bs, os, ts) ← m.range s n
      if bd = bs ∧ ¬(od + n ≤ os ∨ os + n ≤ od) then .ub else do
        let src := m.blocks bs
        let a ← Res.ofOption (src.access ts .read)
        let m := m.set bs a
        let a ← Res.ofOption ((m.blocks bd).access td .write)
        pure (m.set bd (a.copyFrom od src os n), k, some d)
    else .ub
  | .memmove, [d, s, .int n] =>
    if 0 ≤ n then do
      let n := n.toNat
      let (bd, od, td) ← m.range d n
      let (bs, os, ts) ← m.range s n
      let src := m.blocks bs
      let a ← Res.ofOption (src.access ts .read)
      let m := m.set bs a
      let a ← Res.ofOption ((m.blocks bd).access td .write)
      pure (m.set bd (a.copyFrom od src os n), k, some d)
    else .ub
  | .memset, [d, .int c, .int n] =>
    if 0 ≤ n then do
      let n := n.toNat
      let (bd, od, td) ← m.range d n
      let a ← Res.ofOption ((m.blocks bd).access td .write)
      pure (m.set bd (a.fill od n (c % 256).toNat), k, some d)
    else .ub
  | _, _ => .ub

/-! ## Lemmas: every proof about memory goes through these -/

/-- Two blocks that hold the same: they differ at most in permissions. -/
def Blk.Same (a a' : Blk) : Prop := a.alive = a'.alive ∧ a.size = a'.size ∧ a.bytes = a'.bytes

theorem Blk.access_same {a a' : Blk} {t : Tag} {k : AccessKind} (h : a.access t k = some a') :
    a.Same a' := by
  unfold access at h
  split at h
  · split at h
    · split at h
      · cases h; exact ⟨rfl, rfl, rfl⟩
      · cases h
    · cases h
  · cases h

theorem Blk.access_alive {a a' : Blk} {t : Tag} {k : AccessKind} (h : a.access t k = some a') :
    a.alive = true := by
  unfold access at h
  split at h
  · assumption
  · cases h

/-- A tag that may read does. -/
theorem Blk.access_read {a : Blk} {t : Tag} (alive : a.alive = true) (h : a.CanRead t) :
    ∃ a', a.access t .read = some a' := by
  obtain ⟨pt, p0, ht, h0, hpt, hp0⟩ := h
  unfold access
  rw [ite_eq_left alive, ht, h0]
  cases pt <;> cases p0 <;> simp_all [Perm.child]

/-- Reads see only what a block holds. -/
theorem read_set_same {m : Mem} {b : Nat} {a : Blk} (h : (m.blocks b).Same a) :
    (m.set b a).read = m.read := by
  obtain ⟨h1, h2, h3⟩ := h
  funext p ty
  cases p with
  | ptr b' off t =>
    unfold Mem.read Mem.set update
    by_cases e : b' = b
    · subst e; simp [h1, h2, Blk.get_of_bytes h3]
    · simp [e]
  | _ => rfl

theorem read_set_other {m : Mem} {b b' : Nat} {a : Blk} (ne : b' ≠ b) (off : Nat) (t : Tag) (ty : MemTy) :
    (m.set b a).read (.ptr b' off t) ty = m.read (.ptr b' off t) ty := by
  simp [Mem.read, Mem.set, update, ne]

theorem read_alloc {m : Mem} (fresh : m.Fresh) {a : Blk} (p : Value) (ty : MemTy) (h : m.read p ty ≠ none) :
    (m.alloc a).read p ty = m.read p ty := by
  cases p with
  | ptr b off t =>
    have : b ≠ m.next := by
      intro e
      subst e
      simp [Mem.read, fresh m.next (Nat.le_refl _)] at h
    simp [Mem.read, Mem.alloc, update, this]
  | _ => rfl

/-- What a read access leaves of the permissions: the same for its tag and the root, a foreign
read for the others. -/
theorem Blk.access_read_perms {a a' : Blk} {t : Tag} (h : a.access t .read = some a') (u : Tag) :
    a'.perms u = if u = t ∨ u = 0 then a.perms u else (a.perms u).map (Perm.foreign .read) := by
  have keep : ∀ p p' : Perm, p.child .read = some p' → p' = p := by
    intro p p' e; cases p <;> simp [Perm.child] at e <;> exact e.symm
  unfold access at h
  by_cases al : a.alive = true
  · rw [ite_eq_left al] at h
    cases ht : a.perms t with
    | none => simp [ht] at h
    | some pt =>
      cases h0 : a.perms 0 with
      | none => simp [ht, h0] at h
      | some p0 =>
        simp only [ht, h0] at h
        cases c1 : pt.child .read with
        | none => simp [c1] at h
        | some pt' =>
          cases c0 : p0.child .read with
          | none => simp [c1, c0] at h
          | some p0' =>
            simp only [c1, c0, Option.some.injEq] at h
            subst h
            have e1 := keep _ _ c1
            have e0 := keep _ _ c0
            subst e1 e0
            simp only
            by_cases e1 : u = t
            · subst e1; simp [ht]
            · by_cases e0 : u = 0
              · subst e0; simp [e1, h0]
              · simp [e1, e0]
  · rw [ite_eq_right al] at h; cases h

/-- A read access never takes a tag's read permission away: a foreign read freezes an active tag
at worst. -/
theorem Blk.access_read_keeps {a a' : Blk} {t u : Tag} (h : a.access t .read = some a') (hu : a.CanRead u) :
    a'.CanRead u := by
  obtain ⟨pu, q0, hpu, hq0, npu, nq0⟩ := hu
  have e := Blk.access_read_perms h
  have fz : ∀ p : Perm, p ≠ .disabled → Perm.foreign .read p ≠ .disabled := by
    intro p; cases p <;> simp [Perm.foreign]
  refine ⟨if u = t ∨ u = 0 then pu else Perm.foreign .read pu, q0, ?_, ?_, ?_, nq0⟩
  · rw [e u]; split <;> simp [hpu]
  · rw [e 0]; simp [hq0]
  · split
    · exact npu
    · exact fz _ npu

/-- A block that did not change reads the same. -/
theorem read_of_block_eq {m m' : Mem} {b : Nat} (e : m'.blocks b = m.blocks b) (off : Nat) (t : Tag)
    (ty : MemTy) : m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty := by
  simp [Mem.read, e]

theorem canRead_of_block_eq {m m' : Mem} {b off : Nat} {t : Tag} (e : m'.blocks b = m.blocks b)
    (h : m.CanRead (.ptr b off t)) : m'.CanRead (.ptr b off t) := by
  obtain ⟨b', off', t', he, al, hc⟩ := h
  cases he
  exact ⟨b, off, t, rfl, e ▸ al, e ▸ hc⟩

theorem Mem.CanRead.ptr {m : Mem} {p : Value} (h : m.CanRead p) : ∃ b off t, p = .ptr b off t :=
  let ⟨b, off, t, e, _⟩ := h; ⟨b, off, t, e⟩

/-- Whether a pointer may read does not depend on its offset. -/
theorem Mem.CanRead.move {m : Mem} {b off : Nat} {t : Tag} (h : m.CanRead (.ptr b off t)) (off' : Nat) :
    m.CanRead (.ptr b off' t) := by
  obtain ⟨_, _, _, e, al, c⟩ := h
  cases e
  exact ⟨b, off', t, rfl, al, c⟩

/-- Two memories read the same when they do through every pointer. -/
theorem Mem.read_ext {m m' : Mem} (h : ∀ b off t ty, m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty) :
    m'.read = m.read := by
  funext p ty
  cases p with
  | ptr b off t => exact h b off t ty
  | _ => rfl

theorem read_alloc_other {m : Mem} (a : Blk) {b : Nat} (ne : b ≠ m.next) (off : Nat) (t : Tag) (ty : MemTy) :
    (m.alloc a).read (.ptr b off t) ty = m.read (.ptr b off t) ty :=
  read_of_block_eq (Mem.alloc_other m a ne) off t ty

theorem read_endBlock_other {m : Mem} {b b' : Nat} (ne : b' ≠ b) (off : Nat) (t : Tag) (ty : MemTy) :
    (m.endBlock b).read (.ptr b' off t) ty = m.read (.ptr b' off t) ty :=
  read_of_block_eq (Mem.endBlock_other m ne) off t ty

/-- A block that does not read is dead or reads nothing at the offset; a dead one reads nothing. -/
theorem read_dead {m : Mem} {b : Nat} (h : (m.blocks b).alive = false) (off : Nat) (t : Tag) (ty : MemTy) :
    m.read (.ptr b off t) ty = none := by
  simp [Mem.read, h]

/-! ## Fresh memories -/

theorem Mem.Fresh.read_none {m : Mem} (fresh : m.Fresh) {b : Nat} (le : m.next ≤ b) (off : Nat) (t : Tag)
    (ty : MemTy) : m.read (.ptr b off t) ty = none :=
  read_dead (fresh b le) off t ty

/-- A pointer that may read is into a block below `next`. -/
theorem Mem.Fresh.lt_of_canRead {m : Mem} (fresh : m.Fresh) {b off : Nat} {t : Tag}
    (h : m.CanRead (.ptr b off t)) : b < m.next := by
  obtain ⟨_, _, _, he, al, -⟩ := h
  cases he
  refine Nat.lt_of_not_le fun le => ?_
  rw [fresh _ le] at al
  cases al

/-- A pointer that reads is into a block below `next`. -/
theorem Mem.Fresh.lt_of_read {m : Mem} (fresh : m.Fresh) {b off : Nat} {t : Tag} {ty : MemTy}
    (h : m.read (.ptr b off t) ty ≠ none) : b < m.next :=
  Nat.lt_of_not_le fun le => h (fresh.read_none le off t ty)

/-- A block that becomes alive was alive. -/
theorem Mem.Fresh.set {m : Mem} (fresh : m.Fresh) {b : Nat} {a : Blk}
    (h : a.alive = true → (m.blocks b).alive = true) : (m.set b a).Fresh := by
  intro b' le
  by_cases e : b' = b
  · subst e
    simp only [Mem.set_same]
    cases ha : a.alive
    · rfl
    · have := h ha; rw [fresh _ le] at this; cases this
  · rw [Mem.set_other _ _ e]; exact fresh _ le

theorem Mem.Fresh.alloc {m : Mem} (fresh : m.Fresh) (a : Blk) : (m.alloc a).Fresh := by
  intro b le
  simp only [Mem.alloc_next] at le
  rw [Mem.alloc_other _ _ (by omega)]
  exact fresh _ (by omega)

theorem Mem.Fresh.endBlock {m : Mem} (fresh : m.Fresh) (b : Nat) : (m.endBlock b).Fresh :=
  fresh.set fun h => by cases h

/-- A block an access went through was alive: whatever replaces it keeps the memory fresh. -/
theorem Mem.Fresh.set_access {m : Mem} (fresh : m.Fresh) {b : Nat} {t : Tag} {k : AccessKind} {a a' : Blk}
    (ha : (m.blocks b).access t k = some a) : (m.set b a').Fresh :=
  fresh.set fun _ => Blk.access_alive ha

theorem Mem.Fresh.load {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (fresh : m.Fresh)
    (h : m.load p ty = .ok (m', v)) : m'.Fresh := by
  unfold Mem.load at h
  obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨a, ha, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  exact fresh.set_access (ofOption_ok ha)

theorem Mem.Fresh.store {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (fresh : m.Fresh)
    (h : m.store p ty v = .ok m') : m'.Fresh := by
  unfold Mem.store at h
  split at h
  · obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
    obtain ⟨a, ha, h⟩ := bind_ok h
    cases pure_ok h
    exact fresh.set_access (ofOption_ok ha)
  · cases h

theorem Mem.Fresh.kill {m m' : Mem} {p : Value} {ty : MemTy} (fresh : m.Fresh)
    (h : m.kill p ty = .ok m') : m'.Fresh := by
  unfold Mem.kill at h
  obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨a, ha, h⟩ := bind_ok h
  cases pure_ok h
  exact fresh.set_access (ofOption_ok ha)

theorem Mem.Fresh.extern {o : Oracle} {k : Nat} {m : Mem} {e : Extern} {vs : List Value}
    {m' : Mem} {k' : Nat} {v : Option Value} (fresh : m.Fresh) (h : e.run o k m vs = .ok (m', k', v)) :
    m'.Fresh := by
  unfold Extern.run at h
  split at h
  · split at h
    · split at h
      · cases (Prod.mk.inj (Res.ok.inj h)).1; exact fresh.alloc _
      · cases (Prod.mk.inj (Res.ok.inj h)).1; exact fresh
    · cases h
  · split at h
    · split at h
      · split at h
        · obtain ⟨m1, h1, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          exact (fresh.alloc _).store h1
        · cases (Prod.mk.inj (Res.ok.inj h)).1; exact fresh
      · cases (Prod.mk.inj (Res.ok.inj h)).1; exact fresh
    · cases h
  · cases (Prod.mk.inj (Res.ok.inj h)).1; exact fresh
  · split at h
    · obtain ⟨a, ha, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact fresh.set fun h => by cases h
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨⟨bs, os, ts⟩, -, h⟩ := bind_ok h
      split at h
      · cases h
      · obtain ⟨a, ha, h⟩ := bind_ok h
        obtain ⟨a', ha', h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact (fresh.set_access (ofOption_ok ha)).set_access (ofOption_ok ha')
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨⟨bs, os, ts⟩, -, h⟩ := bind_ok h
      obtain ⟨a, ha, h⟩ := bind_ok h
      obtain ⟨a', ha', h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact (fresh.set_access (ofOption_ok ha)).set_access (ofOption_ok ha')
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨a, ha, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact fresh.set_access (ofOption_ok ha)
    · cases h
  · cases h

/-- A field `n` bytes into an object that reads is in bounds. -/
theorem offset_of_read {m : Mem} {b off n : Nat} {t : Tag} {ty : MemTy}
    (h : m.read (.ptr b (off + n) t) ty ≠ none) :
    m.offset (.ptr b off t) n 1 = .ok (.ptr b (off + n) t) := by
  simp only [Mem.read] at h
  split at h
  · rename_i hr
    simp only [Mem.offset]
    rw [ite_eq_left ⟨hr.1, by omega, by omega⟩]
    congr
    omega
  · exact absurd rfl h

/-- A load reads what `read` says when the tag may read; it changes no block but `p`'s, and only
its permissions, and no tag loses its read permission. -/
theorem load_of_read {m : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.read p ty = some v)
    (can : m.CanRead p) :
    ∃ m', m.load p ty = .ok (m', v) ∧ m'.read = m.read ∧ m'.next = m.next ∧
      (∀ q, m.CanRead q → m'.CanRead q) ∧
      (∀ b off t, p = .ptr b off t → ∀ b', b' ≠ b → m'.blocks b' = m.blocks b') := by
  obtain ⟨b, off, t, rfl, -, hc⟩ := can
  simp only [Mem.read] at h
  split at h
  · rename_i hr
    obtain ⟨a', ha⟩ := Blk.access_read hr.1 hc
    have same := Blk.access_same ha
    refine ⟨m.set b a', ?_, read_set_same same, rfl, ?_, ?_⟩
    · simp only [Mem.load, Mem.range, ite_eq_left hr, Res.ok_bind, ha, Res.ofOption, h]
      rfl
    · intro q ⟨b', off', t', hq, al, hc'⟩
      subst hq
      refine ⟨b', off', t', rfl, ?_⟩
      by_cases e : b' = b
      · subst e; simp only [Mem.set_same]; exact ⟨same.1 ▸ al, Blk.access_read_keeps ha hc'⟩
      · simp only [Mem.set_other _ _ e]; exact ⟨al, hc'⟩
    · intro b0 off0 t0 he b' ne
      cases he
      exact Mem.set_other _ _ ne
  · cases h

/-- A tag of a block whose root is active may read it. -/
theorem Mem.Root.canRead {m : Mem} {b n : Nat} (h : m.Root b n) (off : Nat) : m.CanRead (.ptr b off 0) :=
  ⟨b, off, 0, rfl, h.1, .active, .active, h.2.2, h.2.2, by decide, by decide⟩

/-- A fresh block is alive, of its size, with its root active. -/
theorem Mem.root_alloc_fresh (m : Mem) (kind : BlockKind) (n : Nat) : (m.alloc (Blk.fresh kind n)).Root m.next n := by
  simp [Mem.Root, Mem.alloc_same, Blk.fresh]

theorem Mem.Root.of_block_eq {m m' : Mem} {b n : Nat} (e : m'.blocks b = m.blocks b) (h : m.Root b n) :
    m'.Root b n := by
  unfold Mem.Root; rw [e]; exact h

/-- A load through the root of a block whose root is active reads what `read` says. -/
theorem load_root {m : Mem} {b off n : Nat} {ty : MemTy} {v : Value} (h : m.read (.ptr b off 0) ty = some v)
    (root : m.Root b n) :
    ∃ m', m.load (.ptr b off 0) ty = .ok (m', v) ∧ m'.read = m.read ∧ m'.next = m.next :=
  (load_of_read h (root.canRead off)).imp fun _ h => ⟨h.1, h.2.1, h.2.2.1⟩

/-- A load leaves every root that was active active: a read never takes the root's write
permission away. -/
theorem load_keeps_root {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.load p ty = .ok (m', v))
    {b n : Nat} (root : m.Root b n) : m'.Root b n := by
  unfold Mem.load at h
  obtain ⟨⟨b1, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨a, ha, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases pure_ok h
  have ha := ofOption_ok ha
  by_cases e : b = b1
  · subst e
    have same := Blk.access_same ha
    refine ⟨?_, ?_, ?_⟩
    · simp only [Mem.set_same]; exact same.1 ▸ root.1
    · simp only [Mem.set_same]; exact same.2.1 ▸ root.2.1
    · simp only [Mem.set_same]; rw [Blk.access_read_perms ha 0]; simp [root.2.2]
  · exact Mem.Root.of_block_eq (Mem.set_other _ _ e) root

@[simp] theorem Blk.put_alive (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : (a.put off ty v).alive = a.alive := rfl
@[simp] theorem Blk.put_size (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : (a.put off ty v).size = a.size := rfl
@[simp] theorem Blk.erase_alive (a : Blk) (off w : Nat) : (a.erase off w).alive = a.alive := rfl
@[simp] theorem Blk.erase_size (a : Blk) (off w : Nat) : (a.erase off w).size = a.size := rfl
@[simp] theorem Blk.put_perms (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : (a.put off ty v).perms = a.perms := rfl
@[simp] theorem Blk.erase_perms (a : Blk) (off w : Nat) : (a.erase off w).perms = a.perms := rfl
@[simp] theorem Blk.put_kind (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : (a.put off ty v).kind = a.kind := rfl
@[simp] theorem Blk.erase_kind (a : Blk) (off w : Nat) : (a.erase off w).kind = a.kind := rfl

/-- `intAt` of the bytes of a number, from its `j`-th: the number's digits in base 256 from there. -/
theorem Blk.intAt_digits {a : Blk} {N : Nat} : ∀ (n : Nat) {off j : Nat},
    (∀ i < n, a.bytes (off + i) = some (.int (N / 256 ^ (j + i) % 256))) → a.intAt off n = some (N / 256 ^ j % 256 ^ n)
  | 0, _, _, _ => by simp [Blk.intAt, Nat.mod_one]
  | n + 1, off, j, h => by
    have h0 : a.bytes off = some (.int (N / 256 ^ j % 256)) := by simpa using h 0 (by omega)
    have hr := Blk.intAt_digits (a := a) (N := N) n (off := off + 1) (j := j + 1) fun i hi => by
      have := h (i + 1) (by omega)
      rwa [show off + (i + 1) = off + 1 + i by omega, show j + (i + 1) = j + 1 + i by omega] at this
    simp only [Blk.intAt, h0, hr, ite_eq_left (Nat.mod_lt _ (by decide) : N / 256 ^ j % 256 < 256), Option.some.injEq]
    rw [Nat.pow_succ 256 n, Nat.mul_comm _ 256, Nat.mod_mul, Nat.pow_succ 256 j, ← Nat.div_div_eq_div_mul]

/-- The bytes of an integer of `ty` read back as it. -/
theorem _root_.TbcCore.IntTy.ofBytes_encode {ty : IntTy} {n : Int} (h : ty.holds n = true) :
    ty.ofBytes (MemTy.int ty).width ((n % (2 : Int) ^ (8 * (MemTy.int ty).width)).toNat % 256 ^ (MemTy.int ty).width) =
      some (.int n) := by
  have hh := h
  generalize hw : (MemTy.int ty).width = w
  have wb : ty.bits ≤ 8 * w := by
    rw [← hw]; simp only [MemTy.width]; omega
  have w1 : 1 ≤ w := by rw [← hw]; simp only [MemTy.width]; omega
  have q256 : (256 : Nat) ^ w = 2 ^ (8 * w) := by rw [Nat.pow_mul]
  have pb : 2 ^ ty.bits ≤ 2 ^ (8 * w) := Nat.pow_le_pow_right (by decide) wb
  have pb1 : 2 * 2 ^ (ty.bits - 1) ≤ 2 ^ (8 * w) := by
    rw [Nat.mul_comm, ← Nat.pow_succ]; exact Nat.pow_le_pow_right (by decide) (by omega)
  have p1 : 1 ≤ 2 ^ (ty.bits - 1) := Nat.one_le_two_pow
  have qi : (2 : Int) ^ (8 * w) = ((2 ^ (8 * w) : Nat) : Int) := by push_cast; rfl
  have hs : (2 : Int) ^ (ty.bits - 1) = ((2 ^ (ty.bits - 1) : Nat) : Int) := by push_cast; rfl
  have hu : (2 : Int) ^ ty.bits = ((2 ^ ty.bits : Nat) : Int) := by push_cast; rfl
  unfold TbcCore.IntTy.holds at h
  unfold TbcCore.IntTy.ofBytes
  simp only []
  rw [q256, qi]
  generalize 2 ^ (8 * w) = Q at pb pb1 ⊢
  generalize hP : 2 ^ (ty.bits - 1) = P at pb1 p1 hs ⊢
  generalize 2 ^ ty.bits = B at pb hu
  rw [hs, hu] at h
  -- The number the bytes hold: `n` itself, or `n + Q` for a negative `n`.
  have hX : ((n % (Q : Int)).toNat % Q : Nat) = if 0 ≤ n then n.toNat else (n + Q).toNat := by
    split
    · rename_i n0
      have : n < Q := by cases hsg : ty.signed <;> simp [hsg] at h <;> omega
      rw [Int.emod_eq_of_lt n0 this, Nat.mod_eq_of_lt (by omega)]
    · rename_i n0
      have e : n % (Q : Int) = n + Q := by
        rw [← Int.add_emod_right]
        exact Int.emod_eq_of_lt (by cases hsg : ty.signed <;> simp [hsg] at h <;> omega) (by omega)
      rw [e, Nat.mod_eq_of_lt (by omega)]
  rw [hX]
  have hv : (if ty.signed = true ∧ P ≤ (if 0 ≤ n then n.toNat else (n + Q).toNat) then
      (((if 0 ≤ n then n.toNat else (n + Q).toNat : Nat) : Int) - Q) else ((if 0 ≤ n then n.toNat else (n + Q).toNat : Nat) : Int)) = n := by
    cases hsg : ty.signed <;> simp only [hsg] at h <;> by_cases n0 : 0 ≤ n <;> simp [n0] at h ⊢ <;> omega
  rw [hv, hh]
  rfl

/-- A store's bytes read back as its value. -/
theorem Blk.get_put_same (a : Blk) (off : Nat) (ty : MemTy) (v : Value) (adm : ty.admits v = true) :
    (a.put off ty v).get off ty = some v := by
  cases ty with
  | int ty =>
    cases v with
    | int n =>
      have hb := Blk.intAt_digits (a := a.put off (.int ty) (.int n))
        (N := (n % (2 : Int) ^ (8 * (MemTy.int ty).width)).toNat) (MemTy.int ty).width (off := off) (j := 0) fun i hi => by
          simp only [Blk.put]
          rw [ite_eq_left ⟨by omega, by omega⟩]
          simp [MemTy.encode]
      simp only [Blk.get, hb, Nat.pow_zero, Nat.div_one, Option.bind_some]
      exact IntTy.ofBytes_encode adm
    | _ => cases adm
  | ptr =>
    cases v with
    | ptr b o t =>
      have hall : ∀ i < 8, (a.put off .ptr (.ptr b o t)).bytes (off + i) = some (.ptr b o t i) := fun i hi => by
        simp only [Blk.put]
        rw [ite_eq_left ⟨by omega, by simp [MemTy.width]; omega⟩]
        simp [MemTy.encode]
      have h0 : (a.put off .ptr (.ptr b o t)).bytes off = some (.ptr b o t 0) := by simpa using hall 0 (by omega)
      simp only [Blk.get, Blk.ptrAt, h0]
      rw [ite_eq_left hall]
    | null =>
      have hb := Blk.intAt_digits (a := a.put off .ptr .null) (N := 0) 8 (off := off) (j := 0) fun i hi => by
          simp only [Blk.put]
          rw [ite_eq_left ⟨by omega, by simp [MemTy.width]; omega⟩]
          simp [MemTy.encode]
      have h0 : (a.put off .ptr .null).bytes off = some (.int 0) := by
        simp [Blk.put, MemTy.width, MemTy.encode]
      simp only [Blk.get, Blk.ptrAt, h0, hb, Nat.zero_div, Nat.zero_mod, ite_true]
    | int _ => cases adm

theorem Blk.get_put_disjoint (a : Blk) {off off' : Nat} {ty ty' : MemTy} (v : Value)
    (disj : off' + ty'.width ≤ off ∨ off + ty.width ≤ off') : (a.put off ty v).get off' ty' = a.get off' ty' :=
  Blk.get_congr fun i hi => by
    simp only [Blk.put]
    rw [ite_eq_right (by omega)]

theorem Blk.get_erase_disjoint (a : Blk) {off off' w : Nat} {ty' : MemTy}
    (disj : off' + ty'.width ≤ off ∨ off + w ≤ off') : (a.erase off w).get off' ty' = a.get off' ty' :=
  Blk.get_congr fun i hi => by
    simp only [Blk.erase]
    rw [ite_eq_right (by omega)]

/-- A load of no initialized first byte reads nothing. -/
theorem Blk.get_none {a : Blk} {off : Nat} (ty : MemTy) (h : a.bytes off = none) : a.get off ty = none := by
  cases ty with
  | int ty =>
    have w1 : (MemTy.int ty).width = (MemTy.int ty).width - 1 + 1 := by have := MemTy.width_pos (.int ty); omega
    simp only [Blk.get]
    rw [w1]
    simp [Blk.intAt, h]
  | ptr => simp [Blk.get, Blk.ptrAt, h, Blk.intAt]

theorem Blk.get_erase_self (a : Blk) (off : Nat) (ty : MemTy) : (a.erase off ty.width).get off ty = none := by
  have := ty.width_pos
  exact Blk.get_none ty (by simp [Blk.erase]; omega)

/-- What `intAt` reads is the number whose digits in base 256 its bytes are. -/
theorem Blk.intAt_bytes {a : Blk} : ∀ (n : Nat) {off N : Nat}, a.intAt off n = some N →
    ∀ j < n, a.bytes (off + j) = some (.int (N / 256 ^ j % 256))
  | 0, _, _, _, j, hj => absurd hj (Nat.not_lt_zero _)
  | n + 1, off, N, h, j, hj => by
    cases hb : a.bytes off with
    | none => simp [Blk.intAt, hb] at h
    | some y =>
      cases y with
      | ptr => simp [Blk.intAt, hb] at h
      | int x =>
        cases hr : a.intAt (off + 1) n with
        | none => simp [Blk.intAt, hb, hr] at h
        | some r =>
          simp only [Blk.intAt, hb, hr] at h
          by_cases xl : x < 256
          · rw [ite_eq_left xl] at h
            cases h
            cases j with
            | zero => simp only [Nat.add_zero, hb, Nat.pow_zero, Nat.div_one, Option.some.injEq, Byte.int.injEq]; omega
            | succ j =>
              rw [show off + (j + 1) = off + 1 + j by omega, Blk.intAt_bytes n hr j (by omega), Nat.pow_succ',
                ← Nat.div_div_eq_div_mul, show (x + 256 * r) / 256 = r by omega]
          · rw [ite_eq_right xl] at h; cases h

/-- A byte below 256 read as one of `char`'s 8 bits, signed or not. -/
theorem _root_.TbcCore.IntTy.ofBytes_byte (s : Bool) {x : Nat} (hx : x < 256) :
    (⟨8, s⟩ : IntTy).ofBytes 1 x = some (.int ((⟨8, s⟩ : IntTy).wrap x)) := by
  have key : (if s = true ∧ 2 ^ (8 - 1) ≤ x then (x : Int) - 2 ^ (8 * 1) else (x : Int)) = (⟨8, s⟩ : IntTy).wrap x ∧
      (⟨8, s⟩ : IntTy).holds (if s = true ∧ 2 ^ (8 - 1) ≤ x then (x : Int) - 2 ^ (8 * 1) else (x : Int)) = true := by
    have e : (x : Int) % 256 = x := Int.emod_eq_of_lt (by omega) (by omega)
    cases s
    · simp [TbcCore.IntTy.wrap, TbcCore.IntTy.holds, e]; omega
    · simp only [TbcCore.IntTy.wrap, TbcCore.IntTy.holds, Int.bmod]
      simp [e]
      by_cases c : 128 ≤ x
      · simp [c, show ¬ (x : Int) < 128 by omega]; omega
      · simp [c, show (x : Int) < 128 by omega]
  unfold TbcCore.IntTy.ofBytes
  simp only []
  rw [ite_eq_left key.2, key.1]

/-- A byte holding an integer's byte reads, as one of `char`'s 8 bits, its wrap. -/
theorem read_byte {m : Mem} {b o x : Nat} {t : Tag} (s : Bool) (al : (m.blocks b).alive = true)
    (fits : o + 1 ≤ (m.blocks b).size) (hb : (m.blocks b).bytes o = some (.int x)) (hx : x < 256) :
    m.read (.ptr b o t) (.int ⟨8, s⟩) = some (.int ((⟨8, s⟩ : IntTy).wrap x)) := by
  have w : (MemTy.int ⟨8, s⟩).width = 1 := by simp [MemTy.width]
  simp only [Mem.read, al, w, fits, and_self, ite_true, Blk.get, Blk.intAt, hb, ite_eq_left hx, Nat.mul_zero,
    Nat.add_zero, Option.bind_some]
  exact TbcCore.IntTy.ofBytes_byte s hx

/-- Byte `j` of an unsigned integer that reads, read as one of `char`'s 8 bits, signed or not: the
integer's `j`-th byte, little endian. Type punning through a union reads this. -/
theorem read_byte_of_read {m : Mem} {b o : Nat} {t : Tag} {ty : IntTy} {n : Int} {j : Nat} (s : Bool)
    (h : m.read (.ptr b o t) (.int ty) = some (.int n)) (us : ty.signed = false) (hj : j < (MemTy.int ty).width) :
    m.read (.ptr b (o + j) t) (.int ⟨8, s⟩) = some (.int ((⟨8, s⟩ : IntTy).wrap (n / 256 ^ j % 256))) := by
  simp only [Mem.read] at h
  split at h
  · rename_i hr
    simp only [Blk.get] at h
    cases hN : (m.blocks b).intAt o (MemTy.int ty).width with
    | none => simp [hN] at h
    | some N =>
      simp only [hN, Option.bind_some, TbcCore.IntTy.ofBytes, us, Bool.false_eq_true, false_and, ite_false] at h
      split at h
      · cases h
        have e : (N : Int) / 256 ^ j % 256 = ((N / 256 ^ j % 256 : Nat) : Int) := by
          simp only [Int.natCast_emod, Int.natCast_ediv, Int.natCast_pow]; rfl
        rw [e]
        exact read_byte s hr.1 (by omega) (Blk.intAt_bytes _ hN j hj) (Nat.mod_lt _ (by decide))
      · cases h
  · cases h

/-- A byte that reads as a `char` does not begin a pointer: a pointer's first byte is not an integer's. -/
theorem read_ptr_of_read_i8 {m : Mem} {b o b' o' : Nat} {t t' : Tag} {z : Int}
    (h : m.read (.ptr b o t) (.int ⟨8, true⟩) = some (.int z)) : m.read (.ptr b o t) .ptr ≠ some (.ptr b' o' t') := by
  intro h2
  simp only [Mem.read] at h h2
  split at h
  · split at h2
    · simp only [Blk.get] at h h2
      cases hN : (m.blocks b).intAt o (MemTy.int ⟨8, true⟩).width with
      | none => simp [hN] at h
      | some N =>
        have hb0 := Blk.intAt_bytes _ hN 0 (by simp [MemTy.width])
        simp only [Nat.add_zero] at hb0
        simp only [Blk.ptrAt, hb0] at h2
        split at h2 <;> cases h2
    · cases h2
  · cases h

/-- An integer that reads is a value of its type. -/
theorem read_holds {m : Mem} {p : Value} {ty : IntTy} {n : Int} (h : m.read p (.int ty) = some (.int n)) :
    ty.holds n = true := by
  cases p with
  | ptr b off t =>
    simp only [Mem.read] at h
    split at h
    · simp only [Blk.get] at h
      obtain ⟨N, -, hN⟩ := Option.bind_eq_some_iff.1 h
      simp only [TbcCore.IntTy.ofBytes] at hN
      have key : ∀ v : Int, (if ty.holds v then some (Value.int v) else none) = some (.int n) → ty.holds n = true := by
        intro v hv
        by_cases hh : ty.holds v = true
        · rw [ite_eq_left hh] at hv; cases hv; exact hh
        · rw [ite_eq_right hh] at hv; cases hv
      exact key _ hN
    · cases h
  | _ => cases h

/-- An integer that reads is a value its type admits. -/
theorem read_admits {m : Mem} {p : Value} {it : TbcCore.IntTy} {n : Int} (h : m.read p (.int it) = some (.int n)) :
    (MemTy.int it).admits (.int n) = true :=
  read_holds h

/-- A read through a value that is not a pointer is `none`. -/
theorem read_of_not_ptr (m : Mem) {p : Value} (h : ∀ b off t, p ≠ .ptr b off t) (ty : MemTy) : m.read p ty = none := by
  cases p with
  | ptr b off t => exact absurd rfl (h b off t)
  | _ => rfl

/-- A store writes a value of its type. -/
theorem store_admits {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    ty.admits v = true := by
  unfold Mem.store at h
  split at h
  · assumption
  · cases h

/-- What a store leaves: the block it writes, a copy of the old one up to permissions, with the
value put. -/
theorem store_ok {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    ∃ b off t a, p = .ptr b off t ∧ (m.blocks b).Same a ∧ off + ty.width ≤ (m.blocks b).size ∧
      (m.blocks b).alive = true ∧ m' = m.set b (a.put off ty v) := by
  unfold Mem.store at h
  split at h
  · cases p with
    | ptr b off t =>
      simp only [Mem.range] at h
      by_cases hr : (m.blocks b).alive = true ∧ off + ty.width ≤ (m.blocks b).size
      · rw [ite_eq_left hr] at h
        simp only [Res.ok_bind] at h
        cases ha : (m.blocks b).access t .write with
        | none => simp [ha, Res.ofOption] at h <;> cases h
        | some a =>
          simp only [ha, Res.ofOption, Res.ok_bind] at h
          cases h
          exact ⟨b, off, t, a, rfl, Blk.access_same ha, hr.2, hr.1, rfl⟩
      · rw [ite_eq_right hr] at h; cases h
    | _ => cases h
  · cases h

theorem read_store_same {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    m'.read p ty = some v := by
  have adm := store_admits h
  obtain ⟨b, off, t, a, rfl, ⟨h1, h2, -⟩, hs, hl, rfl⟩ := store_ok h
  simp [Mem.read, Mem.set, update, ← h1, ← h2, hs, hl, Blk.get_put_same _ _ _ _ adm]

theorem read_store_disjoint {m m' : Mem} {p q : Value} {ty ty' : MemTy} {v : Value}
    (h : m.store p ty v = .ok m')
    (disj : ∀ b off t off' t', p = .ptr b off t → q = .ptr b off' t' →
      off' + ty'.width ≤ off ∨ off + ty.width ≤ off') :
    m'.read q ty' = m.read q ty' := by
  obtain ⟨b, off, t, a, rfl, ⟨h1, h2, h3⟩, -, -, rfl⟩ := store_ok h
  cases q with
  | ptr b' off' t' =>
    by_cases e : b' = b
    · subst e
      have hg := Blk.get_put_disjoint a v (disj b' off t off' t' rfl rfl)
      have : a.get off' ty' = (m.blocks b').get off' ty' := Blk.get_of_bytes h3.symm _ _
      simp only [Mem.read, Mem.set_same, Blk.put_alive, Blk.put_size, hg, this, h1, h2]
    · exact read_set_other e _ _ _
  | _ => rfl

/-- A write through the root of a live block whose root is active is defined and keeps it active. -/
theorem Blk.access_root_write {a : Blk} (alive : a.alive = true) (root : a.perms 0 = some .active) :
    ∃ a', a.access 0 .write = some a' ∧ a.Same a' ∧ a'.perms 0 = some .active := by
  have h : ∃ a', a.access 0 .write = some a' := by
    unfold Blk.access
    rw [ite_eq_left alive, root]
    exact ⟨_, rfl⟩
  obtain ⟨a', ha⟩ := h
  refine ⟨a', ha, Blk.access_same ha, ?_⟩
  unfold Blk.access at ha
  rw [ite_eq_left alive, root] at ha
  simp only [Perm.child, Option.some.injEq] at ha
  subst ha
  simp

/-- A store through the root of a block whose root is active, in bounds, of a value of its type, is
defined: it writes the value, keeps the root active and changes no other block. -/
theorem store_root {m : Mem} {b off n : Nat} {ty : MemTy} {v : Value} (root : m.Root b n)
    (fits : off + ty.width ≤ n) (adm : ty.admits v = true) :
    ∃ m', m.store (.ptr b off 0) ty v = .ok m' ∧ m'.read (.ptr b off 0) ty = some v ∧ m'.Root b n ∧
      m'.next = m.next ∧ ∀ b', b' ≠ b → m'.blocks b' = m.blocks b' := by
  obtain ⟨al, sz, r0⟩ := root
  obtain ⟨a, ha, same, ra⟩ := Blk.access_root_write al r0
  have hs : m.store (.ptr b off 0) ty v = .ok (m.set b (a.put off ty v)) := by
    simp only [Mem.store, adm, ite_true, Mem.range, al, sz, fits, and_self, ite_true, Res.ok_bind, ha,
      Res.ofOption]
    rfl
  refine ⟨_, hs, read_store_same hs, ⟨?_, ?_, ?_⟩, rfl, fun b' ne => Mem.set_other _ _ ne⟩
  · simp only [Mem.set_same, Blk.put_alive]; exact same.1 ▸ al
  · simp only [Mem.set_same, Blk.put_size]; exact same.2.1 ▸ sz
  · simp only [Mem.set_same]; exact ra

/-- A load through a tag that may read finds what was stored. -/
theorem load_store_same {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m')
    (can : m'.CanRead p) : ∃ m'', m'.load p ty = .ok (m'', v) ∧ m''.read = m'.read :=
  (load_of_read (read_store_same h) can).imp fun _ h => ⟨h.1, h.2.1⟩

/-- A load disjoint from a store finds what was there before it. -/
theorem load_store_disjoint {m m' : Mem} {p q : Value} {ty ty' : MemTy} {v w : Value}
    (h : m.store p ty v = .ok m')
    (disj : ∀ b off t off' t', p = .ptr b off t → q = .ptr b off' t' →
      off' + ty'.width ≤ off ∨ off + ty.width ≤ off')
    (before : m.read q ty' = some w) (can : m'.CanRead q) :
    ∃ m'', m'.load q ty' = .ok (m'', w) ∧ m''.read = m'.read :=
  (load_of_read (by rw [read_store_disjoint h disj]; exact before) can).imp fun _ h => ⟨h.1, h.2.1⟩

theorem read_kill {m m' : Mem} {p : Value} {ty : MemTy} (h : m.kill p ty = .ok m') :
    m'.read p ty = none := by
  cases p with
  | ptr b off t =>
    simp only [Mem.kill, Mem.range] at h
    by_cases hr : (m.blocks b).alive = true ∧ off + ty.width ≤ (m.blocks b).size
    · rw [ite_eq_left hr] at h
      simp only [Res.ok_bind] at h
      cases hg : (m.blocks b).get off ty with
      | none => simp [hg, Res.ofOption] at h <;> cases h
      | some w =>
        simp only [hg, Res.ofOption, Res.ok_bind] at h
        cases ha : (m.blocks b).access t .write with
        | none => simp [ha] at h <;> cases h
        | some a =>
          simp only [ha, Res.ok_bind] at h
          cases h
          have := Blk.get_erase_self a off ty
          simp only [Mem.read, Mem.set_same, this, ite_self]
    · rw [ite_eq_right hr] at h; cases h
  | _ => simp [Mem.kill, Mem.range] at h

end TbcHeap
