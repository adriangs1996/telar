import TbcHeap.VecInt

/-!
# `Vec<int>::reallocate`, against `TbcDs.Vec.reserve`'s storage

The growth step `reserve` and `push` share: fresh storage from `allocate`, the values copied by
`relocate`, the old storage freed, or `allocate`'s exception with the `Vec` as it was.
-/

namespace TbcHeap.Lowered.VecInt

open TbcHeap.Flow (wrap64)

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free allocate_correct deallocate_correct Fits ptr_width Mem.Root.canWrite)
open TbcHeap.Lowered.OptionInt (i32_width bool_width OptMut Disjoint)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-- Arithmetic on block numbers, through the `next` of the memories `live` makes. -/
local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

theorem le_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .le ⟨64, false⟩ a b = .ok (if a ≤ b then 1 else 0) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  by_cases h : a ≤ b
  · rw [ite_eq_left (by omega), ite_eq_left h]
  · rw [ite_eq_right (by omega), ite_eq_right h]

/-- A call whose writes lie in blocks from `N` on keeps everything below. -/
theorem KeepsOut.of_away {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {p : Value} {n : Nat}
    (k : Keeps N m m' p n) (hp : ∀ pb off t, p = .ptr pb off t → N ≤ pb) : KeepsOut N m m' rs own :=
  KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away k hp

/-- A frame from `m` whose call allocated `hb`, loading below: it keeps `hb` alive with its locals. -/
theorem Inv.allocV {m m1 m2 : Mem} {l : List Nat} {n : Nat} {hb : Nat}
    (h : Inv [] (fun _ => False) m m1 l) (al : AllocV m1 m2 n (.ptr hb 0 0)) :
    Inv [] (fun _ => False) m m2 (hb :: l) ∧ m1.next ≤ hb ∧ hb < m2.next ∧ m2.blocks hb = Blk.fresh .heap n ∧ hb ∉ l := by
  obtain ⟨hb', le, e, blk, dead⟩ := al.result
  cases e
  have hblt : hb < m2.next := Nat.lt_of_not_le fun h' => by have := al.fresh hb h'; rw [blk] at this; cases this
  refine ⟨⟨al.fresh, fun b le' alv => ?_, h.keeps.trans (KeepsOut.of_all (fun p n => (al.keeps p n).mono h.next)),
    by have := h.next; have := al.next; omega, fun b hb'' => ?_, fun b hb'' => ?_⟩, le, hblt, blk,
    fun hm => by have := h.below hb hm; omega⟩
  · by_cases lt : b < m1.next
    · cases hm : (m1.blocks b).alive with
      | true => exact List.mem_cons_of_mem _ (h.conf b le' hm)
      | false => rw [(al.keeps .null 0).dead b lt hm] at alv; cases alv
    · by_cases e : b = hb
      · exact e ▸ List.mem_cons_self
      · rw [dead b (by omega) e] at alv; cases alv
  · rcases List.mem_cons.1 hb'' with rfl | hl
    · have := h.next; omega
    · exact h.above b hl
  · rcases List.mem_cons.1 hb'' with rfl | hl
    · exact hblt
    · have := h.below b hl; have := al.next; omega

/-! ## `reallocate` -/

/-- The storage `reallocate(count)` leaves: the same slots, `count` of them. -/
def grownRaw (v : TbcDs.Vec Int) (c : Nat) : TbcDs.Raw Int := { cap := c, slot := v.raw.slot }

/-- What `reallocate(count)` needs: a fresh memory, `this` designating a `Vec`, and a count no smaller
than its size, a `std::size_t`. -/
def ReallocPre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int c] ∧ VecAt m pb off v l ∧ v.size ≤ c ∧ c < 2 ^ 64

/-- On a return, the `Vec` holds its values in storage of `count` of them, its allocator as it was; its
old storage freed; nothing else below the call changed but its 32 bytes; the only block alive from
`m.next` on its new storage. On an exception, `std::bad_array_new_length` when `count`'s bytes pass
`PTRDIFF_MAX`, `std::bad_alloc` when `malloc` gives null, the `Vec` as it was and nothing
allocated. It never traps. -/
def ReallocPost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => c ≤ maxCount ∧ VecAt m' pb off { raw := grownRaw v c, size := v.size } l ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b) ∧ (∀ b, Owns m' pb off b → m.next ≤ b) ∧
      m.next ≤ m'.next
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ maxCount < c) ∨ (e = "std::bad_alloc" ∧ c ≤ maxCount)) ∧
      VecAt m' pb off v l ∧ KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 3200000 in
/-- `reallocate(count)`'s triple, and under an oracle that `Grants` it throws only past the maximum count. -/
theorem realloc_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    TripleO P reallocateFn (ReallocPre pb off v l c)
      (fun o m vs r m' => ReallocPost pb off v l c m vs r m' ∧ (c ≤ maxCount → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, sc, cl⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨q, rq, adq⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  have acc : reallocateFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, reallocateFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals reallocateFn.locals [.ptr pb off 0, .int c]).1
  let fr := entry reallocateFn m
  have nextE : mE.next = m.next + 8 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have rdI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → ∀ o ty,
      m'.read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty :=
    fun m' l' I o ty => I.keeps.read pb _ 0 ty plt id (by simp)
  have rootI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → m'.Root pb n :=
    fun m' l' I => I.keeps.root pb n plt id root
  -- `live 2`, `size_ <= capacity` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, reallocateFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, reallocateFn]) h2 (by simp [fr, reallocateFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) u64 (.int c) := v1.live (by decide) (by nx) (by nx)
  obtain ⟨m1a, op1, hl1, -, nx1, -, -⟩ := operand_field v01.loc v01.own v01.read ((rootI _ _ I1).canRead off)
    (by rw [rdI _ _ I1]; exact h.size)
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := ((live_slot h2 (by simp [fr, reallocateFn]) :
    Slot m1 fr1 2 mE.next bool).of_load hl1).store (v := .int 1) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, reallocateFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .le) (ty := ⟨64, false⟩) (int_of_operand op1) (v11.of_load hl1).int
        (by rw [le_eval (by omega) cl, ite_eq_left sc])) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (I1.load hl1).local_ (fun b lt => o2 b (by nx)) (f2 (I1.load hl1).fresh) a2 (by nx)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr1.next.jump 2], status := .running } :=
    step_branch' (yes := 2) (no := 1) (by simp [fr, reallocateFn]) v22.next.int
  -- `live 3`, `allocate(capacity)` into it.
  let fr3 := fr1.next.jump 2
  have h3 : fr3.locals[3]? = some (m.next + 3) := by simp [fr3, fr1, fr, reallocateFn]
  have step4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr3) (m := m2) (ty := .ptr)
    (by simp [fr3, fr1, fr, reallocateFn]) h3 (by simp [fr3, fr1, fr, reallocateFn])
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have e_m3 : m3.next = m2.next + 1 := by simp [m3]
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 3 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr4.locals := I2.live h3 _
  have v03 : Val m3 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v01.of_load hl1).of_block_eq (o2 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)
  have v13 : Val m3 fr4 1 (m.next + 1) u64 (.int c) :=
    (((v11.of_load hl1).of_block_eq (o2 _ (by nx))).next.jump _).live (by decide) (by nx) (by nx)
  have ev3 : m3.operands fr4 [.copy (.var 0), .copy (.var 1)] = .ok (m3, [.ptr pb off 0, .int c]) := by
    simp only [Mem.operands, v03.operand, v13.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n4, r4, m4, ⟨hp4, granted⟩, ha4⟩ := call_rule_oracle (o := orc)
    (s := { mem := m3, made := k, stack := [fr4], status := .running })
    (dest := some (.var 3)) (valloc_oracle P nf found_a2 pb off c) rfl rfl
    (by simp [fr4, fr3, fr1, fr, reallocateFn, allocateFn]) ev3 found_a
    ⟨I3.fresh, rfl, ⟨n, rootI _ _ I3, by omega⟩, ⟨q, by rw [← Nat.add_zero off, rdI _ _ I3, Nat.add_zero]; exact rq, adq⟩, cl⟩
  have hrun : ∀ j, P.run orc (4 + (n4 + j)) (reallocateFn.call m [.ptr pb off 0, .int c] k) =
      P.run orc j (P.run orc n4 { mem := m3, made := k, stack := [fr4], status := .running }) := by
    intro j; rw [enter_call k acc, show 4 + (n4 + j) = 1 + (3 + (n4 + j)) by omega, run_add, run_one, step1, run_add,
      run_three, step2, step3, step4, run_add]
  cases r4 with
  | trap => exact hp4.elim
  | unwind e =>
    -- The allocation threw: it unwinds out of `reallocate`.
    obtain ⟨he, ld⟩ := hp4
    have hs4 := ha4.unwind_eq
    have hU : P.run orc (4 + (n4 + 0)) (reallocateFn.call m [.ptr pb off 0, .int c] k) =
        { mem := m4.release fr4, made := (P.run orc n4 { mem := m3, made := k, stack := [fr4], status := .running }).made,
          stack := [], status := .unwind e } := by
      rw [hrun, run_zero, hs4, unwindInto_out (by simp [fr4, fr3, fr1, fr, reallocateFn])]
    refine ⟨_, .unwind e, by rw [hU]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hU]
    have I4 : Inv [] (fun _ => False) m m4 fr4.locals :=
      I3.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
    obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fr4) rfl
    exact ⟨⟨he, h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, granted⟩
  | ret rv4 =>
  cases rv4 with
  | none => exact hp4.elim
  | some w4 =>
  obtain ⟨cm, al⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  obtain ⟨hbN, -, rfl, -, -⟩ := al.result
  obtain ⟨I4, leN, ltN, blkN, hnN⟩ := Inv.allocV I3 al
  have n4' : m3.next ≤ m4.next := al.next
  have kA : KeepsAll m3.next m3 m4 := al.keeps
  obtain ⟨m5, hw5, v35, o5, n5, f5, a5⟩ := (((live_slot h3 (by simp [fr3, fr1, fr, reallocateFn]) :
    Slot m3 fr4 3 m2.next .ptr).of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False) al.keeps) (by nx) id)).store
      (v := .ptr hbN 0 0) rfl
  have stepR4 : P.step orc { mem := m4, made := k4, stack := [fr4], status := .ret (some (.ptr hbN 0 0)) } =
      { mem := m5, made := k4, stack := [fr4.next], status := .running } :=
    step_resume_some (g := allocateFn.name) (args := [.copy (.var 0), .copy (.var 1)])
      (by simp [fr4, fr3, fr1, fr, reallocateFn, allocateFn]) hw5
  have I5 : Inv [] (fun _ => False) m m5 (hbN :: fr4.locals) :=
    I4.local_ (fun b lt => o5 b (by nx)) (f5 I4.fresh) a5 (by nx)
  have v04 : Val m4 fr4 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    v03.of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False) al.keeps) (by nx) id (by simp)
  have v14 : Val m4 fr4 1 (m.next + 1) u64 (.int c) :=
    v13.of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False) al.keeps) (by nx) id (by simp)
  have v05 : Val m5 fr4.next 0 (m.next + 0) .ptr (.ptr pb off 0) := (v04.of_block_eq (o5 _ (by nx))).next
  have v15 : Val m5 fr4.next 1 (m.next + 1) u64 (.int c) := (v14.of_block_eq (o5 _ (by nx))).next
  have bN5 : m5.blocks hbN = Blk.fresh .heap (4 * c) := by rw [o5 _ (by nx), blkN]
  -- `live 4`, `items_` into it.
  let fr5 := fr4.next
  have h4 : fr5.locals[4]? = some (m.next + 4) := by simp [fr5, fr4, fr3, fr1, fr, reallocateFn]
  have step6 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr5) (m := m5) (ty := .ptr)
    (by simp [fr5, fr4, fr3, fr1, fr, reallocateFn]) h4 (by simp [fr5, fr4, fr3, fr1, fr, reallocateFn])
  let m6 := (m5.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have e_m6 : m6.next = m5.next + 1 := by simp [m6]
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 4 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 (hbN :: fr6.locals) := I5.live (x := 5) h4 _
  have v06 : Val m6 fr6 0 (m.next + 0) .ptr (.ptr pb off 0) := v05.live (by decide) (by nx) (by nx)
  have adit : MemTy.ptr.admits it = true := by rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -⟩ <;> rfl
  obtain ⟨m6a, op6, hl6, -, nx6, -, oth6⟩ := operand_field v06.loc v06.own v06.read ((rootI _ _ I6).canRead off)
    (by rw [rdI _ _ I6]; exact ri)
  obtain ⟨m7, hw7, v47, o7, n7, f7, a7⟩ := ((live_slot h4 (by simp [fr5, fr4, fr3, fr1, fr, reallocateFn]) :
    Slot m6 fr6 4 m5.next .ptr).of_load hl6).store (v := it) adit
  have step7 : P.step orc { mem := m6, made := k4, stack := [fr6], status := .running } =
      { mem := m7, made := k4, stack := [fr6.next], status := .running } :=
    step_stmt (by simp [fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) (by simp) (exec_assign (rvalue_use op6) hw7)
  have I7 : Inv [] (fun _ => False) m m7 (hbN :: fr6.locals) :=
    (I6.load hl6).local_ (fun b lt => o7 b (by nx)) (f7 (I6.load hl6).fresh) a7 (by nx)
  -- `live 5`, `size_` into it.
  let fr7 := fr6.next
  have h5 : fr7.locals[5]? = some (m.next + 5) := by simp [fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]
  have step8 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr7) (m := m7) (ty := u64)
    (by simp [fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) h5 (by simp [fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn])
  let m8 := (m7.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  have e_m8 : m8.next = m7.next + 1 := by simp [m8]
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 5 m7.next }.next
  have I8 : Inv [] (fun _ => False) m m8 (hbN :: fr8.locals) := I7.live (x := 6) h5 _
  have v08 : Val m8 fr8 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v06.of_load hl6).of_block_eq (o7 _ (by nx))).next).live (by decide) (by nx) (by nx)
  obtain ⟨m8a, op8, hl8, -, nx8, -, oth8⟩ := operand_field v08.loc v08.own v08.read ((rootI _ _ I8).canRead off)
    (by rw [rdI _ _ I8]; exact h.size)
  obtain ⟨m9, hw9, v59, o9, n9, f9, a9⟩ := ((live_slot h5 (by simp [fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) :
    Slot m8 fr8 5 m7.next u64).of_load hl8).store (v := .int v.size) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step9 : P.step orc { mem := m8, made := k4, stack := [fr8], status := .running } =
      { mem := m9, made := k4, stack := [fr8.next], status := .running } :=
    step_stmt (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) (by simp) (exec_assign (rvalue_use op8) hw9)
  have I9 : Inv [] (fun _ => False) m m9 (hbN :: fr8.locals) :=
    (I8.load hl8).local_ (fun b lt => o9 b (by nx)) (f9 (I8.load hl8).fresh) a9 (by nx)
  -- `live 6`, `tbc::raw(storage)` into it.
  let fr9 := fr8.next
  have h6 : fr9.locals[6]? = some (m.next + 6) := by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]
  have step10 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr9) (m := m9) (ty := .ptr)
    (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) h6
    (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn])
  let m10 := (m9.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have e_m10 : m10.next = m9.next + 1 := by simp [m10]
  let fr10 : Frame := { fr9 with locals := fr9.locals.set 6 m9.next }.next
  have I10 : Inv [] (fun _ => False) m m10 (hbN :: fr10.locals) := I9.live (x := 7) h6 _
  have v310 : Val m10 fr10 3 m2.next .ptr (.ptr hbN 0 0) :=
    ((((((v35.next.live (by decide) (by nx) (by nx)).of_load hl6).of_block_eq (o7 _ (by nx))).next.live (by decide) (by nx)
      (by nx)).of_load hl8).of_block_eq (o9 _ (by nx))).next.live (by decide) (by nx) (by nx)
  have ev10 : m10.operands fr10 [.copy (.var 3)] = .ok (m10, [.ptr hbN 0 0]) := by
    simp only [Mem.operands, v310.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := call_rule (o := orc)
    (s := { mem := m10, made := k4, stack := [fr10], status := .running }) (dest := some (.var 6))
    (raw_correct P (.ptr hbN 0 0)) rfl rfl (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, rawFn])
    ev10 found_r ⟨I10.fresh, rfl, rfl⟩
  cases r11 with
  | trap => exact hp11.elim
  | unwind _ => exact hp11.elim
  | ret rv11 =>
  cases rv11 with
  | none => exact hp11.elim
  | some w11 =>
  obtain ⟨rfl, un11⟩ := hp11
  obtain ⟨k11, hs11⟩ := ha11.ret_ex
  have n11' : m10.next ≤ m11.next := un11.next
  have I11 : Inv [] (fun _ => False) m m11 (hbN :: fr10.locals) :=
    I10.call (KeepsOut.of_eq un11.low) un11.gone un11.fresh un11.next
  obtain ⟨m12, hw12, v612, o12, n12, f12, a12⟩ := ((live_slot h6 (by
    simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) : Slot m10 fr10 6 m9.next .ptr).of_block_eq
      (un11.low _ (by nx))).store (v := .ptr hbN 0 0) rfl
  have stepR11 : P.step orc { mem := m11, made := k11, stack := [fr10], status := .ret (some (.ptr hbN 0 0)) } =
      { mem := m12, made := k11, stack := [fr10.next], status := .running } :=
    step_resume_some (g := rawFn.name) (args := [.copy (.var 3)])
      (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, rawFn]) hw12
  have I12 : Inv [] (fun _ => False) m m12 (hbN :: fr10.locals) :=
    I11.local_ (fun b lt => o12 b (by nx)) (f12 I11.fresh) a12 (by nx)
  -- The new block, as `allocate` gave it, up to here.
  have bN12 : m12.blocks hbN = Blk.fresh .heap (4 * c) := by
    rw [o12 _ (by nx), un11.low _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o9 _ (by nx),
      oth8 _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o7 _ (by nx), oth6 _ (by nx),
      Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), bN5]
  have ownN12 : m12.Own hbN := ⟨by rw [bN12]; rfl, by rw [bN12]; rfl⟩
  -- `relocate(items_, size_, storage)`.
  let fr12 := fr10.next
  have v412 : Val m12 fr12 4 m5.next .ptr it :=
    ((((((v47.next.live (by decide) (by nx) (by nx)).of_load hl8).of_block_eq (o9 _ (by nx))).next.live (by decide) (by nx)
      (by nx)).of_block_eq (un11.low _ (by nx))).of_block_eq (o12 _ (by nx))).next
  have v512 : Val m12 fr12 5 m7.next u64 (.int v.size) :=
    (((v59.next.live (by decide) (by nx) (by nx)).of_block_eq (un11.low _ (by nx))).of_block_eq (o12 _ (by nx))).next
  have ev12 : m12.operands fr12 [.copy (.var 4), .copy (.var 5), .copy (.var 6)] =
      .ok (m12, [it, .int v.size, .ptr hbN 0 0]) := by
    have v6' : Val m12 fr12 6 m9.next .ptr (.ptr hbN 0 0) := v612.next
    simp only [Mem.operands, v412.operand, v512.operand, v6'.operand, Res.ok_bind, Res.pure_eq]
  have preR : RelocPre it (.ptr hbN 0 0) v.size m12 [it, .int v.size, .ptr hbN 0 0] := by
    refine ⟨I12.fresh, rfl, adit, rfl, by omega, fun pos => ?_⟩
    rcases hi with ⟨rfl, c0⟩ | ⟨hbO, rfl, ne, ha⟩
    · omega
    · have ha12 : HeapArr m12 hbO v.raw := ha.of_keepsOut I12.keeps (ha.lt fresh) id (by simp)
      have hON : hbO ≠ hbN := by have := ha.lt fresh; omega
      exact ⟨hbO, 0, 0, hbN, 0, 0, rfl, rfl, hON, ha12.own.root.canRead 0, Mem.Root.canWrite ownN12.root 0,
        by rw [ha12.size]; omega, by rw [bN12]; show 0 + 4 * v.size ≤ 4 * c; omega⟩
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc)
    (s := { mem := m12, made := k11, stack := [fr12], status := .running }) (dest := none)
    (reloc_correct P nm it (.ptr hbN 0 0) v.size) rfl rfl
    (by simp [fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, relocateFn]) ev12 found_l preR
  cases r13 with
  | trap => exact hp13.elim
  | unwind _ => exact hp13.elim
  | ret rv13 =>
  cases rv13 with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  obtain ⟨cp13, kr13, wr13, fresh13, dead13, next13⟩ := hp13
  have kr13' : Keeps m.next m12 m13 (.ptr hbN 0 0) (4 * v.size) := kr13.mono (by nx)
  have I13 : Inv [] (fun _ => False) m m13 (hbN :: fr10.locals) :=
    I12.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away kr13' fun _ _ _ e => by cases e; nx)
      (fun b lt d => kr13.dead b lt d) dead13 fresh13 next13
  have stepR13 : P.step orc { mem := m13, made := k13, stack := [fr12], status := .ret none } =
      { mem := m13, made := k13, stack := [fr12.next], status := .running } :=
    step_resume (g := relocateFn.name) (args := [.copy (.var 4), .copy (.var 5), .copy (.var 6)])
      (by simp [fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, relocateFn])
  have haN13 : HeapArr m13 hbN (grownRaw v c) := by
    refine ⟨kr13.own hbN (by nx) ownN12, by rw [kr13.kind hbN (by nx), bN12]; rfl,
      by rw [(kr13.root hbN _ (by nx) ownN12.root).2.1, bN12]; rfl, fun i x lt hx => ?_⟩
    have hx' : v.raw.slot i = some x := hx
    have il : i < v.size := by
      rcases Nat.lt_or_ge i v.size with h' | h'
      · exact h'
      · rw [h.rep.slot_ge h'] at hx'; cases hx'
    rcases hi with ⟨rfl, c0⟩ | ⟨hbO, rfl, ne, ha⟩
    · omega
    · have ha12 : HeapArr m12 hbO v.raw := ha.of_keepsOut I12.keeps (ha.lt fresh) id (by simp)
      obtain ⟨rx, ax⟩ := ha12.slot i x (by omega) hx'
      refine ⟨?_, ax⟩
      have := cp13 hbO 0 0 hbN 0 0 rfl rfl (4 * i) i32 (by rw [i32_width]; omega)
      simp only [Nat.zero_add] at this
      rw [this]; exact rx
  -- `deallocate(items_, capacity_)`.
  let fr13 := fr12.next
  have v013 : Val m13 fr13 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((((((((v06.of_load hl6).of_block_eq (o7 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_load hl8).of_block_eq
      (o9 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq (un11.low _ (by nx))).of_block_eq
        (o12 _ (by nx))).next.of_keeps kr13 (by nx) (fun _ _ _ e => by cases e; nx)).next
  obtain ⟨m13a, opA, hlA, -, nxA, -, othA⟩ := operand_field v013.loc v013.own v013.read ((rootI _ _ I13).canRead off)
    (by rw [rdI _ _ I13]; exact ri)
  obtain ⟨m13b, opB, hlB, -, nxB, -, othB⟩ := operand_field (v013.of_load hlA).loc (v013.of_load hlA).own
    (v013.of_load hlA).read ((rootI _ _ (I13.load hlA)).canRead off) (by rw [rdI _ _ (I13.load hlA)]; exact h.cap)
  have ev13 : m13.operands fr13 [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)] =
      .ok (m13b, [.ptr pb off 0, it, .int v.raw.cap]) := by
    simp only [Mem.operands, v013.operand, opA, opB, Res.ok_bind, Res.pure_eq]
  have IB : Inv [] (fun _ => False) m m13b (hbN :: fr10.locals) := (I13.load hlA).load hlB
  have preD : DeallocPre pb off it v.raw.cap m13b [.ptr pb off 0, it, .int v.raw.cap] := by
    refine ⟨IB.fresh, rfl, ⟨n, rootI _ _ IB, by omega⟩, ⟨q, by rw [← Nat.add_zero off, rdI _ _ IB, Nat.add_zero]; exact rq,
      adq⟩, by omega, ?_, ?_⟩
    · rcases hi with ⟨rfl, -⟩ | ⟨hbO, rfl, ne, ha⟩
      · exact Or.inl rfl
      · have haB : HeapArr m13b hbO v.raw := ha.of_keepsOut IB.keeps (ha.lt fresh) id (by simp)
        exact Or.inr ⟨hbO, 0, rfl, haB.heap, Mem.Root.canWrite haB.own.root 0⟩
    · intro hb t e
      rcases hi with ⟨rfl, -⟩ | ⟨hbO, rfl, ne, ha⟩
      · cases e
      · cases e; exact ne
  obtain ⟨n14, r14, m14, hp14, ha14⟩ := call_rule (o := orc)
    (s := { mem := m13, made := k13, stack := [fr13], status := .running }) (dest := none)
    (dealloc_correct P nfr found_f2 pb off it v.raw.cap) rfl rfl
    (by simp [fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, deallocateFn]) ev13 found_d preD
  cases r14 with
  | trap => exact hp14.elim
  | unwind _ => exact hp14.elim
  | ret rv14 =>
  cases rv14 with
  | some _ => exact hp14.elim
  | none =>
  obtain ⟨k14, hs14⟩ := ha14.ret_ex
  obtain ⟨kd14, freed14, fresh14, dead14, next14⟩ := hp14
  have gone_owns : ∀ b, Gone it b → Owns m pb off b := fun b g => by
    obtain ⟨o', t, e⟩ := g
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, -⟩
    · cases e
    · cases e; exact ri
  have I14 : Inv [] (Owns m pb off) m m14 (hbN :: fr10.locals) :=
    (IB.weaken (by simp) (by simp)).call (kd14.weaken (by simp) gone_owns) dead14 fresh14 next14
  have stepR14 : P.step orc { mem := m14, made := k14, stack := [fr13], status := .ret none } =
      { mem := m14, made := k14, stack := [fr13.next], status := .running } :=
    step_resume (g := deallocateFn.name) (args := [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)])
      (by simp [fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, deallocateFn])
  have nGone : ¬Gone it hbN := fun ⟨_, _, e⟩ => by
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, ha⟩
    · cases e
    · cases e; have := ha.lt fresh; omega
  have haN14 : HeapArr m14 hbN (grownRaw v c) :=
    ((haN13.of_eq (Mem.Own.load_eq haN13.own hlA)).of_eq (Mem.Own.load_eq (haN13.of_eq (Mem.Own.load_eq haN13.own hlA)).own
      hlB)).of_keepsOut kd14 (by nx) nGone (by simp)
  have n14' : m13b.next ≤ m14.next := next14
  -- `live 7`, `tbc::raw(storage)` into it.
  let fr14 := fr13.next
  have h7 : fr14.locals[7]? = some (m.next + 7) := by simp [fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr,
    reallocateFn]
  have step15 := step_live (P := P) (o := orc) (k := k14) (more := []) (fr := fr14) (m := m14) (ty := .ptr)
    (by simp [fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) h7
    (by simp [fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn])
  let m15 := (m14.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have e_m15 : m15.next = m14.next + 1 := by simp [m15]
  let fr15 : Frame := { fr14 with locals := fr14.locals.set 7 m14.next }.next
  have I15 : Inv [] (Owns m pb off) m m15 (hbN :: fr15.locals) := I14.live (x := 8) h7 _
  have ngl : ∀ b, m.next ≤ b → ¬Gone it b := fun b le g => by
    obtain ⟨_, _, e⟩ := g
    rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, ha⟩
    · cases e
    · cases e; have := ha.lt fresh; omega
  have tr : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, m.next ≤ bx → bx < m12.next → bx ≠ hbN →
      Val m12 fr12 x bx ty w → Val m14 fr14 x bx ty w := fun le lt ne vx =>
    (((vx.of_keeps kr13 lt fun _ _ _ e => by cases e; exact ne).next.of_load hlA).of_load hlB).of_keepsOut kd14
      (by nx) (ngl _ le) (by simp) |>.next
  have v314 : Val m14 fr14 3 m2.next .ptr (.ptr hbN 0 0) :=
    tr (by nx) (by nx) (by nx) ((v310.of_block_eq (un11.low _ (by nx))).of_block_eq (o12 _ (by nx))).next
  have v014 : Val m14 fr14 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    ((v013.of_load hlA).of_load hlB).of_keepsOut kd14 (by nx) (ngl _ (by nx)) (by simp) |>.next
  have v114 : Val m14 fr14 1 (m.next + 1) u64 (.int c) :=
    tr (by nx) (by nx) (by nx) ((((((((((v15.live (by decide) (by nx) (by nx)).of_load hl6).of_block_eq (o7 _ (by nx))).next.live
      (by decide) (by nx) (by nx)).of_load hl8).of_block_eq (o9 _ (by nx))).next.live (by decide) (by nx) (by nx)).of_block_eq
        (un11.low _ (by nx))).of_block_eq (o12 _ (by nx))).next)
  have v315 : Val m15 fr15 3 m2.next .ptr (.ptr hbN 0 0) := v314.live (by decide) (by nx) (by nx)
  have v015 : Val m15 fr15 0 (m.next + 0) .ptr (.ptr pb off 0) := v014.live (by decide) (by nx) (by nx)
  have v115 : Val m15 fr15 1 (m.next + 1) u64 (.int c) := v114.live (by decide) (by nx) (by nx)
  have ev15 : m15.operands fr15 [.copy (.var 3)] = .ok (m15, [.ptr hbN 0 0]) := by
    simp only [Mem.operands, v315.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n16, r16, m16, hp16, ha16⟩ := call_rule (o := orc)
    (s := { mem := m15, made := k14, stack := [fr15], status := .running }) (dest := some (.var 7))
    (raw_correct P (.ptr hbN 0 0)) rfl rfl
    (by simp [fr15, fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, rawFn]) ev15 found_r
    ⟨I15.fresh, rfl, rfl⟩
  cases r16 with
  | trap => exact hp16.elim
  | unwind _ => exact hp16.elim
  | ret rv16 =>
  cases rv16 with
  | none => exact hp16.elim
  | some w16 =>
  obtain ⟨rfl, un16⟩ := hp16
  obtain ⟨k16, hs16⟩ := ha16.ret_ex
  have n16' : m15.next ≤ m16.next := un16.next
  have I16 : Inv [] (Owns m pb off) m m16 (hbN :: fr15.locals) :=
    I15.call (KeepsOut.of_eq un16.low) un16.gone un16.fresh un16.next
  obtain ⟨m17, hw17, v717, o17, n17, f17, a17⟩ := ((live_slot h7 (by
    simp [fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn]) :
      Slot m15 fr15 7 m14.next .ptr).of_block_eq (un16.low _ (by nx))).store (v := .ptr hbN 0 0) rfl
  have stepR16 : P.step orc { mem := m16, made := k16, stack := [fr15], status := .ret (some (.ptr hbN 0 0)) } =
      { mem := m17, made := k16, stack := [fr15.next], status := .running } :=
    step_resume_some (g := rawFn.name) (args := [.copy (.var 3)])
      (by simp [fr15, fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn, rawFn]) hw17
  have I17 : Inv [] (Owns m pb off) m m17 (hbN :: fr15.locals) :=
    I16.local_ (fun b lt => o17 b (by nx)) (f17 I16.fresh) a17 (by nx)
  -- `items_ = storage`, `capacity_ = capacity`.
  let fr17 := fr15.next
  have v017 : Val m17 fr17 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    ((v015.of_block_eq (un16.low _ (by nx))).of_block_eq (o17 _ (by nx))).next
  have v117 : Val m17 fr17 1 (m.next + 1) u64 (.int c) :=
    ((v115.of_block_eq (un16.low _ (by nx))).of_block_eq (o17 _ (by nx))).next
  have root17 : m17.Root pb n := I17.keeps.root pb n plt (fun o => (h.owns_ne o).1 rfl) root
  obtain ⟨m18, hw18, hs18, rd18, root18, n18, o18⟩ := field_store (k := 8) (ty := .ptr) (v := .ptr hbN 0 0) v017 root17
    (by simp [MemTy.width]; omega) rfl
  have step18 : P.step orc { mem := m17, made := k16, stack := [fr17], status := .running } =
      { mem := m18, made := k16, stack := [fr17.next], status := .running } :=
    step_stmt (by simp [fr17, fr15, fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn])
      (by simp) (exec_assign (rvalue_use v717.next.operand) hw18)
  have I18 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m18 (hbN :: fr15.locals) :=
    (I17.weaken (by simp) (by simp)).store (p := .ptr pb off 0) (n := 32) hs18 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨m19, hw19, hs19, rd19, root19, n19, o19⟩ := field_store (k := 24) (ty := u64) (v := .int c)
    ((v017.of_block_eq (o18 _ (by nx))).next) root18 (by simp [u64_width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step19 : P.step orc { mem := m18, made := k16, stack := [fr17.next], status := .running } =
      { mem := m19, made := k16, stack := [fr17.next.next], status := .running } :=
    step_stmt (by simp [fr17, fr15, fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn])
      (by simp) (exec_assign (rvalue_use ((v117.of_block_eq (o18 _ (by nx))).next).operand) hw19)
  have I19 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m19 (hbN :: fr15.locals) :=
    I18.store (p := .ptr pb off 0) (n := 32) hs19 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have stepE : P.step orc { mem := m19, made := k16, stack := [fr17.next.next], status := .running } =
      { mem := m19.release fr17.next.next, made := k16, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr17, fr15, fr14, fr13, fr12, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, reallocateFn])
  have hR : P.run orc (4 + (n4 + (1 + (1 + (1 + (1 + (1 + (1 + (n11 + (1 + (n13 + (1 + (n14 + (1 + (1 + (n16 +
      (1 + (1 + (1 + 1))))))))))))))))))) (reallocateFn.call m [.ptr pb off 0, .int c] k) =
      { mem := m19.release fr17.next.next, made := k16, stack := [], status := .ret none } := by
    rw [hrun, hs4, run_add, run_one, stepR4, run_add, run_one, step6, run_add, run_one, step7, run_add, run_one, step8,
      run_add, run_one, step9, run_add, run_one, step10, run_add, hs11, run_add, run_one, stepR11, run_add, hs13, run_add,
      run_one, stepR13, run_add, hs14, run_add, run_one, stepR14, run_add, run_one, step15, run_add, hs16, run_add, run_one,
      stepR16, run_add, run_one, step18, run_two, step19, stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  have hnF : hbN ∉ fr15.locals :=
    Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set hnN (by nx)) (by nx)) (by nx)) (by nx)
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I19.release_but (fr := fr17.next.next) rfl hnF
  have aboveF : ∀ b ∈ fr17.next.next.locals, m.next ≤ b := fun b hb => I19.above b (List.mem_cons_of_mem _ hb)
  have relpb : (m19.release fr17.next.next).blocks pb = m19.blocks pb := release_low aboveF plt
  have rd17 : ∀ o ty, m17.read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty := fun o ty =>
    I17.keeps.read pb _ 0 ty plt (fun ow => (h.owns_ne ow).1 rfl) (by simp)
  have rdF : ∀ o ty, o + ty.width ≤ 8 ∨ 16 ≤ o ∧ o + ty.width ≤ 24 →
      (m19.release fr17.next.next).read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty := by
    intro o ty ho
    have := ty.width_pos
    rw [read_of_block_eq relpb, read_store_disjoint hs19 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), read_store_disjoint hs18 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [ptr_width]; omega), rd17]
  have bN19 : m19.blocks hbN = m14.blocks hbN := by
    rw [o19 _ (by nx), o18 _ (by nx), o17 _ (by nx), un16.low _ (by nx), Mem.alloc_other _ _ (by nx),
      Mem.endBlock_other _ (by nx)]
  have haF : HeapArr (m19.release fr17.next.next) hbN (grownRaw v c) := haN14.of_eq (bF.trans bN19)
  have r8F : (m19.release fr17.next.next).read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbN 0 0) := by
    rw [read_of_block_eq relpb, read_store_disjoint hs19 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; simp only [u64_width, ptr_width]; omega)]
    exact rd18
  refine ⟨⟨cm, ⟨⟨h.rep.1, by simp [grownRaw]; omega, h.rep.2.2⟩, ⟨n, Mem.Root.of_block_eq relpb root19, fits⟩,
    ⟨q, by have := rdF 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; rw [this]; exact rq, adq⟩,
    ⟨.ptr hbN 0 0, r8F, Or.inr ⟨hbN, rfl, by nx, haF⟩⟩, by rw [rdF 16 u64 (by simp [u64_width])]; exact h.size,
    by rw [read_of_block_eq relpb]; exact rd19, by simpa [grownRaw] using al.small⟩,
    by have := rdF 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; exact this, kF.weaken (by simp) (by simp),
    fun hb ow => ?_, freshF, fun b le alv => ?_, fun b ow => ?_, nextF⟩, fun _ _ _ e => by cases e⟩
  · have g : Gone it hb := by rw [ow] at ri; cases ri; exact ⟨0, 0, rfl⟩
    have f14 := freed14 hb g
    have ⟨ne, ha⟩ := h.owns_ne ow
    have hlt := ha.lt fresh
    rw [release_low (fr := fr17.next.next) aboveF hlt, o19 _ ne, o18 _ ne, o17 _ (by nx), un16.low _ (by nx),
      Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
    exact f14
  · by_cases e : b = hbN
    · subst e; exact r8F
    · rw [deadF b le e] at alv; cases alv
  · have : Owns (m19.release fr17.next.next) pb off hbN := r8F
    unfold Owns at ow this
    rw [this] at ow
    cases ow
    nx

theorem realloc_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    Triple P reallocateFn (ReallocPre pb off v l c) (ReallocPost pb off v l c) :=
  (realloc_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d pb off v l c).triple
    fun _ _ _ _ _ h => h.1

end TbcHeap.Lowered.VecInt

namespace TbcHeap.Lowered.VecInt

open TbcHeap.Flow (wrap64)

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free allocate_correct deallocate_correct Fits ptr_width Mem.Root.canWrite)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

/-! ## `reserve` -/

/-- The model's `reserve` past the capacity is the storage `reallocate` leaves. -/
theorem reserve_grown {v : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) {c : Nat} (lt : v.raw.cap < c) :
    v.reserve c = .ok { raw := grownRaw v c, size := v.size } := by
  unfold TbcDs.Vec.reserve
  rw [ite_eq_right (by omega)]
  obtain ⟨src', dst', he, -, hc, hd, -⟩ := TbcDs.relocate_ok v.size v.raw (TbcDs.Raw.fresh c) 0 0
    (fun k hk => ⟨by have := h.2.1; omega, h.slot_lt (by omega)⟩) (fun k hk => ⟨by simp [TbcDs.Raw.fresh]; have := h.2.1; omega, rfl⟩)
  rw [he]
  have : dst' = grownRaw v c := by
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

/-- What `reserve(count)` and `truncate(count)` need: a fresh memory, `this` designating a `Vec`, and a
`std::size_t`. -/
def ReservePre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int c] ∧ VecAt m pb off v l ∧ c < 2 ^ 64

/-- On a return, the `Vec` is modeled by what `Vec.reserve` gives, holding the same list, its allocator as
it was; past the capacity, its old storage freed and its new storage a block from `m.next` on; nothing
else below the call changed but its 32 bytes; the only block alive from `m.next` on its storage. Within
the capacity it only loads, so its storage is the block it was and nothing is allocated: a pointer into
it stays valid. On an exception, past the capacity: as `reallocate`'s. It never traps. -/
def ReservePost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ v', v.reserve c = .ok v' ∧ VecAt m' pb off v' l ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (v.raw.cap < c → ∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
      (v.raw.cap < c → ∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧ (c ≤ v.raw.cap → Loads m m') ∧
      m'.Fresh ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b) ∧ m.next ≤ m'.next
  | .unwind e, m' => v.raw.cap < c ∧
      ((e = "std::bad_array_new_length" ∧ maxCount < c) ∨ (e = "std::bad_alloc" ∧ c ≤ maxCount)) ∧
      VecAt m' pb off v l ∧ KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

end TbcHeap.Lowered.VecInt
