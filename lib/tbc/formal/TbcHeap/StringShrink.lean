import TbcHeap.StringAppend
import TbcHeap.MoveClone
import TbcDs.StringShrink

/-!
# `ds::String<SystemAllocator>::shrinkToFit()`, as lowered

The triple of `shrinkToFit` (`shrinkToFitFn_2`) against `TbcDs.Str.shrinkToFit` (`TbcDs/StringShrink.lean`):

- inline, or on the heap with its capacity already `roundedCapacity(size)`, it only loads;
- on the heap with spare capacity and at most 23 bytes, back inline: `copyShort` of the bytes into the record
  variable `Representation shorter` (local 9, through `bytes.viewMut()` and `std::span<char>`), `release()` of the
  storage, the union's trivial copy assignment as a `memcpy` of its 24 bytes, then `setInlineSize(size)`
  (`sk_inline`);
- with more bytes, `reallocate(roundedCapacity(size), {})` (`sk_grow`).

`roundedCapacity` throws `std::bad_array_new_length` past the maximum, where `TbcDs` traps; `reallocate`
`std::bad_alloc` on `malloc`'s null. It also proves `std::span<const char>(string_view&&)` (`spanMove_program`),
which `view()`'s temporary reaches, as `StringAppend.spanView_core` proves it.
-/

namespace TbcHeap.Lowered.StringShrink

section Leaves
open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.StringCopy
open TbcHeap.Lowered.MapInt (IndexPre IndexPost fput leaf_load_globals leaf_write_globals leaf_live_assign leaf_live_low
  leaf_live_call leafIdFn leaf_id_core leafToAddrFn leaf_toAddr_core leafSpanFn leafSpanOverFn leaf_inside16 leaf_span_tail
  leaf_spanCtor_core LeafShape leaf_load_shape leaf_field_core LeafSizeShapePost leaf_size_core leaf_size_view
  LeafIndexPost leaf_index_weaken leafIndexFn leaf_index_core leaf_shape_keeps leaf_index_keeps leaf_view_tail
  LeafDataPost leaf_dataShape leaf_data_keeps bits_byte_of_read bits_keepsOut_of_keeps bits_inv_endBlock
  bits_field_store bits_rvalue_shift)
open TbcHeap.Lowered.StringAppend
open TbcHeap.Lowered.StringAccess (PtrFieldPre)
open TbcHeap.Flow (operands_cons operands_nil u64_lt)
open TbcHeap.Lowered.BoxInt (u64 Fits)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-- `span<const char>(string_view&&)`: the view's data and size, lowered as `span<const char>(string_view&)`
is. -/
theorem spanMove_program (r v p : Value) (n : Nat) :
    Triple program spanFn_3 (SpanViewPre r v p n) (SpanCtorPost r p n) :=
  spanView_core spanFn_3.name spanFn_3.display r v p n

end Leaves

section Shrink
open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.StringCopy
open TbcHeap.Lowered.MapInt (IndexPre IndexPost fput leaf_load_globals leaf_write_globals leaf_live_assign leaf_live_low
  leaf_live_call leafIdFn leaf_id_core leafToAddrFn leaf_toAddr_core leafSpanFn leafSpanOverFn leaf_inside16 leaf_span_tail
  leaf_spanCtor_core LeafShape leaf_load_shape leaf_field_core LeafSizeShapePost leaf_size_core leaf_size_view
  LeafIndexPost leaf_index_weaken leafIndexFn leaf_index_core leaf_shape_keeps leaf_index_keeps leaf_view_tail
  LeafDataPost leaf_dataShape leaf_data_keeps bits_byte_of_read bits_keepsOut_of_keeps bits_inv_endBlock
  bits_field_store bits_rvalue_shift)
open TbcHeap.Lowered.StringAppend
open TbcHeap.Lowered.StringAccess (PtrFieldPre)
open TbcHeap.Flow (operands_cons operands_nil u64_lt)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval add_eval)
open TbcHeap.Flow (wrap64)
open TbcHeap.Flow (Reach Reach.one Reach.trans Reach.step Reach.done Fin F St holds64 operands_cons operands_nil vmv
  vmvO live_val live_obj live_assign step_dead assign_at within_ptr store_next op_at own_lt)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## The specification -/

/-- What `shrinkToFit()` needs: the `String`, and `std::ranges::data` and `size` loaded, which
`std::span<const char>(view())` reads on the path back inline. -/
def ShrinkPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [] m vs ∧ (∃ g, m.globals dataGlobal.name = some g) ∧ (∃ g, m.globals sizeGlobal.name = some g)

/-- `shrinkToFit()`: the `String` holds its text, as `TbcDs`'s `shrinkToFit` gives it, its allocator as it was:
inline, or with its capacity already rounded, as it was, having only loaded; back inline, the old storage freed
and nothing allocated; or in new storage, a block from `m.next` on, the old freed. `std::bad_array_new_length`
where `shrinkToFit` traps, and `std::bad_alloc` on `malloc`'s null, only where it reallocates more than 23 bytes,
its capacity not already rounded, and does not trap, leave it as it was. -/
def ShrinkPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.shrinkToFit maximum = .ok s' ∧ StrAt m' pb off s' t ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ Rewrites pb off m m' ∧
      ((s' = s ∧ Loads m m') ∨
        (s.heap = true ∧ s'.heap = false ∧ (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
          m'.DeadFrom m.next) ∨
        (s.heap = true ∧ s'.heap = true ∧ (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
          ∃ hb, Owns m' pb off hb ∧ m.next ≤ hb))
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ s.shrinkToFit maximum = .trap) ∨
      (e = "std::bad_alloc" ∧ s.heap = true ∧ TbcDs.Str.inline < t.length ∧
        (∀ c, TbcDs.Str.rounded maximum t.length = .ok c → s.bytes.cap ≠ c) ∧ s.shrinkToFit maximum ≠ .trap)) ∧
      Intact pb off s t m m'
  | _, _ => False

/-! ## What the `String` keeps -/

/-- A return of a frame that only loaded: the `String` as it was. -/
theorem unchanged_of {m0 m1 : Mem} {fr : Frame} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {vs : List Value}
    (I : Inv [] (fun _ => False) m0 m1 fr.locals) (h : StrAt m0 pb off s t) (fresh : m0.Fresh)
    (e : s.shrinkToFit maximum = .ok s) : ShrinkPost pb off s t m0 vs (.ret none) (m1.release fr) := by
  obtain ⟨kF, freshF, deadF, nextF⟩ := I.release (fr := fr) rfl
  have ld : Loads m0 (m1.release fr) := Loads.of_all kF.all freshF nextF deadF
  have plt := h.lt fresh
  have ow : ∀ hb, Owns m0 pb off hb → Owns (m1.release fr) pb off hb := fun hb o => by
    unfold Owns at o ⊢; rw [ld.read _ _ _ _ plt]; exact o
  exact ⟨s, e, strKeeps h fresh kF.all, ld.read _ _ _ _ plt,
    ⟨KeepsOut.of_loads ld (Nat.le_refl _), fun hb o => Or.inl (ow hb o),
      fun b le al => absurd al (by rw [deadF b le]; simp), freshF, nextF⟩, Or.inl ⟨rfl, ld⟩⟩


/-- A `String`'s text is shorter than its capacity, below `2^62`. -/
theorem StrAt.len_lt {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    t.length < 2 ^ 62 := by
  obtain ⟨sz, le, inl, -⟩ := h.rep
  rcases h.repr with ⟨hs, -⟩ | ⟨-, c1, -⟩
  · have := inl hs; simp [TbcDs.Str.inline] at this; omega
  · omega

/-- `reallocate` leaves the string on the heap. -/
theorem realloc_heap {s s' : TbcDs.Str} {cap : Nat} {x : List Char} (h : s.reallocate cap x = .ok s') :
    s'.heap = true := by
  unfold TbcDs.Str.reallocate at h
  cases h1 : s.bytes.readN 0 s.size <;> simp only [h1, Res.trap_bind, Res.ub_bind, Res.ok_bind] at h <;> try cases h
  rename_i cur
  cases h2 : (TbcDs.Bytes.fresh cap).writeN 0 (cur ++ x) <;> simp only [h2, Res.trap_bind, Res.ub_bind, Res.ok_bind] at h <;>
    try cases h
  rename_i b
  cases h3 : b.write (cur ++ x).length '\x00' <;> simp only [h3, Res.trap_bind, Res.ub_bind, Res.ok_bind, Res.pure_eq] at h <;>
    try cases h
  rfl

theorem shrink_grow {s : TbcDs.Str} {cap : Nat} (hs : s.heap = true) (hr : TbcDs.Str.rounded maximum s.size = .ok cap)
    (ne : s.bytes.cap ≠ cap) (fit : ¬s.size ≤ 23) : s.shrinkToFit maximum = s.reallocate cap [] := by
  simp [TbcDs.Str.shrinkToFit, hs, hr, ne, TbcDs.Str.inline, fit]

/-! ## Block 5: `reallocate(roundedCapacity(size), {})` -/

set_option maxHeartbeats 8000000 in
theorem sk_grow (P : Program)
    (found_rc : P.find roundedCapacityFn.name = some roundedCapacityFn)
    (found_vn : P.find basic_string_viewFn_2.name = some basic_string_viewFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_rc : ∀ c, Triple P roundedCapacityFn (RoundedPre c) (RoundedPost c))
    (spec_vn : ∀ r, Triple P basic_string_viewFn_2 (ViewNullPre r) (ViewNullPost r))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    {pb off cap b7 : Nat} {s : TbcDs.Str} {t : List Char} {m0 m : Mem} {L : List Nat} {o : Oracle} {k : Nat}
    {vs0 : List Value}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (hs : s.heap = true)
    (hr : TbcDs.Str.rounded maximum t.length = .ok cap) (ne : s.bytes.cap ≠ cap) (fit : 23 < t.length)
    (I : Inv [] (fun _ => False) m0 m L) (hm : m0.next + 26 ≤ m.next)
    (v0 : Val m (F shrinkToFitFn_2 L 5 0) 0 m0.next .ptr (.ptr pb off 0))
    (v7 : Val m (F shrinkToFitFn_2 L 5 0) 7 b7 u64 (.int t.length)) (b7lo : m0.next + 26 ≤ b7) (b7hi : b7 < m.next)
    (l23 : L[23]? = some (m0.next + 23)) (l24 : L[24]? = some (m0.next + 24)) (l25 : L[25]? = some (m0.next + 25)) :
    Fin P o (St m k (F shrinkToFitFn_2 L 5 0))
      (fun r m' => ShrinkPost pb off s t m0 vs0 r m' ∧ (s.shrinkToFit maximum ≠ .trap → Granted o r)) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have sz := h0.rep.1
  have len : 25 < L.length := Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at l25; cases l25
  obtain ⟨cle, clt⟩ := rounded_lt hr
  have hmodel : s.shrinkToFit maximum = s.reallocate cap [] := shrink_grow hs (by rw [sz]; exact hr) ne (by omega)
  -- `live 23`, `roundedCapacity(size)` into it.
  obtain ⟨m1, k1, R1, v23, I1, K1, lt1⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := shrinkToFitFn_2)
    (callee := roundedCapacityFn) (b := 5) (i := 0) (x := 23) (ty := u64) (U := .int cap) I rfl l23 rfl rfl
    (fun m' e => operands_cons (vmv (L' := L.set 23 m.next) (b' := 5) (i' := 1) v7 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_rc (spec_rc t.length) (fun m' I' _ => ⟨I'.fresh, rfl, by have := StrAt.len_lt h0; omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨c', hc, e, u⟩ => rw [hr] at hc; cases hc; exact ⟨by rw [e], u.loads⟩
      | .unwind _, ⟨_, hc, _⟩ => rw [hr] at hc; cases hc)
    (holds64 (by omega))
  generalize hL1 : L.set 23 m.next = L1 at R1 v23 I1
  have g1 : ∀ y, y ≠ 23 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  -- `live 24`, the empty view; `live 25`, `&24`.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := o) (k := k1) (fn := shrinkToFitFn_2) (b := 5)
    (i := 2) I1 rfl (by rw [g1 24 (by decide)]; exact l24) rfl
  generalize hL2 : L1.set 24 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 24 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have l224 : L2[24]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self (by rw [← hL1]; simp; omega)
  obtain ⟨m3, R3, v25, I3, n3, e3⟩ := live_assign (P := P) (o := o) (k := k1) (fn := shrinkToFitFn_2) (b := 5) (i := 3)
    (x := 25) (ty := .ptr) (rv := .use (.addr 24)) (v := .ptr m1.next 0 0) I2 rfl
    (by rw [g2 25 (by decide), g1 25 (by decide)]; exact l25) rfl rfl
    (fun m' _ => by
      have : (L2.set 25 m2.next)[24]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l224]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 25 m2.next = L3 at R3 v25 I3
  have g3 : ∀ y, y ≠ 25 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 : m2.next = m1.next + 1 := n2
  have hn3 : m3.next = m2.next + 1 := n3
  have v03 : Val m3 (F shrinkToFitFn_2 L3 5 5) 0 m0.next .ptr (.ptr pb off 0) :=
    vmv (vmvO (L' := L1) (b' := 5) (i' := 2) v0 (g1 0 (by decide)) K1 (by omega) (by omega))
      (by rw [g3 0 (by decide), g2 0 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have v233 : Val m3 (F shrinkToFitFn_2 L3 5 5) 23 m.next u64 (.int cap) :=
    vmv v23 (by rw [g3 23 (by decide), g2 23 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have own3 : m3.Own m1.next := Mem.Own.of_block_eq (e3 _ (by omega) (by omega)) own2
  have size3 : (m3.blocks m1.next).size = 16 := by rw [e3 _ (by omega) (by omega)]; exact size2
  -- `string_view()` into 24.
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := o) (s := St m3 k1 (F shrinkToFitFn_2 L3 5 5))
    (spec_vn (.ptr m1.next 0 0)) rfl rfl rfl (operands_cons v25.operand operands_nil) found_vn
    ⟨I3.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own3.root 0, fun _ _ _ e => by cases e; rw [size3]; decide⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp4.elim
  | none =>
  obtain ⟨rp, rn, W⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have R4 : Reach P o (St m k (F shrinkToFitFn_2 L 5 0)) (St m4 k4 (F shrinkToFitFn_2 L3 5 6)) :=
    (((R1.step st2).trans R3).trans ⟨n4, hs4⟩).step (step_resume rfl)
  have hn3' := I3.next
  have K4 : KeepsAll m0.next m3 m4 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W.keeps.mono hn3') fun _ _ _ e => by cases e; omega
  have I4 : Inv [] (fun _ => False) m0 m4 L3 :=
    I3.call' (KeepsOut.of_all K4) (fun b lt d => W.keeps.dead b lt d) W.dead W.fresh W.next
  have mv4 : ∀ {y c ty v}, Val m3 (F shrinkToFitFn_2 L3 5 5) y c ty v → c < m3.next → c ≠ m1.next →
      Val m4 (F shrinkToFitFn_2 L3 5 6) y c ty v :=
    fun h lt ne => (h.of_keeps W.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v04 := mv4 v03 (by omega) (by omega)
  have v234 := mv4 v233 (by omega) (by omega)
  have v254 := mv4 v25 (by omega) (by omega)
  have own4 : m4.Own m1.next := W.keeps.own _ (by show m1.next < m3.next; omega) own3
  have S4 : StrAt m4 pb off s t := strKeeps h0 fresh0 I4.keeps.all
  -- `reallocate(capacity, {})`.
  have rq : m4.read (.ptr m1.next (0 + 0) 0) .ptr = some .null := rp
  have rl : m4.read (.ptr m1.next (0 + 8) 0) u64 = some (.int 0) := rn
  obtain ⟨n5, r5, m5, ⟨hp5, granted⟩, ha5⟩ := call_rule_oracle (o := o) (s := St m4 k4 (F shrinkToFitFn_2 L3 5 6))
    (spec_re pb off s t cap .null []) rfl rfl rfl
    (by simp only [Mem.operands, v04.operand, v234.operand, op_at v254 own4 rq, op_at v254 own4 rl, Res.ok_bind,
      Res.pure_eq]; rfl) found_re
    ⟨⟨I4.fresh, rfl, S4⟩, by simp; omega, clt, rfl, nofun, Or.inl rfl⟩
  have hn4 : m3.next ≤ m4.next := W.next
  cases r5 with
  | trap => exact hp5.elim
  | unwind e =>
    obtain ⟨he, -, ka, fr5, dd5, nx5⟩ := hp5
    have hs5 := ha5.unwind_eq
    rw [unwindInto_out rfl] at hs5
    have I5 : Inv [] (fun _ => False) m0 m5 L3 := I4.call (KeepsOut.of_all ka) dd5 fr5 nx5
    refine (R4.trans ⟨n5, hs5⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inr ⟨he, hs, by simp [TbcDs.Str.inline]; omega, fun c hc => by rw [hr] at hc; cases hc; exact ne, ?_⟩, intact_of (fr := F shrinkToFitFn_2 L3 5 6) I5 h0 fresh0⟩,
        fun _ => granted⟩
    obtain ⟨s', hre, -⟩ := TbcDs.Str.reallocate_rep h0.rep [] (cap := cap) (by simp; omega)
    rw [hmodel, hre]; nofun
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨s', hb, hre, S5, ow5, le5, freed5, mem5, RW⟩ := hp5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have l24' : L3[24]? = some m1.next := by rw [g3 24 (by decide)]; exact l224
  have st6 : P.step o (St m5 k5 (F shrinkToFitFn_2 L3 5 7)) = St (m5.endBlock m1.next) k5 (F shrinkToFitFn_2 L3 5 8) :=
    step_stmt rfl (by simp) (by simp only [Mem.exec, l24']; rfl)
  have st7 : P.step o (St (m5.endBlock m1.next) k5 (F shrinkToFitFn_2 L3 5 8)) =
      { mem := (m5.endBlock m1.next).release (F shrinkToFitFn_2 L3 5 8), made := k5, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R7 := (((R4.trans ⟨n5, hs5⟩).step (step_resume rfl)).step st6).step st7
  have locs : ∀ b ∈ L3, m0.next ≤ b ∧ b < m4.next := fun b hb => ⟨I4.above b hb, I4.below b hb⟩
  have rel : ∀ b, (b < m0.next ∨ m4.next ≤ b) →
      ((m5.endBlock m1.next).release (F shrinkToFitFn_2 L3 5 8)).blocks b = m5.blocks b := fun b hb => by
    rw [Mem.release_other _ (F shrinkToFitFn_2 L3 5 8) (fun hm => by have := locs b hm; omega),
      Mem.endBlock_other _ (by omega)]
  have owns_iff : ∀ b, Owns m4 pb off b ↔ Owns m0 pb off b := fun b => by
    unfold Owns; rw [I4.keeps.read pb _ 0 .ptr plt id (by simp)]
  refine R7.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by rw [hmodel]; exact hre, ?_,
    by rw [read_of_block_eq (rel pb (Or.inl plt)), mem5, I4.keeps.read pb _ 0 .ptr plt id (by simp)],
    ⟨?_, ?_, ?_, ?_, ?_⟩, Or.inr (Or.inr ⟨hs, ?_, fun hb' ow => ?_, hb, ?_, by omega⟩)⟩, fun _ _ _ e => by cases e⟩
  · refine strBlocks (by simpa using S5) (rel pb (Or.inl plt)) fun b ow => rel b (Or.inr ?_)
    unfold Owns at ow ow5; rw [ow5] at ow; cases ow; exact le5
  · exact (I4.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m0 pb off) (by simp) (by simp)).trans
      ((RW.keeps.mono I4.next).weaken (by simp) fun b o => (owns_iff b).1 o) |>.trans
      (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
  · intro hb' ow
    have hlt := (StrAt.owns h0 fresh0 ow).2.2.1
    rcases RW.old hb' ((owns_iff hb').2 ow) with o5 | d5
    · left; unfold Owns at o5 ⊢; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact o5
    · right; rw [rel hb' (Or.inl hlt)]; exact d5
  · intro b le alv
    by_cases hm : b ∈ L3
    · rw [Mem.release_local _ (F shrinkToFitFn_2 L3 5 8) hm] at alv; cases alv
    · rw [Mem.release_other _ (F shrinkToFitFn_2 L3 5 8) hm] at alv
      by_cases e24 : b = m1.next
      · subst e24; simp [Mem.endBlock] at alv
      · rw [Mem.endBlock_other _ e24] at alv
        by_cases lt : b < m4.next
        · exfalso
          cases hm2 : (m4.blocks b).alive with
          | true => exact hm (I4.conf b le hm2)
          | false => rw [RW.keeps.dead b lt hm2] at alv; cases alv
        · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact RW.new b (by omega) alv
  · exact (RW.fresh.endBlock _).release _
  · simp only [Mem.release_next, Mem.endBlock_next]; have := RW.next; omega
  · exact realloc_heap hre
  · rw [rel hb' (Or.inl (StrAt.owns h0 fresh0 ow).2.2.1)]; exact freed5 hb' ((owns_iff hb').2 ow)
  · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact ow5

/-! ## Block 4: back inline through `Representation shorter` -/

theorem shrink_inline {s : TbcDs.Str} {t : List Char} {cap : Nat} (h : s.Rep t) (hs : s.heap = true)
    (hr : TbcDs.Str.rounded maximum s.size = .ok cap) (ne : s.bytes.cap ≠ cap) (fit : s.size ≤ 23) :
    s.shrinkToFit maximum = TbcDs.Str.ofText maximum t := by
  have e : s.shrinkToFit maximum = (do let t' ← s.bytes.readN 0 s.size; TbcDs.Str.ofText maximum t') := by
    simp [TbcDs.Str.shrinkToFit, hs, hr, ne, TbcDs.Str.inline, fit]
  rw [e, h.read, Res.ok_bind]

/-- A store of the `String`'s bytes from `j`, within its 32, keeps a frame's invariant of any owned blocks. -/
theorem inv_strO {m0 m m' : Mem} {L : List Nat} {pb off j w : Nat} {own : Nat → Prop}
    (I : Inv (SRs pb off) own m0 m L) (k : Keeps m.next m m' (.ptr pb (off + j) 0) w)
    (kd : ∀ b, b < m.next → (m.blocks b).alive = false → (m'.blocks b).alive = false) (d : m'.DeadFrom m.next)
    (fresh : m'.Fresh) (next : m.next ≤ m'.next) (hb : j + w ≤ 32) : Inv (SRs pb off) own m0 m' L :=
  I.call' ((KeepsOut.of_keeps (rs := [(.ptr pb (off + j) 0, w)]) (own := own) (k.mono I.next)
    ⟨w, List.mem_singleton_self _, Nat.le_refl _⟩).weaken'
      (fun r hr => Or.inl ⟨_, List.mem_singleton_self _, by
        simp only [List.mem_singleton] at hr; subst hr; exact within_ptr (by omega) (by omega)⟩) (fun _ h => h))
    kd d fresh next

local notation "SF" => shrinkToFitFn_2

set_option maxHeartbeats 16000000 in
theorem sk_inline (P : Program) (nm : P.find "memcpy" = none)
    (found_vm : P.find viewMutFn_3.name = some viewMutFn_3) (found_sp : P.find spanFn.name = some spanFn)
    (found_vw : P.find viewFn_2.name = some viewFn_2) (found_sv : P.find spanFn_3.name = some spanFn_3)
    (found_cs : P.find copyShortFn.name = some copyShortFn) (found_rl : P.find releaseFn_2.name = some releaseFn_2)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_vm : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sp : ∀ r a p, Triple P spanFn (Span24Pre r a p) (SpanCtorPost r p 24))
    (spec_vw : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_sv : ∀ r v p n, Triple P spanFn_3 (SpanViewPre r v p n) (SpanCtorPost r p n))
    (spec_cs : ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x))
    (spec_rl : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    {pb off cap b7 : Nat} {s : TbcDs.Str} {t : List Char} {m0 m : Mem} {L : List Nat} {o : Oracle} {k : Nat}
    {vs0 : List Value}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (hs : s.heap = true)
    (hr : TbcDs.Str.rounded maximum t.length = .ok cap) (ne : s.bytes.cap ≠ cap) (fit : t.length ≤ 23)
    (I : Inv [] (fun _ => False) m0 m L) (hm : m0.next + 26 ≤ m.next)
    (v0 : Val m (F SF L 4 0) 0 m0.next .ptr (.ptr pb off 0))
    (v7 : Val m (F SF L 4 0) 7 b7 u64 (.int t.length)) (b7lo : m0.next + 26 ≤ b7) (b7hi : b7 < m.next)
    (lx : ∀ y, 9 ≤ y → y ≤ 22 → L[y]? = some (m0.next + y))
    (gd : ∃ g, m.globals dataGlobal.name = some g) (gs : ∃ g, m.globals sizeGlobal.name = some g) :
    Fin P o (St m k (F SF L 4 0))
      (fun r m' => ShrinkPost pb off s t m0 vs0 r m' ∧ (s.shrinkToFit maximum ≠ .trap → Granted o r)) := by
  have plt := h0.lt fresh0
  have hn := I.next
  have sz := h0.rep.1
  obtain ⟨-, c1, c2, hb, hbne, r8, r16, r24, ht⟩ := h0.repr.resolve_left fun h => by rw [h.1] at hs; cases hs
  have hblt := own_lt ht.own fresh0
  have tcap : t.length ≤ s.bytes.cap := by have := h0.rep.2.1; omega
  have lenL : 22 < L.length := Nat.lt_of_not_le fun h => by
    have := lx 22 (by decide) (by decide); rw [List.getElem?_eq_none h] at this; cases this
  -- `live 9`, `shorter`; `live 10`, `&9`.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 0)
    I rfl (lx 9 (by decide) (by decide)) rfl
  generalize hL1 : L.set 9 m.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 9 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l9 : L1[9]? = some m.next := by rw [← hL1]; exact List.getElem?_set_self (by omega)
  obtain ⟨m2, R2, v10, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 1)
    (x := 10) (ty := .ptr) (rv := .use (.addr 9)) (v := .ptr m.next 0 0) I1 rfl
    (by rw [g1 10 (by decide)]; exact lx 10 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 10 m1.next)[9]? = some m.next := by rw [List.getElem?_set_ne (by decide), l9]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 10 m1.next = L2 at R2 v10 I2
  have g2 : ∀ y, y ≠ 10 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 11`, the `span<char>`; `live 12`, `&11`.
  obtain ⟨m3, st3, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 3)
    I2 rfl (by rw [g2 11 (by decide), g1 11 (by decide)]; exact lx 11 (by decide) (by decide)) rfl
  generalize hL3 : L2.set 11 m2.next = L3 at st3 I3
  have g3 : ∀ y, y ≠ 11 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have l11 : L3[11]? = some m2.next := by
    rw [← hL3]; exact List.getElem?_set_self (by rw [← hL2, ← hL1]; simp; omega)
  obtain ⟨m4, R4, v12, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 4)
    (x := 12) (ty := .ptr) (rv := .use (.addr 11)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3 12 (by decide), g2 12 (by decide), g1 12 (by decide)]; exact lx 12 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 12 m3.next)[11]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l11]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 12 m3.next = L4 at R4 v12 I4
  have g4 : ∀ y, y ≠ 12 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 13`, the `span<char, 24>`; `live 14`, `&13`.
  obtain ⟨m5, st5, own5, size5, I5, n5, e5⟩ := live_obj (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 6)
    I4 rfl (by rw [g4 13 (by decide), g3 13 (by decide), g2 13 (by decide), g1 13 (by decide)]; exact lx 13 (by decide) (by decide)) rfl
  generalize hL5 : L4.set 13 m4.next = L5 at st5 I5
  have g5 : ∀ y, y ≠ 13 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have l13 : L5[13]? = some m4.next := by
    rw [← hL5]; exact List.getElem?_set_self (by rw [← hL4, ← hL3, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m6, R6, v14, I6, n6, e6⟩ := live_assign (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 7)
    (x := 14) (ty := .ptr) (rv := .use (.addr 13)) (v := .ptr m4.next 0 0) I5 rfl
    (by rw [g5 14 (by decide), g4 14 (by decide), g3 14 (by decide), g2 14 (by decide), g1 14 (by decide)]; exact lx 14 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L5.set 14 m5.next)[13]? = some m4.next := by rw [List.getElem?_set_ne (by decide), l13]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL6 : L5.set 14 m5.next = L6 at R6 v14 I6
  have g6 : ∀ y, y ≠ 14 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m1.next = m.next + 1 := n1
  have hn2 : m2.next = m1.next + 1 := n2
  have hn3 : m3.next = m2.next + 1 := n3
  have hn4 : m4.next = m3.next + 1 := n4
  have hn5 : m5.next = m4.next + 1 := n5
  have hn6 : m6.next = m5.next + 1 := n6
  -- `live 15`, `&shorter.bytes`.
  have v10' : Val m6 (F SF L6 4 9) 10 m1.next .ptr (.ptr m.next 0 0) :=
    vmv v10 (by rw [g6 10 (by decide), g5 10 (by decide), g4 10 (by decide), g3 10 (by decide)])
      (by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), e4 _ (by omega) (by omega),
        e3 _ (by omega) (by omega)])
  have own6 : m6.Own m.next := own1.of_block_eq (by
    rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), e4 _ (by omega) (by omega),
      e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have size6 : (m6.blocks m.next).size = 24 := by
    rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), e4 _ (by omega) (by omega),
      e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)]; exact size1
  obtain ⟨m7, R7, v15, I7, n7, e7⟩ := live_assign (P := P) (o := o) (k := k) (fn := SF) (b := 4) (i := 9)
    (x := 15) (ty := .ptr) (rv := .offset (.copy (.var 10)) (.const 0) 1) (v := .ptr m.next 0 0) I6 rfl
    (by rw [g6 15 (by decide), g5 15 (by decide), g4 15 (by decide), g3 15 (by decide), g2 15 (by decide),
      g1 15 (by decide)]; exact lx 15 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_offset' (vmv (L' := L6.set 15 m6.next) (b' := 4) (i' := 10) v10' (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand (int_const 0)
      (offset_in (t := 0) (off := 0) 0
        (by rw [e _ (by omega) (by omega)]; exact own6.1) (by rw [e _ (by omega) (by omega), size6]; omega))) rfl
  generalize hL7 : L6.set 15 m6.next = L7 at R7 v15 I7
  have g7 : ∀ y, y ≠ 15 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have hn7 : m7.next = m6.next + 1 := n7
  -- `bytes.viewMut()` into 13.
  have own7m : m7.Own m.next := own6.of_block_eq (e7 _ (by omega) (by omega))
  have size7m : (m7.blocks m.next).size = 24 := by rw [e7 _ (by omega) (by omega)]; exact size6
  have own74 : m7.Own m4.next := own5.of_block_eq (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)])
  have size74 : (m7.blocks m4.next).size = 8 := by
    rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)]; exact size5
  have v14' : Val m7 (F SF L7 4 11) 14 m5.next .ptr (.ptr m4.next 0 0) :=
    vmv v14 (g7 14 (by decide)) (e7 _ (by omega) (by omega))
  obtain ⟨n8, r8', m8, hp8, ha8⟩ := call_rule (o := o) (s := St m7 k (F SF L7 4 11))
    (spec_vm (.ptr m4.next 0 0) (.ptr m.next 0 0)) rfl rfl rfl
    (operands_cons v14'.operand (operands_cons v15.operand operands_nil)) found_vm
    ⟨I7.fresh, rfl, BoxInt.Mem.Root.canWrite own74.root 0, fun _ _ _ e => by cases e; rw [size74]; decide,
      ⟨m.next, 0, 0, rfl, own7m.1, by rw [size7m]; omega⟩⟩
  cases r8' with
  | trap => exact hp8.elim
  | unwind _ => exact hp8.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp8.elim
  | none =>
  obtain ⟨rp8, W8⟩ := hp8
  replace W8 : Writes m7 m8 (.ptr m4.next 0 0) 8 := W8
  obtain ⟨k8, hs8⟩ := ha8.ret_ex
  have I8 : Inv [] (fun _ => False) m0 m8 L7 := inv_local' I7 W8 (by omega)
  have hn8 := W8.next
  have own84 : m8.Own m4.next := W8.keeps.own _ (by omega) own74
  -- `span<char>(span<char, 24>)` into 11.
  have own72 : m7.Own m2.next := own3.of_block_eq (by
    rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), e4 _ (by omega) (by omega)])
  have size72 : (m7.blocks m2.next).size = 16 := by
    rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), e4 _ (by omega) (by omega)]
    exact size3
  have own82 : m8.Own m2.next := W8.keeps.own _ (by omega) own72
  have size82 : (m8.blocks m2.next).size = 16 := by rw [(W8.keeps.root _ _ (by omega) own72.root).2.1, size72]
  have v12' : Val m8 (F SF L7 4 12) 12 m3.next .ptr (.ptr m2.next 0 0) :=
    ((vmv (L' := L7) (b' := 4) (i' := 11) v12 (by rw [g7 12 (by decide), g6 12 (by decide), g5 12 (by decide)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])).of_keeps W8.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next
  have v14'' : Val m8 (F SF L7 4 12) 14 m5.next .ptr (.ptr m4.next 0 0) :=
    (v14'.of_keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := o) (s := St m8 k8 (F SF L7 4 12))
    (spec_sp (.ptr m2.next 0 0) (.ptr m4.next 0 0) (.ptr m.next 0 0)) rfl rfl rfl
    (operands_cons v12'.operand (operands_cons v14''.operand operands_nil)) found_sp
    ⟨W8.fresh, rfl, BoxInt.Mem.Root.canWrite own82.root 0, fun _ _ _ e => by cases e; rw [size82]; decide,
      own84.root.canRead 0, rp8, rfl, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  cases r9 with
  | trap => exact hp9.elim
  | unwind _ => exact hp9.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp9.elim
  | none =>
  obtain ⟨rp9, rn9, W9⟩ := hp9
  replace W9 : Writes m8 m9 (.ptr m2.next 0 0) 16 := W9
  obtain ⟨k9, hs9⟩ := ha9.ret_ex
  have I9 : Inv [] (fun _ => False) m0 m9 L7 := inv_local' I8 W9 (by omega)
  have hn9 := W9.next
  have own92 : m9.Own m2.next := W9.keeps.own _ (by omega) own82
  have v12'' : Val m9 (F SF L7 4 13) 12 m3.next .ptr (.ptr m2.next 0 0) :=
    (v12'.of_keeps W9.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  -- `live 16`, the data; `live 17`, 24.
  obtain ⟨m10, R10, v16, I10, n10, e10⟩ := live_assign (P := P) (o := o) (k := k9) (fn := SF) (b := 4) (i := 13)
    (x := 16) (ty := .ptr) (rv := .use (.copy (.«at» 12 0 .ptr))) (v := .ptr m.next 0 0) I9 rfl
    (by rw [g7 16 (by decide), g6 16 (by decide), g5 16 (by decide), g4 16 (by decide), g3 16 (by decide),
      g2 16 (by decide), g1 16 (by decide)]; exact lx 16 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_use (op_at (vmv (L' := L7.set 16 m9.next) (b' := 4) (i' := 14) v12''
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (own92.of_block_eq (e _ (by omega) (by omega)))
      (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp9))) rfl
  generalize hL10 : L7.set 16 m9.next = L10 at R10 v16 I10
  have g10 : ∀ y, y ≠ 16 → L10[y]? = L7[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have hn10 : m10.next = m9.next + 1 := n10
  obtain ⟨m11, R11, v17, I11, n11, e11⟩ := live_assign (P := P) (o := o) (k := k9) (fn := SF) (b := 4) (i := 15)
    (x := 17) (ty := u64) (rv := .use (.copy (.«at» 12 8 u64))) (v := .int ((24 : Nat) : Int)) I10 rfl
    (by rw [g10 17 (by decide), g7 17 (by decide), g6 17 (by decide), g5 17 (by decide), g4 17 (by decide),
      g3 17 (by decide), g2 17 (by decide), g1 17 (by decide)]; exact lx 17 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_use (op_at (vmv (L' := L10.set 17 m10.next) (b' := 4) (i' := 16) v12''
      (by rw [List.getElem?_set_ne (by decide), g10 12 (by decide)])
      (by rw [e _ (by omega) (by omega), e10 _ (by omega) (by omega)]))
      (own92.of_block_eq (by rw [e _ (by omega) (by omega), e10 _ (by omega) (by omega)]))
      (by rw [read_of_block_eq (e _ (by omega) (by omega)), read_of_block_eq (e10 _ (by omega) (by omega))]; exact rn9)))
    (by decide)
  generalize hL11 : L10.set 17 m10.next = L11 at R11 v17 I11
  have g11 : ∀ y, y ≠ 17 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have hn11 : m11.next = m10.next + 1 := n11
  -- `live 18`, the `span<const char>`; `live 19`, `&18`; `live 20`, the view; `live 21`, `&20`.
  obtain ⟨m12, st12, own12, size12, I12, n12, e12⟩ := live_obj (P := P) (o := o) (k := k9) (fn := SF) (b := 4)
    (i := 17) I11 rfl (by rw [g11 18 (by decide), g10 18 (by decide), g7 18 (by decide), g6 18 (by decide),
      g5 18 (by decide), g4 18 (by decide), g3 18 (by decide), g2 18 (by decide), g1 18 (by decide)]; exact lx 18 (by decide) (by decide)) rfl
  generalize hL12 : L11.set 18 m11.next = L12 at st12 I12
  have g12 : ∀ y, y ≠ 18 → L12[y]? = L11[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  have l18 : L12[18]? = some m11.next := by
    rw [← hL12]; exact List.getElem?_set_self (by
      rw [← hL11, ← hL10, ← hL7, ← hL6, ← hL5, ← hL4, ← hL3, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m13, R13, v19, I13, n13, e13⟩ := live_assign (P := P) (o := o) (k := k9) (fn := SF) (b := 4) (i := 18)
    (x := 19) (ty := .ptr) (rv := .use (.addr 18)) (v := .ptr m11.next 0 0) I12 rfl
    (by rw [g12 19 (by decide), g11 19 (by decide), g10 19 (by decide), g7 19 (by decide), g6 19 (by decide),
      g5 19 (by decide), g4 19 (by decide), g3 19 (by decide), g2 19 (by decide), g1 19 (by decide)]; exact lx 19 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L12.set 19 m12.next)[18]? = some m11.next := by rw [List.getElem?_set_ne (by decide), l18]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL13 : L12.set 19 m12.next = L13 at R13 v19 I13
  have g13 : ∀ y, y ≠ 19 → L13[y]? = L12[y]? := fun y ne => by rw [← hL13, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m14, st14, own14, size14, I14, n14, e14⟩ := live_obj (P := P) (o := o) (k := k9) (fn := SF) (b := 4)
    (i := 20) I13 rfl (by rw [g13 20 (by decide), g12 20 (by decide), g11 20 (by decide), g10 20 (by decide),
      g7 20 (by decide), g6 20 (by decide), g5 20 (by decide), g4 20 (by decide), g3 20 (by decide), g2 20 (by decide),
      g1 20 (by decide)]; exact lx 20 (by decide) (by decide)) rfl
  generalize hL14 : L13.set 20 m13.next = L14 at st14 I14
  have g14 : ∀ y, y ≠ 20 → L14[y]? = L13[y]? := fun y ne => by rw [← hL14, List.getElem?_set_ne (Ne.symm ne)]
  have l20 : L14[20]? = some m13.next := by
    rw [← hL14]; exact List.getElem?_set_self (by
      rw [← hL13, ← hL12, ← hL11, ← hL10, ← hL7, ← hL6, ← hL5, ← hL4, ← hL3, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m15, R15, v21, I15, n15, e15⟩ := live_assign (P := P) (o := o) (k := k9) (fn := SF) (b := 4) (i := 21)
    (x := 21) (ty := .ptr) (rv := .use (.addr 20)) (v := .ptr m13.next 0 0) I14 rfl
    (by rw [g14 21 (by decide), g13 21 (by decide), g12 21 (by decide), g11 21 (by decide), g10 21 (by decide),
      g7 21 (by decide), g6 21 (by decide), g5 21 (by decide), g4 21 (by decide), g3 21 (by decide), g2 21 (by decide),
      g1 21 (by decide)]; exact lx 21 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L14.set 21 m14.next)[20]? = some m13.next := by rw [List.getElem?_set_ne (by decide), l20]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL15 : L14.set 21 m14.next = L15 at R15 v21 I15
  have g15 : ∀ y, y ≠ 21 → L15[y]? = L14[y]? := fun y ne => by rw [← hL15, List.getElem?_set_ne (Ne.symm ne)]
  have hn12 : m12.next = m11.next + 1 := n12
  have hn13 : m13.next = m12.next + 1 := n13
  have hn14 : m14.next = m13.next + 1 := n14
  have hn15 : m15.next = m14.next + 1 := n15
  -- What the calls below see of the blocks below `m.next` but the block's locals.
  have hm8 := W8.next
  have KC : ∀ c, c < m.next → (c < m0.next + 9 ∨ m0.next + 22 ≤ c) → KeepsB m m15 c := fun c lt hc =>
    ((((((((((((((KeepsB.blk (e1 c (by omega) (by omega))).trans (KeepsB.blk (e2 c (by omega) (by omega)))).trans
      (KeepsB.blk (e3 c (by omega) (by omega)))).trans (KeepsB.blk (e4 c (by omega) (by omega)))).trans
      (KeepsB.blk (e5 c (by omega) (by omega)))).trans (KeepsB.blk (e6 c (by omega) (by omega)))).trans
      (KeepsB.blk (e7 c (by omega) (by omega)))).trans (KeepsB.keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.keeps W9.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.blk (e10 c (by omega) (by omega)))).trans (KeepsB.blk (e11 c (by omega) (by omega)))).trans
      (KeepsB.blk (e12 c (by omega) (by omega)))).trans (KeepsB.blk (e13 c (by omega) (by omega)))).trans
      (KeepsB.blk (e14 c (by omega) (by omega)))).trans (KeepsB.blk (e15 c (by omega) (by omega)))
  have gL : ∀ y, y < 9 ∨ 22 ≤ y → L15[y]? = L[y]? := fun y hy => by
    rw [g15 y (by omega), g14 y (by omega), g13 y (by omega), g12 y (by omega), g11 y (by omega), g10 y (by omega),
      g7 y (by omega), g6 y (by omega), g5 y (by omega), g4 y (by omega), g3 y (by omega), g2 y (by omega),
      g1 y (by omega)]
  have v0a : Val m15 (F SF L15 4 23) 0 m0.next .ptr (.ptr pb off 0) :=
    (KC m0.next (by omega) (by omega)).val v0 (gL 0 (by omega))
  have v7a : Val m15 (F SF L15 4 23) 7 b7 u64 (.int t.length) := (KC b7 b7hi (by omega)).val v7 (gL 7 (by omega))
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m0 m' L' → ∀ b o ty, b < m0.next →
      m'.read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty := fun I' b o ty lt => I'.keeps.read b o 0 ty lt id (by simp)
  have ownI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m0 m' L' → ∀ b, b < m0.next → m0.Own b →
      m'.Own b ∧ (m'.blocks b).size = (m0.blocks b).size :=
    fun I' b lt ow => ⟨I'.keeps.owned b lt id ow, (I'.keeps.root b _ lt id ow.root).2.1⟩
  have owns0 : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m0 m' L' → ∀ b, Owns m' pb off b → b = hb :=
    fun I' b ow => by unfold Owns at ow; rw [rdI I' _ _ _ plt, r8] at ow; cases ow; rfl
  -- `view()` into 20.
  have own15 : m15.Own m13.next := own14.of_block_eq (e15 _ (by omega) (by omega))
  have size15 : (m15.blocks m13.next).size = 16 := by rw [e15 _ (by omega) (by omega)]; exact size14
  have S15 : StrAt m15 pb off s t := strKeeps h0 fresh0 I15.keeps.all
  have v21' : Val m15 (F SF L15 4 23) 21 m14.next .ptr (.ptr m13.next 0 0) := v21
  obtain ⟨n16, r16', m16, hp16, ha16⟩ := call_rule (o := o) (s := St m15 k9 (F SF L15 4 23))
    (spec_vw (.ptr m13.next 0 0) pb off s t) rfl rfl rfl
    (operands_cons v21'.operand (operands_cons v0a.operand operands_nil)) found_vw
    ⟨I15.fresh, rfl, S15, BoxInt.Mem.Root.canWrite own15.root 0, fun _ _ _ e => by cases e; rw [size15]; decide,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      fun hb' ow _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; rw [owns0 I15 hb' ow]; omega⟩
  cases r16' with
  | trap => exact hp16.elim
  | unwind _ => exact hp16.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp16.elim
  | none =>
  obtain ⟨p16, dO, rp16, rn16, -, W16⟩ := hp16
  replace W16 : Writes m15 m16 (.ptr m13.next 0 0) 16 := W16
  obtain ⟨k16, hs16⟩ := ha16.ret_ex
  have hp16 : p16 = .ptr hb 0 0 := by
    rcases dO with ⟨h', -⟩ | ⟨-, hb', ow, e⟩
    · rw [h'] at hs; cases hs
    · rw [e, owns0 I15 hb' ow]
  subst hp16
  have I16 : Inv [] (fun _ => False) m0 m16 L15 := inv_local' I15 W16 (by omega)
  have hn16 := W16.next
  have own16 : m16.Own m13.next := W16.keeps.own _ (by omega) own15
  -- `span<const char>(view)` into 18.
  have own1511 : m15.Own m11.next := own12.of_block_eq (by
    rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega), e13 _ (by omega) (by omega)])
  have size1511 : (m15.blocks m11.next).size = 16 := by
    rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega), e13 _ (by omega) (by omega)]; exact size12
  have own1611 : m16.Own m11.next := W16.keeps.own _ (by omega) own1511
  have size1611 : (m16.blocks m11.next).size = 16 := by
    rw [(W16.keeps.root _ _ (by omega) own1511.root).2.1, size1511]
  have v19' : Val m16 (F SF L15 4 24) 19 m12.next .ptr (.ptr m11.next 0 0) :=
    ((vmv (L' := L15) (b' := 4) (i' := 23) v19 (by rw [g15 19 (by decide), g14 19 (by decide)])
      (by rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega)])).of_keeps W16.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next
  have v21'' : Val m16 (F SF L15 4 24) 21 m14.next .ptr (.ptr m13.next 0 0) :=
    (v21'.of_keeps W16.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have R16 : Reach P o (St m k (F SF L 4 0)) (St m16 k16 (F SF L15 4 24)) :=
    (Reach.one st1) |>.trans R2 |>.step st3 |>.trans R4 |>.step st5 |>.trans R6 |>.trans R7 |>.trans ⟨n8, hs8⟩
      |>.step (step_resume rfl) |>.trans ⟨n9, hs9⟩ |>.step (step_resume rfl) |>.trans R10 |>.trans R11 |>.step st12
      |>.trans R13 |>.step st14 |>.trans R15 |>.trans ⟨n16, hs16⟩ |>.step (step_resume rfl)
  have gl16 : m16.globals = m.globals := Flow.Reach.globals R16
  obtain ⟨g1, hg1⟩ := gd
  obtain ⟨g2, hg2⟩ := gs
  obtain ⟨n17, r17, m17, hp17, ha17⟩ := call_rule (o := o) (s := St m16 k16 (F SF L15 4 24))
    (spec_sv (.ptr m11.next 0 0) (.ptr m13.next 0 0) (.ptr hb 0 0) s.size) rfl rfl rfl
    (operands_cons v19'.operand (operands_cons v21''.operand operands_nil)) found_sv
    ⟨W16.fresh, rfl, BoxInt.Mem.Root.canWrite own1611.root 0, fun _ _ _ e => by cases e; rw [size1611]; decide,
      own16.root.canRead 0, rp16, rn16, rfl, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      ⟨g1, by rw [gl16]; exact hg1⟩, ⟨g2, by rw [gl16]; exact hg2⟩⟩
  cases r17 with
  | trap => exact hp17.elim
  | unwind _ => exact hp17.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp17.elim
  | none =>
  obtain ⟨rp17, rn17, W17⟩ := hp17
  replace W17 : Writes m16 m17 (.ptr m11.next 0 0) 16 := W17
  obtain ⟨k17, hs17⟩ := ha17.ret_ex
  have I17 : Inv [] (fun _ => False) m0 m17 L15 := inv_local' I16 W17 (by omega)
  have hn17 := W17.next
  have own17 : m17.Own m11.next := W17.keeps.own _ (by omega) own1611
  -- `copyShort(target, view)`.
  have v16' : Val m17 (F SF L15 4 25) 16 m9.next .ptr (.ptr m.next 0 0) :=
    (((vmv (L' := L15) (b' := 4) (i' := 23) v16
      (by rw [g15 16 (by decide), g14 16 (by decide), g13 16 (by decide), g12 16 (by decide), g11 16 (by decide)])
      (by rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega), e13 _ (by omega) (by omega),
        e12 _ (by omega) (by omega), e11 _ (by omega) (by omega)])).of_keeps W16.keeps
      (by omega) fun _ _ _ e => by cases e; omega).of_keeps W17.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v17' : Val m17 (F SF L15 4 25) 17 m10.next u64 (.int ((24 : Nat) : Int)) :=
    (((vmv (L' := L15) (b' := 4) (i' := 23) v17
      (by rw [g15 17 (by decide), g14 17 (by decide), g13 17 (by decide), g12 17 (by decide)])
      (by rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega), e13 _ (by omega) (by omega),
        e12 _ (by omega) (by omega)])).of_keeps W16.keeps
      (by omega) fun _ _ _ e => by cases e; omega).of_keeps W17.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v19'' : Val m17 (F SF L15 4 25) 19 m12.next .ptr (.ptr m11.next 0 0) :=
    (v19'.of_keeps W17.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have KM : KeepsB m7 m17 m.next :=
    (((((((((KeepsB.keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega).trans
      (KeepsB.keeps W9.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.blk (e10 _ (by omega) (by omega)))).trans (KeepsB.blk (e11 _ (by omega) (by omega)))).trans
      (KeepsB.blk (e12 _ (by omega) (by omega)))).trans (KeepsB.blk (e13 _ (by omega) (by omega)))).trans
      (KeepsB.blk (e14 _ (by omega) (by omega)))).trans (KeepsB.blk (e15 _ (by omega) (by omega)))).trans
      (KeepsB.keeps W16.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.keeps W17.keeps (by omega) fun _ _ _ e => by cases e; omega)
  have own17m : m17.Own m.next := (KM.own own7m).1
  have size17m : (m17.blocks m.next).size = 24 := by rw [(KM.own own7m).2, size7m]
  have ohb17 := ownI I17 hb hblt ht.own
  have src : t.length = 0 ∨ ∃ sb so stg, Value.ptr hb 0 0 = .ptr sb so stg ∧ m17.CanRead (.ptr hb 0 0) ∧
      so + t.length ≤ (m17.blocks sb).size ∧ ∀ i < t.length, m17.read (.ptr sb (so + i) stg) i8 = some (.int (chars t i)) :=
    Or.inr ⟨hb, 0, 0, rfl, ohb17.1.root.canRead 0, by rw [ohb17.2, ht.size]; omega, fun i hi => by
      rw [rdI I17 _ _ _ hblt, chars_eq hi]; exact ht.text.1 i hi⟩
  have rp17' : m17.read (.ptr m11.next (0 + 0) 0) .ptr = some (.ptr hb 0 0) := rp17
  have rn17' : m17.read (.ptr m11.next (0 + 8) 0) u64 = some (.int s.size) := rn17
  obtain ⟨n18, r18, m18, hp18, ha18⟩ := call_rule (o := o) (s := St m17 k17 (F SF L15 4 25))
    (spec_cs m.next 0 24 (.ptr hb 0 0) t.length (chars t)) rfl rfl rfl
    (operands_cons v16'.operand (operands_cons v17'.operand (operands_cons (op_at v19'' own17 rp17')
      (operands_cons (by rw [sz] at rn17'; exact op_at v19'' own17 rn17') operands_nil)))) found_cs
    ⟨I17.fresh, rfl, fit, by omega, by decide, own17m, by rw [size17m]; omega, rfl, src⟩
  cases r18 with
  | trap => exact hp18.elim
  | unwind _ => exact hp18.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp18.elim
  | none =>
  obtain ⟨bytes18, W18⟩ := hp18
  replace W18 : Writes m17 m18 (.ptr m.next 0 0) t.length := W18
  obtain ⟨k18, hs18⟩ := ha18.ret_ex
  have I18 : Inv [] (fun _ => False) m0 m18 L15 := inv_local' I17 W18 (by omega)
  have hn18 := W18.next
  -- `dead 13`, `dead 11`, `dead 20`, `dead 18`.
  have d13 : L15[13]? = some m4.next := by
    rw [g15 13 (by decide), g14 13 (by decide), g13 13 (by decide), g12 13 (by decide), g11 13 (by decide),
      g10 13 (by decide), g7 13 (by decide), g6 13 (by decide)]; exact l13
  have d11 : L15[11]? = some m2.next := by
    rw [g15 11 (by decide), g14 11 (by decide), g13 11 (by decide), g12 11 (by decide), g11 11 (by decide),
      g10 11 (by decide), g7 11 (by decide), g6 11 (by decide), g5 11 (by decide), g4 11 (by decide)]; exact l11
  have d20 : L15[20]? = some m13.next := by rw [g15 20 (by decide)]; exact l20
  have d18 : L15[18]? = some m11.next := by rw [g15 18 (by decide), g14 18 (by decide), g13 18 (by decide)]; exact l18
  obtain ⟨std1, ID1⟩ := step_dead (P := P) (o := o) (k := k18) (fn := SF) (b := 4) (i := 26) I18 rfl d13
  obtain ⟨std2, ID2⟩ := step_dead (P := P) (o := o) (k := k18) (fn := SF) (b := 4) (i := 27) ID1 rfl d11
  obtain ⟨std3, ID3⟩ := step_dead (P := P) (o := o) (k := k18) (fn := SF) (b := 4) (i := 28) ID2 rfl d20
  obtain ⟨std4, ID⟩ := step_dead (P := P) (o := o) (k := k18) (fn := SF) (b := 4) (i := 29) ID3 rfl d18
  generalize hmD : (((m18.endBlock m4.next).endBlock m2.next).endBlock m13.next).endBlock m11.next = mD at std4 ID
  have eD : ∀ c, c ≠ m4.next → c ≠ m2.next → c ≠ m13.next → c ≠ m11.next → mD.blocks c = m18.blocks c :=
    fun c h1 h2 h3 h4 => by
      rw [← hmD, Mem.endBlock_other _ h4, Mem.endBlock_other _ h3, Mem.endBlock_other _ h2, Mem.endBlock_other _ h1]
  have nD : mD.next = m18.next := by rw [← hmD]; rfl
  -- `release()`.
  have v0D : Val mD (F SF L15 4 30) 0 m0.next .ptr (.ptr pb off 0) :=
    ((((v0a.of_keeps W16.keeps (by omega) fun _ _ _ e => by cases e; omega).of_keeps W17.keeps (by omega)
      fun _ _ _ e => by cases e; omega).of_keeps W18.keeps (by omega) fun _ _ _ e => by cases e; omega).of_block_eq
      (eD _ (by omega) (by omega) (by omega) (by omega))).retarget rfl rfl
  have SD : StrAt mD pb off s t := strKeeps h0 fresh0 ID.keeps.all
  obtain ⟨n19, r19, mR, hp19, ha19⟩ := call_rule (o := o) (s := St mD k18 (F SF L15 4 30))
    (spec_rl pb off s t) rfl rfl rfl (operands_cons v0D.operand operands_nil) found_rl ⟨ID.fresh, rfl, SD⟩
  cases r19 with
  | trap => exact hp19.elim
  | unwind _ => exact hp19.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp19.elim
  | none =>
  obtain ⟨KR, freedR, freshR, deadR, nextR⟩ := hp19
  replace KR : KeepsOut mD.next mD mR [] (Owns mD pb off) := KR
  replace nextR : mD.next ≤ mR.next := nextR
  obtain ⟨k19, hs19⟩ := ha19.ret_ex
  have ownsD : ∀ b, Owns mD pb off b → b = hb := owns0 ID
  have ownsD' : ∀ b, Owns mD pb off b → Owns m0 pb off b := fun b ow => by
    unfold Owns at ow ⊢; rw [← rdI ID _ _ _ plt]; exact ow
  have hnD := ID.next
  have IR : Inv [] (Owns m0 pb off) m0 mR L15 :=
    (ID.weaken (rs' := []) (own' := Owns m0 pb off) (by simp) (fun _ h => h.elim)).call
      (KR.weaken (by simp) ownsD') deadR freshR nextR
  have nloc : ∀ c, hb ≠ c → ¬Owns mD pb off c := fun c ne ow => ne (ownsD c ow).symm
  -- What a block of `m7` but the written locals and the storage keeps up to the release.
  have KX : ∀ c, c < m7.next → c ≠ m4.next → c ≠ m2.next → c ≠ m.next → c ≠ hb →
      (c < m0.next + 9 ∨ m0.next + 22 ≤ c) → KeepsB m7 mR c :=
    fun c lt h4 h2 h0' hh hc =>
      ((((((((((((KeepsB.keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega).trans
      (KeepsB.keeps W9.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.blk (e10 _ (by omega) (by omega)))).trans (KeepsB.blk (e11 _ (by omega) (by omega)))).trans
      (KeepsB.blk (e12 _ (by omega) (by omega)))).trans (KeepsB.blk (e13 _ (by omega) (by omega)))).trans
      (KeepsB.blk (e14 _ (by omega) (by omega)))).trans (KeepsB.blk (e15 _ (by omega) (by omega)))).trans
      (KeepsB.keeps W16.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.keeps W17.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.keeps W18.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
      (KeepsB.blk (eD _ (by omega) (by omega) (by omega) (by omega)))).trans
      (KeepsB.keepsO KR (by omega) (nloc _ (Ne.symm hh)))
  have K7 : ∀ c, c < m.next → (c < m0.next + 9 ∨ m0.next + 22 ≤ c) → KeepsB m m7 c := fun c lt hc =>
    ((((((KeepsB.blk (e1 c (by omega) (by omega))).trans (KeepsB.blk (e2 c (by omega) (by omega)))).trans
      (KeepsB.blk (e3 c (by omega) (by omega)))).trans (KeepsB.blk (e4 c (by omega) (by omega)))).trans
      (KeepsB.blk (e5 c (by omega) (by omega)))).trans (KeepsB.blk (e6 c (by omega) (by omega)))).trans
      (KeepsB.blk (e7 c (by omega) (by omega)))
  have v0R : Val mR (F SF L15 4 31) 0 m0.next .ptr (.ptr pb off 0) :=
    ((K7 _ (by omega) (by omega)).trans (KX _ (by omega) (by omega) (by omega) (by omega) (by omega)
      (by omega))).val v0 (gL 0 (by omega))
  have v7R : Val mR (F SF L15 4 31) 7 b7 u64 (.int t.length) :=
    ((K7 _ b7hi (by omega)).trans (KX _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))).val v7
      (gL 7 (by omega))
  have v10_7 : Val m7 (F SF L7 4 11) 10 m1.next .ptr (.ptr m.next 0 0) :=
    vmv v10' (g7 10 (by decide)) (e7 _ (by omega) (by omega))
  have v10R : Val mR (F SF L15 4 31) 10 m1.next .ptr (.ptr m.next 0 0) :=
    (KX _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)).val v10_7
      (by rw [g15 10 (by decide), g14 10 (by decide), g13 10 (by decide), g12 10 (by decide), g11 10 (by decide),
        g10 10 (by decide)])
  -- The `String`'s block, and `shorter`'s, after the release.
  have hnR := IR.next
  have owns00 : ∀ b, Owns m0 pb off b → b = hb := fun b ow => by unfold Owns at ow; rw [r8] at ow; cases ow; rfl
  have npb : ¬Owns m0 pb off pb := fun ow => hbne (owns00 pb ow).symm
  have opR : mR.Own pb := IR.keeps.owned pb plt npb h0.own
  have spR : (mR.blocks pb).size = (m0.blocks pb).size := (IR.keeps.root pb _ plt npb h0.own.root).2.1
  have KS : KeepsB m18 mR m.next :=
    (KeepsB.blk (eD _ (by omega) (by omega) (by omega) (by omega))).trans
      (KeepsB.keepsO KR (by omega) (nloc _ (by omega)))
  have own18m : m18.Own m.next := W18.keeps.own _ (by omega) own17m
  have size18m : (m18.blocks m.next).size = 24 := by rw [(W18.keeps.root _ _ (by omega) own17m.root).2.1, size17m]
  have osR : mR.Own m.next ∧ (mR.blocks m.next).size = 24 := by
    have := KS.own own18m; exact ⟨this.1, by rw [this.2, size18m]⟩
  have bytesR : ∀ i < t.length, mR.read (.ptr m.next (0 + i) 0) i8 = some (.int (chars t i)) := fun i hi => by
    rw [← bytes18 i hi]
    exact (((KeepsB.blk (eD _ (by omega) (by omega) (by omega) (by omega))).trans
      (KeepsB.keepsO KR (by omega) (nloc _ (by omega)))).read _ _ _)
  -- `live 22`, `&representation_`.
  obtain ⟨m20, R20, v22, I20, n20, e20⟩ := live_assign (P := P) (o := o) (k := k19) (fn := SF) (b := 4) (i := 31)
    (x := 22) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) IR rfl
    (by rw [gL 22 (by omega)]; exact lx 22 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_offset' (vmv (L' := L15.set 22 mR.next) (b' := 4) (i' := 32) v0R (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand (int_const 8)
      (offset_in 8 (by rw [e _ (by omega) (by omega)]; exact opR.1) (by rw [e _ (by omega) (by omega), spR]; have := h0.fits; omega)))
    rfl
  generalize hL20 : L15.set 22 mR.next = L20 at R20 v22 I20
  have g20 : ∀ y, y ≠ 22 → L20[y]? = L15[y]? := fun y ne => by rw [← hL20, List.getElem?_set_ne (Ne.symm ne)]
  have hn20 : m20.next = mR.next + 1 := n20
  -- `memcpy(&representation_, &shorter, 24)`.
  have ep20 : m20.blocks pb = mR.blocks pb := e20 _ (by omega) (by omega)
  have em20 : m20.blocks m.next = mR.blocks m.next := e20 _ (by omega) (by omega)
  have rp20 : m20.Root pb (m0.blocks pb).size := by
    have := Mem.Root.of_block_eq ep20 (IR.keeps.root pb _ plt npb h0.own.root); exact this
  have rm20 : m20.Root m.next 24 := by
    have r := Mem.Root.of_block_eq em20 osR.1.root; rwa [osR.2] at r
  obtain ⟨mM, hmv, cp, kmv, freshM, nM, alM, othM, -⟩ := TbcHeap.Lowered.MoveClone.move_keeps (o := o) (k := k19) (n := 24)
    (BoxInt.Mem.Root.canWrite rp20 (off + 8)) (rm20.canRead 0) (by rw [rp20.2.1]; have := h0.fits; omega)
    (by rw [rm20.2.1]; omega) I20.fresh
  have v10_20 : Val m20 (F SF L20 4 33) 10 m1.next .ptr (.ptr m.next 0 0) :=
    vmv v10R (by rw [g20 10 (by decide)]) (e20 _ (by omega) (by omega))
  have ev : m20.operands (F SF L20 4 33) [.copy (.var 22), .copy (.var 10), .const 24] =
      .ok (m20, [.ptr pb (off + 8) 0, .ptr m.next 0 0, .int 24]) :=
    operands_cons v22.operand (operands_cons v10_20.operand (operands_cons rfl operands_nil))
  have stM : P.step o (St m20 k19 (F SF L20 4 33)) =
      { mem := mM, made := k19, stack := [F SF L20 4 33], status := .ret (some (.ptr pb (off + 8) 0)) } :=
    step_extern rfl nm rfl ev ((TbcHeap.Lowered.MoveClone.memcpy_apart (n := 24) (Or.inl (by omega))).trans hmv)
  have IM : Inv (SRs pb off) (Owns m0 pb off) m0 mM L20 :=
    inv_strO (j := 8) (I20.weaken (by simp) (fun _ h => h)) kmv (fun b _ d => by rw [alM b]; exact d)
      (fun b le => freshM b (by rw [nM]; exact le)) freshM (Nat.le_of_eq nM.symm) (by omega)
  -- `setInlineSize(size)`.
  have v0M : Val mM (F SF L20 4 34) 0 m0.next .ptr (.ptr pb off 0) :=
    ((vmv (L' := L20) (b' := 4) (i' := 33) v0R (g20 0 (by decide)) (e20 _ (by omega) (by omega))).of_keeps kmv
      (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v7M : Val mM (F SF L20 4 34) 7 b7 u64 (.int t.length) :=
    ((vmv (L' := L20) (b' := 4) (i' := 33) v7R (g20 7 (by decide)) (e20 _ (by omega) (by omega))).of_keeps kmv
      (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have opM : mM.Own pb := IM.keeps.owned pb plt npb h0.own
  have spM : (mM.blocks pb).size = (m0.blocks pb).size := (IM.keeps.root pb _ plt npb h0.own.root).2.1
  obtain ⟨nS, rS, mS, hpS, haS⟩ := call_rule (o := o) (s := St mM k19 (F SF L20 4 34))
    (spec_si pb off t.length) rfl rfl rfl (operands_cons v0M.operand (operands_cons v7M.operand operands_nil)) found_si
    ⟨IM.fresh, rfl, opM, by rw [spM]; exact h0.fits, by omega⟩
  cases rS with
  | trap => exact absurd hpS.1 (by omega)
  | unwind _ => exact hpS.elim
  | ret rv =>
  cases rv with
  | some _ => exact hpS.elim
  | none =>
  obtain ⟨-, rNul, rTag, ownS, KK, freshS, deadS, nextS⟩ := hpS
  replace KK : KeepsOut mM.next mM mS [(.ptr pb (off + 8 + t.length) 0, 1), (.ptr pb (off + 31) 0, 1)]
    (fun _ => False) := KK
  replace nextS : mM.next ≤ mS.next := nextS
  obtain ⟨kS, hsS⟩ := haS.ret_ex
  have IS : Inv (SRs pb off) (Owns m0 pb off) m0 mS L20 :=
    IM.call (KK.weaken' (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      refine Or.inl ⟨_, List.mem_cons_self .., fun qb qoff qt e => ?_⟩
      rcases hr with rfl | rfl <;> cases e <;> exact ⟨off, 0, rfl, by omega, by omega⟩) fun _ h => h.elim)
      deadS freshS nextS
  have stR : P.step o { mem := mS, made := kS, stack := [F SF L20 4 34], status := .ret none } =
      St mS kS (F SF L20 4 35) := step_resume rfl
  have stE : P.step o (St mS kS (F SF L20 4 35)) =
      { mem := mS.release (F SF L20 4 35), made := kS, stack := [], status := .ret none } := step_ret_none' rfl
  have R : Reach P o (St m k (F SF L 4 0))
      { mem := mS.release (F SF L20 4 35), made := kS, stack := [], status := .ret none } :=
    R16 |>.trans ⟨n17, hs17⟩ |>.step (step_resume rfl) |>.trans ⟨n18, hs18⟩ |>.step (step_resume rfl) |>.step std1
      |>.step std2 |>.step std3 |>.step std4 |>.trans ⟨n19, hs19⟩ |>.step (step_resume rfl) |>.trans R20 |>.step stM
      |>.step (step_resume rfl) |>.trans ⟨nS, hsS⟩ |>.step stR |>.step stE
  -- The `String` it leaves.
  obtain ⟨kF, freshF, deadF, nextF⟩ := IS.release (fr := F SF L20 4 35) rfl
  have bF : (mS.release (F SF L20 4 35)).blocks pb = mS.blocks pb := release_low (fr := F SF L20 4 35) IS.above plt
  have kS' : ∀ j ty, j + ty.width ≤ 8 + t.length ∨ (8 + t.length + 1 ≤ j ∧ j + ty.width ≤ 31) →
      mS.read (.ptr pb (off + j) 0) ty = mM.read (.ptr pb (off + j) 0) ty := fun j ty hj =>
    KK.read pb _ 0 ty (by omega) id fun r hr pb' po pt e => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> cases e <;> simp only [MemTy.width] at hj ⊢ <;> omega
  have hmodel : s.shrinkToFit maximum = TbcDs.Str.ofText maximum t :=
    shrink_inline h0.rep hs (by rw [sz]; exact hr) ne (by omega)
  obtain ⟨s', hs', rep', hin, -⟩ := (TbcDs.Str.ofText_rep maximum t).resolve_right fun h => by
    simp [maximum] at h; omega
  have heap' : s'.heap = false := hin (by simp [TbcDs.Str.inline]; omega)
  have rqF : (mS.release (F SF L20 4 35)).read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr := by
    rw [read_of_block_eq bF, show off = off + 0 by omega, kS' 0 .ptr (Or.inl (by simp [MemTy.width])),
      kmv.read pb _ 0 .ptr (by omega) (TbcHeap.Flow.outside_ptr 8 rfl (by omega)), read_of_block_eq ep20,
      KR.read pb _ 0 .ptr (by omega) (nloc _ (by omega)) (by simp), rdI ID _ _ _ plt]
  obtain ⟨q, rq, aq⟩ := h0.memory
  have TF : TextAt (mS.release (F SF L20 4 35)) pb (off + 8) t := by
    refine ⟨fun i hi => ?_, by rw [read_of_block_eq bF]; exact rNul⟩
    rw [read_of_block_eq bF, show off + 8 + i = off + (8 + i) by omega, kS' (8 + i) i8 (Or.inl (by simp [MemTy.width]; omega)),
      show off + (8 + i) = off + 8 + i by omega, cp i i8 0 (by simp [MemTy.width]; omega),
      read_of_block_eq em20, bytesR i hi, chars_eq hi]
  have SF' : StrAt (mS.release (F SF L20 4 35)) pb off s' t :=
    ⟨rep', h0.bytes, ownS.of_block_eq bF, by rw [bF, (IS.keeps.root pb _ plt npb h0.own.root).2.1]; exact h0.fits,
      ⟨q, by rw [rqF]; exact rq, aq⟩, Or.inl ⟨heap', TF, by rw [read_of_block_eq bF]; exact rTag⟩⟩
  have freedF : ((mS.release (F SF L20 4 35)).blocks hb).alive = false := by
    rw [release_low (fr := F SF L20 4 35) IS.above (by omega)]
    refine KK.dead hb (by omega) ?_
    rw [alM hb, e20 _ (by omega) (by omega)]
    exact freedR hb (by unfold Owns; rw [rdI ID _ _ _ plt]; exact r8)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by rw [hmodel]; exact hs', SF', rqF,
    ⟨kF, fun hb' ow => Or.inr (by rw [owns00 hb' ow]; exact freedF), fun b le al => absurd al (by rw [deadF b le]; simp),
      freshF, nextF⟩, Or.inr (Or.inl ⟨hs, heap', fun hb' ow => by rw [owns00 hb' ow]; exact freedF, deadF⟩)⟩,
    fun _ _ _ e => by cases e⟩

/-! ## `shrinkToFit()` -/

set_option maxHeartbeats 16000000 in
/-- `shrinkToFit()`'s triple, and under an oracle that `Grants` it throws only where `TbcDs`'s `shrinkToFit`
traps. -/
theorem shrinkToFit_correct (P : Program) (nm : P.find "memcpy" = none)
    (found_oh : P.find onHeapFn.name = some onHeapFn) (found_cp : P.find capacityFn_2.name = some capacityFn_2)
    (found_sz : P.find sizeFn_2.name = some sizeFn_2)
    (found_rc : P.find roundedCapacityFn.name = some roundedCapacityFn)
    (found_vn : P.find basic_string_viewFn_2.name = some basic_string_viewFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (found_vm : P.find viewMutFn_3.name = some viewMutFn_3) (found_sp : P.find spanFn.name = some spanFn)
    (found_vw : P.find viewFn_2.name = some viewFn_2) (found_sv : P.find spanFn_3.name = some spanFn_3)
    (found_cs : P.find copyShortFn.name = some copyShortFn) (found_rl : P.find releaseFn_2.name = some releaseFn_2)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t))
    (spec_cp : ∀ pb off s t, Triple P capacityFn_2 (StrPre pb off s t []) (CapacityPost pb off s t))
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_rc : ∀ c, Triple P roundedCapacityFn (RoundedPre c) (RoundedPost c))
    (spec_vn : ∀ r, Triple P basic_string_viewFn_2 (ViewNullPre r) (ViewNullPost r))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    (spec_vm : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sp : ∀ r a p, Triple P spanFn (Span24Pre r a p) (SpanCtorPost r p 24))
    (spec_vw : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_sv : ∀ r v p n, Triple P spanFn_3 (SpanViewPre r v p n) (SpanCtorPost r p n))
    (spec_cs : ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x))
    (spec_rl : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n)) :
    ∀ pb off s t, TripleO P shrinkToFitFn_2 (ShrinkPre pb off s t)
      (fun o m vs r m' => ShrinkPost pb off s t m vs r m' ∧ (s.shrinkToFit maximum ≠ .trap → Granted o r)) := by
  intro pb off s t orc m vs k ⟨⟨fresh, hvs, h⟩, gd, gs⟩
  subst hvs
  have plt := h.lt fresh
  have sz := h.rep.1
  have tlt := StrAt.len_lt h
  have acc : shrinkToFitFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, shrinkToFitFn_2, MemTy.admits]
  show TbcHeap.Flow.Fin P orc (shrinkToFitFn_2.call m [.ptr pb off 0] k)
    (fun r m' => ShrinkPost pb off s t m [.ptr pb off 0] r m' ∧ (s.shrinkToFit maximum ≠ .trap → Granted orc r))
  rw [enter_call k acc]
  let mE := (m.allocLocals shrinkToFitFn_2.locals [.ptr pb off 0]).1
  let L0 := (entry SF m).locals
  have nE : mE.next = m.next + 26 := by rw [enter_next]; rfl
  have gE : mE.globals = m.globals := TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  have v0 : Val mE (F SF L0 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE L0 := Inv.enter fresh
  have lE : ∀ y, y < 26 → L0[y]? = some (m.next + y) := fun y hy => by
    show (List.range' m.next 26)[y]? = some (m.next + y)
    rw [List.getElem?_range' hy]; simp
  have preS : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m m' L' → StrPre pb off s t [] m' [.ptr pb off 0] :=
    fun I' => ⟨I'.fresh, rfl, strKeeps h fresh I'.keeps.all⟩
  have capl : s.bytes.cap < 2 ^ 62 := by
    rcases h.repr with ⟨hs, -⟩ | ⟨-, c1, -⟩
    · have := h.rep.2.2.1 hs; simp [TbcDs.Str.inline] at this; omega
    · exact c1
  -- `live 1`, `onHeap()`.
  obtain ⟨m1, k1, R1, v1, I1, K1, lt1⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k) (fn := SF) (callee := onHeapFn)
    (b := 0) (i := 0) (x := 1) (ty := .int ⟨1, false⟩) (U := .int (if s.heap then 1 else 0)) I0 rfl (lE 1 (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L0.set 1 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_oh (spec_oh pb off s t) (fun m' I' _ => preS I')
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, _, ld⟩ => exact ⟨by rw [e], ld⟩)
    (by split <;> rfl)
  generalize hL1 : L0.set 1 mE.next = L1 at R1 v1 I1
  have g1 : ∀ y, y ≠ 1 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v01 : Val m1 (F SF L1 0 2) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmvO v0 (g1 0 (by decide)) K1 (by omega) (by omega)
  cases hs : s.heap with
  | false =>
    rw [hs] at v1
    have st2 : P.step orc (St m1 k1 (F SF L1 0 2)) = St m1 k1 (F SF L1 1 0) := step_branch' rfl v1.int
    have st3 : P.step orc (St m1 k1 (F SF L1 1 0)) =
        { mem := m1.release (F SF L1 1 0), made := k1, stack := [], status := .ret none } := step_ret_none' rfl
    exact (R1.step st2 |>.step st3).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨unchanged_of (fr := F SF L1 1 0) I1 h fresh (by simp [TbcDs.Str.shrinkToFit, hs]), fun _ _ _ e => by cases e⟩
  | true =>
  rw [hs] at v1
  have st2 : P.step orc (St m1 k1 (F SF L1 0 2)) = St m1 k1 (F SF L1 3 0) := step_branch' rfl v1.int
  -- `live 2`, `capacity()`; `live 3`, its copy.
  obtain ⟨m2, k2, R2, v2, I2, K2, lt2⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k1) (fn := SF) (callee := capacityFn_2)
    (b := 3) (i := 0) (x := 2) (ty := u64) (U := .int s.bytes.cap) I1 rfl (by rw [g1 2 (by decide)]; exact lE 2 (by decide))
    rfl rfl
    (fun m' e => operands_cons (vmv (L' := L1.set 2 m1.next) (b' := 3) (i' := 1) v01 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_cp (spec_cp pb off s t) (fun m' I' _ => preS I')
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, _, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 (by omega))
  generalize hL2 : L1.set 2 m1.next = L2 at R2 v2 I2
  have g2 : ∀ y, y ≠ 2 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  obtain ⟨m3, R3, v3, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := SF) (b := 3) (i := 2)
    (x := 3) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int s.bytes.cap) I2 rfl
    (by rw [g2 3 (by decide), g1 3 (by decide)]; exact lE 3 (by decide)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L2.set 3 m2.next) (b' := 3) (i' := 3) v2 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds64 (by omega))
  generalize hL3 : L2.set 3 m2.next = L3 at R3 v3 I3
  have g3 : ∀ y, y ≠ 3 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn3 : m3.next = m2.next + 1 := n3
  have v03 : Val m3 (F SF L3 3 4) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv (vmvO (L' := L2) (b' := 3) (i' := 2) v01 (g2 0 (by decide)) K2 (by omega) (by omega)) (g3 0 (by decide))
      (e3 _ (by omega) (by omega))
  -- `live 4`, `size()`.
  obtain ⟨m4, k4, R4, v4, I4, K4, lt4⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k2) (fn := SF) (callee := sizeFn_2)
    (b := 3) (i := 4) (x := 4) (ty := u64) (U := .int s.size) I3 rfl
    (by rw [g3 4 (by decide), g2 4 (by decide), g1 4 (by decide)]; exact lE 4 (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L3.set 4 m3.next) (b' := 3) (i' := 5) v03 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_sz (spec_sz pb off s t) (fun m' I' _ => preS I')
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, _, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 (by omega))
  generalize hL4 : L3.set 4 m3.next = L4 at R4 v4 I4
  have g4 : ∀ y, y ≠ 4 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn4 := I4.next
  -- `live 5`, `roundedCapacity(size)`, which may throw.
  obtain ⟨m5, st5, sl5, I5, n5, e5, -⟩ := live_val (P := P) (o := orc) (k := k4) (fn := SF) (b := 3) (i := 6) (x := 5)
    (ty := u64) I4 rfl (by rw [g4 5 (by decide), g3 5 (by decide), g2 5 (by decide), g1 5 (by decide)]; exact lE 5 (by decide))
    rfl
  generalize hL5 : L4.set 5 m4.next = L5 at st5 sl5 I5
  have g5 : ∀ y, y ≠ 5 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v45 : Val m5 (F SF L5 3 7) 4 m3.next u64 (.int s.size) :=
    vmv v4 (g5 4 (by decide)) (e5 _ (by omega) (by omega))
  have R5 := (((((R1.step st2).trans R2).trans R3).trans R4).step st5)
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k4 (F SF L5 3 7)) (spec_rc s.size) rfl rfl rfl
    (operands_cons v45.operand operands_nil) found_rc ⟨I5.fresh, rfl, by omega⟩
  cases r6 with
  | trap => exact hp6.elim
  | unwind e =>
    obtain ⟨he, htr, u⟩ := hp6
    have hs6 := ha6.unwind_eq
    rw [unwindInto_out rfl] at hs6
    have I6 : Inv [] (fun _ => False) m m6 L5 := I5.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next
    have hmt : s.shrinkToFit maximum = .trap := by simp [TbcDs.Str.shrinkToFit, hs, htr]
    exact (R5.trans ⟨n6, hs6⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inl ⟨he, hmt⟩, intact_of (fr := F SF L5 3 7) I6 h fresh⟩, fun h' => absurd hmt h'⟩
  | ret rv =>
  cases rv with
  | none => exact hp6.elim
  | some w =>
  obtain ⟨cap, hr, rfl, u6⟩ := hp6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have hn5 : m5.next = m4.next + 1 := n5
  have hn6 : m5.next ≤ m6.next := u6.next
  obtain ⟨cle, clt⟩ := rounded_lt hr
  obtain ⟨m7, hw7, v57, o7, n7, f7, a7⟩ := (sl5.of_block_eq (u6.low _ (show m4.next < m5.next by omega))).store (v := .int cap) (holds64 (by omega))
  have I6 : Inv [] (fun _ => False) m m6 L5 := I5.call (KeepsOut.of_eq u6.low) u6.gone u6.fresh u6.next
  have I7 : Inv [] (fun _ => False) m m7 L5 := I6.local_ (fun b lt => o7 b (by omega)) (f7 I6.fresh) a7 (by omega)
  have st7 : P.step orc { mem := m6, made := k6, stack := [F SF L5 3 7], status := .ret (some (.int cap)) } =
      St m7 k6 (F SF L5 3 8) := step_resume_some rfl hw7
  have mv7 : ∀ {y c ty v}, Val m5 (F SF L5 3 7) y c ty v → c < m5.next → c ≠ m4.next → Val m7 (F SF L5 3 8) y c ty v :=
    fun h lt ne => ((h.of_block_eq (u6.low _ lt)).of_block_eq (o7 _ ne)).next
  have v37 := mv7 (vmv (L' := L5) (b' := 3) (i' := 7) (vmvO (L' := L4) (b' := 3) (i' := 6) v3 (g4 3 (by decide)) K4
    (by omega) (by omega)) (g5 3 (by decide)) (e5 _ (by omega) (by omega))) (by omega) (by omega)
  have v07 := mv7 (vmv (L' := L5) (b' := 3) (i' := 7) (vmvO (L' := L4) (b' := 3) (i' := 6) v03 (g4 0 (by decide)) K4
    (by omega) (by omega)) (g5 0 (by decide)) (e5 _ (by omega) (by omega))) (by omega) (by omega)
  -- `live 6`, `capacity() == roundedCapacity(size)`.
  obtain ⟨m8, R8, v6, I8, n8, e8⟩ := live_assign (P := P) (o := orc) (k := k6) (fn := SF) (b := 3) (i := 8)
    (x := 6) (ty := .int ⟨1, false⟩) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 5)))
    (v := .int (if s.bytes.cap = cap then 1 else 0)) I7 rfl
    (by rw [g5 6 (by decide), g4 6 (by decide), g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; exact lE 6 (by decide))
    rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L5.set 6 m7.next) (b' := 3) (i' := 9) v37 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (vmv (L' := L5.set 6 m7.next) (b' := 3) (i' := 9) v57 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (eq_eval (by omega) (by omega))) (by split <;> rfl)
  generalize hL8 : L5.set 6 m7.next = L8 at R8 v6 I8
  have g8 : ∀ y, y ≠ 6 → L8[y]? = L5[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
  have hn7 : m7.next = m6.next := n7
  have hn8 : m8.next = m7.next + 1 := n8
  have R8' := ((R5.trans ⟨n6, hs6⟩).step st7).trans R8
  by_cases eqc : s.bytes.cap = cap
  · rw [ite_eq_left eqc] at v6
    have st9 : P.step orc (St m8 k6 (F SF L8 3 10)) = St m8 k6 (F SF L8 1 0) := step_branch' rfl v6.int
    have st10 : P.step orc (St m8 k6 (F SF L8 1 0)) =
        { mem := m8.release (F SF L8 1 0), made := k6, stack := [], status := .ret none } := step_ret_none' rfl
    exact (R8'.step st9 |>.step st10).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨unchanged_of (fr := F SF L8 1 0) I8 h fresh (by simp [TbcDs.Str.shrinkToFit, hs, hr, eqc]), fun _ _ _ e => by cases e⟩
  rw [ite_eq_right eqc] at v6
  have st9 : P.step orc (St m8 k6 (F SF L8 3 10)) = St m8 k6 (F SF L8 2 0) := step_branch' rfl v6.int
  -- `live 7`, `size()`; `live 8`, `size <= 23`.
  have v08 : Val m8 (F SF L8 2 0) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v07 (g8 0 (by decide)) (e8 _ (by omega) (by omega))
  obtain ⟨m9, k9, R9, v7, I9, K9, lt9⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k6) (fn := SF) (callee := sizeFn_2)
    (b := 2) (i := 0) (x := 7) (ty := u64) (U := .int s.size) I8 rfl
    (by rw [g8 7 (by decide), g5 7 (by decide), g4 7 (by decide), g3 7 (by decide), g2 7 (by decide), g1 7 (by decide)]
        exact lE 7 (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L8.set 7 m8.next) (b' := 2) (i' := 1) v08 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_sz (spec_sz pb off s t) (fun m' I' _ => preS I')
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, _, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 (by omega))
  generalize hL9 : L8.set 7 m8.next = L9 at R9 v7 I9
  have g9 : ∀ y, y ≠ 7 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have hn9 := I9.next
  obtain ⟨m10, R10, v8, I10, n10, e10⟩ := live_assign (P := P) (o := orc) (k := k9) (fn := SF) (b := 2) (i := 2)
    (x := 8) (ty := .int ⟨1, false⟩) (rv := .binop .le ⟨64, false⟩ (.copy (.var 7)) (.const 23))
    (v := .int (if s.size ≤ 23 then 1 else 0)) I9 rfl
    (by rw [g9 8 (by decide), g8 8 (by decide), g5 8 (by decide), g4 8 (by decide), g3 8 (by decide), g2 8 (by decide),
      g1 8 (by decide)]; exact lE 8 (by decide)) rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L9.set 8 m9.next) (b' := 2) (i' := 3) v7 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (int_const 23) (le_eval (b := 23) (by omega) (by decide))) (by split <;> rfl)
  generalize hL10 : L9.set 8 m9.next = L10 at R10 v8 I10
  have g10 : ∀ y, y ≠ 8 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have hn10 : m10.next = m9.next + 1 := n10
  have R10' := ((R8'.step st9).trans R9).trans R10
  have v0X : ∀ blk, Val m10 (F SF L10 blk 0) 0 m.next .ptr (.ptr pb off 0) := fun blk =>
    vmv (vmvO (L' := L9) (b' := 2) (i' := 0) v08 (g9 0 (by decide)) K9 (by omega) (by omega)) (g10 0 (by decide))
      (e10 _ (by omega) (by omega))
  have v7X : ∀ blk, Val m10 (F SF L10 blk 0) 7 m8.next u64 (.int t.length) := fun blk =>
    vmv (by rw [sz] at v7; exact v7) (g10 7 (by decide)) (e10 _ (by omega) (by omega))
  have lX : ∀ y, 9 ≤ y → y ≤ 25 → L10[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g10 y (by omega), g9 y (by omega), g8 y (by omega), g5 y (by omega), g4 y (by omega), g3 y (by omega),
      g2 y (by omega), g1 y (by omega)]; exact lE y (by omega)
  have gl10 : m10.globals = m.globals := (Flow.Reach.globals R10').trans gE
  have hm10 : m.next + 26 ≤ m10.next := by omega
  have hr' : TbcDs.Str.rounded maximum t.length = .ok cap := by rw [← sz]; exact hr
  by_cases fit : s.size ≤ 23
  · rw [ite_eq_left fit] at v8
    have st11 : P.step orc (St m10 k9 (F SF L10 2 4)) = St m10 k9 (F SF L10 4 0) := step_branch' rfl v8.int
    exact (R10'.step st11).fin (sk_inline P nm found_vm found_sp found_vw found_sv found_cs found_rl found_si spec_vm
      spec_sp spec_vw spec_sv spec_cs spec_rl spec_si fresh h hs hr' eqc (by omega) I10 hm10 (v0X 4) (v7X 4)
      (by omega) (by omega) (fun y h1 h2 => lX y h1 (by omega))
      (by obtain ⟨g, hg⟩ := gd; exact ⟨g, by rw [gl10]; exact hg⟩)
      (by obtain ⟨g, hg⟩ := gs; exact ⟨g, by rw [gl10]; exact hg⟩))
  · rw [ite_eq_right fit] at v8
    have st11 : P.step orc (St m10 k9 (F SF L10 2 4)) = St m10 k9 (F SF L10 5 0) := step_branch' rfl v8.int
    exact (R10'.step st11).fin (sk_grow P found_rc found_vn found_re spec_rc spec_vn spec_re fresh h hs hr' eqc
      (by omega) I10 hm10 (v0X 5) (v7X 5) (by omega) (by omega) (lX 23 (by decide) (by decide))
      (lX 24 (by decide) (by decide)) (lX 25 (by decide) (by decide)))

/-! ## Over the lowered program -/

theorem sfound_shrink :
    program.find onHeapFn.name = some onHeapFn ∧ program.find capacityFn_2.name = some capacityFn_2 ∧
      program.find sizeFn_2.name = some sizeFn_2 ∧ program.find roundedCapacityFn.name = some roundedCapacityFn ∧
      program.find basic_string_viewFn_2.name = some basic_string_viewFn_2 ∧
      program.find reallocateFn_2.name = some reallocateFn_2 ∧ program.find viewMutFn_3.name = some viewMutFn_3 ∧
      program.find spanFn.name = some spanFn ∧ program.find viewFn_2.name = some viewFn_2 ∧
      program.find spanFn_3.name = some spanFn_3 ∧ program.find copyShortFn.name = some copyShortFn ∧
      program.find releaseFn_2.name = some releaseFn_2 ∧ program.find setInlineSizeFn.name = some setInlineSizeFn := by
  decide +kernel

/-- `shrinkToFit()` in `TbcHeap.Lowered.DsInt.program`. -/
theorem shrinkToFit_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    TripleO program shrinkToFitFn_2 (ShrinkPre pb off s t)
      (fun o m vs r m' => ShrinkPost pb off s t m vs r m' ∧ (s.shrinkToFit maximum ≠ .trap → Granted o r)) :=
  have f := sfound_shrink
  shrinkToFit_correct program nf_memcpy f.1 f.2.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1 f.2.2.2.2.2.2.1
    f.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.2.2.1
    f.2.2.2.2.2.2.2.2.2.2.2.2 onHeap_program capacity_program size_program rounded_program (viewNull_correct program)
    reallocate_program_oracle (arrViewMut_correct program found_spanFn_4) span24_program view_program spanMove_program
    copyShort_program release_program setInline_program pb off s t

theorem shrinkToFit_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program shrinkToFitFn_2 (ShrinkPre pb off s t) (ShrinkPost pb off s t) :=
  (shrinkToFit_program_oracle pb off s t).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `shrinkToFit()` returns where `TbcDs`'s `shrinkToFit` does not
trap. -/
theorem shrinkToFit_grants (pb off : Nat) (s : TbcDs.Str) (t : List Char) {o : Oracle} (hg : Grants o)
    (ok : s.shrinkToFit maximum ≠ .trap) {m : Mem} {vs : List Value} (k : Nat) (h : ShrinkPre pb off s t m vs) :
    ∃ n w, (program.run o n (shrinkToFitFn_2.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := shrinkToFit_program_oracle pb off s t o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

/-- `shrinkToFit()` never reaches undefined behavior, at any fuel. -/
theorem shrinkToFit_not_ub {pb off : Nat} {s : TbcDs.Str} {t : List Char} {m : Mem} {vs : List Value}
    (h : ShrinkPre pb off s t m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (shrinkToFitFn_2.call m vs k)).status ≠ .ub :=
  (shrinkToFit_program pb off s t).no_ub orc k h

end Shrink

end TbcHeap.Lowered.StringShrink
