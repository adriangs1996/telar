import TbcHeap.StringAccess
import TbcHeap.MapGrow
import TbcDs.StringRest

/-!
# `ds::String<SystemAllocator>`'s size changes, as lowered

The triples of the members that set the `String`'s size within its storage, against `TbcDs/StringRest.lean`:
the private `setSize(n)`, on which the others rest, `clear()`, `truncate(count)`, `resizeForOverwrite(count)`
(through `reserve`), `resize(count, fill)` (`reserve`, then a `memset` of the new bytes through
`storageMut().data()`) and `pop()` (through `view().back()` and `Option<char>`'s constructors), with the
leaves `string_view::back()`, `Option<char>(None)` and `Option<char>(const char&&)`.

`setSize` writes the size, on the heap the field at `+16` and inline the tag at `+31`, and the NUL after the
bytes, and reads only the fields that say where the storage is (`Shape`), not the text: `resize` calls it
after its `memset` overwrote the old NUL, where `StrAt` does not hold. `tag()` and `onHeap()` are proven
again here for that weaker precondition. `resizeForOverwrite` leaves its new bytes unwritten: its `String`
holds the first bytes of the text and the NUL after the new size (`StrSized`), and says nothing of the bytes
between.
-/

namespace TbcHeap.Lowered.StringSize

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.StringAccess
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)
open TbcHeap.Flow

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## The representation, its text aside -/

/-- The `String`'s fields that say where its storage is, as `s` says, its bytes aside: its block reached
only through its root, the allocator at `+0`, and inline the tag `23 - size` at `+31`, or on the heap the
start of storage `hb` at `+8`, a block of `capacity + 1` bytes from the heap reached only through its root,
the size at `+16` and the flagged capacity at `+24`. -/
structure Shape (m : Mem) (pb off : Nat) (s : TbcDs.Str) : Prop where
  own : m.Own pb
  fits : off + 32 ≤ (m.blocks pb).size
  memory : ∃ q, m.read (.ptr pb off 0) .ptr = some q ∧ MemTy.ptr.admits q = true
  repr : (s.heap = false ∧ s.bytes.cap = 23 ∧ s.size ≤ 23 ∧ m.read (.ptr pb (off + 31) 0) i8 = some (.int (23 - s.size))) ∨
    (s.heap = true ∧ s.size ≤ s.bytes.cap ∧ s.bytes.cap < 2 ^ 62 ∧ s.bytes.cap + 1 ≤ ptrdiffMax ∧ ∃ hb, hb ≠ pb ∧
      Owns m pb off hb ∧ m.read (.ptr pb (off + 16) 0) u64 = some (.int s.size) ∧
      m.read (.ptr pb (off + 24) 0) u64 = some (.int (s.bytes.cap + heapFlag)) ∧ m.Own hb ∧
      (m.blocks hb).kind = .heap ∧ (m.blocks hb).size = s.bytes.cap + 1)

/-- Byte `i` of the storage reads the `char` `v`. -/
def ByteAt (m : Mem) (pb off : Nat) (s : TbcDs.Str) (i : Nat) (v : Int) : Prop :=
  ∃ b o, DataOf m pb off s (.ptr b o 0) ∧ m.read (.ptr b (o + i) 0) i8 = some (.int v)

/-- The `String` at `off` of `pb` holds `s.size` bytes followed by the NUL, of which the first are `t`, as
`TbcDs`'s `Sized` says; the others are not specified. With `t` all of them, it is `StrAt` (`StrSized.strAt`). -/
structure StrSized (m : Mem) (pb off : Nat) (s : TbcDs.Str) (t : List Char) : Prop where
  sized : s.Sized t
  bytes : Bytes8 t
  shape : Shape m pb off s
  text : ∀ i (h : i < t.length), ByteAt m pb off s i (sbyte t[i])
  nul : ByteAt m pb off s s.size 0

/-! ## Specifications -/

/-- What `tag()` and `onHeap()` need here: a fresh memory, `this`, and the `String`'s `Shape`. -/
def ShapePre (pb off : Nat) (s : TbcDs.Str) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0] ∧ Shape m pb off s

/-- What `setSize(n)` writes: inline, the NUL at inline byte `n` and the tag; on the heap, the size and the
NUL at byte `n` of the storage. -/
def SizeCells (m : Mem) (pb off : Nat) (s : TbcDs.Str) (n : Nat) (cs : List (Value × Nat)) : Prop :=
  (s.heap = false ∧ cs = [(.ptr pb (off + 8 + n) 0, 1), (.ptr pb (off + 31) 0, 1)]) ∨
    (s.heap = true ∧ ∃ hb, Owns m pb off hb ∧ cs = [(.ptr pb (off + 16) 0, 8), (.ptr hb n 0, 1)])

/-- What `setSize(n)` needs: the `String`'s `Shape`, its text aside, and a size within the capacity: past
it, the hardened `span::operator[]` or `Array::atMut` would trap, where `TbcDs`'s `setSize` is undefined. -/
def SetSizePre (pb off : Nat) (s : TbcDs.Str) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int n] ∧ Shape m pb off s ∧ n ≤ s.bytes.cap

/-- `setSize(n)`: the `Shape` of `TbcDs`'s `setSize`, of size `n`, the NUL at byte `n`, and nothing else
written but `SizeCells`; nothing allocated. -/
def SetSizePost (pb off : Nat) (s : TbcDs.Str) (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ s' cs, s.setSize n = .ok s' ∧ Shape m' pb off s' ∧ ByteAt m' pb off s' n 0 ∧
      SizeCells m pb off s n cs ∧ KeepsOut m.next m m' cs (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧
      m.next ≤ m'.next
  | _, _ => False

/-- A call that wrote only the `String`'s 32 bytes and its storage, which it still owns, kept its allocator,
and allocated nothing. -/
structure InPlace (pb off : Nat) (m m' : Mem) : Prop where
  keeps : KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off)
  owns : ∀ hb, Owns m pb off hb → Owns m' pb off hb
  memory : m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr
  fresh : m'.Fresh
  dead : m'.DeadFrom m.next
  next : m.next ≤ m'.next

/-- `clear()`: the `String` holds no text, as `TbcDs`'s `clear` gives it, in place. -/
def ClearPost (pb off : Nat) (s : TbcDs.Str) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.clear = .ok s' ∧ StrAt m' pb off s' [] ∧ InPlace pb off m m'
  | _, _ => False

/-- `truncate(count)`: the first `count` bytes, as `TbcDs`'s `truncate` gives them; shorter, in place,
else only loading. -/
def TruncatePost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.truncate c = .ok s' ∧ StrAt m' pb off s' (t.take c) ∧
      ((c < t.length ∧ InPlace pb off m m') ∨ (t.length ≤ c ∧ Loads m m'))
  | _, _ => False

/-- `resizeForOverwrite(count)`: `count` bytes, of which the first `min count size` are the text's and the
others not written, as `TbcDs`'s `resizeForOverwrite` gives them, its allocator as it was: within the
capacity in place, past it in new storage, a block from `m.next` on, the old freed. `std::bad_array_new_length`
past the maximum, and `std::bad_alloc` on `malloc`'s null, only past the capacity, leave it as it was. -/
def ResizeOwPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.resizeForOverwrite maximum c = .ok s' ∧ s'.size = c ∧ StrSized m' pb off s' (t.take c) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      ((c ≤ s.bytes.cap ∧ InPlace pb off m m') ∨ (s.bytes.cap < c ∧ Rewrites pb off m m' ∧
        (∀ hb', Owns m pb off hb' → (m'.blocks hb').alive = false) ∧ ∃ hb, Owns m' pb off hb ∧ m.next ≤ hb))
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ s.resizeForOverwrite maximum c = .trap) ∨
      (e = "std::bad_alloc" ∧ s.bytes.cap < c ∧ s.resizeForOverwrite maximum c ≠ .trap)) ∧ Intact pb off s t m m'
  | _, _ => False

/-- What `resize(count, fill)` needs: the `String`, a count, a `std::size_t`, and a byte, as a `char`. -/
def ResizePre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (f : Char) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [.int c, .int (sbyte f)] m vs ∧ c < 2 ^ 64 ∧ f.toNat < 256

/-- `resize(count, fill)`: the first `count` bytes of the text, then `fill` up to `count`, as `TbcDs`'s `resize`
gives them, its allocator as it was: within the capacity in place, past it in new storage, a block from
`m.next` on, the old freed. `std::bad_array_new_length` past the maximum, and `std::bad_alloc` on `malloc`'s
null, only past the capacity, leave it as it was. -/
def ResizePost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (f : Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.resize maximum c f = .ok s' ∧ StrAt m' pb off s' (t.take c ++ List.replicate (c - t.length) f) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      ((c ≤ s.bytes.cap ∧ InPlace pb off m m') ∨ (s.bytes.cap < c ∧ Rewrites pb off m m' ∧
        (∀ hb', Owns m pb off hb' → (m'.blocks hb').alive = false) ∧ ∃ hb, Owns m' pb off hb ∧ m.next ≤ hb))
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ s.resize maximum c f = .trap) ∨
      (e = "std::bad_alloc" ∧ s.bytes.cap < c ∧ s.resize maximum c f ≠ .trap)) ∧ Intact pb off s t m m'
  | _, _ => False

/-- `p` designates an `Option<char>` that holds `x`: `full_` at `+1`, and the `char` at `p` when full. -/
def OptCharAt (m : Mem) (p : Value) (x : Option Char) : Prop :=
  m.read (p.shift 1) bool = some (.int (if x.isSome then 1 else 0)) ∧ ∀ c, x = some c → m.read p i8 = some (.int (sbyte c))

/-- What `pop()` needs: the result's slot, 2 bytes of a block whose root may write them, apart from the
`String` and its storage, as `VecInt.PopPre`; the `String`; and the global `none`, whose address the empty
path takes. -/
def PopPre (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ StrAt m pb off s t ∧
    (∃ rb ro nr, r = .ptr rb ro 0 ∧ m.Root rb nr ∧ ro + 2 ≤ nr ∧ rb ≠ pb ∧ ∀ hb, Owns m pb off hb → rb ≠ hb) ∧
    ∃ g, m.globals noneGlobal.name = some g

/-- `pop()`: the `Option` of the last byte, and the text without it, as `TbcDs`'s `pop` gives them; only the
`Option`'s 2 bytes and the `String`, in place, written. -/
def PopPost (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.pop = .ok (t.getLast?, s') ∧ StrAt m' pb off s' t.dropLast ∧ OptCharAt m' r t.getLast? ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32), (r, 2)] (Owns m pb off) ∧ (∀ hb, Owns m pb off hb → Owns m' pb off hb) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- What `string_view::back()` needs: a fresh memory and `this`, in a block reached only through its root,
a view of `n` bytes from `o` of a block reached only through its root. -/
def BackPre (r : Value) (b o : Nat) (tg : Tag) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  ViewPre r (.ptr b o tg) n m vs ∧ m.Own b ∧ o + n ≤ (m.blocks b).size ∧ ∃ rb ro, r = .ptr rb ro 0 ∧ m.Own rb

/-- It returns the last byte's address, only loading; empty, libc++'s hardened check traps. -/
def BackPost (b o : Nat) (tg : Tag) (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => 0 < n ∧ p = .ptr b (o + (n - 1)) tg ∧ Loads m m'
  | .trap, m' => n = 0 ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `Option<char>(None)` needs: a fresh memory and the slot, 2 bytes writable. -/
def NonePre (r : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r] ∧ m.CanWrite r ∧ Fits m r 2

/-- It stores an empty `Option`, and writes nothing else. -/
def NonePost (r : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => OptCharAt m' r none ∧ Writes m m' r 2
  | _, _ => False

/-- What `Option<char>(const char&&)` needs: a fresh memory, the slot, 2 bytes writable, and `q`, in a block
reached only through its root, whose `char` reads `c`. -/
def SomePre (r q : Value) (c : Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, q] ∧ m.CanWrite r ∧ Fits m r 2 ∧ (∃ qb qo, q = .ptr qb qo 0 ∧ m.Own qb) ∧
    m.read q i8 = some (.int (sbyte c))

/-- It stores a full `Option` of `c`, and writes nothing else. -/
def SomePost (r : Value) (c : Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => OptCharAt m' r (some c) ∧ Writes m m' r 2
  | _, _ => False

/-! ## The representation's facts -/

theorem shape_lt {m : Mem} {pb off : Nat} {s : TbcDs.Str} (h : Shape m pb off s) (fresh : m.Fresh) : pb < m.next :=
  own_lt h.own fresh

/-- Two blocks a `String` owns are one: `data` reads one pointer. -/
theorem owns_unique {m : Mem} {pb off hb hb' : Nat} (h : Owns m pb off hb) (h' : Owns m pb off hb') : hb = hb' := by
  unfold Owns at h h'; rw [h] at h'; cases h'; rfl

theorem str_shape {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    Shape m pb off s := by
  refine ⟨h.own, h.fits, h.memory, ?_⟩
  have sz := h.rep.1
  rcases h.repr with ⟨hs, -, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · have cap := h.rep.2.2.1 hs
    have le := h.rep.2.1
    simp only [TbcDs.Str.inline] at cap
    exact Or.inl ⟨hs, cap, by omega, by rw [sz]; exact tg⟩
  · exact Or.inr ⟨hs, h.rep.2.1, c1, c2, hb, ne, r8, by rw [sz]; exact r16, r24, ht.own, ht.heap, ht.size⟩

theorem str_sized {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    StrSized m pb off s t := by
  have sz := h.rep.1
  refine ⟨h.rep.sized, h.bytes, str_shape h, fun i hi => ?_, ?_⟩
  · rcases h.repr with ⟨hs, ht, -⟩ | ⟨hs, -, -, hb, -, r8, -, -, ht⟩
    · exact ⟨pb, off + 8, Or.inl ⟨hs, rfl⟩, ht.1 i hi⟩
    · exact ⟨hb, 0, Or.inr ⟨hs, hb, r8, rfl⟩, ht.text.1 i hi⟩
  · rw [sz]
    rcases h.repr with ⟨hs, ht, -⟩ | ⟨hs, -, -, hb, -, r8, -, -, ht⟩
    · exact ⟨pb, off + 8, Or.inl ⟨hs, rfl⟩, ht.2⟩
    · exact ⟨hb, 0, Or.inr ⟨hs, hb, r8, rfl⟩, ht.text.2⟩

/-- A byte of an inline `String`'s storage. -/
theorem ByteAt.inline {m : Mem} {pb off : Nat} {s : TbcDs.Str} {i : Nat} {v : Int} (h : ByteAt m pb off s i v)
    (hs : s.heap = false) : m.read (.ptr pb (off + 8 + i) 0) i8 = some (.int v) := by
  obtain ⟨b, o, d, rd⟩ := h
  rcases d with ⟨-, de⟩ | ⟨hs', -⟩
  · cases de; exact rd
  · rw [hs] at hs'; cases hs'

/-- A byte of a heap `String`'s storage. -/
theorem ByteAt.heap {m : Mem} {pb off hb : Nat} {s : TbcDs.Str} {i : Nat} {v : Int} (h : ByteAt m pb off s i v)
    (hs : s.heap = true) (ow : Owns m pb off hb) : m.read (.ptr hb i 0) i8 = some (.int v) := by
  obtain ⟨b, o, d, rd⟩ := h
  rcases d with ⟨hs', -⟩ | ⟨-, hb', ow', de⟩
  · rw [hs] at hs'; cases hs'
  · cases de; rw [owns_unique ow ow']; simpa using rd

theorem StrSized.strAt {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrSized m pb off s t)
    (e : t.length = s.size) : StrAt m pb off s t := by
  refine ⟨h.sized.rep e, h.bytes, h.shape.own, h.shape.fits, h.shape.memory, ?_⟩
  rcases h.shape.repr with ⟨hs, -, -, tg⟩ | ⟨hs, -, c1, c2, hb, ne, ow, r16, r24, own, kind, size⟩
  · exact Or.inl ⟨hs, ⟨fun i hi => (h.text i hi).inline hs, by rw [e]; exact h.nul.inline hs⟩, by rw [e]; exact tg⟩
  · refine Or.inr ⟨hs, c1, c2, hb, ne, ow, by rw [e]; exact r16, r24, ⟨own, kind, size, ⟨fun i hi => ?_, ?_⟩⟩⟩
    · simpa using (h.text i hi).heap hs ow
    · rw [e]; simpa using h.nul.heap hs ow

/-- A memory that keeps every object below `m.next` keeps the `Shape`. -/
theorem Shape.of_keepsAll {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} (h : Shape m pb off s) (fresh : m.Fresh)
    (k : KeepsAll m.next m m') : Shape m' pb off s := by
  have K := k .null 0
  have rd : ∀ b o ty, b < m.next → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun b o ty lt => K.read b o 0 ty lt fun _ _ _ e => by cases e
  have plt := shape_lt h fresh
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨K.own pb plt h.own, by rw [(K.root pb _ plt h.own.root).2.1]; exact h.fits, ⟨q, by rw [rd _ _ _ plt]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, c, le, tg⟩ | ⟨hs, le, c1, c2, hb, ne, ow, r16, r24, own, kind, size⟩
  · exact Or.inl ⟨hs, c, le, by rw [rd _ _ _ plt]; exact tg⟩
  · have hlt := own_lt own fresh
    exact Or.inr ⟨hs, le, c1, c2, hb, ne, by unfold Owns; rw [rd _ _ _ plt]; exact ow, by rw [rd _ _ _ plt]; exact r16,
      by rw [rd _ _ _ plt]; exact r24, K.own hb hlt own, by rw [K.kind hb hlt]; exact kind,
      by rw [(K.root hb _ hlt own.root).2.1]; exact size⟩

/-- A byte that reads, in a memory that keeps every object below `m.next`. -/
theorem ByteAt.of_keepsAll {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {i : Nat} {v : Int} (h : ByteAt m pb off s i v)
    (sh : Shape m pb off s) (fresh : m.Fresh) (k : KeepsAll m.next m m') : ByteAt m' pb off s i v := by
  have K := k .null 0
  have rd : ∀ b o ty, b < m.next → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun b o ty lt => K.read b o 0 ty lt fun _ _ _ e => by cases e
  have plt := shape_lt sh fresh
  obtain ⟨b, o, d, r⟩ := h
  rcases d with ⟨hs, de⟩ | ⟨hs, hb, ow, de⟩
  · cases de; exact ⟨pb, off + 8, Or.inl ⟨hs, rfl⟩, by rw [rd _ _ _ plt]; exact r⟩
  · cases de
    have hlt : b < m.next := by
      rcases sh.repr with ⟨hs', -⟩ | ⟨-, -, -, -, hb', -, ow', -, -, own, -⟩
      · rw [hs] at hs'; cases hs'
      · rw [owns_unique ow ow']; exact own_lt own fresh
    exact ⟨b, 0, Or.inr ⟨hs, b, by unfold Owns; rw [rd _ _ _ plt]; exact ow, rfl⟩, by rw [rd _ _ _ hlt]; exact r⟩

theorem StrSized.of_keepsAll {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrSized m pb off s t)
    (fresh : m.Fresh) (k : KeepsAll m.next m m') : StrSized m' pb off s t :=
  ⟨h.sized, h.bytes, h.shape.of_keepsAll fresh k, fun i hi => (h.text i hi).of_keepsAll h.shape fresh k,
    h.nul.of_keepsAll h.shape fresh k⟩

/-! ## `tag()` and `onHeap()` of a `Shape` -/

/-- The byte at `+31`, read as a `char` and cast to `unsigned char`, is the tag. -/
theorem Shape.tag_read {m : Mem} {pb off : Nat} {s : TbcDs.Str} (h : Shape m pb off s) :
    ∃ x : Int, m.read (.ptr pb (off + 31) 0) i8 = some (.int x) ∧ (⟨8, false⟩ : IntTy).wrap x = tagOf s ∧
      tagOf s < 256 := by
  rcases h.repr with ⟨hs, -, le, tg⟩ | ⟨hs, -, c1, -, hb, -, -, -, r24, -⟩
  · refine ⟨_, tg, ?_, by simp [tagOf, hs]; omega⟩
    simp only [tagOf, hs, Bool.false_eq_true, ite_false, IntTy.wrap]
    rw [Int.emod_eq_of_lt (by omega) (by omega)]
    omega
  · have r := read_byte_of_read (j := 7) true r24 rfl (by decide)
    rw [show off + 24 + 7 = off + 31 by omega] at r
    refine ⟨_, r, ?_, by simp [tagOf, hs]; omega⟩
    have e : ((s.bytes.cap : Int) + (heapFlag : Nat)) / 256 ^ 7 % 256 = ((128 + s.bytes.cap / 2 ^ 56 : Nat) : Int) := by
      simp only [heapFlag]
      have : s.bytes.cap < 4611686018427387904 := c1
      rw [show ((256 : Int) ^ 7) = 72057594037927936 from rfl, show (2 : Nat) ^ 56 = 72057594037927936 from rfl,
        show (2 : Nat) ^ 63 = 9223372036854775808 from rfl]
      omega
    rw [e, wrap_u8_i8 (by omega) (by omega)]
    simp [tagOf, hs]

/-- The tag's top bit is the heap flag. -/
theorem Shape.and_tag {m : Mem} {pb off : Nat} {s : TbcDs.Str} (h : Shape m pb off s) :
    BitOp.eval .and ⟨64, false⟩ (tagOf s : Nat) (128 : Nat) = ((if s.heap then 128 else 0 : Nat) : Int) := by
  have k1 : ∀ y, y < 24 → y &&& 128 = 0 := by decide
  have k2 : ∀ c, c < 64 → (128 + c) &&& 128 = 128 := by decide
  obtain ⟨-, -, -, tl⟩ := h.tag_read
  simp only [BitOp.eval, bitsOf64 (show tagOf s < 2 ^ 64 by omega), bitsOf64 (show 128 < 2 ^ 64 by decide)]
  rcases h.repr with ⟨hs, -, le, -⟩ | ⟨hs, -, c1, -⟩
  · simp only [tagOf, hs, Bool.false_eq_true, ite_false]
    rw [show Nat.land (23 - s.size) 128 = 0 from k1 _ (by omega)]
    rfl
  · simp only [tagOf, hs, ite_true]
    rw [show Nat.land (128 + s.bytes.cap / 2 ^ 56) 128 = 128 from k2 _ (by omega)]
    rfl

/-- A frame that keeps every block below `M.next` keeps the `Shape` and the `String`'s block. -/
private theorem fr_shape {M m : Mem} {l : List Nat} {pb off : Nat} {s : TbcDs.Str} (F : Fr M m l) (h : Shape M pb off s)
    (fresh : M.Fresh) : Shape m pb off s :=
  h.of_keepsAll fresh (KeepsAll.of_blocks F.low)

set_option maxHeartbeats 1600000 in
/-- `tag()`: the tag byte, unsigned; it changes nothing below the call. `StringRead.tag_core` needs `StrAt`,
which `resize` breaks before its `setSize`; this one needs only the `Shape`. -/
theorem tagS_correct (P : Program) (found_ai : P.find operator__Fn_7.name = some operator__Fn_7)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_7 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (pb off : Nat) (s : TbcDs.Str) :
    Triple P tagFn (ShapePre pb off s) (UPost fun _ v => v = .int (tagOf s)) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := shape_lt h fresh
  obtain ⟨x, hx, ex, tlt⟩ := h.tag_read
  have acc : tagFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, tagFn, MemTy.admits]
  let mE := (m.allocLocals tagFn.locals [.ptr pb off 0]).1
  let fr := entry tagFn m
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  have ai23 : Triple P operator__Fn_7 (ArrIndexPre pb (off + 8) 0 23)
      (UPost fun _ v => v = .ptr pb (off + 8 + 23) 0) :=
    tmono (spec_ai pb (off + 8) 0 23) fun _ _ r _ _ q => by
      cases r with
      | ret rv =>
        cases rv with
        | none => exact q.elim
        | some v => exact ⟨q.2.1, q.2.2⟩
      | trap => exact absurd q.1 (by decide)
      | unwind _ => exact q.elim
  -- `live 1`; `this + 8` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) F0 rfl (by simp [fr, tagFn]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have S1 := fr_shape F1 h fresh
  obtain ⟨m2, st2, F2, v1, e2, -, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr1)
    (v := .ptr pb (off + 8) 0) F1 s1 (by omega) rfl
    (rvalue_offset v0a.loc v0a.own v0a.read (offset_in 8 S1.own.1 (by have := S1.fits; omega))) rfl
  -- `live 2`; `operator[](23)` into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr2) (x := 2)
    (b0 := m.next + 2) F2 rfl (by simp [fr2, fr1, fr, tagFn]) rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v1a := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  have S3 := fr_shape F3 h fresh
  obtain ⟨p, m4, k4, rfl, u4, R4⟩ := call_u (o := orc) (k := k) (fr := fr3) ai23 rfl
    (operands_cons v1a.operand (operands_cons (operand_const 23) operands_nil)) found_ai
    ⟨F3.inv.fresh, rfl, by decide, S3.own.1, by have := S3.fits; omega⟩
  obtain ⟨m5, st5, F5, v2, e5, -, -⟩ := resume_step (P := P) (o := orc) (k := k4) (fr := fr3)
    (v := .ptr pb (off + 8 + 23) 0) F3 u4 s2 (by omega) (by omega) rfl rfl
  -- `live 3`; the byte at `+31`, as `unsigned char`, into it.
  let fr5 := fr3.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := P) (o := orc) (k := k4) (fr := fr5) (x := 3)
    (b0 := m.next + 3) F5 rfl (by simp [fr5, fr3, fr2, fr1, fr, tagFn]) rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v2a := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  have S6 := fr_shape F6 h fresh
  have rd6 : m6.read (.ptr pb (off + 8 + 23 + 0) 0) i8 = some (.int x) := by
    rw [show off + 8 + 23 + 0 = off + 31 by omega, F6.rd plt]; exact hx
  obtain ⟨m7, st7, F7, v3, e7, -, -⟩ := assign_step (P := P) (o := orc) (k := k4) (fr := fr6) (v := .int (tagOf s))
    F6 s3 (by omega) rfl (by rw [rvalue_cast (int_of_operand (op_at v2a S6.own rd6)), ex])
    (by simp [MemTy.admits, IntTy.holds]; omega)
  -- `live 4`; the tag, as `std::size_t`, into it; returned.
  let fr7 := fr6.next
  obtain ⟨m8, st8, F8, s4, e8, T8, -⟩ := live_step (P := P) (o := orc) (k := k4) (fr := fr7) (x := 4)
    (b0 := m.next + 4) F7 rfl (by simp [fr7, fr6, fr5, fr3, fr2, fr1, fr, tagFn]) rfl
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 4 m7.next }.next
  have v3a := T8 3 _ _ _ (by decide) (by omega) (by omega) v3
  obtain ⟨m9, st9, F9, v4, e9, -, -⟩ := assign_step (P := P) (o := orc) (k := k4) (fr := fr8) (v := .int (tagOf s))
    F8 s4 (by omega) rfl (rvalue_cast_eq v3a.int (wrap64 (by omega))) (holds64 (by omega))
  obtain ⟨st10, U⟩ := ret_step (P := P) (o := orc) (k := k4) (fr := fr8.next) F9 v4 rfl
  have R : Reach P orc (tagFn.call m [.ptr pb off 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans (Reach.one st3)
      |>.trans R4 |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans (Reach.one st7)
      |>.trans (Reach.one st8) |>.trans (Reach.one st9) |>.trans (Reach.one st10)
  exact R.done (r := .ret (some (.int (tagOf s)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

set_option maxHeartbeats 1600000 in
/-- `onHeap()`: whether the storage is on the heap; it changes nothing below the call. As `tagS_correct`, for a
`Shape` where `StringRead.onHeap_core` needs `StrAt`. -/
theorem onHeapS_correct (P : Program) (found_tag : P.find tagFn.name = some tagFn)
    (found_ai : P.find operator__Fn_7.name = some operator__Fn_7)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_7 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (pb off : Nat) (s : TbcDs.Str) :
    Triple P onHeapFn (ShapePre pb off s) (UPost fun _ v => v = .int (if s.heap then 1 else 0)) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨-, -, -, tlt⟩ := h.tag_read
  have acc : onHeapFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, onHeapFn, MemTy.admits]
  let mE := (m.allocLocals onHeapFn.locals [.ptr pb off 0]).1
  let fr := entry onHeapFn m
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`; `tag()` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) F0 rfl (by simp [fr, onHeapFn]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨w, m2, k2, rfl, u2, R2⟩ := call_u (o := orc) (k := k) (fr := fr1) (tagS_correct P found_ai spec_ai pb off s) rfl
    (operands_cons v0a.operand operands_nil) found_tag ⟨F1.inv.fresh, rfl, fr_shape F1 h fresh⟩
  obtain ⟨m3, st3, F3, v1, e3, -, -⟩ := resume_step (P := P) (o := orc) (k := k2) (fr := fr1)
    (v := .int (tagOf s)) F1 u2 s1 (by omega) (by omega) rfl (holds64 (by omega))
  -- `live 2`; `tag & 128` into it.
  let fr3 := fr1.next
  obtain ⟨m4, st4, F4, s2, e4, T4, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := fr3) (x := 2)
    (b0 := m.next + 2) F3 rfl (by simp [fr3, fr1, fr, onHeapFn]) rfl
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 2 m3.next }.next
  have v1a := T4 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m5, st5, F5, v2, e5, -, -⟩ := assign_step (P := P) (o := orc) (k := k2) (fr := fr4)
    (v := .int ((if s.heap then 128 else 0 : Nat) : Int)) F4 s2 (by omega) rfl
    (by rw [rvalue_bitop' v1a.int (int_const 128)]; exact congrArg (fun n => Res.ok (m4, Value.int n)) h.and_tag)
    (holds64 (by split <;> omega))
  -- `live 3`; `0` into it.
  let fr5 := fr4.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := fr5) (x := 3)
    (b0 := m.next + 3) F5 rfl (by simp [fr5, fr4, fr3, fr1, fr, onHeapFn]) rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v2a := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m7, st7, F7, v3, e7, T7, -⟩ := assign_step (P := P) (o := orc) (k := k2) (fr := fr6)
    (v := .int ((0 : Nat) : Int)) F6 s3 (by omega) rfl (rvalue_cast_eq (int_const 0) (wrap64 (a := 0) (by decide)))
    (holds64 (by decide))
  have v2b := T7 2 _ _ _ (by omega) v2a
  -- `live 4`; `!= 0` into it; returned.
  let fr7 := fr6.next
  obtain ⟨m8, st8, F8, s4, e8, T8, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := fr7) (x := 4)
    (b0 := m.next + 4) F7 rfl (by simp [fr7, fr6, fr5, fr4, fr3, fr1, fr, onHeapFn]) rfl
  let fr8 : Frame := { fr7 with locals := fr7.locals.set 4 m7.next }.next
  have v2c := T8 2 _ _ _ (by decide) (by omega) (by omega) v2b
  have v3a := T8 3 _ _ _ (by decide) (by omega) (by omega) v3
  obtain ⟨m9, st9, F9, v4, e9, -, -⟩ := assign_step (P := P) (o := orc) (k := k2) (fr := fr8)
    (v := .int (if s.heap then 1 else 0)) F8 s4 (by omega) rfl
    (by rw [rvalue_binop' v2c.int v3a.int (TbcHeap.Lowered.VecInt.ne_eval (by split <;> omega) (by decide))]
        cases s.heap <;> rfl)
    (by cases s.heap <;> rfl)
  obtain ⟨st10, U⟩ := ret_step (P := P) (o := orc) (k := k2) (fr := fr8.next) F9 v4 rfl
  have R : Reach P orc (onHeapFn.call m [.ptr pb off 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3) |>.trans (Reach.one st4)
      |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans (Reach.one st7)
      |>.trans (Reach.one st8) |>.trans (Reach.one st9) |>.trans (Reach.one st10)
  exact R.done (r := .ret (some (.int (if s.heap then 1 else 0)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-! ## `setSize(n)` -/

set_option maxHeartbeats 8000000 in
/-- On the heap: `heap.size = size; storageOf(heap)[size] = '\0'`. -/
private theorem setSize_heap (P : Program)
    (found_st : P.find storageOfFn.name = some storageOfFn)
    (found_si : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_st : ∀ r pb off hb cap, Triple P storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap))
    (spec_si : ∀ r b o tg n i, Triple P operator__Fn_5 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i))
    {pb off n : Nat} {s : TbcDs.Str} {m0 m : Mem} {L : List Nat} {o : Oracle} {k : Nat} {vs0 : List Value}
    (fresh0 : m0.Fresh) (h0 : Shape m0 pb off s) (hs : s.heap = true) (hn : n ≤ s.bytes.cap)
    (I : Inv [] (fun _ => False) m0 m L) (hm : m0.next + 7 ≤ m.next)
    (v0 : Val m (F setSizeFn L 1 0) 0 m0.next .ptr (.ptr pb off 0))
    (v1 : Val m (F setSizeFn L 1 0) 1 (m0.next + 1) u64 (.int n))
    (l3 : L[3]? = some (m0.next + 3)) (l4 : L[4]? = some (m0.next + 4)) (l5 : L[5]? = some (m0.next + 5))
    (l6 : L[6]? = some (m0.next + 6)) :
    Fin P o (St m k (F setSizeFn L 1 0)) (SetSizePost pb off s n m0 vs0) := by
  have plt := shape_lt h0 fresh0
  have hn0 := I.next
  obtain ⟨-, -, c1, c2, hb, hbne, ow, -, r24, hown, hkind, hsize⟩ :=
    h0.repr.resolve_left fun h => by rw [h.1] at hs; cases hs
  have r8 : m0.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) := ow
  have hblt := own_lt hown fresh0
  have fits0 := h0.fits
  have ownI : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m0 m' L' →
      ∀ b, b < m0.next → m0.Own b → m'.Own b ∧ (m'.blocks b).size = (m0.blocks b).size :=
    fun I' b lt ow => ⟨I'.keeps.owned b lt id ow, (I'.keeps.root b _ lt id ow.root).2.1⟩
  let rsH : List (Value × Nat) := [(.ptr pb (off + 16) 0, 8), (.ptr hb n 0, 1)]
  have outsH : ∀ {b o : Nat} {ty : MemTy} (w : Nat), ty.width = w → (b ≠ pb ∨ o + w ≤ off + 16 ∨ off + 16 + 8 ≤ o) →
      (b ≠ hb ∨ o + w ≤ n ∨ n + 1 ≤ o) → ∀ r ∈ rsH, Outside r.1 r.2 b o ty := fun w hw a1 a2 =>
    outs_cons (outside_ptr w hw a1) (outs_cons (outside_ptr w hw a2) outs_nil)
  -- `heap.size = size`.
  have I' : Inv rsH (fun _ => False) m0 m L := I.weaken (by simp) (by simp)
  have opb := ownI I pb plt h0.own
  obtain ⟨m1, st1, hst1, rd1, -, oth1⟩ := assign_at (P := P) (o := o) (k := k) (fn := setSizeFn) (L := L) (b := 1)
    (i := 0) (r := 0) (off := 16) (ty := u64) (rv := .use (.copy (.var 1))) (v := .int n) rfl v0 opb.1
    (by rw [opb.2]; show off + 16 + 8 ≤ _; omega) (rvalue_use v1.operand) (holds64 (by omega))
  have I1 : Inv rsH (fun _ => False) m0 m1 L :=
    I'.store (p := .ptr pb (off + 16) 0) (n := 8) hst1 (by simp [rsH]) (inside_ptr 8 rfl rfl (by omega) (by omega))
      ⟨_, _, _, rfl⟩
  have hn1 : m1.next = m.next := store_next hst1
  -- `live 3`, the span.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := o) (k := k) (fn := setSizeFn) (b := 1) (i := 1)
    I1 rfl l3 rfl
  generalize hL2 : L.set 3 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have len : 3 < L.length := Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at l3; cases l3
  have l32 : L2[3]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self len
  -- `live 4`, `&span` into it.
  obtain ⟨m3, R3, v4, I3, n3, e3⟩ := live_assign (P := P) (o := o) (k := k) (fn := setSizeFn) (b := 1) (i := 2) (x := 4)
    (ty := .ptr) (rv := .use (.addr 3)) (v := .ptr m1.next 0 0) I2 rfl (by rw [g2 4 (by decide)]; exact l4) rfl rfl
    (fun m' _ => by
      have : (L2.set 4 m2.next)[3]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l32]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 4 m2.next = L3 at R3 v4 I3
  have g3 : ∀ y, y ≠ 4 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v03 : Val m3 (F setSizeFn L3 1 4) 0 m0.next .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g3 0 (by decide), g2 0 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega), oth1 _ (by omega)])
  have v13 : Val m3 (F setSizeFn L3 1 4) 1 (m0.next + 1) u64 (.int n) :=
    vmv v1 (by rw [g3 1 (by decide), g2 1 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega), oth1 _ (by omega)])
  -- `live 5`, `&heap` into it.
  obtain ⟨m4, R4, v5, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k) (fn := setSizeFn) (b := 1) (i := 4) (x := 5)
    (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I3 rfl
    (by rw [g3 5 (by decide), g2 5 (by decide)]; exact l5) rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L3.set 5 m3.next) (b' := 1) (i' := 5) v03 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m3.blocks pb := e _ (by omega) (by omega)
      have ow := ownI I3 pb plt h0.own
      exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact ow.1.1)
        (by rw [epb, ow.2]; omega))) rfl
  generalize hL4 : L3.set 5 m3.next = L4 at R4 v5 I4
  have g4 : ∀ y, y ≠ 5 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have v44 : Val m4 (F setSizeFn L4 1 6) 4 m2.next .ptr (.ptr m1.next 0 0) :=
    vmv v4 (by rw [g4 4 (by decide)]) (by rw [e4 _ (by omega) (by omega)])
  have v14 : Val m4 (F setSizeFn L4 1 6) 1 (m0.next + 1) u64 (.int n) :=
    vmv v13 (by rw [g4 1 (by decide)]) (by rw [e4 _ (by omega) (by omega)])
  have eb3 : m4.blocks m1.next = m2.blocks m1.next := by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)]
  have own34 : m4.Own m1.next := Mem.Own.of_block_eq eb3 own2
  have size34 : (m4.blocks m1.next).size = 16 := by rw [eb3]; exact size2
  -- `storageOf(heap)` into the span.
  have opb4 := ownI I4 pb plt h0.own
  have ohb4 := ownI I4 hb hblt hown
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := o) (s := St m4 k (F setSizeFn L4 1 6))
    (spec_st (.ptr m1.next 0 0) pb off hb s.bytes.cap) rfl rfl rfl
    (by simp only [Mem.operands, v44.operand, v5.operand, Res.ok_bind, Res.pure_eq]) found_st
    ⟨I4.fresh, rfl, opb4.1, by rw [opb4.2]; exact fits0, hbne,
     by unfold Owns; rw [I4.keeps.read pb _ 0 _ plt id (outsH 8 rfl (by omega) (by omega))]; exact r8,
     by rw [I4.keeps.read pb _ 0 _ plt id (outsH 8 rfl (by omega) (by omega))]; exact r24, c1, ohb4.1.1,
     TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own34.root 0,
     fun _ _ _ e => by cases e; rw [size34]; decide, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega⟩
  cases r5 with
  | trap => exact hp5.elim
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨rp5, rn5, W5⟩ := hp5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have hW5 := W5.next
  have K5 : KeepsAll m0.next m4 m5 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W5.keeps.mono hn4) fun _ _ _ e => by cases e; omega
  have I5 : Inv rsH (fun _ => False) m0 m5 L4 :=
    I4.call' (KeepsOut.of_all K5) (fun b lt d => W5.keeps.dead b lt d) W5.dead W5.fresh W5.next
  have v45 : Val m5 (F setSizeFn L4 1 7) 4 m2.next .ptr (.ptr m1.next 0 0) :=
    (v44.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v15 : Val m5 (F setSizeFn L4 1 7) 1 (m0.next + 1) u64 (.int n) :=
    (v14.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  -- `live 6`, `span[size]` into it.
  have l6' : L4[6]? = some (m0.next + 6) := by
    rw [g4 6 (by decide), g3 6 (by decide), g2 6 (by decide)]; exact l6
  obtain ⟨m6, k6, R6, v6, I6, KO6, lt6⟩ := live_call (P := P) (o := o) (k := k5) (fn := setSizeFn) (b := 1) (i := 7)
    (x := 6) (ty := .ptr) (U := .ptr hb n 0) (vs := [.ptr m1.next 0 0, .int n]) I5 rfl l6' rfl rfl
    (fun m' e => by
      have ev4 := vmv (L' := L4.set 6 m5.next) (b' := 1) (i' := 8) v45 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have ev1 := vmv (L' := L4.set 6 m5.next) (b' := 1) (i' := 8) v15 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      simp only [Mem.operands, ev4.operand, ev1.operand, Res.ok_bind, Res.pure_eq])
    found_si (spec_si (.ptr m1.next 0 0) hb 0 0 (s.bytes.cap + 1) n)
    (fun m' I' e => by
      have eb : m'.blocks m1.next = m5.blocks m1.next := e _ (by omega) (by omega)
      have oh := ownI I' hb hblt hown
      refine ⟨I'.fresh, rfl, by omega, canRead_of_block_eq eb W5.write.canRead,
        by rw [read_of_block_eq eb]; exact rp5, ?_, oh.1.1, by rw [oh.2, hsize]; omega⟩
      show m'.read (.ptr m1.next (0 + 8) 0) u64 = _
      rw [read_of_block_eq eb]; exact rn5)
    (fun m1' r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some p => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨by simp, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  generalize hL6 : L4.set 6 m5.next = L6 at R6 v6 I6
  have hn5 := I5.next
  have K6 : KeepsAll m0.next m5 m6 := kclean KO6 (fun b lt => by omega) hn5
  -- `span[size] = '\0'`.
  have ohb6 := ownI I6 hb hblt hown
  obtain ⟨m7, st7, hst7, rd7, -, oth7⟩ := assign_at (P := P) (o := o) (k := k6) (fn := setSizeFn) (L := L6) (b := 1)
    (i := 9) (r := 6) (off := 0) (ty := i8) (rv := .use (.const 0)) (v := .int 0) rfl v6 ohb6.1
    (by rw [ohb6.2, hsize]; show n + 0 + 1 ≤ _; omega) rvalue_const rfl
  have I7 : Inv rsH (fun _ => False) m0 m7 L6 :=
    I6.store (p := .ptr hb n 0) (n := 1) hst7 (by simp [rsH]) (inside_ptr 1 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  -- `dead 3`, and the return.
  have l36 : L6[3]? = some m1.next := by
    rw [← hL6, List.getElem?_set_ne (by decide), g4 3 (by decide), g3 3 (by decide)]; exact l32
  obtain ⟨st8, I8⟩ := step_dead (P := P) (o := o) (k := k6) (fn := setSizeFn) (b := 1) (i := 10) I7 rfl l36
  have st9 : P.step o (St (m7.endBlock m1.next) k6 (F setSizeFn L6 1 11)) =
      St (m7.endBlock m1.next) k6 (F setSizeFn L6 3 0) := step_goto' rfl
  have st10 : P.step o (St (m7.endBlock m1.next) k6 (F setSizeFn L6 3 0)) =
      { mem := (m7.endBlock m1.next).release (F setSizeFn L6 3 0), made := k6, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R : Reach P o (St m k (F setSizeFn L 1 0)) _ :=
    (Reach.one st1).step st2 |>.trans R3 |>.trans R4 |>.trans ⟨n5, hs5⟩ |>.step (step_resume rfl) |>.trans R6
      |>.step st7 |>.step st8 |>.step st9 |>.step st10
  obtain ⟨KF, freshF, deadF, nextF⟩ := I8.release (fr := F setSizeFn L6 3 0) rfl
  have lowF : ∀ b, b < m0.next → ((m7.endBlock m1.next).release (F setSizeFn L6 3 0)).blocks b = m7.blocks b :=
    fun b lt => by rw [release_low (fr := F setSizeFn L6 3 0) I8.above lt, Mem.endBlock_other _ (by omega)]
  have rdH : ∀ o' ty, (∀ r ∈ rsH, Outside r.1 r.2 pb o' ty) →
      ((m7.endBlock m1.next).release (F setSizeFn L6 3 0)).read (.ptr pb o' 0) ty = m0.read (.ptr pb o' 0) ty :=
    fun o' ty out => KF.read pb o' 0 ty plt id out
  obtain ⟨s', hset, hh', hsz', hcap', -⟩ := TbcDs.Str.setSize_ok hn (fun e => by rw [hs] at e; cases e)
  have owF : Owns ((m7.endBlock m1.next).release (F setSizeFn L6 3 0)) pb off hb := by
    unfold Owns; rw [rdH _ _ (outsH 8 rfl (by omega) (Or.inl hbne.symm))]; exact r8
  have rd16F : ((m7.endBlock m1.next).release (F setSizeFn L6 3 0)).read (.ptr pb (off + 16) 0) u64 = some (.int n) := by
    have hn3 := I3.next
    rw [read_of_block_eq (lowF pb plt), read_of_block_eq (oth7 pb hbne.symm),
      (K6 .null 0).read pb _ 0 _ plt (fun _ _ _ e => by cases e), (K5 .null 0).read pb _ 0 _ plt (fun _ _ _ e => by cases e),
      read_of_block_eq (e4 pb (by omega) (by omega)), read_of_block_eq (e3 pb (by omega) (by omega)),
      read_of_block_eq (e2 pb (by omega) (by omega))]
    exact rd1
  obtain ⟨q, rq, aq⟩ := h0.memory
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', rsH, hset, ⟨KF.owned pb plt id h0.own,
    by rw [(KF.root pb _ plt id h0.own.root).2.1]; exact fits0,
    ⟨q, by rw [← Nat.add_zero off, rdH _ _ (outsH 8 rfl (by omega) (Or.inl hbne.symm))]; exact rq, aq⟩,
    Or.inr ⟨by rw [hh']; exact hs, by rw [hsz', hcap']; exact hn, by rw [hcap']; exact c1, by rw [hcap']; exact c2, hb, hbne,
      owF, by rw [hsz']; exact rd16F, by rw [hcap', rdH _ _ (outsH 8 rfl (by omega) (Or.inl hbne.symm))]; exact r24,
      KF.owned hb hblt id hown, by rw [KF.kind hb hblt]; exact hkind,
      by rw [(KF.root hb _ hblt id hown.root).2.1, hcap']; exact hsize⟩⟩,
    ⟨hb, 0, Or.inr ⟨by rw [hh']; exact hs, hb, owF, rfl⟩, ?_⟩, Or.inr ⟨hs, hb, ow, rfl⟩, KF, freshF, deadF, nextF⟩
  rw [Nat.zero_add, read_of_block_eq (lowF hb hblt)]
  simpa using rd7

set_option maxHeartbeats 8000000 in
/-- `setSize(n)`: on the heap, the size field and the NUL through `storageOf`; inline, through
`setInlineSize`. -/
theorem setSize_correct (P : Program)
    (found_oh : P.find onHeapFn.name = some onHeapFn) (found_tag : P.find tagFn.name = some tagFn)
    (found_ai : P.find operator__Fn_7.name = some operator__Fn_7)
    (found_st : P.find storageOfFn.name = some storageOfFn)
    (found_si : P.find operator__Fn_5.name = some operator__Fn_5)
    (found_set : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_7 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (spec_st : ∀ r pb off hb cap, Triple P storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap))
    (spec_si : ∀ r b o tg n i, Triple P operator__Fn_5 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i))
    (spec_set : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n)) :
    ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n) := by
  intro pb off s n orc m vs k ⟨fresh, hvs, h, hn⟩
  subst hvs
  have plt := shape_lt h fresh
  have capb : s.bytes.cap < 2 ^ 62 := by
    rcases h.repr with ⟨-, c, -⟩ | ⟨-, -, c, -⟩ <;> omega
  have acc : setSizeFn.accepts [.ptr pb off 0, .int n] = true := by
    simp [Func.accepts, setSizeFn, MemTy.admits, IntTy.holds]; omega
  have v0 : Val (m.allocLocals setSizeFn.locals [.ptr pb off 0, .int n]).1 (F setSizeFn (List.range' m.next 7) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals setSizeFn.locals [.ptr pb off 0, .int n]).1 (F setSizeFn (List.range' m.next 7) 0 0) 1
      (m.next + 1) u64 (.int n) := enter_param rfl rfl (holds64 (by omega))
  have I0 : Inv [] (fun _ => False) m (m.allocLocals setSizeFn.locals [.ptr pb off 0, .int n]).1
      (List.range' m.next 7) := Inv.enter fresh
  have nextE : (m.allocLocals setSizeFn.locals [.ptr pb off 0, .int n]).1.next = m.next + 7 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F setSizeFn (List.range' m.next 7) 0 0)) (SetSizePost pb off s n m _)
  generalize (m.allocLocals setSizeFn.locals [.ptr pb off 0, .int n]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 7 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 7 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  -- `live 2`, `onHeap()` into it.
  obtain ⟨m1, k1, R1, v2, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (fn := setSizeFn) (b := 0) (i := 0)
    (x := 2) (ty := bool) (U := .int (if s.heap then 1 else 0)) (vs := [.ptr pb off 0]) I0 rfl (l0 2 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_oh (onHeapS_correct P found_tag found_ai spec_ai pb off s)
    (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, u.loads⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (by split <;> rfl)
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  have v11 := vmvO (L' := L1) (b' := 0) (i' := 2) v1 (g1 1 (by decide)) KO1 (by omega) (by omega)
  cases hs : s.heap
  · -- Inline: `setInlineSize(size)`.
    have stB : P.step orc (St m1 k1 (F setSizeFn L1 0 2)) = St m1 k1 (F setSizeFn L1 2 0) := by
      rw [step_branch' rfl v2.int]; simp [hs]
    obtain ⟨-, cap23, -, -⟩ := h.repr.resolve_right fun h' => by rw [h'.1] at hs; cases hs
    have opb : m1.Own pb ∧ (m1.blocks pb).size = (m.blocks pb).size :=
      ⟨I1.keeps.owned pb plt id h.own, (I1.keeps.root pb _ plt id h.own.root).2.1⟩
    obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := St m1 k1 (F setSizeFn L1 2 0)) (spec_set pb off n)
      rfl rfl rfl (by simp only [Mem.operands, (v01.retarget (fr' := F setSizeFn L1 2 0) rfl rfl).operand,
        (v11.retarget (fr' := F setSizeFn L1 2 0) rfl rfl).operand, Res.ok_bind, Res.pure_eq]) found_set
      ⟨I1.fresh, rfl, opb.1, by rw [opb.2]; exact h.fits, by omega⟩
    cases r2 with
    | trap => exact absurd hp2.1 (by omega)
    | unwind _ => exact hp2.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp2.elim
    | none =>
    obtain ⟨-, rnul, rtag, -, KO2, fresh2, dead2, next2⟩ := hp2
    obtain ⟨k2, hs2⟩ := ha2.ret_ex
    let rsI : List (Value × Nat) := [(.ptr pb (off + 8 + n) 0, 1), (.ptr pb (off + 31) 0, 1)]
    have I2 : Inv rsI (fun _ => False) m m2 L1 := (I1.weaken (by simp) (by simp)).call KO2 dead2 fresh2 next2
    have st3 : P.step orc (St m2 k2 (F setSizeFn L1 2 1)) = St m2 k2 (F setSizeFn L1 3 0) := step_goto' rfl
    have st4 : P.step orc (St m2 k2 (F setSizeFn L1 3 0)) =
        { mem := m2.release (F setSizeFn L1 3 0), made := k2, stack := [], status := .ret none } := step_ret_none' rfl
    have R : Reach P orc (St mE k (F setSizeFn L0 0 0)) _ :=
      R1.step stB |>.trans ⟨n2, hs2⟩ |>.step (step_resume rfl) |>.step st3 |>.step st4
    obtain ⟨KF, freshF, deadF, nextF⟩ := I2.release (fr := F setSizeFn L1 3 0) rfl
    have lowF : ∀ b, b < m.next → (m2.release (F setSizeFn L1 3 0)).blocks b = m2.blocks b := fun b lt =>
      release_low (fr := F setSizeFn L1 3 0) I2.above lt
    obtain ⟨s', hset, hh', hsz', hcap', -⟩ := TbcDs.Str.setSize_ok hn (fun _ => by rw [cap23]; rfl)
    obtain ⟨q, rq, aq⟩ := h.memory
    refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', rsI, hset, ⟨KF.owned pb plt id h.own,
      by rw [(KF.root pb _ plt id h.own.root).2.1]; exact h.fits,
      ⟨q, by rw [← Nat.add_zero off, KF.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega))
        (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil))]; exact rq, aq⟩,
      Or.inl ⟨by rw [hh', hs], by rw [hcap', cap23], by omega, by rw [hsz', read_of_block_eq (lowF pb plt)]; exact rtag⟩⟩,
      ⟨pb, off + 8, Or.inl ⟨by rw [hh', hs], rfl⟩, by rw [read_of_block_eq (lowF pb plt)]; exact rnul⟩,
      Or.inl ⟨hs, rfl⟩, KF, freshF, deadF, nextF⟩
  · -- On the heap.
    have stB : P.step orc (St m1 k1 (F setSizeFn L1 0 2)) = St m1 k1 (F setSizeFn L1 1 0) := by
      rw [step_branch' rfl v2.int]; simp [hs]
    have lg : ∀ y, 3 ≤ y → y < 7 → L1[y]? = some (m.next + y) := fun y a b => by
      rw [g1 y (by omega)]; exact l0 y b
    exact (R1.step stB).fin (setSize_heap P found_st found_si spec_st spec_si fresh h hs hn I1 (by omega)
      (v01.retarget rfl rfl) (v11.retarget rfl rfl) (lg 3 (by decide) (by decide)) (lg 4 (by decide) (by decide))
      (lg 5 (by decide) (by decide)) (lg 6 (by decide) (by decide)))

/-! ## After `setSize` -/

/-- A `Shape` whose blocks did not change. -/
theorem Shape.of_blocks {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} (h : Shape m pb off s)
    (e : ∀ b, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → m'.blocks b = m.blocks b) : Shape m' pb off s := by
  have ep := e pb (Or.inl rfl)
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨Mem.Own.of_block_eq ep h.own, by rw [ep]; exact h.fits, ⟨q, by rw [read_of_block_eq ep]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, c, le, tg⟩ | ⟨hs, le, c1, c2, hb, ne, ow, r16, r24, own, kind, size⟩
  · exact Or.inl ⟨hs, c, le, by rw [read_of_block_eq ep]; exact tg⟩
  · have eh := e hb (Or.inr ⟨hs, ow⟩)
    exact Or.inr ⟨hs, le, c1, c2, hb, ne, by unfold Owns; rw [read_of_block_eq ep]; exact ow,
      by rw [read_of_block_eq ep]; exact r16, by rw [read_of_block_eq ep]; exact r24, Mem.Own.of_block_eq eh own,
      by rw [eh]; exact kind, by rw [eh]; exact size⟩

theorem ByteAt.of_blocks {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {i : Nat} {v : Int} (h : ByteAt m pb off s i v)
    (e : ∀ b, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → m'.blocks b = m.blocks b) : ByteAt m' pb off s i v := by
  have ep := e pb (Or.inl rfl)
  obtain ⟨b, o, d, r⟩ := h
  rcases d with ⟨hs, de⟩ | ⟨hs, hb, ow, de⟩
  · cases de; exact ⟨pb, off + 8, Or.inl ⟨hs, rfl⟩, by rw [read_of_block_eq ep]; exact r⟩
  · cases de
    exact ⟨b, 0, Or.inr ⟨hs, b, by unfold Owns; rw [read_of_block_eq ep]; exact ow, rfl⟩,
      by rw [read_of_block_eq (e b (Or.inr ⟨hs, ow⟩))]; exact r⟩

theorem StrSized.of_blocks {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrSized m pb off s t)
    (e : ∀ b, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → m'.blocks b = m.blocks b) : StrSized m' pb off s t :=
  ⟨h.sized, h.bytes, h.shape.of_blocks e, fun i hi => (h.text i hi).of_blocks e, h.nul.of_blocks e⟩

/-- An inline `String` owns no block: its bytes at `+8` are `char`s, which do not read as a pointer. -/
theorem str_no_owns {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (hs : s.heap = false) (hb : Nat) : ¬Owns m pb off hb := fun ow => by
  rcases h.repr with ⟨-, ht, -⟩ | ⟨hs', -⟩
  · have : ∃ x, m.read (.ptr pb (off + 8) 0) i8 = some (.int x) := by
      cases t with
      | nil => exact ⟨0, by simpa using ht.2⟩
      | cons a t => exact ⟨_, by simpa using ht.1 0 (by simp)⟩
    obtain ⟨x, hx⟩ := this
    exact read_ptr_of_read_i8 hx ow
  · rw [hs] at hs'; cases hs'

/-- What `setSize(n)` writes, owned as the caller's memory says. -/
theorem SizeCells.of_owns {m m' : Mem} {pb off n : Nat} {s : TbcDs.Str} {cs : List (Value × Nat)}
    (h : SizeCells m pb off s n cs) (e : ∀ hb, Owns m pb off hb → Owns m' pb off hb) : SizeCells m' pb off s n cs := by
  rcases h with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
  · exact Or.inl ⟨hs, rfl⟩
  · exact Or.inr ⟨hs, hb, e hb ow, rfl⟩

/-- The `String` after `setSize(n)`, its bytes below `n` as they were: `w`, whose model `Sized` gives. -/
theorem sized_of_setSize {m m' : Mem} {pb off n : Nat} {s s' : TbcDs.Str} {w : List Char} {cs : List (Value × Nat)}
    (sh : Shape m pb off s) (fresh : m.Fresh) (hn : n ≤ s.bytes.cap) (hc : SizeCells m pb off s n cs)
    (k : KeepsOut m.next m m' cs (fun _ => False)) (sh' : Shape m' pb off s') (nul : ByteAt m' pb off s' n 0)
    (hh : s'.heap = s.heap) (hsz : s'.size = n) (sized : s'.Sized w) (b8 : Bytes8 w)
    (text : ∀ i (h : i < w.length), ByteAt m pb off s i (sbyte w[i])) : StrSized m' pb off s' w := by
  have plt := shape_lt sh fresh
  have wl : w.length ≤ n := by rw [← hsz]; exact sized.1
  refine ⟨sized, b8, sh', fun i hi => ?_, by rw [hsz]; exact nul⟩
  obtain ⟨b, o, d, r⟩ := text i hi
  rcases d with ⟨hs, de⟩ | ⟨hs, hb, ow, de⟩
  · cases de
    obtain ⟨-, cap, -, -⟩ := sh.repr.resolve_right fun h' => by rw [h'.1] at hs; cases hs
    rcases hc with ⟨-, rfl⟩ | ⟨hs', -⟩
    · refine ⟨pb, off + 8, Or.inl ⟨by rw [hh]; exact hs, rfl⟩, ?_⟩
      rw [k.read pb _ 0 _ plt id (outs_cons (outside_ptr 1 rfl (by omega)) (outs_cons (outside_ptr 1 rfl (by omega))
        outs_nil))]
      exact r
    · rw [hs] at hs'; cases hs'
  · cases de
    obtain ⟨-, -, -, -, hb', ne, ow', -, -, own, -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    obtain rfl := owns_unique ow ow'
    have hlt := own_lt own fresh
    rcases hc with ⟨hs', -⟩ | ⟨-, hb2, ow2, rfl⟩
    · rw [hs] at hs'; cases hs'
    · obtain rfl := owns_unique ow ow2
      refine ⟨b, 0, Or.inr ⟨by rw [hh]; exact hs, b, ?_, rfl⟩, ?_⟩
      · unfold Owns
        rw [k.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (Or.inl ne.symm))
          outs_nil))]
        exact ow
      · rw [k.read b _ 0 _ hlt id (outs_cons (outside_ptr 1 rfl (Or.inl ne)) (outs_cons (outside_ptr 1 rfl (by omega))
          outs_nil))]
        exact r

/-- What `setSize(n)` wrote lies in the `String`'s 32 bytes and its storage, which it still owns. -/
theorem inPlace_of_cells {m m' : Mem} {pb off n : Nat} {s : TbcDs.Str} {cs : List (Value × Nat)}
    (sh : Shape m pb off s) (fresh : m.Fresh) (hn : n ≤ s.bytes.cap) (noOwn : s.heap = false → ∀ hb, ¬Owns m pb off hb)
    (hc : SizeCells m pb off s n cs) (k : KeepsOut m.next m m' cs (fun _ => False)) (fresh' : m'.Fresh)
    (dead : m'.DeadFrom m.next) (next : m.next ≤ m'.next) : InPlace pb off m m' := by
  have plt := shape_lt sh fresh
  refine ⟨k.weaken' (fun r hr => ?_) (fun _ h => h.elim), fun hb ow => ?_, ?_, fresh', dead, next⟩
  · rcases hc with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · obtain ⟨-, cap, -, -⟩ := sh.repr.resolve_right fun h' => by rw [h'.1] at hs; cases hs
      simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl <;> exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
    · simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl
      · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
      · exact Or.inr fun qb _ _ e => by cases e; exact ow
  · cases hs : s.heap
    · exact absurd ow (noOwn hs hb)
    · rcases hc with ⟨hs', -⟩ | ⟨-, hb', ow', rfl⟩
      · rw [hs] at hs'; cases hs'
      · obtain ⟨-, -, -, -, -, ne, -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
        obtain rfl := owns_unique ow ow'
        unfold Owns at ow ⊢
        rw [k.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (Or.inl ?_))
          outs_nil))]
        · exact ow
        · obtain ⟨-, -, -, -, hb2, ne2, ow2, -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
          rw [owns_unique ow' ow2]; exact ne2.symm
  · apply k.read pb off 0 .ptr plt id
    rcases hc with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)
    · obtain ⟨-, -, -, -, hb2, ne2, ow2, -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
      exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
        (Or.inl (by rw [owns_unique ow ow2]; exact ne2.symm))) outs_nil)

/-- The block a `String` owns lies below the next. -/
theorem str_owns_lt {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) : ∀ b, Owns m pb off b → b < m.next := fun b ow => by
  cases hs : s.heap
  · exact absurd ow (str_no_owns h hs b)
  · obtain ⟨-, -, -, -, hb', -, ow', -, -, own, -⟩ := (str_shape h).repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    rw [owns_unique ow ow']; exact own_lt own fresh

/-- The `String` once a frame that called `setSize(n)` returned: its `Shape` and NUL as `setSize` left them, its
bytes below `n` as they were at the frame's entry `m`, where the frame kept all but `SizeCells`. -/
theorem sized_after {m m2 mF : Mem} {pb off n : Nat} {s s' : TbcDs.Str} {w : List Char} {cs : List (Value × Nat)}
    (fresh : m.Fresh) (sh : Shape m pb off s) (owlt : ∀ b, Owns m pb off b → b < m.next)
    (hn : n ≤ s.bytes.cap) (hc : SizeCells m pb off s n cs)
    (KF : KeepsOut m.next m mF cs (fun _ => False)) (low : ∀ b, b < m.next → mF.blocks b = m2.blocks b)
    (sh2 : Shape m2 pb off s') (nul2 : ByteAt m2 pb off s' n 0) (hh : s'.heap = s.heap) (hsz : s'.size = n)
    (sized : s'.Sized w) (b8 : Bytes8 w) (text : ∀ i (h : i < w.length), ByteAt m pb off s i (sbyte w[i])) :
    StrSized mF pb off s' w := by
  have plt := shape_lt sh fresh
  have e : ∀ b, (b = pb ∨ (s'.heap = true ∧ Owns m2 pb off b)) → mF.blocks b = m2.blocks b := by
    intro b hb
    rcases hb with rfl | ⟨hs', ow⟩
    · exact low b plt
    · have hs : s.heap = true := by rw [← hh]; exact hs'
      rcases hc with ⟨hs2, -⟩ | ⟨-, hb, owh, rfl⟩
      · rw [hs] at hs2; cases hs2
      · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
        have ow1 : Owns m pb off b := by
          unfold Owns at ow ⊢
          rw [← KF.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
            (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))) outs_nil)), read_of_block_eq (low pb plt)]
          exact ow
        exact low b (owlt b ow1)
  exact sized_of_setSize sh fresh hn hc KF (sh2.of_blocks e) (nul2.of_blocks e) hh hsz sized b8 text

/-! ## `clear()` -/

set_option maxHeartbeats 4000000 in
theorem clear_correct (P : Program) (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n)) :
    ∀ pb off s t, Triple P clearFn_2 (StrPre pb off s t []) (ClearPost pb off s) := by
  intro pb off s t orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : clearFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, clearFn_2, MemTy.admits]
  have v0 : Val (m.allocLocals clearFn_2.locals [.ptr pb off 0]).1 (F clearFn_2 (List.range' m.next 2) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals clearFn_2.locals [.ptr pb off 0]).1 (List.range' m.next 2) :=
    Inv.enter fresh
  have nextE : (m.allocLocals clearFn_2.locals [.ptr pb off 0]).1.next = m.next + 2 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F clearFn_2 (List.range' m.next 2) 0 0)) (ClearPost pb off s m _)
  generalize (m.allocLocals clearFn_2.locals [.ptr pb off 0]).1 = mE at v0 I0 nextE ⊢
  generalize hL0 : List.range' m.next 2 = L0 at v0 I0 ⊢
  have l1 : L0[1]? = some (m.next + 1) := by rw [← hL0]; rfl
  -- `live 1`, `0` into it.
  obtain ⟨m1, R1, v1, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := clearFn_2) (b := 0) (i := 0)
    (x := 1) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int ((0 : Nat) : Int)) I0 rfl l1 rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  have v01 : Val m1 (F clearFn_2 (L0.set 1 mE.next) 0 2) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (List.getElem?_set_ne (by decide)) (e1 _ (by omega) (by omega))
  -- `setSize(0)`.
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := St m1 k (F clearFn_2 (L0.set 1 mE.next) 0 2))
    (spec_ss pb off s 0) rfl rfl rfl (by simp only [Mem.operands, v01.operand, v1.operand, Res.ok_bind, Res.pure_eq])
    found_ss ⟨I1.fresh, rfl, str_shape (h.of_keepsAll fresh I1.keeps.all), Nat.zero_le _⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp2.elim
  | none =>
  obtain ⟨s', cs, hset, sh2, nul2, hc, KO2, fresh2, dead2, next2⟩ := hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv cs (fun _ => False) m m2 (L0.set 1 mE.next) := (I1.weaken (by simp) (by simp)).call KO2 dead2 fresh2 next2
  have st3 : P.step orc (St m2 k2 (F clearFn_2 (L0.set 1 mE.next) 0 3)) =
      { mem := m2.release (F clearFn_2 (L0.set 1 mE.next) 0 3), made := k2, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R : Reach P orc (St mE k (F clearFn_2 L0 0 0)) _ := R1.trans ⟨n2, hs2⟩ |>.step (step_resume rfl) |>.step st3
  obtain ⟨KF, freshF, deadF, nextF⟩ := I2.release (fr := F clearFn_2 (L0.set 1 mE.next) 0 3) rfl
  have owns1 : ∀ b, Owns m1 pb off b → Owns m pb off b := fun b ow => by
    unfold Owns at ow ⊢; rw [← I1.keeps.read pb _ 0 _ plt id (by simp)]; exact ow
  have hc' := hc.of_owns owns1
  have sh := str_shape h
  obtain ⟨s'', hset', sz'', hh', hsz, -⟩ := TbcDs.Str.setSize_sized h.rep.sized (n := 0) (Nat.zero_le _)
  rw [hset] at hset'; cases hset'
  have SF := sized_after fresh sh (str_owns_lt h fresh) (Nat.zero_le _) hc' KF
    (fun b lt => release_low (fr := F clearFn_2 (L0.set 1 mE.next) 0 3) I2.above lt) sh2 nul2 hh' hsz
    (w := []) (by simpa using sz'') (fun _ h => by cases h) (fun i h => by cases h)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', hset, SF.strAt (by rw [hsz]; rfl),
    inPlace_of_cells sh fresh (Nat.zero_le _) (fun hs => str_no_owns h hs) hc' KF freshF deadF nextF⟩

/-- A `String`'s size is a `std::size_t`. -/
theorem str_size_lt {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    s.size < 2 ^ 62 := by
  have le := h.rep.2.1
  rcases (str_shape h).repr with ⟨-, c, -⟩ | ⟨-, -, c, -⟩ <;> omega

/-! ## `truncate(count)` -/

set_option maxHeartbeats 4000000 in
theorem truncate_correct (P : Program) (found_sz : P.find sizeFn_2.name = some sizeFn_2)
    (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n)) :
    ∀ pb off s t c, Triple P truncateFn_2 (ReservePre pb off s t c) (TruncatePost pb off s t c) := by
  intro pb off s t c orc m vs k ⟨⟨fresh, hvs, h⟩, clt⟩
  subst hvs
  have plt := h.lt fresh
  have sz := h.rep.1
  have szlt := str_size_lt h
  have acc : truncateFn_2.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, truncateFn_2, MemTy.admits, IntTy.holds]; omega
  have v0 : Val (m.allocLocals truncateFn_2.locals [.ptr pb off 0, .int c]).1 (F truncateFn_2 (List.range' m.next 5) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals truncateFn_2.locals [.ptr pb off 0, .int c]).1 (F truncateFn_2 (List.range' m.next 5) 0 0) 1
      (m.next + 1) u64 (.int c) := enter_param rfl rfl (holds64 clt)
  have I0 : Inv [] (fun _ => False) m (m.allocLocals truncateFn_2.locals [.ptr pb off 0, .int c]).1
      (List.range' m.next 5) := Inv.enter fresh
  have nextE : (m.allocLocals truncateFn_2.locals [.ptr pb off 0, .int c]).1.next = m.next + 5 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F truncateFn_2 (List.range' m.next 5) 0 0)) (TruncatePost pb off s t c m _)
  generalize (m.allocLocals truncateFn_2.locals [.ptr pb off 0, .int c]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 5 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 5 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  -- `live 2`, `count` into it.
  obtain ⟨m1, R1, v2, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := truncateFn_2) (b := 0) (i := 0)
    (x := 2) (ty := u64) (rv := .use (.copy (.var 1))) (v := .int c) I0 rfl (l0 2 (by decide)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds64 clt)
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F truncateFn_2 L1 0 2) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F truncateFn_2 L1 0 2) 1 (m.next + 1) u64 (.int c) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  -- `live 3`, `size()` into it.
  obtain ⟨m2, k2, R2, v3, I2, KO2, lt2⟩ := live_call (P := P) (o := orc) (k := k) (fn := truncateFn_2) (b := 0) (i := 2)
    (x := 3) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I1 rfl (by rw [g1 3 (by decide)]; exact l0 3 (by decide))
    rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L1.set 3 m1.next) (b' := 0) (i' := 3) v01 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (holds64 (by omega))
  generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v02 := vmvO (L' := L2) (b' := 0) (i' := 4) v01 (g2 0 (by decide)) KO2 (by omega) (by omega)
  have v12 := vmvO (L' := L2) (b' := 0) (i' := 4) v11 (g2 1 (by decide)) KO2 (by omega) (by omega)
  have v22 := vmvO (L' := L2) (b' := 0) (i' := 4) v2 (g2 2 (by decide)) KO2 (by omega) (by omega)
  -- `live 4`, `count < size` into it.
  obtain ⟨m3, R3, v4, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := truncateFn_2) (b := 0) (i := 4)
    (x := 4) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 3)))
    (v := .int (if c < s.size then 1 else 0)) I2 rfl (by rw [g2 4 (by decide), g1 4 (by decide)]; exact l0 4 (by decide))
    rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L2.set 4 m2.next) (b' := 0) (i' := 5) v22 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L2.set 4 m2.next) (b' := 0) (i' := 5) v3 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.lt_eval clt (by omega)))
    (by split <;> rfl)
  generalize hL3 : L2.set 4 m2.next = L3 at R3 v4 I3
  have hn2 := I2.next
  have v03 : Val m3 (F truncateFn_2 L3 0 6) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v02 (by rw [← hL3, List.getElem?_set_ne (by decide)]) (e3 _ (by omega) (by omega))
  have v13 : Val m3 (F truncateFn_2 L3 0 6) 1 (m.next + 1) u64 (.int c) :=
    vmv v12 (by rw [← hL3, List.getElem?_set_ne (by decide)]) (e3 _ (by omega) (by omega))
  have R : Reach P orc (St mE k (F truncateFn_2 L0 0 0)) (St m3 k2 (F truncateFn_2 L3 0 6)) := R1.trans R2 |>.trans R3
  have sh := str_shape h
  by_cases lt : c < s.size
  · -- Shorter: `setSize(count)`.
    have stB : P.step orc (St m3 k2 (F truncateFn_2 L3 0 6)) = St m3 k2 (F truncateFn_2 L3 1 0) := by
      rw [step_branch' rfl v4.int]; simp [lt]
    obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m3 k2 (F truncateFn_2 L3 1 0))
      (spec_ss pb off s c) rfl rfl rfl
      (by simp only [Mem.operands, (v03.retarget (fr' := F truncateFn_2 L3 1 0) rfl rfl).operand,
        (v13.retarget (fr' := F truncateFn_2 L3 1 0) rfl rfl).operand, Res.ok_bind, Res.pure_eq])
      found_ss ⟨I3.fresh, rfl, str_shape (h.of_keepsAll fresh I3.keeps.all), by have := h.rep.2.1; omega⟩
    cases r5 with
    | trap => exact hp5.elim
    | unwind _ => exact hp5.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp5.elim
    | none =>
    obtain ⟨s', cs, hset, sh5, nul5, hc, KO5, fresh5, dead5, next5⟩ := hp5
    obtain ⟨k5, hs5⟩ := ha5.ret_ex
    have I5 : Inv cs (fun _ => False) m m5 L3 := (I3.weaken (by simp) (by simp)).call KO5 dead5 fresh5 next5
    have st6 : P.step orc (St m5 k5 (F truncateFn_2 L3 1 1)) = St m5 k5 (F truncateFn_2 L3 2 0) := step_goto' rfl
    have st7 : P.step orc (St m5 k5 (F truncateFn_2 L3 2 0)) =
        { mem := m5.release (F truncateFn_2 L3 2 0), made := k5, stack := [], status := .ret none } :=
      step_ret_none' rfl
    have RF : Reach P orc (St mE k (F truncateFn_2 L0 0 0)) _ :=
      R.step stB |>.trans ⟨n5, hs5⟩ |>.step (step_resume rfl) |>.step st6 |>.step st7
    obtain ⟨KF, freshF, deadF, nextF⟩ := I5.release (fr := F truncateFn_2 L3 2 0) rfl
    have owns3 : ∀ b, Owns m3 pb off b → Owns m pb off b := fun b ow => by
      unfold Owns at ow ⊢; rw [← I3.keeps.read pb _ 0 _ plt id (by simp)]; exact ow
    have hc' := hc.of_owns owns3
    obtain ⟨s'', hset', sz'', hh', hsz, -⟩ := TbcDs.Str.setSize_sized h.rep.sized (n := c) (by have := h.rep.2.1; omega)
    rw [hset] at hset'; cases hset'
    have hcl : c ≤ t.length := by omega
    have SF := sized_after fresh sh (str_owns_lt h fresh) (by have := h.rep.2.1; omega) hc' KF
      (fun b lt => release_low (fr := F truncateFn_2 L3 2 0) I5.above lt) sh5 nul5 hh' hsz sz''
      (fun x hx => h.bytes x (List.mem_of_mem_take hx))
      (fun i hi => by
        have := (str_sized h).text i (by simp at hi; omega)
        simpa [List.getElem_take] using this)
    refine RF.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', by simp only [TbcDs.Str.truncate, lt, ite_true]; exact hset,
      SF.strAt (by rw [hsz]; simp; omega), Or.inl ⟨by omega,
        inPlace_of_cells sh fresh (by have := h.rep.2.1; omega) (fun hs => str_no_owns h hs) hc' KF freshF deadF nextF⟩⟩
  · -- Not shorter: as it was.
    have stB : P.step orc (St m3 k2 (F truncateFn_2 L3 0 6)) = St m3 k2 (F truncateFn_2 L3 2 0) := by
      rw [step_branch' rfl v4.int]; simp [lt]
    have st7 : P.step orc (St m3 k2 (F truncateFn_2 L3 2 0)) =
        { mem := m3.release (F truncateFn_2 L3 2 0), made := k2, stack := [], status := .ret none } :=
      step_ret_none' rfl
    obtain ⟨KF, freshF, deadF, nextF⟩ := I3.release (fr := F truncateFn_2 L3 2 0) rfl
    have ld : Loads m (m3.release (F truncateFn_2 L3 2 0)) := Loads.of_all KF.all freshF nextF deadF
    refine (R.step stB |>.step st7).done (r := .ret none) ⟨rfl, rfl⟩ ⟨s, by simp only [TbcDs.Str.truncate, lt, ite_false],
      by rw [List.take_of_length_le (by omega)]; exact h.of_loads fresh ld, Or.inr ⟨by omega, ld⟩⟩

/-- A `KeepsOut` that may also change every block from `N` on keeps as one that does not: it says
nothing of those. -/
theorem drop_above {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop}
    (h : KeepsOut N m m' rs (fun b => own b ∨ N ≤ b)) : KeepsOut N m m' rs own :=
  ⟨fun b off t ty lt no o => h.read b off t ty lt (fun e => e.elim no (by omega)) o,
   fun b off t lt no a c => h.can b off t lt (fun e => e.elim no (by omega)) a c,
   fun b k lt no r => h.root b k lt (fun e => e.elim no (by omega)) r,
   fun b lt no o => h.owned b lt (fun e => e.elim no (by omega)) o, h.dead, h.kind⟩

/-- What a frame that only loaded leaves on unwinding: the `String` intact. -/
theorem intact_of {m0 m1 : Mem} {fr : Frame} {pb off : Nat} {s : TbcDs.Str} {t : List Char}
    (I : Inv [] (fun _ => False) m0 m1 fr.locals) (h : StrAt m0 pb off s t) (fresh : m0.Fresh) :
    Intact pb off s t m0 (m1.release fr) := by
  obtain ⟨kF, freshF, deadF, nextF⟩ := I.release (fr := fr) rfl
  exact ⟨h.of_keepsAll fresh kF.all, kF.all, freshF, deadF, nextF⟩

/-! ## `resizeForOverwrite(count)` -/

set_option maxHeartbeats 8000000 in
/-- `resizeForOverwrite(count)`: `reserve(count)`, then `setSize(count)`. -/
theorem resizeForOverwrite_oracle (P : Program) (found_re : P.find reserveFn_2.name = some reserveFn_2)
    (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_re : ∀ pb off s t c, TripleO P reserveFn_2 (ReservePre pb off s t c)
      (fun o m vs r m' => ReservePost pb off s t c m vs r m' ∧ (s.reserve maximum c ≠ .trap → Granted o r)))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n)) :
    ∀ pb off s t c, TripleO P resizeForOverwriteFn (ReservePre pb off s t c)
      (fun o m vs r m' => ResizeOwPost pb off s t c m vs r m' ∧ (s.resizeForOverwrite maximum c ≠ .trap → Granted o r)) := by
  intro pb off s t c orc m vs k ⟨⟨fresh, hvs, h⟩, clt⟩
  subst hvs
  have plt := h.lt fresh
  have sz := h.rep.1
  have acc : resizeForOverwriteFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, resizeForOverwriteFn, MemTy.admits, IntTy.holds]; omega
  have v0 : Val (m.allocLocals resizeForOverwriteFn.locals [.ptr pb off 0, .int c]).1
      (F resizeForOverwriteFn (List.range' m.next 2) 0 0) 0 m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals resizeForOverwriteFn.locals [.ptr pb off 0, .int c]).1
      (F resizeForOverwriteFn (List.range' m.next 2) 0 0) 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl (holds64 clt)
  have I0 : Inv [] (fun _ => False) m (m.allocLocals resizeForOverwriteFn.locals [.ptr pb off 0, .int c]).1
      (List.range' m.next 2) := Inv.enter fresh
  have nextE : (m.allocLocals resizeForOverwriteFn.locals [.ptr pb off 0, .int c]).1.next = m.next + 2 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F resizeForOverwriteFn (List.range' m.next 2) 0 0))
    (fun r m' => ResizeOwPost pb off s t c m _ r m' ∧ (s.resizeForOverwrite maximum c ≠ .trap → Granted orc r))
  generalize (m.allocLocals resizeForOverwriteFn.locals [.ptr pb off 0, .int c]).1 = mE at v0 v1 I0 nextE ⊢
  have notL : ∀ b, (b < m.next ∨ m.next + 2 ≤ b) → b ∉ List.range' m.next 2 := fun b hb hm => by
    simp only [List.mem_range'_1] at hm; omega
  generalize hL0 : List.range' m.next 2 = L0 at v0 v1 I0 notL ⊢
  have SE := h.of_keepsAll fresh I0.keeps.all
  have ownsE : ∀ b, Owns mE pb off b ↔ Owns m pb off b := fun b => by
    unfold Owns; rw [I0.keeps.read pb _ 0 _ plt id (by simp)]
  -- `reserve(count)`.
  obtain ⟨n1, r1, m1, ⟨hp1, gr1⟩, ha1⟩ := call_rule_oracle (o := orc) (s := St mE k (F resizeForOverwriteFn L0 0 0))
    (spec_re pb off s t c) rfl rfl rfl (by simp only [Mem.operands, v0.operand, v1.operand, Res.ok_bind, Res.pure_eq])
    found_re ⟨⟨I0.fresh, rfl, SE⟩, clt⟩
  have trap_iff := TbcDs.Str.resizeForOverwrite_trap h.rep maximum c
  cases r1 with
  | trap => exact hp1.elim
  | unwind e =>
    obtain ⟨he, S1, KA1, fr1, dd1, nx1⟩ := hp1
    have hs1 := ha1.unwind_eq
    rw [unwindInto_out rfl] at hs1
    have I1 : Inv [] (fun _ => False) m m1 L0 := I0.call (KeepsOut.of_all KA1) dd1 fr1 nx1
    refine (Reach.done ⟨n1, hs1⟩ (r := .unwind e) ⟨rfl, rfl⟩ ⟨⟨?_, ?_⟩, fun nt => gr1 fun t' => nt (trap_iff.2 t')⟩)
    · rcases he with ⟨he, tr⟩ | ⟨he, lt, nt⟩
      · exact Or.inl ⟨he, trap_iff.2 tr⟩
      · exact Or.inr ⟨he, lt, fun t' => nt (trap_iff.1 t')⟩
    · exact intact_of (fr := F resizeForOverwriteFn L0 0 0) I1 h fresh
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨s0, hres, S1, mem1, frame1⟩ := hp1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have hle : c ≤ s0.bytes.cap := by
    rcases TbcDs.Str.reserve_rep h.rep maximum c with ⟨s2, e2, -, le2⟩ | ⟨e2, -⟩
    · rw [hres] at e2; cases e2; exact le2
    · rw [hres] at e2; cases e2
  have fresh1 : m1.Fresh := by
    rcases frame1 with ⟨-, ld⟩ | ⟨-, RW, -⟩
    · exact ld.fresh
    · exact RW.fresh
  have hn1 : mE.next ≤ m1.next := by
    rcases frame1 with ⟨-, ld⟩ | ⟨-, RW, -⟩
    · exact ld.next
    · exact RW.next
  have v01 : Val m1 (F resizeForOverwriteFn L0 0 1) 0 m.next .ptr (.ptr pb off 0) ∧
      Val m1 (F resizeForOverwriteFn L0 0 1) 1 (m.next + 1) u64 (.int c) := by
    rcases frame1 with ⟨-, ld⟩ | ⟨-, RW, -⟩
    · exact ⟨(v0.of_keeps (ld.keeps .null 0) (by omega) fun _ _ _ e => by cases e).retarget rfl rfl,
        (v1.of_keeps (ld.keeps .null 0) (by omega) fun _ _ _ e => by cases e).retarget rfl rfl⟩
    · have ap : ∀ r ∈ [((.ptr pb off 0 : Value), 32)], Apart r.1 m.next := by
        simp only [List.mem_singleton, forall_eq]; exact fun _ _ _ e => by cases e; omega
      have ap1 : ∀ r ∈ [((.ptr pb off 0 : Value), 32)], Apart r.1 (m.next + 1) := by
        simp only [List.mem_singleton, forall_eq]; exact fun _ _ _ e => by cases e; omega
      have no : ∀ b, b = m.next ∨ b = m.next + 1 → ¬Owns mE pb off b := fun b hb ow => by
        have := str_owns_lt h fresh b ((ownsE b).1 ow); omega
      exact ⟨(Val.of_keepsOut v0 RW.keeps (by omega) (no _ (Or.inl rfl)) ap).retarget rfl rfl,
        (Val.of_keepsOut v1 RW.keeps (by omega) (no _ (Or.inr rfl)) ap1).retarget rfl rfl⟩
  -- `setSize(count)`.
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := St m1 k1 (F resizeForOverwriteFn L0 0 1))
    (spec_ss pb off s0 c) rfl rfl rfl
    (by simp only [Mem.operands, v01.1.operand, v01.2.operand, Res.ok_bind, Res.pure_eq])
    found_ss ⟨fresh1, rfl, str_shape S1, hle⟩
  cases r2 with
  | trap => exact hp2.elim
  | unwind _ => exact hp2.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp2.elim
  | none =>
  obtain ⟨s', cs, hset, sh2, nul2, hc, KO2, fresh2, dead2, next2⟩ := hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have st3 : P.step orc (St m2 k2 (F resizeForOverwriteFn L0 0 2)) =
      { mem := m2.release (F resizeForOverwriteFn L0 0 2), made := k2, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have RF : Reach P orc (St mE k (F resizeForOverwriteFn L0 0 0)) _ :=
    (Reach.trans ⟨n1, hs1⟩ (Reach.one (step_resume rfl))).trans ⟨n2, hs2⟩ |>.step (step_resume rfl) |>.step st3
  have plt1 : pb < m1.next := by omega
  have owlt1 := str_owns_lt S1 fresh1
  obtain ⟨s'', hset', sz'', hh', hsz, -⟩ := TbcDs.Str.setSize_sized S1.rep.sized (n := c) hle
  rw [hset] at hset'; cases hset'
  have S2 := sized_after fresh1 (str_shape S1) owlt1 hle hc KO2 (fun _ _ => rfl) sh2 nul2 hh' hsz sz''
    (fun x hx => S1.bytes x (List.mem_of_mem_take hx))
    (fun i hi => by
      have := (str_sized S1).text i (by simp at hi; omega)
      simpa [List.getElem_take] using this)
  -- Blocks a `String` owns after `setSize` are those it owned before.
  have owns21 : s0.heap = true → ∀ b, Owns m2 pb off b → Owns m1 pb off b := fun hs0 b ow => by
    · rcases hc with ⟨hs', -⟩ | ⟨-, hb, owh, rfl⟩
      · rw [hs0] at hs'; cases hs'
      · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := (str_shape S1).repr.resolve_left fun h' => by rw [h'.1] at hs0; cases hs0
        unfold Owns at ow ⊢
        rw [← KO2.read pb _ 0 _ plt1 id (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
          (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))) outs_nil))]
        exact ow
  have notP : pb ∉ L0 := notL pb (Or.inl plt)
  have relE : ∀ b, b ∉ L0 → (m2.release (F resizeForOverwriteFn L0 0 2)).blocks b = m2.blocks b :=
    fun b hb => Mem.release_other _ (F resizeForOverwriteFn L0 0 2) hb
  have memF : (m2.release (F resizeForOverwriteFn L0 0 2)).read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    have out : ∀ r ∈ cs, Outside r.1 r.2 pb off .ptr := by
      rcases hc with ⟨-, rfl⟩ | ⟨-, hb, owh, rfl⟩
      · exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)
      · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := (str_shape S1).repr.resolve_left fun h' =>
          absurd owh (str_no_owns S1 h'.1 hb)
        exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
          (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))) outs_nil)
    rw [read_of_block_eq (relE pb notP), KO2.read pb _ 0 _ plt1 id out, mem1,
      I0.keeps.read pb _ 0 _ plt id (by simp)]
  rcases frame1 with ⟨cle, ld⟩ | ⟨clt', RW, freed, hbn, owN, leN⟩
  · -- Within the capacity: `reserve` only loaded, and `s0` is `s`.
    have e0 : s0 = s := by
      unfold TbcDs.Str.reserve at hres; rw [if_pos cle] at hres; cases hres; rfl
    subst e0
    have I1 : Inv [] (fun _ => False) m m1 L0 := I0.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
    have I2 : Inv cs (fun _ => False) m m2 L0 := (I1.weaken (by simp) (by simp)).call KO2 dead2 fresh2 next2
    obtain ⟨KF, freshF, deadF, nextF⟩ := I2.release (fr := F resizeForOverwriteFn L0 0 2) rfl
    have owns1 : ∀ b, Owns m1 pb off b → Owns m pb off b := fun b ow => by
      unfold Owns at ow ⊢; rw [← I1.keeps.read pb _ 0 _ plt id (by simp)]; exact ow
    have hc' := hc.of_owns owns1
    have SF := sized_after fresh (str_shape h) (str_owns_lt h fresh) hle hc' KF
      (fun b lt => release_low (fr := F resizeForOverwriteFn L0 0 2) I2.above lt) sh2 nul2 hh' hsz sz''
      (fun x hx => h.bytes x (List.mem_of_mem_take hx))
      (fun i hi => by
        have := (str_sized h).text i (by simp at hi; omega)
        simpa [List.getElem_take] using this)
    refine RF.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by
      simp only [TbcDs.Str.resizeForOverwrite, hres, Res.ok_bind]; exact hset, hsz, SF, memF,
      Or.inl ⟨cle, inPlace_of_cells (str_shape h) fresh hle (fun hs => str_no_owns h hs) hc' KF freshF deadF nextF⟩⟩,
      fun _ _ e he => by cases he⟩
  · -- Past it: new storage.
    have hs0 : s0.heap = true := by
      cases e : s0.heap
      · exact absurd owN (str_no_owns S1 e hbn)
      · rfl
    have owns12 : ∀ b, Owns m1 pb off b → Owns m2 pb off b := fun b ow => by
      rcases hc with ⟨hs', -⟩ | ⟨-, hb, owh, rfl⟩
      · rw [hs0] at hs'; cases hs'
      · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := (str_shape S1).repr.resolve_left fun h' => by rw [h'.1] at hs0; cases hs0
        unfold Owns at ow ⊢
        rw [KO2.read pb _ 0 _ plt1 id (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
          (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))) outs_nil))]
        exact ow
    have ownsF : ∀ b, Owns m1 pb off b → Owns (m2.release (F resizeForOverwriteFn L0 0 2)) pb off b := fun b ow => by
      unfold Owns; rw [read_of_block_eq (relE pb notP)]; exact owns12 b ow
    have eF : ∀ b, (b = pb ∨ (s'.heap = true ∧ Owns m2 pb off b)) →
        (m2.release (F resizeForOverwriteFn L0 0 2)).blocks b = m2.blocks b := fun b hb => by
      rcases hb with rfl | ⟨-, ow⟩
      · exact relE _ notP
      · have := owns_unique owN (owns21 hs0 b ow)
        subst this
        exact relE _ (notL _ (Or.inr (by omega)))
    have deadF : ∀ b, b < m1.next → b ∉ L0 → (m1.blocks b).alive = false →
        ((m2.release (F resizeForOverwriteFn L0 0 2)).blocks b).alive = false := fun b lt nl d => by
      rw [relE b nl]; exact KO2.dead b lt d
    have kc : KeepsOut m.next m1 m2 [(.ptr pb off 0, 32)] (Owns m pb off) := by
      refine drop_above ((KO2.mono (by omega)).weaken' (own' := fun b => Owns m pb off b ∨ m.next ≤ b) (fun r hr => ?_)
        (fun _ h => h.elim))
      rcases hc with ⟨hs', -⟩ | ⟨-, hb, owh, rfl⟩
      · rw [hs0] at hs'; cases hs'
      · simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
        rcases hr with rfl | rfl
        · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
        · exact Or.inr fun qb _ _ e => by cases e; exact Or.inr (by rw [owns_unique owh owN]; omega)
    have kF : KeepsOut m.next m (m2.release (F resizeForOverwriteFn L0 0 2)) [(.ptr pb off 0, 32)] (Owns m pb off) :=
      ((I0.keeps.weaken (by simp) (by simp)).trans ((RW.keeps.mono (by omega)).weaken (by simp)
        (fun b ow => (ownsE b).1 ow))).trans kc |>.trans
        (KeepsOut.of_eq fun b lt => release_low (fr := F resizeForOverwriteFn L0 0 2) I0.above lt)
    refine RF.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by
      simp only [TbcDs.Str.resizeForOverwrite, hres, Res.ok_bind]; exact hset, hsz, S2.of_blocks eF, memF,
      Or.inr ⟨clt', ⟨kF, fun hb' ow => Or.inr ?_, fun b le alv => ?_, (fresh2.release _),
        by simp only [Mem.release_next]; omega⟩, fun hb' ow => ?_, hbn, ownsF hbn owN, by omega⟩⟩,
      fun _ _ e he => by cases he⟩
    · have lt := str_owns_lt h fresh hb' ow
      exact deadF hb' (by omega) (notL _ (Or.inl lt)) (freed hb' ((ownsE hb').2 ow))
    · by_cases hm : b ∈ L0
      · rw [Mem.release_local _ (F resizeForOverwriteFn L0 0 2) hm] at alv; cases alv
      · have hb2 : m.next + 2 ≤ b := by
          rw [← hL0] at hm; simp only [List.mem_range'_1] at hm; omega
        rw [relE b hm] at alv
        by_cases lt : b < m1.next
        · cases hd : (m1.blocks b).alive with
          | false => rw [KO2.dead b lt hd] at alv; cases alv
          | true => exact ownsF b (RW.new b (by omega) hd)
        · rw [dead2 b (by omega)] at alv; cases alv
    · have lt := str_owns_lt h fresh hb' ow
      exact deadF hb' (by omega) (notL _ (Or.inl lt)) (freed hb' ((ownsE hb').2 ow))

/-! ## `resize(count, fill)` -/

/-- A `Shape` is about the heap flag, the capacity and the size only. -/
theorem Shape.congr {m : Mem} {pb off : Nat} {s s1 : TbcDs.Str} (h : Shape m pb off s) (e1 : s1.heap = s.heap)
    (e2 : s1.bytes.cap = s.bytes.cap) (e3 : s1.size = s.size) : Shape m pb off s1 := by
  refine ⟨h.own, h.fits, h.memory, ?_⟩
  rcases h.repr with ⟨hs, c, le, tg⟩ | ⟨hs, le, c1, c2, rest⟩
  · exact Or.inl ⟨by rw [e1, hs], by rw [e2, c], by rw [e3]; exact le, by rw [e3]; exact tg⟩
  · obtain ⟨hb, ne, ow, r16, r24, own, kind, size⟩ := rest
    exact Or.inr ⟨by rw [e1, hs], by rw [e3, e2]; exact le, by rw [e2]; exact c1, by rw [e2]; exact c2, hb, ne, ow,
      by rw [e3]; exact r16, by rw [e2]; exact r24, own, kind, by rw [e2]; exact size⟩

theorem ByteAt.congr {m : Mem} {pb off : Nat} {s s1 : TbcDs.Str} {i : Nat} {v : Int} (h : ByteAt m pb off s i v)
    (e1 : s1.heap = s.heap) : ByteAt m pb off s1 i v := by
  obtain ⟨b, o, d, r⟩ := h
  refine ⟨b, o, ?_, r⟩
  rcases d with ⟨hs, de⟩ | ⟨hs, hb, ow, de⟩
  · exact Or.inl ⟨by rw [e1, hs], de⟩
  · exact Or.inr ⟨by rw [e1, hs], hb, ow, de⟩

/-- A `Shape` across a `KeepsOut` that keeps its blocks. -/
theorem Shape.of_keepsOut {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {pb off : Nat}
    {s : TbcDs.Str} (h : Shape m pb off s) (k : KeepsOut N m m' rs own)
    (ok : ∀ b, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → b < N ∧ ¬own b ∧ ∀ r ∈ rs, Apart r.1 b) :
    Shape m' pb off s := by
  have rd : ∀ b o ty, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun b o ty hb => let ⟨lt, no, ap⟩ := ok b hb
      k.read b o 0 ty lt no fun r hr pb' po pt e => Or.inl (ap r hr pb' po pt e)
  obtain ⟨plt, pno, -⟩ := ok pb (Or.inl rfl)
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨k.owned pb plt pno h.own, by rw [(k.root pb _ plt pno h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rd _ _ _ (Or.inl rfl)]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, c, le, tg⟩ | ⟨hs, le, c1, c2, hb, ne, ow, r16, r24, own', kind, size⟩
  · exact Or.inl ⟨hs, c, le, by rw [rd _ _ _ (Or.inl rfl)]; exact tg⟩
  · obtain ⟨hlt, hno, -⟩ := ok hb (Or.inr ⟨hs, ow⟩)
    exact Or.inr ⟨hs, le, c1, c2, hb, ne, by unfold Owns; rw [rd _ _ _ (Or.inl rfl)]; exact ow,
      by rw [rd _ _ _ (Or.inl rfl)]; exact r16, by rw [rd _ _ _ (Or.inl rfl)]; exact r24, k.owned hb hlt hno own',
      by rw [k.kind hb hlt]; exact kind, by rw [(k.root hb _ hlt hno own'.root).2.1]; exact size⟩

theorem ByteAt.of_keepsOut {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {pb off : Nat}
    {s : TbcDs.Str} {i : Nat} {v : Int} (h : ByteAt m pb off s i v) (k : KeepsOut N m m' rs own)
    (ok : ∀ b, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → b < N ∧ ¬own b ∧ ∀ r ∈ rs, Apart r.1 b) :
    ByteAt m' pb off s i v := by
  have rd : ∀ b o ty, (b = pb ∨ (s.heap = true ∧ Owns m pb off b)) → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun b o ty hb => let ⟨lt, no, ap⟩ := ok b hb
      k.read b o 0 ty lt no fun r hr pb' po pt e => Or.inl (ap r hr pb' po pt e)
  obtain ⟨b, o, d, r⟩ := h
  rcases d with ⟨hs, de⟩ | ⟨hs, hb, ow, de⟩
  · cases de; exact ⟨pb, off + 8, Or.inl ⟨hs, rfl⟩, by rw [rd _ _ _ (Or.inl rfl)]; exact r⟩
  · cases de
    exact ⟨b, 0, Or.inr ⟨hs, b, by unfold Owns; rw [rd _ _ _ (Or.inl rfl)]; exact ow, rfl⟩,
      by rw [rd _ _ _ (Or.inr ⟨hs, ow⟩)]; exact r⟩

section StepsE

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {E L : List Nat} {b i x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

theorem getE (h0 : L[x]? = some b0) : (E ++ L)[E.length + x]? = some b0 := by
  rw [List.getElem?_append_right (by omega)]; simpa using h0

theorem setE (v : Nat) : (E ++ L).set (E.length + x) v = E ++ L.set x v := by simp

/-- `live x` of a scalar local, the invariant's blocks `E` before the frame's. -/
theorem liveE_val {ty : MemTy} (I : Inv rs own m0 m (E ++ L)) (hs : (F fn L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      Slot m' (F fn (L.set x m.next) b (i + 1)) x m.next ty ∧ Inv rs own m0 m' (E ++ L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) ∧
      ∀ rs' : List (Value × Nat), KeepsOut m.next m m' rs' (· = b0) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), live_slot (fr := F fn L b i) h0 ht,
    by rw [← setE]; exact I.live (getE h0) _, by simp, live_eq m b0 _, fun _ => live_keeps m b0 _⟩

theorem liveE_obj {n : Nat} (I : Inv rs own m0 m (E ++ L)) (hs : (F fn L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.obj n)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      m'.Own m.next ∧ (m'.blocks m.next).size = n ∧ Inv rs own m0 m' (E ++ L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) ∧
      ∀ rs' : List (Value × Nat), KeepsOut m.next m m' rs' (· = b0) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), Mem.own_alloc_fresh _ _ _, size_fresh _ _ _,
    by rw [← setE]; exact I.live (getE h0) _, by simp, live_eq m b0 _, fun _ => live_keeps m b0 _⟩

theorem liveE_assign {ty : MemTy} {rv : Rvalue} {v : Value} (I : Inv rs own m0 m (E ++ L))
    (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty))
    (hs2 : (F fn L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.rvalue (F fn (L.set x m.next) b (i + 1)) rv = .ok (m1, v))
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (E ++ L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) ∧
      KeepsOut m.next m m' [] (· = b0) := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, lk⟩ := liveE_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sl1.store adm
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? (getE h0))
  have hn := I.next
  refine ⟨m2, (Reach.one st1).step (step_stmt hs2 (by simp) (exec_assign (hr m1 e1) hw)), v2.next,
    I1.local_ (fun c lt => o2 c (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm), by rw [n2, n1],
    fun c n1' n2' => by rw [o2 c (by omega), e1 c n1' n2'], (lk []).trans (KeepsOut.of_eq fun c lt => o2 c (by omega))⟩

theorem liveE_call {ty : MemTy} {g : String} {cf : Func} {args : List Operand} {vs : List Value} {U : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m (E ++ L)) (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0)
    (ht : fn.locals[x]? = some (.val ty))
    (hs2 : (F fn L b (i + 1)).stmt? = some (.call (some (.var x)) g args))
    (ev : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.operands (F fn (L.set x m.next) b (i + 1)) args = .ok (m1, vs))
    (found : P.find g = some cf) (spec : Triple P cf pre post)
    (hpre : ∀ m1 : Mem, Inv rs own m0 m1 (E ++ L.set x m.next) → (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      pre m1 vs)
    (hpost : ∀ m1 r m', post m1 vs r m' → r = .ret (some U) ∧ Loads m1 m')
    (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty U ∧ Inv rs own m0 m' (E ++ L.set x m.next) ∧
      KeepsOut m.next m m' [] (· = b0) ∧ m.next < m'.next := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, lk⟩ := liveE_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m1 k (F fn (L.set x m.next) b (i + 1))) spec rfl rfl hs2
    (ev m1 e1) found (hpre m1 I1 e1)
  obtain ⟨rfl, ld⟩ := hpost _ _ _ hp2
  obtain ⟨k2, hs2'⟩ := ha2.ret_ex
  have hn := I.next
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? (getE h0))
  have hl := ld.next
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (smvK (b' := b) (i' := i + 1) sl1 (loads_all ld) (by omega)).store adm
  have I2 := I1.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
  refine ⟨m3, k2, ((Reach.one st1).trans ⟨n2, hs2'⟩).step (step_resume_some hs2 hw), v3.next,
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm), ?_, by omega⟩
  exact ((lk []).trans (KeepsOut.of_loads ld (by omega))).trans (KeepsOut.of_eq fun c lt => o3 c (by omega))

theorem stepE_dead (I : Inv rs own m0 m (E ++ L)) (hs : (F fn L b i).stmt? = some (.dead x)) (h0 : L[x]? = some b0) :
    P.step o (St m k (F fn L b i)) = St (m.endBlock b0) k (F fn L b (i + 1)) ∧ Inv rs own m0 (m.endBlock b0) (E ++ L) := by
  refine ⟨step_stmt hs (by simp) (by simp only [Mem.exec, h0]; rfl), ?_⟩
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? (getE h0))
  exact I.call' (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega))
    (fun c _ d => by by_cases e : c = b0 <;> simp [Mem.endBlock, e, d])
    (fun c le => by have := I.fresh c le; by_cases e : c = b0 <;> simp [Mem.endBlock, e, this]) (I.fresh.endBlock _)
    (Nat.le_refl _)

end StepsE

/-- `memset(d, c, n)` from a frame, into a block reached only through its root. -/
theorem step_memset {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m : Mem} {L : List Nat} {b i : Nat}
    {a1 a2 a3 : Operand} {bd od n : Nat} {cc : Int} (nm : P.find "memset" = none)
    (hs : (F fn L b i).stmt? = some (.call none "memset" [a1, a2, a3]))
    (ev : m.operands (F fn L b i) [a1, a2, a3] = .ok (m, [.ptr bd od 0, .int cc, .int n]))
    (ow : m.Own bd) (fd : od + n ≤ (m.blocks bd).size) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn L b (i + 1))) ∧
      (∀ j s, j < n → m'.read (.ptr bd (od + j) 0) (.int ⟨8, s⟩) =
        some (.int ((⟨8, s⟩ : TbcCore.IntTy).wrap (cc % 256).toNat))) ∧
      (∀ N, Keeps N m m' (.ptr bd od 0) n) ∧ m'.Own bd ∧ m'.next = m.next ∧
      (∀ b', (m'.blocks b').alive = (m.blocks b').alive) ∧ (m.Fresh → m'.Fresh) ∧
      (m'.blocks bd).size = (m.blocks bd).size ∧ (m'.blocks bd).kind = (m.blocks bd).kind := by
  obtain ⟨m', hrun, rd, out, oth, al, sz, kd, -, root, own', nx⟩ :=
    TbcHeap.memset_ok (o := o) (k := k) (c := cc) (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ow.root od) fd
  have st1 : P.step o (St m k (F fn L b i)) =
      { mem := m', made := k, stack := [F fn L b i], status := .ret (some (.ptr bd od 0)) } :=
    step_extern (dest := none) hs nm rfl ev hrun
  have st2 : P.step o { mem := m', made := k, stack := [F fn L b i], status := .ret (some (.ptr bd od 0)) } =
      St m' k (F fn L b (i + 1)) := step_resume hs
  have kp : ∀ N, Keeps N m m' (.ptr bd od 0) n := fun N => by
    refine ⟨fun b' o' t' ty _ outs => ?_, fun b' o' t' _ ap c' => ?_, fun b' n' _ r => ?_, fun b' _ ow' => ?_,
      fun b' _ d => ?_, fun b' _ => ?_⟩
    · by_cases e : b' = bd
      · subst e
        rcases outs _ _ _ rfl with h | h | h
        · exact absurd rfl h
        · rw [Mem.read_tag m' b' o' t' 0, Mem.read_tag m b' o' t' 0]; exact out o' ty 0 (Or.inl h)
        · rw [Mem.read_tag m' b' o' t' 0, Mem.read_tag m b' o' t' 0]; exact out o' ty 0 (Or.inr h)
      · exact read_of_block_eq (oth b' e) o' t' ty
    · exact canRead_of_block_eq (oth b' (ap _ _ _ rfl)) c'
    · by_cases e : b' = bd
      · subst e; exact root n' r
      · exact Mem.Root.of_block_eq (oth b' e) r
    · by_cases e : b' = bd
      · subst e; exact own' ow'
      · exact Mem.Own.of_block_eq (oth b' e) ow'
    · by_cases e : b' = bd
      · subst e; rw [al]; exact d
      · rw [oth b' e]; exact d
    · by_cases e : b' = bd
      · subst e; exact kd
      · rw [oth b' e]
  have alv : ∀ b', (m'.blocks b').alive = (m.blocks b').alive := fun b' => by
    by_cases e : b' = bd
    · subst e; exact al
    · rw [oth b' e]
  refine ⟨m', (Reach.one st1).step st2, fun j s hj => by rw [Mem.read_tag m' bd _ 0 0]; exact rd j 0 s hj, kp, own' ow, nx,
    alv, fun f => f.extern hrun, sz, kd⟩

/-- A `Shape` whose fields read as they did, its blocks reached only through their roots, as large and of
their kind. -/
theorem Shape.of_fields {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} (h : Shape m pb off s)
    (op : m'.Own pb) (sp : (m'.blocks pb).size = (m.blocks pb).size)
    (r0 : m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr)
    (rI : s.heap = false → m'.read (.ptr pb (off + 31) 0) i8 = m.read (.ptr pb (off + 31) 0) i8)
    (rH : s.heap = true → m'.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr ∧
      m'.read (.ptr pb (off + 16) 0) u64 = m.read (.ptr pb (off + 16) 0) u64 ∧
      m'.read (.ptr pb (off + 24) 0) u64 = m.read (.ptr pb (off + 24) 0) u64 ∧
      ∀ hb, Owns m pb off hb → m'.Own hb ∧ (m'.blocks hb).kind = (m.blocks hb).kind ∧
        (m'.blocks hb).size = (m.blocks hb).size) : Shape m' pb off s := by
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨op, by rw [sp]; exact h.fits, ⟨q, by rw [r0]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, c, le, tg⟩ | ⟨hs, le, c1, c2, hb, ne, ow, r16, r24, own, kind, size⟩
  · exact Or.inl ⟨hs, c, le, by rw [rI hs]; exact tg⟩
  · obtain ⟨e8, e16, e24, eh⟩ := rH hs
    obtain ⟨o', k', s'⟩ := eh hb ow
    exact Or.inr ⟨hs, le, c1, c2, hb, ne, by unfold Owns; rw [e8]; exact ow, by rw [e16]; exact r16, by rw [e24]; exact r24,
      o', by rw [k']; exact kind, by rw [s']; exact size⟩

/-- The `char` `sbyte c`, cast to `unsigned char`, is the character's code. -/
theorem u8_sbyte {c : Char} (cl : c.toNat < 256) : (⟨8, false⟩ : IntTy).wrap (sbyte c) = c.toNat := by
  unfold sbyte
  rw [wrap_u8_i8 (by omega) (by omega)]

theorem wrap32_small {n : Nat} (h : n < 256) : (⟨32, true⟩ : IntTy).wrap n = n := by
  simp only [IntTy.wrap, ite_true]
  rw [Int.bmod_def]; split <;> omega

theorem mem_set_or {l : List Nat} {i v y : Nat} (h : y ∈ l.set i v) : y ∈ l ∨ y = v := by
  rcases List.mem_or_eq_of_mem_set h with h' | h'
  · exact Or.inl h'
  · exact Or.inr h'

/-- A byte of the storage reads at the storage's first byte `DataOf` gives. -/
theorem ByteAt.at {m : Mem} {pb off : Nat} {s : TbcDs.Str} {i : Nat} {v : Int} {b o : Nat} (h : ByteAt m pb off s i v)
    (d : DataOf m pb off s (.ptr b o 0)) : m.read (.ptr b (o + i) 0) i8 = some (.int v) := by
  obtain ⟨b', o', d', r⟩ := h
  rcases d with ⟨hs, de⟩ | ⟨hs, hb, ow, de⟩ <;> rcases d' with ⟨hs', de'⟩ | ⟨hs', hb', ow', de'⟩
  · cases de; cases de'; exact r
  · rw [hs] at hs'; cases hs'
  · rw [hs] at hs'; cases hs'
  · cases de; cases de'; rw [owns_unique ow ow']; exact r

set_option maxHeartbeats 16000000 in
/-- After `reserve(count)` within `resize`, whichever storage it left: `storageMut().data() + size`, the
`memset` of the new bytes, and `setSize(count)`, up to the return. The frame's invariant names its blocks
after `E`, the storage `reserve` allocated, if any. -/
private theorem resize_tail (P : Program) (nm : P.find "memset" = none)
    (found_sm : P.find storageMutFn.name = some storageMutFn)
    (found_sd : P.find dataFn_6.name = some dataFn_6)
    (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_sd : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n))
    {pb off c : Nat} {f : Char} {s0 s1 s' : TbcDs.Str} {t : List Char} {m0 m : Mem} {E L : List Nat} {o : Oracle}
    {k b3 : Nat}
    (I : Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 m (E ++ L)) (S : StrAt m pb off s0 t)
    (hle : c ≤ s0.bytes.cap) (gt : t.length < c) (clt : c < 2 ^ 64) (fl : f.toNat < 256)
    (e1h : s1.heap = s0.heap) (e1c : s1.bytes.cap = s0.bytes.cap) (e1s : s1.size = s0.size)
    (hset : s1.setSize c = .ok s') (rep' : s'.Rep (t ++ List.replicate (c - t.length) f))
    (hm : m0.next + 12 ≤ b3) (hb3 : b3 < m.next)
    (hst : ∀ b, (b = pb ∨ Owns m pb off b) → (b < m0.next ∨ m0.next + 12 ≤ b) ∧ b ≠ b3 ∧ b < m.next)
    (hown : ∀ b, Owns m pb off b → Owns m0 pb off b ∨ m0.next ≤ b)
    (v0 : Val m (F resizeFn_3 L 2 1) 0 m0.next .ptr (.ptr pb off 0))
    (v1 : Val m (F resizeFn_3 L 2 1) 1 (m0.next + 1) u64 (.int c))
    (v2 : Val m (F resizeFn_3 L 2 1) 2 (m0.next + 2) i8 (.int (sbyte f)))
    (v3 : Val m (F resizeFn_3 L 2 1) 3 b3 u64 (.int t.length))
    (l5 : L[5]? = some (m0.next + 5)) (l6 : L[6]? = some (m0.next + 6)) (l7 : L[7]? = some (m0.next + 7))
    (l8 : L[8]? = some (m0.next + 8)) (l9 : L[9]? = some (m0.next + 9)) (l10 : L[10]? = some (m0.next + 10))
    (l11 : L[11]? = some (m0.next + 11)) :
    ∃ mX kX LX, Reach P o (St m k (F resizeFn_3 L 2 1)) (St mX kX (F resizeFn_3 LX 2 18)) ∧
      Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 mX (E ++ LX) ∧ (∀ y ∈ LX, y ∈ L ∨ m.next ≤ y) ∧
      StrAt mX pb off s' (t ++ List.replicate (c - t.length) f) ∧
      (∀ b, Owns m pb off b → Owns mX pb off b) ∧ mX.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      m.next ≤ mX.next ∧ (∀ b, b < m.next → (m.blocks b).alive = false → (mX.blocks b).alive = false) := by
  have fresh := I.fresh
  have plt := S.lt fresh
  have hn0 := I.next
  have sz := S.rep.1
  have sh0 := str_shape S
  have tc : t.length ≤ s0.bytes.cap := by have := S.rep.2.1; omega
  have capb : s0.bytes.cap < 2 ^ 62 := by rcases sh0.repr with ⟨-, cc, -⟩ | ⟨-, -, cc, -⟩ <;> omega
  -- The storage: its block, its offset, a block reached only through its root.
  obtain ⟨bst, ost, dS, bown, bfit, bpb⟩ : ∃ bst ost, DataOf m pb off s0 (.ptr bst ost 0) ∧ m.Own bst ∧
      ost + s0.bytes.cap + 1 ≤ (m.blocks bst).size ∧
      ((s0.heap = false ∧ bst = pb ∧ ost = off + 8) ∨ (s0.heap = true ∧ Owns m pb off bst ∧ ost = 0 ∧ bst ≠ pb)) := by
    rcases sh0.repr with ⟨hs, cc, -, -⟩ | ⟨hs, -, -, -, hb, ne, ow, -, -, own, -, size⟩
    · exact ⟨pb, off + 8, Or.inl ⟨hs, rfl⟩, S.own, by have := S.fits; omega, Or.inl ⟨hs, rfl, rfl⟩⟩
    · exact ⟨hb, 0, Or.inr ⟨hs, hb, ow, rfl⟩, own, by omega, Or.inr ⟨hs, ow, rfl, ne⟩⟩
  have hbst := hst bst (by
    rcases bpb with ⟨-, h, -⟩ | ⟨-, h, -⟩
    · exact Or.inl h
    · exact Or.inr h)
  have rs32 : ∀ {b o : Nat} {ty : MemTy}, b ≠ pb → ∀ r ∈ [((.ptr pb off 0 : Value), 32)], Outside r.1 r.2 b o ty :=
    fun ne => outs_cons (outside_ptr _ rfl (Or.inl ne)) outs_nil
  -- `live 5`, the span.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1, KO1⟩ := liveE_obj (P := P) (o := o) (k := k) (fn := resizeFn_3) (b := 2) (i := 1)
    I rfl l5 rfl
  generalize hL1 : L.set 5 m.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 5 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have len : 5 < L.length := Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at l5; cases l5
  have l51 : L1[5]? = some m.next := by rw [← hL1]; exact List.getElem?_set_self len
  -- `live 6`, `&span` into it.
  obtain ⟨m2, R2, v6, I2, n2, e2, KO2⟩ := liveE_assign (P := P) (o := o) (k := k) (fn := resizeFn_3) (b := 2) (i := 2)
    (x := 6) (ty := .ptr) (rv := .use (.addr 5)) (v := .ptr m.next 0 0) I1 rfl (by rw [g1 6 (by decide)]; exact l6) rfl rfl
    (fun m' _ => by
      have : (L1.set 6 m1.next)[5]? = some m.next := by rw [List.getElem?_set_ne (by decide), l51]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 6 m1.next = L2 at R2 v6 I2
  have g2 : ∀ y, y ≠ 6 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have e02 : ∀ c', c' < m.next → c' ≠ m0.next + 5 → c' ≠ m0.next + 6 → m2.blocks c' = m.blocks c' := fun c' lt a b' => by
    rw [e2 c' b' (by omega), e1 c' a (by omega)]
  have mv2 : ∀ {y cc ty v}, Val m (F resizeFn_3 L 2 1) y cc ty v → y ≠ 5 → y ≠ 6 → cc < m.next → cc ≠ m0.next + 5 →
      cc ≠ m0.next + 6 → Val m2 (F resizeFn_3 L2 2 4) y cc ty v := fun h a b' lt c1 c2 =>
    vmv h (by rw [g2 _ b', g1 _ a]) (e02 _ lt c1 c2)
  have v02 := mv2 v0 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v12 := mv2 v1 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v22 := mv2 v2 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v32 := mv2 v3 (by decide) (by decide) hb3 (by omega) (by omega)
  have eS2 : ∀ b, (b = pb ∨ Owns m pb off b) → m2.blocks b = m.blocks b := fun b hb => by
    obtain ⟨h1, -, h3⟩ := hst b hb; exact e02 b h3 (by omega) (by omega)
  have S2 : StrAt m2 pb off s0 t := strBlocks S (eS2 pb (Or.inl rfl)) fun hb ow => eS2 hb (Or.inr ow)
  have eb5 : m2.blocks m.next = m1.blocks m.next := e2 _ (by omega) (by omega)
  have own52 : m2.Own m.next := Mem.Own.of_block_eq eb5 own1
  have size52 : (m2.blocks m.next).size = 16 := by rw [eb5]; exact size1
  -- `storageMut()` into the span.
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := o) (s := St m2 k (F resizeFn_3 L2 2 4))
    (spec_sm (.ptr m.next 0 0) pb off s0 t) rfl rfl rfl
    (by simp only [Mem.operands, v6.operand, v02.operand, Res.ok_bind, Res.pure_eq]) found_sm
    ⟨I2.fresh, rfl, S2, ⟨m.next, 0, 16, rfl, by rw [← size52]; exact own52.root, by omega⟩,
     fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega,
     fun hb ow _ _ _ _ _ _ e e' => by
       cases e; cases e'
       have := (hst hb (Or.inr (by unfold Owns at ow ⊢; rw [read_of_block_eq (eS2 pb (Or.inl rfl))] at ow; exact ow))).2.2
       omega⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨p, dp, rp3, rn3, S3, W3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have hn2 := I2.next
  have hW3 := W3.next
  have K3 : KeepsAll m0.next m2 m3 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W3.keeps.mono hn2) fun _ _ _ e => by cases e; omega
  have I3 : Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 m3 (E ++ L2) :=
    I2.call' (KeepsOut.of_all K3) (fun b lt d => W3.keeps.dead b lt d) W3.dead W3.fresh W3.next
  have mv3 : ∀ {y cc ty v}, Val m2 (F resizeFn_3 L2 2 4) y cc ty v → cc < m2.next → cc ≠ m.next →
      Val m3 (F resizeFn_3 L2 2 5) y cc ty v := fun h lt ne =>
    (h.of_keeps W3.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v03 := mv3 v02 (by omega) (by omega)
  have v13 := mv3 v12 (by omega) (by omega)
  have v23 := mv3 v22 (by omega) (by omega)
  have v33 := mv3 v32 (by omega) (by omega)
  have v63 := mv3 v6 (by omega) (by omega)
  -- The storage's first byte is `bst`, `ost`.
  have hp : p = .ptr bst ost 0 := by
    have ow2 : ∀ b, Owns m2 pb off b ↔ Owns m pb off b := fun b => by
      unfold Owns; rw [read_of_block_eq (eS2 pb (Or.inl rfl))]
    rcases dp with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · rcases bpb with ⟨-, rfl, rfl⟩ | ⟨hs', -⟩
      · rfl
      · rw [hs] at hs'; cases hs'
    · rcases bpb with ⟨hs', -⟩ | ⟨-, ow', rfl, -⟩
      · rw [hs] at hs'; cases hs'
      · rw [owns_unique ((ow2 hb).1 ow) ow']
  subst hp

  -- `live 7`, `span.data()` into it.
  have l7' : L2[7]? = some (m0.next + 7) := by rw [g2 7 (by decide), g1 7 (by decide)]; exact l7
  have hn3 := I3.next
  obtain ⟨m4, k4, R4, v7, I4, KO4, lt4⟩ := liveE_call (P := P) (o := o) (k := k3) (fn := resizeFn_3) (b := 2) (i := 5)
    (x := 7) (ty := .ptr) (U := .ptr bst ost 0) (vs := [.ptr m.next 0 0]) I3 rfl l7' rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L2.set 7 m3.next) (b' := 2) (i' := 6) v63 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sd (spec_sd (.ptr m.next 0 0) (.ptr bst ost 0) (s0.bytes.cap + 1))
    (fun m' I' e => by
      have eb : m'.blocks m.next = m3.blocks m.next := e _ (by omega) (by omega)
      refine ⟨I'.fresh, rfl, canRead_of_block_eq eb W3.write.canRead, by rw [read_of_block_eq eb]; exact rp3, ?_⟩
      show m'.read (.ptr m.next (0 + 8) 0) u64 = _
      rw [read_of_block_eq eb]; exact rn3)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) rfl
  generalize hL3 : L2.set 7 m3.next = L3 at R4 v7 I4
  have g3 : ∀ y, y ≠ 7 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have mv4 : ∀ {y cc ty v}, Val m3 (F resizeFn_3 L2 2 5) y cc ty v → y ≠ 7 → cc < m3.next → cc ≠ m0.next + 7 →
      Val m4 (F resizeFn_3 L3 2 7) y cc ty v := fun h a lt ne =>
    vmvO h (g3 _ a) KO4 lt ne
  have v04 := mv4 v03 (by decide) (by omega) (by omega)
  have v14 := mv4 v13 (by decide) (by omega) (by omega)
  have v24 := mv4 v23 (by decide) (by omega) (by omega)
  have v34 := mv4 v33 (by decide) (by omega) (by omega)
  have hn4 := I4.next
  -- The `String`'s facts at `m4`, as `storageMut` left them.
  have okS : ∀ b, (b = pb ∨ (s0.heap = true ∧ Owns m3 pb off b)) → b < m3.next ∧ ¬(b = m0.next + 7) ∧
      ∀ r ∈ ([] : List (Value × Nat)), Apart r.1 b := fun b hb => by
    have hb' : b = pb ∨ Owns m pb off b := by
      rcases hb with rfl | ⟨-, ow⟩
      · exact Or.inl rfl
      · refine Or.inr ?_
        unfold Owns at ow ⊢
        rw [← read_of_block_eq (eS2 pb (Or.inl rfl)), ← W3.keeps.read pb _ 0 _ (by omega) fun _ _ _ e => by cases e; omega]
        exact ow
    obtain ⟨h1, -, h3⟩ := hst b hb'
    exact ⟨by omega, by omega, fun r hr => by cases hr⟩
  have sh4 : Shape m4 pb off s0 := (str_shape S3).of_keepsOut KO4 okS
  have tx4 : ∀ i (h : i < t.length), ByteAt m4 pb off s0 i (sbyte t[i]) := fun i h =>
    ((str_sized S3).text i h).of_keepsOut KO4 okS
  -- `live 8`, `data + size` into it.
  have l8' : L3[8]? = some (m0.next + 8) := by rw [g3 8 (by decide), g2 8 (by decide), g1 8 (by decide)]; exact l8
  have own4 : m4.Own bst ∧ (m4.blocks bst).size = (m.blocks bst).size := by
    have hlt : bst < m2.next := by omega
    have o2 : m2.Own bst := Mem.Own.of_block_eq (eS2 bst (by
      rcases bpb with ⟨-, h, -⟩ | ⟨-, h, -⟩
      · exact Or.inl h
      · exact Or.inr h)) bown
    have s2 : (m2.blocks bst).size = (m.blocks bst).size := by rw [eS2 bst (by
      rcases bpb with ⟨-, h, -⟩ | ⟨-, h, -⟩
      · exact Or.inl h
      · exact Or.inr h)]
    have o3 := W3.keeps.own bst hlt o2
    have s3 := (W3.keeps.root bst _ hlt o2.root).2.1
    refine ⟨KO4.owned bst (by omega) (by omega) o3, ?_⟩
    rw [(KO4.root bst _ (by omega) (by omega) o3.root).2.1, s3, s2]
  obtain ⟨m5, R5, v8, I5, n5, e5, KO5⟩ := liveE_assign (P := P) (o := o) (k := k4) (fn := resizeFn_3) (b := 2) (i := 7)
    (x := 8) (ty := .ptr) (rv := .offset (.copy (.var 7)) (.copy (.var 3)) 1) (v := .ptr bst (ost + t.length) 0) I4 rfl l8'
    rfl rfl
    (fun m' e => by
      have eb : m'.blocks bst = m4.blocks bst := e _ (by omega) (by omega)
      exact rvalue_offset' (vmv (L' := L3.set 8 m4.next) (b' := 2) (i' := 8) v7 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand
        (vmv (L' := L3.set 8 m4.next) (b' := 2) (i' := 8) v34 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).int
        (offset_in t.length (by rw [eb]; exact own4.1.1) (by rw [eb, own4.2]; omega))) rfl
  generalize hL4 : L3.set 8 m4.next = L4 at R5 v8 I5
  have g4 : ∀ y, y ≠ 8 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 9`, `(unsigned char)fill` into it.
  have l9' : L4[9]? = some (m0.next + 9) := by
    rw [g4 9 (by decide), g3 9 (by decide), g2 9 (by decide), g1 9 (by decide)]; exact l9
  have v25 : Val m5 (F resizeFn_3 L4 2 9) 2 (m0.next + 2) i8 (.int (sbyte f)) :=
    vmv v24 (g4 2 (by decide)) (e5 _ (by omega) (by omega))
  obtain ⟨m6, R6, v9, I6, n6, e6, KO6⟩ := liveE_assign (P := P) (o := o) (k := k4) (fn := resizeFn_3) (b := 2) (i := 9)
    (x := 9) (ty := u8) (rv := .cast ⟨8, false⟩ (.copy (.var 2))) (v := .int f.toNat) I5 rfl l9' rfl rfl
    (fun m' e => by
      rw [rvalue_cast (vmv (L' := L4.set 9 m5.next) (b' := 2) (i' := 10) v25 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).int, u8_sbyte fl])
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL5 : L4.set 9 m5.next = L5 at R6 v9 I6
  have g5 : ∀ y, y ≠ 9 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 10`, `(int)` of it into it.
  have l10' : L5[10]? = some (m0.next + 10) := by
    rw [g5 10 (by decide), g4 10 (by decide), g3 10 (by decide), g2 10 (by decide), g1 10 (by decide)]; exact l10
  obtain ⟨m7, R7, v10, I7, n7, e7, KO7⟩ := liveE_assign (P := P) (o := o) (k := k4) (fn := resizeFn_3) (b := 2) (i := 11)
    (x := 10) (ty := .int ⟨32, true⟩) (rv := .cast ⟨32, true⟩ (.copy (.var 9))) (v := .int f.toNat) I6 rfl l10' rfl rfl
    (fun m' e => rvalue_cast_eq (vmv (L' := L5.set 10 m6.next) (b' := 2) (i' := 12) v9 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).int (wrap32_small fl))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL6 : L5.set 10 m6.next = L6 at R7 v10 I7
  have g6 : ∀ y, y ≠ 10 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 11`, `count - size` into it.
  have l11' : L6[11]? = some (m0.next + 11) := by
    rw [g6 11 (by decide), g5 11 (by decide), g4 11 (by decide), g3 11 (by decide), g2 11 (by decide),
      g1 11 (by decide)]; exact l11
  have v17 : Val m7 (F resizeFn_3 L6 2 13) 1 (m0.next + 1) u64 (.int c) :=
    vmv v14 (by rw [g6 1 (by decide), g5 1 (by decide), g4 1 (by decide)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
  have v37 : Val m7 (F resizeFn_3 L6 2 13) 3 b3 u64 (.int t.length) :=
    vmv v34 (by rw [g6 3 (by decide), g5 3 (by decide), g4 3 (by decide)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
  obtain ⟨m8, R8, v11, I8, n8, e8, KO8⟩ := liveE_assign (P := P) (o := o) (k := k4) (fn := resizeFn_3) (b := 2) (i := 13)
    (x := 11) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 1)) (.copy (.var 3)))
    (v := .int ((c - t.length : Nat) : Int)) I7 rfl l11' rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L6.set 11 m7.next) (b' := 2) (i' := 14) v17 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L6.set 11 m7.next) (b' := 2) (i' := 14) v37 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.sub_eval clt (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL7 : L6.set 11 m7.next = L7 at R8 v11 I8
  have g7 : ∀ y, y ≠ 11 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have e48 : ∀ c', c' < m4.next → c' ≠ m0.next + 8 → c' ≠ m0.next + 9 → c' ≠ m0.next + 10 → c' ≠ m0.next + 11 →
      m8.blocks c' = m4.blocks c' := fun c' lt a1 a2 a3 a4 => by
    rw [e8 c' a4 (by omega), e7 c' a3 (by omega), e6 c' a2 (by omega), e5 c' a1 (by omega)]
  have v88 : Val m8 (F resizeFn_3 L7 2 15) 8 m4.next .ptr (.ptr bst (ost + t.length) 0) :=
    vmv v8 (by rw [g7 8 (by decide), g6 8 (by decide), g5 8 (by decide)])
      (by rw [e8 _ (by omega) (by omega), e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)])
  have v108 : Val m8 (F resizeFn_3 L7 2 15) 10 m6.next (.int ⟨32, true⟩) (.int f.toNat) :=
    vmv v10 (by rw [g7 10 (by decide)]) (by rw [e8 _ (by omega) (by omega)])
  have bst8 : m8.blocks bst = m4.blocks bst := e48 bst (by omega) (by omega) (by omega) (by omega) (by omega)
  -- `memset(data + size, fill, count - size)`.
  obtain ⟨m9, R9, rd9, kp9, own9, nx9, al9, fr9, sz9, kd9⟩ := step_memset (P := P) (o := o) (k := k4) (fn := resizeFn_3)
    (L := L7) (b := 2) (i := 15) (bd := bst) (od := ost + t.length) (n := c - t.length) (cc := f.toNat) nm rfl
    (by simp only [Mem.operands, v88.operand, v108.operand, v11.operand, Res.ok_bind, Res.pure_eq])
    (Mem.Own.of_block_eq bst8 own4.1) (by rw [bst8, own4.2]; omega)

  have hn8 := I8.next
  -- The invariant across `memset`.
  have cap23 : s0.heap = false → s0.bytes.cap = 23 := fun hs => by
    rcases sh0.repr with ⟨-, cc, -⟩ | ⟨hs', -⟩
    · exact cc
    · rw [hs] at hs'; cases hs'
  have KO9 : KeepsOut m0.next m8 m9 [(.ptr pb off 0, 32)] (Owns m0 pb off) := by
    refine drop_above ((KeepsOut.of_keeps (rs := [(.ptr bst (ost + t.length) 0, c - t.length)]) (own := fun _ => False)
      (kp9 m0.next) ⟨_, List.mem_singleton_self _, Nat.le_refl _⟩).weaken'
        (own' := fun b => Owns m0 pb off b ∨ m0.next ≤ b) (fun r hr => ?_) (fun _ h => h.elim))
    simp only [List.mem_singleton] at hr
    subst hr
    rcases bpb with ⟨hs, rfl, rfl⟩ | ⟨-, ow, rfl, -⟩
    · have := cap23 hs
      exact Or.inl ⟨(.ptr bst off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
    · exact Or.inr fun qb _ _ e => by cases e; exact hown _ ow
  have I9 : Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 m9 (E ++ L7) :=
    I8.call' KO9 (fun b _ d => by rw [al9]; exact d) (fun b le => fr9 I8.fresh b (by rw [nx9]; exact le))
      (fr9 I8.fresh) (Nat.le_of_eq nx9.symm)
  -- `dead 5`.
  have l57 : L7[5]? = some m.next := by
    rw [g7 5 (by decide), g6 5 (by decide), g5 5 (by decide), g4 5 (by decide), g3 5 (by decide), g2 5 (by decide)]
    exact l51
  obtain ⟨st10, I10⟩ := stepE_dead (P := P) (o := o) (k := k4) (fn := resizeFn_3) (b := 2) (i := 16) I9 rfl l57
  -- The `String`'s blocks from `m` to the `memset`'s end.
  have bstlt : bst < m.next := hbst.2.2
  have rdC : ∀ b o' ty, (b = pb ∨ b = bst) → (b = bst → o' + ty.width ≤ ost + t.length ∨ ost + c ≤ o') →
      (m9.endBlock m.next).read (.ptr b o' 0) ty = m.read (.ptr b o' 0) ty := fun b o' ty hb out => by
    have hbl : b < m.next ∧ (b < m0.next ∨ m0.next + 12 ≤ b) := by
      rcases hb with rfl | rfl
      · exact ⟨plt, (hst b (Or.inl rfl)).1⟩
      · exact ⟨bstlt, hbst.1⟩
    have hbS : b = pb ∨ Owns m pb off b := by
      rcases hb with rfl | rfl
      · exact Or.inl rfl
      · rcases bpb with ⟨-, h, -⟩ | ⟨-, h, -⟩
        · exact Or.inl h
        · exact Or.inr h
    rw [read_endBlock_other (by omega)]
    rw [(kp9 m8.next).read b o' 0 ty (by omega) (fun _ _ _ e => by
      cases e
      by_cases eb : b = bst
      · subst eb; rcases out rfl with h | h
        · exact Or.inr (Or.inl (by omega))
        · exact Or.inr (Or.inr (by omega))
      · exact Or.inl eb)]
    rw [read_of_block_eq (e48 b (by omega) (by omega) (by omega) (by omega) (by omega)),
      KO4.read b o' 0 ty (by omega) (by omega) (by simp),
      W3.keeps.read b o' 0 ty (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
      read_of_block_eq (eS2 b hbS)]

  have hbS : ∀ b, (b = pb ∨ b = bst) → b = pb ∨ Owns m pb off b := fun b hb => by
    rcases hb with rfl | rfl
    · exact Or.inl rfl
    · rcases bpb with ⟨-, h, -⟩ | ⟨-, h, -⟩
      · exact Or.inl h
      · exact Or.inr h
  have ownC : ∀ b, (b = pb ∨ b = bst) → (m9.endBlock m.next).Own b ∧
      ((m9.endBlock m.next).blocks b).size = (m.blocks b).size ∧
      ((m9.endBlock m.next).blocks b).kind = (m.blocks b).kind := fun b hb => by
    have ow0 : m.Own b := by
      rcases hb with rfl | rfl
      · exact S.own
      · exact bown
    obtain ⟨hbl1, -, hbl3⟩ := hst b (hbS b hb)
    have e2b := eS2 b (hbS b hb)
    have o2 : m2.Own b := Mem.Own.of_block_eq e2b ow0
    have lt2 : b < m2.next := by omega
    have o3 := W3.keeps.own b lt2 o2
    have s3 := (W3.keeps.root b _ lt2 o2.root).2.1
    have k3 := W3.keeps.kind b lt2
    have o4 := KO4.owned b (by omega) (by omega) o3
    have s4 := (KO4.root b _ (by omega) (by omega) o3.root).2.1
    have k4 := KO4.kind b (by omega)
    have e8b := e48 b (by omega) (by omega) (by omega) (by omega) (by omega)
    have o8 : m8.Own b := Mem.Own.of_block_eq e8b o4
    have o9 := (kp9 m8.next).own b (by omega) o8
    have s9 := ((kp9 m8.next).root b _ (by omega) o8.root).2.1
    have k9 := (kp9 m8.next).kind b (by omega)
    have ee : (m9.endBlock m.next).blocks b = m9.blocks b := Mem.endBlock_other _ (by omega)
    refine ⟨Mem.Own.of_block_eq ee o9, by rw [ee, s9, e8b, s4, s3, e2b], by rw [ee, k9, e8b, k4, k3, e2b]⟩
  have sh10 : Shape (m9.endBlock m.next) pb off s0 := by
    refine sh0.of_fields (ownC pb (Or.inl rfl)).1 (ownC pb (Or.inl rfl)).2.1
      (rdC pb off .ptr (Or.inl rfl) fun e => ?_) (fun hs => rdC pb (off + 31) i8 (Or.inl rfl) fun e => ?_)
      (fun hs => ⟨rdC pb (off + 8) .ptr (Or.inl rfl) fun e => ?_, rdC pb (off + 16) u64 (Or.inl rfl) fun e => ?_,
        rdC pb (off + 24) u64 (Or.inl rfl) fun e => ?_, fun hb ow => ?_⟩)
    · rcases bpb with ⟨-, -, rfl⟩ | ⟨-, -, -, ne⟩
      · exact Or.inl (by show off + 8 ≤ off + 8 + t.length; omega)
      · exact absurd e.symm ne
    · rcases bpb with ⟨-, -, rfl⟩ | ⟨hs', -⟩
      · exact Or.inr (by have := cap23 hs; omega)
      · rw [hs] at hs'; cases hs'
    all_goals first
      | (rcases bpb with ⟨hs', -⟩ | ⟨-, -, -, ne⟩
         · rw [hs] at hs'; cases hs'
         · exact absurd e.symm ne)
      | skip
    · rcases bpb with ⟨hs', -⟩ | ⟨-, owb, -, -⟩
      · rw [hs] at hs'; cases hs'
      · rw [owns_unique ow owb]
        exact ⟨(ownC bst (Or.inr rfl)).1, (ownC bst (Or.inr rfl)).2.2, (ownC bst (Or.inr rfl)).2.1⟩
  have sh10' : Shape (m9.endBlock m.next) pb off s1 := sh10.congr e1h e1c e1s
  have d10 : DataOf (m9.endBlock m.next) pb off s1 (.ptr bst ost 0) := by
    rcases bpb with ⟨hs, rfl, rfl⟩ | ⟨hs, ow, rfl, ne⟩
    · exact Or.inl ⟨by rw [e1h, hs], rfl⟩
    · refine Or.inr ⟨by rw [e1h, hs], bst, ?_, rfl⟩
      unfold Owns at ow ⊢
      rw [rdC pb (off + 8) .ptr (Or.inl rfl) fun e => absurd e.symm ne]; exact ow
  have tx10 : ∀ i (h : i < t.length), (m9.endBlock m.next).read (.ptr bst (ost + i) 0) i8 = some (.int (sbyte t[i])) :=
    fun i h => by
      rw [rdC bst (ost + i) i8 (Or.inr rfl) fun _ => Or.inl (by show ost + i + 1 ≤ ost + t.length; omega)]
      exact ((str_sized S).text i h).at dS
  have fl10 : ∀ j, j < c - t.length → (m9.endBlock m.next).read (.ptr bst (ost + t.length + j) 0) i8 =
      some (.int (sbyte f)) := fun j hj => by
    rw [read_endBlock_other (by omega), rd9 j true hj, show ((f.toNat : Int) % 256).toNat = f.toNat by omega]
    rfl
  -- `setSize(count)`.
  have mv10 : ∀ {y cc ty v}, Val m4 (F resizeFn_3 L3 2 7) y cc ty v → (y ≠ 8 ∧ y ≠ 9 ∧ y ≠ 10 ∧ y ≠ 11) → cc < m4.next → cc ≠ bst →
      cc ≠ m0.next + 8 → cc ≠ m0.next + 9 → cc ≠ m0.next + 10 → cc ≠ m0.next + 11 → cc ≠ m.next →
      Val (m9.endBlock m.next) (F resizeFn_3 L7 2 17) y cc ty v := @fun y cc ty v h hy lt nb a1 a2 a3 a4 a5 => by
    have h8 : Val m8 (F resizeFn_3 L7 2 15) y cc ty v :=
      vmv h (by rw [g7 y hy.2.2.2, g6 y hy.2.2.1, g5 y hy.2.1, g4 y hy.1]) (e48 _ lt a1 a2 a3 a4)
    exact ((h8.of_keeps (kp9 m8.next) (by omega) fun _ _ _ e => by cases e; exact nb).of_block_eq
      (Mem.endBlock_other _ a5)).retarget rfl rfl
  have v010 := mv10 v04 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have v110 := mv10 v14 (by decide) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
  have hle' : c ≤ s1.bytes.cap := by rw [e1c]; exact hle
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := call_rule (o := o) (s := St (m9.endBlock m.next) k4 (F resizeFn_3 L7 2 17))
    (spec_ss pb off s1 c) rfl rfl rfl
    (by simp only [Mem.operands, v010.operand, v110.operand, Res.ok_bind, Res.pure_eq]) found_ss
    ⟨I10.fresh, rfl, sh10', hle'⟩
  cases r11 with
  | trap => exact hp11.elim
  | unwind _ => exact hp11.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp11.elim
  | none =>
  obtain ⟨s'', cs, hset'', sh11, nul11, hc, KO11, fresh11, dead11, next11⟩ := hp11
  rw [hset] at hset''
  cases hset''
  obtain ⟨k11, hs11⟩ := ha11.ret_ex
  have hinl1 : s1.heap = false → s1.bytes.cap = TbcDs.Str.inline := fun hs => by
    rw [e1c, cap23 (by rw [← e1h]; exact hs)]; rfl
  obtain ⟨s3, h3, hh3, hsz3, -⟩ := TbcDs.Str.setSize_ok (s := s1) (n := c) hle' hinl1
  rw [hset] at h3
  cases h3
  have hn10 : (m9.endBlock m.next).next = m8.next := by rw [Mem.endBlock_next, nx9]
  have ow10 : s0.heap = true → ∀ hb, Owns (m9.endBlock m.next) pb off hb → hb = bst ∧ bst ≠ pb := fun hs hb ow => by
    rcases bpb with ⟨hs', -⟩ | ⟨-, owb, rfl, ne⟩
    · rw [hs] at hs'; cases hs'
    · refine ⟨owns_unique ow ?_, ne⟩
      unfold Owns at owb ⊢
      rw [rdC pb (off + 8) .ptr (Or.inl rfl) fun e => absurd e.symm ne]
      exact owb
  have outC : ∀ (o' : Nat) (ty : MemTy), (s1.heap = false → o' + ty.width ≤ off + 8 + c ∨ off + 32 ≤ o') →
      (s1.heap = true → o' + ty.width ≤ off + 16 ∨ off + 24 ≤ o') → ∀ r ∈ cs, Outside r.1 r.2 pb o' ty :=
    fun o' ty h1 h2 => by
    rcases hc with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · have := cap23 (by rw [← e1h]; exact hs)
      have h1 := h1 hs
      exact outs_cons (outside_ptr _ rfl (by omega)) (outs_cons (outside_ptr _ rfl (by omega)) outs_nil)
    · have h2 := h2 hs
      have ne := (ow10 (by rw [← e1h]; exact hs) hb ow)
      exact outs_cons (outside_ptr _ rfl (by omega)) (outs_cons (outside_ptr _ rfl (Or.inl (by rw [ne.1]; exact ne.2.symm)))
        outs_nil)
  have KO11' : KeepsOut m0.next (m9.endBlock m.next) m11 [(.ptr pb off 0, 32)] (Owns m0 pb off) := by
    refine drop_above ((KO11.mono (by rw [hn10]; omega)).weaken' (own' := fun b => Owns m0 pb off b ∨ m0.next ≤ b)
      (fun r hr => ?_) (fun _ h => h.elim))
    rcases hc with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · have := cap23 (by rw [← e1h]; exact hs)
      simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl <;> exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
    · simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
      rcases hr with rfl | rfl
      · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
      · obtain ⟨e, -⟩ := ow10 (by rw [← e1h]; exact hs) hb ow
        subst e
        rcases bpb with ⟨hs', -⟩ | ⟨-, owb, -, -⟩
        · rw [e1h] at hs; rw [hs] at hs'; cases hs'
        · exact Or.inr fun qb _ _ e => by cases e; exact hown _ owb
  have I11 : Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 m11 (E ++ L7) :=
    I10.call' KO11' (fun b lt d => KO11.dead b lt d) dead11 fresh11 next11
  have RX : Reach P o (St m k (F resizeFn_3 L 2 1)) (St m11 k11 (F resizeFn_3 L7 2 18)) :=
    (Reach.one st1).trans R2 |>.trans ⟨n3, hs3⟩ |>.step (step_resume rfl) |>.trans R4 |>.trans R5 |>.trans R6
      |>.trans R7 |>.trans R8 |>.trans R9 |>.step st10 |>.trans ⟨n11, hs11⟩ |>.step (step_resume rfl)
  have b8 : Bytes8 (t ++ List.replicate (c - t.length) f) := fun x hx => by
    rcases List.mem_append.1 hx with hx | hx
    · exact S.bytes x hx
    · rw [List.eq_of_mem_replicate hx]; exact fl
  have text10 : ∀ i (h : i < (t ++ List.replicate (c - t.length) f).length),
      ByteAt (m9.endBlock m.next) pb off s1 i (sbyte (t ++ List.replicate (c - t.length) f)[i]) := fun i h => by
    refine ⟨bst, ost, d10, ?_⟩
    by_cases lt : i < t.length
    · rw [List.getElem_append_left lt]; exact tx10 i lt
    · simp only [List.length_append, List.length_replicate] at h
      rw [List.getElem_append_right (by omega), List.getElem_replicate, show ost + i = ost + t.length + (i - t.length) by omega]
      exact fl10 _ (by omega)
  have SX := (sized_of_setSize sh10' I10.fresh hle' hc KO11 sh11 nul11 hh3 hsz3 rep'.sized b8 text10).strAt
    (by rw [hsz3]; simp; omega)
  refine ⟨m11, k11, L7, RX, I11, ?_, SX, fun b ow => ?_, ?_, ?_, fun b lt d => ?_⟩
  · have bnd : ∀ (l : List Nat) (i v : Nat), (∀ y ∈ l, y ∈ L ∨ m.next ≤ y) → m.next ≤ v →
        ∀ y ∈ l.set i v, y ∈ L ∨ m.next ≤ y :=
      fun l i v h hv y hy => (mem_set_or hy).elim (h y) (fun e => Or.inr (e ▸ hv))
    have := W3.next
    rw [← hL7, ← hL6, ← hL5, ← hL4, ← hL3, ← hL2, ← hL1]
    exact bnd _ _ _ (bnd _ _ _ (bnd _ _ _ (bnd _ _ _ (bnd _ _ _ (bnd _ _ _ (bnd _ _ _ (fun y h => Or.inl h)
      (by omega)) (by omega)) (by omega)) (by omega)) (by omega)) (by omega)) (by omega)
  · cases hs : s0.heap
    · exact absurd ow (str_no_owns S hs b)
    · rcases bpb with ⟨hs', -⟩ | ⟨-, owb, rfl, ne⟩
      · rw [hs] at hs'; cases hs'
      · rw [owns_unique ow owb]
        unfold Owns at owb ⊢
        rw [KO11.read pb _ 0 _ (by rw [hn10]; omega) id (outC _ _ (fun h => by rw [e1h, hs] at h; cases h)
          (fun _ => by rw [TbcHeap.Lowered.BoxInt.ptr_width]; omega)),
          rdC pb (off + 8) .ptr (Or.inl rfl) fun e => absurd e.symm ne]
        exact owb
  · rw [KO11.read pb _ 0 _ (by rw [hn10]; omega) id (outC _ _ (fun _ => by rw [TbcHeap.Lowered.BoxInt.ptr_width]; omega)
      (fun _ => by rw [TbcHeap.Lowered.BoxInt.ptr_width]; omega)),
      rdC pb off .ptr (Or.inl rfl) fun e => by
        rcases bpb with ⟨-, -, rfl⟩ | ⟨-, -, -, ne⟩
        · exact Or.inl (by show off + 8 ≤ off + 8 + t.length; omega)
        · exact absurd e.symm ne]
  · have := W3.next
    simp only [Mem.endBlock_next] at hn10 next11
    omega
  · have hn3' := W3.next
    have d1 := (KO1 []).dead b (by omega) d
    have d2 := KO2.dead b (by omega) d1
    have d3 := W3.keeps.dead b (by omega) d2
    have d4 := KO4.dead b (by omega) d3
    have d5 := KO5.dead b (by omega) d4
    have d6 := KO6.dead b (by omega) d5
    have d7 := KO7.dead b (by omega) d6
    have d8 := KO8.dead b (by omega) d7
    have d9 : (m9.blocks b).alive = false := by rw [al9]; exact d8
    have d10 : ((m9.endBlock m.next).blocks b).alive = false := by
      by_cases e : b = m.next
      · subst e; simp [Mem.endBlock]
      · rw [Mem.endBlock_other _ e]; exact d9
    exact KO11.dead b (by rw [hn10]; omega) d10

/-! ## `pop()` -/

/-- The stores into the 2 bytes at `this`: `+j`, inside them. -/
private theorem inside2 {rb ro : Nat} {rt : Tag} (j : Nat) (ty : MemTy) (h : j + ty.width ≤ 2) :
    ∀ pb poff pt qb qoff qt, Value.ptr rb ro rt = .ptr pb poff pt → Value.ptr rb (ro + j) rt = .ptr qb qoff qt →
      pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + 2 := by
  intro pb poff pt qb qoff qt hp hq
  cases hp; cases hq
  exact ⟨rfl, by omega, by omega⟩

set_option maxHeartbeats 1600000 in
/-- `Option<char>(None)`: the `char` 0 and `full_` false. -/
theorem none_correct (P : Program) : ∀ r, Triple P OptionFn_4 (NonePre r) (NonePost r) := by
  intro r orc m vs k ⟨fresh, hvs, w, fits⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have fit : ro + 2 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have acc : OptionFn_4.accepts [.ptr rb ro rt] = true := by simp [Func.accepts, OptionFn_4, MemTy.admits]
  have v0 : Val (m.allocLocals OptionFn_4.locals [.ptr rb ro rt]).1 (F OptionFn_4 (List.range' m.next 3) 0 0) 0
      m.next .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have I0 : Inv [(.ptr rb ro rt, 2)] (fun _ => False) m (m.allocLocals OptionFn_4.locals [.ptr rb ro rt]).1
      (List.range' m.next 3) := Inv.enter fresh
  have nextE : (m.allocLocals OptionFn_4.locals [.ptr rb ro rt]).1.next = m.next + 3 := by rw [enter_next]; rfl
  have bE0 : (m.allocLocals OptionFn_4.locals [.ptr rb ro rt]).1.blocks rb = m.blocks rb := enter_low rlt
  rw [enter_call k acc]
  change Fin P orc (St _ k (F OptionFn_4 (List.range' m.next 3) 0 0)) (NonePost (.ptr rb ro rt) m _)
  generalize (m.allocLocals OptionFn_4.locals [.ptr rb ro rt]).1 = mE at v0 I0 nextE bE0 ⊢
  generalize hL0 : List.range' m.next 3 = L0 at v0 I0 ⊢
  have l0 : ∀ x, x < 3 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  -- `live 1`, the `None`; `live 2`, its address.
  obtain ⟨m1, st1, -, -, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := OptionFn_4) (b := 0) (i := 0)
    I0 rfl (l0 1 (by decide)) rfl
  generalize hL1 : L0.set 1 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 1 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have len : 1 < L0.length := Nat.lt_of_not_le fun hh => by
    have := l0 1 (by decide); rw [List.getElem?_eq_none hh] at this; cases this
  have l11 : L1[1]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self len
  obtain ⟨m2, R2, -, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := OptionFn_4) (b := 0) (i := 1)
    (x := 2) (ty := .ptr) (rv := .use (.addr 1)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 2 (by decide)]; exact l0 2 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 2 m1.next)[1]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l11]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 2 m1.next = L2 at R2 I2
  have v02 : Val m2 (F OptionFn_4 L2 0 3) 0 m.next .ptr (.ptr rb ro rt) :=
    vmv v0 (by rw [← hL2, List.getElem?_set_ne (by decide), g1 0 (by decide)])
      (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have bE : m2.blocks rb = m.blocks rb := by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega), bE0]
  have wE : m2.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq bE w
  -- `value_ = 0`.
  have off0 : m2.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := m2) (t := rt) 0 wE.alive (by rw [bE]; omega)
  obtain ⟨m3, hs3, w3, rd3, sz3, n3, o3⟩ := store_canWrite wE (ty := i8) (v := .int 0) (by rw [bE]; simp [MemTy.width]; omega) rfl
  have st3 : P.step orc (St m2 k (F OptionFn_4 L2 0 3)) = St m3 k (F OptionFn_4 L2 0 4) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v02.loc v02.own v02.read off0 hs3))
  have I3 := I2.store hs3 (List.mem_singleton_self _) (inside2 0 i8 (by decide)) ⟨_, _, _, rfl⟩
  have v03 : Val m3 (F OptionFn_4 L2 0 4) 0 m.next .ptr (.ptr rb ro rt) := vmv v02 rfl (o3 _ (by omega))
  -- `full_ = false`.
  have off1 : m3.offset (.ptr rb ro rt) ((1 : Nat) : Int) 1 = .ok (.ptr rb (ro + 1) rt) :=
    offset_in 1 w3.alive (by rw [sz3, bE]; omega)
  obtain ⟨m4, hs4, w4, rd4, sz4, n4, o4⟩ := store_canWrite (w3.move (ro + 1)) (ty := bool) (v := .int 0)
    (by rw [sz3, bE]; simp [MemTy.width]; omega) rfl
  have st4 : P.step orc (St m3 k (F OptionFn_4 L2 0 4)) = St m4 k (F OptionFn_4 L2 0 5) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v03.loc v03.own v03.read off1 hs4))
  have I4 := I3.store hs4 (List.mem_singleton_self _) (inside2 1 bool (by decide)) ⟨_, _, _, rfl⟩
  have st5 : P.step orc (St m4 k (F OptionFn_4 L2 0 5)) =
      { mem := m4.release (F OptionFn_4 L2 0 5), made := k, stack := [], status := .ret none } := step_ret_none' rfl
  have R : Reach P orc (St mE k (F OptionFn_4 L0 0 0)) _ :=
    (Reach.one st1).trans R2 |>.step st3 |>.step st4 |>.step st5
  obtain ⟨kF, freshF, deadF, nextF⟩ := I4.release (fr := F OptionFn_4 L2 0 5) rfl
  have bF : (m4.release (F OptionFn_4 L2 0 5)).blocks rb = m4.blocks rb := release_low (fr := F OptionFn_4 L2 0 5) I4.above rlt
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨?_, fun c e => by cases e⟩,
    ⟨kF.single, canWrite_of_block_eq bF (w4.move ro), freshF, nextF, deadF⟩⟩
  rw [Value.shift, read_of_block_eq bF]; exact rd4

set_option maxHeartbeats 1600000 in
/-- `Option<char>(const char&&)`: the `char` and `full_` true. -/
theorem some_correct (P : Program) : ∀ r q c, Triple P OptionFn_5 (SomePre r q c) (SomePost r c) := by
  intro r q c orc m vs k ⟨fresh, hvs, w, fits, ⟨qb, qo, hq, oq⟩, rq⟩
  subst hvs hq
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have qlt : qb < m.next := own_lt oq fresh
  have fit : ro + 2 ≤ (m.blocks rb).size := fits rb ro rt rfl
  have acc : OptionFn_5.accepts [.ptr rb ro rt, .ptr qb qo 0] = true := by
    simp [Func.accepts, OptionFn_5, MemTy.admits]
  have v0 : Val (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1 (F OptionFn_5 (List.range' m.next 2) 0 0) 0
      m.next .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1 (F OptionFn_5 (List.range' m.next 2) 0 0) 1
      (m.next + 1) .ptr (.ptr qb qo 0) := enter_param rfl rfl
  have I0 : Inv [(.ptr rb ro rt, 2)] (fun _ => False) m (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1
      (List.range' m.next 2) := Inv.enter fresh
  have nextE : (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1.next = m.next + 2 := by rw [enter_next]; rfl
  have bE : (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1.blocks rb = m.blocks rb := enter_low rlt
  have qE : (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1.blocks qb = m.blocks qb := enter_low qlt
  rw [enter_call k acc]
  change Fin P orc (St _ k (F OptionFn_5 (List.range' m.next 2) 0 0)) (SomePost (.ptr rb ro rt) c m _)
  generalize (m.allocLocals OptionFn_5.locals [.ptr rb ro rt, .ptr qb qo 0]).1 = mE at v0 v1 I0 nextE bE qE ⊢
  generalize hL0 : List.range' m.next 2 = L0 at v0 v1 I0 ⊢
  have wE : mE.CanWrite (.ptr rb ro rt) := canWrite_of_block_eq bE w
  -- `value_ = *q`.
  have off0 : mE.offset (.ptr rb ro rt) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro rt) := by
    simpa using offset_in (m := mE) (t := rt) 0 wE.alive (by rw [bE]; omega)
  have hi8 : (i8 : MemTy).admits (.int (sbyte c)) = true := by
    have := read_holds (show m.read (.ptr qb qo 0) (.int ⟨8, true⟩) = some (.int (sbyte c)) from rq)
    simpa [MemTy.admits] using this
  obtain ⟨m1, hs1, w1, rd1, sz1, n1, o1⟩ := store_canWrite wE (ty := i8) (v := .int (sbyte c))
    (by rw [bE]; simp [MemTy.width]; omega) hi8
  have opq : mE.operand (F OptionFn_5 L0 0 0) (.copy (.«at» 1 0 i8)) = .ok (mE, .int (sbyte c)) :=
    op_at v1 (Mem.Own.of_block_eq qE oq) (by rw [Nat.add_zero, read_of_block_eq qE]; exact rq)
  have st1 : P.step orc (St mE k (F OptionFn_5 L0 0 0)) = St m1 k (F OptionFn_5 L0 0 1) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use opq) (write_at v0.loc v0.own v0.read off0 hs1))
  have I1 := I0.store hs1 (List.mem_singleton_self _) (inside2 0 i8 (by decide)) ⟨_, _, _, rfl⟩
  have v01 : Val m1 (F OptionFn_5 L0 0 1) 0 m.next .ptr (.ptr rb ro rt) := vmv v0 rfl (o1 _ (by omega))
  -- `full_ = true`.
  have off1 : m1.offset (.ptr rb ro rt) ((1 : Nat) : Int) 1 = .ok (.ptr rb (ro + 1) rt) :=
    offset_in 1 w1.alive (by rw [sz1, bE]; omega)
  obtain ⟨m2, hs2, w2, rd2, sz2, n2, o2⟩ := store_canWrite (w1.move (ro + 1)) (ty := bool) (v := .int 1)
    (by rw [sz1, bE]; simp [MemTy.width]; omega) rfl
  have st2 : P.step orc (St m1 k (F OptionFn_5 L0 0 1)) = St m2 k (F OptionFn_5 L0 0 2) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v01.loc v01.own v01.read off1 hs2))
  have I2 := I1.store hs2 (List.mem_singleton_self _) (inside2 1 bool (by decide)) ⟨_, _, _, rfl⟩
  have st3 : P.step orc (St m2 k (F OptionFn_5 L0 0 2)) =
      { mem := m2.release (F OptionFn_5 L0 0 2), made := k, stack := [], status := .ret none } := step_ret_none' rfl
  obtain ⟨kF, freshF, deadF, nextF⟩ := I2.release (fr := F OptionFn_5 L0 0 2) rfl
  have bF : (m2.release (F OptionFn_5 L0 0 2)).blocks rb = m2.blocks rb := release_low (fr := F OptionFn_5 L0 0 2) I2.above rlt
  refine ((Reach.one st1).step st2 |>.step st3).done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨?_, fun c' e => ?_⟩,
    ⟨kF.single, canWrite_of_block_eq bF (w2.move ro), freshF, nextF, deadF⟩⟩
  · rw [Value.shift, read_of_block_eq bF]; exact rd2
  · cases e
    rw [read_of_block_eq bF, read_store_disjoint hs2 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]
    exact rd1

set_option maxHeartbeats 4000000 in
/-- `string_view::back()`: `!empty()`, then `data() + (size() - 1)`. -/
theorem back_correct (P : Program) (found_e : P.find emptyFn_4.name = some emptyFn_4) :
    ∀ r b o tg n, Triple P backFn_2 (BackPre r b o tg n) (BackPost b o tg n) := by
  intro r b o tg n orc m vs k ⟨⟨fresh, hvs, can, rp, rn⟩, ob, fitb, rb, ro, hr, orb⟩
  subst hvs hr
  have rlt : rb < m.next := own_lt orb fresh
  have blt : b < m.next := own_lt ob fresh
  have nlt : n < 2 ^ 64 := by
    have := read_holds rn
    simp [TbcCore.IntTy.holds] at this; omega
  have rn' : m.read (.ptr rb (ro + 8) 0) u64 = some (.int n) := rn
  have acc : backFn_2.accepts [.ptr rb ro 0] = true := by simp [Func.accepts, backFn_2, MemTy.admits]
  have v0 : Val (m.allocLocals backFn_2.locals [.ptr rb ro 0]).1 (F backFn_2 (List.range' m.next 7) 0 0) 0
      m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals backFn_2.locals [.ptr rb ro 0]).1 (List.range' m.next 7) :=
    Inv.enter fresh
  have nextE : (m.allocLocals backFn_2.locals [.ptr rb ro 0]).1.next = m.next + 7 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F backFn_2 (List.range' m.next 7) 0 0)) (BackPost b o tg n m _)
  generalize (m.allocLocals backFn_2.locals [.ptr rb ro 0]).1 = mE at v0 I0 nextE ⊢
  generalize hL0 : List.range' m.next 7 = L0 at v0 I0 ⊢
  have l0 : ∀ x, x < 7 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have facts : ∀ {mX : Mem} {L' : List Nat}, Inv [] (fun _ => False) m mX L' →
      mX.Own rb ∧ mX.Own b ∧ o + n ≤ (mX.blocks b).size ∧ mX.read (.ptr rb (ro + 0) 0) .ptr = some (.ptr b o tg) ∧
        mX.read (.ptr rb (ro + 8) 0) u64 = some (.int n) := fun I' =>
    ⟨I'.keeps.owned rb rlt id orb, I'.keeps.owned b blt id ob, by rw [(I'.keeps.root b _ blt id ob.root).2.1]; exact fitb,
      by rw [I'.keeps.read rb _ 0 _ rlt id (by simp)]; exact rp, by rw [I'.keeps.read rb _ 0 _ rlt id (by simp)]; exact rn'⟩
  have factsE : ∀ {mX m1 : Mem} {L' : List Nat} {b0 : Nat}, Inv [] (fun _ => False) m mX L' → m.next ≤ b0 →
      (∀ c, c ≠ b0 → c ≠ mX.next → m1.blocks c = mX.blocks c) →
      m1.Own rb ∧ m1.Own b ∧ o + n ≤ (m1.blocks b).size ∧ m1.read (.ptr rb (ro + 0) 0) .ptr = some (.ptr b o tg) ∧
        m1.read (.ptr rb (ro + 8) 0) u64 = some (.int n) := fun I' hb0 e => by
    have hn := I'.next
    obtain ⟨a1, a2, a3, a4, a5⟩ := facts I'
    have er := e rb (by omega) (by omega)
    have eb := e b (by omega) (by omega)
    exact ⟨Mem.Own.of_block_eq er a1, Mem.Own.of_block_eq eb a2, by rw [eb]; exact a3, by rw [read_of_block_eq er]; exact a4,
      by rw [read_of_block_eq er]; exact a5⟩
  -- `live 1`, `empty()` into it.
  obtain ⟨m1, k1, R1, v1, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (fn := backFn_2) (b := 0) (i := 0)
    (x := 1) (ty := bool) (U := .int (if n = 0 then 1 else 0)) (vs := [.ptr rb ro 0]) I0 rfl (l0 1 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 1 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_e (viewEmpty_correct P (.ptr rb ro 0) (.ptr b o tg) n)
    (fun m' I' _ => by
      obtain ⟨a1, -, -, a4, a5⟩ := facts I'
      exact ⟨I'.fresh, rfl, a1.root.canRead ro, by simpa using a4, a5⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (by split <;> rfl)
  generalize hL1 : L0.set 1 mE.next = L1 at R1 v1 I1
  have g1 : ∀ y, y ≠ 1 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  -- `live 2`, `!empty` into it; `live 3`, its cast.
  obtain ⟨m2, R2, v2, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := backFn_2) (b := 0) (i := 2)
    (x := 2) (ty := bool) (rv := .binop .eq ⟨1, false⟩ (.copy (.var 1)) (.const 0)) (v := .int (if n = 0 then 0 else 1))
    I1 rfl (by rw [g1 2 (by decide)]; exact l0 2 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L1.set 2 m1.next) (b' := 0) (i' := 3) v1 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (int_const 0) (by split <;> rfl))
    (by split <;> rfl)
  generalize hL2 : L1.set 2 m1.next = L2 at R2 v2 I2
  have g2 : ∀ y, y ≠ 2 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m3, R3, v3, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := backFn_2) (b := 0) (i := 4)
    (x := 3) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 2))) (v := .int (if n = 0 then 0 else 1))
    I2 rfl (by rw [g2 3 (by decide), g1 3 (by decide)]; exact l0 3 (by decide)) rfl rfl
    (fun m' e => rvalue_cast_eq
      (vmv (L' := L2.set 3 m2.next) (b' := 0) (i' := 5) v2 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (by split <;> rfl))
    (by split <;> rfl)
  generalize hL3 : L2.set 3 m2.next = L3 at R3 v3 I3
  have g3 : ∀ y, y ≠ 3 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v03 : Val m3 (F backFn_2 L3 0 6) 0 m.next .ptr (.ptr rb ro 0) :=
    vmv v01 (by rw [g3 0 (by decide), g2 0 (by decide)]) (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have R : Reach P orc (St mE k (F backFn_2 L0 0 0)) (St m3 k1 (F backFn_2 L3 0 6)) := R1.trans R2 |>.trans R3
  by_cases z : n = 0
  · -- Empty: the hardened check traps.
    have stB : P.step orc (St m3 k1 (F backFn_2 L3 0 6)) = St m3 k1 (F backFn_2 L3 1 0) := by
      rw [step_branch' rfl v3.int]; simp [z]
    have stT : P.step orc (St m3 k1 (F backFn_2 L3 1 0)) =
        { mem := m3, made := k1, stack := [F backFn_2 L3 1 0], status := .trap } := step_trap' rfl
    exact (R.step stB |>.step stT).done (r := .trap) ⟨by simp, rfl⟩ ⟨z, I3.keeps.all⟩
  · have stB : P.step orc (St m3 k1 (F backFn_2 L3 0 6)) = St m3 k1 (F backFn_2 L3 2 0) := by
      rw [step_branch' rfl v3.int]; simp [z]
    have v03' : Val m3 (F backFn_2 L3 2 0) 0 m.next .ptr (.ptr rb ro 0) := v03.retarget rfl rfl
    -- `live 4`, `1`; `live 5`, `size - 1`; `live 6`, `data + (size - 1)`.
    obtain ⟨m4, R4, v4, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := backFn_2) (b := 2) (i := 0)
      (x := 4) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I3 rfl
      (by rw [g3 4 (by decide), g2 4 (by decide), g1 4 (by decide)]; exact l0 4 (by decide)) rfl rfl
      (fun _ _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
    generalize hL4 : L3.set 4 m3.next = L4 at R4 v4 I4
    have g4 : ∀ y, y ≠ 4 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    have hn3 := I3.next
    have v04 : Val m4 (F backFn_2 L4 2 2) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v03' (g4 0 (by decide)) (e4 _ (by omega) (by omega))
    obtain ⟨m5, R5, v5, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := backFn_2) (b := 2) (i := 2)
      (x := 5) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.«at» 0 8 u64)) (.copy (.var 4)))
      (v := .int ((n - 1 : Nat) : Int)) I4 rfl
      (by rw [g4 5 (by decide), g3 5 (by decide), g2 5 (by decide), g1 5 (by decide)]; exact l0 5 (by decide)) rfl rfl
      (fun m' e => by
        obtain ⟨a1, -, -, -, a5⟩ := factsE I4 (b0 := m.next + 5) (by omega) e
        have ev0 := vmv (L' := L4.set 5 m4.next) (b' := 2) (i' := 3) v04 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have ev4 := vmv (L' := L4.set 5 m4.next) (b' := 2) (i' := 3) v4 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        exact rvalue_binop' (int_of_operand (op_at ev0 a1 a5)) ev4.int
          (TbcHeap.Lowered.VecInt.sub_eval (a := n) (b := 1) nlt (by omega)))
      (holds64 (by omega))
    generalize hL5 : L4.set 5 m4.next = L5 at R5 v5 I5
    have g5 : ∀ y, y ≠ 5 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
    have hn4 := I4.next
    have v05 : Val m5 (F backFn_2 L5 2 4) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v04 (g5 0 (by decide)) (e5 _ (by omega) (by omega))
    obtain ⟨m6, R6, v6, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := backFn_2) (b := 2) (i := 4)
      (x := 6) (ty := .ptr) (rv := .offset (.copy (.«at» 0 0 .ptr)) (.copy (.var 5)) 1)
      (v := .ptr b (o + (n - 1)) tg) I5 rfl
      (by rw [g5 6 (by decide), g4 6 (by decide), g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]
          exact l0 6 (by decide)) rfl rfl
      (fun m' e => by
        obtain ⟨a1, a2, a3, a4, -⟩ := factsE I5 (b0 := m.next + 6) (by omega) e
        have ev0 := vmv (L' := L5.set 6 m5.next) (b' := 2) (i' := 5) v05 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have ev5 := vmv (L' := L5.set 6 m5.next) (b' := 2) (i' := 5) v5 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        exact rvalue_offset' (op_at ev0 a1 a4) ev5.int (offset_in (n - 1) a2.1 (by omega)))
      rfl
    generalize hL6 : L5.set 6 m5.next = L6 at R6 v6 I6
    have st7 : P.step orc (St m6 k1 (F backFn_2 L6 2 6)) =
        { mem := m6.release (F backFn_2 L6 2 6), made := k1, stack := [], status := .ret (some (.ptr b (o + (n - 1)) tg)) } :=
      step_ret' rfl v6.operand
    obtain ⟨kF, freshF, deadF, nextF⟩ := I6.release (fr := F backFn_2 L6 2 6) rfl
    exact (R.step stB |>.trans R4 |>.trans R5 |>.trans R6 |>.step st7).done (r := .ret (some (.ptr b (o + (n - 1)) tg)))
      ⟨rfl, rfl⟩ ⟨by omega, rfl, Loads.of_all kF.all freshF nextF deadF⟩

/-- What `data()` points to: the storage's first byte, in a block reached only through its root, the
`String`'s own or the one it owns, from which the text reads. -/
theorem dataOf_text {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value} (h : StrAt m pb off s t)
    (d : DataOf m pb off s p) : ∃ b o, p = .ptr b o 0 ∧ m.Own b ∧ o + t.length + 1 ≤ (m.blocks b).size ∧
      (b = pb ∨ Owns m pb off b) ∧ ∀ i (hi : i < t.length), m.read (.ptr b (o + i) 0) i8 = some (.int (sbyte t[i])) := by
  have sz := h.rep.1
  have le := h.rep.2.1
  rcases d with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
  · obtain ⟨-, ht, -⟩ := h.repr.resolve_right fun h' => by rw [h'.1] at hs; cases hs
    have cap := h.rep.2.2.1 hs
    simp only [TbcDs.Str.inline] at cap
    exact ⟨pb, off + 8, rfl, h.own, by have := h.fits; omega, Or.inl rfl, ht.1⟩
  · obtain ⟨-, -, -, hb', -, r8, -, -, ht⟩ := h.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    obtain rfl := owns_unique ow r8
    exact ⟨hb, 0, rfl, ht.own, by rw [ht.size]; omega, Or.inr ow, ht.text.1⟩

set_option maxHeartbeats 16000000 in
/-- `pop()`: empty, `Option(none)`; else the last byte through `view().back()`, `setSize(size - 1)`, and
`Option(last)`. -/
theorem pop_correct (P : Program)
    (found_sz : P.find sizeFn_2.name = some sizeFn_2) (found_v : P.find viewFn_2.name = some viewFn_2)
    (found_bk : P.find backFn_2.name = some backFn_2) (found_ss : P.find setSizeFn.name = some setSizeFn)
    (found_no : P.find OptionFn_4.name = some OptionFn_4) (found_so : P.find OptionFn_5.name = some OptionFn_5)
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_v : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_bk : ∀ r b o tg n, Triple P backFn_2 (BackPre r b o tg n) (BackPost b o tg n))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n))
    (spec_no : ∀ r, Triple P OptionFn_4 (NonePre r) (NonePost r))
    (spec_so : ∀ r q c, Triple P OptionFn_5 (SomePre r q c) (SomePost r c)) :
    ∀ r pb off s t, Triple P popFn_2 (PopPre r pb off s t) (PopPost r pb off s t) := by
  intro r pb off s t orc m vs k ⟨fresh, hvs, h, ⟨rb, ro, nr, hr, root, fitr, nep, neh⟩, g, hg⟩
  subst hvs hr
  have plt := h.lt fresh
  have rlt : rb < m.next := Nat.lt_of_not_le fun le => by have := root.1; rw [fresh rb le] at this; cases this
  have sz := h.rep.1
  have szlt := str_size_lt h
  have acc : popFn_2.accepts [.ptr rb ro 0, .ptr pb off 0] = true := by simp [Func.accepts, popFn_2, MemTy.admits]
  have v0 : Val (m.allocLocals popFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1 (F popFn_2 (List.range' m.next 12) 0 0) 0
      m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals popFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1 (F popFn_2 (List.range' m.next 12) 0 0) 1
      (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals popFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (List.range' m.next 12) := Inv.enter fresh
  have nextE : (m.allocLocals popFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1.next = m.next + 12 := by
    rw [enter_next]; rfl
  have gE : (m.allocLocals popFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1.globals = m.globals :=
    TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  rw [enter_call k acc]
  change Fin P orc (St _ k (F popFn_2 (List.range' m.next 12) 0 0)) (PopPost (.ptr rb ro 0) pb off s t m _)
  generalize (m.allocLocals popFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1 = mE at v0 v1 I0 nextE gE ⊢
  generalize hL0 : List.range' m.next 12 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 12 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have rootI : ∀ {mX : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m mX L' →
      mX.Root rb nr := fun I' => I'.keeps.root rb nr rlt id root
  -- `live 2`, `size()` into it.
  obtain ⟨m1, k1, R1, v2, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (fn := popFn_2) (b := 0) (i := 0)
    (x := 2) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I0 rfl (l0 2 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (holds64 (by omega))
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  have v11 := vmvO (L' := L1) (b' := 0) (i' := 2) v1 (g1 1 (by decide)) KO1 (by omega) (by omega)
  -- `live 3`, `0`; `live 4`, `size == 0`.
  obtain ⟨m2, R2, v3, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := popFn_2) (b := 0) (i := 2)
    (x := 3) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int ((0 : Nat) : Int)) I1 rfl
    (by rw [g1 3 (by decide)]; exact l0 3 (by decide)) rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v22 : Val m2 (F popFn_2 L2 0 4) 2 mE.next u64 (.int s.size) := vmv v2 (g2 2 (by decide)) (e2 _ (by omega) (by omega))
  obtain ⟨m3, R3, v4, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := popFn_2) (b := 0) (i := 4)
    (x := 4) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 3)))
    (v := .int (if s.size = 0 then 1 else 0)) I2 rfl
    (by rw [g2 4 (by decide), g1 4 (by decide)]; exact l0 4 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L2.set 4 m2.next) (b' := 0) (i' := 5) v22 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L2.set 4 m2.next) (b' := 0) (i' := 5) v3 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.eq_eval (by omega) (by decide)))
    (by split <;> rfl)
  generalize hL3 : L2.set 4 m2.next = L3 at R3 v4 I3
  have g3 : ∀ y, y ≠ 4 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have mv3 : ∀ {y c ty v}, Val m1 (F popFn_2 L1 0 2) y c ty v → y ≠ 3 → y ≠ 4 → c ≠ m.next + 3 → c ≠ m.next + 4 →
      c ≠ m1.next → c ≠ m2.next → Val m3 (F popFn_2 L3 0 6) y c ty v := fun hv a b n3' n4' x1 x2 =>
    vmv hv (by rw [g3 _ b, g2 _ a]) (by rw [e3 _ n4' x2, e2 _ n3' x1])
  have v03 := mv3 v01 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
  have v13 := mv3 v11 (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
  have v23 : Val m3 (F popFn_2 L3 0 6) 2 mE.next u64 (.int s.size) :=
    vmv v22 (g3 2 (by decide)) (e3 _ (by omega) (by omega))
  have R : Reach P orc (St mE k (F popFn_2 L0 0 0)) (St m3 k1 (F popFn_2 L3 0 6)) := R1.trans R2 |>.trans R3
  have lg : ∀ y, 5 ≤ y → y < 12 → L3[y]? = some (m.next + y) := fun y a b => by
    rw [g3 y (by omega), g2 y (by omega), g1 y (by omega)]; exact l0 y b
  have hn3 := I3.next
  by_cases z : s.size = 0
  · -- Empty: `Option(none)`.
    have t0 : t = [] := List.eq_nil_of_length_eq_zero (by omega)
    subst t0
    have stB : P.step orc (St m3 k1 (F popFn_2 L3 0 6)) = St m3 k1 (F popFn_2 L3 1 0) := by
      rw [step_branch' rfl v4.int]; simp [z]
    obtain ⟨m4, st4, sl5, I4, n4, e4, -⟩ := live_val (P := P) (o := orc) (k := k1) (fn := popFn_2) (b := 1) (i := 0)
      (ty := .ptr) I3 rfl (lg 5 (by decide) (by decide)) rfl
    generalize hL4 : L3.set 5 m3.next = L4 at st4 sl5 I4
    have hg4 : m4.globals = m.globals := by
      obtain ⟨n', hn'⟩ := (R.step stB).step st4
      have := TbcHeap.Lowered.MapInt.bits_run_globals (P := P) (o := orc) n' (St mE k (F popFn_2 L0 0 0))
      rw [hn'] at this
      exact this.trans gE
    obtain ⟨m5, hw5, -, o5, n5, f5, a5⟩ := sl5.store (v := .ptr g 0 0) rfl
    have hrv : m4.rvalue (F popFn_2 L4 1 1) (.use (.global noneGlobal.name)) = .ok (m4, .ptr g 0 0) := by
      simp [Mem.rvalue, Mem.operand, hg4, hg, Res.ofOption]
    have st5 : P.step orc (St m4 k1 (F popFn_2 L4 1 1)) = St m5 k1 (F popFn_2 L4 1 2) :=
      step_stmt rfl (by simp) (exec_assign hrv hw5)
    have I5 : Inv [] (fun _ => False) m m5 L4 := I4.local_ (fun b lt => o5 b (by omega)) (f5 I4.fresh) a5 (by omega)
    have v05 : Val m5 (F popFn_2 L4 1 2) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v03 (by rw [← hL4, List.getElem?_set_ne (by decide)]) (by rw [o5 _ (by omega), e4 _ (by omega) (by omega)])
    have root5 := rootI I5
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k1 (F popFn_2 L4 1 2)) (spec_no (.ptr rb ro 0))
      rfl rfl rfl (by simp only [Mem.operands, v05.operand, Res.ok_bind, Res.pure_eq]) found_no
      ⟨I5.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite root5 ro, fun _ _ _ e => by cases e; rw [root5.2.1]; omega⟩
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp6.elim
    | none =>
    obtain ⟨opt6, W6⟩ := hp6
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    have I6 : Inv [(.ptr rb ro 0, 2)] (fun _ => False) m m6 L4 :=
      (I5.weaken (by simp) (by simp)).call (KeepsOut.of_keeps W6.keeps ⟨2, by simp, Nat.le_refl _⟩) W6.dead W6.fresh W6.next
    have st7 : P.step orc (St m6 k6 (F popFn_2 L4 1 3)) =
        { mem := m6.release (F popFn_2 L4 1 3), made := k6, stack := [], status := .ret none } := step_ret_none' rfl
    have RF : Reach P orc (St mE k (F popFn_2 L0 0 0)) _ :=
      (R.step stB).step st4 |>.step st5 |>.trans ⟨n6, hs6⟩ |>.step (step_resume rfl) |>.step st7
    obtain ⟨KF, freshF, deadF, nextF⟩ := I6.release (fr := F popFn_2 L4 1 3) rfl
    have lowF : ∀ b, b < m.next → (m6.release (F popFn_2 L4 1 3)).blocks b = m6.blocks b :=
      fun b lt => release_low (fr := F popFn_2 L4 1 3) I6.above lt
    have S5 := h.of_keepsAll fresh I5.keeps.all
    have owns5 : ∀ b, Owns m5 pb off b → Owns m pb off b := fun b ow => by
      unfold Owns at ow ⊢; rw [← I5.keeps.read pb _ 0 _ plt id (by simp)]; exact ow
    have S6 := StrAt.of_keeps S5 I5.fresh W6.keeps (fun _ _ _ e => by cases e; exact nep.symm)
      (fun hb ow _ _ _ e => by cases e; exact (neh hb (owns5 hb ow)).symm)
    have owns6 : ∀ b, Owns m6 pb off b → Owns m pb off b := fun b ow => by
      apply owns5; unfold Owns at ow ⊢
      rw [← W6.keeps.read pb _ 0 _ (by omega) (outside_ptr 8 rfl (Or.inl nep.symm))]; exact ow
    have outR : ∀ o' ty, ∀ r ∈ [((.ptr rb ro 0 : Value), 2)], Outside r.1 r.2 pb o' ty :=
      fun o' ty => outs_cons (outside_ptr _ rfl (Or.inl nep.symm)) outs_nil
    refine RF.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s, by simp [TbcDs.Str.pop, z],
      strBlocks S6 (lowF pb plt) (fun hb ow => lowF hb (str_owns_lt h fresh hb (owns6 hb ow))), ⟨?_, fun c e => by cases e⟩,
      KF.weaken (by simp) (by simp), fun hb ow => ?_, KF.read pb off 0 .ptr plt id (outR _ _), freshF, deadF, nextF⟩
    · rw [Value.shift, read_of_block_eq (lowF rb rlt)]; exact opt6.1
    · unfold Owns at ow ⊢; rw [KF.read pb _ 0 _ plt id (outR _ _)]; exact ow
  · -- Not empty.
    have stB : P.step orc (St m3 k1 (F popFn_2 L3 0 6)) = St m3 k1 (F popFn_2 L3 2 0) := by
      rw [step_branch' rfl v4.int]; simp [z]
    have tl : 0 < t.length := by omega
    -- `live 6`, the last byte's slot.
    obtain ⟨m4, st4, sl6, I4, n4, e4, -⟩ := live_val (P := P) (o := orc) (k := k1) (fn := popFn_2) (b := 2) (i := 0)
      (ty := i8) I3 rfl (lg 6 (by decide) (by decide)) rfl
    generalize hL4 : L3.set 6 m3.next = L4 at st4 sl6 I4
    have g4 : ∀ y, y ≠ 6 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    -- `live 7`, the view; `live 8`, its address.
    obtain ⟨m5, st5, own7, size7, I5, n5, e5⟩ := live_obj (P := P) (o := orc) (k := k1) (fn := popFn_2) (b := 2) (i := 1)
      I4 rfl (by rw [g4 7 (by decide)]; exact lg 7 (by decide) (by decide)) rfl
    generalize hL5 : L4.set 7 m4.next = L5 at st5 I5
    have g5 : ∀ y, y ≠ 7 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
    have len4 : 7 < L4.length := Nat.lt_of_not_le fun hh => by
      have := lg 7 (by decide) (by decide); rw [← g4 7 (by decide), List.getElem?_eq_none hh] at this; cases this
    have l75 : L5[7]? = some m4.next := by rw [← hL5]; exact List.getElem?_set_self len4
    obtain ⟨m6, R6, v8, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := popFn_2) (b := 2) (i := 2)
      (x := 8) (ty := .ptr) (rv := .use (.addr 7)) (v := .ptr m4.next 0 0) I5 rfl
      (by rw [g5 8 (by decide), g4 8 (by decide)]; exact lg 8 (by decide) (by decide)) rfl rfl
      (fun m' _ => by
        have : (L5.set 8 m5.next)[7]? = some m4.next := by rw [List.getElem?_set_ne (by decide), l75]
        simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
    generalize hL6 : L5.set 8 m5.next = L6 at R6 v8 I6
    have g6 : ∀ y, y ≠ 8 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
    have e36 : ∀ c, c < m3.next → c ≠ m.next + 6 → c ≠ m.next + 7 → c ≠ m.next + 8 → m6.blocks c = m3.blocks c :=
      fun c lt a b' d => by rw [e6 c d (by omega), e5 c b' (by omega), e4 c a (by omega)]
    have v06 : Val m6 (F popFn_2 L6 2 4) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v03 (by rw [g6 0 (by decide), g5 0 (by decide), g4 0 (by decide)]) (e36 _ (by omega) (by omega) (by omega) (by omega))
    have v16 : Val m6 (F popFn_2 L6 2 4) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      vmv v13 (by rw [g6 1 (by decide), g5 1 (by decide), g4 1 (by decide)]) (e36 _ (by omega) (by omega) (by omega) (by omega))
    have v26 : Val m6 (F popFn_2 L6 2 4) 2 mE.next u64 (.int s.size) :=
      vmv v23 (by rw [g6 2 (by decide), g5 2 (by decide), g4 2 (by decide)]) (e36 _ (by omega) (by omega) (by omega) (by omega))
    have sl66 : Slot m6 (F popFn_2 L6 2 4) 6 m3.next i8 :=
      smv sl6 (by rw [g6 6 (by decide), g5 6 (by decide)]) (by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
    have eb7 : m6.blocks m4.next = m5.blocks m4.next := e6 _ (by omega) (by omega)
    have own76 : m6.Own m4.next := Mem.Own.of_block_eq eb7 own7
    have size76 : (m6.blocks m4.next).size = 16 := by rw [eb7]; exact size7
    -- `view()` into the view.
    have S6 := h.of_keepsAll fresh I6.keeps.all
    have owns6 : ∀ b, Owns m6 pb off b ↔ Owns m pb off b := fun b => by
      unfold Owns; rw [I6.keeps.read pb _ 0 _ plt id (by simp)]
    have hn5 := I5.next
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := St m6 k1 (F popFn_2 L6 2 4))
      (spec_v (.ptr m4.next 0 0) pb off s t) rfl rfl rfl
      (by simp only [Mem.operands, v8.operand, v16.operand, Res.ok_bind, Res.pure_eq]) found_v
      ⟨I6.fresh, rfl, S6, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own76.root 0,
        fun _ _ _ e => by cases e; rw [size76]; decide, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega,
        fun hb ow _ _ _ _ _ _ e e' => by
          cases e; cases e'; have := str_owns_lt h fresh hb ((owns6 hb).1 ow); omega⟩
    cases r7 with
    | trap => exact hp7.elim
    | unwind _ => exact hp7.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp7.elim
    | none =>
    obtain ⟨p, d7, rp7, rn7, S7, W7⟩ := hp7
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have hn6 := I6.next
    have K7 : KeepsAll m.next m6 m7 := fun _ _ =>
      TbcHeap.Lowered.BoxInt.Keeps.away (W7.keeps.mono hn6) fun _ _ _ e => by cases e; omega
    have I7 : Inv [] (fun _ => False) m m7 L6 :=
      I6.call' (KeepsOut.of_all K7) (fun b lt d => W7.keeps.dead b lt d) W7.dead W7.fresh W7.next
    have mv7 : ∀ {y c ty v}, Val m6 (F popFn_2 L6 2 4) y c ty v → c < m6.next → c ≠ m4.next →
        Val m7 (F popFn_2 L6 2 5) y c ty v :=
      fun hv lt ne => (hv.of_keeps W7.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
    have v07 := mv7 v06 (by omega) (by omega)
    have v17 := mv7 v16 (by omega) (by omega)
    have v27 := mv7 v26 (by omega) (by omega)
    have v87 := mv7 v8 (by omega) (by omega)
    have sl67 : Slot m7 (F popFn_2 L6 2 5) 6 m3.next i8 :=
      ((sl66.of_keepsOut (KeepsOut.of_keeps (rs := [(.ptr m4.next 0 0, 16)]) (own := fun _ => False) W7.keeps
        ⟨16, by simp, Nat.le_refl _⟩) (by omega) id)).retarget rfl rfl
    -- The storage's first byte, in the entry's terms.
    have dm : DataOf m pb off s p := by
      rcases d7 with h' | ⟨hs, hb, ow, e⟩
      · exact Or.inl h'
      · exact Or.inr ⟨hs, hb, (owns6 hb).1 ow, e⟩
    obtain ⟨b, o, rfl, ownb, fitb, borig, text⟩ := dataOf_text h dm
    have blt : b < m.next := by
      rcases borig with rfl | ow
      · exact plt
      · exact str_owns_lt h fresh b ow
    have factsB : ∀ {mX : Mem} {L' : List Nat}, Inv [] (fun _ => False) m mX L' →
        mX.Own b ∧ o + t.length + 1 ≤ (mX.blocks b).size ∧
          ∀ i (hi : i < t.length), mX.read (.ptr b (o + i) 0) i8 = some (.int (sbyte t[i])) := fun I' =>
      ⟨I'.keeps.owned b blt id ownb, by rw [(I'.keeps.root b _ blt id ownb.root).2.1]; exact fitb,
        fun i hi => by rw [I'.keeps.read b _ 0 _ blt id (by simp)]; exact text i hi⟩
    -- `live 9`, `back()` into it.
    have lg9 : L6[9]? = some (m.next + 9) := by
      rw [g6 9 (by decide), g5 9 (by decide), g4 9 (by decide)]; exact lg 9 (by decide) (by decide)
    have hn7 := I7.next
    have hW7 := W7.next
    obtain ⟨m8, k8, R8, v9, I8, KO8, lt8⟩ := live_call (P := P) (o := orc) (k := k7) (fn := popFn_2) (b := 2) (i := 5)
      (x := 9) (ty := .ptr) (U := .ptr b (o + (s.size - 1)) 0) (vs := [.ptr m4.next 0 0]) I7 rfl lg9 rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L6.set 9 m7.next) (b' := 2) (i' := 6) v87 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_bk (spec_bk (.ptr m4.next 0 0) b o 0 s.size)
      (fun m' I' e => by
        have eb : m'.blocks m4.next = m7.blocks m4.next := e _ (by omega) (by omega)
        obtain ⟨ob', fb', -⟩ := factsB I'
        refine ⟨⟨I'.fresh, rfl, canRead_of_block_eq eb W7.write.canRead, by rw [read_of_block_eq eb]; exact rp7, ?_⟩,
          ob', by omega, m4.next, 0, rfl, ?_⟩
        · rw [Value.shift, read_of_block_eq eb]; exact rn7
        · exact Mem.Own.of_block_eq eb (W7.keeps.own _ (by omega) own76))
      (fun _ r m' hp => by
        cases r with
        | ret v =>
          cases v with
          | none => exact hp.elim
          | some v => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
        | trap => exact absurd hp.1 (by omega)
        | unwind _ => exact hp.elim) rfl
    generalize hL8 : L6.set 9 m7.next = L8 at R8 v9 I8
    have g8 : ∀ y, y ≠ 9 → L8[y]? = L6[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
    -- `last = *back`.
    let c := t[t.length - 1]'(by omega)
    have sl68 : Slot m8 (F popFn_2 L8 2 7) 6 m3.next i8 :=
      smvO (L' := L8) (b' := 2) (i' := 7) sl67 (g8 6 (by decide)) KO8 (by omega) (by omega)
    obtain ⟨ob8, -, tx8⟩ := factsB I8
    have rdc : m8.read (.ptr b (o + (s.size - 1) + 0) 0) i8 = some (.int (sbyte c)) := by
      rw [Nat.add_zero, sz]; exact tx8 _ (by omega)
    obtain ⟨m9, hw9, v6, o9, n9, f9, a9⟩ := sl68.store (v := .int (sbyte c))
      (by have := read_holds rdc; simpa [MemTy.admits] using this)
    have st9 : P.step orc (St m8 k8 (F popFn_2 L8 2 7)) = St m9 k8 (F popFn_2 L8 2 8) :=
      step_stmt rfl (by simp) (exec_assign (rvalue_use (op_at v9 ob8 rdc)) hw9)
    have hn8 := I8.next
    have I9 : Inv [] (fun _ => False) m m9 L8 := I8.local_ (fun b' lt => o9 b' (by omega)) (f9 I8.fresh) a9 (by omega)
    -- `dead 7`.
    have l78 : L8[7]? = some m4.next := by rw [g8 7 (by decide), g6 7 (by decide)]; exact l75
    obtain ⟨st10, I10⟩ := step_dead (P := P) (o := orc) (k := k8) (fn := popFn_2) (b := 2) (i := 8) I9 rfl l78
    -- `live 10`, `1`; `live 11`, `size - 1`.
    obtain ⟨m11, R11, v10, I11, n11, e11⟩ := live_assign (P := P) (o := orc) (k := k8) (fn := popFn_2) (b := 2) (i := 9)
      (x := 10) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I10 rfl
      (by rw [g8 10 (by decide), g6 10 (by decide), g5 10 (by decide), g4 10 (by decide)]; exact lg 10 (by decide) (by decide))
      rfl rfl (fun _ _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
    generalize hL11 : L8.set 10 (m9.endBlock m4.next).next = L11 at R11 v10 I11
    have g11 : ∀ y, y ≠ 10 → L11[y]? = L8[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
    have n9' : (m9.endBlock m4.next).next = m9.next := Mem.endBlock_next _ _
    have e9 : ∀ c', c' ≠ m3.next → c' ≠ m4.next → (m9.endBlock m4.next).blocks c' = m8.blocks c' := fun c' n0 ne => by
      rw [Mem.endBlock_other _ ne, o9 c' n0]
    have mv11 : ∀ {y c' ty v}, Val m8 (F popFn_2 L8 2 7) y c' ty v → y ≠ 10 → c' ≠ m3.next → c' ≠ m4.next →
        c' ≠ m.next + 10 → c' ≠ m9.next → Val m11 (F popFn_2 L11 2 11) y c' ty v := fun hv a lt n1 n2 n3 =>
      vmv hv (g11 _ a) (by rw [e11 _ n2 (by rw [n9']; exact n3), e9 _ lt n1])
    have hn8' : m.next + 12 ≤ m8.next := by omega
    have v2' := vmvO (L' := L8) (b' := 2) (i' := 7) v27 (g8 2 (by decide)) KO8 (by omega) (by omega)
    have v211 := mv11 v2' (by decide) (by omega) (by omega) (by omega) (by omega)
    obtain ⟨m12, R12, v11', I12, n12, e12⟩ := live_assign (P := P) (o := orc) (k := k8) (fn := popFn_2) (b := 2) (i := 11)
      (x := 11) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 10)))
      (v := .int ((s.size - 1 : Nat) : Int)) I11 rfl
      (by rw [g11 11 (by decide), g8 11 (by decide), g6 11 (by decide), g5 11 (by decide), g4 11 (by decide)]
          exact lg 11 (by decide) (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L11.set 11 m11.next) (b' := 2) (i' := 12) v211 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).int
        (vmv (L' := L11.set 11 m11.next) (b' := 2) (i' := 12) v10 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).int
        (TbcHeap.Lowered.VecInt.sub_eval (a := s.size) (b := 1) (by omega) (by omega)))
      (holds64 (by omega))
    generalize hL12 : L11.set 11 m11.next = L12 at R12 v11' I12
    have g12 : ∀ y, y ≠ 11 → L12[y]? = L11[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
    have hn11 := I11.next
    have v0' := vmvO (L' := L8) (b' := 2) (i' := 7) v07 (g8 0 (by decide)) KO8 (by omega) (by omega)
    have v1' := vmvO (L' := L8) (b' := 2) (i' := 7) v17 (g8 1 (by decide)) KO8 (by omega) (by omega)
    have v012 : Val m12 (F popFn_2 L12 2 13) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv (mv11 v0' (by decide) (by omega) (by omega) (by omega) (by omega)) (g12 0 (by decide)) (e12 _ (by omega) (by omega))
    have v112 : Val m12 (F popFn_2 L12 2 13) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      vmv (mv11 v1' (by decide) (by omega) (by omega) (by omega) (by omega)) (g12 1 (by decide)) (e12 _ (by omega) (by omega))
    have v612 : Val m12 (F popFn_2 L12 2 13) 6 m3.next i8 (.int (sbyte c)) :=
      vmv (vmv (L' := L11) (b' := 2) (i' := 11) v6 (g11 6 (by decide))
        (by rw [e11 _ (by omega) (by rw [n9']; omega), Mem.endBlock_other _ (by omega)])) (g12 6 (by decide))
        (e12 _ (by omega) (by omega))
    -- `setSize(size - 1)`.
    have S12 := h.of_keepsAll fresh I12.keeps.all
    obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc) (s := St m12 k8 (F popFn_2 L12 2 13))
      (spec_ss pb off s (s.size - 1)) rfl rfl rfl
      (by simp only [Mem.operands, v112.operand, v11'.operand, Res.ok_bind, Res.pure_eq])
      found_ss ⟨I12.fresh, rfl, str_shape S12, by have := h.rep.2.1; omega⟩
    cases r13 with
    | trap => exact hp13.elim
    | unwind _ => exact hp13.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp13.elim
    | none =>
    obtain ⟨s', cs, hset, sh13, nul13, hc, KO13, fresh13, dead13, next13⟩ := hp13
    obtain ⟨k13, hs13⟩ := ha13.ret_ex
    have I13c : Inv cs (fun _ => False) m m13 L12 := (I12.weaken (by simp) (by simp)).call KO13 dead13 fresh13 next13
    have owns12 : ∀ b', Owns m12 pb off b' → Owns m pb off b' := fun b' ow => by
      unfold Owns at ow ⊢; rw [← I12.keeps.read pb _ 0 _ plt id (by simp)]; exact ow
    have hc' := hc.of_owns owns12
    obtain ⟨s'', hset', sz'', hh', hsz, -⟩ := TbcDs.Str.setSize_sized h.rep.sized (n := s.size - 1) (by have := h.rep.2.1; omega)
    rw [hset] at hset'; cases hset'
    have SZ := sized_after fresh (str_shape h) (str_owns_lt h fresh) (by have := h.rep.2.1; omega) hc' I13c.keeps
      (fun _ _ => rfl) sh13 nul13 hh' hsz sz'' (fun x hx => h.bytes x (List.mem_of_mem_take hx))
      (fun i hi => by
        have := (str_sized h).text i (by simp at hi; omega)
        simpa [List.getElem_take] using this)
    have S13 := SZ.strAt (by rw [hsz]; simp; omega)
    -- What the `String` owns after `setSize` it owned at the entry.
    have owns13 : ∀ b', Owns m13 pb off b' → Owns m pb off b' := fun b' ow => by
      cases hs : s.heap
      · exact absurd ow (str_no_owns S13 (by rw [hh', hs]) b')
      · rcases hc' with ⟨hs2, -⟩ | ⟨-, hb, owh, rfl⟩
        · rw [hs] at hs2; cases hs2
        · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := (str_shape h).repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
          unfold Owns at ow ⊢
          rw [← I13c.keeps.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
            (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))) outs_nil))]
          exact ow
    -- `Option(last)`.
    have I13 : Inv (cs ++ [(.ptr rb ro 0, 2)]) (fun _ => False) m m13 L12 := I13c.weaken (fun r hr => ⟨r.2, by simp [hr], Nat.le_refl _⟩) (fun _ h => h)
    have hn12 := I12.next
    have mv13 : ∀ {y c' ty v}, Val m12 (F popFn_2 L12 2 13) y c' ty v → m.next ≤ c' → c' < m12.next →
        Val m13 (F popFn_2 L12 2 14) y c' ty v := fun hv le lt =>
      (Val.of_keepsOut hv KO13 lt id (fun r hr => by
        rcases hc with ⟨-, rfl⟩ | ⟨-, hb, owh, rfl⟩
        · simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
          rcases hr with rfl | rfl <;> exact fun _ _ _ e => by cases e; omega
        · have := str_owns_lt h fresh hb (owns12 hb owh)
          simp only [List.mem_cons, List.not_mem_nil, or_false] at hr
          rcases hr with rfl | rfl <;> exact fun _ _ _ e => by cases e; omega)).retarget rfl rfl
    have v013 := mv13 v012 (by omega) (by omega)
    have v613 := mv13 v612 (by omega) (by omega)
    have root13 := rootI I13
    have len3 : 6 < L3.length := Nat.lt_of_not_le fun hh => by
      have := lg 6 (by decide) (by decide); rw [List.getElem?_eq_none hh] at this; cases this
    have l612 : L12[6]? = some m3.next := by
      rw [g12 6 (by decide), g11 6 (by decide), g8 6 (by decide), g6 6 (by decide), g5 6 (by decide), ← hL4]
      exact List.getElem?_set_self len3
    have ha6 : m13.operand (F popFn_2 L12 2 14) (.addr 6) = .ok (m13, .ptr m3.next 0 0) := by
      simp only [Mem.operand, l612]; rfl
    obtain ⟨n14, r14, m14, hp14, ha14⟩ := call_rule (o := orc) (s := St m13 k13 (F popFn_2 L12 2 14))
      (spec_so (.ptr rb ro 0) (.ptr m3.next 0 0) c) rfl rfl rfl
      (by simp only [Mem.operands, v013.operand, ha6, Res.ok_bind, Res.pure_eq]) found_so
      ⟨I13.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite root13 ro, fun _ _ _ e => by cases e; rw [root13.2.1]; omega,
        ⟨m3.next, 0, rfl, v613.own⟩, v613.read⟩
    cases r14 with
    | trap => exact hp14.elim
    | unwind _ => exact hp14.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp14.elim
    | none =>
    obtain ⟨opt14, W14⟩ := hp14
    obtain ⟨k14, hs14⟩ := ha14.ret_ex
    have I14 : Inv (cs ++ [(.ptr rb ro 0, 2)]) (fun _ => False) m m14 L12 :=
      I13.call (KeepsOut.of_keeps W14.keeps ⟨2, by simp, Nat.le_refl _⟩) W14.dead W14.fresh W14.next
    have stF : P.step orc (St m14 k14 (F popFn_2 L12 2 15)) =
        { mem := m14.release (F popFn_2 L12 2 15), made := k14, stack := [], status := .ret none } := step_ret_none' rfl
    have RF : Reach P orc (St mE k (F popFn_2 L0 0 0)) _ :=
      R.step stB |>.step st4 |>.step st5 |>.trans R6 |>.trans ⟨n7, hs7⟩ |>.step (step_resume rfl) |>.trans R8
        |>.step st9 |>.step st10 |>.trans R11 |>.trans R12 |>.trans ⟨n13, hs13⟩ |>.step (step_resume rfl)
        |>.trans ⟨n14, hs14⟩ |>.step (step_resume rfl) |>.step stF
    obtain ⟨KF, freshF, deadF, nextF⟩ := I14.release (fr := F popFn_2 L12 2 15) rfl
    have lowF : ∀ b', b' < m.next → (m14.release (F popFn_2 L12 2 15)).blocks b' = m14.blocks b' :=
      fun b' lt => release_low (fr := F popFn_2 L12 2 15) I14.above lt
    -- The model.
    have hbyte : s.bytes.byte (s.size - 1) = some c := by
      rw [h.rep.2.2.2.1 _ (by omega), sz]; exact List.getElem?_eq_getElem _
    have hpop : s.pop = .ok (some c, s') := by
      unfold TbcDs.Str.pop
      rw [if_neg z, TbcDs.Bytes.read_ok (by have := h.rep.2.1; omega) hbyte, Res.ok_bind, hset]
      rfl
    have hlast : t.getLast? = some c := by rw [List.getLast?_eq_getElem?]; exact List.getElem?_eq_getElem _
    -- The `String`.
    have owns14 : ∀ b', Owns m14 pb off b' → Owns m13 pb off b' := fun b' ow => by
      unfold Owns at ow ⊢
      rw [← W14.keeps.read pb _ 0 _ (by omega) (outside_ptr 8 rfl (Or.inl nep.symm))]; exact ow
    have S14 := StrAt.of_keeps S13 fresh13 W14.keeps (fun _ _ _ e => by cases e; exact nep.symm)
      (fun hb ow _ _ _ e => by cases e; exact (neh hb (owns13 hb ow)).symm)
    have SF := strBlocks S14 (lowF pb plt) (fun hb ow => lowF hb (str_owns_lt h fresh hb (owns13 hb (owns14 hb ow))))
    have capb : s.heap = false → s.size - 1 + 1 ≤ 23 := fun hs => by
      obtain ⟨-, cap, le, -⟩ := (str_shape h).repr.resolve_right fun h' => by rw [h'.1] at hs; cases hs
      omega
    refine RF.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', by rw [hlast]; exact hpop,
      by rw [List.dropLast_eq_take, ← sz]; exact SF, ?_, KF.weaken' (fun x hx => ?_) (fun _ h => h.elim),
      fun hb ow => ?_, KF.read pb off 0 .ptr plt id ?_, freshF, deadF, nextF⟩
    · rw [hlast]
      refine ⟨by rw [Value.shift, read_of_block_eq (lowF rb rlt)]; exact opt14.1, fun c' e => ?_⟩
      cases e
      rw [read_of_block_eq (lowF rb rlt)]; exact opt14.2 c rfl
    · rcases List.mem_append.1 hx with hx | hx
      · rcases hc' with ⟨hs, rfl⟩ | ⟨hs, hb, owh, rfl⟩
        · have := capb hs
          simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
          rcases hx with rfl | rfl <;> exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
        · simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
          rcases hx with rfl | rfl
          · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
          · exact Or.inr fun qb _ _ e => by cases e; exact owh
      · simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
        subst hx
        exact Or.inl ⟨(.ptr rb ro 0, 2), by simp, Within.refl _ _⟩
    · cases hs : s.heap
      · exact absurd ow (str_no_owns h hs hb)
      · rcases hc' with ⟨hs2, -⟩ | ⟨-, hb2, owh, rfl⟩
        · rw [hs] at hs2; cases hs2
        · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := (str_shape h).repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
          unfold Owns at ow ⊢
          rw [KF.read pb _ 0 _ plt id ?_]
          · exact ow
          · intro x hx
            rcases List.mem_append.1 hx with hx | hx
            · simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
              rcases hx with rfl | rfl
              · exact outside_ptr 8 rfl (by omega)
              · exact outside_ptr 8 rfl (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))
            · simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
              subst hx
              exact outside_ptr 8 rfl (Or.inl nep.symm)
    · intro x hx
      rcases List.mem_append.1 hx with hx | hx
      · rcases hc' with ⟨hs, rfl⟩ | ⟨hs, hb, owh, rfl⟩
        · simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
          rcases hx with rfl | rfl <;> exact outside_ptr 8 rfl (by omega)
        · obtain ⟨-, -, -, -, hb', ne, ow', -⟩ := (str_shape h).repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
          simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
          rcases hx with rfl | rfl
          · exact outside_ptr 8 rfl (by omega)
          · exact outside_ptr 8 rfl (Or.inl (by rw [owns_unique owh ow']; exact ne.symm))
      · simp only [List.mem_cons, List.not_mem_nil, or_false] at hx
        subst hx
        exact outside_ptr 8 rfl (Or.inl nep.symm)

/-! ### `resize(count, fill)` itself -/

set_option maxHeartbeats 16000000 in
/-- `resize(count, fill)`: shorter, `setSize(count)`; longer, `reserve(count)`, the `memset` of the new bytes
and `setSize(count)`. -/
theorem resize_oracle (P : Program) (nm : P.find "memset" = none)
    (found_sz : P.find sizeFn_2.name = some sizeFn_2) (found_re : P.find reserveFn_2.name = some reserveFn_2)
    (found_sm : P.find storageMutFn.name = some storageMutFn) (found_sd : P.find dataFn_6.name = some dataFn_6)
    (found_ss : P.find setSizeFn.name = some setSizeFn)
    (spec_sz : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_re : ∀ pb off s t c, TripleO P reserveFn_2 (ReservePre pb off s t c)
      (fun o m vs r m' => ReservePost pb off s t c m vs r m' ∧ (s.reserve maximum c ≠ .trap → Granted o r)))
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_sd : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p))
    (spec_ss : ∀ pb off s n, Triple P setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n)) :
    ∀ pb off s t c f, TripleO P resizeFn_3 (ResizePre pb off s t c f)
      (fun o m vs r m' => ResizePost pb off s t c f m vs r m' ∧ (s.resize maximum c f ≠ .trap → Granted o r)) := by
  intro pb off s t c f orc m vs k ⟨⟨fresh, hvs, h⟩, clt, fl⟩
  subst hvs
  have plt := h.lt fresh
  have sz := h.rep.1
  have szlt := str_size_lt h
  have i8f : (⟨8, true⟩ : IntTy).holds (sbyte f) = true := by
    simp only [IntTy.holds, sbyte, IntTy.wrap, ite_true]
    have h1 := Int.le_bmod (x := (f.toNat : Int)) (m := 2 ^ 8) (by decide)
    have h2 := Int.bmod_lt (x := (f.toNat : Int)) (m := 2 ^ 8) (by decide)
    simp only [decide_eq_true_eq, Bool.and_eq_true]
    constructor <;> omega
  have acc : resizeFn_3.accepts [.ptr pb off 0, .int c, .int (sbyte f)] = true := by
    simp [Func.accepts, resizeFn_3, MemTy.admits, i8f]; simp [IntTy.holds]; omega
  have v0 : Val (m.allocLocals resizeFn_3.locals [.ptr pb off 0, .int c, .int (sbyte f)]).1
      (F resizeFn_3 (List.range' m.next 12) 0 0) 0 m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals resizeFn_3.locals [.ptr pb off 0, .int c, .int (sbyte f)]).1
      (F resizeFn_3 (List.range' m.next 12) 0 0) 1 (m.next + 1) u64 (.int c) := enter_param rfl rfl (holds64 clt)
  have v2 : Val (m.allocLocals resizeFn_3.locals [.ptr pb off 0, .int c, .int (sbyte f)]).1
      (F resizeFn_3 (List.range' m.next 12) 0 0) 2 (m.next + 2) i8 (.int (sbyte f)) := enter_param rfl rfl i8f
  have I0 : Inv [] (fun _ => False) m (m.allocLocals resizeFn_3.locals [.ptr pb off 0, .int c, .int (sbyte f)]).1
      (List.range' m.next 12) := Inv.enter fresh
  have nextE : (m.allocLocals resizeFn_3.locals [.ptr pb off 0, .int c, .int (sbyte f)]).1.next = m.next + 12 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F resizeFn_3 (List.range' m.next 12) 0 0))
    (fun r m' => ResizePost pb off s t c f m _ r m' ∧ (s.resize maximum c f ≠ .trap → Granted orc r))
  generalize (m.allocLocals resizeFn_3.locals [.ptr pb off 0, .int c, .int (sbyte f)]).1 = mE at v0 v1 v2 I0 nextE ⊢
  have notL0 : ∀ b, b ∈ List.range' m.next 12 → m.next ≤ b ∧ b < m.next + 12 := fun b hb => by
    simp only [List.mem_range'_1] at hb; omega
  generalize hL0 : List.range' m.next 12 = L0 at v0 v1 v2 I0 notL0 ⊢
  have l0 : ∀ x, x < 12 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have sh := str_shape h
  -- `live 3`, `size()` into it.
  obtain ⟨m1, k1, R1, v3, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (fn := resizeFn_3) (b := 0) (i := 0)
    (x := 3) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I0 rfl (l0 3 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 3 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, h.of_keepsAll fresh I'.keeps.all⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (holds64 (by omega))
  generalize hL1 : L0.set 3 mE.next = L1 at R1 v3 I1
  have g1 : ∀ y, y ≠ 3 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  have v11 := vmvO (L' := L1) (b' := 0) (i' := 2) v1 (g1 1 (by decide)) KO1 (by omega) (by omega)
  have v21 := vmvO (L' := L1) (b' := 0) (i' := 2) v2 (g1 2 (by decide)) KO1 (by omega) (by omega)
  -- `live 4`, `count <= size` into it.
  obtain ⟨m2, R2, v4, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := resizeFn_3) (b := 0) (i := 2)
    (x := 4) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 1)) (.copy (.var 3)))
    (v := .int (if c ≤ s.size then 1 else 0)) I1 rfl (by rw [g1 4 (by decide)]; exact l0 4 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L1.set 4 m1.next) (b' := 0) (i' := 3) v11 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L1.set 4 m1.next) (b' := 0) (i' := 3) v3 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.le_eval clt (by omega)))
    (by split <;> rfl)
  generalize hL2 : L1.set 4 m1.next = L2 at R2 v4 I2
  have hn1 := I1.next
  have mv2 : ∀ {y cc ty v}, Val m1 (F resizeFn_3 L1 0 2) y cc ty v → y ≠ 4 → cc ≠ m.next + 4 → cc ≠ m1.next →
      Val m2 (F resizeFn_3 L2 0 4) y cc ty v := fun hv a b' c' =>
    vmv hv (by rw [← hL2, List.getElem?_set_ne (Ne.symm a)]) (e2 _ b' c')
  have v02 := mv2 v01 (by decide) (by omega) (by omega)
  have v12 := mv2 v11 (by decide) (by omega) (by omega)
  have v22 := mv2 v21 (by decide) (by omega) (by omega)
  have v32 := mv2 v3 (by decide) (by omega) (by omega)
  have RB : Reach P orc (St mE k (F resizeFn_3 L0 0 0)) (St m2 k1 (F resizeFn_3 L2 0 4)) := R1.trans R2
  have hn2 := I2.next
  by_cases le : c ≤ s.size
  · -- Not longer: `setSize(count)`.
    have stB : P.step orc (St m2 k1 (F resizeFn_3 L2 0 4)) = St m2 k1 (F resizeFn_3 L2 1 0) := by
      rw [step_branch' rfl v4.int]; simp [le]
    obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m2 k1 (F resizeFn_3 L2 1 0))
      (spec_ss pb off s c) rfl rfl rfl
      (by simp only [Mem.operands, (v02.retarget (fr' := F resizeFn_3 L2 1 0) rfl rfl).operand,
        (v12.retarget (fr' := F resizeFn_3 L2 1 0) rfl rfl).operand, Res.ok_bind, Res.pure_eq])
      found_ss ⟨I2.fresh, rfl, str_shape (h.of_keepsAll fresh I2.keeps.all), by have := h.rep.2.1; omega⟩
    cases r5 with
    | trap => exact hp5.elim
    | unwind _ => exact hp5.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp5.elim
    | none =>
    obtain ⟨s', cs, hset, sh5, nul5, hc, KO5, fresh5, dead5, next5⟩ := hp5
    obtain ⟨k5, hs5⟩ := ha5.ret_ex
    have I5 : Inv cs (fun _ => False) m m5 L2 := (I2.weaken (by simp) (by simp)).call KO5 dead5 fresh5 next5
    have st7 : P.step orc (St m5 k5 (F resizeFn_3 L2 1 1)) =
        { mem := m5.release (F resizeFn_3 L2 1 1), made := k5, stack := [], status := .ret none } :=
      step_ret_none' rfl
    have RF : Reach P orc (St mE k (F resizeFn_3 L0 0 0)) _ :=
      RB.step stB |>.trans ⟨n5, hs5⟩ |>.step (step_resume rfl) |>.step st7
    obtain ⟨KF, freshF, deadF, nextF⟩ := I5.release (fr := F resizeFn_3 L2 1 1) rfl
    have owns2 : ∀ b, Owns m2 pb off b → Owns m pb off b := fun b ow => by
      unfold Owns at ow ⊢; rw [← I2.keeps.read pb _ 0 _ plt id (by simp)]; exact ow
    have hc' := hc.of_owns owns2
    obtain ⟨s'', hset', sz'', hh', hsz, -⟩ := TbcDs.Str.setSize_sized h.rep.sized (n := c) (by have := h.rep.2.1; omega)
    rw [hset] at hset'; cases hset'
    have SF := sized_after fresh sh (str_owns_lt h fresh) (by have := h.rep.2.1; omega) hc' KF
      (fun b lt => release_low (fr := F resizeFn_3 L2 1 1) I5.above lt) sh5 nul5 hh' hsz sz''
      (fun x hx => h.bytes x (List.mem_of_mem_take hx))
      (fun i hi => by
        have := (str_sized h).text i (by simp at hi; omega)
        simpa [List.getElem_take] using this)
    have memF : (m5.release (F resizeFn_3 L2 1 1)).read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
      apply KF.read pb off 0 .ptr plt id
      rcases hc' with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
      · exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)
      · have ne := (str_owns_lt h fresh hb ow)
        obtain ⟨-, -, -, -, hb', ne', ow', -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
        exact outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl
          (Or.inl (by rw [owns_unique ow ow']; exact ne'.symm))) outs_nil)
    refine RF.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by simp only [TbcDs.Str.resize, le, ite_true]; exact hset,
      by rw [show c - t.length = 0 by omega, List.replicate_zero, List.append_nil]; exact SF.strAt (by rw [hsz]; simp; omega),
      memF, Or.inl ⟨by have := h.rep.2.1; omega,
        inPlace_of_cells sh fresh (by have := h.rep.2.1; omega) (fun hs => str_no_owns h hs) hc' KF freshF deadF nextF⟩⟩,
      fun _ _ e he => by cases he⟩
  · -- Longer: `reserve(count)`, then the tail.
    have gt : s.size < c := by omega
    have stB : P.step orc (St m2 k1 (F resizeFn_3 L2 0 4)) = St m2 k1 (F resizeFn_3 L2 2 0) := by
      rw [step_branch' rfl v4.int]; simp [le]
    have S2 := h.of_keepsAll fresh I2.keeps.all
    have owns2 : ∀ b, Owns m2 pb off b ↔ Owns m pb off b := fun b => by
      unfold Owns; rw [I2.keeps.read pb (off + 8) 0 .ptr plt id (by simp)]
    obtain ⟨n3, r3, m3, ⟨hp3, gr3⟩, ha3⟩ := call_rule_oracle (o := orc) (s := St m2 k1 (F resizeFn_3 L2 2 0))
      (spec_re pb off s t c) rfl rfl rfl
      (by simp only [Mem.operands, (v02.retarget (fr' := F resizeFn_3 L2 2 0) rfl rfl).operand,
        (v12.retarget (fr' := F resizeFn_3 L2 2 0) rfl rfl).operand, Res.ok_bind, Res.pure_eq])
      found_re ⟨⟨I2.fresh, rfl, S2⟩, clt⟩
    have trap_iff := TbcDs.Str.resize_trap h.rep maximum c f gt
    cases r3 with
    | trap => exact hp3.elim
    | unwind e =>
      obtain ⟨he, S3, KA3, fr3, dd3, nx3⟩ := hp3
      have hs3 := ha3.unwind_eq
      rw [unwindInto_out rfl] at hs3
      have I3 : Inv [] (fun _ => False) m m3 L2 := I2.call (KeepsOut.of_all KA3) dd3 fr3 nx3
      refine ((RB.step stB).trans ⟨n3, hs3⟩).done (r := .unwind e) ⟨rfl, rfl⟩ ⟨⟨?_, ?_⟩, fun nt => gr3 fun t' => nt (trap_iff.2 t')⟩
      · rcases he with ⟨he, tr⟩ | ⟨he, lt, nt⟩
        · exact Or.inl ⟨he, trap_iff.2 tr⟩
        · exact Or.inr ⟨he, lt, fun t' => nt (trap_iff.1 t')⟩
      · exact intact_of (fr := F resizeFn_3 L2 2 0) I3 h fresh
    | ret rv =>
    cases rv with
    | some _ => exact hp3.elim
    | none =>
    obtain ⟨s0, hres, S3, mem3, frame3⟩ := hp3
    obtain ⟨k3, hs3⟩ := ha3.ret_ex
    -- The model: `reserve`, the new bytes, `setSize`.
    obtain ⟨hle, hrep0⟩ : c ≤ s0.bytes.cap ∧ s0.Rep t := by
      rcases TbcDs.Str.reserve_rep h.rep maximum c with ⟨s4, e4, r4, le4⟩ | ⟨e4, -⟩
      · rw [hres] at e4; cases e4; exact ⟨le4, r4⟩
      · rw [hres] at e4; cases e4
    have sz0 := hrep0.1
    obtain ⟨b2, he2, hc2, -⟩ := TbcDs.Bytes.writeN_ok (List.replicate (c - s0.size) f) s0.bytes s0.size
      (by simp; have := hrep0.2.1; omega)
    have hrz : s.resize maximum c f = ({ s0 with bytes := b2 } : TbcDs.Str).setSize c := by
      simp only [TbcDs.Str.resize, le, ite_false, hres, Res.ok_bind, he2]
    obtain ⟨s', hset, rep'⟩ : ∃ s', ({ s0 with bytes := b2 } : TbcDs.Str).setSize c = .ok s' ∧
        s'.Rep (t ++ List.replicate (c - t.length) f) := by
      rcases TbcDs.Str.resize_rep h.rep maximum c f with ⟨s4, e4, r4⟩ | ⟨e4, -⟩
      · rw [hrz] at e4
        exact ⟨s4, e4, by rw [List.take_of_length_le (by omega)] at r4; exact r4⟩
      · exact absurd e4 (fun t' => (by rw [trap_iff] at t'; rw [hres] at t'; cases t'))
    have fresh3 : m3.Fresh := by
      rcases frame3 with ⟨-, ld⟩ | ⟨-, RW, -⟩
      · exact ld.fresh
      · exact RW.fresh
    have hn3 : m2.next ≤ m3.next := by
      rcases frame3 with ⟨-, ld⟩ | ⟨-, RW, -⟩
      · exact ld.next
      · exact RW.next
    -- The parameters and `size`, after `reserve`.
    have vals : Val m3 (F resizeFn_3 L2 2 1) 0 m.next .ptr (.ptr pb off 0) ∧
        Val m3 (F resizeFn_3 L2 2 1) 1 (m.next + 1) u64 (.int c) ∧
        Val m3 (F resizeFn_3 L2 2 1) 2 (m.next + 2) i8 (.int (sbyte f)) ∧
        Val m3 (F resizeFn_3 L2 2 1) 3 mE.next u64 (.int t.length) := by
      rcases frame3 with ⟨-, ld⟩ | ⟨-, RW, -⟩
      · have mv : ∀ {y cc ty v}, Val m2 (F resizeFn_3 L2 0 4) y cc ty v → cc < m2.next →
            Val m3 (F resizeFn_3 L2 2 1) y cc ty v := fun hv lt =>
          (hv.of_keeps (ld.keeps .null 0) lt fun _ _ _ e => by cases e).retarget rfl rfl
        exact ⟨mv v02 (by omega), mv v12 (by omega), mv v22 (by omega), by rw [← sz]; exact mv v32 (by omega)⟩
      · have mv : ∀ {y cc ty v}, Val m2 (F resizeFn_3 L2 0 4) y cc ty v → cc < m2.next → m.next ≤ cc →
            Val m3 (F resizeFn_3 L2 2 1) y cc ty v := fun hv lt le' =>
          (Val.of_keepsOut hv RW.keeps lt (fun ow => by have := str_owns_lt h fresh _ ((owns2 _).1 ow); omega)
            (by simp only [List.mem_singleton, forall_eq]; exact fun _ _ _ e => by cases e; omega)).retarget rfl rfl
        exact ⟨mv v02 (by omega) (by omega), mv v12 (by omega) (by omega), mv v22 (by omega) (by omega),
          by rw [← sz]; exact mv v32 (by omega) (by omega)⟩
    have lg : ∀ x, 5 ≤ x → x < 12 → L2[x]? = some (m.next + x) := fun x a b => by
      rw [← hL2, List.getElem?_set_ne (by omega), g1 x (by omega)]; exact l0 x b
    have hb3 : mE.next < m3.next := by omega
    have RT : Reach P orc (St mE k (F resizeFn_3 L0 0 0)) (St m3 k3 (F resizeFn_3 L2 2 1)) :=
      (RB.step stB).trans ⟨n3, hs3⟩ |>.step (step_resume rfl)
    have memB : m3.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
      rw [mem3, I2.keeps.read pb _ 0 _ plt id (by simp)]
    rcases frame3 with ⟨cle, ld⟩ | ⟨clt', RW, freed, hbn, owN, leN⟩
    · -- Within the capacity: `s0` is `s`.
      have e0 : s0 = s := by
        unfold TbcDs.Str.reserve at hres; rw [if_pos cle] at hres; cases hres; rfl
      subst s0
      have owns3 : ∀ b, Owns m3 pb off b ↔ Owns m pb off b := fun b => by
        rw [← owns2 b]; unfold Owns; rw [ld.read pb (off + 8) 0 .ptr (by omega)]
      have I3 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m3 ([] ++ L2) :=
        (I2.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next).weaken (by simp) (by simp)
      obtain ⟨mX, kX, LX, RX, IX, -, SX, owX, memX, -, -⟩ := resize_tail P nm found_sm found_sd found_ss spec_sm spec_sd
        spec_ss (s1 := { s with bytes := b2 }) (E := []) I3 S3 hle (by omega) clt fl rfl (by rw [hc2]) rfl hset rep'
        (by omega) hb3
        (fun b hb => by
          rcases hb with rfl | ow
          · exact ⟨Or.inl plt, by omega, by omega⟩
          · have := str_owns_lt h fresh b ((owns3 b).1 ow); exact ⟨Or.inl this, by omega, by omega⟩)
        (fun b ow => Or.inl ((owns3 b).1 ow)) vals.1 vals.2.1 vals.2.2.1 vals.2.2.2
        (lg 5 (by decide) (by decide)) (lg 6 (by decide) (by decide)) (lg 7 (by decide) (by decide))
        (lg 8 (by decide) (by decide)) (lg 9 (by decide) (by decide)) (lg 10 (by decide) (by decide))
        (lg 11 (by decide) (by decide))
      have stR : P.step orc (St mX kX (F resizeFn_3 LX 2 18)) =
          { mem := mX.release (F resizeFn_3 LX 2 18), made := kX, stack := [], status := .ret none } := step_ret_none' rfl
      obtain ⟨KF, freshF, deadF, nextF⟩ := IX.release (fr := F resizeFn_3 LX 2 18) rfl
      have lowF : ∀ b, b < m.next → (mX.release (F resizeFn_3 LX 2 18)).blocks b = mX.blocks b :=
        fun b lt => release_low (fr := F resizeFn_3 LX 2 18) IX.above lt
      have SF : StrAt (mX.release (F resizeFn_3 LX 2 18)) pb off s' (t ++ List.replicate (c - t.length) f) := by
        refine strBlocks SX (lowF pb plt) fun hb ow => lowF hb ?_
        cases hs' : s'.heap
        · exact absurd ow (str_no_owns SX hs' hb)
        · obtain ⟨-, -, -, -, -, -, hhs, -⟩ := TbcDs.Str.setSize_ok (s := { s with bytes := b2 }) (n := c)
            (by simp [hc2]; omega) (by simpa [hc2] using h.rep.2.2.1)
          obtain ⟨s5, h5, hh5, -⟩ := TbcDs.Str.setSize_ok (s := { s with bytes := b2 }) (n := c)
            (by simp [hc2]; omega) (by simpa [hc2] using h.rep.2.2.1)
          rw [hset] at h5; cases h5
          have hs : s.heap = true := by rw [← hs', hh5]
          obtain ⟨-, -, -, -, hb0, -, ow0, -, -, own0, -⟩ := sh.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
          rw [owns_unique ow (owX hb0 ((owns3 hb0).2 ow0))]
          exact own_lt own0 fresh
      refine ((RT.trans RX).step stR).done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by rw [hrz]; exact hset,
        by rw [List.take_of_length_le (by omega)]; exact SF,
        by rw [read_of_block_eq (lowF pb plt), memX, memB], Or.inl ⟨cle, ⟨KF, fun hb ow => ?_,
          by rw [read_of_block_eq (lowF pb plt), memX, memB], freshF, deadF, nextF⟩⟩⟩,
        fun _ _ e he => by cases he⟩
      unfold Owns; rw [read_of_block_eq (lowF pb plt)]; exact owX hb ((owns3 hb).2 ow)
    · -- Past it: new storage `hbn`.
      have hs0 : s0.heap = true := by
        cases e : s0.heap
        · exact absurd owN (str_no_owns S3 e hbn)
        · rfl
      have hbnlt : hbn < m3.next := str_owns_lt S3 fresh3 hbn owN
      have owns3 : ∀ b, Owns m3 pb off b → b = hbn := fun b ow => owns_unique ow owN
      have I3 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m3 ([hbn] ++ L2) := by
        refine ⟨fresh3, fun b le' alv => ?_, (I2.keeps.weaken (by simp) (by simp)).trans
          ((RW.keeps.mono (by omega)).weaken (by simp) fun b ow => (owns2 b).1 ow), by omega, fun b hb => ?_,
          fun b hb => ?_⟩
        · by_cases lt : b < m2.next
          · cases hd : (m2.blocks b).alive with
            | false => rw [RW.keeps.dead b lt hd] at alv; cases alv
            | true => exact List.mem_cons_of_mem _ (I2.conf b le' hd)
          · rw [owns3 b (RW.new b (by omega) alv)]; exact List.mem_cons_self
        · rcases List.mem_cons.1 hb with rfl | hl
          · omega
          · exact I2.above b hl
        · rcases List.mem_cons.1 hb with rfl | hl
          · exact hbnlt
          · have := I2.below b hl; omega
      obtain ⟨mX, kX, LX, RX, IX, LXb, SX, owX, memX, nX, deadX⟩ := resize_tail P nm found_sm found_sd found_ss spec_sm
        spec_sd spec_ss (s1 := { s0 with bytes := b2 }) (E := [hbn]) I3 S3 hle (by omega) clt fl rfl (by rw [hc2]) rfl hset
        rep' (by omega) hb3
        (fun b hb => by
          rcases hb with rfl | ow
          · exact ⟨Or.inl plt, by omega, by omega⟩
          · rw [owns3 b ow]; exact ⟨Or.inr (by omega), by omega, hbnlt⟩)
        (fun b ow => Or.inr (by rw [owns3 b ow]; omega)) vals.1 vals.2.1 vals.2.2.1 vals.2.2.2
        (lg 5 (by decide) (by decide)) (lg 6 (by decide) (by decide)) (lg 7 (by decide) (by decide))
        (lg 8 (by decide) (by decide)) (lg 9 (by decide) (by decide)) (lg 10 (by decide) (by decide))
        (lg 11 (by decide) (by decide))
      have hnL : hbn ∉ LX := fun hm => by
        rcases LXb hbn hm with hl | hl
        · have := I2.below hbn hl; omega
        · omega
      have stR : P.step orc (St mX kX (F resizeFn_3 LX 2 18)) =
          { mem := mX.release (F resizeFn_3 LX 2 18), made := kX, stack := [], status := .ret none } := step_ret_none' rfl
      obtain ⟨KF, freshF, deadF, nextF, bF⟩ := IX.release_but (fr := F resizeFn_3 LX 2 18) rfl hnL
      have aboveX : ∀ b ∈ LX, m.next ≤ b := fun b hb => IX.above b (List.mem_cons_of_mem _ hb)
      have lowF : ∀ b, b < m.next → (mX.release (F resizeFn_3 LX 2 18)).blocks b = mX.blocks b :=
        fun b lt => release_low (fr := F resizeFn_3 LX 2 18) aboveX lt
      have owF : Owns (mX.release (F resizeFn_3 LX 2 18)) pb off hbn := by
        unfold Owns; rw [read_of_block_eq (lowF pb plt)]; exact owX hbn owN
      have SF : StrAt (mX.release (F resizeFn_3 LX 2 18)) pb off s' (t ++ List.replicate (c - t.length) f) :=
        strBlocks SX (lowF pb plt) fun hb ow => by rw [owns_unique ow (owX hbn owN)]; exact bF
      have deadO : ∀ hb', Owns m pb off hb' → ((mX.release (F resizeFn_3 LX 2 18)).blocks hb').alive = false :=
        fun hb' ow => by
          have lt := str_owns_lt h fresh hb' ow
          rw [lowF hb' lt]
          exact deadX hb' (by omega) (freed hb' ((owns2 hb').2 ow))
      refine ((RT.trans RX).step stR).done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by rw [hrz]; exact hset,
        by rw [List.take_of_length_le (by omega)]; exact SF,
        by rw [read_of_block_eq (lowF pb plt), memX, memB], Or.inr ⟨by omega, ⟨KF, fun hb' ow => Or.inr (deadO hb' ow),
          fun b le' alv => ?_, freshF, by simp only [Mem.release_next]; omega⟩, deadO, hbn, owF, by omega⟩⟩,
        fun _ _ e he => by cases he⟩
      by_cases e : b = hbn
      · subst e; exact owF
      · rw [deadF b le' e] at alv; cases alv

/-! ## Over the lowered program -/

theorem nf_memset : program.find "memset" = none := by decide +kernel
theorem found_setSizeFn' : program.find setSizeFn.name = some setSizeFn := by decide +kernel
theorem found_clearFn_2' : program.find clearFn_2.name = some clearFn_2 := by decide +kernel
theorem found_truncateFn_2' : program.find truncateFn_2.name = some truncateFn_2 := by decide +kernel
theorem found_resizeForOverwriteFn' : program.find resizeForOverwriteFn.name = some resizeForOverwriteFn := by
  decide +kernel
theorem found_resizeFn_3' : program.find resizeFn_3.name = some resizeFn_3 := by decide +kernel
theorem found_popFn_2' : program.find popFn_2.name = some popFn_2 := by decide +kernel
theorem found_backFn_2' : program.find backFn_2.name = some backFn_2 := by decide +kernel
theorem found_OptionFn_4' : program.find OptionFn_4.name = some OptionFn_4 := by decide +kernel
theorem found_OptionFn_5' : program.find OptionFn_5.name = some OptionFn_5 := by decide +kernel

theorem setSize_program (pb off : Nat) (s : TbcDs.Str) (n : Nat) :
    Triple program setSizeFn (SetSizePre pb off s n) (SetSizePost pb off s n) :=
  setSize_correct program found_onHeapFn found_tagFn found_operator__Fn_5 found_storageOfFn found_operator__Fn_3
    found_setInlineSizeFn arrIndex_program storageOf_program spanIndex_program setInline_program pb off s n

theorem clear_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program clearFn_2 (StrPre pb off s t []) (ClearPost pb off s) :=
  clear_correct program found_setSizeFn' setSize_program pb off s t

theorem truncate_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) :
    Triple program truncateFn_2 (ReservePre pb off s t c) (TruncatePost pb off s t c) :=
  truncate_correct program found_sizeFn_2 found_setSizeFn' size_program setSize_program pb off s t c

theorem resizeForOverwrite_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) :
    TripleO program resizeForOverwriteFn (ReservePre pb off s t c)
      (fun o m vs r m' => ResizeOwPost pb off s t c m vs r m' ∧ (s.resizeForOverwrite maximum c ≠ .trap → Granted o r)) :=
  resizeForOverwrite_oracle program found_reserveFn_2 found_setSizeFn' reserve_program_oracle setSize_program pb off s t c

theorem resizeForOverwrite_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) :
    Triple program resizeForOverwriteFn (ReservePre pb off s t c) (ResizeOwPost pb off s t c) :=
  (resizeForOverwrite_program_oracle pb off s t c).triple fun _ _ _ _ _ h => h.1

theorem resize_program_oracle (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (f : Char) :
    TripleO program resizeFn_3 (ResizePre pb off s t c f)
      (fun o m vs r m' => ResizePost pb off s t c f m vs r m' ∧ (s.resize maximum c f ≠ .trap → Granted o r)) :=
  resize_oracle program nf_memset found_sizeFn_2 found_reserveFn_2 found_storageMutFn' found_dataFn_6' found_setSizeFn'
    size_program reserve_program_oracle storageMut_program spanData_program setSize_program pb off s t c f

theorem resize_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (f : Char) :
    Triple program resizeFn_3 (ResizePre pb off s t c f) (ResizePost pb off s t c f) :=
  (resize_program_oracle pb off s t c f).triple fun _ _ _ _ _ h => h.1

theorem back_program (r : Value) (b o : Nat) (tg : TbcCore.Tag) (n : Nat) :
    Triple program backFn_2 (BackPre r b o tg n) (BackPost b o tg n) :=
  back_correct program found_emptyFn_4 r b o tg n

theorem none_program (r : Value) : Triple program OptionFn_4 (NonePre r) (NonePost r) := none_correct program r

theorem some_program (r q : Value) (c : Char) : Triple program OptionFn_5 (SomePre r q c) (SomePost r c) :=
  some_correct program r q c

theorem pop_program (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program popFn_2 (PopPre r pb off s t) (PopPost r pb off s t) :=
  pop_correct program found_sizeFn_2 found_viewFn_2 found_backFn_2' found_setSizeFn' found_OptionFn_4' found_OptionFn_5'
    size_program view_program back_program setSize_program none_program some_program r pb off s t

/-- Under an oracle that gives every allocation, `resizeForOverwrite(count)` returns where `TbcDs`'s does not
trap: its `std::bad_alloc` needs `malloc`'s null. -/
theorem resizeForOverwrite_grants (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) {o : Oracle} (hg : Grants o)
    (ok : s.resizeForOverwrite maximum c ≠ .trap) {m : Mem} {vs : List Value} (k : Nat) (h : ReservePre pb off s t c m vs) :
    ∃ n w, (program.run o n (resizeForOverwriteFn.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := resizeForOverwrite_program_oracle pb off s t c o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

/-- Under an oracle that gives every allocation, `resize(count, fill)` returns where `TbcDs`'s does not trap. -/
theorem resize_grants (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (f : Char) {o : Oracle} (hg : Grants o)
    (ok : s.resize maximum c f ≠ .trap) {m : Mem} {vs : List Value} (k : Nat) (h : ResizePre pb off s t c f m vs) :
    ∃ n w, (program.run o n (resizeFn_3.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := resize_program_oracle pb off s t c f o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

end TbcHeap.Lowered.StringSize
