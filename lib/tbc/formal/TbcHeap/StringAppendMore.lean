import TbcHeap.StringAppend

/-!
# `ds::String<SystemAllocator>::append(std::string_view)`, as lowered

The triple of `append` (`appendFn`) against `TbcDs.Str.append`, whose text may be the `String`'s own bytes
(`TbcDs.Text.own`), as `s.append(s.view())` passes it:

- on the heap with room, `memmove(data + size, text.data(), count)`, the size stored, and the NUL; the
  `memmove` reads the text before it writes, so own bytes are copied as they were;
- inline with room, `copyShort(bytes.viewMut().subspan(size), text)` (`TbcHeap/StringCopy.lean`), which reads
  all it copies before it writes, then `setInlineSize(size + count)`; through `std::span<char, 24>::subspan`
  (`sub24_correct`), which no other file proves;
- else `reallocate(grownCapacity(count), text)`: `std::bad_array_new_length` where `TbcDs`'s `grown` traps,
  `std::bad_alloc` on `malloc`'s null. `TbcHeap/StringGrow.lean`'s `reallocate` takes its text in any block
  (`TextAny`), the `String`'s own bytes included: it copies the text before `release()`.
-/

namespace TbcHeap.Lowered.StringAppendMore

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.BoxInt (u64 Fits)

section Specs

/-- The text `append` is given, `p` its data: `cs` outside the `String` (`TextFrom`), or `len` of its own bytes
from `start`, `p` the address of its byte `start`, inline or in its storage. -/
def TextIn (m : Mem) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (p : Value) : TbcDs.Text → Prop
  | .outside cs => TextFrom m pb off p cs
  | .own start len => start + len ≤ t.length ∧ ∃ dp, DataOf m pb off s dp ∧ p = dp.shift start

/-- What `append(text)` needs: the `String`; the text, a `string_view` passed as its data and size, a
`std::size_t`, outside the `String` or a part of its own bytes (`TextIn`); and `std::ranges::data` and `size`
loaded, which `std::span<const char>(text)` reads on the inline path. -/
def AppendPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (p : Value) (x : TbcDs.Text) (m : Mem)
    (vs : List Value) : Prop :=
  StrPre pb off s t [p, .int (TbcDs.Str.textLength x)] m vs ∧ TbcDs.Str.textLength x < 2 ^ 64 ∧
    TextIn m pb off s t p x ∧ (∃ g, m.globals dataGlobal.name = some g) ∧ (∃ g, m.globals sizeGlobal.name = some g)

/-- `append(text)`: the `String` holds its text followed by the text's, as `TbcDs`'s `append` gives it, its
allocator as it was: with room, in place, the storage it owned kept and nothing allocated; without, in grown
storage, a block from `m.next` on, the old freed. `std::bad_array_new_length` where `append` traps, and
`std::bad_alloc` on `malloc`'s null, only without room where `append` does not trap, leave it as it was. -/
def AppendPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (x : TbcDs.Text) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.append maximum x = .ok s' ∧ StrAt m' pb off s' (t ++ TbcDs.Str.textOf t x) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ Rewrites pb off m m' ∧
      ((TbcDs.Str.textLength x ≤ s.bytes.cap - s.size ∧ (∀ hb, Owns m pb off hb → Owns m' pb off hb) ∧
          m'.DeadFrom m.next) ∨
        (s.bytes.cap - s.size < TbcDs.Str.textLength x ∧ (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
          ∃ hb, Owns m' pb off hb ∧ m.next ≤ hb))
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ s.append maximum x = .trap) ∨
      (e = "std::bad_alloc" ∧ s.bytes.cap - s.size < TbcDs.Str.textLength x ∧ s.append maximum x ≠ .trap)) ∧
      Intact pb off s t m m'
  | _, _ => False

end Specs



section Sub24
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

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-! ## `std::span<char, 24>::subspan(offset)` -/

/-- What `Size24Post` gives `leaf_live_call`. -/
private theorem s24_size_keeps {M : Mem} {vs : List Value} {rs : List (Value × Nat)} {own : Nat → Prop} :
    ∀ r m', Size24Post M vs r m' → ∃ v, r = .ret (some v) ∧ u64.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨e, u⟩ =>
    exact ⟨v, rfl, by subst e; decide, KeepsOut.of_loads u.loads (Nat.le_refl _), u.gone, u.fresh, u.next⟩

/-- What `RetLoads` gives `leaf_live_call`. -/
private theorem s24_data_keeps {p q : Value} {M : Mem} {vs : List Value} {rs : List (Value × Nat)}
    {own : Nat → Prop} (adm : MemTy.ptr.admits p = true) :
    ∀ r m', RetLoads p q M vs r m' → ∃ v, r = .ret (some v) ∧ MemTy.ptr.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨e, ld, _⟩ =>
    exact ⟨v, rfl, e ▸ adm, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩

/-- What `subspan(offset)` of a `span<char, 24>`, its count `dynamic_extent`, needs: the result's slot, writable for
16 bytes; `this`, whose pointer reads the start of 24 bytes of a live block `b` at `o` through `tg`, in another block
than the slot's and than `b`; and an offset, a `std::size_t`. -/
def Sub24Pre (r t : Value) (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, t, .int i, .int (2 ^ 64 - 1)] ∧ i < 2 ^ 64 ∧ m.CanWrite r ∧ Fits m r 16 ∧
    m.CanRead t ∧ m.read t .ptr = some (.ptr b o tg) ∧ (m.blocks b).alive = true ∧ o + 24 ≤ (m.blocks b).size ∧
    (∀ tb toff tt rb roff rt, t = .ptr tb toff tt → r = .ptr rb roff rt → tb ≠ rb) ∧
    (∀ tb toff tt, t = .ptr tb toff tt → b ≠ tb)

set_option linter.unusedSimpArgs false in
set_option maxHeartbeats 4000000 in
/-- `subspan(offset)` of a `span<char, 24>`: the span of its bytes from `offset`, `SubPost` of 24 bytes, or a trap past
24. -/
theorem sub24_correct (P : Program) (found_s : P.find sizeFn_8.name = some sizeFn_8)
    (found_d : P.find dataFn_7.name = some dataFn_7) (found_c : P.find spanFn_7.name = some spanFn_7)
    (spec_d : ∀ a p, Triple P dataFn_7 (PtrFieldPre a p) (RetLoads p a))
    (spec_c : ∀ r p n, Triple P spanFn_7 (SpanCtorPre r p n) (SpanCtorPost r p n)) (r t : Value) (b o : Nat) (tg : Tag)
    (i : Nat) : Triple P subspanFn (Sub24Pre r t b o tg i) (SubPost r b o tg 24 i) := by
  intro orc m vs k ⟨fresh, hvs, ilt, w, fits, can, rp, alb, fitb, ap, apb⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨tb, toff, tt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have tlt : tb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have ne : tb ≠ rb := ap _ _ _ _ _ _ rfl rfl
  have hbt : b ≠ tb := apb _ _ _ rfl
  have nlt : (24 : Nat) < 2 ^ 64 := by decide
  have acc : (subspanFn).accepts [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] = true := by
    simp [Func.accepts, subspanFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals (subspanFn).locals [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)]).1
  let fr := entry (subspanFn) m
  have nextE : mE.next = m.next + 20 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr tb toff tt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int i) := enter_param rfl rfl
  have v3 : Val mE fr 3 (m.next + 3) u64 (.int (2 ^ 64 - 1)) := enter_param rfl rfl
    (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 4`, `offset` into it.
  obtain ⟨m4, run4, v44, I4, e4, l4, n4, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k) (fr := fr) (x := 4)
    (b := m.next + 4) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int i) I0
    (by simp [fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl rfl
    (rvalue_use (v2.live (by decide) (by omega) (by omega)).operand) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F4 := (fput fr 4 mE.next).next
  have ov4 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x ≠ 4 → c' ≠ m.next + 4 → c' < mE.next →
      Val m4 F4 x c' ty v := fun h hx h1 h2 => h.leafOver hx (e4 _ h1 (by omega))
  -- `live 5`, `size()` into it.
  let M5 := (m4.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  have lowM5 : ∀ b', b' < m.next → M5.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), l4 b' lt, enter_low lt]
  obtain ⟨n5, k5, w5, m5, m5', run5, post5, v55, I5, e5, x5⟩ := leaf_live_call (P := P) (o := orc) (k := k)
    (fr := F4) (x := 5) (b := m.next + 5) (ty := u64) I4
    (by simp [F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl (by simp [F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl
    (operands_cons ((ov4 v1 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).operand
      operands_nil)
    (size24_correct P (.ptr tb toff tt)) found_s ⟨(I4.fresh.endBlock _).alloc _, rfl, rfl⟩ id s24_size_keeps
  obtain ⟨rfl, uu5⟩ := post5
  have ld5 := uu5.loads
  let F5 := (fput F4 5 m4.next).next
  have u5 := ld5.next
  simp only [M5, Mem.alloc_next, Mem.endBlock_next] at u5
  rw [← x5] at u5
  have m5lt : ∀ b', b' < m.next → b' < M5.next := fun b' lt => by simp [M5]; omega
  have rb5 : m5'.blocks rb = m.blocks rb := by
    rw [e5 rb (by omega), uu5.low rb (m5lt rb rlt), lowM5 rb rlt]
  have al5 : ∀ b', b' < m.next → (m5'.blocks b').alive = (m.blocks b').alive ∧
      (m5'.blocks b').size = (m.blocks b').size := fun b' lt => by
    rw [e5 b' (by omega), uu5.low b' (m5lt b' lt), lowM5 b' lt]; exact ⟨rfl, rfl⟩
  have tr5 : ∀ o' t' ty, m5'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e5 tb (by omega)), ld5.read tb o' t' ty (m5lt tb tlt), read_of_block_eq (lowM5 tb tlt)]
  have tc5 : m5'.CanRead (.ptr tb toff tt) :=
    canRead_of_block_eq (e5 tb (by omega)) (ld5.can tb toff tt (m5lt tb tlt) (canRead_of_block_eq (lowM5 tb tlt) can))
  have call5 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m4 F4 x c' ty v → x ≠ 5 → c' ≠ m.next + 5 →
      c' < m4.next → Val m5' F5 x c' ty v := fun h hx h1 h2 =>
    h.leafCall (x := 5) hx rfl h1 h2 ld5 e5
  -- `live 6`, `offset <= size()`; `live 7`, its cast.
  obtain ⟨m6, run6, v66, I6, e6, l6, n6, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k5) (fr := F5) (x := 6)
    (b := m.next + 6) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 4)) (.copy (.var 5)))
    (v := .int (if i ≤ 24 then 1 else 0)) I5
    (by simp [F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl rfl
    (rvalue_binop' ((call5 v44 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).int
      (v55.live (by decide) (by omega) (by omega)).int (le_eval ilt nlt)) (by split <;> rfl)
  let F6 := (fput F5 6 m5'.next).next
  obtain ⟨m7, run7, v77, I7, e7, l7, n7, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k5) (fr := F6) (x := 7)
    (b := m.next + 7) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 6)))
    (v := .int (if i ≤ 24 then 1 else 0)) I6
    (by simp [F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl rfl
    (rvalue_cast_eq (v66.live (by decide) (by omega) (by omega)).int (by split <;> rfl)) (by split <;> rfl)
  let F7 := (fput F6 7 m6.next).next
  have ov67 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m5' F5 x c' ty v → x ≠ 6 → x ≠ 7 →
      c' ≠ m.next + 6 → c' ≠ m.next + 7 → c' < m5'.next → Val m7 F7 x c' ty v := fun h x6 x7 c6 c7 lt =>
    (h.leafOver x6 (e6 _ c6 (by omega))).leafOver x7 (e7 _ c7 (by omega))
  have low7 : ∀ b', b' < m.next → m7.blocks b' = m5'.blocks b' := fun b' lt => by rw [l7 b' lt, l6 b' lt]
  have from0 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
      Val m7 F7 x c' ty v := fun h hx hc =>
    ov67 (call5 (ov4 h (by omega) (by omega) (by omega)) (by omega) (by omega) (by omega)) (by omega) (by omega)
      (by omega) (by omega) (by omega)
  by_cases hle : i ≤ 24
  · have v7' : Val m7 F7 7 m6.next (.int ⟨64, true⟩) (.int 1) := by rwa [ite_eq_left hle] at v77
    have st8 : P.step orc { mem := m7, made := k5, stack := [F7], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 2], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) v7'.int
    let G := F7.jump 2
    -- `live 8`, `count == dynamic_extent`, and the branch to the count's default.
    obtain ⟨m8, run8, v88, I8, e8, l8, n8, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k5) (fr := G) (x := 8)
      (b := m.next + 8) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 3)) (.const 18446744073709551615))
      (v := .int 1) I7
      (by simp [G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl rfl
      (rvalue_binop' (((from0 v3 (by decide) rfl).jump 2).live (by decide) (by omega) (by omega)).int (int_const _)
        (by simp [TbcCore.BinOp.eval, TbcCore.IntTy.wrap])) rfl
    let G1 := (fput G 8 m7.next).next
    have st9 : P.step orc { mem := m8, made := k5, stack := [G1], status := .running } =
        { mem := m8, made := k5, stack := [G1.jump 3], status := .running } :=
      step_branch' (yes := 3) (no := 4) (by simp [G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) v88.int
    let G2 := G1.jump 3
    have I8' : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m8 G2.locals :=
      I8.weaken (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)
    have at2 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
        Val m8 G2 x c' ty v := fun h hx hc =>
      (((from0 h hx hc).jump 2).leafOver (by omega) (e8 _ (by omega) (by omega))).jump 3
    have low8 : ∀ b', b' < m.next → m8.blocks b' = m5'.blocks b' := fun b' lt => by rw [l8 b' lt, low7 b' lt]
    -- `live 9`, `data()` into it.
    let M9 := (m8.endBlock (m.next + 9)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have lowM9 : ∀ b', b' < m.next → M9.blocks b' = m5'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), low8 b' lt]
    obtain ⟨n9, k9, w9, m9, m9', run9, post9, v99, I9, e9, x9⟩ := leaf_live_call (P := P) (o := orc) (k := k5)
      (fr := G2) (x := 9) (b := m.next + 9) (ty := .ptr) I8'
      (by simp [G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl
      (by simp [G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl
      (operands_cons ((at2 v1 (by decide) rfl).live (by decide) (by omega) (by omega)).operand operands_nil)
      (spec_d (.ptr tb toff tt) (.ptr b o tg)) found_d
      ⟨(I8'.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM9 tb tlt) tc5,
        by rw [read_of_block_eq (lowM9 tb tlt), tr5]; exact rp⟩ id (s24_data_keeps rfl)
    obtain ⟨rfl, ld9, ot9⟩ := post9
    let G3 := (fput G2 9 m8.next).next
    have u9 := ld9.next
    simp only [M9, Mem.alloc_next, Mem.endBlock_next] at u9
    rw [← x9] at u9
    have m9lt : ∀ b', b' < m.next → b' < M9.next := fun b' lt => by simp [M9]; omega
    have low9b : m9'.blocks b = m5'.blocks b := by
      rw [e9 b (by omega), ot9 b (m9lt b blt) (fun _ _ _ e => by cases e; exact hbt), lowM9 b blt]
    have rb9 : m9'.blocks rb = m.blocks rb := by
      rw [e9 rb (by omega), ot9 rb (m9lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM9 rb rlt, rb5]
    have tr9 : ∀ o' t' ty, m9'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
      rw [read_of_block_eq (e9 tb (by omega)), ld9.read tb o' t' ty (m9lt tb tlt), read_of_block_eq (lowM9 tb tlt), tr5]
    have tc9 : m9'.CanRead (.ptr tb toff tt) :=
      canRead_of_block_eq (e9 tb (by omega)) (ld9.can tb toff tt (m9lt tb tlt) (canRead_of_block_eq (lowM9 tb tlt) tc5))
    have at3 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
        Val m9' G3 x c' ty v := fun h hx hc =>
      (at2 h hx hc).leafCall (x := 9) (by omega) rfl (by omega) (by omega) ld9 e9
    -- `live 10`, `data() + offset` into it.
    obtain ⟨m10, run10, v1010, I10, e10, l10, n10, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k9) (fr := G3)
      (x := 10) (b := m.next + 10) (ty := .ptr) (rv := .offset (.copy (.var 9)) (.copy (.var 2)) 1)
      (v := .ptr b (o + i) tg) I9
      (by simp [G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) (by simp [G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7])
      rfl rfl
      (rvalue_offset' (v99.live (by decide) (by omega) (by omega)).operand
        ((at3 v2 (by decide) rfl).live (by decide) (by omega) (by omega)).int
        (offset_in i (by rw [leaf_live_low (by omega) (by omega), low9b, (al5 b blt).1]; exact alb)
          (by rw [leaf_live_low (by omega) (by omega), low9b, (al5 b blt).2]; omega))) rfl
    let G4 := (fput G3 10 m9'.next).next
    -- `live 11`, `size()` into it.
    let M11 := (m10.endBlock (m.next + 11)).alloc (Blk.fresh .«local» u64.width)
    have eM11 : ∀ b', b' < m.next → M11.blocks b' = m9'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), l10 b' lt]
    obtain ⟨n11, k11, w11, m11, m11', run11, post11, v1111, I11, e11, x11⟩ := leaf_live_call (P := P) (o := orc)
      (k := k9) (fr := G4) (x := 11) (b := m.next + 11) (ty := u64) I10
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7])
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl
      (operands_cons (((at3 v1 (by decide) rfl).leafOver (by decide) (e10 _ (by omega) (by omega))).live
        (by decide) (by omega) (by omega)).operand operands_nil)
      (size24_correct P (.ptr tb toff tt)) found_s ⟨(I10.fresh.endBlock _).alloc _, rfl, rfl⟩ id s24_size_keeps
    obtain ⟨rfl, uu11⟩ := post11
    have ld11 := uu11.loads
    let G5 := (fput G4 11 m10.next).next
    have u11 := ld11.next
    simp only [M11, Mem.alloc_next, Mem.endBlock_next] at u11
    rw [← x11] at u11
    have m11lt : ∀ b', b' < m.next → b' < M11.next := fun b' lt => by simp [M11]; omega
    have at5 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
        Val m11' G5 x c' ty v := fun h hx hc =>
      ((at3 h hx hc).leafOver (by omega) (e10 _ (by omega) (by omega))).leafCall (x := 11) (by omega) rfl (by omega)
        (by omega) ld11 e11
    -- `live 12`, `size() - offset` into it.
    obtain ⟨m12, run12, v1212, I12, e12, l12, n12, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k11) (fr := G5)
      (x := 12) (b := m.next + 12) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 11)) (.copy (.var 2)))
      (v := .int ((24 - i : Nat) : Int)) I11
      (by simp [G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7])
      (by simp [G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) rfl rfl
      (rvalue_binop' (v1111.live (by decide) (by omega) (by omega)).int
        ((at5 v2 (by decide) rfl).live (by decide) (by omega) (by omega)).int (sub_eval nlt hle))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let G6 := (fput G5 12 m11'.next).next
    have rb12 : m12.blocks rb = m.blocks rb := by
      rw [l12 rb rlt, e11 rb (by omega), uu11.low rb (m11lt rb rlt),
        eM11 rb rlt, rb9]
    have alb12 : (m12.blocks b).alive = true := by
      rw [l12 b blt, e11 b (by omega), uu11.low b (m11lt b blt), eM11 b blt, low9b, (al5 b blt).1]; exact alb
    have v10' : Val m12 G6 10 m9'.next .ptr (.ptr b (o + i) tg) :=
      ((v1010.leafCall (x := 11) (by decide) rfl (by omega) (by omega) ld11 e11)).leafOver (by decide)
        (e12 _ (by omega) (by omega))
    have pre : SpanCtorPre (.ptr rb ro rt) (.ptr b (o + i) tg) (24 - i) m12 [.ptr rb ro rt, .ptr b (o + i) tg, .int (24 - i : Nat)] :=
      ⟨I12.fresh, rfl, canWrite_of_block_eq rb12 w, fun b' o' t' e => by cases e; rw [rb12]; exact fits _ _ _ rfl,
        by omega, Or.inr ⟨b, o + i, tg, rfl, alb12⟩⟩
    obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k11) I12 rlt
      (by simp [G6, G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7])
      (by simp [G6, G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7])
      (operands_cons ((at5 v0 (by decide) rfl).leafOver (by decide) (e12 _ (by omega) (by omega))).operand
        (operands_cons v10'.operand (operands_cons v1212.operand operands_nil)))
      (spec_c _ _ (24 - i)) found_c pre
    have hrun : P.run orc (2 + (n5 + (2 + (2 + (1 + (2 + (1 + (n9 + (2 + (n11 + (2 + j)))))))))))
        ((subspanFn).call m [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] k) =
        { mem := M', made := kk, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run4, run_add, run5, run_add, run6, run_add, run7, run_add, run_one, st8,
        run_add, run8, run_add, run_one, st9, run_add, run9, run_add, run10, run_add, run11, run_add, run12]
      exact hr
    exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by
      rw [hrun]; rw [Int.ofNat_sub hle] at rd2; exact ⟨hle, rd1, rd2, W⟩⟩
  · have v7' : Val m7 F7 7 m6.next (.int ⟨64, true⟩) (.int 0) := by rwa [ite_eq_right hle] at v77
    have st8 : P.step orc { mem := m7, made := k5, stack := [F7], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F7, F6, F5, F4, fr, subspanFn, sizeFn_8, dataFn_7, spanFn_7]) v7'.int
    have st9 : P.step orc { mem := m7, made := k5, stack := [F7.jump 1], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .trap } :=
      step_trap' (by simp [F7, F6, F5, F4, fr, subspanFn]; rfl)
    have hrun : P.run orc (2 + (n5 + (2 + (2 + 2))))
        ((subspanFn).call m [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] k) =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run4, run_add, run5, run_add, run6, run_add, run7, run_two, st8, st9]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I7.keeps.all⟩

/-! ## The spans' leaves in `TbcHeap.Lowered.DsInt.program` -/

theorem s24found :
    program.find sizeFn_8.name = some sizeFn_8 ∧ program.find dataFn_7.name = some dataFn_7 ∧
      program.find spanFn_7.name = some spanFn_7 ∧ program.find subspanFn.name = some subspanFn := by
  decide +kernel

/-- `subspan(offset)` of a `span<char, 24>` in `TbcHeap.Lowered.DsInt.program`. -/
theorem sub24_program (r t : Value) (b o : Nat) (tg : Tag) (i : Nat) :
    Triple program subspanFn (Sub24Pre r t b o tg i) (SubPost r b o tg 24 i) :=
  sub24_correct program s24found.1 s24found.2.1 s24found.2.2.1 data24_program spanCtor_program r t b o tg i

end Sub24


section Append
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
  vmvK vmvO smvK smv smvO kclean loads_all live_val live_obj live_assign step_dead assign_at within_ptr store_next op_at own_lt
  outside_ptr outs_cons outs_nil inside_ptr)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## The model -/

theorem textLength_eq {t : List Char} {x : TbcDs.Text} (hx : TbcDs.Str.Valid t x) :
    TbcDs.Str.textLength x = (TbcDs.Str.textOf t x).length := by
  cases x with
  | outside cs => rfl
  | own start len =>
    simp only [TbcDs.Str.Valid] at hx
    simp only [TbcDs.Str.textLength, TbcDs.Str.textOf, List.length_take, List.length_drop]; omega

/-- With room, `append` writes in place: the storage, inline or on the heap, and its capacity stay. -/
theorem append_room {s : TbcDs.Str} {t : List Char} {x : TbcDs.Text} (h : s.Rep t) (hx : TbcDs.Str.Valid t x)
    (room : (TbcDs.Str.textOf t x).length ≤ s.bytes.cap - s.size) :
    ∃ s', s.append maximum x = .ok s' ∧ s'.Rep (t ++ TbcDs.Str.textOf t x) ∧ s'.heap = s.heap ∧
      s'.bytes.cap = s.bytes.cap := by
  have sc := h.2.1
  have e : ∀ M, s.append M x = s.append maximum x := fun M => by
    unfold TbcDs.Str.append
    rw [TbcDs.Str.chars_ok h hx, Res.ok_bind, Res.ok_bind]
    by_cases ce : TbcDs.Str.textOf t x = []
    · rw [if_pos ce, if_pos ce]
    · rw [if_neg ce, if_neg ce, if_pos room, if_pos room]
  have hp : ∃ s', s.append maximum x = .ok s' ∧ s'.heap = s.heap ∧ s'.bytes.cap = s.bytes.cap := by
    unfold TbcDs.Str.append
    rw [TbcDs.Str.chars_ok h hx, Res.ok_bind]
    by_cases ce : TbcDs.Str.textOf t x = []
    · rw [if_pos ce]; exact ⟨s, rfl, rfl, rfl⟩
    · rw [if_neg ce, if_pos room]
      obtain ⟨b1, he1, hc1, -⟩ := TbcDs.Bytes.writeN_ok (TbcDs.Str.textOf t x) s.bytes s.size (by omega)
      rw [he1, Res.ok_bind]
      obtain ⟨s2, he2, hh2, -, hc2, -⟩ := TbcDs.Str.setSize_ok (s := { s with bytes := b1 })
        (n := s.size + (TbcDs.Str.textOf t x).length) (by simp [hc1]; omega) (by simpa [hc1] using h.2.2.1)
      exact ⟨s2, he2, hh2, by rw [hc2]; exact hc1⟩
  obtain ⟨s', hs', hh, hc⟩ := hp
  rcases TbcDs.Str.append_rep h (t.length + (TbcDs.Str.textOf t x).length) hx (Nat.le_refl _) with ⟨s3, e3, r3⟩ | ⟨e3, -⟩
  · rw [e, hs'] at e3; cases e3; exact ⟨s', hs', r3, hh, hc⟩
  · rw [e, hs'] at e3; cases e3

/-- Without room, `append` is `reallocate(grownCapacity(count), text)`. -/
theorem append_grow {s : TbcDs.Str} {t : List Char} {x : TbcDs.Text} (h : s.Rep t) (hx : TbcDs.Str.Valid t x)
    (room : s.bytes.cap - s.size < (TbcDs.Str.textOf t x).length) :
    s.append maximum x =
      (do let cap ← TbcDs.Str.grown maximum s (TbcDs.Str.textOf t x).length; s.reallocate cap (TbcDs.Str.textOf t x)) := by
  unfold TbcDs.Str.append
  rw [TbcDs.Str.chars_ok h hx, Res.ok_bind, if_neg (fun e => by rw [e] at room; simp at room), if_neg (by omega)]

-- adapted from TbcHeap/StringPush.lean's `grown_ok` (private there): any count
theorem grown_okA {s : TbcDs.Str} {a g : Nat} (h : TbcDs.Str.grown maximum s a = .ok g) : s.size + a ≤ g ∧ g < 2 ^ 62 := by
  unfold TbcDs.Str.grown at h
  split at h
  · cases h
  · have ge := TbcDs.Str.rounded_ge h
    have m1 := Nat.le_max_left (s.size + a) (2 * s.bytes.cap)
    unfold TbcDs.Str.rounded at h
    split at h
    · cases h
    · rename_i hc
      cases h
      simp only [maximum] at hc
      omega

/-! ## What the `String` keeps -/

/-- What a frame that wrote only its locals keeps of a block below it. -/
theorem keepsB_inv {m0 m : Mem} {L : List Nat} {b : Nat} (I : Inv [] (fun _ => False) m0 m L) (lt : b < m0.next) :
    KeepsB m0 m b :=
  ⟨fun off t ty => I.keeps.read b off t ty lt id (by simp), fun o => ⟨I.keeps.owned b lt id o, (I.keeps.root b _ lt id o.root).2.1⟩,
   fun off t c => I.keeps.can b off t lt id (by simp) c⟩

/-! ## The text -/

theorem TextIn.valid {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value} {x : TbcDs.Text}
    (h : TextIn m pb off s t p x) : TbcDs.Str.Valid t x := by
  cases x with
  | outside cs => trivial
  | own start len => exact h.1

/-- The text's `char`s read from `p`, in a block below `m.next`, through the root's tag when it is the `String`'s
block or its storage. -/
theorem TextIn.any {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value} {x : TbcDs.Text}
    (h : StrAt m pb off s t) (fresh : m.Fresh) (ti : TextIn m pb off s t p x) :
    TextAny m p (TbcDs.Str.textOf t x) ∧ ∀ b o tg, p = .ptr b o tg → TbcDs.Str.textOf t x ≠ [] →
      b < m.next ∧ (b = pb → tg = 0) ∧ ∀ hb, Owns m pb off hb → b = hb → tg = 0 := by
  cases x with
  | outside cs =>
    obtain ⟨adm, b8, tx⟩ := ti
    refine ⟨⟨adm, b8, ?_⟩, fun b o tg e ne => ?_⟩
    · rcases tx with h0 | ⟨b, o, tg, rfl, can, fit, rd, -, -⟩
      · exact Or.inl h0
      · exact Or.inr ⟨b, o, tg, rfl, can, fit, rd⟩
    · rcases tx with h0 | ⟨b', o', tg', e', can, -, -, n1, n2⟩
      · exact absurd h0 ne
      · subst e'; cases e
        exact ⟨fresh.lt_of_canRead can, fun e => absurd e n1, fun hb ow e => absurd e (n2 hb ow)⟩
  | own start len =>
    obtain ⟨hl, dp, hd, rfl⟩ := ti
    have sz := h.rep.1
    have mem : ∀ c ∈ TbcDs.Str.textOf t (.own start len), c ∈ t := fun c hc =>
      List.mem_of_mem_drop (List.mem_of_mem_take hc)
    have get : ∀ i (hi : i < (TbcDs.Str.textOf t (.own start len)).length),
        (TbcDs.Str.textOf t (.own start len))[i] = t[start + i]'(by simp [TbcDs.Str.textOf] at hi; omega) := by
      intro i hi
      simp [TbcDs.Str.textOf, List.getElem_take, List.getElem_drop]
    have len' : (TbcDs.Str.textOf t (.own start len)).length = len := by
      simp [TbcDs.Str.textOf]; omega
    rcases hd with ⟨hh, rfl⟩ | ⟨hh, hb, ow, rfl⟩
    · have le23 : t.length ≤ 23 := by have := h.rep.2.1; rw [h.rep.2.2.1 hh] at this; simp [TbcDs.Str.inline] at this; omega
      obtain ⟨-, tx, -⟩ := h.repr.resolve_right fun hr => by rw [hr.1] at hh; cases hh
      refine ⟨⟨rfl, fun c hc => h.bytes c (mem c hc), Or.inr ⟨pb, off + 8 + start, 0, rfl, h.own.root.canRead _, ?_,
        fun i hi => ?_⟩⟩, fun b o tg e _ => ?_⟩
      · have := h.fits; rw [len']; omega
      · rw [get i hi, show off + 8 + start + i = off + 8 + (start + i) by omega]
        exact tx.1 (start + i) _
      · cases e
        exact ⟨h.lt fresh, fun _ => rfl, fun _ _ _ => rfl⟩
    · obtain ⟨-, -, -, ht⟩ := StrAt.owns h fresh ow
      refine ⟨⟨rfl, fun c hc => h.bytes c (mem c hc), Or.inr ⟨hb, 0 + start, 0, rfl, ht.own.root.canRead _, ?_,
        fun i hi => ?_⟩⟩, fun b o tg e _ => ?_⟩
      · rw [ht.size, len']; have := h.rep.2.1; omega
      · rw [get i hi, show 0 + start + i = 0 + (start + i) by omega]
        exact ht.text.1 (start + i) _
      · cases e
        exact ⟨own_lt ht.own fresh, fun _ => rfl, fun _ _ _ => rfl⟩

/-- A text in blocks a stretch of the run kept. -/
theorem _root_.TbcHeap.Lowered.StringInt.TextAny.keepsB {m m' : Mem} {p : Value} {x : List Char} (h : TextAny m p x)
    (k : ∀ b o tg, p = .ptr b o tg → x ≠ [] → KeepsB m m' b) : TextAny m' p x := by
  refine ⟨h.1, h.2.1, ?_⟩
  rcases h.2.2 with h0 | ⟨b, o, tg, rfl, can, fit, rd⟩
  · exact Or.inl h0
  · by_cases h0 : x = []
    · exact Or.inl h0
    have K := k b o tg rfl h0
    have rd' : ∀ i (hi : i < x.length), m'.read (.ptr b (o + i) tg) i8 = some (.int (sbyte x[i])) := fun i hi => by
      rw [K.read]; exact rd i hi
    refine Or.inr ⟨b, o, tg, rfl, K.can _ _ can, ?_, rd'⟩
    have := (Mem.read_bounds (rd' (x.length - 1) (by have := List.length_pos_iff.2 h0; omega))).2
    simp [MemTy.width] at this; have := List.length_pos_iff.2 h0; omega

/-! ## Growth: `reallocate(grownCapacity(count), text)` -/

set_option maxHeartbeats 8000000 in
/-- Block 5 of `append`. -/
theorem ap_grow {P : Program}
    (found_gr : P.find grownCapacityFn_2.name = some grownCapacityFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_gr : ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {x : TbcDs.Text} {p : Value} {m0 m : Mem} {L : List Nat}
    {o : Oracle} {k : Nat} {vs0 : List Value} {V B4 B5 : Nat}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (hx : TbcDs.Str.Valid t x)
    (ta : TextAny m0 p (TbcDs.Str.textOf t x))
    (tlo : ∀ b o tg, p = .ptr b o tg → TbcDs.Str.textOf t x ≠ [] → b < m0.next)
    (room : s.bytes.cap - s.size < (TbcDs.Str.textOf t x).length)
    (I : Inv [] (fun _ => False) m0 m L)
    (v0 : Val m (F appendFn L 5 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v4 : Val m (F appendFn L 5 0) 4 B4 .ptr (.ptr V 0 0))
    (v5 : Val m (F appendFn L 5 0) 5 B5 u64 (.int (TbcDs.Str.textOf t x).length))
    (ownV : m.Own V) (rpV : m.read (.ptr V (0 + 0) 0) .ptr = some p)
    (rnV : m.read (.ptr V (0 + 8) 0) u64 = some (.int (TbcDs.Str.textOf t x).length))
    (lo : m0.next + 33 ≤ V ∧ m0.next + 33 ≤ B4 ∧ m0.next + 33 ≤ B5) (hi : V < m.next ∧ B4 < m.next ∧ B5 < m.next)
    (l32 : L[32]? = some (m0.next + 32)) :
    Fin P o (St m k (F appendFn L 5 0))
      (fun r m' => AppendPost pb off s t x m0 vs0 r m' ∧ (s.append maximum x ≠ .trap → Granted o r)) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have sz := h0.rep.1
  have heq := textLength_eq hx
  have hgrow := append_grow h0.rep hx room
  generalize hcs : TbcDs.Str.textOf t x = cs at ta tlo room v5 rnV hgrow heq
  have clt : cs.length < 2 ^ 64 := u64_lt rnV
  -- `live 32`; `grownCapacity(count)` into it.
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) (fn := appendFn) (b := 5) (i := 0)
    (ty := u64) I rfl l32 rfl
  generalize hL1 : L.set 32 m.next = L1 at st1 sl1 I1
  have g1 : ∀ y, y ≠ 32 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F appendFn L1 5 1) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v51 : Val m1 (F appendFn L1 5 1) 5 B5 u64 (.int cs.length) := vmv v5 (g1 5 (by decide)) (e1 _ (by omega) (by omega))
  have S1 : StrAt m1 pb off s t := strKeeps h0 fresh0 I1.keeps.all
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m1 k (F appendFn L1 5 1)) (spec_gr pb off s t cs.length)
    rfl rfl rfl (operands_cons v01.operand (operands_cons v51.operand operands_nil)) found_gr ⟨⟨I1.fresh, rfl, S1⟩, clt⟩
  have R1 : Reach P o (St m k (F appendFn L 5 0)) (St m1 k (F appendFn L1 5 1)) := Reach.one st1
  cases r2 with
  | trap => exact hp2.elim
  | unwind e =>
    obtain ⟨he, hg, -, L2⟩ := hp2
    have hs2 := ha2.unwind_eq
    rw [unwindInto_out rfl] at hs2
    have htr : s.append maximum x = .trap := by rw [hgrow, hg]; rfl
    exact (R1.trans ⟨n2, hs2⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inl ⟨he, htr⟩, intact_of (fr := F appendFn L1 5 1) (I1.loadsP L2) h0 fresh0⟩, fun h' => absurd htr h'⟩
  | ret rv =>
  cases rv with
  | none => exact hp2.elim
  | some w =>
  obtain ⟨g, hg, rfl, S2, L2⟩ := hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  obtain ⟨gle, glt⟩ := grown_okA hg
  replace L2 : Loads m1 m2 := L2
  have K2 : KeepsAll m1.next m1 m2 := loads_all L2
  have hL2 : m1.next ≤ m2.next := L2.next
  have hn1 := I1.next
  obtain ⟨m3, hw3, v32, o3, n3, f3, a3⟩ := (smvK (b' := 5) (i' := 1) sl1 K2 (by omega)).store (v := .int g)
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have I2 := I1.loadsP L2
  have I3 : Inv [] (fun _ => False) m0 m3 L1 := I2.local_ (fun b lt => o3 b (by omega)) (f3 I2.fresh) a3 (by omega)
  have R3 : Reach P o (St m k (F appendFn L 5 0)) (St m3 k2 (F appendFn L1 5 2)) :=
    (R1.trans ⟨n2, hs2⟩).step (step_resume_some rfl hw3)
  have mv3 : ∀ {y c ty v}, Val m1 (F appendFn L1 5 1) y c ty v → c < m1.next → c ≠ m.next →
      Val m3 (F appendFn L1 5 2) y c ty v :=
    fun h lt ne => vmv (vmvK (b' := 5) (i' := 1) h rfl K2 lt) rfl (o3 _ ne)
  have v03 := mv3 v01 (by omega) (by omega)
  have v43 : Val m3 (F appendFn L1 5 2) 4 B4 .ptr (.ptr V 0 0) :=
    mv3 (vmv v4 (g1 4 (by decide)) (e1 _ (by omega) (by omega))) (by omega) (by omega)
  have S3 : StrAt m3 pb off s t := strKeeps h0 fresh0 I3.keeps.all
  have eV : ∀ (j : Nat) ty, m3.read (.ptr V (0 + j) 0) ty = m.read (.ptr V (0 + j) 0) ty := fun j ty => by
    rw [read_of_block_eq (o3 _ (by omega)), (K2 .null 0).read V _ 0 ty (by omega) (fun _ _ _ e => by cases e),
      read_of_block_eq (e1 _ (by omega) (by omega))]
  have ownV3 : m3.Own V := by
    have := (K2 .null 0).own V (by omega) (ownV.of_block_eq (e1 _ (by omega) (by omega)))
    exact this.of_block_eq (o3 _ (by omega))
  -- `reallocate(capacity, text)`.
  have ta3 : TextAny m3 p cs := ta.keepsB fun b o tg e ne => keepsB_inv I3 (tlo b o tg e ne)
  obtain ⟨n4, r4, m4, ⟨hp4, granted⟩, ha4⟩ := call_rule_oracle (o := o) (s := St m3 k2 (F appendFn L1 5 2))
    (spec_re pb off s t g p cs) rfl rfl rfl
    (operands_cons v03.operand (operands_cons v32.next.operand (operands_cons (op_at v43 ownV3 (by rw [eV]; exact rpV))
      (operands_cons (op_at v43 ownV3 (by rw [eV]; exact rnV)) operands_nil)))) found_re
    ⟨⟨I3.fresh, rfl, S3⟩, by omega, glt, ta3⟩
  have hn3 : m1.next ≤ m3.next := by omega
  cases r4 with
  | trap => exact hp4.elim
  | unwind e =>
    obtain ⟨he, -, ka, fr4, dd4, nx4⟩ := hp4
    have hs4 := ha4.unwind_eq
    rw [unwindInto_out rfl] at hs4
    have I4 : Inv [] (fun _ => False) m0 m4 L1 := I3.call (KeepsOut.of_all ka) dd4 fr4 nx4
    refine (R3.trans ⟨n4, hs4⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inr ⟨he, by omega, ?_⟩, intact_of (fr := F appendFn L1 5 2) I4 h0 fresh0⟩, fun _ => granted⟩
    obtain ⟨s', hre, -⟩ := TbcDs.Str.reallocate_rep h0.rep cs (cap := g) (by omega)
    rw [hgrow, hg, Res.ok_bind, hre]; nofun
  | ret rv =>
  cases rv with
  | some _ => exact hp4.elim
  | none =>
  obtain ⟨s', hb, hre, S4, ow4, le4, freed4, mem4, RW⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have st5 : P.step o { mem := m4, made := k4, stack := [F appendFn L1 5 2], status := .ret none } =
      St m4 k4 (F appendFn L1 5 3) := step_resume rfl
  have st6 : P.step o (St m4 k4 (F appendFn L1 5 3)) =
      { mem := m4.release (F appendFn L1 5 3), made := k4, stack := [], status := .ret none } := step_ret_none' rfl
  have R6 := ((R3.trans ⟨n4, hs4⟩).step st5).step st6
  have hI3 := I3.next
  replace le4 : m3.next ≤ hb := le4
  replace RW : Rewrites pb off m3 m4 := RW
  have locs : ∀ b ∈ L1, m0.next ≤ b ∧ b < m3.next := fun b hb => ⟨I3.above b hb, I3.below b hb⟩
  have rel : ∀ b, (b < m0.next ∨ m3.next ≤ b) → (m4.release (F appendFn L1 5 3)).blocks b = m4.blocks b := fun b hb =>
    Mem.release_other _ (F appendFn L1 5 3) (fun hm => by have := locs b hm; omega)
  have owns_iff : ∀ b, Owns m3 pb off b ↔ Owns m0 pb off b := fun b => by
    unfold Owns; rw [I3.keeps.read pb _ 0 .ptr plt id (by simp)]
  refine R6.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by rw [hgrow, hg, Res.ok_bind]; exact hre, ?_,
    by rw [read_of_block_eq (rel pb (Or.inl plt)), mem4, I3.keeps.read pb _ 0 .ptr plt id (by simp)],
    ⟨?_, ?_, ?_, ?_, ?_⟩, Or.inr ⟨by omega, fun hb' ow => ?_, hb, ?_, by omega⟩⟩, fun _ _ _ e => by cases e⟩
  · rw [hcs]
    refine strBlocks S4 (rel pb (Or.inl plt)) fun b ow => rel b (Or.inr ?_)
    unfold Owns at ow ow4; rw [ow4] at ow; cases ow; exact le4
  · exact (I3.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m0 pb off) (by simp) (by simp)).trans
      ((RW.keeps.mono I3.next).weaken (by simp) fun b o => (owns_iff b).1 o) |>.trans
      (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
  · intro hb' ow
    have hlt := (StrAt.owns h0 fresh0 ow).2.2.1
    rcases RW.old hb' ((owns_iff hb').2 ow) with o4 | d4
    · left; unfold Owns at o4 ⊢; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact o4
    · right; rw [rel hb' (Or.inl hlt)]; exact d4
  · intro b le alv
    by_cases hm : b ∈ L1
    · rw [Mem.release_local _ (F appendFn L1 5 3) hm] at alv; cases alv
    · rw [Mem.release_other _ (F appendFn L1 5 3) hm] at alv
      by_cases lt : b < m3.next
      · exfalso
        cases hm2 : (m3.blocks b).alive with
        | true => exact hm (I3.conf b le hm2)
        | false => rw [RW.keeps.dead b lt hm2] at alv; cases alv
      · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact RW.new b (by omega) alv
  · exact RW.fresh.release _
  · simp only [Mem.release_next]; have := RW.next; omega
  · rw [rel hb' (Or.inl (StrAt.owns h0 fresh0 ow).2.2.1)]; exact freed4 hb' ((owns_iff hb').2 ow)
  · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact ow4

/-! ## On the heap: `count <= capacity - size`, then `memmove`, the size and the NUL -/

set_option maxHeartbeats 16000000 in
/-- Blocks 3 and 6 of `append`: on the heap, with room, the text moved past the size, the size stored, the NUL;
without, block 5. -/
theorem ap_heap {P : Program}
    (found_gr : P.find grownCapacityFn_2.name = some grownCapacityFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (found_vd : P.find dataFn_5.name = some dataFn_5) (nf_mm : P.find "memmove" = none)
    (spec_gr : ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    (spec_vd : ∀ r p n, Triple P dataFn_5 (ViewPre r p n) (ViewDataPost p))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {x : TbcDs.Text} {p : Value} {m0 m : Mem} {L : List Nat}
    {o : Oracle} {k : Nat} {vs0 : List Value} {V B4 B5 : Nat}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (ti : TextIn m0 pb off s t p x) (hs : s.heap = true)
    (hne : TbcDs.Str.textOf t x ≠ [])
    (I : Inv [] (fun _ => False) m0 m L)
    (v0 : Val m (F appendFn L 3 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v4 : Val m (F appendFn L 3 0) 4 B4 .ptr (.ptr V 0 0))
    (v5 : Val m (F appendFn L 3 0) 5 B5 u64 (.int (TbcDs.Str.textOf t x).length))
    (ownV : m.Own V) (rpV : m.read (.ptr V (0 + 0) 0) .ptr = some p)
    (rnV : m.read (.ptr V (0 + 8) 0) u64 = some (.int (TbcDs.Str.textOf t x).length))
    (lo : m0.next + 33 ≤ V ∧ m0.next + 33 ≤ B4 ∧ m0.next + 33 ≤ B5) (hi : V < m.next ∧ B4 < m.next ∧ B5 < m.next)
    (lx : ∀ y, (9 ≤ y ∧ y ≤ 16) ∨ y = 32 → L[y]? = some (m0.next + y)) :
    Fin P o (St m k (F appendFn L 3 0))
      (fun r m' => AppendPost pb off s t x m0 vs0 r m' ∧ (s.append maximum x ≠ .trap → Granted o r)) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have sz := h0.rep.1
  have hx := ti.valid
  have heq := textLength_eq hx
  obtain ⟨ta, tlo⟩ := TextIn.any h0 fresh0 ti
  obtain ⟨-, c1, c2, hb, hbne, r8, r16, r24, ht⟩ := h0.repr.resolve_left fun h => by rw [h.1] at hs; cases hs
  have hblt := own_lt ht.own fresh0
  have tcap : t.length ≤ s.bytes.cap := by have := h0.rep.2.1; omega
  have fits0 := h0.fits
  have hm : m0.next + 33 ≤ m.next := by omega
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m0 m' L' → ∀ b o ty, b < m0.next →
      m'.read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty := fun I' b o ty lt => I'.keeps.read b o 0 ty lt id (by simp)
  have ownI : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m0 m' L' →
      ∀ b, b < m0.next → m0.Own b → m'.Own b ∧ (m'.blocks b).size = (m0.blocks b).size :=
    fun I' b lt ow => ⟨I'.keeps.owned b lt id ow, (I'.keeps.root b _ lt id ow.root).2.1⟩
  have hmax : (TbcDs.Str.textOf t x).length < 2 ^ 64 := u64_lt rnV
  -- `live 9`, `&heap_`.
  obtain ⟨m1, R1, v9, I1, n1, e1⟩ := live_assign (P := P) (o := o) (k := k) (fn := appendFn) (b := 3) (i := 0) (x := 9)
    (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I rfl (lx 9 (by omega)) rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L.set 9 m.next) (b' := 3) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m.blocks pb := e _ (by omega) (by omega)
      have ow := ownI I pb plt h0.own
      exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact ow.1.1) (by rw [epb, ow.2]; omega))) rfl
  generalize hL1 : L.set 9 m.next = L1 at R1 v9 I1
  -- `live 10`, `auto& heap`.
  obtain ⟨m2, R2, v10, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := appendFn) (b := 3) (i := 2) (x := 10)
    (ty := .ptr) (rv := .use (.copy (.var 9))) (v := .ptr pb (off + 8) 0) I1 rfl
    (by rw [← hL1, List.getElem?_set_ne (by decide)]; exact lx 10 (by omega)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L1.set 10 m1.next) (b' := 3) (i' := 3) v9 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) rfl
  generalize hL2 : L1.set 10 m1.next = L2 at R2 v10 I2
  -- `live 11`, the capacity.
  obtain ⟨m3, R3, v11, I3, n3, e3⟩ := live_assign (P := P) (o := o) (k := k) (fn := appendFn) (b := 3) (i := 4) (x := 11)
    (ty := u64) (rv := .bitop .and ⟨64, false⟩ (.copy (.«at» 10 16 u64)) (.const 9223372036854775807))
    (v := .int (s.bytes.cap : Nat)) I2 rfl
    (by rw [← hL2, List.getElem?_set_ne (by decide), ← hL1, List.getElem?_set_ne (by decide)]; exact lx 11 (by omega))
    rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L2.set 11 m2.next) (b' := 3) (i' := 5) v10 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m2.blocks pb := e _ (by omega) (by omega)
      have ow : m'.Own pb := Mem.Own.of_block_eq epb (ownI I2 pb plt h0.own).1
      have rd : m'.read (.ptr pb (off + 8 + 16) 0) u64 = some (.int ((s.bytes.cap : Int) + (heapFlag : Nat))) := by
        rw [read_of_block_eq epb, show off + 8 + 16 = off + 24 by omega, rdI I2 _ _ _ plt]; exact r24
      rw [rvalue_bitop' (int_of_operand (op_at ev ow rd)) (int_const _), mask_eval c1])
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL3 : L2.set 11 m2.next = L3 at R3 v11 I3
  -- `live 12`, `capacity - size`.
  obtain ⟨m4, R4, v12, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k) (fn := appendFn) (b := 3) (i := 6) (x := 12)
    (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 11)) (.copy (.«at» 10 8 u64)))
    (v := .int ((s.bytes.cap - t.length : Nat) : Int)) I3 rfl
    (by rw [← hL3, List.getElem?_set_ne (by decide), ← hL2, List.getElem?_set_ne (by decide), ← hL1,
      List.getElem?_set_ne (by decide)]; exact lx 12 (by omega)) rfl rfl
    (fun m' e => by
      have ev11 := vmv (L' := L3.set 12 m3.next) (b' := 3) (i' := 7) v11 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have ev10 := vmv (L' := L3.set 12 m3.next) (b' := 3) (i' := 7) v10
        (by rw [List.getElem?_set_ne (by decide), ← hL3, List.getElem?_set_ne (by decide)])
        (by rw [e _ (by omega) (by omega), e3 _ (by omega) (by omega)])
      have epb : m'.blocks pb = m3.blocks pb := e _ (by omega) (by omega)
      have ow : m'.Own pb := Mem.Own.of_block_eq epb (ownI I3 pb plt h0.own).1
      have rd : m'.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
        rw [read_of_block_eq epb, show off + 8 + 8 = off + 16 by omega, rdI I3 _ _ _ plt]; exact r16
      exact rvalue_binop' ev11.int (int_of_operand (op_at ev10 ow rd)) (sub_eval (by omega) tcap))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL4 : L3.set 12 m3.next = L4 at R4 v12 I4
  -- `live 13`, `count <= capacity - size`.
  have v54 : Val m4 (F appendFn L4 3 8) 5 B5 u64 (.int (TbcDs.Str.textOf t x).length) :=
    vmv v5 (by rw [← hL4, List.getElem?_set_ne (by decide), ← hL3, List.getElem?_set_ne (by decide), ← hL2,
      List.getElem?_set_ne (by decide), ← hL1, List.getElem?_set_ne (by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega),
        e1 _ (by omega) (by omega)])
  obtain ⟨m5, R5, v13, I5, n5, e5⟩ := live_assign (P := P) (o := o) (k := k) (fn := appendFn) (b := 3) (i := 8) (x := 13)
    (ty := .int ⟨1, false⟩) (rv := .binop .le ⟨64, false⟩ (.copy (.var 5)) (.copy (.var 12)))
    (v := .int (if (TbcDs.Str.textOf t x).length ≤ s.bytes.cap - t.length then 1 else 0)) I4 rfl
    (by rw [← hL4, List.getElem?_set_ne (by decide), ← hL3, List.getElem?_set_ne (by decide), ← hL2,
      List.getElem?_set_ne (by decide), ← hL1, List.getElem?_set_ne (by decide)]; exact lx 13 (by omega)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L4.set 13 m4.next) (b' := 3) (i' := 9) v54 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L4.set 13 m4.next) (b' := 3) (i' := 9) v12 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (le_eval hmax (by omega)))
    (by split <;> rfl)
  generalize hL5 : L4.set 13 m4.next = L5 at R5 v13 I5
  have gg : ∀ y, y < 9 ∨ 13 < y → L5[y]? = L[y]? := fun y hy => by
    rw [← hL5, List.getElem?_set_ne (by omega), ← hL4, List.getElem?_set_ne (by omega), ← hL3, List.getElem?_set_ne (by omega),
      ← hL2, List.getElem?_set_ne (by omega), ← hL1, List.getElem?_set_ne (by omega)]
  have eb : ∀ c, c < m.next → c ≠ m0.next + 9 → c ≠ m0.next + 10 → c ≠ m0.next + 11 → c ≠ m0.next + 12 →
      c ≠ m0.next + 13 → m5.blocks c = m.blocks c := fun c lt a b d f g => by
    rw [e5 _ g (by omega), e4 _ f (by omega), e3 _ d (by omega), e2 _ b (by omega), e1 _ a (by omega)]
  have mv5 : ∀ {y c ty v} {i' : Nat}, Val m (F appendFn L 3 0) y c ty v → y < 9 ∨ 13 < y → c < m.next →
      c ≠ m0.next + 9 → c ≠ m0.next + 10 → c ≠ m0.next + 11 → c ≠ m0.next + 12 → c ≠ m0.next + 13 →
      Val m5 (F appendFn L5 i' 0) y c ty v := fun h hy lt a b d f g => vmv h (gg _ hy) (eb _ lt a b d f g)
  have R5' : Reach P o (St m k (F appendFn L 3 0)) (St m5 k (F appendFn L5 3 10)) := R1.trans R2 |>.trans R3 |>.trans R4
    |>.trans R5
  have hn5 : m.next ≤ m5.next := by have := I5.next; omega
  have eV5 : m5.blocks V = m.blocks V := eb _ hi.1 (by omega) (by omega) (by omega) (by omega) (by omega)
  by_cases room : (TbcDs.Str.textOf t x).length ≤ s.bytes.cap - t.length
  rotate_left
  · have st : P.step o (St m5 k (F appendFn L5 3 10)) = St m5 k (F appendFn L5 5 0) := by
      rw [step_branch' rfl v13.int]; simp [room] <;> rfl
    exact (R5'.step st).fin (ap_grow found_gr found_re spec_gr spec_re fresh0 h0 hx ta (fun b o tg e ne => (tlo b o tg e ne).1)
      (by omega) I5 (mv5 v0 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (mv5 v4 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (mv5 v5 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (ownV.of_block_eq eV5) (by rw [read_of_block_eq eV5]; exact rpV) (by rw [read_of_block_eq eV5]; exact rnV)
      lo ⟨by omega, by omega, by omega⟩ (by rw [gg 32 (by omega)]; exact lx 32 (by omega)))
  have st6 : P.step o (St m5 k (F appendFn L5 3 10)) = St m5 k (F appendFn L5 6 0) := by
    rw [step_branch' rfl v13.int]; simp [room] <;> rfl
  -- Block 6. The `String`'s 8 bytes of size, the text's bytes and the NUL it writes.
  generalize hcs : TbcDs.Str.textOf t x = cs at hne ta tlo room v5 rnV hmax heq mv5
  obtain ⟨s', happ, rep', hh', hc'⟩ := append_room h0.rep hx (by rw [hcs]; omega)
  rw [hcs] at rep'
  let rsA : List (Value × Nat) :=
    [(.ptr pb (off + 16) 0, 8), (.ptr hb (0 + t.length) 0, cs.length), (.ptr hb (0 + t.length + cs.length) 0, 1)]
  have v105 : Val m5 (F appendFn L5 6 0) 10 m1.next .ptr (.ptr pb (off + 8) 0) :=
    vmv v10 (by rw [← hL5, List.getElem?_set_ne (by decide), ← hL4, List.getElem?_set_ne (by decide), ← hL3,
      List.getElem?_set_ne (by decide)]) (by rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega),
        e3 _ (by omega) (by omega)])
  -- `live 14`, `heap.data + heap.size`.
  obtain ⟨m6, R6, v14, I6, n6, e6⟩ := live_assign (P := P) (o := o) (k := k) (fn := appendFn) (b := 6) (i := 0) (x := 14)
    (ty := .ptr) (rv := .offset (.copy (.«at» 10 0 .ptr)) (.copy (.«at» 10 8 u64)) 1) (v := .ptr hb (0 + t.length) 0) I5 rfl
    (by rw [gg 14 (by omega)]; exact lx 14 (by omega)) rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L5.set 14 m5.next) (b' := 6) (i' := 1) v105 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m5.blocks pb := e _ (by omega) (by omega)
      have ehb : m'.blocks hb = m5.blocks hb := e _ (by omega) (by omega)
      have ow : m'.Own pb := Mem.Own.of_block_eq epb (ownI I5 pb plt h0.own).1
      have oh := ownI I5 hb hblt ht.own
      have rd0 : m'.read (.ptr pb (off + 8 + 0) 0) .ptr = some (.ptr hb 0 0) := by
        rw [read_of_block_eq epb, show off + 8 + 0 = off + 8 by omega, rdI I5 _ _ _ plt]; exact r8
      have rd8 : m'.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
        rw [read_of_block_eq epb, show off + 8 + 8 = off + 16 by omega, rdI I5 _ _ _ plt]; exact r16
      exact rvalue_offset' (op_at ev ow rd0) (int_of_operand (op_at ev ow rd8))
        (offset_in t.length (by rw [ehb]; exact oh.1.1) (by rw [ehb, oh.2, ht.size]; omega))) rfl
  generalize hL6 : L5.set 14 m5.next = L6 at R6 v14 I6
  -- `live 15`, `text.data()`.
  have v46 : Val m6 (F appendFn L6 6 2) 4 B4 .ptr (.ptr V 0 0) :=
    vmv (mv5 (i' := 6) v4 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (by rw [← hL6, List.getElem?_set_ne (by decide)]) (e6 _ (by omega) (by omega))
  have eV6 : m6.blocks V = m.blocks V := by rw [e6 _ (by omega) (by omega), eV5]
  obtain ⟨m7, k7, R7, v15, I7, KO7, lt7⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := appendFn) (callee := dataFn_5)
    (b := 6) (i := 2) (x := 15) (ty := .ptr) (U := p) I6 rfl
    (by rw [← hL6, List.getElem?_set_ne (by decide), gg 15 (by omega)]; exact lx 15 (by omega)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L6.set 15 m6.next) (b' := 6) (i' := 3) v46 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_vd (spec_vd (.ptr V 0 0) p cs.length)
    (fun m' I' e => by
      have eV : m'.blocks V = m.blocks V := by rw [e _ (by omega) (by omega), eV6]
      exact ⟨I'.fresh, rfl, (ownV.of_block_eq eV).root.canRead 0, by rw [read_of_block_eq eV]; exact rpV,
        by rw [Value.shift, read_of_block_eq eV]; exact rnV⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, ld⟩ => exact ⟨by rw [e], ld⟩)
    ta.1
  generalize hL7 : L6.set 15 m6.next = L7 at R7 v15 I7
  have hn6 := I6.next
  have hn7 : m6.next < m7.next := lt7
  -- `memmove(data + size, text.data(), count)`.
  have ta7 : TextAny m7 p cs := ta.keepsB fun b o tg e ne => keepsB_inv I7 (tlo b o tg e ne).1
  obtain ⟨sb, so, stg, rfl, cr, fit, rd⟩ := ta7.2.2.resolve_left hne
  obtain ⟨slt, -, thb⟩ := tlo sb so stg rfl hne
  have ohb7 := ownI I7 hb hblt ht.own
  have v147 : Val m7 (F appendFn L7 6 4) 14 m5.next .ptr (.ptr hb (0 + t.length) 0) :=
    vmvO (L' := L7) (b' := 6) (i' := 4) v14 (by rw [← hL7, List.getElem?_set_ne (by decide)]) KO7 (by omega) (by omega)
  have v57 : Val m7 (F appendFn L7 6 4) 5 B5 u64 (.int cs.length) :=
    vmvO (L' := L7) (b' := 6) (i' := 4) (vmv (L' := L6) (b' := 6) (i' := 2)
      (mv5 (i' := 6) v5 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (by rw [← hL6, List.getElem?_set_ne (by decide)]) (e6 _ (by omega) (by omega)))
      (by rw [← hL7, List.getElem?_set_ne (by decide)]) KO7 (by omega) (by omega)
  have v107 : Val m7 (F appendFn L7 6 4) 10 m1.next .ptr (.ptr pb (off + 8) 0) :=
    vmvO (L' := L7) (b' := 6) (i' := 4) (vmv (L' := L6) (b' := 6) (i' := 2) v105
      (by rw [← hL6, List.getElem?_set_ne (by decide)]) (e6 _ (by omega) (by omega)))
      (by rw [← hL7, List.getElem?_set_ne (by decide)]) KO7 (by omega) (by omega)
  have own8 : Owns m0 pb off hb := r8
  obtain ⟨mY, hrun, cp, outd, othr, -, same, -, can, root, ownk, nx⟩ := memmove_ok (o := o) (k := k7) (n := cs.length)
    (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ohb7.1.root (0 + t.length)) cr
    (fun e => (thb hb own8 e.symm).symm) (by rw [ohb7.2, ht.size]; omega) fit
  have hs8 : (F appendFn L7 6 4).stmt? = some (.call none "memmove" [.copy (.var 14), .copy (.var 15), .copy (.var 5)]) :=
    rfl
  have st8 : P.step o (St m7 k7 (F appendFn L7 6 4)) =
      { mem := mY, made := k7, stack := [F appendFn L7 6 4], status := .ret (some (.ptr hb (0 + t.length) 0)) } :=
    step_extern (dest := none) hs8 nf_mm rfl
      (operands_cons v147.operand (operands_cons v15.operand (operands_cons v57.operand operands_nil))) hrun
  have st9 : P.step o { mem := mY, made := k7, stack := [F appendFn L7 6 4], status := .ret (some (.ptr hb (0 + t.length) 0)) } =
      St mY k7 (F appendFn L7 6 5) := step_resume hs8
  have kp : Keeps m7.next m7 mY (.ptr hb (0 + t.length) 0) cs.length := by
    refine ⟨fun b' o' t' ty _ out => ?_, fun b' o' t' _ ap c' => can b' o' t' (ap _ _ _ rfl) c',
      fun b' k' _ r => root b' k' r, fun b' _ ow => ownk b' ow, fun b' _ d' => by rw [(same b').1]; exact d',
      fun b' _ => (same b').2.2⟩
    by_cases e : b' = hb
    · subst e
      rcases out _ _ _ rfl with h | h | h
      · exact absurd rfl h
      · exact outd o' ty t' (Or.inl h)
      · exact outd o' ty t' (Or.inr (by omega))
    · exact othr b' o' t' ty e
  have freshY : mY.Fresh := I7.fresh.extern hrun
  have hI7 := I7.next
  have I8 : Inv rsA (fun _ => False) m0 mY L7 :=
    (I7.weaken (by simp) (by simp)).call' (KeepsOut.of_keeps (kp.mono hI7) ⟨cs.length, by simp [rsA], Nat.le_refl _⟩)
      (fun b' _ d => by rw [(same b').1]; exact d) (fun b' le => freshY b' (by rw [nx]; exact le)) freshY
      (by rw [nx]; exact Nat.le_refl _)
  have outsA : ∀ {b o : Nat} {ty : MemTy} (w : Nat), ty.width = w → (b ≠ pb ∨ o + w ≤ off + 16 ∨ off + 16 + 8 ≤ o) →
      (b ≠ hb ∨ o + w ≤ 0 + t.length ∨ 0 + t.length + cs.length ≤ o) →
      (b ≠ hb ∨ o + w ≤ 0 + t.length + cs.length ∨ 0 + t.length + cs.length + 1 ≤ o) →
      ∀ r ∈ rsA, Outside r.1 r.2 b o ty := fun w hw a1 a2 a3 =>
    outs_cons (outside_ptr w hw a1) (outs_cons (outside_ptr w hw a2) (outs_cons (outside_ptr w hw a3) outs_nil))
  -- `heap.size += count`.
  have v10Y : Val mY (F appendFn L7 6 5) 10 m1.next .ptr (.ptr pb (off + 8) 0) :=
    (v107.of_keeps kp (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v5Y : Val mY (F appendFn L7 6 5) 5 B5 u64 (.int cs.length) :=
    (v57.of_keeps kp (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have opbY := ownI I8 pb plt h0.own
  have rd16Y : mY.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
    rw [kp.read pb _ 0 _ (by omega) (outside_ptr 8 rfl (Or.inl hbne.symm)), show off + 8 + 8 = off + 16 by omega,
      rdI I7 _ _ _ plt]; exact r16
  obtain ⟨m9, st10, hst10, rd10, own10, oth10⟩ := assign_at (P := P) (o := o) (k := k7) (fn := appendFn) (L := L7) (b := 6)
    (i := 5) (r := 10) (off := 8) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.«at» 10 8 u64)) (.copy (.var 5)))
    (v := .int ((t.length + cs.length : Nat) : Int)) rfl v10Y opbY.1 (by rw [opbY.2]; show off + 8 + 8 + 8 ≤ _; omega)
    (rvalue_binop' (int_of_operand (op_at v10Y opbY.1 rd16Y)) v5Y.int (add_eval (by omega) hmax (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have I9 : Inv rsA (fun _ => False) m0 m9 L7 :=
    I8.store (p := .ptr pb (off + 16) 0) (n := 8) hst10 (by simp [rsA]) (inside_ptr 8 rfl rfl (by omega) (by omega))
      ⟨_, _, _, rfl⟩
  have hn9 : m9.next = mY.next := store_next hst10
  -- `live 16`, `heap.data + heap.size`.
  have v109 : Val m9 (F appendFn L7 6 6) 10 m1.next .ptr (.ptr pb (off + 8) 0) := vmv v10Y rfl (oth10 _ (by omega))
  obtain ⟨m10, R10, v16, I10, n10, e10⟩ := live_assign (P := P) (o := o) (k := k7) (fn := appendFn) (b := 6) (i := 6)
    (x := 16) (ty := .ptr) (rv := .offset (.copy (.«at» 10 0 .ptr)) (.copy (.«at» 10 8 u64)) 1)
    (v := .ptr hb (0 + (t.length + cs.length)) 0) I9 rfl
    (by rw [← hL7, List.getElem?_set_ne (by decide), ← hL6, List.getElem?_set_ne (by decide), gg 16 (by omega)]
        exact lx 16 (by omega)) rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L7.set 16 m9.next) (b' := 6) (i' := 7) v109 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m9.blocks pb := e _ (by omega) (by omega)
      have ehb : m'.blocks hb = m9.blocks hb := e _ (by omega) (by omega)
      have opb := ownI I9 pb plt h0.own
      have oh := ownI I9 hb hblt ht.own
      have ow : m'.Own pb := Mem.Own.of_block_eq epb opb.1
      have rd0 : m'.read (.ptr pb (off + 8 + 0) 0) .ptr = some (.ptr hb 0 0) := by
        rw [read_of_block_eq epb, show off + 8 + 0 = off + 8 by omega, I9.keeps.read pb _ 0 _ plt id
          (outsA 8 (by simp [MemTy.width]) (Or.inr (Or.inl (by omega))) (Or.inl (by omega)) (Or.inl (by omega)))]
        exact r8
      have rd8 : m'.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int (t.length + cs.length : Nat)) := by
        rw [read_of_block_eq epb]; exact rd10
      exact rvalue_offset' (op_at ev ow rd0) (int_of_operand (op_at ev ow rd8))
        (offset_in (t.length + cs.length) (by rw [ehb]; exact oh.1.1) (by rw [ehb, oh.2, ht.size]; omega))) rfl
  generalize hL10 : L7.set 16 m9.next = L10 at R10 v16 I10
  -- `heap.data[heap.size] = '\0'`.
  have ohb10 := ownI I10 hb hblt ht.own
  obtain ⟨m11, st11, hst11, rd11, own11, oth11⟩ := assign_at (P := P) (o := o) (k := k7) (fn := appendFn) (L := L10)
    (b := 6) (i := 8) (r := 16) (off := 0) (ty := i8) (rv := .use (.const 0)) (v := .int 0) rfl v16 ohb10.1
    (by rw [ohb10.2, ht.size]; show 0 + (t.length + cs.length) + 0 + 1 ≤ _; omega) rvalue_const rfl
  have I11 : Inv rsA (fun _ => False) m0 m11 L10 :=
    I10.store (p := .ptr hb (0 + t.length + cs.length) 0) (n := 1) hst11 (by simp [rsA])
      (inside_ptr 1 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  have st12 : P.step o (St m11 k7 (F appendFn L10 6 9)) =
      { mem := m11.release (F appendFn L10 6 9), made := k7, stack := [], status := .ret none } := step_ret_none' rfl
  have R : Reach P o (St m k (F appendFn L 3 0)) _ :=
    R5'.step st6 |>.trans R6 |>.trans R7 |>.step st8 |>.step st9 |>.step st10 |>.trans R10 |>.step st11 |>.step st12
  obtain ⟨KF, freshF, deadF, nextF⟩ := I11.release (fr := F appendFn L10 6 9) rfl
  have lowF : ∀ b, b < m0.next → (m11.release (F appendFn L10 6 9)).blocks b = m11.blocks b := fun b lt =>
    release_low (fr := F appendFn L10 6 9) I11.above lt
  -- What the later steps keep of the moved bytes.
  have hn10 := I10.next
  have T10 : KeepsOut m0.next m9 (m11.release (F appendFn L10 6 9))
      [(.ptr hb (0 + t.length + cs.length) 0, 1)] (fun _ => False) :=
    ((KeepsOut.of_eq fun b lt => e10 b (by omega) (by omega)).trans
      (KeepsOut.of_keeps (Keeps.of_store (p := .ptr hb (0 + t.length + cs.length) 0) (n := 1) hst11
        (inside_ptr 1 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩) ⟨1, by simp, Nat.le_refl _⟩)).trans
      (KeepsOut.of_eq lowF)
  have T9 : KeepsOut m0.next mY (m11.release (F appendFn L10 6 9))
      [(.ptr pb (off + 16) 0, 8), (.ptr hb (0 + t.length + cs.length) 0, 1)] (fun _ => False) :=
    (KeepsOut.of_keeps (Keeps.of_store (p := .ptr pb (off + 16) 0) (n := 8) hst10
      (inside_ptr 8 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩) ⟨8, by simp, Nat.le_refl _⟩).trans
      (T10.weaken (by simp) (fun _ h => h))
  have rdA : ∀ b o ty, b < m0.next → (∀ r ∈ rsA, Outside r.1 r.2 b o ty) →
      (m11.release (F appendFn L10 6 9)).read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty :=
    fun b o ty lt out => KF.read b o 0 ty lt id out
  obtain ⟨q, rq, aq⟩ := h0.memory
  have memF : (m11.release (F appendFn L10 6 9)).read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr :=
    rdA pb _ _ plt (outsA 8 (by simp [MemTy.width]) (Or.inr (Or.inl (by omega))) (Or.inl (by omega)) (Or.inl (by omega)))
  have r8F : (m11.release (F appendFn L10 6 9)).read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) := by
    rw [rdA pb _ _ plt (outsA 8 (by simp [MemTy.width]) (Or.inr (Or.inl (by omega))) (Or.inl (by omega))
      (Or.inl (by omega)))]; exact r8
  have ownsF : ∀ hb', Owns m0 pb off hb' → Owns (m11.release (F appendFn L10 6 9)) pb off hb' := fun hb' ow => by
    unfold Owns at ow ⊢
    rw [rdA pb _ _ plt (outsA 8 (by simp [MemTy.width]) (Or.inr (Or.inl (by omega))) (Or.inl (by omega))
      (Or.inl (by omega)))]; exact ow
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', happ, ?_, memF, ?_, Or.inl ⟨by omega, ownsF, deadF⟩⟩,
    fun _ _ _ e => by cases e⟩
  · rw [hcs]
    refine ⟨rep', fun c hc => (List.mem_append.1 hc).elim (h0.bytes c) (ta.2.1 c), KF.owned pb plt id h0.own,
      by rw [(KF.root pb _ plt id h0.own.root).2.1]; exact fits0, ⟨q, by rw [memF]; exact rq, aq⟩,
      Or.inr ⟨by rw [hh']; exact hs, by rw [hc']; exact c1, by rw [hc']; exact c2, hb, hbne, r8F, ?_,
        by rw [hc', rdA pb _ _ plt (outsA 8 rfl (Or.inr (Or.inr (by omega))) (Or.inl (by omega)) (Or.inl (by omega)))]
           exact r24,
        ⟨KF.owned hb hblt id ht.own, by rw [KF.kind hb hblt]; exact ht.heap,
          by rw [(KF.root hb _ hblt id ht.own.root).2.1, hc']; exact ht.size, ⟨fun i hi => ?_, ?_⟩⟩⟩⟩
    · rw [show off + 16 = off + 8 + 8 by omega, T10.read pb _ 0 _ plt id
        (outs_cons (outside_ptr 8 rfl (Or.inl hbne.symm)) outs_nil), rd10]
      simp
    · simp only [List.length_append] at hi
      by_cases lt : i < t.length
      · rw [List.getElem_append_left lt, rdA hb (0 + i) i8 hblt (outsA 1 rfl (Or.inl hbne) (Or.inr (Or.inl (by omega)))
          (Or.inr (Or.inl (by omega))))]
        exact ht.text.1 i lt
      · rw [List.getElem_append_right (by omega), show 0 + i = 0 + t.length + (i - t.length) by omega,
          T9.read hb (0 + t.length + (i - t.length)) 0 i8 hblt id (outs_cons (outside_ptr 1 rfl (Or.inl hbne))
            (outs_cons (outside_ptr 1 rfl (Or.inr (Or.inl (by omega)))) outs_nil)),
          cp (i - t.length) i8 0 (by simp [MemTy.width]; omega), Mem.read_tag _ _ _ 0 stg]
        exact rd (i - t.length) (by omega)
    · rw [List.length_append, show 0 + (t.length + cs.length) = 0 + (t.length + cs.length) + 0 by omega,
        read_of_block_eq (lowF hb hblt)]
      exact rd11
  · refine ⟨KF.weaken' (fun r hr => ?_) (fun _ h => h.elim), fun hb' ow => Or.inl (ownsF hb' ow),
      fun b le alv => (by rw [deadF b le] at alv; cases alv), freshF, nextF⟩
    simp only [rsA, List.mem_cons, List.not_mem_nil, or_false] at hr
    rcases hr with rfl | rfl | rfl
    · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
    · exact Or.inr fun qb _ _ e => by cases e; exact own8
    · exact Or.inr fun qb _ _ e => by cases e; exact own8


/-! ## Inline: `count <= 23 - size`, then `copyShort` past the size and `setInlineSize` -/

set_option maxHeartbeats 32000000 in
/-- Blocks 4 and 7 of `append`: inline, with room, the text copied past the size by `copyShort`, then
`setInlineSize(size + count)`; without, block 5. -/
theorem ap_inline {P : Program}
    (found_gr : P.find grownCapacityFn_2.name = some grownCapacityFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (found_tag : P.find tagFn.name = some tagFn) (found_vm : P.find viewMutFn_3.name = some viewMutFn_3)
    (found_sub : P.find subspanFn.name = some subspanFn) (found_sv : P.find spanFn_2.name = some spanFn_2)
    (found_cs : P.find copyShortFn.name = some copyShortFn) (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_gr : ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    (spec_tag : ∀ pb off s t, Triple P tagFn (StrPre pb off s t []) (TagPost pb off s t))
    (spec_vm : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sub : ∀ r t b o tg i, Triple P subspanFn (Sub24Pre r t b o tg i) (SubPost r b o tg 24 i))
    (spec_sv : ∀ r v p n, Triple P spanFn_2 (SpanViewPre r v p n) (SpanCtorPost r p n))
    (spec_cs : ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {x : TbcDs.Text} {p : Value} {m0 m : Mem} {L : List Nat}
    {o : Oracle} {k : Nat} {vs0 : List Value} {V B4 B5 : Nat}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (ti : TextIn m0 pb off s t p x) (hs : s.heap = false)
    (hne : TbcDs.Str.textOf t x ≠ [])
    (I : Inv [] (fun _ => False) m0 m L)
    (v0 : Val m (F appendFn L 4 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v4 : Val m (F appendFn L 4 0) 4 B4 .ptr (.ptr V 0 0))
    (v5 : Val m (F appendFn L 4 0) 5 B5 u64 (.int (TbcDs.Str.textOf t x).length))
    (ownV : m.Own V) (rpV : m.read (.ptr V (0 + 0) 0) .ptr = some p)
    (rnV : m.read (.ptr V (0 + 8) 0) u64 = some (.int (TbcDs.Str.textOf t x).length))
    (lo : m0.next + 33 ≤ V ∧ m0.next + 33 ≤ B4 ∧ m0.next + 33 ≤ B5) (hi : V < m.next ∧ B4 < m.next ∧ B5 < m.next)
    (lx : ∀ y, 17 ≤ y → y ≤ 32 → L[y]? = some (m0.next + y))
    (gd : ∃ g, m.globals dataGlobal.name = some g) (gs : ∃ g, m.globals sizeGlobal.name = some g) :
    Fin P o (St m k (F appendFn L 4 0))
      (fun r m' => AppendPost pb off s t x m0 vs0 r m' ∧ (s.append maximum x ≠ .trap → Granted o r)) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have sz := h0.rep.1
  have hx := ti.valid
  have heq := textLength_eq hx
  obtain ⟨ta, tlo⟩ := TextIn.any h0 fresh0 ti
  have cap23 : s.bytes.cap = 23 := h0.rep.2.2.1 hs
  obtain ⟨-, tx, tg⟩ := h0.repr.resolve_right fun h => by rw [h.1] at hs; cases hs
  have tle : t.length ≤ 23 := by have := h0.rep.2.1; omega
  have fits0 := h0.fits
  have hm : m0.next + 33 ≤ m.next := by omega
  have ownP : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m0 m' L' →
      m'.Own pb ∧ (m'.blocks pb).size = (m0.blocks pb).size :=
    fun I' => ⟨I'.keeps.owned pb plt id h0.own, (I'.keeps.root pb _ plt id h0.own.root).2.1⟩
  have hmax : (TbcDs.Str.textOf t x).length < 2 ^ 64 := u64_lt rnV
  -- `live 17`, the size's slot.
  obtain ⟨m1, st1, sl17, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) (fn := appendFn) (b := 4) (i := 0)
    (ty := u64) I rfl (lx 17 (by omega) (by omega)) rfl
  generalize hL1 : L.set 17 m.next = L1 at st1 sl17 I1
  have g1 : ∀ y, y ≠ 17 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F appendFn L1 4 1) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  -- `live 18`, `tag()`.
  obtain ⟨m2, k2, R2, v18, I2, KO2, lt2⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := appendFn) (callee := tagFn) (b := 4)
    (i := 1) (x := 18) (ty := u64) (U := .int (tagOf s)) I1 rfl (by rw [g1 18 (by decide)]; exact lx 18 (by omega) (by omega))
    rfl rfl
    (fun m' e => operands_cons (vmv (L' := L1.set 18 m1.next) (b' := 4) (i' := 2) v01 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_tag (spec_tag pb off s t)
    (fun m' I' _ => ⟨I'.fresh, rfl, strKeeps h0 fresh0 I'.keeps.all⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, R⟩ => exact ⟨by rw [e], R.2⟩)
    (by simp [tagOf, hs, MemTy.admits, IntTy.holds]; omega)
  generalize hL2 : L1.set 18 m1.next = L2 at R2 v18 I2
  have g2 : ∀ y, y ≠ 18 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have tl : tagOf s = 23 - t.length := by simp [tagOf, hs, sz]
  have hn1 := I1.next
  -- `live 19`, `23 - tag`.
  obtain ⟨m3, R3, v19, I3, n3, e3⟩ := live_assign (P := P) (o := o) (k := k2) (fn := appendFn) (b := 4) (i := 3) (x := 19)
    (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.const 23) (.copy (.var 18))) (v := .int (t.length : Nat)) I2 rfl
    (by rw [g2 19 (by decide), g1 19 (by decide)]; exact lx 19 (by omega) (by omega)) rfl rfl
    (fun m' e => rvalue_binop' (int_const 23)
      (vmv (L' := L2.set 19 m2.next) (b' := 4) (i' := 4) v18 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (by
        have := sub_eval (a := 23) (b := tagOf s) (by decide) (by omega)
        rw [show 23 - tagOf s = t.length by omega] at this; exact this))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL3 : L2.set 19 m2.next = L3 at R3 v19 I3
  have g3 : ∀ y, y ≠ 19 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  -- `size = 23 - tag`.
  have sl173 : Slot m3 (F appendFn L3 4 5) 17 m.next u64 :=
    smv (smvO (L' := L2) (b' := 4) (i' := 3) sl17 (g2 17 (by decide)) KO2 (by omega) (by omega))
      (g3 17 (by decide)) (e3 _ (by omega) (by omega))
  obtain ⟨m4, hw4, v17, o4, nn4, f4, a4⟩ := sl173.store (v := .int (t.length : Nat))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have st4 : P.step o (St m3 k2 (F appendFn L3 4 5)) = St m4 k2 (F appendFn L3 4 6) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v19.operand) hw4)
  have hn3 := I3.next
  have I4 : Inv [] (fun _ => False) m0 m4 L3 := I3.local_ (fun b lt => o4 b (by omega)) (f4 I3.fresh) a4 (by omega)
  -- `live 20`, `23 - size`; `live 21`, `count <= 23 - size`.
  obtain ⟨m5, R5, v20, I5, n5, e5⟩ := live_assign (P := P) (o := o) (k := k2) (fn := appendFn) (b := 4) (i := 6) (x := 20)
    (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.const 23) (.copy (.var 17))) (v := .int ((23 - t.length : Nat) : Int)) I4 rfl
    (by rw [g3 20 (by decide), g2 20 (by decide), g1 20 (by decide)]; exact lx 20 (by omega) (by omega)) rfl rfl
    (fun m' e => rvalue_binop' (int_const 23)
      (vmv (L' := L3.set 20 m4.next) (b' := 4) (i' := 7) v17 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (sub_eval (a := 23) (by decide) tle))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL5 : L3.set 20 m4.next = L5 at R5 v20 I5
  have g5 : ∀ y, y ≠ 20 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have mv : ∀ {y c ty v}, Val m (F appendFn L 4 0) y c ty v → y ≠ 17 ∧ y ≠ 18 ∧ y ≠ 19 ∧ y ≠ 20 → c < m.next → c ≠ m0.next + 17 →
      c ≠ m0.next + 18 → c ≠ m0.next + 19 → c ≠ m0.next + 20 → Val m5 (F appendFn L5 4 8) y c ty v := by
    intro y c ty v hv hy lt n17 n18 n19 n20
    obtain ⟨y17, y18, y19, y20⟩ := hy
    have c1 : c ≠ m.next := by omega
    have c2 : c < m1.next := by omega
    have c3 : c ≠ m2.next := Nat.ne_of_lt (Nat.lt_trans c2 lt2)
    have c4 : c ≠ m3.next := by omega
    have c5 : c ≠ m4.next := by omega
    exact vmv (vmv (L' := L3) (b' := 4) (i' := 6)
        (vmv (L' := L3) (b' := 4) (i' := 5) (vmvO (L' := L2) (b' := 4) (i' := 3)
          (vmv (L' := L1) (b' := 4) (i' := 1) hv (g1 _ y17) (e1 _ n17 c1))
          (g2 _ y18) KO2 c2 n18) (g3 _ y19) (e3 _ n19 c3)) rfl (o4 _ c1))
        (g5 _ y20) (e5 _ n20 c5)
  have v55 := mv v5 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega)
  obtain ⟨m6, R6, v21, I6, n6, e6⟩ := live_assign (P := P) (o := o) (k := k2) (fn := appendFn) (b := 4) (i := 8) (x := 21)
    (ty := .int ⟨1, false⟩) (rv := .binop .le ⟨64, false⟩ (.copy (.var 5)) (.copy (.var 20)))
    (v := .int (if (TbcDs.Str.textOf t x).length ≤ 23 - t.length then 1 else 0)) I5 rfl
    (by rw [g5 21 (by decide), g3 21 (by decide), g2 21 (by decide), g1 21 (by decide)]; exact lx 21 (by omega) (by omega))
    rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L5.set 21 m5.next) (b' := 4) (i' := 9) v55 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L5.set 21 m5.next) (b' := 4) (i' := 9) v20 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (le_eval hmax (by omega)))
    (by split <;> rfl)
  generalize hL6 : L5.set 21 m5.next = L6 at R6 v21 I6
  have gg : ∀ y, y < 17 ∨ 21 < y → L6[y]? = L[y]? := fun y hy => by
    rw [← hL6, List.getElem?_set_ne (by omega), g5 y (by omega), g3 y (by omega), g2 y (by omega), g1 y (by omega)]
  have mv6 : ∀ {y c ty v} {b' : Nat}, Val m (F appendFn L 4 0) y c ty v → y ≠ 17 ∧ y ≠ 18 ∧ y ≠ 19 ∧ y ≠ 20 ∧ y ≠ 21 →
      c < m.next → c ≠ m0.next + 17 →
      c ≠ m0.next + 18 → c ≠ m0.next + 19 → c ≠ m0.next + 20 → c ≠ m0.next + 21 → Val m6 (F appendFn L6 b' 0) y c ty v := by
    intro y c ty v b' hv hy lt n17 n18 n19 n20 n21
    have hn5 := I5.next
    exact vmv (mv hv ⟨hy.1, hy.2.1, hy.2.2.1, hy.2.2.2.1⟩ lt n17 n18 n19 n20)
      (by rw [← hL6, List.getElem?_set_ne (Ne.symm hy.2.2.2.2)]) (e6 _ n21 (by omega))
  have R6' : Reach P o (St m k (F appendFn L 4 0)) (St m6 k2 (F appendFn L6 4 10)) :=
    (Reach.one st1).trans R2 |>.trans R3 |>.step st4 |>.trans R5 |>.trans R6
  have hn4 := I4.next
  have hn5 := I5.next
  have KV : KeepsB m m6 V :=
    (KeepsB.blk (e1 V (by omega) (by omega))).trans (KeepsB.keepsO KO2 (by omega) (by omega)) |>.trans
      (KeepsB.blk (e3 V (by omega) (by omega))) |>.trans (KeepsB.blk (o4 V (by omega))) |>.trans
      (KeepsB.blk (e5 V (by omega) (by omega))) |>.trans (KeepsB.blk (e6 V (by omega) (by omega)))
  by_cases room : (TbcDs.Str.textOf t x).length ≤ 23 - t.length
  rotate_left
  · have st : P.step o (St m6 k2 (F appendFn L6 4 10)) = St m6 k2 (F appendFn L6 5 0) := by
      rw [step_branch' rfl v21.int]; simp [room] <;> rfl
    exact (R6'.step st).fin (ap_grow found_gr found_re spec_gr spec_re fresh0 h0 hx ta (fun b o tg e ne => (tlo b o tg e ne).1)
      (by omega) I6 (mv6 v0 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (mv6 v4 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (mv6 v5 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega))
      (KV.own ownV).1 (by rw [KV.read]; exact rpV) (by rw [KV.read]; exact rnV)
      lo ⟨by omega, by omega, by omega⟩ (by rw [gg 32 (by omega)]; exact lx 32 (by omega) (by omega)))
  have st7 : P.step o (St m6 k2 (F appendFn L6 4 10)) = St m6 k2 (F appendFn L6 7 0) := by
    rw [step_branch' rfl v21.int]; simp [room] <;> rfl
  -- Block 7.
  have R7 : Reach P o (St m k (F appendFn L 4 0)) (St m6 k2 (F appendFn L6 7 0)) := R6'.step st7
  have gl6 : m6.globals = m.globals := Flow.Reach.globals R7
  obtain ⟨s', happ, rep', hh', hc'⟩ := append_room h0.rep hx (by omega)
  have hn6 : m6.next = m5.next + 1 := n6
  have v07 : Val m6 (F appendFn L6 7 0) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    mv6 v0 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have v47 : Val m6 (F appendFn L6 7 0) 4 B4 .ptr (.ptr V 0 0) :=
    mv6 v4 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have v57 : Val m6 (F appendFn L6 7 0) 5 B5 u64 (.int (TbcDs.Str.textOf t x).length) :=
    mv6 v5 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  generalize hcs : TbcDs.Str.textOf t x = cs at hne ta tlo room v5 rnV hmax heq v57 rep'
  have v177 : Val m6 (F appendFn L6 7 0) 17 m.next u64 (.int t.length) :=
    vmv (vmv (L' := L5) (b' := 7) (i' := 0) v17 (g5 17 (by decide)) (e5 _ (by omega) (by omega)))
      (by rw [← hL6, List.getElem?_set_ne (by decide)]) (e6 _ (by omega) (by omega))
  have lenL : 32 < L6.length := Nat.lt_of_not_le fun hh => by
    have := gg 32 (by omega); rw [List.getElem?_eq_none hh, lx 32 (by omega) (by omega)] at this; cases this
  -- `live 22`, the `span<char>`; `live 23`, `&22`.
  obtain ⟨m8, st8, own8, size8, I8, n8, e8⟩ := live_obj (P := P) (o := o) (k := k2) (fn := appendFn) (b := 7) (i := 0)
    I6 rfl (by rw [gg 22 (by omega)]; exact lx 22 (by omega) (by omega)) rfl
  generalize hL8 : L6.set 22 m6.next = L8 at st8 I8
  have l22 : L8[22]? = some m6.next := by rw [← hL8]; exact List.getElem?_set_self (by omega)
  obtain ⟨m9, R9, v23, I9, n9, e9⟩ := live_assign (P := P) (o := o) (k := k2) (fn := appendFn) (b := 7) (i := 1)
    (x := 23) (ty := .ptr) (rv := .use (.addr 22)) (v := .ptr m6.next 0 0) I8 rfl
    (by rw [← hL8, List.getElem?_set_ne (by decide), gg 23 (by omega)]; exact lx 23 (by omega) (by omega)) rfl rfl
    (fun m' _ => by
      have : (L8.set 23 m8.next)[22]? = some m6.next := by rw [List.getElem?_set_ne (by decide), l22]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL9 : L8.set 23 m8.next = L9 at R9 v23 I9
  -- `live 24`, the `span<char, 24>`; `live 25`, `&24`.
  obtain ⟨m10, st10, own10, size10, I10, n10, e10⟩ := live_obj (P := P) (o := o) (k := k2) (fn := appendFn) (b := 7)
    (i := 3) I9 rfl (by rw [← hL9, List.getElem?_set_ne (by decide), ← hL8, List.getElem?_set_ne (by decide),
      gg 24 (by omega)]; exact lx 24 (by omega) (by omega)) rfl
  generalize hL10 : L9.set 24 m9.next = L10 at st10 I10
  have l24 : L10[24]? = some m9.next := by
    rw [← hL10]; exact List.getElem?_set_self (by rw [← hL9, ← hL8]; simp; omega)
  obtain ⟨m11, R11, v25, I11, n11, e11⟩ := live_assign (P := P) (o := o) (k := k2) (fn := appendFn) (b := 7) (i := 4)
    (x := 25) (ty := .ptr) (rv := .use (.addr 24)) (v := .ptr m9.next 0 0) I10 rfl
    (by rw [← hL10, List.getElem?_set_ne (by decide), ← hL9, List.getElem?_set_ne (by decide), ← hL8,
      List.getElem?_set_ne (by decide), gg 25 (by omega)]; exact lx 25 (by omega) (by omega)) rfl rfl
    (fun m' _ => by
      have : (L10.set 25 m10.next)[24]? = some m9.next := by rw [List.getElem?_set_ne (by decide), l24]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL11 : L10.set 25 m10.next = L11 at R11 v25 I11
  have g11 : ∀ y, y < 22 ∨ 25 < y → L11[y]? = L6[y]? := fun y hy => by
    rw [← hL11, List.getElem?_set_ne (by omega), ← hL10, List.getElem?_set_ne (by omega), ← hL9,
      List.getElem?_set_ne (by omega), ← hL8, List.getElem?_set_ne (by omega)]
  have hn8 : m8.next = m6.next + 1 := n8
  have hn9 : m9.next = m8.next + 1 := n9
  have hn10 : m10.next = m9.next + 1 := n10
  have hn11 : m11.next = m10.next + 1 := n11
  have eA : ∀ c, c < m6.next → c ≠ m0.next + 22 → c ≠ m0.next + 23 → c ≠ m0.next + 24 → c ≠ m0.next + 25 →
      m11.blocks c = m6.blocks c := fun c lt a b d f => by
    rw [e11 c f (by omega), e10 c d (by omega), e9 c b (by omega), e8 c a (by omega)]
  have ownP11 := ownP I11
  -- `live 26`, `&this->bytes`.
  have v011 : Val m11 (F appendFn L11 7 6) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v07 (g11 0 (by omega)) (eA _ (by omega) (by omega) (by omega) (by omega) (by omega))
  obtain ⟨m12, R12, v26, I12, n12, e12⟩ := live_assign (P := P) (o := o) (k := k2) (fn := appendFn) (b := 7) (i := 6)
    (x := 26) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I11 rfl
    (by rw [g11 26 (by omega), gg 26 (by omega)]; exact lx 26 (by omega) (by omega)) rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L11.set 26 m11.next) (b' := 7) (i' := 7) v011 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m11.blocks pb := e _ (by omega) (by omega)
      exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact ownP11.1.1)
        (by rw [epb, ownP11.2]; omega))) rfl
  generalize hL12 : L11.set 26 m11.next = L12 at R12 v26 I12
  have hn12 : m12.next = m11.next + 1 := n12
  have ownP12 := ownP I12
  -- `viewMut()` of the inline bytes into 24.
  have own24 : m12.Own m9.next := own10.of_block_eq (by rw [e12 _ (by omega) (by omega), e11 _ (by omega) (by omega)])
  have size24 : (m12.blocks m9.next).size = 8 := by
    rw [e12 _ (by omega) (by omega), e11 _ (by omega) (by omega)]; exact size10
  have v2512 : Val m12 (F appendFn L12 7 8) 25 m10.next .ptr (.ptr m9.next 0 0) :=
    vmv v25 (by rw [← hL12, List.getElem?_set_ne (by decide)]) (e12 _ (by omega) (by omega))
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := o) (s := St m12 k2 (F appendFn L12 7 8))
    (spec_vm (.ptr m9.next 0 0) (.ptr pb (off + 8) 0)) rfl rfl rfl
    (operands_cons v2512.operand (operands_cons v26.operand operands_nil)) found_vm
    ⟨I12.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own24.root 0, fun _ _ _ e => by cases e; rw [size24]; decide,
      ⟨pb, off + 8, 0, rfl, ownP12.1.1, by rw [ownP12.2]; omega⟩⟩
  cases r13 with
  | trap => exact hp13.elim
  | unwind _ => exact hp13.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨rp13, W13⟩ := hp13
  replace W13 : Writes m12 m13 (.ptr m9.next 0 0) 8 := W13
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  have I13 : Inv [] (fun _ => False) m0 m13 L12 := inv_local' I12 W13 (by omega)
  have hn13 := W13.next
  -- `subspan(size)` of it into 22.
  have mvW13 : ∀ {y c ty v}, Val m12 (F appendFn L12 7 8) y c ty v → c < m12.next → c ≠ m9.next →
      Val m13 (F appendFn L12 7 9) y c ty v :=
    fun h lt ne => (h.of_keeps W13.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have own22 : m12.Own m6.next := own8.of_block_eq (by
    rw [e12 _ (by omega) (by omega), e11 _ (by omega) (by omega), e10 _ (by omega) (by omega),
      e9 _ (by omega) (by omega)])
  have size22 : (m12.blocks m6.next).size = 16 := by
    rw [e12 _ (by omega) (by omega), e11 _ (by omega) (by omega), e10 _ (by omega) (by omega),
      e9 _ (by omega) (by omega)]; exact size8
  have own2213 : m13.Own m6.next := W13.keeps.own _ (by omega) own22
  have size2213 : (m13.blocks m6.next).size = 16 := by rw [(W13.keeps.root _ _ (by omega) own22.root).2.1, size22]
  have v2313 : Val m13 (F appendFn L12 7 9) 23 m8.next .ptr (.ptr m6.next 0 0) :=
    mvW13 (vmv v23 (by rw [← hL12, List.getElem?_set_ne (by decide), ← hL11, List.getElem?_set_ne (by decide), ← hL10,
      List.getElem?_set_ne (by decide)]) (by rw [e12 _ (by omega) (by omega), e11 _ (by omega) (by omega),
        e10 _ (by omega) (by omega)])) (by omega) (by omega)
  have v2513 : Val m13 (F appendFn L12 7 9) 25 m10.next .ptr (.ptr m9.next 0 0) := mvW13 v2512 (by omega) (by omega)
  have v1713 : Val m13 (F appendFn L12 7 9) 17 m.next u64 (.int t.length) :=
    mvW13 (vmv v177 (by rw [← hL12, List.getElem?_set_ne (by decide), g11 17 (by omega)])
      (by rw [e12 _ (by omega) (by omega), eA _ (by omega) (by omega) (by omega) (by omega) (by omega)])) (by omega)
      (by omega)
  have ownP13 := ownP I13
  obtain ⟨n14, r14, m14, hp14, ha14⟩ := call_rule (o := o) (s := St m13 k13 (F appendFn L12 7 9))
    (spec_sub (.ptr m6.next 0 0) (.ptr m9.next 0 0) pb (off + 8) 0 t.length) rfl rfl rfl
    (operands_cons v2313.operand (operands_cons v2513.operand (operands_cons v1713.operand
      (operands_cons (operand_const _) operands_nil)))) found_sub
    ⟨I13.fresh, rfl, by omega, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own2213.root 0,
      fun _ _ _ e => by cases e; rw [size2213]; decide, (W13.keeps.own _ (by omega) own24).root.canRead 0, rp13,
      ownP13.1.1, by rw [ownP13.2]; omega, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      fun _ _ _ e => by cases e; omega⟩
  cases r14 with
  | trap => exact absurd hp14.1 (by omega)
  | unwind _ => exact hp14.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp14.elim
  | none =>
  obtain ⟨-, rp14, rn14, W14⟩ := hp14
  replace W14 : Writes m13 m14 (.ptr m6.next 0 0) 16 := W14
  obtain ⟨k14, hs14⟩ := ha14.ret_ex
  have I14 : Inv [] (fun _ => False) m0 m14 L12 := inv_local' I13 W14 (by omega)
  have hn14 := W14.next
  have own2214 : m14.Own m6.next := W14.keeps.own _ (by omega) own2213
  have v2314 : Val m14 (F appendFn L12 7 10) 23 m8.next .ptr (.ptr m6.next 0 0) :=
    (v2313.of_keeps W14.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  -- `live 27`, the target's data; `live 28`, its size.
  obtain ⟨m15, R15, v27, I15, n15, e15⟩ := live_assign (P := P) (o := o) (k := k14) (fn := appendFn) (b := 7) (i := 10)
    (x := 27) (ty := .ptr) (rv := .use (.copy (.«at» 23 0 .ptr))) (v := .ptr pb (off + 8 + t.length) 0) I14 rfl
    (by rw [← hL12, List.getElem?_set_ne (by decide), g11 27 (by omega), gg 27 (by omega)]; exact lx 27 (by omega) (by omega))
    rfl rfl
    (fun m' e => rvalue_use (op_at (vmv (L' := L12.set 27 m14.next) (b' := 7) (i' := 11) v2314
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
      (own2214.of_block_eq (e _ (by omega) (by omega))) (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp14)))
    rfl
  generalize hL15 : L12.set 27 m14.next = L15 at R15 v27 I15
  obtain ⟨m16, R16, v28, I16, n16, e16⟩ := live_assign (P := P) (o := o) (k := k14) (fn := appendFn) (b := 7) (i := 12)
    (x := 28) (ty := u64) (rv := .use (.copy (.«at» 23 8 u64))) (v := .int ((24 - t.length : Nat) : Int)) I15 rfl
    (by rw [← hL15, List.getElem?_set_ne (by decide), ← hL12, List.getElem?_set_ne (by decide), g11 28 (by omega),
      gg 28 (by omega)]; exact lx 28 (by omega) (by omega))
    rfl rfl
    (fun m' e => rvalue_use (op_at (vmv (L' := L15.set 28 m15.next) (b' := 7) (i' := 13) v2314
      (by rw [List.getElem?_set_ne (by decide), ← hL15, List.getElem?_set_ne (by decide)])
      (by rw [e _ (by omega) (by omega), e15 _ (by omega) (by omega)]))
      (own2214.of_block_eq (by rw [e _ (by omega) (by omega), e15 _ (by omega) (by omega)]))
      (by rw [read_of_block_eq (e _ (by omega) (by omega)), read_of_block_eq (e15 _ (by omega) (by omega)),
        Int.ofNat_sub (show t.length ≤ 24 by omega)]; exact rn14)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL16 : L15.set 28 m15.next = L16 at R16 v28 I16
  have g16 : ∀ y, y < 22 ∨ 28 < y → L16[y]? = L6[y]? := fun y hy => by
    rw [← hL16, List.getElem?_set_ne (by omega), ← hL15, List.getElem?_set_ne (by omega), ← hL12,
      List.getElem?_set_ne (by omega), g11 y (by omega)]
  have hn15 : m15.next = m14.next + 1 := n15
  have hn16 : m16.next = m15.next + 1 := n16
  -- `live 29`, the `span<const char>`; `live 30`, `&29`.
  obtain ⟨m17, st17, own17, size17, I17, n17, e17⟩ := live_obj (P := P) (o := o) (k := k14) (fn := appendFn) (b := 7)
    (i := 14) I16 rfl (by rw [g16 29 (by omega), gg 29 (by omega)]; exact lx 29 (by omega) (by omega)) rfl
  generalize hL17 : L16.set 29 m16.next = L17 at st17 I17
  have l29 : L17[29]? = some m16.next := by
    rw [← hL17]; exact List.getElem?_set_self (by rw [← hL16, ← hL15, ← hL12, ← hL11, ← hL10, ← hL9, ← hL8]; simp; omega)
  obtain ⟨m18, R18, v30, I18, n18, e18⟩ := live_assign (P := P) (o := o) (k := k14) (fn := appendFn) (b := 7) (i := 15)
    (x := 30) (ty := .ptr) (rv := .use (.addr 29)) (v := .ptr m16.next 0 0) I17 rfl
    (by rw [← hL17, List.getElem?_set_ne (by decide), g16 30 (by omega), gg 30 (by omega)]; exact lx 30 (by omega) (by omega))
    rfl rfl
    (fun m' _ => by
      have : (L17.set 30 m17.next)[29]? = some m16.next := by rw [List.getElem?_set_ne (by decide), l29]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL18 : L17.set 30 m17.next = L18 at R18 v30 I18
  have hn17 : m17.next = m16.next + 1 := n17
  have hn18 : m18.next = m17.next + 1 := n18
  have g18 : ∀ y, y < 22 ∨ 30 < y → L18[y]? = L6[y]? := fun y hy => by
    rw [← hL18, List.getElem?_set_ne (by omega), ← hL17, List.getElem?_set_ne (by omega), g16 y (by omega)]
  -- What the steps from `m6` keep of the blocks below it.
  have KC : ∀ c, c < m6.next → c ≠ m0.next + 22 → c ≠ m0.next + 23 → c ≠ m0.next + 24 → c ≠ m0.next + 25 →
      c ≠ m0.next + 26 → c ≠ m0.next + 27 → c ≠ m0.next + 28 → c ≠ m0.next + 29 → c ≠ m0.next + 30 → KeepsB m6 m18 c :=
    fun c lt h22 h23 h24 h25 h26 h27 h28 h29 h30 =>
      KeepsB.blk (e8 c h22 (by omega)) |>.trans (KeepsB.blk (e9 c h23 (by omega)))
        |>.trans (KeepsB.blk (e10 c h24 (by omega))) |>.trans (KeepsB.blk (e11 c h25 (by omega)))
        |>.trans (KeepsB.blk (e12 c h26 (by omega)))
        |>.trans (KeepsB.keeps W13.keeps (by omega) fun _ _ _ e => by cases e; omega)
        |>.trans (KeepsB.keeps W14.keeps (by omega) fun _ _ _ e => by cases e; omega)
        |>.trans (KeepsB.blk (e15 c h27 (by omega))) |>.trans (KeepsB.blk (e16 c h28 (by omega)))
        |>.trans (KeepsB.blk (e17 c h29 (by omega))) |>.trans (KeepsB.blk (e18 c h30 (by omega)))
  have KV18 := KC V (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    (by omega)
  have KV18' := KV.trans KV18
  have v418 : Val m18 (F appendFn L18 7 17) 4 B4 .ptr (.ptr V 0 0) :=
    (KC B4 (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
      (by omega)).val v47 (g18 4 (by omega))
  have R18' : Reach P o (St m k (F appendFn L 4 0)) (St m18 k14 (F appendFn L18 7 17)) :=
    (R7.trans ⟨0, rfl⟩) |>.step st8 |>.trans R9 |>.step st10 |>.trans R11 |>.trans R12 |>.trans ⟨n13, hs13⟩
      |>.step (step_resume rfl) |>.trans ⟨n14, hs14⟩ |>.step (step_resume rfl) |>.trans R15 |>.trans R16 |>.step st17
      |>.trans R18
  have gl18 : m18.globals = m.globals := Flow.Reach.globals R18'
  have own2918 : m18.Own m16.next := own17.of_block_eq (e18 _ (by omega) (by omega))
  have size2918 : (m18.blocks m16.next).size = 16 := by rw [e18 _ (by omega) (by omega)]; exact size17
  -- `span<const char>(text)` into 29.
  obtain ⟨n19, r19, m19, hp19, ha19⟩ := call_rule (o := o) (s := St m18 k14 (F appendFn L18 7 17))
    (spec_sv (.ptr m16.next 0 0) (.ptr V 0 0) p cs.length) rfl rfl rfl
    (operands_cons v30.operand (operands_cons v418.operand operands_nil)) found_sv
    ⟨I18.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own2918.root 0,
      fun _ _ _ e => by cases e; rw [size2918]; decide, (KV18'.own ownV).1.root.canRead 0,
      by rw [KV18'.read]; exact rpV, by rw [Value.shift, KV18'.read]; exact rnV, ta.1,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      by obtain ⟨g, h⟩ := gd; exact ⟨g, by rw [gl18]; exact h⟩, by obtain ⟨g, h⟩ := gs; exact ⟨g, by rw [gl18]; exact h⟩⟩
  cases r19 with
  | trap => exact hp19.elim
  | unwind _ => exact hp19.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp19.elim
  | none =>
  obtain ⟨rp19, rn19, W19⟩ := hp19
  replace W19 : Writes m18 m19 (.ptr m16.next 0 0) 16 := W19
  obtain ⟨k19, hs19⟩ := ha19.ret_ex
  have I19 : Inv [] (fun _ => False) m0 m19 L18 := inv_local' I18 W19 (by omega)
  have hn19 := W19.next
  -- `copyShort(target, text)`.
  have mvW19 : ∀ {y c ty v}, Val m18 (F appendFn L18 7 17) y c ty v → c < m18.next → c ≠ m16.next →
      Val m19 (F appendFn L18 7 18) y c ty v :=
    fun h lt ne => (h.of_keeps W19.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v2718 : Val m18 (F appendFn L18 7 17) 27 m14.next .ptr (.ptr pb (off + 8 + t.length) 0) :=
    vmv v27 (by rw [← hL18, List.getElem?_set_ne (by decide), ← hL17, List.getElem?_set_ne (by decide), ← hL16,
      List.getElem?_set_ne (by decide)]) (by rw [e18 _ (by omega) (by omega), e17 _ (by omega) (by omega),
        e16 _ (by omega) (by omega)])
  have v2818 : Val m18 (F appendFn L18 7 17) 28 m15.next u64 (.int ((24 - t.length : Nat) : Int)) :=
    vmv v28 (by rw [← hL18, List.getElem?_set_ne (by decide), ← hL17, List.getElem?_set_ne (by decide)])
      (by rw [e18 _ (by omega) (by omega), e17 _ (by omega) (by omega)])
  have own2919 : m19.Own m16.next := W19.keeps.own _ (by omega) own2918
  have v3019 := mvW19 v30 (by omega) (by omega)
  have ownP19 := ownP I19
  have ta19 : TextAny m19 p cs := ta.keepsB fun b o tg e ne => keepsB_inv I19 (tlo b o tg e ne).1
  have src : cs.length = 0 ∨ ∃ sb so stg, p = .ptr sb so stg ∧ m19.CanRead p ∧ so + cs.length ≤ (m19.blocks sb).size ∧
      ∀ i < cs.length, m19.read (.ptr sb (so + i) stg) i8 = some (.int (chars cs i)) := by
    rcases ta19.2.2 with h | ⟨sb, so, stg, e, can, fit, rd⟩
    · left; rw [h]; rfl
    · exact Or.inr ⟨sb, so, stg, e, can, fit, fun i hi => by rw [chars_eq hi]; exact rd i hi⟩
  obtain ⟨n20, r20, m20, hp20, ha20⟩ := call_rule (o := o) (s := St m19 k19 (F appendFn L18 7 18))
    (spec_cs pb (off + 8 + t.length) (24 - t.length) p cs.length (chars cs)) rfl rfl rfl
    (operands_cons (mvW19 v2718 (by omega) (by omega)).operand (operands_cons (mvW19 v2818 (by omega) (by omega)).operand
      (operands_cons (op_at v3019 own2919 rp19) (operands_cons (op_at v3019 own2919 rn19) operands_nil)))) found_cs
    ⟨I19.fresh, rfl, by omega, by omega, by omega, ownP19.1, by rw [ownP19.2]; omega, ta.1, src⟩
  cases r20 with
  | trap => exact hp20.elim
  | unwind _ => exact hp20.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp20.elim
  | none =>
  obtain ⟨bytes20, W20⟩ := hp20
  replace W20 : Writes m19 m20 (.ptr pb (off + 8 + t.length) 0) cs.length := W20
  obtain ⟨k20, hs20⟩ := ha20.ret_ex
  let rsC : List (Value × Nat) := [(.ptr pb (off + 8 + t.length) 0, cs.length),
    (.ptr pb (off + 8 + (t.length + cs.length)) 0, 1), (.ptr pb (off + 31) 0, 1)]
  have hI19 := I19.next
  have I20 : Inv rsC (fun _ => False) m0 m20 L18 :=
    (I19.weaken (by simp) (by simp)).call' (KeepsOut.of_keeps (W20.keeps.mono hI19) ⟨cs.length, by simp [rsC], Nat.le_refl _⟩)
      W20.keeps.dead W20.dead W20.fresh W20.next
  have hn20 := W20.next
  -- `dead 24`, `dead 22`, `dead 29`.
  have d24 : L18[24]? = some m9.next := by
    rw [← hL18, List.getElem?_set_ne (by decide), ← hL17, List.getElem?_set_ne (by decide), ← hL16,
      List.getElem?_set_ne (by decide), ← hL15, List.getElem?_set_ne (by decide), ← hL12, List.getElem?_set_ne (by decide),
      ← hL11, List.getElem?_set_ne (by decide)]; exact l24
  have d22 : L18[22]? = some m6.next := by
    rw [← hL18, List.getElem?_set_ne (by decide), ← hL17, List.getElem?_set_ne (by decide), ← hL16,
      List.getElem?_set_ne (by decide), ← hL15, List.getElem?_set_ne (by decide), ← hL12, List.getElem?_set_ne (by decide),
      ← hL11, List.getElem?_set_ne (by decide), ← hL10, List.getElem?_set_ne (by decide), ← hL9,
      List.getElem?_set_ne (by decide)]; exact l22
  have d29 : L18[29]? = some m16.next := by rw [← hL18, List.getElem?_set_ne (by decide)]; exact l29
  obtain ⟨std1, Id1⟩ := step_dead (P := P) (o := o) (k := k20) (fn := appendFn) (b := 7) (i := 19) I20 rfl d24
  obtain ⟨std2, Id2⟩ := step_dead (P := P) (o := o) (k := k20) (fn := appendFn) (b := 7) (i := 20) Id1 rfl d22
  obtain ⟨std3, Id3⟩ := step_dead (P := P) (o := o) (k := k20) (fn := appendFn) (b := 7) (i := 21) Id2 rfl d29
  generalize hmD : ((m20.endBlock m9.next).endBlock m6.next).endBlock m16.next = mD at std3 Id3
  have eD : ∀ c, c ≠ m9.next → c ≠ m6.next → c ≠ m16.next → mD.blocks c = m20.blocks c := fun c h1 h2 h3 => by
    rw [← hmD, Mem.endBlock_other _ h3, Mem.endBlock_other _ h2, Mem.endBlock_other _ h1]
  have nD : mD.next = m20.next := by rw [← hmD]; rfl
  have KD : ∀ c, c < m18.next → c ≠ pb → c ≠ m16.next → c ≠ m9.next → c ≠ m6.next → KeepsB m18 mD c :=
    fun c lt h0 h1 h2 h3 => ((KeepsB.keeps W19.keeps lt fun _ _ _ e => by cases e; exact h1).trans
      (KeepsB.keeps W20.keeps (by omega) fun _ _ _ e => by cases e; exact h0)).trans (KeepsB.blk (eD c h2 h3 h1))
  -- `live 31`, `size + count`.
  have v17D : Val mD (F appendFn L18 7 22) 17 m.next u64 (.int t.length) :=
    (KD _ (by omega) (by omega) (by omega) (by omega) (by omega)).val (b := 7) (i := 17)
      ((KC _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
        (by omega)).val v177 (g18 17 (by omega))) rfl
  have v5D : Val mD (F appendFn L18 7 22) 5 B5 u64 (.int cs.length) :=
    (KD _ (by omega) (by omega) (by omega) (by omega) (by omega)).val (b := 7) (i := 17)
      ((KC _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
        (by omega)).val v57 (g18 5 (by omega))) rfl
  have v0D : Val mD (F appendFn L18 7 22) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    (KD _ (by omega) (by omega) (by omega) (by omega) (by omega)).val (b := 7) (i := 17)
      ((KC _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
        (by omega)).val v07 (g18 0 (by omega))) rfl
  have hD := Id3.next
  obtain ⟨m31, R31, v31, I31, n31, e31⟩ := live_assign (P := P) (o := o) (k := k20) (fn := appendFn) (b := 7) (i := 22)
    (x := 31) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 17)) (.copy (.var 5)))
    (v := .int ((t.length + cs.length : Nat) : Int)) Id3 rfl
    (by rw [g18 31 (by omega), gg 31 (by omega)]; exact lx 31 (by omega) (by omega)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L18.set 31 mD.next) (b' := 7) (i' := 23) v17D (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L18.set 31 mD.next) (b' := 7) (i' := 23) v5D (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (add_eval (by omega) (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL31 : L18.set 31 mD.next = L31 at R31 v31 I31
  -- `setInlineSize(size + count)`.
  have v0S : Val m31 (F appendFn L31 7 24) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0D (by rw [← hL31, List.getElem?_set_ne (by decide)]) (e31 _ (by omega) (by omega))
  have ownP31 := ownP I31
  obtain ⟨n32, r32, mS, hp32, ha32⟩ := call_rule (o := o) (s := St m31 k20 (F appendFn L31 7 24))
    (spec_si pb off (t.length + cs.length)) rfl rfl rfl (operands_cons v0S.operand (operands_cons v31.operand operands_nil))
    found_si ⟨I31.fresh, rfl, ownP31.1, by rw [ownP31.2]; exact fits0, by omega⟩
  cases r32 with
  | trap => exact absurd hp32.1 (by omega)
  | unwind _ => exact hp32.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp32.elim
  | none =>
  obtain ⟨-, rNul, rTag, ownS, KK, freshS, deadS, nextS⟩ := hp32
  replace KK : KeepsOut m31.next m31 mS [(.ptr pb (off + 8 + (t.length + cs.length)) 0, 1), (.ptr pb (off + 31) 0, 1)]
    (fun _ => False) := KK
  obtain ⟨k32, hs32⟩ := ha32.ret_ex
  have IS : Inv rsC (fun _ => False) m0 mS L31 :=
    I31.call (KK.weaken (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl
      · exact ⟨1, List.mem_cons_of_mem _ (List.mem_cons_self ..), Nat.le_refl _⟩
      · exact ⟨1, List.mem_cons_of_mem _ (List.mem_cons_of_mem _ (List.mem_cons_self ..)), Nat.le_refl _⟩)
      (fun _ h => h)) deadS freshS nextS
  have st33 : P.step o { mem := mS, made := k32, stack := [F appendFn L31 7 24], status := .ret none } =
      St mS k32 (F appendFn L31 7 25) := step_resume rfl
  have st34 : P.step o (St mS k32 (F appendFn L31 7 25)) =
      { mem := mS.release (F appendFn L31 7 25), made := k32, stack := [], status := .ret none } := step_ret_none' rfl
  have R : Reach P o (St m k (F appendFn L 4 0))
      { mem := mS.release (F appendFn L31 7 25), made := k32, stack := [], status := .ret none } :=
    R18'.trans ⟨n19, hs19⟩ |>.step (step_resume rfl) |>.trans ⟨n20, hs20⟩ |>.step (step_resume rfl) |>.step std1
      |>.step std2 |>.step std3 |>.trans R31 |>.trans ⟨n32, hs32⟩ |>.step st33 |>.step st34
  obtain ⟨KF, freshF, deadF, nextF⟩ := IS.release (fr := F appendFn L31 7 25) rfl
  have lowF : (mS.release (F appendFn L31 7 25)).blocks pb = mS.blocks pb :=
    release_low (fr := F appendFn L31 7 25) IS.above plt
  have hn31 := I31.next
  have rdS : ∀ j ty, (j + ty.width ≤ 8 + (t.length + cs.length)) →
      mS.read (.ptr pb (off + j) 0) ty = m20.read (.ptr pb (off + j) 0) ty := fun j ty hj => by
    rw [KK.read pb _ 0 ty (by omega) id (outs_cons (outside_ptr _ rfl (Or.inr (Or.inl (by omega))))
      (outs_cons (outside_ptr _ rfl (Or.inr (Or.inl (by omega)))) outs_nil)),
      read_of_block_eq (e31 _ (by omega) (by omega)), read_of_block_eq (eD _ (by omega) (by omega) (by omega))]
  have outC : ∀ j ty, j + ty.width ≤ 8 + t.length → ∀ r ∈ rsC, Outside r.1 r.2 pb (off + j) ty := fun j ty hj =>
    outs_cons (outside_ptr _ rfl (Or.inr (Or.inl (by omega)))) (outs_cons (outside_ptr _ rfl (Or.inr (Or.inl (by omega))))
      (outs_cons (outside_ptr _ rfl (Or.inr (Or.inl (by omega)))) outs_nil))
  obtain ⟨q, rq, aq⟩ := h0.memory
  have memF : (mS.release (F appendFn L31 7 25)).read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr := by
    have := KF.read pb (off + 0) 0 .ptr plt id (outC 0 .ptr (by simp [MemTy.width]))
    simpa using this
  have noOwn : ∀ hb, ¬Owns m0 pb off hb := fun hb ow => by
    have := (StrAt.owns h0 fresh0 ow).1; rw [hs] at this; cases this
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', happ, ?_, memF, ⟨?_, fun hb ow => absurd ow (noOwn hb),
    fun b le al => (by rw [deadF b le] at al; cases al), freshF, nextF⟩, Or.inl ⟨by omega, fun hb ow => absurd ow (noOwn hb),
    deadF⟩⟩, fun _ _ _ e => by cases e⟩
  · rw [hcs]
    refine ⟨rep', fun c hc => (List.mem_append.1 hc).elim (h0.bytes c) (ta.2.1 c), KF.owned pb plt id h0.own,
      by rw [(KF.root pb _ plt id h0.own.root).2.1]; exact fits0, ⟨q, by rw [memF]; exact rq, aq⟩,
      Or.inl ⟨by rw [hh']; exact hs, ⟨fun i hi => ?_, ?_⟩, ?_⟩⟩
    · simp only [List.length_append] at hi
      by_cases lt : i < t.length
      · rw [List.getElem_append_left lt, show off + 8 + i = off + (8 + i) by omega,
          KF.read pb _ 0 i8 plt id (outC (8 + i) i8 (by simp [MemTy.width]; omega)), ← show off + 8 + i = off + (8 + i) by omega]
        exact tx.1 i lt
      · rw [List.getElem_append_right (by omega), read_of_block_eq lowF, show off + 8 + i = off + (8 + i) by omega,
          rdS (8 + i) i8 (by simp [MemTy.width]; omega), show off + (8 + i) = off + 8 + t.length + (i - t.length) by omega,
          bytes20 (i - t.length) (by omega), chars_eq (by omega)]
    · rw [read_of_block_eq lowF, List.length_append]; exact rNul
    · rw [read_of_block_eq lowF, List.length_append]; exact rTag
  · exact KF.weaken' (fun r hr => by
      simp only [rsC, List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl | rfl <;>
        exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩) (fun _ h => h.elim)

/-! ## `append(text)` -/

set_option maxHeartbeats 16000000 in
/-- `append(text)`: `TbcDs`'s `append`, of a text outside the `String` or of its own bytes, in place or in grown
storage; under an oracle that `Grants`, it throws only where `append` traps. -/
theorem append_oracle (P : Program) (nf_mm : P.find "memmove" = none)
    (found_vs : P.find sizeFn_4.name = some sizeFn_4) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_gr : P.find grownCapacityFn_2.name = some grownCapacityFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (found_vd : P.find dataFn_5.name = some dataFn_5)
    (found_tag : P.find tagFn.name = some tagFn) (found_vm : P.find viewMutFn_3.name = some viewMutFn_3)
    (found_sub : P.find subspanFn.name = some subspanFn) (found_sv : P.find spanFn_2.name = some spanFn_2)
    (found_cs : P.find copyShortFn.name = some copyShortFn) (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t))
    (spec_gr : ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    (spec_vd : ∀ r p n, Triple P dataFn_5 (ViewPre r p n) (ViewDataPost p))
    (spec_tag : ∀ pb off s t, Triple P tagFn (StrPre pb off s t []) (TagPost pb off s t))
    (spec_vm : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sub : ∀ r t b o tg i, Triple P subspanFn (Sub24Pre r t b o tg i) (SubPost r b o tg 24 i))
    (spec_sv : ∀ r v p n, Triple P spanFn_2 (SpanViewPre r v p n) (SpanCtorPost r p n))
    (spec_cs : ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n)) :
    ∀ pb off s t p x, TripleO P appendFn (AppendPre pb off s t p x)
      (fun o m vs r m' => AppendPost pb off s t x m vs r m' ∧ (s.append maximum x ≠ .trap → Granted o r)) := by
  intro pb off s t p x orc m vs k ⟨⟨fresh, hvs, h⟩, nlt, ti, gd, gs⟩
  subst hvs
  have plt := h.lt fresh
  have hx := ti.valid
  have heq := textLength_eq hx
  obtain ⟨ta, tlo⟩ := TextIn.any h fresh ti
  have acc : appendFn.accepts [.ptr pb off 0, p, .int (TbcDs.Str.textLength x)] = true := by
    simp only [Func.accepts, appendFn, List.zip_cons_cons, List.zip_nil_right, List.all_cons, List.all_nil, ta.1]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals appendFn.locals [.ptr pb off 0, p, .int (TbcDs.Str.textLength x)]).1
  let L0 := (entry appendFn m).locals
  have nE : mE.next = m.next + 33 := by rw [enter_next]; rfl
  have gE : mE.globals = m.globals := TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  have v0 : Val mE (F appendFn L0 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE (F appendFn L0 0 0) 1 (m.next + 1) .ptr p := enter_param rfl rfl ta.1
  have v2 : Val mE (F appendFn L0 0 0) 2 (m.next + 2) u64 (.int (TbcDs.Str.textLength x)) := enter_param rfl rfl
    (holds64 nlt)
  have I0 : Inv [] (fun _ => False) m mE L0 := Inv.enter fresh
  have lE : ∀ y, y < 33 → L0[y]? = some (m.next + y) := fun y hy => by
    show (List.range' m.next 33)[y]? = some (m.next + y)
    rw [List.getElem?_range' hy]; simp
  have st0 : appendFn.call m [.ptr pb off 0, p, .int (TbcDs.Str.textLength x)] k = St mE k (F appendFn L0 0 0) :=
    enter_call k acc
  show Fin P orc (appendFn.call m [.ptr pb off 0, p, .int (TbcDs.Str.textLength x)] k)
    (fun r m' => AppendPost pb off s t x m [.ptr pb off 0, p, .int (TbcDs.Str.textLength x)] r m' ∧
      (s.append maximum x ≠ .trap → Granted orc r))
  rw [st0]
  -- `live 3`, the view; `live 4`, `&3`.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := appendFn) (b := 0) (i := 0)
    I0 rfl (lE 3 (by decide)) rfl
  generalize hL1 : L0.set 3 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 3 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l13 : L1[3]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self (by show 3 < (List.range' m.next 33).length; simp)
  obtain ⟨m2, R2, v4, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := appendFn) (b := 0) (i := 1)
    (x := 4) (ty := .ptr) (rv := .use (.addr 3)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 4 (by decide)]; exact lE 4 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 4 m1.next)[3]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l13]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 4 m1.next = L2 at R2 v4 I2
  have g2 : ∀ y, y ≠ 4 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m1.next = mE.next + 1 := n1
  have hn2 : m2.next = m1.next + 1 := n2
  -- `view.data_ = data`, `view.size_ = size`.
  obtain ⟨m3, st3, hs3, rd3, ow3, ot3⟩ := assign_at (P := P) (o := orc) (k := k) (fn := appendFn) (b := 0) (i := 3)
    (off := 0) (ty := .ptr) (v := p) rfl v4 (own1.of_block_eq (e2 _ (by omega) (by omega)))
    (by rw [e2 _ (by omega) (by omega), size1]; decide)
    (rvalue_use (vmv v1 (by rw [g2 1 (by decide), g1 1 (by decide)])
      (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) ta.1
  have n3 : m3.next = m2.next := store_next hs3
  have I3 : Inv [] (fun _ => False) m m3 L2 :=
    I2.local_ (fun c lt => ot3 c (by omega)) (I2.fresh.store hs3) (alive_store hs3) (by omega)
  have v4' : Val m3 (F appendFn L2 0 4) 4 m1.next .ptr (.ptr mE.next 0 0) := vmv v4 rfl (ot3 _ (by omega))
  obtain ⟨m4, st4, hs4, rd4, ow4, ot4⟩ := assign_at (P := P) (o := orc) (k := k) (fn := appendFn) (b := 0) (i := 4)
    (off := 8) (ty := u64) (v := .int (TbcDs.Str.textLength x)) rfl v4' ow3
    (by rw [store_size hs3, e2 _ (by omega) (by omega), size1]; decide)
    (rvalue_use (vmv v2 (by rw [g2 2 (by decide), g1 2 (by decide)])
      (by rw [ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) (holds64 nlt)
  have n4 : m4.next = m3.next := store_next hs4
  have I4 : Inv [] (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => ot4 c (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  have rp4 : m4.read (.ptr mE.next (0 + 0) 0) .ptr = some p := by
    rw [read_store_disjoint hs4 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; simp [MemTy.width])]; exact rd3
  have rn4 : m4.read (.ptr mE.next (0 + 8) 0) u64 = some (.int (TbcDs.Str.textLength x)) := rd4
  have v44 : Val m4 (F appendFn L2 0 5) 4 m1.next .ptr (.ptr mE.next 0 0) := vmv v4' rfl (ot4 _ (by omega))
  -- `live 5`, `text.size()`.
  obtain ⟨m5, k5, R5, v5, I5, K5, lt5⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k) (fn := appendFn)
    (callee := sizeFn_4) (b := 0) (i := 5) (x := 5) (ty := u64) (U := .int (TbcDs.Str.textLength x)) I4 rfl
    (by rw [g2 5 (by decide), g1 5 (by decide)]; exact lE 5 (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L2.set 5 m4.next) (b' := 0) (i' := 6) v44 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_vs (spec_vs (.ptr mE.next 0 0) p (TbcDs.Str.textLength x))
    (fun m' I' e => ⟨I'.fresh, rfl, (ow4.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp4,
      by rw [Value.shift, read_of_block_eq (e _ (by omega) (by omega))]; exact rn4⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 nlt)
  generalize hL5 : L2.set 5 m4.next = L5 at R5 v5 I5
  have g5 : ∀ y, y ≠ 5 → L5[y]? = L2[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn5 : m4.next < m5.next := lt5
  -- `live 6`, `0`; `live 7`, `count == 0`.
  obtain ⟨m6, R6, v6, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k5) (fn := appendFn) (b := 0) (i := 7)
    (x := 6) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I5 rfl
    (by rw [g5 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; exact lE 6 (by decide)) rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const 0) rfl) rfl
  generalize hL6 : L5.set 6 m5.next = L6 at R6 v6 I6
  obtain ⟨m7, R7, v7, I7, n7, e7⟩ := live_assign (P := P) (o := orc) (k := k5) (fn := appendFn) (b := 0) (i := 9)
    (x := 7) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 5)) (.copy (.var 6)))
    (v := .int (if TbcDs.Str.textLength x = 0 then 1 else 0)) I6 rfl
    (by rw [← hL6, List.getElem?_set_ne (by decide), g5 7 (by decide), g2 7 (by decide), g1 7 (by decide)]
        exact lE 7 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L6.set 7 m6.next) (b' := 0) (i' := 10) v5
        (by rw [List.getElem?_set_ne (by decide), ← hL6, List.getElem?_set_ne (by decide)])
        (by rw [e _ (by omega) (by omega), e6 _ (by omega) (by omega)])).int
      (vmv (L' := L6.set 7 m6.next) (b' := 0) (i' := 10) v6 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).int
      (by have := eq_eval (a := TbcDs.Str.textLength x) (b := 0) nlt (by decide); simpa using this))
    (by split <;> rfl)
  generalize hL7 : L6.set 7 m6.next = L7 at R7 v7 I7
  have hn6 : m6.next = m5.next + 1 := n6
  have hn7 : m7.next = m6.next + 1 := n7
  have R7' : Reach P orc (St mE k (F appendFn L0 0 0)) (St m7 k5 (F appendFn L7 0 11)) :=
    (Reach.one st1).trans R2 |>.step st3 |>.step st4 |>.trans R5 |>.trans R6 |>.trans R7
  have hn3 := I3.next
  have hn4 := I4.next
  have KZ : ∀ c, c < m4.next → c ≠ m.next + 5 → c ≠ m.next + 6 → c ≠ m.next + 7 → KeepsB m4 m7 c :=
    fun c lt h5 h6 h7 => KeepsB.keepsO K5 lt h5 |>.trans (KeepsB.blk (e6 c h6 (by omega)))
      |>.trans (KeepsB.blk (e7 c h7 (by omega)))
  have v04 : Val m4 (F appendFn L2 0 5) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g2 0 (by decide), g1 0 (by decide)])
      (by rw [ot4 _ (by omega), ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have L7L2 : ∀ y, y ≠ 5 → y ≠ 6 → y ≠ 7 → L7[y]? = L2[y]? := fun y a b c => by
    rw [← hL7, List.getElem?_set_ne (Ne.symm c), ← hL6, List.getElem?_set_ne (Ne.symm b), g5 y a]
  have KZ0 := KZ (m.next + 0) (by omega) (by omega) (by omega) (by omega)
  have KZV := KZ mE.next (by omega) (by omega) (by omega) (by omega)
  have KZ4 := KZ m1.next (by omega) (by omega) (by omega) (by omega)
  by_cases hz : TbcDs.Str.textLength x = 0
  · -- Block 1: nothing to append.
    have st8 : P.step orc (St m7 k5 (F appendFn L7 0 11)) = St m7 k5 (F appendFn L7 1 0) := by
      rw [step_branch' rfl v7.int]; simp [hz] <;> rfl
    have st9 : P.step orc (St m7 k5 (F appendFn L7 1 0)) =
        { mem := m7.release (F appendFn L7 1 0), made := k5, stack := [], status := .ret none } := step_ret_none' rfl
    obtain ⟨KF, freshF, deadF, nextF⟩ := I7.release (fr := F appendFn L7 1 0) rfl
    have cs0 : TbcDs.Str.textOf t x = [] := List.eq_nil_of_length_eq_zero (by omega)
    have happ : s.append maximum x = .ok s := by
      unfold TbcDs.Str.append; rw [TbcDs.Str.chars_ok h.rep hx, Res.ok_bind, if_pos cs0]; rfl
    have rdF : ∀ o' ty, (m7.release (F appendFn L7 1 0)).read (.ptr pb o' 0) ty = m.read (.ptr pb o' 0) ty :=
      fun o' ty => KF.read pb o' 0 ty plt id (by simp)
    have ownsF : ∀ hb, Owns m pb off hb → Owns (m7.release (F appendFn L7 1 0)) pb off hb := fun hb ow => by
      unfold Owns at ow ⊢; rw [rdF]; exact ow
    exact ((R7'.step st8).step st9).done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s, happ,
      by rw [cs0, List.append_nil]; exact strKeeps h fresh KF.all, rdF off .ptr,
      ⟨KF.weaken (by simp) (fun _ h => h.elim), fun hb ow => Or.inl (ownsF hb ow),
        fun b le al => (by rw [deadF b le] at al; cases al), freshF, nextF⟩,
      Or.inl ⟨by omega, ownsF, deadF⟩⟩, fun _ _ _ e => by cases e⟩
  · -- Block 2: `onHeap()`.
    have hne : TbcDs.Str.textOf t x ≠ [] := fun e => hz (by rw [heq, e]; rfl)
    have st8 : P.step orc (St m7 k5 (F appendFn L7 0 11)) = St m7 k5 (F appendFn L7 2 0) := by
      rw [step_branch' rfl v7.int]; simp [hz] <;> rfl
    have v07 : Val m7 (F appendFn L7 2 0) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      KZ0.val v04 (L7L2 0 (by decide) (by decide) (by decide))
    have l8 : L7[8]? = some (m.next + 8) := by
      rw [L7L2 8 (by decide) (by decide) (by decide), g2 8 (by decide), g1 8 (by decide)]; exact lE 8 (by decide)
    obtain ⟨m8, k8, R8, v8, I8, K8, lt8⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k5) (fn := appendFn) (callee := onHeapFn)
      (b := 2) (i := 0) (x := 8) (ty := bool) (U := .int (if s.heap then 1 else 0)) I7 rfl l8 rfl rfl
      (fun m' e => operands_cons (vmv (L' := L7.set 8 m7.next) (b' := 2) (i' := 1) v07 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil)
      found_oh (spec_oh pb off s t)
      (fun m' I' _ => ⟨I'.fresh, rfl, strKeeps h fresh I'.keeps.all⟩)
      (fun m' r m'' hh => by
        match r, hh with
        | .ret (some _), ⟨e, R⟩ => exact ⟨by rw [e], R.2⟩)
      (by split <;> rfl)
    generalize hL8 : L7.set 8 m7.next = L8 at R8 v8 I8
    have hn8 : m7.next < m8.next := lt8
    have K78 : ∀ c, c < m7.next → c ≠ m.next + 8 → KeepsB m7 m8 c := fun c lt h8 => KeepsB.keepsO K8 lt h8
    have L8L2 : ∀ y, y ≠ 5 → y ≠ 6 → y ≠ 7 → y ≠ 8 → L8[y]? = L2[y]? := fun y a b c d => by
      rw [← hL8, List.getElem?_set_ne (Ne.symm d), L7L2 y a b c]
    have lx : ∀ y, 9 ≤ y → y ≤ 32 → L8[y]? = some (m.next + y) := fun y a b => by
      rw [L8L2 y (by omega) (by omega) (by omega) (by omega), g2 y (by omega), g1 y (by omega)]; exact lE y (by omega)
    have KV8 := KZV.trans (K78 mE.next (by omega) (by omega))
    have vv0 : ∀ bb, Val m8 (F appendFn L8 bb 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := fun bb =>
      (KZ0.trans (K78 _ (by omega) (by omega))).val v04 (L8L2 0 (by decide) (by decide) (by decide) (by decide))
    have vv4 : ∀ bb, Val m8 (F appendFn L8 bb 0) 4 m1.next .ptr (.ptr mE.next 0 0) := fun bb =>
      (KZ4.trans (K78 _ (by omega) (by omega))).val v44 (L8L2 4 (by decide) (by decide) (by decide) (by decide))
    have vv5 : ∀ bb, Val m8 (F appendFn L8 bb 0) 5 m4.next u64 (.int (TbcDs.Str.textOf t x).length) := fun bb => by
      have := (((KeepsB.blk (e6 m4.next (by omega) (by omega))).trans (KeepsB.blk (e7 m4.next (by omega) (by omega)))).trans
        (K78 _ (by omega) (by omega))).val (L' := L8) (b' := bb) (i' := 0) v5
        (by rw [← hL8, List.getElem?_set_ne (by decide), ← hL7, List.getElem?_set_ne (by decide), ← hL6,
          List.getElem?_set_ne (by decide)])
      rwa [heq] at this
    have ownV8 : m8.Own mE.next := (KV8.own ow4).1
    have rpV8 : m8.read (.ptr mE.next (0 + 0) 0) .ptr = some p := by rw [KV8.read]; exact rp4
    have rnV8 : m8.read (.ptr mE.next (0 + 8) 0) u64 = some (.int (TbcDs.Str.textOf t x).length) := by
      rw [KV8.read, ← heq]; exact rn4
    have R8' : Reach P orc (St mE k (F appendFn L0 0 0)) (St m8 k8 (F appendFn L8 2 2)) := (R7'.step st8).trans R8
    have hI8 := I8.next
    cases hh : s.heap with
    | true =>
      have v8' : Val m8 (F appendFn L8 2 2) 8 m7.next bool (.int 1) := by rw [hh] at v8; exact v8
      have st9 : P.step orc (St m8 k8 (F appendFn L8 2 2)) = St m8 k8 (F appendFn L8 3 0) := step_branch' rfl v8'.int
      exact (R8'.step st9).fin (ap_heap found_gr found_re found_vd nf_mm spec_gr spec_re spec_vd fresh h ti hh hne I8
        (vv0 3) (vv4 3) (vv5 3) ownV8 rpV8 rnV8 ⟨by omega, by omega, by omega⟩ ⟨by omega, by omega, by omega⟩
        (fun y hy => lx y (by omega) (by omega)))
    | false =>
      have v8' : Val m8 (F appendFn L8 2 2) 8 m7.next bool (.int 0) := by rw [hh] at v8; exact v8
      have st9 : P.step orc (St m8 k8 (F appendFn L8 2 2)) = St m8 k8 (F appendFn L8 4 0) := step_branch' rfl v8'.int
      have gl8 : m8.globals = m.globals := (Flow.Reach.globals R8').trans gE
      exact (R8'.step st9).fin (ap_inline found_gr found_re found_tag found_vm found_sub found_sv found_cs found_si spec_gr
        spec_re spec_tag spec_vm spec_sub spec_sv spec_cs spec_si fresh h ti hh hne I8
        (vv0 4) (vv4 4) (vv5 4) ownV8 rpV8 rnV8 ⟨by omega, by omega, by omega⟩ ⟨by omega, by omega, by omega⟩
        (fun y a b => lx y (by omega) b) (by obtain ⟨g, e⟩ := gd; exact ⟨g, by rw [gl8]; exact e⟩)
        (by obtain ⟨g, e⟩ := gs; exact ⟨g, by rw [gl8]; exact e⟩))


-- ENTRY

/-! ## Over the lowered program -/

theorem afound :
    program.find "memmove" = none ∧ program.find sizeFn_4.name = some sizeFn_4 ∧
      program.find onHeapFn.name = some onHeapFn ∧ program.find grownCapacityFn_2.name = some grownCapacityFn_2 ∧
      program.find reallocateFn_2.name = some reallocateFn_2 ∧ program.find dataFn_5.name = some dataFn_5 ∧
      program.find tagFn.name = some tagFn ∧ program.find viewMutFn_3.name = some viewMutFn_3 ∧
      program.find subspanFn.name = some subspanFn ∧ program.find spanFn_2.name = some spanFn_2 ∧
      program.find copyShortFn.name = some copyShortFn ∧ program.find setInlineSizeFn.name = some setInlineSizeFn := by
  decide +kernel

/-- `append(text)` in `TbcHeap.Lowered.DsInt.program`. -/
theorem append_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) (p : Value) (x : TbcDs.Text) :
    TripleO program appendFn (AppendPre pb off s t p x)
      (fun o m vs r m' => AppendPost pb off s t x m vs r m' ∧ (s.append maximum x ≠ .trap → Granted o r)) :=
  have f := afound
  append_oracle program f.1 f.2.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1 f.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.1
    f.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2.2.2
    (viewSize_correct program) onHeap_program grown_program reallocate_program_oracle (viewData_correct program)
    tag_program (arrViewMut_correct program found_spanFn_4) sub24_program spanView_program copyShort_program
    setInline_program pb off s t p x

theorem append_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (p : Value) (x : TbcDs.Text) :
    Triple program appendFn (AppendPre pb off s t p x) (AppendPost pb off s t x) :=
  (append_program_oracle pb off s t p x).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `append(text)` returns where `TbcDs`'s `append` does not trap. -/
theorem append_grants (pb off : Nat) (s : TbcDs.Str) (t : List Char) (p : Value) (x : TbcDs.Text) {o : Oracle}
    (hg : Grants o) (ok : s.append maximum x ≠ .trap) {m : Mem} {vs : List Value} (k : Nat)
    (h : AppendPre pb off s t p x m vs) : ∃ n w, (program.run o n (appendFn.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := append_program_oracle pb off s t p x o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind y, _, _, gr => exact absurd rfl (gr ok hg y)

/-- `append(text)` never reaches undefined behavior, at any fuel. -/
theorem append_not_ub {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value} {x : TbcDs.Text} {m : Mem}
    {vs : List Value} (h : AppendPre pb off s t p x m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (appendFn.call m vs k)).status ≠ .ub :=
  (append_program pb off s t p x).no_ub orc k h

end Append

end TbcHeap.Lowered.StringAppendMore
