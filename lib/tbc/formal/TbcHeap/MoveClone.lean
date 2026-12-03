import TbcHeap.Flow
import TbcHeap.VecPush
import TbcHeap.StringInt

/-!
# `Box()`, `String(String&&)`, `Vec::remove` and `Vec::clone`, as lowered

The triples, against `TbcDs`, of four members `tbc-lint --emit-heap` lowers, as
`TbcHeap/Lowered/DsInt.lean` holds them:

- `boxNew_correct`: `Box<int>::Box()`, the defaulted constructor (`BoxFn`), stores null in `value_` and
  `memory_`: an empty `Box` (`BoxAt` of a `BoxM` holding none), only its 16 bytes written.
- `strMove_correct`: `String(String&&)` (`StringFn_3`) copies `memory_`, `memcpy`s the 24 bytes of the
  representation, then `other.setInlineSize(0)`: `this` is modeled by the other's model and holds its
  text, inline bytes or the same heap block, now owned through `this`; the other is the empty inline
  `String`, its allocator kept; only the two objects' 32 bytes are written.
- `remove_correct`: `Vec<int>::remove(index)` (`removeFn`), against `TbcDs.Vec.remove`: it traps exactly
  where the model does, past the size; else it returns the removed value, the `Vec` holds the list without
  it in the same storage block, the later values moved down by `memmove`; nothing is allocated, and only the
  `Vec`'s `size_` and its storage are written.
- `Vec<int>::clone()` is `VecClone.lean`'s.

The callees' triples are those of the files that prove them (`setInlineSize`, `tbc::raw`,
`std::destroy_at`). Two kits the proofs share: `memcpy_apart`, a `memcpy` between ranges apart, in one block
or two, runs as `memmove`, and `move_keeps` states `memmove_ok`'s frame as `Keeps`; `Lds` is a run of loads,
what evaluating operands that read through a block reached by its root among other tags (a `Vec`'s, as
`VecAt` has it) does to the memory, and `live_ld` the step `live x; x = rv` of such an `rv`.
-/

namespace TbcHeap.Lowered.MoveClone

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Fits ptr_width BoxAt HeapInt Mem.Root.canWrite)
open TbcHeap.Lowered.OptionInt (Disjoint i32_width)
open TbcHeap.Flow

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

/-! ## `Box<int>::Box()` -/

/-- What the defaulted constructor needs: a fresh memory, and `this`, the root of a live block of the
caller with the object's 16 bytes in it, as `BoxAt` wants it. -/
def BoxNewPre (p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ ∃ pb off n, p = .ptr pb off 0 ∧ m.Root pb n ∧ off + 16 ≤ n

/-- The empty `Box`: no value. -/
def emptyBox : TbcDs.BoxM Int := { value := none }

/-- It leaves an empty `Box`, `value_` and `memory_` null, and writes nothing but its 16 bytes. -/
def BoxNewPost (p : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => BoxAt m' p emptyBox none ∧ m'.read (p.shift 8) .ptr = some .null ∧ Writes m m' p 16
  | _, _ => False

theorem boxNew_correct (P : Program) (p : Value) : Triple P BoxFn (BoxNewPre p) (BoxNewPost p) := by
  intro orc m vs k ⟨fresh, hvs, b, off, n, hp, root, fits16⟩
  subst hvs hp
  have hlt : b < m.next := fresh.lt_of_canRead (root.canRead off)
  have acc : BoxFn.accepts [.ptr b off 0] = true := by simp [Func.accepts, BoxFn, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals BoxFn.locals [.ptr b off 0]).1
  let fr : Frame := { func := BoxFn, locals := List.range' N 1 }
  have hcall : BoxFn.call m [.ptr b off 0] k = { mem := mE, made := k, stack := [fr], status := .running } :=
    call_of_accepts k acc
  have nextE : mE.next = N + 1 := allocLocals_next _ _ _
  have lowE : ∀ b, (b < N ∨ N + 1 ≤ b) → mE.blocks b = m.blocks b := fun b h => allocLocals_other _ _ _ b h
  have e0 := allocLocals_at m BoxFn.locals [.ptr b off 0] 0 _ rfl
  simp only [Nat.add_zero] at e0
  obtain ⟨own0, -, rd0⟩ := param_block mE .ptr _ N e0
  have at0 : fr.At 0 N .ptr := ⟨by simp [fr, List.range'], rfl⟩
  have freshE : mE.Fresh := fresh.allocLocals _ _
  have bE : mE.blocks b = m.blocks b := lowE b (Or.inl hlt)
  have rootE : mE.Root b n := Mem.Root.of_block_eq bE root
  have wE : mE.CanWrite (.ptr b off 0) := Mem.Root.canWrite rootE off
  have off0 : mE.offset (.ptr b off 0) ((0 : Nat) : Int) 1 = .ok (.ptr b off 0) := by
    simpa using offset_in (m := mE) (t := 0) 0 wE.alive (by rw [rootE.2.1]; omega)
  obtain ⟨m1, hs1, w1, rv1, sz1, n1, o1⟩ := store_canWrite wE (ty := .ptr) (v := .null)
    (by rw [ptr_width, rootE.2.1]; omega) rfl
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign rfl (write_at at0 own0 rd0 off0 hs1))
  have own01 : m1.Own N := Mem.Own.of_block_eq (o1 _ (by omega)) own0
  have rd01 : m1.read (.ptr N 0 0) .ptr = some (.ptr b off 0) := by rw [read_of_block_eq (o1 _ (by omega))]; exact rd0
  have off8 : m1.offset (.ptr b off 0) ((8 : Nat) : Int) 1 = .ok (.ptr b (off + 8) 0) :=
    offset_in 8 w1.alive (by rw [sz1, rootE.2.1]; omega)
  obtain ⟨m2, hs2, w2, rq2, sz2, n2, o2⟩ := store_canWrite (w1.move (off + 8)) (ty := .ptr) (v := .null)
    (by rw [ptr_width, sz1, rootE.2.1]; omega) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m2, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign rfl (write_at at0.next own01 rd01 off8 hs2))
  have step3 : P.step orc { mem := m2, made := k, stack := [fr.next.next], status := .running } =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none rfl rfl rfl
  have hrun : P.run orc 3 (BoxFn.call m [.ptr b off 0] k) =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } := by
    rw [hcall, run_three, step1, step2, step3]
  refine ⟨3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have rel : ∀ b', b' < N → (m2.release fr.next.next).blocks b' = m2.blocks b' :=
    fun b' lt => Mem.release_other _ _ (by simp [fr, Frame.next]; omega)
  have fresh2 : m2.Fresh := (freshE.store hs1).store hs2
  have kp : Keeps m.next m (m2.release fr.next.next) (.ptr b off 0) 16 :=
    (((Keeps.of_blocks fun b' lt => lowE b' (Or.inl lt)).trans (Keeps.of_store hs1
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by rw [ptr_width]; omega⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_store hs2
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [ptr_width]; omega⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_blocks rel)
  have r0 : (m2.release fr.next.next).read (.ptr b off 0) .ptr = some .null := by
    rw [read_of_block_eq (rel b hlt), read_store_disjoint hs2 (fun _ _ _ _ _ e e' => by
      cases e; cases e'; exact Or.inl (by rw [ptr_width]; omega))]
    exact rv1
  have r8 : (m2.release fr.next.next).read ((Value.ptr b off 0).shift 8) .ptr = some .null := by
    rw [Value.shift, read_of_block_eq (rel b hlt)]; exact rq2
  refine ⟨⟨rfl, ⟨b, off, n, rfl, kp.root b n hlt root, fits16⟩, ⟨_, r8, rfl⟩, fun _ e => (by cases e), fun _ => r0⟩,
    r8, kp, canWrite_of_block_eq (rel b hlt) (w2.move off), fresh2.release _, by
    rw [Mem.release_next, n2, n1, nextE]; omega, ?_⟩
  refine Confined.release (Confined.of_fresh fresh2 fun b' le lt => ?_)
  rw [n2, n1, nextE] at lt
  simp [fr, Frame.next]
  omega

theorem boxNew_program (p : Value) : Triple program BoxFn (BoxNewPre p) (BoxNewPost p) := boxNew_correct program p

/-! ## `memcpy` and `memmove` -/

/-- `memcpy` between ranges apart, in two blocks or one, runs as `memmove`. -/
theorem memcpy_apart {o : Oracle} {k : Nat} {m : Mem} {bd od bs os n : Nat} {td ts : Tag}
    (ap : bd ≠ bs ∨ od + n ≤ os ∨ os + n ≤ od) :
    Extern.run o k m .memcpy [.ptr bd od td, .ptr bs os ts, .int n] =
      Extern.run o k m .memmove [.ptr bd od td, .ptr bs os ts, .int n] := by
  simp only [Extern.run, Int.toNat_natCast, show (0 : Int) ≤ (n : Int) from Int.natCast_nonneg n, ite_true, Mem.range]
  by_cases h1 : (m.blocks bd).alive = true ∧ od + n ≤ (m.blocks bd).size
  · by_cases h2 : (m.blocks bs).alive = true ∧ os + n ≤ (m.blocks bs).size
    · simp only [h1, h2, and_self, ite_true, Res.ok_bind]
      split
      · omega
      · rfl
    · simp [h1, h2]
  · simp [h1]

/-- `memmove` through the roots' tags of live blocks: what `memmove_ok` gives, its frame as `Keeps` of the
destination's range. -/
theorem move_keeps {o : Oracle} {k : Nat} {m : Mem} {bd od bs os n : Nat}
    (wd : m.CanWrite (.ptr bd od 0)) (rs : m.CanRead (.ptr bs os 0))
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size) (fresh : m.Fresh) :
    ∃ m', Extern.run o k m .memmove [.ptr bd od 0, .ptr bs os 0, .int n] = .ok (m', k, some (.ptr bd od 0)) ∧
      (∀ off ty t, off + ty.width ≤ n → m'.read (.ptr bd (od + off) t) ty = m.read (.ptr bs (os + off) t) ty) ∧
      Keeps m.next m m' (.ptr bd od 0) n ∧ m'.Fresh ∧ m'.next = m.next ∧
      (∀ b, (m'.blocks b).alive = (m.blocks b).alive) ∧ (∀ b, b ≠ bd → b ≠ bs → m'.blocks b = m.blocks b) ∧
      (∀ b, m.Own b → m'.Own b) := by
  obtain ⟨m', hr, cp, outd, oth, eqo, same, -, can, root, own, nx⟩ := memmove_ok (o := o) (k := k) wd rs
    (fun _ => rfl) fd fs
  refine ⟨m', hr, cp, ⟨fun b off t ty _ out => ?_, fun b off t _ ap c => can b off t (ap _ _ _ rfl) c,
    fun b k' _ r => root b k' r, fun b _ ow => own b ow, fun b _ d => by rw [(same b).1]; exact d,
    fun b _ => (same b).2.2⟩, fresh.extern hr, nx, fun b => (same b).1, eqo, own⟩
  by_cases e : b = bd
  · subst e
    rcases out _ _ _ rfl with h | h | h
    · exact absurd rfl h
    · exact outd off ty t (Or.inl h)
    · exact outd off ty t (Or.inr (by omega))
  · exact oth b off t ty e

/-! ## `String(String&&)` -/

open TbcHeap.Lowered.StringInt (StrAt HeapText TextAt SetInlinePre SetInlinePost i8)

/-- What a call's `KeepsOut` leaves of a heap block apart from its objects. -/
theorem heapText_keep {N : Nat} {m m' : Mem} {hb cap : Nat} {t : List Char} {rs : List (Value × Nat)}
    {own : Nat → Prop} (h : HeapText m hb cap t) (k : KeepsOut N m m' rs own) (lt : hb < N) (no : ¬own hb)
    (ap : ∀ r ∈ rs, Apart r.1 hb) : HeapText m' hb cap t := by
  have out : ∀ off ty, ∀ r ∈ rs, Outside r.1 r.2 hb off ty := fun _ _ r hr _ _ _ e => Or.inl (ap r hr _ _ _ e)
  refine ⟨k.owned hb lt no h.own, by rw [k.kind hb lt]; exact h.heap,
    by rw [(k.root hb _ lt no h.own.root).2.1]; exact h.size, fun i hi => ?_, ?_⟩
  · rw [k.read hb _ 0 i8 lt no (out _ _)]; exact h.text.1 i hi
  · rw [k.read hb _ 0 i8 lt no (out _ _)]; exact h.text.2

/-- What `String(String&&)` needs: a fresh memory; `this`, 32 bytes of a block reached only through its
root, its bytes whatever they are; the other `String`; the two apart, in different blocks or at offsets
whose 32 bytes do not overlap, as the `memcpy` of the representation needs; and `this` not in the other's
storage, which the move hands to it. A move from itself is not one the constructor sees: `this` is a new
object. -/
def StrMovePre (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .ptr ob ooff 0] ∧ m.Own pb ∧ off + 32 ≤ (m.blocks pb).size ∧ StrAt m ob ooff s t ∧
    (pb ≠ ob ∨ off + 32 ≤ ooff ∨ ooff + 32 ≤ off) ∧ ∀ hb, StringInt.Owns m ob ooff hb → hb ≠ pb

/-- It returns: `this` is modeled by the other's model and holds its text, with the other's allocator,
its storage, if on the heap, the block the other owned, now owned through `this`; the other is the empty
inline `String`, its allocator as it was; nothing below the call changed but the two objects' 32 bytes,
nothing allocated. It neither traps nor throws. -/
def StrMovePost (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => StrAt m' pb off s t ∧ m'.read (.ptr pb off 0) .ptr = m.read (.ptr ob ooff 0) .ptr ∧
      (∀ hb, StringInt.Owns m ob ooff hb → StringInt.Owns m' pb off hb) ∧
      StrAt m' ob ooff TbcDs.Str.empty [] ∧ m'.read (.ptr ob ooff 0) .ptr = m.read (.ptr ob ooff 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32), (.ptr ob ooff 0, 32)] (fun _ => False) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 3200000 in
theorem strMove_correct (P : Program) (nm : P.find "memcpy" = none)
    (found_s : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_s : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple P StringFn_3 (StrMovePre pb off ob ooff s t) (StrMovePost pb off ob ooff s t) := by
  intro orc m vs k ⟨fresh, hvs, own, fits, h, ap, nh⟩
  subst hvs
  have plt : pb < m.next := own_lt own fresh
  have olt : ob < m.next := own_lt h.own fresh
  obtain ⟨q, hq, aq⟩ := h.memory
  have acc : StringFn_3.accepts [.ptr pb off 0, .ptr ob ooff 0] = true := by
    simp [Func.accepts, StringFn_3, MemTy.admits]
  show Fin P orc _ _
  rw [enter_call k acc]
  let N := m.next
  let mE := (m.allocLocals StringFn_3.locals [.ptr pb off 0, .ptr ob ooff 0]).1
  let L0 := (entry StringFn_3 m).locals
  have nextE : mE.next = N + 5 := by rw [enter_next]; rfl
  have v0 : Val mE (F StringFn_3 L0 0 0) 0 (N + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE (F StringFn_3 L0 0 0) 1 (N + 1) .ptr (.ptr ob ooff 0) := enter_param rfl rfl
  let rsT : List (Value × Nat) := [(.ptr pb off 0, 8), (.ptr pb (off + 8) 0, 24)]
  have I0 : Inv rsT (fun _ => False) m mE L0 := Inv.enter fresh
  -- Reads of the other's bytes, and the two objects' blocks, below a frame that wrote only `this`.
  have outT : ∀ j ty, j + ty.width ≤ 32 → ∀ r ∈ rsT, Outside r.1 r.2 ob (ooff + j) ty := by
    intro j ty hj
    refine outs_cons (outside_ptr _ rfl (by omega)) (outs_cons (outside_ptr _ rfl (by omega)) outs_nil)
  -- `memory_ = other.memory_`.
  have ownE : mE.Own pb := Mem.Own.of_block_eq (enter_low plt) own
  have ownOE : mE.Own ob := Mem.Own.of_block_eq (enter_low olt) h.own
  have hqE : mE.read (.ptr ob (ooff + 0) 0) .ptr = some q := by rw [read_of_block_eq (enter_low olt)]; simpa using hq
  obtain ⟨m1, st1, hs1, rd1, own1, oth1⟩ := assign_at (P := P) (o := orc) (k := k) (fn := StringFn_3) (L := L0) (b := 0)
    (i := 0) (r := 0) (off := 0) (ty := .ptr) (rv := .use (.copy (.«at» 1 0 .ptr))) (v := q) rfl v0 ownE
    (by rw [enter_low plt]; simp [ptr_width]; omega) (rvalue_use (op_at v1 ownOE hqE)) aq
  have I1 : Inv rsT (fun _ => False) m m1 L0 :=
    I0.store (p := .ptr pb off 0) (n := 8) hs1 (by simp [rsT]) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, by omega, by simp [ptr_width]⟩) ⟨_, _, _, rfl⟩
  have n1 : m1.next = N + 5 := by rw [store_next hs1, nextE]
  have v01 : Val m1 (F StringFn_3 L0 0 1) 0 (N + 0) .ptr (.ptr pb off 0) := vmv v0 rfl (oth1 _ (by omega))
  have v11 : Val m1 (F StringFn_3 L0 0 1) 1 (N + 1) .ptr (.ptr ob ooff 0) := vmv v1 rfl (oth1 _ (by omega))
  -- `live 2`, `&other + 8` into it.
  have alo1 : m1.Root ob (m.blocks ob).size := I1.keeps.root ob _ olt id h.own.root
  have alp1 : m1.Root pb (m.blocks pb).size := I1.keeps.root pb _ plt id own.root
  have fo : ooff + 32 ≤ (m.blocks ob).size := h.fits
  obtain ⟨m2, R2, v22, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := StringFn_3) (b := 0) (i := 1)
    (x := 2) (b0 := N + 2) (ty := .ptr) (rv := .offset (.copy (.var 1)) (.const 8) 1) (v := .ptr ob (ooff + 8) 0) I1 rfl
    (by simp [L0, N, StringFn_3]) rfl rfl
    (fun m' e => rvalue_offset' (vmv v11 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
      (int_const 8) (offset_in 8 (by rw [e _ (by omega) (by omega)]; exact alo1.1)
        (by rw [e _ (by omega) (by omega), alo1.2.1]; omega))) rfl
  generalize hL2 : L0.set 2 m1.next = L2 at R2 v22 I2
  have g2 : ∀ y, y ≠ 2 → L2[y]? = L0[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 : Val m2 (F StringFn_3 L2 0 3) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v01 (g2 0 (by decide)) (e2 _ (by omega) (by omega))
  -- `live 3`, `this + 8` into it.
  obtain ⟨m3, R3, v33, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k) (fn := StringFn_3) (b := 0) (i := 3)
    (x := 3) (b0 := N + 3) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I2 rfl
    (by rw [g2 3 (by decide)]; simp [L0, N, StringFn_3]) rfl rfl
    (fun m' e => rvalue_offset' (vmv v02 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
      (int_const 8) (offset_in 8 (by rw [e _ (by omega) (by omega), e2 _ (by omega) (by omega)]; exact alp1.1)
        (by rw [e _ (by omega) (by omega), e2 _ (by omega) (by omega), alp1.2.1]; omega))) rfl
  generalize hL3 : L2.set 3 m2.next = L3 at R3 v33 I3
  have g3 : ∀ y, y ≠ 3 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v23 : Val m3 (F StringFn_3 L3 0 5) 2 m1.next .ptr (.ptr ob (ooff + 8) 0) :=
    vmv v22 (g3 2 (by decide)) (e3 _ (by omega) (by omega))
  have v13 : Val m3 (F StringFn_3 L3 0 5) 1 (N + 1) .ptr (.ptr ob ooff 0) :=
    vmv v11 (by rw [g3 1 (by decide), g2 1 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have ep3 : ∀ c, c < N → m3.blocks c = m1.blocks c := fun c lt => by
    rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)]
  -- `memcpy(this + 8, &other + 8, 24)`, the two apart: a `memmove`.
  have rp3 : m3.Root pb (m.blocks pb).size := Mem.Root.of_block_eq (ep3 pb plt) alp1
  have ro3 : m3.Root ob (m.blocks ob).size := Mem.Root.of_block_eq (ep3 ob olt) alo1
  obtain ⟨m4, hmv, cp, kmv, fresh4, n4, al4, oth4, -⟩ := move_keeps (o := orc) (k := k) (n := 24)
    (Mem.Root.canWrite rp3 (off + 8)) (ro3.canRead (ooff + 8)) (by rw [rp3.2.1]; omega) (by rw [ro3.2.1]; omega) I3.fresh
  have ev4 : m3.operands (F StringFn_3 L3 0 5) [.copy (.var 3), .copy (.var 2), .const 24] =
      .ok (m3, [.ptr pb (off + 8) 0, .ptr ob (ooff + 8) 0, .int 24]) :=
    operands_cons v33.operand (operands_cons v23.operand (operands_cons rfl operands_nil))
  have st4 : P.step orc (St m3 k (F StringFn_3 L3 0 5)) =
      { mem := m4, made := k, stack := [F StringFn_3 L3 0 5], status := .ret (some (.ptr pb (off + 8) 0)) } :=
    step_extern rfl nm rfl ev4 ((memcpy_apart (n := 24) (by omega)).trans hmv)
  have st5 : P.step orc { mem := m4, made := k, stack := [F StringFn_3 L3 0 5], status := .ret (some (.ptr pb (off + 8) 0)) } =
      St m4 k (F StringFn_3 L3 0 6) := step_resume rfl
  have I4 : Inv rsT (fun _ => False) m m4 L3 :=
    I3.call (KeepsOut.of_keeps kmv ⟨24, by simp [rsT], Nat.le_refl _⟩) (fun b le => fresh4 b (by rw [n4]; exact le))
      fresh4 (Nat.le_of_eq n4.symm)
  have v14 : Val m4 (F StringFn_3 L3 0 6) 1 (N + 1) .ptr (.ptr ob ooff 0) :=
    (v13.of_keeps kmv (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  -- `live 4`, `0` into it.
  obtain ⟨m5, R5, v45, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k) (fn := StringFn_3) (b := 0) (i := 6)
    (x := 4) (b0 := N + 4) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I4 rfl
    (by rw [g3 4 (by decide), g2 4 (by decide)]; simp [L0, N, StringFn_3]) rfl rfl (fun _ _ => rvalue_cast_eq (int_const 0) rfl) rfl
  generalize hL4 : L3.set 4 m4.next = L4 at R5 v45 I5
  have g4 : ∀ y, y ≠ 4 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have v15 : Val m5 (F StringFn_3 L4 0 8) 1 (N + 1) .ptr (.ptr ob ooff 0) :=
    vmv v14 (g4 1 (by decide)) (e5 _ (by omega) (by omega))
  -- `other.setInlineSize(0)`.
  let rs : List (Value × Nat) :=
    [(.ptr pb off 0, 8), (.ptr pb (off + 8) 0, 24), (.ptr ob (ooff + 8) 0, 1), (.ptr ob (ooff + 31) 0, 1)]
  have I5' : Inv rs (fun _ => False) m m5 L4 := I5.weaken (by simp [rsT, rs]) fun _ h => h
  have ro5 : m5.Own ob := I5.keeps.owned ob olt id h.own
  have so5 : (m5.blocks ob).size = (m.blocks ob).size := (I5.keeps.root ob _ olt id h.own.root).2.1
  have ev6 : m5.operands (F StringFn_3 L4 0 8) [.copy (.var 1), .copy (.var 4)] = .ok (m5, [.ptr ob ooff 0, .int 0]) :=
    operands_cons v15.operand (operands_cons v45.operand operands_nil)
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k (F StringFn_3 L4 0 8)) (dest := none)
    (spec_s ob ooff 0) rfl rfl rfl ev6 found_s ⟨I5.fresh, rfl, ro5, by rw [so5]; exact fo, by decide⟩
  cases r6 with
  | trap => exact absurd hp6.1 (by decide)
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨-, r8, r31, own6, kk, fresh6, dead6, next6⟩ := hp6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have kk' : KeepsOut m5.next m5 m6 rs (fun _ => False) := kk.weaken' (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl
      · exact Or.inl ⟨(.ptr ob (ooff + 8) 0, 1), by simp [rs], within_ptr (by omega) (by omega)⟩
      · exact Or.inl ⟨(.ptr ob (ooff + 31) 0, 1), by simp [rs], within_ptr (by omega) (by omega)⟩) fun _ h => h
  have I6 : Inv rs (fun _ => False) m m6 L4 := I5'.call kk' dead6 fresh6 next6
  have stR : P.step orc { mem := m6, made := k6, stack := [F StringFn_3 L4 0 8], status := .ret none } =
      St m6 k6 (F StringFn_3 L4 0 9) := step_resume rfl
  have stE : P.step orc (St m6 k6 (F StringFn_3 L4 0 9)) =
      { mem := m6.release (F StringFn_3 L4 0 9), made := k6, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R6 : Reach P orc (St m5 k (F StringFn_3 L4 0 8))
      { mem := m6, made := k6, stack := [F StringFn_3 L4 0 8], status := .ret none } := ⟨n6, hs6⟩
  refine (((((((Reach.one st1).trans R2).trans R3).step st4).step st5).trans R5).trans R6 |>.step stR
    |>.step stE).done (r := .ret none) ⟨rfl, rfl⟩ ?_
  -- The memory the call returns.
  obtain ⟨KF, freshF, deadF, nextF⟩ := I6.release (fr := F StringFn_3 L4 0 9) rfl
  let mF := m6.release (F StringFn_3 L4 0 9)
  have eF : ∀ c, c < N → mF.blocks c = m6.blocks c := fun c lt => release_low I6.above lt
  have outO : ∀ j ty, j + ty.width ≤ 24 → ∀ r ∈ [(Value.ptr ob (ooff + 8 + 0) 0, 1), (.ptr ob (ooff + 31) 0, 1)],
      Outside r.1 r.2 pb (off + 8 + j) ty := by
    intro j ty hj
    exact outs_cons (outside_ptr _ rfl (by omega)) (outs_cons (outside_ptr _ rfl (by omega)) outs_nil)
  -- `this`'s representation reads what the other's read.
  have tr : ∀ j ty, j + ty.width ≤ 24 → mF.read (.ptr pb (off + 8 + j) 0) ty = m.read (.ptr ob (ooff + 8 + j) 0) ty := by
    intro j ty hj
    rw [read_of_block_eq (eF pb plt), kk.read pb _ 0 ty (by omega) id (outO j ty hj),
      read_of_block_eq (e5 pb (by omega) (by omega)), cp j ty 0 hj, read_of_block_eq (ep3 ob olt),
      I1.keeps.read ob _ 0 ty olt id (by simpa [Nat.add_assoc] using outT (8 + j) ty (by omega))]
  -- `this.memory_`.
  have rq : mF.read (.ptr pb off 0) .ptr = some q := by
    rw [read_of_block_eq (eF pb plt), kk.read pb _ 0 .ptr (by omega) id
      (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)),
      read_of_block_eq (e5 pb (by omega) (by omega)),
      kmv.read pb off 0 .ptr (by omega) (outside_ptr 8 rfl (by omega)), read_of_block_eq (ep3 pb plt)]
    simpa using rd1
  -- The other's `memory_`, and its blocks.
  have outF : ∀ r ∈ rs, Outside r.1 r.2 ob ooff .ptr := by
    simp only [rs]
    exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega))
      (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)))
  have oq : mF.read (.ptr ob ooff 0) .ptr = some q := by rw [KF.read ob ooff 0 .ptr olt id outF]; exact hq
  have rootP : mF.Root pb (m.blocks pb).size := KF.root pb _ plt id own.root
  have rootO : mF.Root ob (m.blocks ob).size := KF.root ob _ olt id h.own.root
  have apF : ∀ hb, hb ≠ pb → hb ≠ ob → ∀ r ∈ rs, Apart r.1 hb := by
    intro hb n1 n2 r hr
    simp only [rs, List.mem_cons, List.mem_nil_iff, or_false] at hr
    rcases hr with rfl | rfl | rfl | rfl <;> intro _ _ _ e <;> cases e <;> assumption
  refine ⟨⟨h.rep, h.bytes, KF.owned pb plt id own, by rw [rootP.2.1]; exact fits, ⟨q, rq, aq⟩, ?_⟩,
    by rw [rq, hq], fun hb ho => ?_, ⟨TbcDs.Str.empty_rep, (fun _ h => by cases h), KF.owned ob olt id h.own,
      by rw [rootO.2.1]; exact fo, ⟨q, oq, aq⟩, Or.inl ⟨rfl, ⟨(fun i h => by cases h), ?_⟩, ?_⟩⟩,
    by rw [oq, hq], KF.weaken' (fun r hr => by
      simp only [rs, List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl | rfl | rfl
      · exact Or.inl ⟨_, List.mem_cons_self .., within_ptr (by omega) (by omega)⟩
      · exact Or.inl ⟨_, List.mem_cons_self .., within_ptr (by omega) (by omega)⟩
      · exact Or.inl ⟨_, List.mem_cons_of_mem _ (List.mem_cons_self ..), within_ptr (by omega) (by omega)⟩
      · exact Or.inl ⟨_, List.mem_cons_of_mem _ (List.mem_cons_self ..), within_ptr (by omega) (by omega)⟩)
      fun _ h => h, freshF, deadF, nextF⟩
  · -- `this`'s representation.
    rcases h.repr with ⟨hh, tx, tg⟩ | ⟨hh, c1, c2, hb, ne, r8', r16, r24, ht⟩
    · have le23 : t.length ≤ 23 := by
        have := h.rep; obtain ⟨e1, e2, e3, -⟩ := this; rw [e3 hh] at e2; simp [TbcDs.Str.inline] at e2; omega
      refine Or.inl ⟨hh, ⟨fun i hi => ?_, ?_⟩, ?_⟩
      · rw [tr i i8 (by simp [MemTy.width]; omega)]; exact tx.1 i hi
      · rw [tr _ i8 (by simp [MemTy.width]; omega)]; exact tx.2
      · rw [show off + 31 = off + 8 + 23 by omega, tr 23 i8 (by simp [MemTy.width]),
          show ooff + 8 + 23 = ooff + 31 by omega]
        exact tg
    · have hbp : hb ≠ pb := nh hb r8'
      have hlt : hb < m.next := own_lt ht.own fresh
      refine Or.inr ⟨hh, c1, c2, hb, hbp, ?_, ?_, ?_, heapText_keep ht KF hlt id (apF hb hbp ne)⟩
      · rw [show off + 8 = off + 8 + 0 by omega, tr 0 .ptr (by simp [ptr_width])]; simpa using r8'
      · rw [show off + 16 = off + 8 + 8 by omega, tr 8 u64 (by simp [MemTy.width]),
          show ooff + 8 + 8 = ooff + 16 by omega]; exact r16
      · rw [show off + 24 = off + 8 + 16 by omega, tr 16 u64 (by simp [MemTy.width]),
          show ooff + 8 + 16 = ooff + 24 by omega]; exact r24
  · unfold StringInt.Owns at ho ⊢
    rw [show off + 8 = off + 8 + 0 by omega, tr 0 .ptr (by simp [ptr_width])]; simpa using ho
  · rw [read_of_block_eq (eF ob olt)]; simpa using r8
  · rw [read_of_block_eq (eF ob olt)]; simpa using r31

theorem strMove_program (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program StringFn_3 (StrMovePre pb off ob ooff s t) (StrMovePost pb off ob ooff s t) :=
  strMove_correct program StringInt.nf_memcpy StringInt.found_setInlineSizeFn StringInt.setInline_program
    pb off ob ooff s t

/-! ## Runs of loads -/

/-- A run of loads from `m` to `m'`: what evaluating operands that read through pointers does to the
memory, the permissions of the blocks read and nothing else. -/
inductive Lds : Mem → Mem → Prop
  | refl (m : Mem) : Lds m m
  | load {m m1 m2 : Mem} {q : Value} {ty : MemTy} {w : Value} : m.load q ty = .ok (m1, w) → Lds m1 m2 → Lds m m2

namespace Lds

variable {m m' m'' : Mem}

theorem one {q : Value} {ty : MemTy} {w : Value} (h : m.load q ty = .ok (m', w)) : Lds m m' := .load h (.refl _)

theorem trans (h : Lds m m') (h' : Lds m' m'') : Lds m m'' := by
  induction h with
  | refl => exact h'
  | load hl _ ih => exact .load hl (ih h')

theorem load_next {q : Value} {ty : MemTy} {w : Value} (hl : m.load q ty = .ok (m', w)) : m'.next = m.next := by
  unfold Mem.load at hl
  obtain ⟨_, -, hl⟩ := bind_ok hl
  obtain ⟨_, -, hl⟩ := bind_ok hl
  obtain ⟨_, -, hl⟩ := bind_ok hl
  cases (Prod.mk.inj (pure_ok hl)).1
  rfl

theorem read (h : Lds m m') : m'.read = m.read := by
  induction h with
  | refl => rfl
  | load hl _ ih => rw [ih, read_of_load hl]

theorem next (h : Lds m m') : m'.next = m.next := by
  induction h with
  | refl => rfl
  | load hl _ ih => rw [ih, load_next hl]

theorem own_eq {b : Nat} (h : Lds m m') (o : m.Own b) : m'.blocks b = m.blocks b := by
  induction h with
  | refl => rfl
  | load hl _ ih =>
    have e := o.load_eq hl
    rw [ih (Mem.Own.of_block_eq e o), e]

theorem root {b n : Nat} (h : Lds m m') (r : m.Root b n) : m'.Root b n := by
  induction h with
  | refl => exact r
  | load hl _ ih => exact ih (load_keeps_root hl r)

theorem alive (h : Lds m m') (b : Nat) : (m'.blocks b).alive = (m.blocks b).alive := by
  induction h with
  | refl => rfl
  | load hl _ ih => rw [ih, alive_load hl]

theorem fresh (h : Lds m m') (f : m.Fresh) : m'.Fresh := by
  induction h with
  | refl => exact f
  | load hl _ ih => exact ih (f.load hl)

theorem keeps {N : Nat} (h : Lds m m') : KeepsAll N m m' := by
  induction h with
  | refl => exact fun _ _ => Keeps.refl _ _ _ _
  | load hl _ ih => exact KeepsAll.trans (fun _ _ => Keeps.of_load hl) ih

theorem inv {rs : List (Value × Nat)} {own : Nat → Prop} {m0 : Mem} {L : List Nat} (h : Lds m m')
    (I : Inv rs own m0 m L) : Inv rs own m0 m' L := by
  induction h with
  | refl => exact I
  | load hl _ ih => exact ih (I.load hl)

end Lds

theorem val_lds {m m' : Mem} {fr : Frame} {x c : Nat} {ty : MemTy} {v : Value} (h : Val m fr x c ty v) (l : Lds m m') :
    Val m' fr x c ty v := h.of_block_eq (l.own_eq h.own)

theorem slot_lds {m m' : Mem} {fr : Frame} {x c : Nat} {ty : MemTy} (h : Slot m fr x c ty) (l : Lds m m') :
    Slot m' fr x c ty := h.of_block_eq (l.own_eq h.own)

/-- Two steps that each keep a block reached only through its root keep it. -/
theorem own_trans {m m' m'' : Mem} {c : Nat} (e1 : m.Own c → m'.blocks c = m.blocks c)
    (e2 : m'.Own c → m''.blocks c = m'.blocks c) : m.Own c → m''.blocks c = m.blocks c := fun o => by
  have e := e1 o
  rw [e2 (Mem.Own.of_block_eq e o), e]

/-- One operand, evaluated in a memory it may change. -/
theorem operands_one {m m' : Mem} {fr : Frame} {a : Operand} {v : Value} (h : m.operand fr a = .ok (m', v)) :
    m.operands fr [a] = .ok (m', [v]) := by
  simp only [Mem.operands, h, Res.ok_bind, Res.pure_eq]

/-- A field through a pointer local into a block whose root reads: a load. -/
theorem fld {m : Mem} {fr : Frame} {x c pb o k n : Nat} {ty : MemTy} {v : Value} (hv : Val m fr x c .ptr (.ptr pb o 0))
    (root : m.Root pb n) (hr : m.read (.ptr pb (o + k) 0) ty = some v) :
    ∃ m', m.operand fr (.copy (.«at» x k ty)) = .ok (m', v) ∧ Lds m m' := by
  obtain ⟨m', op, hl, -⟩ := operand_field hv.loc hv.own hv.read (root.canRead o) hr
  exact ⟨m', op, Lds.one hl⟩

section Steps

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L : List Nat} {b i x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

/-- `live x` then `x = rv`, of a scalar local, `rv` only loading: the local holds the value; every block
but the local's old and new ones reads as before and keeps its root, and one reached only through its root
is as it was. -/
theorem live_ld {ty : MemTy} {rv : Rvalue} {v : Value} (I : Inv rs own m0 m L)
    (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty))
    (hs2 : (F fn L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      ∃ m2, m1.rvalue (F fn (L.set x m.next) b (i + 1)) rv = .ok (m2, v) ∧ Lds m1 m2)
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m.Own c → m'.blocks c = m.blocks c) ∧
      (∀ c, c ≠ b0 → c ≠ m.next → ∀ n, m.Root c n → m'.Root c n) ∧
      (∀ c, c ≠ b0 → c ≠ m.next → ∀ off t ty', m'.read (.ptr c off t) ty' = m.read (.ptr c off t) ty') := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨m2, hr2, ld⟩ := hr m1 e1
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (slot_lds sl1 ld).store adm
  have I2 := ld.inv I1
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  have hn := I.next
  have l2 := ld.next
  refine ⟨m3, (Reach.one st1).step (step_stmt hs2 (by simp) (exec_assign hr2 hw)), v3.next,
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm), by rw [n3, l2, n1],
    fun c ne1 ne2 ow => ?_, fun c ne1 ne2 n' r => ?_, fun c ne1 ne2 off t ty' => ?_⟩
  · have ow1 : m1.Own c := Mem.Own.of_block_eq (e1 c ne1 ne2) ow
    rw [o3 c ne2, ld.own_eq ow1, e1 c ne1 ne2]
  · exact Mem.Root.of_block_eq (o3 c ne2) (ld.root (Mem.Root.of_block_eq (e1 c ne1 ne2) r))
  · rw [read_of_block_eq (o3 c ne2), ld.read, read_of_block_eq (e1 c ne1 ne2)]

end Steps

/-! ## `Vec<int>::remove` -/

open TbcHeap.Lowered.VecInt (VecAt HeapArr RawPre RawPost raw_correct lt_eval sub_eval mul_eval u64_width IndexPre)
open TbcHeap.Lowered.OptionInt (KillPre KillPost destroy_at_correct)

/-- The model's `remove` keeps the capacity and drops one from the size. -/
theorem remove_shape {v v' : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) {i : Nat} {x : Int}
    (hr : v.remove i = .ok (v', x)) : v'.raw.cap = v.raw.cap ∧ v'.size = v.size - 1 := by
  unfold TbcDs.Vec.remove at hr
  split at hr
  · obtain ⟨x0, -, hr⟩ := bind_ok hr
    obtain ⟨r1, h1, hr⟩ := bind_ok hr
    obtain ⟨r2, h2, hr⟩ := bind_ok hr
    cases pure_ok hr
    obtain ⟨r1', he1, hc1, -⟩ := TbcDs.assignDown_ok (v.size - 1 - i) v.raw i (by have := h.2.1; omega)
      (fun _ _ => h.slot_lt (by omega))
    rw [he1] at h1
    cases h1
    unfold TbcDs.Raw.destroy at h2
    split at h2
    · cases h2; exact ⟨hc1, rfl⟩
    · cases h2
  · cases hr

/-- On a return, `Vec.remove` gives the `Vec`'s model and the value returned, the list's value at the
index; the `Vec` holds the list without it, in the storage block it had; below the call nothing changed but
the `Vec`'s `size_` and its storage, and nothing is allocated. Past the size it traps, as `Vec.remove` does,
having only loaded. -/
def RemovePost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some y), m' => ∃ v' x, v.remove i = .ok (v', x) ∧ y = .int x ∧ l[i]? = some x ∧
      VecAt m' pb off v' (l.eraseIdx i) ∧ (∀ hb, VecInt.Owns m pb off hb → VecInt.Owns m' pb off hb) ∧
      KeepsOut m.next m m' [(.ptr pb (off + 16) 0, 8)] (VecInt.Owns m pb off) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | .trap, m' => v.remove i = .trap ∧ l.length ≤ i ∧ VecAt m' pb off v l ∧ KeepsAll m.next m m'
  | _, _ => False

set_option maxHeartbeats 8000000 in
theorem remove_correct (P : Program) (nmm : P.find "memmove" = none)
    (found_r : P.find rawFn.name = some rawFn) (found_d : P.find destroy_atFn.name = some destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) :
    Triple P removeFn (IndexPre pb off v l i) (RemovePost pb off v l i) := by
  intro orc m vs k ⟨fresh, hvs, h, ilt⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : removeFn.accepts [.ptr pb off 0, .int i] = true := by
    simp [Func.accepts, removeFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  show Fin P orc _ _
  rw [enter_call k acc]
  let N := m.next
  let mE := (m.allocLocals removeFn.locals [.ptr pb off 0, .int i]).1
  let L0 := (entry removeFn m).locals
  have nextE : mE.next = N + 13 := by rw [enter_next]; rfl
  have v0 : Val mE (F removeFn L0 0 0) 0 (N + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE (F removeFn L0 0 0) 1 (N + 1) u64 (.int i) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE L0 := Inv.enter fresh
  -- What a frame that wrote nothing below `m.next` reads of the `Vec`.
  have kpE : ∀ {m' : Mem} {L : List Nat}, Inv [] (fun _ => False) m m' L →
      (∀ off' ty, m'.read (.ptr pb off' 0) ty = m.read (.ptr pb off' 0) ty) ∧ m'.Root pb n :=
    fun I => ⟨fun off' ty => I.keeps.read pb off' 0 ty plt id (by simp), I.keeps.root pb n plt id root⟩
  -- `live 2`, `index < size_` into it.
  obtain ⟨m1, R1, v21, I1, n1, E1, -, -⟩ := live_ld (P := P) (o := orc) (k := k) (fn := removeFn) (b := 0) (i := 0)
    (x := 2) (b0 := N + 2) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 1)) (.copy (.«at» 0 16 u64)))
    (v := .int (if i < v.size then 1 else 0)) I0 rfl (by simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have ep := e pb (by omega) (by omega)
      obtain ⟨m'', op, ld⟩ := fld (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v0
          (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
        (Mem.Root.of_block_eq ep (kpE I0).2)
        (by rw [read_of_block_eq ep, (kpE I0).1]; exact h.size)
      exact ⟨m'', rvalue_binop' (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).int (int_of_operand op) (lt_eval ilt (by omega)), ld⟩)
    (by split <;> rfl)
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v21 I1
  have st2 := step_branch' (P := P) (o := orc) (k := k) (more := []) (fr := F removeFn L1 0 2) rfl v21.int
  by_cases ge : v.size ≤ i
  · -- Past the size: `TELAR_CHECK` traps.
    have st2' : P.step orc (St m1 k (F removeFn L1 0 2)) = St m1 k (F removeFn L1 1 0) := by
      rw [st2]; simp [show ¬ i < v.size by omega]
    have hT : P.step orc (St m1 k (F removeFn L1 1 0)) =
        { mem := m1, made := k, stack := [F removeFn L1 1 0], status := .trap } :=
      step_trap' (r := "telar check: index < size_") rfl
    refine (R1.step st2' |>.step hT).done (r := .trap) ⟨by simp, rfl⟩ ?_
    have ka := I1.keeps.all
    exact ⟨(TbcDs.Vec.remove_rep h.rep i).2 (by rw [← h.rep.1]; omega), by rw [← h.rep.1]; omega,
      VecInt.VecAt.of_keepsAll h ka fresh, ka⟩
  have lt : i < v.size := by omega
  have st2' : P.step orc (St m1 k (F removeFn L1 0 2)) = St m1 k (F removeFn L1 2 0) := by
    rw [st2]; simp [lt]
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have nx1 : m1.next = N + 14 := by rw [n1, nextE]
  -- The storage: a heap block, as `index < size_ ≤ capacity_`.
  obtain ⟨it, ri, hi⟩ := h.items
  obtain ⟨hb, rfl, hne, ha⟩ : ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr m hb v.raw := by
    rcases hi with ⟨-, c0⟩ | hi
    · omega
    · exact hi
  have hlt := ha.lt fresh
  have npb : ¬VecInt.Owns m pb off pb := fun o => hne (by unfold VecInt.Owns at o; rw [ri] at o; cases o; rfl)
  have rootH : m.Root hb (4 * v.raw.cap) := by have := ha.own.root; rwa [ha.size] at this
  have kpH : ∀ {m' : Mem} {L : List Nat}, Inv [] (fun _ => False) m m' L →
      (∀ off' ty, m'.read (.ptr hb off' 0) ty = m.read (.ptr hb off' 0) ty) ∧ m'.Own hb ∧ m'.Root hb (4 * v.raw.cap) :=
    fun I => ⟨fun off' ty => I.keeps.read hb off' 0 ty hlt id (by simp), I.keeps.owned hb hlt id ha.own,
      I.keeps.root hb _ hlt id rootH⟩
  have slotH : ∀ j, j < v.size → ∃ y, l[j]? = some y ∧ m.read (.ptr hb (4 * j) 0) i32 = some (.int y) ∧
      i32.admits (.int y) = true := by
    intro j hj
    obtain ⟨y, hy⟩ := Option.isSome_iff_exists.mp (h.rep.slot_lt (i := j) hj)
    obtain ⟨r, a⟩ := ha.slot j y (by omega) hy
    exact ⟨y, by rw [← h.rep.2.2 j]; exact hy, r, a⟩
  obtain ⟨x, hx, rx, ax⟩ := slotH i lt
  -- `live 3`, the value's local; `live 4`.
  obtain ⟨m2, st3, s32, I2, n2, e2, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := removeFn) (L := L1) (b := 2)
    (i := 0) (x := 3) (b0 := N + 3) (ty := i32) I1 rfl (by rw [g1 3 (by decide)]; simp [L0, N, removeFn]) rfl
  generalize hL2 : L1.set 3 m1.next = L2 at st3 s32 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m3, st4, s43, I3, n3, e3, -⟩ := live_val (P := P) (o := orc) (k := k) (fn := removeFn) (L := L2) (b := 2)
    (i := 1) (x := 4) (b0 := N + 4) (ty := .ptr) I2 rfl
    (by rw [g2 4 (by decide), g1 4 (by decide)]; simp [L0, N, removeFn]) rfl
  generalize hL3 : L2.set 4 m2.next = L3 at st4 s43 I3
  have g3 : ∀ y, y ≠ 4 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 : Val m3 (F removeFn L3 2 2) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g3 0 (by decide), g2 0 (by decide), g1 0 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega), E1 _ (by omega) (by omega) v0.own])
  have v13 : Val m3 (F removeFn L3 2 2) 1 (N + 1) u64 (.int i) :=
    vmv v1 (by rw [g3 1 (by decide), g2 1 (by decide), g1 1 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega), E1 _ (by omega) (by omega) v1.own])
  -- `tbc::raw(items_)` into local 4.
  obtain ⟨m3', op3, ld3⟩ := fld v03 (kpE I3).2 (by rw [(kpE I3).1]; exact ri)
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := St m3 k (F removeFn L3 2 2)) (dest := some (.var 4))
    (raw_correct P (.ptr hb 0 0)) rfl rfl rfl (operands_one op3) found_r ⟨ld3.fresh I3.fresh, rfl, rfl⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w =>
  obtain ⟨rfl, un4⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have I4 : Inv [] (fun _ => False) m m4 L3 := (ld3.inv I3).call (KeepsOut.of_eq un4.low) un4.gone un4.fresh un4.next
  have nx3 : m3'.next = m3.next := ld3.next
  have nx4 := un4.next
  obtain ⟨m5, hw5, v45, o5, n5, f5, a5⟩ :=
    ((slot_lds s43 ld3).of_block_eq (un4.low _ (by omega))).store (v := .ptr hb 0 0) rfl
  have stR4 : P.step orc { mem := m4, made := k4, stack := [F removeFn L3 2 2], status := .ret (some (.ptr hb 0 0)) } =
      St m5 k4 (F removeFn L3 2 3) := step_resume_some rfl hw5
  have I5 : Inv [] (fun _ => False) m m5 L3 := I4.local_ (fun b lt => o5 b (by omega)) (f5 I4.fresh) a5 (by omega)
  have mv35 : ∀ c, c < m3.next → c ≠ m2.next → m3.Own c → m5.blocks c = m3.blocks c := fun c lt ne ow => by
    rw [o5 c ne, un4.low c (by omega), ld3.own_eq ow]
  have v15 : Val m5 (F removeFn L3 2 3) 1 (N + 1) u64 (.int i) := vmv v13 rfl (mv35 _ (by omega) (by omega) v13.own)
  have v05 : Val m5 (F removeFn L3 2 3) 0 (N + 0) .ptr (.ptr pb off 0) := vmv v03 rfl (mv35 _ (by omega) (by omega) v03.own)
  have s35 : Slot m5 (F removeFn L3 2 3) 3 m1.next i32 :=
    smv s32 (g3 3 (by decide)) (by rw [mv35 _ (by omega) (by omega) (Mem.Own.of_block_eq (e3 _ (by omega) (by omega)) s32.own),
      e3 _ (by omega) (by omega)])
  have R5 : Reach P orc (St m1 k (F removeFn L1 2 0)) (St m5 k4 (F removeFn L3 2 3)) :=
    ((((Reach.one st3).step st4).trans ⟨n4, hs4⟩).step stR4)
  -- `live 5`, `raw(items_) + index` into it.
  obtain ⟨m6, R6, v56, I6, n6, E6, -, Rd6⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L3) (b := 2)
    (i := 3) (x := 5) (b0 := N + 5) (ty := .ptr) (rv := .offset (.copy (.var 4)) (.copy (.var 1)) 4)
    (v := .ptr hb (0 + i * 4) 0) I5 rfl
    (by rw [g3 5 (by decide), g2 5 (by decide), g1 5 (by decide)]; simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have rh := Mem.Root.of_block_eq (e hb (by omega) (by omega)) (kpH I5).2.2
      exact ⟨m', rvalue_offset' (vmv v45 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
        (vmv v15 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (offset_scaled i 4 rh.1 (by rw [rh.2.1]; omega)), Lds.refl _⟩) rfl
  generalize hL4 : L3.set 5 m5.next = L4 at R6 v56 I6
  have g4 : ∀ y, y ≠ 5 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  -- `removed = items_[index]`.
  have s36 : Slot m6 (F removeFn L4 2 5) 3 m1.next i32 := smv s35 (g4 3 (by decide)) (E6 _ (by omega) (by omega) s35.own)
  have rd6 : m6.read (.ptr hb (0 + i * 4 + 0) 0) i32 = some (.int x) := by
    rw [Rd6 hb (by omega) (by omega), (kpH I5).1, show 0 + i * 4 + 0 = 4 * i by omega]; exact rx
  have ownH6 : m6.Own hb := Mem.Own.of_block_eq (E6 hb (by omega) (by omega) (kpH I5).2.1) (kpH I5).2.1
  obtain ⟨m7, hw7, v37, o7, n7, f7, a7⟩ := s36.store ax
  have st7 : P.step orc (St m6 k4 (F removeFn L4 2 5)) = St m7 k4 (F removeFn L4 2 6) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use (op_at v56 ownH6 rd6)) hw7)
  have I7 : Inv [] (fun _ => False) m m7 L4 := I6.local_ (fun b lt => o7 b (by omega)) (f7 I6.fresh) a7 (by omega)
  have v07 : Val m7 (F removeFn L4 2 6) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v05 (g4 0 (by decide)) (by rw [o7 _ (by omega), E6 _ (by omega) (by omega) v05.own])
  have v17 : Val m7 (F removeFn L4 2 6) 1 (N + 1) u64 (.int i) :=
    vmv v15 (g4 1 (by decide)) (by rw [o7 _ (by omega), E6 _ (by omega) (by omega) v15.own])
  -- `live 6`, `items_ + index` into it.
  obtain ⟨m8, R8, v68, I8, n8, E8, -, -⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L4) (b := 2)
    (i := 6) (x := 6) (b0 := N + 6) (ty := .ptr) (rv := .offset (.copy (.«at» 0 8 .ptr)) (.copy (.var 1)) 4)
    (v := .ptr hb (0 + i * 4) 0) I7 rfl
    (by rw [g4 6 (by decide), g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have ep := e pb (by omega) (by omega)
      obtain ⟨m'', op, ld⟩ := fld (vmv (L' := L4.set 6 m7.next) (b' := 2) (i' := 7) v07 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
        (Mem.Root.of_block_eq ep (kpE I7).2) (by rw [read_of_block_eq ep, (kpE I7).1]; exact ri)
      have rh := ld.root (Mem.Root.of_block_eq (e hb (by omega) (by omega)) (kpH I7).2.2)
      exact ⟨m'', rvalue_offset' op
        (val_lds (vmv v17 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) ld).int
        (offset_scaled i 4 rh.1 (by rw [rh.2.1]; omega)), ld⟩) rfl
  generalize hL5 : L4.set 6 m7.next = L5 at R8 v68 I8
  have g5 : ∀ y, y ≠ 6 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v08 : Val m8 (F removeFn L5 2 8) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v07 (g5 0 (by decide)) (E8 _ (by omega) (by omega) v07.own)
  have v18 : Val m8 (F removeFn L5 2 8) 1 (N + 1) u64 (.int i) :=
    vmv v17 (g5 1 (by decide)) (E8 _ (by omega) (by omega) v17.own)
  -- `live 7`, `items_ + index` into it.
  obtain ⟨m9, R9, v79, I9, n9, E9, -, -⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L5) (b := 2)
    (i := 8) (x := 7) (b0 := N + 7) (ty := .ptr) (rv := .offset (.copy (.«at» 0 8 .ptr)) (.copy (.var 1)) 4)
    (v := .ptr hb (0 + i * 4) 0) I8 rfl
    (by rw [g5 7 (by decide), g4 7 (by decide), g3 7 (by decide), g2 7 (by decide), g1 7 (by decide)];
        simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have ep := e pb (by omega) (by omega)
      obtain ⟨m'', op, ld⟩ := fld (vmv (L' := L5.set 7 m8.next) (b' := 2) (i' := 9) v08 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
        (Mem.Root.of_block_eq ep (kpE I8).2) (by rw [read_of_block_eq ep, (kpE I8).1]; exact ri)
      have rh := ld.root (Mem.Root.of_block_eq (e hb (by omega) (by omega)) (kpH I8).2.2)
      exact ⟨m'', rvalue_offset' op
        (val_lds (vmv v18 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) ld).int
        (offset_scaled i 4 rh.1 (by rw [rh.2.1]; omega)), ld⟩) rfl
  generalize hL6 : L5.set 7 m8.next = L6 at R9 v79 I9
  have g6 : ∀ y, y ≠ 7 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 8`, `local 7 + 1` into it.
  obtain ⟨m10, R10, v8a, I10, n10, E10, -, -⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L6) (b := 2)
    (i := 10) (x := 8) (b0 := N + 8) (ty := .ptr) (rv := .offset (.copy (.var 7)) (.const 1) 4)
    (v := .ptr hb (0 + i * 4 + 1 * 4) 0) I9 rfl
    (by rw [g6 8 (by decide), g5 8 (by decide), g4 8 (by decide), g3 8 (by decide), g2 8 (by decide),
        g1 8 (by decide)]; simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have rh := Mem.Root.of_block_eq (e hb (by omega) (by omega)) (kpH I9).2.2
      exact ⟨m', rvalue_offset' (vmv v79 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
        (int_const 1) (offset_scaled 1 4 rh.1 (by rw [rh.2.1]; omega)), Lds.refl _⟩) rfl
  generalize hL7 : L6.set 8 m9.next = L7 at R10 v8a I10
  have g7 : ∀ y, y ≠ 8 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have v0a : Val m10 (F removeFn L7 2 12) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v08 (by rw [g7 0 (by decide), g6 0 (by decide)])
      (by rw [E10 _ (by omega) (by omega) (Mem.Own.of_block_eq (E9 _ (by omega) (by omega) v08.own) v08.own),
        E9 _ (by omega) (by omega) v08.own])
  have v1a : Val m10 (F removeFn L7 2 12) 1 (N + 1) u64 (.int i) :=
    vmv v18 (by rw [g7 1 (by decide), g6 1 (by decide)])
      (by rw [E10 _ (by omega) (by omega) (Mem.Own.of_block_eq (E9 _ (by omega) (by omega) v18.own) v18.own),
        E9 _ (by omega) (by omega) v18.own])
  -- `live 9`, `size_ - index`; `live 10`, `* sizeof(int)`; `live 11`, `- sizeof(int)`.
  obtain ⟨m11, R11, v9b, I11, n11, E11, -, -⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L7) (b := 2)
    (i := 12) (x := 9) (b0 := N + 9) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.«at» 0 16 u64)) (.copy (.var 1)))
    (v := .int ((v.size - i : Nat) : Int)) I10 rfl
    (by rw [g7 9 (by decide), g6 9 (by decide), g5 9 (by decide), g4 9 (by decide), g3 9 (by decide),
        g2 9 (by decide), g1 9 (by decide)]; simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have ep := e pb (by omega) (by omega)
      obtain ⟨m'', op, ld⟩ := fld (vmv (L' := L7.set 9 m10.next) (b' := 2) (i' := 13) v0a (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
        (Mem.Root.of_block_eq ep (kpE I10).2) (by rw [read_of_block_eq ep, (kpE I10).1]; exact h.size)
      exact ⟨m'', rvalue_binop' (int_of_operand op)
        (val_lds (vmv v1a (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) ld).int
        (sub_eval (by omega) (by omega)), ld⟩) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  generalize hL8 : L7.set 9 m10.next = L8 at R11 v9b I11
  have g8 : ∀ y, y ≠ 9 → L8[y]? = L7[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m12, R12, v10c, I12, n12, E12, -, -⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L8)
    (b := 2) (i := 14) (x := 10) (b0 := N + 10) (ty := u64) (rv := .binop .mul ⟨64, false⟩ (.copy (.var 9)) (.const 4))
    (v := .int (((v.size - i) * 4 : Nat) : Int)) I11 rfl
    (by rw [g8 10 (by decide), g7 10 (by decide), g6 10 (by decide), g5 10 (by decide), g4 10 (by decide),
        g3 10 (by decide), g2 10 (by decide), g1 10 (by decide)]; simp [L0, N, removeFn]) rfl rfl
    (fun m' e => ⟨m', rvalue_binop' (vmv v9b (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (int_const 4) (mul_eval (a := v.size - i) (b := 4) (by omega) (by omega) (by omega)), Lds.refl _⟩)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  generalize hL9 : L8.set 10 m11.next = L9 at R12 v10c I12
  have g9 : ∀ y, y ≠ 10 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m13, R13, v11d, I13, n13, E13, -, -⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn) (L := L9)
    (b := 2) (i := 16) (x := 11) (b0 := N + 11) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.const 4))
    (v := .int (((v.size - i) * 4 - 4 : Nat) : Int)) I12 rfl
    (by rw [g9 11 (by decide), g8 11 (by decide), g7 11 (by decide), g6 11 (by decide), g5 11 (by decide),
        g4 11 (by decide), g3 11 (by decide), g2 11 (by decide), g1 11 (by decide)]; simp [L0, N, removeFn]) rfl rfl
    (fun m' e => ⟨m', rvalue_binop' (vmv v10c (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (int_const 4) (sub_eval (a := (v.size - i) * 4) (b := 4) (by omega) (by omega)), Lds.refl _⟩)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  generalize hL10 : L9.set 11 m12.next = L10 at R13 v11d I13
  have g10 : ∀ y, y ≠ 11 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  -- The locals the `memmove` reads, `this` and the value, at `m13`.
  have e8_13 : ∀ c, c ≠ N + 7 → c ≠ N + 8 → c ≠ N + 9 → c ≠ N + 10 → c ≠ N + 11 → c ≠ m8.next → c ≠ m9.next →
      c ≠ m10.next → c ≠ m11.next → c ≠ m12.next → m8.Own c → m13.blocks c = m8.blocks c :=
    fun c a1 a2 a3 a4 a5 b1 b2 b3 b4 b5 => own_trans (own_trans (own_trans (own_trans (E9 c a1 b1) (E10 c a2 b2))
      (E11 c a3 b3)) (E12 c a4 b4)) (E13 c a5 b5)
  have v6d : Val m13 (F removeFn L10 2 18) 6 m7.next .ptr (.ptr hb (0 + i * 4) 0) :=
    vmv v68 (by rw [g10 6 (by decide), g9 6 (by decide), g8 6 (by decide), g7 6 (by decide), g6 6 (by decide)])
      (e8_13 _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
        (by omega) v68.own)
  have v8d : Val m13 (F removeFn L10 2 18) 8 m9.next .ptr (.ptr hb (0 + i * 4 + 1 * 4) 0) :=
    vmv v8a (by rw [g10 8 (by decide), g9 8 (by decide), g8 8 (by decide)])
      (own_trans (own_trans (E11 _ (by omega) (by omega)) (E12 _ (by omega) (by omega))) (E13 _ (by omega) (by omega))
        v8a.own)
  have v0d : Val m13 (F removeFn L10 2 18) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v0a (by rw [g10 0 (by decide), g9 0 (by decide), g8 0 (by decide)])
      (own_trans (own_trans (E11 _ (by omega) (by omega)) (E12 _ (by omega) (by omega))) (E13 _ (by omega) (by omega))
        v0a.own)
  have v3d : Val m13 (F removeFn L10 2 18) 3 m1.next i32 (.int x) :=
    vmv v37 (by rw [g10 3 (by decide), g9 3 (by decide), g8 3 (by decide), g7 3 (by decide), g6 3 (by decide),
        g5 3 (by decide)])
      (by rw [e8_13 _ (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
        (by omega) (Mem.Own.of_block_eq (E8 _ (by omega) (by omega) v37.own) v37.own), E8 _ (by omega) (by omega) v37.own])
  -- `memmove(items_ + index, items_ + index + 1, (size_ - index) * sizeof(int) - sizeof(int))`.
  have rh13 := (kpH I13).2.2
  obtain ⟨m14, hmv, cp, kmv, fresh14, n14, -, oth14, own14⟩ := move_keeps (o := orc) (k := k4)
    (bd := hb) (od := 0 + i * 4) (bs := hb) (os := 0 + i * 4 + 1 * 4) (n := (v.size - i) * 4 - 4)
    (Mem.Root.canWrite rh13 _) (rh13.canRead _) (by rw [rh13.2.1]; omega) (by rw [rh13.2.1]; omega) I13.fresh
  have ev14 : m13.operands (F removeFn L10 2 18) [.copy (.var 6), .copy (.var 8), .copy (.var 11)] =
      .ok (m13, [.ptr hb (0 + i * 4) 0, .ptr hb (0 + i * 4 + 1 * 4) 0, .int (((v.size - i) * 4 - 4 : Nat) : Int)]) :=
    operands_cons v6d.operand (operands_cons v8d.operand (operands_cons v11d.operand operands_nil))
  have st14 : P.step orc (St m13 k4 (F removeFn L10 2 18)) =
      { mem := m14, made := k4, stack := [F removeFn L10 2 18], status := .ret (some (.ptr hb (0 + i * 4) 0)) } :=
    step_extern rfl nmm rfl ev14 hmv
  have st15 : P.step orc
      { mem := m14, made := k4, stack := [F removeFn L10 2 18], status := .ret (some (.ptr hb (0 + i * 4) 0)) } =
      St m14 k4 (F removeFn L10 2 19) := step_resume rfl
  let rsR : List (Value × Nat) := [(.ptr pb (off + 16) 0, 8)]
  have I14 : Inv rsR (VecInt.Owns m pb off) m m14 L10 :=
    (I13.weaken (by simp) fun _ h => h.elim).call (KeepsOut.of_keeps_in kmv fun qb _ _ e => by cases e; exact ri)
      (fun b le => fresh14 b (by rw [n14]; exact le)) fresh14 (Nat.le_of_eq n14.symm)
  -- `--size_`.
  have v0e : Val m14 (F removeFn L10 2 19) 0 (N + 0) .ptr (.ptr pb off 0) :=
    (v0d.of_keeps kmv (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have root14 : m14.Root pb n := kmv.root pb n (by omega) (kpE I13).2
  have rs14 : m14.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
    rw [kmv.read pb _ 0 u64 (by omega) (outside_ptr 8 rfl (Or.inl (Ne.symm hne))), (kpE I13).1]; exact h.size
  obtain ⟨m14', op14, ld14⟩ := fld v0e root14 rs14
  obtain ⟨m15, hw15, hs15, rd15, -, n15, o15⟩ := field_store (k := 16) (ty := u64)
    (v := .int ((v.size - 1 : Nat) : Int)) (val_lds v0e ld14) (ld14.root root14) (by simp [u64_width]; omega)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have st16 : P.step orc (St m14 k4 (F removeFn L10 2 19)) = St m15 k4 (F removeFn L10 2 20) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' (int_of_operand op14) (int_const 1)
      (sub_eval (b := 1) (by omega) (by omega))) hw15)
  have I15 : Inv rsR (VecInt.Owns m pb off) m m15 L10 :=
    (ld14.inv I14).store (p := .ptr pb (off + 16) 0) (n := 8) hs15 (by simp [rsR])
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
  have n15' : m15.next = m14.next := by rw [n15, ld14.next]
  have v0f : Val m15 (F removeFn L10 2 20) 0 (N + 0) .ptr (.ptr pb off 0) :=
    vmv v0e rfl (by rw [o15 _ (by omega), ld14.own_eq v0e.own])
  have ri15 : m15.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) := by
    rw [I15.keeps.read pb _ 0 .ptr plt npb (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)]; exact ri
  have rootP15 : m15.Root pb n := I15.keeps.root pb n plt npb root
  have rootH15 : m15.Root hb (4 * v.raw.cap) :=
    Mem.Root.of_block_eq (o15 hb hne) (ld14.root (kmv.root hb _ (by omega) rh13))
  -- `live 12`, `items_ + size_` into it.
  obtain ⟨m16, R16, v12g, I16, n16, E16, Rt16, Rd16⟩ := live_ld (P := P) (o := orc) (k := k4) (fn := removeFn)
    (L := L10) (b := 2) (i := 20) (x := 12) (b0 := N + 12) (ty := .ptr)
    (rv := .offset (.copy (.«at» 0 8 .ptr)) (.copy (.«at» 0 16 u64)) 4)
    (v := .ptr hb (0 + (v.size - 1) * 4) 0) I15 rfl
    (by rw [g10 12 (by decide), g9 12 (by decide), g8 12 (by decide), g7 12 (by decide), g6 12 (by decide),
        g5 12 (by decide), g4 12 (by decide), g3 12 (by decide), g2 12 (by decide), g1 12 (by decide)];
        simp [L0, N, removeFn]) rfl rfl
    (fun m' e => by
      have ep := e pb (by omega) (by omega)
      have v0' := vmv (L' := L10.set 12 m15.next) (b' := 2) (i' := 21) v0f (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have rp := Mem.Root.of_block_eq ep rootP15
      obtain ⟨ma, op1, ld1⟩ := fld v0' rp (by rw [read_of_block_eq ep]; exact ri15)
      obtain ⟨mb, op2, ld2⟩ := fld (val_lds v0' ld1) (ld1.root rp) (by rw [ld1.read, read_of_block_eq ep]; exact rd15)
      have rh := (ld1.trans ld2).root (Mem.Root.of_block_eq (e hb (by omega) (by omega)) rootH15)
      exact ⟨mb, rvalue_offset' op1 (int_of_operand op2)
        (offset_scaled (v.size - 1) 4 rh.1 (by rw [rh.2.1]; omega)), ld1.trans ld2⟩) rfl
  generalize hL11 : L10.set 12 m15.next = L11 at R16 v12g I16
  have g11 : ∀ y, y ≠ 12 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  -- `std::destroy_at(items_ + size_)`: the last slot holds its value still.
  have rootH16 : m16.Root hb (4 * v.raw.cap) := Rt16 hb (by omega) (by omega) _ rootH15
  obtain ⟨z, -, rz, -⟩ := slotH (v.size - 1) (by omega)
  have rd16 : m16.read (.ptr hb (0 + (v.size - 1) * 4) 0) i32 = some (.int z) := by
    rw [Rd16 hb (by omega) (by omega), read_of_block_eq (o15 hb hne), ld14.read,
      kmv.read hb _ 0 i32 (by omega) (outside_ptr 4 rfl (by omega)), (kpH I13).1,
      show 0 + (v.size - 1) * 4 = 4 * (v.size - 1) by omega]
    exact rz
  obtain ⟨n17, r17, m17, hp17, ha17⟩ := call_rule (o := orc) (s := St m16 k4 (F removeFn L11 2 22)) (dest := none)
    (destroy_at_correct P found_dd (.ptr hb (0 + (v.size - 1) * 4) 0)) rfl rfl rfl
    (operands_cons v12g.operand operands_nil) found_d ⟨I16.fresh, rfl, Mem.Root.canWrite rootH16 _, _, rd16⟩
  cases r17 with
  | trap => exact hp17.elim
  | unwind _ => exact hp17.elim
  | ret rv17 =>
  obtain ⟨-, -, W⟩ := hp17
  replace W : Writes m16 m17 (.ptr hb (0 + (v.size - 1) * 4) 0) 4 := W
  obtain ⟨k17, hs17⟩ := ha17.ret_ex
  have R17 : Reach P orc (St m16 k4 (F removeFn L11 2 22))
      { mem := m17, made := k17, stack := [F removeFn L11 2 22], status := .ret rv17 } := ⟨n17, hs17⟩
  have I17 : Inv rsR (VecInt.Owns m pb off) m m17 L11 :=
    I16.call (KeepsOut.of_keeps_in W.keeps fun qb _ _ e => by cases e; exact ri) W.dead W.fresh W.next
  have st18 : P.step orc { mem := m17, made := k17, stack := [F removeFn L11 2 22], status := .ret rv17 } =
      St m17 k17 (F removeFn L11 2 23) := step_resume rfl
  -- `return removed`.
  have v3e : Val m16 (F removeFn L11 2 22) 3 m1.next i32 (.int x) := by
    have v3a : Val m14 (F removeFn L10 2 19) 3 m1.next i32 (.int x) := vmv v3d rfl (oth14 _ (by omega) (by omega))
    have v3b : Val m15 (F removeFn L10 2 20) 3 m1.next i32 (.int x) :=
      vmv v3a rfl (by rw [o15 _ (by omega), ld14.own_eq v3a.own])
    exact vmv v3b (g11 3 (by decide)) (E16 _ (by omega) (by omega) v3b.own)
  have v3f : Val m17 (F removeFn L11 2 23) 3 m1.next i32 (.int x) :=
    (v3e.of_keeps W.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have stR : P.step orc (St m17 k17 (F removeFn L11 2 23)) =
      { mem := m17.release (F removeFn L11 2 23), made := k17, stack := [], status := .ret (some (.int x)) } :=
    step_ret' rfl v3f.operand
  refine (((((((((((((((R1.step st2').trans R5).trans R6).step st7).trans R8).trans R9).trans R10).trans R11).trans
    R12).trans R13).step st14).step st15).step st16).trans R16).trans R17 |>.step st18 |>.step stR).done
    (r := .ret (some (.int x))) ⟨rfl, rfl⟩ ?_
  -- The memory it returns.
  obtain ⟨KF, freshF, deadF, nextF⟩ := I17.release (fr := F removeFn L11 2 23) rfl
  have eF : ∀ c, c < N → (m17.release (F removeFn L11 2 23)).blocks c = m17.blocks c :=
    fun c lt => release_low I17.above lt
  obtain ⟨v', x', hrm, hrep', hx'⟩ := (TbcDs.Vec.remove_rep h.rep i).1 (by rw [← h.rep.1]; exact lt)
  have xx : x' = x := by rw [hx] at hx'; cases hx'; rfl
  subst x'
  obtain ⟨hcap, hsz⟩ := remove_shape h.rep hrm
  have hlen : (l.eraseIdx i).length = v.size - 1 := by rw [← hrep'.1, hsz]
  have outR : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o → ∀ r ∈ rsR, Outside r.1 r.2 pb (off + o) ty :=
    fun o ty ho => outs_cons (outside_ptr _ rfl (by omega)) outs_nil
  have kr : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o →
      (m17.release (F removeFn L11 2 23)).read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty :=
    fun o ty ho => KF.read pb _ 0 ty plt npb (outR o ty ho)
  have rH : ∀ j y, (l.eraseIdx i)[j]? = some y →
      (m17.release (F removeFn L11 2 23)).read (.ptr hb (4 * j) 0) i32 = some (.int y) ∧ i32.admits (.int y) = true := by
    intro j y hj
    have jl : j < v.size - 1 := by
      rcases Nat.lt_or_ge j (v.size - 1) with hc | hc
      · exact hc
      · rw [List.getElem?_eq_none (by omega)] at hj
        cases hj
    have pre : (m17.release (F removeFn L11 2 23)).read (.ptr hb (4 * j) 0) i32 = m14.read (.ptr hb (4 * j) 0) i32 := by
      rw [read_of_block_eq (eF hb hlt), W.keeps.read hb _ 0 i32 (by omega) (outside_ptr 4 rfl (by omega)),
        Rd16 hb (by omega) (by omega), read_of_block_eq (o15 hb hne), ld14.read]
    rw [List.getElem?_eraseIdx] at hj
    split at hj
    · obtain ⟨y', hy', ry, ay⟩ := slotH j (by omega)
      rw [hy'] at hj; cases hj
      refine ⟨?_, ay⟩
      rw [pre, kmv.read hb _ 0 i32 (by omega) (outside_ptr 4 rfl (by omega)), (kpH I13).1]; exact ry
    · obtain ⟨y', hy', ry, ay⟩ := slotH (j + 1) (by omega)
      rw [hy'] at hj; cases hj
      refine ⟨?_, ay⟩
      rw [pre, show 4 * j = 0 + i * 4 + 4 * (j - i) by omega, cp (4 * (j - i)) i32 0 (by simp [MemTy.width]; omega),
        (kpH I13).1, show 0 + i * 4 + 1 * 4 + 4 * (j - i) = 4 * (j + 1) by omega]
      exact ry
  have own13 := (kpH I13).2.1
  have own14' : m14'.Own hb := Mem.Own.of_block_eq (ld14.own_eq (own14 hb own13)) (own14 hb own13)
  have own15 : m15.Own hb := Mem.Own.of_block_eq (o15 hb hne) own14'
  have own16 : m16.Own hb := Mem.Own.of_block_eq (E16 hb (by omega) (by omega) own15) own15
  have ownF : (m17.release (F removeFn L11 2 23)).Own hb :=
    Mem.Own.of_block_eq (eF hb hlt) (W.keeps.own hb (by omega) own16)
  have rootF : (m17.release (F removeFn L11 2 23)).Root hb (4 * v.raw.cap) :=
    Mem.Root.of_block_eq (eF hb hlt) (W.keeps.root hb _ (by omega) rootH16)
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨v', x, hrm, rfl, hx, ⟨hrep', ⟨n, KF.root pb n plt npb root, fits⟩,
    ⟨q, by have := kr 0 .ptr (by simp [ptr_width]); simp only [Nat.add_zero] at this; rw [this]; exact rq, aq⟩,
    ⟨.ptr hb 0 0, by rw [kr 8 .ptr (by simp [ptr_width])]; exact ri, Or.inr ⟨hb, rfl, hne,
      ⟨ownF, by rw [KF.kind hb hlt]; exact ha.heap, by rw [rootF.2.1, hcap],
        fun j y _ hy => by rw [hrep'.2.2 j] at hy; exact rH j y hy⟩⟩⟩, ?_,
    by rw [kr 24 u64 (by simp [u64_width]), hcap]; exact h.cap, by rw [hcap]; exact h.bound⟩,
    fun hb' o => ?_, KF, freshF, deadF, nextF⟩
  · rw [hsz, read_of_block_eq (eF pb plt), W.keeps.read pb _ 0 u64 (by omega) (outside_ptr 8 rfl (Or.inl (Ne.symm hne))),
      Rd16 pb (by omega) (by omega)]
    exact rd15
  · unfold VecInt.Owns at o ⊢
    rw [kr 8 .ptr (by simp [ptr_width])]; exact o

/-- The lowered program defines neither `memmove` nor the callees' names otherwise. -/
theorem program_finds_remove :
    program.find "memmove" = none ∧ program.find rawFn.name = some rawFn ∧
      program.find destroy_atFn.name = some destroy_atFn ∧ program.find __destroy_atFn.name = some __destroy_atFn := by
  decide +kernel

theorem remove_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) :
    Triple program removeFn (IndexPre pb off v l i) (RemovePost pb off v l i) :=
  have h := program_finds_remove
  remove_correct program h.1 h.2.1 h.2.2.1 h.2.2.2 pb off v l i

end TbcHeap.Lowered.MoveClone
