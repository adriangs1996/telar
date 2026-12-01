import TbcHeap.StringSpec

/-!
# The leaf functions `ds::String` calls, over fixed-size spans and `Array<char, 24>`

`std::span<T, 24>`'s constructor from an array, `size()` and `operator[]`, `Array<char, 24>`'s `view()`,
`viewMut()`, `operator[]`, `atMut()` and `data()`, and `std::data` of an array, as
`TbcHeap/Lowered/DsInt.lean` holds them, against the triples of `TbcHeap/StringSpec.lean`.
-/

namespace TbcHeap.Lowered.StringInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)

attribute [local simp] Frame.stmt? Frame.term? Frame.next Frame.jump entry List.range'

/-! ## `size()` of a `std::span<T, 24>` -/

private theorem size24_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1)
    (hb : f.blocks = sizeFn_9.blocks) (r : Value) : Triple P f (ThisPre r) Size24Post := by
  intro orc m vs k ⟨fresh, hvs, ar⟩
  subst hvs
  have acc : f.accepts [r] = true := by simp [Func.accepts, hl, hp, ar]
  have hrun : P.run orc 1 (f.call m [r] k) =
      { mem := (m.allocLocals f.locals [r]).1.release (entry f m), made := k, stack := [],
        status := .ret (some (.int 24)) } := by
    rw [enter_call k acc, run_one]
    exact step_ret' (by simp [hb, sizeFn_9]) (operand_const 24)
  refine ⟨1, .ret (some (.int 24)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

theorem size24Const_correct (P : Program) (r : Value) : Triple P sizeFn_9 (ThisPre r) Size24Post :=
  size24_core P sizeFn_9 rfl rfl rfl r

theorem size24_correct (P : Program) (r : Value) : Triple P sizeFn_8 (ThisPre r) Size24Post :=
  size24_core P sizeFn_8 rfl rfl rfl r

/-! ## `std::data<const char, 24>` -/

theorem stdData_correct (P : Program) (q : Value) : Triple P dataFn_8 (IdPre q) (IdPost q) := by
  intro orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : dataFn_8.accepts [q] = true := by simp [Func.accepts, dataFn_8, aq]
  have v0 : Val (m.allocLocals dataFn_8.locals [q]).1 (entry dataFn_8 m) 0 (m.next + 0) .ptr q := enter_param rfl rfl
  have hrun : P.run orc 1 (dataFn_8.call m [q] k) =
      { mem := (m.allocLocals dataFn_8.locals [q]).1.release (entry dataFn_8 m), made := k, stack := [],
        status := .ret (some q) } := by
    rw [enter_call k acc, run_one]; exact step_ret rfl rfl rfl v0.operand
  refine ⟨1, .ret (some q), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  exact ⟨rfl, Untouched.release (fun b lt => enter_low lt) (enter_fresh fresh) (by rw [enter_next]; omega)
    (enter_confined fresh) enter_above⟩

/-! ## A triple's weaker postcondition -/

private theorem triple_post {P : Program} {f : Func} {pre : Mem → List Value → Prop}
    {post post' : Mem → List Value → Outcome → Mem → Prop} (h : Triple P f pre post)
    (w : ∀ m vs r m', post m vs r m' → post' m vs r m') : Triple P f pre post' := fun o m vs k hp =>
  let ⟨n, r, e, q⟩ := h o m vs k hp
  ⟨n, r, e, w _ _ _ _ q⟩

/-- A block alive in a fresh memory is below `next`. -/
private theorem lt_of_alive {m : Mem} (fresh : m.Fresh) {b : Nat} (al : (m.blocks b).alive = true) : b < m.next :=
  Nat.lt_of_not_le fun le => by rw [fresh _ le] at al; cases al

/-- Below `m.next`, every block but `r`'s as it was: what a call that writes or loads only through `r`
leaves. -/
private def Only (r : Value) (m m' : Mem) : Prop :=
  ∀ rb ro rt, r = .ptr rb ro rt → ∀ b, b < m.next → b ≠ rb → m'.blocks b = m.blocks b

/-- `Slot8Post`, and only the slot's block changed. -/
private def Slot8Post' (r a : Value) (m : Mem) (vs : List Value) (o : Outcome) (m' : Mem) : Prop :=
  Slot8Post r a m vs o m' ∧ Only r m m'

/-! ## `std::span<T, 24>(T (&)[24])` -/

private theorem slot_core (P : Program) (f : Func) (hl : f.locals = [.val .ptr, .val .ptr]) (hp : f.params = 2)
    (hb : f.blocks = spanFn_9.blocks) (r a : Value) : Triple P f (Slot8Pre r a) (Slot8Post' r a) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, b, o, tg, ha, al, sz⟩
  subst hvs ha
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have acc : f.accepts [.ptr rb ro rt, .ptr b o tg] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals f.locals [.ptr rb ro rt, .ptr b o tg]).1
  let fr := entry f m
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr rb ro rt) := enter_param (by rw [hl]; rfl) rfl
  have v1 : Val mE fr 1 (N + 1) .ptr (.ptr b o tg) := enter_param (by rw [hl]; rfl) rfl
  have bE : mE.blocks rb = m.blocks rb := enter_low rlt
  have wE : mE.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq bE w
  have fitsE : ro + MemTy.ptr.width ≤ (mE.blocks rb).size := by rw [bE]; exact fits rb ro rt rfl
  have off0 : mE.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := mE) (t := rt) 0 wE.alive (by simp [MemTy.width] at fitsE; omega)
  obtain ⟨m1, hs1, w1, rd1, -, n1, o1⟩ := store_canWrite wE (ty := .ptr) (v := .ptr b o tg) fitsE rfl
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt (by simp [fr, hb, spanFn_9]) (by simp)
      (exec_assign (rvalue_use v1.operand) (write_at v0.loc v0.own v0.read off0 hs1))
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr, hb, spanFn_9])
  have hrun : P.run orc 2 (f.call m [.ptr rb ro rt, .ptr b o tg] k) =
      { mem := m1.release fr.next, made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_two, step1, step2]
  refine ⟨2, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have above : ∀ b' ∈ fr.next.locals, N ≤ b' := enter_above
  have rel : ∀ b', b' < N → (m1.release fr.next).blocks b' = m1.blocks b' := fun b' lt => release_low above lt
  have fresh1 : m1.Fresh := (enter_fresh fresh).store hs1
  refine ⟨⟨by rw [read_of_block_eq (rel rb rlt)]; exact rd1, ⟨?_, canWrite_of_block_eq (rel rb rlt) w1,
    fresh1.release _, by rw [Mem.release_next, n1, enter_next]; omega, ?_⟩⟩, ?_⟩
  · exact ((Keeps.of_blocks fun b' lt => enter_low lt).trans (Keeps.of_store hs1
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by simp [MemTy.width]⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_blocks rel)
  · refine Confined.release (Confined.of_fresh fresh1 fun b' le lt => ?_)
    rw [n1, enter_next, hl] at lt
    simp only [List.length_cons, List.length_nil] at lt
    simp [fr, hl]
    omega
  · intro rb' ro' rt' e b' lt ne
    cases e
    rw [rel b' lt, o1 b' ne]
    exact enter_low lt

theorem spanConstArr_correct (P : Program) (r a : Value) : Triple P spanFn_9 (Slot8Pre r a) (Slot8Post r a) :=
  triple_post (slot_core P spanFn_9 rfl rfl rfl r a) fun _ _ _ _ h => h.1

theorem spanArr_correct (P : Program) (r a : Value) : Triple P spanFn_6 (Slot8Pre r a) (Slot8Post r a) :=
  triple_post (slot_core P spanFn_6 rfl rfl rfl r a) fun _ _ _ _ h => h.1

/-! ## `Array<char, 24>::view()` and `viewMut()` -/

private theorem view_core (P : Program) (f g : Func) (hl : f.locals = [.val .ptr, .val .ptr, .val .ptr])
    (hp : f.params = 2)
    (hb : f.blocks = [{ stmts := [.live 2, .assign (.var 2) (.offset (.copy (.var 1)) (.const 0) 1),
      .call none g.name [(.copy (.var 0)), (.copy (.var 2))]], term := .ret none, unwind := none }])
    (found : P.find g.name = some g) (spec : ∀ r a, Triple P g (Slot8Pre r a) (Slot8Post' r a)) (r a : Value) :
    Triple P f (Slot8Pre r a) (Slot8Post' r a) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, b, o, tg, ha, al, sz⟩
  subst hvs ha
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have blt : b < m.next := lt_of_alive fresh al
  have acc : f.accepts [.ptr rb ro rt, .ptr b o tg] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals f.locals [.ptr rb ro rt, .ptr b o tg]).1
  let fr := entry f m
  have nextE : mE.next = N + 3 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr rb ro rt) := enter_param (by rw [hl]; rfl) rfl
  have v1 : Val mE fr 1 (N + 1) .ptr (.ptr b o tg) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [(.ptr rb ro rt, 8)] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, and `&this->array_[0]` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, hl]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := .ptr)
    (by simp [fr, hb]) h2 (by simp [fr, hl])
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [(.ptr rb ro rt, 8)] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have s21 : Slot m1 fr1 2 mE.next .ptr := live_slot h2 (by simp [fr, hl])
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr rb ro rt) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) .ptr (.ptr b o tg) := v1.live (by decide) (by omega) (by omega)
  have n1 : m1.next = N + 4 := by simp [m1, nextE]
  have e1 : ∀ b', b' < N → m1.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact enter_low lt
  have off0 : m1.offset (.ptr b o tg) (0 : Int) 1 = .ok (.ptr b o tg) := by
    simpa using offset_in (m := m1) (t := tg) 0 (by rw [e1 b blt]; exact al) (by rw [e1 b blt]; omega)
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := s21.store (v := .ptr b o tg) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, hb]) (by simp)
      (exec_assign (rvalue_offset v11.loc v11.own v11.read off0) hw2)
  have I2 : Inv [(.ptr rb ro rt, 8)] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by omega)
  have e2 : ∀ b', b' < N → m2.blocks b' = m.blocks b' := fun b' lt => by rw [o2 b' (by omega)]; exact e1 b' lt
  -- The span's constructor.
  have v02 : Val m2 fr1.next 0 (N + 0) .ptr (.ptr rb ro rt) := (v01.of_block_eq (o2 _ (by omega))).next
  have eval3 : m2.operands fr1.next [.copy (.var 0), .copy (.var 2)] =
      .ok (m2, [.ptr rb ro rt, .ptr b o tg]) := by
    simp only [Mem.operands, v02.operand, v22.next.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc)
    (s := { mem := m2, made := k, stack := [fr1.next], status := .running })
    (dest := none) (spec (.ptr rb ro rt) (.ptr b o tg)) rfl rfl (by simp [fr1, fr, hb]) eval3 found
    ⟨I2.fresh, rfl, canWrite_of_block_eq (e2 rb rlt) w,
     fun _ _ _ e => by cases e; rw [e2 rb rlt]; exact fits _ _ _ rfl,
     b, o, tg, rfl, by rw [e2 b blt]; exact al, by rw [e2 b blt]; exact sz⟩
  cases r3 with
  | trap => exact hp3.1.elim
  | unwind _ => exact hp3.1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.1.elim
  | none =>
  obtain ⟨⟨rd3, wr3⟩, only3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have stepR : P.step orc { mem := m3, made := k3, stack := [fr1.next], status := .ret none } =
      { mem := m3, made := k3, stack := [fr1.next.next], status := .running } :=
    step_resume (g := g.name) (args := [.copy (.var 0), .copy (.var 2)]) (by simp [fr1, fr, hb])
  have stepE : P.step orc { mem := m3, made := k3, stack := [fr1.next.next], status := .running } =
      { mem := m3.release fr1.next.next, made := k3, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr1, fr, hb])
  have hrun : P.run orc (2 + (n3 + 2)) (f.call m [.ptr rb ro rt, .ptr b o tg] k) =
      { mem := m3.release fr1.next.next, made := k3, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_add, run_two, step1, step2, run_add, hs3, run_two, stepR, stepE]
  refine ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have I3 : Inv [(.ptr rb ro rt, 8)] (fun _ => False) m m3 fr1.locals :=
    I2.call (KeepsOut.of_keeps wr3.keeps ⟨8, by simp, Nat.le_refl _⟩) wr3.dead wr3.fresh wr3.next
  obtain ⟨kF, freshF, deadF, nextF⟩ := I3.release (fr := fr1.next.next) rfl
  have rel : ∀ b', b' < N → (m3.release fr1.next.next).blocks b' = m3.blocks b' :=
    fun b' lt => release_low I3.above lt
  refine ⟨⟨by rw [read_of_block_eq (rel rb rlt)]; exact rd3, ⟨kF.single, canWrite_of_block_eq (rel rb rlt) wr3.write,
    freshF, nextF, deadF⟩⟩, ?_⟩
  intro rb' ro' rt' e b' lt ne
  cases e
  rw [rel b' lt, only3 _ _ _ rfl b' (by omega) ne]
  exact e2 b' lt

private theorem arrView' (P : Program) (found : P.find spanFn_9.name = some spanFn_9) (r a : Value) :
    Triple P viewFn_3 (Slot8Pre r a) (Slot8Post' r a) :=
  view_core P viewFn_3 spanFn_9 rfl rfl rfl found (slot_core P spanFn_9 rfl rfl rfl) r a

private theorem arrViewMut' (P : Program) (found : P.find spanFn_6.name = some spanFn_6) (r a : Value) :
    Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post' r a) :=
  view_core P viewMutFn_3 spanFn_6 rfl rfl rfl found (slot_core P spanFn_6 rfl rfl rfl) r a

theorem arrView_correct (P : Program) (found : P.find spanFn_9.name = some spanFn_9) (r a : Value) :
    Triple P viewFn_3 (Slot8Pre r a) (Slot8Post r a) :=
  triple_post (arrView' P found r a) fun _ _ _ _ h => h.1

theorem arrViewMut_correct (P : Program) (found : P.find spanFn_6.name = some spanFn_6) (r a : Value) :
    Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a) :=
  triple_post (arrViewMut' P found r a) fun _ _ _ _ h => h.1

/-! ## `Array<char, 24>::data() const` -/

theorem arrData_correct (P : Program) (found : P.find dataFn_8.name = some dataFn_8) (a : Value) :
    Triple P dataFn_4 (ArrDataPre a) (ArrDataPost a) := by
  intro orc m vs k ⟨fresh, hvs, b, o, tg, ha, al, sz⟩
  subst hvs ha
  have blt : b < m.next := lt_of_alive fresh al
  have acc : dataFn_4.accepts [.ptr b o tg] = true := by simp [Func.accepts, dataFn_4, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals dataFn_4.locals [.ptr b o tg]).1
  let fr := entry dataFn_4 m
  have nextE : mE.next = N + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b o tg) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 1`, and `&array_[0]` into it.
  have h1 : fr.locals[1]? = some (m.next + 1) := by simp [fr, dataFn_4]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := .ptr)
    (by simp [fr, dataFn_4]) h1 (by simp [fr, dataFn_4])
  let m1 := (mE.endBlock (N + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h1 _
  have s11 : Slot m1 fr1 1 mE.next .ptr := live_slot h1 (by simp [fr, dataFn_4])
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr b o tg) := v0.live (by decide) (by omega) (by omega)
  have n1 : m1.next = N + 4 := by simp [m1, nextE]
  have e1 : ∀ b', b' < N → m1.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact enter_low lt
  have off0 : m1.offset (.ptr b o tg) (0 : Int) 1 = .ok (.ptr b o tg) := by
    simpa using offset_in (m := m1) (t := tg) 0 (by rw [e1 b blt]; exact al) (by rw [e1 b blt]; omega)
  obtain ⟨m2, hw2, v12, o2, n2, f2, a2⟩ := s11.store (v := .ptr b o tg) rfl
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, dataFn_4]) (by simp)
      (exec_assign (rvalue_offset v01.loc v01.own v01.read off0) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by omega)
  have e2 : ∀ b', b' < N → m2.blocks b' = m.blocks b' := fun b' lt => by rw [o2 b' (by omega)]; exact e1 b' lt
  -- `live 2`.
  let fr2 := fr1.next
  have h2 : fr2.locals[2]? = some (m.next + 2) := by simp [fr2, fr1, fr, dataFn_4]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := .ptr)
    (by simp [fr2, fr1, fr, dataFn_4]) h2 (by simp [fr2, fr1, fr, dataFn_4])
  let m3 := (m2.endBlock (N + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h2 _
  have s23 : Slot m3 fr3 2 m2.next .ptr := live_slot h2 (by simp [fr2, fr1, fr, dataFn_4])
  have v13 : Val m3 fr3 1 mE.next .ptr (.ptr b o tg) := v12.next.live (by decide) (by omega) (by omega)
  have e3 : ∀ b', b' < N → m3.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e2 b' lt
  -- `std::data(array_)` into it.
  have eval4 : m3.operands fr3 [.copy (.var 1)] = .ok (m3, [.ptr b o tg]) := by
    simp only [Mem.operands, v13.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc)
    (s := { mem := m3, made := k, stack := [fr3], status := .running })
    (dest := some (.var 2)) (stdData_correct P (.ptr b o tg)) rfl rfl
    (by simp [fr3, fr2, fr1, fr, dataFn_4, dataFn_8]) eval4 found ⟨I3.fresh, rfl, rfl⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w =>
  obtain ⟨rfl, un4⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have n3 : m3.next = N + 5 := by simp [m3, n2, n1]
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    I3.call (KeepsOut.of_eq fun b' lt => un4.low b' lt) un4.gone un4.fresh un4.next
  obtain ⟨m5, hw5, v25, o5, n5, f5, a5⟩ :=
    (s23.of_block_eq (un4.low _ (by rw [n3, n2, n1]; omega))).store (v := .ptr b o tg) rfl
  have stepR : P.step orc { mem := m4, made := k4, stack := [fr3], status := .ret (some (.ptr b o tg)) } =
      { mem := m5, made := k4, stack := [fr3.next], status := .running } :=
    step_resume_some (g := dataFn_8.name) (args := [.copy (.var 1)])
      (by simp [fr3, fr2, fr1, fr, dataFn_4, dataFn_8]) hw5
  have I5 : Inv [] (fun _ => False) m m5 fr3.locals :=
    I4.local_ (fun b' lt => o5 b' (by rw [n2, n1]; omega)) (f5 I4.fresh) a5 (by omega)
  have stepE : P.step orc { mem := m5, made := k4, stack := [fr3.next], status := .running } =
      { mem := m5.release fr3.next, made := k4, stack := [], status := .ret (some (.ptr b o tg)) } :=
    step_ret' (by simp [fr3, fr2, fr1, fr, dataFn_4]) v25.next.operand
  have hrun : P.run orc (3 + (n4 + 2)) (dataFn_4.call m [.ptr b o tg] k) =
      { mem := m5.release fr3.next, made := k4, stack := [], status := .ret (some (.ptr b o tg)) } := by
    rw [enter_call k acc, run_add, run_three, step1, step2, step3, run_add, hs4, run_two, stepR, stepE]
  refine ⟨_, .ret (some (.ptr b o tg)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  refine ⟨rfl, Untouched.release (fun b' lt => ?_) I5.fresh I5.next I5.conf I5.above⟩
  rw [o5 b' (by rw [n2, n1]; omega), un4.low b' (by rw [n3]; omega)]
  exact e3 b' lt

/-! ## `operator[]` of a `std::span<T, 24>` -/

/-- A load keeps every block's size. -/
private theorem size_load {m m' : Mem} {q : Value} {ty : MemTy} {w : Value} (h : m.load q ty = .ok (m', w))
    (b : Nat) : (m'.blocks b).size = (m.blocks b).size := by
  unfold Mem.load at h
  obtain ⟨⟨b1, off1, t1⟩, -, h⟩ := bind_ok h
  obtain ⟨a', ha, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  have same := Blk.access_same (ofOption_ok ha)
  by_cases e : b = b1
  · subst e; simp [← same.2.1]
  · rw [Mem.set_other _ _ e]

/-- `Index24Post`, and on a return only `this`'s block changed. -/
private def Index24Post' (r : Value) (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some p), m' => i < 24 ∧ p = .ptr b (o + i) tg ∧ Loads m m' ∧ Only r m m'
  | .trap, m' => 24 ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

set_option maxHeartbeats 800000 in
private theorem index24_core (P : Program) (f g : Func) (msg : String)
    (hl : f.locals = [.val .ptr, .val u64, .val u64, .val u64, .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩),
      .val .ptr])
    (hp : f.params = 2)
    (hb : f.blocks =
      [ { stmts := [.live 2, .assign (.var 2) (.use (.copy (.var 1))), .live 3,
            .call (some (.var 3)) g.name [(.copy (.var 0))], .live 4,
            .assign (.var 4) (.binop .lt ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 3))), .live 5,
            .assign (.var 5) (.cast ⟨64, true⟩ (.copy (.var 4)))],
          term := .branch (.copy (.var 5)) 2 1, unwind := none },
        { stmts := [], term := .trap msg, unwind := none },
        { stmts := [.live 6, .assign (.var 6) (.offset (.copy (.«at» 0 0 .ptr)) (.copy (.var 1)) 1)],
          term := .ret (some (.copy (.var 6))), unwind := none } ])
    (found : P.find g.name = some g) (spec : ∀ r, Triple P g (ThisPre r) Size24Post)
    (r : Value) (b o : Nat) (tg : Tag) (i : Nat) :
    Triple P f (Index24Pre r b o tg i) (Index24Post' r b o tg i) := by
  intro orc m vs k ⟨fresh, hvs, ilt, cr, rd, al, sz⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := cr.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead cr
  have blt : b < m.next := lt_of_alive fresh al
  have acc : f.accepts [.ptr rb ro rt, .int i] = true := by
    simp [Func.accepts, hl, hp, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals f.locals [.ptr rb ro rt, .int i]).1
  let fr := entry f m
  have nextE : mE.next = N + 7 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr rb ro rt) := enter_param (by rw [hl]; rfl) rfl
  have v1 : Val mE fr 1 (N + 1) u64 (.int i) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `index` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, hl]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64)
    (by simp [fr, hb]) h2 (by simp [fr, hl])
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» u64.width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have s21 : Slot m1 fr1 2 mE.next u64 := live_slot h2 (by simp [fr, hl])
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr rb ro rt) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) u64 (.int i) := v1.live (by decide) (by omega) (by omega)
  have n1 : m1.next = N + 8 := by simp [m1, nextE]
  have e1 : ∀ b', b' < N → m1.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact enter_low lt
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ :=
    s21.store (v := .int i) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, hb]) (by simp) (exec_assign (rvalue_use v11.operand) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by omega)
  have e2 : ∀ b', b' < N → m2.blocks b' = m.blocks b' := fun b' lt => by rw [o2 b' (by omega)]; exact e1 b' lt
  have v02 : Val m2 fr1.next 0 (N + 0) .ptr (.ptr rb ro rt) := (v01.of_block_eq (o2 _ (by omega))).next
  have v12 : Val m2 fr1.next 1 (N + 1) u64 (.int i) := (v11.of_block_eq (o2 _ (by omega))).next
  -- `live 3`, `size()` into it.
  let fr2 := fr1.next
  have h3 : fr2.locals[3]? = some (m.next + 3) := by simp [fr2, fr1, fr, hl]
  have step3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr2) (m := m2) (ty := u64)
    (by simp [fr2, fr1, fr, hb]) h3 (by simp [fr2, fr1, fr, hl])
  let m3 := (m2.endBlock (N + 3)).alloc (Blk.fresh .«local» u64.width)
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 3 m2.next }.next
  have I3 : Inv [] (fun _ => False) m m3 fr3.locals := I2.live h3 _
  have s33 : Slot m3 fr3 3 m2.next u64 := live_slot h3 (by simp [fr2, fr1, fr, hl])
  have v03 : Val m3 fr3 0 (N + 0) .ptr (.ptr rb ro rt) := v02.live (by decide) (by omega) (by omega)
  have v13 : Val m3 fr3 1 (N + 1) u64 (.int i) := v12.live (by decide) (by omega) (by omega)
  have v23 : Val m3 fr3 2 mE.next u64 (.int i) := v22.next.live (by decide) (by omega) (by omega)
  have n3 : m3.next = N + 9 := by simp [m3, n2, n1]
  have e3 : ∀ b', b' < N → m3.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e2 b' lt
  have eval4 : m3.operands fr3 [.copy (.var 0)] = .ok (m3, [.ptr rb ro rt]) := by
    simp only [Mem.operands, v03.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc)
    (s := { mem := m3, made := k, stack := [fr3], status := .running })
    (dest := some (.var 3)) (spec (.ptr rb ro rt)) rfl rfl (by simp [fr3, fr2, fr1, fr, hb]) eval4 found
    ⟨I3.fresh, rfl, rfl⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w =>
  obtain ⟨rfl, un4⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have I4 : Inv [] (fun _ => False) m m4 fr3.locals :=
    I3.call (KeepsOut.of_eq fun b' lt => un4.low b' lt) un4.gone un4.fresh un4.next
  have l4 : ∀ b', b' < N + 9 → m4.blocks b' = m3.blocks b' := fun b' lt => un4.low b' (by omega)
  have n4' := un4.next
  obtain ⟨m5, hw5, v35, o5, n5, f5, a5⟩ :=
    (s33.of_block_eq (l4 _ (by omega))).store (v := .int 24) (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have stepR : P.step orc { mem := m4, made := k4, stack := [fr3], status := .ret (some (.int 24)) } =
      { mem := m5, made := k4, stack := [fr3.next], status := .running } :=
    step_resume_some (g := g.name) (args := [.copy (.var 0)]) (by simp [fr3, fr2, fr1, fr, hb]) hw5
  have I5 : Inv [] (fun _ => False) m m5 fr3.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (f5 I4.fresh) a5 (by omega)
  have e5 : ∀ b', b' < N → m5.blocks b' = m.blocks b' := fun b' lt => by
    rw [o5 b' (by omega), l4 b' (by omega)]; exact e3 b' lt
  have v05 : Val m5 fr3.next 0 (N + 0) .ptr (.ptr rb ro rt) :=
    ((v03.of_block_eq (l4 _ (by omega))).of_block_eq (o5 _ (by omega))).next
  have v15 : Val m5 fr3.next 1 (N + 1) u64 (.int i) :=
    ((v13.of_block_eq (l4 _ (by omega))).of_block_eq (o5 _ (by omega))).next
  have v25 : Val m5 fr3.next 2 mE.next u64 (.int i) :=
    ((v23.of_block_eq (l4 _ (by omega))).of_block_eq (o5 _ (by omega))).next
  -- `live 4`, `index < size()` into it.
  let fr4 := fr3.next
  have h4 : fr4.locals[4]? = some (m.next + 4) := by simp [fr4, fr3, fr2, fr1, fr, hl]
  have step5 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr4) (m := m5)
    (ty := .int ⟨1, false⟩) (by simp [fr4, fr3, fr2, fr1, fr, hb]) h4 (by simp [fr4, fr3, fr2, fr1, fr, hl])
  let m6 := (m5.endBlock (N + 4)).alloc (Blk.fresh .«local» (MemTy.int ⟨1, false⟩).width)
  let fr6 : Frame := { fr4 with locals := fr4.locals.set 4 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.live h4 _
  have s46 : Slot m6 fr6 4 m5.next (.int ⟨1, false⟩) := live_slot h4 (by simp [fr4, fr3, fr2, fr1, fr, hl])
  have v06 : Val m6 fr6 0 (N + 0) .ptr (.ptr rb ro rt) := v05.live (by decide) (by omega) (by omega)
  have v16 : Val m6 fr6 1 (N + 1) u64 (.int i) := v15.live (by decide) (by omega) (by omega)
  have v26 : Val m6 fr6 2 mE.next u64 (.int i) := v25.live (by decide) (by omega) (by omega)
  have v36 : Val m6 fr6 3 m2.next u64 (.int 24) := v35.next.live (by decide) (by omega) (by omega)
  have n6 : m6.next = m5.next + 1 := by simp [m6]
  have e6 : ∀ b', b' < N → m6.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e5 b' lt
  let c : Int := if i < 24 then 1 else 0
  obtain ⟨m7, hw7, v47, o7, n7, f7, a7⟩ := s46.store (v := .int c) (by simp only [c]; split <;> rfl)
  have step6 : P.step orc { mem := m6, made := k4, stack := [fr6], status := .running } =
      { mem := m7, made := k4, stack := [fr6.next], status := .running } :=
    step_stmt (by simp [fr6, fr4, fr3, fr2, fr1, fr, hb]) (by simp)
      (exec_assign (rvalue_binop' v26.int v36.int (VecInt.lt_eval (b := 24) (by omega) (by omega))) hw7)
  have I7 : Inv [] (fun _ => False) m m7 fr6.locals :=
    I6.local_ (fun b' lt => o7 b' (by omega)) (f7 I6.fresh) a7 (by omega)
  have e7 : ∀ b', b' < N → m7.blocks b' = m.blocks b' := fun b' lt => by rw [o7 b' (by omega)]; exact e6 b' lt
  -- `live 5`, the cast into it.
  let fr7 := fr6.next
  have h5 : fr7.locals[5]? = some (m.next + 5) := by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, hl]
  have step7 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr7) (m := m7)
    (ty := .int ⟨64, true⟩) (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, hb]) h5
    (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, hl])
  let m8 := (m7.endBlock (N + 5)).alloc (Blk.fresh .«local» (MemTy.int ⟨64, true⟩).width)
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 5 m7.next }.next
  have I8 : Inv [] (fun _ => False) m m8 fr8.locals := I7.live h5 _
  have s58 : Slot m8 fr8 5 m7.next (.int ⟨64, true⟩) := live_slot h5 (by simp [fr7, fr6, fr4, fr3, fr2, fr1, fr, hl])
  have v48 : Val m8 fr8 4 m5.next (.int ⟨1, false⟩) (.int c) := v47.next.live (by decide) (by omega) (by omega)
  have n8 : m8.next = m7.next + 1 := by simp [m8]
  have e8 : ∀ b', b' < N → m8.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e7 b' lt
  have wc : (⟨64, true⟩ : IntTy).wrap c = c := by simp only [c]; split <;> rfl
  obtain ⟨m9, hw9, v59, o9, n9, f9, a9⟩ := s58.store (v := .int c) (by simp only [c]; split <;> rfl)
  have step8 : P.step orc { mem := m8, made := k4, stack := [fr8], status := .running } =
      { mem := m9, made := k4, stack := [fr8.next], status := .running } :=
    step_stmt (by simp [fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hb]) (by simp)
      (exec_assign (rvalue_cast_eq v48.int wc) hw9)
  have I9 : Inv [] (fun _ => False) m m9 fr8.locals :=
    I8.local_ (fun b' lt => o9 b' (by omega)) (f9 I8.fresh) a9 (by omega)
  have e9 : ∀ b', b' < N → m9.blocks b' = m.blocks b' := fun b' lt => by rw [o9 b' (by omega)]; exact e8 b' lt
  -- The hardening check.
  let fr9 := fr8.next.jump (if c = 0 then 1 else 2)
  have step9 : P.step orc { mem := m9, made := k4, stack := [fr8.next], status := .running } =
      { mem := m9, made := k4, stack := [fr9], status := .running } :=
    step_branch' (by simp [fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hb]) v59.next.int
  have hrun : ∀ j, P.run orc (3 + (n4 + (1 + (3 + (2 + j))))) (f.call m [.ptr rb ro rt, .int i] k) =
      P.run orc j { mem := m9, made := k4, stack := [fr9], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run_three, step1, step2, step3, run_add, hs4, run_add, run_one, stepR,
      run_add, run_three, step5, step6, step7, run_add, run_two, step8, step9]
  by_cases lt : i < 24
  · have c1 : c = 1 := by simp [c, lt]
    -- `live 6`, `data_ + index` into it, returned.
    have h6 : fr9.locals[6]? = some (m.next + 6) := by simp [fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hl]
    have step10 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := fr9) (m := m9) (ty := .ptr)
      (by simp [fr9, c1, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hb]) h6
      (by simp [fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hl])
    let m10 := (m9.endBlock (N + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let fr10 : Frame := { fr9 with locals := fr9.locals.set 6 m9.next }.next
    have I10 : Inv [] (fun _ => False) m m10 fr10.locals := I9.live h6 _
    have s610 : Slot m10 fr10 6 m9.next .ptr := live_slot h6 (by simp [fr9, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hl])
    have v010 : Val m10 fr10 0 (N + 0) .ptr (.ptr rb ro rt) :=
      ((((((v06.of_block_eq (o7 _ (by omega))).next.live (by decide) (by omega) (by omega)).of_block_eq
        (o9 _ (by omega))).next.jump _).live (by decide) (by omega) (by omega)))
    have v110 : Val m10 fr10 1 (N + 1) u64 (.int i) :=
      ((((((v16.of_block_eq (o7 _ (by omega))).next.live (by decide) (by omega) (by omega)).of_block_eq
        (o9 _ (by omega))).next.jump _).live (by decide) (by omega) (by omega)))
    have e10 : ∀ b', b' < N → m10.blocks b' = m.blocks b' := fun b' lt => by
      rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
      exact e9 b' lt
    have rd10 : m10.read (.ptr rb ro rt) .ptr = some (.ptr b o tg) := by
      rw [read_of_block_eq (e10 rb rlt)]; exact rd
    have cr10 : m10.CanRead (.ptr rb ro rt) := canRead_of_block_eq (e10 rb rlt) cr
    obtain ⟨alr, bnd⟩ := Mem.read_bounds rd10
    obtain ⟨m10', hl10, -, hn10, -, ho10⟩ := load_of_read rd10 cr10
    have off0 : m10.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
      simpa using offset_in (m := m10) (t := rt) 0 alr (by simp [MemTy.width] at bnd; omega)
    have op10 : m10.operand fr10 (.copy (.«at» 0 0 .ptr)) = .ok (m10', .ptr b o tg) :=
      operand_at v010.loc v010.own v010.read off0 hl10
    have offi : m10'.offset (.ptr b o tg) (i : Int) 1 = .ok (.ptr b (o + i) tg) :=
      offset_in i (by rw [alive_load hl10, e10 b blt]; exact al) (by rw [size_load hl10, e10 b blt]; omega)
    obtain ⟨m11, hw11, v611, o11, n11, f11, a11⟩ := (s610.of_load hl10).store (v := .ptr b (o + i) tg) rfl
    have step11 : P.step orc { mem := m10, made := k4, stack := [fr10], status := .running } =
        { mem := m11, made := k4, stack := [fr10.next], status := .running } :=
      step_stmt (by simp [fr10, fr9, c1, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hb]) (by simp)
        (exec_assign (rvalue_offset' op10 (v110.of_load hl10).int offi) hw11)
    have I11 : Inv [] (fun _ => False) m m11 fr10.locals :=
      (I10.load hl10).local_ (fun b' lt => o11 b' (by omega)) (f11 (I10.load hl10).fresh) a11 (by omega)
    have step12 : P.step orc { mem := m11, made := k4, stack := [fr10.next], status := .running } =
        { mem := m11.release fr10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + i) tg)) } :=
      step_ret' (by simp [fr10, fr9, c1, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hb]) v611.next.operand
    have hrunR : P.run orc (3 + (n4 + (1 + (3 + (2 + 3))))) (f.call m [.ptr rb ro rt, .int i] k) =
        { mem := m11.release fr10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + i) tg)) } := by
      rw [hrun, run_three, step10, step11, step12]
    refine ⟨_, .ret (some (.ptr b (o + i) tg)), by rw [hrunR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrunR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I11.release (fr := fr10.next) rfl
    refine ⟨lt, rfl, Loads.of_all kF.all freshF nextF deadF, ?_⟩
    intro rb' ro' rt' e b' lt' ne
    cases e
    show (m11.release fr10.next).blocks b' = m.blocks b'
    rw [release_low (fr := fr10.next) I11.above lt', o11 b' (by omega), ho10 rb ro rt rfl b' ne]
    exact e10 b' lt'
  · have c0 : c = 0 := by simp [c, lt]
    have hT : P.run orc (3 + (n4 + (1 + (3 + (2 + 1))))) (f.call m [.ptr rb ro rt, .int i] k) =
        { mem := m9, made := k4, stack := [fr9], status := .trap } := by
      rw [hrun, run_one]
      exact step_trap' (r := msg) (by simp [fr9, c0, fr8, fr7, fr6, fr4, fr3, fr2, fr1, fr, hb])
    refine ⟨_, .trap, by rw [hT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hT]
    exact ⟨by omega, I9.keeps.all⟩

/-! ## `Array<char, 24>::operator[] const` and `atMut` -/

/-- `ArrIndexPost`, stated here for `arrIndex_core`. -/
private def ArrIndexPost' (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => i < 24 ∧ p = .ptr b (o + i) tg ∧ Untouched m m'
  | .trap, m' => 24 ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

set_option maxHeartbeats 800000 in
private theorem arrIndex_core (P : Program) (f gv gi : Func)
    (hl : f.locals = [.val .ptr, .val u64, .val (.int ⟨1, false⟩), .obj 8, .val .ptr, .val .ptr])
    (hp : f.params = 2)
    (hb : f.blocks =
      [ { stmts := [.live 2, .assign (.var 2) (.binop .lt ⟨64, false⟩ (.copy (.var 1)) (.const 24))],
          term := .branch (.copy (.var 2)) 2 1, unwind := none },
        { stmts := [], term := .trap "telar check: index < Count", unwind := none },
        { stmts := [.live 3, .live 4, .assign (.var 4) (.use (.addr 3)),
            .call none gv.name [(.copy (.var 4)), (.copy (.var 0))], .live 5,
            .call (some (.var 5)) gi.name [(.copy (.var 4)), (.copy (.var 1))]],
          term := .ret (some (.copy (.var 5))), unwind := none } ])
    (found_v : P.find gv.name = some gv) (spec_v : ∀ r a, Triple P gv (Slot8Pre r a) (Slot8Post' r a))
    (found_i : P.find gi.name = some gi)
    (spec_i : ∀ r b o tg i, Triple P gi (Index24Pre r b o tg i) (Index24Post' r b o tg i))
    (b o : Nat) (tg : Tag) (i : Nat) :
    Triple P f (ArrIndexPre b o tg i) (ArrIndexPost' b o tg i) := by
  intro orc m vs k ⟨fresh, hvs, ilt, al, sz⟩
  subst hvs
  have blt : b < m.next := lt_of_alive fresh al
  have acc : f.accepts [.ptr b o tg, .int i] = true := by
    simp [Func.accepts, hl, hp, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals f.locals [.ptr b o tg, .int i]).1
  let fr := entry f m
  have nextE : mE.next = N + 6 := by rw [enter_next, hl]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b o tg) := enter_param (by rw [hl]; rfl) rfl
  have v1 : Val mE fr 1 (N + 1) u64 (.int i) := enter_param (by rw [hl]; rfl) rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `index < Count` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, hl]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE)
    (ty := .int ⟨1, false⟩) (by simp [fr, hb]) h2 (by simp [fr, hl])
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (MemTy.int ⟨1, false⟩).width)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have s21 : Slot m1 fr1 2 mE.next (.int ⟨1, false⟩) := live_slot h2 (by simp [fr, hl])
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr b o tg) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) u64 (.int i) := v1.live (by decide) (by omega) (by omega)
  have n1 : m1.next = N + 7 := by simp [m1, nextE]
  have e1 : ∀ b', b' < N → m1.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact enter_low lt
  let c : Int := if i < 24 then 1 else 0
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := s21.store (v := .int c) (by simp only [c]; split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, hb]) (by simp)
      (exec_assign (rvalue_binop' v11.int (int_const 24) (VecInt.lt_eval (b := 24) (by omega) (by omega))) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2 I1.fresh) a2 (by omega)
  have e2 : ∀ b', b' < N → m2.blocks b' = m.blocks b' := fun b' lt => by rw [o2 b' (by omega)]; exact e1 b' lt
  let fr3 := fr1.next.jump (if c = 0 then 1 else 2)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, hb]) v22.next.int
  have hrun : ∀ j, P.run orc (3 + j) (f.call m [.ptr b o tg, .int i] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  by_cases ge : 24 ≤ i
  · have c0 : c = 0 := by simp [c]; omega
    have hT : P.run orc (3 + 1) (f.call m [.ptr b o tg, .int i] k) =
        { mem := m2, made := k, stack := [fr3], status := .trap } := by
      rw [hrun, run_one]
      exact step_trap' (r := "telar check: index < Count") (by simp [fr3, c0, fr1, fr, hb])
    refine ⟨_, .trap, by rw [hT]; exact ⟨by simp, rfl⟩, ?_⟩
    rw [hT]
    exact ⟨ge, I2.keeps.all⟩
  have lt : i < 24 := by omega
  have c1 : c = 1 := by simp [c, lt]
  have n2' : m2.next = N + 7 := by rw [n2, n1]
  -- `live 3`, the span temporary.
  have h3 : fr3.locals[3]? = some (m.next + 3) := by simp [fr3, fr1, fr, hl]
  have step4 : P.step orc { mem := m2, made := k, stack := [fr3], status := .running } =
      { mem := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» (LocalTy.obj 8).size), made := k,
        stack := [{ fr3 with locals := fr3.locals.set 3 m2.next }.next], status := .running } :=
    step_stmt (by simp [fr3, c1, fr1, fr, hb]) (by simp) (exec_live h3 (by simp [fr3, fr1, fr, hl]))
  let m4 := (m2.endBlock (N + 3)).alloc (Blk.fresh .«local» (LocalTy.obj 8).size)
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 3 m2.next }.next
  let ob := m2.next
  have I4 : Inv [] (fun _ => False) m m4 fr4.locals := I2.live h3 _
  have own4 : m4.Own ob := Mem.own_alloc_fresh _ _ _
  have sz4 : (m4.blocks ob).size = 8 := size_fresh _ _ _
  have v04 : Val m4 fr4 0 (N + 0) .ptr (.ptr b o tg) :=
    ((v01.of_block_eq (o2 _ (by omega))).next.jump _).live (by decide) (by omega) (by omega)
  have v14 : Val m4 fr4 1 (N + 1) u64 (.int i) :=
    ((v11.of_block_eq (o2 _ (by omega))).next.jump _).live (by decide) (by omega) (by omega)
  have n4 : m4.next = N + 8 := by simp [m4, n2']
  have e4 : ∀ b', b' < N → m4.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e2 b' lt
  -- `live 4`, `&span` into it.
  have h4 : fr4.locals[4]? = some (m.next + 4) := by simp [fr4, fr3, fr1, fr, hl]
  have step5 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr4) (m := m4) (ty := .ptr)
    (by simp [fr4, fr3, c1, fr1, fr, hb]) h4 (by simp [fr4, fr3, fr1, fr, hl])
  let m5 := (m4.endBlock (N + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 4 m4.next }.next
  have I5 : Inv [] (fun _ => False) m m5 fr5.locals := I4.live h4 _
  have s45 : Slot m5 fr5 4 m4.next .ptr := live_slot h4 (by simp [fr4, fr3, fr1, fr, hl])
  have v05 : Val m5 fr5 0 (N + 0) .ptr (.ptr b o tg) := v04.live (by decide) (by omega) (by omega)
  have v15 : Val m5 fr5 1 (N + 1) u64 (.int i) := v14.live (by decide) (by omega) (by omega)
  have e45 : m5.blocks ob = m4.blocks ob := by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
  have e5 : ∀ b', b' < N → m5.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e4 b' lt
  have locs5 : fr5.locals[3]? = some m2.next := by simp [fr5, fr4, fr3, fr1, fr, hl]
  have opa : m5.operand fr5 (.addr 3) = .ok (m5, .ptr ob 0 0) := by
    show (Res.ofOption fr5.locals[3]? >>= fun b => pure (m5, Value.ptr b 0 0)) = _
    rw [locs5]; rfl
  obtain ⟨m6, hw6, v46, o6, n6, f6, a6⟩ := s45.store (v := .ptr ob 0 0) rfl
  have step6 : P.step orc { mem := m5, made := k, stack := [fr5], status := .running } =
      { mem := m6, made := k, stack := [fr5.next], status := .running } :=
    step_stmt (by simp [fr5, fr4, fr3, c1, fr1, fr, hb]) (by simp) (exec_assign (rvalue_use opa) hw6)
  have I6 : Inv [] (fun _ => False) m m6 fr5.locals :=
    I5.local_ (fun b' lt => o6 b' (by omega)) (f6 I5.fresh) a6 (by omega)
  have n6' : m6.next = N + 9 := by rw [n6]; simp [m5, n4]
  have e6 : ∀ b', b' < N → m6.blocks b' = m.blocks b' := fun b' lt => by rw [o6 b' (by omega)]; exact e5 b' lt
  have e6o : m6.blocks ob = m4.blocks ob := by rw [o6 ob (by omega)]; exact e45
  -- `view()` into the temporary.
  have v06 : Val m6 fr5.next 0 (N + 0) .ptr (.ptr b o tg) := (v05.of_block_eq (o6 _ (by omega))).next
  have eval7 : m6.operands fr5.next [.copy (.var 4), .copy (.var 0)] = .ok (m6, [.ptr ob 0 0, .ptr b o tg]) := by
    simp only [Mem.operands, v46.next.operand, v06.operand, Res.ok_bind, Res.pure_eq]
  have own6 : m6.Own ob := own4.of_block_eq e6o
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc)
    (s := { mem := m6, made := k, stack := [fr5.next], status := .running })
    (dest := none) (spec_v (.ptr ob 0 0) (.ptr b o tg)) rfl rfl (by simp [fr5, fr4, fr3, c1, fr1, fr, hb])
    eval7 found_v
    ⟨I6.fresh, rfl, BoxInt.Mem.Root.canWrite own6.root 0, fun _ _ _ e => by cases e; simp [e6o, sz4],
     b, o, tg, rfl, by rw [e6 b blt]; exact al, by rw [e6 b blt]; exact sz⟩
  cases r7 with
  | trap => exact hp7.1.elim
  | unwind _ => exact hp7.1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp7.1.elim
  | none =>
  obtain ⟨⟨rd7, wr7⟩, only7⟩ := hp7
  obtain ⟨k7, hs7⟩ := ha7.ret_ex
  have l7 : ∀ b', b' < m6.next → b' ≠ ob → m7.blocks b' = m6.blocks b' := only7 _ _ _ rfl
  have I7 : Inv [] (fun _ => False) m m7 fr5.locals :=
    I6.call' (KeepsOut.of_eq fun b' lt => l7 b' (by omega) (by omega)) wr7.keeps.dead wr7.dead wr7.fresh wr7.next
  have stepR7 : P.step orc { mem := m7, made := k7, stack := [fr5.next], status := .ret none } =
      { mem := m7, made := k7, stack := [fr5.next.next], status := .running } :=
    step_resume (g := gv.name) (args := [.copy (.var 4), .copy (.var 0)]) (by simp [fr5, fr4, fr3, c1, fr1, fr, hb])
  have own7 : m7.Own ob := wr7.keeps.own ob (by omega) own6
  have e7 : ∀ b', b' < N → m7.blocks b' = m.blocks b' := fun b' lt => by
    rw [l7 b' (by omega) (by omega)]; exact e6 b' lt
  have n7' := wr7.next
  -- `live 5`, `span[index]` into it.
  let fr7 := fr5.next.next
  have h5 : fr7.locals[5]? = some (m.next + 5) := by simp [fr7, fr5, fr4, fr3, fr1, fr, hl]
  have step8 := step_live (P := P) (o := orc) (k := k7) (more := []) (fr := fr7) (m := m7) (ty := .ptr)
    (by simp [fr7, fr5, fr4, fr3, c1, fr1, fr, hb]) h5 (by simp [fr7, fr5, fr4, fr3, fr1, fr, hl])
  let m8 := (m7.endBlock (N + 5)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 5 m7.next }.next
  have I8 : Inv [] (fun _ => False) m m8 fr8.locals := I7.live h5 _
  have s58 : Slot m8 fr8 5 m7.next .ptr := live_slot h5 (by simp [fr7, fr5, fr4, fr3, fr1, fr, hl])
  have v48 : Val m8 fr8 4 m4.next .ptr (.ptr ob 0 0) :=
    ((v46.of_block_eq (l7 _ (by omega) (by omega))).next.next).live (by decide) (by omega) (by omega)
  have v18 : Val m8 fr8 1 (N + 1) u64 (.int i) :=
    ((((v15.of_block_eq (o6 _ (by omega))).of_block_eq (l7 _ (by omega) (by omega))).next.next).live (by decide)
      (by omega) (by omega))
  have e8o : m8.blocks ob = m7.blocks ob := by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
  have e8 : ∀ b', b' < N → m8.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]
    exact e7 b' lt
  have eval9 : m8.operands fr8 [.copy (.var 4), .copy (.var 1)] = .ok (m8, [.ptr ob 0 0, .int i]) := by
    simp only [Mem.operands, v48.operand, v18.operand, Res.ok_bind, Res.pure_eq]
  have own8 : m8.Own ob := own7.of_block_eq e8o
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := orc)
    (s := { mem := m8, made := k7, stack := [fr8], status := .running })
    (dest := some (.var 5)) (spec_i (.ptr ob 0 0) b o tg i) rfl rfl (by simp [fr8, fr7, fr5, fr4, fr3, c1, fr1, fr, hb])
    eval9 found_i
    ⟨I8.fresh, rfl, ilt, own8.root.canRead 0, by rw [read_of_block_eq e8o]; exact rd7,
     by rw [e8 b blt]; exact al, by rw [e8 b blt]; exact sz⟩
  cases r9 with
  | trap => exact absurd hp9.1 (by omega)
  | unwind _ => exact hp9.elim
  | ret rv =>
  cases rv with
  | none => exact hp9.elim
  | some w =>
  obtain ⟨-, rfl, ld9, only9⟩ := hp9
  obtain ⟨k9, hs9⟩ := ha9.ret_ex
  have l9 : ∀ b', b' < m8.next → b' ≠ ob → m9.blocks b' = m8.blocks b' := only9 _ _ _ rfl
  have n8 : m8.next = m7.next + 1 := by simp [m8]
  have I9 : Inv [] (fun _ => False) m m9 fr8.locals :=
    I8.call' (KeepsOut.of_eq fun b' lt => l9 b' (by omega) (by omega)) ld9.dead ld9.gone ld9.fresh ld9.next
  obtain ⟨m10, hw10, v510, o10, n10, f10, a10⟩ :=
    (s58.of_keeps (ld9.keeps .null 0) (by omega)).store (v := .ptr b (o + i) tg) rfl
  have stepR9 : P.step orc { mem := m9, made := k9, stack := [fr8], status := .ret (some (.ptr b (o + i) tg)) } =
      { mem := m10, made := k9, stack := [fr8.next], status := .running } :=
    step_resume_some (g := gi.name) (args := [.copy (.var 4), .copy (.var 1)])
      (by simp [fr8, fr7, fr5, fr4, fr3, c1, fr1, fr, hb]) hw10
  have I10 : Inv [] (fun _ => False) m m10 fr8.locals :=
    I9.local_ (fun b' lt => o10 b' (by omega)) (f10 I9.fresh) a10 (by omega)
  have stepE : P.step orc { mem := m10, made := k9, stack := [fr8.next], status := .running } =
      { mem := m10.release fr8.next, made := k9, stack := [], status := .ret (some (.ptr b (o + i) tg)) } :=
    step_ret' (by simp [fr8, fr7, fr5, fr4, fr3, c1, fr1, fr, hb]) v510.next.operand
  have hrunR : P.run orc (3 + (3 + (n7 + (2 + (n9 + 2))))) (f.call m [.ptr b o tg, .int i] k) =
      { mem := m10.release fr8.next, made := k9, stack := [], status := .ret (some (.ptr b (o + i) tg)) } := by
    rw [hrun, run_add, run_three, step4, step5, step6, run_add, hs7, run_add, run_two, stepR7, step8, run_add, hs9,
      run_two, stepR9, stepE]
  refine ⟨_, .ret (some (.ptr b (o + i) tg)), by rw [hrunR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrunR]
  refine ⟨lt, rfl, Untouched.release (fun b' lt' => ?_) I10.fresh I10.next I10.conf I10.above⟩
  rw [o10 b' (by omega), l9 b' (by omega) (by omega)]
  exact e8 b' lt'

/-! ## The four functions, with `Only` on a return -/

private theorem index24Const' (P : Program) (found : P.find sizeFn_9.name = some sizeFn_9) (r : Value) (b o : Nat)
    (tg : Tag) (i : Nat) : Triple P operator__Fn_10 (Index24Pre r b o tg i) (Index24Post' r b o tg i) :=
  index24_core P operator__Fn_10 sizeFn_9 _ rfl rfl rfl found (size24Const_correct P) r b o tg i

private theorem index24' (P : Program) (found : P.find sizeFn_8.name = some sizeFn_8) (r : Value) (b o : Nat)
    (tg : Tag) (i : Nat) : Triple P operator__Fn_9 (Index24Pre r b o tg i) (Index24Post' r b o tg i) :=
  index24_core P operator__Fn_9 sizeFn_8 _ rfl rfl rfl found (size24_correct P) r b o tg i

private theorem arrIndex' (P : Program) (found_v : P.find viewFn_3.name = some viewFn_3)
    (found_s : P.find spanFn_9.name = some spanFn_9) (found_i : P.find operator__Fn_10.name = some operator__Fn_10)
    (found_z : P.find sizeFn_9.name = some sizeFn_9) (b o : Nat) (tg : Tag) (i : Nat) :
    Triple P operator__Fn_7 (ArrIndexPre b o tg i) (ArrIndexPost' b o tg i) :=
  arrIndex_core P operator__Fn_7 viewFn_3 operator__Fn_10 rfl rfl rfl found_v (arrView' P found_s) found_i
    (index24Const' P found_z) b o tg i

private theorem arrAtMut' (P : Program) (found_v : P.find viewMutFn_3.name = some viewMutFn_3)
    (found_s : P.find spanFn_6.name = some spanFn_6) (found_i : P.find operator__Fn_9.name = some operator__Fn_9)
    (found_z : P.find sizeFn_8.name = some sizeFn_8) (b o : Nat) (tg : Tag) (i : Nat) :
    Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost' b o tg i) :=
  arrIndex_core P atMutFn_3 viewMutFn_3 operator__Fn_9 rfl rfl rfl found_v (arrViewMut' P found_s) found_i
    (index24' P found_z) b o tg i

/-- `Index24Post'` gives `Index24Post`. -/
private theorem index24_post {r : Value} {b o : Nat} {tg : Tag} {i : Nat} {m : Mem} {vs : List Value}
    {out : Outcome} {m' : Mem} (h : Index24Post' r b o tg i m vs out m') : Index24Post b o tg i m vs out m' := by
  match out, h with
  | .ret (some _), ⟨lt, e, ld, _⟩ => exact ⟨lt, e, ld⟩
  | .trap, h => exact h

/-- `ArrIndexPost'` gives `ArrIndexPost`. -/
private theorem arrIndex_post {b o : Nat} {tg : Tag} {i : Nat} {m : Mem} {vs : List Value} {out : Outcome}
    {m' : Mem} (h : ArrIndexPost' b o tg i m vs out m') : ArrIndexPost b o tg i m vs out m' := by
  match out, h with
  | .ret (some _), h => exact h
  | .trap, h => exact h

theorem index24Const_correct (P : Program) (found : P.find sizeFn_9.name = some sizeFn_9) (r : Value) (b o : Nat)
    (tg : Tag) (i : Nat) : Triple P operator__Fn_10 (Index24Pre r b o tg i) (Index24Post b o tg i) :=
  triple_post (index24Const' P found r b o tg i) fun _ _ _ _ h => index24_post h

theorem index24_correct (P : Program) (found : P.find sizeFn_8.name = some sizeFn_8) (r : Value) (b o : Nat)
    (tg : Tag) (i : Nat) : Triple P operator__Fn_9 (Index24Pre r b o tg i) (Index24Post b o tg i) :=
  triple_post (index24' P found r b o tg i) fun _ _ _ _ h => index24_post h

theorem arrIndex_correct (P : Program) (found_v : P.find viewFn_3.name = some viewFn_3)
    (found_s : P.find spanFn_9.name = some spanFn_9) (found_i : P.find operator__Fn_10.name = some operator__Fn_10)
    (found_z : P.find sizeFn_9.name = some sizeFn_9) (b o : Nat) (tg : Tag) (i : Nat) :
    Triple P operator__Fn_7 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i) :=
  triple_post (arrIndex' P found_v found_s found_i found_z b o tg i) fun _ _ _ _ h => arrIndex_post h

theorem arrAtMut_correct (P : Program) (found_v : P.find viewMutFn_3.name = some viewMutFn_3)
    (found_s : P.find spanFn_6.name = some spanFn_6) (found_i : P.find operator__Fn_9.name = some operator__Fn_9)
    (found_z : P.find sizeFn_8.name = some sizeFn_8) (b o : Nat) (tg : Tag) (i : Nat) :
    Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i) :=
  triple_post (arrAtMut' P found_v found_s found_i found_z b o tg i) fun _ _ _ _ h => arrIndex_post h

end TbcHeap.Lowered.StringInt
