import TbcHeap.Flow
import TbcHeap.VecInt
import TbcDs.OptionRest

/-!
# The rest of the lowered `ds::Option<int>`

The members of `ds::Option<int>` (lib/base/ds/values/values.cppm) that `OptionInt.lean` and `VecInt.lean`
leave, as `TbcHeap/Lowered/DsInt.lean` holds their lowering, each a `Triple` against `TbcDs`'s model
(`TbcDs/OptionRest.lean` for the operations `Option.lean` does not have), composed through `call_rule`
from its callees' triples, and the same over `program` (`*_program`):

- `none_correct`: `Option(None)` leaves an empty `Option` and writes only its 8 bytes, as `Option()`.
- `value_correct`: `Option<int>(int&&)` leaves the `Option` `Opt.ofValue y` models, holding `y`, and
  writes only its 8 bytes.
- `hasValue_correct`, `bool_correct` (`flag_core`, one body): `full_`, as `Opt.hasValue`; they only load.
- `getMut_correct`: as `get`, and `this`'s tag may still write; it only loads; it traps exactly when
  `Opt.get` does.
- `deref_correct`, `arrow_correct` (`deref_core`): `operator*` and `operator->` call `get`, and keep
  its triple (`fwd_core`, the frame of `live 1; t = g(this); return t;`, which `BoxRest.lean` reuses).
- `valueOr_correct`: what `Opt.valueOr` gives, the value or the fallback; it only loads.
- `take_correct`: `Opt.take` gives `this`'s model, empty, and the value or none, which the result
  holds; it calls `Option()` or `Option<int>(int&&)`, `tbc::raw` and `std::destroy_at`, and changes
  only the two objects' 8 bytes.

None of them throws, and only `getMut` and `deref`/`arrow` trap, where `Opt.get` does.

Not covered, by the preconditions: an argument of `Option(int&&)` in the `Option`'s own block
(`Disjoint`, as `construct_at`'s and `emplace`'s); `take`'s `this` or result that is not the root of
its block, or the two in one block: the proof keeps objects apart by block and follows a tag's
permissions across a call only for the root, as `PopPre` and `BoxAt` do.
-/

namespace TbcHeap.Lowered.OptionRest

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Flow
open TbcHeap.Lowered.BoxInt (Fits)
open TbcHeap.OptionInt (OptAt GetPre GetPost)
open TbcHeap.Lowered.OptionInt (OptMut Disjoint i32_width bool_width ResetPre)
open TbcHeap.Lowered.VecInt (OptCtorPre OptCtorPost emptyOpt)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `Option(None)` -/

theorem none_correct (P : Program) (r : Value) : Triple P OptionFn_2 (OptCtorPre r) (OptCtorPost r) := by
  intro orc m vs k ⟨fresh, hvs, w, fits⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := w.canRead.ptr
  have hlt : b < m.next := fresh.lt_of_canRead w.canRead
  have acc : OptionFn_2.accepts [.ptr b off t] = true := by simp [Func.accepts, OptionFn_2, MemTy.admits]
  let N := m.next
  let L := List.range' N 3
  let mE := (m.allocLocals OptionFn_2.locals [.ptr b off t]).1
  have nE : mE.next = N + 3 := enter_next
  have v0 : Val mE (F OptionFn_2 L 0 0) 0 (N + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have I0 : Inv [(.ptr b off t, 8)] (fun _ => False) m mE L := Inv.enter fresh
  -- `live 1`, the `None` temporary; `live 2`, the pointer to it.
  obtain ⟨m1, st1, -, -, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := OptionFn_2) I0 (b := 0) (i := 0) (x := 1)
    (b0 := N + 1) (n := 1) rfl (by simp [L]) rfl
  obtain ⟨m2, st2, sl2, I2, n2, e2, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := OptionFn_2) I1 (b := 0) (i := 1) (x := 2)
    (b0 := N + 2) (ty := .ptr) rfl (by simp [L]) rfl
  let L2 := (L.set 1 mE.next).set 2 m1.next
  obtain ⟨m3, hw3, v3, o3, n3, f3, a3⟩ := sl2.store (v := .ptr mE.next 0 0) rfl
  have st3 : P.step orc (St m2 k (F OptionFn_2 L2 0 2)) = St m3 k (F OptionFn_2 L2 0 3) :=
    step_stmt rfl (by simp) (exec_assign (by simp [Mem.rvalue, Mem.operand, L2, L]; rfl) hw3)
  have I3 : Inv [(.ptr b off t, 8)] (fun _ => False) m m3 L2 :=
    I2.local_ (fun c lt => o3 c (by have := I1.next; omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
  -- The stores into `this`, through its tag.
  have e3 : m3.blocks b = m.blocks b := by
    rw [o3 _ (by have := I1.next; omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega), enter_low hlt]
  have eN : m3.blocks N = mE.blocks N := by
    rw [o3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)]
  have v03 : Val m3 (F OptionFn_2 L2 0 3) 0 (N + 0) .ptr (.ptr b off t) := vmv v0 (by simp [L2, L]) eN
  have w3 : m3.CanWrite (.ptr b off t) := canWrite_of_block_eq e3 w
  have fits3 : off + 8 ≤ (m3.blocks b).size := by rw [e3]; exact fits b off t rfl
  have off0 : m3.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := m3) (t := t) 0 w3.alive (by omega)
  obtain ⟨m4, hs4, w4, -, sz4, n4, o4⟩ := store_canWrite w3 (ty := .int ⟨8, true⟩) (v := .int 0) (by simp [MemTy.width]; omega)
    (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have st4 : P.step orc (St m3 k (F OptionFn_2 L2 0 3)) = St m4 k (F OptionFn_2 L2 0 4) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v03.loc v03.own v03.read off0 hs4))
  have I4 : Inv [(.ptr b off t, 8)] (fun _ => False) m m4 L2 := I3.store hs4 (List.mem_singleton_self _)
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have v04 : Val m4 (F OptionFn_2 L2 0 4) 0 (N + 0) .ptr (.ptr b off t) := vmv v03 rfl (o4 _ (by omega))
  have off4 : m4.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 w4.alive (by rw [sz4]; omega)
  obtain ⟨m5, hs5, w5, rf5, -, n5, -⟩ := store_canWrite (w4.move (off + 4)) (ty := bool) (v := .int 0)
    (by rw [bool_width, sz4]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have st5 : P.step orc (St m4 k (F OptionFn_2 L2 0 4)) = St m5 k (F OptionFn_2 L2 0 5) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v04.loc v04.own v04.read off4 hs5))
  have I5 : Inv [(.ptr b off t, 8)] (fun _ => False) m m5 L2 := I4.store hs5 (List.mem_singleton_self _)
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [bool_width]; omega⟩) ⟨_, _, _, rfl⟩
  have st6 : P.step orc (St m5 k (F OptionFn_2 L2 0 5)) =
      { mem := m5.release (F OptionFn_2 L2 0 5), made := k, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : P.run orc 6 (OptionFn_2.call m [.ptr b off t] k) =
      { mem := m5.release (F OptionFn_2 L2 0 5), made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc]
    show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc (P.step orc (St mE k (F OptionFn_2 L 0 0))))))) = _
    rw [st1, st2, st3, st4, st5, st6]
  refine ⟨6, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kp, fr6, dd6, nx6⟩ := I5.release (fr := F OptionFn_2 L2 0 5) rfl
  have rel : (m5.release (F OptionFn_2 L2 0 5)).blocks b = m5.blocks b := release_low I5.above hlt
  have hw := canWrite_of_block_eq rel (w5.move off)
  refine ⟨OptMut.empty ⟨rfl, rfl⟩ hw ?_, ⟨kp.single, hw, fr6, nx6, dd6⟩⟩
  rw [Value.shift, read_of_block_eq rel]; exact rf5

/-! ## `Option<int>(int&&)` -/

/-- What `Option(value)` needs: a fresh memory; `this`, through a tag that may write its 8 bytes; and
the argument designating `y`, an `int`, in another block than `this`'s, as `construct_at`'s
precondition keeps them apart by block. -/
def ValuePre (p q : Value) (y : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, q] ∧ m.CanWrite p ∧ Fits m p 8 ∧ m.read q i32 = some (.int y) ∧ i32.admits (.int y) = true ∧
    m.CanRead q ∧ Disjoint p q

/-- It leaves an `Option` modeled by what `Opt.ofValue y` gives, holding `y`, and writes only its 8 bytes;
it neither traps nor throws. -/
def ValuePost (p : Value) (y : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ o, TbcDs.Opt.ofValue y = .ok o ∧ OptMut m' p o (some y) ∧ Writes m m' p 8
  | _, _ => False

theorem value_correct (P : Program) (p q : Value) (y : Int) : Triple P OptionFn_3 (ValuePre p q y) (ValuePost p y) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, rq, aq, cq, dj⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := w.canRead.ptr
  obtain ⟨qb, qoff, qt, rfl⟩ := cq.ptr
  have hlt : b < m.next := fresh.lt_of_canRead w.canRead
  have qlt : qb < m.next := fresh.lt_of_canRead cq
  have ne : b ≠ qb := dj _ _ _ _ _ _ rfl rfl
  have acc : OptionFn_3.accepts [.ptr b off t, .ptr qb qoff qt] = true := by
    simp [Func.accepts, OptionFn_3, MemTy.admits]
  let N := m.next
  let L := List.range' N 2
  let mE := (m.allocLocals OptionFn_3.locals [.ptr b off t, .ptr qb qoff qt]).1
  have v0 : Val mE (F OptionFn_3 L 0 0) 0 (N + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have v1 : Val mE (F OptionFn_3 L 0 0) 1 (N + 1) .ptr (.ptr qb qoff qt) := enter_param rfl rfl
  have I0 : Inv [(.ptr b off t, 8)] (fun _ => False) m mE L := Inv.enter fresh
  -- `*q`, loaded through its tag, which changes only its block's permissions.
  have rqE : mE.read (.ptr qb (qoff + 0) qt) i32 = some (.int y) := by rw [Nat.add_zero, read_of_block_eq (enter_low qlt)]; exact rq
  have cqE : mE.CanRead (.ptr qb qoff qt) := canRead_of_block_eq (enter_low qlt) cq
  obtain ⟨m1, l1, r1, n1, c1, o1⟩ := load_of_read rqE (cqE.move (qoff + 0))
  have hoffq : mE.offset (.ptr qb qoff qt) ((0 : Nat) : Int) 1 = .ok (.ptr qb (qoff + 0) qt) :=
    offset_in 0 (Mem.read_bounds rqE).1 (by have := (Mem.read_bounds rqE).2; omega)
  have op1 : mE.rvalue (F OptionFn_3 L 0 0) (.use (.copy (.«at» 1 0 i32))) = .ok (m1, .int y) :=
    operand_at v1.loc v1.own v1.read hoffq l1
  have I1 : Inv [(.ptr b off t, 8)] (fun _ => False) m m1 L := I0.load l1
  have e1 : m1.blocks b = m.blocks b := by rw [o1 _ _ _ rfl _ ne, enter_low hlt]
  have v01 : Val m1 (F OptionFn_3 L 0 0) 0 (N + 0) .ptr (.ptr b off t) := vmv v0 rfl (o1 _ _ _ rfl _ (by omega))
  have w1 : m1.CanWrite (.ptr b off t) := canWrite_of_block_eq e1 w
  have off0 : m1.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := m1) (t := t) 0 w1.alive (by rw [e1]; have := fits b off t rfl; omega)
  obtain ⟨m2, hs2, w2, rv2, sz2, n2, o2⟩ := store_canWrite w1 (ty := i32) (v := .int y)
    (by rw [i32_width, e1]; have := fits b off t rfl; omega) aq
  have st1 : P.step orc (St mE k (F OptionFn_3 L 0 0)) = St m2 k (F OptionFn_3 L 0 1) :=
    step_stmt rfl (by simp) (exec_assign op1 (write_at v01.loc v01.own v01.read off0 hs2))
  have I2 : Inv [(.ptr b off t, 8)] (fun _ => False) m m2 L := I1.store hs2 (List.mem_singleton_self _)
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have v02 : Val m2 (F OptionFn_3 L 0 1) 0 (N + 0) .ptr (.ptr b off t) := vmv v01 rfl (o2 _ (by omega))
  have off4 : m2.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 w2.alive (by rw [sz2, e1]; have := fits b off t rfl; omega)
  obtain ⟨m3, hs3, w3, rf3, -, n3, -⟩ := store_canWrite (w2.move (off + 4)) (ty := bool) (v := .int 1)
    (by rw [bool_width, sz2, e1]; have := fits b off t rfl; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have st2 : P.step orc (St m2 k (F OptionFn_3 L 0 1)) = St m3 k (F OptionFn_3 L 0 2) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v02.loc v02.own v02.read off4 hs3))
  have I3 : Inv [(.ptr b off t, 8)] (fun _ => False) m m3 L := I2.store hs3 (List.mem_singleton_self _)
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [bool_width]; omega⟩) ⟨_, _, _, rfl⟩
  have rv3 : m3.read (.ptr b off t) i32 = some (.int y) := by
    rw [read_store_disjoint hs3 (fun _ _ _ _ _ e e' => by cases e; cases e'; exact Or.inl (by rw [i32_width]; omega))]
    exact rv2
  have st3 : P.step orc (St m3 k (F OptionFn_3 L 0 2)) =
      { mem := m3.release (F OptionFn_3 L 0 2), made := k, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : P.run orc 3 (OptionFn_3.call m [.ptr b off t, .ptr qb qoff qt] k) =
      { mem := m3.release (F OptionFn_3 L 0 2), made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_three]
    exact (congrArg (P.step orc) ((congrArg (P.step orc) st1).trans st2)).trans st3
  refine ⟨3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kp, fr4, dd4, nx4⟩ := I3.release (fr := F OptionFn_3 L 0 2) rfl
  have rel : (m3.release (F OptionFn_3 L 0 2)).blocks b = m3.blocks b := release_low I3.above hlt
  have hw := canWrite_of_block_eq rel (w3.move off)
  refine ⟨_, rfl, ⟨⟨⟨rfl, rfl⟩, hw.canRead, ?_, fun y' hy => ?_⟩, hw⟩, ⟨kp.single, hw, fr4, nx4, dd4⟩⟩
  · rw [Value.shift, read_of_block_eq rel]; exact rf3
  · cases hy; rw [read_of_block_eq rel]; exact rv3


/-! ## `hasValue()` and `operator bool()` -/

/-- It returns `full_`, as `Opt.hasValue` gives it (`hasValue_rep`), and only loads; it neither traps nor
throws. -/
def FlagPost (o : TbcDs.Opt Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => v = some (.int (if o.hasValue then 1 else 0)) ∧ Loads m m'
  | _, _ => False

/-- `hasValue` and `operator bool`, which lower to one body: `return full_;`. -/
theorem flag_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = hasValueFn.blocks) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P f (GetPre p o x) (FlagPost o) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.can
  have acc : f.accepts [.ptr b off t] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let L := List.range' m.next f.locals.length
  let mE := (m.allocLocals f.locals [.ptr b off t]).1
  have v0 : Val mE (F f L 0 0) 0 (m.next + 0) .ptr (.ptr b off t) := enter_param (i := 0) (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE L := Inv.enter fresh
  have rf : mE.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
    rw [read_of_block_eq (enter_low hlt)]; exact h.full
  obtain ⟨m1, l1, -, -, -, -⟩ := load_of_read rf (canRead_of_block_eq (enter_low hlt) (h.can.move (off + 4)))
  have hoff : mE.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 (Mem.read_bounds rf).1 (by have := (Mem.read_bounds rf).2; omega)
  have st : P.step orc (St mE k (F f L 0 0)) =
      { mem := m1.release (F f L 0 0), made := k, stack := [], status := .ret (some (.int (if o.full then 1 else 0))) } :=
    step_ret' (by simp [hb, hasValueFn]) (operand_at v0.loc v0.own v0.read hoff l1)
  have hrun : P.run orc 1 (f.call m [.ptr b off t] k) =
      { mem := m1.release (F f L 0 0), made := k, stack := [], status := .ret (some (.int (if o.full then 1 else 0))) } := by
    rw [enter_call k acc, run_one]; exact st
  refine ⟨1, .ret (some (.int (if o.full then 1 else 0))), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kp, fr1, dd1, nx1⟩ := (I0.load l1).release (fr := F f L 0 0) rfl
  exact ⟨rfl, Loads.of_all kp.all fr1 nx1 dd1⟩

theorem hasValue_correct (P : Program) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P hasValueFn (GetPre p o x) (FlagPost o) :=
  flag_core P hasValueFn rfl rfl rfl p o x

theorem bool_correct (P : Program) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P operator_boolFn (GetPre p o x) (FlagPost o) :=
  flag_core P operator_boolFn rfl rfl rfl p o x


/-! ## `getMut()` -/

/-- On a return, `Opt.get` gives `y`, and the result is `this`, through which a load of `int` reads `y`
and whose tag may still write; on a trap, `Opt.get` traps. Either way the call only loads. It never
throws. -/
def GetMutPost (p : Value) (o : TbcDs.Opt Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => ∃ y, o.get = .ok y ∧ v = some p ∧ m'.read p i32 = some (.int y) ∧ m'.CanWrite p ∧ Loads m m'
  | .trap, m' => o.get = .trap ∧ KeepsAll m.next m m'
  | .unwind _, _ => False

theorem getMut_correct (P : Program) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P getMutFn (ResetPre p o x) (GetMutPost p o) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.opt.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.opt.can
  have acc : getMutFn.accepts [.ptr b off t] = true := by simp [Func.accepts, getMutFn, MemTy.admits]
  let N := m.next
  let L := List.range' N 2
  let mE := (m.allocLocals getMutFn.locals [.ptr b off t]).1
  have v0 : Val mE (F getMutFn L 0 0) 0 (N + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE L := Inv.enter fresh
  -- The branch loads `full_` through `this`'s tag, which may still write.
  have rf : mE.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
    rw [read_of_block_eq (enter_low hlt)]; exact h.opt.full
  obtain ⟨m1, l1, w1, r1, n1, o1⟩ := load_canWrite (canWrite_of_block_eq (enter_low hlt) h.write) rf
  have nx1 : m1.next = N + 2 := by rw [n1]; exact enter_next
  have hoff : mE.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 (Mem.read_bounds rf).1 (by have := (Mem.read_bounds rf).2; omega)
  have st1 : P.step orc (St mE k (F getMutFn L 0 0)) =
      St m1 k (F getMutFn L (if (if o.full then (1 : Int) else 0) = 0 then 1 else 2) 0) :=
    step_branch' rfl (int_of_operand (operand_at v0.loc v0.own v0.read hoff l1))
  have I1 : Inv [] (fun _ => False) m m1 L := I0.load l1
  have e1 : ∀ c, c ≠ b → m1.blocks c = mE.blocks c := o1
  have hrep := TbcDs.Opt.get_rep h.opt.rep
  cases hf : o.full with
  | false =>
    have hget : o.get = .trap := by
      apply hrep.2
      have e := h.opt.rep.1
      rw [hf] at e
      cases x with
      | none => rfl
      | some _ => cases e
    have hrun : P.run orc 2 (getMutFn.call m [.ptr b off t] k) = { St m1 k (F getMutFn L 1 0) with status := .trap } := by
      rw [enter_call k acc, run_two]
      show P.step orc (P.step orc (St mE k (F getMutFn L 0 0))) = _
      rw [st1, hf]
      exact step_trap' rfl
    refine ⟨2, .trap, by rw [hrun]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨hget, I1.keeps.all⟩
  | true =>
    obtain ⟨y, rfl⟩ : ∃ y, x = some y := by
      have := h.opt.rep.1; rw [hf] at this; cases x with
      | none => cases this
      | some y => exact ⟨y, rfl⟩
    have hget : o.get = .ok y := hrep.1 y rfl
    -- `live 1`, `&value_` into it, returned.
    obtain ⟨m2, st2, sl2, I2, n2, e2, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := getMutFn) I1 (b := 2) (i := 0)
      (x := 1) (b0 := N + 1) (ty := .ptr) rfl (by simp [L]) rfl
    have eb : m2.blocks b = m1.blocks b := e2 _ (by omega) (by have := I1.next; omega)
    have v02 : Val m2 (F getMutFn (L.set 1 m1.next) 2 1) 0 (N + 0) .ptr (.ptr b off t) :=
      vmv v0 (by simp [L]) ((e2 _ (by omega) (by omega)).trans (e1 _ (by omega)))
    have w2 : m2.CanWrite (.ptr b off t) := canWrite_of_block_eq eb w1
    have rf2 : m2.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
      rw [read_of_block_eq eb, r1]; exact rf
    have offL : m2.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
      simpa using offset_in (m := m2) (t := t) 0 w2.alive (by have := (Mem.read_bounds rf2).2; omega)
    obtain ⟨m3, hw3, v3, o3, n3, f3, a3⟩ := sl2.store (v := .ptr b off t) rfl
    have st3 : P.step orc (St m2 k (F getMutFn (L.set 1 m1.next) 2 1)) = St m3 k (F getMutFn (L.set 1 m1.next) 2 2) :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset v02.loc v02.own v02.read offL) hw3)
    have I3 : Inv [] (fun _ => False) m m3 (L.set 1 m1.next) :=
      I2.local_ (fun c lt => o3 c (by have := I1.next; omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
    have st4 : P.step orc (St m3 k (F getMutFn (L.set 1 m1.next) 2 2)) =
        { mem := m3.release (F getMutFn (L.set 1 m1.next) 2 2), made := k, stack := [], status := .ret (some (.ptr b off t)) } :=
      step_ret' rfl v3.next.operand
    have hrun : P.run orc 4 (getMutFn.call m [.ptr b off t] k) =
        { mem := m3.release (F getMutFn (L.set 1 m1.next) 2 2), made := k, stack := [], status := .ret (some (.ptr b off t)) } := by
      rw [enter_call k acc]
      show P.step orc (P.step orc (P.step orc (P.step orc (St mE k (F getMutFn L 0 0))))) = _
      rw [st1, hf]
      exact (congrArg (P.step orc) ((congrArg (P.step orc) st2).trans st3)).trans st4
    refine ⟨4, .ret (some (.ptr b off t)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    obtain ⟨kp, fr4, dd4, nx4⟩ := I3.release (fr := F getMutFn (L.set 1 m1.next) 2 2) rfl
    have rel : (m3.release (F getMutFn (L.set 1 m1.next) 2 2)).blocks b = m1.blocks b := by
      rw [release_low I3.above hlt, o3 _ (by have := I1.next; omega), eb]
    refine ⟨y, hget, rfl, ?_, canWrite_of_block_eq rel w1, Loads.of_all kp.all fr4 nx4 dd4⟩
    rw [(kp.all .null 0).read b off t i32 hlt (fun _ _ _ e => by cases e)]
    exact h.opt.value y h.opt.rep.2


/-! ## `operator*` and `operator->`: a call of `get` -/

/-- What a call from `m` that only read, then a frame around it that returned, leave: the call's
`ReadOnly`, from the memory `m1` it started in, read from `m`. -/
theorem readOnly_lift {m m1 m' mF : Mem} {p : Value} (h : ReadOnly m1 m' p) (fresh : m.Fresh) (le : m.next ≤ m1.next)
    (low : ∀ c, c < m.next → m1.blocks c = m.blocks c) (top : ∀ c, c < m.next → mF.blocks c = m'.blocks c)
    (freshF : mF.Fresh) : ReadOnly m mF p := by
  refine ⟨fun b off t ty lt => ?_, fun q hq => ?_, fun b off t e b' lt ne => ?_, freshF⟩
  · rw [read_of_block_eq (top b lt), h.read b off t ty (by omega), read_of_block_eq (low b lt)]
  · obtain ⟨b, off, t, rfl⟩ := hq.ptr
    have lt := fresh.lt_of_canRead hq
    exact canRead_of_block_eq (top b lt) (h.can _ (canRead_of_block_eq (low b lt) hq))
  · rw [top b' lt, h.other b off t e b' (by omega) ne, low b' lt]

/-- What the frame of `live 1; t = g(this); return t;` leaves from `m`, the callee's postcondition
`post` given from the memory `m1` it was called in to the memory `m'` it ended with: below `m.next`,
`m1` is `m` and the end is `m'`; the end is fresh, its next block `m'`'s; on a return, nothing from
`m.next` on is alive. -/
def FwdPost (post : Mem → List Value → Outcome → Mem → Prop) (m : Mem) (vs : List Value) : Outcome → Mem → Prop
  | r, mF => ∃ m1 m', m.next ≤ m1.next ∧ (∀ c, c < m.next → m1.blocks c = m.blocks c) ∧ post m1 vs r m' ∧
      (∀ c, c < m.next → mF.blocks c = m'.blocks c) ∧ mF.Fresh ∧ mF.next = m'.next ∧
      ((∃ v, r = .ret v) → mF.DeadFrom m.next)

/-- What a call keeps of a block of the frame it was called from: dead, it stays dead; reached only
through its root, it stays so, of its size. -/
def KeepsFrame (m1 m' : Mem) (c : Nat) : Prop :=
  ((m1.blocks c).alive = false → (m'.blocks c).alive = false) ∧ (m1.Own c → m'.Own c ∧ (m'.blocks c).size = (m1.blocks c).size)

theorem KeepsFrame.of_eq {m1 m' : Mem} {c : Nat} (e : m'.blocks c = m1.blocks c) : KeepsFrame m1 m' c :=
  ⟨fun d => by rw [e]; exact d, fun o => ⟨Mem.Own.of_block_eq e o, by rw [e]⟩⟩

theorem KeepsFrame.of_loads {m1 m' : Mem} {c : Nat} (h : Loads m1 m') (lt : c < m1.next) : KeepsFrame m1 m' c :=
  ⟨h.dead c lt, fun o => ⟨h.own c lt o, (h.root c _ lt o.root).2.1⟩⟩

/-- The body `live 1; t = g(this); return t;`, of `operator*` and `operator->` of `Option` and `Box` and
of `Box`'s `operator bool`, from a triple of `g` whose precondition a memory with the same blocks below
keeps, that does not throw, returns a value of `t`'s type, and keeps the blocks of the frame it was
called from. -/
theorem fwd_core (P : Program) (f g : Func) (ty : MemTy) (hl : f.locals = [.val .ptr, .val ty]) (hp : f.params = 1)
    (hb : f.blocks = [{ stmts := [.live 1, .call (some (.var 1)) g.name [.copy (.var 0)]], term := .ret (some (.copy (.var 1))), unwind := none }])
    (found : P.find g.name = some g) (p : Value) (pre : Mem → List Value → Prop)
    (post : Mem → List Value → Outcome → Mem → Prop) (spec : Triple P g pre post)
    (hfr : ∀ m vs, pre m vs → m.Fresh ∧ vs = [p] ∧ MemTy.ptr.admits p = true)
    (hpre : ∀ m m1 : Mem, pre m [p] → m1.Fresh → (∀ c, c < m.next → m1.blocks c = m.blocks c) → pre m1 [p])
    (hpost : ∀ m m1 r m', pre m [p] → m.next ≤ m1.next → post m1 [p] r m' →
      (∀ e, r ≠ .unwind e) ∧ m'.Fresh ∧
        (∀ v, r = .ret v → ∃ w, v = some w ∧ ty.admits w = true ∧ m'.DeadFrom m1.next) ∧
        ∀ c, m.next ≤ c → c < m1.next → KeepsFrame m1 m' c) :
    Triple P f pre (FwdPost post) := by
  intro orc m vs k hpm
  obtain ⟨fresh, rfl, ap⟩ := hfr m vs hpm
  have acc : f.accepts [p] = true := by
    simp [Func.accepts, hl, hp]; cases p <;> simp_all [MemTy.admits]
  let N := m.next
  let L := List.range' N f.locals.length
  let mE := (m.allocLocals f.locals [p]).1
  have nE : mE.next = N + 2 := by rw [enter_next, hl]; rfl
  have v0 : Val mE (F f L 0 0) 0 (N + 0) .ptr p := enter_param (i := 0) (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE L := Inv.enter fresh
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := f) I0 (b := 0) (i := 0)
    (x := 1) (b0 := N + 1) (ty := ty) (by simp [hb]) (by simp [L, hl]) (by simp [hl])
  let L1 := L.set 1 mE.next
  have low1 : ∀ c, c < m.next → m1.blocks c = m.blocks c := fun c lt =>
    (e1 c (by omega) (by omega)).trans (enter_low lt)
  have v01 : Val m1 (F f L1 0 1) 0 (N + 0) .ptr p := vmv v0 (by simp [L1, L, hl]) (e1 _ (by omega) (by omega))
  have hrun0 : P.run orc 1 (f.call m [p] k) = St m1 k (F f L1 0 1) := by
    rw [enter_call k acc, run_one]; exact st1
  have hs1 : (F f L1 0 1).stmt? = some (.call (some (.var 1)) g.name [.copy (.var 0)]) := by simp [hb]
  obtain ⟨n, r, m', hq, ha⟩ := call_rule (o := orc) (s := St m1 k (F f L1 0 1)) spec rfl rfl hs1
    (operands_cons v01.operand operands_nil) found (hpre m m1 hpm I1.fresh low1)
  obtain ⟨hnu, hfr', hret, hmid⟩ := hpost m m1 r m' hpm I1.next hq
  have hrun1 : P.run orc (1 + n) (f.call m [p] k) = P.run orc n (St m1 k (F f L1 0 1)) := by rw [run_add, hrun0]
  cases r with
  | unwind e => exact absurd rfl (hnu e)
  | trap =>
    refine ⟨1 + n, .trap, by rw [hrun1]; exact ⟨ha.2.1, ha.2.2⟩, ?_⟩
    rw [hrun1, ha.1]
    exact ⟨m1, m', I1.next, low1, hq, fun _ _ => rfl, hfr', rfl, fun ⟨_, e⟩ => by cases e⟩
  | ret v =>
    obtain ⟨w, rfl, aw, dd'⟩ := hret v rfl
    obtain ⟨k', e⟩ := ha.ret_ex
    have kf := (hmid mE.next (by omega) (by omega)).2 sl1.own
    have sl1' : Slot m' (F f L1 0 1) 1 mE.next ty := ⟨sl1.loc, kf.1, by rw [kf.2]; exact sl1.size⟩
    obtain ⟨m2, hw2, v12, o2, n2, f2, -⟩ := sl1'.store aw
    have st2 : P.step orc { mem := m', made := k', stack := [F f L1 0 1], status := .ret (some w) } =
        St m2 k' (F f L1 0 2) := step_resume_some hs1 hw2
    have st3 : P.step orc (St m2 k' (F f L1 0 2)) =
        { mem := m2.release (F f L1 0 2), made := k', stack := [], status := .ret (some w) } :=
      step_ret' (by simp [hb]) v12.next.operand
    have hrun : P.run orc (1 + n + 2) (f.call m [p] k) =
        { mem := m2.release (F f L1 0 2), made := k', stack := [], status := .ret (some w) } := by
      rw [run_add _ _ (1 + n), hrun1, e, run_two, st2, st3]
    refine ⟨1 + n + 2, .ret (some w), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    have above : ∀ c ∈ (F f L1 0 2).locals, m.next ≤ c := I1.above
    have inL : mE.next ∈ L1 := by simp [L1, L, hl]
    refine ⟨m1, m', I1.next, low1, hq, fun c lt => by rw [release_low above lt, o2 c (by omega)],
      (f2 hfr').release _, by rw [Mem.release_next, n2], fun _ c le => ?_⟩
    by_cases hc : c ∈ L1
    · exact Mem.release_local _ (F f L1 0 2) hc
    rw [Mem.release_other _ (F f L1 0 2) hc, o2 c (fun e => hc (e ▸ inL))]
    by_cases lt : c < m1.next
    · cases al : (m1.blocks c).alive with
      | false => exact (hmid c le lt).1 al
      | true => exact absurd (I1.conf c le al) hc
    · exact dd' c (by omega)

/-- `operator*` and `operator->` of `Option<int>`, one body: `return get();` (`&get()`), as `get`'s
triple says. -/
theorem deref_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr, .val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = operator_Fn.blocks) (found : P.find getFn.name = some getFn) (p : Value) (o : TbcDs.Opt Int)
    (x : Option Int) : Triple P f (GetPre p o x) (GetPost p o) := by
  refine tmono (fwd_core P f getFn .ptr hl hp (by rw [hb]; rfl) found p (GetPre p o x) (GetPost p o)
    (TbcHeap.Lowered.OptionInt.get_correct P p o x) (fun m vs h => ⟨h.1, h.2.1, ?_⟩) ?_ ?_) ?_
  · obtain ⟨b, off, t, rfl⟩ := h.2.2.can.ptr; rfl
  · intro m m1 h fresh1 low
    obtain ⟨b, off, t, rfl⟩ := h.2.2.can.ptr
    exact ⟨fresh1, rfl, h.2.2.of_block_eq fun b' off' t' e => by cases e; exact low b (h.1.lt_of_canRead h.2.2.can)⟩
  · intro m m1 r m' h le hq
    obtain ⟨b, off, t, rfl⟩ := h.2.2.can.ptr
    have blt := h.1.lt_of_canRead h.2.2.can
    cases r with
    | ret v =>
      obtain ⟨y, -, rfl, -, -, ro, dd⟩ := hq
      exact ⟨fun _ e => (by cases e), ro.fresh, fun _ e => (by cases e; exact ⟨_, rfl, rfl, dd⟩),
        fun c le' lt => KeepsFrame.of_eq (ro.other b off t rfl c lt (by omega))⟩
    | trap => exact ⟨fun _ e => (by cases e), hq.2.fresh, fun _ e => (by cases e),
        fun c le' lt => KeepsFrame.of_eq (hq.2.other b off t rfl c lt (by omega))⟩
    | unwind e => exact hq.elim
  · intro m vs r mF h ⟨m1, m', le, low, hq, top, freshF, _, dd⟩
    obtain ⟨fresh, rfl, hp'⟩ := h
    obtain ⟨b, off, t, rfl⟩ := hp'.can.ptr
    have blt := fresh.lt_of_canRead hp'.can
    cases r with
    | ret v =>
      obtain ⟨y, hg, rfl, cr, rd, ro, -⟩ := hq
      exact ⟨y, hg, rfl, canRead_of_block_eq (top b blt) cr, by rw [read_of_block_eq (top b blt)]; exact rd,
        readOnly_lift ro fresh le low top freshF, dd ⟨_, rfl⟩⟩
    | trap => exact ⟨hq.1, readOnly_lift hq.2 fresh le low top freshF⟩
    | unwind e => exact hq.elim

theorem deref_correct (P : Program) (found : P.find getFn.name = some getFn) (p : Value) (o : TbcDs.Opt Int)
    (x : Option Int) : Triple P operator_Fn (GetPre p o x) (GetPost p o) :=
  deref_core P operator_Fn rfl rfl rfl found p o x

theorem arrow_correct (P : Program) (found : P.find getFn.name = some getFn) (p : Value) (o : TbcDs.Opt Int)
    (x : Option Int) : Triple P operator_Fn_2 (GetPre p o x) (GetPost p o) :=
  deref_core P operator_Fn_2 rfl rfl rfl found p o x


/-! ## `valueOr(fallback)` -/

/-- What `valueOr` needs: a fresh memory; `this` designating a `ds::Option<int>` whose model is `o`,
holding `x`; and the fallback, an `int`. -/
def ValueOrPre (p : Value) (o : TbcDs.Opt Int) (x : Option Int) (z : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, .int z] ∧ OptAt m p o x ∧ i32.admits (.int z) = true

/-- It returns what `Opt.valueOr` gives (`valueOr_rep`: the value, or the fallback), and only loads; it
neither traps nor throws. -/
def ValueOrPost (o : TbcDs.Opt Int) (z : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => ∃ r, o.valueOr z = .ok r ∧ v = some (.int r) ∧ Loads m m'
  | _, _ => False

theorem valueOr_correct (P : Program) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) (z : Int) :
    Triple P valueOrFn (ValueOrPre p o x z) (ValueOrPost o z) := by
  intro orc m vs k ⟨fresh, hvs, h, hz⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.can
  have acc : valueOrFn.accepts [.ptr b off t, .int z] = true := by
    simp only [Func.accepts, valueOrFn]; simp [hz]; rfl
  let N := m.next
  let L := List.range' N 2
  let mE := (m.allocLocals valueOrFn.locals [.ptr b off t, .int z]).1
  have v0 : Val mE (F valueOrFn L 0 0) 0 (N + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have v1 : Val mE (F valueOrFn L 0 0) 1 (N + 1) i32 (.int z) := enter_param rfl rfl hz
  have I0 : Inv [] (fun _ => False) m mE L := Inv.enter fresh
  have rf : mE.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
    rw [read_of_block_eq (enter_low hlt)]; exact h.full
  have cE : mE.CanRead (.ptr b off t) := canRead_of_block_eq (enter_low hlt) h.can
  obtain ⟨m1, l1, r1, -, c1, o1⟩ := load_of_read rf (cE.move (off + 4))
  have hoff : mE.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 (Mem.read_bounds rf).1 (by have := (Mem.read_bounds rf).2; omega)
  have st1 : P.step orc (St mE k (F valueOrFn L 0 0)) =
      St m1 k (F valueOrFn L (if (if o.full then (1 : Int) else 0) = 0 then 2 else 1) 0) :=
    step_branch' rfl (int_of_operand (operand_at v0.loc v0.own v0.read hoff l1))
  have I1 : Inv [] (fun _ => False) m m1 L := I0.load l1
  have hvo := TbcDs.Opt.valueOr_rep h.rep z
  cases hf : o.full with
  | false =>
    have v11 : Val m1 (F valueOrFn L 2 0) 1 (N + 1) i32 (.int z) := vmv v1 rfl (o1 _ _ _ rfl _ (by omega))
    have st2 : P.step orc (St m1 k (F valueOrFn L 2 0)) =
        { mem := m1.release (F valueOrFn L 2 0), made := k, stack := [], status := .ret (some (.int z)) } :=
      step_ret' rfl v11.operand
    have hrun : P.run orc 2 (valueOrFn.call m [.ptr b off t, .int z] k) =
        { mem := m1.release (F valueOrFn L 2 0), made := k, stack := [], status := .ret (some (.int z)) } := by
      rw [enter_call k acc, run_two]
      show P.step orc (P.step orc (St mE k (F valueOrFn L 0 0))) = _
      rw [st1, hf]; exact st2
    refine ⟨2, .ret (some (.int z)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    obtain ⟨kp, fr2, dd2, nx2⟩ := I1.release (fr := F valueOrFn L 2 0) rfl
    refine ⟨z, ?_, rfl, Loads.of_all kp.all fr2 nx2 dd2⟩
    rw [hvo]
    have e := h.rep.1
    rw [hf] at e
    cases x with
    | none => rfl
    | some _ => cases e
  | true =>
    obtain ⟨y, rfl⟩ : ∃ y, x = some y := by
      have := h.rep.1; rw [hf] at this; cases x with
      | none => cases this
      | some y => exact ⟨y, rfl⟩
    have v01 : Val m1 (F valueOrFn L 1 0) 0 (N + 0) .ptr (.ptr b off t) := vmv v0 rfl (o1 _ _ _ rfl _ (by omega))
    have rv : m1.read (.ptr b (off + 0) t) i32 = some (.int y) := by
      rw [r1, Nat.add_zero, read_of_block_eq (enter_low hlt)]; exact h.value y h.rep.2
    obtain ⟨m2, l2, -, -, -, -⟩ := load_of_read rv (c1 _ (cE.move (off + 0)))
    have hoff0 : m1.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b (off + 0) t) :=
      offset_in 0 (Mem.read_bounds rv).1 (by have := (Mem.read_bounds rv).2; omega)
    have st2 : P.step orc (St m1 k (F valueOrFn L 1 0)) =
        { mem := m2.release (F valueOrFn L 1 0), made := k, stack := [], status := .ret (some (.int y)) } :=
      step_ret' rfl (operand_at v01.loc v01.own v01.read hoff0 l2)
    have hrun : P.run orc 2 (valueOrFn.call m [.ptr b off t, .int z] k) =
        { mem := m2.release (F valueOrFn L 1 0), made := k, stack := [], status := .ret (some (.int y)) } := by
      rw [enter_call k acc, run_two]
      show P.step orc (P.step orc (St mE k (F valueOrFn L 0 0))) = _
      rw [st1, hf]; exact st2
    refine ⟨2, .ret (some (.int y)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    obtain ⟨kp, fr2, dd2, nx2⟩ := (I1.load l2).release (fr := F valueOrFn L 1 0) rfl
    exact ⟨y, hvo, rfl, Loads.of_all kp.all fr2 nx2 dd2⟩


/-! ## `take()` -/

theorem rootW {m : Mem} {b n : Nat} (h : m.Root b n) (off : Nat) : m.CanWrite (.ptr b off 0) :=
  TbcHeap.Lowered.BoxInt.Mem.Root.canWrite h off

/-- An `int` a load reads is a value of its type. -/
theorem read_admits {m : Mem} {p : Value} {it : TbcCore.IntTy} {n : Int} (h : m.read p (.int it) = some (.int n)) :
    (MemTy.int it).admits (.int n) = true := by
  simp only [Mem.read] at h
  split at h
  · split at h
    · simp only [Blk.get, Option.bind_eq_some_iff] at h
      obtain ⟨N, -, h⟩ := h
      simp only [TbcCore.IntTy.ofBytes] at h
      generalize (if it.signed = true ∧ 2 ^ (it.bits - 1) ≤ N then (N : Int) - 2 ^ (8 * (MemTy.int it).width) else N) = v at h
      by_cases hh : it.holds v = true
      · rw [if_pos hh] at h; cases h; exact hh
      · rw [if_neg hh] at h; cases h
    · cases h
  · cases h

/-- What `take` needs: a fresh memory; the result's place, the root of a block of the caller with 8
bytes there; and `this` designating a `ds::Option<int>` whose model is `o`, holding `x`, the root of its
block, another than the result's: the result is passed `sret noalias`, and the proof keeps objects
apart by block, as `PopPre` does. -/
def TakePre (r p : Value) (o : TbcDs.Opt Int) (x : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, p] ∧ OptAt m p o x ∧ (∃ pb poff pn, p = .ptr pb poff 0 ∧ m.Root pb pn ∧ poff + 8 ≤ pn) ∧
    (∃ rb roff rn, r = .ptr rb roff 0 ∧ m.Root rb rn ∧ roff + 8 ≤ rn) ∧ Disjoint r p

/-- It returns; `Opt.take` gives `this`'s model, empty, and the value or none, which the result, an
`Option<int>` modeled by `ro`, holds; below the call only the two objects' 8 bytes changed. It neither
traps nor throws. -/
def TakePost (r p : Value) (o : TbcDs.Opt Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ o' ro y, o.take = .ok (o', y) ∧ OptMut m' p o' none ∧ OptMut m' r ro y ∧
      KeepsOut m.next m m' [(p, 8), (r, 8)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem take_correct (P : Program) (found_c : P.find OptionFn.name = some OptionFn)
    (found_v : P.find OptionFn_3.name = some OptionFn_3) (found_r : P.find rawFn.name = some rawFn)
    (found_d : P.find destroy_atFn.name = some destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (r p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P takeFn (TakePre r p o x) (TakePost r p o) := by
  intro orc m vs k ⟨fresh, hvs, h, ⟨pb, poff, pn, hp, proot, pfits⟩, ⟨rb, roff, rn, hr, rroot, rfits⟩, dj⟩
  subst hvs hp hr
  have plt : pb < m.next := fresh.lt_of_canRead (proot.canRead poff)
  have rlt : rb < m.next := fresh.lt_of_canRead (rroot.canRead roff)
  have ne : rb ≠ pb := dj _ _ _ _ _ _ rfl rfl
  have acc : takeFn.accepts [.ptr rb roff 0, .ptr pb poff 0] = true := by simp [Func.accepts, takeFn, MemTy.admits]
  let L := List.range' m.next 5
  let mE := (m.allocLocals takeFn.locals [.ptr rb roff 0, .ptr pb poff 0]).1
  have nE : mE.next = m.next + 5 := enter_next
  have v0 : Val mE (F takeFn L 0 0) 0 (m.next + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE (F takeFn L 0 0) 1 (m.next + 1) .ptr (.ptr pb poff 0) := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr pb poff 0, 8), (.ptr rb roff 0, 8)]
  have memp : ∃ n', (Value.ptr pb poff 0, n') ∈ rs ∧ 8 ≤ n' := ⟨8, by simp [rs], Nat.le_refl _⟩
  have memr : ∃ n', (Value.ptr rb roff 0, n') ∈ rs ∧ 8 ≤ n' := ⟨8, by simp [rs], Nat.le_refl _⟩
  have I0 : Inv rs (fun _ => False) m mE L := Inv.enter fresh
  -- The branch loads `full_`, through the root.
  have rf : mE.read (.ptr pb (poff + 4) 0) bool = some (.int (if o.full then 1 else 0)) := by
    rw [read_of_block_eq (enter_low plt)]; exact h.full
  obtain ⟨m1, l1, r1, n1, -, o1⟩ := load_of_read rf ((Mem.Root.of_block_eq (enter_low plt) proot).canRead (poff + 4))
  have hoff : mE.offset (.ptr pb poff 0) ((4 : Nat) : Int) 1 = .ok (.ptr pb (poff + 4) 0) :=
    offset_in 4 (Mem.read_bounds rf).1 (by have := (Mem.read_bounds rf).2; omega)
  have st1 : P.step orc (St mE k (F takeFn L 0 0)) =
      St m1 k (F takeFn L (if (if o.full then (1 : Int) else 0) = 0 then 1 else 2) 0) :=
    step_branch' rfl (int_of_operand (operand_at v1.loc v1.own v1.read hoff l1))
  have I1 : Inv rs (fun _ => False) m m1 L := I0.load l1
  have e1 : ∀ c, c ≠ pb → m1.blocks c = mE.blocks c := o1 _ _ _ rfl
  have nx1 : m1.next = m.next + 5 := by rw [n1, nE]
  have rp1 : ∀ off ty, m1.read (.ptr pb off 0) ty = m.read (.ptr pb off 0) ty := fun off ty => by
    rw [r1, read_of_block_eq (enter_low plt)]
  obtain ⟨o', y', htake, ho', hy'⟩ := TbcDs.Opt.take_rep h.rep
  have hrun0 : Reach P orc (takeFn.call m [.ptr rb roff 0, .ptr pb poff 0] k)
      (St m1 k (F takeFn L (if (if o.full then (1 : Int) else 0) = 0 then 1 else 2) 0)) :=
    ⟨1, by rw [enter_call k acc, run_one]; exact st1⟩
  refine Fin.mono (post := fun r' m' => TakePost (.ptr rb roff 0) (.ptr pb poff 0) o m _ r' m') ?_ fun _ _ q => q
  cases hf : o.full with
  | false =>
    have hx : x = none := by
      have e := h.rep.1; rw [hf] at e
      cases x with
      | none => rfl
      | some _ => cases e
    rw [hf] at hrun0
    -- `Option()` into the result.
    have v01 : Val m1 (F takeFn L 1 0) 0 (m.next + 0) .ptr (.ptr rb roff 0) := vmv v0 rfl (e1 _ (by omega))
    have rroot1 : m1.Root rb rn := I1.keeps.root rb rn rlt id rroot
    have hs : (F takeFn L 1 0).stmt? = some (.call none OptionFn.name [.copy (.var 0)]) := rfl
    obtain ⟨n2, r2, m2, hq2, ha2⟩ := call_rule (o := orc) (s := St m1 k (F takeFn L 1 0)) (m1 := m1)
      (TbcHeap.Lowered.VecInt.optCtor_correct P (.ptr rb roff 0)) rfl rfl hs
      (operands_cons v01.operand operands_nil) found_c
      ⟨I1.fresh, rfl, rootW rroot1 roff, fun _ _ _ e => by cases e; rw [rroot1.2.1]; exact rfits⟩
    cases r2 with
    | trap => exact hq2.elim
    | unwind e => exact hq2.elim
    | ret rv =>
    cases rv with
    | some _ => exact hq2.elim
    | none =>
    obtain ⟨om, wr⟩ := hq2
    obtain ⟨k2, e2⟩ := ha2.ret_ex
    have I2 : Inv rs (fun _ => False) m m2 L := I1.call (KeepsOut.of_keeps wr.keeps memr) wr.dead wr.fresh wr.next
    have st2 : P.step orc { mem := m2, made := k2, stack := [F takeFn L 1 0], status := .ret none } =
        St m2 k2 (F takeFn L 1 1) := step_resume hs
    have st3 : P.step orc (St m2 k2 (F takeFn L 1 1)) =
        { mem := m2.release (F takeFn L 1 1), made := k2, stack := [], status := .ret none } := step_ret_none' rfl
    refine (((hrun0.trans ⟨n2, e2⟩).step st2).step st3).done (r := .ret none) ⟨rfl, rfl⟩ ?_
    obtain ⟨kp, frF, ddF, nxF⟩ := I2.release (fr := F takeFn L 1 1) rfl
    have relF : ∀ c, c < m.next → (m2.release (F takeFn L 1 1)).blocks c = m2.blocks c := fun c lt =>
      release_low I2.above lt
    have rootpF := kp.root pb pn plt id proot
    have rfF : (m2.release (F takeFn L 1 1)).read (.ptr pb (poff + 4) 0) bool = some (.int 0) := by
      rw [read_of_block_eq (relF pb plt), wr.keeps.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (Ne.symm ne)), rp1]
      have := h.full; rw [hf] at this; exact this
    refine ⟨o', emptyOpt, y', htake, OptMut.empty ho' (rootW rootpF poff) rfF, ?_, kp, frF, ddF, nxF⟩
    rw [hy', hx]
    exact TbcHeap.Lowered.VecInt.OptMut.of_block_eq om (relF rb rlt)
  | true =>
    obtain ⟨y, rfl⟩ : ∃ y, x = some y := by
      have := h.rep.1; rw [hf] at this; cases x with
      | none => cases this
      | some y => exact ⟨y, rfl⟩
    rw [hf] at hrun0
    have rvy : m.read (.ptr pb poff 0) i32 = some (.int y) := h.value y h.rep.2
    have ay : i32.admits (.int y) = true := read_admits rvy
    -- `live 2`, `&value_` into it.
    obtain ⟨m2, st2, sl2, I2, n2, e2, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := takeFn) I1 (b := 2) (i := 0)
      (x := 2) (b0 := m.next + 2) (ty := .ptr) rfl (by simp [L]) rfl
    let L2 := L.set 2 m1.next
    have e21 : ∀ c, c < m.next + 2 → c ≠ pb → m2.blocks c = mE.blocks c := fun c lt ne' =>
      (e2 c (by omega) (by omega)).trans (e1 c ne')
    have pb2 : m2.blocks pb = m1.blocks pb := e2 _ (by omega) (by omega)
    have v12 : Val m2 (F takeFn L2 2 1) 1 (m.next + 1) .ptr (.ptr pb poff 0) := vmv v1 (by simp [L2, L]) (e21 _ (by omega) (by omega))
    have offL : m2.offset (.ptr pb poff 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb poff 0) := by
      have rv2 : m2.read (.ptr pb poff 0) i32 = some (.int y) := by rw [read_of_block_eq pb2, rp1]; exact rvy
      simpa using offset_in (m := m2) (t := 0) 0 (Mem.read_bounds rv2).1 (by have := (Mem.read_bounds rv2).2; omega)
    obtain ⟨m3, hw3, v23, o3, n3, f3, a3⟩ := sl2.store (v := .ptr pb poff 0) rfl
    have st3 : P.step orc (St m2 k (F takeFn L2 2 1)) = St m3 k (F takeFn L2 2 2) :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset v12.loc v12.own v12.read offL) hw3)
    have I3 : Inv rs (fun _ => False) m m3 L2 :=
      I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
    have nx3 : m3.next = m.next + 6 := by rw [n3, n2, nx1]
    have pb3 : m3.blocks pb = m1.blocks pb := (o3 _ (by omega)).trans pb2
    -- `Option(std::move(value_))` into the result.
    have v03 : Val m3 (F takeFn L2 2 2) 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
      vmv v0 (by simp [L2, L]) ((o3 _ (by omega)).trans (e21 _ (by omega) (by omega)))
    have rroot3 : m3.Root rb rn := I3.keeps.root rb rn rlt id rroot
    have hs3 : (F takeFn L2 2 2).stmt? = some (.call none OptionFn_3.name [.copy (.var 0), .copy (.var 2)]) := rfl
    obtain ⟨n4, r4, m4, hq4, ha4⟩ := call_rule (o := orc) (s := St m3 k (F takeFn L2 2 2)) (m1 := m3)
      (value_correct P (.ptr rb roff 0) (.ptr pb poff 0) y) rfl rfl hs3
      (operands_cons v03.operand (operands_cons v23.next.operand operands_nil)) found_v
      ⟨I3.fresh, rfl, rootW rroot3 roff, fun _ _ _ e => by cases e; rw [rroot3.2.1]; exact rfits,
        by rw [read_of_block_eq pb3, rp1]; exact rvy, ay, (I3.keeps.root pb pn plt id proot).canRead poff, dj⟩
    cases r4 with
    | trap => exact hq4.elim
    | unwind e => exact hq4.elim
    | ret rv =>
    cases rv with
    | some _ => exact hq4.elim
    | none =>
    obtain ⟨ro, hro, om4, wr4⟩ := hq4
    obtain ⟨k4, e4⟩ := ha4.ret_ex
    have I4 : Inv rs (fun _ => False) m m4 L2 := I3.call (KeepsOut.of_keeps wr4.keeps memr) wr4.dead wr4.fresh wr4.next
    have st4 : P.step orc { mem := m4, made := k4, stack := [F takeFn L2 2 2], status := .ret none } =
        St m4 k4 (F takeFn L2 2 3) := step_resume hs3
    have apr : ∀ c, c ≠ rb → Apart (.ptr rb roff 0) c := fun c ne' _ _ _ e => by cases e; exact ne'
    have rp4 : m4.read (.ptr pb poff 0) i32 = some (.int y) := by
      rw [wr4.keeps.read _ _ _ _ (by omega) (fun _ _ _ e => by cases e; exact Or.inl (Ne.symm ne)), read_of_block_eq pb3, rp1]
      exact rvy
    have v14 : Val m4 (F takeFn L2 2 3) 1 (m.next + 1) .ptr (.ptr pb poff 0) :=
      ((vmv v12 rfl (o3 _ (by omega))).of_keeps wr4.keeps (by omega) (apr _ (by omega)))
    -- `live 3`, `&value_` into it.
    obtain ⟨m5, st5, sl5, I5, n5, e5, -⟩ := live_val (P := P) (o := orc) (k := k4) (fn := takeFn) I4 (b := 2) (i := 3)
      (x := 3) (b0 := m.next + 3) (ty := .ptr) rfl (by simp [L2, L]) rfl
    let L3 := L2.set 3 m4.next
    have nx4 : m.next + 6 ≤ m4.next := by have := wr4.next; omega
    have v15 : Val m5 (F takeFn L3 2 4) 1 (m.next + 1) .ptr (.ptr pb poff 0) :=
      vmv v14 (by simp [L3, L2, L]) (e5 _ (by omega) (by omega))
    have pb5 : m5.blocks pb = m4.blocks pb := e5 _ (by omega) (by omega)
    have offL5 : m5.offset (.ptr pb poff 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb poff 0) := by
      have rv5 : m5.read (.ptr pb poff 0) i32 = some (.int y) := by rw [read_of_block_eq pb5]; exact rp4
      simpa using offset_in (m := m5) (t := 0) 0 (Mem.read_bounds rv5).1 (by have := (Mem.read_bounds rv5).2; omega)
    obtain ⟨m6, hw6, v36, o6, n6, f6, a6⟩ := sl5.store (v := .ptr pb poff 0) rfl
    have st6 : P.step orc (St m5 k4 (F takeFn L3 2 4)) = St m6 k4 (F takeFn L3 2 5) :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset v15.loc v15.own v15.read offL5) hw6)
    have I6 : Inv rs (fun _ => False) m m6 L3 :=
      I5.local_ (fun c lt => o6 c (by omega)) (f6 I5.fresh) a6 (Nat.le_of_eq n6.symm)
    have nx6 : m6.next = m4.next + 1 := by rw [n6, n5]
    -- `live 4`, `tbc::raw(&value_)` into it.
    obtain ⟨m7a, st7a, sl7, I7a, n7a, e7a, -⟩ := live_val (P := P) (o := orc) (k := k4) (fn := takeFn) I6 (b := 2) (i := 5)
      (x := 4) (b0 := m.next + 4) (ty := .ptr) rfl (by simp [L3, L2, L]) rfl
    let L4 := L3.set 4 m6.next
    have hs6 : (F takeFn L4 2 6).stmt? = some (.call (some (.var 4)) rawFn.name [.copy (.var 3)]) := rfl
    obtain ⟨n7, r7, m7b, hq7, ha7⟩ := call_rule (o := orc) (s := St m7a k4 (F takeFn L4 2 6)) (m1 := m7a)
      (TbcHeap.Lowered.VecInt.raw_correct P (.ptr pb poff 0)) rfl rfl hs6
      (operands_cons (vmv v36.next (by simp [L4, L3]) (e7a _ (by omega) (by omega))).operand operands_nil) found_r
      ⟨I7a.fresh, rfl, rfl⟩
    cases r7 with
    | trap => exact hq7.elim
    | unwind e => exact hq7.elim
    | ret rv =>
    cases rv with
    | none => exact hq7.elim
    | some w =>
    obtain ⟨rfl, u7⟩ := hq7
    obtain ⟨k7, e7⟩ := ha7.ret_ex
    obtain ⟨m7, hw7, v47, o7, n7', f7, a7⟩ := (sl7.of_block_eq (u7.low _ (by omega))).store (v := .ptr pb poff 0) rfl
    have st7 : P.step orc { mem := m7b, made := k7, stack := [F takeFn L4 2 6], status := .ret (some (.ptr pb poff 0)) } =
        St m7 k7 (F takeFn L4 2 7) := step_resume_some hs6 hw7
    have I7 : Inv rs (fun _ => False) m m7 L4 :=
      (I7a.call (KeepsOut.of_eq u7.low) u7.gone u7.fresh u7.next).local_ (fun c lt => o7 c (by omega)) (f7 u7.fresh) a7
        (Nat.le_of_eq n7'.symm)
    have e67 : ∀ c, c < m6.next → c ≠ m.next + 4 → m7.blocks c = m6.blocks c := fun c lt ne' => by
      rw [o7 c (by omega), u7.low c (by omega), e7a c ne' (by omega)]
    -- `std::destroy_at(raw)`.
    have hs7 : (F takeFn L4 2 7).stmt? = some (.call none destroy_atFn.name [.copy (.var 4)]) := rfl
    have rroot7 : m7.Root rb rn := I7.keeps.root rb rn rlt id rroot
    have proot7 : m7.Root pb pn := I7.keeps.root pb pn plt id proot
    have rp7 : m7.read (.ptr pb poff 0) i32 = some (.int y) := by
      rw [read_of_block_eq (e67 pb (by omega) (by omega)), read_of_block_eq (o6 _ (by omega)), read_of_block_eq pb5]; exact rp4
    obtain ⟨n8, r8, m8, hq8, ha8⟩ := call_rule (o := orc) (s := St m7 k7 (F takeFn L4 2 7)) (m1 := m7)
      (TbcHeap.Lowered.OptionInt.destroy_at_correct P found_dd (.ptr pb poff 0)) rfl rfl hs7
      (operands_cons v47.operand operands_nil) found_d
      ⟨I7.fresh, rfl, rootW proot7 poff, _, rp7⟩
    cases r8 with
    | trap => exact hq8.elim
    | unwind e => exact hq8.elim
    | ret rv =>
    obtain ⟨rfl, -, wr8⟩ := hq8
    obtain ⟨k8, e8⟩ := ha8.ret_ex
    have I8 : Inv rs (fun _ => False) m m8 L4 :=
      I7.call (KeepsOut.of_keeps wr8.keeps ⟨8, by simp [rs], by omega⟩) wr8.dead wr8.fresh wr8.next
    have st8 : P.step orc { mem := m8, made := k8, stack := [F takeFn L4 2 7], status := .ret none } =
        St m8 k8 (F takeFn L4 2 8) := step_resume hs7
    -- `full_ = false`.
    have v18 : Val m8 (F takeFn L4 2 8) 1 (m.next + 1) .ptr (.ptr pb poff 0) := by
      have v16 : Val m6 (F takeFn L3 2 5) 1 (m.next + 1) .ptr (.ptr pb poff 0) := vmv v15 rfl (o6 _ (by omega))
      have v17 : Val m7 (F takeFn L4 2 7) 1 (m.next + 1) .ptr (.ptr pb poff 0) := vmv v16 (by simp [L4]) (e67 _ (by omega) (by omega))
      exact (v17.of_keeps wr8.keeps (by have := u7.next; have := nx4; omega) (fun _ _ _ e => by cases e; omega)).next
    have proot8 : m8.Root pb pn := I8.keeps.root pb pn plt id proot
    obtain ⟨m9, hwr9, hs9, rd9, proot9, nx9, ot9⟩ := field_store (k := 4) (ty := bool) (v := .int 0) v18 proot8
      (by rw [bool_width]; omega) rfl
    have st9 : P.step orc (St m8 k8 (F takeFn L4 2 8)) = St m9 k8 (F takeFn L4 2 9) :=
      step_stmt rfl (by simp) (exec_assign rvalue_const hwr9)
    have I9 : Inv rs (fun _ => False) m m9 L4 := I8.store hs9 (p := .ptr pb poff 0) (n := 8) (by simp [rs])
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [bool_width]; omega⟩) ⟨_, _, _, rfl⟩
    have st10 : P.step orc (St m9 k8 (F takeFn L4 2 9)) =
        { mem := m9.release (F takeFn L4 2 9), made := k8, stack := [], status := .ret none } := step_ret_none' rfl
    have R3 := (hrun0.step st2).step st3
    have R4 := (R3.trans ⟨n4, e4⟩).step st4
    have R6 := (R4.step st5).step st6
    have R7 := ((R6.step st7a).trans ⟨n7, e7⟩).step st7
    have R9 := ((R7.trans ⟨n8, e8⟩).step st8).step st9
    refine (R9.step st10).done (r := .ret none) ⟨rfl, rfl⟩ ?_
    obtain ⟨kp, frF, ddF, nxF⟩ := I9.release (fr := F takeFn L4 2 9) rfl
    have relF : ∀ c, c < m.next → (m9.release (F takeFn L4 2 9)).blocks c = m9.blocks c := fun c lt =>
      release_low I9.above lt
    have rootpF := kp.root pb pn plt id proot
    have rootrF := kp.root rb rn rlt id rroot
    refine ⟨o', ro, some y, by rw [htake, hy'], OptMut.empty ho' (rootW rootpF poff)
      (by rw [Value.shift, read_of_block_eq (relF pb plt)]; exact rd9), ?_, kp, frF, ddF, nxF⟩
    -- The result, which only its constructor wrote.
    have om5 := TbcHeap.Lowered.VecInt.OptMut.of_block_eq om4 (e5 rb (by omega) (by omega))
    have om6 := TbcHeap.Lowered.VecInt.OptMut.of_block_eq om5 (o6 rb (by omega))
    have om7 := TbcHeap.Lowered.VecInt.OptMut.of_block_eq om6 (e67 rb (by omega) (by omega))
    have om8 := TbcHeap.Lowered.VecInt.OptMut.of_keeps om7 wr8.keeps (by have := I7.next; omega)
      (fun _ _ _ e => by cases e; exact ne) (I8.keeps.root rb rn rlt id rroot)
    have om9 := TbcHeap.Lowered.VecInt.OptMut.of_block_eq om8 (ot9 rb ne)
    exact TbcHeap.Lowered.VecInt.OptMut.of_block_eq om9 (relF rb rlt)


/-! ## The lowered unit as a program -/

/-- The functions of the lowered unit find one another by name: the hypotheses of the theorems above
hold of `program`. -/
theorem program_finds :
    program.find getFn.name = some getFn ∧ program.find OptionFn.name = some OptionFn ∧
      program.find OptionFn_3.name = some OptionFn_3 ∧ program.find rawFn.name = some rawFn ∧
      program.find destroy_atFn.name = some destroy_atFn ∧ program.find __destroy_atFn.name = some __destroy_atFn := by
  decide +kernel

theorem none_program (r : Value) : Triple program OptionFn_2 (OptCtorPre r) (OptCtorPost r) := none_correct program r

theorem value_program (p q : Value) (y : Int) : Triple program OptionFn_3 (ValuePre p q y) (ValuePost p y) :=
  value_correct program p q y

theorem hasValue_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program hasValueFn (GetPre p o x) (FlagPost o) := hasValue_correct program p o x

theorem bool_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program operator_boolFn (GetPre p o x) (FlagPost o) := bool_correct program p o x

theorem getMut_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program getMutFn (ResetPre p o x) (GetMutPost p o) := getMut_correct program p o x

theorem deref_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program operator_Fn (GetPre p o x) (GetPost p o) := deref_correct program program_finds.1 p o x

theorem arrow_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program operator_Fn_2 (GetPre p o x) (GetPost p o) := arrow_correct program program_finds.1 p o x

theorem valueOr_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) (z : Int) :
    Triple program valueOrFn (ValueOrPre p o x z) (ValueOrPost o z) := valueOr_correct program p o x z

theorem take_program (r p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program takeFn (TakePre r p o x) (TakePost r p o) :=
  have h := program_finds
  take_correct program h.2.1 h.2.2.1 h.2.2.2.1 h.2.2.2.2.1 h.2.2.2.2.2 r p o x

end TbcHeap.Lowered.OptionRest
