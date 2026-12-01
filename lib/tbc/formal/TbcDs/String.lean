import TbcCore.Soundness

/-!
# `ds::String` against the text it holds

`ds::String` (lib/base/ds/ds.cppm) keeps up to 23 bytes inline, the 24th a tag that says how many
are free and is their NUL when all are used, and more on the heap, in storage of `capacity + 1`
bytes whose last is for the NUL. The model keeps the storage as bytes, each holding a value or not:
an access past `capacity + 1` bytes, or a read of a byte with no value, is undefined. A copy is a
read then a write, so the model has no `memcpy` of overlapping ranges: where the C++ would overlap
one, the model reads wrong bytes rather than reaching undefined behavior, and the theorems, which
fix the result, rule that out. The text an operation is given is outside the string, or a slice of
the string's own bytes, so that the model sees when the two alias. `heap` and `size` are fields of
the model rather than read from the tag: `Rep` says the tag agrees with them, and nothing reads it.

`Rep s t` says that `s` holds the text `t`: its size is `t`'s length, within its capacity, byte `i`
holds `t[i]` below the size, and the byte at the size is the NUL. Each theorem is `Rep s t` before
and `Rep s' t'` after, with `t'` what the operation does to the text, or a trap where the C++ checks
a precondition or throws.

Trusted, as for `Vec`: that the C++ performs these steps, and the layout that makes the inline tag
the high byte of the heap capacity. Not modeled: allocation failure, and text that begins before
the string's storage and runs into it, which tbc's exclusivity rejects in safe code as it rejects a
`&str` of a string passed with the string's `&mut`.

`StringRest.lean` adds `clear`, `truncate`, `resize`, `resizeForOverwrite` (whose new bytes `Str.Sized`
leaves unspecified, as the C++ does) and `pop`; `StringText.lean` the `String` built from a text; and
`StringShrink.lean` `shrinkToFit` and the move assignment, each with its `Rep` theorem.
-/

namespace TbcDs

open TbcCore

/-- The bytes a string keeps: `cap + 1` of them, each with a value or none. -/
structure Bytes where
  cap : Nat
  byte : Nat → Option Char

namespace Bytes

def fresh (cap : Nat) : Bytes := { cap, byte := fun _ => none }

def read (b : Bytes) (i : Nat) : Res Char :=
  if i ≤ b.cap then Res.ofOption (b.byte i) else .ub

def write (b : Bytes) (i : Nat) (c : Char) : Res Bytes :=
  if i ≤ b.cap then .ok { b with byte := update b.byte i (some c) } else .ub

/-- The `n` bytes from `i`, read in order. -/
def readN (b : Bytes) (i : Nat) : Nat → Res (List Char)
  | 0 => .ok []
  | n + 1 => do
    let c ← b.read i
    let cs ← b.readN (i + 1) n
    pure (c :: cs)

/-- The characters written from `i` on, in order. -/
def writeN (b : Bytes) (i : Nat) : List Char → Res Bytes
  | [] => .ok b
  | c :: cs => do
    let b ← b.write i c
    b.writeN (i + 1) cs

end Bytes

/-- The text an operation is given: outside the string, or `len` of its own bytes from `start`. -/
inductive Text where
  | outside (cs : List Char)
  | own (start len : Nat)

/-- A string: inline, with 23 bytes and the tag, or on the heap. -/
structure Str where
  heap : Bool
  bytes : Bytes
  size : Nat

namespace Str

/-- How many bytes the inline representation holds. -/
def inline : Nat := 23

/-- The most bytes a string may hold: an eighth of the address space less a quarter of the top bit,
as `maximum_capacity` says, kept abstract. -/
abbrev Maximum := Nat

def Rep (s : Str) (t : List Char) : Prop :=
  s.size = t.length ∧ s.size ≤ s.bytes.cap ∧ (s.heap = false → s.bytes.cap = inline) ∧
    (∀ i < s.size, s.bytes.byte i = t[i]?) ∧ s.bytes.byte s.size = some '\x00' ∧
    (s.heap = false → s.bytes.byte inline = some (Char.ofNat (inline - s.size)))

/-- The characters of a text, read as `memcpy` reads its source. -/
def chars (s : Str) : Text → Res (List Char)
  | .outside cs => .ok cs
  | .own start len => if start + len ≤ s.size then s.bytes.readN start len else .ub

def length : Text → Option Nat
  | .outside cs => some cs.length
  | .own _ len => some len

def textLength : Text → Nat
  | .outside cs => cs.length
  | .own _ len => len

/-- `overlapsStorage`: text whose first byte is in the string's storage. -/
def overlaps : Text → Bool
  | .outside _ => false
  | .own _ _ => true

/-- `setInlineSize` writes the NUL at the size and the tag, which is the NUL too when all 23 are
used; `setSize` on the heap writes the NUL. -/
def setSize (s : Str) (n : Nat) : Res Str := do
  let bytes ← s.bytes.write n '\x00'
  let bytes ← if s.heap then pure bytes else bytes.write inline (Char.ofNat (inline - n))
  pure { s with bytes, size := n }

/-- `roundedCapacity`: at least `count`, whose NUL ends a block of 16; past the maximum it throws. -/
def rounded (maximum count : Nat) : Res Nat :=
  if count > maximum then .trap else .ok ((count + 16) / 16 * 16 - 1)

/-- `reallocate`: storage of `cap`, the bytes followed by `extra`, then the NUL. -/
def reallocate (s : Str) (cap : Nat) (extra : List Char) : Res Str := do
  let current ← s.bytes.readN 0 s.size
  let all := current ++ extra
  let bytes ← (Bytes.fresh cap).writeN 0 all
  let bytes ← bytes.write all.length '\x00'
  pure { heap := true, bytes, size := all.length }

/-- `grownCapacity`: room for `added` more, doubling; past the maximum it throws. -/
def grown (maximum : Nat) (s : Str) (added : Nat) : Res Nat :=
  if added > maximum - s.size then .trap else rounded maximum (max (s.size + added) (2 * s.bytes.cap))

def push (maximum : Nat) (s : Str) (c : Char) : Res Str :=
  if s.size < s.bytes.cap then do
    let bytes ← s.bytes.write s.size c
    ({ s with bytes } : Str).setSize (s.size + 1)
  else do
    let cap ← grown maximum s 1
    s.reallocate cap [c]

/-- `append`: in place when the text fits, as `memmove` or `copyShort` past the size, both reading before they write; otherwise in grown storage,
the old bytes released last so that text from this string stays valid while it is copied. -/
def append (maximum : Nat) (s : Str) (t : Text) : Res Str := do
  let cs ← s.chars t
  if cs = [] then pure s
  else if cs.length ≤ s.bytes.cap - s.size then do
    let bytes ← s.bytes.writeN s.size cs
    ({ s with bytes } : Str).setSize (s.size + cs.length)
  else do
    let cap ← grown maximum s cs.length
    s.reallocate cap cs

/-- The bytes `[from, from + n)` moved to `to`, as `memmove`: read first, then written. -/
def moveBytes (b : Bytes) (src dst n : Nat) : Res Bytes :=
  if n = 0 then .ok b else do
    let cs ← b.readN src n
    b.writeN dst cs

/-- `remove`: `TELAR_CHECK(index <= size())`, the count clamped to what follows, the later bytes
moved down. -/
def remove (s : Str) (index count : Nat) : Res Str :=
  if index ≤ s.size then do
    let count := min count (s.size - index)
    let bytes ← moveBytes s.bytes (index + count) index (s.size - index - count)
    ({ s with bytes } : Str).setSize (s.size - count)
  else .trap

/-- `replace`: `TELAR_CHECK(index <= size)`, the count clamped; in new storage when the result does not
fit or the text overlaps the storage, else the later bytes moved and the text copied in place. -/
def replace (maximum : Nat) (s : Str) (index count : Nat) (t : Text) : Res Str :=
  if index ≤ s.size then
    let count := min count (s.size - index)
    if textLength t > maximum - (s.size - count) then .trap
    else
      let result := s.size - count + textLength t
      if result > s.bytes.cap || overlaps t then do
        let cap ← rounded maximum (max result s.size)
        let old ← s.bytes.readN 0 s.size
        let cs ← s.chars t
        let all := old.take index ++ cs ++ old.drop (index + count)
        let bytes ← (Bytes.fresh cap).writeN 0 all
        let bytes ← bytes.write all.length '\x00'
        pure { heap := true, bytes, size := result }
      else do
        -- The text is read after the later bytes move, as the C++ copies it after its memmove: a text
        -- of the string's own would be read from bytes already moved, which overlapsStorage prevents.
        let bytes ← moveBytes s.bytes (index + count) (index + textLength t) (s.size - index - count)
        let cs ← ({ s with bytes } : Str).chars t
        let bytes ← bytes.writeN index cs
        ({ s with bytes } : Str).setSize result
  else .trap

/-- `operator[]`: `TELAR_CHECK(index < size())`. -/
def get (s : Str) (index : Nat) : Res Char :=
  if index < s.size then s.bytes.read index else .trap

/-- `String(memory)`: inline and empty, its NUL and the tag that says all 23 bytes are free. -/
def empty : Str :=
  { heap := false, size := 0,
    bytes := { cap := inline, byte := fun i => if i = 0 then some '\x00' else if i = inline then some (Char.ofNat inline) else none } }

/-- `reserve`: storage for at least `count` bytes, reallocated, rounded, only when there is less. -/
def reserve (maximum : Nat) (s : Str) (count : Nat) : Res Str :=
  if count ≤ s.bytes.cap then .ok s else do
    let cap ← rounded maximum count
    s.reallocate cap []

end Str

/-! ## The byte operations -/

namespace Bytes

theorem read_ok {b : Bytes} {i : Nat} {c : Char} (hi : i ≤ b.cap) (h : b.byte i = some c) : b.read i = .ok c := by
  simp [read, hi, h, Res.ofOption]

theorem write_ok (b : Bytes) {i : Nat} (c : Char) (hi : i ≤ b.cap) :
    b.write i c = .ok { b with byte := update b.byte i (some c) } := by
  simp [write, hi]

theorem readN_ok {b : Bytes} {t : List Char} (n : Nat) : ∀ i, i + n ≤ t.length → i + n ≤ b.cap + 1 →
    (∀ j < t.length, b.byte j = t[j]?) → b.readN i n = .ok ((t.drop i).take n) := by
  induction n with
  | zero => intro i _ _ _; simp [readN]
  | succ n ih =>
    intro i hl hc hs
    have hi : i < t.length := by omega
    rw [List.drop_eq_getElem_cons hi, List.take_succ_cons]
    simp only [readN]
    rw [read_ok (by omega) (by rw [hs i hi]; exact List.getElem?_eq_getElem hi)]
    simp only [Res.ok_bind]
    rw [ih (i + 1) (by omega) (by omega) hs]
    rfl

theorem writeN_ok (cs : List Char) : ∀ (b : Bytes) (i : Nat), i + cs.length ≤ b.cap + 1 →
    ∃ b', b.writeN i cs = .ok b' ∧ b'.cap = b.cap ∧
      ∀ j, b'.byte j = if i ≤ j ∧ j < i + cs.length then cs[j - i]? else b.byte j := by
  induction cs with
  | nil => intro b i _; exact ⟨b, rfl, rfl, fun j => by simp; omega⟩
  | cons c cs ih =>
    intro b i hc
    obtain ⟨b', he, hcap, hs⟩ := ih { b with byte := update b.byte i (some c) } (i + 1) (by simp at hc ⊢; omega)
    refine ⟨b', ?_, by simpa using hcap, fun j => ?_⟩
    · simp [writeN, write_ok b c (show i ≤ b.cap by simp at hc; omega), he]
    · rw [hs j]
      simp only [update, List.length_cons]
      by_cases e : j = i
      · subst e
        rw [if_neg (by omega), if_pos rfl, if_pos (by omega)]
        simp
      · rw [if_neg e]
        by_cases a : i + 1 ≤ j ∧ j < i + 1 + cs.length
        · rw [if_pos a, if_pos (by omega), show j - i = (j - (i + 1)) + 1 by omega, List.getElem?_cons_succ]
        · rw [if_neg a, if_neg (by omega)]

end Bytes

namespace Str

theorem setSize_ok {s : Str} {n : Nat} (hn : n ≤ s.bytes.cap) (hinl : s.heap = false → s.bytes.cap = inline) :
    ∃ s', s.setSize n = .ok s' ∧ s'.heap = s.heap ∧ s'.size = n ∧ s'.bytes.cap = s.bytes.cap ∧
      s'.bytes.byte n = some '\x00' ∧ (∀ j < n, s'.bytes.byte j = s.bytes.byte j) ∧
      (s'.heap = false → s'.bytes.byte inline = some (Char.ofNat (inline - n))) := by
  unfold setSize
  rw [Bytes.write_ok s.bytes '\x00' hn]
  simp only [Res.ok_bind]
  cases hh : s.heap with
  | true =>
    simp only [if_true, Res.pure_eq]
    exact ⟨_, rfl, rfl, rfl, rfl, by simp [update], fun j hj => by simp [update, show j ≠ n by omega], fun e => by simp [hh] at e⟩
  | false =>
    have hcap := hinl hh
    simp only [Bool.false_eq_true, if_false]
    rw [Bytes.write_ok _ (Char.ofNat (inline - n)) (by simp [hcap])]
    simp only [Res.ok_bind, Res.pure_eq]
    refine ⟨_, rfl, rfl, rfl, rfl, ?_, fun j hj => ?_, fun _ => by simp [update]⟩
    · simp only [update]
      by_cases e : n = inline
      · rw [if_pos e]; subst e; decide
      · rw [if_neg e]; simp
    · simp only [update]
      rw [if_neg (by simp [inline] at hcap ⊢; omega), if_neg (by omega)]

theorem rounded_ge {maximum count cap : Nat} (h : rounded maximum count = .ok cap) : count ≤ cap := by
  unfold rounded at h
  split at h
  · cases h
  · cases h; omega

theorem Rep.read {s : Str} {t : List Char} (h : s.Rep t) : s.bytes.readN 0 s.size = .ok t := by
  obtain ⟨hs, hc, -, hb, -, -⟩ := h
  rw [Bytes.readN_ok s.size 0 (by omega) (by omega) (fun j hj => hb j (by omega)), List.drop_zero, hs, List.take_length]

/-- The characters of a text: the outside ones, or the string's own `[start, start + len)`. -/
def textOf (t : List Char) : Text → List Char
  | .outside cs => cs
  | .own start len => (t.drop start).take len

/-- A text the string can be given: outside, or within its bytes. -/
def Valid (t : List Char) : Text → Prop
  | .outside _ => True
  | .own start len => start + len ≤ t.length

theorem chars_ok {s : Str} {t : List Char} (h : s.Rep t) {x : Text} (hx : Valid t x) : s.chars x = .ok (textOf t x) := by
  obtain ⟨hs, hc, -, hb, -, -⟩ := h
  cases x with
  | outside cs => rfl
  | own start len =>
    simp only [Valid] at hx
    simp only [chars, textOf]
    rw [if_pos (by omega), Bytes.readN_ok len start (by omega) (by omega) (fun j hj => hb j (by omega))]

/-- `reallocate` holds the bytes followed by `extra`, on the heap. -/
theorem reallocate_rep {s : Str} {t : List Char} (h : s.Rep t) {cap : Nat} (extra : List Char)
    (hcap : t.length + extra.length ≤ cap) : ∃ s', s.reallocate cap extra = .ok s' ∧ s'.Rep (t ++ extra) := by
  unfold reallocate
  rw [h.read]
  obtain ⟨b1, he1, hc1, hs1⟩ := Bytes.writeN_ok (t ++ extra) (Bytes.fresh cap) 0 (by simp [Bytes.fresh]; omega)
  simp only [Res.ok_bind, he1]
  rw [Bytes.write_ok b1 '\x00' (by rw [hc1]; simp [Bytes.fresh]; omega)]
  simp only [Res.ok_bind, Res.pure_eq]
  refine ⟨_, rfl, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · rfl
  · show (t ++ extra).length ≤ b1.cap
    rw [hc1]; simp [Bytes.fresh]; omega
  · intro e; cases e
  · intro i hi
    show update b1.byte (t ++ extra).length (some '\x00') i = (t ++ extra)[i]?
    simp only [update]
    rw [if_neg (by simp at hi ⊢; omega), hs1 i, if_pos ⟨Nat.zero_le _, by simp at hi ⊢; omega⟩]
    simp
  · show update b1.byte (t ++ extra).length (some '\x00') (t ++ extra).length = some '\x00'
    simp [update]
  · intro e; cases e

/-- `push` appends the character, in place or in grown storage, short of the maximum. Growing doubles
the capacity, so a string whose capacity is past half the maximum throws although the result would
fit, as `grownCapacity` does. -/
theorem push_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum : Nat) (c : Char) (hmax : t.length + 1 ≤ maximum) :
    (∃ s', s.push maximum c = .ok s' ∧ s'.Rep (t ++ [c])) ∨ (s.push maximum c = .trap ∧ maximum < 2 * s.bytes.cap) := by
  have hrep := h
  obtain ⟨hs, hc, hinl, hb, hnul, htag⟩ := h
  unfold push
  by_cases room : s.size < s.bytes.cap
  · rw [if_pos room, Bytes.write_ok s.bytes c (by omega)]
    simp only [Res.ok_bind]
    obtain ⟨s', he, hh, hsz, hcap, hn, hkeep, htg⟩ := setSize_ok (s := { s with bytes := { s.bytes with byte := update s.bytes.byte s.size (some c) } })
      (n := s.size + 1) (by simp; omega) (by simpa using hinl)
    refine Or.inl ⟨s', he, by simp [hsz, hs], by simp [hsz, hcap]; omega, fun e => by rw [hcap]; simpa using hinl (by rw [← hh]; exact e), fun i hi => ?_, by rw [hsz, hn], fun e => by rw [hsz]; exact htg e⟩
    rw [hsz] at hi
    rw [hkeep i hi]
    simp only [update]
    by_cases e : i = s.size
    · rw [if_pos e, List.getElem?_append_right (by omega)]; simp [e, hs]
    · rw [if_neg e, hb i (by omega), List.getElem?_append_left (by omega)]
  · rw [if_neg room]
    unfold grown
    rw [if_neg (by omega)]
    cases hr : rounded maximum (max (s.size + 1) (2 * s.bytes.cap)) with
    | ok cap =>
      simp only [Res.ok_bind]
      have := rounded_ge hr
      exact Or.inl (reallocate_rep hrep [c] (by simp; omega))
    | trap =>
      unfold rounded at hr
      split at hr
      · exact Or.inr ⟨rfl, by omega⟩
      · cases hr
    | ub =>
      unfold rounded at hr
      split at hr <;> cases hr

end Str

namespace Str

/-- `append` appends the text, in place or in grown storage, short of the maximum. -/
theorem append_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum : Nat) {x : Text} (hx : Valid t x)
    (hmax : t.length + (textOf t x).length ≤ maximum) :
    (∃ s', s.append maximum x = .ok s' ∧ s'.Rep (t ++ textOf t x)) ∨ (s.append maximum x = .trap ∧ maximum < 2 * s.bytes.cap) := by
  have hrep := h
  obtain ⟨hs, hc, hinl, hb, hnul, htag⟩ := h
  unfold append
  rw [chars_ok hrep hx]
  simp only [Res.ok_bind]
  generalize hcs : textOf t x = cs at hmax ⊢
  by_cases e : cs = []
  · subst e; rw [if_pos rfl]; exact Or.inl ⟨s, rfl, by simpa using hrep⟩
  · rw [if_neg e]
    by_cases room : cs.length ≤ s.bytes.cap - s.size
    · rw [if_pos room]
      obtain ⟨b1, he1, hc1, hs1⟩ := Bytes.writeN_ok cs s.bytes s.size (by omega)
      simp only [he1, Res.ok_bind]
      obtain ⟨s', he, hh, hsz, hcap, hn, hkeep, htg⟩ := setSize_ok (s := { s with bytes := b1 }) (n := s.size + cs.length)
        (by simp [hc1]; omega) (by simpa [hc1] using hinl)
      refine Or.inl ⟨s', he, by simp [hsz, hs], by simp [hsz, hcap, hc1]; omega,
        fun e => by rw [hcap]; simpa [hc1] using hinl (by rw [← hh]; exact e), fun i hi => ?_, by rw [hsz, hn], fun e => by rw [hsz]; exact htg e⟩
      rw [hsz] at hi
      rw [hkeep i hi]
      show b1.byte i = _
      rw [hs1 i]
      by_cases lt : i < s.size
      · rw [if_neg (by omega), hb i lt, List.getElem?_append_left (by omega)]
      · rw [if_pos ⟨by omega, hi⟩, List.getElem?_append_right (by omega), hs]
    · rw [if_neg room]
      unfold grown
      rw [if_neg (by omega)]
      cases hr : rounded maximum (max (s.size + cs.length) (2 * s.bytes.cap)) with
      | ok cap =>
        simp only [Res.ok_bind]
        have := rounded_ge hr
        exact Or.inl (reallocate_rep hrep cs (by omega))
      | trap =>
        unfold rounded at hr
        split at hr
        · exact Or.inr ⟨rfl, by omega⟩
        · cases hr
      | ub =>
        unfold rounded at hr
        split at hr <;> cases hr

/-- `remove` takes out up to `count` bytes from `index`, and traps past the size. -/
theorem remove_rep {s : Str} {t : List Char} (h : s.Rep t) (index count : Nat) :
    (index ≤ t.length → ∃ s', s.remove index count = .ok s' ∧
      s'.Rep (t.take index ++ t.drop (index + min count (t.length - index)))) ∧
    (t.length < index → s.remove index count = .trap) := by
  have hrep := h
  obtain ⟨hs, hc, hinl, hb, hnul, htag⟩ := h
  refine ⟨fun hi => ?_, fun hi => by unfold remove; rw [if_neg (by omega)]⟩
  unfold remove
  rw [if_pos (by omega)]
  simp only []
  generalize hk : min count (s.size - index) = k
  have hk' : min count (t.length - index) = k := by rw [← hs]; exact hk
  rw [hk']
  have hkle : index + k ≤ s.size := by omega
  -- The bytes after the removed ones, moved down.
  have hmove : ∃ b1, moveBytes s.bytes (index + k) index (s.size - index - k) = .ok b1 ∧ b1.cap = s.bytes.cap ∧
      ∀ j, b1.byte j = if index ≤ j ∧ j < s.size - k then t[j + k]? else s.bytes.byte j := by
    unfold moveBytes
    by_cases z : s.size - index - k = 0
    · rw [if_pos z]
      exact ⟨s.bytes, rfl, rfl, fun j => by rw [if_neg (by omega)]⟩
    · rw [if_neg z, Bytes.readN_ok (s.size - index - k) (index + k) (by omega) (by omega) (fun j hj => hb j (by omega))]
      simp only [Res.ok_bind]
      obtain ⟨b1, he1, hc1, hs1⟩ := Bytes.writeN_ok ((t.drop (index + k)).take (s.size - index - k)) s.bytes index (by simp; omega)
      refine ⟨b1, he1, hc1, fun j => ?_⟩
      rw [hs1 j]
      by_cases m : index ≤ j ∧ j < s.size - k
      · rw [if_pos ⟨m.1, by simp; omega⟩, if_pos m, List.getElem?_take, if_pos (by omega), List.getElem?_drop]
        congr 1; omega
      · rw [if_neg (by simp; omega), if_neg m]
  obtain ⟨b1, he1, hc1, hs1⟩ := hmove
  simp only [he1, Res.ok_bind]
  obtain ⟨s', he, hh, hsz, hcap, hn, hkeep, htg⟩ := setSize_ok (s := { s with bytes := b1 }) (n := s.size - k)
    (by simp [hc1]; omega) (by simpa [hc1] using hinl)
  refine ⟨s', he, by simp [hsz, hs]; omega, by simp [hsz, hcap, hc1]; omega,
    fun e => by rw [hcap]; simpa [hc1] using hinl (by rw [← hh]; exact e), fun i hi => ?_, by rw [hsz, hn], fun e => by rw [hsz]; exact htg e⟩
  rw [hsz] at hi
  rw [hkeep i hi]
  show b1.byte i = _
  rw [hs1 i]
  by_cases lt : i < index
  · rw [if_neg (by omega), hb i (by omega), List.getElem?_append_left (by simp; omega), List.getElem?_take, if_pos lt]
  · rw [if_pos ⟨by omega, hi⟩, List.getElem?_append_right (by simp; omega), List.getElem?_drop]
    simp only [List.length_take]
    congr 1; omega

/-- `operator[]` reads a byte within the size, and traps past it. -/
theorem get_rep {s : Str} {t : List Char} (h : s.Rep t) (index : Nat) :
    (index < t.length → ∃ c, s.get index = .ok c ∧ t[index]? = some c) ∧ (t.length ≤ index → s.get index = .trap) := by
  obtain ⟨hs, hc, hinl, hb, hnul, htag⟩ := h
  refine ⟨fun hi => ?_, fun hi => by unfold get; rw [if_neg (by omega)]⟩
  refine ⟨t[index], ?_, List.getElem?_eq_getElem hi⟩
  unfold get
  rw [if_pos (by omega), Bytes.read_ok (by omega) (by rw [hb index (by omega)]; exact List.getElem?_eq_getElem hi)]

end Str

namespace Str

/-- `replace` puts the text in place of up to `count` bytes from `index`: in new storage when it does
not fit or the text is the string's own, so that the text stays intact while it is copied; else by
moving the later bytes and copying the text in. Past the size it traps. -/
theorem replace_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum index count : Nat) {x : Text} (hx : Valid t x)
    (hsmax : t.length ≤ maximum) (hmax : textLength x ≤ maximum - (t.length - min count (t.length - index))) :
    (index ≤ t.length → ∃ s', s.replace maximum index count x = .ok s' ∧
      s'.Rep (t.take index ++ textOf t x ++ t.drop (index + min count (t.length - index)))) ∧
    (t.length < index → s.replace maximum index count x = .trap) := by
  have hrep := h
  obtain ⟨hs, hc, hinl, hb, hnul, htag⟩ := h
  refine ⟨fun hi => ?_, fun hi => by unfold replace; rw [if_neg (by omega)]⟩
  unfold replace
  rw [if_pos (by omega)]
  simp only []
  generalize hk : min count (s.size - index) = k
  have hk' : min count (t.length - index) = k := by rw [← hs]; exact hk
  rw [hk'] at hmax ⊢
  rw [if_neg (by rw [hs]; omega)]
  have hlen : textLength x = (textOf t x).length := by
    cases x with
    | outside cs => rfl
    | own start len => simp [Valid] at hx; simp [textLength, textOf, List.length_take, List.length_drop]; omega
  rw [hlen]
  have hkle : index + k ≤ s.size := by omega
  have hres : (t.take index ++ textOf t x ++ t.drop (index + k)).length = s.size - k + (textOf t x).length := by
    simp [List.length_take, List.length_drop]; omega
  by_cases fresh : s.size - k + (textOf t x).length > s.bytes.cap || overlaps x
  · rw [if_pos fresh]
    cases hr : rounded maximum (max (s.size - k + (textOf t x).length) s.size) with
    | ok cap =>
      have hge := rounded_ge hr
      simp only [Res.ok_bind]
      rw [hrep.read]
      simp only [Res.ok_bind]
      rw [chars_ok hrep hx]
      simp only [Res.ok_bind]
      obtain ⟨b1, he1, hc1, hs1⟩ := Bytes.writeN_ok (t.take index ++ textOf t x ++ t.drop (index + k)) (Bytes.fresh cap) 0
        (by rw [hres]; simp [Bytes.fresh]; omega)
      simp only [he1, Res.ok_bind]
      rw [Bytes.write_ok b1 '\x00' (by rw [hres, hc1]; simp [Bytes.fresh]; omega)]
      simp only [Res.ok_bind, Res.pure_eq]
      refine ⟨_, rfl, ?_, ?_, ?_, ?_, ?_, ?_⟩
      · show s.size - k + (textOf t x).length = _
        rw [hres]
      · show s.size - k + (textOf t x).length ≤ b1.cap
        rw [hc1]; simp [Bytes.fresh]; omega
      · intro e; cases e
      · intro i hi
        show update b1.byte _ (some '\x00') i = _
        simp only [update]
        rw [if_neg (by rw [hres]; simp at hi; omega), hs1 i, if_pos ⟨Nat.zero_le _, by rw [hres]; simp at hi; omega⟩]
        simp
      · show update b1.byte _ (some '\x00') (s.size - k + (textOf t x).length) = some '\x00'
        rw [← hres]
        simp [update]
      · intro e; cases e
    | trap =>
      unfold rounded at hr
      split at hr
      · omega
      · cases hr
    | ub =>
      unfold rounded at hr
      split at hr <;> cases hr
  · rw [if_neg fresh]
    -- In place, the text is outside the string: its own text overlaps the storage.
    cases x with
    | own start len => simp [overlaps] at fresh
    | outside cs =>
    simp only [textOf] at hres ⊢
    have hfit : s.size - k + cs.length ≤ s.bytes.cap := by simp [textOf] at fresh; omega
    have hmove : ∃ b1, moveBytes s.bytes (index + k) (index + cs.length) (s.size - index - k) = .ok b1 ∧ b1.cap = s.bytes.cap ∧
        ∀ j, b1.byte j = if index + cs.length ≤ j ∧ j < s.size - k + cs.length then t[j - cs.length + k]? else s.bytes.byte j := by
      unfold moveBytes
      by_cases z : s.size - index - k = 0
      · rw [if_pos z]
        exact ⟨s.bytes, rfl, rfl, fun j => by rw [if_neg (by omega)]⟩
      · rw [if_neg z, Bytes.readN_ok (s.size - index - k) (index + k) (by omega) (by omega) (fun j hj => hb j (by omega))]
        simp only [Res.ok_bind]
        obtain ⟨b1, he1, hc1, hs1⟩ := Bytes.writeN_ok ((t.drop (index + k)).take (s.size - index - k)) s.bytes (index + cs.length)
          (by simp; omega)
        refine ⟨b1, he1, hc1, fun j => ?_⟩
        rw [hs1 j]
        by_cases m : index + cs.length ≤ j ∧ j < s.size - k + cs.length
        · rw [if_pos ⟨m.1, by simp; omega⟩, if_pos m, List.getElem?_take, if_pos (by omega), List.getElem?_drop]
          congr 1; omega
        · rw [if_neg (by simp; omega), if_neg m]
    obtain ⟨b1, he1, hc1, hs1⟩ := hmove
    simp only [he1, Res.ok_bind, chars]
    obtain ⟨b2, he2, hc2, hs2⟩ := Bytes.writeN_ok cs b1 index (by rw [hc1]; omega)
    simp only [Res.ok_bind, he2]
    obtain ⟨s', he, hh, hsz, hcap, hn, hkeep, htg⟩ := setSize_ok (s := { s with bytes := b2 }) (n := s.size - k + cs.length)
      (by simp [hc2, hc1]; omega) (by simpa [hc2, hc1] using hinl)
    refine ⟨s', he, by rw [hsz, hres], by simp [hsz, hcap, hc2, hc1]; omega,
      fun e => by rw [hcap]; simpa [hc2, hc1] using hinl (by rw [← hh]; exact e), fun i hi => ?_, by rw [hsz, hn],
      fun e => by rw [hsz]; exact htg e⟩
    rw [hsz] at hi
    rw [hkeep i hi]
    show b2.byte i = _
    rw [hs2 i]
    by_cases lt : i < index
    · rw [if_neg (by omega), hs1 i, if_neg (by omega), hb i (by omega), List.getElem?_append_left (by simp; omega),
        List.getElem?_append_left (by simp; omega), List.getElem?_take, if_pos lt]
    · by_cases mid : i < index + cs.length
      · rw [if_pos ⟨by omega, mid⟩, List.getElem?_append_left (by simp; omega), List.getElem?_append_right (by simp; omega)]
        simp only [List.length_take]
        congr 1; omega
      · rw [if_neg (by omega), hs1 i, if_pos ⟨by omega, hi⟩, List.getElem?_append_right (by simp; omega), List.getElem?_drop]
        simp only [List.length_append, List.length_take]
        congr 1; omega

end Str

namespace Str

/-- A new string holds no text. -/
theorem empty_rep : empty.Rep [] := by
  refine ⟨rfl, by simp [empty, inline], fun _ => rfl, fun i hi => by simp [empty] at hi, by simp [empty], fun _ => ?_⟩
  simp [empty, inline]

/-- `reserve` keeps the text, with room for `count` bytes, short of the maximum. -/
theorem reserve_rep {s : Str} {t : List Char} (h : s.Rep t) (maximum count : Nat) :
    (∃ s', s.reserve maximum count = .ok s' ∧ s'.Rep t ∧ count ≤ s'.bytes.cap) ∨
      (s.reserve maximum count = .trap ∧ s.bytes.cap < count ∧ maximum < count) := by
  unfold reserve
  by_cases le : count ≤ s.bytes.cap
  · rw [if_pos le]; exact Or.inl ⟨s, rfl, h, le⟩
  · rw [if_neg le]
    cases hr : rounded maximum count with
    | ok cap =>
      have hge := rounded_ge hr
      obtain ⟨s', he, hs'⟩ := reallocate_rep h [] (cap := cap) (by have := h.1; have := h.2.1; simp; omega)
      simp only [Res.ok_bind]
      refine Or.inl ⟨s', he, by simpa using hs', ?_⟩
      unfold reallocate at he
      rw [h.read] at he
      simp only [Res.ok_bind] at he
      obtain ⟨b1, he1, hc1, -⟩ := Bytes.writeN_ok (t ++ []) (Bytes.fresh cap) 0 (by simp [Bytes.fresh]; have := h.1; have := h.2.1; omega)
      rw [he1] at he
      simp only [Res.ok_bind] at he
      rw [Bytes.write_ok b1 '\x00' (by rw [hc1]; simp [Bytes.fresh]; have := h.1; have := h.2.1; omega)] at he
      simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he
      subst he
      show count ≤ b1.cap
      rw [hc1]; simpa [Bytes.fresh] using hge
    | trap =>
      unfold rounded at hr
      split at hr
      · exact Or.inr ⟨by simp, by omega, by omega⟩
      · cases hr
    | ub =>
      unfold rounded at hr
      split at hr <;> cases hr

end Str

end TbcDs

