import TbcHeap.VecPush
import TbcHeap.Flow
import TbcDs.VecRest

/-!
# The constructors, `truncate`, `clear` and `shrinkToFit` of `Vec<int>`

`Vec(memory)`, the move constructor `Vec(Vec&&)`, `truncate(count)`, `clear()` and `shrinkToFit()` of
`ds::Vec<int, SystemAllocator>`, as `TbcHeap/Lowered/DsInt.lean` holds them, against `TbcDs.Vec` and
`TbcDs/VecRest.lean`. The move constructor goes through `std::exchange` of `int*`, whose triple is
`BoxInt.exchange_correct`, and of `size_t`, whose triple this file proves; `shrinkToFit` through `release`
and `reallocate`, whose triples are `VecInt.release_correct` and `VecInt.realloc_oracle`.
-/

namespace TbcHeap.Lowered.VecEdit

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.VecInt
open TbcHeap.Lowered.BoxInt (u64 ptr_width Fits Mem.Root.canWrite)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-- Arithmetic on block numbers, through the `next` of the memories `live` makes. -/
local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

/-! ## `Vec(memory)` -/

/-- What `Vec(memory)` needs: a fresh memory; `this`, the root of a block of the caller with 32 bytes
there; and the allocator, a pointer. -/
def NewPre (r q : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, q] ∧ (∃ rb roff n, r = .ptr rb roff 0 ∧ m.Root rb n ∧ roff + 32 ≤ n) ∧
    MemTy.ptr.admits q = true

/-- It returns, `this` a `Vec` modeled by `Vec.new`, holding no value, its `items_` null, with `memory` its
allocator; it writes nothing but the `Vec`'s 32 bytes, and neither traps nor throws. -/
def NewPost (r q : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ rb roff, r = .ptr rb roff 0 ∧ VecAt m' rb roff TbcDs.Vec.new [] ∧ m'.read r .ptr = some q ∧
      m'.read (.ptr rb (roff + 8) 0) .ptr = some .null ∧ Writes m m' r 32
  | _, _ => False

theorem new_correct (P : Program) (r q : Value) : Triple P VecFn (NewPre r q) (NewPost r q) := by
  intro orc m vs k ⟨fresh, hvs, ⟨rb, roff, n, hr, root, fits⟩, aq⟩
  subst hvs hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead roff)
  have acc : VecFn.accepts [.ptr rb roff 0, q] = true := by simp [Func.accepts, VecFn, aq]; rfl
  let rs : List (Value × Nat) := [(.ptr rb roff 0, 32)]
  let mE := (m.allocLocals VecFn.locals [.ptr rb roff 0, q]).1
  let fr := entry VecFn m
  have nextE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr q := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have inside : ∀ (j : Nat) (ty : MemTy), j + ty.width ≤ 32 → ∀ pb poff pt qb qoff qt,
      Value.ptr rb roff 0 = .ptr pb poff pt → Value.ptr rb (roff + j) 0 = .ptr qb qoff qt →
        pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 32 := by
    intro j ty hj _ _ _ _ _ _ e e'
    cases e; cases e'
    exact ⟨rfl, by omega, by omega⟩
  -- `memory_ = &memory`.
  obtain ⟨m1, hw1, hs1, rd1, root1, n1, o1⟩ := field_store (k := 0) (ty := .ptr) (v := q) v0
    (Mem.Root.of_block_eq (enter_low rlt) root) (by simp [MemTy.width]; omega) aq
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt (by simp [fr, VecFn]) (by simp) (exec_assign (rvalue_use v1.operand) hw1)
  have I1 : Inv rs (fun _ => False) m m1 fr.locals :=
    I0.store hs1 (List.mem_singleton_self _) (inside 0 .ptr (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  have v01 : Val m1 fr.next 0 (m.next + 0) .ptr (.ptr rb roff 0) := (v0.of_block_eq (o1 _ (by omega))).next
  -- `items_ = nullptr`.
  obtain ⟨m2, hw2, hs2, rd2, root2, n2, o2⟩ := field_store (k := 8) (ty := .ptr) (v := .null) v01 root1
    (by simp [MemTy.width]; omega) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m2, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt (by simp [fr, VecFn]) (by simp) (exec_assign (rvalue_use operand_null) hw2)
  have I2 : Inv rs (fun _ => False) m m2 fr.locals :=
    I1.store hs2 (List.mem_singleton_self _) (inside 8 .ptr (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  -- `live 2`, `0` into it, stored in `size_`.
  let fr2 := fr.next.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr, VecFn]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := u64)
    (by simp [fr2, fr, VecFn]) h2 (by simp [fr2, fr, VecFn])
  let m3 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have I3 : Inv rs (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have b3 : ∀ b, b < m.next → m3.blocks b = m2.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := (live_slot h2 (by simp [fr2, fr, VecFn]) : Slot m3 fr3 2 m2.next u64).store
    (v := .int 0) rfl
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr, VecFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw4)
  have I4 : Inv rs (fun _ => False) m m4 fr3.locals :=
    I3.local_ (fun b lt => o4 b (by nx)) (f4 I3.fresh) a4 (Nat.le_of_eq n4.symm)
  have v04 : Val m4 fr3.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
    ((((v01.of_block_eq (o2 _ (by omega))).next.live (by decide) (by nx) (by nx))).of_block_eq (o4 _ (by nx))).next
  have root4 : m4.Root rb n := Mem.Root.of_block_eq ((o4 rb (by nx)).trans (b3 rb rlt)) root2
  obtain ⟨m5, hw5, hs5, rd5, root5, n5, o5⟩ := field_store (k := 16) (ty := u64) (v := .int 0) v04 root4
    (by simp [MemTy.width]; omega) rfl
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m5, made := k, stack := [fr3.next.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr, VecFn]) (by simp) (exec_assign (rvalue_use v24.next.operand) hw5)
  have I5 : Inv rs (fun _ => False) m m5 fr3.locals :=
    I4.store hs5 (List.mem_singleton_self _) (inside 16 u64 (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  -- `live 3`, `0` into it, stored in `capacity_`.
  let fr5 := fr3.next.next
  have h3 : fr5.locals[3]? = some (m.next + 3) := by simp [fr5, fr3, fr2, fr, VecFn]
  have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m5) (ty := u64)
    (by simp [fr5, fr3, fr2, fr, VecFn]) h3 (by simp [fr5, fr3, fr2, fr, VecFn])
  let m6 := (m5.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have I6 : Inv rs (fun _ => False) m m6 fr6.locals := I5.live h3 _
  have b6 : ∀ b, b < m.next → m6.blocks b = m5.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
  obtain ⟨m7, hw7, v37, o7, n7, f7, a7⟩ := (live_slot h3 (by simp [fr5, fr3, fr2, fr, VecFn]) :
    Slot m6 fr6 3 m5.next u64).store (v := .int 0) rfl
  have step7 : P.step orc { mem := m6, made := k, stack := [fr6], status := .running } =
      { mem := m7, made := k, stack := [fr6.next], status := .running } :=
    step_stmt (by simp [fr6, fr5, fr3, fr2, fr, VecFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw7)
  have I7 : Inv rs (fun _ => False) m m7 fr6.locals :=
    I6.local_ (fun b lt => o7 b (by nx)) (f7 I6.fresh) a7 (Nat.le_of_eq n7.symm)
  have v07 : Val m7 fr6.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
    (((v04.next.of_block_eq (o5 _ (by omega))).live (by decide) (by nx) (by nx)).of_block_eq (o7 _ (by nx))).next
  have root7 : m7.Root rb n := Mem.Root.of_block_eq ((o7 rb (by nx)).trans (b6 rb rlt)) root5
  obtain ⟨m8, hw8, hs8, rd8, root8, n8, o8⟩ := field_store (k := 24) (ty := u64) (v := .int 0) v07 root7
    (by simp [MemTy.width]; omega) rfl
  have step8 : P.step orc { mem := m7, made := k, stack := [fr6.next], status := .running } =
      { mem := m8, made := k, stack := [fr6.next.next], status := .running } :=
    step_stmt (by simp [fr6, fr5, fr3, fr2, fr, VecFn]) (by simp) (exec_assign (rvalue_use v37.next.operand) hw8)
  have I8 : Inv rs (fun _ => False) m m8 fr6.locals :=
    I7.store hs8 (List.mem_singleton_self _) (inside 24 u64 (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  have stepE : P.step orc { mem := m8, made := k, stack := [fr6.next.next], status := .running } =
      { mem := m8.release fr6.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr6, fr5, fr3, fr2, fr, VecFn])
  have hR : P.run orc (1 + (1 + (1 + (1 + (1 + (1 + (1 + (1 + 1)))))))) (VecFn.call m [.ptr rb roff 0, q] k) =
      { mem := m8.release fr6.next.next, made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, run_one, step2, run_add, run_one, step3, run_add, run_one,
      step4, run_add, run_one, step5, run_add, run_one, step6, run_add, run_one, step7, run_two, step8, stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I8.release (fr := fr6.next.next) rfl
  have relF : (m8.release fr6.next.next).blocks rb = m8.blocks rb := release_low I8.above rlt
  have rF0 : (m8.release fr6.next.next).read (.ptr rb roff 0) .ptr = some q := by
    rw [read_of_block_eq relF, read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o7 rb (by nx)),
      read_of_block_eq (b6 rb rlt), read_store_disjoint hs5 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o4 rb (by nx)), read_of_block_eq (b3 rb rlt),
      read_store_disjoint hs2 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp [MemTy.width])]
    simpa using rd1
  have rF8 : (m8.release fr6.next.next).read (.ptr rb (roff + 8) 0) .ptr = some .null := by
    rw [read_of_block_eq relF, read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o7 rb (by nx)),
      read_of_block_eq (b6 rb rlt), read_store_disjoint hs5 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o4 rb (by nx)), read_of_block_eq (b3 rb rlt)]
    exact rd2
  have rF16 : (m8.release fr6.next.next).read (.ptr rb (roff + 16) 0) u64 = some (.int 0) := by
    rw [read_of_block_eq relF, read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp [MemTy.width]), read_of_block_eq (o7 rb (by nx)), read_of_block_eq (b6 rb rlt)]
    exact rd5
  have rF24 : (m8.release fr6.next.next).read (.ptr rb (roff + 24) 0) u64 = some (.int 0) := by
    rw [read_of_block_eq relF]; exact rd8
  have rootF : (m8.release fr6.next.next).Root rb n := Mem.Root.of_block_eq relF root8
  exact ⟨rb, roff, rfl, ⟨TbcDs.Vec.new_rep, ⟨n, rootF, fits⟩, ⟨q, rF0, aq⟩, ⟨.null, rF8, Or.inl ⟨rfl, rfl⟩⟩, rF16, rF24,
    by simp [TbcDs.Vec.new, TbcDs.Raw.fresh]⟩, rF0, rF8, ⟨kF.single, Mem.Root.canWrite rootF roff, freshF, nextF, deadF⟩⟩

/-! ## `truncate` and `clear` -/

/-- Storage holding no slot the other did not, of the same capacity, held by the same block. -/
theorem heapArr_sub {m : Mem} {hb : Nat} {r r' : TbcDs.Raw Int} (h : HeapArr m hb r) (cap : r'.cap = r.cap)
    (sub : ∀ j x, r'.slot j = some x → r.slot j = some x) : HeapArr m hb r' :=
  ⟨h.own, h.heap, by rw [h.size, cap], fun i x lt hx => h.slot i x (by omega) (sub i x hx)⟩

/-- The model's `truncate`: storage of the same capacity, no slot holding a value it did not, and the
smaller of the size and `count` values. -/
theorem truncate_shape {v : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) (c : Nat) :
    ∃ v', v.truncate c = .ok v' ∧ v'.Rep (l.take c) ∧ v'.raw.cap = v.raw.cap ∧
      v'.size = (if v.size ≤ c then v.size else c) ∧ ∀ j x, v'.raw.slot j = some x → v.raw.slot j = some x := by
  obtain ⟨v', e, r⟩ := TbcDs.Vec.truncate_rep h c
  refine ⟨v', e, r, ?_⟩
  unfold TbcDs.Vec.truncate at e
  by_cases le : v.size ≤ c
  · rw [ite_eq_left le] at e
    cases e
    exact ⟨rfl, by simp [le], fun _ _ x => x⟩
  · rw [ite_eq_right le] at e
    obtain ⟨r1, he1, hc1, hs1⟩ := TbcDs.destroyN_ok (v.size - c) v.raw c (by have := h.2.1; omega)
      (fun k hk => h.slot_lt (by omega))
    simp only [he1, Res.ok_bind, Res.pure_eq] at e
    cases e
    refine ⟨hc1, by simp [le], fun j x hx => ?_⟩
    rw [hs1 j] at hx
    split at hx
    · cases hx
    · exact hx

/-- A `Vec` whose `size_` alone changed, to the size of a model of the same storage, holding no slot the
old one did not. -/
theorem vecAt_resized {N : Nat} {m m' : Mem} {pb off : Nat} {v v' : TbcDs.Vec Int} {l l' : List Int}
    (h : VecAt m pb off v l) (fresh : m.Fresh) (k : Keeps N m m' (.ptr pb (off + 16) 0) 8) (le : m.next ≤ N)
    (rep : v'.Rep l') (cap : v'.raw.cap = v.raw.cap) (sub : ∀ j x, v'.raw.slot j = some x → v.raw.slot j = some x)
    (rs : m'.read (.ptr pb (off + 16) 0) u64 = some (.int v'.size)) : VecAt m' pb off v' l' := by
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨q, rq, aq⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  refine ⟨rep, ⟨n, k.root pb n (by omega) root, fits⟩, ⟨q, ?_, aq⟩, ⟨it, ?_, ?_⟩, rs, ?_, by rw [cap]; exact h.bound⟩
  · rw [k.read pb off 0 .ptr (by omega) (TbcHeap.Flow.outside_ptr 8 rfl (Or.inr (Or.inl (by omega))))]; exact rq
  · rw [k.read pb _ 0 .ptr (by omega) (TbcHeap.Flow.outside_ptr 8 rfl (Or.inr (Or.inl (by omega))))]; exact ri
  · rcases hi with ⟨e, c⟩ | ⟨hb, e, ne, ha⟩
    · exact Or.inl ⟨e, by rw [cap]; exact c⟩
    · exact Or.inr ⟨hb, e, ne, heapArr_sub (ha.of_keeps k (by have := ha.lt fresh; omega)
        fun _ _ _ e' => by cases e'; exact ne) cap sub⟩
  · rw [k.read pb _ 0 u64 (by omega) (TbcHeap.Flow.outside_ptr 8 rfl (Or.inr (Or.inr (by omega)))), cap]; exact h.cap

/-- It returns, the `Vec` modeled by what `Vec.truncate` gives, holding the first `count` values; nothing
below the call changed but `size_`'s 8 bytes, so the storage is the block it was, and at a `count` no
smaller than the size the call only loads. It neither traps nor throws. -/
def TruncPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ v', v.truncate c = .ok v' ∧ VecAt m' pb off v' (l.take c) ∧
      Writes m m' (.ptr pb (off + 16) 0) 8 ∧ (v.size ≤ c → Loads m m')
  | _, _ => False

theorem truncate_correct (P : Program) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    Triple P truncateFn (ReservePre pb off v l c) (TruncPost pb off v l c) := by
  intro orc m vs k ⟨fresh, hvs, h, cl⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨v', e', rep', cap', size', sub'⟩ := truncate_shape h.rep c
  have acc : truncateFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, truncateFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr pb (off + 16) 0, 8)]
  let mE := (m.allocLocals truncateFn.locals [.ptr pb off 0, .int c]).1
  let fr := entry truncateFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `size_ <= count` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, truncateFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, truncateFn]) h2 (by simp [fr, truncateFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv rs (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have b1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), enter_low lt]
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) u64 (.int c) := v1.live (by decide) (by nx) (by nx)
  have root1 : m1.Root pb n := Mem.Root.of_block_eq (b1 pb plt) root
  obtain ⟨m1a, op1, hl1, -, nx1, -, -⟩ := operand_field v01.loc v01.own v01.read (root1.canRead off)
    (by rw [read_of_block_eq (b1 pb plt)]; exact h.size)
  let d : Int := if v.size ≤ c then 1 else 0
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := ((live_slot h2 (by simp [fr, truncateFn]) :
    Slot m1 fr1 2 mE.next bool).of_load hl1).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, truncateFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .le) (ty := ⟨64, false⟩) (int_of_operand op1) (v11.of_load hl1).int
        (le_eval (by omega) cl)) hw2)
  have I2 : Inv rs (fun _ => False) m m2 fr1.locals :=
    (I1.load hl1).local_ (fun b lt => o2 b (by nx)) (f2 (I1.load hl1).fresh) a2 (by nx)
  have J2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (((Inv.enter fresh : Inv [] (fun _ => False) m mE fr.locals).live h2 _).load hl1).local_
      (fun b lt => o2 b (by nx)) (f2 (I1.load hl1).fresh) a2 (by nx)
  let fr3 := fr1.next.jump (if d = 0 then 2 else 1)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, truncateFn]) v22.next.int
  have hrun : ∀ j, P.run orc (3 + j) (truncateFn.call m [.ptr pb off 0, .int c] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  by_cases le : v.size ≤ c
  · -- Nothing past `count`: it returns.
    have d1 : d = 1 := by simp [d, le]
    have hR : P.run orc (3 + 1) (truncateFn.call m [.ptr pb off 0, .int c] k) =
        { mem := m2.release fr3, made := k, stack := [], status := .ret none } := by
      rw [hrun, run_one]; exact step_ret_none' (by simp [fr3, d1, fr1, fr, truncateFn])
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := J2.release (fr := fr3) rfl
    have ka := kF.all
    have rootF := (ka .null 0).root pb n plt root
    refine ⟨v', e', vecAt_resized h fresh (ka _ _) (Nat.le_refl _) rep' cap' sub' ?_,
      ⟨ka _ _, Mem.Root.canWrite rootF _, freshF, nextF, deadF⟩, fun _ => Loads.of_all ka freshF nextF deadF⟩
    rw [(ka .null 0).read _ _ _ _ plt (fun _ _ _ e => by cases e), size', ite_eq_left le]; exact h.size
  · -- `size_ = count`.
    have d0 : d = 0 := by simp [d, le]
    let fr4 := fr1.next.jump 2
    have e3 : fr3 = fr4 := by simp [fr3, fr4, d0]
    have v04 : Val m2 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((v01.of_load hl1).of_block_eq (o2 _ (by nx))).next.jump _
    have v14 : Val m2 fr4 1 (m.next + 1) u64 (.int c) := ((v11.of_load hl1).of_block_eq (o2 _ (by nx))).next.jump _
    have root2 : m2.Root pb n := I2.keeps.root pb n plt id root
    obtain ⟨m3, hw3, hs3, rd3, root3, n3, o3⟩ := field_store (k := 16) (ty := u64) (v := .int c) v04 root2
      (by simp [MemTy.width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step4 : P.step orc { mem := m2, made := k, stack := [fr4], status := .running } =
        { mem := m3, made := k, stack := [fr4.next], status := .running } :=
      step_stmt (by simp [fr4, fr1, fr, truncateFn]) (by simp) (exec_assign (rvalue_use v14.operand) hw3)
    have I3 : Inv rs (fun _ => False) m m3 fr1.locals :=
      I2.store hs3 (List.mem_singleton_self _) (fun _ _ _ _ _ _ e e' => by
        cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
    have stepE : P.step orc { mem := m3, made := k, stack := [fr4.next], status := .running } =
        { mem := m3.release fr4.next, made := k, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr4, fr1, fr, truncateFn])
    have hR : P.run orc (3 + 2) (truncateFn.call m [.ptr pb off 0, .int c] k) =
        { mem := m3.release fr4.next, made := k, stack := [], status := .ret none } := by
      rw [hrun, e3, run_two, step4, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := fr4.next) rfl
    have kS := kF.single
    have relF : (m3.release fr4.next).blocks pb = m3.blocks pb := release_low I3.above plt
    refine ⟨v', e', vecAt_resized h fresh kS (Nat.le_refl _) rep' cap' sub' ?_,
      ⟨kS, Mem.Root.canWrite (Mem.Root.of_block_eq relF root3) _, freshF, nextF, deadF⟩, fun h' => absurd h' le⟩
    rw [read_of_block_eq relF, size', ite_eq_right le]; exact rd3

/-- It returns, the `Vec` modeled by what `Vec.clear` gives, holding no value; nothing below the call
changed but `size_`'s 8 bytes, and on an empty `Vec` the call only loads. It neither traps nor throws. -/
def ClearPost (pb off : Nat) (v : TbcDs.Vec Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ v', v.clear = .ok v' ∧ VecAt m' pb off v' [] ∧ Writes m m' (.ptr pb (off + 16) 0) 8 ∧
      (v.size = 0 → Loads m m')
  | _, _ => False

theorem clear_correct (P : Program) (found : P.find truncateFn.name = some truncateFn) (pb off : Nat)
    (v : TbcDs.Vec Int) (l : List Int) : Triple P clearFn (VecPre pb off v l) (ClearPost pb off v) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : clearFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, clearFn, MemTy.admits]
  let rs : List (Value × Nat) := [(.ptr pb (off + 16) 0, 8)]
  let mE := (m.allocLocals clearFn.locals [.ptr pb off 0]).1
  let fr := entry clearFn m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have J0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `0` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, clearFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, clearFn]) h1 (by simp [fr, clearFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (live_slot h1 (by simp [fr, clearFn]) : Slot m1 fr1 1 mE.next u64).store
    (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, clearFn]) (by simp) (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw2)
  have I2 : Inv rs (fun _ => False) m m2 fr1.locals :=
    (I0.live h1 _).local_ (fun b lt => o2 b (by nx)) (f2 (I0.live h1 _).fresh) a2 (Nat.le_of_eq n2.symm)
  have J2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (J0.live h1 _).local_ (fun b lt => o2 b (by nx)) (f2 (J0.live h1 _).fresh) a2 (Nat.le_of_eq n2.symm)
  have v02 : Val m2 fr1.next 0 (m.next + 0) .ptr (.ptr pb off 0) := (v01.of_block_eq (o2 _ (by nx))).next
  have v12' : Val m2 fr1.next 1 mE.next u64 (.int 0) := v12.next
  have eval : m2.operands fr1.next [.copy (.var 0), .copy (.var 1)] = .ok (m2, [.ptr pb off 0, .int 0]) := by
    simp only [Mem.operands, v02.operand, v12'.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc) (s := { mem := m2, made := k, stack := [fr1.next], status := .running })
    (dest := none) (truncate_correct P pb off v l 0) rfl rfl (by simp [fr1, fr, clearFn, truncateFn]) eval found
    ⟨I2.fresh, rfl, h.of_keepsAll J2.keeps.all fresh, by decide⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨v', e', hv', W, ld⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have I3 : Inv rs (fun _ => False) m m3 fr1.locals :=
    I2.call (KeepsOut.of_keeps W.keeps ⟨8, List.mem_singleton_self _, Nat.le_refl _⟩) W.dead W.fresh W.next
  have stepR : P.step orc { mem := m3, made := k3, stack := [fr1.next], status := .ret none } =
      { mem := m3, made := k3, stack := [fr1.next.next], status := .running } :=
    step_resume (g := truncateFn.name) (args := [.copy (.var 0), .copy (.var 1)]) (by simp [fr1, fr, clearFn, truncateFn])
  have stepE : P.step orc { mem := m3, made := k3, stack := [fr1.next.next], status := .running } =
      { mem := m3.release fr1.next.next, made := k3, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr1, fr, clearFn])
  have hR : P.run orc (2 + (n3 + 2)) (clearFn.call m [.ptr pb off 0] k) =
      { mem := m3.release fr1.next.next, made := k3, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_two, step1, step2, run_add, hs3, run_two, stepR, stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := fr1.next.next) rfl
  have relF : (m3.release fr1.next.next).blocks pb = m3.blocks pb := release_low I3.above plt
  refine ⟨v', e', hv'.of_eq relF fun hb ow => release_low I3.above ?_,
    ⟨kF.single, canWrite_of_block_eq relF W.write, freshF, nextF, deadF⟩, fun z => ?_⟩
  · -- The storage block is the one the `Vec` owned, below the call.
    have ow0 : Owns m pb off hb := by
      unfold Owns at ow ⊢
      rwa [W.keeps.read pb _ 0 .ptr (by have := J2.next; omega)
        (TbcHeap.Flow.outside_ptr 8 rfl (Or.inr (Or.inl (by omega)))), J2.keeps.read pb _ 0 .ptr plt id (by simp)] at ow
    exact (h.owns_ne ow0).2.lt fresh
  · have J3 : Inv [] (fun _ => False) m m3 fr1.locals := J2.call (KeepsOut.of_loads (ld (by omega)) (Nat.le_refl _))
      (ld (by omega)).gone (ld (by omega)).fresh (ld (by omega)).next
    obtain ⟨kJ, -, -, -⟩ := J3.release (fr := fr1.next.next) rfl
    exact Loads.of_all kJ.all freshF nextF deadF

/-! ## `shrinkToFit` -/

/-- The model's `shrinkToFit` past the size of a `Vec` that holds some: the storage `reallocate(size)`
leaves. -/
theorem shrink_grown {v : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) (ne : v.raw.cap ≠ v.size) (nz : v.size ≠ 0) :
    v.shrinkToFit = .ok { raw := grownRaw v v.size, size := v.size } := by
  unfold TbcDs.Vec.shrinkToFit
  rw [ite_eq_right ne, ite_eq_right nz]
  obtain ⟨src', dst', he, -, hc, hd, -⟩ := TbcDs.relocate_ok v.size v.raw (TbcDs.Raw.fresh v.size) 0 0
    (fun k hk => ⟨by have := h.2.1; omega, h.slot_lt (by omega)⟩) (fun k hk => ⟨by simp [TbcDs.Raw.fresh]; omega, rfl⟩)
  rw [he]
  have : dst' = grownRaw v v.size := by
    obtain ⟨cap', slot'⟩ := dst'
    simp only [TbcDs.Raw.fresh] at hc
    simp only [grownRaw, TbcDs.Raw.mk.injEq]
    refine ⟨hc, funext fun j => ?_⟩
    have := hd j
    simp only at this
    rw [this]
    by_cases e : j < v.size
    · rw [ite_eq_left ⟨Nat.zero_le _, by omega⟩]; simp
    · rw [ite_eq_right (by omega), h.slot_ge (by omega)]; rfl
  rw [this]
  rfl

/-- What `shrinkToFit()` leaves. On a return, the `Vec` is modeled by what `Vec.shrinkToFit` gives,
holding the same list, its allocator as it was; with room past the size, its old storage freed and, when
it holds values, its new storage a block from `m.next` on, else `items_` null; nothing else below the call changed but its 32 bytes; the
only block alive from `m.next` on its storage. Without room past the size it only loads. On an exception,
`std::bad_alloc` when `malloc` gives null for a `Vec` with values and room past them, the `Vec` as it was
and nothing allocated. It never traps. -/
def ShrinkPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ v', v.shrinkToFit = .ok v' ∧ VecAt m' pb off v' l ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (v.raw.cap ≠ v.size → ∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
      (v.raw.cap ≠ v.size → v.size ≠ 0 → ∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧
      (v.raw.cap ≠ v.size → v.size = 0 → m'.read (.ptr pb (off + 8) 0) .ptr = some .null) ∧ (v.raw.cap = v.size → Loads m m') ∧
      m'.Fresh ∧ (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b) ∧ m.next ≤ m'.next
  | .unwind e, m' => v.raw.cap ≠ v.size ∧ v.size ≠ 0 ∧ e = "std::bad_alloc" ∧ VecAt m' pb off v l ∧
      KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 1600000 in
/-- `shrinkToFit()`'s triple, and under an oracle that `Grants` it does not throw. -/
theorem shrink_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found : P.find reallocateFn.name = some reallocateFn) (found_rl : P.find releaseFn.name = some releaseFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    TripleO P shrinkToFitFn (VecPre pb off v l) (fun o m vs r m' => ShrinkPost pb off v l m vs r m' ∧ Granted o r) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have cmax : v.raw.cap ≤ maxCount := by have := h.bound; simp [maxCount, ptrdiffMax] at *; omega
  have acc : shrinkToFitFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, shrinkToFitFn, MemTy.admits]
  let mE := (m.allocLocals shrinkToFitFn.locals [.ptr pb off 0]).1
  let fr := entry shrinkToFitFn m
  have nextE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have rootI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → m'.Root pb n :=
    fun m' l' I => I.keeps.root pb n plt id root
  have rdI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → ∀ o ty,
      m'.read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty :=
    fun m' l' I o ty => I.keeps.read pb _ 0 ty plt id (by simp)
  -- `live 1`, `capacity_ == size_` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, shrinkToFitFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, shrinkToFitFn]) h1 (by simp [fr, shrinkToFitFn])
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» bool.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  obtain ⟨m1a, opA, hlA, -, nxA, -, -⟩ := operand_field v01.loc v01.own v01.read ((rootI _ _ I1).canRead off)
    (by rw [rdI _ _ I1]; exact h.cap)
  have v01a := v01.of_load hlA
  obtain ⟨m1b, opB, hlB, -, nxB, -, -⟩ := operand_field v01a.loc v01a.own v01a.read
    ((rootI _ _ (I1.load hlA)).canRead off) (by rw [rdI _ _ (I1.load hlA)]; exact h.size)
  have I1b := (I1.load hlA).load hlB
  let d : Int := if v.raw.cap = v.size then 1 else 0
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := (((live_slot h1 (by simp [fr, shrinkToFitFn]) :
    Slot m1 fr1 1 mE.next bool).of_load hlA).of_load hlB).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, shrinkToFitFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .eq) (ty := ⟨64, false⟩) (int_of_operand opA) (int_of_operand opB)
        (eq_eval (by omega) (by omega))) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1b.local_ (fun b lt => o2 b (by nx)) (f2 I1b.fresh) a2 (Nat.le_of_eq n2.symm)
  have n2' : m2.next = m.next + 5 := by rw [n2, nxB, nxA]; simp [m1, nextE]
  let fr3 := fr1.next.jump (if d = 0 then 2 else 1)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, shrinkToFitFn]) v12.next.int
  have hrun : ∀ j, P.run orc (3 + j) (shrinkToFitFn.call m [.ptr pb off 0] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  have owns2 : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → ∀ b, Owns m' pb off b ↔ Owns m pb off b :=
    fun m' l' I b => by unfold Owns; rw [rdI _ _ I 8 .ptr]
  by_cases eqc : v.raw.cap = v.size
  · -- No room past the size: it returns.
    have d1 : d = 1 := by simp [d, eqc]
    have hR : P.run orc (3 + 1) (shrinkToFitFn.call m [.ptr pb off 0] k) =
        { mem := m2.release fr3, made := k, stack := [], status := .ret none } := by
      rw [hrun, run_one]; exact step_ret_none' (by simp [fr3, d1, fr1, fr, shrinkToFitFn])
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := fr3) rfl
    refine ⟨⟨v, by unfold TbcDs.Vec.shrinkToFit; rw [ite_eq_left eqc]; rfl, h.of_keepsAll kF.all fresh,
      kF.read pb _ 0 .ptr plt id (by simp), kF.weaken (by simp) (by simp), fun h' => absurd eqc h',
      fun h' => absurd eqc h', fun h' => absurd eqc h', fun _ => Loads.of_all kF.all freshF nextF deadF, freshF,
      fun b le alv => (by rw [deadF b le] at alv; cases alv), nextF⟩, fun _ _ e => by cases e⟩
  -- Room past the size: `live 2`, `0` into it.
  have d0 : d = 0 := by simp [d, eqc]
  let fr4 := fr1.next.jump 2
  have e3 : fr3 = fr4 := by simp [fr3, fr4, d0]
  have v04 : Val m2 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) := (((v01a.of_load hlB).of_block_eq (o2 _ (by nx))).next.jump _)
  have h2 : fr4.locals[2]? = some (m.next + 2) := by simp [fr4, fr1, fr, shrinkToFitFn]
  have step4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr4) (m := m2) (ty := u64)
    (by simp [fr4, fr1, fr, shrinkToFitFn]) h2 (by simp [fr4, fr1, fr, shrinkToFitFn])
  let m4 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 2 m2.next }.next
  have I4 : Inv [] (fun _ => False) m m4 fr5.locals := I2.live h2 _
  have v05 : Val m4 fr5 0 (m.next + 0) .ptr (.ptr pb off 0) := v04.live (by decide) (by nx) (by nx)
  obtain ⟨m5, hw5, v25, o5, n5, f5, a5⟩ := (live_slot h2 (by simp [fr4, fr1, fr, shrinkToFitFn]) :
    Slot m4 fr5 2 m2.next u64).store (v := .int 0) rfl
  have step5 : P.step orc { mem := m4, made := k, stack := [fr5], status := .running } =
      { mem := m5, made := k, stack := [fr5.next], status := .running } :=
    step_stmt (by simp [fr5, fr4, fr1, fr, shrinkToFitFn]) (by simp)
      (exec_assign (rvalue_cast_eq (int_const 0) zero_wrap) hw5)
  have I5 : Inv [] (fun _ => False) m m5 fr5.locals :=
    I4.local_ (fun b lt => o5 b (by nx)) (f5 I4.fresh) a5 (Nat.le_of_eq n5.symm)
  -- `live 3`, `size_ == 0` into it.
  let fr6 := fr5.next
  have h3 : fr6.locals[3]? = some (m.next + 3) := by simp [fr6, fr5, fr4, fr1, fr, shrinkToFitFn]
  have step6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr6) (m := m5) (ty := bool)
    (by simp [fr6, fr5, fr4, fr1, fr, shrinkToFitFn]) h3 (by simp [fr6, fr5, fr4, fr1, fr, shrinkToFitFn])
  let m6 := (m5.endBlock (m.next + 3)).alloc (Blk.fresh .«local» bool.width)
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 3 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 fr7.locals := I5.live h3 _
  have v07 : Val m6 fr7 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (v05.of_block_eq (o5 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have v27 : Val m6 fr7 2 m2.next u64 (.int 0) := v25.next.live (by decide) (by nx) (by nx)
  obtain ⟨m6a, op6, hl6, -, nx6, -, -⟩ := operand_field v07.loc v07.own v07.read ((rootI _ _ I6).canRead off)
    (by rw [rdI _ _ I6]; exact h.size)
  let z : Int := if v.size = 0 then 1 else 0
  obtain ⟨m7, hw7, v37, o7, n7, f7, a7⟩ := ((live_slot h3 (by simp [fr6, fr5, fr4, fr1, fr, shrinkToFitFn]) :
    Slot m6 fr7 3 m5.next bool).of_load hl6).store (v := .int z) (by simp only [z]; split <;> rfl)
  have step7 : P.step orc { mem := m6, made := k, stack := [fr7], status := .running } =
      { mem := m7, made := k, stack := [fr7.next], status := .running } :=
    step_stmt (by simp [fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .eq) (ty := ⟨64, false⟩) (int_of_operand op6) (v27.of_load hl6).int
        (eq_eval (a := v.size) (b := 0) (by omega) (by omega))) hw7)
  have I7 : Inv [] (fun _ => False) m m7 fr7.locals :=
    (I6.load hl6).local_ (fun b lt => o7 b (by nx)) (f7 (I6.load hl6).fresh) a7 (Nat.le_of_eq n7.symm)
  let fr8 := fr7.next.jump (if z = 0 then 4 else 3)
  have step8 : P.step orc { mem := m7, made := k, stack := [fr7.next], status := .running } =
      { mem := m7, made := k, stack := [fr8], status := .running } :=
    step_branch' (by simp [fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn]) v37.next.int
  have hrun8 : ∀ j, P.run orc (3 + (5 + j)) (shrinkToFitFn.call m [.ptr pb off 0] k) =
      P.run orc j { mem := m7, made := k, stack := [fr8], status := .running } := by
    intro j
    rw [hrun, e3, show 5 + j = 1 + (1 + (1 + (1 + (1 + j)))) by omega, run_add, run_one, step4, run_add, run_one, step5,
      run_add, run_one, step6, run_add, run_one, step7, run_add, run_one, step8]
  have v08 : Val m7 fr8 0 (m.next + 0) .ptr (.ptr pb off 0) := (((v07.of_load hl6).of_block_eq (o7 _ (by nx))).next.jump _)
  have n7' : m7.next = m.next + 7 := by rw [n7, nx6]; simp [m6, n5, n2']
  by_cases zz : v.size = 0
  · -- No value: `release()`.
    have z1 : z = 1 := by simp [z, zz]
    have l0 : l = [] := List.eq_nil_of_length_eq_zero (by rw [← h.rep.1]; exact zz)
    subst l0
    let fr9 := fr7.next.jump 3
    have e8 : fr8 = fr9 := by simp [fr8, fr9, z1]
    have v09 : Val m7 fr9 0 (m.next + 0) .ptr (.ptr pb off 0) := ((v07.of_load hl6).of_block_eq (o7 _ (by nx))).next.jump _
    have eval : m7.operands fr9 [.copy (.var 0)] = .ok (m7, [.ptr pb off 0]) := by
      simp only [Mem.operands, v09.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := orc) (s := { mem := m7, made := k, stack := [fr9], status := .running })
      (dest := none) (release_correct P nfr found_f2 found_d pb off v []) rfl rfl
      (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn, releaseFn]) eval found_rl
      ⟨I7.fresh, rfl, h.of_keepsAll I7.keeps.all fresh⟩
    cases r9 with
    | trap => exact hp9.elim
    | unwind _ => exact hp9.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp9.elim
    | none =>
    obtain ⟨-, hv, rq9, null9, -, -, kr, freed, fresh9, dead9, next9⟩ := hp9
    obtain ⟨k9, hs9⟩ := ha9.ret_ex
    have I9 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m9 fr7.locals :=
      (I7.weaken (by simp) (by simp)).call (kr.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩)
        fun b o => (owns2 _ _ I7 b).1 o) dead9 fresh9 next9
    have stepR : P.step orc { mem := m9, made := k9, stack := [fr9], status := .ret none } =
        { mem := m9, made := k9, stack := [fr9.next], status := .running } :=
      step_resume (g := releaseFn.name) (args := [.copy (.var 0)])
        (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn, releaseFn])
    have stepE : P.step orc { mem := m9, made := k9, stack := [fr9.next], status := .running } =
        { mem := m9.release fr9.next, made := k9, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn])
    have hR : P.run orc (3 + (5 + (n9 + 2))) (shrinkToFitFn.call m [.ptr pb off 0] k) =
        { mem := m9.release fr9.next, made := k9, stack := [], status := .ret none } := by
      rw [hrun8, e8, run_add, hs9, run_two, stepR, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I9.release (fr := fr9.next) rfl
    have relF : ∀ b, b < m.next → (m9.release fr9.next).blocks b = m9.blocks b := fun b lt => release_low I9.above lt
    refine ⟨⟨emptyVec, by unfold TbcDs.Vec.shrinkToFit; rw [ite_eq_right eqc, ite_eq_left zz]; rfl,
      hv.of_eq (relF pb plt) fun hb ow => ?_, by rw [read_of_block_eq (relF pb plt), rq9, I7.keeps.read pb off 0 .ptr plt id (by simp)],
      kF, fun _ hb ow => by rw [relF hb ((h.owns_ne ow).2.lt fresh)]; exact freed hb ((owns2 _ _ I7 hb).2 ow),
      fun _ h' => absurd zz h', fun _ _ => by rw [read_of_block_eq (relF pb plt)]; exact null9,
      fun h' => absurd h' eqc, freshF,
      fun b le alv => (by rw [deadF b le] at alv; cases alv), nextF⟩, fun _ _ e => by cases e⟩
    -- The storage block `release` leaves, of no byte, is none of the frame's locals, of a byte or more.
    have v17 : Val m7 fr7 1 mE.next bool (.int d) :=
      (((((v12.next.jump 2).live (by decide) (by nx) (by nx)).of_block_eq (o5 _ (by nx))).next.live (by decide)
        (by nx) (by nx)).of_load hl6).of_block_eq (o7 _ (by nx))
    have v27' : Val m7 fr7 2 m2.next u64 (.int 0) := (v27.of_load hl6).of_block_eq (o7 _ (by nx))
    have slots : ∀ b ∈ fr9.next.locals, m7.Own b ∧ 1 ≤ (m7.blocks b).size ∧ m.next ≤ b ∧ b < m7.next := by
      intro b hb
      have hb' : b = m.next ∨ b = mE.next ∨ b = m2.next ∨ b = m5.next := by
        simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn, List.set] at hb; omega
      rcases hb' with rfl | rfl | rfl | rfl
      · have v09' : Val m7 fr9 0 m.next .ptr (.ptr pb off 0) := v09
        exact ⟨v09'.own, by rw [v09'.size]; decide, by omega, by nx⟩
      · exact ⟨v17.own, by rw [v17.size]; decide, by nx, by nx⟩
      · exact ⟨v27'.own, by rw [v27'.size]; decide, by nx, by nx⟩
      · exact ⟨v37.own, by rw [v37.size]; decide, by nx, by nx⟩
    refine Mem.release_other _ _ fun hm => ?_
    obtain ⟨o7b, sz, ge, lt⟩ := slots hb hm
    have no : ¬Owns m7 pb off hb := fun o => by
      have := (h.owns_ne ((owns2 _ _ I7 hb).1 o)).2.lt fresh; omega
    have := (kr.root hb _ lt no o7b.root).2.1
    rw [(hv.owns_ne ow).2.size] at this
    simp [emptyVec, TbcDs.Raw.fresh] at this; omega
  · -- Values: `reallocate(size_)`.
    have z0 : z = 0 := by simp [z, zz]
    let fr9 := fr7.next.jump 4
    have e8 : fr8 = fr9 := by simp [fr8, fr9, z0]
    have v09 : Val m7 fr9 0 (m.next + 0) .ptr (.ptr pb off 0) := ((v07.of_load hl6).of_block_eq (o7 _ (by nx))).next.jump _
    obtain ⟨m7a, op7, hl7, -, nx7, -, -⟩ := operand_field v09.loc v09.own v09.read ((rootI _ _ I7).canRead off)
      (by rw [rdI _ _ I7]; exact h.size)
    have I7a := I7.load hl7
    have ev : m7.operands fr9 [.copy (.var 0), .copy (.«at» 0 16 u64)] = .ok (m7a, [.ptr pb off 0, .int v.size]) := by
      simp only [Mem.operands, v09.operand, op7, Res.ok_bind, Res.pure_eq]
    obtain ⟨n10, r10, m10, ⟨hp10, granted⟩, ha10⟩ := call_rule_oracle (o := orc)
      (s := { mem := m7, made := k, stack := [fr9], status := .running })
      (dest := none) (realloc_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d pb off v l v.size)
      rfl rfl (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn, reallocateFn]) ev found
      ⟨I7a.fresh, rfl, h.of_keepsAll I7a.keeps.all fresh, Nat.le_refl _, by omega⟩
    cases r10 with
    | trap => exact hp10.elim
    | unwind e =>
      obtain ⟨he, hv, ka, fresh10, dead10, next10⟩ := hp10
      have hs10 := ha10.unwind_eq
      have hU : P.run orc (3 + (5 + n10)) (shrinkToFitFn.call m [.ptr pb off 0] k) =
          { mem := m10.release fr9, made := (P.run orc n10 { mem := m7, made := k, stack := [fr9], status := .running }).made,
            stack := [], status := .unwind e } := by
        rw [hrun8, e8, hs10, unwindInto_out (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn])]
      refine ⟨_, .unwind e, by rw [hU]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hU]
      have I10 : Inv [] (fun _ => False) m m10 fr7.locals :=
        I7a.call (KeepsOut.of_all fun _ _ => ka _ _) dead10 fresh10 next10
      obtain ⟨kF, freshF, deadF, nextF⟩ := I10.release (fr := fr9) rfl
      have he' : e = "std::bad_alloc" := by
        rcases he with ⟨-, lt⟩ | ⟨e1, -⟩
        · omega
        · exact e1
      exact ⟨⟨eqc, zz, he', h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, granted (by omega)⟩
    | ret rv10 =>
    cases rv10 with
    | some _ => exact hp10.elim
    | none =>
    obtain ⟨k10, hs10⟩ := ha10.ret_ex
    obtain ⟨cm, hv, rq10, kr, freed, fresh10, aliveO, ownsGe, next10⟩ := hp10
    have stepR : P.step orc { mem := m10, made := k10, stack := [fr9], status := .ret none } =
        { mem := m10, made := k10, stack := [fr9.next], status := .running } :=
      step_resume (g := reallocateFn.name) (args := [.copy (.var 0), .copy (.«at» 0 16 u64)])
        (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn, reallocateFn])
    have stepE : P.step orc { mem := m10, made := k10, stack := [fr9.next], status := .running } =
        { mem := m10.release fr9.next, made := k10, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr9, fr7, fr6, fr5, fr4, fr1, fr, shrinkToFitFn])
    have hR : P.run orc (3 + (5 + (n10 + 2))) (shrinkToFitFn.call m [.ptr pb off 0] k) =
        { mem := m10.release fr9.next, made := k10, stack := [], status := .ret none } := by
      rw [hrun8, e8, run_add, hs10, run_two, stepR, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    -- The frame's locals are below `m7a.next`, the new storage from there on.
    have locs : ∀ b ∈ fr9.next.locals, m.next ≤ b ∧ b < m7a.next := fun b hb => ⟨I7a.above b hb, I7a.below b hb⟩
    have rel : ∀ b, (b < m.next ∨ m7a.next ≤ b) → (m10.release fr9.next).blocks b = m10.blocks b := fun b hb =>
      Mem.release_other _ _ fun hm => by have := locs b hm; omega
    have owns7 : ∀ b, Owns m7a pb off b ↔ Owns m pb off b := owns2 _ _ I7a
    have hv' : VecAt (m10.release fr9.next) pb off { raw := grownRaw v v.size, size := v.size } l :=
      hv.of_eq (rel pb (Or.inl plt)) fun hb ow => rel hb (Or.inr (ownsGe hb ow))
    refine ⟨⟨_, shrink_grown h.rep eqc zz, hv', ?_, ?_, fun _ hb ow => ?_, fun _ _ hb ow => ?_, fun _ h' => absurd h' zz,
      fun h' => absurd h' eqc,
      fresh10.release _, fun b le alv => ?_, ?_⟩, fun _ _ e => by cases e⟩
    · rw [read_of_block_eq (rel pb (Or.inl plt)), rq10, I7a.keeps.read pb off 0 .ptr plt id (by simp)]
    · refine (I7a.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m pb off) (by simp) (by simp)).trans
        ((kr.mono I7a.next).weaken (by simp) fun b o => (owns7 b).1 o) |>.trans (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
    · rw [rel hb (Or.inl ((h.owns_ne ow).2.lt fresh))]; exact freed hb ((owns7 hb).2 ow)
    · have := ownsGe hb (by unfold Owns at ow ⊢; rwa [read_of_block_eq (rel pb (Or.inl plt))] at ow)
      have := I7a.next; omega
    · by_cases hm : b ∈ fr9.next.locals
      · rw [Mem.release_local _ _ hm] at alv; cases alv
      · rw [Mem.release_other _ _ hm] at alv
        by_cases lt2 : b < m7a.next
        · exfalso
          cases hm2 : (m7a.blocks b).alive with
          | true => exact hm (I7a.conf b le hm2)
          | false => rw [kr.dead b lt2 hm2] at alv; cases alv
        · show Owns (m10.release fr9.next) pb off b
          unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact aliveO b (by omega) alv
    · rw [Mem.release_next]; have := I7a.next; omega

theorem shrink_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found : P.find reallocateFn.name = some reallocateFn) (found_rl : P.find releaseFn.name = some releaseFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P shrinkToFitFn (VecPre pb off v l) (ShrinkPost pb off v l) :=
  (shrink_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found found_rl pb off v l).triple
    fun _ _ _ _ _ h => h.1


/-! ## `std::exchange` of a `size_t` with `0` -/

/-- What `std::exchange(obj, 0)` of a `size_t`, and its `std::__exchange`, need: a fresh memory; `obj`, 8
bytes reached through the root of a block, holding `x`, a `size_t`; and the new value, an `int` 0 that `z`
designates. -/
def Xchg64Pre (o z : Value) (x : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [o, z] ∧ (∃ ob off n, o = .ptr ob off 0 ∧ m.Root ob n ∧ off + 8 ≤ n) ∧ m.read o u64 = some (.int x) ∧
    x < 2 ^ 64 ∧ m.CanRead z ∧ m.read z i32 = some (.int 0)

/-- It returns `x`, and `obj` holds 0; it writes only `obj`'s 8 bytes, and neither traps nor throws. -/
def Xchg64Post (o : Value) (x : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret r, m' => r = some (.int x) ∧ m'.read o u64 = some (.int 0) ∧ Writes m m' o 8
  | _, _ => False

theorem __exchange64_correct (P : Program) (o z : Value) (x : Nat) :
    Triple P __exchangeFn_2 (Xchg64Pre o z x) (Xchg64Post o x) := by
  intro orc m vs k ⟨fresh, hvs, ⟨ob, off, n, ho, root, fits⟩, rx, xlt, zc, rz⟩
  subst hvs ho
  obtain ⟨zb, zo, zt, rfl⟩ := zc.ptr
  have olt : ob < m.next := fresh.lt_of_canRead (root.canRead off)
  have zlt : zb < m.next := fresh.lt_of_canRead zc
  have acc : __exchangeFn_2.accepts [.ptr ob off 0, .ptr zb zo zt] = true := by
    simp [Func.accepts, __exchangeFn_2, MemTy.admits]
  let mE := (m.allocLocals __exchangeFn_2.locals [.ptr ob off 0, .ptr zb zo zt]).1
  let fr := entry __exchangeFn_2 m
  have nextE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr ob off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr zb zo zt) := enter_param rfl rfl
  have J0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `obj` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, __exchangeFn_2]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, __exchangeFn_2]) h2 (by simp [fr, __exchangeFn_2])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have J1 : Inv [] (fun _ => False) m m1 fr1.locals := J0.live h2 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr ob off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) .ptr (.ptr zb zo zt) := v1.live (by decide) (by nx) (by nx)
  obtain ⟨m1a, op1, hl1, -, nx1, -, -⟩ := operand_field (k := 0) v01.loc v01.own v01.read
    ((J1.keeps.root ob n olt id root).canRead off) (by rw [Nat.add_zero, J1.keeps.read ob off 0 u64 olt id (by simp)]; exact rx)
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := ((live_slot h2 (by simp [fr, __exchangeFn_2]) :
    Slot m1 fr1 2 mE.next u64).of_load hl1).store (v := .int x) (TbcHeap.Flow.holds64 xlt)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, __exchangeFn_2]) (by simp) (exec_assign (rvalue_use op1) hw2)
  have J2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (J1.load hl1).local_ (fun b lt => o2 b (by nx)) (f2 (J1.load hl1).fresh) a2 (Nat.le_of_eq n2.symm)
  have n2' : m2.next = m.next + 5 := by rw [n2, nx1]; simp [m1, nextE]
  -- `live 3`, `*z` cast into it.
  let fr2 := fr1.next
  have h3 : fr2.locals[3]? = some (m.next + 3) := by simp [fr2, fr1, fr, __exchangeFn_2]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := u64)
    (by simp [fr2, fr1, fr, __exchangeFn_2]) h3 (by simp [fr2, fr1, fr, __exchangeFn_2])
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 3 m2.next }.next
  have J3 : Inv [] (fun _ => False) m m3 fr3.locals := J2.live h3 _
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr ob off 0) :=
    ((v01.of_load hl1).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have v13 : Val m3 fr3 1 (m.next + 1) .ptr (.ptr zb zo zt) :=
    ((v11.of_load hl1).of_block_eq (o2 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have v23 : Val m3 fr3 2 mE.next u64 (.int x) := v22.next.live (by decide) (by nx) (by nx)
  obtain ⟨m3a, op3, hl3, -, nx3, -, -⟩ := operand_field (k := 0) v13.loc v13.own v13.read
    (J3.keeps.can zb zo zt zlt id (by simp) zc) (by rw [Nat.add_zero, J3.keeps.read zb zo zt i32 zlt id (by simp)]; exact rz)
  obtain ⟨m4, hw4, v34, o4, n4, f4, a4⟩ := ((live_slot h3 (by simp [fr2, fr1, fr, __exchangeFn_2]) :
    Slot m3 fr3 3 m2.next u64).of_load hl3).store (v := .int 0) rfl
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, __exchangeFn_2]) (by simp)
      (exec_assign (rvalue_cast_eq (int_of_operand op3) zero_wrap) hw4)
  have J4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    (J3.load hl3).local_ (fun b lt => o4 b (by nx)) (f4 (J3.load hl3).fresh) a4 (Nat.le_of_eq n4.symm)
  -- `obj = var3`.
  have v04 : Val m4 fr3.next 0 (m.next + 0) .ptr (.ptr ob off 0) := ((v03.of_load hl3).of_block_eq (o4 _ (by nx))).next
  have v24 : Val m4 fr3.next 2 mE.next u64 (.int x) := ((v23.of_load hl3).of_block_eq (o4 _ (by nx))).next
  obtain ⟨m5, hw5, hs5, rd5, root5, n5, o5⟩ := field_store (k := 0) (ty := u64) (v := .int 0) v04
    (J4.keeps.root ob n olt id root) (by simp [MemTy.width]; omega) rfl
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m5, made := k, stack := [fr3.next.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, __exchangeFn_2]) (by simp) (exec_assign (rvalue_use v34.next.operand) hw5)
  have I5 : Inv [(.ptr ob off 0, 8)] (fun _ => False) m m5 fr3.locals :=
    (J4.weaken (by simp) (by simp)).store hs5 (List.mem_singleton_self _) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have v25 : Val m5 fr3.next.next 2 mE.next u64 (.int x) := (v24.of_block_eq (o5 _ (by nx))).next
  have step6 : P.step orc { mem := m5, made := k, stack := [fr3.next.next], status := .running } =
      { mem := m5.release fr3.next.next, made := k, stack := [], status := .ret (some (.int x)) } :=
    step_ret' (by simp [fr3, fr2, fr1, fr, __exchangeFn_2]) v25.operand
  have hR : P.run orc (1 + (1 + (1 + (1 + (1 + 1))))) (__exchangeFn_2.call m [.ptr ob off 0, .ptr zb zo zt] k) =
      { mem := m5.release fr3.next.next, made := k, stack := [], status := .ret (some (.int x)) } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, run_one, step2, run_add, run_one, step3, run_add, run_one,
      step4, run_two, step5, step6]
  refine ⟨_, .ret (some (.int x)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := fr3.next.next) rfl
  have relF : (m5.release fr3.next.next).blocks ob = m5.blocks ob := release_low I5.above olt
  exact ⟨rfl, by rw [read_of_block_eq relF]; simpa using rd5,
    ⟨kF.single, Mem.Root.canWrite (Mem.Root.of_block_eq relF root5) off, freshF, nextF, deadF⟩⟩


theorem exchange64_correct (P : Program) (found : P.find __exchangeFn_2.name = some __exchangeFn_2) (o z : Value)
    (x : Nat) : Triple P exchangeFn_2 (Xchg64Pre o z x) (Xchg64Post o x) := by
  intro orc m vs k ⟨fresh, hvs, ⟨ob, off, n, ho, root, fits⟩, rx, xlt, zc, rz⟩
  subst hvs ho
  obtain ⟨zb, zo, zt, rfl⟩ := zc.ptr
  have olt : ob < m.next := fresh.lt_of_canRead (root.canRead off)
  have zlt : zb < m.next := fresh.lt_of_canRead zc
  have acc : exchangeFn_2.accepts [.ptr ob off 0, .ptr zb zo zt] = true := by
    simp [Func.accepts, exchangeFn_2, MemTy.admits]
  let rs : List (Value × Nat) := [(.ptr ob off 0, 8)]
  let mE := (m.allocLocals exchangeFn_2.locals [.ptr ob off 0, .ptr zb zo zt]).1
  let fr := entry exchangeFn_2 m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr ob off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr zb zo zt) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have J0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, and the call into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, exchangeFn_2]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, exchangeFn_2]) h2 (by simp [fr, exchangeFn_2])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv rs (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have J1 : Inv [] (fun _ => False) m m1 fr1.locals := J0.live h2 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr ob off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) .ptr (.ptr zb zo zt) := v1.live (by decide) (by nx) (by nx)
  have s21 : Slot m1 fr1 2 mE.next u64 := live_slot h2 (by simp [fr, exchangeFn_2])
  have eval : m1.operands fr1 [.copy (.var 0), .copy (.var 1)] = .ok (m1, [.ptr ob off 0, .ptr zb zo zt]) := by
    simp only [Mem.operands, v01.operand, v11.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := { mem := m1, made := k, stack := [fr1], status := .running })
    (dest := some (.var 2)) (__exchange64_correct P (.ptr ob off 0) (.ptr zb zo zt) x) rfl rfl
    (by simp [fr1, fr, exchangeFn_2, __exchangeFn_2]) eval found
    ⟨I1.fresh, rfl, ⟨ob, off, n, rfl, J1.keeps.root ob n olt id root, fits⟩,
      by rw [J1.keeps.read ob off 0 u64 olt id (by simp)]; exact rx, xlt, J1.keeps.can zb zo zt zlt id (by simp) zc,
      by rw [J1.keeps.read zb zo zt i32 zlt id (by simp)]; exact rz⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  obtain ⟨rfl, r0, W⟩ := hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv rs (fun _ => False) m m2 fr1.locals :=
    I1.call (KeepsOut.of_keeps W.keeps ⟨8, List.mem_singleton_self _, Nat.le_refl _⟩) W.dead W.fresh W.next
  obtain ⟨m3, hw3, v23, o3, n3, f3, a3⟩ := (s21.of_keeps W.keeps (by simp [m1])).store (v := .int x) (TbcHeap.Flow.holds64 xlt)
  have stepR : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some (.int x)) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } :=
    step_resume_some (g := __exchangeFn_2.name) (args := [.copy (.var 0), .copy (.var 1)])
      (by simp [fr1, fr, exchangeFn_2, __exchangeFn_2]) hw3
  have I3 : Inv rs (fun _ => False) m m3 fr1.locals :=
    I2.local_ (fun b lt => o3 b (by nx)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
  have stepE : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some (.int x)) } :=
    step_ret' (by simp [fr1, fr, exchangeFn_2]) v23.next.operand
  have hR : P.run orc (1 + (n2 + 2)) (exchangeFn_2.call m [.ptr ob off 0, .ptr zb zo zt] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some (.int x)) } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, hs2, run_two, stepR, stepE]
  refine ⟨_, .ret (some (.int x)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := fr1.next) rfl
  have relF : (m3.release fr1.next).blocks ob = m2.blocks ob :=
    (release_low I3.above olt).trans (o3 _ (by nx))
  exact ⟨rfl, by rw [read_of_block_eq relF]; exact r0, ⟨kF.single, canWrite_of_block_eq relF W.write, freshF, nextF, deadF⟩⟩


/-! ## The move constructor -/

open TbcHeap.Flow (F St Reach live_assign live_val step_dead vmv outs_cons outs_nil holds64)

theorem operand_addr {m : Mem} {fr : Frame} {x b : Nat} (h : fr.locals[x]? = some b) :
    m.operand fr (.addr x) = .ok (m, .ptr b 0 0) := by
  simp [Mem.operand, h]; rfl

/-- A local's block `c`: reached only through its root, of the type's width, reading `w`. -/
def Cell (M : Mem) (c : Nat) (ty : MemTy) (w : Value) : Prop :=
  M.Own c ∧ (M.blocks c).size = ty.width ∧ M.read (.ptr c 0 0) ty = some w

theorem Cell.of_eq {M M' : Mem} {c : Nat} {ty : MemTy} {w : Value} (h : Cell M c ty w)
    (e : M'.blocks c = M.blocks c) : Cell M' c ty w :=
  ⟨Mem.Own.of_block_eq e h.1, by rw [e]; exact h.2.1, by rw [read_of_block_eq e]; exact h.2.2⟩

theorem Cell.of_keeps {N : Nat} {M M' : Mem} {c : Nat} {ty : MemTy} {w p : Value} {n : Nat} (h : Cell M c ty w)
    (k : Keeps N M M' p n) (lt : c < N) (ap : Apart p c) : Cell M' c ty w :=
  ⟨k.own c lt h.1, (k.root c _ lt h.1.root).2.1.trans h.2.1,
    by rw [k.read c 0 0 ty lt fun pb poff pt e => Or.inl (ap pb poff pt e)]; exact h.2.2⟩

theorem Cell.val {M : Mem} {fr : Frame} {x c : Nat} {ty : MemTy} {w : Value} (h : Cell M c ty w)
    (hl : fr.locals[x]? = some c) (ht : fr.func.locals[x]? = some (.val ty)) : Val M fr x c ty w :=
  ⟨⟨⟨hl, ht⟩, h.1, h.2.1⟩, h.2.2⟩

theorem cellOf {M : Mem} {fr : Frame} {x c : Nat} {ty : MemTy} {w : Value} (h : Val M fr x c ty w) : Cell M c ty w :=
  ⟨h.own, h.size, h.read⟩

/-- What the move constructor needs: a fresh memory; `this`, the root of a block of the caller with 32
bytes there; and `other` designating a `Vec`, whose 32 bytes do not overlap `this`'s, and whose storage is
not `this`'s block: constructing over the bytes of a live object ends its lifetime, so the C++ asks it too. -/
def MovePre (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ VecAt m pb off v l ∧
    ∃ rb roff n, r = .ptr rb roff 0 ∧ m.Root rb n ∧ roff + 32 ≤ n ∧ (rb ≠ pb ∨ roff + 32 ≤ off ∨ off + 32 ≤ roff) ∧
      ∀ hb, Owns m pb off hb → rb ≠ hb

/-- It returns, `this` a `Vec` modeled by the first of what `Vec.moveFrom` gives, `other`'s model, holding
`other`'s list, its allocator `other`'s, its storage the block `other` owned, which is unchanged; `other` a
`Vec` modeled by the second, holding no value, its `items_` null, its size and capacity 0, its allocator as
it was. Nothing below the call changed but the two objects' 32 bytes; nothing is allocated. It neither
traps nor throws. -/
def MovePost (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ rb roff, r = .ptr rb roff 0 ∧
      VecAt m' rb roff (TbcDs.Vec.moveFrom v).1 l ∧ VecAt m' pb off (TbcDs.Vec.moveFrom v).2 [] ∧
      m'.read (.ptr rb roff 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      m'.read (.ptr pb (off + 8) 0) .ptr = some .null ∧ m'.read (.ptr pb (off + 16) 0) u64 = some (.int 0) ∧
      m'.read (.ptr pb (off + 24) 0) u64 = some (.int 0) ∧ (∀ hb, Owns m' rb roff hb ↔ Owns m pb off hb) ∧
      KeepsOut m.next m m' [(r, 32), (.ptr pb off 0, 32)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧
      m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 6400000 in
theorem moveCtor_correct (P : Program) (found_x : P.find exchangeFn.name = some exchangeFn)
    (found_xx : P.find __exchangeFn.name = some __exchangeFn) (found_y : P.find exchangeFn_2.name = some exchangeFn_2)
    (found_yy : P.find __exchangeFn_2.name = some __exchangeFn_2) (r : Value) (pb off : Nat) (v : TbcDs.Vec Int)
    (l : List Int) : Triple P VecFn_2 (MovePre r pb off v l) (MovePost r pb off v l) := by
  intro orc m vs k ⟨fresh, hvs, h, rb, roff, nrb, hr, rroot, rfits, dj, rnh⟩
  subst hvs hr
  have plt := h.lt fresh
  have rlt : rb < m.next := fresh.lt_of_canRead (rroot.canRead roff)
  obtain ⟨npb, root, fits⟩ := h.root
  obtain ⟨q, rq, aq⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  obtain ⟨sle, clt⟩ := h.size_lt
  have ait : MemTy.ptr.admits it = true := by rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, -⟩ <;> rfl
  have acc : VecFn_2.accepts [.ptr rb roff 0, .ptr pb off 0] = true := by simp [Func.accepts, VecFn_2, MemTy.admits]
  let L0 := List.range' m.next 11
  let mE := (m.allocLocals VecFn_2.locals [.ptr rb roff 0, .ptr pb off 0]).1
  have nextE : mE.next = m.next + 11 := by rw [enter_next]; rfl
  have v0 : Val mE (F VecFn_2 L0 0 0) 0 m.next .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE (F VecFn_2 L0 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr rb roff 0, 32)] (fun _ => False) m mE L0 := Inv.enter fresh
  have outT : ∀ (j : Nat) (ty : MemTy), j + ty.width ≤ 32 → Outside (.ptr rb roff 0) 32 pb (off + j) ty := by
    intro j ty hj _ _ _ e; cases e; omega
  have outO : ∀ (a j : Nat) (ty : MemTy), (j + ty.width ≤ a ∨ a + 8 ≤ j) → Outside (.ptr pb (off + a) 0) 8 pb (off + j) ty := by
    intro a j ty hj _ _ _ e; cases e; omega
  have insT : ∀ (j : Nat) (ty : MemTy), j + ty.width ≤ 32 → ∀ pb' poff pt qb qoff qt, Value.ptr rb roff 0 = .ptr pb' poff pt →
      Value.ptr rb (roff + j) 0 = .ptr qb qoff qt → pb' = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 32 := by
    intro j ty hj _ _ _ _ _ _ e e'; cases e; cases e'; exact ⟨rfl, by omega, by omega⟩
  -- `memory_ = other.memory_`.
  have rootE : mE.Root pb npb := Mem.Root.of_block_eq (enter_low plt) root
  obtain ⟨mA, opA, hlA, rdA, nxA, -, othA⟩ := operand_field (k := 0) v1.loc v1.own v1.read (rootE.canRead off)
    (by rw [Nat.add_zero, read_of_block_eq (enter_low plt)]; exact rq)
  have IA := I0.load hlA
  obtain ⟨m1, hw1, hs1, rd1, -, n1, o1⟩ := field_store (k := 0) (ty := .ptr) (v := q) (v0.of_load hlA)
    (IA.keeps.root rb nrb rlt id rroot) (by simp [MemTy.width]; omega) aq
  have st0 : P.step orc (St mE k (F VecFn_2 L0 0 0)) = St m1 k (F VecFn_2 L0 0 1) :=
    step_stmt (by simp [VecFn_2]) (by simp) (exec_assign (rvalue_use opA) hw1)
  have I1 : Inv [(.ptr rb roff 0, 32)] (fun _ => False) m m1 L0 :=
    IA.store hs1 (List.mem_singleton_self _) (insT 0 .ptr (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  have n1' : m1.next = m.next + 11 := by rw [n1, nxA, nextE]
  have v0_1 : Val m1 (F VecFn_2 L0 0 1) 0 m.next .ptr (.ptr rb roff 0) := vmv (v0.of_load hlA) rfl (o1 _ (by omega))
  have v1_1 : Val m1 (F VecFn_2 L0 0 1) 1 (m.next + 1) .ptr (.ptr pb off 0) := vmv (v1.of_load hlA) rfl (o1 _ (by omega))
  -- `items_ = std::exchange(other.items_, nullptr)`.
  let L1 := L0.set 2 m1.next
  have rp1 : m1.Root pb npb := I1.keeps.root pb npb plt id root
  obtain ⟨m2, R2, v2, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn_2) (L := L0) (b := 0) (i := 1) (x := 2) (b0 := m.next + 2) (ty := .ptr)
    (rv := .offset (.copy (.var 1)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I1
    (by simp [VecFn_2]) (by simp [L0, List.range']) (by simp [VecFn_2]) (by simp [VecFn_2])
    (fun m1' e => rvalue_offset' (vmv v1_1 (by simp) (e _ (by omega) (by omega))).operand (int_const 8)
      (offset_in 8 (by rw [e pb (by omega) (by omega)]; exact rp1.1)
        (by rw [e pb (by omega) (by omega), rp1.2.1]; omega))) rfl
  let L2 := L1.set 3 m2.next
  obtain ⟨m3, R3, v3, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn_2) (L := L1) (b := 0) (i := 3) (x := 3) (b0 := m.next + 3) (ty := .ptr)
    (rv := .use .null) (v := .null) I2
    (by simp [VecFn_2]) (by simp [L1, L0, List.range']) (by simp [VecFn_2]) (by simp [VecFn_2])
    (fun m1' _ => rvalue_use operand_null) rfl
  let L3 := L2.set 4 m3.next
  obtain ⟨m4, st4, S4, I4, n4, e4, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := VecFn_2) (L := L2) (b := 0) (i := 5) (x := 4) (b0 := m.next + 4) (ty := .ptr) I3
    (by simp [VecFn_2]) (by simp [L2, L1, L0, List.range']) (by simp [VecFn_2])
  have v2_4 : Val m4 (F VecFn_2 L3 0 6) 2 m1.next .ptr (.ptr pb (off + 8) 0) :=
    vmv (vmv (L' := L2) (i' := 5) (b' := 0) v2 (by simp [L2, L1]) (e3 _ (by omega) (by omega))) (by simp [L3, L2, L1])
      (e4 _ (by omega) (by omega))
  have eval4 : m4.operands (F VecFn_2 L3 0 6) [.copy (.var 2), .addr 3] = .ok (m4, [.ptr pb (off + 8) 0, .ptr m2.next 0 0]) := by
    simp only [Mem.operands, v2_4.operand, operand_addr (show (F VecFn_2 L3 0 6).locals[3]? = some m2.next by simp [L3, L2, L1, L0]),
      Res.ok_bind, Res.pure_eq]
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m4 k (F VecFn_2 L3 0 6)) (dest := some (.var 4))
    (TbcHeap.Lowered.BoxInt.exchange_correct P found_xx (.ptr pb (off + 8) 0) it (.ptr m2.next 0 0)) rfl rfl
    (by simp [VecFn_2, exchangeFn]) eval4 found_x
    ⟨I4.fresh, rfl, ⟨pb, off + 8, npb, rfl, I4.keeps.root pb npb plt id root, by omega⟩,
      by rw [I4.keeps.read pb _ 0 .ptr plt id (outs_cons (outT 8 .ptr (by simp [MemTy.width])) outs_nil)]; exact ri,
      ait, rfl⟩
  cases r5 with
  | trap => exact hp5.elim
  | unwind _ => exact hp5.elim
  | ret rv5 =>
  obtain ⟨rfl, rn5, W5⟩ := hp5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have nn1 : m1.next = m.next + 11 := n1'
  have nn4 : m4.next = m.next + 14 := by omega
  have I5 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8)] (fun _ => False) m m5 L3 :=
    (I4.weaken (fun r hr => ⟨r.2, by simp at hr; subst hr; simp, Nat.le_refl _⟩) (fun _ x => x)).call
      (KeepsOut.of_keeps W5.keeps ⟨8, by simp, Nat.le_refl _⟩) W5.dead W5.fresh W5.next
  obtain ⟨m6, hw6, v4_6, o6, n6, f6, a6⟩ := (S4.of_keeps W5.keeps (by omega)).store (v := it) ait
  have stR5 : P.step orc { mem := m5, made := k5, stack := [F VecFn_2 L3 0 6], status := .ret (some it) } =
      St m6 k5 (F VecFn_2 L3 0 7) :=
    step_resume_some (g := exchangeFn.name) (args := [.copy (.var 2), .addr 3]) (by simp [VecFn_2, exchangeFn]) hw6
  have I6 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8)] (fun _ => False) m m6 L3 :=
    I5.local_ (fun b lt => o6 b (by omega)) (f6 I5.fresh) a6 (Nat.le_of_eq n6.symm)
  -- The two pointers, kept.
  have c0_4 : Cell m4 m.next .ptr (.ptr rb roff 0) :=
    (((((cellOf v0_1).of_eq (e2 _ (by omega) (by omega))).of_eq (e3 _ (by omega) (by omega))).of_eq (e4 _ (by omega) (by omega))))
  have c1_4 : Cell m4 (m.next + 1) .ptr (.ptr pb off 0) :=
    (((((cellOf v1_1).of_eq (e2 _ (by omega) (by omega))).of_eq (e3 _ (by omega) (by omega))).of_eq (e4 _ (by omega) (by omega))))
  have c0_6 : Cell m6 m.next .ptr (.ptr rb roff 0) :=
    (c0_4.of_keeps W5.keeps (by omega) (fun _ _ _ e => by cases e; omega)).of_eq (o6 _ (by omega))
  have c1_6 : Cell m6 (m.next + 1) .ptr (.ptr pb off 0) :=
    (c1_4.of_keeps W5.keeps (by omega) (fun _ _ _ e => by cases e; omega)).of_eq (o6 _ (by omega))
  -- `items_ = var4`.
  obtain ⟨m7, hw7, hs7, rd7, -, n7, o7⟩ := field_store (k := 8) (ty := .ptr) (v := it)
    (c0_6.val (fr := F VecFn_2 L3 0 7) (x := 0) (by simp [L3, L2, L1, L0]) rfl)
    (I6.keeps.root rb nrb rlt id rroot) (by simp [MemTy.width]; omega) ait
  have st7 : P.step orc (St m6 k5 (F VecFn_2 L3 0 7)) = St m7 k5 (F VecFn_2 L3 0 8) :=
    step_stmt (by simp [VecFn_2]) (by simp) (exec_assign (rvalue_use (v4_6.next : Val m6 (F VecFn_2 L3 0 7) 4 m3.next .ptr it).operand) hw7)
  have I7 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8)] (fun _ => False) m m7 L3 :=
    I6.store hs7 (by simp) (insT 8 .ptr (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  -- `dead 3`.
  obtain ⟨st8, I8⟩ := step_dead (P := P) (o := orc) (k := k5) (fn := VecFn_2) (L := L3) (b := 0) (i := 8) (x := 3)
    (b0 := m2.next) I7 (by simp [VecFn_2]) (by simp [L3, L2, L1, L0])
  have nn7 : m.next + 14 ≤ m7.next := by have := W5.next; omega
  let m8 := m7.endBlock m2.next
  have nn8 : m8.next = m7.next := rfl
  have nn8' : (m7.endBlock m2.next).next = m7.next := rfl
  have c0_8 : Cell m8 m.next .ptr (.ptr rb roff 0) :=
    (c0_6.of_eq (o7 _ (by omega))).of_eq (Mem.endBlock_other _ (by omega))
  have c1_8 : Cell m8 (m.next + 1) .ptr (.ptr pb off 0) :=
    (c1_6.of_eq (o7 _ (by omega))).of_eq (Mem.endBlock_other _ (by omega))
  -- `size_ = std::exchange(other.size_, 0)`.
  have rp8 : m8.Root pb npb := I8.keeps.root pb npb plt id root
  let L4 := L3.set 5 m8.next
  obtain ⟨m9, R9, v5, I9, n9, e9⟩ := live_assign (P := P) (o := orc) (k := k5) (fn := VecFn_2) (L := L3) (b := 0) (i := 9)
    (x := 5) (b0 := m.next + 5) (ty := .ptr) (rv := .offset (.copy (.var 1)) (.const 16) 1) (v := .ptr pb (off + 16) 0) I8
    (by simp [VecFn_2]) (by simp [L3, L2, L1, L0]) (by simp [VecFn_2]) (by simp [VecFn_2])
    (fun m1' e => rvalue_offset' ((c1_8.of_eq (e _ (by omega) (by omega))).val (by simp [L3, L2, L1, L0]) rfl).operand
      (int_const 16) (offset_in 16 (by rw [e pb (by omega) (by omega)]; exact rp8.1)
        (by rw [e pb (by omega) (by omega), rp8.2.1]; omega))) rfl
  let L5 := L4.set 6 m9.next
  obtain ⟨m10, R10, v6, I10, n10, e10⟩ := live_assign (P := P) (o := orc) (k := k5) (fn := VecFn_2) (L := L4) (b := 0)
    (i := 11) (x := 6) (b0 := m.next + 6) (ty := i32) (rv := .use (.const 0)) (v := .int 0) I9
    (by simp [VecFn_2]) (by simp [L4, L3, L2, L1, L0]) (by simp [VecFn_2]) (by simp [VecFn_2])
    (fun m1' _ => rvalue_const) (by decide)
  let L6 := L5.set 7 m10.next
  obtain ⟨m11, st11, S7, I11, n11, e11, -⟩ := live_val (P := P) (o := orc) (k := k5) (fn := VecFn_2) (L := L5) (b := 0)
    (i := 13) (x := 7) (b0 := m.next + 7) (ty := u64) I10
    (by simp [VecFn_2]) (by simp [L5, L4, L3, L2, L1, L0]) (by simp [VecFn_2])
  have nn11 : m11.next = m8.next + 3 := by omega
  have v5_11 : Val m11 (F VecFn_2 L6 0 14) 5 m8.next .ptr (.ptr pb (off + 16) 0) :=
    vmv (vmv (L' := L5) (i' := 13) (b' := 0) v5 (by simp [L5, L4, m8]) (e10 _ (by omega) (by omega))) (by simp [L6, L5, L4, m8])
      (e11 _ (by omega) (by omega))
  have c6_11 : Cell m11 m9.next i32 (.int 0) := (cellOf v6).of_eq (e11 _ (by omega) (by omega))
  have eval11 : m11.operands (F VecFn_2 L6 0 14) [.copy (.var 5), .addr 6] =
      .ok (m11, [.ptr pb (off + 16) 0, .ptr m9.next 0 0]) := by
    simp only [Mem.operands, v5_11.operand,
      operand_addr (show (F VecFn_2 L6 0 14).locals[6]? = some m9.next by simp [L6, L5, L4, L3, L2, L1, L0]),
      Res.ok_bind, Res.pure_eq]
  obtain ⟨n12, r12, m12, hp12, ha12⟩ := call_rule (o := orc) (s := St m11 k5 (F VecFn_2 L6 0 14)) (dest := some (.var 7))
    (exchange64_correct P found_yy (.ptr pb (off + 16) 0) (.ptr m9.next 0 0) v.size) rfl rfl
    (by simp [VecFn_2, exchangeFn_2]) eval11 found_y
    ⟨I11.fresh, rfl, ⟨pb, off + 16, npb, rfl, I11.keeps.root pb npb plt id root, by omega⟩,
      by rw [I11.keeps.read pb _ 0 u64 plt id (outs_cons (outT 16 u64 (by simp [MemTy.width]))
        (outs_cons (outO 8 16 u64 (by simp [MemTy.width])) outs_nil))]; exact h.size,
      by omega, c6_11.1.root.canRead 0, c6_11.2.2⟩
  cases r12 with
  | trap => exact hp12.elim
  | unwind _ => exact hp12.elim
  | ret rv12 =>
  obtain ⟨rfl, rn12, W12⟩ := hp12
  obtain ⟨k12, hs12⟩ := ha12.ret_ex
  have I12 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8), (.ptr pb (off + 16) 0, 8)] (fun _ => False) m m12 L6 :=
    (I11.weaken (fun r hr => ⟨r.2, by simp at hr; rcases hr with hr | hr <;> subst hr <;> simp, Nat.le_refl _⟩)
      (fun _ x => x)).call (KeepsOut.of_keeps W12.keeps ⟨8, by simp, Nat.le_refl _⟩) W12.dead W12.fresh W12.next
  obtain ⟨m13, hw13, v7_13, o13, n13, f13, a13⟩ := (S7.of_keeps W12.keeps (by omega)).store (v := .int v.size)
    (holds64 (by omega))
  have stR12 : P.step orc { mem := m12, made := k12, stack := [F VecFn_2 L6 0 14], status := .ret (some (.int v.size)) } =
      St m13 k12 (F VecFn_2 L6 0 15) :=
    step_resume_some (g := exchangeFn_2.name) (args := [.copy (.var 5), .addr 6]) (by simp [VecFn_2, exchangeFn_2]) hw13
  have I13 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8), (.ptr pb (off + 16) 0, 8)] (fun _ => False) m m13 L6 :=
    I12.local_ (fun b lt => o13 b (by omega)) (f13 I12.fresh) a13 (Nat.le_of_eq n13.symm)
  have c0_11 : Cell m11 m.next .ptr (.ptr rb roff 0) :=
    ((c0_8.of_eq (e9 _ (by omega) (by omega))).of_eq (e10 _ (by omega) (by omega))).of_eq (e11 _ (by omega) (by omega))
  have c1_11 : Cell m11 (m.next + 1) .ptr (.ptr pb off 0) :=
    ((c1_8.of_eq (e9 _ (by omega) (by omega))).of_eq (e10 _ (by omega) (by omega))).of_eq (e11 _ (by omega) (by omega))
  have c0_13 : Cell m13 m.next .ptr (.ptr rb roff 0) :=
    (c0_11.of_keeps W12.keeps (by omega) (fun _ _ _ e => by cases e; omega)).of_eq (o13 _ (by omega))
  have c1_13 : Cell m13 (m.next + 1) .ptr (.ptr pb off 0) :=
    (c1_11.of_keeps W12.keeps (by omega) (fun _ _ _ e => by cases e; omega)).of_eq (o13 _ (by omega))
  -- `size_ = var7`.
  obtain ⟨m14, hw14, hs14, rd14, -, n14, o14⟩ := field_store (k := 16) (ty := u64) (v := .int v.size)
    (c0_13.val (fr := F VecFn_2 L6 0 15) (x := 0) (by simp [L6, L5, L4, L3, L2, L1, L0]) rfl)
    (I13.keeps.root rb nrb rlt id rroot) (by simp [MemTy.width]; omega) (holds64 (by omega))
  have st14 : P.step orc (St m13 k12 (F VecFn_2 L6 0 15)) = St m14 k12 (F VecFn_2 L6 0 16) :=
    step_stmt (by simp [VecFn_2]) (by simp)
      (exec_assign (rvalue_use (v7_13.next : Val m13 (F VecFn_2 L6 0 15) 7 m10.next u64 (.int v.size)).operand) hw14)
  have I14 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8), (.ptr pb (off + 16) 0, 8)] (fun _ => False) m m14 L6 :=
    I13.store hs14 (by simp) (insT 16 u64 (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  obtain ⟨st15, I15⟩ := step_dead (P := P) (o := orc) (k := k12) (fn := VecFn_2) (L := L6) (b := 0) (i := 16) (x := 6)
    (b0 := m9.next) I14 (by simp [VecFn_2]) (by simp [L6, L5, L4, L3, L2, L1, L0])
  have nn14 : m.next + 17 ≤ m14.next := by have := W12.next; omega
  let m15 := m14.endBlock m9.next
  have nn15 : m15.next = m14.next := rfl
  have nn15' : (m14.endBlock m9.next).next = m14.next := rfl
  have c0_15 : Cell m15 m.next .ptr (.ptr rb roff 0) :=
    (c0_13.of_eq (o14 _ (by omega))).of_eq (Mem.endBlock_other _ (by omega))
  have c1_15 : Cell m15 (m.next + 1) .ptr (.ptr pb off 0) :=
    (c1_13.of_eq (o14 _ (by omega))).of_eq (Mem.endBlock_other _ (by omega))
  -- `capacity_ = std::exchange(other.capacity_, 0)`.
  have rp15 : m15.Root pb npb := I15.keeps.root pb npb plt id root
  let L7 := L6.set 8 m15.next
  obtain ⟨m16, R16, v8, I16, n16, e16⟩ := live_assign (P := P) (o := orc) (k := k12) (fn := VecFn_2) (L := L6) (b := 0)
    (i := 17) (x := 8) (b0 := m.next + 8) (ty := .ptr) (rv := .offset (.copy (.var 1)) (.const 24) 1)
    (v := .ptr pb (off + 24) 0) I15
    (by simp [VecFn_2]) (by simp [L6, L5, L4, L3, L2, L1, L0]) (by simp [VecFn_2]) (by simp [VecFn_2])
    (fun m1' e => rvalue_offset' ((c1_15.of_eq (e _ (by omega) (by omega))).val (by simp [L6, L5, L4, L3, L2, L1, L0]) rfl).operand
      (int_const 24) (offset_in 24 (by rw [e pb (by omega) (by omega)]; exact rp15.1)
        (by rw [e pb (by omega) (by omega), rp15.2.1]; omega))) rfl
  let L8 := L7.set 9 m16.next
  obtain ⟨m17, R17, v9, I17, n17, e17⟩ := live_assign (P := P) (o := orc) (k := k12) (fn := VecFn_2) (L := L7) (b := 0)
    (i := 19) (x := 9) (b0 := m.next + 9) (ty := i32) (rv := .use (.const 0)) (v := .int 0) I16
    (by simp [VecFn_2]) (by simp [L7, L6, L5, L4, L3, L2, L1, L0]) (by simp [VecFn_2]) (by simp [VecFn_2])
    (fun m1' _ => rvalue_const) (by decide)
  let L9 := L8.set 10 m17.next
  obtain ⟨m18, st18, S10, I18, n18, e18, -⟩ := live_val (P := P) (o := orc) (k := k12) (fn := VecFn_2) (L := L8) (b := 0)
    (i := 21) (x := 10) (b0 := m.next + 10) (ty := u64) I17
    (by simp [VecFn_2]) (by simp [L8, L7, L6, L5, L4, L3, L2, L1, L0]) (by simp [VecFn_2])
  have v8_18 : Val m18 (F VecFn_2 L9 0 22) 8 m15.next .ptr (.ptr pb (off + 24) 0) :=
    vmv (vmv (L' := L8) (i' := 21) (b' := 0) v8 (by simp [L8, L7, m15]) (e17 _ (by omega) (by omega)))
      (by simp [L9, L8, L7, m15]) (e18 _ (by omega) (by omega))
  have c9_18 : Cell m18 m16.next i32 (.int 0) := (cellOf v9).of_eq (e18 _ (by omega) (by omega))
  have eval18 : m18.operands (F VecFn_2 L9 0 22) [.copy (.var 8), .addr 9] =
      .ok (m18, [.ptr pb (off + 24) 0, .ptr m16.next 0 0]) := by
    simp only [Mem.operands, v8_18.operand,
      operand_addr (show (F VecFn_2 L9 0 22).locals[9]? = some m16.next by simp [L9, L8, L7, L6, L5, L4, L3, L2, L1, L0]),
      Res.ok_bind, Res.pure_eq]
  have rd18 : m18.read (.ptr pb (off + 24) 0) u64 = some (.int v.raw.cap) := by
    rw [I18.keeps.read pb _ 0 u64 plt id (outs_cons (outT 24 u64 (by simp [MemTy.width]))
      (outs_cons (outO 8 24 u64 (by simp [MemTy.width])) (outs_cons (outO 16 24 u64 (by simp [MemTy.width])) outs_nil)))]
    exact h.cap
  obtain ⟨n19, r19, m19, hp19, ha19⟩ := call_rule (o := orc) (s := St m18 k12 (F VecFn_2 L9 0 22))
    (dest := some (.var 10))
    (exchange64_correct P found_yy (.ptr pb (off + 24) 0) (.ptr m16.next 0 0) v.raw.cap) rfl rfl
    (by simp [VecFn_2, exchangeFn_2]) eval18 found_y
    ⟨I18.fresh, rfl, ⟨pb, off + 24, npb, rfl, I18.keeps.root pb npb plt id root, by omega⟩,
      rd18, by omega, c9_18.1.root.canRead 0, c9_18.2.2⟩
  cases r19 with
  | trap => exact hp19.elim
  | unwind _ => exact hp19.elim
  | ret rv19 =>
  obtain ⟨rfl, rn19, W19⟩ := hp19
  obtain ⟨k19, hs19⟩ := ha19.ret_ex
  have I19 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8), (.ptr pb (off + 16) 0, 8), (.ptr pb (off + 24) 0, 8)]
      (fun _ => False) m m19 L9 :=
    (I18.weaken (fun r hr => ⟨r.2, by simp at hr; rcases hr with hr | hr | hr <;> subst hr <;> simp, Nat.le_refl _⟩)
      (fun _ x => x)).call (KeepsOut.of_keeps W19.keeps ⟨8, by simp, Nat.le_refl _⟩) W19.dead W19.fresh W19.next
  obtain ⟨m20, hw20, v10_20, o20, n20, f20, a20⟩ := (S10.of_keeps W19.keeps (by omega)).store (v := .int v.raw.cap)
    (holds64 (by omega))
  have stR19 : P.step orc { mem := m19, made := k19, stack := [F VecFn_2 L9 0 22], status := .ret (some (.int v.raw.cap)) } =
      St m20 k19 (F VecFn_2 L9 0 23) :=
    step_resume_some (g := exchangeFn_2.name) (args := [.copy (.var 8), .addr 9]) (by simp [VecFn_2, exchangeFn_2]) hw20
  have I20 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8), (.ptr pb (off + 16) 0, 8), (.ptr pb (off + 24) 0, 8)]
      (fun _ => False) m m20 L9 :=
    I19.local_ (fun b lt => o20 b (by omega)) (f20 I19.fresh) a20 (Nat.le_of_eq n20.symm)
  have c0_18 : Cell m18 m.next .ptr (.ptr rb roff 0) :=
    ((c0_15.of_eq (e16 _ (by omega) (by omega))).of_eq (e17 _ (by omega) (by omega))).of_eq (e18 _ (by omega) (by omega))
  have c0_20 : Cell m20 m.next .ptr (.ptr rb roff 0) :=
    (c0_18.of_keeps W19.keeps (by omega) (fun _ _ _ e => by cases e; omega)).of_eq (o20 _ (by omega))
  -- `capacity_ = var10`.
  obtain ⟨m21, hw21, hs21, rd21, -, n21, o21⟩ := field_store (k := 24) (ty := u64) (v := .int v.raw.cap)
    (c0_20.val (fr := F VecFn_2 L9 0 23) (x := 0) (by simp [L9, L8, L7, L6, L5, L4, L3, L2, L1, L0]) rfl)
    (I20.keeps.root rb nrb rlt id rroot) (by simp [MemTy.width]; omega) (holds64 (by omega))
  have st21 : P.step orc (St m20 k19 (F VecFn_2 L9 0 23)) = St m21 k19 (F VecFn_2 L9 0 24) :=
    step_stmt (by simp [VecFn_2]) (by simp)
      (exec_assign (rvalue_use (v10_20.next : Val m20 (F VecFn_2 L9 0 23) 10 m17.next u64 (.int v.raw.cap)).operand) hw21)
  have I21 : Inv [(.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8), (.ptr pb (off + 16) 0, 8), (.ptr pb (off + 24) 0, 8)]
      (fun _ => False) m m21 L9 :=
    I20.store hs21 (by simp) (insT 24 u64 (by simp [MemTy.width])) ⟨_, _, _, rfl⟩
  obtain ⟨st22, I22⟩ := step_dead (P := P) (o := orc) (k := k19) (fn := VecFn_2) (L := L9) (b := 0) (i := 24) (x := 9)
    (b0 := m16.next) I21 (by simp [VecFn_2]) (by simp [L9, L8, L7, L6, L5, L4, L3, L2, L1, L0])
  -- The return.
  let m22 := m21.endBlock m16.next
  have stE : P.step orc (St m22 k19 (F VecFn_2 L9 0 25)) =
      { mem := m22.release (F VecFn_2 L9 0 25), made := k19, stack := [], status := .ret none } :=
    step_ret_none' (by simp [VecFn_2])
  have Ra : Reach P orc (St mE k (F VecFn_2 L0 0 0)) (St m8 k5 (F VecFn_2 L3 0 9)) :=
    (((((((Reach.one st0).trans R2).trans R3).step st4).trans ⟨n5, hs5⟩).step stR5).step st7).step st8
  have Rb : Reach P orc (St m8 k5 (F VecFn_2 L3 0 9)) (St m15 k12 (F VecFn_2 L6 0 17)) :=
    (((((R9.trans R10).step st11).trans ⟨n12, hs12⟩).step stR12).step st14).step st15
  have Rc : Reach P orc (St m15 k12 (F VecFn_2 L6 0 17)) (St m22 k19 (F VecFn_2 L9 0 25)) :=
    (((((R16.trans R17).step st18).trans ⟨n19, hs19⟩).step stR19).step st21).step st22
  have R := (Ra.trans Rb).trans Rc
  rw [enter_call k acc]
  refine Reach.done (r := .ret none) (post := fun r m' => MovePost (.ptr rb roff 0) pb off v l m [.ptr rb roff 0, .ptr pb off 0] r m')
    (R.step stE) ⟨rfl, rfl⟩ ?_
  show MovePost (.ptr rb roff 0) pb off v l m [.ptr rb roff 0, .ptr pb off 0] (.ret none) (m22.release (F VecFn_2 L9 0 25))
  obtain ⟨kF, freshF, deadF, nextF⟩ := I22.release (fr := F VecFn_2 L9 0 25) rfl
  -- What each step left below the call.
  have B1 : ∀ b, b < m.next → m4.blocks b = m1.blocks b := fun b lt => by
    rw [e4 b (by omega) (by omega), e3 b (by omega) (by omega), e2 b (by omega) (by omega)]
  have K2 : Keeps m.next m4 m5 (.ptr pb (off + 8) 0) 8 := W5.keeps.mono (by omega)
  have B2 : ∀ b, b < m.next → m6.blocks b = m5.blocks b := fun b lt => o6 b (by omega)
  have K3 : Keeps m.next m6 m7 (.ptr rb (roff + 8) 0) 8 :=
    Keeps.of_store hs7 (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩)
      ⟨_, _, _, rfl⟩
  have B3 : ∀ b, b < m.next → m11.blocks b = m7.blocks b := fun b lt => by
    rw [e11 b (by omega) (by omega), e10 b (by omega) (by omega), e9 b (by omega) (by omega)]
    exact Mem.endBlock_other _ (by omega)
  have K4 : Keeps m.next m11 m12 (.ptr pb (off + 16) 0) 8 := W12.keeps.mono (by omega)
  have B4 : ∀ b, b < m.next → m13.blocks b = m12.blocks b := fun b lt => o13 b (by omega)
  have K5 : Keeps m.next m13 m14 (.ptr rb (roff + 16) 0) 8 :=
    Keeps.of_store hs14 (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩)
      ⟨_, _, _, rfl⟩
  have B5 : ∀ b, b < m.next → m18.blocks b = m14.blocks b := fun b lt => by
    rw [e18 b (by omega) (by omega), e17 b (by omega) (by omega), e16 b (by omega) (by omega)]
    exact Mem.endBlock_other _ (by omega)
  have K6 : Keeps m.next m18 m19 (.ptr pb (off + 24) 0) 8 := W19.keeps.mono (by omega)
  have B6 : ∀ b, b < m.next → m20.blocks b = m19.blocks b := fun b lt => o20 b (by omega)
  have K7 : Keeps m.next m20 m21 (.ptr rb (roff + 24) 0) 8 :=
    Keeps.of_store hs21 (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩)
      ⟨_, _, _, rfl⟩
  have B7 : ∀ b, b < m.next → (m22.release (F VecFn_2 L9 0 25)).blocks b = m21.blocks b := fun b lt => by
    rw [release_low I22.above lt]; exact Mem.endBlock_other _ (by omega)
  have out : ∀ (pb' po b o : Nat) (ty : MemTy), ty.width = 8 → (b ≠ pb' ∨ o + 8 ≤ po ∨ po + 8 ≤ o) →
      Outside (.ptr pb' po 0) 8 b o ty := fun pb' po b o ty hw hd => TbcHeap.Flow.outside_ptr 8 hw hd
  -- `this`'s fields.
  have t0 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr rb roff 0) .ptr = some q := by
    rw [read_of_block_eq (B7 rb rlt), K7.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B6 rb rlt),
      K6.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B5 rb rlt),
      K5.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B4 rb rlt),
      K4.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B3 rb rlt),
      K3.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B2 rb rlt),
      K2.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B1 rb rlt)]
    simpa using rd1
  have t8 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr rb (roff + 8) 0) .ptr = some it := by
    rw [read_of_block_eq (B7 rb rlt), K7.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B6 rb rlt),
      K6.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B5 rb rlt),
      K5.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B4 rb rlt),
      K4.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B3 rb rlt)]
    exact rd7
  have t16 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr rb (roff + 16) 0) u64 = some (.int v.size) := by
    rw [read_of_block_eq (B7 rb rlt), K7.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B6 rb rlt),
      K6.read rb _ 0 _ rlt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B5 rb rlt)]
    exact rd14
  have t24 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr rb (roff + 24) 0) u64 = some (.int v.raw.cap) := by
    rw [read_of_block_eq (B7 rb rlt)]; exact rd21
  -- `other`'s fields.
  have p8 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr pb (off + 8) 0) .ptr = some .null := by
    rw [read_of_block_eq (B7 pb plt), K7.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B6 pb plt),
      K6.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B5 pb plt),
      K5.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B4 pb plt),
      K4.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B3 pb plt),
      K3.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B2 pb plt)]
    exact rn5
  have p16 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr pb (off + 16) 0) u64 = some (.int 0) := by
    rw [read_of_block_eq (B7 pb plt), K7.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B6 pb plt),
      K6.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B5 pb plt),
      K5.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B4 pb plt)]
    exact rn12
  have p24 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr pb (off + 24) 0) u64 = some (.int 0) := by
    rw [read_of_block_eq (B7 pb plt), K7.read pb _ 0 _ plt (out _ _ _ _ _ rfl (by omega)), read_of_block_eq (B6 pb plt)]
    exact rn19
  have p0 : (m22.release (F VecFn_2 L9 0 25)).read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr :=
    kF.read pb off 0 .ptr plt id (outs_cons (by simpa using outT 0 .ptr (by simp [MemTy.width]))
      (outs_cons (out _ _ _ _ _ rfl (by omega)) (outs_cons (out _ _ _ _ _ rfl (by omega))
        (outs_cons (out _ _ _ _ _ rfl (by omega)) outs_nil))))
  have apart : ∀ hb, hb ≠ rb → hb ≠ pb → ∀ q ∈ [(Value.ptr rb roff 0, 32), (.ptr pb (off + 8) 0, 8),
      (.ptr pb (off + 16) 0, 8), (.ptr pb (off + 24) 0, 8)], Apart q.1 hb := by
    intro hb n1 n2 q hq _ _ _ e
    simp at hq
    rcases hq with rfl | rfl | rfl | rfl <;> cases e <;> assumption
  refine ⟨rb, roff, rfl, ⟨h.rep, ⟨nrb, kF.root rb nrb rlt id rroot, rfits⟩, ⟨q, t0, aq⟩, ⟨it, t8, ?_⟩, t16, t24, h.bound⟩,
    ⟨TbcDs.Vec.new_rep, ⟨npb, kF.root pb npb plt id root, fits⟩, ⟨q, by rw [p0]; exact rq, aq⟩,
      ⟨.null, p8, Or.inl ⟨rfl, rfl⟩⟩, p16, p24, by simp [TbcDs.Vec.moveFrom, TbcDs.Vec.new, TbcDs.Raw.fresh]⟩,
    by rw [t0, rq], p0, p8, p16, p24, fun hb => by unfold Owns; rw [t8, ri], ?_, freshF, deadF, nextF⟩
  · rcases hi with ⟨e, c⟩ | ⟨hb, e, ne, ha⟩
    · exact Or.inl ⟨e, c⟩
    · subst e
      exact Or.inr ⟨hb, rfl, Ne.symm (rnh hb ri), ha.of_keepsOut kF (ha.lt fresh) id (apart hb (Ne.symm (rnh hb ri)) ne)⟩
  · exact kF.weaken' (fun r hr => Or.inl (by
      simp at hr
      rcases hr with rfl | rfl | rfl | rfl
      · exact ⟨(.ptr rb roff 0, 32), by simp, Within.refl _ _⟩
      · exact ⟨(.ptr pb off 0, 32), by simp, TbcHeap.Flow.within_ptr (by omega) (by omega)⟩
      · exact ⟨(.ptr pb off 0, 32), by simp, TbcHeap.Flow.within_ptr (by omega) (by omega)⟩
      · exact ⟨(.ptr pb off 0, 32), by simp, TbcHeap.Flow.within_ptr (by omega) (by omega)⟩)) (fun _ x => x)


/-! ## Over the lowered program -/

theorem program_finds_edit :
    program.find "malloc" = none ∧ program.find "free" = none ∧ program.find "memcpy" = none ∧
      program.find allocateFn_2.name = some allocateFn_2 ∧ program.find allocateFn.name = some allocateFn ∧
      program.find rawFn.name = some rawFn ∧ program.find relocateFn.name = some relocateFn ∧
      program.find deallocateFn_2.name = some deallocateFn_2 ∧ program.find deallocateFn.name = some deallocateFn ∧
      program.find reallocateFn.name = some reallocateFn ∧ program.find releaseFn.name = some releaseFn ∧
      program.find truncateFn.name = some truncateFn ∧ program.find exchangeFn.name = some exchangeFn ∧
      program.find __exchangeFn.name = some __exchangeFn ∧ program.find exchangeFn_2.name = some exchangeFn_2 ∧
      program.find __exchangeFn_2.name = some __exchangeFn_2 := by
  decide +kernel

theorem new_program (r q : Value) : Triple program VecFn (NewPre r q) (NewPost r q) := new_correct program r q

theorem moveCtor_program (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program VecFn_2 (MovePre r pb off v l) (MovePost r pb off v l) :=
  have h := program_finds_edit
  moveCtor_correct program h.2.2.2.2.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1
    h.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2 r pb off v l

theorem truncate_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    Triple program truncateFn (ReservePre pb off v l c) (TruncPost pb off v l c) := truncate_correct program pb off v l c

theorem clear_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program clearFn (VecPre pb off v l) (ClearPost pb off v) :=
  clear_correct program program_finds_edit.2.2.2.2.2.2.2.2.2.2.2.1 pb off v l

theorem shrink_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program shrinkToFitFn (VecPre pb off v l) (ShrinkPost pb off v l) :=
  have h := program_finds_edit
  shrink_correct program h.1 h.2.1 h.2.2.1 h.2.2.2.1 h.2.2.2.2.1 h.2.2.2.2.2.1 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1
    h.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.2.2.2.1 pb off v l

/-- Under an oracle that gives every allocation, `shrinkToFit()` returns: its only exception needs
`malloc`'s null, its count never past the maximum. -/
theorem shrink_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) {o : Oracle} (hg : Grants o) {m : Mem}
    {vs : List Value} (k : Nat) (h : VecPre pb off v l m vs) :
    ∃ n w, (program.run o n (shrinkToFitFn.call m vs k)).Ends (.ret w) := by
  have f := program_finds_edit
  obtain ⟨n, r, e, p, gr⟩ := shrink_oracle program f.1 f.2.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1
    f.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.2.1 pb off v l o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hg x)

end TbcHeap.Lowered.VecEdit
