import TbcDs.Map

/-!
# `ds::Map::clone`'s model

`clone` copies the table slot by slot, removed slots too, into a block of as many slots: the copy
keeps the `mask + 8` control bytes, the mask, and the entries of the full slots, and constructs no
other entry. `MapM.clone` is that table: the control bytes past the block, which no load reaches,
read empty, and a slot that is not full holds no entry.

`Same a b` says that `b` is `a` as far as the C++ can see: the same mask, the same `mask + 8` control
bytes, and the same entries in the full slots. It keeps `Inv`, `ProbeInv`, `Unique`, the counts and
the map the table holds (`Same.inv`, `Same.probe`, `Same.unique`, `Same.fullCount`,
`Same.emptyCount`, `Same.holds`); `same_clone` says the copy is the same table, so `clone_rep`: the
copy holds exactly the keys and values the table holds.
-/

namespace TbcDs

namespace MapM

variable {κ ν : Type}

/-- The copy `clone` makes: the mask, the `mask + 8` control bytes, and the full slots' entries. -/
def clone (m : MapM κ ν) : MapM κ ν :=
  { mask := m.mask
    control := fun i => if i < m.mask + 8 then m.control i else .empty
    entries := fun i => if i < m.mask ∧ (m.control i).isFull = true then m.entries i else none }

/-- `b` is `a` as far as a load of the block reaches: the mask, the control bytes, the full slots'
entries. -/
structure Same (a b : MapM κ ν) : Prop where
  mask : b.mask = a.mask
  control : ∀ i < a.mask + 8, b.control i = a.control i
  entries : ∀ i < a.mask, (a.control i).isFull = true → b.entries i = a.entries i

theorem same_clone (m : MapM κ ν) : Same m m.clone :=
  ⟨rfl, fun i hi => by simp [clone, hi], fun i hi hf => by simp [clone, hi, hf]⟩

theorem Same.full {a b : MapM κ ν} (h : Same a b) {i : Nat} (hi : i < a.mask) :
    (b.control i).isFull = (a.control i).isFull := by
  rw [h.control i (by omega)]

theorem Same.probeAt {a b : MapM κ ν} (h : Same a b) (p0 j : Nat) : b.probeAt p0 j = a.probeAt p0 j := by
  simp [MapM.probeAt, h.mask]

theorem Same.inGroup {a b : MapM κ ν} (h : Same a b) (o i : Nat) : b.inGroup o i ↔ a.inGroup o i := by
  simp [MapM.inGroup, h.mask]

theorem Same.groupHasEmpty {a b : MapM κ ν} (h : Same a b) (o : Nat) : b.groupHasEmpty o ↔ a.groupHasEmpty o := by
  have lt : ∀ r, (o + r) % (a.mask + 1) < a.mask + 8 := fun r => by
    have := Nat.mod_lt (o + r) (show 0 < a.mask + 1 by omega); omega
  simp only [MapM.groupHasEmpty, h.mask]
  constructor
  · rintro ⟨r, hr, e⟩; exact ⟨r, hr, by rw [← h.control _ (lt r)]; exact e⟩
  · rintro ⟨r, hr, e⟩; exact ⟨r, hr, by rw [h.control _ (lt r)]; exact e⟩

theorem Same.noSentinel [DecidableEq κ] {a b : MapM κ ν} (h : Same a b) (ns : a.NoSentinel) : b.NoSentinel := by
  intro i hi
  rw [h.mask] at hi
  rw [h.control i (by omega)]
  exact ns i hi

theorem Same.inv {a b : MapM κ ν} (h : Same a b) (inv : a.Inv) : b.Inv := by
  obtain ⟨⟨k, hk⟩, hs, hshape, hf⟩ := inv
  refine ⟨⟨k, by rw [h.mask]; exact hk⟩, by rw [h.mask, h.control _ (by omega)]; exact hs, ?_, fun i hi hfi => ?_⟩
  · rcases hshape with ⟨h0, he⟩ | ⟨h7, hm⟩
    · exact Or.inl ⟨by rw [h.mask]; exact h0, fun i hi p => by rw [h.control _ (by omega)]; exact he i hi p⟩
    · exact Or.inr ⟨by rw [h.mask]; exact h7, fun i hi => by
        rw [h.mask, h.control _ (by omega), h.control _ (by omega)]; exact hm i hi⟩
  · rw [h.mask] at hi
    rw [h.full hi] at hfi
    rw [h.entries i hi hfi]
    exact hf i hi hfi

theorem Same.probe {a b : MapM κ ν} (h : Same a b) {start tag : κ → Nat} (p : a.ProbeInv start tag) :
    b.ProbeInv start tag := by
  intro i hi k v hfi he
  rw [h.mask] at hi
  rw [h.full hi] at hfi
  rw [h.entries i hi hfi] at he
  obtain ⟨ht, j, hg, hn⟩ := p i hi k v hfi he
  refine ⟨by rw [h.control _ (by omega)]; exact ht, j, by rw [h.probeAt, h.inGroup]; exact hg, fun j' hj' e => ?_⟩
  rw [h.probeAt, h.groupHasEmpty] at e
  exact hn j' hj' e

theorem Same.unique {a b : MapM κ ν} (h : Same a b) (u : a.Unique) : b.Unique := by
  intro i hi j hj k v w hfi hfj hei hej
  rw [h.mask] at hi hj
  rw [h.full hi] at hfi
  rw [h.full hj] at hfj
  rw [h.entries i hi hfi] at hei
  rw [h.entries j hj hfj] at hej
  exact u i hi j hj k v w hfi hfj hei hej

theorem Same.fullCount {a b : MapM κ ν} (h : Same a b) : b.fullCount = a.fullCount := by
  unfold MapM.fullCount
  rw [h.mask]
  exact countBelow_congr _ fun i hi => h.full hi

theorem Same.emptyCount {a b : MapM κ ν} (h : Same a b) : b.emptyCount = a.emptyCount := by
  unfold MapM.emptyCount
  rw [h.mask]
  exact countBelow_congr _ fun i hi => by rw [h.control i (by omega)]

theorem Same.holds {a b : MapM κ ν} (h : Same a b) (k : κ) (v : ν) : b.Holds k v ↔ a.Holds k v := by
  simp only [MapM.Holds, h.mask]
  constructor
  · rintro ⟨i, hi, hf, he⟩
    rw [h.full hi] at hf
    exact ⟨i, hi, hf, by rw [← h.entries i hi hf]; exact he⟩
  · rintro ⟨i, hi, hf, he⟩
    exact ⟨i, hi, by rw [h.full hi]; exact hf, by rw [h.entries i hi hf]; exact he⟩

/-- **The copy holds what the table holds**, and keeps its invariants and counts. -/
theorem clone_rep (m : MapM κ ν) (k : κ) (v : ν) : m.clone.Holds k v ↔ m.Holds k v :=
  (same_clone m).holds k v

theorem clone_inv {m : MapM κ ν} {start tag : κ → Nat} (inv : m.Inv) (p : m.ProbeInv start tag) (u : m.Unique) :
    m.clone.Inv ∧ m.clone.ProbeInv start tag ∧ m.clone.Unique ∧ m.clone.fullCount = m.fullCount ∧
      m.clone.emptyCount = m.emptyCount :=
  ⟨(same_clone m).inv inv, (same_clone m).probe p, (same_clone m).unique u, (same_clone m).fullCount,
    (same_clone m).emptyCount⟩

end MapM

end TbcDs
