import TbcDs.Map

/-!
# `ds::Map`'s `assign`, `clear` and `reserve`

The operations of `ds::Map` (lib/base/ds/ds.cppm) that `TbcDs/Map.lean` does not model, over the same
table `MapM`:

- `replace`: `assign`'s write when the key is there, the value of slot `i`'s entry replaced and its key
  and control byte kept. `replace_rep`: the table holds what it held but the key, which it holds with
  the new value, and keeps its invariants (`replace_inv`) and its counts.
- `clear`: every slot empty and the sentinel after them, as `resetControl` leaves the storage; the empty
  map's group stays as it is. `clear_rep`: the table holds nothing, and keeps its invariants.
- `growthOf` and `reserveCap`: the slots a table of `c` slots fills before it grows, `c - (c + 1) / 8`, and
  the capacity `reserve(count)` rehashes into, the first of `7, 15, 31, ...` whose growth reaches `count`.
  `reserveCap_rep`: for a count below `2^63` (the C++ throws past `SIZE_MAX / 2`) it is one less than a
  power of two of at least 8, at most `2^64 - 1`, its growth reaches the count, and the one before it,
  when there is one, falls short.

`erase` and `add` stay in `TbcDs/Map.lean`; `reserve` and the moves keep the entries of a table, which
the proofs of the lowered C++ state through `Holds`.
-/

namespace TbcDs.MapM

variable {κ ν : Type} [DecidableEq κ]

/-! ## `assign` of a key the table holds -/

/-- Slot `i`'s entry keeps its key and takes `value`; the control bytes stay. -/
def replace (m : MapM κ ν) (i : Nat) (value : ν) : MapM κ ν :=
  { m with entries := fun p => if p = i then (m.entries i).map fun e => (e.1, value) else m.entries p }

omit [DecidableEq κ] in
theorem replace_mask (m : MapM κ ν) (i : Nat) (value : ν) : (m.replace i value).mask = m.mask := rfl

omit [DecidableEq κ] in
theorem replace_control (m : MapM κ ν) (i : Nat) (value : ν) : (m.replace i value).control = m.control := rfl

omit [DecidableEq κ] in
/-- **Replacing keeps the invariants**: the control bytes and every slot's key stay. -/
theorem replace_inv {m : MapM κ ν} (inv : m.Inv) {start tag : κ → Nat} (probe : m.ProbeInv start tag) (i : Nat)
    (value : ν) : (m.replace i value).Inv ∧ (m.replace i value).ProbeInv start tag := by
  refine ⟨⟨inv.1, inv.2.1, inv.2.2.1, fun p hp hf => ?_⟩, fun p hp k v hf he => ?_⟩
  · have := inv.2.2.2 p hp hf
    simp only [replace]
    split
    · subst_vars; simpa using this
    · exact this
  · simp only [replace] at he
    by_cases hpi : p = i
    · rw [ite_eq_left hpi] at he
      subst hpi
      cases e : m.entries p with
      | none => rw [e] at he; cases he
      | some kv =>
        rw [e] at he
        simp only [Option.map_some, Option.some.injEq, Prod.mk.injEq] at he
        obtain ⟨rfl, rfl⟩ := he
        exact probe p hp kv.1 kv.2 hf e
    · rw [ite_eq_right hpi] at he
      exact probe p hp k v hf he

omit [DecidableEq κ] in
/-- **Replacing changes the key's value alone**: the table holds the key with `value`, every other key
as it did, and keeps keys unique. -/
theorem replace_rep {m : MapM κ ν} (u : m.Unique) {i : Nat} (hi : i < m.mask) (hf : (m.control i).isFull = true)
    {key : κ} {old : ν} (he : m.entries i = some (key, old)) (value : ν) :
    (∀ k w, (m.replace i value).Holds k w ↔ (k = key ∧ w = value) ∨ (k ≠ key ∧ m.Holds k w)) ∧
      (m.replace i value).Unique := by
  have ent : ∀ p, (m.replace i value).entries p = if p = i then some (key, value) else m.entries p := by
    intro p; simp only [replace, he, Option.map_some]
  refine ⟨fun k w => ⟨?_, ?_⟩, ?_⟩
  · rintro ⟨j, hj, fj, ej⟩
    rw [ent] at ej
    split at ej
    · cases ej; exact Or.inl ⟨rfl, rfl⟩
    · rename_i ne
      refine Or.inr ⟨fun e => ?_, j, hj, fj, ej⟩
      subst e
      exact ne (u j hj i hi k w old fj hf ej he)
  · rintro (⟨rfl, rfl⟩ | ⟨nk, j, hj, fj, ej⟩)
    · exact ⟨i, hi, hf, by rw [ent, ite_eq_left rfl]⟩
    · have ne : j ≠ i := fun e => by subst e; rw [he] at ej; cases ej; exact nk rfl
      exact ⟨j, hj, fj, by rw [ent, ite_eq_right ne]; exact ej⟩
  · intro a ha b hb k v w fa fb ea eb
    rw [ent] at ea eb
    have ea' : m.entries a = some (k, if a = i then old else v) := by
      split at ea
      · subst_vars; cases ea; simpa using he
      · rw [ite_eq_right (by assumption)]; exact ea
    have eb' : m.entries b = some (k, if b = i then old else w) := by
      split at eb
      · subst_vars; cases eb; simpa using he
      · rw [ite_eq_right (by assumption)]; exact eb
    exact u a ha b hb k _ _ fa fb ea' eb'

/-! ## `clear` -/

/-- Every slot empty, the sentinel after them, no entry: `fresh` storage of as many slots. The empty map,
whose group is shared, stays as it is. -/
def clear (m : MapM κ ν) : MapM κ ν := if m.mask = 0 then m else fresh m.mask

omit [DecidableEq κ] in
theorem clear_mask (m : MapM κ ν) : m.clear.mask = m.mask := by
  unfold clear; split <;> rfl

/-- **Clearing empties the table**: it holds nothing, counts no full slot, and every slot of storage of its
own empty; it keeps the invariants. -/
theorem clear_rep {m : MapM κ ν} (inv : m.Inv) {start tag : κ → Nat} (probe : m.ProbeInv start tag) :
    (∀ k w, ¬ m.clear.Holds k w) ∧ m.clear.Unique ∧ m.clear.fullCount = 0 ∧
      (m.mask ≠ 0 → m.clear.emptyCount = m.mask) ∧ m.clear.Inv ∧ m.clear.ProbeInv start tag := by
  by_cases h0 : m.mask = 0
  · have e : m.clear = m := by simp [clear, h0]
    rw [e]
    refine ⟨fun k w ⟨i, hi, _⟩ => by omega, fun i hi => by omega, by simp [fullCount, h0, countBelow],
      fun h => absurd h0 h, inv, probe⟩
    all_goals omega
  · have e : m.clear = fresh m.mask := by simp [clear, h0]
    rw [e]
    have full : ∀ i < m.mask, ((fresh (κ := κ) (ν := ν) m.mask).control i).isFull = false := fun i hi => by
      simp only [fresh]; rw [ite_eq_right (by omega)]; rfl
    have cnt : ∀ (p : Nat → Bool) n, (∀ i < n, p i = false) → countBelow p n = 0 := by
      intro p n h
      induction n with
      | zero => rfl
      | succ n ih => simp only [countBelow]; rw [ih fun i hi => h i (by omega), h n (by omega)]; rfl
    have cntT : ∀ (p : Nat → Bool) n, (∀ i < n, p i = true) → countBelow p n = n := by
      intro p n h
      induction n with
      | zero => rfl
      | succ n ih => simp only [countBelow]; rw [ih fun i hi => h i (by omega), h n (by omega)]; rfl
    obtain ⟨k, hk⟩ := inv.1
    have h7 : 7 ≤ m.mask := by
      rcases inv.2.2.1 with ⟨h, -⟩ | ⟨h, -⟩
      · omega
      · exact h
    have hk3 : 3 ≤ k := Nat.le_of_not_lt fun hlt => by
      have : 2 ^ k ≤ 2 ^ 2 := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 3 := ⟨k - 3, by omega⟩
    have hm : m.mask = 2 ^ (j + 3) - 1 := by omega
    have fi := fresh_inv (κ := κ) (ν := ν) j start tag
    rw [← hm] at fi
    have nh : ∀ k w, ¬ (fresh (κ := κ) (ν := ν) m.mask).Holds k w := fun k w ⟨i, hi, hf, _⟩ => by
      rw [full i hi] at hf; cases hf
    have un : (fresh (κ := κ) (ν := ν) m.mask).Unique := fun i hi _ _ _ _ _ fa _ _ _ => by
      rw [full i hi] at fa; cases fa
    have ec : (fresh (κ := κ) (ν := ν) m.mask).emptyCount = m.mask := cntT _ _ fun i (hi : i < m.mask) => by
      simp only [fresh]; rw [ite_eq_right (by omega)]; rfl
    exact ⟨nh, un, cnt _ _ full, fun _ => ec, fi.1, fi.2⟩

/-! ## `reserve`'s capacity -/

/-- `growthOf(capacity)`: the slots a table of `capacity` fills before it grows, one in eight left free. -/
def growthOf (c : Nat) : Nat := c - (c + 1) / 8

/-- `reserve`'s doubling loop from `c`, through `fuel` doublings: `c` while its growth falls short of
`count`, then `2c + 1`. -/
def capLoop (count : Nat) : Nat → Nat → Nat
  | 0, c => c
  | fuel + 1, c => if growthOf c < count then capLoop count fuel (2 * c + 1) else c

/-- The capacity `reserve(count)` rehashes into: the loop from `Group::width - 1`, 7, which ends within
61 doublings for every count the C++ takes (`reserveCap_rep`). -/
def reserveCap (count : Nat) : Nat := capLoop count 61 7

private theorem capLoop_spec (count : Nat) (hc : count < 2 ^ 63) :
    ∀ fuel j, j + fuel = 61 → (j = 0 ∨ growthOf (2 ^ (j + 2) - 1) < count) →
      ∃ i, capLoop count fuel (2 ^ (j + 3) - 1) + 1 = 2 ^ (i + 3) ∧ j ≤ i ∧ i ≤ 61 ∧
        count ≤ growthOf (2 ^ (i + 3) - 1) ∧ (i = 0 ∨ growthOf (2 ^ (i + 2) - 1) < count)
  | 0, j, hj, prev => by
    have : j = 61 := by omega
    subst this
    refine ⟨61, by show 2 ^ (61 + 3) - 1 + 1 = 2 ^ (61 + 3); have := Nat.two_pow_pos (61 + 3); omega, Nat.le_refl _, Nat.le_refl _, ?_, prev⟩
    unfold growthOf
    have e : 2 ^ (61 + 3) - 1 + 1 = 2 ^ 64 := by have := Nat.two_pow_pos 64; omega
    rw [e]
    have : 2 ^ 64 / 8 = 2 ^ 61 := by decide
    rw [this]
    have : (2 : Nat) ^ 64 = 2 ^ 61 * 8 := by decide
    have : (2 : Nat) ^ 63 = 2 ^ 61 * 4 := by decide
    omega
  | fuel + 1, j, hj, prev => by
    have hp : 0 < 2 ^ (j + 3) := Nat.two_pow_pos _
    simp only [capLoop]
    split
    · rename_i lt
      have e : 2 * (2 ^ (j + 3) - 1) + 1 = 2 ^ (j + 1 + 3) - 1 := by
        rw [show 2 ^ (j + 1 + 3) = 2 ^ (j + 3) * 2 by rw [← Nat.pow_succ]]; omega
      rw [e]
      obtain ⟨i, h1, h2, h3, h4, h5⟩ := capLoop_spec count hc fuel (j + 1) (by omega)
        (Or.inr (by rw [show j + 1 + 2 = j + 3 by omega]; exact lt))
      exact ⟨i, h1, by omega, h3, h4, h5⟩
    · rename_i ge
      exact ⟨j, by omega, Nat.le_refl _, by omega, by omega, prev⟩

/-- **`reserve`'s capacity has room for the count**: for a count the C++ takes, below `2^63`, it is
`2^(i+3) - 1` for some `i ≤ 61`, its growth reaches the count, and for `i > 0` the capacity half as large
falls short of it, so that the loop stops there. -/
theorem reserveCap_rep {count : Nat} (hc : count < 2 ^ 63) :
    ∃ i, reserveCap count + 1 = 2 ^ (i + 3) ∧ i ≤ 61 ∧ count ≤ growthOf (reserveCap count) ∧
      (i = 0 ∨ growthOf (2 ^ (i + 2) - 1) < count) := by
  obtain ⟨i, h1, -, h3, h4, h5⟩ := capLoop_spec count hc 61 0 rfl (Or.inl rfl)
  have e : reserveCap count = 2 ^ (i + 3) - 1 := by
    have := Nat.two_pow_pos (i + 3); unfold reserveCap; simp at h1; omega
  exact ⟨i, h1, h3, by rw [e]; exact h4, h5⟩

private theorem capLoop_big (count : Nat) (hc : 2 ^ 63 ≤ count) :
    ∀ fuel j, j + fuel = 61 → capLoop count fuel (2 ^ (j + 3) - 1) = 2 ^ 64 - 1
  | 0, j, hj => by have : j = 61 := by omega
                   subst this; rfl
  | fuel + 1, j, hj => by
    have hp : 2 ^ (j + 3) ≤ 2 ^ 63 := Nat.pow_le_pow_right (by decide) (by omega)
    have hp0 : 0 < 2 ^ (j + 3) := Nat.two_pow_pos _
    have lt : growthOf (2 ^ (j + 3) - 1) < count := by unfold growthOf; omega
    simp only [capLoop, ite_eq_left lt]
    have e : 2 * (2 ^ (j + 3) - 1) + 1 = 2 ^ (j + 1 + 3) - 1 := by
      rw [show 2 ^ (j + 1 + 3) = 2 ^ (j + 3) * 2 by rw [← Nat.pow_succ]]; omega
    rw [e]
    exact capLoop_big count hc fuel (j + 1) (by omega)

/-- Past `SIZE_MAX / 2`, where the C++ throws, the loop would run to the largest capacity, `2^64 - 1`. -/
theorem reserveCap_big {count : Nat} (hc : 2 ^ 63 ≤ count) : reserveCap count = 2 ^ 64 - 1 :=
  capLoop_big count hc 61 0 rfl

/-- One step of the loop, as the C++ runs it: at `c = 2^(j+3) - 1` with `capLoop` of the doublings left
the capacity, the capacity is `c` when its growth reaches the count, else the loop's from `2c + 1`. -/
theorem capLoop_step (count fuel c : Nat) :
    capLoop count (fuel + 1) c = if growthOf c < count then capLoop count fuel (2 * c + 1) else c := rfl

end TbcDs.MapM
