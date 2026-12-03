import TbcHeap.StringSpec
import TbcHeap.Lowered.MapInt
import TbcDs.Map

/-!
# `ds::Map<int, int, SystemAllocator, KeyBits>`'s representation and the triples of its lowered functions

The theorems of `MapBits.lean`, `MapLeaf.lean`, `MapLocate.lean`, `MapUpdate.lean` and `MapLife.lean`
are about the functions `tbc-lint --emit-heap` lowers `lib/tbc/tests/fixtures/heap/map_int.cpp` to, as
`TbcHeap/Lowered/MapInt.lean` holds them, run as `program`. This file states what each needs and gives.

## The representation

`MapAt m pb off g st`: the `Map` at `off` in block `pb`, reached only through its root (`Own`), holds
`memory_` at `+0`, `control_` at `+8`, `entries_` at `+16`, `mask_` at `+24`, `size_` at `+32` and
`growth_left_` at `+40`, and is one of:

- empty (`mask_ = 0`): `control_` is the start of the global `empty_group`, at block `g`, whose eight
  bytes are the sentinel and seven empty slots, and `entries_` is null;
- with storage (`mask_ + 1` a power of two, at least 8): `control_` is the start of a heap block of
  `9 * (mask_ + 1)` bytes, reached only through its root, apart from the `Map`'s and the global's, that
  holds the `mask_ + 8` control bytes, as `int8_t`s, and from `mask_ + 9`, `entriesOffset`, the `mask_`
  entries, each a key and a value, `int`s, of which the full slots' are constructed; `entries_` points there.

`st.map`, a `TbcDs.MapM Int Int`, is the model: its control bytes are the block's (`Ctrl.byte`), and a
slot's entry is the key and value read there. It keeps `Inv` and `ProbeInv` for the probe start and the
byte of `KeyBits`'s hash, `key mod 2^64` (`start`, `tag`), and no two full slots hold one key
(`Unique`). `size_` counts the full slots; `growth_left_` is 0 for the empty map and leaves an empty slot
beyond it otherwise, so that every probe ends.

The hash is the fixture's `KeyBits`, a key's bits; the proofs about the table use only that it is a
function of the key (`start`, `tag`).
-/

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcHeap.Lowered.OptionInt (OptMut)
open TbcDs (Ctrl)

/-! ## Control bytes and hashes -/

/-- The `int8_t` a control byte holds: empty `-128`, removed `-2`, the sentinel `-1`, a full slot its
seven bits of hash. -/
def ctrlByte : Ctrl → Int
  | .empty => -128
  | .removed => -2
  | .sentinel => -1
  | .full bits => bits

/-- A control byte as `memcpy` copies it into a word: its `int8_t` modulo 256. -/
def ctrlBits (c : Ctrl) : Nat := (ctrlByte c % 256).toNat

/-- The unsigned word of 8 bytes, little endian, as `Group::load` reads it: byte `r` is `x r` modulo 256. -/
def word8 (x : Nat → Int) : Nat :=
  (x 0 % 256).toNat + 256 * ((x 1 % 256).toNat + 256 * ((x 2 % 256).toNat + 256 * ((x 3 % 256).toNat +
    256 * ((x 4 % 256).toNat + 256 * ((x 5 % 256).toNat + 256 * ((x 6 % 256).toNat + 256 * (x 7 % 256).toNat))))))

/-- The word of the 8 control bytes of a group. -/
def wordOf (c : Nat → Ctrl) : Nat := word8 fun r => ctrlByte (c r)

/-- The word with the top bit of byte `r` set for each `r < 8` that `p` holds of, and no other bit, as
`match`, `matchEmpty` and `matchEmptyOrRemoved` give. -/
def maskOf (p : Nat → Bool) : Nat :=
  (List.range 8).foldr (fun r acc => acc + if p r then 128 * 256 ^ r else 0) 0

/-- `KeyBits`: the key's bits as a `uint64_t`. -/
def hashOf (k : Int) : Nat := (k % 2 ^ 64).toNat

/-- The slot a key's probe starts at, `(hash >> 7) & mask`. -/
def start (mask : Nat) (k : Int) : Nat := hashOf k / 128 % (mask + 1)

/-- The byte a full slot keeps of its key's hash, `hash & 127`. -/
def tag (k : Int) : Nat := hashOf k % 128

/-! ## The words `Group` computes, on `uint64_t` -/

def lowBits : Nat := 0x0101010101010101
def highBits : Nat := 0x8080808080808080
def ones : Nat := 2 ^ 64 - 1

/-- `Group::match(word, tag)`: `(d - low_bits) & ~d & high_bits` for `d = word ^ (low_bits * tag)`. -/
def matchW (w t : Nat) : Nat :=
  let d := w ^^^ (lowBits * t % 2 ^ 64)
  (d + 2 ^ 64 - lowBits) % 2 ^ 64 &&& (ones ^^^ d) &&& highBits

/-- `Group::matchEmpty(word)`: `word & ~(word << 6) & high_bits`. -/
def matchEmptyW (w : Nat) : Nat := w &&& (ones ^^^ (w * 64 % 2 ^ 64)) &&& highBits

/-- `Group::matchEmptyOrRemoved(word)`: `word & ~(word << 7) & high_bits`. -/
def matchFreeW (w : Nat) : Nat := w &&& (ones ^^^ (w * 128 % 2 ^ 64)) &&& highBits

/-- `Group::first(matches)`: `countr_zero(matches) >> 3`. -/
def firstW (x : Nat) : Nat := (if x = 0 then 64 else TbcHeap.trailingZeros 64 x) / 8

/-- `Group::lastFromEnd(matches)`: `countl_zero(matches) >> 3`. -/
def lastFromEndW (x : Nat) : Nat := (if x = 0 then 64 else 64 - (Nat.log2 x + 1)) / 8

/-- `growthOf(capacity)`: `capacity - (capacity + 1) / 8`, on `std::size_t`. -/
def growthW (c : Nat) : Nat := (c + 2 ^ 64 - (c + 1) % 2 ^ 64 / 8) % 2 ^ 64

/-! ## The model's state -/

/-- What a `Map` holds: the table, `size_`, `growth_left_`, and `memory_`. -/
structure MapState where
  map : TbcDs.MapM Int Int
  size : Nat
  growth : Nat
  memory : Value

/-- The empty map's control bytes: the sentinel, then empty slots. -/
def emptyGroup (i : Nat) : Ctrl := if i = 0 then .sentinel else .empty

/-- A `Map` as its constructor and `release` leave it. -/
def emptyState (q : Value) : MapState :=
  { map := { mask := 0, control := emptyGroup, entries := fun _ => none }, size := 0, growth := 0, memory := q }

/-- A key or a value, an `int`. -/
def IntOk (k : Int) : Prop := -2 ^ 31 ≤ k ∧ k < 2 ^ 31

/-! ## The representation -/

/-- The global `gl` is loaded at block `g`: its symbol names `g`, alive, reached only through its root,
of its size, and each of its cells reads the value its constant initializer gives. -/
def GlobalAt (gl : Global) (m : Mem) (g : Nat) : Prop :=
  m.globals gl.name = some g ∧ m.Own g ∧ (m.blocks g).size = gl.size ∧
    ∀ c ∈ gl.cells, m.read (.ptr g c.1 0) c.2.1 = some (.int c.2.2)

/-- The `mask + 8` control bytes from `o` in block `b` are the model's. -/
def CtrlAt (m : Mem) (b o : Nat) (s : TbcDs.MapM Int Int) : Prop :=
  ∀ i < s.mask + 8, m.read (.ptr b (o + i) 0) i8 = some (.int (ctrlByte (s.control i)))

/-- Each constructed entry of a slot below `mask` is the key and the value at its place from `o`. -/
def EntriesAt (m : Mem) (b o : Nat) (s : TbcDs.MapM Int Int) : Prop :=
  ∀ i < s.mask, ∀ k v, s.entries i = some (k, v) →
    m.read (.ptr b (o + 8 * i) 0) i32 = some (.int k) ∧ m.read (.ptr b (o + 8 * i + 4) 0) i32 = some (.int v)

/-- The storage of a table of `mask` slots: a heap block of `9 * (mask + 1)` bytes, reached only
through its root, holding the control bytes and, from `mask + 9`, the entries. -/
structure StorageAt (m : Mem) (hb : Nat) (s : TbcDs.MapM Int Int) : Prop where
  own : m.Own hb
  heap : (m.blocks hb).kind = .heap
  size : (m.blocks hb).size = 9 * (s.mask + 1)
  ctrl : CtrlAt m hb 0 s
  entries : EntriesAt m hb (s.mask + 9) s

/-- The `Map` at `off` in block `pb` holds `st`; `g` is the block of `empty_group`. -/
structure MapAt (m : Mem) (pb off g : Nat) (st : MapState) : Prop where
  own : m.Own pb
  fits : off + 48 ≤ (m.blocks pb).size
  apart : pb ≠ g
  global : GlobalAt empty_groupGlobal m g
  memory : m.read (.ptr pb off 0) .ptr = some st.memory
  memoryPtr : MemTy.ptr.admits st.memory = true
  mask : m.read (.ptr pb (off + 24) 0) u64 = some (.int st.map.mask)
  size : m.read (.ptr pb (off + 32) 0) u64 = some (.int st.size)
  growth : m.read (.ptr pb (off + 40) 0) u64 = some (.int st.growth)
  inv : st.map.Inv
  probe : st.map.ProbeInv (start st.map.mask) tag
  unique : st.map.Unique
  bits : ∀ i < st.map.mask + 8, ∀ b, st.map.control i = .full b → b < 128
  keys : ∀ i < st.map.mask, ∀ k v, st.map.entries i = some (k, v) → IntOk k ∧ IntOk v
  count : st.size = st.map.fullCount
  /-- No slot below `mask` holds the sentinel's byte: the C++ writes it only at `mask`. -/
  noSentinel : st.map.NoSentinel
  storage :
    (st.map.mask = 0 ∧ st.growth = 0 ∧ m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr g 0 0) ∧
      m.read (.ptr pb (off + 16) 0) .ptr = some .null ∧ CtrlAt m g 0 st.map ∧ ∀ i, st.map.entries i = none) ∨
    (7 ≤ st.map.mask ∧ st.growth + 1 ≤ st.map.emptyCount ∧ 9 * (st.map.mask + 1) ≤ ptrdiffMax ∧
      ∃ hb, hb ≠ pb ∧ hb ≠ g ∧ m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0) ∧
        m.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0) ∧ StorageAt m hb st.map)

/-- Block `hb` is the storage the `Map` at `off` in block `pb` holds in `m`. -/
def Storage (m : Mem) (pb off : Nat) (hb : Nat) : Prop :=
  (∃ M : Nat, m.read (.ptr pb (off + 24) 0) u64 = some (.int M) ∧ 0 < M) ∧
    m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0)

/-- What a call from `m` that changes the `Map` at `off` in block `pb` and its storage, and nothing else
below `m.next` but permissions, leaves: no block of it alive from `m.next` on, and the storage it leaves
the one it had, so that a pointer into it, as `find` returns, stays one into the storage `MapAt` holds. -/
structure MapFrame (m m' : Mem) (pb off : Nat) : Prop where
  keeps : KeepsOut m.next m m' [(.ptr pb off 0, 48)] (Storage m pb off)
  fresh : m'.Fresh
  dead : m'.DeadFrom m.next
  next : m.next ≤ m'.next
  same : ∀ hb, Storage m' pb off hb → Storage m pb off hb

/-! ## Leaf triples

A function of values alone returns one and touches nothing. -/

/-- A fresh memory and the arguments. -/
def ArgsPre (args : List Value) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = args

/-- It returns `v` and changes nothing below the call; it neither traps nor throws. -/
def RetPost (v : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some w), m' => w = v ∧ Untouched m m'
  | _, _ => False

/-- What `match(word, tag)` needs: a word and a byte. -/
def MatchPre (w t : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.int w, .int t] ∧ w < 2 ^ 64 ∧ t < 256

/-- What a function of a word needs: a fresh memory and the word. -/
def WordPre (w : Nat) (m : Mem) (vs : List Value) : Prop := m.Fresh ∧ vs = [.int w] ∧ w < 2 ^ 64

/-- What `Group::load` and `readWord` need: a span, by value, of `n` bytes at `b`, `o`, which reads the
first 8 as `int8_t`s `x 0`, ..., `x 7` when it has 8, through a tag that may read it, as `memcpy`
reads. -/
def LoadPre (b o n : Nat) (x : Nat → Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o 0, .int n] ∧ n < 2 ^ 64 ∧ (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size ∧
    m.CanRead (.ptr b o 0) ∧ (8 ≤ n → ∀ r < 8, m.read (.ptr b (o + r) 0) i8 = some (.int (x r)))

/-- It returns the word of the 8 bytes and only loads; it traps when the span has fewer, as libc++'s
hardened `first` does. -/
def LoadPost (n : Nat) (x : Nat → Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => 8 ≤ n ∧ v = .int (word8 x) ∧ Loads m m'
  | .trap, m' => n < 8 ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `std::span<T>::operator[](i)` of `T` of `s` bytes needs: `this` a span of `n` elements of a live
block at `b`, `o`, and an index. -/
def IndexPre (s : Nat) (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .int i] ∧ i < 2 ^ 64 ∧ m.CanRead r ∧ m.read r .ptr = some (.ptr b o tg) ∧
    m.read (r.shift 8) u64 = some (.int n) ∧ (m.blocks b).alive = true ∧ o + s * n ≤ (m.blocks b).size

/-- It returns the address of element `i`, or traps past `n`; it only loads. -/
def IndexPost (s : Nat) (b o : Nat) (tg : Tag) (n i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => i < n ∧ p = .ptr b (o + s * i) tg ∧ Loads m m'
  | .trap, m' => n ≤ i ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `subspan(offset)` of a span of `int8_t`s, its count `dynamic_extent`, needs: the result's slot,
writable for 16 bytes, `this` a span of `n` bytes of a live block at `b`, `o`, and an offset. -/
def SubspanPre (r t : Value) (b o n i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, t, .int i, .int (2 ^ 64 - 1)] ∧ i < 2 ^ 64 ∧ m.CanWrite r ∧ Fits m r 16 ∧
    m.CanRead t ∧ m.read t .ptr = some (.ptr b o 0) ∧ m.read (t.shift 8) u64 = some (.int n) ∧ n < 2 ^ 64 ∧
    (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size ∧ (∀ tb toff tt rb roff rt, t = .ptr tb toff tt →
      r = .ptr rb roff rt → tb ≠ rb)

/-- It writes the span of the bytes from `i`, or traps past `n`. -/
def SubspanPost (r : Value) (b o n i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => i ≤ n ∧ m'.read r .ptr = some (.ptr b (o + i) 0) ∧ m'.read (r.shift 8) u64 = some (.int (n - i)) ∧
      Writes m m' r 16
  | .trap, m' => n < i ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `first(count)` of a span of `int8_t`s needs: the result's slot, writable for 16 bytes, `this` a
span of `n` bytes of a live block at `b`, `o`, in another block than the slot's, as a load through
`this` makes another tag of its block foreign, and a count. -/
def FirstPre (r t : Value) (b o n c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, t, .int c] ∧ c < 2 ^ 64 ∧ m.CanWrite r ∧ Fits m r 16 ∧
    m.CanRead t ∧ m.read t .ptr = some (.ptr b o 0) ∧ m.read (t.shift 8) u64 = some (.int n) ∧ n < 2 ^ 64 ∧
    (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size ∧ (∀ tb toff tt rb roff rt, t = .ptr tb toff tt →
      r = .ptr rb roff rt → tb ≠ rb)

/-- It writes the span of the first `c` bytes, or traps past `n`. -/
def FirstPost (r : Value) (b o n c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => c ≤ n ∧ m'.read r .ptr = some (.ptr b o 0) ∧ m'.read (r.shift 8) u64 = some (.int c) ∧
      Writes m m' r 16
  | .trap, m' => n < c ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `controlView()`, `controlMut()`, `entriesView()` and `entriesMut()` need: the result's slot,
writable for 16 bytes, apart from the `Map`, and the `Map`'s pointer field at `+field` and `mask_`, the
pointer null only when the count is 0 and otherwise into a live block. -/
def FieldViewPre (field : Nat) (count : Nat → Nat) (r : Value) (pb off : Nat) (p : Value) (M : Nat) (m : Mem)
    (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ m.CanWrite r ∧ Fits m r 16 ∧ m.Own pb ∧ off + 48 ≤ (m.blocks pb).size ∧
    m.read (.ptr pb (off + field) 0) .ptr = some p ∧ m.read (.ptr pb (off + 24) 0) u64 = some (.int M) ∧
    count M < 2 ^ 64 ∧ (p = .null ∧ count M = 0 ∨ ∃ b o, p = .ptr b o 0 ∧ (m.blocks b).alive = true) ∧
    ∀ rb roff rt, r = .ptr rb roff rt → rb ≠ pb

/-- It writes the span of `count mask_` elements at the pointer. -/
def FieldViewPost (count : Nat → Nat) (r p : Value) (M : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read r .ptr = some p ∧ m'.read (r.shift 8) u64 = some (.int (count M)) ∧ Writes m m' r 16
  | _, _ => False

/-- What `setControl(control, index, byte)` needs: a span, by value, of the `mask + 8` control bytes at
`cb`, `co` of a table of `mask + 1` slots, a power of two, writable, and a slot below `mask` and a byte. -/
def SetCtrlPre (cb co M i : Nat) (c : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr cb co 0, .int (M + 8), .int i, .int c] ∧ (∃ k, M + 1 = 2 ^ k) ∧ 7 ≤ M ∧ M < 2 ^ 60 ∧
    i < M ∧ -128 ≤ c ∧ c < 128 ∧ m.CanWrite (.ptr cb co 0) ∧ co + M + 8 ≤ (m.blocks cb).size

/-- The place of the copy of slot `i`'s byte: `((i - 7) & mask) + 7`, slot `i` itself unless `i < 7`. -/
def mirror (M i : Nat) : Nat := if i < 7 then M + 1 + i else i

/-- It writes the byte at slot `i` and at its copy, and no other byte. -/
def SetCtrlPost (cb co M i : Nat) (c : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read (.ptr cb (co + i) 0) i8 = some (.int c) ∧
      m'.read (.ptr cb (co + mirror M i) 0) i8 = some (.int c) ∧
      (∀ j t ty, j + ty.width ≤ co + i ∨ co + i + 1 ≤ j → j + ty.width ≤ co + mirror M i ∨ co + mirror M i + 1 ≤ j →
        m'.read (.ptr cb j t) ty = m.read (.ptr cb j t) ty) ∧
      Writes m m' (.ptr cb co 0) (M + 8)
  | _, _ => False

/-- What `emptyControl()` needs: a fresh memory and the global. -/
def EmptyControlPre (g : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [] ∧ GlobalAt empty_groupGlobal m g

/-- What `construct_at(entry, key, value)` needs: the entry's 8 bytes writable, and the key and the value,
`int`s, at two places of other blocks. -/
def ConstructPre (p kp vp : Value) (k v : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p, kp, vp] ∧ m.CanWrite p ∧ Fits m p 8 ∧ m.read kp i32 = some (.int k) ∧
    m.read vp i32 = some (.int v) ∧ m.CanRead kp ∧ m.CanRead vp ∧
    TbcHeap.Lowered.OptionInt.Disjoint p kp ∧ TbcHeap.Lowered.OptionInt.Disjoint p vp

/-- It writes the key and the value and returns the entry. -/
def ConstructPost (p : Value) (k v : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some q), m' => q = p ∧ m'.read p i32 = some (.int k) ∧ m'.read (p.shift 4) i32 = some (.int v) ∧
      Writes m m' p 8
  | _, _ => False

/-- What `destroy_at(entry)` needs: an entry, writable, that holds two `int`s. -/
def DestroyPre (p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ m.CanWrite p ∧ Fits m p 8 ∧ (∃ k, m.read p i32 = some (.int k)) ∧
    ∃ v, m.read (p.shift 4) i32 = some (.int v)

/-- Both `int`s end. -/
def DestroyPost (p : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => m'.read p i32 = none ∧ m'.read (p.shift 4) i32 = none ∧ Writes m m' p 8
  | _, _ => False

/-- What `firstFree(control, hash)` needs: a span, by value, of the `mask + 8` control bytes at `cb`,
`co` of a table `s` that keeps `Inv`, has an empty slot, and whose full bytes are below 128, and a hash. -/
def FirstFreePre (cb co : Nat) (s : TbcDs.MapM Int Int) (h : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr cb co 0, .int (s.mask + 8), .int h] ∧ h < 2 ^ 64 ∧ s.Inv ∧ 7 ≤ s.mask ∧
    s.mask < 2 ^ 60 ∧ (∃ e < s.mask, s.control e = .empty) ∧
    (∀ i < s.mask + 8, ∀ b, s.control i = .full b → b < 128) ∧ CtrlAt m cb co s ∧
    (m.blocks cb).alive = true ∧ m.CanRead (.ptr cb co 0) ∧ co + s.mask + 8 ≤ (m.blocks cb).size

/-- It returns the first free slot of the hash's probe, as the model's `firstFree` finds it; it only
loads. -/
def FirstFreePost (s : TbcDs.MapM Int Int) (h : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some (.int i)), m' => Loads m m' ∧ ∃ fuel, ∃ n : Nat, i = n ∧ s.firstFree fuel (h / 128 % (s.mask + 1)) 0 = some n
  | _, _ => False

/-! ## The `Map`'s triples -/

/-- What a call that may grow the storage leaves: the `Map` and its storage changed, the old storage
freed, and of the blocks from `m.next` on only the new storage alive. -/
structure GrowFrame (m m' : Mem) (pb off : Nat) : Prop where
  keeps : KeepsOut m.next m m' [(.ptr pb off 0, 48)] (Storage m pb off)
  freed : ∀ hb, Storage m pb off hb → (m'.blocks hb).alive = false
  only : ∀ b, m.next ≤ b → (m'.blocks b).alive = true → Storage m' pb off b
  new : ∀ hb, Storage m' pb off hb → m.next ≤ hb
  fresh : m'.Fresh
  next : m.next ≤ m'.next

/-- What the `Map`'s functions need: a fresh memory, the arguments, `this` first, and the `Map`. -/
def MapPre (pb off g : Nat) (st : MapState) (args : List Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = .ptr pb off 0 :: args ∧ MapAt m pb off g st

/-- `locate(key, hash)`: the slot that holds the key, or `not_found` when none does; it only loads. -/
def LocatePost (pb off g : Nat) (st : MapState) (k : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some (.int r)), m' => Loads m m' ∧ MapAt m' pb off g st ∧
      ((r = 2 ^ 64 - 1 ∧ ∀ v, ¬ st.map.Holds k v) ∨
        ∃ i : Nat, ∃ v, r = i ∧ i < st.map.mask ∧ (st.map.control i).isFull = true ∧ st.map.entries i = some (k, v))
  | _, _ => False

/-- `find(key)`: a pointer to the key's value, or null when the map does not hold it; it only loads. -/
def FindPost (pb off g : Nat) (st : MapState) (k : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some p), m' => Loads m m' ∧ MapAt m' pb off g st ∧
      ((p = .null ∧ ∀ v, ¬ st.map.Holds k v) ∨
        ∃ i v hb, i < st.map.mask ∧ (st.map.control i).isFull = true ∧ st.map.entries i = some (k, v) ∧
          Storage m pb off hb ∧ p = .ptr hb (st.map.mask + 9 + 8 * i + 4) 0 ∧ m'.read p i32 = some (.int v))
  | _, _ => False

/-- `contains(key)`: whether the map holds the key; it only loads. -/
def ContainsPost (pb off g : Nat) (st : MapState) (k : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some b), m' => Loads m m' ∧ MapAt m' pb off g st ∧
      ((b = .int 1 ∧ ∃ v, st.map.Holds k v) ∨ (b = .int 0 ∧ ∀ v, ¬ st.map.Holds k v))
  | _, _ => False

/-- What `grow()` needs: the `Map`, which has no slot to spare. -/
def GrowPre (pb off g : Nat) (st : MapState) (m : Mem) (vs : List Value) : Prop :=
  MapPre pb off g st [] m vs ∧ st.growth = 0

/-- `grow()`: the same map in new storage with a slot to spare, the old storage freed; or, when the
allocation fails, the exception with the `Map` as it was and nothing allocated. It never traps. -/
def GrowPost (pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ st', MapAt m' pb off g st' ∧ st'.memory = st.memory ∧ st'.size = st.size ∧ 0 < st'.growth ∧
      (∀ k w, st'.map.Holds k w ↔ st.map.Holds k w) ∧ GrowFrame m m' pb off
  | .unwind e, m' => e = "std::bad_alloc" ∧ MapAt m' pb off g st ∧ Loads m m'
  | _, _ => False

/-- What `add(hash, key, value)` needs: the `Map`, which does not hold the key, the key's hash, and the
key and the value, `int`s, at places apart from the `Map`, its storage and the global. -/
def AddPre (pb off g : Nat) (st : MapState) (kp vp : Value) (k v : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int (hashOf k), kp, vp] ∧ MapAt m pb off g st ∧ IntOk k ∧ IntOk v ∧
    (∀ w, ¬ st.map.Holds k w) ∧ m.read kp i32 = some (.int k) ∧ m.read vp i32 = some (.int v) ∧
    m.CanRead kp ∧ m.CanRead vp ∧
    ∀ q ∈ [kp, vp], ∀ b o t, q = .ptr b o t → b ≠ pb ∧ b ≠ g ∧ b < m.next ∧ ∀ hb, Storage m pb off hb → b ≠ hb

/-- `st'` is what `add` leaves of `st` with a slot to spare: its table the model's `TbcDs.MapM.add`, the key and the value
under the key's byte in `slot`, the first free slot of its probe (`firstFree`), every other slot and the mask
as they were; `growth_left_` one less when that slot was empty, else the same. -/
def Added (st st' : MapState) (k v : Int) : Prop :=
  ∃ slot fuel, st.map.firstFree fuel (start st.map.mask k) 0 = some slot ∧ slot < st.map.mask ∧
    st'.map = st.map.set slot (.full (tag k)) (some (k, v)) ∧
    st'.growth = st.growth - (if st.map.control slot = .empty then 1 else 0)

/-- `add`: the map holds the key with the value besides what it held, one more entry, in the same
storage when it had a slot to spare, else in new storage; or, when growing fails, the exception and the
`Map` as it was. -/
def AddPost (pb off g : Nat) (st : MapState) (k v : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ st', MapAt m' pb off g st' ∧ st'.memory = st.memory ∧ st'.size = st.size + 1 ∧
      (∀ k' w, st'.map.Holds k' w ↔ (k' = k ∧ w = v) ∨ st.map.Holds k' w) ∧
      (0 < st.growth → MapFrame m m' pb off) ∧ (st.growth = 0 → GrowFrame m m' pb off)
  | .unwind e, m' => st.growth = 0 ∧ e = "std::bad_alloc" ∧
      MapAt m' pb off g st ∧ Loads m m'
  | _, _ => False

/-- What `erase(index)` needs: the `Map` and a full slot. -/
def ErasePre (pb off g : Nat) (st : MapState) (i : Nat) (m : Mem) (vs : List Value) : Prop :=
  MapPre pb off g st [.int i] m vs ∧ i < st.map.mask ∧ (st.map.control i).isFull = true

/-- `erase(index)`: the model's `erase` of the slot, emptied or marked removed, one entry less; only the
`Map` and its storage change. -/
def ErasePost (pb off g : Nat) (st : MapState) (i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ st' empties, MapAt m' pb off g st' ∧ st'.memory = st.memory ∧ st'.map = st.map.erase i empties ∧
      st'.size + 1 = st.size ∧ MapFrame m m' pb off
  | _, _ => False

/-- What `insert(key, value)` needs in general: an `int` key and value. -/
def InsertAnyPre (pb off g : Nat) (st : MapState) (k v : Int) (m : Mem) (vs : List Value) : Prop :=
  MapPre pb off g st [.int k, .int v] m vs ∧ IntOk k ∧ IntOk v

/-- What `insert(key, value)` needs without growing: an `int` key and value, and room for the key, which
the map holds already or has a slot to spare for. -/
def InsertPre (pb off g : Nat) (st : MapState) (k v : Int) (m : Mem) (vs : List Value) : Prop :=
  MapPre pb off g st [.int k, .int v] m vs ∧ IntOk k ∧ IntOk v ∧ (0 < st.growth ∨ ∃ w, st.map.Holds k w)

/-- `insert(key, value)`: false and the map as it was when it holds the key; true and the map holding the
key with the value besides what it held otherwise, one more entry, in the same storage when it had a
slot to spare, the table then the model's `add` (`Added`), else in new storage. Only the `Map` and its
storage change. When growing fails, the exception, and the `Map` as it was with nothing allocated. It never
traps. -/
def InsertPost (pb off g : Nat) (st : MapState) (k v : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => ∃ st', MapAt m' pb off g st' ∧ st'.memory = st.memory ∧
      ((r = .int 0 ∧ (∃ w, st.map.Holds k w) ∧ st' = st ∧ Loads m m') ∨
        (r = .int 1 ∧ (∀ w, ¬ st.map.Holds k w) ∧ st'.size = st.size + 1 ∧
          (∀ k' w, st'.map.Holds k' w ↔ (k' = k ∧ w = v) ∨ st.map.Holds k' w) ∧
          (0 < st.growth → MapFrame m m' pb off) ∧ (st.growth = 0 → GrowFrame m m' pb off) ∧
          (0 < st.growth → Added st st' k v)))
  | .unwind e, m' => st.growth = 0 ∧ (∀ w, ¬ st.map.Holds k w) ∧
      e = "std::bad_alloc" ∧ MapAt m' pb off g st ∧ Loads m m'
  | _, _ => False

/-- What `remove(key)` needs: the result's place, an `Option<int>`'s 8 bytes of the caller's, in a block
apart from the `Map`'s, its storage's and the global's; and an `int` key. -/
def RemovePre (r : Value) (pb off g : Nat) (st : MapState) (k : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0, .int k] ∧ MapAt m pb off g st ∧ IntOk k ∧
    ∃ rb roff nr, r = .ptr rb roff 0 ∧ m.Root rb nr ∧ roff + 8 ≤ nr ∧ rb ≠ pb ∧ rb ≠ g ∧ ∀ hb, Storage m pb off hb → rb ≠ hb

/-- `remove(key)`: the key's value, which the map no longer holds, the table the model's `erase` of the
key's slot, or none and the map as it was. Only
the `Map`, its storage and the result change, and the storage is the one it had. It neither traps nor
throws. -/
def RemovePost (r : Value) (pb off g : Nat) (st : MapState) (k : Int) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ st' o x, MapAt m' pb off g st' ∧ st'.memory = st.memory ∧ o.Rep x ∧ OptMut m' r o x ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 48), (r, 8)] (Storage m pb off) ∧
      (∀ hb, Storage m' pb off hb → Storage m pb off hb) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧
      m.next ≤ m'.next ∧
      ((x = none ∧ (∀ w, ¬ st.map.Holds k w) ∧ st' = st) ∨
        (∃ w, x = some w ∧ st.map.Holds k w ∧ st'.size + 1 = st.size ∧
          (∀ k' w', st'.map.Holds k' w' ↔ k' ≠ k ∧ st.map.Holds k' w') ∧
          ∃ i empties, i < st.map.mask ∧ st.map.entries i = some (k, w) ∧ st'.map = st.map.erase i empties))
  | _, _ => False

/-- What the constructor needs: `this`, 48 bytes reached only through its root, apart from the global,
the allocator, a pointer, and the global. -/
def CtorPre (pb off g : Nat) (q : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, q] ∧ m.Own pb ∧ off + 48 ≤ (m.blocks pb).size ∧ pb ≠ g ∧
    MemTy.ptr.admits q = true ∧ GlobalAt empty_groupGlobal m g

/-- It leaves the empty map, with `memory_` the allocator, and writes nothing else. -/
def CtorPost (pb off g : Nat) (q : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => MapAt m' pb off g (emptyState q) ∧ Writes m m' (.ptr pb off 0) 48
  | _, _ => False

/-- The destructor frees the storage, if any, and changes nothing else below the call but permissions
and the `Map`'s bytes, which end with it. It neither traps nor throws. -/
def DtorPost (pb off : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => KeepsOut m.next m m' [(.ptr pb off 0, 48)] (Storage m pb off) ∧
      (∀ hb, Storage m pb off hb → (m'.blocks hb).alive = false) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-- `size()`, `capacity()` and `empty()` return a field, and only load. -/
def FieldPost (v : MapState → Value) (pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some w), m' => w = v st ∧ Loads m m' ∧ MapAt m' pb off g st
  | _, _ => False

/-! ## Facts of the representation -/

/-- The global `empty_group` reads the empty map's control bytes. -/
theorem GlobalAt.emptyGroup {m : Mem} {g : Nat} (h : GlobalAt empty_groupGlobal m g) :
    ∀ i < 8, m.read (.ptr g i 0) i8 = some (.int (ctrlByte (emptyGroup i))) := by
  obtain ⟨-, -, -, hc⟩ := h
  intro i hi
  have cell : ∀ c ∈ empty_groupGlobal.cells, m.read (.ptr g c.1 0) c.2.1 = some (.int c.2.2) := hc
  simp only [empty_groupGlobal, List.mem_cons, List.mem_nil_iff, or_false, forall_eq_or_imp, forall_eq] at cell
  obtain ⟨c0, c1, c2, c3, c4, c5, c6, c7⟩ := cell
  match i, hi with
  | 0, _ => exact c0
  | 1, _ => exact c1
  | 2, _ => exact c2
  | 3, _ => exact c3
  | 4, _ => exact c4
  | 5, _ => exact c5
  | 6, _ => exact c6
  | 7, _ => exact c7

/-- The empty map keeps every invariant. -/
theorem emptyState_inv (q : Value) :
    (emptyState q).map.Inv ∧ (emptyState q).map.ProbeInv (start 0) tag ∧ (emptyState q).map.Unique ∧
      (emptyState q).size = (emptyState q).map.fullCount := by
  refine ⟨⟨⟨0, rfl⟩, rfl, Or.inl ⟨rfl, fun i _ hi => ?_⟩, fun i hi => absurd hi (Nat.not_lt_zero _)⟩,
    fun i hi => absurd hi (Nat.not_lt_zero _), fun i hi => absurd hi (Nat.not_lt_zero _), rfl⟩
  simp [emptyState, emptyGroup, Nat.pos_iff_ne_zero.mp hi]

end TbcHeap.Lowered.MapInt
