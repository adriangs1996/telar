import TbcHeap.MapSpec

/-!
# The leaf functions `ds::Map` calls

`KeyBits`, `hashOf`, `tagOf`, `controlBytes` and `growthOf`; the spans of control bytes and of entries
(`spanOver`, their constructors, `size()`, `data()`, `first()`, `subspan()`, `operator[]`); the views of
the `Map`'s storage; `setControl`; `emptyControl`; `construct_at` and `destroy_at` of an entry; and
`size()`, `capacity()` and `empty()`, as `TbcHeap/Lowered/MapInt.lean` holds them, against the triples
of `TbcHeap/MapSpec.lean`.
-/

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8 SpanCtorPre SpanCtorPost SpanSizePre ViewSizePost ViewPre ViewDataPost IdPre IdPost)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval wrap64 add_eval)

/-! ## Steps -/

/-- The frame after `live x`, its local `x` the block `n`. -/
private def fput (fr : Frame) (x n : Nat) : Frame := { fr with locals := fr.locals.set x n }.next

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-- Arithmetic on block numbers, through the `next` of the memories `live` makes. -/
local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

/-- A load changes no global. -/
private theorem leaf_load_globals {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.load p ty = .ok (m', v)) :
    m'.globals = m.globals := by
  unfold Mem.load at h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  rfl

/-- A write changes no global. -/
private theorem leaf_write_globals {m m' : Mem} {fr : Frame} {p : Place} {v : Value} (h : m.write fr p v = .ok m') :
    m'.globals = m.globals := by
  unfold Mem.write at h
  obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
  obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok h
  show m1.globals = m.globals
  cases p with
  | var x =>
    unfold Mem.place at h1
    obtain ⟨_, -, h1⟩ := bind_ok h1
    cases (Prod.mk.inj (pure_ok h1)).1
    rfl
  | «at» r off ty =>
    unfold Mem.place at h1
    obtain ⟨_, -, h1⟩ := bind_ok h1
    obtain ⟨⟨m2, base⟩, h2, h1⟩ := bind_ok h1
    obtain ⟨_, -, h1⟩ := bind_ok h1
    cases (Prod.mk.inj (pure_ok h1)).1
    exact leaf_load_globals h2

/-- `live x` then `x = rv`, of a scalar local, `rv` changing nothing. -/
private theorem leaf_live_assign {P : Program} {o : Oracle} {k : Nat} {fr : Frame} {m0 m : Mem} {x b : Nat}
    {ty : MemTy} {rv : Rvalue} {v : Value} {rs : List (Value × Nat)} {own : Nat → Prop}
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
      (∀ b', b' < m0.next → m'.blocks b' = m.blocks b') ∧ m'.next = m.next + 1 ∧ m'.globals = m.globals := by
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
    fun b' lt => eq b' (by omega) (by omega), by rw [n2]; rfl, (leaf_write_globals hw).trans rfl⟩

/-- Another local across `leaf_live_assign`. -/
private theorem _root_.TbcHeap.Val.leafOver {m m' : Mem} {fr : Frame} {y c x n : Nat} {ty : MemTy} {v : Value}
    (h : Val m fr y c ty v) (ne : y ≠ x) (e : m'.blocks c = m.blocks c) : Val m' (fput fr x n).next y c ty v :=
  ⟨⟨⟨by show (fr.locals.set x n)[y]? = some c; rw [List.getElem?_set_ne (Ne.symm ne)]; exact h.loc.1, h.loc.2⟩,
    Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩, by rw [read_of_block_eq e]; exact h.read⟩

/-- A block below the frame across `live`. -/
private theorem leaf_live_low {m : Mem} {b0 w c : Nat} (h1 : c ≠ b0) (h2 : c ≠ m.next) :
    ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks c = m.blocks c := by
  rw [Mem.alloc_other _ _ (by simpa using h2), Mem.endBlock_other _ h1]

/-! ## Functions of values -/

/-- `KeyBits`'s cast of an `int` to `uint64_t`. -/
private theorem wrap_hashOf (k : Int) : (⟨64, false⟩ : IntTy).wrap k = (hashOf k : Int) := by
  simp only [IntTy.wrap, hashOf, Bool.false_eq_true, ite_false]
  exact (Int.toNat_of_nonneg (Int.emod_nonneg k (by decide))).symm

theorem keyBits_correct (t : Value) (k : Int) (ht : MemTy.ptr.admits t = true) (hk : IntOk k) :
    Triple program operatorFn (ArgsPre [t, .int k]) (RetPost (.int (hashOf k))) := by
  intro orc m vs kk ⟨fresh, hvs⟩
  subst hvs
  obtain ⟨hk1, hk2⟩ := hk
  have acc : operatorFn.accepts [t, .int k] = true := by
    have a1 : MemTy.admits (.int ⟨32, true⟩) (.int k) = true := by
      simp [MemTy.admits, TbcCore.IntTy.holds]; omega
    simp [Func.accepts, operatorFn, ht, a1]
  let mE := (m.allocLocals operatorFn.locals [t, .int k]).1
  let fr := entry operatorFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v1 : Val mE fr 1 (m.next + 1) (.int ⟨32, true⟩) (.int k) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  obtain ⟨m1, run1, v21, I1, -, l1, -⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := fr) (x := 2)
    (b := m.next + 2) (ty := u64) (rv := .cast ⟨64, false⟩ (.copy (.var 1))) (v := .int (hashOf k)) I0
    (by simp [fr, operatorFn]) (by simp [fr, operatorFn]) rfl rfl
    (by rw [← wrap_hashOf]; exact rvalue_cast (v1.live (y := 2) (by decide) (by nx) (by nx)).int)
    (by simp [MemTy.admits, TbcCore.IntTy.holds, hashOf]; omega)
  have step2 : program.step orc { mem := m1, made := kk, stack := [(fput fr 2 mE.next).next], status := .running } =
      { mem := m1.release (fput fr 2 mE.next).next, made := kk, stack := [], status := .ret (some (.int (hashOf k))) } :=
    step_ret' (by simp [fr, operatorFn]) v21.operand
  have hR : program.run orc (2 + 1) (operatorFn.call m [t, .int k] kk) =
      { mem := m1.release (fput fr 2 mE.next).next, made := kk, stack := [], status := .ret (some (.int (hashOf k))) } := by
    rw [enter_call kk acc, run_add, run1, run_one, step2]
  refine ⟨_, .ret (some (.int (hashOf k))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  exact ⟨rfl, Untouched.release (fun b lt => by rw [l1 b lt, enter_low lt]) I1.fresh (by have := I1.next; omega)
    I1.conf I1.above⟩


/-- `live x` then `x = g(args)`, the arguments only reading locals: the callee's postcondition, which
must give a value and keep what the frame needs, and the local holding the value. -/
private theorem leaf_live_call {P : Program} {o : Oracle} {k : Nat} {fr : Frame} {m0 m M : Mem} {x b : Nat}
    {ty : MemTy} {g : String} {args : List Operand} {vs : List Value} {f : Func} {pre : Mem → List Value → Prop}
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

private theorem leaf_operands_cons {m : Mem} {fr : Frame} {o : Operand} {os : List Operand} {v : Value}
    {vs : List Value} (h : m.operand fr o = .ok (m, v)) (t : m.operands fr os = .ok (m, vs)) :
    m.operands fr (o :: os) = .ok (m, v :: vs) := by
  simp only [Mem.operands, h, t, Res.ok_bind, Res.pure_eq]

private theorem leaf_operands_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

/-- What a callee's `RetPost` gives `leaf_live_call`. -/
private theorem leaf_ret_keeps {w : Value} {ty : MemTy} {M : Mem} {vs : List Value} {rs : List (Value × Nat)}
    {own : Nat → Prop} (adm : ty.admits w = true) :
    ∀ r m', RetPost w M vs r m' → ∃ v, r = .ret (some v) ∧ ty.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨e, un⟩ => exact ⟨v, rfl, e ▸ adm, KeepsOut.of_eq un.low, un.gone, un.fresh, un.next⟩

theorem hashOf_correct (k : Int) (hk : IntOk k) :
    Triple program hashOfFn (ArgsPre [.int k]) (RetPost (.int (hashOf k))) := by
  intro orc m vs kk ⟨fresh, hvs⟩
  subst hvs
  obtain ⟨hk1, hk2⟩ := hk
  have acc : hashOfFn.accepts [.int k] = true := by
    simp [Func.accepts, hashOfFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals hashOfFn.locals [.int k]).1
  let fr := entry hashOfFn m
  have nextE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) (.int ⟨32, true⟩) (.int k) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`: the empty `KeyBits` temporary, one byte.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, hashOfFn]
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» 1)
  let f1 := fput fr 1 mE.next
  have step1 : program.step orc { mem := mE, made := kk, stack := [fr], status := .running } =
      { mem := m1, made := kk, stack := [f1], status := .running } :=
    step_stmt (st := .live 1) (by simp [fr, hashOfFn]) (by simp) (exec_live (t := .obj 1) h1 (by simp [fr, hashOfFn]))
  have n1 : m1.next = m.next + 5 := by simp [m1, nextE]
  have I1 : Inv [] (fun _ => False) m m1 f1.locals := I0.live h1 _
  have v01 : Val m1 f1 0 (m.next + 0) (.int ⟨32, true⟩) (.int k) := v0.live (by decide) (by nx) (by nx)
  -- `live 2`, `&tmp` into it.
  obtain ⟨m2, run2, v22, I2, e2, l2, n2⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := f1) (x := 2)
    (b := m.next + 2) (ty := .ptr) (rv := .use (.addr 1)) (v := .ptr mE.next 0 0) I1
    (by simp [f1, fr, hashOfFn]) (by simp [f1, fr, hashOfFn]) rfl rfl
    (by simp [Mem.rvalue, Mem.operand, Res.ofOption, f1, fr, hashOfFn]) rfl
  let f2 := (fput f1 2 m1.next).next
  have v02 : Val m2 f2 0 (m.next + 0) (.int ⟨32, true⟩) (.int k) := v01.leafOver (by decide) (e2 _ (by nx) (by nx))
  -- `live 3`, `KeyBits{}(key)` into it.
  have eval3 : ((m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)).operands (fput f2 3 m2.next)
      [.copy (.var 2), .copy (.var 0)] = .ok (_, [.ptr mE.next 0 0, .int k]) :=
    leaf_operands_cons (v22.live (by decide) (by nx) (by nx)).operand
      (leaf_operands_cons (v02.live (by decide) (by nx) (by nx)).operand leaf_operands_nil)
  obtain ⟨n3, k3, w, m3, m3', run3, post3, v33, I3, e3, -⟩ := leaf_live_call (P := program) (o := orc) (k := kk)
    (fr := f2) (x := 3) (b := m.next + 3) (ty := u64) I2
    (by simp [f2, f1, fr, hashOfFn]) (by simp [f2, f1, fr, hashOfFn]) rfl (by simp [f2, f1, fr, hashOfFn]; rfl) rfl eval3
    (keyBits_correct (.ptr mE.next 0 0) k rfl ⟨hk1, hk2⟩) (by decide +kernel) ⟨(I2.fresh.endBlock _).alloc _, rfl⟩
    id (leaf_ret_keeps (by simp [MemTy.admits, TbcCore.IntTy.holds, hashOf]; omega))
  obtain ⟨rfl, un3⟩ := post3
  let f3 := (fput f2 3 m2.next).next
  have step4 : program.step orc { mem := m3', made := k3, stack := [f3], status := .running } =
      { mem := m3'.release f3, made := k3, stack := [], status := .ret (some (.int (hashOf k))) } :=
    step_ret' (by simp [f3, f2, f1, fr, hashOfFn]) v33.operand
  have hR : program.run orc (1 + (2 + (n3 + 1))) (hashOfFn.call m [.int k] kk) =
      { mem := m3'.release f3, made := k3, stack := [], status := .ret (some (.int (hashOf k))) } := by
    rw [enter_call kk acc, run_add, run_one, step1, run_add, run2, run_add, run3, run_one, step4]
  refine ⟨_, .ret (some (.int (hashOf k))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  refine ⟨rfl, Untouched.release (fun b lt => ?_) I3.fresh (by have := I3.next; omega) I3.conf I3.above⟩
  rw [e3 b (by nx), un3.low b (by simp; nx), leaf_live_low (by nx) (by nx), l2 b lt, leaf_live_low (by nx) (by nx),
    enter_low lt]


/-- `hash & 127` of a `uint64_t`. -/
private theorem and127_eval {h : Nat} (hh : h < 2 ^ 64) :
    BitOp.eval .and ⟨64, false⟩ (h : Int) 127 = (h : Int) % 128 := by
  have e1 : ((h : Int) % 2 ^ 64).toNat = h := by rw [Int.emod_eq_of_lt (by omega) (by omega)]; simp
  have e2 : ((127 : Int) % 2 ^ 64).toNat = 2 ^ 7 - 1 := by decide
  simp only [BitOp.eval, IntTy.bitsOf, e1, e2]
  have e3 : Nat.land h (2 ^ 7 - 1) = h % 2 ^ 7 := Nat.and_two_pow_sub_one_eq_mod h 7
  rw [e3, wrap64 (by omega)]
  omega

theorem tagOf_correct (h : Nat) (hh : h < 2 ^ 64) :
    Triple program tagOfFn (ArgsPre [.int h]) (RetPost (.int (h % 128))) := by
  intro orc m vs kk ⟨fresh, hvs⟩
  subst hvs
  have acc : tagOfFn.accepts [.int h] = true := by
    simp [Func.accepts, tagOfFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals tagOfFn.locals [.int h]).1
  let fr := entry tagOfFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) u64 (.int h) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  obtain ⟨m1, run1, v11, I1, e1, l1, n1⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := fr) (x := 1)
    (b := m.next + 1) (ty := u64) (rv := .bitop .and ⟨64, false⟩ (.copy (.var 0)) (.const 127))
    (v := .int ((h : Int) % 128)) I0
    (by simp [fr, tagOfFn]) (by simp [fr, tagOfFn]) rfl rfl
    (by rw [← and127_eval hh]; exact rvalue_bitop' (v0.live (by decide) (by nx) (by nx)).int (int_const _))
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let f1 := (fput fr 1 mE.next).next
  obtain ⟨m2, run2, v22, I2, e2, l2, n2⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := f1) (x := 2)
    (b := m.next + 2) (ty := u8) (rv := .cast ⟨8, false⟩ (.copy (.var 1)))
    (v := .int ((h : Int) % 128)) I1
    (by simp [f1, fr, tagOfFn]) (by simp [f1, fr, tagOfFn]) rfl rfl
    (rvalue_cast_eq (v11.live (by decide) (by nx) (by nx)).int
      (by simp only [IntTy.wrap, Bool.false_eq_true, ite_false]; omega))
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let f2 := (fput f1 2 m1.next).next
  have step3 : program.step orc { mem := m2, made := kk, stack := [f2], status := .running } =
      { mem := m2.release f2, made := kk, stack := [], status := .ret (some (.int ((h : Int) % 128))) } :=
    step_ret' (by simp [f2, f1, fr, tagOfFn]) v22.operand
  have hR : program.run orc (2 + (2 + 1)) (tagOfFn.call m [.int h] kk) =
      { mem := m2.release f2, made := kk, stack := [], status := .ret (some (.int ((h : Int) % 128))) } := by
    rw [enter_call kk acc, run_add, run1, run_add, run2, run_one, step3]
  refine ⟨_, .ret (some (.int ((h : Int) % 128))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  exact ⟨rfl, Untouched.release (fun b lt => by rw [l2 b lt, l1 b lt, enter_low lt]) I2.fresh
    (by have := I2.next; omega) I2.conf I2.above⟩

/-- `count + 8` of a `std::size_t`, which wraps. -/
private theorem add8_eval {c : Nat} :
    TbcCore.BinOp.eval .add ⟨64, false⟩ (c : Int) 8 = .ok (((c : Int) + 8) % 2 ^ 64) := by
  simp only [TbcCore.BinOp.eval, IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1
  omega

theorem controlBytes_correct (c : Nat) (hc : c < 2 ^ 64) :
    Triple program controlBytesFn (ArgsPre [.int c]) (RetPost (.int ((c + 8) % 2 ^ 64))) := by
  intro orc m vs kk ⟨fresh, hvs⟩
  subst hvs
  have acc : controlBytesFn.accepts [.int c] = true := by
    simp [Func.accepts, controlBytesFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals controlBytesFn.locals [.int c]).1
  let fr := entry controlBytesFn m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  obtain ⟨m1, run1, v11, I1, e1, l1, n1⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := fr) (x := 1)
    (b := m.next + 1) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 0)) (.const 8))
    (v := .int (((c : Int) + 8) % 2 ^ 64)) I0
    (by simp [fr, controlBytesFn]) (by simp [fr, controlBytesFn]) rfl rfl
    (rvalue_binop' (v0.live (by decide) (by nx) (by nx)).int (int_const _) add8_eval)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let f1 := (fput fr 1 mE.next).next
  have step2 : program.step orc { mem := m1, made := kk, stack := [f1], status := .running } =
      { mem := m1.release f1, made := kk, stack := [], status := .ret (some (.int (((c : Int) + 8) % 2 ^ 64))) } :=
    step_ret' (by simp [f1, fr, controlBytesFn]) v11.operand
  have hR : program.run orc (2 + 1) (controlBytesFn.call m [.int c] kk) =
      { mem := m1.release f1, made := kk, stack := [], status := .ret (some (.int (((c : Int) + 8) % 2 ^ 64))) } := by
    rw [enter_call kk acc, run_add, run1, run_one, step2]
  refine ⟨_, .ret (some (.int (((c : Int) + 8) % 2 ^ 64))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  exact ⟨by push_cast; rfl, Untouched.release (fun b lt => by rw [l1 b lt, enter_low lt]) I1.fresh
    (by have := I1.next; omega) I1.conf I1.above⟩


/-- `a + b` of `std::size_t`s, which wraps. -/
private theorem addw_eval {a b : Int} :
    TbcCore.BinOp.eval .add ⟨64, false⟩ a b = .ok ((a + b) % 2 ^ 64) := by
  simp only [TbcCore.BinOp.eval, IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1
  omega

/-- `a - b` of `std::size_t`s, which wraps. -/
private theorem subw_eval {a b : Int} :
    TbcCore.BinOp.eval .sub ⟨64, false⟩ a b = .ok ((a - b) % 2 ^ 64) := by
  simp only [TbcCore.BinOp.eval, IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1
  omega

/-- `x / 8` of a `std::size_t`. -/
private theorem div8_eval {x : Int} (h0 : 0 ≤ x) (h1 : x < 2 ^ 64) :
    TbcCore.BinOp.eval .div ⟨64, false⟩ x 8 = .ok (x / 8) := by
  have e1 : x % 2 ^ 64 = x := Int.emod_eq_of_lt h0 h1
  simp only [TbcCore.BinOp.eval, IntTy.divide, IntTy.wrap, Bool.false_eq_true, ite_false, e1, false_and,
    show ((8 : Int) % 2 ^ 64) = 8 from rfl, show ((8 : Int) = 0) = False from by decide,
    Int.tdiv_eq_ediv_of_nonneg h0]
  congr 1
  omega

theorem growthOf_correct (c : Nat) (hc : c < 2 ^ 64) :
    Triple program growthOfFn (ArgsPre [.int c]) (RetPost (.int (growthW c))) := by
  intro orc m vs kk ⟨fresh, hvs⟩
  subst hvs
  have acc : growthOfFn.accepts [.int c] = true := by
    simp [Func.accepts, growthOfFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals growthOfFn.locals [.int c]).1
  let fr := entry growthOfFn m
  have nextE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  obtain ⟨m1, run1, v11, I1, e1, l1, n1⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := fr) (x := 1)
    (b := m.next + 1) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I0
    (by simp [fr, growthOfFn]) (by simp [fr, growthOfFn]) rfl rfl
    (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by decide))) rfl
  let f1 := (fput fr 1 mE.next).next
  have v01 : Val m1 f1 0 (m.next + 0) u64 (.int c) := v0.leafOver (by decide) (e1 _ (by nx) (by nx))
  let s2 : Int := ((c : Int) + 1) % 2 ^ 64
  obtain ⟨m2, run2, v22, I2, e2, l2, n2⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := f1) (x := 2)
    (b := m.next + 2) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 0)) (.copy (.var 1))) (v := .int s2) I1
    (by simp [f1, fr, growthOfFn]) (by simp [f1, fr, growthOfFn]) rfl rfl
    (rvalue_binop' (v01.live (by decide) (by nx) (by nx)).int (v11.live (by decide) (by nx) (by nx)).int addw_eval)
    (by simp [MemTy.admits, TbcCore.IntTy.holds, s2]; omega)
  let f2 := (fput f1 2 m1.next).next
  have v02 : Val m2 f2 0 (m.next + 0) u64 (.int c) := v01.leafOver (by decide) (e2 _ (by nx) (by nx))
  obtain ⟨m3, run3, v33, I3, e3, l3, n3⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := f2) (x := 3)
    (b := m.next + 3) (ty := u64) (rv := .binop .div ⟨64, false⟩ (.copy (.var 2)) (.const 8)) (v := .int (s2 / 8)) I2
    (by simp [f2, f1, fr, growthOfFn]) (by simp [f2, f1, fr, growthOfFn]) rfl rfl
    (rvalue_binop' (v22.live (by decide) (by nx) (by nx)).int (int_const _)
      (div8_eval (by simp only [s2]; omega) (by simp only [s2]; omega)))
    (by simp [MemTy.admits, TbcCore.IntTy.holds, s2]; omega)
  let f3 := (fput f2 3 m2.next).next
  have v03 : Val m3 f3 0 (m.next + 0) u64 (.int c) := v02.leafOver (by decide) (e3 _ (by nx) (by nx))
  obtain ⟨m4, run4, v44, I4, e4, l4, n4⟩ := leaf_live_assign (P := program) (o := orc) (k := kk) (fr := f3) (x := 4)
    (b := m.next + 4) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 0)) (.copy (.var 3)))
    (v := .int (growthW c)) I3
    (by simp [f3, f2, f1, fr, growthOfFn]) (by simp [f3, f2, f1, fr, growthOfFn]) rfl rfl
    (rvalue_binop' (v03.live (by decide) (by nx) (by nx)).int (v33.live (by decide) (by nx) (by nx)).int
      (subw_eval.trans (congrArg Res.ok (by simp only [growthW, s2]; omega))))
    (by have : growthW c < 2 ^ 64 := Nat.mod_lt _ (by decide)
        simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let f4 := (fput f3 4 m3.next).next
  have step5 : program.step orc { mem := m4, made := kk, stack := [f4], status := .running } =
      { mem := m4.release f4, made := kk, stack := [], status := .ret (some (.int (growthW c))) } :=
    step_ret' (by simp [f4, f3, f2, f1, fr, growthOfFn]) v44.operand
  have hR : program.run orc (2 + (2 + (2 + (2 + 1)))) (growthOfFn.call m [.int c] kk) =
      { mem := m4.release f4, made := kk, stack := [], status := .ret (some (.int (growthW c))) } := by
    rw [enter_call kk acc, run_add, run1, run_add, run2, run_add, run3, run_add, run4, run_one, step5]
  refine ⟨_, .ret (some (.int (growthW c))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  exact ⟨rfl, Untouched.release (fun b lt => by rw [l4 b lt, l3 b lt, l2 b lt, l1 b lt, enter_low lt]) I4.fresh
    (by have := I4.next; omega) I4.conf I4.above⟩


/-! ## Pointer identities -/

/-- A function of one pointer that returns it, as `tbc::raw`, `std::__to_address` and `std::data` of an
array are lowered: the shape the proofs below are about, its name and display left free. -/
private def leafIdFn (nm ds : String) : Func :=
  { name := nm, display := ds, locals := [.val .ptr], params := 1,
    blocks := [ { stmts := [], term := .ret (some (.copy (.var 0))), unwind := none } ] }

private theorem leaf_id_core (P : Program) (nm ds : String) (q : Value) :
    Triple P (leafIdFn nm ds) (IdPre q) (IdPost q) := by
  intro orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : (leafIdFn nm ds).accepts [q] = true := by simp [Func.accepts, leafIdFn, aq]
  have v0 : Val (m.allocLocals (leafIdFn nm ds).locals [q]).1 (entry (leafIdFn nm ds) m) 0 (m.next + 0) .ptr q :=
    enter_param rfl rfl
  have hrun : P.run orc 1 ((leafIdFn nm ds).call m [q] k) =
      { mem := (m.allocLocals (leafIdFn nm ds).locals [q]).1.release (entry (leafIdFn nm ds) m), made := k, stack := [],
        status := .ret (some q) } := by
    rw [enter_call k acc, run_one]
    exact step_ret' (by simp [leafIdFn]) v0.operand
  refine ⟨1, .ret (some q), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

/-- `std::to_address(p)`: `std::__to_address(p)`, the function `g`. -/
private def leafToAddrFn (nm ds g : String) : Func :=
  { name := nm, display := ds, locals := [.val .ptr, .val .ptr], params := 1,
    blocks :=
      [ { stmts := [.live 1, .call (some (.var 1)) g [(.copy (.var 0))]], term := .ret (some (.copy (.var 1))), unwind := none } ] }

private theorem leaf_toAddr_core (P : Program) (nm ds g : String) (h : Func) (found : P.find g = some h)
    (spec : ∀ q, Triple P h (IdPre q) (IdPost q)) : ∀ q, Triple P (leafToAddrFn nm ds g) (IdPre q) (IdPost q) := by
  intro q orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : (leafToAddrFn nm ds g).accepts [q] = true := by simp [Func.accepts, leafToAddrFn, aq]
  let mE := (m.allocLocals (leafToAddrFn nm ds g).locals [q]).1
  let fr := entry (leafToAddrFn nm ds g) m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr q := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, leafToAddrFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := .ptr) rfl h1 rfl
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have n1 : m1.next = m.next + 3 := by simp [m1, nextE]
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have s1 : Slot m1 fr1 1 mE.next .ptr := live_slot h1 rfl
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr q := v0.live (by decide) (by omega) (by omega)
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega), enter_low lt]
  have eval : m1.operands fr1 [.copy (.var 0)] = .ok (m1, [q]) := by
    simp only [Mem.operands, v01.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := { mem := m1, made := k, stack := [fr1], status := .running })
    (dest := some (.var 1)) (spec q) rfl rfl (by simp [fr1, fr, leafToAddrFn]) eval found ⟨I1.fresh, rfl, aq⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | none => exact hp2.elim
  | some w =>
  obtain ⟨rfl, un2⟩ := hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.call (KeepsOut.of_eq fun b lt => un2.low b lt) un2.gone un2.fresh un2.next
  obtain ⟨m3, hw3, v13, o3, n3, f3, a3⟩ := (s1.of_block_eq (un2.low _ (by omega))).store aq
  have stepR : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some w) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } :=
    step_resume_some (g := g) (args := [.copy (.var 0)]) (by simp [fr1, fr, leafToAddrFn]) hw3
  have I3 : Inv [] (fun _ => False) m m3 fr1.locals :=
    I2.local_ (fun b lt => o3 b (by omega)) (f3 I2.fresh) a3 (by omega)
  have stepE : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some w) } :=
    step_ret' (by simp [fr1, fr, leafToAddrFn]) v13.next.operand
  have hrun : P.run orc (1 + (n2 + 2)) ((leafToAddrFn nm ds g).call m [w] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some w) } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, hs2, run_two, stepR, stepE]
  refine ⟨_, .ret (some w), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨-, freshF, deadF, nextF⟩ := I3.release (fr := fr1.next) rfl
  refine ⟨rfl, fun b lt => ?_, freshF, nextF, deadF⟩
  show (m3.release fr1.next).blocks b = m.blocks b
  rw [release_low (fr := fr1.next) I3.above lt, o3 b (by omega), un2.low b (by omega), low1 b lt]

/-! ## `std::span<T>`'s constructor and `ds::spanOver<T>` -/

/-- `std::span<T>(T*, size_t)`, whose `std::to_address` is `g`. -/
private def leafSpanFn (nm ds g : String) : Func :=
  { name := nm, display := ds
    locals := [.val .ptr, .val .ptr, .val (.int ⟨64, false⟩), .val .ptr, .val (.int ⟨1, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨1, false⟩), .val .ptr, .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩)]
    params := 3
    blocks :=
      [ { stmts := [.live 3, .call (some (.var 3)) g [(.copy (.var 1))], .assign (.«at» 0 0 .ptr) (.use (.copy (.var 3))), .assign (.«at» 0 8 (.int ⟨64, false⟩)) (.use (.copy (.var 2))), .live 4, .live 5, .assign (.var 5) (.cast ⟨64, false⟩ (.const 0)), .live 6, .assign (.var 6) (.binop .eq ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 5)))], term := .branch (.copy (.var 6)) 3 6, unwind := none },
        { stmts := [], term := .trap "libc++: span: libc++ Hardening assertion __count == 0 || std::to_address(__first) != nullptr failed: passed nullptr with non-zero length in span's constructor (iterator, len) ", unwind := none },
        { stmts := [], term := .ret none, unwind := none },
        { stmts := [.assign (.var 4) (.use (.const 1))], term := .goto 5, unwind := none },
        { stmts := [.assign (.var 4) (.use (.const 0))], term := .goto 5, unwind := none },
        { stmts := [.live 9, .assign (.var 9) (.cast ⟨64, true⟩ (.copy (.var 4)))], term := .branch (.copy (.var 9)) 2 1, unwind := none },
        { stmts := [.live 7, .call (some (.var 7)) g [(.copy (.var 1))], .live 8, .assign (.var 8) (.ptrcmp .ne (.copy (.var 7)) .null)], term := .branch (.copy (.var 8)) 3 4, unwind := none } ] }

/-- `ds::spanOver<T>`, `noexcept`, whose span constructor is `g`. -/
private def leafSpanOverFn (nm ds g : String) : Func :=
  { name := nm, display := ds, locals := [.val .ptr, .val .ptr, .val (.int ⟨64, false⟩)], params := 3
    blocks :=
      [ { stmts := [.call none g [(.copy (.var 0)), (.copy (.var 1)), (.copy (.var 2))]], term := .ret none, unwind := some 1 },
        { stmts := [], term := .trap "std::terminate", unwind := none } ] }

/-- The stores into the 16 bytes at `this`: `+0` and `+8`, inside them. -/
private theorem leaf_inside16 {rb ro : Nat} {rt : Tag} (j : Nat) (ty : MemTy) (h : j + ty.width ≤ 16) :
    ∀ pb poff pt qb qoff qt, Value.ptr rb ro rt = .ptr pb poff pt → Value.ptr rb (ro + j) rt = .ptr qb qoff qt →
      pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 16 := by
  intro pb poff pt qb qoff qt hp hq
  cases hp; cases hq
  exact ⟨rfl, by omega, by omega⟩


/-- The end of `span<char>(char*, size_t)`, from its block 3, where the hardened check passed: `true`
into local 4, then its cast into local 9 and the branch to the return. Below `m.next`, nothing changes. -/
private theorem leaf_span_tail {nm ds g : String} (P : Program) (orc : Oracle) (k : Nat) {rs : List (Value × Nat)} {own : Nat → Prop}
    {m mX : Mem} (fr : Frame) (hf : fr.func = leafSpanFn nm ds g) (hb : fr.block = 3) (hi : fr.index = 0) {b4 b9 : Nat}
    (s4 : Slot mX fr 4 b4 bool) (h9 : fr.locals[9]? = some b9) (ne : b4 ≠ b9) (lt4 : b4 < mX.next)
    (I : Inv rs own m mX fr.locals) :
    ∃ j M, P.run orc j { mem := mX, made := k, stack := [fr], status := .running } =
        { mem := M, made := k, stack := [], status := .ret none } ∧
      (∀ b, b < m.next → M.blocks b = mX.blocks b) ∧
      KeepsOut m.next m M rs own ∧ M.Fresh ∧ M.DeadFrom m.next ∧ m.next ≤ M.next := by
  have m4 : m.next ≤ b4 := I.above b4 (List.mem_of_getElem? s4.loc.1)
  have m9 : m.next ≤ b9 := I.above b9 (List.mem_of_getElem? h9)
  -- `true` into local 4, and on to block 5.
  obtain ⟨m1, hw1, v41, o1, n1, f1, a1⟩ := s4.store (v := .int 1) rfl
  have st1 : P.step orc { mem := mX, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt (by simp [hf, hb, hi, leafSpanFn]) (by simp) (exec_assign rvalue_const hw1)
  have I1 : Inv rs own m m1 fr.locals := I.local_ (fun b' lt => o1 b' (by omega)) (f1 I.fresh) a1 (Nat.le_of_eq n1.symm)
  have st2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m1, made := k, stack := [fr.next.jump 5], status := .running } :=
    step_goto' (by simp [hf, hb, hi, leafSpanFn])
  -- `live 9`, the cast into it, and the branch to block 2.
  let f2 := fr.next.jump 5
  have st3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f2) (m := m1) (ty := .int ⟨64, true⟩)
    (by simp [f2, hf, leafSpanFn]) h9 (by simp [f2, hf, leafSpanFn])
  let m3 := (m1.endBlock b9).alloc (Blk.fresh .«local» (MemTy.int ⟨64, true⟩).width)
  let f3 : Frame := { f2 with locals := f2.locals.set 9 m1.next }.next
  have I3 : Inv rs own m m3 f3.locals := I1.live h9 _
  have v43 : Val m3 f3 4 b4 bool (.int 1) := (v41.next.jump 5).live (by decide) ne (by omega)
  have sl9 : Slot m3 f3 9 m1.next (.int ⟨64, true⟩) := live_slot h9 (by simp [f2, hf, leafSpanFn])
  obtain ⟨m4, hw4, v94, o4, n4, f4, a4⟩ := sl9.store (v := .int 1) rfl
  have st4 : P.step orc { mem := m3, made := k, stack := [f3], status := .running } =
      { mem := m4, made := k, stack := [f3.next], status := .running } :=
    step_stmt (by simp [f3, f2, hf, leafSpanFn]) (by simp) (exec_assign (rvalue_cast_eq (ty := ⟨64, true⟩) v43.int rfl) hw4)
  have I4 : Inv rs own m m4 f3.locals :=
    I3.local_ (fun b' lt => o4 b' (by have := I.next; omega)) (f4 I3.fresh) a4
      (Nat.le_of_eq n4.symm)
  let fJ := f3.next.jump (if (1 : Int) = 0 then 1 else 2)
  have st5 : P.step orc { mem := m4, made := k, stack := [f3.next], status := .running } =
      { mem := m4, made := k, stack := [fJ], status := .running } :=
    step_branch' (by simp [f3, f2, hf, leafSpanFn]) v94.next.int
  have st6 : P.step orc { mem := m4, made := k, stack := [fJ], status := .running } =
      { mem := m4.release fJ, made := k, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fJ, f3, f2, hf, leafSpanFn])
  have hrun : P.run orc (3 + 3) { mem := mX, made := k, stack := [fr], status := .running } =
      { mem := m4.release fJ, made := k, stack := [], status := .ret none } := by
    rw [run_add, run_three, run_three, st1, st2, st3, st4, st5, st6]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fJ) rfl
  refine ⟨_, _, hrun, fun b lt => ?_, kF, freshF, deadF, nextF⟩
  rw [release_low (fr := fJ) I4.above lt, o4 b (by have := I.next; omega), leaf_live_low (by omega) (by omega),
    o1 b (by omega)]

private theorem leaf_spanCtor_core (P : Program) (nm ds g : String) (h : Func) (found : P.find g = some h)
    (spec : ∀ q, Triple P h (IdPre q) (IdPost q)) :
    ∀ r p n, Triple P (leafSpanFn nm ds g) (SpanCtorPre r p n) (SpanCtorPost r p n) := by
  intro r p n orc m vs k ⟨fresh, hvs, w, fits, nlt, hp⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have fit : ro + 16 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have ap : MemTy.ptr.admits p = true := by rcases hp with ⟨rfl, -⟩ | ⟨b, o, tg, rfl, -⟩ <;> rfl
  have acc : (leafSpanFn nm ds g).accepts [.ptr rb ro rt, p, .int n] = true := by
    simp [Func.accepts, leafSpanFn, ap]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals (leafSpanFn nm ds g).locals [.ptr rb ro rt, p, .int n]).1
  let fr := entry (leafSpanFn nm ds g) m
  have nextE : mE.next = m.next + 10 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr p := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 3`, `std::to_address(__first)` into it.
  have h3 : fr.locals[3]? = some (m.next + 3) := by simp [fr, leafSpanFn]
  have st1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := .ptr) rfl h3 rfl
  let m1 := (mE.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let f1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  have e1 : m1.next = m.next + 11 := by simp only [m1, Mem.alloc_next, Mem.endBlock_next]; omega
  have I1 : Inv rs (fun _ => False) m m1 f1.locals := I0.live h3 _
  have sl3 : Slot m1 f1 3 mE.next .ptr := live_slot h3 rfl
  have v01 : Val m1 f1 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 f1 1 (m.next + 1) .ptr p := v1.live (by decide) (by omega) (by omega)
  have v21 : Val m1 f1 2 (m.next + 2) u64 (.int n) := v2.live (by decide) (by omega) (by omega)
  have l1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [leaf_live_low (by omega) (by omega), enter_low lt]
  have eval1 : m1.operands f1 [.copy (.var 1)] = .ok (m1, [p]) := by
    simp only [Mem.operands, v11.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨j2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := { mem := m1, made := k, stack := [f1], status := .running })
    (dest := some (.var 3)) (spec p) rfl rfl (by simp [f1, fr, leafSpanFn])
    eval1 found ⟨I1.fresh, rfl, ap⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | none => exact hp2.elim
  | some q2 =>
  obtain ⟨e2, un2⟩ := hp2
  subst q2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv rs (fun _ => False) m m2 f1.locals :=
    I1.call (KeepsOut.of_eq fun b lt => un2.low b lt) un2.gone un2.fresh un2.next
  obtain ⟨m3, hw3, v33, o3, n3, f3', a3⟩ := (sl3.of_block_eq (un2.low _ (by omega))).store ap
  have stR : P.step orc { mem := m2, made := k2, stack := [f1], status := .ret (some p) } =
      { mem := m3, made := k2, stack := [f1.next], status := .running } :=
    step_resume_some (g := g) (args := [.copy (.var 1)])
      (by simp [f1, fr, leafSpanFn]) hw3
  have I3 : Inv rs (fun _ => False) m m3 f1.locals :=
    I2.local_ (fun b' lt => o3 b' (by omega)) (f3' I2.fresh) a3 (Nat.le_of_eq n3.symm)
  have e3 : m.next + 11 ≤ m3.next := by have := un2.next; omega
  have l3 : ∀ b, b < m.next → m3.blocks b = m.blocks b := fun b lt => by
    rw [o3 b (by omega), un2.low b (by omega), l1 b lt]
  let f2 := f1.next
  have v03 : Val m3 f2 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    ((v01.of_block_eq (un2.low _ (by omega))).of_block_eq (o3 _ (by omega))).next
  have v13 : Val m3 f2 1 (m.next + 1) .ptr p :=
    ((v11.of_block_eq (un2.low _ (by omega))).of_block_eq (o3 _ (by omega))).next
  have v23 : Val m3 f2 2 (m.next + 2) u64 (.int n) :=
    ((v21.of_block_eq (un2.low _ (by omega))).of_block_eq (o3 _ (by omega))).next
  -- `__data_ = to_address(__first)`.
  have w3 : m3.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq (l3 rb rlt) w
  have off0 : m3.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := m3) (t := rt) 0 w3.alive (by rw [l3 rb rlt]; omega)
  obtain ⟨m4, hs4, w4, rd4, sz4, n4, o4⟩ :=
    store_canWrite w3 (ty := .ptr) (v := p) (by rw [l3 rb rlt]; simp [MemTy.width]; omega) ap
  have st3 : P.step orc { mem := m3, made := k2, stack := [f2], status := .running } =
      { mem := m4, made := k2, stack := [f2.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v33.next.operand) (write_at v03.loc v03.own v03.read off0 hs4))
  have I4 : Inv rs (fun _ => False) m m4 f1.locals :=
    I3.store hs4 (List.mem_singleton_self _) (leaf_inside16 0 .ptr (by decide)) ⟨_, _, _, rfl⟩
  -- `__size_ = __count`.
  have off8 : m4.offset (.ptr rb ro rt) ((8 : Nat) : Int) 1 = .ok (.ptr rb (ro + 8) rt) :=
    offset_in 8 w4.alive (by rw [sz4, l3 rb rlt]; omega)
  have v04 : Val m4 f2.next 0 (m.next + 0) .ptr (.ptr rb ro rt) := (v03.of_block_eq (o4 _ (by omega))).next
  have v14 : Val m4 f2.next 1 (m.next + 1) .ptr p := (v13.of_block_eq (o4 _ (by omega))).next
  have v24 : Val m4 f2.next 2 (m.next + 2) u64 (.int n) := (v23.of_block_eq (o4 _ (by omega))).next
  obtain ⟨m5, hs5, w5, rd5, -, n5, o5⟩ := store_canWrite (w4.move (ro + 8)) (ty := u64) (v := .int n)
    (by rw [sz4, l3 rb rlt]; simp [MemTy.width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have st4 : P.step orc { mem := m4, made := k2, stack := [f2.next], status := .running } =
      { mem := m5, made := k2, stack := [f2.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v24.operand) (write_at v04.loc v04.own v04.read off8 hs5))
  have I5 : Inv rs (fun _ => False) m m5 f1.locals :=
    I4.store hs5 (List.mem_singleton_self _) (leaf_inside16 8 u64 (by decide)) ⟨_, _, _, rfl⟩
  have rp5 : m5.read (.ptr rb ro rt) .ptr = some p := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd4
  have e5 : m5.next = m3.next := by rw [n5, n4]
  -- Where `__first` points, if anywhere, is alive still.
  have al5 : ∀ b o tg, p = .ptr b o tg → (m.blocks b).alive = true → b < m.next ∧ (m5.blocks b).alive = true := by
    intro b o tg _ al
    have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at al; cases al
    exact ⟨blt, by rw [alive_store hs5, alive_store hs4, l3 b blt]; exact al⟩
  -- `live 4`, `live 5`, `0` into 5.
  let f4 := f2.next.next
  have h4 : f4.locals[4]? = some (m.next + 4) := by simp [f4, f2, f1, fr, leafSpanFn]
  have st5 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f4) (m := m5) (ty := bool) rfl h4 rfl
  let m6 := (m5.endBlock (m.next + 4)).alloc (Blk.fresh .«local» bool.width)
  let f6 : Frame := { f4 with locals := f4.locals.set 4 m5.next }.next
  have e6 : m6.next = m5.next + 1 := by simp only [m6, Mem.alloc_next, Mem.endBlock_next]
  have I6 : Inv rs (fun _ => False) m m6 f6.locals := I5.live h4 _
  have sl4 : Slot m6 f6 4 m5.next bool := live_slot h4 rfl
  have l6 : ∀ b, b < m.next → m6.blocks b = m5.blocks b := fun b lt => leaf_live_low (by omega) (by omega)
  have h5 : f6.locals[5]? = some (m.next + 5) := by simp [f6, f4, f2, f1, fr, leafSpanFn]
  have st6 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f6) (m := m6) (ty := u64) rfl h5 rfl
  let m7 := (m6.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  let f7 : Frame := { f6 with locals := f6.locals.set 5 m6.next }.next
  have e7 : m7.next = m5.next + 2 := by simp only [m7, Mem.alloc_next, Mem.endBlock_next]; omega
  have I7 : Inv rs (fun _ => False) m m7 f7.locals := I6.live h5 _
  have sl5 : Slot m7 f7 5 m6.next u64 := live_slot h5 rfl
  have l7 : ∀ b, b < m.next → m7.blocks b = m5.blocks b := fun b lt => by
    rw [leaf_live_low (by omega) (by omega), l6 b lt]
  obtain ⟨m8, hw8, v58, o8, n8, f8', a8⟩ := sl5.store (v := .int 0) rfl
  have st7 : P.step orc { mem := m7, made := k2, stack := [f7], status := .running } =
      { mem := m8, made := k2, stack := [f7.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq (int_const 0) rfl) hw8)
  have I8 : Inv rs (fun _ => False) m m8 f7.locals :=
    I7.local_ (fun b' lt => o8 b' (by omega)) (f8' I7.fresh) a8 (Nat.le_of_eq n8.symm)
  have l8 : ∀ b, b < m.next → m8.blocks b = m5.blocks b := fun b lt => by rw [o8 b (by omega), l7 b lt]
  -- `live 6`, `__count == 0` into it, and the branch.
  let f8 := f7.next
  have h6 : f8.locals[6]? = some (m.next + 6) := by simp [f8, f7, f6, f4, f2, f1, fr, leafSpanFn]
  have st8 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f8) (m := m8) (ty := bool) rfl h6 rfl
  let m9 := (m8.endBlock (m.next + 6)).alloc (Blk.fresh .«local» bool.width)
  let f9 : Frame := { f8 with locals := f8.locals.set 6 m8.next }.next
  have e9 : m9.next = m5.next + 3 := by simp only [m9, Mem.alloc_next, Mem.endBlock_next]; omega
  have I9 : Inv rs (fun _ => False) m m9 f9.locals := I8.live h6 _
  have sl6 : Slot m9 f9 6 m8.next bool := live_slot h6 rfl
  have l9 : ∀ b, b < m.next → m9.blocks b = m5.blocks b := fun b lt => by
    rw [leaf_live_low (by omega) (by omega), l8 b lt]
  have v26 : Val m6 f6 2 (m.next + 2) u64 (.int n) :=
    (v24.of_block_eq (o5 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v27 : Val m7 f7 2 (m.next + 2) u64 (.int n) := v26.live (by decide) (by omega) (by omega)
  have v29 : Val m9 f9 2 (m.next + 2) u64 (.int n) :=
    (v27.of_block_eq (o8 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v59 : Val m9 f9 5 m6.next u64 (.int 0) := v58.next.live (by decide) (by omega) (by omega)
  obtain ⟨m10, hw10, v6a, o10, n10, f10', a10⟩ := sl6.store (v := .int (if n = 0 then 1 else 0)) (by split <;> rfl)
  have st9 : P.step orc { mem := m9, made := k2, stack := [f9], status := .running } =
      { mem := m10, made := k2, stack := [f9.next], status := .running } :=
    step_stmt rfl (by simp)
      (exec_assign (rvalue_binop' v29.int v59.int (eq_eval (b := 0) nlt (by decide))) hw10)
  have I10 : Inv rs (fun _ => False) m m10 f9.locals :=
    I9.local_ (fun b' lt => o10 b' (by omega)) (f10' I9.fresh) a10 (Nat.le_of_eq n10.symm)
  have e10 : m10.next = m5.next + 3 := by omega
  have l10 : ∀ b, b < m.next → m10.blocks b = m5.blocks b := fun b lt => by rw [o10 b (by omega), l9 b lt]
  let f10 := f9.next
  have sl47 : Slot m7 f7 4 m5.next bool := sl4.live (by decide) (by omega) (by omega)
  have sl49 : Slot m9 f9 4 m5.next bool := (sl47.of_block_eq (o8 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have sl4' : Slot m10 f10 4 m5.next bool := (sl49.of_block_eq (o10 _ (by omega))).next
  have hrun0 : ∀ j, P.run orc (1 + (j2 + (1 + (2 + (2 + (2 + (1 + j))))))) ((leafSpanFn nm ds g).call m [.ptr rb ro rt, p, .int n] k) =
      P.run orc j { mem := m10, made := k2, stack := [f10], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run_one, st1, run_add, hs2, run_add, run_one, stR, run_add, run_two, st3,
      st4, run_add, run_two, st5, st6, run_add, run_two, st7, st8, run_add, run_one, st9]
  -- Both ways end in `span_tail`; what it leaves is the postcondition.
  have finish : ∀ j M kk, P.run orc j ((leafSpanFn nm ds g).call m [.ptr rb ro rt, p, .int n] k) =
      { mem := M, made := kk, stack := [], status := .ret none } → M.blocks rb = m5.blocks rb →
      KeepsOut m.next m M rs (fun _ => False) → M.Fresh → M.DeadFrom m.next → m.next ≤ M.next →
      ∃ j r, (P.run orc j ((leafSpanFn nm ds g).call m [.ptr rb ro rt, p, .int n] k)).Ends r ∧
        SpanCtorPost (.ptr rb ro rt) p n m [.ptr rb ro rt, p, .int n] r
          (P.run orc j ((leafSpanFn nm ds g).call m [.ptr rb ro rt, p, .int n] k)).mem := by
    intro j M kk hr bM kF freshF deadF nextF
    refine ⟨j, .ret none, by rw [hr]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hr]
    exact ⟨by rw [read_of_block_eq bM]; exact rp5, by rw [Value.shift, read_of_block_eq bM]; exact rd5,
      ⟨kF.single, canWrite_of_block_eq bM (w5.move ro), freshF, nextF, deadF⟩⟩
  have h9 : ∀ fr' : Frame, fr'.locals = f9.locals → fr'.locals[9]? = some (m.next + 9) := by
    intro fr' e; rw [e]; simp [f9, f8, f7, f6, f4, f2, f1, fr, leafSpanFn]
  by_cases hn : n = 0
  · -- `__count == 0`: the check passes at once.
    have v6' : Val m10 f10 6 m8.next bool (.int 1) := by have := v6a.next; rwa [ite_eq_left hn] at this
    have st10 : P.step orc { mem := m10, made := k2, stack := [f10], status := .running } =
        { mem := m10, made := k2, stack := [f10.jump 3], status := .running } :=
      step_branch' rfl v6'.int
    obtain ⟨j, M, hrT, lowT, kF, freshF, deadF, nextF⟩ := leaf_span_tail P orc k2 (f10.jump 3) rfl rfl rfl
      (sl4'.jump 3) (h9 _ rfl) (by omega) (by omega) I10
    refine finish (1 + (j2 + (1 + (2 + (2 + (2 + (1 + (1 + j)))))))) M k2 ?_ (by rw [lowT rb rlt, l10 rb rlt]) kF freshF deadF nextF
    rw [hrun0, run_add, run_one, st10, hrT]
  · -- `__count != 0`: `__first` is not null, and `to_address(__first) != nullptr`.
    obtain ⟨b, o, tg, rfl, alb⟩ : ∃ b o tg, p = .ptr b o tg ∧ (m.blocks b).alive = true := by
      rcases hp with ⟨-, h0⟩ | h
      · exact absurd h0 hn
      · exact h
    obtain ⟨blt, al5'⟩ := al5 b o tg rfl alb
    have v6' : Val m10 f10 6 m8.next bool (.int 0) := by have := v6a.next; rwa [ite_eq_right hn] at this
    have st10 : P.step orc { mem := m10, made := k2, stack := [f10], status := .running } =
        { mem := m10, made := k2, stack := [f10.jump 6], status := .running } :=
      step_branch' rfl v6'.int
    -- `live 7`, `std::to_address(__first)` into it.
    let f11 := f10.jump 6
    have h7 : f11.locals[7]? = some (m.next + 7) := by simp [f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, leafSpanFn]
    have st11 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f11) (m := m10) (ty := .ptr) rfl h7 rfl
    let m11 := (m10.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f12 : Frame := { f11 with locals := f11.locals.set 7 m10.next }.next
    have e11 : m11.next = m5.next + 4 := by simp only [m11, Mem.alloc_next, Mem.endBlock_next]; omega
    have I11 : Inv rs (fun _ => False) m m11 f12.locals := I10.live h7 _
    have sl7 : Slot m11 f12 7 m10.next .ptr := live_slot h7 rfl
    have l11 : ∀ b, b < m.next → m11.blocks b = m5.blocks b := fun b lt => by
      rw [leaf_live_low (by omega) (by omega), l10 b lt]
    have v16 : Val m6 f6 1 (m.next + 1) .ptr (.ptr b o tg) :=
      (v14.of_block_eq (o5 _ (by omega))).next.live (by decide) (by omega) (by omega)
    have v17 : Val m7 f7 1 (m.next + 1) .ptr (.ptr b o tg) := v16.live (by decide) (by omega) (by omega)
    have v19 : Val m9 f9 1 (m.next + 1) .ptr (.ptr b o tg) :=
      (v17.of_block_eq (o8 _ (by omega))).next.live (by decide) (by omega) (by omega)
    have v1b : Val m11 f12 1 (m.next + 1) .ptr (.ptr b o tg) :=
      ((v19.of_block_eq (o10 _ (by omega))).next.jump 6).live (by decide) (by omega) (by omega)
    have eval11 : m11.operands f12 [.copy (.var 1)] = .ok (m11, [.ptr b o tg]) := by
      simp only [Mem.operands, v1b.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨j12, r12, m12, hp12, ha12⟩ := call_rule (o := orc)
      (s := { mem := m11, made := k2, stack := [f12], status := .running })
      (dest := some (.var 7)) (spec (.ptr b o tg)) rfl rfl
      (by simp [f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, leafSpanFn])
      eval11 found ⟨I11.fresh, rfl, ap⟩
    cases r12 with
    | trap => exact hp12.elim
    | unwind _ => exact hp12.elim
    | ret rv =>
    cases rv with
    | none => exact hp12.elim
    | some q12 =>
    obtain ⟨e12, un12⟩ := hp12
    subst q12
    obtain ⟨k12, hs12⟩ := ha12.ret_ex
    have I12 : Inv rs (fun _ => False) m m12 f12.locals :=
      I11.call (KeepsOut.of_eq fun b lt => un12.low b lt) un12.gone un12.fresh un12.next
    obtain ⟨m13, hw13, v7d, o13, n13, f13', a13⟩ := (sl7.of_block_eq (un12.low _ (by omega))).store ap
    have stR2 : P.step orc { mem := m12, made := k12, stack := [f12], status := .ret (some (.ptr b o tg)) } =
        { mem := m13, made := k12, stack := [f12.next], status := .running } :=
      step_resume_some (g := g) (args := [.copy (.var 1)])
        (by simp [f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, leafSpanFn]) hw13
    have I13 : Inv rs (fun _ => False) m m13 f12.locals :=
      I12.local_ (fun b' lt => o13 b' (by omega)) (f13' I12.fresh) a13 (Nat.le_of_eq n13.symm)
    have e13 : m5.next + 4 ≤ m13.next := by have := un12.next; omega
    have l13 : ∀ b, b < m.next → m13.blocks b = m5.blocks b := fun b lt => by
      rw [o13 b (by omega), un12.low b (by omega), l11 b lt]
    -- `live 8`, `to_address(__first) != nullptr` into it, and the branch.
    let f13 := f12.next
    have h8 : f13.locals[8]? = some (m.next + 8) := by
      simp [f13, f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, leafSpanFn]
    have st13 := step_live (P := P) (o := orc) (k := k12) (more := []) (fr := f13) (m := m13) (ty := bool) rfl h8 rfl
    let m14 := (m13.endBlock (m.next + 8)).alloc (Blk.fresh .«local» bool.width)
    let f14 : Frame := { f13 with locals := f13.locals.set 8 m13.next }.next
    have e14 : m14.next = m13.next + 1 := by simp only [m14, Mem.alloc_next, Mem.endBlock_next]
    have I14 : Inv rs (fun _ => False) m m14 f14.locals := I13.live h8 _
    have sl8 : Slot m14 f14 8 m13.next bool := live_slot h8 rfl
    have l14 : ∀ b, b < m.next → m14.blocks b = m5.blocks b := fun b lt => by
      rw [leaf_live_low (by omega) (by omega), l13 b lt]
    have v7e : Val m14 f14 7 m10.next .ptr (.ptr b o tg) := v7d.next.live (by decide) (by omega) (by omega)
    have hc : m14.ptrCmp .ne (.ptr b o tg) .null = .ok 1 := by
      simp only [Mem.ptrCmp, ptrEq_ptr_null (by rw [l14 b blt]; exact al5' : (m14.blocks b).alive = true)]
      rfl
    obtain ⟨m15, hw15, v8f, o15, n15, f15', a15⟩ := sl8.store (v := .int 1) rfl
    have st14 : P.step orc { mem := m14, made := k12, stack := [f14], status := .running } =
        { mem := m15, made := k12, stack := [f14.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_ptrcmp' v7e.operand operand_null hc) hw15)
    have I15 : Inv rs (fun _ => False) m m15 f14.locals :=
      I14.local_ (fun b' lt => o15 b' (by omega)) (f15' I14.fresh) a15 (Nat.le_of_eq n15.symm)
    have l15 : ∀ b, b < m.next → m15.blocks b = m5.blocks b := fun b lt => by rw [o15 b (by omega), l14 b lt]
    have st15 : P.step orc { mem := m15, made := k12, stack := [f14.next], status := .running } =
        { mem := m15, made := k12, stack := [f14.next.jump 3], status := .running } :=
      step_branch' rfl v8f.next.int
    have sl411 : Slot m11 f12 4 m5.next bool := (sl4'.jump 6).live (by decide) (by omega) (by omega)
    have sl413 : Slot m13 f12 4 m5.next bool :=
      (sl411.of_block_eq (un12.low _ (by omega))).of_block_eq (o13 _ (by omega))
    have sl414 : Slot m14 f14 4 m5.next bool := sl413.next.live (by decide) (by omega) (by omega)
    have sl4b : Slot m15 (f14.next.jump 3) 4 m5.next bool := ((sl414.of_block_eq (o15 _ (by omega))).next).jump 3
    have h9b : (f14.next.jump 3).locals[9]? = some (m.next + 9) := by
      simp [f14, f13, f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, leafSpanFn]
    obtain ⟨j, M, hrT, lowT, kF, freshF, deadF, nextF⟩ := leaf_span_tail P orc k12 (f14.next.jump 3) rfl rfl rfl
      sl4b h9b (by omega) (by omega) I15
    refine finish (1 + (j2 + (1 + (2 + (2 + (2 + (1 + (1 + (1 + (j12 + (1 + (1 + (2 + j))))))))))))) M k12 ?_
      (by rw [lowT rb rlt, l15 rb rlt]) kF freshF deadF nextF
    rw [hrun0, run_add, run_one, st10, run_add, run_one, st11, run_add, hs12, run_add, run_one, stR2, run_add, run_one,
      st13, run_add, run_two, st14, st15, hrT]

/-- `telar::ds::spanOver<char>`, `noexcept`: the constructor's call, whose unwind would go to
`std::terminate`, which the constructor's triple rules out. -/
private theorem leaf_spanOver_core (P : Program) (nm ds g : String) (h : Func) (found_span : P.find g = some h)
    (spec : ∀ r p n, Triple P h (SpanCtorPre r p n) (SpanCtorPost r p n)) :
    ∀ r p n, Triple P (leafSpanOverFn nm ds g) (SpanCtorPre r p n) (SpanCtorPost r p n) := by
  intro r p n orc m vs k ⟨fresh, hvs, w, fits, nlt, hp⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have ap : MemTy.ptr.admits p = true := by rcases hp with ⟨rfl, -⟩ | ⟨b, o, tg, rfl, -⟩ <;> rfl
  have acc : (leafSpanOverFn nm ds g).accepts [.ptr rb ro rt, p, .int n] = true := by
    simp [Func.accepts, leafSpanOverFn, ap]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals (leafSpanOverFn nm ds g).locals [.ptr rb ro rt, p, .int n]).1
  let fr := entry (leafSpanOverFn nm ds g) m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr p := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have eval : mE.operands fr [.copy (.var 0), .copy (.var 1), .copy (.var 2)] = .ok (mE, [.ptr rb ro rt, p, .int n]) := by
    simp only [Mem.operands, v0.operand, v1.operand, v2.operand, Res.ok_bind, Res.pure_eq]
  have pre : SpanCtorPre (.ptr rb ro rt) p n mE [.ptr rb ro rt, p, .int n] := by
    refine ⟨I0.fresh, rfl, canWrite_of_block_eq (enter_low rlt) w,
      fun b o t e => by cases e; rw [enter_low rlt]; exact fits _ _ _ rfl, nlt, ?_⟩
    rcases hp with h | ⟨b, o, tg, rfl, al⟩
    · exact Or.inl h
    · have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at al; cases al
      exact Or.inr ⟨b, o, tg, rfl, by rw [enter_low blt]; exact al⟩
  obtain ⟨j1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
    (dest := none) (spec (.ptr rb ro rt) p n) rfl rfl
    (by simp [fr, leafSpanOverFn]) eval found_span pre
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨rp1, rn1, W⟩ := hp1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv rs (fun _ => False) m m1 fr.locals :=
    I0.call (KeepsOut.of_keeps W.keeps ⟨16, List.mem_singleton_self _, Nat.le_refl _⟩) W.dead W.fresh W.next
  have stR : P.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } :=
    step_resume (g := g) (args := [.copy (.var 0), .copy (.var 1), .copy (.var 2)])
      (by simp [fr, leafSpanOverFn])
  have stE : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : P.run orc (j1 + 2) ((leafSpanOverFn nm ds g).call m [.ptr rb ro rt, p, .int n] k) =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, hs1, run_two, stR, stE]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  have bF : (m1.release fr.next).blocks rb = m1.blocks rb := release_low (fr := fr.next) I1.above rlt
  exact ⟨by rw [read_of_block_eq bF]; exact rp1, by rw [Value.shift, read_of_block_eq bF]; exact rn1,
    ⟨kF.single, canWrite_of_block_eq bF W.write, freshF, nextF, deadF⟩⟩

/-! ## `std::span<char>::operator[]` -/


/-! ## The spans of `program` -/

private theorem leaf_found_ta2 : program.find __to_addressFn_3.name = some __to_addressFn_3 := by decide +kernel
private theorem leaf_found_ta3 : program.find __to_addressFn_4.name = some __to_addressFn_4 := by decide +kernel
private theorem leaf_found_ta4 : program.find __to_addressFn_2.name = some __to_addressFn_2 := by decide +kernel
private theorem leaf_found_ta5 : program.find __to_addressFn_5.name = some __to_addressFn_5 := by decide +kernel
private theorem leaf_found_to2 : program.find to_addressFn_2.name = some to_addressFn_2 := by decide +kernel
private theorem leaf_found_to3 : program.find to_addressFn_3.name = some to_addressFn_3 := by decide +kernel
private theorem leaf_found_to4 : program.find to_addressFn_4.name = some to_addressFn_4 := by decide +kernel
private theorem leaf_found_to5 : program.find to_addressFn_5.name = some to_addressFn_5 := by decide +kernel
private theorem leaf_found_span : program.find spanFn.name = some spanFn := by decide +kernel
private theorem leaf_found_span2 : program.find spanFn_2.name = some spanFn_2 := by decide +kernel
private theorem leaf_found_span3 : program.find spanFn_3.name = some spanFn_3 := by decide +kernel
private theorem leaf_found_span4 : program.find spanFn_4.name = some spanFn_4 := by decide +kernel

private theorem leaf_toAddr2 : ∀ q, Triple program to_addressFn_2 (IdPre q) (IdPost q) :=
  leaf_toAddr_core program to_addressFn_2.name to_addressFn_2.display __to_addressFn_3.name __to_addressFn_3
    leaf_found_ta2 (leaf_id_core program __to_addressFn_3.name __to_addressFn_3.display)
private theorem leaf_toAddr3 : ∀ q, Triple program to_addressFn_3 (IdPre q) (IdPost q) :=
  leaf_toAddr_core program to_addressFn_3.name to_addressFn_3.display __to_addressFn_4.name __to_addressFn_4
    leaf_found_ta3 (leaf_id_core program __to_addressFn_4.name __to_addressFn_4.display)
private theorem leaf_toAddr4 : ∀ q, Triple program to_addressFn_4 (IdPre q) (IdPost q) :=
  leaf_toAddr_core program to_addressFn_4.name to_addressFn_4.display __to_addressFn_2.name __to_addressFn_2
    leaf_found_ta4 (leaf_id_core program __to_addressFn_2.name __to_addressFn_2.display)
private theorem leaf_toAddr5 : ∀ q, Triple program to_addressFn_5 (IdPre q) (IdPost q) :=
  leaf_toAddr_core program to_addressFn_5.name to_addressFn_5.display __to_addressFn_5.name __to_addressFn_5
    leaf_found_ta5 (leaf_id_core program __to_addressFn_5.name __to_addressFn_5.display)

theorem spanCtorConstByte_correct (r p : Value) (n : Nat) :
    Triple program spanFn (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core program spanFn.name spanFn.display to_addressFn_2.name to_addressFn_2 leaf_found_to2 leaf_toAddr2 r p n

theorem spanCtorByte_correct (r p : Value) (n : Nat) :
    Triple program spanFn_2 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core program spanFn_2.name spanFn_2.display to_addressFn_3.name to_addressFn_3 leaf_found_to3
    leaf_toAddr3 r p n

theorem spanCtorConstEntry_correct (r p : Value) (n : Nat) :
    Triple program spanFn_3 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core program spanFn_3.name spanFn_3.display to_addressFn_4.name to_addressFn_4 leaf_found_to4
    leaf_toAddr4 r p n

theorem spanCtorEntry_correct (r p : Value) (n : Nat) :
    Triple program spanFn_4 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core program spanFn_4.name spanFn_4.display to_addressFn_5.name to_addressFn_5 leaf_found_to5
    leaf_toAddr5 r p n

theorem spanOverConstByte_correct (r p : Value) (n : Nat) :
    Triple program spanOverFn (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanOver_core program spanOverFn.name spanOverFn.display spanFn.name spanFn leaf_found_span
    spanCtorConstByte_correct r p n

theorem spanOverByte_correct (r p : Value) (n : Nat) :
    Triple program spanOverFn_2 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanOver_core program spanOverFn_2.name spanOverFn_2.display spanFn_2.name spanFn_2 leaf_found_span2
    spanCtorByte_correct r p n

theorem spanOverConstEntry_correct (r p : Value) (n : Nat) :
    Triple program spanOverFn_3 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanOver_core program spanOverFn_3.name spanOverFn_3.display spanFn_3.name spanFn_3 leaf_found_span3
    spanCtorConstEntry_correct r p n

theorem spanOverEntry_correct (r p : Value) (n : Nat) :
    Triple program spanOverFn_4 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanOver_core program spanOverFn_4.name spanOverFn_4.display spanFn_4.name spanFn_4 leaf_found_span4
    spanCtorEntry_correct r p n

theorem rawEntry_correct (q : Value) : Triple program rawFn (IdPre q) (IdPost q) :=
  leaf_id_core program rawFn.name rawFn.display q

theorem rawByte_correct (q : Value) : Triple program rawFn_2 (IdPre q) (IdPost q) :=
  leaf_id_core program rawFn_2.name rawFn_2.display q


/-! ## Fields read through `this` -/

private def LeafShape (m m' : Mem) : Prop :=
  ∀ b, b < m.next → (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).size = (m.blocks b).size

/-- A load changes only permissions. -/
private theorem leaf_load_shape {m m' : Mem} {q : Value} {ty : MemTy} {v : Value} (h : m.load q ty = .ok (m', v)) (b : Nat) :
    (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).size = (m.blocks b).size := by
  unfold Mem.load at h
  obtain ⟨⟨b1, off1, t1⟩, -, h⟩ := bind_ok h
  obtain ⟨a', ha, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  by_cases e : b = b1
  · subst e
    have same := Blk.access_same (ofOption_ok ha)
    simp [← same.1, ← same.2.1]
  · rw [Mem.set_other _ _ e]; exact ⟨rfl, rfl⟩

/-- A function of `this` that returns the field of type `ty` at `+j`: `size()` and `data()` of a
`string_view`, `size()` of a `span<char>`. It returns what the field reads, and only loads. -/
private theorem leaf_field_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1) (j : Nat)
    (ty : MemTy) (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 j ty))), unwind := none }])
    {r v : Value} {m : Mem} (fresh : m.Fresh) (can : m.CanRead r) (rd : m.read (r.shift j) ty = some v)
    (orc : Oracle) (k : Nat) :
    ∃ n m', P.run orc n (f.call m [r] k) = { mem := m', made := k, stack := [], status := .ret (some v) } ∧
      Loads m m' ∧ LeafShape m m' ∧ ∀ b', b' < m.next → Apart r b' → m'.blocks b' = m.blocks b' := by
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  have blt : b < m.next := fresh.lt_of_canRead can
  have acc : f.accepts [.ptr b off t] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let mE := (m.allocLocals f.locals [.ptr b off t]).1
  let fr := entry f m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b off t) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have rdE : mE.read (.ptr b (off + j) t) ty = some v := by rw [read_of_block_eq (enter_low blt)]; exact rd
  obtain ⟨m1, op, hl1, -, -, -, oth⟩ := operand_field (k := j) v0.loc v0.own v0.read
    (canRead_of_block_eq (enter_low blt) can) rdE
  have I1 := I0.load hl1
  have hrun : P.run orc 1 (f.call m [.ptr b off t] k) =
      { mem := m1.release fr, made := k, stack := [], status := .ret (some v) } := by
    rw [enter_call k acc, run_one]
    exact step_ret' (by simp [hb]) op
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr) rfl
  refine ⟨1, _, hrun, Loads.of_all kF.all freshF nextF deadF, fun b' lt => ?_, fun b' lt ap => ?_⟩
  · rw [release_low (fr := fr) I1.above lt, ← enter_low (f := f) (vs := [.ptr b off t]) lt]
    exact leaf_load_shape hl1 b'
  · rw [release_low (fr := fr) I1.above lt, oth b' (ap b off t rfl), enter_low lt]

/-- `size()` returns the size, only loads, keeps every block's shape and changes no block but `this`'s. -/
private def LeafSizeShapePost (n : Nat) (r : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int n ∧ Loads m m' ∧ LeafShape m m' ∧
      ∀ b', b' < m.next → Apart r b' → m'.blocks b' = m.blocks b'
  | _, _ => False

/-- `size()` of a `string_view` or a `span<char>`: the field at `+8`. -/
private theorem leaf_size_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = sizeFn_2.blocks) (r : Value) (n : Nat) :
    Triple P f (fun m vs => m.Fresh ∧ vs = [r] ∧ m.CanRead r ∧ m.read (r.shift 8) u64 = some (.int n))
      (LeafSizeShapePost n r) := by
  intro orc m vs k ⟨fresh, hvs, can, rd⟩
  subst hvs
  obtain ⟨j, m', hrun, ld, sh, ot⟩ := leaf_field_core P f hl hp 8 u64 hb fresh can rd orc k
  exact ⟨j, .ret (some (.int n)), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld, sh, ot⟩⟩

private theorem leaf_size_view {P : Program} {f : Func} {pre : Mem → List Value → Prop} {n : Nat} {q : Value}
    (h : Triple P f pre (LeafSizeShapePost n q)) : Triple P f pre (ViewSizePost n) := fun o m vs k hp => by
  obtain ⟨j, r, he, hq⟩ := h o m vs k hp
  refine ⟨j, r, he, ?_⟩
  match r, hq with
  | .ret (some _), ⟨e, ld, _, _⟩ => exact ⟨e, ld⟩

/-- An integer that reads is a value of its type. -/
private theorem leaf_read_holds {m : Mem} {p : Value} {ty : IntTy} {n : Int} (h : m.read p (.int ty) = some (.int n)) :
    ty.holds n = true := by
  cases p with
  | ptr b off t =>
    simp only [Mem.read] at h
    split at h
    · simp only [Blk.get] at h
      obtain ⟨N, -, hN⟩ := Option.bind_eq_some_iff.1 h
      simp only [TbcCore.IntTy.ofBytes] at hN
      have key : ∀ v : Int, (if ty.holds v then some (Value.int v) else none) = some (.int n) → ty.holds n = true := by
        intro v hv
        by_cases hh : ty.holds v = true
        · rw [ite_eq_left hh] at hv; cases hv; exact hh
        · rw [ite_eq_right hh] at hv; cases hv
      exact key _ hN
    · cases h
  | _ => cases h

private theorem leaf_u64_lt {m : Mem} {p : Value} {n : Nat} (h : m.read p u64 = some (.int n)) : n < 2 ^ 64 := by
  have := leaf_read_holds h
  simp [TbcCore.IntTy.holds] at this
  omega

/-! ## `std::span<T>::operator[]` -/

/-- `IndexPost`, and no block but `this`'s changes. -/
private def LeafIndexPost (s : Nat) (b o : Nat) (tg : Tag) (n i : Nat) (r : Value) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some p), m' => i < n ∧ p = .ptr b (o + s * i) tg ∧ Loads m m' ∧
      ∀ b', b' < m.next → Apart r b' → m'.blocks b' = m.blocks b'
  | .trap, m' => n ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

private theorem leaf_index_weaken {P : Program} {f : Func} {pre : Mem → List Value → Prop} {s b o : Nat} {tg : Tag}
    {n i : Nat} {r : Value} (h : Triple P f pre (LeafIndexPost s b o tg n i r)) :
    Triple P f pre (IndexPost s b o tg n i) := fun orc m vs k hp => by
  obtain ⟨j, out, he, hq⟩ := h orc m vs k hp
  refine ⟨j, out, he, ?_⟩
  match out, hq with
  | .ret (some _), ⟨a, b, c, _⟩ => exact ⟨a, b, c⟩
  | .trap, hq => exact hq

/-- `std::span<T>::operator[]` of a `T` of `s` bytes, whose `size()` is `g`. -/
private def leafIndexFn (nm ds g : String) (s : Nat) : Func :=
  { name := nm, display := ds
    locals := [.val .ptr, .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩), .val .ptr]
    params := 2
    blocks :=
      [ { stmts := [.live 2, .assign (.var 2) (.use (.copy (.var 1))), .live 3, .call (some (.var 3)) g [(.copy (.var 0))], .live 4, .assign (.var 4) (.binop .lt ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 3))), .live 5, .assign (.var 5) (.cast ⟨64, true⟩ (.copy (.var 4)))], term := .branch (.copy (.var 5)) 2 1, unwind := none },
        { stmts := [], term := .trap "libc++: span: libc++ Hardening assertion __idx < size() failed: span<T>::operator[](index): index out of range ", unwind := none },
        { stmts := [.live 6, .assign (.var 6) (.offset (.copy (.«at» 0 0 .ptr)) (.copy (.var 1)) s)], term := .ret (some (.copy (.var 6))), unwind := none } ] }

private theorem leaf_index_core (P : Program) (nm ds g : String) (s : Nat) (h : Func) (found : P.find g = some h)
    (spec : ∀ r n, Triple P h (SpanSizePre r n) (LeafSizeShapePost n r)) :
    ∀ r b o tg n i, Triple P (leafIndexFn nm ds g s) (IndexPre s r b o tg n i) (LeafIndexPost s b o tg n i r) := by
  intro r b o tg n i orc m vs k ⟨fresh, hvs, ilt, can, rp, rn, alb, fitb⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have nlt : n < 2 ^ 64 := leaf_u64_lt rn
  have acc : (leafIndexFn nm ds g s).accepts [.ptr rb ro rt, .int i] = true := by
    simp [Func.accepts, leafIndexFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals (leafIndexFn nm ds g s).locals [.ptr rb ro rt, .int i]).1
  let fr := entry (leafIndexFn nm ds g s) m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int i) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `__idx` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, leafIndexFn]
  have st1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64) rfl h2 rfl
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  let f1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have e1 : m1.next = m.next + 8 := by simp only [m1, Mem.alloc_next, Mem.endBlock_next]; omega
  have I1 : Inv [] (fun _ => False) m m1 f1.locals := I0.live h2 _
  have sl2 : Slot m1 f1 2 mE.next u64 := live_slot h2 rfl
  have v01 : Val m1 f1 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 f1 1 (m.next + 1) u64 (.int i) := v1.live (by decide) (by omega) (by omega)
  obtain ⟨m2, hw2, v22, o2, n2, f2', a2⟩ := sl2.store (v := .int i)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have st2 : P.step orc { mem := m1, made := k, stack := [f1], status := .running } =
      { mem := m2, made := k, stack := [f1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v11.operand) hw2)
  have I2 : Inv [] (fun _ => False) m m2 f1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2' I1.fresh) a2 (Nat.le_of_eq n2.symm)
  -- `live 3`, `size()` into it.
  let f2 := f1.next
  have h3 : f2.locals[3]? = some (m.next + 3) := by simp [f2, f1, fr, leafIndexFn]
  have st3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f2) (m := m2) (ty := u64) rfl h3 rfl
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  let f3 : Frame := { f2 with locals := f2.locals.set 3 m2.next }.next
  have e3 : m3.next = m.next + 9 := by simp only [m3, Mem.alloc_next, Mem.endBlock_next]; omega
  have I3 : Inv [] (fun _ => False) m m3 f3.locals := I2.live h3 _
  have sl3 : Slot m3 f3 3 m2.next u64 := live_slot h3 rfl
  have v03 : Val m3 f3 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    (v01.of_block_eq (o2 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v13 : Val m3 f3 1 (m.next + 1) u64 (.int i) :=
    (v11.of_block_eq (o2 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v23 : Val m3 f3 2 mE.next u64 (.int i) := v22.next.live (by decide) (by omega) (by omega)
  have l3 : ∀ b', b' < m.next → m3.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), o2 b' (by omega), leaf_live_low (by omega) (by omega), enter_low lt]
  have eval3 : m3.operands f3 [.copy (.var 0)] = .ok (m3, [.ptr rb ro rt]) := by
    simp only [Mem.operands, v03.operand, Res.ok_bind, Res.pure_eq]
  have pre3 : SpanSizePre (.ptr rb ro rt) n m3 [.ptr rb ro rt] :=
    ⟨I3.fresh, rfl, canRead_of_block_eq (l3 rb rlt) can, by rw [Value.shift, read_of_block_eq (l3 rb rlt)]; exact rn⟩
  obtain ⟨j4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := k, stack := [f3], status := .running })
    (dest := some (.var 3)) (spec (.ptr rb ro rt) n) rfl rfl
    (by simp [f3, f2, f1, fr, leafIndexFn]) eval3 found pre3
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w4 =>
  obtain ⟨e4, ld4, sh4, ot4⟩ := hp4
  subst w4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have k4o : KeepsOut m3.next m3 m4 [] (fun _ => False) := KeepsOut.of_loads ld4 (Nat.le_refl _)
  have I4 : Inv [] (fun _ => False) m m4 f3.locals := I3.call k4o ld4.gone ld4.fresh ld4.next
  obtain ⟨m5, hw5, v35, o5, n5, f5', a5⟩ := (sl3.of_keepsOut k4o (by omega) id).store (v := .int n)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have stR : P.step orc { mem := m4, made := k4, stack := [f3], status := .ret (some (.int n)) } =
      { mem := m5, made := k4, stack := [f3.next], status := .running } :=
    step_resume_some (g := g) (args := [.copy (.var 0)])
      (by simp [f3, f2, f1, fr, leafIndexFn]) hw5
  have I5 : Inv [] (fun _ => False) m m5 f3.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (f5' I4.fresh) a5 (Nat.le_of_eq n5.symm)
  have e5 : m.next + 9 ≤ m5.next := by have := ld4.next; omega
  have v05 : Val m5 f3.next 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    ((v03.of_keepsOut k4o (by omega) id (by simp)).of_block_eq (o5 _ (by omega))).next
  have v15 : Val m5 f3.next 1 (m.next + 1) u64 (.int i) :=
    ((v13.of_keepsOut k4o (by omega) id (by simp)).of_block_eq (o5 _ (by omega))).next
  have v25 : Val m5 f3.next 2 mE.next u64 (.int i) :=
    ((v23.of_keepsOut k4o (by omega) id (by simp)).of_block_eq (o5 _ (by omega))).next
  -- The span's block, as alive and as large as it was.
  have shb : ((m5.blocks b).alive = true) ∧ o + s * n ≤ (m5.blocks b).size := by
    rw [o5 b (by omega), (sh4 b (by omega)).1, (sh4 b (by omega)).2, l3 b blt]; exact ⟨alb, fitb⟩
  -- `live 4`, `__idx < size()` into it.
  let f5 := f3.next
  have h4 : f5.locals[4]? = some (m.next + 4) := by simp [f5, f3, f2, f1, fr, leafIndexFn]
  have st5 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := f5) (m := m5) (ty := bool) rfl h4 rfl
  let m6 := (m5.endBlock (m.next + 4)).alloc (Blk.fresh .«local» bool.width)
  let f6 : Frame := { f5 with locals := f5.locals.set 4 m5.next }.next
  have e6 : m6.next = m5.next + 1 := by simp only [m6, Mem.alloc_next, Mem.endBlock_next]
  have I6 : Inv [] (fun _ => False) m m6 f6.locals := I5.live h4 _
  have sl4 : Slot m6 f6 4 m5.next bool := live_slot h4 rfl
  have v26 : Val m6 f6 2 mE.next u64 (.int i) := v25.live (by decide) (by omega) (by omega)
  have v36 : Val m6 f6 3 m2.next u64 (.int n) := v35.next.live (by decide) (by omega) (by omega)
  obtain ⟨m7, hw7, v47, o7, n7, f7', a7⟩ := sl4.store (v := .int (if i < n then 1 else 0)) (by split <;> rfl)
  have st6 : P.step orc { mem := m6, made := k4, stack := [f6], status := .running } =
      { mem := m7, made := k4, stack := [f6.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' v26.int v36.int (lt_eval ilt nlt)) hw7)
  have I7 : Inv [] (fun _ => False) m m7 f6.locals :=
    I6.local_ (fun b' lt => o7 b' (by omega)) (f7' I6.fresh) a7 (Nat.le_of_eq n7.symm)
  -- `live 5`, its cast into it, and the branch.
  let f7 := f6.next
  have h5 : f7.locals[5]? = some (m.next + 5) := by simp [f7, f6, f5, f3, f2, f1, fr, leafIndexFn]
  have st7 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := f7) (m := m7) (ty := .int ⟨64, true⟩)
    rfl h5 rfl
  let m8 := (m7.endBlock (m.next + 5)).alloc (Blk.fresh .«local» (MemTy.int ⟨64, true⟩).width)
  let f8 : Frame := { f7 with locals := f7.locals.set 5 m7.next }.next
  have e8 : m8.next = m5.next + 2 := by simp only [m8, Mem.alloc_next, Mem.endBlock_next]; omega
  have I8 : Inv [] (fun _ => False) m m8 f8.locals := I7.live h5 _
  have sl5 : Slot m8 f8 5 m7.next (.int ⟨64, true⟩) := live_slot h5 rfl
  have v48 : Val m8 f8 4 m5.next bool (.int (if i < n then 1 else 0)) := v47.next.live (by decide) (by omega) (by omega)
  obtain ⟨m9, hw9, v59, o9, n9, f9', a9⟩ := sl5.store (v := .int (if i < n then 1 else 0)) (by split <;> rfl)
  have st8 : P.step orc { mem := m8, made := k4, stack := [f8], status := .running } =
      { mem := m9, made := k4, stack := [f8.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq v48.int (by split <;> rfl)) hw9)
  have I9 : Inv [] (fun _ => False) m m9 f8.locals :=
    I8.local_ (fun b' lt => o9 b' (by omega)) (f9' I8.fresh) a9 (Nat.le_of_eq n9.symm)
  have l9 : ∀ b', b' < m.next → m9.blocks b' = m5.blocks b' := fun b' lt => by
    rw [o9 b' (by omega), leaf_live_low (by omega) (by omega), o7 b' (by omega), leaf_live_low (by omega) (by omega)]
  have hrun0 : ∀ j, P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + j)))))))
      ((leafIndexFn nm ds g s).call m [.ptr rb ro rt, .int i] k) =
      P.run orc j { mem := m9, made := k4, stack := [f8.next], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run_one, st1, run_add, run_one, st2, run_add, run_one, st3, run_add, hs4, run_add,
      run_one, stR, run_add, run_two, st5, st6, run_add, run_two, st7, st8]
  by_cases hlt : i < n
  · -- In range: `__data_ + __idx`.
    have v5' : Val m9 f8.next 5 m7.next (.int ⟨64, true⟩) (.int 1) := by
      have := v59.next; rwa [ite_eq_left hlt] at this
    have st9 : P.step orc { mem := m9, made := k4, stack := [f8.next], status := .running } =
        { mem := m9, made := k4, stack := [f8.next.jump 2], status := .running } :=
      step_branch' rfl v5'.int
    let f9 := f8.next.jump 2
    have h6 : f9.locals[6]? = some (m.next + 6) := by simp [f9, f8, f7, f6, f5, f3, f2, f1, fr, leafIndexFn]
    have st10 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := f9) (m := m9) (ty := .ptr) rfl h6 rfl
    let m10 := (m9.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f10 : Frame := { f9 with locals := f9.locals.set 6 m9.next }.next
    have e10 : m10.next = m5.next + 3 := by simp only [m10, Mem.alloc_next, Mem.endBlock_next]; omega
    have I10 : Inv [] (fun _ => False) m m10 f10.locals := I9.live h6 _
    have sl6 : Slot m10 f10 6 m9.next .ptr := live_slot h6 rfl
    have v06 : Val m6 f6 0 (m.next + 0) .ptr (.ptr rb ro rt) := v05.live (by decide) (by omega) (by omega)
    have v08 : Val m8 f8 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      (v06.of_block_eq (o7 _ (by omega))).next.live (by decide) (by omega) (by omega)
    have v010 : Val m10 f10 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      ((v08.of_block_eq (o9 _ (by omega))).next.jump 2).live (by decide) (by omega) (by omega)
    have v16 : Val m6 f6 1 (m.next + 1) u64 (.int i) := v15.live (by decide) (by omega) (by omega)
    have v18 : Val m8 f8 1 (m.next + 1) u64 (.int i) :=
      (v16.of_block_eq (o7 _ (by omega))).next.live (by decide) (by omega) (by omega)
    have v110 : Val m10 f10 1 (m.next + 1) u64 (.int i) :=
      ((v18.of_block_eq (o9 _ (by omega))).next.jump 2).live (by decide) (by omega) (by omega)
    have rd10 : m10.read (.ptr rb (ro + 0) rt) .ptr = some (.ptr b o tg) := by
      rw [I10.keeps.read rb _ rt .ptr rlt id (by simp)]; exact rp
    obtain ⟨m10', op10, hl10, -, nx10, -, ot10⟩ := operand_field (k := 0) v010.loc v010.own v010.read
      (I10.keeps.can rb ro rt rlt id (by simp) can) rd10
    have sle : s * i ≤ s * n := Nat.mul_le_mul_left s (Nat.le_of_lt hlt)
    have b10 : (m10'.blocks b).alive = true ∧ o + i * s ≤ (m10'.blocks b).size := by
      rw [(leaf_load_shape hl10 b).1, (leaf_load_shape hl10 b).2, leaf_live_low (by omega) (by omega), l9 b blt]
      exact ⟨shb.1, by have := shb.2; rw [Nat.mul_comm]; omega⟩
    have off10 : m10'.offset (.ptr b o tg) (i : Int) s = .ok (.ptr b (o + s * i) tg) := by
      rw [offset_scaled i s b10.1 b10.2, Nat.mul_comm]
    obtain ⟨m11, hw11, v611, o11, n11, f11', a11⟩ := (sl6.of_load hl10).store (v := .ptr b (o + s * i) tg) rfl
    have st11 : P.step orc { mem := m10, made := k4, stack := [f10], status := .running } =
        { mem := m11, made := k4, stack := [f10.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset' op10 (v110.of_load hl10).int off10) hw11)
    have I11 : Inv [] (fun _ => False) m m11 f10.locals :=
      (I10.load hl10).local_ (fun b' lt => o11 b' (by omega)) (f11' (I10.load hl10).fresh) a11
        (Nat.le_of_eq n11.symm)
    have st12 : P.step orc { mem := m11, made := k4, stack := [f10.next], status := .running } =
        { mem := m11.release f10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + s * i) tg)) } :=
      step_ret' rfl v611.next.operand
    have hrun : P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + (2 + 2))))))))
        ((leafIndexFn nm ds g s).call m [.ptr rb ro rt, .int i] k) =
        { mem := m11.release f10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + s * i) tg)) } := by
      rw [hrun0, run_add, run_two, run_two, st9, st10, st11, st12]
    refine ⟨_, .ret (some (.ptr b (o + s * i) tg)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I11.release (fr := f10.next) rfl
    refine ⟨hlt, rfl, Loads.of_all kF.all freshF nextF deadF, fun b' lt ap => ?_⟩
    have ne : b' ≠ rb := ap rb ro rt rfl
    rw [release_low (fr := f10.next) I11.above lt, o11 b' (by omega), ot10 b' ne, leaf_live_low (by omega) (by omega),
      l9 b' lt, o5 b' (by omega), ot4 b' (by omega) ap, l3 b' lt]
  · -- Out of range: the hardened check traps.
    have v5' : Val m9 f8.next 5 m7.next (.int ⟨64, true⟩) (.int 0) := by
      have := v59.next; rwa [ite_eq_right hlt] at this
    have st9 : P.step orc { mem := m9, made := k4, stack := [f8.next], status := .running } =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .running } :=
      step_branch' rfl v5'.int
    have st10 : P.step orc { mem := m9, made := k4, stack := [f8.next.jump 1], status := .running } =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .trap } :=
      step_trap' rfl
    have hrun : P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + 2)))))))
        ((leafIndexFn nm ds g s).call m [.ptr rb ro rt, .int i] k) =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .trap } := by
      rw [hrun0, run_two, st9, st10]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I9.keeps.all⟩



/-! ## The spans' `size()`, `data()` and `operator[]` -/

private theorem leaf_sizeShape2 : ∀ r n, Triple program sizeFn_2 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core program sizeFn_2 rfl rfl rfl
private theorem leaf_sizeShape3 : ∀ r n, Triple program sizeFn_3 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core program sizeFn_3 rfl rfl rfl
private theorem leaf_sizeShape4 : ∀ r n, Triple program sizeFn_4 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core program sizeFn_4 rfl rfl rfl
private theorem leaf_sizeShape5 : ∀ r n, Triple program sizeFn_5 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core program sizeFn_5 rfl rfl rfl

theorem spanSizeByte_correct (r : Value) (n : Nat) :
    Triple program sizeFn_2 (SpanSizePre r n) (ViewSizePost n) :=
  leaf_size_view (leaf_sizeShape2 r n)

theorem spanSizeConstByte_correct (r : Value) (n : Nat) :
    Triple program sizeFn_3 (SpanSizePre r n) (ViewSizePost n) :=
  leaf_size_view (leaf_sizeShape3 r n)

theorem spanSizeEntry_correct (r : Value) (n : Nat) :
    Triple program sizeFn_4 (SpanSizePre r n) (ViewSizePost n) :=
  leaf_size_view (leaf_sizeShape4 r n)

theorem spanSizeConstEntry_correct (r : Value) (n : Nat) :
    Triple program sizeFn_5 (SpanSizePre r n) (ViewSizePost n) :=
  leaf_size_view (leaf_sizeShape5 r n)

theorem spanDataConstByte_correct (r p : Value) (n : Nat) :
    Triple program dataFn_3 (ViewPre r p n) (ViewDataPost p) := by
  intro orc m vs k ⟨fresh, hvs, can, rd, _⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, -, -⟩ := leaf_field_core program dataFn_3 rfl rfl 0 .ptr rfl fresh can rd orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld⟩⟩

private theorem leaf_found_size2 : program.find sizeFn_2.name = some sizeFn_2 := by decide +kernel
private theorem leaf_found_size3 : program.find sizeFn_3.name = some sizeFn_3 := by decide +kernel
private theorem leaf_found_size4 : program.find sizeFn_4.name = some sizeFn_4 := by decide +kernel
private theorem leaf_found_size5 : program.find sizeFn_5.name = some sizeFn_5 := by decide +kernel

theorem indexConstByte_correct (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program operator__Fn (IndexPre 1 r b o tg n i) (IndexPost 1 b o tg n i) :=
  leaf_index_weaken <| leaf_index_core program operator__Fn.name operator__Fn.display sizeFn_3.name 1 sizeFn_3 leaf_found_size3
    leaf_sizeShape3 r b o tg n i

theorem indexByte_correct (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program operator__Fn_5 (IndexPre 1 r b o tg n i) (IndexPost 1 b o tg n i) :=
  leaf_index_weaken <| leaf_index_core program operator__Fn_5.name operator__Fn_5.display sizeFn_2.name 1 sizeFn_2 leaf_found_size2
    leaf_sizeShape2 r b o tg n i

theorem indexEntry_correct (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program operator__Fn_2 (IndexPre 8 r b o tg n i) (IndexPost 8 b o tg n i) :=
  leaf_index_weaken <| leaf_index_core program operator__Fn_2.name operator__Fn_2.display sizeFn_4.name 8 sizeFn_4 leaf_found_size4
    leaf_sizeShape4 r b o tg n i

theorem indexConstEntry_correct (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program operator__Fn_3 (IndexPre 8 r b o tg n i) (IndexPost 8 b o tg n i) :=
  leaf_index_weaken <| leaf_index_core program operator__Fn_3.name operator__Fn_3.display sizeFn_5.name 8 sizeFn_5 leaf_found_size5
    leaf_sizeShape5 r b o tg n i


/-! ## `size()`, `capacity()`, `empty()` -/

/-- A `Map` in a memory whose blocks below `m.next` and globals are those of `m`. -/
theorem leafMapAt_of_blocks {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) (fresh : m.Fresh)
    (low : ∀ b, b < m.next → m'.blocks b = m.blocks b) (gl : m'.globals = m.globals) : MapAt m' pb off g st := by
  have e : ∀ b, (m.blocks b).alive = true → m'.blocks b = m.blocks b := fun b al =>
    low b (Nat.lt_of_not_le fun le => by rw [fresh b le] at al; cases al)
  have rd : ∀ b, (m.blocks b).alive = true → ∀ o t ty, m'.read (.ptr b o t) ty = m.read (.ptr b o t) ty :=
    fun b al o t ty => read_of_block_eq (e b al) o t ty
  have ctrl : ∀ b, (m.blocks b).alive = true → ∀ o s, CtrlAt m b o s → CtrlAt m' b o s := fun b al o s c i hi => by
    rw [rd b al]; exact c i hi
  have ents : ∀ b, (m.blocks b).alive = true → ∀ o s, EntriesAt m b o s → EntriesAt m' b o s :=
    fun b al o s c i hi k v hk => by rw [rd b al, rd b al]; exact c i hi k v hk
  obtain ⟨gn, gown, gsize, gcells⟩ := h.global
  have pa := h.own.1
  refine ⟨Mem.Own.of_block_eq (e pb pa) h.own, by rw [e pb pa]; exact h.fits, h.apart,
    ⟨by rw [gl]; exact gn, Mem.Own.of_block_eq (e g gown.1) gown, by rw [e g gown.1]; exact gsize,
      fun c hc => by rw [rd g gown.1]; exact gcells c hc⟩,
    by rw [rd pb pa]; exact h.memory, h.memoryPtr, by rw [rd pb pa]; exact h.mask, by rw [rd pb pa]; exact h.size,
    by rw [rd pb pa]; exact h.growth, h.inv, h.probe, h.unique, h.bits, h.keys, h.count, ?_⟩
  rcases h.storage with ⟨h1, h2, h3, h4, h5, h6⟩ | ⟨h1, h2, h3, hb, n1, n2, h4, h5, sa⟩
  · exact Or.inl ⟨h1, h2, by rw [rd pb pa]; exact h3, by rw [rd pb pa]; exact h4, ctrl g gown.1 0 _ h5, h6⟩
  · have ha := sa.own.1
    exact Or.inr ⟨h1, h2, h3, hb, n1, n2, by rw [rd pb pa]; exact h4, by rw [rd pb pa]; exact h5,
      ⟨Mem.Own.of_block_eq (e hb ha) sa.own, by rw [e hb ha]; exact sa.heap, by rw [e hb ha]; exact sa.size,
        ctrl hb ha 0 _ sa.ctrl, ents hb ha _ _ sa.entries⟩⟩

/-- A field of `this`, a block reached only through its root: loaded without changing the memory. -/
private theorem leaf_field_own {m : Mem} {fr : Frame} {r rb pb off k : Nat} {ty : MemTy} {v : Value}
    (hr : Val m fr r rb .ptr (.ptr pb off 0)) (own : m.Own pb) (le : off + k ≤ (m.blocks pb).size)
    (hv : m.read (.ptr pb (off + k) 0) ty = some v) : m.operand fr (.copy (.«at» r k ty)) = .ok (m, v) :=
  operand_at hr.loc hr.own hr.read (offset_in k own.1 le) (load_own own hv)

/-- `allocLocals` keeps the globals. -/
private theorem leaf_allocLocals_globals : ∀ (m : Mem) (ts : List LocalTy) (vs : List Value),
    (m.allocLocals ts vs).1.globals = m.globals
  | _, [], _ => rfl
  | m, t :: ts, vs => (leaf_allocLocals_globals (m.alloc (t.block vs.head?)) ts vs.tail).trans rfl

/-- A `Map` method that returns the `uint64_t` field at `+j`: `size()`, `capacity()`. -/
private theorem leaf_mapField_core (f : Func) (j : Nat) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 j (.int ⟨64, false⟩)))), unwind := none }])
    (pb off g : Nat) (st : MapState) (x : Nat) (hj : j + 8 ≤ 48)
    (hx : ∀ m, MapAt m pb off g st → m.read (.ptr pb (off + j) 0) u64 = some (.int x)) :
    Triple program f (MapPre pb off g st []) (FieldPost (fun _ => .int x) pb off g st) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := h.own.1; rw [fresh pb le] at this; cases this
  have acc : f.accepts [.ptr pb off 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let mE := (m.allocLocals f.locals [.ptr pb off 0]).1
  let fr := entry f m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have eP : mE.blocks pb = m.blocks pb := enter_low plt
  have op : mE.operand fr (.copy (.«at» 0 j u64)) = .ok (mE, .int x) :=
    leaf_field_own v0 (Mem.Own.of_block_eq eP h.own) (by rw [eP]; have := h.fits; omega)
      (by rw [read_of_block_eq eP]; exact hx m h)
  have hrun : program.run orc 1 (f.call m [.ptr pb off 0] k) =
      { mem := mE.release fr, made := k, stack := [], status := .ret (some (.int x)) } := by
    rw [enter_call k acc, run_one]
    exact step_ret' (by simp [hb]) op
  refine ⟨1, .ret (some (.int x)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have low : ∀ b, b < m.next → (mE.release fr).blocks b = m.blocks b := fun b lt => by
    rw [release_low (fr := fr) enter_above lt, enter_low lt]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I0.release (fr := fr) rfl
  exact ⟨rfl, Loads.of_all (KeepsAll.of_blocks low) freshF nextF deadF,
    leafMapAt_of_blocks h fresh low (leaf_allocLocals_globals _ _ _)⟩

theorem size_correct (pb off g : Nat) (st : MapState) :
    Triple program sizeFn (MapPre pb off g st []) (FieldPost (fun s => .int s.size) pb off g st) :=
  leaf_mapField_core sizeFn 32 rfl rfl rfl pb off g st st.size (by decide) fun _ h => h.size

theorem capacity_correct (pb off g : Nat) (st : MapState) :
    Triple program capacityFn (MapPre pb off g st []) (FieldPost (fun s => .int s.map.mask) pb off g st) :=
  leaf_mapField_core capacityFn 24 rfl rfl rfl pb off g st st.map.mask (by decide) fun _ h => h.mask


theorem empty_correct (pb off g : Nat) (st : MapState) :
    Triple program emptyFn (MapPre pb off g st []) (FieldPost (fun s => .int (if s.size = 0 then 1 else 0)) pb off g st) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := h.own.1; rw [fresh pb le] at this; cases this
  have slt : st.size < 2 ^ 64 := leaf_u64_lt h.size
  have acc : emptyFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, emptyFn, MemTy.admits]
  let mE := (m.allocLocals emptyFn.locals [.ptr pb off 0]).1
  let fr := entry emptyFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  obtain ⟨m1, run1, v11, I1, e1, l1, n1, g1⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b := m.next + 1) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I0
    (by simp [fr, emptyFn]) (by simp [fr, emptyFn]) rfl rfl (rvalue_cast_eq (int_const 0) rfl) rfl
  let f1 := (fput fr 1 mE.next).next
  have v01 : Val m1 f1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.leafOver (by decide) (e1 _ (by nx) (by nx))
  have eP : ∀ M : Mem, M.blocks pb = m.blocks pb → M.read (.ptr pb (off + 32) 0) u64 = some (.int st.size) ∧
      M.Own pb ∧ off + 32 ≤ (M.blocks pb).size := fun M e =>
    ⟨by rw [read_of_block_eq e]; exact h.size, Mem.Own.of_block_eq e h.own, by rw [e]; have := h.fits; omega⟩
  obtain ⟨m2, run2, v22, I2, e2, l2, n2, g2⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := f1) (x := 2)
    (b := m.next + 2) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.«at» 0 32 u64)) (.copy (.var 1)))
    (v := .int (if st.size = 0 then 1 else 0)) I1
    (by simp [f1, fr, emptyFn]) (by simp [f1, fr, emptyFn]) rfl rfl
    (by
      have ep : ((m1.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)).blocks pb = m.blocks pb := by
        rw [leaf_live_low (by nx) (by nx), l1 pb plt, enter_low plt]
      obtain ⟨rd, ow, le⟩ := eP _ ep
      exact rvalue_binop' (int_of_operand (leaf_field_own (v01.live (by decide) (by nx) (by nx)) ow le rd))
        (v11.live (by decide) (by nx) (by nx)).int (eq_eval (b := 0) slt (by decide)))
    (by split <;> rfl)
  let f2 := (fput f1 2 m1.next).next
  have step3 : program.step orc { mem := m2, made := k, stack := [f2], status := .running } =
      { mem := m2.release f2, made := k, stack := [], status := .ret (some (.int (if st.size = 0 then 1 else 0))) } :=
    step_ret' (by simp [f2, f1, fr, emptyFn]) v22.operand
  have hR : program.run orc (2 + (2 + 1)) (emptyFn.call m [.ptr pb off 0] k) =
      { mem := m2.release f2, made := k, stack := [], status := .ret (some (.int (if st.size = 0 then 1 else 0))) } := by
    rw [enter_call k acc, run_add, run1, run_add, run2, run_one, step3]
  refine ⟨_, .ret (some (.int (if st.size = 0 then 1 else 0))), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  have low : ∀ b, b < m.next → (m2.release f2).blocks b = m.blocks b := fun b lt => by
    rw [release_low (fr := f2) I2.above lt, l2 b lt, l1 b lt, enter_low lt]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := f2) rfl
  have gl : (m2.release f2).globals = m.globals := by
    rw [show (m2.release f2).globals = m2.globals from rfl, g2, g1]
    exact leaf_allocLocals_globals _ _ _
  exact ⟨rfl, Loads.of_all (KeepsAll.of_blocks low) freshF nextF deadF, leafMapAt_of_blocks h fresh low gl⟩


/-! ## `construct_at` and `destroy_at` of an entry -/

theorem construct_correct (p kp vp : Value) (k v : Int) :
    Triple program construct_atFn (ConstructPre p kp vp k v) (ConstructPost p k v) := by
  intro orc m vs kk ⟨fresh, hvs, hw, fits, hq, hq', cq, cq', disj, disj'⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := hw.canRead.ptr
  obtain ⟨qb, qoff, qt, rfl⟩ := cq.ptr
  obtain ⟨rb, roff, rt, rfl⟩ := cq'.ptr
  have hlt : b < m.next := fresh.lt_of_canRead hw.canRead
  have qlt : qb < m.next := fresh.lt_of_canRead cq
  have rlt : rb < m.next := fresh.lt_of_canRead cq'
  have ne : b ≠ qb := disj _ _ _ _ _ _ rfl rfl
  have ne' : b ≠ rb := disj' _ _ _ _ _ _ rfl rfl
  have fit8 : off + 8 ≤ (m.blocks b).size := fits b off t rfl
  have acc : construct_atFn.accepts [.ptr b off t, .ptr qb qoff qt, .ptr rb roff rt] = true := rfl
  let mE := (m.allocLocals construct_atFn.locals [.ptr b off t, .ptr qb qoff qt, .ptr rb roff rt]).1
  let fr := entry construct_atFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr qb qoff qt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) .ptr (.ptr rb roff rt) := enter_param rfl rfl
  have I0 : Inv [(.ptr b off t, 8)] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `entry->key = key`: the load through `key`'s tag, the store through `entry`'s.
  have hqE : mE.read (.ptr qb qoff qt) i32 = some (.int k) := by rw [read_of_block_eq (enter_low qlt)]; exact hq
  obtain ⟨qal, -⟩ := Mem.read_bounds hqE
  obtain ⟨m1, l1, r1, n1, c1, f1⟩ := load_of_read hqE (canRead_of_block_eq (enter_low qlt) cq)
  have keep1 : ∀ b', b' ≠ qb → m1.blocks b' = mE.blocks b' := fun b' e => f1 _ _ _ rfl b' e
  have qoffE : mE.offset (.ptr qb qoff qt) ((0 : Nat) : Int) 1 = .ok (.ptr qb qoff qt) := by
    simpa using offset_in (m := mE) (t := qt) 0 qal (by have := (Mem.read_bounds hqE).2; simp only [MemTy.width] at this; omega)
  have hw1 : m1.CanWrite (.ptr b off t) := canWrite_of_block_eq ((keep1 b ne).trans (enter_low hlt)) hw
  have fits1 : off + 8 ≤ (m1.blocks b).size := by rw [keep1 b ne, enter_low hlt]; exact fit8
  have v01 : Val m1 fr 0 (m.next + 0) .ptr (.ptr b off t) := v0.of_block_eq (keep1 _ (by omega))
  have poff1 : m1.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := m1) (t := t) 0 hw1.alive (by omega)
  obtain ⟨m2, hs2, hw2, hr2, sz2, n2, o2⟩ := store_canWrite hw1 (ty := i32) (v := .int k) (by simp [MemTy.width]; omega)
    (by have := leaf_read_holds hq; simpa [MemTy.admits] using this)
  have step1 : program.step orc { mem := mE, made := kk, stack := [fr], status := .running } =
      { mem := m2, made := kk, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (operand_at v1.loc v1.own v1.read qoffE l1)
      (write_at v01.loc v01.own v01.read poff1 hs2))
  have I1 := I0.load l1
  have I2 : Inv [(.ptr b off t, 8)] (fun _ => False) m m2 fr.locals :=
    I1.store hs2 (List.mem_singleton_self _) (fun _ _ _ _ _ _ h1 h2 => by
      cases h1; cases h2; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  -- `entry->value = value`.
  have e2 : ∀ b', b' ≠ b → b' ≠ qb → m2.blocks b' = mE.blocks b' := fun b' n1 n2 => by rw [o2 b' n1, keep1 b' n2]
  have hrE : m2.read (.ptr rb roff rt) i32 = some (.int v) := by
    rw [read_store_disjoint hs2 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; exact absurd rfl ne'), r1,
      read_of_block_eq (enter_low rlt)]
    exact hq'
  obtain ⟨ral, -⟩ := Mem.read_bounds hrE
  have cr2 : m2.CanRead (.ptr rb roff rt) := by
    by_cases e : rb = qb
    · subst e
      exact canRead_of_block_eq (o2 _ (Ne.symm ne')) (c1 _ (canRead_of_block_eq (enter_low rlt) cq'))
    · exact canRead_of_block_eq ((e2 rb (Ne.symm ne') e).trans (enter_low rlt)) cq'
  obtain ⟨m3, l3, r3, n3, c3, f3⟩ := load_of_read hrE cr2
  have keep3 : ∀ b', b' ≠ rb → m3.blocks b' = m2.blocks b' := fun b' e => f3 _ _ _ rfl b' e
  have roffE : m2.offset (.ptr rb roff rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb roff rt) := by
    simpa using offset_in (m := m2) (t := rt) 0 ral (by have := (Mem.read_bounds hrE).2; simp only [MemTy.width] at this; omega)
  have v12 : Val m2 fr 2 (m.next + 2) .ptr (.ptr rb roff rt) := v2.of_block_eq (e2 _ (by omega) (by omega))
  have hw3 : m3.CanWrite (.ptr b (off + 4) t) := canWrite_of_block_eq (keep3 b ne') (hw2.move (off + 4))
  have v03 : Val m3 fr 0 (m.next + 0) .ptr (.ptr b off t) :=
    (v01.of_block_eq (o2 _ (by omega))).of_block_eq (keep3 _ (by omega))
  have poff3 : m3.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 hw3.alive (by rw [keep3 b ne', sz2]; omega)
  obtain ⟨m4, hs4, hw4, hr4, -, n4, o4⟩ := store_canWrite hw3 (ty := i32) (v := .int v)
    (by rw [keep3 b ne', sz2]; simp [MemTy.width]; omega)
    (by have := leaf_read_holds hq'; simpa [MemTy.admits] using this)
  have step2 : program.step orc { mem := m2, made := kk, stack := [fr.next], status := .running } =
      { mem := m4, made := kk, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (operand_at v12.next.loc v12.own v12.read roffE l3)
      (write_at v03.next.loc v03.own v03.read poff3 hs4))
  have I3 := I2.load l3
  have I4 : Inv [(.ptr b off t, 8)] (fun _ => False) m m4 fr.locals :=
    I3.store hs4 (List.mem_singleton_self _) (fun _ _ _ _ _ _ h1 h2 => by
      cases h1; cases h2; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have v04 : Val m4 fr 0 (m.next + 0) .ptr (.ptr b off t) := v03.of_block_eq (o4 _ (by omega))
  have step3 : program.step orc { mem := m4, made := kk, stack := [fr.next.next], status := .running } =
      { mem := m4.release fr.next.next, made := kk, stack := [], status := .ret (some (.ptr b off t)) } :=
    step_ret' rfl v04.next.next.operand
  have hrun : program.run orc 3 (construct_atFn.call m [.ptr b off t, .ptr qb qoff qt, .ptr rb roff rt] kk) =
      { mem := m4.release fr.next.next, made := kk, stack := [], status := .ret (some (.ptr b off t)) } := by
    rw [enter_call kk acc, run_three, step1, step2, step3]
  refine ⟨3, .ret (some (.ptr b off t)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fr.next.next) rfl
  have bF : (m4.release fr.next.next).blocks b = m4.blocks b := release_low (fr := fr.next.next) I4.above hlt
  refine ⟨rfl, ?_, ?_, kF.single, canWrite_of_block_eq bF (hw4.move off), freshF, nextF, deadF⟩
  · rw [read_of_block_eq bF, read_store_disjoint hs4 (fun _ _ _ _ _ h1 h2 => by
      cases h1; cases h2; simp [MemTy.width]), read_of_block_eq (keep3 b ne')]
    exact hr2
  · rw [Value.shift, read_of_block_eq bF]; exact hr4


/-- `std::__destroy_at` of an entry: its two `int`s end. -/
private theorem leaf_destroyRaw (p : Value) : Triple program __destroy_atFn (DestroyPre p) (DestroyPost p) := by
  intro orc m vs k ⟨fresh, hvs, hw, fits, ⟨kv, hr⟩, ⟨vv, hr4⟩⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := hw.canRead.ptr
  have hlt : b < m.next := fresh.lt_of_canRead hw.canRead
  have fit8 : off + 8 ≤ (m.blocks b).size := fits b off t rfl
  let mE := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let fr : Frame := { func := __destroy_atFn, locals := [m.next] }
  have hcall : __destroy_atFn.call m [.ptr b off t] k = { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => Mem.alloc_other _ _ (by omega)
  have ownE : mE.Own m.next := own_param m .ptr _
  have thisE : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := read_param m .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have hwE : mE.CanWrite (.ptr b off t) := canWrite_of_block_eq (low b hlt) hw
  have hrE : mE.read (.ptr b off t) i32 = some (.int kv) := by rw [read_of_block_eq (low b hlt)]; exact hr
  have hr4E : mE.read (.ptr b (off + 4) t) i32 = some (.int vv) := by rw [read_of_block_eq (low b hlt)]; exact hr4
  have hoff : mE.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := mE) (t := t) 0 hwE.alive (by rw [low b hlt]; omega)
  obtain ⟨m1, hk1, hw1, hr1, keep1, sz1, n1, o1⟩ := kill_canWrite hwE hrE
  have step1 : program.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_kill (place_at at0 ownE thisE hoff) hk1)
  have own1 : m1.Own m.next := Mem.Own.of_block_eq (o1 _ (by omega)) ownE
  have this1 : m1.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq (o1 _ (by omega))]; exact thisE
  have hr41 : m1.read (.ptr b (off + 4) t) i32 = some (.int vv) := by
    rw [keep1 (off + 4) t i32 (Or.inr (by simp [MemTy.width]))]; exact hr4E
  have hoff4 : m1.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 hw1.alive (by rw [sz1, low b hlt]; omega)
  obtain ⟨m2, hk2, hw2, hr2, keep2, sz2, n2, o2⟩ := kill_canWrite (hw1.move (off + 4)) hr41
  have step2 : program.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m2, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_kill (place_at at0.next own1 this1 hoff4) hk2)
  have step3 : program.step orc { mem := m2, made := k, stack := [fr.next.next], status := .running } =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : program.run orc 3 (__destroy_atFn.call m [.ptr b off t] k) =
      { mem := m2.release fr.next.next, made := k, stack := [], status := .ret none } := by
    rw [hcall, run_three, step1, step2, step3]
  refine ⟨3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have loc : fr.next.next.locals = [m.next] := rfl
  have rel : ∀ b', b' ≠ m.next → (m2.release fr.next.next).blocks b' = m2.blocks b' :=
    fun b' ne => Mem.release_other _ _ (by rw [loc]; simpa using ne)
  have inside : ∀ j, j + 4 ≤ 8 → ∀ pb poff pt qb qoff qt, Value.ptr b off t = .ptr pb poff pt →
      Value.ptr b (off + j) t = .ptr qb qoff qt → pb = qb ∧ poff ≤ qoff ∧ qoff + i32.width ≤ poff + 8 :=
    fun j hj _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by simp [MemTy.width]; omega⟩
  have keeps : Keeps m.next m (m2.release fr.next.next) (.ptr b off t) 8 :=
    (((Keeps.of_blocks low).trans (Keeps.of_kill hk1 (by simpa using inside 0 (by decide)) ⟨_, _, _, rfl⟩)).trans
      (Keeps.of_kill hk2 (inside 4 (by decide)) ⟨_, _, _, rfl⟩)).trans
      (Keeps.of_blocks fun b' lt => rel b' (by omega))
  have nE : mE.next = m.next + 1 := rfl
  refine ⟨by rw [read_of_block_eq (rel b (by omega)), keep2 off t i32 (Or.inl (by simp [MemTy.width]))]; exact hr1,
    by rw [Value.shift, read_of_block_eq (rel b (by omega))]; exact hr2, keeps,
    canWrite_of_block_eq (rel b (by omega)) (hw2.move off), (((fresh.alloc _).kill hk1).kill hk2).release _,
    by rw [Mem.release_next, n2, n1]; exact Nat.le_succ _, ?_⟩
  refine Confined.release (Confined.of_fresh (((fresh.alloc _).kill hk1).kill hk2) fun b' le lt => ?_)
  rw [n2, n1] at lt
  rw [loc]
  simp only [List.mem_singleton]
  omega

private theorem leaf_found_destroyRaw : program.find __destroy_atFn.name = some __destroy_atFn := by decide +kernel

theorem destroy_correct (p : Value) : Triple program destroy_atFn (DestroyPre p) (DestroyPost p) := by
  intro orc m vs k hpre
  obtain ⟨fresh, hvs, hw, fits, hk, hv⟩ := hpre
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := hw.canRead.ptr
  have hlt : b < m.next := fresh.lt_of_canRead hw.canRead
  let mE := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let fr : Frame := { func := destroy_atFn, locals := [m.next] }
  have hcall : destroy_atFn.call m [.ptr b off t] k = { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => Mem.alloc_other _ _ (by omega)
  have ownE : mE.Own m.next := own_param m .ptr _
  have thisE : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := read_param m .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have freshE : mE.Fresh := fresh.alloc _
  have eval : mE.operands fr [.copy (.var 0)] = .ok (mE, [.ptr b off t]) := by
    simp only [Mem.operands, operand_var at0 ownE thisE, Res.ok_bind, Res.pure_eq]
  have pre : DestroyPre (.ptr b off t) mE [.ptr b off t] := by
    obtain ⟨kv, hr⟩ := hk
    obtain ⟨vv, hr4⟩ := hv
    exact ⟨freshE, rfl, canWrite_of_block_eq (low b hlt) hw, fun _ _ _ e => by cases e; rw [low b hlt]; exact fits _ _ _ rfl,
      ⟨kv, by rw [read_of_block_eq (low b hlt)]; exact hr⟩,
      ⟨vv, by rw [Value.shift, read_of_block_eq (low b hlt)]; exact hr4⟩⟩
  obtain ⟨n, r, m', hpost, hafter⟩ :=
    call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
      (leaf_destroyRaw (.ptr b off t)) rfl rfl rfl eval leaf_found_destroyRaw pre
  cases r with
  | trap => exact hpost.elim
  | unwind e => exact hpost.elim
  | ret rv =>
    cases rv with
    | some _ => exact hpost.elim
    | none =>
    obtain ⟨hr', hr4', wr⟩ := hpost
    generalize hs : program.run orc n { mem := mE, made := k, stack := [fr], status := .running } = s at hafter
    obtain ⟨sm, sk, sstack, sstatus⟩ := s
    obtain ⟨rfl, rfl, rfl⟩ := hafter
    have step2 : program.step orc { mem := sm, made := sk, stack := [fr], status := .ret none } =
        { mem := sm, made := sk, stack := [fr.next], status := .running } := step_resume rfl
    have step3 : program.step orc { mem := sm, made := sk, stack := [fr.next], status := .running } =
        { mem := sm.release fr.next, made := sk, stack := [], status := .ret none } := step_ret_none rfl rfl rfl
    have hrun : program.run orc (n + 2) (destroy_atFn.call m [.ptr b off t] k) =
        { mem := sm.release fr.next, made := sk, stack := [], status := .ret none } := by
      rw [hcall, run_add, hs, run_two, step2, step3]
    refine ⟨n + 2, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    have loc : fr.next.locals = [m.next] := rfl
    have rel : ∀ b', b' ≠ m.next → (sm.release fr.next).blocks b' = sm.blocks b' :=
      fun b' ne => Mem.release_other _ _ (by rw [loc]; simpa using ne)
    have nextE : mE.next = m.next + 1 := rfl
    refine ⟨by rw [read_of_block_eq (rel b (by omega))]; exact hr',
      by rw [Value.shift, read_of_block_eq (rel b (by omega))]; exact hr4', ?_,
      canWrite_of_block_eq (rel b (by omega)) wr.write, wr.fresh.release _,
      by rw [Mem.release_next]; exact Nat.le_trans (Nat.le_succ _) wr.next, ?_⟩
    · exact ((Keeps.of_blocks low).trans (wr.keeps.mono (by omega))).trans
        (Keeps.of_blocks fun b' lt => rel b' (by omega))
    · intro b' le
      by_cases e : b' = m.next
      · exact Mem.release_local _ _ (by rw [loc, e]; simp)
      · rw [rel b' e]; exact wr.dead b' (by omega)


/-! ## `emptyControl()` -/

/-- What `IdPost` gives `leaf_live_call`. -/
private theorem leaf_id_keeps {w : Value} {M : Mem} {vs : List Value} {rs : List (Value × Nat)}
    {own : Nat → Prop} (adm : MemTy.ptr.admits w = true) :
    ∀ r m', IdPost w M vs r m' → ∃ v, r = .ret (some v) ∧ MemTy.ptr.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨e, un⟩ => exact ⟨v, rfl, e ▸ adm, KeepsOut.of_eq un.low, un.gone, un.fresh, un.next⟩

/-- What `Array<int8_t, 8>::data()` of a live block's start needs. -/
private def LeafArrPre (g : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr g 0 0] ∧ (m.blocks g).alive = true

private theorem leaf_found_data4 : program.find dataFn_4.name = some dataFn_4 := by decide +kernel

/-- `Array<int8_t, 8>::data()`: `std::data(values_)`, the array's first element. -/
private theorem leaf_arrData (g : Nat) : Triple program dataFn (LeafArrPre g) (RetPost (.ptr g 0 0)) := by
  intro orc m vs k ⟨fresh, hvs, al⟩
  subst hvs
  have glt : g < m.next := Nat.lt_of_not_le fun le => by rw [fresh g le] at al; cases al
  have acc : dataFn.accepts [.ptr g 0 0] = true := rfl
  let mE := (m.allocLocals dataFn.locals [.ptr g 0 0]).1
  let fr := entry dataFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr g 0 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `values_ + 0` into it.
  obtain ⟨m1, run1, v11, I1, e1, l1, n1, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := fr) (x := 1)
    (b := m.next + 1) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 0) 1) (v := .ptr g 0 0) I0
    (by simp [fr, dataFn]) (by simp [fr, dataFn]) rfl rfl
    (by
      have v0' := v0.live (y := 1) (b0 := m.next + 1) (w := MemTy.ptr.width) (by decide) (by nx) (by nx)
      refine rvalue_offset v0'.loc v0'.own v0'.read ?_
      have al' : (((mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)).blocks g).alive = true := by
        rw [leaf_live_low (by nx) (by nx), enter_low glt]; exact al
      simpa using offset_in (t := 0) (off := 0) 0 al' (Nat.zero_le _))
    rfl
  let f1 := (fput fr 1 mE.next).next
  -- `live 2`, `std::data(values_)` into it.
  have eval2 : ((m1.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)).operands (fput f1 2 m1.next)
      [.copy (.var 1)] = .ok (_, [.ptr g 0 0]) :=
    leaf_operands_cons (v11.live (by decide) (by nx) (by nx)).operand leaf_operands_nil
  obtain ⟨n2, k2, w, m2, m2', run2, post2, v22, I2, e2, -⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := f1) (x := 2) (b := m.next + 2) (ty := .ptr) I1
    (by simp [f1, fr, dataFn]) (by simp [f1, fr, dataFn]) rfl (by simp [f1, fr, dataFn]; rfl) rfl eval2
    (leaf_id_core program dataFn_4.name dataFn_4.display (.ptr g 0 0)) leaf_found_data4
    ⟨(I1.fresh.endBlock _).alloc _, rfl, rfl⟩ id (leaf_id_keeps rfl)
  obtain ⟨rfl, un2⟩ := post2
  let f2 := (fput f1 2 m1.next).next
  have step3 : program.step orc { mem := m2', made := k2, stack := [f2], status := .running } =
      { mem := m2'.release f2, made := k2, stack := [], status := .ret (some (.ptr g 0 0)) } :=
    step_ret' (by simp [f2, f1, fr, dataFn]) v22.operand
  have hR : program.run orc (2 + (n2 + 1)) (dataFn.call m [.ptr g 0 0] k) =
      { mem := m2'.release f2, made := k2, stack := [], status := .ret (some (.ptr g 0 0)) } := by
    rw [enter_call k acc, run_add, run1, run_add, run2, run_one, step3]
  refine ⟨_, .ret (some (.ptr g 0 0)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  refine ⟨rfl, Untouched.release (fun b lt => ?_) I2.fresh (by have := I2.next; omega) I2.conf I2.above⟩
  rw [e2 b (by nx), un2.low b (by simp; nx), leaf_live_low (by nx) (by nx), l1 b lt, enter_low lt]

private theorem leaf_found_data : program.find dataFn.name = some dataFn := by decide +kernel
private theorem leaf_found_raw2 : program.find rawFn_2.name = some rawFn_2 := by decide +kernel

theorem emptyControl_correct (g : Nat) :
    Triple program emptyControlFn (EmptyControlPre g) (RetPost (.ptr g 0 0)) := by
  intro orc m vs k ⟨fresh, hvs, gl⟩
  subst hvs
  obtain ⟨gn, gown, -, -⟩ := gl
  have glt : g < m.next := Nat.lt_of_not_le fun le => by have := gown.1; rw [fresh g le] at this; cases this
  have acc : emptyControlFn.accepts [] = true := rfl
  let mE := (m.allocLocals emptyControlFn.locals []).1
  let fr := entry emptyControlFn m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 0`, `empty_group.data()` into it.
  let M0 := (mE.endBlock (m.next + 0)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have gM0 : M0.globals = m.globals := leaf_allocLocals_globals _ _ _
  have eval1 : M0.operands (fput fr 0 mE.next) [.global empty_groupGlobal.name] = .ok (M0, [.ptr g 0 0]) := by
    refine leaf_operands_cons ?_ leaf_operands_nil
    simp only [Mem.operand, gM0, gn, Res.ofOption]
    rfl
  obtain ⟨n1, k1, w1, m1, m1', run1, post1, v01, I1, e1, x1⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := fr) (x := 0) (b := m.next + 0) (ty := .ptr) I0
    (by simp [fr, emptyControlFn]) (by simp [fr, emptyControlFn]) rfl
    (by simp [fr, emptyControlFn, dataFn, empty_groupGlobal]) rfl eval1
    (leaf_arrData g) leaf_found_data
    ⟨(I0.fresh.endBlock _).alloc _, rfl, by rw [leaf_live_low (by nx) (by nx), enter_low glt]; exact gown.1⟩ id
    (leaf_ret_keeps rfl)
  obtain ⟨rfl, un1⟩ := post1
  let f1 := (fput fr 0 mE.next).next
  -- `live 1`, `tbc::raw(...)` into it.
  have eval2 : ((m1'.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)).operands (fput f1 1 m1'.next)
      [.copy (.var 0)] = .ok (_, [.ptr g 0 0]) :=
    leaf_operands_cons (v01.live (by decide) (by omega) (by have := un1.next; simp at this; omega)).operand
      leaf_operands_nil
  obtain ⟨n2, k2, w2, m2, m2', run2, post2, v12, I2, e2, x2⟩ := leaf_live_call (P := program) (o := orc) (k := k1)
    (fr := f1) (x := 1) (b := m.next + 1) (ty := .ptr) I1
    (by simp [f1, fr, emptyControlFn]) (by simp [f1, fr, emptyControlFn]) rfl (by simp [f1, fr, emptyControlFn]; rfl)
    rfl eval2 (rawByte_correct (.ptr g 0 0)) leaf_found_raw2 ⟨(I1.fresh.endBlock _).alloc _, rfl, rfl⟩ id
    (leaf_id_keeps rfl)
  obtain ⟨rfl, un2⟩ := post2
  let f2 := (fput f1 1 m1'.next).next
  have step3 : program.step orc { mem := m2', made := k2, stack := [f2], status := .running } =
      { mem := m2'.release f2, made := k2, stack := [], status := .ret (some (.ptr g 0 0)) } :=
    step_ret' (by simp [f2, f1, fr, emptyControlFn]) v12.operand
  have hR : program.run orc (n1 + (n2 + 1)) (emptyControlFn.call m [] k) =
      { mem := m2'.release f2, made := k2, stack := [], status := .ret (some (.ptr g 0 0)) } := by
    rw [enter_call k acc, run_add, run1, run_add, run2, run_one, step3]
  refine ⟨_, .ret (some (.ptr g 0 0)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  have n1' := un1.next
  have n2' := un2.next
  simp only [Mem.alloc_next, Mem.endBlock_next] at n1' n2'
  rw [← x1] at n1'
  rw [← x2] at n2'
  refine ⟨rfl, Untouched.release (fun b lt => ?_) I2.fresh (by have := I2.next; omega) I2.conf I2.above⟩
  rw [e2 b (by omega), un2.low b (by simp; omega), leaf_live_low (by omega) (by omega), e1 b (by omega),
    un1.low b (by simp; omega), leaf_live_low (by omega) (by omega), enter_low lt]


/-! ## The views of the storage -/

/-- `entriesView()`, `entriesMut()`: `spanOver(entries_, mask_)`, through `g`. -/
private def leafEntViewFn (nm ds g : String) : Func :=
  { name := nm, display := ds, locals := [.val .ptr, .val .ptr], params := 2
    blocks :=
      [ { stmts := [.call none g [(.copy (.var 0)), (.copy (.«at» 1 16 .ptr)), (.copy (.«at» 1 24 (.int ⟨64, false⟩)))]], term := .ret none, unwind := none } ] }

/-- The pointer field of a view's precondition, live in a memory that keeps the blocks below `m.next`. -/
private theorem leaf_view_ptr {m M : Mem} {p : Value} {n : Nat} (fresh : m.Fresh)
    (low : ∀ b, b < m.next → M.blocks b = m.blocks b)
    (hp : p = .null ∧ n = 0 ∨ ∃ b o, p = .ptr b o 0 ∧ (m.blocks b).alive = true) :
    MemTy.ptr.admits p = true ∧ (p = .null ∧ n = 0 ∨ ∃ b o tg, p = .ptr b o tg ∧ (M.blocks b).alive = true) := by
  rcases hp with ⟨rfl, h0⟩ | ⟨b, o, rfl, al⟩
  · exact ⟨rfl, Or.inl ⟨rfl, h0⟩⟩
  · have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at al; cases al
    exact ⟨rfl, Or.inr ⟨b, o, 0, rfl, by rw [low b blt]; exact al⟩⟩

/-- The end of a view: the call of `spanOver`, which writes the result's 16 bytes, and the return. -/
private theorem leaf_view_tail {P : Program} {orc : Oracle} {k : Nat} {m mX : Mem} {fr : Frame} {g : String}
    {h : Func} {rb ro : Nat} {rt : Tag} {p : Value} {n : Nat} {args : List Operand}
    (I : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m mX fr.locals) (rlt : rb < m.next)
    (hs : fr.stmt? = some (.call none g args)) (ht : fr.next.term? = some (.ret none))
    (eval : mX.operands fr args = .ok (mX, [.ptr rb ro rt, p, .int n]))
    (spec : Triple P h (SpanCtorPre (.ptr rb ro rt) p n) (SpanCtorPost (.ptr rb ro rt) p n))
    (found : P.find g = some h) (pre : SpanCtorPre (.ptr rb ro rt) p n mX [.ptr rb ro rt, p, .int n]) :
    ∃ j M kk, P.run orc j { mem := mX, made := k, stack := [fr], status := .running } =
        { mem := M, made := kk, stack := [], status := .ret none } ∧
      M.read (.ptr rb ro rt) .ptr = some p ∧ M.read ((Value.ptr rb ro rt).shift 8) u64 = some (.int n) ∧
      Writes m M (.ptr rb ro rt) 16 := by
  obtain ⟨j1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := { mem := mX, made := k, stack := [fr], status := .running })
    (dest := none) spec rfl rfl hs eval found pre
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨rp1, rn1, W⟩ := hp1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m1 fr.locals :=
    I.call (KeepsOut.of_keeps W.keeps ⟨16, List.mem_singleton_self _, Nat.le_refl _⟩) W.dead W.fresh W.next
  have stR : P.step orc { mem := m1, made := k1, stack := [fr], status := .ret none } =
      { mem := m1, made := k1, stack := [fr.next], status := .running } := step_resume hs
  have stE : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := step_ret_none' ht
  refine ⟨j1 + 2, m1.release fr.next, k1, by rw [run_add, hs1, run_two, stR, stE], ?_⟩
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  have bF : (m1.release fr.next).blocks rb = m1.blocks rb := release_low (fr := fr.next) I1.above rlt
  exact ⟨by rw [read_of_block_eq bF]; exact rp1, by rw [Value.shift, read_of_block_eq bF]; exact rn1,
    ⟨kF.single, canWrite_of_block_eq bF W.write, freshF, nextF, deadF⟩⟩

private theorem leaf_entView_core (nm ds g : String) (h : Func) (found : program.find g = some h)
    (spec : ∀ r p n, Triple program h (SpanCtorPre r p n) (SpanCtorPost r p n)) (r : Value) (pb off : Nat) (p : Value)
    (M : Nat) : Triple program (leafEntViewFn nm ds g) (FieldViewPre 16 id r pb off p M) (FieldViewPost id r p M) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, own, fitP, rp, rM, cM, hp, _⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := own.1; rw [fresh pb le] at this; cases this
  have acc : (leafEntViewFn nm ds g).accepts [.ptr rb ro rt, .ptr pb off 0] = true := rfl
  let mE := (m.allocLocals (leafEntViewFn nm ds g).locals [.ptr rb ro rt, .ptr pb off 0]).1
  let fr := entry (leafEntViewFn nm ds g) m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have eP : mE.blocks pb = m.blocks pb := enter_low plt
  have ownE : mE.Own pb := Mem.Own.of_block_eq eP own
  have op16 : mE.operand fr (.copy (.«at» 1 16 .ptr)) = .ok (mE, p) :=
    leaf_field_own v1 ownE (by rw [eP]; omega) (by rw [read_of_block_eq eP]; exact rp)
  have op24 : mE.operand fr (.copy (.«at» 1 24 u64)) = .ok (mE, .int M) :=
    leaf_field_own v1 ownE (by rw [eP]; omega) (by rw [read_of_block_eq eP]; exact rM)
  obtain ⟨ap, hp'⟩ := leaf_view_ptr (M := mE) fresh (fun b lt => enter_low lt) hp
  have pre : SpanCtorPre (.ptr rb ro rt) p M mE [.ptr rb ro rt, p, .int M] :=
    ⟨I0.fresh, rfl, canWrite_of_block_eq (enter_low rlt) w,
      fun b o t e => by cases e; rw [enter_low rlt]; exact fits _ _ _ rfl, cM, hp'⟩
  obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k) I0 rlt (by simp [fr, leafEntViewFn])
    (by simp [fr, leafEntViewFn])
    (leaf_operands_cons v0.operand (leaf_operands_cons op16 (leaf_operands_cons op24 leaf_operands_nil)))
    (spec _ p M) found pre
  have hrun : program.run orc j ((leafEntViewFn nm ds g).call m [.ptr rb ro rt, .ptr pb off 0] k) =
      { mem := M', made := kk, stack := [], status := .ret none } := by
    rw [enter_call k acc]; exact hr
  exact ⟨j, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rd1, rd2, W⟩⟩

private theorem leaf_found_spanOver3 : program.find spanOverFn_3.name = some spanOverFn_3 := by decide +kernel
private theorem leaf_found_spanOver4 : program.find spanOverFn_4.name = some spanOverFn_4 := by decide +kernel

theorem entriesView_correct (r : Value) (pb off : Nat) (p : Value) (M : Nat) :
    Triple program entriesViewFn (FieldViewPre 16 id r pb off p M) (FieldViewPost id r p M) :=
  leaf_entView_core entriesViewFn.name entriesViewFn.display spanOverFn_3.name spanOverFn_3 leaf_found_spanOver3
    spanOverConstEntry_correct r pb off p M

theorem entriesMut_correct (r : Value) (pb off : Nat) (p : Value) (M : Nat) :
    Triple program entriesMutFn (FieldViewPre 16 id r pb off p M) (FieldViewPost id r p M) :=
  leaf_entView_core entriesMutFn.name entriesMutFn.display spanOverFn_4.name spanOverFn_4 leaf_found_spanOver4
    spanOverEntry_correct r pb off p M


/-- `controlView()`, `controlMut()`: `spanOver(control_, controlBytes(mask_))`, through `g`. -/
private def leafCtrlViewFn (nm ds g : String) : Func :=
  { name := nm, display := ds, locals := [.val .ptr, .val .ptr, .val .ptr, .val (.int ⟨64, false⟩)], params := 2
    blocks :=
      [ { stmts := [.live 2, .assign (.var 2) (.use (.copy (.«at» 1 8 .ptr))), .live 3, .call (some (.var 3)) controlBytesFn.name [(.copy (.«at» 1 24 (.int ⟨64, false⟩)))], .call none g [(.copy (.var 0)), (.copy (.var 2)), (.copy (.var 3))]], term := .ret none, unwind := none } ] }

private theorem leaf_found_controlBytes : program.find controlBytesFn.name = some controlBytesFn := by decide +kernel

private theorem leaf_ctrlView_core (nm ds g : String) (h : Func) (found : program.find g = some h)
    (spec : ∀ r p n, Triple program h (SpanCtorPre r p n) (SpanCtorPost r p n)) (r : Value) (pb off : Nat) (p : Value)
    (M : Nat) :
    Triple program (leafCtrlViewFn nm ds g) (FieldViewPre 8 (· + 8) r pb off p M) (FieldViewPost (· + 8) r p M) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, own, fitP, rp, rM, cM, hp, _⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have plt : pb < m.next := Nat.lt_of_not_le fun le => by have := own.1; rw [fresh pb le] at this; cases this
  have Mlt : M + 8 < 2 ^ 64 := cM
  have acc : (leafCtrlViewFn nm ds g).accepts [.ptr rb ro rt, .ptr pb off 0] = true := rfl
  let mE := (m.allocLocals (leafCtrlViewFn nm ds g).locals [.ptr rb ro rt, .ptr pb off 0]).1
  let fr := entry (leafCtrlViewFn nm ds g) m
  have nextE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have fld : ∀ X : Mem, X.blocks pb = m.blocks pb → X.Own pb ∧ off + 8 ≤ (X.blocks pb).size ∧
      off + 24 ≤ (X.blocks pb).size ∧ X.read (.ptr pb (off + 8) 0) .ptr = some p ∧
      X.read (.ptr pb (off + 24) 0) u64 = some (.int M) := fun X e =>
    ⟨Mem.Own.of_block_eq e own, by rw [e]; omega, by rw [e]; omega, by rw [read_of_block_eq e]; exact rp,
      by rw [read_of_block_eq e]; exact rM⟩
  obtain ⟨ap, -⟩ := leaf_view_ptr (M := m) fresh (fun _ _ => rfl) hp
  -- `live 2`, `control_` into it.
  obtain ⟨m2, run2, v22, I2, e2, l2, n2, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := fr) (x := 2)
    (b := m.next + 2) (ty := .ptr) (rv := .use (.copy (.«at» 1 8 .ptr))) (v := p) I0
    (by simp [fr, leafCtrlViewFn]) (by simp [fr, leafCtrlViewFn]) rfl rfl
    (by
      obtain ⟨o', l8, -, r8, -⟩ := fld ((mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width))
        (by rw [leaf_live_low (by nx) (by nx), enter_low plt])
      exact rvalue_use (leaf_field_own (v1.live (y := 2) (b0 := m.next + 2) (w := MemTy.ptr.width) (by decide) (by nx)
        (by nx)) o' l8 r8)) ap
  let f2 := (fput fr 2 mE.next).next
  have v12 : Val m2 f2 1 (m.next + 1) .ptr (.ptr pb off 0) := v1.leafOver (by decide) (e2 _ (by nx) (by nx))
  have v02 : Val m2 f2 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.leafOver (by decide) (e2 _ (by nx) (by nx))
  -- `live 3`, `controlBytes(mask_)` into it.
  have eP3 : ((m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)).blocks pb = m.blocks pb := by
    rw [leaf_live_low (by nx) (by nx), l2 pb plt, enter_low plt]
  obtain ⟨o3, -, l24, -, r24⟩ := fld _ eP3
  have eval3 : ((m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)).operands (fput f2 3 m2.next)
      [.copy (.«at» 1 24 u64)] = .ok (_, [.int M]) :=
    leaf_operands_cons (leaf_field_own (v12.live (y := 3) (b0 := m.next + 3) (w := u64.width) (by decide) (by nx)
      (by nx)) o3 l24 r24) leaf_operands_nil
  obtain ⟨n3, k3, w3, m3, m3', run3, post3, v33, I3, e3, x3⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := f2) (x := 3) (b := m.next + 3) (ty := u64) I2
    (by simp [f2, fr, leafCtrlViewFn]) (by simp [f2, fr, leafCtrlViewFn]) rfl (by simp [f2, fr, leafCtrlViewFn]) rfl
    eval3 (controlBytes_correct M (by omega)) leaf_found_controlBytes ⟨(I2.fresh.endBlock _).alloc _, rfl⟩ id
    (leaf_ret_keeps (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega))
  obtain ⟨rfl, un3⟩ := post3
  have e8 : (((M : Int) + 8) % 2 ^ 64) = ((M + 8 : Nat) : Int) := by omega
  rw [e8] at v33
  let f3 := (fput f2 3 m2.next).next
  have u3 := un3.next
  simp only [Mem.alloc_next, Mem.endBlock_next] at u3
  rw [← x3] at u3
  have low3 : ∀ b, b < m.next → m3'.blocks b = m.blocks b := fun b lt => by
    rw [e3 b (by nx), un3.low b (by simp; nx), leaf_live_low (by nx) (by nx), l2 b lt, enter_low lt]
  have v03 : Val m3' f3 0 (m.next + 0) .ptr (.ptr rb ro rt) := by
    refine ((v02.live (y := 3) (b0 := m.next + 3) (w := u64.width) (by decide) (by nx) (by nx)).of_block_eq ?_).next
    rw [e3 _ (by nx), un3.low _ (by simp; nx)]
  have v23 : Val m3' f3 2 mE.next .ptr p := by
    have := v22.live (y := 3) (b0 := m.next + 3) (w := u64.width) (by decide) (by nx) (by nx)
    refine (this.of_block_eq ?_).next
    rw [e3 _ (by nx), un3.low _ (by simp; nx)]
  obtain ⟨-, hp'⟩ := leaf_view_ptr (M := m3') fresh low3 hp
  have pre : SpanCtorPre (.ptr rb ro rt) p (M + 8) m3' [.ptr rb ro rt, p, .int (M + 8 : Nat)] :=
    ⟨I3.fresh, rfl, canWrite_of_block_eq (low3 rb rlt) w,
      fun b o t e => by cases e; rw [low3 rb rlt]; exact fits _ _ _ rfl, Mlt, hp'⟩
  obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k3) I3 rlt
    (by simp [f3, f2, fr, leafCtrlViewFn]) (by simp [f3, f2, fr, leafCtrlViewFn])
    (leaf_operands_cons v03.operand (leaf_operands_cons v23.operand (leaf_operands_cons v33.operand leaf_operands_nil)))
    (spec _ p (M + 8)) found pre
  have hrun : program.run orc (2 + (n3 + j)) ((leafCtrlViewFn nm ds g).call m [.ptr rb ro rt, .ptr pb off 0] k) =
      { mem := M', made := kk, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run2, run_add, run3]; exact hr
  exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rd1, rd2, W⟩⟩

private theorem leaf_found_spanOver1 : program.find spanOverFn.name = some spanOverFn := by decide +kernel
private theorem leaf_found_spanOver2 : program.find spanOverFn_2.name = some spanOverFn_2 := by decide +kernel

theorem controlView_correct (r : Value) (pb off : Nat) (p : Value) (M : Nat) :
    Triple program controlViewFn (FieldViewPre 8 (· + 8) r pb off p M) (FieldViewPost (· + 8) r p M) :=
  leaf_ctrlView_core controlViewFn.name controlViewFn.display spanOverFn.name spanOverFn leaf_found_spanOver1
    spanOverConstByte_correct r pb off p M

theorem controlMut_correct (r : Value) (pb off : Nat) (p : Value) (M : Nat) :
    Triple program controlMutFn (FieldViewPre 8 (· + 8) r pb off p M) (FieldViewPost (· + 8) r p M) :=
  leaf_ctrlView_core controlMutFn.name controlMutFn.display spanOverFn_2.name spanOverFn_2 leaf_found_spanOver2
    spanOverByte_correct r pb off p M


/-! ## `setControl` -/

/-- `(i - 7) & mask` of `std::size_t`s, `mask + 1` a power of two at least 8: the mirror's place less 7. -/
private theorem leaf_mirror_and {M i k : Nat} (hk : M + 1 = 2 ^ k) (h7 : 7 ≤ M) (hM : M < 2 ^ 60) (hi : i < M) :
    BitOp.eval .and ⟨64, false⟩ (((i : Int) - 7) % 2 ^ 64) (M : Int) = ((mirror M i - 7 : Nat) : Int) := by
  have kle : k ≤ 60 := by
    rcases Nat.lt_or_ge 60 k with h | h
    · have : 2 ^ 61 ≤ 2 ^ k := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    · exact h
  obtain ⟨q, hq⟩ : 2 ^ k ∣ 2 ^ 64 := Nat.pow_dvd_pow 2 (by omega)
  have Pp : 8 ≤ 2 ^ k := by omega
  have qp : 1 ≤ q := by
    rcases Nat.eq_zero_or_pos q with h | h
    · rw [h, Nat.mul_zero] at hq; exact absurd hq (by decide)
    · exact h
  have e1 : IntTy.bitsOf ⟨64, false⟩ (((i : Int) - 7) % 2 ^ 64) = (i + 2 ^ 64 - 7) % 2 ^ 64 := by
    simp only [IntTy.bitsOf]
    omega
  have e2 : IntTy.bitsOf ⟨64, false⟩ (M : Int) = 2 ^ k - 1 := by
    simp only [IntTy.bitsOf]
    omega
  have e3 : (i + 2 ^ 64 - 7) % 2 ^ 64 % 2 ^ k = mirror M i - 7 := by
    rw [Nat.mod_mod_of_dvd _ ⟨q, hq⟩, hq]
    unfold mirror
    split
    · have : i + 2 ^ k * q - 7 = (i + 2 ^ k - 7) + 2 ^ k * (q - 1) := by
        have : 2 ^ k * q = 2 ^ k + 2 ^ k * (q - 1) := by
          rw [show 2 ^ k + 2 ^ k * (q - 1) = 2 ^ k * (1 + (q - 1)) by rw [Nat.mul_add, Nat.mul_one]]
          congr 1; omega
        omega
      rw [this, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt (by omega)]
      omega
    · have : i + 2 ^ k * q - 7 = (i - 7) + 2 ^ k * q := by
        have : 2 ^ k ≤ 2 ^ k * q := Nat.le_mul_of_pos_right _ qp
        omega
      rw [this, Nat.add_mul_mod_self_left, Nat.mod_eq_of_lt (by omega)]
  simp only [BitOp.eval, e1, e2]
  have e4 : Nat.land ((i + 2 ^ 64 - 7) % 2 ^ 64) (2 ^ k - 1) = (i + 2 ^ 64 - 7) % 2 ^ 64 % 2 ^ k :=
    Nat.and_two_pow_sub_one_eq_mod _ _
  rw [e4, e3]
  simp only [IntTy.wrap, Bool.false_eq_true, ite_false]
  have : mirror M i < 2 ^ 64 := by unfold mirror; split <;> omega
  omega


/-- A local below a call that only loads. -/
private theorem _root_.TbcHeap.Val.leafLoads {m m' : Mem} {fr : Frame} {x c : Nat} {ty : MemTy} {v : Value}
    (h : Val m fr x c ty v) (ld : Loads m m') (lt : c < m.next) : Val m' fr x c ty v :=
  ⟨⟨h.loc, ld.own c lt h.own, (ld.root c _ lt h.own.root).2.1.trans h.size⟩, by rw [ld.read c 0 0 ty lt]; exact h.read⟩

/-- Another local across `leaf_live_call` of a callee that only loads. -/
private theorem _root_.TbcHeap.Val.leafCall {m M m' m'' : Mem} {fr : Frame} {y c x b0 w : Nat} {ty : MemTy}
    {v : Value} (h : Val m fr y c ty v) (ne : y ≠ x) (hM : M = (m.endBlock b0).alloc (Blk.fresh .«local» w))
    (c0 : c ≠ b0) (cn : c < m.next) (ld : Loads M m') (e : ∀ b', b' ≠ m.next → m''.blocks b' = m'.blocks b') :
    Val m'' (fput fr x m.next).next y c ty v := by
  subst hM
  have h1 := (h.live (y := x) (b0 := b0) (w := w) ne c0 (by omega)).leafLoads ld (by simp; omega)
  exact (h1.of_block_eq (e c (by omega))).next

/-- A slot across `leaf_live_assign`. -/
private theorem _root_.TbcHeap.Slot.leafOver {m m' : Mem} {fr : Frame} {y c x n : Nat} {ty : MemTy}
    (h : Slot m fr y c ty) (ne : y ≠ x) (e : m'.blocks c = m.blocks c) : Slot m' (fput fr x n).next y c ty :=
  ⟨⟨by show (fr.locals.set x n)[y]? = some c; rw [List.getElem?_set_ne (Ne.symm ne)]; exact h.loc.1, h.loc.2⟩,
    Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩

/-- A slot across `leaf_live_call` of a callee that only loads. -/
private theorem _root_.TbcHeap.Slot.leafCall {m M m' m'' : Mem} {fr : Frame} {y c x b0 w : Nat} {ty : MemTy}
    (h : Slot m fr y c ty) (ne : y ≠ x) (hM : M = (m.endBlock b0).alloc (Blk.fresh .«local» w))
    (c0 : c ≠ b0) (cn : c < m.next) (ld : Loads M m') (e : ∀ b', b' ≠ m.next → m''.blocks b' = m'.blocks b') :
    Slot m'' (fput fr x m.next).next y c ty := by
  subst hM
  have h1 := h.live (y := x) (b0 := b0) (w := w) ne c0 (by omega)
  have lt : c < ((m.endBlock b0).alloc (Blk.fresh .«local» w)).next := by simp; omega
  have h2 : Slot m' _ y c ty := ⟨h1.loc, ld.own c lt h1.own, (ld.root c _ lt h1.own.root).2.1.trans h1.size⟩
  exact (h2.of_block_eq (e c (by omega))).next

/-- What `LeafSizeShapePost` gives `leaf_live_call`. -/
private theorem leaf_shape_keeps {n : Nat} {q : Value} {M : Mem} {vs : List Value} {rs : List (Value × Nat)}
    {own : Nat → Prop} (hn : n < 2 ^ 64) :
    ∀ r m', LeafSizeShapePost n q M vs r m' → ∃ v, r = .ret (some v) ∧ u64.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨e, ld, _, _⟩ =>
    exact ⟨v, rfl, by subst e; simp [MemTy.admits, TbcCore.IntTy.holds]; omega, KeepsOut.of_loads ld (Nat.le_refl _),
      ld.gone, ld.fresh, ld.next⟩

/-- What `LeafIndexPost` of an index in range gives `leaf_live_call`. -/
private theorem leaf_index_keeps {s b o : Nat} {tg : Tag} {n i : Nat} {q : Value} {M : Mem} {vs : List Value}
    {rs : List (Value × Nat)} {own : Nat → Prop} (hi : i < n) :
    ∀ r m', LeafIndexPost s b o tg n i q M vs r m' → ∃ v, r = .ret (some v) ∧ MemTy.ptr.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨_, e, ld, _⟩ =>
    exact ⟨v, rfl, by subst e; rfl, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩
  | .trap, ⟨h, _⟩ => exact absurd hi (by omega)

private theorem leaf_indexByteS : ∀ r b o tg n i,
    Triple program operator__Fn_5 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r) :=
  leaf_index_core program operator__Fn_5.name operator__Fn_5.display sizeFn_2.name 1 sizeFn_2 leaf_found_size2
    leaf_sizeShape2

private theorem leaf_found_index5 : program.find operator__Fn_5.name = some operator__Fn_5 := by decide +kernel

set_option maxHeartbeats 8000000 in
theorem setControl_correct (cb co M i : Nat) (c : Int) :
    Triple program setControlFn (SetCtrlPre cb co M i c) (SetCtrlPost cb co M i c) := by
  intro orc m vs k ⟨fresh, hvs, ⟨kk, hk⟩, h7, hM, hi, hc1, hc2, hw, hfit⟩
  subst hvs
  have cblt : cb < m.next := fresh.lt_of_canRead hw.canRead
  have acc : setControlFn.accepts [.ptr cb co 0, .int (M + 8), .int i, .int c] = true := by
    simp [Func.accepts, setControlFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr cb co 0, M + 8)]
  let mE := (m.allocLocals setControlFn.locals [.ptr cb co 0, .int (M + 8), .int i, .int c]).1
  let fr := entry setControlFn m
  have nextE : mE.next = m.next + 20 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr cb co 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int (M + 8)) := enter_param rfl rfl
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int i) := enter_param rfl rfl (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have v3 : Val mE fr 3 (m.next + 3) (.int ⟨8, true⟩) (.int c) := enter_param rfl rfl
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 4`: the span's copy, 16 bytes.
  have h4 : fr.locals[4]? = some (m.next + 4) := by simp [fr, setControlFn]
  let L := mE.next
  let M1 := (mE.endBlock (m.next + 4)).alloc (Blk.fresh .«local» 16)
  let F1 := fput fr 4 mE.next
  have step1 : program.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := M1, made := k, stack := [F1], status := .running } :=
    step_stmt (st := .live 4) (by simp [fr, setControlFn]) (by simp) (exec_live (t := .obj 16) h4 (by simp [fr, setControlFn]))
  have n1 : M1.next = m.next + 21 := by simp [M1, nextE]
  have I1 : Inv rs (fun _ => False) m M1 F1.locals := I0.live h4 _
  have ownL : M1.Own L := Mem.own_alloc_fresh _ _ _
  have rootL1 : M1.Root L 16 := by have := ownL.root; rwa [show (M1.blocks L).size = 16 from size_fresh _ _ _] at this
  have lowM1 : ∀ b, b < m.next → M1.blocks b = m.blocks b := fun b lt => by
    rw [leaf_live_low (by omega) (by omega), enter_low lt]
  -- `live 5`, `&span` into it.
  obtain ⟨m2, run2, v55, I2, e2, l2, n2, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := F1) (x := 5)
    (b := m.next + 5) (ty := .ptr) (rv := .use (.addr 4)) (v := .ptr L 0 0) I1
    (by simp [F1, fr, setControlFn]) (by simp [F1, fr, setControlFn]) rfl rfl
    (by simp [Mem.rvalue, Mem.operand, Res.ofOption, F1, fr, setControlFn, L]) rfl
  let F2 := (fput F1 5 M1.next).next
  have eL2 : m2.blocks L = M1.blocks L := e2 _ (by simp [L]; omega) (by simp [L]; omega)
  have v02 : Val m2 F2 0 (m.next + 0) .ptr (.ptr cb co 0) :=
    (v0.live (y := 4) (b0 := m.next + 4) (w := 16) (by decide) (by omega) (by omega)).leafOver (by decide)
      (e2 _ (by omega) (by omega))
  have v12 : Val m2 F2 1 (m.next + 1) u64 (.int (M + 8)) :=
    (v1.live (y := 4) (b0 := m.next + 4) (w := 16) (by decide) (by omega) (by omega)).leafOver (by decide)
      (e2 _ (by omega) (by omega))
  have v22 : Val m2 F2 2 (m.next + 2) u64 (.int i) :=
    (v2.live (y := 4) (b0 := m.next + 4) (w := 16) (by decide) (by omega) (by omega)).leafOver (by decide)
      (e2 _ (by omega) (by omega))
  have v32 : Val m2 F2 3 (m.next + 3) (.int ⟨8, true⟩) (.int c) :=
    (v3.live (y := 4) (b0 := m.next + 4) (w := 16) (by decide) (by omega) (by omega)).leafOver (by decide)
      (e2 _ (by omega) (by omega))
  -- `span.data = data`, `span.size = size`, through `&span`.
  have rootL2 : m2.Root L 16 := by unfold Mem.Root; rw [eL2]; exact rootL1
  obtain ⟨m3, hw3, hs3, rd3, rt3, nx3, o3⟩ := field_store (k := 0) (ty := .ptr) (v := .ptr cb co 0) v55 rootL2
    (by simp [MemTy.width]) rfl
  have step3 : program.step orc { mem := m2, made := k, stack := [F2], status := .running } =
      { mem := m3, made := k, stack := [F2.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v02.operand) hw3)
  have I3 : Inv rs (fun _ => False) m m3 F2.locals :=
    I2.local_ (fun b lt => o3 b (by simp [L]; omega)) (I2.fresh.store hs3) (alive_store hs3) (by omega)
  have v55' : Val m3 F2 5 M1.next .ptr (.ptr L 0 0) := v55.of_block_eq (o3 _ (by simp [L]; omega))
  obtain ⟨m4, hw4, hs4, rd4, rt4, nx4, o4⟩ := field_store (k := 8) (ty := u64) (v := .int (M + 8)) v55' rt3
    (by simp [MemTy.width]) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step4 : program.step orc { mem := m3, made := k, stack := [F2.next], status := .running } =
      { mem := m4, made := k, stack := [F2.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use (v12.of_block_eq (o3 _ (by simp [L]; omega))).next.operand)
      hw4)
  have I4 : Inv rs (fun _ => False) m m4 F2.locals :=
    I3.local_ (fun b lt => o4 b (by simp [L]; omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  have rdL0 : m4.read (.ptr L 0 0) .ptr = some (.ptr cb co 0) := by
    rw [read_store_disjoint hs4 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd3
  have rdL8 : m4.read (.ptr L 8 0) u64 = some (.int (M + 8)) := rd4
  have e4 : ∀ b, b ≠ L → m4.blocks b = m2.blocks b := fun b ne => by rw [o4 b ne, o3 b ne]
  have n4 : m4.next = m.next + 22 := by rw [nx4, nx3, n2, n1]
  have lowL4 : ∀ b, b < m.next → m4.blocks b = m.blocks b := fun b lt => by
    rw [e4 b (by simp [L]; omega), l2 b lt, lowM1 b lt]
  -- `live 6`, assigned below.
  let F4 := F2.next.next
  have h6 : F4.locals[6]? = some (m.next + 6) := by simp [F4, F2, F1, fr, setControlFn]
  let M5 := (m4.endBlock (m.next + 6)).alloc (Blk.fresh .«local» u64.width)
  let F5 : Frame := fput F4 6 m4.next
  have step5 : program.step orc { mem := m4, made := k, stack := [F4], status := .running } =
      { mem := M5, made := k, stack := [F5], status := .running } :=
    step_live (P := program) (o := orc) (k := k) (more := []) (fr := F4) (m := m4) (ty := u64) rfl h6 rfl
  have I5 : Inv rs (fun _ => False) m M5 F5.locals := I4.live h6 _
  have sl6 : Slot M5 F5 6 m4.next u64 := live_slot h6 rfl
  have n5 : M5.next = m.next + 23 := by simp [M5, n4]
  have eM5 : ∀ b, b ≠ m.next + 6 → b ≠ m4.next → M5.blocks b = m4.blocks b := fun b h1 h2 => leaf_live_low h1 h2
  -- `live 7`, `span.size()` into it.
  let M7 := (M5.endBlock (m.next + 7)).alloc (Blk.fresh .«local» u64.width)
  have eL7 : M7.blocks L = m4.blocks L := by
    rw [leaf_live_low (by simp [L]; omega) (by simp [L]; omega), eM5 _ (by simp [L]; omega) (by simp [L]; omega)]
  have v57 : Val M7 (fput F5 7 M5.next) 5 M1.next .ptr (.ptr L 0 0) :=
    ((v55'.of_block_eq (o4 _ (by simp [L]; omega))).next.next.live (y := 6) (b0 := m.next + 6) (w := u64.width)
      (by decide) (by omega) (by omega)).live (by decide) (by omega) (by nx)
  have rootL7 : M7.Root L 16 := by unfold Mem.Root; rw [eL7]; exact rt4
  obtain ⟨n7, k7, w7, m7, m7', run7, post7, v77, I7, e7, x7⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := F5) (x := 7) (b := m.next + 7) (ty := u64) I5
    (by simp [F5, F4, F2, F1, fr, setControlFn]) (by simp [F5, F4, F2, F1, fr, setControlFn]) rfl
    (by simp [F5, F4, F2, F1, fr, setControlFn, sizeFn_2]) rfl (leaf_operands_cons v57.operand leaf_operands_nil)
    (leaf_sizeShape2 (.ptr L 0 0) (M + 8)) leaf_found_size2
    ⟨(I5.fresh.endBlock _).alloc _, rfl, rootL7.canRead 0, by
      show M7.read (.ptr L 8 0) u64 = _; rw [read_of_block_eq eL7]; exact rdL8⟩ id (leaf_shape_keeps (by omega))
  obtain ⟨rfl, ld7, sh7, ot7⟩ := post7
  let F7 := (fput F5 7 M5.next).next
  have u7 := ld7.next
  simp only [M7, Mem.alloc_next, Mem.endBlock_next] at u7
  rw [← x7] at u7
  have low7 : ∀ b, b < m.next → m7'.blocks b = m.blocks b := fun b lt => by
    rw [e7 b (by omega), ot7 b (by simp [M7]; omega) (fun _ _ _ e => by cases e; simp [L]; omega),
      leaf_live_low (by omega) (by omega), eM5 b (by omega) (by omega), lowL4 b lt]
  have lowL7 : ∀ o t ty, m7'.read (.ptr L o t) ty = m4.read (.ptr L o t) ty := fun o t ty => by
    rw [read_of_block_eq (e7 L (by simp [L]; omega)), ld7.read L o t ty (by simp [M7, L]; omega), read_of_block_eq eL7]
  have rootL7' : m7'.Root L 16 := by
    have := ld7.root L 16 (by simp [M7, L]; omega) rootL7
    unfold Mem.Root at this ⊢; rw [e7 L (by simp [L]; omega)]; exact this
  -- Locals across the call: `&span`, `index`, `byte`, and the slot of `mask`.
  have v5c : Val m7' F7 5 M1.next .ptr (.ptr L 0 0) :=
    ((v55'.of_block_eq (o4 _ (by simp [L]; omega))).next.next.live (y := 6) (b0 := m.next + 6) (w := u64.width)
      (by decide) (by omega) (by omega)).leafCall (x := 7) (by decide) rfl (by omega) (by simp [M5]; omega) ld7 e7
  have v2c : Val m7' F7 2 (m.next + 2) u64 (.int i) :=
    (((v22.of_block_eq (o3 _ (by simp [L]; omega))).of_block_eq (o4 _ (by simp [L]; omega))).next.next.live (y := 6)
      (b0 := m.next + 6) (w := u64.width) (by decide) (by omega) (by omega)).leafCall (x := 7) (by decide) rfl
      (by omega) (by simp [M5]; omega) ld7 e7
  have v3c : Val m7' F7 3 (m.next + 3) (.int ⟨8, true⟩) (.int c) :=
    (((v32.of_block_eq (o3 _ (by simp [L]; omega))).of_block_eq (o4 _ (by simp [L]; omega))).next.next.live (y := 6)
      (b0 := m.next + 6) (w := u64.width) (by decide) (by omega) (by omega)).leafCall (x := 7) (by decide) rfl
      (by omega) (by simp [M5]; omega) ld7 e7
  have sl6c : Slot m7' F7 6 m4.next u64 :=
    sl6.leafCall (x := 7) (by decide) rfl (by omega) (by simp [M5]) ld7 e7
  -- `live 8`, `size - 8` into it.
  obtain ⟨m8, run8, v88, I8, e8, l8, n8, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k7) (fr := F7) (x := 8)
    (b := m.next + 8) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 7)) (.const 8)) (v := .int M) I7
    (by simp [F7, F5, F4, F2, F1, fr, setControlFn]) (by simp [F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_binop' (v77.live (by decide) (by omega) (by omega)).int (int_const _)
      (by have := sub_eval (a := M + 8) (b := 8) (by omega) (by omega); rwa [Nat.add_sub_cancel] at this))
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F8 := (fput F7 8 m7'.next).next
  -- `mask = size - 8`.
  obtain ⟨m10, hw10, v610, o10, nx10, f10, a10⟩ := (sl6c.leafOver (x := 8) (n := m7'.next) (by decide)
    (e8 _ (by omega) (by omega))).store (v := .int M) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step10 : program.step orc { mem := m8, made := k7, stack := [F8], status := .running } =
      { mem := m10, made := k7, stack := [F8.next], status := .running } :=
    step_stmt (by simp [F8, F7, F5, F4, F2, F1, fr, setControlFn]) (by simp) (exec_assign (rvalue_use v88.operand) hw10)
  have I10 : Inv rs (fun _ => False) m m10 (F7.locals.set 8 m7'.next) :=
    I8.local_ (fun b lt => o10 b (by omega)) (f10 I8.fresh) a10 (by omega)
  let F10 := F8.next
  have over8 : ∀ {x c : Nat} {ty : MemTy} {v : Value}, Val m7' F7 x c ty v → x ≠ 8 → c ≠ m.next + 8 → c ≠ m7'.next →
      c ≠ m4.next → Val m10 F10 x c ty v := fun h ne c1 c2 c3 =>
    ((h.leafOver (x := 8) (n := m7'.next) ne (e8 _ c1 c2)).of_block_eq (o10 _ c3)).next
  have v5d : Val m10 F10 5 M1.next .ptr (.ptr L 0 0) := over8 v5c (by decide) (by omega) (by omega) (by omega)
  have v2d : Val m10 F10 2 (m.next + 2) u64 (.int i) := over8 v2c (by decide) (by omega) (by omega) (by omega)
  have v3d : Val m10 F10 3 (m.next + 3) (.int ⟨8, true⟩) (.int c) := over8 v3c (by decide) (by omega) (by omega) (by omega)
  have v6d : Val m10 F10 6 m4.next u64 (.int M) := v610.next
  have low10 : ∀ b, b < m.next → m10.blocks b = m.blocks b := fun b lt => by
    rw [o10 b (by omega), l8 b lt, low7 b lt]
  have eL10 : m10.blocks L = m7'.blocks L := by rw [o10 L (by simp [L]; omega), e8 L (by simp [L]; omega) (by simp [L]; omega)]
  -- `live 9`, `byte` into it.
  obtain ⟨m9, run9, v99, I9, e9, l9, n9, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k7) (fr := F10) (x := 9)
    (b := m.next + 9) (ty := .int ⟨8, true⟩) (rv := .use (.copy (.var 3))) (v := .int c) I10
    (by simp [F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) (by simp [F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    rfl rfl (rvalue_use (v3d.live (by decide) (by omega) (by omega)).operand)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F9 := (fput F10 9 m10.next).next
  -- `live 10`, `span[index]` into it.
  let M10 := (m9.endBlock (m.next + 10)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have v5f : Val m9 F9 5 M1.next .ptr (.ptr L 0 0) :=
    v5d.leafOver (x := 9) (n := m10.next) (by decide) (e9 _ (by omega) (by omega))
  have v5e : Val M10 (fput F9 10 m9.next) 5 M1.next .ptr (.ptr L 0 0) := v5f.live (by decide) (by omega) (by omega)
  have v2e : Val M10 (fput F9 10 m9.next) 2 (m.next + 2) u64 (.int i) :=
    (v2d.leafOver (x := 9) (n := m10.next) (by decide) (e9 _ (by omega) (by omega))).live (by decide) (by omega)
      (by omega)
  have eLm : M10.blocks L = m7'.blocks L := by
    rw [leaf_live_low (by simp [L]; omega) (by simp [L]; omega), e9 L (by simp [L]; omega) (by simp [L]; omega), eL10]
  have lowM10 : ∀ b, b < m.next → M10.blocks b = m.blocks b := fun b lt => by
    rw [leaf_live_low (by omega) (by omega), l9 b lt, low10 b lt]
  have pre10 : IndexPre 1 (.ptr L 0 0) cb co 0 (M + 8) i M10 [.ptr L 0 0, .int i] := by
    refine ⟨(I9.fresh.endBlock _).alloc _, rfl, by omega, ?_, ?_, ?_, ?_, ?_⟩
    · have := rootL7'.canRead 0
      exact canRead_of_block_eq eLm this
    · rw [read_of_block_eq eLm, lowL7]; exact rdL0
    · show M10.read (.ptr L 8 0) u64 = _
      rw [read_of_block_eq eLm, lowL7]; exact rdL8
    · rw [lowM10 cb cblt]; exact hw.alive
    · rw [lowM10 cb cblt]; omega
  obtain ⟨n11, k11, w11, m11, m11', run11, post11, v1011, I11, e11, x11⟩ := leaf_live_call (P := program) (o := orc)
    (k := k7) (fr := F9) (x := 10) (b := m.next + 10) (ty := .ptr) I9
    (by simp [F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl
    (by simp [F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn, operator__Fn_5]) rfl
    (leaf_operands_cons v5e.operand (leaf_operands_cons v2e.operand leaf_operands_nil))
    (leaf_indexByteS (.ptr L 0 0) cb co 0 (M + 8) i) leaf_found_index5 pre10 id (leaf_index_keeps (by omega))
  obtain ⟨-, rfl, ld11, ot11⟩ := post11
  let F11 := (fput F9 10 m9.next).next
  have u11 := ld11.next
  simp only [M10, Mem.alloc_next, Mem.endBlock_next] at u11
  rw [← x11] at u11
  have cbE : ∀ X : Mem, X.blocks cb = m.blocks cb → X.CanWrite (.ptr cb (co + 1 * i) 0) ∧
      co + 1 * i + (MemTy.int ⟨8, true⟩).width ≤ (X.blocks cb).size := fun X e =>
    ⟨canWrite_of_block_eq e (hw.move _), by rw [e]; simp [MemTy.width]; omega⟩
  have low11 : ∀ b, b < m.next → m11'.blocks b = m.blocks b := fun b lt => by
    rw [e11 b (by omega), ot11 b (by simp [M10]; omega) (fun _ _ _ e => by cases e; simp [L]; omega), lowM10 b lt]
  -- `span[index] = byte`.
  obtain ⟨hwc, fitc⟩ := cbE m11' (low11 cb cblt)
  obtain ⟨m12, hs12, hw12, rd12, sz12, nx12, o12⟩ := store_canWrite hwc fitc (v := .int c)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have v9f : Val m11' F11 9 m10.next (.int ⟨8, true⟩) (.int c) :=
    v99.leafCall (x := 10) (by decide) rfl (by omega) (by omega) ld11 e11
  have off12 : m11'.offset (.ptr cb (co + 1 * i) 0) ((0 : Nat) : Int) 1 = .ok (.ptr cb (co + 1 * i) 0) := by
    have := offset_in (m := m11') (t := 0) (off := co + 1 * i) 0 hwc.alive (by simp [MemTy.width] at fitc; omega)
    rwa [Nat.add_zero] at this
  have step12 : program.step orc { mem := m11', made := k11, stack := [F11], status := .running } =
      { mem := m12, made := k11, stack := [F11.next], status := .running } :=
    step_stmt (by simp [F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) (by simp)
      (exec_assign (rvalue_use v9f.operand) (write_at v1011.loc v1011.own v1011.read
        off12 hs12))
  have I12 : Inv rs (fun _ => False) m m12 (F9.locals.set 10 m9.next) :=
    I11.store hs12 (List.mem_singleton_self _) (fun _ _ _ _ _ _ h1 h2 => by
      cases h1; cases h2; exact ⟨rfl, by omega, by simp [MemTy.width]; omega⟩) ⟨_, _, _, rfl⟩
  let G0 := F11.next
  have st12 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m11' F11 x c' ty v → c' ≠ cb → Val m12 G0 x c' ty v :=
    fun h ne => (h.of_block_eq (o12 _ ne)).next
  have v5g : Val m12 G0 5 M1.next .ptr (.ptr L 0 0) :=
    st12 (v5f.leafCall (x := 10) (by decide) rfl (by omega) (by omega) ld11 e11) (by omega)
  have v2g : Val m12 G0 2 (m.next + 2) u64 (.int i) :=
    st12 ((v2d.leafOver (x := 9) (n := m10.next) (by decide) (e9 _ (by omega) (by omega))).leafCall (x := 10)
      (by decide) rfl (by omega) (by omega) ld11 e11) (by omega)
  have v3g : Val m12 G0 3 (m.next + 3) (.int ⟨8, true⟩) (.int c) :=
    st12 ((v3d.leafOver (x := 9) (n := m10.next) (by decide) (e9 _ (by omega) (by omega))).leafCall (x := 10)
      (by decide) rfl (by omega) (by omega) ld11 e11) (by omega)
  have v6g : Val m12 G0 6 m4.next u64 (.int M) :=
    st12 ((v6d.leafOver (x := 9) (n := m10.next) (by decide) (e9 _ (by omega) (by omega))).leafCall (x := 10)
      (by decide) rfl (by omega) (by omega) ld11 e11) (by omega)
  have hn12 : m12.next = m11'.next := nx12
  -- `live 11`, `byte` into it.
  obtain ⟨mA, runA, vAA, IA, eA, lA, nA, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G0) (x := 11)
    (b := m.next + 11) (ty := .int ⟨8, true⟩) (rv := .use (.copy (.var 3))) (v := .int c) I12
    (by simp [G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_use (v3g.live (by decide) (by omega) (by omega)).operand)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let G1 := (fput G0 11 m12.next).next
  -- `live 12`, `1`.
  obtain ⟨mB, runB, vBB, IB, eB, lB, nB, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G1) (x := 12)
    (b := m.next + 12) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) IA
    (by simp [G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by decide))) rfl
  let G2 := (fput G1 12 mA.next).next
  -- `live 13`, `8 - 1`.
  obtain ⟨mC, runC, vCC, IC, eC, lC, nC, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G2) (x := 13)
    (b := m.next + 13) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.const 8) (.copy (.var 12))) (v := .int 7) IB
    (by simp [G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_binop' (int_const 8) (vBB.live (by decide) (by omega) (by omega)).int
      (sub_eval (a := 8) (b := 1) (by decide) (by decide))) rfl
  let G3 := (fput G2 13 mB.next).next
  -- `live 14`, `index - 7`, wrapping.
  have v2C : Val mC G3 2 (m.next + 2) u64 (.int i) :=
    ((v2g.leafOver (by decide) (eA _ (by omega) (by omega))).leafOver (by decide) (eB _ (by omega) (by omega))).leafOver
      (by decide) (eC _ (by omega) (by omega))
  obtain ⟨mD, runD, vDD, ID, eD, lD, nD, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G3) (x := 14)
    (b := m.next + 14) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 13)))
    (v := .int (((i : Int) - 7) % 2 ^ 64)) IC
    (by simp [G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_binop' (v2C.live (by decide) (by omega) (by omega)).int (vCC.live (by decide) (by omega) (by omega)).int
      subw_eval) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let G4 := (fput G3 14 mC.next).next
  -- `live 15`, `& mask`.
  have v6D : Val mD G4 6 m4.next u64 (.int M) :=
    (((v6g.leafOver (by decide) (eA _ (by omega) (by omega))).leafOver (by decide) (eB _ (by omega) (by omega))).leafOver
      (by decide) (eC _ (by omega) (by omega))).leafOver (by decide) (eD _ (by omega) (by omega))
  have mi7 : 7 ≤ mirror M i := by unfold mirror; split <;> omega
  have milt : mirror M i < M + 8 := by unfold mirror; split <;> omega
  obtain ⟨mE', runE, vEE, IE, eE, lE, nE, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G4) (x := 15)
    (b := m.next + 15) (ty := u64) (rv := .bitop .and ⟨64, false⟩ (.copy (.var 14)) (.copy (.var 6)))
    (v := .int ((mirror M i - 7 : Nat) : Int)) ID
    (by simp [G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (by rw [← leaf_mirror_and hk h7 hM hi]
        exact rvalue_bitop' (vDD.live (by decide) (by omega) (by omega)).int (v6D.live (by decide) (by omega) (by omega)).int)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let G5 := (fput G4 15 mD.next).next
  -- `live 16`, `1`; `live 17`, `8 - 1`.
  obtain ⟨mF, runF, vFF, IF, eF, lF, nF, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G5) (x := 16)
    (b := m.next + 16) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) IE
    (by simp [G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by decide))) rfl
  let G6 := (fput G5 16 mE'.next).next
  obtain ⟨mG, runG, vGG, IG, eG, lG, nG, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G6) (x := 17)
    (b := m.next + 17) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.const 8) (.copy (.var 16))) (v := .int 7) IF
    (by simp [G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_binop' (int_const 8) (vFF.live (by decide) (by omega) (by omega)).int
      (sub_eval (a := 8) (b := 1) (by decide) (by decide))) rfl
  let G7 := (fput G6 17 mF.next).next
  -- `live 18`, the mirror's place.
  have v15G : Val mG G7 15 mD.next u64 (.int ((mirror M i - 7 : Nat) : Int)) :=
    (vEE.leafOver (by decide) (eF _ (by omega) (by omega))).leafOver (by decide) (eG _ (by omega) (by omega))
  obtain ⟨mH, runH, vHH, IH, eH, lH, nH, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G7) (x := 18)
    (b := m.next + 18) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.var 15)) (.copy (.var 17)))
    (v := .int (mirror M i : Int)) IG
    (by simp [G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl rfl
    (rvalue_binop' (v15G.live (by decide) (by omega) (by omega)).int (vGG.live (by decide) (by omega) (by omega)).int
      (by have := add_eval (a := mirror M i - 7) (b := 7) (by omega) (by decide) (by omega)
          rwa [Nat.sub_add_cancel mi7] at this))
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let G8 := (fput G7 18 mG.next).next
  -- What the steps from `live 11` to `live 18` keep: every block below `m12.next` and above `m.next + 18`.
  have chainB : ∀ b, b < m12.next → m.next + 18 < b → mH.blocks b = m12.blocks b := fun b lt gt => by
    rw [eH b (by omega) (by omega), eG b (by omega) (by omega), eF b (by omega) (by omega), eE b (by omega) (by omega),
      eD b (by omega) (by omega), eC b (by omega) (by omega), eB b (by omega) (by omega), eA b (by omega) (by omega)]
  have chainL : ∀ b, b < m.next → mH.blocks b = m12.blocks b := fun b lt => by
    rw [lH b lt, lG b lt, lF b lt, lE b lt, lD b lt, lC b lt, lB b lt, lA b lt]
  have chain : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m12 G0 x c' ty v → x < 11 ∨ 18 < x → c' < m12.next →
      m.next + 18 < c' → Val mH G8 x c' ty v := fun {x c' ty v} h hx lt gt => by
    refine ⟨⟨⟨?_, h.loc.2⟩, Mem.Own.of_block_eq (chainB c' lt gt) h.own, by rw [chainB c' lt gt]; exact h.size⟩,
      by rw [read_of_block_eq (chainB c' lt gt)]; exact h.read⟩
    show ((((((((G0.locals.set 11 m12.next).set 12 mA.next).set 13 mB.next).set 14 mC.next).set 15 mD.next).set 16
      mE'.next).set 17 mF.next).set 18 mG.next)[x]? = some c'
    simp only [List.getElem?_set_ne (show (11 : Nat) ≠ x by omega), List.getElem?_set_ne (show (12 : Nat) ≠ x by omega),
      List.getElem?_set_ne (show (13 : Nat) ≠ x by omega), List.getElem?_set_ne (show (14 : Nat) ≠ x by omega),
      List.getElem?_set_ne (show (15 : Nat) ≠ x by omega), List.getElem?_set_ne (show (16 : Nat) ≠ x by omega),
      List.getElem?_set_ne (show (17 : Nat) ≠ x by omega), List.getElem?_set_ne (show (18 : Nat) ≠ x by omega)]
    exact h.loc.1
  have v11H : Val mH G8 11 m12.next (.int ⟨8, true⟩) (.int c) :=
    ((((((vAA.leafOver (by decide) (eB _ (by omega) (by omega))).leafOver (by decide) (eC _ (by omega) (by omega))).leafOver
      (by decide) (eD _ (by omega) (by omega))).leafOver (by decide) (eE _ (by omega) (by omega))).leafOver (by decide)
      (eF _ (by omega) (by omega))).leafOver (by decide) (eG _ (by omega) (by omega))).leafOver (by decide)
      (eH _ (by omega) (by omega))
  have v5H : Val mH G8 5 M1.next .ptr (.ptr L 0 0) := chain v5g (by omega) (by omega) (by omega)
  -- `live 19`, `span[mirror]` into it.
  let MI := (mH.endBlock (m.next + 19)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have eLI : MI.blocks L = m11.blocks L := by
    rw [leaf_live_low (by simp [L]; omega) (by simp [L]; omega), chainB L (by simp [L]; omega) (by simp [L]; omega),
      o12 L (by simp [L]; omega), e11 L (by simp [L]; omega)]
  have lowMI : ∀ b, b < m.next → MI.blocks b = m12.blocks b := fun b lt => by
    rw [leaf_live_low (by omega) (by omega), chainL b lt]
  have rdLI : ∀ o t ty, MI.read (.ptr L o t) ty = m4.read (.ptr L o t) ty := fun o t ty => by
    rw [read_of_block_eq eLI, ld11.read L o t ty (by simp [M10, L]; omega), read_of_block_eq eLm, lowL7]
  have pre13 : IndexPre 1 (.ptr L 0 0) cb co 0 (M + 8) (mirror M i) MI [.ptr L 0 0, .int (mirror M i)] := by
    refine ⟨(IH.fresh.endBlock _).alloc _, rfl, by omega, ?_, ?_, ?_, ?_, ?_⟩
    · have r10 : M10.Root L 16 := by unfold Mem.Root; rw [eLm]; exact rootL7'
      have := (ld11.root L 16 (by simp [M10, L]; omega) r10).canRead 0
      exact canRead_of_block_eq eLI this
    · rw [rdLI]; exact rdL0
    · show MI.read (.ptr L 8 0) u64 = _
      rw [rdLI]; exact rdL8
    · rw [lowMI cb cblt]; exact hw12.alive
    · rw [lowMI cb cblt, sz12, low11 cb cblt]; omega
  obtain ⟨n13, k13, w13, m13, m13', run13, post13, v1913, I13, e13, x13⟩ := leaf_live_call (P := program) (o := orc)
    (k := k11) (fr := G8) (x := 19) (b := m.next + 19) (ty := .ptr) IH
    (by simp [G8, G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
    (by simp [G8, G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn]) rfl
    (by simp [G8, G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn, operator__Fn_5])
    rfl (leaf_operands_cons (v5H.live (by decide) (by omega) (by omega)).operand
      (leaf_operands_cons (vHH.live (by decide) (by omega) (by omega)).operand leaf_operands_nil))
    (leaf_indexByteS (.ptr L 0 0) cb co 0 (M + 8) (mirror M i)) leaf_found_index5 pre13 id (leaf_index_keeps milt)
  obtain ⟨-, rfl, ld13, ot13⟩ := post13
  let G9 := (fput G8 19 mH.next).next
  have u13 := ld13.next
  simp only [MI, Mem.alloc_next, Mem.endBlock_next] at u13
  rw [← x13] at u13
  have cb13 : m13'.blocks cb = m12.blocks cb := by
    rw [e13 cb (by omega), ot13 cb (by simp [MI]; omega) (fun _ _ _ e => by cases e; simp [L]; omega), lowMI cb cblt]
  -- `span[mirror] = byte`.
  have hwc2 : m13'.CanWrite (.ptr cb (co + 1 * mirror M i) 0) := canWrite_of_block_eq cb13 (hw12.move _)
  obtain ⟨m14, hs14, hw14, rd14, -, nx14, o14⟩ := store_canWrite hwc2 (ty := .int ⟨8, true⟩) (v := .int c)
    (by rw [cb13, sz12, low11 cb cblt]; simp [MemTy.width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have v11I : Val m13' G9 11 m12.next (.int ⟨8, true⟩) (.int c) :=
    v11H.leafCall (x := 19) (by decide) rfl (by omega) (by omega) ld13 e13
  have off14 : m13'.offset (.ptr cb (co + 1 * mirror M i) 0) ((0 : Nat) : Int) 1 =
      .ok (.ptr cb (co + 1 * mirror M i) 0) := by
    have := offset_in (m := m13') (t := 0) (off := co + 1 * mirror M i) 0 hwc2.alive
      (by rw [cb13, sz12, low11 cb cblt]; omega)
    rwa [Nat.add_zero] at this
  have step14 : program.step orc { mem := m13', made := k13, stack := [G9], status := .running } =
      { mem := m14, made := k13, stack := [G9.next], status := .running } :=
    step_stmt (by simp [G9, G8, G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr, setControlFn])
      (by simp) (exec_assign (rvalue_use v11I.operand) (write_at v1913.loc v1913.own v1913.read off14 hs14))
  have I14 : Inv rs (fun _ => False) m m14 (G8.locals.set 19 mH.next) :=
    I13.store hs14 (List.mem_singleton_self _) (fun _ _ _ _ _ _ h1 h2 => by
      cases h1; cases h2; exact ⟨rfl, by omega, by simp [MemTy.width]; omega⟩) ⟨_, _, _, rfl⟩
  have stepE : program.step orc { mem := m14, made := k13, stack := [G9.next], status := .running } =
      { mem := m14.release G9.next, made := k13, stack := [], status := .ret none } :=
    step_ret_none' (by simp [G9, G8, G7, G6, G5, G4, G3, G2, G1, G0, F11, F9, F10, F8, F7, F5, F4, F2, F1, fr,
      setControlFn])
  have hrun : program.run orc (1 + (2 + (1 + (1 + (1 + (n7 + (2 + (1 + (2 + (n11 + (1 + (2 + (2 + (2 + (2 + (2 + (2 +
      (2 + (2 + (n13 + (1 + 1))))))))))))))))))))) (setControlFn.call m [.ptr cb co 0, .int (M + 8), .int i, .int c] k) =
      { mem := m14.release G9.next, made := k13, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, run2, run_add, run_one, step3, run_add, run_one, step4,
      run_add, run_one, step5, run_add, run7, run_add, run8, run_add, run_one, step10, run_add, run9, run_add, run11,
      run_add, run_one, step12, run_add, runA, run_add, runB, run_add, runC, run_add, runD, run_add, runE, run_add, runF,
      run_add, runG, run_add, runH, run_add, run13, run_two, step14, stepE]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I14.release (fr := G9.next) rfl
  have bF : (m14.release G9.next).blocks cb = m14.blocks cb := release_low (fr := G9.next) I14.above cblt
  have rdi : m14.read (.ptr cb (co + i) 0) (.int ⟨8, true⟩) = some (.int c) := by
    by_cases hmi : mirror M i = i
    · rw [hmi, Nat.one_mul] at rd14; exact rd14
    · rw [read_store_disjoint hs14 (fun _ _ _ _ _ h1 h2 => by
        cases h1; cases h2; simp [MemTy.width]; omega), read_of_block_eq cb13]
      rw [Nat.one_mul] at rd12; exact rd12
  refine ⟨by rw [read_of_block_eq bF]; exact rdi, by rw [read_of_block_eq bF, ← Nat.one_mul (mirror M i)]; exact rd14,
    fun j t ty h1 h2 => ?_, kF.single, canWrite_of_block_eq bF (hw14.move co), freshF, nextF, deadF⟩
  have w8 : (MemTy.int ⟨8, true⟩).width = 1 := rfl
  rw [read_of_block_eq bF, read_store_disjoint hs14 (fun _ _ _ _ _ e1 e2 => by
    cases e1; cases e2; omega), read_of_block_eq cb13, read_store_disjoint hs12 (fun _ _ _ _ _ e1 e2 => by
    cases e1; cases e2; omega), read_of_block_eq (low11 cb cblt)]


/-! ## `first()` and `subspan()` -/

/-- `data()` returns the data, only loads, keeps every block's shape and changes no block but `this`'s. -/
private def LeafDataPost (p r : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = p ∧ Loads m m' ∧ LeafShape m m' ∧
      ∀ b', b' < m.next → Apart r b' → m'.blocks b' = m.blocks b'
  | _, _ => False

private theorem leaf_dataShape (r p : Value) (n : Nat) :
    Triple program dataFn_3 (ViewPre r p n) (LeafDataPost p r) := by
  intro orc m vs k ⟨fresh, hvs, can, rd, _⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, sh, ot⟩ := leaf_field_core program dataFn_3 rfl rfl 0 .ptr rfl fresh can rd orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld, sh, ot⟩⟩

/-- What `LeafDataPost` gives `leaf_live_call`. -/
private theorem leaf_data_keeps {p q : Value} {M : Mem} {vs : List Value} {rs : List (Value × Nat)}
    {own : Nat → Prop} (adm : MemTy.ptr.admits p = true) :
    ∀ r m', LeafDataPost p q M vs r m' → ∃ v, r = .ret (some v) ∧ MemTy.ptr.admits v = true ∧
      KeepsOut M.next M m' rs own ∧ m'.DeadFrom M.next ∧ m'.Fresh ∧ M.next ≤ m'.next := by
  intro r m' h
  match r, h with
  | .ret (some v), ⟨e, ld, _, _⟩ =>
    exact ⟨v, rfl, e ▸ adm, KeepsOut.of_loads ld (Nat.le_refl _), ld.gone, ld.fresh, ld.next⟩

private theorem leaf_found_data3 : program.find dataFn_3.name = some dataFn_3 := by decide +kernel
private theorem leaf_found_span1 : program.find spanFn.name = some spanFn := by decide +kernel

theorem spanFirst_correct (r t : Value) (b o n c : Nat) :
    Triple program firstFn_2 (FirstPre r t b o n c) (FirstPost r b o n c) := by
  intro orc m vs k ⟨fresh, hvs, clt, w, fits, can, rp, rn, nlt, alb, fitb, ap⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨tb, toff, tt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have tlt : tb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have ne : tb ≠ rb := ap _ _ _ _ _ _ rfl rfl
  have acc : firstFn_2.accepts [.ptr rb ro rt, .ptr tb toff tt, .int c] = true := by
    simp [Func.accepts, firstFn_2, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals firstFn_2.locals [.ptr rb ro rt, .ptr tb toff tt, .int c]).1
  let fr := entry firstFn_2 m
  have nextE : mE.next = m.next + 8 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr tb toff tt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 3`, `count` into it.
  obtain ⟨m3, run3, v33, I3, e3, l3, n3, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := fr) (x := 3)
    (b := m.next + 3) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int c) I0
    (by simp [fr, firstFn_2]) (by simp [fr, firstFn_2]) rfl rfl
    (rvalue_use (v2.live (by decide) (by omega) (by omega)).operand) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F3 := (fput fr 3 mE.next).next
  have v13 : Val m3 F3 1 (m.next + 1) .ptr (.ptr tb toff tt) := v1.leafOver (by decide) (e3 _ (by omega) (by omega))
  have v03 : Val m3 F3 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.leafOver (by decide) (e3 _ (by omega) (by omega))
  have v23 : Val m3 F3 2 (m.next + 2) u64 (.int c) := v2.leafOver (by decide) (e3 _ (by omega) (by omega))
  -- `live 4`, `size()` into it.
  let M4 := (m3.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
  have lowM4 : ∀ b', b' < m.next → M4.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), l3 b' lt, enter_low lt]
  obtain ⟨n4, k4, w4, m4, m4', run4, post4, v44, I4, e4, x4⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := F3) (x := 4) (b := m.next + 4) (ty := u64) I3
    (by simp [F3, fr, firstFn_2]) (by simp [F3, fr, firstFn_2]) rfl (by simp [F3, fr, firstFn_2, sizeFn_3]) rfl
    (leaf_operands_cons (v13.live (by decide) (by omega) (by omega)).operand leaf_operands_nil)
    (leaf_sizeShape3 (.ptr tb toff tt) n) leaf_found_size3
    ⟨(I3.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM4 tb tlt) can,
      by rw [Value.shift, read_of_block_eq (lowM4 tb tlt)]; exact rn⟩ id (leaf_shape_keeps nlt)
  obtain ⟨rfl, ld4, sh4, ot4⟩ := post4
  let F4 := (fput F3 4 m3.next).next
  have u4 := ld4.next
  simp only [M4, Mem.alloc_next, Mem.endBlock_next] at u4
  rw [← x4] at u4
  have m4lt : ∀ b', b' < m.next → b' < M4.next := fun b' lt => by simp [M4]; omega
  have rb4 : m4'.blocks rb = m.blocks rb := by
    rw [e4 rb (by omega), ot4 rb (m4lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM4 rb rlt]
  have al4 : ∀ b', b' < m.next → (m4'.blocks b').alive = (m.blocks b').alive ∧
      (m4'.blocks b').size = (m.blocks b').size := fun b' lt => by
    rw [e4 b' (by omega), (sh4 b' (m4lt b' lt)).1, (sh4 b' (m4lt b' lt)).2, lowM4 b' lt]; exact ⟨rfl, rfl⟩
  have tr4 : ∀ o' t' ty, m4'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e4 tb (by omega)), ld4.read tb o' t' ty (m4lt tb tlt), read_of_block_eq (lowM4 tb tlt)]
  have tc4 : m4'.CanRead (.ptr tb toff tt) :=
    canRead_of_block_eq (e4 tb (by omega)) (ld4.can tb toff tt (m4lt tb tlt) (canRead_of_block_eq (lowM4 tb tlt) can))
  have call4 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m3 F3 x c' ty v → x ≠ 4 → c' ≠ m.next + 4 →
      c' < m3.next → Val m4' F4 x c' ty v := fun h hx h1 h2 =>
    h.leafCall (x := 4) hx rfl h1 h2 ld4 e4
  -- `live 5`, `count <= size()`; `live 6`, its cast.
  obtain ⟨m5, run5, v55, I5, e5, l5, n5, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k4) (fr := F4) (x := 5)
    (b := m.next + 5) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4)))
    (v := .int (if c ≤ n then 1 else 0)) I4
    (by simp [F4, F3, fr, firstFn_2]) (by simp [F4, F3, fr, firstFn_2]) rfl rfl
    (rvalue_binop' ((call4 v33 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).int
      (v44.live (by decide) (by omega) (by omega)).int (le_eval clt nlt)) (by split <;> rfl)
  let F5 := (fput F4 5 m4'.next).next
  obtain ⟨m6, run6, v66, I6, e6, l6, n6, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k4) (fr := F5) (x := 6)
    (b := m.next + 6) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 5)))
    (v := .int (if c ≤ n then 1 else 0)) I5
    (by simp [F5, F4, F3, fr, firstFn_2]) (by simp [F5, F4, F3, fr, firstFn_2]) rfl rfl
    (rvalue_cast_eq (v55.live (by decide) (by omega) (by omega)).int (by split <;> rfl)) (by split <;> rfl)
  let F6 := (fput F5 6 m5.next).next
  have over56 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m4' F4 x c' ty v → x ≠ 5 → x ≠ 6 →
      c' ≠ m.next + 5 → c' ≠ m.next + 6 → c' < m4'.next → Val m6 F6 x c' ty v := fun h x5 x6 c5 c6 lt =>
    (h.leafOver x5 (e5 _ c5 (by omega))).leafOver x6 (e6 _ c6 (by omega))
  have low6 : ∀ b', b' < m.next → m6.blocks b' = m4'.blocks b' := fun b' lt => by rw [l6 b' lt, l5 b' lt]
  by_cases hle : c ≤ n
  · -- In range: `std::span(data(), count)`.
    have v6' : Val m6 F6 6 m5.next (.int ⟨64, true⟩) (.int 1) := by rwa [ite_eq_left hle] at v66
    have st7 : program.step orc { mem := m6, made := k4, stack := [F6], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 2], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F6, F5, F4, F3, fr, firstFn_2]) v6'.int
    let F7 := F6.jump 2
    have I7 : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m6 F7.locals :=
      I6.weaken (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)
    have v17 : Val m6 F7 1 (m.next + 1) .ptr (.ptr tb toff tt) :=
      (over56 (call4 v13 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    have v07 : Val m6 F7 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      (over56 (call4 v03 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    have v27 : Val m6 F7 2 (m.next + 2) u64 (.int c) :=
      (over56 (call4 v23 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    let M8 := (m6.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have lowM8 : ∀ b', b' < m.next → M8.blocks b' = m4'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), low6 b' lt]
    obtain ⟨n8, k8, w8, m8, m8', run8, post8, v78, I8, e8, x8⟩ := leaf_live_call (P := program) (o := orc) (k := k4)
      (fr := F7) (x := 7) (b := m.next + 7) (ty := .ptr) I7
      (by simp [F7, F6, F5, F4, F3, fr, firstFn_2]) (by simp [F7, F6, F5, F4, F3, fr, firstFn_2]) rfl
      (by simp [F7, F6, F5, F4, F3, fr, firstFn_2, dataFn_3]) rfl
      (leaf_operands_cons (v17.live (by decide) (by omega) (by omega)).operand leaf_operands_nil)
      (leaf_dataShape (.ptr tb toff tt) (.ptr b o 0) n) leaf_found_data3
      ⟨(I6.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM8 tb tlt) tc4,
        by rw [read_of_block_eq (lowM8 tb tlt), tr4]; exact rp,
        by rw [Value.shift, read_of_block_eq (lowM8 tb tlt), tr4]; exact rn⟩ id (leaf_data_keeps rfl)
    obtain ⟨rfl, ld8, sh8, ot8⟩ := post8
    let F8 := (fput F7 7 m6.next).next
    have u8 := ld8.next
    simp only [M8, Mem.alloc_next, Mem.endBlock_next] at u8
    rw [← x8] at u8
    have m8lt : ∀ b', b' < m.next → b' < M8.next := fun b' lt => by simp [M8]; omega
    have rb8 : m8'.blocks rb = m.blocks rb := by
      rw [e8 rb (by omega), ot8 rb (m8lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM8 rb rlt, rb4]
    have alb8 : (m8'.blocks b).alive = true := by
      rw [e8 b (by omega), (sh8 b (m8lt b blt)).1, lowM8 b blt, (al4 b blt).1]; exact alb
    have call8 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m6 F7 x c' ty v → x ≠ 7 → c' ≠ m.next + 7 →
        c' < m6.next → Val m8' F8 x c' ty v := fun h hx h1 h2 =>
      h.leafCall (x := 7) hx rfl h1 h2 ld8 e8
    have pre : SpanCtorPre (.ptr rb ro rt) (.ptr b o 0) c m8' [.ptr rb ro rt, .ptr b o 0, .int c] :=
      ⟨I8.fresh, rfl, canWrite_of_block_eq rb8 w, fun b' o' t' e => by cases e; rw [rb8]; exact fits _ _ _ rfl, clt,
        Or.inr ⟨b, o, 0, rfl, alb8⟩⟩
    obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k8) I8 rlt
      (by simp [F8, F7, F6, F5, F4, F3, fr, firstFn_2, spanFn]) (by simp [F8, F7, F6, F5, F4, F3, fr, firstFn_2])
      (leaf_operands_cons (call8 v07 (by decide) (by omega) (by omega)).operand
        (leaf_operands_cons v78.operand (leaf_operands_cons (call8 v27 (by decide) (by omega) (by omega)).operand
          leaf_operands_nil)))
      (spanCtorConstByte_correct _ _ c) leaf_found_span1 pre
    have hrun : program.run orc (2 + (n4 + (2 + (2 + (1 + (n8 + j)))))) (firstFn_2.call m [.ptr rb ro rt, .ptr tb toff tt, .int c] k) =
        { mem := M', made := kk, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_add, run_one, st7,
        run_add, run8]
      exact hr
    exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨hle, rd1, rd2, W⟩⟩
  · -- Out of range: the hardened check traps.
    have v6' : Val m6 F6 6 m5.next (.int ⟨64, true⟩) (.int 0) := by rwa [ite_eq_right hle] at v66
    have st7 : program.step orc { mem := m6, made := k4, stack := [F6], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F6, F5, F4, F3, fr, firstFn_2]) v6'.int
    have st8 : program.step orc { mem := m6, made := k4, stack := [F6.jump 1], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .trap } :=
      step_trap' (by simp [F6, F5, F4, F3, fr, firstFn_2]; rfl)
    have hrun : program.run orc (2 + (n4 + (2 + (2 + 2)))) (firstFn_2.call m [.ptr rb ro rt, .ptr tb toff tt, .int c] k) =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_two, st7, st8]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I6.keeps.all⟩

theorem subspan_correct (r t : Value) (b o n i : Nat) :
    Triple program subspanFn (SubspanPre r t b o n i) (SubspanPost r b o n i) := by
  intro orc m vs k ⟨fresh, hvs, ilt, w, fits, can, rp, rn, nlt, alb, fitb, ap⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨tb, toff, tt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have tlt : tb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have ne : tb ≠ rb := ap _ _ _ _ _ _ rfl rfl
  have acc : subspanFn.accepts [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] = true := by
    simp [Func.accepts, subspanFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals subspanFn.locals [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)]).1
  let fr := entry subspanFn m
  have nextE : mE.next = m.next + 20 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr tb toff tt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int i) := enter_param rfl rfl
  have v3 : Val mE fr 3 (m.next + 3) u64 (.int (2 ^ 64 - 1)) := enter_param rfl rfl
    (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 4`, `offset` into it.
  obtain ⟨m4, run4, v44, I4, e4, l4, n4, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k) (fr := fr) (x := 4)
    (b := m.next + 4) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int i) I0
    (by simp [fr, subspanFn]) (by simp [fr, subspanFn]) rfl rfl
    (rvalue_use (v2.live (by decide) (by omega) (by omega)).operand) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F4 := (fput fr 4 mE.next).next
  have ov4 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x ≠ 4 → c' ≠ m.next + 4 → c' < mE.next →
      Val m4 F4 x c' ty v := fun h hx h1 h2 => h.leafOver hx (e4 _ h1 (by omega))
  -- `live 5`, `size()` into it.
  let M5 := (m4.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  have lowM5 : ∀ b', b' < m.next → M5.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), l4 b' lt, enter_low lt]
  obtain ⟨n5, k5, w5, m5, m5', run5, post5, v55, I5, e5, x5⟩ := leaf_live_call (P := program) (o := orc) (k := k)
    (fr := F4) (x := 5) (b := m.next + 5) (ty := u64) I4
    (by simp [F4, fr, subspanFn]) (by simp [F4, fr, subspanFn]) rfl (by simp [F4, fr, subspanFn, sizeFn_3]) rfl
    (leaf_operands_cons ((ov4 v1 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).operand
      leaf_operands_nil)
    (leaf_sizeShape3 (.ptr tb toff tt) n) leaf_found_size3
    ⟨(I4.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM5 tb tlt) can,
      by rw [Value.shift, read_of_block_eq (lowM5 tb tlt)]; exact rn⟩ id (leaf_shape_keeps nlt)
  obtain ⟨rfl, ld5, sh5, ot5⟩ := post5
  let F5 := (fput F4 5 m4.next).next
  have u5 := ld5.next
  simp only [M5, Mem.alloc_next, Mem.endBlock_next] at u5
  rw [← x5] at u5
  have m5lt : ∀ b', b' < m.next → b' < M5.next := fun b' lt => by simp [M5]; omega
  have rb5 : m5'.blocks rb = m.blocks rb := by
    rw [e5 rb (by omega), ot5 rb (m5lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM5 rb rlt]
  have al5 : ∀ b', b' < m.next → (m5'.blocks b').alive = (m.blocks b').alive ∧
      (m5'.blocks b').size = (m.blocks b').size := fun b' lt => by
    rw [e5 b' (by omega), (sh5 b' (m5lt b' lt)).1, (sh5 b' (m5lt b' lt)).2, lowM5 b' lt]; exact ⟨rfl, rfl⟩
  have tr5 : ∀ o' t' ty, m5'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e5 tb (by omega)), ld5.read tb o' t' ty (m5lt tb tlt), read_of_block_eq (lowM5 tb tlt)]
  have tc5 : m5'.CanRead (.ptr tb toff tt) :=
    canRead_of_block_eq (e5 tb (by omega)) (ld5.can tb toff tt (m5lt tb tlt) (canRead_of_block_eq (lowM5 tb tlt) can))
  have call5 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m4 F4 x c' ty v → x ≠ 5 → c' ≠ m.next + 5 →
      c' < m4.next → Val m5' F5 x c' ty v := fun h hx h1 h2 =>
    h.leafCall (x := 5) hx rfl h1 h2 ld5 e5
  -- `live 6`, `offset <= size()`; `live 7`, its cast.
  obtain ⟨m6, run6, v66, I6, e6, l6, n6, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k5) (fr := F5) (x := 6)
    (b := m.next + 6) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 4)) (.copy (.var 5)))
    (v := .int (if i ≤ n then 1 else 0)) I5
    (by simp [F5, F4, fr, subspanFn]) (by simp [F5, F4, fr, subspanFn]) rfl rfl
    (rvalue_binop' ((call5 v44 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).int
      (v55.live (by decide) (by omega) (by omega)).int (le_eval ilt nlt)) (by split <;> rfl)
  let F6 := (fput F5 6 m5'.next).next
  obtain ⟨m7, run7, v77, I7, e7, l7, n7, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k5) (fr := F6) (x := 7)
    (b := m.next + 7) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 6)))
    (v := .int (if i ≤ n then 1 else 0)) I6
    (by simp [F6, F5, F4, fr, subspanFn]) (by simp [F6, F5, F4, fr, subspanFn]) rfl rfl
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
  by_cases hle : i ≤ n
  · have v7' : Val m7 F7 7 m6.next (.int ⟨64, true⟩) (.int 1) := by rwa [ite_eq_left hle] at v77
    have st8 : program.step orc { mem := m7, made := k5, stack := [F7], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 2], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F7, F6, F5, F4, fr, subspanFn]) v7'.int
    let G := F7.jump 2
    -- `live 8`, `count == dynamic_extent`, and the branch to the count's default.
    obtain ⟨m8, run8, v88, I8, e8, l8, n8, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k5) (fr := G) (x := 8)
      (b := m.next + 8) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 3)) (.const 18446744073709551615))
      (v := .int 1) I7
      (by simp [G, F7, F6, F5, F4, fr, subspanFn]) (by simp [G, F7, F6, F5, F4, fr, subspanFn]) rfl rfl
      (rvalue_binop' (((from0 v3 (by decide) rfl).jump 2).live (by decide) (by omega) (by omega)).int (int_const _)
        (by simp [TbcCore.BinOp.eval, TbcCore.IntTy.wrap])) rfl
    let G1 := (fput G 8 m7.next).next
    have st9 : program.step orc { mem := m8, made := k5, stack := [G1], status := .running } =
        { mem := m8, made := k5, stack := [G1.jump 3], status := .running } :=
      step_branch' (yes := 3) (no := 4) (by simp [G1, G, F7, F6, F5, F4, fr, subspanFn]) v88.int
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
    obtain ⟨n9, k9, w9, m9, m9', run9, post9, v99, I9, e9, x9⟩ := leaf_live_call (P := program) (o := orc) (k := k5)
      (fr := G2) (x := 9) (b := m.next + 9) (ty := .ptr) I8'
      (by simp [G2, G1, G, F7, F6, F5, F4, fr, subspanFn]) (by simp [G2, G1, G, F7, F6, F5, F4, fr, subspanFn]) rfl
      (by simp [G2, G1, G, F7, F6, F5, F4, fr, subspanFn, dataFn_3]) rfl
      (leaf_operands_cons ((at2 v1 (by decide) rfl).live (by decide) (by omega) (by omega)).operand leaf_operands_nil)
      (leaf_dataShape (.ptr tb toff tt) (.ptr b o 0) n) leaf_found_data3
      ⟨(I8'.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM9 tb tlt) tc5,
        by rw [read_of_block_eq (lowM9 tb tlt), tr5]; exact rp,
        by rw [Value.shift, read_of_block_eq (lowM9 tb tlt), tr5]; exact rn⟩ id (leaf_data_keeps rfl)
    obtain ⟨rfl, ld9, sh9, ot9⟩ := post9
    let G3 := (fput G2 9 m8.next).next
    have u9 := ld9.next
    simp only [M9, Mem.alloc_next, Mem.endBlock_next] at u9
    rw [← x9] at u9
    have m9lt : ∀ b', b' < m.next → b' < M9.next := fun b' lt => by simp [M9]; omega
    have low9 : ∀ b', b' < m.next → (m9'.blocks b').alive = (m.blocks b').alive ∧
        (m9'.blocks b').size = (m.blocks b').size := fun b' lt => by
      rw [e9 b' (by omega), (sh9 b' (m9lt b' lt)).1, (sh9 b' (m9lt b' lt)).2, lowM9 b' lt]; exact al5 b' lt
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
    obtain ⟨m10, run10, v1010, I10, e10, l10, n10, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k9) (fr := G3)
      (x := 10) (b := m.next + 10) (ty := .ptr) (rv := .offset (.copy (.var 9)) (.copy (.var 2)) 1)
      (v := .ptr b (o + i) 0) I9
      (by simp [G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn]) (by simp [G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn])
      rfl rfl
      (rvalue_offset' (v99.live (by decide) (by omega) (by omega)).operand
        ((at3 v2 (by decide) rfl).live (by decide) (by omega) (by omega)).int
        (offset_in i (by rw [leaf_live_low (by omega) (by omega), (low9 b blt).1]; exact alb)
          (by rw [leaf_live_low (by omega) (by omega), (low9 b blt).2]; omega))) rfl
    let G4 := (fput G3 10 m9'.next).next
    -- `live 11`, `size()` into it.
    let M11 := (m10.endBlock (m.next + 11)).alloc (Blk.fresh .«local» u64.width)
    have eM11 : ∀ b', b' < m.next → M11.blocks b' = m9'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), l10 b' lt]
    obtain ⟨n11, k11, w11, m11, m11', run11, post11, v1111, I11, e11, x11⟩ := leaf_live_call (P := program) (o := orc)
      (k := k9) (fr := G4) (x := 11) (b := m.next + 11) (ty := u64) I10
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn])
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn]) rfl
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, sizeFn_3]) rfl
      (leaf_operands_cons (((at3 v1 (by decide) rfl).leafOver (by decide) (e10 _ (by omega) (by omega))).live
        (by decide) (by omega) (by omega)).operand leaf_operands_nil)
      (leaf_sizeShape3 (.ptr tb toff tt) n) leaf_found_size3
      ⟨(I10.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (eM11 tb tlt) tc9,
        by rw [Value.shift, read_of_block_eq (eM11 tb tlt), tr9]; exact rn⟩ id (leaf_shape_keeps nlt)
    obtain ⟨rfl, ld11, sh11, ot11⟩ := post11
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
    obtain ⟨m12, run12, v1212, I12, e12, l12, n12, -⟩ := leaf_live_assign (P := program) (o := orc) (k := k11) (fr := G5)
      (x := 12) (b := m.next + 12) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 11)) (.copy (.var 2)))
      (v := .int ((n - i : Nat) : Int)) I11
      (by simp [G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn])
      (by simp [G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn]) rfl rfl
      (rvalue_binop' (v1111.live (by decide) (by omega) (by omega)).int
        ((at5 v2 (by decide) rfl).live (by decide) (by omega) (by omega)).int (sub_eval nlt hle))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let G6 := (fput G5 12 m11'.next).next
    have rb12 : m12.blocks rb = m.blocks rb := by
      rw [l12 rb rlt, e11 rb (by omega), ot11 rb (m11lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne),
        eM11 rb rlt, rb9]
    have alb12 : (m12.blocks b).alive = true := by
      rw [l12 b blt, e11 b (by omega), (sh11 b (m11lt b blt)).1, eM11 b blt, (low9 b blt).1]; exact alb
    have v10' : Val m12 G6 10 m9'.next .ptr (.ptr b (o + i) 0) :=
      ((v1010.leafCall (x := 11) (by decide) rfl (by omega) (by omega) ld11 e11)).leafOver (by decide)
        (e12 _ (by omega) (by omega))
    have pre : SpanCtorPre (.ptr rb ro rt) (.ptr b (o + i) 0) (n - i) m12 [.ptr rb ro rt, .ptr b (o + i) 0, .int (n - i : Nat)] :=
      ⟨I12.fresh, rfl, canWrite_of_block_eq rb12 w, fun b' o' t' e => by cases e; rw [rb12]; exact fits _ _ _ rfl,
        by omega, Or.inr ⟨b, o + i, 0, rfl, alb12⟩⟩
    obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k11) I12 rlt
      (by simp [G6, G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn, spanFn])
      (by simp [G6, G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, subspanFn])
      (leaf_operands_cons ((at5 v0 (by decide) rfl).leafOver (by decide) (e12 _ (by omega) (by omega))).operand
        (leaf_operands_cons v10'.operand (leaf_operands_cons v1212.operand leaf_operands_nil)))
      (spanCtorConstByte_correct _ _ (n - i)) leaf_found_span1 pre
    have hrun : program.run orc (2 + (n5 + (2 + (2 + (1 + (2 + (1 + (n9 + (2 + (n11 + (2 + j)))))))))))
        (subspanFn.call m [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] k) =
        { mem := M', made := kk, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run4, run_add, run5, run_add, run6, run_add, run7, run_add, run_one, st8,
        run_add, run8, run_add, run_one, st9, run_add, run9, run_add, run10, run_add, run11, run_add, run12]
      exact hr
    exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by
      rw [hrun]; rw [Int.ofNat_sub hle] at rd2; exact ⟨hle, rd1, rd2, W⟩⟩
  · have v7' : Val m7 F7 7 m6.next (.int ⟨64, true⟩) (.int 0) := by rwa [ite_eq_right hle] at v77
    have st8 : program.step orc { mem := m7, made := k5, stack := [F7], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F7, F6, F5, F4, fr, subspanFn]) v7'.int
    have st9 : program.step orc { mem := m7, made := k5, stack := [F7.jump 1], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .trap } :=
      step_trap' (by simp [F7, F6, F5, F4, fr, subspanFn]; rfl)
    have hrun : program.run orc (2 + (n5 + (2 + (2 + 2))))
        (subspanFn.call m [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] k) =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run4, run_add, run5, run_add, run6, run_add, run7, run_two, st8, st9]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I7.keeps.all⟩

end TbcHeap.Lowered.MapInt
