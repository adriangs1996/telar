import TbcDs.Option

/-!
# The rest of `ds::Option` and `ds::Box` against their specifications

The members of `ds::Option` (lib/base/ds/values/values.cppm) and `ds::Box` (lib/base/ds/ds.cppm) that
`Option.lean` does not model, each written as the C++ writes it, with its `_rep` theorem against the
`Option` the object represents:

- `Opt.ofValue`: `Option(Other&& value)`, the value constructed into the empty cell, `full_` set.
- `Opt.hasValue`: `hasValue()` and `operator bool()`, the flag.
- `Opt.valueOr`: `valueOr(fallback)`, the value when there is one, else the fallback.
- `BoxM.hasValue`: `hasValue()` and `operator bool()`, whether the pointer is not null.
- `BoxM.moveNew`: the move constructor, which takes the other's pointer and leaves it null.
- `BoxM.intoRaw`: `intoRaw()`, which hands out the allocation and leaves none.
- `BoxM.fromRaw`: `fromRaw(value, memory)`, a box of the allocation `intoRaw` handed out, or of none.
  `fromRaw_intoRaw`: the round trip gives back the box's value.
-/

namespace TbcDs

open TbcCore

namespace Opt

variable {α : Type}

/-- `Option(Other&& value)`: the value constructed into the empty cell, `full_` set. -/
def ofValue (v : α) : Res (Opt α) := do
  let cell ← Slot.construct none v
  pure { cell, full := true }

/-- `hasValue()` and `operator bool()`: `full_`. -/
def hasValue (o : Opt α) : Bool := o.full

/-- `valueOr(fallback)`: the value, read from the cell, when `full_` is set; else the fallback. -/
def valueOr (o : Opt α) (fallback : α) : Res α :=
  if o.full then o.cell.read else pure fallback

theorem ofValue_rep (v : α) : ∃ o, ofValue v = .ok o ∧ o.Rep (some v) := ⟨_, rfl, rfl, rfl⟩

theorem hasValue_rep {o : Opt α} {x : Option α} (h : o.Rep x) : o.hasValue = x.isSome := h.1

theorem valueOr_rep {o : Opt α} {x : Option α} (h : o.Rep x) (d : α) : o.valueOr d = .ok (x.getD d) := by
  obtain ⟨hf, hc⟩ := h
  unfold valueOr
  cases x with
  | none => rw [if_neg (by simp at hf; simp [hf])]; rfl
  | some v => rw [if_pos (by simpa using hf), hc]; rfl

end Opt

namespace BoxM

variable {α : Type}

/-- `hasValue()` and `operator bool()`: `value_ != nullptr`. -/
def hasValue (b : BoxM α) : Bool := b.value.isSome

/-- The move constructor: this box takes the other's pointer, which becomes null. -/
def moveNew (other : BoxM α) : Res (BoxM α × BoxM α) :=
  pure ({ value := other.value }, { value := none })

/-- `intoRaw()`: the allocation, or none, handed out, the box left null. -/
def intoRaw (b : BoxM α) : Res (BoxM α × Option (Slot α)) :=
  pure ({ value := none }, b.value)

/-- `fromRaw(value, memory)`: a box of the allocation, or of none. -/
def fromRaw (a : Option (Slot α)) : BoxM α := { value := a }

theorem hasValue_rep {b : BoxM α} {x : Option α} (h : b.Rep x) : b.hasValue = x.isSome := by
  unfold hasValue; unfold Rep at h; rw [h]; cases x <;> rfl

theorem moveNew_rep {other : BoxM α} {y : Option α} (h : other.Rep y) :
    ∃ b o', moveNew other = .ok (b, o') ∧ b.Rep y ∧ o'.Rep none := ⟨_, _, rfl, h, rfl⟩

theorem intoRaw_rep {b : BoxM α} {x : Option α} (h : b.Rep x) :
    ∃ b' a, b.intoRaw = .ok (b', a) ∧ b'.Rep none ∧ a = x.map some := ⟨_, _, rfl, rfl, h⟩

theorem fromRaw_rep (x : Option α) : (fromRaw (x.map some)).Rep x := rfl

/-- What `intoRaw` hands out, `fromRaw` takes back: a box holding the value again. -/
theorem fromRaw_intoRaw {b b' : BoxM α} {a : Option (Slot α)} {x : Option α} (h : b.Rep x)
    (e : b.intoRaw = .ok (b', a)) : (fromRaw a).Rep x := by
  cases e; exact h

end BoxM

end TbcDs
