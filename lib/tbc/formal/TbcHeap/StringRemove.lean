import TbcHeap.StringSize

/-!
# `ds::String<SystemAllocator>::remove(index, count)`, as lowered

The triple of `remove(std::size_t index, std::size_t count)` against `TbcDs/String.lean`'s `Str.remove`:
`TELAR_CHECK(index <= size())`, the count clamped to `size() - index` by one comparison, then
`moveBytes(storageMut(), {index + count, index, size - index - count})` and `setSize(size - count)`. Composed
through `call_rule` from the triples of `size()`, `storageMut()` and `moveBytes` (`StringAccess.lean`) and of
`setSize` (`StringSize.lean`).

Past the size it traps, where `Str.remove` traps, having changed nothing below the call. Otherwise the `String`
holds the text without the removed bytes, in place: only its 32 bytes and the storage it owns written, the
storage kept, nothing allocated (`InPlace`).
-/

namespace TbcHeap.Lowered.StringRemove

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.StringAccess
open TbcHeap.Lowered.StringSize
open TbcHeap.Lowered.BoxInt (u64)
open TbcHeap.Lowered.OptionInt (Disjoint)
open TbcHeap.Lowered.VecInt (lt_eval le_eval sub_eval add_eval)
open TbcHeap.Flow

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## Specification -/

/-- The text `remove(index, count)` leaves: the bytes before `index`, then those after the `count` from it,
or none when fewer follow. -/
def removed (t : List Char) (index count : Nat) : List Char :=
  t.take index ++ t.drop (index + min count (t.length - index))

/-- What `remove(index, count)` needs: the `String`, and an index and a count, `std::size_t`s. -/
def RemovePre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (index count : Nat) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [.int index, .int count] m vs ∧ index < 2 ^ 64 ∧ count < 2 ^ 64

/-- `remove(index, count)`: within the size, the text without the removed bytes, as `TbcDs`'s `remove` gives
it, in place (`InPlace`: only the `String`'s 32 bytes and its storage written, the storage kept, nothing
allocated). Past the size, `TELAR_CHECK` traps, where `remove` does, having changed nothing below the call. -/
def RemovePost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (index count : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.remove index count = .ok s' ∧ StrAt m' pb off s' (removed t index count) ∧
      InPlace pb off m m'
  | .trap, m' => s.remove index count = .trap ∧ KeepsAll m.next m m'
  | _, _ => False

/-! ## The model -/

/-- Within the size, `remove` is `setSize(size - count)` of the `String` whose bytes `moveBytes` moved, of the
same capacity. -/
theorem remove_split {s : TbcDs.Str} {t : List Char} (h : s.Rep t) {index : Nat} (count : Nat) (hi : index ≤ t.length) :
    ∃ b1 : TbcDs.Bytes, b1.cap = s.bytes.cap ∧
      s.remove index count = ({ s with bytes := b1 } : TbcDs.Str).setSize (s.size - min count (s.size - index)) := by
  obtain ⟨hs, hc, -, hb, -, -⟩ := h
  unfold TbcDs.Str.remove
  rw [ite_eq_left (by omega)]
  simp only []
  generalize min count (s.size - index) = k at *
  unfold TbcDs.Str.moveBytes
  by_cases z : s.size - index - k = 0
  · rw [ite_eq_left z]
    exact ⟨s.bytes, rfl, rfl⟩
  · rw [ite_eq_right z, TbcDs.Bytes.readN_ok (s.size - index - k) (index + k) (by omega) (by omega)
      (fun j hj => hb j (by omega))]
    simp only [Res.ok_bind]
    obtain ⟨b1, he1, hc1, -⟩ := TbcDs.Bytes.writeN_ok ((t.drop (index + k)).take (s.size - index - k)) s.bytes index
      (by simp; omega)
    rw [he1]
    exact ⟨b1, hc1, rfl⟩

/-! ## Steps -/

/-- `x = rv` into a scalar local already alive, `rv` changing nothing. -/
theorem assign_var {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L : List Nat} {b i x c : Nat}
    {rs : List (Value × Nat)} {own : Nat → Prop} {ty : MemTy} {rv : Rvalue} {v : Value}
    (I : Inv rs own m0 m L) (S : Slot m (F fn L b i) x c ty) (hc : m0.next ≤ c)
    (hs : (F fn L b i).stmt? = some (.assign (.var x) rv)) (hr : m.rvalue (F fn L b i) rv = .ok (m, v))
    (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ Val m' (F fn L b (i + 1)) x c ty v ∧
      Inv rs own m0 m' L ∧ m'.next = m.next ∧ ∀ c', c' ≠ c → m'.blocks c' = m.blocks c' := by
  obtain ⟨m', hw, v', o', n', f', a'⟩ := S.store adm
  exact ⟨m', step_stmt hs (by simp) (exec_assign hr hw), v'.next,
    I.local_ (fun c' lt => o' c' (by omega)) (f' I.fresh) a' (Nat.le_of_eq n'.symm), n', o'⟩

/-- `*(r + off) = rv` into a local object `bo` the pointer local `r` points to, from the frame's blocks on. -/
theorem at_step {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L : List Nat} {b i r br bo off : Nat}
    {rs : List (Value × Nat)} {own : Nat → Prop} {ty : MemTy} {rv : Rvalue} {v : Value}
    (I : Inv rs own m0 m L) (hs : (F fn L b i).stmt? = some (.assign (.«at» r off ty) rv))
    (hr' : Val m (F fn L b i) r br .ptr (.ptr bo 0 0)) (ow : m.Own bo) (hbo : m0.next ≤ bo)
    (fits : off + ty.width ≤ (m.blocks bo).size) (hr : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ m'.read (.ptr bo off 0) ty = some v ∧
      m'.Own bo ∧ (m'.blocks bo).size = (m.blocks bo).size ∧ (∀ c, c ≠ bo → m'.blocks c = m.blocks c) ∧
      Inv rs own m0 m' L ∧ m'.next = m.next ∧
      ∀ off' ty', (off' + ty'.width ≤ off ∨ off + ty.width ≤ off') →
        m'.read (.ptr bo off' 0) ty' = m.read (.ptr bo off' 0) ty' := by
  obtain ⟨m', hs', ow', rd, sz, nx, oth⟩ := store_own (off := off) ow fits adm
  have hoff : m.offset (.ptr bo 0 0) off 1 = .ok (.ptr bo off 0) := by
    have := offset_in (m := m) (b := bo) (off := 0) (t := 0) off ow.1 (by have := ty.width_pos; omega)
    simpa using this
  refine ⟨m', step_stmt hs (by simp) (exec_assign hr (write_at hr'.loc hr'.own hr'.read hoff hs')), rd, ow', sz, oth,
    I.local_ (fun c lt => oth c (by omega)) (I.fresh.store hs') (alive_store hs') (Nat.le_of_eq nx.symm), nx,
    fun off' ty' d => read_store_disjoint hs' fun _ _ _ _ _ e e' => by cases e; cases e'; omega⟩

/-! ## The `String` after `moveBytes` -/

/-- Where the storage is: inline at `+8` of the `String`'s block, or the heap block it owns. -/
def StoreAt (m : Mem) (pb off : Nat) (s : TbcDs.Str) (bst ost : Nat) : Prop :=
  (s.heap = false ∧ bst = pb ∧ ost = off + 8) ∨ (s.heap = true ∧ Owns m pb off bst ∧ ost = 0 ∧ bst ≠ pb)

theorem StoreAt.dataOf {m : Mem} {pb off bst ost : Nat} {s : TbcDs.Str} (h : StoreAt m pb off s bst ost) :
    DataOf m pb off s (.ptr bst ost 0) := by
  rcases h with ⟨hs, rfl, rfl⟩ | ⟨hs, ow, rfl, -⟩
  · exact Or.inl ⟨hs, rfl⟩
  · exact Or.inr ⟨hs, bst, ow, rfl⟩

/-- The storage `data()` gives. -/
theorem storeAt_of {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) {p : Value}
    (d : DataOf m pb off s p) : ∃ bst ost, p = .ptr bst ost 0 ∧ StoreAt m pb off s bst ost := by
  rcases d with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
  · exact ⟨pb, off + 8, rfl, Or.inl ⟨hs, rfl, rfl⟩⟩
  · obtain ⟨-, -, -, hb', ne, r8, -⟩ := h.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    unfold Owns at ow; rw [r8] at ow; cases ow
    exact ⟨hb, 0, rfl, Or.inr ⟨hs, r8, rfl, ne⟩⟩

/-- A `String`'s storage is somewhere. -/
theorem storeAt_exists {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    ∃ bst ost, StoreAt m pb off s bst ost := by
  rcases h.repr with ⟨hs, -⟩ | ⟨hs, -, -, hb, ne, r8, -⟩
  · exact ⟨pb, off + 8, Or.inl ⟨hs, rfl, rfl⟩⟩
  · exact ⟨hb, 0, Or.inr ⟨hs, r8, rfl, ne⟩⟩

/-- Where the storage is, once the field that says so reads as it did. -/
theorem StoreAt.of_read {m m' : Mem} {pb off bst ost : Nat} {s : TbcDs.Str} (h : StoreAt m pb off s bst ost)
    (e : s.heap = true → m'.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr) :
    StoreAt m' pb off s bst ost := by
  rcases h with h1 | ⟨hs, ow, rest⟩
  · exact Or.inl h1
  · exact Or.inr ⟨hs, by unfold Owns at ow ⊢; rw [e hs]; exact ow, rest⟩

/-- The storage's block, reached only through its root, with its `capacity + 1` bytes, below the next. -/
theorem StoreAt.own {m : Mem} {pb off bst ost : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (st : StoreAt m pb off s bst ost) :
    m.Own bst ∧ ost + (s.bytes.cap + 1) ≤ (m.blocks bst).size ∧ bst < m.next := by
  rcases st with ⟨hs, rfl, rfl⟩ | ⟨hs, ow, rfl, -⟩
  · have cap := h.rep.2.2.1 hs
    simp only [TbcDs.Str.inline] at cap
    exact ⟨h.own, by have := h.fits; omega, h.lt fresh⟩
  · obtain ⟨-, -, -, hb', -, r8, -, -, ht⟩ := h.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    unfold Owns at ow; rw [r8] at ow; cases ow
    exact ⟨ht.own, by rw [ht.size]; omega, own_lt ht.own fresh⟩

/-- `moveBytes(storage, {index + k, index, size - index - k})` leaves the `String`'s fields as they were and its
first `size - k` bytes the text without the `k` from `index`. -/
theorem moved {mY mZ : Mem} {pb off bst ost : Nat} {s : TbcDs.Str} {t : List Char} {index k : Nat}
    (h : StrAt mY pb off s t) (fresh : mY.Fresh) (st : StoreAt mY pb off s bst ost) (hk : index + k ≤ t.length)
    (cp : ∀ j ty, j + ty.width ≤ t.length - index - k →
      mZ.read (.ptr bst (ost + index + j) 0) ty = mY.read (.ptr bst (ost + (index + k) + j) 0) ty)
    (KO : KeepsOut mY.next mY mZ [(.ptr bst (ost + index) 0, t.length - index - k)] (fun _ => False)) :
    Shape mZ pb off s ∧ mZ.read (.ptr pb off 0) .ptr = mY.read (.ptr pb off 0) .ptr ∧
      (s.heap = true → mZ.read (.ptr pb (off + 8) 0) .ptr = mY.read (.ptr pb (off + 8) 0) .ptr) ∧
      StoreAt mZ pb off s bst ost ∧
      ∀ i (hi : i < (t.take index ++ t.drop (index + k)).length),
        mZ.read (.ptr bst (ost + i) 0) i8 = some (.int (sbyte (t.take index ++ t.drop (index + k))[i])) := by
  have plt := h.lt fresh
  have sz := h.rep.1
  have sh := str_shape h
  obtain ⟨ownb, fitb, blt⟩ := st.own h fresh
  have szle : s.size ≤ s.bytes.cap := h.rep.2.1
  -- A read of the `String`'s block outside the moved bytes.
  have rdP : ∀ o' ty, (s.heap = false → o' + ty.width ≤ off + 8 + index ∨ off + 8 + t.length - k ≤ o') →
      mZ.read (.ptr pb o' 0) ty = mY.read (.ptr pb o' 0) ty := fun o' ty hh =>
    KO.read pb o' 0 ty plt id (outs_cons (fun _ _ _ e => by
      cases e
      rcases st with ⟨hs, rfl, rfl⟩ | ⟨-, -, -, ne⟩
      · rcases hh hs with h1 | h1
        · exact Or.inr (Or.inl (by omega))
        · exact Or.inr (Or.inr (by omega))
      · exact Or.inl ne.symm) outs_nil)
  have inl : s.heap = false → t.length ≤ 23 := fun hs => by
    rcases sh.repr with ⟨-, -, le, -⟩ | ⟨hs', -⟩
    · omega
    · rw [hs] at hs'; cases hs'
  have r0 := rdP off .ptr fun _ => Or.inl (by rw [TbcHeap.Lowered.BoxInt.ptr_width]; omega)
  have r8 : s.heap = true → mZ.read (.ptr pb (off + 8) 0) .ptr = mY.read (.ptr pb (off + 8) 0) .ptr :=
    fun hs => rdP _ _ fun h' => by rw [hs] at h'; cases h'
  have ownZ := KO.owned bst blt id ownb
  have sizeZ := (KO.root bst _ blt id ownb.root).2.1
  refine ⟨sh.of_fields (KO.owned pb plt id h.own) (KO.root pb _ plt id h.own.root).2.1 r0
    (fun hs => rdP _ _ fun _ => Or.inr (by have := inl hs; show off + 8 + t.length - k ≤ off + 31; omega))
    (fun hs => ⟨r8 hs, rdP _ _ (fun h' => by rw [hs] at h'; cases h'), rdP _ _ (fun h' => by rw [hs] at h'; cases h'),
      fun hb ow => ?_⟩), r0, r8, ?_, fun i hi => ?_⟩
  · rcases st with ⟨hs', -⟩ | ⟨-, owb, rfl, -⟩
    · rw [hs] at hs'; cases hs'
    · rw [owns_unique ow owb]
      exact ⟨ownZ, KO.kind bst blt, sizeZ⟩
  · rcases st with ⟨hs, rfl, rfl⟩ | ⟨hs, ow, rfl, ne⟩
    · exact Or.inl ⟨hs, rfl, rfl⟩
    · refine Or.inr ⟨hs, ?_, rfl, ne⟩
      unfold Owns at ow ⊢; rw [r8 hs]; exact ow
  · have rdY : ∀ j (hj : j < t.length), mY.read (.ptr bst (ost + j) 0) i8 = some (.int (sbyte t[j])) :=
      fun j hj => ((str_sized h).text j hj).at st.dataOf
    simp only [List.length_append, List.length_take, List.length_drop] at hi
    by_cases lt : i < index
    · rw [List.getElem_append_left (by simp; omega), List.getElem_take]
      rw [KO.read bst _ 0 i8 blt id (outs_cons (outside_ptr 1 rfl (Or.inr (Or.inl (by omega)))) outs_nil)]
      exact rdY i (by omega)
    · rw [List.getElem_append_right (by simp; omega), List.getElem_drop]
      simp only [List.length_take]
      have e1 : ost + i = ost + index + (i - index) := by omega
      have e2 : index + k + (i - min index t.length) = i + k := by omega
      rw [e1, cp (i - index) i8 (by show i - index + 1 ≤ _; omega), show ost + (index + k) + (i - index) = ost + (i + k) by omega,
        rdY (i + k) (by omega)]
      congr 3
      simp only [e2]

/-! ## `remove(index, count)` -/

set_option maxHeartbeats 16000000 in
/-- From the join after the clamp, `count` now `k`: `size()`, `storageMut()`, the `Move`, `moveBytes`,
`setSize(size - k)` and the return. -/
theorem remove_tail (P : Program) (found_sz : P.find sizeFn_2.name = some sizeFn_2)
    (found_sm : P.find storageMutFn.name = some storageMutFn) (found_mb : P.find moveBytesFn.name = some moveBytesFn)
    (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_mb : ∀ b o n fr to c, Triple P moveBytesFn (MovePre b o n fr to c) (MovePost b o fr to c))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {index count : Nat} {m mJ : Mem} {kJ : Nat} {LJ : List Nat}
    {orc : Oracle} {vs : List Value}
    (fresh : m.Fresh) (h : StrAt m pb off s t) (I : Inv [] (fun _ => False) m mJ LJ)
    (hi : index ≤ t.length)
    (v0 : Val mJ (F removeFn_2 LJ 4 0) 0 m.next .ptr (.ptr pb off 0))
    (v1 : Val mJ (F removeFn_2 LJ 4 0) 1 (m.next + 1) u64 (.int index))
    (v2 : Val mJ (F removeFn_2 LJ 4 0) 2 (m.next + 2) u64 (.int ((min count (t.length - index) : Nat) : Int)))
    (lJ : ∀ x, 10 ≤ x → x < 19 → LJ[x]? = some (m.next + x)) :
    Fin P orc (St mJ kJ (F removeFn_2 LJ 4 0)) (RemovePost pb off s t index count m vs) := by
  have plt := h.lt fresh
  have sz := h.rep.1
  have szlt := str_size_lt h
  have szc := h.rep.2.1
  have capb : s.bytes.cap < 2 ^ 62 := by
    rcases (str_shape h).repr with ⟨-, cc, -⟩ | ⟨-, -, cc, -⟩ <;> omega
  generalize hk : min count (t.length - index) = k at v2
  have hkle : index + k ≤ t.length := by omega
  have hnJ : m.next + 18 < mJ.next := I.below _ (List.mem_of_getElem? (lJ 18 (by decide) (by decide)))
  -- The storage, as the `String` at entry says.
  obtain ⟨bst, ost, st0⟩ := storeAt_exists h
  obtain ⟨ownb, fitb, blt⟩ := st0.own h fresh
  have hn0 := I.next
  -- `live 10`, `size()` into it.
  obtain ⟨m1, k1, R1, v10, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := kJ) (fn := removeFn_2) (b := 4) (i := 0)
    (x := 10) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I rfl (lJ 10 (by decide) (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := LJ.set 10 mJ.next) (b' := 4) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
    (fun _ _ _ hp => post_size hp) (holds64 (by omega))
  generalize hL1 : LJ.set 10 mJ.next = L1 at R1 v10 I1
  have g1 : ∀ y, y ≠ 10 → L1[y]? = LJ[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 4) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  have v11 := vmvO (L' := L1) (b' := 4) (i' := 2) v1 (g1 1 (by decide)) KO1 (by omega) (by omega)
  have v21 := vmvO (L' := L1) (b' := 4) (i' := 2) v2 (g1 2 (by decide)) KO1 (by omega) (by omega)
  have hn1 := I1.next
  -- `live 11`, the span.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := orc) (k := k1) (fn := removeFn_2) (b := 4) (i := 2)
    I1 rfl (by rw [g1 11 (by decide)]; exact lJ 11 (by decide) (by decide)) rfl
  generalize hL2 : L1.set 11 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 11 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have l112 : L2[11]? = some m1.next := by
    rw [← hL2]; exact List.getElem?_set_self (lt_of_get (by rw [g1 11 (by decide)]; exact lJ 11 (by decide) (by decide)))
  -- `live 12`, `&span` into it.
  obtain ⟨m3, R3, v12, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := removeFn_2) (b := 4) (i := 3)
    (x := 12) (ty := .ptr) (rv := .use (.addr 11)) (v := .ptr m1.next 0 0) I2 rfl
    (by rw [g2 12 (by decide), g1 12 (by decide)]; exact lJ 12 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L2.set 12 m2.next)[11]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l112]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 12 m2.next = L3 at R3 v12 I3
  have g3 : ∀ y, y ≠ 12 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have e13 : ∀ c, c < m1.next → c ≠ m.next + 11 → c ≠ m.next + 12 → m3.blocks c = m1.blocks c := fun c lt a b' => by
    rw [e3 c b' (by omega), e2 c a (by omega)]
  have mv3 : ∀ {y c ty v}, Val m1 (F removeFn_2 L1 4 2) y c ty v → y ≠ 11 → y ≠ 12 → c < m1.next → c ≠ m.next + 11 →
      c ≠ m.next + 12 → Val m3 (F removeFn_2 L3 4 5) y c ty v := fun hv a b' lt c1 c2 =>
    vmv hv (by rw [g3 _ b', g2 _ a]) (e13 _ lt c1 c2)
  have v03 := mv3 v01 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v13 := mv3 v11 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v23 := mv3 v21 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v103 := mv3 v10 (by decide) (by decide) (by omega) (by omega) (by omega)
  have eb3 : m3.blocks m1.next = m2.blocks m1.next := e3 _ (by omega) (by omega)
  have own3 : m3.Own m1.next := Mem.Own.of_block_eq eb3 own2
  have size3 : (m3.blocks m1.next).size = 16 := by rw [eb3]; exact size2
  -- `storageMut()` into the span.
  have S3 : StrAt m3 pb off s t := h.of_keepsAll fresh I3.keeps.all
  have owns3 : ∀ hb, Owns m3 pb off hb → hb < m.next := fun hb ow =>
    str_owns_lt h fresh hb (by unfold Owns at ow ⊢; rw [← I3.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ow)
  have hn3 := I3.next
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := St m3 k1 (F removeFn_2 L3 4 5))
    (spec_sm (.ptr m1.next 0 0) pb off s t) rfl rfl rfl
    (by simp only [Mem.operands, v12.operand, v03.operand, Res.ok_bind, Res.pure_eq]) found_sm
    ⟨I3.fresh, rfl, S3, ⟨m1.next, 0, 16, rfl, by rw [← size3]; exact own3.root, by omega⟩,
      local_disjoint plt (by omega) off, fun hb ow => local_disjoint (owns3 hb ow) (by omega) 0⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp4.elim
  | none =>
  obtain ⟨p, dp, rp4, rn4, -, W4⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have hW4 := W4.next
  have I4 := inv_away I3 W4 fun _ _ _ e => by cases e; omega
  have mv4 : ∀ {y c ty v}, Val m3 (F removeFn_2 L3 4 5) y c ty v → c < m3.next → c ≠ m1.next →
      Val m4 (F removeFn_2 L3 4 6) y c ty v := fun hv lt ne =>
    (hv.of_keeps W4.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v04 := mv4 v03 (by omega) (by omega)
  have v14 := mv4 v13 (by omega) (by omega)
  have v24 := mv4 v23 (by omega) (by omega)
  have v104 := mv4 v103 (by omega) (by omega)
  have v124 := mv4 v12 (by omega) (by omega)
  -- The span's data is the storage.
  have hp : p = .ptr bst ost 0 := by
    have st3 : StoreAt m3 pb off s bst ost :=
      st0.of_read fun _ => I3.keeps.read pb _ 0 .ptr plt id (by simp)
    obtain ⟨b', o', e', st'⟩ := storeAt_of S3 dp
    subst e'
    rcases st3 with ⟨hs, rfl, rfl⟩ | ⟨hs, ow, rfl, -⟩ <;> rcases st' with ⟨hs', rfl, rfl⟩ | ⟨hs', ow', rfl, -⟩
    · rfl
    · rw [hs] at hs'; cases hs'
    · rw [hs] at hs'; cases hs'
    · rw [owns_unique ow ow']
  subst hp
  have hn4 := I4.next
  -- `live 13`, the `Move`; `live 14`, its address.
  obtain ⟨m5, st5, own5, size5, I5, n5, e5⟩ := live_obj (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4) (i := 6)
    I4 rfl (by rw [g3 13 (by decide), g2 13 (by decide), g1 13 (by decide)]; exact lJ 13 (by decide) (by decide)) rfl
  generalize hL5 : L3.set 13 m4.next = L5 at st5 I5
  have g5 : ∀ y, y ≠ 13 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have l135 : L5[13]? = some m4.next := by
    rw [← hL5]; exact List.getElem?_set_self (lt_of_get (by
      rw [g3 13 (by decide), g2 13 (by decide), g1 13 (by decide)]; exact lJ 13 (by decide) (by decide)))
  obtain ⟨m6, R6, vM, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4) (i := 7)
    (x := 14) (ty := .ptr) (rv := .use (.addr 13)) (v := .ptr m4.next 0 0) I5 rfl
    (by rw [g5 14 (by decide), g3 14 (by decide), g2 14 (by decide), g1 14 (by decide)]; exact lJ 14 (by decide) (by decide))
    rfl rfl
    (fun m' _ => by
      have : (L5.set 14 m5.next)[13]? = some m4.next := by rw [List.getElem?_set_ne (by decide), l135]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL6 : L5.set 14 m5.next = L6 at R6 vM I6
  have g6 : ∀ y, y ≠ 14 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have e46 : ∀ c, c < m4.next → c ≠ m.next + 13 → c ≠ m.next + 14 → m6.blocks c = m4.blocks c := fun c lt a b' => by
    rw [e6 c b' (by omega), e5 c a (by omega)]
  have mv6 : ∀ {y c ty v}, Val m4 (F removeFn_2 L3 4 6) y c ty v → y ≠ 13 → y ≠ 14 → c < m4.next → c ≠ m.next + 13 →
      c ≠ m.next + 14 → Val m6 (F removeFn_2 L6 4 9) y c ty v := fun hv a b' lt c1 c2 =>
    vmv hv (by rw [g6 _ b', g5 _ a]) (e46 _ lt c1 c2)
  have v06 := mv6 v04 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v16 := mv6 v14 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v26 := mv6 v24 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v106 := mv6 v104 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v126 := mv6 v124 (by decide) (by decide) (by omega) (by omega) (by omega)
  have eb6 : m6.blocks m4.next = m5.blocks m4.next := e6 _ (by omega) (by omega)
  have own6 : m6.Own m4.next := Mem.Own.of_block_eq eb6 own5
  have size6 : (m6.blocks m4.next).size = 24 := by rw [eb6]; exact size5
  have hn6 := I6.next
  -- `live 15`, `index + count` into it, then into the `Move`'s `from`.
  have ilt64 : index < 2 ^ 64 := by omega
  have klt64 : k < 2 ^ 64 := by omega
  have iklt64 : index + k < 2 ^ 64 := by omega
  have ae : TbcCore.BinOp.eval .add ⟨64, false⟩ (index : Int) (k : Int) = .ok ((index + k : Nat) : Int) :=
    add_eval ilt64 klt64 iklt64
  obtain ⟨m7, R7, v15, I7, n7, e7⟩ := live_assign (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4) (i := 9)
    (x := 15) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 1)) (.copy (.var 2)))
    (v := .int ((index + k : Nat) : Int)) I6 rfl
    (by rw [g6 15 (by decide), g5 15 (by decide), g3 15 (by decide), g2 15 (by decide), g1 15 (by decide)]
        exact lJ 15 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L6.set 15 m6.next) (b' := 4) (i' := 10) v16 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L6.set 15 m6.next) (b' := 4) (i' := 10) v26 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      ae)
    (holds64 iklt64)
  generalize hL7 : L6.set 15 m6.next = L7 at R7 v15 I7
  have g7 : ∀ y, y ≠ 15 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have mv7 : ∀ {y c ty v}, Val m6 (F removeFn_2 L6 4 9) y c ty v → y ≠ 15 → c < m6.next → c ≠ m.next + 15 →
      Val m7 (F removeFn_2 L7 4 11) y c ty v := fun hv a lt c1 =>
    vmv hv (g7 _ a) (e7 _ c1 (by omega))
  have vM7 := mv7 vM (by decide) (by omega) (by omega)
  have own7 : m7.Own m4.next := Mem.Own.of_block_eq (e7 _ (by omega) (by omega)) own6
  have size7 : (m7.blocks m4.next).size = 24 := by rw [e7 _ (by omega) (by omega)]; exact size6
  obtain ⟨m8, st8, rd8, own8, size8, e8, I8, n8, -⟩ := at_step (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4)
    (i := 11) (off := 0) (ty := u64) (v := .int ((index + k : Nat) : Int)) I7 rfl vM7 own7 (by omega)
    (by rw [size7]; decide) (rvalue_use v15.operand) (holds64 (by omega))
  -- The `Move`'s `to`.
  have vM8 : Val m8 (F removeFn_2 L7 4 12) 14 m5.next .ptr (.ptr m4.next 0 0) := vmv vM7 rfl (e8 _ (by omega))
  have v18 : Val m8 (F removeFn_2 L7 4 12) 1 (m.next + 1) u64 (.int index) :=
    vmv (mv7 v16 (by decide) (by omega) (by omega)) rfl (e8 _ (by omega))
  obtain ⟨m9, st9, rd9, own9, size9, e9, I9, n9, ko9⟩ := at_step (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4)
    (i := 12) (off := 8) (ty := u64) (v := .int index) I8 rfl vM8 own8 (by omega)
    (by rw [size8, size7]; decide) (rvalue_use v18.operand) (holds64 (by omega))
  have hn7 := I7.next
  -- The locals the rest reads, at `m9`.
  have e79 : ∀ c, c ≠ m4.next → m9.blocks c = m7.blocks c := fun c ne => by rw [e9 c ne, e8 c ne]
  have mv9 : ∀ {y c ty v}, Val m6 (F removeFn_2 L6 4 9) y c ty v → y ≠ 15 → c < m6.next → c ≠ m.next + 15 →
      c ≠ m4.next → Val m9 (F removeFn_2 L7 4 13) y c ty v := fun hv a lt c1 c2 =>
    vmv (mv7 hv a lt c1) rfl (e79 _ c2)
  have v09 := mv9 v06 (by decide) (by omega) (by omega) (by omega)
  have v19 := mv9 v16 (by decide) (by omega) (by omega) (by omega)
  have v29 := mv9 v26 (by decide) (by omega) (by omega) (by omega)
  have v109 := mv9 v106 (by decide) (by omega) (by omega) (by omega)
  have v129 := mv9 v126 (by decide) (by omega) (by omega) (by omega)
  have vM9 := mv9 vM (by decide) (by omega) (by omega) (by omega)
  have hn9 : m9.next = m7.next := by rw [n9, n8]
  -- `live 16`, `size - index`; `live 17`, `size - index - count`, into the `Move`'s `count`.
  obtain ⟨m10, R10, v16', I10, n10, e10⟩ := live_assign (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4) (i := 13)
    (x := 16) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.copy (.var 1)))
    (v := .int ((t.length - index : Nat) : Int)) I9 rfl
    (by rw [g7 16 (by decide), g6 16 (by decide), g5 16 (by decide), g3 16 (by decide), g2 16 (by decide),
          g1 16 (by decide)]
        exact lJ 16 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L7.set 16 m9.next) (b' := 4) (i' := 14) v109 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L7.set 16 m9.next) (b' := 4) (i' := 14) v19 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (by rw [sz]; exact sub_eval (by omega) hi))
    (holds64 (by omega))
  generalize hL10 : L7.set 16 m9.next = L10 at R10 v16' I10
  have g10 : ∀ y, y ≠ 16 → L10[y]? = L7[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m11, R11, v17, I11, n11, e11⟩ := live_assign (P := P) (o := orc) (k := k4) (fn := removeFn_2) (b := 4) (i := 15)
    (x := 17) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 16)) (.copy (.var 2)))
    (v := .int ((t.length - index - k : Nat) : Int)) I10 rfl
    (by rw [g10 17 (by decide), g7 17 (by decide), g6 17 (by decide), g5 17 (by decide), g3 17 (by decide),
          g2 17 (by decide), g1 17 (by decide)]
        exact lJ 17 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L10.set 17 m10.next) (b' := 4) (i' := 16) v16' (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L10.set 17 m10.next) (b' := 4) (i' := 16) (vmv (L' := L10) (b' := 4) (i' := 15) v29 (g10 2 (by decide))
        (e10 _ (by omega) (by omega))) (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (sub_eval (by omega) (by omega)))
    (holds64 (by omega))
  generalize hL11 : L10.set 17 m10.next = L11 at R11 v17 I11
  have g11 : ∀ y, y ≠ 17 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have e911 : ∀ c, c < m9.next → c ≠ m.next + 16 → c ≠ m.next + 17 → m11.blocks c = m9.blocks c := fun c lt a b' => by
    rw [e11 c b' (by omega), e10 c a (by omega)]
  have mv11 : ∀ {y c ty v}, Val m9 (F removeFn_2 L7 4 13) y c ty v → y ≠ 16 → y ≠ 17 → c < m9.next → c ≠ m.next + 16 →
      c ≠ m.next + 17 → Val m11 (F removeFn_2 L11 4 17) y c ty v := fun hv a b' lt c1 c2 =>
    vmv hv (by rw [g11 _ b', g10 _ a]) (e911 _ lt c1 c2)
  have hn10 := I10.next
  have vM11 := mv11 vM9 (by decide) (by decide) (by omega) (by omega) (by omega)
  have bM11 : m11.blocks m4.next = m9.blocks m4.next := e911 _ (by omega) (by omega) (by omega)
  obtain ⟨m12, st12, rd12, own12, size12, e12, I12, n12, ko12⟩ := at_step (P := P) (o := orc) (k := k4) (fn := removeFn_2)
    (b := 4) (i := 17) (off := 16) (ty := u64) (v := .int ((t.length - index - k : Nat) : Int)) I11 rfl vM11
    (Mem.Own.of_block_eq bM11 own9) (by omega) (by rw [bM11, size9, size8, size7]; decide) (rvalue_use v17.operand)
    (holds64 (by omega))
  have hn11 := I11.next
  -- What `moveBytes` reads: the span, from `storageMut()`, and the `Move`.
  have eb11 : m12.blocks m1.next = m4.blocks m1.next := by
    rw [e12 _ (by omega), e911 _ (by omega) (by omega) (by omega), e79 _ (by omega), e7 _ (by omega) (by omega),
      e46 _ (by omega) (by omega) (by omega)]
  have own11 : m12.Own m1.next := Mem.Own.of_block_eq eb11 (W4.keeps.own _ (by omega) own3)
  have vS12 : Val m12 (F removeFn_2 L11 4 18) 12 m2.next .ptr (.ptr m1.next 0 0) :=
    vmv (mv11 v129 (by decide) (by decide) (by omega) (by omega) (by omega)) rfl (e12 _ (by omega))
  have vM12 : Val m12 (F removeFn_2 L11 4 18) 14 m5.next .ptr (.ptr m4.next 0 0) := vmv vM11 rfl (e12 _ (by omega))
  have rM0 : m12.read (.ptr m4.next 0 0) u64 = some (.int ((index + k : Nat) : Int)) := by
    rw [ko12 0 u64 (Or.inl (by decide)), read_of_block_eq bM11, ko9 0 u64 (Or.inl (by decide))]; exact rd8
  have rM8 : m12.read (.ptr m4.next 8 0) u64 = some (.int index) := by
    rw [ko12 8 u64 (Or.inl (by decide)), read_of_block_eq bM11]; exact rd9
  have ownS : m12.Own bst := I12.keeps.owned bst blt id ownb
  have fitS : ost + (s.bytes.cap + 1) ≤ (m12.blocks bst).size := by
    rw [(I12.keeps.root bst _ blt id ownb.root).2.1]; exact fitb
  have ownM12 : m12.Own m4.next := own12
  have hn12 : m12.next = m11.next := n12
  -- `moveBytes(span, move)`.
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc) (s := St m12 k4 (F removeFn_2 L11 4 18))
    (spec_mb bst ost (s.bytes.cap + 1) (index + k) index (t.length - index - k)) rfl rfl rfl
    (by
      simp only [Mem.operands,
        op_at (k := 0) (ty := .ptr) vS12 own11 (by rw [read_of_block_eq eb11]; exact rp4),
        op_at (k := 8) (ty := u64) vS12 own11 (by rw [read_of_block_eq eb11]; exact rn4),
        op_at (k := 0) (ty := u64) vM12 ownM12 rM0, op_at (k := 8) (ty := u64) vM12 ownM12 rM8,
        op_at (k := 16) (ty := u64) vM12 ownM12 rd12, Res.ok_bind, Res.pure_eq]
      rfl)
    found_mb ⟨I12.fresh, rfl, by omega, ownS, fitS, by omega, by omega⟩
  cases r13 with
  | trap => exact hp13.elim
  | unwind _ => exact hp13.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨cp13, KO13, -, fresh13, dead13, next13⟩ := hp13
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  have inl23 : s.heap = false → t.length ≤ 23 := fun hs => by
    rcases (str_shape h).repr with ⟨-, -, le, -⟩ | ⟨hs', -⟩
    · omega
    · rw [hs] at hs'; cases hs'
  have I13 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m13 L11 :=
    (I12.weaken (by simp) (by simp)).call (KO13.weaken' (fun r hr => by
      simp only [List.mem_singleton] at hr
      subst hr
      rcases st0 with ⟨hs, rfl, rfl⟩ | ⟨hs, ow, rfl, -⟩
      · have := inl23 hs
        exact Or.inl ⟨(.ptr bst off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
      · exact Or.inr fun qb _ _ e => by cases e; exact ow) (fun _ h => h.elim)) dead13 fresh13 next13
  have S12 : StrAt m12 pb off s t := h.of_keepsAll fresh I12.keeps.all
  have sto12 : StoreAt m12 pb off s bst ost := st0.of_read fun _ => I12.keeps.read pb _ 0 .ptr plt id (by simp)
  obtain ⟨sh13, r013, r813, st13, tx13⟩ := moved S12 I12.fresh sto12 hkle cp13 KO13
  have hn13 := I13.next
  -- `dead 11`, `dead 13`.
  have l11 : L11[11]? = some m1.next := by
    rw [g11 11 (by decide), g10 11 (by decide), g7 11 (by decide), g6 11 (by decide), g5 11 (by decide),
      g3 11 (by decide)]; exact l112
  have l13 : L11[13]? = some m4.next := by
    rw [g11 13 (by decide), g10 13 (by decide), g7 13 (by decide), g6 13 (by decide)]; exact l135
  obtain ⟨std1, I14⟩ := step_dead (P := P) (o := orc) (k := k13) (fn := removeFn_2) (b := 4) (i := 19) I13 rfl l11
  obtain ⟨std2, I15⟩ := step_dead (P := P) (o := orc) (k := k13) (fn := removeFn_2) (b := 4) (i := 20) I14 rfl l13
  have e1315 : ∀ c, c ≠ m1.next → c ≠ m4.next → ((m13.endBlock m1.next).endBlock m4.next).blocks c = m13.blocks c :=
    fun c a b' => by rw [Mem.endBlock_other _ b', Mem.endBlock_other _ a]
  have mv15 : ∀ {y c ty v}, Val m9 (F removeFn_2 L7 4 13) y c ty v → y ≠ 16 → y ≠ 17 → c < m9.next →
      c ≠ m.next + 16 → c ≠ m.next + 17 → c ≠ m4.next → c ≠ m1.next → m.next ≤ c →
      Val ((m13.endBlock m1.next).endBlock m4.next) (F removeFn_2 L11 4 21) y c ty v := fun hv a b' lt c1 c2 c3 c4 c5 =>
    (((vmv (mv11 hv a b' lt c1 c2) rfl (e12 _ c3)).of_keepsOut KO13 (by omega) id
      (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr
        exact fun _ _ _ e => by cases e; omega)).of_block_eq (e1315 _ c4 c3)).retarget rfl rfl
  have hn9' : m.next + 18 < m9.next := by
    have := lt1; have := n2; have := n3; have := hW4; have := n5; have := n6; have := n7; have := n8; have := n9
    omega
  have v015 := mv15 v09 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have v215 := mv15 v29 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have v1015 := mv15 v109 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have hn15 : ((m13.endBlock m1.next).endBlock m4.next).next = m13.next := by simp only [Mem.endBlock_next]
  -- `live 18`, `size - count`.
  obtain ⟨m16, R16, v18', I16, n16, e16⟩ := live_assign (P := P) (o := orc) (k := k13) (fn := removeFn_2) (b := 4) (i := 21)
    (x := 18) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.copy (.var 2)))
    (v := .int ((t.length - k : Nat) : Int)) I15 rfl
    (by rw [g11 18 (by decide), g10 18 (by decide), g7 18 (by decide), g6 18 (by decide), g5 18 (by decide),
          g3 18 (by decide), g2 18 (by decide), g1 18 (by decide)]
        exact lJ 18 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L11.set 18 ((m13.endBlock m1.next).endBlock m4.next).next) (b' := 4) (i' := 22) v1015
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L11.set 18 ((m13.endBlock m1.next).endBlock m4.next).next) (b' := 4) (i' := 22) v215
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (by rw [sz]; exact sub_eval (by omega) (by omega)))
    (holds64 (by omega))
  generalize hL16 : L11.set 18 ((m13.endBlock m1.next).endBlock m4.next).next = L16 at R16 v18' I16
  have v016 : Val m16 (F removeFn_2 L16 4 23) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v015 (by rw [← hL16, List.getElem?_set_ne (by decide)]) (e16 _ (by omega) (by omega))
  -- The `String`'s blocks from `m13` to `m16`.
  have e1316 : ∀ c, c < m.next → m16.blocks c = m13.blocks c := fun c lt => by
    rw [e16 c (by omega) (by omega), e1315 c (by omega) (by omega)]
  have own13 : ∀ b, (b = pb ∨ (s.heap = true ∧ Owns m13 pb off b)) → b < m.next := fun b hb => by
    rcases hb with rfl | ⟨hs, ow⟩
    · exact plt
    · rcases st13 with ⟨hs', -⟩ | ⟨-, owb, -, -⟩
      · rw [hs] at hs'; cases hs'
      · rw [owns_unique ow owb]; exact blt
  have sh16 : Shape m16 pb off s := sh13.of_blocks fun b hb => e1316 b (own13 b hb)
  have r016 : m16.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    rw [read_of_block_eq (e1316 pb plt), r013, I12.keeps.read pb _ 0 .ptr plt id (by simp)]
  have r816 : s.heap = true → m16.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr := fun hs => by
    rw [read_of_block_eq (e1316 pb plt), r813 hs, I12.keeps.read pb _ 0 .ptr plt id (by simp)]
  have st16 : StoreAt m16 pb off s bst ost := st0.of_read r816
  -- The model: `remove` is `setSize(size - k)` of the moved bytes.
  obtain ⟨b1, hcap, hrem0⟩ := remove_split h.rep count hi
  have hrem : s.remove index count = ({ s with bytes := b1 } : TbcDs.Str).setSize (t.length - k) := by
    rw [hrem0, ← hk, ← sz]
  obtain ⟨s', hrm, rep'⟩ := (TbcDs.Str.remove_rep h.rep index count).1 hi
  rw [hk] at rep'
  have hinl1 : ({ s with bytes := b1 } : TbcDs.Str).heap = false →
      ({ s with bytes := b1 } : TbcDs.Str).bytes.cap = TbcDs.Str.inline := fun hs => by
    show b1.cap = _; rw [hcap]; exact h.rep.2.2.1 hs
  -- `setSize(size - count)`.
  obtain ⟨n17, r17, m17, hp17, ha17⟩ := call_rule (o := orc) (s := St m16 k13 (F removeFn_2 L16 4 23))
    (spec_ss pb off ({ s with bytes := b1 } : TbcDs.Str) (t.length - k)) rfl rfl rfl
    (by simp only [Mem.operands, v016.operand, v18'.operand, Res.ok_bind, Res.pure_eq]) found_ss
    ⟨I16.fresh, rfl, sh16.congr rfl hcap rfl, by show _ ≤ b1.cap; rw [hcap]; omega⟩
  cases r17 with
  | trap => exact hp17.elim
  | unwind _ => exact hp17.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp17.elim
  | none =>
  obtain ⟨s'', cs, hset, sh17, nul17, hc, KO17, fresh17, dead17, next17⟩ := hp17
  obtain ⟨k17, hs17⟩ := ha17.ret_ex
  have e' : s'' = s' := by rw [hrem, hset] at hrm; cases hrm; rfl
  subst e'
  have hn16 := I16.next
  -- `setSize` wrote its cells only: in the `String`'s 32 bytes, or its storage.
  have nst : s.heap = true → ∀ hb, Owns m16 pb off hb → hb = bst ∧ bst ≠ pb := fun hs hb ow => by
    rcases st16 with ⟨hs', -⟩ | ⟨-, owb, -, ne⟩
    · rw [hs] at hs'; cases hs'
    · exact ⟨owns_unique ow owb, ne⟩
  have hcO : ∀ r ∈ cs, (∃ r' ∈ [((.ptr pb off 0 : Value), 32)], Within r.1 r.2 r'.1 r'.2) ∨
      ∀ qb qoff qt, r.1 = .ptr qb qoff qt → Owns m pb off qb := fun r hr => by
    rcases hc with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · have := inl23 hs
      simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl <;> exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
    · simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl
      · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
      · refine Or.inr fun qb _ _ e => ?_
        cases e
        unfold Owns at ow ⊢; rw [← r816 hs]; exact ow
  have I17 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m17 L16 :=
    I16.call (KO17.weaken' hcO (fun _ h => h.elim)) dead17 fresh17 next17
  have plt16 : pb < m16.next := by omega
  have r017 : m17.read (.ptr pb off 0) .ptr = m16.read (.ptr pb off 0) .ptr := by
    refine KO17.read pb off 0 .ptr plt16 id ?_
    rcases hc with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · exact outs_cons (outside_ptr 8 rfl (Or.inr (Or.inl (by omega))))
        (outs_cons (outside_ptr 8 rfl (Or.inr (Or.inl (by omega)))) outs_nil)
    · obtain ⟨rfl, ne⟩ := nst hs hb ow
      exact outs_cons (outside_ptr 8 rfl (Or.inr (Or.inl (by omega)))) (outs_cons (outside_ptr 8 rfl (Or.inl ne.symm))
        outs_nil)
  have r817 : s.heap = true → m17.read (.ptr pb (off + 8) 0) .ptr = m16.read (.ptr pb (off + 8) 0) .ptr := fun hs => by
    refine KO17.read pb _ 0 .ptr plt16 id ?_
    rcases hc with ⟨hs', rfl⟩ | ⟨-, hb, ow, rfl⟩
    · rw [hs] at hs'; cases hs'
    · obtain ⟨rfl, ne⟩ := nst hs hb ow
      exact outs_cons (outside_ptr 8 rfl (Or.inr (Or.inl (by omega)))) (outs_cons (outside_ptr 8 rfl (Or.inl ne.symm))
        outs_nil)
  -- The return.
  have st24 : P.step orc (St m17 k17 (F removeFn_2 L16 4 24)) =
      { mem := m17.release (F removeFn_2 L16 4 24), made := k17, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R : Reach P orc (St mJ kJ (F removeFn_2 LJ 4 0)) _ :=
    R1.step st2 |>.trans R3 |>.trans ⟨n4, hs4⟩ |>.step (step_resume rfl) |>.step st5 |>.trans R6 |>.trans R7
      |>.step st8 |>.step st9 |>.trans R10 |>.trans R11 |>.step st12 |>.trans ⟨n13, hs13⟩ |>.step (step_resume rfl)
      |>.step std1 |>.step std2 |>.trans R16 |>.trans ⟨n17, hs17⟩ |>.step (step_resume rfl) |>.step st24
  obtain ⟨KF, freshF, deadF, nextF⟩ := I17.release (fr := F removeFn_2 L16 4 24) rfl
  have lowF : ∀ b, b < m.next → (m17.release (F removeFn_2 L16 4 24)).blocks b = m17.blocks b :=
    fun b lt => release_low (fr := F removeFn_2 L16 4 24) I17.above lt
  -- The `String`: `setSize` on the moved bytes.
  obtain ⟨s3, h3, hh3, hsz3, -⟩ := TbcDs.Str.setSize_ok (s := { s with bytes := b1 }) (n := t.length - k)
    (by show _ ≤ b1.cap; rw [hcap]; omega) hinl1
  have e3 : s3 = s'' := by rw [hset] at h3; cases h3; rfl
  rw [e3] at hh3 hsz3
  have b8 : Bytes8 (t.take index ++ t.drop (index + k)) := fun c hc' => h.bytes c (by
    rcases List.mem_append.1 hc' with h1 | h1
    · exact List.mem_of_mem_take h1
    · exact List.mem_of_mem_drop h1)
  have text16 : ∀ i (hi : i < (t.take index ++ t.drop (index + k)).length),
      ByteAt m16 pb off ({ s with bytes := b1 } : TbcDs.Str) i (sbyte (t.take index ++ t.drop (index + k))[i]) :=
    fun i hi => ⟨bst, ost, st16.dataOf, by rw [read_of_block_eq (e1316 bst blt)]; exact tx13 i hi⟩
  have SF := sized_of_setSize (sh16.congr (s1 := ({ s with bytes := b1 } : TbcDs.Str)) rfl hcap rfl) I16.fresh (by show _ ≤ b1.cap; rw [hcap]; omega) hc KO17 sh17
    nul17 hh3 hsz3 rep'.sized b8 text16
  have own17 : s.heap = true → ∀ b, Owns m17 pb off b → b < m.next := fun hs b ow => by
    refine str_owns_lt h fresh b ?_
    unfold Owns at ow ⊢; rw [← r816 hs, ← r817 hs]; exact ow
  have SA := (SF.of_blocks fun b hb => by
    rcases hb with rfl | ⟨hs, ow⟩
    · exact lowF _ plt
    · exact lowF _ (own17 (by rw [← hs, hh3]) b ow)).strAt (by rw [hsz3]; simp; omega)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s'', by rw [hrem]; exact hset, by unfold removed; rw [hk]; exact SA,
    ⟨KF, fun hb ow => ?_, ?_, freshF, deadF, nextF⟩⟩
  · cases hs : s.heap
    · exact absurd ow (str_no_owns h hs hb)
    · unfold Owns at ow ⊢; rw [read_of_block_eq (lowF _ plt), r817 hs, r816 hs]; exact ow
  · rw [read_of_block_eq (lowF _ plt), r017, r016]

set_option maxHeartbeats 16000000 in
/-- `remove(index, count)`: the check, the clamp, then `remove_tail`. -/
theorem remove_correct (P : Program) (found_sz : P.find sizeFn_2.name = some sizeFn_2)
    (found_sm : P.find storageMutFn.name = some storageMutFn) (found_mb : P.find moveBytesFn.name = some moveBytesFn)
    (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_mb : ∀ b o n fr to c, Triple P moveBytesFn (MovePre b o n fr to c) (MovePost b o fr to c))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n)) :
    ∀ pb off s t index count,
      Triple P removeFn_2 (RemovePre pb off s t index count) (RemovePost pb off s t index count) := by
  intro pb off s t index count orc m vs k ⟨⟨fresh, hvs, h⟩, ilt, clt⟩
  subst hvs
  have plt := h.lt fresh
  have sz := h.rep.1
  have szlt := str_size_lt h
  have acc : removeFn_2.accepts [.ptr pb off 0, .int index, .int count] = true := by
    simp [Func.accepts, removeFn_2, MemTy.admits, IntTy.holds]; omega
  have v0 : Val (m.allocLocals removeFn_2.locals [.ptr pb off 0, .int index, .int count]).1
      (F removeFn_2 (List.range' m.next 19) 0 0) 0 m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals removeFn_2.locals [.ptr pb off 0, .int index, .int count]).1
      (F removeFn_2 (List.range' m.next 19) 0 0) 1 (m.next + 1) u64 (.int index) := enter_param rfl rfl (holds64 ilt)
  have v2 : Val (m.allocLocals removeFn_2.locals [.ptr pb off 0, .int index, .int count]).1
      (F removeFn_2 (List.range' m.next 19) 0 0) 2 (m.next + 2) u64 (.int count) := enter_param rfl rfl (holds64 clt)
  have I0 : Inv [] (fun _ => False) m (m.allocLocals removeFn_2.locals [.ptr pb off 0, .int index, .int count]).1
      (List.range' m.next 19) := Inv.enter fresh
  have nextE : (m.allocLocals removeFn_2.locals [.ptr pb off 0, .int index, .int count]).1.next = m.next + 19 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F removeFn_2 (List.range' m.next 19) 0 0)) (RemovePost pb off s t index count m _)
  generalize (m.allocLocals removeFn_2.locals [.ptr pb off 0, .int index, .int count]).1 = mE at v0 v1 v2 I0 nextE ⊢
  generalize hL0 : List.range' m.next 19 = L0 at v0 v1 v2 I0 ⊢
  have l0 : ∀ x, x < 19 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  -- `live 3`, `index` into it.
  obtain ⟨m1, R1, v3, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := removeFn_2) (b := 0) (i := 0)
    (x := 3) (ty := u64) (rv := .use (.copy (.var 1))) (v := .int index) I0 rfl (l0 3 (by decide)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L0.set 3 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds64 ilt)
  generalize hL1 : L0.set 3 mE.next = L1 at R1 v3 I1
  have g1 : ∀ y, y ≠ 3 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F removeFn_2 L1 0 2) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F removeFn_2 L1 0 2) 1 (m.next + 1) u64 (.int index) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  have v21 : Val m1 (F removeFn_2 L1 0 2) 2 (m.next + 2) u64 (.int count) :=
    vmv v2 (g1 2 (by decide)) (e1 _ (by omega) (by omega))
  -- `live 4`, `size()` into it.
  obtain ⟨m2, k2, R2, v4, I2, KO2, lt2⟩ := live_call (P := P) (o := orc) (k := k) (fn := removeFn_2) (b := 0) (i := 2)
    (x := 4) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I1 rfl (by rw [g1 4 (by decide)]; exact l0 4 (by decide))
    rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L1.set 4 m1.next) (b' := 0) (i' := 3) v01 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
    (fun _ _ _ hp => post_size hp) (holds64 (by omega))
  generalize hL2 : L1.set 4 m1.next = L2 at R2 v4 I2
  have g2 : ∀ y, y ≠ 4 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v02 := vmvO (L' := L2) (b' := 0) (i' := 4) v01 (g2 0 (by decide)) KO2 (by omega) (by omega)
  have v12 := vmvO (L' := L2) (b' := 0) (i' := 4) v11 (g2 1 (by decide)) KO2 (by omega) (by omega)
  have v22 := vmvO (L' := L2) (b' := 0) (i' := 4) v21 (g2 2 (by decide)) KO2 (by omega) (by omega)
  have v32 := vmvO (L' := L2) (b' := 0) (i' := 4) v3 (g2 3 (by decide)) KO2 (by omega) (by omega)
  -- `live 5`, `index <= size` into it.
  obtain ⟨m3, R3, v5, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := removeFn_2) (b := 0) (i := 4)
    (x := 5) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4)))
    (v := .int (if index ≤ s.size then 1 else 0)) I2 rfl
    (by rw [g2 5 (by decide), g1 5 (by decide)]; exact l0 5 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L2.set 5 m2.next) (b' := 0) (i' := 5) v32 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L2.set 5 m2.next) (b' := 0) (i' := 5) v4 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (le_eval ilt (by omega)))
    (by split <;> rfl)
  generalize hL3 : L2.set 5 m2.next = L3 at R3 v5 I3
  have g3 : ∀ y, y ≠ 5 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have v03 : Val m3 (F removeFn_2 L3 0 6) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v02 (g3 0 (by decide)) (e3 _ (by omega) (by omega))
  have v13 : Val m3 (F removeFn_2 L3 0 6) 1 (m.next + 1) u64 (.int index) :=
    vmv v12 (g3 1 (by decide)) (e3 _ (by omega) (by omega))
  have v23 : Val m3 (F removeFn_2 L3 0 6) 2 (m.next + 2) u64 (.int count) :=
    vmv v22 (g3 2 (by decide)) (e3 _ (by omega) (by omega))
  have R : Reach P orc (St mE k (F removeFn_2 L0 0 0)) (St m3 k2 (F removeFn_2 L3 0 6)) := R1.trans R2 |>.trans R3
  have hn3 := I3.next
  by_cases hle : index ≤ t.length
  · have stB : P.step orc (St m3 k2 (F removeFn_2 L3 0 6)) = St m3 k2 (F removeFn_2 L3 2 0) := by
      rw [step_branch' rfl v5.int]; simp [show index ≤ s.size by omega]
    -- `live 6`, the rest.
    obtain ⟨m4, st4, sl6, I4, n4, e4, -⟩ := live_val (P := P) (o := orc) (k := k2) (fn := removeFn_2) (b := 2) (i := 0)
      (x := 6) (ty := u64) I3 rfl (by rw [g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; exact l0 6 (by decide)) rfl
    generalize hL4 : L3.set 6 m3.next = L4 at st4 sl6 I4
    have g4 : ∀ y, y ≠ 6 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    have v04 : Val m4 (F removeFn_2 L4 2 1) 0 m.next .ptr (.ptr pb off 0) :=
      vmv v03 (g4 0 (by decide)) (e4 _ (by omega) (by omega))
    have v14 : Val m4 (F removeFn_2 L4 2 1) 1 (m.next + 1) u64 (.int index) :=
      vmv v13 (g4 1 (by decide)) (e4 _ (by omega) (by omega))
    have v24 : Val m4 (F removeFn_2 L4 2 1) 2 (m.next + 2) u64 (.int count) :=
      vmv v23 (g4 2 (by decide)) (e4 _ (by omega) (by omega))
    -- `live 7`, `size()` into it.
    obtain ⟨m5, k5, R5, v7, I5, KO5, lt5⟩ := live_call (P := P) (o := orc) (k := k2) (fn := removeFn_2) (b := 2)
      (i := 1) (x := 7) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I4 rfl
      (by rw [g4 7 (by decide), g3 7 (by decide), g2 7 (by decide), g1 7 (by decide)]; exact l0 7 (by decide)) rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L4.set 7 m4.next) (b' := 2) (i' := 2) v04 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_sz (spec_sz pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
      (fun _ _ _ hp => post_size hp) (holds64 (by omega))
    generalize hL5 : L4.set 7 m4.next = L5 at R5 v7 I5
    have g5 : ∀ y, y ≠ 7 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
    have hn4 := I4.next
    have v05 := vmvO (L' := L5) (b' := 2) (i' := 3) v04 (g5 0 (by decide)) KO5 (by omega) (by omega)
    have v15 := vmvO (L' := L5) (b' := 2) (i' := 3) v14 (g5 1 (by decide)) KO5 (by omega) (by omega)
    have v25 := vmvO (L' := L5) (b' := 2) (i' := 3) v24 (g5 2 (by decide)) KO5 (by omega) (by omega)
    have sl65 := smvO (L' := L5) (b' := 2) (i' := 3) sl6 (g5 6 (by decide)) KO5 (by omega) (by omega)
    -- `live 8`, `size - index` into it, and into the rest.
    obtain ⟨m6, R6, v8, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k5) (fn := removeFn_2) (b := 2) (i := 3)
      (x := 8) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 7)) (.copy (.var 1)))
      (v := .int ((t.length - index : Nat) : Int)) I5 rfl
      (by rw [g5 8 (by decide), g4 8 (by decide), g3 8 (by decide), g2 8 (by decide), g1 8 (by decide)]
          exact l0 8 (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L5.set 8 m5.next) (b' := 2) (i' := 4) v7 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (vmv (L' := L5.set 8 m5.next) (b' := 2) (i' := 4) v15 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (by rw [sz]; exact sub_eval (by omega) hle))
      (holds64 (by omega))
    generalize hL6 : L5.set 8 m5.next = L6 at R6 v8 I6
    have g6 : ∀ y, y ≠ 8 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
    have hn5 := I5.next
    obtain ⟨m7, st7, v6, I7, n7, e7⟩ := assign_var (P := P) (o := orc) (k := k5) I6
      (smv sl65 (g6 6 (by decide)) (e6 _ (by omega) (by omega))) (by omega) rfl (rvalue_use v8.operand) (holds64 (by omega))
    have v07 : Val m7 (F removeFn_2 L6 2 6) 0 m.next .ptr (.ptr pb off 0) :=
      vmv v05 (g6 0 (by decide)) (by rw [e7 _ (by omega), e6 _ (by omega) (by omega)])
    have v17 : Val m7 (F removeFn_2 L6 2 6) 1 (m.next + 1) u64 (.int index) :=
      vmv v15 (g6 1 (by decide)) (by rw [e7 _ (by omega), e6 _ (by omega) (by omega)])
    have v27 : Val m7 (F removeFn_2 L6 2 6) 2 (m.next + 2) u64 (.int count) :=
      vmv v25 (g6 2 (by decide)) (by rw [e7 _ (by omega), e6 _ (by omega) (by omega)])
    have hn6 := I6.next
    -- `live 9`, `rest < count` into it.
    obtain ⟨m8, R8, v9, I8, n8, e8⟩ := live_assign (P := P) (o := orc) (k := k5) (fn := removeFn_2) (b := 2) (i := 6)
      (x := 9) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 6)) (.copy (.var 2)))
      (v := .int (if t.length - index < count then 1 else 0)) I7 rfl
      (by rw [g6 9 (by decide), g5 9 (by decide), g4 9 (by decide), g3 9 (by decide), g2 9 (by decide),
            g1 9 (by decide)]
          exact l0 9 (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L6.set 9 m7.next) (b' := 2) (i' := 7) v6 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (vmv (L' := L6.set 9 m7.next) (b' := 2) (i' := 7) v27 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (lt_eval (by omega) clt))
      (by split <;> rfl)
    generalize hL8 : L6.set 9 m7.next = L8 at R8 v9 I8
    have g8 : ∀ y, y ≠ 9 → L8[y]? = L6[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
    have hn7 := I7.next
    have mv8 : ∀ {y c ty v}, Val m7 (F removeFn_2 L6 2 6) y c ty v → y ≠ 9 → c < m7.next → c ≠ m.next + 9 →
        ∀ b' i', Val m8 (F removeFn_2 L8 b' i') y c ty v := fun hv a lt c1 b' i' =>
      vmv hv (g8 _ a) (e8 _ c1 (by omega))
    have lJ : ∀ x, 10 ≤ x → x < 19 → L8[x]? = some (m.next + x) := fun x h1 h2 => by
      rw [g8 x (by omega), g6 x (by omega), g5 x (by omega), g4 x (by omega), g3 x (by omega), g2 x (by omega),
        g1 x (by omega)]
      exact l0 x h2
    have I8' : Inv [] (fun _ => False) m m8 L8 := I8
    have RB : Reach P orc (St mE k (F removeFn_2 L0 0 0)) (St m8 k5 (F removeFn_2 L8 2 8)) :=
      R.step stB |>.step st4 |>.trans R5 |>.trans R6 |>.step st7 |>.trans R8
    by_cases lt : t.length - index < count
    · -- Fewer follow: the count clamped to them.
      have stB2 : P.step orc (St m8 k5 (F removeFn_2 L8 2 8)) = St m8 k5 (F removeFn_2 L8 3 0) := by
        rw [step_branch' rfl v9.int]; simp [lt]
      have sl28 : Slot m8 (F removeFn_2 L8 3 0) 2 (m.next + 2) u64 := (mv8 v27 (by decide) (by omega) (by omega) 3 0).toSlot
      obtain ⟨m9, st9, v29, I9, n9, e9⟩ := assign_var (P := P) (o := orc) (k := k5) I8 sl28 (by omega) rfl
        (rvalue_use (mv8 v6 (by decide) (by omega) (by omega) 3 0).operand) (holds64 (by omega))
      have stG : P.step orc (St m9 k5 (F removeFn_2 L8 3 1)) = St m9 k5 (F removeFn_2 L8 4 0) := step_goto' rfl
      refine (RB.step stB2 |>.step st9 |>.step stG).fin (remove_tail P found_sz found_sm found_mb found_ss spec_sz spec_sm
        spec_mb spec_ss fresh h I9 hle ?_ ?_ ?_ lJ)
      · exact (vmv (mv8 v07 (by decide) (by omega) (by omega) 3 0) rfl (e9 _ (by omega))).retarget rfl rfl
      · exact (vmv (mv8 v17 (by decide) (by omega) (by omega) 3 0) rfl (e9 _ (by omega))).retarget rfl rfl
      · rw [Nat.min_eq_right (by omega)]; exact v29.retarget rfl rfl
    · -- The count as it is.
      have stB2 : P.step orc (St m8 k5 (F removeFn_2 L8 2 8)) = St m8 k5 (F removeFn_2 L8 4 0) := by
        rw [step_branch' rfl v9.int]; simp [lt]
      refine (RB.step stB2).fin (remove_tail P found_sz found_sm found_mb found_ss spec_sz spec_sm
        spec_mb spec_ss fresh h I8 hle (mv8 v07 (by decide) (by omega) (by omega) 4 0)
        (mv8 v17 (by decide) (by omega) (by omega) 4 0) ?_ lJ)
      rw [Nat.min_eq_left (by omega)]; exact mv8 v27 (by decide) (by omega) (by omega) 4 0
  · -- Past the size: `TELAR_CHECK` traps.
    have stB : P.step orc (St m3 k2 (F removeFn_2 L3 0 6)) = St m3 k2 (F removeFn_2 L3 1 0) := by
      rw [step_branch' rfl v5.int]; simp [show ¬index ≤ s.size by omega]
    have stT := step_trap' (P := P) (o := orc) (k := k2) (m := m3) (more := []) (fr := F removeFn_2 L3 1 0) rfl
    exact (R.step stB |>.step stT).done (r := .trap) ⟨by simp, rfl⟩
      ⟨(TbcDs.Str.remove_rep h.rep index count).2 (by omega), I3.keeps.all⟩

/-! ## Over the lowered program -/

theorem found_moveBytesFn' : program.find moveBytesFn.name = some moveBytesFn := by decide +kernel
theorem found_removeFn_2' : program.find removeFn_2.name = some removeFn_2 := by decide +kernel

theorem remove_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (index count : Nat) :
    Triple program removeFn_2 (RemovePre pb off s t index count) (RemovePost pb off s t index count) :=
  remove_correct program found_sizeFn_2 found_storageMutFn' found_moveBytesFn' found_setSizeFn' size_program
    storageMut_program moveBytes_program setSize_program pb off s t index count

end TbcHeap.Lowered.StringRemove
