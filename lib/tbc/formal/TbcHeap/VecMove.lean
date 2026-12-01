import TbcHeap.VecExtend
import TbcHeap.VecEdit
import TbcDs.VecMove

/-!
# `Vec<int>::operator=(Vec&&)`, against `TbcDs.Vec.moveAssign`

The move assignment (`operator_Fn_6`) has three paths. Self-assignment returns at once and only loads. With
the same allocator, `release()` frees the target's storage and three `std::exchange`s move the source's
`items_`, `size_` and `capacity_` into it, leaving the source empty. With another allocator, `clear()`
empties the target, `reserve(other.size_)` makes room, which may allocate and throw, a loop
`std::construct_at`s each of the source's values into the same slot, `size_ = other.size_`, and
`other.release()` frees the source's storage.

The triples of `clear()` and `std::exchange<unsigned long, int>` are `VecEdit.lean`'s; `release()`'s is
`VecInt.release_correct`, which states the fields it leaves (`other` must be read back empty at the end). The
loop runs by induction on the values left (`loop_run`), each turn keeping `LoopAt`. The callees' triples are
composed through `call_rule`; `move_program` instantiates them over the lowered program.
-/

namespace TbcHeap.Lowered.VecMove

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.VecInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits ptr_width Mem.Root.canWrite XchgPre XchgPost exchange_correct)
open TbcHeap.Lowered.OptionInt (i32_width bool_width ConstructPre ConstructPost construct_at_correct)
open TbcHeap.Lowered.VecExtend
open TbcHeap.Lowered.VecEdit (exchange64_correct clear_correct heapArr_sub)
open TbcHeap.Lowered.StringInt (load_shape)
open TbcHeap.Flow

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `operator=(Vec&&)` -/


/-- `memory_` of the `Vec` at `off` of `pb` points inside a live block, at `ab`, `ao`: an allocator is an
object, so `==` of two is defined. -/
def AllocAt (m : Mem) (pb off ab ao : Nat) : Prop :=
  ∃ t, m.read (.ptr pb off 0) .ptr = some (.ptr ab ao t) ∧ (m.blocks ab).alive = true ∧ ao < (m.blocks ab).size

/-- Two `Vec`s apart, as two objects are: their 32 bytes do not overlap, neither's storage is the other's
block, and each owns its storage. -/
def Apart2 (m : Mem) (pb off qb qoff : Nat) : Prop :=
  (pb ≠ qb ∨ off + 32 ≤ qoff ∨ qoff + 32 ≤ off) ∧ (∀ hb, Owns m pb off hb → hb ≠ qb) ∧
    (∀ hb, Owns m qb qoff hb → hb ≠ pb) ∧ ∀ hb hb', Owns m pb off hb → Owns m qb qoff hb' → hb ≠ hb'

/-- What `operator=(Vec&&)` needs: a fresh memory; `this` and `other` designating `Vec`s, whose allocators,
at `ab`, `ao` and `ab'`, `ao'`, are objects; and either the same `Vec`, or two apart. -/
def MovePre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (qb qoff : Nat) (w : TbcDs.Vec Int) (l' : List Int)
    (ab ao ab' ao' : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .ptr qb qoff 0] ∧ VecAt m pb off v l ∧ VecAt m qb qoff w l' ∧
    AllocAt m pb off ab ao ∧ AllocAt m qb qoff ab' ao' ∧ ((pb = qb ∧ off = qoff) ∨ Apart2 m pb off qb qoff)

/-- On a return, `this`. Assigned to itself it only loaded. Otherwise `this` is modeled by what
`Vec.moveAssign` gives with the same allocator or another, holding `other`'s list, and `other` is empty,
with no storage; their allocators are as they were; nothing else below the call changed but their 32 bytes
and the storage they owned. With the same allocator, `this`'s storage is freed, it owns `other`'s storage
and nothing is allocated. With another, `other`'s storage is freed; with room `this` keeps its storage and
nothing is allocated; without, its old storage is freed and its new one, a block from `m.next` on, is the
only one alive from there. Only with another allocator and no room does it unwind, `reserve`'s exception
on `malloc`'s null or a count past the maximum, with `this` cleared in its storage and `other` as it was,
nothing below the call changed but `this`'s `size_`, nothing allocated. `TbcDs`'s `moveAssign` cannot fail, so that half is new specification. It never traps. -/
def MovePost (pb off : Nat) (v : TbcDs.Vec Int) (_ : List Int) (qb qoff : Nat) (w : TbcDs.Vec Int) (l' : List Int)
    (ab ao ab' ao' : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => r = .ptr pb off 0 ∧ m'.Fresh ∧ m.next ≤ m'.next ∧
      ((pb = qb ∧ off = qoff ∧ Loads m m') ∨
       (¬(pb = qb ∧ off = qoff) ∧ ∃ v', v.moveAssign (decide (ab = ab' ∧ ao = ao')) w = .ok (v', TbcDs.Vec.empty) ∧
        VecAt m' pb off v' l' ∧ VecAt m' qb qoff emptyVec [] ∧
        m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
        m'.read (.ptr qb qoff 0) .ptr = m.read (.ptr qb qoff 0) .ptr ∧
        KeepsOut m.next m m' [(.ptr pb off 0, 32), (.ptr qb qoff 0, 32)] (fun b => Owns m pb off b ∨ Owns m qb qoff b) ∧
        (ab = ab' ∧ ao = ao' → (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
          (∀ hb, Owns m' pb off hb ↔ Owns m qb qoff hb) ∧ m'.DeadFrom m.next) ∧
        (¬(ab = ab' ∧ ao = ao') → (∀ hb, Owns m qb qoff hb → (m'.blocks hb).alive = false) ∧
          (w.size ≤ v.raw.cap → (∀ hb, Owns m' pb off hb ↔ Owns m pb off hb) ∧ m'.DeadFrom m.next) ∧
          (v.raw.cap < w.size → (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
            (∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧
            ∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b))))
  | .unwind e, m' => ¬(pb = qb ∧ off = qoff) ∧ ¬(ab = ab' ∧ ao = ao') ∧ v.raw.cap < w.size ∧
      ((e = "std::bad_alloc" ∧ w.size ≤ maxCount) ∨ (e = "std::bad_array_new_length" ∧ maxCount < w.size)) ∧
      (∃ v0, v.truncate 0 = .ok v0 ∧ VecAt m' pb off v0 []) ∧ VecAt m' qb qoff w l' ∧
      KeepsOut m.next m m' [(.ptr pb (off + 16) 0, 8)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧
      m.next ≤ m'.next
  | _, _ => False

section Kit

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {H L : List Nat} {b i x : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

/-- `x := g(args)`, a callee that returns `U` and writes only the `n` bytes at `p`, within an object of `rs`. -/
theorem hcallW {ty : MemTy} {g : String} {f : Func} {args : List Operand} {vs : List Value} {U : Value} {bx : Nat}
    {p : Value} {n : Nat} {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m (H ++ L)) (S : Slot m (F fn L b i) x bx ty) (hbx : m0.next ≤ bx) (bxlt : bx < m.next)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args))
    (ev : m.operands (F fn L b i) args = .ok (m, vs)) (found : P.find g = some f) (spec : Triple P f pre post)
    (hpre : pre m vs) (hpost : ∀ r m', post m vs r m' → r = .ret (some U) ∧ Writes m m' p n)
    (win : ∃ r' ∈ rs, Within p n r'.1 r'.2) (adm : ty.admits U = true) :
    ∃ m2 m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ Inv rs own m0 m' (H ++ L) ∧
      Val m' (F fn L b (i + 1)) x bx ty U ∧ Writes m m2 p n ∧ post m vs (.ret (some U)) m2 ∧ m'.next = m2.next ∧
      ∀ c, c ≠ bx → m'.blocks c = m2.blocks c := by
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, wr⟩ := hpost _ _ hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (S.of_keeps wr.keeps bxlt).store adm
  have I2 := I.call ((KeepsOut.of_keeps (rs := [(p, n)]) (own := own) wr.keeps ⟨n, by simp, Nat.le_refl _⟩).weaken'
    (fun r hr => by simp only [List.mem_singleton] at hr; subst hr; exact Or.inl win) fun _ h => h) wr.dead wr.fresh
    wr.next
  have hn := I.next
  have wn := wr.next
  exact ⟨m2, m3, k2, (show Reach P o _ _ from ⟨n2, hs2⟩).step (step_resume_some hs hw),
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (by omega), v3.next, wr, hp2, n3, o3⟩

/-- `x := g(args)`, a callee that returns `U` and only loads, its arguments loaded from `m` to `m1`. -/
theorem hcallL {ty : MemTy} {g : String} {f : Func} {args : List Operand} {vs : List Value} {U : Value} {bx : Nat}
    {m1 : Mem} {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I1 : Inv rs own m0 m1 (H ++ L)) (S1 : Slot m1 (F fn L b i) x bx ty) (hbx : m0.next ≤ bx) (bxlt : bx < m1.next)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args))
    (ev : m.operands (F fn L b i) args = .ok (m1, vs)) (found : P.find g = some f) (spec : Triple P f pre post)
    (hpre : pre m1 vs) (hpost : ∀ r m', post m1 vs r m' → r = .ret (some U) ∧ Loads m1 m') (adm : ty.admits U = true) :
    ∃ m2 m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ Inv rs own m0 m' (H ++ L) ∧
      Val m' (F fn L b (i + 1)) x bx ty U ∧ KeepsAll m1.next m1 m2 ∧ m1.next ≤ m2.next ∧ m'.next = m2.next ∧
      ∀ c, c ≠ bx → m'.blocks c = m2.blocks c := by
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, ld⟩ := hpost _ _ hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have K := loads_all ld
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (S1.of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False) K)
    bxlt id).store adm
  have I2 := I1.loadsP ld
  have hn := I1.next
  exact ⟨m2, m3, k2, (show Reach P o _ _ from ⟨n2, hs2⟩).step (step_resume_some hs hw),
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (by omega), v3.next, K, ld.next, n3, o3⟩

end Kit

/-- A `Vec` that a call's `KeepsOut` left alone: its 32 bytes and its storage. -/
theorem VecAt.of_keepsOut {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {pb off : Nat}
    {v : TbcDs.Vec Int} {l : List Int} (h : VecAt m pb off v l) (k : KeepsOut N m m' rs own) (lt : pb < N)
    (np : ¬own pb) (out : ∀ o ty, o + ty.width ≤ 32 → ∀ r ∈ rs, Outside r.1 r.2 pb (off + o) ty)
    (st : ∀ hb, Owns m pb off hb → hb < N ∧ ¬own hb ∧ ∀ r ∈ rs, Apart r.1 hb) : VecAt m' pb off v l :=
  h.of_reads (fun o ty hw => k.read pb _ 0 ty lt np (out o ty hw)) (fun n r => k.root pb n lt np r)
    fun hb ow _ ha => ha.of_keepsOut k (st hb ow).1 (st hb ow).2.1 (st hb ow).2.2

/-- The context the two paths of a move between two `Vec`s start from, at block `b` of the frame. -/
structure MvCtx (P : Program) (m M : Mem) (L : List Nat) (b : Nat) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int)
    (qb qoff : Nat) (w : TbcDs.Vec Int) (l' : List Int) : Prop where
  fresh : m.Fresh
  h : VecAt m pb off v l
  h' : VecAt m qb qoff w l'
  apart : Apart2 m pb off qb qoff
  inv : Inv [] (fun _ => False) m M L
  v0 : Val M (F operator_Fn_6 L b 0) 0 m.next .ptr (.ptr pb off 0)
  v1 : Val M (F operator_Fn_6 L b 0) 1 (m.next + 1) .ptr (.ptr qb qoff 0)
  lk : ∀ y, 4 ≤ y → y < 19 → L[y]? = some (m.next + y)
  hM : m.next + 19 ≤ M.next

set_option maxHeartbeats 16000000 in
/-- The same allocator: `release()`, then `items_`, `size_` and `capacity_` taken by `std::exchange`. -/
theorem mv_same (P : Program) (nfr : P.find "free" = none)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_re : P.find releaseFn.name = some releaseFn) (found_x : P.find exchangeFn.name = some exchangeFn)
    (found_xx : P.find __exchangeFn.name = some __exchangeFn) (found_x2 : P.find exchangeFn_2.name = some exchangeFn_2)
    (found_xx2 : P.find __exchangeFn_2.name = some __exchangeFn_2)
    {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int}
    {ab ao ab' ao' : Nat} {m M : Mem} {L : List Nat} {o : Oracle} {k : Nat} {vs : List Value}
    (C : MvCtx P m M L 3 pb off v l qb qoff w l') (self : ¬(pb = qb ∧ off = qoff)) (same : ab = ab' ∧ ao = ao') :
    Fin P o (St M k (F operator_Fn_6 L 3 0)) (fun r m' => MovePost pb off v l qb qoff w l' ab ao ab' ao' m vs r m' ∧
      (w.size ≤ maxCount → Granted o r)) := by
  obtain ⟨fresh, h, h', apart, I, v0, v1, lk, hM⟩ := C
  have plt := h.lt fresh
  have qlt := h'.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨nr', root', fits'⟩ := h'.root
  obtain ⟨q0', rq0', aq0'⟩ := h'.memory
  obtain ⟨it', ri', hi'⟩ := h'.items
  obtain ⟨sle', clt'⟩ := h'.size_lt
  have hn := I.next
  have nqb : ¬Owns m pb off qb := fun ow => apart.2.1 qb ow rfl
  have npb : ¬Owns m pb off pb := fun ow => (h.owns_ne ow).1 rfl
  -- Cells of one `Vec` and the other's: apart.
  have outQ : ∀ (X Y n : Nat) (ty : MemTy), X + ty.width ≤ 32 → Y + n ≤ 32 →
      Outside (.ptr qb (qoff + Y) 0) n pb (off + X) ty := fun X Y n ty h1 h2 _ _ _ e => by
    cases e; rcases apart.1 with h3 | h3 | h3
    · exact Or.inl h3
    · right; left; omega
    · right; right; omega
  have outP : ∀ (X Y n : Nat) (ty : MemTy), X + ty.width ≤ 32 → Y + n ≤ 32 →
      Outside (.ptr pb (off + Y) 0) n qb (qoff + X) ty := fun X Y n ty h1 h2 _ _ _ e => by
    cases e; rcases apart.1 with h3 | h3 | h3
    · exact Or.inl (Ne.symm h3)
    · right; right; omega
    · right; left; omega
  -- `release()`.
  have VM : VecAt M pb off v l := h.of_keepsAll I.keeps.all fresh
  obtain ⟨n1, r1, M1, hp1, ha1⟩ := call_rule (o := o) (s := St M k (F operator_Fn_6 L 3 0)) (dest := none)
    (release_correct P nfr found_f2 found_d pb off v l) rfl rfl rfl
    (by simp only [Mem.operands, v0.operand, Res.ok_bind, Res.pure_eq]) found_re ⟨I.fresh, rfl, VM⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv1 =>
  cases rv1 with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  obtain ⟨⟨dr, hdrop⟩, -, mem1, -, -, -, KO1, freed1, fresh1, dead1, next1⟩ := hp1
  have ownsMm : ∀ hb, Owns M pb off hb ↔ Owns m pb off hb := fun hb => by
    unfold Owns; rw [I.keeps.read pb _ 0 .ptr plt id (by simp)]
  have I1 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m M1 ([] ++ L) :=
    (I.weaken (by simp) (by simp)).call (KO1.weaken (by simp) fun b o => (ownsMm b).1 o) dead1 fresh1 next1
  have stR1 : P.step o { mem := M1, made := k1, stack := [F operator_Fn_6 L 3 0], status := .ret none } =
      St M1 k1 (F operator_Fn_6 L 3 1) := step_resume rfl
  have apL : ∀ c, c ≠ pb → ∀ r ∈ [(Value.ptr pb off 0, 32)], Apart r.1 c := fun c ne r hr => by
    simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact ne
  have mv1 : ∀ (y c : Nat) (ty : MemTy) (u : Value), Val M (F operator_Fn_6 L 3 0) y c ty u → m.next ≤ c → c < M.next →
      Val M1 (F operator_Fn_6 L 3 1) y c ty u := fun y c ty u hv le lt =>
    (hv.of_keepsOut KO1 lt (fun ow => by
      have := (h.owns_ne ((ownsMm c).1 ow)).2.lt fresh; omega) (apL c (by omega))).retarget rfl rfl
  -- `live 4`, `&other.items_` into it; `live 5`, `nullptr` into it; `live 6`.
  obtain ⟨m2, st2, sl4, I2, n2, e2⟩ := hlive (P := P) (o := o) (k := k1) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 1) (x := 4) (ty := .ptr) I1 rfl (lk 4 (by decide) (by decide)) rfl
  generalize hL2 : L.set 4 M1.next = L2 at st2 sl4 I2
  have g2 : ∀ y, y ≠ 4 → L2[y]? = L[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v12 : Val m2 (F operator_Fn_6 L2 3 2) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv (mv1 _ _ _ _ v1 (by omega) (by omega)) (g2 1 (by decide)) (e2 _ (by omega) (by omega))
  have rootQ : ∀ (mm : Mem) (rs : List (Value × Nat)) (LL : List Nat), Inv rs (Owns m pb off) m mm LL → mm.Root qb nr' :=
    fun mm rs LL I => I.keeps.root qb nr' qlt nqb root'
  have rootP : ∀ (mm : Mem) (rs : List (Value × Nat)) (LL : List Nat), Inv rs (Owns m pb off) m mm LL → mm.Root pb nr :=
    fun mm rs LL I => I.keeps.root pb nr plt npb root
  obtain ⟨m3, st3, I3, v4, n3, o3⟩ := hassign (P := P) (o := o) (k := k1) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 2) (x := 4) (ty := .ptr) (m := m2) I2 sl4 (by omega) rfl
    (rvalue_offset' v12.operand (int_const 8) (by
      simpa using offset_in (m := m2) (t := 0) (off := qoff) 8 (rootQ _ _ _ I2).1 (by rw [(rootQ _ _ _ I2).2.1]; omega)))
    rfl
  obtain ⟨m4, st4, sl5, I4, n4, e4⟩ := hlive (P := P) (o := o) (k := k1) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 3) (x := 5) (ty := .ptr) I3 rfl (by rw [g2 5 (by decide)]; exact lk 5 (by decide) (by decide)) rfl
  generalize hL4 : L2.set 5 m3.next = L4 at st4 sl5 I4
  have g4 : ∀ y, y ≠ 5 → L4[y]? = L2[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m5, st5, I5, v5, n5, o5⟩ := hassign (P := P) (o := o) (k := k1) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 4) (x := 5) (ty := .ptr) (m := m4) I4 sl5 (by omega) rfl (rvalue_use operand_null) rfl
  obtain ⟨m6a, st6a, sl6, I6a, n6a, e6a⟩ := hlive (P := P) (o := o) (k := k1) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 5) (x := 6) (ty := .ptr) I5 rfl (by rw [g4 6 (by decide), g2 6 (by decide)]; exact lk 6 (by decide) (by decide))
    rfl
  generalize hL6 : L4.set 6 m5.next = L6 at st6a sl6 I6a
  have g6 : ∀ y, y ≠ 6 → L6[y]? = L4[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have segA : ∀ c, c < M1.next → c ≠ m.next + 4 → c ≠ m.next + 5 → c ≠ m.next + 6 → m6a.blocks c = M1.blocks c :=
    fun c lt c4 c5 c6 => by
    rw [e6a _ (by omega) (by omega), o5 _ (by omega), e4 _ (by omega) (by omega), o3 _ (by omega),
      e2 _ (by omega) (by omega)]
  -- `std::exchange(other.items_, nullptr)` into local 6.
  have lenL : 18 < L.length := by
    rcases List.getElem?_eq_some_iff.1 (lk 18 (by decide) (by decide)) with ⟨h, -⟩; exact h
  have l65 : L6[5]? = some m3.next := by
    rw [g6 5 (by decide), ← hL4]; exact List.getElem?_set_self (by rw [← hL2, List.length_set]; omega)
  have v46 : Val m6a (F operator_Fn_6 L6 3 6) 4 M1.next .ptr (.ptr qb (qoff + 8) 0) :=
    vmv (vmv (b' := 3) (i' := 4) (vmv (b' := 3) (i' := 3) v4 (g4 4 (by decide)) (e4 _ (by omega) (by omega))) rfl
      (o5 _ (by omega))) (g6 4 (by decide)) (e6a _ (by omega) (by omega))
  have v56 : Val m6a (F operator_Fn_6 L6 3 6) 5 m3.next .ptr .null :=
    vmv v5 (g6 5 (by decide)) (e6a _ (by omega) (by omega))
  have ri6 : m6a.read (.ptr qb (qoff + 8) 0) .ptr = some it' := by
    rw [I6a.keeps.read qb _ 0 .ptr qlt nqb (fun r hr => by
      simp only [List.mem_singleton] at hr; subst hr; exact outP 8 0 32 .ptr (by simp [ptr_width]) (by decide))]
    exact ri'
  have adit' : MemTy.ptr.admits it' = true := by rcases hi' with ⟨rfl, -⟩ | ⟨hb, rfl, -⟩ <;> rfl
  obtain ⟨m6', m6, k6, R6, I6, v6, wr6, ⟨-, rd6, -⟩, n6, o6⟩ := hcallW (P := P) (o := o) (k := k1) (fn := operator_Fn_6) (H := [])
    (rs := [(.ptr pb off 0, 32), (.ptr qb (qoff + 8) 0, 8)]) (b := 3) (i := 6) (x := 6) (ty := .ptr) (f := exchangeFn)
    (U := it') (vs := [.ptr qb (qoff + 8) 0, .ptr m3.next 0 0]) (p := .ptr qb (qoff + 8) 0) (n := 8)
    (I6a.weaken (by simp) fun _ h => h) sl6 (by omega) (by omega) rfl
    (by
      have ha : m6a.operand (F operator_Fn_6 L6 3 6) (.addr 5) = .ok (m6a, .ptr m3.next 0 0) := by
        simp only [Mem.operand, l65]; rfl
      simp only [Mem.operands, v46.operand, ha, Res.ok_bind, Res.pure_eq]) found_x
    (exchange_correct P found_xx (.ptr qb (qoff + 8) 0) it' (.ptr m3.next 0 0))
    ⟨I6a.fresh, rfl, ⟨qb, qoff + 8, nr', rfl, rootQ _ _ _ I6a, by omega⟩, ri6, adit', rfl⟩
    (fun r m' hp => by
      rcases r with ((_ | u) | _ | _)
      · obtain ⟨e, -, -⟩ := hp; cases e
      · obtain ⟨e, -, wr⟩ := hp; cases e; exact ⟨rfl, wr⟩
      · exact hp.elim
      · exact hp.elim)
    ⟨_, List.mem_cons_of_mem _ List.mem_cons_self, within_ptr (Nat.le_refl _) (Nat.le_refl _)⟩ adit'
  have hn6 := wr6.next
  -- Moves of locals across a call that wrote only `other`'s bytes.
  have mvW : ∀ {mA mB mC : Mem} {LL : List Nat} {bb ii : Nat} {p : Value} {n' bx : Nat}, Writes mA mB p n' →
      (∀ c, c ≠ bx → mC.blocks c = mB.blocks c) → (∀ pb' po pt, p = .ptr pb' po pt → pb' = qb) →
      ∀ {y c ty u}, Val mA (F operator_Fn_6 LL bb ii) y c ty u → c < mA.next → c ≠ qb → c ≠ bx →
        Val mC (F operator_Fn_6 LL bb (ii + 1)) y c ty u := fun wr oo pq y c ty u hv lt nq nb =>
    ((hv.of_keeps wr.keeps lt fun _ _ _ e => by rw [pq _ _ _ e]; exact nq).of_block_eq (oo c nb)).retarget rfl rfl
  have v06a : Val m6a (F operator_Fn_6 L6 3 6) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (mv1 _ _ _ _ v0 (by omega) (by omega)) (by rw [g6 0 (by decide), g4 0 (by decide), g2 0 (by decide)])
      (segA _ (by omega) (by omega) (by omega) (by omega))
  have v16a : Val m6a (F operator_Fn_6 L6 3 6) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv (mv1 _ _ _ _ v1 (by omega) (by omega)) (by rw [g6 1 (by decide), g4 1 (by decide), g2 1 (by decide)])
      (segA _ (by omega) (by omega) (by omega) (by omega))
  have v06 := mvW wr6 o6 (fun _ _ _ e => by cases e; rfl) v06a (by omega) (by omega) (by omega)
  have v16 := mvW wr6 o6 (fun _ _ _ e => by cases e; rfl) v16a (by omega) (by omega) (by omega)
  -- `items_ = ...`.
  obtain ⟨m7, hw7, hs7, rd7, root7, n7, o7⟩ := field_store (k := 8) (ty := .ptr) (v := it') v06 (rootP _ _ _ I6)
    (by simp [ptr_width]; omega) adit'
  have st7 : P.step o (St m6 k6 (F operator_Fn_6 L6 3 7)) = St m7 k6 (F operator_Fn_6 L6 3 8) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v6.operand) hw7)
  have I7 : Inv [(.ptr pb off 0, 32), (.ptr qb (qoff + 8) 0, 8)] (Owns m pb off) m m7 ([] ++ L6) :=
    I6.store (p := .ptr pb off 0) (n := 32) hs7 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [ptr_width] <;> omega⟩) ⟨_, _, _, rfl⟩
  -- `dead 5`.
  obtain ⟨st8, I8⟩ := step_dead (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (b := 3) (i := 8) (L := L6) I7 rfl l65
  -- `live 7`, `&other.size_` into it; `live 8`, `0` into it; `live 9`.
  have lk6 : ∀ y, 7 ≤ y → y < 19 → L6[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g6 y (by omega), g4 y (by omega), g2 y (by omega)]; exact lk y (by omega) h2
  obtain ⟨m9, st9, sl7, I9, n9, e9⟩ := hlive (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 9) (x := 7) (ty := .ptr) I8 rfl (lk6 7 (by decide) (by decide)) rfl
  generalize hL9 : L6.set 7 (m7.endBlock m3.next).next = L9 at st9 sl7 I9
  have g9 : ∀ y, y ≠ 7 → L9[y]? = L6[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have v19 : Val m9 (F operator_Fn_6 L9 3 10) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv v16 (g9 1 (by decide)) (by rw [e9 _ (by omega) (by simp; omega), Mem.endBlock_other _ (by omega), o7 _ (by omega)])
  obtain ⟨m10, st10, I10, v7, n10, o10⟩ := hassign (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 10) (x := 7) (ty := .ptr) (m := m9) I9 sl7 (by simp at n9 ⊢; omega) rfl
    (rvalue_offset' v19.operand (int_const 16) (by
      simpa using offset_in (m := m9) (t := 0) (off := qoff) 16 (rootQ _ _ _ I9).1 (by rw [(rootQ _ _ _ I9).2.1]; omega)))
    rfl
  have hn8 : (m7.endBlock m3.next).next = m7.next := rfl
  have hn7 : m7.next = m6.next := n7
  obtain ⟨m11, st11, sl8, I11, n11, e11⟩ := hlive (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 11) (x := 8) (ty := i32) I10 rfl (by rw [g9 8 (by decide)]; exact lk6 8 (by decide) (by decide)) rfl
  generalize hL11 : L9.set 8 m10.next = L11 at st11 sl8 I11
  have g11 : ∀ y, y ≠ 8 → L11[y]? = L9[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m12, st12, I12, v8, n12, o12⟩ := hassign (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 12) (x := 8) (ty := i32) (m := m11) I11 sl8 (by omega) rfl rvalue_const rfl
  obtain ⟨m13a, st13a, sl9, I13a, n13a, e13a⟩ := hlive (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 13) (x := 9) (ty := u64) I12 rfl (by rw [g11 9 (by decide), g9 9 (by decide)]; exact lk6 9 (by decide) (by decide))
    rfl
  generalize hL13 : L11.set 9 m12.next = L13 at st13a sl9 I13a
  have g13 : ∀ y, y ≠ 9 → L13[y]? = L11[y]? := fun y ne => by rw [← hL13, List.getElem?_set_ne (Ne.symm ne)]
  have len9 : 8 < L9.length := by rw [← hL9, List.length_set]; rw [← hL6, ← hL4, ← hL2]; simp; omega
  have l138 : L13[8]? = some m10.next := by
    rw [g13 8 (by decide), ← hL11]; exact List.getElem?_set_self len9
  have v713 : Val m13a (F operator_Fn_6 L13 3 14) 7 (m7.endBlock m3.next).next .ptr (.ptr qb (qoff + 16) 0) :=
    vmv (vmv (b' := 3) (i' := 13) (vmv (b' := 3) (i' := 12) v7 (g11 7 (by decide)) (e11 _ (by simp; omega) (by omega)))
      rfl (o12 _ (by omega))) (g13 7 (by decide)) (e13a _ (by simp; omega) (by omega))
  have v813 : Val m13a (F operator_Fn_6 L13 3 14) 8 m10.next i32 (.int 0) :=
    vmv v8 (g13 8 (by decide)) (e13a _ (by omega) (by omega))
  have segB : ∀ c, c < M1.next → c ≠ m3.next → (∀ y, 7 ≤ y → y ≤ 9 → c ≠ m.next + y) →
      m13a.blocks c = m7.blocks c := fun c lt c3 cy => by
    rw [e13a _ (cy 9 (by decide) (by decide)) (by omega), o12 _ (by omega),
      e11 _ (cy 8 (by decide) (by decide)) (by omega), o10 _ (by omega), e9 _ (cy 7 (by decide) (by decide)) (by simp; omega),
      Mem.endBlock_other _ c3]
  have rs13 : m13a.read (.ptr qb (qoff + 16) 0) u64 = some (.int w.size) := by
    rw [I13a.keeps.read qb _ 0 u64 qlt nqb (fun r hr => by
      simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl
      · exact outP 16 0 32 u64 (by simp [u64_width]) (by decide)
      · intro _ _ _ e; cases e; right; right; omega)]
    exact h'.size
  have l13r : m13a.operand (F operator_Fn_6 L13 3 14) (.addr 8) = .ok (m13a, .ptr m10.next 0 0) := by
    simp only [Mem.operand, l138]; rfl
  obtain ⟨m14', m14, k14, R14, I14, v9, wr14, ⟨-, rd14, -⟩, n14, o14⟩ := hcallW (P := P) (o := o) (k := k6)
    (fn := operator_Fn_6) (H := []) (rs := [(.ptr pb off 0, 32), (.ptr qb (qoff + 8) 0, 8), (.ptr qb (qoff + 16) 0, 8)])
    (b := 3) (i := 14) (x := 9) (ty := u64) (f := exchangeFn_2) (U := .int w.size)
    (vs := [.ptr qb (qoff + 16) 0, .ptr m10.next 0 0]) (p := .ptr qb (qoff + 16) 0) (n := 8)
    (I13a.weaken (by simp) fun _ h => h) sl9 (by omega) (by omega) rfl
    (by simp only [Mem.operands, v713.operand, l13r, Res.ok_bind, Res.pure_eq]) found_x2
    (exchange64_correct P found_xx2 (.ptr qb (qoff + 16) 0) (.ptr m10.next 0 0) w.size)
    ⟨I13a.fresh, rfl, ⟨qb, qoff + 16, nr', rfl, rootQ _ _ _ I13a, by omega⟩, rs13, u64_lt rs13, v813.own.root.canRead 0,
      v813.read⟩
    (fun r m' hp => by
      rcases r with ((_ | u) | _ | _)
      · obtain ⟨e, -, -⟩ := hp; cases e
      · obtain ⟨e, -, wr⟩ := hp; cases e; exact ⟨rfl, wr⟩
      · exact hp.elim
      · exact hp.elim)
    ⟨(.ptr qb (qoff + 16) 0, 8), by simp, within_ptr (Nat.le_refl _) (Nat.le_refl _)⟩ (holds64 (by omega))
  have hn14 := wr14.next
  have v013 : Val m13a (F operator_Fn_6 L13 3 14) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v06 (by rw [g13 0 (by decide), g11 0 (by decide), g9 0 (by decide)])
      (by rw [segB _ (by omega) (by omega) (fun y _ _ => by omega), o7 _ (by omega)])
  have v014 := mvW wr14 o14 (fun _ _ _ e => by cases e; rfl) v013 (by omega) (by omega) (by omega)
  -- `size_ = ...`.
  obtain ⟨m15, hw15, hs15, rd15, root15, n15, o15⟩ := field_store (k := 16) (ty := u64) (v := .int w.size) v014
    (rootP _ _ _ I14) (by simp [u64_width]; omega) (holds64 (by omega))
  have st15 : P.step o (St m14 k14 (F operator_Fn_6 L13 3 15)) = St m15 k14 (F operator_Fn_6 L13 3 16) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v9.operand) hw15)
  have I15 : Inv [(.ptr pb off 0, 32), (.ptr qb (qoff + 8) 0, 8), (.ptr qb (qoff + 16) 0, 8)] (Owns m pb off) m m15
      ([] ++ L13) :=
    I14.store (p := .ptr pb off 0) (n := 32) hs15 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width] <;> omega⟩) ⟨_, _, _, rfl⟩
  -- `dead 8`.
  obtain ⟨st16, I16⟩ := step_dead (P := P) (o := o) (k := k14) (fn := operator_Fn_6) (b := 3) (i := 16) (L := L13) I15 rfl
    l138
  have hn16 : (m15.endBlock m10.next).next = m15.next := rfl
  have hn15 : m15.next = m14.next := n15
  -- `live 10`, `&other.capacity_` into it; `live 11`, `0` into it; `live 12`.
  have lk13 : ∀ y, 10 ≤ y → y < 19 → L13[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g13 y (by omega), g11 y (by omega), g9 y (by omega)]; exact lk6 y (by omega) h2
  obtain ⟨m17, st17, sl10, I17, n17, e17⟩ := hlive (P := P) (o := o) (k := k14) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 17) (x := 10) (ty := .ptr) I16 rfl (lk13 10 (by decide) (by decide)) rfl
  generalize hL17 : L13.set 10 (m15.endBlock m10.next).next = L17 at st17 sl10 I17
  have g17 : ∀ y, y ≠ 10 → L17[y]? = L13[y]? := fun y ne => by rw [← hL17, List.getElem?_set_ne (Ne.symm ne)]
  have v1613 : Val m13a (F operator_Fn_6 L13 3 14) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv v16 (by rw [g13 1 (by decide), g11 1 (by decide), g9 1 (by decide)])
      (by rw [segB _ (by omega) (by omega) (fun y _ _ => by omega), o7 _ (by omega)])
  have v114 := mvW wr14 o14 (fun _ _ _ e => by cases e; rfl) v1613 (by omega) (by omega) (by omega)
  have v117 : Val m17 (F operator_Fn_6 L17 3 18) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv v114 (g17 1 (by decide)) (by rw [e17 _ (by omega) (by simp; omega), Mem.endBlock_other _ (by omega),
      o15 _ (by omega)])
  obtain ⟨m18, st18, I18, v10, n18, o18⟩ := hassign (P := P) (o := o) (k := k14) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 18) (x := 10) (ty := .ptr) (m := m17) I17 sl10 (by simp at n17 ⊢; omega) rfl
    (rvalue_offset' v117.operand (int_const 24) (by
      simpa using offset_in (m := m17) (t := 0) (off := qoff) 24 (rootQ _ _ _ I17).1 (by rw [(rootQ _ _ _ I17).2.1]; omega)))
    rfl
  obtain ⟨m19, st19, sl11, I19, n19, e19⟩ := hlive (P := P) (o := o) (k := k14) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 19) (x := 11) (ty := i32) I18 rfl (by rw [g17 11 (by decide)]; exact lk13 11 (by decide) (by decide)) rfl
  generalize hL19 : L17.set 11 m18.next = L19 at st19 sl11 I19
  have g19 : ∀ y, y ≠ 11 → L19[y]? = L17[y]? := fun y ne => by rw [← hL19, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m20, st20, I20, v11, n20, o20⟩ := hassign (P := P) (o := o) (k := k14) (fn := operator_Fn_6) (H := []) (b := 3)
    (i := 20) (x := 11) (ty := i32) (m := m19) I19 sl11 (by omega) rfl rvalue_const rfl
  obtain ⟨m21a, st21a, sl12, I21a, n21a, e21a⟩ := hlive (P := P) (o := o) (k := k14) (fn := operator_Fn_6) (H := [])
    (b := 3) (i := 21) (x := 12) (ty := u64) I20 rfl
    (by rw [g19 12 (by decide), g17 12 (by decide)]; exact lk13 12 (by decide) (by decide)) rfl
  generalize hL21 : L19.set 12 m20.next = L21 at st21a sl12 I21a
  have g21 : ∀ y, y ≠ 12 → L21[y]? = L19[y]? := fun y ne => by rw [← hL21, List.getElem?_set_ne (Ne.symm ne)]
  have len17 : 11 < L17.length := by rw [← hL17, List.length_set, ← hL13, ← hL11, ← hL9, ← hL6, ← hL4, ← hL2]; simp; omega
  have l2111 : L21[11]? = some m18.next := by rw [g21 11 (by decide), ← hL19]; exact List.getElem?_set_self len17
  have v1021 : Val m21a (F operator_Fn_6 L21 3 22) 10 (m15.endBlock m10.next).next .ptr (.ptr qb (qoff + 24) 0) :=
    vmv (vmv (b' := 3) (i' := 21) (vmv (b' := 3) (i' := 20) v10 (g19 10 (by decide)) (e19 _ (by simp; omega) (by omega)))
      rfl (o20 _ (by omega))) (g21 10 (by decide)) (e21a _ (by simp; omega) (by omega))
  have v1121 : Val m21a (F operator_Fn_6 L21 3 22) 11 m18.next i32 (.int 0) :=
    vmv v11 (g21 11 (by decide)) (e21a _ (by omega) (by omega))
  have segC : ∀ c, c < M1.next → c ≠ m10.next → (∀ y, 10 ≤ y → y ≤ 12 → c ≠ m.next + y) →
      m21a.blocks c = m15.blocks c := fun c lt c8 cy => by
    rw [e21a _ (cy 12 (by decide) (by decide)) (by omega), o20 _ (by omega),
      e19 _ (cy 11 (by decide) (by decide)) (by omega), o18 _ (by omega),
      e17 _ (cy 10 (by decide) (by decide)) (by simp; omega), Mem.endBlock_other _ c8]
  have rc21 : m21a.read (.ptr qb (qoff + 24) 0) u64 = some (.int w.raw.cap) := by
    rw [I21a.keeps.read qb _ 0 u64 qlt nqb (fun r hr => by
      simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl | rfl
      · exact outP 24 0 32 u64 (by simp [u64_width]) (by decide)
      · intro _ _ _ e; cases e; right; right; omega
      · intro _ _ _ e; cases e; right; right; omega)]
    exact h'.cap
  have l21r : m21a.operand (F operator_Fn_6 L21 3 22) (.addr 11) = .ok (m21a, .ptr m18.next 0 0) := by
    simp only [Mem.operand, l2111]; rfl
  obtain ⟨m22', m22, k22, R22, I22, v12, wr22, ⟨-, rd22, -⟩, n22, o22⟩ := hcallW (P := P) (o := o) (k := k14)
    (fn := operator_Fn_6) (H := [])
    (rs := [(.ptr pb off 0, 32), (.ptr qb (qoff + 8) 0, 8), (.ptr qb (qoff + 16) 0, 8), (.ptr qb (qoff + 24) 0, 8)])
    (b := 3) (i := 22) (x := 12) (ty := u64) (f := exchangeFn_2) (U := .int w.raw.cap)
    (vs := [.ptr qb (qoff + 24) 0, .ptr m18.next 0 0]) (p := .ptr qb (qoff + 24) 0) (n := 8)
    (I21a.weaken (by simp) fun _ h => h) sl12 (by omega) (by omega) rfl
    (by simp only [Mem.operands, v1021.operand, l21r, Res.ok_bind, Res.pure_eq]) found_x2
    (exchange64_correct P found_xx2 (.ptr qb (qoff + 24) 0) (.ptr m18.next 0 0) w.raw.cap)
    ⟨I21a.fresh, rfl, ⟨qb, qoff + 24, nr', rfl, rootQ _ _ _ I21a, by omega⟩, rc21, u64_lt rc21, v1121.own.root.canRead 0,
      v1121.read⟩
    (fun r m' hp => by
      rcases r with ((_ | u) | _ | _)
      · obtain ⟨e, -, -⟩ := hp; cases e
      · obtain ⟨e, -, wr⟩ := hp; cases e; exact ⟨rfl, wr⟩
      · exact hp.elim
      · exact hp.elim)
    ⟨(.ptr qb (qoff + 24) 0, 8), by simp, within_ptr (Nat.le_refl _) (Nat.le_refl _)⟩ (holds64 (by omega))
  have hn22 := wr22.next
  have v021 : Val m21a (F operator_Fn_6 L21 3 22) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v014 (by rw [g21 0 (by decide), g19 0 (by decide), g17 0 (by decide)])
      (by rw [segC _ (by omega) (by omega) (fun y _ _ => by omega), o15 _ (by omega)])
  have v022 := mvW wr22 o22 (fun _ _ _ e => by cases e; rfl) v021 (by omega) (by omega) (by omega)
  -- `capacity_ = ...`.
  obtain ⟨m23, hw23, hs23, rd23, root23, n23, o23⟩ := field_store (k := 24) (ty := u64) (v := .int w.raw.cap) v022
    (rootP _ _ _ I22) (by simp [u64_width]; omega) (holds64 (by omega))
  have st23 : P.step o (St m22 k22 (F operator_Fn_6 L21 3 23)) = St m23 k22 (F operator_Fn_6 L21 3 24) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v12.operand) hw23)
  have I23 : Inv [(.ptr pb off 0, 32), (.ptr qb (qoff + 8) 0, 8), (.ptr qb (qoff + 16) 0, 8), (.ptr qb (qoff + 24) 0, 8)]
      (Owns m pb off) m m23 ([] ++ L21) :=
    I22.store (p := .ptr pb off 0) (n := 32) hs23 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width] <;> omega⟩) ⟨_, _, _, rfl⟩
  -- `dead 11`, `return *this`.
  obtain ⟨st24, I24⟩ := step_dead (P := P) (o := o) (k := k22) (fn := operator_Fn_6) (b := 3) (i := 24) (L := L21) I23 rfl
    l2111
  have v024 : Val (m23.endBlock m18.next) (F operator_Fn_6 L21 3 25) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v022 rfl (by rw [Mem.endBlock_other _ (by omega), o23 _ (by omega)])
  have stE : P.step o (St (m23.endBlock m18.next) k22 (F operator_Fn_6 L21 3 25)) =
      { mem := (m23.endBlock m18.next).release (F operator_Fn_6 L21 3 25), made := k22, stack := [],
        status := .ret (some (.ptr pb off 0)) } := step_ret' rfl v024.operand
  have R0 := (((((((show Reach P o (St M k (F operator_Fn_6 L 3 0)) _ from ⟨n1, hs1⟩).step stR1).step st2).step st3).step
    st4).step st5).step st6a).trans R6
  have R1 := (((((((R0.step st7).step st8).step st9).step st10).step st11).step st12).step st13a).trans R14
  have R2 := (((((((((R1.step st15).step st16).step st17).step st18).step st19).step st20).step st21a).trans R22).step
    st23).step st24 |>.step stE
  obtain ⟨kF, freshF, deadF, nextF⟩ := I24.release (fr := F operator_Fn_6 L21 3 25) rfl
  generalize hMF : (m23.endBlock m18.next).release (F operator_Fn_6 L21 3 25) = MF at R2 kF freshF deadF nextF
  have relF : ∀ c, c < m.next → MF.blocks c = m23.blocks c := fun c lt => by
    rw [← hMF, release_low I24.above lt, Mem.endBlock_other _ (by omega)]
  -- The cells of both `Vec`s, step by step back to `m`.
  have qn : qb < m.next := qlt
  have dP : ∀ (X Y : Nat) (ty ty' : MemTy), X + ty.width ≤ Y ∨ Y + ty'.width ≤ X →
      ∀ b o' t o'' t', Value.ptr pb (off + Y) 0 = .ptr b o' t → Value.ptr pb (off + X) 0 = .ptr b o'' t' →
        o'' + ty.width ≤ o' ∨ o' + ty'.width ≤ o'' := fun X Y ty ty' h _ _ _ _ _ e e' => by
    cases e; cases e'; omega
  have dQ : ∀ (X Y : Nat) (ty ty' : MemTy), X + ty.width ≤ 32 → Y + ty'.width ≤ 32 →
      ∀ b o' t o'' t', Value.ptr pb (off + Y) 0 = .ptr b o' t → Value.ptr qb (qoff + X) 0 = .ptr b o'' t' →
        o'' + ty.width ≤ o' ∨ o' + ty'.width ≤ o'' := fun X Y ty ty' h1 h2 _ _ _ _ _ e e' => by
    cases e; cases e'
    rcases apart.1 with h3 | h3 | h3
    · exact absurd rfl h3
    · right; omega
    · left; omega
  have wQ : ∀ {mA mB : Mem} (Y X : Nat) (ty : MemTy), Writes mA mB (.ptr qb (qoff + Y) 0) 8 → qb < mA.next →
      (X + ty.width ≤ Y ∨ Y + 8 ≤ X) → mB.read (.ptr qb (qoff + X) 0) ty = mA.read (.ptr qb (qoff + X) 0) ty :=
    fun Y X ty wr lt hx => wr.keeps.read qb _ 0 ty lt fun _ _ _ e => by cases e; right; omega
  have wP : ∀ {mA mB : Mem} (Y X : Nat) (ty : MemTy), Writes mA mB (.ptr qb (qoff + Y) 0) 8 → pb < mA.next →
      X + ty.width ≤ 32 → Y + 8 ≤ 32 → mB.read (.ptr pb (off + X) 0) ty = mA.read (.ptr pb (off + X) 0) ty :=
    fun Y X ty wr lt h1 h2 => wr.keeps.read pb _ 0 ty lt (outQ X Y 8 ty h1 h2)
  have bP : ∀ (o' : Nat) (ty : MemTy), MF.read (.ptr pb o' 0) ty = m23.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (relF pb plt) _ _ _
  have bQ : ∀ (o' : Nat) (ty : MemTy), MF.read (.ptr qb o' 0) ty = m23.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (relF qb qlt) _ _ _
  have cP : ∀ (o' : Nat) (ty : MemTy), m21a.read (.ptr pb o' 0) ty = m15.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (segC pb (by omega) (by omega) fun y _ _ => by omega) _ _ _
  have cQ : ∀ (o' : Nat) (ty : MemTy), m21a.read (.ptr qb o' 0) ty = m15.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (segC qb (by omega) (by omega) fun y _ _ => by omega) _ _ _
  have bbP : ∀ (o' : Nat) (ty : MemTy), m13a.read (.ptr pb o' 0) ty = m7.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (segB pb (by omega) (by omega) fun y _ _ => by omega) _ _ _
  have bbQ : ∀ (o' : Nat) (ty : MemTy), m13a.read (.ptr qb o' 0) ty = m7.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (segB qb (by omega) (by omega) fun y _ _ => by omega) _ _ _
  have aP : ∀ (o' : Nat) (ty : MemTy), m6a.read (.ptr pb o' 0) ty = M1.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (segA pb (by omega) (by omega) (by omega) (by omega)) _ _ _
  have aQ : ∀ (o' : Nat) (ty : MemTy), m6a.read (.ptr qb o' 0) ty = M1.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (segA qb (by omega) (by omega) (by omega) (by omega)) _ _ _
  have r22P : ∀ (o' : Nat) (ty : MemTy), m22.read (.ptr pb o' 0) ty = m22'.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (o22 pb (by omega)) _ _ _
  have r22Q : ∀ (o' : Nat) (ty : MemTy), m22.read (.ptr qb o' 0) ty = m22'.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (o22 qb (by omega)) _ _ _
  have r14P : ∀ (o' : Nat) (ty : MemTy), m14.read (.ptr pb o' 0) ty = m14'.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (o14 pb (by omega)) _ _ _
  have r14Q : ∀ (o' : Nat) (ty : MemTy), m14.read (.ptr qb o' 0) ty = m14'.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (o14 qb (by omega)) _ _ _
  have r6P : ∀ (o' : Nat) (ty : MemTy), m6.read (.ptr pb o' 0) ty = m6'.read (.ptr pb o' 0) ty := fun o' ty =>
    read_of_block_eq (o6 pb (by omega)) _ _ _
  have r6Q : ∀ (o' : Nat) (ty : MemTy), m6.read (.ptr qb o' 0) ty = m6'.read (.ptr qb o' 0) ty := fun o' ty =>
    read_of_block_eq (o6 qb (by omega)) _ _ _
  -- `this`'s fields.
  have fP0 : MF.read (.ptr pb (off + 0) 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    rw [bP, read_store_disjoint hs23 (dP 0 24 .ptr u64 (by simp [ptr_width])), r22P, wP 24 0 .ptr wr22 (by omega)
      (by simp [ptr_width]) (by decide), cP, read_store_disjoint hs15 (dP 0 16 .ptr u64 (by simp [ptr_width])), r14P,
      wP 16 0 .ptr wr14 (by omega) (by simp [ptr_width]) (by decide), bbP,
      read_store_disjoint hs7 (dP 0 8 .ptr .ptr (by simp [ptr_width])), r6P,
      wP 8 0 .ptr wr6 (by omega) (by simp [ptr_width]) (by decide), aP, Nat.add_zero, mem1,
      I.keeps.read pb _ 0 .ptr plt id (by simp)]
  have fP8 : MF.read (.ptr pb (off + 8) 0) .ptr = some it' := by
    rw [bP, read_store_disjoint hs23 (dP 8 24 .ptr u64 (by simp [ptr_width])), r22P, wP 24 8 .ptr wr22 (by omega)
      (by simp [ptr_width]) (by decide), cP, read_store_disjoint hs15 (dP 8 16 .ptr u64 (by simp [ptr_width])), r14P,
      wP 16 8 .ptr wr14 (by omega) (by simp [ptr_width]) (by decide), bbP]
    exact rd7
  have fP16 : MF.read (.ptr pb (off + 16) 0) u64 = some (.int w.size) := by
    rw [bP, read_store_disjoint hs23 (dP 16 24 u64 u64 (by simp [u64_width])), r22P, wP 24 16 u64 wr22 (by omega)
      (by simp [u64_width]) (by decide), cP]
    exact rd15
  have fP24 : MF.read (.ptr pb (off + 24) 0) u64 = some (.int w.raw.cap) := by rw [bP]; exact rd23
  -- `other`'s fields.
  have fQ0 : MF.read (.ptr qb (qoff + 0) 0) .ptr = m.read (.ptr qb qoff 0) .ptr := by
    rw [bQ, read_store_disjoint hs23 (dQ 0 24 .ptr u64 (by simp [ptr_width]) (by simp [u64_width])), r22Q,
      wQ 24 0 .ptr wr22 (by omega) (by simp [ptr_width]), cQ,
      read_store_disjoint hs15 (dQ 0 16 .ptr u64 (by simp [ptr_width]) (by simp [u64_width])), r14Q,
      wQ 16 0 .ptr wr14 (by omega) (by simp [ptr_width]), bbQ,
      read_store_disjoint hs7 (dQ 0 8 .ptr .ptr (by simp [ptr_width]) (by simp [ptr_width])), r6Q,
      wQ 8 0 .ptr wr6 (by omega) (by simp [ptr_width]), aQ, Nat.add_zero,
      KO1.read qb _ 0 .ptr (by omega) (fun ow => nqb ((ownsMm qb).1 ow)) (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr; exact outP 0 0 32 .ptr (by simp [ptr_width]) (by decide)),
      I.keeps.read qb _ 0 .ptr qlt id (by simp)]
  have fQ8 : MF.read (.ptr qb (qoff + 8) 0) .ptr = some .null := by
    rw [bQ, read_store_disjoint hs23 (dQ 8 24 .ptr u64 (by simp [ptr_width]) (by simp [u64_width])), r22Q,
      wQ 24 8 .ptr wr22 (by omega) (by simp [ptr_width]), cQ,
      read_store_disjoint hs15 (dQ 8 16 .ptr u64 (by simp [ptr_width]) (by simp [u64_width])), r14Q,
      wQ 16 8 .ptr wr14 (by omega) (by simp [ptr_width]), bbQ,
      read_store_disjoint hs7 (dQ 8 8 .ptr .ptr (by simp [ptr_width]) (by simp [ptr_width])), r6Q]
    exact rd6
  have fQ16 : MF.read (.ptr qb (qoff + 16) 0) u64 = some (.int 0) := by
    rw [bQ, read_store_disjoint hs23 (dQ 16 24 u64 u64 (by simp [u64_width]) (by simp [u64_width])), r22Q,
      wQ 24 16 u64 wr22 (by omega) (by simp [u64_width]), cQ,
      read_store_disjoint hs15 (dQ 16 16 u64 u64 (by simp [u64_width]) (by simp [u64_width])), r14Q]
    exact rd14
  have fQ24 : MF.read (.ptr qb (qoff + 24) 0) u64 = some (.int 0) := by
    rw [bQ, read_store_disjoint hs23 (dQ 24 24 u64 u64 (by simp [u64_width]) (by simp [u64_width])), r22Q]
    exact rd22
  -- Blocks below `m.next` dead after `release()` stay dead.
  have deadF' : ∀ c, c < m.next → (M1.blocks c).alive = false → (MF.blocks c).alive = false := fun c lt d => by
    have d6a : (m6a.blocks c).alive = false := by rw [segA c (by omega) (by omega) (by omega) (by omega)]; exact d
    have d6 : (m6.blocks c).alive = false := by rw [o6 c (by omega)]; exact wr6.keeps.dead c (by omega) d6a
    have d13 : (m13a.blocks c).alive = false := by
      rw [segB c (by omega) (by omega) (fun y _ _ => by omega), alive_store hs7]; exact d6
    have d14 : (m14.blocks c).alive = false := by rw [o14 c (by omega)]; exact wr14.keeps.dead c (by omega) d13
    have d21 : (m21a.blocks c).alive = false := by
      rw [segC c (by omega) (by omega) (fun y _ _ => by omega), alive_store hs15]; exact d14
    have d22 : (m22.blocks c).alive = false := by rw [o22 c (by omega)]; exact wr22.keeps.dead c (by omega) d21
    rw [relF c lt, alive_store hs23]; exact d22
  obtain ⟨v', hma, -, hsame, -⟩ := TbcDs.Vec.moveAssign_rep h.rep h'.rep true
  cases hsame rfl
  obtain ⟨q0, rq0, aq0⟩ := h.memory
  have rootPF : MF.Root pb nr := kF.root pb nr plt npb root
  have rootQF : MF.Root qb nr' := kF.root qb nr' qlt nqb root'
  have itemsF : Items MF pb it' w.raw := by
    rcases hi' with ⟨e, c0⟩ | ⟨hb', e, ne, ha⟩
    · exact Or.inl ⟨e, c0⟩
    · subst e
      have hlt := ha.lt fresh
      have own' : Owns m qb qoff hb' := ri'
      refine Or.inr ⟨hb', rfl, apart.2.2.1 hb' own', ha.of_keepsOut kF hlt (fun ow => apart.2.2.2 hb' hb' ow own' rfl) ?_⟩
      intro r hr
      simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl | rfl | rfl <;> intro _ _ _ e <;> cases e
      · exact apart.2.2.1 hb' own'
      all_goals exact ne
  have VPF : VecAt MF pb off w l' := ⟨h'.rep, ⟨nr, rootPF, fits⟩, ⟨q0, by rw [← fP0] at rq0; exact rq0, aq0⟩,
    ⟨it', fP8, itemsF⟩, fP16, fP24, h'.bound⟩
  have VQF : VecAt MF qb qoff emptyVec [] := ⟨⟨rfl, by simp [emptyVec, TbcDs.Raw.fresh], fun _ => rfl⟩,
    ⟨nr', rootQF, fits'⟩, ⟨q0', by rw [← fQ0] at rq0'; exact rq0', aq0'⟩, ⟨.null, fQ8, Or.inl ⟨rfl, rfl⟩⟩, fQ16, fQ24,
    by simp [emptyVec, TbcDs.Raw.fresh, ptrdiffMax]⟩
  have KF : KeepsOut m.next m MF [(.ptr pb off 0, 32), (.ptr qb qoff 0, 32)]
      (fun b => Owns m pb off b ∨ Owns m qb qoff b) := by
    refine kF.weaken' (fun r hr => Or.inl ?_) fun b o => Or.inl o
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
    rcases hr with rfl | rfl | rfl | rfl
    · exact ⟨_, List.mem_cons_self, Within.refl _ _⟩
    · exact ⟨_, List.mem_cons_of_mem _ List.mem_cons_self, within_ptr (by omega) (by omega)⟩
    · exact ⟨_, List.mem_cons_of_mem _ List.mem_cons_self, within_ptr (by omega) (by omega)⟩
    · exact ⟨_, List.mem_cons_of_mem _ List.mem_cons_self, within_ptr (by omega) (by omega)⟩
  have hpost : MovePost pb off v l qb qoff w l' ab ao ab' ao' m vs (.ret (some (.ptr pb off 0))) MF :=
    ⟨rfl, freshF, nextF, Or.inr ⟨self, w, by rw [decide_eq_true same]; exact hma, VPF, VQF, fP0, fQ0,
      KF, fun _ => ⟨fun hb ow => deadF' hb ((h.owns_ne ow).2.lt fresh) (freed1 hb ((ownsMm hb).2 ow)),
        fun hb => by unfold Owns; rw [fP8, ri'], deadF⟩, fun hns => absurd same hns⟩⟩
  exact R2.done (r := .ret (some (.ptr pb off 0))) ⟨rfl, rfl⟩ ⟨hpost, fun _ _ _ e => by cases e⟩

/-! ### The loop of a move between allocators -/

/-- What the loop runs over: `this` at `pb`, `off`, its storage `hs`, either a block it owned or one from
`m.next` on; `other` at `qb`, `qoff`, modeled by `w`, with storage `hq` holding its values, apart from
`this`'s 32 bytes and from `hs`; and the index local's block `b13`. -/
structure LCtx (m : Mem) (pb off qb qoff : Nat) (w : TbcDs.Vec Int) (l' : List Int) (hs hq b13 nr nr' : Nat) : Prop where
  fresh : m.Fresh
  plt : pb < m.next
  root : m.Root pb nr
  fits : off + 32 ≤ nr
  npb : ¬Owns m pb off pb
  h' : VecAt m qb qoff w l'
  root' : m.Root qb nr'
  fits' : qoff + 32 ≤ nr'
  ap1 : pb ≠ qb ∨ off + 32 ≤ qoff ∨ qoff + 32 ≤ off
  ri' : m.read (.ptr qb (qoff + 8) 0) .ptr = some (.ptr hq 0 0)
  ha' : HeapArr m hq w.raw
  hqp : hq ≠ pb
  hqq : hq ≠ qb
  nq : ¬Owns m pb off qb
  nhq : ¬Owns m pb off hq
  hsp : hs ≠ pb
  hsq : hs ≠ qb
  hsh : hs ≠ hq
  hsc : Owns m pb off hs ∨ m.next ≤ hs
  hsl : hs < m.next ∨ m.next + 19 ≤ hs
  lo13 : m.next + 19 ≤ b13
  b13s : b13 ≠ hs

/-- The loop's frame at block `b`, statement `j`, after `i` values: the frame's invariant, `this`, `other`
and the index; the loop's other locals apart from the index; below `m.next`, only `hs` changed since the
loop began in `M0`; `hs` reached only through its root, of `4 * cap2` bytes, from the heap, holding the
first `i` values of `other`. -/
structure LoopAt (m M0 M : Mem) (L H : List Nat) (b j i : Nat) (pb off qb qoff : Nat) (w : TbcDs.Vec Int)
    (l' : List Int) (hs b13 cap2 : Nat) : Prop where
  inv : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m M (H ++ L)
  v0 : Val M (F operator_Fn_6 L b j) 0 m.next .ptr (.ptr pb off 0)
  v1 : Val M (F operator_Fn_6 L b j) 1 (m.next + 1) .ptr (.ptr qb qoff 0)
  v13 : Val M (F operator_Fn_6 L b j) 13 b13 u64 (.int i)
  locs : ∀ y, 15 ≤ y → y ≤ 18 → ∃ c, L[y]? = some c ∧ m.next + 2 ≤ c ∧ c ≠ b13 ∧ c ≠ hs
  le : i ≤ w.size
  room : w.size ≤ cap2
  kl : KeepsOut m.next M0 M [] (· = hs)
  r8 : M.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hs 0 0)
  own : M.Own hs
  heap : (M.blocks hs).kind = .heap
  size : (M.blocks hs).size = 4 * cap2
  done : ∀ j' x, j' < i → l'[j']? = some x → M.read (.ptr hs (4 * j') 0) i32 = some (.int x)
  hH : ∀ b ∈ H, b = hs
  notin : ∀ b ∈ H, b ∉ L

/-- `other`, as the frame keeps it. -/
theorem LCtx.other {m M : Mem} {pb off qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int} {hs hq b13 nr nr' : Nat}
    {LL : List Nat} (C : LCtx m pb off qb qoff w l' hs hq b13 nr nr')
    (I : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m M LL) : VecAt M qb qoff w l' ∧ HeapArr M hq w.raw := by
  have qlt := C.h'.lt C.fresh
  have hql := C.ha'.lt C.fresh
  have apq : ∀ c, c ≠ pb → ∀ r ∈ [(Value.ptr pb off 0, 32)], Apart r.1 c := fun c ne r hr => by
    simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact ne
  refine ⟨VecAt.of_keepsOut C.h' I.keeps qlt C.nq (fun o ty hw r hr => ?_) fun hb ow => ?_,
    C.ha'.of_keepsOut I.keeps hql C.nhq (apq _ C.hqp)⟩
  · simp only [List.mem_singleton] at hr; subst hr
    intro _ _ _ e; cases e
    rcases C.ap1 with h3 | h3 | h3
    · exact Or.inl (Ne.symm h3)
    · right; right; omega
    · right; left; omega
  · have e : hb = hq := by unfold Owns at ow; rw [C.ri'] at ow; cases ow; rfl
    subst e
    exact ⟨hql, C.nhq, apq _ C.hqp⟩

set_option maxHeartbeats 16000000 in
/-- One turn of the loop: `index < other.size_`, `std::construct_at(items_ + index, raw(other.items_) + index)`,
`++index`. -/
theorem loop_step (P : Program) (found_r : P.find rawFn.name = some rawFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    {m M0 M : Mem} {L H : List Nat} {o : Oracle} {k : Nat} {pb off qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int}
    {hs hq b13 nr nr' cap2 i : Nat} (C : LCtx m pb off qb qoff w l' hs hq b13 nr nr')
    (A : LoopAt m M0 M L H 5 0 i pb off qb qoff w l' hs b13 cap2) (lt : i < w.size) :
    ∃ M' L' k', Reach P o (St M k (F operator_Fn_6 L 5 0)) (St M' k' (F operator_Fn_6 L' 5 0)) ∧
      LoopAt m M0 M' L' H 5 0 (i + 1) pb off qb qoff w l' hs b13 cap2 := by
  obtain ⟨I, v0, v1, v13, locs, le, room, kl, r8, own, heap, size, done, hH, notin⟩ := A
  have fresh := C.fresh
  have plt := C.plt
  have qlt := C.h'.lt fresh
  have hql := C.ha'.lt fresh
  have hn := I.next
  have hsM : hs < M.next := own_lt own I.fresh
  have b13M : b13 < M.next := own_lt v13.own I.fresh
  have lo13 := C.lo13
  have wsz : w.size = l'.length := C.h'.rep.1
  obtain ⟨wsl, wcl⟩ := C.h'.size_lt
  have nhs : ¬(pb = hs) := fun e => C.hsp e.symm
  have hsl := C.hsl
  obtain ⟨c15, l15, c15a, c15b, c15c⟩ := locs 15 (by decide) (by decide)
  obtain ⟨c16, l16, c16a, c16b, c16c⟩ := locs 16 (by decide) (by decide)
  obtain ⟨c17, l17, c17a, c17b, c17c⟩ := locs 17 (by decide) (by decide)
  obtain ⟨c18, l18, c18a, c18b, c18c⟩ := locs 18 (by decide) (by decide)
  have cbl : ∀ y c, L[y]? = some c → c < M.next := fun y c h => I.below c (List.mem_append_right H
    (List.mem_of_getElem? h))
  have c15l := cbl 15 c15 l15
  have c16l := cbl 16 c16 l16
  have c17l := cbl 17 c17 l17
  have c18l := cbl 18 c18 l18
  have rootP : ∀ (mm : Mem) (LL : List Nat), Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mm LL → mm.Root pb nr :=
    fun mm LL I => I.keeps.root pb nr plt C.npb C.root
  have rootQ : ∀ (mm : Mem) (LL : List Nat), Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mm LL → mm.Root qb nr' :=
    fun mm LL I => I.keeps.root qb nr' qlt C.nq C.root'
  -- `live 15`, `index < other.size_` into it.
  obtain ⟨m1, st1, sl15, I1, n1, e1⟩ := hlive (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 5)
    (i := 0) (x := 15) (ty := bool) I rfl l15 rfl
  generalize hL1 : L.set 15 M.next = L1 at st1 sl15 I1
  have g1 : ∀ y, y ≠ 15 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v11 : Val m1 (F operator_Fn_6 L1 5 1) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  have v131 : Val m1 (F operator_Fn_6 L1 5 1) 13 b13 u64 (.int i) :=
    vmv v13 (g1 13 (by decide)) (e1 _ (Ne.symm c15b) (by omega))
  obtain ⟨VQ1, -⟩ := C.other I1
  obtain ⟨m1a, opS, hlS, -, nxS, -, -⟩ := operand_field (k := 16) v11.loc v11.own v11.read ((rootQ _ _ I1).canRead qoff)
    VQ1.size
  obtain ⟨m2, st2, I2, v15, n2, o2⟩ := hassign (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 5)
    (i := 1) (x := 15) (ty := bool) (m := m1) (I1.load hlS) (sl15.of_load hlS) (by omega) rfl
    (rvalue_binop' v131.int (int_of_operand opS) (lt_eval (by omega) (by omega))) (by split <;> rfl)
  have stB : P.step o (St m2 k (F operator_Fn_6 L1 5 2)) = St m2 k (F operator_Fn_6 L1 6 0) := by
    rw [step_branch' rfl v15.int]; simp [lt]
  have nx1a := nxS
  -- Moves through `live 15` and the load of `other.size_`.
  have mv2 : ∀ {y c ty u}, Val M (F operator_Fn_6 L 5 0) y c ty u → y ≠ 15 → c < M.next → c ≠ c15 →
      Val m2 (F operator_Fn_6 L1 6 0) y c ty u := fun hv ne lt' nc =>
    vmv ((vmv (b' := 5) (i' := 1) hv (g1 _ ne) (e1 _ nc (by omega))).of_load hlS) rfl (o2 _ (by omega))
  have hsEq2 : m2.blocks hs = M.blocks hs := by
    rw [o2 _ (by omega), Mem.Own.load_eq (Mem.Own.of_block_eq (e1 _ c15c.symm (by omega)) own) hlS,
      e1 _ c15c.symm (by omega)]
  -- `live 16`, `items_ + index` into it.
  obtain ⟨m3, st3, sl16, I3, n3, e3⟩ := hlive (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 6)
    (i := 0) (x := 16) (ty := .ptr) I2 rfl (by rw [g1 16 (by decide)]; exact l16) rfl
  generalize hL3 : L1.set 16 m2.next = L3 at st3 sl16 I3
  have g3 : ∀ y, y ≠ 16 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 : Val m3 (F operator_Fn_6 L3 6 1) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (mv2 v0 (by decide) (by omega) (by omega)) (g3 0 (by decide)) (e3 _ (by omega) (by omega))
  have v133 : Val m3 (F operator_Fn_6 L3 6 1) 13 b13 u64 (.int i) :=
    vmv (mv2 v13 (by decide) (by omega) (Ne.symm c15b)) (g3 13 (by decide)) (e3 _ (Ne.symm c16b) (by omega))
  have hsEq3 : m3.blocks hs = M.blocks hs := by rw [e3 _ c16c.symm (by omega), hsEq2]
  have own3 : m3.Own hs := Mem.Own.of_block_eq hsEq3 own
  have r83 : m3.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hs 0 0) := by
    rw [read_of_block_eq (e3 _ (by omega) (by omega)), read_of_block_eq (o2 _ (by omega)), read_of_load hlS,
      read_of_block_eq (e1 _ (by omega) (by omega))]; exact r8
  obtain ⟨m3a, opI, hlI, -, nxI, -, -⟩ := operand_field (k := 8) v03.loc v03.own v03.read ((rootP _ _ I3).canRead off) r83
  have off3 : m3a.offset (.ptr hs 0 0) (i : Int) 4 = .ok (.ptr hs (0 + i * 4) 0) :=
    offset_scaled _ 4 (by rw [Mem.Own.load_eq own3 hlI]; exact own3.1)
      (by rw [Mem.Own.load_eq own3 hlI, hsEq3, size]; omega)
  obtain ⟨m4, st4, I4, v16, n4, o4⟩ := hassign (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 6)
    (i := 1) (x := 16) (ty := .ptr) (m := m3) (I3.load hlI) (sl16.of_load hlI) (by omega) rfl
    (rvalue_offset' opI (v133.of_load hlI).int off3) rfl
  have mv4 : ∀ {y c ty u}, Val m3 (F operator_Fn_6 L3 6 1) y c ty u → c ≠ m2.next →
      Val m4 (F operator_Fn_6 L3 6 2) y c ty u := fun hv ne => vmv (hv.of_load hlI) rfl (o4 _ ne)
  have hsEq4 : m4.blocks hs = M.blocks hs := by rw [o4 _ (by omega), Mem.Own.load_eq own3 hlI, hsEq3]
  -- `live 17`, `tbc::raw(other.items_)` into it.
  obtain ⟨m5a, st5a, sl17, I5a, n5a, e5a⟩ := hlive (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 6)
    (i := 2) (x := 17) (ty := .ptr) I4 rfl (by rw [g3 17 (by decide), g1 17 (by decide)]; exact l17) rfl
  generalize hL5 : L3.set 17 m4.next = L5 at st5a sl17 I5a
  have g5 : ∀ y, y ≠ 17 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v15a : Val m5a (F operator_Fn_6 L5 6 3) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv (mv4 (vmv (b' := 6) (i' := 1) (mv2 v1 (by decide) (by omega) (by omega)) (g3 1 (by decide))
      (e3 _ (by omega) (by omega))) (by omega)) (g5 1 (by decide)) (e5a _ (by omega) (by omega))
  have ri5 : m5a.read (.ptr qb (qoff + 8) 0) .ptr = some (.ptr hq 0 0) := by
    rw [I5a.keeps.read qb _ 0 .ptr qlt C.nq (fun r hr => by
      simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e
      rcases C.ap1 with h3 | h3 | h3
      · exact Or.inl (Ne.symm h3)
      · right; right; omega
      · right; left; simp only [ptr_width]; omega)]
    exact C.ri'
  obtain ⟨m5b, opQ, hlQ, -, nxQ, -, -⟩ := operand_field (k := 8) v15a.loc v15a.own v15a.read
    ((rootQ _ _ I5a).canRead qoff) ri5
  obtain ⟨m6', m6, k6, R6, I6, v17, K6, nx6', nx6, o6⟩ := hcallL (P := P) (o := o) (k := k) (fn := operator_Fn_6)
    (H := H) (b := 6) (i := 3) (x := 17) (ty := .ptr) (f := rawFn) (U := .ptr hq 0 0) (vs := [.ptr hq 0 0]) (m := m5a)
    (I5a.load hlQ) (sl17.of_load hlQ) (by omega) (by omega) rfl
    (by simp only [Mem.operands, opQ, Res.ok_bind, Res.pure_eq]) found_r (raw_correct P (.ptr hq 0 0))
    ⟨(I5a.load hlQ).fresh, rfl, rfl⟩
    (fun r m' hp => by
      rcases r with ((_ | u) | _ | _) <;> try exact hp.elim
      obtain ⟨rfl, un⟩ := hp; exact ⟨rfl, un.loads⟩) rfl
  have mv6 : ∀ {y c ty u}, Val m5a (F operator_Fn_6 L5 6 3) y c ty u → c < m5a.next → c ≠ m4.next →
      Val m6 (F operator_Fn_6 L5 6 4) y c ty u := fun hv lt' ne =>
    vmv (vmvK (b' := 6) (i' := 3) (hv.of_load hlQ) rfl K6 (by omega)) rfl (o6 _ ne)
  have own5 : m5b.Own hs := Mem.Own.of_block_eq ((Mem.Own.load_eq (Mem.Own.of_block_eq
    ((e5a _ c17c.symm (by omega)).trans hsEq4) own) hlQ).trans ((e5a _ c17c.symm (by omega)).trans hsEq4)) own
  have hsR6 : ∀ o' ty, m6.read (.ptr hs o' 0) ty = M.read (.ptr hs o' 0) ty := fun o' ty => by
    rw [read_of_block_eq (o6 _ (by omega)), (K6 .null 0).read hs _ 0 ty (by omega) (fun _ _ _ e => by cases e),
      read_of_load hlQ, read_of_block_eq ((e5a _ c17c.symm (by omega)).trans hsEq4)]
  have own6 : m6.Own hs := Mem.Own.of_block_eq (o6 _ (by omega)) ((K6 .null 0).own hs (by omega) own5)
  have root6 : m6.Root hs (4 * cap2) := by
    have r5 : m5b.Root hs (4 * cap2) := by
      have := own5.root
      rwa [show (m5b.blocks hs).size = 4 * cap2 by
        rw [Mem.Own.load_eq (Mem.Own.of_block_eq ((e5a _ c17c.symm (by omega)).trans hsEq4) own) hlQ,
          (e5a _ c17c.symm (by omega)).trans hsEq4, size]] at this
    exact Mem.Root.of_block_eq (o6 _ (by omega)) ((K6 .null 0).root hs _ (by omega) r5)
  have heap6 : (m6.blocks hs).kind = .heap := by
    rw [o6 _ (by omega), (K6 .null 0).kind hs (by omega), Mem.Own.load_eq (Mem.Own.of_block_eq
      ((e5a _ c17c.symm (by omega)).trans hsEq4) own) hlQ, (e5a _ c17c.symm (by omega)).trans hsEq4]; exact heap
  -- `live 18`, `raw + index` into it.
  obtain ⟨m7, st7, sl18, I7, n7, e7⟩ := hlive (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := H) (b := 6)
    (i := 4) (x := 18) (ty := .ptr) I6 rfl (by rw [g5 18 (by decide), g3 18 (by decide), g1 18 (by decide)]; exact l18) rfl
  generalize hL7 : L5.set 18 m6.next = L7 at st7 sl18 I7
  have g7 : ∀ y, y ≠ 18 → L7[y]? = L5[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have v177 : Val m7 (F operator_Fn_6 L7 6 5) 17 m4.next .ptr (.ptr hq 0 0) :=
    vmv v17 (g7 17 (by decide)) (e7 _ (by omega) (by omega))
  have mv7 : ∀ {y c ty u}, Val m3 (F operator_Fn_6 L3 6 1) y c ty u → y ≠ 17 → y ≠ 18 → c < m3.next → c ≠ m2.next →
      c ≠ c17 → c ≠ c18 → Val m7 (F operator_Fn_6 L7 6 5) y c ty u := fun hv n17 n18 lt' ne2 nc17 nc18 =>
    vmv (mv6 (vmv (b' := 6) (i' := 3) (mv4 hv ne2) (g5 _ n17) (e5a _ nc17 (by omega))) (by omega) (by omega))
      (g7 _ n18) (e7 _ nc18 (by omega))
  have v137 := mv7 v133 (by decide) (by decide) (by omega) (by omega) (Ne.symm c17b) (Ne.symm c18b)
  obtain ⟨VQ7, HQ7⟩ := C.other I7
  have off7 : m7.offset (.ptr hq 0 0) (i : Int) 4 = .ok (.ptr hq (0 + i * 4) 0) :=
    offset_scaled _ 4 HQ7.own.1 (by rw [HQ7.size]; omega)
  obtain ⟨m8, st8, I8, v18, n8, o8⟩ := hassign (P := P) (o := o) (k := k6) (fn := operator_Fn_6) (H := H) (b := 6)
    (i := 5) (x := 18) (ty := .ptr) (m := m7) I7 sl18 (by omega) rfl (rvalue_offset' v177.operand v137.int off7) rfl
  -- `std::construct_at(items_ + index, raw + index)`.
  obtain ⟨x, hx⟩ : ∃ x, l'[i]? = some x := ⟨l'[i], List.getElem?_eq_getElem (by omega)⟩
  have hxs : w.raw.slot i = some x := by rw [C.h'.rep.2.2 i]; exact hx
  obtain ⟨VQ8, HQ8⟩ := C.other I8
  have hsE8 : m8.blocks hs = m6.blocks hs := by rw [o8 _ (by omega), e7 _ c18c.symm (by omega)]
  have own8 : m8.Own hs := Mem.Own.of_block_eq hsE8 own6
  have root8 : m8.Root hs (4 * cap2) := Mem.Root.of_block_eq hsE8 root6
  have v168 : Val m8 (F operator_Fn_6 L7 6 6) 16 m2.next .ptr (.ptr hs (0 + i * 4) 0) :=
    vmv (vmv (b' := 6) (i' := 5) (mv6 (vmv (b' := 6) (i' := 3) v16 (g5 16 (by decide)) (e5a _ (by omega) (by omega)))
      (by omega) (by omega)) (g7 16 (by decide)) (e7 _ (by omega) (by omega))) rfl (o8 _ (by omega))
  have preC : ConstructPre (.ptr hs (0 + i * 4) 0) (.ptr hq (0 + i * 4) 0) x m8
      [.ptr hs (0 + i * 4) 0, .ptr hq (0 + i * 4) 0] := by
    obtain ⟨rq, aq⟩ := HQ8.slot i x (by omega) hxs
    refine ⟨I8.fresh, rfl, Mem.Root.canWrite root8 _, fun _ _ _ e => by cases e; rw [root8.2.1]; omega,
      by rw [show 0 + i * 4 = 4 * i by omega]; exact rq, aq, HQ8.own.root.canRead _, ?_⟩
    intro _ _ _ _ _ _ e e'; cases e; cases e'; exact C.hsh
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := o) (s := St m8 k6 (F operator_Fn_6 L7 6 6)) (dest := none)
    (construct_at_correct P (.ptr hs (0 + i * 4) 0) (.ptr hq (0 + i * 4) 0) x) rfl rfl rfl
    (by simp only [Mem.operands, v168.operand, v18.operand, Res.ok_bind, Res.pure_eq]) found_c preC
  cases r9 with
  | trap => exact hp9.elim
  | unwind _ => exact hp9.elim
  | ret rv9 =>
  obtain ⟨-, rd9, wr9⟩ := hp9
  obtain ⟨k9, hs9⟩ := ha9.ret_ex
  have hn8 := I8.next
  have kw : KeepsOut m.next m8 m9 [(.ptr pb off 0, 32)] (Owns m pb off) := by
    rcases C.hsc with ow | le'
    · exact KeepsOut.of_keeps_in (wr9.keeps.mono (by omega)) fun _ _ _ e => by cases e; exact ow
    · exact KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (wr9.keeps.mono (by omega))
        fun _ _ _ e => by cases e; exact le'
  have I9 := I8.call' kw (fun b lt d => wr9.keeps.dead b lt d) wr9.dead wr9.fresh wr9.next
  have stR9 : P.step o { mem := m9, made := k9, stack := [F operator_Fn_6 L7 6 6], status := .ret rv9 } =
      St m9 k9 (F operator_Fn_6 L7 6 7) := step_resume rfl
  have stG7 : P.step o (St m9 k9 (F operator_Fn_6 L7 6 7)) = St m9 k9 (F operator_Fn_6 L7 7 0) := step_goto' rfl
  have mv9 : ∀ {y c ty u}, Val m8 (F operator_Fn_6 L7 6 6) y c ty u → c < m8.next → c ≠ hs →
      Val m9 (F operator_Fn_6 L7 7 0) y c ty u := fun hv lt' ne =>
    (hv.of_keeps wr9.keeps lt' fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  -- `++index`, back to the loop's head.
  have v138 : Val m8 (F operator_Fn_6 L7 6 6) 13 b13 u64 (.int i) :=
    vmv (vmv (b' := 6) (i' := 6) v137 rfl rfl) rfl (o8 _ (by omega))
  have v139 := mv9 v138 (by omega) C.b13s
  obtain ⟨m10, st10, I10, v13', n10, o10⟩ := hassign (P := P) (o := o) (k := k9) (fn := operator_Fn_6) (H := H) (b := 7)
    (i := 0) (x := 13) (ty := u64) (m := m9) I9 v139.toSlot (by omega) rfl
    (rvalue_binop' v139.int (int_const 1) (add_eval (a := i) (b := 1) (by omega) (by decide) (by omega)))
    (holds64 (by omega))
  have stG5 : P.step o (St m10 k9 (F operator_Fn_6 L7 7 1)) = St m10 k9 (F operator_Fn_6 L7 5 0) := step_goto' rfl
  have mv10 : ∀ {y c ty u}, Val m8 (F operator_Fn_6 L7 6 6) y c ty u → c < m8.next → c ≠ hs → c ≠ b13 →
      Val m10 (F operator_Fn_6 L7 5 0) y c ty u := fun hv lt' ne nb =>
    (vmv (b' := 7) (i' := 1) (mv9 hv lt' ne) rfl (o10 _ nb)).retarget rfl rfl
  have to8 : ∀ {y c ty u}, Val m7 (F operator_Fn_6 L7 6 5) y c ty u → c ≠ m6.next →
      Val m8 (F operator_Fn_6 L7 6 6) y c ty u := fun hv ne => vmv hv rfl (o8 _ ne)
  have v010 := mv10 (to8 (mv7 v03 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)) (by omega))
    (by omega) (by omega) (by omega)
  have v110 := mv10 (to8 (mv7 (vmv (b' := 6) (i' := 1) (mv2 v1 (by decide) (by omega) (by omega)) (g3 1 (by decide))
    (e3 _ (by omega) (by omega))) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)) (by omega))
    (by omega) (by omega) (by omega)
  -- Below `m.next`, only `hs` changed.
  have hn1 : M.next ≤ m1.next := by omega
  have ks : KeepsOut m.next M m10 [] (· = hs) := by
    have q1 : KeepsOut m.next M m1 [] (· = hs) := KeepsOut.of_eq fun c lt => e1 c (by omega) (by omega)
    have q2 : KeepsOut m.next m1 m1a [] (· = hs) := KeepsOut.of_all fun _ _ => Keeps.of_load hlS
    have q3 : KeepsOut m.next m1a m2 [] (· = hs) := KeepsOut.of_eq fun c lt => o2 c (by omega)
    have q4 : KeepsOut m.next m2 m3 [] (· = hs) := KeepsOut.of_eq fun c lt => e3 c (by omega) (by omega)
    have q5 : KeepsOut m.next m3 m3a [] (· = hs) := KeepsOut.of_all fun _ _ => Keeps.of_load hlI
    have q6 : KeepsOut m.next m3a m4 [] (· = hs) := KeepsOut.of_eq fun c lt => o4 c (by omega)
    have q7 : KeepsOut m.next m4 m5a [] (· = hs) := KeepsOut.of_eq fun c lt => e5a c (by omega) (by omega)
    have q8 : KeepsOut m.next m5a m5b [] (· = hs) := KeepsOut.of_all fun _ _ => Keeps.of_load hlQ
    have q9 : KeepsOut m.next m5b m6' [] (· = hs) := KeepsOut.of_all fun q n' => (K6 q n').mono (by omega)
    have q10 : KeepsOut m.next m6' m6 [] (· = hs) := KeepsOut.of_eq fun c lt => o6 c (by omega)
    have q11 : KeepsOut m.next m6 m7 [] (· = hs) := KeepsOut.of_eq fun c lt => e7 c (by omega) (by omega)
    have q12 : KeepsOut m.next m7 m8 [] (· = hs) := KeepsOut.of_eq fun c lt => o8 c (by omega)
    have q13 : KeepsOut m.next m8 m9 [] (· = hs) :=
      KeepsOut.of_keeps_in (wr9.keeps.mono (by omega)) fun _ _ _ e => by cases e; rfl
    have q14 : KeepsOut m.next m9 m10 [] (· = hs) := KeepsOut.of_eq fun c lt => o10 c (by omega)
    exact ((((((((((((q1.trans q2).trans q3).trans q4).trans q5).trans q6).trans q7).trans q8).trans q9).trans
      q10).trans q11).trans q12).trans q13).trans q14
  have own10 : m10.Own hs := Mem.Own.of_block_eq (o10 _ (Ne.symm C.b13s)) (wr9.keeps.own hs (by omega) own8)
  have root10 : m10.Root hs (4 * cap2) := Mem.Root.of_block_eq (o10 _ (Ne.symm C.b13s)) (wr9.keeps.root hs _ (by omega)
    root8)
  have len : 18 < L.length := by
    rcases List.getElem?_eq_some_iff.1 l18 with ⟨h, -⟩; exact h
  have newl : L7[15]? = some M.next ∧ L7[16]? = some m2.next ∧ L7[17]? = some m4.next ∧ L7[18]? = some m6.next := by
    refine ⟨?_, ?_, ?_, ?_⟩
    · rw [g7 15 (by decide), g5 15 (by decide), g3 15 (by decide), ← hL1]; exact List.getElem?_set_self (by omega)
    · rw [g7 16 (by decide), g5 16 (by decide), ← hL3, List.getElem?_set_self (by rw [← hL1, List.length_set]; omega)]
    · rw [g7 17 (by decide), ← hL5, List.getElem?_set_self (by rw [← hL3, ← hL1, List.length_set, List.length_set]; omega)]
    · rw [← hL7, List.getElem?_set_self (by rw [← hL5, ← hL3, ← hL1]; simp; omega)]
  have Ra := (((((Reach.one st1).step st2).step stB).step st3).step st4).step st5a
  have Rb := ((((Ra.trans R6).step st7).step st8).trans ⟨n9, hs9⟩).step stR9
  have Rc := ((Rb.step stG7).step st10).step stG5
  have notin' : ∀ b ∈ H, b ∉ L7 := fun b hb => by
    have e := hH b hb; subst e
    rw [← hL7, ← hL5, ← hL3, ← hL1]
    exact Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (notin _ hb) (by omega)) (by omega))
      (by omega)) (by omega)
  refine ⟨_, _, _, Rc, ⟨I10, v010, v110,
    v13'.retarget rfl rfl, fun y h1 h2 => ?_, by omega, room, kl.trans ks, ?_, own10, ?_, by rw [root10.2.1], ?_, hH,
    notin'⟩⟩
  · obtain ⟨l15', l16', l17', l18'⟩ := newl
    rcases (show y = 15 ∨ y = 16 ∨ y = 17 ∨ y = 18 by omega) with rfl | rfl | rfl | rfl
    · exact ⟨_, l15', by omega, by omega, by omega⟩
    · exact ⟨_, l16', by omega, by omega, by omega⟩
    · exact ⟨_, l17', by omega, by omega, by omega⟩
    · exact ⟨_, l18', by omega, by omega, by omega⟩
  · rw [ks.read pb _ 0 .ptr plt nhs (by simp)]; exact r8
  · rw [o10 _ (Ne.symm C.b13s), wr9.keeps.kind hs (by omega), hsE8]; exact heap6
  · intro j' x' hj hx'
    have r9 : m10.read (.ptr hs (4 * j') 0) i32 = m9.read (.ptr hs (4 * j') 0) i32 :=
      read_of_block_eq (o10 _ (Ne.symm C.b13s)) _ _ _
    rw [r9]
    by_cases e : j' = i
    · subst e
      rw [hx] at hx'; cases hx'
      rw [show 4 * j' = 0 + j' * 4 by omega]; exact rd9
    · rw [wr9.keeps.read hs _ 0 i32 (by omega) fun _ _ _ e' => by cases e'; rw [i32_width]; right; left; omega,
        read_of_block_eq hsE8, hsR6]
      exact done j' x' (by omega) hx'

set_option maxHeartbeats 8000000 in
/-- The loop's end: `index < other.size_` fails. -/
theorem loop_exit (P : Program)
    {m M0 M : Mem} {L H : List Nat} {o : Oracle} {k : Nat} {pb off qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int}
    {hs hq b13 nr nr' cap2 : Nat} (C : LCtx m pb off qb qoff w l' hs hq b13 nr nr')
    (A : LoopAt m M0 M L H 5 0 w.size pb off qb qoff w l' hs b13 cap2) :
    ∃ M' L', Reach P o (St M k (F operator_Fn_6 L 5 0)) (St M' k (F operator_Fn_6 L' 8 0)) ∧
      LoopAt m M0 M' L' H 8 0 w.size pb off qb qoff w l' hs b13 cap2 := by
  obtain ⟨I, v0, v1, v13, locs, le, room, kl, r8, own, heap, size, done, hH, notin⟩ := A
  have fresh := C.fresh
  have plt := C.plt
  have qlt := C.h'.lt fresh
  have hn := I.next
  have hsM : hs < M.next := own_lt own I.fresh
  have b13M : b13 < M.next := own_lt v13.own I.fresh
  have lo13 := C.lo13
  have hsl := C.hsl
  obtain ⟨wsl, wcl⟩ := C.h'.size_lt
  obtain ⟨c15, l15, c15a, c15b, c15c⟩ := locs 15 (by decide) (by decide)
  obtain ⟨VQ, -⟩ := C.other I
  obtain ⟨m1, st1, sl15, I1, n1, e1⟩ := hlive (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 5)
    (i := 0) (x := 15) (ty := bool) I rfl l15 rfl
  generalize hL1 : L.set 15 M.next = L1 at st1 sl15 I1
  have g1 : ∀ y, y ≠ 15 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have mv1 : ∀ {y c ty u}, Val M (F operator_Fn_6 L 5 0) y c ty u → y ≠ 15 → c < M.next → c ≠ c15 →
      Val m1 (F operator_Fn_6 L1 5 1) y c ty u := fun hv ne lt nc => vmv hv (g1 _ ne) (e1 _ nc (by omega))
  have v11 := mv1 v1 (by decide) (by omega) (by omega)
  have v131 := mv1 v13 (by decide) (by omega) (Ne.symm c15b)
  have rq : m1.read (.ptr qb (qoff + 16) 0) u64 = some (.int w.size) := by
    rw [read_of_block_eq (e1 _ (by omega) (by omega))]; exact VQ.size
  obtain ⟨m1a, opS, hlS, -, nxS, -, -⟩ := operand_field (k := 16) v11.loc v11.own v11.read
    ((I1.keeps.root qb nr' qlt C.nq C.root').canRead qoff) rq
  obtain ⟨m2, st2, I2, v15, n2, o2⟩ := hassign (P := P) (o := o) (k := k) (fn := operator_Fn_6) (H := H) (b := 5)
    (i := 1) (x := 15) (ty := bool) (m := m1) (I1.load hlS) (sl15.of_load hlS) (by omega) rfl
    (rvalue_binop' v131.int (int_of_operand opS) (lt_eval (by omega) (by omega))) (by split <;> rfl)
  have stB : P.step o (St m2 k (F operator_Fn_6 L1 5 2)) = St m2 k (F operator_Fn_6 L1 8 0) := by
    rw [step_branch' rfl v15.int]; simp
  have mv2 : ∀ {y c ty u}, Val M (F operator_Fn_6 L 5 0) y c ty u → y ≠ 15 → c < M.next → c ≠ c15 →
      Val m2 (F operator_Fn_6 L1 8 0) y c ty u := fun hv ne lt nc =>
    vmv ((mv1 hv ne lt nc).of_load hlS) rfl (o2 _ (by omega))
  have hsE : m2.blocks hs = M.blocks hs := by
    rw [o2 _ (by omega), Mem.Own.load_eq (Mem.Own.of_block_eq (e1 _ c15c.symm (by omega)) own) hlS,
      e1 _ c15c.symm (by omega)]
  have ks : KeepsOut m.next M m2 [] (· = hs) :=
    ((KeepsOut.of_eq fun c lt => e1 c (by omega) (by omega)).trans (KeepsOut.of_all fun _ _ => Keeps.of_load hlS)).trans
      (KeepsOut.of_eq fun c lt => o2 c (by omega))
  have len : 18 < L.length := by
    obtain ⟨c18, l18, -⟩ := locs 18 (by decide) (by decide)
    rcases List.getElem?_eq_some_iff.1 l18 with ⟨h, -⟩; exact h
  refine ⟨m2, L1, ((Reach.one st1).step st2).step stB, ⟨I2, mv2 v0 (by decide) (by omega) (by omega),
    mv2 v1 (by decide) (by omega) (by omega), mv2 v13 (by decide) (by omega) (Ne.symm c15b), fun y h1 h2 => ?_, le, room,
    kl.trans ks, by rw [ks.read pb _ 0 .ptr plt (fun e => C.hsp e.symm) (by simp)]; exact r8,
    Mem.Own.of_block_eq hsE own, by rw [hsE]; exact heap, by rw [hsE]; exact size,
    fun j' x hj hx => by rw [read_of_block_eq hsE]; exact done j' x hj hx, hH, fun b hb => by
      have e := hH b hb; subst e; rw [← hL1]; exact Inv.not_mem_set (notin _ hb) (by omega)⟩⟩
  by_cases e : y = 15
  · subst e
    exact ⟨M.next, by rw [← hL1]; exact List.getElem?_set_self (by omega), by omega, by omega, by omega⟩
  · rw [g1 y e]; exact locs y h1 h2

/-- The loop, from any turn to its end. -/
theorem loop_run (P : Program) (found_r : P.find rawFn.name = some rawFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    {m M0 : Mem} {H : List Nat} {o : Oracle} {pb off qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int}
    {hs hq b13 nr nr' cap2 : Nat} (C : LCtx m pb off qb qoff w l' hs hq b13 nr nr') :
    ∀ n i M L k, w.size - i = n → LoopAt m M0 M L H 5 0 i pb off qb qoff w l' hs b13 cap2 →
      ∃ M' L' k', Reach P o (St M k (F operator_Fn_6 L 5 0)) (St M' k' (F operator_Fn_6 L' 8 0)) ∧
        LoopAt m M0 M' L' H 8 0 w.size pb off qb qoff w l' hs b13 cap2
  | 0, i, M, L, k, hn, A => by
    have e : i = w.size := by have := A.le; omega
    subst e
    obtain ⟨M', L', R, A'⟩ := loop_exit P (o := o) (k := k) C A
    exact ⟨M', L', k, R, A'⟩
  | n + 1, i, M, L, k, hn, A => by
    obtain ⟨M1, L1, k1, R1, A1⟩ := loop_step P found_r found_c (o := o) (k := k) C A (by omega)
    obtain ⟨M', L', k', R', A'⟩ := loop_run P found_r found_c C n (i + 1) M1 L1 k1 (by omega) A1
    exact ⟨M', L', k', R1.trans R', A'⟩

/-- The return of a frame whose locals and the blocks `H` it allocated are alive. -/
theorem Inv.releaseH {rs : List (Value × Nat)} {own : Nat → Prop} {m m1 : Mem} {H l : List Nat}
    (I : Inv rs own m m1 (H ++ l)) {fr : Frame} (e : fr.locals = l) (hd : ∀ b ∈ H, b ∉ l) :
    KeepsOut m.next m (m1.release fr) rs own ∧ (m1.release fr).Fresh ∧
      (∀ b, m.next ≤ b → ((m1.release fr).blocks b).alive = true → b ∈ H) ∧ m.next ≤ (m1.release fr).next ∧
      ∀ b ∈ H, (m1.release fr).blocks b = m1.blocks b := by
  subst e
  refine ⟨I.keeps.trans (KeepsOut.of_eq fun b lt => release_low (fun b hb' => I.above b (List.mem_append_right _ hb')) lt),
    I.fresh.release _, fun b le alv => ?_, by rw [Mem.release_next]; exact I.next,
    fun b hb => Mem.release_other _ _ (hd b hb)⟩
  by_cases hb : b ∈ fr.locals
  · rw [Mem.release_local _ _ hb] at alv; cases alv
  · rw [Mem.release_other _ _ hb] at alv
    rcases List.mem_append.1 (I.conf b le alv) with h | h
    · exact h
    · exact absurd h hb

set_option maxHeartbeats 16000000 in
/-- The end of a move between allocators: `size_ = other.size_`, `other.release()`, `return *this`. -/
theorem mv_tail (P : Program) (nfr : P.find "free" = none)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_re : P.find releaseFn.name = some releaseFn)
    {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int}
    {ab ao ab' ao' : Nat} {m M8 : Mem} {L8 H : List Nat} {o : Oracle} {k : Nat} {vs : List Value} {v' : TbcDs.Vec Int}
    (fresh : m.Fresh) (h : VecAt m pb off v l) (h' : VecAt m qb qoff w l') (apart : Apart2 m pb off qb qoff)
    (self : ¬(pb = qb ∧ off = qoff)) (same : ¬(ab = ab' ∧ ao = ao'))
    (hma : v.moveAssign false w = .ok (v', TbcDs.Vec.empty)) (rep' : v'.Rep l')
    (I : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m M8 (H ++ L8)) (hd : ∀ b ∈ H, b ∉ L8)
    (v0 : Val M8 (F operator_Fn_6 L8 8 0) 0 m.next .ptr (.ptr pb off 0))
    (v1 : Val M8 (F operator_Fn_6 L8 8 0) 1 (m.next + 1) .ptr (.ptr qb qoff 0))
    (r0 : M8.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr) {it8 : Value}
    (r8 : M8.read (.ptr pb (off + 8) 0) .ptr = some it8) (items : Items M8 pb it8 v'.raw)
    (hsq : ∀ hs, it8 = .ptr hs 0 0 → ¬Owns m qb qoff hs ∧ hs ≠ qb ∧ (hs < m.next ∨ hs ∈ H))
    (r24 : M8.read (.ptr pb (off + 24) 0) u64 = some (.int v'.raw.cap)) (bound : 4 * v'.raw.cap ≤ ptrdiffMax)
    (room : w.size ≤ v.raw.cap → (∀ hb, Owns M8 pb off hb ↔ Owns m pb off hb) ∧ H = [])
    (grow : v.raw.cap < w.size → (∀ hb, Owns m pb off hb → (M8.blocks hb).alive = false) ∧
      (∀ hb, Owns M8 pb off hb → m.next ≤ hb) ∧ ∀ b ∈ H, Owns M8 pb off b) :
    Fin P o (St M8 k (F operator_Fn_6 L8 8 0)) (fun r m' => MovePost pb off v l qb qoff w l' ab ao ab' ao' m vs r m' ∧
      (w.size ≤ maxCount → Granted o r)) := by
  have plt := h.lt fresh
  have qlt := h'.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨nr', root', fits'⟩ := h'.root
  obtain ⟨q0, rq0, aq0⟩ := h.memory
  obtain ⟨q0', rq0', aq0'⟩ := h'.memory
  obtain ⟨sle', clt'⟩ := h'.size_lt
  have nq : ¬Owns m pb off qb := fun ow => apart.2.1 qb ow rfl
  have npb : ¬Owns m pb off pb := fun ow => (h.owns_ne ow).1 rfl
  have nqq : ¬Owns m qb qoff qb := fun ow => (h'.owns_ne ow).1 rfl
  have nqp : ¬Owns m qb qoff pb := fun ow => apart.2.2.1 pb ow rfl
  have hn := I.next
  have outT : ∀ o' (ty : MemTy), o' + ty.width ≤ 32 → ∀ r ∈ [(Value.ptr pb off 0, 32)], Outside r.1 r.2 qb (qoff + o') ty :=
    fun o' ty hw r hr => by
      simp only [List.mem_singleton] at hr; subst hr
      intro _ _ _ e; cases e
      rcases apart.1 with h3 | h3 | h3
      · exact Or.inl (Ne.symm h3)
      · right; right; omega
      · right; left; omega
  have outQ : ∀ o' (ty : MemTy), o' + ty.width ≤ 32 → ∀ r ∈ [(Value.ptr qb qoff 0, 32)], Outside r.1 r.2 pb (off + o') ty :=
    fun o' ty hw r hr => by
      simp only [List.mem_singleton] at hr; subst hr
      intro _ _ _ e; cases e
      rcases apart.1 with h3 | h3 | h3
      · exact Or.inl h3
      · right; left; omega
      · right; right; omega
  have otherAt : ∀ (mm : Mem) (LL : List Nat), Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mm LL → VecAt mm qb qoff w l' :=
    fun mm LL I' => VecAt.of_keepsOut h' I'.keeps qlt nq outT fun hb ow => ⟨(h'.owns_ne ow).2.lt fresh,
      fun ow' => apart.2.2.2 hb hb ow' ow rfl, fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact apart.2.2.1 hb ow⟩
  have VQ := otherAt _ _ I
  have m0lt : m.next < M8.next := own_lt v0.own I.fresh
  -- `size_ = other.size_`.
  obtain ⟨m8a, op, hl, -, nxa, -, -⟩ := operand_field (k := 16) v1.loc v1.own v1.read
    ((I.keeps.root qb nr' qlt nq root').canRead qoff) VQ.size
  obtain ⟨m9, hw9, hs9, rd9, root9, n9, o9⟩ := field_store (k := 16) (ty := u64) (v := .int w.size) (v0.of_load hl)
    (load_keeps_root hl (I.keeps.root pb nr plt npb root)) (by simp [u64_width]; omega) (holds64 (by omega))
  have st9 : P.step o (St M8 k (F operator_Fn_6 L8 8 0)) = St m9 k (F operator_Fn_6 L8 8 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use op) hw9)
  have I9 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m9 (H ++ L8) :=
    (I.load hl).store (p := .ptr pb off 0) (n := 32) hs9 (by simp)
      (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width] <;> omega⟩) ⟨_, _, _, rfl⟩
  -- `other.release()`.
  have v19 : Val m9 (F operator_Fn_6 L8 8 1) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    ((v1.of_load hl).of_block_eq (o9 _ (by omega))).retarget rfl rfl
  obtain ⟨n10, r10, m10, hp10, ha10⟩ := call_rule (o := o) (s := St m9 k (F operator_Fn_6 L8 8 1)) (dest := none)
    (release_correct P nfr found_f2 found_d qb qoff w l') rfl rfl rfl
    (by simp only [Mem.operands, v19.operand, Res.ok_bind, Res.pure_eq]) found_re ⟨I9.fresh, rfl, otherAt _ _ I9⟩
  cases r10 with
  | trap => exact hp10.elim
  | unwind _ => exact hp10.elim
  | ret rv10 =>
  cases rv10 with
  | some _ => exact hp10.elim
  | none =>
  obtain ⟨k10, hs10⟩ := ha10.ret_ex
  obtain ⟨-, -, memq, q8, q16, q24, KOq, freedq, fresh10, dead10, next10⟩ := hp10
  have ownsQ : ∀ b, Owns m9 qb qoff b ↔ Owns m qb qoff b := fun b => by
    unfold Owns; rw [I9.keeps.read qb _ 0 .ptr qlt nq (outT 8 .ptr (by simp [ptr_width]))]
  have I10 : Inv [(.ptr pb off 0, 32), (.ptr qb qoff 0, 32)] (fun b => Owns m pb off b ∨ Owns m qb qoff b) m m10
      (H ++ L8) :=
    (I9.weaken (by simp) fun b o => Or.inl o).call (KOq.weaken (by simp) fun b o => Or.inr ((ownsQ b).1 o)) dead10
      fresh10 next10
  have stR : P.step o { mem := m10, made := k10, stack := [F operator_Fn_6 L8 8 1], status := .ret none } =
      St m10 k10 (F operator_Fn_6 L8 8 2) := step_resume rfl
  have v010 : Val m10 (F operator_Fn_6 L8 8 2) 0 m.next .ptr (.ptr pb off 0) :=
    ((((v0.of_load hl).of_block_eq (o9 _ (by omega))).of_keepsOut KOq (by omega) (fun ow => by
      have := (h'.owns_ne ((ownsQ _).1 ow)).2.lt fresh; omega) (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega)).retarget rfl rfl)
  have stE : P.step o (St m10 k10 (F operator_Fn_6 L8 8 2)) =
      { mem := m10.release (F operator_Fn_6 L8 8 2), made := k10, stack := [], status := .ret (some (.ptr pb off 0)) } :=
    step_ret' rfl v010.operand
  obtain ⟨kF, freshF, aliveH, nextF, bH⟩ := Inv.releaseH I10 (fr := F operator_Fn_6 L8 8 2) rfl hd
  have R := (((Reach.one st9).trans ⟨n10, hs10⟩).step stR).step stE
  generalize hMF : m10.release (F operator_Fn_6 L8 8 2) = MF at R kF freshF aliveH nextF bH
  have relF : ∀ c, c < m.next → MF.blocks c = m10.blocks c := fun c lt => by
    rw [← hMF]; exact release_low (fun b hb => I10.above b (List.mem_append_right _ hb)) lt
  have npq : ¬Owns m9 qb qoff pb := fun ow => nqp ((ownsQ pb).1 ow)
  -- `this`'s cells, back to `M8`.
  have rP : ∀ o' (ty : MemTy), o' + ty.width ≤ 32 → (o' + ty.width ≤ 16 ∨ 24 ≤ o') →
      MF.read (.ptr pb (off + o') 0) ty = M8.read (.ptr pb (off + o') 0) ty := fun o' ty h1 h2 => by
    rw [read_of_block_eq (relF pb plt), KOq.read pb _ 0 ty (by omega) npq (outQ o' ty h1),
      read_store_disjoint hs9 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega), read_of_load hl]
  have fP0 : MF.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    have := rP 0 .ptr (by simp [ptr_width]) (by simp [ptr_width]); rw [Nat.add_zero] at this; rw [this, r0]
  have fP8 : MF.read (.ptr pb (off + 8) 0) .ptr = some it8 := by
    rw [rP 8 .ptr (by simp [ptr_width]) (by simp [ptr_width])]; exact r8
  have fP16 : MF.read (.ptr pb (off + 16) 0) u64 = some (.int v'.size) := by
    rw [read_of_block_eq (relF pb plt), KOq.read pb _ 0 u64 (by omega) npq (outQ 16 u64 (by simp [u64_width])), rd9,
      rep'.1, ← h'.rep.1]
  have fP24 : MF.read (.ptr pb (off + 24) 0) u64 = some (.int v'.raw.cap) := by
    rw [rP 24 u64 (by simp [u64_width]) (by simp)]; exact r24
  have ownsF : ∀ b, Owns MF pb off b ↔ Owns M8 pb off b := fun b => by unfold Owns; rw [fP8, r8]
  have itemsF : Items MF pb it8 v'.raw := by
    rcases items with ⟨e, c0⟩ | ⟨hs, e, ne, ha⟩
    · exact Or.inl ⟨e, c0⟩
    · subst e
      obtain ⟨nqs, nsq, hsH⟩ := hsq hs rfl
      refine Or.inr ⟨hs, rfl, ne, ?_⟩
      have hsl : hs < M8.next := ha.lt I.fresh
      have a9 : HeapArr m9 hs v'.raw := (ha.of_eq (Mem.Own.load_eq ha.own hl)).of_eq ((o9 _ ne).trans rfl)
      have a10 : HeapArr m10 hs v'.raw := a9.of_keepsOut KOq (by omega) (fun ow => nqs ((ownsQ hs).1 ow))
        (fun r hr => by simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact nsq)
      rcases hsH with lt | mem
      · exact a10.of_eq (relF hs lt)
      · exact a10.of_eq (bH hs mem)
  have rootF : MF.Root pb nr := kF.root pb nr plt (fun o' => o'.elim npb nqp) root
  have rootQF : MF.Root qb nr' := kF.root qb nr' qlt (fun o' => o'.elim nq nqq) root'
  have VPF : VecAt MF pb off v' l' :=
    ⟨rep', ⟨nr, rootF, fits⟩, ⟨q0, by rw [fP0]; exact rq0, aq0⟩, ⟨it8, fP8, itemsF⟩, fP16, fP24, bound⟩
  have fQ0 : MF.read (.ptr qb qoff 0) .ptr = m.read (.ptr qb qoff 0) .ptr := by
    rw [read_of_block_eq (relF qb qlt), memq, show qoff = qoff + 0 by rfl,
      I9.keeps.read qb _ 0 .ptr qlt nq (outT 0 .ptr (by simp [ptr_width]))]
  have VQF : VecAt MF qb qoff emptyVec [] := ⟨⟨rfl, by simp [emptyVec, TbcDs.Raw.fresh], fun _ => rfl⟩,
    ⟨nr', rootQF, fits'⟩, ⟨q0', by rw [fQ0]; exact rq0', aq0'⟩,
    ⟨.null, by rw [read_of_block_eq (relF qb qlt)]; exact q8, Or.inl ⟨rfl, rfl⟩⟩,
    by rw [read_of_block_eq (relF qb qlt)]; exact q16, by rw [read_of_block_eq (relF qb qlt)]; exact q24,
    by simp [emptyVec, TbcDs.Raw.fresh, ptrdiffMax]⟩
  have deadM8 : ∀ hb, hb < m.next → hb ≠ pb → (M8.blocks hb).alive = false → (MF.blocks hb).alive = false :=
    fun hb lt ne d => by
      rw [relF hb lt]
      exact KOq.dead hb (by omega) (by rw [o9 _ ne, alive_load hl]; exact d)
  have hpost : MovePost pb off v l qb qoff w l' ab ao ab' ao' m vs (.ret (some (.ptr pb off 0))) MF := by
    refine ⟨rfl, freshF, nextF, Or.inr ⟨self, v', by rw [decide_eq_false same]; exact hma, VPF, VQF, fP0, fQ0, kF,
      fun hs' => absurd hs' same, fun _ => ⟨fun hb ow => ?_, fun le => ?_, fun lt => ?_⟩⟩⟩
    · have hlt := (h'.owns_ne ow).2.lt fresh
      rw [relF hb hlt]; exact freedq hb ((ownsQ hb).2 ow)
    · obtain ⟨ri, hH⟩ := room le
      refine ⟨fun hb => (ownsF hb).trans (ri hb), fun b le' => ?_⟩
      cases hb' : (MF.blocks b).alive with
      | false => rfl
      | true => have := aliveH b le' hb'; rw [hH] at this; cases this
    · obtain ⟨fr', ge, inH⟩ := grow lt
      refine ⟨fun hb ow => deadM8 hb ((h.owns_ne ow).2.lt fresh) (h.owns_ne ow).1 (fr' hb ow),
        fun hb ow => ge hb ((ownsF hb).1 ow), fun b le' alv => (ownsF b).2 (inH b (aliveH b le' alv))⟩
  exact R.done (r := .ret (some (.ptr pb off 0))) ⟨rfl, rfl⟩ ⟨hpost, fun _ _ _ e => by cases e⟩

set_option maxHeartbeats 16000000 in
/-- Another allocator: `clear()`, `reserve(other.size_)`, the loop, `size_ = other.size_`, `other.release()`. -/
theorem mv_diff (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_rl : P.find reallocateFn.name = some reallocateFn) (found_rs : P.find reserveFn.name = some reserveFn)
    (found_re : P.find releaseFn.name = some releaseFn) (found_cl : P.find clearFn.name = some clearFn)
    (found_tr : P.find truncateFn.name = some truncateFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    {pb off : Nat} {v : TbcDs.Vec Int} {l : List Int} {qb qoff : Nat} {w : TbcDs.Vec Int} {l' : List Int}
    {ab ao ab' ao' : Nat} {m M : Mem} {L : List Nat} {o : Oracle} {k : Nat} {vs : List Value}
    (C : MvCtx P m M L 4 pb off v l qb qoff w l') (self : ¬(pb = qb ∧ off = qoff)) (same : ¬(ab = ab' ∧ ao = ao')) :
    Fin P o (St M k (F operator_Fn_6 L 4 0)) (fun r m' => MovePost pb off v l qb qoff w l' ab ao ab' ao' m vs r m' ∧
      (w.size ≤ maxCount → Granted o r)) := by
  obtain ⟨fresh, h, h', apart, I, v0, v1, lk, hM⟩ := C
  have plt := h.lt fresh
  have qlt := h'.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨nr', root', fits'⟩ := h'.root
  obtain ⟨it, ri, hi⟩ := h.items
  obtain ⟨sle', clt'⟩ := h'.size_lt
  obtain ⟨sle, clt⟩ := h.size_lt
  have nq : ¬Owns m pb off qb := fun ow => apart.2.1 qb ow rfl
  have npb : ¬Owns m pb off pb := fun ow => (h.owns_ne ow).1 rfl
  have hn := I.next
  have outT : ∀ o' (ty : MemTy), o' + ty.width ≤ 32 → ∀ r ∈ [(Value.ptr pb off 0, 32)], Outside r.1 r.2 qb (qoff + o') ty :=
    fun o' ty hw r hr => by
      simp only [List.mem_singleton] at hr; subst hr
      intro _ _ _ e; cases e
      rcases apart.1 with h3 | h3 | h3
      · exact Or.inl (Ne.symm h3)
      · right; right; omega
      · right; left; omega
  have otherK : ∀ (own : Nat → Prop) (mm : Mem), (∀ b, own b → Owns m pb off b) →
      KeepsOut m.next m mm [(.ptr pb off 0, 32)] own → VecAt mm qb qoff w l' :=
    fun own mm ho K' => VecAt.of_keepsOut h' K' qlt (fun o' => nq (ho _ o')) outT fun hb ow =>
      ⟨(h'.owns_ne ow).2.lt fresh, fun ow' => apart.2.2.2 hb hb (ho _ ow') ow rfl, fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact apart.2.2.1 hb ow⟩
  have otherAt : ∀ (own : Nat → Prop) (mm : Mem) (LL : List Nat), (∀ b, own b → Owns m pb off b) →
      Inv [(.ptr pb off 0, 32)] own m mm LL → VecAt mm qb qoff w l' := fun own mm LL ho I' => otherK own mm ho I'.keeps
  -- `clear()`.
  obtain ⟨n1, r1, M1, hp1, ha1⟩ := call_rule (o := o) (s := St M k (F operator_Fn_6 L 4 0)) (dest := none)
    (clear_correct P found_tr pb off v l) rfl rfl rfl (by simp only [Mem.operands, v0.operand, Res.ok_bind, Res.pure_eq])
    found_cl ⟨I.fresh, rfl, h.of_keepsAll I.keeps.all fresh⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv1 =>
  cases rv1 with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  obtain ⟨v0m, ht0, VA1, ⟨K1, -, fresh1, next1, dead1⟩, -⟩ := hp1
  have cap0 : v0m.raw.cap = v.raw.cap := TbcDs.Vec.truncate_cap h.rep ht0
  -- `clear()` wrote `size_` alone: the unwind keeps the rest of `this`.
  have I1s : Inv [(.ptr pb (off + 16) 0, 8)] (fun _ => False) m M1 ([] ++ L) :=
    (I.weaken (by simp) (by simp)).call (KeepsOut.of_keeps K1 ⟨8, by simp, Nat.le_refl _⟩) dead1 fresh1 next1
  have I1 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m M1 ([] ++ L) :=
    I1s.weaken' (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr
        exact Or.inl ⟨_, List.mem_cons_self, within_ptr (by omega) (by omega)⟩) fun _ h => h
  have stR1 : P.step o { mem := M1, made := k1, stack := [F operator_Fn_6 L 4 0], status := .ret none } =
      St M1 k1 (F operator_Fn_6 L 4 1) := step_resume rfl
  have mvK1 : ∀ {y c ty u}, Val M (F operator_Fn_6 L 4 0) y c ty u → m.next ≤ c → c < M.next →
      Val M1 (F operator_Fn_6 L 4 1) y c ty u := fun hv le lt =>
    (hv.of_keeps K1 lt fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v01 := mvK1 v0 (by omega) (by omega)
  have v11 := mvK1 v1 (by omega) (by omega)
  -- `reserve(other.size_)`.
  have VQ1 := otherAt _ _ _ (fun _ h => h.elim) I1
  obtain ⟨M1a, opS, hlS, -, nxS, -, -⟩ := operand_field (k := 16) v11.loc v11.own v11.read
    ((I1.keeps.root qb nr' qlt id root').canRead qoff) VQ1.size
  have VA1a : VecAt M1a pb off v0m [] := VA1.of_keepsAll (fun _ _ => Keeps.of_load hlS) I1.fresh
  obtain ⟨n2, r2, M2, ⟨hp2, gr2⟩, ha2⟩ := call_rule_oracle (o := o) (s := St M1 k1 (F operator_Fn_6 L 4 1)) (dest := none)
    (reserve_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_rl pb off v0m [] w.size) rfl rfl rfl
    (by simp only [Mem.operands, v01.operand, opS, Res.ok_bind, Res.pure_eq]) found_rs
    ⟨(I1.load hlS).fresh, rfl, VA1a, by omega⟩
  have R2 := (show Reach P o (St M k (F operator_Fn_6 L 4 0)) _ from ⟨n1, hs1⟩).step stR1
  -- `this`'s storage, as `m` held it, up to `reserve`.
  have ownsA : ∀ hb, Owns M1a pb off hb ↔ Owns m pb off hb := fun hb => by
    unfold Owns
    rw [read_of_load hlS, K1.read pb _ 0 .ptr (by omega) (fun _ _ _ e => by cases e; right; left; simp [ptr_width]),
      I.keeps.read pb _ 0 .ptr plt id (by simp)]
  cases r2 with
  | trap => exact hp2.elim
  | unwind e =>
    -- `reserve` threw: it unwinds out of `operator=`.
    obtain ⟨gt, he, VA2, ka, fresh2, dead2, next2⟩ := hp2
    have hs2 := ha2.unwind_eq
    rw [unwindInto_out rfl] at hs2
    have I2 : Inv [(.ptr pb off 0, 32)] (fun _ => False) m M2 ([] ++ L) :=
      (I1.load hlS).call (KeepsOut.of_all ka) dead2 fresh2 next2
    obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := F operator_Fn_6 L 4 1) rfl
    obtain ⟨kS, -, -, -⟩ := ((I1s.load hlS).call (KeepsOut.of_all ka) dead2 fresh2 next2).release
      (fr := F operator_Fn_6 L 4 1) rfl
    have VF : VecAt (M2.release (F operator_Fn_6 L 4 1)) pb off v0m [] :=
      VA2.of_eq (release_low I2.above plt) fun hb ow => release_low I2.above (by
        have h1 : Owns M1a pb off hb := by
          unfold Owns at ow ⊢; rw [(ka .null 0).read pb _ 0 .ptr (by omega) (fun _ _ _ e => by cases e)] at ow; exact ow
        exact ((h.owns_ne ((ownsA hb).1 h1)).2.lt fresh))
    refine (R2.trans ⟨n2, hs2⟩).done (r := .unwind e) ⟨rfl, rfl⟩ ⟨⟨self, same, by rw [cap0] at gt; exact gt, ?_,
      ⟨v0m, ht0, VF⟩, otherK _ _ (fun _ h => h.elim) kF, kS, freshF, deadF, nextF⟩, gr2⟩
    rcases he with ⟨he, big⟩ | ⟨he, ok⟩
    · exact Or.inr ⟨he, big⟩
    · exact Or.inl ⟨he, ok⟩
  | ret rv2 =>
  cases rv2 with
  | some _ => exact hp2.elim
  | none =>
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  obtain ⟨v2m, hres, VA2, mem2, KO2, freed2, ownsGe2, ld2, fresh2, alive2, next2⟩ := hp2
  have stR2 : P.step o { mem := M2, made := k2, stack := [F operator_Fn_6 L 4 1], status := .ret none } =
      St M2 k2 (F operator_Fn_6 L 4 2) := step_resume rfl
  have R3 := (R2.trans ⟨n2, hs2⟩).step stR2
  have nA : M1a.next = M1.next := nxS
  have I1a : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m M1a ([] ++ L) :=
    (I1.load hlS).weaken (by simp) fun _ h => h.elim
  have v01a : Val M1a (F operator_Fn_6 L 4 1) 0 m.next .ptr (.ptr pb off 0) := v01.of_load hlS
  have v11a : Val M1a (F operator_Fn_6 L 4 1) 1 (m.next + 1) .ptr (.ptr qb qoff 0) := v11.of_load hlS
  -- What `reserve` left: the blocks `H` it allocated, `this`'s storage.
  obtain ⟨H, I2, hdH, Hge, ownsH, roomF, growF, cap2eq⟩ : ∃ H : List Nat,
      Inv [(.ptr pb off 0, 32)] (Owns m pb off) m M2 (H ++ L) ∧ (∀ b ∈ H, b ∉ L) ∧ (∀ b ∈ H, M1a.next ≤ b) ∧
      (∀ b ∈ H, Owns M2 pb off b) ∧ (w.size ≤ v.raw.cap → H = [] ∧ ∀ hb, Owns M2 pb off hb ↔ Owns m pb off hb) ∧
      (v.raw.cap < w.size → (∀ hb, Owns m pb off hb → (M2.blocks hb).alive = false) ∧
        ∀ hb, Owns M2 pb off hb → M1a.next ≤ hb) ∧ v2m.raw.cap = max v.raw.cap w.size := by
    by_cases room : w.size ≤ v.raw.cap
    · have ld := ld2 (by rw [cap0]; exact room)
      have hv2 : v2m = v0m := by
        unfold TbcDs.Vec.reserve at hres; rw [ite_eq_left (by rw [cap0]; exact room)] at hres; cases hres; rfl
      subst hv2
      refine ⟨[], I1a.loadsP ld, by simp, by simp, by simp, fun _ => ⟨rfl, fun hb => ?_⟩, fun lt => absurd lt (by omega),
        by rw [cap0]; omega⟩
      have := ownsA hb
      unfold Owns at this ⊢
      rw [ld.read pb _ 0 .ptr (by omega)]; exact this
    · have gt : v0m.raw.cap < w.size := by rw [cap0]; omega
      rw [reserve_grown VA1a.rep gt] at hres
      cases hres
      obtain ⟨it2, ri2, hi2⟩ := VA2.items
      obtain ⟨hbN, rfl, -, ha2⟩ : ∃ hb, it2 = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr M2 hb (grownRaw v0m w.size) := by
        rcases hi2 with ⟨-, c0⟩ | hi2
        · exfalso; simp [grownRaw] at c0; omega
        · exact hi2
      have le := ownsGe2 gt hbN ri2
      have only : ∀ b, M1a.next ≤ b → (M2.blocks b).alive = true → b = hbN := fun b le' alv => by
        have ow := alive2 b le' alv
        unfold Owns at ow; rw [ri2] at ow; cases ow; rfl
      refine ⟨[hbN], Inv.grown I1a (KO2.weaken (by simp) fun b o => (ownsA b).1 o) fresh2 only le (ha2.lt fresh2),
        by simp; intro hm; have := I1a.below hbN (List.mem_append_right _ hm); omega, by simp; exact le,
        by simp; exact ri2, fun r => absurd r (by omega), fun _ => ⟨fun hb ow => freed2 gt hb ((ownsA hb).2 ow),
          ownsGe2 gt⟩, by simp [grownRaw]; omega⟩
  -- `live 13`, `live 14`, `0` into the latter, then into the former: `index = 0`.
  obtain ⟨m3, st3, sl13, I3, n3, e3⟩ := hlive (P := P) (o := o) (k := k2) (fn := operator_Fn_6) (H := H) (b := 4)
    (i := 2) (x := 13) (ty := u64) I2 rfl (lk 13 (by decide) (by decide)) rfl
  generalize hL3 : L.set 13 M2.next = L3 at st3 sl13 I3
  have g3 : ∀ y, y ≠ 13 → L3[y]? = L[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m4, st4, sl14, I4, n4, e4⟩ := hlive (P := P) (o := o) (k := k2) (fn := operator_Fn_6) (H := H) (b := 4)
    (i := 3) (x := 14) (ty := u64) I3 rfl (by rw [g3 14 (by decide)]; exact lk 14 (by decide) (by decide)) rfl
  generalize hL4 : L3.set 14 m3.next = L4 at st4 sl14 I4
  have g4 : ∀ y, y ≠ 14 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m5, st5, I5, v14, n5, o5⟩ := hassign (P := P) (o := o) (k := k2) (fn := operator_Fn_6) (H := H) (b := 4)
    (i := 4) (x := 14) (ty := u64) (m := m4) I4 sl14 (by omega) rfl (rvalue_cast_eq (int_const 0) zero_wrap) rfl
  have sl135 : Slot m5 (F operator_Fn_6 L4 4 5) 13 M2.next u64 :=
    smv (smv (L' := L4) (b' := 4) (i' := 4) sl13 (g4 13 (by decide)) (e4 _ (by omega) (by omega))) rfl (o5 _ (by omega))
  obtain ⟨m6, st6, I6, v13, n6, o6⟩ := hassign (P := P) (o := o) (k := k2) (fn := operator_Fn_6) (H := H) (b := 4)
    (i := 5) (x := 13) (ty := u64) (m := m5) I5 sl135 (by omega) rfl (rvalue_use v14.operand) (holds64 (by decide))
  have stG : P.step o (St m6 k2 (F operator_Fn_6 L4 4 6)) = St m6 k2 (F operator_Fn_6 L4 5 0) := step_goto' rfl
  have R6 := ((((R3.step st3).step st4).step st5).step st6).step stG
  have hn2 := I2.next
  have eq6 : ∀ c, c < M2.next → c ≠ m.next + 13 → c ≠ m.next + 14 → m6.blocks c = M2.blocks c := fun c lt c13 c14 => by
    rw [o6 _ (by omega), o5 _ (by omega), e4 _ c14 (by omega), e3 _ c13 (by omega)]
  have mv6 : ∀ {y c ty u}, Val M2 (F operator_Fn_6 L 4 2) y c ty u → y ≠ 13 → y ≠ 14 → c < M2.next →
      c ≠ m.next + 13 → c ≠ m.next + 14 → Val m6 (F operator_Fn_6 L4 5 0) y c ty u := fun hv n13 n14 lt c13 c14 =>
    vmv hv (by rw [g4 _ n14, g3 _ n13]) (eq6 _ lt c13 c14)
  have mv2 : ∀ {y c ty u}, Val M1a (F operator_Fn_6 L 4 1) y c ty u → m.next ≤ c → c < M1a.next →
      Val M2 (F operator_Fn_6 L 4 2) y c ty u := fun hv le lt =>
    (hv.of_keepsOut KO2 lt (fun ow => by have := (h.owns_ne ((ownsA _).1 ow)).2.lt fresh; omega) (fun r hr => by
      simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega)).retarget rfl rfl
  have v06 := mv6 (mv2 v01a (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega) (by omega)
  have v16 := mv6 (mv2 v11a (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega) (by omega)
  have v136 : Val m6 (F operator_Fn_6 L4 5 0) 13 M2.next u64 (.int ((0 : Nat) : Int)) := v13.retarget rfl rfl
  -- The model, and `this`'s fields after `reserve`.
  obtain ⟨v', hma, rep', -, capv'⟩ := TbcDs.Vec.moveAssign_rep h.rep h'.rep false
  have capv : v'.raw.cap = v2m.raw.cap := by rw [capv' rfl, ← h'.rep.1, cap2eq]
  obtain ⟨it2, ri2, hi2⟩ := VA2.items
  have hdr0 : m6.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    rw [read_of_block_eq (eq6 pb (by omega) (by omega) (by omega)), mem2, read_of_load hlS,
      K1.read pb _ 0 .ptr (by omega) (fun _ _ _ e => by cases e; right; left; simp [ptr_width]),
      I.keeps.read pb _ 0 .ptr plt id (by simp)]
  have hdr8 : m6.read (.ptr pb (off + 8) 0) .ptr = some it2 := by
    rw [read_of_block_eq (eq6 pb (by omega) (by omega) (by omega))]; exact ri2
  have hdr24 : m6.read (.ptr pb (off + 24) 0) u64 = some (.int v'.raw.cap) := by
    rw [read_of_block_eq (eq6 pb (by omega) (by omega) (by omega)), capv]; exact VA2.cap
  have Hlt : ∀ b ∈ H, b < M2.next := fun b hb => ((VA2.owns_ne (ownsH b hb)).2).lt fresh2
  have hdL4 : ∀ b ∈ H, b ∉ L4 := fun b hb => by
    have := Hlt b hb
    rw [← hL4, ← hL3]; exact Inv.not_mem_set (Inv.not_mem_set (hdH b hb) (by omega)) (by omega)
  -- `this`'s storage, if any, apart from `other`'s.
  have hsq : ∀ hs, it2 = .ptr hs 0 0 → ¬Owns m qb qoff hs ∧ hs ≠ qb ∧ (hs < m.next ∨ hs ∈ H) ∧
      (Owns m pb off hs ∨ M1a.next ≤ hs) := fun hs e => by
    have ow : Owns M2 pb off hs := by unfold Owns; rw [ri2, e]
    by_cases room : w.size ≤ v.raw.cap
    · have o' := (roomF room).2 hs |>.1 ow
      have hlt := (h.owns_ne o').2.lt fresh
      exact ⟨fun oq => apart.2.2.2 hs hs o' oq rfl, fun e' => apart.2.1 hs o' e', Or.inl hlt, Or.inl o'⟩
    · have ge := (growF (by omega)).2 hs ow
      have alv : (M2.blocks hs).alive = true := ((VA2.owns_ne ow).2).own.1
      have inH : hs ∈ H := by
        rcases List.mem_append.1 (I2.conf hs (by omega) alv) with h1 | h1
        · exact h1
        · have := I1a.below hs (List.mem_append_right _ (by rw [← hL3] at *; exact h1)); omega
      exact ⟨fun oq => by have := (h'.owns_ne oq).2.lt fresh; omega, by omega, Or.inr inH, Or.inr ge⟩
  have ownsM2 : ∀ b, Owns m6 pb off b ↔ Owns M2 pb off b := fun b => by unfold Owns; rw [hdr8, ri2]
  by_cases z : w.size = 0
  · -- No value: the loop ends at once.
    have hl0 : l' = [] := List.eq_nil_of_length_eq_zero (by rw [← h'.rep.1]; exact z)
    have l415 : L4[15]? = some (m.next + 15) := by
      rw [g4 15 (by decide), g3 15 (by decide)]; exact lk 15 (by decide) (by decide)
    obtain ⟨m7, st7, sl15, I7, n7, e7⟩ := hlive (P := P) (o := o) (k := k2) (fn := operator_Fn_6) (H := H) (b := 5)
      (i := 0) (x := 15) (ty := bool) I6 rfl l415 rfl
    generalize hL7 : L4.set 15 m6.next = L7 at st7 sl15 I7
    have g7 : ∀ y, y ≠ 15 → L7[y]? = L4[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
    have mv7 : ∀ {y c ty u}, Val m6 (F operator_Fn_6 L4 5 0) y c ty u → y ≠ 15 → c < m6.next → c ≠ m.next + 15 →
        Val m7 (F operator_Fn_6 L7 5 1) y c ty u := fun hv ne lt c15 => vmv hv (g7 _ ne) (e7 _ c15 (by omega))
    have v17 := mv7 v16 (by decide) (by omega) (by omega)
    have v137 := mv7 v136 (by decide) (by omega) (by omega)
    have VQ7 := otherAt _ _ _ (fun _ h => h) I7
    obtain ⟨m7a, opS7, hlS7, -, nx7a, -, -⟩ := operand_field (k := 16) v17.loc v17.own v17.read
      ((I7.keeps.root qb nr' qlt nq root').canRead qoff) VQ7.size
    obtain ⟨m8, st8, I8, v15, n8, o8⟩ := hassign (P := P) (o := o) (k := k2) (fn := operator_Fn_6) (H := H) (b := 5)
      (i := 1) (x := 15) (ty := bool) (m := m7) (I7.load hlS7) (sl15.of_load hlS7) (by omega) rfl
      (rvalue_binop' v137.int (int_of_operand opS7) (lt_eval (by omega) (by omega))) (by split <;> rfl)
    have stB : P.step o (St m8 k2 (F operator_Fn_6 L7 5 2)) = St m8 k2 (F operator_Fn_6 L7 8 0) := by
      rw [step_branch' rfl v15.int]; simp [z]
    have hn6 := I6.next
    have rd8 : ∀ c o' ty, c < m6.next → c ≠ m.next + 15 → m8.read (.ptr c o' 0) ty = m6.read (.ptr c o' 0) ty :=
      fun c o' ty lt c15 => by
        rw [read_of_block_eq (o8 _ (by omega)), read_of_load hlS7, read_of_block_eq (e7 _ c15 (by omega))]
    have to8 : ∀ {y c ty u}, Val m7 (F operator_Fn_6 L7 5 1) y c ty u → c ≠ m6.next →
        Val m8 (F operator_Fn_6 L7 8 0) y c ty u := fun hv ne => vmv (hv.of_load hlS7) rfl (o8 _ ne)
    have itemsF : Items m8 pb it2 v'.raw := by
      rcases hi2 with ⟨e, c0⟩ | ⟨hs, e, ne, ha⟩
      · exact Or.inl ⟨e, by rw [capv]; exact c0⟩
      · subst e
        obtain ⟨-, -, hsH, -⟩ := hsq hs rfl
        have hs1 : hs < m.next ∨ M1a.next ≤ hs := by rcases hsH with h1 | h1; exact Or.inl h1; exact Or.inr (Hge hs h1)
        have hsM2 : hs < M2.next := ha.lt fresh2
        have a6 : HeapArr m6 hs v2m.raw := ha.of_eq (eq6 hs hsM2 (by omega) (by omega))
        have a7 : HeapArr m7 hs v2m.raw := a6.of_eq (e7 _ (by omega) (by omega))
        have a8 : HeapArr m8 hs v2m.raw := (a7.of_eq (Mem.Own.load_eq a7.own hlS7)).of_eq (o8 _ (by omega))
        refine Or.inr ⟨hs, rfl, ne, heapArr_sub a8 capv fun j x hx => ?_⟩
        rw [rep'.2.2 j, hl0] at hx; cases hx
    refine (((R6.step st7).step st8).step stB).fin (mv_tail P nfr found_f2 found_d found_re (it8 := it2) fresh h h'
      apart self same hma rep' I8 (fun b hb => by
        have := Hlt b hb; rw [← hL7]; exact Inv.not_mem_set (hdL4 b hb) (by omega))
      (to8 (mv7 v06 (by decide) (by omega) (by omega)) (by omega)) (to8 v17 (by omega))
      (by rw [rd8 pb _ _ (by omega) (by omega)]; exact hdr0) (by rw [rd8 pb _ _ (by omega) (by omega)]; exact hdr8)
      itemsF (fun hs e => let q := hsq hs e; ⟨q.1, q.2.1, q.2.2.1⟩)
      (by rw [rd8 pb _ _ (by omega) (by omega)]; exact hdr24) (by rw [capv]; exact VA2.bound) (fun room => ⟨fun hb => ?_,
        (roomF room).1⟩) (fun lt => absurd lt (by omega)))
    have e1 : Owns m8 pb off hb ↔ Owns m6 pb off hb := by unfold Owns; rw [rd8 pb _ _ (by omega) (by omega)]
    exact e1.trans ((ownsM2 hb).trans ((roomF room).2 hb))
  · -- Values: the loop moves each into `this`'s storage `hs`, from `other`'s `hq`.
    have pos : 0 < w.size := by omega
    obtain ⟨hs, rfl, hsp, ha2'⟩ : ∃ hs, it2 = .ptr hs 0 0 ∧ hs ≠ pb ∧ HeapArr M2 hs v2m.raw := by
      rcases hi2 with ⟨-, c0⟩ | hi2
      · exfalso; rw [cap2eq] at c0; omega
      · exact hi2
    obtain ⟨nqs, nsq, hsH, hsc'⟩ := hsq hs rfl
    obtain ⟨it', ri', hi'⟩ := h'.items
    obtain ⟨hq, rfl, hqq, haq⟩ : ∃ hq, it' = .ptr hq 0 0 ∧ hq ≠ qb ∧ HeapArr m hq w.raw := by
      rcases hi' with ⟨-, c0⟩ | hi'
      · exfalso; have := h'.rep.2.1; omega
      · exact hi'
    have oq : Owns m qb qoff hq := ri'
    have hqlt := haq.lt fresh
    have hsM2 := ha2'.lt fresh2
    have hsl : hs < m.next ∨ m.next + 19 ≤ hs := by
      rcases hsc' with h1 | h1
      · exact Or.inl ((h.owns_ne h1).2.lt fresh)
      · exact Or.inr (by omega)
    have C' : LCtx m pb off qb qoff w l' hs hq M2.next nr nr' := by
      refine ⟨fresh, plt, root, fits, npb, h', root', fits', apart.1, ri', haq, apart.2.2.1 hq oq, hqq, nq,
        fun ow => apart.2.2.2 hq hq ow oq rfl, hsp, nsq, ?_, ?_, hsl, by omega, by omega⟩
      · rcases hsc' with o' | ge
        · exact apart.2.2.2 hs hq o' oq
        · omega
      · rcases hsc' with o' | ge
        · exact Or.inl o'
        · exact Or.inr (by omega)
    have hs6 : m6.blocks hs = M2.blocks hs := eq6 hs hsM2 (by omega) (by omega)
    have A0 : LoopAt m m6 m6 L4 H 5 0 0 pb off qb qoff w l' hs M2.next v2m.raw.cap := by
      refine ⟨I6, v06, v16, v136, fun y h1 h2 => ⟨m.next + y, by
          rw [g4 y (by omega), g3 y (by omega)]; exact lk y (by omega) (by omega), by omega, by omega, by omega⟩,
        Nat.zero_le _, by rw [cap2eq]; omega, KeepsOut.refl, hdr8, Mem.Own.of_block_eq hs6 ha2'.own,
        by rw [hs6]; exact ha2'.heap, by rw [hs6]; exact ha2'.size, fun j x lt _ => absurd lt (by omega), fun b hb => ?_,
        hdL4⟩
      have ow := ownsH b hb
      unfold Owns at ow; rw [ri2] at ow; cases ow; rfl
    obtain ⟨M8, L8, k8, R8, A8⟩ := loop_run P found_r found_c (o := o) C' (w.size - 0) 0 m6 L4 k2 rfl A0
    have nhs : ¬(pb = hs) := fun e => hsp e.symm
    have ownsF : ∀ b, Owns M8 pb off b ↔ Owns m6 pb off b := fun b => by unfold Owns; rw [A8.r8, hdr8]
    have itemsF : Items M8 pb (.ptr hs 0 0) v'.raw := by
      refine Or.inr ⟨hs, rfl, hsp, A8.own, A8.heap, by rw [A8.size, capv], fun j x lt hx => ?_⟩
      have hx' : l'[j]? = some x := by rw [← rep'.2.2 j]; exact hx
      have jl : j < w.size := by
        rw [h'.rep.1]
        rcases Nat.lt_or_ge j l'.length with h1 | h1
        · exact h1
        · rw [List.getElem?_eq_none h1] at hx'; cases hx'
      have rd := A8.done j x jl hx'
      exact ⟨rd, read_holds rd⟩
    refine (R6.trans R8).fin (mv_tail P nfr found_f2 found_d found_re (it8 := .ptr hs 0 0) fresh h h' apart self same
      hma rep' A8.inv A8.notin A8.v0 A8.v1
      (by rw [A8.kl.read pb off 0 .ptr plt nhs (by simp)]; exact hdr0) A8.r8 itemsF
      (fun hs' e => by cases e; exact ⟨nqs, nsq, hsH⟩)
      (by rw [A8.kl.read pb _ 0 u64 plt nhs (by simp)]; exact hdr24) (by rw [capv]; exact VA2.bound)
      (fun room => ⟨fun hb => (ownsF hb).trans ((ownsM2 hb).trans ((roomF room).2 hb)), (roomF room).1⟩)
      (fun lt => ⟨fun hb ow => ?_, fun hb ow => ?_, fun b hb => ?_⟩))
    · have hlt := (h.owns_ne ow).2.lt fresh
      have d2 := (growF lt).1 hb ow
      exact A8.kl.dead hb hlt (by rw [eq6 hb (by omega) (by omega) (by omega)]; exact d2)
    · have := (growF lt).2 hb ((ownsM2 hb).1 ((ownsF hb).1 ow)); omega
    · have e := A8.hH b hb; subst e
      exact A8.r8

set_option maxHeartbeats 8000000 in
/-- `operator=(Vec&&)`'s triple, and under an oracle that `Grants` it throws only when the source's size
passes the maximum count. -/
theorem move_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_rl : P.find reallocateFn.name = some reallocateFn) (found_rs : P.find reserveFn.name = some reserveFn)
    (found_re : P.find releaseFn.name = some releaseFn) (found_cl : P.find clearFn.name = some clearFn)
    (found_tr : P.find truncateFn.name = some truncateFn) (found_x : P.find exchangeFn.name = some exchangeFn)
    (found_xx : P.find __exchangeFn.name = some __exchangeFn) (found_x2 : P.find exchangeFn_2.name = some exchangeFn_2)
    (found_xx2 : P.find __exchangeFn_2.name = some __exchangeFn_2)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (qb qoff : Nat) (w : TbcDs.Vec Int) (l' : List Int)
    (ab ao ab' ao' : Nat) :
    TripleO P operator_Fn_6 (MovePre pb off v l qb qoff w l' ab ao ab' ao')
      (fun o m vs r m' => MovePost pb off v l qb qoff w l' ab ao ab' ao' m vs r m' ∧ (w.size ≤ maxCount → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, h', al, al', rel⟩
  subst hvs
  have plt := h.lt fresh
  have qlt := h'.lt fresh
  obtain ⟨nr, root, fits⟩ := h.root
  obtain ⟨nr', root', fits'⟩ := h'.root
  obtain ⟨at0, ra, ala, aol⟩ := al
  obtain ⟨at0', ra', ala', aol'⟩ := al'
  have alt : ab < m.next := Nat.lt_of_not_le fun le => by rw [fresh ab le] at ala; cases ala
  have alt' : ab' < m.next := Nat.lt_of_not_le fun le => by rw [fresh ab' le] at ala'; cases ala'
  have acc : operator_Fn_6.accepts [.ptr pb off 0, .ptr qb qoff 0] = true := by
    simp [Func.accepts, operator_Fn_6, MemTy.admits]
  have v0 : Val (m.allocLocals operator_Fn_6.locals [.ptr pb off 0, .ptr qb qoff 0]).1
      (F operator_Fn_6 (List.range' m.next 19) 0 0) 0 m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals operator_Fn_6.locals [.ptr pb off 0, .ptr qb qoff 0]).1
      (F operator_Fn_6 (List.range' m.next 19) 0 0) 1 (m.next + 1) .ptr (.ptr qb qoff 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals operator_Fn_6.locals [.ptr pb off 0, .ptr qb qoff 0]).1
      (List.range' m.next 19) := Inv.enter fresh
  have nextE : (m.allocLocals operator_Fn_6.locals [.ptr pb off 0, .ptr qb qoff 0]).1.next = m.next + 19 := by
    rw [enter_next]; rfl
  have lowE : ∀ b, b < m.next → (m.allocLocals operator_Fn_6.locals [.ptr pb off 0, .ptr qb qoff 0]).1.blocks b =
      m.blocks b := fun b lt => enter_low lt
  rw [enter_call k acc]
  change Fin P orc (St _ k (F operator_Fn_6 (List.range' m.next 19) 0 0)) (fun r m' => MovePost pb off v l qb qoff w l'
    ab ao ab' ao' m [.ptr pb off 0, .ptr qb qoff 0] r m' ∧ (w.size ≤ maxCount → Granted orc r))
  generalize (m.allocLocals operator_Fn_6.locals [.ptr pb off 0, .ptr qb qoff 0]).1 = mE at v0 v1 I0 nextE lowE ⊢
  generalize hL0 : List.range' m.next 19 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 19 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  -- `live 2`, `this == &other` into it.
  obtain ⟨m1, st1, sl2, I1, n1, e1⟩ := hlive (P := P) (o := orc) (k := k) (fn := operator_Fn_6) (H := []) (b := 0)
    (i := 0) (x := 2) (ty := bool) I0 rfl (l0 2 (by decide)) rfl
  generalize hL1 : L0.set 2 mE.next = L1 at st1 sl2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F operator_Fn_6 L1 0 1) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F operator_Fn_6 L1 0 1) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  have rootI : ∀ (mm : Mem) (LL : List Nat), Inv [] (fun _ => False) m mm LL → mm.Root pb nr ∧ mm.Root qb nr' :=
    fun mm LL I => ⟨I.keeps.root pb nr plt id root, I.keeps.root qb nr' qlt id root'⟩
  have r1 := rootI _ _ I1
  obtain ⟨m2, st2, I2, v2, n2, o2⟩ := hassign (P := P) (o := orc) (k := k) (fn := operator_Fn_6) (H := []) (b := 0)
    (i := 1) (x := 2) (ty := bool) (m := m1) I1 sl2 (by omega) rfl
    (rvalue_ptrcmp' v01.operand v11.operand (ptrCmp_obj r1.1.1 r1.2.1 (by rw [r1.1.2.1]; omega)
      (by rw [r1.2.2.1]; omega))) (by split <;> rfl)
  have R2 := (Reach.one st1).step st2
  by_cases self : pb = qb ∧ off = qoff
  · -- `this == &other`: `return *this`.
    have stB : P.step orc (St m2 k (F operator_Fn_6 L1 0 2)) = St m2 k (F operator_Fn_6 L1 1 0) := by
      rw [step_branch' rfl v2.int]; simp [self]
    have stE : P.step orc (St m2 k (F operator_Fn_6 L1 1 0)) =
        { mem := m2.release (F operator_Fn_6 L1 1 0), made := k, stack := [], status := .ret (some (.ptr pb off 0)) } :=
      step_ret' rfl (vmv v01 rfl (o2 _ (by omega))).operand
    obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := F operator_Fn_6 L1 1 0) rfl
    exact ((R2.step stB).step stE).done (r := .ret (some (.ptr pb off 0))) ⟨rfl, rfl⟩
      ⟨⟨rfl, freshF, nextF, Or.inl ⟨self.1, self.2, Loads.of_all kF.all freshF nextF deadF⟩⟩, fun _ _ _ e => by cases e⟩
  have stB : P.step orc (St m2 k (F operator_Fn_6 L1 0 2)) = St m2 k (F operator_Fn_6 L1 2 0) := by
    rw [step_branch' rfl v2.int]; simp [self]
  have apart : Apart2 m pb off qb qoff := by rcases rel with h1 | h1; exact absurd h1 self; exact h1
  -- `live 3`, `memory_ == other.memory_` into it.
  obtain ⟨m3, st3, sl3, I3, n3, e3⟩ := hlive (P := P) (o := orc) (k := k) (fn := operator_Fn_6) (H := []) (b := 2)
    (i := 0) (x := 3) (ty := bool) I2 rfl (by rw [g1 3 (by decide)]; exact l0 3 (by decide)) rfl
  generalize hL3 : L1.set 3 m2.next = L3 at st3 sl3 I3
  have g3 : ∀ y, y ≠ 3 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 : Val m3 (F operator_Fn_6 L3 2 1) 0 m.next .ptr (.ptr pb off 0) :=
    vmv (vmv (b' := 2) (i' := 0) v01 rfl (o2 _ (by omega))) (g3 0 (by decide)) (e3 _ (by omega) (by omega))
  have v13 : Val m3 (F operator_Fn_6 L3 2 1) 1 (m.next + 1) .ptr (.ptr qb qoff 0) :=
    vmv (vmv (b' := 2) (i' := 0) v11 rfl (o2 _ (by omega))) (g3 1 (by decide)) (e3 _ (by omega) (by omega))
  have r3 := rootI _ _ I3
  obtain ⟨m3a, opA, hlA, -, nxA, -, -⟩ := operand_field (k := 0) v03.loc v03.own v03.read (r3.1.canRead off)
    (by rw [Nat.add_zero, I3.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ra)
  obtain ⟨m3b, opB, hlB, -, nxB, -, -⟩ := operand_field (k := 0) (v13.of_load hlA).loc (v13.of_load hlA).own
    (v13.of_load hlA).read (((rootI _ _ (I3.load hlA)).2).canRead qoff)
    (by rw [Nat.add_zero, (I3.load hlA).keeps.read qb _ 0 .ptr qlt id (by simp)]; exact ra')
  have shp : ∀ c, c < m.next → (m3b.blocks c).alive = (m.blocks c).alive ∧ (m3b.blocks c).size = (m.blocks c).size :=
    fun c lt => by
      rw [(load_shape hlB c).1, (load_shape hlB c).2, (load_shape hlA c).1, (load_shape hlA c).2,
        e3 _ (by omega) (by omega), o2 _ (by omega), e1 _ (by omega) (by omega), lowE c lt]
      exact ⟨rfl, rfl⟩
  obtain ⟨m4, st4, I4, v3, n4, o4⟩ := hassign (P := P) (o := orc) (k := k) (fn := operator_Fn_6) (H := []) (b := 2)
    (i := 1) (x := 3) (ty := bool) (m := m3) ((I3.load hlA).load hlB) ((sl3.of_load hlA).of_load hlB) (by omega) rfl
    (rvalue_ptrcmp' opA opB (ptrCmp_obj (by rw [(shp ab alt).1]; exact ala) (by rw [(shp ab' alt').1]; exact ala')
      (by rw [(shp ab alt).2]; exact aol) (by rw [(shp ab' alt').2]; exact aol'))) (by split <;> rfl)
  have R4 := ((R2.step stB).step st3).step st4
  have mv4 : ∀ {y c ty w}, Val m3 (F operator_Fn_6 L3 2 1) y c ty w → c ≠ m2.next → Val m4 (F operator_Fn_6 L3 2 2) y c ty w :=
    fun hv ne => vmv ((hv.of_load hlA).of_load hlB) rfl (o4 _ ne)
  have lk3 : ∀ y, 4 ≤ y → y < 19 → L3[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g3 y (by omega), g1 y (by omega)]; exact l0 y h2
  have hn4 := I4.next
  by_cases same : ab = ab' ∧ ao = ao'
  · have stB2 : P.step orc (St m4 k (F operator_Fn_6 L3 2 2)) = St m4 k (F operator_Fn_6 L3 3 0) := by
      rw [step_branch' rfl v3.int]; simp [same]
    exact (R4.step stB2).fin (mv_same P nfr found_f2 found_d found_re found_x found_xx found_x2 found_xx2
      ⟨fresh, h, h', apart, I4, (mv4 v03 (by omega)).retarget rfl rfl, (mv4 v13 (by omega)).retarget rfl rfl, lk3,
        by omega⟩ self same)
  · have stB2 : P.step orc (St m4 k (F operator_Fn_6 L3 2 2)) = St m4 k (F operator_Fn_6 L3 4 0) := by
      rw [step_branch' rfl v3.int]; simp [same]
    exact (R4.step stB2).fin (mv_diff P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_rl found_rs
      found_re found_cl found_tr found_c
      ⟨fresh, h, h', apart, I4, (mv4 v03 (by omega)).retarget rfl rfl, (mv4 v13 (by omega)).retarget rfl rfl, lk3,
        by omega⟩ self same)

theorem move_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_rl : P.find reallocateFn.name = some reallocateFn) (found_rs : P.find reserveFn.name = some reserveFn)
    (found_re : P.find releaseFn.name = some releaseFn) (found_cl : P.find clearFn.name = some clearFn)
    (found_tr : P.find truncateFn.name = some truncateFn) (found_x : P.find exchangeFn.name = some exchangeFn)
    (found_xx : P.find __exchangeFn.name = some __exchangeFn) (found_x2 : P.find exchangeFn_2.name = some exchangeFn_2)
    (found_xx2 : P.find __exchangeFn_2.name = some __exchangeFn_2)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (qb qoff : Nat) (w : TbcDs.Vec Int) (l' : List Int)
    (ab ao ab' ao' : Nat) :
    Triple P operator_Fn_6 (MovePre pb off v l qb qoff w l' ab ao ab' ao') (MovePost pb off v l qb qoff w l' ab ao ab' ao') :=
  (move_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_rl found_rs found_re found_cl found_tr
    found_x found_xx found_x2 found_xx2 found_c pb off v l qb qoff w l' ab ao ab' ao').triple fun _ _ _ _ _ h => h.1

/-! ## Over the lowered program -/

/-- What the move assignment calls beyond `VecExtend.Finds`, as the lowered program holds it. -/
structure MoveFinds : Prop where
  release : program.find releaseFn.name = some releaseFn
  clear : program.find clearFn.name = some clearFn
  truncate : program.find truncateFn.name = some truncateFn
  exchange : program.find exchangeFn.name = some exchangeFn
  exchange' : program.find __exchangeFn.name = some __exchangeFn
  exchange2 : program.find exchangeFn_2.name = some exchangeFn_2
  exchange2' : program.find __exchangeFn_2.name = some __exchangeFn_2
  construct : program.find construct_atFn.name = some construct_atFn

set_option maxHeartbeats 4000000 in
theorem move_finds : MoveFinds :=
  ⟨by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel,
    by decide +kernel, by decide +kernel⟩

theorem move_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (qb qoff : Nat) (w : TbcDs.Vec Int)
    (l' : List Int) (ab ao ab' ao' : Nat) :
    Triple program operator_Fn_6 (MovePre pb off v l qb qoff w l' ab ao ab' ao')
      (MovePost pb off v l qb qoff w l' ab ao ab' ao') :=
  move_correct program finds.malloc finds.free finds.memcpy finds.allocate2 finds.allocate finds.raw finds.relocate
    finds.deallocate2 finds.deallocate finds.reallocate finds.reserve move_finds.release move_finds.clear
    move_finds.truncate move_finds.exchange move_finds.exchange' move_finds.exchange2 move_finds.exchange2'
    move_finds.construct pb off v l qb qoff w l' ab ao ab' ao'

/-- Under an oracle that gives every allocation, the move assignment returns when the source's size is within
the maximum count. -/
theorem move_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (qb qoff : Nat) (w : TbcDs.Vec Int)
    (l' : List Int) (ab ao ab' ao' : Nat) {o : Oracle} (hg : Grants o) (hc : w.size ≤ maxCount) {m : Mem}
    {vs : List Value} (k : Nat) (h : MovePre pb off v l qb qoff w l' ab ao ab' ao' m vs) :
    ∃ n r, (program.run o n (operator_Fn_6.call m vs k)).Ends (.ret r) := by
  obtain ⟨n, r, e, p, gr⟩ := move_oracle program finds.malloc finds.free finds.memcpy finds.allocate2 finds.allocate
    finds.raw finds.relocate finds.deallocate2 finds.deallocate finds.reallocate finds.reserve move_finds.release
    move_finds.clear move_finds.truncate move_finds.exchange move_finds.exchange' move_finds.exchange2
    move_finds.exchange2' move_finds.construct pb off v l qb qoff w l' ab ao ab' ao' o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hc hg x)

end TbcHeap.Lowered.VecMove
