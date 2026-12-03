import TbcDs.Vec

/-!
# More of `ds::Vec`'s model

The operations of `telar::ds::Vec` (lib/base/ds/ds.cppm) that `TbcDs/Vec.lean` does not spell: the empty
`Vec` its allocator constructor makes, `front` and `back`, `clear`, and the move constructor, each with
the list it holds, as the theorems there state theirs.
-/

namespace TbcDs

open TbcCore

namespace Vec

variable {α : Type}

/-- `Vec(memory)`: no storage, no value. -/
def new : Vec α := { raw := Raw.fresh 0, size := 0 }

/-- `front()`: `(*this)[0]`. -/
def front (v : Vec α) : Res α := v.get 0

/-- `back()`: `TELAR_CHECK(size_ != 0)`, then the last value. -/
def back (v : Vec α) : Res α :=
  if v.size = 0 then .trap else v.raw.read (v.size - 1)

/-- `clear()`: `truncate(0)`. -/
def clear (v : Vec α) : Res (Vec α) := v.truncate 0

/-- `Vec(Vec&& other)`: the new `Vec` takes `other`'s storage and values, and `other` is left empty, as
`std::exchange` of its pointer with null and of its size and capacity with 0 leaves it. -/
def moveFrom (other : Vec α) : Vec α × Vec α := (other, new)

theorem new_rep : (new : Vec α).Rep [] := ⟨rfl, Nat.le_refl _, fun _ => rfl⟩

/-- `front` reads the first value, and traps when there is none. -/
theorem front_rep {v : Vec α} {l : List α} (h : v.Rep l) :
    (l ≠ [] → ∃ x, v.front = .ok x ∧ l.head? = some x) ∧ (l = [] → v.front = .trap) := by
  obtain ⟨g1, g2⟩ := get_rep h 0
  refine ⟨fun ne => ?_, fun e => g2 (by simp [e])⟩
  obtain ⟨x, gx, lx⟩ := g1 (List.length_pos_iff.2 ne)
  exact ⟨x, gx, by rw [List.head?_eq_getElem?]; exact lx⟩

/-- `back` reads the last value, and traps when there is none. -/
theorem back_rep {v : Vec α} {l : List α} (h : v.Rep l) :
    (l ≠ [] → ∃ x, v.back = .ok x ∧ l.getLast? = some x) ∧ (l = [] → v.back = .trap) := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  refine ⟨fun ne => ?_, fun e => ?_⟩
  · have pos : 0 < l.length := List.length_pos_iff.2 ne
    obtain ⟨x, hx⟩ := Option.isSome_iff_exists.mp (hrep.slot_lt (i := v.size - 1) (by omega))
    refine ⟨x, ?_, ?_⟩
    · unfold back
      rw [ite_eq_right (by omega), Raw.read_ok (by omega) hx]
    · rw [List.getLast?_eq_getElem?, ← hl, ← hs, hx]
  · subst e
    unfold back
    rw [ite_eq_left (by simpa using hs)]

/-- `clear` leaves no value. -/
theorem clear_rep {v : Vec α} {l : List α} (h : v.Rep l) : ∃ v', v.clear = .ok v' ∧ v'.Rep [] := by
  obtain ⟨v', e, r⟩ := truncate_rep h 0
  exact ⟨v', e, by simpa using r⟩

/-- The move constructor: the new `Vec` holds `other`'s list, and `other` holds none. -/
theorem moveFrom_rep {v : Vec α} {l : List α} (h : v.Rep l) : (moveFrom v).1.Rep l ∧ (moveFrom v).2.Rep [] :=
  ⟨h, new_rep⟩

end Vec

end TbcDs
