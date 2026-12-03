import TbcHeap.StringCopy
import TbcHeap.StringAccess
import TbcHeap.MapBits
import TbcDs.StringText

/-!
# `ds::String<SystemAllocator>(memory, text)`, as lowered

The triple of `String(tbc::mut_a<SystemAllocator>, std::string_view)` (`StringFn_2`) against `TbcDs`'s `ofText`
(`TbcDs/StringText.lean`), and of the libc++ leaves it calls that no other file proves:

- `std::ranges::data` and `std::ranges::size` of a `string_view` (`cpoFn`), `std::span<const char>(string_view&)`
  (`spanView_program`), which reads the two constant globals `std::ranges::data` and `std::ranges::size` by their
  addresses (`SpanViewPre` asks them loaded; a run keeps the globals, `bits_run_globals` of `TbcHeap/MapBits.lean`),
  and `std::span<char>(span<char, 24>&)` (`span24_program`);
- the constructor (`ctorText_oracle`, `ctorText_program`, `ctorText_grants`): a text of at most 23 bytes is copied
  inline by `copyShort` (`TbcHeap/StringCopy.lean`), then `setInlineSize` (`ct_inline`); a longer one goes to
  `reallocate(roundedCapacity(size), text)` of the empty `String` (`ct_heap`). `std::bad_array_new_length` past the
  maximum and `std::bad_alloc` on `malloc`'s null leave nothing allocated.
-/

namespace TbcHeap.Lowered.StringAppend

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
open TbcHeap.Lowered.StringAccess (PtrFieldPre)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval add_eval)
open TbcHeap.Flow (wrap64)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-- A run keeps the globals. -/
theorem Flow.Reach.globals {P : Program} {o : Oracle} {s s' : State} (h : TbcHeap.Flow.Reach P o s s') :
    s'.mem.globals = s.mem.globals := by
  obtain ⟨n, rfl⟩ := h; exact TbcHeap.Lowered.MapInt.bits_run_globals n s

/-! ## `std::ranges::data` and `std::ranges::size` of a `string_view` -/

/-- `std::ranges::__data::__fn::operator()` and `__size`: `g(view)`, of a result of `ty`. -/
def cpoFn (nm ds g : String) (ty : MemTy) : Func :=
  { name := nm, display := ds, locals := [.val .ptr, .val .ptr, .val ty], params := 2,
    blocks := [ { stmts := [.live 2, .call (some (.var 2)) g [(.copy (.var 1))]], term := .ret (some (.copy (.var 2))), unwind := none } ] }

/-- What `ranges::data(view)` and `ranges::size(view)` need: the function object, any pointer, and a view of `n`
bytes at `p`. -/
def CpoPre (q v p : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [q, v] ∧ MemTy.ptr.admits q = true ∧ m.CanRead v ∧ m.read v .ptr = some p ∧
    m.read (v.shift 8) u64 = some (.int n)

/-- It returns `U`, only loads, and changes no block but the view's. -/
def RetLoads (U v : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some w), m' => w = U ∧ Loads m m' ∧ ∀ b', b' < m.next → Apart v b' → m'.blocks b' = m.blocks b'
  | _, _ => False

theorem cpo_core (P : Program) (nm ds g : String) (ty : MemTy) (h : Func) (found : P.find g = some h) (U : Value)
    (adm : ty.admits U = true) (q v p : Value) (n : Nat) (spec : Triple P h (ViewPre v p n) (RetLoads U v)) :
    Triple P (cpoFn nm ds g ty) (CpoPre q v p n) (RetLoads U v) := by
  intro orc m vs k ⟨fresh, hvs, aq, can, rp, rn⟩
  subst hvs
  obtain ⟨vb, vo, vt, rfl⟩ := can.ptr
  have vlt : vb < m.next := fresh.lt_of_canRead can
  have acc : (cpoFn nm ds g ty).accepts [q, .ptr vb vo vt] = true := by simp [Func.accepts, cpoFn, aq]; rfl
  let mE := (m.allocLocals (cpoFn nm ds g ty).locals [q, .ptr vb vo vt]).1
  let fr := entry (cpoFn nm ds g ty) m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr vb vo vt) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, cpoFn]
  have st1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := ty) rfl h2 rfl
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» ty.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have s1 : Slot m1 fr1 2 mE.next ty := live_slot h2 rfl
  have v11 : Val m1 fr1 1 (m.next + 1) .ptr (.ptr vb vo vt) := v1.live (by decide) (by omega) (by omega)
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega), enter_low lt]
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := { mem := m1, made := k, stack := [fr1], status := .running })
    (dest := some (.var 2)) spec rfl rfl (by simp [fr1, fr, cpoFn])
    (TbcHeap.Flow.operands_cons v11.operand TbcHeap.Flow.operands_nil) found
    ⟨I1.fresh, rfl, canRead_of_block_eq (low1 vb vlt) can, by rw [read_of_block_eq (low1 vb vlt)]; exact rp,
      by rw [Mem.read_shift, read_of_block_eq (low1 vb vlt)]; exact rn⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | none => exact hp2.elim
  | some w =>
  obtain ⟨e2, ld2, ot2⟩ := hp2
  subst w
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.call (KeepsOut.of_loads ld2 (Nat.le_refl _)) ld2.gone ld2.fresh ld2.next
  have hn2 := ld2.next
  obtain ⟨m3, hw3, v23, o3, n3, f3, a3⟩ := (s1.of_keeps (ld2.keeps .null 0) (by simp [m1])).store adm
  have stepR : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some U) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } :=
    step_resume_some (g := g) (args := [.copy (.var 1)]) (by simp [fr1, fr, cpoFn]) hw3
  have I3 : Inv [] (fun _ => False) m m3 fr1.locals :=
    I2.local_ (fun b lt => o3 b (by simp [m1] at hn2; omega)) (f3 I2.fresh) a3 (by omega)
  have stepE : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some U) } :=
    step_ret' (by simp [fr1, fr, cpoFn]) v23.next.operand
  have hrun : P.run orc (1 + (n2 + 2)) ((cpoFn nm ds g ty).call m [q, .ptr vb vo vt] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some U) } := by
    rw [enter_call k acc, run_add, run_one, st1, run_add, hs2, run_two, stepR, stepE]
  refine ⟨_, .ret (some U), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := fr1.next) rfl
  refine ⟨rfl, Loads.of_all kF.all freshF nextF deadF, fun b' lt ap => ?_⟩
  rw [release_low (fr := fr1.next) I3.above lt, o3 b' (by omega), ot2 b' (by simp [m1]; omega) ap, low1 b' lt]

/-- A field of a view: `data()` and `size()` of a `string_view`, which change no block but the view's. -/
theorem viewField (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1) (j : Nat) (ty : MemTy)
    (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 j ty))), unwind := none }]) (v p : Value)
    (n : Nat) (U : Value) (hU : ∀ m : Mem, m.read v .ptr = some p → m.read (v.shift 8) u64 = some (.int n) →
      m.read (v.shift j) ty = some U) :
    Triple P f (ViewPre v p n) (RetLoads U v) := by
  intro orc m vs k ⟨fresh, hvs, can, rp, rn⟩
  subst hvs
  obtain ⟨jj, m', hrun, ld, -, ot⟩ := leaf_field_core P f hl hp j ty hb fresh can (hU m rp rn) orc k
  exact ⟨jj, .ret (some U), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld, ot⟩⟩

/-- `ranges::data(view)`. -/
theorem cpoData_program (q v p : Value) (n : Nat) (ap : MemTy.ptr.admits p = true) :
    Triple program operatorFn_2 (CpoPre q v p n) (RetLoads p v) :=
  cpo_core program operatorFn_2.name operatorFn_2.display dataFn_5.name .ptr dataFn_5 found_dataFn_6 p ap q v p n
    (viewField program dataFn_5 rfl rfl 0 .ptr rfl v p n p fun m h _ => by
      obtain ⟨b, o, t, rfl⟩ : ∃ b o t, v = .ptr b o t := by
        cases v with
        | ptr b o t => exact ⟨b, o, t, rfl⟩
        | _ => rw [read_of_not_ptr m (by simp)] at h; cases h
      exact h)

/-- `ranges::size(view)`. -/
theorem cpoSize_program (q v p : Value) (n : Nat) (nlt : n < 2 ^ 64) :
    Triple program operatorFn_3 (CpoPre q v p n) (RetLoads (.int n) v) :=
  cpo_core program operatorFn_3.name operatorFn_3.display sizeFn_4.name u64 sizeFn_4 found_sizeFn_4 (.int n)
    (TbcHeap.Flow.holds64 nlt) q v p n (viewField program sizeFn_4 rfl rfl 8 u64 rfl v p n (.int n) fun _ _ h => h)

/-! ## `std::span<const char>(string_view&)` -/

/-- What `span<const char>(view)` needs: the slot, writable for 16 bytes, a view of `n` bytes at `p`, in another
block, and `std::ranges::data` and `size` loaded. -/
def SpanViewPre (r v p : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, v] ∧ m.CanWrite r ∧ Fits m r 16 ∧ m.CanRead v ∧ m.read v .ptr = some p ∧
    m.read (v.shift 8) u64 = some (.int n) ∧ MemTy.ptr.admits p = true ∧
    (∀ rb ro rt vb vo vt, r = .ptr rb ro rt → v = .ptr vb vo vt → rb ≠ vb) ∧
    (∃ g, m.globals dataGlobal.name = some g) ∧ (∃ g, m.globals sizeGlobal.name = some g)

theorem sfound_cpoData : program.find operatorFn_2.name = some operatorFn_2 := by decide +kernel
theorem sfound_cpoSize : program.find operatorFn_3.name = some operatorFn_3 := by decide +kernel

/-- A function lowered as `span<const char>(string_view&)` and `span<const char>(string_view&&)` are, its name and
display left free. -/
def spanViewFn (nm ds : String) : Func := { spanFn_2 with name := nm, display := ds }

set_option maxHeartbeats 4000000 in
/-- `span<const char>(view)`: the view's data and size. -/
theorem spanView_core (nm ds : String) (r v p : Value) (n : Nat) :
    Triple program (spanViewFn nm ds) (SpanViewPre r v p n) (SpanCtorPost r p n) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, can, rp, rn, ap, apart, ⟨g1, hg1⟩, ⟨g2, hg2⟩⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨vb, vo, vt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have vlt : vb < m.next := fresh.lt_of_canRead can
  have ne : rb ≠ vb := apart _ _ _ _ _ _ rfl rfl
  have nlt : n < 2 ^ 64 := by have := read_holds rn; simp [TbcCore.IntTy.holds] at this; omega
  have fit : ro + 16 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have acc : (spanViewFn nm ds).accepts [.ptr rb ro rt, .ptr vb vo vt] = true := by
    simp [Func.accepts, spanViewFn, spanFn_2, MemTy.admits]
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals (spanViewFn nm ds).locals [.ptr rb ro rt, .ptr vb vo vt]).1
  let fr := entry (spanViewFn nm ds) m
  have nextE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have gE : mE.globals = m.globals := TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr vb vo vt) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `ranges::data(view)` into it.
  let M2 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have low2 : ∀ b', b' < m.next → M2.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), enter_low lt]
  obtain ⟨n2, k2, w2, m2, m2', run2, post2, v22, I2, e2, x2⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := fr) (x := 2) (b := m.next + 2) (ty := .ptr) I0 (by simp [fr, spanViewFn, spanFn_2])
    (by simp [fr, spanViewFn, spanFn_2]) rfl
    (by simp [fr, spanViewFn, spanFn_2, operatorFn_2, dataGlobal]) rfl
    (TbcHeap.Flow.operands_cons (show M2.operand _ (.global dataGlobal.name) = .ok (M2, .ptr g1 0 0) by
        have hgM : M2.globals dataGlobal.name = some g1 := by show mE.globals _ = _; rw [gE]; exact hg1
        simp only [Mem.operand, hgM, Res.ofOption, Res.ok_bind, Res.pure_eq])
      (TbcHeap.Flow.operands_cons (v1.live (by decide) (by omega) (by omega)).operand TbcHeap.Flow.operands_nil))
    (cpoData_program (.ptr g1 0 0) (.ptr vb vo vt) p n ap) sfound_cpoData
    ⟨(I0.fresh.endBlock _).alloc _, rfl, rfl, canRead_of_block_eq (low2 vb vlt) can,
      by rw [read_of_block_eq (low2 vb vlt)]; exact rp, by rw [Mem.read_shift, read_of_block_eq (low2 vb vlt)]; exact rn⟩
    id (fun r m' h => by
      match r, h with
      | .ret (some _), ⟨e, ld, _⟩ => exact ⟨_, rfl, e ▸ ap, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩)
  obtain ⟨e2', ld2, ot2⟩ := post2
  subst w2
  have hn2 := ld2.next
  simp only [M2, Mem.alloc_next, Mem.endBlock_next] at hn2
  rw [← x2] at hn2
  let F2 := (fput fr 2 mE.next).next
  have gl2 : m2'.globals = m.globals := by
    have := TbcHeap.Lowered.MapInt.bits_run_globals (P := program) (o := orc) n2
      { mem := mE, made := k, stack := [fr], status := .running }
    rw [run2] at this; exact this.trans gE
  have rb2 : m2'.blocks rb = m.blocks rb := by
    rw [e2 rb (by omega), ot2 rb (by simp [M2]; omega) (fun _ _ _ e => by cases e; exact ne), low2 rb rlt]
  have vb2 : ∀ o' t' ty, m2'.read (.ptr vb o' t') ty = m.read (.ptr vb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e2 vb (by omega)), ld2.read vb o' t' ty (by simp [M2]; omega), read_of_block_eq (low2 vb vlt)]
  have vc2 : m2'.CanRead (.ptr vb vo vt) :=
    canRead_of_block_eq (e2 vb (by omega)) (ld2.can vb vo vt (by simp [M2]; omega) (canRead_of_block_eq (low2 vb vlt) can))
  have v02 : Val m2' F2 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    v0.leafCall (x := 2) (by decide) rfl (by omega) (by omega) ld2 e2
  have v12 : Val m2' F2 1 (m.next + 1) .ptr (.ptr vb vo vt) :=
    v1.leafCall (x := 2) (by decide) rfl (by omega) (by omega) ld2 e2
  -- `__data_ = ranges::data(view)`.
  have w2 : m2'.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq rb2 w
  have off0 : m2'.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := m2') (t := rt) 0 w2.alive (by rw [rb2]; omega)
  obtain ⟨m3, hs3, w3, rd3, sz3, n3, o3⟩ := store_canWrite w2 (ty := .ptr) (v := p) (by rw [rb2]; simp [MemTy.width]; omega) ap
  have st3 : program.step orc { mem := m2', made := k2, stack := [F2], status := .running } =
      { mem := m3, made := k2, stack := [F2.next], status := .running } :=
    step_stmt (by simp [F2, fr, spanViewFn, spanFn_2]) (by simp)
      (exec_assign (rvalue_use v22.operand) (write_at v02.loc v02.own v02.read off0 hs3))
  have I3 : Inv rs (fun _ => False) m m3 F2.locals :=
    I2.store hs3 (List.mem_singleton_self _) (leaf_inside16 0 .ptr (by decide)) ⟨_, _, _, rfl⟩
  let F3 := F2.next
  have gl3 : m3.globals = m.globals := (TbcHeap.Lowered.MapInt.bits_globals_store hs3).trans gl2
  -- `live 3`, `ranges::size(view)` into it.
  let M4 := (m3.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  have low4 : ∀ b', b' ≠ m.next + 3 → b' < m3.next → M4.blocks b' = m3.blocks b' := fun b' h1 h2 =>
    leaf_live_low h1 (by omega)
  have hn3 : m3.next = m2'.next := n3
  obtain ⟨n4, k4, w4, m4, m4', run4, post4, v34, I4, e4, x4⟩ := leaf_live_call (P := program) (o := orc) (k := k2)
    (fr := F3) (x := 3) (b := m.next + 3) (ty := u64) I3 (by simp [F3, F2, fr, spanViewFn, spanFn_2])
    (by simp [F3, F2, fr, spanViewFn, spanFn_2]) rfl
    (by simp [F3, F2, fr, spanViewFn, spanFn_2, operatorFn_3, sizeGlobal]) rfl
    (TbcHeap.Flow.operands_cons (show M4.operand _ (.global sizeGlobal.name) = .ok (M4, .ptr g2 0 0) by
        have hgM : M4.globals sizeGlobal.name = some g2 := by show m3.globals _ = _; rw [gl3]; exact hg2
        simp only [Mem.operand, hgM, Res.ofOption, Res.ok_bind, Res.pure_eq])
      (TbcHeap.Flow.operands_cons
        (((v12.of_block_eq (o3 _ (by omega))).next).live (by decide) (by omega) (by omega)).operand
        TbcHeap.Flow.operands_nil))
    (cpoSize_program (.ptr g2 0 0) (.ptr vb vo vt) p n nlt) sfound_cpoSize
    ⟨(I3.fresh.endBlock _).alloc _, rfl, rfl, canRead_of_block_eq (low4 vb (by omega) (by omega))
      (canRead_of_block_eq (o3 vb (by omega)) vc2),
      by rw [read_of_block_eq (low4 vb (by omega) (by omega)), read_of_block_eq (o3 vb (by omega)), vb2]; exact rp,
      by rw [Mem.read_shift, read_of_block_eq (low4 vb (by omega) (by omega)), read_of_block_eq (o3 vb (by omega)), vb2]
         exact rn⟩
    id (fun r m' h => by
      match r, h with
      | .ret (some _), ⟨e, ld, _⟩ => exact ⟨_, rfl, by rw [e]; exact TbcHeap.Flow.holds64 nlt,
          KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩)
  obtain ⟨e4', ld4, ot4⟩ := post4
  subst w4
  have hn4 := ld4.next
  simp only [M4, Mem.alloc_next, Mem.endBlock_next] at hn4
  rw [← x4] at hn4
  let F4 := (fput F3 3 m3.next).next
  have rb4 : m4'.blocks rb = m3.blocks rb := by
    rw [e4 rb (by omega), ot4 rb (by simp [M4]; omega) (fun _ _ _ e => by cases e; exact ne),
      low4 rb (by omega) (by omega)]
  have v04 : Val m4' F4 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    (v02.of_block_eq (o3 _ (by omega))).next.leafCall (x := 3) (by decide) rfl (by omega) (by omega) ld4 e4
  -- `__size_ = ranges::size(view)`.
  have w4 : m4'.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq rb4 w3
  have off8 : m4'.offset (.ptr rb ro rt) ((8 : Nat) : Int) 1 = .ok (.ptr rb (ro + 8) rt) :=
    offset_in 8 w4.alive (by rw [rb4, sz3, rb2]; omega)
  obtain ⟨m5, hs5, w5, rd5, -, n5, o5⟩ := store_canWrite (w4.move (ro + 8)) (ty := u64) (v := .int n)
    (by rw [rb4, sz3, rb2]; simp [MemTy.width]; omega) (TbcHeap.Flow.holds64 nlt)
  have st5 : program.step orc { mem := m4', made := k4, stack := [F4], status := .running } =
      { mem := m5, made := k4, stack := [F4.next], status := .running } :=
    step_stmt (by simp [F4, F3, F2, fr, spanViewFn, spanFn_2]) (by simp) (exec_assign (rvalue_use v34.operand)
      (write_at v04.loc v04.own v04.read off8 hs5))
  have I5 : Inv rs (fun _ => False) m m5 F4.locals :=
    I4.store hs5 (List.mem_singleton_self _) (leaf_inside16 8 u64 (by decide)) ⟨_, _, _, rfl⟩
  have rp5 : m5.read (.ptr rb ro rt) .ptr = some p := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width]),
      read_of_block_eq rb4]; exact rd3
  have st6 : program.step orc { mem := m5, made := k4, stack := [F4.next], status := .running } =
      { mem := m5.release F4.next, made := k4, stack := [], status := .ret none } :=
    step_ret_none' (by simp [F4, F3, F2, fr, spanViewFn, spanFn_2])
  have hrun : program.run orc (n2 + (1 + (n4 + 2))) ((spanViewFn nm ds).call m [.ptr rb ro rt, .ptr vb vo vt] k) =
      { mem := m5.release F4.next, made := k4, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run2, run_add, run_one, st3, run_add, run4, run_two, st5, st6]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := F4.next) rfl
  have bF : (m5.release F4.next).blocks rb = m5.blocks rb := release_low (fr := F4.next) I5.above rlt
  exact ⟨by rw [read_of_block_eq bF]; exact rp5, by rw [Value.shift, read_of_block_eq bF]; exact rd5,
    ⟨kF.single, canWrite_of_block_eq bF (w5.move ro), freshF, nextF, deadF⟩⟩

/-- `span<const char>(string_view&)`. -/
theorem spanView_program (r v p : Value) (n : Nat) :
    Triple program spanFn_2 (SpanViewPre r v p n) (SpanCtorPost r p n) :=
  spanView_core spanFn_2.name spanFn_2.display r v p n

/-! ## `std::span<char>(span<char, 24>&)` -/

theorem data24_program (a p : Value) : Triple program dataFn_7 (PtrFieldPre a p) (RetLoads p a) := by
  intro orc m vs k ⟨fresh, hvs, can, rp⟩
  subst hvs
  obtain ⟨b, o, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, -, ot⟩ := leaf_field_core program dataFn_7 rfl rfl 0 .ptr rfl fresh can rp orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld, ot⟩⟩

/-- What `span<char>(span<char, 24>&)` needs: the slot, writable for 16 bytes, and the fixed span, in another block,
whose pointer reads `p`. -/
def Span24Pre (r a p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, a] ∧ m.CanWrite r ∧ Fits m r 16 ∧ m.CanRead a ∧ m.read a .ptr = some p ∧
    MemTy.ptr.admits p = true ∧ (∀ rb ro rt ab ao at', r = .ptr rb ro rt → a = .ptr ab ao at' → rb ≠ ab)

theorem sfound_data24 : program.find dataFn_7.name = some dataFn_7 := by decide +kernel

set_option maxHeartbeats 4000000 in
/-- `span<char>(span<char, 24>&)`: its data and 24. -/
theorem span24_program (r a p : Value) : Triple program spanFn (Span24Pre r a p) (SpanCtorPost r p 24) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, can, rp, ap, apart⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨ab, ao, at', rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have alt : ab < m.next := fresh.lt_of_canRead can
  have ne : rb ≠ ab := apart _ _ _ _ _ _ rfl rfl
  have fit : ro + 16 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have acc : spanFn.accepts [.ptr rb ro rt, .ptr ab ao at'] = true := by simp [Func.accepts, spanFn, MemTy.admits]
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals spanFn.locals [.ptr rb ro rt, .ptr ab ao at']).1
  let fr := entry spanFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr ab ao at') := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `other.data()` into it.
  let M2 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have low2 : ∀ b', b' < m.next → M2.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), enter_low lt]
  obtain ⟨n2, k2, w2, m2, m2', run2, post2, v22, I2, e2, x2⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := fr) (x := 2) (b := m.next + 2) (ty := .ptr) I0 (by simp [fr, spanFn]) (by simp [fr, spanFn]) rfl
    (by simp [fr, spanFn, dataFn_7]) rfl
    (TbcHeap.Flow.operands_cons (v1.live (by decide) (by omega) (by omega)).operand TbcHeap.Flow.operands_nil)
    (data24_program (.ptr ab ao at') p) sfound_data24
    ⟨(I0.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (low2 ab alt) can, by rw [read_of_block_eq (low2 ab alt)]; exact rp⟩
    id (fun r m' h => by
      match r, h with
      | .ret (some _), ⟨e, ld, _⟩ => exact ⟨_, rfl, e ▸ ap, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩)
  obtain ⟨e2', ld2, ot2⟩ := post2
  subst w2
  have hn2 := ld2.next
  simp only [M2, Mem.alloc_next, Mem.endBlock_next] at hn2
  rw [← x2] at hn2
  let F2 := (fput fr 2 mE.next).next
  have rb2 : m2'.blocks rb = m.blocks rb := by
    rw [e2 rb (by omega), ot2 rb (by simp [M2]; omega) (fun _ _ _ e => by cases e; exact ne), low2 rb rlt]
  have v02 : Val m2' F2 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    v0.leafCall (x := 2) (by decide) rfl (by omega) (by omega) ld2 e2
  -- `__data_ = other.data()`.
  have w2 : m2'.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq rb2 w
  have off0 : m2'.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := m2') (t := rt) 0 w2.alive (by rw [rb2]; omega)
  obtain ⟨m3, hs3, w3, rd3, sz3, n3, o3⟩ := store_canWrite w2 (ty := .ptr) (v := p) (by rw [rb2]; simp [MemTy.width]; omega) ap
  have st3 : program.step orc { mem := m2', made := k2, stack := [F2], status := .running } =
      { mem := m3, made := k2, stack := [F2.next], status := .running } :=
    step_stmt (by simp [F2, fr, spanFn]) (by simp) (exec_assign (rvalue_use v22.operand) (write_at v02.loc v02.own v02.read off0 hs3))
  have I3 : Inv rs (fun _ => False) m m3 F2.locals :=
    I2.store hs3 (List.mem_singleton_self _) (leaf_inside16 0 .ptr (by decide)) ⟨_, _, _, rfl⟩
  -- `__size_ = 24`.
  have v03 : Val m3 F2.next 0 (m.next + 0) .ptr (.ptr rb ro rt) := (v02.of_block_eq (o3 _ (by omega))).next
  have off8 : m3.offset (.ptr rb ro rt) ((8 : Nat) : Int) 1 = .ok (.ptr rb (ro + 8) rt) :=
    offset_in 8 w3.alive (by rw [sz3, rb2]; omega)
  obtain ⟨m5, hs5, w5, rd5, -, n5, o5⟩ := store_canWrite (w3.move (ro + 8)) (ty := u64) (v := .int 24)
    (by rw [sz3, rb2]; simp [MemTy.width]; omega) (by decide)
  have st5 : program.step orc { mem := m3, made := k2, stack := [F2.next], status := .running } =
      { mem := m5, made := k2, stack := [F2.next.next], status := .running } :=
    step_stmt (by simp [F2, fr, spanFn]) (by simp) (exec_assign rvalue_const (write_at v03.loc v03.own v03.read off8 hs5))
  have I5 : Inv rs (fun _ => False) m m5 F2.locals :=
    I3.store hs5 (List.mem_singleton_self _) (leaf_inside16 8 u64 (by decide)) ⟨_, _, _, rfl⟩
  have rp5 : m5.read (.ptr rb ro rt) .ptr = some p := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd3
  have st6 : program.step orc { mem := m5, made := k2, stack := [F2.next.next], status := .running } =
      { mem := m5.release F2.next.next, made := k2, stack := [], status := .ret none } :=
    step_ret_none' (by simp [F2, fr, spanFn])
  have hrun : program.run orc (n2 + 3) (spanFn.call m [.ptr rb ro rt, .ptr ab ao at'] k) =
      { mem := m5.release F2.next.next, made := k2, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run2, run_three, st3, st5, st6]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := F2.next.next) rfl
  have bF : (m5.release F2.next.next).blocks rb = m5.blocks rb := release_low (fr := F2.next.next) I5.above rlt
  exact ⟨by rw [read_of_block_eq bF]; exact rp5, by rw [Value.shift, read_of_block_eq bF]; exact rd5,
    ⟨kF.single, canWrite_of_block_eq bF (w5.move ro), freshF, nextF, deadF⟩⟩
end Leaves


section Ctor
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
open TbcHeap.Lowered.StringAccess (PtrFieldPre)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval add_eval)
open TbcHeap.Flow (wrap64)
open TbcHeap.Flow (Reach Reach.one Reach.trans Reach.step Reach.done Fin F St holds64 operands_cons operands_nil vmv
  live_val live_obj live_assign step_dead assign_at within_ptr store_next)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `String(memory, text)` -/

/-- The `char`s of a text, as `copyShort` reads them. -/
def chars (x : List Char) : Nat → Int := fun i => sbyte (x.getD i (Char.ofNat 0))

theorem chars_eq {x : List Char} {i : Nat} (h : i < x.length) : chars x i = sbyte x[i] := by
  simp [chars, List.getD_eq_getElem?_getD, List.getElem?_eq_getElem h]

theorem sbyte_range (c : Char) : -128 ≤ sbyte c ∧ sbyte c < 128 := by
  have h1 := Int.le_bmod (x := (c.toNat : Int)) (m := 2 ^ 8) (by decide)
  have h2 := Int.bmod_lt (x := (c.toNat : Int)) (m := 2 ^ 8) (by decide)
  simp only [sbyte, IntTy.wrap, ite_true]
  constructor <;> omega

/-- The `n` `char`s `x` at `p`, a `string_view`'s data, in another block than `pb`, which may read them. Empty, `p` is
any pointer, null included. -/
def TextOut (m : Mem) (pb : Nat) (p : Value) (x : List Char) : Prop :=
  MemTy.ptr.admits p = true ∧ Bytes8 x ∧
    (x = [] ∨ ∃ b o tg, p = .ptr b o tg ∧ m.CanRead p ∧ o + x.length ≤ (m.blocks b).size ∧
      (∀ i (h : i < x.length), m.read (.ptr b (o + i) tg) i8 = some (.int (sbyte x[i]))) ∧ b ≠ pb)

/-- What `String(memory, text)` needs: `this`'s 32 bytes in a block reached only through its root, the allocator, a
pointer, and the text, a `string_view` passed as its data and size, of at most `PTRDIFF_MAX` bytes, outside the
`String`'s block; `std::ranges::data` and `size` loaded. -/
def CtorTextPre (pb off : Nat) (q p : Value) (x : List Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, q, p, .int x.length] ∧ m.Own pb ∧ off + 32 ≤ (m.blocks pb).size ∧
    MemTy.ptr.admits q = true ∧ x.length ≤ ptrdiffMax ∧ TextOut m pb p x ∧
    (∃ g, m.globals dataGlobal.name = some g) ∧ (∃ g, m.globals sizeGlobal.name = some g)

/-- It leaves the `String` of `TbcDs`'s `ofText`, with the allocator, writing nothing but its 32 bytes; the storage it
owns is a block from `m.next` on, new, and no other block from `m.next` on is alive. `std::bad_array_new_length` where
`ofText` traps, and
`std::bad_alloc` on `malloc`'s null past 23 bytes, leave nothing allocated; the `String`'s bytes, of an object never
constructed, are then any. -/
def CtorTextPost (pb off : Nat) (q : Value) (x : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∃ s, TbcDs.Str.ofText maximum x = .ok s ∧ StrAt m' pb off s x) ∧
      m'.read (.ptr pb off 0) .ptr = some q ∧ KeepsOut m.next m m' [(.ptr pb off 0, 32)] (fun _ => False) ∧
      (∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧ (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b) ∧
      m'.Fresh ∧ m.next ≤ m'.next
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ TbcDs.Str.ofText maximum x = .trap) ∨
      (e = "std::bad_alloc" ∧ 23 < x.length ∧ TbcDs.Str.ofText maximum x ≠ .trap)) ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- What a stretch of a frame's run keeps of block `c`: its reads, whether it is reached only through its root and its
size, and every pointer into it that could read. -/
structure KeepsB (m m' : Mem) (c : Nat) : Prop where
  read : ∀ off t ty, m'.read (.ptr c off t) ty = m.read (.ptr c off t) ty
  own : m.Own c → m'.Own c ∧ (m'.blocks c).size = (m.blocks c).size
  can : ∀ off t, m.CanRead (.ptr c off t) → m'.CanRead (.ptr c off t)

theorem KeepsB.refl (m : Mem) (c : Nat) : KeepsB m m c := ⟨fun _ _ _ => rfl, fun h => ⟨h, rfl⟩, fun _ _ h => h⟩

theorem KeepsB.trans {m m' m'' : Mem} {c : Nat} (h : KeepsB m m' c) (h' : KeepsB m' m'' c) : KeepsB m m'' c :=
  ⟨fun off t ty => by rw [h'.read, h.read], fun o => ⟨(h'.own (h.own o).1).1, by rw [(h'.own (h.own o).1).2, (h.own o).2]⟩,
   fun off t cr => h'.can off t (h.can off t cr)⟩

theorem KeepsB.blk {m m' : Mem} {c : Nat} (e : m'.blocks c = m.blocks c) : KeepsB m m' c :=
  ⟨fun off t ty => read_of_block_eq e off t ty, fun o => ⟨o.of_block_eq e, by rw [e]⟩, fun off t cr => canRead_of_block_eq e cr⟩

theorem KeepsB.keeps {M : Nat} {m m' : Mem} {c : Nat} {p : Value} {w : Nat} (k : Keeps M m m' p w) (lt : c < M)
    (ap : Apart p c) : KeepsB m m' c :=
  ⟨fun off t ty => k.read c off t ty lt fun pb po pt e => Or.inl (ap pb po pt e),
   fun o => ⟨k.own c lt o, (k.root c _ lt o.root).2.1⟩, fun off t cr => k.can c off t lt ap cr⟩

theorem KeepsB.keepsO {M : Nat} {m m' : Mem} {c : Nat} {own : Nat → Prop} (k : KeepsOut M m m' [] own) (lt : c < M)
    (no : ¬own c) : KeepsB m m' c :=
  ⟨fun off t ty => k.read c off t ty lt no (by simp), fun o => ⟨k.owned c lt no o, (k.root c _ lt no o.root).2.1⟩,
   fun off t cr => k.can c off t lt no (by simp) cr⟩

theorem KeepsB.val {m m' : Mem} {fn : Func} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : KeepsB m m' c) (hv : Val m (F fn L b i) y c ty v) (hL : L'[y]? = L[y]?) : Val m' (F fn L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact hv.loc.1, hv.loc.2⟩, (h.own hv.own).1, by rw [(h.own hv.own).2]; exact hv.size⟩,
    by rw [h.read]; exact hv.read⟩

/-- The objects `String(memory, text)` writes below its frame: the `String`'s 32 bytes. -/
abbrev SRs (pb off : Nat) : List (Value × Nat) := [(.ptr pb off 0, 32)]

/-- A call that writes only an object local from `m0.next` on keeps the frame's invariant. -/
theorem inv_local' {m0 m m' : Mem} {L : List Nat} {rs : List (Value × Nat)} {c off w : Nat}
    (I : Inv rs (fun _ => False) m0 m L) (W : Writes m m' (.ptr c off 0) w) (hc : m0.next ≤ c) :
    Inv rs (fun _ => False) m0 m' L :=
  I.call' ((bits_keepsOut_of_keeps W.keeps I.next fun _ _ _ e => by cases e; exact hc).weaken
    (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)) W.keeps.dead W.dead W.fresh W.next

/-- A write of the `String`'s bytes from `j`, within its 32, keeps the frame's invariant. -/
theorem inv_str {m0 m m' : Mem} {L : List Nat} {pb off j w : Nat}
    (I : Inv (SRs pb off) (fun _ => False) m0 m L) (W : Writes m m' (.ptr pb (off + j) 0) w) (hb : j + w ≤ 32) :
    Inv (SRs pb off) (fun _ => False) m0 m' L :=
  I.call' ((KeepsOut.of_keeps (rs := [(.ptr pb (off + j) 0, w)]) (own := fun _ => False) (W.keeps.mono I.next)
    ⟨w, List.mem_singleton_self _, Nat.le_refl _⟩).weaken'
      (fun r hr => Or.inl ⟨_, List.mem_singleton_self _, by
        simp only [List.mem_singleton] at hr; subst hr; exact within_ptr (by omega) (by omega)⟩) (fun _ h => h))
    W.keeps.dead W.dead W.fresh W.next

set_option maxHeartbeats 16000000 in
/-- Block 1 of `String(memory, text)`: a text of at most 23 bytes, copied inline. -/
theorem ct_inline {P : Program} (found_vs : P.find sizeFn_4.name = some sizeFn_4)
    (found_vm : P.find viewMutFn_3.name = some viewMutFn_3) (found_sp : P.find spanFn.name = some spanFn)
    (found_sv : P.find spanFn_2.name = some spanFn_2) (found_cs : P.find copyShortFn.name = some copyShortFn)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_vm : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sp : ∀ r a p, Triple P spanFn (Span24Pre r a p) (SpanCtorPost r p 24))
    (spec_sv : ∀ r v p n, Triple P spanFn_2 (SpanViewPre r v p n) (SpanCtorPost r p n))
    (spec_cs : ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {q p : Value} {x : List Char} {vs0 : List Value}
    (I : Inv (SRs pb off) (fun _ => False) m0 m L)
    (v0 : Val m (F StringFn_2 L 1 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v5 : Val m (F StringFn_2 L 1 0) 5 (m0.next + 22) .ptr (.ptr (m0.next + 21) 0 0))
    (own21 : m.Own (m0.next + 21))
    (rp21 : m.read (.ptr (m0.next + 21) 0 0) .ptr = some p)
    (rn21 : m.read (.ptr (m0.next + 21) 8 0) u64 = some (.int x.length))
    (hq : m.read (.ptr pb off 0) .ptr = some q) (aq : MemTy.ptr.admits q = true)
    (lx : ∀ y, 8 ≤ y → y ≤ 17 → L[y]? = some (m0.next + y)) (mlo : m0.next + 24 ≤ m.next)
    (plt : pb < m0.next) (own0 : m0.Own pb) (fit0 : off + 32 ≤ (m0.blocks pb).size)
    (len : x.length ≤ 23) (TO : TextOut m pb p x) (plo : ∀ b o tg, p = .ptr b o tg → x ≠ [] → b < m0.next)
    (g1 : ∃ g, m.globals dataGlobal.name = some g) (g2 : ∃ g, m.globals sizeGlobal.name = some g) :
    Fin P o (St m k (F StringFn_2 L 1 0)) (fun r m' => CtorTextPost pb off q x m0 vs0 r m' ∧
      (TbcDs.Str.ofText maximum x ≠ .trap → Granted o r)) := by
  have hn := I.next
  have ownP : ∀ {m' : Mem} {L' : List Nat}, Inv (SRs pb off) (fun _ => False) m0 m' L' →
      m'.Own pb ∧ (m'.blocks pb).size = (m0.blocks pb).size :=
    fun I' => ⟨I'.keeps.owned pb plt id own0, (I'.keeps.root pb _ plt id own0.root).2.1⟩
  have lenL : 17 < L.length := Nat.lt_of_not_le fun h => by
    have := lx 17 (by decide) (by decide); rw [List.getElem?_eq_none h] at this; cases this
  -- `live 8`, the `span<char>`; `live 9`, `&8`.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := o) (k := k) (fn := StringFn_2) (b := 1) (i := 0)
    I rfl (lx 8 (by decide) (by decide)) rfl
  generalize hL1 : L.set 8 m.next = L1 at st1 I1
  have g1' : ∀ y, y ≠ 8 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l8 : L1[8]? = some m.next := by rw [← hL1]; exact List.getElem?_set_self (by omega)
  obtain ⟨m2, R2, v9, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := StringFn_2) (b := 1) (i := 1)
    (x := 9) (ty := .ptr) (rv := .use (.addr 8)) (v := .ptr m.next 0 0) I1 rfl
    (by rw [g1' 9 (by decide)]; exact lx 9 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 9 m1.next)[8]? = some m.next := by rw [List.getElem?_set_ne (by decide), l8]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 9 m1.next = L2 at R2 v9 I2
  have g2' : ∀ y, y ≠ 9 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 10`, the `span<char, 24>`; `live 11`, `&10`.
  obtain ⟨m3, st3, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := o) (k := k) (fn := StringFn_2) (b := 1) (i := 3)
    I2 rfl (by rw [g2' 10 (by decide), g1' 10 (by decide)]; exact lx 10 (by decide) (by decide)) rfl
  generalize hL3 : L2.set 10 m2.next = L3 at st3 I3
  have g3' : ∀ y, y ≠ 10 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have l10 : L3[10]? = some m2.next := by
    rw [← hL3]; exact List.getElem?_set_self (by rw [← hL2, ← hL1]; simp; omega)
  obtain ⟨m4, R4, v11, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k) (fn := StringFn_2) (b := 1) (i := 4)
    (x := 11) (ty := .ptr) (rv := .use (.addr 10)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3' 11 (by decide), g2' 11 (by decide), g1' 11 (by decide)]; exact lx 11 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 11 m3.next)[10]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l10]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 11 m3.next = L4 at R4 v11 I4
  have g4' : ∀ y, y ≠ 11 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m1.next = m.next + 1 := n1
  have hn2 : m2.next = m1.next + 1 := n2
  have hn3 : m3.next = m2.next + 1 := n3
  have hn4 : m4.next = m3.next + 1 := n4
  have eA : ∀ c, c < m.next → c ≠ m0.next + 8 → c ≠ m0.next + 9 → c ≠ m0.next + 10 → c ≠ m0.next + 11 →
      m4.blocks c = m.blocks c := fun c h0 h1 h2 h3 h4 => by
    rw [e4 c h4 (by omega), e3 c h3 (by omega), e2 c h2 (by omega), e1 c h1 (by omega)]
  have T4 := ownP I4
  -- `live 12`, `&this->bytes`.
  have v0' : Val m4 (F StringFn_2 L4 1 6) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g4' 0 (by decide), g3' 0 (by decide), g2' 0 (by decide), g1' 0 (by decide)])
      (eA _ (by omega) (by omega) (by omega) (by omega) (by omega))
  obtain ⟨m5, R5, v12, I5, n5, e5⟩ := live_assign (P := P) (o := o) (k := k) (fn := StringFn_2) (b := 1) (i := 6)
    (x := 12) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I4 rfl
    (by rw [g4' 12 (by decide), g3' 12 (by decide), g2' 12 (by decide), g1' 12 (by decide)]; exact lx 12 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_offset (vmv (L' := L4.set 12 m4.next) (b' := 1) (i' := 7) v0' (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).loc (vmv (L' := L4.set 12 m4.next) (b' := 1) (i' := 7) v0'
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).own
      (vmv (L' := L4.set 12 m4.next) (b' := 1) (i' := 7) v0' (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).read
      (offset_in 8 (by rw [e pb (by omega) (by omega)]; exact T4.1.1) (by rw [e pb (by omega) (by omega), T4.2]; omega))) rfl
  generalize hL5 : L4.set 12 m4.next = L5 at R5 v12 I5
  have g5' : ∀ y, y ≠ 12 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn5 : m5.next = m4.next + 1 := n5
  have T5 := ownP I5
  -- `viewMut()` of the inline bytes into 10.
  have own5 : m5.Own m2.next := own3.of_block_eq (by rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega)])
  have size5 : (m5.blocks m2.next).size = 8 := by rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega)]; exact size3
  have v11' : Val m5 (F StringFn_2 L5 1 8) 11 m3.next .ptr (.ptr m2.next 0 0) :=
    vmv v11 (g5' 11 (by decide)) (e5 _ (by omega) (by omega))
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := o) (s := St m5 k (F StringFn_2 L5 1 8))
    (spec_vm (.ptr m2.next 0 0) (.ptr pb (off + 8) 0)) rfl rfl rfl
    (operands_cons v11'.operand (operands_cons v12.operand operands_nil)) found_vm
    ⟨I5.fresh, rfl, BoxInt.Mem.Root.canWrite own5.root 0, fun _ _ _ e => by cases e; rw [size5]; decide,
      ⟨pb, off + 8, 0, rfl, T5.1.1, by rw [T5.2]; omega⟩⟩
  cases r6 with
  | trap => exact hp6.elim
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨rp6, W6⟩ := hp6
  replace W6 : Writes m5 m6 (.ptr m2.next 0 0) 8 := W6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have I6 : Inv (SRs pb off) (fun _ => False) m0 m6 L5 := inv_local' I5 W6 (by omega)
  have hn6 := W6.next
  have own6 : m6.Own m2.next := W6.keeps.own _ (by omega) own5
  -- `span<char>(span<char, 24>)` into 8.
  have own5' : m5.Own m.next := own1.of_block_eq (by
    rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have size5' : (m5.blocks m.next).size = 16 := by
    rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)]
    exact size1
  have own6' : m6.Own m.next := W6.keeps.own _ (by omega) own5'
  have size6' : (m6.blocks m.next).size = 16 := by
    rw [(W6.keeps.root _ _ (by omega) own5'.root).2.1, size5']
  have v9' : Val m6 (F StringFn_2 L5 1 9) 9 m1.next .ptr (.ptr m.next 0 0) :=
    ((vmv (L' := L5) (b' := 1) (i' := 8) v9 (by rw [g5' 9 (by decide), g4' 9 (by decide), g3' 9 (by decide)])
      (by rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])).of_keeps W6.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next
  have v11'' : Val m6 (F StringFn_2 L5 1 9) 11 m3.next .ptr (.ptr m2.next 0 0) :=
    (v11'.of_keeps W6.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := o) (s := St m6 k6 (F StringFn_2 L5 1 9))
    (spec_sp (.ptr m.next 0 0) (.ptr m2.next 0 0) (.ptr pb (off + 8) 0)) rfl rfl rfl
    (operands_cons v9'.operand (operands_cons v11''.operand operands_nil)) found_sp
    ⟨W6.fresh, rfl, BoxInt.Mem.Root.canWrite own6'.root 0, fun _ _ _ e => by cases e; rw [size6']; decide,
      own6.root.canRead 0, rp6, rfl, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  cases r7 with
  | trap => exact hp7.elim
  | unwind _ => exact hp7.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp7.elim
  | none =>
  obtain ⟨rp7, rn7, W7⟩ := hp7
  replace W7 : Writes m6 m7 (.ptr m.next 0 0) 16 := W7
  obtain ⟨k7, hs7⟩ := ha7.ret_ex
  have I7 : Inv (SRs pb off) (fun _ => False) m0 m7 L5 := inv_local' I6 W7 (by omega)
  have hn7 := W7.next
  have own7 : m7.Own m.next := W7.keeps.own _ (by omega) own6'
  have v9'' : Val m7 (F StringFn_2 L5 1 10) 9 m1.next .ptr (.ptr m.next 0 0) :=
    (v9'.of_keeps W7.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  -- `live 13`, the data; `live 14`, 24.
  obtain ⟨m8, R8, v13, I8, n8, e8⟩ := live_assign (P := P) (o := o) (k := k7) (fn := StringFn_2) (b := 1) (i := 10)
    (x := 13) (ty := .ptr) (rv := .use (.copy (.«at» 9 0 .ptr))) (v := .ptr pb (off + 8) 0) I7 rfl
    (by rw [g5' 13 (by decide), g4' 13 (by decide), g3' 13 (by decide), g2' 13 (by decide), g1' 13 (by decide)]; exact lx 13 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_use (TbcHeap.Flow.op_at (vmv (L' := L5.set 13 m7.next) (b' := 1) (i' := 11) v9''
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (own7.of_block_eq (e _ (by omega) (by omega)))
      (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp7))) rfl
  generalize hL8 : L5.set 13 m7.next = L8 at R8 v13 I8
  have g8' : ∀ y, y ≠ 13 → L8[y]? = L5[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m9, R9, v14, I9, n9, e9⟩ := live_assign (P := P) (o := o) (k := k7) (fn := StringFn_2) (b := 1) (i := 12)
    (x := 14) (ty := u64) (rv := .use (.copy (.«at» 9 8 u64))) (v := .int ((24 : Nat) : Int)) I8 rfl
    (by rw [g8' 14 (by decide), g5' 14 (by decide), g4' 14 (by decide), g3' 14 (by decide), g2' 14 (by decide), g1' 14 (by decide)]; exact lx 14 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_use (TbcHeap.Flow.op_at (vmv (L' := L8.set 14 m8.next) (b' := 1) (i' := 13) v9''
      (by rw [List.getElem?_set_ne (by decide), g8' 9 (by decide)]) (by rw [e _ (by omega) (by omega), e8 _ (by omega) (by omega)]))
      (own7.of_block_eq (by rw [e _ (by omega) (by omega), e8 _ (by omega) (by omega)]))
      (by rw [read_of_block_eq (e _ (by omega) (by omega)), read_of_block_eq (e8 _ (by omega) (by omega))]; exact rn7)))
    (by decide)
  generalize hL9 : L8.set 14 m8.next = L9 at R9 v14 I9
  have g9' : ∀ y, y ≠ 14 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have hn8 : m8.next = m7.next + 1 := n8
  have hn9 : m9.next = m8.next + 1 := n9
  -- `live 15`, the `span<const char>`; `live 16`, `&15`.
  obtain ⟨m10, st10, own10, size10, I10, n10, e10⟩ := live_obj (P := P) (o := o) (k := k7) (fn := StringFn_2) (b := 1)
    (i := 14) I9 rfl (by rw [g9' 15 (by decide), g8' 15 (by decide), g5' 15 (by decide), g4' 15 (by decide), g3' 15 (by decide), g2' 15 (by decide), g1' 15 (by decide)]; exact lx 15 (by decide) (by decide)) rfl
  generalize hL10 : L9.set 15 m9.next = L10 at st10 I10
  have g10' : ∀ y, y ≠ 15 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have l15 : L10[15]? = some m9.next := by
    rw [← hL10]; exact List.getElem?_set_self (by rw [← hL9, ← hL8, ← hL5, ← hL4, ← hL3, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m11, R11, v16, I11, n11, e11⟩ := live_assign (P := P) (o := o) (k := k7) (fn := StringFn_2) (b := 1) (i := 15)
    (x := 16) (ty := .ptr) (rv := .use (.addr 15)) (v := .ptr m9.next 0 0) I10 rfl
    (by rw [g10' 16 (by decide), g9' 16 (by decide), g8' 16 (by decide), g5' 16 (by decide), g4' 16 (by decide), g3' 16 (by decide), g2' 16 (by decide), g1' 16 (by decide)]; exact lx 16 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L10.set 16 m10.next)[15]? = some m9.next := by rw [List.getElem?_set_ne (by decide), l15]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL11 : L10.set 16 m10.next = L11 at R11 v16 I11
  have g11' : ∀ y, y ≠ 16 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have hn10 : m10.next = m9.next + 1 := n10
  have hn11 : m11.next = m10.next + 1 := n11
  -- What the calls below see of the view, the `String` and the text.
  have hm6 := W6.next
  have KC : ∀ c, c < m.next → c ≠ m0.next + 8 → c ≠ m0.next + 9 → c ≠ m0.next + 10 → c ≠ m0.next + 11 →
      c ≠ m0.next + 12 → c ≠ m0.next + 13 → c ≠ m0.next + 14 → c ≠ m0.next + 15 → c ≠ m0.next + 16 → KeepsB m m11 c :=
    fun c lt h8 h9 h10 h11 h12 h13 h14 h15 h16 =>
      (((((((((KeepsB.blk (e1 c h8 (by omega))).trans (KeepsB.blk (e2 c h9 (by omega)))).trans
        (KeepsB.blk (e3 c h10 (by omega)))).trans (KeepsB.blk (e4 c h11 (by omega)))).trans
        (KeepsB.blk (e5 c h12 (by omega)))).trans (KeepsB.keeps W6.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
        (KeepsB.keeps W7.keeps (by omega) fun _ _ _ e => by cases e; omega)).trans
        (KeepsB.blk (e8 c h13 (by omega)))).trans (KeepsB.blk (e9 c h14 (by omega)))).trans
        ((KeepsB.blk (e10 c h15 (by omega))).trans (KeepsB.blk (e11 c h16 (by omega))))
  have gL : ∀ y, y < 8 ∨ 17 ≤ y → L11[y]? = L[y]? := fun y hy => by
    rw [g11' y (by omega), g10' y (by omega), g9' y (by omega), g8' y (by omega), g5' y (by omega), g4' y (by omega),
      g3' y (by omega), g2' y (by omega), g1' y (by omega)]
  have K21 := KC (m0.next + 21) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    (by omega) (by omega)
  have K22 := KC (m0.next + 22) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    (by omega) (by omega)
  have K0 := KC (m0.next + 0) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    (by omega) (by omega)
  have v5a : Val m11 (F StringFn_2 L11 1 17) 5 (m0.next + 22) .ptr (.ptr (m0.next + 21) 0 0) := K22.val v5 (gL 5 (by omega))
  have v0a : Val m11 (F StringFn_2 L11 1 17) 0 (m0.next + 0) .ptr (.ptr pb off 0) := K0.val v0 (gL 0 (by omega))
  have R11' : Reach P o (St m k (F StringFn_2 L 1 0)) (St m11 k7 (F StringFn_2 L11 1 17)) :=
    ((((((((Reach.one st1).trans R2).step st3).trans R4).trans R5).trans ⟨n6, hs6⟩).step (step_resume rfl)).trans
      ⟨n7, hs7⟩).step (step_resume rfl) |>.trans R8 |>.trans R9 |>.step st10 |>.trans R11
  have gl11 : m11.globals = m.globals := Flow.Reach.globals R11'
  have own9 : m11.Own m9.next := own10.of_block_eq (e11 _ (by omega) (by omega))
  have size9 : (m11.blocks m9.next).size = 16 := by rw [e11 _ (by omega) (by omega)]; exact size10
  -- `span<const char>(text)` into 15.
  obtain ⟨n12, r12, m12, hp12, ha12⟩ := call_rule (o := o) (s := St m11 k7 (F StringFn_2 L11 1 17))
    (spec_sv (.ptr m9.next 0 0) (.ptr (m0.next + 21) 0 0) p x.length) rfl rfl rfl
    (operands_cons v16.operand (operands_cons v5a.operand operands_nil)) found_sv
    ⟨I11.fresh, rfl, BoxInt.Mem.Root.canWrite own9.root 0, fun _ _ _ e => by cases e; rw [size9]; decide,
      (K21.own own21).1.root.canRead 0, by rw [K21.read]; exact rp21, by rw [Mem.read_shift, K21.read]; exact rn21, TO.1,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      by obtain ⟨g, h⟩ := g1; exact ⟨g, by rw [gl11]; exact h⟩, by obtain ⟨g, h⟩ := g2; exact ⟨g, by rw [gl11]; exact h⟩⟩
  cases r12 with
  | trap => exact hp12.elim
  | unwind _ => exact hp12.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp12.elim
  | none =>
  obtain ⟨rp12, rn12, W12⟩ := hp12
  replace W12 : Writes m11 m12 (.ptr m9.next 0 0) 16 := W12
  obtain ⟨k12, hs12⟩ := ha12.ret_ex
  have hn12 := W12.next
  have I12 : Inv (SRs pb off) (fun _ => False) m0 m12 L11 := inv_local' I11 W12 (by omega)
  have own12 : m12.Own m9.next := W12.keeps.own _ (by omega) own9
  -- `copyShort(target, text)`.
  have v13' : Val m12 (F StringFn_2 L11 1 18) 13 m7.next .ptr (.ptr pb (off + 8) 0) :=
    ((vmv (L' := L11) (b' := 1) (i' := 17) v13 (by rw [g11' 13 (by decide), g10' 13 (by decide), g9' 13 (by decide)])
      (by rw [e11 _ (by omega) (by omega), e10 _ (by omega) (by omega), e9 _ (by omega) (by omega)])).of_keeps W12.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next
  have v14' : Val m12 (F StringFn_2 L11 1 18) 14 m8.next u64 (.int ((24 : Nat) : Int)) :=
    ((vmv (L' := L11) (b' := 1) (i' := 17) v14 (by rw [g11' 14 (by decide), g10' 14 (by decide)])
      (by rw [e11 _ (by omega) (by omega), e10 _ (by omega) (by omega)])).of_keeps W12.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next
  have v16' : Val m12 (F StringFn_2 L11 1 18) 16 m10.next .ptr (.ptr m9.next 0 0) :=
    (v16.of_keeps W12.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have T12 := ownP I12
  have src12 : x.length = 0 ∨ ∃ sb so stg, p = .ptr sb so stg ∧ m12.CanRead p ∧ so + x.length ≤ (m12.blocks sb).size ∧
      ∀ i < x.length, m12.read (.ptr sb (so + i) stg) i8 = some (.int (chars x i)) := by
    rcases TO.2.2 with h0 | ⟨sb, so, stg, rfl, can, fit, rd, ne⟩
    · left; subst h0; rfl
    · by_cases h0 : x = []
      · left; subst h0; rfl
      have slt := plo sb so stg rfl h0
      have KS := (KC sb (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
        (by omega)).trans (KeepsB.keeps W12.keeps (by omega) fun _ _ _ e => by cases e; omega)
      have hl : 0 < x.length := List.length_pos_iff.2 h0
      have rd' : ∀ i < x.length, m12.read (.ptr sb (so + i) stg) i8 = some (.int (chars x i)) := fun i hi => by
        rw [KS.read, chars_eq hi]; exact rd i hi
      refine Or.inr ⟨sb, so, stg, rfl, KS.can _ _ can, ?_, rd'⟩
      have := (Mem.read_bounds (rd' (x.length - 1) (by omega))).2
      simp [MemTy.width] at this; omega
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := o) (s := St m12 k12 (F StringFn_2 L11 1 18))
    (spec_cs pb (off + 8) 24 p x.length (chars x)) rfl rfl rfl
    (operands_cons v13'.operand (operands_cons v14'.operand (operands_cons (TbcHeap.Flow.op_at v16' own12 rp12)
      (operands_cons (TbcHeap.Flow.op_at v16' own12 rn12) operands_nil)))) found_cs
    ⟨I12.fresh, rfl, len, by omega, by decide, T12.1, by rw [T12.2]; omega, TO.1, src12⟩
  cases r13 with
  | trap => exact hp13.elim
  | unwind _ => exact hp13.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨bytes13, W13⟩ := hp13
  replace W13 : Writes m12 m13 (.ptr pb (off + 8) 0) x.length := W13
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  have hn13 := W13.next
  have I13 : Inv (SRs pb off) (fun _ => False) m0 m13 L11 := inv_str (j := 8) I12 W13 (by omega)
  -- `dead 10`, `dead 8`, `dead 15`.
  have d10 : L11[10]? = some m2.next := by
    rw [g11' 10 (by decide), g10' 10 (by decide), g9' 10 (by decide), g8' 10 (by decide), g5' 10 (by decide),
      g4' 10 (by decide)]; exact l10
  have d8 : L11[8]? = some m.next := by
    rw [g11' 8 (by decide), g10' 8 (by decide), g9' 8 (by decide), g8' 8 (by decide), g5' 8 (by decide),
      g4' 8 (by decide), g3' 8 (by decide), g2' 8 (by decide)]; exact l8
  have d15 : L11[15]? = some m9.next := by rw [g11' 15 (by decide)]; exact l15
  obtain ⟨st14, I14a⟩ := step_dead (P := P) (o := o) (k := k13) (fn := StringFn_2) (b := 1) (i := 19) I13 rfl d10
  obtain ⟨st15, I14b⟩ := step_dead (P := P) (o := o) (k := k13) (fn := StringFn_2) (b := 1) (i := 20) I14a rfl d8
  obtain ⟨st16, I14⟩ := step_dead (P := P) (o := o) (k := k13) (fn := StringFn_2) (b := 1) (i := 21) I14b rfl d15
  generalize hmD : ((m13.endBlock m2.next).endBlock m.next).endBlock m9.next = mD at st16 I14
  have eD : ∀ c, c ≠ m2.next → c ≠ m.next → c ≠ m9.next → mD.blocks c = m13.blocks c := fun c h1 h2 h3 => by
    rw [← hmD, Mem.endBlock_other _ h3, Mem.endBlock_other _ h2, Mem.endBlock_other _ h1]
  have nD : mD.next = m13.next := by rw [← hmD]; rfl
  have KD : ∀ c, c < m0.next + 23 → c ≠ pb → KeepsB m11 mD c := fun c hc ne =>
    ((KeepsB.keeps W12.keeps (by omega) fun _ _ _ e => by cases e; omega).trans
      (KeepsB.keeps W13.keeps (by omega) fun _ _ _ e => by cases e; exact ne)).trans
      (KeepsB.blk (eD c (by omega) (by omega) (by omega)))
  have K21' := K21.trans (KD _ (by omega) (by omega))
  have v5D : Val mD (F StringFn_2 L11 1 22) 5 (m0.next + 22) .ptr (.ptr (m0.next + 21) 0 0) :=
    (KD _ (by omega) (by omega)).val v5a rfl
  -- `live 17`, `text.size()`.
  obtain ⟨m17, k17, R17, v17, I17, K17, lt17⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k13) (fn := StringFn_2)
    (callee := sizeFn_4) (b := 1) (i := 22) (x := 17) (ty := u64) (U := .int x.length) I14 rfl
    (by rw [gL 17 (by omega)]; exact lx 17 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L11.set 17 mD.next) (b' := 1) (i' := 23) v5D (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_vs (spec_vs (.ptr (m0.next + 21) 0 0) p x.length)
    (fun m' I' e => ⟨I'.fresh, rfl, ((K21'.own own21).1.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega)), K21'.read]; exact rp21,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega)), K21'.read]; exact rn21⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 (by omega))
  generalize hL17 : L11.set 17 mD.next = L17 at R17 v17 I17
  have g17 : ∀ y, y ≠ 17 → L17[y]? = L11[y]? := fun y ne => by rw [← hL17, List.getElem?_set_ne (Ne.symm ne)]
  have hn17 : mD.next < m17.next := lt17
  have KP : KeepsB m13 m17 pb := (KeepsB.blk (eD pb (by omega) (by omega) (by omega))).trans
    (KeepsB.keepsO K17 (by omega) (by omega))
  -- `setInlineSize(size)`.
  have v0D : Val m17 (F StringFn_2 L17 1 24) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    TbcHeap.Flow.vmvO (L' := L17) (b' := 1) (i' := 24) ((KD _ (by omega) (by omega)).val (b' := 1) (i' := 22) v0a rfl)
      (g17 0 (by decide)) K17 (by omega) (by omega)
  have T17 := ownP I17
  obtain ⟨n18, r18, m18, hp18, ha18⟩ := call_rule (o := o) (s := St m17 k17 (F StringFn_2 L17 1 24))
    (spec_si pb off x.length) rfl rfl rfl (operands_cons v0D.operand (operands_cons v17.operand operands_nil)) found_si
    ⟨I17.fresh, rfl, T17.1, by rw [T17.2]; exact fit0, by omega⟩
  cases r18 with
  | trap => exact absurd hp18.1 (by omega)
  | unwind _ => exact hp18.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp18.elim
  | none =>
  obtain ⟨-, rNul, rTag, ownS, KK, freshS, deadS, nextS⟩ := hp18
  replace KK : KeepsOut m17.next m17 m18 [(.ptr pb (off + 8 + x.length) 0, 1), (.ptr pb (off + 31) 0, 1)]
    (fun _ => False) := KK
  obtain ⟨k18, hs18⟩ := ha18.ret_ex
  have I18 : Inv (SRs pb off) (fun _ => False) m0 m18 L17 :=
    I17.call (KK.weaken' (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      refine Or.inl ⟨_, List.mem_cons_self .., fun qb qoff qt e => ?_⟩
      rcases hr with rfl | rfl <;> cases e <;> exact ⟨off, 0, rfl, by omega, by omega⟩) fun _ h => h)
      deadS freshS nextS
  have st19 : P.step o { mem := m18, made := k18, stack := [F StringFn_2 L17 1 24], status := .ret none } =
      St m18 k18 (F StringFn_2 L17 1 25) := step_resume rfl
  have st20 : P.step o (St m18 k18 (F StringFn_2 L17 1 25)) =
      { mem := m18.release (F StringFn_2 L17 1 25), made := k18, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R : Reach P o (St m k (F StringFn_2 L 1 0))
      { mem := m18.release (F StringFn_2 L17 1 25), made := k18, stack := [], status := .ret none } :=
    ((((R11'.trans ⟨n12, hs12⟩).step (step_resume rfl)).trans ⟨n13, hs13⟩).step (step_resume rfl) |>.step st14 |>.step st15
      |>.step st16 |>.trans R17 |>.trans ⟨n18, hs18⟩ |>.step st19 |>.step st20)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I18.release (fr := F StringFn_2 L17 1 25) rfl
  have bF : (m18.release (F StringFn_2 L17 1 25)).blocks pb = m18.blocks pb :=
    release_low (fr := F StringFn_2 L17 1 25) I18.above plt
  have kS : ∀ j ty, j + ty.width ≤ 8 + x.length ∨ (8 + x.length + 1 ≤ j ∧ j + ty.width ≤ 23) →
      m18.read (.ptr pb (off + j) 0) ty = m17.read (.ptr pb (off + j) 0) ty := fun j ty hj =>
    KK.read pb _ 0 ty (by omega) id fun r hr pb' po pt e => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> cases e <;> simp only [MemTy.width] at hj ⊢ <;> omega
  -- The `String` it leaves.
  obtain ⟨s, hs, rep, hinl, -⟩ := (TbcDs.Str.ofText_rep maximum x).resolve_right fun h => by
    simp [maximum] at h; omega
  have heap : s.heap = false := hinl (by simp [TbcDs.Str.inline]; omega)
  have KQ := KC pb (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    (by omega)
  have q13 : m13.read (.ptr pb off 0) .ptr = some q := by
    rw [W13.keeps.read pb off 0 .ptr (by omega) fun _ _ _ e => by cases e; right; left; simp [MemTy.width],
      (KeepsB.keeps W12.keeps (by omega) fun _ _ _ e => by cases e; omega).read, KQ.read]
    exact hq
  have rqF : (m18.release (F StringFn_2 L17 1 25)).read (.ptr pb off 0) .ptr = some q := by
    rw [read_of_block_eq bF, show off = off + 0 by omega, kS 0 .ptr (Or.inl (by simp [MemTy.width])), ← show off = off + 0 by omega,
      KP.read]
    exact q13
  have TF : TextAt (m18.release (F StringFn_2 L17 1 25)) pb (off + 8) x := by
    refine ⟨fun i hi => ?_, ?_⟩
    · rw [read_of_block_eq bF, show off + 8 + i = off + (8 + i) by omega, kS (8 + i) i8 (Or.inl (by simp [MemTy.width]; omega)),
        ← show off + 8 + i = off + (8 + i) by omega, KP.read, bytes13 i hi, chars_eq hi]
    · rw [read_of_block_eq bF]; exact rNul
  have TS := ownP I18
  have SF : StrAt (m18.release (F StringFn_2 L17 1 25)) pb off s x :=
    ⟨rep, TO.2.1, ownS.of_block_eq bF, by rw [bF, TS.2]; exact fit0, ⟨q, rqF, aq⟩,
      Or.inl ⟨heap, TF, by rw [read_of_block_eq bF]; exact rTag⟩⟩
  have noAlive : ∀ b, m0.next ≤ b → ((m18.release (F StringFn_2 L17 1 25)).blocks b).alive = true →
      Owns (m18.release (F StringFn_2 L17 1 25)) pb off b := fun b le al => by rw [deadF b le] at al; cases al
  -- Inline, its bytes at `+8` are `char`s: it owns no block.
  have noOwn : ∀ hb, ¬Owns (m18.release (F StringFn_2 L17 1 25)) pb off hb := fun hb ow =>
    if h0 : x.length = 0 then read_ptr_of_read_i8 (by simpa [h0] using TF.2) ow
    else read_ptr_of_read_i8 (by simpa using TF.1 0 (by omega)) ow
  exact R.done (r := .ret none) ⟨rfl, rfl⟩
    ⟨⟨⟨s, hs, SF⟩, rqF, kF, fun hb ow => absurd ow (noOwn hb), noAlive, freshF, nextF⟩, fun _ _ _ he => by cases he⟩
/-- `rounded` of a size within the maximum is below `2^62`. -/
theorem rounded_lt {c r : Nat} (h : TbcDs.Str.rounded maximum c = .ok r) : c ≤ r ∧ r < 2 ^ 62 := by
  have ge := TbcDs.Str.rounded_ge h
  unfold TbcDs.Str.rounded at h
  split at h
  · cases h
  · rename_i hc; cases h; simp only [maximum] at hc; omega

set_option maxHeartbeats 16000000 in
/-- Block 2 of `String(memory, text)`: a text past 23 bytes, in storage of `roundedCapacity(size)`. -/
theorem ct_heap {P : Program} (found_vs : P.find sizeFn_4.name = some sizeFn_4)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (found_rc : P.find roundedCapacityFn.name = some roundedCapacityFn)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    (spec_rc : ∀ c, Triple P roundedCapacityFn (RoundedPre c) (RoundedPost c))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off : Nat} {q p : Value} {x : List Char} {vs0 : List Value}
    (I : Inv (SRs pb off) (fun _ => False) m0 m L)
    (v0 : Val m (F StringFn_2 L 2 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v5 : Val m (F StringFn_2 L 2 0) 5 (m0.next + 22) .ptr (.ptr (m0.next + 21) 0 0))
    (own21 : m.Own (m0.next + 21))
    (rp21 : m.read (.ptr (m0.next + 21) 0 0) .ptr = some p)
    (rn21 : m.read (.ptr (m0.next + 21) 8 0) u64 = some (.int x.length))
    (hq : m.read (.ptr pb off 0) .ptr = some q) (aq : MemTy.ptr.admits q = true)
    (lx : ∀ y, 18 ≤ y → y ≤ 20 → L[y]? = some (m0.next + y)) (mlo : m0.next + 24 ≤ m.next)
    (plt : pb < m0.next) (own0 : m0.Own pb) (fit0 : off + 32 ≤ (m0.blocks pb).size)
    (len : 23 < x.length) (lmax : x.length ≤ ptrdiffMax) (TO : TextOut m pb p x)
    (plo : ∀ b o tg, p = .ptr b o tg → x ≠ [] → b < m0.next) :
    Fin P o (St m k (F StringFn_2 L 2 0)) (fun r m' => CtorTextPost pb off q x m0 vs0 r m' ∧
      (TbcDs.Str.ofText maximum x ≠ .trap → Granted o r)) := by
  have hn := I.next
  have ownP : ∀ {m' : Mem} {L' : List Nat}, Inv (SRs pb off) (fun _ => False) m0 m' L' →
      m'.Own pb ∧ (m'.blocks pb).size = (m0.blocks pb).size :=
    fun I' => ⟨I'.keeps.owned pb plt id own0, (I'.keeps.root pb _ plt id own0.root).2.1⟩
  have hne : x ≠ [] := fun h => by subst h; simp at len
  -- `live 18`, `0`; `setInlineSize(0)`.
  obtain ⟨m1, R1, v18, I1, n1, e1⟩ := live_assign (P := P) (o := o) (k := k) (fn := StringFn_2) (b := 2) (i := 0)
    (x := 18) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I rfl (lx 18 (by decide) (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  generalize hL1 : L.set 18 m.next = L1 at R1 v18 I1
  have g1 : ∀ y, y ≠ 18 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m1.next = m.next + 1 := n1
  have v0a : Val m1 (F StringFn_2 L1 2 2) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have T1 := ownP I1
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m1 k (F StringFn_2 L1 2 2))
    (spec_si pb off 0) rfl rfl rfl (operands_cons v0a.operand (operands_cons v18.operand operands_nil)) found_si
    ⟨I1.fresh, rfl, T1.1, by rw [T1.2]; exact fit0, by decide⟩
  cases r2 with
  | trap => exact absurd hp2.1 (by omega)
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp2.elim
  | none =>
  obtain ⟨-, rNul, rTag, ownS, KK, freshS, deadS, nextS⟩ := hp2
  replace KK : KeepsOut m1.next m1 m2 [(.ptr pb (off + 8 + 0) 0, 1), (.ptr pb (off + 31) 0, 1)] (fun _ => False) := KK
  replace nextS : m1.next ≤ m2.next := nextS
  replace deadS : m2.DeadFrom m1.next := deadS
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv (SRs pb off) (fun _ => False) m0 m2 L1 :=
    I1.call (KK.weaken' (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      refine Or.inl ⟨_, List.mem_cons_self .., fun qb qoff qt e => ?_⟩
      rcases hr with rfl | rfl <;> cases e <;> exact ⟨off, 0, rfl, by omega, by omega⟩) fun _ h => h)
      deadS freshS nextS
  have hn2 := nextS
  have st3 : P.step o { mem := m2, made := k2, stack := [F StringFn_2 L1 2 2], status := .ret none } =
      St m2 k2 (F StringFn_2 L1 2 3) := step_resume rfl
  have kS : ∀ j ty, j + ty.width ≤ 8 ∨ (9 ≤ j ∧ j + ty.width ≤ 23) → m2.read (.ptr pb (off + j) 0) ty =
      m1.read (.ptr pb (off + j) 0) ty := fun j ty hj =>
    KK.read pb _ 0 ty (by omega) id fun r hr pb' po pt e => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> cases e <;> simp only [MemTy.width] at hj ⊢ <;> omega
  have q2 : m2.read (.ptr pb off 0) .ptr = some q := by
    rw [show off = off + 0 by omega, kS 0 .ptr (Or.inl (by simp [MemTy.width])), ← show off = off + 0 by omega,
      read_of_block_eq (e1 pb (by omega) (by omega))]; exact hq
  have apC : ∀ c, c ≠ pb → ∀ r ∈ [(Value.ptr pb (off + 8 + 0) 0, 1), (Value.ptr pb (off + 31) 0, 1)], Apart r.1 c :=
    fun c ne r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> exact fun _ _ _ e => by cases e; exact ne
  have KB2 : ∀ c, c < m.next → c ≠ pb → c ≠ m0.next + 18 → KeepsB m m2 c := fun c lt ne h18 =>
    (KeepsB.blk (e1 c h18 (by omega))).trans
      ⟨fun off' t ty => KK.read c off' t ty (by omega) id fun r hr pb' po pt e => Or.inl (apC c ne r hr pb' po pt e),
       fun o' => ⟨KK.owned c (by omega) id o', (KK.root c _ (by omega) id o'.root).2.1⟩,
       fun off' t cr => KK.can c off' t (by omega) id (apC c ne) cr⟩
  have K21 := KB2 (m0.next + 21) (by omega) (by omega) (by omega)
  have v5a : Val m2 (F StringFn_2 L1 2 3) 5 (m0.next + 22) .ptr (.ptr (m0.next + 21) 0 0) :=
    (KB2 _ (by omega) (by omega) (by omega)).val v5 (g1 5 (by decide))
  have v0b : Val m2 (F StringFn_2 L1 2 3) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    (KB2 _ (by omega) (by omega) (by omega)).val v0 (g1 0 (by decide))
  -- `live 19`, `text.size()`.
  obtain ⟨m3, k3, R3, v19, I3, K3, lt3⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k2) (fn := StringFn_2)
    (callee := sizeFn_4) (b := 2) (i := 3) (x := 19) (ty := u64) (U := .int x.length) I2 rfl
    (by rw [g1 19 (by decide)]; exact lx 19 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L1.set 19 m2.next) (b' := 2) (i' := 4) v5a (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_vs (spec_vs (.ptr (m0.next + 21) 0 0) p x.length)
    (fun m' I' e => ⟨I'.fresh, rfl, ((K21.own own21).1.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega)), K21.read]; exact rp21,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega)), K21.read]; exact rn21⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 (by unfold ptrdiffMax at lmax; omega))
  generalize hL3 : L1.set 19 m2.next = L3 at R3 v19 I3
  have g3 : ∀ y, y ≠ 19 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn3 : m2.next < m3.next := lt3
  -- `live 20`, `roundedCapacity(size)` into it.
  obtain ⟨m4, st4, sl20, I4, n4, e4, -⟩ := live_val (P := P) (o := o) (k := k3) (fn := StringFn_2) (b := 2) (i := 5)
    (ty := u64) I3 rfl (by rw [g3 20 (by decide), g1 20 (by decide)]; exact lx 20 (by decide) (by decide)) rfl
  generalize hL4 : L3.set 20 m3.next = L4 at st4 sl20 I4
  have g4 : ∀ y, y ≠ 20 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn4 : m4.next = m3.next + 1 := n4
  have v19' : Val m4 (F StringFn_2 L4 2 6) 19 m2.next u64 (.int x.length) := vmv v19 (g4 19 (by decide)) (e4 _ (by omega) (by omega))
  have R4 : Reach P o (St m k (F StringFn_2 L 2 0)) (St m4 k3 (F StringFn_2 L4 2 6)) :=
    (((R1.trans ⟨n2, hs2⟩).step st3).trans R3).step st4
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := o) (s := St m4 k3 (F StringFn_2 L4 2 6)) (spec_rc x.length) rfl rfl rfl
    (operands_cons v19'.operand operands_nil) found_rc ⟨I4.fresh, rfl, by unfold ptrdiffMax at lmax; omega⟩
  have ofT : ∀ c, TbcDs.Str.rounded maximum x.length = c →
      TbcDs.Str.ofText maximum x = (do let cap ← c; TbcDs.Str.empty.reallocate cap x) := fun c hc => by
    unfold TbcDs.Str.ofText; rw [ite_eq_right (by simp [TbcDs.Str.inline]; omega), hc]
  cases r5 with
  | trap => exact hp5.elim
  | unwind e =>
    -- Past the maximum: `std::bad_array_new_length`.
    obtain ⟨he, hr, U5⟩ := hp5
    replace U5 : Untouched m4 m5 := U5
    have hs5 := ha5.unwind_eq
    rw [unwindInto_out rfl] at hs5
    have I5 : Inv (SRs pb off) (fun _ => False) m0 m5 L4 :=
      I4.call (KeepsOut.of_eq fun b lt => U5.low b lt) U5.gone U5.fresh U5.next
    obtain ⟨kF, freshF, deadF, nextF⟩ := I5.release (fr := F StringFn_2 L4 2 6) rfl
    have tr : TbcDs.Str.ofText maximum x = .trap := by rw [ofT _ hr]; rfl
    exact (R4.trans ⟨n5, hs5⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inl ⟨he, tr⟩, kF, freshF, deadF, nextF⟩, fun h => absurd tr h⟩
  | ret rv =>
  cases rv with
  | none => exact hp5.elim
  | some w5 =>
  obtain ⟨cap, hcap, rfl, U5⟩ := hp5
  replace U5 : Untouched m4 m5 := U5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  obtain ⟨cge, clt⟩ := rounded_lt hcap
  obtain ⟨m6, hw6, v20, o6, n6, f6, a6⟩ := (sl20.of_block_eq (U5.low _ (by omega))).store (v := .int cap)
    (holds64 (by omega))
  have st6 : P.step o { mem := m5, made := k5, stack := [F StringFn_2 L4 2 6], status := .ret (some (.int cap)) } =
      St m6 k5 (F StringFn_2 L4 2 7) := step_resume_some rfl hw6
  have I5 : Inv (SRs pb off) (fun _ => False) m0 m5 L4 :=
    I4.call (KeepsOut.of_eq fun b lt => U5.low b lt) U5.gone U5.fresh U5.next
  have hn5 := U5.next
  have I6 : Inv (SRs pb off) (fun _ => False) m0 m6 L4 :=
    I5.local_ (fun c lt => o6 c (by omega)) (f6 I5.fresh) a6 (by omega)
  -- What `reallocate` sees.
  have K6 : ∀ c, c < m2.next → c ≠ m0.next + 19 → c ≠ m0.next + 20 → KeepsB m2 m6 c := fun c lt h19 h20 =>
    (((KeepsB.keepsO K3 lt h19).trans (KeepsB.blk (e4 c h20 (by omega)))).trans
      (KeepsB.blk (U5.low c (by omega)))).trans (KeepsB.blk (o6 c (by omega)))
  have KP := K6 pb (by omega) (by omega) (by omega)
  have K21' := K21.trans (K6 (m0.next + 21) (by omega) (by omega) (by omega))
  have v0c : Val m6 (F StringFn_2 L4 2 7) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    (K6 _ (by omega) (by omega) (by omega)).val v0b (by rw [g4 0 (by decide), g3 0 (by decide)])
  have v5c : Val m6 (F StringFn_2 L4 2 7) 5 (m0.next + 22) .ptr (.ptr (m0.next + 21) 0 0) :=
    (K6 _ (by omega) (by omega) (by omega)).val v5a (by rw [g4 5 (by decide), g3 5 (by decide)])
  have own21' := (K21'.own own21).1
  have nul6 : m6.read (.ptr pb (off + 8) 0) i8 = some (.int 0) := by rw [KP.read]; simpa using rNul
  have S6 : StrAt m6 pb off TbcDs.Str.empty [] :=
    ⟨TbcDs.Str.empty_rep, (fun _ h => by cases h), (KP.own ownS).1, by rw [(KP.own ownS).2, (ownP I2).2]; exact fit0,
      ⟨q, by rw [KP.read]; exact q2, aq⟩, Or.inl ⟨rfl, ⟨(fun i h => by cases h), by simpa using nul6⟩,
        by rw [KP.read]; simpa using rTag⟩⟩
  have noOwn : ∀ hb, ¬Owns m6 pb off hb := fun hb ow => read_ptr_of_read_i8 nul6 ow
  have TF : TextFrom m6 pb off p x := by
    refine ⟨TO.1, TO.2.1, ?_⟩
    rcases TO.2.2 with h0 | ⟨sb, so, stg, rfl, can, fit, rd, ne⟩
    · exact Or.inl h0
    have slt := plo sb so stg rfl hne
    have KS := (KB2 sb (by omega) ne (by omega)).trans (K6 sb (by omega) (by omega) (by omega))
    have rd' : ∀ i (h : i < x.length), m6.read (.ptr sb (so + i) stg) i8 = some (.int (sbyte x[i])) := fun i hi => by
      rw [KS.read]; exact rd i hi
    refine Or.inr ⟨sb, so, stg, rfl, KS.can _ _ can, ?_, rd', ne, fun hb ow => absurd ow (noOwn hb)⟩
    have := (Mem.read_bounds (rd' (x.length - 1) (by omega))).2
    simp [MemTy.width] at this; omega
  obtain ⟨n7, r7, m7, ⟨hp7, granted⟩, ha7⟩ := call_rule_oracle (o := o) (s := St m6 k5 (F StringFn_2 L4 2 7))
    (spec_re pb off TbcDs.Str.empty [] cap p x) rfl rfl rfl
    (operands_cons v0c.operand (operands_cons v20.next.operand (operands_cons
      (TbcHeap.Flow.op_at v5c own21' (by rw [K21'.read]; exact rp21))
      (operands_cons (TbcHeap.Flow.op_at v5c own21' (by rw [K21'.read]; exact rn21)) operands_nil)))) found_re
    ⟨⟨I6.fresh, rfl, S6⟩, by simp; omega, clt, TF.any⟩
  have R6 : Reach P o (St m k (F StringFn_2 L 2 0)) (St m6 k5 (F StringFn_2 L4 2 7)) :=
    (R4.trans ⟨n5, hs5⟩).step st6
  obtain ⟨s', hre, -⟩ := TbcDs.Str.reallocate_rep TbcDs.Str.empty_rep x (cap := cap) (by simp; omega)
  have hof : TbcDs.Str.ofText maximum x = .ok s' := by rw [ofT _ hcap]; exact hre
  cases r7 with
  | trap => exact hp7.elim
  | unwind e =>
    obtain ⟨he, -, ka, fr7, dd7, nx7⟩ := hp7
    have hs7 := ha7.unwind_eq
    rw [unwindInto_out rfl] at hs7
    have I7 : Inv (SRs pb off) (fun _ => False) m0 m7 L4 := I6.call (KeepsOut.of_all ka) dd7 fr7 nx7
    obtain ⟨kF, freshF, deadF, nextF⟩ := I7.release (fr := F StringFn_2 L4 2 7) rfl
    exact (R6.trans ⟨n7, hs7⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inr ⟨he, len, by rw [hof]; nofun⟩, kF, freshF, deadF, nextF⟩, fun _ => granted⟩
  | ret rv =>
  cases rv with
  | some _ => exact hp7.elim
  | none =>
  obtain ⟨s'', hb, hre', S7, ow7, le7, -, mem7, RW⟩ := hp7
  replace RW : Rewrites pb off m6 m7 := RW
  replace le7 : m6.next ≤ hb := le7
  replace mem7 : m7.read (.ptr pb off 0) .ptr = m6.read (.ptr pb off 0) .ptr := mem7
  rw [hre] at hre'
  cases hre'
  obtain ⟨k7, hs7⟩ := ha7.ret_ex
  have st8 : P.step o { mem := m7, made := k7, stack := [F StringFn_2 L4 2 7], status := .ret none } =
      St m7 k7 (F StringFn_2 L4 2 8) := step_resume rfl
  have st9 : P.step o (St m7 k7 (F StringFn_2 L4 2 8)) =
      { mem := m7.release (F StringFn_2 L4 2 8), made := k7, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R9 := ((R6.trans ⟨n7, hs7⟩).step st8).step st9
  have hn6 := I6.next
  have rel : ∀ b, (b < m0.next ∨ m6.next ≤ b) → (m7.release (F StringFn_2 L4 2 8)).blocks b = m7.blocks b := fun b hb =>
    Mem.release_other _ (F StringFn_2 L4 2 8) fun hm => by have := I6.above b hm; have := I6.below b hm; omega
  have plt' : pb < m0.next := plt
  refine R9.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨⟨s', hof, ?_⟩, ?_, ?_, fun b ow => ?_, ?_, (RW.fresh).release _, ?_⟩,
    fun _ _ _ e => by cases e⟩
  · refine strBlocks (by simpa using S7) (rel pb (Or.inl plt)) fun b ow => rel b (Or.inr ?_)
    unfold Owns at ow ow7; rw [ow7] at ow; cases ow; exact le7
  · rw [read_of_block_eq (rel pb (Or.inl plt)), mem7, KP.read, q2]
  · exact (I6.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := fun _ => False) (by simp) (by simp)).trans
      ((RW.keeps.mono I6.next).weaken (by simp) fun b o' => noOwn b o') |>.trans
      (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
  · unfold Owns at ow ow7; rw [read_of_block_eq (rel pb (Or.inl plt)), ow7] at ow; cases ow; omega
  · intro b le alv
    by_cases hm : b ∈ L4
    · rw [Mem.release_local _ (F StringFn_2 L4 2 8) hm] at alv; cases alv
    · rw [Mem.release_other _ (F StringFn_2 L4 2 8) hm] at alv
      by_cases lt : b < m6.next
      · exfalso
        cases hm2 : (m6.blocks b).alive with
        | true => exact hm (I6.conf b le hm2)
        | false => rw [RW.keeps.dead b lt hm2] at alv; cases alv
      · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact RW.new b (by omega) alv
  · simp only [Mem.release_next]; have := RW.next; omega

theorem TextOut.keepsB {m m' : Mem} {pb : Nat} {p : Value} {x : List Char} (h : TextOut m pb p x)
    (k : ∀ b o tg, p = .ptr b o tg → x ≠ [] → KeepsB m m' b) : TextOut m' pb p x := by
  refine ⟨h.1, h.2.1, ?_⟩
  rcases h.2.2 with h0 | ⟨b, o, tg, rfl, can, fit, rd, ne⟩
  · exact Or.inl h0
  · by_cases h0 : x = []
    · exact Or.inl h0
    have K := k b o tg rfl h0
    have rd' : ∀ i (hi : i < x.length), m'.read (.ptr b (o + i) tg) i8 = some (.int (sbyte x[i])) := fun i hi => by
      rw [K.read]; exact rd i hi
    refine Or.inr ⟨b, o, tg, rfl, K.can _ _ can, ?_, rd', ne⟩
    have := (Mem.read_bounds (rd' (x.length - 1) (by have := List.length_pos_iff.2 h0; omega))).2
    simp [MemTy.width] at this; have := List.length_pos_iff.2 h0; omega

set_option maxHeartbeats 16000000 in
/-- `String(memory, text)`: the `String` of `TbcDs`'s `ofText`, inline or in storage of `roundedCapacity(size)`. -/
theorem ctorText_oracle (P : Program) (found_vs : P.find sizeFn_4.name = some sizeFn_4)
    (found_vm : P.find viewMutFn_3.name = some viewMutFn_3) (found_sp : P.find spanFn.name = some spanFn)
    (found_sv : P.find spanFn_2.name = some spanFn_2) (found_cs : P.find copyShortFn.name = some copyShortFn)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (found_rc : P.find roundedCapacityFn.name = some roundedCapacityFn)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_vm : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sp : ∀ r a p, Triple P spanFn (Span24Pre r a p) (SpanCtorPost r p 24))
    (spec_sv : ∀ r v p n, Triple P spanFn_2 (SpanViewPre r v p n) (SpanCtorPost r p n))
    (spec_cs : ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    (spec_rc : ∀ c, Triple P roundedCapacityFn (RoundedPre c) (RoundedPost c))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r)) :
    ∀ pb off q p x, TripleO P StringFn_2 (CtorTextPre pb off q p x)
      (fun o m vs r m' => CtorTextPost pb off q x m vs r m' ∧ (TbcDs.Str.ofText maximum x ≠ .trap → Granted o r)) := by
  intro pb off q p x orc m vs k ⟨fresh, hvs, own0, fit0, aq, lmax, TO, gd, gs⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := own0.1; rw [fresh pb le] at this; cases this
  have plo : ∀ b o tg, p = .ptr b o tg → x ≠ [] → b < m.next := fun b o tg e h0 => by
    rcases TO.2.2 with h | ⟨b', o', tg', e', can, -⟩
    · exact absurd h h0
    · subst e'; cases e; exact fresh.lt_of_canRead can
  have llt : x.length < 2 ^ 64 := by unfold ptrdiffMax at lmax; omega
  have acc : StringFn_2.accepts [.ptr pb off 0, q, p, .int x.length] = true := by
    simp only [Func.accepts, StringFn_2, List.zip_cons_cons, List.zip_nil_right, List.all_cons, List.all_nil, aq, TO.1]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals StringFn_2.locals [.ptr pb off 0, q, p, .int x.length]).1
  let L0 := (entry StringFn_2 m).locals
  have nE : mE.next = m.next + 21 := by rw [enter_next]; rfl
  have gE : mE.globals = m.globals := TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  have v0 : Val mE (F StringFn_2 L0 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE (F StringFn_2 L0 0 0) 1 (m.next + 1) .ptr q := enter_param rfl rfl aq
  have v2 : Val mE (F StringFn_2 L0 0 0) 2 (m.next + 2) .ptr p := enter_param rfl rfl TO.1
  have v3 : Val mE (F StringFn_2 L0 0 0) 3 (m.next + 3) u64 (.int x.length) := enter_param rfl rfl
  have I0 : Inv (SRs pb off) (fun _ => False) m mE L0 := Inv.enter fresh
  have lE : ∀ y, y < 21 → L0[y]? = some (m.next + y) := fun y hy => by
    show (List.range' m.next 21)[y]? = some (m.next + y)
    rw [List.getElem?_range' hy]; simp
  have st0 : StringFn_2.call m [.ptr pb off 0, q, p, .int x.length] k = St mE k (F StringFn_2 L0 0 0) := enter_call k acc
  -- `live 4`, the view; `live 5`, `&4`.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := StringFn_2) (b := 0) (i := 0)
    I0 rfl (lE 4 (by decide)) rfl
  generalize hL1 : L0.set 4 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 4 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l14 : L1[4]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self (by show 4 < (List.range' m.next 21).length; simp)
  obtain ⟨m2, R2, v5, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := StringFn_2) (b := 0) (i := 1)
    (x := 5) (ty := .ptr) (rv := .use (.addr 4)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 5 (by decide)]; exact lE 5 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 5 m1.next)[4]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l14]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 5 m1.next = L2 at R2 v5 I2
  have g2 : ∀ y, y ≠ 5 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m1.next = mE.next + 1 := n1
  have hn2 : m2.next = m1.next + 1 := n2
  -- `view.data_ = data`, `view.size_ = size`.
  obtain ⟨m3, st3, hs3, rd3, ow3, ot3⟩ := assign_at (P := P) (o := orc) (k := k) (fn := StringFn_2) (b := 0) (i := 3)
    (off := 0) (ty := .ptr) (v := p) rfl v5 (own1.of_block_eq (e2 _ (by omega) (by omega)))
    (by rw [e2 _ (by omega) (by omega), size1]; decide)
    (rvalue_use (vmv v2 (by rw [g2 2 (by decide), g1 2 (by decide)])
      (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) TO.1
  have n3 : m3.next = m2.next := store_next hs3
  have I3 : Inv (SRs pb off) (fun _ => False) m m3 L2 :=
    I2.local_ (fun c lt => ot3 c (by omega)) (I2.fresh.store hs3) (alive_store hs3) (by omega)
  have v5' : Val m3 (F StringFn_2 L2 0 4) 5 m1.next .ptr (.ptr mE.next 0 0) := vmv v5 rfl (ot3 _ (by omega))
  obtain ⟨m4, st4, hs4, rd4, ow4, ot4⟩ := assign_at (P := P) (o := orc) (k := k) (fn := StringFn_2) (b := 0) (i := 4)
    (off := 8) (ty := u64) (v := .int x.length) rfl v5' ow3
    (by rw [store_size hs3, e2 _ (by omega) (by omega), size1]; decide)
    (rvalue_use (vmv v3 (by rw [g2 3 (by decide), g1 3 (by decide)])
      (by rw [ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) (holds64 llt)
  have n4 : m4.next = m3.next := store_next hs4
  have I4 : Inv (SRs pb off) (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => ot4 c (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  have rp4 : m4.read (.ptr mE.next 0 0) .ptr = some p := by
    rw [read_store_disjoint hs4 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; simp [MemTy.width])]; exact rd3
  -- `memory_ = &memory`.
  have ownP4 : m4.Own pb := (I4.keeps.owned pb plt id own0)
  have v0' : Val m4 (F StringFn_2 L2 0 5) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g2 0 (by decide), g1 0 (by decide)])
      (by rw [ot4 _ (by omega), ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  obtain ⟨m5, st5, hs5, rd5, ow5, ot5⟩ := assign_at (P := P) (o := orc) (k := k) (fn := StringFn_2) (b := 0) (i := 5)
    (off := 0) (ty := .ptr) (v := q) rfl v0' ownP4
    (by rw [(I4.keeps.root pb _ plt id own0.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use (vmv v1 (by rw [g2 1 (by decide), g1 1 (by decide)])
      (by rw [ot4 _ (by omega), ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) aq
  have n5 : m5.next = m4.next := store_next hs5
  have I5 : Inv (SRs pb off) (fun _ => False) m m5 L2 :=
    I4.store hs5 (List.mem_singleton_self _) (fun _ _ _ _ _ _ e1 e2 => by
      cases e1; cases e2; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have hb4 : mE.next = m.next + 21 := nE
  have hb5 : m1.next = m.next + 22 := by omega
  have v5'' : Val m5 (F StringFn_2 L2 0 6) 5 m1.next .ptr (.ptr mE.next 0 0) := vmv v5' rfl (by rw [ot5 _ (by omega), ot4 _ (by omega)])
  have own5 : m5.Own mE.next := ow4.of_block_eq (ot5 _ (by omega))
  have rp5 : m5.read (.ptr mE.next 0 0) .ptr = some p := by rw [read_of_block_eq (ot5 _ (by omega))]; exact rp4
  have rn5 : m5.read (.ptr mE.next 8 0) u64 = some (.int x.length) := by rw [read_of_block_eq (ot5 _ (by omega))]; exact rd4
  -- `live 6`, `text.size()`.
  obtain ⟨m6, k6, R6, v6, I6, K6, lt6⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k) (fn := StringFn_2)
    (callee := sizeFn_4) (b := 0) (i := 6) (x := 6) (ty := u64) (U := .int x.length) I5 rfl
    (by rw [g2 6 (by decide), g1 6 (by decide)]; exact lE 6 (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L2.set 6 m5.next) (b' := 0) (i' := 7) v5'' (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_vs (spec_vs (.ptr mE.next 0 0) p x.length)
    (fun m' I' e => ⟨I'.fresh, rfl, (own5.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp5,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact rn5⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, ld⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 llt)
  generalize hL6 : L2.set 6 m5.next = L6 at R6 v6 I6
  have g6 : ∀ y, y ≠ 6 → L6[y]? = L2[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have hn6 : m5.next < m6.next := lt6
  -- `live 7`, `size <= 23`.
  obtain ⟨m7, R7, v7, I7, n7, e7⟩ := live_assign (P := P) (o := orc) (k := k6) (fn := StringFn_2) (b := 0) (i := 8)
    (x := 7) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 6)) (.const 23))
    (v := .int (if x.length ≤ 23 then 1 else 0)) I6 rfl
    (by rw [g6 7 (by decide), g2 7 (by decide), g1 7 (by decide)]; exact lE 7 (by decide)) rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L6.set 7 m6.next) (b' := 0) (i' := 9) v6 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (int_const 23) (le_eval (b := 23) llt (by decide)))
    (by split <;> rfl)
  generalize hL7 : L6.set 7 m6.next = L7 at R7 v7 I7
  have g7 : ∀ y, y ≠ 7 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have KZ : ∀ c, c < m5.next → c ≠ m.next + 6 → c ≠ m.next + 7 → KeepsB m5 m7 c := fun c lt h6 h7 =>
    (KeepsB.keepsO K6 lt h6).trans (KeepsB.blk (e7 c h7 (by omega)))
  have KE : ∀ c, c < m.next → c ≠ pb → KeepsB m m7 c := fun c lt ne =>
    ((((((KeepsB.blk (enter_low lt)).trans (KeepsB.blk (e1 c (by omega) (by omega)))).trans
      (KeepsB.blk (e2 c (by omega) (by omega)))).trans (KeepsB.blk (ot3 c (by omega)))).trans
      (KeepsB.blk (ot4 c (by omega)))).trans (KeepsB.blk (ot5 c ne))).trans (KZ c (by omega) (by omega) (by omega))
  have TO7 : TextOut m7 pb p x := TO.keepsB fun b o tg e h0 => KE b (plo b o tg e h0) (by
    rcases TO.2.2 with h | ⟨b', o', tg', e', -, -, -, ne⟩
    · exact absurd h h0
    · rw [e'] at e; cases e; exact ne)
  have R7' : Reach P orc (StringFn_2.call m [.ptr pb off 0, q, p, .int x.length] k) (St m7 k6 (F StringFn_2 L7 0 10)) := by
    rw [st0]; exact (((((((Reach.one st1).trans R2).step st3).step st4).step st5).trans R6).trans R7)
  have gl7 : m7.globals = m.globals := (Flow.Reach.globals R7').trans (by rw [st0]; exact gE)
  have KZ0 := KZ (m.next + 0) (by omega) (by omega) (by omega)
  have KZ21 := KZ mE.next (by omega) (by omega) (by omega)
  have KZ22 := KZ m1.next (by omega) (by omega) (by omega)
  have KZp := KZ pb (by omega) (by omega) (by omega)
  have v0s : ∀ bb, Val m7 (F StringFn_2 L7 bb 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := fun bb =>
    KZ0.val (vmv (L' := L2) (b' := 0) (i' := 6) v0' rfl (ot5 _ (by omega)))
      (by rw [g7 0 (by decide), g6 0 (by decide)])
  have v5s : ∀ bb, Val m7 (F StringFn_2 L7 bb 0) 5 (m.next + 22) .ptr (.ptr (m.next + 21) 0 0) := fun bb => by
    have := KZ22.val (b' := bb) (i' := 0) v5'' (by rw [g7 5 (by decide), g6 5 (by decide)]); rwa [hb4, hb5] at this
  have own21 : m7.Own (m.next + 21) := by rw [← hb4]; exact (KZ21.own own5).1
  have rp21 : m7.read (.ptr (m.next + 21) 0 0) .ptr = some p := by rw [← hb4, KZ21.read]; exact rp5
  have rn21 : m7.read (.ptr (m.next + 21) 8 0) u64 = some (.int x.length) := by rw [← hb4, KZ21.read]; exact rn5
  have hq7 : m7.read (.ptr pb off 0) .ptr = some q := by rw [KZp.read]; exact rd5
  have lX : ∀ y, 8 ≤ y → y ≤ 20 → L7[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g7 y (by omega), g6 y (by omega), g2 y (by omega), g1 y (by omega)]; exact lE y (by omega)
  have mlo : m.next + 24 ≤ m7.next := by have := I7.next; omega
  by_cases hl : x.length ≤ 23
  · have v7' : Val m7 (F StringFn_2 L7 0 10) 7 m6.next bool (.int 1) := by rwa [ite_eq_left hl] at v7
    have st8 : P.step orc (St m7 k6 (F StringFn_2 L7 0 10)) = St m7 k6 (F StringFn_2 L7 1 0) := step_branch' rfl v7'.int
    exact (R7'.step st8).fin (ct_inline found_vs found_vm found_sp found_sv found_cs found_si spec_vs spec_vm spec_sp
      spec_sv spec_cs spec_si I7 (v0s 1) (v5s 1) own21 rp21 rn21 hq7 aq (fun y h1 h2 => lX y h1 (by omega)) mlo plt own0
      fit0 hl TO7 plo (by obtain ⟨g, h⟩ := gd; exact ⟨g, by rw [gl7]; exact h⟩)
      (by obtain ⟨g, h⟩ := gs; exact ⟨g, by rw [gl7]; exact h⟩))
  · have v7' : Val m7 (F StringFn_2 L7 0 10) 7 m6.next bool (.int 0) := by rwa [ite_eq_right hl] at v7
    have st8 : P.step orc (St m7 k6 (F StringFn_2 L7 0 10)) = St m7 k6 (F StringFn_2 L7 2 0) := step_branch' rfl v7'.int
    exact (R7'.step st8).fin (ct_heap found_vs found_si found_rc found_re spec_vs spec_si spec_rc spec_re I7 (v0s 2)
      (v5s 2) own21 rp21 rn21 hq7 aq (fun y h1 h2 => lX y (by omega) h2) mlo plt own0 fit0 (by omega) lmax TO7 plo)

theorem sfound_ctor :
    program.find sizeFn_4.name = some sizeFn_4 ∧ program.find viewMutFn_3.name = some viewMutFn_3 ∧
      program.find spanFn.name = some spanFn ∧ program.find spanFn_2.name = some spanFn_2 ∧
      program.find copyShortFn.name = some copyShortFn ∧ program.find setInlineSizeFn.name = some setInlineSizeFn ∧
      program.find roundedCapacityFn.name = some roundedCapacityFn ∧
      program.find reallocateFn_2.name = some reallocateFn_2 := by
  decide +kernel

/-- `String(memory, text)` in `TbcHeap.Lowered.DsInt.program`. -/
theorem ctorText_program_oracle (pb off : Nat) (q p : Value) (x : List Char) :
    TripleO program StringFn_2 (CtorTextPre pb off q p x)
      (fun o m vs r m' => CtorTextPost pb off q x m vs r m' ∧ (TbcDs.Str.ofText maximum x ≠ .trap → Granted o r)) :=
  have f := sfound_ctor
  ctorText_oracle program f.1 f.2.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1 f.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2
    (viewSize_correct program) (arrViewMut_correct program found_spanFn_4) span24_program spanView_program
    copyShort_program setInline_program rounded_program reallocate_program_oracle pb off q p x

theorem ctorText_program (pb off : Nat) (q p : Value) (x : List Char) :
    Triple program StringFn_2 (CtorTextPre pb off q p x) (CtorTextPost pb off q x) :=
  (ctorText_program_oracle pb off q p x).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `String(memory, text)` returns where `TbcDs`'s `ofText` does not
trap. -/
theorem ctorText_grants (pb off : Nat) (q p : Value) (x : List Char) {o : Oracle} (hg : Grants o)
    (ok : TbcDs.Str.ofText maximum x ≠ .trap) {m : Mem} {vs : List Value} (k : Nat) (h : CtorTextPre pb off q p x m vs) :
    ∃ n w, (program.run o n (StringFn_2.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := ctorText_program_oracle pb off q p x o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind y, _, _, gr => exact absurd rfl (gr ok hg y)

/-- `String(memory, text)` never reaches undefined behavior, at any fuel. -/
theorem ctorText_not_ub {pb off : Nat} {q p : Value} {x : List Char} {m : Mem} {vs : List Value}
    (h : CtorTextPre pb off q p x m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (StringFn_2.call m vs k)).status ≠ .ub :=
  (ctorText_program pb off q p x).no_ub orc k h
end Ctor

end TbcHeap.Lowered.StringAppend
