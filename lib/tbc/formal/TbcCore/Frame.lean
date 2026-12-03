import TbcCore.Soundness

/-!
# The frame of a call-free function

LLVM's `memory(argmem: readwrite)` on a function says that a call of it reads and writes no memory
but what its pointer arguments reach. tbc-core's memory is the function's: one allocation per local,
the referents of its reference parameters and the fields of `this` it names among them, as the
hidden locals the lowering passes them in (`lib/tbc/docs/rust-parity.md`); that a C++ access to such
a referent is one through the pointer argument the lowering maps to it is the lowering's, and
trusted. Every other allocation is the rest of the program, which the caller sees and the callee must
not touch: the caller's other locals, globals, the heap.

`Func.frame` places a run in such a larger memory, `State.embed`: the function's allocations are
its own, every other allocation holds whatever `outer` says. For a function the checker accepts and
whose body makes no call, the run in the larger memory is the run alone, embedded: every step leaves
every other allocation as it was, cell, permissions and liveness, and what the run does and returns
does not depend on them. Nor does it depend on `Calls`, the model's assumption about callees, which a
C++ callee need not satisfy: it may reach globals, which a `Calls` cannot. That is why the theorem,
and the attribute, are for call-free functions only.

What the attribute licenses in a caller follows (`Func.frame_load`, `Func.frame_store`): an
allocation that is not one of the function's own reads the same before and after the call, so a load
of it moves across the call, and a store to it commutes with the call, which returns the same.

The run's allocations past the function's locals are dead in tbc-core (`Func.entry`). An access to a
dead allocation is undefined, so a run that the checker proves free of undefined behavior never
accesses one, and never makes one live: `StorageLive` and `StorageDead` name locals in range, which
the checker requires of every statement it accepts.

LLVM's `nofree` says that a call of the function ends the lifetime of no memory object it did not
make. What it licenses in a caller follows (`Func.frame_nofree`): an allocation alive before the call
is alive after it, so a pointer dereferenceable before the call is dereferenceable after. It holds of
the rest of the program by the frame theorem, and of the referents the arguments designate, the
function's parameter locals, when no `StorageDead` of the body names one (`Func.keepsParams`), which
`tbc-verify frame` requires: the lowering never writes one, as a parameter is never a scope's.
-/

namespace TbcCore

/-! ## Call-free functions -/

def Rvalue.isCall : Rvalue → Bool
  | .call .. => true
  | _ => false

def Stmt.isCall : Stmt → Bool
  | .assign _ rv => rv.isCall
  | _ => false

/-- No statement of any block calls another function. -/
def Func.callFree (f : Func) : Bool :=
  f.blocks.all fun blk => blk.stmts.all fun st => !st.isCall

theorem Func.callFree_stmt {f : Func} (h : f.callFree = true) {b : Label} {blk : Block} {i : Nat} {st : Stmt}
    (hb : f.blocks[b]? = some blk) (hi : blk.stmts[i]? = some st) : st.isCall = false := by
  have hblk := List.all_eq_true.mp h blk (List.mem_of_getElem? hb)
  simpa using List.all_eq_true.mp hblk st (List.mem_of_getElem? hi)

/-! ## The larger memory -/

/-- `m` placed in a memory where the allocations of the function's `len` locals are `m`'s and every
other is `outer`'s, with `calls` for the callees. -/
def Mem.embed (len : Nat) (outer : Nat → Alloc) (calls : Calls) (m : Mem) : Mem :=
  { allocs := fun x => if x < len then m.allocs x else outer x
    next := m.next
    calls
    made := m.made }

def State.embed (len : Nat) (outer : Nat → Alloc) (calls : Calls) (s : State) : State :=
  { mem := s.mem.embed len outer calls, status := s.status }

/-- Every allocation past the function's locals is dead. -/
def Mem.Dead (len : Nat) (m : Mem) : Prop := ∀ x, len ≤ x → (m.allocs x).alive = false

theorem Alloc.access_alive {a a' : Alloc} {t : Tag} {k : AccessKind} (e : a.access t k = some a') :
    a.alive = true ∧ a'.alive = true := by
  unfold Alloc.access at e
  split at e
  · split at e
    · split at e
      · cases e; simp_all
      · cases e
    · cases e
  · cases e

section

variable {len : Nat} {outer : Nat → Alloc} {calls : Calls}

/-- A live allocation is one of the function's. -/
theorem Mem.Dead.lt {m : Mem} (hd : m.Dead len) {x : Nat} (h : (m.allocs x).alive = true) : x < len :=
  Nat.lt_of_not_le fun hx => by rw [hd x hx] at h; cases h

theorem Mem.embed_allocs {m : Mem} {x : Nat} (h : x < len) : (m.embed len outer calls).allocs x = m.allocs x := by
  simp [Mem.embed, h]

theorem Mem.embed_set {m : Mem} {x : Nat} (a : Alloc) (h : x < len) :
    (m.embed len outer calls).set x a = (m.set x a).embed len outer calls := by
  simp only [Mem.set, Mem.embed, Mem.mk.injEq, and_true]
  funext y
  by_cases e : y = x
  · subst e; simp [h]
  · simp [update, e]

theorem Mem.Dead.set {m : Mem} (hd : m.Dead len) {x : Nat} (a : Alloc) (h : x < len) : (m.set x a).Dead len := by
  intro y hy
  have : y ≠ x := fun e => by omega
  simp [Mem.set, update, this, hd y hy]

/-! ## Each operation, in the larger memory -/

/-- `r'` is `r` with its memory embedded, and the memory `r` leaves keeps the allocations past the
function's dead; unless `r` is undefined behavior, about which it says nothing. -/
def Res.Frames {β : Type} (F : β → β) (P : β → Prop) : Res β → Res β → Prop
  | .ok b, r' => r' = .ok (F b) ∧ P b
  | .trap, r' => r' = .trap
  | .ub, _ => True

theorem Res.Frames.bind {β γ : Type} {F : β → β} {G : γ → γ} {P : β → Prop} {Q : γ → Prop}
    {x x' : Res β} {g : β → Res γ} (hx : x.Frames F P x') (hg : ∀ b, P b → (g b).Frames G Q (g (F b))) :
    (x >>= g).Frames G Q (x' >>= g) := by
  cases x with
  | ok b => obtain ⟨rfl, hb⟩ := hx; exact hg b hb
  | trap => cases hx; trivial
  | ub => trivial

/-- An embedding of a result that carries a memory. -/
abbrev embedFst {α : Type} (len : Nat) (outer : Nat → Alloc) (calls : Calls) (p : Mem × α) : Mem × α :=
  (p.1.embed len outer calls, p.2)

/-- What a result that carries a memory keeps: the allocations past the function's dead. -/
abbrev DeadFst {α : Type} (len : Nat) (p : Mem × α) : Prop := p.1.Dead len

theorem readVar_frame {m : Mem} (hd : m.Dead len) (y : Local) :
    (m.readVar y).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).readVar y) := by
  unfold Mem.readVar
  cases e : (m.allocs y).access 0 .read with
  | none => simp [Res.ofOption, Res.Frames]
  | some a =>
    have hy := hd.lt (Alloc.access_alive e).1
    rw [Mem.embed_allocs hy, e]
    simp only [Res.ofOption, Res.ok_bind]
    cases a.cell with
    | none => trivial
    | some v => exact ⟨by simp [Mem.embed_set a hy], hd.set a hy⟩

theorem target_frame {m : Mem} (hd : m.Dead len) (r : Local) :
    (m.target r).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).target r) := by
  unfold Mem.target
  apply Res.Frames.bind (readVar_frame hd r)
  rintro ⟨m1, v⟩ _
  cases v with
  | ptr b t => exact ⟨rfl, by assumption⟩
  | int _ => trivial

theorem readPlace_frame {m : Mem} (hd : m.Dead len) (p : Place) :
    (m.readPlace p).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).readPlace p) := by
  cases p with
  | var x => exact readVar_frame hd x
  | deref r =>
    unfold Mem.readPlace
    apply Res.Frames.bind (target_frame hd r)
    rintro ⟨m1, b, t⟩ hd1
    dsimp only
    cases e : (m1.allocs b).access t .read with
    | none => simp [Res.ofOption, Res.Frames]
    | some a =>
      have hb := hd1.lt (Alloc.access_alive e).1
      rw [Mem.embed_allocs hb, e]
      simp only [Res.ofOption, Res.ok_bind]
      cases a.cell with
      | none => trivial
      | some v => exact ⟨by simp [Mem.embed_set a hb], hd1.set a hb⟩

theorem writePlace_frame {m : Mem} (hd : m.Dead len) (p : Place) (v : Value) :
    (m.writePlace p v).Frames (Mem.embed len outer calls) (Mem.Dead len) ((m.embed len outer calls).writePlace p v) := by
  cases p with
  | var x =>
    simp only [Mem.writePlace]
    cases e : (m.allocs x).access 0 .write with
    | none => simp [Res.ofOption, Res.Frames]
    | some a =>
      have hx := hd.lt (Alloc.access_alive e).1
      rw [Mem.embed_allocs hx, e]
      exact ⟨by simp [Res.ofOption, Mem.embed_set _ hx], hd.set _ hx⟩
  | deref r =>
    simp only [Mem.writePlace]
    apply Res.Frames.bind (target_frame hd r)
    rintro ⟨m1, b, t⟩ hd1
    dsimp only
    cases e : (m1.allocs b).access t .write with
    | none => simp [Res.ofOption, Res.Frames]
    | some a =>
      have hb := hd1.lt (Alloc.access_alive e).1
      rw [Mem.embed_allocs hb, e]
      exact ⟨by simp [Res.ofOption, Mem.embed_set _ hb], hd1.set _ hb⟩

theorem operand_frame {m : Mem} (hd : m.Dead len) (o : Operand) :
    (m.operand o).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).operand o) := by
  cases o with
  | const n => exact ⟨rfl, hd⟩
  | copy p => exact readPlace_frame hd p

theorem int_frame {m : Mem} (hd : m.Dead len) (o : Operand) :
    (m.int o).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).int o) := by
  unfold Mem.int
  apply Res.Frames.bind (operand_frame hd o)
  rintro ⟨m1, v⟩ hd1
  cases v with
  | int n => exact ⟨rfl, hd1⟩
  | ptr _ _ => trivial

theorem borrow_frame {m : Mem} (hd : m.Dead len) (k : Kind) (x : Local) :
    (m.borrow k x).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).borrow k x) := by
  unfold Mem.borrow
  cases e : (m.allocs x).access 0 .read with
  | none => simp [Res.ofOption, Res.Frames]
  | some a =>
    have hx := hd.lt (Alloc.access_alive e).1
    rw [Mem.embed_allocs hx, e]
    refine ⟨?_, ?_⟩
    · simp only [Res.ofOption, Res.ok_bind, Res.pure_eq, embedFst, Mem.embed, Res.ok.injEq, Prod.mk.injEq,
        Mem.mk.injEq, and_true]
      funext y
      by_cases ey : y = x
      · subst ey; simp [hx]
      · simp [update, ey]
    · exact hd.set _ hx

theorem rvalue_frame {m : Mem} (hd : m.Dead len) {rv : Rvalue} (hc : rv.isCall = false) :
    (m.rvalue rv).Frames (embedFst len outer calls) (DeadFst len) ((m.embed len outer calls).rvalue rv) := by
  cases rv with
  | use o => exact operand_frame hd o
  | binop op ty a b =>
    unfold Mem.rvalue
    apply Res.Frames.bind (int_frame hd a)
    rintro ⟨m1, x⟩ hd1
    apply Res.Frames.bind (int_frame hd1 b)
    rintro ⟨m2, y⟩ hd2
    dsimp only
    cases op.eval ty x y with
    | ok n => exact ⟨rfl, hd2⟩
    | trap => trivial
    | ub => trivial
  | borrow k x => exact borrow_frame hd k x
  | cast ty o =>
    unfold Mem.rvalue
    apply Res.Frames.bind (int_frame hd o)
    rintro ⟨m1, n⟩ hd1
    exact ⟨rfl, hd1⟩
  | call g ty args => simp [Rvalue.isCall] at hc

/-- The statements whose locals the checker requires in range: `StorageLive` and `StorageDead`. -/
def Stmt.InRange (len : Nat) : Stmt → Prop
  | .live x => x < len
  | .dead x => x < len
  | .assign _ _ => True

theorem exec_frame {m : Mem} (hd : m.Dead len) {st : Stmt} (hc : st.isCall = false) (hr : st.InRange len) :
    (m.exec st).Frames (Mem.embed len outer calls) (Mem.Dead len) ((m.embed len outer calls).exec st) := by
  cases st with
  | assign p rv =>
    unfold Mem.exec
    apply Res.Frames.bind (rvalue_frame hd hc)
    rintro ⟨m1, v⟩ hd1
    exact writePlace_frame hd1 p v
  | live x => exact ⟨by simp [Mem.exec, Mem.embed_set _ hr], hd.set _ hr⟩
  | dead x => exact ⟨by simp [Mem.exec, Mem.embed_allocs hr, Mem.embed_set _ hr], hd.set _ hr⟩

end

/-! ## Runs -/

theorem Func.stmt_inRange {f : Func} {a a' : AState} {st : Stmt} (h : f.stmt a st = some a') :
    st.InRange f.locals.length := by
  cases st with
  | assign p rv => trivial
  | live x =>
    simp only [Func.stmt] at h
    split at h
    · show x < f.locals.length
      simpa [Func.inRange] using (by assumption : f.inRange x = true)
    · cases h
  | dead x =>
    simp only [Func.stmt] at h
    split at h
    · show x < f.locals.length
      simpa [Func.inRange] using (by assumption : f.inRange x = true)
    · cases h

/-- A step of a state the checker vouches for, in the larger memory, is the step alone, embedded. -/
theorem Func.step_frame {f : Func} (hf : f.callFree = true) {cert : List (Option AState)}
    (hver : f.verify cert = true) {s : State} (hs : Safe f cert s) (hd : s.mem.Dead f.locals.length)
    (outer : Nat → Alloc) (calls : Calls) :
    f.step (s.embed f.locals.length outer calls) = (f.step s).embed f.locals.length outer calls ∧
      (f.step s).mem.Dead f.locals.length := by
  have hnub := (f.step_safe hver hs).not_ub
  obtain ⟨mem, status⟩ := s
  cases status with
  | running b i =>
    obtain ⟨blk, a, out, succs, hblk, _, hstmts, _, _⟩ := hs
    simp only [State.embed, Func.step, hblk] at hnub ⊢
    cases hst : blk.stmts[i]? with
    | some st =>
      have hlt : i < blk.stmts.length := (List.getElem?_eq_some_iff.mp hst).1
      have hsteq : blk.stmts[i] = st := (List.getElem?_eq_some_iff.mp hst).2
      rw [List.drop_eq_getElem_cons hlt, hsteq] at hstmts
      simp only [Func.stmts] at hstmts
      have hr : st.InRange f.locals.length := by
        cases h1 : f.stmt a st with
        | none => simp [h1] at hstmts
        | some a' => exact Func.stmt_inRange h1
      have fr := exec_frame (outer := outer) (calls := calls) hd (Func.callFree_stmt hf hblk hst) hr
      simp only [hst] at hnub ⊢
      cases hex : mem.exec st with
      | ok m' =>
        rw [hex] at fr
        obtain ⟨e, hd'⟩ := fr
        simp [e, hd']
      | trap =>
        rw [hex] at fr
        simp only [Res.Frames] at fr
        simp [fr, hd]
      | ub => simp [hex] at hnub
    | none =>
      simp only [hst] at hnub ⊢
      cases ht : blk.term with
      | goto l => simp [hd]
      | branch c yes no =>
        have fr := int_frame (outer := outer) (calls := calls) hd c
        cases hc : mem.int c with
        | ok r =>
          obtain ⟨m', n⟩ := r
          rw [hc] at fr
          obtain ⟨e, hd'⟩ := fr
          simp [e, hd', hc]
        | trap =>
          rw [hc] at fr
          simp only [Res.Frames] at fr
          simp [fr, hd, hc]
        | ub => simp [ht, hc] at hnub
      | ret o =>
        have fr := int_frame (outer := outer) (calls := calls) hd o
        cases hc : mem.int o with
        | ok r =>
          obtain ⟨m', n⟩ := r
          rw [hc] at fr
          obtain ⟨e, hd'⟩ := fr
          simp [e, hd', hc]
        | trap =>
          rw [hc] at fr
          simp only [Res.Frames] at fr
          simp [fr, hd, hc]
        | ub => simp [ht, hc] at hnub
      | unreachable => simp [hd]
  | done v => exact ⟨rfl, hd⟩
  | trap => exact ⟨rfl, hd⟩
  | ub => exact ⟨rfl, hd⟩

theorem Func.run_frame {f : Func} (hf : f.callFree = true) {cert : List (Option AState)}
    (hver : f.verify cert = true) (outer : Nat → Alloc) (calls : Calls) :
    ∀ (n : Nat) (s : State), Safe f cert s → s.mem.Dead f.locals.length →
      f.run n (s.embed f.locals.length outer calls) = (f.run n s).embed f.locals.length outer calls
  | 0, _, _, _ => rfl
  | n + 1, s, hs, hd => by
    obtain ⟨e, hd'⟩ := f.step_frame hf hver hs hd outer calls
    simp only [Func.run, e]
    exact Func.run_frame hf hver outer calls n _ (f.step_safe hver hs) hd'

theorem Func.entry_dead (f : Func) (args : List Int) (calls : Calls) : (f.entry args calls).Dead f.locals.length := by
  intro x hx
  have : ¬x < f.locals.length := by omega
  simp [Func.entry, this]

/-- **The frame theorem.** A function the checker accepts and whose body makes no call, run on its
arguments inside any larger memory (`outer`, every allocation that is not one of its own) and with
any callees (`calls'`), runs as it does alone, embedded: every step leaves the other allocations as
they were, and the run's course, its traps and its result depend neither on them nor on its
callees. -/
theorem Func.frame {f : Func} (h : f.check = true) (hf : f.callFree = true) (args : List Int)
    (hargs : args.length = f.params) (calls calls' : Calls) (outer : Nat → Alloc) (n : Nat) :
    f.run n ((f.start args calls).embed f.locals.length outer calls') =
      (f.run n (f.start args calls)).embed f.locals.length outer calls' := by
  obtain ⟨hb, hp, hint, a0, h0, himp⟩ := f.verify_entry h
  have start : Safe f f.analyze (f.start args calls) :=
    Safe.enter h hb h0 himp (Inv.entry f args calls hargs hp hint)
  exact Func.run_frame hf h outer calls' n _ start (f.entry_dead args calls)

/-! ## What a caller may do -/

/-- **A load moves across the call.** An allocation that is not one of the function's holds after
any number of its steps what it held before: its value, its permissions and its liveness. -/
theorem Func.frame_load {f : Func} (h : f.check = true) (hf : f.callFree = true) (args : List Int)
    (hargs : args.length = f.params) (calls : Calls) (outer : Nat → Alloc) (n : Nat) {o : Nat}
    (ho : f.locals.length ≤ o) :
    (f.run n ((f.start args calls).embed f.locals.length outer calls)).mem.allocs o = outer o := by
  rw [f.frame h hf args hargs calls calls outer n]
  have : ¬o < f.locals.length := by omega
  simp [State.embed, Mem.embed, this]

/-- **A store commutes with the call.** Storing `a` into an allocation that is not one of the
function's and then running the function is running it and then storing `a`, and the function's
course and result are the same either way. -/
theorem Func.frame_store {f : Func} (h : f.check = true) (hf : f.callFree = true) (args : List Int)
    (hargs : args.length = f.params) (calls : Calls) (outer : Nat → Alloc) (n : Nat) {o : Nat}
    (ho : f.locals.length ≤ o) (a : Alloc) :
    f.run n ((f.start args calls).embed f.locals.length (update outer o a) calls) =
      let s := f.run n ((f.start args calls).embed f.locals.length outer calls)
      { s with mem := s.mem.set o a } := by
  rw [f.frame h hf args hargs calls calls, f.frame h hf args hargs calls calls]
  have : ¬o < f.locals.length := by omega
  simp only [State.embed, Mem.embed, Mem.set, State.mk.injEq, Mem.mk.injEq, and_true]
  funext y
  by_cases e : y = o
  · subst e; simp [this]
  · by_cases hy : y < f.locals.length <;> simp [update, e, hy]

/-- **What the call returns does not depend on the rest of memory, nor on its callees.** -/
theorem Func.frame_status {f : Func} (h : f.check = true) (hf : f.callFree = true) (args : List Int)
    (hargs : args.length = f.params) (calls calls' : Calls) (outer : Nat → Alloc) (n : Nat) :
    (f.run n ((f.start args calls).embed f.locals.length outer calls')).status =
      (f.run n (f.start args calls)).status := by
  rw [f.frame h hf args hargs calls calls' outer n]
  rfl


/-! ## Lifetimes -/

/-- Whether a statement is the `StorageDead` of one of the first `n` locals. -/
def Stmt.endsBelow (n : Nat) : Stmt → Bool
  | .dead x => decide (x < n)
  | _ => false

/-- No statement of any block ends the storage of a parameter local: an integer parameter, or the
referent of a reference parameter or of a field of `this`, which the lowering passes in. -/
def Func.keepsParams (f : Func) : Bool :=
  f.blocks.all fun blk => blk.stmts.all fun st => !st.endsBelow f.params

theorem Func.keepsParams_stmt {f : Func} (h : f.keepsParams = true) {b : Label} {blk : Block} {i : Nat}
    {st : Stmt} (hb : f.blocks[b]? = some blk) (hi : blk.stmts[i]? = some st) : st.endsBelow f.params = false := by
  have hblk := List.all_eq_true.mp h blk (List.mem_of_getElem? hb)
  simpa using List.all_eq_true.mp hblk st (List.mem_of_getElem? hi)

/-- `m'` keeps alive every allocation `m` has alive. -/
def Mem.Keeps (m m' : Mem) : Prop := ∀ x, (m.allocs x).alive = true → (m'.allocs x).alive = true

theorem Mem.Keeps.refl (m : Mem) : m.Keeps m := fun _ h => h

theorem Mem.Keeps.trans {m₁ m₂ m₃ : Mem} (h₁ : m₁.Keeps m₂) (h₂ : m₂.Keeps m₃) : m₁.Keeps m₃ :=
  fun x hx => h₂ x (h₁ x hx)

theorem Mem.set_keeps {m : Mem} {x : Nat} {a : Alloc} (h : a.alive = true) : m.Keeps (m.set x a) := by
  intro y hy
  by_cases e : y = x <;> simp [Mem.set, update, e, h, hy]

theorem Res.bind_ok {α β : Type} {x : Res α} {g : α → Res β} {b : β} (h : (x >>= g) = .ok b) :
    ∃ a, x = .ok a ∧ g a = .ok b := by
  cases x with
  | ok a => exact ⟨a, rfl, h⟩
  | trap => simp at h
  | ub => simp at h

theorem Res.ofOption_ok {α : Type} {o : Option α} {a : α} (h : Res.ofOption o = .ok a) : o = some a := by
  cases o with
  | some a' => simp only [Res.ofOption] at h; cases h; rfl
  | none => simp [Res.ofOption] at h

/-- An access through which a step writes an allocation back keeps it alive. -/
theorem Mem.access_keeps {m : Mem} {b : Nat} {t : Tag} {k : AccessKind} {a : Alloc}
    (h : Res.ofOption ((m.allocs b).access t k) = .ok a) (c : Option Value) :
    m.Keeps (m.set b { a with cell := c }) :=
  Mem.set_keeps (Alloc.access_alive (Res.ofOption_ok h)).2

theorem Mem.readVar_keeps {m m' : Mem} {y : Local} {v : Value} (h : m.readVar y = .ok (m', v)) : m.Keeps m' := by
  unfold Mem.readVar at h
  obtain ⟨a, ha, h⟩ := Res.bind_ok h
  obtain ⟨c, _, h⟩ := Res.bind_ok h
  simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
  obtain ⟨rfl, -⟩ := h
  exact Mem.set_keeps (Alloc.access_alive (Res.ofOption_ok ha)).2

theorem Mem.target_keeps {m m' : Mem} {r : Local} {b : Nat} {t : Tag} (h : m.target r = .ok (m', b, t)) :
    m.Keeps m' := by
  unfold Mem.target at h
  obtain ⟨⟨m₁, v⟩, h₁, h⟩ := Res.bind_ok h
  cases v with
  | ptr b' t' =>
    simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, -⟩ := h
    exact Mem.readVar_keeps h₁
  | int _ => simp at h

theorem Mem.readPlace_keeps {m m' : Mem} {p : Place} {v : Value} (h : m.readPlace p = .ok (m', v)) : m.Keeps m' := by
  cases p with
  | var x => exact Mem.readVar_keeps h
  | deref r =>
    unfold Mem.readPlace at h
    obtain ⟨⟨m₁, b, t⟩, h₁, h⟩ := Res.bind_ok h
    obtain ⟨a, ha, h⟩ := Res.bind_ok h
    obtain ⟨c, _, h⟩ := Res.bind_ok h
    simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, -⟩ := h
    exact (Mem.target_keeps h₁).trans (Mem.set_keeps (Alloc.access_alive (Res.ofOption_ok ha)).2)

theorem Mem.writePlace_keeps {m m' : Mem} {p : Place} {v : Value} (h : m.writePlace p v = .ok m') : m.Keeps m' := by
  cases p with
  | var x =>
    simp only [Mem.writePlace] at h
    obtain ⟨a, ha, h⟩ := Res.bind_ok h
    simp only [Res.pure_eq, Res.ok.injEq] at h
    subst h
    exact Mem.access_keeps ha _
  | deref r =>
    simp only [Mem.writePlace] at h
    obtain ⟨⟨m₁, b, t⟩, h₁, h⟩ := Res.bind_ok h
    obtain ⟨a, ha, h⟩ := Res.bind_ok h
    simp only [Res.pure_eq, Res.ok.injEq] at h
    subst h
    exact (Mem.target_keeps h₁).trans (Mem.access_keeps ha _)

theorem Mem.operand_keeps {m m' : Mem} {o : Operand} {v : Value} (h : m.operand o = .ok (m', v)) : m.Keeps m' := by
  cases o with
  | const n =>
    simp only [Mem.operand, Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, -⟩ := h
    exact Mem.Keeps.refl m
  | copy p => exact Mem.readPlace_keeps h

theorem Mem.int_keeps {m m' : Mem} {o : Operand} {n : Int} (h : m.int o = .ok (m', n)) : m.Keeps m' := by
  unfold Mem.int at h
  obtain ⟨⟨m₁, v⟩, h₁, h⟩ := Res.bind_ok h
  cases v with
  | int k =>
    simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, -⟩ := h
    exact Mem.operand_keeps h₁
  | ptr _ _ => simp at h

theorem Mem.borrow_keeps {m m' : Mem} {k : Kind} {x : Local} {v : Value} (h : m.borrow k x = .ok (m', v)) :
    m.Keeps m' := by
  unfold Mem.borrow at h
  obtain ⟨a, ha, h⟩ := Res.bind_ok h
  simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
  obtain ⟨rfl, -⟩ := h
  have alive := (Alloc.access_alive (Res.ofOption_ok ha)).2
  intro y hy
  by_cases e : y = x <;> simp [update, e, alive, hy]

theorem Mem.rvalue_keeps {m m' : Mem} {rv : Rvalue} {v : Value} (hc : rv.isCall = false)
    (h : m.rvalue rv = .ok (m', v)) : m.Keeps m' := by
  cases rv with
  | use o => exact Mem.operand_keeps h
  | binop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m₁, x⟩, h₁, h⟩ := Res.bind_ok h
    obtain ⟨⟨m₂, y⟩, h₂, h⟩ := Res.bind_ok h
    obtain ⟨n, _, h⟩ := Res.bind_ok h
    simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, -⟩ := h
    exact (Mem.int_keeps h₁).trans (Mem.int_keeps h₂)
  | borrow k x => exact Mem.borrow_keeps h
  | cast ty o =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m₁, n⟩, h₁, h⟩ := Res.bind_ok h
    simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, -⟩ := h
    exact Mem.int_keeps h₁
  | call g ty args => simp [Rvalue.isCall] at hc

/-- A statement that calls nothing keeps alive every allocation but the one a `StorageDead` names. -/
theorem Mem.exec_alive {m m' : Mem} {st : Stmt} (hc : st.isCall = false) (h : m.exec st = .ok m') {y : Nat}
    (hy : (m.allocs y).alive = true) (hd : st ≠ .dead y) : (m'.allocs y).alive = true := by
  cases st with
  | assign p rv =>
    unfold Mem.exec at h
    obtain ⟨⟨m₁, v⟩, h₁, h⟩ := Res.bind_ok h
    exact Mem.writePlace_keeps h y (Mem.rvalue_keeps hc h₁ y hy)
  | live x =>
    simp only [Mem.exec, Res.pure_eq, Res.ok.injEq] at h
    subst h
    exact Mem.set_keeps (by rfl) y hy
  | dead x =>
    simp only [Mem.exec, Res.pure_eq, Res.ok.injEq] at h
    subst h
    have : y ≠ x := fun e => hd (by rw [e])
    simp [Mem.set, update, this, hy]

/-- A step of a call-free function that ends no parameter's storage keeps every parameter local alive. -/
theorem Func.step_alive {f : Func} (hf : f.callFree = true) (hk : f.keepsParams = true) {s : State} {x : Nat}
    (hx : x < f.params) (ha : (s.mem.allocs x).alive = true) : ((f.step s).mem.allocs x).alive = true := by
  obtain ⟨mem, status⟩ := s
  cases status with
  | running b i =>
    cases hblk : f.blocks[b]? with
    | none => simpa [Func.step, hblk] using ha
    | some blk =>
      cases hst : blk.stmts[i]? with
      | some st =>
        have hd : st ≠ .dead x := fun e => by
          have := Func.keepsParams_stmt hk hblk hst
          simp [e, Stmt.endsBelow, hx] at this
        cases hex : mem.exec st with
        | ok m' => simpa [Func.step, hblk, hst, hex] using Mem.exec_alive (Func.callFree_stmt hf hblk hst) hex ha hd
        | trap => simpa [Func.step, hblk, hst, hex] using ha
        | ub => simpa [Func.step, hblk, hst, hex] using ha
      | none =>
        cases ht : blk.term with
        | goto l => simpa [Func.step, hblk, hst, ht] using ha
        | branch c yes no =>
          cases hc : mem.int c with
          | ok r => simpa [Func.step, hblk, hst, ht, hc] using Mem.int_keeps hc x ha
          | trap => simpa [Func.step, hblk, hst, ht, hc] using ha
          | ub => simpa [Func.step, hblk, hst, ht, hc] using ha
        | ret o =>
          cases hc : mem.int o with
          | ok r => simpa [Func.step, hblk, hst, ht, hc] using Mem.int_keeps hc x ha
          | trap => simpa [Func.step, hblk, hst, ht, hc] using ha
          | ub => simpa [Func.step, hblk, hst, ht, hc] using ha
        | unreachable => simpa [Func.step, hblk, hst, ht] using ha
  | done v => exact ha
  | trap => exact ha
  | ub => exact ha

theorem Func.run_alive {f : Func} (hf : f.callFree = true) (hk : f.keepsParams = true) {x : Nat}
    (hx : x < f.params) : ∀ (n : Nat) (s : State), (s.mem.allocs x).alive = true →
      ((f.run n s).mem.allocs x).alive = true
  | 0, _, ha => ha
  | n + 1, _, ha => Func.run_alive hf hk hx n _ (Func.step_alive hf hk hx ha)

/-- **The call frees nothing.** Run inside any larger memory, a function the checker accepts, whose
body makes no call and ends no parameter's storage, keeps alive every allocation alive on entry that
is not one it makes: the rest of the program's, and the referents its arguments designate. -/
theorem Func.frame_nofree {f : Func} (h : f.check = true) (hf : f.callFree = true) (hk : f.keepsParams = true)
    (args : List Int) (hargs : args.length = f.params) (calls : Calls) (outer : Nat → Alloc) (n : Nat) {x : Nat}
    (hx : x < f.params ∨ f.locals.length ≤ x)
    (ha : (((f.start args calls).embed f.locals.length outer calls).mem.allocs x).alive = true) :
    ((f.run n ((f.start args calls).embed f.locals.length outer calls)).mem.allocs x).alive = true := by
  rcases hx with hx | hx
  · obtain ⟨_, hp, _⟩ := f.verify_entry h
    have hlt : x < f.locals.length := by omega
    rw [f.frame h hf args hargs calls calls outer n]
    simp only [State.embed, Mem.embed, hlt, ite_true]
    exact Func.run_alive hf hk hx n _ (by simp [Func.start, Func.entry, hlt, Alloc.fresh])
  · rw [f.frame_load h hf args hargs calls outer n hx]
    have : ¬x < f.locals.length := by omega
    simpa [State.embed, Mem.embed, Func.start, this] using ha

end TbcCore
