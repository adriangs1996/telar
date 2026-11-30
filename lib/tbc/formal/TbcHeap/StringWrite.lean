import TbcHeap.StringSpec

/-!
# `ds::String<SystemAllocator>`'s writing members

The triples of `setInlineSize`, the constructor `String(memory)`, `release`, the destructor,
`roundedCapacity` and `grownCapacity`, as `TbcHeap/Lowered/DsInt.lean` holds them, against the Pre/Post of
`TbcHeap/StringSpec.lean`. Each takes its callees' triples proven elsewhere as hypotheses.
-/

namespace TbcHeap.Lowered.StringInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits deallocate_correct Mem.Root.canWrite)
open TbcHeap.Lowered.OptionInt (Disjoint)
open TbcHeap.Lowered.VecInt (lt_eval le_eval sub_eval wrap64 mul_eval')

/-- The frame after `live x`, its local `x` the block `n`. -/
private def fput (fr : Frame) (x n : Nat) : Frame := { fr with locals := fr.locals.set x n }.next

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-! ## Steps -/

/-- `live x` then `x = rv`, of a scalar local, `rv` changing nothing: the local holds the value, every
block but its old and new ones as it was. -/
private theorem live_assign {P : Program} {o : Oracle} {k : Nat} {fr : Frame} {m0 m : Mem} {x b : Nat} {ty : MemTy}
    {rv : Rvalue} {v : Value} {rs : List (Value × Nat)} {own : Nat → Prop}
    (I : Inv rs own m0 m fr.locals)
    (hs1 : fr.stmt? = some (.live x)) (h0 : fr.locals[x]? = some b) (ht : fr.func.locals[x]? = some (.val ty))
    (hs2 : fr.next.stmt? = some (.assign (.var x) rv))
    (hr : ((m.endBlock b).alloc (Blk.fresh .«local» ty.width)).rvalue (fput fr x m.next) rv =
      .ok ((m.endBlock b).alloc (Blk.fresh .«local» ty.width), v))
    (adm : ty.admits v = true) :
    ∃ m', P.run o 2 { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [(fput fr x m.next).next], status := .running } ∧
      Val m' (fput fr x m.next).next x m.next ty v ∧
      Inv rs own m0 m' (fr.locals.set x m.next) ∧
      (∀ b', b' ≠ b → b' ≠ m.next → m'.blocks b' = m.blocks b') ∧
      (∀ b', b' < m0.next → m'.blocks b' = m.blocks b') ∧ m'.next = m.next + 1 := by
  have step1 := step_live (P := P) (o := o) (k := k) (more := []) (m := m) hs1 h0 ht
  let fr1 : Frame := fput fr x m.next
  have I1 : Inv rs own m0 ((m.endBlock b).alloc (Blk.fresh .«local» ty.width)) fr1.locals := I.live h0 _
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := (live_slot h0 ht : Slot _ fr1 x m.next ty).store adm
  let m1 := (m.endBlock b).alloc (Blk.fresh .«local» ty.width)
  have step2 : P.step o { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt hs2 (by simp) (exec_assign hr hw)
  have hb : m0.next ≤ b := I.above b (List.mem_of_getElem? h0)
  have hn := I.next
  have eq : ∀ b', b' ≠ b → b' ≠ m.next → m2.blocks b' = m.blocks b' := fun b' n1 n2 => by
    rw [o2 b' n2, Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  refine ⟨m2, by rw [run_two, step1]; exact step2, v2.next,
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by rw [n2]; exact Nat.le_refl _), eq,
    fun b' lt => eq b' (by omega) (by omega), by rw [n2]; rfl⟩

/-- `live x` then `x = g(args)`, the arguments only reading locals: the callee's postcondition, which
must give a value and keep what the frame needs, and the local holding the value. -/
private theorem live_call {P : Program} {o : Oracle} {k : Nat} {fr : Frame} {m0 m M : Mem} {x b : Nat} {ty : MemTy}
    {g : String} {args : List Operand} {vs : List Value} {f : Func} {pre : Mem → List Value → Prop}
    {post : Mem → List Value → Outcome → Mem → Prop} {rs : List (Value × Nat)} {own : Nat → Prop}
    (I : Inv rs own m0 m fr.locals)
    (hs1 : fr.stmt? = some (.live x)) (h0 : fr.locals[x]? = some b) (ht : fr.func.locals[x]? = some (.val ty))
    (hs2 : fr.next.stmt? = some (.call (some (.var x)) g args))
    (hM : M = (m.endBlock b).alloc (Blk.fresh .«local» ty.width))
    (eval : M.operands (fput fr x m.next) args = .ok (M, vs))
    (spec : Triple P f pre post) (found : P.find g = some f) (hpre : pre M vs) (hno : ¬own m.next)
    (hpost : ∀ r m', post M vs r m' → ∃ v, r = .ret (some v) ∧ ty.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next) :
    ∃ n k' v m' m'', P.run o n { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m'', made := k', stack := [(fput fr x m.next).next], status := .running } ∧
      post M vs (.ret (some v)) m' ∧ Val m'' (fput fr x m.next).next x m.next ty v ∧
      Inv rs own m0 m'' (fr.locals.set x m.next) ∧ (∀ b', b' ≠ m.next → m''.blocks b' = m'.blocks b') ∧
      m''.next = m'.next := by
  subst hM
  let fr1 := fput fr x m.next
  have step1 : P.step o { mem := m, made := k, stack := [fr], status := .running } =
      { mem := (m.endBlock b).alloc (Blk.fresh .«local» ty.width), made := k, stack := [fr1], status := .running } :=
    step_live hs1 h0 ht
  have I1 : Inv rs own m0 ((m.endBlock b).alloc (Blk.fresh .«local» ty.width)) fr1.locals := I.live h0 _
  have s1 : Slot ((m.endBlock b).alloc (Blk.fresh .«local» ty.width)) fr1 x m.next ty := live_slot h0 ht
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := o)
    (s := { mem := (m.endBlock b).alloc (Blk.fresh .«local» ty.width), made := k, stack := [fr1], status := .running })
    (dest := some (.var x)) spec rfl rfl hs2 eval found hpre
  obtain ⟨v, rfl, adm, kk, dd, ff, nn⟩ := hpost _ _ hp1
  obtain ⟨k1, hs⟩ := ha1.ret_ex
  have I2 := I1.call kk dd ff nn
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := (s1.of_keepsOut kk (by simp) hno).store adm
  have stepR : P.step o { mem := m1, made := k1, stack := [fr1], status := .ret (some v) } =
      { mem := m2, made := k1, stack := [fr1.next], status := .running } := step_resume_some hs2 hw
  have hn := I.next
  refine ⟨1 + (n1 + 1), k1, v, m1, m2, by rw [run_add, run_one, step1, run_add, hs, run_one]; exact stepR, hp1, v2.next,
    I2.local_ (fun b' lt => o2 b' (by simp at nn; omega)) (f2 I2.fresh) a2 (by rw [n2]; exact Nat.le_refl _), o2, n2⟩

private theorem operands_cons {m : Mem} {fr : Frame} {o : Operand} {os : List Operand} {v : Value} {vs : List Value}
    (h : m.operand fr o = .ok (m, v)) (t : m.operands fr os = .ok (m, vs)) : m.operands fr (o :: os) = .ok (m, v :: vs) := by
  simp only [Mem.operands, h, t, Res.ok_bind, Res.pure_eq]

private theorem operands_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

/-- Another local across `live_assign`. -/
private theorem _root_.TbcHeap.Val.over {m m' : Mem} {fr : Frame} {y c x n : Nat} {ty : MemTy} {v : Value} (h : Val m fr y c ty v)
    (ne : y ≠ x) (e : m'.blocks c = m.blocks c) : Val m' (fput fr x n).next y c ty v :=
  ⟨⟨⟨by show (fr.locals.set x n)[y]? = some c; rw [List.getElem?_set_ne (Ne.symm ne)]; exact h.loc.1, h.loc.2⟩,
    Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩, by rw [read_of_block_eq e]; exact h.read⟩

/-- A block below the frame across `live`. -/
private theorem live_low {m : Mem} {b0 w c : Nat} (h1 : c ≠ b0) (h2 : c ≠ m.next) :
    ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks c = m.blocks c := by
  rw [Mem.alloc_other _ _ (by simpa using h2), Mem.endBlock_other _ h1]

/-- A field of `this`, a block reached only through its root: loaded without changing the memory. -/
private theorem field_own {m : Mem} {fr : Frame} {r rb pb off k : Nat} {ty : MemTy} {v : Value}
    (hr : Val m fr r rb .ptr (.ptr pb off 0)) (own : m.Own pb) (le : off + k ≤ (m.blocks pb).size)
    (hv : m.read (.ptr pb (off + k) 0) ty = some v) : m.operand fr (.copy (.«at» r k ty)) = .ok (m, v) :=
  operand_at hr.loc hr.own hr.read (offset_in k own.1 le) (load_own own hv)

/-- A local below a call that only loads. -/
private theorem _root_.TbcHeap.Val.of_loads {m m' : Mem} {fr : Frame} {x c : Nat} {ty : MemTy} {v : Value}
    (h : Val m fr x c ty v) (ld : Loads m m') (lt : c < m.next) : Val m' fr x c ty v :=
  ⟨⟨h.loc, ld.own c lt h.own, (ld.root c _ lt h.own.root).2.1.trans h.size⟩, by rw [ld.read c 0 0 ty lt]; exact h.read⟩

private theorem add_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) (hab : a + b < 2 ^ 64) :
    TbcCore.BinOp.eval .add ⟨64, false⟩ a b = .ok ((a + b : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  have e3 : ((a : Int) + b) % 2 ^ 64 = ((a + b : Nat) : Int) := by
    rw [← Int.natCast_add]; exact Int.emod_eq_of_lt (Int.natCast_nonneg _) (by omega)
  simp only [TbcCore.BinOp.eval]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2, e3]

/-! ## The representation -/

/-- A byte holding an integer does not start a pointer. -/
private theorem ptr_of_int {m : Mem} {b o : Nat} {t : Tag} {z : Int} (h : m.read (.ptr b o t) i8 = some (.int z))
    (hb o' : Nat) (t' : Tag) : m.read (.ptr b o t) .ptr ≠ some (.ptr hb o' t') := by
  intro h2
  simp only [Mem.read] at h h2
  split at h
  · split at h2
    · simp only [Blk.get] at h h2
      cases hN : (m.blocks b).intAt o (MemTy.int ⟨8, true⟩).width with
      | none => simp [hN] at h
      | some N =>
        have hb0 := Blk.intAt_bytes _ hN 0 (by simp [MemTy.width])
        simp only [Nat.add_zero] at hb0
        simp only [Blk.ptrAt, hb0] at h2
        split at h2 <;> cases h2
    · cases h2
  · cases h

/-- The block a `String` owns: its heap storage. -/
private theorem StrAt.owns {m : Mem} {pb off hb : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (o : Owns m pb off hb) : s.heap = true ∧ hb ≠ pb ∧ HeapText m hb s.bytes.cap t ∧
      m.read (.ptr pb (off + 24) 0) u64 = some (.int (s.bytes.cap + heapFlag)) := by
  rcases h.repr with ⟨-, tx, -⟩ | ⟨hh, -, -, hb', ne, r8, -, r24, ht⟩
  · exfalso
    obtain ⟨z, hz⟩ : ∃ z, m.read (.ptr pb (off + 8) 0) i8 = some (.int z) := by
      cases t with
      | nil => exact ⟨0, by simpa using tx.2⟩
      | cons c cs => exact ⟨_, by simpa using tx.1 0 (by simp)⟩
    exact ptr_of_int hz hb 0 0 o
  · unfold Owns at o
    rw [o] at r8
    cases r8
    exact ⟨hh, ne, ht, r24⟩

/-- A `String` whose blocks below `N`, its own and its storage's, did not change. -/
private theorem StrAt.of_low {m m' : Mem} {pb off N : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (e : ∀ b, b < N → m'.blocks b = m.blocks b) (hp : pb < N) (hh : ∀ hb, Owns m pb off hb → hb < N) :
    StrAt m' pb off s t := by
  have ep := e pb hp
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, Mem.Own.of_block_eq ep h.own, by rw [ep]; exact h.fits,
    ⟨q, by rw [read_of_block_eq ep]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hh', tx, tg⟩ | ⟨hh', c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hh', tx.of_reads fun _ _ => read_of_block_eq ep _ _ _, by rw [read_of_block_eq ep]; exact tg⟩
  · have eh := e hb (hh hb r8)
    refine Or.inr ⟨hh', c1, c2, hb, ne, by rw [read_of_block_eq ep]; exact r8, by rw [read_of_block_eq ep]; exact r16,
      by rw [read_of_block_eq ep]; exact r24, ⟨Mem.Own.of_block_eq eh ht.own, by rw [eh]; exact ht.heap,
        by rw [eh]; exact ht.size, ht.text.of_reads fun _ _ => read_of_block_eq eh _ _ _⟩⟩

/-- The storage a `String` owns is below a fresh memory's next block. -/
private theorem StrAt.owns_lt {m : Mem} {pb off hb : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (o : Owns m pb off hb) : hb < m.next :=
  Nat.lt_of_not_le fun le => by
    have := (h.owns o).2.2.1.own.1
    rw [fresh hb le] at this
    cases this

/-! ## `setInlineSize` -/

private theorem i8_wrap {x : Nat} (h : x < 128) : (⟨8, true⟩ : IntTy).wrap (x : Int) = x := by
  simp only [IntTy.wrap, ite_true]
  rw [Int.bmod_def]
  simp
  rw [Int.emod_eq_of_lt (by omega) (by omega)]
  split <;> omega

/-- What `atMut` gives a caller that indexes below 24: a pointer, and nothing below the call changed. -/
private theorem atMut_post {b o : Nat} {tg : Tag} {i : Nat} {M : Mem} {vs : List Value} {rs : List (Value × Nat)}
    {own : Nat → Prop} (lt : i < 24) :
    ∀ r m', ArrIndexPost b o tg i M vs r m' → ∃ v, r = .ret (some v) ∧ MemTy.ptr.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  cases r with
  | ret v =>
    cases v with
    | none => exact h.elim
    | some p =>
      obtain ⟨-, rfl, u⟩ := h
      exact ⟨_, rfl, rfl, KeepsOut.of_eq u.low, u.gone, u.fresh, u.next⟩
  | trap => exact absurd h.1 (by omega)
  | unwind _ => exact h.elim

/-- `setInlineSize`'s outcomes, a trap stating the blocks below the call as they were. -/
private def SetInlineCore (pb off n : Nat) (m : Mem) (vs : List Value) : Outcome → Mem → Prop
  | .trap, m' => 23 < n ∧ ∀ b, b < m.next → m'.blocks b = m.blocks b
  | r, m' => SetInlinePost pb off n m vs r m'

set_option maxHeartbeats 1600000 in
private theorem setInline_core (P : Program) (found : P.find atMutFn_3.name = some atMutFn_3)
    (spec_am : ∀ b o tg i, Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) (pb off n : Nat) :
    Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlineCore pb off n) := by
  intro orc m vs k ⟨fresh, hvs, own, fits, nlt⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := fresh pb le; rw [own.1] at this; cases this
  have acc : setInlineSizeFn.accepts [.ptr pb off 0, .int n] = true := by
    simp [Func.accepts, setInlineSizeFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals setInlineSizeFn.locals [.ptr pb off 0, .int n]).1
  let fr := entry setInlineSizeFn m
  have nextE : mE.next = m.next + 9 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int n) := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr pb (off + 8 + n) 0, 1), (.ptr pb (off + 31) 0, 1)]
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have lowE : ∀ b, b < m.next → mE.blocks b = m.blocks b := fun b lt => enter_low lt
  -- `live 2`, `size <= 23` into it.
  let cmp : Int := if n ≤ 23 then 1 else 0
  obtain ⟨m1, run1, v21, I1, e1, l1, n1⟩ := live_assign (P := P) (o := orc) (k := k) (fr := fr) (x := 2)
    (b := m.next + 2) (ty := bool) (v := .int cmp) I0
    (by simp [fr, setInlineSizeFn]) (by simp [fr, setInlineSizeFn]) (by simp [fr, setInlineSizeFn])
    (by simp [fr, setInlineSizeFn])
    (rvalue_binop' (v1.live (x := 1) (y := 2) (by decide) (by nx) (by nx)).int (int_const _)
      (le_eval (b := 23) nlt (by decide)))
    (by simp only [cmp]; split <;> rfl)
  let fr1 := (fput fr 2 mE.next).next
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.over (by decide) (e1 _ (by nx) (by nx))
  have v11 : Val m1 fr1 1 (m.next + 1) u64 (.int n) := v1.over (by decide) (e1 _ (by nx) (by nx))
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by rw [l1 b lt, lowE b lt]
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m1, made := k, stack := [fr1.jump (if cmp = 0 then 1 else 2)], status := .running } :=
    step_branch' (by simp [fr1, fr, setInlineSizeFn]) v21.int
  by_cases gt : 23 < n
  · -- `TELAR_ASSERT` traps.
    have c0 : cmp = 0 := by simp [cmp]; omega
    have step3 : P.step orc { mem := m1, made := k, stack := [fr1.jump 1], status := .running } =
        { mem := m1, made := k, stack := [fr1.jump 1], status := .trap } :=
      step_trap' (r := "telar assertion: size <= inline_capacity") (by simp [fr1, fr, setInlineSizeFn])
    have hR : P.run orc (2 + 2) (setInlineSizeFn.call m [.ptr pb off 0, .int n] k) =
        { mem := m1, made := k, stack := [fr1.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run1, run_two, step2, c0,
        show (if (0 : Int) = 0 then 1 else 2) = 1 from rfl, step3]
    refine ⟨_, .trap, by rw [hR]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hR]
    exact ⟨by omega, low1⟩
  have le : n ≤ 23 := by omega
  have c1 : cmp = 1 := by simp [cmp, le]
  let g0 := fr1.jump 2
  -- `live 3`, `&inline_` into it.
  obtain ⟨m2, run2, v32, I2, e2, l2, n2⟩ := live_assign (P := P) (o := orc) (k := k) (fr := g0) (x := 3)
    (b := m.next + 3) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I1
    (by simp [g0, fr1, fr, setInlineSizeFn]) (by simp [g0, fr1, fr, setInlineSizeFn])
    (by simp [g0, fr1, fr, setInlineSizeFn]) (by simp [g0, fr1, fr, setInlineSizeFn])
    (by
      have v := (v01.jump 2).live (x := 0) (y := 3) (b0 := m.next + 3) (w := MemTy.ptr.width) (by decide) (by nx) (by nx)
      have e : ((m1.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)).blocks pb = m.blocks pb := by
        rw [live_low (by nx) (by nx), low1 pb plt]
      exact rvalue_offset v.loc v.own v.read (offset_in 8 (by rw [e]; exact own.1) (by rw [e]; omega)))
    rfl
  let g1 := (fput g0 3 m1.next).next
  have low2 : ∀ b, b < m.next → m2.blocks b = m.blocks b := fun b lt => by rw [l2 b lt, low1 b lt]
  -- `live 4`, `atMut(size)` into it.
  obtain ⟨nc1, k3, w3, m3c, m3, run3, hp3, v43, I3, o3, n3⟩ := live_call (P := P) (o := orc) (k := k) (fr := g1) (x := 4)
    (b := m.next + 4) (ty := .ptr) (g := atMutFn_3.name) (args := [.copy (.var 3), .copy (.var 1)])
    (vs := [.ptr pb (off + 8) 0, .int n]) I2
    (by simp [g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g1, g0, fr1, fr, setInlineSizeFn])
    (by simp [g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g1, g0, fr1, fr, setInlineSizeFn, atMutFn_3]) rfl
    (by
      have va : Val ((m2.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)) (fput g1 4 m2.next) 3 m1.next
          .ptr (.ptr pb (off + 8) 0) := v32.live (by decide) (by nx) (by nx)
      have vb : Val ((m2.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)) (fput g1 4 m2.next) 1
          (m.next + 1) u64 (.int n) :=
        ((v11.jump 2).over (x := 3) (by decide) (e2 _ (by nx) (by nx))).live (by decide) (by nx) (by nx)
      simp only [Mem.operands, va.operand, vb.operand, Res.ok_bind, Res.pure_eq])
    (spec_am pb (off + 8) 0 n) found
    ⟨(I2.fresh.endBlock _).alloc _, rfl, nlt, by rw [live_low (by nx) (by nx), low2 pb plt]; exact own.1,
      by rw [live_low (by nx) (by nx), low2 pb plt]; omega⟩
    id (atMut_post (by omega))
  obtain ⟨-, rfl, u3⟩ := hp3
  have q3 : m.next + 12 ≤ m3.next := by have := u3.next; simp at this; omega
  let g2 := (fput g1 4 m2.next).next
  have e3 : ∀ c, c ≠ m.next + 4 → c ≠ m2.next → c < m2.next + 1 → m3.blocks c = m2.blocks c := fun c h1 h2 h3 => by
    rw [o3 c h2, u3.low c (by simpa using h3), live_low h1 h2]
  have low3 : ∀ b, b < m.next → m3.blocks b = m.blocks b := fun b lt => by
    rw [e3 b (by nx) (by nx) (by nx), low2 b lt]
  -- `*atMut(size) = '\0'`.
  have own3 : m3.Own pb := Mem.Own.of_block_eq (low3 pb plt) own
  obtain ⟨m4, hs4, own4, r4, sz4, nx4, oth4⟩ := store_own (off := off + 8 + n) (ty := i8) (v := .int 0) own3
    (by rw [low3 pb plt]; simp [MemTy.width]; omega) (by simp [MemTy.admits, IntTy.holds])
  have hoff4 : m3.offset (.ptr pb (off + 8 + n) 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb (off + 8 + n) 0) := by
    have := offset_in (m := m3) (b := pb) (off := off + 8 + n) (t := 0) 0 own3.1 (by rw [low3 pb plt]; omega)
    simpa using this
  have step4 : P.step orc { mem := m3, made := k3, stack := [g2], status := .running } =
      { mem := m4, made := k3, stack := [g2.next], status := .running } :=
    step_stmt (by simp [g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp)
      (exec_assign rvalue_const (write_at v43.loc v43.own v43.read hoff4 hs4))
  have I4 : Inv rs (fun _ => False) m m4 (g1.locals.set 4 m2.next) :=
    I3.store hs4 (List.mem_cons_self ..) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have low4 : ∀ b, b < m.next → b ≠ pb → m4.blocks b = m.blocks b := fun b lt ne => by rw [oth4 b ne, low3 b lt]
  -- `live 5`, `23 - size`.
  have v14 : Val m4 g2.next 1 (m.next + 1) u64 (.int n) :=
    ((((v11.jump 2).over (x := 3) (by decide) (e2 _ (by nx) (by nx))).over (x := 4) (by decide)
      (e3 _ (by nx) (by nx) (by nx))).of_block_eq (oth4 _ (by nx))).next
  obtain ⟨m5, run5, v55, I5, e5, l5, n5⟩ := live_assign (P := P) (o := orc) (k := k3) (fr := g2.next) (x := 5)
    (b := m.next + 5) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.const 23) (.copy (.var 1)))
    (v := .int ((23 - n : Nat) : Int)) I4
    (by simp [g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g2, g1, g0, fr1, fr, setInlineSizeFn])
    (by simp [g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g2, g1, g0, fr1, fr, setInlineSizeFn])
    (rvalue_binop' (int_const _) (v14.live (by decide) (by nx) (by nx)).int (sub_eval (a := 23) (by decide) le))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  let g3 := (fput g2.next 5 m4.next).next
  -- `live 6`, as a `char`.
  obtain ⟨m6, run6, v66, I6, e6, l6, n6⟩ := live_assign (P := P) (o := orc) (k := k3) (fr := g3) (x := 6)
    (b := m.next + 6) (ty := i8) (rv := .cast ⟨8, true⟩ (.copy (.var 5)))
    (v := .int ((23 - n : Nat) : Int)) I5
    (by simp [g3, g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
    (by simp [g3, g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
    (rvalue_cast_eq (v55.live (by decide) (by nx) (by nx)).int (i8_wrap (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  let g4 := (fput g3 6 m5.next).next
  -- `live 7`, `&inline_` again.
  have v06 : Val m6 g4 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((((((v01.jump 2).over (x := 3) (by decide) (e2 _ (by nx) (by nx))).over (x := 4) (by decide)
      (e3 _ (by nx) (by nx) (by nx))).of_block_eq (oth4 _ (by nx))).next).over (x := 5) (by decide)
        (e5 _ (by nx) (by nx))).over (x := 6) (by decide) (e6 _ (by nx) (by nx)))
  have low6 : ∀ b, b < m.next → b ≠ pb → m6.blocks b = m.blocks b := fun b lt ne => by
    rw [l6 b lt, l5 b lt, low4 b lt ne]
  have pb6 : m6.blocks pb = m4.blocks pb := by rw [l6 pb plt, l5 pb plt]
  obtain ⟨m7, run7, v77, I7, e7, l7, n7⟩ := live_assign (P := P) (o := orc) (k := k3) (fr := g4) (x := 7)
    (b := m.next + 7) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I6
    (by simp [g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
    (by simp [g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
    (by
      have v := v06.live (x := 0) (y := 7) (b0 := m.next + 7) (w := MemTy.ptr.width) (by decide) (by nx) (by nx)
      have e : ((m6.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)).blocks pb = m4.blocks pb := by
        rw [live_low (by nx) (by nx), pb6]
      exact rvalue_offset v.loc v.own v.read (offset_in 8 (by rw [e]; exact own4.1) (by rw [e, sz4, low3 pb plt]; omega)))
    rfl
  let g5 := (fput g4 7 m6.next).next
  have pb7 : m7.blocks pb = m4.blocks pb := by rw [l7 pb plt, pb6]
  -- `live 8`, `atMut(23)` into it.
  obtain ⟨nc2, k8, w8, m8c, m8, run8, hp8, v88, I8, o8, n8⟩ := live_call (P := P) (o := orc) (k := k3) (fr := g5) (x := 8)
    (b := m.next + 8) (ty := .ptr) (g := atMutFn_3.name) (args := [.copy (.var 7), .const 23])
    (vs := [.ptr pb (off + 8) 0, .int 23]) I7
    (by simp [g5, g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp [g5, g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
    (by simp [g5, g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
    (by simp [g5, g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn, atMutFn_3]) rfl
    (by
      have va : Val ((m7.endBlock (m.next + 8)).alloc (Blk.fresh .«local» MemTy.ptr.width)) (fput g5 8 m7.next) 7 m6.next
          .ptr (.ptr pb (off + 8) 0) := v77.live (by decide) (by nx) (by nx)
      simp only [Mem.operands, va.operand, operand_const, Res.ok_bind, Res.pure_eq])
    (spec_am pb (off + 8) 0 23) found
    ⟨(I7.fresh.endBlock _).alloc _, rfl, by decide, by rw [live_low (by nx) (by nx), pb7]; exact own4.1,
      by rw [live_low (by nx) (by nx), pb7, sz4, low3 pb plt]; omega⟩
    id (atMut_post (by decide))
  obtain ⟨-, rfl, u8⟩ := hp8
  have q8 : m7.next + 1 ≤ m8.next := by have := u8.next; simp at this; omega
  let g6 := (fput g5 8 m7.next).next
  have e8 : ∀ c, c ≠ m.next + 8 → c ≠ m7.next → c < m7.next + 1 → m8.blocks c = m7.blocks c := fun c h1 h2 h3 => by
    rw [o8 c h2, u8.low c (by simpa using h3), live_low h1 h2]
  have pb8 : m8.blocks pb = m4.blocks pb := by rw [e8 pb (by nx) (by nx) (by nx), pb7]
  -- `*atMut(23) = tag`.
  have v68 : Val m8 g6 6 m5.next i8 (.int ((23 - n : Nat) : Int)) :=
    (v66.over (x := 7) (by decide) (e7 _ (by nx) (by nx))).over (x := 8) (by decide) (e8 _ (by nx) (by nx) (by nx))
  have own8 : m8.Own pb := Mem.Own.of_block_eq pb8 own4
  obtain ⟨m9, hs9, own9, r9, sz9, nx9, oth9⟩ := store_own (off := off + 8 + 23) (ty := i8)
    (v := .int ((23 - n : Nat) : Int)) own8
    (by rw [pb8, sz4, low3 pb plt]; simp [MemTy.width]; omega) (by simp [MemTy.admits, IntTy.holds]; omega)
  have hoff9 : m8.offset (.ptr pb (off + 8 + 23) 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb (off + 8 + 23) 0) := by
    have := offset_in (m := m8) (b := pb) (off := off + 8 + 23) (t := 0) 0 own8.1 (by rw [pb8, sz4, low3 pb plt]; omega)
    simpa using this
  have step9 : P.step orc { mem := m8, made := k8, stack := [g6], status := .running } =
      { mem := m9, made := k8, stack := [g6.next], status := .running } :=
    step_stmt (by simp [g6, g5, g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn]) (by simp)
      (exec_assign (rvalue_use v68.operand) (write_at v88.loc v88.own v88.read hoff9 hs9))
  have I9 : Inv rs (fun _ => False) m m9 (g5.locals.set 8 m7.next) :=
    I8.store hs9 (List.mem_cons_of_mem _ (List.mem_cons_self ..)) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width] <;> omega⟩) ⟨_, _, _, rfl⟩
  have step10 : P.step orc { mem := m9, made := k8, stack := [g6.next], status := .running } =
      { mem := m9.release g6.next, made := k8, stack := [], status := .ret none } :=
    step_ret_none' (by simp [g6, g5, g4, g3, g2, g1, g0, fr1, fr, setInlineSizeFn])
  have hR : P.run orc (2 + (1 + (2 + (nc1 + (1 + (2 + (2 + (2 + (nc2 + (1 + 1)))))))))) (setInlineSizeFn.call m [.ptr pb off 0, .int n] k) =
      { mem := m9.release g6.next, made := k8, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run1, run_add, run_one, step2, c1, show (if (1 : Int) = 0 then 1 else 2) = 2 from rfl,
      run_add, run2, run_add, run3, run_add, run_one, step4, run_add, run5, run_add, run6, run_add, run7, run_add, run8,
      run_two, step9, step10]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I9.release (fr := g6.next) rfl
  have relF : (m9.release g6.next).blocks pb = m9.blocks pb := release_low I9.above plt
  have r31 : (m9.release g6.next).read (.ptr pb (off + 31) 0) i8 = some (.int ((23 - n : Nat) : Int)) := by
    rw [read_of_block_eq relF, show off + 31 = off + 8 + 23 by omega]; exact r9
  have r8n : (m9.release g6.next).read (.ptr pb (off + 8 + n) 0) i8 = some (.int 0) := by
    rw [read_of_block_eq relF]
    by_cases e : n = 23
    · subst e; rw [r9]; rfl
    · rw [read_store_disjoint hs9 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; simp [MemTy.width]; omega),
        read_of_block_eq pb8]
      exact r4
  show SetInlinePost pb off n m [.ptr pb off 0, .int n] (.ret none) (m9.release g6.next)
  refine ⟨le, r8n, ?_, Mem.Own.of_block_eq relF own9, ?_, freshF, deadF, nextF⟩
  · rw [show ((23 - n : Nat) : Int) = 23 - (n : Int) by omega] at r31; exact r31
  · exact kF

theorem setInline_correct (P : Program) (found : P.find atMutFn_3.name = some atMutFn_3)
    (spec_am : ∀ b o tg i, Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n) := by
  intro pb off n orc m vs k h
  obtain ⟨j, r, he, hp⟩ := setInline_core P found spec_am pb off n orc m vs k h
  refine ⟨j, r, he, ?_⟩
  cases r with
  | trap => exact ⟨hp.1, KeepsAll.of_blocks hp.2⟩
  | ret v => exact hp
  | unwind e => exact hp

/-! ## `String(memory)` -/

set_option maxHeartbeats 800000 in
theorem ctor_correct (P : Program) (found_s : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (found_a : P.find atMutFn_3.name = some atMutFn_3)
    (spec_am : ∀ b o tg i, Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off q, Triple P StringFn (CtorPre pb off q) (CtorPost pb off q) := by
  intro pb off q orc m vs k ⟨fresh, hvs, own, fits, adq⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := fresh pb le; rw [own.1] at this; cases this
  have acc : StringFn.accepts [.ptr pb off 0, q] = true := by simp [Func.accepts, StringFn, adq]; rfl
  let mE := (m.allocLocals StringFn.locals [.ptr pb off 0, q]).1
  let fr := entry StringFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr q := enter_param rfl rfl
  let rs : List (Value × Nat) := [(.ptr pb off 0, 32)]
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `memory_ = memory`.
  have ownE : mE.Own pb := Mem.Own.of_block_eq (enter_low plt) own
  obtain ⟨m1, hs1, own1, r1, sz1, nx1, oth1⟩ := store_own (off := off) (ty := .ptr) (v := q) ownE
    (by rw [enter_low plt]; simp [MemTy.width]; omega) adq
  have hoff : mE.offset (.ptr pb off 0) ((0 : Nat) : Int) 1 = .ok (.ptr pb off 0) := by
    have := offset_in (m := mE) (b := pb) (off := off) (t := 0) 0 ownE.1 (by rw [enter_low plt]; omega)
    simpa using this
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt (by simp [fr, StringFn]) (by simp) (exec_assign (rvalue_use v1.operand) (write_at v0.loc v0.own v0.read hoff hs1))
  have I1 : Inv rs (fun _ => False) m m1 fr.locals :=
    I0.store hs1 (List.mem_cons_self ..) (fun _ _ _ _ _ _ e e' => by
      cases e; cases e'; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  -- `live 2`, `0`.
  obtain ⟨m2, run2, v22, I2, e2, l2, n2⟩ := live_assign (P := P) (o := orc) (k := k) (fr := fr.next) (x := 2)
    (b := m.next + 2) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I1
    (by simp [fr, StringFn]) (by simp [fr, StringFn]) (by simp [fr, StringFn]) (by simp [fr, StringFn])
    (rvalue_cast_eq (int_const 0) rfl) rfl
  let fr2 := (fput fr.next 2 m1.next).next
  have pb2 : m2.blocks pb = m1.blocks pb := l2 pb plt
  -- `setInlineSize(0)`.
  have v02 : Val m2 fr2 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    ((v0.of_block_eq (oth1 _ (by nx))).next).over (by decide) (e2 _ (by nx) (by nx))
  have eval : m2.operands fr2 [.copy (.var 0), .copy (.var 2)] = .ok (m2, [.ptr pb off 0, .int 0]) :=
    operands_cons v02.operand (operands_cons v22.operand operands_nil)
  have own2 : m2.Own pb := Mem.Own.of_block_eq pb2 own1
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc) (s := { mem := m2, made := k, stack := [fr2], status := .running })
    (dest := none) (setInline_correct P found_a spec_am pb off 0) rfl rfl (by simp [fr2, fr, StringFn, setInlineSizeFn])
    eval found_s ⟨I2.fresh, rfl, own2, by rw [pb2, sz1, enter_low plt]; exact fits, by decide⟩
  cases r3 with
  | trap => exact absurd hp3.1 (by decide)
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨-, r8, r31, own3, kk, fresh3, dead3, next3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have I3 : Inv rs (fun _ => False) m m3 (fr.locals.set 2 m1.next) :=
    I2.call (kk.weaken' (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      refine Or.inl ⟨_, List.mem_cons_self .., fun qb qoff qt e => ?_⟩
      rcases hr with rfl | rfl <;> cases e <;> exact ⟨off, 0, rfl, by omega, by omega⟩) fun _ h => h)
      dead3 fresh3 next3
  have stepR : P.step orc { mem := m3, made := k3, stack := [fr2], status := .ret none } =
      { mem := m3, made := k3, stack := [fr2.next], status := .running } :=
    step_resume (g := setInlineSizeFn.name) (args := [.copy (.var 0), .copy (.var 2)])
      (by simp [fr2, fr, StringFn, setInlineSizeFn])
  have stepE : P.step orc { mem := m3, made := k3, stack := [fr2.next], status := .running } =
      { mem := m3.release fr2.next, made := k3, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr2, fr, StringFn])
  have hR : P.run orc (1 + (2 + (n3 + 2))) (StringFn.call m [.ptr pb off 0, q] k) =
      { mem := m3.release fr2.next, made := k3, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, run2, run_add, hs3, run_two, stepR, stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := fr2.next) rfl
  have relF : (m3.release fr2.next).blocks pb = m3.blocks pb := release_low I3.above plt
  have rq : (m3.release fr2.next).read (.ptr pb off 0) .ptr = some q := by
    rw [read_of_block_eq relF, kk.read pb off 0 .ptr (by nx) id (by
      intro r hr pb' poff pt e
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> cases e <;> simp [MemTy.width] <;> omega), read_of_block_eq pb2]
    exact r1
  have root3 : m3.Root pb (m.blocks pb).size :=
    kk.root pb _ (by nx) id (by have := own2.root; rwa [pb2, sz1, enter_low plt] at this)
  refine ⟨⟨TbcDs.Str.empty_rep, (fun _ h => by cases h), Mem.Own.of_block_eq relF own3,
    by rw [relF, root3.2.1]; exact fits, ⟨q, rq, adq⟩, Or.inl ⟨rfl, ⟨(fun i h => by cases h), ?_⟩, ?_⟩⟩,
    rq, kF, freshF, deadF, nextF⟩
  · rw [read_of_block_eq relF]; simpa using r8
  · rw [read_of_block_eq relF]; simpa using r31

/-! ## `release` and the destructor -/

/-- `capacity_ & ~heap_flag` of a heap `String`: its capacity. -/
private theorem and_flag {c : Nat} (h : c < 2 ^ 63) :
    BitOp.eval .and ⟨64, false⟩ ((c : Int) + (heapFlag : Int)) 9223372036854775807 = c := by
  have e1 : (((c : Int) + (heapFlag : Int)) % 2 ^ 64).toNat = c + 2 ^ 63 := by
    simp only [heapFlag]; rw [Int.emod_eq_of_lt (by omega) (by omega)]; omega
  have e2 : ((9223372036854775807 : Int) % 2 ^ 64).toNat = 2 ^ 63 - 1 := by decide
  have e3 : Nat.land (c + 2 ^ 63) (2 ^ 63 - 1) = c := by
    have := Nat.and_two_pow_sub_one_eq_mod (c + 2 ^ 63) 63
    rw [Nat.add_mod_right, Nat.mod_eq_of_lt h] at this
    exact this
  simp only [BitOp.eval, IntTy.bitsOf, e1, e2, e3]
  simp only [IntTy.wrap, Bool.false_eq_true, ite_false]
  exact Int.emod_eq_of_lt (by omega) (by omega)

set_option maxHeartbeats 1600000 in
theorem release_correct (P : Program) (nf : P.find "free" = none) (found_o : P.find onHeapFn.name = some onHeapFn)
    (found_d : P.find deallocateFn_2.name = some deallocateFn_2)
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t)) :
    ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off) := by
  intro pb off s t orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have hown : ∀ b, Owns m pb off b → b < m.next := fun b o => h.owns_lt fresh o
  have acc : releaseFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, releaseFn_2, MemTy.admits]
  let mE := (m.allocLocals releaseFn_2.locals [.ptr pb off 0]).1
  let fr := entry releaseFn_2 m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (Owns m pb off) m mE fr.locals := Inv.enter fresh
  have lowE : ∀ b, b < m.next → mE.blocks b = m.blocks b := fun b lt => enter_low lt
  -- `live 1`, `onHeap()` into it.
  let M := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» bool.width)
  have lowM : ∀ b, b < m.next → M.blocks b = m.blocks b := fun b lt => by rw [live_low (by nx) (by nx), lowE b lt]
  have v0M : Val M (fput fr 1 mE.next) 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  obtain ⟨n1, k1, w1, m1c, m1, run1, hp1, v11, I1, o1, nx1⟩ := live_call (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b := m.next + 1) (ty := bool) (g := onHeapFn.name) (args := [.copy (.var 0)]) (vs := [.ptr pb off 0]) (M := M) I0
    (by simp [fr, releaseFn_2]) (by simp [fr, releaseFn_2]) (by simp [fr, releaseFn_2])
    (by simp [fr, releaseFn_2, onHeapFn]) rfl
    (operands_cons v0M.operand operands_nil)
    (spec_oh pb off s t) found_o ⟨(I0.fresh.endBlock _).alloc _, rfl, h.of_low lowM plt hown⟩
    (fun o => by have := hown _ o; omega)
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v =>
          obtain ⟨rfl, -, ld⟩ := hp
          exact ⟨_, rfl, by cases s.heap <;> rfl, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
  obtain ⟨rfl, hs1c, ld1⟩ := hp1
  have q1 : m.next + 8 ≤ m1.next := by have := ld1.next; simp [M] at this; omega
  let F1 := (fput fr 1 mE.next).next
  have v01 : Val m1 F1 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    ((v0M.of_loads ld1 (by simp [M]; omega)).of_block_eq (o1 _ (by nx))).next
  have ow1 : ∀ hb, Owns m1 pb off hb ↔ Owns m pb off hb := fun hb => by
    unfold Owns
    rw [read_of_block_eq (o1 _ (by nx)), ld1.read pb _ _ _ (by simp [M]; omega), read_of_block_eq (lowM pb plt)]
  have h1 : StrAt m1 pb off s t := hs1c.of_low (fun b lt => o1 b (by nx)) plt fun hb o =>
    hown hb ((ow1 hb).1 (by unfold Owns at o ⊢; rw [read_of_block_eq (o1 _ (by nx))]; exact o))
  have step2 : P.step orc { mem := m1, made := k1, stack := [F1], status := .running } =
      { mem := m1, made := k1, stack := [F1.jump (if (if s.heap then 1 else 0 : Int) = 0 then 2 else 1)],
        status := .running } :=
    step_branch' (by simp [F1, fr, releaseFn_2]) v11.int
  cases hheap : s.heap with
  | false =>
    -- Inline: nothing to free.
    have step3 : P.step orc { mem := m1, made := k1, stack := [F1.jump 2], status := .running } =
        { mem := m1.release (F1.jump 2), made := k1, stack := [], status := .ret none } :=
      step_ret_none' (by simp [F1, fr, releaseFn_2])
    have hR : P.run orc (n1 + 2) (releaseFn_2.call m [.ptr pb off 0] k) =
        { mem := m1.release (F1.jump 2), made := k1, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run1, run_two, step2, hheap]
      exact step3
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := F1.jump 2) rfl
    exact ⟨kF, fun hb o => absurd ((h.owns o).1) (by rw [hheap]; decide), freshF, deadF, nextF⟩
  | true =>
    rcases h1.repr with ⟨hh, -, -⟩ | ⟨-, c1, c2, hb, ne, r8, r16, r24, ht⟩
    · rw [hheap] at hh; cases hh
    have hbo : Owns m pb off hb := (ow1 hb).1 r8
    have hlt := hown hb hbo
    obtain ⟨q, rq, aq⟩ := h1.memory
    let g0 := F1.jump 1
    -- What a memory with `m1`'s blocks below the call reads.
    have facts : ∀ X : Mem, (∀ b, b < m.next → X.blocks b = m1.blocks b) → X.Own pb ∧ off + 32 ≤ (X.blocks pb).size ∧
        X.read (.ptr pb (off + 0) 0) .ptr = some q ∧ X.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧
        X.read (.ptr pb (off + 24) 0) u64 = some (.int (s.bytes.cap + heapFlag)) ∧ X.Own hb ∧
        (X.blocks hb).kind = .heap := fun X e => by
      have ep := e pb plt
      have eh := e hb hlt
      refine ⟨Mem.Own.of_block_eq ep h1.own, by rw [ep]; exact h1.fits, by rw [read_of_block_eq ep]; simpa using rq,
        by rw [read_of_block_eq ep]; exact r8, by rw [read_of_block_eq ep]; exact r24, Mem.Own.of_block_eq eh ht.own,
        by rw [eh]; exact ht.heap⟩
    -- `live 2`, `memory_`.
    obtain ⟨m2, run2, -, I2, e2, l2, n2⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := g0) (x := 2)
      (b := m.next + 2) (ty := .ptr) (rv := .use (.copy (.«at» 0 0 .ptr))) (v := q) I1
      (by simp [g0, F1, fr, releaseFn_2]) (by simp [g0, F1, fr, releaseFn_2]) (by simp [g0, F1, fr, releaseFn_2])
      (by simp [g0, F1, fr, releaseFn_2])
      (by
        obtain ⟨ow, fi, rd, -⟩ := facts ((m1.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width))
          fun b lt => live_low (by nx) (by nx)
        exact rvalue_use (field_own ((v01.jump 1).live (x := 0) (y := 2) (by decide) (by nx) (by nx)) ow (by omega) rd))
      aq
    let g1 := (fput g0 2 m1.next).next
    have v02 : Val m2 g1 0 (m.next + 0) .ptr (.ptr pb off 0) := (v01.jump 1).over (by decide) (e2 _ (by nx) (by nx))
    -- `live 3`, `capacity_ & ~heap_flag`.
    have clt : s.bytes.cap < 2 ^ 63 := by omega
    obtain ⟨m3, run3, v33, I3, e3, l3, n3⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := g1) (x := 3)
      (b := m.next + 3) (ty := u64) (rv := .bitop .and ⟨64, false⟩ (.copy (.«at» 0 24 u64)) (.const 9223372036854775807))
      (v := .int (s.bytes.cap : Int)) I2
      (by simp [g1, g0, F1, fr, releaseFn_2]) (by simp [g1, g0, F1, fr, releaseFn_2])
      (by simp [g1, g0, F1, fr, releaseFn_2]) (by simp [g1, g0, F1, fr, releaseFn_2])
      (by
        obtain ⟨ow, fi, -, -, rd, -⟩ := facts ((m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width))
          fun b lt => by rw [live_low (by nx) (by nx), l2 b lt]
        have := rvalue_bitop' (op := .and) (ty := ⟨64, false⟩) (int_of_operand
          (field_own (v02.live (x := 0) (y := 3) (by decide) (by nx) (by nx)) ow (by omega) rd)) (int_const 9223372036854775807)
        rwa [and_flag clt] at this)
      (by simp [MemTy.admits, IntTy.holds]; omega)
    let g2 := (fput g1 3 m2.next).next
    -- `live 4`, `1`.
    obtain ⟨m4, run4, v44, I4, e4, l4, n4⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := g2) (x := 4)
      (b := m.next + 4) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I3
      (by simp [g2, g1, g0, F1, fr, releaseFn_2]) (by simp [g2, g1, g0, F1, fr, releaseFn_2])
      (by simp [g2, g1, g0, F1, fr, releaseFn_2]) (by simp [g2, g1, g0, F1, fr, releaseFn_2])
      (rvalue_cast_eq (int_const 1) rfl) rfl
    let g3 := (fput g2 4 m3.next).next
    -- `live 5`, the size.
    obtain ⟨m5, run5, v55, I5, e5, l5, n5⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := g3) (x := 5)
      (b := m.next + 5) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4)))
      (v := .int ((s.bytes.cap + 1 : Nat) : Int)) I4
      (by simp [g3, g2, g1, g0, F1, fr, releaseFn_2]) (by simp [g3, g2, g1, g0, F1, fr, releaseFn_2])
      (by simp [g3, g2, g1, g0, F1, fr, releaseFn_2]) (by simp [g3, g2, g1, g0, F1, fr, releaseFn_2])
      (rvalue_binop' ((v33.over (x := 4) (by decide) (e4 _ (by nx) (by nx))).live (x := 3) (y := 5) (by decide) (by nx)
          (by nx)).int (v44.live (x := 4) (y := 5) (by decide) (by nx) (by nx)).int
        (add_eval (a := s.bytes.cap) (b := 1) (by omega) (by decide) (by omega)))
      (by simp [MemTy.admits, IntTy.holds]; omega)
    let g4 := (fput g3 5 m4.next).next
    -- `live 6`, the alignment.
    obtain ⟨m6, run6, v66, I6, e6, l6, n6⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := g4) (x := 6)
      (b := m.next + 6) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I5
      (by simp [g4, g3, g2, g1, g0, F1, fr, releaseFn_2]) (by simp [g4, g3, g2, g1, g0, F1, fr, releaseFn_2])
      (by simp [g4, g3, g2, g1, g0, F1, fr, releaseFn_2]) (by simp [g4, g3, g2, g1, g0, F1, fr, releaseFn_2])
      (rvalue_cast_eq (int_const 1) rfl) rfl
    let g5 := (fput g4 6 m5.next).next
    -- `SystemAllocator::deallocate(data, capacity + 1, 1)`.
    have low6 : ∀ b, b < m.next → m6.blocks b = m1.blocks b := fun b lt => by
      rw [l6 b lt, l5 b lt, l4 b lt, l3 b lt, l2 b lt]
    obtain ⟨ow6, fi6, -, rd6, -, owh6, kh6⟩ := facts m6 low6
    have v06 : Val m6 g5 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v02.over (x := 3) (by decide) (e3 _ (by nx) (by nx))).over (x := 4) (by decide) (e4 _ (by nx) (by nx))).over
        (x := 5) (by decide) (e5 _ (by nx) (by nx))).over (x := 6) (by decide) (e6 _ (by nx) (by nx))
    have v56 : Val m6 g5 5 m4.next u64 (.int ((s.bytes.cap + 1 : Nat) : Int)) :=
      v55.over (x := 6) (by decide) (e6 _ (by nx) (by nx))
    have eval : m6.operands g5 [.copy (.«at» 0 8 .ptr), .copy (.var 5), .copy (.var 6)] =
        .ok (m6, [.ptr hb 0 0, .int ((s.bytes.cap + 1 : Nat) : Int), .int 1]) := by
      exact operands_cons (field_own v06 ow6 (by omega) rd6) (operands_cons v56.operand (operands_cons v66.operand operands_nil))
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := { mem := m6, made := k1, stack := [g5], status := .running })
      (dest := none) (deallocate_correct P nf (.ptr hb 0 0)) rfl rfl
      (by simp [g5, g4, g3, g2, g1, g0, F1, fr, releaseFn_2, deallocateFn_2]) eval found_d
      ⟨I6.fresh, ((s.bytes.cap + 1 : Nat) : Int), 1, rfl, by omega, by omega, by omega, by omega,
        Or.inr ⟨hb, 0, rfl, kh6, Mem.Root.canWrite owh6.root 0⟩⟩
    cases r7 with
    | trap => exact hp7.elim
    | unwind _ => exact hp7.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp7.elim
    | none =>
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have own_eq : ∀ b, Owns m pb off b → b = hb := fun b o => by
      unfold Owns at o hbo; rw [o] at hbo; cases hbo; rfl
    have I7 : Inv [] (Owns m pb off) m m7 (g4.locals.set 6 m5.next) :=
      I6.call (KeepsOut.of_blocks (fun b lt ng => hp7.low b lt fun _ _ _ e e' => by
          cases e; exact ng (e' ▸ hbo)) hp7.kind (fun b lt d => by
          by_cases e : b = hb
          · subst e; exact hp7.freed _ 0 0 rfl
          · rw [hp7.low b lt fun _ _ _ e' e'' => by cases e'; exact e e'']; exact d))
        hp7.dead hp7.fresh hp7.next
    have stepR : P.step orc { mem := m7, made := k7, stack := [g5], status := .ret none } =
        { mem := m7, made := k7, stack := [g5.next], status := .running } :=
      step_resume (g := deallocateFn_2.name) (args := [.copy (.«at» 0 8 .ptr), .copy (.var 5), .copy (.var 6)])
        (by simp [g5, g4, g3, g2, g1, g0, F1, fr, releaseFn_2, deallocateFn_2])
    have stepG : P.step orc { mem := m7, made := k7, stack := [g5.next], status := .running } =
        { mem := m7, made := k7, stack := [g5.next.jump 2], status := .running } :=
      step_goto' (by simp [g5, g4, g3, g2, g1, g0, F1, fr, releaseFn_2])
    have stepE : P.step orc { mem := m7, made := k7, stack := [g5.next.jump 2], status := .running } =
        { mem := m7.release (g5.next.jump 2), made := k7, stack := [], status := .ret none } :=
      step_ret_none' (by simp [g5, g4, g3, g2, g1, g0, F1, fr, releaseFn_2])
    have hR : P.run orc (n1 + (1 + (2 + (2 + (2 + (2 + (2 + (n7 + 3)))))))) (releaseFn_2.call m [.ptr pb off 0] k) =
        { mem := m7.release (g5.next.jump 2), made := k7, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run1, run_add, run_one, step2, hheap,
        show (if ((if true = true then 1 else 0 : Int)) = 0 then 2 else 1) = 1 from rfl,
        run_add, run2, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_add, hs7, run_three, stepR, stepG,
        stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I7.release (fr := g5.next.jump 2) rfl
    refine ⟨kF, fun b o => ?_, freshF, deadF, nextF⟩
    rw [own_eq b o]
    change ((m7.release (g5.next.jump 2)).blocks hb).alive = false
    rw [release_low (fr := g5.next.jump 2) I7.above hlt]
    exact hp7.freed _ 0 0 rfl

theorem dtor_correct (P : Program) (nf : P.find "free" = none) (found_o : P.find onHeapFn.name = some onHeapFn)
    (found_d : P.find deallocateFn_2.name = some deallocateFn_2) (found_r : P.find releaseFn_2.name = some releaseFn_2)
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t)) :
    ∀ pb off s t, Triple P _StringFn (StrPre pb off s t []) (DtorPost pb off) := by
  intro pb off s t orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : _StringFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, _StringFn, MemTy.admits]
  let mE := (m.allocLocals _StringFn.locals [.ptr pb off 0]).1
  let fr := entry _StringFn m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mE fr.locals := Inv.enter fresh
  have hE : StrAt mE pb off s t := h.of_low (fun b lt => enter_low lt) plt fun hb o => h.owns_lt fresh o
  have eval : mE.operands fr [.copy (.var 0)] = .ok (mE, [.ptr pb off 0]) := by
    simp only [Mem.operands, v0.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
    (dest := none) (release_correct P nf found_o found_d spec_oh pb off s t) rfl rfl (by simp [fr, _StringFn, releaseFn_2])
    eval found_r ⟨I0.fresh, rfl, hE⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  obtain ⟨kr, freed, fresh1, dead1, next1⟩ := hp1
  have owns : ∀ b, Owns mE pb off b ↔ Owns m pb off b := fun b => by
    unfold Owns
    rw [read_of_block_eq (enter_low plt)]
  have I1 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m1 fr.locals :=
    I0.call (kr.weaken (fun r hr => by simp at hr) fun b o => (owns b).1 o) dead1 fresh1 next1
  have stepR : P.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := releaseFn_2.name) (args := [.copy (.var 0)]) (by simp [fr, _StringFn, releaseFn_2])
  have stepE : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr, _StringFn])
  have hR : P.run orc (n1 + 2) (_StringFn.call m [.ptr pb off 0] k) =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, hs1, run_two, stepR, stepE]
  refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  refine ⟨kF, fun hb o => ?_, freshF, deadF, nextF⟩
  change ((m1.release fr.next).blocks hb).alive = false
  rw [release_low (fr := fr.next) I1.above (h.owns_lt fresh o)]
  exact freed hb ((owns hb).2 o)

/-! ## `roundedCapacity` -/

private theorem land_mask {n : Nat} (h : n < 2 ^ 64) : Nat.land n (2 ^ 64 - 16) = n / 16 * 16 := by
  apply Nat.eq_of_testBit_eq
  intro i
  have e1 : (2 ^ 64 - 16 : Nat) = (2 ^ 60 - 1) <<< 4 := by decide
  have e2 : n / 16 * 16 = (n >>> 4) <<< 4 := by simp [Nat.shiftLeft_eq, Nat.shiftRight_eq_div_pow]
  show (n &&& (2 ^ 64 - 16)).testBit i = _
  rw [e1, e2, Nat.testBit_and, Nat.testBit_shiftLeft, Nat.testBit_shiftLeft, Nat.testBit_two_pow_sub_one,
    Nat.testBit_shiftRight]
  by_cases a : 4 ≤ i
  · by_cases b : i - 4 < 60
    · simp [a, b, show 4 + (i - 4) = i by omega]
    · have : n.testBit i = false :=
        Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le h (Nat.pow_le_pow_right (by decide) (by omega)))
      simp [a, b, this, show 4 + (i - 4) = i by omega]
  · simp [a]

/-- `count & ~15` of a `std::size_t`: `count` rounded down to a multiple of 16. -/
private theorem and_mask {n : Nat} (h : n < 2 ^ 64) :
    BitOp.eval .and ⟨64, false⟩ (n : Int) 18446744073709551600 = ((n / 16 * 16 : Nat) : Int) := by
  have e1 : ((n : Int) % 2 ^ 64).toNat = n := by rw [Int.emod_eq_of_lt (by omega) (by omega)]; simp
  have e2 : ((18446744073709551600 : Int) % 2 ^ 64).toNat = 2 ^ 64 - 16 := by decide
  simp only [BitOp.eval, IntTy.bitsOf, e1, e2, land_mask h]
  exact wrap64 (by omega)

theorem rounded_correct (P : Program) : ∀ c, Triple P roundedCapacityFn (RoundedPre c) (RoundedPost c) := by
  intro c orc m vs k ⟨fresh, hvs, clt⟩
  subst hvs
  have acc : roundedCapacityFn.accepts [.int c] = true := by
    simp [Func.accepts, roundedCapacityFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals roundedCapacityFn.locals [.int c]).1
  let fr := entry roundedCapacityFn m
  have nextE : mE.next = m.next + 6 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `maximum < count` into it.
  let cmp : Int := if 2305843009213693952 < c then 1 else 0
  obtain ⟨m1, run1, v11, I1, e1, l1, n1⟩ := live_assign (P := P) (o := orc) (k := k) (fr := fr) (x := 1) (b := m.next + 1)
    (ty := bool) (v := .int cmp) I0
    (by simp [fr, roundedCapacityFn]) (by simp [fr, roundedCapacityFn]) (by simp [fr, roundedCapacityFn])
    (by simp [fr, roundedCapacityFn])
    (rvalue_binop' (int_const _) (v0.live (x := 0) (y := 1) (by decide) (by nx) (by nx)).int
      (lt_eval (a := 2305843009213693952) (by decide) clt))
    (by simp only [cmp]; split <;> rfl)
  let fr1 := (fput fr 1 mE.next).next
  have v01 : Val m1 fr1 0 (m.next + 0) u64 (.int c) := v0.over (by decide) (e1 _ (by nx) (by nx))
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m1, made := k, stack := [fr1.jump (if cmp = 0 then 2 else 1)], status := .running } :=
    step_branch' (by simp [fr1, fr, roundedCapacityFn]) v11.int
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by rw [l1 b lt, enter_low lt]
  by_cases big : 2305843009213693952 < c
  · -- `throw std::bad_array_new_length`.
    have c1 : cmp = 1 := by simp [cmp, big]
    have step3 : P.step orc { mem := m1, made := k, stack := [fr1.jump 1], status := .running } =
        { mem := m1, made := k, stack := [fr1.jump 1], status := .unwind "std::bad_array_new_length" } :=
      step_throw' (by simp [fr1, fr, roundedCapacityFn])
    have step4 : P.step orc { mem := m1, made := k, stack := [fr1.jump 1], status := .unwind "std::bad_array_new_length" } =
        { mem := m1.release (fr1.jump 1), made := k, stack := [], status := .unwind "std::bad_array_new_length" } :=
      step_unwind_out' (by simp [fr1, fr, roundedCapacityFn])
    have hR : P.run orc (2 + (1 + 2)) (roundedCapacityFn.call m [.int c] k) =
        { mem := m1.release (fr1.jump 1), made := k, stack := [], status := .unwind "std::bad_array_new_length" } := by
      rw [enter_call k acc, run_add, run1, run_add, run_one, step2, c1, show (if (1 : Int) = 0 then 2 else 1) = 1 from rfl,
        run_two, step3, step4]
    refine ⟨_, .unwind "std::bad_array_new_length", by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    exact ⟨rfl, by simp [TbcDs.Str.rounded, maximum]; omega,
      Untouched.release low1 I1.fresh I1.next I1.conf I1.above⟩
  · have c0 : cmp = 0 := by simp [cmp, big]
    let g0 := fr1.jump 2
    -- `live 2`, `count + 16` into it.
    obtain ⟨m2, run2, v22, I2, e2, l2, n2⟩ := live_assign (P := P) (o := orc) (k := k) (fr := g0) (x := 2) (b := m.next + 2)
      (ty := u64) (v := .int ((c + 16 : Nat) : Int)) I1
      (by simp [g0, fr1, fr, roundedCapacityFn]) (by simp [g0, fr1, fr, roundedCapacityFn])
      (by simp [g0, fr1, fr, roundedCapacityFn]) (by simp [g0, fr1, fr, roundedCapacityFn])
      (rvalue_binop' ((v01.jump 2).live (x := 0) (y := 2) (by decide) (by nx) (by nx)).int (int_const _)
        (add_eval (a := c) (b := 16) clt (by decide) (by omega)))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let g1 := (fput g0 2 m1.next).next
    -- `live 3`, `& ~15` into it.
    obtain ⟨m3, run3, v33, I3, e3, l3, n3⟩ := live_assign (P := P) (o := orc) (k := k) (fr := g1) (x := 3) (b := m.next + 3)
      (rv := .bitop .and ⟨64, false⟩ (.copy (.var 2)) (.const 18446744073709551600))
      (ty := u64) (v := .int (((c + 16) / 16 * 16 : Nat) : Int)) I2
      (by simp [g1, g0, fr1, fr, roundedCapacityFn]) (by simp [g1, g0, fr1, fr, roundedCapacityFn])
      (by simp [g1, g0, fr1, fr, roundedCapacityFn]) (by simp [g1, g0, fr1, fr, roundedCapacityFn])
      (by rw [← and_mask (n := c + 16) (by omega)]
          exact rvalue_bitop' (v22.live (x := 2) (y := 3) (by decide) (by nx) (by nx)).int (int_const _))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let g2 := (fput g1 3 m2.next).next
    -- `live 4`, `1`.
    obtain ⟨m4, run4, v44, I4, e4, l4, n4⟩ := live_assign (P := P) (o := orc) (k := k) (fr := g2) (x := 4) (b := m.next + 4)
      (ty := u64) (v := .int 1) I3
      (by simp [g2, g1, g0, fr1, fr, roundedCapacityFn]) (by simp [g2, g1, g0, fr1, fr, roundedCapacityFn])
      (by simp [g2, g1, g0, fr1, fr, roundedCapacityFn]) (by simp [g2, g1, g0, fr1, fr, roundedCapacityFn])
      (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by decide)))
      (by simp [MemTy.admits, TbcCore.IntTy.holds])
    let g3 := (fput g2 4 m3.next).next
    -- `live 5`, the difference.
    obtain ⟨m5, run5, v55, I5, e5, l5, n5⟩ := live_assign (P := P) (o := orc) (k := k) (fr := g3) (x := 5) (b := m.next + 5)
      (ty := u64) (v := .int (((c + 16) / 16 * 16 - 1 : Nat) : Int)) I4
      (by simp [g3, g2, g1, g0, fr1, fr, roundedCapacityFn]) (by simp [g3, g2, g1, g0, fr1, fr, roundedCapacityFn])
      (by simp [g3, g2, g1, g0, fr1, fr, roundedCapacityFn]) (by simp [g3, g2, g1, g0, fr1, fr, roundedCapacityFn])
      (rvalue_binop' ((v33.over (x := 4) (by decide) (e4 _ (by nx) (by nx))).live (x := 3) (y := 5) (by decide) (by nx)
          (by nx)).int (v44.live (x := 4) (y := 5) (by decide) (by nx) (by nx)).int
        (sub_eval (a := (c + 16) / 16 * 16) (b := 1) (by omega) (by omega)))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let g4 := (fput g3 5 m4.next).next
    have step6 : P.step orc { mem := m5, made := k, stack := [g4], status := .running } =
        { mem := m5.release g4, made := k, stack := [], status := .ret (some (.int (((c + 16) / 16 * 16 - 1 : Nat) : Int))) } :=
      step_ret' (by simp [g4, g3, g2, g1, g0, fr1, fr, roundedCapacityFn]) v55.operand
    have hR : P.run orc (2 + (1 + (2 + (2 + (2 + (2 + 1)))))) (roundedCapacityFn.call m [.int c] k) =
        { mem := m5.release g4, made := k, stack := [], status := .ret (some (.int (((c + 16) / 16 * 16 - 1 : Nat) : Int))) } := by
      rw [enter_call k acc, run_add, run1, run_add, run_one, step2, c0, show (if (0 : Int) = 0 then 2 else 1) = 2 from rfl,
        run_add, run2, run_add, run3, run_add, run4, run_add, run5, run_one, step6]
    refine ⟨_, .ret (some (.int (((c + 16) / 16 * 16 - 1 : Nat) : Int))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    refine ⟨_, by simp [TbcDs.Str.rounded, maximum]; omega, rfl, Untouched.release (fun b lt => ?_) I5.fresh
      (by have := I5.next; omega) I5.conf I5.above⟩
    rw [l5 b lt, l4 b lt, l3 b lt, l2 b lt, low1 b lt]

/-! ## `grownCapacity` -/

/-- A `String` across what keeps every object below the call: loads, and steps on the frame's own locals. -/
private theorem StrAt.of_keepsAll {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (ka : KeepsAll m.next m m') : StrAt m' pb off s t := by
  have k := ka .null 0
  have plt := h.lt fresh
  have rd : ∀ b o ty, b < m.next → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty := fun b o ty lt =>
    k.read b o 0 ty lt fun _ _ _ e => by cases e
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, k.own pb plt h.own, by rw [(k.root pb _ plt h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rd _ _ _ plt]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hh', tx, tg⟩ | ⟨hh', c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hh', tx.of_reads fun _ _ => rd _ _ _ plt, by rw [rd _ _ _ plt]; exact tg⟩
  · have hlt : hb < m.next := h.owns_lt fresh r8
    refine Or.inr ⟨hh', c1, c2, hb, ne, by rw [rd _ _ _ plt]; exact r8, by rw [rd _ _ _ plt]; exact r16,
      by rw [rd _ _ _ plt]; exact r24, ⟨k.own hb hlt ht.own, by rw [k.kind hb hlt]; exact ht.heap,
        by rw [(k.root hb _ hlt ht.own.root).2.1]; exact ht.size, ht.text.of_reads fun _ _ => rd _ _ _ hlt⟩⟩

/-- The bounds a `String`'s size and capacity keep. -/
private theorem StrAt.bounds {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    s.size ≤ s.bytes.cap ∧ s.bytes.cap < 2 ^ 62 := by
  refine ⟨h.rep.2.1, ?_⟩
  rcases h.repr with ⟨hh, -, -⟩ | ⟨-, c1, -⟩
  · rw [h.rep.2.2.1 hh]; decide
  · exact c1

private theorem _root_.TbcHeap.Slot.of_loads {m m' : Mem} {fr : Frame} {x c : Nat} {ty : MemTy}
    (h : Slot m fr x c ty) (ld : Loads m m') (lt : c < m.next) : Slot m' fr x c ty :=
  ⟨h.loc, ld.own c lt h.own, (ld.root c _ lt h.own.root).2.1.trans h.size⟩

private theorem _root_.TbcHeap.Slot.over {m m' : Mem} {fr : Frame} {y c x n : Nat} {ty : MemTy} (h : Slot m fr y c ty)
    (ne : y ≠ x) (e : m'.blocks c = m.blocks c) : Slot m' (fput fr x n).next y c ty :=
  ⟨⟨by show (fr.locals.set x n)[y]? = some c; rw [List.getElem?_set_ne (Ne.symm ne)]; exact h.loc.1, h.loc.2⟩,
    Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩

/-- `a - b` of `std::size_t`s, wrapping. -/
private theorem sub_wrap {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .sub ⟨64, false⟩ a b = .ok ((if b ≤ a then a - b else 2 ^ 64 + a - b : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  congr 1
  split
  · rw [Int.emod_eq_of_lt (by omega) (by omega)]; omega
  · rw [show (a : Int) - b = ((2 ^ 64 + a - b : Nat) : Int) + (-1) * 2 ^ 64 by omega, Int.add_mul_emod_self_right,
      Int.emod_eq_of_lt (by omega) (by omega)]

/-- `a + b` of `std::size_t`s, wrapping. -/
private theorem add_wrap {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) :
    TbcCore.BinOp.eval .add ⟨64, false⟩ a b = .ok (((a + b) % 2 ^ 64 : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  congr 1

/-- `grownCapacity`'s arithmetic against `TbcDs`'s `grown`: `d` is `maximum_capacity - size()`, `g` the
`grown` it rounds. It throws where `grown` traps, and otherwise rounds what `grown` rounds, or traps where
`grown` does. -/
private theorem grown_cases {s : TbcDs.Str} {a d e g : Nat} (hs : s.size ≤ s.bytes.cap) (hc : s.bytes.cap < 2 ^ 62)
    (ha : a < 2 ^ 64) (hd : (s.size ≤ 2 ^ 61 → d = 2 ^ 61 - s.size) ∧ (2 ^ 61 < s.size → d = 2 ^ 64 + 2 ^ 61 - s.size))
    (he : e = (s.size + a) % 2 ^ 64) (hg : (2 * s.bytes.cap < e → g = e) ∧ (¬2 * s.bytes.cap < e → g = 2 * s.bytes.cap)) :
    (d < a → TbcDs.Str.grown maximum s a = .trap) ∧
    (¬d < a → TbcDs.Str.grown maximum s a = TbcDs.Str.rounded maximum g) := by
  have hm : maximum = 2 ^ 61 := rfl
  obtain ⟨hd1, hd2⟩ := hd
  obtain ⟨hg1, hg2⟩ := hg
  unfold TbcDs.Str.grown TbcDs.Str.rounded
  constructor <;> intro h <;> repeat' split
  all_goals first | rfl | (exfalso; omega) | (congr 1; omega)

/-- What the end of `grownCapacity`, `roundedCapacity(grown)` returned or thrown, leaves. -/
private def TailPost (m : Mem) (g1 : Nat) : Outcome → Mem → Prop
  | .ret (some v), m' => ∃ x, TbcDs.Str.rounded maximum g1 = .ok x ∧ v = .int x ∧ Loads m m'
  | .unwind e, m' => e = "std::bad_array_new_length" ∧ TbcDs.Str.rounded maximum g1 = .trap ∧ Loads m m'
  | _, _ => False

private theorem rounded_lt {c x : Nat} (h : TbcDs.Str.rounded maximum c = .ok x) : x < 2 ^ 64 := by
  have hm : maximum = 2 ^ 61 := rfl
  unfold TbcDs.Str.rounded at h
  split at h
  · cases h
  · cases h; omega

/-- Block 4 of `grownCapacity`: `live 12`, `roundedCapacity(grown)` into it, returned. -/
private theorem grown_tail (P : Program) (found : P.find roundedCapacityFn.name = some roundedCapacityFn) (orc : Oracle)
    (m mt : Mem) (l : List Nat) (kt g1 c5 : Nat)
    (v5 : Val mt ⟨grownCapacityFn_2, l, 4, 0, none⟩ 5 c5 u64 (.int g1))
    (I : Inv [] (fun _ => False) m mt l) (h12 : l[12]? = some (m.next + 12)) (hc5 : m.next + 12 < c5)
    (glt : g1 < 2 ^ 64) :
    ∃ j r, (P.run orc j { mem := mt, made := kt, stack := [⟨grownCapacityFn_2, l, 4, 0, none⟩], status := .running }).Ends r ∧
      TailPost m g1 r
        (P.run orc j { mem := mt, made := kt, stack := [⟨grownCapacityFn_2, l, 4, 0, none⟩], status := .running }).mem := by
  let H : Frame := ⟨grownCapacityFn_2, l, 4, 0, none⟩
  let M := (mt.endBlock (m.next + 12)).alloc (Blk.fresh .«local» u64.width)
  let H1 := fput H 12 mt.next
  have step1 : P.step orc { mem := mt, made := kt, stack := [H], status := .running } =
      { mem := M, made := kt, stack := [H1], status := .running } :=
    step_live (by simp [H, grownCapacityFn_2]) h12 (by simp [H, grownCapacityFn_2])
  have I1 : Inv [] (fun _ => False) m M H1.locals := I.live h12 _
  have s12 : Slot M H1 12 mt.next u64 := live_slot h12 (by simp [H, grownCapacityFn_2])
  have c5lt : c5 < mt.next := I.below c5 (List.mem_of_getElem? v5.loc.1)
  have v5M : Val M H1 5 c5 u64 (.int g1) := v5.live (by decide) (by omega) (by omega)
  have eval : M.operands H1 [.copy (.var 5)] = .ok (M, [.int g1]) := by
    simp only [Mem.operands, v5M.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := M, made := kt, stack := [H1], status := .running })
    (dest := some (.var 12)) (rounded_correct P g1) rfl rfl (by simp [H1, H, grownCapacityFn_2, roundedCapacityFn]) eval
    found ⟨I1.fresh, rfl, glt⟩
  cases r1 with
  | trap => exact hp1.elim
  | ret rv =>
    cases rv with
    | none => exact hp1.elim
    | some v =>
      obtain ⟨x, hx, rfl, u⟩ := hp1
      obtain ⟨k1, hs1⟩ := ha1.ret_ex
      have I2 := I1.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next
      obtain ⟨m2, hw, v12, o2, n2, f2, a2⟩ := (s12.of_block_eq (u.low _ (by simp [M]))).store (v := .int x)
        (by have := rounded_lt hx; simp [MemTy.admits, IntTy.holds]; omega)
      have I3 : Inv [] (fun _ => False) m m2 H1.locals :=
        I2.local_ (fun b lt => o2 b (by have := I.next; omega)) (f2 I2.fresh) a2 (by rw [n2]; exact Nat.le_refl _)
      have stepR : P.step orc { mem := m1, made := k1, stack := [H1], status := .ret (some (.int x)) } =
          { mem := m2, made := k1, stack := [H1.next], status := .running } :=
        step_resume_some (g := roundedCapacityFn.name) (args := [.copy (.var 5)])
          (by simp [H1, H, grownCapacityFn_2, roundedCapacityFn]) hw
      have stepE : P.step orc { mem := m2, made := k1, stack := [H1.next], status := .running } =
          { mem := m2.release H1.next, made := k1, stack := [], status := .ret (some (.int x)) } :=
        step_ret' (by simp [H1, H, grownCapacityFn_2]) v12.next.operand
      have hR : P.run orc (1 + (n1 + 2)) { mem := mt, made := kt, stack := [H], status := .running } =
          { mem := m2.release H1.next, made := k1, stack := [], status := .ret (some (.int x)) } := by
        rw [run_add, run_one, step1, run_add, hs1, run_two, stepR, stepE]
      refine ⟨_, .ret (some (.int x)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hR]
      obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := H1.next) rfl
      exact ⟨x, hx, rfl, Loads.of_all kF.all freshF nextF deadF⟩
  | unwind e =>
    obtain ⟨he, hr, u⟩ := hp1
    have e1 := ha1.unwind_eq
    rw [unwindInto_out (by simp [H1, H, grownCapacityFn_2])] at e1
    have I2 := I1.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next
    refine ⟨1 + n1, .unwind e, ?_, ?_⟩
    · rw [run_add, run_one, step1, e1]; exact ⟨rfl, rfl⟩
    · rw [run_add, run_one, step1, e1]
      obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := H1) rfl
      exact ⟨he, hr, Loads.of_all kF.all freshF nextF deadF⟩

private theorem grown_post {pb off : Nat} {s : TbcDs.Str} {t : List Char} {a g : Nat} {m m' : Mem} {vs : List Value}
    {r : Outcome} (h : StrAt m pb off s t) (fresh : m.Fresh)
    (hg : TbcDs.Str.grown maximum s a = TbcDs.Str.rounded maximum g) (tp : TailPost m g r m') :
    GrownPost pb off s t a m vs r m' := by
  cases r with
  | ret v =>
    cases v with
    | none => exact tp.elim
    | some v =>
      obtain ⟨x, hx, rfl, ld⟩ := tp
      exact ⟨x, hg.trans hx, rfl, h.of_keepsAll fresh ld.keeps, ld⟩
  | trap => exact tp.elim
  | unwind e =>
    obtain ⟨he, hr, ld⟩ := tp
    exact ⟨he, hg.trans hr, h.of_keepsAll fresh ld.keeps, ld⟩

set_option maxHeartbeats 3200000 in
theorem grown_correct (P : Program) (found_s : P.find sizeFn_2.name = some sizeFn_2)
    (found_c : P.find capacityFn_2.name = some capacityFn_2)
    (found_r : P.find roundedCapacityFn.name = some roundedCapacityFn)
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_cp : ∀ pb off s t, Triple P capacityFn_2 (StrPre pb off s t []) (CapacityPost pb off s t)) :
    ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a) := by
  intro pb off s t a orc m vs k ⟨⟨fresh, hvs, h⟩, alt⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨sle, clt⟩ := h.bounds
  have acc : grownCapacityFn_2.accepts [.ptr pb off 0, .int a] = true := by
    simp [Func.accepts, grownCapacityFn_2, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals grownCapacityFn_2.locals [.ptr pb off 0, .int a]).1
  let fr := entry grownCapacityFn_2 m
  have nextE : mE.next = m.next + 13 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int a) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `size()` into it.
  have h02 : fr.locals[2]? = some (m.next + 2) := by simp [fr, grownCapacityFn_2]
  let M2 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  have v0M : Val M2 (fput fr 2 mE.next) 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have v1M : Val M2 (fput fr 2 mE.next) 1 (m.next + 1) u64 (.int a) := v1.live (by decide) (by nx) (by nx)
  obtain ⟨n1, k1, w1, m1c, m1, run1, hp1, v21, I1, o1, nx1⟩ := live_call (P := P) (o := orc) (k := k) (fr := fr) (x := 2)
    (b := m.next + 2) (ty := u64) (g := sizeFn_2.name) (args := [.copy (.var 0)]) (vs := [.ptr pb off 0]) (M := M2) I0
    (by simp [fr, grownCapacityFn_2]) h02 (by simp [fr, grownCapacityFn_2])
    (by simp [fr, grownCapacityFn_2, sizeFn_2]) rfl
    (by simp only [Mem.operands, v0M.operand, Res.ok_bind, Res.pure_eq])
    (spec_sz pb off s t) found_s ⟨(I0.fresh.endBlock _).alloc _, rfl, h.of_keepsAll fresh (I0.live h02 _).keeps.all⟩ id
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v =>
          obtain ⟨rfl, -, ld⟩ := hp
          exact ⟨_, rfl, by simp [MemTy.admits, IntTy.holds]; omega, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone,
            ld.fresh, ld.next⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
  obtain ⟨rfl, -, ld1⟩ := hp1
  have q1 : m.next + 14 ≤ m1.next := by have := ld1.next; simp [M2] at this; omega
  let F1 := (fput fr 2 mE.next).next
  have v01 : Val m1 F1 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    ((v0M.of_loads ld1 (by simp [M2]; omega)).of_block_eq (o1 _ (by nx))).next
  have v11 : Val m1 F1 1 (m.next + 1) u64 (.int a) :=
    ((v1M.of_loads ld1 (by simp [M2]; omega)).of_block_eq (o1 _ (by nx))).next
  -- `live 3`, `maximum_capacity - size`.
  let d : Nat := if s.size ≤ 2305843009213693952 then 2305843009213693952 - s.size
    else 2 ^ 64 + 2305843009213693952 - s.size
  obtain ⟨m2, run2, v32, I2, e2, l2, n2⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := F1) (x := 3)
    (b := m.next + 3) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.const 2305843009213693952) (.copy (.var 2)))
    (v := .int (d : Int)) I1
    (by simp [F1, fr, grownCapacityFn_2]) (by simp [F1, fr, grownCapacityFn_2]) (by simp [F1, fr, grownCapacityFn_2])
    (by simp [F1, fr, grownCapacityFn_2])
    (rvalue_binop' (int_const _) (v21.live (x := 2) (y := 3) (by decide) (by nx) (by nx)).int
      (sub_wrap (a := 2305843009213693952) (b := s.size) (by decide) (by omega)))
    (by simp only [d]; split <;> simp [MemTy.admits, IntTy.holds] <;> omega)
  let F2 := (fput F1 3 m1.next).next
  -- `live 4`, `d < added`.
  let c4 : Int := if d < a then 1 else 0
  obtain ⟨m3, run3, v43, I3, e3, l3, n3⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := F2) (x := 4)
    (b := m.next + 4) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 1)))
    (v := .int c4) I2
    (by simp [F2, F1, fr, grownCapacityFn_2]) (by simp [F2, F1, fr, grownCapacityFn_2])
    (by simp [F2, F1, fr, grownCapacityFn_2]) (by simp [F2, F1, fr, grownCapacityFn_2])
    (rvalue_binop' (v32.live (x := 3) (y := 4) (by decide) (by nx) (by nx)).int
      ((v11.over (x := 3) (by decide) (e2 _ (by nx) (by nx))).live (x := 1) (y := 4) (by decide) (by nx) (by nx)).int
      (lt_eval (a := d) (b := a) (by simp only [d]; split <;> omega) alt))
    (by simp only [c4]; split <;> rfl)
  let F3 := (fput F2 4 m2.next).next
  have step4 : P.step orc { mem := m3, made := k1, stack := [F3], status := .running } =
      { mem := m3, made := k1, stack := [F3.jump (if c4 = 0 then 2 else 1)], status := .running } :=
    step_branch' (by simp [F3, F2, F1, fr, grownCapacityFn_2]) v43.int
  have gc := grown_cases (s := s) (a := a) (d := d) (e := (s.size + a) % 2 ^ 64) sle clt alt
    (by constructor <;> intro hh <;> simp only [d] <;> split <;> omega) rfl (g := if 2 * s.bytes.cap < (s.size + a) % 2 ^ 64
      then (s.size + a) % 2 ^ 64 else 2 * s.bytes.cap) (by constructor <;> intro hh <;> split <;> omega)
  by_cases thr : d < a
  · -- `throw std::bad_array_new_length`.
    have c1 : c4 = 1 := by simp [c4, thr]
    have step5 : P.step orc { mem := m3, made := k1, stack := [F3.jump 1], status := .running } =
        { mem := m3, made := k1, stack := [F3.jump 1], status := .unwind "std::bad_array_new_length" } :=
      step_throw' (by simp [F3, F2, F1, fr, grownCapacityFn_2])
    have step6 : P.step orc { mem := m3, made := k1, stack := [F3.jump 1], status := .unwind "std::bad_array_new_length" } =
        { mem := m3.release (F3.jump 1), made := k1, stack := [], status := .unwind "std::bad_array_new_length" } :=
      step_unwind_out' (by simp [F3, F2, F1, fr, grownCapacityFn_2])
    have hR : P.run orc (n1 + (2 + (2 + (1 + 2)))) (grownCapacityFn_2.call m [.ptr pb off 0, .int a] k) =
        { mem := m3.release (F3.jump 1), made := k1, stack := [], status := .unwind "std::bad_array_new_length" } := by
      rw [enter_call k acc, run_add, run1, run_add, run2, run_add, run3, run_add, run_one, step4, c1,
        show (if (1 : Int) = 0 then 2 else 1) = 1 from rfl, run_two, step5, step6]
    refine ⟨_, .unwind "std::bad_array_new_length", by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := F3.jump 1) rfl
    have ld : Loads m (m3.release (F3.jump 1)) := Loads.of_all kF.all freshF nextF deadF
    exact ⟨rfl, gc.1 thr, h.of_keepsAll fresh ld.keeps, ld⟩
  have c0 : c4 = 0 := by simp [c4, thr]
  let G0 := F3.jump 2
  -- `live 5`, `grown`.
  have h05 : G0.locals[5]? = some (m.next + 5) := by simp [G0, F3, F2, F1, fr, grownCapacityFn_2]
  let M5 := (m3.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  let G1 := fput G0 5 m3.next
  have step5 : P.step orc { mem := m3, made := k1, stack := [G0], status := .running } =
      { mem := M5, made := k1, stack := [G1], status := .running } :=
    step_live (by simp [G0, F3, F2, F1, fr, grownCapacityFn_2]) h05 (by simp [G0, F3, F2, F1, fr, grownCapacityFn_2])
  have I5 : Inv [] (fun _ => False) m M5 G1.locals := I3.live h05 _
  have qM5 : M5.next = m3.next + 1 := by simp [M5]
  have s5 : Slot M5 G1 5 m3.next u64 := live_slot h05 (by simp [G0, F3, F2, F1, fr, grownCapacityFn_2])
  have v05 : Val M5 G1 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v01.over (x := 3) (by decide) (e2 _ (by nx) (by nx))).over (x := 4) (by decide) (e3 _ (by nx) (by nx))).jump 2).live
      (by decide) (by nx) (by nx)
  have v15 : Val M5 G1 1 (m.next + 1) u64 (.int a) :=
    (((v11.over (x := 3) (by decide) (e2 _ (by nx) (by nx))).over (x := 4) (by decide) (e3 _ (by nx) (by nx))).jump 2).live
      (by decide) (by nx) (by nx)
  have v25 : Val M5 G1 2 mE.next u64 (.int s.size) :=
    (((v21.over (x := 3) (by decide) (e2 _ (by nx) (by nx))).over (x := 4) (by decide) (e3 _ (by nx) (by nx))).jump 2).live
      (by decide) (by nx) (by nx)
  -- `live 6`, `2`.
  obtain ⟨m5, run6, v65, I6, e6, l6, n6⟩ := live_assign (P := P) (o := orc) (k := k1) (fr := G1) (x := 6)
    (b := m.next + 6) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 2)) (v := .int 2) I5
    (by simp [G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp [G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp [G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (rvalue_cast_eq (int_const 2) rfl) rfl
  let G2 := (fput G1 6 M5.next).next
  -- `live 7`, `capacity()` into it.
  have h07 : G2.locals[7]? = some (m.next + 7) := by simp [G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]
  let M7 := (m5.endBlock (m.next + 7)).alloc (Blk.fresh .«local» u64.width)
  have qM7 : M7.next = m5.next + 1 := by simp [M7]
  have v0M7 : Val M7 (fput G2 7 m5.next) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (v05.over (x := 6) (by decide) (e6 _ (by nx) (by nx))).live (by decide) (by nx) (by nx)
  obtain ⟨n7, k7, w7, m6c, m6, run7, hp7, v76, I7, o7, nx7⟩ := live_call (P := P) (o := orc) (k := k1) (fr := G2) (x := 7)
    (b := m.next + 7) (ty := u64) (g := capacityFn_2.name) (args := [.copy (.var 0)]) (vs := [.ptr pb off 0]) (M := M7) I6
    (by simp [G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) h07 (by simp [G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2, capacityFn_2]) rfl
    (by simp only [Mem.operands, v0M7.operand, Res.ok_bind, Res.pure_eq])
    (spec_cp pb off s t) found_c ⟨(I6.fresh.endBlock _).alloc _, rfl, h.of_keepsAll fresh (I6.live h07 _).keeps.all⟩ id
    (fun r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v =>
          obtain ⟨rfl, -, ld⟩ := hp
          exact ⟨_, rfl, by simp [MemTy.admits, IntTy.holds]; omega, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone,
            ld.fresh, ld.next⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
  obtain ⟨rfl, -, ld7⟩ := hp7
  have q7 : m5.next + 1 ≤ m6.next := by have := ld7.next; simp [M7] at this; omega
  let G3 := (fput G2 7 m5.next).next
  have m7lt : ∀ c, c < m5.next → c < M7.next := fun c lt => by simp [M7]; omega
  -- `live 8`, `2 * capacity`.
  have v63 : Val m6 G3 6 M5.next u64 (.int 2) :=
    (((v65.live (x := 6) (y := 7) (b0 := m.next + 7) (w := u64.width) (by decide) (by nx) (by nx)).of_loads ld7
      (m7lt _ (by nx))).of_block_eq (o7 _ (by nx))).next
  obtain ⟨m7, run8, v87, I8, e8, l8, n8⟩ := live_assign (P := P) (o := orc) (k := k7) (fr := G3) (x := 8)
    (b := m.next + 8) (ty := u64) (rv := .binop .mul ⟨64, false⟩ (.copy (.var 6)) (.copy (.var 7)))
    (v := .int ((2 * s.bytes.cap : Nat) : Int)) I7
    (by simp [G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp [G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp [G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (rvalue_binop' (v63.live (x := 6) (y := 8) (by decide) (by nx) (by nx)).int
      (v76.live (x := 7) (y := 8) (by decide) (by nx) (by nx)).int
      (TbcHeap.Lowered.VecInt.mul_eval (a := 2) (b := s.bytes.cap) (by decide) (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  let G4 := (fput G3 8 m6.next).next
  -- `grown = 2 * capacity`.
  have s57 : Slot m7 G4 5 m3.next u64 :=
    ((((s5.over (x := 6) (by decide) (e6 _ (by nx) (by nx))).live (x := 5) (y := 7) (b0 := m.next + 7) (w := u64.width)
      (by decide) (by nx) (by nx)).of_loads ld7 (m7lt _ (by nx))).of_block_eq (o7 _ (by nx))).next.over (x := 8)
        (by decide) (e8 _ (by nx) (by nx))
  obtain ⟨m8, hw8, v58, o8, nx8, f8, a8⟩ := s57.store (v := .int ((2 * s.bytes.cap : Nat) : Int))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have step9 : P.step orc { mem := m7, made := k7, stack := [G4], status := .running } =
      { mem := m8, made := k7, stack := [G4.next], status := .running } :=
    step_stmt (by simp [G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp)
      (exec_assign (rvalue_use v87.operand) hw8)
  have I9 : Inv [] (fun _ => False) m m8 (G3.locals.set 8 m6.next) :=
    I8.local_ (fun b lt => o8 b (by nx)) (f8 I8.fresh) a8 (by rw [nx8]; exact Nat.le_refl _)
  -- `live 9`, `size + added`.
  have back : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val M5 G1 y c ty v → y ≠ 6 → y ≠ 7 → y ≠ 8 → c < m3.next →
      c ≠ m.next + 6 → c ≠ m.next + 7 → c ≠ m.next + 8 →
      Val m8 G4.next y c ty v := fun y c ty v hv n6' n7' n8' hc hc6 hc7 hc8 =>
    ((((((hv.over (x := 6) n6' (e6 _ (by nx) (by nx))).live (x := y) (y := 7) (b0 := m.next + 7) (w := u64.width)
      n7' (by nx) (by nx)).of_loads ld7 (m7lt _ (by nx))).of_block_eq (o7 _ (by nx))).next.over (x := 8) n8'
        (e8 _ (by nx) (by nx))).of_block_eq (o8 _ (by nx))).next
  let e9 : Nat := (s.size + a) % 2 ^ 64
  obtain ⟨m9, run10, v99, I10, e10, l10, n10⟩ := live_assign (P := P) (o := orc) (k := k7) (fr := G4.next) (x := 9)
    (b := m.next + 9) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 1)))
    (v := .int (e9 : Int)) I9
    (by simp [G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp [G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp [G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (rvalue_binop' ((back _ _ _ _ v25 (by decide) (by decide) (by decide) (by nx) (by nx) (by nx) (by nx)).live (x := 2) (y := 9) (by decide) (by nx)
        (by nx)).int ((back _ _ _ _ v15 (by decide) (by decide) (by decide) (by nx) (by nx) (by nx) (by nx)).live (x := 1) (y := 9) (by decide) (by nx)
        (by nx)).int (add_wrap (a := s.size) (b := a) (by omega) alt))
    (by simp [MemTy.admits, IntTy.holds, e9]; omega)
  let G5 := (fput G4.next 9 m8.next).next
  -- `live 10`, `grown < size + added`.
  let c10 : Int := if 2 * s.bytes.cap < e9 then 1 else 0
  obtain ⟨m10, run11, v10, I11, e11, l11, n11⟩ := live_assign (P := P) (o := orc) (k := k7) (fr := G5) (x := 10)
    (b := m.next + 10) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 5)) (.copy (.var 9)))
    (v := .int c10) I10
    (by simp [G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (by simp [G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    (rvalue_binop' ((v58.next.over (x := 9) (by decide) (e10 _ (by nx) (by nx))).live (x := 5) (y := 10) (by decide)
        (by nx) (by nx)).int (v99.live (x := 9) (y := 10) (by decide) (by nx) (by nx)).int
      (lt_eval (a := 2 * s.bytes.cap) (b := e9) (by omega) (by simp only [e9]; omega)))
    (by simp only [c10]; split <;> rfl)
  let G6 := (fput G5 10 m9.next).next
  have step12 : P.step orc { mem := m10, made := k7, stack := [G6], status := .running } =
      { mem := m10, made := k7, stack := [G6.jump (if c10 = 0 then 4 else 3)], status := .running } :=
    step_branch' (by simp [G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) v10.int
  have pre : ∀ j, P.run orc (n1 + (2 + (2 + (1 + (1 + (2 + (n7 + (2 + (1 + (2 + (2 + (1 + j))))))))))))
      (grownCapacityFn_2.call m [.ptr pb off 0, .int a] k) =
      P.run orc j { mem := m10, made := k7, stack := [G6.jump (if c10 = 0 then 4 else 3)], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run1, run_add, run2, run_add, run3, run_add, run_one, step4, c0,
      show (if (0 : Int) = 0 then 2 else 1) = 2 from rfl, run_add, run_one, step5, run_add, run6, run_add, run7, run_add,
      run8, run_add, run_one, step9, run_add, run10, run_add, run11, run_add, run_one, step12]
  have v5_10 : Val m10 G6 5 m3.next u64 (.int ((2 * s.bytes.cap : Nat) : Int)) :=
    (v58.next.over (x := 9) (by decide) (e10 _ (by nx) (by nx))).over (x := 10) (by decide) (e11 _ (by nx) (by nx))
  have hc5 : m.next + 12 < m3.next := by nx
  by_cases big : 2 * s.bytes.cap < e9
  · -- `grown = size + added`.
    have c1 : c10 = 1 := by simp [c10, big]
    obtain ⟨m11, run13, v1111, I13, e13, l13, n13⟩ := live_assign (P := P) (o := orc) (k := k7) (fr := G6.jump 3)
      (x := 11) (b := m.next + 11) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 1)))
      (v := .int (e9 : Int)) I11
      (by simp [G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
      (by simp [G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
      (by simp [G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
      (by simp [G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
      (rvalue_binop' (((((back _ _ _ _ v25 (by decide) (by decide) (by decide) (by nx) (by nx) (by nx) (by nx)).over (x := 9) (by decide)
          (e10 _ (by nx) (by nx))).over (x := 10) (by decide) (e11 _ (by nx) (by nx))).jump 3).live (x := 2) (y := 11)
          (by decide) (by nx) (by nx)).int
        (((((back _ _ _ _ v15 (by decide) (by decide) (by decide) (by nx) (by nx) (by nx) (by nx)).over (x := 9) (by decide)
          (e10 _ (by nx) (by nx))).over (x := 10) (by decide) (e11 _ (by nx) (by nx))).jump 3).live (x := 1) (y := 11)
          (by decide) (by nx) (by nx)).int
        (add_wrap (a := s.size) (b := a) (by omega) alt))
      (by simp [MemTy.admits, IntTy.holds, e9]; omega)
    let G7 := (fput (G6.jump 3) 11 m10.next).next
    obtain ⟨m12, hw12, v5_12, o12, nx12, f12, a12⟩ :=
      ((v5_10.jump 3).over (x := 11) (by decide) (e13 _ (by nx) (by nx))).toSlot.store (v := .int (e9 : Int))
        (by simp [MemTy.admits, IntTy.holds, e9]; omega)
    have step14 : P.step orc { mem := m11, made := k7, stack := [G7], status := .running } =
        { mem := m12, made := k7, stack := [G7.next], status := .running } :=
      step_stmt (by simp [G7, G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) (by simp)
        (exec_assign (rvalue_use v1111.operand) hw12)
    have I14 : Inv [] (fun _ => False) m m12 G7.locals :=
      I13.local_ (fun b lt => o12 b (by nx)) (f12 I13.fresh) a12 (by rw [nx12]; exact Nat.le_refl _)
    have step15 : P.step orc { mem := m12, made := k7, stack := [G7.next], status := .running } =
        { mem := m12, made := k7, stack := [⟨grownCapacityFn_2, G7.locals, 4, 0, none⟩], status := .running } :=
      step_goto' (by simp [G7, G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2])
    obtain ⟨j, r, he, tp⟩ := grown_tail P found_r orc m m12 G7.locals k7 e9 m3.next (v5_12.next.retarget rfl rfl) I14
      (by simp [G7, G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) hc5 (by simp only [e9]; omega)
    have hR : P.run orc (n1 + (2 + (2 + (1 + (1 + (2 + (n7 + (2 + (1 + (2 + (2 + (1 + (2 + (1 + (1 + j)))))))))))))))
        (grownCapacityFn_2.call m [.ptr pb off 0, .int a] k) =
        P.run orc j { mem := m12, made := k7, stack := [⟨grownCapacityFn_2, G7.locals, 4, 0, none⟩], status := .running } := by
      rw [pre, c1, show (if (1 : Int) = 0 then 4 else 3) = 3 from rfl, run_add, run13, run_add, run_one, step14, run_add,
        run_one, step15]
    refine ⟨_, r, by rw [hR]; exact he, ?_⟩
    rw [hR]
    simp only [e9] at big
    exact grown_post h fresh ((gc.2 thr).trans (by rw [ite_eq_left big])) tp
  · have c0' : c10 = 0 := by simp [c10, big]
    obtain ⟨j, r, he, tp⟩ := grown_tail P found_r orc m m10 G6.locals k7 (2 * s.bytes.cap) m3.next
      (v5_10.retarget rfl rfl) I11
      (by simp [G6, G5, G4, G3, G2, G1, G0, F3, F2, F1, fr, grownCapacityFn_2]) hc5 (by omega)
    have hR := pre j
    rw [c0', show (if (0 : Int) = 0 then 4 else 3) = 4 from rfl] at hR
    refine ⟨_, r, by rw [hR]; exact he, ?_⟩
    rw [hR]
    simp only [e9] at big
    exact grown_post h fresh ((gc.2 thr).trans (by rw [ite_eq_right big])) tp

end TbcHeap.Lowered.StringInt
