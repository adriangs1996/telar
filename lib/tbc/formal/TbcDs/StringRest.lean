import TbcDs.String

/-!
# `ds::String`'s size changes against the text it holds

The members of `ds::String` (lib/base/ds/ds.cppm) that set its size within its storage, or grow it first,
which `String.lean` does not model: `clear`, `truncate`, `resize(count, fill)`, `resizeForOverwrite` and
`pop`, each through the model's `setSize`.

`resizeForOverwrite` leaves its new bytes for the caller to write before reading them, as
`std::string::resize_and_overwrite` does: the C++ writes none of them, and they hold whatever the storage
held, uninitialized in new storage. `Sized s t` says what is known then: `s` holds `s.size` bytes, of which
the first are `t`, followed by the NUL; the bytes from `t.length` to the size are not specified. `Rep s t`
is `Sized s t` with `t` the whole text (`Rep.sized`, `Sized.rep`).
-/

namespace TbcDs

open TbcCore

namespace Str

/-- `s` holds `s.size` bytes followed by the NUL, of which the first are `t`; the others are not
specified. -/
def Sized (s : Str) (t : List Char) : Prop :=
  t.length ≤ s.size ∧ s.size ≤ s.bytes.cap ∧ (s.heap = false → s.bytes.cap = inline) ∧
    (∀ i < t.length, s.bytes.byte i = t[i]?) ∧ s.bytes.byte s.size = some '\x00' ∧
    (s.heap = false → s.bytes.byte inline = some (Char.ofNat (inline - s.size)))

/-- `clear()`: the size 0, the storage kept. -/
def clear (s : Str) : Res Str := s.setSize 0

/-- `truncate(count)`: shorter, within the storage; a longer count leaves it as it is. -/
def truncate (s : Str) (count : Nat) : Res Str := if count < s.size then s.setSize count else .ok s

/-- `resize(count, fill)`: shorter, within the storage, or room reserved and the new bytes `fill`. -/
def resize (maximum : Nat) (s : Str) (count : Nat) (fill : Char) : Res Str :=
  if count ≤ s.size then s.setSize count
  else do
    let s ← s.reserve maximum count
    let bytes ← s.bytes.writeN s.size (List.replicate (count - s.size) fill)
    ({ s with bytes } : Str).setSize count

/-- `resizeForOverwrite(count)`: room reserved, then the size; the new bytes are not written. -/
def resizeForOverwrite (maximum : Nat) (s : Str) (count : Nat) : Res Str := do
  let s ← s.reserve maximum count
  s.setSize count

/-- `pop()`: the last byte, read before the size drops by one; none when empty. -/
def pop (s : Str) : Res (Option Char × Str) :=
  if s.size = 0 then .ok (none, s)
  else do
    let c ← s.bytes.read (s.size - 1)
    let s' ← s.setSize (s.size - 1)
    pure (some c, s')

theorem Rep.sized {s : Str} {t : List Char} (h : s.Rep t) : s.Sized t := by
  obtain ⟨hs, hc, hinl, hb, hnul, htag⟩ := h
  exact ⟨by omega, hc, hinl, fun i hi => hb i (by omega), hnul, htag⟩

theorem Sized.rep {s : Str} {t : List Char} (h : s.Sized t) (e : t.length = s.size) : s.Rep t := by
  obtain ⟨-, hc, hinl, hb, hnul, htag⟩ := h
  exact ⟨e.symm, hc, hinl, fun i hi => hb i (by omega), hnul, htag⟩

/-- `setSize(n)` within the storage keeps the first `n` bytes of the text and puts the NUL after them. -/
theorem setSize_sized {s : Str} {t : List Char} (h : s.Sized t) {n : Nat} (hn : n ≤ s.bytes.cap) :
    ∃ s', s.setSize n = .ok s' ∧ s'.Sized (t.take n) ∧ s'.heap = s.heap ∧ s'.size = n ∧
      s'.bytes.cap = s.bytes.cap := by
  obtain ⟨hl, hc, hinl, hb, -, -⟩ := h
  obtain ⟨s', he, hh, hsz, hcap, hnul, hkeep, htg⟩ := setSize_ok hn hinl
  refine ⟨s', he, ⟨by rw [hsz, List.length_take]; omega, by omega, fun e => by rw [hcap]; exact hinl (by rw [← hh]; exact e),
    fun i hi => ?_, by rw [hsz]; exact hnul, fun e => by rw [hsz]; exact htg e⟩, hh, hsz, hcap⟩
  simp only [List.length_take] at hi
  rw [hkeep i (by omega), hb i (by omega), List.getElem?_take, if_pos (by omega)]

/-- `setSize(n)` to at most the size: the text's first `n` bytes. -/
theorem setSize_take {s : Str} {t : List Char} (h : s.Rep t) {n : Nat} (hn : n ≤ t.length) :
    ∃ s', s.setSize n = .ok s' ∧ s'.Rep (t.take n) ∧ s'.heap = s.heap ∧ s'.size = n ∧
      s'.bytes.cap = s.bytes.cap := by
  obtain ⟨s', he, hs, hh, hsz, hcap⟩ := setSize_sized h.sized (n := n) (by have := h.1; have := h.2.1; omega)
  exact ⟨s', he, hs.rep (by rw [hsz]; simp; omega), hh, hsz, hcap⟩

/-- `clear` empties the text. -/
theorem clear_rep {s : Str} {t : List Char} (h : s.Rep t) : ∃ s', s.clear = .ok s' ∧ s'.Rep [] := by
  obtain ⟨s', he, hr, -⟩ := setSize_take h (n := 0) (Nat.zero_le _)
  exact ⟨s', he, by simpa using hr⟩

/-- `truncate` keeps the first `count` bytes. -/
theorem truncate_rep {s : Str} {t : List Char} (h : s.Rep t) (count : Nat) :
    ∃ s', s.truncate count = .ok s' ∧ s'.Rep (t.take count) := by
  unfold truncate
  by_cases lt : count < s.size
  · rw [if_pos lt]
    obtain ⟨s', he, hr, -⟩ := setSize_take h (n := count) (by have := h.1; omega)
    exact ⟨s', he, hr⟩
  · rw [if_neg lt]
    exact ⟨s, rfl, by rw [List.take_of_length_le (by have := h.1; omega)]; exact h⟩

/-- `resizeForOverwrite` keeps the first `count` bytes of the text and holds `count`, the ones past the
text not specified, short of the maximum. -/
theorem resizeForOverwrite_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum count : Nat) :
    (∃ s', s.resizeForOverwrite maximum count = .ok s' ∧ s'.Sized (t.take count) ∧ s'.size = count) ∨
      (s.resizeForOverwrite maximum count = .trap ∧ s.bytes.cap < count ∧ maximum < count) := by
  unfold resizeForOverwrite
  rcases reserve_rep h maximum count with ⟨s1, e1, r1, le1⟩ | ⟨e1, lt, mx⟩
  · rw [e1, Res.ok_bind]
    obtain ⟨s', he, hs, -, hsz, -⟩ := setSize_sized r1.sized le1
    exact Or.inl ⟨s', he, hs, hsz⟩
  · rw [e1]; exact Or.inr ⟨rfl, lt, mx⟩

/-- `resize` keeps the first `count` bytes and fills the new ones, short of the maximum. -/
theorem resize_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum count : Nat) (fill : Char) :
    (∃ s', s.resize maximum count fill = .ok s' ∧
      s'.Rep (t.take count ++ List.replicate (count - t.length) fill)) ∨
      (s.resize maximum count fill = .trap ∧ s.bytes.cap < count ∧ maximum < count) := by
  have sz := h.1
  unfold resize
  by_cases le : count ≤ s.size
  · rw [if_pos le]
    obtain ⟨s', he, hr, -⟩ := setSize_take h (n := count) (by omega)
    exact Or.inl ⟨s', he, by rw [show count - t.length = 0 by omega]; simpa using hr⟩
  · rw [if_neg le]
    rcases reserve_rep h maximum count with ⟨s1, e1, r1, le1⟩ | ⟨e1, lt, mx⟩
    · rw [e1, Res.ok_bind]
      obtain ⟨hs1, hc1, hinl1, hb1, -, -⟩ := r1
      obtain ⟨b2, he2, hc2, hs2⟩ := Bytes.writeN_ok (List.replicate (count - s1.size) fill) s1.bytes s1.size
        (by simp; omega)
      rw [he2, Res.ok_bind]
      obtain ⟨s', he, hh, hsz, hcap, hnul, hkeep, htg⟩ := setSize_ok (s := { s1 with bytes := b2 }) (n := count)
        (by simp [hc2]; omega) (by simpa [hc2] using hinl1)
      refine Or.inl ⟨s', he, ?_, by simp [hsz, hcap, hc2]; omega,
        fun e => by rw [hcap]; simpa [hc2] using hinl1 (by rw [← hh]; exact e), fun i hi => ?_,
        by rw [hsz, hnul], fun e => by rw [hsz]; exact htg e⟩
      · rw [hsz]; simp; omega
      · rw [hsz] at hi
        rw [hkeep i hi]
        show b2.byte i = _
        rw [hs2 i, List.take_of_length_le (by omega)]
        simp only [List.length_replicate]
        by_cases lt : i < s1.size
        · rw [if_neg (by omega), hb1 i lt, List.getElem?_append_left (by omega)]
        · rw [if_pos ⟨by omega, by omega⟩, List.getElem?_append_right (by omega), hs1]
    · rw [e1]; exact Or.inr ⟨rfl, lt, mx⟩

/-- `pop` returns the last byte and drops it; empty, it returns none and leaves the string as it is. -/
theorem pop_rep {s : Str} {t : List Char} (h : s.Rep t) :
    ∃ s', s.pop = .ok (t.getLast?, s') ∧ s'.Rep t.dropLast := by
  have sz := h.1
  unfold pop
  by_cases z : s.size = 0
  · rw [if_pos z]
    have : t = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst this
    exact ⟨s, rfl, h⟩
  · rw [if_neg z]
    have hl : t.length - 1 < t.length := by omega
    rw [Bytes.read_ok (by have := h.2.1; omega) (by rw [h.2.2.2.1 _ (by omega), sz]; exact List.getElem?_eq_getElem hl),
      Res.ok_bind]
    obtain ⟨s', he, hr, -⟩ := setSize_take h (n := s.size - 1) (by omega)
    rw [he, Res.ok_bind]
    refine ⟨s', ?_, by rw [List.dropLast_eq_take, ← sz]; exact hr⟩
    rw [List.getLast?_eq_getElem?, ← List.getElem?_eq_getElem hl]
    rfl

/-- `resizeForOverwrite` traps exactly where its `reserve` does. -/
theorem resizeForOverwrite_trap {s : Str} {t : List Char} (h : s.Rep t) (maximum count : Nat) :
    s.resizeForOverwrite maximum count = .trap ↔ s.reserve maximum count = .trap := by
  unfold resizeForOverwrite
  rcases reserve_rep h maximum count with ⟨s1, e1, r1, le1⟩ | ⟨e1, -, -⟩
  · rw [e1, Res.ok_bind]
    obtain ⟨s', he, -⟩ := setSize_sized r1.sized le1
    rw [he]; exact ⟨fun e => (nomatch e), fun e => (nomatch e)⟩
  · rw [e1]; exact ⟨fun _ => rfl, fun _ => rfl⟩

/-- `resize` past the size traps exactly where its `reserve` does. -/
theorem resize_trap {s : Str} {t : List Char} (h : s.Rep t) (maximum count : Nat) (fill : Char)
    (gt : s.size < count) : s.resize maximum count fill = .trap ↔ s.reserve maximum count = .trap := by
  rcases resize_rep h maximum count fill with ⟨s', e, -⟩ | ⟨e, lt, mx⟩
  · rw [e]
    refine ⟨fun e => (nomatch e), fun e' => ?_⟩
    unfold resize at e
    rw [if_neg (by omega), e'] at e
    exact nomatch e
  · rw [e]
    refine ⟨fun _ => ?_, fun _ => rfl⟩
    unfold reserve rounded
    rw [if_neg (by omega), if_pos mx]
    rfl

end Str

end TbcDs
