import TbcHeap.Semantics

/-!
# Calls

A frame's step never looks below it, so a run of a function alone on the stack is the run of the
same function above any caller, until it returns into it (`run_lift`). From that, the derived call
rule: when a callee's triple holds, a call of it from any frame reaches the callee's postcondition
on the outcome it ended with, handed back to the caller (`call_rule`): a value returns to the
caller, a trap traps it, and an exception goes to its block's unwind label or unwinds it. A proof
about a caller then uses the callee's triple, not its code.

Final states are fixed points of the step, so a run that reaches one other than undefined behavior
never reaches undefined behavior, at any fuel (`terminal_not_ub`).
-/

namespace TbcHeap

open TbcCore (Res)

/-- The state with frames `r` below its stack. -/
def State.lift (r : List Frame) (s : State) : State := { s with stack := s.stack ++ r }

theorem step_lift (P : Program) (o : Oracle) (r : List Frame) {s : State} (h : s.stack ≠ []) :
    P.step o (s.lift r) = (P.step o s).lift r := by
  obtain ⟨mem, made, stack, status⟩ := s
  cases stack with
  | nil => exact absurd rfl h
  | cons fr more =>
    cases status with
    | running =>
      simp only [State.lift, Program.step, List.cons_append]
      split <;> simp [List.append_assoc]
    | ret v =>
      simp only [State.lift, Program.step, List.cons_append]
      split <;> rfl
    | unwind e =>
      simp only [State.lift, Program.step, List.cons_append, State.unwindInto]
      split <;> rfl
    | trap => rfl
    | ub => rfl

/-- A run that keeps a frame on its stack runs the same above any caller. -/
theorem run_lift (P : Program) (o : Oracle) (r : List Frame) :
    ∀ n s, (∀ i < n, (P.run o i s).stack ≠ []) → P.run o n (s.lift r) = (P.run o n s).lift r
  | 0, _, _ => rfl
  | n + 1, s, h => by
    simp only [Program.run]
    have h0 : s.stack ≠ [] := h 0 (Nat.zero_lt_succ _)
    rw [step_lift P o r h0]
    exact run_lift P o r n (P.step o s) (fun i hi => h (i + 1) (by omega))

theorem run_add (P : Program) (o : Oracle) : ∀ a b s, P.run o (a + b) s = P.run o b (P.run o a s)
  | 0, b, s => by simp [Program.run]
  | a + 1, b, s => by
    rw [Nat.add_right_comm]
    exact run_add P o a b (P.step o s)

/-- A state the step leaves as it is: a trap, undefined behavior, or a return or exception out of
the run's function. -/
def State.Final (s : State) : Prop :=
  s.status = .trap ∨ s.status = .ub ∨ (s.stack = [] ∧ s.status ≠ .running)

theorem step_final (P : Program) (o : Oracle) {s : State} (h : s.Final) : P.step o s = s := by
  obtain ⟨mem, made, stack, status⟩ := s
  rcases h with h | h | ⟨h1, h2⟩
  · simp only at h; subst h; rfl
  · simp only at h; subst h; rfl
  · simp only at h1 h2; subst h1
    cases status with
    | running => exact absurd rfl h2
    | _ => rfl

theorem run_final (P : Program) (o : Oracle) {s : State} (h : s.Final) : ∀ n, P.run o n s = s
  | 0 => rfl
  | n + 1 => by
    simp only [Program.run]
    rw [step_final P o h]
    exact run_final P o h n

/-- A run that reaches a final state other than undefined behavior never reaches it. -/
theorem terminal_not_ub (P : Program) (o : Oracle) {s : State} {n : Nat} (hf : (P.run o n s).Final)
    (hn : (P.run o n s).status ≠ .ub) : ∀ j, (P.run o j s).status ≠ .ub := by
  intro j hj
  by_cases le : n ≤ j
  · obtain ⟨d, rfl⟩ := Nat.exists_eq_add_of_le le
    rw [run_add, run_final P o hf] at hj
    exact hn hj
  · obtain ⟨d, e⟩ := Nat.exists_eq_add_of_le (Nat.le_of_lt (Nat.lt_of_not_le le))
    have : (P.run o j s).Final := Or.inr (Or.inl hj)
    rw [e, run_add, run_final P o this] at hn
    exact hn hj

/-- On an empty stack, a run stays or reaches undefined behavior. -/
theorem run_nil (P : Program) (o : Oracle) :
    ∀ d s, s.stack = [] → P.run o d s = s ∨ P.run o d s = { s with status := .ub }
  | 0, _, _ => Or.inl rfl
  | d + 1, s, h => by
    obtain ⟨mem, made, stack, status⟩ := s
    simp only at h
    subst h
    simp only [Program.run]
    cases status with
    | running =>
      right
      exact run_final P o (Or.inr (Or.inl rfl)) d
    | _ => exact run_nil P o d _ rfl

/-- The first time a run's stack is empty. -/
theorem first_empty (P : Program) (o : Oracle) :
    ∀ n s, (P.run o n s).stack = [] → ∃ j ≤ n, (P.run o j s).stack = [] ∧ ∀ i < j, (P.run o i s).stack ≠ []
  | 0, _, h => ⟨0, Nat.le_refl _, h, fun _ hi => absurd hi (Nat.not_lt_zero _)⟩
  | n + 1, s, h => by
    by_cases e : s.stack = []
    · exact ⟨0, Nat.zero_le _, e, fun _ hi => absurd hi (Nat.not_lt_zero _)⟩
    · obtain ⟨j, hj, hjs, hi⟩ := first_empty P o n (P.step o s) h
      refine ⟨j + 1, by omega, hjs, fun i hi' => ?_⟩
      cases i with
      | zero => exact e
      | succ i => exact hi i (by omega)

/-- How a run of a function ended: it returned a value or none, a frame of it trapped, or an
exception unwound out of it. -/
inductive Outcome where
  | ret (value : Option Value)
  | trap
  | unwind (exn : String)
  deriving DecidableEq, Repr

/-- `s` ends a run with outcome `r`: the run's function returned or threw, its stack empty, or a
frame of the run trapped, on the stack still. -/
def State.Ends (s : State) : Outcome → Prop
  | .ret v => s.stack = [] ∧ s.status = .ret v
  | .trap => s.stack ≠ [] ∧ s.status = .trap
  | .unwind e => s.stack = [] ∧ s.status = .unwind e

theorem State.Ends.final {s : State} {r : Outcome} (h : s.Ends r) : s.Final ∧ s.status ≠ .ub := by
  cases r with
  | ret v => exact ⟨Or.inr (Or.inr ⟨h.1, by rw [h.2]; simp⟩), by rw [h.2]; simp⟩
  | trap => exact ⟨Or.inl h.2, by rw [h.2]; simp⟩
  | unwind e => exact ⟨Or.inr (Or.inr ⟨h.1, by rw [h.2]; simp⟩), by rw [h.2]; simp⟩

/-- `f`'s triple: from a memory and arguments that satisfy `pre`, every run of `f`, whatever the
oracle and however many mallocs came before, ends, and `post` relates the memory and arguments it
started from to the outcome and the memory it ended with. A `post` false on `.trap` says that `f`
does not trap; false on `.unwind`, that it does not throw. -/
def Triple (P : Program) (f : Func) (pre : Mem → List Value → Prop)
    (post : Mem → List Value → Outcome → Mem → Prop) : Prop :=
  ∀ o m vs k, pre m vs → ∃ n r, (P.run o n (f.call m vs k)).Ends r ∧ post m vs r (P.run o n (f.call m vs k)).mem

/-- A triple whose postcondition may name the oracle the run asks: as `Triple`, for each oracle, so that
a postcondition can say what an exception needs of `malloc`'s answers. -/
def TripleO (P : Program) (f : Func) (pre : Mem → List Value → Prop)
    (post : Oracle → Mem → List Value → Outcome → Mem → Prop) : Prop :=
  ∀ o m vs k, pre m vs → ∃ n r, (P.run o n (f.call m vs k)).Ends r ∧ post o m vs r (P.run o n (f.call m vs k)).mem

/-- `malloc` gives every block it is asked for of at most `PTRDIFF_MAX` bytes (`Extern.run`): an oracle
that answers every request. -/
def Grants (o : Oracle) : Prop := ∀ k n, o k n = true

/-- A run under an oracle that `Grants` does not end in an exception. -/
def Granted (o : Oracle) (r : Outcome) : Prop := Grants o → ∀ e, r ≠ .unwind e

theorem Triple.oracle {P : Program} {f : Func} {pre : Mem → List Value → Prop}
    {post : Mem → List Value → Outcome → Mem → Prop} (h : Triple P f pre post) : TripleO P f pre fun _ => post := h

theorem TripleO.triple {P : Program} {f : Func} {pre : Mem → List Value → Prop}
    {post : Oracle → Mem → List Value → Outcome → Mem → Prop} {post' : Mem → List Value → Outcome → Mem → Prop}
    (h : TripleO P f pre post) (w : ∀ o m vs r m', post o m vs r m' → post' m vs r m') : Triple P f pre post' :=
  fun o m vs k hp => let ⟨n, r, e, q⟩ := h o m vs k hp; ⟨n, r, e, w o _ _ _ _ q⟩

/-- A function whose triple holds never reaches undefined behavior, at any fuel. -/
theorem Triple.no_ub {P : Program} {f : Func} {pre : Mem → List Value → Prop}
    {post : Mem → List Value → Outcome → Mem → Prop} (spec : Triple P f pre post) (o : Oracle) {m : Mem}
    {vs : List Value} (k : Nat) (h : pre m vs) : ∀ n, (P.run o n (f.call m vs k)).status ≠ .ub := by
  obtain ⟨n, r, he, -⟩ := spec o m vs k h
  exact terminal_not_ub P o he.final.1 he.final.2

/-- A run that ends runs the same above any caller until it ends: a return or an exception reaches
the caller's frame, a trap stays among the run's own. -/
theorem run_ends_lift (P : Program) (o : Oracle) (below : List Frame) {c : State} {n : Nat} {r : Outcome}
    (h : (P.run o n c).Ends r) : ∃ j, P.run o j (c.lift below) = (P.run o n c).lift below := by
  -- A stack empty before `n` stays empty, and the status stays or becomes undefined.
  have keep : ∀ i ≤ n, (P.run o i c).stack = [] →
      P.run o n c = P.run o i c ∨ P.run o n c = { P.run o i c with status := .ub } := by
    intro i hi he
    obtain ⟨d, rfl⟩ := Nat.exists_eq_add_of_le hi
    rw [run_add]
    exact run_nil P o d _ he
  cases r with
  | trap =>
    refine ⟨n, run_lift P o below n c fun i hi he => h.1 ?_⟩
    rcases keep i (Nat.le_of_lt hi) he with e | e <;> rw [e] <;> exact he
  | ret v =>
    obtain ⟨j, hj, hjs, hfirst⟩ := first_empty P o n c h.1
    refine ⟨j, ?_⟩
    rw [run_lift P o below j c hfirst]
    rcases keep j hj hjs with e | e
    · rw [e]
    · have := h.2; rw [e] at this; cases this
  | unwind ex =>
    obtain ⟨j, hj, hjs, hfirst⟩ := first_empty P o n c h.1
    refine ⟨j, ?_⟩
    rw [run_lift P o below j c hfirst]
    rcases keep j hj hjs with e | e
    · rw [e]
    · have := h.2; rw [e] at this; cases this

/-- The state of a frame `fr`, above `more`, after a call it made ended with `r` in memory `m`: the
value returned to it, which the next step stores in the call's destination; the trap, which stops
the run; or the exception, caught by the unwind label of `fr`'s block or unwinding out of `fr`. -/
def State.After (s : State) (fr : Frame) (more : List Frame) : Outcome → Mem → Prop
  | .ret v, m => s.mem = m ∧ s.stack = fr :: more ∧ s.status = .ret v
  | .trap, m => s.mem = m ∧ s.stack ≠ [] ∧ s.status = .trap
  | .unwind e, m => s = State.unwindInto m s.made fr more e

/-- The derived call rule, for a postcondition that may name the oracle. A frame at a call of `g`, whose
arguments evaluate to `vs` in `m1`, with `g` a function of the program whose triple holds on `m1` and
`vs`, reaches the state after the call ended with some outcome `r` in some memory `m'`, with
`post o m1 vs r m'`. -/
theorem call_rule_oracle {P : Program} {o : Oracle} {s : State} {fr : Frame} {more : List Frame}
    {dest : Option Place} {g : String} {args : List Operand} {f : Func} {m1 : Mem} {vs : List Value}
    {pre : Mem → List Value → Prop} {post : Oracle → Mem → List Value → Outcome → Mem → Prop}
    (spec : TripleO P f pre post)
    (running : s.status = .running) (stack : s.stack = fr :: more)
    (at_call : fr.stmt? = some (.call dest g args))
    (eval : s.mem.operands fr args = .ok (m1, vs))
    (found : P.find g = some f) (hpre : pre m1 vs) :
    ∃ n r m', post o m1 vs r m' ∧ (P.run o n s).After fr more r m' := by
  obtain ⟨n, r, hend, hpost⟩ := spec o m1 vs s.made hpre
  obtain ⟨mem, made, stk, status⟩ := s
  simp only at running stack eval hend hpost ⊢
  subst running stack
  have hblk : ∃ blk, fr.func.blocks[fr.block]? = some blk ∧ blk.stmts[fr.index]? = some (.call dest g args) := by
    unfold Frame.stmt? at at_call
    cases hb : fr.func.blocks[fr.block]? with
    | none => simp [hb] at at_call
    | some blk => exact ⟨blk, rfl, by simpa [hb] using at_call⟩
  obtain ⟨blk, hb, hst⟩ := hblk
  cases he : f.enter m1 vs with
  | ok res =>
    obtain ⟨m2, callee⟩ := res
    have hcall : f.call m1 vs made = { mem := m2, made, stack := [callee], status := .running } := by
      simp [Func.call, he]
    rw [hcall] at hend hpost
    have hstep : P.step o { mem, made, stack := fr :: more, status := .running } =
        State.lift (fr :: more) { mem := m2, made, stack := [callee], status := .running } := by
      simp [Program.step, Program.instr, hb, hst, eval, found, he, State.lift]
    obtain ⟨j, hj⟩ := run_ends_lift P o (fr :: more) hend
    have hrun : P.run o (j + 1) { mem, made, stack := fr :: more, status := .running } =
        (P.run o n { mem := m2, made, stack := [callee], status := .running }).lift (fr :: more) := by
      simp only [Program.run]
      rw [hstep, hj]
    generalize P.run o n { mem := m2, made, stack := [callee], status := .running } = e at hend hpost hrun
    cases r with
    | ret v =>
      refine ⟨j + 1, .ret v, e.mem, hpost, ?_⟩
      rw [hrun]
      exact ⟨rfl, by simp [State.lift, hend.1], hend.2⟩
    | trap =>
      refine ⟨j + 1, .trap, e.mem, hpost, ?_⟩
      rw [hrun]
      exact ⟨rfl, by simp [State.lift], hend.2⟩
    | unwind ex =>
      refine ⟨j + 1 + 1, .unwind ex, e.mem, hpost, ?_⟩
      rw [run_add, hrun]
      obtain ⟨emem, emade, estack, estatus⟩ := e
      simp only at hend ⊢
      obtain ⟨rfl, rfl⟩ := hend
      have : P.run o 1 (State.lift (fr :: more) { mem := emem, made := emade, stack := [], status := .unwind ex }) =
          State.unwindInto emem emade fr more ex := rfl
      rw [this]
      show _ = State.unwindInto emem (State.unwindInto emem emade fr more ex).made fr more ex
      rw [State.unwindInto_made]
  | trap =>
    have hcall : f.call m1 vs made = { mem := m1, made, stack := [], status := .trap } := by
      simp [Func.call, he]
    rw [hcall, run_final P o (Or.inl rfl)] at hend
    cases r <;> simp [State.Ends] at hend
  | ub =>
    have hcall : f.call m1 vs made = { mem := m1, made, stack := [], status := .ub } := by
      simp [Func.call, he]
    rw [hcall, run_final P o (Or.inr (Or.inl rfl))] at hend
    cases r <;> simp [State.Ends] at hend

/-- The derived call rule: `call_rule_oracle` of a triple, whose postcondition `post m1 vs r m'` does
not name the oracle. -/
theorem call_rule {P : Program} {o : Oracle} {s : State} {fr : Frame} {more : List Frame}
    {dest : Option Place} {g : String} {args : List Operand} {f : Func} {m1 : Mem} {vs : List Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (spec : Triple P f pre post)
    (running : s.status = .running) (stack : s.stack = fr :: more)
    (at_call : fr.stmt? = some (.call dest g args))
    (eval : s.mem.operands fr args = .ok (m1, vs))
    (found : P.find g = some f) (hpre : pre m1 vs) :
    ∃ n r m', post m1 vs r m' ∧ (P.run o n s).After fr more r m' :=
  call_rule_oracle spec.oracle running stack at_call eval found hpre

/-- What a call that only reads through `p` leaves of the memory `m` it started from, in `m'`: every
block `m` had reads as before, every pointer that could read still can, every block but `p`'s is
unchanged, and `m'` is fresh. -/
structure ReadOnly (m m' : Mem) (p : Value) : Prop where
  read : ∀ b off t ty, b < m.next → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty
  can : ∀ q, m.CanRead q → m'.CanRead q
  other : ∀ b off t, p = .ptr b off t → ∀ b', b' < m.next → b' ≠ b → m'.blocks b' = m.blocks b'
  fresh : m'.Fresh

end TbcHeap
