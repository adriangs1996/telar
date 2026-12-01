import TbcHeap.MoveClone
import TbcHeap.VecExtend

/-!
# `Vec<int>::clone()`, as lowered

`clone_oracle`: `Vec<int>::clone() const` (`cloneFn`) constructs the result with `Vec(*memory_)`, reserves
`size_` values in it, copies the values with `copy` (a `memcpy`) and stores the size; when `reserve` unwinds,
the cleanup block runs `~Vec` on the result and resumes. Against `TbcDs.Vec.clone`: on a return the result
is a `Vec` modeled by the model's clone, holding the same list in a fresh block of exactly `size` slots, none
when empty, with the original's allocator; the original is as it was, and nothing below the call changed but
the result's 32 bytes. On `malloc`'s null, `std::bad_alloc` unwinds with nothing allocated alive, which
`TbcDs`, whose operations cannot fail, does not state; under an oracle that `Grants`, it returns
(`clone_grants`).

The callee `Vec(memory)` (`VecFn`, `vecNew_correct`) is proven here; `copy` is `VecExtend.lean`'s
(`copy_correct`), and `reserve`, the destructor and what they call are `VecPush.lean`'s and `VecInt.lean`'s.
-/

namespace TbcHeap.Lowered.VecClone

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 ptr_width Mem.Root.canWrite)
open TbcHeap.Lowered.VecInt (VecAt HeapArr Items RelocPost emptyVec zero_wrap eq_eval mul_eval u64_width
  ReservePre ReservePost VecPre DtorPost maxCount)
open TbcHeap.Lowered.MoveClone (Lds fld val_lds operands_one)
open TbcHeap.Lowered.VecExtend (CopyPre copy_correct)
open TbcHeap.Flow

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `Vec(memory)` -/

/-- What `Vec(memory)` needs: a fresh memory; `this`, the root of a live block of the caller with the
object's 32 bytes in it, as `VecAt` wants it; and the allocator, a pointer. -/
def VecNewPre (rb roff : Nat) (q : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb roff 0, q] ∧ (∃ n, m.Root rb n ∧ roff + 32 ≤ n) ∧ MemTy.ptr.admits q = true

/-- It leaves an empty `Vec` with no storage, `items_` null, and the allocator, and writes nothing but its 32
bytes. -/
def VecNewPost (rb roff : Nat) (q : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => VecAt m' rb roff emptyVec [] ∧ m'.read (.ptr rb roff 0) .ptr = some q ∧
      m'.read (.ptr rb (roff + 8) 0) .ptr = some .null ∧
      KeepsOut m.next m m' [(.ptr rb roff 0, 32)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- A store into a block leaves a cell of it apart from the store. -/
theorem read_apart {m m' : Mem} {b off o : Nat} {t : Tag} {ty ty' : MemTy} {v : Value}
    (hs : m.store (.ptr b off 0) ty v = .ok m') (d : o + ty'.width ≤ off ∨ off + ty.width ≤ o) :
    m'.read (.ptr b o t) ty' = m.read (.ptr b o t) ty' :=
  read_store_disjoint hs fun _ _ _ _ _ e e' => by cases e; cases e'; exact d

set_option maxHeartbeats 1600000 in
theorem vecNew_correct (P : Program) (rb roff : Nat) (q : Value) :
    Triple P VecFn (VecNewPre rb roff q) (VecNewPost rb roff q) := by
  intro orc m vs k ⟨fresh, hvs, ⟨n, root, fits⟩, aq⟩
  subst hvs
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead roff)
  have acc : VecFn.accepts [.ptr rb roff 0, q] = true := by simp only [Func.accepts, VecFn]; simp [aq]; rfl
  show Fin P orc _ _
  rw [enter_call k acc]
  let N := m.next
  let mE := (m.allocLocals VecFn.locals [.ptr rb roff 0, q]).1
  let L0 := (entry VecFn m).locals
  have nextE : mE.next = N + 4 := by rw [enter_next]; rfl
  have v0 : Val mE (F VecFn L0 0 0) 0 (N + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE (F VecFn L0 0 0) 1 (N + 1) .ptr q := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr rb roff 0, 32)]
  have I0 : Inv rs (fun _ => False) m mE L0 := Inv.enter fresh
  have inside : ∀ k' (ty : MemTy), k' + ty.width ≤ 32 → ∀ pb poff pt qb qoff qt, Value.ptr rb roff 0 = .ptr pb poff pt →
      Value.ptr rb (roff + k') 0 = .ptr qb qoff qt → pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 32 :=
    fun k' ty hk _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by omega⟩
  -- `memory_ = memory`, `items_ = nullptr`.
  have rootE : mE.Root rb n := (I0.keeps.root rb n rlt id root)
  obtain ⟨m1, hw1, hs1, rd1, root1, n1, o1⟩ := field_store (k := 0) (ty := .ptr) (v := q) v0 rootE
    (by simp [ptr_width]; omega) aq
  have st1 : P.step orc (St mE k (F VecFn L0 0 0)) = St m1 k (F VecFn L0 0 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v1.operand) hw1)
  have I1 : Inv rs (fun _ => False) m m1 L0 :=
    I0.store (p := .ptr rb roff 0) (n := 32) hs1 (by simp [rs]) (inside 0 .ptr (by simp [ptr_width])) ⟨_, _, _, rfl⟩
  obtain ⟨m2, hw2, hs2, rd2, root2, n2, o2⟩ := field_store (k := 8) (ty := .ptr) (v := .null)
    (vmv (L' := L0) (b' := 0) (i' := 1) v0 rfl (o1 _ (by omega))) root1 (by simp [ptr_width]; omega) rfl
  have st2 : P.step orc (St m1 k (F VecFn L0 0 1)) = St m2 k (F VecFn L0 0 2) :=
    step_stmt rfl (by simp) (exec_assign rfl hw2)
  have I2 : Inv rs (fun _ => False) m m2 L0 :=
    I1.store (p := .ptr rb roff 0) (n := 32) hs2 (by simp [rs]) (inside 8 .ptr (by simp [ptr_width])) ⟨_, _, _, rfl⟩
  -- `live 2`, `0`, `size_ = 0`.
  obtain ⟨m3, R3, v23, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn) (b := 0) (i := 2)
    (x := 2) (b0 := N + 2) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I2 rfl
    (by simp [L0, N, VecFn]) rfl rfl (fun _ _ => rvalue_cast_eq (int_const 0) rfl) rfl
  have root3 : m3.Root rb n := Mem.Root.of_block_eq (e3 _ (by omega) (by omega)) root2
  obtain ⟨m4, hw4, hs4, rd4, root4, n4, o4⟩ := field_store (k := 16) (ty := u64) (v := .int 0)
    (vmv (L' := L0.set 2 m2.next) (b' := 0) (i' := 4) v0 (List.getElem?_set_ne (by decide))
      (by rw [e3 _ (by omega) (by omega), o2 _ (by omega), o1 _ (by omega)])) root3 (by simp [u64_width]; omega) rfl
  have st4 : P.step orc (St m3 k (F VecFn (L0.set 2 m2.next) 0 4)) = St m4 k (F VecFn (L0.set 2 m2.next) 0 5) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v23.operand) hw4)
  have I4 : Inv rs (fun _ => False) m m4 (L0.set 2 m2.next) :=
    I3.store (p := .ptr rb roff 0) (n := 32) hs4 (by simp [rs]) (inside 16 u64 (by simp [u64_width])) ⟨_, _, _, rfl⟩
  -- `live 3`, `0`, `capacity_ = 0`.
  obtain ⟨m5, R5, v35, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k) (fn := VecFn) (b := 0) (i := 5)
    (x := 3) (b0 := N + 3) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I4 rfl
    (by rw [List.getElem?_set_ne (by decide)]; simp [L0, N, VecFn]) rfl rfl (fun _ _ => rvalue_cast_eq (int_const 0) rfl) rfl
  have root5 : m5.Root rb n := Mem.Root.of_block_eq (e5 _ (by omega) (by omega)) root4
  obtain ⟨m6, hw6, hs6, rd6, root6, n6, o6⟩ := field_store (k := 24) (ty := u64) (v := .int 0)
    (vmv (L' := (L0.set 2 m2.next).set 3 m4.next) (b' := 0) (i' := 7) v0
      (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)])
      (by rw [e5 _ (by omega) (by omega), o4 _ (by omega), e3 _ (by omega) (by omega), o2 _ (by omega), o1 _ (by omega)]))
    root5 (by simp [u64_width]; omega) rfl
  have st6 : P.step orc (St m5 k (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 7)) =
      St m6 k (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v35.operand) hw6)
  have I6 : Inv rs (fun _ => False) m m6 ((L0.set 2 m2.next).set 3 m4.next) :=
    I5.store (p := .ptr rb roff 0) (n := 32) hs6 (by simp [rs]) (inside 24 u64 (by simp [u64_width])) ⟨_, _, _, rfl⟩
  have stE : P.step orc (St m6 k (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8)) =
      { mem := m6.release (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8), made := k, stack := [],
        status := .ret none } := step_ret_none' rfl
  refine (((((((Reach.one st1).step st2).trans R3).step st4).trans R5).step st6).step stE).done (r := .ret none)
    ⟨rfl, rfl⟩ ?_
  obtain ⟨KF, freshF, deadF, nextF⟩ := I6.release (fr := F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8) rfl
  have eF := release_low (m := m6) (fr := F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8) I6.above rlt
  have e35 : m5.blocks rb = m4.blocks rb := e5 _ (by omega) (by omega)
  have e13 : m3.blocks rb = m2.blocks rb := e3 _ (by omega) (by omega)
  -- Each field reads what its store wrote.
  have r0 : (m6.release (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8)).read (.ptr rb roff 0) .ptr = some q := by
    rw [read_of_block_eq eF, read_apart hs6 (by simp [ptr_width]), read_of_block_eq e35, read_apart hs4 (by simp [ptr_width]),
      read_of_block_eq e13, read_apart hs2 (by simp [ptr_width])]
    simpa using rd1
  have r8 : (m6.release (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8)).read (.ptr rb (roff + 8) 0) .ptr = some .null := by
    rw [read_of_block_eq eF, read_apart hs6 (by simp [ptr_width]), read_of_block_eq e35, read_apart hs4 (by simp [ptr_width]),
      read_of_block_eq e13]
    exact rd2
  have r16 : (m6.release (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8)).read (.ptr rb (roff + 16) 0) u64 =
      some (.int 0) := by
    rw [read_of_block_eq eF, read_apart hs6 (by simp [u64_width]), read_of_block_eq e35]
    exact rd4
  have r24 : (m6.release (F VecFn ((L0.set 2 m2.next).set 3 m4.next) 0 8)).read (.ptr rb (roff + 24) 0) u64 =
      some (.int 0) := by
    rw [read_of_block_eq eF]; exact rd6
  exact ⟨⟨⟨rfl, Nat.le_refl 0, fun _ => rfl⟩, ⟨n, Mem.Root.of_block_eq eF root6, fits⟩, ⟨q, r0, aq⟩,
    ⟨.null, r8, Or.inl ⟨rfl, rfl⟩⟩, r16, r24, by simp [emptyVec, TbcDs.Raw.fresh]⟩, r0, r8, KF, freshF, deadF, nextF⟩

/-! ## Frames that hold a block their callee allocated -/


/-- A call that left alive, from its frame on, only the block `hb`: the caller keeps it with its locals. -/
theorem inv_new {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m1 m2 : Mem} {L : List Nat} {hb : Nat}
    (h : Inv rs own m0 m1 L) (k : KeepsOut m1.next m1 m2 rs own)
    (d : ∀ b, m1.next ≤ b → b ≠ hb → (m2.blocks b).alive = false) (fresh : m2.Fresh)
    (le : m1.next ≤ hb) (lt : hb < m2.next) : Inv rs own m0 m2 (hb :: L) := by
  refine ⟨fresh, fun b le' al => ?_, h.keeps.trans (k.mono h.next), by have := h.next; omega, fun b hm => ?_,
    fun b hm => ?_⟩
  · by_cases lt1 : b < m1.next
    · cases hm : (m1.blocks b).alive with
      | true => exact List.mem_cons_of_mem _ (h.conf b le' hm)
      | false => rw [k.dead b lt1 hm] at al; cases al
    · by_cases e : b = hb
      · exact e ▸ List.mem_cons_self
      · rw [d b (by omega) e] at al; cases al
  · rcases List.mem_cons.1 hm with rfl | hl
    · have := h.next; omega
    · exact h.above b hl
  · rcases List.mem_cons.1 hm with rfl | hl
    · exact lt
    · have := h.below b hl; omega

/-- The return of a frame whose locals and the blocks `X` its callees allocated are alive: only `X` stays. -/
theorem inv_release_x {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m1 : Mem} {X L : List Nat}
    (h : Inv rs own m0 m1 (X ++ L)) {fr : Frame} (e : fr.locals = L) (hx : ∀ b ∈ X, b ∉ L) :
    KeepsOut m0.next m0 (m1.release fr) rs own ∧ (m1.release fr).Fresh ∧
      (∀ b, m0.next ≤ b → ((m1.release fr).blocks b).alive = true → b ∈ X) ∧ m0.next ≤ (m1.release fr).next ∧
      ∀ b ∈ X, (m1.release fr).blocks b = m1.blocks b := by
  subst e
  refine ⟨h.keeps.trans (KeepsOut.of_eq fun b lt =>
      release_low (fun c hc => h.above c (List.mem_append_right _ hc)) lt), h.fresh.release _,
    fun b le al => ?_, by rw [Mem.release_next]; exact h.next, fun b hb => Mem.release_other _ _ (hx b hb)⟩
  by_cases hm : b ∈ fr.locals
  · rw [Mem.release_local _ _ hm] at al; cases al
  · rw [Mem.release_other _ _ hm] at al
    rcases List.mem_append.1 (h.conf b le al) with h' | h'
    · exact h'
    · exact absurd h' hm

/-! ## `clone()` -/

/-- The model's `reserve` of a `Vec` with no storage: fresh storage of the count. -/
theorem reserve_empty (c : Nat) : emptyVec.reserve c = .ok { raw := TbcDs.Raw.fresh c, size := 0 } := by
  unfold TbcDs.Vec.reserve
  by_cases hc : c ≤ emptyVec.raw.cap
  · have : c = 0 := by simpa [emptyVec, TbcDs.Raw.fresh] using hc
    subst this; rfl
  · simp only [hc, ite_false]; rfl

/-- The model's `clone`: storage of exactly the size. -/
theorem clone_eq {v : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) :
    ∃ w, v.clone = .ok w ∧ w.Rep l ∧ w.raw.cap = v.size := by
  obtain ⟨w, hw, hr⟩ := TbcDs.Vec.clone_rep h
  refine ⟨w, hw, hr, ?_⟩
  unfold TbcDs.Vec.clone at hw
  rw [h.readAll] at hw
  obtain ⟨r1, he1, hc1, -⟩ := TbcDs.constructList_ok l (TbcDs.Raw.fresh v.size) 0
    (by simp [TbcDs.Raw.fresh]; have := h.1; omega) (fun _ _ => rfl)
  simp only [Res.ok_bind, he1, Res.pure_eq] at hw
  cases hw
  simpa [TbcDs.Raw.fresh] using hc1

/-- What `clone()` needs: a fresh memory; the result's place, the root of a live block of the caller with
32 bytes there; and `this` designating a `Vec`. Clang passes the result's pointer `sret noalias`, so a
call whose arguments reach the result's object is undefined there: the result lies in another block than
the `Vec` and its storage (as `BoxInt.MakePre` keeps it apart). -/
def ClonePre (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb roff 0, .ptr pb off 0] ∧ (∃ n, m.Root rb n ∧ roff + 32 ≤ n) ∧ VecAt m pb off v l ∧
    rb ≠ pb ∧ ∀ hb, VecInt.Owns m pb off hb → rb ≠ hb

/-- On a return, the result is a `Vec` modeled by `Vec.clone`'s, holding the same list in storage of exactly
its size, with the `Vec`'s allocator: when the list is empty, no storage and nothing allocated; else a block
from `m.next` on, the only one alive from there. The `Vec` is as it was, and nothing below the call changed
but the result's 32 bytes. On `malloc`'s null, only when there is a value to copy, `std::bad_alloc` unwinds
with the `Vec` as it was and nothing allocated alive; of the result's bytes, which Clang passes
`dead_on_unwind`, it says nothing. It never traps. -/
def ClonePost (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ w, v.clone = .ok w ∧ VecAt m' rb roff w l ∧ w.raw.cap = l.length ∧
      m'.read (.ptr rb roff 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ VecAt m' pb off v l ∧
      Keeps m.next m m' (.ptr rb roff 0) 32 ∧ m'.Fresh ∧ m.next ≤ m'.next ∧
      (l = [] → m'.read (.ptr rb (roff + 8) 0) .ptr = some .null ∧ m'.DeadFrom m.next) ∧
      (l ≠ [] → ∃ hb, VecInt.Owns m' rb roff hb ∧ m.next ≤ hb) ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → VecInt.Owns m' rb roff b)
  | .unwind e, m' => e = "std::bad_alloc" ∧ l ≠ [] ∧ VecAt m' pb off v l ∧ Keeps m.next m m' (.ptr rb roff 0) 32 ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 8000000 in
/-- `clone()`'s triple, and it returns under an oracle that `Grants`. -/
theorem clone_oracle (P : Program) (nm : P.find "memcpy" = none)
    (found_v : P.find VecFn.name = some VecFn) (found_r : P.find reserveFn.name = some reserveFn)
    (found_c : P.find copyFn.name = some copyFn) (found_d : P.find _VecFn.name = some _VecFn)
    (spec_r : ∀ pb off v l c, TripleO P reserveFn (ReservePre pb off v l c)
      (fun o m vs r m' => ReservePost pb off v l c m vs r m' ∧ (c ≤ maxCount → Granted o r)))
    (spec_d : ∀ pb off v l, Triple P _VecFn (VecPre pb off v l) (DtorPost pb off v))
    (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    TripleO P cloneFn (ClonePre rb roff pb off v l)
      (fun o m vs r m' => ClonePost rb roff pb off v l m vs r m' ∧ Granted o r) := by
  intro orc m vs k ⟨fresh, hvs, ⟨nr, rootR, fitsR⟩, h, ne, nh⟩
  subst hvs
  have plt := h.lt fresh
  have rlt : rb < m.next := fresh.lt_of_canRead (rootR.canRead roff)
  obtain ⟨np, rootP, fitsP⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q, hq, aq⟩ := h.memory
  have mxc : v.size ≤ maxCount := by unfold maxCount; omega
  have acc : cloneFn.accepts [.ptr rb roff 0, .ptr pb off 0] = true := by simp [Func.accepts, cloneFn, MemTy.admits]
  show Fin P orc _ (fun r m' => ClonePost rb roff pb off v l m [.ptr rb roff 0, .ptr pb off 0] r m' ∧ Granted orc r)
  rw [enter_call k acc]
  let N := m.next
  let mE := (m.allocLocals cloneFn.locals [.ptr rb roff 0, .ptr pb off 0]).1
  let L0 := (entry cloneFn m).locals
  have nextE : mE.next = N + 3 := by rw [enter_next]; rfl
  have v0 : Val mE (F cloneFn L0 0 0) 0 (N + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE (F cloneFn L0 0 0) 1 (N + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr rb roff 0, 32)]
  have I0 : Inv rs (fun _ => False) m mE L0 := Inv.enter fresh
  -- What a frame that wrote only the result keeps below `m.next`.
  have outB : ∀ b o ty, b ≠ rb → ∀ r ∈ rs, Outside r.1 r.2 b o ty :=
    fun b o ty nb => outs_cons (outside_ptr _ rfl (Or.inl nb)) outs_nil
  have apL : ∀ c, c ≠ rb → ∀ r ∈ rs, Apart r.1 c := fun c nc r hr => by
    simp only [rs, List.mem_cons, List.mem_nil_iff, or_false] at hr; subst hr; intro _ _ _ e; cases e; exact nc
  have kV : ∀ {m' : Mem}, KeepsOut m.next m m' rs (fun _ => False) → VecAt m' pb off v l := fun K =>
    h.of_reads (fun o ty _ => K.read pb _ 0 ty plt id (outB _ _ _ (Ne.symm ne))) (fun n' r => K.root pb n' plt id r)
      fun hb o _ ha => ha.of_keepsOut K (ha.lt fresh) id (apL _ (Ne.symm (nh hb o)))
  -- `live 2`, `*memory_` into it.
  obtain ⟨m1, R1, v21, I1, n1, E1, -, -⟩ := MoveClone.live_ld (P := P) (o := orc) (k := k) (fn := cloneFn) (b := 0)
    (i := 0) (x := 2) (b0 := N + 2) (ty := .ptr) (rv := .use (.copy (.«at» 1 0 .ptr))) (v := q) I0 rfl
    (by simp [L0, N, cloneFn]) rfl rfl
    (fun m' e => by
      have ep := e pb (by omega) (by omega)
      obtain ⟨m'', op, ld⟩ := fld (k := 0) (ty := .ptr) (v := q)
        (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega)))
        (Mem.Root.of_block_eq ep (I0.keeps.root pb np plt id rootP))
        (by rw [read_of_block_eq ep, I0.keeps.read pb _ 0 _ plt id (outB _ _ _ (Ne.symm ne))]; simpa using hq)
      exact ⟨m'', rvalue_use op, ld⟩) aq
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v21 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne' => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne')]
  have v01 : Val m1 (F cloneFn L1 0 2) 0 (N + 0) .ptr (.ptr rb roff 0) :=
    vmv v0 (g1 0 (by decide)) (E1 _ (by omega) (by omega) v0.own)
  have v11 : Val m1 (F cloneFn L1 0 2) 1 (N + 1) .ptr (.ptr pb off 0) :=
    vmv v1 (g1 1 (by decide)) (E1 _ (by omega) (by omega) v1.own)
  -- `Vec result{*memory_}`.
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := St m1 k (F cloneFn L1 0 2)) (dest := none)
    (vecNew_correct P rb roff q) rfl rfl rfl (operands_cons v01.operand (operands_cons v21.operand operands_nil)) found_v
    ⟨I1.fresh, rfl, ⟨nr, I1.keeps.root rb nr rlt id rootR, fitsR⟩, aq⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv2 =>
  cases rv2 with
  | some _ => exact hp2.elim
  | none =>
  obtain ⟨hV2, rq2, nul2, K2, fresh2, dead2, next2⟩ := hp2
  replace K2 : KeepsOut m1.next m1 m2 rs (fun _ => False) := K2
  replace next2 : m1.next ≤ m2.next := next2
  replace dead2 : m2.DeadFrom m1.next := dead2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv rs (fun _ => False) m m2 L1 := I1.call K2 dead2 fresh2 next2
  have R2 : Reach P orc (St m1 k (F cloneFn L1 0 2))
      { mem := m2, made := k2, stack := [F cloneFn L1 0 2], status := .ret none } := ⟨n2, hs2⟩
  have st2a : P.step orc { mem := m2, made := k2, stack := [F cloneFn L1 0 2], status := .ret none } =
      St m2 k2 (F cloneFn L1 0 3) := step_resume rfl
  have st2b : P.step orc (St m2 k2 (F cloneFn L1 0 3)) = St m2 k2 (F cloneFn L1 1 0) := step_goto' rfl
  have v02 : Val m2 (F cloneFn L1 1 0) 0 (N + 0) .ptr (.ptr rb roff 0) :=
    (v01.of_keepsOut K2 (by omega) id (apL _ (by omega))).retarget rfl rfl
  have v12 : Val m2 (F cloneFn L1 1 0) 1 (N + 1) .ptr (.ptr pb off 0) :=
    (v11.of_keepsOut K2 (by omega) id (apL _ (by omega))).retarget rfl rfl
  -- `result.reserve(size_)`.
  have rs2 : m2.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [I2.keeps.read pb _ 0 _ plt id (outB _ _ _ (Ne.symm ne))]; exact h.size
  obtain ⟨m2', op2, ld2⟩ := fld v12 (I2.keeps.root pb np plt id rootP) rs2
  have ev2 : m2.operands (F cloneFn L1 1 0) [.copy (.var 0), .copy (.«at» 1 16 u64)] =
      .ok (m2', [.ptr rb roff 0, .int v.size]) := by
    simp only [Mem.operands, v02.operand, op2, Res.ok_bind, Res.pure_eq]
  have hV2' : VecAt m2' rb roff emptyVec [] := VecInt.VecAt.of_keepsAll hV2 ld2.keeps fresh2
  have nul2' : m2'.read (.ptr rb (roff + 8) 0) .ptr = some .null := by rw [ld2.read]; exact nul2
  have noOwn2 : ∀ b, ¬VecInt.Owns m2' rb roff b := fun b o => by unfold VecInt.Owns at o; rw [nul2'] at o; cases o
  have I2' := ld2.inv I2
  obtain ⟨n3, r3, m3, ⟨hp3, gr3⟩, ha3⟩ := call_rule_oracle (o := orc) (s := St m2 k2 (F cloneFn L1 1 0)) (dest := none)
    (spec_r rb roff emptyVec [] v.size) rfl rfl rfl ev2 found_r ⟨ld2.fresh fresh2, rfl, hV2', by omega⟩
  have R3 : Reach P orc (St mE k (F cloneFn L0 0 0)) (St m2 k2 (F cloneFn L1 1 0)) :=
    ((R1.trans R2).step st2a).step st2b
  cases r3 with
  | trap => exact hp3.elim
  | unwind e =>
    -- `malloc`'s null: the cleanup destroys the result and resumes.
    obtain ⟨capLt, he, hV3, ka3, fresh3, dead3, next3⟩ := hp3
    have e3 : e = "std::bad_alloc" := by
      rcases he with ⟨-, h'⟩ | ⟨h', -⟩
      · omega
      · exact h'
    have pos : 0 < v.size := by simpa [emptyVec, TbcDs.Raw.fresh] using capLt
    have hs3 := ha3.unwind_eq
    rw [unwindInto_pad (l := 2) rfl] at hs3
    generalize (P.run orc n3 (St m2 k2 (F cloneFn L1 1 0))).made = k3 at hs3
    replace ka3 : KeepsAll m2'.next m2' m3 := ka3
    replace dead3 : m3.DeadFrom m2'.next := dead3
    replace next3 : m2'.next ≤ m3.next := next3
    have nx2 : N + 3 < m2'.next := by rw [ld2.next]; omega
    let frU : Frame := Frame.mk cloneFn L1 2 0 (some e)
    have I3 : Inv rs (fun _ => False) m m3 L1 := I2'.call (KeepsOut.of_all ka3) dead3 fresh3 next3
    have nul3 : m3.read (.ptr rb (roff + 8) 0) .ptr = some .null := by
      rw [(ka3 .null 0).read rb _ 0 .ptr (by omega) (fun _ _ _ e' => by cases e')]; exact nul2'
    have v03 : Val m3 frU 0 (N + 0) .ptr (.ptr rb roff 0) :=
      ((val_lds v02 ld2).of_keeps (ka3 .null 0) (by omega) (fun _ _ _ e' => by cases e')).retarget rfl rfl
    obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := k3, stack := [frU], status := .running })
      (dest := none) (spec_d rb roff emptyVec []) rfl rfl rfl (operands_cons v03.operand operands_nil) found_d
      ⟨I3.fresh, rfl, hV3⟩
    cases r4 with
    | trap => exact hp4.elim
    | unwind _ => exact hp4.elim
    | ret rv4 =>
    cases rv4 with
    | some _ => exact hp4.elim
    | none =>
    obtain ⟨-, K4, -, fresh4, dead4, next4⟩ := hp4
    replace K4 : KeepsOut m3.next m3 m4 rs (VecInt.Owns m3 rb roff) := K4
    obtain ⟨k4, hs4⟩ := ha4.ret_ex
    have I4 : Inv rs (fun _ => False) m m4 L1 :=
      I3.call (K4.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b o => by
        unfold VecInt.Owns at o; rw [nul3] at o; cases o) dead4 fresh4 next4
    have R3' : Reach P orc (St m2 k2 (F cloneFn L1 1 0))
        { mem := m3, made := k3, stack := [frU], status := .running } := ⟨n3, hs3⟩
    have R4 : Reach P orc { mem := m3, made := k3, stack := [frU], status := .running }
        { mem := m4, made := k4, stack := [frU], status := .ret none } := ⟨n4, hs4⟩
    have st4a : P.step orc { mem := m4, made := k4, stack := [frU], status := .ret none } =
        { mem := m4, made := k4, stack := [frU.next], status := .running } := step_resume rfl
    have st4b : P.step orc { mem := m4, made := k4, stack := [frU.next], status := .running } =
        { mem := m4.release frU.next, made := k4, stack := [], status := .unwind e } := step_resume_term rfl rfl
    refine ((((R3.trans R3').trans R4).step st4a).step st4b).done (r := .unwind e) ⟨rfl, rfl⟩ ⟨?_, gr3 mxc⟩
    obtain ⟨KF, freshF, deadF, nextF⟩ := I4.release (fr := frU.next) rfl
    exact ⟨e3, fun hl => by have := h.rep.1; rw [hl] at this; simp at this; omega, kV KF, KF.single, freshF, deadF,
      nextF⟩
  | ret rv3 =>
    cases rv3 with
    | some _ => exact hp3.elim
    | none =>
    obtain ⟨v', hres, hV3, rq3, K3, -, newer3, loads3, fresh3, alive3, next3⟩ := hp3
    rw [reserve_empty] at hres
    cases hres
    obtain ⟨k3, hs3⟩ := ha3.ret_ex
    replace K3 : KeepsOut m2'.next m2' m3 rs (VecInt.Owns m2' rb roff) := K3
    replace next3 : m2'.next ≤ m3.next := next3
    have K3' : KeepsOut m2'.next m2' m3 rs (fun _ => False) :=
      K3.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b o => noOwn2 b o
    have nx2 : N + 3 < m2'.next := by rw [ld2.next]; omega
    -- The storage the result holds: none, or a block from `m2'.next` on that the frame keeps.
    obtain ⟨X, t, I3, hX, rt3, tX⟩ : ∃ (X : List Nat) (t : Value), Inv rs (fun _ => False) m m3 (X ++ L1) ∧
        (∀ b ∈ X, VecInt.Owns m3 rb roff b ∧ m.next ≤ b ∧ b ∉ L1) ∧ m3.read (.ptr rb (roff + 8) 0) .ptr = some t ∧
        ((v.size = 0 ∧ X = [] ∧ t = .null) ∨
          (0 < v.size ∧ ∃ hb, X = [hb] ∧ t = .ptr hb 0 0 ∧ HeapArr m3 hb (TbcDs.Raw.fresh v.size) ∧ hb ≠ rb ∧
            m2'.next ≤ hb)) := by
      by_cases z : v.size = 0
      · have ld := loads3 (by simp [emptyVec, TbcDs.Raw.fresh, z])
        refine ⟨[], .null, I2'.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next, by simp, ?_,
          Or.inl ⟨z, rfl, rfl⟩⟩
        rw [ld.read rb _ 0 .ptr (by omega)]; exact nul2'
      · obtain ⟨it, ri, hi⟩ := hV3.items
        rcases hi with ⟨-, c0⟩ | ⟨hb, rfl, hne, ha⟩
        · simp [TbcDs.Raw.fresh] at c0; omega
        · have ge := newer3 (by simp [emptyVec, TbcDs.Raw.fresh]; omega) hb ri
          have hlt := ha.lt fresh3
          refine ⟨[hb], .ptr hb 0 0, inv_new I2' K3' (fun b le nb => ?_) fresh3 ge hlt, ?_, ri,
            Or.inr ⟨by omega, hb, rfl, rfl, ha, hne, ge⟩⟩
          · cases hal : (m3.blocks b).alive
            · rfl
            · have := alive3 b le hal
              unfold VecInt.Owns at this; rw [ri] at this; cases this; exact absurd rfl nb
          · intro b hbm
            simp only [List.mem_singleton] at hbm
            subst hbm
            exact ⟨ri, by have := I2'.next; omega, fun hm => by have := I2'.below b hm; omega⟩
    have R3' : Reach P orc (St m2 k2 (F cloneFn L1 1 0))
        { mem := m3, made := k3, stack := [F cloneFn L1 1 0], status := .ret none } := ⟨n3, hs3⟩
    have st3 : P.step orc { mem := m3, made := k3, stack := [F cloneFn L1 1 0], status := .ret none } =
        St m3 k3 (F cloneFn L1 1 1) := step_resume rfl
    have v03 : Val m3 (F cloneFn L1 1 1) 0 (N + 0) .ptr (.ptr rb roff 0) :=
      ((val_lds v02 ld2).of_keepsOut K3' (by omega) id (apL _ (by omega))).retarget rfl rfl
    have v13 : Val m3 (F cloneFn L1 1 1) 1 (N + 1) .ptr (.ptr pb off 0) :=
      ((val_lds v12 ld2).of_keepsOut K3' (by omega) id (apL _ (by omega))).retarget rfl rfl
    -- `copy(items_, size_, result.items_)`.
    obtain ⟨it0, ri0, hi0⟩ := h.items
    have rd3 : ∀ b o ty, b < m.next → b ≠ rb → m3.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
      fun b o ty lt nb => I3.keeps.read b o 0 ty lt id (outB _ _ _ nb)
    have rootP3 : m3.Root pb np := I3.keeps.root pb np plt id rootP
    have rootR3 : m3.Root rb nr := I3.keeps.root rb nr rlt id rootR
    obtain ⟨ma, opa, lda⟩ := fld (k := 8) v13 rootP3 (by rw [rd3 _ _ _ plt (Ne.symm ne)]; exact ri0)
    obtain ⟨mb, opb, ldb⟩ := fld (k := 16) (val_lds v13 lda) (lda.root rootP3)
      (by rw [lda.read, rd3 _ _ _ plt (Ne.symm ne)]; exact h.size)
    obtain ⟨mc, opc, ldc⟩ := fld (k := 8) (val_lds (val_lds v03 lda) ldb) (ldb.root (lda.root rootR3))
      (by rw [ldb.read, lda.read]; exact rt3)
    have ldm := (lda.trans ldb).trans ldc
    have ev4 : m3.operands (F cloneFn L1 1 1) [.copy (.«at» 1 8 .ptr), .copy (.«at» 1 16 u64), .copy (.«at» 0 8 .ptr)] =
        .ok (mc, [it0, .int v.size, t]) := by
      simp only [Mem.operands, opa, opb, opc, Res.ok_bind, Res.pure_eq]
    have Ic := ldm.inv I3
    have tlo : ∀ tb toff tt, t = .ptr tb toff tt → m2'.next ≤ tb ∧ tb ≠ rb := by
      intro tb toff tt e
      rcases tX with ⟨-, -, rfl⟩ | ⟨-, hb, rfl, rfl, -, hbr, ge⟩
      · cases e
      · cases e; exact ⟨ge, hbr⟩
    have nx2' := I2'.next
    have pre4 : CopyPre it0 t v.size mc [it0, .int v.size, t] := by
      refine ⟨ldm.fresh I3.fresh, rfl, ?_, ?_, by omega, fun hpos => ?_⟩
      · rcases hi0 with ⟨rfl, -⟩ | ⟨_, rfl, -⟩ <;> rfl
      · rcases tX with ⟨-, -, rfl⟩ | ⟨-, _, -, rfl, -⟩ <;> rfl
      · rcases tX with ⟨z, -, -⟩ | ⟨-, hb, hXe, rfl, ha3, hbr, ge⟩
        · omega
        rcases hi0 with ⟨-, c0⟩ | ⟨hb0, rfl, hne0, ha0⟩
        · omega
        have hlt0 := ha0.lt fresh
        have o0 : m3.Own hb0 := I3.keeps.owned hb0 hlt0 id ha0.own
        have s0 : (m3.blocks hb0).size = 4 * v.raw.cap := by
          rw [(I3.keeps.root hb0 _ hlt0 id ha0.own.root).2.1, ha0.size]
        have oc0 : mc.Own hb0 := Mem.Own.of_block_eq (ldm.own_eq o0) o0
        have oc : mc.Own hb := Mem.Own.of_block_eq (ldm.own_eq ha3.own) ha3.own
        refine ⟨hb0, 0, 0, hb, 0, 0, rfl, rfl, oc0.root.canRead 0, Mem.Root.canWrite oc.root 0, ?_, ?_,
          fun e => absurd e (by omega)⟩
        · rw [ldm.own_eq o0, s0]; omega
        · rw [ldm.own_eq ha3.own, ha3.size]; simp [TbcDs.Raw.fresh]
    obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m3 k3 (F cloneFn L1 1 1)) (dest := none)
      (copy_correct P nm it0 t v.size) rfl rfl rfl ev4 found_c pre4
    cases r5 with
    | trap => exact hp5.elim
    | unwind _ => exact hp5.elim
    | ret rv5 =>
    cases rv5 with
    | some _ => exact hp5.elim
    | none =>
    obtain ⟨cp5, K5, -, fresh5, dead5, next5⟩ := hp5
    replace K5 : Keeps mc.next mc m5 t (4 * v.size) := K5
    obtain ⟨k5, hs5⟩ := ha5.ret_ex
    have nxc : m3.next = mc.next := ldm.next.symm
    have I5 : Inv rs (fun _ => False) m m5 (X ++ L1) :=
      Ic.call' (VecInt.KeepsOut.of_away (K5.mono Ic.next) fun tb _ _ e => by have := (tlo _ _ _ e).1; omega)
        (fun b lt d => K5.dead b lt d) dead5 fresh5 next5
    have R5 : Reach P orc (St m3 k3 (F cloneFn L1 1 1))
        { mem := m5, made := k5, stack := [F cloneFn L1 1 1], status := .ret none } := ⟨n5, hs5⟩
    have st5 : P.step orc { mem := m5, made := k5, stack := [F cloneFn L1 1 1], status := .ret none } =
        St m5 k5 (F cloneFn L1 1 2) := step_resume rfl
    have apT : ∀ c, c < m2'.next → Apart t c := fun c lt tb _ _ e => by have := (tlo _ _ _ e).1; omega
    have outT : ∀ b o ty, b ≠ rb → b < m.next → Outside t (4 * v.size) b o ty := fun b o ty _ lt tb _ _ e =>
      Or.inl (by have := (tlo _ _ _ e).1; omega)
    have outTR : ∀ o ty, Outside t (4 * v.size) rb o ty := fun o ty tb _ _ e => Or.inl (Ne.symm (tlo _ _ _ e).2)
    -- `result.size_ = size_`.
    have v05 : Val m5 (F cloneFn L1 1 2) 0 (N + 0) .ptr (.ptr rb roff 0) :=
      ((val_lds v03 ldm).of_keeps K5 (by omega) (apT _ (by omega))).retarget rfl rfl
    have v15 : Val m5 (F cloneFn L1 1 2) 1 (N + 1) .ptr (.ptr pb off 0) :=
      ((val_lds v13 ldm).of_keeps K5 (by omega) (apT _ (by omega))).retarget rfl rfl
    have rootP5 : m5.Root pb np := K5.root pb np (by omega) (ldm.root rootP3)
    have rootR5 : m5.Root rb nr := K5.root rb nr (by omega) (ldm.root rootR3)
    obtain ⟨md, opd, ldd⟩ := fld (k := 16) v15 rootP5
      (by rw [K5.read pb _ 0 _ (by omega) (outT _ _ _ (Ne.symm ne) plt), ldm.read, rd3 _ _ _ plt (Ne.symm ne)]
          exact h.size)
    obtain ⟨m6, hw6, hs6, rd6, -, n6, o6⟩ := field_store (k := 16) (ty := u64) (v := .int v.size) (val_lds v05 ldd)
      (ldd.root rootR5) (by simp [u64_width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have st6 : P.step orc (St m5 k5 (F cloneFn L1 1 2)) = St m6 k5 (F cloneFn L1 1 3) :=
      step_stmt rfl (by simp) (exec_assign (rvalue_use opd) hw6)
    have I6 : Inv rs (fun _ => False) m m6 (X ++ L1) :=
      (ldd.inv I5).store (p := .ptr rb roff 0) (n := 32) hs6 (by simp [rs])
        (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
    have stE : P.step orc (St m6 k5 (F cloneFn L1 1 3)) =
        { mem := m6.release (F cloneFn L1 1 3), made := k5, stack := [], status := .ret none } := step_ret_none' rfl
    refine ((((((R3.trans R3').step st3).trans R5).step st5).step st6).step stE).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨?_, fun _ _ e => by cases e⟩
    -- The memory it returns.
    obtain ⟨KF, freshF, aliveF, nextF, eX⟩ := inv_release_x I6 (fr := F cloneFn L1 1 3) rfl fun b hb => (hX b hb).2.2
    have eR : (m6.release (F cloneFn L1 1 3)).blocks rb = m6.blocks rb :=
      release_low (fun c hc => I6.above c (List.mem_append_right _ hc)) rlt
    have chainR : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o →
        (m6.release (F cloneFn L1 1 3)).read (.ptr rb (roff + o) 0) ty = m3.read (.ptr rb (roff + o) 0) ty := by
      intro o ty ho
      rw [read_of_block_eq eR, read_apart hs6 (by have : u64.width = 8 := rfl; omega), ldd.read,
        K5.read rb _ 0 ty (by omega) (outTR _ _), ldm.read]
    obtain ⟨w, hw, hwr, hwc⟩ := clone_eq h.rep
    have hsz : w.size = v.size := by rw [hwr.1, h.rep.1]
    have rq : (m6.release (F cloneFn L1 1 3)).read (.ptr rb roff 0) .ptr = some q := by
      have := chainR 0 .ptr (by simp [ptr_width]); simp only [Nat.add_zero] at this
      rw [this, rq3, ld2.read]; exact rq2
    have r8 : (m6.release (F cloneFn L1 1 3)).read (.ptr rb (roff + 8) 0) .ptr = some t := by
      rw [chainR 8 .ptr (by simp [ptr_width])]; exact rt3
    have owF : ∀ b, VecInt.Owns m3 rb roff b → VecInt.Owns (m6.release (F cloneFn L1 1 3)) rb roff b := fun b o => by
      unfold VecInt.Owns at o ⊢; rw [r8]; rw [rt3] at o; exact o
    have items : Items (m6.release (F cloneFn L1 1 3)) rb t w.raw := by
      rcases tX with ⟨z, -, rfl⟩ | ⟨pos, hb, hXe, rfl, ha3, hbr, ge⟩
      · exact Or.inl ⟨rfl, by omega⟩
      · refine Or.inr ⟨hb, rfl, hbr, ?_⟩
        have hlt3 : hb < m3.next := ha3.lt I3.fresh
        have oc : mc.Own hb := Mem.Own.of_block_eq (ldm.own_eq ha3.own) ha3.own
        have o5 : m5.Own hb := K5.own hb (by omega) oc
        have eF5 : (m6.release (F cloneFn L1 1 3)).blocks hb = m5.blocks hb := by
          rw [eX hb (by rw [hXe]; exact List.mem_singleton_self _), o6 hb hbr, ldd.own_eq o5]
        obtain ⟨it0', ri0', hi0'⟩ := h.items
        rw [ri0] at ri0'; cases ri0'
        rcases hi0 with ⟨-, c0⟩ | ⟨hb0, rfl, hne0, ha0⟩
        · omega
        have hlt0 := ha0.lt fresh
        refine ⟨Mem.Own.of_block_eq eF5 o5, by rw [eF5, K5.kind hb (by omega), ldm.own_eq ha3.own]; exact ha3.heap,
          by rw [eF5, (K5.root hb _ (by omega) oc.root).2.1, ldm.own_eq ha3.own, ha3.size, hwc]; simp [TbcDs.Raw.fresh],
          fun j y hj hy => ?_⟩
        have sj : v.raw.slot j = some y := by rw [h.rep.2.2 j, ← hwr.2.2 j]; exact hy
        obtain ⟨ry, ay⟩ := ha0.slot j y (by omega) sj
        refine ⟨?_, ay⟩
        have c5 := cp5 hb0 0 0 hb 0 0 rfl rfl (4 * j) i32 (by simp [MemTy.width]; omega)
        simp only [Nat.zero_add] at c5
        rw [read_of_block_eq eF5, c5, ldm.read, rd3 _ _ _ hlt0 (Ne.symm (nh hb0 ri0))]
        exact ry
    refine ⟨w, hw, ⟨hwr, ⟨nr, KF.root rb nr rlt id rootR, fitsR⟩, ⟨q, rq, aq⟩, ⟨t, r8, items⟩,
      by rw [read_of_block_eq eR, hsz]; exact rd6,
      by rw [chainR 24 u64 (by simp), hwc]; exact hV3.cap, by have := h.bound; rw [hwc]; omega⟩,
      by rw [hwc, h.rep.1], by rw [rq, hq], kV KF, KF.single, freshF, nextF, fun hl => ?_, fun hl => ?_,
      fun b le al => ?_⟩
    · have z : v.size = 0 := by rw [h.rep.1, hl]; rfl
      rcases tX with ⟨-, hX0, rfl⟩ | ⟨pos, -⟩
      · refine ⟨r8, fun b le => ?_⟩
        cases hal : ((m6.release (F cloneFn L1 1 3)).blocks b).alive
        · rfl
        · have := aliveF b le hal; rw [hX0] at this; cases this
      · omega
    · rcases tX with ⟨z, -⟩ | ⟨-, hb, hXe, rfl, -, -, ge⟩
      · exact absurd (by have := h.rep.1; rw [z] at this; exact List.eq_nil_of_length_eq_zero this.symm) hl
      · have hm : hb ∈ X := by rw [hXe]; exact List.mem_singleton_self _
        exact ⟨hb, owF hb (hX hb hm).1, (hX hb hm).2.1⟩
    · exact owF b (hX b (aliveF b le al)).1

theorem clone_correct (P : Program) (nm : P.find "memcpy" = none)
    (found_v : P.find VecFn.name = some VecFn) (found_r : P.find reserveFn.name = some reserveFn)
    (found_c : P.find copyFn.name = some copyFn) (found_d : P.find _VecFn.name = some _VecFn)
    (spec_r : ∀ pb off v l c, TripleO P reserveFn (ReservePre pb off v l c)
      (fun o m vs r m' => ReservePost pb off v l c m vs r m' ∧ (c ≤ maxCount → Granted o r)))
    (spec_d : ∀ pb off v l, Triple P _VecFn (VecPre pb off v l) (DtorPost pb off v))
    (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P cloneFn (ClonePre rb roff pb off v l) (ClonePost rb roff pb off v l) :=
  (clone_oracle P nm found_v found_r found_c found_d spec_r spec_d rb roff pb off v l).triple fun _ _ _ _ _ h => h.1

/-! ## Over the lowered program -/

theorem program_finds_clone :
    program.find VecFn.name = some VecFn ∧ program.find reserveFn.name = some reserveFn ∧
      program.find copyFn.name = some copyFn ∧ program.find _VecFn.name = some _VecFn := by
  decide +kernel

theorem reserve_program_oracle (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    TripleO program reserveFn (ReservePre pb off v l c)
      (fun o m vs r m' => ReservePost pb off v l c m vs r m' ∧ (c ≤ maxCount → Granted o r)) :=
  have f := TbcHeap.Lowered.BoxInt.program_finds
  have f' := VecInt.program_finds_vec
  VecInt.reserve_oracle program f.1 f.2.1 f'.1 f.2.2.1 f'.2.1 f'.2.2.1 f'.2.2.2.1 f.2.2.2.2.2.2.2.2.1 f'.2.2.2.2.1
    f'.2.2.2.2.2.2.2.2.1 pb off v l c

theorem clone_program_oracle (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    TripleO program cloneFn (ClonePre rb roff pb off v l)
      (fun o m vs r m' => ClonePost rb roff pb off v l m vs r m' ∧ Granted o r) :=
  have f := program_finds_clone
  clone_oracle program VecInt.program_finds_vec.1 f.1 f.2.1 f.2.2.1 f.2.2.2 reserve_program_oracle VecInt.dtor_program
    rb roff pb off v l

theorem clone_program (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program cloneFn (ClonePre rb roff pb off v l) (ClonePost rb roff pb off v l) :=
  (clone_program_oracle rb roff pb off v l).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `clone()` returns: its only exception needs `malloc`'s
null. -/
theorem clone_grants (rb roff pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) {o : Oracle} (hg : Grants o)
    {m : Mem} {vs : List Value} (k : Nat) (h : ClonePre rb roff pb off v l m vs) :
    ∃ n w, (program.run o n (cloneFn.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := clone_program_oracle rb roff pb off v l o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hg x)

theorem vecNew_program (rb roff : Nat) (q : Value) : Triple program VecFn (VecNewPre rb roff q) (VecNewPost rb roff q) :=
  vecNew_correct program rb roff q


end TbcHeap.Lowered.VecClone
