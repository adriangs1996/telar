import TbcHeap.Flow
import TbcHeap.MapGrow
import TbcDs.MapClone

/-!
# `ds::Map::clone`

`clone() const` constructs the empty copy at the result's place, `Map copy{*memory_}` (`ctor_correct`),
returns it when the map has no storage, and otherwise takes a block of as many slots from the
allocator (`allocateBlock`), stores it, `resetControl`s it (a `memset` and the sentinel), and copies
slot by slot: a full slot's entry by `std::construct_at` with the trivial copy constructor, which the
lowering gives as a `memcpy` of its 8 bytes (`copyEntry_correct`), counting it in `size_`, and every
byte that is not empty by `setControl`, so that removed slots stay removed; then `growth_left_`. The
rest of the function after the copy's construction unwinds to a landing pad that ends the locals made
after the copy, the last first, destroys the copy (`dtor_correct`) and resumes: only `allocateBlock` throws, `std::bad_alloc` when `malloc` gives null,
before the copy holds the block, so the pad frees nothing.

`clone_correct`: on return the result holds `MapM.clone` of the table (`TbcDs/MapClone.lean`), the same
slots, control bytes and counts, with the same allocator, in a block of its own, the only one alive from
`m.next` on; below `m.next` only the result's 48 bytes change. `clone_grants`: under an oracle that
`Grants`, it returns; its exception needs `malloc`'s null.

The proof steps a frame alone on the stack with `MapGrow.lean`'s kit (`Env`), the loop's head kept by
`LoopAt`: after the slots below `j`, the copy's control bytes are `cloneCtl` and its entries the full
slots' below `j` (`CopyAt`); `cl_iter` copies one slot, `cl_loop` runs to the last one, and `cl_exit`
builds the result's `MapAt`.
-/

namespace TbcHeap.Lowered.MapClone

open TbcHeap.Flow

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.MapInt
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8 IdPre IdPost SpanCtorPost SpanSizePre ViewSizePost ViewPre ViewDataPost)
open TbcDs (Ctrl)

/-! ## What `clone` needs and gives -/

/-- What `clone()` needs: the result's place, 48 bytes of a block reached only through its root, and
the `Map`, its storage and the global apart from it, as the `sret noalias` result is. -/
def ClonePre (rb roff pb off g : Nat) (st : MapState) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb roff 0, .ptr pb off 0] ∧ MapAt m pb off g st ∧ m.Own rb ∧ roff + 48 ≤ (m.blocks rb).size ∧
    rb ≠ pb ∧ rb ≠ g ∧ ∀ hb, Storage m pb off hb → rb ≠ hb

/-- `clone()`: the result holds the model's copy, the same slots, control bytes and counts, with the
allocator, and owns the only block alive from `m.next` on, its storage, when it has one; below `m.next`
only the result's 48 bytes change, so the `Map` and its storage read as they did. When `malloc` gives
null, `std::bad_alloc`, with nothing allocated alive and only the result's bytes written. It never traps. -/
def ClonePost (rb roff pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => MapAt m' rb roff g { st with map := st.map.clone } ∧ Keeps m.next m m' (.ptr rb roff 0) 48 ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Storage m' rb roff b) ∧
      (∀ hb, Storage m' rb roff hb → m.next ≤ hb) ∧ m'.Fresh ∧ m.next ≤ m'.next
  | .unwind e, m' => e = "std::bad_alloc" ∧ 0 < st.map.mask ∧ Keeps m.next m m' (.ptr rb roff 0) 48 ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-! ## Steps a cleanup takes -/

/-- Back from a call without a destination that returned a value. -/
private theorem g_back' {P : Program} {o : Oracle} {f : Func} {L : List Nat} {b i : Nat} {g : String} {args : List Operand}
    {n : Nat} {s : State} {m' : Mem} {v : Value}
    (hs : (F f L b i).stmt? = some (.call none g args)) (h : (P.run o n s).After (F f L b i) [] (.ret (some v)) m') :
    ∃ k', Reach P o s (St m' k' (F f L b (i + 1))) := by
  obtain ⟨k', hk⟩ := h.ret_ex
  exact ⟨k', Reach.step ⟨n, hk⟩ (step_resume hs)⟩

/-- The empty map depends on its 48 bytes and the global alone. -/
private theorem keep0 {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) (h0 : st.map.mask = 0)
    (rp : ∀ o ty, m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty)
    (rg : ∀ o ty, m'.read (.ptr g o 0) ty = m.read (.ptr g o 0) ty)
    (op : m'.Own pb) (sp : (m'.blocks pb).size = (m.blocks pb).size)
    (og : m'.Own g) (sg : (m'.blocks g).size = (m.blocks g).size) (gl : m'.globals = m.globals) :
    MapAt m' pb off g st := by
  obtain ⟨gn, -, gsz, gcells⟩ := h.global
  refine ⟨op, by rw [sp]; exact h.fits, h.apart, ⟨by rw [gl]; exact gn, og, by rw [sg]; exact gsz,
      fun c hc => by rw [rg]; exact gcells c hc⟩,
    by rw [rp]; exact h.memory, h.memoryPtr, by rw [rp]; exact h.mask,
    by rw [rp]; exact h.size, by rw [rp]; exact h.growth, h.inv, h.probe, h.unique, h.bits, h.keys,
    h.count, h.noSentinel, ?_⟩
  rcases h.storage with ⟨h0', h1, rc, re, ctl, en⟩ | ⟨h7, -⟩
  · exact Or.inl ⟨h0', h1, by rw [rp]; exact rc, by rw [rp]; exact re, fun i hi => by rw [rg]; exact ctl i hi, en⟩
  · omega

/-- The empty `Map` the constructor leaves is the model's copy of one whose mask is 0. -/
private theorem clone_empty {m : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) (h0 : st.map.mask = 0) :
    ({ st with map := st.map.clone } : MapState) = emptyState st.memory := by
  obtain ⟨-, hs, hshape, -⟩ := h.inv
  rcases h.storage with ⟨-, hg, -, -, -, -⟩ | ⟨h7, -⟩
  · have hz : st.size = 0 := by rw [h.count]; unfold TbcDs.MapM.fullCount; rw [h0]; rfl
    have hc : ∀ i, (if i < st.map.mask + 8 then st.map.control i else Ctrl.empty) = emptyGroup i := by
      intro i
      rw [h0]
      by_cases i0 : i = 0
      · subst i0; rw [h0] at hs; simp [hs, emptyGroup]
      · rcases hshape with ⟨-, he⟩ | ⟨h7, -⟩
        · by_cases i8 : i < 8
          · simp [i8, he i i8 (by omega), emptyGroup, i0]
          · simp [i8, emptyGroup, i0]
        · omega
    simp only [emptyState, TbcDs.MapM.clone]
    obtain ⟨map, size, growth, memory⟩ := st
    simp only at h0 hz hg hc ⊢
    subst hz hg
    congr 1
    obtain ⟨mask, control, entries⟩ := map
    simp only at h0 hc ⊢
    subst h0
    congr 1
    exact funext hc
  · omega

/-- The target reads what the source did and is returned; nothing else is written. -/
def CopyPost (tb to sb so : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => p = .ptr tb to 0 ∧
      (∀ off ty, off + ty.width ≤ 8 → m'.read (.ptr tb (to + off) 0) ty = m.read (.ptr sb (so + off) 0) ty) ∧
      Keeps m.next m m' (.ptr tb to 0) 8 ∧ m'.Own tb ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem copyEntry_correct (tb to sb so : Nat) :
    Triple program construct_atFn (RelocPre tb to sb so) (CopyPost tb to sb so) := by
  intro orc m vs k ⟨fresh, hvs, ne, owt, ows, ft, fs⟩
  subst hvs
  have tlt : tb < m.next := Nat.lt_of_not_le fun h => by have := fresh tb h; rw [owt.1] at this; cases this
  have slt : sb < m.next := Nat.lt_of_not_le fun h => by have := fresh sb h; rw [ows.1] at this; cases this
  have acc : construct_atFn.accepts [.ptr tb to 0, .ptr sb so 0] = true := by
    simp [Func.accepts, construct_atFn, MemTy.admits]
  let f := construct_atFn
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m [(.ptr tb to 0, 8)] (fun _ => False) [] [tb] (m.allocLocals f.locals [.ptr tb to 0, .ptr sb so 0]).1 _ _ _ :=
    ⟨E00.inv.weaken (by simp) (by simp), E00.nodup, E00.apart,
      fun z hz hm => by simp at hz hm; omega, fun z hz => by simp at hz; rw [enter_next]; omega,
      fun _ _ => rfl, E00.len, E00.loc⟩
  rw [enter_call k acc]
  have lowE := fun b' (lt : b' < m.next) => enter_low (f := f) (vs := [.ptr tb to 0, .ptr sb so 0]) lt
  obtain ⟨m1, R1, E1, cp1, kp1, own1, -⟩ := g_memcpy (P := program) (o := orc) (k := k) (b := 0) (i := 0) E0
    (by decide +kernel) rfl (g_ops3 (E0.var (x := 0) rfl (.head _) rfl) (E0.var (x := 1) rfl (.head _) rfl) (operand_const 8))
    (Mem.Own.of_block_eq (lowE tb tlt) owt) (Mem.Own.of_block_eq (lowE sb slt) ows) ne (by rw [lowE tb tlt]; exact ft)
    (by rw [lowE sb slt]; exact fs) (Or.inr ⟨8, .head _, Nat.le_refl _⟩)
    (fun x cs hx hl => by have := (E0.below hl).1; omega)
  refine (R1.step (g_ret rfl (E1.var (x := 0) rfl (.head _) rfl))).done (r := .ret (some (.ptr tb to 0))) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E1.release (b := 0) (i := 1)
  have bF := E1.relZ (z := tb) (by simp) 0 1
  refine ⟨rfl, fun off ty h => ?_, kF.single, kF.owned tb tlt id owt, freshF, deadF, nextF⟩
  rw [read_of_block_eq bF, cp1 off ty h, read_of_block_eq (lowE sb slt)]

/-! ## Comparisons of an `int` -/

theorem g_le32 {x : Int} (h1 : -2 ^ 31 ≤ x) (h2 : x < 2 ^ 31) :
    TbcCore.BinOp.eval .le ⟨32, true⟩ 0 x = .ok (if 0 ≤ x then 1 else 0) := by
  have e : (⟨32, true⟩ : IntTy).wrap x = x := g_wrap32 h1 h2
  have e0 : (⟨32, true⟩ : IntTy).wrap 0 = 0 := by decide
  simp only [TbcCore.BinOp.eval, e, e0]

private theorem g_ne32 {x y : Int} (h1 : -2 ^ 31 ≤ x) (h2 : x < 2 ^ 31) (h3 : -2 ^ 31 ≤ y) (h4 : y < 2 ^ 31) :
    TbcCore.BinOp.eval .ne ⟨32, true⟩ x y = .ok (if x = y then 0 else 1) := by
  have e : (⟨32, true⟩ : IntTy).wrap x = x := g_wrap32 h1 h2
  have e' : (⟨32, true⟩ : IntTy).wrap y = y := g_wrap32 h3 h4
  simp only [TbcCore.BinOp.eval, e, e']

/-! ## The copy's control bytes, slot by slot -/

/-- The copy's control bytes after the slots below `j`: those slots' bytes and their copies past the
sentinel, the sentinel, and empty slots. -/
private def cloneCtl (s : TbcDs.MapM Int Int) (j i : Nat) : Ctrl :=
  if i = s.mask then .sentinel
  else if i < s.mask then (if i < j then s.control i else .empty)
  else if i - (s.mask + 1) < j then s.control i else .empty

/-- How many of the slots below `j` are full. -/
private def fullBelow (s : TbcDs.MapM Int Int) (j : Nat) : Nat := TbcDs.MapM.countBelow (fun i => (s.control i).isFull) j

private theorem cloneCtl_zero (s : TbcDs.MapM Int Int) (i : Nat) :
    ctrlByte (cloneCtl s 0 i) = if i = s.mask then -1 else -128 := by
  unfold cloneCtl
  by_cases e : i = s.mask
  · simp [e, ctrlByte]
  · simp [e, ctrlByte]

private theorem inv_mirror {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) :
    ∀ i < 7, s.control (s.mask + 1 + i) = s.control i := by
  rcases inv.2.2.1 with ⟨h0, -⟩ | ⟨-, hm⟩
  · omega
  · exact hm

/-- `setControl` of slot `j`: its byte and its copy. -/
private theorem cloneCtl_set {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) {j i : Nat} (hj : j < s.mask)
    (hi : i < s.mask + 8) :
    cloneCtl s (j + 1) i = if i = j ∨ i = mirror s.mask j then s.control j else cloneCtl s j i := by
  have hm := inv_mirror inv h7
  unfold cloneCtl mirror
  by_cases e1 : i = s.mask
  · have : ¬ (i = j ∨ i = if j < 7 then s.mask + 1 + j else j) := by split <;> omega
    rw [ite_eq_right this]
    simp [e1]
  by_cases e2 : i < s.mask
  · by_cases e3 : i = j
    · subst e3; simp [e1, e2]
    · have : ¬ (i = j ∨ i = if j < 7 then s.mask + 1 + j else j) := by split <;> omega
      rw [ite_eq_right this]
      simp only [e1, e2, ite_false, ite_true]
      by_cases e4 : i < j
      · simp [e4, show i < j + 1 by omega]
      · simp [e4, show ¬ i < j + 1 by omega]
  · by_cases e3 : i - (s.mask + 1) = j
    · have hj7 : j < 7 := by omega
      have : i = (if j < 7 then s.mask + 1 + j else j) := by rw [ite_eq_left hj7]; omega
      rw [ite_eq_left (Or.inr this)]
      simp only [e1, e2, ite_false, show i - (s.mask + 1) < j + 1 by omega, ite_true]
      rw [show i = s.mask + 1 + j by omega, hm j hj7]
    · have : ¬ (i = j ∨ i = if j < 7 then s.mask + 1 + j else j) := by split <;> omega
      rw [ite_eq_right this]
      simp only [e1, e2, ite_false]
      by_cases e4 : i - (s.mask + 1) < j
      · simp [e4, show i - (s.mask + 1) < j + 1 by omega]
      · simp [e4, show ¬ i - (s.mask + 1) < j + 1 by omega]

/-- An empty slot changes nothing. -/
private theorem cloneCtl_skip {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) {j i : Nat} (hj : j < s.mask)
    (hi : i < s.mask + 8) (he : s.control j = .empty) : cloneCtl s (j + 1) i = cloneCtl s j i := by
  rw [cloneCtl_set inv h7 hj hi]
  split
  · rename_i h
    rw [he]
    unfold cloneCtl mirror at *
    rcases h with h | h
    · subst h; simp [show ¬ i = s.mask by omega, show i < s.mask by omega]
    · split at h
      · simp [show ¬ i = s.mask by omega, show ¬ i < s.mask by omega, show ¬ i - (s.mask + 1) < j by omega]
      · subst h; simp [show ¬ i = s.mask by omega, show i < s.mask by omega]
  · rfl

/-- After every slot, the table's bytes. -/
private theorem cloneCtl_done {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) {i : Nat} (hi : i < s.mask + 8) :
    cloneCtl s s.mask i = s.control i := by
  unfold cloneCtl
  by_cases e1 : i = s.mask
  · subst e1; simp [inv.2.1]
  · by_cases e2 : i < s.mask
    · simp [e1, e2]
    · simp [e1, e2, show i - (s.mask + 1) < s.mask by omega]

/-! ## The copy while `clone` fills it -/

/-- The copy at `off` in block `rb`, its storage `hbN`: the allocator, the storage, the mask, `size_`
counting `cnt`, `growth_left_` 0; the storage a heap block of `9 * (mask + 1)` bytes, reached only
through its root, whose control bytes are `cloneCtl s jc`, and whose entries are those of the full
slots below `je`. -/
private structure CopyAt (m : Mem) (rb roff hbN : Nat) (s : TbcDs.MapM Int Int) (q : Value) (cnt jc je : Nat) : Prop where
  f0 : m.read (.ptr rb roff 0) .ptr = some q
  f8 : m.read (.ptr rb (roff + 8) 0) .ptr = some (.ptr hbN 0 0)
  f16 : m.read (.ptr rb (roff + 16) 0) .ptr = some (.ptr hbN (s.mask + 9) 0)
  f24 : m.read (.ptr rb (roff + 24) 0) u64 = some (.int s.mask)
  f32 : m.read (.ptr rb (roff + 32) 0) u64 = some (.int cnt)
  f40 : m.read (.ptr rb (roff + 40) 0) u64 = some (.int 0)
  own : m.Own hbN
  heap : (m.blocks hbN).kind = .heap
  size : (m.blocks hbN).size = 9 * (s.mask + 1)
  ctrl : ∀ i < s.mask + 8, m.read (.ptr hbN i 0) i8 = some (.int (ctrlByte (cloneCtl s jc i)))
  ents : ∀ i < je, (s.control i).isFull = true → ∀ k v, s.entries i = some (k, v) →
    m.read (.ptr hbN (s.mask + 9 + 8 * i) 0) i32 = some (.int k) ∧ m.read (.ptr hbN (s.mask + 9 + 8 * i + 4) 0) i32 = some (.int v)

section Copy

variable {m m' : Mem} {rb roff hbN : Nat} {s : TbcDs.MapM Int Int} {q : Value} {cnt jc je : Nat}

private theorem CopyAt.blk (h : CopyAt m rb roff hbN s q cnt jc je) (e1 : m'.blocks rb = m.blocks rb)
    (e2 : m'.blocks hbN = m.blocks hbN) : CopyAt m' rb roff hbN s q cnt jc je :=
  ⟨by rw [read_of_block_eq e1]; exact h.f0, by rw [read_of_block_eq e1]; exact h.f8,
    by rw [read_of_block_eq e1]; exact h.f16, by rw [read_of_block_eq e1]; exact h.f24,
    by rw [read_of_block_eq e1]; exact h.f32, by rw [read_of_block_eq e1]; exact h.f40,
    Mem.Own.of_block_eq e2 h.own, by rw [e2]; exact h.heap, by rw [e2]; exact h.size,
    fun i hi => by rw [read_of_block_eq e2]; exact h.ctrl i hi,
    fun i hi hf k v he => by rw [read_of_block_eq e2, read_of_block_eq e2]; exact h.ents i hi hf k v he⟩

private theorem CopyAt.keeps {N : Nat} {p : Value} {n : Nat} (h : CopyAt m rb roff hbN s q cnt jc je)
    (kp : Keeps N m m' p n) (l1 : rb < N) (l2 : hbN < N) (a1 : Apart p rb) (a2 : Apart p hbN) :
    CopyAt m' rb roff hbN s q cnt jc je := by
  have r1 : ∀ o ty, m'.read (.ptr rb o 0) ty = m.read (.ptr rb o 0) ty :=
    fun o ty => kp.read rb o 0 ty l1 fun pb po pt e => Or.inl (a1 pb po pt e)
  have r2 : ∀ o ty, m'.read (.ptr hbN o 0) ty = m.read (.ptr hbN o 0) ty :=
    fun o ty => kp.read hbN o 0 ty l2 fun pb po pt e => Or.inl (a2 pb po pt e)
  exact ⟨by rw [r1]; exact h.f0, by rw [r1]; exact h.f8, by rw [r1]; exact h.f16, by rw [r1]; exact h.f24,
    by rw [r1]; exact h.f32, by rw [r1]; exact h.f40, kp.own hbN l2 h.own, by rw [kp.kind hbN l2]; exact h.heap,
    by rw [(kp.root hbN _ l2 h.own.root).2.1]; exact h.size, fun i hi => by rw [r2]; exact h.ctrl i hi,
    fun i hi hf k v he => by rw [r2, r2]; exact h.ents i hi hf k v he⟩

private theorem CopyAt.loads (h : CopyAt m rb roff hbN s q cnt jc je) (ld : Loads m m') (l1 : rb < m.next)
    (l2 : hbN < m.next) : CopyAt m' rb roff hbN s q cnt jc je :=
  h.keeps (ld.keeps .null 0) l1 l2 (fun _ _ _ e => by cases e) (fun _ _ _ e => by cases e)

end Copy

/-! ## What `clone` runs over -/

/-- The objects `clone` may write: the result's 48 bytes. -/
private abbrev RS (rb roff : Nat) : List (Value × Nat) := [(.ptr rb roff 0, 48)]

/-- The `Map` `clone` copies, as it was on entry in `m0`, with storage `hb`, and the result's place. -/
private structure CCtx (m0 : Mem) (pb off g : Nat) (st : MapState) (rb roff hb : Nat) : Prop where
  map : MapAt m0 pb off g st
  fresh : m0.Fresh
  h7 : 7 ≤ st.map.mask
  rd8 : m0.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0)
  rd16 : m0.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0)
  sto : StorageAt m0 hb st.map
  small : 9 * (st.map.mask + 1) ≤ ptrdiffMax
  hbpb : hb ≠ pb
  rbpb : rb ≠ pb
  rbhb : rb ≠ hb
  rbg : rb ≠ g
  orb : m0.Own rb
  frb : roff + 48 ≤ (m0.blocks rb).size

private theorem out_rs {rb roff b o : Nat} {ty : MemTy} (ne : b ≠ rb) : ∀ r ∈ RS rb roff, Outside r.1 r.2 b o ty := by
  intro r hr
  simp only [RS, List.mem_singleton] at hr
  subst hr
  intro pb' po pt e
  cases e
  exact Or.inl ne

section Ctx

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {rb roff hb : Nat}

/-- Below the frame, but for the result, what `m0` read. -/
private theorem CCtx.rd (_ : CCtx m0 pb off g st rb roff hb) {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells}
    (E : Env cloneFn m0 (RS rb roff) (fun _ => False) H Z mz mm L σ) {b : Nat} (lt : b < m0.next) (ne : b ≠ rb)
    (o : Nat) (ty : MemTy) : mm.read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty :=
  E.inv.keeps.read b o 0 ty lt id (out_rs ne)

private theorem CCtx.own (_ : CCtx m0 pb off g st rb roff hb) {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells}
    (E : Env cloneFn m0 (RS rb roff) (fun _ => False) H Z mz mm L σ) {b : Nat} (lt : b < m0.next) (h : m0.Own b) :
    mm.Own b :=
  E.inv.keeps.owned b lt id h

private theorem CCtx.size (_ : CCtx m0 pb off g st rb roff hb) {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells}
    (E : Env cloneFn m0 (RS rb roff) (fun _ => False) H Z mz mm L σ) {b : Nat} (lt : b < m0.next) (h : m0.Own b) :
    (mm.blocks b).size = (m0.blocks b).size :=
  (E.inv.keeps.root b _ lt id h.root).2.1

private theorem CCtx.pblt (C : CCtx m0 pb off g st rb roff hb) : pb < m0.next := own_lt C.map.own C.fresh
private theorem CCtx.hblt (C : CCtx m0 pb off g st rb roff hb) : hb < m0.next := own_lt C.sto.own C.fresh
private theorem CCtx.rblt (C : CCtx m0 pb off g st rb roff hb) : rb < m0.next := own_lt C.orb C.fresh
private theorem CCtx.Mlt (C : CCtx m0 pb off g st rb roff hb) : st.map.mask < 2 ^ 60 := by
  have := C.small; unfold ptrdiffMax at this; omega

end Ctx

/-- The locals `clone`'s loop keeps: the result, `this`, the index. -/
private def σL (rb roff pb off j : Nat) : Nat → Option Cells := fun x =>
  if x = 0 then some [(0, .ptr, .ptr rb roff 0)] else if x = 1 then some [(0, .ptr, .ptr pb off 0)] else
  if x = 12 then some [(0, u64, .int j)] else none

/-- `clone`'s frame at the head of its loop, after the slots below `j`. -/
private structure LoopAt (m0 : Mem) (pb off : Nat) (st : MapState) (rb roff hbN j : Nat) (mz m : Mem) (L : List Nat) : Prop where
  env : Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz m L (σL rb roff pb off j)
  copy : CopyAt m rb roff hbN st.map st.memory (fullBelow st.map j) j j
  jle : j ≤ st.map.mask

section Loop

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {rb roff hb : Nat}

/-- Block 7, `++index`, back to the loop's head. -/
private theorem cl_inc (C : CCtx m0 pb off g st rb roff hb) {hbN j : Nat} {mz m : Mem} {L : List Nat}
    {σ : Nat → Option Cells} (E : Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr rb roff 0)]) (h1 : σ 1 = some [(0, .ptr, .ptr pb off 0)])
    (h12 : σ 12 = some [(0, u64, .int j)])
    (cp : CopyAt m rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) (j + 1) (j + 1))
    (hj : j < st.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m', Reach program orc (St m k (F cloneFn L 7 0)) (St m' k (F cloneFn L 5 0)) ∧
      LoopAt m0 pb off st rb roff hbN (j + 1) mz m' L := by
  have Mlt := C.Mlt
  obtain ⟨m1, s1, E1, -⟩ := g_assign (P := program) (o := orc) (k := k) (b := 7) (i := 0) (x := 12) (v := .int (j + 1 : Nat))
    E rfl h12 rfl (rvalue_binop' (E.int (x := 12) h12 (.head _) rfl) (int_const 1)
      (TbcHeap.Lowered.VecInt.add_eval (a := j) (b := 1) (by omega) (by decide) (by omega))) (g_u64 (by omega))
  refine ⟨m1, (Reach.one s1).step (g_goto rfl), ⟨E1.weaken fun x cs h => ?_,
    cp.blk ((E1.frz rb (by simp)).trans (E.frz rb (by simp)).symm) ((E1.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm),
    by omega⟩⟩
  simp only [σL] at h
  refine ⟨cs, ?_, fun _ h => h⟩
  split at h
  · cases h; subst_vars; simpa [upd] using h0
  split at h
  · cases h; subst_vars; simpa [upd] using h1
  split at h
  · cases h; subst_vars; simp [upd]
  · cases h

end Loop

section Copy

variable {m m' : Mem} {rb roff hbN : Nat} {s : TbcDs.MapM Int Int} {q : Value} {cnt jc je : Nat}

/-- `setControl` of slot `j` in the copy's storage: its byte and its copy. -/
private theorem CopyAt.setc (h : CopyAt m rb roff hbN s q cnt jc je) (inv : s.Inv) (h7 : 7 ≤ s.mask) (hj : jc < s.mask)
    (rt : m'.read (.ptr hbN (0 + jc) 0) i8 = some (.int (ctrlByte (s.control jc))))
    (rm : m'.read (.ptr hbN (0 + mirror s.mask jc) 0) i8 = some (.int (ctrlByte (s.control jc))))
    (ro : ∀ j t ty, j + ty.width ≤ 0 + jc ∨ 0 + jc + 1 ≤ j → j + ty.width ≤ 0 + mirror s.mask jc ∨ 0 + mirror s.mask jc + 1 ≤ j →
      m'.read (.ptr hbN j t) ty = m.read (.ptr hbN j t) ty)
    (W : Writes m m' (.ptr hbN 0 0) (s.mask + 8)) (l1 : rb < m.next) (l2 : hbN < m.next) (ne : rb ≠ hbN) :
    CopyAt m' rb roff hbN s q cnt (jc + 1) je := by
  have r1 : ∀ o ty, m'.read (.ptr rb o 0) ty = m.read (.ptr rb o 0) ty :=
    fun o ty => W.keeps.read rb o 0 ty l1 fun pb po pt e => by cases e; exact Or.inl ne
  have mlt : mirror s.mask jc < s.mask + 8 := by unfold mirror; split <;> omega
  refine ⟨by rw [r1]; exact h.f0, by rw [r1]; exact h.f8, by rw [r1]; exact h.f16, by rw [r1]; exact h.f24,
    by rw [r1]; exact h.f32, by rw [r1]; exact h.f40, W.keeps.own hbN l2 h.own, by rw [W.keeps.kind hbN l2]; exact h.heap,
    by rw [(W.keeps.root hbN _ l2 h.own.root).2.1]; exact h.size, fun i hi => ?_, fun i hi hf k v he => ?_⟩
  · rw [cloneCtl_set inv h7 hj hi]
    split
    · rename_i hc
      rcases hc with hc | hc
      · subst hc; simpa using rt
      · subst hc; simpa using rm
    · rename_i hc
      have m1 : ¬ i = mirror s.mask jc := fun e => hc (Or.inr e)
      rw [ro i 0 i8 (by simp [MemTy.width]; omega) (by simp [MemTy.width]; omega)]
      exact h.ctrl i hi
  · obtain ⟨a, b⟩ := h.ents i hi hf k v he
    exact ⟨by rw [ro _ 0 i32 (by simp [MemTy.width]; omega) (by simp [MemTy.width]; omega)]; exact a,
      by rw [ro _ 0 i32 (by simp [MemTy.width]; omega) (by simp [MemTy.width]; omega)]; exact b⟩

/-- The entry of slot `je`, copied into the copy's storage. -/
private theorem CopyAt.entry {N : Nat} {k0 v0 : Int} (h : CopyAt m rb roff hbN s q cnt jc je)
    (kp : Keeps N m m' (.ptr hbN (s.mask + 9 + 8 * je) 0) 8)
    (rk : m'.read (.ptr hbN (s.mask + 9 + 8 * je) 0) i32 = some (.int k0))
    (rv : m'.read (.ptr hbN (s.mask + 9 + 8 * je + 4) 0) i32 = some (.int v0))
    (he : s.entries je = some (k0, v0)) (l1 : rb < N) (l2 : hbN < N) (ne : rb ≠ hbN) :
    CopyAt m' rb roff hbN s q cnt jc (je + 1) := by
  have r1 : ∀ o ty, m'.read (.ptr rb o 0) ty = m.read (.ptr rb o 0) ty :=
    fun o ty => kp.read rb o 0 ty l1 fun pb po pt e => by cases e; exact Or.inl ne
  have r2 : ∀ o ty, o + ty.width ≤ s.mask + 9 + 8 * je ∨ s.mask + 9 + 8 * je + 8 ≤ o →
      m'.read (.ptr hbN o 0) ty = m.read (.ptr hbN o 0) ty :=
    fun o ty d => kp.read hbN o 0 ty l2 fun pb po pt e => by cases e; exact Or.inr d
  refine ⟨by rw [r1]; exact h.f0, by rw [r1]; exact h.f8, by rw [r1]; exact h.f16, by rw [r1]; exact h.f24,
    by rw [r1]; exact h.f32, by rw [r1]; exact h.f40, kp.own hbN l2 h.own, by rw [kp.kind hbN l2]; exact h.heap,
    by rw [(kp.root hbN _ l2 h.own.root).2.1]; exact h.size,
    fun i hi => by rw [r2 _ _ (Or.inl (by simp [MemTy.width]; omega))]; exact h.ctrl i hi, fun i hi hf k v he' => ?_⟩
  by_cases e : i = je
  · subst e; rw [he] at he'; cases he'; exact ⟨rk, rv⟩
  · obtain ⟨a, b⟩ := h.ents i (by omega) hf k v he'
    exact ⟨by rw [r2 _ _ (by simp [MemTy.width]; omega)]; exact a, by rw [r2 _ _ (by simp [MemTy.width]; omega)]; exact b⟩

/-- `++size_`. -/
private theorem CopyAt.store32 {cnt' : Nat} (h : CopyAt m rb roff hbN s q cnt jc je)
    (r32 : m'.read (.ptr rb (roff + 32) 0) u64 = some (.int cnt'))
    (dis : ∀ off' (ty' : MemTy) tg, off' + ty'.width ≤ roff + 32 ∨ roff + 32 + u64.width ≤ off' →
      m'.read (.ptr rb off' tg) ty' = m.read (.ptr rb off' tg) ty')
    (oth : m'.blocks hbN = m.blocks hbN) : CopyAt m' rb roff hbN s q cnt' jc je := by
  have w8 : (MemTy.ptr).width = 8 := rfl
  have w64 : (u64 : MemTy).width = 8 := rfl
  refine ⟨by rw [dis _ _ _ (by rw [w8]; omega)]; exact h.f0, by rw [dis _ _ _ (by rw [w8]; omega)]; exact h.f8,
    by rw [dis _ _ _ (by rw [w8]; omega)]; exact h.f16, by rw [dis _ _ _ (by rw [w64]; omega)]; exact h.f24, r32,
    by rw [dis _ _ _ (by rw [w64]; omega)]; exact h.f40, Mem.Own.of_block_eq oth h.own, by rw [oth]; exact h.heap,
    by rw [oth]; exact h.size, fun i hi => by rw [read_of_block_eq oth]; exact h.ctrl i hi,
    fun i hi hf k v he => by rw [read_of_block_eq oth, read_of_block_eq oth]; exact h.ents i hi hf k v he⟩

end Copy

/-- The locals at block 10: the loop's, and the slot's control byte. -/
private def σT (rb roff pb off j : Nat) (c : Int) : Nat → Option Cells := fun x =>
  if x = 0 then some [(0, .ptr, .ptr rb roff 0)] else if x = 1 then some [(0, .ptr, .ptr pb off 0)] else
  if x = 12 then some [(0, u64, .int j)] else if x = 15 then some [(0, i8, .int c)] else none

section Loop

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {rb roff hb : Nat}

set_option maxHeartbeats 8000000 in
/-- Blocks 10 and 11: a slot that is not empty has its byte set in the copy; then block 7. -/
private theorem cl_tail (C : CCtx m0 pb off g st rb roff hb) {hbN j : Nat} {mz m : Mem} {L : List Nat}
    {σ : Nat → Option Cells} (E0 : Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr rb roff 0)]) (h1 : σ 1 = some [(0, .ptr, .ptr pb off 0)])
    (h12 : σ 12 = some [(0, u64, .int j)]) (h15 : σ 15 = some [(0, i8, .int (ctrlByte (st.map.control j)))])
    (cp : CopyAt m rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1))
    (hj : j < st.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m' L' mz' k', Reach program orc (St m k (F cloneFn L 10 0)) (St m' k' (F cloneFn L' 5 0)) ∧
      LoopAt m0 pb off st rb roff hbN (j + 1) mz' m' L' := by
  have Mlt := C.Mlt
  have h7 := C.h7
  have inv := C.map.inv
  have cb := ctrlByte_bounds (C.map.bits j (by omega))
  have hlen : L.length = 32 := by rw [E0.len]; rfl
  have hN := E0.hlt (z := hbN) (by simp)
  have rbN : rb ≠ hbN := by have := C.rblt; omega
  have E : Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz m L
      (σT rb roff pb off j (ctrlByte (st.map.control j))) := E0.weaken fun x cs h => by
    simp only [σT] at h
    refine ⟨cs, ?_, fun _ h => h⟩
    split at h
    · cases h; subst_vars; exact h0
    split at h
    · cases h; subst_vars; exact h1
    split at h
    · cases h; subst_vars; exact h12
    split at h
    · cases h; subst_vars; exact h15
    · cases h
  -- Block 10: `byte != Group::empty`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 10) (i := 0) (x := 27)
    (v := .int (ctrlByte (st.map.control j))) E rfl rfl rfl
    (fun m' E' => rvalue_cast_eq (E'.int (x := 15) rfl (.head _) rfl) (g_wrap32 (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 10) (i := 2) (x := 28)
    (v := .int (-128)) E1 rfl rfl rfl (fun m' E' => rvalue_cast_eq (int_const (-128)) (by decide)) (by decide)
  obtain ⟨m3, R3, E3, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 10) (i := 4) (x := 29)
    (v := .int (if ctrlByte (st.map.control j) = -128 then 0 else 1)) E2 rfl rfl rfl
    (fun m' E' => rvalue_binop' (E'.int (x := 27) rfl (.head _) rfl) (E'.int (x := 28) rfl (.head _) rfl)
      (g_ne32 (by omega) (by omega) (by decide) (by decide)))
    (by split <;> rfl)
  have cp3 : CopyAt m3 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1) :=
    cp.blk ((E3.frz rb (by simp)).trans (E.frz rb (by simp)).symm) ((E3.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm)
  by_cases he : st.map.control j = .empty
  · -- An empty slot: on to block 7.
    have s4 := g_br (P := program) (o := orc) (k := k) (m := m3) (f := cloneFn) (b := 10) (i := 6) (l := 7) rfl
      (E3.int (x := 29) rfl (.head _) rfl) (by simp [he, ctrlByte])
    have cpN : CopyAt m3 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) (j + 1) (j + 1) :=
      ⟨cp3.f0, cp3.f8, cp3.f16, cp3.f24, cp3.f32, cp3.f40, cp3.own, cp3.heap, cp3.size,
        fun i hi => by rw [cloneCtl_skip inv h7 hj hi he]; exact cp3.ctrl i hi, cp3.ents⟩
    obtain ⟨m', R', LA'⟩ := cl_inc C E3 rfl rfl rfl cpN hj orc k
    exact ⟨m', _, _, k, R1.trans R2 |>.trans R3 |>.step s4 |>.trans R', LA'⟩
  · have ne : ctrlByte (st.map.control j) ≠ -128 := fun e => by
      apply he
      revert e cb
      cases st.map.control j <;> simp [ctrlByte] <;> omega
    have s4 := g_br (P := program) (o := orc) (k := k) (m := m3) (f := cloneFn) (b := 10) (i := 6) (l := 11) rfl
      (E3.int (x := 29) rfl (.head _) rfl) (by simp [ne])
    -- Block 11: `setControl(copy.controlMut(), index, byte)`.
    obtain ⟨m5, s5, E5, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 11) (i := 0) (x := 30) E3 rfl rfl
    obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 11) (i := 1) (x := 31)
      (v := .ptr m3.next 0 0) E5 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨o30, z30⟩ := E6.ownsz (x := 30) (bx := m3.next) rfl (by simp [hlen]) rfl
    have b30 := E6.below (x := 30) (bx := m3.next) (by simp [hlen])
    have cp6 : CopyAt m6 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1) :=
      cp3.blk ((E6.frz rb (by simp)).trans (E3.frz rb (by simp)).symm) ((E6.frz hbN (by simp)).trans (E3.frz hbN (by simp)).symm)
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := g_call (P := program) (o := orc) (k := k) (b := 11) (i := 3) (f := cloneFn)
      (dest := none) rfl (g_ops2 (E6.var (x := 31) rfl (.head _) rfl) (E6.var (x := 0) rfl (.head _) rfl))
      (by decide +kernel) (controlMut_correct (.ptr m3.next 0 0) rb roff (.ptr hbN 0 0) st.map.mask)
      ⟨E6.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o30.root 0,
        fun _ _ _ e => by cases e; rw [z30]; simp [LocalTy.size], C.own E6 C.rblt C.orb,
        by rw [C.size E6 C.rblt C.orb]; exact C.frb, cp6.f8, cp6.f24, by show st.map.mask + 8 < 2 ^ 64; omega,
        Or.inr ⟨hbN, 0, rfl, cp6.own.1⟩, fun _ _ _ e => by cases e; have := C.rblt; omega⟩
    rcases r7 with ((_ | _) | _ | _) <;> try exact hp7.elim
    obtain ⟨rp7, rn7, W7⟩ := hp7
    obtain ⟨k7, R7⟩ := g_back rfl ha7
    have E7 := E6.wrote (x := 30) (by simp [hlen]) rfl rfl W7 [(0, .ptr, .ptr hbN 0 0), (8, u64, .int (st.map.mask + 8 : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp7; exact rn7)
    have cp7 : CopyAt m7 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1) :=
      cp6.keeps W7.keeps (by have := E6.inv.next; have := C.rblt; omega) (E6.zlt hbN (by simp))
        (fun _ _ _ e h => by cases e; have := C.rblt; omega)
        (fun _ _ _ e h => by cases e; exact E6.zne (x := 30) (bx := m3.next) (by simp) (by simp [hlen]) h)
    obtain ⟨o30', r30a⟩ := E7.cell (x := 30) rfl (bx := m3.next) (by simp [hlen]) (.head _)
    have r30b := (E7.cell (x := 30) rfl (bx := m3.next) (by simp [hlen]) (.tail _ (.head _))).2
    obtain ⟨n8, r8, m8, hp8, ha8⟩ := g_call (P := program) (o := orc) (k := k7) (b := 11) (i := 4) (f := cloneFn)
      (dest := none) rfl (g_ops4 (E7.at (r := 31) (off := 0) rfl (.head _) rfl o30' r30a)
        (E7.at (r := 31) (off := 8) rfl (.head _) rfl o30' r30b) (E7.var (x := 12) rfl (.head _) rfl)
        (E7.var (x := 15) rfl (.head _) rfl))
      (by decide +kernel) (setControl_correct hbN 0 st.map.mask j (ctrlByte (st.map.control j)))
      ⟨E7.inv.fresh, by simp, inv.1, h7, Mlt, hj, cb.1, cb.2,
        TbcHeap.Lowered.BoxInt.Mem.Root.canWrite cp7.own.root 0, by rw [cp7.size]; omega⟩
    rcases r8 with ((_ | _) | _ | _) <;> try exact hp8.elim
    obtain ⟨rt8, rm8, ro8, W8⟩ := hp8
    obtain ⟨k8, R8⟩ := g_back rfl ha8
    have E8 := E7.keeps W8.keeps W8.fresh W8.dead W8.next (Or.inl fun _ _ _ e => by cases e; exact hN.1)
      (fun pb' po pt e x cs hx hl => by cases e; exact E7.zne (z := hbN) (by simp) hl rfl)
    have cp8 : CopyAt m8 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) (j + 1) (j + 1) :=
      cp7.setc inv h7 hj rt8 rm8 ro8 W8 (by have := E7.inv.next; have := C.rblt; omega) (E7.zlt hbN (by simp)) rbN
    obtain ⟨m9, s9, E9, -⟩ := g_dead (P := program) (o := orc) (k := k8) (b := 11) (i := 5) (x := 30) E8 rfl
      (by rw [E8.len]; decide)
    have cp9 := cp8.blk (E9.frz rb (by simp)) (E9.frz hbN (by simp))
    obtain ⟨m', R', LA'⟩ := cl_inc C E9 rfl rfl rfl cp9 hj orc k8
    exact ⟨m', _, _, k8, R1.trans R2 |>.trans R3 |>.step s4 |>.step s5 |>.trans R6 |>.trans R7 |>.trans R8 |>.step s9
      |>.step (g_goto rfl) |>.trans R', LA'⟩

end Loop

section Loop

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {rb roff hb : Nat}

private theorem fullBelow_succ (s : TbcDs.MapM Int Int) (j : Nat) :
    fullBelow s (j + 1) = fullBelow s j + if (s.control j).isFull then 1 else 0 := rfl

private theorem fullBelow_le (s : TbcDs.MapM Int Int) : ∀ j, fullBelow s j ≤ j
  | 0 => Nat.le_refl _
  | j + 1 => by have := fullBelow_le s j; rw [fullBelow_succ]; split <;> omega

set_option maxHeartbeats 8000000 in
/-- Block 9: a full slot's entry, copied by `construct_at`, and `++copy.size_`. -/
private theorem cl_full (C : CCtx m0 pb off g st rb roff hb) {hbN j : Nat} {mz m : Mem} {L : List Nat}
    {σ : Nat → Option Cells} (E0 : Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr rb roff 0)]) (h1 : σ 1 = some [(0, .ptr, .ptr pb off 0)])
    (h12 : σ 12 = some [(0, u64, .int j)]) (h15 : σ 15 = some [(0, i8, .int (ctrlByte (st.map.control j)))])
    (cp : CopyAt m rb roff hbN st.map st.memory (fullBelow st.map j) j j)
    (hj : j < st.map.mask) (hf : (st.map.control j).isFull = true) (orc : Oracle) (k : Nat) :
    ∃ m' L' mz' k', Reach program orc (St m k (F cloneFn L 9 0)) (St m' k' (F cloneFn L' 10 0)) ∧
      Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz' m' L'
        (σT rb roff pb off j (ctrlByte (st.map.control j))) ∧
      CopyAt m' rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1) := by
  have Mlt := C.Mlt
  have hlen : L.length = 32 := by rw [E0.len]; rfl
  have hN := E0.hlt (z := hbN) (by simp)
  have rbN : rb ≠ hbN := by have := C.rblt; omega
  have hbN' : hb ≠ hbN := by have := C.hblt; omega
  have E : Env cloneFn m0 (RS rb roff) (fun _ => False) [hbN] [hbN, rb] mz m L
      (σT rb roff pb off j (ctrlByte (st.map.control j))) := E0.weaken fun x cs h => by
    simp only [σT] at h
    refine ⟨cs, ?_, fun _ h => h⟩
    split at h
    · cases h; subst_vars; exact h0
    split at h
    · cases h; subst_vars; exact h1
    split at h
    · cases h; subst_vars; exact h12
    split at h
    · cases h; subst_vars; exact h15
    · cases h
  obtain ⟨⟨k0, v0⟩, he⟩ : ∃ e, st.map.entries j = some e := Option.isSome_iff_exists.1 (C.map.inv.2.2.2 j hj hf)
  obtain ⟨rk, rv⟩ := C.sto.entries j hj k0 v0 he
  have alhb : ∀ {mm mz' : Mem} {H' Z' L' : List Nat} {σ'}, Env cloneFn m0 (RS rb roff) (fun _ => False) H' Z' mz' mm L' σ' →
      mm.Own hb ∧ (mm.blocks hb).size = 9 * (st.map.mask + 1) :=
    fun E' => ⟨C.own E' C.hblt C.sto.own, by rw [C.size E' C.hblt C.sto.own]; exact C.sto.size⟩
  -- `&copy.entriesMut()[index]`.
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 9) (i := 0) (x := 21) E rfl rfl
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 9) (i := 1) (x := 22)
    (v := .ptr m.next 0 0) E1 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨o21, z21⟩ := E2.ownsz (x := 21) (bx := m.next) rfl (by simp [hlen]) rfl
  have b21 := E2.below (x := 21) (bx := m.next) (by simp [hlen])
  have cp2 : CopyAt m2 rb roff hbN st.map st.memory (fullBelow st.map j) j j :=
    cp.blk ((E2.frz rb (by simp)).trans (E.frz rb (by simp)).symm) ((E2.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm)
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 9) (i := 3) (f := cloneFn)
    (dest := none) rfl (g_ops2 (E2.var (x := 22) rfl (.head _) rfl) (E2.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (entriesMut_correct (.ptr m.next 0 0) rb roff (.ptr hbN (st.map.mask + 9) 0) st.map.mask)
    ⟨E2.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o21.root 0,
      fun _ _ _ e => by cases e; rw [z21]; simp [LocalTy.size], C.own E2 C.rblt C.orb,
      by rw [C.size E2 C.rblt C.orb]; exact C.frb, cp2.f16, cp2.f24, by show st.map.mask < 2 ^ 64; omega,
      Or.inr ⟨hbN, st.map.mask + 9, rfl, cp2.own.1⟩, fun _ _ _ e => by cases e; have := C.rblt; omega⟩
  rcases r3 with ((_ | _) | _ | _) <;> try exact hp3.elim
  obtain ⟨rp3, rn3, W3⟩ := hp3
  obtain ⟨k3, R3⟩ := g_back rfl ha3
  have E3 := E2.wrote (x := 21) (by simp [hlen]) rfl rfl W3
    [(0, .ptr, .ptr hbN (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp3; exact rn3)
  have cp3 : CopyAt m3 rb roff hbN st.map st.memory (fullBelow st.map j) j j :=
    cp2.keeps W3.keeps (by have := E2.inv.next; have := C.rblt; omega) (E2.zlt hbN (by simp))
      (fun _ _ _ e h => by cases e; have := C.rblt; omega)
      (fun _ _ _ e h => by cases e; exact E2.zne (x := 21) (bx := m.next) (by simp) (by simp [hlen]) h)
  obtain ⟨m4, s4, E4, -⟩ := g_live (P := program) (o := orc) (k := k3) (b := 9) (i := 4) (x := 23) E3 rfl rfl
  obtain ⟨o21', r21a⟩ := E4.cell (x := 21) rfl (bx := m.next) (by simp [hlen]) (.head _)
  have r21b := (E4.cell (x := 21) rfl (bx := m.next) (by simp [hlen]) (.tail _ (.head _))).2
  have cp4 := cp3.blk ((E4.frz rb (by simp)).trans (E3.frz rb (by simp)).symm)
    ((E4.frz hbN (by simp)).trans (E3.frz hbN (by simp)).symm)
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := g_call (P := program) (o := orc) (k := k3) (b := 9) (i := 5) (f := cloneFn)
    (dest := some (.var 23)) rfl (g_ops2 (E4.var (x := 22) rfl (.head _) rfl) (E4.var (x := 12) rfl (.head _) rfl))
    (by decide +kernel) (indexEntry_correct (.ptr m.next 0 0) hbN (st.map.mask + 9) 0 st.map.mask j)
    ⟨E4.inv.fresh, rfl, by omega, o21'.root.canRead 0, r21a, r21b, cp4.own.1, by rw [cp4.size]; omega⟩
  obtain ⟨p5, rfl⟩ : ∃ p, r5 = .ret (some p) := by
    rcases r5 with ((_ | p) | _ | _)
    · exact hp5.elim
    · exact ⟨p, rfl⟩
    · exact absurd hp5.1 (by omega)
    · exact hp5.elim
  obtain ⟨-, rfl, ld5⟩ := hp5
  obtain ⟨k5, m6, R6, E6, -⟩ := g_backv (E4.loads ld5) rfl ha5 (x := 23) rfl rfl rfl
  have cp6 := (cp4.loads ld5 (by have := E4.inv.next; have := C.rblt; omega) (E4.zlt hbN (by simp))).blk
    (E6.frz rb (by simp)) (E6.frz hbN (by simp))
  -- `&entriesView()[index]`.
  obtain ⟨m7, s7, E7, -⟩ := g_live (P := program) (o := orc) (k := k5) (b := 9) (i := 6) (x := 24) E6 rfl rfl
  obtain ⟨m8, R8, E8, -⟩ := g_live_assign (P := program) (o := orc) (k := k5) (b := 9) (i := 7) (x := 25)
    (v := .ptr m6.next 0 0) E7 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨o24, z24⟩ := E8.ownsz (x := 24) (bx := m6.next) rfl (by simp [hlen]) rfl
  have b24 := E8.below (x := 24) (bx := m6.next) (by simp [hlen])
  have cp8 := cp6.blk ((E8.frz rb (by simp)).trans (E6.frz rb (by simp)).symm)
    ((E8.frz hbN (by simp)).trans (E6.frz hbN (by simp)).symm)
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := g_call (P := program) (o := orc) (k := k5) (b := 9) (i := 9) (f := cloneFn)
    (dest := none) rfl (g_ops2 (E8.var (x := 25) rfl (.head _) rfl) (E8.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (entriesView_correct (.ptr m6.next 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
    ⟨E8.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o24.root 0,
      fun _ _ _ e => by cases e; rw [z24]; simp [LocalTy.size], C.own E8 C.pblt C.map.own,
      by rw [C.size E8 C.pblt C.map.own]; exact C.map.fits, by rw [C.rd E8 C.pblt (Ne.symm C.rbpb)]; exact C.rd16,
      by rw [C.rd E8 C.pblt (Ne.symm C.rbpb)]; exact C.map.mask, by show st.map.mask < 2 ^ 64; omega,
      Or.inr ⟨hb, st.map.mask + 9, rfl, (alhb E8).1.1⟩, fun _ _ _ e => by cases e; have := C.pblt; omega⟩
  rcases r9 with ((_ | _) | _ | _) <;> try exact hp9.elim
  obtain ⟨rp9, rn9, W9⟩ := hp9
  obtain ⟨k9, R9⟩ := g_back rfl ha9
  have E9 := E8.wrote (x := 24) (by simp [hlen]) rfl rfl W9
    [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp9; exact rn9)
  have cp9 : CopyAt m9 rb roff hbN st.map st.memory (fullBelow st.map j) j j :=
    cp8.keeps W9.keeps (by have := E8.inv.next; have := C.rblt; omega) (E8.zlt hbN (by simp))
      (fun _ _ _ e h => by cases e; have := C.rblt; omega)
      (fun _ _ _ e h => by cases e; exact E8.zne (x := 24) (bx := m6.next) (by simp) (by simp [hlen]) h)
  obtain ⟨m10, s10, E10, -⟩ := g_live (P := program) (o := orc) (k := k9) (b := 9) (i := 10) (x := 26) E9 rfl rfl
  obtain ⟨o24', r24a⟩ := E10.cell (x := 24) rfl (bx := m6.next) (by simp [hlen]) (.head _)
  have r24b := (E10.cell (x := 24) rfl (bx := m6.next) (by simp [hlen]) (.tail _ (.head _))).2
  have cp10 := cp9.blk ((E10.frz rb (by simp)).trans (E9.frz rb (by simp)).symm)
    ((E10.frz hbN (by simp)).trans (E9.frz hbN (by simp)).symm)
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := g_call (P := program) (o := orc) (k := k9) (b := 9) (i := 11) (f := cloneFn)
    (dest := some (.var 26)) rfl (g_ops2 (E10.var (x := 25) rfl (.head _) rfl) (E10.var (x := 12) rfl (.head _) rfl))
    (by decide +kernel) (indexConstEntry_correct (.ptr m6.next 0 0) hb (st.map.mask + 9) 0 st.map.mask j)
    ⟨E10.inv.fresh, rfl, by omega, o24'.root.canRead 0, r24a, r24b, (alhb E10).1.1, by rw [(alhb E10).2]; omega⟩
  obtain ⟨p11, rfl⟩ : ∃ p, r11 = .ret (some p) := by
    rcases r11 with ((_ | p) | _ | _)
    · exact hp11.elim
    · exact ⟨p, rfl⟩
    · exact absurd hp11.1 (by omega)
    · exact hp11.elim
  obtain ⟨-, rfl, ld11⟩ := hp11
  obtain ⟨k11, m12, R12, E12, -⟩ := g_backv (E10.loads ld11) rfl ha11 (x := 26) rfl rfl rfl
  have cp12 := (cp10.loads ld11 (by have := E10.inv.next; have := C.rblt; omega) (E10.zlt hbN (by simp))).blk
    (E12.frz rb (by simp)) (E12.frz hbN (by simp))
  -- `std::construct_at(target, source)`, a `memcpy` of the entry.
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := g_call (P := program) (o := orc) (k := k11) (b := 9) (i := 12) (f := cloneFn)
    (dest := none) rfl (g_ops2 (E12.var (x := 23) rfl (.head _) rfl) (E12.var (x := 26) rfl (.head _) rfl))
    (by decide +kernel) (copyEntry_correct hbN (st.map.mask + 9 + 8 * j) hb (st.map.mask + 9 + 8 * j))
    ⟨E12.inv.fresh, rfl, Ne.symm hbN', cp12.own, (alhb E12).1, by rw [cp12.size]; omega, by rw [(alhb E12).2]; omega⟩
  rcases r13 with ((_ | p13) | _ | _) <;> try exact hp13.elim
  obtain ⟨-, cp13r, kp13, -, fr13, dd13, nx13⟩ := hp13
  obtain ⟨k13, R13⟩ := g_back' rfl ha13
  have E13 := E12.keeps kp13 fr13 dd13 nx13 (Or.inl fun _ _ _ e => by cases e; exact hN.1)
    (fun pb' po pt e x cs hx hl => by cases e; exact E12.zne (z := hbN) (by simp) hl rfl)
  have cp13 : CopyAt m13 rb roff hbN st.map st.memory (fullBelow st.map j) j (j + 1) :=
    cp12.entry kp13
      (by rw [← Nat.add_zero (st.map.mask + 9 + 8 * j), cp13r 0 i32 (by simp [MemTy.width]),
        C.rd E12 C.hblt (Ne.symm C.rbhb), Nat.add_zero]; simpa using rk)
      (by rw [cp13r 4 i32 (by simp [MemTy.width]), C.rd E12 C.hblt (Ne.symm C.rbhb)]; exact rv) he
      (by have := E12.inv.next; have := C.rblt; omega) (E12.zlt hbN (by simp)) rbN
  obtain ⟨m14, s14, E14, -⟩ := g_dead (P := program) (o := orc) (k := k13) (b := 9) (i := 13) (x := 21) E13 rfl
    (by rw [E13.len]; decide)
  obtain ⟨m15, s15, E15, -⟩ := g_dead (P := program) (o := orc) (k := k13) (b := 9) (i := 14) (x := 24) E14 rfl
    (by rw [E14.len]; decide)
  have cp15 := cp13.blk (E15.frz rb (by simp)) (E15.frz hbN (by simp))
  -- `++copy.size_`.
  have fl := fullBelow_le st.map j
  obtain ⟨m16, s16, E16, -, -, -, rd16, dis16, oth16, -⟩ := g_store_out (P := program) (o := orc) (k := k13) (b := 9)
    (i := 15) (q := .ptr rb roff 0) (n := 48) (pb := rb) (po := roff) (off := 32) (ty := u64) E15 rfl rfl (.head _) rfl
    (C.own E15 C.rblt C.orb) C.rblt (by rw [C.size E15 C.rblt C.orb]; have := C.frb; simp [MemTy.width]; omega)
    (rvalue_binop' (E15.atInt (r := 0) (off := 32) rfl (.head _) rfl (C.own E15 C.rblt C.orb) cp15.f32) (int_const 1)
      (TbcHeap.Lowered.VecInt.add_eval (a := fullBelow st.map j) (b := 1) (by omega) (by decide) (by omega)))
    (g_u64 (n := fullBelow st.map j + 1) (by omega)) (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have cp16 : CopyAt m16 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1) :=
    cp15.store32 (by rw [fullBelow_succ, if_pos hf]; exact rd16) dis16 (oth16 hbN (Ne.symm rbN))
  refine ⟨m16, _, m16, k13, (Reach.one s1).trans R2 |>.trans R3 |>.step s4 |>.trans R6 |>.step s7 |>.trans R8
    |>.trans R9 |>.step s10 |>.trans R12 |>.trans R13 |>.step s14 |>.step s15 |>.step s16 |>.step (g_goto rfl),
    E16.weaken fun x cs h => ?_, cp16⟩
  simp only [σT] at h
  refine ⟨cs, ?_, fun _ h => h⟩
  split at h
  · rename_i hx; subst hx; cases h; rfl
  split at h
  · rename_i hx; subst hx; cases h; rfl
  split at h
  · rename_i hx; subst hx; cases h; rfl
  split at h
  · rename_i hx; subst hx; cases h; rfl
  · cases h

end Loop

section Loop

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {rb roff hb : Nat}

set_option maxHeartbeats 8000000 in
/-- One slot: blocks 5 and 6, its control byte; block 9 for a full slot; blocks 10, 11 and 7. -/
private theorem cl_iter (C : CCtx m0 pb off g st rb roff hb) {hbN j : Nat} {mz m : Mem} {L : List Nat}
    (LA : LoopAt m0 pb off st rb roff hbN j mz m L) (hj : j < st.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m' L' mz' k', Reach program orc (St m k (F cloneFn L 5 0)) (St m' k' (F cloneFn L' 5 0)) ∧
      LoopAt m0 pb off st rb roff hbN (j + 1) mz' m' L' := by
  have E := LA.env
  have cp := LA.copy
  have Mlt := C.Mlt
  have hlen : L.length = 32 := by rw [E.len]; rfl
  have rbN : rb ≠ hbN := by have := C.rblt; have := E.hlt (z := hbN) (by simp); omega
  have cb := ctrlByte_bounds (C.map.bits j (by omega))
  -- Block 5: `index < mask_`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 14) (v := .int 1)
    E rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 12) rfl (.head _) rfl)
      (E'.atInt (r := 1) rfl (.head _) rfl (C.own E' C.pblt C.map.own)
        (by rw [C.rd E' C.pblt (Ne.symm C.rbpb)]; exact C.map.mask))
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_left hj])) rfl
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 5) (i := 2) (l := 6) rfl (E1.int (x := 14) rfl (.head _) rfl) rfl
  -- Block 6: `controlView()[index]`.
  obtain ⟨m3, s3, E3, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 6) (i := 0) (x := 15) E1 rfl rfl
  obtain ⟨m4, s4, E4, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 6) (i := 1) (x := 16) E3 rfl rfl
  obtain ⟨m5, R5, E5, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 2) (x := 17)
    (v := .ptr m3.next 0 0) E4 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨o16, z16⟩ := E5.ownsz (x := 16) (bx := m3.next) rfl (by simp [hlen]) rfl
  have b16 := E5.below (x := 16) (bx := m3.next) (by simp [hlen])
  have cp5 := cp.blk ((E5.frz rb (by simp)).trans (E.frz rb (by simp)).symm)
    ((E5.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm)
  have alhb : ∀ {mm mz' : Mem} {H' Z' L' : List Nat} {σ'}, Env cloneFn m0 (RS rb roff) (fun _ => False) H' Z' mz' mm L' σ' →
      mm.Own hb ∧ (mm.blocks hb).size = 9 * (st.map.mask + 1) :=
    fun E' => ⟨C.own E' C.hblt C.sto.own, by rw [C.size E' C.hblt C.sto.own]; exact C.sto.size⟩
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := g_call (P := program) (o := orc) (k := k) (b := 6) (i := 4) (f := cloneFn)
    (dest := none) rfl (g_ops2 (E5.var (x := 17) rfl (.head _) rfl) (E5.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (controlView_correct (.ptr m3.next 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨E5.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o16.root 0,
      fun _ _ _ e => by cases e; rw [z16]; simp [LocalTy.size], C.own E5 C.pblt C.map.own,
      by rw [C.size E5 C.pblt C.map.own]; exact C.map.fits, by rw [C.rd E5 C.pblt (Ne.symm C.rbpb)]; exact C.rd8,
      by rw [C.rd E5 C.pblt (Ne.symm C.rbpb)]; exact C.map.mask, by show st.map.mask + 8 < 2 ^ 64; omega,
      Or.inr ⟨hb, 0, rfl, (alhb E5).1.1⟩, fun _ _ _ e => by cases e; have := C.pblt; omega⟩
  rcases r6 with ((_ | _) | _ | _) <;> try exact hp6.elim
  obtain ⟨rp6, rn6, W6⟩ := hp6
  obtain ⟨k6, R6⟩ := g_back rfl ha6
  have E6 := E5.wrote (x := 16) (by simp [hlen]) rfl rfl W6 [(0, .ptr, .ptr hb 0 0), (8, u64, .int (st.map.mask + 8 : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp6; exact rn6)
  have cp6 := cp5.keeps W6.keeps (by have := E5.inv.next; have := C.rblt; omega) (E5.zlt hbN (by simp))
    (fun _ _ _ e h => by cases e; have := C.rblt; omega)
    (fun _ _ _ e h => by cases e; exact E5.zne (x := 16) (bx := m3.next) (by simp) (by simp [hlen]) h)
  obtain ⟨m7, s7, E7, -⟩ := g_live (P := program) (o := orc) (k := k6) (b := 6) (i := 5) (x := 18) E6 rfl rfl
  obtain ⟨o16', r16a⟩ := E7.cell (x := 16) rfl (bx := m3.next) (by simp [hlen]) (.head _)
  have r16b := (E7.cell (x := 16) rfl (bx := m3.next) (by simp [hlen]) (.tail _ (.head _))).2
  have cp7 := cp6.blk (E7.frz rb (by simp)) (E7.frz hbN (by simp))
  obtain ⟨n8, r8, m8, hp8, ha8⟩ := g_call (P := program) (o := orc) (k := k6) (b := 6) (i := 6) (f := cloneFn)
    (dest := some (.var 18)) rfl (g_ops2 (E7.var (x := 17) rfl (.head _) rfl) (E7.var (x := 12) rfl (.head _) rfl))
    (by decide +kernel) (indexConstByte_correct (.ptr m3.next 0 0) hb 0 0 (st.map.mask + 8) j)
    ⟨E7.inv.fresh, rfl, by omega, o16'.root.canRead 0, r16a, r16b, (alhb E7).1.1, by rw [(alhb E7).2]; omega⟩
  obtain ⟨p8, rfl⟩ : ∃ p, r8 = .ret (some p) := by
    rcases r8 with ((_ | p) | _ | _)
    · exact hp8.elim
    · exact ⟨p, rfl⟩
    · exact absurd hp8.1 (by omega)
    · exact hp8.elim
  obtain ⟨-, rfl, ld8⟩ := hp8
  rw [show 0 + 1 * j = j by omega] at ha8
  obtain ⟨k8, m9, R9, E9, -⟩ := g_backv (E7.loads ld8) rfl ha8 (x := 18) rfl rfl rfl
  have cp8 := cp7.loads ld8 (by have := E7.inv.next; have := C.rblt; omega) (E7.zlt hbN (by simp))
  have rdj : ∀ {mm mz' : Mem} {H' Z' L' : List Nat} {σ'}, Env cloneFn m0 (RS rb roff) (fun _ => False) H' Z' mz' mm L' σ' →
      mm.read (.ptr hb (j + 0) 0) i8 = some (.int (ctrlByte (st.map.control j))) := fun E' => by
    rw [C.rd E' C.hblt (Ne.symm C.rbhb), Nat.add_zero]
    have := C.sto.ctrl j (by omega)
    rwa [Nat.zero_add] at this
  obtain ⟨m10, s10, E10, -⟩ := g_assign (P := program) (o := orc) (k := k8) (f := cloneFn) (b := 6) (i := 7) (x := 15)
    (v := .int (ctrlByte (st.map.control j))) E9 rfl rfl rfl
    (rvalue_use (E9.at (r := 18) rfl (.head _) rfl (C.own E9 C.hblt C.sto.own) (rdj E9)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  obtain ⟨m11, s11, E11, -⟩ := g_dead (P := program) (o := orc) (k := k8) (b := 6) (i := 8) (x := 16) E10 rfl
    (by rw [E10.len]; decide)
  obtain ⟨m12, R12, E12, -⟩ := g_live_assign (P := program) (o := orc) (k := k8) (b := 6) (i := 9) (x := 19)
    (v := .int (ctrlByte (st.map.control j))) E11 rfl rfl rfl
    (fun m' E' => rvalue_cast_eq (E'.int (x := 15) rfl (.head _) rfl) (g_wrap32 (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  obtain ⟨m13, R13, E13, -⟩ := g_live_assign (P := program) (o := orc) (k := k8) (b := 6) (i := 11) (x := 20)
    (v := .int (if 0 ≤ ctrlByte (st.map.control j) then 1 else 0)) E12 rfl rfl rfl
    (fun m' E' => rvalue_binop' (int_const 0) (E'.int (x := 19) rfl (.head _) rfl) (g_le32 (by omega) (by omega)))
    (by split <;> rfl)
  have cp13 : CopyAt m13 rb roff hbN st.map st.memory (fullBelow st.map j) j j :=
    cp8.blk (E13.frz rb (by simp)) (E13.frz hbN (by simp))
  have R := R1.step s2 |>.step s3 |>.step s4 |>.trans R5 |>.trans R6 |>.step s7 |>.trans R9 |>.step s10 |>.step s11
    |>.trans R12 |>.trans R13
  by_cases hf : (st.map.control j).isFull = true
  · have pos : 0 ≤ ctrlByte (st.map.control j) := by
      rcases Int.lt_or_le (ctrlByte (st.map.control j)) 0 with h | h
      · have := (ctrlByte_neg (c := st.map.control j)).1 h; rw [hf] at this; cases this
      · exact h
    have s14 := g_br (P := program) (o := orc) (k := k8) (m := m13) (f := cloneFn) (b := 6) (i := 13) (l := 9) rfl
      (E13.int (x := 20) rfl (.head _) rfl) (by simp [pos])
    obtain ⟨m15, L15, mz15, k15, R15, E15, cp15⟩ := cl_full C E13 rfl rfl rfl rfl cp13 hj hf orc k8
    obtain ⟨m', L', mz', k', R', LA'⟩ := cl_tail C E15 rfl rfl rfl rfl cp15 hj orc k15
    exact ⟨m', L', mz', k', R.step s14 |>.trans R15 |>.trans R', LA'⟩
  · have neg : ctrlByte (st.map.control j) < 0 := ctrlByte_neg.2 (by simpa using hf)
    have s14 := g_br (P := program) (o := orc) (k := k8) (m := m13) (f := cloneFn) (b := 6) (i := 13) (l := 10) rfl
      (E13.int (x := 20) rfl (.head _) rfl) (by simp [show ¬ 0 ≤ ctrlByte (st.map.control j) by omega])
    have cpN : CopyAt m13 rb roff hbN st.map st.memory (fullBelow st.map (j + 1)) j (j + 1) :=
      ⟨cp13.f0, cp13.f8, cp13.f16, cp13.f24, by rw [fullBelow_succ, if_neg hf, Nat.add_zero]; exact cp13.f32, cp13.f40,
        cp13.own, cp13.heap, cp13.size, cp13.ctrl, fun i hi hfi k v he => by
          have : i ≠ j := fun e => by subst e; exact hf hfi
          exact cp13.ents i (by omega) hfi k v he⟩
    obtain ⟨m', L', mz', k', R', LA'⟩ := cl_tail C E13 rfl rfl rfl rfl cpN hj orc k8
    exact ⟨m', L', mz', k', R.step s14 |>.trans R', LA'⟩

/-- The loop, to its last slot. -/
private theorem cl_loop (C : CCtx m0 pb off g st rb roff hb) {hbN : Nat} (orc : Oracle) :
    ∀ d j (mz m : Mem) (L : List Nat) (k : Nat), st.map.mask - j = d →
      LoopAt m0 pb off st rb roff hbN j mz m L →
      ∃ m' L' mz' k', Reach program orc (St m k (F cloneFn L 5 0)) (St m' k' (F cloneFn L' 5 0)) ∧
        LoopAt m0 pb off st rb roff hbN st.map.mask mz' m' L'
  | 0, j, mz, m, L, k, hd, LA => by
    have : j = st.map.mask := by have := LA.jle; omega
    subst this
    exact ⟨m, L, mz, k, Reach.refl _, LA⟩
  | d + 1, j, mz, m, L, k, hd, LA => by
    obtain ⟨m1, L1, mz1, k1, R1, LA1⟩ := cl_iter C LA (by omega) orc k
    obtain ⟨m', L', mz', k', R', LA'⟩ := cl_loop C orc d (j + 1) mz1 m1 L1 k1 (by omega) LA1
    exact ⟨m', L', mz', k', R1.trans R', LA'⟩

end Loop

/-- A run keeps the globals. -/
private theorem gl_reach {P : Program} {o : Oracle} {s s' : State} (R : Reach P o s s') : s'.mem.globals = s.mem.globals := by
  obtain ⟨n, hn⟩ := R
  rw [← hn]
  exact bits_run_globals n s

section Loop

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {rb roff hb : Nat}

set_option maxHeartbeats 8000000 in
/-- The loop's end, block 8: `growth_left_` copied, and the return. -/
private theorem cl_exit (C : CCtx m0 pb off g st rb roff hb) {hbN : Nat} {mz m : Mem} {L : List Nat}
    (LA : LoopAt m0 pb off st rb roff hbN st.map.mask mz m L) (orc : Oracle) (k : Nat) :
    ∃ s', Reach program orc (St m k (F cloneFn L 5 0)) s' ∧ s'.Ends (.ret none) ∧
      (s'.mem.globals = m0.globals → ClonePost rb roff pb off g st m0 [] (.ret none) s'.mem) := by
  have E := LA.env
  have cp := LA.copy
  have Mlt := C.Mlt
  have h7 := C.h7
  have hN := E.hlt (z := hbN) (by simp)
  have rbN : rb ≠ hbN := by have := C.rblt; omega
  -- Block 5: the loop ends.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 14) (v := .int 0)
    E rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 12) rfl (.head _) rfl)
      (E'.atInt (r := 1) rfl (.head _) rfl (C.own E' C.pblt C.map.own)
        (by rw [C.rd E' C.pblt (Ne.symm C.rbpb)]; exact C.map.mask))
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_right (by omega)])) rfl
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 5) (i := 2) (l := 8) rfl (E1.int (x := 14) rfl (.head _) rfl) rfl
  have cp1 := cp.blk ((E1.frz rb (by simp)).trans (E.frz rb (by simp)).symm)
    ((E1.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm)
  -- Block 8: `copy.growth_left_ = growth_left_`.
  have glt : st.growth < 2 ^ 64 := u64_lt C.map.growth
  obtain ⟨m3, s3, E3, -, -, -, rd3, dis3, oth3, -⟩ := g_store_out (P := program) (o := orc) (k := k) (b := 8)
    (i := 0) (q := .ptr rb roff 0) (n := 48) (pb := rb) (po := roff) (off := 40) (ty := u64) E1 rfl rfl (.head _) rfl
    (C.own E1 C.rblt C.orb) C.rblt (by rw [C.size E1 C.rblt C.orb]; have := C.frb; simp [MemTy.width]; omega)
    (rvalue_use (E1.at (r := 1) (off := 40) rfl (.head _) rfl (C.own E1 C.pblt C.map.own)
      (by rw [C.rd E1 C.pblt (Ne.symm C.rbpb)]; exact C.map.growth)))
    (g_u64 glt) (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  refine ⟨_, R1.step s2 |>.step s3 |>.step (g_retn rfl), ⟨rfl, rfl⟩, fun gl => ?_⟩
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := E3.release1 8 (0 + 1)
  have relrb := E3.relLow C.rblt 8 (0 + 1)
  generalize m3.release (F cloneFn (L.set 14 m.next) 8 (0 + 1)) = mF at kF freshF deadF nextF bF relrb gl ⊢
  have w8 : (MemTy.ptr).width = 8 := rfl
  have w64 : (u64 : MemTy).width = 8 := rfl
  have rF : ∀ o ty, o + ty.width ≤ roff + 40 → mF.read (.ptr rb o 0) ty = m1.read (.ptr rb o 0) ty := fun o ty h => by
    rw [read_of_block_eq relrb, dis3 _ _ _ (Or.inl h)]
  have hNF : mF.blocks hbN = m1.blocks hbN := by rw [bF, oth3 hbN (Ne.symm rbN)]
  -- The model's copy.
  have same := TbcDs.MapM.same_clone st.map
  obtain ⟨cinv, cprobe, cuniq, cfull, cempty⟩ := TbcDs.MapM.clone_inv (start := start st.map.mask) (tag := tag)
    C.map.inv C.map.probe C.map.unique
  have cmask : st.map.clone.mask = st.map.mask := rfl
  have room : st.growth + 1 ≤ st.map.emptyCount := by
    rcases C.map.storage with ⟨h0, -⟩ | ⟨-, hr, -⟩
    · omega
    · exact hr
  have glbl := C.map.global
  have ggt : g < m0.next := own_lt glbl.2.1 C.fresh
  have hgN : hbN ≠ g := by omega
  have f8F : mF.read (.ptr rb (roff + 8) 0) .ptr = some (.ptr hbN 0 0) := by rw [rF _ _ (by rw [w8]; omega)]; exact cp1.f8
  have f24F : mF.read (.ptr rb (roff + 24) 0) u64 = some (.int st.map.mask) := by
    rw [rF _ _ (by rw [w64]; omega)]; exact cp1.f24
  refine ⟨⟨kF.owned rb C.rblt id C.orb, by rw [(kF.root rb _ C.rblt id C.orb.root).2.1]; exact C.frb, C.rbg,
      life_globalAt_keeps kF gl ggt id (fun r hr => by
        simp only [RS, List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Ne.symm C.rbg) glbl,
      by rw [rF _ _ (by rw [w8]; omega), ← Nat.add_zero roff]; exact cp1.f0, C.map.memoryPtr, f24F,
      by rw [rF _ _ (by rw [w64]; omega)]; have := cp1.f32
         rw [show fullBelow st.map st.map.mask = st.size by rw [C.map.count]; rfl] at this; exact this,
      by rw [read_of_block_eq relrb]; exact rd3, cinv, cprobe, cuniq,
      fun i hi b hb => C.map.bits i hi b (by rw [← same.control i hi]; exact hb),
      fun i hi k v he => C.map.keys i hi k v (by
        simp only [TbcDs.MapM.clone] at he; split at he
        · exact he
        · cases he),
      by show st.size = _; rw [cfull]; exact C.map.count, same.noSentinel C.map.noSentinel,
      Or.inr ⟨h7, by show st.growth + 1 ≤ _; rw [cempty]; exact room,
        C.small, hbN, rbN.symm, hgN, f8F, by rw [rF _ _ (by rw [w8]; omega)]; exact cp1.f16,
        ⟨Mem.Own.of_block_eq hNF cp1.own, by rw [hNF]; exact cp1.heap, by rw [hNF]; exact cp1.size, fun i hi => ?_,
          fun i hi k v he => ?_⟩⟩⟩,
    kF.single, fun b le al => ?_, fun hb' hs => ?_, freshF, nextF⟩
  · rw [read_of_block_eq hNF, Nat.zero_add, cp1.ctrl i hi, cloneCtl_done C.map.inv h7 hi, same.control i hi]
  · simp only [TbcDs.MapM.clone] at he
    split at he
    · rename_i hc
      rw [read_of_block_eq hNF, read_of_block_eq hNF]
      exact cp1.ents i hc.1 hc.2 k v he
    · cases he
  · by_cases e : b = hbN
    · subst e
      exact ⟨⟨st.map.mask, f24F, by omega⟩, f8F⟩
    · rw [deadF b le e] at al; cases al
  · have r8 := hs.2
    rw [f8F] at r8
    cases r8
    exact hN.1

end Loop

private theorem upd_none_ne {σ : Nat → Option Cells} {x y : Nat} {cs : Cells} (h : upd σ y none x = some cs) : x ≠ y := by
  intro e; subst e; simp [upd] at h

private theorem operand_exn (m : Mem) (fr : Frame) (e : Option String) (op : Operand) :
    m.operand { fr with exn := e } op = m.operand fr op := by
  cases op with
  | copy p => cases p <;> rfl
  | _ => rfl

/-- The new storage: a heap block of `9 * (mask + 1)` bytes reached only through its root. -/
private def HB (m : Mem) (hbN M : Nat) : Prop := m.Own hbN ∧ (m.blocks hbN).kind = .heap ∧ (m.blocks hbN).size = 9 * (M + 1)

private theorem HB.keeps {N : Nat} {m m' : Mem} {hbN M : Nat} {p : Value} {n : Nat} (h : HB m hbN M) (kp : Keeps N m m' p n)
    (lt : hbN < N) : HB m' hbN M :=
  ⟨kp.own hbN lt h.1, by rw [kp.kind hbN lt]; exact h.2.1, by rw [(kp.root hbN _ lt h.1.root).2.1]; exact h.2.2⟩

private theorem HB.blk {m m' : Mem} {hbN M : Nat} (h : HB m hbN M) (e : m'.blocks hbN = m.blocks hbN) : HB m' hbN M :=
  ⟨Mem.Own.of_block_eq e h.1, by rw [e]; exact h.2.1, by rw [e]; exact h.2.2⟩


/-- A run of `dead x` from statement `i` of block `b`, the locals `xs` in order, in a frame handling `ex`:
each local's block ends, every block below `m0.next` stays, and `σ` tracks the other locals as it did. -/
private theorem g_deads {P : Program} {o : Oracle} {k : Nat} {f : Func} {m0 mz : Mem} {rs : List (Value × Nat)}
    {own : Nat → Prop} {H Z L : List Nat} {σ : Nat → Option Cells} {b : Nat} {blk : Block} {ex : Option String}
    {rest : List Stmt} (hb : f.blocks[b]? = some blk) :
    ∀ (xs : List Nat) {m : Mem} {i : Nat}, Env f m0 rs own H Z mz m L σ → blk.stmts.drop i = xs.map .dead ++ rest →
      (∀ x ∈ xs, x < L.length) →
      ∃ m', Reach P o { mem := m, made := k, stack := [{ F f L b i with exn := ex }], status := .running }
          { mem := m', made := k, stack := [{ F f L b (i + xs.length) with exn := ex }], status := .running } ∧
        Env f m0 rs own H Z mz m' L (fun y => if y ∈ xs then none else σ y) ∧
        ∀ c, c < m0.next → m'.blocks c = m.blocks c
  | [], m, _, E, _, _ => ⟨m, Reach.refl _, E.weaken fun _ cs h => ⟨cs, by simpa using h, fun _ h => h⟩, fun _ _ => rfl⟩
  | x :: xs, m, i, E, hd, hx => by
    have hi : blk.stmts[i]? = some (.dead x) := by
      have := congrArg (·[0]?) hd
      simpa using this
    have hs : (F f L b i).stmt? = some (.dead x) := by simp [Frame.stmt?, hb, hi]
    obtain ⟨bx, hl⟩ := get_of_lt (hx x (.head _))
    obtain ⟨m1, s1, E1, -⟩ := g_dead (P := P) (o := o) (k := k) E hs (hx x (.head _))
    obtain rfl : m1 = m.endBlock bx := by
      have := s1.symm.trans (step_stmt (more := []) (m' := m.endBlock bx) (fr' := (F f L b i).next) hs (by simp)
        (by simp [Mem.exec, hl]))
      simp only [State.mk.injEq] at this; exact this.1
    obtain ⟨m', R, E', bl⟩ := g_deads (P := P) (o := o) (k := k) (ex := ex) hb xs (i := i + 1) E1
      (by rw [← List.drop_drop, hd]; rfl) fun y hy => hx y (.tail _ hy)
    refine ⟨m', (Reach.one (step_stmt (fr := { F f L b i with exn := ex }) (m' := m.endBlock bx)
      (fr' := { F f L b (i + 1) with exn := ex }) hs (by simp) (by simp [Mem.exec, hl, Frame.next]))).trans
      (by rw [show i + (x :: xs).length = i + 1 + xs.length by simp; omega]; exact R),
      E'.weaken fun y cs h => ⟨cs, ?_, fun _ h => h⟩,
      fun c lt => (bl c lt).trans (Mem.endBlock_other _ (by have := (E.below hl).1; omega))⟩
    simp only [upd, List.mem_cons] at h ⊢
    by_cases e1 : y = x <;> by_cases e2 : y ∈ xs <;> simp_all

set_option maxHeartbeats 4000000 in
/-- Block 2, the landing pad: the `dead`s of the locals after the copy, `~Map` of the copy, still the
empty map, then `resume`. -/
private theorem cl_cleanup {m0 m10 mz : Mem} {rb roff g : Nat} {q : Value} {L Z : List Nat} {σ : Nat → Option Cells}
    (E : Env cloneFn m0 (RS rb roff) (fun _ => False) [] Z mz m10 L σ) (h0 : σ 0 = some [(0, .ptr, .ptr rb roff 0)])
    (map10 : MapAt m10 rb roff g (emptyState q)) (rlt : rb < m0.next) (glt : g < m0.next) (e : String) (orc : Oracle)
    (kU : Nat) :
    ∃ s', Reach program orc
        { mem := m10, made := kU, stack := [{ F cloneFn L 2 0 with exn := some e }], status := .running } s' ∧
      s'.Ends (.unwind e) ∧ KeepsOut m0.next m0 s'.mem (RS rb roff) (fun _ => False) ∧ s'.mem.Fresh ∧
      s'.mem.DeadFrom m0.next ∧ m0.next ≤ s'.mem.next := by
  obtain ⟨m2, R2, E2, bl2⟩ := g_deads (P := program) (o := orc) (k := kU) (ex := some e)
    (rest := [.call none _MapFn.name [.copy (.var 0)]]) (b := 2) rfl ((List.range' 3 29).reverse) (i := 0) E rfl
    (fun x hx => by rw [E.len]; simp at hx; simp [cloneFn]; omega)
  have noSto : ∀ b, ¬ Storage m10 rb roff b := fun b ⟨⟨M, rM, pM⟩, _⟩ => by
    rw [map10.mask] at rM; cases rM; exact absurd pM (Nat.lt_irrefl 0)
  have map2 : MapAt m2 rb roff g (emptyState q) := map10.blk
    (fun c hc => bl2 c (by rcases hc with rfl | rfl | hc <;> first | exact rlt | exact glt | exact (noSto c hc).elim))
    (gl_reach R2)
  let fr2 : Frame := { F cloneFn L 2 29 with exn := some e }
  have ev : m2.operands fr2 [.copy (.var 0)] = .ok (m2, [.ptr rb roff 0]) :=
    g_ops1 ((operand_exn m2 (F cloneFn L 2 29) (some e) _).trans
      (E2.var (b := 2) (i := 29) (x := 0) (cs := [(0, .ptr, .ptr rb roff 0)]) (by simp [h0]) (.head _) rfl))
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (P := program) (o := orc)
    (s := { mem := m2, made := kU, stack := [fr2], status := .running }) (dest := none) (g := _MapFn.name)
    (dtor_correct rb roff g (emptyState q)) rfl rfl rfl ev (by decide +kernel) ⟨E2.inv.fresh, rfl, map2⟩
  rcases r1 with ((_ | _) | _ | _) <;> try exact hp1.elim
  obtain ⟨K1, -, fresh1, dead1, next1⟩ := hp1
  obtain ⟨k1, hk1⟩ := ha1.ret_ex
  have noSto2 : ∀ b, ¬ Storage m2 rb roff b := fun b ⟨⟨M, rM, pM⟩, _⟩ => by
    rw [map2.mask] at rM; cases rM; exact absurd pM (Nat.lt_irrefl 0)
  have I1 := E2.inv.call (K1.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) (fun b hs => (noSto2 b hs).elim))
    dead1 fresh1 next1
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr2.next) rfl
  have R1 : Reach program orc { mem := m2, made := kU, stack := [fr2], status := .running }
      { mem := m1, made := k1, stack := [fr2], status := .ret none } := ⟨n1, hk1⟩
  exact ⟨_, R2.trans (R1.step (step_resume (g := _MapFn.name) (args := [.copy (.var 0)]) rfl)
    |>.step (step_resume_term rfl rfl)), ⟨rfl, rfl⟩, kF, freshF, deadF, nextF⟩

set_option maxHeartbeats 16000000 in
private theorem clone_main (rb roff pb off g : Nat) (st : MapState) :
    TripleO program cloneFn (ClonePre rb roff pb off g st)
      (fun o m vs r m' => ClonePost rb roff pb off g st m vs r m' ∧ Granted o r) := by
  intro orc m vs k ⟨fresh, hvs, h, orb, frb, rbpb, rbg, rbst⟩
  subst hvs
  have plt : pb < m.next := own_lt h.own fresh
  have rlt : rb < m.next := own_lt orb fresh
  have glt : g < m.next := own_lt h.global.2.1 fresh
  have Mlt : st.map.mask < 2 ^ 60 := h.locMaskLt
  have acc : cloneFn.accepts [.ptr rb roff 0, .ptr pb off 0] = true := by simp [Func.accepts, cloneFn, MemTy.admits]
  let f := cloneFn
  have hlen : f.locals.length = 32 := rfl
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m (RS rb roff) (fun _ => False) [] [] (m.allocLocals f.locals [.ptr rb roff 0, .ptr pb off 0]).1 _ _ _ :=
    E00.widen (by simp) (by simp)
  have gl0 : (m.allocLocals f.locals [.ptr rb roff 0, .ptr pb off 0]).1.globals = m.globals := bits_globals_allocLocals _ _
  rw [enter_call k acc]
  have rdP : ∀ {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells},
      Env f m (RS rb roff) (fun _ => False) H Z mz mm L σ → ∀ (b o : Nat) (ty : MemTy), b < m.next → b ≠ rb →
        mm.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun E b o ty lt ne => E.inv.keeps.read b o 0 ty lt id (out_rs ne)
  have ownP : ∀ {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells},
      Env f m (RS rb roff) (fun _ => False) H Z mz mm L σ → ∀ b, b < m.next → m.Own b →
        mm.Own b ∧ (mm.blocks b).size = (m.blocks b).size :=
    fun E b lt o => ⟨E.inv.keeps.owned b lt id o, (E.inv.keeps.root b _ lt id o.root).2.1⟩
  -- Block 0: `Map copy{*memory_}`.
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  obtain ⟨m2, s2, E2, -⟩ := g_assign (P := program) (o := orc) (k := k) (f := f) (b := 0) (i := 1) (x := 2)
    (v := st.memory) E1 rfl rfl rfl
    (rvalue_use (E1.at (r := 1) (off := 0) rfl (.head _) rfl (ownP E1 pb plt h.own).1
      (by rw [rdP E1 pb _ _ plt (Ne.symm rbpb), Nat.add_zero]; exact h.memory))) h.memoryPtr
  have gl2 : m2.globals = m.globals := (gl_reach ((Reach.one s1).step s2)).trans gl0
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 2) (f := f) (dest := none) rfl
    (g_ops2 (E2.var (x := 0) rfl (.head _) rfl) (E2.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (ctor_correct rb roff g st.memory)
    ⟨E2.inv.fresh, rfl, (ownP E2 rb rlt orb).1, by rw [(ownP E2 rb rlt orb).2]; exact frb, rbg, h.memoryPtr,
      life_globalAt_keeps E2.inv.keeps gl2 glt id (fun r hr => by
        simp only [RS, List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Ne.symm rbg) h.global⟩
  rcases r3 with ((_ | _) | _ | _) <;> try exact hp3.elim
  obtain ⟨map3, W3⟩ := hp3
  obtain ⟨k3, R3⟩ := g_back rfl ha3
  have E3 := E2.keeps W3.keeps W3.fresh W3.dead W3.next (Or.inr ⟨48, .head _, Nat.le_refl _⟩)
    (fun pb' po pt e x cs hx hl => by cases e; have := (E2.below hl).1; omega)
  have E3' := E3.track' (z := rb) (fun hm => by have := E3.inv.above rb (List.mem_append_right _ hm); omega)
    (by have := E3.inv.next; omega)
  have gl3 : m3.globals = m.globals := (gl_reach ((Reach.one s1).step s2 |>.trans R3)).trans gl0
  -- Block 1: `mask_ == 0`.
  obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 1) (i := 0) (x := 3)
    (v := .int ((0 : Nat) : Int)) E3' rfl rfl rfl (fun m' E' => rvalue_cast_eq (int_const 0) rfl) rfl
  obtain ⟨m5, R5, E5, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 1) (i := 2) (x := 4)
    (v := .int (if st.map.mask = 0 then 1 else 0)) E4 rfl rfl rfl
    (fun m' E' => rvalue_binop' (E'.atInt (r := 1) (off := 24) rfl (.head _) rfl (ownP E' pb plt h.own).1
      (by rw [rdP E' pb _ _ plt (Ne.symm rbpb)]; exact h.mask))
      (E'.int (x := 3) rfl (.head _) rfl) (VecInt.eq_eval (by omega) (by decide))) (by split <;> rfl)
  -- The `Map`'s fields and the global, through the frame, as the constructor left them.
  have rdG : ∀ {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells},
      Env f m (RS rb roff) (fun _ => False) H Z mz mm L σ → ∀ o ty, mm.read (.ptr g o 0) ty = m3.read (.ptr g o 0) ty :=
    fun E o ty => by rw [rdP E g o ty glt (Ne.symm rbg), rdP E3 g o ty glt (Ne.symm rbg)]
  have ownG : ∀ {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells},
      Env f m (RS rb roff) (fun _ => False) H Z mz mm L σ → mm.Own g ∧ (mm.blocks g).size = (m3.blocks g).size :=
    fun E => ⟨(ownP E g glt h.global.2.1).1, by rw [(ownP E g glt h.global.2.1).2, (ownP E3 g glt h.global.2.1).2]⟩
  have ownR : ∀ {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells},
      Env f m (RS rb roff) (fun _ => False) H Z mz mm L σ → mm.Own rb ∧ (mm.blocks rb).size = (m3.blocks rb).size :=
    fun E => ⟨(ownP E rb rlt orb).1, by rw [(ownP E rb rlt orb).2, (ownP E3 rb rlt orb).2]⟩
  by_cases hM : st.map.mask = 0
  · -- The empty map: block 3, `return copy`.
    have s6 := g_br (P := program) (o := orc) (k := k3) (m := m5) (f := f) (b := 1) (i := 4) (l := 3) rfl
      (E5.int (x := 4) rfl (.head _) rfl) (by simp [hM])
    have R := (Reach.one s1).step s2 |>.trans R3 |>.step (g_goto rfl) |>.trans R4 |>.trans R5 |>.step s6
      |>.step (g_retn rfl)
    refine R.done (post := fun r m' => ClonePost rb roff pb off g st m [.ptr rb roff 0, .ptr pb off 0] r m' ∧ Granted orc r)
      (r := .ret none) ⟨rfl, rfl⟩ ?_
    refine ⟨?_, fun _ e hc => by cases hc⟩
    obtain ⟨kF, freshF, deadF, nextF⟩ := E5.release (b := 3) (i := 0)
    have glF := (gl_reach R).trans gl0
    have relrb := E5.relLow rlt 3 0
    have relg := E5.relLow glt 3 0
    generalize m5.release (F f _ 3 0) = mF at kF freshF deadF nextF relrb relg glF ⊢
    have mapF : MapAt mF rb roff g (emptyState st.memory) :=
      keep0 map3 rfl (fun o ty => by rw [read_of_block_eq relrb, read_of_block_eq (E5.frz rb (by simp))])
        (fun o ty => by rw [read_of_block_eq relg]; exact rdG E5 o ty)
        (Mem.Own.of_block_eq relrb (ownR E5).1) (by rw [relrb]; exact (ownR E5).2)
        (Mem.Own.of_block_eq relg (ownG E5).1) (by rw [relg]; exact (ownG E5).2) (glF.trans gl3.symm)
    refine ⟨by rw [clone_empty h hM]; exact mapF, kF.single, fun b le al => (by rw [deadF b le] at al; cases al),
      fun hb' ⟨⟨M', rM, pM⟩, _⟩ => ?_, freshF, nextF⟩
    rw [mapF.mask] at rM
    cases rM
    exact absurd pM (Nat.lt_irrefl 0)
  · -- Block 4: storage of as many slots.
    have s6 := g_br (P := program) (o := orc) (k := k3) (m := m5) (f := f) (b := 1) (i := 4) (l := 4) rfl
      (E5.int (x := 4) rfl (.head _) rfl) (by simp [hM])
    obtain ⟨h7, hroom, small, hb, hbpb, hbg, r8, r16, sto⟩ : 7 ≤ st.map.mask ∧ st.growth + 1 ≤ st.map.emptyCount ∧
        9 * (st.map.mask + 1) ≤ ptrdiffMax ∧ ∃ hb, hb ≠ pb ∧ hb ≠ g ∧ m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧
          m.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0) ∧ StorageAt m hb st.map := by
      rcases h.storage with ⟨h0, -⟩ | h'
      · exact absurd h0 hM
      · exact h'
    have rbhb : rb ≠ hb := rbst hb ⟨⟨st.map.mask, h.mask, by omega⟩, r8⟩
    obtain ⟨jc, hjc, hle⟩ := mask_pow h.inv h7 small
    have cap : CapOk st.map.mask := ⟨⟨jc, hjc⟩, by omega⟩
    have C : CCtx m pb off g st rb roff hb := ⟨h, fresh, h7, r8, r16, sto, small, hbpb, rbpb, rbhb, rbg, orb, frb⟩
    obtain ⟨m7, s7, E7, -⟩ := g_live (P := program) (o := orc) (k := k3) (b := 4) (i := 0) (x := 5) E5 rfl rfl
    obtain ⟨m8, R8, E8, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 4) (i := 1) (x := 6)
      (v := .ptr m5.next 0 0) E7 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨m9, R9, E9, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 4) (i := 3) (x := 7)
      (v := st.memory) E8 rfl rfl rfl
      (fun m' E' => rvalue_use (E'.at (r := 1) (off := 0) rfl (.head _) rfl (ownP E' pb plt h.own).1
        (by rw [rdP E' pb _ _ plt (Ne.symm rbpb), Nat.add_zero]; exact h.memory))) h.memoryPtr
    obtain ⟨o5, z5⟩ := E9.ownsz (x := 5) (bx := m5.next) rfl (by simp [hlen]) rfl
    have b5 := E9.below (x := 5) (bx := m5.next) (by simp [hlen])
    obtain ⟨n10, r10, m10, ⟨hp10, granted⟩, ha10⟩ := g_call_oracle (P := program) (o := orc) (k := k3) (b := 4) (i := 5)
      (f := f) (dest := none) rfl
      (g_ops3 (E9.var (x := 6) rfl (.head _) rfl) (E9.var (x := 7) rfl (.head _) rfl)
        (E9.at (r := 1) (off := 24) rfl (.head _) rfl (ownP E9 pb plt h.own).1
          (by rw [rdP E9 pb _ _ plt (Ne.symm rbpb)]; exact h.mask)))
      (by decide +kernel) (allocateBlock_grow m5.next 0 st.memory st.map.mask)
      ⟨E9.inv.fresh, rfl, o5, by rw [z5]; decide, h.memoryPtr, cap⟩
    have R9' := (Reach.one s1).step s2 |>.trans R3 |>.step (g_goto rfl) |>.trans R4 |>.trans R5 |>.step s6
      |>.step s7 |>.trans R8 |>.trans R9
    match r10, hp10, ha10, granted with
    | .ret (some _), hp10, _, _ => exact hp10.elim
    | .trap, hp10, _, _ => exact hp10.elim
    | .unwind e, hp10, ha10, granted =>
      -- `malloc` gave null: the landing pad, block 2, destroys the copy and resumes.
      obtain ⟨he, ld10⟩ := hp10
      have hU := ha10.unwind_eq
      rw [unwindInto_pad (l := 2) rfl] at hU
      generalize (program.run orc n10 (St m9 k3 (F f _ 4 5))).made = kU at hU
      have E10 := E9.loads ld10
      have R10 := R9'.trans (⟨n10, hU⟩ : Reach program orc _ _)
      have gl10 : m10.globals = m3.globals := ((gl_reach R10).trans gl0).trans gl3.symm
      have rlt9 : rb < m9.next := by have := E9.inv.next; omega
      have map10 : MapAt m10 rb roff g (emptyState st.memory) :=
        keep0 map3 rfl (fun o ty => by rw [ld10.read rb o 0 ty rlt9, read_of_block_eq (E9.frz rb (by simp))])
          (fun o ty => rdG E10 o ty) (ownR E10).1 (ownR E10).2 (ownG E10).1 (ownG E10).2 gl10
      obtain ⟨s', R', hend, kF, freshF, deadF, nextF⟩ := cl_cleanup E10 rfl map10 rlt glt e orc kU
      refine (R10.trans R').done (post := fun r m' => ClonePost rb roff pb off g st m [.ptr rb roff 0, .ptr pb off 0] r m' ∧
        Granted orc r) (r := .unwind e) hend ⟨⟨he, Nat.pos_of_ne_zero hM, kF.single, freshF, deadF, nextF⟩, granted small⟩
    | .ret none, hp10, ha10, granted =>
      obtain ⟨hbN, le10, lt10, own10, heap10, sz10, small10, rp10, re10, kp10, fresh10, only10, next10⟩ := hp10
      obtain ⟨k10, R10⟩ := g_back rfl ha10
      have rlt9 : rb < m9.next := by have := E9.inv.next; omega
      have hbNge : m.next ≤ hbN := by have := E9.inv.next; omega
      have rbN : rb ≠ hbN := by omega
      have E10a := (E9.drop 5).allocK kp10 fresh10 next10 le10 lt10 only10 (fun _ _ _ e => by cases e; exact b5.1)
        (fun pb' po pt e x cs hx hl => by
          cases e
          exact nd_ne E9.nodup hl (show _ = some m5.next by simp [hlen]) (upd_none_ne hx) rfl)
      have E10b := E10a.set (x := 5) (bx := m5.next) (by simp [hlen]) rfl (kp10.own _ b5.2 o5)
        (by rw [(kp10.root _ _ b5.2 o5.root).2.1, z5]) [(0, .ptr, .ptr hbN 0 0), (8, .ptr, .ptr hbN (st.map.mask + 9) 0)]
        (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp10; exact re10)
      have E10 := E10b.track' (z := hbN) (E10b.apart hbN (by simp)) lt10
      have HB10 : HB m10 hbN st.map.mask := ⟨own10, heap10, sz10⟩
      have r10 : ∀ o ty, m10.read (.ptr rb o 0) ty = m3.read (.ptr rb o 0) ty := fun o ty => by
        rw [kp10.read rb o 0 ty rlt9 (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
          read_of_block_eq (E9.frz rb (by simp))]
      have fitR : ∀ j, j + 8 ≤ 48 → ∀ {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells},
          Env f m (RS rb roff) (fun _ => False) H Z mz mm L σ → roff + j + 8 ≤ (mm.blocks rb).size :=
        fun j hj _ _ _ _ _ _ E => by rw [(ownP E rb rlt orb).2]; omega
      -- `copy.control_ = tbc::raw(control)`.
      obtain ⟨m11, s11, E11, -⟩ := g_live (P := program) (o := orc) (k := k10) (b := 4) (i := 6) (x := 8) E10 rfl rfl
      obtain ⟨o5a, r5a⟩ := E11.cell (x := 5) rfl (bx := m5.next) (by simp [hlen]) (.head _)
      obtain ⟨n12, r12, m12, hp12, ha12⟩ := g_call (P := program) (o := orc) (k := k10) (b := 4) (i := 7) (f := f)
        (dest := some (.var 8)) rfl (g_ops1 (E11.at (r := 6) (off := 0) rfl (.head _) rfl o5a r5a))
        (by decide +kernel) (rawByte_correct (.ptr hbN 0 0)) ⟨E11.inv.fresh, rfl, rfl⟩
      obtain ⟨rfl, ld12⟩ := idPost_val hp12
      obtain ⟨k12, m13, R13, E13, -⟩ := g_backv (E11.loads ld12) rfl ha12 (x := 8) rfl rfl rfl
      have lt11 : rb < m11.next ∧ hbN < m11.next := ⟨by have := E11.inv.next; omega, E11.zlt hbN (by simp)⟩
      have r13 : ∀ o ty, m13.read (.ptr rb o 0) ty = m3.read (.ptr rb o 0) ty := fun o ty => by
        rw [read_of_block_eq (E13.frz rb (by simp)), ld12.read rb o 0 ty lt11.1, read_of_block_eq (E11.frz rb (by simp)), r10]
      have HB13 : HB m13 hbN st.map.mask :=
        ((HB10.blk (E11.frz hbN (by simp))).keeps (ld12.keeps .null 0) lt11.2).blk (E13.frz hbN (by simp))
      obtain ⟨m14, s14, E14, -, -, -, rd14, dis14, oth14, -⟩ := g_store_out (P := program) (o := orc) (k := k12) (b := 4)
        (i := 8) (q := .ptr rb roff 0) (n := 48) (pb := rb) (po := roff) (off := 8) (ty := .ptr) E13 rfl rfl (.head _) rfl
        (ownR E13).1 rlt (fitR 8 (by omega) E13) (rvalue_use (E13.var (x := 8) rfl (.head _) rfl)) rfl (.head _)
        (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
      have HB14 := HB13.blk (oth14 hbN (Ne.symm rbN))
      -- `copy.entries_ = tbc::raw(entries)`.
      obtain ⟨m15, s15, E15, -⟩ := g_live (P := program) (o := orc) (k := k12) (b := 4) (i := 9) (x := 9) E14 rfl rfl
      obtain ⟨o5b, r5b⟩ := E15.cell (x := 5) rfl (bx := m5.next) (by simp [hlen]) (.tail _ (.head _))
      obtain ⟨n16, r16, m16, hp16, ha16⟩ := g_call (P := program) (o := orc) (k := k12) (b := 4) (i := 10) (f := f)
        (dest := some (.var 9)) rfl (g_ops1 (E15.at (r := 6) (off := 8) rfl (.head _) rfl o5b r5b))
        (by decide +kernel) (rawEntry_correct (.ptr hbN (st.map.mask + 9) 0)) ⟨E15.inv.fresh, rfl, rfl⟩
      obtain ⟨rfl, ld16⟩ := idPost_val hp16
      obtain ⟨k16, m17, R17, E17, -⟩ := g_backv (E15.loads ld16) rfl ha16 (x := 9) rfl rfl rfl
      have lt15 : rb < m15.next ∧ hbN < m15.next := ⟨by have := E15.inv.next; omega, E15.zlt hbN (by simp)⟩
      have r17 : ∀ o ty, m17.read (.ptr rb o 0) ty = m14.read (.ptr rb o 0) ty := fun o ty => by
        rw [read_of_block_eq (E17.frz rb (by simp)), ld16.read rb o 0 ty lt15.1, read_of_block_eq (E15.frz rb (by simp))]
      have HB17 : HB m17 hbN st.map.mask :=
        ((HB14.blk (E15.frz hbN (by simp))).keeps (ld16.keeps .null 0) lt15.2).blk (E17.frz hbN (by simp))
      obtain ⟨m18, s18, E18, -, -, -, rd18, dis18, oth18, -⟩ := g_store_out (P := program) (o := orc) (k := k16) (b := 4)
        (i := 11) (q := .ptr rb roff 0) (n := 48) (pb := rb) (po := roff) (off := 16) (ty := .ptr) E17 rfl rfl (.head _) rfl
        (ownR E17).1 rlt (fitR 16 (by omega) E17) (rvalue_use (E17.var (x := 9) rfl (.head _) rfl)) rfl (.head _)
        (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
      -- `copy.mask_ = mask_`.
      obtain ⟨m19, s19, E19, -, -, -, rd19, dis19, oth19, -⟩ := g_store_out (P := program) (o := orc) (k := k16) (b := 4)
        (i := 12) (q := .ptr rb roff 0) (n := 48) (pb := rb) (po := roff) (off := 24) (ty := u64) E18 rfl rfl (.head _) rfl
        (ownR E18).1 rlt (fitR 24 (by omega) E18)
        (rvalue_use (E18.at (r := 1) (off := 24) rfl (.head _) rfl (ownP E18 pb plt h.own).1
          (by rw [rdP E18 pb _ _ plt (Ne.symm rbpb)]; exact h.mask))) (g_u64 (by omega)) (.head _)
        (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
      have HB19 := (HB17.blk (oth18 hbN (Ne.symm rbN))).blk (oth19 hbN (Ne.symm rbN))
      have w8 : (MemTy.ptr).width = 8 := rfl
      have w64 : (u64 : MemTy).width = 8 := rfl
      -- The copy's fields after the three stores.
      have F0 : m19.read (.ptr rb roff 0) .ptr = some st.memory := by
        rw [dis19 _ _ _ (by rw [w8]; omega), dis18 _ _ _ (by rw [w8]; omega), r17, dis14 _ _ _ (by rw [w8]; omega), r13]
        exact map3.memory
      have F8 : m19.read (.ptr rb (roff + 8) 0) .ptr = some (.ptr hbN 0 0) := by
        rw [dis19 _ _ _ (by rw [w8]; omega), dis18 _ _ _ (by rw [w8]; omega), r17]; exact rd14
      have F16 : m19.read (.ptr rb (roff + 16) 0) .ptr = some (.ptr hbN (st.map.mask + 9) 0) := by
        rw [dis19 _ _ _ (by rw [w8]; omega)]; exact rd18
      have F24 : m19.read (.ptr rb (roff + 24) 0) u64 = some (.int st.map.mask) := rd19
      have F32 : m19.read (.ptr rb (roff + 32) 0) u64 = some (.int 0) := by
        rw [dis19 _ _ _ (by rw [w64]; omega), dis18 _ _ _ (by rw [w64]; omega), r17, dis14 _ _ _ (by rw [w64]; omega), r13]
        exact map3.size
      have F40 : m19.read (.ptr rb (roff + 40) 0) u64 = some (.int 0) := by
        rw [dis19 _ _ _ (by rw [w64]; omega), dis18 _ _ _ (by rw [w64]; omega), r17, dis14 _ _ _ (by rw [w64]; omega), r13]
        exact map3.growth
      -- `resetControl(copy.controlMut())`.
      obtain ⟨m20, s20, E20, -⟩ := g_live (P := program) (o := orc) (k := k16) (b := 4) (i := 13) (x := 10) E19 rfl rfl
      obtain ⟨m21, R21, E21, -⟩ := g_live_assign (P := program) (o := orc) (k := k16) (b := 4) (i := 14) (x := 11)
        (v := .ptr m19.next 0 0) E20 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
      obtain ⟨o10, z10⟩ := E21.ownsz (x := 10) (bx := m19.next) rfl (by simp [hlen]) rfl
      have b10 := E21.below (x := 10) (bx := m19.next) (by simp [hlen])
      have r21 : ∀ o ty, m21.read (.ptr rb o 0) ty = m19.read (.ptr rb o 0) ty := fun o ty =>
        read_of_block_eq (E21.frz rb (by simp)) o 0 ty
      have HB21 := HB19.blk (E21.frz hbN (by simp))
      obtain ⟨n22, r22, m22, hp22, ha22⟩ := g_call (P := program) (o := orc) (k := k16) (b := 4) (i := 16) (f := f)
        (dest := none) rfl (g_ops2 (E21.var (x := 11) rfl (.head _) rfl) (E21.var (x := 0) rfl (.head _) rfl))
        (by decide +kernel) (controlMut_correct (.ptr m19.next 0 0) rb roff (.ptr hbN 0 0) st.map.mask)
        ⟨E21.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o10.root 0,
          fun _ _ _ e => by cases e; rw [z10]; simp [LocalTy.size], (ownR E21).1,
          by rw [(ownP E21 rb rlt orb).2]; exact frb, by rw [r21]; exact F8, by rw [r21]; exact F24,
          by show st.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hbN, 0, rfl, HB21.1.1⟩, fun _ _ _ e => by cases e; omega⟩
      rcases r22 with ((_ | _) | _ | _) <;> try exact hp22.elim
      obtain ⟨rp22, rn22, W22⟩ := hp22
      obtain ⟨k22, R22⟩ := g_back rfl ha22
      have E22 := E21.wrote (x := 10) (by simp [hlen]) rfl rfl W22
        [(0, .ptr, .ptr hbN 0 0), (8, u64, .int (st.map.mask + 8 : Nat))]
        (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp22; exact rn22)
      have lt21 : rb < m21.next ∧ hbN < m21.next := ⟨by have := E21.inv.next; omega, E21.zlt hbN (by simp)⟩
      have r22 : ∀ o ty, m22.read (.ptr rb o 0) ty = m21.read (.ptr rb o 0) ty := fun o ty =>
        W22.keeps.read rb o 0 ty lt21.1 fun _ _ _ e => by cases e; exact Or.inl (by omega)
      have HB22 := HB21.keeps W22.keeps lt21.2
      obtain ⟨o10', r10a⟩ := E22.cell (x := 10) rfl (bx := m19.next) (by simp [hlen]) (.head _)
      have r10b := (E22.cell (x := 10) rfl (bx := m19.next) (by simp [hlen]) (.tail _ (.head _))).2
      obtain ⟨n23, r23, m23, hp23, ha23⟩ := g_call (P := program) (o := orc) (k := k22) (b := 4) (i := 17) (f := f)
        (dest := none) rfl (g_ops2 (E22.at (r := 11) (off := 0) rfl (.head _) rfl o10' r10a)
          (E22.at (r := 11) (off := 8) rfl (.head _) rfl o10' r10b))
        (by decide +kernel) (resetControl_grow hbN st.map.mask)
        ⟨E22.inv.fresh, rfl, HB22.1, by rw [HB22.2.2]; omega, by omega⟩
      rcases r23 with ((_ | _) | _ | _) <;> try exact hp23.elim
      obtain ⟨rd23, kp23, own23, fr23, dd23, nx23⟩ := hp23
      obtain ⟨k23, R23⟩ := g_back rfl ha23
      have E23 := E22.keeps kp23 fr23 dd23 nx23 (Or.inl fun _ _ _ e => by cases e; exact hbNge)
        (fun pb' po pt e x cs hx hl => by cases e; exact E22.zne (z := hbN) (by simp) hl rfl)
      have lt22 : rb < m22.next ∧ hbN < m22.next := ⟨by have := E22.inv.next; omega, E22.zlt hbN (by simp)⟩
      have r23 : ∀ o ty, m23.read (.ptr rb o 0) ty = m22.read (.ptr rb o 0) ty := fun o ty =>
        kp23.read rb o 0 ty lt22.1 fun _ _ _ e => by cases e; exact Or.inl rbN
      have HB23 := HB22.keeps kp23 lt22.2
      obtain ⟨m24, s24, E24, -⟩ := g_dead (P := program) (o := orc) (k := k23) (b := 4) (i := 18) (x := 10) E23 rfl
        (by rw [E23.len]; decide)
      obtain ⟨m25, s25, E25, -⟩ := g_live (P := program) (o := orc) (k := k23) (b := 4) (i := 19) (x := 12) E24 rfl rfl
      obtain ⟨m26, R26, E26, -⟩ := g_live_assign (P := program) (o := orc) (k := k23) (b := 4) (i := 20) (x := 13)
        (v := .int ((0 : Nat) : Int)) E25 rfl rfl rfl (fun m' E' => rvalue_cast_eq (int_const 0) rfl) rfl
      obtain ⟨m27, s27, E27, -⟩ := g_assign (P := program) (o := orc) (k := k23) (f := f) (b := 4) (i := 22) (x := 12)
        (v := .int ((0 : Nat) : Int)) E26 rfl rfl rfl (rvalue_use (E26.var (x := 13) rfl (.head _) rfl)) rfl
      -- The loop's head, slot 0.
      have r27 : ∀ o ty, m27.read (.ptr rb o 0) ty = m19.read (.ptr rb o 0) ty := fun o ty => by
        rw [read_of_block_eq (E27.frz rb (by simp)), r23, r22, r21]
      have e27 : m27.blocks hbN = m23.blocks hbN := E27.frz hbN (by simp)
      have HB27 := HB23.blk e27
      have cp27 : CopyAt m27 rb roff hbN st.map st.memory (fullBelow st.map 0) 0 0 :=
        ⟨by rw [r27]; exact F0, by rw [r27]; exact F8, by rw [r27]; exact F16, by rw [r27]; exact F24,
          by rw [r27]; exact F32, by rw [r27]; exact F40, HB27.1, HB27.2.1, HB27.2.2,
          fun i hi => by rw [read_of_block_eq e27, rd23 i hi, cloneCtl_zero], fun i hi => absurd hi (Nat.not_lt_zero _)⟩
      have LA0 : LoopAt m pb off st rb roff hbN 0 m23 m27 _ := ⟨E27.weaken fun x cs hx => ?_, cp27, Nat.zero_le _⟩
      · obtain ⟨mL, LL, mzL, kL, RL, LAL⟩ := cl_loop C orc st.map.mask 0 m23 m27 _ k23 (by omega) LA0
        obtain ⟨sF, RF, hend, postF⟩ := cl_exit C LAL orc kL
        have R := R9' |>.trans R10 |>.step s11 |>.trans R13 |>.step s14 |>.step s15 |>.trans R17 |>.step s18 |>.step s19
          |>.step s20 |>.trans R21 |>.trans R22 |>.trans R23 |>.step s24 |>.step s25 |>.trans R26 |>.step s27
          |>.step (g_goto rfl) |>.trans RL |>.trans RF
        refine R.done (post := fun r m' => ClonePost rb roff pb off g st m [.ptr rb roff 0, .ptr pb off 0] r m' ∧
          Granted orc r) (r := .ret none) hend ⟨postF ((gl_reach R).trans gl0), fun _ e hc => by cases hc⟩
      · simp only [σL] at hx
        refine ⟨cs, ?_, fun _ h => h⟩
        split at hx
        · rename_i e; subst e; cases hx; rfl
        split at hx
        · rename_i e; subst e; cases hx; rfl
        split at hx
        · rename_i e; subst e; cases hx; rfl
        · cases hx

/-! ## `clone`'s triples -/

/-- `clone`'s triple, and under an oracle that `Grants` it does not throw: the copy's block is within
`PTRDIFF_MAX`, as the table's is. -/
theorem clone_oracle (rb roff pb off g : Nat) (st : MapState) :
    TripleO program cloneFn (ClonePre rb roff pb off g st)
      (fun o m vs r m' => ClonePost rb roff pb off g st m vs r m' ∧ Granted o r) :=
  clone_main rb roff pb off g st

theorem clone_correct (rb roff pb off g : Nat) (st : MapState) :
    Triple program cloneFn (ClonePre rb roff pb off g st) (ClonePost rb roff pb off g st) :=
  (clone_oracle rb roff pb off g st).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `clone` returns: its exception needs `malloc`'s null. -/
theorem clone_grants (rb roff pb off g : Nat) (st : MapState) {o : Oracle} (hg : Grants o) {m : Mem}
    {vs : List Value} (kk : Nat) (h : ClonePre rb roff pb off g st m vs) :
    ∃ n w, (program.run o n (cloneFn.call m vs kk)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := clone_oracle rb roff pb off g st o m vs kk h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hg x)

/-- `clone` never reaches undefined behavior, at any fuel, whatever `malloc` does. -/
theorem clone_not_ub {rb roff pb off g : Nat} {st : MapState} {m : Mem} {vs : List Value}
    (h : ClonePre rb roff pb off g st m vs) (orc : Oracle) (n : Nat) :
    ∀ j, (program.run orc j (cloneFn.call m vs n)).status ≠ .ub :=
  (clone_correct rb roff pb off g st).no_ub orc n h

end TbcHeap.Lowered.MapClone
