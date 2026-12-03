import TbcDs.Map

/-!
# `ds::Map`'s iteration

`Map::Iterator` (lib/base/ds/ds.cppm) holds a pointer to a control byte and one to the entry of the
same slot. Here it is the slot's index, its position: a full slot below `mask`, or `mask` itself, the
sentinel, which is where `end()` points. `skip` moves past every empty or removed slot, as
`Iterator::skip()` does, so that it stops at a full slot or at the sentinel; `begin` is `skip 0`;
`next`, `operator++`, traps at the sentinel and otherwise skips from the slot after; `get`,
`operator*`, traps at the sentinel. The empty map's control bytes are `empty_group`, whose first byte
is the sentinel: its `mask` is 0, and `begin` is the end.

What is proven, from `Inv` and `NoSentinel` (`Map.lean`: no slot below `mask` holds the sentinel's
byte, which `Inv` does not say, and which every map the C++ builds keeps, as `MapAt` states):
- `skip_pos`: from a slot at most `mask`, `skip` stops at a position, a full slot or the end, past
  only empty and removed slots (`skip_spec`); `skip_run`: skipping a run of empty or removed slots
  first, as the C++ loop does a group at a time (`Group::leadingEmptyOrRemoved`), stops at the same
  place; `run_le`: such a run from a slot at most `mask` ends at the sentinel at the latest.
- `visits_eq`: the positions a loop from `begin` visits, `next` after each until the end, are the
  full slots in increasing order (`visits_sorted`, so each once), as many as `fullCount`, the
  `Map`'s `size_` (`visits_length`); `loop_items`: such a loop, `get` at each, neither traps nor
  reaches undefined behavior and yields `items`, whose entries are exactly those the map holds
  (`items_holds`), with no key twice when keys are unique (`items_keys`).
-/

namespace TbcDs

namespace MapM

open TbcCore (Res)

variable {κ ν : Type}

/-- `skip`, through at most `n` more slots. -/
def skipN (m : MapM κ ν) : Nat → Nat → Nat
  | 0, p => p
  | n + 1, p => if (m.control p).isFree then m.skipN n (p + 1) else p

/-- `Iterator::skip()`: from slot `p`, past every empty or removed slot, to the first full slot or the
sentinel. -/
def skip (m : MapM κ ν) (p : Nat) : Nat := m.skipN (m.mask - p) p

/-- `begin()`: the first full slot, or the end. -/
def begin (m : MapM κ ν) : Nat := m.skip 0

/-- A position of an iterator: a full slot below `mask`, or `mask`, the sentinel, where `end()` is. -/
def Pos (m : MapM κ ν) (p : Nat) : Prop := p = m.mask ∨ (p < m.mask ∧ (m.control p).isFull = true)

/-- `operator++`: it traps at the sentinel; else the next full slot, or the end. -/
def next (m : MapM κ ν) (p : Nat) : Res Nat :=
  if m.control p = .sentinel then .trap else .ok (m.skip (p + 1))

/-- `operator*` and `operator->`: the entry of the slot; it traps at the sentinel. -/
def get (m : MapM κ ν) (p : Nat) : Res (κ × ν) :=
  if m.control p = .sentinel then .trap else
    match m.entries p with
    | some e => .ok e
    | none => .ub

/-- The positions a loop from `p` visits, `next` after each, until the end, through `n` of them. -/
def walk (m : MapM κ ν) : Nat → Nat → List Nat
  | 0, _ => []
  | n + 1, p => if p < m.mask then p :: m.walk n (m.skip (p + 1)) else []

/-- What a loop from `p` that reads `get` at each position yields, `next` after each, until the end, as
`for (auto it = map.begin(); it != map.end(); ++it)` does, through `n` positions. -/
def loop (m : MapM κ ν) : Nat → Nat → Res (List (κ × ν))
  | 0, _ => .ok []
  | n + 1, p =>
    if p = m.mask then .ok [] else do
      let e ← m.get p
      let q ← m.next p
      let rest ← m.loop n q
      pure (e :: rest)

/-- The positions a loop from `begin` visits. -/
def visits (m : MapM κ ν) : List Nat := m.walk m.mask m.begin

/-- The entries of those positions, in the order a loop visits them. -/
def items (m : MapM κ ν) : List (κ × ν) := m.visits.filterMap m.entries

/-! ## `skip` -/

theorem skipN_spec (m : MapM κ ν) : ∀ n p, p ≤ m.skipN n p ∧ m.skipN n p ≤ p + n ∧
    (m.skipN n p < p + n → (m.control (m.skipN n p)).isFree = false) ∧
    ∀ j, p ≤ j → j < m.skipN n p → (m.control j).isFree = true
  | 0, p => ⟨Nat.le_refl _, by simp [skipN], by simp [skipN], fun j h1 h2 => by simp [skipN] at h2; omega⟩
  | n + 1, p => by
    simp only [skipN]
    by_cases h : (m.control p).isFree = true
    · rw [ite_eq_left h]
      obtain ⟨a, b, c, d⟩ := skipN_spec m n (p + 1)
      refine ⟨by omega, by omega, fun lt => c (by omega), fun j h1 h2 => ?_⟩
      by_cases e : j = p
      · subst e; exact h
      · exact d j (by omega) h2
    · rw [ite_eq_right h]
      exact ⟨Nat.le_refl _, by omega, fun _ => by simpa using h, fun j h1 h2 => by omega⟩

/-- `skip` stops at once at a slot that is neither empty nor removed. -/
theorem skip_stop {m : MapM κ ν} {p : Nat} (h : (m.control p).isFree = false) : m.skip p = p := by
  unfold skip
  cases e : m.mask - p with
  | zero => rfl
  | succ n => simp only [skipN, h, Bool.false_eq_true, ite_false]

/-- At an empty or removed slot below `mask`, `skip` goes on from the next. -/
theorem skip_step {m : MapM κ ν} {p : Nat} (hp : p < m.mask) (h : (m.control p).isFree = true) :
    m.skip p = m.skip (p + 1) := by
  unfold skip
  rw [show m.mask - p = (m.mask - (p + 1)) + 1 by omega]
  simp only [skipN, h, ite_true]

theorem skip_mask (m : MapM κ ν) : m.skip m.mask = m.mask := by simp [skip, skipN]

/-- From a slot at most `mask`, `skip` stops at most at `mask`, past only empty and removed slots,
and at a slot neither empty nor removed unless at `mask`. -/
theorem skip_spec (m : MapM κ ν) {p : Nat} (hp : p ≤ m.mask) :
    p ≤ m.skip p ∧ m.skip p ≤ m.mask ∧ (m.skip p < m.mask → (m.control (m.skip p)).isFree = false) ∧
      ∀ j, p ≤ j → j < m.skip p → (m.control j).isFree = true := by
  obtain ⟨a, b, c, d⟩ := skipN_spec m (m.mask - p) p
  exact ⟨a, by unfold skip; omega, fun lt => c (by unfold skip at lt; omega), d⟩

theorem isFree_false_full {m : MapM κ ν} (ns : m.NoSentinel) {i : Nat} (hi : i < m.mask)
    (h : (m.control i).isFree = false) : (m.control i).isFull = true := by
  have := ns i hi
  revert h this
  cases m.control i <;> simp [Ctrl.isFree, Ctrl.isFull]

theorem full_not_free {c : Ctrl} (h : c.isFull = true) : c.isFree = false := by
  cases c <;> simp_all [Ctrl.isFree, Ctrl.isFull]

/-- **`skip` stops at a position**: from a slot at most `mask`, at a full slot or at the end. -/
theorem skip_pos {m : MapM κ ν} (ns : m.NoSentinel) {p : Nat} (hp : p ≤ m.mask) : m.Pos (m.skip p) := by
  obtain ⟨-, le, stop, -⟩ := skip_spec m hp
  by_cases e : m.skip p = m.mask
  · exact Or.inl e
  · exact Or.inr ⟨by omega, isFree_false_full ns (by omega) (stop (by omega))⟩

/-- A run of `r` empty or removed slots from `q` ends at the sentinel at the latest. -/
theorem run_le {m : MapM κ ν} (inv : m.Inv) {q r : Nat} (hq : q ≤ m.mask)
    (h : ∀ j < r, (m.control (q + j)).isFree = true) : q + r ≤ m.mask := by
  refine Nat.le_of_not_lt fun lt => ?_
  have := h (m.mask - q) (by omega)
  rw [show q + (m.mask - q) = m.mask by omega, inv.2.1] at this
  cases this

/-- **Skipping a run first stops at the same place**: past `r` empty or removed slots from `q`, `skip`
stops where it does from `q`. -/
theorem skip_run {m : MapM κ ν} (inv : m.Inv) {q : Nat} (hq : q ≤ m.mask) :
    ∀ r, (∀ j < r, (m.control (q + j)).isFree = true) → m.skip (q + r) = m.skip q
  | 0, _ => rfl
  | r + 1, h => by
    have le := run_le inv hq h
    rw [← skip_run inv hq r fun j hj => h j (by omega), show q + (r + 1) = q + r + 1 by omega]
    exact (skip_step (by omega) (h r (by omega))).symm

/-! ## Loops from `begin` -/

/-- The full slots from `p` on, in increasing order. -/
def fullFrom (m : MapM κ ν) (p : Nat) : List Nat := (List.range' p (m.mask - p)).filter fun i => (m.control i).isFull

theorem next_full {m : MapM κ ν} {p : Nat} (hf : (m.control p).isFull = true) : m.next p = .ok (m.skip (p + 1)) := by
  have : m.control p ≠ .sentinel := fun e => by rw [e] at hf; cases hf
  simp [next, this]

theorem get_full {m : MapM κ ν} (inv : m.Inv) {p : Nat} (hp : p < m.mask) (hf : (m.control p).isFull = true) :
    ∃ e, m.entries p = some e ∧ m.get p = .ok e := by
  have : m.control p ≠ .sentinel := fun e => by rw [e] at hf; cases hf
  obtain ⟨e, he⟩ := Option.isSome_iff_exists.mp (inv.2.2.2 p hp hf)
  exact ⟨e, he, by simp [get, this, he]⟩

/-- The loop from where `skip` stops from `p` visits the full slots from `p` on, and yields their
entries, given positions enough. -/
theorem walk_loop {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) :
    ∀ d p n, m.mask - p = d → p ≤ m.mask → m.mask - p ≤ n →
      m.walk n (m.skip p) = m.fullFrom p ∧ m.loop n (m.skip p) = .ok ((m.fullFrom p).filterMap m.entries)
  | 0, p, n, hd, hp, _ => by
    have e : p = m.mask := by omega
    subst e
    rw [skip_mask]
    have hf : m.fullFrom m.mask = [] := by simp [fullFrom]
    rw [hf]
    cases n with
    | zero => exact ⟨rfl, rfl⟩
    | succ n => exact ⟨by simp [walk], by simp [loop]⟩
  | d + 1, p, n, hd, hp, hn => by
    have hlt : p < m.mask := by omega
    have hr : m.fullFrom p =
        if (m.control p).isFull then p :: m.fullFrom (p + 1) else m.fullFrom (p + 1) := by
      simp only [fullFrom]
      rw [show m.mask - p = (m.mask - (p + 1)) + 1 by omega, List.range'_succ, List.filter_cons]
    obtain ⟨ih1, ih2⟩ := walk_loop inv ns d (p + 1) (n - 1) (by omega) (by omega) (by omega)
    by_cases hfree : (m.control p).isFree = true
    · have nf : (m.control p).isFull = false := by
        cases h : (m.control p).isFull
        · rfl
        · rw [full_not_free h] at hfree; cases hfree
      rw [skip_step hlt hfree, hr, nf]
      simp only [Bool.false_eq_true, ite_false]
      obtain ⟨ih1', ih2'⟩ := walk_loop inv ns d (p + 1) n (by omega) (by omega) (by omega)
      exact ⟨ih1', ih2'⟩
    · have hfree' : (m.control p).isFree = false := by simpa using hfree
      have hf := isFree_false_full ns hlt hfree'
      rw [skip_stop hfree', hr, hf]
      obtain ⟨e, he, hg⟩ := get_full inv hlt hf
      obtain ⟨n', rfl⟩ : ∃ n', n = n' + 1 := ⟨n - 1, by omega⟩
      simp only [Nat.add_sub_cancel] at ih1 ih2
      refine ⟨by simp only [walk, hlt, ite_true, ih1], ?_⟩
      simp only [loop, Nat.ne_of_lt hlt, ite_false, hg, next_full hf, Res.ok_bind, ih2, Res.pure_eq, ite_true,
        List.filterMap_cons, he]

/-- **A loop from `begin` visits the full slots**, in increasing order. -/
theorem visits_eq {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) :
    m.visits = (List.range m.mask).filter fun i => (m.control i).isFull := by
  have := (walk_loop inv ns m.mask 0 m.mask (by omega) (Nat.zero_le _) (by omega)).1
  rw [visits, begin, this, fullFrom, Nat.sub_zero, List.range_eq_range']

theorem mem_visits {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) {i : Nat} :
    i ∈ m.visits ↔ i < m.mask ∧ (m.control i).isFull = true := by
  rw [visits_eq inv ns, List.mem_filter, List.mem_range]

/-- Each position once, in increasing order. -/
theorem visits_sorted {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) : m.visits.Pairwise (· < ·) := by
  rw [visits_eq inv ns]
  exact List.pairwise_lt_range.filter _

theorem countBelow_filter (p : Nat → Bool) : ∀ n, countBelow p n = ((List.range n).filter p).length
  | 0 => rfl
  | n + 1 => by
    rw [countBelow, countBelow_filter p n, List.range_succ, List.filter_append, List.length_append]
    cases h : p n <;> simp [h]

/-- As many positions as full slots, which `size_` counts. -/
theorem visits_length {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) : m.visits.length = m.fullCount := by
  rw [visits_eq inv ns, fullCount, countBelow_filter]

/-- **A loop from `begin` yields the items**: it neither traps nor reaches undefined behavior. -/
theorem loop_items {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) : m.loop m.mask m.begin = .ok m.items := by
  have h := walk_loop inv ns m.mask 0 m.mask (by omega) (Nat.zero_le _) (by omega)
  rw [begin, h.2, items, visits, begin, h.1]

/-- **The items are what the map holds.** -/
theorem items_holds [DecidableEq κ] {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) (k : κ) (v : ν) :
    (k, v) ∈ m.items ↔ m.Holds k v := by
  rw [items, List.mem_filterMap]
  constructor
  · rintro ⟨i, hi, he⟩
    obtain ⟨lt, hf⟩ := (mem_visits inv ns).mp hi
    exact ⟨i, lt, hf, he⟩
  · rintro ⟨i, lt, hf, he⟩
    exact ⟨i, (mem_visits inv ns).mpr ⟨lt, hf⟩, he⟩

/-- **One item per full slot.** -/
theorem items_length {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) : m.items.length = m.fullCount := by
  rw [← visits_length inv ns, items]
  have hs : ∀ i ∈ m.visits, (m.entries i).isSome = true := fun i hi => by
    obtain ⟨lt, hf⟩ := (mem_visits inv ns).mp hi
    exact inv.2.2.2 i lt hf
  clear inv ns
  generalize m.visits = l at hs ⊢
  induction l with
  | nil => rfl
  | cons i rest ih =>
    obtain ⟨e, he⟩ := Option.isSome_iff_exists.mp (hs i List.mem_cons_self)
    rw [List.filterMap_cons, he, List.length_cons, List.length_cons, ih fun j hj => hs j (List.mem_cons_of_mem _ hj)]

/-- **No key twice**, when no two full slots hold one key. -/
theorem items_keys [DecidableEq κ] {m : MapM κ ν} (inv : m.Inv) (ns : m.NoSentinel) (u : m.Unique) : (m.items.map Prod.fst).Nodup := by
  rw [List.Nodup, List.pairwise_map, items]
  refine List.Pairwise.filterMap (R := fun i j => i ∈ m.visits ∧ j ∈ m.visits ∧ i ≠ j) m.entries ?_ ?_
  · rintro i j ⟨hi, hj, ne⟩ ⟨k, v⟩ he ⟨k', w⟩ he' ek
    obtain ⟨lti, fi⟩ := (mem_visits inv ns).mp hi
    obtain ⟨ltj, fj⟩ := (mem_visits inv ns).mp hj
    subst ek
    exact ne (u i lti j ltj k v w fi fj he he')
  · exact (visits_sorted inv ns).imp_of_mem fun hi hj lt => ⟨hi, hj, Nat.ne_of_lt lt⟩

end MapM

end TbcDs
