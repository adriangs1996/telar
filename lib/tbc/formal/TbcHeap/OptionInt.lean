import TbcHeap.Steps
import TbcHeap.Option
import TbcHeap.Lowered.DsInt

/-!
# The lowered `ds::Option<int>` against `TbcDs.Opt`

The theorems are about the functions `tbc-lint --emit-heap` lowers `ds::Option<int>` to, as
`TbcHeap/Lowered/DsInt.lean` holds them, which the test `tbc.heap` keeps equal to the lowering of
the current code: `getFn`, `resetFn`, `emplaceFn`, and libc++'s `std::destroy_at`,
`std::__destroy_at` and `std::construct_at` they call.

The representation is M0's `OptAt` (`TbcHeap/Option.lean`): `full_` at `this + 4` reads the model's
flag, the `int` at `this` its cell when it holds one. A method that writes takes `OptMut`, the same
with a tag that may write. Each theorem is a `Triple`: from a fresh memory where its arguments satisfy
the precondition, every run ends, on the outcome the postcondition allows, where `TbcDs`'s model says
it does:

- `get_correct`: `get` returns `this` exactly when `Opt.get` gives a value, read through it, traps
  exactly when `Opt.get` traps, and only reads, as M0's hand-written `get` did; `getFn` is now the
  lowering, with its temporary for `&value_`.
- `reset_correct`: `reset` returns, its object modeled by what `Opt.reset` gives (`reset_rep`), empty.
- `emplace_correct`: `emplace<int>(int&&)` returns `this`, its object modeled by what `Opt.emplace`
  gives (`emplace_rep`), holding the value the argument designates. It calls `reset` and
  `std::construct_at`, composed with `call_rule` from their triples.

`reset` and `emplace` change only the object's 8 bytes, up to permissions (`Keeps`), and end with
their locals dead again; none of them throws, and only `get` traps.

Not covered: an argument of `emplace` that lies in the object's own block, which the precondition
leaves out (`Disjoint`, per block): `s.o.emplace(std::move(s.x))`, with the `Option` and the `int`
fields of one struct, is defined C++ that no theorem here covers. (`o.emplace(o.getMut())` would
instantiate `emplace<int&>`, not the `emplace<int>(int&&)` proven.) The frame is the object's 8 bytes,
its size, though `full_` ends at byte 5; the 3 bytes of padding are not written.
-/

namespace TbcHeap.Lowered.OptionInt

open TbcCore (Res)
open TbcHeap.Lowered.DsInt
open TbcHeap.OptionInt (OptAt GetPre GetPost)

/-! ## `get` -/

theorem get_correct (P : Program) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P getFn (GetPre p o x) (GetPost p o) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.can
  -- Entry: `this` at `m.next`, the temporary dead at `m.next + 1`.
  let mA := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let mE := mA.alloc (LocalTy.block (.val .ptr) none)
  let fr : Frame := { func := getFn, locals := [m.next, m.next + 1] }
  have hcall : getFn.call m [.ptr b off t] k = { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have nextE : mE.next = m.next + 2 := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp [mA]; omega), Mem.alloc_other _ _ (by omega)]
  have selfE : mE.blocks m.next = mA.blocks m.next := Mem.alloc_other _ _ (by simp [mA])
  have ownE : mE.Own m.next := Mem.Own.of_block_eq selfE (own_param m .ptr _)
  have thisE : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq selfE]; exact read_param m .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have freshE : mE.Fresh := (fresh.alloc _).alloc _
  -- The branch loads `full_`, at `this + 4`.
  have r_full : mE.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
    rw [read_of_block_eq (low b hlt)]; exact h.full
  obtain ⟨al, fits⟩ := Mem.read_bounds r_full
  have hoff4 : mE.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 al (by simp [MemTy.width] at fits; omega)
  have canE : mE.CanRead (.ptr b off t) := canRead_of_block_eq (low b hlt) h.can
  obtain ⟨m1, l1, r1, n1, c1, f1⟩ := load_of_read r_full (canE.move (off + 4))
  have hint : mE.int fr (.copy (.«at» 0 4 bool)) = .ok (m1, if o.full then 1 else 0) :=
    int_of_operand (operand_at at0 ownE thisE hoff4 l1)
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.jump (if (if o.full then (1 : Int) else 0) = 0 then 1 else 2)],
        status := .running } :=
    step_branch rfl rfl rfl hint
  have fresh1 : m1.Fresh := freshE.load l1
  -- What both outcomes share: up to `m1`, `get` has only read.
  have read1 : ∀ b' off' t' ty, b' < m.next → m1.read (.ptr b' off' t') ty = m.read (.ptr b' off' t') ty := by
    intro b' off' t' ty lt
    rw [r1, read_of_block_eq (low b' lt)]
  have can1 : ∀ q, m.CanRead q → m1.CanRead q := by
    intro q hq
    obtain ⟨b', off', t', rfl⟩ := hq.ptr
    exact c1 _ (canRead_of_block_eq (low b' (fresh.lt_of_canRead hq)) hq)
  have other1 : ∀ b', b' < m.next → b' ≠ b → m1.blocks b' = m.blocks b' := by
    intro b' lt ne
    rw [f1 _ _ _ rfl _ ne, low b' lt]
  have hrep := TbcDs.Opt.get_rep h.rep
  cases hf : o.full with
  | false =>
    -- `full_` is clear: `get` traps.
    have hget : o.get = .trap := by
      apply hrep.2
      have e := h.rep.1
      rw [hf] at e
      cases x with
      | none => rfl
      | some _ => cases e
    have hrun : P.run orc 2 (getFn.call m [.ptr b off t] k) =
        { mem := m1, made := k, stack := [fr.jump 1], status := .trap } := by
      rw [hcall]
      show P.step orc (P.step orc _) = _
      rw [step1, hf]
      exact step_trap rfl rfl rfl
    refine ⟨2, .trap, ?_, ?_⟩
    · rw [hrun]; exact ⟨by simp, rfl⟩
    rw [hrun]
    exact ⟨hget, read1, can1, fun b0 off0 t0 e b' lt ne => by cases e; exact other1 b' lt ne, fresh1⟩
  | true =>
    -- `full_` is set: `get` computes `&value_`, `this + 0`, into its temporary and returns it.
    obtain ⟨y, rfl⟩ : ∃ y, x = some y := by
      have := h.rep.1; rw [hf] at this; cases x with
      | none => cases this
      | some y => exact ⟨y, rfl⟩
    have hget : o.get = .ok y := hrep.1 y rfl
    let fr2 := fr.jump 2
    let mL := (m1.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let frL : Frame := { fr2 with locals := fr2.locals.set 1 m1.next }.next
    have stepL : P.step orc { mem := m1, made := k, stack := [fr2], status := .running } =
        { mem := mL, made := k, stack := [frL], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) rfl rfl)
    have n1' : m1.next = m.next + 2 := n1.trans nextE
    have lowL : ∀ b', b' ≠ m.next + 1 → b' ≠ m.next + 2 → mL.blocks b' = m1.blocks b' := fun b' ne1 ne2 => by
      rw [Mem.alloc_other _ _ (by simp [n1']; exact ne2), Mem.endBlock_other _ ne1]
    have selfL : mL.blocks m.next = mE.blocks m.next := by
      rw [lowL _ (by omega) (by omega), f1 _ _ _ rfl _ (by omega)]
    have ownL : mL.Own m.next := Mem.Own.of_block_eq selfL ownE
    have thisL : mL.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
      rw [read_of_block_eq selfL]; exact thisE
    have atL0 : frL.At 0 m.next .ptr := ⟨rfl, rfl⟩
    have atL1 : frL.At 1 (m.next + 2) .ptr := ⟨by simp [frL, fr2, fr, Frame.jump, Frame.next, n1'], rfl⟩
    have ownT : mL.Own (m.next + 2) := by
      have := Mem.own_alloc_fresh (m1.endBlock (m.next + 1)) .«local» MemTy.ptr.width
      simpa [n1'] using this
    have sizeT : (mL.blocks (m.next + 2)).size = MemTy.ptr.width := by
      have := size_fresh (m1.endBlock (m.next + 1)) .«local» MemTy.ptr.width
      simpa [n1'] using this
    have alL : (mL.blocks b).alive = true := by
      rw [lowL b (by omega) (by omega)]; exact (Mem.read_bounds (r1 ▸ r_full)).1
    have offL : mL.offset (.ptr b off t) (0 : Int) 1 = .ok (.ptr b off t) := by
      have := offset_in (m := mL) (b := b) (off := off) (t := t) 0 alL (by
        rw [lowL b (by omega) (by omega)]; have := (Mem.read_bounds (r1 ▸ r_full)).2; omega)
      simpa using this
    obtain ⟨mS, hS, ownS, rS, -, nS, oS⟩ := store_own (off := 0) (ty := .ptr) (v := .ptr b off t) ownT (by rw [sizeT]; simp) rfl
    have stepA : P.step orc { mem := mL, made := k, stack := [frL], status := .running } =
        { mem := mS, made := k, stack := [frL.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset atL0 ownL thisL offL) (write_var atL1 hS))
    have retv : mS.operand frL.next (.copy (.var 1)) = .ok (mS, .ptr b off t) := operand_var atL1.next ownS rS
    have stepR : P.step orc { mem := mS, made := k, stack := [frL.next], status := .running } =
        { mem := mS.release frL.next, made := k, stack := [], status := .ret (some (.ptr b off t)) } :=
      step_ret rfl rfl rfl retv
    have hrun : P.run orc 4 (getFn.call m [.ptr b off t] k) =
        { mem := mS.release frL.next, made := k, stack := [], status := .ret (some (.ptr b off t)) } := by
      rw [hcall]
      show P.step orc (P.step orc (P.step orc (P.step orc _))) = _
      rw [step1, hf]
      exact (congrArg (P.step orc) (congrArg (P.step orc) stepL)).trans ((congrArg (P.step orc) stepA).trans stepR)
    refine ⟨4, .ret (some (.ptr b off t)), ?_, ?_⟩
    · rw [hrun]; exact ⟨rfl, rfl⟩
    rw [hrun]
    -- The frame's locals are `m.next` and `m.next + 2`; the release ends them and nothing else.
    have loc : frL.next.locals = [m.next, m.next + 2] := by simp [frL, fr2, fr, Frame.jump, Frame.next, n1']
    have rel : ∀ b', b' < m.next → (mS.release frL.next).blocks b' = m1.blocks b' := by
      intro b' lt
      rw [Mem.release_other _ _ (by rw [loc]; simp; omega), oS b' (by omega), lowL b' (by omega) (by omega)]
    have read5 : ∀ b' off' t' ty, b' < m.next →
        (mS.release frL.next).read (.ptr b' off' t') ty = m.read (.ptr b' off' t') ty := by
      intro b' off' t' ty lt
      rw [read_of_block_eq (rel b' lt)]
      exact read1 b' off' t' ty lt
    refine ⟨y, hget, rfl, ?_, by rw [read5 b off t i32 hlt]; exact h.value y h.rep.2, ⟨read5, ?_, ?_, ?_⟩, ?_⟩
    · exact canRead_of_block_eq (rel b hlt) (can1 _ h.can)
    · intro q hq
      obtain ⟨b', off', t', rfl⟩ := hq.ptr
      exact canRead_of_block_eq (rel b' (fresh.lt_of_canRead hq)) (can1 _ hq)
    · intro b0 off0 t0 e b' lt ne
      cases e
      rw [rel b' lt]
      exact other1 b' lt ne
    · exact (((fresh1.endBlock _).alloc _).store hS).release _
    · intro b' le
      by_cases e0 : b' = m.next
      · exact Mem.release_local _ _ (by rw [loc, e0]; simp)
      by_cases e2 : b' = m.next + 2
      · exact Mem.release_local _ _ (by rw [loc, e2]; simp)
      rw [Mem.release_other _ _ (by rw [loc]; simp; omega), oS b' e2]
      by_cases e1 : b' = m.next + 1
      · subst e1
        rw [Mem.alloc_other _ _ (by simp [n1']), Mem.endBlock]
        simp
      · rw [lowL b' e1 e2]
        exact fresh1 b' (by omega)

/-! ## `std::__destroy_at<int>` and `std::destroy_at<int>`: the pseudo-destructor -/

theorem i32_width : i32.width = 4 := rfl

theorem bool_width : bool.width = 1 := rfl

/-- What ending the `int` at `p` needs: a fresh memory, `p` the only argument, a tag that may write
it, and an `int` there. -/
def KillPre (p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ m.CanWrite p ∧ ∃ v, m.read p i32 = some v

/-- It returns nothing, the `int` at `p` ended, and changes only its 4 bytes; it neither traps nor
throws. -/
def KillPost (p : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => v = none ∧ m'.read p i32 = none ∧ Writes m m' p 4
  | _, _ => False

theorem __destroy_at_correct (P : Program) (p : Value) : Triple P __destroy_atFn (KillPre p) (KillPost p) := by
  intro orc m vs k ⟨fresh, hvs, hw, v, hr⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := hw.canRead.ptr
  have hlt : b < m.next := fresh.lt_of_canRead hw.canRead
  let mE := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let fr : Frame := { func := __destroy_atFn, locals := [m.next] }
  have hcall : __destroy_atFn.call m [.ptr b off t] k = { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => Mem.alloc_other _ _ (by omega)
  have ownE : mE.Own m.next := own_param m .ptr _
  have thisE : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := read_param m .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have hwE : mE.CanWrite (.ptr b off t) := canWrite_of_block_eq (low b hlt) hw
  have hrE : mE.read (.ptr b off t) i32 = some v := by rw [read_of_block_eq (low b hlt)]; exact hr
  obtain ⟨al, fits⟩ := Mem.read_bounds hrE
  have hoff : mE.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := mE) (t := t) 0 al (by omega)
  obtain ⟨m1, hk, hw1, hr1, -, -, n1, o1⟩ := kill_canWrite hwE hrE
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_kill (place_at at0 ownE thisE hoff) hk)
  have step2 : P.step orc { mem := m1, made := k, stack := [fr.next], status := .running } =
      { mem := m1.release fr.next, made := k, stack := [], status := .ret none } :=
    step_ret_none rfl rfl rfl
  have hrun : P.run orc 2 (__destroy_atFn.call m [.ptr b off t] k) =
      { mem := m1.release fr.next, made := k, stack := [], status := .ret none } := by
    rw [hcall]
    show P.step orc (P.step orc _) = _
    rw [step1, step2]
  refine ⟨2, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have loc : fr.next.locals = [m.next] := rfl
  have rel : ∀ b', b' ≠ m.next → (m1.release fr.next).blocks b' = m1.blocks b' :=
    fun b' ne => Mem.release_other _ _ (by rw [loc]; simpa using ne)
  have keeps : Keeps m.next m (m1.release fr.next) (.ptr b off t) 4 :=
    ((Keeps.of_blocks low).trans (Keeps.of_kill hk (fun pb poff pt qb qoff qt hp hq => by
      cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by simp [i32_width]⟩) ⟨_, _, _, rfl⟩)).trans
      (Keeps.of_blocks fun b' lt => rel b' (by omega))
  refine ⟨rfl, by rw [read_of_block_eq (rel b (by omega))]; exact hr1, keeps,
    canWrite_of_block_eq (rel b (by omega)) hw1, (((fresh.alloc _).kill hk)).release _,
    by rw [Mem.release_next, n1]; exact Nat.le_succ _, ?_⟩
  refine Confined.release (Confined.of_fresh ((fresh.alloc _).kill hk) fun b' le lt => ?_)
  rw [n1] at lt
  rw [loc]
  simp only [List.mem_singleton]
  have : mE.next = m.next + 1 := rfl
  omega

/-- `std::destroy_at<int>` calls `std::__destroy_at<int>`. -/
theorem destroy_at_correct (P : Program) (found : P.find __destroy_atFn.name = some __destroy_atFn) (p : Value) :
    Triple P destroy_atFn (KillPre p) (KillPost p) := by
  intro orc m vs k ⟨fresh, hvs, hw, v, hr⟩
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
  have pre : KillPre (.ptr b off t) mE [.ptr b off t] :=
    ⟨freshE, rfl, canWrite_of_block_eq (low b hlt) hw, v, by rw [read_of_block_eq (low b hlt)]; exact hr⟩
  obtain ⟨n, r, m', hpost, hafter⟩ :=
    call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
      (__destroy_at_correct P (.ptr b off t)) rfl rfl rfl eval found pre
  cases r with
  | trap => exact hpost.elim
  | unwind e => exact hpost.elim
  | ret rv =>
    obtain ⟨rfl, hr', wr⟩ := hpost
    generalize hs : P.run orc n { mem := mE, made := k, stack := [fr], status := .running } = s at hafter
    obtain ⟨sm, sk, sstack, sstatus⟩ := s
    obtain ⟨rfl, rfl, rfl⟩ := hafter
    have step2 : P.step orc { mem := sm, made := sk, stack := [fr], status := .ret none } =
        { mem := sm, made := sk, stack := [fr.next], status := .running } := step_resume rfl
    have step3 : P.step orc { mem := sm, made := sk, stack := [fr.next], status := .running } =
        { mem := sm.release fr.next, made := sk, stack := [], status := .ret none } := step_ret_none rfl rfl rfl
    have hrun : P.run orc (n + 2) (destroy_atFn.call m [.ptr b off t] k) =
        { mem := sm.release fr.next, made := sk, stack := [], status := .ret none } := by
      rw [hcall, run_add, hs, run_two, step2, step3]
    refine ⟨n + 2, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    have loc : fr.next.locals = [m.next] := rfl
    have rel : ∀ b', b' ≠ m.next → (sm.release fr.next).blocks b' = sm.blocks b' :=
      fun b' ne => Mem.release_other _ _ (by rw [loc]; simpa using ne)
    have nextE : mE.next = m.next + 1 := rfl
    refine ⟨rfl, by rw [read_of_block_eq (rel b (by omega))]; exact hr', ?_,
      canWrite_of_block_eq (rel b (by omega)) wr.write, wr.fresh.release _,
      by rw [Mem.release_next]; exact Nat.le_trans (Nat.le_succ _) wr.next, ?_⟩
    · exact ((Keeps.of_blocks low).trans (wr.keeps.mono (by omega))).trans
        (Keeps.of_blocks fun b' lt => rel b' (by omega))
    · intro b' le
      by_cases e : b' = m.next
      · exact Mem.release_local _ _ (by rw [loc, e]; simp)
      · rw [rel b' e]; exact wr.dead b' (by omega)

/-! ## `std::construct_at<int, int>`: the placement new -/

/-- `p` and `q` point into different blocks. -/
def Disjoint (p q : Value) : Prop := ∀ pb poff pt qb qoff qt, p = .ptr pb poff pt → q = .ptr qb qoff qt → pb ≠ qb

/-- What constructing at `p` the `int` `y` that `q` designates needs: a fresh memory, `p` and `q` the
arguments, a tag that may write the 4 bytes at `p`, and `y`, an `int`, readable at `q`, in another
block. -/
def ConstructPre (p q : Value) (y : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, q] ∧ m.CanWrite p ∧ (∀ pb poff pt, p = .ptr pb poff pt → poff + 4 ≤ (m.blocks pb).size) ∧
    m.read q i32 = some (.int y) ∧ i32.admits (.int y) = true ∧ m.CanRead q ∧ Disjoint p q

/-- It returns `p`, which reads `y`, and changes only its 4 bytes; it neither traps nor throws. -/
def ConstructPost (p : Value) (y : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => v = some p ∧ m'.read p i32 = some (.int y) ∧ Writes m m' p 4
  | _, _ => False

theorem construct_at_correct (P : Program) (p q : Value) (y : Int) :
    Triple P construct_atFn (ConstructPre p q y) (ConstructPost p y) := by
  intro orc m vs k ⟨fresh, hvs, hw, fits, hq, adm, cq, disj⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := hw.canRead.ptr
  obtain ⟨qb, qoff, qt, rfl⟩ := cq.ptr
  have hlt : b < m.next := fresh.lt_of_canRead hw.canRead
  have qlt : qb < m.next := fresh.lt_of_canRead cq
  have ne : b ≠ qb := disj _ _ _ _ _ _ rfl rfl
  -- Entry: `__location` at `m.next`, `__args` at `m.next + 1`.
  let mA := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let mE := mA.alloc (LocalTy.block (.val .ptr) (some (.ptr qb qoff qt)))
  let fr : Frame := { func := construct_atFn, locals := [m.next, m.next + 1] }
  have hcall : construct_atFn.call m [.ptr b off t, .ptr qb qoff qt] k =
      { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have nextE : mE.next = m.next + 2 := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp [mA]; omega), Mem.alloc_other _ _ (by omega)]
  have self0 : mE.blocks m.next = mA.blocks m.next := Mem.alloc_other _ _ (by simp [mA])
  have own0 : mE.Own m.next := Mem.Own.of_block_eq self0 (own_param m .ptr _)
  have this0 : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq self0]; exact read_param m .ptr _ 0
  have own1 : mE.Own (m.next + 1) := own_param mA .ptr _
  have this1 : mE.read (.ptr (m.next + 1) 0 0) .ptr = some (.ptr qb qoff qt) := read_param mA .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have at1 : fr.At 1 (m.next + 1) .ptr := ⟨rfl, rfl⟩
  have freshE : mE.Fresh := (fresh.alloc _).alloc _
  -- `*__args`, through `__args`'s tag.
  have hqE : mE.read (.ptr qb qoff qt) i32 = some (.int y) := by rw [read_of_block_eq (low qb qlt)]; exact hq
  obtain ⟨qal, qfits⟩ := Mem.read_bounds hqE
  have qoffE : mE.offset (.ptr qb qoff qt) ((0 : Nat) : Int) 1 = .ok (.ptr qb qoff qt) := by
    simpa using offset_in (m := mE) (t := qt) 0 qal (by omega)
  obtain ⟨m1, l1, r1, n1, c1, f1⟩ := load_of_read hqE (canRead_of_block_eq (low qb qlt) cq)
  have keep1 : ∀ b', b' ≠ qb → m1.blocks b' = mE.blocks b' := fun b' e => f1 _ _ _ rfl b' e
  -- The store at `__location`, through `p`'s tag.
  have own01 : m1.Own m.next := Mem.Own.of_block_eq (keep1 _ (by omega)) own0
  have this01 : m1.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by rw [r1]; exact this0
  have hw1 : m1.CanWrite (.ptr b off t) := canWrite_of_block_eq ((keep1 b ne).trans (low b hlt)) hw
  have al1 : (m1.blocks b).alive = true := hw1.alive
  have fits1 : off + i32.width ≤ (m1.blocks b).size := by
    rw [keep1 b ne, low b hlt, i32_width]; exact fits b off t rfl
  have poff1 : m1.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := m1) (t := t) 0 al1 (by omega)
  obtain ⟨m2, hs, hw2, hr2, -, n2, o2⟩ := store_canWrite hw1 fits1 adm
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m2, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (operand_at at1 own1 this1 qoffE l1) (write_at at0 own01 this01 poff1 hs))
  have own02 : m2.Own m.next := Mem.Own.of_block_eq (o2 _ (by omega)) own01
  have this02 : m2.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq (o2 _ (by omega))]; exact this01
  have step2 : P.step orc { mem := m2, made := k, stack := [fr.next], status := .running } =
      { mem := m2.release fr.next, made := k, stack := [], status := .ret (some (.ptr b off t)) } :=
    step_ret rfl rfl rfl (operand_var at0.next own02 this02)
  have hrun : P.run orc 2 (construct_atFn.call m [.ptr b off t, .ptr qb qoff qt] k) =
      { mem := m2.release fr.next, made := k, stack := [], status := .ret (some (.ptr b off t)) } := by
    rw [hcall]
    show P.step orc (P.step orc _) = _
    rw [step1, step2]
  refine ⟨2, .ret (some (.ptr b off t)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have loc : fr.next.locals = [m.next, m.next + 1] := rfl
  have rel : ∀ b', b' < m.next → (m2.release fr.next).blocks b' = m2.blocks b' :=
    fun b' lt => Mem.release_other _ _ (by rw [loc]; simp; omega)
  have fresh2 : m2.Fresh := (freshE.load l1).store hs
  refine ⟨rfl, by rw [read_of_block_eq (rel b hlt)]; exact hr2, ?_, canWrite_of_block_eq (rel b hlt) hw2,
    fresh2.release _, by rw [Mem.release_next, n2, n1, nextE]; omega, ?_⟩
  · exact (((Keeps.of_blocks low).trans (Keeps.of_load l1)).trans (Keeps.of_store hs
      (fun pb poff pt qb' qoff' qt' hp hq' => by cases hp; cases hq'; exact ⟨rfl, Nat.le_refl _, Nat.le_refl _⟩)
      ⟨_, _, _, rfl⟩)).trans (Keeps.of_blocks rel)
  · refine Confined.release (Confined.of_fresh fresh2 fun b' le lt => ?_)
    rw [n2, n1, nextE] at lt
    rw [loc]
    simp only [List.mem_cons, List.mem_nil_iff, or_false]
    omega

/-! ## `reset` -/

/-- `p` designates a `ds::Option<int>` whose model is `o`, holding `x`, through a tag that may write
it. -/
structure OptMut (m : Mem) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) : Prop where
  opt : OptAt m p o x
  write : m.CanWrite p

/-- An empty `Option`: `full_` reads 0. -/
theorem OptMut.empty {m : Mem} {p : Value} {o : TbcDs.Opt Int} (rep : o.Rep none) (w : m.CanWrite p)
    (full : m.read (p.shift 4) bool = some (.int 0)) : OptMut m p o none :=
  ⟨⟨rep, w.canRead, by rw [rep.1]; exact full, fun y hy => by rw [rep.2] at hy; cases hy⟩, w⟩

/-- What `reset` and `getMut` need: a fresh memory, and `this`, its one argument, designating a `ds::Option<int>`
whose model is `o`, through a tag that may write it. -/
def ResetPre (p : Value) (o : TbcDs.Opt Int) (x : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ OptMut m p o x

/-- What `reset` does: it returns nothing, its object modeled by what `Opt.reset` gives, which is
empty, and changes only the object's 8 bytes; it neither traps nor throws. -/
def ResetPost (p : Value) (o : TbcDs.Opt Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => v = none ∧ ∃ o', o.reset = .ok o' ∧ OptMut m' p o' none ∧ Writes m m' p 8
  | _, _ => False

theorem reset_correct (P : Program) (found : P.find destroy_atFn.name = some destroy_atFn)
    (found' : P.find __destroy_atFn.name = some __destroy_atFn) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P resetFn (ResetPre p o x) (ResetPost p o) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.opt.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.opt.can
  -- Entry: `this` at `m.next`, the temporary dead at `m.next + 1`.
  let mA := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let mE := mA.alloc (LocalTy.block (.val .ptr) none)
  let fr : Frame := { func := resetFn, locals := [m.next, m.next + 1] }
  have hcall : resetFn.call m [.ptr b off t] k = { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have nextE : mE.next = m.next + 2 := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp [mA]; omega), Mem.alloc_other _ _ (by omega)]
  have selfE : mE.blocks m.next = mA.blocks m.next := Mem.alloc_other _ _ (by simp [mA])
  have ownE : mE.Own m.next := Mem.Own.of_block_eq selfE (own_param m .ptr _)
  have thisE : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq selfE]; exact read_param m .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have freshE : mE.Fresh := (fresh.alloc _).alloc _
  -- The branch loads `full_`, at `this + 4`.
  have r_full : mE.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
    rw [read_of_block_eq (low b hlt)]; exact h.opt.full
  obtain ⟨al, fits⟩ := Mem.read_bounds r_full
  rw [bool_width] at fits
  have hoff4 : mE.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) := offset_in 4 al (by omega)
  have hwE : mE.CanWrite (.ptr b off t) := canWrite_of_block_eq (low b hlt) h.write
  obtain ⟨m1, l1, hw1, r1, n1, o1⟩ := load_canWrite hwE r_full
  have hint : mE.int fr (.copy (.«at» 0 4 bool)) = .ok (m1, if o.full then 1 else 0) :=
    int_of_operand (operand_at at0 ownE thisE hoff4 l1)
  have step1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m1, made := k, stack := [fr.jump (if (if o.full then (1 : Int) else 0) = 0 then 1 else 2)],
        status := .running } :=
    step_branch rfl rfl rfl hint
  have fresh1 : m1.Fresh := freshE.load l1
  have keep1 : Keeps m.next m m1 (.ptr b off t) 8 := (Keeps.of_blocks low).trans (Keeps.of_load l1)
  have n1' : m1.next = m.next + 2 := n1.trans nextE
  have conf1 : Confined m.next m1 [m.next, m.next + 1] :=
    Confined.of_fresh fresh1 fun b' le lt => by rw [n1'] at lt; simp; omega
  have r1' : ∀ b' off' t' ty, b' < m.next → m1.read (.ptr b' off' t') ty = m.read (.ptr b' off' t') ty := by
    intro b' off' t' ty lt
    rw [r1, read_of_block_eq (low b' lt)]
  obtain ⟨o', hres, rep'⟩ := TbcDs.Opt.reset_rep h.opt.rep
  cases hf : o.full with
  | false =>
    -- Empty: `reset` returns at once, and `Opt.reset` leaves the model as it was.
    have hrun : P.run orc 2 (resetFn.call m [.ptr b off t] k) =
        { mem := m1.release (fr.jump 1), made := k, stack := [], status := .ret none } := by
      rw [hcall, run_two, step1, hf]
      exact step_ret_none rfl rfl rfl
    refine ⟨2, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    have rel : ∀ b', b' < m.next → (m1.release (fr.jump 1)).blocks b' = m1.blocks b' :=
      fun b' lt => Mem.release_other _ _ (by simp [fr, Frame.jump]; omega)
    have full' : (m1.release (fr.jump 1)).read ((Value.ptr b off t).shift 4) bool = some (.int 0) := by
      rw [Value.shift, read_of_block_eq (rel b hlt), r1' b _ t bool hlt]
      have := h.opt.full
      rw [hf] at this
      exact this
    have hw' := canWrite_of_block_eq (rel b hlt) hw1
    exact ⟨rfl, o', hres, OptMut.empty rep' hw' full',
      ⟨keep1.trans (Keeps.of_blocks rel), hw', fresh1.release _, by rw [Mem.release_next, n1']; omega,
        conf1.release⟩⟩
  | true =>
    -- Full: `reset` ends the value with `std::destroy_at(&value_)` and clears `full_`.
    obtain ⟨y, rfl⟩ : ∃ y, x = some y := by
      have := h.opt.rep.1; rw [hf] at this; cases x with
      | none => cases this
      | some y => exact ⟨y, rfl⟩
    have hval : m.read (.ptr b off t) i32 = some (.int y) := h.opt.value y h.opt.rep.2
    let fr2 := fr.jump 2
    let mL := (m1.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let frL : Frame := { fr2 with locals := fr2.locals.set 1 m1.next }.next
    have stepL : P.step orc { mem := m1, made := k, stack := [fr2], status := .running } =
        { mem := mL, made := k, stack := [frL], status := .running } :=
      step_stmt rfl (by simp) (exec_live (t := .val .ptr) rfl rfl)
    have lowL : ∀ b', b' ≠ m.next + 1 → b' ≠ m.next + 2 → mL.blocks b' = m1.blocks b' := fun b' ne1 ne2 => by
      rw [Mem.alloc_other _ _ (by simp [n1']; exact ne2), Mem.endBlock_other _ ne1]
    have selfL : mL.blocks m.next = mE.blocks m.next := by
      rw [lowL _ (by omega) (by omega), o1 _ (by omega)]
    have ownL : mL.Own m.next := Mem.Own.of_block_eq selfL ownE
    have thisL : mL.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
      rw [read_of_block_eq selfL]; exact thisE
    have atL0 : frL.At 0 m.next .ptr := ⟨rfl, rfl⟩
    have atL1 : frL.At 1 (m.next + 2) .ptr := ⟨by simp [frL, fr2, fr, Frame.jump, Frame.next, n1'], rfl⟩
    have ownT : mL.Own (m.next + 2) := by
      have := Mem.own_alloc_fresh (m1.endBlock (m.next + 1)) .«local» MemTy.ptr.width
      simpa [n1'] using this
    have sizeT : (mL.blocks (m.next + 2)).size = MemTy.ptr.width := by
      have := size_fresh (m1.endBlock (m.next + 1)) .«local» MemTy.ptr.width
      simpa [n1'] using this
    have bL : mL.blocks b = m1.blocks b := lowL b (by omega) (by omega)
    have offL : mL.offset (.ptr b off t) (0 : Int) 1 = .ok (.ptr b off t) := by
      have := offset_in (m := mL) (b := b) (off := off) (t := t) 0 (by rw [bL]; exact hw1.alive) (by
        rw [bL]; have := (Mem.read_bounds (r1 ▸ r_full)).2; omega)
      simpa using this
    obtain ⟨mS, hS, ownS, rS, -, nS, oS⟩ :=
      store_own (off := 0) (ty := .ptr) (v := .ptr b off t) ownT (by rw [sizeT]; simp) rfl
    have stepA : P.step orc { mem := mL, made := k, stack := [frL], status := .running } =
        { mem := mS, made := k, stack := [frL.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset atL0 ownL thisL offL) (write_var atL1 hS))
    have bS : mS.blocks b = m1.blocks b := (oS b (by omega)).trans bL
    have freshS : mS.Fresh := ((fresh1.endBlock _).alloc _).store hS
    have nextS : mS.next = m.next + 3 := by rw [nS]; simp [mL, n1']
    have keepS : Keeps m.next m1 mS (.ptr b off t) 8 :=
      Keeps.of_blocks fun b' lt => (oS b' (by omega)).trans (lowL b' (by omega) (by omega))
    have confS : Confined m.next mS ([m.next, m.next + 1].set 1 m1.next) :=
      (conf1.live (x := 1) rfl _).of_alive (alive_store hS)
    -- The call of `std::destroy_at(&value_)`.
    let frS := frL.next
    have ownS0 : mS.Own m.next := Mem.Own.of_block_eq (oS _ (by omega)) ownL
    have atS1 : frS.At 1 (m.next + 2) .ptr := atL1.next
    have eval : mS.operands frS [.copy (.var 1)] = .ok (mS, [.ptr b off t]) := by
      simp only [Mem.operands, operand_var atS1 ownS rS, Res.ok_bind, Res.pure_eq]
    have pre : KillPre (.ptr b off t) mS [.ptr b off t] :=
      ⟨freshS, rfl, canWrite_of_block_eq bS hw1, .int y, by
        rw [read_of_block_eq bS, r1' b off t i32 hlt]; exact hval⟩
    obtain ⟨n, r, m', hpost, hafter⟩ :=
      call_rule (o := orc) (s := { mem := mS, made := k, stack := [frS], status := .running })
        (destroy_at_correct P found' (.ptr b off t)) rfl rfl rfl eval found pre
    cases r with
    | trap => exact hpost.elim
    | unwind e => exact hpost.elim
    | ret rv =>
      obtain ⟨rfl, hk', wr⟩ := hpost
      generalize hs : P.run orc n { mem := mS, made := k, stack := [frS], status := .running } = s at hafter
      obtain ⟨sm, sk, sstack, sstatus⟩ := s
      obtain ⟨hm, rfl, rfl⟩ := hafter
      simp only at hm
      subst sm
      have stepR : P.step orc { mem := m', made := sk, stack := [frS], status := .ret none } =
          { mem := m', made := sk, stack := [frS.next], status := .running } := step_resume rfl
      -- `full_ = false`, through `this`.
      have ltS : m.next < mS.next := by omega
      have own' : m'.Own m.next := wr.keeps.own _ ltS ownS0
      have this' : m'.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
        rw [wr.keeps.read _ _ _ _ ltS (fun pb poff pt e => by cases e; exact Or.inl (by omega)),
          read_of_block_eq (oS _ (by omega))]
        exact thisL
      have full' : m'.read (.ptr b (off + 4) t) bool = some (.int 1) := by
        rw [wr.keeps.read _ _ _ _ (by omega) (fun pb poff pt e => by cases e; exact Or.inr (Or.inr (Nat.le_refl _))),
          read_of_block_eq bS, r1' b _ t bool hlt]
        have := h.opt.full
        rw [hf] at this
        exact this
      obtain ⟨al', fits'⟩ := Mem.read_bounds full'
      rw [bool_width] at fits'
      have off4' : m'.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
        offset_in 4 al' (by omega)
      obtain ⟨m'', hs'', hw'', hr'', -, n'', o''⟩ := store_canWrite (wr.write.move (off + 4)) (by rw [bool_width]; exact fits') (v := .int 0) rfl
      have stepW : P.step orc { mem := m', made := sk, stack := [frS.next], status := .running } =
          { mem := m'', made := sk, stack := [frS.next.next], status := .running } :=
        step_stmt rfl (by simp) (exec_assign rvalue_const (write_at atL0.next.next own' this' off4' hs''))
      have stepE : P.step orc { mem := m'', made := sk, stack := [frS.next.next], status := .running } =
          { mem := m''.release frS.next.next, made := sk, stack := [], status := .ret none } :=
        step_ret_none rfl rfl rfl
      have hrun : P.run orc (3 + n + 3) (resetFn.call m [.ptr b off t] k) =
          { mem := m''.release frS.next.next, made := sk, stack := [], status := .ret none } := by
        rw [hcall, run_add, run_add]
        have e3 : P.run orc 3 { mem := mE, made := k, stack := [fr], status := .running } =
            { mem := mS, made := k, stack := [frS], status := .running } := by
          show P.step orc (P.step orc (P.step orc _)) = _
          rw [step1, hf]
          exact (congrArg (P.step orc) stepL).trans stepA
        rw [e3, hs]
        show P.step orc (P.step orc (P.step orc _)) = _
        rw [stepR, stepW, stepE]
      refine ⟨3 + n + 3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
      rw [hrun]
      have loc : frS.next.next.locals = [m.next, m.next + 2] := by
        simp [frS, frL, fr2, fr, Frame.jump, Frame.next, n1']
      have rel : ∀ b', b' < m.next → (m''.release frS.next.next).blocks b' = m''.blocks b' :=
        fun b' lt => Mem.release_other _ _ (by rw [loc]; simp; omega)
      have hwF := canWrite_of_block_eq (rel b hlt) (hw''.move off)
      have fullF : (m''.release frS.next.next).read ((Value.ptr b off t).shift 4) bool = some (.int 0) := by
        rw [Value.shift, read_of_block_eq (rel b hlt)]; exact hr''
      refine ⟨rfl, o', hres, OptMut.empty rep' hwF fullF, ⟨?_, hwF, (wr.fresh.store hs'').release _,
        by rw [Mem.release_next, n'']; exact Nat.le_trans (by omega) wr.next, ?_⟩⟩
      · refine ((((keep1.trans keepS).trans ((wr.keeps.mono (by omega)).widen (by omega))).trans
          (Keeps.of_store hs'' (fun pb poff pt qb qoff qt hp hq => ?_) ⟨_, _, _, rfl⟩)).trans (Keeps.of_blocks rel))
        cases hp; cases hq
        exact ⟨rfl, by omega, by rw [bool_width]; omega⟩
      · have conf' : Confined m.next m'' ([m.next, m.next + 1].set 1 m1.next) :=
          (confS.call wr.keeps wr.dead).of_alive (alive_store hs'')
        have : frS.next.next.locals = [m.next, m.next + 1].set 1 m1.next := rfl
        rw [← this] at conf'
        exact conf'.release

/-! ## `emplace<int>(int&&)` -/

/-- What `emplace` needs: a fresh memory; `this` and the argument; `this` designating a
`ds::Option<int>` whose model is `o`, through a tag that may write it; and the argument designating
`y`, an `int`, in another block. -/
def EmplacePre (p q : Value) (o : TbcDs.Opt Int) (x : Option Int) (y : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, q] ∧ OptMut m p o x ∧ m.read q i32 = some (.int y) ∧ i32.admits (.int y) = true ∧
    m.CanRead q ∧ Disjoint p q

/-- What `emplace` does: it returns `this`, its object modeled by what `Opt.emplace` gives, which holds
`y`, and changes only the object's 8 bytes; it neither traps nor throws. -/
def EmplacePost (p : Value) (o : TbcDs.Opt Int) (y : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => v = some p ∧ ∃ o', o.emplace y = .ok o' ∧ OptMut m' p o' (some y) ∧ Writes m m' p 8
  | _, _ => False

theorem emplace_correct (P : Program) (found : P.find resetFn.name = some resetFn)
    (found_c : P.find construct_atFn.name = some construct_atFn)
    (found_d : P.find destroy_atFn.name = some destroy_atFn)
    (found_dd : P.find __destroy_atFn.name = some __destroy_atFn)
    (p q : Value) (o : TbcDs.Opt Int) (x : Option Int) (y : Int) :
    Triple P emplaceFn (EmplacePre p q o x y) (EmplacePost p o y) := by
  intro orc m vs k ⟨fresh, hvs, h, hq, adm, cq, disj⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.opt.can.ptr
  obtain ⟨qb, qoff, qt, rfl⟩ := cq.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.opt.can
  have qlt : qb < m.next := fresh.lt_of_canRead cq
  have ne : b ≠ qb := disj _ _ _ _ _ _ rfl rfl
  -- Entry: `this` at `m.next`, the argument at `m.next + 1`, the two temporaries dead after them.
  let mA := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let mB := mA.alloc (LocalTy.block (.val .ptr) (some (.ptr qb qoff qt)))
  let mC := mB.alloc (LocalTy.block (.val .ptr) none)
  let mE := mC.alloc (LocalTy.block (.val .ptr) none)
  let fr : Frame := { func := emplaceFn, locals := [m.next, m.next + 1, m.next + 2, m.next + 3] }
  have hcall : emplaceFn.call m [.ptr b off t, .ptr qb qoff qt] k =
      { mem := mE, made := k, stack := [fr], status := .running } := rfl
  have nextE : mE.next = m.next + 4 := rfl
  have low : ∀ b', b' < m.next → mE.blocks b' = m.blocks b' := fun b' lt => by
    rw [Mem.alloc_other _ _ (by simp [mC, mB, mA] <;> omega), Mem.alloc_other _ _ (by simp [mB, mA] <;> omega),
      Mem.alloc_other _ _ (by simp [mA]; omega), Mem.alloc_other _ _ (by omega)]
  have self0 : mE.blocks m.next = mA.blocks m.next := by
    rw [Mem.alloc_other _ _ (by simp [mC, mB, mA] <;> omega), Mem.alloc_other _ _ (by simp [mB, mA] <;> omega),
      Mem.alloc_other _ _ (by simp [mA])]
  have self1 : mE.blocks (m.next + 1) = mB.blocks (m.next + 1) := by
    rw [Mem.alloc_other _ _ (by simp [mC, mB, mA] <;> omega), Mem.alloc_other _ _ (by simp [mB, mA])]
  have own0 : mE.Own m.next := Mem.Own.of_block_eq self0 (own_param m .ptr _)
  have this0 : mE.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq self0]; exact read_param m .ptr _ 0
  have own1 : mE.Own (m.next + 1) := Mem.Own.of_block_eq self1 (own_param mA .ptr _)
  have arg1 : mE.read (.ptr (m.next + 1) 0 0) .ptr = some (.ptr qb qoff qt) := by
    rw [read_of_block_eq self1]; exact read_param mA .ptr _ 0
  have at0 : fr.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have freshE : mE.Fresh := (((fresh.alloc _).alloc _).alloc _).alloc _
  have conf0 : Confined m.next mE [m.next, m.next + 1, m.next + 2, m.next + 3] :=
    Confined.of_fresh freshE fun b' le lt => by rw [nextE] at lt; simp; omega
  have bE : mE.blocks b = m.blocks b := low b hlt
  -- `reset()`.
  have eval0 : mE.operands fr [.copy (.var 0)] = .ok (mE, [.ptr b off t]) := by
    simp only [Mem.operands, operand_var at0 own0 this0, Res.ok_bind, Res.pure_eq]
  have pre0 : ResetPre (.ptr b off t) o x mE [.ptr b off t] :=
    ⟨freshE, rfl, h.opt.of_block_eq (fun b0 off0 t0 e => by cases e; exact bE), canWrite_of_block_eq bE h.write⟩
  obtain ⟨n1, r1, m1, hpost1, hafter1⟩ :=
    call_rule (o := orc) (s := { mem := mE, made := k, stack := [fr], status := .running })
      (reset_correct P found_d found_dd (.ptr b off t) o x) rfl rfl rfl eval0 found pre0
  cases r1 with
  | trap => exact hpost1.elim
  | unwind e => exact hpost1.elim
  | ret rv1 =>
  obtain ⟨rfl, o1, -, om1, wr1⟩ := hpost1
  generalize hs1 : P.run orc n1 { mem := mE, made := k, stack := [fr], status := .running } = s1 at hafter1
  obtain ⟨sm1, sk1, sstack1, sstatus1⟩ := s1
  obtain ⟨hm1, rfl, rfl⟩ := hafter1
  simp only at hm1
  subst sm1
  have stepR1 : P.step orc { mem := m1, made := sk1, stack := [fr], status := .ret none } =
      { mem := m1, made := sk1, stack := [fr.next], status := .running } := step_resume rfl
  have ltE : ∀ b', b' < m.next + 4 → b' < mE.next := fun b' lt => by rw [nextE]; exact lt
  have own01 : m1.Own m.next := wr1.keeps.own _ (ltE _ (by omega)) own0
  have this01 : m1.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [wr1.keeps.read _ _ _ _ (ltE _ (by omega)) (fun pb poff pt e => by cases e; exact Or.inl (by omega))]
    exact this0
  have own11 : m1.Own (m.next + 1) := wr1.keeps.own _ (ltE _ (by omega)) own1
  have arg11 : m1.read (.ptr (m.next + 1) 0 0) .ptr = some (.ptr qb qoff qt) := by
    rw [wr1.keeps.read _ _ _ _ (ltE _ (by omega)) (fun pb poff pt e => by cases e; exact Or.inl (by omega))]
    exact arg1
  have next1 : m.next + 4 ≤ m1.next := wr1.next
  have conf1 : Confined m.next m1 [m.next, m.next + 1, m.next + 2, m.next + 3] := conf0.call wr1.keeps wr1.dead
  -- `live 2` and `&value_` into it.
  let fr1 := fr.next
  let mL2 := (m1.endBlock (m.next + 2)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let frL2 : Frame := { fr1 with locals := fr1.locals.set 2 m1.next }.next
  have stepL2 : P.step orc { mem := m1, made := sk1, stack := [fr1], status := .running } =
      { mem := mL2, made := sk1, stack := [frL2], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) rfl rfl)
  have lowL2 : ∀ b', b' ≠ m.next + 2 → b' ≠ m1.next → mL2.blocks b' = m1.blocks b' := fun b' ne1 ne2 => by
    rw [Mem.alloc_other (m1.endBlock (m.next + 2)) _ (by simpa using ne2), Mem.endBlock_other _ ne1]
  have own0L : mL2.Own m.next := Mem.Own.of_block_eq (lowL2 _ (by omega) (by omega)) own01
  have this0L : mL2.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq (lowL2 _ (by omega) (by omega))]; exact this01
  have atL0 : frL2.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have atL2 : frL2.At 2 m1.next .ptr := ⟨by simp [frL2, fr1, fr, Frame.next], rfl⟩
  have ownT2 : mL2.Own m1.next := Mem.own_alloc_fresh _ _ _
  have sizeT2 : (mL2.blocks m1.next).size = MemTy.ptr.width := size_fresh _ _ _
  have bL2 : mL2.blocks b = m1.blocks b := lowL2 b (by omega) (by omega)
  have full1 : m1.read (.ptr b (off + 4) t) bool = some (.int 0) := by
    have := om1.opt.full
    rw [om1.opt.rep.1] at this
    exact this
  obtain ⟨al1, fits1⟩ := Mem.read_bounds full1
  rw [bool_width] at fits1
  have offL2 : mL2.offset (.ptr b off t) (0 : Int) 1 = .ok (.ptr b off t) := by
    have := offset_in (m := mL2) (b := b) (off := off) (t := t) 0 (by rw [bL2]; exact al1) (by rw [bL2]; omega)
    simpa using this
  obtain ⟨mS2, hS2, ownS2, rS2, -, nS2, oS2⟩ :=
    store_own (off := 0) (ty := .ptr) (v := .ptr b off t) ownT2 (by rw [sizeT2]; simp) rfl
  have stepA2 : P.step orc { mem := mL2, made := sk1, stack := [frL2], status := .running } =
      { mem := mS2, made := sk1, stack := [frL2.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_offset atL0 own0L this0L offL2) (write_var atL2 hS2))
  have lowS2 : ∀ b', b' ≠ m.next + 2 → b' ≠ m1.next → mS2.blocks b' = m1.blocks b' :=
    fun b' ne1 ne2 => (oS2 b' ne2).trans (lowL2 b' ne1 ne2)
  have freshS2 : mS2.Fresh := ((wr1.fresh.endBlock _).alloc _).store hS2
  have nextS2 : mS2.next = m1.next + 1 := by rw [nS2]; rfl
  have confS2 : Confined m.next mS2 ([m.next, m.next + 1, m.next + 2, m.next + 3].set 2 m1.next) :=
    (conf1.live (x := 2) rfl _).of_alive (alive_store hS2)
  -- `std::construct_at(&value_, std::forward<int>(arguments))`.
  let frS2 := frL2.next
  have atS2 : frS2.At 2 m1.next .ptr := atL2.next
  have atS1 : frS2.At 1 (m.next + 1) .ptr := ⟨by simp [frS2, frL2, fr1, fr, Frame.next], rfl⟩
  have ownS21 : mS2.Own (m.next + 1) := Mem.Own.of_block_eq (lowS2 _ (by omega) (by omega)) own11
  have argS2 : mS2.read (.ptr (m.next + 1) 0 0) .ptr = some (.ptr qb qoff qt) := by
    rw [read_of_block_eq (lowS2 _ (by omega) (by omega))]; exact arg11
  have eval3 : mS2.operands frS2 [.copy (.var 2), .copy (.var 1)] = .ok (mS2, [.ptr b off t, .ptr qb qoff qt]) := by
    simp only [Mem.operands, operand_var atS2 ownS2 rS2, operand_var atS1 ownS21 argS2, Res.ok_bind, Res.pure_eq]
  have bS2 : mS2.blocks b = m1.blocks b := lowS2 b (by omega) (by omega)
  have qbS2 : mS2.blocks qb = m1.blocks qb := lowS2 qb (by omega) (by omega)
  have hq1 : m1.read (.ptr qb qoff qt) i32 = some (.int y) := by
    rw [wr1.keeps.read _ _ _ _ (by omega) (fun pb poff pt e => by cases e; exact Or.inl (Ne.symm ne)),
      read_of_block_eq (low qb qlt)]
    exact hq
  have cq1 : m1.CanRead (.ptr qb qoff qt) :=
    wr1.keeps.can _ _ _ (by omega) (fun pb poff pt e => by cases e; exact Ne.symm ne)
      (canRead_of_block_eq (low qb qlt) cq)
  have pre3 : ConstructPre (.ptr b off t) (.ptr qb qoff qt) y mS2 [.ptr b off t, .ptr qb qoff qt] :=
    ⟨freshS2, rfl, canWrite_of_block_eq bS2 om1.write, fun pb poff pt e => by cases e; rw [bS2]; omega,
      by rw [read_of_block_eq qbS2]; exact hq1, adm, canRead_of_block_eq qbS2 cq1, disj⟩
  obtain ⟨n2, r2, m3, hpost3, hafter3⟩ :=
    call_rule (o := orc) (s := { mem := mS2, made := sk1, stack := [frS2], status := .running })
      (construct_at_correct P (.ptr b off t) (.ptr qb qoff qt) y) rfl rfl rfl eval3 found_c pre3
  cases r2 with
  | trap => exact hpost3.elim
  | unwind e => exact hpost3.elim
  | ret rv3 =>
  obtain ⟨rfl, hval3, wr3⟩ := hpost3
  generalize hs3 : P.run orc n2 { mem := mS2, made := sk1, stack := [frS2], status := .running } = s3 at hafter3
  obtain ⟨sm3, sk3, sstack3, sstatus3⟩ := s3
  obtain ⟨hm3, rfl, rfl⟩ := hafter3
  simp only at hm3
  subst sm3
  have stepR3 : P.step orc { mem := m3, made := sk3, stack := [frS2], status := .ret (some (.ptr b off t)) } =
      { mem := m3, made := sk3, stack := [frS2.next], status := .running } := step_resume rfl
  -- `full_ = true`.
  have ltS2 : ∀ b', b' < m1.next → b' < mS2.next := fun b' lt => by rw [nextS2]; omega
  have own03 : m3.Own m.next := wr3.keeps.own _ (ltS2 _ (by omega)) (Mem.Own.of_block_eq (lowS2 _ (by omega) (by omega)) own01)
  have this03 : m3.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [wr3.keeps.read _ _ _ _ (ltS2 _ (by omega)) (fun pb poff pt e => by cases e; exact Or.inl (by omega)),
      read_of_block_eq (lowS2 _ (by omega) (by omega))]
    exact this01
  have full3 : m3.read (.ptr b (off + 4) t) bool = some (.int 0) := by
    rw [wr3.keeps.read _ _ _ _ (ltS2 _ (by omega)) (fun pb poff pt e => by cases e; exact Or.inr (Or.inr (Nat.le_refl _))),
      read_of_block_eq bS2]
    exact full1
  obtain ⟨al3, fits3⟩ := Mem.read_bounds full3
  rw [bool_width] at fits3
  have off43 : m3.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) := offset_in 4 al3 (by omega)
  obtain ⟨m4, hs4, hw4, hr4, -, n4, o4⟩ :=
    store_canWrite (wr3.write.move (off + 4)) (by rw [bool_width]; exact fits3) (v := .int 1) rfl
  let frS3 := frS2.next
  have atS30 : frS3.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have stepW : P.step orc { mem := m3, made := sk3, stack := [frS3], status := .running } =
      { mem := m4, made := sk3, stack := [frS3.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at atS30 own03 this03 off43 hs4))
  have val4 : m4.read (.ptr b off t) i32 = some (.int y) := by
    rw [read_store_disjoint hs4 (fun b0 off0 t0 off' t' e e' => by
      cases e; cases e'; exact Or.inl (by rw [i32_width]; exact Nat.le_refl _))]
    exact hval3
  have own04 : m4.Own m.next := Mem.Own.of_block_eq (o4 _ (by omega)) own03
  have this04 : m4.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq (o4 _ (by omega))]; exact this03
  have fresh4 : m4.Fresh := wr3.fresh.store hs4
  have conf4 : Confined m.next m4 ([m.next, m.next + 1, m.next + 2, m.next + 3].set 2 m1.next) :=
    (confS2.call wr3.keeps wr3.dead).of_alive (alive_store hs4)
  have next3 : m1.next + 1 ≤ m3.next := by have := wr3.next; rw [nextS2] at this; exact this
  -- `live 3` and `&value_` into it, which `emplace` returns.
  let fr4 := frS3.next
  let mL3 := (m4.endBlock (m.next + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let frL3 : Frame := { fr4 with locals := fr4.locals.set 3 m4.next }.next
  have stepL3 : P.step orc { mem := m4, made := sk3, stack := [fr4], status := .running } =
      { mem := mL3, made := sk3, stack := [frL3], status := .running } :=
    step_stmt rfl (by simp) (exec_live (t := .val .ptr) rfl rfl)
  have lowL3 : ∀ b', b' ≠ m.next + 3 → b' ≠ m4.next → mL3.blocks b' = m4.blocks b' := fun b' ne1 ne2 => by
    rw [Mem.alloc_other (m4.endBlock (m.next + 3)) _ (by simpa using ne2), Mem.endBlock_other _ ne1]
  have own0L3 : mL3.Own m.next := Mem.Own.of_block_eq (lowL3 _ (by omega) (by omega)) own04
  have this0L3 : mL3.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq (lowL3 _ (by omega) (by omega))]; exact this04
  have atL30 : frL3.At 0 m.next .ptr := ⟨rfl, rfl⟩
  have atL33 : frL3.At 3 m4.next .ptr := ⟨by simp [frL3, fr4, frS3, frS2, frL2, fr1, fr, Frame.next], rfl⟩
  have ownT3 : mL3.Own m4.next := Mem.own_alloc_fresh _ _ _
  have sizeT3 : (mL3.blocks m4.next).size = MemTy.ptr.width := size_fresh _ _ _
  have bL3 : mL3.blocks b = m4.blocks b := lowL3 b (by omega) (by omega)
  have offL3 : mL3.offset (.ptr b off t) (0 : Int) 1 = .ok (.ptr b off t) := by
    have := offset_in (m := mL3) (b := b) (off := off) (t := t) 0 (by rw [bL3]; exact hw4.alive) (by
      rw [bL3]; have := (Mem.read_bounds hr4).2; rw [bool_width] at this; omega)
    simpa using this
  obtain ⟨mS3, hS3, ownS3, rS3, -, nS3, oS3⟩ :=
    store_own (off := 0) (ty := .ptr) (v := .ptr b off t) ownT3 (by rw [sizeT3]; simp) rfl
  have stepA3 : P.step orc { mem := mL3, made := sk3, stack := [frL3], status := .running } =
      { mem := mS3, made := sk3, stack := [frL3.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_offset atL30 own0L3 this0L3 offL3) (write_var atL33 hS3))
  have stepE : P.step orc { mem := mS3, made := sk3, stack := [frL3.next], status := .running } =
      { mem := mS3.release frL3.next, made := sk3, stack := [], status := .ret (some (.ptr b off t)) } :=
    step_ret rfl rfl rfl (operand_var atL33.next ownS3 rS3)
  have hrun : P.run orc (n1 + 3 + n2 + 5) (emplaceFn.call m [.ptr b off t, .ptr qb qoff qt] k) =
      { mem := mS3.release frL3.next, made := sk3, stack := [], status := .ret (some (.ptr b off t)) } := by
    rw [hcall, run_add, run_add, run_add, hs1]
    have e3 : P.run orc 3 { mem := m1, made := sk1, stack := [fr], status := .ret none } =
        { mem := mS2, made := sk1, stack := [frS2], status := .running } := by
      rw [run_three, stepR1]
      exact (congrArg (P.step orc) stepL2).trans stepA2
    rw [e3, hs3]
    show P.step orc (P.step orc (P.step orc (P.step orc (P.step orc _)))) = _
    rw [stepR3, stepW]
    exact (congrArg (P.step orc) ((congrArg (P.step orc) stepL3).trans stepA3)).trans stepE
  refine ⟨n1 + 3 + n2 + 5, .ret (some (.ptr b off t)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have locF : frL3.next.locals = ([m.next, m.next + 1, m.next + 2, m.next + 3].set 2 m1.next).set 3 m4.next := rfl
  have rel : ∀ b', b' < m.next → (mS3.release frL3.next).blocks b' = mS3.blocks b' :=
    fun b' lt => Mem.release_other _ _ (by rw [locF]; simp; omega)
  have bF : (mS3.release frL3.next).blocks b = m4.blocks b := (rel b hlt).trans ((oS3 b (by omega)).trans bL3)
  obtain ⟨o', hemp, rep'⟩ := TbcDs.Opt.emplace_rep h.opt.rep y
  have hwF : (mS3.release frL3.next).CanWrite (.ptr b off t) := canWrite_of_block_eq bF (hw4.move off)
  refine ⟨rfl, o', hemp, ⟨⟨rep', hwF.canRead, ?_, ?_⟩, hwF⟩, ⟨?_, hwF, ?_, ?_, ?_⟩⟩
  · rw [Value.shift, read_of_block_eq bF, rep'.1]; exact hr4
  · intro y' hy'
    rw [rep'.2] at hy'
    cases hy'
    rw [read_of_block_eq bF]; exact val4
  · refine (((((Keeps.of_blocks low).trans (wr1.keeps.mono (by omega))).trans
      (Keeps.of_blocks fun b' lt => lowS2 b' (by omega) (by omega))).trans
      ((wr3.keeps.mono (by omega)).widen (by omega))).trans
      (Keeps.of_store hs4 (fun pb poff pt qb' qoff' qt' hp hq' => ?_) ⟨_, _, _, rfl⟩)).trans
      (Keeps.of_blocks fun b' lt => (rel b' lt).trans ((oS3 b' (by omega)).trans (lowL3 b' (by omega) (by omega))))
    cases hp; cases hq'
    exact ⟨rfl, by omega, by rw [bool_width]; omega⟩
  · exact (((fresh4.endBlock _).alloc _).store hS3).release _
  · rw [Mem.release_next, nS3]
    show m.next ≤ m4.next + 1
    omega
  · have conf' : Confined m.next mS3 (([m.next, m.next + 1, m.next + 2, m.next + 3].set 2 m1.next).set 3 m4.next) :=
      (conf4.live (x := 3) (by simp) _).of_alive (alive_store hS3)
    rw [← locF] at conf'
    exact conf'.release

/-! ## The lowered unit as a program -/

/-- The functions of the lowered unit find one another by name: the hypotheses of the theorems above
hold of `program`. -/
theorem program_finds :
    program.find resetFn.name = some resetFn ∧ program.find construct_atFn.name = some construct_atFn ∧
      program.find destroy_atFn.name = some destroy_atFn ∧ program.find __destroy_atFn.name = some __destroy_atFn := by
  decide +kernel

theorem get_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program getFn (GetPre p o x) (GetPost p o) := get_correct program p o x

theorem reset_program (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple program resetFn (ResetPre p o x) (ResetPost p o) :=
  reset_correct program program_finds.2.2.1 program_finds.2.2.2 p o x

theorem emplace_program (p q : Value) (o : TbcDs.Opt Int) (x : Option Int) (y : Int) :
    Triple program emplaceFn (EmplacePre p q o x y) (EmplacePost p o y) :=
  emplace_correct program program_finds.1 program_finds.2.1 program_finds.2.2.1 program_finds.2.2.2 p q o x y

/-- `emplace` never reaches undefined behavior, at any fuel. -/
theorem emplace_not_ub {p q : Value} {o : TbcDs.Opt Int} {x : Option Int} {y : Int} {m : Mem} {vs : List Value}
    (h : EmplacePre p q o x y m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (emplaceFn.call m vs k)).status ≠ .ub :=
  (emplace_program p q o x y).no_ub orc k h

end TbcHeap.Lowered.OptionInt
