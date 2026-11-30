import TbcHeap.StringSpec

/-!
# libc++'s leaves under `ds::String`: pointer identities, `std::string_view` and `std::span<char>`

The triples of the leaf functions `ds::String<SystemAllocator>`'s lowered code calls, as
`TbcHeap/Lowered/DsInt.lean` holds them, against the Pre/Post of `TbcHeap/StringSpec.lean`:

- the identities `tbc::raw<char>`, `std::__to_address<char>` and `std::to_address<char>`;
- `string_view(const char*, size_t)`, whose hardened check `__len <= PTRDIFF_MAX` the precondition makes
  pass, `string_view()`, and its `size()`, `data()` and `empty()`;
- `span<char>(char*, size_t)`, whose hardened check `count == 0 || to_address(first) != nullptr` the
  precondition makes pass, `ds::spanOver<char>`, and the span's `size()` and `operator[]`.
-/

namespace TbcHeap.Lowered.StringInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## Pointer identities -/

/-- A function of one pointer that returns it: `tbc::raw<char>`, `std::__to_address<char>`. -/
private theorem id_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = rawFn_2.blocks) (q : Value) : Triple P f (IdPre q) (IdPost q) := by
  intro orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : f.accepts [q] = true := by simp [Func.accepts, hl, hp, aq]
  have v0 : Val (m.allocLocals f.locals [q]).1 (entry f m) 0 (m.next + 0) .ptr q :=
    enter_param (by rw [hl]; rfl) rfl
  have hrun : P.run orc 1 (f.call m [q] k) =
      { mem := (m.allocLocals f.locals [q]).1.release (entry f m), made := k, stack := [],
        status := .ret (some q) } := by
    rw [enter_call k acc, run_one]
    exact step_ret' (by simp [hb, rawFn_2]) v0.operand
  refine ⟨1, .ret (some q), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

theorem rawChar_correct (P : Program) : ∀ q, Triple P rawFn_2 (IdPre q) (IdPost q) :=
  id_core P rawFn_2 rfl rfl rfl

theorem toAddressRaw_correct (P : Program) : ∀ q, Triple P __to_addressFn_3 (IdPre q) (IdPost q) :=
  id_core P __to_addressFn_3 rfl rfl rfl

theorem toAddress_correct (P : Program) (found : P.find __to_addressFn_3.name = some __to_addressFn_3) :
    ∀ q, Triple P to_addressFn_3 (IdPre q) (IdPost q) := by
  intro q orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : to_addressFn_3.accepts [q] = true := by simp [Func.accepts, to_addressFn_3, aq]
  let mE := (m.allocLocals to_addressFn_3.locals [q]).1
  let fr := entry to_addressFn_3 m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr q := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, then `__to_address(p)` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, to_addressFn_3]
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
    (dest := some (.var 1)) (toAddressRaw_correct P q) rfl rfl (by simp [fr1, fr, to_addressFn_3, __to_addressFn_3])
    eval found ⟨I1.fresh, rfl, aq⟩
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
    step_resume_some (g := __to_addressFn_3.name) (args := [.copy (.var 0)])
      (by simp [fr1, fr, to_addressFn_3, __to_addressFn_3]) hw3
  have I3 : Inv [] (fun _ => False) m m3 fr1.locals :=
    I2.local_ (fun b lt => o3 b (by omega)) (f3 I2.fresh) a3 (by omega)
  have stepE : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some w) } :=
    step_ret' (by simp [fr1, fr, to_addressFn_3]) v13.next.operand
  have hrun : P.run orc (1 + (n2 + 2)) (to_addressFn_3.call m [w] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some w) } := by
    rw [enter_call k acc, run_add, run_one, step1, run_add, hs2, run_two, stepR, stepE]
  refine ⟨_, .ret (some w), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨-, freshF, deadF, nextF⟩ := I3.release (fr := fr1.next) rfl
  refine ⟨rfl, fun b lt => ?_, freshF, nextF, deadF⟩
  show (m3.release fr1.next).blocks b = m.blocks b
  rw [release_low (fr := fr1.next) I3.above lt, o3 b (by omega), un2.low b (by omega), low1 b lt]

/-! ## Fields read through `this` -/

/-- Below `m.next`, every block as alive and as large as it was. -/
private def Shape (m m' : Mem) : Prop :=
  ∀ b, b < m.next → (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).size = (m.blocks b).size

/-- A load changes only permissions. -/
private theorem load_shape {m m' : Mem} {q : Value} {ty : MemTy} {v : Value} (h : m.load q ty = .ok (m', v)) (b : Nat) :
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
private theorem field_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1) (j : Nat)
    (ty : MemTy) (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 j ty))), unwind := none }])
    {r v : Value} {m : Mem} (fresh : m.Fresh) (can : m.CanRead r) (rd : m.read (r.shift j) ty = some v)
    (orc : Oracle) (k : Nat) :
    ∃ n m', P.run orc n (f.call m [r] k) = { mem := m', made := k, stack := [], status := .ret (some v) } ∧
      Loads m m' ∧ Shape m m' := by
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  have blt : b < m.next := fresh.lt_of_canRead can
  have acc : f.accepts [.ptr b off t] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let mE := (m.allocLocals f.locals [.ptr b off t]).1
  let fr := entry f m
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b off t) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have rdE : mE.read (.ptr b (off + j) t) ty = some v := by rw [read_of_block_eq (enter_low blt)]; exact rd
  obtain ⟨m1, op, hl1, -, -, -, -⟩ := operand_field (k := j) v0.loc v0.own v0.read
    (canRead_of_block_eq (enter_low blt) can) rdE
  have I1 := I0.load hl1
  have hrun : P.run orc 1 (f.call m [.ptr b off t] k) =
      { mem := m1.release fr, made := k, stack := [], status := .ret (some v) } := by
    rw [enter_call k acc, run_one]
    exact step_ret' (by simp [hb]) op
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr) rfl
  refine ⟨1, _, hrun, Loads.of_all kF.all freshF nextF deadF, fun b' lt => ?_⟩
  rw [release_low (fr := fr) I1.above lt, ← enter_low (f := f) (vs := [.ptr b off t]) lt]
  exact load_shape hl1 b'

/-- `size()` returns the size, only loads, and keeps every block's shape. -/
private def SizeShapePost (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int n ∧ Loads m m' ∧ Shape m m'
  | _, _ => False

/-- `size()` of a `string_view` or a `span<char>`: the field at `+8`. -/
private theorem size_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = sizeFn_4.blocks) (r : Value) (n : Nat) :
    Triple P f (fun m vs => m.Fresh ∧ vs = [r] ∧ m.CanRead r ∧ m.read (r.shift 8) u64 = some (.int n))
      (SizeShapePost n) := by
  intro orc m vs k ⟨fresh, hvs, can, rd⟩
  subst hvs
  obtain ⟨j, m', hrun, ld, sh⟩ := field_core P f hl hp 8 u64 hb fresh can rd orc k
  exact ⟨j, .ret (some (.int n)), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld, sh⟩⟩

private theorem size_view {P : Program} {f : Func} {pre : Mem → List Value → Prop} {n : Nat}
    (h : Triple P f pre (SizeShapePost n)) : Triple P f pre (ViewSizePost n) := fun o m vs k hp => by
  obtain ⟨j, r, he, hq⟩ := h o m vs k hp
  refine ⟨j, r, he, ?_⟩
  match r, hq with
  | .ret (some _), ⟨e, ld, _⟩ => exact ⟨e, ld⟩

theorem viewSize_correct (P : Program) : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n) :=
  fun r _ n orc m vs k ⟨fresh, hvs, can, _, rd⟩ =>
    size_view (size_core P sizeFn_4 rfl rfl rfl r n) orc m vs k ⟨fresh, hvs, can, rd⟩

/-- `size()` of a `span<char>`, keeping every block's shape, for `operator[]`. -/
private theorem spanSize_shape (P : Program) (r : Value) (n : Nat) :
    Triple P sizeFn_5 (SpanSizePre r n) (SizeShapePost n) :=
  size_core P sizeFn_5 rfl rfl rfl r n

theorem spanSize_correct (P : Program) : ∀ r n, Triple P sizeFn_5 (SpanSizePre r n) (ViewSizePost n) :=
  fun r n => size_view (spanSize_shape P r n)

theorem viewData_correct (P : Program) : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p) := by
  intro r p n orc m vs k ⟨fresh, hvs, can, rd, _⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, -⟩ := field_core P dataFn_6 rfl rfl 0 .ptr rfl fresh can rd orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld⟩⟩

/-- An integer that reads is a value of its type. -/
private theorem read_holds {m : Mem} {p : Value} {ty : IntTy} {n : Int} (h : m.read p (.int ty) = some (.int n)) :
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

private theorem u64_lt {m : Mem} {p : Value} {n : Nat} (h : m.read p u64 = some (.int n)) : n < 2 ^ 64 := by
  have := read_holds h
  simp [TbcCore.IntTy.holds] at this
  omega

theorem viewEmpty_correct (P : Program) : ∀ r p n, Triple P emptyFn_4 (ViewPre r p n) (ViewEmptyPost n) := by
  intro r p n orc m vs k ⟨fresh, hvs, can, _, rd⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  have blt : b < m.next := fresh.lt_of_canRead can
  have nlt : n < 2 ^ 64 := u64_lt rd
  have acc : emptyFn_4.accepts [.ptr b off t] = true := rfl
  let mE := (m.allocLocals emptyFn_4.locals [.ptr b off t]).1
  let fr := entry emptyFn_4 m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, `0` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, emptyFn_4]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64) rfl h1 rfl
  let m1 := (mE.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have n1 : m1.next = m.next + 4 := by simp [m1, nextE]
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have s11 : Slot m1 fr1 1 mE.next u64 := live_slot h1 rfl
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr b off t) := v0.live (by decide) (by omega) (by omega)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := s11.store (v := .int 0) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq (int_const 0) rfl) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by omega)
  -- `live 2`, `size_ == 0` into it.
  let fr2 := fr1.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr1, fr, emptyFn_4]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := bool) rfl h2 rfl
  let m3 := (m2.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have s23 : Slot m3 fr3 2 m2.next bool := live_slot h2 rfl
  have v03 : Val m3 fr3 0 (m.next + 0) .ptr (.ptr b off t) :=
    (v01.of_block_eq (o2 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v13 : Val m3 fr3 1 mE.next u64 (.int 0) := v12.next.live (by decide) (by omega) (by omega)
  have rd3 : m3.read (.ptr b (off + 8) t) u64 = some (.int n) := by
    rw [I3.keeps.read b _ t u64 blt id (by simp)]; exact rd
  obtain ⟨m3', op3, hl3, -, nx3, -, -⟩ := operand_field (k := 8) v03.loc v03.own v03.read
    (I3.keeps.can b off t blt id (by simp) can) rd3
  have I3' := I3.load hl3
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := (s23.of_load hl3).store (v := .int (if n = 0 then 1 else 0))
    (by split <;> rfl)
  have step4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt rfl (by simp)
      (exec_assign (rvalue_binop' (int_of_operand op3) (v13.of_load hl3).int (VecInt.eq_eval (b := 0) nlt (by decide))) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    I3'.local_ (fun b' lt => o4 b' (by omega)) (f4 I3'.fresh) a4 (by omega)
  have step5 : P.step orc { mem := m4, made := k, stack := [fr3.next], status := .running } =
      { mem := m4.release fr3.next, made := k, stack := [], status := .ret (some (.int (if n = 0 then 1 else 0))) } :=
    step_ret' rfl v24.next.operand
  have hrun : P.run orc (2 + 3) (emptyFn_4.call m [.ptr b off t] k) =
      { mem := m4.release fr3.next, made := k, stack := [], status := .ret (some (.int (if n = 0 then 1 else 0))) } := by
    rw [enter_call k acc, run_add, run_two, step1, step2, run_three, step3, step4, step5]
  refine ⟨_, .ret (some (.int (if n = 0 then 1 else 0))), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fr3.next) rfl
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

/-! ## `std::string_view`'s constructors -/

/-- A block below the frame keeps through `live`. -/
private theorem live_low {m : Mem} {b0 b : Nat} {a : Blk} (h1 : b ≠ b0) (h2 : b < m.next) :
    ((m.endBlock b0).alloc a).blocks b = m.blocks b := by
  rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ h1]

/-- The stores into the 16 bytes at `this`: `+0` and `+8`, inside them. -/
private theorem inside16 {rb ro : Nat} {rt : Tag} (j : Nat) (ty : MemTy) (h : j + ty.width ≤ 16) :
    ∀ pb poff pt qb qoff qt, Value.ptr rb ro rt = .ptr pb poff pt → Value.ptr rb (ro + j) rt = .ptr qb qoff qt →
      pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 16 := by
  intro pb poff pt qb qoff qt hp hq
  cases hp; cases hq
  exact ⟨rfl, by omega, by omega⟩

private theorem le_max {n : Nat} (h : n ≤ ptrdiffMax) :
    TbcCore.BinOp.eval .le ⟨64, false⟩ (n : Int) 9223372036854775807 = .ok 1 := by
  unfold ptrdiffMax at h
  have := VecInt.le_eval (a := n) (b := 9223372036854775807) (by omega) (by decide)
  rw [ite_eq_left (by omega)] at this
  exact this

theorem viewCtor_correct (P : Program) :
    ∀ r p n, Triple P basic_string_viewFn (ViewCtorPre r p n) (ViewCtorPost r p n) := by
  intro r p n orc m vs k ⟨fresh, hvs, w, fits, ap, nle⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have fit : ro + 16 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have nlt : n < 2 ^ 64 := by unfold ptrdiffMax at nle; omega
  have acc : basic_string_viewFn.accepts [.ptr rb ro rt, p, .int n] = true := by
    simp [Func.accepts, basic_string_viewFn, ap]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals basic_string_viewFn.locals [.ptr rb ro rt, p, .int n]).1
  let fr := entry basic_string_viewFn m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr p := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `__data_ = __s`.
  have bE : mE.blocks rb = m.blocks rb := enter_low rlt
  have wE : mE.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq bE w
  have off0 : mE.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := mE) (t := rt) 0 wE.alive (by rw [bE]; omega)
  obtain ⟨m1, hs1, w1, rd1, sz1, n1, o1⟩ := store_canWrite wE (ty := .ptr) (v := p) (by rw [bE]; simp [MemTy.width]; omega) ap
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v1.operand) (write_at v0.loc v0.own v0.read off0 hs1))
  have I1 : Inv rs (fun _ => False) m m1 fr.locals := I0.store hs1 (List.mem_singleton_self _)
    (inside16 0 .ptr (by decide)) ⟨_, _, _, rfl⟩
  have v01 : Val m1 fr.next 0 (m.next + 0) .ptr (.ptr rb ro rt) := (v0.of_block_eq (o1 _ (by omega))).next
  have v21 : Val m1 fr.next 2 (m.next + 2) u64 (.int n) := (v2.of_block_eq (o1 _ (by omega))).next
  -- `__size_ = __len`.
  have off8 : m1.offset (.ptr rb ro rt) ((8 : Nat) : Int) 1 = .ok (.ptr rb (ro + 8) rt) :=
    offset_in 8 w1.alive (by rw [sz1, bE]; omega)
  obtain ⟨m2, hs2, w2, rd2, sz2, n2, o2⟩ := store_canWrite (w1.move (ro + 8)) (ty := u64) (v := .int n)
    (by rw [sz1, bE]; simp [MemTy.width]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m2, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v21.operand) (write_at v01.loc v01.own v01.read off8 hs2))
  have I2 : Inv rs (fun _ => False) m m2 fr.locals := I1.store hs2 (List.mem_singleton_self _)
    (inside16 8 u64 (by decide)) ⟨_, _, _, rfl⟩
  have rp2 : m2.read (.ptr rb ro rt) .ptr = some p := by
    rw [read_store_disjoint hs2 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd1
  have v22 : Val m2 fr.next.next 2 (m.next + 2) u64 (.int n) := (v21.of_block_eq (o2 _ (by omega))).next
  -- `live 3`, `__len` into it.
  let f2 := fr.next.next
  have h3 : f2.locals[3]? = some (m.next + 3) := by simp [f2, fr, basic_string_viewFn]
  have st3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f2) (m := m2) (ty := u64) rfl h3 rfl
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  let f3 : Frame := { f2 with locals := f2.locals.set 3 m2.next }.next
  have e3 : m3.next = m.next + 8 := by simp only [m3, Mem.alloc_next, Mem.endBlock_next]; omega
  have I3 : Inv rs (fun _ => False) m m3 f3.locals := I2.live h3 _
  have v23 : Val m3 f3 2 (m.next + 2) u64 (.int n) := v22.live (by decide) (by omega) (by omega)
  have sl3 : Slot m3 f3 3 m2.next u64 := live_slot h3 rfl
  obtain ⟨m4, hw4, v34, o4, n4, f4', a4⟩ := sl3.store (v := .int n)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have st4 : P.step orc { mem := m3, made := k, stack := [f3], status := .running } =
      { mem := m4, made := k, stack := [f3.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v23.operand) hw4)
  have I4 : Inv rs (fun _ => False) m m4 f3.locals :=
    I3.local_ (fun b' lt => o4 b' (by omega)) (f4' I3.fresh) a4 (Nat.le_of_eq n4.symm)
  -- `live 4`, `PTRDIFF_MAX` into it.
  let f4 := f3.next
  have h4 : f4.locals[4]? = some (m.next + 4) := by simp [f4, f3, f2, fr, basic_string_viewFn]
  have st5 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f4) (m := m4) (ty := u64) rfl h4 rfl
  let m5 := (m4.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
  let f5 : Frame := { f4 with locals := f4.locals.set 4 m4.next }.next
  have e5 : m5.next = m.next + 9 := by simp only [m5, Mem.alloc_next, Mem.endBlock_next]; omega
  have I5 : Inv rs (fun _ => False) m m5 f5.locals := I4.live h4 _
  have v35 : Val m5 f5 3 m2.next u64 (.int n) := v34.next.live (by decide) (by omega) (by omega)
  have sl4 : Slot m5 f5 4 m4.next u64 := live_slot h4 rfl
  obtain ⟨m6, hw6, v46, o6, n6, f6', a6⟩ := sl4.store
    (v := .int 9223372036854775807) (by decide)
  have st6 : P.step orc { mem := m5, made := k, stack := [f5], status := .running } =
      { mem := m6, made := k, stack := [f5.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq (int_const _) (by decide)) hw6)
  have I6 : Inv rs (fun _ => False) m m6 f5.locals :=
    I5.local_ (fun b' lt => o6 b' (by omega)) (f6' I5.fresh) a6 (Nat.le_of_eq n6.symm)
  -- `live 5`, `__len <= PTRDIFF_MAX` into it.
  let f6 := f5.next
  have h5 : f6.locals[5]? = some (m.next + 5) := by simp [f6, f5, f4, f3, f2, fr, basic_string_viewFn]
  have st7 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f6) (m := m6) (ty := bool) rfl h5 rfl
  let m7 := (m6.endBlock (m.next + 5)).alloc (Blk.fresh .«local» bool.width)
  let f7 : Frame := { f6 with locals := f6.locals.set 5 m6.next }.next
  have e7 : m7.next = m.next + 10 := by simp only [m7, Mem.alloc_next, Mem.endBlock_next]; omega
  have I7 : Inv rs (fun _ => False) m m7 f7.locals := I6.live h5 _
  have v37 : Val m7 f7 3 m2.next u64 (.int n) :=
    (v35.of_block_eq (o6 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v47 : Val m7 f7 4 m4.next u64 (.int 9223372036854775807) := v46.next.live (by decide) (by omega) (by omega)
  have sl5 : Slot m7 f7 5 m6.next bool := live_slot h5 rfl
  obtain ⟨m8, hw8, v58, o8, n8, f8', a8⟩ := sl5.store (v := .int 1) rfl
  have st8 : P.step orc { mem := m7, made := k, stack := [f7], status := .running } =
      { mem := m8, made := k, stack := [f7.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' v37.int v47.int (le_max nle)) hw8)
  have I8 : Inv rs (fun _ => False) m m8 f7.locals :=
    I7.local_ (fun b' lt => o8 b' (by omega)) (f8' I7.fresh) a8 (Nat.le_of_eq n8.symm)
  -- `live 6`, its cast into it, and the branch to the return.
  let f8 := f7.next
  have h6 : f8.locals[6]? = some (m.next + 6) := by simp [f8, f7, f6, f5, f4, f3, f2, fr, basic_string_viewFn]
  have st9 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f8) (m := m8) (ty := .int ⟨64, true⟩) rfl h6 rfl
  let m9 := (m8.endBlock (m.next + 6)).alloc (Blk.fresh .«local» (MemTy.int ⟨64, true⟩).width)
  let f9 : Frame := { f8 with locals := f8.locals.set 6 m8.next }.next
  have e9 : m9.next = m.next + 11 := by simp only [m9, Mem.alloc_next, Mem.endBlock_next]; omega
  have I9 : Inv rs (fun _ => False) m m9 f9.locals := I8.live h6 _
  have v59 : Val m9 f9 5 m6.next bool (.int 1) := v58.next.live (by decide) (by omega) (by omega)
  have sl6 : Slot m9 f9 6 m8.next (.int ⟨64, true⟩) := live_slot h6 rfl
  obtain ⟨m10, hw10, v6a, o10, n10, f10', a10⟩ :=
    sl6.store (v := .int 1) rfl
  have st10 : P.step orc { mem := m9, made := k, stack := [f9], status := .running } =
      { mem := m10, made := k, stack := [f9.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq v59.int rfl) hw10)
  have I10 : Inv rs (fun _ => False) m m10 f9.locals :=
    I9.local_ (fun b' lt => o10 b' (by omega)) (f10' I9.fresh) a10 (Nat.le_of_eq n10.symm)
  have st11 : P.step orc { mem := m10, made := k, stack := [f9.next], status := .running } =
      { mem := m10, made := k, stack := [f9.next.jump 2], status := .running } :=
    step_branch' rfl v6a.next.int
  have st12 : P.step orc { mem := m10, made := k, stack := [f9.next.jump 2], status := .running } =
      { mem := m10.release (f9.next.jump 2), made := k, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : P.run orc (2 + (2 + (2 + (2 + (2 + 2))))) (basic_string_viewFn.call m [.ptr rb ro rt, p, .int n] k) =
      { mem := m10.release (f9.next.jump 2), made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_two, step1, step2, run_add, run_two, st3, st4, run_add, run_two, st5, st6,
      run_add, run_two, st7, st8, run_add, run_two, run_two, st9, st10, st11, st12]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I10.release (fr := f9.next.jump 2) rfl
  -- `this`'s block, from the second store on, changed only by the frame's locals.
  have bF : (m10.release (f9.next.jump 2)).blocks rb = m2.blocks rb := by
    rw [release_low (fr := f9.next.jump 2) I10.above rlt, o10 _ (by omega), live_low (by omega) (by omega),
      o8 _ (by omega), live_low (by omega) (by omega), o6 _ (by omega), live_low (by omega) (by omega),
      o4 _ (by omega), live_low (by omega) (by omega)]
  refine ⟨by rw [read_of_block_eq bF]; exact rp2, by rw [Value.shift, read_of_block_eq bF]; exact rd2,
    ⟨kF.single, canWrite_of_block_eq bF (w2.move ro), freshF, nextF, deadF⟩⟩

theorem viewNull_correct (P : Program) : ∀ r, Triple P basic_string_viewFn_2 (ViewNullPre r) (ViewNullPost r) := by
  intro r orc m vs k ⟨fresh, hvs, w, fits⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have fit : ro + 16 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have acc : basic_string_viewFn_2.accepts [.ptr rb ro rt] = true := rfl
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals basic_string_viewFn_2.locals [.ptr rb ro rt]).1
  let fr := entry basic_string_viewFn_2 m
  have nextE : mE.next = m.next + 2 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `__data_ = nullptr`.
  have bE : mE.blocks rb = m.blocks rb := enter_low rlt
  have wE : mE.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq bE w
  have off0 : mE.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := mE) (t := rt) 0 wE.alive (by rw [bE]; omega)
  obtain ⟨m1, hs1, w1, rd1, sz1, n1, o1⟩ := store_canWrite wE (ty := .ptr) (v := .null) (by rw [bE]; simp [MemTy.width]; omega) rfl
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use operand_null) (write_at v0.loc v0.own v0.read off0 hs1))
  have I1 : Inv rs (fun _ => False) m m1 fr.locals := I0.store hs1 (List.mem_singleton_self _)
    (inside16 0 .ptr (by decide)) ⟨_, _, _, rfl⟩
  have v01 : Val m1 fr.next 0 (m.next + 0) .ptr (.ptr rb ro rt) := (v0.of_block_eq (o1 _ (by omega))).next
  -- `live 1`, `0` into it.
  let f1 := fr.next
  have h1 : f1.locals[1]? = some (m.next + 1) := by simp [f1, fr, basic_string_viewFn_2]
  have step2 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f1) (m := m1) (ty := u64) rfl h1 rfl
  let m2 := (m1.endBlock (m.next + 1)).alloc (Blk.fresh .«local» u64.width)
  let f2 : Frame := { f1 with locals := f1.locals.set 1 m1.next }.next
  have e2 : m2.next = m.next + 3 := by simp only [m2, Mem.alloc_next, Mem.endBlock_next]; omega
  have I2 : Inv rs (fun _ => False) m m2 f2.locals := I1.live h1 _
  have v02 : Val m2 f2 0 (m.next + 0) .ptr (.ptr rb ro rt) := v01.live (by decide) (by omega) (by omega)
  have sl1 : Slot m2 f2 1 m1.next u64 := live_slot h1 rfl
  obtain ⟨m3, hw3, v13, o3, n3, f3', a3⟩ := sl1.store (v := .int 0) rfl
  have step3 : P.step orc { mem := m2, made := k, stack := [f2], status := .running } =
      { mem := m3, made := k, stack := [f2.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq (int_const 0) rfl) hw3)
  have I3 : Inv rs (fun _ => False) m m3 f2.locals :=
    I2.local_ (fun b' lt => o3 b' (by omega)) (f3' I2.fresh) a3 (Nat.le_of_eq n3.symm)
  have v03 : Val m3 f2.next 0 (m.next + 0) .ptr (.ptr rb ro rt) := (v02.of_block_eq (o3 _ (by omega))).next
  -- `__size_ = 0`.
  have b3 : m3.blocks rb = m1.blocks rb := by rw [o3 _ (by omega), live_low (by omega) (by omega)]
  have w3 : m3.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq b3 w1
  have off8 : m3.offset (.ptr rb ro rt) ((8 : Nat) : Int) 1 = .ok (.ptr rb (ro + 8) rt) :=
    offset_in 8 w3.alive (by rw [b3, sz1, bE]; omega)
  obtain ⟨m4, hs4, w4, rd4, -, n4, o4⟩ := store_canWrite (w3.move (ro + 8)) (ty := u64) (v := .int 0)
    (by rw [b3, sz1, bE]; simp [MemTy.width]; omega) rfl
  have step4 : P.step orc { mem := m3, made := k, stack := [f2.next], status := .running } =
      { mem := m4, made := k, stack := [f2.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v13.next.operand) (write_at v03.loc v03.own v03.read off8 hs4))
  have I4 : Inv rs (fun _ => False) m m4 f2.locals := I3.store hs4 (List.mem_singleton_self _)
    (inside16 8 u64 (by decide)) ⟨_, _, _, rfl⟩
  have rp4 : m4.read (.ptr rb ro rt) .ptr = some .null := by
    rw [read_store_disjoint hs4 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width]), read_of_block_eq b3]
    exact rd1
  have step5 : P.step orc { mem := m4, made := k, stack := [f2.next.next], status := .running } =
      { mem := m4.release f2.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : P.run orc (2 + 3) (basic_string_viewFn_2.call m [.ptr rb ro rt] k) =
      { mem := m4.release f2.next.next, made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_two, step1, step2, run_three, step3, step4, step5]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := f2.next.next) rfl
  have bF : (m4.release f2.next.next).blocks rb = m4.blocks rb := release_low (fr := f2.next.next) I4.above rlt
  exact ⟨by rw [read_of_block_eq bF]; exact rp4, by rw [Value.shift, read_of_block_eq bF]; exact rd4,
    ⟨kF.single, canWrite_of_block_eq bF (w4.move ro), freshF, nextF, deadF⟩⟩

/-! ## `std::span<char>`'s constructor -/

/-- The end of `span<char>(char*, size_t)`, from its block 3, where the hardened check passed: `true`
into local 4, then its cast into local 9 and the branch to the return. Below `m.next`, nothing changes. -/
private theorem span_tail (P : Program) (orc : Oracle) (k : Nat) {rs : List (Value × Nat)} {own : Nat → Prop}
    {m mX : Mem} (fr : Frame) (hf : fr.func = spanFn_5) (hb : fr.block = 3) (hi : fr.index = 0) {b4 b9 : Nat}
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
    step_stmt (by simp [hf, hb, hi, spanFn_5]) (by simp) (exec_assign rvalue_const hw1)
  have I1 : Inv rs own m m1 fr.locals := I.local_ (fun b' lt => o1 b' (by omega)) (f1 I.fresh) a1 (Nat.le_of_eq n1.symm)
  have st2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m1, made := k, stack := [fr.next.jump 5], status := .running } :=
    step_goto' (by simp [hf, hb, hi, spanFn_5])
  -- `live 9`, the cast into it, and the branch to block 2.
  let f2 := fr.next.jump 5
  have st3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f2) (m := m1) (ty := .int ⟨64, true⟩)
    (by simp [f2, hf, spanFn_5]) h9 (by simp [f2, hf, spanFn_5])
  let m3 := (m1.endBlock b9).alloc (Blk.fresh .«local» (MemTy.int ⟨64, true⟩).width)
  let f3 : Frame := { f2 with locals := f2.locals.set 9 m1.next }.next
  have I3 : Inv rs own m m3 f3.locals := I1.live h9 _
  have v43 : Val m3 f3 4 b4 bool (.int 1) := (v41.next.jump 5).live (by decide) ne (by omega)
  have sl9 : Slot m3 f3 9 m1.next (.int ⟨64, true⟩) := live_slot h9 (by simp [f2, hf, spanFn_5])
  obtain ⟨m4, hw4, v94, o4, n4, f4, a4⟩ := sl9.store (v := .int 1) rfl
  have st4 : P.step orc { mem := m3, made := k, stack := [f3], status := .running } =
      { mem := m4, made := k, stack := [f3.next], status := .running } :=
    step_stmt (by simp [f3, f2, hf, spanFn_5]) (by simp) (exec_assign (rvalue_cast_eq (ty := ⟨64, true⟩) v43.int rfl) hw4)
  have I4 : Inv rs own m m4 f3.locals :=
    I3.local_ (fun b' lt => o4 b' (by have := I.next; omega)) (f4 I3.fresh) a4
      (Nat.le_of_eq n4.symm)
  let fJ := f3.next.jump (if (1 : Int) = 0 then 1 else 2)
  have st5 : P.step orc { mem := m4, made := k, stack := [f3.next], status := .running } =
      { mem := m4, made := k, stack := [fJ], status := .running } :=
    step_branch' (by simp [f3, f2, hf, spanFn_5]) v94.next.int
  have st6 : P.step orc { mem := m4, made := k, stack := [fJ], status := .running } =
      { mem := m4.release fJ, made := k, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fJ, f3, f2, hf, spanFn_5])
  have hrun : P.run orc (3 + 3) { mem := mX, made := k, stack := [fr], status := .running } =
      { mem := m4.release fJ, made := k, stack := [], status := .ret none } := by
    rw [run_add, run_three, run_three, st1, st2, st3, st4, st5, st6]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fJ) rfl
  refine ⟨_, _, hrun, fun b lt => ?_, kF, freshF, deadF, nextF⟩
  rw [release_low (fr := fJ) I4.above lt, o4 b (by have := I.next; omega), live_low (by omega) (by omega),
    o1 b (by omega)]

theorem spanCtor_correct (P : Program) (found : P.find to_addressFn_3.name = some to_addressFn_3)
    (found_raw : P.find __to_addressFn_3.name = some __to_addressFn_3) :
    ∀ r p n, Triple P spanFn_5 (SpanCtorPre r p n) (SpanCtorPost r p n) := by
  intro r p n orc m vs k ⟨fresh, hvs, w, fits, nlt, hp⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have fit : ro + 16 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have ap : MemTy.ptr.admits p = true := by rcases hp with ⟨rfl, -⟩ | ⟨b, o, tg, rfl, -⟩ <;> rfl
  have acc : spanFn_5.accepts [.ptr rb ro rt, p, .int n] = true := by
    simp [Func.accepts, spanFn_5, ap]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals spanFn_5.locals [.ptr rb ro rt, p, .int n]).1
  let fr := entry spanFn_5 m
  have nextE : mE.next = m.next + 10 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr p := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 3`, `std::to_address(__first)` into it.
  have h3 : fr.locals[3]? = some (m.next + 3) := by simp [fr, spanFn_5]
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
    rw [live_low (by omega) (by omega), enter_low lt]
  have eval1 : m1.operands f1 [.copy (.var 1)] = .ok (m1, [p]) := by
    simp only [Mem.operands, v11.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨j2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := { mem := m1, made := k, stack := [f1], status := .running })
    (dest := some (.var 3)) (toAddress_correct P found_raw p) rfl rfl (by simp [f1, fr, spanFn_5, to_addressFn_3])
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
    step_resume_some (g := to_addressFn_3.name) (args := [.copy (.var 1)])
      (by simp [f1, fr, spanFn_5, to_addressFn_3]) hw3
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
    I3.store hs4 (List.mem_singleton_self _) (inside16 0 .ptr (by decide)) ⟨_, _, _, rfl⟩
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
    I4.store hs5 (List.mem_singleton_self _) (inside16 8 u64 (by decide)) ⟨_, _, _, rfl⟩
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
  have h4 : f4.locals[4]? = some (m.next + 4) := by simp [f4, f2, f1, fr, spanFn_5]
  have st5 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f4) (m := m5) (ty := bool) rfl h4 rfl
  let m6 := (m5.endBlock (m.next + 4)).alloc (Blk.fresh .«local» bool.width)
  let f6 : Frame := { f4 with locals := f4.locals.set 4 m5.next }.next
  have e6 : m6.next = m5.next + 1 := by simp only [m6, Mem.alloc_next, Mem.endBlock_next]
  have I6 : Inv rs (fun _ => False) m m6 f6.locals := I5.live h4 _
  have sl4 : Slot m6 f6 4 m5.next bool := live_slot h4 rfl
  have l6 : ∀ b, b < m.next → m6.blocks b = m5.blocks b := fun b lt => live_low (by omega) (by omega)
  have h5 : f6.locals[5]? = some (m.next + 5) := by simp [f6, f4, f2, f1, fr, spanFn_5]
  have st6 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f6) (m := m6) (ty := u64) rfl h5 rfl
  let m7 := (m6.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  let f7 : Frame := { f6 with locals := f6.locals.set 5 m6.next }.next
  have e7 : m7.next = m5.next + 2 := by simp only [m7, Mem.alloc_next, Mem.endBlock_next]; omega
  have I7 : Inv rs (fun _ => False) m m7 f7.locals := I6.live h5 _
  have sl5 : Slot m7 f7 5 m6.next u64 := live_slot h5 rfl
  have l7 : ∀ b, b < m.next → m7.blocks b = m5.blocks b := fun b lt => by
    rw [live_low (by omega) (by omega), l6 b lt]
  obtain ⟨m8, hw8, v58, o8, n8, f8', a8⟩ := sl5.store (v := .int 0) rfl
  have st7 : P.step orc { mem := m7, made := k2, stack := [f7], status := .running } =
      { mem := m8, made := k2, stack := [f7.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq (int_const 0) rfl) hw8)
  have I8 : Inv rs (fun _ => False) m m8 f7.locals :=
    I7.local_ (fun b' lt => o8 b' (by omega)) (f8' I7.fresh) a8 (Nat.le_of_eq n8.symm)
  have l8 : ∀ b, b < m.next → m8.blocks b = m5.blocks b := fun b lt => by rw [o8 b (by omega), l7 b lt]
  -- `live 6`, `__count == 0` into it, and the branch.
  let f8 := f7.next
  have h6 : f8.locals[6]? = some (m.next + 6) := by simp [f8, f7, f6, f4, f2, f1, fr, spanFn_5]
  have st8 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f8) (m := m8) (ty := bool) rfl h6 rfl
  let m9 := (m8.endBlock (m.next + 6)).alloc (Blk.fresh .«local» bool.width)
  let f9 : Frame := { f8 with locals := f8.locals.set 6 m8.next }.next
  have e9 : m9.next = m5.next + 3 := by simp only [m9, Mem.alloc_next, Mem.endBlock_next]; omega
  have I9 : Inv rs (fun _ => False) m m9 f9.locals := I8.live h6 _
  have sl6 : Slot m9 f9 6 m8.next bool := live_slot h6 rfl
  have l9 : ∀ b, b < m.next → m9.blocks b = m5.blocks b := fun b lt => by
    rw [live_low (by omega) (by omega), l8 b lt]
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
      (exec_assign (rvalue_binop' v29.int v59.int (VecInt.eq_eval (b := 0) nlt (by decide))) hw10)
  have I10 : Inv rs (fun _ => False) m m10 f9.locals :=
    I9.local_ (fun b' lt => o10 b' (by omega)) (f10' I9.fresh) a10 (Nat.le_of_eq n10.symm)
  have e10 : m10.next = m5.next + 3 := by omega
  have l10 : ∀ b, b < m.next → m10.blocks b = m5.blocks b := fun b lt => by rw [o10 b (by omega), l9 b lt]
  let f10 := f9.next
  have sl47 : Slot m7 f7 4 m5.next bool := sl4.live (by decide) (by omega) (by omega)
  have sl49 : Slot m9 f9 4 m5.next bool := (sl47.of_block_eq (o8 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have sl4' : Slot m10 f10 4 m5.next bool := (sl49.of_block_eq (o10 _ (by omega))).next
  have hrun0 : ∀ j, P.run orc (1 + (j2 + (1 + (2 + (2 + (2 + (1 + j))))))) (spanFn_5.call m [.ptr rb ro rt, p, .int n] k) =
      P.run orc j { mem := m10, made := k2, stack := [f10], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run_one, st1, run_add, hs2, run_add, run_one, stR, run_add, run_two, st3,
      st4, run_add, run_two, st5, st6, run_add, run_two, st7, st8, run_add, run_one, st9]
  -- Both ways end in `span_tail`; what it leaves is the postcondition.
  have finish : ∀ j M kk, P.run orc j (spanFn_5.call m [.ptr rb ro rt, p, .int n] k) =
      { mem := M, made := kk, stack := [], status := .ret none } → M.blocks rb = m5.blocks rb →
      KeepsOut m.next m M rs (fun _ => False) → M.Fresh → M.DeadFrom m.next → m.next ≤ M.next →
      ∃ j r, (P.run orc j (spanFn_5.call m [.ptr rb ro rt, p, .int n] k)).Ends r ∧
        SpanCtorPost (.ptr rb ro rt) p n m [.ptr rb ro rt, p, .int n] r
          (P.run orc j (spanFn_5.call m [.ptr rb ro rt, p, .int n] k)).mem := by
    intro j M kk hr bM kF freshF deadF nextF
    refine ⟨j, .ret none, by rw [hr]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hr]
    exact ⟨by rw [read_of_block_eq bM]; exact rp5, by rw [Value.shift, read_of_block_eq bM]; exact rd5,
      ⟨kF.single, canWrite_of_block_eq bM (w5.move ro), freshF, nextF, deadF⟩⟩
  have h9 : ∀ fr' : Frame, fr'.locals = f9.locals → fr'.locals[9]? = some (m.next + 9) := by
    intro fr' e; rw [e]; simp [f9, f8, f7, f6, f4, f2, f1, fr, spanFn_5]
  by_cases hn : n = 0
  · -- `__count == 0`: the check passes at once.
    have v6' : Val m10 f10 6 m8.next bool (.int 1) := by have := v6a.next; rwa [ite_eq_left hn] at this
    have st10 : P.step orc { mem := m10, made := k2, stack := [f10], status := .running } =
        { mem := m10, made := k2, stack := [f10.jump 3], status := .running } :=
      step_branch' rfl v6'.int
    obtain ⟨j, M, hrT, lowT, kF, freshF, deadF, nextF⟩ := span_tail P orc k2 (f10.jump 3) rfl rfl rfl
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
    have h7 : f11.locals[7]? = some (m.next + 7) := by simp [f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, spanFn_5]
    have st11 := step_live (P := P) (o := orc) (k := k2) (more := []) (fr := f11) (m := m10) (ty := .ptr) rfl h7 rfl
    let m11 := (m10.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f12 : Frame := { f11 with locals := f11.locals.set 7 m10.next }.next
    have e11 : m11.next = m5.next + 4 := by simp only [m11, Mem.alloc_next, Mem.endBlock_next]; omega
    have I11 : Inv rs (fun _ => False) m m11 f12.locals := I10.live h7 _
    have sl7 : Slot m11 f12 7 m10.next .ptr := live_slot h7 rfl
    have l11 : ∀ b, b < m.next → m11.blocks b = m5.blocks b := fun b lt => by
      rw [live_low (by omega) (by omega), l10 b lt]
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
      (dest := some (.var 7)) (toAddress_correct P found_raw (.ptr b o tg)) rfl rfl
      (by simp [f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, spanFn_5, to_addressFn_3])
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
      step_resume_some (g := to_addressFn_3.name) (args := [.copy (.var 1)])
        (by simp [f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, spanFn_5, to_addressFn_3]) hw13
    have I13 : Inv rs (fun _ => False) m m13 f12.locals :=
      I12.local_ (fun b' lt => o13 b' (by omega)) (f13' I12.fresh) a13 (Nat.le_of_eq n13.symm)
    have e13 : m5.next + 4 ≤ m13.next := by have := un12.next; omega
    have l13 : ∀ b, b < m.next → m13.blocks b = m5.blocks b := fun b lt => by
      rw [o13 b (by omega), un12.low b (by omega), l11 b lt]
    -- `live 8`, `to_address(__first) != nullptr` into it, and the branch.
    let f13 := f12.next
    have h8 : f13.locals[8]? = some (m.next + 8) := by
      simp [f13, f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, spanFn_5]
    have st13 := step_live (P := P) (o := orc) (k := k12) (more := []) (fr := f13) (m := m13) (ty := bool) rfl h8 rfl
    let m14 := (m13.endBlock (m.next + 8)).alloc (Blk.fresh .«local» bool.width)
    let f14 : Frame := { f13 with locals := f13.locals.set 8 m13.next }.next
    have e14 : m14.next = m13.next + 1 := by simp only [m14, Mem.alloc_next, Mem.endBlock_next]
    have I14 : Inv rs (fun _ => False) m m14 f14.locals := I13.live h8 _
    have sl8 : Slot m14 f14 8 m13.next bool := live_slot h8 rfl
    have l14 : ∀ b, b < m.next → m14.blocks b = m5.blocks b := fun b lt => by
      rw [live_low (by omega) (by omega), l13 b lt]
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
      simp [f14, f13, f12, f11, f10, f9, f8, f7, f6, f4, f2, f1, fr, spanFn_5]
    obtain ⟨j, M, hrT, lowT, kF, freshF, deadF, nextF⟩ := span_tail P orc k12 (f14.next.jump 3) rfl rfl rfl
      sl4b h9b (by omega) (by omega) I15
    refine finish (1 + (j2 + (1 + (2 + (2 + (2 + (1 + (1 + (1 + (j12 + (1 + (1 + (2 + j))))))))))))) M k12 ?_
      (by rw [lowT rb rlt, l15 rb rlt]) kF freshF deadF nextF
    rw [hrun0, run_add, run_one, st10, run_add, run_one, st11, run_add, hs12, run_add, run_one, stR2, run_add, run_one,
      st13, run_add, run_two, st14, st15, hrT]

/-- `telar::ds::spanOver<char>`, `noexcept`: the constructor's call, whose unwind would go to
`std::terminate`, which the constructor's triple rules out. -/
theorem spanOver_correct (P : Program) (found_span : P.find spanFn_5.name = some spanFn_5)
    (found : P.find to_addressFn_3.name = some to_addressFn_3)
    (found_raw : P.find __to_addressFn_3.name = some __to_addressFn_3) :
    ∀ r p n, Triple P spanOverFn_3 (SpanCtorPre r p n) (SpanCtorPost r p n) := by
  intro r p n orc m vs k ⟨fresh, hvs, w, fits, nlt, hp⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have ap : MemTy.ptr.admits p = true := by rcases hp with ⟨rfl, -⟩ | ⟨b, o, tg, rfl, -⟩ <;> rfl
  have acc : spanOverFn_3.accepts [.ptr rb ro rt, p, .int n] = true := by
    simp [Func.accepts, spanOverFn_3, ap]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let rs : List (Value × Nat) := [(.ptr rb ro rt, 16)]
  let mE := (m.allocLocals spanOverFn_3.locals [.ptr rb ro rt, p, .int n]).1
  let fr := entry spanOverFn_3 m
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
    (dest := none) (spanCtor_correct P found found_raw (.ptr rb ro rt) p n) rfl rfl
    (by simp [fr, spanOverFn_3, spanFn_5]) eval found_span pre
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
    step_resume (g := spanFn_5.name) (args := [.copy (.var 0), .copy (.var 1), .copy (.var 2)])
      (by simp [fr, spanOverFn_3, spanFn_5])
  have stE : P.step orc { mem := m1, made := k1, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have hrun : P.run orc (j1 + 2) (spanOverFn_3.call m [.ptr rb ro rt, p, .int n] k) =
      { mem := m1.release fr.next, made := k1, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, hs1, run_two, stR, stE]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  obtain ⟨kF, freshF, deadF, nextF⟩ := I1.release (fr := fr.next) rfl
  have bF : (m1.release fr.next).blocks rb = m1.blocks rb := release_low (fr := fr.next) I1.above rlt
  exact ⟨by rw [read_of_block_eq bF]; exact rp1, by rw [Value.shift, read_of_block_eq bF]; exact rn1,
    ⟨kF.single, canWrite_of_block_eq bF W.write, freshF, nextF, deadF⟩⟩

/-! ## `std::span<char>::operator[]` -/

theorem spanIndex_correct (P : Program) (found : P.find sizeFn_5.name = some sizeFn_5) :
    ∀ r b o tg n i, Triple P operator__Fn_3 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i) := by
  intro r b o tg n i orc m vs k ⟨fresh, hvs, ilt, can, rp, rn, alb, fitb⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have nlt : n < 2 ^ 64 := u64_lt rn
  have acc : operator__Fn_3.accepts [.ptr rb ro rt, .int i] = true := by
    simp [Func.accepts, operator__Fn_3, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals operator__Fn_3.locals [.ptr rb ro rt, .int i]).1
  let fr := entry operator__Fn_3 m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int i) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `__idx` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, operator__Fn_3]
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
  have h3 : f2.locals[3]? = some (m.next + 3) := by simp [f2, f1, fr, operator__Fn_3]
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
    rw [live_low (by omega) (by omega), o2 b' (by omega), live_low (by omega) (by omega), enter_low lt]
  have eval3 : m3.operands f3 [.copy (.var 0)] = .ok (m3, [.ptr rb ro rt]) := by
    simp only [Mem.operands, v03.operand, Res.ok_bind, Res.pure_eq]
  have pre3 : SpanSizePre (.ptr rb ro rt) n m3 [.ptr rb ro rt] :=
    ⟨I3.fresh, rfl, canRead_of_block_eq (l3 rb rlt) can, by rw [Value.shift, read_of_block_eq (l3 rb rlt)]; exact rn⟩
  obtain ⟨j4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := k, stack := [f3], status := .running })
    (dest := some (.var 3)) (spanSize_shape P (.ptr rb ro rt) n) rfl rfl
    (by simp [f3, f2, f1, fr, operator__Fn_3, sizeFn_5]) eval3 found pre3
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w4 =>
  obtain ⟨e4, ld4, sh4⟩ := hp4
  subst w4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have k4o : KeepsOut m3.next m3 m4 [] (fun _ => False) := KeepsOut.of_loads ld4 (Nat.le_refl _)
  have I4 : Inv [] (fun _ => False) m m4 f3.locals := I3.call k4o ld4.gone ld4.fresh ld4.next
  obtain ⟨m5, hw5, v35, o5, n5, f5', a5⟩ := (sl3.of_keepsOut k4o (by omega) id).store (v := .int n)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have stR : P.step orc { mem := m4, made := k4, stack := [f3], status := .ret (some (.int n)) } =
      { mem := m5, made := k4, stack := [f3.next], status := .running } :=
    step_resume_some (g := sizeFn_5.name) (args := [.copy (.var 0)])
      (by simp [f3, f2, f1, fr, operator__Fn_3, sizeFn_5]) hw5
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
  have shb : ((m5.blocks b).alive = true) ∧ o + n ≤ (m5.blocks b).size := by
    rw [o5 b (by omega), (sh4 b (by omega)).1, (sh4 b (by omega)).2, l3 b blt]; exact ⟨alb, fitb⟩
  -- `live 4`, `__idx < size()` into it.
  let f5 := f3.next
  have h4 : f5.locals[4]? = some (m.next + 4) := by simp [f5, f3, f2, f1, fr, operator__Fn_3]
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
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' v26.int v36.int (VecInt.lt_eval ilt nlt)) hw7)
  have I7 : Inv [] (fun _ => False) m m7 f6.locals :=
    I6.local_ (fun b' lt => o7 b' (by omega)) (f7' I6.fresh) a7 (Nat.le_of_eq n7.symm)
  -- `live 5`, its cast into it, and the branch.
  let f7 := f6.next
  have h5 : f7.locals[5]? = some (m.next + 5) := by simp [f7, f6, f5, f3, f2, f1, fr, operator__Fn_3]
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
    rw [o9 b' (by omega), live_low (by omega) (by omega), o7 b' (by omega), live_low (by omega) (by omega)]
  have hrun0 : ∀ j, P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + j)))))))
      (operator__Fn_3.call m [.ptr rb ro rt, .int i] k) =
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
    have h6 : f9.locals[6]? = some (m.next + 6) := by simp [f9, f8, f7, f6, f5, f3, f2, f1, fr, operator__Fn_3]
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
    obtain ⟨m10', op10, hl10, -, nx10, -, -⟩ := operand_field (k := 0) v010.loc v010.own v010.read
      (I10.keeps.can rb ro rt rlt id (by simp) can) rd10
    have b10 : (m10'.blocks b).alive = true ∧ o + i ≤ (m10'.blocks b).size := by
      rw [(load_shape hl10 b).1, (load_shape hl10 b).2, live_low (by omega) (by omega), l9 b blt]
      exact ⟨shb.1, by have := shb.2; omega⟩
    have off10 : m10'.offset (.ptr b o tg) (i : Int) 1 = .ok (.ptr b (o + i) tg) := offset_in i b10.1 b10.2
    obtain ⟨m11, hw11, v611, o11, n11, f11', a11⟩ := (sl6.of_load hl10).store (v := .ptr b (o + i) tg) rfl
    have st11 : P.step orc { mem := m10, made := k4, stack := [f10], status := .running } =
        { mem := m11, made := k4, stack := [f10.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset' op10 (v110.of_load hl10).int off10) hw11)
    have I11 : Inv [] (fun _ => False) m m11 f10.locals :=
      (I10.load hl10).local_ (fun b' lt => o11 b' (by omega)) (f11' (I10.load hl10).fresh) a11
        (Nat.le_of_eq n11.symm)
    have st12 : P.step orc { mem := m11, made := k4, stack := [f10.next], status := .running } =
        { mem := m11.release f10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + i) tg)) } :=
      step_ret' rfl v611.next.operand
    have hrun : P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + (2 + 2))))))))
        (operator__Fn_3.call m [.ptr rb ro rt, .int i] k) =
        { mem := m11.release f10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + i) tg)) } := by
      rw [hrun0, run_add, run_two, run_two, st9, st10, st11, st12]
    refine ⟨_, .ret (some (.ptr b (o + i) tg)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I11.release (fr := f10.next) rfl
    exact ⟨hlt, rfl, Loads.of_all kF.all freshF nextF deadF⟩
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
        (operator__Fn_3.call m [.ptr rb ro rt, .int i] k) =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .trap } := by
      rw [hrun0, run_two, st9, st10]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I9.keeps.all⟩

end TbcHeap.Lowered.StringInt
