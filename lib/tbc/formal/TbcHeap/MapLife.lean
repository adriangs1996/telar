import TbcHeap.Flow
import TbcHeap.MapUpdate

/-!
# A `ds::Map`'s construction and destruction

The constructor leaves the empty map, whose control bytes are the global `empty_group`'s; `deallocate`
frees the storage of a `Map` that has one, `release` and the destructor free it and leave the `Map`'s
fields as the empty map's.
-/

namespace TbcHeap.Lowered.MapInt

open TbcHeap.Flow

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `entriesOffset` and `blockBytes` -/

/-- `entriesOffset(mask)`: `(controlBytes(mask) + alignof(Entry) - 1) & ~(alignof(Entry) - 1)`, on `std::size_t`. -/
def entriesOffsetW (c : Nat) : Nat := (((c + 8) % 2 ^ 64 + 4) % 2 ^ 64 + 2 ^ 64 - 1) % 2 ^ 64 &&& 18446744073709551612

/-- `blockBytes(mask)`: `entriesOffset(mask) + mask * sizeof(Entry)`, on `std::size_t`. -/
def blockBytesW (c : Nat) : Nat := (entriesOffsetW c + c * 8 % 2 ^ 64) % 2 ^ 64

theorem entriesOffsetW_lt (c : Nat) : entriesOffsetW c < 2 ^ 64 := Nat.and_lt_two_pow _ (by decide)

theorem blockBytesW_lt (c : Nat) : blockBytesW c < 2 ^ 64 := Nat.mod_lt _ (by decide)

theorem life_add64 {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .add ⟨64, false⟩ a b = .ok (((a + b) % 2 ^ 64 : Nat) : Int) := by
  simp only [TbcCore.BinOp.eval, wrap64 ha, wrap64 hb]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1 <;> omega

theorem life_finds :
    program.find controlBytesFn.name = some controlBytesFn ∧ program.find entriesOffsetFn.name = some entriesOffsetFn ∧
      program.find blockBytesFn.name = some blockBytesFn ∧
      program.find deallocateFn_2.name = some TbcHeap.Lowered.DsInt.deallocateFn_2 ∧ program.find "free" = none := by
  decide +kernel

set_option maxHeartbeats 1600000 in
theorem life_entriesOffset_correct (c : Nat) (hc : c < 2 ^ 64) :
    Triple program entriesOffsetFn (ArgsPre [.int c]) (RetPost (.int (entriesOffsetW c))) := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  have acc : entriesOffsetFn.accepts [.int c] = true := by
    simp [Func.accepts, entriesOffsetFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals entriesOffsetFn.locals [.int c]).1
  let fr := entry entriesOffsetFn m
  have nE : mE.next = N + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int c) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`; `controlBytes(mask)` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have c8 : (c + 8) % 2 ^ 64 < 2 ^ 64 := Nat.mod_lt _ (by decide)
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1))
    (controlBytes_correct c hc) rfl (operands_cons v0a.operand operands_nil) life_finds.1 ⟨F1.inv.fresh, rfl⟩
  obtain ⟨m3, st3, F3, v1, e3, -, -⟩ := resume_step (P := program) (o := orc) (k := k2) (fr := fr1)
    (g := controlBytesFn.name) (args := [.copy (.var 0)]) (v := .int (((c + 8) % 2 ^ 64 : Nat) : Int)) F1 u2 s1
    (by omega) (by omega) rfl (holds64 c8)
  -- `live 2`; `+ 4` into it.
  let fr3 := fr1.next
  obtain ⟨m4, st4, F4, s2, e4, T4, -⟩ := live_step (P := program) (o := orc) (k := k2) (fr := fr3) (x := 2)
    (b0 := N + 2) F3 rfl rfl rfl
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 2 m3.next }.next
  have v1d := T4 1 _ _ _ (by decide) (by omega) (by omega) v1
  have a4 : ((c + 8) % 2 ^ 64 + 4) % 2 ^ 64 < 2 ^ 64 := Nat.mod_lt _ (by decide)
  obtain ⟨m5, st5, F5, v2, e5, -, -⟩ := assign_step (P := program) (o := orc) (k := k2) (fr := fr4)
    (v := .int ((((c + 8) % 2 ^ 64 + 4) % 2 ^ 64 : Nat) : Int)) F4 s2 (by omega) rfl
    (rvalue_binop' v1d.int (int_const _) (life_add64 (b := 4) c8 (by decide))) (holds64 a4)
  -- `live 3`; `1` into it.
  let fr5 := fr4.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := program) (o := orc) (k := k2) (fr := fr5) (x := 3)
    (b0 := N + 3) F5 rfl rfl rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v2f := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m7, st7, F7, v3, e7, T7, -⟩ := assign_step (P := program) (o := orc) (k := k2) (fr := fr6)
    (v := .int ((1 : Nat) : Int)) F6 s3 (by omega) rfl (rvalue_cast_eq (int_const 1) rfl) (holds64 (by decide))
  have v2g := T7 2 _ _ _ (by omega) v2f
  -- `live 4`; `- 1` into it.
  let fr7 := fr6.next
  obtain ⟨m8, st8, F8, s4, e8, T8, -⟩ := live_step (P := program) (o := orc) (k := k2) (fr := fr7) (x := 4)
    (b0 := N + 4) F7 rfl rfl rfl
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 4 m7.next }.next
  have v2h := T8 2 _ _ _ (by decide) (by omega) (by omega) v2g
  have v3h := T8 3 _ _ _ (by decide) (by omega) (by omega) v3
  have a8 : (((c + 8) % 2 ^ 64 + 4) % 2 ^ 64 + 2 ^ 64 - 1) % 2 ^ 64 < 2 ^ 64 := Nat.mod_lt _ (by decide)
  obtain ⟨m9, st9, F9, v4, e9, -, -⟩ := assign_step (P := program) (o := orc) (k := k2) (fr := fr8)
    (v := .int (((((c + 8) % 2 ^ 64 + 4) % 2 ^ 64 + 2 ^ 64 - 1) % 2 ^ 64 : Nat) : Int)) F8 s4 (by omega) rfl
    (rvalue_binop' v2h.int v3h.int (bits_sub64 a4 (by decide))) (holds64 a8)
  -- `live 5`; `& ~3` into it; returned.
  let fr9 := fr8.next
  obtain ⟨m10, st10, F10, s5, e10, T10, -⟩ := live_step (P := program) (o := orc) (k := k2) (fr := fr9) (x := 5)
    (b0 := N + 5) F9 rfl rfl rfl
  let fr10 : Frame := { fr9 with locals := fr9.locals.set 5 m9.next }.next
  have v4j := T10 4 _ _ _ (by decide) (by omega) (by omega) v4
  obtain ⟨m11, st11, F11, v5, e11, -, -⟩ := assign_step (P := program) (o := orc) (k := k2) (fr := fr10)
    (v := .int (entriesOffsetW c : Int)) F10 s5 (by omega) rfl
    (by rw [rvalue_bitop' v4j.int (int_const _)]
        exact congrArg (fun n => Res.ok (m10, Value.int n)) (bits_bitop64 .and (b := 18446744073709551612) a8 (by decide)))
    (holds64 (entriesOffsetW_lt c))
  obtain ⟨st12, U⟩ := ret_step (P := program) (o := orc) (k := k2) (fr := fr10.next) F11 v5 rfl
  have R : Reach program orc (entriesOffsetFn.call m [.int c] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6)
      |>.trans (Reach.one st7) |>.trans (Reach.one st8) |>.trans (Reach.one st9)
      |>.trans (Reach.one st10) |>.trans (Reach.one st11) |>.trans (Reach.one st12)
  exact R.done (r := .ret (some (.int (entriesOffsetW c)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

set_option maxHeartbeats 1600000 in
theorem life_blockBytes_correct (c : Nat) (hc : c < 2 ^ 64) :
    Triple program blockBytesFn (ArgsPre [.int c]) (RetPost (.int (blockBytesW c))) := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  have acc : blockBytesFn.accepts [.int c] = true := by
    simp [Func.accepts, blockBytesFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals blockBytesFn.locals [.int c]).1
  let fr := entry blockBytesFn m
  have nE : mE.next = N + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int c) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`; `entriesOffset(mask)` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, k2, u2, R2⟩ := bits_call_ret (o := orc) (k := k) (fr := fr1) (dest := some (.var 1))
    (life_entriesOffset_correct c hc) rfl (operands_cons v0a.operand operands_nil) life_finds.2.1
    ⟨F1.inv.fresh, rfl⟩
  obtain ⟨m3, st3, F3, v1, e3, T3, -⟩ := resume_step (P := program) (o := orc) (k := k2) (fr := fr1)
    (g := entriesOffsetFn.name) (args := [.copy (.var 0)]) (v := .int (entriesOffsetW c : Int)) F1 u2 s1
    (by omega) (by omega) rfl (holds64 (entriesOffsetW_lt c))
  have v0b := T3 0 _ _ _ (by omega) (by omega) v0a
  -- `live 2`; `mask * 8` into it.
  let fr3 := fr1.next
  obtain ⟨m4, st4, F4, s2, e4, T4, -⟩ := live_step (P := program) (o := orc) (k := k2) (fr := fr3) (x := 2)
    (b0 := N + 2) F3 rfl rfl rfl
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 2 m3.next }.next
  have v0c := T4 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T4 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m5, st5, F5, v2, e5, T5, -⟩ := assign_step (P := program) (o := orc) (k := k2) (fr := fr4)
    (v := .int ((c * 8 % 2 ^ 64 : Nat) : Int)) F4 s2 (by omega) rfl
    (rvalue_binop' v0c.int (int_const _) (bits_mul64 (b := 8) hc (by decide))) (holds64 (Nat.mod_lt _ (by decide)))
  have v1e := T5 1 _ _ _ (by omega) v1c
  -- `live 3`; the sum into it; returned.
  let fr5 := fr4.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := program) (o := orc) (k := k2) (fr := fr5) (x := 3)
    (b0 := N + 3) F5 rfl rfl rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v1f := T6 1 _ _ _ (by decide) (by omega) (by omega) v1e
  have v2f := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m7, st7, F7, v3, e7, -, -⟩ := assign_step (P := program) (o := orc) (k := k2) (fr := fr6)
    (v := .int (blockBytesW c : Int)) F6 s3 (by omega) rfl
    (rvalue_binop' v1f.int v2f.int (life_add64 (entriesOffsetW_lt c) (Nat.mod_lt _ (by decide))))
    (holds64 (blockBytesW_lt c))
  obtain ⟨st8, U⟩ := ret_step (P := program) (o := orc) (k := k2) (fr := fr6.next) F7 v3 rfl
  have R : Reach program orc (blockBytesFn.call m [.int c] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6)
      |>.trans (Reach.one st7) |>.trans (Reach.one st8)
  exact R.done (r := .ret (some (.int (blockBytesW c)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-! ## `deallocate` -/

/-- What `deallocate()` needs: `this`, whose `memory_` and `mask_` it reads, and, when `mask_` is not 0,
`control_` the start of a heap block apart from the `Map`'s, through a tag that may write it, as
`allocate` gave it. -/
def DeallocPre (pb off : Nat) (q : Value) (M hb : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0] ∧ m.Own pb ∧ off + 48 ≤ (m.blocks pb).size ∧
    m.read (.ptr pb off 0) .ptr = some q ∧ MemTy.ptr.admits q = true ∧ m.read (.ptr pb (off + 24) 0) u64 = some (.int M) ∧
    M < 2 ^ 64 ∧ (M ≠ 0 → m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧ hb ≠ pb ∧
      (m.blocks hb).kind = .heap ∧ m.CanWrite (.ptr hb 0 0) ∧ 9 * (M + 1) ≤ ptrdiffMax)

/-- It frees the storage when `mask_` is not 0, and changes nothing else below the call but
permissions; it neither traps nor throws. -/
def DeallocPost (M hb : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => KeepsOut m.next m m' [] (fun b => M ≠ 0 ∧ b = hb) ∧ (M ≠ 0 → (m'.blocks hb).alive = false) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False


theorem life_ne64 {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .ne ⟨64, false⟩ a b = .ok (if a = b then 0 else 1) := by
  simp only [TbcCore.BinOp.eval, wrap64 ha, wrap64 hb, Int.natCast_inj]

set_option maxHeartbeats 2000000 in
theorem deallocate_correct (pb off : Nat) (q : Value) (M hb : Nat) :
    Triple program deallocateFn (DeallocPre pb off q M hb) (DeallocPost M hb) := by
  intro orc m vs k ⟨fresh, hvs, own, fits, rq, adq, rM, Mlt, hM⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := own.1; rw [fresh pb le] at this; cases this
  have acc : deallocateFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, deallocateFn, MemTy.admits]
  have nf := life_finds
  let N := m.next
  let mE := (m.allocLocals deallocateFn.locals [.ptr pb off 0]).1
  let fr := entry deallocateFn m
  have nE : mE.next = N + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`; `0` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, st2, F2, v1, e2, T2, -⟩ := assign_step (P := program) (o := orc) (k := k) (fr := fr1)
    (v := .int ((0 : Nat) : Int)) F1 s1 (by omega) rfl (rvalue_cast_eq (int_const 0) rfl) (holds64 (by decide))
  have v0b := T2 0 _ _ _ (by omega) v0a
  -- `live 2`; `mask_ != 0` into it; the branch.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr2) (x := 2)
    (b0 := N + 2) F2 rfl rfl rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v0c := T3 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  have own3 : m3.Own pb := own.of_block_eq (F3.low pb plt)
  let d : Int := if M = 0 then 0 else 1
  obtain ⟨m4, st4, F4, v2, e4, T4, -⟩ := assign_step (P := program) (o := orc) (k := k) (fr := fr3)
    (v := .int d) F3 s2 (by omega) rfl
    (rvalue_binop' (int_of_operand (Flow.op_at v0c own3 (by rw [read_of_block_eq (F3.low pb plt)]; exact rM))) v1c.int
      (life_ne64 Mlt (by decide)))
    (by simp only [d]; split <;> rfl)
  have v0d := T4 0 _ _ _ (by omega) v0c
  let fr4 := fr3.next
  let fr5 := fr4.jump (if d = 0 then 2 else 1)
  have st5 : program.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    step_branch' (by simp [fr4, fr3, fr2, fr1, fr, deallocateFn]) v2.int
  have R5 : Reach program orc (deallocateFn.call m [.ptr pb off 0] k)
      { mem := m4, made := k, stack := [fr5], status := .running } :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5)
  by_cases M0 : M = 0
  · -- No storage: nothing to free.
    have d0 : d = 0 := by simp [d, M0]
    have st6 : program.step orc { mem := m4, made := k, stack := [fr5], status := .running } =
        { mem := m4.release fr5, made := k, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr5, d0, fr4, fr3, fr2, fr1, fr, deallocateFn])
    obtain ⟨kF, freshF, deadF, nextF⟩ := F4.inv.release (fr := fr5) rfl
    exact (R5.trans (Reach.one st6)).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨kF.weaken (by simp) (fun _ h => h.elim), fun h => absurd M0 h, freshF, deadF, nextF⟩
  -- The storage: `memory_->deallocate(control_, blockBytes(mask_), alignof(Entry))`.
  obtain ⟨r8, hne, heap, wr, -⟩ := hM M0
  have hlt : hb < m.next := fresh.lt_of_canRead wr.canRead
  have d1 : d = 1 := by simp [d, M0]
  -- `live 3`; `memory_` into it.
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr5) (x := 3)
    (b0 := N + 3) (ty := .ptr) F4 (by simp [fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn]) rfl rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m4.next }.next
  have v0f : Val m6 fr6 0 (N + 0) .ptr (.ptr pb off 0) := T6 0 _ _ _ (by decide) (by omega) (by omega) (v0d.jump _)
  have own6 : m6.Own pb := own.of_block_eq (F6.low pb plt)
  obtain ⟨m7, st7, F7, v3, e7, T7, -⟩ := assign_step (P := program) (o := orc) (k := k) (fr := fr6)
    (rv := .use (.copy (.«at» 0 0 .ptr))) (v := q) F6 s3 (by omega)
    (by simp [fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn])
    (rvalue_use (Flow.op_at v0f own6 (by rw [read_of_block_eq (F6.low pb plt)]; exact rq))) adq
  have v0g := T7 0 _ _ _ (by omega) v0f
  -- `live 4`; `control_` into it.
  let fr7 := fr6.next
  obtain ⟨m8, st8, F8, s4, e8, T8, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr7) (x := 4)
    (b0 := N + 4) (ty := .ptr) F7 (by simp [fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn]) rfl rfl
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 4 m7.next }.next
  have v0h := T8 0 _ _ _ (by decide) (by omega) (by omega) v0g
  have own8 : m8.Own pb := own.of_block_eq (F8.low pb plt)
  obtain ⟨m9, st9, F9, v4, e9, T9, -⟩ := assign_step (P := program) (o := orc) (k := k) (fr := fr8)
    (rv := .use (.copy (.«at» 0 8 .ptr))) (v := .ptr hb 0 0) F8 s4 (by omega)
    (by simp [fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn])
    (rvalue_use (Flow.op_at v0h own8 (by rw [read_of_block_eq (F8.low pb plt)]; exact r8))) rfl
  have v0i := T9 0 _ _ _ (by omega) v0h
  -- `live 5`; `blockBytes(mask_)` into it.
  let fr9 := fr8.next
  obtain ⟨m10, st10, F10, s5, e10, T10, -⟩ := live_step (P := program) (o := orc) (k := k) (fr := fr9) (x := 5)
    (b0 := N + 5) (ty := u64) F9 (by simp [fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn]) rfl rfl
  let fr10 : Frame := { fr9 with locals := fr9.locals.set 5 m9.next }.next
  have v0j := T10 0 _ _ _ (by decide) (by omega) (by omega) v0i
  have v4j := T10 4 _ _ _ (by decide) (by omega) (by omega) v4
  have own10 : m10.Own pb := own.of_block_eq (F10.low pb plt)
  obtain ⟨m11, k11, u11, R11⟩ := bits_call_ret (o := orc) (k := k) (fr := fr10) (dest := some (.var 5))
    (g := blockBytesFn.name) (args := [.copy (.«at» 0 24 u64)])
    (life_blockBytes_correct M Mlt)
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn, blockBytesFn])
    (operands_cons (Flow.op_at v0j own10 (by rw [read_of_block_eq (F10.low pb plt)]; exact rM)) operands_nil)
    nf.2.2.1 ⟨F10.inv.fresh, rfl⟩
  obtain ⟨m12, st12, F12, v5, e12, T12, -⟩ := resume_step (P := program) (o := orc) (k := k11) (fr := fr10)
    (g := blockBytesFn.name) (args := [.copy (.«at» 0 24 u64)]) (v := .int (blockBytesW M : Int)) F10 u11 s5
    (by omega) (by omega)
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn, blockBytesFn])
    (holds64 (blockBytesW_lt M))
  have v4l := T12 4 _ _ _ (by omega) (by omega) v4j
  -- `SystemAllocator::deallocate`, which frees the block.
  let fr12 := fr10.next
  have ev12 : m12.operands fr12 [.copy (.var 4), .copy (.var 5), .const 8] =
      .ok (m12, [.ptr hb 0 0, .int (blockBytesW M : Int), .int 8]) :=
    operands_cons v4l.operand (operands_cons v5.operand (operands_cons (operand_const 8) operands_nil))
  have w12 : m12.CanWrite (.ptr hb 0 0) := canWrite_of_block_eq (F12.low hb hlt) wr
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc)
    (s := { mem := m12, made := k11, stack := [fr12], status := .running })
    (dest := none) (BoxInt.deallocate_correct program nf.2.2.2.2 (.ptr hb 0 0)) rfl rfl
    (by simp [fr12, fr10, fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn]; rfl) ev12 nf.2.2.2.1
    ⟨F12.inv.fresh, _, 8, rfl, by omega, by have := blockBytesW_lt M; omega, by decide, by decide,
      Or.inr ⟨hb, 0, rfl, by rw [F12.low hb hlt]; exact heap, w12⟩⟩
  cases r13 with
  | trap => exact hp13.elim
  | unwind _ => exact hp13.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  have fr13 : BoxInt.Free m12 m13 (.ptr hb 0 0) := hp13
  have I13 : Inv [] (VecInt.Gone (.ptr hb 0 0)) m m13 fr10.locals :=
    (F12.inv.weaken (by simp) (by simp)).call (VecInt.Free.out fr13) fr13.dead fr13.fresh fr13.next
  have st14 : program.step orc { mem := m13, made := k13, stack := [fr12], status := .ret none } =
      { mem := m13, made := k13, stack := [fr12.next], status := .running } :=
    step_resume (g := deallocateFn_2.name) (args := [.copy (.var 4), .copy (.var 5), .const 8])
      (by simp [fr12, fr10, fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn, deallocateFn_2])
  have st15 : program.step orc { mem := m13, made := k13, stack := [fr12.next], status := .running } =
      { mem := m13, made := k13, stack := [fr12.next.jump 2], status := .running } :=
    step_goto' (by simp [fr12, fr10, fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn])
  have st16 : program.step orc { mem := m13, made := k13, stack := [fr12.next.jump 2], status := .running } =
      { mem := m13.release (fr12.next.jump 2), made := k13, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr12, fr10, fr9, fr8, fr7, fr6, fr5, d1, fr4, fr3, fr2, fr1, fr, deallocateFn])
  have R : Reach program orc (deallocateFn.call m [.ptr pb off 0] k) _ :=
    R5.trans (Reach.one st6) |>.trans (Reach.one st7) |>.trans (Reach.one st8) |>.trans (Reach.one st9)
      |>.trans (Reach.one st10) |>.trans R11 |>.trans (Reach.one st12) |>.trans ⟨n13, hs13⟩
      |>.trans (Reach.one st14) |>.trans (Reach.one st15) |>.trans (Reach.one st16)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I13.release (fr := fr12.next.jump 2) rfl
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨kF.weaken (by simp) fun b g => ?_, fun _ => ?_, freshF, deadF, nextF⟩
  · obtain ⟨_, _, e⟩ := g
    cases e
    exact ⟨M0, rfl⟩
  · change ((m13.release (fr12.next.jump 2)).blocks hb).alive = false
    rw [release_low (fr := fr12.next.jump 2) I13.above hlt]
    exact fr13.freed hb 0 0 rfl

theorem life_finds2 :
    program.find emptyControlFn.name = some emptyControlFn ∧ program.find destroyEntriesFn.name = some destroyEntriesFn ∧
      program.find deallocateFn.name = some deallocateFn ∧ program.find releaseFn.name = some releaseFn := by
  decide +kernel

/-! ## Field stores -/

theorem life_rd_eq {mA mB : Mem} {b o : Nat} {t : Tag} {ty : MemTy} {v : Option Value}
    (e : mB.blocks b = mA.blocks b) (h : mA.read (.ptr b o t) ty = v) : mB.read (.ptr b o t) ty = v := by
  rw [read_of_block_eq e]; exact h

theorem life_rd_st {mA mB : Mem} {b o j : Nat} {t : Tag} {ty ty' : MemTy} {v' : Value} {w : Option Value}
    (hs : mA.store (.ptr b j 0) ty' v' = .ok mB) (d : o + ty.width ≤ j ∨ j + ty'.width ≤ o)
    (h : mA.read (.ptr b o t) ty = w) : mB.read (.ptr b o t) ty = w := by
  rw [read_store_disjoint hs fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact d]; exact h

/-- A global whose block and the memory's globals did not change. -/
theorem life_globalAt {gl : Global} {m m' : Mem} {g : Nat} (hg : m'.globals = m.globals)
    (e : m'.blocks g = m.blocks g) (h : GlobalAt gl m g) : GlobalAt gl m' g :=
  ⟨by rw [hg]; exact h.1, h.2.1.of_block_eq e, by rw [e]; exact h.2.2.1, fun c hc => by
    rw [read_of_block_eq e]; exact h.2.2.2 c hc⟩

/-- The memory a run reaches has the globals of the one it started from. -/
theorem life_reach_globals {f : Func} {m : Mem} {vs : List Value} {k : Nat} {s : State} {o : Oracle}
    (acc : f.accepts vs = true) (R : Reach program o (f.call m vs k) s) : s.mem.globals = m.globals := by
  obtain ⟨n, hn⟩ := R
  rw [← hn, bits_run_globals, enter_call k acc]
  exact bits_globals_allocLocals _ _

theorem life_width_ptr : MemTy.ptr.width = 8 := rfl
theorem life_width_u64 : (u64 : MemTy).width = 8 := rfl

/-- The empty map's control bytes are never full. -/
theorem life_emptyGroup_bits (q : Value) :
    ∀ i < (emptyState q).map.mask + 8, ∀ b, (emptyState q).map.control i = .full b → b < 128 := by
  intro i _ b h
  simp only [emptyState, emptyGroup] at h
  split at h <;> cases h

/-- `live x; x = 0; this->field = x`: the `uint64_t` field of `*this` at `+j`, inside the object at `p`, set to 0. -/
theorem life_zero_field {P : Program} {o : Oracle} {kk : Nat} {rs : List (Value × Nat)} {own' : Nat → Prop} {M m : Mem}
    {fr : Frame} {x b0 bt pb off j : Nat} (I : Inv rs own' M m fr.locals) (v0 : Val m fr 0 bt .ptr (.ptr pb off 0))
    (btge : M.next ≤ bt) (btlt : bt < m.next) (btb : bt ≠ b0) (own : m.Own pb) (plt : pb < M.next) (fits : off + j + 8 ≤ (m.blocks pb).size)
    (hs1 : fr.stmt? = some (.live x)) (h0 : fr.locals[x]? = some b0) (ht : fr.func.locals[x]? = some (.val u64))
    (hx : x ≠ 0)
    (hs2 : ({ fr with locals := fr.locals.set x m.next }.next).stmt? = some (.assign (.var x) (.cast ⟨64, false⟩ (.const 0))))
    (hs3 : ({ fr with locals := fr.locals.set x m.next }.next.next).stmt? =
      some (.assign (.«at» 0 j u64) (.use (.copy (.var x)))))
    (mem : ∃ n, (Value.ptr pb off 0, n) ∈ rs ∧ j + 8 ≤ n) :
    ∃ m', Reach P o { mem := m, made := kk, stack := [fr], status := .running }
        { mem := m', made := kk, stack := [{ fr with locals := fr.locals.set x m.next }.next.next.next], status := .running } ∧
      Inv rs own' M m' (fr.locals.set x m.next) ∧ m'.Own pb ∧ m'.read (.ptr pb (off + j) 0) u64 = some (.int 0) ∧
      (m'.blocks pb).size = (m.blocks pb).size ∧ (∀ b', b' < M.next → b' ≠ pb → m'.blocks b' = m.blocks b') ∧
      (∀ i t (ty : MemTy), i + ty.width ≤ off + j ∨ off + j + 8 ≤ i → m'.read (.ptr pb i t) ty = m.read (.ptr pb i t) ty) ∧
      Val m' { fr with locals := fr.locals.set x m.next }.next.next.next 0 bt .ptr (.ptr pb off 0) ∧ m'.next = m.next + 1 := by
  have hb0 : M.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  have hn : M.next ≤ m.next := I.next
  let fr1 : Frame := { fr with locals := fr.locals.set x m.next }.next
  have st1 := step_live (P := P) (o := o) (k := kk) (more := []) (m := m) hs1 h0 ht
  let m1 := (m.endBlock b0).alloc (Blk.fresh .«local» u64.width)
  have I1 : Inv rs own' M m1 fr1.locals := I.live h0 _
  have e1 : ∀ b', b' ≠ b0 → b' ≠ m.next → m1.blocks b' = m.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s1 : Slot m1 fr1 x m.next u64 := live_slot h0 ht
  have v01 : Val m1 fr1 0 bt .ptr (.ptr pb off 0) := v0.live (Ne.symm hx) (by omega) (by omega)
  obtain ⟨m2, hw2, vx2, o2, n2, f2, a2⟩ := s1.store (v := .int ((0 : Nat) : Int)) (holds64 (by decide))
  have st2 : P.step o { mem := m1, made := kk, stack := [fr1], status := .running } =
      { mem := m2, made := kk, stack := [fr1.next], status := .running } :=
    step_stmt hs2 (by simp) (exec_assign (rvalue_cast_eq (ty := ⟨64, false⟩) (int_const 0) rfl) hw2)
  have I2 : Inv rs own' M m2 fr1.locals := I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by omega)
  have q2 : m2.blocks pb = m.blocks pb := by rw [o2 _ (by omega), e1 _ (by omega) (by omega)]
  have v02 : Val m2 fr1.next 0 bt .ptr (.ptr pb off 0) := (v01.of_block_eq (o2 _ (by omega))).next
  obtain ⟨m3, hw3, hs3', own3, rd3, sz3, n3, o3⟩ := bits_field_store (k := j) (ty := u64) (v := .int ((0 : Nat) : Int)) v02
    (own.of_block_eq q2) (by rw [q2, life_width_u64]; omega) (holds64 (by decide))
  have st3 : P.step o { mem := m2, made := kk, stack := [fr1.next], status := .running } =
      { mem := m3, made := kk, stack := [fr1.next.next], status := .running } :=
    step_stmt hs3 (by simp) (exec_assign (rvalue_use vx2.next.operand) hw3)
  obtain ⟨n, hm, hjn⟩ := mem
  have I3 : Inv rs own' M m3 fr1.locals := I2.store hs3' hm
    (fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact ⟨rfl, by omega, by rw [life_width_u64]; omega⟩) ⟨_, _, _, rfl⟩
  refine ⟨m3, (Reach.one st1).trans (Reach.one st2) |>.trans (Reach.one st3), I3, own3, rd3,
    by rw [sz3, q2], fun b' lt ne => by rw [o3 _ ne, o2 _ (by omega), e1 _ (by omega) (by omega)],
    fun i t ty d => ?_, (v02.of_block_eq (o3 _ (by omega))).next, by rw [n3, n2]; simp [m1]⟩
  rw [read_store_disjoint hs3' fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; rw [life_width_u64]; omega,
    read_of_block_eq q2]

/-! ## The constructor -/

set_option maxHeartbeats 4000000 in
theorem ctor_correct (pb off g : Nat) (q : Value) :
    Triple program MapFn (CtorPre pb off g q) (CtorPost pb off g q) := by
  intro orc m vs k ⟨fresh, hvs, own, fits, pg, adq, glob⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := own.1; rw [fresh pb le] at this; cases this
  have glt : g < m.next := Nat.lt_of_not_le fun le => by have := glob.2.1.1; rw [fresh g le] at this; cases this
  have acc : MapFn.accepts [.ptr pb off 0, q] = true := by
    have : MemTy.ptr.admits (.ptr pb off 0) = true := rfl
    simp [Func.accepts, MapFn, adq, this]
  have nf := life_finds2
  let rs : List (Value × Nat) := [(.ptr pb off 0, 48)]
  have inside : ∀ j (ty : MemTy), j + ty.width ≤ 48 → ∀ pb' poff pt qb qoff qt, Value.ptr pb off 0 = .ptr pb' poff pt →
      Value.ptr pb (off + j) 0 = .ptr qb qoff qt → pb' = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 48 :=
    fun j ty h _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega
  let N := m.next
  let mE := (m.allocLocals MapFn.locals [.ptr pb off 0, q]).1
  let fr := entry MapFn m
  have nE : mE.next = N + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) .ptr q := enter_param rfl rfl adq
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have ownE : mE.Own pb := own.of_block_eq (enter_low plt)
  have szE : (mE.blocks pb).size = (m.blocks pb).size := by rw [enter_low plt]
  -- `memory_ = memory`.
  obtain ⟨m1, hw1, hs1, own1, rd1, sz1, n1, o1⟩ := bits_field_store (k := 0) (ty := .ptr) (v := q) v0 ownE
    (by rw [szE, life_width_ptr]; omega) adq
  have st1 : program.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt (by simp [fr, MapFn]) (by simp) (exec_assign (rvalue_use v1.operand) hw1)
  have I1 : Inv rs (fun _ => False) m m1 fr.locals := I0.store hs1 (by simp [rs]) (inside 0 _ (by decide)) ⟨_, _, _, rfl⟩
  -- `live 2`; `emptyControl()` into it.
  let fr1 := fr.next
  have h2 : fr1.locals[2]? = some (N + 2) := by simp [fr1, fr, MapFn, N]
  have st2 := step_live (P := program) (o := orc) (k := k) (more := []) (fr := fr1) (m := m1) (ty := .ptr)
    (by simp [fr1, fr, MapFn]) h2 (by simp [fr1, fr, MapFn])
  let m2 := (m1.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 2 m1.next }.next
  have I2 : Inv rs (fun _ => False) m m2 fr2.locals := I1.live h2 _
  have e2 : ∀ b', b' ≠ N + 2 → b' ≠ m1.next → m2.blocks b' = m1.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n1' : m1.next = N + 6 := by rw [n1, nE]
  have s22 : Slot m2 fr2 2 m1.next .ptr := live_slot h2 (by simp [fr1, fr, MapFn])
  have v02 : Val m2 fr2 0 (N + 0) .ptr (.ptr pb off 0) :=
    ((v0.of_block_eq (o1 _ (by omega))).next).live (by decide) (by omega) (by omega)
  have g2 : m2.blocks g = m.blocks g := by
    rw [e2 _ (by omega) (by omega), o1 _ (by omega), enter_low glt]
  have glob2 : GlobalAt empty_groupGlobal m2 g :=
    life_globalAt (by rw [show m2.globals = m1.globals from rfl, bits_globals_store hs1]; exact bits_globals_allocLocals _ _)
      g2 glob
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc) (s := { mem := m2, made := k, stack := [fr2], status := .running })
    (dest := some (.var 2)) (emptyControl_correct g) rfl rfl (by simp [fr2, fr1, fr, MapFn, emptyControlFn])
    operands_nil nf.1 ⟨I2.fresh, rfl, glob2⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | none => exact hp3.elim
  | some w =>
  obtain ⟨rfl, u3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have I3 : Inv rs (fun _ => False) m m3 fr2.locals := I2.call (KeepsOut.of_eq u3.low) u3.gone u3.fresh u3.next
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := (s22.of_block_eq (u3.low _ (by simp [m2]))).store (v := .ptr g 0 0) rfl
  have st4 : program.step orc { mem := m3, made := k3, stack := [fr2], status := .ret (some (.ptr g 0 0)) } =
      { mem := m4, made := k3, stack := [fr2.next], status := .running } :=
    step_resume_some (g := emptyControlFn.name) (args := []) (by simp [fr2, fr1, fr, MapFn, emptyControlFn]) hw4
  have I4 : Inv rs (fun _ => False) m m4 fr2.locals :=
    I3.local_ (fun b' lt => o4 b' (by omega)) (f4 I3.fresh) a4 (by omega)
  have pb4 : m4.blocks pb = m1.blocks pb := by
    rw [o4 _ (by omega), u3.low _ (by simp [m2]; omega), e2 _ (by omega) (by omega)]
  have g4 : m4.blocks g = m.blocks g := by rw [o4 _ (by omega), u3.low _ (by simp [m2]; omega), g2]
  -- `control_ = emptyControl()`, `entries_ = nullptr`.
  let fr3 := fr2.next
  have v03 : Val m4 fr3 0 (N + 0) .ptr (.ptr pb off 0) :=
    (((v02.of_block_eq (u3.low _ (by simp [m2]; omega))).of_block_eq (o4 _ (by omega))).next)
  obtain ⟨m5, hw5, hs5, own5, rd5, sz5, n5, o5⟩ := bits_field_store (k := 8) (ty := .ptr) (v := .ptr g 0 0) v03
    (own1.of_block_eq pb4) (by rw [pb4, sz1, szE, life_width_ptr]; omega) rfl
  have st5 : program.step orc { mem := m4, made := k3, stack := [fr3], status := .running } =
      { mem := m5, made := k3, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, MapFn]) (by simp) (exec_assign (rvalue_use v24.next.operand) hw5)
  have I5 : Inv rs (fun _ => False) m m5 fr2.locals := I4.store hs5 (by simp [rs]) (inside 8 _ (by decide)) ⟨_, _, _, rfl⟩
  let fr4 := fr3.next
  have v04 : Val m5 fr4 0 (N + 0) .ptr (.ptr pb off 0) := (v03.of_block_eq (o5 _ (by omega))).next
  obtain ⟨m6, hw6, hs6, own6, rd6, sz6, n6, o6⟩ := bits_field_store (k := 16) (ty := .ptr) (v := .null) v04 own5
    (by rw [sz5, pb4, sz1, szE, life_width_ptr]; omega) rfl
  have st6 : program.step orc { mem := m5, made := k3, stack := [fr4], status := .running } =
      { mem := m6, made := k3, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, MapFn]) (by simp) (exec_assign (rvalue_use operand_null) hw6)
  have I6 : Inv rs (fun _ => False) m m6 fr2.locals := I5.store hs6 (by simp [rs]) (inside 16 _ (by decide)) ⟨_, _, _, rfl⟩
  -- `mask_`, `size_`, `growth_left_` set to 0.
  let fr5 := fr4.next
  have v05 : Val m6 fr5 0 (N + 0) .ptr (.ptr pb off 0) := (v04.of_block_eq (o6 _ (by omega))).next
  have nx6 : m6.next = m3.next := by rw [n6, n5, n4]
  have nx3 : N + 7 ≤ m3.next := by have := u3.next; simp [m2] at this; omega
  have sz6 : (m6.blocks pb).size = (m.blocks pb).size := by rw [sz6, sz5, pb4, sz1, szE]
  obtain ⟨m7, R7, I7, own7, rd24, sz7, lo7, ot7, v07, nx7⟩ := life_zero_field (P := program) (o := orc) (kk := k3)
    (fr := fr5) (x := 3) (b0 := N + 3) (j := 24) I6 v05 (by omega) (by omega) (by omega) own6 plt (by rw [sz6]; omega)
    (by simp [fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by simp [fr5, fr4, fr3, fr2, fr1, fr, MapFn, N])
    (by simp [fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by decide) (by simp [fr5, fr4, fr3, fr2, fr1, fr, MapFn])
    (by simp [fr5, fr4, fr3, fr2, fr1, fr, MapFn]) ⟨48, by simp [rs], by omega⟩
  let fr7 : Frame := { fr5 with locals := fr5.locals.set 3 m6.next }.next.next.next
  obtain ⟨m8, R8, I8, own8, rd32, sz8, lo8, ot8, v08, nx8⟩ := life_zero_field (P := program) (o := orc) (kk := k3)
    (fr := fr7) (x := 4) (b0 := N + 4) (j := 32) I7 v07 (by omega) (by omega) (by omega) own7 plt (by rw [sz7, sz6]; omega)
    (by simp [fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by simp [fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn, N])
    (by simp [fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by decide) (by simp [fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn])
    (by simp [fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn]) ⟨48, by simp [rs], by omega⟩
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 4 m7.next }.next.next.next
  obtain ⟨m9, R9, I9, own9, rd40, sz9, lo9, ot9, v09, nx9⟩ := life_zero_field (P := program) (o := orc) (kk := k3)
    (fr := fr8) (x := 5) (b0 := N + 5) (j := 40) I8 v08 (by omega) (by omega) (by omega) own8 plt
    (by rw [sz8, sz7, sz6]; omega)
    (by simp [fr8, fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by simp [fr8, fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn, N])
    (by simp [fr8, fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by decide)
    (by simp [fr8, fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn]) (by simp [fr8, fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn])
    ⟨48, by simp [rs], by omega⟩
  let fr9 : Frame := { fr8 with locals := fr8.locals.set 5 m8.next }.next.next.next
  have st10 : program.step orc { mem := m9, made := k3, stack := [fr9], status := .running } =
      { mem := m9.release fr9, made := k3, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr9, fr8, fr7, fr5, fr4, fr3, fr2, fr1, fr, MapFn])
  have R : Reach program orc (MapFn.call m [.ptr pb off 0, q] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans ⟨n3, hs3⟩
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans R7
      |>.trans R8 |>.trans R9 |>.trans (Reach.one st10)
  have hgF := life_reach_globals acc R
  obtain ⟨kF, freshF, deadF, nextF⟩ := I9.release (fr := fr9) rfl
  -- What the `Map` and the global read.
  have lF : ∀ b', b' < N → (m9.release fr9).blocks b' = m9.blocks b' := fun b' lt => release_low (fr := fr9) I9.above lt
  have pF : (m9.release fr9).blocks pb = m9.blocks pb := lF _ plt
  have ownF : (m9.release fr9).Own pb := own9.of_block_eq pF
  have gF : (m9.release fr9).blocks g = m.blocks g := by
    rw [lF _ glt, lo9 _ glt (Ne.symm pg), lo8 _ glt (Ne.symm pg), lo7 _ glt (Ne.symm pg), o6 _ (by omega), o5 _ (by omega), g4]
  have w8 : ∀ i, i + MemTy.ptr.width ≤ off + 24 → (m9.release fr9).read (.ptr pb i 0) .ptr = m6.read (.ptr pb i 0) .ptr :=
    fun i h => by
      rw [read_of_block_eq pF, ot9 _ _ _ (Or.inl (by rw [life_width_ptr] at h ⊢; omega)),
        ot8 _ _ _ (Or.inl (by rw [life_width_ptr] at h ⊢; omega)), ot7 _ _ _ (Or.inl h)]
  have rdq : (m9.release fr9).read (.ptr pb off 0) .ptr = some q := by
    rw [w8 _ (by rw [life_width_ptr]; omega)]
    refine life_rd_st hs6 (Or.inl (by rw [life_width_ptr]; omega)) (life_rd_st hs5 (Or.inl (by rw [life_width_ptr]; omega))
      (life_rd_eq pb4 ?_))
    simpa using rd1
  have rdc : (m9.release fr9).read (.ptr pb (off + 8) 0) .ptr = some (.ptr g 0 0) := by
    rw [w8 _ (by rw [life_width_ptr]; omega)]
    exact life_rd_st hs6 (Or.inl (by rw [life_width_ptr]; omega)) rd5
  have rde : (m9.release fr9).read (.ptr pb (off + 16) 0) .ptr = some .null := by
    rw [w8 _ (by rw [life_width_ptr]; omega)]; exact rd6
  have rdm : (m9.release fr9).read (.ptr pb (off + 24) 0) u64 = some (.int ((0 : Nat) : Int)) := by
    rw [read_of_block_eq pF, ot9 _ _ _ (Or.inl (by rw [life_width_u64]; omega)),
      ot8 _ _ _ (Or.inl (by rw [life_width_u64]; omega))]; exact rd24
  have rds : (m9.release fr9).read (.ptr pb (off + 32) 0) u64 = some (.int ((0 : Nat) : Int)) := by
    rw [read_of_block_eq pF, ot9 _ _ _ (Or.inl (by rw [life_width_u64]; omega))]; exact rd32
  have rdg : (m9.release fr9).read (.ptr pb (off + 40) 0) u64 = some (.int ((0 : Nat) : Int)) := by
    rw [read_of_block_eq pF]; exact rd40
  have globF : GlobalAt empty_groupGlobal (m9.release fr9) g := life_globalAt hgF gF glob
  obtain ⟨hinv, hprobe, huniq, hcount⟩ := emptyState_inv q
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨ownF, by rw [pF, sz9, sz8, sz7, sz6]; exact fits, pg, globF, rdq, adq,
    rdm, rds, rdg, hinv, hprobe, huniq, life_emptyGroup_bits q, fun i hi => absurd hi (Nat.not_lt_zero _), hcount,
    fun i hi => absurd hi (Nat.not_lt_zero _), Or.inl ⟨rfl, rfl, rdc, rde, fun i hi => by rw [Nat.zero_add]; exact globF.emptyGroup i hi, fun _ => rfl⟩⟩,
    ⟨kF.single, BoxInt.Mem.Root.canWrite ownF.root off, freshF, nextF, deadF⟩⟩

/-! ## `release` and the destructor -/

/-- `destroyEntries()` of a `Map` of `int`s does nothing. -/
theorem life_destroyEntries_correct (p : Value) (hp : MemTy.ptr.admits p = true) :
    Triple program destroyEntriesFn (ArgsPre [p]) (fun m _ r m' => r = .ret none ∧ Untouched m m') := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  have acc : destroyEntriesFn.accepts [p] = true := by simp [Func.accepts, destroyEntriesFn, hp]
  have st : program.run orc 1 (destroyEntriesFn.call m [p] k) =
      { mem := (m.allocLocals destroyEntriesFn.locals [p]).1.release (entry destroyEntriesFn m), made := k, stack := [],
        status := .ret none } := by
    rw [enter_call k acc, run_one]; exact step_ret_none' (by simp [destroyEntriesFn])
  refine ⟨1, .ret none, by rw [st]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [st]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

/-- A call that keeps the blocks below `N` but the objects `rs` and the blocks `own` keeps a global apart from them. -/
theorem life_globalAt_keeps {gl : Global} {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {g : Nat}
    (k : KeepsOut N m m' rs own) (hg : m'.globals = m.globals) (glt : g < N) (no : ¬own g)
    (ap : ∀ r ∈ rs, Apart r.1 g) (h : GlobalAt gl m g) : GlobalAt gl m' g := by
  have root := k.root g _ glt no h.2.1.root
  refine ⟨by rw [hg]; exact h.1, k.owned g glt no h.2.1, by rw [root.2.1]; exact h.2.2.1, fun c hc => ?_⟩
  rw [k.read g c.1 0 c.2.1 glt no fun r hr pb po pt e => Or.inl (ap r hr pb po pt e)]
  exact h.2.2.2 c hc

/-- Block `b` holds no storage of the `Map` at `off` in `pb` when it is not the one `control_` points to. -/
theorem life_not_storage {m : Mem} {pb off b : Nat} {p : Value} (r8 : m.read (.ptr pb (off + 8) 0) .ptr = some p)
    (h : ∀ b', p = .ptr b' 0 0 → b ≠ b') : ¬Storage m pb off b := fun ⟨_, e⟩ => by
  rw [r8] at e; cases e; exact h b rfl rfl

/-- `release()`: the storage, if any, freed, the `Map` the empty one with its allocator; below the call only
its 48 bytes change, and nothing is allocated. It neither traps nor throws. -/
def ReleaseEmptyPost (pb off g : Nat) (st : MapState) (m : Mem) (vs : List Value) : Outcome → Mem → Prop
  | .ret none, m' => MapAt m' pb off g (emptyState st.memory) ∧ DtorPost pb off m vs (.ret none) m'
  | _, _ => False

set_option maxHeartbeats 4000000 in
theorem life_release_correct (pb off g : Nat) (st : MapState) :
    Triple program releaseFn (MapPre pb off g st []) (ReleaseEmptyPost pb off g st) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have own := h.own
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := own.1; rw [fresh pb le] at this; cases this
  have glob := h.global
  have glt : g < m.next := Nat.lt_of_not_le fun le => by have := glob.2.1.1; rw [fresh g le] at this; cases this
  have acc : releaseFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, releaseFn, MemTy.admits]
  have nf := life_finds2
  -- The storage, if any.
  let M := st.map.mask
  have hst : ∃ hb, (M ≠ 0 → m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧ hb ≠ pb ∧ hb ≠ g ∧
      (m.blocks hb).kind = .heap ∧ m.CanWrite (.ptr hb 0 0) ∧ 9 * (M + 1) ≤ ptrdiffMax) ∧
      m.read (.ptr pb (off + 8) 0) .ptr = some (if M = 0 then .ptr g 0 0 else .ptr hb 0 0) := by
    rcases h.storage with ⟨m0, -, r8, -⟩ | ⟨m7, -, big, hb, hpb, hg, r8, -, sa⟩
    · exact ⟨0, fun h => absurd m0 h, by simp only [M, m0, ite_true]; exact r8⟩
    · have : M ≠ 0 := by simp only [M]; omega
      exact ⟨hb, fun _ => ⟨r8, hpb, hg, sa.heap, BoxInt.Mem.Root.canWrite sa.own.root 0, big⟩, by simp [this, r8]⟩
  obtain ⟨hb, hbM, r8⟩ := hst
  have Mlt : M < 2 ^ 64 := by
    rcases h.storage with ⟨m0, -⟩ | ⟨-, -, big, -⟩
    · simp only [M, m0]; decide
    · simp only [ptrdiffMax] at big; simp only [M]; omega
  -- The blocks the `Map` owns are its storage, neither its own block nor the global's.
  have stor : ∀ b, Storage m pb off b → M ≠ 0 ∧ b = hb := fun b ⟨⟨M', rM', pos⟩, e⟩ => by
    rw [h.mask] at rM'
    have eM : M = M' := by simp only [Option.some.injEq, Value.int.injEq, Int.natCast_inj] at rM'; exact rM'
    have M0 : M ≠ 0 := by omega
    rw [r8, ite_eq_right M0] at e
    cases e
    exact ⟨M0, rfl⟩
  have nsp : ¬Storage m pb off pb := fun hs => by
    obtain ⟨M0, e⟩ := stor pb hs; exact (hbM M0).2.1 e.symm
  have nsg : ¬Storage m pb off g := fun hs => by
    obtain ⟨M0, e⟩ := stor g hs; exact (hbM M0).2.2.1 e.symm
  let rs : List (Value × Nat) := [(.ptr pb off 0, 48)]
  let N := m.next
  let mE := (m.allocLocals releaseFn.locals [.ptr pb off 0]).1
  let fr := entry releaseFn m
  have nE : mE.next = N + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv rs (Storage m pb off) m mE fr.locals := Inv.enter fresh
  -- `destroyEntries()`.
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
    (dest := none) (life_destroyEntries_correct (.ptr pb off 0) rfl) rfl rfl (by simp [fr, releaseFn, destroyEntriesFn])
    (operands_cons v0.operand operands_nil) nf.2.1 ⟨Inv.enter (rs := []) (own := fun _ => False) fresh |>.fresh, rfl⟩
  obtain ⟨rfl, u1⟩ := hp1
  replace u1 : Untouched mE m1 := u1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv rs (Storage m pb off) m m1 fr.locals := I0.call (KeepsOut.of_eq u1.low) u1.gone u1.fresh u1.next
  have st1 : program.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := destroyEntriesFn.name) (args := [.copy (.var 0)]) (by simp [fr, releaseFn, destroyEntriesFn])
  have low1 : ∀ b, b < N → m1.blocks b = m.blocks b := fun b lt => by rw [u1.low _ (by omega), enter_low lt]
  -- `deallocate()`.
  let fr1 := fr.next
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr pb off 0) := (v0.of_block_eq (u1.low _ (by omega))).next
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := { mem := m1, made := k1, stack := [fr1], status := .running })
    (dest := none) (deallocate_correct pb off st.memory M hb) rfl rfl (by simp [fr1, fr, releaseFn, deallocateFn])
    (operands_cons v01.operand operands_nil) nf.2.2.1
    ⟨I1.fresh, rfl, own.of_block_eq (low1 pb plt), by rw [low1 pb plt]; exact h.fits,
      by rw [read_of_block_eq (low1 pb plt)]; exact h.memory, h.memoryPtr,
      by rw [read_of_block_eq (low1 pb plt)]; exact h.mask, Mlt, fun M0 => by
        obtain ⟨r8', hpb, -, heap, wr, big⟩ := hbM M0
        have hlt : hb < N := fresh.lt_of_canRead wr.canRead
        exact ⟨by rw [read_of_block_eq (low1 pb plt)]; exact r8', hpb, by rw [low1 hb hlt]; exact heap,
          canWrite_of_block_eq (low1 hb hlt) wr, big⟩⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp2.elim
  | none =>
  obtain ⟨K2, fr2d, fresh2, dead2, next2⟩ := hp2
  replace K2 : KeepsOut m1.next m1 m2 [] (fun b => M ≠ 0 ∧ b = hb) := K2
  replace dead2 : m2.DeadFrom m1.next := dead2
  replace next2 : m1.next ≤ m2.next := next2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv rs (Storage m pb off) m m2 fr.locals :=
    I1.call (K2.weaken (by simp) fun b ⟨M0, e⟩ => ⟨⟨M, h.mask, by omega⟩, by rw [r8, ite_eq_right M0, e]⟩) dead2 fresh2 next2
  have st2 : program.step orc { mem := m2, made := k2, stack := [fr1], status := .ret none } =
      { mem := m2, made := k2, stack := [fr1.next], status := .running } :=
    step_resume (g := deallocateFn.name) (args := [.copy (.var 0)]) (by simp [fr1, fr, releaseFn, deallocateFn])
  have pg := h.apart
  have hbN : M ≠ 0 → hb < N := fun M0 => fresh.lt_of_canRead (hbM M0).2.2.2.2.1.canRead
  have nx1 : N + 5 ≤ m1.next := by have := u1.next; omega
  let fr2 := fr1.next
  have v02 : Val m2 fr2 0 (N + 0) .ptr (.ptr pb off 0) :=
    (v01.of_keepsOut K2 (by omega) (fun ⟨M0, e⟩ => by have := hbN M0; omega) (by simp)).next
  -- `live 1`; `emptyControl()` into it.
  have h1 : fr2.locals[1]? = some (N + 1) := by simp [fr2, fr1, fr, releaseFn, N]
  have st3 := step_live (P := program) (o := orc) (k := k2) (more := []) (fr := fr2) (m := m2) (ty := .ptr)
    (by simp [fr2, fr1, fr, releaseFn]) h1 (by simp [fr2, fr1, fr, releaseFn])
  let m3 := (m2.endBlock (N + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 1 m2.next }.next
  have I3 : Inv rs (Storage m pb off) m m3 fr3.locals := I2.live h1 _
  have e3 : ∀ b', b' ≠ N + 1 → b' ≠ m2.next → m3.blocks b' = m2.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s13 : Slot m3 fr3 1 m2.next .ptr := live_slot h1 (by simp [fr2, fr1, fr, releaseFn])
  have v03 : Val m3 fr3 0 (N + 0) .ptr (.ptr pb off 0) := v02.live (by decide) (by omega) (by omega)
  have R0 : Reach program orc (releaseFn.call m [.ptr pb off 0] k)
      { mem := mE, made := k, stack := [fr], status := .running } := ⟨0, by rw [enter_call k acc]; rfl⟩
  have R3 : Reach program orc (releaseFn.call m [.ptr pb off 0] k) { mem := m3, made := k2, stack := [fr3], status := .running } :=
    R0.trans ⟨n1, hs1⟩ |>.trans (Reach.one st1) |>.trans ⟨n2, hs2⟩ |>.trans (Reach.one st2) |>.trans (Reach.one st3)
  have apg : ∀ r ∈ rs, Apart r.1 g := fun r hr => by
    simp only [rs, List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Ne.symm pg
  have glob3 : GlobalAt empty_groupGlobal m3 g :=
    life_globalAt_keeps I3.keeps (life_reach_globals acc R3) glt nsg apg glob
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := k2, stack := [fr3], status := .running })
    (dest := some (.var 1)) (emptyControl_correct g) rfl rfl (by simp [fr3, fr2, fr1, fr, releaseFn, emptyControlFn])
    operands_nil nf.1 ⟨I3.fresh, rfl, glob3⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w =>
  obtain ⟨rfl, u4⟩ := hp4
  replace u4 : Untouched m3 m4 := u4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have I4 : Inv rs (Storage m pb off) m m4 fr3.locals := I3.call (KeepsOut.of_eq u4.low) u4.gone u4.fresh u4.next
  have n3 : m3.next = m2.next + 1 := by simp [m3]
  obtain ⟨m5, hw5, v15, o5, n5, f5, a5⟩ := (s13.of_block_eq (u4.low _ (by omega))).store (v := .ptr g 0 0) rfl
  have st5 : program.step orc { mem := m4, made := k4, stack := [fr3], status := .ret (some (.ptr g 0 0)) } =
      { mem := m5, made := k4, stack := [fr3.next], status := .running } :=
    step_resume_some (g := emptyControlFn.name) (args := []) (by simp [fr3, fr2, fr1, fr, releaseFn, emptyControlFn]) hw5
  have I5 : Inv rs (Storage m pb off) m m5 fr3.locals :=
    I4.local_ (fun b' lt => o5 b' (by have := u4.next; omega)) (f5 I4.fresh) a5 (by omega)
  -- `control_ = emptyControl()`, `entries_ = nullptr`.
  have inside : ∀ j (ty : MemTy), j + ty.width ≤ 48 → ∀ pb' poff pt qb qoff qt, Value.ptr pb off 0 = .ptr pb' poff pt →
      Value.ptr pb (off + j) 0 = .ptr qb qoff qt → pb' = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 48 :=
    fun j ty h _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega
  let fr4 := fr3.next
  have v04 : Val m5 fr4 0 (N + 0) .ptr (.ptr pb off 0) :=
    ((v03.of_block_eq (u4.low _ (by omega))).of_block_eq (o5 _ (by omega))).next
  have own5 : m5.Own pb := I5.keeps.owned pb plt nsp own
  have sz5 : (m5.blocks pb).size = (m.blocks pb).size := (I5.keeps.root pb _ plt nsp own.root).2.1
  have fits := h.fits
  obtain ⟨m6, hw6, hs6, own6, rd6, sz6, n6, o6⟩ := bits_field_store (k := 8) (ty := .ptr) (v := .ptr g 0 0) v04 own5
    (by rw [sz5, life_width_ptr]; omega) rfl
  have st6 : program.step orc { mem := m5, made := k4, stack := [fr4], status := .running } =
      { mem := m6, made := k4, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, releaseFn]) (by simp) (exec_assign (rvalue_use v15.next.operand) hw6)
  have I6 : Inv rs (Storage m pb off) m m6 fr3.locals :=
    I5.store hs6 (by simp [rs]) (inside 8 _ (by decide)) ⟨_, _, _, rfl⟩
  let fr5 := fr4.next
  have v05 : Val m6 fr5 0 (N + 0) .ptr (.ptr pb off 0) := (v04.of_block_eq (o6 _ (by omega))).next
  obtain ⟨m7, hw7, hs7, own7, rd7, sz7, n7, o7⟩ := bits_field_store (k := 16) (ty := .ptr) (v := .null) v05 own6
    (by rw [sz6, sz5, life_width_ptr]; omega) rfl
  have st7 : program.step orc { mem := m6, made := k4, stack := [fr5], status := .running } =
      { mem := m7, made := k4, stack := [fr5.next], status := .running } :=
    step_stmt (by simp [fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by simp) (exec_assign (rvalue_use operand_null) hw7)
  have I7 : Inv rs (Storage m pb off) m m7 fr3.locals :=
    I6.store hs7 (by simp [rs]) (inside 16 _ (by decide)) ⟨_, _, _, rfl⟩
  -- `mask_`, `size_`, `growth_left_` set to 0.
  let fr6 := fr5.next
  have v06 : Val m7 fr6 0 (N + 0) .ptr (.ptr pb off 0) := (v05.of_block_eq (o7 _ (by omega))).next
  have nx7 : m3.next ≤ m7.next := by rw [n7, n6, n5]; exact u4.next
  obtain ⟨m8, R8, I8, own8, rd8, sz8, lo8, fm8, v08, nx8⟩ := life_zero_field (P := program) (o := orc) (kk := k4)
    (fr := fr6) (x := 2) (b0 := N + 2) (j := 24) I7 v06 (by omega) (by omega) (by omega) own7 plt
    (by rw [sz7, sz6, sz5]; omega)
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn, N])
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by decide)
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
    ⟨48, by simp [rs], by omega⟩
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 2 m7.next }.next.next.next
  obtain ⟨m9, R9, I9, own9, rd9, sz9, lo9, fm9, v09, nx9⟩ := life_zero_field (P := program) (o := orc) (kk := k4)
    (fr := fr7) (x := 3) (b0 := N + 3) (j := 32) I8 v08 (by omega) (by omega) (by omega) own8 plt
    (by rw [sz8, sz7, sz6, sz5]; omega)
    (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
    (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn, N])
    (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by decide)
    (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
    ⟨48, by simp [rs], by omega⟩
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 3 m8.next }.next.next.next
  obtain ⟨m10, R10, I10, own10, rd10, sz10, lo10, fm10, -, -⟩ := life_zero_field (P := program) (o := orc) (kk := k4)
    (fr := fr8) (x := 4) (b0 := N + 4) (j := 40) I9 v09 (by omega) (by omega) (by omega) own9 plt
    (by rw [sz9, sz8, sz7, sz6, sz5]; omega)
    (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
    (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn, N])
    (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn]) (by decide)
    (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
    (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
    ⟨48, by simp [rs], by omega⟩
  let fr9 : Frame := { fr8 with locals := fr8.locals.set 4 m9.next }.next.next.next
  have stE : program.step orc { mem := m10, made := k4, stack := [fr9], status := .running } =
      { mem := m10.release fr9, made := k4, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, releaseFn])
  have R : Reach program orc (releaseFn.call m [.ptr pb off 0] k) _ :=
    R3.trans ⟨n4, hs4⟩ |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans (Reach.one st7)
      |>.trans R8 |>.trans R9 |>.trans R10 |>.trans (Reach.one stE)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I10.release (fr := fr9) rfl
  have relP : (m10.release fr9).blocks pb = m10.blocks pb := release_low (fr := fr9) I10.above plt
  have rP : ∀ o ty, (m10.release fr9).read (.ptr pb o 0) ty = m10.read (.ptr pb o 0) ty := fun o ty =>
    read_of_block_eq relP o 0 ty
  have d8 : ∀ j (ty : MemTy), j + ty.width ≤ 24 → ∀ X, X + 8 ≤ j ∨ j + ty.width ≤ X → X = 24 ∨ X = 32 ∨ X = 40 →
      off + j + ty.width ≤ off + X ∨ off + X + 8 ≤ off + j := fun j ty h X d _ => by omega
  -- The fields `release` leaves, back through the stores.
  have tail : ∀ j (ty : MemTy), j + ty.width ≤ 24 →
      (m10.release fr9).read (.ptr pb (off + j) 0) ty = m7.read (.ptr pb (off + j) 0) ty := fun j ty hj => by
    rw [rP, fm10 _ 0 ty (by omega), fm9 _ 0 ty (by omega), fm8 _ 0 ty (by omega)]
  have f0 : (m10.release fr9).read (.ptr pb off 0) .ptr = some st.memory := by
    have e5 : m5.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
      rw [read_of_block_eq (o5 pb (by omega)), read_of_block_eq (u4.low pb (by omega)),
        read_of_block_eq (e3 pb (by omega) (by omega)), K2.read pb off 0 .ptr (by omega)
          (fun ⟨M0, e⟩ => (hbM M0).2.1 e.symm) (by simp), read_of_block_eq (low1 pb plt)]
    have := tail 0 .ptr (by simp [life_width_ptr])
    rw [Nat.add_zero] at this
    rw [this, life_rd_st hs7 (by simp [life_width_ptr]) (life_rd_st hs6 (by simp [life_width_ptr]) e5)]
    exact h.memory
  have f8 : (m10.release fr9).read (.ptr pb (off + 8) 0) .ptr = some (.ptr g 0 0) := by
    rw [tail 8 .ptr (by simp [life_width_ptr]), life_rd_st hs7 (by simp [life_width_ptr]) rd6]
  have f16 : (m10.release fr9).read (.ptr pb (off + 16) 0) .ptr = some .null := by
    rw [tail 16 .ptr (by simp [life_width_ptr])]; exact rd7
  have f24 : (m10.release fr9).read (.ptr pb (off + 24) 0) u64 = some (.int ((0 : Nat) : Int)) := by
    rw [rP, fm10 _ 0 u64 (by simp [life_width_u64]), fm9 _ 0 u64 (by simp [life_width_u64])]; exact rd8
  have f32 : (m10.release fr9).read (.ptr pb (off + 32) 0) u64 = some (.int ((0 : Nat) : Int)) := by
    rw [rP, fm10 _ 0 u64 (by simp [life_width_u64])]; exact rd9
  have f40 : (m10.release fr9).read (.ptr pb (off + 40) 0) u64 = some (.int ((0 : Nat) : Int)) := by
    rw [rP]; exact rd10
  have GLF : GlobalAt empty_groupGlobal (m10.release fr9) g :=
    life_globalAt_keeps kF (life_reach_globals acc R) glt nsg apg glob
  obtain ⟨einv, eprobe, euniq, ecount⟩ := emptyState_inv st.memory
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨kF.owned pb plt nsp own, by rw [(kF.root pb _ plt nsp own.root).2.1]; exact h.fits,
    pg, GLF, f0, h.memoryPtr, f24, f32, f40, einv, eprobe, euniq, life_emptyGroup_bits st.memory,
    fun i hi => absurd hi (Nat.not_lt_zero _), ecount, fun i hi => absurd hi (Nat.not_lt_zero _),
    Or.inl ⟨rfl, rfl, f8, f16, fun i hi => by rw [Nat.zero_add]; exact GLF.emptyGroup i hi, fun _ => rfl⟩⟩,
    kF, fun hb' hs => ?_, freshF, deadF, nextF⟩
  obtain ⟨M0, rfl⟩ := stor hb' hs
  have hlt := hbN M0
  have hpb := (hbM M0).2.1
  rw [release_low (fr := fr9) I10.above hlt, lo10 _ hlt hpb, lo9 _ hlt hpb, lo8 _ hlt hpb, o7 _ hpb, o6 _ hpb,
    o5 _ (by omega), u4.low _ (by omega), e3 _ (by omega) (by omega)]
  exact fr2d M0

theorem dtor_correct (pb off g : Nat) (st : MapState) :
    Triple program _MapFn (MapPre pb off g st []) (DtorPost pb off) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := h.own.1; rw [fresh pb le] at this; cases this
  have acc : _MapFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, _MapFn, MemTy.admits]
  let rs : List (Value × Nat) := [(.ptr pb off 0, 48)]
  let mE := (m.allocLocals _MapFn.locals [.ptr pb off 0]).1
  let fr := entry _MapFn m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv rs (Storage m pb off) m mE fr.locals := Inv.enter fresh
  have low : ∀ b, b < m.next → mE.blocks b = m.blocks b := fun b lt => enter_low lt
  have hE : MapAt mE pb off g st :=
    h.locKeep' fresh (fun b o ty lt => read_of_block_eq (low b lt) o 0 ty)
      (fun b lt ow => ⟨ow.of_block_eq (low b lt), by rw [low b lt]⟩) (fun b lt => by rw [low b lt])
      (bits_globals_allocLocals _ _)
  have stE : ∀ b, Storage mE pb off b → Storage m pb off b := fun b ⟨⟨M, r, p⟩, e⟩ =>
    ⟨⟨M, by rw [← read_of_block_eq (low pb plt)]; exact r, p⟩, by rw [← read_of_block_eq (low pb plt)]; exact e⟩
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
    (dest := none) (life_release_correct pb off g st) rfl rfl (by simp [fr, _MapFn, releaseFn])
    (operands_cons v0.operand operands_nil) life_finds2.2.2.2 ⟨enter_fresh fresh, rfl, hE⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨-, K1, fr1, fresh1, dead1, next1⟩ := hp1
  replace K1 : KeepsOut mE.next mE m1 [(.ptr pb off 0, 48)] (Storage mE pb off) := K1
  replace dead1 : m1.DeadFrom mE.next := dead1
  replace next1 : mE.next ≤ m1.next := next1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv rs (Storage m pb off) m m1 fr.locals := I0.call (K1.weaken (by simp [rs]) stE) dead1 fresh1 next1
  have st1 : program.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := releaseFn.name) (args := [.copy (.var 0)]) (by simp [fr, _MapFn, releaseFn])
  have st2 : program.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr, _MapFn])
  have R : Reach program orc (_MapFn.call m [.ptr pb off 0] k) _ :=
    (⟨n1, by rw [enter_call k acc]; exact hs1⟩ : Reach program orc _ { mem := m1, made := k1, stack := [fr], status := .ret none })
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  refine (R.trans (Reach.one st1) |>.trans (Reach.one st2)).done (r := .ret none) ⟨rfl, rfl⟩
    ⟨kF, fun hb hs => ?_, freshF, deadF, nextF⟩
  have hsE : Storage mE pb off hb := ⟨⟨_, by rw [read_of_block_eq (low pb plt)]; exact hs.1.choose_spec.1, hs.1.choose_spec.2⟩,
    by rw [read_of_block_eq (low pb plt)]; exact hs.2⟩
  have d1 := fr1 hb hsE
  by_cases hm : hb ∈ fr.next.locals
  · exact Mem.release_local _ _ hm
  · rw [Mem.release_other _ _ hm]; exact d1

end TbcHeap.Lowered.MapInt
