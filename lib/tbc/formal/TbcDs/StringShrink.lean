import TbcDs.StringText
import TbcDs.StringRest

/-!
# `ds::String`'s `shrinkToFit` and move assignment, against the text it holds

`shrinkToFit()` (lib/base/ds/ds.cppm) leaves an inline string as it is, and a heap one whose capacity is already
`roundedCapacity(size)`; otherwise it moves the bytes back inline when they fit the 23 inline bytes, as
`String(memory, text)` holds a short text (`ofText`), or to storage of `roundedCapacity(size)` through
`reallocate`. `shrinkToFit_rep` says the text stays.

`operator=(String&&)` moves the other's representation into `this` when both use the same allocator or the
other is inline, and leaves the other the empty inline string; between two allocators it clears `this` and
appends the other's text, so that `this` keeps its storage. `moveAssign_rep` says `this` then holds the other's
text, the other none. A move from itself, which leaves the string as it is, is the caller's: the model takes two
strings.
-/

namespace TbcDs

open TbcCore

namespace Str

/-- `shrinkToFit`: an inline string, or one whose capacity is `roundedCapacity(size)`, as it is; else inline when
the size fits the 23 inline bytes, or in storage of `roundedCapacity(size)`. Past the maximum `roundedCapacity`
throws. -/
def shrinkToFit (maximum : Nat) (s : Str) : Res Str :=
  if s.heap then do
    let cap ← rounded maximum s.size
    if s.bytes.cap = cap then pure s
    else if s.size ≤ inline then do
      let t ← s.bytes.readN 0 s.size
      ofText maximum t
    else s.reallocate cap []
  else pure s

/-- `shrinkToFit` keeps the text: an inline string as it is; a heap one as it is when its capacity is
`roundedCapacity(size)`, else back inline when it fits, or in storage of exactly that capacity; past the maximum it
throws. -/
theorem shrinkToFit_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum : Nat) :
    (∃ s', s.shrinkToFit maximum = .ok s' ∧ s'.Rep t ∧ (s.heap = false → s' = s) ∧
      (s.heap = true → ∀ cap, rounded maximum t.length = .ok cap →
        (s.bytes.cap = cap → s' = s) ∧ (s.bytes.cap ≠ cap → t.length ≤ inline → s'.heap = false) ∧
        (s.bytes.cap ≠ cap → inline < t.length → s'.heap = true ∧ s'.bytes.cap = cap))) ∨
    (s.shrinkToFit maximum = .trap ∧ s.heap = true ∧ maximum < t.length) := by
  have sz := h.1
  unfold shrinkToFit
  cases hh : s.heap with
  | false => exact Or.inl ⟨s, by simp, h, fun _ => rfl, nofun⟩
  | true =>
    simp only [ite_true]
    cases hr : rounded maximum s.size with
    | trap =>
      unfold rounded at hr
      split at hr
      · exact Or.inr ⟨rfl, trivial, by omega⟩
      · cases hr
    | ub => unfold rounded at hr; split at hr <;> cases hr
    | ok cap =>
      rw [sz] at hr
      simp only [Res.ok_bind]
      have hge := rounded_ge hr
      by_cases e : s.bytes.cap = cap
      · rw [ite_eq_left e]
        refine Or.inl ⟨s, rfl, h, nofun, fun _ c hc => ?_⟩
        rw [hr] at hc; cases hc
        exact ⟨fun _ => rfl, fun ne => absurd e ne, fun ne => absurd e ne⟩
      · rw [ite_eq_right e]
        by_cases fit : s.size ≤ inline
        · rw [ite_eq_left fit, h.read]
          simp only [Res.ok_bind]
          rcases ofText_rep maximum t with ⟨s', he, rep, hin, -⟩ | ⟨-, lt⟩
          · refine Or.inl ⟨s', he, rep, nofun, fun _ c hc => ?_⟩
            rw [hr] at hc; cases hc
            exact ⟨fun e' => absurd e' e, fun _ l => hin l, fun _ l => absurd l (by omega)⟩
          · unfold rounded at hr; split at hr
            · cases hr
            · omega
        · rw [ite_eq_right fit]
          obtain ⟨s', he, rep⟩ := reallocate_rep h [] (cap := cap) (by simp; omega)
          refine Or.inl ⟨s', he, by simpa using rep, nofun, fun _ c hc => ?_⟩
          rw [hr] at hc; cases hc
          refine ⟨fun e' => absurd e' e, fun _ l => absurd l (by omega), fun _ _ => ?_⟩
          unfold reallocate at he
          rw [h.read] at he
          simp only [Res.ok_bind] at he
          obtain ⟨b1, he1, hc1, -⟩ := Bytes.writeN_ok (t ++ []) (Bytes.fresh cap) 0 (by simp [Bytes.fresh]; omega)
          rw [he1] at he
          simp only [Res.ok_bind] at he
          rw [Bytes.write_ok b1 '\x00' (by rw [hc1]; simp [Bytes.fresh]; omega)] at he
          simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he
          subst he
          exact ⟨rfl, by rw [hc1]; rfl⟩

/-- `operator=(String&&)` of `s` from `o`, `same` whether the two use one allocator: `o`'s representation, and
`o` the empty string, when `same` or `o` is inline; else `s` cleared and `o`'s text appended, so that `s` keeps
its storage when it has room, and `o` the empty string. -/
def moveAssign (maximum : Nat) (same : Bool) (s o : Str) : Res (Str × Str) :=
  if same || !o.heap then .ok (o, empty)
  else do
    let s1 ← s.clear
    let cs ← o.bytes.readN 0 o.size
    let s2 ← s1.append maximum (.outside cs)
    pure (s2, empty)

/-- `operator=(String&&)`: `this` holds the other's text, the other none; between two allocators the append, of a
text within the maximum, throws only when doubling `this`'s capacity passes it, as `append` does. -/
theorem moveAssign_rep {s o : Str} {t u : List Char} (hs : s.Rep t) (ho : o.Rep u) (maximum : Nat) (same : Bool)
    (hmax : u.length ≤ maximum) :
    (∃ s' o', s.moveAssign maximum same o = .ok (s', o') ∧ s'.Rep u ∧ o' = empty ∧
      ((same = true ∨ o.heap = false) → s' = o)) ∨
    (s.moveAssign maximum same o = .trap ∧ same = false ∧ o.heap = true ∧ maximum < 2 * s.bytes.cap) := by
  unfold moveAssign
  by_cases c : (same || !o.heap) = true
  · rw [ite_eq_left c]
    exact Or.inl ⟨o, empty, rfl, ho, rfl, fun _ => rfl⟩
  · rw [ite_eq_right c]
    have hsame : same = false := by cases same <;> simp_all
    have hheap : o.heap = true := by cases h : o.heap <;> simp_all
    have nc : ¬(same = true ∨ o.heap = false) := by rw [hsame, hheap]; simp
    obtain ⟨s1, h1, r1⟩ := clear_rep hs
    have cap1 : s1.bytes.cap = s.bytes.cap := by
      unfold clear setSize at h1
      rw [Bytes.write_ok _ _ (by have := hs.2.1; omega)] at h1
      cases hh : s.heap <;> simp [hh] at h1
      · rw [Bytes.write_ok _ _ (by rw [hs.2.2.1 hh]; simp [inline])] at h1
        simp only [Res.ok_bind, Res.ok.injEq] at h1; subst h1; rfl
      · subst h1; rfl
    rw [h1, Res.ok_bind, ho.read, Res.ok_bind]
    rcases append_rep r1 maximum (x := .outside u) trivial (by simp [textOf]; exact hmax) with ⟨s2, h2, r2⟩ | ⟨h2, lt⟩
    · rw [h2, Res.ok_bind]
      exact Or.inl ⟨s2, empty, rfl, by simpa [textOf] using r2, rfl, fun h => absurd h nc⟩
    · rw [h2]
      exact Or.inr ⟨rfl, hsame, hheap, by rw [← cap1]; exact lt⟩

end Str

end TbcDs
