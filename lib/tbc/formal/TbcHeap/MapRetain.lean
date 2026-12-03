import TbcHeap.MapGrow
import TbcHeap.VecRetain

/-!
# `ds::Map<int, int, SystemAllocator, KeyBits>::retain<KeepPositive>`, as lowered

`retain(keep)` of the `Map`, with the fixture's predicate `KeepPositive` (`value > 0`), as
`TbcHeap/Lowered/MapInt.lean` holds it, run as `program`: a loop over the slots below `mask_` that reads
each slot's control byte through `controlView()[index]`, and for a full one asks the predicate of the
entry's key and value, both through `entriesMut()[index]`, and `erase(index)`s it when the predicate says
no, counting it. `retain_correct`: it returns how many it erased, and the `Map` holds the entries it held
whose value is positive, each in its slot, with the mask and the storage it had; only the `Map` and its
storage change, nothing is allocated, and it neither traps nor throws.

The loop is proven by induction on the slots left, at its head (block 1) the table related to the
table at the call by `Retained`: the slots from `index` on as they were, those below it full exactly
when they were full with a positive value, and no entry that was not there. Each erasure is
`erase_correct` (`MapUpdate.lean`), the model's `TbcDs.MapM.erase` of the slot. The frame is stepped
with `MapUpdate.lean`'s kit (`FS`, `Has`, `Keep`), the `Map` carried across the steps that only touch
the frame's locals by `MapAt.same`.
-/

namespace TbcHeap.Lowered.MapRetain

open TbcCore (IntTy)
open TbcHeap.Lowered.BoxInt (u64)
open TbcHeap.Lowered.StringInt (i8)
open TbcDs (Ctrl)
open TbcHeap.Flow
open TbcHeap.Lowered.MapInt
open TbcHeap.Lowered.VecRetain (KeepPost wrap32_of_read eq1_eval)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `KeepPositive::operator()(const int& key, int& value)` -/

/-- What it needs: a fresh memory, `this` and the key, pointers it does not read through, and `value`
an `int` it may read. -/
def KeepPre (q kp p : Value) (x : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [q, kp, p] ∧ MemTy.ptr.admits q = true ∧ MemTy.ptr.admits kp = true ∧ m.CanRead p ∧
    m.read p i32 = some (.int x)

/-- It returns `value > 0` (`KeepPost`) and only loads. -/
theorem keep_correct (q kp p : Value) (x : Int) : Triple program operatorFn_2 (KeepPre q kp p x) (KeepPost x) := by
  intro orc m vs k ⟨fresh, hvs, aq, ak, can, rd⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  have blt : b < m.next := fresh.lt_of_canRead can
  have acc : operatorFn_2.accepts [q, kp, .ptr b off t] = true := by
    cases q <;> cases kp <;> simp_all [Func.accepts, operatorFn_2, MemTy.admits]
  have v2 : Val (m.allocLocals operatorFn_2.locals [q, kp, .ptr b off t]).1 (F operatorFn_2 (List.range' m.next 4) 0 0) 2
      (m.next + 2) .ptr (.ptr b off t) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals operatorFn_2.locals [q, kp, .ptr b off t]).1
      (List.range' m.next 4) := Inv.enter fresh
  have low0 : (m.allocLocals operatorFn_2.locals [q, kp, .ptr b off t]).1.blocks b = m.blocks b := enter_low blt
  have nextE : (m.allocLocals operatorFn_2.locals [q, kp, .ptr b off t]).1.next = m.next + 4 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin program orc (St _ k (F operatorFn_2 (List.range' m.next 4) 0 0)) (KeepPost x m _)
  generalize (m.allocLocals operatorFn_2.locals [q, kp, .ptr b off t]).1 = mE at v2 I0 low0 nextE ⊢
  -- `live 3`.
  obtain ⟨m1, st1, s3, I1, n1, e1, -⟩ := live_val (P := program) (o := orc) (k := k) (fn := operatorFn_2) (b := 0)
    (i := 0) (x := 3) (ty := bool) (b0 := m.next + 3) I0 rfl (by rw [List.getElem?_range' (by decide), Nat.one_mul]) rfl
  have v21 : Val m1 (F operatorFn_2 ((List.range' m.next 4).set 3 mE.next) 0 1) 2 (m.next + 2) .ptr (.ptr b off t) :=
    vmv v2 (List.getElem?_set_ne (by decide)) (e1 _ (by omega) (by omega))
  have lb : m1.blocks b = m.blocks b := by rw [e1 _ (by omega) (by omega), low0]
  -- `0 < value` into it.
  obtain ⟨m2, op2, hl2, -, nx2, -, oth2⟩ := operand_field (k := 0) v21.loc v21.own v21.read
    (canRead_of_block_eq lb can) (by rw [read_of_block_eq lb, Nat.add_zero]; exact rd)
  have I2 := I1.load hl2
  obtain ⟨m3, hw3, v33, o3, n3, f3, a3⟩ := (s3.of_load hl2).store (v := .int (if decide (0 < x) then 1 else 0))
    (by split <;> rfl)
  have ev : (TbcCore.BinOp.eval .lt ⟨32, true⟩ 0 x) = .ok (if decide (0 < x) then 1 else 0) := by
    have w0 : (⟨32, true⟩ : IntTy).wrap 0 = 0 := by decide
    simp only [TbcCore.BinOp.eval, wrap32_of_read rd, w0]; simp
  have st2 : program.step orc (St m1 k (F operatorFn_2 ((List.range' m.next 4).set 3 mE.next) 0 1)) =
      St m3 k (F operatorFn_2 ((List.range' m.next 4).set 3 mE.next) 0 2) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (int_const 0) (int_of_operand op2) ev) hw3)
  have I3 : Inv [] (fun _ => False) m m3 ((List.range' m.next 4).set 3 mE.next) :=
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
  have st3 : program.step orc (St m3 k (F operatorFn_2 ((List.range' m.next 4).set 3 mE.next) 0 2)) =
      { mem := m3.release (F operatorFn_2 ((List.range' m.next 4).set 3 mE.next) 0 2), made := k, stack := [],
        status := .ret (some (.int (if decide (0 < x) then 1 else 0))) } :=
    step_ret' rfl v33.next.operand
  obtain ⟨KF, freshF, deadF, nextF⟩ := I3.release (fr := F operatorFn_2 ((List.range' m.next 4).set 3 mE.next) 0 2) rfl
  exact ((Reach.one st1).step st2 |>.step st3).done (r := .ret (some _)) ⟨rfl, rfl⟩
    ⟨rfl, Loads.of_all KF.all freshF nextF deadF⟩

/-! ## The table the loop leaves -/

/-- What `retain` leaves of the table `t` after the slots below `index`: `s` has `t`'s mask; its slots
from `index` on are `t`'s; one below `index` is full exactly when `t`'s was full with a positive value;
and no slot holds an entry `t`'s did not hold. -/
def Retained (t s : TbcDs.MapM Int Int) (index : Nat) : Prop :=
  s.mask = t.mask ∧ ∀ j < t.mask, (∀ e, s.entries j = some e → t.entries j = some e) ∧
    (index ≤ j → s.control j = t.control j ∧ s.entries j = t.entries j) ∧
    (j < index → ((s.control j).isFull = true ↔
      (t.control j).isFull = true ∧ ∃ k v, t.entries j = some (k, v) ∧ 0 < v))

/-- Before any slot, a table is what `retain` leaves of itself. -/
theorem retained_refl (t : TbcDs.MapM Int Int) : Retained t t 0 :=
  ⟨rfl, fun _ _ => ⟨fun _ h => h, fun _ => ⟨rfl, rfl⟩, fun h => absurd h (Nat.not_lt_zero _)⟩⟩

/-- Past a slot that is not erased, full with a positive value or not full. -/
theorem Retained.next {t s : TbcDs.MapM Int Int} {i : Nat} (h : Retained t s i) (hi : i < t.mask)
    (keep : (s.control i).isFull = true → ∃ k v, s.entries i = some (k, v) ∧ 0 < v) : Retained t s (i + 1) := by
  refine ⟨h.1, fun j hj => ⟨(h.2 j hj).1, fun le => (h.2 j hj).2.1 (by omega), fun lt => ?_⟩⟩
  by_cases e : j = i
  · subst e
    obtain ⟨hc, he⟩ := (h.2 j hj).2.1 (Nat.le_refl _)
    rw [hc, ← he]
    exact ⟨fun f => ⟨f, keep (hc ▸ f)⟩, fun ⟨f, _⟩ => f⟩
  · exact (h.2 j hj).2.2 (by omega)

/-- Past a full slot whose value is not positive, erased. -/
theorem Retained.erase {t s : TbcDs.MapM Int Int} {i : Nat} (h : Retained t s i) (hi : i < t.mask) {k v : Int}
    (he : s.entries i = some (k, v)) (hv : ¬0 < v) (empties : Bool) : Retained t (s.erase i empties) (i + 1) := by
  have hm : s.mask = t.mask := h.1
  have ctl : ∀ j < t.mask, (s.erase i empties).control j = if j = i then (if empties then .empty else .removed)
      else s.control j := fun j hj => TbcDs.MapM.set_ring (by omega)
  have ent : ∀ j, (s.erase i empties).entries j = if j = i then none else s.entries j := fun j =>
    TbcDs.MapM.set_entries
  refine ⟨h.1, fun j hj => ?_⟩
  by_cases e : j = i
  · subst e
    obtain ⟨-, he'⟩ := (h.2 j hj).2.1 (Nat.le_refl _)
    refine ⟨fun _ h => ?_, fun le => absurd le (by omega), fun _ => ⟨fun f => ?_, fun hf => ?_⟩⟩
    · rw [ent j, ite_eq_left rfl] at h; cases h
    · rw [ctl j hj, ite_eq_left rfl] at f; cases empties <;> simp [Ctrl.isFull] at f
    · obtain ⟨_, k', v', e', p⟩ := hf
      rw [← he', he] at e'
      cases e'
      exact absurd p hv
  · rw [ctl j hj, ent j, ite_eq_right e, ite_eq_right e]
    exact ⟨(h.2 j hj).1, fun le => (h.2 j hj).2.1 (by omega), fun lt => (h.2 j hj).2.2 (by omega)⟩

/-- After every slot, a table that keeps `Inv` holds the entries `t` held whose value is positive. -/
theorem Retained.holds {t s : TbcDs.MapM Int Int} (h : Retained t s t.mask) (inv : s.Inv) (k w : Int) :
    s.Holds k w ↔ t.Holds k w ∧ 0 < w := by
  have hm : s.mask = t.mask := h.1
  constructor
  · rintro ⟨j, hj, f, e⟩
    have hj' : j < t.mask := by omega
    obtain ⟨ft, k', v', e', p⟩ := ((h.2 j hj').2.2 hj').1 f
    have et := (h.2 j hj').1 _ e
    rw [et] at e'
    cases e'
    exact ⟨⟨j, hj', ft, et⟩, p⟩
  · rintro ⟨⟨j, hj, f, e⟩, p⟩
    have fs := ((h.2 j hj).2.2 hj).2 ⟨f, k, w, e, p⟩
    obtain ⟨⟨k', w'⟩, es⟩ := Option.isSome_iff_exists.1 (inv.2.2.2 j (by omega) fs)
    have et := (h.2 j hj).1 _ es
    rw [e] at et
    cases et
    exact ⟨j, by omega, fs, es⟩

/-! ## The loop's state -/

/-- What `retain` may write below its frame: the `Map`'s 48 bytes. -/
abbrev RS (pb off : Nat) : List (Value × Nat) := [(.ptr pb off 0, 48)]

/-- The loop's state at `m`, its locals `L`, a frame entered from `m0` where the `Map` held `st`: `this`,
`&keep`, `dropped` and `index` in their locals; the `Map` holds `s`, `Retained` from `st` up to `done` (`index`
at the head, past it once the body has dealt with the slot), with `dropped` entries fewer, in the storage it
had; its blocks and the global's lie below `m0.next`. -/
structure At (m0 : Mem) (pb off g : Nat) (st : MapState) (m : Mem) (L : List Nat) (s : MapState)
    (index done dropped : Nat) : Prop where
  fs : FS retainFn (RS pb off) (Storage m0 pb off) m0 m L
  h0 : Has retainFn m L 0 (.ptr pb off 0)
  h2 : ∃ c, Has retainFn m L 2 (.ptr c 0 0)
  h3 : Has retainFn m L 3 (.int dropped)
  h5 : Has retainFn m L 5 (.int index)
  map : MapAt m pb off g s
  memory : s.memory = st.memory
  size : s.size + dropped = st.size
  model : Retained st.map s.map done
  le : index ≤ st.map.mask
  sto : ∀ hb, Storage m pb off hb → Storage m0 pb off hb
  glob : m.globals = m0.globals
  low : pb < m0.next ∧ g < m0.next ∧ ∀ hb, Storage m0 pb off hb → hb < m0.next
  cap : st.size ≤ st.map.mask

/-- The callees `retain` finds besides those `MapUpdate.lean` finds: `KeepPositive`'s `operator()` and `erase`. -/
theorem retain_finds :
    program.find operatorFn_2.name = some operatorFn_2 ∧ program.find eraseFn.name = some eraseFn := by
  refine ⟨?_, ?_⟩ <;> decide +kernel

section Loop

variable {orc : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off g : Nat} {st s : MapState} {i j d : Nat}

/-- The state across steps that keep `this`, `&keep` and `dropped`, and every block below the frame, `index`
holding `i'`. -/
theorem At.mv {m' : Mem} {L' : List Nat} {xs : List Nat} {i' : Nat} (A : At m0 pb off g st m L s i j d)
    (S : FS retainFn (RS pb off) (Storage m0 pb off) m0 m' L') (K : Keep m m' L L' xs) (n0 : 0 ∉ xs) (n2 : 2 ∉ xs)
    (n3 : 3 ∉ xs) (h5 : Has retainFn m' L' 5 (.int i')) (le : i' ≤ st.map.mask) (R : Rd m0.next m m')
    (gl : m'.globals = m.globals) : At m0 pb off g st m' L' s i' j d := by
  obtain ⟨c, hc⟩ := A.h2
  exact ⟨S, A.h0.tr K n0, ⟨c, hc.tr K n2⟩, A.h3.tr K n3, h5,
    A.map.same (R pb A.low.1 id) (R g A.low.2.1 id) (fun hb hs => R hb (A.low.2.2 hb (A.sto hb hs)) id) gl,
    A.memory, A.size, A.model, le, fun hb hs => A.sto hb (hs.same (R pb A.low.1 id)), gl.trans A.glob, A.low, A.cap⟩

/-- Past a slot the body keeps: not full, or full with a positive value. -/
theorem At.next (A : At m0 pb off g st m L s i i d) (hi : i < st.map.mask)
    (keep : (s.map.control i).isFull = true → ∃ k v, s.map.entries i = some (k, v) ∧ 0 < v) :
    At m0 pb off g st m L s i (i + 1) d :=
  { A with model := A.model.next hi keep }

/-- Block 1, the loop's head: `index < mask_`, to the body (block 2) or the return (block 4). -/
theorem head (A : At m0 pb off g st m L s i j d) :
    ∃ m' L', Reach program orc (St m k (F retainFn L 1 0))
        (St m' k (F retainFn L' (if i < st.map.mask then 2 else 4) 0)) ∧ At m0 pb off g st m' L' s i j d := by
  have hM : s.map.mask = st.map.mask := A.model.1
  have Mlt := A.map.locMaskLt
  have hle := A.le
  obtain ⟨m1, st1, S1, -, sl7, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := k) (b := 1) (i := 0) (x := 7)
    (ty := bool) A.fs rfl rfl
  have own1 : m1.Own pb := Mem.Own.of_block_eq (lo1 pb A.low.1) A.map.own
  obtain ⟨m2, st2, S2, -, h7, K2, lo2⟩ := s_assign (P := program) (o := orc) (k := k) (b := 1) (i := 1) S1 rfl sl7
    (rvalue_binop' (A.h5.tr K1 (by decide)).int (int_of_operand (op_at_has (A.h0.tr K1 (by decide)) rfl own1
      (by rw [read_of_block_eq (lo1 pb A.low.1)]; exact A.map.mask)))
      (VecInt.lt_eval (a := i) (b := s.map.mask) (by omega) (by omega))) (by split <;> rfl)
  have st3 := s_branch (P := program) (o := orc) (k := k) (b := 1) (i := 2) rfl h7
  have R := (Reach.one st1).step st2 |>.step st3
  refine ⟨m2, _, ?_, A.mv S2 (K1.trans K2) (by decide) (by decide) (by decide) (A.h5.tr (K1.trans K2) (by decide)) A.le
    ((Rd.of_low lo1).trans (Rd.of_low lo2)) (Reach.glob ((Reach.one st1).step st2))⟩
  rw [hM] at R
  by_cases h : i < st.map.mask <;> simp [h] at R ⊢ <;> exact R

/-- Below `mask_`, the table has storage, below the frame: its control bytes and entries. -/
theorem At.storage (A : At m0 pb off g st m L s i j d) (hi : i < st.map.mask) :
    ∃ hb, m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧
      m.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (s.map.mask + 9) 0) ∧ StorageAt m hb s.map ∧ hb < m0.next := by
  have hM : s.map.mask = st.map.mask := A.model.1
  obtain ⟨-, -, -, hb, -, -, rc, re, sto⟩ := A.map.storage.resolve_left fun ⟨h0, _⟩ => by omega
  exact ⟨hb, rc, re, sto, A.low.2.2 hb (A.sto hb ⟨⟨_, A.map.mask, by omega⟩, rc⟩)⟩

/-- Block 2: `controlView()[index] >= 0`, to block 5 for a full slot, else to block 3. -/
theorem front (A : At m0 pb off g st m L s i j d) (hi : i < st.map.mask) :
    ∃ m' k' L', Reach program orc (St m k (F retainFn L 2 0))
        (St m' k' (F retainFn L' (if (s.map.control i).isFull then 5 else 3) 0)) ∧ At m0 pb off g st m' L' s i j d := by
  have hM : s.map.mask = st.map.mask := A.model.1
  have Mlt := A.map.locMaskLt
  obtain ⟨hb, rc, re, sto, hblt⟩ := A.storage hi
  have plt := A.low.1
  -- `live 8`, `live 9`, `&8` into 9.
  obtain ⟨m1, st1, S1, -, ob8, K1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := k) (b := 2) (i := 0) (x := 8)
    A.fs rfl rfl
  obtain ⟨m2, st2, S2, -, sl9, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := k) (b := 2) (i := 1) (x := 9)
    (ty := .ptr) S1 rfl rfl
  have ob8 := ob8.tr K2 (by decide)
  obtain ⟨m3, st3, S3, -, h9, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := k) (b := 2) (i := 2) S2 rfl sl9
    (rv_addr ob8.1) rfl
  have ob8 := ob8.tr K3 (by decide)
  have R3 : Rd m0.next m m3 := ((Rd.of_low lo1).trans (Rd.of_low lo2)).trans (Rd.of_low lo3)
  have KA := (K1.trans K2).trans K3
  have c8 := (S3.lt ob8.1).1
  -- `controlView()` into 8.
  obtain ⟨m4, k4, R4, S4, post4, ob8, K4, Rd4, -, -⟩ := s_call_obj (P := program) (o := orc) (k := k) (b := 2)
    (i := 3) S3 rfl (operands_cons h9.op (operands_cons (A.h0.tr KA (by decide)).op operands_nil)) ffind_controlView
    (controlView_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) s.map.mask)
    ⟨S3.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob8.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob8.2.2.2; omega, ((R3 pb plt id).1 A.map.own).1,
      by rw [((R3 pb plt id).1 A.map.own).2]; exact A.map.fits, by rw [(R3 pb plt id).2.1]; exact rc,
      by rw [(R3 pb plt id).2.1]; exact A.map.mask, by show s.map.mask + 8 < 2 ^ 64; omega,
      Or.inr ⟨hb, _, rfl, ((R3 hb hblt id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob8 view_post
  have sp8 : Sp m4 _ (.ptr hb 0 0) (s.map.mask + 8) := ⟨post4.1, post4.2.1⟩
  -- `live 10`, `span[index]` into it.
  obtain ⟨m5, st5, S5, -, sl10, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := k4) (b := 2) (i := 4) (x := 10)
    (ty := .ptr) S4 rfl rfl
  have R5 := (R3.trans Rd4).trans (Rd.of_low lo5)
  obtain ⟨m6, k6, R6, S6, h10, K6, Rd6, -⟩ := s_callv (P := program) (o := orc) (k := k4) (b := 2) (i := 5) (x := 10)
    (U := .ptr hb (0 + 1 * i) 0) S5 rfl
    (operands_cons (h9.tr (K4.trans K5) (by decide)).op
      (operands_cons (A.h5.tr (KA.trans (K4.trans K5)) (by decide)).op operands_nil))
    ffind_indexByte (indexConstByte_correct (.ptr _ 0 0) hb 0 0 (s.map.mask + 8) i)
    ⟨S5.inv.fresh, rfl, by omega, (ob8.tr K5 (by decide)).2.2.1.root.canRead 0, (sp8.tr K5 (by decide) ob8.1).1,
      (sp8.tr K5 (by decide) ob8.1).2, ((R5 hb hblt id).1 sto.own).1.1,
      by rw [((R5 hb hblt id).1 sto.own).2, sto.size]; omega⟩
    (fun r m' hp => LocateProof.index_post (by omega) hp) sl10 rfl
  -- `live 11`, the control byte into it.
  obtain ⟨m7, st7, S7, -, sl11, K7, lo7⟩ := s_live_val (P := program) (o := orc) (k := k6) (b := 2) (i := 6) (x := 11)
    (ty := i32) S6 rfl rfl
  have R7 := (R5.trans Rd6).trans (Rd.of_low lo7)
  have hc := ctrlByte_range (A.map.bits i (by omega))
  have rdc : m7.read (.ptr hb (0 + 1 * i + 0) 0) i8 = some (.int (ctrlByte (s.map.control i))) := by
    rw [(R7 hb hblt id).2.1, show 0 + 1 * i + 0 = 0 + i by omega]; exact sto.ctrl i (by omega)
  obtain ⟨m8, st8, S8, -, h11, K8, lo8⟩ := s_assign (P := program) (o := orc) (k := k6) (b := 2) (i := 7) S7 rfl sl11
    (rvalue_cast_eq (int_of_operand (op_at_has (h10.tr K7 (by decide)) rfl ((R7 hb hblt id).1 sto.own).1 rdc))
      (g_wrap32 (by omega) (by omega))) (i32_adm ⟨by omega, by omega⟩)
  -- `live 12`, `0 <= byte` into it.
  obtain ⟨m9, st9, S9, -, sl12, K9, lo9⟩ := s_live_val (P := program) (o := orc) (k := k6) (b := 2) (i := 8) (x := 12)
    (ty := bool) S8 rfl rfl
  have ev : TbcCore.BinOp.eval .le ⟨32, true⟩ 0 (ctrlByte (s.map.control i)) =
      .ok (if 0 ≤ ctrlByte (s.map.control i) then 1 else 0) := by
    have e : (⟨32, true⟩ : IntTy).wrap (ctrlByte (s.map.control i)) = ctrlByte (s.map.control i) :=
      g_wrap32 (by omega) (by omega)
    have e0 : (⟨32, true⟩ : IntTy).wrap 0 = 0 := by decide
    simp only [TbcCore.BinOp.eval, e, e0]
  obtain ⟨m10, st10, S10, -, h12, K10, lo10⟩ := s_assign (P := program) (o := orc) (k := k6) (b := 2) (i := 9) S9 rfl
    sl12 (rvalue_binop' (int_const 0) (h11.tr K9 (by decide)).int ev) (by split <;> rfl)
  -- `dead 8`, the branch.
  obtain ⟨m11, st11, S11, K11, lo11, -⟩ := s_dead' (P := program) (o := orc) (k := k6) (b := 2) (i := 10) (x := 8) S10
    rfl (ob8.tr (((((K5.trans K6).trans K7).trans K8).trans K9).trans K10) (by decide)).1
  have st12 := s_branch (P := program) (o := orc) (k := k6) (b := 2) (i := 11) rfl (h12.tr K11 (by decide))
  have R := (Reach.one st1).step st2 |>.step st3 |>.trans R4 |>.step st5 |>.trans R6 |>.step st7 |>.step st8 |>.step st9
    |>.step st10 |>.step st11
  have KF := KA.trans (K4.trans (K5.trans (K6.trans (K7.trans (K8.trans (K9.trans (K10.trans K11)))))))
  refine ⟨m11, k6, _, ?_, A.mv S11 KF (by decide) (by decide) (by decide) (A.h5.tr KF (by decide)) A.le
    ((((R7.trans (Rd.of_low lo8)).trans (Rd.of_low lo9)).trans (Rd.of_low lo10)).trans (Rd.of_low lo11)) (Reach.glob R)⟩
  have R := R.step st12
  cases hf : (s.map.control i).isFull
  · have : ctrlByte (s.map.control i) < 0 := ctrlByte_neg.2 hf
    simpa [show ¬0 ≤ ctrlByte (s.map.control i) by omega] using R
  · have : ¬ctrlByte (s.map.control i) < 0 := fun h => by rw [ctrlByte_neg.1 h] at hf; cases hf
    simpa [show 0 ≤ ctrlByte (s.map.control i) by omega] using R

/-- Block 5, at a full slot: `keep(entriesMut()[index].key, entriesMut()[index].value)`, to block 3 when it keeps
the entry, else to block 6. -/
theorem mid (A : At m0 pb off g st m L s i j d) (hi : i < st.map.mask) {key v : Int}
    (he : s.map.entries i = some (key, v)) :
    ∃ m' k' L', Reach program orc (St m k (F retainFn L 5 0))
        (St m' k' (F retainFn L' (if 0 < v then 3 else 6) 0)) ∧ At m0 pb off g st m' L' s i j d := by
  have hM : s.map.mask = st.map.mask := A.model.1
  have Mlt := A.map.locMaskLt
  obtain ⟨hb, rc, re, sto, hblt⟩ := A.storage hi
  have plt := A.low.1
  have rkv := sto.entries i (by omega) key v he
  obtain ⟨c2, h2⟩ := A.h2
  -- `live 13`, `live 14`, `&13` into 14, `entriesMut()` into 13.
  obtain ⟨m1, st1, S1, -, ob13, K1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 13)
    A.fs rfl rfl
  obtain ⟨m2, st2, S2, -, sl14, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := k) (b := 5) (i := 1) (x := 14)
    (ty := .ptr) S1 rfl rfl
  have ob13 := ob13.tr K2 (by decide)
  obtain ⟨m3, st3, S3, -, h14, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := k) (b := 5) (i := 2) S2 rfl sl14
    (rv_addr ob13.1) rfl
  have ob13 := ob13.tr K3 (by decide)
  have R3 : Rd m0.next m m3 := ((Rd.of_low lo1).trans (Rd.of_low lo2)).trans (Rd.of_low lo3)
  have KA := (K1.trans K2).trans K3
  have c13 := (S3.lt ob13.1).1
  obtain ⟨m4, k4, R4, S4, post4, ob13, K4, Rd4, -, -⟩ := s_call_obj (P := program) (o := orc) (k := k) (b := 5)
    (i := 3) S3 rfl (operands_cons h14.op (operands_cons (A.h0.tr KA (by decide)).op operands_nil)) ffind_entriesMut
    (entriesMut_correct (.ptr _ 0 0) pb off (.ptr hb (s.map.mask + 9) 0) s.map.mask)
    ⟨S3.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob13.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob13.2.2.2; omega, ((R3 pb plt id).1 A.map.own).1,
      by rw [((R3 pb plt id).1 A.map.own).2]; exact A.map.fits, by rw [(R3 pb plt id).2.1]; exact re,
      by rw [(R3 pb plt id).2.1]; exact A.map.mask, by show s.map.mask < 2 ^ 64; omega,
      Or.inr ⟨hb, _, rfl, ((R3 hb hblt id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob13 view_post
  have sp13 : Sp m4 _ (.ptr hb (s.map.mask + 9) 0) s.map.mask := ⟨post4.1, post4.2.1⟩
  -- `live 15`, `span[index]` into it; `live 16`, `&entry.key` into it.
  obtain ⟨m5, st5, S5, -, sl15, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := k4) (b := 5) (i := 4) (x := 15)
    (ty := .ptr) S4 rfl rfl
  have R5 := (R3.trans Rd4).trans (Rd.of_low lo5)
  obtain ⟨m6, k6, R6, S6, h15, K6, Rd6, -⟩ := s_callv (P := program) (o := orc) (k := k4) (b := 5) (i := 5) (x := 15)
    (U := .ptr hb (s.map.mask + 9 + 8 * i) 0) S5 rfl
    (operands_cons (h14.tr (K4.trans K5) (by decide)).op
      (operands_cons (A.h5.tr (KA.trans (K4.trans K5)) (by decide)).op operands_nil))
    ffind_indexEntry (indexEntry_correct (.ptr _ 0 0) hb (s.map.mask + 9) 0 s.map.mask i)
    ⟨S5.inv.fresh, rfl, by omega, (ob13.tr K5 (by decide)).2.2.1.root.canRead 0, (sp13.tr K5 (by decide) ob13.1).1,
      (sp13.tr K5 (by decide) ob13.1).2, ((R5 hb hblt id).1 sto.own).1.1,
      by rw [((R5 hb hblt id).1 sto.own).2, sto.size]; omega⟩
    (fun r m' hp => LocateProof.index_post (by omega) hp) sl15 rfl
  obtain ⟨m7, st7, S7, -, sl16, K7, lo7⟩ := s_live_val (P := program) (o := orc) (k := k6) (b := 5) (i := 6) (x := 16)
    (ty := .ptr) S6 rfl rfl
  have R7 := (R5.trans Rd6).trans (Rd.of_low lo7)
  obtain ⟨m8, st8, S8, -, h16, K8, lo8⟩ := s_assign (P := program) (o := orc) (k := k6) (b := 5) (i := 7) S7 rfl sl16
    (rvalue_offset' (h15.tr K7 (by decide)).op (int_const ((0 : Nat) : Int))
      (offset_in (m := m7) 0 ((R7 hb hblt id).1 sto.own).1.1 (by rw [((R7 hb hblt id).1 sto.own).2, sto.size]; omega)))
    rfl
  have R8 := R7.trans (Rd.of_low lo8)
  -- `live 17`, `live 18`, `&17` into 18, `entriesMut()` into 17.
  obtain ⟨m9, st9, S9, -, ob17, K9, lo9⟩ := s_live_obj (P := program) (o := orc) (k := k6) (b := 5) (i := 8) (x := 17)
    S8 rfl rfl
  obtain ⟨m10, st10, S10, -, sl18, K10, lo10⟩ := s_live_val (P := program) (o := orc) (k := k6) (b := 5) (i := 9)
    (x := 18) (ty := .ptr) S9 rfl rfl
  have ob17 := ob17.tr K10 (by decide)
  obtain ⟨m11, st11, S11, -, h18, K11, lo11⟩ := s_assign (P := program) (o := orc) (k := k6) (b := 5) (i := 10) S10 rfl
    sl18 (rv_addr ob17.1) rfl
  have ob17 := ob17.tr K11 (by decide)
  have R11 := ((R8.trans (Rd.of_low lo9)).trans (Rd.of_low lo10)).trans (Rd.of_low lo11)
  have KB := KA.trans (K4.trans (K5.trans (K6.trans (K7.trans (K8.trans (K9.trans (K10.trans K11)))))))
  have c17 := (S11.lt ob17.1).1
  obtain ⟨m12, k12, R12, S12, post12, ob17, K12, Rd12, -, -⟩ := s_call_obj (P := program) (o := orc) (k := k6) (b := 5)
    (i := 11) S11 rfl (operands_cons h18.op (operands_cons (A.h0.tr KB (by decide)).op operands_nil)) ffind_entriesMut
    (entriesMut_correct (.ptr _ 0 0) pb off (.ptr hb (s.map.mask + 9) 0) s.map.mask)
    ⟨S11.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob17.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob17.2.2.2; omega, ((R11 pb plt id).1 A.map.own).1,
      by rw [((R11 pb plt id).1 A.map.own).2]; exact A.map.fits, by rw [(R11 pb plt id).2.1]; exact re,
      by rw [(R11 pb plt id).2.1]; exact A.map.mask, by show s.map.mask < 2 ^ 64; omega,
      Or.inr ⟨hb, _, rfl, ((R11 hb hblt id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob17 view_post
  have sp17 : Sp m12 _ (.ptr hb (s.map.mask + 9) 0) s.map.mask := ⟨post12.1, post12.2.1⟩
  -- `live 19`, `span[index]` into it; `live 20`, `&entry.value` into it.
  obtain ⟨m13, st13, S13, -, sl19, K13, lo13⟩ := s_live_val (P := program) (o := orc) (k := k12) (b := 5) (i := 12)
    (x := 19) (ty := .ptr) S12 rfl rfl
  have R13 := (R11.trans Rd12).trans (Rd.of_low lo13)
  obtain ⟨m14, k14, R14, S14, h19, K14, Rd14, -⟩ := s_callv (P := program) (o := orc) (k := k12) (b := 5) (i := 13)
    (x := 19) (U := .ptr hb (s.map.mask + 9 + 8 * i) 0) S13 rfl
    (operands_cons (h18.tr (K12.trans K13) (by decide)).op
      (operands_cons (A.h5.tr (KB.trans (K12.trans K13)) (by decide)).op operands_nil))
    ffind_indexEntry (indexEntry_correct (.ptr _ 0 0) hb (s.map.mask + 9) 0 s.map.mask i)
    ⟨S13.inv.fresh, rfl, by omega, (ob17.tr K13 (by decide)).2.2.1.root.canRead 0, (sp17.tr K13 (by decide) ob17.1).1,
      (sp17.tr K13 (by decide) ob17.1).2, ((R13 hb hblt id).1 sto.own).1.1,
      by rw [((R13 hb hblt id).1 sto.own).2, sto.size]; omega⟩
    (fun r m' hp => LocateProof.index_post (by omega) hp) sl19 rfl
  obtain ⟨m15, st15, S15, -, sl20, K15, lo15⟩ := s_live_val (P := program) (o := orc) (k := k14) (b := 5) (i := 14)
    (x := 20) (ty := .ptr) S14 rfl rfl
  have R15 := (R13.trans Rd14).trans (Rd.of_low lo15)
  obtain ⟨m16, st16, S16, -, h20, K16, lo16⟩ := s_assign (P := program) (o := orc) (k := k14) (b := 5) (i := 15) S15 rfl
    sl20 (rvalue_offset' (h19.tr K15 (by decide)).op (int_const ((4 : Nat) : Int))
      (offset_in (m := m15) 4 ((R15 hb hblt id).1 sto.own).1.1 (by rw [((R15 hb hblt id).1 sto.own).2, sto.size]; omega)))
    rfl
  have R16 := R15.trans (Rd.of_low lo16)
  -- `live 21`, `keep(key, value)` into it.
  obtain ⟨m17, st17, S17, -, sl21, K17, lo17⟩ := s_live_val (P := program) (o := orc) (k := k14) (b := 5) (i := 16)
    (x := 21) (ty := bool) S16 rfl rfl
  have R17 := R16.trans (Rd.of_low lo17)
  have KC := K12.trans (K13.trans (K14.trans (K15.trans (K16.trans K17))))
  obtain ⟨m18, k18, R18, S18, h21, K18, Rd18, -⟩ := s_callv (P := program) (o := orc) (k := k14) (b := 5) (i := 17)
    (x := 21) (U := .int (if decide (0 < v) then 1 else 0)) S17 rfl
    (operands_cons (h2.tr (KB.trans KC) (by decide)).op
      (operands_cons (h16.tr (K9.trans (K10.trans (K11.trans KC))) (by decide)).op
        (operands_cons (h20.tr K17 (by decide)).op operands_nil)))
    retain_finds.1 (keep_correct (.ptr c2 0 0) (.ptr hb (s.map.mask + 9 + 8 * i + 0) 0) (.ptr hb (s.map.mask + 9 + 8 * i + 4) 0) v)
    ⟨S17.inv.fresh, rfl, rfl, rfl, ((R17 hb hblt id).1 sto.own).1.root.canRead _,
      by rw [(R17 hb hblt id).2.1]; exact rkv.2⟩
    (fun r m' hp => by
      cases r with
      | ret w =>
        cases w with
        | some w => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
        | none => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) sl21 (by split <;> rfl)
  -- `live 22`, `== 0` into it.
  obtain ⟨m19, st19, S19, -, sl22, K19, lo19⟩ := s_live_val (P := program) (o := orc) (k := k18) (b := 5) (i := 18)
    (x := 22) (ty := bool) S18 rfl rfl
  obtain ⟨m20, st20, S20, -, h22, K20, lo20⟩ := s_assign (P := program) (o := orc) (k := k18) (b := 5) (i := 19) S19 rfl
    sl22 (rvalue_binop' (h21.tr K19 (by decide)).int (int_const 0) (eq1_eval _)) (by split <;> rfl)
  -- `dead 13`, `dead 17`, the branch.
  have KD := K18.trans (K19.trans K20)
  obtain ⟨m21, st21, S21, K21, lo21, -⟩ := s_dead' (P := program) (o := orc) (k := k18) (b := 5) (i := 20) (x := 13) S20
    rfl (ob13.tr (K5.trans (K6.trans (K7.trans (K8.trans (K9.trans (K10.trans (K11.trans (KC.trans KD)))))))) (by decide)).1
  obtain ⟨m22, st22, S22, K22, lo22, -⟩ := s_dead' (P := program) (o := orc) (k := k18) (b := 5) (i := 21) (x := 17) S21
    rfl (ob17.tr (K13.trans (K14.trans (K15.trans (K16.trans (K17.trans (KD.trans K21)))))) (by decide)).1
  have st23 := s_branch (P := program) (o := orc) (k := k18) (b := 5) (i := 22) rfl (h22.tr (K21.trans K22) (by decide))
  have R := (Reach.one st1).step st2 |>.step st3 |>.trans R4 |>.step st5 |>.trans R6 |>.step st7 |>.step st8 |>.step st9
    |>.step st10 |>.step st11 |>.trans R12 |>.step st13 |>.trans R14 |>.step st15 |>.step st16 |>.step st17 |>.trans R18
    |>.step st19 |>.step st20 |>.step st21 |>.step st22
  have KF := KB.trans (KC.trans (KD.trans (K21.trans K22)))
  refine ⟨m22, k18, _, ?_, A.mv S22 KF (by decide) (by decide) (by decide) (A.h5.tr KF (by decide)) A.le
    (((((R17.trans Rd18).trans (Rd.of_low lo19)).trans (Rd.of_low lo20)).trans (Rd.of_low lo21)).trans
      (Rd.of_low lo22)) (Reach.glob R)⟩
  have R := R.step st23
  by_cases hv : 0 < v <;> simpa [hv] using R

/-- Block 6, at a full slot whose value is not positive: `erase(index)`, the model's `erase` of the slot,
`++dropped`, to block 3. -/
theorem erase6 (A : At m0 pb off g st m L s i i d) (hi : i < st.map.mask) (hf : (s.map.control i).isFull = true)
    {key v : Int} (he : s.map.entries i = some (key, v)) (hv : ¬0 < v) :
    ∃ s' m' k' L', Reach program orc (St m k (F retainFn L 6 0)) (St m' k' (F retainFn L' 3 0)) ∧
      At m0 pb off g st m' L' s' i (i + 1) (d + 1) := by
  have hM : s.map.mask = st.map.mask := A.model.1
  have Mlt := A.map.locMaskLt
  have plt := A.low.1
  obtain ⟨n, out, mE, hpost, ha⟩ := call_rule (o := orc) (s := St m k (F retainFn L 6 0))
    (erase_correct pb off g s i) rfl rfl rfl (operands_cons A.h0.op (operands_cons A.h5.op operands_nil))
    retain_finds.2 ⟨⟨A.fs.inv.fresh, rfl, A.map⟩, by omega, hf⟩
  cases out with
  | trap => exact hpost.elim
  | unwind _ => exact hpost.elim
  | ret rv =>
  cases rv with
  | some _ => exact hpost.elim
  | none =>
  obtain ⟨s', empties, hmE, hmem, hmap, hsz, frE⟩ := hpost
  obtain ⟨kE, eE⟩ := ha.ret_ex
  have nsto : ∀ c, m0.next ≤ c → ¬Storage m pb off c := fun c le hs => by have := A.low.2.2 c (A.sto c hs); omega
  have S1 : FS retainFn (RS pb off) (Storage m0 pb off) m0 mE L :=
    ⟨A.fs.inv.call (frE.keeps.weaken (fun r hr => by simp at hr; subst hr; exact ⟨48, by simp, Nat.le_refl _⟩)
      fun b hb => A.sto b hb) frE.dead frE.fresh frE.next, A.fs.dist, A.fs.len⟩
  have K1 : Keep m mE L L [] := A.fs.keep fun c le lt => Same.of_keepsOut frE.keeps lt (nsto c le)
    (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; omega)
  -- `++dropped`.
  have h3 := A.h3.tr K1 (by decide)
  have dlt : d + 1 ≤ st.size := by have := A.size; omega
  have cap := A.cap
  obtain ⟨m2, st2, S2, -, h3', K2, lo2⟩ := s_assign (P := program) (o := orc) (k := kE) (b := 6) (i := 1) S1 rfl
    (h3.sl rfl) (rvalue_binop' h3.int (int_const 1) (VecInt.add_eval (a := d) (b := 1) (by omega) (by omega) (by omega)))
    (holds64 (by omega))
  have st3 := s_goto (P := program) (o := orc) (k := kE) (m := m2) (fn := retainFn) (L := L) (b := 6) (i := 2) (l := 3) rfl
  have R := (Reach.trans ⟨n, eE⟩ (Reach.one (s_resume_none (b := 6) (i := 0) rfl))).step st2
  have sp : ∀ c, c < m0.next → Same mE m2 c := fun c lt => Same.of_eq (lo2 c lt)
  have sto' : ∀ hb, Storage m2 pb off hb → Storage m0 pb off hb := fun hb hs =>
    A.sto hb (frE.same hb (hs.same (sp pb plt)))
  obtain ⟨c, hc⟩ := A.h2
  refine ⟨s', m2, kE, L, R.step st3, ⟨S2, A.h0.tr (K1.trans K2) (by decide), ⟨c, hc.tr (K1.trans K2) (by decide)⟩, h3',
    A.h5.tr (K1.trans K2) (by decide),
    hmE.same (sp pb plt) (sp g A.low.2.1) (fun hb hs => sp hb (A.low.2.2 hb (A.sto hb (frE.same hb hs))))
      (step_glob st2), hmem.trans A.memory, by have := A.size; omega, by rw [hmap]; exact A.model.erase hi he hv empties,
    A.le, sto', (Reach.glob R).trans A.glob, A.low, A.cap⟩⟩

/-- Block 3: `++index`, back to the head. -/
theorem tail3 (A : At m0 pb off g st m L s i (i + 1) d) (hi : i < st.map.mask) :
    ∃ m', Reach program orc (St m k (F retainFn L 3 0)) (St m' k (F retainFn L 1 0)) ∧
      At m0 pb off g st m' L s (i + 1) (i + 1) d := by
  have Mlt := A.map.locMaskLt
  have hM : s.map.mask = st.map.mask := A.model.1
  obtain ⟨m1, st1, S1, -, h5, K1, lo1⟩ := s_assign (P := program) (o := orc) (k := k) (b := 3) (i := 0) A.fs rfl
    (A.h5.sl rfl) (rvalue_binop' A.h5.int (int_const 1) (VecInt.add_eval (a := i) (b := 1) (by omega) (by omega) (by omega)))
    (holds64 (by omega))
  have st2 := s_goto (P := program) (o := orc) (k := k) (m := m1) (fn := retainFn) (L := L) (b := 3) (i := 1) (l := 1) rfl
  exact ⟨m1, (Reach.one st1).step st2, A.mv S1 K1 (by decide) (by decide) (by decide) h5 (by omega) (Rd.of_low lo1)
    (step_glob st1)⟩

/-! ## The loop -/

/-- `retain`'s loop, by induction on the slots left: from the head at `index`, it reaches the return (block 4)
with every slot dealt with. -/
theorem loop : ∀ fuel (s : MapState) i d m k L, i + fuel = st.map.mask → At m0 pb off g st m L s i i d →
    ∃ s' d' m' k' L', Reach program orc (St m k (F retainFn L 1 0)) (St m' k' (F retainFn L' 4 0)) ∧
      At m0 pb off g st m' L' s' st.map.mask st.map.mask d' := by
  intro fuel
  induction fuel with
  | zero =>
    intro s i d m k L hf A
    obtain ⟨m1, L1, R1, A1⟩ := head (orc := orc) (k := k) A
    rw [ite_eq_right (by omega)] at R1
    have e : i = st.map.mask := by omega
    subst e
    exact ⟨s, d, m1, k, L1, R1, A1⟩
  | succ fuel ih =>
    intro s i d m k L hf A
    have hi : i < st.map.mask := by omega
    obtain ⟨m1, L1, R1, A1⟩ := head (orc := orc) (k := k) A
    rw [ite_eq_left hi] at R1
    obtain ⟨m2, k2, L2, R2, A2⟩ := front (orc := orc) (k := k) A1 hi
    cases hf' : (s.map.control i).isFull with
    | false =>
      rw [hf'] at R2
      obtain ⟨m3, R3, A3⟩ := tail3 (orc := orc) (k := k2) (A2.next hi fun h => by rw [hf'] at h; cases h) hi
      obtain ⟨s', d', m', k', L', R', A'⟩ := ih s (i + 1) d m3 k2 L2 (by omega) A3
      exact ⟨s', d', m', k', L', R1.trans R2 |>.trans R3 |>.trans R', A'⟩
    | true =>
      rw [hf'] at R2
      have hM : s.map.mask = st.map.mask := A2.model.1
      obtain ⟨⟨key, v⟩, he⟩ := Option.isSome_iff_exists.1 (A2.map.inv.2.2.2 i (by omega) hf')
      obtain ⟨m3, k3, L3, R3, A3⟩ := mid (orc := orc) (k := k2) A2 hi he
      by_cases hv : 0 < v
      · rw [ite_eq_left hv] at R3
        obtain ⟨m4, R4, A4⟩ := tail3 (orc := orc) (k := k3) (A3.next hi fun _ => ⟨key, v, he, hv⟩) hi
        obtain ⟨s', d', m', k', L', R', A'⟩ := ih s (i + 1) d m4 k3 L3 (by omega) A4
        exact ⟨s', d', m', k', L', R1.trans R2 |>.trans R3 |>.trans R4 |>.trans R', A'⟩
      · rw [ite_eq_right hv] at R3
        obtain ⟨s4, m4, k4, L4, R4, A4⟩ := erase6 (orc := orc) (k := k3) A3 hi hf' he hv
        obtain ⟨m5, R5, A5⟩ := tail3 (orc := orc) (k := k4) A4 hi
        obtain ⟨s', d', m', k', L', R', A'⟩ := ih s4 (i + 1) (d + 1) m5 k4 L4 (by omega) A5
        exact ⟨s', d', m', k', L', R1.trans R2 |>.trans R3 |>.trans R4 |>.trans R5 |>.trans R', A'⟩

end Loop

/-! ## `retain(keep)` -/

/-- `retain(keep)`: it returns how many entries it erased, `dropped`; the `Map` holds the entries it held whose
value is positive, `dropped` fewer, with the mask it had, a slot holding only the entry it held; only the
`Map` and its storage change, and the storage is the one it had. It neither traps nor throws. -/
def RetainPost (pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => ∃ (st' : MapState) (dropped : Nat), r = .int dropped ∧ MapAt m' pb off g st' ∧ st'.memory = st.memory ∧
      st'.size + dropped = st.size ∧ (∀ k w, st'.map.Holds k w ↔ st.map.Holds k w ∧ 0 < w) ∧
      st'.map.mask = st.map.mask ∧ (∀ i < st.map.mask, ∀ e, st'.map.entries i = some e → st.map.entries i = some e) ∧
      MapFrame m m' pb off
  | _, _ => False

/-- `retain(keep)` over the lowered program, from the `Map` and `this` alone: `RetainPost`. -/
theorem retain_correct (pb off g : Nat) (st : MapState) :
    Triple program retainFn (MapPre pb off g st []) (RetainPost pb off g st) := by
  intro orc m vs kk ⟨fresh, hvs, hm⟩
  subst hvs
  have plt := own_lt hm.own fresh
  have glt := own_lt hm.global.2.1 fresh
  have hstoR : ∀ hb, Storage m pb off hb → hb < m.next := fun hb hs => hm.storage_lt fresh hs
  have acc : retainFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, retainFn, MemTy.admits]
  rw [enter_call kk acc]
  show Fin program orc (St _ kk (F retainFn _ 0 0)) _
  generalize hvs : [Value.ptr pb off 0] = vs at *
  have S0 : FS retainFn (RS pb off) (Storage m pb off) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has retainFn _ _ 0 (.ptr pb off 0) := has_param (f := retainFn) (m := m) (vs := vs) (i := 0) (ty := .ptr)
    rfl (by rw [← hvs]; rfl) rfl
  have lo0 : ∀ c, c < m.next → (m.allocLocals retainFn.locals vs).1.blocks c = m.blocks c := fun c lt => enter_low lt
  have gE : (m.allocLocals retainFn.locals vs).1.globals = m.globals := bits_globals_allocLocals _ _
  -- Block 0: `&keep`, `dropped = 0`, `index = 0`.
  obtain ⟨m1, st1, S1, -, l1, -, -, K1, lo1⟩ := s_live (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 1)
    (t := .obj 1) S0 rfl rfl
  obtain ⟨m2, st2, S2, -, sl2, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 1) (x := 2)
    (ty := .ptr) S1 rfl rfl
  obtain ⟨m3, st3, S3, -, h2, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 2) S2 rfl sl2
    (rv_addr (((K2 1 (by decide)).1).trans l1)) rfl
  obtain ⟨m4, st4, S4, -, sl3, K4, lo4⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 3) (x := 3)
    (ty := u64) S3 rfl rfl
  obtain ⟨m5, st5, S5, -, sl4, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 4) (x := 4)
    (ty := u64) S4 rfl rfl
  obtain ⟨m6, st6, S6, -, h4, K6, lo6⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 5) S5 rfl sl4
    (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  obtain ⟨m7, st7, S7, -, h3, K7, lo7⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 6) S6 rfl
    (sl3.tr (K5.trans K6) (by decide)) (rvalue_use h4.op) (by decide)
  obtain ⟨m8, st8, S8, -, sl5, K8, lo8⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 7) (x := 5)
    (ty := u64) S7 rfl rfl
  obtain ⟨m9, st9, S9, -, sl6, K9, lo9⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 8) (x := 6)
    (ty := u64) S8 rfl rfl
  obtain ⟨m10, st10, S10, -, h6, K10, lo10⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 9) S9 rfl sl6
    (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  obtain ⟨m11, st11, S11, -, h5, K11, lo11⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 10) S10 rfl
    (sl5.tr (K9.trans K10) (by decide)) (rvalue_use h6.op) (by decide)
  have R := (Reach.one st1).step st2 |>.step st3 |>.step st4 |>.step st5 |>.step st6 |>.step st7 |>.step st8 |>.step st9
    |>.step st10 |>.step st11
  have RD : Rd m.next m m11 := (Rd.of_low lo0).trans (Rd.of_low lo1) |>.trans (Rd.of_low lo2) |>.trans (Rd.of_low lo3)
    |>.trans (Rd.of_low lo4) |>.trans (Rd.of_low lo5) |>.trans (Rd.of_low lo6) |>.trans (Rd.of_low lo7)
    |>.trans (Rd.of_low lo8) |>.trans (Rd.of_low lo9) |>.trans (Rd.of_low lo10) |>.trans (Rd.of_low lo11)
  have gl : m11.globals = m.globals := (Reach.glob R).trans gE
  have KD := K8.trans (K9.trans (K10.trans K11))
  have KC := K4.trans (K5.trans (K6.trans (K7.trans KD)))
  have A0 : At m pb off g st m11 _ st 0 0 0 :=
    ⟨S11, h0.tr (K1.trans (K2.trans (K3.trans KC))) (by decide), ⟨_, h2.tr KC (by decide)⟩, h3.tr KD (by decide), h5,
      hm.same (RD pb plt id) (RD g glt id) (fun hb hs => RD hb (hstoR hb hs) id) gl, rfl, rfl, retained_refl _,
      Nat.zero_le _, fun hb hs => hs.same (RD pb plt id), gl, ⟨plt, glt, hstoR⟩,
      by rw [hm.count]; exact countBelow_le _ _⟩
  -- The loop.
  obtain ⟨s', d', mL, kL, LL, RL, AL⟩ := loop (orc := orc) st.map.mask st 0 0 m11 kk _ (by omega) A0
  -- Block 4: `return dropped`.
  have stR := s_ret (P := program) (o := orc) (k := kL) (b := 4) (i := 0) rfl AL.h3
  obtain ⟨kF, freshF, deadF, nextF⟩ := AL.fs.inv.release (fr := F retainFn LL 4 0) rfl
  refine (((R.step (s_goto (b := 0) (i := 11) (l := 1) rfl)).trans RL).step stR).done (r := .ret (some _)) ⟨rfl, rfl⟩ ?_
  have RLo : ∀ c, c < m.next → (mL.release (F retainFn LL 4 0)).blocks c = mL.blocks c := fun c lt =>
    release_low AL.fs.inv.above lt
  refine ⟨s', d', rfl, AL.map.same (Same.of_eq (RLo pb plt)) (Same.of_eq (RLo g glt))
      (fun hb hs => Same.of_eq (RLo hb (AL.low.2.2 hb (AL.sto hb hs)))) rfl, AL.memory, AL.size,
    AL.model.holds AL.map.inv, AL.model.1, fun i hi e he => (AL.model.2 i hi).1 e he,
    ⟨kF, freshF, deadF, nextF, fun hb hs => AL.sto hb (hs.same (Same.of_eq (RLo pb plt)))⟩⟩

/-- `retain` never reaches undefined behavior, at any fuel. -/
theorem retain_not_ub {pb off g : Nat} {st : MapState} {m : Mem} {vs : List Value} (h : MapPre pb off g st [] m vs)
    (orc : Oracle) (n : Nat) : ∀ j, (program.run orc j (retainFn.call m vs n)).status ≠ .ub :=
  (retain_correct pb off g st).no_ub orc n h

end TbcHeap.Lowered.MapRetain
