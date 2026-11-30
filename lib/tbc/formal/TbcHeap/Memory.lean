import TbcCore.Semantics

/-!
# The memory of tbc-heap

tbc-heap is the core language the C++ of `telar::ds` lowers into, a conservative extension of
tbc-core that does not change it: it reuses tbc-core's integer types, operations, Tree Borrows
permissions and `Res`, and nothing tbc-core proves depends on it.

## What it models

- **Blocks.** Memory is a map from block ids to blocks. A block is a local of a frame or an
  allocation of the heap; it has a size in bytes, is alive or not, and holds typed cells.
- **Typed cells.** A cell lives at a byte offset and holds an integer of `bits` bits or a pointer of
  8 bytes. A store erases every cell it overlaps; a load needs an exact cell of the type it loads,
  else it is undefined behavior. That is stricter than C++ under `-fno-strict-aliasing`, on purpose:
  reading an `int` through a `char` or reading half a pointer is undefined here. It is a model of
  `-fno-strict-aliasing` only: with strict aliasing LLVM may reorder a store past another of a different
  type to the same bytes, which a later load here sees in order. The lowering rejects a unit compiled
  without the flag.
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
- **Externals** as semantics: `malloc`, `free`, `posix_memalign`, `memcpy`; see `Extern.run`.

## What it leaves out

Bytes (a load reinterpreting another type's cells), integer-to-pointer casts, alignment, `volatile`,
concurrency, protected tags, retags below the root, and every library function but the four
externals.

Gaps make it more permissive than C++, and the lowering must not rely on any:

- **Sub-object bounds.** An offset is bounded by the block, not by the array or sub-object the
  pointer came from: reading `s.b` through `(char*)&s.a + 4` is defined here, undefined in C++.
- **`const` objects.** A block has no mutability, so a store into an object defined `const` is
  defined here. tbc mitigates it: it rejects every cast that removes `const` outside `tbc::raw`
  (`tbc-const-cast`), so checked code has no pointer to write such an object through.
- **Alignment.** A pointer has no address, so an access through a misaligned one, undefined in C++,
  is defined here.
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
  accepts only a type whose constructor and destructor are trivial or, for a class a system header
  declares, the library's, whose bodies the unit does not have (`std::bad_alloc`'s, in libc++abi), and
  those are taken to have no effect.

The proofs about `ds` (`TbcHeap/Option.lean`, `TbcHeap/OptionInt.lean`, `TbcHeap/BoxInt.lean`, which
also reads the kind, size and permissions of a block `malloc` gives, `fresh_heap`, and `TbcHeap/VecInt.lean`,
`VecGrow.lean`, `VecPush.lean`) state and use memory only through the lemmas of this file, of
`TbcHeap/Write.lean` and the memory lemmas of `TbcHeap/Semantics.lean` (`read_*`, `load_*`, `store_*`,
`alloc_*`, `Root`, `Own`, `Fresh` and the frame lemmas), never through the definitions of `Mem.read`,
`Mem.alloc` or a block's cells, so that the cells may later become bytes without changing those proofs.
`memcpy_ok` in `TbcHeap/Exec.lean`, which states what `memcpy` reads after its copy, is the exception: it
reads the cells, and would change with them.

## What is trusted

That `tbc` lowers the C++ into this language faithfully; that Clang and LLVM compile the C++ as this
semantics runs it; and that libc's `malloc`, `free`, `posix_memalign` and `memcpy` do what `Extern.run`
says.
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

structure Blk where
  alive : Bool
  kind : BlockKind
  /-- In bytes. -/
  size : Nat
  /-- The cell that begins at each offset, if any. -/
  cells : Nat → Option (MemTy × Value)
  perms : Tag → Option Perm

/-- A fresh block: alive, every byte uninitialized, its root tag active. -/
def Blk.fresh (kind : BlockKind) (size : Nat) : Blk :=
  { alive := true, kind, size, cells := fun _ => none, perms := fun t => if t = 0 then some .active else none }

structure Mem where
  blocks : Nat → Blk
  /-- The next fresh block. -/
  next : Nat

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
  { blocks := fun _ => { alive := false, kind := .«local», size := 0, cells := fun _ => none, perms := fun _ => none },
    next := 0 }

theorem Mem.empty_fresh : Mem.empty.Fresh := fun _ _ => rfl

def Mem.alloc (m : Mem) (a : Blk) : Mem := { blocks := update m.blocks m.next a, next := m.next + 1 }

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

/-! ## Cells -/

/-- The value of the cell at `off` when it is one of type `ty`. -/
def Blk.get (a : Blk) (off : Nat) (ty : MemTy) : Option Value :=
  match a.cells off with
  | some (ty', v) => if ty' = ty then some v else none
  | none => none

/-- Whether a cell at `o` of type `ty` overlaps the bytes `[off, off + w)`. -/
abbrev overlaps (o : Nat) (ty : MemTy) (off w : Nat) : Prop := o < off + w ∧ off < o + ty.width

/-- The block with every cell overlapping `[off, off + w)` uninitialized. -/
def Blk.erase (a : Blk) (off w : Nat) : Blk :=
  { a with cells := fun o =>
      match a.cells o with
      | some (ty, v) => if overlaps o ty off w then none else some (ty, v)
      | none => none }

/-- The block with a cell of `ty` holding `v` at `off`, over what it overlaps. -/
def Blk.put (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : Blk :=
  let e := a.erase off ty.width
  { e with cells := update e.cells off (some (ty, v)) }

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

/-- The bytes `[doff, doff + n)` of `d` hold a copy of `[soff, soff + n)` of `s`: a source cell
inside the range is copied, one the range splits is uninitialized in the copy, and a destination cell
the range overlaps is erased. -/
def Blk.copyFrom (d : Blk) (doff : Nat) (s : Blk) (soff n : Nat) : Blk :=
  { d with cells := fun o =>
      if doff ≤ o ∧ o < doff + n then
        match s.cells (soff + (o - doff)) with
        | some (ty, v) => if o + ty.width ≤ doff + n then some (ty, v) else none
        | none => none
      else
        match d.cells o with
        | some (ty, v) => if overlaps o ty doff n then none else some (ty, v)
        | none => none }

inductive Extern where
  | malloc
  | free
  | posixMemalign
  | memcpy
  deriving DecidableEq, Repr, Inhabited

def Extern.ofName : String → Option Extern
  | "malloc" => some .malloc
  | "free" => some .free
  | "posix_memalign" => some .posixMemalign
  | "memcpy" => some .memcpy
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
  | _, _ => .ub

/-! ## Lemmas: every proof about memory goes through these -/

/-- Two blocks that hold the same: they differ at most in permissions. -/
def Blk.Same (a a' : Blk) : Prop := a.alive = a'.alive ∧ a.size = a'.size ∧ a.cells = a'.cells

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
    unfold Mem.read Mem.set update Blk.get
    by_cases e : b' = b
    · subst e; simp [h1, h2, h3]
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

theorem Blk.get_put_same (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : (a.put off ty v).get off ty = some v := by
  simp [Blk.put, Blk.get, update]

theorem Blk.get_put_disjoint (a : Blk) {off off' : Nat} {ty ty' : MemTy} (v : Value)
    (disj : off' + ty'.width ≤ off ∨ off + ty.width ≤ off') : (a.put off ty v).get off' ty' = a.get off' ty' := by
  have := ty.width_pos
  have := ty'.width_pos
  have ne : off' ≠ off := by omega
  simp only [Blk.put, Blk.erase, Blk.get, update, ne, ite_false]
  cases hc : a.cells off' with
  | none => rfl
  | some c =>
    obtain ⟨ty'', w⟩ := c
    simp only
    by_cases e : ty'' = ty'
    · subst e
      have : ¬ overlaps off' ty'' off ty.width := by unfold overlaps; omega
      rw [ite_eq_right this]
    · by_cases o : overlaps off' ty'' off ty.width
      · rw [ite_eq_left o]; simp [e]
      · rw [ite_eq_right o]

theorem Blk.get_erase_self (a : Blk) (off : Nat) (ty : MemTy) : (a.erase off ty.width).get off ty = none := by
  have := ty.width_pos
  simp only [Blk.erase, Blk.get]
  cases hc : a.cells off with
  | none => rfl
  | some c =>
    obtain ⟨ty', w⟩ := c
    have := ty'.width_pos
    have : overlaps off ty' off ty.width := by unfold overlaps; omega
    simp only [ite_eq_left this]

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
  obtain ⟨b, off, t, a, rfl, ⟨h1, h2, -⟩, hs, hl, rfl⟩ := store_ok h
  simp [Mem.read, Mem.set, update, ← h1, ← h2, hs, hl, Blk.get_put_same]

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
      have : a.get off' ty' = (m.blocks b').get off' ty' := by simp [Blk.get, h3]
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
