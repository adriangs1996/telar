import TbcConc.Typed.Enabled

/-!
# Examples, decided by the kernel

Each program below is checked by `decide`. For the ones the type checker rejects, an execution is
given as a schedule, a list of the threads to step in turn, and `raceB` checks, by evaluation, that
the state it reaches has two threads whose next steps race; `raceB_sound` turns that into `Race`.
The well-typed one is race free by `raceFree`, and executions show it is not vacuous: mid-run the
child has written 7 under the lock with a plain write, while the main thread's `lock` waits; both
threads write the integer under the lock.
-/

namespace TbcConc.Typed

def labelOf (p : Program) (s : State) (t : Nat) : Option Access :=
  match step p s t with
  | some (_, a) => a
  | none => none

def conflictB : Option Access → Option Access → Bool
  | some a, some b => a.loc == b.loc && (a.write || b.write)
  | _, _ => false

/-- Two of the started threads whose next steps race. -/
def raceB (p : Program) (s : State) : Bool :=
  (List.range s.count).any fun i =>
    (List.range s.count).any fun j => i != j && conflictB (labelOf p s i) (labelOf p s j)

theorem raceB_sound {p : Program} {s : State} (h : raceB p s = true) : Race p s := by
  simp only [raceB, List.any_eq_true, List.mem_range, Bool.and_eq_true, bne_iff_ne, ne_eq] at h
  obtain ⟨i, _, j, _, hij, hc⟩ := h
  simp only [conflictB, labelOf] at hc
  cases e1 : step p s i with
  | none => simp [e1] at hc
  | some r1 =>
    cases e2 : step p s j with
    | none => rw [e1, e2] at hc; cases r1.2 <;> simp at hc
    | some r2 =>
      obtain ⟨s₁, a₁⟩ := r1
      obtain ⟨s₂, a₂⟩ := r2
      rw [e1, e2] at hc
      cases a₁ with
      | none => simp at hc
      | some a =>
        cases a₂ with
        | none => simp at hc
        | some b =>
          simp only [Bool.and_eq_true, beq_iff_eq, Bool.or_eq_true] at hc
          exact ⟨i, j, a, b, s₁, s₂, hij, e1, e2, hc.1, hc.2⟩

/-- Steps the threads of a schedule in turn, skipping one that cannot step. -/
def run (p : Program) (s : State) : List Nat → State
  | [] => s
  | t :: ts =>
    match step p s t with
    | some (s', _) => run p s' ts
    | none => run p s ts

theorem reach_run {p : Program} {s : State} (h : Reach p s) : ∀ ts, Reach p (run p s ts)
  | [] => h
  | t :: ts => by
    simp only [run]
    split
    · exact reach_run (Reach.step h ‹_›) ts
    · exact reach_run h ts

/-! ## `Rc` is not `Send`

The main thread clones an `rc int` and moves the clone to a child; each then clones its own, which
writes the count both share with a plain access. -/

def rcSent : Program :=
  { main := [.new 0 (.rc .int), .clone 1 0 0, .spawn 2 0 [1], .clone 3 0 0]
    fns := [⟨[.val (.rc .int)], [.clone 1 0 0]⟩] }

theorem rcSent_illTyped : rcSent.wellTyped = false := by decide

/-- What is rejected is the spawn: the child's body, and the main thread up to the spawn, check. -/
example : (checkBlock rcSent (fun _ => none) (rcSent.main.take 2)).isSome = true ∧
    (rcSent.fns.all fun fn => (checkBlock rcSent fn.ctx fn.body).isSome) = true := by decide

theorem rcSent_races : ∃ s, Reach rcSent s ∧ Race rcSent s :=
  ⟨run rcSent (State.initial rcSent) [0, 0, 0], reach_run Reach.init _, raceB_sound (by decide)⟩

/-! ## `Arc<Mutex<int>>` is `Send`

The main thread and a child share an `arc (mutex int)`, and each writes the integer under the
lock. -/

def arcMutex : Program :=
  { main := [.new 0 (.arc (.mutex .int)), .clone 1 0 0, .spawn 2 0 [1], .lock 3 0 1, .write 3 0 5, .unlock 3,
      .join 2]
    fns := [⟨[.val (.arc (.mutex .int))], [.lock 1 0 1, .write 1 0 7, .unlock 1]⟩] }

theorem arcMutex_wellTyped : arcMutex.wellTyped = true := by decide

theorem arcMutex_raceFree {s : State} (hs : Reach arcMutex s) : ¬ Race arcMutex s :=
  raceFree arcMutex arcMutex_wellTyped hs

/-- Mid-run, the race freedom excludes a real conflict: once the child holds the lock, its next step
is a plain write to the integer, at location 2, while the main thread's `lock` cannot step; after
that write the heap holds the child's 7 and the main thread still waits. -/
theorem arcMutex_nonVacuous :
    let s := run arcMutex (State.initial arcMutex) [0, 0, 0, 1]
    let s' := run arcMutex (State.initial arcMutex) [0, 0, 0, 1, 1]
    labelOf arcMutex s 1 = some ⟨2, true⟩ ∧ (step arcMutex s 0).isSome = false ∧
      s'.heap 2 = .plain 7 ∧ (step arcMutex s' 0).isSome = false := by
  decide

/-- The child writes 7 under the lock, then the main thread writes 5 and joins: the integer, at
location 2, ends at 5 and the main thread has finished. -/
example : (run arcMutex (State.initial arcMutex) [0, 0, 0, 1, 1, 1, 0, 0, 0, 0]).heap 2 = .plain 5 ∧
    ((run arcMutex (State.initial arcMutex) [0, 0, 0, 1, 1, 1, 0, 0, 0, 0]).threads 0).code.isEmpty = true := by
  decide

/-! ## `Cell` is not `Sync`

An `arc (cell int)` shared with a child: each writes the integer through its `arc`, as `Cell::set`
writes through `&Cell`. `arc T` is `Send` only when `T` is `Sync`. -/

def arcCell : Program :=
  { main := [.new 0 (.arc (.cell .int)), .clone 1 0 0, .spawn 2 0 [1], .write 0 2 5]
    fns := [⟨[.val (.arc (.cell .int))], [.write 0 2 7]⟩] }

theorem arcCell_illTyped : arcCell.wellTyped = false := by decide

example : (checkBlock arcCell (fun _ => none) (arcCell.main.take 2)).isSome = true ∧
    (arcCell.fns.all fun fn => (checkBlock arcCell fn.ctx fn.body).isSome) = true := by decide

theorem arcCell_races : ∃ s, Reach arcCell s ∧ Race arcCell s :=
  ⟨run arcCell (State.initial arcCell) [0, 0, 0], reach_run Reach.init _, raceB_sound (by decide)⟩

/-! ## `&T` is `Send` only when `T` is `Sync`

A `&` to the `cell` inside an `arc`, sent to a child, races the same way; a `&` to an `int`, which is
`Sync`, is accepted. -/

def refCell : Program :=
  { main := [.new 0 (.arc (.cell .int)), .deref 1 0 1, .spawn 2 0 [1], .write 0 2 5]
    fns := [⟨[.val (.ref (.cell .int))], [.write 0 2 7]⟩] }

theorem refCell_illTyped : refCell.wellTyped = false := by decide

example : (checkBlock refCell (fun _ => none) (refCell.main.take 2)).isSome = true ∧
    (refCell.fns.all fun fn => (checkBlock refCell fn.ctx fn.body).isSome) = true := by decide

theorem refCell_races : ∃ s, Reach refCell s ∧ Race refCell s :=
  ⟨run refCell (State.initial refCell) [0, 0, 0], reach_run Reach.init _, raceB_sound (by decide)⟩

def refInt : Program :=
  { main := [.new 0 (.arc .int), .deref 1 0 1, .spawn 2 0 [1], .read 0 1]
    fns := [⟨[.val (.ref .int)], [.read 0 1]⟩] }

theorem refInt_wellTyped : refInt.wellTyped = true := by decide

/-- In this grammar `Sync` implies `Send`, so the `Send` conjunct of `arc T`'s rule never rejects:
no `T` is `Sync` without being `Send`. -/
theorem Ty.sync_send : ∀ t : Ty, t.sync = true → t.send = true
  | .int, _ => rfl
  | .atomic, _ => rfl
  | .cell _, h => by simp [Ty.sync, Ty.traits] at h
  | .mutex _, h => by simpa [Ty.sync, Ty.send, Ty.traits] using h
  | .arc _, h => by simpa [Ty.sync, Ty.send, Ty.traits] using h
  | .rc _, h => by simp [Ty.sync, Ty.traits] at h
  | .ref _, h => by simpa [Ty.sync, Ty.send, Ty.traits] using h

/-! ## `Mutex<T>` is `Sync` only when `T` is `Send`

An `arc (mutex (rc int))` shared with a child: each locks the mutex and clones the `rc` out of it,
then clones its own clone after unlocking. The two clones share the `rc`'s count, at location 2, and
each writes it with a plain access. `mutex (rc int)` is not `Sync`, as `rc int` is not `Send`, so the
`arc` is not `Send`. -/

def mutexRc : Program :=
  { main := [.new 0 (.arc (.mutex (.rc .int))), .clone 1 0 0, .spawn 2 0 [1],
      .lock 3 0 1, .clone 4 3 0, .unlock 3, .clone 5 4 0]
    fns := [⟨[.val (.arc (.mutex (.rc .int)))], [.lock 1 0 1, .clone 2 1 0, .unlock 1, .clone 3 2 0]⟩] }

theorem mutexRc_illTyped : mutexRc.wellTyped = false := by decide

example : (checkBlock mutexRc (fun _ => none) (mutexRc.main.take 2)).isSome = true ∧
    (mutexRc.fns.all fun fn => (checkBlock mutexRc fn.ctx fn.body).isSome) = true := by decide

/-- After each thread has taken its `rc` out under the lock, both next steps write the count. -/
example : let s := run mutexRc (State.initial mutexRc) [0, 0, 0, 0, 0, 0, 1, 1, 1]
    labelOf mutexRc s 0 = some ⟨2, true⟩ ∧ labelOf mutexRc s 1 = some ⟨2, true⟩ := by decide

theorem mutexRc_races : ∃ s, Reach mutexRc s ∧ Race mutexRc s :=
  ⟨run mutexRc (State.initial mutexRc) [0, 0, 0, 0, 0, 0, 1, 1, 1], reach_run Reach.init _,
    raceB_sound (by decide)⟩

end TbcConc.Typed
