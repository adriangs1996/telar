import TbcHeap.StringInt
import TbcHeap.Flow

/-!
# `ds::String<SystemAllocator>`'s access to its bytes, as lowered

The triples of the members that hand out the `String`'s bytes, against `StringSpec.lean`'s `StrAt`:
`storageMut()` (the span over the storage, `capacity() + 1` bytes), `dataMut()`, `atMut(i)`,
`operator[](i) const`, `viewMut()`, `operator std::string_view()`, `memory()`, and the private static
`moveBytes(span, Move)`, a `memmove` within the storage; with the libc++ leaves they reach:
`span<char>(const span<char, 24>&)`, `span<char>::data()`, `span<char>::first(n)`,
`span<char>::subspan(offset, count)` and `string_view::operator[]`. Each is composed through
`call_rule` from its callees' triples; `*_program` instantiates them over `TbcHeap.Lowered.DsInt.program`.

A result's slot written after a call that only loads (`onHeap()`, `size()`, a span's `data()`) is a root's
(`RootSlot`), as every caller's local is: `Loads` and `Writes` keep a root's write permission, not another
tag's. `viewMut()` and `storageMut()` take `StorageMutPre`, so; `operator std::string_view()`, which calls
`view()` first, takes `view()`'s `ViewOfPre`.
-/

namespace TbcHeap.Lowered.StringAccess

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)
open TbcHeap.Flow

/-! ## Specifications -/

/-- What `span<char, 24>::data()` needs: a fresh memory and `this`, whose `__data_` reads `p`. -/
def PtrFieldPre (a p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [a] ∧ m.CanRead a ∧ m.read a .ptr = some p

/-- The `n` bytes at `r`, through the root tag of a live block: a result's slot, as a caller's local is, which
stays writable whatever a call reads or writes in other blocks. A pointer of another tag may lose its write
permission to a foreign read (`Perm.foreign`), which `Loads` and `Writes` do not rule out. -/
def RootSlot (m : Mem) (r : Value) (n : Nat) : Prop := ∃ rb ro nr, r = .ptr rb ro 0 ∧ m.Root rb nr ∧ ro + n ≤ nr

/-- What `span<char>(const span<char, 24>& a)` needs: a fresh memory, the slot, 16 bytes through a root, and
`a`, a span whose `__data_` reads `p`, a pointer. -/
def SpanArrPre (r a p : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, a] ∧ RootSlot m r 16 ∧ m.CanRead a ∧ m.read a .ptr = some p ∧ MemTy.ptr.admits p = true

/-- It stores `a`'s data and the extent 24, and writes nothing else. -/
def SpanArrPost (r p : Value) (m : Mem) (vs : List Value) : Outcome → Mem → Prop := ViewCtorPost r p 24 m vs

/-- What `span<char>::first(c)` needs: a fresh memory, the result's slot, 16 bytes through a root, `this` a
span of `n` bytes at `p`, null only when empty, else a pointer that may read, and a count, a `std::size_t`. -/
def FirstPre (r q p : Value) (n c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, q, .int c] ∧ c < 2 ^ 64 ∧ m.CanRead q ∧ m.read q .ptr = some p ∧
    m.read (q.shift 8) u64 = some (.int n) ∧ RootSlot m r 16 ∧ (p = .null ∧ n = 0 ∨ m.CanRead p)

/-- It stores the span of the first `c` bytes, and writes nothing else; past `n`, libc++'s hardened check
traps. -/
def FirstPost (r p : Value) (n c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => c ≤ n ∧ m'.read r .ptr = some p ∧ m'.read (r.shift 8) u64 = some (.int c) ∧ Writes m m' r 16
  | .trap, m' => n < c ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `span<char>::subspan(o, c)` needs: a fresh memory, the result's slot, 16 bytes through a root, `this`
a span of `n` bytes from `po` in a block `b` its owner reaches through the root, as a `String`'s storage, and
an offset and a count, `std::size_t`s, the count `dynamic_extent` (`2^64 - 1`) for all that follow the
offset. -/
def SubspanPre (r q : Value) (b po : Nat) (tg : Tag) (n o c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, q, .int o, .int c] ∧ o < 2 ^ 64 ∧ c < 2 ^ 64 ∧ m.CanRead q ∧
    m.read q .ptr = some (.ptr b po tg) ∧ m.read (q.shift 8) u64 = some (.int n) ∧
    (∃ nb, m.Root b nb ∧ po + n ≤ nb) ∧ RootSlot m r 16

/-- It stores the span of the `c` bytes from `o`, or of all from `o` for `dynamic_extent`, and writes
nothing else; libc++'s hardened checks trap on an offset past `n`, or a count past what follows it. -/
def SubspanPost (r : Value) (b po : Nat) (tg : Tag) (n o c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => o ≤ n ∧ (c = 2 ^ 64 - 1 ∨ c ≤ n - o) ∧ m'.read r .ptr = some (.ptr b (po + o) tg) ∧
      m'.read (r.shift 8) u64 = some (.int ((if c = 2 ^ 64 - 1 then n - o else c : Nat) : Int)) ∧
      Writes m m' r 16
  | .trap, m' => (n < o ∨ (c ≠ 2 ^ 64 - 1 ∧ o ≤ n ∧ n - o < c)) ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `storageMut()` and `viewMut()` need: the `String`, and the result's slot, 16 bytes through a root,
apart from it and its storage. The slot is a root's, as the callers' locals are, because the calls before the
store, `onHeap()` and `size()`, only `Loads`, which keeps a root's write permission and not another tag's. -/
def StorageMutPre (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, .ptr pb off 0] ∧ StrAt m pb off s t ∧ RootSlot m r 16 ∧ Disjoint r (.ptr pb off 0) ∧
    ∀ hb, Owns m pb off hb → Disjoint r (.ptr hb 0 0)

/-- It stores a span over the storage, its first byte `data()` and `capacity() + 1` bytes, and writes
nothing else; the `String` is as it was. -/
def StorageMutPost (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ p, DataOf m pb off s p ∧ m'.read r .ptr = some p ∧
      m'.read (r.shift 8) u64 = some (.int (s.bytes.cap + 1)) ∧ StrAt m' pb off s t ∧ Writes m m' r 16
  | _, _ => False

/-- `dataMut()` returns the first byte's address, to write the bytes through, and only loads. -/
def DataMutPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Outcome → Mem → Prop :=
  DataPost pb off s t m vs

/-- What `atMut(i)` and `operator[](i) const` need: the `String` and an index, a `std::size_t`. -/
def AtPre (pb off : Nat) (s : TbcDs.Str) (t : List Char) (i : Nat) (m : Mem) (vs : List Value) : Prop :=
  StrPre pb off s t [.int i] m vs ∧ i < 2 ^ 64

/-- `atMut(i)`: below the size, the address of byte `i`, which reads the character `TbcDs`'s `get` gives;
it only loads. Past it, `TELAR_CHECK` traps, where `get` does. -/
def AtMutPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (i : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some p), m' => ∃ c b o, s.get i = .ok c ∧ DataOf m pb off s (.ptr b o 0) ∧ p = .ptr b (o + i) 0 ∧
      m'.read p i8 = some (.int (sbyte c)) ∧ Reads pb off s t m m'
  | .trap, m' => s.get i = .trap ∧ KeepsAll m.next m m'
  | _, _ => False

/-- `operator[](i) const`: below the size, the character `TbcDs`'s `get` gives, as a `char`; it only
loads. Past it, `TELAR_CHECK` traps, where `get` does. -/
def IndexPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (i : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some v), m' => ∃ c, s.get i = .ok c ∧ v = .int (sbyte c) ∧ Reads pb off s t m m'
  | .trap, m' => s.get i = .trap ∧ KeepsAll m.next m m'
  | _, _ => False

/-- `memory()` returns the allocator's pointer at `+0`, and only loads. -/
def MemoryPost (pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some q), m' => m.read (.ptr pb off 0) .ptr = some q ∧ Reads pb off s t m m'
  | _, _ => False

/-- What `moveBytes(storage, {from, to, count})` needs: a fresh memory, the span's data, the start of `n`
bytes from `o` in a block `b` reached only through its root, and both ranges within the span: the hardened
`subspan` and `first` would trap otherwise, where `TbcDs`'s `moveBytes` is undefined. -/
def MovePre (b o n fr to c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o 0, .int n, .int fr, .int to, .int c] ∧ n < 2 ^ 64 ∧ m.Own b ∧ o + n ≤ (m.blocks b).size ∧
    fr + c ≤ n ∧ to + c ≤ n

/-- The `c` bytes at `to` read what those at `from` read before, as `memmove` copies them, overlapping or
not; nothing else below the call changed, and nothing is allocated. -/
def MovePost (b o fr to c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∀ j ty, j + ty.width ≤ c → m'.read (.ptr b (o + to + j) 0) ty = m.read (.ptr b (o + fr + j) 0) ty) ∧
      KeepsOut m.next m m' [(.ptr b (o + to) 0, c)] (fun _ => False) ∧ m'.Own b ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧
      m.next ≤ m'.next
  | _, _ => False


attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## Fields read through `this` -/

/-! ## `span<char>::data()` and `span<char, 24>::data()` -/

theorem spanData_correct (P : Program) : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p) := by
  intro r p n orc m vs k ⟨fresh, hvs, can, rd, _⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, -⟩ := field_core P dataFn_6 rfl rfl 0 .ptr rfl fresh can rd orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld⟩⟩

theorem arrSpanData_correct (P : Program) : ∀ a p, Triple P dataFn_7 (PtrFieldPre a p) (ViewDataPost p) := by
  intro a p orc m vs k ⟨fresh, hvs, can, rd⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := can.ptr
  obtain ⟨j, m', hrun, ld, -⟩ := field_core P dataFn_7 rfl rfl 0 .ptr rfl fresh can rd orc k
  exact ⟨j, .ret (some p), by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨rfl, ld⟩⟩

/-! ## `memory()` -/

theorem memory_correct (P : Program) : ∀ pb off s t, Triple P memoryFn_2 (StrPre pb off s t []) (MemoryPost pb off s t) := by
  intro pb off s t orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨q, rq, aq⟩ := h.memory
  have acc : memoryFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, memoryFn_2, MemTy.admits]
  have v0 : Val (m.allocLocals memoryFn_2.locals [.ptr pb off 0]).1 (F memoryFn_2 (List.range' m.next 2) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals memoryFn_2.locals [.ptr pb off 0]).1 (List.range' m.next 2) :=
    Inv.enter fresh
  have nextE : (m.allocLocals memoryFn_2.locals [.ptr pb off 0]).1.next = m.next + 2 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F memoryFn_2 (List.range' m.next 2) 0 0)) (MemoryPost pb off s t m _)
  generalize (m.allocLocals memoryFn_2.locals [.ptr pb off 0]).1 = mE at v0 I0 nextE ⊢
  generalize hL0 : List.range' m.next 2 = L0 at v0 I0 ⊢
  have l1 : L0[1]? = some (m.next + 1) := by rw [← hL0]; rfl
  obtain ⟨m1, R1, v1, I1, -, -⟩ := live_assign (P := P) (o := orc) (k := k) (b := 0) (i := 0) (x := 1) (ty := .ptr)
    (rv := .use (.copy (.«at» 0 0 .ptr))) (v := q) I0 rfl l1 rfl rfl
    (fun m1 e => by
      have ev := vmv (L' := L0.set 1 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m1.blocks pb = mE.blocks pb := e _ (by omega) (by omega)
      exact rvalue_use (op_at ev (Mem.Own.of_block_eq epb (I0.keeps.owned pb plt id h.own))
        (by rw [Nat.add_zero, read_of_block_eq epb, I0.keeps.read pb off 0 .ptr plt id (by simp)]; exact rq))) aq
  have st2 := step_ret' (P := P) (o := orc) (k := k) (more := []) (fr := F memoryFn_2 (L0.set 1 mE.next) 0 2) rfl v1.operand
  obtain ⟨KF, freshF, deadF, nextF⟩ := I1.release (fr := F memoryFn_2 (L0.set 1 mE.next) 0 2) rfl
  exact (R1.step st2).done (r := .ret (some q)) ⟨rfl, rfl⟩ ⟨rq, StrAt.of_keepsAll h fresh KF.all, Loads.of_all KF.all freshF nextF deadF⟩

/-! ## `span<char>(const span<char, 24>&)` -/

set_option maxHeartbeats 1600000 in
theorem spanArr_correct (P : Program) (found : P.find dataFn_7.name = some dataFn_7) :
    ∀ r a p, Triple P spanFn (SpanArrPre r a p) (SpanArrPost r p) := by
  intro r a p orc m vs k ⟨fresh, hvs, ⟨rb, ro, nr, hr, root, fit⟩, can, rd, ap⟩
  subst hvs; subst hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead ro)
  obtain ⟨ab, ao, atg, rfl⟩ := can.ptr
  have alt : ab < m.next := fresh.lt_of_canRead can
  have acc : spanFn.accepts [.ptr rb ro 0, .ptr ab ao atg] = true := by simp [Func.accepts, spanFn, MemTy.admits]
  have v0 : Val (m.allocLocals spanFn.locals [.ptr rb ro 0, .ptr ab ao atg]).1 (F spanFn (List.range' m.next 3) 0 0) 0
      m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals spanFn.locals [.ptr rb ro 0, .ptr ab ao atg]).1 (F spanFn (List.range' m.next 3) 0 0) 1
      (m.next + 1) .ptr (.ptr ab ao atg) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals spanFn.locals [.ptr rb ro 0, .ptr ab ao atg]).1
      (List.range' m.next 3) := Inv.enter fresh
  have nextE : (m.allocLocals spanFn.locals [.ptr rb ro 0, .ptr ab ao atg]).1.next = m.next + 3 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F spanFn (List.range' m.next 3) 0 0)) (SpanArrPost (.ptr rb ro 0) p m _)
  generalize (m.allocLocals spanFn.locals [.ptr rb ro 0, .ptr ab ao atg]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 3 = L0 at v0 v1 I0 ⊢
  have l2 : L0[2]? = some (m.next + 2) := by rw [← hL0]; rfl
  -- `live 2`; `a.data()` into it.
  obtain ⟨m1, k1, R1, v2, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (fn := spanFn) (b := 0) (i := 0) (x := 2)
    (ty := .ptr) (U := p) (vs := [.ptr ab ao atg]) I0 rfl l2 rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found (arrSpanData_correct P (.ptr ab ao atg) p)
    (fun m' I' _ => ⟨I'.fresh, rfl, I'.keeps.can ab ao atg alt id (by simp) can,
      by rw [I'.keeps.read ab ao atg .ptr alt id (by simp)]; exact rd⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) ap
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have hn0 := I0.next
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (by rw [← hL1, List.getElem?_set_ne (by decide)]) KO1
    (by omega) (by omega)
  have rt1 : m1.Root rb nr := I1.keeps.root rb nr rlt id root
  have I1' : Inv [(.ptr rb ro 0, 16)] (fun _ => False) m m1 L1 := I1.weaken (by simp) (by simp)
  -- `__data_ = data`.
  have w1 : m1.CanWrite (.ptr rb ro 0) := TbcHeap.Lowered.BoxInt.Mem.Root.canWrite rt1 ro
  have off0 : m1.offset (.ptr rb ro 0) ((0 : Nat) : Int) 1 = .ok (.ptr rb ro 0) := by
    simpa using offset_in (m := m1) (t := 0) 0 rt1.1 (by rw [rt1.2.1]; omega)
  obtain ⟨m2, hs2, w2, rd2, sz2, n2, o2⟩ := store_canWrite w1 (ty := .ptr) (v := p)
    (by rw [rt1.2.1]; simp [MemTy.width]; omega) ap
  have st2 : P.step orc (St m1 k1 (F spanFn L1 0 2)) = St m2 k1 (F spanFn L1 0 3) :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v2.operand) (write_at v01.loc v01.own v01.read off0 hs2))
  have I2 := I1'.store hs2 (List.mem_singleton_self _) (inside_ptr 8 rfl rfl (Nat.le_refl _) (by omega)) ⟨_, _, _, rfl⟩
  -- `__size_ = 24`.
  have v02 : Val m2 (F spanFn L1 0 3) 0 m.next .ptr (.ptr rb ro 0) := vmv v01 rfl (o2 _ (by omega))
  have off8 : m2.offset (.ptr rb ro 0) ((8 : Nat) : Int) 1 = .ok (.ptr rb (ro + 8) 0) :=
    offset_in 8 w2.alive (by rw [sz2, rt1.2.1]; omega)
  obtain ⟨m3, hs3, w3, rd3, sz3, n3, o3⟩ := store_canWrite (w2.move (ro + 8)) (ty := u64) (v := .int 24)
    (by rw [sz2, rt1.2.1]; simp [MemTy.width]; omega) (by decide)
  have st3 : P.step orc (St m2 k1 (F spanFn L1 0 3)) = St m3 k1 (F spanFn L1 0 4) :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v02.loc v02.own v02.read off8 hs3))
  have I3 := I2.store hs3 (List.mem_singleton_self _) (inside_ptr 8 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  have st4 := step_ret_none' (P := P) (o := orc) (k := k1) (m := m3) (more := []) (fr := F spanFn L1 0 4) rfl
  obtain ⟨KF, freshF, deadF, nextF⟩ := I3.release (fr := F spanFn L1 0 4) rfl
  have bF : (m3.release (F spanFn L1 0 4)).blocks rb = m3.blocks rb := release_low I3.above rlt
  refine (((R1.step st2).step st3).step st4).done (r := .ret none) ⟨rfl, rfl⟩
    ⟨?_, ?_, KF.single, canWrite_of_block_eq bF (w3.move ro), freshF, nextF, deadF⟩
  · rw [read_of_block_eq bF, read_store_disjoint hs3 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]
    exact rd2
  · rw [Value.shift, read_of_block_eq bF]; exact rd3

/-- A frame that changed nothing below `m0.next`, whose last call wrote only the 16 bytes at the slot,
once it returns. -/
private theorem fin_write {m0 m m' : Mem} {fr : Frame} {rb ro : Nat} {rt : Tag}
    (I : Inv [] (fun _ => False) m0 m fr.locals) (W : Writes m m' (.ptr rb ro rt) 16) (rlt : rb < m0.next) :
    Writes m0 (m'.release fr) (.ptr rb ro rt) 16 ∧
      ∀ o ty, (m'.release fr).read (.ptr rb o rt) ty = m'.read (.ptr rb o rt) ty := by
  have rel : ∀ b, b < m0.next → (m'.release fr).blocks b = m'.blocks b := fun b lt => release_low I.above lt
  exact ⟨⟨((I.keeps.all _ _).trans (W.keeps.mono I.next)).trans (Keeps.of_blocks rel),
    canWrite_of_block_eq (rel rb rlt) W.write, W.fresh.release fr,
    by rw [Mem.release_next]; exact Nat.le_trans I.next W.next, (I.conf.call W.keeps W.dead).release⟩,
    fun o ty => read_of_block_eq (rel rb rlt) o rt ty⟩

/-! ## `span<char>::first(count)` -/

set_option maxHeartbeats 4000000 in
theorem first_correct (P : Program) (found_sz : P.find sizeFn_7.name = some sizeFn_7)
    (found_d : P.find dataFn_6.name = some dataFn_6) (found_sc : P.find spanFn_7.name = some spanFn_7)
    (spec_sz : ∀ r n, Triple P sizeFn_7 (SpanSizePre r n) (ViewSizePost n))
    (spec_d : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p))
    (spec_sc : ∀ r p n, Triple P spanFn_7 (SpanCtorPre r p n) (SpanCtorPost r p n)) :
    ∀ r q p n c, Triple P firstFn (FirstPre r q p n c) (FirstPost r p n c) := by
  intro r q p n c orc m vs k ⟨fresh, hvs, clt, can, rp, rn, ⟨rb, ro, nr, hr, root, fit⟩, hp⟩
  subst hvs; subst hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead ro)
  obtain ⟨qb, qo, qt, rfl⟩ := can.ptr
  have qlt : qb < m.next := fresh.lt_of_canRead can
  have nlt : n < 2 ^ 64 := u64_lt rn
  have ap : MemTy.ptr.admits p = true := by
    rcases hp with ⟨rfl, -⟩ | hp
    · rfl
    · obtain ⟨_, _, _, rfl, -⟩ := hp; rfl
  have acc : firstFn.accepts [.ptr rb ro 0, .ptr qb qo qt, .int c] = true := by
    simp [Func.accepts, firstFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  have v0 : Val (m.allocLocals firstFn.locals [.ptr rb ro 0, .ptr qb qo qt, .int c]).1
      (F firstFn (List.range' m.next 8) 0 0) 0 m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals firstFn.locals [.ptr rb ro 0, .ptr qb qo qt, .int c]).1
      (F firstFn (List.range' m.next 8) 0 0) 1 (m.next + 1) .ptr (.ptr qb qo qt) := enter_param rfl rfl
  have v2 : Val (m.allocLocals firstFn.locals [.ptr rb ro 0, .ptr qb qo qt, .int c]).1
      (F firstFn (List.range' m.next 8) 0 0) 2 (m.next + 2) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals firstFn.locals [.ptr rb ro 0, .ptr qb qo qt, .int c]).1
      (List.range' m.next 8) := Inv.enter fresh
  have nextE : (m.allocLocals firstFn.locals [.ptr rb ro 0, .ptr qb qo qt, .int c]).1.next = m.next + 8 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F firstFn (List.range' m.next 8) 0 0)) (FirstPost (.ptr rb ro 0) p n c m _)
  generalize (m.allocLocals firstFn.locals [.ptr rb ro 0, .ptr qb qo qt, .int c]).1 = mE at v0 v1 v2 I0 nextE ⊢
  generalize hL0 : List.range' m.next 8 = L0 at v0 v1 v2 I0 ⊢
  have l0 : ∀ x, x < 8 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have hn0 := I0.next
  -- `live 3`, `count` into it.
  obtain ⟨m1, R1, v3, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := firstFn) (b := 0) (i := 0) (x := 3)
    (ty := u64) (rv := .use (.copy (.var 2))) (v := .int c) I0 rfl (l0 3 (by decide)) rfl rfl
    (fun m1 e => rvalue_use (vmv (L' := L0.set 3 mE.next) (b' := 0) (i' := 1) v2 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds64 clt)
  generalize hL1 : L0.set 3 mE.next = L1 at R1 v3 I1
  have g1 : ∀ y, y ≠ 3 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F firstFn L1 0 2) 0 m.next .ptr (.ptr rb ro 0) := vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F firstFn L1 0 2) 1 (m.next + 1) .ptr (.ptr qb qo qt) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  have v21 : Val m1 (F firstFn L1 0 2) 2 (m.next + 2) u64 (.int c) := vmv v2 (g1 2 (by decide)) (e1 _ (by omega) (by omega))
  -- `live 4`, `size()` into it.
  obtain ⟨m2, k2, R2, v4, I2, KO2, lt2⟩ := live_call (P := P) (o := orc) (k := k) (fn := firstFn) (b := 0) (i := 2)
    (x := 4) (ty := u64) (U := .int n) (vs := [.ptr qb qo qt]) I1 rfl (by rw [g1 4 (by decide)]; exact l0 4 (by decide))
    rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L1.set 4 m1.next) (b' := 0) (i' := 3) v11 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz (.ptr qb qo qt) n)
    (fun m' I' _ => ⟨I'.fresh, rfl, I'.keeps.can qb qo qt qlt id (by simp) can,
      by rw [Value.shift, I'.keeps.read qb _ qt u64 qlt id (by simp)]; exact rn⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) (holds64 nlt)
  generalize hL2 : L1.set 4 m1.next = L2 at R2 v4 I2
  have g2 : ∀ y, y ≠ 4 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v02 := vmvO (L' := L2) (b' := 0) (i' := 4) v01 (g2 0 (by decide)) KO2 (by omega) (by omega)
  have v12 := vmvO (L' := L2) (b' := 0) (i' := 4) v11 (g2 1 (by decide)) KO2 (by omega) (by omega)
  have v22 := vmvO (L' := L2) (b' := 0) (i' := 4) v21 (g2 2 (by decide)) KO2 (by omega) (by omega)
  have v32 := vmvO (L' := L2) (b' := 0) (i' := 4) v3 (g2 3 (by decide)) KO2 (by omega) (by omega)
  -- `live 5`, `count <= size()`; `live 6`, its cast.
  obtain ⟨m3, R3, v5, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := firstFn) (b := 0) (i := 4) (x := 5)
    (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4))) (v := .int (if c ≤ n then 1 else 0))
    I2 rfl (by rw [g2 5 (by decide), g1 5 (by decide)]; exact l0 5 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L2.set 5 m2.next) (b' := 0) (i' := 5) v32 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L2.set 5 m2.next) (b' := 0) (i' := 5) v4 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.le_eval clt nlt)) (by split <;> rfl)
  generalize hL3 : L2.set 5 m2.next = L3 at R3 v5 I3
  have g3 : ∀ y, y ≠ 5 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m4, R4, v6, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := firstFn) (b := 0) (i := 6) (x := 6)
    (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 5))) (v := .int (if c ≤ n then 1 else 0))
    I3 rfl (by rw [g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
    (fun m' e => rvalue_cast_eq
      (vmv (L' := L3.set 6 m3.next) (b' := 0) (i' := 7) v5 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (by split <;> rfl)) (by split <;> rfl)
  generalize hL4 : L3.set 6 m3.next = L4 at R4 v6 I4
  have g4 : ∀ y, y ≠ 6 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have mv4 : ∀ {y cb ty v}, Val m2 (F firstFn L2 0 4) y cb ty v → y ≠ 5 → y ≠ 6 → cb < m2.next →
      cb ≠ m.next + 5 → cb ≠ m.next + 6 → Val m4 (F firstFn L4 0 8) y cb ty v := fun h n5 n6 lt c5 c6 =>
    vmv h (by rw [g4 _ n6, g3 _ n5]) (by rw [e4 _ c6 (by omega), e3 _ c5 (by omega)])
  have v04 := mv4 v02 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v14 := mv4 v12 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v24 := mv4 v22 (by decide) (by decide) (by omega) (by omega) (by omega)
  have pre6 : p = .null ∧ n = 0 ∨ ∃ b o tg, p = .ptr b o tg ∧ b < m.next ∧ m.CanRead p := by
    rcases hp with h | hp
    · exact Or.inl h
    · obtain ⟨b, o, tg, rfl, al, cr⟩ := hp
      exact Or.inr ⟨b, o, tg, rfl, fresh.lt_of_canRead ⟨b, o, tg, rfl, al, cr⟩, ⟨b, o, tg, rfl, al, cr⟩⟩
  have R4' := ((R1.trans R2).trans R3).trans R4
  by_cases hc : c ≤ n
  · have stB : P.step orc (St m4 k2 (F firstFn L4 0 8)) = St m4 k2 (F firstFn L4 2 0) := by
      rw [step_branch' rfl v6.int]; simp [hc]
    -- `live 7`, `data()` into it.
    obtain ⟨m5, k5, R5, v7, I5, KO5, lt5⟩ := live_call (P := P) (o := orc) (k := k2) (fn := firstFn) (b := 2) (i := 0)
      (x := 7) (ty := .ptr) (U := p) (vs := [.ptr qb qo qt]) I4 rfl
      (by rw [g4 7 (by decide), g3 7 (by decide), g2 7 (by decide), g1 7 (by decide)]; exact l0 7 (by decide)) rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L4.set 7 m4.next) (b' := 2) (i' := 1) v14 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_d (spec_d (.ptr qb qo qt) p n)
      (fun m' I' _ => ⟨I'.fresh, rfl, I'.keeps.can qb qo qt qlt id (by simp) can,
        by rw [I'.keeps.read qb _ qt .ptr qlt id (by simp)]; exact rp,
        by rw [Value.shift, I'.keeps.read qb _ qt u64 qlt id (by simp)]; exact rn⟩)
      (fun _ r m' hp => by
        cases r with
        | ret v =>
          cases v with
          | none => exact hp.elim
          | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
        | trap => exact hp.elim
        | unwind _ => exact hp.elim) ap
    generalize hL5 : L4.set 7 m4.next = L5 at R5 v7 I5
    have g5 : ∀ y, y ≠ 7 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
    have hn4 := I4.next
    have v05 := vmvO (L' := L5) (b' := 2) (i' := 2) v04 (g5 0 (by decide)) KO5 (by omega) (by omega)
    have v25 := vmvO (L' := L5) (b' := 2) (i' := 2) v24 (g5 2 (by decide)) KO5 (by omega) (by omega)
    -- `span(r, data, count)`.
    have rt5 : m5.Root rb nr := I5.keeps.root rb nr rlt id root
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k5 (F firstFn L5 2 2))
      (spec_sc (.ptr rb ro 0) p c) rfl rfl rfl
      (by simp only [Mem.operands, v05.operand, v7.operand, v25.operand, Res.ok_bind, Res.pure_eq]) found_sc
      ⟨I5.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite rt5 ro,
        fun _ _ _ e => by cases e; rw [rt5.2.1]; exact fit, clt, by
          rcases pre6 with ⟨h1, h2⟩ | ⟨b, o, tg, rfl, blt, cr⟩
          · exact Or.inl ⟨h1, by omega⟩
          · obtain ⟨_, _, _, e, al5, -⟩ := I5.keeps.can b o tg blt id (by simp) cr
            cases e; exact Or.inr ⟨b, o, tg, rfl, al5⟩⟩
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp6.elim
    | none =>
    obtain ⟨rp6, rn6, W⟩ := hp6
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    have st7 := step_ret_none' (P := P) (o := orc) (k := k6) (m := m6) (more := []) (fr := F firstFn L5 2 3) rfl
    obtain ⟨Wf, rdf⟩ := fin_write (fr := F firstFn L5 2 3) I5 W rlt
    exact (((R4'.step stB).trans R5).trans ⟨n6, hs6⟩ |>.step (step_resume rfl) |>.step st7).done (r := .ret none)
      ⟨rfl, rfl⟩ ⟨hc, by rw [rdf]; exact rp6, by rw [Mem.read_shift, rdf]; exact rn6, Wf⟩
  · have stB : P.step orc (St m4 k2 (F firstFn L4 0 8)) = St m4 k2 (F firstFn L4 1 0) := by
      rw [step_branch' rfl v6.int]; simp [hc]
    have stT := step_trap' (P := P) (o := orc) (k := k2) (m := m4) (more := []) (fr := F firstFn L4 1 0) rfl
    exact ((R4'.step stB).step stT).done (r := .trap) ⟨List.cons_ne_nil _ _, rfl⟩ ⟨by omega, I4.keeps.all⟩

/-! ## `span<char>::subspan(offset, count)` -/

private theorem post_ld {U : Value} {n : Nat} {m1 m' : Mem} {r : Outcome} {vs : List Value}
    (hU : U = .int n) (hp : ViewSizePost n m1 vs r m') : r = .ret (some U) ∧ Loads m1 m' := by
  subst hU
  cases r with
  | ret v =>
    cases v with
    | none => exact hp.elim
    | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
  | trap => exact hp.elim
  | unwind _ => exact hp.elim

private theorem post_ldp {p : Value} {m1 m' : Mem} {r : Outcome} {vs : List Value}
    (hp : ViewDataPost p m1 vs r m') : r = .ret (some p) ∧ Loads m1 m' := by
  cases r with
  | ret v =>
    cases v with
    | none => exact hp.elim
    | some v => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
  | trap => exact hp.elim
  | unwind _ => exact hp.elim

set_option maxHeartbeats 16000000 in
theorem subspan_correct (P : Program) (found_sz : P.find sizeFn_7.name = some sizeFn_7)
    (found_d : P.find dataFn_6.name = some dataFn_6) (found_sc : P.find spanFn_7.name = some spanFn_7)
    (spec_sz : ∀ r n, Triple P sizeFn_7 (SpanSizePre r n) (ViewSizePost n))
    (spec_d : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p))
    (spec_sc : ∀ r p n, Triple P spanFn_7 (SpanCtorPre r p n) (SpanCtorPost r p n)) :
    ∀ r q b po tg n o c, Triple P subspanFn_2 (SubspanPre r q b po tg n o c) (SubspanPost r b po tg n o c) := by
  intro r q b po tg n o c orc m vs k ⟨fresh, hvs, olt, clt, can, rp, rn, ⟨nb, rootb, fitb⟩, ⟨rb, ro, nr, hr, root, fit⟩⟩
  subst hvs; subst hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead ro)
  have blt : b < m.next := fresh.lt_of_canRead (rootb.canRead po)
  obtain ⟨qb, qo, qt, rfl⟩ := can.ptr
  have qlt : qb < m.next := fresh.lt_of_canRead can
  have nlt : n < 2 ^ 64 := u64_lt rn
  have acc : subspanFn_2.accepts [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c] = true := by
    simp [Func.accepts, subspanFn_2, MemTy.admits, TbcCore.IntTy.holds]; omega
  have v0 : Val (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1
      (F subspanFn_2 (List.range' m.next 20) 0 0) 0 m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1
      (F subspanFn_2 (List.range' m.next 20) 0 0) 1 (m.next + 1) .ptr (.ptr qb qo qt) := enter_param rfl rfl
  have v2 : Val (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1
      (F subspanFn_2 (List.range' m.next 20) 0 0) 2 (m.next + 2) u64 (.int o) := enter_param rfl rfl
  have v3 : Val (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1
      (F subspanFn_2 (List.range' m.next 20) 0 0) 3 (m.next + 3) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1
      (List.range' m.next 20) := Inv.enter fresh
  have nextE : (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1.next = m.next + 20 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F subspanFn_2 (List.range' m.next 20) 0 0)) (SubspanPost (.ptr rb ro 0) b po tg n o c m _)
  generalize (m.allocLocals subspanFn_2.locals [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]).1 = mE at v0 v1 v2 v3 I0 nextE ⊢
  generalize hL0 : List.range' m.next 20 = L0 at v0 v1 v2 v3 I0 ⊢
  have l0 : ∀ x, x < 20 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have hn0 := I0.next
  -- What every call of `size()` and `data()` needs, in a memory the frame keeps.
  have szPre : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m m' L' →
      SpanSizePre (.ptr qb qo qt) n m' [.ptr qb qo qt] := fun I' =>
    ⟨I'.fresh, rfl, I'.keeps.can qb qo qt qlt id (by simp) can,
      by rw [Value.shift, I'.keeps.read qb _ qt u64 qlt id (by simp)]; exact rn⟩
  have dPre : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m m' L' →
      ViewPre (.ptr qb qo qt) (.ptr b po tg) n m' [.ptr qb qo qt] := fun I' =>
    ⟨I'.fresh, rfl, I'.keeps.can qb qo qt qlt id (by simp) can,
      by rw [I'.keeps.read qb _ qt .ptr qlt id (by simp)]; exact rp,
      by rw [Value.shift, I'.keeps.read qb _ qt u64 qlt id (by simp)]; exact rn⟩
  -- The end: the span's constructor of `r`, its return, and the frame's.
  have finish : ∀ {mC : Mem} {kC : Nat} {LC : List Nat} {bC iC : Nat} (w : Nat),
      Inv [] (fun _ => False) m mC LC → o ≤ n → (c = 2 ^ 64 - 1 ∨ c ≤ n - o) →
      w = (if c = 2 ^ 64 - 1 then n - o else c) →
      (∀ args : List Operand, (F subspanFn_2 LC bC iC).stmt? = some (.call none spanFn_7.name args) →
        mC.operands (F subspanFn_2 LC bC iC) args = .ok (mC, [.ptr rb ro 0, .ptr b (po + o) tg, .int w])) →
      (∃ args, (F subspanFn_2 LC bC iC).stmt? = some (.call none spanFn_7.name args)) →
      (F subspanFn_2 LC bC (iC + 1)).term? = some (.ret none) →
      Fin P orc (St mC kC (F subspanFn_2 LC bC iC)) (SubspanPost (.ptr rb ro 0) b po tg n o c m
        [.ptr rb ro 0, .ptr qb qo qt, .int o, .int c]) := by
    intro mC kC LC bC iC w IC hon hc hw ev ⟨args, hs⟩ ht
    have rtC : mC.Root rb nr := IC.keeps.root rb nr rlt id root
    have rbC : mC.Root b nb := IC.keeps.root b nb blt id rootb
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St mC kC (F subspanFn_2 LC bC iC))
      (spec_sc (.ptr rb ro 0) (.ptr b (po + o) tg) w) rfl rfl hs (ev args hs) found_sc
      ⟨IC.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite rtC ro,
        fun _ _ _ e => by cases e; rw [rtC.2.1]; exact fit, by split at hw <;> omega,
        Or.inr ⟨b, po + o, tg, rfl, rbC.1⟩⟩
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp6.elim
    | none =>
    obtain ⟨rp6, rn6, W⟩ := hp6
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    have st7 := step_ret_none' (P := P) (o := orc) (k := k6) (m := m6) (more := []) (fr := F subspanFn_2 LC bC (iC + 1)) ht
    obtain ⟨Wf, rdf⟩ := fin_write (fr := F subspanFn_2 LC bC (iC + 1)) IC W rlt
    exact (Reach.step (Reach.step ⟨n6, hs6⟩ (step_resume hs)) st7).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨hon, hc, by rw [rdf]; exact rp6, by rw [Mem.read_shift, rdf, ← hw]; exact rn6, Wf⟩
  -- `live 4`, `offset`.
  obtain ⟨m1, R1, v4, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := subspanFn_2) (b := 0) (i := 0)
    (x := 4) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int o) I0 rfl (l0 4 (by decide)) rfl rfl
    (fun m1 e => rvalue_use (vmv (L' := L0.set 4 mE.next) (b' := 0) (i' := 1) v2 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds64 olt)
  generalize hL1 : L0.set 4 mE.next = L1 at R1 v4 I1
  have g1 : ∀ y, y ≠ 4 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have mv1 : ∀ {y cb ty v}, Val mE (F subspanFn_2 L0 0 0) y cb ty v → y ≠ 4 → cb < mE.next → cb ≠ m.next + 4 →
      Val m1 (F subspanFn_2 L1 0 2) y cb ty v := fun h n4 lt c4 =>
    vmv h (g1 _ n4) (e1 _ c4 (by omega))
  have v01 := mv1 v0 (by decide) (by omega) (by omega)
  have v11 := mv1 v1 (by decide) (by omega) (by omega)
  have v21 := mv1 v2 (by decide) (by omega) (by omega)
  have v31 := mv1 v3 (by decide) (by omega) (by omega)
  -- `live 5`, `size()`.
  obtain ⟨m2, k2, R2, v5, I2, KO2, lt2⟩ := live_call (P := P) (o := orc) (k := k) (fn := subspanFn_2) (b := 0) (i := 2)
    (x := 5) (ty := u64) (U := .int n) (vs := [.ptr qb qo qt]) I1 rfl (by rw [g1 5 (by decide)]; exact l0 5 (by decide))
    rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L1.set 5 m1.next) (b' := 0) (i' := 3) v11 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_sz (spec_sz (.ptr qb qo qt) n) (fun m' I' _ => szPre I') (fun _ _ _ hp => post_ld rfl hp) (holds64 nlt)
  generalize hL2 : L1.set 5 m1.next = L2 at R2 v5 I2
  have g2 : ∀ y, y ≠ 5 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have mv2 : ∀ {y cb ty v}, Val m1 (F subspanFn_2 L1 0 2) y cb ty v → y ≠ 5 → cb < m1.next → cb ≠ m.next + 5 →
      Val m2 (F subspanFn_2 L2 0 4) y cb ty v := fun h n5 lt c5 =>
    vmvO (L' := L2) (b' := 0) (i' := 4) h (g2 _ n5) KO2 lt c5
  have v02 := mv2 v01 (by decide) (by omega) (by omega)
  have v12 := mv2 v11 (by decide) (by omega) (by omega)
  have v22 := mv2 v21 (by decide) (by omega) (by omega)
  have v32 := mv2 v31 (by decide) (by omega) (by omega)
  have v42 := mv2 v4 (by decide) (by omega) (by omega)
  -- `live 6`, `offset <= size()`; `live 7`, its cast.
  obtain ⟨m3, R3, v6, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := subspanFn_2) (b := 0) (i := 4)
    (x := 6) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 4)) (.copy (.var 5)))
    (v := .int (if o ≤ n then 1 else 0)) I2 rfl (by rw [g2 6 (by decide), g1 6 (by decide)]; exact l0 6 (by decide))
    rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L2.set 6 m2.next) (b' := 0) (i' := 5) v42 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L2.set 6 m2.next) (b' := 0) (i' := 5) v5 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.le_eval olt nlt)) (by split <;> rfl)
  generalize hL3 : L2.set 6 m2.next = L3 at R3 v6 I3
  have g3 : ∀ y, y ≠ 6 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m4, R4, v7, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := subspanFn_2) (b := 0) (i := 6)
    (x := 7) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 6))) (v := .int (if o ≤ n then 1 else 0))
    I3 rfl (by rw [g3 7 (by decide), g2 7 (by decide), g1 7 (by decide)]; exact l0 7 (by decide)) rfl rfl
    (fun m' e => rvalue_cast_eq
      (vmv (L' := L3.set 7 m3.next) (b' := 0) (i' := 7) v6 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (by split <;> rfl)) (by split <;> rfl)
  generalize hL4 : L3.set 7 m3.next = L4 at R4 v7 I4
  have g4 : ∀ y, y ≠ 7 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have mv4 : ∀ {y cb ty v}, Val m2 (F subspanFn_2 L2 0 4) y cb ty v → y ≠ 6 → y ≠ 7 → cb < m2.next →
      cb ≠ m.next + 6 → cb ≠ m.next + 7 → Val m4 (F subspanFn_2 L4 0 8) y cb ty v := fun h n6 n7 lt c6 c7 =>
    vmv h (by rw [g4 _ n7, g3 _ n6]) (by rw [e4 _ c7 (by omega), e3 _ c6 (by omega)])
  have v04 := mv4 v02 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v14 := mv4 v12 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v24 := mv4 v22 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v34 := mv4 v32 (by decide) (by decide) (by omega) (by omega) (by omega)
  have R4' := ((R1.trans R2).trans R3).trans R4
  rcases Nat.lt_or_ge n o with hno | hon
  · have stB : P.step orc (St m4 k2 (F subspanFn_2 L4 0 8)) = St m4 k2 (F subspanFn_2 L4 1 0) := by
      rw [step_branch' rfl v7.int]; simp [show ¬o ≤ n by omega]
    have stT := step_trap' (P := P) (o := orc) (k := k2) (m := m4) (more := []) (fr := F subspanFn_2 L4 1 0) rfl
    exact ((R4'.step stB).step stT).done (r := .trap) ⟨List.cons_ne_nil _ _, rfl⟩ ⟨Or.inl (by omega), I4.keeps.all⟩
  replace hon : o ≤ n := hon
  have stB : P.step orc (St m4 k2 (F subspanFn_2 L4 0 8)) = St m4 k2 (F subspanFn_2 L4 2 0) := by
    rw [step_branch' rfl v7.int]; simp [hon]
  -- `live 8`, `count == dynamic_extent`.
  obtain ⟨m5, R5, v8, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := subspanFn_2) (b := 2) (i := 0)
    (x := 8) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 3)) (.const 18446744073709551615))
    (v := .int (if c = 2 ^ 64 - 1 then 1 else 0)) I4 rfl
    (by rw [g4 8 (by decide), g3 8 (by decide), g2 8 (by decide), g1 8 (by decide)]; exact l0 8 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L4.set 8 m4.next) (b' := 2) (i' := 1) v34 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (int_const _) (TbcHeap.Lowered.VecInt.eq_eval (b := 18446744073709551615) clt (by decide))) (by split <;> rfl)
  generalize hL5 : L4.set 8 m4.next = L5 at R5 v8 I5
  have g5 : ∀ y, y ≠ 8 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn4 := I4.next
  have mv5 : ∀ {y cb ty v}, Val m4 (F subspanFn_2 L4 0 8) y cb ty v → y ≠ 8 → cb < m4.next → cb ≠ m.next + 8 →
      Val m5 (F subspanFn_2 L5 2 2) y cb ty v := fun h n8 lt c8 => vmv h (g5 _ n8) (e5 _ c8 (by omega))
  have v05 := mv5 v04 (by decide) (by omega) (by omega)
  have v15 := mv5 v14 (by decide) (by omega) (by omega)
  have v25 := mv5 v24 (by decide) (by omega) (by omega)
  have v35 := mv5 v34 (by decide) (by omega) (by omega)
  have R5' := (R4'.step stB).trans R5
  have hn5 := I5.next
  by_cases hc : c = 2 ^ 64 - 1
  · have stB2 : P.step orc (St m5 k2 (F subspanFn_2 L5 2 2)) = St m5 k2 (F subspanFn_2 L5 3 0) := by
      rw [step_branch' rfl v8.int]; simp [hc]
    -- `live 9`, `data()`.
    obtain ⟨m6, k6, R6, v9, I6, KO6, lt6⟩ := live_call (P := P) (o := orc) (k := k2) (fn := subspanFn_2) (b := 3) (i := 0)
      (x := 9) (ty := .ptr) (U := .ptr b po tg) (vs := [.ptr qb qo qt]) I5 rfl
      (by rw [g5 9 (by decide), g4 9 (by decide), g3 9 (by decide), g2 9 (by decide), g1 9 (by decide)]; exact l0 9 (by decide))
      rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L5.set 9 m5.next) (b' := 3) (i' := 1) v15 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_d (spec_d (.ptr qb qo qt) (.ptr b po tg) n) (fun m' I' _ => dPre I') (fun _ _ _ hp => post_ldp hp) rfl
    generalize hL6 : L5.set 9 m5.next = L6 at R6 v9 I6
    have g6 : ∀ y, y ≠ 9 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
    have mv6 : ∀ {y cb ty v}, Val m5 (F subspanFn_2 L5 2 2) y cb ty v → y ≠ 9 → cb < m5.next → cb ≠ m.next + 9 →
        Val m6 (F subspanFn_2 L6 3 2) y cb ty v := fun h n9 lt c9 =>
      vmvO (L' := L6) (b' := 3) (i' := 2) h (g6 _ n9) KO6 lt c9
    have v06 := mv6 v05 (by decide) (by omega) (by omega)
    have v16 := mv6 v15 (by decide) (by omega) (by omega)
    have v26 := mv6 v25 (by decide) (by omega) (by omega)
    -- `live 10`, `data() + offset`.
    have rb6 : m6.Root b nb := I6.keeps.root b nb blt id rootb
    obtain ⟨m7, R7, v10, I7, n7, e7⟩ := live_assign (P := P) (o := orc) (k := k6) (fn := subspanFn_2) (b := 3) (i := 2)
      (x := 10) (ty := .ptr) (rv := .offset (.copy (.var 9)) (.copy (.var 2)) 1) (v := .ptr b (po + o) tg) I6 rfl
      (by rw [g6 10 (by decide), g5 10 (by decide), g4 10 (by decide), g3 10 (by decide), g2 10 (by decide),
        g1 10 (by decide)]; exact l0 10 (by decide)) rfl rfl
      (fun m' e => rvalue_offset'
        (vmv (L' := L6.set 10 m6.next) (b' := 3) (i' := 3) v9 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
        (vmv (L' := L6.set 10 m6.next) (b' := 3) (i' := 3) v26 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (offset_in o (by rw [e _ (by omega) (by omega)]; exact rb6.1) (by rw [e _ (by omega) (by omega), rb6.2.1]; omega))) rfl
    generalize hL7 : L6.set 10 m6.next = L7 at R7 v10 I7
    have g7 : ∀ y, y ≠ 10 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
    have hn6 := I6.next
    have v07 : Val m7 (F subspanFn_2 L7 3 4) 0 m.next .ptr (.ptr rb ro 0) := vmv v06 (g7 0 (by decide)) (e7 _ (by omega) (by omega))
    have v17 : Val m7 (F subspanFn_2 L7 3 4) 1 (m.next + 1) .ptr (.ptr qb qo qt) := vmv v16 (g7 1 (by decide)) (e7 _ (by omega) (by omega))
    have v27 : Val m7 (F subspanFn_2 L7 3 4) 2 (m.next + 2) u64 (.int o) := vmv v26 (g7 2 (by decide)) (e7 _ (by omega) (by omega))
    -- `live 11`, `size()`.
    obtain ⟨m8, k8, R8, v11, I8, KO8, lt8⟩ := live_call (P := P) (o := orc) (k := k6) (fn := subspanFn_2) (b := 3) (i := 4)
      (x := 11) (ty := u64) (U := .int n) (vs := [.ptr qb qo qt]) I7 rfl
      (by rw [g7 11 (by decide), g6 11 (by decide), g5 11 (by decide), g4 11 (by decide), g3 11 (by decide),
        g2 11 (by decide), g1 11 (by decide)]; exact l0 11 (by decide)) rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L7.set 11 m7.next) (b' := 3) (i' := 5) v17 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_sz (spec_sz (.ptr qb qo qt) n) (fun m' I' _ => szPre I') (fun _ _ _ hp => post_ld rfl hp) (holds64 nlt)
    generalize hL8 : L7.set 11 m7.next = L8 at R8 v11 I8
    have g8 : ∀ y, y ≠ 11 → L8[y]? = L7[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
    have hn7 := I7.next
    have v08 := vmvO (L' := L8) (b' := 3) (i' := 6) v07 (g8 0 (by decide)) KO8 (by omega) (by omega)
    have v28 := vmvO (L' := L8) (b' := 3) (i' := 6) v27 (g8 2 (by decide)) KO8 (by omega) (by omega)
    have v108 := vmvO (L' := L8) (b' := 3) (i' := 6) v10 (g8 10 (by decide)) KO8 (by omega) (by omega)
    -- `live 12`, `size() - offset`.
    obtain ⟨m9, R9, v12, I9, n9, e9⟩ := live_assign (P := P) (o := orc) (k := k8) (fn := subspanFn_2) (b := 3) (i := 6)
      (x := 12) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 11)) (.copy (.var 2))) (v := .int ((n - o : Nat) : Int))
      I8 rfl
      (by rw [g8 12 (by decide), g7 12 (by decide), g6 12 (by decide), g5 12 (by decide), g4 12 (by decide),
        g3 12 (by decide), g2 12 (by decide), g1 12 (by decide)]; exact l0 12 (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L8.set 12 m8.next) (b' := 3) (i' := 7) v11 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (vmv (L' := L8.set 12 m8.next) (b' := 3) (i' := 7) v28 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (TbcHeap.Lowered.VecInt.sub_eval nlt hon)) (holds64 (by omega))
    generalize hL9 : L8.set 12 m8.next = L9 at R9 v12 I9
    have g9 : ∀ y, y ≠ 12 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
    have hn8 := I8.next
    have v09 : Val m9 (F subspanFn_2 L9 3 8) 0 m.next .ptr (.ptr rb ro 0) := vmv v08 (g9 0 (by decide)) (e9 _ (by omega) (by omega))
    have v109 : Val m9 (F subspanFn_2 L9 3 8) 10 m6.next .ptr (.ptr b (po + o) tg) :=
      vmv v108 (g9 10 (by decide)) (e9 _ (by omega) (by omega))
    obtain ⟨n, r, he, hp⟩ := finish (kC := k8) (bC := 3) (iC := 8) (n - o) I9 hon (Or.inl hc) (by simp [hc])
      (fun args hs => by
        cases (show some (Stmt.call none spanFn_7.name args) = _ from hs.symm.trans rfl)
        exact operands_cons v09.operand (operands_cons v109.operand (operands_cons v12.operand operands_nil)))
      ⟨_, rfl⟩ rfl
    exact (((((R5'.step stB2).trans R6).trans R7).trans R8).trans R9).fin ⟨n, r, he, hp⟩
  · have stB2 : P.step orc (St m5 k2 (F subspanFn_2 L5 2 2)) = St m5 k2 (F subspanFn_2 L5 4 0) := by
      rw [step_branch' rfl v8.int]; simp [hc]
    -- `live 13`, `count`.
    obtain ⟨m6, R6, v13, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := subspanFn_2) (b := 4) (i := 0)
      (x := 13) (ty := u64) (rv := .use (.copy (.var 3))) (v := .int c) I5 rfl
      (by rw [g5 13 (by decide), g4 13 (by decide), g3 13 (by decide), g2 13 (by decide), g1 13 (by decide)]
          exact l0 13 (by decide)) rfl rfl
      (fun m' e => rvalue_use (vmv (L' := L5.set 13 m5.next) (b' := 4) (i' := 1) v35 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand) (holds64 clt)
    generalize hL6 : L5.set 13 m5.next = L6 at R6 v13 I6
    have g6 : ∀ y, y ≠ 13 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
    have mv6 : ∀ {y cb ty v}, Val m5 (F subspanFn_2 L5 2 2) y cb ty v → y ≠ 13 → cb < m5.next → cb ≠ m.next + 13 →
        Val m6 (F subspanFn_2 L6 4 2) y cb ty v := fun h n13 lt c13 => vmv h (g6 _ n13) (e6 _ c13 (by omega))
    have v06 := mv6 v05 (by decide) (by omega) (by omega)
    have v16 := mv6 v15 (by decide) (by omega) (by omega)
    have v26 := mv6 v25 (by decide) (by omega) (by omega)
    have v36 := mv6 v35 (by decide) (by omega) (by omega)
    -- `live 14`, `size()`.
    obtain ⟨m7, k7, R7, v14, I7, KO7, lt7⟩ := live_call (P := P) (o := orc) (k := k2) (fn := subspanFn_2) (b := 4) (i := 2)
      (x := 14) (ty := u64) (U := .int n) (vs := [.ptr qb qo qt]) I6 rfl
      (by rw [g6 14 (by decide), g5 14 (by decide), g4 14 (by decide), g3 14 (by decide), g2 14 (by decide),
        g1 14 (by decide)]; exact l0 14 (by decide)) rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L6.set 14 m6.next) (b' := 4) (i' := 3) v16 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_sz (spec_sz (.ptr qb qo qt) n) (fun m' I' _ => szPre I') (fun _ _ _ hp => post_ld rfl hp) (holds64 nlt)
    generalize hL7 : L6.set 14 m6.next = L7 at R7 v14 I7
    have g7 : ∀ y, y ≠ 14 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
    have hn6 := I6.next
    have mv7 : ∀ {y cb ty v}, Val m6 (F subspanFn_2 L6 4 2) y cb ty v → y ≠ 14 → cb < m6.next → cb ≠ m.next + 14 →
        Val m7 (F subspanFn_2 L7 4 4) y cb ty v := fun h n14 lt c14 =>
      vmvO (L' := L7) (b' := 4) (i' := 4) h (g7 _ n14) KO7 lt c14
    have v07 := mv7 v06 (by decide) (by omega) (by omega)
    have v17 := mv7 v16 (by decide) (by omega) (by omega)
    have v27 := mv7 v26 (by decide) (by omega) (by omega)
    have v37 := mv7 v36 (by decide) (by omega) (by omega)
    have v137 := mv7 v13 (by decide) (by omega) (by omega)
    -- `live 15`, `size() - offset`; `live 16`, `count <= ...`; `live 17`, its cast.
    obtain ⟨m8, R8, v15, I8, n8, e8⟩ := live_assign (P := P) (o := orc) (k := k7) (fn := subspanFn_2) (b := 4) (i := 4)
      (x := 15) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 14)) (.copy (.var 2)))
      (v := .int ((n - o : Nat) : Int)) I7 rfl
      (by rw [g7 15 (by decide), g6 15 (by decide), g5 15 (by decide), g4 15 (by decide), g3 15 (by decide),
        g2 15 (by decide), g1 15 (by decide)]; exact l0 15 (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L7.set 15 m7.next) (b' := 4) (i' := 5) v14 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (vmv (L' := L7.set 15 m7.next) (b' := 4) (i' := 5) v27 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (TbcHeap.Lowered.VecInt.sub_eval nlt hon)) (holds64 (by omega))
    generalize hL8 : L7.set 15 m7.next = L8 at R8 v15 I8
    have g8 : ∀ y, y ≠ 15 → L8[y]? = L7[y]? := fun y ne => by rw [← hL8, List.getElem?_set_ne (Ne.symm ne)]
    have hn7 := I7.next
    obtain ⟨m9, R9, v16', I9, n9, e9⟩ := live_assign (P := P) (o := orc) (k := k7) (fn := subspanFn_2) (b := 4) (i := 6)
      (x := 16) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 13)) (.copy (.var 15)))
      (v := .int (if c ≤ n - o then 1 else 0)) I8 rfl
      (by rw [g8 16 (by decide), g7 16 (by decide), g6 16 (by decide), g5 16 (by decide), g4 16 (by decide),
        g3 16 (by decide), g2 16 (by decide), g1 16 (by decide)]; exact l0 16 (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L8.set 16 m8.next) (b' := 4) (i' := 7) (vmv (L' := L8) (b' := 4) (i' := 6) v137 (g8 13 (by decide))
          (e8 _ (by omega) (by omega))) (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (vmv (L' := L8.set 16 m8.next) (b' := 4) (i' := 7) v15 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (TbcHeap.Lowered.VecInt.le_eval clt (by omega))) (by split <;> rfl)
    generalize hL9 : L8.set 16 m8.next = L9 at R9 v16' I9
    have g9 : ∀ y, y ≠ 16 → L9[y]? = L8[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
    obtain ⟨m10, R10, v17', I10, n10, e10⟩ := live_assign (P := P) (o := orc) (k := k7) (fn := subspanFn_2) (b := 4)
      (i := 8) (x := 17) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 16)))
      (v := .int (if c ≤ n - o then 1 else 0)) I9 rfl
      (by rw [g9 17 (by decide), g8 17 (by decide), g7 17 (by decide), g6 17 (by decide), g5 17 (by decide),
        g4 17 (by decide), g3 17 (by decide), g2 17 (by decide), g1 17 (by decide)]; exact l0 17 (by decide)) rfl rfl
      (fun m' e => rvalue_cast_eq
        (vmv (L' := L9.set 17 m9.next) (b' := 4) (i' := 9) v16' (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).int (by split <;> rfl)) (by split <;> rfl)
    generalize hL10 : L9.set 17 m9.next = L10 at R10 v17' I10
    have g10 : ∀ y, y ≠ 17 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
    have mv10 : ∀ {y cb ty v}, Val m7 (F subspanFn_2 L7 4 4) y cb ty v → y ≠ 15 → y ≠ 16 → y ≠ 17 → cb < m7.next →
        cb ≠ m.next + 15 → cb ≠ m.next + 16 → cb ≠ m.next + 17 → Val m10 (F subspanFn_2 L10 4 10) y cb ty v :=
      fun h n15 n16 n17 lt c15 c16 c17 =>
        vmv h (by rw [g10 _ n17, g9 _ n16, g8 _ n15])
          (by rw [e10 _ c17 (by omega), e9 _ c16 (by omega), e8 _ c15 (by omega)])
    have v010 := mv10 v07 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
    have v110 := mv10 v17 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
    have v210 := mv10 v27 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
    have v310 := mv10 v37 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega)
    have R10' := ((((((R5'.step stB2).trans R6).trans R7).trans R8).trans R9).trans R10)
    rcases Nat.lt_or_ge (n - o) c with hcn | hcn
    · have stB3 : P.step orc (St m10 k7 (F subspanFn_2 L10 4 10)) = St m10 k7 (F subspanFn_2 L10 6 0) := by
        rw [step_branch' rfl v17'.int]; simp [show ¬c ≤ n - o by omega]
      have stT := step_trap' (P := P) (o := orc) (k := k7) (m := m10) (more := []) (fr := F subspanFn_2 L10 6 0) rfl
      exact ((R10'.step stB3).step stT).done (r := .trap) ⟨List.cons_ne_nil _ _, rfl⟩
        ⟨Or.inr ⟨hc, hon, hcn⟩, I10.keeps.all⟩
    replace hcn : c ≤ n - o := hcn
    have stB3 : P.step orc (St m10 k7 (F subspanFn_2 L10 4 10)) = St m10 k7 (F subspanFn_2 L10 7 0) := by
      rw [step_branch' rfl v17'.int]; simp [hcn]
    have hn10 := I10.next
    -- `live 18`, `data()`.
    obtain ⟨m11, k11, R11, v18, I11, KO11, lt11⟩ := live_call (P := P) (o := orc) (k := k7) (fn := subspanFn_2) (b := 7)
      (i := 0) (x := 18) (ty := .ptr) (U := .ptr b po tg) (vs := [.ptr qb qo qt]) I10 rfl
      (by rw [g10 18 (by decide), g9 18 (by decide), g8 18 (by decide), g7 18 (by decide), g6 18 (by decide),
        g5 18 (by decide), g4 18 (by decide), g3 18 (by decide), g2 18 (by decide), g1 18 (by decide)]
          exact l0 18 (by decide)) rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L10.set 18 m10.next) (b' := 7) (i' := 1) v110 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_d (spec_d (.ptr qb qo qt) (.ptr b po tg) n) (fun m' I' _ => dPre I') (fun _ _ _ hp => post_ldp hp) rfl
    generalize hL11 : L10.set 18 m10.next = L11 at R11 v18 I11
    have g11 : ∀ y, y ≠ 18 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
    have mv11 : ∀ {y cb ty v}, Val m10 (F subspanFn_2 L10 4 10) y cb ty v → y ≠ 18 → cb < m10.next → cb ≠ m.next + 18 →
        Val m11 (F subspanFn_2 L11 7 2) y cb ty v := fun h n18 lt c18 =>
      vmvO (L' := L11) (b' := 7) (i' := 2) h (g11 _ n18) KO11 lt c18
    have v011 := mv11 v010 (by decide) (by omega) (by omega)
    have v211 := mv11 v210 (by decide) (by omega) (by omega)
    have v311 := mv11 v310 (by decide) (by omega) (by omega)
    -- `live 19`, `data() + offset`.
    have rb11 : m11.Root b nb := I11.keeps.root b nb blt id rootb
    obtain ⟨m12, R12, v19, I12, n12, e12⟩ := live_assign (P := P) (o := orc) (k := k11) (fn := subspanFn_2) (b := 7)
      (i := 2) (x := 19) (ty := .ptr) (rv := .offset (.copy (.var 18)) (.copy (.var 2)) 1) (v := .ptr b (po + o) tg) I11 rfl
      (by rw [g11 19 (by decide), g10 19 (by decide), g9 19 (by decide), g8 19 (by decide), g7 19 (by decide),
        g6 19 (by decide), g5 19 (by decide), g4 19 (by decide), g3 19 (by decide), g2 19 (by decide),
        g1 19 (by decide)]; exact l0 19 (by decide)) rfl rfl
      (fun m' e => rvalue_offset'
        (vmv (L' := L11.set 19 m11.next) (b' := 7) (i' := 3) v18 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
        (vmv (L' := L11.set 19 m11.next) (b' := 7) (i' := 3) v211 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
        (offset_in o (by rw [e _ (by omega) (by omega)]; exact rb11.1) (by rw [e _ (by omega) (by omega), rb11.2.1]; omega))) rfl
    generalize hL12 : L11.set 19 m11.next = L12 at R12 v19 I12
    have g12 : ∀ y, y ≠ 19 → L12[y]? = L11[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
    have hn11 := I11.next
    have v012 : Val m12 (F subspanFn_2 L12 7 4) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v011 (g12 0 (by decide)) (e12 _ (by omega) (by omega))
    have v312 : Val m12 (F subspanFn_2 L12 7 4) 3 (m.next + 3) u64 (.int c) :=
      vmv v311 (g12 3 (by decide)) (e12 _ (by omega) (by omega))
    obtain ⟨n, r, he, hp⟩ := finish (kC := k11) (bC := 7) (iC := 4) c I12 hon (Or.inr hcn) (by simp [hc])
      (fun args hs => by
        cases (show some (Stmt.call none spanFn_7.name args) = _ from hs.symm.trans rfl)
        exact operands_cons v012.operand (operands_cons v19.operand (operands_cons v312.operand operands_nil)))
      ⟨_, rfl⟩ rfl
    exact ((((R10'.step stB3).trans R11).trans R12)).fin ⟨n, r, he, hp⟩

/-! ## `string_view::operator[]` -/

-- The proof of StringView.spanIndex_correct, for `string_view`: its `size()` is `sizeFn_4`.
set_option maxHeartbeats 4000000 in
/-- `string_view::operator[](i)`: the address of element `i`, or libc++'s hardened check traps past the size. -/
theorem viewIndex_correct (P : Program) (found : P.find sizeFn_4.name = some sizeFn_4) :
    ∀ r b o tg n i, Triple P operator__Fn_6 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i) := by
  intro r b o tg n i orc m vs k ⟨fresh, hvs, ilt, can, rp, rn, alb, fitb⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have nlt : n < 2 ^ 64 := u64_lt rn
  have acc : operator__Fn_6.accepts [.ptr rb ro rt, .int i] = true := by
    simp [Func.accepts, operator__Fn_6, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals operator__Fn_6.locals [.ptr rb ro rt, .int i]).1
  let fr := entry operator__Fn_6 m
  have nextE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) u64 (.int i) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 2`, `__idx` into it.
  have h2 : fr.locals[2]? = some (m.next + 2) := by simp [fr, operator__Fn_6]
  have st1 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr) (m := mE) (ty := u64) rfl h2 rfl
  let m1 := (mE.endBlock (m.next + 2)).alloc (Blk.fresh .«local» u64.width)
  let f1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have e1 : m1.next = m.next + 8 := by simp only [m1, Mem.alloc_next, Mem.endBlock_next]; omega
  have I1 : Inv [] (fun _ => False) m m1 f1.locals := I0.live h2 _
  have sl2 : Slot m1 f1 2 mE.next u64 := live_slot h2 rfl
  have v01 : Val m1 f1 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 f1 1 (m.next + 1) u64 (.int i) := v1.live (by decide) (by omega) (by omega)
  obtain ⟨m2, hw2, v22, o2, n2, f2', a2⟩ := sl2.store (v := .int i)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have st2 : P.step orc { mem := m1, made := k, stack := [f1], status := .running } =
      { mem := m2, made := k, stack := [f1.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_use v11.operand) hw2)
  have I2 : Inv [] (fun _ => False) m m2 f1.locals :=
    I1.local_ (fun b' lt => o2 b' (by omega)) (f2' I1.fresh) a2 (Nat.le_of_eq n2.symm)
  -- `live 3`, `size()` into it.
  let f2 := f1.next
  have h3 : f2.locals[3]? = some (m.next + 3) := by simp [f2, f1, fr, operator__Fn_6]
  have st3 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := f2) (m := m2) (ty := u64) rfl h3 rfl
  let m3 := (m2.endBlock (m.next + 3)).alloc (Blk.fresh .«local» u64.width)
  let f3 : Frame := { f2 with locals := f2.locals.set 3 m2.next }.next
  have e3 : m3.next = m.next + 9 := by simp only [m3, Mem.alloc_next, Mem.endBlock_next]; omega
  have I3 : Inv [] (fun _ => False) m m3 f3.locals := I2.live h3 _
  have sl3 : Slot m3 f3 3 m2.next u64 := live_slot h3 rfl
  have v03 : Val m3 f3 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    (v01.of_block_eq (o2 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v13 : Val m3 f3 1 (m.next + 1) u64 (.int i) :=
    (v11.of_block_eq (o2 _ (by omega))).next.live (by decide) (by omega) (by omega)
  have v23 : Val m3 f3 2 mE.next u64 (.int i) := v22.next.live (by decide) (by omega) (by omega)
  have l3 : ∀ b', b' < m.next → m3.blocks b' = m.blocks b' := fun b' lt => by
    rw [live_low (by omega) (by omega), o2 b' (by omega), live_low (by omega) (by omega), enter_low lt]
  have eval3 : m3.operands f3 [.copy (.var 0)] = .ok (m3, [.ptr rb ro rt]) := by
    simp only [Mem.operands, v03.operand, Res.ok_bind, Res.pure_eq]
  have pre3 : m3.Fresh ∧ [Value.ptr rb ro rt] = [.ptr rb ro rt] ∧ m3.CanRead (.ptr rb ro rt) ∧ m3.read ((Value.ptr rb ro rt).shift 8) u64 = some (.int n) :=
    ⟨I3.fresh, rfl, canRead_of_block_eq (l3 rb rlt) can, by rw [Value.shift, read_of_block_eq (l3 rb rlt)]; exact rn⟩
  obtain ⟨j4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := { mem := m3, made := k, stack := [f3], status := .running })
    (dest := some (.var 3)) (size_core P sizeFn_4 rfl rfl rfl (.ptr rb ro rt) n) rfl rfl
    (by simp [f3, f2, f1, fr, operator__Fn_6, sizeFn_4]) eval3 found pre3
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | none => exact hp4.elim
  | some w4 =>
  obtain ⟨e4, ld4, sh4⟩ := hp4
  subst w4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have k4o : KeepsOut m3.next m3 m4 [] (fun _ => False) := KeepsOut.of_loads ld4 (Nat.le_refl _)
  have I4 : Inv [] (fun _ => False) m m4 f3.locals := I3.call k4o ld4.gone ld4.fresh ld4.next
  obtain ⟨m5, hw5, v35, o5, n5, f5', a5⟩ := (sl3.of_keepsOut k4o (by omega) id).store (v := .int n)
    (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have stR : P.step orc { mem := m4, made := k4, stack := [f3], status := .ret (some (.int n)) } =
      { mem := m5, made := k4, stack := [f3.next], status := .running } :=
    step_resume_some (g := sizeFn_4.name) (args := [.copy (.var 0)])
      (by simp [f3, f2, f1, fr, operator__Fn_6, sizeFn_4]) hw5
  have I5 : Inv [] (fun _ => False) m m5 f3.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (f5' I4.fresh) a5 (Nat.le_of_eq n5.symm)
  have e5 : m.next + 9 ≤ m5.next := by have := ld4.next; omega
  have v05 : Val m5 f3.next 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
    ((v03.of_keepsOut k4o (by omega) id (by simp)).of_block_eq (o5 _ (by omega))).next
  have v15 : Val m5 f3.next 1 (m.next + 1) u64 (.int i) :=
    ((v13.of_keepsOut k4o (by omega) id (by simp)).of_block_eq (o5 _ (by omega))).next
  have v25 : Val m5 f3.next 2 mE.next u64 (.int i) :=
    ((v23.of_keepsOut k4o (by omega) id (by simp)).of_block_eq (o5 _ (by omega))).next
  -- The span's block, as alive and as large as it was.
  have shb : ((m5.blocks b).alive = true) ∧ o + n ≤ (m5.blocks b).size := by
    rw [o5 b (by omega), (sh4 b (by omega)).1, (sh4 b (by omega)).2, l3 b blt]; exact ⟨alb, fitb⟩
  -- `live 4`, `__idx < size()` into it.
  let f5 := f3.next
  have h4 : f5.locals[4]? = some (m.next + 4) := by simp [f5, f3, f2, f1, fr, operator__Fn_6]
  have st5 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := f5) (m := m5) (ty := bool) rfl h4 rfl
  let m6 := (m5.endBlock (m.next + 4)).alloc (Blk.fresh .«local» bool.width)
  let f6 : Frame := { f5 with locals := f5.locals.set 4 m5.next }.next
  have e6 : m6.next = m5.next + 1 := by simp only [m6, Mem.alloc_next, Mem.endBlock_next]
  have I6 : Inv [] (fun _ => False) m m6 f6.locals := I5.live h4 _
  have sl4 : Slot m6 f6 4 m5.next bool := live_slot h4 rfl
  have v26 : Val m6 f6 2 mE.next u64 (.int i) := v25.live (by decide) (by omega) (by omega)
  have v36 : Val m6 f6 3 m2.next u64 (.int n) := v35.next.live (by decide) (by omega) (by omega)
  obtain ⟨m7, hw7, v47, o7, n7, f7', a7⟩ := sl4.store (v := .int (if i < n then 1 else 0)) (by split <;> rfl)
  have st6 : P.step orc { mem := m6, made := k4, stack := [f6], status := .running } =
      { mem := m7, made := k4, stack := [f6.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_binop' v26.int v36.int (TbcHeap.Lowered.VecInt.lt_eval ilt nlt)) hw7)
  have I7 : Inv [] (fun _ => False) m m7 f6.locals :=
    I6.local_ (fun b' lt => o7 b' (by omega)) (f7' I6.fresh) a7 (Nat.le_of_eq n7.symm)
  -- `live 5`, its cast into it, and the branch.
  let f7 := f6.next
  have h5 : f7.locals[5]? = some (m.next + 5) := by simp [f7, f6, f5, f3, f2, f1, fr, operator__Fn_6]
  have st7 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := f7) (m := m7) (ty := .int ⟨64, true⟩)
    rfl h5 rfl
  let m8 := (m7.endBlock (m.next + 5)).alloc (Blk.fresh .«local» (MemTy.int ⟨64, true⟩).width)
  let f8 : Frame := { f7 with locals := f7.locals.set 5 m7.next }.next
  have e8 : m8.next = m5.next + 2 := by simp only [m8, Mem.alloc_next, Mem.endBlock_next]; omega
  have I8 : Inv [] (fun _ => False) m m8 f8.locals := I7.live h5 _
  have sl5 : Slot m8 f8 5 m7.next (.int ⟨64, true⟩) := live_slot h5 rfl
  have v48 : Val m8 f8 4 m5.next bool (.int (if i < n then 1 else 0)) := v47.next.live (by decide) (by omega) (by omega)
  obtain ⟨m9, hw9, v59, o9, n9, f9', a9⟩ := sl5.store (v := .int (if i < n then 1 else 0)) (by split <;> rfl)
  have st8 : P.step orc { mem := m8, made := k4, stack := [f8], status := .running } =
      { mem := m9, made := k4, stack := [f8.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign (rvalue_cast_eq v48.int (by split <;> rfl)) hw9)
  have I9 : Inv [] (fun _ => False) m m9 f8.locals :=
    I8.local_ (fun b' lt => o9 b' (by omega)) (f9' I8.fresh) a9 (Nat.le_of_eq n9.symm)
  have l9 : ∀ b', b' < m.next → m9.blocks b' = m5.blocks b' := fun b' lt => by
    rw [o9 b' (by omega), live_low (by omega) (by omega), o7 b' (by omega), live_low (by omega) (by omega)]
  have hrun0 : ∀ j, P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + j)))))))
      (operator__Fn_6.call m [.ptr rb ro rt, .int i] k) =
      P.run orc j { mem := m9, made := k4, stack := [f8.next], status := .running } := by
    intro j
    rw [enter_call k acc, run_add, run_one, st1, run_add, run_one, st2, run_add, run_one, st3, run_add, hs4, run_add,
      run_one, stR, run_add, run_two, st5, st6, run_add, run_two, st7, st8]
  by_cases hlt : i < n
  · -- In range: `__data_ + __idx`.
    have v5' : Val m9 f8.next 5 m7.next (.int ⟨64, true⟩) (.int 1) := by
      have := v59.next; rwa [ite_eq_left hlt] at this
    have st9 : P.step orc { mem := m9, made := k4, stack := [f8.next], status := .running } =
        { mem := m9, made := k4, stack := [f8.next.jump 2], status := .running } :=
      step_branch' rfl v5'.int
    let f9 := f8.next.jump 2
    have h6 : f9.locals[6]? = some (m.next + 6) := by simp [f9, f8, f7, f6, f5, f3, f2, f1, fr, operator__Fn_6]
    have st10 := step_live (P := P) (o := orc) (k := k4) (more := []) (fr := f9) (m := m9) (ty := .ptr) rfl h6 rfl
    let m10 := (m9.endBlock (m.next + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    let f10 : Frame := { f9 with locals := f9.locals.set 6 m9.next }.next
    have e10 : m10.next = m5.next + 3 := by simp only [m10, Mem.alloc_next, Mem.endBlock_next]; omega
    have I10 : Inv [] (fun _ => False) m m10 f10.locals := I9.live h6 _
    have sl6 : Slot m10 f10 6 m9.next .ptr := live_slot h6 rfl
    have v06 : Val m6 f6 0 (m.next + 0) .ptr (.ptr rb ro rt) := v05.live (by decide) (by omega) (by omega)
    have v08 : Val m8 f8 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      (v06.of_block_eq (o7 _ (by omega))).next.live (by decide) (by omega) (by omega)
    have v010 : Val m10 f10 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      ((v08.of_block_eq (o9 _ (by omega))).next.jump 2).live (by decide) (by omega) (by omega)
    have v16 : Val m6 f6 1 (m.next + 1) u64 (.int i) := v15.live (by decide) (by omega) (by omega)
    have v18 : Val m8 f8 1 (m.next + 1) u64 (.int i) :=
      (v16.of_block_eq (o7 _ (by omega))).next.live (by decide) (by omega) (by omega)
    have v110 : Val m10 f10 1 (m.next + 1) u64 (.int i) :=
      ((v18.of_block_eq (o9 _ (by omega))).next.jump 2).live (by decide) (by omega) (by omega)
    have rd10 : m10.read (.ptr rb (ro + 0) rt) .ptr = some (.ptr b o tg) := by
      rw [I10.keeps.read rb _ rt .ptr rlt id (by simp)]; exact rp
    obtain ⟨m10', op10, hl10, -, nx10, -, -⟩ := operand_field (k := 0) v010.loc v010.own v010.read
      (I10.keeps.can rb ro rt rlt id (by simp) can) rd10
    have b10 : (m10'.blocks b).alive = true ∧ o + i ≤ (m10'.blocks b).size := by
      rw [(load_shape hl10 b).1, (load_shape hl10 b).2, live_low (by omega) (by omega), l9 b blt]
      exact ⟨shb.1, by have := shb.2; omega⟩
    have off10 : m10'.offset (.ptr b o tg) (i : Int) 1 = .ok (.ptr b (o + i) tg) := offset_in i b10.1 b10.2
    obtain ⟨m11, hw11, v611, o11, n11, f11', a11⟩ := (sl6.of_load hl10).store (v := .ptr b (o + i) tg) rfl
    have st11 : P.step orc { mem := m10, made := k4, stack := [f10], status := .running } =
        { mem := m11, made := k4, stack := [f10.next], status := .running } :=
      step_stmt rfl (by simp) (exec_assign (rvalue_offset' op10 (v110.of_load hl10).int off10) hw11)
    have I11 : Inv [] (fun _ => False) m m11 f10.locals :=
      (I10.load hl10).local_ (fun b' lt => o11 b' (by omega)) (f11' (I10.load hl10).fresh) a11
        (Nat.le_of_eq n11.symm)
    have st12 : P.step orc { mem := m11, made := k4, stack := [f10.next], status := .running } =
        { mem := m11.release f10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + i) tg)) } :=
      step_ret' rfl v611.next.operand
    have hrun : P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + (2 + 2))))))))
        (operator__Fn_6.call m [.ptr rb ro rt, .int i] k) =
        { mem := m11.release f10.next, made := k4, stack := [], status := .ret (some (.ptr b (o + i) tg)) } := by
      rw [hrun0, run_add, run_two, run_two, st9, st10, st11, st12]
    refine ⟨_, .ret (some (.ptr b (o + i) tg)), by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hrun]
    obtain ⟨kF, freshF, deadF, nextF⟩ := I11.release (fr := f10.next) rfl
    exact ⟨hlt, rfl, Loads.of_all kF.all freshF nextF deadF⟩
  · -- Out of range: the hardened check traps.
    have v5' : Val m9 f8.next 5 m7.next (.int ⟨64, true⟩) (.int 0) := by
      have := v59.next; rwa [ite_eq_right hlt] at this
    have st9 : P.step orc { mem := m9, made := k4, stack := [f8.next], status := .running } =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .running } :=
      step_branch' rfl v5'.int
    have st10 : P.step orc { mem := m9, made := k4, stack := [f8.next.jump 1], status := .running } =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .trap } :=
      step_trap' rfl
    have hrun : P.run orc (1 + (1 + (1 + (j4 + (1 + (2 + (2 + 2)))))))
        (operator__Fn_6.call m [.ptr rb ro rt, .int i] k) =
        { mem := m9, made := k4, stack := [f8.next.jump 1], status := .trap } := by
      rw [hrun0, run_two, st9, st10]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I9.keeps.all⟩

/-! ## `storageMut()` -/

private theorem post_oh {pb off : Nat} {s : TbcDs.Str} {t : List Char} {m1 m' : Mem} {r : Outcome} {vs : List Value}
    (hp : OnHeapPost pb off s t m1 vs r m') : r = .ret (some (.int (if s.heap then 1 else 0))) ∧ Loads m1 m' := by
  cases r with
  | ret v =>
    cases v with
    | none => exact hp.elim
    | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
  | trap => exact hp.elim
  | unwind _ => exact hp.elim

/-- A frame's step that wrote only the `n` bytes at `p`, a local from `m0.next` on. -/
theorem inv_away {m0 m1 m2 : Mem} {l : List Nat} {p : Value} {n : Nat} (I : Inv [] (fun _ => False) m0 m1 l)
    (W : Writes m1 m2 p n) (hp : ∀ pb off t, p = .ptr pb off t → m0.next ≤ pb) : Inv [] (fun _ => False) m0 m2 l :=
  I.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (W.keeps.mono I.next) hp)
    (fun b lt d => W.keeps.dead b lt d) W.dead W.fresh W.next

set_option maxHeartbeats 8000000 in
theorem storageMut_correct (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_st : P.find storageOfFn.name = some storageOfFn) (found_av : P.find viewMutFn_3.name = some viewMutFn_3)
    (found_sa : P.find spanFn.name = some spanFn)
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t))
    (spec_st : ∀ r pb off hb cap, Triple P storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap))
    (spec_av : ∀ r a, Triple P viewMutFn_3 (Slot8Pre r a) (Slot8Post r a))
    (spec_sa : ∀ r a p, Triple P spanFn (SpanArrPre r a p) (SpanArrPost r p)) :
    ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t) := by
  intro r pb off s t orc m vs k ⟨fresh, hvs, h, ⟨rb, ro, nr, hr, root, fit⟩, dj, djh⟩
  subst hvs; subst hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead ro)
  have plt := h.lt fresh
  have ap : Apart (.ptr rb ro 0) pb := fun _ _ _ e => by cases e; exact (dj _ _ _ _ _ _ rfl rfl).symm
  have aph : ∀ hb, Owns m pb off hb → Apart (.ptr rb ro 0) hb :=
    fun hb ow _ _ _ e => by cases e; exact (djh hb ow _ _ _ _ _ _ rfl rfl).symm
  have acc : storageMutFn.accepts [.ptr rb ro 0, .ptr pb off 0] = true := by
    simp [Func.accepts, storageMutFn, MemTy.admits]
  have v0 : Val (m.allocLocals storageMutFn.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (F storageMutFn (List.range' m.next 7) 0 0) 0 m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals storageMutFn.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (F storageMutFn (List.range' m.next 7) 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals storageMutFn.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (List.range' m.next 7) := Inv.enter fresh
  have nextE : (m.allocLocals storageMutFn.locals [.ptr rb ro 0, .ptr pb off 0]).1.next = m.next + 7 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F storageMutFn (List.range' m.next 7) 0 0)) (StorageMutPost (.ptr rb ro 0) pb off s t m _)
  generalize (m.allocLocals storageMutFn.locals [.ptr rb ro 0, .ptr pb off 0]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 7 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 7 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have hn0 := I0.next
  -- `live 2`, `onHeap()` into it.
  obtain ⟨m1, k1, R1, v2, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (fn := storageMutFn) (b := 0) (i := 0)
    (x := 2) (ty := bool) (U := .int (if s.heap then 1 else 0)) (vs := [.ptr pb off 0]) I0 rfl (l0 2 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_oh (spec_oh pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, StrAt.of_keepsAll h fresh I'.keeps.all⟩)
    (fun _ _ _ hp => post_oh hp) (by split <;> rfl)
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  have v11 := vmvO (L' := L1) (b' := 0) (i' := 2) v1 (g1 1 (by decide)) KO1 (by omega) (by omega)
  have hn1 := I1.next
  have ownI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m m' L' → m'.Own pb ∧ (m'.blocks pb).size = (m.blocks pb).size :=
    fun I' => ⟨I'.keeps.owned pb plt id h.own, (I'.keeps.root pb _ plt id h.own.root).2.1⟩
  have fits0 := h.fits
  cases hh : s.heap
  · -- inline: `span<char>(bytes.viewMut())`.
    have stB : P.step orc (St m1 k1 (F storageMutFn L1 0 2)) = St m1 k1 (F storageMutFn L1 2 0) := by
      rw [step_branch' rfl v2.int]; simp [hh]
    have cap23 : s.bytes.cap = 23 := by have := h.rep.2.2.1 hh; simpa [TbcDs.Str.inline] using this
    obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := orc) (k := k1) (fn := storageMutFn) (b := 2) (i := 0)
      I1 rfl (by rw [g1 4 (by decide)]; exact l0 4 (by decide)) rfl
    generalize hL2 : L1.set 4 m1.next = L2 at st2 I2
    have g2 : ∀ y, y ≠ 4 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
    have len1 : 4 < L1.length := Nat.lt_of_not_le fun hh' => by
      have := l0 4 (by decide); rw [← g1 4 (by decide), List.getElem?_eq_none hh'] at this; cases this
    have l42 : L2[4]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self len1
    obtain ⟨m3, R3, v5, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := storageMutFn) (b := 2) (i := 1)
      (x := 5) (ty := .ptr) (rv := .use (.addr 4)) (v := .ptr m1.next 0 0) I2 rfl
      (by rw [g2 5 (by decide), g1 5 (by decide)]; exact l0 5 (by decide)) rfl rfl
      (fun m' _ => by
        have : (L2.set 5 m2.next)[4]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l42]
        simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
    generalize hL3 : L2.set 5 m2.next = L3 at R3 v5 I3
    have g3 : ∀ y, y ≠ 5 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
    have v13 : Val m3 (F storageMutFn L3 2 3) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
      vmv v11 (by rw [g3 1 (by decide), g2 1 (by decide)]) (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
    have v03 : Val m3 (F storageMutFn L3 2 3) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v01 (by rw [g3 0 (by decide), g2 0 (by decide)]) (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
    obtain ⟨m4, R4, v6, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := storageMutFn) (b := 2) (i := 3)
      (x := 6) (ty := .ptr) (rv := .offset (.copy (.var 1)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I3 rfl
      (by rw [g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
      (fun m' e => by
        have ev := vmv (L' := L3.set 6 m3.next) (b' := 2) (i' := 4) v13 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have epb : m'.blocks pb = m3.blocks pb := e _ (by omega) (by omega)
        exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact (ownI I3).1.1)
          (by rw [epb, (ownI I3).2]; omega))) rfl
    generalize hL4 : L3.set 6 m3.next = L4 at R4 v6 I4
    have g4 : ∀ y, y ≠ 6 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    have hn3 := I3.next
    have v54 : Val m4 (F storageMutFn L4 2 5) 5 m2.next .ptr (.ptr m1.next 0 0) :=
      vmv v5 (g4 5 (by decide)) (e4 _ (by omega) (by omega))
    have v04 : Val m4 (F storageMutFn L4 2 5) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v03 (g4 0 (by decide)) (e4 _ (by omega) (by omega))
    have own4 : m4.Own m1.next :=
      Mem.Own.of_block_eq (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)]) own2
    have size4 : (m4.blocks m1.next).size = 8 := by
      rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)]; exact size2
    -- `bytes.viewMut()` into the local span.
    obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m4 k1 (F storageMutFn L4 2 5))
      (spec_av (.ptr m1.next 0 0) (.ptr pb (off + 8) 0)) rfl rfl rfl
      (by simp only [Mem.operands, v54.operand, v6.operand, Res.ok_bind, Res.pure_eq]) found_av
      ⟨I4.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own4.root 0,
        fun _ _ _ e => by cases e; rw [size4]; decide, pb, off + 8, 0, rfl, (ownI I4).1.1, by rw [(ownI I4).2]; omega⟩
    cases r5 with
    | trap => exact hp5.elim
    | unwind _ => exact hp5.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp5.elim
    | none =>
    obtain ⟨rp5, W5⟩ := hp5
    obtain ⟨k5, hs5⟩ := ha5.ret_ex
    have hn4 := I4.next
    have I5 := inv_away I4 W5 fun _ _ _ e => by cases e; omega
    have v05 : Val m5 (F storageMutFn L4 2 6) 0 m.next .ptr (.ptr rb ro 0) :=
      (v04.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
    have v55 : Val m5 (F storageMutFn L4 2 6) 5 m2.next .ptr (.ptr m1.next 0 0) :=
      (v54.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
    -- `span<char>(view)` into the result.
    have rt5 : m5.Root rb nr := I5.keeps.root rb nr rlt id root
    obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k5 (F storageMutFn L4 2 6))
      (spec_sa (.ptr rb ro 0) (.ptr m1.next 0 0) (.ptr pb (off + 8) 0)) rfl rfl rfl
      (by simp only [Mem.operands, v05.operand, v55.operand, Res.ok_bind, Res.pure_eq]) found_sa
      ⟨I5.fresh, rfl, ⟨rb, ro, nr, rfl, rt5, fit⟩, W5.write.canRead, rp5, rfl⟩
    cases r6 with
    | trap => exact hp6.elim
    | unwind _ => exact hp6.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp6.elim
    | none =>
    obtain ⟨rp6, rn6, W6⟩ := hp6
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    have st7 := step_ret_none' (P := P) (o := orc) (k := k6) (m := m6) (more := []) (fr := F storageMutFn L4 2 7) rfl
    obtain ⟨Wf, rdf⟩ := fin_write (fr := F storageMutFn L4 2 7) I5 W6 rlt
    have R7 := (((((((R1.step stB).step st2).trans R3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl)).trans
      ⟨n6, hs6⟩).step (step_resume rfl) |>.step st7
    refine R7.done (r := .ret none) ⟨rfl, rfl⟩
      ⟨.ptr pb (off + 8) 0, Or.inl ⟨hh, rfl⟩, ?_, ?_, StrAt.of_keeps h fresh Wf.keeps ap aph, Wf⟩
    · rw [rdf]; exact rp6
    · rw [Mem.read_shift, rdf, cap23]; exact rn6
  · -- on the heap: `storageOf(heap)`.
    have stB : P.step orc (St m1 k1 (F storageMutFn L1 0 2)) = St m1 k1 (F storageMutFn L1 1 0) := by
      rw [step_branch' rfl v2.int]; simp [hh]
    obtain ⟨-, c1, c2, hb, hbne, r8, r16, r24, ht⟩ := h.repr.resolve_left fun h' => by rw [h'.1] at hh; cases hh
    have hblt := own_lt ht.own fresh
    obtain ⟨m2, R2, v3, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := storageMutFn) (b := 1) (i := 0)
      (x := 3) (ty := .ptr) (rv := .offset (.copy (.var 1)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I1 rfl
      (by rw [g1 3 (by decide)]; exact l0 3 (by decide)) rfl rfl
      (fun m' e => by
        have ev := vmv (L' := L1.set 3 m1.next) (b' := 1) (i' := 1) v11 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have epb : m'.blocks pb = m1.blocks pb := e _ (by omega) (by omega)
        exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact (ownI I1).1.1)
          (by rw [epb, (ownI I1).2]; omega))) rfl
    generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
    have v02 : Val m2 (F storageMutFn L2 1 2) 0 m.next .ptr (.ptr rb ro 0) :=
      vmv v01 (by rw [← hL2, List.getElem?_set_ne (by decide)]) (e2 _ (by omega) (by omega))
    have rt2 : m2.Root rb nr := I2.keeps.root rb nr rlt id root
    obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc) (s := St m2 k1 (F storageMutFn L2 1 2))
      (spec_st (.ptr rb ro 0) pb off hb s.bytes.cap) rfl rfl rfl
      (by simp only [Mem.operands, v02.operand, v3.operand, Res.ok_bind, Res.pure_eq]) found_st
      ⟨I2.fresh, rfl, (ownI I2).1, by rw [(ownI I2).2]; exact fits0, hbne,
        by unfold Owns; rw [I2.keeps.read pb _ 0 _ plt id (by simp)]; exact r8,
        by rw [I2.keeps.read pb _ 0 _ plt id (by simp)]; exact r24, c1, (I2.keeps.owned hb hblt id ht.own).1,
        TbcHeap.Lowered.BoxInt.Mem.Root.canWrite rt2 ro, fun _ _ _ e => by cases e; rw [rt2.2.1]; exact fit,
        fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact dj _ _ _ _ _ _ rfl rfl⟩
    cases r3 with
    | trap => exact hp3.elim
    | unwind _ => exact hp3.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp3.elim
    | none =>
    obtain ⟨rp3, rn3, W3⟩ := hp3
    obtain ⟨k3, hs3⟩ := ha3.ret_ex
    have st4 := step_ret_none' (P := P) (o := orc) (k := k3) (m := m3) (more := []) (fr := F storageMutFn L2 1 3) rfl
    obtain ⟨Wf, rdf⟩ := fin_write (fr := F storageMutFn L2 1 3) I2 W3 rlt
    have R4 := ((((R1.step stB).trans R2).trans ⟨n3, hs3⟩).step (step_resume rfl)).step st4
    refine R4.done (r := .ret none) ⟨rfl, rfl⟩ ⟨.ptr hb 0 0, Or.inr ⟨hh, hb, r8, rfl⟩, ?_, ?_,
      StrAt.of_keeps h fresh Wf.keeps ap aph, Wf⟩
    · rw [rdf]; exact rp3
    · rw [Mem.read_shift, rdf]; exact rn3

/-! ## The storage's bytes -/

/-- The storage `data()` points to: its owner's block, reached only through its root, `capacity() + 1` bytes
from it within the block. -/
private theorem dataOf_own {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (d : DataOf m pb off s p) :
    ∃ b o, p = .ptr b o 0 ∧ m.Own b ∧ o + (s.bytes.cap + 1) ≤ (m.blocks b).size ∧ b < m.next ∧
      ∀ i (hi : i < t.length), m.read (.ptr b (o + i) 0) i8 = some (.int (sbyte t[i])) := by
  rcases d with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
  · obtain ⟨-, ht, -⟩ := h.repr.resolve_right fun h' => by rw [h'.1] at hs; cases hs
    have cap := h.rep.2.2.1 hs
    simp only [TbcDs.Str.inline] at cap
    exact ⟨pb, off + 8, rfl, h.own, by have := h.fits; omega, h.lt fresh, ht.1⟩
  · obtain ⟨-, -, -, hb', -, r8, -, -, ht⟩ := h.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    unfold Owns at ow; rw [r8] at ow; cases ow
    exact ⟨hb, 0, rfl, ht.own, by rw [ht.size]; omega, own_lt ht.own fresh, ht.text.1⟩

/-- The storage a `String` owns is a block below the memory's next. -/
private theorem owns_lt {m : Mem} {pb off hb : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (ow : Owns m pb off hb) : hb < m.next := by
  rcases h.repr with ⟨-, ht, -⟩ | ⟨-, -, -, hb', -, r8, -, -, ht⟩
  · exfalso
    obtain ⟨x, hx⟩ : ∃ x, m.read (.ptr pb (off + 8) 0) i8 = some (.int x) := by
      cases t with
      | nil => exact ⟨0, by simpa using ht.2⟩
      | cons a t => exact ⟨_, by simpa using ht.1 0 (by simp)⟩
    exact read_ptr_of_read_i8 hx ow
  · unfold Owns at ow; rw [r8] at ow; cases ow; exact own_lt ht.own fresh

/-- `data()` read in a memory the frame keeps: as in the memory it was entered from. -/
private theorem dataOf_back {m mC : Mem} {L : List Nat} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value}
    (h : StrAt m pb off s t) (fresh : m.Fresh) (I : Inv [] (fun _ => False) m mC L) (d : DataOf mC pb off s p) :
    DataOf m pb off s p := by
  rcases d with h1 | ⟨hs, hb, ow, rfl⟩
  · exact Or.inl h1
  · refine Or.inr ⟨hs, hb, ?_, rfl⟩
    unfold Owns at ow ⊢; rw [← I.keeps.read pb _ 0 .ptr (h.lt fresh) id (by simp)]; exact ow

/-- A local's block, from the frame's on, is apart from every block below it. -/
theorem local_disjoint {m : Mem} {b c : Nat} (lt : b < m.next) (le : m.next ≤ c) (o : Nat) :
    Disjoint (.ptr c 0 0) (.ptr b o 0) := fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega

/-! ## `dataMut()` -/

set_option maxHeartbeats 4000000 in
theorem dataMut_correct (P : Program) (found_sm : P.find storageMutFn.name = some storageMutFn)
    (found_d : P.find dataFn_6.name = some dataFn_6)
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_d : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p)) :
    ∀ pb off s t, Triple P dataMutFn_2 (StrPre pb off s t []) (DataMutPost pb off s t) := by
  intro pb off s t orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : dataMutFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, dataMutFn_2, MemTy.admits]
  have v0 : Val (m.allocLocals dataMutFn_2.locals [.ptr pb off 0]).1 (F dataMutFn_2 (List.range' m.next 4) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals dataMutFn_2.locals [.ptr pb off 0]).1 (List.range' m.next 4) :=
    Inv.enter fresh
  have nextE : (m.allocLocals dataMutFn_2.locals [.ptr pb off 0]).1.next = m.next + 4 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F dataMutFn_2 (List.range' m.next 4) 0 0)) (DataMutPost pb off s t m _)
  generalize (m.allocLocals dataMutFn_2.locals [.ptr pb off 0]).1 = mE at v0 I0 nextE ⊢
  generalize hL0 : List.range' m.next 4 = L0 at v0 I0 ⊢
  have l0 : ∀ x, x < 4 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have hn0 := I0.next
  -- `live 1`, the span; `live 2`, its address.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := dataMutFn_2) (b := 0) (i := 0)
    I0 rfl (l0 1 (by decide)) rfl
  generalize hL1 : L0.set 1 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 1 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have len0 : 1 < L0.length := Nat.lt_of_not_le fun hh => by
    have := l0 1 (by decide); rw [List.getElem?_eq_none hh] at this; cases this
  have l11 : L1[1]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self len0
  obtain ⟨m2, R2, v2, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := dataMutFn_2) (b := 0) (i := 1)
    (x := 2) (ty := .ptr) (rv := .use (.addr 1)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 2 (by decide)]; exact l0 2 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 2 m1.next)[1]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l11]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 2 m1.next = L2 at R2 v2 I2
  have g2 : ∀ y, y ≠ 2 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 : Val m2 (F dataMutFn_2 L2 0 3) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g2 0 (by decide), g1 0 (by decide)]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have own2 : m2.Own mE.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own1
  have size2 : (m2.blocks mE.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  -- `storageMut()` into the span.
  have S2 : StrAt m2 pb off s t := StrAt.of_keepsAll h fresh I2.keeps.all
  have owns2 : ∀ hb, Owns m2 pb off hb → hb < m.next := fun hb ow =>
    owns_lt h fresh (by unfold Owns at ow ⊢; rw [← I2.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ow)
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc) (s := St m2 k (F dataMutFn_2 L2 0 3))
    (spec_sm (.ptr mE.next 0 0) pb off s t) rfl rfl rfl
    (by simp only [Mem.operands, v2.operand, v02.operand, Res.ok_bind, Res.pure_eq]) found_sm
    ⟨I2.fresh, rfl, S2, ⟨mE.next, 0, 16, rfl, by rw [← size2]; exact own2.root, by omega⟩,
      local_disjoint plt (by omega) off, fun hb ow => local_disjoint (owns2 hb ow) (by omega) 0⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨p, dp, rp3, rn3, -, W3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have hn2 := I2.next
  have hW3 := W3.next
  have I3 := inv_away I2 W3 fun _ _ _ e => by cases e; omega
  have v23 : Val m3 (F dataMutFn_2 L2 0 4) 2 m1.next .ptr (.ptr mE.next 0 0) :=
    (v2.of_keeps W3.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have dp0 := dataOf_back h fresh I2 dp
  obtain ⟨b, o, rfl, -, -, -, -⟩ := dataOf_own h fresh dp0
  -- `live 3`, the span's `data()`; returned.
  obtain ⟨m4, k4, R4, v3, I4, -, -⟩ := live_call (P := P) (o := orc) (k := k3) (fn := dataMutFn_2) (b := 0) (i := 4)
    (x := 3) (ty := .ptr) (U := .ptr b o 0) (vs := [.ptr mE.next 0 0]) I3 rfl
    (by rw [g2 3 (by decide), g1 3 (by decide)]; exact l0 3 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L2.set 3 m3.next) (b' := 0) (i' := 5) v23 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_d (spec_d (.ptr mE.next 0 0) (.ptr b o 0) (s.bytes.cap + 1))
    (fun m' I' e => by
      have eb : m'.blocks mE.next = m3.blocks mE.next := e _ (by omega) (by omega)
      exact ⟨I'.fresh, rfl, canRead_of_block_eq eb W3.write.canRead, by rw [read_of_block_eq eb]; exact rp3,
        by rw [Value.shift, read_of_block_eq eb]; exact rn3⟩)
    (fun _ _ _ hp => post_ldp hp) rfl
  have st5 := step_ret' (P := P) (o := orc) (k := k4) (more := []) (fr := F dataMutFn_2 (L2.set 3 m3.next) 0 6) rfl v3.operand
  obtain ⟨KF, freshF, deadF, nextF⟩ := I4.release (fr := F dataMutFn_2 (L2.set 3 m3.next) 0 6) rfl
  exact (((((Reach.one st1).trans R2).trans ⟨n3, hs3⟩).step (step_resume rfl)).trans R4 |>.step st5).done
    (r := .ret (some (.ptr b o 0))) ⟨rfl, rfl⟩
    ⟨dp0, StrAt.of_keepsAll h fresh KF.all, Loads.of_all KF.all freshF nextF deadF⟩

/-! ## `atMut(i)` and `operator[](i) const` -/

theorem post_size {pb off : Nat} {s : TbcDs.Str} {t : List Char} {m1 m' : Mem} {r : Outcome} {vs : List Value}
    (hp : SizePost pb off s t m1 vs r m') : r = .ret (some (.int s.size)) ∧ Loads m1 m' := by
  cases r with
  | ret v =>
    cases v with
    | none => exact hp.elim
    | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
  | trap => exact hp.elim
  | unwind _ => exact hp.elim

private theorem post_index {b o n i : Nat} {tg : Tag} {m1 m' : Mem} {r : Outcome} {vs : List Value} (lt : i < n)
    (hp : SpanIndexPost b o tg n i m1 vs r m') : r = .ret (some (.ptr b (o + i) tg)) ∧ Loads m1 m' := by
  cases r with
  | ret v =>
    cases v with
    | none => exact hp.elim
    | some p => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
  | trap => exact absurd hp.1 (by omega)
  | unwind _ => exact hp.elim

/-- `TELAR_CHECK(index < size())`'s run: the two locals, `size()`, the comparison; past the size, the trap
where `get` traps, else the frame at block 2 with what it keeps. -/
private theorem check_index {P : Program} {orc : Oracle} {k : Nat} {f : Func} {m mE : Mem} {L0 : List Nat}
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {i : Nat} {post : Outcome → Mem → Prop}
    (found_size : P.find sizeFn_2.name = some sizeFn_2)
    (spec_size : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (fresh : m.Fresh) (h : StrAt m pb off s t) (ilt : i < 2 ^ 64)
    (t2 : f.locals[2]? = some (.val u64)) (t3 : f.locals[3]? = some (.val u64)) (t4 : f.locals[4]? = some (.val bool))
    (hb0 : f.blocks[0]? = atMutFn_2.blocks[0]?) (hb1 : f.blocks[1]? = atMutFn_2.blocks[1]?)
    (v0 : Val mE (F f L0 0 0) 0 m.next .ptr (.ptr pb off 0)) (v1 : Val mE (F f L0 0 0) 1 (m.next + 1) u64 (.int i))
    (I0 : Inv [] (fun _ => False) m mE L0) (l0 : ∀ x, x < 5 → L0[x]? = some (m.next + x)) (hn0 : m.next + 5 ≤ mE.next)
    (trap : ∀ m', s.get i = .trap → KeepsAll m.next m m' → post .trap m')
    (ok : ∀ m2 k2 L2, i < s.size → Inv [] (fun _ => False) m m2 L2 → Val m2 (F f L2 2 0) 0 m.next .ptr (.ptr pb off 0) →
      Val m2 (F f L2 2 0) 1 (m.next + 1) u64 (.int i) → (∀ y, 5 ≤ y → L2[y]? = L0[y]?) → mE.next + 3 ≤ m2.next →
      Fin P orc (St m2 k2 (F f L2 2 0)) post) :
    Fin P orc (St mE k (F f L0 0 0)) post := by
  have plt := h.lt fresh
  have sz := h.rep.1
  have szlt : s.size < 2 ^ 64 := by have := h.rep.2.1; rcases h.repr with ⟨hs, -⟩ | ⟨-, c1, -⟩
                                    · have := h.rep.2.2.1 hs; simp [TbcDs.Str.inline] at this; omega
                                    · omega
  have sm : ∀ L j, (F f L 0 j).stmt? = (F atMutFn_2 L 0 j).stmt? := by
    intro L j; simp only [Frame.stmt?, hb0]
  obtain ⟨m1, R1, v2, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := f) (b := 0) (i := 0) (x := 2)
    (ty := u64) (rv := .use (.copy (.var 1))) (v := .int i) I0 (sm L0 0) (l0 2 (by decide)) t2 (sm _ 1)
    (fun m1 e => rvalue_use (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds64 ilt)
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F f L1 0 2) 0 m.next .ptr (.ptr pb off 0) := vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F f L1 0 2) 1 (m.next + 1) u64 (.int i) := vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  obtain ⟨m2, k2, R2, v3, I2, KO2, lt2⟩ := live_call (P := P) (o := orc) (k := k) (fn := f) (b := 0) (i := 2) (x := 3)
    (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I1 (sm L1 2) (by rw [g1 3 (by decide)]; exact l0 3 (by decide))
    t3 (sm _ 3)
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L1.set 3 m1.next) (b' := 0) (i' := 3) v01 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_size (spec_size pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, StrAt.of_keepsAll h fresh I'.keeps.all⟩)
    (fun _ _ _ hp => post_size hp) (holds64 szlt)
  generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 := I1.next
  have v02 := vmvO (L' := L2) (b' := 0) (i' := 4) v01 (g2 0 (by decide)) KO2 (by omega) (by omega)
  have v12 := vmvO (L' := L2) (b' := 0) (i' := 4) v11 (g2 1 (by decide)) KO2 (by omega) (by omega)
  have v22 := vmvO (L' := L2) (b' := 0) (i' := 4) v2 (g2 2 (by decide)) KO2 (by omega) (by omega)
  obtain ⟨m3, R3, v4, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := f) (b := 0) (i := 4) (x := 4)
    (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 2)) (.copy (.var 3))) (v := .int (if i < s.size then 1 else 0))
    I2 (sm L2 4) (by rw [g2 4 (by decide), g1 4 (by decide)]; exact l0 4 (by decide)) t4 (sm _ 5)
    (fun m' e => rvalue_binop'
      (vmv (L' := L2.set 4 m2.next) (b' := 0) (i' := 5) v22 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L2.set 4 m2.next) (b' := 0) (i' := 5) v3 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.lt_eval ilt szlt)) (by split <;> rfl)
  generalize hL3 : L2.set 4 m2.next = L3 at R3 v4 I3
  have g3 : ∀ y, y ≠ 4 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have tm : (F f L3 0 6).term? = some (.branch (.copy (.var 4)) 2 1) := by
    simp only [Frame.term?, hb0]; rfl
  have R3' := (R1.trans R2).trans R3
  by_cases hi : i < s.size
  · have stB : P.step orc (St m3 k2 (F f L3 0 6)) = St m3 k2 (F f L3 2 0) := by
      rw [step_branch' tm v4.int]; simp [hi]
    refine (R3'.step stB).fin (ok m3 k2 L3 hi I3 (vmv v02 (g3 0 (by decide)) (e3 _ (by omega) (by omega)))
      (vmv v12 (g3 1 (by decide)) (e3 _ (by omega) (by omega))) (fun y hy => ?_) (by omega))
    rw [g3 y (by omega), g2 y (by omega), g1 y (by omega)]
  · have stB : P.step orc (St m3 k2 (F f L3 0 6)) = St m3 k2 (F f L3 1 0) := by
      rw [step_branch' tm v4.int]; simp [hi]
    have stT := step_trap' (P := P) (o := orc) (k := k2) (m := m3) (more := []) (fr := F f L3 1 0)
      (by simp only [Frame.term?, hb1]; rfl)
    exact ((R3'.step stB).step stT).done (r := .trap) ⟨List.cons_ne_nil _ _, rfl⟩
      (trap m3 (by simp [TbcDs.Str.get, hi]) I3.keeps.all)

/-- The character `get` gives below the size: the text's. -/
private theorem get_char {s : TbcDs.Str} {t : List Char} (h : s.Rep t) {i : Nat} (hi : i < t.length) :
    s.get i = .ok t[i] := by
  obtain ⟨c, hc, e⟩ := (TbcDs.Str.get_rep h i).1 hi
  rw [List.getElem?_eq_getElem hi] at e
  cases e; exact hc

set_option maxHeartbeats 8000000 in
theorem atMut_correct (P : Program) (found_size : P.find sizeFn_2.name = some sizeFn_2)
    (found_sm : P.find storageMutFn.name = some storageMutFn) (found_si : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_size : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_si : ∀ r b o tg n i, Triple P operator__Fn_5 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i)) :
    ∀ pb off s t i, Triple P atMutFn_2 (AtPre pb off s t i) (AtMutPost pb off s t i) := by
  intro pb off s t i orc m vs k ⟨⟨fresh, hvs, h⟩, ilt⟩
  subst hvs
  have plt := h.lt fresh
  have acc : atMutFn_2.accepts [.ptr pb off 0, .int i] = true := by
    simp [Func.accepts, atMutFn_2, MemTy.admits, TbcCore.IntTy.holds]; omega
  have v0 : Val (m.allocLocals atMutFn_2.locals [.ptr pb off 0, .int i]).1 (F atMutFn_2 (List.range' m.next 8) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals atMutFn_2.locals [.ptr pb off 0, .int i]).1 (F atMutFn_2 (List.range' m.next 8) 0 0) 1
      (m.next + 1) u64 (.int i) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals atMutFn_2.locals [.ptr pb off 0, .int i]).1 (List.range' m.next 8) :=
    Inv.enter fresh
  have nextE : (m.allocLocals atMutFn_2.locals [.ptr pb off 0, .int i]).1.next = m.next + 8 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F atMutFn_2 (List.range' m.next 8) 0 0)) (AtMutPost pb off s t i m _)
  generalize (m.allocLocals atMutFn_2.locals [.ptr pb off 0, .int i]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 8 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 8 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  refine check_index found_size spec_size fresh h ilt rfl rfl rfl rfl rfl v0 v1 I0 (fun x hx => l0 x (by omega)) (by omega)
    (fun m' tr ka => ⟨tr, ka⟩) ?_
  intro m2 k2 L2 hi I2 v02 v12 hL hn2
  have sz := h.rep.1
  have szc := h.rep.2.1
  -- `live 5`, the span; `live 6`, its address.
  obtain ⟨m3, st3, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := orc) (k := k2) (fn := atMutFn_2) (b := 2) (i := 0)
    I2 rfl (by rw [hL 5 (by decide)]; exact l0 5 (by decide)) rfl
  generalize hL3 : L2.set 5 m2.next = L3 at st3 I3
  have g3 : ∀ y, y ≠ 5 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have len2 : 5 < L2.length := Nat.lt_of_not_le fun hh => by
    have := l0 5 (by decide); rw [← hL 5 (by decide), List.getElem?_eq_none hh] at this; cases this
  have l53 : L3[5]? = some m2.next := by rw [← hL3]; exact List.getElem?_set_self len2
  obtain ⟨m4, R4, v6, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := atMutFn_2) (b := 2) (i := 1)
    (x := 6) (ty := .ptr) (rv := .use (.addr 5)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3 6 (by decide), hL 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 6 m3.next)[5]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l53]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 6 m3.next = L4 at R4 v6 I4
  have g4 : ∀ y, y ≠ 6 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn0 := I2.next
  have v04 : Val m4 (F atMutFn_2 L4 2 3) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v02 (by rw [g4 0 (by decide), g3 0 (by decide)]) (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have v14 : Val m4 (F atMutFn_2 L4 2 3) 1 (m.next + 1) u64 (.int i) :=
    vmv v12 (by rw [g4 1 (by decide), g3 1 (by decide)]) (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have own4 : m4.Own m2.next := Mem.Own.of_block_eq (e4 _ (by omega) (by omega)) own3
  have size4 : (m4.blocks m2.next).size = 16 := by rw [e4 _ (by omega) (by omega)]; exact size3
  -- `storageMut()` into the span.
  have S4 : StrAt m4 pb off s t := StrAt.of_keepsAll h fresh I4.keeps.all
  have owns4 : ∀ hb, Owns m4 pb off hb → hb < m.next := fun hb ow =>
    owns_lt h fresh (by unfold Owns at ow ⊢; rw [← I4.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ow)
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m4 k2 (F atMutFn_2 L4 2 3))
    (spec_sm (.ptr m2.next 0 0) pb off s t) rfl rfl rfl
    (by simp only [Mem.operands, v6.operand, v04.operand, Res.ok_bind, Res.pure_eq]) found_sm
    ⟨I4.fresh, rfl, S4, ⟨m2.next, 0, 16, rfl, by rw [← size4]; exact own4.root, by omega⟩,
      local_disjoint plt (by omega) off, fun hb ow => local_disjoint (owns4 hb ow) (by omega) 0⟩
  cases r5 with
  | trap => exact hp5.elim
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨p, dp, rp5, rn5, -, W5⟩ := hp5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have hW5 := W5.next
  have I5 := inv_away I4 W5 fun _ _ _ e => by cases e; omega
  have v65 : Val m5 (F atMutFn_2 L4 2 4) 6 m3.next .ptr (.ptr m2.next 0 0) :=
    (v6.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v15 : Val m5 (F atMutFn_2 L4 2 4) 1 (m.next + 1) u64 (.int i) :=
    (v14.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have dp0 := dataOf_back h fresh I4 dp
  obtain ⟨b, o, rfl, ownb, fitb, blt, rdb⟩ := dataOf_own h fresh dp0
  -- `live 7`, `span[i]`; returned.
  obtain ⟨m6, k6, R6, v7, I6, -, -⟩ := live_call (P := P) (o := orc) (k := k5) (fn := atMutFn_2) (b := 2) (i := 4)
    (x := 7) (ty := .ptr) (U := .ptr b (o + i) 0) (vs := [.ptr m2.next 0 0, .int i]) I5 rfl
    (by rw [g4 7 (by decide), g3 7 (by decide), hL 7 (by decide)]; exact l0 7 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L4.set 7 m5.next) (b' := 2) (i' := 5) v65 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, (vmv (L' := L4.set 7 m5.next) (b' := 2) (i' := 5) v15
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_si (spec_si (.ptr m2.next 0 0) b o 0 (s.bytes.cap + 1) i)
    (fun m' I' e => by
      have eb : m'.blocks m2.next = m5.blocks m2.next := e _ (by omega) (by omega)
      exact ⟨I'.fresh, rfl, ilt, canRead_of_block_eq eb W5.write.canRead, by rw [read_of_block_eq eb]; exact rp5,
        by rw [Value.shift, read_of_block_eq eb]; exact rn5, (I'.keeps.owned b blt id ownb).1,
        by rw [(I'.keeps.root b _ blt id ownb.root).2.1]; exact fitb⟩)
    (fun _ _ _ hp => post_index (by omega) hp) rfl
  have st7 := step_ret' (P := P) (o := orc) (k := k6) (more := []) (fr := F atMutFn_2 (L4.set 7 m5.next) 2 6) rfl v7.operand
  obtain ⟨KF, freshF, deadF, nextF⟩ := I6.release (fr := F atMutFn_2 (L4.set 7 m5.next) 2 6) rfl
  exact ((((Reach.one st3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl) |>.trans R6 |>.step st7).done
    (r := .ret (some (.ptr b (o + i) 0))) ⟨rfl, rfl⟩
    ⟨t[i]'(by omega), b, o, get_char h.rep (by omega), dp0, rfl,
      by rw [KF.read b _ 0 i8 blt id (by simp)]; exact rdb i (by omega),
      StrAt.of_keepsAll h fresh KF.all, Loads.of_all KF.all freshF nextF deadF⟩


set_option maxHeartbeats 8000000 in
theorem index_correct (P : Program) (found_size : P.find sizeFn_2.name = some sizeFn_2)
    (found_v : P.find viewFn_2.name = some viewFn_2) (found_si : P.find operator__Fn_6.name = some operator__Fn_6)
    (spec_size : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_v : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_si : ∀ r b o tg n i, Triple P operator__Fn_6 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i)) :
    ∀ pb off s t i, Triple P operator__Fn_2 (AtPre pb off s t i) (IndexPost pb off s t i) := by
  intro pb off s t i orc m vs k ⟨⟨fresh, hvs, h⟩, ilt⟩
  subst hvs
  have plt := h.lt fresh
  have acc : operator__Fn_2.accepts [.ptr pb off 0, .int i] = true := by
    simp [Func.accepts, operator__Fn_2, MemTy.admits, TbcCore.IntTy.holds]; omega
  have v0 : Val (m.allocLocals operator__Fn_2.locals [.ptr pb off 0, .int i]).1 (F operator__Fn_2 (List.range' m.next 8) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals operator__Fn_2.locals [.ptr pb off 0, .int i]).1 (F operator__Fn_2 (List.range' m.next 8) 0 0) 1
      (m.next + 1) u64 (.int i) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals operator__Fn_2.locals [.ptr pb off 0, .int i]).1 (List.range' m.next 8) :=
    Inv.enter fresh
  have nextE : (m.allocLocals operator__Fn_2.locals [.ptr pb off 0, .int i]).1.next = m.next + 8 := by rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F operator__Fn_2 (List.range' m.next 8) 0 0)) (IndexPost pb off s t i m _)
  generalize (m.allocLocals operator__Fn_2.locals [.ptr pb off 0, .int i]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 8 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 8 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  refine check_index found_size spec_size fresh h ilt rfl rfl rfl rfl rfl v0 v1 I0 (fun x hx => l0 x (by omega)) (by omega)
    (fun m' tr ka => ⟨tr, ka⟩) ?_
  intro m2 k2 L2 hi I2 v02 v12 hL hn2
  have sz := h.rep.1
  have szc := h.rep.2.1
  -- `live 5`, the span; `live 6`, its address.
  obtain ⟨m3, st3, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := orc) (k := k2) (fn := operator__Fn_2) (b := 2) (i := 0)
    I2 rfl (by rw [hL 5 (by decide)]; exact l0 5 (by decide)) rfl
  generalize hL3 : L2.set 5 m2.next = L3 at st3 I3
  have g3 : ∀ y, y ≠ 5 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have len2 : 5 < L2.length := Nat.lt_of_not_le fun hh => by
    have := l0 5 (by decide); rw [← hL 5 (by decide), List.getElem?_eq_none hh] at this; cases this
  have l53 : L3[5]? = some m2.next := by rw [← hL3]; exact List.getElem?_set_self len2
  obtain ⟨m4, R4, v6, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := operator__Fn_2) (b := 2) (i := 1)
    (x := 6) (ty := .ptr) (rv := .use (.addr 5)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3 6 (by decide), hL 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 6 m3.next)[5]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l53]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 6 m3.next = L4 at R4 v6 I4
  have g4 : ∀ y, y ≠ 6 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn0 := I2.next
  have v04 : Val m4 (F operator__Fn_2 L4 2 3) 0 m.next .ptr (.ptr pb off 0) :=
    vmv v02 (by rw [g4 0 (by decide), g3 0 (by decide)]) (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have v14 : Val m4 (F operator__Fn_2 L4 2 3) 1 (m.next + 1) u64 (.int i) :=
    vmv v12 (by rw [g4 1 (by decide), g3 1 (by decide)]) (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have own4 : m4.Own m2.next := Mem.Own.of_block_eq (e4 _ (by omega) (by omega)) own3
  have size4 : (m4.blocks m2.next).size = 16 := by rw [e4 _ (by omega) (by omega)]; exact size3
  -- `view()` into the `string_view`.
  have S4 : StrAt m4 pb off s t := StrAt.of_keepsAll h fresh I4.keeps.all
  have owns4 : ∀ hb, Owns m4 pb off hb → hb < m.next := fun hb ow =>
    owns_lt h fresh (by unfold Owns at ow ⊢; rw [← I4.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ow)
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m4 k2 (F operator__Fn_2 L4 2 3))
    (spec_v (.ptr m2.next 0 0) pb off s t) rfl rfl rfl
    (by simp only [Mem.operands, v6.operand, v04.operand, Res.ok_bind, Res.pure_eq]) found_v
    ⟨I4.fresh, rfl, S4, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own4.root 0,
      fun _ _ _ e => by cases e; rw [size4]; decide,
      local_disjoint plt (by omega) off, fun hb ow => local_disjoint (owns4 hb ow) (by omega) 0⟩
  cases r5 with
  | trap => exact hp5.elim
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨p, dp, rp5, rn5, -, W5⟩ := hp5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have hW5 := W5.next
  have I5 := inv_away I4 W5 fun _ _ _ e => by cases e; omega
  have v65 : Val m5 (F operator__Fn_2 L4 2 4) 6 m3.next .ptr (.ptr m2.next 0 0) :=
    (v6.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v15 : Val m5 (F operator__Fn_2 L4 2 4) 1 (m.next + 1) u64 (.int i) :=
    (v14.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have dp0 := dataOf_back h fresh I4 dp
  obtain ⟨b, o, rfl, ownb, fitb, blt, rdb⟩ := dataOf_own h fresh dp0
  -- `live 7`, `view[i]`; the `char` it points to, returned.
  obtain ⟨m6, k6, R6, v7, I6, -, -⟩ := live_call (P := P) (o := orc) (k := k5) (fn := operator__Fn_2) (b := 2) (i := 4)
    (x := 7) (ty := .ptr) (U := .ptr b (o + i) 0) (vs := [.ptr m2.next 0 0, .int i]) I5 rfl
    (by rw [g4 7 (by decide), g3 7 (by decide), hL 7 (by decide)]; exact l0 7 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L4.set 7 m5.next) (b' := 2) (i' := 5) v65 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, (vmv (L' := L4.set 7 m5.next) (b' := 2) (i' := 5) v15
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_si (spec_si (.ptr m2.next 0 0) b o 0 s.size i)
    (fun m' I' e => by
      have eb : m'.blocks m2.next = m5.blocks m2.next := e _ (by omega) (by omega)
      exact ⟨I'.fresh, rfl, ilt, canRead_of_block_eq eb W5.write.canRead, by rw [read_of_block_eq eb]; exact rp5,
        by rw [Value.shift, read_of_block_eq eb]; exact rn5, (I'.keeps.owned b blt id ownb).1,
        by rw [(I'.keeps.root b _ blt id ownb.root).2.1]; omega⟩)
    (fun _ _ _ hp => post_index (by omega) hp) rfl
  have own6 : m6.Own b := I6.keeps.owned b blt id ownb
  have st7 := step_ret' (P := P) (o := orc) (k := k6) (more := []) (fr := F operator__Fn_2 (L4.set 7 m5.next) 2 6) rfl
    (op_at v7 own6 (by rw [Nat.add_zero, I6.keeps.read b _ 0 i8 blt id (by simp)]; exact rdb i (by omega)))
  obtain ⟨KF, freshF, deadF, nextF⟩ := I6.release (fr := F operator__Fn_2 (L4.set 7 m5.next) 2 6) rfl
  exact ((((Reach.one st3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl) |>.trans R6 |>.step st7).done
    (r := .ret (some (.int (sbyte t[i])))) ⟨rfl, rfl⟩
    ⟨t[i]'(by omega), get_char h.rep (by omega), rfl, StrAt.of_keepsAll h fresh KF.all,
      Loads.of_all KF.all freshF nextF deadF⟩

/-! ## `viewMut()` and `operator std::string_view()` -/

private theorem post_first {r p : Value} {n c : Nat} {m1 m' : Mem} {res : Outcome} {vs : List Value} (le : c ≤ n)
    (hp : FirstPost r p n c m1 vs res m') :
    res = .ret none ∧ m'.read r .ptr = some p ∧ m'.read (r.shift 8) u64 = some (.int c) ∧ Writes m1 m' r 16 := by
  cases res with
  | ret v =>
    cases v with
    | none => obtain ⟨-, a, b, w⟩ := hp; exact ⟨rfl, a, b, w⟩
    | some _ => exact hp.elim
  | trap => exact absurd hp.1 (by omega)
  | unwind _ => exact hp.elim

set_option maxHeartbeats 8000000 in
theorem viewMut_correct (P : Program) (found_sm : P.find storageMutFn.name = some storageMutFn)
    (found_size : P.find sizeFn_2.name = some sizeFn_2) (found_f : P.find firstFn.name = some firstFn)
    (spec_sm : ∀ r pb off s t, Triple P storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t))
    (spec_size : ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t))
    (spec_f : ∀ r q p n c, Triple P firstFn (FirstPre r q p n c) (FirstPost r p n c)) :
    ∀ r pb off s t, Triple P viewMutFn_2 (StorageMutPre r pb off s t) (ViewOfPost r pb off s t) := by
  intro r pb off s t orc m vs k ⟨fresh, hvs, h, ⟨rb, ro, nr, hr, root, fit⟩, dj, djh⟩
  subst hvs; subst hr
  have rlt : rb < m.next := fresh.lt_of_canRead (root.canRead ro)
  have plt := h.lt fresh
  have sz := h.rep.1
  have szc := h.rep.2.1
  have ap : Apart (.ptr rb ro 0) pb := fun _ _ _ e => by cases e; exact (dj _ _ _ _ _ _ rfl rfl).symm
  have aph : ∀ hb, Owns m pb off hb → Apart (.ptr rb ro 0) hb :=
    fun hb ow _ _ _ e => by cases e; exact (djh hb ow _ _ _ _ _ _ rfl rfl).symm
  have szlt : s.size < 2 ^ 64 := by
    rcases h.repr with ⟨hs, -⟩ | ⟨-, c1, -⟩
    · have := h.rep.2.2.1 hs; simp [TbcDs.Str.inline] at this; omega
    · omega
  have acc : viewMutFn_2.accepts [.ptr rb ro 0, .ptr pb off 0] = true := by
    simp [Func.accepts, viewMutFn_2, MemTy.admits]
  have v0 : Val (m.allocLocals viewMutFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (F viewMutFn_2 (List.range' m.next 5) 0 0) 0 m.next .ptr (.ptr rb ro 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals viewMutFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (F viewMutFn_2 (List.range' m.next 5) 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals viewMutFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1
      (List.range' m.next 5) := Inv.enter fresh
  have nextE : (m.allocLocals viewMutFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1.next = m.next + 5 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F viewMutFn_2 (List.range' m.next 5) 0 0)) (ViewOfPost (.ptr rb ro 0) pb off s t m _)
  generalize (m.allocLocals viewMutFn_2.locals [.ptr rb ro 0, .ptr pb off 0]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 5 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 5 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have hn0 := I0.next
  -- `live 2`, the span; `live 3`, its address.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := viewMutFn_2) (b := 0) (i := 0)
    I0 rfl (l0 2 (by decide)) rfl
  generalize hL1 : L0.set 2 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have len0 : 2 < L0.length := Nat.lt_of_not_le fun hh => by
    have := l0 2 (by decide); rw [List.getElem?_eq_none hh] at this; cases this
  have l21 : L1[2]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self len0
  obtain ⟨m2, R2, v3, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := viewMutFn_2) (b := 0) (i := 1)
    (x := 3) (ty := .ptr) (rv := .use (.addr 2)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 3 (by decide)]; exact l0 3 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 3 m1.next)[2]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l21]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have mv2 : ∀ {y cb ty v}, Val mE (F viewMutFn_2 L0 0 0) y cb ty v → y ≠ 2 → y ≠ 3 → cb < mE.next → cb ≠ m.next + 2 →
      cb ≠ m.next + 3 → Val m2 (F viewMutFn_2 L2 0 3) y cb ty v := fun hv n2' n3' lt c2 c3 =>
    vmv hv (by rw [g2 _ n3', g1 _ n2']) (by rw [e2 _ c3 (by omega), e1 _ c2 (by omega)])
  have v02 := mv2 v0 (by decide) (by decide) (by omega) (by omega) (by omega)
  have v12 := mv2 v1 (by decide) (by decide) (by omega) (by omega) (by omega)
  have own2 : m2.Own mE.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own1
  have size2 : (m2.blocks mE.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  -- `storageMut()` into the span.
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := orc) (s := St m2 k (F viewMutFn_2 L2 0 3))
    (spec_sm (.ptr mE.next 0 0) pb off s t) rfl rfl rfl
    (by simp only [Mem.operands, v3.operand, v12.operand, Res.ok_bind, Res.pure_eq]) found_sm
    ⟨I2.fresh, rfl, StrAt.of_keepsAll h fresh I2.keeps.all, ⟨mE.next, 0, 16, rfl, by rw [← size2]; exact own2.root, by omega⟩,
      local_disjoint plt (by omega) off, fun hb ow => local_disjoint
        (owns_lt h fresh (by unfold Owns at ow ⊢; rw [← I2.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ow))
        (by omega) 0⟩
  cases r3 with
  | trap => exact hp3.elim
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨p, dp, rp3, rn3, -, W3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have hn2 := I2.next
  have hW3 := W3.next
  have I3 := inv_away I2 W3 fun _ _ _ e => by cases e; omega
  have mv3 : ∀ {y cb ty v}, Val m2 (F viewMutFn_2 L2 0 3) y cb ty v → cb < m2.next → cb ≠ mE.next →
      Val m3 (F viewMutFn_2 L2 0 4) y cb ty v := fun hv lt ne =>
    (hv.of_keeps W3.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v03 := mv3 v02 (by omega) (by omega)
  have v13 := mv3 v12 (by omega) (by omega)
  have v33 := mv3 v3 (by omega) (by omega)
  have dp0 := dataOf_back h fresh I2 dp
  obtain ⟨b, o, rfl, ownb, fitb, blt, -⟩ := dataOf_own h fresh dp0
  -- `live 4`, `size()`.
  obtain ⟨m4, k4, R4, v4, I4, KO4, lt4⟩ := live_call (P := P) (o := orc) (k := k3) (fn := viewMutFn_2) (b := 0) (i := 4)
    (x := 4) (ty := u64) (U := .int s.size) (vs := [.ptr pb off 0]) I3 rfl
    (by rw [g2 4 (by decide), g1 4 (by decide)]; exact l0 4 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L2.set 4 m3.next) (b' := 0) (i' := 5) v13 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_size (spec_size pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, StrAt.of_keepsAll h fresh I'.keeps.all⟩)
    (fun _ _ _ hp => post_size hp) (holds64 szlt)
  generalize hL4 : L2.set 4 m3.next = L4 at R4 v4 I4
  have g4 : ∀ y, y ≠ 4 → L4[y]? = L2[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have v04 := vmvO (L' := L4) (b' := 0) (i' := 6) v03 (g4 0 (by decide)) KO4 (by omega) (by omega)
  have v34 := vmvO (L' := L4) (b' := 0) (i' := 6) v33 (g4 3 (by decide)) KO4 (by omega) (by omega)
  -- `first(size())` into the result.
  have rt4 : m4.Root rb nr := I4.keeps.root rb nr rlt id root
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m4 k4 (F viewMutFn_2 L4 0 6))
    (spec_f (.ptr rb ro 0) (.ptr mE.next 0 0) (.ptr b o 0) (s.bytes.cap + 1) s.size) rfl rfl rfl
    (by simp only [Mem.operands, v04.operand, v34.operand, v4.operand, Res.ok_bind, Res.pure_eq]) found_f
    ⟨I4.fresh, rfl, szlt, KO4.can _ 0 0 (by omega) (by omega) (by simp) W3.write.canRead,
      by rw [KO4.read _ 0 0 .ptr (by omega) (by omega) (by simp)]; exact rp3,
      by rw [Value.shift, KO4.read _ _ 0 u64 (by omega) (by omega) (by simp)]; exact rn3,
      ⟨rb, ro, nr, rfl, rt4, fit⟩, Or.inr ((I4.keeps.owned b blt id ownb).root.canRead o)⟩
  obtain ⟨rfl, rp5, rn5, W5⟩ := post_first (by omega) hp5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have st6 := step_ret_none' (P := P) (o := orc) (k := k5) (m := m5) (more := []) (fr := F viewMutFn_2 L4 0 7) rfl
  obtain ⟨Wf, rdf⟩ := fin_write (fr := F viewMutFn_2 L4 0 7) I4 W5 rlt
  have R6 := (((((Reach.one st1).trans R2).trans ⟨n3, hs3⟩).step (step_resume rfl)).trans R4 |>.trans ⟨n5, hs5⟩
    |>.step (step_resume rfl)).step st6
  refine R6.done (r := .ret none) ⟨rfl, rfl⟩ ⟨.ptr b o 0, dp0, ?_, ?_, StrAt.of_keeps h fresh Wf.keeps ap aph, Wf⟩
  · rw [rdf]; exact rp5
  · rw [Mem.read_shift, rdf]; exact rn5

/-- `operator std::string_view()` is `view()`. -/
theorem toView_correct (P : Program) (found_v : P.find viewFn_2.name = some viewFn_2)
    (spec_v : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t)) :
    ∀ r pb off s t, Triple P operator_basic_string_viewFn (ViewOfPre r pb off s t) (ViewOfPost r pb off s t) := by
  intro r pb off s t orc m vs k ⟨fresh, hvs, h, w, fits, dj, djh⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have acc : operator_basic_string_viewFn.accepts [.ptr rb ro rt, .ptr pb off 0] = true := by
    simp [Func.accepts, operator_basic_string_viewFn, MemTy.admits]
  have v0 : Val (m.allocLocals operator_basic_string_viewFn.locals [.ptr rb ro rt, .ptr pb off 0]).1
      (F operator_basic_string_viewFn (List.range' m.next 2) 0 0) 0 m.next .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val (m.allocLocals operator_basic_string_viewFn.locals [.ptr rb ro rt, .ptr pb off 0]).1
      (F operator_basic_string_viewFn (List.range' m.next 2) 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals operator_basic_string_viewFn.locals [.ptr rb ro rt, .ptr pb off 0]).1
      (List.range' m.next 2) := Inv.enter fresh
  have lowE : ∀ b, b < m.next →
      (m.allocLocals operator_basic_string_viewFn.locals [.ptr rb ro rt, .ptr pb off 0]).1.blocks b = m.blocks b :=
    fun b lt => enter_low lt
  rw [enter_call k acc]
  change Fin P orc (St _ k (F operator_basic_string_viewFn (List.range' m.next 2) 0 0))
    (ViewOfPost (.ptr rb ro rt) pb off s t m _)
  generalize (m.allocLocals operator_basic_string_viewFn.locals [.ptr rb ro rt, .ptr pb off 0]).1 = mE at v0 v1 I0 lowE ⊢
  generalize List.range' m.next 2 = L0 at v0 v1 I0 ⊢
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := St mE k (F operator_basic_string_viewFn L0 0 0))
    (spec_v (.ptr rb ro rt) pb off s t) rfl rfl rfl
    (by simp only [Mem.operands, v0.operand, v1.operand, Res.ok_bind, Res.pure_eq]) found_v
    ⟨I0.fresh, rfl, StrAt.of_keepsAll h fresh I0.keeps.all, canWrite_of_block_eq (lowE rb rlt) w,
      fun _ _ _ e => by cases e; rw [lowE rb rlt]; exact fits _ _ _ rfl, dj,
      fun hb ow => djh hb (by unfold Owns at ow ⊢; rw [← I0.keeps.read pb _ 0 .ptr (h.lt fresh) id (by simp)]; exact ow)⟩
  cases r1 with
  | trap => exact hp1.elim
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨p, dp, rp1, rn1, -, W1⟩ := hp1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have st2 := step_ret_none' (P := P) (o := orc) (k := k1) (m := m1) (more := [])
    (fr := F operator_basic_string_viewFn L0 0 1) rfl
  obtain ⟨Wf, rdf⟩ := fin_write (fr := F operator_basic_string_viewFn L0 0 1) I0 W1 rlt
  have ap : Apart (.ptr rb ro rt) pb := fun _ _ _ e => by cases e; exact (dj _ _ _ _ _ _ rfl rfl).symm
  have aph : ∀ hb, Owns m pb off hb → Apart (.ptr rb ro rt) hb :=
    fun hb ow _ _ _ e => by cases e; exact (djh hb ow _ _ _ _ _ _ rfl rfl).symm
  have R2 := (Reach.step (Reach.step (P := P) (o := orc) ⟨n1, hs1⟩ (step_resume rfl)) st2)
  refine R2.done (r := .ret none) ⟨rfl, rfl⟩ ⟨p, dataOf_back h fresh I0 dp, ?_, ?_, StrAt.of_keeps h fresh Wf.keeps ap aph, Wf⟩
  · rw [rdf]; exact rp1
  · rw [Mem.read_shift, rdf]; exact rn1

/-! ## `moveBytes(storage, move)` -/

/-- Block `b`, reached only through its root in `m`, is so in `m'`, as large, and reads as it did. -/
private def Same (m m' : Mem) (b : Nat) : Prop :=
  m.Own b → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size ∧
    ∀ off ty, m'.read (.ptr b off 0) ty = m.read (.ptr b off 0) ty

private theorem Same.of_eq {m m' : Mem} {b : Nat} (e : m'.blocks b = m.blocks b) : Same m m' b := fun o =>
  ⟨Mem.Own.of_block_eq e o, by rw [e], fun off ty => read_of_block_eq e off 0 ty⟩

private theorem Same.of_keeps {N : Nat} {m m' : Mem} {p : Value} {n b : Nat} (k : Keeps N m m' p n) (lt : b < N)
    (ap : Apart p b) : Same m m' b := fun o =>
  ⟨k.own b lt o, (k.root b _ lt o.root).2.1, fun off ty => k.read b off 0 ty lt fun _ _ _ e => Or.inl (ap _ _ _ e)⟩

private theorem Same.of_ko {N : Nat} {m m' : Mem} {own : Nat → Prop} {b : Nat} (k : KeepsOut N m m' [] own) (lt : b < N)
    (no : ¬own b) : Same m m' b := fun o =>
  ⟨k.owned b lt no o, (k.root b _ lt no o.root).2.1, fun off ty => k.read b off 0 ty lt no (by simp)⟩

private theorem Same.trans {m m' m'' : Mem} {b : Nat} (h : Same m m' b) (h' : Same m' m'' b) : Same m m'' b := fun o =>
  let ⟨o', s', r'⟩ := h o
  let ⟨o'', s'', r''⟩ := h' o'
  ⟨o'', s''.trans s', fun off ty => (r'' off ty).trans (r' off ty)⟩

private theorem Val.same {m m' : Mem} {fn : Func} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F fn L b i) y c ty v) (hL : L'[y]? = L[y]?) (s : Same m m' c) : Val m' (F fn L' b' i') y c ty v := by
  obtain ⟨o', s', r'⟩ := s h.own
  exact ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, o', s'.trans h.size⟩, by rw [r']; exact h.read⟩

private theorem size_store {m m' : Mem} {q : Value} {ty : MemTy} {v : Value} (h : m.store q ty v = .ok m') (b : Nat) :
    (m'.blocks b).size = (m.blocks b).size := by
  obtain ⟨b1, off, t, a, -, same, -, -, rfl⟩ := store_ok h
  by_cases e : b = b1
  · subst e; simp [← same.2.1]
  · rw [Mem.set_other _ _ e]

/-- A store into a local object, from the frame's blocks on, keeps the frame's invariant. -/
private theorem inv_store {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m m' : Mem} {L : List Nat} {bo off : Nat}
    {ty : MemTy} {v : Value} (I : Inv rs own m0 m L) (hs : m.store (.ptr bo off 0) ty v = .ok m')
    (oth : ∀ c, c ≠ bo → m'.blocks c = m.blocks c) (hb : m0.next ≤ bo) : Inv rs own m0 m' L :=
  I.local_ (fun c lt => oth c (by omega)) (I.fresh.store hs) (alive_store hs) (by rw [store_next hs]; exact Nat.le_refl _)

private theorem post_ss {r : Value} {b po : Nat} {tg : Tag} {n o : Nat} {m1 m' : Mem} {res : Outcome} {vs : List Value}
    (le : o ≤ n) (hp : SubspanPost r b po tg n o 18446744073709551615 m1 vs res m') :
    res = .ret none ∧ m'.read r .ptr = some (.ptr b (po + o) tg) ∧ m'.read (r.shift 8) u64 = some (.int (n - o : Nat)) ∧
      Writes m1 m' r 16 := by
  cases res with
  | ret v =>
    cases v with
    | none =>
      obtain ⟨-, -, a, e, w⟩ := hp
      exact ⟨rfl, a, by rw [e]; simp, w⟩
    | some _ => exact hp.elim
  | trap =>
    obtain ⟨h, -⟩ := hp
    rcases h with h | ⟨h, -⟩
    · omega
    · exact absurd (by decide) h
  | unwind _ => exact hp.elim

set_option maxHeartbeats 16000000 in
theorem moveBytes_correct (P : Program) (nm : P.find "memmove" = none)
    (found_ss : P.find subspanFn_2.name = some subspanFn_2) (found_f : P.find firstFn.name = some firstFn)
    (found_d : P.find dataFn_6.name = some dataFn_6)
    (spec_ss : ∀ r q b po tg n o c, Triple P subspanFn_2 (SubspanPre r q b po tg n o c) (SubspanPost r b po tg n o c))
    (spec_f : ∀ r q p n c, Triple P firstFn (FirstPre r q p n c) (FirstPost r p n c))
    (spec_d : ∀ r p n, Triple P dataFn_6 (ViewPre r p n) (ViewDataPost p)) :
    ∀ b o n fr to c, Triple P moveBytesFn (MovePre b o n fr to c) (MovePost b o fr to c) := by
  intro b o n fr to c orc m vs k ⟨fresh, hvs, nlt, ownb, fitb, hfr, hto⟩
  subst hvs
  have blt := own_lt ownb fresh
  have acc : moveBytesFn.accepts [.ptr b o 0, .int n, .int fr, .int to, .int c] = true := by
    simp [Func.accepts, moveBytesFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  have v0 : Val (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1
      (F moveBytesFn (List.range' m.next 21) 0 0) 0 m.next .ptr (.ptr b o 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1
      (F moveBytesFn (List.range' m.next 21) 0 0) 1 (m.next + 1) u64 (.int n) := enter_param rfl rfl
  have v2 : Val (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1
      (F moveBytesFn (List.range' m.next 21) 0 0) 2 (m.next + 2) u64 (.int fr) := enter_param rfl rfl
  have v3 : Val (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1
      (F moveBytesFn (List.range' m.next 21) 0 0) 3 (m.next + 3) u64 (.int to) := enter_param rfl rfl
  have v4 : Val (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1
      (F moveBytesFn (List.range' m.next 21) 0 0) 4 (m.next + 4) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1
      (List.range' m.next 21) := Inv.enter fresh
  have nextE : (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1.next = m.next + 21 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F moveBytesFn (List.range' m.next 21) 0 0)) (MovePost b o fr to c m _)
  generalize (m.allocLocals moveBytesFn.locals [.ptr b o 0, .int n, .int fr, .int to, .int c]).1 = mE
    at v0 v1 v2 v3 v4 I0 nextE ⊢
  generalize hL0 : List.range' m.next 21 = L0 at v0 v1 v2 v3 v4 I0 ⊢
  have l0 : ∀ x, x < 21 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  have len0 : 20 < L0.length := Nat.lt_of_not_le fun hh => by
    have := l0 20 (by decide); rw [List.getElem?_eq_none hh] at this; cases this
  have hn0 := I0.next
  -- `live 5`, the storage span; `live 6`, its address; its two fields.
  obtain ⟨m1, st1, own5, size5, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 0) (i := 0)
    I0 rfl (l0 5 (by decide)) rfl
  generalize hL1 : L0.set 5 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 5 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l51 : L1[5]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self (by omega)
  obtain ⟨m2, R2, v6, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 0) (i := 1)
    (x := 6) (ty := .ptr) (rv := .use (.addr 5)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 6 m1.next)[5]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l51]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 6 m1.next = L2 at R2 v6 I2
  have g2 : ∀ y, y ≠ 6 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have s02 : ∀ c, c ≠ m.next + 5 → c ≠ m.next + 6 → c < mE.next → Same mE m2 c := fun c c5 c6 lt =>
    Same.of_eq (by rw [e2 _ c6 (by omega), e1 _ c5 (by omega)])
  have g02 : ∀ y, y ≠ 5 → y ≠ 6 → L2[y]? = L0[y]? := fun y n5 n6 => by rw [g2 _ n6, g1 _ n5]
  have v02 := Val.same (b' := 0) (i' := 3) v0 (g02 0 (by decide) (by decide)) (s02 _ (by omega) (by omega) (by omega))
  have v12 := Val.same (b' := 0) (i' := 3) v1 (g02 1 (by decide) (by decide)) (s02 _ (by omega) (by omega) (by omega))
  have own52 : m2.Own mE.next := Mem.Own.of_block_eq (e2 _ (by omega) (by omega)) own5
  have size52 : (m2.blocks mE.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size5
  obtain ⟨m3, st3, hs3, rd3, own53, oth3⟩ := assign_at (P := P) (o := orc) (k := k) (fn := moveBytesFn) (L := L2) (b := 0)
    (i := 3) (r := 6) (off := 0) (ty := .ptr) (rv := .use (.copy (.var 0))) (v := .ptr b o 0) rfl v6 own52
    (by rw [size52]; decide) (rvalue_use v02.operand) rfl
  have I3 := inv_store I2 hs3 oth3 (by omega)
  have v63 : Val m3 (F moveBytesFn L2 0 4) 6 m1.next .ptr (.ptr mE.next 0 0) := vmv v6 rfl (oth3 _ (by omega))
  have v13 : Val m3 (F moveBytesFn L2 0 4) 1 (m.next + 1) u64 (.int n) := vmv v12 rfl (oth3 _ (by omega))
  have size53 : (m3.blocks mE.next).size = 16 := by rw [size_store hs3]; exact size52
  obtain ⟨m4, st4, hs4, rd4, own54, oth4⟩ := assign_at (P := P) (o := orc) (k := k) (fn := moveBytesFn) (L := L2) (b := 0)
    (i := 4) (r := 6) (off := 8) (ty := u64) (rv := .use (.copy (.var 1))) (v := .int n) rfl v63 own53
    (by rw [size53]; decide) (rvalue_use v13.operand) (holds64 nlt)
  have I4 := inv_store I3 hs4 oth4 (by omega)
  have size54 : (m4.blocks mE.next).size = 16 := by rw [size_store hs4]; exact size53
  have rd5a : m4.read (.ptr mE.next 0 0) .ptr = some (.ptr b o 0) := by
    rw [read_store_disjoint hs4 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd3
  have rd5b : m4.read (.ptr mE.next 8 0) u64 = some (.int n) := rd4
  have s24 : ∀ c, c ≠ mE.next → Same m2 m4 c := fun c ne => Same.of_eq (by rw [oth4 _ ne, oth3 _ ne])
  have hn2 := I2.next
  have v24 := Val.same (b' := 0) (i' := 5) v2 (g02 2 (by decide) (by decide))
    ((s02 _ (by omega) (by omega) (by omega)).trans (s24 _ (by omega)))
  have v34 := Val.same (b' := 0) (i' := 5) v3 (g02 3 (by decide) (by decide))
    ((s02 _ (by omega) (by omega) (by omega)).trans (s24 _ (by omega)))
  have v44 := Val.same (b' := 0) (i' := 5) v4 (g02 4 (by decide) (by decide))
    ((s02 _ (by omega) (by omega) (by omega)).trans (s24 _ (by omega)))
  have v64 := Val.same (b' := 0) (i' := 5) v6 rfl (s24 _ (by omega))
  have hn4 : m4.next = m2.next := by rw [store_next hs4, store_next hs3]
  -- `live 7`, the `Move`; `live 8`, its address; its three fields.
  obtain ⟨m5, st5, own7, size7, I5, n5, e5⟩ := live_obj (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 0) (i := 5)
    I4 rfl (by rw [g2 7 (by decide), g1 7 (by decide)]; exact l0 7 (by decide)) rfl
  generalize hL5 : L2.set 7 m4.next = L5 at st5 I5
  have g5 : ∀ y, y ≠ 7 → L5[y]? = L2[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have l75 : L5[7]? = some m4.next := by rw [← hL5]; exact List.getElem?_set_self (by rw [← hL2, ← hL1]; simp; omega)
  obtain ⟨m6, R6, v8, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 0) (i := 6)
    (x := 8) (ty := .ptr) (rv := .use (.addr 7)) (v := .ptr m4.next 0 0) I5 rfl
    (by rw [g5 8 (by decide), g2 8 (by decide), g1 8 (by decide)]; exact l0 8 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L5.set 8 m5.next)[7]? = some m4.next := by rw [List.getElem?_set_ne (by decide), l75]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL6 : L5.set 8 m5.next = L6 at R6 v8 I6
  have g6 : ∀ y, y ≠ 8 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have s46 : ∀ c, c ≠ m.next + 7 → c ≠ m.next + 8 → c < m4.next → Same m4 m6 c := fun c c7 c8 lt =>
    Same.of_eq (by rw [e6 _ c8 (by omega), e5 _ c7 (by omega)])
  have g46 : ∀ y, y ≠ 7 → y ≠ 8 → L6[y]? = L2[y]? := fun y n7 n8 => by rw [g6 _ n8, g5 _ n7]
  have v26 := Val.same (b' := 0) (i' := 8) v24 (g46 2 (by decide) (by decide)) (s46 _ (by omega) (by omega) (by omega))
  have v36 := Val.same (b' := 0) (i' := 8) v34 (g46 3 (by decide) (by decide)) (s46 _ (by omega) (by omega) (by omega))
  have v46 := Val.same (b' := 0) (i' := 8) v44 (g46 4 (by decide) (by decide)) (s46 _ (by omega) (by omega) (by omega))
  have v66 := Val.same (b' := 0) (i' := 8) v64 (g46 6 (by decide) (by decide)) (s46 _ (by omega) (by omega) (by omega))
  have own76 : m6.Own m4.next := Mem.Own.of_block_eq (e6 _ (by omega) (by omega)) own7
  have size76 : (m6.blocks m4.next).size = 24 := by rw [e6 _ (by omega) (by omega)]; exact size7
  obtain ⟨m7, st7, hs7, rd7, own77, oth7⟩ := assign_at (P := P) (o := orc) (k := k) (fn := moveBytesFn) (L := L6) (b := 0)
    (i := 8) (r := 8) (off := 0) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int fr) rfl v8 own76
    (by rw [size76]; decide) (rvalue_use v26.operand) (holds64 (by omega))
  have I7 := inv_store I6 hs7 oth7 (by omega)
  obtain ⟨m8, st8, hs8, rd8, own78, oth8⟩ := assign_at (P := P) (o := orc) (k := k) (fn := moveBytesFn) (L := L6) (b := 0)
    (i := 9) (r := 8) (off := 8) (ty := u64) (rv := .use (.copy (.var 3))) (v := .int to) rfl
    (vmv v8 rfl (oth7 _ (by omega))) own77 (by rw [size_store hs7, size76]; decide)
    (rvalue_use (vmv v36 rfl (oth7 _ (by omega))).operand) (holds64 (by omega))
  have I8 := inv_store I7 hs8 oth8 (by omega)
  obtain ⟨m9, st9, hs9, rd9, own79, oth9⟩ := assign_at (P := P) (o := orc) (k := k) (fn := moveBytesFn) (L := L6) (b := 0)
    (i := 10) (r := 8) (off := 16) (ty := u64) (rv := .use (.copy (.var 4))) (v := .int c) rfl
    (vmv (vmv (b' := 0) (i' := 9) v8 rfl (oth7 _ (by omega))) rfl (oth8 _ (by omega))) own78
    (by rw [size_store hs8, size_store hs7, size76]; decide)
    (rvalue_use (vmv (vmv (b' := 0) (i' := 9) v46 rfl (oth7 _ (by omega))) rfl (oth8 _ (by omega))).operand) (holds64 (by omega))
  have I9 := inv_store I8 hs9 oth9 (by omega)
  have rdM0 : m9.read (.ptr m4.next 0 0) u64 = some (.int fr) := by
    rw [read_store_disjoint hs9 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width]),
      read_store_disjoint hs8 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd7
  have rdM8 : m9.read (.ptr m4.next 8 0) u64 = some (.int to) := by
    rw [read_store_disjoint hs9 (fun _ _ _ _ _ h1 h2 => by cases h1; cases h2; simp [MemTy.width])]; exact rd8
  have rdM16 : m9.read (.ptr m4.next 16 0) u64 = some (.int c) := rd9
  have s69 : ∀ c, c ≠ m4.next → Same m6 m9 c := fun c ne => Same.of_eq (by rw [oth9 _ ne, oth8 _ ne, oth7 _ ne])
  have hn9 : m9.next = m6.next := by rw [store_next hs9, store_next hs8, store_next hs7]
  -- `live 9`, `0`; `live 10`, `count != 0`.
  obtain ⟨m10, R10, v9, I10, n10, e10⟩ := live_assign (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 0) (i := 11)
    (x := 9) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I9 rfl
    (by rw [g6 9 (by decide), g5 9 (by decide), g2 9 (by decide), g1 9 (by decide)]; exact l0 9 (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  generalize hL10 : L6.set 9 m9.next = L10 at R10 v9 I10
  have g10 : ∀ y, y ≠ 9 → L10[y]? = L6[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have v810 := Val.same (b' := 0) (i' := 13) v8 (g10 8 (by decide))
    ((s69 _ (by omega)).trans (Same.of_eq (e10 _ (by omega) (by omega))))
  have own710 : m10.Own m4.next := Mem.Own.of_block_eq (e10 _ (by omega) (by omega)) own79
  obtain ⟨m11, R11, v10, I11, n11, e11⟩ := live_assign (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 0) (i := 13)
    (x := 10) (ty := bool) (rv := .binop .ne ⟨64, false⟩ (.copy (.«at» 8 16 u64)) (.copy (.var 9)))
    (v := .int (if c = 0 then 0 else 1)) I10 rfl
    (by rw [g10 10 (by decide), g6 10 (by decide), g5 10 (by decide), g2 10 (by decide), g1 10 (by decide)]
        exact l0 10 (by decide)) rfl rfl
    (fun m' e => rvalue_binop'
      (int_of_operand (op_at (vmv (L' := L10.set 10 m10.next) (b' := 0) (i' := 14) v810 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))) (Mem.Own.of_block_eq (e _ (by omega) (by omega)) own710)
        (by rw [read_of_block_eq (e _ (by omega) (by omega)), read_of_block_eq (e10 _ (by omega) (by omega))]; exact rdM16)))
      (vmv (L' := L10.set 10 m10.next) (b' := 0) (i' := 14) v9 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.ne_eval (b := 0) (by omega) (by decide))) (by split <;> rfl)
  generalize hL11 : L10.set 10 m10.next = L11 at R11 v10 I11
  have g11 : ∀ y, y ≠ 10 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have R11' := (((((((((Reach.one st1).trans R2).step st3).step st4).step st5).trans R6).step st7).step st8).step st9).trans
    R10 |>.trans R11
  -- What block 1 starts from: the two objects and their addresses.
  have s911 : ∀ c, c ≠ m.next + 9 → c ≠ m.next + 10 → c < m9.next → Same m9 m11 c := fun c c9 c10 lt =>
    Same.of_eq (by rw [e11 _ c10 (by omega), e10 _ c9 (by omega)])
  have g611 : ∀ y, y ≠ 9 → y ≠ 10 → L11[y]? = L6[y]? := fun y n9 n10 => by rw [g11 _ n10, g10 _ n9]
  have v611 := Val.same (b' := 1) (i' := 0) v66 (g611 6 (by decide) (by decide))
    ((s69 _ (by omega)).trans (s911 _ (by omega) (by omega) (by omega)))
  have v811 := Val.same (b' := 1) (i' := 0) v8 (g611 8 (by decide) (by decide))
    ((s69 _ (by omega)).trans (s911 _ (by omega) (by omega) (by omega)))
  have S5 : Same m4 m11 mE.next := ((s46 _ (by omega) (by omega) (by omega)).trans (s69 _ (by omega))).trans
    (s911 _ (by omega) (by omega) (by omega))
  have S7 : Same m9 m11 m4.next := s911 _ (by omega) (by omega) (by omega)
  obtain ⟨own5', size5', rd5'⟩ := S5 own54
  obtain ⟨own7', size7', rd7'⟩ := S7 own79
  have hn11 := I11.next
  have stB : P.step orc (St m11 k (F moveBytesFn L11 0 15)) =
      St m11 k (F moveBytesFn L11 (if c = 0 then 2 else 1) 0) := by
    rw [step_branch' rfl v10.int]; split <;> simp_all
  by_cases hc0 : c = 0
  · -- Nothing to move.
    simp only [hc0, ↓reduceIte] at stB
    have stR := step_ret_none' (P := P) (o := orc) (k := k) (m := m11) (more := []) (fr := F moveBytesFn L11 2 0) rfl
    obtain ⟨KF, freshF, deadF, nextF⟩ := I11.release (fr := F moveBytesFn L11 2 0) rfl
    exact ((R11'.step stB).step stR).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨fun j ty h => absurd h (by have := ty.width_pos; omega), KF.weaken (by simp) (by simp), KF.owned b blt id ownb,
        freshF, deadF, nextF⟩
  simp only [hc0, ↓reduceIte] at stB
  have hcpos : 0 < c := Nat.pos_of_ne_zero hc0
  have lx : ∀ x, 11 ≤ x → x < 21 → L11[x]? = some (m.next + x) := fun x h1 h2 => by
    rw [g611 x (by omega) (by omega), g46 x (by omega) (by omega), g02 x (by omega) (by omega)]; exact l0 x h2
  have ownbI : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m m' L' →
      (∀ r ∈ rs, Outside r.1 r.2 b 0 i8) → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size := fun I' _ =>
    ⟨I'.keeps.owned b blt id ownb, (I'.keeps.root b _ blt id ownb.root).2.1⟩
  -- `live 11`, `live 12`, `live 13`, `live 14`: two spans and their addresses.
  obtain ⟨m12, st12, own11, size11, I12, n12, e12⟩ := live_obj (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 1)
    (i := 0) I11 rfl (lx 11 (by decide) (by decide)) rfl
  generalize hL12 : L11.set 11 m11.next = L12 at st12 I12
  have g12 : ∀ y, y ≠ 11 → L12[y]? = L11[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  have l1112 : L12[11]? = some m11.next := by
    rw [← hL12]; exact List.getElem?_set_self (by rw [← hL11, ← hL10, ← hL6, ← hL5, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m13, R13, v12, I13, n13, e13⟩ := live_assign (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 1) (i := 1)
    (x := 12) (ty := .ptr) (rv := .use (.addr 11)) (v := .ptr m11.next 0 0) I12 rfl
    (by rw [g12 12 (by decide)]; exact lx 12 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L12.set 12 m12.next)[11]? = some m11.next := by rw [List.getElem?_set_ne (by decide), l1112]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL13 : L12.set 12 m12.next = L13 at R13 v12 I13
  have g13 : ∀ y, y ≠ 12 → L13[y]? = L12[y]? := fun y ne => by rw [← hL13, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m14, st14, own13, size13, I14, n14, e14⟩ := live_obj (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 1)
    (i := 3) I13 rfl (by rw [g13 13 (by decide), g12 13 (by decide)]; exact lx 13 (by decide) (by decide)) rfl
  generalize hL14 : L13.set 13 m13.next = L14 at st14 I14
  have g14 : ∀ y, y ≠ 13 → L14[y]? = L13[y]? := fun y ne => by rw [← hL14, List.getElem?_set_ne (Ne.symm ne)]
  have l1314 : L14[13]? = some m13.next := by
    rw [← hL14]; exact List.getElem?_set_self (by
      rw [← hL13, ← hL12, ← hL11, ← hL10, ← hL6, ← hL5, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m15, R15, v14, I15, n15, e15⟩ := live_assign (P := P) (o := orc) (k := k) (fn := moveBytesFn) (b := 1) (i := 4)
    (x := 14) (ty := .ptr) (rv := .use (.addr 13)) (v := .ptr m13.next 0 0) I14 rfl
    (by rw [g14 14 (by decide), g13 14 (by decide), g12 14 (by decide)]; exact lx 14 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L14.set 14 m14.next)[13]? = some m13.next := by rw [List.getElem?_set_ne (by decide), l1314]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL15 : L14.set 14 m14.next = L15 at R15 v14 I15
  have g15 : ∀ y, y ≠ 14 → L15[y]? = L14[y]? := fun y ne => by rw [← hL15, List.getElem?_set_ne (Ne.symm ne)]
  have g1115 : ∀ y, y < 11 → L15[y]? = L11[y]? := fun y h => by
    rw [g15 _ (by omega), g14 _ (by omega), g13 _ (by omega), g12 _ (by omega)]
  have s1115 : ∀ c', c' < m11.next → m.next + 21 ≤ c' → Same m11 m15 c' := fun c' lt le =>
    Same.of_eq (by rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega), e13 _ (by omega) (by omega),
      e12 _ (by omega) (by omega)])
  have hn5 := I5.next
  have v615 := Val.same (b' := 1) (i' := 6) v611 (g1115 6 (by decide)) (s1115 _ (by omega) (by omega))
  have v815 := Val.same (b' := 1) (i' := 6) v811 (g1115 8 (by decide)) (s1115 _ (by omega) (by omega))
  have v1215 := Val.same (b' := 1) (i' := 6) v12 (by rw [g15 _ (by decide), g14 _ (by decide)])
    (Same.of_eq (by rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega)]))
  obtain ⟨own515, -, rd515⟩ := s1115 mE.next (by omega) (by omega) own5'
  obtain ⟨own715, -, rd715⟩ := s1115 m4.next (by omega) (by omega) own7'
  have own1315 : m15.Own m13.next := Mem.Own.of_block_eq (e15 _ (by omega) (by omega)) own13
  have size1315 : (m15.blocks m13.next).size = 16 := by rw [e15 _ (by omega) (by omega)]; exact size13
  have own1115 : m15.Own m11.next := Mem.Own.of_block_eq (by rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega),
    e13 _ (by omega) (by omega)]) own11
  have size1115 : (m15.blocks m11.next).size = 16 := by
    rw [e15 _ (by omega) (by omega), e14 _ (by omega) (by omega), e13 _ (by omega) (by omega)]; exact size11
  have hn15 : m15.next = m11.next + 4 := by omega
  -- `storage.subspan(move.to)` into the span at 13.
  have I15b := ownbI I15 (by simp)
  obtain ⟨n16, r16, m16, hp16, ha16⟩ := call_rule (o := orc) (s := St m15 k (F moveBytesFn L15 1 6))
    (spec_ss (.ptr m13.next 0 0) (.ptr mE.next 0 0) b o 0 n to 18446744073709551615) rfl rfl rfl
    (by simp only [Mem.operands, v14.operand, v615.operand,
          op_at v815 own715 (by rw [Nat.zero_add, rd715, rd7']; exact rdM8), operand_const, Res.ok_bind, Res.pure_eq]; rfl)
    found_ss
    ⟨I15.fresh, rfl, by omega, by decide, own515.root.canRead 0, by rw [rd515, rd5' 0 .ptr]; exact rd5a,
      by rw [Value.shift, rd515, rd5' _ u64]; exact rd5b, ⟨_, I15b.1.root, by rw [I15b.2]; exact fitb⟩,
      ⟨m13.next, 0, 16, rfl, by rw [← size1315]; exact own1315.root, by omega⟩⟩
  obtain ⟨rfl, rp16, rn16, W16⟩ := post_ss (by omega) hp16
  obtain ⟨k16, hs16⟩ := ha16.ret_ex
  have hW16 := W16.next
  have hn15' := I15.next
  have I16 := inv_away I15 W16 fun _ _ _ e => by cases e; omega
  have s16 : ∀ c', c' < m15.next → c' ≠ m13.next → Same m15 m16 c' := fun c' lt ne =>
    Same.of_keeps W16.keeps lt fun _ _ _ e => by cases e; exact ne
  have v1216 := Val.same (b' := 1) (i' := 7) v1215 rfl (s16 _ (by omega) (by omega))
  have v1416 := Val.same (b' := 1) (i' := 7) v14 rfl (s16 _ (by omega) (by omega))
  have v816 := Val.same (b' := 1) (i' := 7) v815 rfl (s16 _ (by omega) (by omega))
  obtain ⟨own716, -, rd716⟩ := s16 m4.next (by omega) (by omega) own715
  obtain ⟨own1116, size1116, -⟩ := s16 m11.next (by omega) (by omega) own1115
  have rdc16 : m16.read (.ptr m4.next (0 + 16) 0) u64 = some (.int c) := by rw [Nat.zero_add, rd716, rd715, rd7']; exact rdM16
  -- `.first(move.count)` into the span at 11.
  obtain ⟨n17, r17, m17, hp17, ha17⟩ := call_rule (o := orc) (s := St m16 k16 (F moveBytesFn L15 1 7))
    (spec_f (.ptr m11.next 0 0) (.ptr m13.next 0 0) (.ptr b (o + to) 0) (n - to) c) rfl rfl rfl
    (by simp only [Mem.operands, v1216.operand, v1416.operand, op_at v816 own716 rdc16, Res.ok_bind, Res.pure_eq])
    found_f
    ⟨I16.fresh, rfl, by omega, W16.write.canRead, rp16, rn16,
      ⟨m11.next, 0, 16, rfl, by rw [← size1115, ← size1116]; exact own1116.root, by omega⟩,
      Or.inr ((ownbI I16 (by simp)).1.root.canRead (o + to))⟩
  obtain ⟨rfl, rp17, rn17, W17⟩ := post_first (by omega) hp17
  obtain ⟨k17, hs17⟩ := ha17.ret_ex
  have hW17 := W17.next
  have I17 := inv_away I16 W17 fun _ _ _ e => by cases e; omega
  have s17 : ∀ c', c' < m16.next → c' ≠ m11.next → Same m16 m17 c' := fun c' lt ne =>
    Same.of_keeps W17.keeps lt fun _ _ _ e => by cases e; exact ne
  have v1217 := Val.same (b' := 1) (i' := 8) v1216 rfl (s17 _ (by omega) (by omega))
  -- `live 15`, its `data()`.
  obtain ⟨m18, k18, R18, v15, I18, KO18, lt18⟩ := live_call (P := P) (o := orc) (k := k17) (fn := moveBytesFn) (b := 1)
    (i := 8) (x := 15) (ty := .ptr) (U := .ptr b (o + to) 0) (vs := [.ptr m11.next 0 0]) I17 rfl
    (by rw [g15 15 (by decide), g14 15 (by decide), g13 15 (by decide), g12 15 (by decide)]
        exact lx 15 (by decide) (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L15.set 15 m17.next) (b' := 1) (i' := 9) v1217 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_d (spec_d (.ptr m11.next 0 0) (.ptr b (o + to) 0) c)
    (fun m' I' e => by
      have eb : m'.blocks m11.next = m17.blocks m11.next := e _ (by omega) (by omega)
      exact ⟨I'.fresh, rfl, canRead_of_block_eq eb W17.write.canRead, by rw [read_of_block_eq eb]; exact rp17,
        by rw [Value.shift, read_of_block_eq eb]; exact rn17⟩)
    (fun _ _ _ hp => post_ldp hp) rfl
  generalize hL18 : L15.set 15 m17.next = L18 at R18 v15 I18
  have g18 : ∀ y, y ≠ 15 → L18[y]? = L15[y]? := fun y ne => by rw [← hL18, List.getElem?_set_ne (Ne.symm ne)]
  have s18 : ∀ c', c' < m17.next → c' ≠ m.next + 15 → Same m17 m18 c' := fun c' lt ne => Same.of_ko KO18 lt ne
  have hn17 := I17.next
  -- `live 16`, `live 17`, `live 18`, `live 19`: two more spans and their addresses.
  have lx18 : ∀ x, 16 ≤ x → x < 21 → L18[x]? = some (m.next + x) := fun x h1 h2 => by
    rw [g18 _ (by omega), g15 _ (by omega), g14 _ (by omega), g13 _ (by omega), g12 _ (by omega)]; exact lx x (by omega) h2
  have hlen18 : 20 < L18.length := by
    rw [← hL18, ← hL15, ← hL14, ← hL13, ← hL12, ← hL11, ← hL10, ← hL6, ← hL5, ← hL2, ← hL1]; simp; omega
  obtain ⟨m19, st19, own16, size16, I19, n19, e19⟩ := live_obj (P := P) (o := orc) (k := k18) (fn := moveBytesFn) (b := 1)
    (i := 10) I18 rfl (lx18 16 (by decide) (by decide)) rfl
  generalize hL19 : L18.set 16 m18.next = L19 at st19 I19
  have g19 : ∀ y, y ≠ 16 → L19[y]? = L18[y]? := fun y ne => by rw [← hL19, List.getElem?_set_ne (Ne.symm ne)]
  have l1619 : L19[16]? = some m18.next := by rw [← hL19]; exact List.getElem?_set_self (by omega)
  obtain ⟨m20, R20, v17, I20, n20, e20⟩ := live_assign (P := P) (o := orc) (k := k18) (fn := moveBytesFn) (b := 1)
    (i := 11) (x := 17) (ty := .ptr) (rv := .use (.addr 16)) (v := .ptr m18.next 0 0) I19 rfl
    (by rw [g19 17 (by decide)]; exact lx18 17 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L19.set 17 m19.next)[16]? = some m18.next := by rw [List.getElem?_set_ne (by decide), l1619]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL20 : L19.set 17 m19.next = L20 at R20 v17 I20
  have g20 : ∀ y, y ≠ 17 → L20[y]? = L19[y]? := fun y ne => by rw [← hL20, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m21, st21, own18, size18, I21, n21, e21⟩ := live_obj (P := P) (o := orc) (k := k18) (fn := moveBytesFn) (b := 1)
    (i := 13) I20 rfl (by rw [g20 18 (by decide), g19 18 (by decide)]; exact lx18 18 (by decide) (by decide)) rfl
  generalize hL21 : L20.set 18 m20.next = L21 at st21 I21
  have g21 : ∀ y, y ≠ 18 → L21[y]? = L20[y]? := fun y ne => by rw [← hL21, List.getElem?_set_ne (Ne.symm ne)]
  have l1821 : L21[18]? = some m20.next := by
    rw [← hL21]; exact List.getElem?_set_self (by rw [← hL20, ← hL19]; simp; omega)
  obtain ⟨m22, R22, v19, I22, n22, e22⟩ := live_assign (P := P) (o := orc) (k := k18) (fn := moveBytesFn) (b := 1)
    (i := 14) (x := 19) (ty := .ptr) (rv := .use (.addr 18)) (v := .ptr m20.next 0 0) I21 rfl
    (by rw [g21 19 (by decide), g20 19 (by decide), g19 19 (by decide)]; exact lx18 19 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L21.set 19 m21.next)[18]? = some m20.next := by rw [List.getElem?_set_ne (by decide), l1821]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL22 : L21.set 19 m21.next = L22 at R22 v19 I22
  have g22 : ∀ y, y ≠ 19 → L22[y]? = L21[y]? := fun y ne => by rw [← hL22, List.getElem?_set_ne (Ne.symm ne)]
  have g1822 : ∀ y, y < 16 → L22[y]? = L18[y]? := fun y h => by
    rw [g22 _ (by omega), g21 _ (by omega), g20 _ (by omega), g19 _ (by omega)]
  have s1822 : ∀ c', c' < m18.next → c' ≠ m.next + 16 → c' ≠ m.next + 17 → c' ≠ m.next + 18 → c' ≠ m.next + 19 →
      Same m18 m22 c' := fun c' lt c16 c17 c18 c19 =>
    Same.of_eq (by rw [e22 _ c19 (by omega), e21 _ c18 (by omega), e20 _ c17 (by omega), e19 _ c16 (by omega)])
  have lt18 := lt18
  -- The old objects and locals, from block 1's start to `live 19`.
  have sOld : ∀ c', c' < m11.next → m.next + 21 ≤ c' → c' ≠ m13.next → c' ≠ m11.next → Same m15 m22 c' :=
    fun c' lt le n13 n11 => (((s16 _ (by omega) n13).trans (s17 _ (by omega) n11)).trans
      (s18 _ (by omega) (by omega))).trans (s1822 _ (by omega) (by omega) (by omega) (by omega) (by omega))
  have v622 := Val.same (b' := 1) (i' := 16) v615
    (by rw [g1822 _ (by decide), g18 _ (by decide)]) (sOld _ (by omega) (by omega) (by omega) (by omega))
  have v822 := Val.same (b' := 1) (i' := 16) v815
    (by rw [g1822 _ (by decide), g18 _ (by decide)]) (sOld _ (by omega) (by omega) (by omega) (by omega))
  obtain ⟨own522, -, rd522⟩ := sOld mE.next (by omega) (by omega) (by omega) (by omega) own515
  obtain ⟨own722, -, rd722⟩ := sOld m4.next (by omega) (by omega) (by omega) (by omega) own715
  have own1822 : m22.Own m20.next := Mem.Own.of_block_eq (e22 _ (by omega) (by omega)) own18
  have size1822 : (m22.blocks m20.next).size = 16 := by rw [e22 _ (by omega) (by omega)]; exact size18
  have own1622 : m22.Own m18.next := Mem.Own.of_block_eq (by rw [e22 _ (by omega) (by omega), e21 _ (by omega) (by omega),
    e20 _ (by omega) (by omega)]) own16
  have size1622 : (m22.blocks m18.next).size = 16 := by
    rw [e22 _ (by omega) (by omega), e21 _ (by omega) (by omega), e20 _ (by omega) (by omega)]; exact size16
  have v1722 := Val.same (b' := 1) (i' := 16) v17 (by rw [g22 _ (by decide), g21 _ (by decide)])
    (Same.of_eq (by rw [e22 _ (by omega) (by omega), e21 _ (by omega) (by omega)]))
  -- `storage.subspan(move.from)` into the span at 18.
  have I22b := ownbI I22 (by simp)
  obtain ⟨n23, r23, m23, hp23, ha23⟩ := call_rule (o := orc) (s := St m22 k18 (F moveBytesFn L22 1 16))
    (spec_ss (.ptr m20.next 0 0) (.ptr mE.next 0 0) b o 0 n fr 18446744073709551615) rfl rfl rfl
    (by simp only [Mem.operands, v19.operand, v622.operand,
          op_at v822 own722 (by rw [Nat.add_zero, rd722, rd715, rd7']; exact rdM0), operand_const, Res.ok_bind,
          Res.pure_eq]; rfl)
    found_ss
    ⟨I22.fresh, rfl, by omega, by decide, own522.root.canRead 0, by rw [rd522, rd515, rd5' 0 .ptr]; exact rd5a,
      by rw [Value.shift, rd522, rd515, rd5' _ u64]; exact rd5b, ⟨_, I22b.1.root, by rw [I22b.2]; exact fitb⟩,
      ⟨m20.next, 0, 16, rfl, by rw [← size1822]; exact own1822.root, by omega⟩⟩
  obtain ⟨rfl, rp23, rn23, W23⟩ := post_ss (by omega) hp23
  obtain ⟨k23, hs23⟩ := ha23.ret_ex
  have hW23 := W23.next
  have hn22 := I22.next
  have I23 := inv_away I22 W23 fun _ _ _ e => by cases e; omega
  have s23 : ∀ c', c' < m22.next → c' ≠ m20.next → Same m22 m23 c' := fun c' lt ne =>
    Same.of_keeps W23.keeps lt fun _ _ _ e => by cases e; exact ne
  have v1723 := Val.same (b' := 1) (i' := 17) v1722 rfl (s23 _ (by omega) (by omega))
  have v1923 := Val.same (b' := 1) (i' := 17) v19 rfl (s23 _ (by omega) (by omega))
  have v823 := Val.same (b' := 1) (i' := 17) v822 rfl (s23 _ (by omega) (by omega))
  obtain ⟨own723, -, rd723⟩ := s23 m4.next (by omega) (by omega) own722
  obtain ⟨own1623, size1623, -⟩ := s23 m18.next (by omega) (by omega) own1622
  have rdc23 : m23.read (.ptr m4.next (0 + 16) 0) u64 = some (.int c) := by
    rw [Nat.zero_add, rd723, rd722, rd715, rd7']; exact rdM16
  -- `.first(move.count)` into the span at 16.
  obtain ⟨n24, r24, m24, hp24, ha24⟩ := call_rule (o := orc) (s := St m23 k23 (F moveBytesFn L22 1 17))
    (spec_f (.ptr m18.next 0 0) (.ptr m20.next 0 0) (.ptr b (o + fr) 0) (n - fr) c) rfl rfl rfl
    (by simp only [Mem.operands, v1723.operand, v1923.operand, op_at v823 own723 rdc23, Res.ok_bind, Res.pure_eq])
    found_f
    ⟨I23.fresh, rfl, by omega, W23.write.canRead, rp23, rn23,
      ⟨m18.next, 0, 16, rfl, by rw [← size1622, ← size1623]; exact own1623.root, by omega⟩,
      Or.inr ((ownbI I23 (by simp)).1.root.canRead (o + fr))⟩
  obtain ⟨rfl, rp24, rn24, W24⟩ := post_first (by omega) hp24
  obtain ⟨k24, hs24⟩ := ha24.ret_ex
  have hW24 := W24.next
  have I24 := inv_away I23 W24 fun _ _ _ e => by cases e; omega
  have s24' : ∀ c', c' < m23.next → c' ≠ m18.next → Same m23 m24 c' := fun c' lt ne =>
    Same.of_keeps W24.keeps lt fun _ _ _ e => by cases e; exact ne
  have v1724 := Val.same (b' := 1) (i' := 18) v1723 rfl (s24' _ (by omega) (by omega))
  -- `live 20`, its `data()`.
  obtain ⟨m25, k25, R25, v20, I25, KO25, lt25⟩ := live_call (P := P) (o := orc) (k := k24) (fn := moveBytesFn) (b := 1)
    (i := 18) (x := 20) (ty := .ptr) (U := .ptr b (o + fr) 0) (vs := [.ptr m18.next 0 0]) I24 rfl
    (by rw [g22 20 (by decide), g21 20 (by decide), g20 20 (by decide), g19 20 (by decide)]
        exact lx18 20 (by decide) (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L22.set 20 m24.next) (b' := 1) (i' := 19) v1724 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_d (spec_d (.ptr m18.next 0 0) (.ptr b (o + fr) 0) c)
    (fun m' I' e => by
      have eb : m'.blocks m18.next = m24.blocks m18.next := e _ (by omega) (by omega)
      exact ⟨I'.fresh, rfl, canRead_of_block_eq eb W24.write.canRead, by rw [read_of_block_eq eb]; exact rp24,
        by rw [Value.shift, read_of_block_eq eb]; exact rn24⟩)
    (fun _ _ _ hp => post_ldp hp) rfl
  generalize hL25 : L22.set 20 m24.next = L25 at R25 v20 I25
  have g25 : ∀ y, y ≠ 20 → L25[y]? = L22[y]? := fun y ne => by rw [← hL25, List.getElem?_set_ne (Ne.symm ne)]
  have hn24 := I24.next
  have s25 : ∀ c', c' < m24.next → c' ≠ m.next + 20 → Same m24 m25 c' := fun c' lt ne => Same.of_ko KO25 lt ne
  have v825 := Val.same (b' := 1) (i' := 20) v823 (g25 8 (by decide))
    ((s24' _ (by omega) (by omega)).trans (s25 _ (by omega) (by omega)))
  have v1525 := Val.same (b' := 1) (i' := 20) v15
    (by rw [g25 _ (by decide), g22 _ (by decide), g21 _ (by decide), g20 _ (by decide), g19 _ (by decide)])
    ((((((s1822 _ (by omega) (by omega) (by omega) (by omega) (by omega)).trans
      (s23 _ (by omega) (by omega))).trans (s24' _ (by omega) (by omega))).trans (s25 _ (by omega) (by omega)))))
  obtain ⟨own725, -, rd725⟩ := ((s24' _ (by omega) (by omega)).trans (s25 _ (by omega) (by omega))) own723
  have rdc25 : m25.read (.ptr m4.next (0 + 16) 0) u64 = some (.int c) := by rw [rd725]; exact rdc23
  -- `memmove(to, from, count)`.
  obtain ⟨ownb25, sizeb25⟩ := ownbI I25 (by simp)
  obtain ⟨mY, hrun, cp, outd, othr, -, same, -, can, root, ownk, nx⟩ :=
    memmove_ok (o := orc) (k := k25) (n := c) (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ownb25.root (o + to))
      (ownb25.root.canRead (o + fr)) (fun _ => rfl) (by rw [sizeb25]; omega) (by rw [sizeb25]; omega)
  have hs20 : (F moveBytesFn L25 1 20).stmt? = some (.call none "memmove" [.copy (.var 15), .copy (.var 20),
      .copy (.«at» 8 16 u64)]) := rfl
  have st26 : P.step orc (St m25 k25 (F moveBytesFn L25 1 20)) =
      { mem := mY, made := k25, stack := [F moveBytesFn L25 1 20], status := .ret (some (.ptr b (o + to) 0)) } :=
    step_extern (dest := none) hs20 nm rfl
      (by simp only [Mem.operands, v1525.operand, v20.operand, op_at v825 own725 rdc25, Res.ok_bind, Res.pure_eq]) hrun
  have st27 : P.step orc { mem := mY, made := k25, stack := [F moveBytesFn L25 1 20], status := .ret (some (.ptr b (o + to) 0)) } =
      St mY k25 (F moveBytesFn L25 1 21) := step_resume hs20
  have kp : Keeps m.next m25 mY (.ptr b (o + to) 0) c := by
    refine ⟨fun b' o' t' ty _ out => ?_, fun b' o' t' _ ap c' => can b' o' t' (ap _ _ _ rfl) c',
      fun b' k' _ r => root b' k' r, fun b' _ ow => ownk b' ow, fun b' _ d' => by rw [(same b').1]; exact d',
      fun b' _ => (same b').2.2⟩
    by_cases e : b' = b
    · subst e
      rcases out _ _ _ rfl with h | h | h
      · exact absurd rfl h
      · exact outd o' ty t' (Or.inl h)
      · exact outd o' ty t' (Or.inr (by omega))
    · exact othr b' o' t' ty e
  have freshY : mY.Fresh := I25.fresh.extern hrun
  have I26 : Inv [(.ptr b (o + to) 0, c)] (fun _ => False) m mY L25 :=
    (I25.weaken (by simp) (by simp)).call' (KeepsOut.of_keeps kp ⟨c, by simp, Nat.le_refl _⟩)
      (fun b' _ d => by rw [(same b').1]; exact d) (fun b' le => freshY b' (by rw [nx]; exact le)) freshY (by rw [nx]; exact Nat.le_refl _)
  -- `dead 13`, `dead 11`, `dead 18`, `dead 16`; to block 2, and the return.
  have l13 : L25[13]? = some m13.next := by
    rw [g25 _ (by decide), g22 _ (by decide), g21 _ (by decide), g20 _ (by decide), g19 _ (by decide), g18 _ (by decide),
      g15 _ (by decide)]; exact l1314
  have l11 : L25[11]? = some m11.next := by
    rw [g25 _ (by decide), g22 _ (by decide), g21 _ (by decide), g20 _ (by decide), g19 _ (by decide), g18 _ (by decide),
      g15 _ (by decide), g14 _ (by decide), g13 _ (by decide)]; exact l1112
  have l18 : L25[18]? = some m20.next := by rw [g25 _ (by decide), g22 _ (by decide)]; exact l1821
  have l16 : L25[16]? = some m18.next := by
    rw [g25 _ (by decide), g22 _ (by decide), g21 _ (by decide), g20 _ (by decide)]; exact l1619
  obtain ⟨std1, Id1⟩ := step_dead (P := P) (o := orc) (k := k25) (fn := moveBytesFn) (b := 1) (i := 21) I26 rfl l13
  obtain ⟨std2, Id2⟩ := step_dead (P := P) (o := orc) (k := k25) (fn := moveBytesFn) (b := 1) (i := 22) Id1 rfl l11
  obtain ⟨std3, Id3⟩ := step_dead (P := P) (o := orc) (k := k25) (fn := moveBytesFn) (b := 1) (i := 23) Id2 rfl l18
  obtain ⟨std4, Id4⟩ := step_dead (P := P) (o := orc) (k := k25) (fn := moveBytesFn) (b := 1) (i := 24) Id3 rfl l16
  have stG := step_goto' (P := P) (o := orc) (k := k25)
    (m := (((mY.endBlock m13.next).endBlock m11.next).endBlock m20.next).endBlock m18.next) (more := [])
    (fr := F moveBytesFn L25 1 25) rfl
  have stR := step_ret_none' (P := P) (o := orc) (k := k25)
    (m := (((mY.endBlock m13.next).endBlock m11.next).endBlock m20.next).endBlock m18.next) (more := [])
    (fr := F moveBytesFn L25 2 0) rfl
  obtain ⟨KF, freshF, deadF, nextF⟩ := Id4.release (fr := F moveBytesFn L25 2 0) rfl
  have R := R11'.step stB |>.step st12 |>.trans R13 |>.step st14 |>.trans R15 |>.trans ⟨n16, hs16⟩
    |>.step (step_resume rfl) |>.trans ⟨n17, hs17⟩ |>.step (step_resume rfl) |>.trans R18 |>.step st19 |>.trans R20
    |>.step st21 |>.trans R22 |>.trans ⟨n23, hs23⟩ |>.step (step_resume rfl) |>.trans ⟨n24, hs24⟩
    |>.step (step_resume rfl) |>.trans R25 |>.step st26 |>.step st27 |>.step std1 |>.step std2 |>.step std3
    |>.step std4 |>.step stG |>.step stR
  have hF : (((((mY.endBlock m13.next).endBlock m11.next).endBlock m20.next).endBlock m18.next).release
      (F moveBytesFn L25 2 0)).blocks b = mY.blocks b := by
    rw [release_low (fr := F moveBytesFn L25 2 0) Id4.above blt, Mem.endBlock_other _ (by omega),
      Mem.endBlock_other _ (by omega), Mem.endBlock_other _ (by omega), Mem.endBlock_other _ (by omega)]
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨fun j ty hj => ?_, KF, KF.owned b blt id ownb, freshF, deadF, nextF⟩
  rw [read_of_block_eq hF, cp j ty 0 hj, I25.keeps.read b _ 0 ty blt id (by simp)]

/-! ## Over the lowered program -/

theorem nf_memmove : program.find "memmove" = none := by decide +kernel
theorem found_dataFn_6' : program.find dataFn_6.name = some dataFn_6 := by decide +kernel
theorem found_dataFn_7' : program.find dataFn_7.name = some dataFn_7 := by decide +kernel
theorem found_spanFn' : program.find spanFn.name = some spanFn := by decide +kernel
theorem found_firstFn' : program.find firstFn.name = some firstFn := by decide +kernel
theorem found_subspanFn_2' : program.find subspanFn_2.name = some subspanFn_2 := by decide +kernel
theorem found_operator__Fn_4' : program.find operator__Fn_6.name = some operator__Fn_6 := by decide +kernel
theorem found_storageMutFn' : program.find storageMutFn.name = some storageMutFn := by decide +kernel

theorem spanData_program (r p : Value) (n : Nat) : Triple program dataFn_6 (ViewPre r p n) (ViewDataPost p) :=
  spanData_correct program r p n

theorem arrSpanData_program (a p : Value) : Triple program dataFn_7 (PtrFieldPre a p) (ViewDataPost p) :=
  arrSpanData_correct program a p

theorem spanArr_program (r a p : Value) : Triple program spanFn (SpanArrPre r a p) (SpanArrPost r p) :=
  spanArr_correct program found_dataFn_7' r a p

theorem first_program (r q p : Value) (n c : Nat) : Triple program firstFn (FirstPre r q p n c) (FirstPost r p n c) :=
  first_correct program found_sizeFn_5 found_dataFn_6' found_spanFn_5 (spanSize_correct program)
    (spanData_correct program) (spanCtor_correct program found_to_addressFn_3 found_toAddressRawFn_3) r q p n c

theorem subspan_program (r q : Value) (b po : Nat) (tg : TbcCore.Tag) (n o c : Nat) :
    Triple program subspanFn_2 (SubspanPre r q b po tg n o c) (SubspanPost r b po tg n o c) :=
  subspan_correct program found_sizeFn_5 found_dataFn_6' found_spanFn_5 (spanSize_correct program)
    (spanData_correct program) (spanCtor_correct program found_to_addressFn_3 found_toAddressRawFn_3) r q b po tg n o c

theorem viewIndex_program (r : Value) (b o : Nat) (tg : TbcCore.Tag) (n i : Nat) :
    Triple program operator__Fn_6 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i) :=
  viewIndex_correct program found_sizeFn_4 r b o tg n i

theorem storageMut_program (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program storageMutFn (StorageMutPre r pb off s t) (StorageMutPost r pb off s t) :=
  storageMut_correct program found_onHeapFn found_storageOfFn found_viewMutFn_3 found_spanFn' onHeap_program
    storageOf_program (arrViewMut_correct program found_spanFn_4) spanArr_program r pb off s t

theorem dataMut_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program dataMutFn_2 (StrPre pb off s t []) (DataMutPost pb off s t) :=
  dataMut_correct program found_storageMutFn' found_dataFn_6' storageMut_program spanData_program pb off s t

theorem atMut_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (i : Nat) :
    Triple program atMutFn_2 (AtPre pb off s t i) (AtMutPost pb off s t i) :=
  atMut_correct program found_sizeFn_2 found_storageMutFn' found_operator__Fn_3 size_program storageMut_program
    spanIndex_program pb off s t i

theorem index_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) (i : Nat) :
    Triple program operator__Fn_2 (AtPre pb off s t i) (IndexPost pb off s t i) :=
  index_correct program found_sizeFn_2 found_viewFn_2 found_operator__Fn_4' size_program view_program viewIndex_program
    pb off s t i

theorem viewMut_program (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program viewMutFn_2 (StorageMutPre r pb off s t) (ViewOfPost r pb off s t) :=
  viewMut_correct program found_storageMutFn' found_sizeFn_2 found_firstFn' storageMut_program size_program
    first_program r pb off s t

theorem toView_program (r : Value) (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program operator_basic_string_viewFn (ViewOfPre r pb off s t) (ViewOfPost r pb off s t) :=
  toView_correct program found_viewFn_2 view_program r pb off s t

theorem memory_program (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program memoryFn_2 (StrPre pb off s t []) (MemoryPost pb off s t) :=
  memory_correct program pb off s t

theorem moveBytes_program (b o n fr to c : Nat) :
    Triple program moveBytesFn (MovePre b o n fr to c) (MovePost b o fr to c) :=
  moveBytes_correct program nf_memmove found_subspanFn_2' found_firstFn' found_dataFn_6' subspan_program first_program
    spanData_program b o n fr to c

end TbcHeap.Lowered.StringAccess
