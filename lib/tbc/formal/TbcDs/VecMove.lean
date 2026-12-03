import TbcDs.Vec

/-!
# `ds::Vec`'s move assignment against its specification

`operator=(Vec&&)` (lib/base/ds/ds.cppm), as `TbcDs/Vec.lean` models the other operations: step by step
over raw storage. With the same allocator, the target's values are destroyed and its storage returned
(`release`), and it takes the source's storage and values. With another allocator, storage goes back to the
allocator it came from, so the target is cleared, reserves the source's size, and each value is moved into
it, first to last, before the source is released. Either way the source is left empty, with no storage.
Self-assignment, `this == &other`, changes nothing; two models of two objects cannot state it, and the heap
proof (`TbcHeap/VecMove.lean`) handles it.

`moveAssign_rep` proves that the target holds the source's list and the source none, and the capacity each
path leaves.
-/

namespace TbcDs

open TbcCore

/-- The loop of a move between allocators: the values at `[i, i + n)` of `src` constructed at the same
slots of `dst`, first to last. The source keeps them, as a moved-from `int` does, until it is released. -/
def moveEach {α : Type} (src dst : Raw α) (i : Nat) : Nat → Res (Raw α)
  | 0 => .ok dst
  | n + 1 => do
    let x ← src.read i
    let dst ← dst.construct i x
    moveEach src dst (i + 1) n

theorem moveEach_ok {α : Type} (n : Nat) : ∀ (src dst : Raw α) (i : Nat),
    (∀ k < n, i + k < src.cap ∧ (src.slot (i + k)).isSome) →
    (∀ k < n, i + k < dst.cap ∧ dst.slot (i + k) = none) →
    ∃ dst', moveEach src dst i n = .ok dst' ∧ dst'.cap = dst.cap ∧
      ∀ j, dst'.slot j = if i ≤ j ∧ j < i + n then src.slot j else dst.slot j := by
  induction n with
  | zero =>
    intro src dst i _ _
    exact ⟨dst, rfl, rfl, fun j => by rw [ite_eq_right (by omega)]⟩
  | succ n ih =>
    intro src dst i hs hd
    obtain ⟨hs0, hsv⟩ := hs 0 (by omega)
    obtain ⟨hd0, hdv⟩ := hd 0 (by omega)
    simp only [Nat.add_zero] at hs0 hsv hd0 hdv
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp hsv
    have e1 := Raw.read_ok hs0 hv
    have e2 := Raw.construct_ok v hd0 hdv
    obtain ⟨dst', he, hcd, hdst⟩ := ih src { dst with slot := update dst.slot i (some v) } (i + 1)
      (fun k hk => by simpa [Nat.add_assoc, Nat.add_comm 1 k] using hs (k + 1) (by omega))
      (by
        intro k hk
        obtain ⟨h1, h2⟩ := hd (k + 1) (by omega)
        refine ⟨by simpa [Nat.add_assoc, Nat.add_comm 1 k] using h1, ?_⟩
        simp only [update]
        rw [ite_eq_right (by omega)]
        simpa [Nat.add_assoc, Nat.add_comm 1 k] using h2)
    refine ⟨dst', ?_, hcd, fun j => ?_⟩
    · simp [moveEach, e1, e2, he]
    · rw [hdst j]
      by_cases hj : i + 1 ≤ j ∧ j < i + 1 + n
      · rw [ite_eq_left hj, ite_eq_left (by omega)]
      · rw [ite_eq_right hj]
        simp only [update]
        by_cases e : j = i
        · subst e; rw [ite_eq_left rfl, ite_eq_left (by omega), hv]
        · rw [ite_eq_right e, ite_eq_right (by omega)]

namespace Vec

variable {α : Type}

/-- A `Vec` with no storage and no value: what a move leaves of its source. -/
def empty : Vec α := { raw := Raw.fresh 0, size := 0 }

/-- `operator=(Vec&&)` of `other` into `v`, the two `Vec`s it leaves: with the same allocator (`same`),
`release` of `v`, then `v` takes `other`'s storage and size and `other` none; with another, `clear()`,
`reserve(other.size_)`, each value moved into the same slot, first to last, `size_ = other.size_`, and
`other.release()`. -/
def moveAssign (same : Bool) (v other : Vec α) : Res (Vec α × Vec α) :=
  if same then do
    let _ ← v.drop
    pure (other, empty)
  else do
    let v ← v.truncate 0
    let v ← v.reserve other.size
    let raw ← moveEach other.raw v.raw 0 other.size
    let _ ← other.drop
    pure ({ raw, size := other.size }, empty)

theorem empty_rep : (empty : Vec α).Rep [] := ⟨rfl, by simp [empty, Raw.fresh], fun _ => rfl⟩

/-- `truncate` keeps the storage's capacity. -/
theorem truncate_cap {v v' : Vec α} {l : List α} (hv : v.Rep l) {c : Nat} (h : v.truncate c = .ok v') :
    v'.raw.cap = v.raw.cap := by
  unfold truncate at h
  by_cases le : v.size ≤ c
  · rw [ite_eq_left le] at h; cases h; rfl
  · rw [ite_eq_right le] at h
    obtain ⟨r1, he1, hc1, -⟩ := destroyN_ok (v.size - c) v.raw c (by have := hv.2.1; omega)
      (fun k hk => hv.slot_lt (by omega))
    simp only [he1, Res.ok_bind, Res.pure_eq, Res.ok.injEq] at h
    subst h; exact hc1

/-- The move leaves the target holding the source's list, in the source's storage with the same allocator,
in storage of at least the target's old capacity and the source's size with another; the source empty. -/
theorem moveAssign_rep {v w : Vec α} {l m : List α} (hv : v.Rep l) (hw : w.Rep m) (same : Bool) :
    ∃ v', v.moveAssign same w = .ok (v', empty) ∧ v'.Rep m ∧ (same = true → v' = w) ∧
      (same = false → v'.raw.cap = max v.raw.cap m.length) := by
  obtain ⟨r, hr, -⟩ := drop_rep hv
  obtain ⟨r', hr', -⟩ := drop_rep hw
  cases same with
  | true =>
    refine ⟨w, ?_, hw, fun _ => rfl, (fun h => by cases h)⟩
    simp [moveAssign, hr]
  | false =>
    obtain ⟨v1, h1, rep1⟩ := truncate_rep hv 0
    have cap1 : v1.raw.cap = v.raw.cap := truncate_cap hv h1
    rw [List.take_zero] at rep1
    obtain ⟨v2, h2, rep2, -⟩ := reserve_rep rep1 w.size
    have cap2 : v2.raw.cap = max v.raw.cap w.size := by
      unfold reserve at h2
      by_cases le : w.size ≤ v1.raw.cap
      · rw [ite_eq_left le] at h2; cases h2; rw [cap1] at le ⊢; omega
      · rw [ite_eq_right le] at h2
        obtain ⟨src', dst', he, -, hcd, -, -⟩ := relocate_ok v1.size v1.raw (Raw.fresh w.size) 0 0
          (fun k hk => by have := rep1.1; simp at this; omega) (fun k hk => by have := rep1.1; simp at this; omega)
        simp only [he, Res.ok_bind, Res.pure_eq, Res.ok.injEq] at h2
        subst h2
        simp only [hcd, Raw.fresh]; omega
    obtain ⟨raw, he, hc, hs⟩ := moveEach_ok w.size w.raw v2.raw 0
      (fun k hk => ⟨by have := hw.2.1; omega, hw.slot_lt (by omega)⟩)
      (fun k hk => ⟨by omega, rep2.slot_ge (by have := rep2.1; simp at this; omega)⟩)
    refine ⟨{ raw, size := w.size }, ?_, ⟨hw.1, by show w.size ≤ raw.cap; omega, fun j => ?_⟩, (fun h => by cases h),
      fun _ => by show raw.cap = _; rw [hc, cap2, hw.1]⟩
    · simp [moveAssign, h1, h2, he, hr']
    · show raw.slot j = m[j]?
      rw [hs j]
      by_cases hj : 0 ≤ j ∧ j < 0 + w.size
      · rw [ite_eq_left hj, hw.2.2]
      · rw [ite_eq_right hj, rep2.slot_ge (by have := rep2.1; simp at this; omega),
          List.getElem?_eq_none (by have := hw.1; omega)]

end Vec

end TbcDs
