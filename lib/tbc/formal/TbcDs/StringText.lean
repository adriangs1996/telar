import TbcDs.String

/-!
# `ds::String`'s constructor from a text, against the text it holds

`String(memory, text)` (lib/base/ds/ds.cppm) copies a text of at most 23 bytes into the inline bytes, followed
by its NUL and tag, and a longer one into storage of `roundedCapacity(size)`, through `reallocate` of the empty
string; past the maximum `roundedCapacity` throws. `ofText` is that, and `ofText_rep` says it holds the text.
-/

namespace TbcDs

open TbcCore

namespace Str

/-- `String(memory, text)`: inline, the text, its NUL and the tag, when it fits the 23 inline bytes; else in
storage of `roundedCapacity(size)`, as `reallocate` of the empty string gives it; past the maximum it throws. -/
def ofText (maximum : Nat) (cs : List Char) : Res Str :=
  if cs.length ≤ inline then do
    let bytes ← empty.bytes.writeN 0 cs
    ({ empty with bytes } : Str).setSize cs.length
  else do
    let cap ← rounded maximum cs.length
    empty.reallocate cap cs

/-- `ofText` holds the text: inline when it fits, else on the heap in rounded storage; past the maximum it
throws. -/
theorem ofText_rep (maximum : Nat) (cs : List Char) :
    (∃ s, ofText maximum cs = .ok s ∧ s.Rep cs ∧ (cs.length ≤ inline → s.heap = false) ∧
      (inline < cs.length → s.heap = true)) ∨ (ofText maximum cs = .trap ∧ maximum < cs.length) := by
  unfold ofText
  by_cases hl : cs.length ≤ inline
  · rw [ite_eq_left hl]
    obtain ⟨b1, he1, hc1, hs1⟩ := Bytes.writeN_ok cs empty.bytes 0 (by simp [empty]; simp [inline] at hl ⊢; omega)
    simp only [he1, Res.ok_bind]
    obtain ⟨s', he, hh, hsz, hcap, hn, hkeep, htg⟩ := setSize_ok (s := { empty with bytes := b1 }) (n := cs.length)
      (by simp [hc1, empty]; exact hl) (by simp [hc1, empty])
    refine Or.inl ⟨s', he, ⟨hsz, by rw [hsz, hcap]; simp [hc1, empty]; exact hl, fun e => by rw [hcap]; simp [hc1, empty],
      fun i hi => ?_, by rw [hsz]; exact hn, fun e => by rw [hsz]; exact htg e⟩, fun _ => by rw [hh]; rfl,
      fun h => absurd h (by omega)⟩
    rw [hsz] at hi
    rw [hkeep i hi]
    show b1.byte i = _
    rw [hs1 i, ite_eq_left ⟨Nat.zero_le _, by simpa using hi⟩, Nat.sub_zero]
  · rw [ite_eq_right hl]
    cases hr : rounded maximum cs.length with
    | ok cap =>
      simp only [Res.ok_bind]
      have hge := rounded_ge hr
      obtain ⟨s', he, hs'⟩ := reallocate_rep empty_rep cs (cap := cap) (by simp; exact hge)
      refine Or.inl ⟨s', he, by simpa using hs', fun h => absurd h hl, fun _ => ?_⟩
      unfold reallocate at he
      rw [empty_rep.read] at he
      simp only [Res.ok_bind] at he
      cases h1 : (Bytes.fresh cap).writeN 0 ([] ++ cs) with
      | ok b1 =>
        rw [h1] at he
        simp only [Res.ok_bind] at he
        cases h2 : b1.write ([] ++ cs).length '\x00' with
        | ok b2 => rw [h2] at he; simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he; subst he; rfl
        | trap => rw [h2] at he; cases he
        | ub => rw [h2] at he; cases he
      | trap => rw [h1] at he; cases he
      | ub => rw [h1] at he; cases he
    | trap =>
      unfold rounded at hr
      split at hr
      · exact Or.inr ⟨rfl, by omega⟩
      · cases hr
    | ub =>
      unfold rounded at hr
      split at hr <;> cases hr

end Str

end TbcDs
