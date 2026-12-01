import TbcHeap.MapLocate
import TbcHeap.Flow
import TbcDs.MapIter

/-!
# `ds::Map`'s iterator

`Group::leadingEmptyOrRemoved`, `Iterator::skip()`, the iterator's constructor, `Map::begin()`,
`Iterator::operator*` and `Iterator::operator->`, as `TbcHeap/Lowered/MapInt.lean` holds them, against
the model of iteration in `TbcDs/MapIter.lean`.

## The representation

An iterator is 16 bytes, `control_` at `+0` and `entry_` at `+8`. `IterAt m ib io cb ep p`: the one
at `io` in block `ib` is at slot `p` of a table whose control bytes start at block `cb` and whose
entries start at `ep`: `control_` is `cb` at `p`, `entry_` is `ep` plus `p` entries (null when `ep`
is, the empty map's). `Table m cb ep s`: block `cb`, reached only through its root, holds the `mask + 8`
control bytes of the model `s` from its start, and `ep` is null, for the empty map, or points to room
for `mask` entries. Positions are the model's (`TbcDs.MapM.Pos`): a full slot, or `mask`, the sentinel,
where `end()` points with `entry_` at the end of the entries; `operator++` (`++control_`, `++entry_`,
`skip()`) moves an `IterAt` at `p` to one at `p + 1` and then as `skip` does, so it fits the same
predicate. `MapIterAt` names the `Map`'s own `control_` and `entries_` as `cb` and `ep`.

## What is proven

- `leadingEmptyOrRemoved_correct`: the count of empty or removed slots the group starts with, up to 8
  (`leadW_wordOf`).
- `skip_correct`: the loop over groups ends at `TbcDs.MapM.skip` of the position it starts at, and
  writes only the iterator's 16 bytes. The loop follows the model: each group skips a run of empty
  or removed slots (`TbcDs.MapM.skip_run`), by induction on the slots left to the sentinel.
- `ctor_correct`: the constructor stores both pointers and skips.
- `begin_correct`: `begin()` constructs the iterator at the result's place at `TbcDs.MapM.begin`.
- `deref_correct`, `arrow_correct`: `operator*` and `operator->` return the slot's entry, whose key and
  value are the model's `get`, and trap at the sentinel, as `get` does; they only load.
-/

namespace TbcHeap.Lowered.MapIter

open TbcHeap.Flow

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8 SpanCtorPre SpanCtorPost)
open TbcHeap.Lowered.MapInt
open TbcDs (Ctrl)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `Group::leadingEmptyOrRemoved` -/

/-- The word whose bit `8 * r` is set when byte `r` is neither empty nor removed:
`(word | ~(word >> 7)) & low_bits`. -/
def leadX (w : Nat) : Nat := (w ||| (ones ^^^ w / 2 ^ 7)) &&& lowBits

/-- `Group::leadingEmptyOrRemoved(word)`: `(countr_zero(leadX word) + 1) >> 3`. -/
def leadW (w : Nat) : Nat := (ctzW (leadX w) + 1) / 8

theorem lowBits_testBit (i : Nat) : lowBits.testBit i = (decide (i < 64) && decide (i % 8 = 0)) := by
  by_cases hi : i < 64
  · revert i; unfold lowBits; decide
  · rw [bits_testBit_ge (by decide) (by omega)]; simp [hi]

theorem leadX_testBit (w i : Nat) : (leadX w).testBit i =
    (decide (i < 64) && decide (i % 8 = 0) && (w.testBit i || !(w.testBit (i + 7)))) := by
  unfold leadX
  rw [Nat.testBit_and, lowBits_testBit, Nat.testBit_or, Nat.testBit_xor, Nat.testBit_div_two_pow]
  by_cases hi : i < 64
  · rw [bits_testBit_ones hi]; cases w.testBit i <;> cases w.testBit (i + 7) <;> simp [hi]
  · simp [hi]

/-- Bit `8 * r` of `leadX` of a group's word: byte `r` is neither empty nor removed. -/
theorem leadX_byte (c : Nat → Ctrl) (hc : ∀ r < 8, ∀ b, c r = .full b → b < 128) {r : Nat} (hr : r < 8) :
    (leadX (wordOf c)).testBit (8 * r) = !(c r).isFree := by
  rw [leadX_testBit]
  simp only [show 8 * r < 64 by omega, show 8 * r % 8 = 0 by omega, decide_true, Bool.true_and]
  rw [show 8 * r = 8 * r + 0 by omega, bits_wordOf_testBit c hr (by decide),
    show 8 * r + 0 + 7 = 8 * r + 7 by omega, bits_wordOf_testBit c hr (by decide), bits_ctrl_top _ (hc r hr)]
  have := hc r hr
  revert this
  cases c r with
  | full b => intro _; simp [Ctrl.isFree, Ctrl.isFull]
  | _ => intro _; decide

theorem leadX_lt (w : Nat) : leadX w < 2 ^ 64 := Nat.and_lt_two_pow _ (by decide)

theorem leadW_lt (w : Nat) : leadW w ≤ 8 := by
  have := ctzW_le (leadX w); unfold leadW; omega

/-- **`leadingEmptyOrRemoved` of a group's word**: the bytes before it are empty or removed, and the one
at it, when it is below 8, is not. -/
theorem leadW_wordOf (c : Nat → Ctrl) (hc : ∀ r < 8, ∀ b, c r = .full b → b < 128) :
    leadW (wordOf c) ≤ 8 ∧ (∀ j < leadW (wordOf c), (c j).isFree = true) ∧
      (leadW (wordOf c) < 8 → (c (leadW (wordOf c))).isFree = false) := by
  have hb : ∀ {r}, r < 8 → (leadX (wordOf c)).testBit (8 * r) = !(c r).isFree := fun hr => leadX_byte c hc hr
  by_cases h : ∃ r < 8, (c r).isFree = false
  · obtain ⟨r, hr, hf⟩ := h
    obtain ⟨lt, ht, lo⟩ := bits_trailingZeros 64 (leadX (wordOf c)) ⟨8 * r, by omega, by rw [hb hr, hf]; rfl⟩
    have ne : leadX (wordOf c) ≠ 0 := fun e => by rw [e, Nat.zero_testBit] at ht; cases ht
    generalize hT : trailingZeros 64 (leadX (wordOf c)) = T at lt ht lo
    have h8 : T % 8 = 0 := by
      rw [leadX_testBit] at ht
      simp only [Bool.and_eq_true, decide_eq_true_eq] at ht
      exact ht.1.2
    have hl : leadW (wordOf c) = T / 8 := by
      unfold leadW ctzW; rw [ite_eq_right ne, hT]; omega
    rw [hl]
    refine ⟨by omega, fun j hj => ?_, fun _ => ?_⟩
    · have := lo (8 * j) (by omega)
      rw [hb (by omega)] at this
      simpa using this
    · have := hb (r := T / 8) (by omega)
      rw [show 8 * (T / 8) = T by omega, ht] at this
      simpa using this.symm
  · have all : ∀ r < 8, (c r).isFree = true := fun r hr => by
      cases e : (c r).isFree
      · exact absurd ⟨r, hr, e⟩ h
      · rfl
    have z : leadX (wordOf c) = 0 := Nat.eq_of_testBit_eq fun i => by
      rw [Nat.zero_testBit]
      by_cases hi : i < 64 ∧ i % 8 = 0
      · rw [show i = 8 * (i / 8) by omega, hb (by omega), all _ (by omega)]; rfl
      · rw [leadX_testBit]
        by_cases h1 : i < 64 <;> simp [h1] <;> omega
    have hl : leadW (wordOf c) = 8 := by unfold leadW ctzW; rw [z]; rfl
    rw [hl]
    exact ⟨Nat.le_refl _, all, fun h => absurd h (Nat.lt_irrefl _)⟩

theorem add32_eval {a : Nat} (ha : a ≤ 64) :
    TbcCore.BinOp.eval .add ⟨32, true⟩ (a : Int) 1 = .ok ((a + 1 : Nat) : Int) := by
  have w : ∀ x : Int, 0 ≤ x → x ≤ 65 → (⟨32, true⟩ : IntTy).wrap x = x := fun x h1 h2 => by
    simp only [IntTy.wrap, ite_true]
    exact Int.bmod_eq_of_le (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, w a (by omega) (by omega), w 1 (by omega) (by omega)]
  rw [w _ (by omega) (by omega)]; push_cast; rfl

set_option maxHeartbeats 1600000 in
theorem leadingEmptyOrRemoved_correct (P : Program) (found_ctz : P.find countr_zeroFn.name = some countr_zeroFn)
    (spec_ctz : ∀ x, Triple P countr_zeroFn (WordPre x) (RetPost (.int (ctzW x)))) (w : Nat) :
    Triple P leadingEmptyOrRemovedFn (WordPre w) (RetPost (.int (leadW w))) := by
  intro orc m vs k ⟨fresh, hvs, hw⟩
  subst hvs
  have acc : leadingEmptyOrRemovedFn.accepts [.int w] = true := by
    simp [Func.accepts, leadingEmptyOrRemovedFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals leadingEmptyOrRemovedFn.locals [.int w]).1
  let fr := entry leadingEmptyOrRemovedFn m
  have nE : mE.next = N + 9 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) u64 (.int w) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`; `word >> 7` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) F0 rfl rfl rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have h1 : w / 2 ^ 7 < 2 ^ 64 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hw
  obtain ⟨m2, st2, F2, v1, e2, T2, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr1)
    (v := .int ((w / 2 ^ 7 : Nat) : Int)) F1 s1 (by omega) rfl
    (bits_rvalue_shift v0a.int (int_const 7) (bits_shr64 (n := 7) hw (by decide))) (holds64 h1)
  have v0b := T2 0 _ _ _ (by omega) v0a
  -- `live 2`; `~(word >> 7)` into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr2) (x := 2)
    (b0 := N + 2) F2 rfl rfl rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v0c := T3 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  have h2 : ones ^^^ w / 2 ^ 7 < 2 ^ 64 := Nat.xor_lt_two_pow (by decide) h1
  obtain ⟨m4, st4, F4, v2, e4, T4, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr3)
    (v := .int ((ones ^^^ w / 2 ^ 7 : Nat) : Int)) F3 s2 (by omega) rfl
    (by rw [rvalue_bitop' v1c.int (int_const _), bits_xor_ones h1]) (holds64 h2)
  have v0d := T4 0 _ _ _ (by omega) v0c
  -- `live 3`; `word | ~(word >> 7)` into it.
  let fr4 := fr3.next
  obtain ⟨m5, st5, F5, s3, e5, T5, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr4) (x := 3)
    (b0 := N + 3) F4 rfl rfl rfl
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 3 m4.next }.next
  have v0e := T5 0 _ _ _ (by decide) (by omega) (by omega) v0d
  have v2e := T5 2 _ _ _ (by decide) (by omega) (by omega) v2
  have h3 : w ||| (ones ^^^ w / 2 ^ 7) < 2 ^ 64 := Nat.or_lt_two_pow hw h2
  obtain ⟨m6, st6, F6, v3, e6, T6, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr5)
    (v := .int ((w ||| (ones ^^^ w / 2 ^ 7) : Nat) : Int)) F5 s3 (by omega) rfl
    (by rw [rvalue_bitop' v0e.int v2e.int, bits_bitop64 .or hw h2]) (holds64 h3)
  -- `live 4`; `& low_bits` into it.
  let fr6 := fr5.next
  obtain ⟨m7, st7, F7, s4, e7, T7, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr6) (x := 4)
    (b0 := N + 4) F6 rfl rfl rfl
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 4 m6.next }.next
  have v3g := T7 3 _ _ _ (by decide) (by omega) (by omega) v3
  have h4 := leadX_lt w
  obtain ⟨m8, st8, F8, v4, e8, T8, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr7)
    (v := .int (leadX w : Int)) F7 s4 (by omega) rfl
    (by rw [rvalue_bitop' v3g.int (int_const _)]
        exact congrArg (fun n => Res.ok (m7, Value.int n)) (bits_bitop64 .and (b := lowBits) h3 (by decide)))
    (holds64 h4)
  -- `live 5`; `countr_zero` into it.
  let fr8 := fr7.next
  obtain ⟨m9, st9, F9, s5, e9, T9, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr8) (x := 5)
    (b0 := N + 5) (ty := i32) F8 rfl rfl rfl
  let fr9 : Frame := { fr8 with locals := fr8.locals.set 5 m8.next }.next
  have v4i := T9 4 _ _ _ (by decide) (by omega) (by omega) v4
  have hz := ctzW_le (leadX w)
  obtain ⟨m10, k10, u10, R10⟩ := bits_call_ret (o := orc) (k := k) (fr := fr9) (dest := some (.var 5))
    (spec_ctz (leadX w)) rfl (operands_cons v4i.operand operands_nil) found_ctz ⟨F9.inv.fresh, rfl, h4⟩
  obtain ⟨m11, st11, F11, v5, e11, -, -⟩ := resume_step (P := P) (o := orc) (k := k10) (fr := fr9)
    (g := countr_zeroFn.name) (args := [.copy (.var 4)]) (v := .int ((ctzW (leadX w) : Nat) : Int)) F9 u10 s5
    (by omega) (by omega) rfl (bits_holds32 hz)
  -- `live 6`; `+ 1` into it.
  let fr11 := fr9.next
  obtain ⟨m12, st12, F12, s6, e12, T12, -⟩ := live_step (P := P) (o := orc) (k := k10) (fr := fr11) (x := 6)
    (b0 := N + 6) (ty := i32) F11 rfl rfl rfl
  let fr12 : Frame := { fr11 with locals := fr11.locals.set 6 m11.next }.next
  have v5l := T12 5 _ _ _ (by decide) (by omega) (by omega) v5
  obtain ⟨m13, st13, F13, v6, e13, -, -⟩ := assign_step (P := P) (o := orc) (k := k10) (fr := fr12)
    (v := .int ((ctzW (leadX w) + 1 : Nat) : Int)) F12 s6 (by omega) rfl
    (rvalue_binop' v5l.int (int_const 1) (add32_eval hz)) (by
      simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  -- `live 7`; as `uint64_t` into it.
  let fr13 := fr12.next
  obtain ⟨m14, st14, F14, s7, e14, T14, -⟩ := live_step (P := P) (o := orc) (k := k10) (fr := fr13) (x := 7)
    (b0 := N + 7) F13 rfl rfl rfl
  let fr14 : Frame := { fr13 with locals := fr13.locals.set 7 m13.next }.next
  have v6n := T14 6 _ _ _ (by decide) (by omega) (by omega) v6
  obtain ⟨m15, st15, F15, v7, e15, -, -⟩ := assign_step (P := P) (o := orc) (k := k10) (fr := fr14)
    (v := .int ((ctzW (leadX w) + 1 : Nat) : Int)) F14 s7 (by omega) rfl
    (rvalue_cast_eq v6n.int (wrap64 (by omega))) (holds64 (by omega))
  -- `live 8`; `>> 3` into it; returned.
  let fr15 := fr14.next
  obtain ⟨m16, st16, F16, s8, e16, T16, -⟩ := live_step (P := P) (o := orc) (k := k10) (fr := fr15) (x := 8)
    (b0 := N + 8) F15 rfl rfl rfl
  let fr16 : Frame := { fr15 with locals := fr15.locals.set 8 m15.next }.next
  have v7p := T16 7 _ _ _ (by decide) (by omega) (by omega) v7
  obtain ⟨m17, st17, F17, v8, e17, -, -⟩ := assign_step (P := P) (o := orc) (k := k10) (fr := fr16)
    (v := .int (leadW w : Int)) F16 s8 (by omega) rfl
    (bits_rvalue_shift v7p.int (int_const 3) (bits_shr64 (n := 3) (by omega) (by decide))) (holds64 (by
      unfold leadW; omega))
  obtain ⟨st18, U⟩ := ret_step (P := P) (o := orc) (k := k10) (fr := fr16.next) F17 v8 rfl
  have R : Reach P orc (leadingEmptyOrRemovedFn.call m [.int w] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6)
      |>.trans (Reach.one st7) |>.trans (Reach.one st8) |>.trans (Reach.one st9) |>.trans R10
      |>.trans (Reach.one st11) |>.trans (Reach.one st12) |>.trans (Reach.one st13)
      |>.trans (Reach.one st14) |>.trans (Reach.one st15) |>.trans (Reach.one st16)
      |>.trans (Reach.one st17) |>.trans (Reach.one st18)
  exact R.done (r := .ret (some (.int (leadW w)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-! ## The representation -/

/-- The iterator at `io` in block `ib` is at slot `p` of the table whose control bytes start at block `cb`
and whose entries start at `ep`: `control_` is `cb` at `p`, `entry_` is `ep` plus `p` entries. -/
def IterAt (m : Mem) (ib io cb : Nat) (ep : Value) (p : Nat) : Prop :=
  m.read (.ptr ib io 0) .ptr = some (.ptr cb p 0) ∧ m.read (.ptr ib (io + 8) 0) .ptr = some (ep.shift (8 * p))

/-- What an iterator reads of its table: block `cb`, reached only through its root, holds the `mask + 8`
control bytes of `s` from its start, `s` keeps `Inv` and its full bytes are below 128; `ep` is null,
for the empty map, or points into a block reached only through its root with room for `mask`
entries, which the iterator's `entry_` moves over. -/
structure Table (m : Mem) (cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) : Prop where
  own : m.Own cb
  size : s.mask + 8 ≤ (m.blocks cb).size
  ctrl : CtrlAt m cb 0 s
  inv : s.Inv
  bits : ∀ i < s.mask + 8, ∀ b, s.control i = .full b → b < 128
  ents : (ep = .null ∧ s.mask = 0) ∨ ∃ eb eo, ep = .ptr eb eo 0 ∧ m.Own eb ∧ eo + 8 * s.mask ≤ (m.blocks eb).size

/-- The iterator at `io` in block `ib` is at slot `p` of the `Map` at `off` in block `pb`: its pointers
are the `Map`'s `control_` and `entries_` moved to slot `p`. -/
def MapIterAt (m : Mem) (ib io pb off p : Nat) : Prop :=
  ∃ cb ep, m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr cb 0 0) ∧ m.read (.ptr pb (off + 16) 0) .ptr = some ep ∧
    IterAt m ib io cb ep p

/-- The table a `Map` holds is what its iterators read. -/
theorem mapTable {m : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) {cb : Nat} {ep : Value}
    (hc : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr cb 0 0)) (he : m.read (.ptr pb (off + 16) 0) .ptr = some ep) :
    Table m cb ep st.map := by
  rcases h.storage with ⟨h0, -, rc, re, ctl, -⟩ | ⟨-, -, -, hb, -, -, rc, re, S⟩
  · rw [hc] at rc; cases rc
    rw [he] at re; cases re
    obtain ⟨-, own, sz, -⟩ := h.global
    exact ⟨own, by rw [sz, h0]; exact Nat.le_refl _, ctl, h.inv, h.bits, Or.inl ⟨rfl, h0⟩⟩
  · rw [hc] at rc; cases rc
    rw [he] at re; cases re
    exact ⟨S.own, by rw [S.size]; omega, S.ctrl, h.inv, h.bits,
      Or.inr ⟨cb, st.map.mask + 9, rfl, S.own, by rw [S.size]; omega⟩⟩

/-- A full slot's entry, which an iterator at it points to: in the `Map`'s storage, its key and value
read there. -/
theorem mapEntry {m : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) {cb : Nat} {ep : Value}
    (hc : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr cb 0 0)) (he : m.read (.ptr pb (off + 16) 0) .ptr = some ep)
    {i : Nat} (hi : i < st.map.mask) (hf : (st.map.control i).isFull = true) :
    ∃ k w, st.map.entries i = some (k, w) ∧ Storage m pb off cb ∧ ep.shift (8 * i) = .ptr cb (st.map.mask + 9 + 8 * i) 0 ∧
      m.read (ep.shift (8 * i)) i32 = some (.int k) ∧ m.read ((ep.shift (8 * i)).shift 4) i32 = some (.int w) := by
  rcases h.storage with ⟨h0, -⟩ | ⟨h7, -, -, hb, -, -, rc, re, S⟩
  · omega
  · rw [hc] at rc; cases rc
    rw [he] at re; cases re
    obtain ⟨⟨k, w⟩, hkw⟩ := Option.isSome_iff_exists.mp (h.inv.2.2.2 i hi hf)
    obtain ⟨r1, r2⟩ := S.entries i hi k w hkw
    exact ⟨k, w, hkw, ⟨⟨st.map.mask, h.mask, by omega⟩, hc⟩, rfl, r1, r2⟩

/-! ## `operator*` and `operator->` -/

/-- What `operator*` and `operator->` need: `this`, an iterator in a block reached only through its root,
at a position of the `Map` at `off` in block `pb`. -/
def DerefPre (ib io pb off g : Nat) (st : MapState) (p : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr ib io 0] ∧ m.Own ib ∧ MapAt m pb off g st ∧ MapIterAt m ib io pb off p ∧ st.map.Pos p

/-- It returns a pointer to the slot's entry in the `Map`'s storage, whose key and value are the model's
`get`; at the sentinel, where `get` traps, it traps. It only loads. -/
def DerefPost (pb off g : Nat) (st : MapState) (p : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => Loads m m' ∧ MapAt m' pb off g st ∧
      ∃ k w hb, st.map.get p = .ok (k, w) ∧ Storage m pb off hb ∧ v = .ptr hb (st.map.mask + 9 + 8 * p) 0 ∧
        m'.read v i32 = some (.int k) ∧ m'.read (v.shift 4) i32 = some (.int w)
  | .trap, m' => st.map.get p = .trap ∧ KeepsAll m.next m m'
  | _, _ => False

theorem ctrlByte_sentinel (c : Ctrl) : ctrlByte c = -1 ↔ c = .sentinel := by
  cases c <;> simp [ctrlByte] <;> omega

theorem ctrlByte_bounds {c : Ctrl} (hc : ∀ b, c = .full b → b < 128) : -128 ≤ ctrlByte c ∧ ctrlByte c < 128 := by
  cases c with
  | full b => have := hc b rfl; simp [ctrlByte]; omega
  | _ => simp [ctrlByte]

theorem wrap32_byte {x : Int} (h1 : -128 ≤ x) (h2 : x < 128) : (⟨32, true⟩ : IntTy).wrap x = x := by
  simp only [IntTy.wrap, ite_true]
  exact Int.bmod_eq_of_le (by omega) (by omega)

theorem ne32_eval {a : Int} (h1 : -128 ≤ a) (h2 : a < 128) :
    TbcCore.BinOp.eval .ne ⟨32, true⟩ a (-1) = .ok (if a ≠ -1 then 1 else 0) := by
  simp only [TbcCore.BinOp.eval, wrap32_byte h1 h2, wrap32_byte (x := -1) (by omega) (by omega)]
  by_cases e : a = -1 <;> simp [e]

theorem admits32_byte {x : Int} (h1 : -128 ≤ x) (h2 : x < 128) : (i32 : MemTy).admits (.int x) = true := by
  simp [MemTy.admits, TbcCore.IntTy.holds]; omega

/-- A run's memory names the globals as its start's. -/
theorem reach_globals {P : Program} {o : Oracle} {s s' : State} (h : Reach P o s s') :
    s'.mem.globals = s.mem.globals := by
  obtain ⟨n, rfl⟩ := h; exact TbcHeap.LoadFrame.run_globals n s

/-- The first block of `operator*` and `operator->`. -/
def derefHead : Block :=
  { stmts := [.live 1, .assign (.var 1) (.use (.copy (.«at» 0 0 .ptr))), .live 2,
    .assign (.var 2) (.cast ⟨32, true⟩ (.copy (.«at» 1 0 (.int ⟨8, true⟩)))), .live 3,
    .assign (.var 3) (.cast ⟨32, true⟩ (.const (-1))), .live 4,
    .assign (.var 4) (.binop .ne ⟨32, true⟩ (.copy (.var 2)) (.copy (.var 3)))],
    term := .branch (.copy (.var 4)) 2 1, unwind := none }

/-- The shared start of `operator*` and `operator->`: `*control_ != sentinel`, branched on. -/
theorem deref_head (P : Program) (f : Func)
    (hl : f.locals = [.val .ptr, .val .ptr, .val i32, .val i32, .val (.int ⟨1, false⟩)] ∨
      f.locals = [.val .ptr, .val .ptr, .val i32, .val i32, .val (.int ⟨1, false⟩), .val .ptr])
    (hb0 : f.blocks[0]? = some derefHead)
    {ib io cb p : Nat} {c : Ctrl} (hc : ∀ b, c = .full b → b < 128) (o : Oracle) (m : Mem) (k : Nat)
    (fresh : m.Fresh) (own_i : m.Own ib) (own_c : m.Own cb)
    (ri : m.read (.ptr ib io 0) .ptr = some (.ptr cb p 0)) (rc : m.read (.ptr cb p 0) i8 = some (.int (ctrlByte c)))
    (acc : f.accepts [.ptr ib io 0] = true) :
    ∃ m' fr', Reach P o (f.call m [.ptr ib io 0] k)
        { mem := m', made := k, stack := [fr'], status := .running } ∧ Fr m m' fr'.locals ∧
      fr'.func = f ∧ fr'.block = (if c ≠ .sentinel then 2 else 1) ∧ fr'.index = 0 ∧
      Val m' fr' 0 m.next .ptr (.ptr ib io 0) ∧ ∀ x, 5 ≤ x → fr'.locals[x]? = (entry f m).locals[x]? := by
  obtain ⟨cl, cu⟩ := ctrlByte_bounds hc
  let N := m.next
  let mE := (m.allocLocals f.locals [.ptr ib io 0]).1
  let fr := entry f m
  have nE : mE.next = N + f.locals.length := by rw [enter_next]
  have len : 5 ≤ f.locals.length := by rcases hl with h | h <;> rw [h] <;> decide
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr ib io 0) := enter_param (by rcases hl with h | h <;> rw [h] <;> rfl) rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  have loc : ∀ x, x < 5 → fr.locals[x]? = some (N + x) := fun x hx => by
    simp only [fr, entry]; rw [List.getElem?_range' (by omega)]; simp [N]
  have lt : ∀ x ty, (x = 1 ∧ ty = MemTy.ptr) ∨ (x = 2 ∧ ty = i32) ∨ (x = 3 ∧ ty = i32) ∨
      (x = 4 ∧ ty = .int ⟨1, false⟩) → f.locals[x]? = some (.val ty) := by
    intro x ty h
    rcases hl with e | e <;> rw [e] <;> rcases h with ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ <;> rfl
  have st : ∀ i st, derefHead.stmts[i]? = some st →
      ∀ fr' : Frame, fr'.func = f → fr'.block = 0 → fr'.index = i → fr'.stmt? = some st := by
    intro i st h fr' e1 e2 e3
    simp only [Frame.stmt?, e1, e2, e3, hb0, Option.bind_some]; exact h
  have bi : m.blocks ib = mE.blocks ib := (enter_low (Flow.own_lt own_i fresh)).symm
  have bc : m.blocks cb = mE.blocks cb := (enter_low (Flow.own_lt own_c fresh)).symm
  have ilt := Flow.own_lt own_i fresh
  have clt := Flow.own_lt own_c fresh
  -- `live 1`; `control_` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := o) (k := k) (fr := fr) (x := 1)
    (b0 := N + 1) (ty := .ptr) F0 (st 0 _ rfl fr rfl rfl rfl) (loc 1 (by decide)) (lt 1 _ (by simp))
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have own_i1 : m1.Own ib := Mem.Own.of_block_eq (by rw [F1.low ib ilt]) own_i
  have own_c1 : m1.Own cb := Mem.Own.of_block_eq (by rw [F1.low cb clt]) own_c
  obtain ⟨m2, st2, F2, v1, e2, T2, -⟩ := assign_step (P := P) (o := o) (k := k) (fr := fr1)
    (v := .ptr cb p 0) F1 s1 (by omega) (st 1 _ rfl fr1 rfl rfl rfl)
    (rvalue_use (Flow.op_at v0a own_i1 (by rw [Nat.add_zero, read_of_block_eq (F1.low ib ilt)]; exact ri))) rfl
  have v0b := T2 0 _ _ _ (by omega) v0a
  -- `live 2`; the control byte into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := live_step (P := P) (o := o) (k := k) (fr := fr2) (x := 2)
    (b0 := N + 2) (ty := i32) F2 (st 2 _ rfl fr2 rfl rfl rfl) (by simp [fr2, fr1, loc 2 (by decide)])
    (lt 2 _ (by simp))
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v0c := T3 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  have own_c3 : m3.Own cb := Mem.Own.of_block_eq (by rw [F3.low cb clt]) own_c
  obtain ⟨m4, st4, F4, v2, e4, T4, -⟩ := assign_step (P := P) (o := o) (k := k) (fr := fr3)
    (v := .int (ctrlByte c)) F3 s2 (by omega) (st 3 _ rfl fr3 rfl rfl rfl)
    (rvalue_cast_eq (int_of_operand (Flow.op_at v1c own_c3
      (by rw [Nat.add_zero, read_of_block_eq (F3.low cb clt)]; exact rc))) (wrap32_byte cl cu)) (admits32_byte cl cu)
  have v0d := T4 0 _ _ _ (by omega) v0c
  -- `live 3`; -1 into it.
  let fr4 := fr3.next
  obtain ⟨m5, st5, F5, s3, e5, T5, -⟩ := live_step (P := P) (o := o) (k := k) (fr := fr4) (x := 3)
    (b0 := N + 3) (ty := i32) F4 (st 4 _ rfl fr4 rfl rfl rfl) (by simp [fr4, fr3, fr2, fr1, loc 3 (by decide)])
    (lt 3 _ (by simp))
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 3 m4.next }.next
  have v0e := T5 0 _ _ _ (by decide) (by omega) (by omega) v0d
  have v2e := T5 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m6, st6, F6, v3, e6, T6, -⟩ := assign_step (P := P) (o := o) (k := k) (fr := fr5)
    (v := .int (-1)) F5 s3 (by omega) (st 5 _ rfl fr5 rfl rfl rfl)
    (rvalue_cast_eq (int_const _) (wrap32_byte (by omega) (by omega))) (admits32_byte (by omega) (by omega))
  have v0f := T6 0 _ _ _ (by omega) v0e
  have v2f := T6 2 _ _ _ (by omega) v2e
  -- `live 4`; `!=` into it.
  let fr6 := fr5.next
  obtain ⟨m7, st7, F7, s4, e7, T7, -⟩ := live_step (P := P) (o := o) (k := k) (fr := fr6) (x := 4)
    (b0 := N + 4) (ty := .int ⟨1, false⟩) F6 (st 6 _ rfl fr6 rfl rfl rfl)
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, loc 4 (by decide)]) (lt 4 _ (by simp))
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 4 m6.next }.next
  have v0g := T7 0 _ _ _ (by decide) (by omega) (by omega) v0f
  have v2g := T7 2 _ _ _ (by decide) (by omega) (by omega) v2f
  have v3g := T7 3 _ _ _ (by decide) (by omega) (by omega) v3
  obtain ⟨m8, st8, F8, v4, e8, T8, -⟩ := assign_step (P := P) (o := o) (k := k) (fr := fr7)
    (v := .int (if c ≠ .sentinel then 1 else 0)) F7 s4 (by omega) (st 7 _ rfl fr7 rfl rfl rfl)
    (rvalue_binop' v2g.int v3g.int (by
      rw [ne32_eval cl cu]
      by_cases e : c = .sentinel
      · subst e; rfl
      · simp [e, show ctrlByte c ≠ -1 from fun h => e ((ctrlByte_sentinel c).mp h)]))
    (TbcHeap.Lowered.MapInt.LocateProof.admitsBool (by split <;> simp))
  have v0h := T8 0 _ _ _ (by omega) v0g
  have st9 := Flow.branch_step (P := P) (o := o) (k := k) (c := decide (c ≠ .sentinel)) (yes := 2) (no := 1)
    (fr := fr7.next) (by simpa using v4)
    (by simp only [Frame.term?, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, entry, Frame.next, hb0, Option.bind_some]; rfl)
  refine ⟨m8, _, (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2)
      |>.trans (Reach.one st3) |>.trans (Reach.one st4) |>.trans (Reach.one st5)
      |>.trans (Reach.one st6) |>.trans (Reach.one st7) |>.trans (Reach.one st8)
      |>.trans (Reach.one st9), F8, rfl, ?_, rfl, v0h.jump _, fun x hx => ?_⟩
  · by_cases e : c = .sentinel <;> simp [e, Frame.jump]
  · simp only [Frame.jump, fr7, fr6, fr5, fr4, fr3, fr2, fr1, Frame.next]
    rw [List.getElem?_set_ne (by omega), List.getElem?_set_ne (by omega), List.getElem?_set_ne (by omega),
      List.getElem?_set_ne (by omega)]

/-- What the start leaves of the iterator's position: the slot is below `mask` and full, or it is
the sentinel; its entry when full. -/
theorem deref_facts {m : Mem} {ib io pb off g : Nat} {st : MapState} {p : Nat}
    (hmap : MapAt m pb off g st) (hit : MapIterAt m ib io pb off p) (pos : st.map.Pos p) :
    ∃ cb ep, Table m cb ep st.map ∧ IterAt m ib io cb ep p ∧ p ≤ st.map.mask ∧
      m.read (.ptr cb p 0) i8 = some (.int (ctrlByte (st.map.control p))) ∧
      (st.map.control p ≠ .sentinel → ∃ k w, st.map.get p = .ok (k, w) ∧ Storage m pb off cb ∧
        ep.shift (8 * p) = .ptr cb (st.map.mask + 9 + 8 * p) 0 ∧
        m.read (ep.shift (8 * p)) i32 = some (.int k) ∧ m.read ((ep.shift (8 * p)).shift 4) i32 = some (.int w)) := by
  obtain ⟨cb, ep, hc, he, hit⟩ := hit
  have T := mapTable hmap hc he
  have pm : p ≤ st.map.mask := by rcases pos with e | ⟨lt, -⟩ <;> omega
  refine ⟨cb, ep, T, hit, pm, by have := T.ctrl p (by omega); rwa [Nat.zero_add] at this, fun ne => ?_⟩
  rcases pos with e | ⟨lt, hf⟩
  · subst e; exact absurd T.inv.2.1 ne
  · obtain ⟨k, w, hkw, S, hs, r1, r2⟩ := mapEntry hmap hc he lt hf
    exact ⟨k, w, by simp [TbcDs.MapM.get, ne, hkw], S, hs, r1, r2⟩

/-- The trap at the sentinel, both functions' block 1. -/
theorem deref_trap {P : Program} {o : Oracle} {f : Func} {m m' : Mem} {vs : List Value} {k : Nat} {fr' : Frame}
    {st : MapState} {p pb off g : Nat}
    (R : Reach P o (f.call m vs k) { mem := m', made := k, stack := [fr'], status := .running })
    (F : Fr m m' fr'.locals) (ht : fr'.term? = some (.trap "telar check: *control_ != Group::sentinel"))
    (e : st.map.control p = .sentinel) :
    ∃ n r, (P.run o n (f.call m vs k)).Ends r ∧ DerefPost pb off g st p m vs r (P.run o n (f.call m vs k)).mem :=
  (R.trans (Reach.one (step_trap' ht))).done (r := .trap) ⟨by simp, rfl⟩
    ⟨by simp [TbcDs.MapM.get, e], KeepsAll.of_blocks F.low⟩

set_option maxHeartbeats 1600000 in
/-- **`operator*`**: the slot's entry, or a trap at the sentinel. -/
theorem deref_correct (P : Program) (ib io pb off g : Nat) (st : MapState) (p : Nat) :
    Triple P operator_Fn (DerefPre ib io pb off g st p) (DerefPost pb off g st p) := by
  intro o m vs k ⟨fresh, hvs, own_i, hmap, hit, pos⟩
  subst hvs
  obtain ⟨cb, ep, T, ⟨ri, re⟩, pm, rc, ent⟩ := deref_facts hmap hit pos
  have acc : operator_Fn.accepts [.ptr ib io 0] = true := by simp [Func.accepts, operator_Fn, MemTy.admits]
  obtain ⟨m1, fr1, R1, F1, hf, hb, hi, v0, hloc⟩ := deref_head P operator_Fn (Or.inr rfl) rfl
    (T.bits p (by omega)) o m k fresh own_i T.own ri rc acc
  have ilt := Flow.own_lt own_i fresh
  by_cases e : st.map.control p = .sentinel
  · rw [ite_eq_right (by simpa using e)] at hb
    exact deref_trap R1 F1 (by simp [Frame.term?, hf, hb, hi, operator_Fn]) e
  · rw [ite_eq_left e] at hb
    obtain ⟨kk, w, hg, S, hs, r1, r2⟩ := ent e
    have l5 : fr1.locals[5]? = some (m.next + 5) := by
      rw [hloc 5 (by decide)]; simp [entry, operator_Fn]
    -- `live 5`; `entry_` into it.
    obtain ⟨m2, st2, F2, s5, e2, T2, -⟩ := live_step (P := P) (o := o) (k := k) (fr := fr1) (x := 5)
      (b0 := m.next + 5) (ty := .ptr) F1 (by simp [Frame.stmt?, hf, hb, hi, operator_Fn]) l5
      (by rw [hf]; rfl)
    let fr2 : Frame := { fr1 with locals := fr1.locals.set 5 m1.next }.next
    have b5 := F1.inv.below _ (List.mem_of_getElem? l5)
    have v0a := T2 0 _ _ _ (by decide) (by omega) (by omega) v0
    have own_i2 : m2.Own ib := Mem.Own.of_block_eq (by rw [F2.low ib ilt]) own_i
    obtain ⟨m3, st3, F3, v5, -, -, -⟩ := assign_step (P := P) (o := o) (k := k) (fr := fr2)
      (rv := .use (.copy (.«at» 0 8 .ptr))) (v := ep.shift (8 * p)) F2 s5 (by have := F1.inv.next; omega) (by simp [Frame.stmt?, fr2, hf, hb, hi, operator_Fn])
      (rvalue_use (Flow.op_at v0a own_i2 (by rw [read_of_block_eq (F2.low ib ilt)]; exact re)))
      (by rw [hs]; rfl)
    obtain ⟨st4, U⟩ := ret_step (P := P) (o := o) (k := k) (fr := fr2.next) F3 v5
      (by simp [Frame.term?, fr2, hf, hb, hi, operator_Fn])
    have R : Reach P o (operator_Fn.call m [.ptr ib io 0] k) _ :=
      R1.trans (Reach.one st2) |>.trans (Reach.one st3) |>.trans (Reach.one st4)
    have gl := (reach_globals R).trans (TbcHeap.LoadFrame.call_globals _ _)
    have ld := U.loads
    have clt := Flow.own_lt T.own fresh
    refine R.done (r := .ret (some (ep.shift (8 * p)))) ⟨rfl, rfl⟩
      ⟨ld, hmap.locKeep fresh ld gl, kk, w, cb, hg, S, hs, ?_, ?_⟩
    · rw [hs, ld.read _ _ _ _ clt, ← hs]; exact r1
    · rw [hs]; show _ = _
      rw [show (Value.ptr cb (st.map.mask + 9 + 8 * p) 0).shift 4 = .ptr cb (st.map.mask + 9 + 8 * p + 4) 0 from rfl,
        ld.read _ _ _ _ clt]
      rw [hs] at r2; exact r2

set_option maxHeartbeats 1600000 in
/-- **`operator->`**: the slot's entry, or a trap at the sentinel. -/
theorem arrow_correct (P : Program) (ib io pb off g : Nat) (st : MapState) (p : Nat) :
    Triple P operator_Fn_2 (DerefPre ib io pb off g st p) (DerefPost pb off g st p) := by
  intro o m vs k ⟨fresh, hvs, own_i, hmap, hit, pos⟩
  subst hvs
  obtain ⟨cb, ep, T, ⟨ri, re⟩, pm, rc, ent⟩ := deref_facts hmap hit pos
  have acc : operator_Fn_2.accepts [.ptr ib io 0] = true := by simp [Func.accepts, operator_Fn_2, MemTy.admits]
  obtain ⟨m1, fr1, R1, F1, hf, hb, hi, v0, -⟩ := deref_head P operator_Fn_2 (Or.inl rfl) rfl
    (T.bits p (by omega)) o m k fresh own_i T.own ri rc acc
  have ilt := Flow.own_lt own_i fresh
  by_cases e : st.map.control p = .sentinel
  · rw [ite_eq_right (by simpa using e)] at hb
    exact deref_trap R1 F1 (by simp [Frame.term?, hf, hb, hi, operator_Fn_2]) e
  · rw [ite_eq_left e] at hb
    obtain ⟨kk, w, hg, S, hs, r1, r2⟩ := ent e
    have own_i1 : m1.Own ib := Mem.Own.of_block_eq (by rw [F1.low ib ilt]) own_i
    have st2 := step_ret' (P := P) (o := o) (k := k) (more := []) (fr := fr1) (op := .copy (.«at» 0 8 .ptr))
      (by simp [Frame.term?, hf, hb, hi, operator_Fn_2])
      (Flow.op_at v0 own_i1 (by rw [read_of_block_eq (F1.low ib ilt)]; exact re))
    have U : Untouched m (m1.release fr1) := Untouched.release F1.low F1.inv.fresh F1.inv.next F1.inv.conf F1.inv.above
    have R : Reach P o (operator_Fn_2.call m [.ptr ib io 0] k) _ := R1.trans (Reach.one st2)
    have gl := (reach_globals R).trans (TbcHeap.LoadFrame.call_globals _ _)
    have ld := U.loads
    have clt := Flow.own_lt T.own fresh
    refine R.done (r := .ret (some (ep.shift (8 * p)))) ⟨rfl, rfl⟩
      ⟨ld, hmap.locKeep fresh ld gl, kk, w, cb, hg, S, hs, ?_, ?_⟩
    · rw [hs, ld.read _ _ _ _ clt, ← hs]; exact r1
    · rw [hs]
      rw [show (Value.ptr cb (st.map.mask + 9 + 8 * p) 0).shift 4 = .ptr cb (st.map.mask + 9 + 8 * p + 4) 0 from rfl,
        ld.read _ _ _ _ clt]
      rw [hs] at r2; exact r2

/-! ## `Iterator::skip()` -/


/-- What `skip()` needs: `this`, an iterator, 16 bytes reached only through its root, in another block
than the control bytes, at slot `q` at most `mask` of a table `Table` holds. -/
def SkipPre (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr ib io 0] ∧ m.Own ib ∧ io + 16 ≤ (m.blocks ib).size ∧ ib ≠ cb ∧ Table m cb ep s ∧
    IterAt m ib io cb ep q ∧ q ≤ s.mask

/-- It moves the iterator to where the model's `skip` stops, and writes nothing but its 16 bytes; it
neither traps nor throws. -/
def SkipPost (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => IterAt m' ib io cb ep (s.skip q) ∧ Writes m m' (.ptr ib io 0) 16
  | _, _ => False

/-- Every block below `N` as it was. -/
def Lo (N : Nat) (m m' : Mem) : Prop := ∀ c, c < N → m'.blocks c = m.blocks c

theorem Lo.trans {N : Nat} {m m' m'' : Mem} (h : Lo N m m') (h' : Lo N m' m'') : Lo N m m'' :=
  fun c lt => (h' c lt).trans (h c lt)

theorem IterAt.lo {N : Nat} {m m' : Mem} {ib io cb : Nat} {ep : Value} {q : Nat} (h : IterAt m ib io cb ep q)
    (lo : Lo N m m') (lt : ib < N) : IterAt m' ib io cb ep q :=
  ⟨by rw [read_of_block_eq (lo ib lt)]; exact h.1, by rw [read_of_block_eq (lo ib lt)]; exact h.2⟩

/-- The blocks a table names lie below `N`. -/
def TableLt (N cb : Nat) (ep : Value) : Prop := cb < N ∧ ∀ eb eo t, ep = .ptr eb eo t → eb < N

theorem Table.lo {N : Nat} {m m' : Mem} {cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int} (T : Table m cb ep s)
    (lo : Lo N m m') (lt : TableLt N cb ep) : Table m' cb ep s := by
  refine ⟨Mem.Own.of_block_eq (lo cb lt.1) T.own, by rw [lo cb lt.1]; exact T.size,
    fun i hi => by rw [read_of_block_eq (lo cb lt.1)]; exact T.ctrl i hi, T.inv, T.bits, ?_⟩
  rcases T.ents with e | ⟨eb, eo, e, ow, sz⟩
  · exact Or.inl e
  · have := lt.2 eb eo 0 e
    exact Or.inr ⟨eb, eo, e, Mem.Own.of_block_eq (lo eb this) ow, by rw [lo eb this]; exact sz⟩

theorem Table.lt {m : Mem} {cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int} (T : Table m cb ep s) (fresh : m.Fresh) :
    TableLt m.next cb ep := by
  refine ⟨own_lt T.own fresh, fun eb eo t e => ?_⟩
  rcases T.ents with ⟨e', -⟩ | ⟨eb', eo', e', ow, -⟩
  · rw [e'] at e; cases e
  · rw [e'] at e; cases e; exact own_lt ow fresh

/-- What a frame of `skip` entered from `m0` keeps: every block below `m0.next` but the iterator's 16
bytes. -/
theorem Table.keepsOut {m0 m : Mem} {cb ib io : Nat} {ep : Value} {s : TbcDs.MapM Int Int} (T : Table m0 cb ep s)
    (fresh : m0.Fresh) (ne : ib ≠ cb) (k : KeepsOut m0.next m0 m [(.ptr ib io 0, 16)] (fun _ => False)) :
    Table m cb ep s := by
  have clt := own_lt T.own fresh
  refine ⟨k.owned cb clt id T.own, by rw [(k.root cb _ clt id T.own.root).2.1]; exact T.size,
    fun i hi => ?_, T.inv, T.bits, ?_⟩
  · rw [k.read cb _ 0 i8 clt id (fun r hr => by
      simp only [List.mem_singleton] at hr; subst hr; intro pb poff pt e; cases e; exact Or.inl (Ne.symm ne))]
    exact T.ctrl i hi
  · rcases T.ents with e | ⟨eb, eo, e, ow, sz⟩
    · exact Or.inl e
    · have elt := own_lt ow fresh
      exact Or.inr ⟨eb, eo, e, k.owned eb elt id ow, by rw [(k.root eb _ elt id ow.root).2.1]; exact sz⟩

/-- The locals but `this` live in blocks past its. -/
def Locs (N : Nat) (L : List Nat) : Prop := ∀ x, 1 ≤ x → x < 9 → ∃ c, L[x]? = some c ∧ N < c

theorem Locs.set {N : Nat} {L : List Nat} (h : Locs N L) {x n : Nat} (hn : N < n) : Locs N (L.set x n) := by
  intro y h1 h2
  obtain ⟨c, hc, lt⟩ := h y h1 h2
  rw [List.getElem?_set]
  split
  · have : y < L.length := by
      rcases Nat.lt_or_ge y L.length with l | g
      · exact l
      · rw [List.getElem?_eq_none g] at hc; cases hc
    rename_i hxy; subst hxy
    exact ⟨n, by simp [this], hn⟩
  · exact ⟨c, hc, lt⟩

theorem lt32_eval {a : Int} (h1 : -128 ≤ a) (h2 : a < 128) :
    TbcCore.BinOp.eval .lt ⟨32, true⟩ a (-1) = .ok (if a < -1 then 1 else 0) := by
  simp only [TbcCore.BinOp.eval, wrap32_byte h1 h2, wrap32_byte (x := -1) (by omega) (by omega)]

theorem lt32_free (c : Ctrl) (hc : ∀ b, c = .full b → b < 128) :
    TbcCore.BinOp.eval .lt ⟨32, true⟩ (ctrlByte c) (-1) = .ok (if c.isFree = true then 1 else 0) := by
  have hb := ctrlByte_bounds hc
  rw [lt32_eval hb.1 hb.2]
  cases c with
  | full b => simp [ctrlByte, Ctrl.isFree, show ¬ ((b : Int) < -1) by omega]
  | _ => simp [ctrlByte, Ctrl.isFree]

/-- The head of `skip`'s loop: `*control_ < sentinel`, branched on, to the body or to the return. -/
theorem skip_head {P : Program} {o : Oracle} {k : Nat} {ib io cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int}
    {q : Nat} {m0 m : Mem} {L : List Nat} (I : Inv [(.ptr ib io 0, 16)] (fun _ => False) m0 m L)
    (v0 : Val m (F skipFn L 1 0) 0 m0.next .ptr (.ptr ib io 0)) (locs : Locs m0.next L) (T : Table m cb ep s)
    (own_i : m.Own ib) (ilt : ib < m0.next) (tlt : TableLt m0.next cb ep) (it : IterAt m ib io cb ep q)
    (hq : q ≤ s.mask) :
    ∃ m' L', Reach P o (St m k (F skipFn L 1 0))
        (St m' k (F skipFn L' (if (s.control q).isFree then 2 else 3) 0)) ∧
      Inv [(.ptr ib io 0, 16)] (fun _ => False) m0 m' L' ∧ Val m' (F skipFn L' 1 0) 0 m0.next .ptr (.ptr ib io 0) ∧
      Locs m0.next L' ∧ Lo m0.next m m' := by
  have hb := ctrlByte_bounds (T.bits q (by omega))
  have hn0 : m0.next < m.next := I.below _ (List.mem_of_getElem? v0.loc.1)
  have clt := tlt.1
  obtain ⟨c1, l1, g1⟩ := locs 1 (by decide) (by decide)
  obtain ⟨c2, l2, g2⟩ := locs 2 (by decide) (by decide)
  obtain ⟨c3, l3, g3⟩ := locs 3 (by decide) (by decide)
  obtain ⟨c4, l4, g4⟩ := locs 4 (by decide) (by decide)
  have b1 := I.below _ (List.mem_of_getElem? l1)
  have b2 := I.below _ (List.mem_of_getElem? l2)
  have b3 := I.below _ (List.mem_of_getElem? l3)
  have b4 := I.below _ (List.mem_of_getElem? l4)
  have rc : m.read (.ptr cb (q + 0) 0) i8 = some (.int (ctrlByte (s.control q))) := by
    have := T.ctrl q (by omega); rwa [Nat.zero_add] at this
  -- `live 1`; `control_` into it.
  obtain ⟨m1, R1, v1, I1, n1, e1⟩ := live_assign (P := P) (o := o) (k := k) (fn := skipFn) (b := 1) (i := 0) (x := 1)
    (ty := .ptr) (rv := .use (.copy (.«at» 0 0 .ptr))) (v := .ptr cb q 0) I rfl l1 rfl rfl
    (fun m' e => rvalue_use (op_at (vmv (L' := L.set 1 m.next) (b' := 1) (i' := 1) v0
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
      (Mem.Own.of_block_eq (e ib (by omega) (by omega)) own_i)
      (by rw [Nat.add_zero, read_of_block_eq (e ib (by omega) (by omega))]; exact it.1))) rfl
  generalize hL1 : L.set 1 m.next = L1 at R1 v1 I1
  have k1 : ∀ y, y ≠ 1 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have lo1 : Lo m0.next m m1 := fun c lt => e1 c (by omega) (by omega)
  -- `live 2`; the control byte into it.
  obtain ⟨m2, R2, v2, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := skipFn) (b := 1) (i := 2) (x := 2)
    (ty := i32) (rv := .cast ⟨32, true⟩ (.copy (.«at» 1 0 (.int ⟨8, true⟩)))) (v := .int (ctrlByte (s.control q)))
    I1 rfl (by rw [k1 2 (by decide)]; exact l2) rfl rfl
    (fun m' e => rvalue_cast_eq (int_of_operand (op_at (vmv (L' := L1.set 2 m1.next) (b' := 1) (i' := 3) v1
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
      (Mem.Own.of_block_eq ((e cb (by omega) (by omega)).trans (lo1 cb clt)) T.own)
      (by rw [read_of_block_eq ((e cb (by omega) (by omega)).trans (lo1 cb clt))]; exact rc)))
      (wrap32_byte hb.1 hb.2)) (admits32_byte hb.1 hb.2)
  generalize hL2 : L1.set 2 m1.next = L2 at R2 v2 I2
  have k2 : ∀ y, y ≠ 2 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have lo2 : Lo m0.next m1 m2 := fun c lt => e2 c (by omega) (by omega)
  -- `live 3`; -1 into it.
  obtain ⟨m3, R3, v3, I3, n3, e3⟩ := live_assign (P := P) (o := o) (k := k) (fn := skipFn) (b := 1) (i := 4) (x := 3)
    (ty := i32) (rv := .cast ⟨32, true⟩ (.const (-1))) (v := .int (-1))
    I2 rfl (by rw [k2 3 (by decide), k1 3 (by decide)]; exact l3) rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const _) (wrap32_byte (by omega) (by omega)))
    (admits32_byte (by omega) (by omega))
  generalize hL3 : L2.set 3 m2.next = L3 at R3 v3 I3
  have k3 : ∀ y, y ≠ 3 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have lo3 : Lo m0.next m2 m3 := fun c lt => e3 c (by omega) (by omega)
  have v2' : Val m3 (F skipFn L3 1 6) 2 m1.next i32 (.int (ctrlByte (s.control q))) :=
    vmv v2 (k3 2 (by decide)) (e3 _ (by omega) (by omega))
  -- `live 4`; `<` into it.
  have hlt := lt32_free (s.control q) (T.bits q (by omega))
  obtain ⟨m4, R4, v4, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k) (fn := skipFn) (b := 1) (i := 6) (x := 4)
    (ty := .int ⟨1, false⟩) (rv := .binop .lt ⟨32, true⟩ (.copy (.var 2)) (.copy (.var 3)))
    (v := .int (if (s.control q).isFree = true then 1 else 0))
    I3 rfl (by rw [k3 4 (by decide), k2 4 (by decide), k1 4 (by decide)]; exact l4) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L3.set 4 m3.next) (b' := 1) (i' := 7) v2' (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L3.set 4 m3.next) (b' := 1) (i' := 7) v3 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      hlt)
    (TbcHeap.Lowered.MapInt.LocateProof.admitsBool (by split <;> simp))
  generalize hL4 : L3.set 4 m3.next = L4 at R4 v4 I4
  have k4 : ∀ y, y ≠ 4 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have lo4 : Lo m0.next m3 m4 := fun c lt => e4 c (by omega) (by omega)
  have st5 := branch_step (P := P) (o := o) (k := k) (c := (s.control q).isFree) (yes := 2) (no := 3)
    (fr := F skipFn L4 1 8) (by simpa using v4) rfl
  have lo := lo1.trans (lo2.trans (lo3.trans lo4))
  have e0 : ∀ c, c < m0.next + 1 → m4.blocks c = m.blocks c := fun c lt => by
    rw [e4 c (by omega) (by omega), e3 c (by omega) (by omega), e2 c (by omega) (by omega), e1 c (by omega) (by omega)]
  refine ⟨m4, L4, (R1.trans R2 |>.trans R3 |>.trans R4).step st5 |> fun h => ?_, I4,
    vmv v0 (by rw [k4 0 (by decide), k3 0 (by decide), k2 0 (by decide), k1 0 (by decide)]) (e0 _ (by omega)),
    ?_, lo⟩
  · cases e : (s.control q).isFree <;> simp only [e] at h ⊢ <;> exact h
  · rw [← hL4, ← hL3, ← hL2, ← hL1]
    exact (((locs.set (by omega)).set (by omega)).set (by omega)).set (by omega)

/-- What keeps every block below `N`: reads, owners and sizes. -/
abbrev KO (N : Nat) (m m' : Mem) : Prop := KeepsOut N m m' [] (fun _ => False)

theorem IterAt.ko {N : Nat} {m m' : Mem} {ib io cb : Nat} {ep : Value} {q : Nat} (h : IterAt m ib io cb ep q)
    (k : KO N m m') (lt : ib < N) : IterAt m' ib io cb ep q :=
  ⟨by rw [k.read ib io 0 _ lt id (by simp)]; exact h.1, by rw [k.read ib _ 0 _ lt id (by simp)]; exact h.2⟩

theorem Table.ko {N : Nat} {m m' : Mem} {cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int} (T : Table m cb ep s)
    (lt : TableLt N cb ep) (k : KO N m m') : Table m' cb ep s := by
  refine ⟨k.owned cb lt.1 id T.own, by rw [(k.root cb _ lt.1 id T.own.root).2.1]; exact T.size,
    fun i hi => by rw [k.read cb _ 0 i8 lt.1 id (by simp)]; exact T.ctrl i hi, T.inv, T.bits, ?_⟩
  rcases T.ents with e | ⟨eb, eo, e, ow, sz⟩
  · exact Or.inl e
  · have elt := lt.2 eb eo 0 e
    exact Or.inr ⟨eb, eo, e, k.owned eb elt id ow, by rw [(k.root eb _ elt id ow.root).2.1]; exact sz⟩

theorem ko_own {N : Nat} {m m' : Mem} {b : Nat} (k : KO N m m') (lt : b < N) (o : m.Own b) :
    m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size :=
  ⟨k.owned b lt id o, (k.root b _ lt id o.root).2.1⟩

/-- A call into the live scalar local `x`, whose block is `c`, of a function that only loads and
returns `U`. -/
theorem call_val {P : Program} {o : Oracle} {k : Nat} {fn f : Func} {rs : List (Value × Nat)} {own : Nat → Prop}
    {m0 m : Mem} {L : List Nat} {b i x c : Nat} {ty : MemTy} {g : String} {args : List Operand} {vs : List Value}
    {U : Value} {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m L) (S : Slot m (F fn L b i) x c ty) (hc : m0.next ≤ c) (hcl : c < m.next)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hpre : pre m vs)
    (hpost : ∀ r m', post m vs r m' → r = .ret (some U) ∧ Loads m m') (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ Val m' (F fn L b (i + 1)) x c ty U ∧
      Inv rs own m0 m' L ∧ KeepsOut m.next m m' [] (· = c) ∧ m.next ≤ m'.next := by
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, ld⟩ := hpost _ _ hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have hl := ld.next
  have S2 := Flow.smvK (b' := b) (i' := i) S (Flow.loads_all ld) hcl
  obtain ⟨m3, hs3, own3, rd3, sz3, n3, o3⟩ := store_own (off := 0) S2.own (by rw [S2.size]; simp) adm
  have I2 := I.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
  have hn := I.next
  refine ⟨m3, k2, Flow.Reach.step ⟨n2, hs2⟩ (step_resume_some hs (write_var S2.loc hs3)),
    ⟨⟨S2.loc, own3, by rw [sz3]; exact S2.size⟩, rd3⟩,
    I2.local_ (fun c' lt => o3 c' (by omega)) (I2.fresh.store hs3) (alive_store hs3) (Nat.le_of_eq n3.symm), ?_, by omega⟩
  have ks : Keeps m2.next m2 m3 (.ptr c 0 0) ty.width := Keeps.of_store hs3
    (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by omega⟩) ⟨_, _, _, rfl⟩
  have ko : KeepsOut m2.next m2 m3 [] (· = c) := KeepsOut.of_keeps_in ks fun _ _ _ e => by cases e; rfl
  exact (KeepsOut.of_loads ld (Nat.le_refl _)).trans (ko.mono hl)

set_option maxHeartbeats 4000000 in
/-- The body of `skip`'s loop, at an empty or removed slot: the group from it loaded, the run of empty
or removed slots it starts with skipped, both pointers moved past it, and back to the head. -/
theorem skip_body {P : Program} {o : Oracle} {k : Nat} {ib io cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int}
    {q : Nat} {m0 m : Mem} {L : List Nat}
    (found_so : P.find spanOverFn.name = some spanOverFn)
    (spec_so : ∀ r p n, Triple P spanOverFn (SpanCtorPre r p n) (SpanCtorPost r p n))
    (found_ld : P.find loadFn.name = some loadFn)
    (spec_ld : ∀ b o n x, Triple P loadFn (LoadPre b o n x) (LoadPost n x))
    (found_le : P.find leadingEmptyOrRemovedFn.name = some leadingEmptyOrRemovedFn)
    (spec_le : ∀ w, Triple P leadingEmptyOrRemovedFn (WordPre w) (RetPost (.int (leadW w))))
    (I : Inv [(.ptr ib io 0, 16)] (fun _ => False) m0 m L)
    (v0 : Val m (F skipFn L 1 0) 0 m0.next .ptr (.ptr ib io 0)) (locs : Locs m0.next L) (T : Table m cb ep s)
    (own_i : m.Own ib) (fit : io + 16 ≤ (m.blocks ib).size) (ilt : ib < m0.next) (tlt : TableLt m0.next cb ep)
    (it : IterAt m ib io cb ep q) (hq : q < s.mask) (hf : (s.control q).isFree = true) :
    ∃ m' k' L' r, Reach P o (St m k (F skipFn L 2 0)) (St m' k' (F skipFn L' 1 0)) ∧
      Inv [(.ptr ib io 0, 16)] (fun _ => False) m0 m' L' ∧ Val m' (F skipFn L' 1 0) 0 m0.next .ptr (.ptr ib io 0) ∧
      Locs m0.next L' ∧ IterAt m' ib io cb ep (q + r) ∧ 0 < r ∧ q + r ≤ s.mask ∧ s.skip (q + r) = s.skip q := by
  have hn0 : m0.next < m.next := I.below _ (List.mem_of_getElem? v0.loc.1)
  have clt := tlt.1
  obtain ⟨c5, l5, g5⟩ := locs 5 (by decide) (by decide)
  obtain ⟨c6, l6, g6⟩ := locs 6 (by decide) (by decide)
  obtain ⟨c7, l7, g7⟩ := locs 7 (by decide) (by decide)
  obtain ⟨c8, l8, g8⟩ := locs 8 (by decide) (by decide)
  have b5 := I.below _ (List.mem_of_getElem? l5)
  have b6 := I.below _ (List.mem_of_getElem? l6)
  have b7 := I.below _ (List.mem_of_getElem? l7)
  have b8 := I.below _ (List.mem_of_getElem? l8)
  have l0 : L[0]? = some m0.next := v0.loc.1
  -- `live 5`.
  obtain ⟨m5, st5, s5, I5, n5, e5, -⟩ := live_val (P := P) (o := o) (k := k) (fn := skipFn) (b := 2) (i := 0) (x := 5)
    (ty := u64) I rfl l5 rfl
  generalize hL5 : L.set 5 m.next = L5 at st5 s5 I5
  have k5 : ∀ y, y ≠ 5 → L5[y]? = L[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 6`, the span.
  obtain ⟨m6, st6, own6, size6, I6, n6, e6⟩ := live_obj (P := P) (o := o) (k := k) (fn := skipFn) (b := 2) (i := 1)
    (x := 6) I5 rfl (by rw [k5 6 (by decide)]; exact l6) rfl
  generalize hL6 : L5.set 6 m5.next = L6 at st6 I6
  have k6 : ∀ y, y ≠ 6 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have l66 : L6[6]? = some m5.next := by
    rw [← hL6]; exact List.getElem?_set_self (by rw [← hL5, List.length_set]; exact lt_of_get l6)
  -- `live 7`; `&span` into it.
  obtain ⟨m7, R7, v7, I7, n7, e7⟩ := live_assign (P := P) (o := o) (k := k) (fn := skipFn) (b := 2) (i := 2) (x := 7)
    (ty := .ptr) (rv := .use (.addr 6)) (v := .ptr m5.next 0 0) I6 rfl
    (by rw [k6 7 (by decide), k5 7 (by decide)]; exact l7) rfl rfl
    (fun m' _ => by
      have : (L6.set 7 m6.next)[6]? = some m5.next := by rw [List.getElem?_set_ne (by decide), l66]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL7 : L6.set 7 m6.next = L7 at R7 v7 I7
  have k7 : ∀ y, y ≠ 7 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have ko7 : KO m0.next m m7 := KeepsOut.of_eq fun c lt => by
    rw [e7 c (by omega) (by omega), e6 c (by omega) (by omega), e5 c (by omega) (by omega)]
  have ow7 : m7.Own m5.next := Mem.Own.of_block_eq (e7 _ (by omega) (by omega)) own6
  have sz7 : (m7.blocks m5.next).size = 16 := by rw [e7 _ (by omega) (by omega)]; exact size6
  have v07 : Val m7 (F skipFn L7 2 4) 0 m0.next .ptr (.ptr ib io 0) :=
    vmv v0 (by rw [k7 0 (by decide), k6 0 (by decide), k5 0 (by decide)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
  have s57 : Slot m7 (F skipFn L7 2 4) 5 m.next u64 :=
    Flow.smv (Flow.smv s5 (L' := L6) (b' := 2) (i' := 2) (k6 5 (by decide)) (e6 _ (by omega) (by omega)))
      (k7 5 (by decide)) (e7 _ (by omega) (by omega))
  have oi7 := ko_own ko7 ilt own_i
  have it7 := it.ko ko7 ilt
  have T7 := T.ko tlt ko7
  -- `spanOver(control_, Group::width)` into the span.
  have ev8 : m7.operands (F skipFn L7 2 4) [.copy (.var 7), .copy (.«at» 0 0 .ptr), .const 8] =
      .ok (m7, [.ptr m5.next 0 0, .ptr cb q 0, .int 8]) :=
    Flow.operands_cons v7.operand (Flow.operands_cons (op_at v07 oi7.1 (by rw [Nat.add_zero]; exact it7.1))
      (Flow.operands_cons rfl Flow.operands_nil))
  obtain ⟨n8, r8, m8, hp8, ha8⟩ := call_rule (o := o) (s := St m7 k (F skipFn L7 2 4))
    (spec_so (.ptr m5.next 0 0) (.ptr cb q 0) 8) rfl rfl rfl ev8 found_so
    ⟨I7.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ow7.root 0,
      fun _ _ _ e => by cases e; rw [sz7]; decide, by decide, Or.inr ⟨cb, q, 0, rfl, T7.own.1⟩⟩
  cases r8 with
  | trap => exact hp8.elim
  | unwind _ => exact hp8.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp8.elim
  | none =>
  obtain ⟨rp8, rn8, W8⟩ := hp8
  obtain ⟨k8, hs8⟩ := ha8.ret_ex
  have R8 : Reach P o (St m7 k (F skipFn L7 2 4)) (St m8 k8 (F skipFn L7 2 5)) :=
    Flow.Reach.step ⟨n8, hs8⟩ (step_resume rfl)
  have hn7 := I7.next
  have K8 : KeepsAll m0.next m7 m8 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W8.keeps.mono hn7) fun _ _ _ e => by cases e; omega
  have I8 := I7.call' (KeepsOut.of_all K8) (fun b lt d => W8.keeps.dead b lt d) W8.dead W8.fresh W8.next
  have ko8 : KO m0.next m7 m8 := KeepsOut.of_all K8
  have mv8 : ∀ {y c ty v}, Val m7 (F skipFn L7 2 4) y c ty v → c < m7.next → c ≠ m5.next →
      Val m8 (F skipFn L7 2 5) y c ty v := fun h lt ne =>
    (h.of_keeps W8.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v08 := mv8 v07 (by omega) (by omega)
  have v78 := mv8 v7 (by omega) (by omega)
  have s58 : Slot m8 (F skipFn L7 2 5) 5 m.next u64 := (s57.of_keeps W8.keeps (by omega)).retarget rfl rfl
  have ow8 : m8.Own m5.next := W8.keeps.own _ (by omega) ow7
  -- `live 8`.
  obtain ⟨m9, st9, s8, I9, n9, e9, -⟩ := live_val (P := P) (o := o) (k := k8) (fn := skipFn) (b := 2) (i := 5) (x := 8)
    (ty := u64) I8 rfl (by rw [k7 8 (by decide), k6 8 (by decide), k5 8 (by decide)]; exact l8) rfl
  generalize hL9 : L7.set 8 m8.next = L9 at st9 s8 I9
  have k9 : ∀ y, y ≠ 8 → L9[y]? = L7[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have hn8 := W8.next
  have v79 : Val m9 (F skipFn L9 2 6) 7 m6.next .ptr (.ptr m5.next 0 0) :=
    vmv v78 (k9 7 (by decide)) (e9 _ (by omega) (by omega))
  have ow9 : m9.Own m5.next := Mem.Own.of_block_eq (e9 _ (by omega) (by omega)) ow8
  have ko9 : KO m0.next m m9 := ko7.trans (ko8.trans (KeepsOut.of_eq fun c lt => e9 c (by omega) (by omega)))
  have T9 := T.ko tlt ko9
  -- `Group::load(span)` into 8.
  let x : Nat → Int := fun r => ctrlByte (s.control (q + r))
  have ev10 : m9.operands (F skipFn L9 2 6) [.copy (.«at» 7 0 .ptr), .copy (.«at» 7 8 (.int ⟨64, false⟩))] =
      .ok (m9, [.ptr cb q 0, .int 8]) :=
    Flow.operands_cons (op_at v79 ow9 (by rw [read_of_block_eq (e9 _ (by omega) (by omega))]; exact rp8))
      (Flow.operands_cons (op_at v79 ow9 (by rw [read_of_block_eq (e9 _ (by omega) (by omega))]; exact rn8))
        Flow.operands_nil)
  obtain ⟨m10, k10, R10, v8, I10, KO10, nx10⟩ := call_val (P := P) (o := o) (k := k8) I9 s8 (by omega) (by omega) rfl ev10
    found_ld (spec_ld cb q 8 x)
    ⟨I9.fresh, rfl, by decide, T9.own.1, by have := T9.size; omega, T9.own.root.canRead q,
      fun _ r hr => by have := T9.ctrl (q + r) (by omega); rwa [Nat.zero_add] at this⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact absurd hp.1 (by decide)
      | unwind _ => exact hp.elim)
    (Flow.holds64 (word8_lt x))
  have ko10 : KO m0.next m9 m10 := KeepsOut.of_all (Flow.kclean KO10 (fun b lt e => by omega) (by omega))
  -- `Group::leadingEmptyOrRemoved(word)` into 5.
  have s510 : Slot m10 (F skipFn L9 2 7) 5 m.next u64 :=
    Flow.smvO (Flow.smv s58 (L' := L9) (b' := 2) (i' := 6) (k9 5 (by decide)) (e9 _ (by omega) (by omega)))
      rfl KO10 (by omega) (by omega)
  have hw := leadW_lt (word8 x)
  obtain ⟨m11, k11, R11, v5, I11, KO11, nx11⟩ := call_val (P := P) (o := o) (k := k10) I10 s510 (by omega)
    (by have := I9.next; omega) rfl (Flow.operands_cons v8.operand Flow.operands_nil)
    found_le (spec_le (word8 x)) ⟨I10.fresh, rfl, word8_lt x⟩
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (Flow.holds64 (by omega))
  have hn9 := I9.next
  have hn10 := I10.next
  have ko10' : KO m0.next m9 m10 := ko10
  have ko11 : KO m0.next m10 m11 := KeepsOut.of_all (Flow.kclean KO11 (fun b lt e => by omega) (by omega))
  have v011 : Val m11 (F skipFn L9 2 8) 0 m0.next .ptr (.ptr ib io 0) :=
    Flow.vmvO (Flow.vmvO (b' := 2) (i' := 7) (vmv v08 (L' := L9) (b' := 2) (i' := 6) (k9 0 (by decide))
      (e9 _ (by omega) (by omega))) rfl KO10 (by omega) (by omega)) rfl KO11 (by omega) (by omega)
  have l96 : L9[6]? = some m5.next := by rw [k9 6 (by decide), k7 6 (by decide), l66]
  -- `dead 6`.
  obtain ⟨st12, I12⟩ := step_dead (P := P) (o := o) (k := k11) (fn := skipFn) (b := 2) (i := 8) (x := 6) I11 rfl l96
  have e12 : ∀ c, c ≠ m5.next → (m11.endBlock m5.next).blocks c = m11.blocks c := fun c ne => Mem.endBlock_other _ ne
  have koA : KO m0.next m (m11.endBlock m5.next) :=
    ko9.trans (ko10'.trans (ko11.trans (KeepsOut.of_eq fun c lt => e12 c (by omega))))
  generalize hm12 : m11.endBlock m5.next = m12 at st12 I12 e12 koA
  have v012 : Val m12 (F skipFn L9 2 9) 0 m0.next .ptr (.ptr ib io 0) := vmv v011 rfl (e12 _ (by omega))
  have v512 : Val m12 (F skipFn L9 2 9) 5 m.next u64 (.int (leadW (word8 x))) := vmv v5 rfl (e12 _ (by omega))
  have oi12 := ko_own koA ilt own_i
  have it12 := it.ko koA ilt
  have T12 := T.ko tlt koA
  -- The run of empty or removed slots the group starts with.
  have hlw : leadW (word8 x) ≤ 8 ∧ (∀ j < leadW (word8 x), (s.control (q + j)).isFree = true) ∧
      (leadW (word8 x) < 8 → (s.control (q + leadW (word8 x))).isFree = false) :=
    leadW_wordOf (fun r => s.control (q + r)) (fun r hr b e => T.bits (q + r) (by omega) b e)
  generalize hsh : leadW (word8 x) = sh at hlw v512
  have pos : 0 < sh := by
    refine Nat.pos_of_ne_zero fun z => ?_
    have := hlw.2.2 (by omega)
    rw [z, Nat.add_zero, hf] at this; cases this
  have hle : q + sh ≤ s.mask := TbcDs.MapM.run_le T.inv (by omega) hlw.2.1
  have hsk : s.skip (q + sh) = s.skip q := TbcDs.MapM.skip_run T.inv (by omega) sh hlw.2.1
  -- `control_ += shift`.
  obtain ⟨m13, st13, hst13, rd13, own13, oth13⟩ := assign_at (P := P) (o := o) (k := k11) (fn := skipFn) (L := L9)
    (b := 2) (i := 9) (r := 0) (off := 0) (ty := .ptr) (rv := .offset (.copy (.«at» 0 0 .ptr)) (.copy (.var 5)) 1)
    (v := .ptr cb (q + sh) 0) rfl v012 oi12.1 (by rw [oi12.2]; show io + 0 + 8 ≤ _; omega)
    (rvalue_offset' (op_at v012 oi12.1 (by rw [Nat.add_zero]; exact it12.1)) v512.int
      (offset_in sh T12.own.1 (by have := T12.size; omega))) rfl
  have I13 := I12.store (p := .ptr ib io 0) (n := 16) hst13 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  have hn12 := I12.next
  have ks13 : Keeps m12.next m12 m13 (.ptr ib io 0) 16 := Keeps.of_store hst13
    (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by show io + 0 + 8 ≤ io + 16; omega⟩) ⟨_, _, _, rfl⟩
  have v013 : Val m13 (F skipFn L9 2 10) 0 m0.next .ptr (.ptr ib io 0) := vmv v012 rfl (oth13 _ (by omega))
  have v513 : Val m13 (F skipFn L9 2 10) 5 m.next u64 (.int sh) := vmv v512 rfl (oth13 _ (by omega))
  have ilt12 : ib < m12.next := by omega
  -- `entry_ += shift`.
  rcases T12.ents with ⟨-, z⟩ | ⟨eb, eo, rfl, owe, sze⟩
  · omega
  have elt := tlt.2 eb eo 0 rfl
  have owe13 : m13.Own eb := ks13.own eb (by omega) owe
  have sze13 : (m13.blocks eb).size = (m12.blocks eb).size := (ks13.root eb _ (by omega) owe.root).2.1
  have rd13' : m13.read (.ptr ib (io + 8) 0) .ptr = some (.ptr eb (eo + 8 * q) 0) := by
    rw [read_store_disjoint hst13 (fun _ _ _ _ _ e e' => by cases e; cases e'; right; show io + 0 + 8 ≤ io + 8; omega)]
    exact it12.2
  obtain ⟨m14, st14, hst14, rd14, own14, oth14⟩ := assign_at (P := P) (o := o) (k := k11) (fn := skipFn) (L := L9)
    (b := 2) (i := 10) (r := 0) (off := 8) (ty := .ptr) (rv := .offset (.copy (.«at» 0 8 .ptr)) (.copy (.var 5)) 8)
    (v := .ptr eb (eo + 8 * q + sh * 8) 0) rfl v013 own13
    (by rw [(ks13.root ib _ ilt12 oi12.1.root).2.1, oi12.2]; show io + 8 + 8 ≤ _; omega)
    (rvalue_offset' (op_at v013 own13 rd13') v513.int
      (offset_scaled sh 8 owe13.1 (by rw [sze13]; omega))) rfl
  have I14 := I13.store (p := .ptr ib io 0) (n := 16) hst14 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  have v014 : Val m14 (F skipFn L9 1 0) 0 m0.next .ptr (.ptr ib io 0) := vmv v013 rfl (oth14 _ (by omega))
  have st15 := step_goto' (P := P) (o := o) (k := k11) (more := []) (m := m14) (fr := F skipFn L9 2 11) (l := 1) rfl
  refine ⟨m14, k11, L9, sh, ?_, I14, v014, ?_, ⟨?_, ?_⟩, pos, hle, hsk⟩
  · exact (Reach.one st5).step st6 |>.trans R7 |>.trans R8 |>.step st9 |>.trans R10 |>.trans R11 |>.step st12
      |>.step st13 |>.step st14 |>.step st15
  · rw [← hL9, ← hL7, ← hL6, ← hL5]
    exact (((locs.set (by omega)).set (by omega)).set (by omega)).set (by omega)
  · rw [read_store_disjoint hst14 (fun _ _ _ _ _ e e' => by cases e; cases e'; left; show io + 8 ≤ io + 8; omega)]
    simpa using rd13
  · rw [rd14]; simp only [Value.shift]; congr 2; omega

/-- `skip`'s loop, by induction on the slots left to the sentinel: each run of the body moves past at
least one. -/
theorem skip_loop {P : Program} {o : Oracle} {ib io cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int} {q0 : Nat}
    {m0 : Mem}
    (found_so : P.find spanOverFn.name = some spanOverFn)
    (spec_so : ∀ r p n, Triple P spanOverFn (SpanCtorPre r p n) (SpanCtorPost r p n))
    (found_ld : P.find loadFn.name = some loadFn)
    (spec_ld : ∀ b o n x, Triple P loadFn (LoadPre b o n x) (LoadPost n x))
    (found_le : P.find leadingEmptyOrRemovedFn.name = some leadingEmptyOrRemovedFn)
    (spec_le : ∀ w, Triple P leadingEmptyOrRemovedFn (WordPre w) (RetPost (.int (leadW w))))
    (fresh0 : m0.Fresh) (own0 : m0.Own ib) (fit0 : io + 16 ≤ (m0.blocks ib).size) (ne : ib ≠ cb)
    (T0 : Table m0 cb ep s) :
    ∀ d q m k L, s.mask - q = d → Inv [(.ptr ib io 0, 16)] (fun _ => False) m0 m L →
      Val m (F skipFn L 1 0) 0 m0.next .ptr (.ptr ib io 0) → Locs m0.next L → IterAt m ib io cb ep q →
      q ≤ s.mask → s.skip q = s.skip q0 →
      Fin P o (St m k (F skipFn L 1 0)) (SkipPost ib io cb ep s q0 m0 [.ptr ib io 0]) := by
  intro d
  induction d using Nat.strongRecOn with
  | _ d ih =>
  intro q m k L hd I v0 locs it hq same
  have ilt := own_lt own0 fresh0
  have tlt := T0.lt fresh0
  have T := T0.keepsOut fresh0 ne I.keeps
  have own_i : m.Own ib := I.keeps.owned ib ilt id own0
  have fit : io + 16 ≤ (m.blocks ib).size := by rw [(I.keeps.root ib _ ilt id own0.root).2.1]; exact fit0
  obtain ⟨m1, L1, R1, I1, v01, locs1, lo1⟩ := skip_head (P := P) (o := o) (k := k) I v0 locs T own_i ilt tlt it hq
  by_cases hf : (s.control q).isFree = true
  · rw [ite_eq_left hf] at R1
    have hlt : q < s.mask := by
      refine Nat.lt_of_le_of_ne hq fun e => ?_
      rw [e, T.inv.2.1] at hf; cases hf
    obtain ⟨m2, k2, L2, r, R2, I2, v02, locs2, it2, pos, hle, hsk⟩ := skip_body (k := k) found_so spec_so found_ld
      spec_ld found_le spec_le I1 v01 locs1 (T.lo lo1 tlt) (Mem.Own.of_block_eq (lo1 ib ilt) own_i)
      (by rw [lo1 ib ilt]; exact fit) ilt tlt (it.lo lo1 ilt) hlt hf
    exact R1.fin (R2.fin (ih (s.mask - (q + r)) (by omega) (q + r) m2 k2 L2 rfl I2 v02 locs2 it2 hle (hsk.trans same)))
  · rw [ite_eq_right hf] at R1
    have st2 := step_ret_none' (P := P) (o := o) (k := k) (more := []) (m := m1) (fr := F skipFn L1 3 0) rfl
    obtain ⟨kO, freshO, deadO, nextO⟩ := I1.release (fr := F skipFn L1 3 0) rfl
    have hs : s.skip q0 = q := by rw [← same]; exact TbcDs.MapM.skip_stop (by simpa using hf)
    have low : ∀ c, c < m0.next → (m1.release (F skipFn L1 3 0)).blocks c = m1.blocks c := fun c lt =>
      release_low I1.above lt
    refine R1.fin ((Reach.one st2).done (r := .ret none) ⟨rfl, rfl⟩ ⟨?_, ?_⟩)
    · rw [hs]; exact (it.lo lo1 ilt).lo low ilt
    · exact ⟨kO.single, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned ib ilt id own0).root io, freshO, nextO,
        deadO⟩

set_option maxHeartbeats 1600000 in
/-- **`Iterator::skip()`**: the iterator moves to where the model's `skip` stops, and nothing but its
16 bytes changes. -/
theorem skip_correct (P : Program)
    (found_so : P.find spanOverFn.name = some spanOverFn)
    (spec_so : ∀ r p n, Triple P spanOverFn (SpanCtorPre r p n) (SpanCtorPost r p n))
    (found_ld : P.find loadFn.name = some loadFn)
    (spec_ld : ∀ b o n x, Triple P loadFn (LoadPre b o n x) (LoadPost n x))
    (found_le : P.find leadingEmptyOrRemovedFn.name = some leadingEmptyOrRemovedFn)
    (spec_le : ∀ w, Triple P leadingEmptyOrRemovedFn (WordPre w) (RetPost (.int (leadW w))))
    (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) :
    Triple P skipFn (SkipPre ib io cb ep s q) (SkipPost ib io cb ep s q) := by
  intro o m vs k ⟨fresh, hvs, own_i, fit, ne, T, it, hq⟩
  subst hvs
  have acc : skipFn.accepts [.ptr ib io 0] = true := by simp [Func.accepts, skipFn, MemTy.admits]
  have ilt := own_lt own_i fresh
  have I0 : Inv [(.ptr ib io 0, 16)] (fun _ => False) m (m.allocLocals skipFn.locals [.ptr ib io 0]).1
      (entry skipFn m).locals := Inv.enter fresh
  have v0 : Val (m.allocLocals skipFn.locals [.ptr ib io 0]).1 (entry skipFn m) 0 (m.next + 0) .ptr (.ptr ib io 0) :=
    enter_param rfl rfl
  have st1 := step_goto' (P := P) (o := o) (k := k) (more := []) (m := (m.allocLocals skipFn.locals [.ptr ib io 0]).1)
    (fr := entry skipFn m) (l := 1) rfl
  have locs : Locs m.next (entry skipFn m).locals := fun x h1 h2 =>
    ⟨m.next + x, by simp only [entry]; rw [List.getElem?_range' (by simp [skipFn]; omega)]; simp, by omega⟩
  have R : Reach P o (skipFn.call m [.ptr ib io 0] k)
      (St (m.allocLocals skipFn.locals [.ptr ib io 0]).1 k (F skipFn (entry skipFn m).locals 1 0)) := by
    rw [enter_call k acc]; exact Reach.one st1
  exact R.fin (skip_loop found_so spec_so found_ld spec_ld found_le spec_le fresh own_i fit ne T _ q _ k _ rfl I0
    (v0.retarget rfl rfl) locs (it.lo (fun c lt => enter_low lt) ilt) hq rfl)

/-! ## The iterator's constructor -/

/-- What `Iterator(control, entry)` needs: `this`, 16 bytes reached only through its root, in another
block than the control bytes; and the pointers at slot `q` at most `mask` of a table `Table` holds. -/
def CtorPre (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr ib io 0, .ptr cb q 0, ep.shift (8 * q)] ∧ m.Own ib ∧ io + 16 ≤ (m.blocks ib).size ∧
    ib ≠ cb ∧ Table m cb ep s ∧ q ≤ s.mask

theorem Table.admits {m : Mem} {cb : Nat} {ep : Value} {s : TbcDs.MapM Int Int} (T : Table m cb ep s) (n : Nat) :
    MemTy.ptr.admits (ep.shift n) = true := by
  rcases T.ents with ⟨rfl, -⟩ | ⟨eb, eo, rfl, -, -⟩ <;> rfl

set_option maxHeartbeats 1600000 in
/-- **The constructor**: it stores both pointers and skips, so it leaves the iterator where the model's
`skip` stops from `q`, and writes nothing but its 16 bytes. -/
theorem ctor_correct (P : Program) (found_skip : P.find skipFn.name = some skipFn)
    (spec_skip : ∀ ib io cb ep s q, Triple P skipFn (SkipPre ib io cb ep s q) (SkipPost ib io cb ep s q))
    (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) :
    Triple P IteratorFn (CtorPre ib io cb ep s q) (SkipPost ib io cb ep s q) := by
  intro o m vs k ⟨fresh, hvs, own_i, fit, ne, T, hq⟩
  subst hvs
  have acc : IteratorFn.accepts [.ptr ib io 0, .ptr cb q 0, ep.shift (8 * q)] = true := by
    have ha := T.admits (8 * q)
    simp [Func.accepts, IteratorFn, MemTy.admits] at ha ⊢
    exact ha
  have ilt := own_lt own_i fresh
  let mE := (m.allocLocals IteratorFn.locals [.ptr ib io 0, .ptr cb q 0, ep.shift (8 * q)]).1
  let L := (entry IteratorFn m).locals
  have lo0 : Lo m.next m mE := fun c lt => enter_low lt
  have I0 : Inv [(.ptr ib io 0, 16)] (fun _ => False) m mE L := Inv.enter fresh
  have v0 : Val mE (F IteratorFn L 0 0) 0 (m.next + 0) .ptr (.ptr ib io 0) := enter_param rfl rfl
  have v1 : Val mE (F IteratorFn L 0 0) 1 (m.next + 1) .ptr (.ptr cb q 0) := enter_param rfl rfl
  have v2 : Val mE (F IteratorFn L 0 0) 2 (m.next + 2) .ptr (ep.shift (8 * q)) := enter_param rfl rfl (T.admits _)
  have oiE : mE.Own ib := Mem.Own.of_block_eq (lo0 ib ilt) own_i
  -- `control_ = control`.
  obtain ⟨m1, st1, hs1, rd1, own1, oth1⟩ := assign_at (P := P) (o := o) (k := k) (fn := IteratorFn) (L := L) (b := 0)
    (i := 0) (r := 0) (off := 0) (ty := .ptr) (rv := .use (.copy (.var 1))) (v := .ptr cb q 0) rfl v0 oiE
    (by rw [lo0 ib ilt]; show io + 0 + 8 ≤ _; omega) (rvalue_use v1.operand) rfl
  have I1 := I0.store (p := .ptr ib io 0) (n := 16) hs1 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega))
    ⟨_, _, _, rfl⟩
  have ks1 : Keeps mE.next mE m1 (.ptr ib io 0) 16 := Keeps.of_store hs1
    (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by show io + 0 + 8 ≤ io + 16; omega⟩)
    ⟨_, _, _, rfl⟩
  have hnE : m.next ≤ mE.next := I0.next
  -- `entry_ = entry`.
  obtain ⟨m2, st2, hs2, rd2, own2, oth2⟩ := assign_at (P := P) (o := o) (k := k) (fn := IteratorFn) (L := L) (b := 0)
    (i := 1) (r := 0) (off := 8) (ty := .ptr) (rv := .use (.copy (.var 2))) (v := ep.shift (8 * q)) rfl
    (vmv v0 rfl (oth1 _ (by omega))) own1
    (by rw [(ks1.root ib _ (by omega) oiE.root).2.1, lo0 ib ilt]; show io + 8 + 8 ≤ _; omega)
    (rvalue_use (vmv v2 rfl (oth1 _ (by omega))).operand) (T.admits _)
  have I2 := I1.store (p := .ptr ib io 0) (n := 16) hs2 (by simp) (Flow.inside_ptr 8 rfl rfl (by omega) (by omega))
    ⟨_, _, _, rfl⟩
  have ks2 : Keeps m1.next m1 m2 (.ptr ib io 0) 16 := Keeps.of_store hs2
    (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by show io + 8 + 8 ≤ io + 16; omega⟩)
    ⟨_, _, _, rfl⟩
  have n1 : m1.next = mE.next := by obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok hs1; rfl
  have it2 : IterAt m2 ib io cb ep q := by
    refine ⟨?_, by rw [← Nat.add_zero io] at rd2; simpa using rd2⟩
    rw [read_store_disjoint hs2 (fun _ _ _ _ _ e e' => by cases e; cases e'; left; show io + 8 ≤ io + 8; omega)]
    simpa using rd1
  -- `skip()`.
  have v02 : Val m2 (F IteratorFn L 0 2) 0 (m.next + 0) .ptr (.ptr ib io 0) :=
    vmv v0 rfl ((oth2 _ (by omega)).trans (oth1 _ (by omega)))
  have own2' : io + 16 ≤ (m2.blocks ib).size := by
    rw [(ks2.root ib _ (by omega) own1.root).2.1, (ks1.root ib _ (by omega) oiE.root).2.1, lo0 ib ilt]; exact fit
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := o) (s := St m2 k (F IteratorFn L 0 2)) (spec_skip ib io cb ep s q)
    rfl rfl rfl (Flow.operands_cons v02.operand Flow.operands_nil) found_skip
    ⟨I2.fresh, rfl, own2, own2', ne, T.keepsOut fresh ne I2.keeps, it2, hq⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨it3, W3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have I3 := I2.call' (KeepsOut.of_keeps (W3.keeps.mono I2.next) ⟨16, by simp, Nat.le_refl _⟩)
    (fun b lt d => W3.keeps.dead b lt d) W3.dead W3.fresh W3.next
  have st4 := step_ret_none' (P := P) (o := o) (k := k3) (more := []) (m := m3) (fr := F IteratorFn L 0 3) rfl
  obtain ⟨kO, freshO, deadO, nextO⟩ := I3.release (fr := F IteratorFn L 0 3) rfl
  have R : Reach P o (IteratorFn.call m [.ptr ib io 0, .ptr cb q 0, ep.shift (8 * q)] k)
      { mem := m3.release (F IteratorFn L 0 3), made := k3, stack := [], status := .ret none } := by
    rw [enter_call k acc]
    exact (Reach.one st1).step st2 |>.trans (Flow.Reach.step ⟨n3, hs3⟩ (step_resume rfl)) |>.step st4
  exact R.done (r := .ret none) ⟨rfl, rfl⟩
    ⟨it3.lo (fun c lt => release_low I3.above lt) ilt,
      ⟨kO.single, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned ib ilt id own_i).root io, freshO, nextO, deadO⟩⟩

/-! ## `Map::begin()` -/

/-- A memory that reads as `m` every block below `m.next` but `rb`, apart from the `Map`, its storage and
the global, owns and sizes them as `m` does, and names the globals as `m` does, holds the same `Map`
(as `MapAt.locKeep'` of `MapLocate.lean`, with one block left out). -/
theorem mapAt_keep {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) (fresh : m.Fresh)
    {rb : Nat} (npb : rb ≠ pb) (ng : rb ≠ g) (nh : ∀ hb, Storage m pb off hb → rb ≠ hb)
    (rd : ∀ b o ty, b < m.next → b ≠ rb → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty)
    (own : ∀ b, b < m.next → m.Own b → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size)
    (kind : ∀ b, b < m.next → (m'.blocks b).kind = (m.blocks b).kind) (gl : m'.globals = m.globals) :
    MapAt m' pb off g st := by
  have plt := own_lt h.own fresh
  obtain ⟨gn, gown, gsz, gcells⟩ := h.global
  have glt := own_lt gown fresh
  refine ⟨(own pb plt h.own).1, by rw [(own pb plt h.own).2]; exact h.fits, h.apart,
    ⟨by rw [gl]; exact gn, (own g glt gown).1, by rw [(own g glt gown).2]; exact gsz,
      fun c hc => by rw [rd _ _ _ glt (Ne.symm ng)]; exact gcells c hc⟩,
    by rw [rd _ _ _ plt (Ne.symm npb)]; exact h.memory, h.memoryPtr, by rw [rd _ _ _ plt (Ne.symm npb)]; exact h.mask,
    by rw [rd _ _ _ plt (Ne.symm npb)]; exact h.size, by rw [rd _ _ _ plt (Ne.symm npb)]; exact h.growth, h.inv,
    h.probe, h.unique, h.bits, h.keys, h.count, h.noSentinel, ?_⟩
  rcases h.storage with ⟨h0, h1, rc, re, ctl, en⟩ | ⟨h7, h1, h2, hb, n1, n2, rc, re, S⟩
  · exact Or.inl ⟨h0, h1, by rw [rd _ _ _ plt (Ne.symm npb)]; exact rc, by rw [rd _ _ _ plt (Ne.symm npb)]; exact re,
      fun i hi => by rw [rd _ _ _ glt (Ne.symm ng)]; exact ctl i hi, en⟩
  · have hlt := own_lt S.own fresh
    have nb : hb ≠ rb := Ne.symm (nh hb ⟨⟨st.map.mask, h.mask, by omega⟩, rc⟩)
    refine Or.inr ⟨h7, h1, h2, hb, n1, n2, by rw [rd _ _ _ plt (Ne.symm npb)]; exact rc,
      by rw [rd _ _ _ plt (Ne.symm npb)]; exact re,
      ⟨(own hb hlt S.own).1, by rw [kind hb hlt]; exact S.heap, by rw [(own hb hlt S.own).2]; exact S.size,
        fun i hi => by rw [rd _ _ _ hlt nb]; exact S.ctrl i hi, fun i hi k v hk => ?_⟩⟩
    rw [rd _ _ _ hlt nb, rd _ _ _ hlt nb]; exact S.entries i hi k v hk

/-- What `begin()` needs: the result's place, 16 bytes of a block reached only through its root, apart
from the `Map`, its storage and the global, as the result's pointer is `sret noalias`; and the `Map`. -/
def BeginPre (rb ro pb off g : Nat) (st : MapState) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0, .ptr pb off 0] ∧ MapAt m pb off g st ∧ m.Own rb ∧ ro + 16 ≤ (m.blocks rb).size ∧
    rb ≠ pb ∧ rb ≠ g ∧ ∀ hb, Storage m pb off hb → rb ≠ hb

/-- It constructs at the result's place the iterator at the model's `begin`, the first full slot or the
end; the `Map` is as it was, and nothing but the result's 16 bytes changes. It neither traps nor
throws. -/
def BeginPost (rb ro pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => MapAt m' pb off g st ∧ MapIterAt m' rb ro pb off st.map.begin ∧ Writes m m' (.ptr rb ro 0) 16
  | _, _ => False

theorem shift_zero (v : Value) : v.shift 0 = v := by cases v <;> rfl

set_option maxHeartbeats 1600000 in
/-- **`begin()`**: the iterator at the first full slot, or at the end. -/
theorem begin_correct (P : Program) (found_ctor : P.find IteratorFn.name = some IteratorFn)
    (spec_ctor : ∀ ib io cb ep s q, Triple P IteratorFn (CtorPre ib io cb ep s q) (SkipPost ib io cb ep s q))
    (rb ro pb off g : Nat) (st : MapState) :
    Triple P beginFn (BeginPre rb ro pb off g st) (BeginPost rb ro pb off g st) := by
  intro o m vs k ⟨fresh, hvs, hmap, own_r, fit, npb, ng, nh⟩
  subst hvs
  obtain ⟨cb, ep, Tb⟩ := hmap.locTbl
  have T := mapTable hmap Tb.ctrlp Tb.entp
  have rlt := own_lt own_r fresh
  have plt := own_lt hmap.own fresh
  have ncb : rb ≠ cb := by
    rcases hmap.storage with ⟨-, -, rc, -⟩ | ⟨h7, -, -, hb, -, -, rc, -, -⟩
    · rw [Tb.ctrlp] at rc; cases rc; exact ng
    · rw [Tb.ctrlp] at rc; cases rc; exact nh cb ⟨⟨st.map.mask, hmap.mask, by omega⟩, Tb.ctrlp⟩
  have acc : beginFn.accepts [.ptr rb ro 0, .ptr pb off 0] = true := by simp [Func.accepts, beginFn, MemTy.admits]
  let mE := (m.allocLocals beginFn.locals [.ptr rb ro 0, .ptr pb off 0]).1
  let L := (entry beginFn m).locals
  have lo0 : Lo m.next m mE := fun c lt => enter_low lt
  have I0 : Inv [(.ptr rb ro 0, 16)] (fun _ => False) m mE L := Inv.enter fresh
  have v0 : Val mE (F beginFn L 0 0) 0 (m.next + 0) .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val mE (F beginFn L 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have opE : mE.Own pb := Mem.Own.of_block_eq (lo0 pb plt) hmap.own
  have ev : mE.operands (F beginFn L 0 0) [.copy (.var 0), .copy (.«at» 1 8 .ptr), .copy (.«at» 1 16 .ptr)] =
      .ok (mE, [.ptr rb ro 0, .ptr cb 0 0, ep.shift (8 * 0)]) :=
    Flow.operands_cons v0.operand (Flow.operands_cons (op_at v1 opE (by rw [read_of_block_eq (lo0 pb plt)]; exact Tb.ctrlp))
      (Flow.operands_cons (op_at v1 opE (by rw [read_of_block_eq (lo0 pb plt), Nat.mul_zero, shift_zero]; exact Tb.entp))
        Flow.operands_nil))
  have tlt := T.lt fresh
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := o) (s := St mE k (F beginFn L 0 0))
    (spec_ctor rb ro cb ep st.map 0) rfl rfl rfl ev found_ctor
    ⟨I0.fresh, rfl, Mem.Own.of_block_eq (lo0 rb rlt) own_r, by rw [lo0 rb rlt]; exact fit, ncb, T.lo lo0 tlt,
      Nat.zero_le _⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨it1, W1⟩ := hp1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 := I0.call' (KeepsOut.of_keeps (W1.keeps.mono I0.next) ⟨16, by simp, Nat.le_refl _⟩)
    (fun b lt d => W1.keeps.dead b lt d) W1.dead W1.fresh W1.next
  have st2 := step_ret_none' (P := P) (o := o) (k := k1) (more := []) (m := m1) (fr := F beginFn L 0 1) rfl
  obtain ⟨kO, freshO, deadO, nextO⟩ := I1.release (fr := F beginFn L 0 1) rfl
  have R : Reach P o (beginFn.call m [.ptr rb ro 0, .ptr pb off 0] k)
      { mem := m1.release (F beginFn L 0 1), made := k1, stack := [], status := .ret none } := by
    rw [enter_call k acc]
    exact (Flow.Reach.step ⟨n1, hs1⟩ (step_resume rfl)).step st2
  have gl : (m1.release (F beginFn L 0 1)).globals = m.globals := by
    obtain ⟨n, hn⟩ := R
    have := TbcHeap.LoadFrame.run_globals (P := P) (o := o) n (beginFn.call m [.ptr rb ro 0, .ptr pb off 0] k)
    rw [hn] at this; exact this.trans (TbcHeap.LoadFrame.call_globals _ _)
  have rdO : ∀ b o' ty, b < m.next → b ≠ rb →
      (m1.release (F beginFn L 0 1)).read (.ptr b o' 0) ty = m.read (.ptr b o' 0) ty := fun b o' ty lt ne =>
    kO.read b o' 0 ty lt id (by
      intro r hr; simp only [List.mem_singleton] at hr; subst hr
      intro _ _ _ e; cases e; exact Or.inl ne)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨?_, ⟨cb, ep, ?_, ?_, ?_⟩, ?_⟩
  · exact mapAt_keep hmap fresh npb ng nh rdO
      (fun b lt ow => ⟨kO.owned b lt id ow, (kO.root b _ lt id ow.root).2.1⟩) (fun b lt => kO.kind b lt) gl
  · rw [rdO _ _ _ plt (Ne.symm npb)]; exact Tb.ctrlp
  · rw [rdO _ _ _ plt (Ne.symm npb)]; exact Tb.entp
  · exact it1.lo (fun c lt => release_low I1.above lt) rlt
  · exact ⟨kO.single, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kO.owned rb rlt id own_r).root ro, freshO, nextO,
      deadO⟩

/-! ## Over the lowered program -/

/-- The functions the iterator's members call are the program's. -/
theorem iter_finds :
    program.find countr_zeroFn.name = some countr_zeroFn ∧ program.find spanOverFn.name = some spanOverFn ∧
      program.find loadFn.name = some loadFn ∧
      program.find leadingEmptyOrRemovedFn.name = some leadingEmptyOrRemovedFn ∧
      program.find skipFn.name = some skipFn ∧ program.find IteratorFn.name = some IteratorFn := by
  decide +kernel

theorem leadingEmptyOrRemoved_program (w : Nat) :
    Triple program leadingEmptyOrRemovedFn (WordPre w) (RetPost (.int (leadW w))) :=
  leadingEmptyOrRemoved_correct program iter_finds.1 countrZero_correct w

theorem skip_program (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) :
    Triple program skipFn (SkipPre ib io cb ep s q) (SkipPost ib io cb ep s q) :=
  skip_correct program iter_finds.2.1 spanOverConstByte_correct iter_finds.2.2.1 load_correct iter_finds.2.2.2.1
    leadingEmptyOrRemoved_program ib io cb ep s q

theorem ctor_program (ib io cb : Nat) (ep : Value) (s : TbcDs.MapM Int Int) (q : Nat) :
    Triple program IteratorFn (CtorPre ib io cb ep s q) (SkipPost ib io cb ep s q) :=
  ctor_correct program iter_finds.2.2.2.2.1 skip_program ib io cb ep s q

theorem begin_program (rb ro pb off g : Nat) (st : MapState) :
    Triple program beginFn (BeginPre rb ro pb off g st) (BeginPost rb ro pb off g st) :=
  begin_correct program iter_finds.2.2.2.2.2 ctor_program rb ro pb off g st

theorem deref_program (ib io pb off g : Nat) (st : MapState) (p : Nat) :
    Triple program operator_Fn (DerefPre ib io pb off g st p) (DerefPost pb off g st p) :=
  deref_correct program ib io pb off g st p

theorem arrow_program (ib io pb off g : Nat) (st : MapState) (p : Nat) :
    Triple program operator_Fn_2 (DerefPre ib io pb off g st p) (DerefPost pb off g st p) :=
  arrow_correct program ib io pb off g st p

end TbcHeap.Lowered.MapIter
