import TbcCore.Soundness

/-!
# `ds::Map`'s lookups are in bounds

`ds::Map` (lib/base/ds/ds.cppm) is a Swiss table: `cap` slots, each with a control byte that is empty,
removed, or full with seven bits of its key's hash, and `cap + 8` control bytes, the last 8 a mirror
of the first so that a group of 8 loaded at any slot is in the block. `locate` loads the group at
the hash's slot, compares the key of every full slot whose bits match, stops at a group with an empty
slot, and moves on by a growing stride, masked to the slots; the capacity is a power of two, so the
mask is the model's remainder.

The model keeps the control bytes and the entries, an entry constructed or not. Loading control bytes
past `cap + 8`, or reading the key of a slot whose entry is not constructed, is undefined. `Inv`
says that the capacity is a positive multiple of 8, that the mirror repeats the first 8 control
bytes, and that a full control byte has its entry constructed.

`locate_safe` proves that, from a map where `Inv` holds, `locate` reaches no undefined behavior
however many groups it loads, and that an index it returns is a slot below the capacity whose entry
holds the key. That a lookup of a missing key ends, at a group with an empty slot, is not proven
here: it rests on the stride visiting every group, which needs the triangular numbers to be a
permutation modulo a power of two. Trusted: that the group's bit operations (`match`, `matchEmpty`,
`first`) find the slots the model checks one by one.
-/

namespace TbcDs

open TbcCore

inductive Ctrl where
  | empty
  | removed
  | full (bits : Nat)
  deriving DecidableEq, Repr

structure MapM (κ ν : Type) where
  cap : Nat
  control : Nat → Ctrl
  entries : Nat → Option (κ × ν)

namespace MapM

variable {κ ν : Type} [DecidableEq κ]

def Inv (m : MapM κ ν) : Prop :=
  0 < m.cap ∧ m.cap % 8 = 0 ∧ (∀ i < 8, m.control (m.cap + i) = m.control i) ∧
    ∀ i < m.cap, ∀ bits, m.control i = .full bits → (m.entries i).isSome

/-- A control byte of the block, which has `cap + 8` of them. -/
def controlAt (m : MapM κ ν) (i : Nat) : Res Ctrl :=
  if i < m.cap + 8 then .ok (m.control i) else .ub

/-- The key of a slot's entry, which must be constructed. -/
def keyAt (m : MapM κ ν) (i : Nat) : Res κ :=
  if i < m.cap then
    match m.entries i with
    | some (k, _) => .ok k
    | none => .ub
  else .ub

/-- The slots `[offset, offset + 8)` whose control byte holds `bits`, in order, as `match` finds them;
each is masked to the slots. -/
def matching (m : MapM κ ν) (offset bits : Nat) : Nat → Res (List Nat)
  | 0 => .ok []
  | n + 1 => do
    let c ← m.controlAt (offset + (8 - (n + 1)))
    let rest ← m.matching offset bits n
    pure (if c = .full bits then ((offset + (8 - (n + 1))) % m.cap) :: rest else rest)

/-- Whether the group at `offset` has an empty slot, as `matchEmpty` says. -/
def hasEmpty (m : MapM κ ν) (offset : Nat) : Nat → Res Bool
  | 0 => .ok false
  | n + 1 => do
    let c ← m.controlAt (offset + n)
    let rest ← m.hasEmpty offset n
    pure (c == .empty || rest)

/-- The first of `candidates` whose key is `key`. -/
def firstWith (m : MapM κ ν) (key : κ) : List Nat → Res (Option Nat)
  | [] => .ok none
  | i :: rest => do
    let k ← m.keyAt i
    if k = key then pure (some i) else m.firstWith key rest

/-- `locate`, through `fuel` groups: the slot of the key, `none` at a group with an empty slot, and
`none` too when the fuel runs out, which the C++ loop does not do. -/
def locate (m : MapM κ ν) (key : κ) (bits : Nat) : Nat → Nat → Nat → Res (Option Nat)
  | 0, _, _ => .ok none
  | fuel + 1, offset, stride => do
    let candidates ← m.matching offset bits 8
    let found ← m.firstWith key candidates
    match found with
    | some i => pure (some i)
    | none =>
      let empty ← m.hasEmpty offset 8
      if empty then pure none
      else m.locate key bits fuel ((offset + stride + 8) % m.cap) (stride + 8)

theorem controlAt_ok {m : MapM κ ν} {i : Nat} (h : i < m.cap + 8) : m.controlAt i = .ok (m.control i) := by
  simp [controlAt, h]

/-- The control byte at a slot of a group read through the mirror is the slot's. -/
theorem control_mirror {m : MapM κ ν} (inv : m.Inv) {i : Nat} (h : i < m.cap + 8) :
    m.control i = m.control (i % m.cap) := by
  obtain ⟨hpos, h8, hmirror, -⟩ := inv
  by_cases lt : i < m.cap
  · rw [Nat.mod_eq_of_lt lt]
  · have hge : m.cap ≤ i := by omega
    have hr : i - m.cap < 8 := by omega
    have hcap8 : 8 ≤ m.cap := by omega
    rw [show i = m.cap + (i - m.cap) by omega, hmirror _ hr]
    rw [show (m.cap + (i - m.cap)) % m.cap = i - m.cap by
      rw [Nat.add_mod_left]; exact Nat.mod_eq_of_lt (by omega)]

theorem matching_ok {m : MapM κ ν} (inv : m.Inv) {offset bits : Nat} (ho : offset < m.cap) (n : Nat) (hn : n ≤ 8) :
    ∃ l, m.matching offset bits n = .ok l ∧ ∀ i ∈ l, i < m.cap ∧ m.control i = .full bits := by
  induction n with
  | zero => exact ⟨[], rfl, fun _ h => by cases h⟩
  | succ n ih =>
    obtain ⟨rest, he, hrest⟩ := ih (by omega)
    have hpos : 0 < m.cap := inv.1
    have hin : offset + (8 - (n + 1)) < m.cap + 8 := by omega
    simp only [matching, controlAt_ok hin, Res.ok_bind, he]
    by_cases c : m.control (offset + (8 - (n + 1))) = .full bits
    · refine ⟨_, rfl, fun i hi => ?_⟩
      rw [if_pos c] at hi
      rcases List.mem_cons.mp hi with e | e
      · subst e
        refine ⟨Nat.mod_lt _ hpos, ?_⟩
        rw [← control_mirror inv hin]; exact c
      · exact hrest i e
    · refine ⟨_, rfl, fun i hi => ?_⟩
      rw [if_neg c] at hi
      exact hrest i hi

theorem hasEmpty_ok {m : MapM κ ν} {offset : Nat} (ho : offset < m.cap) (n : Nat) (hn : n ≤ 8) :
    ∃ b, m.hasEmpty offset n = .ok b := by
  induction n with
  | zero => exact ⟨false, rfl⟩
  | succ n ih =>
    obtain ⟨b, he⟩ := ih (by omega)
    simp only [hasEmpty, controlAt_ok (show offset + n < m.cap + 8 by omega), Res.ok_bind, he]
    exact ⟨_, rfl⟩

theorem firstWith_ok {m : MapM κ ν} (inv : m.Inv) {key : κ} {bits : Nat} (l : List Nat)
    (hl : ∀ i ∈ l, i < m.cap ∧ m.control i = .full bits) :
    ∃ r, m.firstWith key l = .ok r ∧ ∀ i, r = some i → i < m.cap ∧ ∃ v, m.entries i = some (key, v) := by
  induction l with
  | nil => exact ⟨none, rfl, fun _ h => by cases h⟩
  | cons i rest ih =>
    obtain ⟨hi, hc⟩ := hl i (List.mem_cons_self ..)
    obtain ⟨r, he, hr⟩ := ih (fun j hj => hl j (List.mem_cons_of_mem _ hj))
    have hsome := inv.2.2.2 i hi bits hc
    obtain ⟨⟨k, v⟩, hkv⟩ := Option.isSome_iff_exists.mp hsome
    simp only [firstWith, keyAt, if_pos hi, hkv, Res.ok_bind]
    by_cases e : k = key
    · rw [if_pos e]
      exact ⟨_, rfl, fun j hj => by cases hj; exact ⟨hi, v, by rw [hkv, e]⟩⟩
    · rw [if_neg e]
      exact ⟨r, he, hr⟩

/-- **`locate` is in bounds.** From a map where `Inv` holds and an offset below the capacity, as the
masked hash is, `locate` reaches no undefined behavior through any number of groups, and a slot it
returns is below the capacity and holds the key. -/
theorem locate_safe {m : MapM κ ν} (inv : m.Inv) (key : κ) (bits : Nat) (fuel : Nat) :
    ∀ offset stride, offset < m.cap →
      ∃ r, m.locate key bits fuel offset stride = .ok r ∧ ∀ i, r = some i → i < m.cap ∧ ∃ v, m.entries i = some (key, v) := by
  induction fuel with
  | zero => intro offset stride _; exact ⟨none, rfl, fun _ h => by cases h⟩
  | succ fuel ih =>
    intro offset stride ho
    obtain ⟨l, hl, hlspec⟩ := matching_ok inv ho 8 (Nat.le_refl _) (bits := bits)
    obtain ⟨found, hf, hfspec⟩ := firstWith_ok inv (key := key) l hlspec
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
        exact ih _ _ (Nat.mod_lt _ inv.1)

end MapM

end TbcDs
