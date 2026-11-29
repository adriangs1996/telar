import TbcCore.Soundness

/-!
# `ds::Map`'s lookups are in bounds

`ds::Map` (lib/base/ds/ds.cppm) is a Swiss table of `mask` slots, `mask` one less than a power of two,
or 0 for the shared empty group. It keeps `mask + 8` control bytes: one per slot, empty, removed or
full with seven bits of its key's hash; the sentinel at `mask`; and 7 copies of the first slots'
after it, so that a group of 8 loaded at any slot is in the block. It keeps `mask` entries.
`locate` loads the group at the hash's slot, compares the key of the slots `match` reports, stops at
a group with an empty slot, and moves on by a growing stride, masked to `mask + 1`.

The model keeps the control bytes and the entries, an entry constructed or not. Loading a control
byte past `mask + 8`, or reading the key of a slot below `mask` whose entry is not constructed, or of
one at or past `mask`, is undefined. `Inv` says that the sentinel is at `mask`, that the empty map's
group has no full slot and any other map's copies repeat its first slots, and that a full slot has
its entry constructed.

`match` reports full slots whose bits look like the hash's, and may report a few whose bits do not:
the model compares the key of every full slot of the group, which covers what `match` reports, so
`locate_safe` holds of it whatever slots it picks among them. That `match` reports only full slots,
and that `matchEmpty` finds the empty ones, is trusted.

`locate_safe` proves that, from a map where `Inv` holds and an offset masked as the hash is, `locate`
reaches no undefined behavior however many groups it loads, and that a slot it returns is below
`mask` and holds the key. That a lookup ends, at a group with an empty slot, and that it finds a key
the map holds, are not proven: they rest on the stride visiting every group. The layout is after
the review's sketch of it.
-/

namespace TbcDs

open TbcCore

inductive Ctrl where
  | empty
  | removed
  | sentinel
  | full (bits : Nat)
  deriving DecidableEq, Repr

def Ctrl.isFull : Ctrl → Bool
  | .full _ => true
  | _ => false

structure MapM (κ ν : Type) where
  mask : Nat
  control : Nat → Ctrl
  entries : Nat → Option (κ × ν)

namespace MapM

variable {κ ν : Type} [DecidableEq κ]

def Inv (m : MapM κ ν) : Prop :=
  m.control m.mask = .sentinel ∧
    ((m.mask = 0 ∧ ∀ i < 8, (m.control i).isFull = false) ∨
      (7 ≤ m.mask ∧ ∀ i < 7, m.control (m.mask + 1 + i) = m.control i)) ∧
    ∀ i < m.mask, (m.control i).isFull = true → (m.entries i).isSome

/-- A control byte of the block, which has `mask + 8` of them. -/
def controlAt (m : MapM κ ν) (i : Nat) : Res Ctrl :=
  if i < m.mask + 8 then .ok (m.control i) else .ub

/-- The key of a slot's entry: a slot below `mask` whose entry is constructed. -/
def keyAt (m : MapM κ ν) (i : Nat) : Res κ :=
  if i < m.mask then
    match m.entries i with
    | some (k, _) => .ok k
    | none => .ub
  else .ub

/-- The full slots of the group at `offset`, each masked to the slots: every slot `match` may report. -/
def candidates (m : MapM κ ν) (offset : Nat) : Nat → Res (List Nat)
  | 0 => .ok []
  | n + 1 => do
    let c ← m.controlAt (offset + (8 - (n + 1)))
    let rest ← m.candidates offset n
    pure (if c.isFull then ((offset + (8 - (n + 1))) % (m.mask + 1)) :: rest else rest)

/-- Whether the group at `offset` has an empty slot, as `matchEmpty` says. -/
def hasEmpty (m : MapM κ ν) (offset : Nat) : Nat → Res Bool
  | 0 => .ok false
  | n + 1 => do
    let c ← m.controlAt (offset + n)
    let rest ← m.hasEmpty offset n
    pure (c == .empty || rest)

/-- The first of `slots` whose key is `key`. -/
def firstWith (m : MapM κ ν) (key : κ) : List Nat → Res (Option Nat)
  | [] => .ok none
  | i :: rest => do
    let k ← m.keyAt i
    if k = key then pure (some i) else m.firstWith key rest

/-- `locate`, through `fuel` groups: the slot of the key, `none` at a group with an empty slot, and
`none` too when the fuel runs out, which the C++ loop does not do. -/
def locate (m : MapM κ ν) (key : κ) : Nat → Nat → Nat → Res (Option Nat)
  | 0, _, _ => .ok none
  | fuel + 1, offset, stride => do
    let slots ← m.candidates offset 8
    let found ← m.firstWith key slots
    match found with
    | some i => pure (some i)
    | none =>
      let empty ← m.hasEmpty offset 8
      if empty then pure none
      else m.locate key fuel ((offset + stride + 8) % (m.mask + 1)) (stride + 8)

theorem controlAt_ok {m : MapM κ ν} {i : Nat} (h : i < m.mask + 8) : m.controlAt i = .ok (m.control i) := by
  simp [controlAt, h]

/-- Every slot of a group loaded at a masked offset is in the block, and a full one masks to a slot
below `mask` whose entry is constructed: the copies after the sentinel are the first slots'. -/
theorem reported_in_bounds {m : MapM κ ν} (inv : m.Inv) {offset r : Nat} (ho : offset ≤ m.mask) (hr : r < 8) :
    offset + r < m.mask + 8 ∧
      ((m.control (offset + r)).isFull = true →
        (offset + r) % (m.mask + 1) < m.mask ∧ (m.entries ((offset + r) % (m.mask + 1))).isSome) := by
  obtain ⟨hsent, hshape, hfull⟩ := inv
  refine ⟨by omega, fun hf => ?_⟩
  rcases hshape with ⟨h0, hnone⟩ | ⟨h7, hmirror⟩
  · have : offset + r < 8 := by omega
    rw [hnone _ this] at hf; cases hf
  · by_cases lt : offset + r < m.mask
    · rw [Nat.mod_eq_of_lt (by omega)]
      exact ⟨lt, hfull _ lt hf⟩
    · by_cases eq : offset + r = m.mask
      · rw [eq, hsent] at hf; cases hf
      · have hi : offset + r - (m.mask + 1) < 7 := by omega
        have hp : offset + r = m.mask + 1 + (offset + r - (m.mask + 1)) := by omega
        have hmod : (offset + r) % (m.mask + 1) = offset + r - (m.mask + 1) := by
          rw [hp, Nat.add_mod_left, Nat.mod_eq_of_lt (by omega)]; omega
        rw [hp, hmirror _ hi] at hf
        rw [hmod]
        exact ⟨by omega, hfull _ (by omega) hf⟩

theorem candidates_ok {m : MapM κ ν} (inv : m.Inv) {offset : Nat} (ho : offset ≤ m.mask) (n : Nat) (hn : n ≤ 8) :
    ∃ l, m.candidates offset n = .ok l ∧ ∀ i ∈ l, i < m.mask ∧ (m.entries i).isSome := by
  induction n with
  | zero => exact ⟨[], rfl, fun _ h => by cases h⟩
  | succ n ih =>
    obtain ⟨rest, he, hrest⟩ := ih (by omega)
    obtain ⟨hin, hfull⟩ := reported_in_bounds inv ho (r := 8 - (n + 1)) (by omega)
    simp only [candidates, controlAt_ok hin, Res.ok_bind, he]
    by_cases c : (m.control (offset + (8 - (n + 1)))).isFull = true
    · refine ⟨_, rfl, fun i hi => ?_⟩
      rw [if_pos c] at hi
      rcases List.mem_cons.mp hi with e | e
      · subst e; exact hfull c
      · exact hrest i e
    · refine ⟨_, rfl, fun i hi => ?_⟩
      rw [if_neg c] at hi
      exact hrest i hi

theorem hasEmpty_ok {m : MapM κ ν} {offset : Nat} (ho : offset ≤ m.mask) (n : Nat) (hn : n ≤ 8) :
    ∃ b, m.hasEmpty offset n = .ok b := by
  induction n with
  | zero => exact ⟨false, rfl⟩
  | succ n ih =>
    obtain ⟨b, he⟩ := ih (by omega)
    simp only [hasEmpty, controlAt_ok (show offset + n < m.mask + 8 by omega), Res.ok_bind, he]
    exact ⟨_, rfl⟩

theorem firstWith_ok {m : MapM κ ν} {key : κ} (l : List Nat) (hl : ∀ i ∈ l, i < m.mask ∧ (m.entries i).isSome) :
    ∃ r, m.firstWith key l = .ok r ∧ ∀ i, r = some i → i < m.mask ∧ ∃ v, m.entries i = some (key, v) := by
  induction l with
  | nil => exact ⟨none, rfl, fun _ h => by cases h⟩
  | cons i rest ih =>
    obtain ⟨hi, hsome⟩ := hl i (List.mem_cons_self ..)
    obtain ⟨r, he, hr⟩ := ih (fun j hj => hl j (List.mem_cons_of_mem _ hj))
    obtain ⟨⟨k, v⟩, hkv⟩ := Option.isSome_iff_exists.mp hsome
    simp only [firstWith, keyAt, if_pos hi, hkv, Res.ok_bind]
    by_cases e : k = key
    · rw [if_pos e]
      exact ⟨_, rfl, fun j hj => by cases hj; exact ⟨hi, v, by rw [hkv, e]⟩⟩
    · rw [if_neg e]
      exact ⟨r, he, hr⟩

/-- **`locate` is in bounds.** From a map where `Inv` holds and an offset masked as the hash is,
`locate` reaches no undefined behavior through any number of groups, and a slot it returns is below
`mask` and holds the key. -/
theorem locate_safe {m : MapM κ ν} (inv : m.Inv) (key : κ) (fuel : Nat) :
    ∀ offset stride, offset ≤ m.mask →
      ∃ r, m.locate key fuel offset stride = .ok r ∧ ∀ i, r = some i → i < m.mask ∧ ∃ v, m.entries i = some (key, v) := by
  induction fuel with
  | zero => intro offset stride _; exact ⟨none, rfl, fun _ h => by cases h⟩
  | succ fuel ih =>
    intro offset stride ho
    obtain ⟨l, hl, hlspec⟩ := candidates_ok inv ho 8 (Nat.le_refl _)
    obtain ⟨found, hf, hfspec⟩ := firstWith_ok (m := m) (key := key) l hlspec
    simp only [locate, hl, hf, Res.ok_bind]
    cases found with
    | some i => exact ⟨some i, rfl, hfspec⟩
    | none =>
      obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho 8 (Nat.le_refl _)
      simp only [hb, Res.ok_bind]
      cases b with
      | true => exact ⟨none, rfl, fun _ h => by cases h⟩
      | false =>
        simp only [Bool.false_eq_true, if_false]
        exact ih _ _ (Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _)))

end MapM

end TbcDs
