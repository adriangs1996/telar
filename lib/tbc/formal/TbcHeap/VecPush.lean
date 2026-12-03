import TbcHeap.VecGrow

/-!
# `Vec<int>::reserve`, `emplace<int>` and `push`, against `TbcDs.Vec`

Each grows through `allocate` and `relocate` when there is no room. On `malloc`'s null they unwind
`std::bad_alloc` with the `Vec` as it was and nothing allocated, which `TbcDs`, whose operations
cannot fail, does not state. The last section instantiates the triples over the lowered program.
-/

namespace TbcHeap.Lowered.VecInt

open TbcHeap.Flow (wrap64)

open TbcCore (Res Tag)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free allocate_correct deallocate_correct Fits ptr_width Mem.Root.canWrite)
open TbcHeap.Lowered.OptionInt (i32_width bool_width OptMut Disjoint)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

set_option maxHeartbeats 1600000 in
/-- `reserve(count)`'s triple, and under an oracle that `Grants` it throws only past the maximum count. -/
theorem reserve_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found : P.find reallocateFn.name = some reallocateFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    TripleO P reserveFn (ReservePre pb off v l c)
      (fun o m vs r m' => ReservePost pb off v l c m vs r m' ∧ (c ≤ maxCount → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, cl⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  have acc : reserveFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, reserveFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals reserveFn.locals [.ptr pb off 0, .int c]).1
  let fr := entry reserveFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `capacity_ < count` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, reserveFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, reserveFn]) h2 (by simp [fr, reserveFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) u64 (.int c) := v1.live (by decide) (by nx) (by nx)
  obtain ⟨m1a, op1, hl1, -, nx1, -, -⟩ := operand_field v01.loc v01.own v01.read
    ((I1.keeps.root pb n plt id root).canRead off) (by rw [I1.keeps.read pb _ 0 u64 plt id (by simp)]; exact h.cap)
  let d : Int := if v.raw.cap < c then 1 else 0
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := ((live_slot h2 (by simp [fr, reserveFn]) :
    Slot m1 fr1 2 mE.next bool).of_load hl1).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, reserveFn]) (by simp)
      (exec_assign (rvalue_binop' (op := .lt) (ty := ⟨64, false⟩) (int_of_operand op1) (v11.of_load hl1).int
        (lt_eval (by omega) cl)) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    (I1.load hl1).local_ (fun b lt => o2 b (by nx)) (f2 (I1.load hl1).fresh) a2 (by nx)
  let fr3 := fr1.next.jump (if d = 0 then 2 else 1)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, reserveFn]) v22.next.int
  have hrun : ∀ j, P.run orc (3 + j) (reserveFn.call m [.ptr pb off 0, .int c] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  by_cases gt : v.raw.cap < c
  · -- `reallocate(count)`.
    have d1 : d = 1 := by simp [d, gt]
    have v03 : Val m2 fr3 0 (m.next + 0) .ptr (.ptr pb off 0) := (((v01.of_load hl1).of_block_eq (o2 _ (by nx))).next.jump _)
    have v13 : Val m2 fr3 1 (m.next + 1) u64 (.int c) := (((v11.of_load hl1).of_block_eq (o2 _ (by nx))).next.jump _)
    have ev : m2.operands fr3 [.copy (.var 0), .copy (.var 1)] = .ok (m2, [.ptr pb off 0, .int c]) := by
      simp only [Mem.operands, v03.operand, v13.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨n4, r4, m4, ⟨hp4, granted⟩, ha4⟩ := call_rule_oracle (o := orc)
      (s := { mem := m2, made := k, stack := [fr3], status := .running })
      (dest := none) (realloc_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d pb off v l c)
      rfl rfl (by simp [fr3, d1, fr1, fr, reserveFn, reallocateFn]) ev found
      ⟨I2.fresh, rfl, h.of_keepsAll I2.keeps.all fresh, by omega, cl⟩
    cases r4 with
    | trap => exact hp4.elim
    | unwind e =>
      obtain ⟨he, hv, ka, fresh4, dead4, next4⟩ := hp4
      have hs4 := ha4.unwind_eq
      have hU : P.run orc (3 + n4) (reserveFn.call m [.ptr pb off 0, .int c] k) =
          { mem := m4.release fr3, made := (P.run orc n4 { mem := m2, made := k, stack := [fr3], status := .running }).made,
            stack := [], status := .unwind e } := by
        rw [hrun, hs4, unwindInto_out (by simp [fr3, d1, fr1, fr, reserveFn])]
      refine ⟨_, .unwind e, by rw [hU]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hU]
      have I4 : Inv [] (fun _ => False) m m4 fr1.locals :=
        I2.call (KeepsOut.of_all fun _ _ => ka _ _) dead4 fresh4 next4
      obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := fr3) rfl
      exact ⟨⟨gt, he, h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, granted⟩
    | ret rv4 =>
    cases rv4 with
    | some _ => exact hp4.elim
    | none =>
    obtain ⟨k4, hs4⟩ := ha4.ret_ex
    obtain ⟨cm, hv, rq4, kr, freed, fresh4, aliveO, ownsGe, next4⟩ := hp4
    have stepR : P.step orc { mem := m4, made := k4, stack := [fr3], status := .ret none } =
        { mem := m4, made := k4, stack := [fr3.next], status := .running } :=
      step_resume (g := reallocateFn.name) (args := [.copy (.var 0), .copy (.var 1)])
        (by simp [fr3, d1, fr1, fr, reserveFn, reallocateFn])
    have stepG : P.step orc { mem := m4, made := k4, stack := [fr3.next], status := .running } =
        { mem := m4, made := k4, stack := [fr3.next.jump 2], status := .running } :=
      step_goto' (by simp [fr3, d1, fr1, fr, reserveFn])
    have stepE : P.step orc { mem := m4, made := k4, stack := [fr3.next.jump 2], status := .running } =
        { mem := m4.release (fr3.next.jump 2), made := k4, stack := [], status := .ret none } :=
      step_ret_none' (by simp [fr3, d1, fr1, fr, reserveFn])
    have hR : P.run orc (3 + (n4 + 3)) (reserveFn.call m [.ptr pb off 0, .int c] k) =
        { mem := m4.release (fr3.next.jump 2), made := k4, stack := [], status := .ret none } := by
      rw [hrun, run_add, hs4, run_three, stepR, stepG, stepE]
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    -- The frame's locals are below `m2.next`, the new storage from there on.
    have locs : ∀ b ∈ (fr3.next.jump 2).locals, m.next ≤ b ∧ b < m2.next := fun b hb => ⟨I2.above b hb, I2.below b hb⟩
    have rel : ∀ b, (b < m.next ∨ m2.next ≤ b) → (m4.release (fr3.next.jump 2)).blocks b = m4.blocks b := fun b hb =>
      Mem.release_other _ _ fun hm => by have := locs b hm; omega
    have owns2 : ∀ b, Owns m2 pb off b ↔ Owns m pb off b := fun b => by
      unfold Owns; rw [I2.keeps.read pb _ 0 .ptr plt id (by simp)]
    have hv' : VecAt (m4.release (fr3.next.jump 2)) pb off { raw := grownRaw v c, size := v.size } l :=
      hv.of_eq (rel pb (Or.inl plt)) fun hb ow => rel hb (Or.inr (ownsGe hb ow))
    refine ⟨⟨_, reserve_grown h.rep gt, hv', ?_, ?_, fun _ hb ow => ?_, fun _ hb ow => ?_, fun le => absurd gt (by omega),
      (fresh4.release _), fun b le alv => ?_, ?_⟩, fun _ _ _ e => by cases e⟩
    · rw [read_of_block_eq (rel pb (Or.inl plt)), rq4, I2.keeps.read pb _ 0 .ptr plt id (by simp)]
    · refine (I2.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m pb off) (by simp) (by simp)).trans
        ((kr.mono I2.next).weaken (by simp) fun b o => (owns2 b).1 o) |>.trans (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
    · rw [rel hb (Or.inl ((h.owns_ne ow).2.lt fresh))]; exact freed hb ((owns2 hb).2 ow)
    · have := ownsGe hb (by unfold Owns at ow ⊢; rwa [read_of_block_eq (rel pb (Or.inl plt))] at ow)
      have := I2.next; omega
    · by_cases hm : b ∈ (fr3.next.jump 2).locals
      · rw [Mem.release_local _ _ hm] at alv; cases alv
      · rw [Mem.release_other _ _ hm] at alv
        by_cases lt2 : b < m2.next
        · exfalso
          cases hm2 : (m2.blocks b).alive with
          | true => exact hm (I2.conf b le hm2)
          | false => rw [kr.dead b lt2 hm2] at alv; cases alv
        · show Owns (m4.release (fr3.next.jump 2)) pb off b
          unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact aliveO b (by omega) alv
    · rw [Mem.release_next]; have := I2.next; omega
  · -- Room already: nothing changes but loads.
    have d0 : d = 0 := by simp [d, gt]
    have hR : P.run orc (3 + 1) (reserveFn.call m [.ptr pb off 0, .int c] k) =
        { mem := m2.release fr3, made := k, stack := [], status := .ret none } := by
      rw [hrun, run_one]; exact step_ret_none' (by simp [fr3, d0, fr1, fr, reserveFn])
    refine ⟨_, .ret none, by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := fr3) rfl
    refine ⟨⟨v, by unfold TbcDs.Vec.reserve; rw [ite_eq_left (by omega)]; rfl, h.of_keepsAll kF.all fresh,
      kF.read pb _ 0 .ptr plt id (by simp), kF.weaken (by simp) (by simp), fun h' => absurd h' gt, fun h' => absurd h' gt,
      fun _ => Loads.of_all kF.all freshF nextF deadF, freshF,
      fun b le alv => (by rw [deadF b le] at alv; cases alv), nextF⟩, fun _ _ _ e => by cases e⟩

theorem reserve_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found : P.find reallocateFn.name = some reallocateFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    Triple P reserveFn (ReservePre pb off v l c) (ReservePost pb off v l c) :=
  (reserve_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found pb off v l c).triple
    fun _ _ _ _ _ h => h.1

/-! ## `emplace<int>` and `push` -/

/-- What the model's `push` gives: one more value, the capacity as it was when there was room, grown
otherwise. -/
theorem push_shape {v v' : TbcDs.Vec Int} {l : List Int} (h : v.Rep l) {y : Int} (hp : v.push 16 y = .ok v') :
    v'.size = v.size + 1 ∧
      v'.raw.cap = (if v.size < v.raw.cap then v.raw.cap else TbcDs.Vec.grown 16 v.raw.cap (v.size + 1)) := by
  unfold TbcDs.Vec.push at hp
  by_cases room : v.size < v.raw.cap
  · rw [ite_eq_left room, TbcDs.Raw.construct_ok y room (h.slot_ge (Nat.le_refl _))] at hp
    simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at hp
    subst hp
    exact ⟨rfl, by rw [ite_eq_left room]⟩
  · rw [ite_eq_right room] at hp
    have hcap : v.size + 1 ≤ TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) := TbcDs.Vec.grown_ge _ _ _
    rw [TbcDs.Raw.construct_ok y (r := TbcDs.Raw.fresh _) (by simp [TbcDs.Raw.fresh]; omega) rfl] at hp
    obtain ⟨src', dst', he, -, hcd, -, -⟩ := TbcDs.relocate_ok v.size v.raw
      { (TbcDs.Raw.fresh (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1)) : TbcDs.Raw Int) with
        slot := TbcCore.update (TbcDs.Raw.fresh (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1)) : TbcDs.Raw Int).slot v.size
          (some y) } 0 0
      (fun k hk => ⟨by have := h.2.1; omega, by simpa using h.slot_lt hk⟩)
      (fun k hk => ⟨by simp [TbcDs.Raw.fresh]; omega, by simp [TbcCore.update, TbcDs.Raw.fresh]; omega⟩)
    simp only [Res.ok_bind, he, Res.pure_eq, Res.ok.injEq] at hp
    subst hp
    exact ⟨rfl, by rw [ite_eq_right room, hcd]; rfl⟩

/-- What `emplace<int>(int&&)` needs: a fresh memory; `this` designating a `Vec`; and the argument
designating `y`, an `int`, in a block apart from the `Vec`'s and its storage's. -/
def EmplacePre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (q : Value) (y : Int) (m : Mem) (vs : List Value) :
    Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, q] ∧ VecAt m pb off v l ∧ m.read q i32 = some (.int y) ∧ i32.admits (.int y) = true ∧
    m.CanRead q ∧ ∀ qb qo qt, q = .ptr qb qo qt → qb ≠ pb ∧ ∀ hb, Owns m pb off hb → qb ≠ hb

/-- On a return, the `Vec` is modeled by what `Vec.push` gives, holding the list with `y` appended, its
allocator as it was, and the result points to the new last value; with room its storage is the old one and
nothing from `m.next` on is alive, without room it is new storage, the only block alive from `m.next` on,
with the old one freed; nothing else below the call changed but the `Vec`'s 32 bytes. Only without room
does it unwind, with the `Vec` as it was and nothing allocated: `std::bad_alloc` on `malloc`'s null when the
grown capacity's bytes fit `PTRDIFF_MAX`, `std::bad_array_new_length` when they pass it. `TbcDs`'s `push`
cannot fail, so that half is new specification. It never traps. -/
def EmplacePost (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (y : Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some r), m' => ∃ v' hb, v.push 16 y = .ok v' ∧ VecAt m' pb off v' (l ++ [y]) ∧ Owns m' pb off hb ∧
      ((v.size < v.raw.cap ∧ Owns m pb off hb ∧ m'.DeadFrom m.next) ∨ (v.raw.cap ≤ v.size ∧ m.next ≤ hb)) ∧
      r = .ptr hb (4 * v.size) 0 ∧ m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (∀ hb', Owns m pb off hb' → hb' ≠ hb → (m'.blocks hb').alive = false) ∧ m'.Fresh ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → b = hb) ∧ m.next ≤ m'.next
  | .unwind e, m' => v.raw.cap ≤ v.size ∧
      ((e = "std::bad_alloc" ∧ TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount) ∨
        (e = "std::bad_array_new_length" ∧ maxCount < TbcDs.Vec.grown 16 v.raw.cap (v.size + 1))) ∧
      VecAt m' pb off v l ∧ KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

theorem add_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) (hab : a + b < 2 ^ 64) :
    TbcCore.BinOp.eval .add ⟨64, false⟩ a b = .ok ((a + b : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  have e3 : ((a : Int) + b) % 2 ^ 64 = ((a + b : Nat) : Int) := by
    rw [← Int.natCast_add]; exact Int.emod_eq_of_lt (Int.natCast_nonneg _) (by omega)
  simp only [TbcCore.BinOp.eval]
  simp only [TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2, e3]

set_option maxHeartbeats 3200000 in
/-- `emplace<int>`'s triple, and under an oracle that `Grants` it throws only when the grown count passes the
maximum. -/
theorem emplaceV_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_b : P.find backMutFn.name = some backMutFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (q : Value) (y : Int) :
    TripleO P emplaceFn_2 (EmplacePre pb off v l q y)
      (fun o m vs r m' => EmplacePost pb off v l y m vs r m' ∧
        (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, rqy, ay, cq, qap⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨n, root, fits⟩ := h.root
  obtain ⟨sle, clt⟩ := h.size_lt
  obtain ⟨qb, qo, qt, rfl⟩ := cq.ptr
  have qlt : qb < m.next := fresh.lt_of_canRead cq
  obtain ⟨qpb, qhb⟩ := qap qb qo qt rfl
  have acc : emplaceFn_2.accepts [.ptr pb off 0, .ptr qb qo qt] = true := by
    simp [Func.accepts, emplaceFn_2, MemTy.admits]
  let mE := (m.allocLocals emplaceFn_2.locals [.ptr pb off 0, .ptr qb qo qt]).1
  let fr := entry emplaceFn_2 m
  have nextE : mE.next = m.next + 15 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr qb qo qt) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have rdI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → ∀ b o t ty, b < m.next →
      m'.read (.ptr b o t) ty = m.read (.ptr b o t) ty :=
    fun m' l' I b o t ty lt => I.keeps.read b o t ty lt id (by simp)
  have rootI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → m'.Root pb n :=
    fun m' l' I => I.keeps.root pb n plt id root
  have canI : ∀ (m' : Mem) (l' : List Nat), Inv [] (fun _ => False) m m' l' → m'.CanRead (.ptr qb qo qt) :=
    fun m' l' I => I.keeps.can qb qo qt qlt id (by simp) cq
  -- `live 2`, `size_ < capacity_` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, emplaceFn_2]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := bool)
    (by simp [fr, emplaceFn_2]) h2 (by simp [fr, emplaceFn_2])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» bool.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) .ptr (.ptr qb qo qt) := v1.live (by decide) (by nx) (by nx)
  obtain ⟨m1a, opA, hlA, -, nxA, -, -⟩ := operand_field v01.loc v01.own v01.read ((rootI _ _ I1).canRead off)
    (by rw [rdI _ _ I1 _ _ _ _ plt]; exact h.size)
  obtain ⟨m1b, opB, hlB, -, nxB, -, -⟩ := operand_field (v01.of_load hlA).loc (v01.of_load hlA).own
    (v01.of_load hlA).read ((rootI _ _ (I1.load hlA)).canRead off) (by rw [rdI _ _ (I1.load hlA) _ _ _ _ plt]; exact h.cap)
  let d : Int := if v.size < v.raw.cap then 1 else 0
  obtain ⟨m2, hw2, v22, o2, n2, f2, a2⟩ := (((live_slot h2 (by simp [fr, emplaceFn_2]) :
    Slot m1 fr1 2 mE.next bool).of_load hlA).of_load hlB).store (v := .int d) (by simp only [d]; split <;> rfl)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr1], status := .running } =
      { mem := m2, made := k, stack := [fr1.next], status := .running } :=
    step_stmt (by simp [fr1, fr, emplaceFn_2]) (by simp)
      (exec_assign (rvalue_binop' (op := .lt) (ty := ⟨64, false⟩) (int_of_operand opA) (int_of_operand opB)
        (lt_eval (by omega) (by omega))) hw2)
  have I2 : Inv [] (fun _ => False) m m2 fr1.locals :=
    ((I1.load hlA).load hlB).local_ (fun b lt => o2 b (by nx)) (f2 ((I1.load hlA).load hlB).fresh) a2 (by nx)
  have v02 : Val m2 fr1.next 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    (((v01.of_load hlA).of_load hlB).of_block_eq (o2 _ (by nx))).next
  have v12 : Val m2 fr1.next 1 (m.next + 1) .ptr (.ptr qb qo qt) :=
    (((v11.of_load hlA).of_load hlB).of_block_eq (o2 _ (by nx))).next
  let fr3 := fr1.next.jump (if d = 0 then 2 else 1)
  have step3 : P.step orc { mem := m2, made := k, stack := [fr1.next], status := .running } =
      { mem := m2, made := k, stack := [fr3], status := .running } :=
    step_branch' (by simp [fr1, fr, emplaceFn_2]) v22.next.int
  have hrun : ∀ j, P.run orc (3 + j) (emplaceFn_2.call m [.ptr pb off 0, .ptr qb qo qt] k) =
      P.run orc j { mem := m2, made := k, stack := [fr3], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_three, step1, step2, step3]
  obtain ⟨v', hpush, rep'⟩ := TbcDs.Vec.push_rep h.rep 16 y
  obtain ⟨sz', cap'⟩ := push_shape h.rep hpush
  obtain ⟨q0, rq0, adq0⟩ := h.memory
  obtain ⟨it, ri, hi⟩ := h.items
  by_cases room : v.size < v.raw.cap
  · -- Room: the value is constructed in place.
    have d1 : d = 1 := by simp [d, room]
    obtain ⟨hb, rfl, hne, ha⟩ : ∃ hb, it = .ptr hb 0 0 ∧ hb ≠ pb ∧ HeapArr m hb v.raw := by
      rcases hi with ⟨-, c0⟩ | hi
      · omega
      · exact hi
    have hlt := ha.lt fresh
    have qhb' := qhb hb ri
    have h3 : fr3.locals[3]? = some (m.next + 3) := by simp [fr3, fr1, fr, emplaceFn_2]
    have step4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr3) (m := m2) (ty := .ptr)
      (by simp [fr3, d1, fr1, fr, emplaceFn_2]) h3 (by simp [fr3, fr1, fr, emplaceFn_2])
    let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m3 : m3.next = m2.next + 1 := by simp [m3]
    let fr4 : Frame := { fr3 with locals := fr3.locals.set 3 m2.next }.next
    have I3 : Inv [] (fun _ => False) m m3 fr4.locals := I2.live h3 _
    have h4 : fr4.locals[4]? = some (m.next + 4) := by simp [fr4, fr3, fr1, fr, emplaceFn_2]
    have step5 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr4) (m := m3) (ty := .ptr)
      (by simp [fr4, fr3, d1, fr1, fr, emplaceFn_2]) h4 (by simp [fr4, fr3, fr1, fr, emplaceFn_2])
    let m4 := (m3.endBlock (m.next + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m4 : m4.next = m3.next + 1 := by simp [m4]
    let fr5 : Frame := { fr4 with locals := fr4.locals.set 4 m3.next }.next
    have I4 : Inv [] (fun _ => False) m m4 fr5.locals := I3.live h4 _
    have s34 : Slot m4 fr5 3 m2.next .ptr :=
      (live_slot h3 (by simp [fr3, fr1, fr, emplaceFn_2]) : Slot m3 fr4 3 m2.next .ptr).live (by decide) (by nx) (by nx)
    have v04 : Val m4 fr5 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((v02.jump _).live (by decide) (by nx) (by nx)).live (by decide) (by nx) (by nx)
    have v14 : Val m4 fr5 1 (m.next + 1) .ptr (.ptr qb qo qt) :=
      ((v12.jump _).live (by decide) (by nx) (by nx)).live (by decide) (by nx) (by nx)
    obtain ⟨m4a, opI, hlI, -, nxI, -, othI⟩ := operand_field v04.loc v04.own v04.read ((rootI _ _ I4).canRead off)
      (by rw [rdI _ _ I4 _ _ _ _ plt]; exact ri)
    obtain ⟨m4b, opS, hlS, -, nxS, -, othS⟩ := operand_field (v04.of_load hlI).loc (v04.of_load hlI).own
      (v04.of_load hlI).read ((rootI _ _ (I4.load hlI)).canRead off) (by rw [rdI _ _ (I4.load hlI) _ _ _ _ plt]; exact h.size)
    have ha4 : HeapArr m4b hb v.raw := ((ha.of_keepsOut I4.keeps hlt id (by simp)).of_eq (othI hb hne)).of_eq (othS hb hne)
    have off4 : m4b.offset (.ptr hb 0 0) (v.size : Int) 4 = .ok (.ptr hb (0 + v.size * 4) 0) :=
      offset_scaled _ 4 ha4.own.1 (by rw [ha4.size]; omega)
    obtain ⟨m5, hw5, v45, o5, n5, f5, a5⟩ := ((live_slot h4 (by simp [fr4, fr3, fr1, fr, emplaceFn_2]) :
      Slot m4 fr5 4 m3.next .ptr).of_load hlI |>.of_load hlS).store (v := .ptr hb (0 + v.size * 4) 0) rfl
    have step6 : P.step orc { mem := m4, made := k, stack := [fr5], status := .running } =
        { mem := m5, made := k, stack := [fr5.next], status := .running } :=
      step_stmt (by simp [fr5, fr4, fr3, d1, fr1, fr, emplaceFn_2]) (by simp)
        (exec_assign (rvalue_offset' opI (int_of_operand opS) off4) hw5)
    have I5 : Inv [] (fun _ => False) m m5 fr5.locals :=
      ((I4.load hlI).load hlS).local_ (fun b lt => o5 b (by nx)) (f5 ((I4.load hlI).load hlS).fresh) a5 (by nx)
    have ha5 : HeapArr m5 hb v.raw := ha4.of_eq (o5 hb (by nx))
    -- `std::construct_at(items_ + size_, value)`.
    have v15 : Val m5 fr5.next 1 (m.next + 1) .ptr (.ptr qb qo qt) :=
      (((v14.of_load hlI).of_load hlS).of_block_eq (o5 _ (by nx))).next
    have ev5 : m5.operands fr5.next [.copy (.var 4), .copy (.var 1)] = .ok (m5, [(.ptr hb (0 + v.size * 4) 0), .ptr qb qo qt]) := by
      have v4' : Val m5 fr5.next 4 m3.next .ptr (.ptr hb (0 + v.size * 4) 0) := v45.next
      simp only [Mem.operands, v4'.operand, v15.operand, Res.ok_bind, Res.pure_eq]
    have preC : TbcHeap.Lowered.OptionInt.ConstructPre (.ptr hb (0 + v.size * 4) 0) (.ptr qb qo qt) y m5
        [(.ptr hb (0 + v.size * 4) 0), .ptr qb qo qt] :=
      ⟨I5.fresh, rfl, Mem.Root.canWrite ha5.own.root _, fun _ _ _ e => by cases e; rw [ha5.size]; omega,
        by rw [rdI _ _ I5 _ _ _ _ qlt]; exact rqy, ay, canI _ _ I5, fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact Ne.symm qhb'⟩
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := { mem := m5, made := k, stack := [fr5.next], status := .running })
      (dest := some (.var 3)) (TbcHeap.Lowered.OptionInt.construct_at_correct P (.ptr hb (0 + v.size * 4) 0) (.ptr qb qo qt) y) rfl rfl
      (by simp [fr5, fr4, fr3, d1, fr1, fr, emplaceFn_2, construct_atFn]) ev5 found_c preC
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv6 =>
    obtain ⟨rfl, ry6, wr6⟩ := hp6
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    have I6 : Inv [] (· = hb) m m6 fr5.locals :=
      (I5.weaken (by simp) (by simp)).call (KeepsOut.of_keeps_in wr6.keeps fun _ _ _ e => by cases e; rfl) wr6.dead
        wr6.fresh wr6.next
    obtain ⟨m7, hw7, v37, o7, n7, f7, a7⟩ := ((((s34.of_load hlI).of_load hlS).of_block_eq (o5 _ (by nx))).next.of_keeps
      wr6.keeps (by nx)).store
      (v := (.ptr hb (0 + v.size * 4) 0)) rfl
    have stepR6 : P.step orc { mem := m6, made := k6, stack := [fr5.next], status := .ret (some (.ptr hb (0 + v.size * 4) 0)) } =
        { mem := m7, made := k6, stack := [fr5.next.next], status := .running } :=
      step_resume_some (g := construct_atFn.name) (args := [.copy (.var 4), .copy (.var 1)])
        (by simp [fr5, fr4, fr3, d1, fr1, fr, emplaceFn_2, construct_atFn]) hw7
    have I7 : Inv [] (· = hb) m m7 fr5.locals := I6.local_ (fun b lt => o7 b (by nx)) (f7 I6.fresh) a7 (by nx)
    -- `++size_`.
    let fr7 := fr5.next.next
    have v07 : Val m7 fr7 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((((v04.of_load hlI).of_load hlS).of_block_eq (o5 _ (by nx))).next.of_keeps wr6.keeps (by nx)
        (fun _ _ _ e => by cases e; nx)).of_block_eq (o7 _ (by nx))).next
    have nhb : ¬(pb = hb) := fun e => hne e.symm
    have root7 : m7.Root pb n := I7.keeps.root pb n plt nhb root
    have rs7 : m7.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
      rw [I7.keeps.read pb _ 0 u64 plt nhb (by simp)]; exact h.size
    obtain ⟨m7a, opZ, hlZ, rdZ, nxZ, -, othZ⟩ := operand_field v07.loc v07.own v07.read (root7.canRead off) rs7
    obtain ⟨m8, hw8, hs8, rd8, root8, n8, o8⟩ := field_store (k := 16) (ty := u64) (v := .int ((v.size + 1 : Nat) : Int))
      (v07.of_load hlZ) (load_keeps_root hlZ root7) (by simp [u64_width]; omega)
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have step8 : P.step orc { mem := m7, made := k6, stack := [fr7], status := .running } =
        { mem := m8, made := k6, stack := [fr7.next], status := .running } :=
      step_stmt (by simp [fr7, fr5, fr4, fr3, d1, fr1, fr, emplaceFn_2]) (by simp)
        (exec_assign (rvalue_binop' (int_of_operand opZ) (int_const 1) (add_eval (b := 1) (by omega) (by omega) (by omega)))
          hw8)
    have I8 : Inv [(.ptr pb off 0, 32)] (· = hb) m m8 fr5.locals :=
      ((I7.weaken (by simp) (by simp)).load hlZ).store (p := .ptr pb off 0) (n := 32) hs8 (by simp)
        (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
    have stepE : P.step orc { mem := m8, made := k6, stack := [fr7.next], status := .running } =
        { mem := m8.release fr7.next, made := k6, stack := [], status := .ret (some (.ptr hb (0 + v.size * 4) 0)) } :=
      step_ret' (by simp [fr7, fr5, fr4, fr3, d1, fr1, fr, emplaceFn_2])
        (((v37.next.of_load hlZ).of_block_eq (o8 _ (by nx))).next).operand
    have hR : P.run orc (3 + (1 + (1 + (1 + (n6 + (1 + (1 + 1))))))) (emplaceFn_2.call m [.ptr pb off 0, .ptr qb qo qt] k) =
        { mem := m8.release fr7.next, made := k6, stack := [], status := .ret (some (.ptr hb (0 + v.size * 4) 0)) } := by
      rw [hrun, run_add, run_one, step4, run_add, run_one, step5, run_add, run_one, step6, run_add, hs6, run_add, run_one,
        stepR6, run_two, step8, stepE]
    refine ⟨_, .ret (some (.ptr hb (0 + v.size * 4) 0)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I8.release (fr := fr7.next) rfl
    have relF : ∀ b, b < m.next → (m8.release fr7.next).blocks b = m8.blocks b := fun b lt => release_low I8.above lt
    -- The storage, with the new value in slot `size`.
    have ha6 : HeapArr m6 hb v'.raw := by
      refine ⟨wr6.keeps.own hb (by nx) ha5.own, by rw [wr6.keeps.kind hb (by nx)]; exact ha5.heap,
        by rw [(wr6.keeps.root hb _ (by nx) ha5.own.root).2.1, ha5.size, cap', ite_eq_left room], fun i x lt hx => ?_⟩
      have hx' := rep'.2.2 i
      rw [hx] at hx'
      by_cases ei : i = v.size
      · subst ei
        rw [List.getElem?_append_right (by have := h.rep.1; omega), h.rep.1] at hx'
        simp at hx'
        subst hx'
        refine ⟨by rw [show 4 * v.size = 0 + v.size * 4 by omega]; exact ry6, ay⟩
      · have il : i < v.size := by
          rcases Nat.lt_or_ge i v.size with h' | h'
          · exact h'
          · have := rep'.1; rw [sz'] at this
            have := h.rep.1
            rw [List.getElem?_eq_none (by simp; omega)] at hx'; cases hx'
        rw [List.getElem?_append_left (by rw [← h.rep.1]; exact il), ← h.rep.2.2 i] at hx'
        obtain ⟨rx, ax⟩ := ha5.slot i x (by omega) hx'.symm
        refine ⟨?_, ax⟩
        rw [wr6.keeps.read hb _ 0 i32 (by nx) fun _ _ _ e => by cases e; rw [i32_width]; exact Or.inr (by omega)]
        exact rx
    have haF : HeapArr (m8.release fr7.next) hb v'.raw :=
      ((ha6.of_eq (o7 hb (by nx))).of_eq (Mem.Own.load_eq (ha6.of_eq (o7 hb (by nx))).own hlZ)).of_eq
        ((relF hb hlt).trans (o8 hb (by intro e; exact hne e)))
    have rpb : ∀ o ty, o + ty.width ≤ 16 ∨ 24 ≤ o → (m8.release fr7.next).read (.ptr pb (off + o) 0) ty =
        m.read (.ptr pb (off + o) 0) ty := by
      intro o ty ho
      have := ty.width_pos
      rw [read_of_block_eq (relF pb plt), read_store_disjoint hs8 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), rdZ, I7.keeps.read pb _ 0 ty plt nhb (by simp)]
    refine ⟨⟨v', hb, hpush, ⟨rep', ⟨n, Mem.Root.of_block_eq (relF pb plt) root8, fits⟩,
      ⟨q0, by have := rpb 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; rw [this]; exact rq0, adq0⟩,
      ⟨.ptr hb 0 0, by rw [rpb 8 .ptr (by simp [ptr_width])]; exact ri, Or.inr ⟨hb, rfl, hne, haF⟩⟩,
      by rw [read_of_block_eq (relF pb plt), rd8, sz'], by rw [rpb 24 u64 (by simp), cap', ite_eq_left room]; exact h.cap,
      by rw [cap', ite_eq_left room]; exact h.bound⟩, by rw [Owns, rpb 8 .ptr (by simp [ptr_width])]; exact ri, Or.inl ⟨room, ri, deadF⟩,
      by rw [show 0 + v.size * 4 = 4 * v.size by omega],
      by have := rpb 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; exact this,
      kF.weaken (by simp) (fun b e => by subst e; exact ri), fun hb' ow ne => ?_, freshF,
      fun b le alv => (by rw [deadF b le] at alv; cases alv), nextF⟩, fun _ _ _ e => by cases e⟩
    unfold Owns at ow; rw [ri] at ow; cases ow; exact absurd rfl ne
  · -- Full: the value is constructed in grown storage, and the others relocate after it.
    have d0 : d = 0 := by simp [d, room]
    have sc : v.size = v.raw.cap := by omega
    let g := TbcDs.Vec.grown 16 v.raw.cap (v.size + 1)
    have gge : v.size + 1 ≤ g := TbcDs.Vec.grown_ge _ _ _
    have glt : g < 2 ^ 64 := by have := h.size_lt; simp only [g, TbcDs.Vec.grown]; omega
    -- `live 5`, `live 6`, `1` into the latter.
    have h5 : fr3.locals[5]? = some (m.next + 5) := by simp [fr3, fr1, fr, emplaceFn_2]
    have st1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr3) (m := m2) (ty := u64)
      (by simp [fr3, d0, fr1, fr, emplaceFn_2]) h5 (by simp [fr3, fr1, fr, emplaceFn_2])
    let m3 := (m2.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
    have e_m3 : m3.next = m2.next + 1 := by simp [m3]
    let fr4 : Frame := { fr3 with locals := fr3.locals.set 5 m2.next }.next
    have I3 : Inv [] (fun _ => False) m m3 fr4.locals := I2.live h5 _
    have h6 : fr4.locals[6]? = some (m.next + 6) := by simp [fr4, fr3, fr1, fr, emplaceFn_2]
    have st2 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr4) (m := m3) (ty := u64)
      (by simp [fr4, fr3, d0, fr1, fr, emplaceFn_2]) h6 (by simp [fr4, fr3, fr1, fr, emplaceFn_2])
    let m4 := (m3.endBlock (m.next + 6)).alloc (Blk.fresh .«local» u64.width)
    have e_m4 : m4.next = m3.next + 1 := by simp [m4]
    let fr5 : Frame := { fr4 with locals := fr4.locals.set 6 m3.next }.next
    have I4 : Inv [] (fun _ => False) m m4 fr5.locals := I3.live h6 _
    have s54 : Slot m4 fr5 5 m2.next u64 :=
      (live_slot h5 (by simp [fr3, fr1, fr, emplaceFn_2]) : Slot m3 fr4 5 m2.next u64).live (by decide) (by nx) (by nx)
    obtain ⟨m5, hw5, v65, o5, n5, f5, a5⟩ := (live_slot h6 (by simp [fr4, fr3, fr1, fr, emplaceFn_2]) :
      Slot m4 fr5 6 m3.next u64).store (v := .int 1) rfl
    have st3 : P.step orc { mem := m4, made := k, stack := [fr5], status := .running } =
        { mem := m5, made := k, stack := [fr5.next], status := .running } :=
      step_stmt (by simp [fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) (by simp)
        (exec_assign (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by omega))) hw5)
    have I5 : Inv [] (fun _ => False) m m5 fr5.locals := I4.local_ (fun b lt => o5 b (by nx)) (f5 I4.fresh) a5 (by nx)
    -- `live 7`, `size_ + 1` into it.
    let fr6 := fr5.next
    have h7 : fr6.locals[7]? = some (m.next + 7) := by simp [fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have st4 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr6) (m := m5) (ty := u64)
      (by simp [fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) h7 (by simp [fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m6 := (m5.endBlock (m.next + 7)).alloc (Blk.fresh .«local» u64.width)
    have e_m6 : m6.next = m5.next + 1 := by simp [m6]
    let fr7 : Frame := { fr6 with locals := fr6.locals.set 7 m5.next }.next
    have I6 : Inv [] (fun _ => False) m m6 fr7.locals := I5.live h7 _
    have v06 : Val m6 fr7 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((((v02.jump _).live (by decide) (by nx) (by nx)).live (by decide) (by nx) (by nx)).of_block_eq (o5 _ (by nx))).next).live
        (by decide) (by nx) (by nx)
    have v66 : Val m6 fr7 6 m3.next u64 (.int 1) := v65.next.live (by decide) (by nx) (by nx)
    obtain ⟨m6a, opZ, hlZ, -, nxZ, -, -⟩ := operand_field v06.loc v06.own v06.read ((rootI _ _ I6).canRead off)
      (by rw [rdI _ _ I6 _ _ _ _ plt]; exact h.size)
    obtain ⟨m7, hw7, v77, o7, n7, f7, a7⟩ := ((live_slot h7 (by simp [fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) :
      Slot m6 fr7 7 m5.next u64).of_load hlZ).store (v := .int ((v.size + 1 : Nat) : Int))
        (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have st5 : P.step orc { mem := m6, made := k, stack := [fr7], status := .running } =
        { mem := m7, made := k, stack := [fr7.next], status := .running } :=
      step_stmt (by simp [fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) (by simp)
        (exec_assign (rvalue_binop' (int_of_operand opZ) (v66.of_load hlZ).int (add_eval (b := 1) (by omega) (by omega)
          (by omega))) hw7)
    have I7 : Inv [] (fun _ => False) m m7 fr7.locals :=
      (I6.load hlZ).local_ (fun b lt => o7 b (by nx)) (f7 (I6.load hlZ).fresh) a7 (by nx)
    have v07 : Val m7 fr7.next 0 (m.next + 0) .ptr (.ptr pb off 0) := ((v06.of_load hlZ).of_block_eq (o7 _ (by nx))).next
    -- `grownCapacity(size_ + 1)` into `capacity`.
    have ev7 : m7.operands fr7.next [.copy (.var 0), .copy (.var 7)] = .ok (m7, [.ptr pb off 0, .int ((v.size + 1 : Nat) : Int)]) := by
      have v7' : Val m7 fr7.next 7 m5.next u64 (.int ((v.size + 1 : Nat) : Int)) := v77.next
      simp only [Mem.operands, v07.operand, v7'.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨nG, rG, mG, hpG, haG⟩ := call_rule (o := orc) (s := { mem := m7, made := k, stack := [fr7.next], status := .running })
      (dest := some (.var 5)) (grow_correct P pb off v.raw.cap (v.size + 1)) rfl rfl
      (by simp [fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, grownCapacityFn]) ev7 found_g
      ⟨I7.fresh, rfl, ⟨n, rootI _ _ I7, fits⟩, by rw [rdI _ _ I7 _ _ _ _ plt]; exact h.cap, by omega, by omega⟩
    cases rG with
    | trap => exact hpG.elim
    | unwind _ => exact hpG.elim
    | ret rvG =>
    cases rvG with
    | none => exact hpG.elim
    | some wG =>
    obtain ⟨rfl, ldG⟩ := hpG
    obtain ⟨kG, hsG⟩ := haG.ret_ex
    have nG' : m7.next ≤ mG.next := ldG.next
    have IG : Inv [] (fun _ => False) m mG fr7.locals := I7.call (KeepsOut.of_loads ldG (Nat.le_refl _)) ldG.gone ldG.fresh ldG.next
    have s5G : Slot mG fr7.next 5 m2.next u64 :=
      ((((s54.of_block_eq (o5 _ (by nx))).next.live (y := 7) (by decide) (by nx) (by nx)).of_load hlZ).of_block_eq
        (o7 _ (by nx))).next.of_keepsOut (KeepsOut.of_loads (rs := []) (own := fun _ => False) ldG (Nat.le_refl _)) (by nx) id
    obtain ⟨m8, hw8, v58, o8, n8, f8, a8⟩ := s5G.store (v := .int g)
      (by simp [MemTy.admits, TbcCore.IntTy.holds, g, TbcDs.Vec.grown]; omega)
    have stG : P.step orc { mem := mG, made := kG, stack := [fr7.next], status := .ret (some (.int g)) } =
        { mem := m8, made := kG, stack := [fr7.next.next], status := .running } :=
      step_resume_some (g := grownCapacityFn.name) (args := [.copy (.var 0), .copy (.var 7)])
        (by simp [fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, grownCapacityFn]) hw8
    have I8 : Inv [] (fun _ => False) m m8 fr7.locals := IG.local_ (fun b lt => o8 b (by nx)) (f8 IG.fresh) a8 (by nx)
    -- `live 8`, `allocate(capacity)` into it.
    let fr8 := fr7.next.next
    have h8 : fr8.locals[8]? = some (m.next + 8) := by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have st6 := step_live (P := P) (o := orc) (k := kG) (more := []) (fr := fr8) (m := m8) (ty := .ptr)
      (by simp [fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) h8
      (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m9 := (m8.endBlock (m.next + 8)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m9 : m9.next = m8.next + 1 := by simp [m9]
    let fr9 : Frame := { fr8 with locals := fr8.locals.set 8 m8.next }.next
    have I9 : Inv [] (fun _ => False) m m9 fr9.locals := I8.live h8 _
    have tG : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, bx < m7.next → Val m7 fr7.next x bx ty w →
        Val mG fr7.next x bx ty w := fun lt vx =>
      vx.of_keepsOut (KeepsOut.of_loads (rs := []) (own := fun _ => False) ldG (Nat.le_refl _)) lt id (by simp)
    have v09 : Val m9 fr9 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((tG (by nx) v07).of_block_eq (o8 _ (by nx))).next).live (by decide) (by nx) (by nx)
    have v59 : Val m9 fr9 5 m2.next u64 (.int g) := v58.next.live (by decide) (by nx) (by nx)
    have ev9 : m9.operands fr9 [.copy (.var 0), .copy (.var 5)] = .ok (m9, [.ptr pb off 0, .int g]) := by
      simp only [Mem.operands, v09.operand, v59.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨nA, rA, mA, ⟨hpA, granted⟩, haA⟩ := call_rule_oracle (o := orc)
      (s := { mem := m9, made := kG, stack := [fr9], status := .running })
      (dest := some (.var 8)) (valloc_oracle P nf found_a2 pb off g) rfl rfl
      (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, allocateFn]) ev9 found_a
      ⟨I9.fresh, rfl, ⟨n, rootI _ _ I9, by omega⟩, ⟨q0, by rw [← Nat.add_zero off, rdI _ _ I9 _ _ _ _ plt, Nat.add_zero]; exact rq0,
        adq0⟩, glt⟩
    have hrunS : ∀ j, P.run orc (3 + (1 + (1 + (1 + (1 + (1 + (nG + (1 + (1 + (nA + j))))))))))
        (emplaceFn_2.call m [.ptr pb off 0, .ptr qb qo qt] k) =
        P.run orc j (P.run orc nA { mem := m9, made := kG, stack := [fr9], status := .running }) := by
      intro j
      rw [hrun, run_add, run_one, st1, run_add, run_one, st2, run_add, run_one, st3, run_add, run_one, st4, run_add, run_one,
        st5, run_add, hsG, run_add, run_one, stG, run_add, run_one, st6, run_add]
    cases rA with
    | trap => exact hpA.elim
    | unwind e =>
      -- `malloc` gave null: `std::bad_alloc` unwinds out of `emplace`.
      obtain ⟨he, ld⟩ := hpA
      have hsA := haA.unwind_eq
      have e' : (e = "std::bad_alloc" ∧ g ≤ maxCount) ∨ (e = "std::bad_array_new_length" ∧ maxCount < g) :=
        he.symm
      have hU : P.run orc (3 + (1 + (1 + (1 + (1 + (1 + (nG + (1 + (1 + (nA + 0))))))))))
          (emplaceFn_2.call m [.ptr pb off 0, .ptr qb qo qt] k) =
          { mem := mA.release fr9, made := (P.run orc nA { mem := m9, made := kG, stack := [fr9], status := .running }).made,
            stack := [], status := .unwind e } := by
        rw [hrunS, run_zero, hsA, unwindInto_out (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
            emplaceFn_2])]
      refine ⟨_, .unwind e, by rw [hU]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hU]
      have IA : Inv [] (fun _ => False) m mA fr9.locals := I9.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
      obtain ⟨kF, freshF, deadF, nextF⟩ := IA.release (fr := fr9) rfl
      exact ⟨⟨by omega, e', h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, granted⟩
    | ret rvA =>
    cases rvA with
    | none => exact hpA.elim
    | some wA =>
    obtain ⟨-, al⟩ := hpA
    obtain ⟨kA, hsA⟩ := haA.ret_ex
    obtain ⟨hbN, -, rfl, -, -⟩ := al.result
    obtain ⟨IA, leN, ltN, blkN, hnN⟩ := Inv.allocV I9 al
    have nA' : m9.next ≤ mA.next := al.next
    obtain ⟨m10, hw10, v810, o10, n10, f10, a10⟩ := ((live_slot h8 (by
      simp [fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) : Slot m9 fr9 8 m8.next .ptr).of_keepsOut
        (KeepsOut.of_all (rs := []) (own := fun _ => False) al.keeps) (by nx) id).store (v := .ptr hbN 0 0) rfl
    have stA : P.step orc { mem := mA, made := kA, stack := [fr9], status := .ret (some (.ptr hbN 0 0)) } =
        { mem := m10, made := kA, stack := [fr9.next], status := .running } :=
      step_resume_some (g := allocateFn.name) (args := [.copy (.var 0), .copy (.var 5)])
        (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, allocateFn]) hw10
    have I10 : Inv [] (fun _ => False) m m10 (hbN :: fr9.locals) := IA.local_ (fun b lt => o10 b (by nx)) (f10 IA.fresh) a10 (by nx)
    have stG3 : P.step orc { mem := m10, made := kA, stack := [fr9.next], status := .running } =
        { mem := m10, made := kA, stack := [fr9.next.jump 3], status := .running } :=
      step_goto' (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2])
    -- `live 9`, `storage + size_` into it.
    let fr10 := fr9.next.jump 3
    have h9 : fr10.locals[9]? = some (m.next + 9) := by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr,
        emplaceFn_2]
    have st11 := step_live (P := P) (o := orc) (k := kA) (more := []) (fr := fr10) (m := m10) (ty := .ptr)
      (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) h9
      (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m11 := (m10.endBlock (m.next + 9)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m11 : m11.next = m10.next + 1 := by simp [m11]
    let fr11 : Frame := { fr10 with locals := fr10.locals.set 9 m10.next }.next
    have I11 : Inv [] (fun _ => False) m m11 (hbN :: fr11.locals) := I10.live (x := 10) h9 _
    have tA : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, x ≠ 9 → bx ≠ m.next + 9 → bx < m9.next → bx ≠ m8.next →
        Val m9 fr9 x bx ty w → Val m11 fr11 x bx ty w := fun hx h9' lt ne vx =>
      ((((vx.of_keepsOut (KeepsOut.of_all (rs := []) (own := fun _ => False) al.keeps) lt id (by simp)).of_block_eq
        (o10 _ ne)).next.jump 3).live hx h9' (by nx))
    have v011 : Val m11 fr11 0 (m.next + 0) .ptr (.ptr pb off 0) := tA (by decide) (by nx) (by nx) (by nx) v09
    have v811 : Val m11 fr11 8 m8.next .ptr (.ptr hbN 0 0) := ((v810.next.jump 3).live (by decide) (by nx) (by nx))
    obtain ⟨m11a, opS, hlS, -, nxS, -, othS⟩ := operand_field v011.loc v011.own v011.read ((rootI _ _ I11).canRead off)
      (by rw [rdI _ _ I11 _ _ _ _ plt]; exact h.size)
    have bN11 : m11a.blocks hbN = Blk.fresh .heap (4 * g) := by
      rw [othS _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o10 _ (by nx), blkN]
    have ownN : m11a.Own hbN := ⟨by rw [bN11]; rfl, by rw [bN11]; rfl⟩
    have offS : m11a.offset (.ptr hbN 0 0) (v.size : Int) 4 = .ok (.ptr hbN (0 + v.size * 4) 0) :=
      offset_scaled _ 4 ownN.1 (by rw [bN11]; show 0 + v.size * 4 ≤ 4 * g; omega)
    obtain ⟨m12, hw12, v912, o12, n12, f12, a12⟩ := ((live_slot h9 (by
      simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) : Slot m11 fr11 9 m10.next .ptr).of_load hlS).store
        (v := .ptr hbN (0 + v.size * 4) 0) rfl
    have st12 : P.step orc { mem := m11, made := kA, stack := [fr11], status := .running } =
        { mem := m12, made := kA, stack := [fr11.next], status := .running } :=
      step_stmt (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) (by simp)
        (exec_assign (rvalue_offset' (v811.operand) (int_of_operand opS) offS) hw12)
    have I12 : Inv [] (fun _ => False) m m12 (hbN :: fr11.locals) :=
      (I11.load hlS).local_ (fun b lt => o12 b (by nx)) (f12 (I11.load hlS).fresh) a12 (by nx)
    have ownN12 : m12.Own hbN := Mem.Own.of_block_eq (o12 _ (by nx)) ownN
    -- `std::construct_at(storage + size_, value)`.
    have v112 : Val m12 fr11.next 1 (m.next + 1) .ptr (.ptr qb qo qt) :=
      (((tA (by decide) (by nx) (by nx) (by nx) (((((v12.jump _).live (by decide) (by nx) (by nx)).live (by decide) (by nx) (by nx)).of_block_eq
        (o5 _ (by nx))).next.live (by decide) (by nx) (by nx) |>.of_load hlZ |>.of_block_eq (o7 _ (by nx)) |>.next |> tG (by nx)
          |>.of_block_eq (o8 _ (by nx)) |>.next |>.live (by decide) (by nx) (by nx))).of_load hlS).of_block_eq (o12 _ (by nx))).next
    have ev12 : m12.operands fr11.next [.copy (.var 9), .copy (.var 1)] =
        .ok (m12, [.ptr hbN (0 + v.size * 4) 0, .ptr qb qo qt]) := by
      have v9' : Val m12 fr11.next 9 m10.next .ptr (.ptr hbN (0 + v.size * 4) 0) := v912.next
      simp only [Mem.operands, v9'.operand, v112.operand, Res.ok_bind, Res.pure_eq]
    have preC : TbcHeap.Lowered.OptionInt.ConstructPre (.ptr hbN (0 + v.size * 4) 0) (.ptr qb qo qt) y m12
        [.ptr hbN (0 + v.size * 4) 0, .ptr qb qo qt] :=
      ⟨I12.fresh, rfl, Mem.Root.canWrite ownN12.root _, fun _ _ _ e => by
        cases e; rw [o12 _ (by nx), bN11]; show 0 + v.size * 4 + 4 ≤ 4 * g; omega,
        by rw [rdI _ _ I12 _ _ _ _ qlt]; exact rqy, ay, canI _ _ I12,
        fun _ _ _ _ _ _ e e' => by cases e; cases e'; nx⟩
    obtain ⟨nC, rC, mC, hpC, haC⟩ := call_rule (o := orc) (s := { mem := m12, made := kA, stack := [fr11.next], status := .running })
      (dest := none) (TbcHeap.Lowered.OptionInt.construct_at_correct P (.ptr hbN (0 + v.size * 4) 0) (.ptr qb qo qt) y) rfl rfl
      (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2,
          construct_atFn]) ev12 found_c preC
    cases rC with
    | trap => exact hpC.elim
    | unwind _ => exact hpC.elim
    | ret rvC =>
    obtain ⟨-, ryC, wrC⟩ := hpC
    obtain ⟨kC, hsC⟩ := haC.ret_ex
    have nC' : m12.next ≤ mC.next := wrC.next
    have IC : Inv [] (fun _ => False) m mC (hbN :: fr11.locals) :=
      I12.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (wrC.keeps.mono (by nx))
        fun _ _ _ e => by cases e; nx) (fun b lt d' => wrC.keeps.dead b lt d') wrC.dead wrC.fresh wrC.next
    have stRC : P.step orc { mem := mC, made := kC, stack := [fr11.next], status := .ret rvC } =
        { mem := mC, made := kC, stack := [fr11.next.next], status := .running } :=
      step_resume (g := construct_atFn.name) (args := [.copy (.var 9), .copy (.var 1)])
        (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, construct_atFn])
    have stG5 : P.step orc { mem := mC, made := kC, stack := [fr11.next.next], status := .running } =
        { mem := mC, made := kC, stack := [fr11.next.next.jump 5], status := .running } :=
      step_goto' (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2])
    -- The constructed value, and the new block, up to here.
    have bNC : (mC.blocks hbN).alive = true ∧ mC.Own hbN := ⟨(wrC.keeps.own hbN (by nx) ownN12).1, wrC.keeps.own hbN (by nx) ownN12⟩
    -- `live 10`, `items_` into it.
    let fr13 := fr11.next.next.jump 5
    have adit : MemTy.ptr.admits it = true := by rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -⟩ <;> rfl
    have h10 : fr13.locals[10]? = some (m.next + 10) := by
      simp [fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have st14 := step_live (P := P) (o := orc) (k := kC) (more := []) (fr := fr13) (m := mC) (ty := .ptr)
      (by simp [fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) h10
      (by simp [fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m14 := (mC.endBlock (m.next + 10)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m14 : m14.next = mC.next + 1 := by simp [m14]
    let fr14 : Frame := { fr13 with locals := fr13.locals.set 10 mC.next }.next
    have I14 : Inv [] (fun _ => False) m m14 (hbN :: fr14.locals) := IC.live (x := 11) h10 _
    have tC : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, x ≠ 10 → bx ≠ m.next + 10 → bx < m12.next → bx ≠ hbN →
        Val m12 fr11.next x bx ty w → Val m14 fr14 x bx ty w := fun hx h10' lt ne vx =>
      ((vx.of_keeps wrC.keeps lt fun _ _ _ e => by cases e; exact ne).next.jump 5).live hx h10' (by nx)
    have v014 : Val m14 fr14 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      tC (by decide) (by nx) (by nx) (by nx) (((v011.of_load hlS).of_block_eq (o12 _ (by nx))).next)
    have v814 : Val m14 fr14 8 m8.next .ptr (.ptr hbN 0 0) :=
      tC (by decide) (by nx) (by nx) (by nx) (((v811.of_load hlS).of_block_eq (o12 _ (by nx))).next)
    have v514 : Val m14 fr14 5 m2.next u64 (.int g) :=
      tC (by decide) (by nx) (by nx) (by nx) ((((tA (by decide) (by nx) (by nx) (by nx) v59).of_load hlS).of_block_eq
        (o12 _ (by nx))).next)
    obtain ⟨m14a, opI, hlI, -, nxI, -, othI⟩ := operand_field v014.loc v014.own v014.read ((rootI _ _ I14).canRead off)
      (by rw [rdI _ _ I14 _ _ _ _ plt]; exact ri)
    obtain ⟨m15, hw15, v1015, o15, n15, f15, a15⟩ := ((live_slot h10 (by
      simp [fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) : Slot m14 fr14 10 mC.next .ptr).of_load
        hlI).store (v := it) adit
    have st15 : P.step orc { mem := m14, made := kC, stack := [fr14], status := .running } =
        { mem := m15, made := kC, stack := [fr14.next], status := .running } :=
      step_stmt (by simp [fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
          emplaceFn_2]) (by simp)
        (exec_assign (rvalue_use opI) hw15)
    have I15 : Inv [] (fun _ => False) m m15 (hbN :: fr14.locals) :=
      (I14.load hlI).local_ (fun b lt => o15 b (by nx)) (f15 (I14.load hlI).fresh) a15 (by nx)
    -- `live 11`, `size_` into it.
    let fr15 := fr14.next
    have h11 : fr15.locals[11]? = some (m.next + 11) := by
      simp [fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have st16 := step_live (P := P) (o := orc) (k := kC) (more := []) (fr := fr15) (m := m15) (ty := u64)
      (by simp [fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) h11
      (by simp [fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m16 := (m15.endBlock (m.next + 11)).alloc (Blk.fresh .«local» u64.width)
    have e_m16 : m16.next = m15.next + 1 := by simp [m16]
    let fr16 : Frame := { fr15 with locals := fr15.locals.set 11 m15.next }.next
    have I16 : Inv [] (fun _ => False) m m16 (hbN :: fr16.locals) := I15.live (x := 12) h11 _
    have t15 : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, x ≠ 11 → bx ≠ m.next + 11 → bx ≠ mC.next →
        bx < m14.next → Val m14 fr14 x bx ty w → Val m16 fr16 x bx ty w := fun hx h' ne lt vx =>
      (((vx.of_load hlI).of_block_eq (o15 _ ne)).next).live hx h' (by nx)
    have v016 : Val m16 fr16 0 (m.next + 0) .ptr (.ptr pb off 0) := t15 (by decide) (by nx) (by nx) (by nx) v014
    obtain ⟨m16a, opZ2, hlZ2, -, nxZ2, -, othZ2⟩ := operand_field v016.loc v016.own v016.read ((rootI _ _ I16).canRead off)
      (by rw [rdI _ _ I16 _ _ _ _ plt]; exact h.size)
    obtain ⟨m17, hw17, v1117, o17, n17, f17, a17⟩ := ((live_slot h11 (by
      simp [fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) :
        Slot m16 fr16 11 m15.next u64).of_load hlZ2).store (v := .int v.size) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have st17 : P.step orc { mem := m16, made := kC, stack := [fr16], status := .running } =
        { mem := m17, made := kC, stack := [fr16.next], status := .running } :=
      step_stmt (by simp [fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
          emplaceFn_2])
        (by simp) (exec_assign (rvalue_use opZ2) hw17)
    have I17 : Inv [] (fun _ => False) m m17 (hbN :: fr16.locals) :=
      (I16.load hlZ2).local_ (fun b lt => o17 b (by nx)) (f17 (I16.load hlZ2).fresh) a17 (by nx)
    -- `live 12`, `tbc::raw(storage)` into it.
    let fr17 := fr16.next
    have h12 : fr17.locals[12]? = some (m.next + 12) := by
      simp [fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have st18 := step_live (P := P) (o := orc) (k := kC) (more := []) (fr := fr17) (m := m17) (ty := .ptr)
      (by simp [fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
          emplaceFn_2]) h12
      (by simp [fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m18 := (m17.endBlock (m.next + 12)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m18 : m18.next = m17.next + 1 := by simp [m18]
    let fr18 : Frame := { fr17 with locals := fr17.locals.set 12 m17.next }.next
    have I18 : Inv [] (fun _ => False) m m18 (hbN :: fr18.locals) := I17.live (x := 13) h12 _
    have t17 : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, x ≠ 12 → bx ≠ m.next + 12 → bx ≠ m15.next →
        bx < m16.next → Val m16 fr16 x bx ty w → Val m18 fr18 x bx ty w := fun hx h' ne lt vx =>
      (((vx.of_load hlZ2).of_block_eq (o17 _ ne)).next).live hx h' (by nx)
    have v818 : Val m18 fr18 8 m8.next .ptr (.ptr hbN 0 0) :=
      t17 (by decide) (by nx) (by nx) (by nx) (t15 (by decide) (by nx) (by nx) (by nx) v814)
    have ev18 : m18.operands fr18 [.copy (.var 8)] = .ok (m18, [.ptr hbN 0 0]) := by
      simp only [Mem.operands, v818.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨nR1, rR1, mR1, hpR1, haR1⟩ := call_rule (o := orc)
      (s := { mem := m18, made := kC, stack := [fr18], status := .running }) (dest := some (.var 12))
      (raw_correct P (.ptr hbN 0 0)) rfl rfl
      (by simp [fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2,
        rawFn]) ev18 found_r ⟨I18.fresh, rfl, rfl⟩
    cases rR1 with
    | trap => exact hpR1.elim
    | unwind _ => exact hpR1.elim
    | ret rvR1 =>
    cases rvR1 with
    | none => exact hpR1.elim
    | some wR1 =>
    obtain ⟨rfl, unR1⟩ := hpR1
    obtain ⟨kR1, hsR1⟩ := haR1.ret_ex
    have nR1' : m18.next ≤ mR1.next := unR1.next
    have IR1 : Inv [] (fun _ => False) m mR1 (hbN :: fr18.locals) :=
      I18.call (KeepsOut.of_eq unR1.low) unR1.gone unR1.fresh unR1.next
    obtain ⟨m19, hw19, v1219, o19, n19, f19, a19⟩ := ((live_slot h12 (by
      simp [fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) :
        Slot m18 fr18 12 m17.next .ptr).of_block_eq (unR1.low _ (by nx))).store (v := .ptr hbN 0 0) rfl
    have stR1 : P.step orc { mem := mR1, made := kR1, stack := [fr18], status := .ret (some (.ptr hbN 0 0)) } =
        { mem := m19, made := kR1, stack := [fr18.next], status := .running } :=
      step_resume_some (g := rawFn.name) (args := [.copy (.var 8)])
        (by simp [fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2,
          rawFn]) hw19
    have I19 : Inv [] (fun _ => False) m m19 (hbN :: fr18.locals) :=
      IR1.local_ (fun b lt => o19 b (by nx)) (f19 IR1.fresh) a19 (by nx)
    -- `relocate(items_, size_, storage)`.
    let fr19 := fr18.next
    have t18 : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, bx < m18.next → bx ≠ m17.next →
        Val m18 fr18 x bx ty w → Val m19 fr19 x bx ty w := fun lt ne vx =>
      ((vx.of_block_eq (unR1.low _ lt)).of_block_eq (o19 _ ne)).next
    have v10_16 : Val m16 fr16 10 mC.next .ptr it := v1015.next.live (by decide) (by nx) (by nx)
    have v10_18 : Val m18 fr18 10 mC.next .ptr it :=
      (((v10_16.of_load hlZ2).of_block_eq (o17 _ (by nx))).next).live (by decide) (by nx) (by nx)
    have v1019 : Val m19 fr19 10 mC.next .ptr it := t18 (by nx) (by nx) v10_18
    have v1119 : Val m19 fr19 11 m15.next u64 (.int v.size) :=
      t18 (by nx) (by nx) (v1117.next.live (by decide) (by nx) (by nx))
    have ev19 : m19.operands fr19 [.copy (.var 10), .copy (.var 11), .copy (.var 12)] =
        .ok (m19, [it, .int v.size, .ptr hbN 0 0]) := by
      have v12' : Val m19 fr19 12 m17.next .ptr (.ptr hbN 0 0) := v1219.next
      simp only [Mem.operands, v1019.operand, v1119.operand, v12'.operand, Res.ok_bind, Res.pure_eq]
    have bN19 : m19.Own hbN ∧ (m19.blocks hbN).kind = .heap ∧ (m19.blocks hbN).size = 4 * g := by
      have e : m19.blocks hbN = mC.blocks hbN := by
        rw [o19 _ (by nx), unR1.low _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o17 _ (by nx),
          othZ2 _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o15 _ (by nx), othI _ (by nx),
          Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
      refine ⟨Mem.Own.of_block_eq e bNC.2, by rw [e, wrC.keeps.kind hbN (by nx), o12 _ (by nx), bN11]; rfl,
        by rw [e, (wrC.keeps.root hbN _ (by nx) ownN12.root).2.1, o12 _ (by nx), bN11]; rfl⟩
    have preR : RelocPre it (.ptr hbN 0 0) v.size m19 [it, .int v.size, .ptr hbN 0 0] := by
      refine ⟨I19.fresh, rfl, adit, rfl, by omega, fun pos => ?_⟩
      rcases hi with ⟨rfl, c0⟩ | ⟨hbO, rfl, ne, ha⟩
      · omega
      · have ha19 : HeapArr m19 hbO v.raw := ha.of_keepsOut I19.keeps (ha.lt fresh) id (by simp)
        have hON : hbO ≠ hbN := by have := ha.lt fresh; nx
        exact ⟨hbO, 0, 0, hbN, 0, 0, rfl, rfl, hON, ha19.own.root.canRead 0, Mem.Root.canWrite bN19.1.root 0,
          by rw [ha19.size]; omega, by rw [bN19.2.2]; omega⟩
    obtain ⟨nL, rL, mL, hpL, haL⟩ := call_rule (o := orc)
      (s := { mem := m19, made := kR1, stack := [fr19], status := .running }) (dest := none)
      (reloc_correct P nm it (.ptr hbN 0 0) v.size) rfl rfl
      (by simp [fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
        emplaceFn_2, relocateFn]) ev19 found_l preR
    cases rL with
    | trap => exact hpL.elim
    | unwind _ => exact hpL.elim
    | ret rvL =>
    cases rvL with
    | some _ => exact hpL.elim
    | none =>
    obtain ⟨kL, hsL⟩ := haL.ret_ex
    obtain ⟨cpL, krL, wrL, freshL, deadL, nextL⟩ := hpL
    have IL : Inv [] (fun _ => False) m mL (hbN :: fr18.locals) :=
      I19.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (krL.mono (by nx)) fun _ _ _ e => by cases e; nx)
        (fun b lt d' => krL.dead b lt d') deadL freshL nextL
    have stRL : P.step orc { mem := mL, made := kL, stack := [fr19], status := .ret none } =
        { mem := mL, made := kL, stack := [fr19.next], status := .running } :=
      step_resume (g := relocateFn.name) (args := [.copy (.var 10), .copy (.var 11), .copy (.var 12)])
        (by simp [fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
          emplaceFn_2, relocateFn])
    -- The new storage: the old values copied, and the new one past them.
    have haL : HeapArr mL hbN v'.raw := by
      refine ⟨krL.own hbN (by nx) bN19.1, by rw [krL.kind hbN (by nx)]; exact bN19.2.1,
        by rw [(krL.root hbN _ (by nx) bN19.1.root).2.1, bN19.2.2, cap', ite_eq_right room], fun i x lt hx => ?_⟩
      have hx' := rep'.2.2 i
      rw [hx] at hx'
      by_cases ei : i = v.size
      · subst ei
        rw [List.getElem?_append_right (by have := h.rep.1; omega), h.rep.1] at hx'
        simp at hx'
        subst hx'
        refine ⟨?_, ay⟩
        rw [krL.read hbN _ 0 i32 (by nx) fun _ _ _ e => by cases e; exact Or.inr (Or.inr (by omega))]
        have e19 : m19.blocks hbN = mC.blocks hbN := by
          rw [o19 _ (by nx), unR1.low _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o17 _ (by nx),
            othZ2 _ (by nx), Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx), o15 _ (by nx), othI _ (by nx),
            Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
        rw [read_of_block_eq e19, show 4 * v.size = 0 + v.size * 4 by omega]
        exact ryC
      · have il : i < v.size := by
          rcases Nat.lt_or_ge i v.size with h' | h'
          · exact h'
          · have := rep'.1; rw [sz'] at this
            have := h.rep.1
            rw [List.getElem?_eq_none (by simp; omega)] at hx'; cases hx'
        rw [List.getElem?_append_left (by rw [← h.rep.1]; exact il), ← h.rep.2.2 i] at hx'
        rcases hi with ⟨rfl, c0⟩ | ⟨hbO, rfl, ne, ha⟩
        · omega
        · have ha19 : HeapArr m19 hbO v.raw := ha.of_keepsOut I19.keeps (ha.lt fresh) id (by simp)
          obtain ⟨rx, ax⟩ := ha19.slot i x (by omega) hx'.symm
          refine ⟨?_, ax⟩
          have := cpL hbO 0 0 hbN 0 0 rfl rfl (4 * i) i32 (by rw [i32_width]; omega)
          simp only [Nat.zero_add] at this
          rw [this]; exact rx
    -- `deallocate(items_, capacity_)`.
    let fr20 := fr19.next
    have v020 : Val mL fr20 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      ((t18 (by nx) (by nx) ((((v016.of_load hlZ2).of_block_eq (o17 _ (by nx))).next).live (by decide) (by nx)
        (by nx))).of_keeps krL (by nx) (fun _ _ _ e => by cases e; nx)).next
    obtain ⟨mLa, opA2, hlA2, -, nxA2, -, othA2⟩ := operand_field v020.loc v020.own v020.read ((rootI _ _ IL).canRead off)
      (by rw [rdI _ _ IL _ _ _ _ plt]; exact ri)
    obtain ⟨mLb, opB2, hlB2, -, nxB2, -, othB2⟩ := operand_field (v020.of_load hlA2).loc (v020.of_load hlA2).own
      (v020.of_load hlA2).read ((rootI _ _ (IL.load hlA2)).canRead off) (by rw [rdI _ _ (IL.load hlA2) _ _ _ _ plt]; exact h.cap)
    have evD : mL.operands fr20 [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)] =
        .ok (mLb, [.ptr pb off 0, it, .int v.raw.cap]) := by
      simp only [Mem.operands, v020.operand, opA2, opB2, Res.ok_bind, Res.pure_eq]
    have IB : Inv [] (fun _ => False) m mLb (hbN :: fr18.locals) := (IL.load hlA2).load hlB2
    have preD : DeallocPre pb off it v.raw.cap mLb [.ptr pb off 0, it, .int v.raw.cap] := by
      refine ⟨IB.fresh, rfl, ⟨n, rootI _ _ IB, by omega⟩, ⟨q0, (by
        rw [← Nat.add_zero off, rdI _ _ IB _ _ _ _ plt, Nat.add_zero]; exact rq0), adq0⟩, by omega, ?_, ?_⟩
      · rcases hi with ⟨rfl, -⟩ | ⟨hbO, rfl, ne, ha⟩
        · exact Or.inl rfl
        · have haB : HeapArr mLb hbO v.raw := ha.of_keepsOut IB.keeps (ha.lt fresh) id (by simp)
          exact Or.inr ⟨hbO, 0, rfl, haB.heap, Mem.Root.canWrite haB.own.root 0⟩
      · intro hb t e
        rcases hi with ⟨rfl, -⟩ | ⟨hbO, rfl, ne, ha⟩
        · cases e
        · cases e; exact ne
    obtain ⟨nD, rD, mD, hpD, haD⟩ := call_rule (o := orc)
      (s := { mem := mL, made := kL, stack := [fr20], status := .running }) (dest := none)
      (dealloc_correct P nfr found_f2 pb off it v.raw.cap) rfl rfl
      (by simp [fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
        emplaceFn_2, deallocateFn]) evD found_d preD
    cases rD with
    | trap => exact hpD.elim
    | unwind _ => exact hpD.elim
    | ret rvD =>
    cases rvD with
    | some _ => exact hpD.elim
    | none =>
    obtain ⟨kD, hsD⟩ := haD.ret_ex
    obtain ⟨kdD, freedD, freshD, deadD, nextD⟩ := hpD
    have gone_owns : ∀ b, Gone it b → Owns m pb off b := fun b gg => by
      obtain ⟨o', t, e⟩ := gg
      rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, -⟩
      · cases e
      · cases e; exact ri
    have ID : Inv [] (Owns m pb off) m mD (hbN :: fr18.locals) :=
      (IB.weaken (by simp) (by simp)).call (kdD.weaken (by simp) gone_owns) deadD freshD nextD
    have stRD : P.step orc { mem := mD, made := kD, stack := [fr20], status := .ret none } =
        { mem := mD, made := kD, stack := [fr20.next], status := .running } :=
      step_resume (g := deallocateFn.name) (args := [.copy (.var 0), .copy (.«at» 0 8 .ptr), .copy (.«at» 0 24 u64)])
        (by simp [fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr,
          emplaceFn_2, deallocateFn])
    have ngl : ∀ b, m.next ≤ b → ¬Gone it b := fun b le gg => by
      obtain ⟨_, _, e⟩ := gg
      rcases hi with ⟨rfl, -⟩ | ⟨hb, rfl, -, ha⟩
      · cases e
      · cases e; have := ha.lt fresh; omega
    have haD : HeapArr mD hbN v'.raw :=
      ((haL.of_eq (Mem.Own.load_eq haL.own hlA2)).of_eq (Mem.Own.load_eq (haL.of_eq (Mem.Own.load_eq haL.own hlA2)).own
        hlB2)).of_keepsOut kdD (by nx) (ngl _ (by nx)) (by simp)
    -- `live 13`, `tbc::raw(storage)` into it.
    let fr21 := fr20.next
    have h13 : fr21.locals[13]? = some (m.next + 13) := by simp [fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13,
        fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have stL13 := step_live (P := P) (o := orc) (k := kD) (more := []) (fr := fr21) (m := mD) (ty := .ptr)
      (by simp [fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3,
          d0, fr1, fr, emplaceFn_2]) h13 (by simp [fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10,
          fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m22 := (mD.endBlock (m.next + 13)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m22 : m22.next = mD.next + 1 := by simp [m22]
    let fr22 : Frame := { fr21 with locals := fr21.locals.set 13 mD.next }.next
    have I22 : Inv [] (Owns m pb off) m m22 (hbN :: fr22.locals) := ID.live (x := 14) h13 _
    have tD : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, x ≠ 13 → bx ≠ m.next + 13 → m.next ≤ bx →
        bx < m19.next → bx ≠ hbN → Val m19 fr19 x bx ty w → Val m22 fr22 x bx ty w := fun hx h' le lt ne vx =>
      (((((vx.of_keeps krL lt fun _ _ _ e => by cases e; exact ne).next.of_load hlA2).of_load hlB2).of_keepsOut kdD
        (by nx) (ngl _ le) (by simp)).next).live hx h' (by nx)
    have v822 : Val m22 fr22 8 m8.next .ptr (.ptr hbN 0 0) := tD (by decide) (by nx) (by nx) (by nx) (by nx) (t18 (by nx) (by nx) v818)
    have v522 : Val m22 fr22 5 m2.next u64 (.int g) :=
      tD (by decide) (by nx) (by nx) (by nx) (by nx) (t18 (by nx) (by nx) (t17 (by decide) (by nx) (by nx) (by nx)
        (t15 (by decide) (by nx) (by nx) (by nx) v514)))
    have v022 : Val m22 fr22 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      tD (by decide) (by nx) (by nx) (by nx) (by nx) (t18 (by nx) (by nx) ((((v016.of_load hlZ2).of_block_eq
        (o17 _ (by nx))).next).live (by decide) (by nx) (by nx)))
    have ev22 : m22.operands fr22 [.copy (.var 8)] = .ok (m22, [.ptr hbN 0 0]) := by
      simp only [Mem.operands, v822.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨nR2, rR2, mR2, hpR2, haR2⟩ := call_rule (o := orc)
      (s := { mem := m22, made := kD, stack := [fr22], status := .running }) (dest := some (.var 13))
      (raw_correct P (.ptr hbN 0 0)) rfl rfl (by simp [fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13,
          fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, rawFn]) ev22 found_r ⟨I22.fresh, rfl, rfl⟩
    cases rR2 with
    | trap => exact hpR2.elim
    | unwind _ => exact hpR2.elim
    | ret rvR2 =>
    cases rvR2 with
    | none => exact hpR2.elim
    | some wR2 =>
    obtain ⟨rfl, unR2⟩ := hpR2
    obtain ⟨kR2, hsR2⟩ := haR2.ret_ex
    have nR2' : m22.next ≤ mR2.next := unR2.next
    have IR2 : Inv [] (Owns m pb off) m mR2 (hbN :: fr22.locals) :=
      I22.call (KeepsOut.of_eq unR2.low) unR2.gone unR2.fresh unR2.next
    obtain ⟨m23, hw23, v1323, o23, n23, f23, a23⟩ := ((live_slot h13 (by
      simp [fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr,
        emplaceFn_2]) :
      Slot m22 fr22 13 mD.next .ptr).of_block_eq (unR2.low _ (by nx))).store (v := .ptr hbN 0 0) rfl
    have stR2 : P.step orc { mem := mR2, made := kR2, stack := [fr22], status := .ret (some (.ptr hbN 0 0)) } =
        { mem := m23, made := kR2, stack := [fr22.next], status := .running } :=
      step_resume_some (g := rawFn.name) (args := [.copy (.var 8)]) (by simp [fr22, fr21, fr20, fr19, fr18, fr17, fr16,
          fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, rawFn]) hw23
    have I23 : Inv [] (Owns m pb off) m m23 (hbN :: fr22.locals) :=
      IR2.local_ (fun b lt => o23 b (by nx)) (f23 IR2.fresh) a23 (by nx)
    -- `items_ = storage`, `capacity_ = capacity`, `++size_`.
    let fr23 := fr22.next
    have tR : ∀ {x : Local} {bx : Nat} {ty : MemTy} {w : Value}, bx < m22.next → bx ≠ mD.next →
        Val m22 fr22 x bx ty w → Val m23 fr23 x bx ty w := fun lt ne vx =>
      ((vx.of_block_eq (unR2.low _ lt)).of_block_eq (o23 _ ne)).next
    have v023 := tR (by nx) (by nx) v022
    have v523 := tR (by nx) (by nx) v522
    have nhb : ¬Owns m pb off pb := fun o => (h.owns_ne o).1 rfl
    have root23 : m23.Root pb n := I23.keeps.root pb n plt nhb root
    have rd23 : ∀ o ty, m23.read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty := fun o ty =>
      I23.keeps.read pb _ 0 ty plt nhb (by simp)
    obtain ⟨m24, hw24, hs24, rd24, root24, n24, o24⟩ := field_store (k := 8) (ty := .ptr) (v := .ptr hbN 0 0) v023 root23
      (by simp [MemTy.width]; omega) rfl
    have st24 : P.step orc { mem := m23, made := kR2, stack := [fr23], status := .running } =
        { mem := m24, made := kR2, stack := [fr23.next], status := .running } :=
      step_stmt (by simp [fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7,
          fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) (by simp) (exec_assign (rvalue_use v1323.next.operand) hw24)
    have I24 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m24 (hbN :: fr22.locals) :=
      (I23.weaken (by simp) (by simp)).store (p := .ptr pb off 0) (n := 32) hs24 (by simp)
        (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
    obtain ⟨m25, hw25, hs25, rd25, root25, n25, o25⟩ := field_store (k := 24) (ty := u64) (v := .int g)
      ((v023.of_block_eq (o24 _ (by nx))).next) root24 (by simp [u64_width]; omega)
      (by simp [MemTy.admits, TbcCore.IntTy.holds, g, TbcDs.Vec.grown]; omega)
    have st25 : P.step orc { mem := m24, made := kR2, stack := [fr23.next], status := .running } =
        { mem := m25, made := kR2, stack := [fr23.next.next], status := .running } :=
      step_stmt (by simp [fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7,
          fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) (by simp) (exec_assign (rvalue_use ((v523.of_block_eq (o24 _ (by nx))).next).operand) hw25)
    have I25 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m25 (hbN :: fr22.locals) :=
      I24.store (p := .ptr pb off 0) (n := 32) hs25 (by simp)
        (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
    let fr25 := fr23.next.next
    have v025 : Val m25 fr25 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v023.of_block_eq (o24 _ (by nx))).next).of_block_eq (o25 _ (by nx))).next
    have rs25 : m25.read (.ptr pb (off + 16) 0) u64 = some (.int v.size) := by
      rw [read_store_disjoint hs25 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width]; omega),
        read_store_disjoint hs24 (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width, ptr_width]; omega), rd23]
      exact h.size
    obtain ⟨m25a, opZ3, hlZ3, rdZ3, nxZ3, -, othZ3⟩ := operand_field v025.loc v025.own v025.read (root25.canRead off) rs25
    obtain ⟨m26, hw26, hs26, rd26, root26, n26, o26⟩ := field_store (k := 16) (ty := u64) (v := .int ((v.size + 1 : Nat) : Int))
      (v025.of_load hlZ3) (load_keeps_root hlZ3 root25) (by simp [u64_width]; omega)
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    have st26 : P.step orc { mem := m25, made := kR2, stack := [fr25], status := .running } =
        { mem := m26, made := kR2, stack := [fr25.next], status := .running } :=
      step_stmt (by simp [fr25, fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8,
          fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) (by simp)
        (exec_assign (rvalue_binop' (int_of_operand opZ3) (int_const 1) (add_eval (b := 1) (by omega) (by omega) (by omega)))
          hw26)
    have I26 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m26 (hbN :: fr22.locals) :=
      (I25.load hlZ3).store (p := .ptr pb off 0) (n := 32) hs26 (by simp)
        (fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact ⟨rfl, by omega, by simp [u64_width]⟩) ⟨_, _, _, rfl⟩
    -- `live 14`, `backMut()` into it.
    let fr26 := fr25.next
    have h14 : fr26.locals[14]? = some (m.next + 14) := by simp [fr26, fr25, fr23, fr22, fr21, fr20, fr19, fr18, fr17,
        fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]
    have stL14 := step_live (P := P) (o := orc) (k := kR2) (more := []) (fr := fr26) (m := m26) (ty := .ptr)
      (by simp [fr26, fr25, fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8,
          fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) h14 (by simp [fr26, fr25, fr23, fr22, fr21, fr20, fr19,
          fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2])
    let m27 := (m26.endBlock (m.next + 14)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have e_m27 : m27.next = m26.next + 1 := by simp [m27]
    let fr27 : Frame := { fr26 with locals := fr26.locals.set 14 m26.next }.next
    have I27 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m27 (hbN :: fr27.locals) := I26.live (x := 15) h14 _
    have v027 : Val m27 fr27 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      (((v025.of_load hlZ3).of_block_eq (o26 _ (by nx))).next).live (by decide) (by nx) (by nx)
    have e27 : ∀ b, b < m26.next → b ≠ m.next + 14 → m27.blocks b = m26.blocks b := fun b lt ne => by
      rw [Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ ne]
    have nPN : hbN ≠ pb := by nx
    have bN27 : m27.blocks hbN = mD.blocks hbN := by
      rw [e27 _ (by nx) (by nx), o26 _ nPN, othZ3 _ nPN, o25 _ nPN, o24 _ nPN, o23 _ (by nx), unR2.low _ (by nx),
        Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
    have rdM : ∀ o ty, o + ty.width ≤ 8 → m27.read (.ptr pb (off + o) 0) ty = m.read (.ptr pb (off + o) 0) ty := by
      intro o ty ho
      have := ty.width_pos
      rw [read_of_block_eq (e27 _ (by nx) (by nx)), read_store_disjoint hs26 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), congrFun rdZ3, read_store_disjoint hs25 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width]; omega), read_store_disjoint hs24 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [ptr_width]; omega), rd23]
    have r8_27 : m27.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbN 0 0) := by
      rw [read_of_block_eq (e27 _ (by nx) (by nx)), read_store_disjoint hs26 (fun _ _ _ _ _ e e' => by
        cases e; cases e'; simp only [u64_width, ptr_width]; omega), congrFun rdZ3, read_store_disjoint hs25
        (fun _ _ _ _ _ e e' => by cases e; cases e'; simp only [u64_width, ptr_width]; omega)]
      exact rd24
    have cap'' : v'.raw.cap = g := by rw [cap', ite_eq_right room]
    have vat27 : VecAt m27 pb off v' (l ++ [y]) := by
      refine ⟨rep', ⟨n, Mem.Root.of_block_eq (e27 _ (by nx) (by nx)) root26, fits⟩,
        ⟨q0, by have := rdM 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; rw [this]; exact rq0, adq0⟩,
        ⟨.ptr hbN 0 0, r8_27, Or.inr ⟨hbN, rfl, nPN, haD.of_eq bN27⟩⟩, ?_, ?_, by rw [cap'']; exact al.small⟩
      · rw [read_of_block_eq (e27 _ (by nx) (by nx)), rd26, sz']
      · rw [read_of_block_eq (e27 _ (by nx) (by nx)), read_store_disjoint hs26 (fun _ _ _ _ _ e e' => by
          cases e; cases e'; simp only [u64_width]; omega), congrFun rdZ3, rd25, cap'']
    have ev27 : m27.operands fr27 [.copy (.var 0)] = .ok (m27, [.ptr pb off 0]) := by
      simp only [Mem.operands, v027.operand, Res.ok_bind, Res.pure_eq]
    obtain ⟨nB, rB, mB, hpB, haB⟩ := call_rule (o := orc)
      (s := { mem := m27, made := kR2, stack := [fr27], status := .running }) (dest := some (.var 14))
      (backMut_correct P found_r pb off v' (l ++ [y])) rfl rfl
      (by simp [fr27, fr26, fr25, fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9,
          fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, backMutFn]) ev27 found_b ⟨I27.fresh, rfl, vat27⟩
    cases rB with
    | trap => exact absurd (hpB.1.symm.trans sz') (by omega)
    | unwind _ => exact hpB.elim
    | ret rvB =>
    cases rvB with
    | none => exact hpB.elim
    | some wB =>
    obtain ⟨-, hbB, owB, rfl, vatB, ldB⟩ := hpB
    have ehb : hbB = hbN := by unfold Owns at owB; rw [r8_27] at owB; cases owB; rfl
    subst ehb
    obtain ⟨kB, hsB⟩ := haB.ret_ex
    have IB2 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m mB (hbB :: fr27.locals) :=
      I27.call (KeepsOut.of_loads ldB (Nat.le_refl _)) ldB.gone ldB.fresh ldB.next
    obtain ⟨m28, hw28, v1428, o28, n28, f28, a28⟩ := ((live_slot h14 (by simp [fr26, fr25, fr23, fr22, fr21, fr20,
        fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr1, fr, emplaceFn_2]) :
      Slot m27 fr27 14 m26.next .ptr).of_keepsOut (KeepsOut.of_loads (rs := []) (own := fun _ => False) ldB
        (Nat.le_refl _)) (by nx) id).store (v := .ptr hbB (4 * (v'.size - 1)) 0) rfl
    have stRB : P.step orc { mem := mB, made := kB, stack := [fr27], status := .ret (some (.ptr hbB (4 * (v'.size - 1)) 0)) } =
        { mem := m28, made := kB, stack := [fr27.next], status := .running } :=
      step_resume_some (g := backMutFn.name) (args := [.copy (.var 0)]) (by simp [fr27, fr26, fr25, fr23, fr22, fr21,
          fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2, backMutFn]) hw28
    have I28 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m28 (hbB :: fr27.locals) :=
      IB2.local_ (fun b lt => o28 b (by nx)) (f28 IB2.fresh) a28 (by nx)
    have stE : P.step orc { mem := m28, made := kB, stack := [fr27.next], status := .running } =
        { mem := m28.release fr27.next, made := kB, stack := [], status := .ret (some (.ptr hbB (4 * (v'.size - 1)) 0)) } :=
      step_ret' (by simp [fr27, fr26, fr25, fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11,
          fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, d0, fr1, fr, emplaceFn_2]) v1428.next.operand
    have hR : P.run orc (3 + (1 + (1 + (1 + (1 + (1 + (nG + (1 + (1 + (nA + (1 + (1 + (1 + (1 + (nC + (1 + (1 + (1 + (1 +
        (1 + (1 + (1 + (nR1 + (1 + (nL + (1 + (nD + (1 + (1 + (nR2 + (1 + (1 + (1 + (1 + (1 + (nB + (1 + 1)))))))))))))))))))))))))))))))))))))
        (emplaceFn_2.call m [.ptr pb off 0, .ptr qb qo qt] k) =
        { mem := m28.release fr27.next, made := kB, stack := [], status := .ret (some (.ptr hbB (4 * (v'.size - 1)) 0)) } := by
      rw [hrunS, hsA, run_add, run_one, stA, run_add, run_one, stG3, run_add, run_one, st11, run_add, run_one, st12,
        run_add, hsC, run_add, run_one, stRC, run_add, run_one, stG5, run_add, run_one, st14, run_add, run_one, st15,
        run_add, run_one, st16, run_add, run_one, st17, run_add, run_one, st18, run_add, hsR1, run_add, run_one, stR1,
        run_add, hsL, run_add, run_one, stRL, run_add, hsD, run_add, run_one, stRD, run_add, run_one, stL13, run_add, hsR2,
        run_add, run_one, stR2, run_add, run_one, st24, run_add, run_one, st25, run_add, run_one, st26, run_add, run_one,
        stL14, run_add, hsB, run_two, stRB, stE]
    refine ⟨_, .ret (some (.ptr hbB (4 * (v'.size - 1)) 0)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hR]
    have hnF : hbB ∉ fr27.locals := by
      simp [fr27, fr26, fr25, fr23, fr22, fr21, fr20, fr19, fr18, fr17, fr16, fr15, fr14, fr13, fr11, fr10, fr9, fr8, fr7, fr6,
        fr5, fr4, fr3, fr1, fr, emplaceFn_2, List.set]
      nx
    -- Stated apart: unifying the deep frame with its successor by `rfl` explores every level.
    have hloc : fr27.next.locals = fr27.locals := by simp only [Frame.next]
    obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I28.release_but (fr := fr27.next) hloc hnF
    have aboveF : ∀ b ∈ fr27.next.locals, m.next ≤ b := fun b hb =>
      I28.above b (List.mem_cons_of_mem _ (hloc ▸ hb))
    have relF : ∀ b, b < m.next → (m28.release fr27.next).blocks b = m28.blocks b := fun b lt => release_low aboveF lt
    have vatF : VecAt (m28.release fr27.next) pb off v' (l ++ [y]) :=
      vatB.of_eq ((relF pb plt).trans (o28 _ (by nx))) fun hb' ow => by
        have e' : hb' = hbB := by
          unfold Owns at ow; rw [ldB.read pb _ _ _ (by nx), r8_27] at ow; cases ow; rfl
        subst e'; exact bF.trans (o28 _ (by nx))
    have r8F : Owns (m28.release fr27.next) pb off hbB := by
      unfold Owns; rw [read_of_block_eq ((relF pb plt).trans (o28 _ (by nx))), ldB.read pb _ _ _ (by nx)]; exact r8_27
    refine ⟨⟨v', hbB, hpush, vatF, r8F, Or.inr ⟨by omega, Nat.le_trans I9.next leN⟩, by rw [sz', Nat.add_sub_cancel], ?_, kF,
      fun hb' ow ne => ?_, freshF,
      fun b le alv => ?_, nextF⟩, fun _ _ _ e => by cases e⟩
    · rw [read_of_block_eq ((relF pb plt).trans (o28 _ (by nx))), ldB.read pb _ _ _ (by nx)]
      have := rdM 0 .ptr (by simp [ptr_width]); rw [Nat.add_zero] at this; exact this
    · have ⟨nep, ha⟩ := h.owns_ne ow
      have hlt := ha.lt fresh
      have gg : Gone it hb' := by unfold Owns at ow; rw [ri] at ow; cases ow; exact ⟨0, 0, rfl⟩
      have dD := freedD hb' gg
      have d27 : (m27.blocks hb').alive = false := by
        rw [e27 _ (by nx) (by nx), o26 _ nep, othZ3 _ nep, o25 _ nep, o24 _ nep, o23 _ (by nx), unR2.low _ (by nx),
          Mem.alloc_other _ _ (by nx), Mem.endBlock_other _ (by nx)]
        exact dD
      rw [relF _ hlt, o28 _ (by nx)]
      exact ldB.dead hb' (by nx) d27
    · by_cases e : b = hbB
      · exact e
      · rw [deadF b le e] at alv; cases alv

theorem emplaceV_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_b : P.find backMutFn.name = some backMutFn)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (q : Value) (y : Int) :
    Triple P emplaceFn_2 (EmplacePre pb off v l q y) (EmplacePost pb off v l y) :=
  (emplaceV_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_c found_g found_b pb off v l q y).triple
    fun _ _ _ _ _ h => h.1

/-- What `push(value)` needs: a fresh memory, `this` modeled as `emplace` needs it, and an `int`. -/
def PushPre (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (y : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int y] ∧ VecAt m pb off v l ∧ i32.admits (.int y) = true

set_option maxHeartbeats 1600000 in
/-- `push(value)` is `emplace(std::move(value))` on its parameter's slot: what `emplace` promises, seen from
`push`'s caller. -/
theorem push_oracle (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_b : P.find backMutFn.name = some backMutFn)
    (found_e : P.find emplaceFn_2.name = some emplaceFn_2)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (y : Int) :
    TripleO P pushFn (PushPre pb off v l y)
      (fun o m vs r m' => EmplacePost pb off v l y m vs r m' ∧
        (TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, ay⟩
  subst hvs
  have plt := h.lt fresh
  have acc : pushFn.accepts [.ptr pb off 0, .int y] = true := by simpa [Func.accepts, pushFn, MemTy.admits] using ay
  let mE := (m.allocLocals pushFn.locals [.ptr pb off 0, .int y]).1
  let fr := entry pushFn m
  have nextE : mE.next = m.next + 3 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) i32 (.int y) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `emplace(std::move(value))` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, pushFn]
  have step1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := .ptr)
    (by simp [fr, pushFn]) h2 (by simp [fr, pushFn])
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  have e_m1 : m1.next = mE.next + 1 := by simp [m1]
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have v01 : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.live (by decide) (by nx) (by nx)
  have v11 : Val m1 fr1 1 (m.next + 1) i32 (.int y) := v1.live (by decide) (by nx) (by nx)
  have ha : m1.operand fr1 (.addr 1) = .ok (m1, .ptr (m.next + 1) 0 0) := by
    have hl : fr1.locals[1]? = some (m.next + 1) := by simp [fr1, fr, pushFn]
    simp only [Mem.operand, hl]; rfl
  have ev : m1.operands fr1 [.copy (.var 0), .addr 1] = .ok (m1, [.ptr pb off 0, .ptr (m.next + 1) 0 0]) := by
    simp only [Mem.operands, v01.operand, ha, Res.ok_bind, Res.pure_eq]
  have owns1 : ∀ b, Owns m1 pb off b ↔ Owns m pb off b := fun b => by
    unfold Owns; rw [I1.keeps.read pb _ 0 .ptr plt id (by simp)]
  have olt : ∀ b, Owns m1 pb off b → b < m.next := fun b o => (h.owns_ne ((owns1 b).1 o)).2.lt fresh
  have pre : EmplacePre pb off v l (.ptr (m.next + 1) 0 0) y m1 [.ptr pb off 0, .ptr (m.next + 1) 0 0] :=
    ⟨I1.fresh, rfl, h.of_keepsAll I1.keeps.all fresh, v11.read, ay, v11.own.root.canRead 0,
      fun qb qo qt e => by cases e; exact ⟨by omega, fun hb ow => by have := olt hb ow; omega⟩⟩
  obtain ⟨n2, r2, m2, ⟨hp2, granted⟩, ha2⟩ := call_rule_oracle (o := orc)
    (s := { mem := m1, made := k, stack := [fr1], status := .running })
    (dest := some (.var 2)) (emplaceV_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d
      found_c found_g found_b pb off v l (.ptr (m.next + 1) 0 0) y) rfl rfl
    (by simp [fr1, fr, pushFn, emplaceFn_2]) ev found_e pre
  have hrun : ∀ j, P.run orc (1 + j) (pushFn.call m [.ptr pb off 0, .int y] k) =
      P.run orc j { mem := m1, made := k, stack := [fr1], status := .running } := by
    intro j; rw [enter_call k acc, run_add, run_one, step1]
  cases r2 with
  | trap => exact hp2.elim
  | unwind e =>
    obtain ⟨full, he, -, ka, fresh2, dead2, next2⟩ := hp2
    have hs2 := ha2.unwind_eq
    have hU : P.run orc (1 + n2) (pushFn.call m [.ptr pb off 0, .int y] k) =
        { mem := m2.release fr1, made := (P.run orc n2 { mem := m1, made := k, stack := [fr1], status := .running }).made,
          stack := [], status := .unwind e } := by
      rw [hrun, hs2, unwindInto_out (by simp [fr1, fr, pushFn])]
    refine ⟨_, .unwind e, by rw [hU]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hU]
    have I2 : Inv [] (fun _ => False) m m2 fr1.locals := I1.call (KeepsOut.of_all fun _ _ => ka _ _) dead2 fresh2 next2
    obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := fr1) rfl
    exact ⟨⟨full, he, h.of_keepsAll kF.all fresh, kF.all, freshF, deadF, nextF⟩, granted⟩
  | ret rv2 =>
  cases rv2 with
  | none => exact hp2.elim
  | some w2 =>
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  obtain ⟨v', hb, hpush, hv, ow, ownsOr, rfl, rq2, kr, freed, fresh2, aliveO, next2⟩ := hp2
  obtain ⟨m3, hw3, v23, o3, n3, f3, a3⟩ := ((live_slot h2 (by simp [fr,
      pushFn]) : Slot m1 fr1 2 mE.next .ptr).of_keepsOut kr
    (by nx) fun o => by have := olt _ o; omega).store (v := .ptr hb (4 * v.size) 0) rfl
  have stR : P.step orc { mem := m2, made := k2, stack := [fr1], status := .ret (some (.ptr hb (4 * v.size) 0)) } =
      { mem := m3, made := k2, stack := [fr1.next], status := .running } :=
    step_resume_some (g := emplaceFn_2.name) (args := [.copy (.var 0), .addr 1]) (by simp [fr1, fr, pushFn,
        emplaceFn_2]) hw3
  have stE : P.step orc { mem := m3, made := k2, stack := [fr1.next], status := .running } =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some (.ptr hb (4 * v.size) 0)) } :=
    step_ret' (by simp [fr1, fr, pushFn]) v23.next.operand
  have hR : P.run orc (1 + (n2 + 2)) (pushFn.call m [.ptr pb off 0, .int y] k) =
      { mem := m3.release fr1.next, made := k2, stack := [], status := .ret (some (.ptr hb (4 * v.size) 0)) } := by
    rw [hrun, run_add, hs2, run_two, stR, stE]
  refine ⟨_, .ret (some (.ptr hb (4 * v.size) 0)), by rw [hR]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hR]
  -- The frame's locals are below `m1.next`; what `emplace` left is outside them.
  have locs : ∀ b ∈ fr1.next.locals, m.next ≤ b ∧ b < m1.next := fun b hb => ⟨I1.above b hb, I1.below b hb⟩
  have rel : ∀ b, (b < m.next ∨ m1.next ≤ b) → (m3.release fr1.next).blocks b = m2.blocks b := fun b hb =>
    (Mem.release_other _ _ fun hm => by have := locs b hm; omega).trans (o3 _ (by omega))
  have hbr : hb < m.next ∨ m1.next ≤ hb := ownsOr.imp (fun o => olt hb o.2.1) (·.2)
  have same : ∀ b, Owns m2 pb off b → b = hb := fun b o => by
    unfold Owns at o ow; rw [ow] at o; cases o; rfl
  have aliveF : ∀ b, m.next ≤ b → ((m3.release fr1.next).blocks b).alive = true → b = hb := fun b le alv => by
    by_cases hm : b ∈ fr1.next.locals
    · rw [Mem.release_local _ _ hm] at alv; cases alv
    · rw [Mem.release_other _ _ hm] at alv
      have ne2 : b ≠ mE.next := fun e => hm (by subst e; simp [fr1, fr, pushFn])
      rw [o3 _ ne2] at alv
      by_cases lt1 : b < m1.next
      · exfalso
        cases hm1 : (m1.blocks b).alive with
        | true => exact hm (I1.conf b le hm1)
        | false => rw [kr.dead b lt1 hm1] at alv; cases alv
      · exact aliveO b (by omega) alv
  have deadF : ∀ o : Owns m1 pb off hb, (m3.release fr1.next).DeadFrom m.next := fun o b le => by
    cases e : ((m3.release fr1.next).blocks b).alive
    · rfl
    · have := aliveF b le e; have := olt hb o; omega
  refine ⟨⟨v', hb, hpush, hv.of_eq (rel pb (Or.inl plt)) fun b o => (same b o) ▸ rel hb hbr, ?_,
    ownsOr.imp (fun r => ⟨r.1, (owns1 hb).1 r.2.1, deadF r.2.1⟩) fun r => ⟨r.1, Nat.le_trans I1.next r.2⟩, rfl, ?_, ?_,
    fun hb' o ne => ?_, (f3 fresh2).release _, aliveF, ?_⟩, fun _ _ _ e => by cases e⟩
  · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact ow
  · rw [read_of_block_eq (rel pb (Or.inl plt)), rq2, I1.keeps.read pb _ 0 .ptr plt id (by simp)]
  · refine (I1.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m pb off) (by simp) (by simp)).trans
      ((kr.mono I1.next).weaken (by simp) fun b o => (owns1 b).1 o) |>.trans (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
  · rw [rel hb' (Or.inl ((h.owns_ne o).2.lt fresh))]; exact freed hb' ((owns1 hb').2 o) ne
  · rw [Mem.release_next, n3]; have := I1.next; omega

theorem push_correct (P : Program) (nf : P.find "malloc" = none) (nfr : P.find "free" = none)
    (nm : P.find "memcpy" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2) (found_a : P.find allocateFn.name = some allocateFn)
    (found_r : P.find rawFn.name = some rawFn) (found_l : P.find relocateFn.name = some relocateFn)
    (found_f2 : P.find deallocateFn_2.name = some deallocateFn_2) (found_d : P.find deallocateFn.name = some deallocateFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_g : P.find grownCapacityFn.name = some grownCapacityFn) (found_b : P.find backMutFn.name = some backMutFn)
    (found_e : P.find emplaceFn_2.name = some emplaceFn_2)
    (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (y : Int) :
    Triple P pushFn (PushPre pb off v l y) (EmplacePost pb off v l y) :=
  (push_oracle P nf nfr nm found_a2 found_a found_r found_l found_f2 found_d found_c found_g found_b found_e pb off v l
    y).triple fun _ _ _ _ _ h => h.1

/-! ## Over the lowered program -/

theorem program_finds_vec :
    program.find "memcpy" = none ∧
      program.find allocateFn.name = some allocateFn ∧ program.find rawFn.name = some rawFn ∧
      program.find relocateFn.name = some relocateFn ∧ program.find deallocateFn.name = some deallocateFn ∧
      program.find grownCapacityFn.name = some grownCapacityFn ∧ program.find backMutFn.name = some backMutFn ∧
      program.find emplaceFn_2.name = some emplaceFn_2 ∧ program.find reallocateFn.name = some reallocateFn ∧
      program.find releaseFn.name = some releaseFn ∧ program.find OptionFn.name = some OptionFn ∧
      program.find emplaceFn.name = some emplaceFn ∧ program.find resetFn.name = some resetFn := by
  decide +kernel

theorem index_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) :
    Triple program operator__Fn (IndexPre pb off v l i) (IndexPost pb off v l i) :=
  index_correct program program_finds_vec.2.2.1 pb off v l i

theorem atMut_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (i : Nat) :
    Triple program atMutFn (IndexPre pb off v l i) (IndexPost pb off v l i) :=
  atMut_correct program program_finds_vec.2.2.1 pb off v l i

theorem dtor_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program _VecFn (VecPre pb off v l) (DtorPost pb off v) :=
  have h := TbcHeap.Lowered.BoxInt.program_finds
  have h' := program_finds_vec
  dtor_correct program h.2.1 h.2.2.2.2.2.2.2.2.1 h'.2.2.2.2.1 h'.2.2.2.2.2.2.2.2.2.1 pb off v l

theorem pop_program (r : Value) (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) :
    Triple program popFn (PopPre r pb off v l) (PopPost r pb off v l) :=
  have h := TbcHeap.Lowered.BoxInt.program_finds
  have h' := program_finds_vec
  pop_correct program h'.2.2.2.2.2.2.2.2.2.2.1 h'.2.2.1 h'.2.2.2.2.2.2.2.2.2.2.2.1
    h'.2.2.2.2.2.2.2.2.2.2.2.2 h.2.2.2.2.1 h.2.2.2.2.2.2.1 h.2.2.2.2.2.2.2.1 r pb off v l

theorem reserve_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) :
    Triple program reserveFn (ReservePre pb off v l c) (ReservePost pb off v l c) :=
  have h := TbcHeap.Lowered.BoxInt.program_finds
  have h' := program_finds_vec
  reserve_correct program h.1 h.2.1 h'.1 h.2.2.1 h'.2.1 h'.2.2.1 h'.2.2.2.1
    h.2.2.2.2.2.2.2.2.1 h'.2.2.2.2.1 h'.2.2.2.2.2.2.2.2.1 pb off v l c

theorem emplaceV_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (q : Value) (y : Int) :
    Triple program emplaceFn_2 (EmplacePre pb off v l q y) (EmplacePost pb off v l y) :=
  have h := TbcHeap.Lowered.BoxInt.program_finds
  have h' := program_finds_vec
  emplaceV_correct program h.1 h.2.1 h'.1 h.2.2.1 h'.2.1 h'.2.2.1 h'.2.2.2.1
    h.2.2.2.2.2.2.2.2.1 h'.2.2.2.2.1 h.2.2.2.2.1 h'.2.2.2.2.2.1 h'.2.2.2.2.2.2.1 pb off v l q y

theorem push_program (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (y : Int) :
    Triple program pushFn (PushPre pb off v l y) (EmplacePost pb off v l y) :=
  have h := TbcHeap.Lowered.BoxInt.program_finds
  have h' := program_finds_vec
  push_correct program h.1 h.2.1 h'.1 h.2.2.1 h'.2.1 h'.2.2.1 h'.2.2.2.1
    h.2.2.2.2.2.2.2.2.1 h'.2.2.2.2.1 h.2.2.2.2.1 h'.2.2.2.2.2.1 h'.2.2.2.2.2.2.1
    h'.2.2.2.2.2.2.2.1 pb off v l y

/-- Under an oracle that gives every allocation, `reserve(count)` within the maximum count returns: its
exceptions need `malloc`'s null or a count past the maximum. -/
theorem reserve_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (c : Nat) {o : Oracle} (hg : Grants o)
    (hc : c ≤ maxCount) {m : Mem} {vs : List Value} (k : Nat) (h : ReservePre pb off v l c m vs) :
    ∃ n w, (program.run o n (reserveFn.call m vs k)).Ends (.ret w) := by
  have f := TbcHeap.Lowered.BoxInt.program_finds
  have f' := program_finds_vec
  obtain ⟨n, r, e, p, gr⟩ := reserve_oracle program f.1 f.2.1 f'.1 f.2.2.1 f'.2.1 f'.2.2.1 f'.2.2.2.1
    f.2.2.2.2.2.2.2.2.1 f'.2.2.2.2.1 f'.2.2.2.2.2.2.2.2.1 pb off v l c o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hc hg x)

/-- Under an oracle that gives every allocation, `emplace<int>` returns when the grown count is within the
maximum. -/
theorem emplaceV_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (q : Value) (y : Int) {o : Oracle}
    (hg : Grants o) (hc : TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount) {m : Mem} {vs : List Value} (k : Nat)
    (h : EmplacePre pb off v l q y m vs) : ∃ n w, (program.run o n (emplaceFn_2.call m vs k)).Ends (.ret w) := by
  have f := TbcHeap.Lowered.BoxInt.program_finds
  have f' := program_finds_vec
  obtain ⟨n, r, e, p, gr⟩ := emplaceV_oracle program f.1 f.2.1 f'.1 f.2.2.1 f'.2.1 f'.2.2.1 f'.2.2.2.1
    f.2.2.2.2.2.2.2.2.1 f'.2.2.2.2.1 f.2.2.2.2.1 f'.2.2.2.2.2.1 f'.2.2.2.2.2.2.1 pb off v l q y o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hc hg x)

/-- Under an oracle that gives every allocation, `push(value)` returns when the grown count is within the
maximum. -/
theorem push_grants (pb off : Nat) (v : TbcDs.Vec Int) (l : List Int) (y : Int) {o : Oracle} (hg : Grants o)
    (hc : TbcDs.Vec.grown 16 v.raw.cap (v.size + 1) ≤ maxCount) {m : Mem} {vs : List Value} (k : Nat)
    (h : PushPre pb off v l y m vs) : ∃ n w, (program.run o n (pushFn.call m vs k)).Ends (.ret w) := by
  have f := TbcHeap.Lowered.BoxInt.program_finds
  have f' := program_finds_vec
  obtain ⟨n, r, e, p, gr⟩ := push_oracle program f.1 f.2.1 f'.1 f.2.2.1 f'.2.1 f'.2.2.1 f'.2.2.2.1
    f.2.2.2.2.2.2.2.2.1 f'.2.2.2.2.1 f.2.2.2.2.1 f'.2.2.2.2.2.1 f'.2.2.2.2.2.2.1
    f'.2.2.2.2.2.2.2.1 pb off v l y o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr hc hg x)

end TbcHeap.Lowered.VecInt
