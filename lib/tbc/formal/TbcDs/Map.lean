import TbcCore.Soundness
import TbcDs.Triangular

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
`mask` and holds the key. `locate_ends` proves that it ends: in a map of `2^k` groups with an empty
slot, as `growthOf` keeps one in eight, the triangular strides reach a group holding it within
`2^k` loads (`tri_surj`), and the empty map's first group has empty slots. `locate` takes a fuel the
C++ loop does not have, and running out of it is a trap, so `locate_ends` says the loop never needs
more. That it finds a key the map holds is not proven: it rests on insertion placing a key before
the first empty slot of its probe sequence, and insertion is not modeled. The layout is after the
review's sketch of it.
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
  (∃ k, m.mask + 1 = 2 ^ k) ∧
  m.control m.mask = .sentinel ∧
    ((m.mask = 0 ∧ ∀ i < 8, 0 < i → m.control i = .empty) ∨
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

/-- `locate`, through `fuel` groups: the slot of the key, or `none` at a group with an empty slot.
Running out of fuel, which the C++ loop does not do, traps. -/
def locate (m : MapM κ ν) (key : κ) : Nat → Nat → Nat → Res (Option Nat)
  | 0, _, _ => .trap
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
  obtain ⟨-, hsent, hshape, hfull⟩ := inv
  refine ⟨by omega, fun hf => ?_⟩
  rcases hshape with ⟨h0, hnone⟩ | ⟨h7, hmirror⟩
  · by_cases z : offset + r = 0
    · rw [z, ← h0, hsent] at hf; cases hf
    · rw [hnone _ (by omega) (by omega)] at hf; cases hf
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
      m.locate key fuel offset stride ≠ .ub ∧
        ∀ i, m.locate key fuel offset stride = .ok (some i) → i < m.mask ∧ ∃ v, m.entries i = some (key, v) := by
  induction fuel with
  | zero => intro offset stride _; exact ⟨by simp [locate], fun _ h => by simp [locate] at h⟩
  | succ fuel ih =>
    intro offset stride ho
    obtain ⟨l, hl, hlspec⟩ := candidates_ok inv ho 8 (Nat.le_refl _)
    obtain ⟨found, hf, hfspec⟩ := firstWith_ok (m := m) (key := key) l hlspec
    simp only [locate, hl, hf, Res.ok_bind]
    cases found with
    | some i => exact ⟨by simp, fun j h => by simp at h; subst h; exact hfspec i rfl⟩
    | none =>
      obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho 8 (Nat.le_refl _)
      simp only [hb, Res.ok_bind]
      cases b with
      | true => exact ⟨by simp, fun _ h => by simp at h⟩
      | false =>
        simp only [Bool.false_eq_true, if_false]
        exact ih _ _ (Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _)))

theorem hasEmpty_true {m : MapM κ ν} {offset : Nat} (ho : offset ≤ m.mask) :
    ∀ n ≤ 8, ∀ r < n, m.control (offset + r) = .empty → m.hasEmpty offset n = .ok true := by
  intro n
  induction n with
  | zero => intro _ r hr; omega
  | succ n ih =>
    intro hn r hr he
    obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho n (by omega)
    simp only [hasEmpty, controlAt_ok (show offset + n < m.mask + 8 by omega), Res.ok_bind]
    by_cases e : r = n
    · subst e; rw [hb, he]; rfl
    · rw [ih (by omega) r (by omega) he]; simp

/-- From the `i`-th group of the probe of `p0`, a lookup reaches the `(i + d)`-th within `d + 1`
loads, and ends there when that group has an empty slot. -/
theorem locate_reaches {m : MapM κ ν} (inv : m.Inv) (key : κ) (p0 j : Nat)
    (hj : m.hasEmpty ((p0 + 8 * tri j) % (m.mask + 1)) 8 = .ok true) :
    ∀ d i fuel, i + d = j → d < fuel →
      m.locate key fuel ((p0 + 8 * tri i) % (m.mask + 1)) (8 * i) ≠ .trap := by
  intro d
  induction d with
  | zero =>
    intro i fuel hi hf
    obtain ⟨fuel, rfl⟩ : ∃ f, fuel = f + 1 := ⟨fuel - 1, by omega⟩
    have ho : (p0 + 8 * tri i) % (m.mask + 1) ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
    obtain ⟨l, hl, hlspec⟩ := candidates_ok inv ho 8 (Nat.le_refl _)
    obtain ⟨found, hfd, -⟩ := firstWith_ok (m := m) (key := key) l hlspec
    simp only [locate, hl, hfd, Res.ok_bind]
    cases found with
    | some _ => simp
    | none =>
      rw [show i = j by omega, hj]
      simp
  | succ d ih =>
    intro i fuel hi hf
    obtain ⟨fuel, rfl⟩ : ∃ f, fuel = f + 1 := ⟨fuel - 1, by omega⟩
    have ho : (p0 + 8 * tri i) % (m.mask + 1) ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
    obtain ⟨l, hl, hlspec⟩ := candidates_ok inv ho 8 (Nat.le_refl _)
    obtain ⟨found, hfd, -⟩ := firstWith_ok (m := m) (key := key) l hlspec
    simp only [locate, hl, hfd, Res.ok_bind]
    cases found with
    | some _ => simp
    | none =>
      obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho 8 (Nat.le_refl _)
      simp only [hb, Res.ok_bind]
      cases b with
      | true => simp
      | false =>
        simp only [Bool.false_eq_true, if_false]
        have next : ((p0 + 8 * tri i) % (m.mask + 1) + 8 * i + 8) % (m.mask + 1) = (p0 + 8 * tri (i + 1)) % (m.mask + 1) := by
          rw [Nat.add_assoc, Nat.mod_add_mod]
          congr 1
          simp only [tri]
          omega
        rw [next, show 8 * i + 8 = 8 * (i + 1) by omega]
        exact ih (i + 1) fuel (by omega) (by omega)

/-- **`locate` ends.** In a map of `2^k` groups of 8 that keeps an empty slot, a lookup from any
masked offset ends within `2^k` loads: at the key or at a group with an empty slot. -/
theorem locate_ends {m : MapM κ ν} (inv : m.Inv) {k : Nat} (hk : m.mask + 1 = 2 ^ (k + 3)) {e : Nat}
    (he : e < m.mask) (hemp : m.control e = .empty) (key : κ) {p0 : Nat} (hp : p0 ≤ m.mask) :
    m.locate key (2 ^ k) p0 0 ≠ .trap := by
  have hinv := inv
  obtain ⟨-, -, hshape, -⟩ := inv
  have hM : m.mask + 1 = 8 * 2 ^ k := by rw [hk, Nat.pow_add, Nat.mul_comm]
  have h7 : 7 ≤ m.mask := by have := Nat.two_pow_pos k; omega
  have hmirror : ∀ i < 7, m.control (m.mask + 1 + i) = m.control i := by
    rcases hshape with ⟨h0, -⟩ | ⟨-, hm⟩
    · omega
    · exact hm
  -- The group that holds `e`: `e` lies `d` slots past `p0`, `d = 8 q + s`.
  generalize hd : (e + (m.mask + 1) - p0) % (m.mask + 1) = d
  have hdM : d < m.mask + 1 := by rw [← hd]; exact Nat.mod_lt _ (Nat.succ_pos _)
  obtain ⟨j, hj, hq⟩ := tri_surj k (d / 8) (by omega)
  generalize ho : (p0 + 8 * tri j) % (m.mask + 1) = o
  have hoM : o < m.mask + 1 := by rw [← ho]; exact Nat.mod_lt _ (Nat.succ_pos _)
  have hs : (o + d % 8) % (m.mask + 1) = e := by
    have h8 : (8 * tri j) % (m.mask + 1) = 8 * (d / 8) := by rw [hM, Nat.mul_mod_mul_left, hq]
    have hsplit : 8 * (d / 8) + d % 8 = d := Nat.div_add_mod d 8
    rw [← ho, Nat.mod_add_mod, show p0 + 8 * tri j + d % 8 = p0 + d % 8 + 8 * tri j by omega, ← Nat.add_mod_mod, h8,
      show p0 + d % 8 + 8 * (d / 8) = p0 + d by omega, ← hd, Nat.add_mod_mod,
      show p0 + (e + (m.mask + 1) - p0) = e + (m.mask + 1) by omega, Nat.add_mod_right, Nat.mod_eq_of_lt (by omega)]
  have hempty : m.control (o + d % 8) = .empty := by
    by_cases lt : o + d % 8 < m.mask + 1
    · rw [Nat.mod_eq_of_lt lt] at hs; rw [hs]; exact hemp
    · have hw : (o + d % 8) % (m.mask + 1) = o + d % 8 - (m.mask + 1) := by
        rw [Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega)]
      rw [hw] at hs
      rw [show o + d % 8 = m.mask + 1 + e by omega, hmirror e (by omega)]
      exact hemp
  have hgroup : m.hasEmpty o 8 = .ok true := hasEmpty_true (by omega) 8 (Nat.le_refl _) (d % 8) (by omega) hempty
  rw [← ho] at hgroup
  have := locate_reaches hinv key p0 j hgroup j 0 (2 ^ k) (by omega) hj
  have hp0 : p0 < m.mask + 1 := by omega
  rwa [show (p0 + 8 * tri 0) % (m.mask + 1) = p0 by simp only [tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt hp0] at this

/-- The empty map ends at its first group, whose slots after the sentinel are empty. -/
theorem locate_ends_empty {m : MapM κ ν} (inv : m.Inv) (h0 : m.mask = 0) (key : κ) :
    m.locate key 1 0 0 ≠ .trap := by
  have hinv := inv
  obtain ⟨-, -, hshape, -⟩ := inv
  have hnone : ∀ i < 8, 0 < i → m.control i = .empty := by
    rcases hshape with ⟨-, h⟩ | ⟨h7, -⟩
    · exact h
    · omega
  have hgroup : m.hasEmpty 0 8 = .ok true :=
    hasEmpty_true (by omega) 8 (Nat.le_refl _) 1 (by omega) (by rw [Nat.zero_add]; exact hnone 1 (by omega) (by omega))
  have := locate_reaches hinv key 0 0 (by rw [h0]; simpa [tri] using hgroup) 0 0 1 (by omega) (by omega)
  simpa [tri, h0] using this

end MapM

end TbcDs
