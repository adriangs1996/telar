import TbcHeap.VecRead
import TbcHeap.VecEdit
import TbcHeap.MapSpec
import TbcHeap.StringSize

/-!
# `Vec<int>::retain<KeepPositive>`, as lowered

`retain(keep)` of `ds::Vec<int, SystemAllocator>` with the fixture's predicate `KeepPositive` (`value > 0`), as
`TbcHeap/Lowered/DsInt.lean` holds it, against `TbcDs.Vec.retain (fun x => decide (0 < x))` and its `retain_rep`:
a loop over the values that reads each through `view()[index]`, asks the predicate, and moves a kept one down
through `viewMut()[kept] = *tbc::raw(&viewMut()[index])` when it is behind, then `truncate(kept)`. It keeps
the positive values in order, in the same storage, allocates nothing, returns how many it dropped, and
neither traps nor throws. The loop is proven by induction on the values left, each run of its body one step
of the model's `retainFrom`, the `Vec` at each step modeled by the storage the model has reached.

The libc++ leaves `span<const int>::operator[]` and `span<int>::operator[]` (with `size()`) are proven here
from `MapLeaf.lean`'s generic span kit.
-/

namespace TbcHeap.Lowered.VecRetain

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.VecInt
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (SpanSizePre ViewSizePost)
open TbcHeap.Flow
open TbcHeap.Lowered.StringSize (liveE_val liveE_obj liveE_assign liveE_call stepE_dead)
open TbcHeap.Lowered.VecRead (ViewPre ViewPost)
open TbcHeap.Lowered.MapInt (LeafSizeShapePost leaf_size_core leaf_size_view leaf_index_weaken leaf_index_core)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## The spans' `operator[]`

`MapLeaf.lean`'s kit (`leaf_size_core`, `leaf_index_core`), at the functions of `span<const int>` and
`span<int>`. -/

private theorem leaf_sizeShape3 (P : Program) : ∀ r n, Triple P sizeFn_3 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core P sizeFn_3 rfl rfl rfl
private theorem leaf_sizeShape5 (P : Program) : ∀ r n, Triple P sizeFn_5 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core P sizeFn_5 rfl rfl rfl

/-- `std::span<const int>::size()`: the size, only loading. -/
theorem spanSizeConstInt_correct (P : Program) (r : Value) (n : Nat) :
    Triple P sizeFn_3 (SpanSizePre r n) (ViewSizePost n) :=
  leaf_size_view (leaf_sizeShape3 P r n)

/-- `std::span<int>::size()`: the size, only loading. -/
theorem spanSizeInt_correct (P : Program) (r : Value) (n : Nat) :
    Triple P sizeFn_5 (SpanSizePre r n) (ViewSizePost n) :=
  leaf_size_view (leaf_sizeShape5 P r n)

/-- `std::span<const int>::operator[](i)`: the address of element `i`, 4 bytes each, or a trap past the size;
it only loads. -/
theorem indexConstInt_correct (P : Program) (found : P.find sizeFn_3.name = some sizeFn_3) (r : Value) (b o : Nat)
    (tg : Tag) (n i : Nat) : Triple P operator__Fn_3 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i) :=
  leaf_index_weaken <| leaf_index_core P operator__Fn_3.name operator__Fn_3.display sizeFn_3.name 4 sizeFn_3 found
    (leaf_sizeShape3 P) r b o tg n i

/-- `std::span<int>::operator[](i)`: the address of element `i`, 4 bytes each, or a trap past the size; it
only loads. -/
theorem indexInt_correct (P : Program) (found : P.find sizeFn_5.name = some sizeFn_5) (r : Value) (b o : Nat)
    (tg : Tag) (n i : Nat) : Triple P operator__Fn_4 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i) :=
  leaf_index_weaken <| leaf_index_core P operator__Fn_4.name operator__Fn_4.display sizeFn_5.name 4 sizeFn_5 found
    (leaf_sizeShape5 P) r b o tg n i

/-! ## `KeepPositive::operator()` -/

/-- An `int` that reads is a value of its type, so `wrap` keeps it. -/
theorem wrap32_of_read {m : Mem} {p : Value} {x : Int} (h : m.read p i32 = some (.int x)) :
    (⟨32, true⟩ : IntTy).wrap x = x := by
  have hh := read_holds h
  simp only [IntTy.holds, ite_true, Bool.and_eq_true, decide_eq_true_eq] at hh
  simp only [IntTy.wrap, ite_true]
  rw [Int.bmod_def]; split <;> omega

/-- What `operator()(const int& value)` needs: a fresh memory, `this`, a pointer the call does not read
through, and `value` an `int` it may read. -/
def KeepPre (q p : Value) (x : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [q, p] ∧ MemTy.ptr.admits q = true ∧ m.CanRead p ∧ m.read p i32 = some (.int x)

/-- It returns `value > 0`, as `TbcDs`'s predicate `decide (0 < x)` says, a `bool`, and only loads. -/
def KeepPost (x : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int (if decide (0 < x) then 1 else 0) ∧ Loads m m'
  | _, _ => False

theorem keep_correct (P : Program) (q p : Value) (x : Int) : Triple P operatorFn (KeepPre q p x) (KeepPost x) := by
  intro orc m vs k ⟨fresh, hvs, aq, can, rd⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  have blt : b < m.next := fresh.lt_of_canRead can
  have acc : operatorFn.accepts [q, .ptr b off t] = true := by
    cases q <;> simp_all [Func.accepts, operatorFn, MemTy.admits]
  have v1 : Val (m.allocLocals operatorFn.locals [q, .ptr b off t]).1 (F operatorFn (List.range' m.next 3) 0 0) 1
      (m.next + 1) .ptr (.ptr b off t) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals operatorFn.locals [q, .ptr b off t]).1 (List.range' m.next 3) :=
    Inv.enter fresh
  have low0 : (m.allocLocals operatorFn.locals [q, .ptr b off t]).1.blocks b = m.blocks b := enter_low blt
  have nextE : (m.allocLocals operatorFn.locals [q, .ptr b off t]).1.next = m.next + 3 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F operatorFn (List.range' m.next 3) 0 0)) (KeepPost x m _)
  generalize (m.allocLocals operatorFn.locals [q, .ptr b off t]).1 = mE at v1 I0 low0 nextE ⊢
  -- `live 2`.
  obtain ⟨m1, st1, s2, I1, n1, e1, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := operatorFn) (b := 0) (i := 0)
    (x := 2) (ty := bool) (b0 := m.next + 2) I0 rfl (by rw [List.getElem?_range' (by decide), Nat.one_mul]) rfl
  have hn0 := I0.next
  have v11 : Val m1 (F operatorFn ((List.range' m.next 3).set 2 mE.next) 0 1) 1 (m.next + 1) .ptr (.ptr b off t) :=
    vmv v1 (List.getElem?_set_ne (by decide)) (e1 _ (by omega) (by omega))
  have lb : m1.blocks b = m.blocks b := by rw [e1 _ (by omega) (by omega), low0]
  -- `0 < value` into it.
  obtain ⟨m2, op2, hl2, -, nx2, -, oth2⟩ := operand_field (k := 0) v11.loc v11.own v11.read
    (canRead_of_block_eq lb can) (by rw [read_of_block_eq lb, Nat.add_zero]; exact rd)
  have I2 := I1.load hl2
  obtain ⟨m3, hw3, v23, o3, n3, f3, a3⟩ := (s2.of_load hl2).store (v := .int (if decide (0 < x) then 1 else 0))
    (by split <;> rfl)
  have ev : (TbcCore.BinOp.eval .lt ⟨32, true⟩ 0 x) = .ok (if decide (0 < x) then 1 else 0) := by
    have w0 : (⟨32, true⟩ : IntTy).wrap 0 = 0 := by decide
    simp only [TbcCore.BinOp.eval, wrap32_of_read rd, w0]; simp
  have st2 : P.step orc (St m1 k (F operatorFn ((List.range' m.next 3).set 2 mE.next) 0 1)) =
      St m3 k (F operatorFn ((List.range' m.next 3).set 2 mE.next) 0 2) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (int_const 0) (int_of_operand op2) ev) hw3)
  have I3 : Inv [] (fun _ => False) m m3 ((List.range' m.next 3).set 2 mE.next) :=
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
  have st3 : P.step orc (St m3 k (F operatorFn ((List.range' m.next 3).set 2 mE.next) 0 2)) =
      { mem := m3.release (F operatorFn ((List.range' m.next 3).set 2 mE.next) 0 2), made := k, stack := [],
        status := .ret (some (.int (if decide (0 < x) then 1 else 0))) } :=
    step_ret' rfl v23.next.operand
  obtain ⟨KF, freshF, deadF, nextF⟩ := I3.release (fr := F operatorFn ((List.range' m.next 3).set 2 mE.next) 0 2) rfl
  exact ((Reach.one st1).step st2 |>.step st3).done (r := .ret (some _)) ⟨rfl, rfl⟩
    ⟨rfl, Loads.of_all KF.all freshF nextF deadF⟩

/-! ## The loop's state -/

/-- The locals the loop's body lives again lie past `this`, apart from the blocks of `&keep`, `kept` and
`index`. -/
def Locs (N : Nat) (L : List Nat) : Prop :=
  ∀ x, 7 ≤ x → x < 24 → ∃ c, L[x]? = some c ∧ N < c ∧ c ≠ N + 25 ∧ c ≠ N + 26 ∧ c ≠ N + 28

theorem Locs.set {N : Nat} {L : List Nat} (h : Locs N L) {x n : Nat} (hn : N + 28 < n) : Locs N (L.set x n) := by
  intro y h1 h2
  obtain ⟨c, hc, lt⟩ := h y h1 h2
  rw [List.getElem?_set]
  split
  · have : y < L.length := by
      rcases Nat.lt_or_ge y L.length with l | g
      · exact l
      · rw [List.getElem?_eq_none g] at hc; cases hc
    rename_i hxy; subst hxy
    exact ⟨n, by simp [this], by omega, by omega, by omega, by omega⟩
  · exact ⟨c, hc, lt⟩

/-- What `retain` may write below its frame: `size_`, and the storage. -/
abbrev RS (pb off : Nat) : List (Value × Nat) := [(.ptr pb (off + 16) 0, 8)]

/-- A `Vec` across a call that keeps its block and its storage. -/
theorem vecAt_keepsOut {N : Nat} {m m' : Mem} {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {own : Nat → Prop}
    (h : VecAt m pb off v l) (k : KeepsOut N m m' [] own) (lt : pb < N) (no : ¬own pb)
    (hh : ∀ hb, Owns m pb off hb → hb < N ∧ ¬own hb) : VecAt m' pb off v l :=
  h.of_reads (fun o ty _ => k.read pb _ 0 ty lt no (by simp)) (fun n r => k.root pb n lt no r)
    fun hb ow _ ha => ha.of_keepsOut k (hh hb ow).1 (hh hb ow).2 (by simp)

/-- The loop's state at `m`, its locals `L`, a frame entered from `m0`: what it wrote below `m0.next` lies in
`size_` and the storage; `this`, `&keep`, `kept` and `index` in their blocks; the `Vec` modeled by the
storage `raw` the model's `retainFrom` reached, of its size, in the storage it had. -/
structure At (m0 m : Mem) (L : List Nat) (pb off : Nat) (raw : TbcDs.Raw Int) (size kept index : Nat) : Prop where
  inv : Inv (RS pb off) (Owns m0 pb off) m0 m L
  v0 : Val m (F retainFn L 1 0) 0 m0.next .ptr (.ptr pb off 0)
  v2 : Val m (F retainFn L 1 0) 2 (m0.next + 25) .ptr (.ptr (m0.next + 24) 0 0)
  v3 : Val m (F retainFn L 1 0) 3 (m0.next + 26) u64 (.int kept)
  v5 : Val m (F retainFn L 1 0) 5 (m0.next + 28) u64 (.int index)
  locs : Locs m0.next L
  vec : ∃ lr, VecAt m pb off ⟨raw, size⟩ lr
  owns : ∀ hb, Owns m pb off hb → Owns m0 pb off hb
  far : m0.next + 30 ≤ m.next
  low : pb < m0.next ∧ ∀ hb, Owns m0 pb off hb → hb < m0.next

/-- The state across a step that keeps the `Vec`'s blocks and the four locals'. -/
theorem At.mv {m0 m m' : Mem} {L L' : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int} {size kept index : Nat}
    {own : Nat → Prop} (A : At m0 m L pb off raw size kept index) (I : Inv (RS pb off) (Owns m0 pb off) m0 m' L')
    (hL : ∀ y, (y = 0 ∨ y = 2 ∨ y = 3 ∨ y = 5) → L'[y]? = L[y]?) (locs : Locs m0.next L') (nx : m.next ≤ m'.next)
    (k : KeepsOut (m0.next + 29) m m' [] own)
    (no : ∀ c, own c → m0.next < c ∧ c ≠ m0.next + 25 ∧ c ≠ m0.next + 26 ∧ c ≠ m0.next + 28) :
    At m0 m' L' pb off raw size kept index := by
  have nb : ∀ c, c < m0.next → ¬own c := fun c lt o => by have := (no c o).1; omega
  obtain ⟨lr, h⟩ := A.vec
  have hh : ∀ hb, Owns m pb off hb → hb < m0.next + 29 ∧ ¬own hb := fun hb ow =>
    have := A.low.2 hb (A.owns hb ow); ⟨by omega, nb hb this⟩
  refine ⟨I, vmvO A.v0 (hL 0 (by simp)) k (by omega) (fun o => by have := (no _ o).1; omega),
    vmvO A.v2 (hL 2 (by simp)) k (by omega) (fun o => (no _ o).2.1 rfl),
    vmvO A.v3 (hL 3 (by simp)) k (by omega) (fun o => (no _ o).2.2.1 rfl),
    vmvO A.v5 (hL 5 (by simp)) k (by omega) (fun o => (no _ o).2.2.2 rfl), locs,
    ⟨lr, vecAt_keepsOut h k (by have := A.low.1; omega) (nb _ A.low.1) hh⟩, fun hb ow => A.owns hb ?_,
    by have := A.far; omega, A.low⟩
  unfold Owns at ow ⊢
  rw [← k.read pb _ 0 _ (by have := A.low.1; omega) (nb _ A.low.1) (by simp)]
  exact ow

/-! ## The loop's head: `index < size_` -/

theorem head {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int}
    {size kept index : Nat} (A : At m0 m L pb off raw size kept index) (hi : index ≤ size) :
    ∃ m' L', Reach P o (St m k (F retainFn L 1 0)) (St m' k (F retainFn L' (if index < size then 2 else 4) 0)) ∧
      At m0 m' L' pb off raw size kept index := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨sle, clt⟩ := h.size_lt
  have szlt : size < 2 ^ 61 := Nat.lt_of_le_of_lt sle clt
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨c7, l7, g7⟩ := A.locs 7 (by decide) (by decide)
  have far := A.far
  have plt := A.low.1
  have b7 := A.inv.below _ (List.mem_of_getElem? l7)
  -- `live 7`.
  obtain ⟨m1, st1, s7, I1, n1, e1, lk⟩ := live_val (P := P) (o := o) (k := k) (fn := retainFn) (b := 1) (i := 0)
    (x := 7) (ty := bool) A.inv rfl l7 rfl
  have v01 : Val m1 (F retainFn (L.set 7 m.next) 1 1) 0 m0.next .ptr (.ptr pb off 0) :=
    vmv A.v0 (List.getElem?_set_ne (by decide)) (e1 _ (by omega) (by omega))
  have v51 : Val m1 (F retainFn (L.set 7 m.next) 1 1) 5 (m0.next + 28) u64 (.int index) :=
    vmv A.v5 (List.getElem?_set_ne (by decide)) (e1 _ (by omega) (by omega))
  have root1 : m1.Root pb n := Mem.Root.of_block_eq (e1 _ (by omega) (by omega)) root
  -- `index < size_` into it.
  obtain ⟨m2, op2, hl2, -, nx2, -, oth2⟩ := operand_field (k := 16) v01.loc v01.own v01.read (root1.canRead off)
    (by rw [read_of_block_eq (e1 _ (by omega) (by omega))]; exact h.size)
  obtain ⟨m3, hw3, v73, o3, n3, f3, a3⟩ := (s7.of_load hl2).store (v := .int (if index < size then 1 else 0))
    (by split <;> rfl)
  have st2 : P.step o (St m1 k (F retainFn (L.set 7 m.next) 1 1)) = St m3 k (F retainFn (L.set 7 m.next) 1 2) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' v51.int (int_of_operand op2) (lt_eval (by omega) (by omega))) hw3)
  have I2 := I1.load hl2
  have I3 : Inv (RS pb off) (Owns m0 pb off) m0 m3 (L.set 7 m.next) :=
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm)
  have k3 : KeepsOut (m0.next + 29) m m3 [] (· = c7) :=
    (((lk []).mono (by omega)).trans (KeepsOut.of_all fun _ _ => Keeps.of_load hl2)).trans
      (KeepsOut.of_eq fun c lt => o3 c (by omega))
  have A3 : At m0 m3 (L.set 7 m.next) pb off raw size kept index :=
    A.mv I3 (fun y hy => List.getElem?_set_ne (by omega)) (A.locs.set (by omega)) (by omega) k3
      (fun c e => by subst e; exact g7)
  have v73' : Val m3 (F retainFn (L.set 7 m.next) 1 2) 7 m.next bool (.int (if decide (index < size) then 1 else 0)) := by
    simpa using v73.next
  have st3 := branch_step (P := P) (o := o) (k := k) (yes := 2) (no := 4) v73' rfl
  refine ⟨m3, L.set 7 m.next, ((Reach.one st1).step st2).step st3 |> fun R => ?_, A3⟩
  by_cases hlt : index < size
  · simpa [hlt] using R
  · simpa [hlt] using R

theorem owns_eq {m : Mem} {pb off a b : Nat} (h1 : Owns m pb off a) (h2 : Owns m pb off b) : a = b := by
  unfold Owns at h1 h2; rw [h1] at h2; cases h2; rfl

/-- With some capacity, the storage is a heap block, the one the `Vec` owned at the frame's entry. -/
theorem At.heap {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int} {size kept index : Nat}
    (A : At m0 m L pb off raw size kept index) (hc : 0 < raw.cap) :
    ∃ hb, Owns m0 pb off hb ∧ Owns m pb off hb ∧ HeapArr m hb raw ∧ hb ≠ pb ∧ hb < m0.next := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨it, ri, hi⟩ := h.items
  rcases hi with ⟨-, c0⟩ | ⟨hb, rfl, ne, ha⟩
  · simp only at c0; omega
  · exact ⟨hb, A.owns hb ri, ri, ha, ne, A.low.2 hb (A.owns hb ri)⟩

theorem set_ne {L : List Nat} {x y n : Nat} (h : 7 ≤ x) (hy : y = 0 ∨ y = 2 ∨ y = 3 ∨ y = 5) :
    (L.set x n)[y]? = L[y]? := List.getElem?_set_ne (by omega)

/-! ## The loop's body, up to the predicate's answer -/

theorem eq1_eval (c : Bool) :
    TbcCore.BinOp.eval .eq ⟨1, false⟩ (if c then 1 else 0) 0 = .ok (if (!c) then 1 else 0) := by
  cases c <;> rfl

set_option maxHeartbeats 4000000 in
/-- From the body's start: `view()[index]`, the predicate on it, to block 5 when it keeps the value, else 3. -/
theorem front {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int}
    {size kept index : Nat}
    (found_v : P.find viewFn.name = some viewFn)
    (spec_v : ∀ r pb off v l, Triple P viewFn (ViewPre r pb off v l) (ViewPost r pb off v l))
    (found_ic : P.find operator__Fn_3.name = some operator__Fn_3)
    (spec_ic : ∀ r b o tg n i, Triple P operator__Fn_3 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i))
    (found_kp : P.find operatorFn.name = some operatorFn)
    (A : At m0 m L pb off raw size kept index) (hlt : index < size) :
    ∃ x m' k' L', raw.read index = .ok x ∧
      Reach P o (St m k (F retainFn L 2 0)) (St m' k' (F retainFn L' (if decide (0 < x) then 5 else 3) 0)) ∧
      At m0 m' L' pb off raw size kept index := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨sle, clt⟩ := h.size_lt
  have szlt : size < 2 ^ 61 := Nat.lt_of_le_of_lt sle clt
  have rep := h.rep
  obtain ⟨hs, hcap, hsl⟩ := rep
  simp only at hs hcap hsl
  obtain ⟨hb, ow0, ow, ha, hne, hblt⟩ := A.heap (by omega)
  have hx : raw.slot index = some lr[index] := by rw [hsl index]; exact List.getElem?_eq_getElem (by omega)
  generalize lr[index] = x at hx
  have rd := (ha.slot index x (by omega) hx).1
  have far := A.far
  have plt := A.low.1
  obtain ⟨c8, l8, g8⟩ := A.locs 8 (by decide) (by decide)
  obtain ⟨c9, l9, g9⟩ := A.locs 9 (by decide) (by decide)
  obtain ⟨c10, l10, g10⟩ := A.locs 10 (by decide) (by decide)
  obtain ⟨c11, l11, g11⟩ := A.locs 11 (by decide) (by decide)
  obtain ⟨c12, l12, g12⟩ := A.locs 12 (by decide) (by decide)
  have b8 := A.inv.below _ (List.mem_of_getElem? l8)
  have b9 := A.inv.below _ (List.mem_of_getElem? l9)
  have b10 := A.inv.below _ (List.mem_of_getElem? l10)
  have b11 := A.inv.below _ (List.mem_of_getElem? l11)
  have b12 := A.inv.below _ (List.mem_of_getElem? l12)
  -- `live 8`, the span.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1, KO1⟩ := liveE_obj (P := P) (o := o) (k := k) (fn := retainFn) (b := 2)
    (i := 0) (E := []) A.inv rfl l8 rfl
  have A1 : At m0 m1 (L.set 8 m.next) pb off raw size kept index := by
    exact A.mv (L' := L.set 8 m.next) I1 (fun y hy => set_ne (by decide) hy) (A.locs.set (by omega)) (by omega) ((KO1 []).mono (by omega))
      (fun c e => by subst e; exact g8)
  generalize hL1 : L.set 8 m.next = L1 at st1 I1 A1
  have l81 : L1[8]? = some m.next := by
    rw [← hL1]; exact List.getElem?_set_self (Nat.lt_of_not_le fun le => by rw [List.getElem?_eq_none le] at l8; cases l8)
  -- `live 9`, `&span` into it.
  obtain ⟨m2, R2, v9, I2, n2, e2, KO2⟩ := liveE_assign (P := P) (o := o) (k := k) (fn := retainFn) (b := 2) (i := 1)
    (E := []) (x := 9) (ty := .ptr) (rv := .use (.addr 8)) (v := .ptr m.next 0 0) A1.inv rfl
    (by rw [← hL1, List.getElem?_set_ne (by decide)]; exact l9) rfl rfl
    (fun m' _ => by
      have : (L1.set 9 m1.next)[8]? = some m.next := by rw [List.getElem?_set_ne (by decide), l81]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  have A2 : At m0 m2 (L1.set 9 m1.next) pb off raw size kept index :=
    A1.mv (L' := L1.set 9 m1.next) I2 (fun y hy => set_ne (by decide) hy) (A1.locs.set (by omega)) (by omega)
      (KO2.mono (by omega)) (fun c e => by subst e; exact g9)
  generalize hL2 : L1.set 9 m1.next = L2 at R2 v9 I2 A2
  have own2 : m2.Own m.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own1
  have size2 : (m2.blocks m.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  obtain ⟨lr2, h2⟩ := A2.vec
  -- `view()` into the span.
  have hn2 := I2.next
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := o) (s := St m2 k (F retainFn L2 2 3))
    (spec_v (.ptr m.next 0 0) pb off ⟨raw, size⟩ lr2) rfl rfl rfl
    (by simp only [Mem.operands, v9.operand, (A2.v0.retarget (fr' := F retainFn L2 2 3) rfl rfl).operand, Res.ok_bind,
      Res.pure_eq])
    found_v
    ⟨I2.fresh, rfl, h2, m.next, 0, 16, rfl, by rw [← size2]; exact own2.root, by omega, by omega,
      fun hb' ow' => by have := A2.low.2 hb' (A2.owns hb' ow'); omega⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨it, ri, rp3, rn3, h3, W3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have ow2 : Owns m2 pb off hb := by
    obtain ⟨hb2, ow02, ow22, -⟩ := A2.heap (by omega)
    rw [owns_eq ow0 ow02]; exact ow22
  have hit : it = .ptr hb 0 0 := by unfold Owns at ow2; rw [ow2] at ri; cases ri; rfl
  subst hit
  have K3 : KeepsAll m0.next m2 m3 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W3.keeps.mono hn2) fun _ _ _ e => by cases e; omega
  have I3 : Inv (RS pb off) (Owns m0 pb off) m0 m3 L2 :=
    I2.call' (KeepsOut.of_all K3) (fun b lt d => W3.keeps.dead b lt d) W3.dead W3.fresh W3.next
  have A3 : At m0 m3 L2 pb off raw size kept index :=
    A2.mv I3 (fun y _ => rfl) A2.locs W3.next
      (KeepsOut.of_keeps_in (own := (· = m.next)) (W3.keeps.mono (by omega)) fun _ _ _ e => by cases e; rfl)
      (fun c e => by subst e; omega)
  have R3 : Reach P o (St m2 k (F retainFn L2 2 3)) (St m3 k3 (F retainFn L2 2 4)) := Reach.step ⟨n3, hs3⟩ (step_resume rfl)
  have v93 : Val m3 (F retainFn L2 2 4) 9 m1.next .ptr (.ptr m.next 0 0) :=
    (v9.of_keeps W3.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have hn3 := I3.next
  have w3n := W3.next
  have far3 := A3.far
  -- `live 10`, `span[index]` into it.
  obtain ⟨hb3, -, ow3, ha3', -⟩ := A3.heap (by omega)
  have e3 : hb3 = hb := owns_eq (A3.owns hb3 ow3) ow0
  rw [e3] at ha3'
  have L2_10 : L2[10]? = some c10 := by rw [← hL2, ← hL1, List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)]; exact l10
  obtain ⟨m4, k4, R4, v10, I4, KO4, lt4⟩ := liveE_call (P := P) (o := o) (k := k3) (fn := retainFn) (b := 2) (i := 4)
    (E := []) (x := 10) (ty := .ptr) (U := .ptr hb (0 + 4 * index) 0) (vs := [.ptr m.next 0 0, .int index])
    I3 rfl L2_10 rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L2.set 10 m3.next) (b' := 2) (i' := 5) v93 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand,
        (vmv (L' := L2.set 10 m3.next) (b' := 2) (i' := 5) A3.v5 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_ic (spec_ic (.ptr m.next 0 0) hb 0 0 size index)
    (fun m' I' e => by
      have er : m'.blocks m.next = m3.blocks m.next := e _ (by omega) (by omega)
      have eh : m'.blocks hb = m3.blocks hb := e _ (by omega) (by omega)
      refine ⟨I'.fresh, rfl, by omega, canRead_of_block_eq er W3.write.canRead, by rw [read_of_block_eq er]; exact rp3,
        by rw [Value.shift, read_of_block_eq er]; exact rn3, by rw [eh]; exact ha3'.own.1, ?_⟩
      rw [eh, ha3'.size]; omega)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  have A4 : At m0 m4 (L2.set 10 m3.next) pb off raw size kept index :=
    A3.mv (L' := L2.set 10 m3.next) I4 (fun y hy => set_ne (by decide) hy) (A3.locs.set (by omega)) (by omega)
      (KO4.mono (by omega)) (fun c e => by subst e; exact g10)
  generalize hL3 : L2.set 10 m3.next = L3 at R4 v10 I4 A4
  have hn4 := I4.next
  -- `live 11`, `keep(*p)` into it.
  obtain ⟨hb4, -, ow4, ha4, -⟩ := A4.heap (by omega)
  have e4 : hb4 = hb := owns_eq (A4.owns hb4 ow4) ow0
  rw [e4] at ha4
  have L3_11 : L3[11]? = some c11 := by
    rw [← hL3, ← hL2, ← hL1, List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide)]; exact l11
  have rd4 := (ha4.slot index x (by omega) hx).1
  obtain ⟨m5, k5, R5, v11, I5, KO5, lt5⟩ := liveE_call (P := P) (o := o) (k := k4) (fn := retainFn) (b := 2) (i := 6)
    (E := []) (x := 11) (ty := bool) (U := .int (if decide (0 < x) then 1 else 0))
    (vs := [.ptr (m0.next + 24) 0 0, .ptr hb (0 + 4 * index) 0])
    I4 rfl L3_11 rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L3.set 11 m4.next) (b' := 2) (i' := 7) A4.v2 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand,
        (vmv (L' := L3.set 11 m4.next) (b' := 2) (i' := 7) v10 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_kp (keep_correct P (.ptr (m0.next + 24) 0 0) (.ptr hb (0 + 4 * index) 0) x)
    (fun m' I' e => by
      have eh : m'.blocks hb = m4.blocks hb := e _ (by omega) (by omega)
      refine ⟨I'.fresh, rfl, rfl, canRead_of_block_eq eh (ha4.own.root.canRead _), ?_⟩
      rw [read_of_block_eq eh, Nat.zero_add]; exact rd4)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) (by split <;> rfl)
  have A5 : At m0 m5 (L3.set 11 m4.next) pb off raw size kept index :=
    A4.mv (L' := L3.set 11 m4.next) I5 (fun y hy => set_ne (by decide) hy) (A4.locs.set (by omega)) (by omega)
      (KO5.mono (by omega)) (fun c e => by subst e; exact g11)
  generalize hL4 : L3.set 11 m4.next = L4 at R5 v11 I5 A5
  have hn5 := I5.next
  -- `live 12`, `== 0` into it.
  have L4_12 : L4[12]? = some c12 := by
    rw [← hL4, ← hL3, ← hL2, ← hL1, List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)]; exact l12
  obtain ⟨m6, R6, v12, I6, n6, e6, KO6⟩ := liveE_assign (P := P) (o := o) (k := k5) (fn := retainFn) (b := 2) (i := 8)
    (E := []) (x := 12) (ty := bool) (rv := .binop .eq ⟨1, false⟩ (.copy (.var 11)) (.const 0))
    (v := .int (if (!decide (0 < x)) then 1 else 0)) I5 rfl L4_12 rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L4.set 12 m5.next) (b' := 2) (i' := 9) v11 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (int_const 0) (eq1_eval _)) (by split <;> rfl)
  have A6 : At m0 m6 (L4.set 12 m5.next) pb off raw size kept index :=
    A5.mv (L' := L4.set 12 m5.next) I6 (fun y hy => set_ne (by decide) hy) (A5.locs.set (by omega)) (by omega)
      (KO6.mono (by omega)) (fun c e => by subst e; exact g12)
  generalize hL5 : L4.set 12 m5.next = L5 at R6 v12 I6 A6
  -- `dead 8`.
  have L5_8 : L5[8]? = some m.next := by
    rw [← hL5, ← hL4, ← hL3, ← hL2, List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)]; exact l81
  obtain ⟨st7, I7⟩ := stepE_dead (P := P) (o := o) (k := k5) (fn := retainFn) (b := 2) (i := 10) (E := []) I6 rfl L5_8
  have A7 : At m0 (m6.endBlock m.next) L5 pb off raw size kept index :=
    A6.mv I7 (fun y _ => rfl) A6.locs (by simp) (own := fun _ => False)
      (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega)) (fun _ e => e.elim)
  have v127 : Val (m6.endBlock m.next) (F retainFn L5 2 11) 12 m5.next bool
      (.int (if (!decide (0 < x)) then 1 else 0)) := vmv v12 rfl (Mem.endBlock_other _ (by omega))
  have st8 := branch_step (P := P) (o := o) (k := k5) (yes := 3) (no := 5) v127 rfl
  refine ⟨x, m6.endBlock m.next, k5, L5, TbcDs.Raw.read_ok (by omega) hx, ?_, A7⟩
  have R := ((((Reach.one st1).trans R2).trans R3).trans R4 |>.trans R5 |>.trans R6 |>.step st7).step st8
  cases hd : decide (0 < x) <;> simp only [hd] at R ⊢ <;> exact R

/-! ## The counters -/

/-- The state across a store into a local of the frame: every block below `m0.next` as it was. -/
theorem At.relocal {m0 m m' : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int} {size kept index kept' index' : Nat}
    (A : At m0 m L pb off raw size kept index) (I : Inv (RS pb off) (Owns m0 pb off) m0 m' L)
    (e : ∀ c, c < m0.next → m'.blocks c = m.blocks c) (nx : m.next ≤ m'.next)
    (v0 : Val m' (F retainFn L 1 0) 0 m0.next .ptr (.ptr pb off 0))
    (v2 : Val m' (F retainFn L 1 0) 2 (m0.next + 25) .ptr (.ptr (m0.next + 24) 0 0))
    (v3 : Val m' (F retainFn L 1 0) 3 (m0.next + 26) u64 (.int kept'))
    (v5 : Val m' (F retainFn L 1 0) 5 (m0.next + 28) u64 (.int index')) :
    At m0 m' L pb off raw size kept' index' := by
  obtain ⟨lr, h⟩ := A.vec
  have ep := e pb A.low.1
  refine ⟨I, v0, v2, v3, v5, A.locs, ⟨lr, h.of_eq ep fun hb ow => e hb (A.low.2 hb (A.owns hb ow))⟩, fun hb ow => ?_,
    by have := A.far; omega, A.low⟩
  apply A.owns
  unfold Owns at ow ⊢; rw [read_of_block_eq ep] at ow; exact ow

/-- Block 3: `++index`, back to the head. -/
theorem tail3 {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int}
    {size kept index : Nat} (A : At m0 m L pb off raw size kept index) (hlt : index < size) :
    ∃ m', Reach P o (St m k (F retainFn L 3 0)) (St m' k (F retainFn L 1 0)) ∧
      At m0 m' L pb off raw size kept (index + 1) := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨sle, clt⟩ := h.size_lt
  have szlt : size < 2 ^ 61 := Nat.lt_of_le_of_lt sle clt
  have far := A.far
  obtain ⟨m1, hw, v5', o1, n1, f1, a1⟩ := (A.v5.toSlot.retarget (fr' := F retainFn L 3 0) rfl rfl).store
    (v := .int ((index + 1 : Nat) : Int)) (holds64 (by omega))
  have st1 : P.step o (St m k (F retainFn L 3 0)) = St m1 k (F retainFn L 3 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (A.v5.retarget rfl rfl).int (int_const 1)
      (add_eval (a := index) (b := 1) (by omega) (by omega) (by omega))) hw)
  have st2 : P.step o (St m1 k (F retainFn L 3 1)) = St m1 k (F retainFn L 1 0) := step_goto' rfl
  exact ⟨m1, (Reach.one st1).step st2, A.relocal
    (A.inv.local_ (fun c lt => o1 c (by omega)) (f1 A.inv.fresh) a1 (Nat.le_of_eq n1.symm))
    (fun c lt => o1 c (by omega)) (Nat.le_of_eq n1.symm) (vmv A.v0 rfl (o1 _ (by omega)))
    (vmv A.v2 rfl (o1 _ (by omega))) (vmv A.v3 rfl (o1 _ (by omega))) (v5'.retarget rfl rfl)⟩

/-- Block 7: `++kept`, to block 3. -/
theorem tail7 {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int}
    {size kept index : Nat} (A : At m0 m L pb off raw size kept index) (hlt : kept < size) :
    ∃ m', Reach P o (St m k (F retainFn L 7 0)) (St m' k (F retainFn L 3 0)) ∧
      At m0 m' L pb off raw size (kept + 1) index := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨sle, clt⟩ := h.size_lt
  have szlt : size < 2 ^ 61 := Nat.lt_of_le_of_lt sle clt
  have far := A.far
  obtain ⟨m1, hw, v3', o1, n1, f1, a1⟩ := (A.v3.toSlot.retarget (fr' := F retainFn L 7 0) rfl rfl).store
    (v := .int ((kept + 1 : Nat) : Int)) (holds64 (by omega))
  have st1 : P.step o (St m k (F retainFn L 7 0)) = St m1 k (F retainFn L 7 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (A.v3.retarget rfl rfl).int (int_const 1)
      (add_eval (a := kept) (b := 1) (by omega) (by omega) (by omega))) hw)
  have st2 : P.step o (St m1 k (F retainFn L 7 1)) = St m1 k (F retainFn L 3 0) := step_goto' rfl
  exact ⟨m1, (Reach.one st1).step st2, A.relocal
    (A.inv.local_ (fun c lt => o1 c (by omega)) (f1 A.inv.fresh) a1 (Nat.le_of_eq n1.symm))
    (fun c lt => o1 c (by omega)) (Nat.le_of_eq n1.symm) (vmv A.v0 rfl (o1 _ (by omega)))
    (vmv A.v2 rfl (o1 _ (by omega))) (v3'.retarget rfl rfl) (vmv A.v5 rfl (o1 _ (by omega)))⟩

/-- Block 5: `kept != index`, to the move (block 6) or past it (block 7). -/
theorem mid5 {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int}
    {size kept index : Nat} (A : At m0 m L pb off raw size kept index) (hk : kept ≤ index) (hlt : index < size) :
    ∃ m' L', Reach P o (St m k (F retainFn L 5 0)) (St m' k (F retainFn L' (if kept = index then 7 else 6) 0)) ∧
      At m0 m' L' pb off raw size kept index := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨sle, clt⟩ := h.size_lt
  have szlt : size < 2 ^ 61 := Nat.lt_of_le_of_lt sle clt
  have far := A.far
  obtain ⟨c13, l13, g13⟩ := A.locs 13 (by decide) (by decide)
  have b13 := A.inv.below _ (List.mem_of_getElem? l13)
  obtain ⟨m1, R1, v13, I1, n1, e1, KO1⟩ := liveE_assign (P := P) (o := o) (k := k) (fn := retainFn) (b := 5) (i := 0)
    (E := []) (x := 13) (ty := bool) (rv := .binop .ne ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 5)))
    (v := .int (if kept = index then 0 else 1)) A.inv rfl l13 rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L.set 13 m.next) (b' := 5) (i' := 1) A.v3 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L.set 13 m.next) (b' := 5) (i' := 1) A.v5 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (ne_eval (by omega) (by omega))) (by split <;> rfl)
  have A1 : At m0 m1 (L.set 13 m.next) pb off raw size kept index :=
    A.mv (L' := L.set 13 m.next) I1 (fun y hy => set_ne (by decide) hy) (A.locs.set (by omega)) (by omega)
      (KO1.mono (by omega)) (fun c e => by subst e; exact g13)
  have v13' : Val m1 (F retainFn (L.set 13 m.next) 5 2) 13 m.next bool
      (.int (if (!decide (kept = index)) then 1 else 0)) := by
    by_cases e : kept = index <;> simpa [e] using v13
  have st2 := branch_step (P := P) (o := o) (k := k) (yes := 6) (no := 7) v13' rfl
  refine ⟨m1, L.set 13 m.next, ?_, A1⟩
  have R := R1.step st2
  by_cases e : kept = index <;> simpa [e] using R

/-! ## The move: `viewMut()[kept] = *tbc::raw(&viewMut()[index])` -/

/-- The `Vec` after an `int` stored into slot `j` of its storage, below its size: slot `j` of the model holds
the value. -/
theorem vecAt_store {N : Nat} {m m' : Mem} {pb off hb : Nat} {raw : TbcDs.Raw Int} {size : Nat} {lr : List Int}
    {j : Nat} {x : Int} (h : VecAt m pb off ⟨raw, size⟩ lr) (ow : Owns m pb off hb)
    (k : Keeps N m m' (.ptr hb (4 * j) 0) 4) (lt : pb < N) (hlt : hb < N)
    (rd : m'.read (.ptr hb (4 * j) 0) i32 = some (.int x)) (adm : i32.admits (.int x) = true) (hj : j < size) :
    VecAt m' pb off ⟨{ raw with slot := TbcCore.update raw.slot j (some x) }, size⟩ (lr.set j x) := by
  obtain ⟨ne, ha⟩ := h.owns_ne ow
  obtain ⟨hs, hc, hl⟩ := h.rep
  simp only at hs hc hl
  have rdp : ∀ o ty, m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun o ty =>
    k.read pb o 0 ty lt fun _ _ _ e => by cases e; exact Or.inl (Ne.symm ne)
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨⟨by simp [hs], hc, fun i => ?_⟩, ⟨n, k.root pb n lt root, fits⟩, ⟨q, by rw [rdp]; exact rq, aq⟩,
    ⟨.ptr hb 0 0, by rw [rdp]; exact ow, Or.inr ⟨hb, rfl, ne, ⟨k.own hb hlt ha.own, by rw [k.kind hb hlt]; exact ha.heap,
      by rw [(k.root hb _ hlt ha.own.root).2.1]; exact ha.size, fun i y li hy => ?_⟩⟩⟩,
    by rw [rdp]; exact h.size, by rw [rdp]; exact h.cap, h.bound⟩
  · simp only [TbcCore.update, List.getElem?_set]
    by_cases e : i = j
    · subst e; simp [show i < lr.length by omega]
    · rw [ite_eq_right e, ite_eq_right (Ne.symm e)]; exact hl i
  · simp only [TbcCore.update] at hy
    by_cases e : i = j
    · rw [ite_eq_left e] at hy; cases hy; subst e; exact ⟨rd, adm⟩
    · rw [ite_eq_right e] at hy
      rw [k.read hb _ 0 i32 hlt fun _ _ _ e' => by
        cases e'; right; show 4 * i + 4 ≤ 4 * j ∨ 4 * j + 4 ≤ 4 * i; omega]
      exact ha.slot i y li hy

theorem read_slot {raw : TbcDs.Raw Int} {i : Nat} {x : Int} (h : raw.read i = .ok x) : i < raw.cap ∧ raw.slot i = some x := by
  unfold TbcDs.Raw.read at h
  split at h
  · refine ⟨by assumption, ?_⟩
    cases e : raw.slot i <;> rw [e] at h <;> simp [Res.ofOption] at h
    rw [h]
  · cases h

set_option maxHeartbeats 8000000 in
/-- Block 6, the move of the value at `index` down to `kept`, then to block 7. -/
theorem move6 {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {raw : TbcDs.Raw Int}
    {size kept index : Nat} {x : Int}
    (found_vm : P.find viewMutFn.name = some viewMutFn)
    (spec_vm : ∀ r pb off v l, Triple P viewMutFn (ViewPre r pb off v l) (ViewPost r pb off v l))
    (found_i : P.find operator__Fn_4.name = some operator__Fn_4)
    (spec_i : ∀ r b o tg n i, Triple P operator__Fn_4 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i))
    (found_raw : P.find rawFn.name = some rawFn)
    (A : At m0 m L pb off raw size kept index) (hk : kept < index) (hlt : index < size) (hx : raw.slot index = some x) :
    ∃ raw' m' k' L', raw.assign kept x = .ok raw' ∧
      Reach P o (St m k (F retainFn L 6 0)) (St m' k' (F retainFn L' 7 0)) ∧
      At m0 m' L' pb off raw' size kept index := by
  obtain ⟨lr, h⟩ := A.vec
  obtain ⟨sle, clt⟩ := h.size_lt
  have szlt : size < 2 ^ 61 := Nat.lt_of_le_of_lt sle clt
  obtain ⟨hs, hcap, hsl⟩ := h.rep
  simp only at hs hcap hsl
  obtain ⟨hb, ow0, -, -, hne, hblt⟩ := A.heap (by omega)
  have hkept : (raw.slot kept).isSome := by rw [hsl kept, List.getElem?_eq_getElem (by omega)]; rfl
  have far := A.far
  have plt := A.low.1
  obtain ⟨c14, l14, g14⟩ := A.locs 14 (by decide) (by decide)
  obtain ⟨c15, l15, g15⟩ := A.locs 15 (by decide) (by decide)
  obtain ⟨c16, l16, g16⟩ := A.locs 16 (by decide) (by decide)
  obtain ⟨c17, l17, g17⟩ := A.locs 17 (by decide) (by decide)
  obtain ⟨c18, l18, g18⟩ := A.locs 18 (by decide) (by decide)
  obtain ⟨c19, l19, g19⟩ := A.locs 19 (by decide) (by decide)
  obtain ⟨c20, l20, g20⟩ := A.locs 20 (by decide) (by decide)
  obtain ⟨c21, l21, g21⟩ := A.locs 21 (by decide) (by decide)
  have b14 := A.inv.below _ (List.mem_of_getElem? l14)
  have b15 := A.inv.below _ (List.mem_of_getElem? l15)
  have b16 := A.inv.below _ (List.mem_of_getElem? l16)
  have b17 := A.inv.below _ (List.mem_of_getElem? l17)
  have b18 := A.inv.below _ (List.mem_of_getElem? l18)
  have b19 := A.inv.below _ (List.mem_of_getElem? l19)
  have b20 := A.inv.below _ (List.mem_of_getElem? l20)
  have b21 := A.inv.below _ (List.mem_of_getElem? l21)
  have len : 21 < L.length := Nat.lt_of_not_le fun le => by rw [List.getElem?_eq_none le] at l21; cases l21
  -- `live 14`, the first span.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1, KO1⟩ := liveE_obj (P := P) (o := o) (k := k) (fn := retainFn) (b := 6)
    (i := 0) (E := []) A.inv rfl l14 rfl
  have A1 : At m0 m1 (L.set 14 m.next) pb off raw size kept index :=
    A.mv (L' := L.set 14 m.next) I1 (fun y hy => set_ne (by decide) hy) (A.locs.set (by omega)) (by omega)
      ((KO1 []).mono (by omega)) (fun c e => by subst e; exact g14)
  generalize hL1 : L.set 14 m.next = L1 at st1 I1 A1
  have g1 : ∀ y, y ≠ 14 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l141 : L1[14]? = some m.next := by rw [← hL1]; exact List.getElem?_set_self (by omega)
  -- `live 15`, `&span` into it.
  obtain ⟨m2, R2, v15, I2, n2, e2, KO2⟩ := liveE_assign (P := P) (o := o) (k := k) (fn := retainFn) (b := 6) (i := 1)
    (E := []) (x := 15) (ty := .ptr) (rv := .use (.addr 14)) (v := .ptr m.next 0 0) A1.inv rfl
    (by rw [g1 15 (by decide)]; exact l15) rfl rfl
    (fun m' _ => by
      have : (L1.set 15 m1.next)[14]? = some m.next := by rw [List.getElem?_set_ne (by decide), l141]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  have A2 : At m0 m2 (L1.set 15 m1.next) pb off raw size kept index :=
    A1.mv (L' := L1.set 15 m1.next) I2 (fun y hy => set_ne (by decide) hy) (A1.locs.set (by omega)) (by omega)
      (KO2.mono (by omega)) (fun c e => by subst e; exact g15)
  generalize hL2 : L1.set 15 m1.next = L2 at R2 v15 I2 A2
  have g2 : ∀ y, y ≠ 15 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have own2 : m2.Own m.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own1
  have size2 : (m2.blocks m.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  obtain ⟨lr2, h2⟩ := A2.vec
  -- `viewMut()` into the span.
  have hn2 := I2.next
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := o) (s := St m2 k (F retainFn L2 6 3))
    (spec_vm (.ptr m.next 0 0) pb off ⟨raw, size⟩ lr2) rfl rfl rfl
    (by simp only [Mem.operands, v15.operand, (A2.v0.retarget (fr' := F retainFn L2 6 3) rfl rfl).operand, Res.ok_bind,
      Res.pure_eq])
    found_vm
    ⟨I2.fresh, rfl, h2, m.next, 0, 16, rfl, by rw [← size2]; exact own2.root, by omega, by omega,
      fun hb' ow' => by have := A2.low.2 hb' (A2.owns hb' ow'); omega⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨it, ri, rp3, rn3, h3, W3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have ow2 : Owns m2 pb off hb := by
    obtain ⟨hb2, ow02, ow22, -⟩ := A2.heap (by omega)
    rw [owns_eq ow0 ow02]; exact ow22
  have hit : it = .ptr hb 0 0 := by unfold Owns at ow2; rw [ow2] at ri; cases ri; rfl
  subst hit
  have K3 : KeepsAll m0.next m2 m3 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W3.keeps.mono hn2) fun _ _ _ e => by cases e; omega
  have I3 : Inv (RS pb off) (Owns m0 pb off) m0 m3 L2 :=
    I2.call' (KeepsOut.of_all K3) (fun b lt d => W3.keeps.dead b lt d) W3.dead W3.fresh W3.next
  have A3 : At m0 m3 L2 pb off raw size kept index :=
    A2.mv I3 (fun y _ => rfl) A2.locs W3.next
      (KeepsOut.of_keeps_in (own := (· = m.next)) (W3.keeps.mono (by omega)) fun _ _ _ e => by cases e; rfl)
      (fun c e => by subst e; omega)
  have R3 : Reach P o (St m2 k (F retainFn L2 6 3)) (St m3 k3 (F retainFn L2 6 4)) := Reach.step ⟨n3, hs3⟩ (step_resume rfl)
  have v153 : Val m3 (F retainFn L2 6 4) 15 m1.next .ptr (.ptr m.next 0 0) :=
    (v15.of_keeps W3.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have hn3 := I3.next
  have w3n := W3.next
  have far3 := A3.far
  obtain ⟨hb3, -, ow3, ha3', -⟩ := A3.heap (by omega)
  have e3 : hb3 = hb := owns_eq (A3.owns hb3 ow3) ow0
  rw [e3] at ha3'
  -- `live 16`, `span[index]` into it.
  obtain ⟨m4, k4, R4, v16, I4, KO4, lt4⟩ := liveE_call (P := P) (o := o) (k := k3) (fn := retainFn) (b := 6) (i := 4)
    (E := []) (x := 16) (ty := .ptr) (U := .ptr hb (0 + 4 * index) 0) (vs := [.ptr m.next 0 0, .int index])
    I3 rfl (by rw [g2 16 (by decide), g1 16 (by decide)]; exact l16) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L2.set 16 m3.next) (b' := 6) (i' := 5) v153 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand,
        (vmv (L' := L2.set 16 m3.next) (b' := 6) (i' := 5) A3.v5 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_i (spec_i (.ptr m.next 0 0) hb 0 0 size index)
    (fun m' I' e => by
      have er : m'.blocks m.next = m3.blocks m.next := e _ (by omega) (by omega)
      have eh : m'.blocks hb = m3.blocks hb := e _ (by omega) (by omega)
      refine ⟨I'.fresh, rfl, by omega, canRead_of_block_eq er W3.write.canRead, by rw [read_of_block_eq er]; exact rp3,
        by rw [Value.shift, read_of_block_eq er]; exact rn3, by rw [eh]; exact ha3'.own.1, ?_⟩
      rw [eh, ha3'.size]; omega)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  have A4 : At m0 m4 (L2.set 16 m3.next) pb off raw size kept index :=
    A3.mv (L' := L2.set 16 m3.next) I4 (fun y hy => set_ne (by decide) hy) (A3.locs.set (by omega)) (by omega)
      (KO4.mono (by omega)) (fun c e => by subst e; exact g16)
  generalize hL3 : L2.set 16 m3.next = L3 at R4 v16 I4 A4
  have g3 : ∀ y, y ≠ 16 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn4 := I4.next
  -- `live 17`, `tbc::raw(p)` into it.
  obtain ⟨m5, k5, R5, v17, I5, KO5, lt5⟩ := liveE_call (P := P) (o := o) (k := k4) (fn := retainFn) (b := 6) (i := 6)
    (E := []) (x := 17) (ty := .ptr) (U := .ptr hb (0 + 4 * index) 0) (vs := [.ptr hb (0 + 4 * index) 0])
    I4 rfl (by rw [g3 17 (by decide), g2 17 (by decide), g1 17 (by decide)]; exact l17) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L3.set 17 m4.next) (b' := 6) (i' := 7) v16 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_raw (raw_correct P (.ptr hb (0 + 4 * index) 0))
    (fun m' I' _ => ⟨I'.fresh, rfl, rfl⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) rfl
  have A5 : At m0 m5 (L3.set 17 m4.next) pb off raw size kept index :=
    A4.mv (L' := L3.set 17 m4.next) I5 (fun y hy => set_ne (by decide) hy) (A4.locs.set (by omega)) (by omega)
      (KO5.mono (by omega)) (fun c e => by subst e; exact g17)
  generalize hL4 : L3.set 17 m4.next = L4 at R5 v17 I5 A5
  have g4 : ∀ y, y ≠ 17 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn5 := I5.next
  obtain ⟨hb5, -, ow5, ha5, -⟩ := A5.heap (by omega)
  have e5 : hb5 = hb := owns_eq (A5.owns hb5 ow5) ow0
  rw [e5] at ha5
  have rd5 := (ha5.slot index x (by omega) hx).1
  -- `live 18`, `*p` into it.
  obtain ⟨m6, R6, v18, I6, n6, e6, KO6⟩ := liveE_assign (P := P) (o := o) (k := k5) (fn := retainFn) (b := 6) (i := 8)
    (E := []) (x := 18) (ty := i32) (rv := .use (.copy (.«at» 17 0 i32))) (v := .int x) I5 rfl
    (by rw [g4 18 (by decide), g3 18 (by decide), g2 18 (by decide), g1 18 (by decide)]; exact l18) rfl rfl
    (fun m' e => by
      have eh : m'.blocks hb = m5.blocks hb := e _ (by omega) (by omega)
      exact rvalue_use (op_at (vmv (L' := L4.set 18 m5.next) (b' := 6) (i' := 9) v17 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))) (Mem.Own.of_block_eq eh ha5.own)
        (by rw [read_of_block_eq eh, Nat.add_zero, Nat.zero_add]; exact rd5)))
    (ha5.slot index x (by omega) hx).2
  have A6 : At m0 m6 (L4.set 18 m5.next) pb off raw size kept index :=
    A5.mv (L' := L4.set 18 m5.next) I6 (fun y hy => set_ne (by decide) hy) (A5.locs.set (by omega)) (by omega)
      (KO6.mono (by omega)) (fun c e => by subst e; exact g18)
  generalize hL5 : L4.set 18 m5.next = L5 at R6 v18 I6 A6
  have g5 : ∀ y, y ≠ 18 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn6 := I6.next
  -- `live 19`, the second span.
  have l19' : L5[19]? = some c19 := by
    rw [g5 19 (by decide), g4 19 (by decide), g3 19 (by decide), g2 19 (by decide), g1 19 (by decide)]; exact l19
  obtain ⟨m7, st7, own7, size7, I7, n7, e7, KO7⟩ := liveE_obj (P := P) (o := o) (k := k5) (fn := retainFn) (b := 6)
    (i := 10) (E := []) A6.inv rfl l19' rfl
  have A7 : At m0 m7 (L5.set 19 m6.next) pb off raw size kept index :=
    A6.mv (L' := L5.set 19 m6.next) I7 (fun y hy => set_ne (by decide) hy) (A6.locs.set (by omega)) (by omega)
      ((KO7 []).mono (by omega)) (fun c e => by subst e; exact g19)
  generalize hL6 : L5.set 19 m6.next = L6 at st7 I7 A7
  have g6 : ∀ y, y ≠ 19 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have l196 : L6[19]? = some m6.next := by
    rw [← hL6]; exact List.getElem?_set_self (by
      rw [← hL5, ← hL4, ← hL3, ← hL2, ← hL1]; simp only [List.length_set]; omega)
  -- `live 20`, `&span` into it.
  obtain ⟨m8, R8, v20, I8, n8, e8, KO8⟩ := liveE_assign (P := P) (o := o) (k := k5) (fn := retainFn) (b := 6) (i := 11)
    (E := []) (x := 20) (ty := .ptr) (rv := .use (.addr 19)) (v := .ptr m6.next 0 0) A7.inv rfl
    (by rw [g6 20 (by decide), g5 20 (by decide), g4 20 (by decide), g3 20 (by decide), g2 20 (by decide),
      g1 20 (by decide)]; exact l20) rfl rfl
    (fun m' _ => by
      have : (L6.set 20 m7.next)[19]? = some m6.next := by rw [List.getElem?_set_ne (by decide), l196]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  have A8 : At m0 m8 (L6.set 20 m7.next) pb off raw size kept index :=
    A7.mv (L' := L6.set 20 m7.next) I8 (fun y hy => set_ne (by decide) hy) (A7.locs.set (by omega)) (by omega)
      (KO8.mono (by omega)) (fun c e => by subst e; exact g20)
  generalize hL7 : L6.set 20 m7.next = L7 at R8 v20 I8 A8
  have g7 : ∀ y, y ≠ 20 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have own8 : m8.Own m6.next := Mem.Own.of_block_eq (e8 _ (by omega) (by omega)) own7
  have size8 : (m8.blocks m6.next).size = 16 := by rw [e8 _ (by omega) (by omega)]; exact size7
  have v188 : Val m8 (F retainFn L7 6 13) 18 m5.next i32 (.int x) :=
    vmv v18 (by rw [g7 18 (by decide), g6 18 (by decide)])
      (by rw [e8 _ (by omega) (by omega), e7 _ (by omega) (by omega)])
  obtain ⟨lr8, h8⟩ := A8.vec
  -- `viewMut()` into the second span.
  have hn8 := I8.next
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := o) (s := St m8 k5 (F retainFn L7 6 13))
    (spec_vm (.ptr m6.next 0 0) pb off ⟨raw, size⟩ lr8) rfl rfl rfl
    (by simp only [Mem.operands, v20.operand, (A8.v0.retarget (fr' := F retainFn L7 6 13) rfl rfl).operand, Res.ok_bind,
      Res.pure_eq])
    found_vm
    ⟨I8.fresh, rfl, h8, m6.next, 0, 16, rfl, by rw [← size8]; exact own8.root, by omega, by omega,
      fun hb' ow' => by have := A8.low.2 hb' (A8.owns hb' ow'); omega⟩
  cases r9 with
  | trap => exact hp9.elim
  | unwind _ => exact hp9.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp9.elim
  | none =>
  obtain ⟨it, ri, rp9, rn9, h9, W9⟩ := hp9
  obtain ⟨k9, hs9⟩ := ha9.ret_ex
  have ow8 : Owns m8 pb off hb := by
    obtain ⟨hb2, ow02, ow22, -⟩ := A8.heap (by omega)
    rw [owns_eq ow0 ow02]; exact ow22
  have hit : it = .ptr hb 0 0 := by unfold Owns at ow8; rw [ow8] at ri; cases ri; rfl
  subst hit
  have K9 : KeepsAll m0.next m8 m9 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W9.keeps.mono hn8) fun _ _ _ e => by cases e; omega
  have I9 : Inv (RS pb off) (Owns m0 pb off) m0 m9 L7 :=
    I8.call' (KeepsOut.of_all K9) (fun b lt d => W9.keeps.dead b lt d) W9.dead W9.fresh W9.next
  have A9 : At m0 m9 L7 pb off raw size kept index :=
    A8.mv I9 (fun y _ => rfl) A8.locs W9.next
      (KeepsOut.of_keeps_in (own := (· = m6.next)) (W9.keeps.mono (by omega)) fun _ _ _ e => by cases e; rfl)
      (fun c e => by subst e; omega)
  have R9 : Reach P o (St m8 k5 (F retainFn L7 6 13)) (St m9 k9 (F retainFn L7 6 14)) :=
    Reach.step ⟨n9, hs9⟩ (step_resume rfl)
  have v209 : Val m9 (F retainFn L7 6 14) 20 m7.next .ptr (.ptr m6.next 0 0) :=
    (v20.of_keeps W9.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v189 : Val m9 (F retainFn L7 6 14) 18 m5.next i32 (.int x) :=
    (v188.of_keeps W9.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have hn9 := I9.next
  have w9n := W9.next
  have far9 := A9.far
  obtain ⟨hb9, -, ow9, ha9', -⟩ := A9.heap (by omega)
  have e9 : hb9 = hb := owns_eq (A9.owns hb9 ow9) ow0
  rw [e9] at ha9' ow9
  -- `live 21`, `span[kept]` into it.
  have l21' : L7[21]? = some c21 := by
    rw [g7 21 (by decide), g6 21 (by decide), g5 21 (by decide), g4 21 (by decide), g3 21 (by decide),
      g2 21 (by decide), g1 21 (by decide)]; exact l21
  obtain ⟨m10, k10, R10, v21, I10, KO10, lt10⟩ := liveE_call (P := P) (o := o) (k := k9) (fn := retainFn) (b := 6)
    (i := 14) (E := []) (x := 21) (ty := .ptr) (U := .ptr hb (0 + 4 * kept) 0) (vs := [.ptr m6.next 0 0, .int kept])
    I9 rfl l21' rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L7.set 21 m9.next) (b' := 6) (i' := 15) v209 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand,
        (vmv (L' := L7.set 21 m9.next) (b' := 6) (i' := 15) A9.v3 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_i (spec_i (.ptr m6.next 0 0) hb 0 0 size kept)
    (fun m' I' e => by
      have er : m'.blocks m6.next = m9.blocks m6.next := e _ (by omega) (by omega)
      have eh : m'.blocks hb = m9.blocks hb := e _ (by omega) (by omega)
      refine ⟨I'.fresh, rfl, by omega, canRead_of_block_eq er W9.write.canRead, by rw [read_of_block_eq er]; exact rp9,
        by rw [Value.shift, read_of_block_eq er]; exact rn9, by rw [eh]; exact ha9'.own.1, ?_⟩
      rw [eh, ha9'.size]; omega)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  have A10 : At m0 m10 (L7.set 21 m9.next) pb off raw size kept index :=
    A9.mv (L' := L7.set 21 m9.next) I10 (fun y hy => set_ne (by decide) hy) (A9.locs.set (by omega)) (by omega)
      (KO10.mono (by omega)) (fun c e => by subst e; exact g21)
  generalize hL8 : L7.set 21 m9.next = L8 at R10 v21 I10 A10
  have hn10 := I10.next
  have far10 := A10.far
  obtain ⟨lr10, h10⟩ := A10.vec
  obtain ⟨hb10, -, ow10, ha10, -⟩ := A10.heap (by omega)
  have e10 : hb10 = hb := owns_eq (A10.owns hb10 ow10) ow0
  rw [e10] at ha10 ow10
  have v1810 : Val m10 (F retainFn L8 6 16) 18 m5.next i32 (.int x) :=
    vmvO v189 (by rw [← hL8, List.getElem?_set_ne (by decide)]) KO10 (by omega) (by omega)
  -- `*q = value`, into the storage.
  obtain ⟨m11, st11, hst11, rd11, own11, oth11⟩ := assign_at (P := P) (o := o) (k := k10) (fn := retainFn) (L := L8)
    (b := 6) (i := 16) (r := 21) (off := 0) (ty := i32) (rv := .use (.copy (.var 18))) (v := .int x) rfl v21 ha10.own
    (by rw [ha10.size]; show 0 + 4 * kept + 0 + 4 ≤ 4 * raw.cap; omega) (rvalue_use v1810.operand)
    (ha10.slot index x (by omega) hx).2
  have ks : ∀ N, Keeps N m10 m11 (.ptr hb (4 * kept) 0) 4 := fun N => Keeps.of_store hst11
    (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by show 0 + 4 * kept + 0 + 4 ≤ 4 * kept + 4; omega⟩)
    ⟨_, _, _, rfl⟩
  have I11 : Inv (RS pb off) (Owns m0 pb off) m0 m11 L8 :=
    I10.call' (KeepsOut.of_keeps_in (ks m0.next) fun _ _ _ e => by cases e; exact ow0)
      (fun b _ d => (ks m10.next).dead b (by omega) d) (by have := store_next hst11; rw [← this]; exact I10.fresh.store hst11)
      (I10.fresh.store hst11) (Nat.le_of_eq (store_next hst11).symm)
  have nx11 := store_next hst11
  have A11 : At m0 m11 L8 pb off { raw with slot := TbcCore.update raw.slot kept (some x) } size kept index := by
    refine ⟨I11, vmv A10.v0 rfl (oth11 _ (by omega)), vmv A10.v2 rfl (oth11 _ (by omega)),
      vmv A10.v3 rfl (oth11 _ (by omega)), vmv A10.v5 rfl (oth11 _ (by omega)), A10.locs,
      ⟨lr10.set kept x, vecAt_store h10 ow10 (ks m0.next) plt hblt (by simpa using rd11) (ha10.slot index x (by omega) hx).2
        (by omega)⟩, fun hb' ow' => A10.owns hb' ?_, by omega, A10.low⟩
    unfold Owns at ow' ⊢; rw [read_of_block_eq (oth11 pb (Ne.symm hne))] at ow'; exact ow'
  -- `dead 14`, `dead 19`, and on to block 7.
  have l148 : L8[14]? = some m.next := by
    rw [← hL8, List.getElem?_set_ne (by decide), g7 14 (by decide), g6 14 (by decide), g5 14 (by decide), g4 14 (by decide),
      g3 14 (by decide), g2 14 (by decide)]; exact l141
  have l198 : L8[19]? = some m6.next := by rw [← hL8, List.getElem?_set_ne (by decide), g7 19 (by decide)]; exact l196
  obtain ⟨st12, I12⟩ := stepE_dead (P := P) (o := o) (k := k10) (fn := retainFn) (b := 6) (i := 17) (E := []) I11 rfl l148
  obtain ⟨st13, I13⟩ := stepE_dead (P := P) (o := o) (k := k10) (fn := retainFn) (b := 6) (i := 18) (E := []) I12 rfl l198
  have A13 := (A11.mv I12 (fun y _ => rfl) A11.locs (by simp) (own := fun _ => False)
      (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega)) (fun _ e => e.elim)).mv I13 (fun y _ => rfl) A11.locs
      (by simp) (own := fun _ => False) (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega)) (fun _ e => e.elim)
  have st14 := step_goto' (P := P) (o := o) (k := k10) (more := []) (m := (m11.endBlock m.next).endBlock m6.next)
    (fr := F retainFn L8 6 19) (l := 7) rfl
  refine ⟨_, _, k10, L8, TbcDs.Raw.assign_ok x (by omega) hkept, ?_, A13⟩
  exact (Reach.one st1).trans R2 |>.trans R3 |>.trans R4 |>.trans R5 |>.trans R6 |>.step st7 |>.trans R8 |>.trans R9
    |>.trans R10 |>.step st11 |>.step st12 |>.step st13 |>.step st14

/-! ## The loop -/

/-- The predicate `KeepPositive` is, in the model. -/
abbrev keepPos : Int → Bool := fun x => decide (0 < x)

set_option maxHeartbeats 4000000 in
/-- `retain`'s loop, by induction on the values left: from the head, at `index` with `kept` kept, it reaches
block 4 where the model's `retainFrom` ends, the `Vec` modeled by the storage it leaves. -/
theorem loop {P : Program} {o : Oracle} {m0 : Mem} {pb off size : Nat}
    (found_v : P.find viewFn.name = some viewFn)
    (spec_v : ∀ r pb off v l, Triple P viewFn (ViewPre r pb off v l) (ViewPost r pb off v l))
    (found_vm : P.find viewMutFn.name = some viewMutFn)
    (spec_vm : ∀ r pb off v l, Triple P viewMutFn (ViewPre r pb off v l) (ViewPost r pb off v l))
    (found_ic : P.find operator__Fn_3.name = some operator__Fn_3)
    (spec_ic : ∀ r b o tg n i, Triple P operator__Fn_3 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i))
    (found_i : P.find operator__Fn_4.name = some operator__Fn_4)
    (spec_i : ∀ r b o tg n i, Triple P operator__Fn_4 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i))
    (found_kp : P.find operatorFn.name = some operatorFn) (found_raw : P.find rawFn.name = some rawFn) :
    ∀ fuel (raw : TbcDs.Raw Int) index kept m k L, index + fuel = size → kept ≤ index →
      At m0 m L pb off raw size kept index →
      ∃ raw' kept' m' k' L', TbcDs.Vec.retainFrom keepPos raw size fuel index kept = .ok (raw', kept') ∧
        kept' ≤ size ∧ Reach P o (St m k (F retainFn L 1 0)) (St m' k' (F retainFn L' 4 0)) ∧
        At m0 m' L' pb off raw' size kept' size := by
  intro fuel
  induction fuel with
  | zero =>
    intro raw index kept m k L hf hk A
    obtain ⟨m1, L1, R1, A1⟩ := head (P := P) (o := o) (k := k) A (by omega)
    rw [ite_eq_right (by omega)] at R1
    have e : index = size := by omega
    subst e
    exact ⟨raw, kept, m1, k, L1, rfl, hk, R1, A1⟩
  | succ fuel ih =>
    intro raw index kept m k L hf hk A
    have hlt : index < size := by omega
    obtain ⟨m1, L1, R1, A1⟩ := head (P := P) (o := o) (k := k) A (by omega)
    rw [ite_eq_left hlt] at R1
    obtain ⟨x, m2, k2, L2, hx, R2, A2⟩ := front (o := o) (k := k) found_v spec_v found_ic spec_ic found_kp A1 hlt
    have step : TbcDs.Vec.retainFrom keepPos raw size (fuel + 1) index kept =
        if keepPos x then
          (if kept = index then TbcDs.Vec.retainFrom keepPos raw size fuel (index + 1) (kept + 1)
           else do
             let raw ← raw.assign kept x
             TbcDs.Vec.retainFrom keepPos raw size fuel (index + 1) (kept + 1))
        else TbcDs.Vec.retainFrom keepPos raw size fuel (index + 1) kept := by
      simp only [TbcDs.Vec.retainFrom, ite_eq_left hlt, hx, Res.ok_bind]
    cases hp : keepPos x with
    | false =>
      have hp' : decide (0 < x) = false := hp
      rw [hp'] at R2
      simp only [Bool.false_eq_true, ite_false] at R2
      obtain ⟨m3, R3, A3⟩ := tail3 (P := P) (o := o) (k := k2) A2 hlt
      obtain ⟨raw', kept', m', k', L', e', le', R', A'⟩ := ih raw (index + 1) kept m3 k2 L2 (by omega) (by omega) A3
      refine ⟨raw', kept', m', k', L', ?_, le', R1.trans R2 |>.trans R3 |>.trans R', A'⟩
      rw [step, hp]; exact e'
    | true =>
      have hp' : decide (0 < x) = true := hp
      rw [hp'] at R2
      simp only [ite_true] at R2
      obtain ⟨m3, L3, R3, A3⟩ := mid5 (P := P) (o := o) (k := k2) A2 hk hlt
      by_cases same : kept = index
      · rw [ite_eq_left same] at R3
        obtain ⟨m4, R4, A4⟩ := tail7 (P := P) (o := o) (k := k2) A3 (by omega)
        obtain ⟨m5, R5, A5⟩ := tail3 (P := P) (o := o) (k := k2) A4 hlt
        obtain ⟨raw', kept', m', k', L', e', le', R', A'⟩ :=
          ih raw (index + 1) (kept + 1) m5 k2 L3 (by omega) (by omega) A5
        refine ⟨raw', kept', m', k', L', ?_, le', R1.trans R2 |>.trans R3 |>.trans R4 |>.trans R5 |>.trans R', A'⟩
        rw [step, hp]; simp only [ite_true, ite_eq_left same]; exact e'
      · rw [ite_eq_right same] at R3
        obtain ⟨raw1, m4, k4, L4, ha, R4, A4⟩ := move6 (o := o) (k := k2) found_vm spec_vm found_i spec_i found_raw A3
          (by omega) hlt (read_slot hx).2
        obtain ⟨m5, R5, A5⟩ := tail7 (P := P) (o := o) (k := k4) A4 (by omega)
        obtain ⟨m6, R6, A6⟩ := tail3 (P := P) (o := o) (k := k4) A5 hlt
        obtain ⟨raw', kept', m', k', L', e', le', R', A'⟩ :=
          ih raw1 (index + 1) (kept + 1) m6 k4 L4 (by omega) (by omega) A6
        refine ⟨raw', kept', m', k', L', ?_, le',
          R1.trans R2 |>.trans R3 |>.trans R4 |>.trans R5 |>.trans R6 |>.trans R', A'⟩
        rw [step, hp]; simp only [ite_true, ite_eq_right same, ha, Res.ok_bind]; exact e'

/-! ## `retain(keep)` -/

/-- It returns the number of values dropped, `retain`'s second result, which `retain_rep` says is the length
less that of the positive values; the `Vec` holds the positive values in their order, modeled by `retain`'s
`Vec`, of the capacity it had; below the call only `size_` and the storage it owned changed, and it still owns
that storage; nothing is allocated. It neither traps nor throws. -/
def RetainPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => ∃ v' dropped, v.retain keepPos = .ok (v', dropped) ∧ r = .int dropped ∧
      dropped = l.length - (l.filter keepPos).length ∧ VecAt m' pb off v' (l.filter keepPos) ∧
      v'.raw.cap = v.raw.cap ∧ KeepsOut m.next m m' [(.ptr pb (off + 16) 0, 8)] (Owns m pb off) ∧
      (∀ hb, Owns m pb off hb → Owns m' pb off hb) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem rep_unique {v : TbcDs.Vec Int} {l l' : List Int} (h : v.Rep l) (h' : v.Rep l') : l = l' :=
  List.ext_getElem? fun i => by rw [← h.2.2 i, h'.2.2 i]

theorem getE24 {N x : Nat} (hx : x < 24) : (List.range' N 24)[x]? = some (N + x) := by
  rw [List.getElem?_range' hx, Nat.one_mul]

set_option maxHeartbeats 16000000 in
theorem retain_correct (P : Program)
    (found_v : P.find viewFn.name = some viewFn)
    (spec_v : ∀ r pb off v l, Triple P viewFn (ViewPre r pb off v l) (ViewPost r pb off v l))
    (found_vm : P.find viewMutFn.name = some viewMutFn)
    (spec_vm : ∀ r pb off v l, Triple P viewMutFn (ViewPre r pb off v l) (ViewPost r pb off v l))
    (found_ic : P.find operator__Fn_3.name = some operator__Fn_3)
    (spec_ic : ∀ r b o tg n i, Triple P operator__Fn_3 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i))
    (found_i : P.find operator__Fn_4.name = some operator__Fn_4)
    (spec_i : ∀ r b o tg n i, Triple P operator__Fn_4 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i))
    (found_kp : P.find operatorFn.name = some operatorFn) (found_raw : P.find rawFn.name = some rawFn)
    (found_tr : P.find truncateFn.name = some truncateFn) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple P retainFn (VecPre pb off v l) (RetainPost pb off v l) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨sle, clt⟩ := h.size_lt
  have hlow : ∀ hb, Owns m pb off hb → hb < m.next := fun hb ow => (h.owns_ne ow).2.lt fresh
  have acc : retainFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, retainFn, MemTy.admits]
  have v0 : Val (m.allocLocals retainFn.locals [.ptr pb off 0]).1 (F retainFn (List.range' m.next 24) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv (RS pb off) (Owns m pb off) m (m.allocLocals retainFn.locals [.ptr pb off 0]).1 (List.range' m.next 24) :=
    Inv.enter fresh
  have nextE : (m.allocLocals retainFn.locals [.ptr pb off 0]).1.next = m.next + 24 := by rw [enter_next]; rfl
  have lowE : ∀ c, c < m.next → (m.allocLocals retainFn.locals [.ptr pb off 0]).1.blocks c = m.blocks c :=
    fun c lt => enter_low lt
  rw [enter_call k acc]
  change Fin P orc (St _ k (F retainFn (List.range' m.next 24) 0 0)) (RetainPost pb off v l m _)
  generalize (m.allocLocals retainFn.locals [.ptr pb off 0]).1 = mE at v0 I0 nextE lowE ⊢
  generalize hL0 : List.range' m.next 24 = L0 at v0 I0 ⊢
  have l0 : ∀ x, x < 24 → L0[x]? = some (m.next + x) := fun x hx => by rw [← hL0]; exact getE24 hx
  -- `live 1`, the predicate.
  obtain ⟨m1, st1, -, -, I1, n1, e1, -⟩ := liveE_obj (P := P) (o := orc) (k := k) (fn := retainFn) (b := 0)
    (i := 0) (E := []) I0 rfl (l0 1 (by decide)) rfl
  -- `live 2`, `&keep` into it.
  obtain ⟨m2, R2, v2, I2, n2, e2, -⟩ := liveE_assign (P := P) (o := orc) (k := k) (fn := retainFn) (b := 0) (i := 1)
    (E := []) (x := 2) (ty := .ptr) (rv := .use (.addr 1)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [List.getElem?_set_ne (by decide)]; exact l0 _ (by decide)) rfl rfl
    (fun m' _ => by
      have : (((L0).set 1 mE.next).set 2 m1.next)[1]? = some mE.next := by
        rw [List.getElem?_set_ne (by decide)]
        exact List.getElem?_set_self (by rw [← hL0]; simp)
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  -- `live 3`.
  obtain ⟨m3, st3, s3, I3, n3, e3, -⟩ := liveE_val (P := P) (o := orc) (k := k) (fn := retainFn) (b := 0) (i := 3)
    (E := []) (x := 3) (ty := u64) I2 rfl
    (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)]; exact l0 _ (by decide)) rfl
  -- `live 4`, 0 into it.
  obtain ⟨m4, R4, v4, I4, n4, e4, -⟩ := liveE_assign (P := P) (o := orc) (k := k) (fn := retainFn) (b := 0) (i := 4)
    (E := []) (x := 4) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int ((0 : Nat) : Int)) I3 rfl
    (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)]
        exact l0 _ (by decide)) rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  -- `kept = 0`.
  have s34 : Slot m4 (F retainFn (((((L0).set 1 mE.next).set 2 m1.next).set 3 m2.next).set 4 m3.next) 0 6)
      3 m2.next u64 :=
    smv s3 (List.getElem?_set_ne (by decide)) (e4 _ (by omega) (by omega))
  have v24 : Val m4 (F retainFn (((((L0).set 1 mE.next).set 2 m1.next).set 3 m2.next).set 4 m3.next) 0 6)
      2 m1.next .ptr (.ptr mE.next 0 0) :=
    vmv v2 (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have v04 : Val m4 (F retainFn (((((L0).set 1 mE.next).set 2 m1.next).set 3 m2.next).set 4 m3.next) 0 6)
      0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (by simp only [List.getElem?_set_ne (show (4 : Nat) ≠ 0 by decide), List.getElem?_set_ne (show (3 : Nat) ≠ 0 by decide),
        List.getElem?_set_ne (show (2 : Nat) ≠ 0 by decide), List.getElem?_set_ne (show (1 : Nat) ≠ 0 by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega),
        e1 _ (by omega) (by omega)])
  generalize hL4 : ((((L0).set 1 mE.next).set 2 m1.next).set 3 m2.next).set 4 m3.next = L4
    at R4 v4 I4 s34 v24 v04
  obtain ⟨m5, hw5, v35, o5, n5, f5, a5⟩ := s34.store (v := .int ((0 : Nat) : Int)) (by decide)
  have st5 : P.step orc (St m4 k (F retainFn L4 0 6)) = St m5 k (F retainFn L4 0 7) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v4.operand) hw5)
  have I5 := I4.local_ (fun c lt => o5 c (by omega)) (f5 I4.fresh) a5 (Nat.le_of_eq n5.symm)
  -- `live 5`.
  have l5 : L4[5]? = some (m.next + 5) := by
    rw [← hL4]; simp only [List.getElem?_set_ne (show (4 : Nat) ≠ 5 by decide), List.getElem?_set_ne (show (3 : Nat) ≠ 5 by decide),
      List.getElem?_set_ne (show (2 : Nat) ≠ 5 by decide), List.getElem?_set_ne (show (1 : Nat) ≠ 5 by decide)]
    exact l0 _ (by decide)
  obtain ⟨m6, st6, s5, I6, n6, e6, -⟩ := liveE_val (P := P) (o := orc) (k := k) (fn := retainFn) (b := 0) (i := 7)
    (E := []) (x := 5) (ty := u64) I5 rfl l5 rfl
  -- `live 6`, 0 into it.
  obtain ⟨m7, R7, v6, I7, n7, e7, -⟩ := liveE_assign (P := P) (o := orc) (k := k) (fn := retainFn) (b := 0) (i := 8)
    (E := []) (x := 6) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int ((0 : Nat) : Int)) I6 rfl
    (by rw [List.getElem?_set_ne (by decide), ← hL4]
        simp only [List.getElem?_set_ne (show (4 : Nat) ≠ 6 by decide), List.getElem?_set_ne (show (3 : Nat) ≠ 6 by decide),
          List.getElem?_set_ne (show (2 : Nat) ≠ 6 by decide), List.getElem?_set_ne (show (1 : Nat) ≠ 6 by decide)]
        exact l0 _ (by decide)) rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  -- `index = 0`.
  have s57 : Slot m7 (F retainFn ((L4.set 5 m5.next).set 6 m6.next) 0 10) 5 m5.next u64 :=
    smv s5 (List.getElem?_set_ne (by decide)) (e7 _ (by omega) (by omega))
  have mv7 : ∀ {y c ty w}, Val m5 (F retainFn L4 0 7) y c ty w → y ≠ 5 → y ≠ 6 → c < m5.next →
      c ≠ m.next + 5 → c ≠ m.next + 6 → Val m7 (F retainFn ((L4.set 5 m5.next).set 6 m6.next) 0 10) y c ty w :=
    fun hv a b lt c1 c2 => vmv hv (by rw [List.getElem?_set_ne (Ne.symm b), List.getElem?_set_ne (Ne.symm a)])
      (by rw [e7 _ c2 (by omega), e6 _ c1 (by omega)])
  have v07 := mv7 (vmv v04 rfl (o5 _ (by omega))) (by decide) (by decide) (by omega) (by omega) (by omega)
  have v27 := mv7 (vmv v24 rfl (o5 _ (by omega))) (by decide) (by decide) (by omega) (by omega) (by omega)
  have v37 := mv7 v35.next (by decide) (by decide) (by omega) (by omega) (by omega)
  generalize hL6 : (L4.set 5 m5.next).set 6 m6.next = L6 at R7 v6 I7 s57 v07 v27 v37
  obtain ⟨m8, hw8, v58, o8, n8, f8, a8⟩ := s57.store (v := .int ((0 : Nat) : Int)) (by decide)
  have st8 : P.step orc (St m7 k (F retainFn L6 0 10)) = St m8 k (F retainFn L6 0 11) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v6.operand) hw8)
  have I8 := I7.local_ (fun c lt => o8 c (by omega)) (f8 I7.fresh) a8 (Nat.le_of_eq n8.symm)
  have st9 : P.step orc (St m8 k (F retainFn L6 0 11)) = St m8 k (F retainFn L6 1 0) := step_goto' rfl
  have R9 : Reach P orc (St mE k (F retainFn (L0) 0 0)) (St m8 k (F retainFn L6 1 0)) :=
    (Reach.one st1).trans R2 |>.step st3 |>.trans R4 |>.step st5 |>.step st6 |>.trans R7 |>.step st8 |>.step st9
  -- The loop's state at the head.
  have nx8 : m8.next = m.next + 30 := by omega
  have low8 : ∀ c, c < m.next → m8.blocks c = m.blocks c := fun c lt => by
    rw [o8 c (by omega), e7 c (by omega) (by omega), e6 c (by omega) (by omega), o5 c (by omega),
      e4 c (by omega) (by omega), e3 c (by omega) (by omega), e2 c (by omega) (by omega), e1 c (by omega) (by omega),
      lowE c lt]
  have hL6' : ∀ y, 7 ≤ y → y < 24 → L6[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [← hL6, ← hL4]
    simp only [List.getElem?_set_ne (show (6 : Nat) ≠ y by omega), List.getElem?_set_ne (show (5 : Nat) ≠ y by omega),
      List.getElem?_set_ne (show (4 : Nat) ≠ y by omega), List.getElem?_set_ne (show (3 : Nat) ≠ y by omega),
      List.getElem?_set_ne (show (2 : Nat) ≠ y by omega), List.getElem?_set_ne (show (1 : Nat) ≠ y by omega)]
    exact l0 _ h2
  have A8 : At m m8 L6 pb off v.raw v.size 0 0 := by
    refine ⟨I8, (vmv v07 rfl (o8 _ (by omega))).retarget rfl rfl, ?_, ?_, ?_,
      fun y h1 h2 => ⟨_, hL6' y h1 h2, by omega, by omega, by omega, by omega⟩,
      ⟨l, h.of_eq (low8 pb plt) fun hb ow => low8 hb (hlow hb ow)⟩, fun hb ow => ?_, by omega, plt, hlow⟩
    · have := (vmv v27 rfl (o8 _ (by omega))).retarget (fr' := F retainFn L6 1 0) rfl rfl
      rw [show m1.next = m.next + 25 by omega, nextE] at this; exact this
    · have := (vmv v37 rfl (o8 _ (by omega))).retarget (fr' := F retainFn L6 1 0) rfl rfl
      rw [show m2.next = m.next + 26 by omega] at this; exact this
    · have := v58.retarget (fr' := F retainFn L6 1 0) rfl rfl
      rw [show m5.next = m.next + 28 by omega] at this; exact this
    · unfold Owns at ow ⊢; rw [read_of_block_eq (low8 pb plt)] at ow; exact ow
  -- The loop.
  obtain ⟨raw', kept', mL, kL, LL, eF, leK, RL, AL⟩ := loop (o := orc) found_v spec_v found_vm spec_vm found_ic spec_ic
    found_i spec_i found_kp found_raw v.size v.raw 0 0 m8 k L6 (by omega) (Nat.le_refl _) A8
  -- Block 4: `size_ - kept` into `dropped`, `truncate(kept)`, and the return.
  obtain ⟨lr', hv⟩ := AL.vec
  obtain ⟨n, root, fits⟩ := hv.root
  have farL := AL.far
  obtain ⟨c22, l22, g22⟩ := AL.locs 22 (by decide) (by decide)
  obtain ⟨c23, l23, g23⟩ := AL.locs 23 (by decide) (by decide)
  have b22 := AL.inv.below _ (List.mem_of_getElem? l22)
  have b23 := AL.inv.below _ (List.mem_of_getElem? l23)
  obtain ⟨n1', st1', s22, J1, nn1, ee1, -⟩ := liveE_val (P := P) (o := orc) (k := kL) (fn := retainFn) (b := 4) (i := 0)
    (E := []) (x := 22) (ty := u64) AL.inv rfl l22 rfl
  obtain ⟨n2', st2', s23, J2, nn2, ee2, -⟩ := liveE_val (P := P) (o := orc) (k := kL) (fn := retainFn) (b := 4) (i := 1)
    (E := []) (x := 23) (ty := u64) J1 rfl (by rw [List.getElem?_set_ne (by decide)]; exact l23) rfl
  generalize hLX : (LL.set 22 mL.next).set 23 n1'.next = LX at st2' s23 J2
  have gX : ∀ y, y ≠ 22 → y ≠ 23 → LX[y]? = LL[y]? := fun y a b => by
    rw [← hLX, List.getElem?_set_ne (Ne.symm b), List.getElem?_set_ne (Ne.symm a)]
  have eX : ∀ c, c ≠ c22 → c ≠ c23 → c ≠ mL.next → c ≠ n1'.next → n2'.blocks c = mL.blocks c := fun c a b d e => by
    rw [ee2 c b e, ee1 c a d]
  have v0X : Val n2' (F retainFn LX 4 2) 0 m.next .ptr (.ptr pb off 0) :=
    vmv AL.v0 (gX 0 (by decide) (by decide)) (eX _ (by omega) (by omega) (by omega) (by omega))
  have v3X : Val n2' (F retainFn LX 4 2) 3 (m.next + 26) u64 (.int kept') :=
    vmv AL.v3 (gX 3 (by decide) (by decide)) (eX _ (by omega) (by omega) (by omega) (by omega))
  have s22X : Slot n2' (F retainFn LX 4 2) 22 mL.next u64 :=
    smv s22 (by rw [← hLX, List.getElem?_set_ne (by decide)]) (ee2 _ (by omega) (by omega))
  have rootX : n2'.Root pb n := Mem.Root.of_block_eq (eX _ (by omega) (by omega) (by omega) (by omega)) root
  have szX : n2'.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [read_of_block_eq (eX _ (by omega) (by omega) (by omega) (by omega))]; exact hv.size
  obtain ⟨n3', op3, hl3, -, nx3, -, oth3⟩ := operand_field (k := 16) v0X.loc v0X.own v0X.read (rootX.canRead off) szX
  obtain ⟨n4', hw4, v23X, o4, nx4, f4, a4⟩ := (s23.of_load hl3).store (v := .int ((v.size - kept' : Nat) : Int))
    (holds64 (by omega))
  have st3' : P.step orc (St n2' kL (F retainFn LX 4 2)) = St n4' kL (F retainFn LX 4 3) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (int_of_operand op3) (v3X.of_load hl3).int
      (sub_eval (by omega) leK)) hw4)
  have J4 : Inv (RS pb off) (Owns m pb off) m n4' LX :=
    (J2.load hl3).local_ (fun c lt => o4 c (by omega)) (f4 (J2.load hl3).fresh) a4 (Nat.le_of_eq nx4.symm)
  obtain ⟨n5', hw5', v22X, o5', nx5, f5', a5'⟩ := (((s22X.of_load hl3).of_block_eq (o4 _ (by omega))).retarget
    (fr' := F retainFn LX 4 3) rfl rfl).store (v := .int ((v.size - kept' : Nat) : Int)) (holds64 (by omega))
  have st4' : P.step orc (St n4' kL (F retainFn LX 4 3)) = St n5' kL (F retainFn LX 4 4) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v23X.next.operand) hw5')
  have J5 : Inv (RS pb off) (Owns m pb off) m n5' LX :=
    J4.local_ (fun c lt => o5' c (by omega)) (f5' J4.fresh) a5' (Nat.le_of_eq nx5.symm)
  have e05 : n5'.blocks m.next = mL.blocks m.next := by
    rw [o5' _ (by omega), o4 _ (by omega), oth3 _ (by omega), eX _ (by omega) (by omega) (by omega) (by omega)]
  have e26 : n5'.blocks (m.next + 26) = mL.blocks (m.next + 26) := by
    rw [o5' _ (by omega), o4 _ (by omega), oth3 _ (by omega), eX _ (by omega) (by omega) (by omega) (by omega)]
  -- `truncate(kept)`.
  have v05 : Val n5' (F retainFn LX 4 4) 0 m.next .ptr (.ptr pb off 0) :=
    vmv AL.v0 (gX 0 (by decide) (by decide)) e05
  have v35 : Val n5' (F retainFn LX 4 4) 3 (m.next + 26) u64 (.int kept') :=
    vmv AL.v3 (gX 3 (by decide) (by decide)) e26
  have hv5 : VecAt n5' pb off ⟨raw', v.size⟩ lr' := by
    have hlL : ∀ hb, Owns mL pb off hb → hb < m.next := fun hb ow => AL.low.2 hb (AL.owns hb ow)
    have hv2 : VecAt n2' pb off ⟨raw', v.size⟩ lr' :=
      hv.of_eq (eX _ (by omega) (by omega) (by omega) (by omega)) fun hb ow =>
        eX _ (by have := hlL hb ow; omega) (by have := hlL hb ow; omega) (by have := hlL hb ow; omega)
          (by have := hlL hb ow; omega)
    have hv3 : VecAt n3' pb off ⟨raw', v.size⟩ lr' := hv2.of_keepsAll (fun _ _ => Keeps.of_load hl3) J2.fresh
    have hl3' : ∀ hb, Owns n3' pb off hb → hb < m.next := fun hb ow => by
      have := (hv3.owns_ne ow).2.lt (J2.load hl3).fresh
      have o2 : Owns n2' pb off hb := by
        unfold Owns at ow ⊢; rw [read_of_load hl3] at ow; exact ow
      have o1 : Owns mL pb off hb := by
        unfold Owns at o2 ⊢; rw [read_of_block_eq (eX _ (by omega) (by omega) (by omega) (by omega))] at o2; exact o2
      exact hlL hb o1
    exact hv3.of_eq (by rw [o5' _ (by omega), o4 _ (by omega)]) fun hb ow => by
      have := hl3' hb ow; rw [o5' _ (by omega), o4 _ (by omega)]
  obtain ⟨n6', r6, m6', hp6, ha6⟩ := call_rule (o := orc) (s := St n5' kL (F retainFn LX 4 4))
    (TbcHeap.Lowered.VecEdit.truncate_correct P pb off ⟨raw', v.size⟩ lr' kept') rfl rfl rfl
    (by simp only [Mem.operands, v05.operand, v35.operand, Res.ok_bind, Res.pure_eq]) found_tr
    ⟨J5.fresh, rfl, hv5, by omega⟩
  cases r6 with
  | trap => exact hp6.elim
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨v', etr, hvT, W, -⟩ := hp6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have J6 : Inv (RS pb off) (Owns m pb off) m m6' LX :=
    J5.call (KeepsOut.of_keeps W.keeps ⟨8, by simp, Nat.le_refl _⟩) W.dead W.fresh W.next
  have hn5 := J5.next
  have v22T : Val m6' (F retainFn LX 4 5) 22 mL.next u64 (.int ((v.size - kept' : Nat) : Int)) :=
    (v22X.of_keeps W.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have stR : P.step orc { mem := m6', made := k6, stack := [F retainFn LX 4 4], status := .ret none } =
      St m6' k6 (F retainFn LX 4 5) := step_resume rfl
  have stE : P.step orc (St m6' k6 (F retainFn LX 4 5)) =
      { mem := m6'.release (F retainFn LX 4 5), made := k6, stack := [],
        status := .ret (some (.int ((v.size - kept' : Nat) : Int))) } := step_ret' rfl v22T.operand
  have RF := R9.trans RL |>.step st1' |>.step st2' |>.step st3' |>.step st4' |>.trans ⟨n6', hs6⟩ |>.step stR |>.step stE
  obtain ⟨KF, freshF, deadF, nextF⟩ := J6.release (fr := F retainFn LX 4 5) rfl
  -- The model.
  have eR : v.retain keepPos = .ok (v', v.size - kept') := by
    unfold TbcDs.Vec.retain; simp only [eF, Res.ok_bind, etr]; rfl
  obtain ⟨v'', dr, eR', rep'', hdr⟩ := TbcDs.Vec.retain_rep h.rep keepPos
  rw [eR] at eR'
  cases eR'
  have hvF : VecAt (m6'.release (F retainFn LX 4 5)) pb off v' (lr'.take kept') :=
    hvT.of_eq (release_low J6.above plt) fun hb ow => release_low J6.above (by
      apply hlow
      unfold Owns at ow ⊢
      rw [← J6.keeps.read pb _ 0 _ plt (fun o => (h.owns_ne o).1 rfl)
        (outs_cons (outside_ptr 8 rfl (Or.inr (Or.inl (by simp)))) outs_nil)]
      exact ow)
  rw [rep_unique hvF.rep rep''] at hvF
  have npb : ¬Owns m pb off pb := fun ow => (h.owns_ne ow).1 rfl
  have r24 : (m6'.release (F retainFn LX 4 5)).read (.ptr pb (off + 24) 0) u64 = m.read (.ptr pb (off + 24) 0) u64 :=
    KF.read pb _ 0 _ plt npb (outs_cons (outside_ptr 8 rfl (Or.inr (Or.inr (by omega)))) outs_nil)
  refine RF.done (r := .ret (some _)) ⟨rfl, rfl⟩ ⟨v', v.size - kept', eR, rfl, by rw [hdr], hvF, ?_, KF,
    fun hb ow => ?_, freshF, deadF, nextF⟩
  · have c1 := hvF.cap
    rw [r24, h.cap] at c1
    simp only [Option.some.injEq, Value.int.injEq, Int.natCast_inj] at c1
    exact c1.symm
  · unfold Owns at ow ⊢
    rw [KF.read pb _ 0 _ plt npb (outs_cons (outside_ptr 8 rfl (Or.inr (Or.inl (by simp)))) outs_nil)]
    exact ow

/-! ## Over the lowered program -/

theorem program_finds_retain :
    program.find viewFn.name = some viewFn ∧ program.find viewMutFn.name = some viewMutFn ∧
      program.find operator__Fn_3.name = some operator__Fn_3 ∧ program.find operator__Fn_4.name = some operator__Fn_4 ∧
      program.find operatorFn.name = some operatorFn ∧ program.find rawFn.name = some rawFn ∧
      program.find truncateFn.name = some truncateFn ∧ program.find sizeFn_3.name = some sizeFn_3 ∧
      program.find sizeFn_5.name = some sizeFn_5 := by
  decide +kernel

theorem keep_program (q p : Value) (x : Int) : Triple program operatorFn (KeepPre q p x) (KeepPost x) :=
  keep_correct program q p x

theorem indexConstInt_program (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program operator__Fn_3 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i) :=
  indexConstInt_correct program program_finds_retain.2.2.2.2.2.2.2.1 r b o tg n i

theorem indexInt_program (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program operator__Fn_4 (MapInt.IndexPre 4 r b o tg n i) (MapInt.IndexPost 4 b o tg n i) :=
  indexInt_correct program program_finds_retain.2.2.2.2.2.2.2.2 r b o tg n i

theorem retain_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program retainFn (VecPre pb off v l) (RetainPost pb off v l) :=
  have h := program_finds_retain
  retain_correct program h.1 TbcHeap.Lowered.VecRead.view_program h.2.1 TbcHeap.Lowered.VecRead.viewMut_program
    h.2.2.1 indexConstInt_program h.2.2.2.1 indexInt_program h.2.2.2.2.1 h.2.2.2.2.2.1 h.2.2.2.2.2.2.1 pb off v l

end TbcHeap.Lowered.VecRetain
