import TbcCore.Soundness

/-!
# `ds::Option` and `ds::Box` against their specifications

`ds::Option` (lib/base/ds/values/values.cppm) keeps its value in a union with a flag, `full_`, that
says whether the value is constructed. `ds::Box` (lib/base/ds/ds.cppm) keeps a pointer that is null
or designates an allocation holding one value. Their models keep the cell itself, constructed or
not, so that reading or destroying an empty cell and constructing over a value are undefined, as in
`Vec.lean`; each operation is written as the C++ writes it.

`Opt.Rep o x` says that `o` holds `x`: its flag says whether its cell is constructed, and the cell
holds `x`. `Box.Rep b x` says the same of a box and its allocation.

Trusted, as for `Vec`: that the C++ performs these steps. A value is a pure Lean value, so the
model cannot see an argument that lives inside the object it is given to; allocation, deallocation,
exceptions and machine integers are not modeled.

`OptionRest.lean` adds `Opt.ofValue`, `hasValue` and `valueOr`, and `Box`'s `hasValue`, move constructor,
`intoRaw` and `fromRaw`, each with its `Rep` theorem.
-/

namespace TbcDs

open TbcCore

/-- One cell of storage: a constructed value or none. -/
abbrev Slot (α : Type) := Option α

namespace Slot

variable {α : Type}

def construct (c : Slot α) (v : α) : Res (Slot α) :=
  match c with
  | none => .ok (some v)
  | some _ => .ub

def destroy (c : Slot α) : Res (Slot α) :=
  match c with
  | some _ => .ok none
  | none => .ub

def assign (c : Slot α) (v : α) : Res (Slot α) :=
  match c with
  | some _ => .ok (some v)
  | none => .ub

def read (c : Slot α) : Res α := Res.ofOption c

end Slot

structure Opt (α : Type) where
  cell : Slot α
  full : Bool

namespace Opt

variable {α : Type}

def Rep (o : Opt α) (x : Option α) : Prop := o.full = x.isSome ∧ o.cell = x

/-- `reset`: the value, if any, is destroyed. -/
def reset (o : Opt α) : Res (Opt α) :=
  if o.full then do
    let cell ← o.cell.destroy
    pure { cell, full := false }
  else pure o

/-- `emplace`: the old value is reset and the new one constructed. -/
def emplace (o : Opt α) (v : α) : Res (Opt α) := do
  let o ← o.reset
  let cell ← o.cell.construct v
  pure { cell, full := true }

/-- `get`: `TELAR_CHECK(full_)`. -/
def get (o : Opt α) : Res α :=
  if o.full then o.cell.read else .trap

/-- `take`: the value moves out and its cell is destroyed. -/
def take (o : Opt α) : Res (Opt α × Option α) :=
  if o.full then do
    let v ← o.cell.read
    let cell ← o.cell.destroy
    pure ({ cell, full := false }, some v)
  else pure (o, none)

/-- `operator=` from another `Option`, not itself: reset when the other is empty, assign over a
value, construct into an empty cell. -/
def assignFrom (o other : Opt α) : Res (Opt α) :=
  if !other.full then o.reset
  else do
    let v ← other.cell.read
    if o.full then do
      let cell ← o.cell.assign v
      pure { cell, full := true }
    else do
      let cell ← o.cell.construct v
      pure { cell, full := true }

/-- `operator=` from a value: assign over a value, construct into an empty cell. -/
def assignValue (o : Opt α) (v : α) : Res (Opt α) :=
  if o.full then do
    let cell ← o.cell.assign v
    pure { cell, full := true }
  else do
    let cell ← o.cell.construct v
    pure { cell, full := true }

theorem reset_rep {o : Opt α} {x : Option α} (h : o.Rep x) : ∃ o', o.reset = .ok o' ∧ o'.Rep none := by
  obtain ⟨hf, hc⟩ := h
  unfold reset
  cases x with
  | none =>
    have : o.full = false := by simpa using hf
    rw [if_neg (by simp [this])]
    exact ⟨o, rfl, by simp [this], hc⟩
  | some v =>
    have : o.full = true := by simpa using hf
    rw [if_pos this, hc]
    exact ⟨_, rfl, rfl, rfl⟩

theorem emplace_rep {o : Opt α} {x : Option α} (h : o.Rep x) (v : α) :
    ∃ o', o.emplace v = .ok o' ∧ o'.Rep (some v) := by
  obtain ⟨o1, he, hf, hc⟩ := reset_rep h
  unfold emplace
  rw [he]
  simp only [Res.ok_bind]
  rw [hc]
  exact ⟨_, rfl, rfl, rfl⟩

theorem get_rep {o : Opt α} {x : Option α} (h : o.Rep x) :
    (∀ v, x = some v → o.get = .ok v) ∧ (x = none → o.get = .trap) := by
  obtain ⟨hf, hc⟩ := h
  refine ⟨fun v e => ?_, fun e => ?_⟩
  · subst e
    unfold get
    rw [if_pos (by simpa using hf), hc]
    rfl
  · subst e
    unfold get
    rw [if_neg (by simp at hf; simp [hf])]

theorem take_rep {o : Opt α} {x : Option α} (h : o.Rep x) :
    ∃ o' r, o.take = .ok (o', r) ∧ o'.Rep none ∧ r = x := by
  obtain ⟨hf, hc⟩ := h
  unfold take
  cases x with
  | none =>
    have : o.full = false := by simpa using hf
    rw [if_neg (by simp [this])]
    exact ⟨o, none, rfl, ⟨by simp [this], hc⟩, rfl⟩
  | some v =>
    rw [if_pos (by simpa using hf), hc]
    exact ⟨_, some v, rfl, ⟨rfl, rfl⟩, rfl⟩

theorem assignFrom_rep {o other : Opt α} {x y : Option α} (h : o.Rep x) (ho : other.Rep y) :
    ∃ o', o.assignFrom other = .ok o' ∧ o'.Rep y := by
  obtain ⟨hf, hc⟩ := h
  obtain ⟨hf', hc'⟩ := ho
  unfold assignFrom
  cases y with
  | none =>
    rw [if_pos (by simp at hf'; simp [hf'])]
    exact reset_rep ⟨hf, hc⟩
  | some w =>
    rw [if_neg (by simp at hf'; simp [hf']), hc']
    simp only [Slot.read, Res.ofOption, Res.ok_bind]
    cases x with
    | none =>
      rw [if_neg (by simp at hf; simp [hf]), hc]
      exact ⟨_, rfl, rfl, rfl⟩
    | some u =>
      rw [if_pos (by simpa using hf), hc]
      exact ⟨_, rfl, rfl, rfl⟩

theorem assignValue_rep {o : Opt α} {x : Option α} (h : o.Rep x) (v : α) :
    ∃ o', o.assignValue v = .ok o' ∧ o'.Rep (some v) := by
  obtain ⟨hf, hc⟩ := h
  unfold assignValue
  cases x with
  | none =>
    rw [if_neg (by simp at hf; simp [hf]), hc]
    exact ⟨_, rfl, rfl, rfl⟩
  | some u =>
    rw [if_pos (by simpa using hf), hc]
    exact ⟨_, rfl, rfl, rfl⟩

end Opt

/-- A box: a null pointer, or one to an allocation holding one cell. -/
structure BoxM (α : Type) where
  value : Option (Slot α)

namespace BoxM

variable {α : Type}

def Rep (b : BoxM α) (x : Option α) : Prop := b.value = x.map some

/-- `makeBox`: an allocation, its value constructed in it. -/
def make (v : α) : Res (BoxM α) := do
  let cell ← Slot.construct none v
  pure { value := some cell }

/-- `drop`, which the destructor and move assignment call: the value is destroyed and its
allocation returned. -/
def drop (b : BoxM α) : Res (BoxM α) :=
  match b.value with
  | none => pure b
  | some cell => do
    let _ ← cell.destroy
    pure { value := none }

/-- `get`: `TELAR_CHECK(value_ != nullptr)`. -/
def get (b : BoxM α) : Res α :=
  match b.value with
  | none => .trap
  | some cell => cell.read

/-- Move assignment: this box takes the other's pointer, which becomes null, then drops its own
value, as the other may live inside it. -/
def moveFrom (b other : BoxM α) : Res (BoxM α × BoxM α) := do
  let taken := other.value
  let _ ← b.drop
  pure ({ value := taken }, { value := none })

theorem make_rep (v : α) : ∃ b, make v = .ok b ∧ b.Rep (some v) := ⟨_, rfl, rfl⟩

theorem drop_rep {b : BoxM α} {x : Option α} (h : b.Rep x) : ∃ b', b.drop = .ok b' ∧ b'.Rep none := by
  unfold drop
  unfold Rep at h
  cases x with
  | none => rw [h]; exact ⟨b, rfl, h⟩
  | some v => rw [h]; exact ⟨_, rfl, rfl⟩

theorem get_rep {b : BoxM α} {x : Option α} (h : b.Rep x) :
    (∀ v, x = some v → b.get = .ok v) ∧ (x = none → b.get = .trap) := by
  unfold Rep at h
  refine ⟨fun v e => ?_, fun e => ?_⟩
  · subst e; unfold get; rw [h]; rfl
  · subst e; unfold get; rw [h]; rfl

theorem moveFrom_rep {b other : BoxM α} {x y : Option α} (h : b.Rep x) (ho : other.Rep y) :
    ∃ b' other', b.moveFrom other = .ok (b', other') ∧ b'.Rep y ∧ other'.Rep none := by
  obtain ⟨b1, he, -⟩ := drop_rep h
  unfold moveFrom
  rw [he]
  exact ⟨_, _, rfl, ho, rfl⟩

end BoxM

end TbcDs
