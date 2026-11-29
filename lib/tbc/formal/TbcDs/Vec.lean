import TbcCore.Soundness

/-!
# `ds::Vec` against its specification

A model of `telar::ds::Vec` (lib/base/ds/ds.cppm) over raw storage, and the proof that each of its
operations reaches no undefined behavior and does what a list does.

The storage is the allocation a `Vec` holds: `cap` slots, each holding a constructed value or none.
An access past the capacity is undefined, as is reading or destroying a slot that holds none, and
constructing into one that holds a value; assigning needs a value to assign over. Each operation is
written as the C++ writes it, step by step: `emplace` constructs the new value before it relocates
the others to grown storage, `insert` shifts by relocation for a relocatable type and by move
assignment otherwise, `remove` moves the later values down and destroys the last slot.

`Rep v l` says that `v` holds the list `l`: its size is `l`'s length, within its capacity, and slot
`i` holds `l[i]?`, so the slots past the size hold none. Each theorem is `Rep v l` before and
`Rep v' l'` after, with `l'` what the list operation gives, or a trap where the C++ checks a
precondition with `TELAR_CHECK`.

Trusted, as the lowering of tbc-core is: that the C++ performs these steps, which the model spells
by inspection, not mechanically. Not modeled: allocation and its failure, deallocation, exceptions,
`size_t` (sizes are natural numbers), an argument that aliases an element (a value is a pure Lean
value), and relocation by bytes, which the model takes as a move into a new object. `truncate`
destroys in the model what the C++ leaves in place for a trivially destructible type.
-/

namespace TbcDs

open TbcCore

/-- The storage of a `Vec`: `cap` slots of `α`. -/
structure Raw (α : Type) where
  cap : Nat
  slot : Nat → Option α

namespace Raw

variable {α : Type}

/-- Fresh storage from the allocator: every slot uninitialized. -/
def fresh (cap : Nat) : Raw α := { cap, slot := fun _ => none }

def read (r : Raw α) (i : Nat) : Res α :=
  if i < r.cap then Res.ofOption (r.slot i) else .ub

/-- `std::construct_at`: the slot must be in the storage and hold none. -/
def construct (r : Raw α) (i : Nat) (v : α) : Res (Raw α) :=
  if i < r.cap ∧ r.slot i = none then .ok { r with slot := update r.slot i (some v) } else .ub

/-- `std::destroy_at`, or the end of a value's lifetime when its bytes move. -/
def destroy (r : Raw α) (i : Nat) : Res (Raw α) :=
  if i < r.cap ∧ (r.slot i).isSome then .ok { r with slot := update r.slot i none } else .ub

/-- A move assignment: the slot must hold a value. -/
def assign (r : Raw α) (i : Nat) (v : α) : Res (Raw α) :=
  if i < r.cap ∧ (r.slot i).isSome then .ok { r with slot := update r.slot i (some v) } else .ub

end Raw

/-- `relocate`: moves `n` values from `src` at `src0` to `dst` at `dst0`, first to last, and ends
their lifetimes in `src`. -/
def relocate {α : Type} (src dst : Raw α) (src0 dst0 : Nat) : Nat → Res (Raw α × Raw α)
  | 0 => .ok (src, dst)
  | n + 1 => do
    let v ← src.read src0
    let dst ← dst.construct dst0 v
    let src ← src.destroy src0
    relocate src dst (src0 + 1) (dst0 + 1) n

/-- The values at `[i, i + n)` relocated one slot up, last first, as `memmove` does. -/
def shiftUp {α : Type} (r : Raw α) (i : Nat) : Nat → Res (Raw α)
  | 0 => .ok r
  | n + 1 => do
    let v ← r.read (i + n)
    let r ← r.construct (i + n + 1) v
    let r ← r.destroy (i + n)
    shiftUp r i n

/-- `std::move_backward` of `[i, i + n)` one slot up: slot `i + k + 1` is assigned slot `i + k`'s
value, from the last to the first. -/
def assignUp {α : Type} (r : Raw α) (i : Nat) : Nat → Res (Raw α)
  | 0 => .ok r
  | n + 1 => do
    let v ← r.read (i + n)
    let r ← r.assign (i + n + 1) v
    assignUp r i n

/-- `std::move` of `[i + 1, i + 1 + n)` one slot down: slot `i + k` is assigned slot `i + k + 1`'s
value, first to last. -/
def assignDown {α : Type} (r : Raw α) (i : Nat) : Nat → Res (Raw α)
  | 0 => .ok r
  | n + 1 => do
    let v ← r.read (i + 1)
    let r ← r.assign i v
    assignDown r (i + 1) n

/-- `std::destroy_n` of `[i, i + n)`. -/
def destroyN {α : Type} (r : Raw α) (i : Nat) : Nat → Res (Raw α)
  | 0 => .ok r
  | n + 1 => do
    let r ← r.destroy i
    destroyN r (i + 1) n


/-! ## The raw operations -/

namespace Raw

variable {α : Type}

theorem read_ok {r : Raw α} {i : Nat} {v : α} (hi : i < r.cap) (hv : r.slot i = some v) :
    r.read i = .ok v := by
  simp [read, hi, hv, Res.ofOption]

theorem construct_ok {r : Raw α} {i : Nat} (v : α) (hi : i < r.cap) (hv : r.slot i = none) :
    r.construct i v = .ok { r with slot := update r.slot i (some v) } := by
  simp [construct, hi, hv]

theorem destroy_ok {r : Raw α} {i : Nat} (hi : i < r.cap) (hv : (r.slot i).isSome) :
    r.destroy i = .ok { r with slot := update r.slot i none } := by
  simp [destroy, hi, hv]

theorem assign_ok {r : Raw α} {i : Nat} (v : α) (hi : i < r.cap) (hv : (r.slot i).isSome) :
    r.assign i v = .ok { r with slot := update r.slot i (some v) } := by
  simp [assign, hi, hv]

end Raw

/-! ## The loops -/

theorem relocate_ok {α : Type} (n : Nat) : ∀ (src dst : Raw α) (s0 d0 : Nat),
    (∀ k < n, s0 + k < src.cap ∧ (src.slot (s0 + k)).isSome) →
    (∀ k < n, d0 + k < dst.cap ∧ dst.slot (d0 + k) = none) →
    ∃ src' dst', relocate src dst s0 d0 n = .ok (src', dst') ∧ src'.cap = src.cap ∧ dst'.cap = dst.cap ∧
      (∀ j, dst'.slot j = if d0 ≤ j ∧ j < d0 + n then src.slot (j - d0 + s0) else dst.slot j) ∧
      (∀ j, src'.slot j = if s0 ≤ j ∧ j < s0 + n then none else src.slot j) := by
  induction n with
  | zero =>
    intro src dst s0 d0 _ _
    exact ⟨src, dst, rfl, rfl, rfl, fun j => by simp; omega, fun j => by simp; omega⟩
  | succ n ih =>
    intro src dst s0 d0 hs hd
    obtain ⟨hs0, hsv⟩ := hs 0 (by omega)
    obtain ⟨hd0, hdv⟩ := hd 0 (by omega)
    simp only [Nat.add_zero] at hs0 hsv hd0 hdv
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp hsv
    have e1 := Raw.read_ok hs0 hv
    have e2 := Raw.construct_ok v hd0 hdv
    have e3 := Raw.destroy_ok hs0 hsv
    obtain ⟨src', dst', he, hcs, hcd, hdst, hsrc⟩ :=
      ih { src with slot := update src.slot s0 none } { dst with slot := update dst.slot d0 (some v) } (s0 + 1) (d0 + 1)
        (by
          intro k hk
          obtain ⟨h1, h2⟩ := hs (k + 1) (by omega)
          refine ⟨by simpa [Nat.add_assoc, Nat.add_comm 1 k] using h1, ?_⟩
          simp only [update]
          rw [if_neg (by omega)]
          simpa [Nat.add_assoc, Nat.add_comm 1 k] using h2)
        (by
          intro k hk
          obtain ⟨h1, h2⟩ := hd (k + 1) (by omega)
          refine ⟨by simpa [Nat.add_assoc, Nat.add_comm 1 k] using h1, ?_⟩
          simp only [update]
          rw [if_neg (by omega)]
          simpa [Nat.add_assoc, Nat.add_comm 1 k] using h2)
    refine ⟨src', dst', ?_, hcs, hcd, ?_, ?_⟩
    · simp [relocate, e1, e2, e3, he]
    · intro j
      rw [hdst j]
      by_cases hj : d0 + 1 ≤ j ∧ j < d0 + 1 + n
      · rw [if_pos hj, if_pos (by omega)]
        simp only [update]
        rw [if_neg (by omega)]
        congr 1
        omega
      · rw [if_neg hj]
        simp only [update]
        by_cases e : j = d0
        · subst e; simp [hv]
        · rw [if_neg e, if_neg (by omega)]
    · intro j
      rw [hsrc j]
      by_cases hj : s0 + 1 ≤ j ∧ j < s0 + 1 + n
      · rw [if_pos hj, if_pos (by omega)]
      · rw [if_neg hj]
        simp only [update]
        by_cases e : j = s0
        · subst e; simp
        · rw [if_neg e, if_neg (by omega)]

/-- Closes a goal about one slot after a loop: split every condition, then arithmetic. -/
macro "slots" : tactic => `(tactic| ((repeat' split) <;> (try subst_vars) <;> first | rfl | (exfalso; omega) | (simp_all; done) | (congr 1; omega) | (simp_all; omega)))

theorem shiftUp_ok {α : Type} (i : Nat) (n : Nat) : ∀ (r : Raw α),
    i + n < r.cap → (∀ k < n, (r.slot (i + k)).isSome) → r.slot (i + n) = none →
    ∃ r', shiftUp r i n = .ok r' ∧ r'.cap = r.cap ∧
      ∀ j, r'.slot j = if j = i then none else if i < j ∧ j ≤ i + n then r.slot (j - 1) else r.slot j := by
  induction n with
  | zero =>
    intro r _ _ hnone
    refine ⟨r, rfl, rfl, fun j => ?_⟩
    simp only [Nat.add_zero] at hnone
    by_cases e : j = i
    · subst e; simp [hnone]
    · simp [e]; omega
  | succ n ih =>
    intro r hcap hsome hnone
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp (hsome n (by omega))
    have e1 := Raw.read_ok (by omega) hv
    have e2 := Raw.construct_ok v (r := r) (i := i + n + 1) (by omega) (by simpa [Nat.add_assoc] using hnone)
    let r1 : Raw α := { r with slot := update r.slot (i + n + 1) (some v) }
    have e3 : r1.destroy (i + n) = .ok { r1 with slot := update r1.slot (i + n) none } :=
      Raw.destroy_ok (by simp [r1]; omega) (by simp [r1, update, hv])
    obtain ⟨r', he, hc, hs⟩ := ih { r1 with slot := update r1.slot (i + n) none } (by simp [r1]; omega)
      (by
        intro k hk
        simp only [r1, update]
        rw [if_neg (by omega), if_neg (by omega)]
        exact hsome k (by omega))
      (by simp [update])
    refine ⟨r', ?_, by simpa [r1] using hc, ?_⟩
    · simp [shiftUp, e1, e2, e3, he, r1]
    · intro j
      rw [hs j]
      simp only [r1, update]
      slots

theorem assignUp_ok {α : Type} (i : Nat) (n : Nat) : ∀ (r : Raw α),
    i + n < r.cap → (∀ k ≤ n, (r.slot (i + k)).isSome) →
    ∃ r', assignUp r i n = .ok r' ∧ r'.cap = r.cap ∧
      ∀ j, r'.slot j = if i < j ∧ j ≤ i + n then r.slot (j - 1) else r.slot j := by
  induction n with
  | zero =>
    intro r _ _
    exact ⟨r, rfl, rfl, fun j => by slots⟩
  | succ n ih =>
    intro r hcap hsome
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp (hsome n (by omega))
    have e1 := Raw.read_ok (by omega) hv
    have e2 := Raw.assign_ok v (r := r) (i := i + n + 1) (by omega) (by simpa [Nat.add_assoc] using hsome (n + 1) (by omega))
    obtain ⟨r', he, hc, hs⟩ := ih { r with slot := update r.slot (i + n + 1) (some v) } (by simp; omega)
      (by
        intro k hk
        simp only [update]
        rw [if_neg (by omega)]
        exact hsome k (by omega))
    refine ⟨r', ?_, by simpa using hc, ?_⟩
    · simp [assignUp, e1, e2, he]
    · intro j
      rw [hs j]
      simp only [update]
      slots

theorem assignDown_ok {α : Type} (n : Nat) : ∀ (r : Raw α) (i : Nat),
    i + n < r.cap → (∀ k ≤ n, (r.slot (i + k)).isSome) →
    ∃ r', assignDown r i n = .ok r' ∧ r'.cap = r.cap ∧
      ∀ j, r'.slot j = if i ≤ j ∧ j < i + n then r.slot (j + 1) else r.slot j := by
  induction n with
  | zero =>
    intro r i _ _
    exact ⟨r, rfl, rfl, fun j => by slots⟩
  | succ n ih =>
    intro r i hcap hsome
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp (hsome 1 (by omega))
    have e1 := Raw.read_ok (r := r) (i := i + 1) (by omega) hv
    have e2 := Raw.assign_ok v (r := r) (i := i) (by omega) (by simpa using hsome 0 (by omega))
    obtain ⟨r', he, hc, hs⟩ := ih { r with slot := update r.slot i (some v) } (i + 1) (by simp; omega)
      (by
        intro k hk
        simp only [update]
        rw [if_neg (by omega)]
        simpa [Nat.add_assoc, Nat.add_comm 1 k] using hsome (k + 1) (by omega))
    refine ⟨r', ?_, by simpa using hc, ?_⟩
    · simp [assignDown, e1, e2, he]
    · intro j
      rw [hs j]
      simp only [update]
      slots

theorem destroyN_ok {α : Type} (n : Nat) : ∀ (r : Raw α) (i : Nat),
    i + n ≤ r.cap → (∀ k < n, (r.slot (i + k)).isSome) →
    ∃ r', destroyN r i n = .ok r' ∧ r'.cap = r.cap ∧
      ∀ j, r'.slot j = if i ≤ j ∧ j < i + n then none else r.slot j := by
  induction n with
  | zero =>
    intro r i _ _
    exact ⟨r, rfl, rfl, fun j => by slots⟩
  | succ n ih =>
    intro r i hcap hsome
    have e1 := Raw.destroy_ok (r := r) (i := i) (by omega) (by simpa using hsome 0 (by omega))
    obtain ⟨r', he, hc, hs⟩ := ih { r with slot := update r.slot i none } (i + 1) (by simp; omega)
      (by
        intro k hk
        simp only [update]
        rw [if_neg (by omega)]
        simpa [Nat.add_assoc, Nat.add_comm 1 k] using hsome (k + 1) (by omega))
    refine ⟨r', ?_, by simpa using hc, ?_⟩
    · simp [destroyN, e1, he]
    · intro j
      rw [hs j]
      simp only [update]
      slots

structure Vec (α : Type) where
  raw : Raw α
  size : Nat

namespace Vec

variable {α : Type}

/-- `v` holds `l`. -/
def Rep (v : Vec α) (l : List α) : Prop :=
  v.size = l.length ∧ v.size ≤ v.raw.cap ∧ ∀ i, v.raw.slot i = l[i]?

/-- `grownCapacity`: at least what is required, double the capacity, and a minimum of its own. -/
def grown (minimum cap required : Nat) : Nat := max required (max (cap * 2) minimum)

/-- `emplace`, which `push` calls: in place when there is room; otherwise the value is constructed in
grown storage first, and the others relocate after it. -/
def push (minimum : Nat) (v : Vec α) (x : α) : Res (Vec α) :=
  if v.size < v.raw.cap then do
    let raw ← v.raw.construct v.size x
    pure { raw, size := v.size + 1 }
  else do
    let storage ← (Raw.fresh (grown minimum v.raw.cap (v.size + 1))).construct v.size x
    let (_, storage) ← relocate v.raw storage 0 0 v.size
    pure { raw := storage, size := v.size + 1 }

/-- `pop`: the last value, or none when empty. -/
def pop (v : Vec α) : Res (Vec α × Option α) :=
  if v.size = 0 then pure (v, none)
  else do
    let x ← v.raw.read (v.size - 1)
    let raw ← v.raw.destroy (v.size - 1)
    pure ({ raw, size := v.size - 1 }, some x)

/-- `operator[]`: `TELAR_CHECK(index < size_)`. -/
def get (v : Vec α) (i : Nat) : Res α :=
  if i < v.size then v.raw.read i else .trap

/-- `remove`: `TELAR_CHECK(index < size_)`, then the later values move down and the last slot is
destroyed. -/
def remove (v : Vec α) (i : Nat) : Res (Vec α × α) :=
  if i < v.size then do
    let x ← v.raw.read i
    let raw ← assignDown v.raw i (v.size - 1 - i)
    let raw ← raw.destroy (v.size - 1)
    pure ({ raw, size := v.size - 1 }, x)
  else .trap

/-- `insert`: `TELAR_CHECK(index <= size_)`. At the end it is `emplace`; in full storage the value
is constructed in its slot of grown storage and the others relocate around it; otherwise the later
values shift up, by relocation for a relocatable type and by move assignment for any other. -/
def insert (minimum : Nat) (relocatable : Bool) (v : Vec α) (i : Nat) (x : α) : Res (Vec α) :=
  if v.size < i then .trap
  else if i = v.size then v.push minimum x
  else if v.size = v.raw.cap then do
    let storage ← (Raw.fresh (grown minimum v.raw.cap (v.size + 1))).construct i x
    let (raw, storage) ← relocate v.raw storage 0 0 i
    let (_, storage) ← relocate raw storage i (i + 1) (v.size - i)
    pure { raw := storage, size := v.size + 1 }
  else if relocatable then do
    let raw ← shiftUp v.raw i (v.size - i)
    let raw ← raw.construct i x
    pure { raw, size := v.size + 1 }
  else do
    let last ← v.raw.read (v.size - 1)
    let raw ← v.raw.construct v.size last
    let raw ← assignUp raw i (v.size - 1 - i)
    let raw ← raw.assign i x
    pure { raw, size := v.size + 1 }

/-- `truncate`: the values past `count` are destroyed. -/
def truncate (v : Vec α) (count : Nat) : Res (Vec α) :=
  if v.size ≤ count then pure v
  else do
    let raw ← destroyN v.raw count (v.size - count)
    pure { raw, size := count }

/-- `reserve`: storage of at least `count` values, the values relocated to it. -/
def reserve (v : Vec α) (count : Nat) : Res (Vec α) :=
  if count ≤ v.raw.cap then pure v
  else do
    let (_, storage) ← relocate v.raw (Raw.fresh count) 0 0 v.size
    pure { raw := storage, size := v.size }


/-! ## The operations against the list they hold -/

theorem Rep.slot_lt {v : Vec α} {l : List α} (h : v.Rep l) {i : Nat} (hi : i < v.size) :
    (v.raw.slot i).isSome := by
  obtain ⟨hs, _, hl⟩ := h
  rw [hl i]
  simp [List.getElem?_eq_getElem (show i < l.length by omega)]

theorem Rep.slot_ge {v : Vec α} {l : List α} (h : v.Rep l) {i : Nat} (hi : v.size ≤ i) :
    v.raw.slot i = none := by
  obtain ⟨hs, _, hl⟩ := h
  rw [hl i]
  exact List.getElem?_eq_none (by omega)

theorem grown_ge (minimum cap required : Nat) : required ≤ grown minimum cap required := by
  unfold grown; omega

/-- `push` appends. -/
theorem push_rep {v : Vec α} {l : List α} (h : v.Rep l) (minimum : Nat) (x : α) :
    ∃ v', v.push minimum x = .ok v' ∧ v'.Rep (l ++ [x]) := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  unfold push
  by_cases room : v.size < v.raw.cap
  · rw [if_pos room]
    rw [Raw.construct_ok x room (hrep.slot_ge (Nat.le_refl _))]
    refine ⟨_, rfl, ?_, ?_, ?_⟩
    · simp [hs]
    · show v.size + 1 ≤ v.raw.cap; omega
    · intro i
      simp only [update]
      rw [hl i]
      by_cases e : i = v.size
      · subst e; rw [if_pos rfl, List.getElem?_append_right (by omega)]; simp [hs]
      · rw [if_neg e]
        by_cases lt : i < l.length
        · rw [List.getElem?_append_left lt]
        · rw [List.getElem?_eq_none (by omega), List.getElem?_eq_none (by simp; omega)]
  · rw [if_neg room]
    let cap := grown minimum v.raw.cap (v.size + 1)
    have hcap : v.size + 1 ≤ cap := grown_ge _ _ _
    rw [Raw.construct_ok x (r := Raw.fresh cap) (by simp [Raw.fresh]; omega) rfl]
    obtain ⟨src', dst', he, -, hcd, hdst, -⟩ := relocate_ok v.size v.raw
      { (Raw.fresh cap : Raw α) with slot := update (Raw.fresh cap : Raw α).slot v.size (some x) } 0 0
      (fun k hk => ⟨by omega, by simpa using hrep.slot_lt hk⟩)
      (fun k hk => ⟨by simp [Raw.fresh]; omega, by simp [update, Raw.fresh]; omega⟩)
    simp only [Res.ok_bind, he, Res.pure_eq]
    refine ⟨_, rfl, ?_, ?_, ?_⟩
    · simp [hs]
    · simp [hcd, Raw.fresh]; omega
    · intro i
      rw [hdst i]
      by_cases lt : i < v.size
      · rw [if_pos ⟨Nat.zero_le _, by omega⟩, List.getElem?_append_left (by omega)]
        simp [hl i]
      · rw [if_neg (by omega)]
        simp only [update, Raw.fresh]
        by_cases e : i = v.size
        · subst e; rw [if_pos rfl, List.getElem?_append_right (by omega)]; simp [hs]
        · rw [if_neg e, List.getElem?_eq_none (by simp; omega)]

/-- `pop` removes and returns the last value. -/
theorem pop_rep {v : Vec α} {l : List α} (h : v.Rep l) :
    ∃ v' o, v.pop = .ok (v', o) ∧ v'.Rep l.dropLast ∧ o = l.getLast? := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  unfold pop
  by_cases z : v.size = 0
  · rw [if_pos z]
    have : l = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst this
    exact ⟨v, none, rfl, hrep, rfl⟩
  · rw [if_neg z]
    obtain ⟨x, hx⟩ := Option.isSome_iff_exists.mp (hrep.slot_lt (i := v.size - 1) (by omega))
    rw [Raw.read_ok (by omega) hx, Raw.destroy_ok (by omega) (by simp [hx])]
    refine ⟨_, some x, rfl, ⟨?_, ?_, ?_⟩, ?_⟩
    · simp [hs]
    · simp; omega
    · intro i
      simp only [update]
      rw [List.getElem?_dropLast]
      by_cases e : i = v.size - 1
      · rw [if_pos e, if_neg (by omega)]
      · rw [if_neg e, hl i]
        by_cases lt : i < l.length - 1
        · rw [if_pos lt]
        · rw [if_neg lt, List.getElem?_eq_none (by omega)]
    · rw [List.getLast?_eq_getElem?, ← hl, ← hs, hx]

/-- `operator[]` reads the value at an index within the size, and traps past it. -/
theorem get_rep {v : Vec α} {l : List α} (h : v.Rep l) (i : Nat) :
    (i < l.length → ∃ x, v.get i = .ok x ∧ l[i]? = some x) ∧ (l.length ≤ i → v.get i = .trap) := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  constructor
  · intro hi
    obtain ⟨x, hx⟩ := Option.isSome_iff_exists.mp (hrep.slot_lt (i := i) (by omega))
    refine ⟨x, ?_, by rw [← hl, hx]⟩
    unfold get
    rw [if_pos (by omega), Raw.read_ok (by omega) hx]
  · intro hi
    unfold get
    rw [if_neg (by omega)]

/-- `remove` returns the value at an index within the size and erases it, and traps past it. -/
theorem remove_rep {v : Vec α} {l : List α} (h : v.Rep l) (i : Nat) :
    (i < l.length → ∃ v' x, v.remove i = .ok (v', x) ∧ v'.Rep (l.eraseIdx i) ∧ l[i]? = some x) ∧
      (l.length ≤ i → v.remove i = .trap) := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  constructor
  · intro hi
    obtain ⟨x, hx⟩ := Option.isSome_iff_exists.mp (hrep.slot_lt (i := i) (by omega))
    obtain ⟨r1, he1, hc1, hs1⟩ := assignDown_ok (v.size - 1 - i) v.raw i (by omega)
      (fun k hk => hrep.slot_lt (by omega))
    have hlast : (r1.slot (v.size - 1)).isSome := by
      rw [hs1]
      by_cases a : i ≤ v.size - 1 ∧ v.size - 1 < i + (v.size - 1 - i)
      · omega
      · rw [if_neg a]; exact hrep.slot_lt (by omega)
    unfold remove
    rw [if_pos (by omega), Raw.read_ok (by omega) hx]
    simp only [Res.ok_bind, he1, Raw.destroy_ok (show v.size - 1 < r1.cap by omega) hlast, Res.pure_eq]
    refine ⟨_, x, rfl, ⟨?_, ?_, ?_⟩, by rw [← hl, hx]⟩
    · simp [List.length_eraseIdx, show i < l.length by omega, hs]
    · simp; omega
    · intro j
      simp only [update]
      rw [List.getElem?_eraseIdx, hs1 j]
      by_cases e : j = v.size - 1
      · rw [if_pos e]
        subst e
        rw [if_neg (by omega), List.getElem?_eq_none (by omega)]
      · rw [if_neg e]
        by_cases lt : j < i
        · rw [if_neg (by omega), if_pos lt, hl]
        · rw [if_neg lt]
          by_cases m : i ≤ j ∧ j < i + (v.size - 1 - i)
          · rw [if_pos m, hl]
          · rw [if_neg m, hl, List.getElem?_eq_none (by omega), List.getElem?_eq_none (by omega)]
  · intro hi
    unfold remove
    rw [if_neg (by omega)]

/-- `truncate` keeps the first `count` values. -/
theorem truncate_rep {v : Vec α} {l : List α} (h : v.Rep l) (count : Nat) :
    ∃ v', v.truncate count = .ok v' ∧ v'.Rep (l.take count) := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  unfold truncate
  by_cases le : v.size ≤ count
  · rw [if_pos le]
    refine ⟨v, rfl, ?_⟩
    rw [List.take_of_length_le (by omega)]
    exact hrep
  · rw [if_neg le]
    obtain ⟨r1, he1, hc1, hs1⟩ := destroyN_ok (v.size - count) v.raw count (by omega)
      (fun k hk => hrep.slot_lt (by omega))
    simp only [he1, Res.ok_bind, Res.pure_eq]
    refine ⟨_, rfl, ?_, ?_, ?_⟩
    · simp [List.length_take]; omega
    · simp; omega
    · intro j
      rw [hs1 j, List.getElem?_take]
      by_cases lt : j < count
      · rw [if_neg (by omega), if_pos lt, hl]
      · rw [if_neg lt]
        by_cases m : count ≤ j ∧ j < count + (v.size - count)
        · rw [if_pos m]
        · rw [if_neg m, hl, List.getElem?_eq_none (by omega)]

/-- `reserve` keeps the values, in storage of at least `count`. -/
theorem reserve_rep {v : Vec α} {l : List α} (h : v.Rep l) (count : Nat) :
    ∃ v', v.reserve count = .ok v' ∧ v'.Rep l ∧ count ≤ v'.raw.cap := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  unfold reserve
  by_cases le : count ≤ v.raw.cap
  · rw [if_pos le]
    exact ⟨v, rfl, hrep, le⟩
  · rw [if_neg le]
    obtain ⟨src', dst', he, -, hcd, hdst, -⟩ := relocate_ok v.size v.raw (Raw.fresh count) 0 0
      (fun k hk => ⟨by omega, by simpa using hrep.slot_lt hk⟩)
      (fun k hk => ⟨by simp [Raw.fresh]; omega, rfl⟩)
    simp only [he, Res.ok_bind, Res.pure_eq]
    refine ⟨_, rfl, ⟨hs, ?_, ?_⟩, ?_⟩
    · simp [hcd, Raw.fresh]; omega
    · intro j
      rw [hdst j]
      by_cases lt : j < v.size
      · rw [if_pos ⟨Nat.zero_le _, by omega⟩]; simp [hl]
      · rw [if_neg (by omega)]; simp [Raw.fresh, hl, List.getElem?_eq_none (show l.length ≤ j by omega)]
    · simp [hcd, Raw.fresh]

/-- `insert` puts the value before the one at an index within the size, or at the end, whichever
path it takes, and traps past the size. -/
theorem insert_rep {v : Vec α} {l : List α} (h : v.Rep l) (minimum : Nat) (relocatable : Bool) (i : Nat) (x : α) :
    (i ≤ l.length → ∃ v', v.insert minimum relocatable i x = .ok v' ∧ v'.Rep (l.insertIdx i x)) ∧
      (l.length < i → v.insert minimum relocatable i x = .trap) := by
  have hrep := h
  obtain ⟨hs, hc, hl⟩ := h
  have hins : ∀ j, (l.insertIdx i x)[j]? = if j < i then l[j]? else if j = i then (if j ≤ l.length then some x else none) else l[j - 1]? :=
    fun j => List.getElem?_insertIdx
  have hlen : i ≤ l.length → (l.insertIdx i x).length = l.length + 1 := by
    intro hi; rw [List.length_insertIdx, if_pos hi]
  refine ⟨fun hi => ?_, fun hi => ?_⟩
  · unfold insert
    rw [if_neg (by omega)]
    by_cases at_end : i = v.size
    · rw [if_pos at_end]
      obtain ⟨v', he, hr⟩ := push_rep hrep minimum x
      refine ⟨v', he, ?_⟩
      obtain ⟨hs', hc', hl'⟩ := hr
      refine ⟨by rw [hlen hi]; simpa using hs', hc', fun j => ?_⟩
      rw [hl', hins j]
      by_cases lt : j < l.length
      · rw [List.getElem?_append_left lt, if_pos (by omega)]
      · rw [List.getElem?_append_right (by omega), if_neg (by omega)]
        by_cases e : j = i
        · rw [if_pos e, if_pos (by omega)]; simp [show j - l.length = 0 by omega]
        · rw [if_neg e, List.getElem?_eq_none (show l.length ≤ j - 1 by omega)]
          simp; omega
    · rw [if_neg at_end]
      by_cases full : v.size = v.raw.cap
      · rw [if_pos full]
        let cap := grown minimum v.raw.cap (v.size + 1)
        have hcap : v.size + 1 ≤ cap := grown_ge _ _ _
        rw [Raw.construct_ok x (r := Raw.fresh cap) (i := i) (by simp [Raw.fresh]; omega) rfl]
        let s0 : Raw α := { (Raw.fresh cap : Raw α) with slot := update (Raw.fresh cap : Raw α).slot i (some x) }
        obtain ⟨r1, s1, he1, hc1, hcs1, hd1, hr1⟩ := relocate_ok i v.raw s0 0 0
          (fun k hk => ⟨by omega, by simpa using hrep.slot_lt (i := k) (by omega)⟩)
          (fun k hk => ⟨by simp [s0, Raw.fresh]; omega, by simp [s0, update, Raw.fresh]; omega⟩)
        obtain ⟨r2, s2, he2, -, hcs2, hd2, -⟩ := relocate_ok (v.size - i) r1 s1 i (i + 1)
          (fun k hk => ⟨by omega, by rw [hr1]; rw [if_neg (by omega)]; exact hrep.slot_lt (by omega)⟩)
          (fun k hk => ⟨by rw [hcs1]; simp [s0, Raw.fresh]; omega, by
            rw [hd1]; rw [if_neg (by omega)]; simp [s0, update, Raw.fresh]; omega⟩)
        have he1' : relocate v.raw { cap := (Raw.fresh cap : Raw α).cap, slot := update (Raw.fresh cap : Raw α).slot i (some x) } 0 0 i = .ok (r1, s1) := he1
        simp only [he1', he2, Res.ok_bind, Res.pure_eq]
        refine ⟨_, rfl, ⟨by show v.size + 1 = _; rw [hlen hi]; omega, by simp [hcs2, hcs1, s0, Raw.fresh]; omega, fun j => ?_⟩⟩
        rw [hd2 j, hins j]
        by_cases a : i + 1 ≤ j ∧ j < i + 1 + (v.size - i)
        · rw [if_pos a, hr1, if_neg (by omega), hl, if_neg (by omega), if_neg (by omega)]
          congr 1; omega
        · rw [if_neg a, hd1 j]
          by_cases b : 0 ≤ j ∧ j < 0 + i
          · rw [if_pos b, hl, if_pos (by omega)]; simp
          · rw [if_neg b]
            simp only [s0, update, Raw.fresh]
            by_cases e : j = i
            · rw [if_pos e, if_neg (by omega), if_pos e, if_pos (by omega)]
            · rw [if_neg e, if_neg (by omega), if_neg e, List.getElem?_eq_none (show l.length ≤ j - 1 by omega)]
      · rw [if_neg full]
        have room : v.size < v.raw.cap := by omega
        cases relocatable with
        | true =>
          rw [if_pos rfl]
          obtain ⟨r1, he1, hc1, hs1⟩ := shiftUp_ok i (v.size - i) v.raw (by omega)
            (fun k hk => hrep.slot_lt (by omega)) (hrep.slot_ge (by omega))
          have hfree : r1.slot i = none := by rw [hs1, if_pos rfl]
          simp only [he1, Res.ok_bind]
          rw [Raw.construct_ok x (by omega) hfree]
          refine ⟨_, rfl, ⟨by show v.size + 1 = _; rw [hlen hi]; omega, by simp [hc1]; omega, fun j => ?_⟩⟩
          simp only [update]
          rw [hins j]
          by_cases e : j = i
          · rw [if_pos e, if_neg (by omega), if_pos e, if_pos (by omega)]
          · rw [if_neg e, hs1 j, if_neg e, if_neg e]
            by_cases lt : j < i
            · rw [if_neg (by omega), if_pos lt, hl]
            · rw [if_neg lt]
              by_cases m : i < j ∧ j ≤ i + (v.size - i)
              · rw [if_pos m, hl]
              · rw [if_neg m, hl, List.getElem?_eq_none (by omega), List.getElem?_eq_none (by omega)]
        | false =>
          rw [if_neg (by simp)]
          obtain ⟨last, hlast⟩ := Option.isSome_iff_exists.mp (hrep.slot_lt (i := v.size - 1) (by omega))
          rw [Raw.read_ok (by omega) hlast]
          simp only [Res.ok_bind]
          rw [Raw.construct_ok last (by omega) (hrep.slot_ge (Nat.le_refl _))]
          let r0 : Raw α := { v.raw with slot := update v.raw.slot v.size (some last) }
          obtain ⟨r1, he1, hc1, hs1⟩ := assignUp_ok i (v.size - 1 - i) r0 (by simp [r0]; omega)
            (fun k hk => by
              simp only [r0, update]
              rw [if_neg (by omega)]
              exact hrep.slot_lt (by omega))
          have hold : (r1.slot i).isSome := by
            rw [hs1, if_neg (by omega)]
            simp only [r0, update]
            rw [if_neg (by omega)]
            exact hrep.slot_lt (by omega)
          have he1' : assignUp { cap := v.raw.cap, slot := update v.raw.slot v.size (some last) } i (v.size - 1 - i) = .ok r1 := he1
          simp only [Res.ok_bind, he1']
          rw [Raw.assign_ok x (by simp [hc1, r0]; omega) hold]
          refine ⟨_, rfl, ⟨by show v.size + 1 = _; rw [hlen hi]; omega, by simp [hc1, r0]; omega, fun j => ?_⟩⟩
          simp only [update]
          rw [hins j]
          by_cases e : j = i
          · rw [if_pos e, if_neg (by omega), if_pos e, if_pos (by omega)]
          · rw [if_neg e, hs1 j, if_neg e]
            simp only [r0, update]
            by_cases lt : j < i
            · rw [if_neg (by omega), if_neg (by omega), if_pos lt, hl]
            · rw [if_neg lt]
              by_cases m : i < j ∧ j ≤ i + (v.size - 1 - i)
              · rw [if_pos m, if_neg (by omega), hl]
              · rw [if_neg m]
                by_cases z : j = v.size
                · rw [if_pos z]
                  rw [hl] at hlast
                  rw [show j - 1 = v.size - 1 by omega, hlast]
                · rw [if_neg z, hl, List.getElem?_eq_none (by omega), List.getElem?_eq_none (by omega)]
  · unfold insert
    rw [if_pos (by omega)]

end Vec

end TbcDs
