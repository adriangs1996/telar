import TbcCore.Soundness
import TbcDs.Triangular

/-!
# `ds::Map`'s lookups, insertions and removals

`ds::Map` (lib/base/ds/ds.cppm) is a Swiss table of `mask` slots, `mask` one less than a power of two,
or 0 for the shared empty group. It keeps `mask + 8` control bytes: one per slot, empty, removed or
full with seven bits of its key's hash; the sentinel at `mask`; and 7 copies of the first slots'
after it, so that a group of 8 loaded at any slot is in the block. It keeps `mask` entries.
`locate` loads the group at the hash's slot, compares the key of the slots `match` reports for the
key's byte, stops at a group with an empty slot, and moves on by a growing stride, masked to
`mask + 1`.

The model keeps the control bytes and the entries, an entry constructed or not. Loading a control
byte past `mask + 8`, or reading the key of a slot below `mask` whose entry is not constructed, or of
one at or past `mask`, is undefined. `Inv` says that the slots and sentinel are a power of two, that
the sentinel is at `mask`, that the empty map's group has empty slots after its sentinel and any
other map's copies repeat its first slots, and that a full slot has its entry constructed.

What is proven:
- `locate_safe`: from a map where `Inv` holds, a lookup reaches no undefined behavior however many
  groups it loads, and a slot it returns is below `mask` and holds the key. `match` reports every
  full byte equal to the key's and may report other full ones, which the model leaves to an
  arbitrary `extra`.
- `locate_ends`: in a map of `2^k` groups with an empty slot, the triangular strides reach a group
  holding it within `2^k` loads (`tri_surj`, `probe_reaches_empty`), and the empty map's first group
  has empty slots. `locate` takes a fuel the C++ loop does not have; running out of it traps.
- `locate_finds`: under `ProbeInv`, which says that every full slot keeps its key's byte and lies in
  a group of its key's probe that only groups with no empty slot precede, a lookup finds every key
  the map holds.
- `add_inv` and `erase_inv`: insertion into the first free slot of the key's probe, under the key's
  byte, and removal, which empties a slot only where every group holding it holds another empty
  slot, keep `Inv` and `ProbeInv`; `firstFree_some`: insertion finds a slot while one is empty;
  `fresh_inv`: both hold of fresh storage.
- `Holds`, `Unique`, `fullCount`, `emptyCount`: the map the table holds, keys unique, and the counts
  `size_` and `growth_left_` track; `add_holds` and `erase_holds` change it by the key alone, and
  `set_fullCount`, `set_emptyCount` count what a write changes.

Trusted by this model, and discharged for `ds::Map<int, int, SystemAllocator, KeyBits>` by the proofs
of its lowered C++ (`TbcHeap/Map*.lean`):
- that `match` reports every full slot whose byte is the key's, and only full slots; that
  `matchEmpty` and `matchEmptyOrRemoved` find what they name (`TbcHeap/MapBits.lean`: `matchW_wordOf`,
  `matchEmptyW_wordOf`, `matchFreeW_wordOf`, over the word `Group::load` reads, and the triples of the
  lowered `Group` functions);
- that the C++'s removal test, `lastFromEnd(before) + first(after) < width`, gives `EraseEmpties`
  (`TbcHeap/MapUpdate.lean`, `erase_correct`);
- that the hash is a function of the key (`KeyBits`, `hashOf_correct`);
- that `growth_left_` keeps an empty slot: `MapAt` keeps `growth + 1 ≤ emptyCount`, which insertion,
  removal and growth re-establish;
- that growth rebuilds by inserting every key into fresh storage as `add` does (`TbcHeap/MapGrow.lean`).
The model itself still takes them as hypotheses: `locate_ends` takes an empty slot, `erase_inv` the
removal test as `EraseEmpties`, `reports` an arbitrary `extra`.

Not modeled: undefined behavior of the writes, as `set`, `add` and `erase` are total functions (an
erase of a slot that is not full, or a construction over a live entry, is not seen; the C++ proofs see
them). `NoSentinel`, no slot below `mask` holding the sentinel's byte, which `fresh`, `set`, `add` and
`erase` keep, is here for `MapAt` to carry; the iterator is modeled in `MapIter.lean`, `clear`, `replace`
and `reserve`'s capacity in `MapRest.lean`, the copy in `MapClone.lean`, the move assignment in
`MapMove.lean`.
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

/-- No slot below `mask` holds the sentinel's byte, the only byte at which iteration stops besides a
full slot's. -/
def NoSentinel (m : MapM κ ν) : Prop := ∀ i < m.mask, m.control i ≠ .sentinel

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

/-- Whether `match` reports a group's byte `c`, at rank `r` of the group at `offset`, for a key whose
byte is `bits`: a full byte equal to it, and any other full byte `extra` picks, as the word
comparison may report a few whose bits differ. -/
def reports (bits : Nat) (extra : Nat → Nat → Bool) (offset r : Nat) (c : Ctrl) : Bool :=
  c.isFull && (c == .full bits || extra offset r)

theorem reports_full {bits : Nat} {extra : Nat → Nat → Bool} {offset r : Nat} {c : Ctrl}
    (h : reports bits extra offset r c = true) : c.isFull = true := by
  simp only [reports, Bool.and_eq_true] at h; exact h.1

/-- The slots `match` reports in the group at `offset`, each masked to the slots. -/
def candidates (m : MapM κ ν) (bits : Nat) (extra : Nat → Nat → Bool) (offset : Nat) : Nat → Res (List Nat)
  | 0 => .ok []
  | n + 1 => do
    let c ← m.controlAt (offset + (8 - (n + 1)))
    let rest ← m.candidates bits extra offset n
    pure (if reports bits extra offset (8 - (n + 1)) c then ((offset + (8 - (n + 1))) % (m.mask + 1)) :: rest else rest)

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
def locate (m : MapM κ ν) (bits : Nat) (extra : Nat → Nat → Bool) (key : κ) : Nat → Nat → Nat → Res (Option Nat)
  | 0, _, _ => .trap
  | fuel + 1, offset, stride => do
    let slots ← m.candidates bits extra offset 8
    let found ← m.firstWith key slots
    match found with
    | some i => pure (some i)
    | none =>
      let empty ← m.hasEmpty offset 8
      if empty then pure none
      else m.locate bits extra key fuel ((offset + stride + 8) % (m.mask + 1)) (stride + 8)

variable {bits : Nat} {extra : Nat → Nat → Bool}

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
    ∃ l, m.candidates bits extra offset n = .ok l ∧ ∀ i ∈ l, i < m.mask ∧ (m.entries i).isSome := by
  induction n with
  | zero => exact ⟨[], rfl, fun _ h => by cases h⟩
  | succ n ih =>
    obtain ⟨rest, he, hrest⟩ := ih (by omega)
    obtain ⟨hin, hfull⟩ := reported_in_bounds inv ho (r := 8 - (n + 1)) (by omega)
    simp only [candidates, controlAt_ok hin, Res.ok_bind, he]
    by_cases c : reports bits extra offset (8 - (n + 1)) (m.control (offset + (8 - (n + 1)))) = true
    · refine ⟨_, rfl, fun i hi => ?_⟩
      rw [if_pos c] at hi
      rcases List.mem_cons.mp hi with e | e
      · subst e; exact hfull (reports_full c)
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
      m.locate bits extra key fuel offset stride ≠ .ub ∧
        ∀ i, m.locate bits extra key fuel offset stride = .ok (some i) → i < m.mask ∧ ∃ v, m.entries i = some (key, v) := by
  induction fuel with
  | zero => intro offset stride _; exact ⟨by simp [locate], fun _ h => by simp [locate] at h⟩
  | succ fuel ih =>
    intro offset stride ho
    obtain ⟨l, hl, hlspec⟩ := candidates_ok (bits := bits) (extra := extra) inv ho 8 (Nat.le_refl _)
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
      m.locate bits extra key fuel ((p0 + 8 * tri i) % (m.mask + 1)) (8 * i) ≠ .trap := by
  intro d
  induction d with
  | zero =>
    intro i fuel hi hf
    obtain ⟨fuel, rfl⟩ : ∃ f, fuel = f + 1 := ⟨fuel - 1, by omega⟩
    have ho : (p0 + 8 * tri i) % (m.mask + 1) ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
    obtain ⟨l, hl, hlspec⟩ := candidates_ok (bits := bits) (extra := extra) inv ho 8 (Nat.le_refl _)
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
    obtain ⟨l, hl, hlspec⟩ := candidates_ok (bits := bits) (extra := extra) inv ho 8 (Nat.le_refl _)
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

/-- In a map of `2^k` groups of 8 with an empty slot, one of the first `2^k` groups of any probe
holds an empty byte: the triangular strides visit every group (`tri_surj`). -/
theorem probe_reaches_empty {m : MapM κ ν} (inv : m.Inv) {k : Nat} (hk : m.mask + 1 = 2 ^ (k + 3)) {e : Nat}
    (he : e < m.mask) (hemp : m.control e = .empty) {p0 : Nat} (hp : p0 ≤ m.mask) :
    ∃ j < 2 ^ k, ∃ r < 8, m.control ((p0 + 8 * tri j) % (m.mask + 1) + r) = .empty := by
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
  refine ⟨j, hj, d % 8, Nat.mod_lt _ (by decide), ?_⟩
  rw [ho]
  by_cases lt : o + d % 8 < m.mask + 1
  · rw [Nat.mod_eq_of_lt lt] at hs; rw [hs]; exact hemp
  · have hw : (o + d % 8) % (m.mask + 1) = o + d % 8 - (m.mask + 1) := by
      rw [Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega)]
    rw [hw] at hs
    rw [show o + d % 8 = m.mask + 1 + e by omega, hmirror e (by omega)]
    exact hemp

/-- **`locate` ends.** In a map of `2^k` groups of 8 that keeps an empty slot, a lookup from any
masked offset ends within `2^k` loads: at the key or at a group with an empty slot. -/
theorem locate_ends {m : MapM κ ν} (inv : m.Inv) {k : Nat} (hk : m.mask + 1 = 2 ^ (k + 3)) {e : Nat}
    (he : e < m.mask) (hemp : m.control e = .empty) (key : κ) {p0 : Nat} (hp : p0 ≤ m.mask) :
    m.locate bits extra key (2 ^ k) p0 0 ≠ .trap := by
  obtain ⟨j, hj, r, hr, hempty⟩ := probe_reaches_empty inv hk he hemp hp
  have ho : (p0 + 8 * tri j) % (m.mask + 1) ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
  have hgroup := hasEmpty_true ho 8 (Nat.le_refl _) r hr hempty
  have := locate_reaches (bits := bits) (extra := extra) inv key p0 j hgroup j 0 (2 ^ k) (by omega) hj
  have hp0 : p0 < m.mask + 1 := by omega
  rwa [show (p0 + 8 * tri 0) % (m.mask + 1) = p0 by simp only [tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt hp0] at this

/-- The empty map ends at its first group, whose slots after the sentinel are empty. -/
theorem locate_ends_empty {m : MapM κ ν} (inv : m.Inv) (h0 : m.mask = 0) (key : κ) :
    m.locate bits extra key 1 0 0 ≠ .trap := by
  have hinv := inv
  obtain ⟨-, -, hshape, -⟩ := inv
  have hnone : ∀ i < 8, 0 < i → m.control i = .empty := by
    rcases hshape with ⟨-, h⟩ | ⟨h7, -⟩
    · exact h
    · omega
  have hgroup : m.hasEmpty 0 8 = .ok true :=
    hasEmpty_true (by omega) 8 (Nat.le_refl _) 1 (by omega) (by rw [Nat.zero_add]; exact hnone 1 (by omega) (by omega))
  have := locate_reaches (bits := bits) (extra := extra) hinv key 0 0 (by rw [h0]; simpa [tri] using hgroup) 0 0 1 (by omega) (by omega)
  simpa [tri, h0] using this

/-! ## A lookup finds what the map holds

A key's probe starts at `start key`, the hash's offset, and its `j`-th group at `probeAt`. `ProbeInv`
says what insertion and removal keep: every full slot lies in a group of its key's probe that only
groups with no empty slot precede. Then `locate_finds` proves that a lookup for the key returns a
slot holding it. Groups are positions of the ring of `mask + 1`, the sentinel's among them, as the
C++ masks offsets; under `Inv`, a group loaded past the sentinel reads the copies, the same bytes. -/

/-- The offset of the `j`-th group of a probe that starts at `p0`. -/
def probeAt (m : MapM κ ν) (p0 j : Nat) : Nat := (p0 + 8 * tri j) % (m.mask + 1)

/-- Whether slot `i` is one of the group's at offset `o`. -/
def inGroup (m : MapM κ ν) (o i : Nat) : Prop := ∃ r < 8, (o + r) % (m.mask + 1) = i

/-- Whether the group at offset `o` has an empty slot. -/
def groupHasEmpty (m : MapM κ ν) (o : Nat) : Prop := ∃ r < 8, m.control ((o + r) % (m.mask + 1)) = .empty

/-- Every full slot keeps its key's byte, `tag key`, and lies in a group of its key's probe that only
groups without an empty slot precede. -/
def ProbeInv (m : MapM κ ν) (start tag : κ → Nat) : Prop :=
  ∀ i < m.mask, ∀ k v, (m.control i).isFull = true → m.entries i = some (k, v) →
    m.control i = .full (tag k) ∧ ∃ j, m.inGroup (m.probeAt (start k) j) i ∧ ∀ j' < j, ¬ m.groupHasEmpty (m.probeAt (start k) j')

/-- A group's bytes are the ring's: past the sentinel, the copies of the first slots. -/
theorem control_ring {m : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) {o r : Nat} (ho : o ≤ m.mask) (hr : r < 8) :
    m.control (o + r) = m.control ((o + r) % (m.mask + 1)) := by
  obtain ⟨-, -, hshape, -⟩ := inv
  have hmirror : ∀ i < 7, m.control (m.mask + 1 + i) = m.control i := by
    rcases hshape with ⟨h0, -⟩ | ⟨-, hm⟩
    · omega
    · exact hm
  by_cases lt : o + r < m.mask + 1
  · rw [Nat.mod_eq_of_lt lt]
  · have hw : (o + r) % (m.mask + 1) = o + r - (m.mask + 1) := by
      rw [Nat.mod_eq_sub_mod (by omega), Nat.mod_eq_of_lt (by omega)]
    rw [hw, show o + r = m.mask + 1 + (o + r - (m.mask + 1)) by omega, hmirror _ (by omega)]
    congr 1
    omega

theorem hasEmpty_false {m : MapM κ ν} {offset : Nat} (ho : offset ≤ m.mask) :
    ∀ n ≤ 8, m.hasEmpty offset n = .ok false → ∀ r < n, m.control (offset + r) ≠ .empty := by
  intro n
  induction n with
  | zero => intro _ _ r hr; omega
  | succ n ih =>
    intro hn h r hr
    obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho n (by omega)
    simp only [hasEmpty, controlAt_ok (show offset + n < m.mask + 8 by omega), Res.ok_bind, hb] at h
    have h' : ((m.control (offset + n) == .empty) || b) = false := by
      simpa using h
    simp only [Bool.or_eq_false_iff, beq_eq_false_iff_ne] at h'
    by_cases e : r = n
    · subst e; exact h'.1
    · exact ih (by omega) (by rw [hb, h'.2]) r (by omega)

theorem hasEmpty_exists {m : MapM κ ν} {offset : Nat} (ho : offset ≤ m.mask) :
    ∀ n ≤ 8, m.hasEmpty offset n = .ok true → ∃ r < n, m.control (offset + r) = .empty := by
  intro n
  induction n with
  | zero => intro _ h; cases h
  | succ n ih =>
    intro hn h
    obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho n (by omega)
    simp only [hasEmpty, controlAt_ok (show offset + n < m.mask + 8 by omega), Res.ok_bind, hb] at h
    have h' : ((m.control (offset + n) == .empty) || b) = true := by simpa using h
    rcases Bool.or_eq_true_iff.mp h' with e | e
    · exact ⟨n, by omega, by simpa using e⟩
    · obtain ⟨r, hr, he⟩ := ih (by omega) (by rw [hb, e])
      exact ⟨r, by omega, he⟩

theorem candidates_mem {m : MapM κ ν} {offset : Nat} (ho : offset ≤ m.mask) :
    ∀ n ≤ 8, ∀ l, m.candidates bits extra offset n = .ok l →
      ∀ r < 8, 8 - n ≤ r → m.control (offset + r) = .full bits → (offset + r) % (m.mask + 1) ∈ l := by
  intro n
  induction n with
  | zero => intro _ l _ r hr hn; omega
  | succ n ih =>
    intro hn l h r hr hlow hf
    simp only [candidates, controlAt_ok (show offset + (8 - (n + 1)) < m.mask + 8 by omega), Res.ok_bind] at h
    cases hrest : m.candidates bits extra offset n with
    | ok rest =>
      rw [hrest] at h
      simp only [Res.ok_bind, Res.pure_eq] at h
      cases h
      by_cases e : r = 8 - (n + 1)
      · subst e
        have hr : reports bits extra offset (8 - (n + 1)) (m.control (offset + (8 - (n + 1)))) = true := by
          rw [hf]; simp [reports, Ctrl.isFull]
        rw [if_pos hr]; exact List.mem_cons_self ..
      · have := ih (by omega) rest hrest r hr (by omega) hf
        split
        · exact List.mem_cons_of_mem _ this
        · exact this
    | trap => rw [hrest] at h; simp at h
    | ub => rw [hrest] at h; simp at h

theorem firstWith_found {m : MapM κ ν} {key : κ} {v : ν} {i : Nat} (hk : m.entries i = some (key, v))
    (l : List Nat) (hl : ∀ j ∈ l, j < m.mask ∧ (m.entries j).isSome) (hmem : i ∈ l) :
    ∃ j, m.firstWith key l = .ok (some j) := by
  induction l with
  | nil => cases hmem
  | cons x rest ih =>
    obtain ⟨hx, hsome⟩ := hl x (List.mem_cons_self ..)
    obtain ⟨⟨k, w⟩, hkw⟩ := Option.isSome_iff_exists.mp hsome
    simp only [firstWith, keyAt, if_pos hx, hkw, Res.ok_bind]
    by_cases e : k = key
    · rw [if_pos e]; exact ⟨x, rfl⟩
    · rw [if_neg e]
      rcases List.mem_cons.mp hmem with h | h
      · subst h; rw [hk] at hkw; cases hkw; exact absurd rfl e
      · exact ih (fun j hj => hl j (List.mem_cons_of_mem _ hj)) h

/-- **A lookup finds a key the map holds.** Under `ProbeInv`, a lookup for a key a full slot holds,
from its probe's start and with its byte, returns a slot, which `locate_safe` says holds the key,
whatever other full slots `match` reports. -/
theorem locate_finds {m : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) {start tag : κ → Nat} (probe : m.ProbeInv start tag)
    {i : Nat} {key : κ} {v : ν} (hi : i < m.mask) (hf : (m.control i).isFull = true) (hk : m.entries i = some (key, v))
    (hs : start key ≤ m.mask) :
    ∃ fuel j, m.locate (tag key) extra key fuel (start key) 0 = .ok (some j) := by
  obtain ⟨htag, jj, hin, hbefore⟩ := probe i hi key v hf hk
  -- From the `n`-th group, with `jj - n` groups before the one that holds slot `i`.
  have step : ∀ d n, n + d = jj → ∃ j, m.locate (tag key) extra key (d + 1) (m.probeAt (start key) n) (8 * n) = .ok (some j) := by
    intro d
    induction d with
    | zero =>
      intro n hn
      rw [Nat.add_zero] at hn
      subst hn
      have ho : m.probeAt (start key) n ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
      obtain ⟨l, hl, hlspec⟩ := candidates_ok (bits := tag key) (extra := extra) inv ho 8 (Nat.le_refl _)
      obtain ⟨r, hr, hri⟩ := hin
      have hmem : i ∈ l := by
        have hfr : m.control (m.probeAt (start key) n + r) = .full (tag key) := by
          rw [control_ring inv h7 ho hr, hri]; exact htag
        have := candidates_mem ho 8 (Nat.le_refl _) l hl r hr (by omega) hfr
        rwa [hri] at this
      obtain ⟨j, hj⟩ := firstWith_found hk l hlspec hmem
      simp only [locate, hl, hj, Res.ok_bind]
      exact ⟨j, rfl⟩
    | succ d ih =>
      intro n hn
      have ho : m.probeAt (start key) n ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
      obtain ⟨l, hl, hlspec⟩ := candidates_ok (bits := tag key) (extra := extra) inv ho 8 (Nat.le_refl _)
      obtain ⟨found, hfd, -⟩ := firstWith_ok (m := m) (key := key) l hlspec
      simp only [locate, hl, hfd, Res.ok_bind]
      cases found with
      | some j => exact ⟨j, rfl⟩
      | none =>
        obtain ⟨b, hb⟩ := hasEmpty_ok (m := m) ho 8 (Nat.le_refl _)
        cases b with
        | true =>
          exfalso
          obtain ⟨r, hr, he⟩ := hasEmpty_exists ho 8 (Nat.le_refl _) hb
          exact hbefore n (by omega) ⟨r, hr, by rw [← control_ring inv h7 ho hr]; exact he⟩
        | false =>
          simp only [hb, Res.ok_bind, Bool.false_eq_true, if_false]
          have next : (m.probeAt (start key) n + 8 * n + 8) % (m.mask + 1) = m.probeAt (start key) (n + 1) := by
            simp only [probeAt]
            rw [Nat.add_assoc, Nat.mod_add_mod]
            congr 1
            simp only [tri]
            omega
          rw [next, show 8 * n + 8 = 8 * (n + 1) by omega]
          exact ih (n + 1) (by omega)
  obtain ⟨j, hj⟩ := step jj 0 (by omega)
  refine ⟨jj + 1, j, ?_⟩
  have h0 : m.probeAt (start key) 0 = start key := by
    simp only [probeAt, tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt (by omega)
  rw [h0, Nat.mul_zero] at hj
  exact hj

/-! ## Insertion and removal keep `ProbeInv`

`set` writes a slot's control byte, with its copy after the sentinel when it is one of the first 7,
as `setControl` does, and its entry. `add` puts a key in the first free slot of its probe, empty or
removed, as `firstFree` finds it, under the key's byte. `erase` empties a slot when every group that
holds it holds an empty slot besides, which the C++ tests as an empty within the group before the
slot and one within the group from it, close enough that no group fits between them
(`EraseEmpties`), and when the map is one group; it marks the slot removed otherwise. -/

def _root_.TbcDs.Ctrl.isFree : Ctrl → Bool
  | .empty => true
  | .removed => true
  | _ => false

/-- Writes slot `i`'s control byte, and its copy past the sentinel, and its entry. -/
def set (m : MapM κ ν) (i : Nat) (c : Ctrl) (e : Option (κ × ν)) : MapM κ ν :=
  { m with
    control := fun p => if p = i ∨ (i < 7 ∧ p = m.mask + 1 + i) then c else m.control p
    entries := fun p => if p = i then e else m.entries p }

/-- The first free slot of the group at `o`, as `matchEmptyOrRemoved` and `first` find it. -/
def groupFree (m : MapM κ ν) (o : Nat) : Option Nat :=
  (List.range 8).find? fun r => (m.control (o + r)).isFree

/-- `firstFree`: the first free slot of the probe, through `fuel` groups. -/
def firstFree (m : MapM κ ν) : Nat → Nat → Nat → Option Nat
  | 0, _, _ => none
  | fuel + 1, o, stride =>
    match m.groupFree o with
    | some r => some ((o + r) % (m.mask + 1))
    | none => m.firstFree fuel ((o + stride + 8) % (m.mask + 1)) (stride + 8)

/-- `add`: the key and its value in the first free slot of its probe, under its byte. -/
def add (m : MapM κ ν) (start tag : κ → Nat) (key : κ) (value : ν) (fuel : Nat) : Option (MapM κ ν) :=
  (m.firstFree fuel (start key) 0).map fun i => m.set i (.full (tag key)) (some (key, value))

/-- The C++ test for emptying slot `i`: an empty byte `8 - rb` slots before it and one `ra` after it,
with `ra ≤ rb`, so that every group of 8 that holds the slot holds one of them. The C++ takes the
last empty of the group before and the first of the group from the slot, which meet it. -/
def EraseEmpties (m : MapM κ ν) (i : Nat) : Prop :=
  ∃ rb < 8, ∃ ra ≤ rb, m.control ((i + (m.mask + 1) - 8 + rb) % (m.mask + 1)) = .empty ∧
    m.control ((i + ra) % (m.mask + 1)) = .empty

theorem set_mask {m : MapM κ ν} {i : Nat} {c : Ctrl} {e : Option (κ × ν)} : (m.set i c e).mask = m.mask := rfl

/-- On the ring, `set` changes slot `i` alone. -/
theorem set_ring {m : MapM κ ν} {i q : Nat} {c : Ctrl} {e : Option (κ × ν)} (hq : q < m.mask + 1) :
    (m.set i c e).control q = if q = i then c else m.control q := by
  simp only [set]
  by_cases h : q = i
  · simp [h]
  · simp only [h, false_or, if_false]
    rw [if_neg (by omega)]

theorem set_inv {m : MapM κ ν} (inv : m.Inv) {i : Nat} (hi : i < m.mask) {c : Ctrl} {e : Option (κ × ν)}
    (he : c.isFull = true → e.isSome) : (m.set i c e).Inv := by
  obtain ⟨hpow, hsent, hshape, hfull⟩ := inv
  refine ⟨hpow, ?_, ?_, ?_⟩
  · show (if m.mask = i ∨ (i < 7 ∧ m.mask = m.mask + 1 + i) then c else m.control m.mask) = .sentinel
    rw [if_neg (by omega)]; exact hsent
  · rcases hshape with ⟨h0, -⟩ | ⟨h7, hm⟩
    · omega
    · refine Or.inr ⟨h7, fun t ht => ?_⟩
      show (if m.mask + 1 + t = i ∨ (i < 7 ∧ m.mask + 1 + t = m.mask + 1 + i) then c else m.control (m.mask + 1 + t)) =
        (if t = i ∨ (i < 7 ∧ t = m.mask + 1 + i) then c else m.control t)
      by_cases e : t = i
      · rw [if_pos (Or.inr ⟨by omega, by omega⟩), if_pos (Or.inl e)]
      · rw [if_neg (by omega), if_neg (by omega)]; exact hm t ht
  · intro p hp hpf
    have hp : p < m.mask := hp
    show (if p = i then e else m.entries p).isSome
    by_cases h : p = i
    · rw [if_pos h]
      apply he
      have : (m.set i c e).control p = c := by rw [set_ring (by omega), if_pos h]
      rw [this] at hpf; exact hpf
    · rw [if_neg h]
      apply hfull p hp
      have : (m.set i c e).control p = m.control p := by rw [set_ring (by omega), if_neg h]
      rw [this] at hpf; exact hpf

theorem set_entries {m : MapM κ ν} {i p : Nat} {c : Ctrl} {e : Option (κ × ν)} :
    (m.set i c e).entries p = if p = i then e else m.entries p := rfl

/-- `groupHasEmpty` after `set`: the group had an empty, or holds the slot `set` emptied. -/
theorem set_groupHasEmpty {m : MapM κ ν} {i o : Nat} {c : Ctrl} {e : Option (κ × ν)}
    (h : (m.set i c e).groupHasEmpty o) : m.groupHasEmpty o ∨ (c = .empty ∧ m.inGroup o i) := by
  obtain ⟨r, hr, he⟩ := h
  have he : (m.set i c e).control ((o + r) % (m.mask + 1)) = .empty := he
  rw [set_ring (Nat.mod_lt _ (Nat.succ_pos _))] at he
  split at he
  · exact Or.inr ⟨he, r, hr, by assumption⟩
  · exact Or.inl ⟨r, hr, he⟩

theorem groupFree_spec {m : MapM κ ν} {o r : Nat} (h : m.groupFree o = some r) :
    r < 8 ∧ (m.control (o + r)).isFree = true := by
  have := List.find?_some h
  have hm := List.mem_of_find?_eq_some h
  exact ⟨List.mem_range.mp hm, by simpa using this⟩

theorem groupFree_none {m : MapM κ ν} {o : Nat} (h : m.groupFree o = none) :
    ∀ r < 8, (m.control (o + r)).isFree = false := by
  intro r hr
  have := List.find?_eq_none.mp h r (List.mem_range.mpr hr)
  simpa using this

/-- What `firstFree` returns is a free slot of the `j`-th group of the probe, and the groups before
it have none. -/
theorem firstFree_spec {m : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) (p0 : Nat) :
    ∀ fuel n i, m.firstFree fuel (m.probeAt p0 n) (8 * n) = some i →
      i < m.mask ∧ (m.control i).isFree = true ∧
        ∃ j, n ≤ j ∧ m.inGroup (m.probeAt p0 j) i ∧ ∀ j', n ≤ j' → j' < j → ¬ m.groupHasEmpty (m.probeAt p0 j') := by
  intro fuel
  induction fuel with
  | zero => intro n i h; cases h
  | succ fuel ih =>
    intro n i h
    have ho : m.probeAt p0 n ≤ m.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
    simp only [firstFree] at h
    cases hg : m.groupFree (m.probeAt p0 n) with
    | some r =>
      rw [hg] at h
      cases h
      obtain ⟨hr, hfree⟩ := groupFree_spec hg
      rw [control_ring inv h7 ho hr] at hfree
      have hlt : (m.probeAt p0 n + r) % (m.mask + 1) < m.mask + 1 := Nat.mod_lt _ (Nat.succ_pos _)
      have hne : (m.probeAt p0 n + r) % (m.mask + 1) ≠ m.mask := by
        intro e
        obtain ⟨-, hsent, -, -⟩ := inv
        rw [e, hsent] at hfree; cases hfree
      refine ⟨by omega, hfree, n, Nat.le_refl _, ⟨r, hr, rfl⟩, fun j' h1 h2 => by omega⟩
    | none =>
      rw [hg] at h
      have next : (m.probeAt p0 n + 8 * n + 8) % (m.mask + 1) = m.probeAt p0 (n + 1) := by
        simp only [probeAt]
        rw [Nat.add_assoc, Nat.mod_add_mod]
        congr 1
        simp only [tri]
        omega
      rw [next, show 8 * n + 8 = 8 * (n + 1) by omega] at h
      obtain ⟨hi, hfree, j, hj, hin, hbefore⟩ := ih (n + 1) i h
      refine ⟨hi, hfree, j, by omega, hin, fun j' h1 h2 => ?_⟩
      by_cases e : j' = n
      · subst e
        rintro ⟨r, hr, he⟩
        have := groupFree_none hg r hr
        rw [control_ring inv h7 ho hr, he] at this
        cases this
      · exact hbefore j' (by omega) h2

/-- `firstFree` ends: in a map of `2^k` groups of 8 with an empty slot, it finds a free slot within
`2^k` groups, at the latest the empty one `probe_reaches_empty` finds. -/
theorem firstFree_some {m : MapM κ ν} (inv : m.Inv) {k : Nat} (hk : m.mask + 1 = 2 ^ (k + 3)) {e : Nat}
    (he : e < m.mask) (hemp : m.control e = .empty) {p0 : Nat} (hp : p0 ≤ m.mask) :
    ∃ i, m.firstFree (2 ^ k) p0 0 = some i := by
  obtain ⟨jj, hj, r, hr, hempty⟩ := probe_reaches_empty inv hk he hemp hp
  have reach : ∀ d n fuel, n + d = jj → d < fuel → ∃ i, m.firstFree fuel (m.probeAt p0 n) (8 * n) = some i := by
    intro d
    induction d with
    | zero =>
      intro n fuel hn hf
      obtain ⟨fuel, rfl⟩ : ∃ f, fuel = f + 1 := ⟨fuel - 1, by omega⟩
      simp only [firstFree]
      cases hg : m.groupFree (m.probeAt p0 n) with
      | some r' => exact ⟨_, rfl⟩
      | none =>
        have := groupFree_none hg r hr
        rw [show n = jj by omega] at this
        simp only [probeAt] at this
        rw [hempty] at this
        cases this
    | succ d ih =>
      intro n fuel hn hf
      obtain ⟨fuel, rfl⟩ : ∃ f, fuel = f + 1 := ⟨fuel - 1, by omega⟩
      simp only [firstFree]
      cases hg : m.groupFree (m.probeAt p0 n) with
      | some r' => exact ⟨_, rfl⟩
      | none =>
        have next : (m.probeAt p0 n + 8 * n + 8) % (m.mask + 1) = m.probeAt p0 (n + 1) := by
          simp only [probeAt]
          rw [Nat.add_assoc, Nat.mod_add_mod]
          congr 1
          simp only [tri]
          omega
        simp only
        rw [next, show 8 * n + 8 = 8 * (n + 1) by omega]
        exact ih (n + 1) fuel (by omega) (by omega)
  obtain ⟨i, hi⟩ := reach jj 0 (2 ^ k) (by omega) hj
  have h0 : m.probeAt p0 0 = p0 := by
    simp only [probeAt, tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt (by omega)
  rw [h0, Nat.mul_zero] at hi
  exact ⟨i, hi⟩

/-- **Insertion keeps the invariants**, and the map then holds the key under its byte. -/
theorem add_inv {m : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) {start tag : κ → Nat} (probe : m.ProbeInv start tag)
    {key : κ} {value : ν} {fuel : Nat} (hs : start key ≤ m.mask) {m' : MapM κ ν}
    (h : m.add start tag key value fuel = some m') :
    m'.Inv ∧ m'.ProbeInv start tag ∧ ∃ i < m'.mask, m'.control i = .full (tag key) ∧ m'.entries i = some (key, value) := by
  simp only [add, Option.map_eq_some_iff] at h
  obtain ⟨i, hf, rfl⟩ := h
  have h0 : m.probeAt (start key) 0 = start key := by
    simp only [probeAt, tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt (by omega)
  have hf' : m.firstFree fuel (m.probeAt (start key) 0) (8 * 0) = some i := by rw [h0]; exact hf
  obtain ⟨hi, -, jj, -, hin, hbefore⟩ := firstFree_spec inv h7 (start key) fuel 0 i hf'
  have hfull : (m.set i (.full (tag key)) (some (key, value))).control i = .full (tag key) := by
    rw [set_ring (by omega), if_pos rfl]
  -- A group of the new map with an empty slot had one before: the new byte is full.
  have keeps : ∀ o, (m.set i (.full (tag key)) (some (key, value))).groupHasEmpty o → m.groupHasEmpty o := by
    intro o ho
    rcases set_groupHasEmpty ho with h | ⟨h, -⟩
    · exact h
    · cases h
  refine ⟨set_inv inv hi (fun _ => rfl), ?_, i, hi, hfull, by rw [set_entries, if_pos rfl]⟩
  intro i' hi' k v hf'' he
  have hi' : i' < m.mask := hi'
  by_cases e : i' = i
  · subst e
    rw [set_entries, if_pos rfl] at he
    cases he
    exact ⟨hfull, jj, hin, fun j' hj' hg => hbefore j' (Nat.zero_le _) hj' (keeps _ hg)⟩
  · have hc : (m.set i (.full (tag key)) (some (key, value))).control i' = m.control i' := by
      rw [set_ring (by omega), if_neg e]
    rw [hc] at hf'' ⊢
    rw [set_entries, if_neg e] at he
    obtain ⟨htag, j, hj, hb⟩ := probe i' hi' k v hf'' he
    exact ⟨htag, j, hj, fun j' hj' hg => hb j' hj' (keeps _ hg)⟩

/-- A map as `resetControl` leaves it, and as growth starts from: every slot empty, the sentinel after
them, no entry. -/
def fresh (mask : Nat) : MapM κ ν :=
  { mask, control := fun i => if i = mask then .sentinel else .empty, entries := fun _ => none }

/-- **The invariants hold of fresh storage**, which growth fills by insertion. -/
theorem fresh_inv (k : Nat) (start tag : κ → Nat) :
    (fresh (κ := κ) (ν := ν) (2 ^ (k + 3) - 1)).Inv ∧ (fresh (κ := κ) (ν := ν) (2 ^ (k + 3) - 1)).ProbeInv start tag := by
  have hp : 8 ≤ 2 ^ (k + 3) := by rw [Nat.pow_add]; have := Nat.two_pow_pos k; omega
  refine ⟨⟨⟨k + 3, by simp only [fresh]; omega⟩, by simp [fresh], Or.inr ⟨by simp only [fresh]; omega, fun i hi => ?_⟩,
    fun i _ h => ?_⟩, fun i _ k v h _ => ?_⟩
  · simp only [fresh]; rw [if_neg (by omega), if_neg (by omega)]
  · simp only [fresh] at h; split at h <;> cases h
  · simp only [fresh] at h; split at h <;> cases h

/-- `erase`: the slot's entry destroyed and its byte empty, when `empties`, or removed. -/
def erase (m : MapM κ ν) (i : Nat) (empties : Bool) : MapM κ ν :=
  m.set i (if empties then .empty else .removed) none

/-! ## Every map the C++ builds has no sentinel below `mask` -/

theorem fresh_noSentinel (mask : Nat) : (fresh (κ := κ) (ν := ν) mask).NoSentinel := by
  intro i hi
  have hi : i < mask := hi
  simp only [fresh]
  rw [ite_eq_right (by omega)]
  decide

theorem set_noSentinel {m : MapM κ ν} (ns : m.NoSentinel) {i : Nat} {c : Ctrl} (hc : c ≠ .sentinel)
    (e : Option (κ × ν)) : (m.set i c e).NoSentinel := by
  intro j hj
  rw [set_ring (by simp only [set_mask] at hj; omega)]
  split
  · exact hc
  · exact ns j hj

theorem add_noSentinel {m m' : MapM κ ν} (ns : m.NoSentinel) {start tag : κ → Nat} {key : κ} {value : ν}
    {fuel : Nat} (h : m.add start tag key value fuel = some m') : m'.NoSentinel := by
  simp only [add, Option.map_eq_some_iff] at h
  obtain ⟨i, -, rfl⟩ := h
  exact set_noSentinel ns (fun h => Ctrl.noConfusion h) _

theorem erase_noSentinel {m : MapM κ ν} (ns : m.NoSentinel) (i : Nat) (empties : Bool) :
    (m.erase i empties).NoSentinel :=
  set_noSentinel ns (by cases empties <;> decide) _

theorem mod_sub_of_mod {M x i d : Nat} (hM : 0 < M) (hx : x % M = i) (hd : d ≤ x) (hdM : d ≤ M) :
    (x - d) % M = (i + M - d) % M := by
  have hi : i < M := by rw [← hx]; exact Nat.mod_lt _ hM
  have hsplit := Nat.mod_add_div x M
  rw [hx] at hsplit
  by_cases le : d ≤ i
  · have : x - d = (i - d) + M * (x / M) := by omega
    rw [this, Nat.add_mul_mod_self_left, show i + M - d = (i - d) + M * 1 by omega, Nat.add_mul_mod_self_left]
  · have hq : 1 ≤ x / M := by
      rcases Nat.eq_zero_or_pos (x / M) with h | h
      · rw [h, Nat.mul_zero, Nat.add_zero] at hsplit; omega
      · exact h
    have : x - d = (i + M - d) + M * (x / M - 1) := by
      have : M * (x / M) = M * (x / M - 1) + M := by
        rw [← Nat.mul_succ]; congr 1; omega
      omega
    rw [this, Nat.add_mul_mod_self_left]

/-- Every group that holds a slot `EraseEmpties` passes holds one of its two empty slots. -/
theorem group_holds_empty {m : MapM κ ν} (h7 : 7 ≤ m.mask) {o i : Nat} (hi : i < m.mask + 1) (hin : m.inGroup o i) (he : m.EraseEmpties i) :
    m.groupHasEmpty o := by
  obtain ⟨t, ht, hot⟩ := hin
  obtain ⟨rb, hrb, ra, hra, e1, e2⟩ := he
  by_cases far : 8 - rb ≤ t
  · refine ⟨t - (8 - rb), by omega, ?_⟩
    have := mod_sub_of_mod (Nat.succ_pos m.mask) hot (show 8 - rb ≤ o + t by omega) (by omega)
    rw [show o + (t - (8 - rb)) = o + t - (8 - rb) by omega, this,
      show i + (m.mask + 1) - (8 - rb) = i + (m.mask + 1) - 8 + rb by omega]
    exact e1
  · refine ⟨t + ra, by omega, ?_⟩
    rw [show o + (t + ra) = (o + t) + ra by omega, ← Nat.mod_add_mod, hot]
    exact e2

/-- In a map of one group, every group holds every slot. -/
theorem inGroup_one {m : MapM κ ν} (h7 : m.mask = 7) (o : Nat) {i : Nat} (hi : i < 8) : m.inGroup o i := by
  refine ⟨(i + 8 - o % 8) % 8, Nat.mod_lt _ (by decide), ?_⟩
  rw [h7]
  omega

/-- **Removal keeps the invariants**, when it empties the slot only as the C++ does: in a map of
one group, or where `EraseEmpties` holds. -/
theorem erase_inv {m : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) {start tag : κ → Nat} (probe : m.ProbeInv start tag)
    {i : Nat} (hi : i < m.mask) {empties : Bool} (hcond : empties = true → m.mask = 7 ∨ m.EraseEmpties i) :
    (m.erase i empties).Inv ∧ (m.erase i empties).ProbeInv start tag := by
  refine ⟨set_inv inv hi (fun h => by cases empties <;> simp [Ctrl.isFull] at h), ?_⟩
  intro i' hi' k v hf' he
  have hi' : i' < m.mask := hi'
  have hne : i' ≠ i := by
    intro e; subst e
    simp only [erase] at hf'
    rw [set_ring (by omega), if_pos rfl] at hf'
    cases empties <;> simp [Ctrl.isFull] at hf'
  have hc : (m.erase i empties).control i' = m.control i' := by
    simp only [erase]; rw [set_ring (by omega), if_neg hne]
  rw [hc] at hf' ⊢
  simp only [erase] at he
  rw [set_entries, if_neg hne] at he
  obtain ⟨htag, j, hj, hb⟩ := probe i' hi' k v hf' he
  by_cases one : m.mask = 7
  · exact ⟨htag, 0, inGroup_one one _ (by omega), fun j' hj' => absurd hj' (by omega)⟩
  refine ⟨htag, j, hj, fun j' hj' hg => ?_⟩
  rcases set_groupHasEmpty hg with h | ⟨h, hin⟩
  · exact hb j' hj' h
  · have he : empties = true := by cases empties <;> simp_all
    rcases hcond he with h | h
    · exact one h
    · exact hb j' hj' (group_holds_empty h7 (by omega) hin h)

/-! ## The map the table holds

`Holds` is the map the table stands for: a key and its value, held by a full slot. `Unique` says no
two full slots hold one key, which insertion keeps by adding only a key that a lookup did not find
(`add_holds`, `add_unique`) and removal by emptying the one slot that holds it (`erase_holds`,
`erase_unique`). `fullCount` and `emptyCount` count the full and the empty slots, which `ds::Map`'s
`size_` and `growth_left_` track (`set_fullCount`, `set_emptyCount`). -/

/-- The table holds `key` with `value`: a full slot below `mask` holds them. -/
def Holds (m : MapM κ ν) (key : κ) (value : ν) : Prop :=
  ∃ i < m.mask, (m.control i).isFull = true ∧ m.entries i = some (key, value)

/-- No two full slots hold one key. -/
def Unique (m : MapM κ ν) : Prop :=
  ∀ i < m.mask, ∀ j < m.mask, ∀ k v w, (m.control i).isFull = true → (m.control j).isFull = true →
    m.entries i = some (k, v) → m.entries j = some (k, w) → i = j

/-- How many of the slots below `n` satisfy `p`. -/
def countBelow (p : Nat → Bool) : Nat → Nat
  | 0 => 0
  | n + 1 => countBelow p n + if p n then 1 else 0

/-- How many slots are full. -/
def fullCount (m : MapM κ ν) : Nat := countBelow (fun i => (m.control i).isFull) m.mask

/-- How many slots are empty. -/
def emptyCount (m : MapM κ ν) : Nat := countBelow (fun i => m.control i == .empty) m.mask

theorem countBelow_congr {p q : Nat → Bool} : ∀ n, (∀ i < n, p i = q i) → countBelow p n = countBelow q n
  | 0, _ => rfl
  | n + 1, h => by
    simp only [countBelow]
    rw [countBelow_congr n fun i hi => h i (by omega), h n (by omega)]

/-- Changing one slot `i` below `n` changes the count by what it changed there. -/
theorem countBelow_update {p q : Nat → Bool} {i : Nat} :
    ∀ n, i < n → (∀ j < n, j ≠ i → p j = q j) →
      countBelow q n + (if p i then 1 else 0) = countBelow p n + (if q i then 1 else 0)
  | 0, hi, _ => by omega
  | n + 1, hi, h => by
    simp only [countBelow]
    by_cases e : i = n
    · subst e
      rw [countBelow_congr i fun j hj => (h j (by omega) (by omega)).symm]
      omega
    · have := countBelow_update n (by omega) fun j hj ne => h j (by omega) ne
      rw [h n (by omega) (Ne.symm e)]
      omega

theorem countBelow_pos {p : Nat → Bool} : ∀ n, 0 < countBelow p n → ∃ i < n, p i = true
  | 0, h => by simp [countBelow] at h
  | n + 1, h => by
    simp only [countBelow] at h
    by_cases e : p n = true
    · exact ⟨n, by omega, e⟩
    · rw [if_neg e] at h
      obtain ⟨i, hi, hp⟩ := countBelow_pos n (by omega)
      exact ⟨i, by omega, hp⟩

/-- A table that counts an empty slot has one. -/
theorem empty_of_count {m : MapM κ ν} (h : 0 < m.emptyCount) : ∃ e < m.mask, m.control e = .empty := by
  obtain ⟨e, he, hp⟩ := countBelow_pos m.mask h
  exact ⟨e, he, by simpa using hp⟩

theorem set_fullCount {m : MapM κ ν} {i : Nat} (hi : i < m.mask) (c : Ctrl) (e : Option (κ × ν)) :
    (m.set i c e).fullCount + (if (m.control i).isFull then 1 else 0) = m.fullCount + (if c.isFull then 1 else 0) := by
  have := countBelow_update (p := fun j => (m.control j).isFull) (q := fun j => ((m.set i c e).control j).isFull)
    m.mask hi fun j hj ne => by rw [set_ring (by omega), if_neg ne]
  simp only [set_ring (show i < m.mask + 1 by omega), ite_true] at this
  exact this

theorem set_emptyCount {m : MapM κ ν} {i : Nat} (hi : i < m.mask) (c : Ctrl) (e : Option (κ × ν)) :
    (m.set i c e).emptyCount + (if m.control i == .empty then 1 else 0) = m.emptyCount + (if c == .empty then 1 else 0) := by
  have := countBelow_update (p := fun j => m.control j == .empty) (q := fun j => (m.set i c e).control j == .empty)
    m.mask hi fun j hj ne => by rw [set_ring (by omega), if_neg ne]
  simp only [set_ring (show i < m.mask + 1 by omega), ite_true] at this
  exact this

/-- What `add` writes: the key and its value, under its byte, in the first free slot of its probe. -/
theorem add_slot {m m' : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) {start tag : κ → Nat} {key : κ} {value : ν}
    {fuel : Nat} (hs : start key ≤ m.mask) (h : m.add start tag key value fuel = some m') :
    ∃ i < m.mask, (m.control i).isFree = true ∧ m.firstFree fuel (start key) 0 = some i ∧
      m' = m.set i (.full (tag key)) (some (key, value)) := by
  simp only [add, Option.map_eq_some_iff] at h
  obtain ⟨i, hf, rfl⟩ := h
  have h0 : m.probeAt (start key) 0 = start key := by
    simp only [probeAt, tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt (by omega)
  have hf' : m.firstFree fuel (m.probeAt (start key) 0) (8 * 0) = some i := by rw [h0]; exact hf
  obtain ⟨hi, hfree, -⟩ := firstFree_spec inv h7 (start key) fuel 0 i hf'
  exact ⟨i, hi, hfree, hf, rfl⟩

theorem isFree_not_full {c : Ctrl} (h : c.isFree = true) : c.isFull = false := by
  cases c <;> simp_all [Ctrl.isFree, Ctrl.isFull]

/-- Writing a full slot `i` that was not full, holding `key`, which no slot held: the table holds what
it held, and `key` with `value`. -/
theorem set_holds {m : MapM κ ν} {i : Nat} (hi : i < m.mask) (nf : (m.control i).isFull = false) {bits : Nat}
    {key : κ} {value : ν} (absent : ∀ v, ¬ m.Holds key v) (k : κ) (w : ν) :
    (m.set i (.full bits) (some (key, value))).Holds k w ↔ (k = key ∧ w = value) ∨ m.Holds k w := by
  constructor
  · rintro ⟨j, hj, hf, he⟩
    have hj : j < m.mask := hj
    by_cases e : j = i
    · subst e
      rw [set_entries, if_pos rfl] at he
      cases he
      exact Or.inl ⟨rfl, rfl⟩
    · rw [set_ring (by omega), if_neg e] at hf
      rw [set_entries, if_neg e] at he
      exact Or.inr ⟨j, hj, hf, he⟩
  · rintro (⟨rfl, rfl⟩ | ⟨j, hj, hf, he⟩)
    · exact ⟨i, hi, by rw [set_ring (by omega), if_pos rfl]; rfl, by rw [set_entries, if_pos rfl]⟩
    · have ne : j ≠ i := fun e => by subst e; rw [nf] at hf; cases hf
      exact ⟨j, hj, by rw [set_ring (by omega), if_neg ne]; exact hf, by rw [set_entries, if_neg ne]; exact he⟩

theorem set_unique {m : MapM κ ν} (u : m.Unique) {i : Nat} (hi : i < m.mask) (nf : (m.control i).isFull = false)
    {bits : Nat} {key : κ} {value : ν} (absent : ∀ v, ¬ m.Holds key v) :
    (m.set i (.full bits) (some (key, value))).Unique := by
  intro a ha b hb k v w fa fb ea eb
  have ha : a < m.mask := ha
  have hb : b < m.mask := hb
  by_cases e1 : a = i
  · by_cases e2 : b = i
    · rw [e1, e2]
    · subst e1
      rw [set_entries, if_pos rfl] at ea
      cases ea
      rw [set_ring (by omega), if_neg e2] at fb
      rw [set_entries, if_neg e2] at eb
      exact absurd ⟨b, hb, fb, eb⟩ (absent w)
  · by_cases e2 : b = i
    · subst e2
      rw [set_entries, if_pos rfl] at eb
      cases eb
      rw [set_ring (by omega), if_neg e1] at fa
      rw [set_entries, if_neg e1] at ea
      exact absurd ⟨a, ha, fa, ea⟩ (absent v)
    · rw [set_ring (by omega), if_neg e1] at fa
      rw [set_ring (by omega), if_neg e2] at fb
      rw [set_entries, if_neg e1] at ea
      rw [set_entries, if_neg e2] at eb
      exact u a ha b hb k v w fa fb ea eb

/-- **Insertion adds the key**: `add` of a key the table does not hold holds what the table held and
the key with its value, and keeps keys unique. -/
theorem add_holds {m m' : MapM κ ν} (inv : m.Inv) (h7 : 7 ≤ m.mask) {start tag : κ → Nat} {key : κ} {value : ν}
    {fuel : Nat} (hs : start key ≤ m.mask) (h : m.add start tag key value fuel = some m') (absent : ∀ v, ¬ m.Holds key v)
    (u : m.Unique) : (∀ k w, m'.Holds k w ↔ (k = key ∧ w = value) ∨ m.Holds k w) ∧ m'.Unique := by
  obtain ⟨i, hi, hfree, -, rfl⟩ := add_slot inv h7 hs h
  exact ⟨set_holds hi (isFree_not_full hfree) absent, set_unique u hi (isFree_not_full hfree) absent⟩

/-- **Removal removes the key**: emptying or removing the full slot `i` that holds `key` leaves the
table holding what it held but `key`, and keys unique. -/
theorem erase_holds {m : MapM κ ν} (u : m.Unique) {i : Nat} (hi : i < m.mask) (hf : (m.control i).isFull = true)
    {key : κ} {value : ν} (he : m.entries i = some (key, value)) (empties : Bool) :
    (∀ k w, (m.erase i empties).Holds k w ↔ k ≠ key ∧ m.Holds k w) ∧ (m.erase i empties).Unique := by
  have gone : ∀ c : Ctrl, c = (if empties then .empty else .removed) → c.isFull = false := by
    intro c e; subst e; cases empties <;> rfl
  refine ⟨fun k w => ⟨?_, ?_⟩, ?_⟩
  · rintro ⟨j, hj, fj, ej⟩
    have hj : j < m.mask := hj
    have ne : j ≠ i := fun e => by
      subst e; simp only [erase] at fj; rw [set_ring (by omega), if_pos rfl, gone _ rfl] at fj; cases fj
    simp only [erase] at fj ej
    rw [set_ring (by omega), if_neg ne] at fj
    rw [set_entries, if_neg ne] at ej
    refine ⟨fun e => ?_, j, hj, fj, ej⟩
    subst e
    exact ne (u j hj i hi k w value fj hf ej he)
  · rintro ⟨nk, j, hj, fj, ej⟩
    have ne : j ≠ i := fun e => by subst e; rw [he] at ej; cases ej; exact nk rfl
    refine ⟨j, hj, ?_, ?_⟩
    · simp only [erase]; rw [set_ring (by omega), if_neg ne]; exact fj
    · simp only [erase]; rw [set_entries, if_neg ne]; exact ej
  · intro a ha b hb k v w fa fb ea eb
    have ha : a < m.mask := ha
    have hb : b < m.mask := hb
    have na : a ≠ i := fun e => by
      subst e; simp only [erase] at fa; rw [set_ring (by omega), if_pos rfl, gone _ rfl] at fa; cases fa
    have nb : b ≠ i := fun e => by
      subst e; simp only [erase] at fb; rw [set_ring (by omega), if_pos rfl, gone _ rfl] at fb; cases fb
    simp only [erase] at fa fb ea eb
    rw [set_ring (by omega), if_neg na] at fa
    rw [set_ring (by omega), if_neg nb] at fb
    rw [set_entries, if_neg na] at ea
    rw [set_entries, if_neg nb] at eb
    exact u a ha b hb k v w fa fb ea eb

end MapM

end TbcDs
