import TbcHeap.Exec
import TbcHeap.BoxInt
import TbcDs.Vec

/-!
# The lowered `ds::Vec<int, SystemAllocator>` against `TbcDs.Vec`

The theorems are about the functions `tbc-lint --emit-heap` lowers `ds::Vec<int, SystemAllocator>`
and what it calls to, as `TbcHeap/Lowered/DsInt.lean` holds them, which the test `tbc.heap` keeps equal
to the lowering of the current code.

The representation is `VecAt m pb off v l`: the `Vec` at `off` in block `pb`, which its caller reaches
through the root, holds `memory_` at `+0`, a pointer; `items_` at `+8`, null when the storage has no
capacity, else the start of a heap block of `4 * cap` bytes, apart from the `Vec`'s, reached only
through its root (`HeapArr`), whose slot `i` reads, as an `int`, the value the model's storage holds
there; `size_` at `+16` and `capacity_` at `+24`; `4 * cap` at most `PTRDIFF_MAX`; and `TbcDs`'s
`v.Rep l`.

Each triple is composed through `call_rule` from its callees'. This file proves `operator[] const` and
`atMut`, `backMut`, `deallocate`, `release` and the destructor, `pop`, `grownCapacity`, `relocate` and
`allocate`; `VecGrow.lean` proves `reallocate`; `VecPush.lean` proves `reserve`, `emplace<int>` and
`push`, and instantiates the public members over the lowered program (`*_program`).
-/

namespace TbcHeap.Lowered.VecInt

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free AllocPre AllocPost FreePre FreePost allocate_correct deallocate_correct
  Fits ptr_width)
open TbcHeap.Lowered.OptionInt (i32_width bool_width OptMut Disjoint)

/-! ## The representation -/

/-- Heap block `hb` holds the storage `r` of `int`s: alive, from the heap, of `4 * r.cap` bytes, reached
only through its root; a slot the storage holds a value in reads it, an `int`. -/
structure HeapArr (m : Mem) (hb : Nat) (r : TbcDs.Raw Int) : Prop where
  own : m.Own hb
  heap : (m.blocks hb).kind = .heap
  size : (m.blocks hb).size = 4 * r.cap
  slot : ∀ i x, i < r.cap → r.slot i = some x →
    m.read (.ptr hb (4 * i) 0) i32 = some (.int x) ∧ i32.admits (.int x) = true

/-- `items_` holds `it`: null when the storage has no capacity, or the start of a heap block, apart from
the `Vec`'s own `pb`, that holds it. -/
def Items (m : Mem) (pb : Nat) (it : Value) (r : TbcDs.Raw Int) : Prop :=
  (it = .null ∧ r.cap = 0) ∨ ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr m hb r

/-- The `ds::Vec<int, SystemAllocator>` at `off` of block `pb` is modeled by `v`, which holds `l`. -/
structure VecAt (m : Mem) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) : Prop where
  rep : v.Rep l
  root : ∃ n, m.Root pb n ∧ off + 32 ≤ n
  memory : ∃ q, m.read (.ptr pb off 0) .ptr = some q ∧ MemTy.ptr.admits q = true
  items : ∃ it, m.read (.ptr pb (off + 8) 0) .ptr = some it ∧ Items m pb it v.raw
  size : m.read (.ptr pb (off + 16) 0) u64 = some (.int v.size)
  cap : m.read (.ptr pb (off + 24) 0) u64 = some (.int v.raw.cap)
  bound : 4 * v.raw.cap ≤ ptrdiffMax

/-- The heap block the `Vec` owns, if any: the one `items_` points to. -/
def Owns (m : Mem) (pb off : Nat) (hb : Nat) : Prop := m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0)

theorem u64_width : u64.width = 8 := rfl

section Rep

variable {m m' : Mem} {pb off hb : Nat} {r : TbcDs.Raw Int} {v : TbcDs.Vec Int} {l : List Int}

theorem HeapArr.of_eq (h : HeapArr m hb r) (e : m'.blocks hb = m.blocks hb) : HeapArr m' hb r :=
  ⟨Mem.Own.of_block_eq e h.own, by rw [e]; exact h.heap, by rw [e]; exact h.size,
   fun i x lt hx => by rw [read_of_block_eq e]; exact h.slot i x lt hx⟩

/-- What a call's `Keeps` leaves of a heap block below it, apart from its object. -/
theorem HeapArr.of_keeps {N : Nat} {p : Value} {n : Nat} (h : HeapArr m hb r) (k : Keeps N m m' p n) (lt : hb < N)
    (ap : Apart p hb) : HeapArr m' hb r :=
  ⟨k.own hb lt h.own, by rw [k.kind hb lt]; exact h.heap, by
    have := (k.root hb _ lt h.own.root).2.1; rw [this]; exact h.size,
   fun i x lt' hx => by
    rw [k.read hb _ 0 i32 lt fun pb poff pt e => Or.inl (ap pb poff pt e)]; exact h.slot i x lt' hx⟩

theorem HeapArr.of_keepsOut {N : Nat} {rs : List (Value × Nat)} {own : Nat → Prop} (h : HeapArr m hb r)
    (k : KeepsOut N m m' rs own) (lt : hb < N) (no : ¬own hb) (ap : ∀ q ∈ rs, Apart q.1 hb) : HeapArr m' hb r :=
  ⟨k.owned hb lt no h.own, by rw [k.kind hb lt]; exact h.heap, by
    have := (k.root hb _ lt no h.own.root).2.1; rw [this]; exact h.size,
   fun i x lt' hx => by
    rw [k.read hb _ 0 i32 lt no fun q hq pb poff pt e => Or.inl (ap q hq pb poff pt e)]; exact h.slot i x lt' hx⟩

/-- A `Vec` whose 32 bytes read the same, whose block keeps its root, and whose storage, if any, is held
the same: the same `Vec`. -/
theorem VecAt.of_reads (h : VecAt m pb off v l)
    (rd : ∀ o ty, o + ty.width ≤ 32 → m'.read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty)
    (root : ∀ n, m.Root pb n → m'.Root pb n)
    (arr : ∀ hb, Owns m pb off hb → hb ≠ pb → HeapArr m hb v.raw → HeapArr m' hb v.raw) : VecAt m' pb off v l := by
  obtain ⟨n, rt, fits⟩ := h.root
  obtain ⟨q, rq, aq⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  refine ⟨h.rep, ⟨n, root n rt, fits⟩, ⟨q, by rw [← Nat.add_zero off, rd 0 .ptr (by decide)]; exact rq, aq⟩,
    ⟨it, by rw [rd 8 .ptr (by decide)]; exact ri, ?_⟩, by rw [rd 16 u64 (by decide)]; exact h.size,
    by rw [rd 24 u64 (by decide)]; exact h.cap, h.bound⟩
  rcases hi with ⟨e, c⟩ | ⟨hb, e, ne, ha⟩
  · exact Or.inl ⟨e, c⟩
  · subst e; exact Or.inr ⟨hb, rfl, ne, arr hb ri ne ha⟩

/-- The `Vec` in a memory whose block `pb` and storage block did not change. -/
theorem VecAt.of_eq (h : VecAt m pb off v l) (ep : m'.blocks pb = m.blocks pb)
    (eh : ∀ hb, Owns m pb off hb → m'.blocks hb = m.blocks hb) : VecAt m' pb off v l :=
  h.of_reads (fun _ _ _ => read_of_block_eq ep _ _ _) (fun _ r => Mem.Root.of_block_eq ep r)
    fun hb o _ ha => ha.of_eq (eh hb o)

/-- The storage block, if any, is below a fresh memory's next block. -/
theorem HeapArr.lt (h : HeapArr m hb r) (fresh : m.Fresh) : hb < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh hb le; rw [h.own.1] at this; cases this

/-- The `Vec`'s block is below a fresh memory's next block. -/
theorem VecAt.lt (h : VecAt m pb off v l) (fresh : m.Fresh) : pb < m.next := by
  obtain ⟨n, rt, -⟩ := h.root
  exact fresh.lt_of_canRead (rt.canRead off)

end Rep

/-! ## `tbc::raw<int>` -/

/-- What `tbc::raw(pointer)` needs: a fresh memory, and a pointer. -/
def RawPre (q : Value) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = [q] ∧ MemTy.ptr.admits q = true

/-- It returns the pointer, and touches nothing. -/
def RawPost (q : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = q ∧ Untouched m m'
  | _, _ => False

theorem raw_correct (P : Program) (q : Value) : Triple P rawFn (RawPre q) (RawPost q) := by
  intro orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : rawFn.accepts [q] = true := by simp [Func.accepts, rawFn, aq]
  have v0 : Val (m.allocLocals rawFn.locals [q]).1 (entry rawFn m) 0 (m.next + 0) .ptr q := enter_param rfl rfl
  have hrun : P.run orc 1 (rawFn.call m [q] k) =
      { mem := (m.allocLocals rawFn.locals [q]).1.release (entry rawFn m), made := k, stack := [],
        status := .ret (some q) } := by
    rw [enter_call k acc, run_one]; exact step_ret rfl rfl rfl v0.operand
  refine ⟨1, .ret (some q), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

/-! ## `std::numeric_limits<std::size_t>::max()` -/

/-- The largest `std::size_t`. -/
def sizeMax : Int := 2 ^ 64 - 1

/-- What a function of no arguments needs: a fresh memory. -/
def NoArgs (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = []

/-- It returns `std::size_t`'s largest value, and touches nothing. -/
def MaxPost (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int sizeMax ∧ Untouched m m'
  | _, _ => False

/-- libc++'s `__libcpp_numeric_limits<unsigned long, true>::max()`, which returns its `__max`, a constant
Clang reads as its value. -/
theorem max2_correct (P : Program) : Triple P maxFn_2 NoArgs MaxPost := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  have hrun : P.run orc 1 (maxFn_2.call m [] k) =
      { mem := (m.allocLocals maxFn_2.locals []).1.release (entry maxFn_2 m), made := k, stack := [],
        status := .ret (some (.int sizeMax)) } := by
    rw [enter_call k rfl, run_one]; exact step_ret rfl rfl rfl (operand_const _)
  refine ⟨1, .ret (some (.int sizeMax)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

/-- `std::numeric_limits<unsigned long>::max()`, which returns what the base's `max()` does. -/
theorem max_correct (P : Program) (found : P.find maxFn_2.name = some maxFn_2) : Triple P maxFn NoArgs MaxPost := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  let mE := (m.allocLocals maxFn.locals []).1
  let fr := entry maxFn m
  have nextE : mE.next = m.next + 1 := enter_next
  have h0 : fr.locals[0]? = some m.next := by simp [fr, entry, maxFn]
  have step1 := step_live (P := P) (o := orc) (m := mE) (k := k) (more := []) (fr := fr) (x := 0) (ty := u64) rfl h0 rfl
  have s1 := live_slot (m := mE) (fr := fr) (x := 0) (ty := u64) h0 rfl
  let m1 := (mE.endBlock m.next).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 0 mE.next }.next
  have fresh1 : m1.Fresh := ((enter_fresh fresh).endBlock _).alloc _
  have next1 : m1.next = m.next + 2 := by simp [m1, nextE]
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp [nextE]; omega), Mem.endBlock_other _ (by omega), enter_low lt]
  obtain ⟨n2, r2, m2, hp, ha⟩ := call_rule (o := orc) (s := { mem := m1, made := k, stack := [fr1], status := .running })
    (max2_correct P) rfl rfl rfl rfl found ⟨fresh1, rfl⟩
  cases r2 with
  | trap => exact hp.elim
  | unwind _ => exact hp.elim
  | ret rv =>
  cases rv with
  | none => exact hp.elim
  | some w =>
  obtain ⟨rfl, un⟩ := hp
  obtain ⟨k2, hs2⟩ := ha.ret_ex
  have s2 : Slot m2 fr1 0 mE.next u64 := s1.of_block_eq (un.low _ (by rw [next1, nextE]; omega))
  obtain ⟨m3, hw3, v3, o3, n3, f3, a3⟩ := s2.store (v := .int sizeMax) (by simp [MemTy.admits, TbcCore.IntTy.holds, sizeMax])
  have step3 : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some (.int sizeMax)) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } := step_resume_some rfl hw3
  have step4 : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some (.int sizeMax)) } :=
    step_ret rfl rfl rfl v3.next.operand
  have hrun : P.run orc (1 + n2 + 2) (maxFn.call m [] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some (.int sizeMax)) } := by
    rw [enter_call k rfl, run_add, run_add, run_one, step1, hs2, run_two, step3, step4]
  refine ⟨_, .ret (some (.int sizeMax)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have un2 := un.next
  rw [next1] at un2
  have c1 : Confined m.next m1 (fr.locals.set 0 mE.next) := (enter_confined fresh).live h0 _
  have c3 : Confined m.next m3 fr1.next.locals := ((c1.call (un.keeps .null 0) un.gone).of_alive a3)
  refine ⟨rfl, Untouched.release (fun b lt => ?_) (f3 un.fresh) (by rw [n3]; omega) c3
    (above_set enter_above (by rw [nextE]; omega))⟩
  rw [o3 b (by rw [nextE]; omega), un.low b (by rw [next1]; omega), low1 b lt]

/-! ## `Option<int>::Option()` -/

/-- What the constructor needs: a fresh memory, and `this`, through a tag that may write its 8 bytes. -/
def OptCtorPre (r : Value) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = [r] ∧ m.CanWrite r ∧ Fits m r 8

/-- The empty `Option`'s model. -/
def emptyOpt : TbcDs.Opt Int := { cell := none, full := false }

/-- It leaves an empty `Option`: `empty_` and `full_` stored, nothing else written. -/
def OptCtorPost (r : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => OptMut m' r emptyOpt none ∧ Writes m m' r 8
  | _, _ => False

theorem optCtor_correct (P : Program) (r : Value) : Triple P OptionFn (OptCtorPre r) (OptCtorPost r) := by
  intro orc m vs k ⟨fresh, hvs, w, fits⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := w.canRead.ptr
  have hlt : b < m.next := fresh.lt_of_canRead w.canRead
  have acc : OptionFn.accepts [.ptr b off t] = true := by simp [Func.accepts, OptionFn, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals OptionFn.locals [.ptr b off t]).1
  let fr := entry OptionFn m
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have bE : mE.blocks b = m.blocks b := enter_low hlt
  have wE : mE.CanWrite (.ptr b off t) := canWrite_of_block_eq bE w
  have fitsE : off + 8 ≤ (mE.blocks b).size := by rw [bE]; exact fits b off t rfl
  have off0 : mE.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := mE) (t := t) 0 wE.alive (by omega)
  obtain ⟨m1, hs1, w1, -, sz1, n1, o1⟩ := store_canWrite wE (ty := .int ⟨8, true⟩) (v := .int 0) (by simp [MemTy.width]; omega)
    (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v0.loc v0.own v0.read off0 hs1))
  have v01 : Val m1 fr.next 0 (N + 0) .ptr (.ptr b off t) := (v0.of_block_eq (o1 _ (by omega))).next
  have off4 : m1.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 w1.alive (by rw [sz1]; omega)
  obtain ⟨m2, hs2, w2, rf2, sz2, n2, o2⟩ := store_canWrite (w1.move (off + 4)) (ty := bool) (v := .int 0)
    (by rw [bool_width, sz1]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m2, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v01.loc v01.own v01.read off4 hs2))
  have step3 : P.step orc { mem := m2, made := k, stack := [fr.next.next], status := .running } =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none rfl rfl rfl
  have hrun : P.run orc 3 (OptionFn.call m [.ptr b off t] k) =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_three, step1, step2, step3]
  refine ⟨3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have above : ∀ b' ∈ fr.next.next.locals, N ≤ b' := enter_above
  have rel : ∀ b', b' < N → (m2.release fr.next.next).blocks b' = m2.blocks b' := fun b' lt => release_low above lt
  have fresh2 : m2.Fresh := ((enter_fresh fresh).store hs1).store hs2
  have hw := canWrite_of_block_eq (rel b hlt) (w2.move off)
  refine ⟨OptMut.empty ⟨rfl, rfl⟩ hw ?_, ⟨?_, hw, fresh2.release _, by rw [Mem.release_next, n2, n1, enter_next]; omega, ?_⟩⟩
  · rw [Value.shift, read_of_block_eq (rel b hlt)]; exact rf2
  · exact (((Keeps.of_blocks fun b' lt => enter_low lt).trans (Keeps.of_store hs1
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_store hs2
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [bool_width]; omega⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_blocks rel)
  · refine Confined.release (Confined.of_fresh fresh2 fun b' le lt => ?_)
    rw [n2, n1, enter_next] at lt
    simp [fr, entry, Frame.next, List.mem_range'_1]
    omega

/-! ## What a `Vec` keeps through loads -/

theorem VecAt.of_keepsAll {m m' : Mem} {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} (h : VecAt m pb off v l)
    (k : KeepsAll m.next m m') (fresh : m.Fresh) : VecAt m' pb off v l := by
  have plt := h.lt fresh
  refine h.of_reads (fun o ty _ => (k .null 0).read _ _ _ _ plt fun _ _ _ e => by cases e)
    (fun n r => (k .null 0).root _ _ plt r) fun hb _ _ ha =>
      ha.of_keeps (k .null 0) (ha.lt fresh) fun _ _ _ e => by cases e

/-- Arithmetic on block numbers, through the `next` of the memories `live` makes. -/
macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `operator[]` and `atMut` -/

/-- What `operator[](index)` and `atMut(index)` need: a fresh memory, `this` designating a `Vec` modeled
by `v`, holding `l`, and an index, a `std::size_t`. -/
def IndexPre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int i] ∧ VecAt m pb off v l ∧ i < 2 ^ 64

/-- On a return, `Vec.get` gives `x`, and the result points to slot `i` of the storage, which reads `x`;
on a trap, `Vec.get` traps. Either way the call only loads: the `Vec` is as it was. -/
def IndexPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some r), m' => ∃ x hb, v.get i = .ok x ∧ l[i]? = some x ∧ Owns m pb off hb ∧ r = .ptr hb (4 * i) 0 ∧
      m'.read r i32 = some (.int x) ∧ VecAt m' pb off v l ∧ Loads m m'
  | .trap, m' => v.get i = .trap ∧ VecAt m' pb off v l ∧ KeepsAll m.next m m'
  | _, _ => False

/-- The bound a `Vec`'s size and capacity keep. -/
theorem VecAt.size_lt {m : Mem} {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} (h : VecAt m pb off v l) :
    v.size ≤ v.raw.cap ∧ v.raw.cap < 2 ^ 61 := by
  have := h.bound
  have := h.rep.2.1
  simp [ptrdiffMax] at *
  omega

theorem lt_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .lt ⟨64, false⟩ a b = .ok (if a < b then 1 else 0) := by
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap]
  simp
  rw [Int.emod_eq_of_lt (by omega) (by omega), Int.emod_eq_of_lt (by omega) (by omega)]
  simp

theorem index_core (P : Program) (f : Func)
    (hl : f.locals = [.val .ptr, .val u64, .val bool, .val .ptr, .val .ptr]) (hp : f.params = 2)
    (hb : f.blocks = operator__Fn.blocks) (found : P.find rawFn.name = some rawFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) :
    Triple P f (IndexPre pb off v l i) (IndexPost pb off v l i) := by
  intro orc m vs k ⟨fresh, hvs, h, ilt⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : f.accepts [.ptr pb off 0, .int i] = true := by
    simp [Func.accepts, hl, hp, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals f.locals [.ptr pb off 0, .int i]).1
  let fr := entry f m
  have nextE : mE.next = m.next + 5 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param (by rw [hl]; rfl) rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int i) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, and `index < size_` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, hl]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, hb, operator__Fn]) h2 (by simp [fr, hl])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have s21 : Slot m1 fr1 2 mE.next bool := live_slot h2 (by simp [fr, hl])
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (m.next + 1) u64 (.int i) := v1.live (by decide) (by omega) (by omega)
  have rs1 : m1.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [I1.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
  have root1 : m1.Root pb n := I1.keeps.root pb n plt id root
  obtain ⟨m1', op1, hl1, -, nx1, -, -⟩ := operand_field v01.loc v01.own v01.read (root1.canRead off) rs1
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := (s21.of_load hl1).store (v := .int (if i < v.size then 1 else 0))
    (by split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, hb, operator__Fn]) (by simp)
      (exec_assign (rvalue_binop' v11.int (int_of_operand op1) (lt_eval ilt (by omega))) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (I1.load hl1).local_ (fun b lt => o2 b (by rw [nextE]; omega)) (f2 (I1.load hl1).fresh) a2 (by omega)
  let c : Int := if i < v.size then 1 else 0
  let fr3 := fr1.next.jump (if c = 0 then 1 else 2)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, hb, operator__Fn]) v22.next.int
  have hrun : ∀ j, P.run orc (3 + j) (f.call m [.ptr pb off 0, .int i] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  have fresh2 := I2.fresh
  have n2' : m2.next = m.next + 6 := by rw [n2, nx1]; simp [m1, nextE]
  by_cases lt : i < v.size
  · -- `index < size_`: the storage is a heap block.
    have c1 : c = 1 := by simp [c, lt]
    obtain ⟨it, ri, hi⟩ := h.items
    obtain ⟨hb', rfl, hne, ha⟩ : ∃ hb', it = .ptr hb' 0 0 ∧ hb' ≠ pb ∧ HeapArr m hb' v.raw := by
      rcases hi with ⟨-, c0⟩ | hi
      · omega
      · exact hi
    have hlt := ha.lt fresh
    -- `live 3`, and `tbc::raw(items_)` into it.
    have e3 : fr3 = fr1.next.jump 2 := by simp [fr3, c1]
    have h3 : fr3.locals[3]? = some (m.next + 3) := by simp [fr3, fr1, fr, hl]
    have step4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr3) (m := m2) (ty := .ptr)
      (by simp [fr3, c1, fr1, fr, hb, operator__Fn]) h3 (by simp [fr3, fr1, fr, hl])
    let m4 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let fr4 : Frame := { fr3 with locals := fr3.locals.set 3 m2.next }.next
    have I4 : Inv [] (fun _ => False) m m4 fr4.locals := I2.live h3 _
    have s34 : Slot m4 fr4 3 m2.next .ptr := live_slot h3 (by simp [fr3, fr1, fr, hl])
    have v04 : Val m4 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v01.of_load hl1).of_block_eq (o2 _ (by rw [nextE]; omega))).next.jump _).live (by decide) (by omega) (by omega)
    have v14 : Val m4 fr4 1 (m.next + 1) u64 (.int i) :=
      (((v11.of_load hl1).of_block_eq (o2 _ (by rw [nextE]; omega))).next.jump _).live (by decide) (by omega) (by omega)
    have ri4 : m4.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb' 0 0) := by
      rw [I4.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ri
    obtain ⟨m4', op4, hl4, -, nx4, -, -⟩ :=
      operand_field v04.loc v04.own v04.read ((I4.keeps.root pb n plt id root).canRead off) ri4
    have I4' := I4.load hl4
    have eval4 : m4.operands fr4 [.copy (.«at» 0 8 .ptr)] = .ok (m4', [.ptr hb' 0 0]) := by
      simp only [Mem.operands, op4, Res.ok_bind, Res.pure_eq]
    obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := { mem := m4, made := k, stack := [fr4], status := .running })
      (dest := some (.var 3)) (raw_correct P (.ptr hb' 0 0)) rfl rfl (by simp [fr4, fr3, c1, fr1, fr, hb, operator__Fn, rawFn])
      eval4 found
      ⟨I4'.fresh, rfl, rfl⟩
    cases r5 with
    | trap => exact hp5.elim
    | unwind _ => exact hp5.elim
    | ret rv =>
    cases rv with
    | none => exact hp5.elim
    | some w =>
    obtain ⟨rfl, un5⟩ := hp5
    obtain ⟨k5, hs5⟩ := ha5.ret_ex
    have n4 : m4.next = m.next + 7 := by simp [m4, n2']
    have I5 : Inv [] (fun _ => False) m m5 fr4.locals :=
      I4'.call (KeepsOut.of_eq fun b lt => un5.low b (by rw [nx4]; omega)) un5.gone un5.fresh un5.next
    obtain ⟨m6, hw6, v36, o6, n6, f6, a6⟩ :=
      ((s34.of_load hl4).of_block_eq (un5.low _ (by rw [nx4, n2']; omega))).store (v := .ptr hb' 0 0) rfl
    have stepR5 : P.step orc { mem := m5, made := k5, stack := [fr4], status := .ret (some (.ptr hb' 0 0)) } =
        { mem := m6, made := k5, stack := [fr4.next], status := .running } :=
      step_resume_some (g := rawFn.name) (args := [.copy (.«at» 0 8 .ptr)])
        (by simp [fr4, fr3, c1, fr1, fr, hb, operator__Fn, rawFn]) hw6
    have I6 : Inv [] (fun _ => False) m m6 fr4.locals :=
      I5.local_ (fun b lt => o6 b (by rw [n2']; omega)) (f6 I5.fresh) a6 (by omega)
    -- `live 4`, `items_ + index` into it, returned.
    let fr6 := fr4.next
    have h4 : fr6.locals[4]? = some (m.next + 4) := by simp [fr6, fr4, fr3, fr1, fr, hl]
    have step6 := step_live (P := P) (o := orc) (k := k5) (more := []) (fr := fr6) (m := m6) (ty := .ptr)
      (by simp [fr6, fr4, fr3, c1, fr1, fr, hb, operator__Fn]) h4 (by simp [fr6, fr4, fr3, fr1, fr, hl])
    let m7 := (m6.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let fr7 : Frame := { fr6 with locals := fr6.locals.set 4 m6.next }.next
    have n6' : m6.next ≥ m.next + 7 := by rw [n6]; have := un5.next; rw [nx4, n4] at this; omega
    have I7 : Inv [] (fun _ => False) m m7 fr7.locals := I6.live h4 _
    have s47 : Slot m7 fr7 4 m6.next .ptr := live_slot h4 (by simp [fr6, fr4, fr3, fr1, fr, hl])
    have v37 : Val m7 fr7 3 m2.next .ptr (.ptr hb' 0 0) := v36.next.live (by decide) (by rw [n2']; omega) (by omega)
    have v17 : Val m7 fr7 1 (m.next + 1) u64 (.int i) :=
      ((((v14.of_load hl4).of_block_eq (un5.low _ (by rw [nx4]; omega))).of_block_eq (o6 _ (by rw [n2']; omega))).next).live
        (by decide) (by omega) (by omega)
    have ha7 : HeapArr m7 hb' v.raw := ha.of_keepsOut I7.keeps hlt id (by simp)
    have off7 : m7.offset (.ptr hb' 0 0) (i : Int) 4 = .ok (.ptr hb' (0 + i * 4) 0) :=
      offset_scaled i 4 ha7.own.1 (by rw [ha7.size]; omega)
    obtain ⟨m8, hw8, v48, o8, n8, f8, a8⟩ := s47.store (v := .ptr hb' (0 + i * 4) 0) rfl
    have step7 : P.step orc { mem := m7, made := k5, stack := [fr7], status := .running } =
        { mem := m8, made := k5, stack := [fr7.next], status := .running } :=
      step_stmt (by simp [fr7, fr6, fr4, fr3, c1, fr1, fr, hb, operator__Fn]) (by simp)
        (exec_assign (rvalue_offset' v37.operand v17.int off7) hw8)
    have I8 : Inv [] (fun _ => False) m m8 fr7.locals :=
      I7.local_ (fun b lt => o8 b (by omega)) (f8 I7.fresh) a8 (by omega)
    have step8 : P.step orc { mem := m8, made := k5, stack := [fr7.next], status := .running } =
        { mem := m8.release fr7.next, made := k5, stack := [], status := .ret (some (.ptr hb' (0 + i * 4) 0)) } :=
      step_ret' (by simp [fr7, fr6, fr4, fr3, c1, fr1, fr, hb, operator__Fn]) v48.next.operand
    have hrunR : P.run orc (3 + (1 + (n5 + (1 + (1 + 2))))) (f.call m [.ptr pb off 0, .int i] k) =
        { mem := m8.release fr7.next, made := k5, stack := [], status := .ret (some (.ptr hb' (0 + i * 4) 0)) } := by
      rw [hrun, run_add, run_one, step4, run_add, hs5, run_add, run_one, stepR5, run_add, run_one, step6,
        run_two, step7, step8]
    refine ⟨_, .ret (some (.ptr hb' (0 + i * 4) 0)), by rw [hrunR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I8.release (fr := fr7.next) rfl
    have ka := kF.all
    obtain ⟨x, gx, lx⟩ := (TbcDs.Vec.get_rep h.rep i).1 (by rw [← h.rep.1]; exact lt)
    have sx : v.raw.slot i = some x := by rw [h.rep.2.2 i]; exact lx
    refine ⟨x, hb', gx, lx, ri, by congr 1; omega, ?_, h.of_keepsAll ka fresh, Loads.of_all ka freshF nextF deadF⟩
    rw [show (0 + i * 4) = 4 * i by omega, (ka .null 0).read _ _ _ _ hlt fun _ _ _ e => by cases e]
    exact (ha.slot i x (by omega) sx).1
  · -- `index >= size_`: `TELAR_CHECK` traps.
    have c0 : c = 0 := by simp [c, lt]
    have hT : P.run orc 4 (f.call m [.ptr pb off 0, .int i] k) =
        { mem := m2, made := k, stack := [fr3], status := .trap } := by
      rw [show 4 = 3 + 1 from rfl, hrun, run_one]
      exact step_trap' (r := "telar check: index < size_") (by simp [fr3, c0, fr1, fr, hb, operator__Fn])
    refine ⟨4, .trap, by rw [hT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hT]
    have ka := I2.keeps.all
    exact ⟨(TbcDs.Vec.get_rep h.rep i).2 (by rw [← h.rep.1]; omega), h.of_keepsAll ka fresh, ka⟩


theorem index_correct (P : Program) (found : P.find rawFn.name = some rawFn) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) (i : Nat) : Triple P operator__Fn (IndexPre pb off v l i) (IndexPost pb off v l i) :=
  index_core P operator__Fn rfl rfl rfl found pb off v l i

theorem atMut_correct (P : Program) (found : P.find rawFn.name = some rawFn) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) (i : Nat) : Triple P atMutFn (IndexPre pb off v l i) (IndexPost pb off v l i) :=
  index_core P atMutFn rfl rfl rfl found pb off v l i

/-! ## `backMut` -/

/-- What `backMut()` needs: a fresh memory and `this` designating a `Vec`. -/
def VecPre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0] ∧ VecAt m pb off v l

/-- On a return, the `Vec` is not empty, and the result points to its last slot; on a trap, it is
empty. Either way the call only loads. -/
def BackPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => 0 < v.size ∧ ∃ hb, Owns m pb off hb ∧ r = .ptr hb (4 * (v.size - 1)) 0 ∧
      VecAt m' pb off v l ∧ Loads m m'
  | .trap, m' => v.size = 0 ∧ VecAt m' pb off v l ∧ KeepsAll m.next m m'
  | _, _ => False

theorem ne_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .ne ⟨64, false⟩ a b = .ok (if a = b then 0 else 1) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  by_cases h : a = b
  · subst h; simp
  · rw [ite_eq_right (by omega), ite_eq_right h]

theorem sub_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b ≤ a) :
    TbcCore.BinOp.eval .sub ⟨64, false⟩ a b = .ok ((a - b : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  have e3 : ((a : Int) - b) % 2 ^ 64 = ((a - b : Nat) : Int) := by rw [Int.emod_eq_of_lt (by omega) (by omega)]; omega
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2, e3]

theorem wrap64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : TbcCore.IntTy).wrap a = a := by
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false]
  exact Int.emod_eq_of_lt (by omega) (by omega)

theorem backMut_correct (P : Program) (found : P.find rawFn.name = some rawFn) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) : Triple P backMutFn (VecPre pb off v l) (BackPost pb off v l) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : backMutFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, backMutFn, MemTy.admits]
  let mE := (m.allocLocals backMutFn.locals [.ptr pb off 0]).1
  let fr := entry backMutFn m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `0` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, backMutFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, backMutFn]) h1 (by simp [fr, backMutFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by omega) (by omega)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (live_slot h1 (by simp [fr, backMutFn]) : Slot m1 fr1 1 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, backMutFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) (wrap64 (a := 0) (by omega))) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  have v02 : Val m2 fr1.next 0 (m.next + 0) .ptr (.ptr pb off 0) := (v01.of_block_eq (o2 _ (by nx))).next
  -- `live 2`, `size_ != 0` into it.
  let fr2 := fr1.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr1, fr, backMutFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := bool)
    (by simp [fr2, fr1, fr, backMutFn]) h2 (by simp [fr2, fr1, fr, backMutFn])
  let m3 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have n2' : m2.next = m.next + 8 := by rw [n2]; simp [nextE]
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr pb off 0) := v02.live (by decide) (by omega) (by omega)
  have v13 : Val m3 fr3 1 mE.next u64 (.int 0) := v12.next.live (by decide) (by nx) (by omega)
  have rs3 : m3.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [I3.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
  obtain ⟨m3', op3, hl3, -, nx3, -, -⟩ :=
    operand_field v03.loc v03.own v03.read ((I3.keeps.root pb n plt id root).canRead off) rs3
  let c : Int := if v.size = 0 then 0 else 1
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ :=
    ((live_slot h2 (by simp [fr2, fr1, fr, backMutFn]) : Slot m3 fr3 2 m2.next bool).of_load hl3).store (v := .int c)
      (by simp only [c]; split <;> rfl)
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, backMutFn]) (by simp)
      (exec_assign (rvalue_binop' (int_of_operand op3) (v13.of_load hl3).int (ne_eval (b := 0) (by omega) (by omega))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    (I3.load hl3).local_ (fun b lt => o4 b (by omega)) (f4 (I3.load hl3).fresh) a4 (by omega)
  let fr5 := fr3.next.jump (if c = 0 then 1 else 2)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    step_branch' (by simp [fr3, fr2, fr1, fr, backMutFn]) v24.next.int
  have hrun : ∀ j, P.run orc (5 + j) (backMutFn.call m [.ptr pb off 0] k) =
      P.run orc j { mem := m4, made := k, stack := [fr5], status := .running } := by
    intro j
    rw [enter_call k acc, show 5 + j = 1 + (1 + (1 + (1 + (1 + j)))) by omega, run_add, run_one, step1, run_add, run_one,
      step2, run_add, run_one, step3, run_add, run_one, step4, run_add, run_one, step5]
  have n4' : m4.next = m.next + 9 := by rw [n4, nx3]; simp [m3, n2']
  by_cases z : v.size = 0
  · have c0 : c = 0 := by simp [c, z]
    have hT : P.run orc 6 (backMutFn.call m [.ptr pb off 0] k) =
        { mem := m4, made := k, stack := [fr5], status := .trap } := by
      rw [show 6 = 5 + 1 from rfl, hrun, run_one]
      exact step_trap' (r := "telar check: size_ != 0") (by simp [fr5, c0, fr3, fr2, fr1, fr, backMutFn])
    refine ⟨6, .trap, by rw [hT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hT]
    have ka := I4.keeps.all
    exact ⟨z, h.of_keepsAll ka fresh, ka⟩
  · have c1 : c = 1 := by simp [c, z]
    obtain ⟨it, ri, hi⟩ := h.items
    obtain ⟨hb', rfl, hne, ha⟩ : ∃ hb', it = .ptr hb' 0 0 ∧ hb' ≠ pb ∧ HeapArr m hb' v.raw := by
      rcases hi with ⟨-, c0⟩ | hi
      · omega
      · exact hi
    have hlt := ha.lt fresh
    -- `live 3`, `tbc::raw(items_)` into it.
    have h3 : fr5.locals[3]? = some (m.next + 3) := by simp [fr5, fr3, fr2, fr1, fr, backMutFn]
    have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m4) (ty := .ptr)
      (by simp [fr5, c1, fr3, fr2, fr1, fr, backMutFn]) h3 (by simp [fr5, fr3, fr2, fr1, fr, backMutFn])
    let m6 := (m4.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m6 : m6.next = m4.next + 1 := by simp [m6]
    let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m4.next }.next
    have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I4.live h3 _
    have v06 : Val m6 fr6 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v03.of_load hl3).of_block_eq (o4 _ (by omega))).next.jump _).live (by decide) (by omega) (by omega)
    have ri6 : m6.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb' 0 0) := by
      rw [I6.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ri
    obtain ⟨m6', op6, hl6, -, nx6, -, -⟩ :=
      operand_field v06.loc v06.own v06.read ((I6.keeps.root pb n plt id root).canRead off) ri6
    have eval6 : m6.operands fr6 [.copy (.«at» 0 8 .ptr)] = .ok (m6', [.ptr hb' 0 0]) := by
      simp only [Mem.operands, op6, Res.ok_bind, Res.pure_eq]
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := { mem := m6, made := k, stack := [fr6], status := .running })
      (dest := some (.var 3)) (raw_correct P (.ptr hb' 0 0)) rfl rfl
      (by simp [fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn, rawFn]) eval6 found ⟨(I6.load hl6).fresh, rfl, rfl⟩
    cases r7 with
    | trap => exact hp7.elim
    | unwind _ => exact hp7.elim
    | ret rv =>
    cases rv with
    | none => exact hp7.elim
    | some w =>
    obtain ⟨rfl, un7⟩ := hp7
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have n6 : m6.next = m.next + 10 := by simp [m6, n4']
    have I7 : Inv [] (fun _ => False) m m7 fr6.locals :=
      (I6.load hl6).call (KeepsOut.of_eq fun b lt => un7.low b (by nx)) un7.gone un7.fresh un7.next
    obtain ⟨m8, hw8, v38, o8, n8, f8, a8⟩ :=
      (((live_slot h3 (by simp [fr5, fr3, fr2, fr1, fr, backMutFn]) : Slot m6 fr6 3 m4.next .ptr).of_load hl6).of_block_eq
        (un7.low _ (by nx))).store (v := .ptr hb' 0 0) rfl
    have stepR7 : P.step orc { mem := m7, made := k7, stack := [fr6], status := .ret (some (.ptr hb' 0 0)) } =
        { mem := m8, made := k7, stack := [fr6.next], status := .running } :=
      step_resume_some (g := rawFn.name) (args := [.copy (.«at» 0 8 .ptr)])
        (by simp [fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn, rawFn]) hw8
    have n7' : m7.next ≥ m.next + 10 := by have := un7.next; rw [nx6, n6] at this; omega
    have I8 : Inv [] (fun _ => False) m m8 fr6.locals :=
      I7.local_ (fun b lt => o8 b (by nx)) (f8 I7.fresh) a8 (Nat.le_of_eq n8.symm)
    have v08 : Val m8 fr6.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((((v06.of_load hl6).of_block_eq (un7.low _ (by nx))).of_block_eq
        (o8 _ (by nx)))).next
    -- `live 4`, `1` into it.
    let fr8 := fr6.next
    have h4 : fr8.locals[4]? = some (m.next + 4) := by simp [fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn]
    have step9 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr8) (m := m8) (ty := u64)
      (by simp [fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn]) h4 (by simp [fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn])
    let m9 := (m8.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
    have e_m9 : m9.next = m8.next + 1 := by simp [m9]
    let fr9 : Frame := { fr8 with locals := fr8.locals.set 4 m8.next }.next
    have I9 : Inv [] (fun _ => False) m m9 fr9.locals := I8.live h4 _
    obtain ⟨m10, hw10, v410, o10, n10, f10, a10⟩ :=
      (live_slot h4 (by simp [fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn]) : Slot m9 fr9 4 m8.next u64).store
        (v := .int 1) rfl
    have step10 : P.step orc { mem := m9, made := k7, stack := [fr9], status := .running } =
        { mem := m10, made := k7, stack := [fr9.next], status := .running } :=
      step_stmt (by simp [fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn]) (by simp)
        (exec_assign (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by omega))) hw10)
    have I10 : Inv [] (fun _ => False) m m10 fr9.locals :=
      I9.local_ (fun b lt => o10 b (by nx)) (f10 I9.fresh) a10 (Nat.le_of_eq n10.symm)
    have v010 : Val m10 fr9.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((v08.live (by decide) (by omega) (by nx)).of_block_eq (o10 _ (by nx))).next
    have v310 : Val m10 fr9.next 3 m4.next .ptr (.ptr hb' 0 0) :=
      ((v38.next.live (by decide) (by nx) (by nx)).of_block_eq
        (o10 _ (by nx))).next
    -- `live 5`, `size_ - 1` into it.
    let fr10 := fr9.next
    have h5 : fr10.locals[5]? = some (m.next + 5) := by simp [fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn]
    have step11 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr10) (m := m10) (ty := u64)
      (by simp [fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn]) h5
      (by simp [fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn])
    let m11 := (m10.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
    have e_m11 : m11.next = m10.next + 1 := by simp [m11]
    let fr11 : Frame := { fr10 with locals := fr10.locals.set 5 m10.next }.next
    have I11 : Inv [] (fun _ => False) m m11 fr11.locals := I10.live h5 _
    have v011 : Val m11 fr11 0 (m.next + 0) .ptr (.ptr pb off 0) := v010.live (by decide) (by omega) (by nx)
    have v311 : Val m11 fr11 3 m4.next .ptr (.ptr hb' 0 0) := v310.live (by decide) (by nx)
      (by nx)
    have v411 : Val m11 fr11 4 m8.next u64 (.int 1) := v410.next.live (by decide) (by omega) (by nx)
    have rs11 : m11.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
      rw [I11.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
    obtain ⟨m11', op11, hl11, -, nx11, -, -⟩ :=
      operand_field v011.loc v011.own v011.read ((I11.keeps.root pb n plt id root).canRead off) rs11
    obtain ⟨m12, hw12, v512, o12, n12, f12, a12⟩ :=
      ((live_slot h5 (by simp [fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn]) :
        Slot m11 fr11 5 m10.next u64).of_load hl11).store (v := .int ((v.size - 1 : Nat) : Int)) (by
          simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step12 : P.step orc { mem := m11, made := k7, stack := [fr11], status := .running } =
        { mem := m12, made := k7, stack := [fr11.next], status := .running } :=
      step_stmt (by simp [fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn]) (by simp)
        (exec_assign (rvalue_binop' (int_of_operand op11) (v411.of_load hl11).int (sub_eval (b := 1) (by omega) (by omega)))
          hw12)
    have I12 : Inv [] (fun _ => False) m m12 fr11.locals :=
      (I11.load hl11).local_ (fun b lt => o12 b (by nx)) (f12 (I11.load hl11).fresh) a12
        (Nat.le_of_eq n12.symm)
    have v312 : Val m12 fr11.next 3 m4.next .ptr (.ptr hb' 0 0) :=
      ((v311.of_load hl11).of_block_eq (o12 _ (by nx))).next
    -- `live 6`, `items + (size_ - 1)` into it, returned.
    let fr12 := fr11.next
    have h6 : fr12.locals[6]? = some (m.next + 6) := by
      simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn]
    have step13 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr12) (m := m12) (ty := .ptr)
      (by simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn]) h6
      (by simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn])
    let m13 := (m12.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m13 : m13.next = m12.next + 1 := by simp [m13]
    let fr13 : Frame := { fr12 with locals := fr12.locals.set 6 m12.next }.next
    have I13 : Inv [] (fun _ => False) m m13 fr13.locals := I12.live h6 _
    have v313 : Val m13 fr13 3 m4.next .ptr (.ptr hb' 0 0) := v312.live (by decide) (by nx)
      (by nx)
    have v513 : Val m13 fr13 5 m10.next u64 (.int ((v.size - 1 : Nat) : Int)) :=
      v512.next.live (by decide) (by nx) (by nx)
    have ha13 : HeapArr m13 hb' v.raw := ha.of_keepsOut I13.keeps hlt id (by simp)
    have off13 : m13.offset (.ptr hb' 0 0) ((v.size - 1 : Nat) : Int) 4 = .ok (.ptr hb' (0 + (v.size - 1) * 4) 0) :=
      offset_scaled _ 4 ha13.own.1 (by rw [ha13.size]; omega)
    obtain ⟨m14, hw14, v614, o14, n14, f14, a14⟩ :=
      (live_slot h6 (by simp [fr12, fr11, fr10, fr9, fr8, fr6, fr5, fr3, fr2, fr1, fr, backMutFn]) :
        Slot m13 fr13 6 m12.next .ptr).store (v := .ptr hb' (0 + (v.size - 1) * 4) 0) rfl
    have step14 : P.step orc { mem := m13, made := k7, stack := [fr13], status := .running } =
        { mem := m14, made := k7, stack := [fr13.next], status := .running } :=
      step_stmt (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn]) (by simp)
        (exec_assign (rvalue_offset' v313.operand v513.int off13) hw14)
    have I14 : Inv [] (fun _ => False) m m14 fr13.locals :=
      I13.local_ (fun b lt => o14 b (by nx)) (f14 I13.fresh) a14
        (Nat.le_of_eq n14.symm)
    have step15 : P.step orc { mem := m14, made := k7, stack := [fr13.next], status := .running } =
        { mem := m14.release fr13.next, made := k7, stack := [],
          status := .ret (some (.ptr hb' (0 + (v.size - 1) * 4) 0)) } :=
      step_ret' (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr6, fr5, c1, fr3, fr2, fr1, fr, backMutFn])
        v614.next.operand
    have hrunR : P.run orc (5 + (1 + (n7 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + 1)))))))))) (backMutFn.call m [.ptr pb off 0] k) =
        { mem := m14.release fr13.next, made := k7, stack := [],
          status := .ret (some (.ptr hb' (0 + (v.size - 1) * 4) 0)) } := by
      rw [hrun, run_add, run_one, step6, run_add, hs7, run_add, run_one, stepR7, run_add, run_one, step9, run_add, run_one,
        step10, run_add, run_one, step11, run_add, run_one, step12, run_add, run_one, step13, run_two, step14, step15]
    refine ⟨_, .ret (some (.ptr hb' (0 + (v.size - 1) * 4) 0)), by rw [hrunR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I14.release (fr := fr13.next) rfl
    have ka := kF.all
    exact ⟨by omega, hb', ri, by rw [show 0 + (v.size - 1) * 4 = 4 * (v.size - 1) by omega],
      h.of_keepsAll ka fresh, Loads.of_all ka freshF nextF deadF⟩

/-! ## `Vec::deallocate` -/

theorem mul_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) (hab : a * b < 2 ^ 64) :
    TbcCore.BinOp.eval .mul ⟨64, false⟩ a b = .ok ((a * b : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  have e3 : ((a : Int) * b) % 2 ^ 64 = ((a * b : Nat) : Int) := by
    rw [← Int.natCast_mul]; exact Int.emod_eq_of_lt (Int.natCast_nonneg _) (by omega)
  simp only [TbcCore.BinOp.eval]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2, e3]

/-- A product that may wrap: below `2 ^ 64` either way. -/
theorem mul_eval' {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    ∃ r : Nat, TbcCore.BinOp.eval .mul ⟨64, false⟩ a b = .ok (r : Int) ∧ r < 2 ^ 64 ∧ (a * b < 2 ^ 64 → r = a * b) := by
  refine ⟨(a * b) % 2 ^ 64, ?_, Nat.mod_lt _ (by decide), fun h => Nat.mod_eq_of_lt h⟩
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  rw [← Int.natCast_mul]
  congr 1

/-- Null, or the start of a live heap block through a tag that may write it, as `allocate` gives. -/
def Freeable (m : Mem) (s : Value) : Prop :=
  s = .null ∨ ∃ hb t, s = .ptr hb 0 t ∧ (m.blocks hb).kind = .heap ∧ m.CanWrite s

/-- `s` points into block `b`. -/
def Gone (s : Value) (b : Nat) : Prop := ∃ off t, s = .ptr b off t

/-- What `deallocate(storage, count)` needs: a fresh memory; `this`, whose `memory_` the static call
reads, in a block its root may read; `storage` null or the start of a heap block apart from `this`'s;
and a count, a `std::size_t`. -/
def DeallocPre (pb off : Nat) (s : Value) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, s, .int c] ∧ (∃ n, m.Root pb n ∧ off + 8 ≤ n) ∧
    (∃ q, m.read (.ptr pb off 0) .ptr = some q ∧ MemTy.ptr.admits q = true) ∧ c < 2 ^ 64 ∧ Freeable m s ∧
    ∀ hb t, s = .ptr hb 0 t → hb ≠ pb

/-- It frees the storage, if any, and changes nothing else below the call but permissions; it neither
traps nor throws. -/
def DeallocPost (s : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => KeepsOut m.next m m' [] (Gone s) ∧ (∀ b, Gone s b → (m'.blocks b).alive = false) ∧ m'.Fresh ∧
      m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- What `free`'s semantics leaves, as the caller's frame sees it. -/
theorem Free.out {m m' : Mem} {s : Value} (h : Free m m' s) : KeepsOut m.next m m' [] (Gone s) := by
  refine KeepsOut.of_blocks (fun b lt ng => h.low b lt fun pb poff pt e e' => ng ⟨poff, pt, e' ▸ e⟩) h.kind
    fun b lt d => ?_
  by_cases g : Gone s b
  · obtain ⟨off, t, e⟩ := g
    exact h.freed b off t e
  · rw [h.low b lt fun pb poff pt e e' => g ⟨poff, pt, e' ▸ e⟩]; exact d

theorem dealloc_correct (P : Program) (nf : P.find "free" = none)
    (found : P.find deallocateFn_2.name = some deallocateFn_2) (pb off : Nat) (s : Value) (c : Nat) :
    Triple P deallocateFn (DeallocPre pb off s c) (DeallocPost s) := by
  intro orc m vs k ⟨fresh, hvs, ⟨n, root, fits⟩, ⟨q, rq, adq⟩, clt, hs, hne⟩
  subst hvs
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have adm : MemTy.ptr.admits s = true := by rcases hs with rfl | ⟨hb, t, rfl, -⟩ <;> rfl
  have acc : deallocateFn.accepts [.ptr pb off 0, s, .int c] = true := by
    simp only [Func.accepts, deallocateFn]
    simp [adm]
    simp [MemTy.admits, TbcCore.IntTy.holds]
    omega
  let mE := (m.allocLocals deallocateFn.locals [.ptr pb off 0, s, .int c]).1
  let fr := entry deallocateFn m
  have nextE : mE.next = m.next + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr s := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 3`, `storage != nullptr` into it.
  have h3 : fr.locals[3]? = some (m.next + 3) := by simp [fr, deallocateFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, deallocateFn]) h3 (by simp [fr, deallocateFn])
  let m1 := (mE.endBlock (m.next + 3)).alloc (Blk.fresh .«local» bool.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h3 _
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp; omega), Mem.endBlock_other _ (by omega), enter_low lt]
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (m.next + 1) .ptr s := v1.live (by decide) (by omega) (by omega)
  have v21 : Val m1 fr1 2 (m.next + 2) u64 (.int c) := v2.live (by decide) (by omega) (by omega)
  let d : Int := if s = .null then 0 else 1
  have hc : m1.ptrCmp .ne s .null = .ok d := by
    rcases hs with rfl | ⟨hb, t, rfl, -, w⟩
    · rfl
    · have al : (m1.blocks hb).alive = true := by
        rw [low1 _ (fresh.lt_of_canRead w.canRead)]; exact w.alive
      simp [d, Mem.ptrCmp, ptrEq_ptr_null al]
  obtain ⟨m2, hw2, v32, o2, n2, f2, a2⟩ := (live_slot h3 (by simp [fr, deallocateFn]) : Slot m1 fr1 3 mE.next bool).store
    (v := .int d) (by simp only [d]; split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, deallocateFn]) (by simp) (exec_assign (rvalue_ptrcmp' v11.operand operand_null hc) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b lt => o2 b (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm)
  have low2 : ∀ b, b < m.next → m2.blocks b = m.blocks b := fun b lt => by rw [o2 b (by omega), low1 b lt]
  let fr3 := fr1.next.jump (if d = 0 then 2 else 1)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, deallocateFn]) v32.next.int
  have hrun : ∀ j, P.run orc (3 + j) (deallocateFn.call m [.ptr pb off 0, s, .int c] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  have n2' : m2.next = m.next + 7 := by rw [n2, e_m1, nextE]
  rcases hs with rfl | ⟨hb, t, rfl, heap, w⟩
  · -- Null: nothing to free.
    have hR : P.run orc 4 (deallocateFn.call m [.ptr pb off 0, .null, .int c] k) =
        { mem := m2.release fr3, made := k, stack := [], status := .ret none } := by
      rw [show 4 = 3 + 1 from rfl, hrun, run_one]
      exact step_ret_none' (by simp [fr3, d, fr1, fr, deallocateFn])
    refine ⟨4, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := (I2.weaken (rs' := []) (own' := Gone .null) (by simp) (by simp)).release
      (fr := fr3) rfl
    exact ⟨kF, fun b g => (by obtain ⟨_, _, e⟩ := g; cases e), freshF, deadF, nextF⟩
  · -- A heap block: `memory_->deallocate(storage, count * sizeof(int), alignof(int))`.
    have hlt : hb < m.next := fresh.lt_of_canRead w.canRead
    have hpb := hne hb t rfl
    have d1 : d = 1 := by simp [d]
    -- `live 4`, `memory_` into it.
    have h4 : fr3.locals[4]? = some (m.next + 4) := by simp [fr3, fr1, fr, deallocateFn]
    have step4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr3) (m := m2) (ty := .ptr)
      (by simp [fr3, d1, fr1, fr, deallocateFn]) h4 (by simp [fr3, fr1, fr, deallocateFn])
    let m4 := (m2.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m4 : m4.next = m2.next + 1 := by simp [m4]
    let fr4 : Frame := { fr3 with locals := fr3.locals.set 4 m2.next }.next
    have I4 : Inv [] (fun _ => False) m m4 fr4.locals := I2.live h4 _
    have low4 : ∀ b, b < m.next → m4.blocks b = m.blocks b := fun b lt => by
      rw [Mem.alloc_other _ _ (by simp; omega), Mem.endBlock_other _ (by omega), low2 b lt]
    have v04 : Val m4 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v01.of_block_eq (o2 _ (by omega))).next.jump _)).live (by decide) (by omega) (by omega)
    have v14 : Val m4 fr4 1 (m.next + 1) .ptr (.ptr hb 0 t) :=
      (((v11.of_block_eq (o2 _ (by omega))).next.jump _)).live (by decide) (by omega) (by omega)
    have v24 : Val m4 fr4 2 (m.next + 2) u64 (.int c) :=
      (((v21.of_block_eq (o2 _ (by omega))).next.jump _)).live (by decide) (by omega) (by omega)
    have rq4 : m4.read (.ptr pb (off + 0) 0) .ptr = some q := by rw [read_of_block_eq (low4 pb plt)]; exact rq
    have root4 : m4.Root pb n := Mem.Root.of_block_eq (low4 pb plt) root
    obtain ⟨m4', op4, hl4, -, nx4, -, oth4⟩ := operand_field v04.loc v04.own v04.read (root4.canRead off) rq4
    obtain ⟨m5, hw5, -, o5, n5, f5, a5⟩ := ((live_slot h4 (by simp [fr3, fr1, fr, deallocateFn]) :
      Slot m4 fr4 4 m2.next .ptr).of_load hl4).store (v := q) adq
    have step5 : P.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
        { mem := m5, made := k, stack := [fr4.next], status := .running } :=
      step_stmt (by simp [fr4, fr3, d1, fr1, fr, deallocateFn]) (by simp) (exec_assign (rvalue_use op4) hw5)
    have I5 : Inv [] (fun _ => False) m m5 fr4.locals :=
      (I4.load hl4).local_ (fun b lt => o5 b (by omega)) (f5 (I4.load hl4).fresh) a5 (Nat.le_of_eq n5.symm)
    have low5 : ∀ b, b < m.next → b ≠ pb → m5.blocks b = m.blocks b := fun b lt ne => by
      rw [o5 b (by omega), oth4 b ne, low4 b lt]
    -- `live 5`, `count * sizeof(int)` into it.
    let fr5 := fr4.next
    have h5 : fr5.locals[5]? = some (m.next + 5) := by simp [fr5, fr4, fr3, fr1, fr, deallocateFn]
    have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m5) (ty := u64)
      (by simp [fr5, fr4, fr3, d1, fr1, fr, deallocateFn]) h5 (by simp [fr5, fr4, fr3, fr1, fr, deallocateFn])
    let m6 := (m5.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
    have e_m6 : m6.next = m5.next + 1 := by simp [m6]
    let fr6 : Frame := { fr5 with locals := fr5.locals.set 5 m5.next }.next
    have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.live h5 _
    have low6 : ∀ b, b < m.next → b ≠ pb → m6.blocks b = m.blocks b := fun b lt ne => by
      rw [Mem.alloc_other _ _ (by simp; omega), Mem.endBlock_other _ (by omega), low5 b lt ne]
    have v16 : Val m6 fr6 1 (m.next + 1) .ptr (.ptr hb 0 t) :=
      (((v14.of_load hl4).of_block_eq (o5 _ (by omega))).next).live (by decide) (by omega) (by omega)
    have v26 : Val m6 fr6 2 (m.next + 2) u64 (.int c) :=
      (((v24.of_load hl4).of_block_eq (o5 _ (by omega))).next).live (by decide) (by omega) (by omega)
    obtain ⟨r, hmul, rlt, -⟩ := mul_eval' (a := c) (b := 4) clt (by decide)
    obtain ⟨m7, hw7, v57, o7, n7, f7, a7⟩ :=
      (live_slot h5 (by simp [fr5, fr4, fr3, fr1, fr, deallocateFn]) : Slot m6 fr6 5 m5.next u64).store (v := .int r)
        (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step7 : P.step orc { mem := m6, made := k, stack := [fr6], status := .running } =
        { mem := m7, made := k, stack := [fr6.next], status := .running } :=
      step_stmt (by simp [fr6, fr5, fr4, fr3, d1, fr1, fr, deallocateFn]) (by simp)
        (exec_assign (rvalue_binop' v26.int (int_const 4) hmul) hw7)
    have I7 : Inv [] (fun _ => False) m m7 fr6.locals :=
      I6.local_ (fun b lt => o7 b (by omega)) (f7 I6.fresh) a7 (Nat.le_of_eq n7.symm)
    have low7 : ∀ b, b < m.next → b ≠ pb → m7.blocks b = m.blocks b := fun b lt ne => by
      rw [o7 b (by omega), low6 b lt ne]
    -- The call, which frees the block.
    let fr7 := fr6.next
    have v17 : Val m7 fr7 1 (m.next + 1) .ptr (.ptr hb 0 t) := (v16.of_block_eq (o7 _ (by omega))).next
    have eval7 : m7.operands fr7 [.copy (.var 1), .copy (.var 5), .const 4] = .ok (m7, [.ptr hb 0 t, .int r, .int 4]) := by
      have v57' : Val m7 fr7 5 m5.next u64 (.int r) := v57.next
      simp only [Mem.operands, v17.operand, v57'.operand, operand_const, Res.ok_bind, Res.pure_eq]
    have w7 : m7.CanWrite (.ptr hb 0 t) := canWrite_of_block_eq (low7 hb hlt hpb) w
    obtain ⟨n8, r8, m8, hp8, ha8⟩ := call_rule (o := orc) (s := { mem := m7, made := k, stack := [fr7], status := .running })
      (dest := none) (deallocate_correct P nf (.ptr hb 0 t)) rfl rfl
      (by simp [fr7, fr6, fr5, fr4, fr3, d1, fr1, fr, deallocateFn, deallocateFn_2]) eval7 found
      ⟨I7.fresh, r, 4, rfl, by omega, by omega, by decide, by decide,
        Or.inr ⟨hb, t, rfl, by rw [low7 hb hlt hpb]; exact heap, w7⟩⟩
    cases r8 with
    | trap => exact hp8.elim
    | unwind _ => exact hp8.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp8.elim
    | none =>
    obtain ⟨k8, hs8⟩ := ha8.ret_ex
    have fr8 : Free m7 m8 (.ptr hb 0 t) := hp8
    have I8 : Inv [] (Gone (.ptr hb 0 t)) m m8 fr6.locals :=
      (I7.weaken (by simp) (by simp)).call (Free.out fr8) fr8.dead fr8.fresh fr8.next
    have stepR8 : P.step orc { mem := m8, made := k8, stack := [fr7], status := .ret none } =
        { mem := m8, made := k8, stack := [fr7.next], status := .running } :=
      step_resume (g := deallocateFn_2.name) (args := [.copy (.var 1), .copy (.var 5), .const 4])
        (by simp [fr7, fr6, fr5, fr4, fr3, d1, fr1, fr, deallocateFn, deallocateFn_2])
    have stepG : P.step orc { mem := m8, made := k8, stack := [fr7.next], status := .running } =
        { mem := m8, made := k8, stack := [fr7.next.jump 2], status := .running } :=
      step_goto' (by simp [fr7, fr6, fr5, fr4, fr3, d1, fr1, fr, deallocateFn])
    have stepE : P.step orc { mem := m8, made := k8, stack := [fr7.next.jump 2], status := .running } =
        { mem := m8.release (fr7.next.jump 2), made := k8, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr7, fr6, fr5, fr4, fr3, d1, fr1, fr, deallocateFn])
    have hR : P.run orc (3 + (1 + (1 + (1 + (1 + (n8 + 3)))))) (deallocateFn.call m [.ptr pb off 0, .ptr hb 0 t, .int c] k) =
        { mem := m8.release (fr7.next.jump 2), made := k8, stack := [], status := .ret none } := by
      rw [hrun, run_add, run_one, step4, run_add, run_one, step5, run_add, run_one, step6, run_add, run_one, step7,
        run_add, hs8, run_three, stepR8, stepG, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I8.release (fr := fr7.next.jump 2) rfl
    refine ⟨kF, fun b g => ?_, freshF, deadF, nextF⟩
    obtain ⟨_, _, e⟩ := g
    cases e
    change ((m8.release (fr7.next.jump 2)).blocks hb).alive = false
    rw [release_low (fr := fr7.next.jump 2) I8.above hlt]
    exact fr8.freed hb 0 t rfl

/-! ## `release` and the destructor -/

open TbcHeap.Lowered.BoxInt (Mem.Root.canWrite)

/-- The model of a `Vec` with no storage and no value. -/
def emptyVec : TbcDs.Vec Int := { raw := TbcDs.Raw.fresh 0, size := 0 }

/-- A `Vec`'s storage block, if any, is not its own block. -/
theorem VecAt.owns_ne {m : Mem} {pb off hb : Nat} {v : TbcDs.Vec Int} {l : List Int} (h : VecAt m pb off v l)
    (o : Owns m pb off hb) : hb ≠ pb ∧ HeapArr m hb v.raw := by
  obtain ⟨it, ri, hi⟩ := h.items
  rw [o] at ri
  cases ri
  rcases hi with ⟨e, -⟩ | ⟨hb', e, ne, ha⟩
  · cases e
  · cases e; exact ⟨ne, ha⟩

/-- It returns, the `Vec` empty with no storage, its allocator as it was, the model's `drop` defined;
its storage, if any, freed; nothing else below the call changed but the `Vec`'s 32 bytes. It neither
traps nor throws. -/
def ReleasePost (pb off : Nat) (v : TbcDs.Vec Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∃ r, v.drop = .ok r) ∧ VecAt m' pb off emptyVec [] ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem zero_wrap : (⟨64, false⟩ : TbcCore.IntTy).wrap 0 = 0 := rfl

theorem release_correct (P : Program) (nf : P.find "free" = none)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (found : P.find deallocateFn.name = some deallocateFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P releaseFn (VecPre pb off v l) (ReleasePost pb off v) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨q, rq, adq⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : releaseFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, releaseFn, MemTy.admits]
  let mE := (m.allocLocals releaseFn.locals [.ptr pb off 0]).1
  let fr := entry releaseFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mE fr.locals := Inv.enter fresh
  have hown : ∀ b, Owns m pb off b → b < m.next ∧ b ≠ pb := fun b o => by
    obtain ⟨ne, ha⟩ := h.owns_ne o
    exact ⟨ha.lt fresh, ne⟩
  have npb : ¬Owns m pb off pb := fun o => (hown pb o).2 rfl
  -- The call's arguments: `this`, `items_` and `capacity_`.
  have rootE : mE.Root pb n := Mem.Root.of_block_eq (enter_low plt) root
  have riE : mE.read (.ptr pb (off + 8) 0) .ptr = some it := by rw [read_of_block_eq (enter_low plt)]; exact ri
  obtain ⟨mA, opA, hlA, rdA, nxA, -, othA⟩ := operand_field v0.loc v0.own v0.read (rootE.canRead off) riE
  have rcA : mA.read (.ptr pb (off + 24) 0) u64 = some (.int v.raw.cap) := by
    rw [rdA, read_of_block_eq (enter_low plt)]; exact h.cap
  have v0A := v0.of_load hlA
  obtain ⟨mB, opB, hlB, rdB, nxB, -, othB⟩ :=
    operand_field v0A.loc v0A.own v0A.read ((load_keeps_root hlA rootE).canRead off) rcA
  have eval : mE.operands fr [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)] =
      .ok (mB, [.ptr pb off 0, it, .int v.raw.cap]) := by
    simp only [Mem.operands, v0.operand, opA, opB, Res.ok_bind, Res.pure_eq]
  have IB : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mB fr.locals := (I0.load hlA).load hlB
  have rootB : mB.Root pb n := load_keeps_root hlB (load_keeps_root hlA rootE)
  have lowB : ∀ b, b < m.next → b ≠ pb → mB.blocks b = m.blocks b := fun b lt ne => by
    rw [othB b ne, othA b ne, enter_low lt]
  have rqB : mB.read (.ptr pb off 0) .ptr = some q := by rw [rdB, rdA, read_of_block_eq (enter_low plt)]; exact rq
  have free : Freeable mB it ∧ ∀ hb t, it = .ptr hb 0 t → hb ≠ pb := by
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, ne, ha⟩
    · exact ⟨Or.inl rfl, fun _ _ e => by cases e⟩
    · have hlt := ha.lt fresh
      refine ⟨Or.inr ⟨hb, 0, rfl, by rw [lowB hb hlt ne]; exact ha.heap, ?_⟩, fun _ _ e => by cases e; exact ne⟩
      exact Mem.Root.canWrite (Mem.Own.of_block_eq (lowB hb hlt ne) ha.own).root 0
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
    (dest := none) (dealloc_correct P nf found_f pb off it v.raw.cap) rfl rfl
    (by simp [fr, releaseFn, deallocateFn]) eval found
    ⟨IB.fresh, rfl, ⟨n, rootB, by omega⟩, ⟨q, rqB, adq⟩, by simp at *; omega, free.1, free.2⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  obtain ⟨kd, freed, fresh1, dead1, next1⟩ := hp1
  have gone_owns : ∀ b, Gone it b → Owns m pb off b := fun b g => by
    obtain ⟨o', t, e⟩ := g
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, -⟩
    · cases e
    · cases e; exact ri
  have I1 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m1 fr.locals :=
    IB.call (kd.weaken (by simp) gone_owns) dead1 fresh1 next1
  have stepR1 : P.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := deallocateFn.name) (args := [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)])
      (by simp [fr, releaseFn, deallocateFn])
  -- What the call left of `this`'s block and its local.
  have nB : mB.next = m.next + 3 := by rw [nxB, nxA, nextE]
  have kd' : KeepsOut mB.next mB m1 [(.ptr pb off 0, 32)] (Owns m pb off) := kd.weaken (by simp) gone_owns
  have root1 : m1.Root pb n := kd.root pb n (by nx) (fun g => npb (gone_owns pb g)) rootB
  have rd1 : ∀ o ty, m1.read (.ptr pb (off + o) 0) ty = mB.read (.ptr pb (off + o) 0) ty := fun o ty =>
    kd.read pb _ 0 ty (by nx) (fun g => npb (gone_owns pb g)) (by simp)
  have v01 : Val m1 fr.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v0A.of_load hlB).of_keepsOut kd (by nx) (fun ⟨_, _, e⟩ => by
      rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, ha⟩
      · cases e
      · cases e; have := ha.lt fresh; omega) (by simp)).next)
  -- `items_ = nullptr`.
  obtain ⟨m2, hw2, hs2, rd2, root2, n2, o2⟩ := field_store (k := 8) (ty := .ptr) (v := .null) v01 root1 (by simp [MemTy.width]; omega) rfl
  have step2 : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m2, made := k1, stack := [fr.next.next], status := .running } :=
    step_stmt (by simp [fr, releaseFn]) (by simp) (exec_assign (rvalue_use operand_null) hw2)
  have I2 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m2 fr.locals :=
    I1.store hs2 (List.mem_singleton_self _) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have n1' : m1.next ≥ m.next + 3 := by omega
  -- `live 1`, `0` into it, stored in `size_`.
  let fr2 := fr.next.next
  have h1 : fr2.locals[1]? = some (m.next + 1) := by simp [fr2, fr, releaseFn]
  have step3 := step_live (P := P) (o := orc) (k := k1) (more := []) (fr := fr2) (m := m2) (ty := u64)
    (by simp [fr2, fr, releaseFn]) h1 (by simp [fr2, fr, releaseFn])
  let m3 := (m2.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 1 m2.next }.next
  have I3 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m3 fr3.locals := I2.live h1 _
  have b3 : ∀ b, b < m.next → m3.blocks b = m2.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
  obtain ⟨m4, hw4, v14, o4, n4, f4, a4⟩ := (live_slot h1 (by simp [fr2, fr, releaseFn]) : Slot m3 fr3 1 m2.next u64).store
    (v := .int 0) rfl
  have step4 : P.step orc { mem := m3, made := k1, stack := [fr3], status := .running } =
      { mem := m4, made := k1, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr, releaseFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw4)
  have I4 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m4 fr3.locals :=
    I3.local_ (fun b lt => o4 b (by nx)) (f4 I3.fresh) a4 (Nat.le_of_eq n4.symm)
  have v04 : Val m4 fr3.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v01.of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq (o4 _ (by nx))).next
  have root4 : m4.Root pb n := Mem.Root.of_block_eq ((o4 pb (by nx)).trans (b3 pb plt)) root2
  obtain ⟨m5, hw5, hs5, rd5, root5, n5, o5⟩ := field_store (k := 16) (ty := u64) (v := .int 0) v04 root4
    (by simp [MemTy.width]; omega) rfl
  have step5 : P.step orc { mem := m4, made := k1, stack := [fr3.next], status := .running } =
      { mem := m5, made := k1, stack := [fr3.next.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr, releaseFn]) (by simp) (exec_assign (rvalue_use v14.next.operand) hw5)
  have I5 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m5 fr3.locals :=
    I4.store hs5 (List.mem_singleton_self _) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  -- `live 2`, `0` into it, stored in `capacity_`.
  let fr5 := fr3.next.next
  have h2 : fr5.locals[2]? = some (m.next + 2) := by simp [fr5, fr3, fr2, fr, releaseFn]
  have step6 := step_live (P := P) (o := orc) (k := k1) (more := []) (fr := fr5) (m := m5) (ty := u64)
    (by simp [fr5, fr3, fr2, fr, releaseFn]) h2 (by simp [fr5, fr3, fr2, fr, releaseFn])
  let m6 := (m5.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  have e_m6 : m6.next = m5.next + 1 := by simp [m6]
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 2 m5.next }.next
  have I6 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m6 fr6.locals := I5.live h2 _
  have b6 : ∀ b, b < m.next → m6.blocks b = m5.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
  obtain ⟨m7, hw7, v27, o7, n7, f7, a7⟩ := (live_slot h2 (by simp [fr5, fr3, fr2, fr, releaseFn]) :
    Slot m6 fr6 2 m5.next u64).store (v := .int 0) rfl
  have step7 : P.step orc { mem := m6, made := k1, stack := [fr6], status := .running } =
      { mem := m7, made := k1, stack := [fr6.next], status := .running } :=
    step_stmt (by simp [fr6, fr5, fr3, fr2, fr, releaseFn]) (by simp)
      (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw7)
  have I7 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m7 fr6.locals :=
    I6.local_ (fun b lt => o7 b (by nx)) (f7 I6.fresh) a7 (Nat.le_of_eq n7.symm)
  have v07 : Val m7 fr6.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v04.next.of_block_eq (o5 _ (by nx))).live (by decide) (by nx) (by nx)).of_block_eq (o7 _ (by nx))).next
  have root7 : m7.Root pb n := Mem.Root.of_block_eq ((o7 pb (by nx)).trans (b6 pb plt)) root5
  obtain ⟨m8, hw8, hs8, rd8, root8, n8, o8⟩ := field_store (k := 24) (ty := u64) (v := .int 0) v07 root7
    (by simp [MemTy.width]; omega) rfl
  have step8 : P.step orc { mem := m7, made := k1, stack := [fr6.next], status := .running } =
      { mem := m8, made := k1, stack := [fr6.next.next], status := .running } :=
    step_stmt (by simp [fr6, fr5, fr3, fr2, fr, releaseFn]) (by simp) (exec_assign (rvalue_use v27.next.operand) hw8)
  have I8 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m8 fr6.locals :=
    I7.store hs8 (List.mem_singleton_self _) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have stepE : P.step orc { mem := m8, made := k1, stack := [fr6.next.next], status := .running } =
      { mem := m8.release fr6.next.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr6, fr5, fr3, fr2, fr, releaseFn])
  have hR : P.run orc (n1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + 1))))))))) (releaseFn.call m [.ptr pb off 0] k) =
      { mem := m8.release fr6.next.next, made := k1, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, hs1, run_add, run_one, stepR1, run_add, run_one, step2, run_add, run_one, step3,
      run_add, run_one, step4, run_add, run_one, step5, run_add, run_one, step6, run_add, run_one, step7, run_two, step8,
      stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I8.release (fr := fr6.next.next) rfl
  -- What `this`'s block reads at the end.
  have relF : (m8.release fr6.next.next).blocks pb = m8.blocks pb := release_low I8.above plt
  have w8 : ∀ o ty, o + ty.width ≤ 8 ∨ 32 ≤ o →
      (m8.release fr6.next.next).read (.ptr pb (off + o) 0) ty = mB.read (.ptr pb (off + o) 0) ty := by
    intro o ty ho
    have := ty.width_pos
    rw [read_of_block_eq relF, read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), read_of_block_eq (o7 pb (by nx)),
      read_of_block_eq (b6 pb plt), read_store_disjoint hs5 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), read_of_block_eq (o4 pb (by nx)),
      read_of_block_eq (b3 pb plt), read_store_disjoint hs2 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [ptr_width]; omega), rd1]
  have rF0 : (m8.release fr6.next.next).read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    have := w8 0 .ptr (by simp [MemTy.width])
    rw [Nat.add_zero] at this
    rw [this, rdB, rdA, read_of_block_eq (enter_low plt)]
  have rF8 : (m8.release fr6.next.next).read (.ptr pb (off + 8) 0) .ptr = some .null := by
    rw [read_of_block_eq relF, read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o7 pb (by nx)),
      read_of_block_eq (b6 pb plt), read_store_disjoint hs5 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o4 pb (by nx)), read_of_block_eq (b3 pb plt)]
    exact rd2
  have rF16 : (m8.release fr6.next.next).read (.ptr pb (off + 16) 0) u64 = some (.int 0) := by
    rw [read_of_block_eq relF, read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o7 pb (by nx)), read_of_block_eq (b6 pb plt)]
    exact rd5
  have rF24 : (m8.release fr6.next.next).read (.ptr pb (off + 24) 0) u64 = some (.int 0) := by
    rw [read_of_block_eq relF]; exact rd8
  obtain ⟨r, hr, -⟩ := TbcDs.Vec.drop_rep h.rep
  refine ⟨⟨r, hr⟩, ⟨⟨rfl, Nat.le_refl _, fun i => rfl⟩, ⟨n, Mem.Root.of_block_eq relF root8, fits⟩,
    ⟨q, by rw [rF0]; exact rq, adq⟩, ⟨.null, rF8, Or.inl ⟨rfl, rfl⟩⟩, rF16, rF24, by simp [emptyVec, TbcDs.Raw.fresh]⟩,
    rF0, kF, fun hb o => ?_, freshF, deadF, nextF⟩
  have ⟨hlt, ne⟩ := hown hb o
  have g : Gone it hb := by
    rw [o] at ri; cases ri; exact ⟨0, 0, rfl⟩
  have f1 := freed hb g
  change ((m8.release fr6.next.next).blocks hb).alive = false
  rw [release_low (fr := fr6.next.next) I8.above hlt, o8 hb ne, o7 hb (by nx), b6 hb hlt, o5 hb ne, o4 hb (by nx), b3 hb hlt,
    o2 hb ne]
  exact f1

/-- What the destructor leaves: what `release` does, but nothing of the `Vec`'s own 32 bytes, which Clang
marks `dead_on_return(32)`, so that LLVM may drop the stores `release` makes to them; the model's `drop`
is defined. -/
def DtorPost (pb off : Nat) (v : TbcDs.Vec Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∃ r, v.drop = .ok r) ∧ KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem dtor_correct (P : Program) (nf : P.find "free" = none)
    (found_f : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found : P.find releaseFn.name = some releaseFn) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P _VecFn (VecPre pb off v l) (DtorPost pb off v) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : _VecFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, _VecFn, MemTy.admits]
  let mE := (m.allocLocals _VecFn.locals [.ptr pb off 0]).1
  let fr := entry _VecFn m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mE fr.locals := Inv.enter fresh
  have hE : VecAt mE pb off v l := h.of_eq (enter_low plt) fun hb o => enter_low ((h.owns_ne o).2.lt fresh)
  have eval : mE.operands fr [.copy (.var 0)] = .ok (mE, [.ptr pb off 0]) := by
    simp only [Mem.operands, v0.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
    (dest := none) (release_correct P nf found_f found_d pb off v l) rfl rfl (by simp [fr, _VecFn, releaseFn]) eval found
    ⟨I0.fresh, rfl, hE⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  obtain ⟨drop, -, -, kr, freed, fresh1, dead1, next1⟩ := hp1
  have owns : ∀ b, Owns mE pb off b ↔ Owns m pb off b := fun b => by
    unfold Owns
    rw [read_of_block_eq (enter_low plt)]
  have I1 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m1 fr.locals :=
    I0.call (kr.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b o => (owns b).1 o) dead1 fresh1 next1
  have stepR : P.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := releaseFn.name) (args := [.copy (.var 0)]) (by simp [fr, _VecFn, releaseFn])
  have stepE : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr, _VecFn])
  have hR : P.run orc (n1 + 2) (_VecFn.call m [.ptr pb off 0] k) =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, hs1, run_two, stepR, stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  refine ⟨drop, kF, fun hb o => ?_, freshF, deadF, nextF⟩
  change ((m1.release fr.next).blocks hb).alive = false
  rw [release_low (fr := fr.next) I1.above ((h.owns_ne o).2.lt fresh)]
  exact freed hb ((owns hb).2 o)

/-! ## `pop` -/

theorem OptMut.of_block_eq {m m' : Mem} {rb roff : Nat} {o : TbcDs.Opt Int} {x : Option Int}
    (h : OptMut m (.ptr rb roff 0) o x) (e : m'.blocks rb = m.blocks rb) : OptMut m' (.ptr rb roff 0) o x :=
  ⟨h.opt.of_block_eq fun b off t he => by cases he; exact e, canWrite_of_block_eq e h.write⟩

/-- An `Option` whose 8 bytes a call kept, and whose block's root it kept. -/
theorem OptMut.of_keeps {N : Nat} {m m' : Mem} {rb roff nr : Nat} {o : TbcDs.Opt Int} {x : Option Int} {p : Value}
    {n : Nat} (h : OptMut m (.ptr rb roff 0) o x) (k : Keeps N m m' p n) (lt : rb < N) (ap : Apart p rb)
    (root : m'.Root rb nr) : OptMut m' (.ptr rb roff 0) o x := by
  have out : ∀ o' ty, Outside p n rb o' ty := fun _ _ pb poff pt e => Or.inl (ap pb poff pt e)
  refine ⟨⟨h.opt.rep, k.can rb roff 0 lt ap h.opt.can, ?_, fun y hy => ?_⟩, Mem.Root.canWrite root roff⟩
  · rw [Value.shift, k.read rb _ 0 bool lt (out _ _)]; exact h.opt.full
  · rw [k.read rb _ 0 i32 lt (out _ _)]; exact h.opt.value y hy

theorem eq_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .eq ⟨64, false⟩ a b = .ok (if a = b then 1 else 0) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  by_cases h : a = b
  · subst h; simp
  · rw [ite_eq_right (by omega), ite_eq_right h]

/-- What `pop()` needs: a fresh memory; the result's place, the root of a block of the caller with 8
bytes there, apart from the `Vec`'s block and its storage, as Clang passes the result `sret noalias`
where the ABI returns it in memory; and `this` designating a `Vec`. -/
def PopPre (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ VecAt m pb off v l ∧
    ∃ rb roff nr, r = .ptr rb roff 0 ∧ m.Root rb nr ∧ roff + 8 ≤ nr ∧ rb ≠ pb ∧ ∀ hb, Owns m pb off hb → rb ≠ hb

/-- It returns, `Vec.pop` gives the `Vec`'s model and the `Option`, the last value or none; the `Vec`
holds the list without its last value, and the result is an `Option<int>` modeled by the `Option`; only
the two objects and the `Vec`'s storage changed below the call. It neither traps nor throws. -/
def PopPost (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ v' o ox, v.pop = .ok (v', o) ∧ o = l.getLast? ∧ VecAt m' pb off v' l.dropLast ∧ ox.Rep o ∧
      OptMut m' r ox o ∧ KeepsOut m.next m m' [(.ptr pb off 0, 32), (r, 8)] (Owns m pb off) ∧ m'.Fresh ∧
      m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem pop_correct (P : Program) (found_c : P.find OptionFn.name = some OptionFn)
    (found_r : P.find rawFn.name = some rawFn) (found_e : P.find emplaceFn.name = some emplaceFn)
    (found_reset : P.find resetFn.name = some resetFn) (found_ca : P.find construct_atFn.name = some construct_atFn)
    (found_d : P.find destroy_atFn.name = some destroy_atFn) (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P popFn (PopPre r pb off v l) (PopPost r pb off v l) := by
  intro orc m vs k ⟨fresh, hvs, h, rb, roff, nr, hr, rroot, rfits, rne, rnh⟩
  subst hvs hr
  have plt := h.lt fresh
  have rlt : rb < m.next := fresh.lt_of_canRead (rroot.canRead roff)
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : popFn.accepts [.ptr rb roff 0, .ptr pb off 0] = true := by simp [Func.accepts, popFn, MemTy.admits]
  let mE := (m.allocLocals popFn.locals [.ptr rb roff 0, .ptr pb off 0]).1
  let fr := entry popFn m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `0` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, popFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, popFn]) h2 (by simp [fr, popFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := (live_slot h2 (by simp [fr, popFn]) : Slot m1 fr1 2 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, popFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals := I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (by nx)
  have v02 : Val m2 fr1.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
    ((v0.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next
  have v12 : Val m2 fr1.next 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    ((v1.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next
  -- `live 3`, `size_ == 0` into it.
  let fr2 := fr1.next
  have h3 : fr2.locals[3]? = some (m.next + 3) := by simp [fr2, fr1, fr, popFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := bool)
    (by simp [fr2, fr1, fr, popFn]) h3 (by simp [fr2, fr1, fr, popFn])
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» bool.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 3 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h3 _
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr rb roff 0) := v02.live (by decide) (by nx) (by nx)
  have v13 : Val m3 fr3 1 (m.next + 1) .ptr (.ptr pb off 0) := v12.live (by decide) (by nx) (by nx)
  have v23 : Val m3 fr3 2 mE.next u64 (.int 0) := v22.next.live (by decide) (by nx) (by nx)
  have rs3 : m3.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [I3.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
  obtain ⟨m3', op3, hl3, -, nx3, -, -⟩ :=
    operand_field v13.loc v13.own v13.read ((I3.keeps.root pb n plt id root).canRead off) rs3
  let c : Int := if v.size = 0 then 1 else 0
  obtain ⟨m4, hw4, v34, o4, n4, f4, a4⟩ :=
    ((live_slot h3 (by simp [fr2, fr1, fr, popFn]) : Slot m3 fr3 3 m2.next bool).of_load hl3).store (v := .int c)
      (by simp only [c]; split <;> rfl)
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, popFn]) (by simp)
      (exec_assign (rvalue_binop' (int_of_operand op3) (v23.of_load hl3).int (eq_eval (b := 0) (by omega) (by omega))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    (I3.load hl3).local_ (fun b lt => o4 b (by nx)) (f4 (I3.load hl3).fresh) a4 (by nx)
  let fr5 := fr3.next.jump (if c = 0 then 2 else 1)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    step_branch' (by simp [fr3, fr2, fr1, fr, popFn]) v34.next.int
  have hrun : ∀ j, P.run orc (5 + j) (popFn.call m [.ptr rb roff 0, .ptr pb off 0] k) =
      P.run orc j { mem := m4, made := k, stack := [fr5], status := .running } := by
    intro j
    rw [enter_call k acc, show 5 + j = 1 + (1 + (1 + (1 + (1 + j)))) by omega, run_add, run_one, step1, run_add, run_one,
      step2, run_add, run_one, step3, run_add, run_one, step4, run_add, run_one, step5]
  have v04 : Val m4 fr5 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
    (((v03.of_load hl3).of_block_eq (o4 _ (by nx))).next.jump _)
  have v14 : Val m4 fr5 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    (((v13.of_load hl3).of_block_eq (o4 _ (by nx))).next.jump _)
  have n4' : m4.next = m.next + 9 := by nx
  have rroot4 : m4.Root rb nr := I4.keeps.root rb nr rlt id rroot
  have hown : ∀ b, Owns m pb off b → b < m.next ∧ b ≠ pb ∧ HeapArr m b v.raw := fun b o => by
    obtain ⟨ne, ha⟩ := h.owns_ne o
    exact ⟨ha.lt fresh, ne, ha⟩
  have rfits4 : ∀ b o t, Value.ptr rb roff 0 = .ptr b o t → o + 8 ≤ (m4.blocks b).size := fun _ _ _ e => by
    cases e; rw [rroot4.2.1]; omega
  have eval0 : m4.operands fr5 [.copy (.var 0)] = .ok (m4, [.ptr rb roff 0]) := by
    simp only [Mem.operands, v04.operand, Res.ok_bind, Res.pure_eq]
  by_cases z : v.size = 0
  · -- Empty: `return {}`, the empty `Option` built at the result.
    have c1 : c = 1 := by simp [c, z]
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := { mem := m4, made := k, stack := [fr5], status := .running })
      (dest := none) (optCtor_correct P (.ptr rb roff 0)) rfl rfl (by simp [fr5, c1, fr3, fr2, fr1, fr, popFn, OptionFn])
      eval0 found_c ⟨I4.fresh, rfl, Mem.Root.canWrite rroot4 roff, rfits4⟩
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp6.elim
    | none =>
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    obtain ⟨om, wr⟩ := hp6
    have I6 : Inv [(.ptr rb roff 0, 8)] (fun _ => False) m m6 fr3.locals :=
      (I4.weaken (by simp) (by simp)).call (KeepsOut.of_keeps wr.keeps ⟨8, List.mem_singleton_self _, Nat.le_refl _⟩)
        wr.dead wr.fresh wr.next
    have stepR : P.step orc { mem := m6, made := k6, stack := [fr5], status := .ret none } =
        { mem := m6, made := k6, stack := [fr5.next], status := .running } :=
      step_resume (g := OptionFn.name) (args := [.copy (.var 0)]) (by simp [fr5, c1, fr3, fr2, fr1, fr, popFn, OptionFn])
    have stepE : P.step orc { mem := m6, made := k6, stack := [fr5.next], status := .running } =
        { mem := m6.release fr5.next, made := k6, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr5, c1, fr3, fr2, fr1, fr, popFn])
    have hR : P.run orc (5 + (n6 + 2)) (popFn.call m [.ptr rb roff 0, .ptr pb off 0] k) =
        { mem := m6.release fr5.next, made := k6, stack := [], status := .ret none } := by
      rw [hrun, run_add, hs6, run_two, stepR, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I6.release (fr := fr5.next) rfl
    have l0 : l = [] := List.eq_nil_of_length_eq_zero (by rw [← h.rep.1]; exact z)
    subst l0
    refine ⟨v, none, emptyOpt, by simp [TbcDs.Vec.pop, z], rfl, ?_, ⟨rfl, rfl⟩, ?_,
      kF.weaken' (by simp; exact Or.inl (Or.inr (Within.refl _ _))) (by simp), freshF, deadF, nextF⟩
    · refine h.of_reads (fun o ty _ => kF.read pb _ 0 ty plt id (by
          simp only [List.mem_singleton, forall_eq]; exact fun _ _ _ e => by cases e; exact Or.inl (Ne.symm rne)))
        (fun n' r' => kF.root pb n' plt id r') fun hb o _ ha => ha.of_keepsOut kF (ha.lt fresh) id ?_
      simp only [List.mem_singleton, forall_eq]
      intro b' o' t' e; cases e; exact (rnh hb o).symm
    · exact OptMut.of_block_eq om (release_low I6.above rlt)
  · -- Not empty: the last value moves out into the result, and its slot ends.
    have c0 : c = 0 := by simp [c, z]
    obtain ⟨it, ri, hi⟩ := h.items
    obtain ⟨hb, rfl, hne, ha⟩ : ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr m hb v.raw := by
      rcases hi with ⟨-, c0⟩ | hi
      · omega
      · exact hi
    have hlt := ha.lt fresh
    have rnh' := rnh hb ri
    obtain ⟨x, hx⟩ := Option.isSome_iff_exists.mp (h.rep.slot_lt (i := v.size - 1) (by omega))
    obtain ⟨rx, ax⟩ := ha.slot (v.size - 1) x (by omega) hx
    let q : Value := .ptr hb (0 + (v.size - 1) * 4) 0
    have hq : q = .ptr hb (4 * (v.size - 1)) 0 := by simp only [q]; congr 1; omega
    let rs0 : List (Value × Nat) := [(.ptr rb roff 0, 8), (.ptr pb (off + 16) 0, 8)]
    -- `--size_`.
    let fr6 := fr5
    have rs4 : m4.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
      rw [I4.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.size
    have root4 : m4.Root pb n := I4.keeps.root pb n plt id root
    obtain ⟨m4a, opA, hlA, rdA, nxA, -, othA⟩ := operand_field v14.loc v14.own v14.read (root4.canRead off) rs4
    obtain ⟨m5, hw5, hs5, rd5, root5, n5, o5⟩ := field_store (k := 16) (ty := u64) (v := .int ((v.size - 1 : Nat) : Int))
      (v14.of_load hlA) (load_keeps_root hlA root4) (by simp [u64_width]; omega)
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step6 : P.step orc { mem := m4, made := k, stack := [fr5], status := .running } =
        { mem := m5, made := k, stack := [fr5.next], status := .running } :=
      step_stmt (by simp [fr5, c0, fr3, fr2, fr1, fr, popFn]) (by simp)
        (exec_assign (rvalue_binop' (int_of_operand opA) (int_const 1) (sub_eval (b := 1) (by omega) (by omega))) hw5)
    have I5 : Inv rs0 (fun _ => False) m m5 fr3.locals :=
      ((I4.weaken (by simp) (by simp)).load hlA).store (p := .ptr pb (off + 16) 0) (n := 8) hs5 (by simp [rs0])
        (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
    have n5' : m5.next = m.next + 9 := by rw [n5, nxA, n4']
    have v05 : Val m5 fr5.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
      ((v04.of_load hlA).of_block_eq (o5 _ (by nx))).next
    have v15 : Val m5 fr5.next 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      ((v14.of_load hlA).of_block_eq (o5 _ (by nx))).next
    -- `Option<int> last;`, at the result.
    have rroot5 : m5.Root rb nr := Mem.Root.of_block_eq ((o5 rb rne).trans (othA rb rne)) rroot4
    have eval6 : m5.operands fr5.next [.copy (.var 0)] = .ok (m5, [.ptr rb roff 0]) := by
      simp only [Mem.operands, v05.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := { mem := m5, made := k, stack := [fr5.next], status := .running })
      (dest := none) (optCtor_correct P (.ptr rb roff 0)) rfl rfl (by simp [fr5, c0, fr3, fr2, fr1, fr, popFn, OptionFn])
      eval6 found_c ⟨I5.fresh, rfl, Mem.Root.canWrite rroot5 roff, fun _ _ _ e => by cases e; rw [rroot5.2.1]; omega⟩
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv6 =>
    cases rv6 with
    | some _ => exact hp6.elim
    | none =>
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    obtain ⟨om6, wr6⟩ := hp6
    have I6 : Inv rs0 (fun _ => False) m m6 fr3.locals :=
      I5.call (KeepsOut.of_keeps wr6.keeps ⟨8, by simp [rs0], Nat.le_refl _⟩) wr6.dead wr6.fresh wr6.next
    have stepR6 : P.step orc { mem := m6, made := k6, stack := [fr5.next], status := .ret none } =
        { mem := m6, made := k6, stack := [fr5.next.next], status := .running } :=
      step_resume (g := OptionFn.name) (args := [.copy (.var 0)]) (by simp [fr5, c0, fr3, fr2, fr1, fr, popFn, OptionFn])
    have apr : ∀ b, b ≠ rb → Apart (.ptr rb roff 0) b := fun b ne _ _ _ e => by cases e; exact ne
    have v16 : Val m6 fr5.next.next 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      (v15.of_keeps wr6.keeps (by nx) (apr _ (by nx))).next
    have v06 : Val m6 fr5.next.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
      (v05.of_keeps wr6.keeps (by nx) (apr _ (by nx))).next
    have n6' : m6.next ≥ m.next + 9 := by have := wr6.next; omega
    -- `live 4`, `tbc::raw(items_)` into it.
    let fr6 := fr5.next.next
    have h4 : fr6.locals[4]? = some (m.next + 4) := by simp [fr6, fr5, fr3, fr2, fr1, fr, popFn]
    have step7 := step_live (P := P) (o := orc) (k := k6) (more := []) (fr := fr6) (m := m6) (ty := .ptr)
      (by simp [fr6, fr5, c0, fr3, fr2, fr1, fr, popFn]) h4 (by simp [fr6, fr5, fr3, fr2, fr1, fr, popFn])
    let m7 := (m6.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m7 : m7.next = m6.next + 1 := by simp [m7]
    let fr7 : Frame := { fr6 with locals := fr6.locals.set 4 m6.next }.next
    have I7 : Inv rs0 (fun _ => False) m m7 fr7.locals := I6.live h4 _
    have v17 : Val m7 fr7 1 (m.next + 1) .ptr (.ptr pb off 0) := v16.live (by decide) (by nx) (by nx)
    have v07 : Val m7 fr7 0 (m.next + 0) .ptr (.ptr rb roff 0) := v06.live (by decide) (by nx) (by nx)
    have outs0 : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o → ∀ r ∈ rs0, Outside r.1 r.2 pb (off + o) ty := by
      intro o ty ho r hr
      simp only [rs0, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> intro _ _ _ e <;> cases e
      · exact Or.inl (Ne.symm rne)
      · exact Or.inr (by omega)
    have ri7 : m7.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) := by
      rw [I7.keeps.read pb _ 0 .ptr plt id (outs0 8 .ptr (by simp [ptr_width]))]; exact ri
    have root7 : m7.Root pb n := I7.keeps.root pb n plt id root
    obtain ⟨m7a, op7, hl7, -, nx7, -, oth7⟩ := operand_field v17.loc v17.own v17.read (root7.canRead off) ri7
    have eval7 : m7.operands fr7 [.copy (.«at» 1 8 .ptr)] = .ok (m7a, [.ptr hb 0 0]) := by
      simp only [Mem.operands, op7, Res.ok_bind, Res.pure_eq]
    obtain ⟨n8, r8, m8, hp8, ha8⟩ := call_rule (o := orc) (s := { mem := m7, made := k6, stack := [fr7], status := .running })
      (dest := some (.var 4)) (raw_correct P (.ptr hb 0 0)) rfl rfl
      (by simp [fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn, rawFn]) eval7 found_r ⟨(I7.load hl7).fresh, rfl, rfl⟩
    cases r8 with
    | trap => exact hp8.elim
    | unwind _ => exact hp8.elim
    | ret rv8 =>
    cases rv8 with
    | none => exact hp8.elim
    | some w8 =>
    obtain ⟨rfl, un8⟩ := hp8
    obtain ⟨k8, hs8⟩ := ha8.ret_ex
    have I8 : Inv rs0 (fun _ => False) m m8 fr7.locals :=
      (I7.load hl7).call (KeepsOut.of_eq fun b lt => un8.low b (by nx)) un8.gone un8.fresh un8.next
    obtain ⟨m9, hw9, v49, o9, n9, f9, a9⟩ := (((live_slot h4 (by simp [fr6, fr5, fr3, fr2, fr1, fr, popFn]) :
      Slot m7 fr7 4 m6.next .ptr).of_load hl7).of_block_eq (un8.low _ (by nx))).store (v := .ptr hb 0 0) rfl
    have stepR8 : P.step orc { mem := m8, made := k8, stack := [fr7], status := .ret (some (.ptr hb 0 0)) } =
        { mem := m9, made := k8, stack := [fr7.next], status := .running } :=
      step_resume_some (g := rawFn.name) (args := [.copy (.«at» 1 8 .ptr)])
        (by simp [fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn, rawFn]) hw9
    have I9 : Inv rs0 (fun _ => False) m m9 fr7.locals := I8.local_ (fun b lt => o9 b (by nx)) (f9 I8.fresh) a9 (by nx)
    have v19 : Val m9 fr7.next 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      (((v17.of_load hl7).of_block_eq (un8.low _ (by nx))).of_block_eq (o9 _ (by nx))).next
    have v09 : Val m9 fr7.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
      (((v07.of_load hl7).of_block_eq (un8.low _ (by nx))).of_block_eq (o9 _ (by nx))).next
    have n8' : m8.next ≥ m7.next := by have := un8.next; rw [nx7] at this; omega
    -- `live 5`, `&items_[size_]` into it.
    let fr9 := fr7.next
    have h5 : fr9.locals[5]? = some (m.next + 5) := by simp [fr9, fr7, fr6, fr5, fr3, fr2, fr1, fr, popFn]
    have step10 := step_live (P := P) (o := orc) (k := k8) (more := []) (fr := fr9) (m := m9) (ty := .ptr)
      (by simp [fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn]) h5 (by simp [fr9, fr7, fr6, fr5, fr3, fr2, fr1, fr, popFn])
    let m10 := (m9.endBlock (m.next + 5)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m10 : m10.next = m9.next + 1 := by simp [m10]
    let fr10 : Frame := { fr9 with locals := fr9.locals.set 5 m9.next }.next
    have I10 : Inv rs0 (fun _ => False) m m10 fr10.locals := I9.live h5 _
    have v110 : Val m10 fr10 1 (m.next + 1) .ptr (.ptr pb off 0) := v19.live (by decide) (by nx) (by nx)
    have v010 : Val m10 fr10 0 (m.next + 0) .ptr (.ptr rb roff 0) := v09.live (by decide) (by nx) (by nx)
    have v410 : Val m10 fr10 4 m6.next .ptr (.ptr hb 0 0) := v49.next.live (by decide) (by nx) (by nx)
    -- `size_`, as stored, read again.
    have apq : ∀ b, b ≠ hb → Apart q b := fun b ne _ _ _ e => by rw [hq] at e; cases e; exact ne
    have rs10 : m10.read (.ptr pb (off + 16) 0) u64 = some (.int ((v.size - 1 : Nat) : Int)) := by
      rw [read_of_block_eq (b := pb) (m := m9) (by rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]),
        read_of_block_eq (o9 pb (by nx)), read_of_block_eq (un8.low pb (by nx)), read_of_load hl7,
        read_of_block_eq (b := pb) (m := m6) (by rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]),
        wr6.keeps.read pb _ 0 u64 (by nx) fun _ _ _ e => by cases e; exact Or.inl (Ne.symm rne)]
      exact rd5
    have root10 : m10.Root pb n := I10.keeps.root pb n plt id root
    obtain ⟨m10a, op10, hl10, -, nx10, -, oth10⟩ := operand_field v110.loc v110.own v110.read (root10.canRead off) rs10
    have ha10 : HeapArr m10a hb v.raw :=
      (ha.of_keepsOut I10.keeps hlt id (by
        simp only [rs0, List.mem_cons, List.mem_nil_iff, or_false, forall_eq_or_imp, forall_eq]
        exact ⟨fun _ _ _ e => by cases e; exact Ne.symm rnh', fun _ _ _ e => by cases e; exact hne⟩)).of_eq (oth10 hb hne)
    have off10 : m10a.offset (.ptr hb 0 0) ((v.size - 1 : Nat) : Int) 4 = .ok q :=
      offset_scaled _ 4 ha10.own.1 (by rw [ha10.size]; omega)
    obtain ⟨m11, hw11, v511, o11, n11, f11, a11⟩ := ((live_slot h5 (by simp [fr9, fr7, fr6, fr5, fr3, fr2, fr1, fr, popFn]) :
      Slot m10 fr10 5 m9.next .ptr).of_load hl10).store (v := q) rfl
    have step11 : P.step orc { mem := m10, made := k8, stack := [fr10], status := .running } =
        { mem := m11, made := k8, stack := [fr10.next], status := .running } :=
      step_stmt (by simp [fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn]) (by simp)
        (exec_assign (rvalue_offset' v410.operand (int_of_operand op10) off10) hw11)
    have I11 : Inv rs0 (fun _ => False) m m11 fr10.locals :=
      (I10.load hl10).local_ (fun b lt => o11 b (by nx)) (f11 (I10.load hl10).fresh) a11 (by nx)
    have v011 : Val m11 fr10.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
      ((v010.of_load hl10).of_block_eq (o11 _ (by nx))).next
    have v111 : Val m11 fr10.next 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      ((v110.of_load hl10).of_block_eq (o11 _ (by nx))).next
    -- `last.emplace(std::move(items_[size_]))`.
    have ha11 : HeapArr m11 hb v.raw := ha10.of_eq (o11 hb (by nx))
    have rq11 : m11.read q i32 = some (.int x) := by rw [hq]; exact (ha11.slot _ x (by omega) hx).1
    have rbE : m11.blocks rb = m6.blocks rb := by
      rw [o11 rb (by nx), oth10 rb rne, Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o9 rb (by nx),
        un8.low rb (by nx), oth7 rb rne, Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
    have om11 : OptMut m11 (.ptr rb roff 0) emptyOpt none := OptMut.of_block_eq om6 rbE
    have eval11 : m11.operands fr10.next [.copy (.var 0), .copy (.var 5)] = .ok (m11, [.ptr rb roff 0, q]) := by
      have v5' : Val m11 fr10.next 5 m9.next .ptr q := v511.next
      simp only [Mem.operands, v011.operand, v5'.operand, Res.ok_bind, Res.pure_eq]
    have dq : Disjoint (.ptr rb roff 0) q := fun _ _ _ _ _ _ e e' => by rw [hq] at e'; cases e; cases e'; exact rnh'
    obtain ⟨n12, r12, m12, hp12, ha12⟩ := call_rule (o := orc)
      (s := { mem := m11, made := k8, stack := [fr10.next], status := .running }) (dest := none)
      (TbcHeap.Lowered.OptionInt.emplace_correct P found_reset found_ca found_d found_dd (.ptr rb roff 0) q emptyOpt none x)
      rfl rfl (by simp [fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn, emplaceFn]) eval11 found_e
      ⟨I11.fresh, rfl, om11, rq11, ax, by rw [hq]; exact ha11.own.root.canRead _, dq⟩
    cases r12 with
    | trap => exact hp12.elim
    | unwind _ => exact hp12.elim
    | ret rv12 =>
    obtain ⟨-, ox, hox, om12, wr12⟩ := hp12
    obtain ⟨k12, hs12⟩ := ha12.ret_ex
    have I12 : Inv rs0 (fun _ => False) m m12 fr10.locals :=
      I11.call (KeepsOut.of_keeps wr12.keeps ⟨8, by simp [rs0], Nat.le_refl _⟩) wr12.dead wr12.fresh wr12.next
    have stepR12 : P.step orc { mem := m12, made := k12, stack := [fr10.next], status := .ret rv12 } =
        { mem := m12, made := k12, stack := [fr10.next.next], status := .running } :=
      step_resume (g := emplaceFn.name) (args := [.copy (.var 0), .copy (.var 5)])
        (by simp [fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn, emplaceFn])
    have v112 : Val m12 fr10.next.next 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      (v111.of_keeps wr12.keeps (by nx) (apr _ (by nx))).next
    have n12' : m12.next ≥ m11.next := wr12.next
    -- `live 6`, `items_ + size_` into it.
    let fr12 := fr10.next.next
    have h6 : fr12.locals[6]? = some (m.next + 6) := by simp [fr12, fr10, fr9, fr7, fr6, fr5, fr3, fr2, fr1, fr, popFn]
    have step13 := step_live (P := P) (o := orc) (k := k12) (more := []) (fr := fr12) (m := m12) (ty := .ptr)
      (by simp [fr12, fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn]) h6
      (by simp [fr12, fr10, fr9, fr7, fr6, fr5, fr3, fr2, fr1, fr, popFn])
    let m13 := (m12.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m13 : m13.next = m12.next + 1 := by simp [m13]
    let fr13 : Frame := { fr12 with locals := fr12.locals.set 6 m12.next }.next
    have I13 : Inv rs0 (fun _ => False) m m13 fr13.locals := I12.live h6 _
    have v113 : Val m13 fr13 1 (m.next + 1) .ptr (.ptr pb off 0) := v112.live (by decide) (by nx) (by nx)
    have root13 : m13.Root pb n := I13.keeps.root pb n plt id root
    have ri13 : m13.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) := by
      rw [I13.keeps.read pb _ 0 .ptr plt id (outs0 8 .ptr (by simp [ptr_width]))]; exact ri
    obtain ⟨m13a, opa, hla, rda, nxa, -, otha⟩ := operand_field v113.loc v113.own v113.read (root13.canRead off) ri13
    have v113a := v113.of_load hla
    have rs13 : m13a.read (.ptr pb (off + 16) 0) u64 = some (.int ((v.size - 1 : Nat) : Int)) := by
      rw [rda, read_of_block_eq (b := pb) (m := m12) (by rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]),
        wr12.keeps.read pb _ 0 u64 (by nx) fun _ _ _ e => by cases e; exact Or.inl (Ne.symm rne),
        read_of_block_eq (o11 pb (by nx)), read_of_load hl10]
      exact rs10
    obtain ⟨m13b, opb, hlb, -, nxb, -, othb⟩ :=
      operand_field v113a.loc v113a.own v113a.read ((load_keeps_root hla root13).canRead off) rs13
    have ha13 : HeapArr m13b hb v.raw :=
      ((ha.of_keepsOut I13.keeps hlt id (by
        simp only [rs0, List.mem_cons, List.mem_nil_iff, or_false, forall_eq_or_imp, forall_eq]
        exact ⟨fun _ _ _ e => by cases e; exact Ne.symm rnh', fun _ _ _ e => by cases e; exact hne⟩)).of_eq
          (otha hb hne)).of_eq (othb hb hne)
    have off13 : m13b.offset (.ptr hb 0 0) ((v.size - 1 : Nat) : Int) 4 = .ok q :=
      offset_scaled _ 4 ha13.own.1 (by rw [ha13.size]; omega)
    obtain ⟨m14, hw14, v614, o14, n14, f14, a14⟩ := (((live_slot h6 (by
      simp [fr12, fr10, fr9, fr7, fr6, fr5, fr3, fr2, fr1, fr, popFn]) : Slot m13 fr13 6 m12.next .ptr).of_load hla).of_load
        hlb).store (v := q) rfl
    have step14 : P.step orc { mem := m13, made := k12, stack := [fr13], status := .running } =
        { mem := m14, made := k12, stack := [fr13.next], status := .running } :=
      step_stmt (by simp [fr13, fr12, fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn]) (by simp)
        (exec_assign (rvalue_offset' opa (int_of_operand opb) off13) hw14)
    have I14 : Inv rs0 (fun _ => False) m m14 fr13.locals :=
      ((I13.load hla).load hlb).local_ (fun b lt => o14 b (by nx)) (f14 ((I13.load hla).load hlb).fresh) a14 (by nx)
    -- `std::destroy_at(items_ + size_)`.
    have ha14 : HeapArr m14 hb v.raw := ha13.of_eq (o14 hb (by nx))
    have wq : m14.CanWrite q := by rw [hq]; exact Mem.Root.canWrite ha14.own.root _
    have rq14 : m14.read q i32 = some (.int x) := by rw [hq]; exact (ha14.slot _ x (by omega) hx).1
    have eval14 : m14.operands fr13.next [.copy (.var 6)] = .ok (m14, [q]) := by
      have v6' : Val m14 fr13.next 6 m12.next .ptr q := v614.next
      simp only [Mem.operands, v6'.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨n15, r15, m15, hp15, ha15⟩ := call_rule (o := orc)
      (s := { mem := m14, made := k12, stack := [fr13.next], status := .running }) (dest := none)
      (TbcHeap.Lowered.OptionInt.destroy_at_correct P found_dd q) rfl rfl
      (by simp [fr13, fr12, fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn, destroy_atFn]) eval14 found_d
      ⟨I14.fresh, rfl, wq, _, rq14⟩
    cases r15 with
    | trap => exact hp15.elim
    | unwind _ => exact hp15.elim
    | ret rv15 =>
    obtain ⟨rfl, rk15, wr15⟩ := hp15
    obtain ⟨k15, hs15⟩ := ha15.ret_ex
    let rs1 : List (Value × Nat) := [(.ptr rb roff 0, 8), (.ptr pb (off + 16) 0, 8), (q, 4)]
    have sub : ∀ r ∈ rs0, r ∈ rs1 := by simp [rs0, rs1]
    have I15 : Inv rs1 (fun _ => False) m m15 fr13.locals :=
      (I14.weaken' (fun r hr => Or.inl ⟨r, sub r hr, Within.refl _ _⟩) (by simp)).call
        (KeepsOut.of_keeps wr15.keeps ⟨4, by simp [rs1], Nat.le_refl _⟩) wr15.dead wr15.fresh wr15.next
    have stepR15 : P.step orc { mem := m15, made := k15, stack := [fr13.next], status := .ret none } =
        { mem := m15, made := k15, stack := [fr13.next.next], status := .running } :=
      step_resume (g := destroy_atFn.name) (args := [.copy (.var 6)])
        (by simp [fr13, fr12, fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn, destroy_atFn])
    have stepE : P.step orc { mem := m15, made := k15, stack := [fr13.next.next], status := .running } =
        { mem := m15.release fr13.next.next, made := k15, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr13, fr12, fr10, fr9, fr7, fr6, fr5, c0, fr3, fr2, fr1, fr, popFn])
    have hR : P.run orc (5 + (1 + (n6 + (1 + (1 + (n8 + (1 + (1 + (1 + (n12 + (1 + (1 + (1 + (n15 + 2))))))))))))))
        (popFn.call m [.ptr rb roff 0, .ptr pb off 0] k) =
        { mem := m15.release fr13.next.next, made := k15, stack := [], status := .ret none } := by
      rw [hrun, run_add, run_one, step6, run_add, hs6, run_add, run_one, stepR6, run_add, run_one, step7, run_add, hs8,
        run_add, run_one, stepR8, run_add, run_one, step10, run_add, run_one, step11, run_add, hs12, run_add, run_one,
        stepR12, run_add, run_one, step13, run_add, run_one, step14, run_add, hs15, run_two, stepR15, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I15.release (fr := fr13.next.next) rfl
    let raw' : TbcDs.Raw Int := { v.raw with slot := TbcCore.update v.raw.slot (v.size - 1) none }
    let v' : TbcDs.Vec Int := { raw := raw', size := v.size - 1 }
    have hpop : v.pop = .ok (v', some x) := by
      simp only [TbcDs.Vec.pop, z, ite_false]
      rw [TbcDs.Raw.read_ok (by omega) hx, TbcDs.Raw.destroy_ok (by omega) (by simp [hx])]
      rfl
    obtain ⟨v'', o'', hp'', rep'', hl''⟩ := TbcDs.Vec.pop_rep h.rep
    rw [hpop] at hp''
    cases hp''
    -- What the `Vec`'s block and storage read at the end.
    have outs1 : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o → ∀ r ∈ rs1, Outside r.1 r.2 pb (off + o) ty := by
      intro o ty ho r hr
      simp only [rs1, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl | rfl
      · intro _ _ _ e; cases e; exact Or.inl (Ne.symm rne)
      · intro _ _ _ e; cases e; exact Or.inr (by omega)
      · intro _ _ _ e; rw [hq] at e; cases e; exact Or.inl (Ne.symm hne)
    have relpb : (m15.release fr13.next.next).blocks pb = m15.blocks pb := release_low I15.above plt
    have rsF : (m15.release fr13.next.next).read (.ptr pb (off + 16) 0) u64 =
        some (.int ((v.size - 1 : Nat) : Int)) := by
      rw [read_of_block_eq relpb, wr15.keeps.read pb _ 0 u64 (by nx) (fun _ _ _ e => by
          rw [hq] at e; cases e; exact Or.inl (Ne.symm hne)), read_of_block_eq (o14 pb (by nx)), read_of_load hlb]
      exact rs13
    have haF : HeapArr (m15.release fr13.next.next) hb v'.raw := by
      refine ⟨kF.owned hb hlt id ha.own, by rw [kF.kind hb hlt]; exact ha.heap,
        by rw [(kF.root hb _ hlt id ha.own.root).2.1, ha.size], fun i y lt' hy => ?_⟩
      have ne : i ≠ v.size - 1 := fun e => by subst e; simp [v', raw', TbcCore.update] at hy
      have hy' : v.raw.slot i = some y := by simpa [v', raw', TbcCore.update, ne] using hy
      obtain ⟨ry, ay⟩ := ha.slot i y lt' hy'
      refine ⟨?_, ay⟩
      rw [kF.read hb _ 0 i32 hlt id fun r hr => ?_]
      · exact ry
      simp only [rs1, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl | rfl
      · intro _ _ _ e; cases e; exact Or.inl (Ne.symm rnh')
      · intro _ _ _ e; cases e; exact Or.inl hne
      · intro _ _ _ e; rw [hq] at e; cases e; rw [i32_width]; omega
    refine ⟨v', some x, ox, hpop, hl'', ⟨rep'', ⟨n, kF.root pb n plt id root, fits⟩, ?_, ⟨.ptr hb 0 0, ?_, Or.inr ⟨hb, rfl,
      hne, haF⟩⟩, rsF, ?_, h.bound⟩, om12.opt.rep, ?_, kF.weaken' ?_ (by simp), freshF, deadF, nextF⟩
    · obtain ⟨q', rq', aq'⟩ := h.memory
      refine ⟨q', ?_, aq'⟩
      have := kF.read pb (off + 0) 0 .ptr plt id (outs1 0 .ptr (by simp [ptr_width]))
      rw [Nat.add_zero] at this
      rw [this]; exact rq'
    · rw [kF.read pb _ 0 .ptr plt id (outs1 8 .ptr (by simp [ptr_width]))]; exact ri
    · rw [kF.read pb _ 0 u64 plt id (outs1 24 u64 (by simp))]; exact h.cap
    · have rroot14 : m14.Root rb nr := I14.keeps.root rb nr rlt id rroot
      have om14 : OptMut m14 (.ptr rb roff 0) ox (some x) := by
        refine OptMut.of_block_eq om12 ?_
        rw [o14 rb (by nx), othb rb rne, otha rb rne, Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
      have rroot15 : m15.Root rb nr := wr15.keeps.root rb nr (by nx) rroot14
      exact OptMut.of_block_eq (OptMut.of_keeps om14 wr15.keeps (by nx) (apq rb rnh') rroot15) (release_low I15.above rlt)
    · intro r hr
      simp only [rs1, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl | rfl
      · exact Or.inl ⟨_, by simp, Within.refl _ _⟩
      · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, fun _ _ _ e => by cases e; exact ⟨off, 0, rfl, by omega, by omega⟩⟩
      · exact Or.inr fun qb _ _ e => by rw [hq] at e; cases e; exact ri

/-! ## `grownCapacity` -/

/-- What `grownCapacity(required)` needs: a fresh memory; `this`, in a block its root may read, whose
`capacity_` holds `cap`, small enough that doubling it does not wrap; and a `std::size_t`. -/
def GrowPre (pb off cap req : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int req] ∧ (∃ n, m.Root pb n ∧ off + 32 ≤ n) ∧
    m.read (.ptr pb (off + 24) 0) u64 = some (.int cap) ∧ cap < 2 ^ 63 ∧ req < 2 ^ 64

/-- It returns what `Vec.grown` gives, with the minimum of 16 `int`s, a cache line's, and only loads. -/
def GrowPost (cap req : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some w), m' => w = .int (TbcDs.Vec.grown 16 cap req) ∧ Loads m m'
  | _, _ => False

theorem grow_correct (P : Program) (pb off cap req : Nat) :
    Triple P grownCapacityFn (GrowPre pb off cap req) (GrowPost cap req) := by
  intro orc m vs k ⟨fresh, hvs, ⟨n, root, fits⟩, rc, clt, rlt⟩
  subst hvs
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : grownCapacityFn.accepts [.ptr pb off 0, .int req] = true := by
    simp [Func.accepts, grownCapacityFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals grownCapacityFn.locals [.ptr pb off 0, .int req]).1
  let fr := entry grownCapacityFn m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int req) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `live 3`, `2` into the latter.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, grownCapacityFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, grownCapacityFn]) h2 (by simp [fr, grownCapacityFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have s21 : Slot m1 fr1 2 mE.next u64 := live_slot h2 (by simp [fr, grownCapacityFn])
  have h3 : fr1.locals[3]? = some (m.next + 3) := by simp [fr1, fr, grownCapacityFn]
  have step2 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr1) (m := m1) (ty := u64)
    (by simp [fr1, fr, grownCapacityFn]) h3 (by simp [fr1, fr, grownCapacityFn])
  let m2 := (m1.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  have e_m2 : m2.next = m1.next + 1 := by simp [m2]
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 3 m1.next }.next
  have I2 : Inv [] (fun _ => False) m m2 fr2.locals := I1.live h3 _
  have s22 : Slot m2 fr2 2 mE.next u64 := ⟨⟨by
      show (fr1.locals.set 3 m1.next)[2]? = some mE.next
      rw [List.getElem?_set_ne (by decide)]; exact s21.loc.1, s21.loc.2⟩,
    Mem.Own.of_block_eq (by rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]) s21.own,
    by rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]; exact s21.size⟩
  obtain ⟨m3, hw3, v33, o3, n3, f3, a3⟩ := (live_slot h3 (by simp [fr1, fr, grownCapacityFn]) :
    Slot m2 fr2 3 m1.next u64).store (v := .int 2) rfl
  have step3 : P.step orc { mem := m2, made := k, stack := [fr2], status := .running } =
      { mem := m3, made := k, stack := [fr2.next], status := .running } :=
    step_stmt (by simp [fr2, fr1, fr, grownCapacityFn]) (by simp)
      (exec_assign (rvalue_cast_eq (int_const 2) (wrap64 (a := 2) (by omega))) hw3)
  have I3 : Inv [] (fun _ => False) m m3 fr2.locals := I2.local_ (fun b lt => o3 b (by nx)) (f3 I2.fresh) a3 (by nx)
  have v03 : Val m3 fr2.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v0.live (by decide) (by nx) (by nx)).live (by decide) (by nx) (by nx)).of_block_eq (o3 _ (by nx))).next
  have v13 : Val m3 fr2.next 1 (m.next + 1) u64 (.int req) :=
    (((v1.live (by decide) (by nx) (by nx)).live (by decide) (by nx) (by nx)).of_block_eq (o3 _ (by nx))).next
  -- `live 4`, `capacity_ * 2` into it, then into `grown`.
  let fr3 := fr2.next
  have h4 : fr3.locals[4]? = some (m.next + 4) := by simp [fr3, fr2, fr1, fr, grownCapacityFn]
  have step4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr3) (m := m3) (ty := u64)
    (by simp [fr3, fr2, fr1, fr, grownCapacityFn]) h4 (by simp [fr3, fr2, fr1, fr, grownCapacityFn])
  let m4 := (m3.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
  have e_m4 : m4.next = m3.next + 1 := by simp [m4]
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 4 m3.next }.next
  have I4 : Inv [] (fun _ => False) m m4 fr4.locals := I3.live h4 _
  have v04 : Val m4 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) := v03.live (by decide) (by nx) (by nx)
  have v34 : Val m4 fr4 3 m1.next u64 (.int 2) := v33.next.live (by decide) (by nx) (by nx)
  have rc4 : m4.read (.ptr pb (off + 24) 0) u64 = some (.int cap) := by
    rw [I4.keeps.read pb _ 0 u64 plt id (by simp)]; exact rc
  obtain ⟨m4a, op4, hl4, -, nx4, -, -⟩ :=
    operand_field v04.loc v04.own v04.read ((I4.keeps.root pb n plt id root).canRead off) rc4
  obtain ⟨m5, hw5, v45, o5, n5, f5, a5⟩ := ((live_slot h4 (by simp [fr3, fr2, fr1, fr, grownCapacityFn]) :
    Slot m4 fr4 4 m3.next u64).of_load hl4).store (v := .int ((cap * 2 : Nat) : Int))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
      { mem := m5, made := k, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, grownCapacityFn]) (by simp)
      (exec_assign (rvalue_binop' (int_of_operand op4) (v34.of_load hl4).int
        (mul_eval (a := cap) (b := 2) (by omega) (by omega) (by omega))) hw5)
  have I5 : Inv [] (fun _ => False) m m5 fr4.locals :=
    (I4.load hl4).local_ (fun b lt => o5 b (by nx)) (f5 (I4.load hl4).fresh) a5 (by nx)
  have e25 : m5.blocks mE.next = m2.blocks mE.next := by
    rw [o5 _ (by nx), Mem.Own.load_eq (Mem.Own.of_block_eq (by
      rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o3 _ (by nx)]) s22.own) hl4,
      Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o3 _ (by nx)]
  have s25 : Slot m5 fr4.next 2 mE.next u64 := ⟨⟨by
      show ((fr3.locals.set 4 m3.next))[2]? = some mE.next
      rw [List.getElem?_set_ne (by decide)]; exact s22.loc.1, s22.loc.2⟩,
    Mem.Own.of_block_eq e25 s22.own, by rw [e25]; exact s22.size⟩
  obtain ⟨m6, hw6, v26, o6, n6, f6, a6⟩ := s25.store (v := .int ((cap * 2 : Nat) : Int))
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step6 : P.step orc { mem := m5, made := k, stack := [fr4.next], status := .running } =
      { mem := m6, made := k, stack := [fr4.next.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, grownCapacityFn]) (by simp) (exec_assign (rvalue_use v45.next.operand) hw6)
  have I6 : Inv [] (fun _ => False) m m6 fr4.locals := I5.local_ (fun b lt => o6 b (by nx)) (f6 I5.fresh) a6 (by nx)
  have v16 : Val m6 fr4.next.next 1 (m.next + 1) u64 (.int req) :=
    ((((v13.live (by decide) (by nx) (by nx)).of_load hl4).of_block_eq (o5 _ (by nx))).of_block_eq (o6 _ (by nx))).next.next
  -- `live 5`, `grown < required` into it.
  let fr6 := fr4.next.next
  have h5 : fr6.locals[5]? = some (m.next + 5) := by simp [fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]
  have step7 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr6) (m := m6) (ty := bool)
    (by simp [fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) h5 (by simp [fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn])
  let m7 := (m6.endBlock (m.next + 5)).alloc (Blk.fresh .«local» bool.width)
  have e_m7 : m7.next = m6.next + 1 := by simp [m7]
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 5 m6.next }.next
  have I7 : Inv [] (fun _ => False) m m7 fr7.locals := I6.live h5 _
  have v27 : Val m7 fr7 2 mE.next u64 (.int ((cap * 2 : Nat) : Int)) := v26.next.live (by decide) (by nx) (by nx)
  have v17 : Val m7 fr7 1 (m.next + 1) u64 (.int req) := v16.live (by decide) (by nx) (by nx)
  let c : Int := if cap * 2 < req then 1 else 0
  obtain ⟨m8, hw8, v58, o8, n8, f8, a8⟩ := (live_slot h5 (by simp [fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) :
    Slot m7 fr7 5 m6.next bool).store (v := .int c) (by simp only [c]; split <;> rfl)
  have step8 : P.step orc { mem := m7, made := k, stack := [fr7], status := .running } =
      { mem := m8, made := k, stack := [fr7.next], status := .running } :=
    step_stmt (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) (by simp)
      (exec_assign (rvalue_binop' v27.int v17.int (lt_eval (by omega) rlt)) hw8)
  have I8 : Inv [] (fun _ => False) m m8 fr7.locals := I7.local_ (fun b lt => o8 b (by nx)) (f8 I7.fresh) a8 (by nx)
  have v28 : Val m8 fr7.next 2 mE.next u64 (.int ((cap * 2 : Nat) : Int)) := (v27.of_block_eq (o8 _ (by nx))).next
  have v18 : Val m8 fr7.next 1 (m.next + 1) u64 (.int req) := (v17.of_block_eq (o8 _ (by nx))).next
  have step9 : P.step orc { mem := m8, made := k, stack := [fr7.next], status := .running } =
      { mem := m8, made := k, stack := [fr7.next.jump (if c = 0 then 2 else 1)], status := .running } :=
    step_branch' (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) v58.next.int
  have hrun : ∀ j, P.run orc (9 + j) (grownCapacityFn.call m [.ptr pb off 0, .int req] k) =
      P.run orc j { mem := m8, made := k, stack := [fr7.next.jump (if c = 0 then 2 else 1)], status := .running } := by
    intro j
    rw [enter_call k acc, show 9 + j = 1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + j)))))))) by omega, run_add, run_one,
      step1, run_add, run_one, step2, run_add, run_one, step3, run_add, run_one, step4, run_add, run_one, step5, run_add,
      run_one, step6, run_add, run_one, step7, run_add, run_one, step8, run_add, run_one, step9]
  -- From block 2 with `grown` holding `g1`: the larger of it and 16, returned.
  let fr9 := fr7.next.jump 2
  have tail : ∀ (mt : Mem) (kt g1 : Nat), Val mt fr9 2 mE.next u64 (.int g1) → Inv [] (fun _ => False) m mt fr9.locals →
      mt.next ≥ m8.next → g1 < 2 ^ 64 → ∃ j mF, P.run orc j { mem := mt, made := kt, stack := [fr9], status := .running } =
        { mem := mF, made := kt, stack := [], status := .ret (some (.int (max g1 16))) } ∧ Loads m mF := by
    intro mt kt g1 vg It nt glt
    have h6 : fr9.locals[6]? = some (m.next + 6) := by simp [fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]
    have stepA := step_live (P := P) (o := orc) (k := kt) (more := []) (fr := fr9) (m := mt) (ty := bool)
      (by simp [fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) h6
      (by simp [fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn])
    let t1 := (mt.endBlock (m.next + 6)).alloc (Blk.fresh .«local» bool.width)
    have e_t1 : t1.next = mt.next + 1 := by simp [t1]
    let g1f : Frame := { fr9 with locals := fr9.locals.set 6 mt.next }.next
    have J1 : Inv [] (fun _ => False) m t1 g1f.locals := It.live h6 _
    have vg1 : Val t1 g1f 2 mE.next u64 (.int g1) := vg.live (by decide) (by nx) (by nx)
    let d : Int := if g1 < 16 then 1 else 0
    obtain ⟨t2, hw, v6, ot, nt2, ft, at2⟩ := (live_slot h6 (by simp [fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) :
      Slot t1 g1f 6 mt.next bool).store (v := .int d) (by simp only [d]; split <;> rfl)
    have stepB : P.step orc { mem := t1, made := kt, stack := [g1f], status := .running } =
        { mem := t2, made := kt, stack := [g1f.next], status := .running } :=
      step_stmt (by simp [g1f, fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) (by simp)
        (exec_assign (rvalue_binop' vg1.int (int_const 16) (lt_eval (b := 16) glt (by omega))) hw)
    have J2 : Inv [] (fun _ => False) m t2 g1f.locals := J1.local_ (fun b lt => ot b (by nx)) (ft J1.fresh) at2 (by nx)
    have vg2 : Val t2 g1f.next 2 mE.next u64 (.int g1) := (vg1.of_block_eq (ot _ (by nx))).next
    have stepC : P.step orc { mem := t2, made := kt, stack := [g1f.next], status := .running } =
        { mem := t2, made := kt, stack := [g1f.next.jump (if d = 0 then 4 else 3)], status := .running } :=
      step_branch' (by simp [g1f, fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) v6.next.int
    by_cases small : g1 < 16
    · have d1 : d = 1 := by simp [d, small]
      obtain ⟨t3, hw3, vg3, ot3, nt3, ft3, at3⟩ := (vg2.jump 3).toSlot.store (v := .int 16)
        (by simp [MemTy.admits, TbcCore.IntTy.holds])
      have stepD : P.step orc { mem := t2, made := kt, stack := [g1f.next.jump 3], status := .running } =
          { mem := t3, made := kt, stack := [(g1f.next.jump 3).next], status := .running } :=
        step_stmt (by simp [g1f, fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) (by simp)
          (exec_assign rvalue_const hw3)
      have J3 : Inv [] (fun _ => False) m t3 g1f.locals := J2.local_ (fun b lt => ot3 b (by nx)) (ft3 J2.fresh) at3 (by nx)
      have stepE : P.step orc { mem := t3, made := kt, stack := [(g1f.next.jump 3).next], status := .running } =
          { mem := t3, made := kt, stack := [(g1f.next.jump 3).next.jump 4], status := .running } :=
        step_goto' (by simp [g1f, fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn])
      have stepF : P.step orc { mem := t3, made := kt, stack := [(g1f.next.jump 3).next.jump 4], status := .running } =
          { mem := t3.release ((g1f.next.jump 3).next.jump 4), made := kt, stack := [],
            status := .ret (some (.int 16)) } :=
        step_ret' (by simp [g1f, fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn])
          (vg3.retarget (fr' := (g1f.next.jump 3).next.jump 4) rfl rfl).operand
      obtain ⟨kF, freshF, deadF, nextF⟩ := J3.release (fr := (g1f.next.jump 3).next.jump 4) rfl
      refine ⟨6, _, ?_, Loads.of_all kF.all freshF nextF deadF⟩
      rw [show (max (g1 : Int) 16) = 16 by omega]
      show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc (P.step orc _))))) = _
      rw [stepA, stepB, stepC, d1, show (if (1 : Int) = 0 then 4 else 3) = 3 from rfl, stepD, stepE, stepF]
    · have d0 : d = 0 := by simp [d, small]
      have stepF : P.step orc { mem := t2, made := kt, stack := [g1f.next.jump 4], status := .running } =
          { mem := t2.release (g1f.next.jump 4), made := kt, stack := [], status := .ret (some (.int g1)) } :=
        step_ret' (by simp [g1f, fr9, fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn])
          (vg2.retarget (fr' := g1f.next.jump 4) rfl rfl).operand
      obtain ⟨kF, freshF, deadF, nextF⟩ := J2.release (fr := g1f.next.jump 4) rfl
      refine ⟨4, _, ?_, Loads.of_all kF.all freshF nextF deadF⟩
      rw [show (max (g1 : Int) 16) = g1 by omega]
      show P.step orc (P.step orc (P.step orc (P.step orc _))) = _
      rw [stepA, stepB, stepC, d0, show (if (0 : Int) = 0 then 4 else 3) = 4 from rfl, stepF]
  by_cases less : cap * 2 < req
  · have c1 : c = 1 := by simp [c, less]
    obtain ⟨m9, hw9, v29, o9, n9, f9, a9⟩ := v28.toSlot.retarget (fr' := fr7.next.jump 1) rfl rfl |>.store
      (v := .int req) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step10 : P.step orc { mem := m8, made := k, stack := [fr7.next.jump 1], status := .running } =
        { mem := m9, made := k, stack := [(fr7.next.jump 1).next], status := .running } :=
      step_stmt (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn]) (by simp)
        (exec_assign (rvalue_use (v18.jump 1).operand) hw9)
    have I9 : Inv [] (fun _ => False) m m9 fr7.locals := I8.local_ (fun b lt => o9 b (by nx)) (f9 I8.fresh) a9 (by nx)
    have step11 : P.step orc { mem := m9, made := k, stack := [(fr7.next.jump 1).next], status := .running } =
        { mem := m9, made := k, stack := [fr9], status := .running } :=
      step_goto' (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, grownCapacityFn])
    obtain ⟨j, mF, hj, ld⟩ := tail m9 k req (v29.retarget (fr' := fr9) rfl rfl) I9 (by nx) rlt
    refine ⟨9 + (1 + (1 + j)), .ret (some (.int (max req 16))), ?_, ?_⟩
    · rw [hrun, c1, show (if (1 : Int) = 0 then 2 else 1) = 1 from rfl, run_add, run_one, step10, run_add, run_one,
        step11, hj]
      exact ⟨rfl, rfl⟩
    · rw [hrun, c1, show (if (1 : Int) = 0 then 2 else 1) = 1 from rfl, run_add, run_one, step10, run_add, run_one,
        step11, hj]
      exact ⟨by simp [TbcDs.Vec.grown]; omega, ld⟩
  · have c0 : c = 0 := by simp [c, less]
    obtain ⟨j, mF, hj, ld⟩ := tail m8 k (cap * 2) (v28.retarget (fr' := fr9) rfl rfl) I8 (Nat.le_refl _) (by omega)
    refine ⟨9 + j, .ret (some (.int (max (cap * 2) 16))), ?_, ?_⟩
    · rw [hrun, c0, show (if (0 : Int) = 0 then 2 else 1) = 2 from rfl, hj]
      exact ⟨rfl, rfl⟩
    · rw [hrun, c0, show (if (0 : Int) = 0 then 2 else 1) = 2 from rfl, hj]
      exact ⟨by simp [TbcDs.Vec.grown]; omega, ld⟩

/-! ## `relocate` -/

/-- What `relocate(source, count, target)` needs: a fresh memory; when there is a value to move, the
source's `4 * count` bytes in a block a tag may read, the target's in another a tag may write. -/
def RelocPre (s t : Value) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [s, .int c, t] ∧ MemTy.ptr.admits s = true ∧ MemTy.ptr.admits t = true ∧ 4 * c < 2 ^ 64 ∧
    (0 < c → ∃ sb soff st tb toff tt, s = .ptr sb soff st ∧ t = .ptr tb toff tt ∧ sb ≠ tb ∧ m.CanRead s ∧
      m.CanWrite t ∧ soff + 4 * c ≤ (m.blocks sb).size ∧ toff + 4 * c ≤ (m.blocks tb).size)

/-- It copies the source's `4 * count` bytes, cell by cell, to the target's, which the target's tag may
still write, and writes nothing else; it neither traps nor throws. -/
def RelocPost (s t : Value) (c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∀ sb soff st tb toff tt, s = .ptr sb soff st → t = .ptr tb toff tt → ∀ j ty, j + ty.width ≤ 4 * c →
        m'.read (.ptr tb (toff + j) tt) ty = m.read (.ptr sb (soff + j) st) ty) ∧
      Keeps m.next m m' t (4 * c) ∧ (0 < c → m'.CanWrite t) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem reloc_correct (P : Program) (nm : P.find "memcpy" = none) (s t : Value) (c : Nat) :
    Triple P relocateFn (RelocPre s t c) (RelocPost s t c) := by
  intro orc m vs k ⟨fresh, hvs, as, at', cl, hc⟩
  subst hvs
  have acc : relocateFn.accepts [s, .int c, t] = true := by
    simp only [Func.accepts, relocateFn]
    simp [as, at']
    simp [MemTy.admits, TbcCore.IntTy.holds]
    omega
  let mE := (m.allocLocals relocateFn.locals [s, .int c, t]).1
  let fr := entry relocateFn m
  have nextE : mE.next = m.next + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr s := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) .ptr t := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have lowE : ∀ b, b < m.next → mE.blocks b = m.blocks b := fun b lt => enter_low lt
  -- `live 3`, `0` into it.
  have h3 : fr.locals[3]? = some (m.next + 3) := by simp [fr, relocateFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, relocateFn]) h3 (by simp [fr, relocateFn])
  let m1 := (mE.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h3 _
  obtain ⟨m2, hw2, v32, o2, n2, f2, a2⟩ := (live_slot h3 (by simp [fr, relocateFn]) : Slot m1 fr1 3 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, relocateFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals := I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (by nx)
  have low2 : ∀ b, b < m.next → m2.blocks b = m.blocks b := fun b lt => by
    rw [o2 b (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), lowE b lt]
  -- `live 4`, `count == 0` into it.
  let fr2 := fr1.next
  have h4 : fr2.locals[4]? = some (m.next + 4) := by simp [fr2, fr1, fr, relocateFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := bool)
    (by simp [fr2, fr1, fr, relocateFn]) h4 (by simp [fr2, fr1, fr, relocateFn])
  let m3 := (m2.endBlock (m.next + 4)).alloc (Blk.fresh .«local» bool.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 4 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h4 _
  have v13 : Val m3 fr3 1 (m.next + 1) u64 (.int c) :=
    ((v1.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have v33 : Val m3 fr3 3 mE.next u64 (.int 0) := v32.next.live (by decide) (by nx) (by nx)
  let d : Int := if c = 0 then 1 else 0
  obtain ⟨m4, hw4, v44, o4, n4, f4, a4⟩ := (live_slot h4 (by simp [fr2, fr1, fr, relocateFn]) :
    Slot m3 fr3 4 m2.next bool).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, relocateFn]) (by simp)
      (exec_assign (rvalue_binop' v13.int v33.int (eq_eval (b := 0) (by omega) (by omega))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals := I3.local_ (fun b lt => o4 b (by nx)) (f4 I3.fresh) a4 (by nx)
  have low4 : ∀ b, b < m.next → m4.blocks b = m.blocks b := fun b lt => by
    rw [o4 b (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), low2 b lt]
  let fr5 := fr3.next.jump (if d = 0 then 2 else 1)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    step_branch' (by simp [fr3, fr2, fr1, fr, relocateFn]) v44.next.int
  have hrun : ∀ j, P.run orc (5 + j) (relocateFn.call m [s, .int c, t] k) =
      P.run orc j { mem := m4, made := k, stack := [fr5], status := .running } := by
    intro j
    rw [enter_call k acc, show 5 + j = 1 + (1 + (1 + (1 + (1 + j)))) by omega, run_add, run_one, step1, run_add, run_one,
      step2, run_add, run_one, step3, run_add, run_one, step4, run_add, run_one, step5]
  by_cases z : c = 0
  · -- Nothing to move.
    have d1 : d = 1 := by simp [d, z]
    have hR : P.run orc 6 (relocateFn.call m [s, .int c, t] k) =
        { mem := m4.release fr5, made := k, stack := [], status := .ret none } := by
      rw [show 6 = 5 + 1 from rfl, hrun, run_one]
      exact step_ret_none' (by simp [fr5, d1, fr3, fr2, fr1, fr, relocateFn])
    refine ⟨6, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨-, freshF, deadF, nextF⟩ := I4.release (fr := fr5) rfl
    refine ⟨fun _ _ _ _ _ _ _ _ j ty le => by have := ty.width_pos; omega, Keeps.of_blocks fun b lt => ?_,
      fun h => absurd h (by omega), freshF, deadF, nextF⟩
    rw [release_low (fr := fr5) I4.above lt, low4 b lt]
  · obtain ⟨sb, soff, st, tb, toff, tt, rfl, rfl, ne, cs, wt, fs, ft⟩ := hc (by omega)
    have d0 : d = 0 := by simp [d, z]
    have tlt : tb < m.next := fresh.lt_of_canRead wt.canRead
    have slt : sb < m.next := fresh.lt_of_canRead cs
    -- `live 5`, `count * sizeof(int)` into it.
    have h5 : fr5.locals[5]? = some (m.next + 5) := by simp [fr5, fr3, fr2, fr1, fr, relocateFn]
    have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m4) (ty := u64)
      (by simp [fr5, d0, fr3, fr2, fr1, fr, relocateFn]) h5 (by simp [fr5, fr3, fr2, fr1, fr, relocateFn])
    let m5 := (m4.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
    have e_m5 : m5.next = m4.next + 1 := by simp [m5]
    let fr6 : Frame := { fr5 with locals := fr5.locals.set 5 m4.next }.next
    have I5 : Inv [] (fun _ => False) m m5 fr6.locals := I4.live h5 _
    have v15 : Val m5 fr6 1 (m.next + 1) u64 (.int c) :=
      ((v13.of_block_eq (o4 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)
    obtain ⟨m6, hw6, v56, o6, n6, f6, a6⟩ := (live_slot h5 (by simp [fr5, fr3, fr2, fr1, fr, relocateFn]) :
      Slot m5 fr6 5 m4.next u64).store (v := .int ((c * 4 : Nat) : Int)) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step7 : P.step orc { mem := m5, made := k, stack := [fr6], status := .running } =
        { mem := m6, made := k, stack := [fr6.next], status := .running } :=
      step_stmt (by simp [fr6, fr5, d0, fr3, fr2, fr1, fr, relocateFn]) (by simp)
        (exec_assign (rvalue_binop' v15.int (int_const 4) (mul_eval (a := c) (b := 4) (by omega) (by omega) (by omega))) hw6)
    have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.local_ (fun b lt => o6 b (by nx)) (f6 I5.fresh) a6 (by nx)
    have low6 : ∀ b, b < m.next → m6.blocks b = m.blocks b := fun b lt => by
      rw [o6 b (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), low4 b lt]
    -- `memcpy(target, source, count * sizeof(int))`.
    let fr7 := fr6.next
    have v07 : Val m6 fr7 0 (m.next + 0) .ptr (.ptr sb soff st) :=
      ((((((v0.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (o4 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)).of_block_eq (o6 _ (by nx)) |>.next
    have v27 : Val m6 fr7 2 (m.next + 2) .ptr (.ptr tb toff tt) :=
      ((((((v2.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (o4 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)).of_block_eq (o6 _ (by nx)) |>.next
    have ev : m6.operands fr7 [.copy (.var 2), .copy (.var 0), .copy (.var 5)] =
        .ok (m6, [.ptr tb toff tt, .ptr sb soff st, .int ((c * 4 : Nat) : Int)]) := by
      have v5' : Val m6 fr7 5 m4.next u64 (.int ((c * 4 : Nat) : Int)) := v56.next
      simp only [Mem.operands, v27.operand, v07.operand, v5'.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨m7, hr7, cp, outd, oth, eqo, same, wr7, can7, root7, own7, nx7⟩ := memcpy_ok (o := orc) (k := k) (m := m6)
      (n := c * 4) (canWrite_of_block_eq (low6 tb tlt) wt) (canRead_of_block_eq (low6 sb slt) cs) (Ne.symm ne)
      (by rw [low6 tb tlt]; omega) (by rw [low6 sb slt]; omega)
    have step8 : P.step orc { mem := m6, made := k, stack := [fr7], status := .running } =
        { mem := m7, made := k, stack := [fr7], status := .ret (some (.ptr tb toff tt)) } :=
      step_extern (dest := none) (by simp [fr7, fr6, fr5, d0, fr3, fr2, fr1, fr, relocateFn]) nm rfl ev hr7
    have step9 : P.step orc { mem := m7, made := k, stack := [fr7], status := .ret (some (.ptr tb toff tt)) } =
        { mem := m7, made := k, stack := [fr7.next], status := .running } :=
      step_resume (g := "memcpy") (args := [.copy (.var 2), .copy (.var 0), .copy (.var 5)])
        (by simp [fr7, fr6, fr5, d0, fr3, fr2, fr1, fr, relocateFn])
    have step10 : P.step orc { mem := m7, made := k, stack := [fr7.next], status := .running } =
        { mem := m7.release fr7.next, made := k, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr7, fr6, fr5, d0, fr3, fr2, fr1, fr, relocateFn])
    have hR : P.run orc (5 + (1 + (1 + (1 + (1 + 1))))) (relocateFn.call m [.ptr sb soff st, .int c, .ptr tb toff tt] k) =
        { mem := m7.release fr7.next, made := k, stack := [], status := .ret none } := by
      rw [hrun, run_add, run_one, step6, run_add, run_one, step7, run_add, run_one, step8, run_two, step9, step10]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    -- What the copy keeps, as `Keeps` of the target's bytes.
    have kmc : Keeps m6.next m6 m7 (.ptr tb toff tt) (4 * c) := by
      refine ⟨fun b o t' ty lt out => ?_, fun b o t' lt ap c' => ?_, fun b k' lt r => root7 b k' r,
        fun b lt ow => own7 b ow, fun b lt d' => by rw [(same b).1]; exact d', fun b lt => (same b).2.2⟩
      · by_cases e : b = tb
        · subst e
          rcases out _ _ _ rfl with h | h | h
          · exact absurd rfl h
          · exact outd o ty t' (Or.inl h)
          · exact outd o ty t' (Or.inr (by omega))
        · exact oth b o t' ty e
      · exact can7 b o t' (ap _ _ _ rfl) c'
    have fresh7 : m7.Fresh := I6.fresh.extern hr7
    have I7 : Inv [(.ptr tb toff tt, 4 * c)] (fun _ => False) m m7 fr6.locals :=
      (I6.weaken (by simp) (by simp)).call (KeepsOut.of_keeps kmc ⟨4 * c, by simp, Nat.le_refl _⟩)
        (fun b le => fresh7 b (by rw [nx7]; exact le)) fresh7 (Nat.le_of_eq nx7.symm)
    obtain ⟨kF, freshF, deadF, nextF⟩ := I7.release (fr := fr7.next) rfl
    refine ⟨fun sb' soff' st' tb' toff' tt' es et j ty le => ?_, kF.single, fun _ => ?_, freshF, deadF, nextF⟩
    · cases es; cases et
      rw [read_of_block_eq (release_low (fr := fr7.next) I7.above tlt), cp j ty tt (by omega),
        read_of_block_eq (low6 sb slt)]
      exact Mem.read_tag _ _ _ _ _ _
    · exact canWrite_of_block_eq (release_low (fr := fr7.next) I7.above tlt) wr7

/-! ## `Vec::allocate` -/

theorem div_eval {a : Nat} (ha : a < 2 ^ 64) :
    TbcCore.BinOp.eval .div ⟨64, false⟩ a 4 = .ok ((a / 4 : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.divide, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1]
  have e4 : (4 : Int) % 2 ^ 64 = 4 := by decide
  rw [e4]
  simp
  omega

/-- The most `int`s an allocation's byte count holds: `std::numeric_limits<std::size_t>::max() / 4`. -/
def maxCount : Nat := (2 ^ 64 - 1) / 4

/-- A frame from `m` that has allocated `hb` keeps it alive with its locals. -/
theorem Inv.alloc {rs : List (Value × Nat)} {own : Nat → Prop} {m m1 m2 : Mem} {l : List Nat} {n : Nat} {hb : Nat}
    (h : Inv rs own m m1 l) (al : Alloc m1 m2 n (.ptr hb 0 0)) : Inv rs own m m2 (hb :: l) ∧ m1.next ≤ hb ∧
      m2.blocks hb = Blk.fresh .heap n ∧ hb ∉ l := by
  rcases al.confined h.conf with ⟨e, -⟩ | ⟨hb', e, le, blk, c⟩
  · cases e
  · cases e
    have hblt : hb < m2.next := Nat.lt_of_not_le fun h' => by have := al.fresh hb h'; rw [blk] at this; cases this
    refine ⟨⟨al.fresh, c, h.keeps.trans (KeepsOut.of_eq fun b lt => al.low b (by have := h.next; omega)),
      by have := h.next; have := al.next; omega, fun b hb'' => ?_, fun b hb'' => ?_⟩, le, blk,
      fun hm => by have := h.below hb hm; omega⟩
    · rcases List.mem_cons.1 hb'' with rfl | hl
      · have := h.next; omega
      · exact h.above b hl
    · rcases List.mem_cons.1 hb'' with rfl | hl
      · exact hblt
      · have := h.below b hl; have := al.next; omega

/-- What `allocate(count)` needs: a fresh memory, `this`, whose `memory_` the static call reads, in a
block its root may read, and a `std::size_t`. -/
def VAllocPre (pb off c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int c] ∧ (∃ n, m.Root pb n ∧ off + 8 ≤ n) ∧
    (∃ q, m.read (.ptr pb off 0) .ptr = some q ∧ MemTy.ptr.admits q = true) ∧ c < 2 ^ 64

/-- An allocation from `m` that loaded below it and left `m'`: below `m.next`, `m` up to the permissions
loads change; `v` the start of a fresh heap block of `n` bytes, the only block from `m.next` on alive. -/
structure AllocV (m m' : Mem) (n : Nat) (v : Value) : Prop where
  keeps : KeepsAll m.next m m'
  fresh : m'.Fresh
  next : m.next ≤ m'.next
  result : ∃ hb, m.next ≤ hb ∧ v = .ptr hb 0 0 ∧ m'.blocks hb = Blk.fresh .heap n ∧
    ∀ b, m.next ≤ b → b ≠ hb → (m'.blocks b).alive = false
  small : n ≤ ptrdiffMax

/-- It returns a fresh heap block of `4 * count` bytes, or throws: `std::bad_array_new_length` when the
count's bytes do not fit a `std::size_t`, `std::bad_alloc` when `malloc` gives null; either way it only
loaded and allocated nothing. It never traps. -/
def VAllocPost (c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => c ≤ maxCount ∧ AllocV m m' (4 * c) v
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ maxCount < c) ∨ (e = "std::bad_alloc" ∧ c ≤ maxCount)) ∧
      Loads m m'
  | _, _ => False

set_option maxHeartbeats 1600000 in
theorem valloc_correct (P : Program) (nf : P.find "malloc" = none) (found_m : P.find maxFn.name = some maxFn)
    (found_m2 : P.find maxFn_2.name = some maxFn_2) (found_a : P.find allocateFn_2.name = some allocateFn_2)
    (pb off c : Nat) : Triple P allocateFn (VAllocPre pb off c) (VAllocPost c) := by
  intro orc m vs k ⟨fresh, hvs, ⟨n, root, fits⟩, ⟨q, rq, adq⟩, cl⟩
  subst hvs
  have plt : pb < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : allocateFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, allocateFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals allocateFn.locals [.ptr pb off 0, .int c]).1
  let fr := entry allocateFn m
  have nextE : mE.next = m.next + 11 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `count` held in it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, allocateFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, allocateFn]) h2 (by simp [fr, allocateFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have v11 : Val m1 fr1 1 (m.next + 1) u64 (.int c) := v1.live (by decide) (by nx) (by nx)
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := (live_slot h2 (by simp [fr, allocateFn]) : Slot m1 fr1 2 mE.next u64).store
    (v := .int c) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, allocateFn]) (by simp) (exec_assign (rvalue_use v11.operand) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals := I1.local_ (fun b lt => o2 b (by nx)) (f2 I1.fresh) a2 (by nx)
  -- `live 3`, `std::numeric_limits<std::size_t>::max()` into it.
  let fr2 := fr1.next
  have h3 : fr2.locals[3]? = some (m.next + 3) := by simp [fr2, fr1, fr, allocateFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := u64)
    (by simp [fr2, fr1, fr, allocateFn]) h3 (by simp [fr2, fr1, fr, allocateFn])
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 3 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h3 _
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := k, stack := [fr3], status := .running })
    (dest := some (.var 3)) (args := []) (max_correct P found_m2) rfl rfl (by simp [fr3, fr2, fr1, fr, allocateFn, maxFn]) rfl found_m
    ⟨I3.fresh, rfl⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv4 =>
  cases rv4 with
  | none => exact hp4.elim
  | some w4 =>
  obtain ⟨rfl, un4⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    I3.call (KeepsOut.of_eq fun b lt => un4.low b lt) un4.gone un4.fresh un4.next
  obtain ⟨m5, hw5, v35, o5, n5, f5, a5⟩ := ((live_slot h3 (by simp [fr2, fr1, fr, allocateFn]) :
    Slot m3 fr3 3 m2.next u64).of_block_eq (un4.low _ (by nx))).store (v := .int sizeMax)
      (by simp [MemTy.admits, TbcCore.IntTy.holds, sizeMax])
  have stepR4 : P.step orc { mem := m4, made := k4, stack := [fr3], status := .ret (some (.int sizeMax)) } =
      { mem := m5, made := k4, stack := [fr3.next], status := .running } :=
    step_resume_some (g := maxFn.name) (args := []) (by simp [fr3, fr2, fr1, fr, allocateFn, maxFn]) hw5
  have I5 : Inv [] (fun _ => False) m m5 fr3.locals := I4.local_ (fun b lt => o5 b (by nx)) (f5 I4.fresh) a5 (by nx)
  have n4' : m4.next ≥ m3.next := un4.next
  -- `live 4`, `max / sizeof(int)` into it.
  let fr4 := fr3.next
  have h4 : fr4.locals[4]? = some (m.next + 4) := by simp [fr4, fr3, fr2, fr1, fr, allocateFn]
  have step5 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr4) (m := m5) (ty := u64)
    (by simp [fr4, fr3, fr2, fr1, fr, allocateFn]) h4 (by simp [fr4, fr3, fr2, fr1, fr, allocateFn])
  let m6 := (m5.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
  have e_m6 : m6.next = m5.next + 1 := by simp [m6]
  let fr6 : Frame := { fr4 with locals := fr4.locals.set 4 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.live h4 _
  have v36 : Val m6 fr6 3 m2.next u64 (.int sizeMax) := v35.next.live (by decide) (by nx) (by nx)
  obtain ⟨m7, hw7, v47, o7, n7, f7, a7⟩ := (live_slot h4 (by simp [fr4, fr3, fr2, fr1, fr, allocateFn]) :
    Slot m6 fr6 4 m5.next u64).store (v := .int ((sizeMax.toNat / 4 : Nat) : Int))
      (by simp [MemTy.admits, TbcCore.IntTy.holds, sizeMax])
  have step6 : P.step orc { mem := m6, made := k4, stack := [fr6], status := .running } =
      { mem := m7, made := k4, stack := [fr6.next], status := .running } :=
    step_stmt (by simp [fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) (by simp)
      (exec_assign (rvalue_binop' v36.int (int_const 4) (div_eval (a := sizeMax.toNat) (by simp [sizeMax]))) hw7)
  have I7 : Inv [] (fun _ => False) m m7 fr6.locals := I6.local_ (fun b lt => o7 b (by nx)) (f7 I6.fresh) a7 (by nx)
  -- `live 5`, `max / sizeof(int) < count` into it.
  let fr7 := fr6.next
  have h5 : fr7.locals[5]? = some (m.next + 5) := by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]
  have step7 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr7) (m := m7) (ty := bool)
    (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) h5 (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
  let m8 := (m7.endBlock (m.next + 5)).alloc (Blk.fresh .«local» bool.width)
  have e_m8 : m8.next = m7.next + 1 := by simp [m8]
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 5 m7.next }.next
  have I8 : Inv [] (fun _ => False) m m8 fr8.locals := I7.live h5 _
  have v48 : Val m8 fr8 4 m5.next u64 (.int ((sizeMax.toNat / 4 : Nat) : Int)) :=
    v47.next.live (by decide) (by nx) (by nx)
  have v28 : Val m8 fr8 2 mE.next u64 (.int c) :=
    ((((((v22.next.live (by decide) (by nx) (by nx)).of_block_eq (un4.low _ (by nx))).of_block_eq (o5 _ (by nx))).next.live
      (by decide) (by nx) (by nx)).of_block_eq (o7 _ (by nx))).next).live (by decide) (by nx) (by nx)
  have mc : sizeMax.toNat / 4 = maxCount := by simp [sizeMax, maxCount]
  let d : Int := if maxCount < c then 1 else 0
  obtain ⟨m9, hw9, v59, o9, n9, f9, a9⟩ := (live_slot h5 (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) :
    Slot m8 fr8 5 m7.next bool).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step8 : P.step orc { mem := m8, made := k4, stack := [fr8], status := .running } =
      { mem := m9, made := k4, stack := [fr8.next], status := .running } :=
    step_stmt (by simp [fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .lt) (ty := ⟨64, false⟩) v48.int v28.int
        (by rw [mc]; exact lt_eval (by simp [maxCount]) cl)) hw9)
  have I9 : Inv [] (fun _ => False) m m9 fr8.locals := I8.local_ (fun b lt => o9 b (by nx)) (f9 I8.fresh) a9 (by nx)
  let fr9 := fr8.next.jump (if d = 0 then 2 else 1)
  have step9 : P.step orc { mem := m9, made := k4, stack := [fr8.next], status := .running } =
      { mem := m9, made := k4, stack := [fr9], status := .running } :=
    step_branch' (by simp [fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) v59.next.int
  have hrun : ∀ j, P.run orc (3 + (n4 + (1 + (1 + (1 + (1 + (1 + (1 + j)))))))) (allocateFn.call m [.ptr pb off 0, .int c] k) =
      P.run orc j { mem := m9, made := k4, stack := [fr9], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run_three, step1, step2, step3, run_add, hs4, run_add, run_one, stepR4, run_add, run_one,
      step5, run_add, run_one, step6, run_add, run_one, step7, run_add, run_one, step8, run_add, run_one, step9]
  by_cases big : maxCount < c
  · -- `throw std::bad_array_new_length{}`.
    have d1 : d = 1 := by simp [d, big]
    have hT : P.run orc 2 { mem := m9, made := k4, stack := [fr9], status := .running } =
        { mem := m9.release fr9, made := k4, stack := [], status := .unwind "std::bad_array_new_length" } := by
      rw [run_two, step_throw' (e := "std::bad_array_new_length")
        (by simp [fr9, d1, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])]
      exact step_unwind_out' (by simp [fr9, d1, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    refine ⟨_, .unwind "std::bad_array_new_length", by rw [hrun, hT]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun, hT]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I9.release (fr := fr9) rfl
    exact ⟨Or.inl ⟨rfl, big⟩, Loads.of_all kF.all freshF nextF deadF⟩
  · have d0 : d = 0 := by simp [d, big]
    -- `live 6`, `live 7`, `memory_` into the latter.
    have h6 : fr9.locals[6]? = some (m.next + 6) := by simp [fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]
    have step10 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr9) (m := m9) (ty := .ptr)
      (by simp [fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) h6
      (by simp [fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    let m10 := (m9.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m10 : m10.next = m9.next + 1 := by simp [m10]
    let fr10 : Frame := { fr9 with locals := fr9.locals.set 6 m9.next }.next
    have I10 : Inv [] (fun _ => False) m m10 fr10.locals := I9.live h6 _
    have s610 : Slot m10 fr10 6 m9.next .ptr := live_slot h6 (by simp [fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    have h7 : fr10.locals[7]? = some (m.next + 7) := by simp [fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]
    have step11 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr10) (m := m10) (ty := .ptr)
      (by simp [fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) h7
      (by simp [fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    let m11 := (m10.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m11 : m11.next = m10.next + 1 := by simp [m11]
    let fr11 : Frame := { fr10 with locals := fr10.locals.set 7 m10.next }.next
    have I11 : Inv [] (fun _ => False) m m11 fr11.locals := I10.live h7 _
    have v011 : Val m11 fr11 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((((((((((v0.live (by decide) (by nx) (by nx)).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (un4.low _ (by nx))).of_block_eq (o5 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq (o7 _ (by nx))).next.live
        (by decide) (by nx) (by nx)).of_block_eq (o9 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx) |>.live
          (by decide) (by nx) (by nx)
    have v111 : Val m11 fr11 1 (m.next + 1) u64 (.int c) :=
      (((((((((v11.of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (un4.low _ (by nx))).of_block_eq (o5 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq (o7 _ (by nx))).next.live
        (by decide) (by nx) (by nx)).of_block_eq (o9 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx) |>.live
          (by decide) (by nx) (by nx)
    have rq11 : m11.read (.ptr pb (off + 0) 0) .ptr = some q := by
      rw [Nat.add_zero, I11.keeps.read pb _ 0 .ptr plt id (by simp)]; exact rq
    obtain ⟨m11a, op11, hl11, -, nx11, -, -⟩ :=
      operand_field v011.loc v011.own v011.read ((I11.keeps.root pb n plt id root).canRead off) rq11
    obtain ⟨m12, hw12, -, o12, n12, f12, a12⟩ := ((live_slot h7 (by
      simp [fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) : Slot m11 fr11 7 m10.next .ptr).of_load hl11).store
        (v := q) adq
    have step12 : P.step orc { mem := m11, made := k4, stack := [fr11], status := .running } =
        { mem := m12, made := k4, stack := [fr11.next], status := .running } :=
      step_stmt (by simp [fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) (by simp)
        (exec_assign (rvalue_use op11) hw12)
    have I12 : Inv [] (fun _ => False) m m12 fr11.locals :=
      (I11.load hl11).local_ (fun b lt => o12 b (by nx)) (f12 (I11.load hl11).fresh) a12 (by nx)
    -- `live 8`, `count * sizeof(int)` into it.
    let fr12 := fr11.next
    have h8 : fr12.locals[8]? = some (m.next + 8) := by
      simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]
    have step13 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr12) (m := m12) (ty := u64)
      (by simp [fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) h8
      (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    let m13 := (m12.endBlock (m.next + 8)).alloc (Blk.fresh .«local» u64.width)
    have e_m13 : m13.next = m12.next + 1 := by simp [m13]
    let fr13 : Frame := { fr12 with locals := fr12.locals.set 8 m12.next }.next
    have I13 : Inv [] (fun _ => False) m m13 fr13.locals := I12.live h8 _
    have v113 : Val m13 fr13 1 (m.next + 1) u64 (.int c) :=
      (((v111.of_load hl11).of_block_eq (o12 _ (by nx))).next).live (by decide) (by nx) (by nx)
    have c4 : c * 4 < 2 ^ 64 := by simp [maxCount] at big; omega
    obtain ⟨m14, hw14, v814, o14, n14, f14, a14⟩ := (live_slot h8 (by
      simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) : Slot m13 fr13 8 m12.next u64).store
        (v := .int ((c * 4 : Nat) : Int)) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step14 : P.step orc { mem := m13, made := k4, stack := [fr13], status := .running } =
        { mem := m14, made := k4, stack := [fr13.next], status := .running } :=
      step_stmt (by simp [fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) (by simp)
        (exec_assign (rvalue_binop' v113.int (int_const 4) (mul_eval (a := c) (b := 4) cl (by omega) c4)) hw14)
    have I14 : Inv [] (fun _ => False) m m14 fr13.locals := I13.local_ (fun b lt => o14 b (by nx)) (f14 I13.fresh) a14 (by nx)
    -- `live 9`, `SystemAllocator::allocate(count * sizeof(int), alignof(int))` into it.
    let fr14 := fr13.next
    have h9 : fr14.locals[9]? = some (m.next + 9) := by
      simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]
    have step15 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr14) (m := m14) (ty := .ptr)
      (by simp [fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) h9
      (by simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    let m15 := (m14.endBlock (m.next + 9)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m15 : m15.next = m14.next + 1 := by simp [m15]
    let fr15 : Frame := { fr14 with locals := fr14.locals.set 9 m14.next }.next
    have I15 : Inv [] (fun _ => False) m m15 fr15.locals := I14.live h9 _
    have v815 : Val m15 fr15 8 m12.next u64 (.int ((c * 4 : Nat) : Int)) := v814.next.live (by decide) (by nx) (by nx)
    have ev15 : m15.operands fr15 [.copy (.var 8), .const 4] = .ok (m15, [.int ((c * 4 : Nat) : Int), .int 4]) := by
      simp only [Mem.operands, v815.operand, operand_const, Res.ok_bind, Res.pure_eq]
    obtain ⟨n16, r16, m16, hp16, ha16⟩ := call_rule (o := orc)
      (s := { mem := m15, made := k4, stack := [fr15], status := .running }) (dest := some (.var 9))
      (allocate_correct P nf ((c * 4 : Nat) : Int) 4) rfl rfl
      (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn, allocateFn_2])
      ev15 found_a ⟨I15.fresh, rfl, by omega, by omega, by decide, by decide⟩
    cases r16 with
    | trap => exact hp16.elim
    | unwind _ => exact hp16.elim
    | ret rv16 =>
    cases rv16 with
    | none => exact hp16.elim
    | some w =>
    have al : Alloc m15 m16 (c * 4) w := by
      have h' : Alloc m15 m16 (((c * 4 : Nat) : Int)).toNat w := hp16
      rwa [Int.toNat_natCast] at h'
    obtain ⟨k16, hs16⟩ := ha16.ret_ex
    have n16' : m15.next ≤ m16.next := al.next
    have adw : MemTy.ptr.admits w = true := by rcases al.result with ⟨rfl, -⟩ | ⟨hb, -, rfl, -⟩ <;> rfl
    have n15 : m15.next ≥ m.next + 11 := by nx
    obtain ⟨m17, hw17, v917, o17, n17, f17, a17⟩ := ((live_slot h9 (by
      simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) :
        Slot m15 fr15 9 m14.next .ptr).of_block_eq (al.low _ (by nx))).store (v := w) adw
    have stepR16 : P.step orc { mem := m16, made := k16, stack := [fr15], status := .ret (some w) } =
        { mem := m17, made := k16, stack := [fr15.next], status := .running } :=
      step_resume_some (g := allocateFn_2.name) (args := [.copy (.var 8), .const 4])
        (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn,
          allocateFn_2]) hw17
    -- `storage`, the variable, takes it.
    have s617 : Slot m17 fr15.next 6 m9.next .ptr :=
      ((((((((s610.live (by decide) (by nx) (by nx)).of_load hl11).of_block_eq (o12 _ (by nx))).next.live (by decide) (by nx)
        (by nx)).of_block_eq (o14 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq (al.low _ (by nx))).of_block_eq
          (o17 _ (by nx))).next
    obtain ⟨m18, hw18, v618, o18, n18, f18, a18⟩ := s617.store (v := w) adw
    have step17 : P.step orc { mem := m17, made := k16, stack := [fr15.next], status := .running } =
        { mem := m18, made := k16, stack := [fr15.next.next], status := .running } :=
      step_stmt (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
        (by simp) (exec_assign (rvalue_use v917.next.operand) hw18)
    -- `live 10`, `storage == nullptr` into it.
    let fr17 := fr15.next.next
    have h10 : fr17.locals[10]? = some (m.next + 10) := by
      simp [fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]
    have step18 := step_live (P := P) (o := orc) (k := k16) (more := []) (fr := fr17) (m := m18) (ty := bool)
      (by simp [fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) h10
      (by simp [fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])
    let m19 := (m18.endBlock (m.next + 10)).alloc (Blk.fresh .«local» bool.width)
    have e_m19 : m19.next = m18.next + 1 := by simp [m19]
    let fr19 : Frame := { fr17 with locals := fr17.locals.set 10 m18.next }.next
    have v619 : Val m19 fr19 6 m9.next .ptr w := v618.next.live (by decide) (by nx) (by nx)
    let e : Int := if w = .null then 1 else 0
    have alive : ∀ hb, w = .ptr hb 0 0 → (m19.blocks hb).alive = true := fun hb ew => by
      rcases al.result with ⟨e0, -⟩ | ⟨hb', le, e1, blk, -⟩
      · rw [ew] at e0; cases e0
      · rw [ew] at e1; cases e1
        have hlt : hb < m16.next := Nat.lt_of_not_le fun h' => by have := al.fresh hb h'; rw [blk] at this; cases this
        rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o18 _ (by nx), o17 _ (by nx), blk]
        rfl
    have hc : m19.ptrCmp .eq w .null = .ok e := by
      rcases al.result with ⟨rfl, -⟩ | ⟨hb, -, rfl, -⟩
      · rfl
      · simp [e, Mem.ptrCmp, ptrEq_ptr_null (alive hb rfl)]
    obtain ⟨m20, hw20, v1020, o20, n20, f20, a20⟩ := (live_slot h10 (by
      simp [fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn]) :
        Slot m19 fr19 10 m18.next bool).store (v := .int e) (by simp only [e]; split <;> rfl)
    have step19 : P.step orc { mem := m19, made := k16, stack := [fr19], status := .running } =
        { mem := m20, made := k16, stack := [fr19.next], status := .running } :=
      step_stmt (by simp [fr19, fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr,
        allocateFn]) (by simp) (exec_assign (rvalue_ptrcmp' v619.operand operand_null hc) hw20)
    let frB := fr19.next.jump (if e = 0 then 4 else 3)
    have step20 : P.step orc { mem := m20, made := k16, stack := [fr19.next], status := .running } =
        { mem := m20, made := k16, stack := [frB], status := .running } :=
      step_branch' (by simp [fr19, fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr,
        allocateFn]) v1020.next.int
    have hrunB : ∀ j, P.run orc (3 + (n4 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + (n16 +
        (1 + (1 + (1 + (1 + (1 + j)))))))))))))))))))) (allocateFn.call m [.ptr pb off 0, .int c] k) =
        P.run orc j { mem := m20, made := k16, stack := [frB], status := .running } := by
      intro j
      rw [hrun, run_add, run_one, step10, run_add, run_one, step11, run_add, run_one, step12, run_add, run_one, step13,
        run_add, run_one, step14, run_add, run_one, step15, run_add, hs16, run_add, run_one, stepR16, run_add, run_one,
        step17, run_add, run_one, step18, run_add, run_one, step19, run_add, run_one, step20]
    have I17 : ∀ L, Inv [] (fun _ => False) m m16 L → Inv [] (fun _ => False) m m18 L := fun L J =>
      (J.local_ (fun b lt => o17 b (by nx)) (f17 J.fresh) a17 (by nx)).local_ (fun b lt => o18 b (by nx))
        (f18 (J.local_ (fun b lt => o17 b (by nx)) (f17 J.fresh) a17 (by nx)).fresh) a18 (by nx)
    rcases al.result with ⟨rfl, dead⟩ | ⟨hb, le, rfl, blk, others⟩
    · -- `malloc` gave null: `throw std::bad_alloc{}`.
      have e1 : e = 1 := by simp [e]
      have I16 : Inv [] (fun _ => False) m m16 fr15.locals :=
        I15.call (KeepsOut.of_eq fun b lt => al.low b (by nx)) dead al.fresh al.next
      have I20 : Inv [] (fun _ => False) m m20 fr19.locals :=
        ((I17 _ I16).live h10 _).local_ (fun b lt => o20 b (by nx)) (f20 ((I17 _ I16).live h10 _).fresh) a20 (by nx)
      have hT : P.run orc 2 { mem := m20, made := k16, stack := [frB], status := .running } =
          { mem := m20.release frB, made := k16, stack := [], status := .unwind "std::bad_alloc" } := by
        rw [run_two, step_throw' (e := "std::bad_alloc") (by simp [frB, e1, fr19, fr17, fr15, fr14, fr13, fr12, fr11, fr10,
          fr9, d0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, allocateFn])]
        exact step_unwind_out' (by simp [frB, e1, fr19, fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4,
          fr3, fr2, fr1, fr, allocateFn])
      refine ⟨_, .unwind "std::bad_alloc", by rw [hrunB, hT]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hrunB, hT]
      obtain ⟨kF, freshF, deadF, nextF⟩ := I20.release (fr := frB) rfl
      exact ⟨Or.inr ⟨rfl, Nat.le_of_not_lt big⟩, Loads.of_all kF.all freshF nextF deadF⟩
    · -- A fresh block: returned.
      have e0 : e = 0 := by simp [e]
      obtain ⟨I16, -, -, hn⟩ := Inv.alloc I15 al
      have hge : m15.next ≤ hb := le
      have hblt : hb < m16.next := Nat.lt_of_not_le fun h' => by have := al.fresh hb h'; rw [blk] at this; cases this
      have n18' : m18.next = m16.next := by rw [n18, n17]
      have I20 : Inv [] (fun _ => False) m m20 (hb :: fr19.locals) :=
        ((I17 _ I16).live (x := 11) h10 _).local_ (fun b lt => o20 b (by nx)) (f20 ((I17 _ I16).live (x := 11) h10 _).fresh)
          a20 (by nx)
      have stepE : P.run orc 1 { mem := m20, made := k16, stack := [frB], status := .running } =
          { mem := m20.release frB, made := k16, stack := [], status := .ret (some (.ptr hb 0 0)) } := by
        rw [run_one]
        exact step_ret' (by simp [frB, e0, fr19, fr17, fr15, fr14, fr13, fr12, fr11, fr10, fr9, d0, fr8, fr7, fr6, fr4, fr3,
          fr2, fr1, fr, allocateFn]) ((v619.of_block_eq (o20 _ (by nx))).retarget (fr' := frB) rfl rfl).operand
      refine ⟨_, .ret (some (.ptr hb 0 0)), by rw [hrunB, stepE]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hrunB, stepE]
      obtain ⟨kF, freshF, deadF, nextF, hbF⟩ := I20.release_but (fr := frB) rfl (Inv.not_mem_set hn (by omega))
      refine ⟨Nat.le_of_not_lt big, ⟨kF.all, freshF, nextF, ⟨hb, by have := n15; omega, rfl, ?_, deadF⟩,
        by have := al.small (by simp); omega⟩⟩
      rw [hbF, o20 _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o18 _ (by nx), o17 _ (by nx), blk,
        show c * 4 = 4 * c by omega]

end TbcHeap.Lowered.VecInt
