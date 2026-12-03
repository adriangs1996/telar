import TbcDs.MapRest

/-!
# `ds::Map`'s move assignment

`operator=(Map&&)` (lib/base/ds/ds.cppm), over the table `MapM` of `TbcDs/Map.lean`. Self-assignment
changes nothing; two tables cannot state it, and the heap proof (`TbcHeap/MapMove.lean`) handles it.
With the same allocator the target releases its storage and takes the source's table, storage and
counts. With another, storage goes back to the allocator it came from: the target is cleared, reserves
the source's size, and `add`s the entry of each full slot of the source, first to last, before the
source is released. Either way the source is left `empty`, the shared group and no storage.

The target's table between allocators depends on the order of the `add`s and on `reserve`'s rehash,
whose tables the proofs of the lowered C++ state through `Holds` (`TbcDs/MapRest.lean`), so
`MoveAssign` states the move through what the tables hold: `moveAssign_rep`, the target holds exactly
the source's entries and the source nothing, and the empty table keeps the invariants (`empty_inv`).
`HoldsBelow` is what the loop has added by a slot: `holdsBelow_succ` steps it, `holdsBelow_fresh` says
the next full slot's key is not among them, so that `add`'s precondition holds, and `holdsBelow_mask`
ends it at what the source holds. `fullBelow_lt` counts them: fewer than the source's entries while a
full slot is left, so that the room `reserve` made lasts.
-/

namespace TbcDs.MapM

variable {κ ν : Type}

/-- The empty table, what a move leaves of its source: no slot, the shared group's sentinel and seven
empty bytes, no entry. -/
def empty : MapM κ ν := { mask := 0, control := fun i => if i = 0 then .sentinel else .empty, entries := fun _ => none }

/-- The source's entries in its full slots below `j`: what the loop between allocators added before
slot `j`. -/
def HoldsBelow (m : MapM κ ν) (j : Nat) (key : κ) (value : ν) : Prop :=
  ∃ i < j, i < m.mask ∧ (m.control i).isFull = true ∧ m.entries i = some (key, value)

/-- `operator=(Map&&)` of `src`, the two tables it leaves, the target's `dst'` and the source's `src'`:
`src'` is `empty`; with the same allocator (`same`) `dst'` is `src` itself, its storage taken; with
another `dst'` holds exactly what `src` holds, `add`ed slot by slot. -/
def MoveAssign (same : Bool) (src dst' src' : MapM κ ν) : Prop :=
  src' = empty ∧ (same = true → dst' = src) ∧ ∀ k v, dst'.Holds k v ↔ src.Holds k v

/-- **The empty table keeps the invariants** and holds nothing. -/
theorem empty_inv [DecidableEq κ] (start tag : κ → Nat) :
    (empty : MapM κ ν).Inv ∧ (empty : MapM κ ν).ProbeInv start tag ∧ (empty : MapM κ ν).Unique ∧
      (empty : MapM κ ν).fullCount = 0 ∧ ∀ k v, ¬ (empty : MapM κ ν).Holds k v := by
  refine ⟨⟨⟨0, rfl⟩, rfl, Or.inl ⟨rfl, fun i _ hi => ?_⟩, fun i hi => absurd hi (Nat.not_lt_zero _)⟩,
    fun i hi => absurd hi (Nat.not_lt_zero _), fun i hi => absurd hi (Nat.not_lt_zero _), rfl,
    fun _ _ ⟨i, hi, _⟩ => absurd hi (Nat.not_lt_zero _)⟩
  simp [empty, Nat.pos_iff_ne_zero.mp hi]

/-- With the same allocator the move is the source's table and `empty`. -/
theorem moveAssign_same (src : MapM κ ν) : MoveAssign true src src empty :=
  ⟨rfl, fun _ => rfl, fun _ _ => Iff.rfl⟩

/-- **The move gives the source's entries to the target**: the target holds exactly what the source held,
the source nothing. -/
theorem moveAssign_rep {same : Bool} {src dst' src' : MapM κ ν} (h : MoveAssign same src dst' src') :
    (∀ k v, dst'.Holds k v ↔ src.Holds k v) ∧ ∀ k v, ¬ src'.Holds k v := by
  obtain ⟨rfl, -, hh⟩ := h
  exact ⟨hh, fun _ _ ⟨_, hi, _⟩ => absurd hi (Nat.not_lt_zero _)⟩

/-! ## The loop between allocators -/

theorem holdsBelow_zero (m : MapM κ ν) (k : κ) (v : ν) : ¬ m.HoldsBelow 0 k v :=
  fun ⟨_, hi, _⟩ => absurd hi (Nat.not_lt_zero _)

/-- Past slot `j`: what was added before it, and its entry when it is a full slot. -/
theorem holdsBelow_succ (m : MapM κ ν) {j : Nat} (hj : j < m.mask) (k : κ) (v : ν) :
    m.HoldsBelow (j + 1) k v ↔ m.HoldsBelow j k v ∨ ((m.control j).isFull = true ∧ m.entries j = some (k, v)) := by
  constructor
  · rintro ⟨i, hi, hm, hf, he⟩
    by_cases e : i = j
    · subst e; exact Or.inr ⟨hf, he⟩
    · exact Or.inl ⟨i, by omega, hm, hf, he⟩
  · rintro (⟨i, hi, hm, hf, he⟩ | ⟨hf, he⟩)
    · exact ⟨i, by omega, hm, hf, he⟩
    · exact ⟨j, by omega, hj, hf, he⟩

/-- A slot that is not full adds nothing. -/
theorem holdsBelow_skip (m : MapM κ ν) {j : Nat} (hf : (m.control j).isFull = false) (k : κ) (v : ν) :
    m.HoldsBelow (j + 1) k v ↔ m.HoldsBelow j k v := by
  constructor
  · rintro ⟨i, hi, hm, hf', he⟩
    by_cases e : i = j
    · subst e; rw [hf] at hf'; cases hf'
    · exact ⟨i, by omega, hm, hf', he⟩
  · rintro ⟨i, hi, hm, hf', he⟩
    exact ⟨i, by omega, hm, hf', he⟩

/-- Every slot added, what the source holds. -/
theorem holdsBelow_mask (m : MapM κ ν) (k : κ) (v : ν) : m.HoldsBelow m.mask k v ↔ m.Holds k v :=
  ⟨fun ⟨i, hi, _, hf, he⟩ => ⟨i, hi, hf, he⟩, fun ⟨i, hi, hf, he⟩ => ⟨i, hi, hi, hf, he⟩⟩

/-- **The next full slot's key is new**: no slot before it holds its key, the keys being unique. -/
theorem holdsBelow_fresh {m : MapM κ ν} (u : m.Unique) {j : Nat} (hj : j < m.mask) (hf : (m.control j).isFull = true)
    {k : κ} {v : ν} (he : m.entries j = some (k, v)) (w : ν) : ¬ m.HoldsBelow j k w := by
  rintro ⟨i, hi, hm, hf', he'⟩
  have := u i hm j hj k w v hf' hf he' he
  omega

/-- The full slots below `j`. -/
def fullBelow (m : MapM κ ν) (j : Nat) : Nat := countBelow (fun i => (m.control i).isFull) j

theorem fullBelow_succ (m : MapM κ ν) (j : Nat) :
    m.fullBelow (j + 1) = m.fullBelow j + if (m.control j).isFull then 1 else 0 := rfl

theorem countBelow_mono (p : Nat → Bool) {a b : Nat} (h : a ≤ b) : countBelow p a ≤ countBelow p b := by
  induction b with
  | zero => rw [Nat.le_zero.mp h]; exact Nat.le_refl _
  | succ b ih =>
    by_cases e : a = b + 1
    · rw [e]; exact Nat.le_refl _
    · have := ih (by omega); simp only [countBelow]; omega

/-- **While a full slot is left, fewer entries were added than the source holds.** -/
theorem fullBelow_lt (m : MapM κ ν) {j : Nat} (hj : j < m.mask) (hf : (m.control j).isFull = true) :
    m.fullBelow j < m.fullCount := by
  have := countBelow_mono (fun i => (m.control i).isFull) (show j + 1 ≤ m.mask by omega)
  simp only [countBelow, hf, ite_true] at this
  unfold fullCount fullBelow; omega

theorem fullBelow_mask (m : MapM κ ν) : m.fullBelow m.mask = m.fullCount := rfl

end TbcDs.MapM
