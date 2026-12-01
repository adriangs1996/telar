import TbcHeap.VecPush
import TbcDs.String

/-!
# `ds::String<SystemAllocator>`'s representation and the triples of its lowered functions

The theorems of `StringLib.lean`, `StringRead.lean`, `StringWrite.lean`, `StringGrow.lean` and
`StringPush.lean` are about the functions `tbc-lint --emit-heap` lowers `ds::String<SystemAllocator>` and
what it calls to, as `TbcHeap/Lowered/DsInt.lean` holds them; this file states what each needs and
gives, so that each proof takes its callees' triples as hypotheses and `StringInt.lean` instantiates
them over the lowered program.

## The representation

`StrAt m pb off s t`: the `String` at `off` in block `pb`, reached only through the root (`Own`), holds
`memory_` at `+0`, a pointer, and its representation at `+8`, 24 bytes, which is one of:

- inline (`s.heap = false`): the text's bytes as `char`s from `+8`, then a NUL, and at `+31` the tag,
  `23 - size`, which is the NUL too when all 23 are used;
- on the heap (`s.heap = true`): `data` at `+8`, the start of a heap block of `capacity + 1` bytes apart
  from the `String`'s, reached only through its root, holding the text and a NUL (`HeapText`); `size` at
  `+16`; and `capacity | heap_flag` at `+24`, whose top byte, the tag's, is at `+31`, read through the
  union's other member as `-fno-strict-aliasing` lets it, by the bytes (`read_byte_of_read`).

and `TbcDs`'s `s.Rep t`. A character of the model is a byte, below 256, and a `char` holds it as a signed
8-bit value (`sbyte`). `maximum_capacity` is `2^61` (`maximum`), `heap_flag` `2^63`.
-/

namespace TbcHeap.Lowered.StringInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)

/-! ## Bytes -/

abbrev i8 : MemTy := .int ⟨8, true⟩
abbrev u8 : MemTy := .int ⟨8, false⟩

/-- The `char` a character of the model is: its code, a byte, as a signed 8-bit value. -/
def sbyte (c : Char) : Int := (⟨8, true⟩ : IntTy).wrap c.toNat

/-- Text whose characters are bytes. -/
def Bytes8 (t : List Char) : Prop := ∀ c ∈ t, c.toNat < 256

/-- `maximum_capacity`: `heap_flag / 4`. -/
def maximum : Nat := 2 ^ 61

/-- `heap_flag`: the capacity's top bit. -/
def heapFlag : Nat := 2 ^ 63

/-- The `char`s of `t` from offset `o` of block `b`, then a NUL. -/
def TextAt (m : Mem) (b o : Nat) (t : List Char) : Prop :=
  (∀ i (h : i < t.length), m.read (.ptr b (o + i) 0) i8 = some (.int (sbyte t[i]))) ∧
    m.read (.ptr b (o + t.length) 0) i8 = some (.int 0)

/-- Heap block `hb` holds storage of `cap + 1` bytes, from the heap, reached only through its root, with
the text and its NUL. -/
structure HeapText (m : Mem) (hb cap : Nat) (t : List Char) : Prop where
  own : m.Own hb
  heap : (m.blocks hb).kind = .heap
  size : (m.blocks hb).size = cap + 1
  text : TextAt m hb 0 t

/-- The representation of a heap `String`: its block, size and flagged capacity. -/
def HeapRepr (m : Mem) (pb off : Nat) (s : TbcDs.Str) (t : List Char) : Prop :=
  s.heap = true ∧ s.bytes.cap < 2 ^ 62 ∧ s.bytes.cap + 1 ≤ ptrdiffMax ∧
    ∃ hb, hb ≠ pb ∧ m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧
      m.read (.ptr pb (off + 16) 0) u64 = some (.int t.length) ∧
      m.read (.ptr pb (off + 24) 0) u64 = some (.int (s.bytes.cap + heapFlag)) ∧ HeapText m hb s.bytes.cap t

/-- The representation of an inline `String`: its bytes, its NUL and its tag. -/
def InlineRepr (m : Mem) (pb off : Nat) (s : TbcDs.Str) (t : List Char) : Prop :=
  s.heap = false ∧ TextAt m pb (off + 8) t ∧ m.read (.ptr pb (off + 31) 0) i8 = some (.int (23 - t.length))

/-- The `ds::String<SystemAllocator>` at `off` of block `pb` is modeled by `s`, which holds `t`. -/
structure StrAt (m : Mem) (pb off : Nat) (s : TbcDs.Str) (t : List Char) : Prop where
  rep : s.Rep t
  bytes : Bytes8 t
  own : m.Own pb
  fits : off + 32 ≤ (m.blocks pb).size
  memory : ∃ q, m.read (.ptr pb off 0) .ptr = some q ∧ MemTy.ptr.admits q = true
  repr : InlineRepr m pb off s t ∨ HeapRepr m pb off s t

/-- The heap block the `String` owns, if any: the one `data` points to. An inline `String`'s bytes are
integers, which do not read as a pointer into a block. -/
def Owns (m : Mem) (pb off : Nat) (hb : Nat) : Prop := m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0)

/-- What `tag()` reads: `23 - size` inline, the capacity's top byte, flag set, on the heap. -/
def tagOf (s : TbcDs.Str) : Nat := if s.heap then 128 + s.bytes.cap / 2 ^ 56 else 23 - s.size

/-- What `data()` returns: the first inline byte, or the start of the heap block. -/
def DataOf (m : Mem) (pb off : Nat) (s : TbcDs.Str) (p : Value) : Prop :=
  (s.heap = false ∧ p = .ptr pb (off + 8) 0) ∨ (s.heap = true ∧ ∃ hb, Owns m pb off hb ∧ p = .ptr hb 0 0)

/-- The `n` `char`s `x` read from `p`, a `string_view`'s data, outside the `String` at `off` of `pb`: in
another block than its own and its storage's. Empty, `p` is any pointer, null included. -/
def TextFrom (m : Mem) (pb off : Nat) (p : Value) (x : List Char) : Prop :=
  MemTy.ptr.admits p = true ∧ Bytes8 x ∧
    (x = [] ∨ ∃ b o tg, p = .ptr b o tg ∧ m.CanRead p ∧ o + x.length ≤ (m.blocks b).size ∧
      (∀ i (h : i < x.length), m.read (.ptr b (o + i) tg) i8 = some (.int (sbyte x[i]))) ∧
      b ≠ pb ∧ ∀ hb, Owns m pb off hb → b ≠ hb)

/-- The `n` `char`s `x` read from `p`, a `string_view`'s data, in any block: `TextFrom` without its exclusion of
the `String`'s own bytes and storage. Empty, `p` is any pointer, null included. -/
def TextAny (m : Mem) (p : Value) (x : List Char) : Prop :=
  MemTy.ptr.admits p = true ∧ Bytes8 x ∧
    (x = [] ∨ ∃ b o tg, p = .ptr b o tg ∧ m.CanRead p ∧ o + x.length ≤ (m.blocks b).size ∧
      ∀ i (h : i < x.length), m.read (.ptr b (o + i) tg) i8 = some (.int (sbyte x[i])))

theorem TextFrom.any {m : Mem} {pb off : Nat} {p : Value} {x : List Char} (h : TextFrom m pb off p x) :
    TextAny m p x :=
  ⟨h.1, h.2.1, h.2.2.imp id fun ⟨b, o, tg, e, cr, fit, rd, _, _⟩ => ⟨b, o, tg, e, cr, fit, rd⟩⟩

/-! ## Common preconditions and frames

A trap stops the run with its frames on the stack, their locals alive: a trap's postcondition says what
it kept below the call (`KeepsAll`), never that nothing above it is alive. -/

/-- A fresh memory, `this` the `String`, through the root, and the arguments after it. -/
def StrPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (args : List Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = .ptr pb off 0 :: args ∧ StrAt m pb off s t

/-- A call that only loads, and leaves the `String` as it was. -/
def Reads (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m m' : Mem) : Prop := StrAt m' pb off s t ∧ Loads m m'

/-- A call that may write the `String`'s 32 bytes and its storage: everything else below `m.next` as it
was, no block from `m.next` on alive but the storage it now owns, the old storage owned still or freed. -/
structure Rewrites (pb off : Nat) (m m' : Mem) : Prop where
  keeps : KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off)
  old : ∀ hb, Owns m pb off hb → Owns m' pb off hb ∨ (m'.blocks hb).alive = false
  new : ∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b
  fresh : m'.Fresh
  next : m.next ≤ m'.next

/-- A call that throws after loading only: the `String` as it was, nothing allocated. -/
def Intact (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m m' : Mem) : Prop :=
  StrAt m' pb off s t ∧ KeepsAll m.next m m' ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next

/-! ## The library's -/

/-- What a function returning its pointer argument, `tbc::raw`, `std::to_address`, `std::__to_address`,
`std::data` of an array, needs: a fresh memory and the pointer. `VecInt.RawPre`/`RawPost` state it. -/
abbrev IdPre := TbcHeap.Lowered.VecInt.RawPre
abbrev IdPost := TbcHeap.Lowered.VecInt.RawPost

/-- What a constructor storing one pointer at its slot needs, `std::span<T, 24>(T (&)[24])` and
`Array<char, 24>::view()`/`viewMut()`: a fresh memory, the slot, writable for 8 bytes, and the array's
first element `a`, a pointer into a live block with 24 bytes from it. -/
def Slot8Pre (r a : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, a] ∧ m.CanWrite r ∧ Fits m r 8 ∧
    ∃ b o tg, a = .ptr b o tg ∧ (m.blocks b).alive = true ∧ o + 24 ≤ (m.blocks b).size

/-- It stores `a` at the slot, a span's `__data_`, and writes nothing else. -/
def Slot8Post (r a : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read r .ptr = some a ∧ Writes m m' r 8
  | _, _ => False

/-- What `size()` of a `std::span<T, 24>` needs: a fresh memory and `this`. -/
def ThisPre (r : Value) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = [r] ∧ MemTy.ptr.admits r = true

/-- It returns 24 and touches nothing. -/
def Size24Post (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int 24 ∧ Untouched m m'
  | _, _ => False

/-- What `operator[](i)` of a `std::span<T, 24>` needs: a fresh memory, `this` a span whose `__data_`
points to 24 bytes of a live block, and an index, a `std::size_t`. -/
def Index24Pre (r : Value) (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .int i] ∧ i < 2 ^ 64 ∧ m.CanRead r ∧ m.read r .ptr = some (.ptr b o tg) ∧
    (m.blocks b).alive = true ∧ o + 24 ≤ (m.blocks b).size

/-- It returns the address of element `i`, or traps past 24; it only loads. -/
def Index24Post (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => i < 24 ∧ p = .ptr b (o + i) tg ∧ Loads m m'
  | .trap, m' => 24 ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `Array<char, 24>::operator[](i) const` and `atMut(i)` need: a fresh memory, `this` the array,
24 bytes of a live block, and an index, a `std::size_t`. -/
def ArrIndexPre (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o tg, .int i] ∧ i < 2 ^ 64 ∧ (m.blocks b).alive = true ∧ o + 24 ≤ (m.blocks b).size

/-- It returns the address of byte `i`, or traps past 24, and changes nothing below the call. -/
def ArrIndexPost (b o : Nat) (tg : Tag) (i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => i < 24 ∧ p = .ptr b (o + i) tg ∧ Untouched m m'
  | .trap, m' => 24 ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `Array<char, 24>::data() const` needs: a fresh memory and `this`, 24 bytes of a live block. -/
def ArrDataPre (a : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [a] ∧ ∃ b o tg, a = .ptr b o tg ∧ (m.blocks b).alive = true ∧ o + 24 ≤ (m.blocks b).size

/-- It returns `this`, the first byte's address, and changes nothing below the call. -/
def ArrDataPost (a : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => p = a ∧ Untouched m m'
  | _, _ => False

/-- What `std::string_view(data, size)` needs: a fresh memory, the slot, writable for 16 bytes, the data,
a pointer, and the size, at most `PTRDIFF_MAX`, which libc++'s hardened constructor checks. -/
def ViewCtorPre (r p : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, p, .int n] ∧ m.CanWrite r ∧ Fits m r 16 ∧ MemTy.ptr.admits p = true ∧ n ≤ ptrdiffMax

/-- It stores the data and the size, and writes nothing else. -/
def ViewCtorPost (r p : Value) (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read r .ptr = some p ∧ m'.read (r.shift 8) u64 = some (.int n) ∧ Writes m m' r 16
  | _, _ => False

/-- What `std::string_view()` needs: a fresh memory and the slot, writable for 16 bytes. -/
def ViewNullPre (r : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r] ∧ m.CanWrite r ∧ Fits m r 16

/-- It stores null and 0. -/
def ViewNullPost (r : Value) (m : Mem) (vs : List Value) : Outcome → Mem → Prop := ViewCtorPost r .null 0 m vs

/-- What `size()`, `data()` and `empty()` of a `std::string_view` need: a fresh memory, and `this` a view
of `n` bytes at `p`. -/
def ViewPre (r p : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r] ∧ m.CanRead r ∧ m.read r .ptr = some p ∧ m.read (r.shift 8) u64 = some (.int n)

/-- `size()` returns the size, and only loads. -/
def ViewSizePost (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int n ∧ Loads m m'
  | _, _ => False

/-- `data()` returns the data, and only loads. -/
def ViewDataPost (p : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = p ∧ Loads m m'
  | _, _ => False

/-- `empty()` returns whether the size is 0, and only loads. -/
def ViewEmptyPost (n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int (if n = 0 then 1 else 0) ∧ Loads m m'
  | _, _ => False

/-- What `std::span<char>(data, count)` and `spanOver<char>(data, count)` need: a fresh memory, the slot,
writable for 16 bytes, and `count` bytes at `data`, which is null only when there are none: libc++'s
hardened constructor checks it, and the comparison with null reads its block alive. -/
def SpanCtorPre (r p : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, p, .int n] ∧ m.CanWrite r ∧ Fits m r 16 ∧ n < 2 ^ 64 ∧
    (p = .null ∧ n = 0 ∨ ∃ b o tg, p = .ptr b o tg ∧ (m.blocks b).alive = true)

/-- It stores the data and the count, and writes nothing else. -/
def SpanCtorPost (r p : Value) (n : Nat) (m : Mem) (vs : List Value) : Outcome → Mem → Prop := ViewCtorPost r p n m vs

/-- What `size()` of a `std::span<char>` needs: a fresh memory and `this` a span of `n` bytes. -/
def SpanSizePre (r : Value) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r] ∧ m.CanRead r ∧ m.read (r.shift 8) u64 = some (.int n)

/-- What `operator[](i)` of a `std::span<char>` needs: a fresh memory, `this` a span of `n` bytes of a live
block at `b`, `o`, and an index, a `std::size_t`. -/
def SpanIndexPre (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .int i] ∧ i < 2 ^ 64 ∧ m.CanRead r ∧ m.read r .ptr = some (.ptr b o tg) ∧
    m.read (r.shift 8) u64 = some (.int n) ∧ (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size

/-- It returns the address of element `i`, or traps past `n`; it only loads. -/
def SpanIndexPost (b o : Nat) (tg : Tag) (n i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => i < n ∧ p = .ptr b (o + i) tg ∧ Loads m m'
  | .trap, m' => n ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

/-! ## `String`'s reads -/

/-- `tag()` returns the tag byte, unsigned. -/
def TagPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int (tagOf s) ∧ Reads pb off s t m m'
  | _, _ => False

/-- `onHeap()` returns whether the storage is on the heap. -/
def OnHeapPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int (if s.heap then 1 else 0) ∧ Reads pb off s t m m'
  | _, _ => False

/-- `size()` returns the size. -/
def SizePost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int s.size ∧ Reads pb off s t m m'
  | _, _ => False

/-- `capacity()` returns the capacity. -/
def CapacityPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int s.bytes.cap ∧ Reads pb off s t m m'
  | _, _ => False

/-- `empty()` returns whether the size is 0. -/
def EmptyPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .int (if s.size = 0 then 1 else 0) ∧ Reads pb off s t m m'
  | _, _ => False

/-- `data()` returns the first byte's address, from which the text and its NUL read. -/
def DataPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => DataOf m pb off s p ∧ Reads pb off s t m m'
  | _, _ => False

/-- What `view()` needs: the `String`, and the result's slot, writable for 16 bytes, apart from it and its storage. -/
def ViewOfPre (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ StrAt m pb off s t ∧ m.CanWrite r ∧ Fits m r 16 ∧ Disjoint r (.ptr pb off 0) ∧
    ∀ hb, Owns m pb off hb → Disjoint r (.ptr hb 0 0)

/-- `view()` stores the first byte's address and the size at the slot; the `String` is as it was. -/
def ViewOfPost (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ p, DataOf m pb off s p ∧ m'.read r .ptr = some p ∧ m'.read (r.shift 8) u64 = some (.int s.size) ∧
      StrAt m' pb off s t ∧ Writes m m' r 16
  | _, _ => False

/-- What `storageOf(heap)` needs: its `Heap` at `+8` of the `String`'s 32 bytes, of which it reads only
`data`, the start of live storage `hb` apart from the `String`, and `capacity | heap_flag`; and the
result's slot, writable for 16 bytes, apart from the `String`. It asks no more, so that `push` and
`setSize` call it between storing a new size and the NUL after it. -/
def StoragePre (r : Value) (pb off hb cap : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb (off + 8) 0] ∧ m.Own pb ∧ off + 32 ≤ (m.blocks pb).size ∧ hb ≠ pb ∧ Owns m pb off hb ∧
    m.read (.ptr pb (off + 24) 0) u64 = some (.int (cap + heapFlag)) ∧ cap < 2 ^ 62 ∧ (m.blocks hb).alive = true ∧
    m.CanWrite r ∧ Fits m r 16 ∧ Disjoint r (.ptr pb off 0)

/-- It stores a span over the storage, `capacity + 1` bytes, and writes nothing else. -/
def StoragePost (r : Value) (hb cap : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read r .ptr = some (.ptr hb 0 0) ∧ m'.read (r.shift 8) u64 = some (.int (cap + 1)) ∧
      Writes m m' r 16
  | _, _ => False

/-! ## `String`'s writes -/

/-- What `setInlineSize(n)` needs: a fresh memory, `this`'s 32 bytes in a block reached only through
its root, and a size, a `std::size_t`. -/
def SetInlinePre (pb off n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int n] ∧ m.Own pb ∧ off + 32 ≤ (m.blocks pb).size ∧ n < 2 ^ 64

/-- It stores the NUL at inline byte `n` and the tag `23 - n`, and writes nothing else; past 23,
`Array<char, 24>::atMut` traps, before any store. -/
def SetInlinePost (pb off n : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => n ≤ 23 ∧ m'.read (.ptr pb (off + 8 + n) 0) i8 = some (.int 0) ∧
      m'.read (.ptr pb (off + 31) 0) i8 = some (.int (23 - n)) ∧ m'.Own pb ∧
      KeepsOut m.next m m' [(.ptr pb (off + 8 + n) 0, 1), (.ptr pb (off + 31) 0, 1)] (fun _ => False) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | .trap, m' => 23 < n ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `String(memory)` needs: a fresh memory, `this`'s 32 bytes in a block reached only through its
root, and the allocator, a pointer. -/
def CtorPre (pb off : Nat) (q : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, q] ∧ m.Own pb ∧ off + 32 ≤ (m.blocks pb).size ∧ MemTy.ptr.admits q = true

/-- It leaves an empty inline `String` with the allocator, and writes nothing but its 32 bytes. -/
def CtorPost (pb off : Nat) (q : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => StrAt m' pb off TbcDs.Str.empty [] ∧ m'.read (.ptr pb off 0) .ptr = some q ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- `release()` frees the storage, if on the heap, and changes nothing else below the call, the
`String`'s bytes included. -/
def ReleasePost (pb off : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => KeepsOut m.next m m' [] (Owns m pb off) ∧ (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- `~String()` frees the storage, if on the heap; its `this` is `dead_on_return`, so it says nothing of the
`String`'s bytes, as `VecInt.DtorPost`. -/
def DtorPost (pb off : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧
      (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- What `roundedCapacity(count)` needs: a fresh memory and a count, a `std::size_t`. -/
def RoundedPre (c : Nat) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = [.int c] ∧ c < 2 ^ 64

/-- It returns `TbcDs`'s `rounded`, or throws `std::bad_array_new_length` where it traps; it changes
nothing below the call. -/
def RoundedPost (c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => ∃ r, TbcDs.Str.rounded maximum c = .ok r ∧ v = .int r ∧ Untouched m m'
  | .unwind e, m' => e = "std::bad_array_new_length" ∧ TbcDs.Str.rounded maximum c = .trap ∧ Untouched m m'
  | _, _ => False

/-- What `grownCapacity(added)` needs: the `String` and a count, a `std::size_t`. -/
def GrownPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (a : Nat) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [.int a] m vs ∧ a < 2 ^ 64

/-- `grownCapacity(added)` returns `TbcDs`'s `grown`, or throws `std::bad_array_new_length` where it
traps; it only loads. -/
def GrownPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (a : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some v), m' => ∃ g, TbcDs.Str.grown maximum s a = .ok g ∧ v = .int g ∧ Reads pb off s t m m'
  | .unwind e, m' => e = "std::bad_array_new_length" ∧ TbcDs.Str.grown maximum s a = .trap ∧ Reads pb off s t m m'
  | _, _ => False

/-- What `reallocate(capacity, text)` needs: the `String`, a capacity that holds the bytes and the text,
`rounded` gives no larger, and the text, a `string_view` passed as its data and size, in any block, the
`String`'s own bytes included: it is copied before the old storage is released. -/
def ReallocPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (cap : Nat) (p : Value) (x : List Char) (m : Mem)
    (vs : List Value) : Prop :=
  StrPre pb off s t [.int cap, p, .int x.length] m vs ∧ t.length + x.length ≤ cap ∧ cap < 2 ^ 62 ∧
    TextAny m p x

/-- On a return, the `String` holds the text followed by `x` in new storage of `cap` bytes, the only block
from `m.next` on alive, the old storage freed, its allocator as it was. On `malloc`'s null, `std::bad_alloc`
unwinds with the `String` as it was and nothing allocated, which `TbcDs`, whose operations cannot fail,
does not state. -/
def ReallocPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (cap : Nat) (x : List Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s' hb, s.reallocate cap x = .ok s' ∧ StrAt m' pb off s' (t ++ x) ∧ Owns m' pb off hb ∧
      m.next ≤ hb ∧ (∀ hb', Owns m pb off hb' → (m'.blocks hb').alive = false) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ Rewrites pb off m m'
  | .unwind e, m' => e = "std::bad_alloc" ∧ Intact pb off s t m m'
  | _, _ => False

/-! ## `String`'s public members -/

/-- What `reserve(count)`, `truncate(count)` and `resizeForOverwrite(count)` need: the `String` and a count, a
`std::size_t`. -/
def ReservePre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [.int c] m vs ∧ c < 2 ^ 64

/-- `reserve(count)`: within the capacity, it only loads; past it, the `String` holds its text in new
storage of `TbcDs`'s `reserve`, a block from `m.next` on, the old freed. Either way its allocator is as it
was. `std::bad_array_new_length` past the maximum, and `std::bad_alloc` on `malloc`'s null, only past the
capacity where `reserve` does not trap, leave it as it was. -/
def ReservePost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.reserve maximum c = .ok s' ∧ StrAt m' pb off s' t ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      ((c ≤ s.bytes.cap ∧ Loads m m') ∨ (s.bytes.cap < c ∧ Rewrites pb off m m' ∧
        (∀ hb', Owns m pb off hb' → (m'.blocks hb').alive = false) ∧ ∃ hb, Owns m' pb off hb ∧ m.next ≤ hb))
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ s.reserve maximum c = .trap) ∨
      (e = "std::bad_alloc" ∧ s.bytes.cap < c ∧ s.reserve maximum c ≠ .trap)) ∧ Intact pb off s t m m'
  | _, _ => False

/-- What `push(c)` needs: the `String` and a byte, as a `char`. -/
def PushPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Char) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [.int (sbyte c)] m vs ∧ c.toNat < 256

/-- `push(c)`: the `String` holds the text with `c` appended, as `TbcDs`'s `push` gives it, its allocator as
it was: with room, in place, the storage it owned kept and nothing allocated; without, in grown storage, a
block from `m.next` on, the old freed. `std::bad_array_new_length` where `push` traps, and `std::bad_alloc`
on `malloc`'s null, only without room where `push` does not trap, leave it as it was. -/
def PushPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (c : Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', s.push maximum c = .ok s' ∧ StrAt m' pb off s' (t ++ [c]) ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ Rewrites pb off m m' ∧
      ((s.size < s.bytes.cap ∧ (∀ hb, Owns m pb off hb → Owns m' pb off hb) ∧ m'.DeadFrom m.next) ∨
        (s.bytes.cap ≤ s.size ∧ (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
          ∃ hb, Owns m' pb off hb ∧ m.next ≤ hb))
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ s.push maximum c = .trap) ∨
      (e = "std::bad_alloc" ∧ s.bytes.cap ≤ s.size ∧ s.push maximum c ≠ .trap)) ∧ Intact pb off s t m m'
  | _, _ => False

/-! ## Facts about the representation -/

theorem StrAt.lt {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) (fresh : m.Fresh) :
    pb < m.next := by
  refine Nat.lt_of_not_le fun le => ?_
  have := h.own.1
  rw [fresh pb le] at this
  cases this

/-- A `String` whose block did not change is as it was. -/
theorem TextAt.of_reads {m m' : Mem} {b o : Nat} {t : List Char}
    (e : ∀ off ty, m'.read (.ptr b off 0) ty = m.read (.ptr b off 0) ty) (h : TextAt m b o t) : TextAt m' b o t :=
  ⟨fun i hi => by rw [e]; exact h.1 i hi, by rw [e]; exact h.2⟩

end TbcHeap.Lowered.StringInt
