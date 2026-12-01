import TbcHeap.StringInt
import TbcHeap.MapBits
import TbcHeap.Flow

/-!
# `ds::copyShort(target, source)`, as lowered, and the span leaves under it

The triple of `telar::ds::copyShort(std::span<char>, std::span<const char>)` (`copyShortFn`), which `String`'s
constructor, `append` and `shrinkToFit` call to copy up to 23 bytes, and of the libc++ and `ds` leaves it calls,
as `TbcHeap/Lowered/DsInt.lean` holds them:

- `std::span<T>`'s `size()`, `data()`, constructor `span(T*, size_t)`, `first(count)`, `last(count)`, `subspan(offset)`
  and `operator[]`, of `char` and `const char`: generic in the names of their callees (`scFirstFn`, `scSubFn`,
  `scLastFn`, the kit of `TbcHeap/MapLeaf.lean`), then instantiated over `program`;
- `readWord<uint64_t|uint32_t, char>` (`read_core`), which copies `w` bytes into a word with `memcpy`, and
  `writeWord<uint64_t|uint32_t>` (`write_core`), which copies a word's `w` bytes out: the word of `char`s `x` is
  `wordOf w x`, little endian, and reads back as them (`read_wordOf`, `read_bytes_of_word`);
- `copyShort` (`copyShort_correct`, `copyShort_program`): with `count >= 8`, the first and the last 8 bytes, and the
  middle 8 when it passes 16 (blocks 1, 4, 5); with 4 to 7, the first and the last 4 (block 6); with 1 to 3, bytes
  `0`, `count >> 1` and `count - 1` (block 8). Each path reads every source byte it copies before it writes a
  target byte, so the source may be any bytes, the target's own included at any offset: `CopyPost` states the
  target's first `count` bytes as the source's were, and that nothing else is written.
-/

namespace TbcHeap.Lowered.StringCopy

open TbcHeap.Flow (operands_cons operands_nil u64_lt)
open TbcHeap.Lowered.MapInt (IndexPre IndexPost fput leaf_load_globals leaf_write_globals leaf_live_assign leaf_live_low
  leaf_live_call leafIdFn leaf_id_core leafToAddrFn leaf_toAddr_core leafSpanFn leafSpanOverFn leaf_inside16 leaf_span_tail
  leaf_spanCtor_core LeafShape leaf_load_shape leaf_field_core LeafSizeShapePost leaf_size_core leaf_size_view
  LeafIndexPost leaf_index_weaken leafIndexFn leaf_index_core leaf_shape_keeps leaf_index_keeps leaf_view_tail
  LeafDataPost leaf_dataShape leaf_data_keeps bits_byte_of_read bits_keepsOut_of_keeps bits_inv_endBlock
  bits_field_store bits_rvalue_shift)

section Spans
open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval add_eval)
open TbcHeap.Flow (wrap64)

/-! ## The spans' specifications -/

/-- What `first(count)` and `last(count)` of a `span<char>` or `span<const char>` need: the result's slot,
writable for 16 bytes, `this` a span of `n` bytes of a live block at `b`, `o`, through `tg`, in another block
than the slot's, and a count. -/
def FirstPre (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, t, .int c] ∧ c < 2 ^ 64 ∧ m.CanWrite r ∧ Fits m r 16 ∧
    m.CanRead t ∧ m.read t .ptr = some (.ptr b o tg) ∧ m.read (t.shift 8) u64 = some (.int n) ∧ n < 2 ^ 64 ∧
    (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size ∧ (∀ tb toff tt rb roff rt, t = .ptr tb toff tt →
      r = .ptr rb roff rt → tb ≠ rb)

/-- `first(count)` writes the span of the first `c` bytes, or traps past `n`. -/
def FirstPost (r : Value) (b o : Nat) (tg : Tag) (n c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => c ≤ n ∧ m'.read r .ptr = some (.ptr b o tg) ∧ m'.read (r.shift 8) u64 = some (.int c) ∧
      Writes m m' r 16
  | .trap, m' => n < c ∧ KeepsAll m.next m m'
  | _, _ => False

/-- `last(count)` writes the span of the last `c` bytes, or traps past `n`. -/
def LastPost (r : Value) (b o : Nat) (tg : Tag) (n c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => c ≤ n ∧ m'.read r .ptr = some (.ptr b (o + (n - c)) tg) ∧ m'.read (r.shift 8) u64 = some (.int c) ∧
      Writes m m' r 16
  | .trap, m' => n < c ∧ KeepsAll m.next m m'
  | _, _ => False

/-- What `subspan(offset)` of a `span<char>` or `span<const char>`, its count `dynamic_extent`, needs: as
`FirstPre`, and an offset. -/
def SubPre (r t : Value) (b o : Nat) (tg : Tag) (n i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, t, .int i, .int (2 ^ 64 - 1)] ∧ i < 2 ^ 64 ∧ m.CanWrite r ∧ Fits m r 16 ∧
    m.CanRead t ∧ m.read t .ptr = some (.ptr b o tg) ∧ m.read (t.shift 8) u64 = some (.int n) ∧ n < 2 ^ 64 ∧
    (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size ∧ (∀ tb toff tt rb roff rt, t = .ptr tb toff tt →
      r = .ptr rb roff rt → tb ≠ rb)

/-- It writes the span of the bytes from `i`, or traps past `n`. -/
def SubPost (r : Value) (b o : Nat) (tg : Tag) (n i : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => i ≤ n ∧ m'.read r .ptr = some (.ptr b (o + i) tg) ∧ m'.read (r.shift 8) u64 = some (.int (n - i)) ∧
      Writes m m' r 16
  | .trap, m' => n < i ∧ KeepsAll m.next m m'
  | _, _ => False

/-! ## Steps

`TbcHeap/MapLeaf.lean`'s kit: the `live`/assign and `live`/call steps, and the generic leaves of `std::span`, by
the names of their callees. -/

/-! ## Steps -/

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-- Arithmetic on block numbers, through the `next` of the memories `live` makes. -/
local macro "nx" : tactic => `(tactic| first | omega | (simp only [Mem.alloc_next, Mem.endBlock_next] at *; omega))

/-! ## Functions of values -/





/-! ## Pointer identities -/

/-! ## `std::span<T>`'s constructor and `ds::spanOver<T>` -/




/-! ## Fields read through `this` -/

/-! ## `std::span<T>::operator[]` -/






/-! ## `first()` and `subspan()` -/



/-- `std::span<T>::first(count)`, whose `size()`, `data()` and constructor are `gs`, `gd`, `gc`. -/
def scFirstFn (nm ds gs gd gc : String) : Func :=
  { name := nm
    display := ds
    locals := [.val .ptr, .val .ptr, .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩), .val .ptr]
    params := 3
    blocks :=
      [ { stmts := [.live 3, .assign (.var 3) (.use (.copy (.var 2))), .live 4, .call (some (.var 4)) gs [(.copy (.var 1))], .live 5, .assign (.var 5) (.binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4))), .live 6, .assign (.var 6) (.cast ⟨64, true⟩ (.copy (.var 5)))], term := .branch (.copy (.var 6)) 2 1, unwind := none },
        { stmts := [], term := .trap "libc++: span: libc++ Hardening assertion __count <= size() failed: span<T>::first(count): count out of range ", unwind := none },
        { stmts := [.live 7, .call (some (.var 7)) gd [(.copy (.var 1))], .call none gc [(.copy (.var 0)), (.copy (.var 7)), (.copy (.var 2))]], term := .ret none, unwind := some 3 },
        { stmts := [], term := .trap "std::terminate", unwind := none } ] }

/-- `std::span<T>::subspan(offset, count)`, whose `size()`, `data()` and constructor are `gs`, `gd`, `gc`. -/
def scSubFn (nm ds gs gd gc : String) : Func :=
  { name := nm
    display := ds
    locals := [.val .ptr, .val .ptr, .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩), .val (.int ⟨1, false⟩), .val .ptr, .val .ptr, .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩), .val .ptr, .val .ptr]
    params := 4
    blocks :=
      [ { stmts := [.live 4, .assign (.var 4) (.use (.copy (.var 2))), .live 5, .call (some (.var 5)) gs [(.copy (.var 1))], .live 6, .assign (.var 6) (.binop .le ⟨64, false⟩ (.copy (.var 4)) (.copy (.var 5))), .live 7, .assign (.var 7) (.cast ⟨64, true⟩ (.copy (.var 6)))], term := .branch (.copy (.var 7)) 2 1, unwind := none },
        { stmts := [], term := .trap "libc++: span: libc++ Hardening assertion __offset <= size() failed: span<T>::subspan(offset, count): offset out of range ", unwind := none },
        { stmts := [.live 8, .assign (.var 8) (.binop .eq ⟨64, false⟩ (.copy (.var 3)) (.const 18446744073709551615))], term := .branch (.copy (.var 8)) 3 4, unwind := none },
        { stmts := [.live 9, .call (some (.var 9)) gd [(.copy (.var 1))], .live 10, .assign (.var 10) (.offset (.copy (.var 9)) (.copy (.var 2)) 1), .live 11, .call (some (.var 11)) gs [(.copy (.var 1))], .live 12, .assign (.var 12) (.binop .sub ⟨64, false⟩ (.copy (.var 11)) (.copy (.var 2))), .call none gc [(.copy (.var 0)), (.copy (.var 10)), (.copy (.var 12))]], term := .ret none, unwind := some 5 },
        { stmts := [.live 13, .assign (.var 13) (.use (.copy (.var 3))), .live 14, .call (some (.var 14)) gs [(.copy (.var 1))], .live 15, .assign (.var 15) (.binop .sub ⟨64, false⟩ (.copy (.var 14)) (.copy (.var 2))), .live 16, .assign (.var 16) (.binop .le ⟨64, false⟩ (.copy (.var 13)) (.copy (.var 15))), .live 17, .assign (.var 17) (.cast ⟨64, true⟩ (.copy (.var 16)))], term := .branch (.copy (.var 17)) 7 6, unwind := none },
        { stmts := [], term := .trap "std::terminate", unwind := none },
        { stmts := [], term := .trap "libc++: span: libc++ Hardening assertion __count <= size() - __offset failed: span<T>::subspan(offset, count): offset + count out of range ", unwind := none },
        { stmts := [.live 18, .call (some (.var 18)) gd [(.copy (.var 1))], .live 19, .assign (.var 19) (.offset (.copy (.var 18)) (.copy (.var 2)) 1), .call none gc [(.copy (.var 0)), (.copy (.var 19)), (.copy (.var 3))]], term := .ret none, unwind := some 5 } ] }

/-- `std::span<T>::last(count)`, whose `size()`, `data()` and constructor are `gs`, `gd`, `gc`. -/
def scLastFn (nm ds gs gd gc : String) : Func :=
  { name := nm
    display := ds
    locals := [.val .ptr, .val .ptr, .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨64, false⟩), .val (.int ⟨1, false⟩), .val (.int ⟨64, true⟩), .val .ptr, .val (.int ⟨64, false⟩), .val .ptr, .val (.int ⟨64, true⟩), .val .ptr]
    params := 3
    blocks :=
      [ { stmts := [.live 3, .assign (.var 3) (.use (.copy (.var 2))), .live 4, .call (some (.var 4)) gs [(.copy (.var 1))], .live 5, .assign (.var 5) (.binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4))), .live 6, .assign (.var 6) (.cast ⟨64, true⟩ (.copy (.var 5)))], term := .branch (.copy (.var 6)) 2 1, unwind := none },
        { stmts := [], term := .trap "libc++: span: libc++ Hardening assertion __count <= size() failed: span<T>::last(count): count out of range ", unwind := none },
        { stmts := [.live 7, .call (some (.var 7)) gd [(.copy (.var 1))], .live 8, .call (some (.var 8)) gs [(.copy (.var 1))], .live 9, .assign (.var 9) (.offset (.copy (.var 7)) (.copy (.var 8)) 1), .live 10, .assign (.var 10) (.binop .sub ⟨64, true⟩ (.const 0) (.copy (.var 2))), .live 11, .assign (.var 11) (.offset (.copy (.var 9)) (.copy (.var 10)) 1), .call none gc [(.copy (.var 0)), (.copy (.var 11)), (.copy (.var 2))]], term := .ret none, unwind := some 3 },
        { stmts := [], term := .trap "std::terminate", unwind := none } ] }

-- adapted from TbcHeap/MapLeaf.lean's `spanFirst_correct`: any program, the callees by name, the data's tag free
theorem first_core (P : Program) (nm ds gs gd gc : String) (hs hd hc : Func)
    (found_s : P.find gs = some hs) (found_d : P.find gd = some hd) (found_c : P.find gc = some hc)
    (spec_s : ∀ r n, Triple P hs (SpanSizePre r n) (LeafSizeShapePost n r))
    (spec_d : ∀ r p n, Triple P hd (ViewPre r p n) (LeafDataPost p r))
    (spec_c : ∀ r p n, Triple P hc (SpanCtorPre r p n) (SpanCtorPost r p n)) (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) :
    Triple P (scFirstFn nm ds gs gd gc) (FirstPre r t b o tg n c) (FirstPost r b o tg n c) := by
  intro orc m vs k ⟨fresh, hvs, clt, w, fits, can, rp, rn, nlt, alb, fitb, ap⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨tb, toff, tt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have tlt : tb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have ne : tb ≠ rb := ap _ _ _ _ _ _ rfl rfl
  have acc : (scFirstFn nm ds gs gd gc).accepts [.ptr rb ro rt, .ptr tb toff tt, .int c] = true := by
    simp [Func.accepts, scFirstFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals (scFirstFn nm ds gs gd gc).locals [.ptr rb ro rt, .ptr tb toff tt, .int c]).1
  let fr := entry (scFirstFn nm ds gs gd gc) m
  have nextE : mE.next = m.next + 8 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr tb toff tt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 3`, `count` into it.
  obtain ⟨m3, run3, v33, I3, e3, l3, n3, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k) (fr := fr) (x := 3)
    (b := m.next + 3) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int c) I0
    (by simp [fr, scFirstFn]) (by simp [fr, scFirstFn]) rfl rfl
    (rvalue_use (v2.live (by decide) (by omega) (by omega)).operand) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F3 := (fput fr 3 mE.next).next
  have v13 : Val m3 F3 1 (m.next + 1) .ptr (.ptr tb toff tt) := v1.leafOver (by decide) (e3 _ (by omega) (by omega))
  have v03 : Val m3 F3 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.leafOver (by decide) (e3 _ (by omega) (by omega))
  have v23 : Val m3 F3 2 (m.next + 2) u64 (.int c) := v2.leafOver (by decide) (e3 _ (by omega) (by omega))
  -- `live 4`, `size()` into it.
  let M4 := (m3.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
  have lowM4 : ∀ b', b' < m.next → M4.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), l3 b' lt, enter_low lt]
  obtain ⟨n4, k4, w4, m4, m4', run4, post4, v44, I4, e4, x4⟩ := leaf_live_call (P := P) (o := orc) (k := k)
    (fr := F3) (x := 4) (b := m.next + 4) (ty := u64) I3
    (by simp [F3, fr, scFirstFn]) (by simp [F3, fr, scFirstFn]) rfl (by simp [F3, fr, scFirstFn]) rfl
    (operands_cons (v13.live (by decide) (by omega) (by omega)).operand operands_nil)
    (spec_s (.ptr tb toff tt) n) found_s
    ⟨(I3.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM4 tb tlt) can,
      by rw [Value.shift, read_of_block_eq (lowM4 tb tlt)]; exact rn⟩ id (leaf_shape_keeps nlt)
  obtain ⟨rfl, ld4, sh4, ot4⟩ := post4
  let F4 := (fput F3 4 m3.next).next
  have u4 := ld4.next
  simp only [M4, Mem.alloc_next, Mem.endBlock_next] at u4
  rw [← x4] at u4
  have m4lt : ∀ b', b' < m.next → b' < M4.next := fun b' lt => by simp [M4]; omega
  have rb4 : m4'.blocks rb = m.blocks rb := by
    rw [e4 rb (by omega), ot4 rb (m4lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM4 rb rlt]
  have al4 : ∀ b', b' < m.next → (m4'.blocks b').alive = (m.blocks b').alive ∧
      (m4'.blocks b').size = (m.blocks b').size := fun b' lt => by
    rw [e4 b' (by omega), (sh4 b' (m4lt b' lt)).1, (sh4 b' (m4lt b' lt)).2, lowM4 b' lt]; exact ⟨rfl, rfl⟩
  have tr4 : ∀ o' t' ty, m4'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e4 tb (by omega)), ld4.read tb o' t' ty (m4lt tb tlt), read_of_block_eq (lowM4 tb tlt)]
  have tc4 : m4'.CanRead (.ptr tb toff tt) :=
    canRead_of_block_eq (e4 tb (by omega)) (ld4.can tb toff tt (m4lt tb tlt) (canRead_of_block_eq (lowM4 tb tlt) can))
  have call4 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m3 F3 x c' ty v → x ≠ 4 → c' ≠ m.next + 4 →
      c' < m3.next → Val m4' F4 x c' ty v := fun h hx h1 h2 =>
    h.leafCall (x := 4) hx rfl h1 h2 ld4 e4
  -- `live 5`, `count <= size()`; `live 6`, its cast.
  obtain ⟨m5, run5, v55, I5, e5, l5, n5, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k4) (fr := F4) (x := 5)
    (b := m.next + 5) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4)))
    (v := .int (if c ≤ n then 1 else 0)) I4
    (by simp [F4, F3, fr, scFirstFn]) (by simp [F4, F3, fr, scFirstFn]) rfl rfl
    (rvalue_binop' ((call4 v33 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).int
      (v44.live (by decide) (by omega) (by omega)).int (le_eval clt nlt)) (by split <;> rfl)
  let F5 := (fput F4 5 m4'.next).next
  obtain ⟨m6, run6, v66, I6, e6, l6, n6, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k4) (fr := F5) (x := 6)
    (b := m.next + 6) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 5)))
    (v := .int (if c ≤ n then 1 else 0)) I5
    (by simp [F5, F4, F3, fr, scFirstFn]) (by simp [F5, F4, F3, fr, scFirstFn]) rfl rfl
    (rvalue_cast_eq (v55.live (by decide) (by omega) (by omega)).int (by split <;> rfl)) (by split <;> rfl)
  let F6 := (fput F5 6 m5.next).next
  have over56 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m4' F4 x c' ty v → x ≠ 5 → x ≠ 6 →
      c' ≠ m.next + 5 → c' ≠ m.next + 6 → c' < m4'.next → Val m6 F6 x c' ty v := fun h x5 x6 c5 c6 lt =>
    (h.leafOver x5 (e5 _ c5 (by omega))).leafOver x6 (e6 _ c6 (by omega))
  have low6 : ∀ b', b' < m.next → m6.blocks b' = m4'.blocks b' := fun b' lt => by rw [l6 b' lt, l5 b' lt]
  by_cases hle : c ≤ n
  · -- In range: `std::span(data(), count)`.
    have v6' : Val m6 F6 6 m5.next (.int ⟨64, true⟩) (.int 1) := by rwa [ite_eq_left hle] at v66
    have st7 : P.step orc { mem := m6, made := k4, stack := [F6], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 2], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F6, F5, F4, F3, fr, scFirstFn]) v6'.int
    let F7 := F6.jump 2
    have I7 : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m6 F7.locals :=
      I6.weaken (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)
    have v17 : Val m6 F7 1 (m.next + 1) .ptr (.ptr tb toff tt) :=
      (over56 (call4 v13 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    have v07 : Val m6 F7 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      (over56 (call4 v03 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    have v27 : Val m6 F7 2 (m.next + 2) u64 (.int c) :=
      (over56 (call4 v23 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    let M8 := (m6.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have lowM8 : ∀ b', b' < m.next → M8.blocks b' = m4'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), low6 b' lt]
    obtain ⟨n8, k8, w8, m8, m8', run8, post8, v78, I8, e8, x8⟩ := leaf_live_call (P := P) (o := orc) (k := k4)
      (fr := F7) (x := 7) (b := m.next + 7) (ty := .ptr) I7
      (by simp [F7, F6, F5, F4, F3, fr, scFirstFn]) (by simp [F7, F6, F5, F4, F3, fr, scFirstFn]) rfl
      (by simp [F7, F6, F5, F4, F3, fr, scFirstFn]) rfl
      (operands_cons (v17.live (by decide) (by omega) (by omega)).operand operands_nil)
      (spec_d (.ptr tb toff tt) (.ptr b o tg) n) found_d
      ⟨(I6.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM8 tb tlt) tc4,
        by rw [read_of_block_eq (lowM8 tb tlt), tr4]; exact rp,
        by rw [Value.shift, read_of_block_eq (lowM8 tb tlt), tr4]; exact rn⟩ id (leaf_data_keeps rfl)
    obtain ⟨rfl, ld8, sh8, ot8⟩ := post8
    let F8 := (fput F7 7 m6.next).next
    have u8 := ld8.next
    simp only [M8, Mem.alloc_next, Mem.endBlock_next] at u8
    rw [← x8] at u8
    have m8lt : ∀ b', b' < m.next → b' < M8.next := fun b' lt => by simp [M8]; omega
    have rb8 : m8'.blocks rb = m.blocks rb := by
      rw [e8 rb (by omega), ot8 rb (m8lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM8 rb rlt, rb4]
    have alb8 : (m8'.blocks b).alive = true := by
      rw [e8 b (by omega), (sh8 b (m8lt b blt)).1, lowM8 b blt, (al4 b blt).1]; exact alb
    have call8 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m6 F7 x c' ty v → x ≠ 7 → c' ≠ m.next + 7 →
        c' < m6.next → Val m8' F8 x c' ty v := fun h hx h1 h2 =>
      h.leafCall (x := 7) hx rfl h1 h2 ld8 e8
    have pre : SpanCtorPre (.ptr rb ro rt) (.ptr b o tg) c m8' [.ptr rb ro rt, .ptr b o tg, .int c] :=
      ⟨I8.fresh, rfl, canWrite_of_block_eq rb8 w, fun b' o' t' e => by cases e; rw [rb8]; exact fits _ _ _ rfl, clt,
        Or.inr ⟨b, o, tg, rfl, alb8⟩⟩
    obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k8) I8 rlt
      (by simp [F8, F7, F6, F5, F4, F3, fr, scFirstFn]) (by simp [F8, F7, F6, F5, F4, F3, fr, scFirstFn])
      (operands_cons (call8 v07 (by decide) (by omega) (by omega)).operand
        (operands_cons v78.operand (operands_cons (call8 v27 (by decide) (by omega) (by omega)).operand
          operands_nil)))
      (spec_c _ _ c) found_c pre
    have hrun : P.run orc (2 + (n4 + (2 + (2 + (1 + (n8 + j)))))) ((scFirstFn nm ds gs gd gc).call m [.ptr rb ro rt, .ptr tb toff tt, .int c] k) =
        { mem := M', made := kk, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_add, run_one, st7,
        run_add, run8]
      exact hr
    exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨hle, rd1, rd2, W⟩⟩
  · -- Out of range: the hardened check traps.
    have v6' : Val m6 F6 6 m5.next (.int ⟨64, true⟩) (.int 0) := by rwa [ite_eq_right hle] at v66
    have st7 : P.step orc { mem := m6, made := k4, stack := [F6], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F6, F5, F4, F3, fr, scFirstFn]) v6'.int
    have st8 : P.step orc { mem := m6, made := k4, stack := [F6.jump 1], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .trap } :=
      step_trap' (by simp [F6, F5, F4, F3, fr, scFirstFn]; rfl)
    have hrun : P.run orc (2 + (n4 + (2 + (2 + 2)))) ((scFirstFn nm ds gs gd gc).call m [.ptr rb ro rt, .ptr tb toff tt, .int c] k) =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_two, st7, st8]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I6.keeps.all⟩


-- adapted from TbcHeap/MapLeaf.lean's `subspan_correct`: any program, the callees by name, the data's tag free
theorem sub_core (P : Program) (nm ds gs gd gc : String) (hs hd hc : Func)
    (found_s : P.find gs = some hs) (found_d : P.find gd = some hd) (found_c : P.find gc = some hc)
    (spec_s : ∀ r n, Triple P hs (SpanSizePre r n) (LeafSizeShapePost n r))
    (spec_d : ∀ r p n, Triple P hd (ViewPre r p n) (LeafDataPost p r))
    (spec_c : ∀ r p n, Triple P hc (SpanCtorPre r p n) (SpanCtorPost r p n)) (r t : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple P (scSubFn nm ds gs gd gc) (SubPre r t b o tg n i) (SubPost r b o tg n i) := by
  intro orc m vs k ⟨fresh, hvs, ilt, w, fits, can, rp, rn, nlt, alb, fitb, ap⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨tb, toff, tt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have tlt : tb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have ne : tb ≠ rb := ap _ _ _ _ _ _ rfl rfl
  have acc : (scSubFn nm ds gs gd gc).accepts [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] = true := by
    simp [Func.accepts, scSubFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals (scSubFn nm ds gs gd gc).locals [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)]).1
  let fr := entry (scSubFn nm ds gs gd gc) m
  have nextE : mE.next = m.next + 20 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr tb toff tt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int i) := enter_param rfl rfl
  have v3 : Val mE fr 3 (m.next + 3) u64 (.int (2 ^ 64 - 1)) := enter_param rfl rfl
    (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 4`, `offset` into it.
  obtain ⟨m4, run4, v44, I4, e4, l4, n4, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k) (fr := fr) (x := 4)
    (b := m.next + 4) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int i) I0
    (by simp [fr, scSubFn]) (by simp [fr, scSubFn]) rfl rfl
    (rvalue_use (v2.live (by decide) (by omega) (by omega)).operand) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F4 := (fput fr 4 mE.next).next
  have ov4 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x ≠ 4 → c' ≠ m.next + 4 → c' < mE.next →
      Val m4 F4 x c' ty v := fun h hx h1 h2 => h.leafOver hx (e4 _ h1 (by omega))
  -- `live 5`, `size()` into it.
  let M5 := (m4.endBlock (m.next + 5)).alloc (Blk.fresh .«local» u64.width)
  have lowM5 : ∀ b', b' < m.next → M5.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), l4 b' lt, enter_low lt]
  obtain ⟨n5, k5, w5, m5, m5', run5, post5, v55, I5, e5, x5⟩ := leaf_live_call (P := P) (o := orc) (k := k)
    (fr := F4) (x := 5) (b := m.next + 5) (ty := u64) I4
    (by simp [F4, fr, scSubFn]) (by simp [F4, fr, scSubFn]) rfl (by simp [F4, fr, scSubFn]) rfl
    (operands_cons ((ov4 v1 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).operand
      operands_nil)
    (spec_s (.ptr tb toff tt) n) found_s
    ⟨(I4.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM5 tb tlt) can,
      by rw [Value.shift, read_of_block_eq (lowM5 tb tlt)]; exact rn⟩ id (leaf_shape_keeps nlt)
  obtain ⟨rfl, ld5, sh5, ot5⟩ := post5
  let F5 := (fput F4 5 m4.next).next
  have u5 := ld5.next
  simp only [M5, Mem.alloc_next, Mem.endBlock_next] at u5
  rw [← x5] at u5
  have m5lt : ∀ b', b' < m.next → b' < M5.next := fun b' lt => by simp [M5]; omega
  have rb5 : m5'.blocks rb = m.blocks rb := by
    rw [e5 rb (by omega), ot5 rb (m5lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM5 rb rlt]
  have al5 : ∀ b', b' < m.next → (m5'.blocks b').alive = (m.blocks b').alive ∧
      (m5'.blocks b').size = (m.blocks b').size := fun b' lt => by
    rw [e5 b' (by omega), (sh5 b' (m5lt b' lt)).1, (sh5 b' (m5lt b' lt)).2, lowM5 b' lt]; exact ⟨rfl, rfl⟩
  have tr5 : ∀ o' t' ty, m5'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e5 tb (by omega)), ld5.read tb o' t' ty (m5lt tb tlt), read_of_block_eq (lowM5 tb tlt)]
  have tc5 : m5'.CanRead (.ptr tb toff tt) :=
    canRead_of_block_eq (e5 tb (by omega)) (ld5.can tb toff tt (m5lt tb tlt) (canRead_of_block_eq (lowM5 tb tlt) can))
  have call5 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m4 F4 x c' ty v → x ≠ 5 → c' ≠ m.next + 5 →
      c' < m4.next → Val m5' F5 x c' ty v := fun h hx h1 h2 =>
    h.leafCall (x := 5) hx rfl h1 h2 ld5 e5
  -- `live 6`, `offset <= size()`; `live 7`, its cast.
  obtain ⟨m6, run6, v66, I6, e6, l6, n6, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k5) (fr := F5) (x := 6)
    (b := m.next + 6) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 4)) (.copy (.var 5)))
    (v := .int (if i ≤ n then 1 else 0)) I5
    (by simp [F5, F4, fr, scSubFn]) (by simp [F5, F4, fr, scSubFn]) rfl rfl
    (rvalue_binop' ((call5 v44 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).int
      (v55.live (by decide) (by omega) (by omega)).int (le_eval ilt nlt)) (by split <;> rfl)
  let F6 := (fput F5 6 m5'.next).next
  obtain ⟨m7, run7, v77, I7, e7, l7, n7, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k5) (fr := F6) (x := 7)
    (b := m.next + 7) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 6)))
    (v := .int (if i ≤ n then 1 else 0)) I6
    (by simp [F6, F5, F4, fr, scSubFn]) (by simp [F6, F5, F4, fr, scSubFn]) rfl rfl
    (rvalue_cast_eq (v66.live (by decide) (by omega) (by omega)).int (by split <;> rfl)) (by split <;> rfl)
  let F7 := (fput F6 7 m6.next).next
  have ov67 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m5' F5 x c' ty v → x ≠ 6 → x ≠ 7 →
      c' ≠ m.next + 6 → c' ≠ m.next + 7 → c' < m5'.next → Val m7 F7 x c' ty v := fun h x6 x7 c6 c7 lt =>
    (h.leafOver x6 (e6 _ c6 (by omega))).leafOver x7 (e7 _ c7 (by omega))
  have low7 : ∀ b', b' < m.next → m7.blocks b' = m5'.blocks b' := fun b' lt => by rw [l7 b' lt, l6 b' lt]
  have from0 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
      Val m7 F7 x c' ty v := fun h hx hc =>
    ov67 (call5 (ov4 h (by omega) (by omega) (by omega)) (by omega) (by omega) (by omega)) (by omega) (by omega)
      (by omega) (by omega) (by omega)
  by_cases hle : i ≤ n
  · have v7' : Val m7 F7 7 m6.next (.int ⟨64, true⟩) (.int 1) := by rwa [ite_eq_left hle] at v77
    have st8 : P.step orc { mem := m7, made := k5, stack := [F7], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 2], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F7, F6, F5, F4, fr, scSubFn]) v7'.int
    let G := F7.jump 2
    -- `live 8`, `count == dynamic_extent`, and the branch to the count's default.
    obtain ⟨m8, run8, v88, I8, e8, l8, n8, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k5) (fr := G) (x := 8)
      (b := m.next + 8) (ty := bool) (rv := .binop .eq ⟨64, false⟩ (.copy (.var 3)) (.const 18446744073709551615))
      (v := .int 1) I7
      (by simp [G, F7, F6, F5, F4, fr, scSubFn]) (by simp [G, F7, F6, F5, F4, fr, scSubFn]) rfl rfl
      (rvalue_binop' (((from0 v3 (by decide) rfl).jump 2).live (by decide) (by omega) (by omega)).int (int_const _)
        (by simp [TbcCore.BinOp.eval, TbcCore.IntTy.wrap])) rfl
    let G1 := (fput G 8 m7.next).next
    have st9 : P.step orc { mem := m8, made := k5, stack := [G1], status := .running } =
        { mem := m8, made := k5, stack := [G1.jump 3], status := .running } :=
      step_branch' (yes := 3) (no := 4) (by simp [G1, G, F7, F6, F5, F4, fr, scSubFn]) v88.int
    let G2 := G1.jump 3
    have I8' : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m8 G2.locals :=
      I8.weaken (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)
    have at2 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
        Val m8 G2 x c' ty v := fun h hx hc =>
      (((from0 h hx hc).jump 2).leafOver (by omega) (e8 _ (by omega) (by omega))).jump 3
    have low8 : ∀ b', b' < m.next → m8.blocks b' = m5'.blocks b' := fun b' lt => by rw [l8 b' lt, low7 b' lt]
    -- `live 9`, `data()` into it.
    let M9 := (m8.endBlock (m.next + 9)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have lowM9 : ∀ b', b' < m.next → M9.blocks b' = m5'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), low8 b' lt]
    obtain ⟨n9, k9, w9, m9, m9', run9, post9, v99, I9, e9, x9⟩ := leaf_live_call (P := P) (o := orc) (k := k5)
      (fr := G2) (x := 9) (b := m.next + 9) (ty := .ptr) I8'
      (by simp [G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) (by simp [G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) rfl
      (by simp [G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) rfl
      (operands_cons ((at2 v1 (by decide) rfl).live (by decide) (by omega) (by omega)).operand operands_nil)
      (spec_d (.ptr tb toff tt) (.ptr b o tg) n) found_d
      ⟨(I8'.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM9 tb tlt) tc5,
        by rw [read_of_block_eq (lowM9 tb tlt), tr5]; exact rp,
        by rw [Value.shift, read_of_block_eq (lowM9 tb tlt), tr5]; exact rn⟩ id (leaf_data_keeps rfl)
    obtain ⟨rfl, ld9, sh9, ot9⟩ := post9
    let G3 := (fput G2 9 m8.next).next
    have u9 := ld9.next
    simp only [M9, Mem.alloc_next, Mem.endBlock_next] at u9
    rw [← x9] at u9
    have m9lt : ∀ b', b' < m.next → b' < M9.next := fun b' lt => by simp [M9]; omega
    have low9 : ∀ b', b' < m.next → (m9'.blocks b').alive = (m.blocks b').alive ∧
        (m9'.blocks b').size = (m.blocks b').size := fun b' lt => by
      rw [e9 b' (by omega), (sh9 b' (m9lt b' lt)).1, (sh9 b' (m9lt b' lt)).2, lowM9 b' lt]; exact al5 b' lt
    have rb9 : m9'.blocks rb = m.blocks rb := by
      rw [e9 rb (by omega), ot9 rb (m9lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM9 rb rlt, rb5]
    have tr9 : ∀ o' t' ty, m9'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
      rw [read_of_block_eq (e9 tb (by omega)), ld9.read tb o' t' ty (m9lt tb tlt), read_of_block_eq (lowM9 tb tlt), tr5]
    have tc9 : m9'.CanRead (.ptr tb toff tt) :=
      canRead_of_block_eq (e9 tb (by omega)) (ld9.can tb toff tt (m9lt tb tlt) (canRead_of_block_eq (lowM9 tb tlt) tc5))
    have at3 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
        Val m9' G3 x c' ty v := fun h hx hc =>
      (at2 h hx hc).leafCall (x := 9) (by omega) rfl (by omega) (by omega) ld9 e9
    -- `live 10`, `data() + offset` into it.
    obtain ⟨m10, run10, v1010, I10, e10, l10, n10, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k9) (fr := G3)
      (x := 10) (b := m.next + 10) (ty := .ptr) (rv := .offset (.copy (.var 9)) (.copy (.var 2)) 1)
      (v := .ptr b (o + i) tg) I9
      (by simp [G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) (by simp [G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn])
      rfl rfl
      (rvalue_offset' (v99.live (by decide) (by omega) (by omega)).operand
        ((at3 v2 (by decide) rfl).live (by decide) (by omega) (by omega)).int
        (offset_in i (by rw [leaf_live_low (by omega) (by omega), (low9 b blt).1]; exact alb)
          (by rw [leaf_live_low (by omega) (by omega), (low9 b blt).2]; omega))) rfl
    let G4 := (fput G3 10 m9'.next).next
    -- `live 11`, `size()` into it.
    let M11 := (m10.endBlock (m.next + 11)).alloc (Blk.fresh .«local» u64.width)
    have eM11 : ∀ b', b' < m.next → M11.blocks b' = m9'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), l10 b' lt]
    obtain ⟨n11, k11, w11, m11, m11', run11, post11, v1111, I11, e11, x11⟩ := leaf_live_call (P := P) (o := orc)
      (k := k9) (fr := G4) (x := 11) (b := m.next + 11) (ty := u64) I10
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn])
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) rfl
      (by simp [G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) rfl
      (operands_cons (((at3 v1 (by decide) rfl).leafOver (by decide) (e10 _ (by omega) (by omega))).live
        (by decide) (by omega) (by omega)).operand operands_nil)
      (spec_s (.ptr tb toff tt) n) found_s
      ⟨(I10.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (eM11 tb tlt) tc9,
        by rw [Value.shift, read_of_block_eq (eM11 tb tlt), tr9]; exact rn⟩ id (leaf_shape_keeps nlt)
    obtain ⟨rfl, ld11, sh11, ot11⟩ := post11
    let G5 := (fput G4 11 m10.next).next
    have u11 := ld11.next
    simp only [M11, Mem.alloc_next, Mem.endBlock_next] at u11
    rw [← x11] at u11
    have m11lt : ∀ b', b' < m.next → b' < M11.next := fun b' lt => by simp [M11]; omega
    have at5 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val mE fr x c' ty v → x < 4 → c' = m.next + x →
        Val m11' G5 x c' ty v := fun h hx hc =>
      ((at3 h hx hc).leafOver (by omega) (e10 _ (by omega) (by omega))).leafCall (x := 11) (by omega) rfl (by omega)
        (by omega) ld11 e11
    -- `live 12`, `size() - offset` into it.
    obtain ⟨m12, run12, v1212, I12, e12, l12, n12, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k11) (fr := G5)
      (x := 12) (b := m.next + 12) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 11)) (.copy (.var 2)))
      (v := .int ((n - i : Nat) : Int)) I11
      (by simp [G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn])
      (by simp [G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn]) rfl rfl
      (rvalue_binop' (v1111.live (by decide) (by omega) (by omega)).int
        ((at5 v2 (by decide) rfl).live (by decide) (by omega) (by omega)).int (sub_eval nlt hle))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let G6 := (fput G5 12 m11'.next).next
    have rb12 : m12.blocks rb = m.blocks rb := by
      rw [l12 rb rlt, e11 rb (by omega), ot11 rb (m11lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne),
        eM11 rb rlt, rb9]
    have alb12 : (m12.blocks b).alive = true := by
      rw [l12 b blt, e11 b (by omega), (sh11 b (m11lt b blt)).1, eM11 b blt, (low9 b blt).1]; exact alb
    have v10' : Val m12 G6 10 m9'.next .ptr (.ptr b (o + i) tg) :=
      ((v1010.leafCall (x := 11) (by decide) rfl (by omega) (by omega) ld11 e11)).leafOver (by decide)
        (e12 _ (by omega) (by omega))
    have pre : SpanCtorPre (.ptr rb ro rt) (.ptr b (o + i) tg) (n - i) m12 [.ptr rb ro rt, .ptr b (o + i) tg, .int (n - i : Nat)] :=
      ⟨I12.fresh, rfl, canWrite_of_block_eq rb12 w, fun b' o' t' e => by cases e; rw [rb12]; exact fits _ _ _ rfl,
        by omega, Or.inr ⟨b, o + i, tg, rfl, alb12⟩⟩
    obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k11) I12 rlt
      (by simp [G6, G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn])
      (by simp [G6, G5, G4, G3, G2, G1, G, F7, F6, F5, F4, fr, scSubFn])
      (operands_cons ((at5 v0 (by decide) rfl).leafOver (by decide) (e12 _ (by omega) (by omega))).operand
        (operands_cons v10'.operand (operands_cons v1212.operand operands_nil)))
      (spec_c _ _ (n - i)) found_c pre
    have hrun : P.run orc (2 + (n5 + (2 + (2 + (1 + (2 + (1 + (n9 + (2 + (n11 + (2 + j)))))))))))
        ((scSubFn nm ds gs gd gc).call m [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] k) =
        { mem := M', made := kk, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run4, run_add, run5, run_add, run6, run_add, run7, run_add, run_one, st8,
        run_add, run8, run_add, run_one, st9, run_add, run9, run_add, run10, run_add, run11, run_add, run12]
      exact hr
    exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by
      rw [hrun]; rw [Int.ofNat_sub hle] at rd2; exact ⟨hle, rd1, rd2, W⟩⟩
  · have v7' : Val m7 F7 7 m6.next (.int ⟨64, true⟩) (.int 0) := by rwa [ite_eq_right hle] at v77
    have st8 : P.step orc { mem := m7, made := k5, stack := [F7], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F7, F6, F5, F4, fr, scSubFn]) v7'.int
    have st9 : P.step orc { mem := m7, made := k5, stack := [F7.jump 1], status := .running } =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .trap } :=
      step_trap' (by simp [F7, F6, F5, F4, fr, scSubFn]; rfl)
    have hrun : P.run orc (2 + (n5 + (2 + (2 + 2))))
        ((scSubFn nm ds gs gd gc).call m [.ptr rb ro rt, .ptr tb toff tt, .int i, .int (2 ^ 64 - 1)] k) =
        { mem := m7, made := k5, stack := [F7.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run4, run_add, run5, run_add, run6, run_add, run7, run_two, st8, st9]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I7.keeps.all⟩

/-! ## The spans' leaves in `TbcHeap.Lowered.DsInt.program` -/

theorem cfound_size : program.find sizeFn_6.name = some sizeFn_6 := by decide +kernel
theorem cfound_data : program.find dataFn_9.name = some dataFn_9 := by decide +kernel
theorem cfound_data' : program.find dataFn_6.name = some dataFn_6 := by decide +kernel
theorem cfound_ctor : program.find spanFn_8.name = some spanFn_8 := by decide +kernel
theorem cfound_ta : program.find to_addressFn_4.name = some to_addressFn_4 := by decide +kernel
theorem cfound_raw : program.find __to_addressFn_4.name = some __to_addressFn_4 := by decide +kernel
/-- `size()` of a `span<const char>`. -/
theorem cspanSize_shape : ∀ r n, Triple program sizeFn_6 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core program sizeFn_6 rfl rfl rfl
/-- `size()` of a `span<char>`. -/
theorem spanSize_shape : ∀ r n, Triple program sizeFn_7 (SpanSizePre r n) (LeafSizeShapePost n r) :=
  leaf_size_core program sizeFn_7 rfl rfl rfl
/-- `data()` of a `span<const char>`. -/
theorem cspanData_shape : ∀ r p n, Triple program dataFn_9 (ViewPre r p n) (LeafDataPost p r) :=
  leaf_dataShape program dataFn_9 rfl rfl rfl
/-- `data()` of a `span<char>`. -/
theorem spanData_shape : ∀ r p n, Triple program dataFn_6 (ViewPre r p n) (LeafDataPost p r) :=
  leaf_dataShape program dataFn_6 rfl rfl rfl

/-- `std::span<const char>(const char*, size_t)`. -/
theorem cspanCtor_program : ∀ r p n, Triple program spanFn_8 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core program spanFn_8.name spanFn_8.display to_addressFn_4.name to_addressFn_4 cfound_ta
    (leaf_toAddr_core program to_addressFn_4.name to_addressFn_4.display __to_addressFn_4.name __to_addressFn_4 cfound_raw
      (leaf_id_core program __to_addressFn_4.name __to_addressFn_4.display))
/-- `std::span<char>(char*, size_t)`. -/
theorem spanCtor_program : ∀ r p n, Triple program spanFn_7 (SpanCtorPre r p n) (SpanCtorPost r p n) :=
  leaf_spanCtor_core program spanFn_7.name spanFn_7.display to_addressFn_3.name to_addressFn_3 found_to_addressFn_3
    (leaf_toAddr_core program to_addressFn_3.name to_addressFn_3.display __to_addressFn_3.name __to_addressFn_3 found_toAddressRawFn_3
      (leaf_id_core program __to_addressFn_3.name __to_addressFn_3.display))

/-- `first(count)` of a `span<const char>`. -/
theorem cspanFirst_program (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) :
    Triple program firstFn_2 (FirstPre r t b o tg n c) (FirstPost r b o tg n c) :=
  first_core program firstFn_2.name firstFn_2.display sizeFn_6.name dataFn_9.name spanFn_8.name sizeFn_6 dataFn_9 spanFn_8
    cfound_size cfound_data cfound_ctor cspanSize_shape cspanData_shape cspanCtor_program r t b o tg n c
/-- `first(count)` of a `span<char>`. -/
theorem spanFirst_program (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) :
    Triple program firstFn (FirstPre r t b o tg n c) (FirstPost r b o tg n c) :=
  first_core program firstFn.name firstFn.display sizeFn_7.name dataFn_6.name spanFn_7.name sizeFn_7 dataFn_6 spanFn_7
    found_sizeFn_5 cfound_data' found_spanFn_5 spanSize_shape spanData_shape spanCtor_program r t b o tg n c
/-- `subspan(offset)` of a `span<const char>`. -/
theorem cspanSub_program (r t : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program subspanFn_3 (SubPre r t b o tg n i) (SubPost r b o tg n i) :=
  sub_core program subspanFn_3.name subspanFn_3.display sizeFn_6.name dataFn_9.name spanFn_8.name sizeFn_6 dataFn_9 spanFn_8
    cfound_size cfound_data cfound_ctor cspanSize_shape cspanData_shape cspanCtor_program r t b o tg n i
/-- `subspan(offset)` of a `span<char>`. -/
theorem spanSub_program (r t : Value) (b o : Nat) (tg : Tag) (n i : Nat) :
    Triple program subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i) :=
  sub_core program subspanFn_2.name subspanFn_2.display sizeFn_7.name dataFn_6.name spanFn_7.name sizeFn_7 dataFn_6 spanFn_7
    found_sizeFn_5 cfound_data' found_spanFn_5 spanSize_shape spanData_shape spanCtor_program r t b o tg n i
/-- `operator[](i)` of a `span<const char>`. -/
theorem cspanIndex_program : ∀ r b o tg n i,
    Triple program operator__Fn_8 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r) :=
  leaf_index_core program operator__Fn_8.name operator__Fn_8.display sizeFn_6.name 1 sizeFn_6 cfound_size cspanSize_shape
/-- `operator[](i)` of a `span<char>`. -/
theorem spanIndex_program : ∀ r b o tg n i,
    Triple program operator__Fn_5 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r) :=
  leaf_index_core program operator__Fn_5.name operator__Fn_5.display sizeFn_7.name 1 sizeFn_7 found_sizeFn_5 spanSize_shape
end Spans


section Last
open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval add_eval)
open TbcHeap.Flow (wrap64)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range' fput

/-! ## `std::span<const char>::last(count)` -/

theorem wrap64s {x : Int} (h1 : -2 ^ 63 ≤ x) (h2 : x < 2 ^ 63) : (⟨64, true⟩ : IntTy).wrap x = x := by
  simp only [IntTy.wrap]
  exact Int.bmod_eq_of_le (by omega) (by omega)

/-- `0 - count` in a `ptrdiff_t`. -/
theorem neg_eval {c : Nat} (hc : c < 2 ^ 63) :
    TbcCore.BinOp.eval .sub ⟨64, true⟩ 0 c = .ok (-(c : Int)) := by
  simp only [TbcCore.BinOp.eval]
  rw [wrap64s (x := 0) (by omega) (by omega), wrap64s (x := c) (by omega) (by omega), Int.zero_sub,
    wrap64s (by omega) (by omega)]

/-- `p - c` within a live block. -/
theorem offset_back {m : Mem} {b off c : Nat} {t : Tag} (al : (m.blocks b).alive = true) (hc : c ≤ off)
    (le : off ≤ (m.blocks b).size) : m.offset (.ptr b off t) (-(c : Int)) 1 = .ok (.ptr b (off - c) t) := by
  simp only [Mem.offset]
  rw [ite_eq_left ⟨al, by omega, by omega⟩]
  congr 2
  omega

/-- What `last(count)` needs: as `first`, and a count that fits a `ptrdiff_t`, as `p - count` computes. -/
def LastPre (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) (m : Mem) (vs : List Value) : Prop :=
  FirstPre r t b o tg n c m vs ∧ c < 2 ^ 63

theorem last_core (P : Program) (nm ds gs gd gc : String) (hs hd hc : Func)
    (found_s : P.find gs = some hs) (found_d : P.find gd = some hd) (found_c : P.find gc = some hc)
    (spec_s : ∀ r n, Triple P hs (SpanSizePre r n) (LeafSizeShapePost n r))
    (spec_d : ∀ r p n, Triple P hd (ViewPre r p n) (LeafDataPost p r))
    (spec_c : ∀ r p n, Triple P hc (SpanCtorPre r p n) (SpanCtorPost r p n)) (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) :
    Triple P (scLastFn nm ds gs gd gc) (LastPre r t b o tg n c) (LastPost r b o tg n c) := by
  intro orc m vs k ⟨⟨fresh, hvs, clt, w, fits, can, rp, rn, nlt, alb, fitb, ap⟩, c63⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  obtain ⟨tb, toff, tt, rfl⟩ := can.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have tlt : tb < m.next := fresh.lt_of_canRead can
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have ne : tb ≠ rb := ap _ _ _ _ _ _ rfl rfl
  have acc : (scLastFn nm ds gs gd gc).accepts [.ptr rb ro rt, .ptr tb toff tt, .int c] = true := by
    simp [Func.accepts, scLastFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let mE := (m.allocLocals (scLastFn nm ds gs gd gc).locals [.ptr rb ro rt, .ptr tb toff tt, .int c]).1
  let fr := entry (scLastFn nm ds gs gd gc) m
  have nextE : mE.next = m.next + 12 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr tb toff tt) := enter_param rfl rfl
  have v2 : Val mE fr 2 (m.next + 2) u64 (.int c) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  -- `live 3`, `count` into it.
  obtain ⟨m3, run3, v33, I3, e3, l3, n3, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k) (fr := fr) (x := 3)
    (b := m.next + 3) (ty := u64) (rv := .use (.copy (.var 2))) (v := .int c) I0
    (by simp [fr, scLastFn]) (by simp [fr, scLastFn]) rfl rfl
    (rvalue_use (v2.live (by decide) (by omega) (by omega)).operand) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  let F3 := (fput fr 3 mE.next).next
  have v13 : Val m3 F3 1 (m.next + 1) .ptr (.ptr tb toff tt) := v1.leafOver (by decide) (e3 _ (by omega) (by omega))
  have v03 : Val m3 F3 0 (m.next + 0) .ptr (.ptr rb ro rt) := v0.leafOver (by decide) (e3 _ (by omega) (by omega))
  have v23 : Val m3 F3 2 (m.next + 2) u64 (.int c) := v2.leafOver (by decide) (e3 _ (by omega) (by omega))
  -- `live 4`, `size()` into it.
  let M4 := (m3.endBlock (m.next + 4)).alloc (Blk.fresh .«local» u64.width)
  have lowM4 : ∀ b', b' < m.next → M4.blocks b' = m.blocks b' := fun b' lt => by
    rw [leaf_live_low (by omega) (by omega), l3 b' lt, enter_low lt]
  obtain ⟨n4, k4, w4, m4, m4', run4, post4, v44, I4, e4, x4⟩ := leaf_live_call (P := P) (o := orc) (k := k)
    (fr := F3) (x := 4) (b := m.next + 4) (ty := u64) I3
    (by simp [F3, fr, scLastFn]) (by simp [F3, fr, scLastFn]) rfl (by simp [F3, fr, scLastFn]) rfl
    (operands_cons (v13.live (by decide) (by omega) (by omega)).operand operands_nil)
    (spec_s (.ptr tb toff tt) n) found_s
    ⟨(I3.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM4 tb tlt) can,
      by rw [Value.shift, read_of_block_eq (lowM4 tb tlt)]; exact rn⟩ id (leaf_shape_keeps nlt)
  obtain ⟨rfl, ld4, sh4, ot4⟩ := post4
  let F4 := (fput F3 4 m3.next).next
  have u4 := ld4.next
  simp only [M4, Mem.alloc_next, Mem.endBlock_next] at u4
  rw [← x4] at u4
  have m4lt : ∀ b', b' < m.next → b' < M4.next := fun b' lt => by simp [M4]; omega
  have rb4 : m4'.blocks rb = m.blocks rb := by
    rw [e4 rb (by omega), ot4 rb (m4lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM4 rb rlt]
  have al4 : ∀ b', b' < m.next → (m4'.blocks b').alive = (m.blocks b').alive ∧
      (m4'.blocks b').size = (m.blocks b').size := fun b' lt => by
    rw [e4 b' (by omega), (sh4 b' (m4lt b' lt)).1, (sh4 b' (m4lt b' lt)).2, lowM4 b' lt]; exact ⟨rfl, rfl⟩
  have tr4 : ∀ o' t' ty, m4'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
    rw [read_of_block_eq (e4 tb (by omega)), ld4.read tb o' t' ty (m4lt tb tlt), read_of_block_eq (lowM4 tb tlt)]
  have tc4 : m4'.CanRead (.ptr tb toff tt) :=
    canRead_of_block_eq (e4 tb (by omega)) (ld4.can tb toff tt (m4lt tb tlt) (canRead_of_block_eq (lowM4 tb tlt) can))
  have call4 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m3 F3 x c' ty v → x ≠ 4 → c' ≠ m.next + 4 →
      c' < m3.next → Val m4' F4 x c' ty v := fun h hx h1 h2 =>
    h.leafCall (x := 4) hx rfl h1 h2 ld4 e4
  -- `live 5`, `count <= size()`; `live 6`, its cast.
  obtain ⟨m5, run5, v55, I5, e5, l5, n5, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k4) (fr := F4) (x := 5)
    (b := m.next + 5) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 4)))
    (v := .int (if c ≤ n then 1 else 0)) I4
    (by simp [F4, F3, fr, scLastFn]) (by simp [F4, F3, fr, scLastFn]) rfl rfl
    (rvalue_binop' ((call4 v33 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).int
      (v44.live (by decide) (by omega) (by omega)).int (le_eval clt nlt)) (by split <;> rfl)
  let F5 := (fput F4 5 m4'.next).next
  obtain ⟨m6, run6, v66, I6, e6, l6, n6, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k4) (fr := F5) (x := 6)
    (b := m.next + 6) (ty := .int ⟨64, true⟩) (rv := .cast ⟨64, true⟩ (.copy (.var 5)))
    (v := .int (if c ≤ n then 1 else 0)) I5
    (by simp [F5, F4, F3, fr, scLastFn]) (by simp [F5, F4, F3, fr, scLastFn]) rfl rfl
    (rvalue_cast_eq (v55.live (by decide) (by omega) (by omega)).int (by split <;> rfl)) (by split <;> rfl)
  let F6 := (fput F5 6 m5.next).next
  have over56 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m4' F4 x c' ty v → x ≠ 5 → x ≠ 6 →
      c' ≠ m.next + 5 → c' ≠ m.next + 6 → c' < m4'.next → Val m6 F6 x c' ty v := fun h x5 x6 c5 c6 lt =>
    (h.leafOver x5 (e5 _ c5 (by omega))).leafOver x6 (e6 _ c6 (by omega))
  have low6 : ∀ b', b' < m.next → m6.blocks b' = m4'.blocks b' := fun b' lt => by rw [l6 b' lt, l5 b' lt]
  by_cases hle : c ≤ n
  · -- In range: `std::span(data(), count)`.
    have v6' : Val m6 F6 6 m5.next (.int ⟨64, true⟩) (.int 1) := by rwa [ite_eq_left hle] at v66
    have st7 : P.step orc { mem := m6, made := k4, stack := [F6], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 2], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F6, F5, F4, F3, fr, scLastFn]) v6'.int
    let F7 := F6.jump 2
    have I7 : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m6 F7.locals :=
      I6.weaken (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)
    have v17 : Val m6 F7 1 (m.next + 1) .ptr (.ptr tb toff tt) :=
      (over56 (call4 v13 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    have v07 : Val m6 F7 0 (m.next + 0) .ptr (.ptr rb ro rt) :=
      (over56 (call4 v03 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    have v27 : Val m6 F7 2 (m.next + 2) u64 (.int c) :=
      (over56 (call4 v23 (by decide) (by omega) (by omega)) (by decide) (by decide) (by omega) (by omega)
        (by omega)).jump 2
    let M8 := (m6.endBlock (m.next + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
    have lowM8 : ∀ b', b' < m.next → M8.blocks b' = m4'.blocks b' := fun b' lt => by
      rw [leaf_live_low (by omega) (by omega), low6 b' lt]
    obtain ⟨n8, k8, w8, m8, m8', run8, post8, v78, I8, e8, x8⟩ := leaf_live_call (P := P) (o := orc) (k := k4)
      (fr := F7) (x := 7) (b := m.next + 7) (ty := .ptr) I7
      (by simp [F7, F6, F5, F4, F3, fr, scLastFn]) (by simp [F7, F6, F5, F4, F3, fr, scLastFn]) rfl
      (by simp [F7, F6, F5, F4, F3, fr, scLastFn]) rfl
      (operands_cons (v17.live (by decide) (by omega) (by omega)).operand operands_nil)
      (spec_d (.ptr tb toff tt) (.ptr b o tg) n) found_d
      ⟨(I6.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM8 tb tlt) tc4,
        by rw [read_of_block_eq (lowM8 tb tlt), tr4]; exact rp,
        by rw [Value.shift, read_of_block_eq (lowM8 tb tlt), tr4]; exact rn⟩ id (leaf_data_keeps rfl)
    obtain ⟨rfl, ld8, sh8, ot8⟩ := post8
    let F8 := (fput F7 7 m6.next).next
    have u8 := ld8.next
    simp only [M8, Mem.alloc_next, Mem.endBlock_next] at u8
    rw [← x8] at u8
    have m8lt : ∀ b', b' < m.next → b' < M8.next := fun b' lt => by simp [M8]; omega
    have rb8 : m8'.blocks rb = m.blocks rb := by
      rw [e8 rb (by omega), ot8 rb (m8lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM8 rb rlt, rb4]
    have alb8 : (m8'.blocks b).alive = true := by
      rw [e8 b (by omega), (sh8 b (m8lt b blt)).1, lowM8 b blt, (al4 b blt).1]; exact alb
    have call8 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m6 F7 x c' ty v → x ≠ 7 → c' ≠ m.next + 7 →
        c' < m6.next → Val m8' F8 x c' ty v := fun h hx h1 h2 =>
      h.leafCall (x := 7) hx rfl h1 h2 ld8 e8
    have tr8 : ∀ o' t' ty, m8'.read (.ptr tb o' t') ty = m.read (.ptr tb o' t') ty := fun o' t' ty => by
      rw [read_of_block_eq (e8 tb (by omega)), ld8.read tb o' t' ty (m8lt tb tlt), read_of_block_eq (lowM8 tb tlt), tr4]
    have tc8 : m8'.CanRead (.ptr tb toff tt) :=
      canRead_of_block_eq (e8 tb (by omega)) (ld8.can tb toff tt (m8lt tb tlt) (canRead_of_block_eq (lowM8 tb tlt) tc4))
    have al8 : ∀ b', b' < m.next → (m8'.blocks b').alive = (m.blocks b').alive ∧
        (m8'.blocks b').size = (m.blocks b').size := fun b' lt => by
      rw [e8 b' (by omega), (sh8 b' (m8lt b' lt)).1, (sh8 b' (m8lt b' lt)).2, lowM8 b' lt]; exact al4 b' lt
    -- `live 8`, `size()` into it.
    let M9 := (m8'.endBlock (m.next + 8)).alloc (Blk.fresh .«local» u64.width)
    have lowM9 : ∀ b', b' < m.next → M9.blocks b' = m8'.blocks b' := fun b' lt => leaf_live_low (by omega) (by omega)
    obtain ⟨n9, k9, w9, m9, m9', run9, post9, v89, I9, e9, x9⟩ := leaf_live_call (P := P) (o := orc) (k := k8)
      (fr := F8) (x := 8) (b := m.next + 8) (ty := u64) I8
      (by simp [F8, F7, F6, F5, F4, F3, fr, scLastFn]) (by simp [F8, F7, F6, F5, F4, F3, fr, scLastFn]) rfl
      (by simp [F8, F7, F6, F5, F4, F3, fr, scLastFn]) rfl
      (operands_cons ((call8 v17 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).operand
        operands_nil)
      (spec_s (.ptr tb toff tt) n) found_s
      ⟨(I8.fresh.endBlock _).alloc _, rfl, canRead_of_block_eq (lowM9 tb tlt) tc8,
        by rw [Value.shift, read_of_block_eq (lowM9 tb tlt), tr8]; exact rn⟩ id (leaf_shape_keeps nlt)
    obtain ⟨rfl, ld9, sh9, ot9⟩ := post9
    let F9 := (fput F8 8 m8'.next).next
    have u9 := ld9.next
    simp only [M9, Mem.alloc_next, Mem.endBlock_next] at u9
    rw [← x9] at u9
    have m9lt : ∀ b', b' < m.next → b' < M9.next := fun b' lt => by simp [M9]; omega
    have al9 : ∀ b', b' < m.next → (m9'.blocks b').alive = (m.blocks b').alive ∧
        (m9'.blocks b').size = (m.blocks b').size := fun b' lt => by
      rw [e9 b' (by omega), (sh9 b' (m9lt b' lt)).1, (sh9 b' (m9lt b' lt)).2, lowM9 b' lt]; exact al8 b' lt
    have rb9 : m9'.blocks rb = m.blocks rb := by
      rw [e9 rb (by omega), ot9 rb (m9lt rb rlt) (fun _ _ _ e => by cases e; exact Ne.symm ne), lowM9 rb rlt, rb8]
    have call9 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m8' F8 x c' ty v → x ≠ 8 → c' ≠ m.next + 8 →
        c' < m8'.next → Val m9' F9 x c' ty v := fun h hx h1 h2 =>
      h.leafCall (x := 8) hx rfl h1 h2 ld9 e9
    -- `live 9`, `data() + size()` into it.
    obtain ⟨m10, run10, v910, I10, e10, l10, n10, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k9) (fr := F9)
      (x := 9) (b := m.next + 9) (ty := .ptr) (rv := .offset (.copy (.var 7)) (.copy (.var 8)) 1)
      (v := .ptr b (o + n) tg) I9
      (by simp [F9, F8, F7, F6, F5, F4, F3, fr, scLastFn]) (by simp [F9, F8, F7, F6, F5, F4, F3, fr, scLastFn])
      rfl rfl
      (rvalue_offset' ((call9 v78 (by decide) (by omega) (by omega)).live (by decide) (by omega) (by omega)).operand
        (v89.live (by decide) (by omega) (by omega)).int
        (offset_in n (by rw [leaf_live_low (by omega) (by omega), (al9 b blt).1]; exact alb)
          (by rw [leaf_live_low (by omega) (by omega), (al9 b blt).2]; omega))) rfl
    let F10 := (fput F9 9 m9'.next).next
    -- `live 10`, `0 - count` into it.
    obtain ⟨m11, run11, v1011, I11, e11, l11, n11, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k9) (fr := F10)
      (x := 10) (b := m.next + 10) (ty := .int ⟨64, true⟩) (rv := .binop .sub ⟨64, true⟩ (.const 0) (.copy (.var 2)))
      (v := .int (-(c : Int))) I10
      (by simp [F10, F9, F8, F7, F6, F5, F4, F3, fr, scLastFn]) (by simp [F10, F9, F8, F7, F6, F5, F4, F3, fr, scLastFn])
      rfl rfl
      (rvalue_binop' (int_const 0)
        ((((call9 (call8 v27 (by decide) (by omega) (by omega)) (by decide) (by omega) (by omega)).leafOver (by decide)
          (e10 _ (by omega) (by omega))).live (by decide) (by omega) (by omega)).int) (neg_eval c63))
      (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    let F11 := (fput F10 10 m10.next).next
    -- `live 11`, `data() + size() - count` into it.
    obtain ⟨m12, run12, v1112, I12, e12, l12, n12, -⟩ := leaf_live_assign (P := P) (o := orc) (k := k9) (fr := F11)
      (x := 11) (b := m.next + 11) (ty := .ptr) (rv := .offset (.copy (.var 9)) (.copy (.var 10)) 1)
      (v := .ptr b (o + n - c) tg) I11
      (by simp [F11, F10, F9, F8, F7, F6, F5, F4, F3, fr, scLastFn])
      (by simp [F11, F10, F9, F8, F7, F6, F5, F4, F3, fr, scLastFn]) rfl rfl
      (rvalue_offset' ((v910.leafOver (by decide) (e11 _ (by omega) (by omega))).live (by decide) (by omega) (by omega)).operand
        (v1011.live (by decide) (by omega) (by omega)).int
        (offset_back (by rw [leaf_live_low (by omega) (by omega), l11 b blt, l10 b blt, (al9 b blt).1]; exact alb) (by omega)
          (by rw [leaf_live_low (by omega) (by omega), l11 b blt, l10 b blt, (al9 b blt).2]; omega))) rfl
    let F12 := (fput F11 11 m11.next).next
    have rb12 : m12.blocks rb = m.blocks rb := by rw [l12 rb rlt, l11 rb rlt, l10 rb rlt, rb9]
    have alb12 : (m12.blocks b).alive = true := by rw [l12 b blt, l11 b blt, l10 b blt, (al9 b blt).1]; exact alb
    have mv12 : ∀ {x c' : Nat} {ty : MemTy} {v : Value}, Val m6 F7 x c' ty v → x < 7 → c' < m6.next → c' < m.next + 7 →
        Val m12 F12 x c' ty v := fun h hx h1 h2 =>
      (((call9 (call8 h (by omega) (by omega) h1) (by omega) (by omega) (by omega)).leafOver (by omega)
        (e10 _ (by omega) (by omega))).leafOver (by omega) (e11 _ (by omega) (by omega))).leafOver (by omega)
        (e12 _ (by omega) (by omega))
    have I12' : Inv [(.ptr rb ro rt, 16)] (fun _ => False) m m12 F12.locals := I12
    have pre : SpanCtorPre (.ptr rb ro rt) (.ptr b (o + n - c) tg) c m12 [.ptr rb ro rt, .ptr b (o + n - c) tg, .int c] :=
      ⟨I12.fresh, rfl, canWrite_of_block_eq rb12 w, fun b' o' t' e => by cases e; rw [rb12]; exact fits _ _ _ rfl, clt,
        Or.inr ⟨b, o + n - c, tg, rfl, alb12⟩⟩
    obtain ⟨j, M', kk, hr, rd1, rd2, W⟩ := leaf_view_tail (orc := orc) (k := k9) I12' rlt
      (by simp [F12, F11, F10, F9, F8, F7, F6, F5, F4, F3, fr, scLastFn])
      (by simp [F12, F11, F10, F9, F8, F7, F6, F5, F4, F3, fr, scLastFn])
      (operands_cons (mv12 v07 (by decide) (by omega) (by omega)).operand
        (operands_cons v1112.operand (operands_cons (mv12 v27 (by decide) (by omega) (by omega)).operand
          operands_nil)))
      (spec_c _ _ c) found_c pre
    have hrun : P.run orc (2 + (n4 + (2 + (2 + (1 + (n8 + (n9 + (2 + (2 + (2 + j))))))))))
        ((scLastFn nm ds gs gd gc).call m [.ptr rb ro rt, .ptr tb toff tt, .int c] k) =
        { mem := M', made := kk, stack := [], status := .ret none } := by
      rw [enter_call k acc, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_add, run_one, st7,
        run_add, run8, run_add, run9, run_add, run10, run_add, run11, run_add, run12]
      exact hr
    have eo : o + n - c = o + (n - c) := by omega
    rw [eo] at rd1
    exact ⟨_, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, by rw [hrun]; exact ⟨hle, rd1, rd2, W⟩⟩
  · -- Out of range: the hardened check traps.
    have v6' : Val m6 F6 6 m5.next (.int ⟨64, true⟩) (.int 0) := by rwa [ite_eq_right hle] at v66
    have st7 : P.step orc { mem := m6, made := k4, stack := [F6], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .running } :=
      step_branch' (yes := 2) (no := 1) (by simp [F6, F5, F4, F3, fr, scLastFn]) v6'.int
    have st8 : P.step orc { mem := m6, made := k4, stack := [F6.jump 1], status := .running } =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .trap } :=
      step_trap' (by simp [F6, F5, F4, F3, fr, scLastFn]; rfl)
    have hrun : P.run orc (2 + (n4 + (2 + (2 + 2)))) ((scLastFn nm ds gs gd gc).call m [.ptr rb ro rt, .ptr tb toff tt, .int c] k) =
        { mem := m6, made := k4, stack := [F6.jump 1], status := .trap } := by
      rw [enter_call k acc, run_add, run3, run_add, run4, run_add, run5, run_add, run6, run_two, st7, st8]
    refine ⟨_, .trap, by rw [hrun]; exact ⟨List.cons_ne_nil _ _, rfl⟩, ?_⟩
    rw [hrun]
    exact ⟨by omega, I6.keeps.all⟩



/-- `last(count)` of a `span<const char>`. -/
theorem cspanLast_program (r t : Value) (b o : Nat) (tg : Tag) (n c : Nat) :
    Triple program lastFn (LastPre r t b o tg n c) (LastPost r b o tg n c) :=
  last_core program lastFn.name lastFn.display sizeFn_6.name dataFn_9.name spanFn_8.name sizeFn_6 dataFn_9 spanFn_8
    cfound_size cfound_data cfound_ctor cspanSize_shape cspanData_shape cspanCtor_program r t b o tg n c
end Last


section Words
open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Flow (Reach Reach.one Reach.trans Reach.done holds64 operands_cons operands_nil)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## Words of bytes

`readWord` copies `w` bytes into a word with `memcpy`, and `writeWord` copies a word's `w` bytes out: the
word whose bytes, little endian, are the `char`s `x 0`, ..., `x (w - 1)`. -/

/-- The unsigned number whose `w` bytes, little endian, are those of the `char`s `x 0`, ..., `x (w - 1)`. -/
def wordOf : Nat → (Nat → Int) → Nat
  | 0, _ => 0
  | w + 1, x => (x 0 % 256).toNat + 256 * wordOf w (fun r => x (r + 1))

theorem wordOf_lt : ∀ (w : Nat) (x : Nat → Int), wordOf w x < 256 ^ w
  | 0, _ => by simp [wordOf]
  | w + 1, x => by
    have := wordOf_lt w (fun r => x (r + 1))
    have h : (x 0 % 256).toNat < 256 := by omega
    simp only [wordOf, Nat.pow_succ]
    omega

/-- Byte `r` of the word: that of `x r`. -/
theorem wordOf_digit : ∀ (w : Nat) (x : Nat → Int) (r : Nat), r < w → wordOf w x / 256 ^ r % 256 = (x r % 256).toNat
  | 0, _, _, h => absurd h (Nat.not_lt_zero _)
  | w + 1, x, 0, _ => by simp only [wordOf, Nat.pow_zero, Nat.div_one]; omega
  | w + 1, x, r + 1, h => by
    have ih := wordOf_digit w (fun r => x (r + 1)) r (by omega)
    simp only [wordOf]
    rw [Nat.pow_succ', ← Nat.div_div_eq_div_mul, show ((x 0 % 256).toNat + 256 * wordOf w fun r => x (r + 1)) / 256 =
      wordOf w (fun r => x (r + 1)) by omega]
    exact ih

/-- `w` `char`s that read make the unsigned word of their bytes, little endian. -/
theorem read_wordOf {m : Mem} {b o : Nat} {t : Tag} (ty : IntTy) (w : Nat) (hw : (MemTy.int ty).width = w)
    (us : ty.signed = false) (hbits : ty.bits = 8 * w) (w1 : 1 ≤ w) {x : Nat → Int}
    (h : ∀ r < w, m.read (.ptr b (o + r) t) i8 = some (.int (x r))) :
    m.read (.ptr b o t) (.int ty) = some (.int (wordOf w x)) := by
  have hb : ∀ r < w, (m.blocks b).bytes (o + r) = some (.int (x r % 256).toNat) := fun r hr =>
    (bits_byte_of_read (h r hr)).2.2
  obtain ⟨al, sz, -⟩ := bits_byte_of_read (h (w - 1) (by omega))
  have hi : (m.blocks b).intAt o w = some (wordOf w x / 256 ^ 0 % 256 ^ w) := by
    refine Blk.intAt_digits w fun i hi => ?_
    rw [hb i hi, Nat.zero_add, wordOf_digit w x i hi]
  have e : wordOf w x / 256 ^ 0 % 256 ^ w = wordOf w x := by
    rw [Nat.pow_zero, Nat.div_one]; exact Nat.mod_eq_of_lt (wordOf_lt w x)
  rw [e] at hi
  have lt := wordOf_lt w x
  have q : (256 : Nat) ^ w = 2 ^ ty.bits := by rw [hbits, Nat.pow_mul]
  have hh : ty.holds (wordOf w x : Int) = true := by
    simp only [TbcCore.IntTy.holds, us, Bool.false_eq_true, ite_false, Bool.and_eq_true, decide_eq_true_eq]
    refine ⟨Int.natCast_nonneg _, ?_⟩
    have : wordOf w x < 2 ^ ty.bits := by rw [← q]; exact lt
    exact_mod_cast this
  show (if (m.blocks b).alive = true ∧ o + (MemTy.int ty).width ≤ (m.blocks b).size then (m.blocks b).get o (.int ty)
    else none) = _
  rw [ite_eq_left ⟨al, by rw [hw]; omega⟩]
  show ((m.blocks b).intAt o (MemTy.int ty).width).bind (ty.ofBytes (MemTy.int ty).width) = _
  rw [hw, hi, Option.bind_some]
  unfold TbcCore.IntTy.ofBytes
  simp only [us, Bool.false_eq_true, false_and, ite_false]
  rw [ite_eq_left hh]

/-- A `char`'s byte, read back as a `char`. -/
theorem wrap8_byte {z : Int} (h1 : -128 ≤ z) (h2 : z < 128) : (⟨8, true⟩ : IntTy).wrap ((z % 256).toNat : Int) = z := by
  simp only [IntTy.wrap, ite_true]
  rw [Int.toNat_of_nonneg (Int.emod_nonneg z (by decide))]
  show Int.bmod (z % ((256 : Nat) : Int)) 256 = z
  rw [Int.emod_bmod]
  exact Int.bmod_eq_of_le (by omega) (by omega)

/-- The bytes of a word of `char`s read back as them. -/
theorem read_bytes_of_word {m : Mem} {b o : Nat} {t : Tag} (ty : IntTy) (w : Nat) (hw : (MemTy.int ty).width = w)
    (us : ty.signed = false) {x : Nat → Int} (hx : ∀ r < w, -128 ≤ x r ∧ x r < 128)
    (h : m.read (.ptr b o t) (.int ty) = some (.int (wordOf w x))) :
    ∀ r < w, m.read (.ptr b (o + r) t) i8 = some (.int (x r)) := by
  intro r hr
  have := read_byte_of_read (j := r) true h us (by rw [hw]; exact hr)
  rw [this]
  have e : ((wordOf w x : Nat) : Int) / 256 ^ r % 256 = ((wordOf w x / 256 ^ r % 256 : Nat) : Int) := by
    simp only [Int.natCast_emod, Int.natCast_ediv, Int.natCast_pow]; rfl
  rw [e, wordOf_digit w x r hr, wrap8_byte (hx r hr).1 (hx r hr).2]

/-! ## `readWord<Word, char>` -/

/-- `readWord<Word, char>(bytes)` of a `Word` of `bits` bits, `w` bytes, whose `first` and `data` of the span are
`gf` and `gd`. -/
def scReadFn (nm ds gf gd : String) (bits w : Nat) : Func :=
  { name := nm
    display := ds
    locals := [.val .ptr, .val (.int ⟨64, false⟩), .obj 16, .val .ptr, .val (.int ⟨bits, false⟩), .val (.int ⟨bits, false⟩), .obj 16, .val .ptr, .val .ptr]
    params := 2
    blocks :=
      [ { stmts := [.live 2, .live 3, .assign (.var 3) (.use (.addr 2)), .assign (.«at» 3 0 .ptr) (.use (.copy (.var 0))), .assign (.«at» 3 8 (.int ⟨64, false⟩)) (.use (.copy (.var 1))), .live 4, .live 5, .assign (.var 5) (.cast ⟨bits, false⟩ (.const 0)), .assign (.var 4) (.use (.copy (.var 5))), .live 6, .live 7, .assign (.var 7) (.use (.addr 6)), .call none gf [(.copy (.var 7)), (.copy (.var 3)), (.const w)], .live 8, .call (some (.var 8)) gd [(.copy (.var 7))], .call none "memcpy" [(.addr 4), (.copy (.var 8)), (.const w)], .dead 6], term := .ret (some (.copy (.var 4))), unwind := some 1 },
        { stmts := [], term := .trap "std::terminate", unwind := none } ] }

/-- What `readWord` of `w` bytes needs: a span, by value, of `n` bytes at `b`, `o`, through `tg`, which may read
them, whose first `w` read as the `char`s `x 0`, ..., `x (w - 1)` when it has `w`. -/
def WordPre (w b o : Nat) (tg : Tag) (n : Nat) (x : Nat → Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o tg, .int n] ∧ n < 2 ^ 64 ∧ (m.blocks b).alive = true ∧ o + n ≤ (m.blocks b).size ∧
    m.CanRead (.ptr b o tg) ∧ (w ≤ n → ∀ r < w, m.read (.ptr b (o + r) tg) i8 = some (.int (x r)))

/-- It returns the word of the `w` bytes and only loads; it traps when the span has fewer, as libc++'s hardened
`first` does. -/
def WordPost (w n : Nat) (x : Nat → Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => w ≤ n ∧ v = .int (wordOf w x) ∧ Loads m m'
  | .trap, m' => n < w ∧ KeepsAll m.next m m'
  | _, _ => False

theorem zero_admits (bits : Nat) : (MemTy.int ⟨bits, false⟩).admits (.int ((0 : Nat) : Int)) = true := by
  simp [MemTy.admits, TbcCore.IntTy.holds]
  exact_mod_cast Nat.two_pow_pos bits

theorem wrap_zero (bits : Nat) : (⟨bits, false⟩ : IntTy).wrap 0 = 0 := by simp [IntTy.wrap]

-- adapted from TbcHeap/MapBits.lean's `readWord_correct`: any program, any width, the callees by name
set_option maxHeartbeats 4000000 in
theorem read_core (P : Program) (nm ds gf gd : String) (bits w : Nat) (hf hd : Func)
    (hw : (MemTy.int ⟨bits, false⟩).width = w) (hbits : bits = 8 * w) (w1 : 1 ≤ w) (w8 : w ≤ 8)
    (nf : P.find "memcpy" = none) (found_f : P.find gf = some hf) (found_d : P.find gd = some hd)
    (spec_f : ∀ r t b o tg n c, Triple P hf (FirstPre r t b o tg n c) (FirstPost r b o tg n c))
    (spec_d : ∀ r p n, Triple P hd (ViewPre r p n) (ViewDataPost p))
    (b o : Nat) (tg : Tag) (n : Nat) (x : Nat → Int) :
    Triple P (scReadFn nm ds gf gd bits w) (WordPre w b o tg n x) (WordPost w n x) := by
  intro orc m vs k ⟨fresh, hvs, nlt, alb, szb, crb, hx⟩
  subst hvs
  have blt : b < m.next := Nat.lt_of_not_le fun le => by rw [fresh b le] at alb; cases alb
  have acc : (scReadFn nm ds gf gd bits w).accepts [.ptr b o tg, .int n] = true := by
    simp [Func.accepts, scReadFn, MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let mE := (m.allocLocals (scReadFn nm ds gf gd bits w).locals [.ptr b o tg, .int n]).1
  let fr := entry (scReadFn nm ds gf gd bits w) m
  have nE : mE.next = N + 9 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b o tg) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE fr.locals := Inv.enter fresh
  have low0 : ∀ b', b' < N → mE.blocks b' = m.blocks b' := fun b' lt => enter_low lt
  -- `live 2`, the span by value.
  have h2 : fr.locals[2]? = some (N + 2) := by simp [fr, scReadFn, N]
  have st1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr with locals := fr.locals.set 2 mE.next }.next], status := .running } :=
    step_stmt (by simp [fr, scReadFn]) (by simp) (exec_live h2 (by simp [fr, scReadFn]))
  let m1 := (mE.endBlock (N + 2)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  let ob2 := mE.next
  have I1 : Inv [] (fun _ => False) m m1 fr1.locals := I0.live h2 _
  have own1 : m1.Own ob2 := Mem.own_alloc_fresh _ _ _
  have sz1 : (m1.blocks ob2).size = 16 := size_fresh _ _ _
  have e1 : ∀ b', b' ≠ N + 2 → b' ≠ mE.next → m1.blocks b' = mE.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr b o tg) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) u64 (.int n) := v1.live (by decide) (by omega) (by omega)
  -- `live 3`; `&span` into it.
  have h3 : fr1.locals[3]? = some (N + 3) := by simp [fr1, fr, scReadFn, N]
  have st2 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr1) (m := m1) (ty := .ptr)
    (by simp [fr1, fr, scReadFn]) h3 (by simp [fr1, fr, scReadFn])
  let m2 := (m1.endBlock (N + 3)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 3 m1.next }.next
  have I2 : Inv [] (fun _ => False) m m2 fr2.locals := I1.live h3 _
  have e2 : ∀ b', b' ≠ N + 3 → b' ≠ m1.next → m2.blocks b' = m1.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n1 : m1.next = N + 10 := by simp [m1, nE]
  have s32 : Slot m2 fr2 3 m1.next .ptr := live_slot h3 (by simp [fr1, fr, scReadFn])
  have v02 : Val m2 fr2 0 (N + 0) .ptr (.ptr b o tg) := v01.live (by decide) (by omega) (by omega)
  have v12 : Val m2 fr2 1 (N + 1) u64 (.int n) := v11.live (by decide) (by omega) (by omega)
  have own2 : m2.Own ob2 := own1.of_block_eq (e2 _ (by omega) (by omega))
  have sz2 : (m2.blocks ob2).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact sz1
  have locs2 : fr2.locals[2]? = some ob2 := by simp [fr2, fr1, fr, scReadFn, ob2]
  have opa2 : m2.operand fr2 (.addr 2) = .ok (m2, .ptr ob2 0 0) := by
    show (Res.ofOption fr2.locals[2]? >>= fun b => pure (m2, Value.ptr b 0 0)) = _
    rw [locs2]; rfl
  obtain ⟨m3, hw3, v33, o3, n3, f3, a3⟩ := s32.store (v := .ptr ob2 0 0) rfl
  have st3 : P.step orc { mem := m2, made := k, stack := [fr2], status := .running } =
      { mem := m3, made := k, stack := [fr2.next], status := .running } :=
    step_stmt (by simp [fr2, fr1, fr, scReadFn]) (by simp) (exec_assign (rvalue_use opa2) hw3)
  have I3 : Inv [] (fun _ => False) m m3 fr2.locals :=
    I2.local_ (fun b' lt => o3 b' (by omega)) (f3 I2.fresh) a3 (by omega)
  have n3' : m3.next = N + 11 := by rw [n3]; simp [m2, n1]
  have own3 : m3.Own ob2 := own2.of_block_eq (o3 _ (by omega))
  have root3 : m3.Root ob2 16 := by have := own3.root; rwa [o3 _ (by omega), sz2] at this
  -- `span.data_ = data`, `span.size_ = size`.
  let fr3 := fr2.next
  have v03 : Val m3 fr3 0 (N + 0) .ptr (.ptr b o tg) := (v02.of_block_eq (o3 _ (by omega))).next
  have v13 : Val m3 fr3 1 (N + 1) u64 (.int n) := (v12.of_block_eq (o3 _ (by omega))).next
  obtain ⟨m4, hw4, hs4, own4, rd4, sz4, n4, o4⟩ := bits_field_store (k := 0) (ty := .ptr) (v := .ptr b o tg) v33.next own3
    (by rw [o3 _ (by omega), sz2]; decide) rfl
  have st4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, scReadFn]) (by simp) (exec_assign (rvalue_use v03.operand) hw4)
  have I4 : Inv [] (fun _ => False) m m4 fr2.locals :=
    I3.local_ (fun b' lt => o4 b' (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  let fr4 := fr3.next
  have v34 : Val m4 fr4 3 m1.next .ptr (.ptr ob2 0 0) := (v33.of_block_eq (o4 _ (by omega))).next.next
  have v14 : Val m4 fr4 1 (N + 1) u64 (.int n) := (v13.of_block_eq (o4 _ (by omega))).next
  obtain ⟨m5, hw5, hs5, own5, rd5, sz5, n5, o5⟩ := bits_field_store (k := 8) (ty := u64) (v := .int n) v34 own4
    (by rw [sz4, o3 _ (by omega), sz2]; decide) ((holds64 nlt))
  have st5 : P.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
      { mem := m5, made := k, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, scReadFn]) (by simp) (exec_assign (rvalue_use v14.operand) hw5)
  have I5 : Inv [] (fun _ => False) m m5 fr2.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (I4.fresh.store hs5) (alive_store hs5) (by omega)
  have rd5' : m5.read (.ptr ob2 0 0) .ptr = some (.ptr b o tg) := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact Or.inl (by decide))]; exact rd4
  have sz5' : (m5.blocks ob2).size = 16 := by rw [sz5, sz4, o3 _ (by omega), sz2]
  have n5' : m5.next = N + 11 := by rw [n5, n4, n3']
  have low5 : ∀ b', b' < N → m5.blocks b' = m.blocks b' := fun b' lt => by
    rw [o5 _ (by omega), o4 _ (by omega), o3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega),
      low0 _ lt]
  -- `live 4`, `live 5`; `0` into both: the word.
  let fr5 := fr4.next
  have h4 : fr5.locals[4]? = some (N + 4) := by simp [fr5, fr4, fr3, fr2, fr1, fr, scReadFn, N]
  have st6 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr5) (m := m5) (ty := MemTy.int ⟨bits, false⟩)
    (by simp [fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) h4 (by simp [fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  let m6 := (m5.endBlock (N + 4)).alloc (Blk.fresh .«local» (MemTy.int ⟨bits, false⟩).width)
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 4 m5.next }.next
  have I6 : Inv [] (fun _ => False) m m6 fr6.locals := I5.live h4 _
  have e6 : ∀ b', b' ≠ N + 4 → b' ≠ m5.next → m6.blocks b' = m5.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s46 : Slot m6 fr6 4 m5.next (.int ⟨bits, false⟩) := live_slot h4 (by simp [fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  have h5 : fr6.locals[5]? = some (N + 5) := by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn, N]
  have st7 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr6) (m := m6) (ty := MemTy.int ⟨bits, false⟩)
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) h5 (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  let m7 := (m6.endBlock (N + 5)).alloc (Blk.fresh .«local» (MemTy.int ⟨bits, false⟩).width)
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 5 m6.next }.next
  have I7 : Inv [] (fun _ => False) m m7 fr7.locals := I6.live h5 _
  have n6 : m6.next = N + 12 := by simp [m6, n5']
  have e7 : ∀ b', b' ≠ N + 5 → b' ≠ m6.next → m7.blocks b' = m6.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s57 : Slot m7 fr7 5 m6.next (.int ⟨bits, false⟩) := live_slot h5 (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  have s47 : Slot m7 fr7 4 m5.next (.int ⟨bits, false⟩) := s46.live (by decide) (by omega) (by omega)
  obtain ⟨m8, hw8, v58, o8, n8, f8, a8⟩ := s57.store (v := .int ((0 : Nat) : Int)) (zero_admits bits)
  have st8 : P.step orc { mem := m7, made := k, stack := [fr7], status := .running } =
      { mem := m8, made := k, stack := [fr7.next], status := .running } :=
    step_stmt (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) (by simp)
      (exec_assign (rvalue_cast_eq (ty := ⟨bits, false⟩) (int_const 0) (wrap_zero bits)) hw8)
  have I8 : Inv [] (fun _ => False) m m8 fr7.locals :=
    I7.local_ (fun b' lt => o8 b' (by omega)) (f8 I7.fresh) a8 (by omega)
  let fr8 := fr7.next
  obtain ⟨m9, hw9, v49, o9, n9, f9, a9⟩ := ((s47.of_block_eq (o8 _ (by omega))).next : Slot m8 fr8 4 m5.next (.int ⟨bits, false⟩)).store
    (v := .int ((0 : Nat) : Int)) (zero_admits bits)
  have st9 : P.step orc { mem := m8, made := k, stack := [fr8], status := .running } =
      { mem := m9, made := k, stack := [fr8.next], status := .running } :=
    step_stmt (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) (by simp)
      (exec_assign (rvalue_use v58.next.operand) hw9)
  have I9 : Inv [] (fun _ => False) m m9 fr7.locals :=
    I8.local_ (fun b' lt => o9 b' (by omega)) (f9 I8.fresh) a9 (by omega)
  have n9' : m9.next = N + 13 := by rw [n9, n8]; simp [m7, n6]
  -- `live 6`, the span `first(8)` gives; `live 7`; `&first` into 7.
  let fr9 := fr8.next
  have h6 : fr9.locals[6]? = some (N + 6) := by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn, N]
  have st10 : P.step orc { mem := m9, made := k, stack := [fr9], status := .running } =
      { mem := (m9.endBlock (N + 6)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr9 with locals := fr9.locals.set 6 m9.next }.next], status := .running } :=
    step_stmt (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) (by simp)
      (exec_live h6 (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]))
  let m10 := (m9.endBlock (N + 6)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr10 : Frame := { fr9 with locals := fr9.locals.set 6 m9.next }.next
  let ob6 := m9.next
  have I10 : Inv [] (fun _ => False) m m10 fr10.locals := I9.live h6 _
  have own10 : m10.Own ob6 := Mem.own_alloc_fresh _ _ _
  have sz10 : (m10.blocks ob6).size = 16 := size_fresh _ _ _
  have e10 : ∀ b', b' ≠ N + 6 → b' ≠ m9.next → m10.blocks b' = m9.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have h7 : fr10.locals[7]? = some (N + 7) := by
    simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn, N]
  have st11 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr10) (m := m10) (ty := .ptr)
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) h7
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  let m11 := (m10.endBlock (N + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr11 : Frame := { fr10 with locals := fr10.locals.set 7 m10.next }.next
  have I11 : Inv [] (fun _ => False) m m11 fr11.locals := I10.live h7 _
  have n10 : m10.next = N + 14 := by simp [m10, n9']
  have e11 : ∀ b', b' ≠ N + 7 → b' ≠ m10.next → m11.blocks b' = m10.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s711 : Slot m11 fr11 7 m10.next .ptr := live_slot h7 (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  have locs11 : fr11.locals[6]? = some ob6 := by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn, ob6]
  have opa11 : m11.operand fr11 (.addr 6) = .ok (m11, .ptr ob6 0 0) := by
    show (Res.ofOption fr11.locals[6]? >>= fun b => pure (m11, Value.ptr b 0 0)) = _
    rw [locs11]; rfl
  obtain ⟨m12, hw12, v712, o12, n12, f12, a12⟩ := s711.store (v := .ptr ob6 0 0) rfl
  have st12 : P.step orc { mem := m11, made := k, stack := [fr11], status := .running } =
      { mem := m12, made := k, stack := [fr11.next], status := .running } :=
    step_stmt (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) (by simp)
      (exec_assign (rvalue_use opa11) hw12)
  have I12 : Inv [] (fun _ => False) m m12 fr11.locals :=
    I11.local_ (fun b' lt => o12 b' (by omega)) (f12 I11.fresh) a12 (by omega)
  have n12' : m12.next = N + 15 := by rw [n12]; simp [m11, n10]
  -- What the call of `first(8)` sees.
  have b12 : ∀ b', b' < N → m12.blocks b' = m.blocks b' := fun b' lt => by
    rw [o12 _ (by omega), e11 _ (by omega) (by omega), e10 _ (by omega) (by omega), o9 _ (by omega), o8 _ (by omega),
      e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), low5 _ lt]
  have q12 : m12.blocks ob2 = m5.blocks ob2 := by
    rw [o12 _ (by omega), e11 _ (by omega) (by omega), e10 _ (by omega) (by omega), o9 _ (by omega), o8 _ (by omega),
      e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)]
  have r12 : m12.blocks ob6 = m10.blocks ob6 := by rw [o12 _ (by omega), e11 _ (by omega) (by omega)]
  have own12 : m12.Own ob6 := own10.of_block_eq r12
  have own12' : m12.Own ob2 := own5.of_block_eq q12
  let fr12 := fr11.next
  have v3a : Val m5 fr5 3 m1.next .ptr (.ptr ob2 0 0) := (v34.of_block_eq (o5 _ (by omega))).next
  have v3b : Val m6 fr6 3 m1.next .ptr (.ptr ob2 0 0) := v3a.live (by decide) (by omega) (by omega)
  have v3c : Val m7 fr7 3 m1.next .ptr (.ptr ob2 0 0) := v3b.live (by decide) (by omega) (by omega)
  have v3d : Val m9 fr9 3 m1.next .ptr (.ptr ob2 0 0) :=
    ((v3c.of_block_eq (o8 _ (by omega))).next.of_block_eq (o9 _ (by omega))).next
  have v3e : Val m10 fr10 3 m1.next .ptr (.ptr ob2 0 0) := v3d.live (by decide) (by omega) (by omega)
  have v3f : Val m11 fr11 3 m1.next .ptr (.ptr ob2 0 0) := v3e.live (by decide) (by omega) (by omega)
  have v312 : Val m12 fr12 3 m1.next .ptr (.ptr ob2 0 0) := (v3f.of_block_eq (o12 _ (by omega))).next
  have v712 : Val m12 fr12 7 m10.next .ptr (.ptr ob6 0 0) := v712.next
  have s4a : Slot m10 fr10 4 m5.next (.int ⟨bits, false⟩) := v49.next.live (by decide) (by omega) (by omega) |>.toSlot
  have s4b : Slot m11 fr11 4 m5.next (.int ⟨bits, false⟩) := s4a.live (by decide) (by omega) (by omega)
  have s412 : Slot m12 fr12 4 m5.next (.int ⟨bits, false⟩) := (s4b.of_block_eq (o12 _ (by omega))).next
  have ev12 : m12.operands fr12 [.copy (.var 7), .copy (.var 3), .const w] =
      .ok (m12, [.ptr ob6 0 0, .ptr ob2 0 0, .int w]) := by
    simp only [Mem.operands, v712.operand, v312.operand, operand_const, Res.ok_bind, Res.pure_eq]
  have pre13 : FirstPre (.ptr ob6 0 0) (.ptr ob2 0 0) b o tg n w m12 [.ptr ob6 0 0, .ptr ob2 0 0, .int w] :=
    ⟨I12.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own12.root 0,
      fun _ _ _ e => by cases e; rw [r12, sz10]; decide, own12'.root.canRead 0,
      by rw [read_of_block_eq q12]; exact rd5', by rw [Mem.read_shift, read_of_block_eq q12]; exact rd5, nlt,
      by rw [b12 b blt]; exact alb, by rw [b12 b blt]; exact szb,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  have R12 : Reach P orc ((scReadFn nm ds gf gd bits w).call m [.ptr b o tg, .int n] k)
      { mem := m12, made := k, stack := [fr12], status := .running } :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6)
      |>.trans (Reach.one st7) |>.trans (Reach.one st8) |>.trans (Reach.one st9)
      |>.trans (Reach.one st10) |>.trans (Reach.one st11) |>.trans (Reach.one st12)
  obtain ⟨n13, r13, m13, hp13, ha13⟩ := call_rule (o := orc)
    (s := { mem := m12, made := k, stack := [fr12], status := .running })
    (dest := none) (spec_f (.ptr ob6 0 0) (.ptr ob2 0 0) b o tg n w) rfl rfl
    (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) ev12
    found_f pre13
  cases r13 with
  | unwind _ => exact hp13.elim
  | trap =>
    -- Fewer than 8 bytes: libc++'s check traps.
    obtain ⟨lt8, ka⟩ := hp13
    have R : Reach P orc ((scReadFn nm ds gf gd bits w).call m [.ptr b o tg, .int n] k) _ := R12.trans ⟨n13, rfl⟩
    exact R.done (r := .trap) ⟨ha13.2.1, ha13.2.2⟩
      ⟨lt8, by rw [ha13.1]; exact I12.keeps.all.trans (ka.mono I12.next)⟩
  | ret rv =>
  cases rv with
  | some _ => exact hp13.elim
  | none =>
  obtain ⟨le8, rd13, rd13', wr13⟩ := hp13
  obtain ⟨k13, hs13⟩ := ha13.ret_ex
  have I13 : Inv [] (fun _ => False) m m13 fr11.locals :=
    I12.call' (bits_keepsOut_of_keeps wr13.keeps (by omega) fun _ _ _ e => by cases e; omega) wr13.keeps.dead
      wr13.dead wr13.fresh wr13.next
  have nx13 := wr13.next
  let fr13 := fr12.next
  have st13 : P.step orc { mem := m13, made := k13, stack := [fr12], status := .ret none } =
      { mem := m13, made := k13, stack := [fr13], status := .running } :=
    step_resume (g := gf) (args := [.copy (.var 7), .copy (.var 3), .const w])
      (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  have v713 : Val m13 fr13 7 m10.next .ptr (.ptr ob6 0 0) :=
    (v712.of_keeps wr13.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have s413 : Slot m13 fr13 4 m5.next (.int ⟨bits, false⟩) := (s412.of_keeps wr13.keeps (by omega)).next
  have own13 : m13.Own ob6 := wr13.keeps.own ob6 (by omega) own12
  -- `live 8`; `first.data()` into it.
  have h8 : fr13.locals[8]? = some (N + 8) := by
    simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn, N]
  have st14 := step_live (P := P) (o := orc) (k := k13) (more := []) (fr := fr13) (m := m13) (ty := .ptr)
    (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) h8
    (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  let m14 := (m13.endBlock (N + 8)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr14 : Frame := { fr13 with locals := fr13.locals.set 8 m13.next }.next
  have I14 : Inv [] (fun _ => False) m m14 fr14.locals := I13.live h8 _
  have e14 : ∀ b', b' ≠ N + 8 → b' ≠ m13.next → m14.blocks b' = m13.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n14 : m14.next = m13.next + 1 := by simp [m14]
  have s814 : Slot m14 fr14 8 m13.next .ptr :=
    live_slot h8 (by simp [fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  have v714 : Val m14 fr14 7 m10.next .ptr (.ptr ob6 0 0) := v713.live (by decide) (by omega) (by omega)
  have s414 : Slot m14 fr14 4 m5.next (.int ⟨bits, false⟩) := s413.live (by decide) (by omega) (by omega)
  have q14 : m14.blocks ob6 = m13.blocks ob6 := e14 _ (by omega) (by omega)
  have own14 : m14.Own ob6 := own13.of_block_eq q14
  have ev14 : m14.operands fr14 [.copy (.var 7)] = .ok (m14, [.ptr ob6 0 0]) := by
    simp only [Mem.operands, v714.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n15, r15, m15, hp15, ha15⟩ := call_rule (o := orc)
    (s := { mem := m14, made := k13, stack := [fr14], status := .running })
    (dest := some (.var 8)) (spec_d (.ptr ob6 0 0) (.ptr b o tg) w) rfl rfl
    (by simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
    ev14 found_d
    ⟨I14.fresh, rfl, own14.root.canRead 0, by rw [read_of_block_eq q14]; exact rd13,
      by rw [Mem.read_shift, read_of_block_eq q14]; exact rd13'⟩
  cases r15 with
  | trap => exact hp15.elim
  | unwind _ => exact hp15.elim
  | ret rv =>
  cases rv with
  | none => exact hp15.elim
  | some w =>
  obtain ⟨rfl, l15⟩ := hp15
  obtain ⟨k15, hs15⟩ := ha15.ret_ex
  have I15 : Inv [] (fun _ => False) m m15 fr14.locals :=
    I14.call' (KeepsOut.of_loads l15 (by omega)) l15.dead l15.gone l15.fresh l15.next
  have nx15 := l15.next
  obtain ⟨m16, hw16, v816, o16, n16, f16, a16⟩ := (s814.of_keeps (l15.keeps .null 0) (by omega)).store
    (v := .ptr b o tg) rfl
  have st16 : P.step orc { mem := m15, made := k15, stack := [fr14], status := .ret (some (.ptr b o tg)) } =
      { mem := m16, made := k15, stack := [fr14.next], status := .running } :=
    step_resume_some (g := gd) (args := [.copy (.var 7)])
      (by simp [fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]) hw16
  have I16 : Inv [] (fun _ => False) m m16 fr14.locals :=
    I15.local_ (fun b' lt => o16 b' (by omega)) (f16 I15.fresh) a16 (by omega)
  -- `memcpy(&word, first.data(), 8)`.
  let fr15 := fr14.next
  have s416 : Slot m16 fr15 4 m5.next (.int ⟨bits, false⟩) :=
    ((s414.of_keeps (l15.keeps .null 0) (by omega)).of_block_eq (o16 _ (by omega))).next
  have locs15 : fr15.locals[4]? = some m5.next := by
    simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn]
  have ev16 : m16.operands fr15 [.addr 4, .copy (.var 8), .const w] = .ok (m16, [.ptr m5.next 0 0, .ptr b o tg, .int w]) := by
    have opa : m16.operand fr15 (.addr 4) = .ok (m16, .ptr m5.next 0 0) := by
      show (Res.ofOption fr15.locals[4]? >>= fun b => pure (m16, Value.ptr b 0 0)) = _
      rw [locs15]; rfl
    have v8 : Val m16 fr15 8 m13.next .ptr (.ptr b o tg) := v816.next
    exact operands_cons opa (operands_cons v8.operand (operands_cons (operand_const w) operands_nil))
  have rd16 : ∀ off ty, m16.read (.ptr b off tg) ty = m.read (.ptr b off tg) ty := fun off ty =>
    I16.keeps.read b off 0 ty blt (fun h => h) fun _ h => by cases h
  have fs : o + w ≤ (m16.blocks b).size := by
    have := (Mem.read_bounds (by rw [rd16]; exact hx le8 (w - 1) (by omega))).2
    simp [MemTy.width] at this; omega
  obtain ⟨m17, hr17, cp, -, oth, -, same, -, can17, root17, own17, nx17⟩ := memcpy_ok (o := orc) (k := k15) (m := m16)
    (n := w) (od := 0) (BoxInt.Mem.Root.canWrite s416.own.root 0)
    (I16.keeps.can b o tg blt (fun h => h) (fun _ h => by cases h) crb) (by omega)
    (by rw [s416.size, hw]; omega) fs
  have st17 : P.step orc { mem := m16, made := k15, stack := [fr15], status := .running } =
      { mem := m17, made := k15, stack := [fr15], status := .ret (some (.ptr m5.next 0 0)) } :=
    step_extern (dest := none)
      (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
      nf rfl ev16 hr17
  have st18 : P.step orc { mem := m17, made := k15, stack := [fr15], status := .ret (some (.ptr m5.next 0 0)) } =
      { mem := m17, made := k15, stack := [fr15.next], status := .running } :=
    step_resume (g := "memcpy") (args := [.addr 4, .copy (.var 8), .const w])
      (by simp [fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn])
  have fresh17 : m17.Fresh := I16.fresh.extern hr17
  have K17 : KeepsOut m.next m16 m17 [] (fun _ => False) :=
    ⟨fun b' off t ty lt _ _ => oth b' off t ty (by omega), fun b' off t lt _ _ c => can17 b' off t (by omega) c,
     fun b' k' _ _ r => root17 b' k' r, fun b' _ _ o => own17 b' o, fun b' _ d => by rw [(same b').1]; exact d,
     fun b' _ => (same b').2.2⟩
  have I17 : Inv [] (fun _ => False) m m17 fr14.locals :=
    I16.call' K17 (fun b' _ d => by rw [(same b').1]; exact d) (fun b' le => fresh17 b' (by omega)) fresh17 (by omega)
  have v417 : Val m17 fr15.next 4 m5.next (.int ⟨bits, false⟩) (.int (wordOf w x)) := by
    refine ⟨⟨s416.loc, own17 _ s416.own, by rw [(same _).2.1]; exact s416.size⟩, ?_⟩
    have := cp 0 (.int ⟨bits, false⟩) 0 (by rw [hw]; omega)
    simp only [Nat.add_zero] at this
    rw [this, Mem.read_tag m16 b o 0 tg, rd16]
    exact read_wordOf ⟨bits, false⟩ w hw rfl hbits w1 (hx le8)
  -- `dead 6`; the word returned.
  let fr16 := fr15.next
  have locs16 : fr16.locals[6]? = some ob6 := by
    simp [fr16, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scReadFn, ob6]
  have st19 : P.step orc { mem := m17, made := k15, stack := [fr16], status := .running } =
      { mem := m17.endBlock ob6, made := k15, stack := [fr16.next], status := .running } :=
    step_stmt (st := .dead 6) (by simp [fr16, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3,
      fr2, fr1, fr, scReadFn]) (by simp) (by simp [Mem.exec, locs16])
  have I18 : Inv [] (fun _ => False) m (m17.endBlock ob6) fr14.locals := bits_inv_endBlock I17 (by omega)
  have v418 : Val (m17.endBlock ob6) fr16.next 4 m5.next (.int ⟨bits, false⟩) (.int (wordOf w x)) :=
    (v417.of_block_eq (Mem.endBlock_other _ (by omega))).next
  have st20 : P.step orc { mem := m17.endBlock ob6, made := k15, stack := [fr16.next], status := .running } =
      { mem := (m17.endBlock ob6).release fr16.next, made := k15, stack := [], status := .ret (some (.int (wordOf w x))) } :=
    step_ret' (by simp [fr16, fr15, fr14, fr13, fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr,
      scReadFn]) v418.operand
  have R : Reach P orc ((scReadFn nm ds gf gd bits w).call m [.ptr b o tg, .int n] k) _ :=
    R12.trans ⟨n13, hs13⟩ |>.trans (Reach.one st13) |>.trans (Reach.one st14) |>.trans ⟨n15, hs15⟩
      |>.trans (Reach.one st16) |>.trans (Reach.one st17) |>.trans (Reach.one st18)
      |>.trans (Reach.one st19) |>.trans (Reach.one st20)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I18.release (fr := fr16.next) rfl
  exact R.done (r := .ret (some (.int (wordOf w x)))) ⟨rfl, rfl⟩ ⟨le8, rfl, Loads.of_all kF.all freshF nextF deadF⟩


/-! ## `writeWord<Word>` -/

/-- `writeWord<Word>(target, word)` of a `Word` of `bits` bits, `w` bytes, whose `first` and `data` of the span
are `gf` and `gd`. -/
def scWriteFn (nm ds gf gd : String) (bits w : Nat) : Func :=
  { name := nm
    display := ds
    locals := [.val .ptr, .val (.int ⟨64, false⟩), .val (.int ⟨bits, false⟩), .obj 16, .val .ptr, .obj 16, .val .ptr, .val .ptr]
    params := 3
    blocks :=
      [ { stmts := [.live 3, .live 4, .assign (.var 4) (.use (.addr 3)), .assign (.«at» 4 0 .ptr) (.use (.copy (.var 0))), .assign (.«at» 4 8 (.int ⟨64, false⟩)) (.use (.copy (.var 1))), .live 5, .live 6, .assign (.var 6) (.use (.addr 5)), .call none gf [(.copy (.var 6)), (.copy (.var 4)), (.const w)], .live 7, .call (some (.var 7)) gd [(.copy (.var 6))], .call none "memcpy" [(.copy (.var 7)), (.addr 2), (.const w)], .dead 5], term := .ret none, unwind := some 1 },
        { stmts := [], term := .trap "std::terminate", unwind := none } ] }

/-- What `writeWord` of `w` bytes needs: a span, by value, of `n` bytes at `b`, `o`, in a block reached only
through its root, and the word, of `bits` bits. -/
def WritePre (bits b o n W : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr b o 0, .int n, .int W] ∧ n < 2 ^ 64 ∧ W < 2 ^ bits ∧ m.Own b ∧ o + n ≤ (m.blocks b).size

/-- It writes the word to the first `w` bytes, and nothing else; it traps when the span has fewer, as libc++'s
hardened `first` does. -/
def WritePost (bits w b o n W : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => w ≤ n ∧ m'.read (.ptr b o 0) (.int ⟨bits, false⟩) = some (.int W) ∧ Writes m m' (.ptr b o 0) w
  | .trap, m' => n < w ∧ KeepsAll m.next m m'
  | _, _ => False

set_option maxHeartbeats 4000000 in
theorem write_core (P : Program) (nm ds gf gd : String) (bits w : Nat) (hf hd : Func)
    (hw : (MemTy.int ⟨bits, false⟩).width = w) (w1 : 1 ≤ w) (w8 : w ≤ 8)
    (nf : P.find "memcpy" = none) (found_f : P.find gf = some hf) (found_d : P.find gd = some hd)
    (spec_f : ∀ r t b o tg n c, Triple P hf (FirstPre r t b o tg n c) (FirstPost r b o tg n c))
    (spec_d : ∀ r p n, Triple P hd (ViewPre r p n) (ViewDataPost p))
    (b o n W : Nat) :
    Triple P (scWriteFn nm ds gf gd bits w) (WritePre bits b o n W) (WritePost bits w b o n W) := by
  intro orc m vs k ⟨fresh, hvs, nlt, Wlt, ownb, szb⟩
  subst hvs
  have blt : b < m.next := Nat.lt_of_not_le fun le => by have := ownb.1; rw [fresh b le] at this; cases this
  have adW : (MemTy.int ⟨bits, false⟩).admits (.int W) = true := by
    simp [MemTy.admits, TbcCore.IntTy.holds]; exact_mod_cast Wlt
  have acc : (scWriteFn nm ds gf gd bits w).accepts [.ptr b o 0, .int n, .int W] = true := by
    simp only [Func.accepts, scWriteFn, List.zip_cons_cons, List.zip_nil_right, List.all_cons, List.all_nil, adW]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  let N := m.next
  let rs : List (Value × Nat) := [(.ptr b o 0, w)]
  let mE := (m.allocLocals (scWriteFn nm ds gf gd bits w).locals [.ptr b o 0, .int n, .int W]).1
  let fr := entry (scWriteFn nm ds gf gd bits w) m
  have nE : mE.next = N + 8 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b o 0) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) u64 (.int n) := enter_param rfl rfl
  have v2 : Val mE fr 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := enter_param rfl rfl adW
  have I0 : Inv rs (fun _ => False) m mE fr.locals := Inv.enter fresh
  have low0 : ∀ b', b' < N → mE.blocks b' = m.blocks b' := fun b' lt => enter_low lt
  -- `live 3`, the span by value.
  have h3 : fr.locals[3]? = some (N + 3) := by simp [fr, scWriteFn, N]
  have st1 : P.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := (mE.endBlock (N + 3)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr with locals := fr.locals.set 3 mE.next }.next], status := .running } :=
    step_stmt (by simp [fr, scWriteFn]) (by simp) (exec_live h3 (by simp [fr, scWriteFn]))
  let m1 := (mE.endBlock (N + 3)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr1 : Frame := { fr with locals := fr.locals.set 3 mE.next }.next
  let ob3 := mE.next
  have I1 : Inv rs (fun _ => False) m m1 fr1.locals := I0.live h3 _
  have own1 : m1.Own ob3 := Mem.own_alloc_fresh _ _ _
  have sz1 : (m1.blocks ob3).size = 16 := size_fresh _ _ _
  have e1 : ∀ b', b' ≠ N + 3 → b' ≠ mE.next → m1.blocks b' = mE.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have v01 : Val m1 fr1 0 (N + 0) .ptr (.ptr b o 0) := v0.live (by decide) (by omega) (by omega)
  have v11 : Val m1 fr1 1 (N + 1) u64 (.int n) := v1.live (by decide) (by omega) (by omega)
  have v21 : Val m1 fr1 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := v2.live (by decide) (by omega) (by omega)
  -- `live 4`; `&span` into it.
  have h4 : fr1.locals[4]? = some (N + 4) := by simp [fr1, fr, scWriteFn, N]
  have st2 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr1) (m := m1) (ty := .ptr)
    (by simp [fr1, fr, scWriteFn]) h4 (by simp [fr1, fr, scWriteFn])
  let m2 := (m1.endBlock (N + 4)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 4 m1.next }.next
  have I2 : Inv rs (fun _ => False) m m2 fr2.locals := I1.live h4 _
  have e2 : ∀ b', b' ≠ N + 4 → b' ≠ m1.next → m2.blocks b' = m1.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have n1 : m1.next = N + 9 := by simp [m1, nE]
  have s42 : Slot m2 fr2 4 m1.next .ptr := live_slot h4 (by simp [fr1, fr, scWriteFn])
  have v02 : Val m2 fr2 0 (N + 0) .ptr (.ptr b o 0) := v01.live (by decide) (by omega) (by omega)
  have v12 : Val m2 fr2 1 (N + 1) u64 (.int n) := v11.live (by decide) (by omega) (by omega)
  have v22 : Val m2 fr2 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := v21.live (by decide) (by omega) (by omega)
  have own2 : m2.Own ob3 := own1.of_block_eq (e2 _ (by omega) (by omega))
  have sz2 : (m2.blocks ob3).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact sz1
  have locs2 : fr2.locals[3]? = some ob3 := by simp [fr2, fr1, fr, scWriteFn, ob3]
  have opa2 : m2.operand fr2 (.addr 3) = .ok (m2, .ptr ob3 0 0) := by
    show (Res.ofOption fr2.locals[3]? >>= fun b => pure (m2, Value.ptr b 0 0)) = _
    rw [locs2]; rfl
  obtain ⟨m3, hw3, v43, o3, n3, f3, a3⟩ := s42.store (v := .ptr ob3 0 0) rfl
  have st3 : P.step orc { mem := m2, made := k, stack := [fr2], status := .running } =
      { mem := m3, made := k, stack := [fr2.next], status := .running } :=
    step_stmt (by simp [fr2, fr1, fr, scWriteFn]) (by simp) (exec_assign (rvalue_use opa2) hw3)
  have I3 : Inv rs (fun _ => False) m m3 fr2.locals :=
    I2.local_ (fun b' lt => o3 b' (by omega)) (f3 I2.fresh) a3 (by omega)
  have n3' : m3.next = N + 10 := by rw [n3]; simp [m2, n1]
  have own3 : m3.Own ob3 := own2.of_block_eq (o3 _ (by omega))
  -- `span.data_ = data`, `span.size_ = size`.
  let fr3 := fr2.next
  have v03 : Val m3 fr3 0 (N + 0) .ptr (.ptr b o 0) := (v02.of_block_eq (o3 _ (by omega))).next
  have v13 : Val m3 fr3 1 (N + 1) u64 (.int n) := (v12.of_block_eq (o3 _ (by omega))).next
  have v23 : Val m3 fr3 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := (v22.of_block_eq (o3 _ (by omega))).next
  obtain ⟨m4, hw4, hs4, own4, rd4, sz4, n4, o4⟩ := bits_field_store (k := 0) (ty := .ptr) (v := .ptr b o 0) v43.next own3
    (by rw [o3 _ (by omega), sz2]; decide) rfl
  have st4 : P.step orc { mem := m3, made := k, stack := [fr3], status := .running } =
      { mem := m4, made := k, stack := [fr3.next], status := .running } :=
    step_stmt (by simp [fr3, fr2, fr1, fr, scWriteFn]) (by simp) (exec_assign (rvalue_use v03.operand) hw4)
  have I4 : Inv rs (fun _ => False) m m4 fr2.locals :=
    I3.local_ (fun b' lt => o4 b' (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  let fr4 := fr3.next
  have v44 : Val m4 fr4 4 m1.next .ptr (.ptr ob3 0 0) := (v43.of_block_eq (o4 _ (by omega))).next.next
  have v14 : Val m4 fr4 1 (N + 1) u64 (.int n) := (v13.of_block_eq (o4 _ (by omega))).next
  have v24 : Val m4 fr4 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := (v23.of_block_eq (o4 _ (by omega))).next
  obtain ⟨m5, hw5, hs5, own5, rd5, sz5, n5, o5⟩ := bits_field_store (k := 8) (ty := u64) (v := .int n) v44 own4
    (by rw [sz4, o3 _ (by omega), sz2]; decide) (holds64 nlt)
  have st5 : P.step orc { mem := m4, made := k, stack := [fr4], status := .running } =
      { mem := m5, made := k, stack := [fr4.next], status := .running } :=
    step_stmt (by simp [fr4, fr3, fr2, fr1, fr, scWriteFn]) (by simp) (exec_assign (rvalue_use v14.operand) hw5)
  have I5 : Inv rs (fun _ => False) m m5 fr2.locals :=
    I4.local_ (fun b' lt => o5 b' (by omega)) (I4.fresh.store hs5) (alive_store hs5) (by omega)
  have rd5' : m5.read (.ptr ob3 0 0) .ptr = some (.ptr b o 0) := by
    rw [read_store_disjoint hs5 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact Or.inl (by decide))]; exact rd4
  have n5' : m5.next = N + 10 := by rw [n5, n4, n3']
  have low5 : ∀ b', b' < N → m5.blocks b' = m.blocks b' := fun b' lt => by
    rw [o5 _ (by omega), o4 _ (by omega), o3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega),
      low0 _ lt]
  -- `live 5`, the span `first(w)` gives; `live 6`; `&first` into 6.
  let fr5 := fr4.next
  have h5 : fr5.locals[5]? = some (N + 5) := by simp [fr5, fr4, fr3, fr2, fr1, fr, scWriteFn, N]
  have st6 : P.step orc { mem := m5, made := k, stack := [fr5], status := .running } =
      { mem := (m5.endBlock (N + 5)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size), made := k,
        stack := [{ fr5 with locals := fr5.locals.set 5 m5.next }.next], status := .running } :=
    step_stmt (by simp [fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]) (by simp)
      (exec_live h5 (by simp [fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]))
  let m6 := (m5.endBlock (N + 5)).alloc (Blk.fresh .«local» (LocalTy.obj 16).size)
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 5 m5.next }.next
  let ob5 := m5.next
  have I6 : Inv rs (fun _ => False) m m6 fr6.locals := I5.live h5 _
  have own6 : m6.Own ob5 := Mem.own_alloc_fresh _ _ _
  have sz6 : (m6.blocks ob5).size = 16 := size_fresh _ _ _
  have e6 : ∀ b', b' ≠ N + 5 → b' ≠ m5.next → m6.blocks b' = m5.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have h6 : fr6.locals[6]? = some (N + 6) := by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn, N]
  have st7 := step_live (P := P) (o := orc) (k := k) (more := []) (fr := fr6) (m := m6) (ty := .ptr)
    (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]) h6 (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  let m7 := (m6.endBlock (N + 6)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr7 : Frame := { fr6 with locals := fr6.locals.set 6 m6.next }.next
  have I7 : Inv rs (fun _ => False) m m7 fr7.locals := I6.live h6 _
  have n6 : m6.next = N + 11 := by simp [m6, n5']
  have e7 : ∀ b', b' ≠ N + 6 → b' ≠ m6.next → m7.blocks b' = m6.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s67 : Slot m7 fr7 6 m6.next .ptr := live_slot h6 (by simp [fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  have locs7 : fr7.locals[5]? = some ob5 := by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn, ob5]
  have opa7 : m7.operand fr7 (.addr 5) = .ok (m7, .ptr ob5 0 0) := by
    show (Res.ofOption fr7.locals[5]? >>= fun b => pure (m7, Value.ptr b 0 0)) = _
    rw [locs7]; rfl
  obtain ⟨m8, hw8, v68, o8, n8, f8, a8⟩ := s67.store (v := .ptr ob5 0 0) rfl
  have st8 : P.step orc { mem := m7, made := k, stack := [fr7], status := .running } =
      { mem := m8, made := k, stack := [fr7.next], status := .running } :=
    step_stmt (by simp [fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]) (by simp)
      (exec_assign (rvalue_use opa7) hw8)
  have I8 : Inv rs (fun _ => False) m m8 fr7.locals :=
    I7.local_ (fun b' lt => o8 b' (by omega)) (f8 I7.fresh) a8 (by omega)
  have n8' : m8.next = N + 12 := by rw [n8]; simp [m7, n6]
  -- What the call of `first(w)` sees.
  have b8 : ∀ b', b' < N → m8.blocks b' = m.blocks b' := fun b' lt => by
    rw [o8 _ (by omega), e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), low5 _ lt]
  have q8 : m8.blocks ob3 = m5.blocks ob3 := by
    rw [o8 _ (by omega), e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)]
  have r8 : m8.blocks ob5 = m6.blocks ob5 := by rw [o8 _ (by omega), e7 _ (by omega) (by omega)]
  have own8 : m8.Own ob5 := own6.of_block_eq r8
  have own8' : m8.Own ob3 := own5.of_block_eq q8
  let fr8 := fr7.next
  have v4a : Val m5 fr5 4 m1.next .ptr (.ptr ob3 0 0) := (v44.of_block_eq (o5 _ (by omega))).next
  have v4b : Val m6 fr6 4 m1.next .ptr (.ptr ob3 0 0) := v4a.live (by decide) (by omega) (by omega)
  have v4c : Val m7 fr7 4 m1.next .ptr (.ptr ob3 0 0) := v4b.live (by decide) (by omega) (by omega)
  have v48 : Val m8 fr8 4 m1.next .ptr (.ptr ob3 0 0) := (v4c.of_block_eq (o8 _ (by omega))).next
  have v2a : Val m5 fr5 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := (v24.of_block_eq (o5 _ (by omega))).next
  have v2b : Val m6 fr6 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := v2a.live (by decide) (by omega) (by omega)
  have v2c : Val m7 fr7 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := v2b.live (by decide) (by omega) (by omega)
  have v28 : Val m8 fr8 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := (v2c.of_block_eq (o8 _ (by omega))).next
  have v68' : Val m8 fr8 6 m6.next .ptr (.ptr ob5 0 0) := v68.next
  have ev8 : m8.operands fr8 [.copy (.var 6), .copy (.var 4), .const w] =
      .ok (m8, [.ptr ob5 0 0, .ptr ob3 0 0, .int w]) := by
    simp only [Mem.operands, v68'.operand, v48.operand, operand_const, Res.ok_bind, Res.pure_eq]
  have pre9 : FirstPre (.ptr ob5 0 0) (.ptr ob3 0 0) b o 0 n w m8 [.ptr ob5 0 0, .ptr ob3 0 0, .int w] :=
    ⟨I8.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own8.root 0,
      fun _ _ _ e => by cases e; rw [r8, sz6]; decide, own8'.root.canRead 0,
      by rw [read_of_block_eq q8]; exact rd5', by rw [Mem.read_shift, read_of_block_eq q8]; exact rd5, nlt,
      by rw [b8 b blt]; exact ownb.1, by rw [b8 b blt]; exact szb,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  have R8 : Reach P orc ((scWriteFn nm ds gf gd bits w).call m [.ptr b o 0, .int n, .int W] k)
      { mem := m8, made := k, stack := [fr8], status := .running } :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6)
      |>.trans (Reach.one st7) |>.trans (Reach.one st8)
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := orc)
    (s := { mem := m8, made := k, stack := [fr8], status := .running })
    (dest := none) (spec_f (.ptr ob5 0 0) (.ptr ob3 0 0) b o 0 n w) rfl rfl
    (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]) ev8
    found_f pre9
  cases r9 with
  | unwind _ => exact hp9.elim
  | trap =>
    -- Fewer than `w` bytes: libc++'s check traps.
    obtain ⟨ltw, ka⟩ := hp9
    have R : Reach P orc ((scWriteFn nm ds gf gd bits w).call m [.ptr b o 0, .int n, .int W] k) _ := R8.trans ⟨n9, rfl⟩
    exact R.done (r := .trap) ⟨ha9.2.1, ha9.2.2⟩
      ⟨ltw, by
        rw [ha9.1]
        exact (KeepsAll.of_blocks b8).trans (ka.mono (by omega))⟩
  | ret rv =>
  cases rv with
  | some _ => exact hp9.elim
  | none =>
  obtain ⟨lew, rd9, rd9', wr9⟩ := hp9
  obtain ⟨k9, hs9⟩ := ha9.ret_ex
  have I9 : Inv rs (fun _ => False) m m9 fr7.locals :=
    I8.call' ((bits_keepsOut_of_keeps wr9.keeps (by omega) fun _ _ _ e => by cases e; omega).weaken
      (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)) wr9.keeps.dead wr9.dead wr9.fresh wr9.next
  have nx9 := wr9.next
  let fr9 := fr8.next
  have st9 : P.step orc { mem := m9, made := k9, stack := [fr8], status := .ret none } =
      { mem := m9, made := k9, stack := [fr9], status := .running } :=
    step_resume (g := gf) (args := [.copy (.var 6), .copy (.var 4), .const w])
      (by simp [fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  have v69 : Val m9 fr9 6 m6.next .ptr (.ptr ob5 0 0) :=
    (v68'.of_keeps wr9.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have v29 : Val m9 fr9 2 (N + 2) (.int ⟨bits, false⟩) (.int W) :=
    (v28.of_keeps wr9.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have own9 : m9.Own ob5 := wr9.keeps.own ob5 (by omega) own8
  -- `live 7`; `first.data()` into it.
  have h7 : fr9.locals[7]? = some (N + 7) := by
    simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn, N]
  have st10 := step_live (P := P) (o := orc) (k := k9) (more := []) (fr := fr9) (m := m9) (ty := .ptr)
    (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]) h7
    (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  let m10 := (m9.endBlock (N + 7)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr10 : Frame := { fr9 with locals := fr9.locals.set 7 m9.next }.next
  have I10 : Inv rs (fun _ => False) m m10 fr10.locals := I9.live h7 _
  have n10 : m10.next = m9.next + 1 := by simp [m10]
  have e10 : ∀ b', b' ≠ N + 7 → b' ≠ m9.next → m10.blocks b' = m9.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have s710 : Slot m10 fr10 7 m9.next .ptr :=
    live_slot h7 (by simp [fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  have v610 : Val m10 fr10 6 m6.next .ptr (.ptr ob5 0 0) := v69.live (by decide) (by omega) (by omega)
  have v210 : Val m10 fr10 2 (N + 2) (.int ⟨bits, false⟩) (.int W) := v29.live (by decide) (by omega) (by omega)
  have q10 : m10.blocks ob5 = m9.blocks ob5 := e10 _ (by omega) (by omega)
  have own10 : m10.Own ob5 := own9.of_block_eq q10
  have ev10 : m10.operands fr10 [.copy (.var 6)] = .ok (m10, [.ptr ob5 0 0]) := by
    simp only [Mem.operands, v610.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := call_rule (o := orc)
    (s := { mem := m10, made := k9, stack := [fr10], status := .running })
    (dest := some (.var 7)) (spec_d (.ptr ob5 0 0) (.ptr b o 0) w) rfl rfl
    (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
    ev10 found_d
    ⟨I10.fresh, rfl, own10.root.canRead 0, by rw [read_of_block_eq q10]; exact rd9,
      by rw [Mem.read_shift, read_of_block_eq q10]; exact rd9'⟩
  cases r11 with
  | trap => exact hp11.elim
  | unwind _ => exact hp11.elim
  | ret rv =>
  cases rv with
  | none => exact hp11.elim
  | some wv =>
  obtain ⟨rfl, l11⟩ := hp11
  obtain ⟨k11, hs11⟩ := ha11.ret_ex
  have I11 : Inv rs (fun _ => False) m m11 fr10.locals :=
    I10.call' (KeepsOut.of_loads l11 (by omega)) l11.dead l11.gone l11.fresh l11.next
  have nx11 := l11.next
  obtain ⟨m12, hw12, v712, o12, n12, f12, a12⟩ := (s710.of_keeps (l11.keeps .null 0) (by omega)).store
    (v := .ptr b o 0) rfl
  have st12 : P.step orc { mem := m11, made := k11, stack := [fr10], status := .ret (some (.ptr b o 0)) } =
      { mem := m12, made := k11, stack := [fr10.next], status := .running } :=
    step_resume_some (g := gd) (args := [.copy (.var 6)])
      (by simp [fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn]) hw12
  have I12 : Inv rs (fun _ => False) m m12 fr10.locals :=
    I11.local_ (fun b' lt => o12 b' (by omega)) (f12 I11.fresh) a12 (by omega)
  -- `memcpy(first.data(), &word, w)`.
  let fr11 := fr10.next
  have v212 : Val m12 fr11 2 (N + 2) (.int ⟨bits, false⟩) (.int W) :=
    (((v210.of_keeps (l11.keeps .null 0) (by omega) fun _ _ _ e => by cases e).of_block_eq (o12 _ (by omega)))).next
  have locs11 : fr11.locals[2]? = some (N + 2) := by
    simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn, N]
  have ev12 : m12.operands fr11 [.copy (.var 7), .addr 2, .const w] = .ok (m12, [.ptr b o 0, .ptr (N + 2) 0 0, .int w]) := by
    have opa : m12.operand fr11 (.addr 2) = .ok (m12, .ptr (N + 2) 0 0) := by
      show (Res.ofOption fr11.locals[2]? >>= fun b => pure (m12, Value.ptr b 0 0)) = _
      rw [locs11]; rfl
    have v7 : Val m12 fr11 7 m9.next .ptr (.ptr b o 0) := v712.next
    exact operands_cons v7.operand (operands_cons opa (operands_cons (operand_const w) operands_nil))
  have ownb12 : m12.Own b := I12.keeps.owned b blt id ownb
  have szb12 : (m12.blocks b).size = (m.blocks b).size := (I12.keeps.root b _ blt id ownb.root).2.1
  obtain ⟨m13, hr13, cp, cpo, oth, -, same, cw13, can13, root13, own13, nx13⟩ := memcpy_ok (o := orc) (k := k11)
    (m := m12) (n := w) (od := o) (os := 0) (BoxInt.Mem.Root.canWrite ownb12.root o)
    (v212.own.root.canRead 0) (by omega) (by rw [szb12]; omega) (by rw [v212.size, hw]; omega)
  have st13 : P.step orc { mem := m12, made := k11, stack := [fr11], status := .running } =
      { mem := m13, made := k11, stack := [fr11], status := .ret (some (.ptr b o 0)) } :=
    step_extern (dest := none)
      (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
      nf rfl ev12 hr13
  have st14 : P.step orc { mem := m13, made := k11, stack := [fr11], status := .ret (some (.ptr b o 0)) } =
      { mem := m13, made := k11, stack := [fr11.next], status := .running } :=
    step_resume (g := "memcpy") (args := [.copy (.var 7), .addr 2, .const w])
      (by simp [fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  have fresh13 : m13.Fresh := I12.fresh.extern hr13
  have K13 : KeepsOut m.next m12 m13 rs (fun _ => False) := by
    refine ⟨fun b' off t ty lt _ out => ?_, fun b' off t lt _ ap c => can13 b' off t (ap _ (List.mem_singleton_self _) b o 0 rfl) c,
      fun b' k' _ _ r => root13 b' k' r, fun b' _ _ ow => own13 b' ow, fun b' _ d => by rw [(same b').1]; exact d,
      fun b' _ => (same b').2.2⟩
    by_cases e : b' = b
    · subst e
      rcases out _ (List.mem_singleton_self _) b' o 0 rfl with h | h
      · exact absurd rfl h
      · exact cpo off ty t h
    · exact oth b' off t ty e
  have I13 : Inv rs (fun _ => False) m m13 fr10.locals :=
    I12.call' K13 (fun b' _ d => by rw [(same b').1]; exact d) (fun b' le => fresh13 b' (by omega)) fresh13 (by omega)
  have rdW : m13.read (.ptr b o 0) (.int ⟨bits, false⟩) = some (.int W) := by
    have := cp 0 (.int ⟨bits, false⟩) 0 (by rw [hw]; omega)
    simp only [Nat.add_zero] at this
    rw [this]; exact v212.read
  -- `dead 5`; the return.
  let fr12 := fr11.next
  have locs12 : fr12.locals[5]? = some ob5 := by
    simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn, ob5]
  have st15 : P.step orc { mem := m13, made := k11, stack := [fr12], status := .running } =
      { mem := m13.endBlock ob5, made := k11, stack := [fr12.next], status := .running } :=
    step_stmt (st := .dead 5) (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3,
      fr2, fr1, fr, scWriteFn]) (by simp) (by simp [Mem.exec, locs12])
  have I14 : Inv rs (fun _ => False) m (m13.endBlock ob5) fr10.locals := bits_inv_endBlock I13 (by omega)
  have st16 : P.step orc { mem := m13.endBlock ob5, made := k11, stack := [fr12.next], status := .running } =
      { mem := (m13.endBlock ob5).release fr12.next, made := k11, stack := [], status := .ret none } :=
    step_ret_none' (by simp [fr12, fr11, fr10, fr9, fr8, fr7, fr6, fr5, fr4, fr3, fr2, fr1, fr, scWriteFn])
  have R : Reach P orc ((scWriteFn nm ds gf gd bits w).call m [.ptr b o 0, .int n, .int W] k) _ :=
    R8.trans ⟨n9, hs9⟩ |>.trans (Reach.one st9) |>.trans (Reach.one st10) |>.trans ⟨n11, hs11⟩
      |>.trans (Reach.one st12) |>.trans (Reach.one st13) |>.trans (Reach.one st14)
      |>.trans (Reach.one st15) |>.trans (Reach.one st16)
  obtain ⟨kF, freshF, deadF, nextF⟩ := I14.release (fr := fr12.next) rfl
  have bF : ((m13.endBlock ob5).release fr12.next).blocks b = m13.blocks b := by
    rw [release_low (fr := fr12.next) I14.above blt, Mem.endBlock_other _ (by omega)]
  exact R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨lew, by rw [read_of_block_eq bF]; exact rdW,
    ⟨kF.single, BoxInt.Mem.Root.canWrite (kF.owned b blt id ownb).root o, freshF, nextF, deadF⟩⟩


/-! ## `readWord` and `writeWord` in `TbcHeap.Lowered.DsInt.program` -/

theorem cfound_first : program.find firstFn_2.name = some firstFn_2 := by decide +kernel
theorem cfound_first' : program.find firstFn.name = some firstFn := by decide +kernel
/-- `data()` of a `span<const char>`, as `ViewDataPost`. -/
theorem cspanData_view (r p : Value) (n : Nat) : Triple program dataFn_9 (ViewPre r p n) (ViewDataPost p) :=
  TbcHeap.Flow.tmono (cspanData_shape r p n) fun _ _ r _ _ h => by
    match r, h with
    | .ret (some _), ⟨e, ld, _, _⟩ => exact ⟨e, ld⟩

/-- `data()` of a `span<char>`, as `ViewDataPost`. -/
theorem spanData_view (r p : Value) (n : Nat) : Triple program dataFn_6 (ViewPre r p n) (ViewDataPost p) :=
  TbcHeap.Flow.tmono (spanData_shape r p n) fun _ _ r _ _ h => by
    match r, h with
    | .ret (some _), ⟨e, ld, _, _⟩ => exact ⟨e, ld⟩

/-- `readWord<uint64_t, char>`. -/
theorem read64_program (b o : Nat) (tg : Tag) (n : Nat) (x : Nat → Int) :
    Triple program readWordFn (WordPre 8 b o tg n x) (WordPost 8 n x) :=
  read_core program readWordFn.name readWordFn.display firstFn_2.name dataFn_9.name 64 8 firstFn_2 dataFn_9 rfl rfl
    (by decide) (by decide) nf_memcpy cfound_first cfound_data cspanFirst_program cspanData_view b o tg n x

/-- `readWord<uint32_t, char>`. -/
theorem read32_program (b o : Nat) (tg : Tag) (n : Nat) (x : Nat → Int) :
    Triple program readWordFn_2 (WordPre 4 b o tg n x) (WordPost 4 n x) :=
  read_core program readWordFn_2.name readWordFn_2.display firstFn_2.name dataFn_9.name 32 4 firstFn_2 dataFn_9 rfl rfl
    (by decide) (by decide) nf_memcpy cfound_first cfound_data cspanFirst_program cspanData_view b o tg n x

/-- `writeWord<uint64_t>`. -/
theorem write64_program (b o n W : Nat) :
    Triple program writeWordFn (WritePre 64 b o n W) (WritePost 64 8 b o n W) :=
  write_core program writeWordFn.name writeWordFn.display firstFn.name dataFn_6.name 64 8 firstFn dataFn_6 rfl
    (by decide) (by decide) nf_memcpy cfound_first' cfound_data' spanFirst_program spanData_view b o n W

/-- `writeWord<uint32_t>`. -/
theorem write32_program (b o n W : Nat) :
    Triple program writeWordFn_2 (WritePre 32 b o n W) (WritePost 32 4 b o n W) :=
  write_core program writeWordFn_2.name writeWordFn_2.display firstFn.name dataFn_6.name 32 4 firstFn dataFn_6 rfl
    (by decide) (by decide) nf_memcpy cfound_first' cfound_data' spanFirst_program spanData_view b o n W
end Words


section Copy
open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.VecInt (lt_eval le_eval eq_eval sub_eval add_eval)
open TbcHeap.Flow (wrap64)
open TbcHeap.Flow (Reach Reach.one Reach.trans Reach.step Reach.done Fin F St holds64 operands_cons operands_nil vmv
  live_val live_obj live_assign step_dead assign_at within_ptr store_next)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## `copyShort(target, source)` -/

/-- What `copyShort(target, source)` needs: a fresh memory; the target, a span of `tn` bytes at `tb`, `to`, in
a block reached only through its root; the source, a span of `n ≤ 23` bytes at `sp`, which, when there are any,
may read them and they read as the `char`s `x 0`, ..., `x (n - 1)`. The source may be any bytes, the target's
own included, at any offset: `copyShort` reads all it copies before it writes. Past 24 bytes its three words
would leave a gap; the callers copy at most 23. -/
def CopyPre (tb to tn : Nat) (sp : Value) (n : Nat) (x : Nat → Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr tb to 0, .int tn, sp, .int n] ∧ n ≤ 23 ∧ n ≤ tn ∧ tn < 2 ^ 64 ∧ m.Own tb ∧
    to + tn ≤ (m.blocks tb).size ∧ MemTy.ptr.admits sp = true ∧
    (n = 0 ∨ ∃ sb so stg, sp = .ptr sb so stg ∧ m.CanRead sp ∧ so + n ≤ (m.blocks sb).size ∧
      ∀ i < n, m.read (.ptr sb (so + i) stg) i8 = some (.int (x i)))

/-- The target's first `n` bytes read as the source's did, and nothing else is written; it neither traps nor
throws. -/
def CopyPost (tb to n : Nat) (x : Nat → Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∀ i < n, m'.read (.ptr tb (to + i) 0) i8 = some (.int (x i))) ∧ Writes m m' (.ptr tb to 0) n
  | _, _ => False

/-- `copyShort`'s two spans and its count, once block 0 has stored them: the target's at `N + 59`, through local
5 at `N + 60`; the source's at `N + 61`, through local 7 at `N + 62`; the count in local 10 at `N + 65`. -/
structure Spans (m : Mem) (L : List Nat) (b i N tb to tn : Nat) (sp : Value) (n : Nat) : Prop where
  v5 : Val m (F copyShortFn L b i) 5 (N + 60) .ptr (.ptr (N + 59) 0 0)
  v7 : Val m (F copyShortFn L b i) 7 (N + 62) .ptr (.ptr (N + 61) 0 0)
  v10 : Val m (F copyShortFn L b i) 10 (N + 65) u64 (.int n)
  o4 : m.Own (N + 59)
  s4 : (m.blocks (N + 59)).size = 16
  t0 : m.read (.ptr (N + 59) 0 0) .ptr = some (.ptr tb to 0)
  t8 : m.read (.ptr (N + 59) 8 0) u64 = some (.int tn)
  o6 : m.Own (N + 61)
  s6 : (m.blocks (N + 61)).size = 16
  p0 : m.read (.ptr (N + 61) 0 0) .ptr = some sp
  p8 : m.read (.ptr (N + 61) 8 0) u64 = some (.int n)

/-- The spans across a step that leaves their blocks and locals. -/
theorem Spans.mv {m m' : Mem} {L L' : List Nat} {b i b' i' N tb to tn : Nat} {sp : Value} {n : Nat}
    (h : Spans m L b i N tb to tn sp n) (hL : ∀ y, y = 5 ∨ y = 7 ∨ y = 10 → L'[y]? = L[y]?)
    (e : ∀ c, N + 59 ≤ c → c ≤ N + 65 → m'.blocks c = m.blocks c) : Spans m' L' b' i' N tb to tn sp n :=
  ⟨vmv h.v5 (hL 5 (by decide)) (e _ (by omega) (by omega)), vmv h.v7 (hL 7 (by decide)) (e _ (by omega) (by omega)),
   vmv h.v10 (hL 10 (by decide)) (e _ (by omega) (by omega)), h.o4.of_block_eq (e _ (by omega) (by omega)),
   by rw [e _ (by omega) (by omega)]; exact h.s4, by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact h.t0,
   by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact h.t8, h.o6.of_block_eq (e _ (by omega) (by omega)),
   by rw [e _ (by omega) (by omega)]; exact h.s6, by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact h.p0,
   by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact h.p8⟩

/-- The spans across a call that keeps every block below `M` but the bytes at `p`, apart from theirs. -/
theorem Spans.keeps {m m' : Mem} {L L' : List Nat} {b i b' i' N tb to tn : Nat} {sp : Value} {n M : Nat} {p : Value}
    {w : Nat} (h : Spans m L b i N tb to tn sp n) (hL : ∀ y, y = 5 ∨ y = 7 ∨ y = 10 → L'[y]? = L[y]?)
    (k : Keeps M m m' p w) (lt : N + 66 ≤ M) (ap : ∀ c, N + 59 ≤ c → c ≤ N + 65 → Apart p c) :
    Spans m' L' b' i' N tb to tn sp n := by
  have rd : ∀ c, N + 59 ≤ c → c ≤ N + 65 → ∀ off ty, m'.read (.ptr c off 0) ty = m.read (.ptr c off 0) ty :=
    fun c h1 h2 off ty => k.read c off 0 ty (by omega) fun pb poff pt e => Or.inl (ap c h1 h2 pb poff pt e)
  have ow : ∀ c, N + 59 ≤ c → c ≤ N + 65 → m.Own c → m'.Own c ∧ (m'.blocks c).size = (m.blocks c).size :=
    fun c h1 h2 o => ⟨k.own c (by omega) o, (k.root c _ (by omega) o.root).2.1⟩
  have mvv : ∀ {y c ty v}, Val m (F copyShortFn L b i) y c ty v → N + 59 ≤ c → c ≤ N + 65 → L'[y]? = L[y]? →
      Val m' (F copyShortFn L' b' i') y c ty v := fun hv h1 h2 hy =>
    ⟨⟨⟨by show L'[_]? = _; rw [hy]; exact hv.loc.1, hv.loc.2⟩, (ow _ h1 h2 hv.own).1,
      by rw [(ow _ h1 h2 hv.own).2]; exact hv.size⟩, by rw [rd _ h1 h2]; exact hv.read⟩
  exact ⟨mvv h.v5 (by omega) (by omega) (hL 5 (by decide)), mvv h.v7 (by omega) (by omega) (hL 7 (by decide)),
    mvv h.v10 (by omega) (by omega) (hL 10 (by decide)), (ow _ (by omega) (by omega) h.o4).1,
    by rw [(ow _ (by omega) (by omega) h.o4).2]; exact h.s4, by rw [rd _ (by omega) (by omega)]; exact h.t0,
    by rw [rd _ (by omega) (by omega)]; exact h.t8, (ow _ (by omega) (by omega) h.o6).1,
    by rw [(ow _ (by omega) (by omega) h.o6).2]; exact h.s6, by rw [rd _ (by omega) (by omega)]; exact h.p0,
    by rw [rd _ (by omega) (by omega)]; exact h.p8⟩

/-- The spans across a call whose `KeepsOut` leaves their blocks. -/
theorem Spans.keepsO {m m' : Mem} {L L' : List Nat} {b i b' i' N tb to tn : Nat} {sp : Value} {n M : Nat}
    {own : Nat → Prop} (h : Spans m L b i N tb to tn sp n) (hL : ∀ y, y = 5 ∨ y = 7 ∨ y = 10 → L'[y]? = L[y]?)
    (k : KeepsOut M m m' [] own) (lt : N + 66 ≤ M) (no : ∀ c, N + 59 ≤ c → c ≤ N + 65 → ¬own c) :
    Spans m' L' b' i' N tb to tn sp n := by
  have rd : ∀ c, N + 59 ≤ c → c ≤ N + 65 → ∀ off ty, m'.read (.ptr c off 0) ty = m.read (.ptr c off 0) ty :=
    fun c h1 h2 off ty => k.read c off 0 ty (by omega) (no c h1 h2) (by simp)
  have ow : ∀ c, N + 59 ≤ c → c ≤ N + 65 → m.Own c → m'.Own c ∧ (m'.blocks c).size = (m.blocks c).size :=
    fun c h1 h2 o => ⟨k.owned c (by omega) (no c h1 h2) o, (k.root c _ (by omega) (no c h1 h2) o.root).2.1⟩
  have mvv : ∀ {y c ty v}, Val m (F copyShortFn L b i) y c ty v → N + 59 ≤ c → c ≤ N + 65 → L'[y]? = L[y]? →
      Val m' (F copyShortFn L' b' i') y c ty v := fun hv h1 h2 hy =>
    ⟨⟨⟨by show L'[_]? = _; rw [hy]; exact hv.loc.1, hv.loc.2⟩, (ow _ h1 h2 hv.own).1,
      by rw [(ow _ h1 h2 hv.own).2]; exact hv.size⟩, by rw [rd _ h1 h2]; exact hv.read⟩
  exact ⟨mvv h.v5 (by omega) (by omega) (hL 5 (by decide)), mvv h.v7 (by omega) (by omega) (hL 7 (by decide)),
    mvv h.v10 (by omega) (by omega) (hL 10 (by decide)), (ow _ (by omega) (by omega) h.o4).1,
    by rw [(ow _ (by omega) (by omega) h.o4).2]; exact h.s4, by rw [rd _ (by omega) (by omega)]; exact h.t0,
    by rw [rd _ (by omega) (by omega)]; exact h.t8, (ow _ (by omega) (by omega) h.o6).1,
    by rw [(ow _ (by omega) (by omega) h.o6).2]; exact h.s6, by rw [rd _ (by omega) (by omega)]; exact h.p0,
    by rw [rd _ (by omega) (by omega)]; exact h.p8⟩

/-- A store keeps every block's size. -/
theorem store_size {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') (b : Nat) :
    (m'.blocks b).size = (m.blocks b).size := by
  obtain ⟨b1, off, t, a, rfl, same, -, -, rfl⟩ := store_ok h
  by_cases e : b = b1
  · subst e; simp [Mem.set_same, Blk.put, ← same.2.1]
  · rw [Mem.set_other _ _ e]

/-- The objects `copyShort` writes below its frame: the target's first `n` bytes. -/
abbrev TRs (tb to n : Nat) : List (Value × Nat) := [(.ptr tb to 0, n)]

/-- A write of `w` of the target's bytes from `base`, within its first `n`, keeps the frame's invariant. -/
theorem inv_write {m0 m m' : Mem} {L : List Nat} {tb to n base w : Nat}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (W : Writes m m' (.ptr tb (to + base) 0) w) (hb : base + w ≤ n) :
    Inv (TRs tb to n) (fun _ => False) m0 m' L :=
  I.call' ((KeepsOut.of_keeps (rs := [(.ptr tb (to + base) 0, w)]) (own := fun _ => False) (W.keeps.mono I.next)
    ⟨w, List.mem_singleton_self _, Nat.le_refl _⟩).weaken'
      (fun r hr => Or.inl ⟨_, List.mem_singleton_self _, by
        simp only [List.mem_singleton] at hr; subst hr; exact within_ptr (by omega) (by omega)⟩) (fun _ h => h))
    W.keeps.dead W.dead W.fresh W.next

/-- A target byte outside a write's `w` bytes from `base` reads as before. -/
theorem byte_keep {M : Nat} {m m' : Mem} {tb to base w : Nat} (k : Keeps M m m' (.ptr tb (to + base) 0) w)
    (lt : tb < M) {i : Nat} (h : i < base ∨ base + w ≤ i) :
    m'.read (.ptr tb (to + i) 0) i8 = m.read (.ptr tb (to + i) 0) i8 :=
  k.read tb (to + i) 0 i8 lt fun pb poff pt e => by
    cases e; right; simp only [MemTy.width]; omega

/-- The bytes of a word of `char`s written at `base`. -/
theorem bytes_written {m : Mem} {tb o : Nat} {y : Nat → Int} (hy : ∀ r < 8, -128 ≤ y r ∧ y r < 128)
    (h : m.read (.ptr tb o 0) (.int ⟨64, false⟩) = some (.int (wordOf 8 y))) :
    ∀ r < 8, m.read (.ptr tb (o + r) 0) i8 = some (.int (y r)) :=
  read_bytes_of_word ⟨64, false⟩ 8 rfl rfl hy h

theorem bytes_written4 {m : Mem} {tb o : Nat} {y : Nat → Int} (hy : ∀ r < 4, -128 ≤ y r ∧ y r < 128)
    (h : m.read (.ptr tb o 0) (.int ⟨32, false⟩) = some (.int (wordOf 4 y))) :
    ∀ r < 4, m.read (.ptr tb (o + r) 0) i8 = some (.int (y r)) :=
  read_bytes_of_word ⟨32, false⟩ 4 rfl rfl hy h

/-- The source's `n` bytes at `sb`, `so`, through `stg`, which may read them, as the `char`s `x`. -/
structure Src (m : Mem) (sb so : Nat) (stg : Tag) (n : Nat) (x : Nat → Int) : Prop where
  can : m.CanRead (.ptr sb so stg)
  rd : ∀ i < n, m.read (.ptr sb (so + i) stg) i8 = some (.int (x i))

theorem Src.blk {m m' : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} (h : Src m sb so stg n x)
    (e : m'.blocks sb = m.blocks sb) : Src m' sb so stg n x :=
  ⟨canRead_of_block_eq e h.can, fun i hi => by rw [read_of_block_eq e]; exact h.rd i hi⟩

theorem Src.keeps {M : Nat} {m m' : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} {p : Value} {w : Nat}
    (h : Src m sb so stg n x) (k : Keeps M m m' p w) (lt : sb < M) (ap : Apart p sb) : Src m' sb so stg n x :=
  ⟨k.can sb so stg lt ap h.can, fun i hi => by
    rw [k.read sb _ stg i8 lt fun pb poff pt e => Or.inl (ap pb poff pt e)]; exact h.rd i hi⟩

theorem Src.loads {m m' : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} (h : Src m sb so stg n x)
    (ld : Loads m m') (lt : sb < m.next) : Src m' sb so stg n x :=
  h.keeps (ld.keeps .null 0) lt fun _ _ _ e => by cases e

theorem Src.keepsO {M : Nat} {m m' : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} {own : Nat → Prop}
    (h : Src m sb so stg n x) (k : KeepsOut M m m' [] own) (lt : sb < M) (no : ¬own sb) : Src m' sb so stg n x :=
  ⟨k.can sb so stg lt no (by simp) h.can, fun i hi => by rw [k.read sb _ stg i8 lt no (by simp)]; exact h.rd i hi⟩

theorem Src.alive {m : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} (h : Src m sb so stg n x) :
    (m.blocks sb).alive = true := by
  obtain ⟨_, _, _, e, al, _⟩ := h.can; cases e; exact al

theorem Src.fit {m : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} (h : Src m sb so stg n x) (hn : 0 < n) :
    so + n ≤ (m.blocks sb).size := by
  have := (Mem.read_bounds (h.rd (n - 1) (by omega))).2
  simp [MemTy.width] at this; omega

/-- The bytes from `j` on. -/
theorem Src.drop {m : Mem} {sb so : Nat} {stg : Tag} {n : Nat} {x : Nat → Int} (h : Src m sb so stg n x) (j : Nat) :
    Src m sb (so + j) stg (n - j) (fun r => x (j + r)) :=
  ⟨h.can.move _, fun i hi => by rw [show so + j + i = so + (j + i) by omega]; exact h.rd _ (by omega)⟩

/-- The return: what the frame leaves is `CopyPost`. -/
theorem cs_ret {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to n : Nat} {x : Nat → Int}
    {vs0 : List Value} (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (lt : tb < m0.next) (own : m0.Own tb)
    (fin : ∀ i < n, m.read (.ptr tb (to + i) 0) i8 = some (.int (x i))) :
    Fin P o (St m k (F copyShortFn L 3 0)) (CopyPost tb to n x m0 vs0) := by
  have st : P.step o (St m k (F copyShortFn L 3 0)) =
      { mem := m.release (F copyShortFn L 3 0), made := k, stack := [], status := .ret none } :=
    step_ret_none' rfl
  obtain ⟨kF, freshF, deadF, nextF⟩ := I.release (fr := F copyShortFn L 3 0) rfl
  have bF : (m.release (F copyShortFn L 3 0)).blocks tb = m.blocks tb :=
    release_low (fr := F copyShortFn L 3 0) I.above lt
  exact (Reach.one st).done (r := .ret none) ⟨rfl, rfl⟩
    ⟨fun i hi => by rw [read_of_block_eq bF]; exact fin i hi,
     ⟨kF.single, BoxInt.Mem.Root.canWrite (kF.owned tb lt id own).root to, freshF, nextF, deadF⟩⟩

theorem wordOf_lt64 (x : Nat → Int) : wordOf 8 x < 2 ^ 64 := by
  have := wordOf_lt 8 x
  omega

theorem wordOf_lt32 (x : Nat → Int) : wordOf 4 x < 2 ^ 32 := by
  have := wordOf_lt 4 x
  omega

/-- A call that writes only an object local of `copyShort` from `m0.next` on keeps the frame's invariant. -/
theorem inv_local {m0 m m' : Mem} {L : List Nat} {rs : List (Value × Nat)} {c w : Nat}
    (I : Inv rs (fun _ => False) m0 m L) (W : Writes m m' (.ptr c 0 0) w) (hc : m0.next ≤ c) :
    Inv rs (fun _ => False) m0 m' L :=
  I.call' ((bits_keepsOut_of_keeps W.keeps I.next fun _ _ _ e => by cases e; exact hc).weaken
    (fun _ h => absurd h (List.not_mem_nil)) (fun _ h => h)) W.keeps.dead W.dead W.fresh W.next

/-! ### Block 5: the first word, then the last, at `count - 8` -/

set_option maxHeartbeats 8000000 in
theorem cs_b5 {P : Program} (found_w : P.find writeWordFn.name = some writeWordFn)
    (found_s : P.find subspanFn_2.name = some subspanFn_2)
    (spec_w : ∀ b o n W, Triple P writeWordFn (WritePre 64 b o n W) (WritePost 64 8 b o n W))
    (spec_s : ∀ r t b o tg n i, Triple P subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n c12 c13 : Nat} {sp : Value} {x : Nat → Int}
    {vs0 : List Value}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 5 0 m0.next tb to tn sp n)
    (v12 : Val m (F copyShortFn L 5 0) 12 c12 u64 (.int (wordOf 8 x)))
    (v13 : Val m (F copyShortFn L 5 0) 13 c13 u64 (.int (wordOf 8 fun r => x (n - 8 + r))))
    (c13lo : m0.next + 66 ≤ c13) (c13hi : c13 < m.next) (mlo : m0.next + 66 ≤ m.next)
    (l26 : L[26]? = some (m0.next + 26)) (l27 : L[27]? = some (m0.next + 27)) (l28 : L[28]? = some (m0.next + 28))
    (tlt : tb < m0.next) (own0 : m0.Own tb) (fit0 : to + tn ≤ (m0.blocks tb).size)
    (n8 : 8 ≤ n) (n23 : n ≤ 23) (ntn : n ≤ tn) (tnlt : tn < 2 ^ 64) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128)
    (mid : 16 < n → ∀ i, 8 ≤ i → i < 16 → m.read (.ptr tb (to + i) 0) i8 = some (.int (x i))) :
    Fin P o (St m k (F copyShortFn L 5 0)) (CopyPost tb to n x m0 vs0) := by
  have hn := I.next
  have ownT : ∀ {m' : Mem} {L' : List Nat}, Inv (TRs tb to n) (fun _ => False) m0 m' L' →
      m'.Own tb ∧ (m'.blocks tb).size = (m0.blocks tb).size :=
    fun I' => ⟨I'.keeps.owned tb tlt id own0, (I'.keeps.root tb _ tlt id own0.root).2.1⟩
  -- `writeWord(target, first)`.
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F copyShortFn L 5 0))
    (spec_w tb to tn (wordOf 8 x)) rfl rfl rfl
    (operands_cons (TbcHeap.Flow.op_at S.v5 S.o4 S.t0) (operands_cons (TbcHeap.Flow.op_at S.v5 S.o4 S.t8)
      (operands_cons v12.operand operands_nil))) found_w
    ⟨I.fresh, rfl, tnlt, wordOf_lt64 x, (ownT I).1, by rw [(ownT I).2]; exact fit0⟩
  cases r1 with
  | trap => exact absurd hp1.1 (by omega)
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨-, rd1, W1⟩ := hp1
  replace W1 : Writes m m1 (.ptr tb to 0) 8 := W1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have R1 : Reach P o (St m k (F copyShortFn L 5 0)) (St m1 k1 (F copyShortFn L 5 1)) :=
    Reach.step ⟨n1, hs1⟩ (step_resume rfl)
  have I1 : Inv (TRs tb to n) (fun _ => False) m0 m1 L := inv_write (base := 0) I W1 (by omega)
  have S1 : Spans m1 L 5 1 m0.next tb to tn sp n :=
    S.keeps (fun _ _ => rfl) W1.keeps mlo fun c h1 _ _ _ _ e => by cases e; omega
  have v13' : Val m1 (F copyShortFn L 5 1) 13 c13 u64 (.int (wordOf 8 fun r => x (n - 8 + r))) :=
    (v13.of_keeps W1.keeps c13hi fun _ _ _ e => by cases e; omega).next
  have first1 : ∀ r < 8, m1.read (.ptr tb (to + r) 0) i8 = some (.int (x r)) :=
    bytes_written (fun r hr => hx r (by omega)) rd1
  have mid1 : 16 < n → ∀ i, 8 ≤ i → i < 16 → m1.read (.ptr tb (to + i) 0) i8 = some (.int (x i)) := fun h i h1 h2 => by
    rw [byte_keep (base := 0) W1.keeps (show tb < m.next by omega) (Or.inr (by omega))]; exact mid h i h1 h2
  have hn1 := W1.next
  -- `live 26`, the span `target.subspan(count - 8)`.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := o) (fn := copyShortFn) (k := k1) (b := 5) (i := 1) I1 rfl l26 rfl
  generalize hL2 : L.set 26 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 26 → L2[y]? = L[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have len : 26 < L.length := Nat.lt_of_not_le fun h => by rw [List.getElem?_eq_none h] at l26; cases l26
  have l2 : L2[26]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self len
  -- `live 27`, `&span` into it.
  obtain ⟨m3, R3, v27, I3, n3, e3⟩ := live_assign (P := P) (o := o) (fn := copyShortFn) (k := k1) (b := 5) (i := 2) (x := 27) (ty := .ptr)
    (rv := .use (.addr 26)) (v := .ptr m1.next 0 0) I2 rfl (by rw [g2 27 (by decide)]; exact l27) rfl rfl
    (fun m' _ => by
      have : (L2.set 27 m2.next)[26]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l2]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 27 m2.next = L3 at R3 v27 I3
  have g3 : ∀ y, y ≠ 27 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have S3 : Spans m3 L3 5 4 m0.next tb to tn sp n :=
    S1.mv (fun y hy => by rw [g3 y (by omega), g2 y (by omega)]) fun c h1 h2 => by
      rw [e3 c (by omega) (by omega), e2 c (by omega) (by omega)]
  -- `live 28`, `count - 8` into it.
  obtain ⟨m4, R4, v28, I4, n4, e4⟩ := live_assign (P := P) (o := o) (fn := copyShortFn) (k := k1) (b := 5) (i := 4) (x := 28) (ty := u64)
    (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.const 8)) (v := .int ((n - 8 : Nat) : Int)) I3 rfl
    (by rw [g3 28 (by decide), g2 28 (by decide)]; exact l28) rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L3.set 28 m3.next) (b' := 5) (i' := 5) S3.v10
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (int_const 8) (sub_eval (by omega) n8))
    (holds64 (by omega))
  generalize hL4 : L3.set 28 m3.next = L4 at R4 v28 I4
  have g4 : ∀ y, y ≠ 28 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have S4 : Spans m4 L4 5 6 m0.next tb to tn sp n :=
    S3.mv (fun y hy => g4 y (by omega)) fun c h1 h2 => e4 c (by omega) (by omega)
  have v27' : Val m4 (F copyShortFn L4 5 6) 27 m2.next .ptr (.ptr m1.next 0 0) :=
    vmv v27 (g4 27 (by decide)) (e4 _ (by omega) (by omega))
  have own4 : m4.Own m1.next := own2.of_block_eq (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have size4 : (m4.blocks m1.next).size = 16 := by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)]; exact size2
  have T4 := ownT I4
  -- `target.subspan(count - 8)`.
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := o) (s := St m4 k1 (F copyShortFn L4 5 6))
    (spec_s (.ptr m1.next 0 0) (.ptr (m0.next + 59) 0 0) tb to 0 tn (n - 8)) rfl rfl rfl
    (operands_cons v27'.operand (operands_cons S4.v5.operand (operands_cons v28.operand
      (operands_cons (operand_const _) operands_nil)))) found_s
    ⟨I4.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own4.root 0, fun _ _ _ e => by cases e; rw [size4]; decide,
      S4.o4.root.canRead 0, S4.t0, S4.t8, tnlt, T4.1.1, by rw [T4.2]; exact fit0,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  cases r5 with
  | trap => exact absurd hp5.1 (by omega)
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨-, rp5, rn5, W5⟩ := hp5
  replace W5 : Writes m4 m5 (.ptr m1.next 0 0) 16 := W5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have I5 : Inv (TRs tb to n) (fun _ => False) m0 m5 L4 := inv_local I4 W5 (by omega)
  have own5 : m5.Own m1.next := W5.keeps.own _ (by omega) own4
  have v27'' : Val m5 (F copyShortFn L4 5 7) 27 m2.next .ptr (.ptr m1.next 0 0) :=
    (v27'.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have v13'' : Val m5 (F copyShortFn L4 5 7) 13 c13 u64 (.int (wordOf 8 fun r => x (n - 8 + r))) := by
    have a := vmv (L' := L4) (b' := 5) (i' := 6) v13' (by rw [g4 13 (by decide), g3 13 (by decide), g2 13 (by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
    exact (a.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have T5 := ownT I5
  have rd5 : ∀ i, m5.read (.ptr tb (to + i) 0) i8 = m1.read (.ptr tb (to + i) 0) i8 := fun i => by
    rw [W5.keeps.read tb _ 0 i8 (by omega) fun _ _ _ e => by cases e; exact Or.inl (by omega),
      read_of_block_eq (e4 tb (by omega) (by omega)), read_of_block_eq (e3 tb (by omega) (by omega)),
      read_of_block_eq (e2 tb (by omega) (by omega))]
  have rn5' : m5.read ((Value.ptr m1.next 0 0).shift 8) u64 = some (.int ((tn - (n - 8) : Nat) : Int)) := by
    rw [rn5]; congr 2; omega
  -- `writeWord(target.subspan(count - 8), last)`.
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := o) (s := St m5 k5 (F copyShortFn L4 5 7))
    (spec_w tb (to + (n - 8)) (tn - (n - 8)) (wordOf 8 fun r => x (n - 8 + r))) rfl rfl rfl
    (operands_cons (TbcHeap.Flow.op_at v27'' own5 rp5) (operands_cons (TbcHeap.Flow.op_at v27'' own5 rn5')
      (operands_cons v13''.operand operands_nil))) found_w
    ⟨I5.fresh, rfl, by omega, wordOf_lt64 _, T5.1, by rw [T5.2]; omega⟩
  cases r6 with
  | trap => exact absurd hp6.1 (by omega)
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨-, rd6, W6⟩ := hp6
  replace W6 : Writes m5 m6 (.ptr tb (to + (n - 8)) 0) 8 := W6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have hn5 := W5.next
  have I6 : Inv (TRs tb to n) (fun _ => False) m0 m6 L4 := inv_write (base := n - 8) I5 W6 (by omega)
  have last6 : ∀ r < 8, m6.read (.ptr tb (to + (n - 8) + r) 0) i8 = some (.int (x (n - 8 + r))) :=
    bytes_written (fun r hr => hx _ (by omega)) rd6
  -- `dead 26`, and on to the return.
  have l26' : L4[26]? = some m1.next := by rw [g4 26 (by decide), g3 26 (by decide)]; exact l2
  obtain ⟨st7, I7⟩ := step_dead (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 5) (i := 8) I6 rfl l26'
  have st8 : P.step o (St (m6.endBlock m1.next) k6 (F copyShortFn L4 5 9)) =
      St (m6.endBlock m1.next) k6 (F copyShortFn L4 3 0) := step_goto' rfl
  have fin : ∀ i < n, (m6.endBlock m1.next).read (.ptr tb (to + i) 0) i8 = some (.int (x i)) := by
    intro i hi
    rw [read_endBlock_other (by omega)]
    by_cases hl : n - 8 ≤ i
    · have := last6 (i - (n - 8)) (by omega)
      rw [show to + (n - 8) + (i - (n - 8)) = to + i by omega, show n - 8 + (i - (n - 8)) = i by omega] at this
      exact this
    · rw [byte_keep W6.keeps (show tb < m5.next by omega) (Or.inl (by omega)), rd5 i]
      by_cases h8 : i < 8
      · exact first1 i h8
      · exact mid1 (by omega) i (by omega) (by omega)
  have R : Reach P o (St m k (F copyShortFn L 5 0)) (St (m6.endBlock m1.next) k6 (F copyShortFn L4 3 0)) :=
    (((((((R1.step st2).trans R3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl)).trans ⟨n6, hs6⟩).step
      (step_resume rfl) |>.step st7).step st8
  exact R.fin (cs_ret I7 tlt own0 fin)

/-! ### Block 4: the middle word, `[8, 16)`, when the count passes 16 -/

set_option maxHeartbeats 8000000 in
theorem cs_b4 {P : Program} (found_w : P.find writeWordFn.name = some writeWordFn)
    (found_s : P.find subspanFn_2.name = some subspanFn_2) (found_s' : P.find subspanFn_3.name = some subspanFn_3)
    (found_r : P.find readWordFn.name = some readWordFn)
    (spec_w : ∀ b o n W, Triple P writeWordFn (WritePre 64 b o n W) (WritePost 64 8 b o n W))
    (spec_s : ∀ r t b o tg n i, Triple P subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_s' : ∀ r t b o tg n i, Triple P subspanFn_3 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_r : ∀ b o tg n x, Triple P readWordFn (WordPre 8 b o tg n x) (WordPost 8 n x))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n c12 c13 sb so : Nat} {stg : Tag} {x : Nat → Int}
    {vs0 : List Value}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 4 0 m0.next tb to tn (.ptr sb so stg) n)
    (v12 : Val m (F copyShortFn L 4 0) 12 c12 u64 (.int (wordOf 8 x)))
    (v13 : Val m (F copyShortFn L 4 0) 13 c13 u64 (.int (wordOf 8 fun r => x (n - 8 + r))))
    (c12lo : m0.next + 66 ≤ c12) (c12hi : c12 < m.next) (c13lo : m0.next + 66 ≤ c13) (c13hi : c13 < m.next)
    (mlo : m0.next + 66 ≤ m.next)
    (lx : ∀ y, 19 ≤ y → y ≤ 28 → L[y]? = some (m0.next + y))
    (tlt : tb < m0.next) (own0 : m0.Own tb) (fit0 : to + tn ≤ (m0.blocks tb).size)
    (n16 : 16 < n) (n23 : n ≤ 23) (ntn : n ≤ tn) (tnlt : tn < 2 ^ 64) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128)
    (slt : sb < m0.next) (SR : Src m sb so stg n x) :
    Fin P o (St m k (F copyShortFn L 4 0)) (CopyPost tb to n x m0 vs0) := by
  have hn := I.next
  have ownT : ∀ {m' : Mem} {L' : List Nat}, Inv (TRs tb to n) (fun _ => False) m0 m' L' →
      m'.Own tb ∧ (m'.blocks tb).size = (m0.blocks tb).size :=
    fun I' => ⟨I'.keeps.owned tb tlt id own0, (I'.keeps.root tb _ tlt id own0.root).2.1⟩
  -- `live 19`, `target.subspan(8)`'s object; `live 20`, `&19` into it.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := o) (k := k) (fn := copyShortFn) (b := 4) (i := 0)
    I rfl (lx 19 (by decide) (by decide)) rfl
  generalize hL1 : L.set 19 m.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 19 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have len : 28 < L.length := Nat.lt_of_not_le fun h => by
    have := lx 28 (by decide) (by decide); rw [List.getElem?_eq_none h] at this; cases this
  have l1 : L1[19]? = some m.next := by rw [← hL1]; exact List.getElem?_set_self (by omega)
  obtain ⟨m2, R2, v20, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := copyShortFn) (b := 4) (i := 1)
    (x := 20) (ty := .ptr) (rv := .use (.addr 19)) (v := .ptr m.next 0 0) I1 rfl
    (by rw [g1 20 (by decide)]; exact lx 20 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 20 m1.next)[19]? = some m.next := by rw [List.getElem?_set_ne (by decide), l1]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 20 m1.next = L2 at R2 v20 I2
  have g2 : ∀ y, y ≠ 20 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have S2 : Spans m2 L2 4 3 m0.next tb to tn (.ptr sb so stg) n :=
    S.mv (fun y hy => by rw [g2 y (by omega), g1 y (by omega)]) fun c h1 h2 => by
      rw [e2 c (by omega) (by omega), e1 c (by omega) (by omega)]
  have own2 : m2.Own m.next := own1.of_block_eq (e2 _ (by omega) (by omega))
  have size2 : (m2.blocks m.next).size = 16 := by rw [e2 _ (by omega) (by omega)]; exact size1
  have T2 := ownT I2
  -- `target.subspan(8)`.
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := o) (s := St m2 k (F copyShortFn L2 4 3))
    (spec_s (.ptr m.next 0 0) (.ptr (m0.next + 59) 0 0) tb to 0 tn 8) rfl rfl rfl
    (operands_cons v20.operand (operands_cons S2.v5.operand (operands_cons (operand_const _)
      (operands_cons (operand_const _) operands_nil)))) found_s
    ⟨I2.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own2.root 0, fun _ _ _ e => by cases e; rw [size2]; decide,
      S2.o4.root.canRead 0, S2.t0, S2.t8, tnlt, T2.1.1, by rw [T2.2]; exact fit0,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  cases r3 with
  | trap => exact absurd hp3.1 (by omega)
  | unwind _ => exact hp3.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp3.elim
  | none =>
  obtain ⟨-, rp3, rn3, W3⟩ := hp3
  replace W3 : Writes m2 m3 (.ptr m.next 0 0) 16 := W3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  have hn2 := I2.next
  have I3 : Inv (TRs tb to n) (fun _ => False) m0 m3 L2 := inv_local I2 W3 (by omega)
  have own3 : m3.Own m.next := W3.keeps.own _ (by omega) own2
  have hn3 := W3.next
  have S3 : Spans m3 L2 4 4 m0.next tb to tn (.ptr sb so stg) n :=
    S2.keeps (fun _ _ => rfl) W3.keeps (by omega) fun c h1 h2 _ _ _ e => by cases e; omega
  have v20' : Val m3 (F copyShortFn L2 4 4) 20 m1.next .ptr (.ptr m.next 0 0) :=
    (v20.of_keeps W3.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have rn3' : m3.read ((Value.ptr m.next 0 0).shift 8) u64 = some (.int ((tn - 8 : Nat) : Int)) := by
    rw [rn3]; congr 2; omega
  -- `live 21`, its data; `live 22`, its size.
  obtain ⟨m4, R4, v21, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 4) (i := 4)
    (x := 21) (ty := .ptr) (rv := .use (.copy (.«at» 20 0 .ptr))) (v := .ptr tb (to + 8) 0) I3 rfl
    (by rw [g2 21 (by decide), g1 21 (by decide)]; exact lx 21 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_use (TbcHeap.Flow.op_at (vmv (L' := L2.set 21 m3.next) (b' := 4) (i' := 5) v20'
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (own3.of_block_eq (e _ (by omega) (by omega)))
      (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp3))) rfl
  generalize hL4 : L2.set 21 m3.next = L4 at R4 v21 I4
  have g4 : ∀ y, y ≠ 21 → L4[y]? = L2[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m5, R5, v22, I5, n5, e5⟩ := live_assign (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 4) (i := 6)
    (x := 22) (ty := u64) (rv := .use (.copy (.«at» 20 8 u64))) (v := .int ((tn - 8 : Nat) : Int)) I4 rfl
    (by rw [g4 22 (by decide), g2 22 (by decide), g1 22 (by decide)]; exact lx 22 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_use (TbcHeap.Flow.op_at (vmv (L' := L4.set 22 m4.next) (b' := 4) (i' := 7) v20'
      (by rw [List.getElem?_set_ne (by decide), g4 20 (by decide)])
      (by rw [e _ (by omega) (by omega), e4 _ (by omega) (by omega)]))
      (own3.of_block_eq (by rw [e _ (by omega) (by omega), e4 _ (by omega) (by omega)]))
      (by rw [read_of_block_eq (e _ (by omega) (by omega)), read_of_block_eq (e4 _ (by omega) (by omega))]; exact rn3')))
    (holds64 (by omega))
  generalize hL5 : L4.set 22 m4.next = L5 at R5 v22 I5
  have g5 : ∀ y, y ≠ 22 → L5[y]? = L4[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have S5 : Spans m5 L5 4 8 m0.next tb to tn (.ptr sb so stg) n :=
    S3.mv (fun y hy => by rw [g5 y (by omega), g4 y (by omega)]) fun c h1 h2 => by
      rw [e5 c (by omega) (by omega), e4 c (by omega) (by omega)]
  have SR5 : Src m5 sb so stg n x :=
    ((((SR.blk (e1 sb (by omega) (by omega))).blk (e2 sb (by omega) (by omega))).keeps W3.keeps (by omega)
      fun _ _ _ e => by cases e; omega).blk (e4 sb (by omega) (by omega))).blk (e5 sb (by omega) (by omega))
  have hn4 : m4.next = m3.next + 1 := n4
  -- `live 23`, `source.subspan(8)`'s object; `live 24`, `&23` into it.
  obtain ⟨m6, st6, own6, size6, I6, n6, e6⟩ := live_obj (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 4) (i := 8)
    I5 rfl (by rw [g5 23 (by decide), g4 23 (by decide), g2 23 (by decide), g1 23 (by decide)]; exact lx 23 (by decide) (by decide)) rfl
  generalize hL6 : L5.set 23 m5.next = L6 at st6 I6
  have g6 : ∀ y, y ≠ 23 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have l6 : L6[23]? = some m5.next := by
    rw [← hL6]; exact List.getElem?_set_self (by rw [← hL5, ← hL4, ← hL2, ← hL1]; simp; omega)
  obtain ⟨m7, R7, v24, I7, n7, e7⟩ := live_assign (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 4) (i := 9)
    (x := 24) (ty := .ptr) (rv := .use (.addr 23)) (v := .ptr m5.next 0 0) I6 rfl
    (by rw [g6 24 (by decide), g5 24 (by decide), g4 24 (by decide), g2 24 (by decide), g1 24 (by decide)]; exact lx 24 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L6.set 24 m6.next)[23]? = some m5.next := by rw [List.getElem?_set_ne (by decide), l6]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL7 : L6.set 24 m6.next = L7 at R7 v24 I7
  have g7 : ∀ y, y ≠ 24 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have S7 : Spans m7 L7 4 11 m0.next tb to tn (.ptr sb so stg) n :=
    S5.mv (fun y hy => by rw [g7 y (by omega), g6 y (by omega)]) fun c h1 h2 => by
      rw [e7 c (by omega) (by omega), e6 c (by omega) (by omega)]
  have SR7 : Src m7 sb so stg n x := (SR5.blk (e6 sb (by omega) (by omega))).blk (e7 sb (by omega) (by omega))
  have own7 : m7.Own m5.next := own6.of_block_eq (e7 _ (by omega) (by omega))
  have size7 : (m7.blocks m5.next).size = 16 := by rw [e7 _ (by omega) (by omega)]; exact size6
  -- `source.subspan(8)`.
  obtain ⟨n8, r8, m8, hp8, ha8⟩ := call_rule (o := o) (s := St m7 k3 (F copyShortFn L7 4 11))
    (spec_s' (.ptr m5.next 0 0) (.ptr (m0.next + 61) 0 0) sb so stg n 8) rfl rfl rfl
    (operands_cons v24.operand (operands_cons S7.v7.operand (operands_cons (operand_const _)
      (operands_cons (operand_const _) operands_nil)))) found_s'
    ⟨I7.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own7.root 0, fun _ _ _ e => by cases e; rw [size7]; decide,
      S7.o6.root.canRead 0, S7.p0, S7.p8, by omega, SR7.alive, SR7.fit (by omega),
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  cases r8 with
  | trap => exact absurd hp8.1 (by omega)
  | unwind _ => exact hp8.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp8.elim
  | none =>
  obtain ⟨-, rp8, rn8, W8⟩ := hp8
  replace W8 : Writes m7 m8 (.ptr m5.next 0 0) 16 := W8
  obtain ⟨k8, hs8⟩ := ha8.ret_ex
  have hn7 := I7.next
  have hn8 := W8.next
  have I8 : Inv (TRs tb to n) (fun _ => False) m0 m8 L7 := inv_local I7 W8 (by omega)
  have own8 : m8.Own m5.next := W8.keeps.own _ (by omega) own7
  have SR8 : Src m8 sb so stg n x := SR7.keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega
  have S8 : Spans m8 L7 4 12 m0.next tb to tn (.ptr sb so stg) n :=
    S7.keeps (fun _ _ => rfl) W8.keeps (by omega) fun c h1 h2 _ _ _ e => by cases e; omega
  have v24' : Val m8 (F copyShortFn L7 4 12) 24 m6.next .ptr (.ptr m5.next 0 0) :=
    (v24.of_keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have rn8' : m8.read ((Value.ptr m5.next 0 0).shift 8) u64 = some (.int ((n - 8 : Nat) : Int)) := by
    rw [rn8]; congr 2; omega
  -- `live 25`, `readWord(source.subspan(8))` into it.
  obtain ⟨m9, k9, R9, v25, I9, K9, lt9⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k8) (fn := copyShortFn) (callee := readWordFn)
    (b := 4) (i := 12) (x := 25) (ty := u64) (U := .int (wordOf 8 fun r => x (8 + r))) I8 rfl
    (by rw [g7 25 (by decide), g6 25 (by decide), g5 25 (by decide), g4 25 (by decide), g2 25 (by decide),
      g1 25 (by decide)]; exact lx 25 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (TbcHeap.Flow.op_at (vmv (L' := L7.set 25 m8.next) (b' := 4) (i' := 13) v24'
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (own8.of_block_eq (e _ (by omega) (by omega)))
        (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rp8))
      (operands_cons (TbcHeap.Flow.op_at (vmv (L' := L7.set 25 m8.next) (b' := 4) (i' := 13) v24'
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (own8.of_block_eq (e _ (by omega) (by omega)))
        (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact rn8')) operands_nil))
    found_r (spec_r sb (so + 8) stg (n - 8) fun r => x (8 + r))
    (fun m' I' e => by
      have SR' := (SR8.drop 8).blk (e sb (by omega) (by omega))
      exact ⟨I'.fresh, rfl, by omega, SR'.alive, by have := SR'.fit (by omega); omega, SR'.can,
        fun _ r hr => SR'.rd r (by omega)⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    (holds64 (wordOf_lt64 _))
  generalize hL9 : L7.set 25 m8.next = L9 at R9 v25 I9
  have g9 : ∀ y, y ≠ 25 → L9[y]? = L7[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have hn9 : m8.next < m9.next := lt9
  have nmv : ∀ {y c ty v}, Val m8 (F copyShortFn L7 4 12) y c ty v → c < m8.next → c ≠ m0.next + 25 → y ≠ 25 →
      Val m9 (F copyShortFn L9 4 14) y c ty v := fun h lt ne hy =>
    TbcHeap.Flow.vmvO h (g9 _ hy) K9 lt ne
  -- `writeWord(target.subspan(8), readWord(source.subspan(8)))`.
  have v21' : Val m9 (F copyShortFn L9 4 14) 21 m3.next .ptr (.ptr tb (to + 8) 0) :=
    nmv ((vmv (L' := L7) (b' := 4) (i' := 11) v21 (by rw [g7 21 (by decide), g6 21 (by decide), g5 21 (by decide)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])).of_keeps W8.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next (by omega) (by omega) (by decide)
  have v22' : Val m9 (F copyShortFn L9 4 14) 22 m4.next u64 (.int ((tn - 8 : Nat) : Int)) :=
    nmv ((vmv (L' := L7) (b' := 4) (i' := 11) v22 (by rw [g7 22 (by decide), g6 22 (by decide)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)])).of_keeps W8.keeps
      (by omega) fun _ _ _ e => by cases e; omega).next (by omega) (by omega) (by decide)
  have T9 := ownT I9
  obtain ⟨n10, r10, m10, hp10, ha10⟩ := call_rule (o := o) (s := St m9 k9 (F copyShortFn L9 4 14))
    (spec_w tb (to + 8) (tn - 8) (wordOf 8 fun r => x (8 + r))) rfl rfl rfl
    (operands_cons v21'.operand (operands_cons v22'.operand (operands_cons v25.operand operands_nil))) found_w
    ⟨I9.fresh, rfl, by omega, wordOf_lt64 _, T9.1, by rw [T9.2]; omega⟩
  cases r10 with
  | trap => exact absurd hp10.1 (by omega)
  | unwind _ => exact hp10.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp10.elim
  | none =>
  obtain ⟨-, rd10, W10⟩ := hp10
  replace W10 : Writes m9 m10 (.ptr tb (to + 8) 0) 8 := W10
  obtain ⟨k10, hs10⟩ := ha10.ret_ex
  have hn10 := W10.next
  have I10 : Inv (TRs tb to n) (fun _ => False) m0 m10 L9 := inv_write (base := 8) I9 W10 (by omega)
  have mid10 : ∀ r < 8, m10.read (.ptr tb (to + 8 + r) 0) i8 = some (.int (x (8 + r))) :=
    bytes_written (fun r hr => hx _ (by omega)) rd10
  -- `dead 19`, `dead 23`, and on to block 5.
  have l19 : L9[19]? = some m.next := by
    rw [g9 19 (by decide), g7 19 (by decide), g6 19 (by decide), g5 19 (by decide), g4 19 (by decide),
      g2 19 (by decide)]; exact l1
  have l23 : L9[23]? = some m5.next := by rw [g9 23 (by decide), g7 23 (by decide)]; exact l6
  obtain ⟨st11, I11⟩ := step_dead (P := P) (o := o) (k := k10) (fn := copyShortFn) (b := 4) (i := 15) I10 rfl l19
  obtain ⟨st12, I12⟩ := step_dead (P := P) (o := o) (k := k10) (fn := copyShortFn) (b := 4) (i := 16) I11 rfl l23
  have st13 : P.step o (St ((m10.endBlock m.next).endBlock m5.next) k10 (F copyShortFn L9 4 17)) =
      St ((m10.endBlock m.next).endBlock m5.next) k10 (F copyShortFn L9 5 0) := step_goto' rfl
  have eF : ∀ c, c ≠ m.next → c ≠ m5.next →
      ((m10.endBlock m.next).endBlock m5.next).blocks c = m10.blocks c := fun c h1 h2 => by
    rw [Mem.endBlock_other _ h2, Mem.endBlock_other _ h1]
  have SF : Spans ((m10.endBlock m.next).endBlock m5.next) L9 5 0 m0.next tb to tn (.ptr sb so stg) n :=
    ((S8.keepsO (L' := L9) (b' := 4) (i' := 14) (fun y hy => g9 y (by omega)) K9 (by omega) fun c h1 h2 e => by
      omega).keeps (L' := L9) (b' := 4) (i' := 15) (fun _ _ => rfl) W10.keeps (by omega)
        fun c h1 h2 _ _ _ e => by cases e; omega).mv (fun _ _ => rfl) fun c h1 h2 => eF c (by omega) (by omega)
  have mvc : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val m (F copyShortFn L 4 0) y c ty v → m0.next + 66 ≤ c →
      c < m.next → (y < 19 ∨ 25 < y) →
      Val ((m10.endBlock m.next).endBlock m5.next) (F copyShortFn L9 5 0) y c ty v := by
    intro y c ty v h h1 h2 hy
    have a := vmv (L' := L2) (b' := 4) (i' := 3) h (by rw [g2 y (by omega), g1 y (by omega)])
      (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
    have b := a.of_keeps W3.keeps (by omega) fun _ _ _ e => by cases e; omega
    have c' := vmv (L' := L7) (b' := 4) (i' := 11) b
      (by rw [g7 y (by omega), g6 y (by omega), g5 y (by omega), g4 y (by omega)])
      (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega),
        e4 _ (by omega) (by omega)])
    have d := (c'.of_keeps W8.keeps (by omega) fun _ _ _ e => by cases e; omega).next
    have e' := nmv d (by omega) (by omega) (by rintro rfl; omega)
    have f := e'.of_keeps W10.keeps (by omega) fun _ _ _ e => by cases e; omega
    exact vmv f rfl (eF c (by omega) (by omega))
  have R : Reach P o (St m k (F copyShortFn L 4 0))
      (St ((m10.endBlock m.next).endBlock m5.next) k10 (F copyShortFn L9 5 0)) :=
    ((((((((Reach.one st1).trans R2).trans ⟨n3, hs3⟩).step (step_resume rfl)).trans R4).trans R5).step st6).trans
      R7) |>.trans ⟨n8, hs8⟩ |>.step (step_resume rfl) |>.trans R9 |>.trans ⟨n10, hs10⟩ |>.step (step_resume rfl)
      |>.step st11 |>.step st12 |>.step st13
  have midF : 16 < n → ∀ i, 8 ≤ i → i < 16 →
      ((m10.endBlock m.next).endBlock m5.next).read (.ptr tb (to + i) 0) i8 = some (.int (x i)) := by
    intro _ i h1 h2
    rw [read_of_block_eq (eF tb (by omega) (by omega))]
    have := mid10 (i - 8) (by omega)
    rw [show to + 8 + (i - 8) = to + i by omega, show 8 + (i - 8) = i by omega] at this
    exact this
  exact R.fin (cs_b5 found_w found_s spec_w spec_s I12 SF (mvc _ _ _ _ v12 c12lo c12hi (by omega))
    (mvc _ _ _ _ v13 c13lo c13hi (by omega)) c13lo (by simp; omega) (by simp; omega)
    (by rw [g9 26 (by decide), g7 26 (by decide), g6 26 (by decide), g5 26 (by decide), g4 26 (by decide),
      g2 26 (by decide), g1 26 (by decide)]; exact lx 26 (by decide) (by decide))
    (by rw [g9 27 (by decide), g7 27 (by decide), g6 27 (by decide), g5 27 (by decide), g4 27 (by decide),
      g2 27 (by decide), g1 27 (by decide)]; exact lx 27 (by decide) (by decide))
    (by rw [g9 28 (by decide), g7 28 (by decide), g6 28 (by decide), g5 28 (by decide), g4 28 (by decide),
      g2 28 (by decide), g1 28 (by decide)]; exact lx 28 (by decide) (by decide))
    tlt own0 fit0 (by omega) n23 ntn tnlt hx midF)

/-! ### Block 1: the first and the last words, then the middle one past 16 -/

set_option maxHeartbeats 8000000 in
theorem cs_b1 {P : Program} (found_w : P.find writeWordFn.name = some writeWordFn)
    (found_s : P.find subspanFn_2.name = some subspanFn_2) (found_s' : P.find subspanFn_3.name = some subspanFn_3)
    (found_r : P.find readWordFn.name = some readWordFn) (found_l : P.find lastFn.name = some lastFn)
    (spec_w : ∀ b o n W, Triple P writeWordFn (WritePre 64 b o n W) (WritePost 64 8 b o n W))
    (spec_s : ∀ r t b o tg n i, Triple P subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_s' : ∀ r t b o tg n i, Triple P subspanFn_3 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_r : ∀ b o tg n x, Triple P readWordFn (WordPre 8 b o tg n x) (WordPost 8 n x))
    (spec_l : ∀ r t b o tg n c, Triple P lastFn (LastPre r t b o tg n c) (LastPost r b o tg n c))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n sb so : Nat} {stg : Tag} {x : Nat → Int}
    {vs0 : List Value}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 1 0 m0.next tb to tn (.ptr sb so stg) n)
    (mlo : m0.next + 66 ≤ m.next) (lx : ∀ y, 12 ≤ y → y ≤ 28 → L[y]? = some (m0.next + y))
    (tlt : tb < m0.next) (own0 : m0.Own tb) (fit0 : to + tn ≤ (m0.blocks tb).size)
    (n8 : 8 ≤ n) (n23 : n ≤ 23) (ntn : n ≤ tn) (tnlt : tn < 2 ^ 64) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128)
    (slt : sb < m0.next) (SR : Src m sb so stg n x) :
    Fin P o (St m k (F copyShortFn L 1 0)) (CopyPost tb to n x m0 vs0) := by
  have hn := I.next
  have len : 28 < L.length := Nat.lt_of_not_le fun h => by
    have := lx 28 (by decide) (by decide); rw [List.getElem?_eq_none h] at this; cases this
  -- `live 12`, `readWord(source)` into it.
  obtain ⟨m1, k1, R1, v12, I1, K1, lt1⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := copyShortFn) (callee := readWordFn)
    (b := 1) (i := 0) (x := 12) (ty := u64) (U := .int (wordOf 8 x)) I rfl (lx 12 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (TbcHeap.Flow.op_at (vmv (L' := L.set 12 m.next) (b' := 1) (i' := 1) S.v7
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (S.o6.of_block_eq (e _ (by omega) (by omega)))
        (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S.p0))
      (operands_cons (TbcHeap.Flow.op_at (vmv (L' := L.set 12 m.next) (b' := 1) (i' := 1) S.v7
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (S.o6.of_block_eq (e _ (by omega) (by omega)))
        (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S.p8)) operands_nil))
    found_r (spec_r sb so stg n x)
    (fun m' I' e => by
      have SR' := SR.blk (e sb (by omega) (by omega))
      exact ⟨I'.fresh, rfl, by omega, SR'.alive, SR'.fit (by omega), SR'.can, fun _ r hr => SR'.rd r (by omega)⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    (holds64 (wordOf_lt64 _))
  generalize hL1 : L.set 12 m.next = L1 at R1 v12 I1
  have g1 : ∀ y, y ≠ 12 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have S1 : Spans m1 L1 1 2 m0.next tb to tn (.ptr sb so stg) n :=
    S.keepsO (fun y hy => g1 y (by omega)) K1 mlo fun c h1 h2 e => by omega
  have SR1 : Src m1 sb so stg n x := SR.keepsO K1 (by omega) (by omega)
  -- `live 13`, the last word's slot.
  obtain ⟨m2, st2, sl13, I2, n2, e2, -⟩ := live_val (P := P) (o := o) (k := k1) (fn := copyShortFn) (b := 1) (i := 2)
    (ty := u64) I1 rfl (by rw [g1 13 (by decide)]; exact lx 13 (by decide) (by decide)) rfl
  generalize hL2 : L1.set 13 m1.next = L2 at st2 sl13 I2
  have g2 : ∀ y, y ≠ 13 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 14`, `source.last(8)`'s object; `live 15`, `&14` into it.
  obtain ⟨m3, st3, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := o) (k := k1) (fn := copyShortFn) (b := 1) (i := 3)
    I2 rfl (by rw [g2 14 (by decide), g1 14 (by decide)]; exact lx 14 (by decide) (by decide)) rfl
  generalize hL3 : L2.set 14 m2.next = L3 at st3 I3
  have g3 : ∀ y, y ≠ 14 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have l3 : L3[14]? = some m2.next := by
    rw [← hL3]; exact List.getElem?_set_self (by rw [← hL2, ← hL1]; simp; omega)
  obtain ⟨m4, R4, v15, I4, n4, e4⟩ := live_assign (P := P) (o := o) (k := k1) (fn := copyShortFn) (b := 1) (i := 4)
    (x := 15) (ty := .ptr) (rv := .use (.addr 14)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3 15 (by decide), g2 15 (by decide), g1 15 (by decide)]; exact lx 15 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 15 m3.next)[14]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l3]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 15 m3.next = L4 at R4 v15 I4
  have g4 : ∀ y, y ≠ 15 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m.next < m1.next := lt1
  have S4 : Spans m4 L4 1 6 m0.next tb to tn (.ptr sb so stg) n :=
    S1.mv (fun y hy => by rw [g4 y (by omega), g3 y (by omega), g2 y (by omega)]) fun c h1 h2 => by
      rw [e4 c (by omega) (by omega), e3 c (by omega) (by omega), e2 c (by omega) (by omega)]
  have SR4 : Src m4 sb so stg n x :=
    ((SR1.blk (e2 sb (by omega) (by omega))).blk (e3 sb (by omega) (by omega))).blk (e4 sb (by omega) (by omega))
  have own4 : m4.Own m2.next := own3.of_block_eq (e4 _ (by omega) (by omega))
  have size4 : (m4.blocks m2.next).size = 16 := by rw [e4 _ (by omega) (by omega)]; exact size3
  -- `source.last(8)`.
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := o) (s := St m4 k1 (F copyShortFn L4 1 6))
    (spec_l (.ptr m2.next 0 0) (.ptr (m0.next + 61) 0 0) sb so stg n 8) rfl rfl rfl
    (operands_cons v15.operand (operands_cons S4.v7.operand (operands_cons (operand_const _) operands_nil))) found_l
    ⟨⟨I4.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own4.root 0, fun _ _ _ e => by cases e; rw [size4]; decide,
      S4.o6.root.canRead 0, S4.p0, S4.p8, by omega, SR4.alive, SR4.fit (by omega),
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩, by decide⟩
  cases r5 with
  | trap => exact absurd hp5.1 (by omega)
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨-, rp5, rn5, W5⟩ := hp5
  replace W5 : Writes m4 m5 (.ptr m2.next 0 0) 16 := W5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have hn5 := W5.next
  have I5 : Inv (TRs tb to n) (fun _ => False) m0 m5 L4 := inv_local I4 W5 (by omega)
  have own5 : m5.Own m2.next := W5.keeps.own _ (by omega) own4
  have SR5 : Src m5 sb so stg n x := SR4.keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega
  have v15' : Val m5 (F copyShortFn L4 1 7) 15 m3.next .ptr (.ptr m2.next 0 0) :=
    (v15.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  -- `readWord(source.last(8))` into 13.
  have SRd := SR5.drop (n - 8)
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := o) (s := St m5 k5 (F copyShortFn L4 1 7))
    (spec_r sb (so + (n - 8)) stg 8 fun r => x (n - 8 + r)) rfl rfl rfl
    (operands_cons (TbcHeap.Flow.op_at v15' own5 rp5) (operands_cons (TbcHeap.Flow.op_at v15' own5 rn5)
      operands_nil)) found_r
    ⟨I5.fresh, rfl, by decide, SRd.alive, by show so + (n - 8) + 8 ≤ (m5.blocks sb).size; have := SR5.fit (by omega); omega, SRd.can,
      fun _ r hr => SRd.rd r (by omega)⟩
  cases r6 with
  | trap => exact absurd hp6.1 (by omega)
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | none => exact hp6.elim
  | some w6 =>
  obtain ⟨-, rfl, ld6⟩ := hp6
  replace ld6 : Loads m5 m6 := ld6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have hn6 := ld6.next
  have sl13' : Slot m6 (F copyShortFn L4 1 7) 13 m1.next u64 := by
    have a : Slot m4 (F copyShortFn L4 1 7) 13 m1.next u64 :=
      TbcHeap.Flow.smv sl13 (by rw [g4 13 (by decide), g3 13 (by decide)])
        (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
    exact (a.of_keeps W5.keeps (by omega)).of_keeps (ld6.keeps .null 0) (by omega)
  obtain ⟨m7, hw7, v13, o7, n7, f7, a7⟩ := sl13'.store (v := .int (wordOf 8 fun r => x (n - 8 + r)))
    (holds64 (wordOf_lt64 _))
  have st7 : P.step o { mem := m6, made := k6, stack := [F copyShortFn L4 1 7], status := .ret (some (.int (wordOf 8 fun r => x (n - 8 + r)))) } =
      St m7 k6 (F copyShortFn L4 1 8) :=
    step_resume_some rfl hw7
  have I6 : Inv (TRs tb to n) (fun _ => False) m0 m6 L4 := I5.loadsP ld6
  have I7 : Inv (TRs tb to n) (fun _ => False) m0 m7 L4 :=
    I6.local_ (fun c lt => o7 c (by omega)) (f7 I6.fresh) a7 (by omega)
  -- `dead 14`.
  have l14 : L4[14]? = some m2.next := by rw [g4 14 (by decide)]; exact l3
  obtain ⟨st8, I8⟩ := step_dead (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 1) (i := 8) I7 rfl l14
  have eD : ∀ c, c ≠ m2.next → (m7.endBlock m2.next).blocks c = m7.blocks c := fun c h => Mem.endBlock_other _ h
  have nD : (m7.endBlock m2.next).next = m7.next := rfl
  -- `live 16`, `2`; `live 17`, `2 * 8`; `live 18`, `16 < count`.
  obtain ⟨m9, R9, v16, I9, n9, e9⟩ := live_assign (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 1) (i := 9)
    (x := 16) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 2)) (v := .int 2) I8 rfl
    (by rw [g4 16 (by decide), g3 16 (by decide), g2 16 (by decide), g1 16 (by decide)]; exact lx 16 (by decide) (by decide))
    rfl rfl (fun m' _ => rvalue_cast_eq (int_const 2) (by decide)) (by decide)
  generalize hL9 : L4.set 16 (m7.endBlock m2.next).next = L9 at R9 v16 I9
  have g9 : ∀ y, y ≠ 16 → L9[y]? = L4[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m10, R10, v17, I10, n10, e10⟩ := live_assign (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 1) (i := 11)
    (x := 17) (ty := u64) (rv := .binop .mul ⟨64, false⟩ (.copy (.var 16)) (.const 8)) (v := .int 16) I9 rfl
    (by rw [g9 17 (by decide), g4 17 (by decide), g3 17 (by decide), g2 17 (by decide), g1 17 (by decide)]; exact lx 17 (by decide) (by decide))
    rfl rfl (fun m' e => rvalue_binop' (vmv (L' := L9.set 17 m9.next) (b' := 1) (i' := 12) v16
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (int_const 8)
      (by simp [TbcCore.BinOp.eval, TbcCore.IntTy.wrap])) (by decide)
  generalize hL10 : L9.set 17 m9.next = L10 at R10 v17 I10
  have g10 : ∀ y, y ≠ 17 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have mv10 : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val m7 (F copyShortFn L4 1 8) y c ty v → c ≠ m2.next →
      c < m7.next → y ≠ 16 → y ≠ 17 → m0.next + 59 ≤ c → Val m10 (F copyShortFn L10 1 13) y c ty v :=
    fun y c ty v h h1 h2 h3 h4 h5 =>
    vmv h (by rw [g10 y h4, g9 y h3]) (by
      rw [e10 c (by omega) (by omega), e9 c (by omega) (by omega), eD c h1])
  have S7 : Spans m7 L4 1 8 m0.next tb to tn (.ptr sb so stg) n :=
    (((S4.keeps (L' := L4) (b' := 1) (i' := 7) (fun _ _ => rfl) W5.keeps (by omega)
      fun c h1 h2 _ _ _ e => by cases e; omega).keeps (L' := L4) (b' := 1) (i' := 7)
      (fun _ _ => rfl) (ld6.keeps .null 0) (by omega) fun _ _ _ _ _ _ e => by cases e).mv (fun _ _ => rfl)
        fun c h1 h2 => o7 c (by omega))
  have S10 : Spans m10 L10 1 13 m0.next tb to tn (.ptr sb so stg) n :=
    { v5 := mv10 _ _ _ _ S7.v5 (by omega) (by omega) (by decide) (by decide) (by omega)
      v7 := mv10 _ _ _ _ S7.v7 (by omega) (by omega) (by decide) (by decide) (by omega)
      v10 := mv10 _ _ _ _ S7.v10 (by omega) (by omega) (by decide) (by decide) (by omega)
      o4 := S7.o4.of_block_eq (by rw [e10 _ (by omega) (by omega), e9 _ (by omega) (by omega), eD _ (by omega)])
      s4 := by rw [e10 _ (by omega) (by omega), e9 _ (by omega) (by omega), eD _ (by omega)]; exact S7.s4
      t0 := by rw [read_of_block_eq (e10 _ (by omega) (by omega)), read_of_block_eq (e9 _ (by omega) (by omega)),
        read_of_block_eq (eD _ (by omega))]; exact S7.t0
      t8 := by rw [read_of_block_eq (e10 _ (by omega) (by omega)), read_of_block_eq (e9 _ (by omega) (by omega)),
        read_of_block_eq (eD _ (by omega))]; exact S7.t8
      o6 := S7.o6.of_block_eq (by rw [e10 _ (by omega) (by omega), e9 _ (by omega) (by omega), eD _ (by omega)])
      s6 := by rw [e10 _ (by omega) (by omega), e9 _ (by omega) (by omega), eD _ (by omega)]; exact S7.s6
      p0 := by rw [read_of_block_eq (e10 _ (by omega) (by omega)), read_of_block_eq (e9 _ (by omega) (by omega)),
        read_of_block_eq (eD _ (by omega))]; exact S7.p0
      p8 := by rw [read_of_block_eq (e10 _ (by omega) (by omega)), read_of_block_eq (e9 _ (by omega) (by omega)),
        read_of_block_eq (eD _ (by omega))]; exact S7.p8 }
  obtain ⟨m11, R11, v18, I11, n11, e11⟩ := live_assign (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 1)
    (i := 13) (x := 18) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 17)) (.copy (.var 10)))
    (v := .int (if 16 < n then 1 else 0)) I10 rfl
    (by rw [g10 18 (by decide), g9 18 (by decide), g4 18 (by decide), g3 18 (by decide), g2 18 (by decide), g1 18 (by decide)]; exact lx 18 (by decide) (by decide))
    rfl rfl (fun m' e => rvalue_binop' (vmv (L' := L10.set 18 m10.next) (b' := 1) (i' := 14) v17
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L10.set 18 m10.next) (b' := 1) (i' := 14) S10.v10
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (lt_eval (a := 16) (b := n) (by decide) (by omega)))
    (by split <;> rfl)
  generalize hL11 : L10.set 18 m10.next = L11 at R11 v18 I11
  have g11 : ∀ y, y ≠ 18 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  -- What block 4 and block 5 are given.
  have mvF : ∀ (y c : Nat) (ty : MemTy) (v : Value) (bb : Nat), Val m7 (F copyShortFn L4 1 8) y c ty v → c ≠ m2.next →
      c < m7.next → y ≠ 16 → y ≠ 17 → y ≠ 18 → m0.next + 59 ≤ c → Val m11 (F copyShortFn L11 bb 0) y c ty v :=
    fun y c ty v bb h h1 h2 h3 h4 h5 h6 =>
      vmv (mv10 y c ty v h h1 h2 h3 h4 h6) (g11 y h5) (e11 c (by omega) (by omega))
  have v12' : Val m7 (F copyShortFn L4 1 8) 12 m.next u64 (.int (wordOf 8 x)) := by
    have a := vmv (L' := L4) (b' := 1) (i' := 6) v12 (by rw [g4 12 (by decide), g3 12 (by decide), g2 12 (by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
    have b := ((a.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).of_keeps (ld6.keeps .null 0) (by omega)
      fun _ _ _ e => by cases e)
    exact vmv (L' := L4) (b' := 1) (i' := 8) b rfl (o7 _ (by omega))
  have SF : ∀ bb, Spans m11 L11 bb 0 m0.next tb to tn (.ptr sb so stg) n := fun bb =>
    S10.mv (fun y hy => g11 y (by omega)) fun c h1 h2 => e11 c (by omega) (by omega)
  have SRF : Src m11 sb so stg n x :=
    (((((SR5.loads ld6 (by omega)).blk (o7 sb (by omega))).blk (eD sb (by omega))).blk (e9 sb (by omega) (by omega))).blk
      (e10 sb (by omega) (by omega))).blk (e11 sb (by omega) (by omega))
  have lF : ∀ y, 19 ≤ y → y ≤ 28 → L11[y]? = some (m0.next + y) := fun y h1 h2 => by
    rw [g11 y (by omega), g10 y (by omega), g9 y (by omega), g4 y (by omega), g3 y (by omega), g2 y (by omega),
      g1 y (by omega)]; exact lx y (by omega) (by omega)
  have R : Reach P o (St m k (F copyShortFn L 1 0)) (St m11 k6 (F copyShortFn L11 1 15)) :=
    (((((((R1.step st2).step st3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl)).trans ⟨n6, hs6⟩).step st7) |>.step
      st8 |>.trans R9 |>.trans R10 |>.trans R11
  have hn7 : m7.next = m6.next := n7
  by_cases h16 : 16 < n
  · have v18' : Val m11 (F copyShortFn L11 1 15) 18 m10.next bool (.int 1) := by rwa [ite_eq_left h16] at v18
    have st12 : P.step o (St m11 k6 (F copyShortFn L11 1 15)) = St m11 k6 (F copyShortFn L11 4 0) :=
      step_branch' rfl v18'.int
    exact (R.step st12).fin (cs_b4 found_w found_s found_s' found_r spec_w spec_s spec_s' spec_r I11 (SF 4)
      (mvF _ _ _ _ 4 v12' (by omega) (by omega) (by decide) (by decide) (by decide) (by omega))
      (mvF _ _ _ _ 4 v13.next (by omega) (by omega) (by decide) (by decide) (by decide) (by omega))
      (by omega) (by omega) (by omega) (by omega) (by omega) lF tlt own0 fit0 h16 n23 ntn tnlt hx slt SRF)
  · have v18' : Val m11 (F copyShortFn L11 1 15) 18 m10.next bool (.int 0) := by rwa [ite_eq_right h16] at v18
    have st12 : P.step o (St m11 k6 (F copyShortFn L11 1 15)) = St m11 k6 (F copyShortFn L11 5 0) :=
      step_branch' rfl v18'.int
    exact (R.step st12).fin (cs_b5 found_w found_s spec_w spec_s I11 (SF 5)
      (mvF _ _ _ _ 5 v12' (by omega) (by omega) (by decide) (by decide) (by decide) (by omega))
      (mvF _ _ _ _ 5 v13.next (by omega) (by omega) (by decide) (by decide) (by decide) (by omega))
      (by omega) (by omega) (by omega) (lF 26 (by decide) (by decide)) (lF 27 (by decide) (by decide))
      (lF 28 (by decide) (by decide)) tlt own0 fit0 n8 n23 ntn tnlt hx fun h => absurd h h16)

theorem holds32 {a : Nat} (h : a < 2 ^ 32) : (MemTy.int ⟨32, false⟩).admits (.int a) = true := by
  simp [MemTy.admits, TbcCore.IntTy.holds]; omega

set_option maxHeartbeats 8000000 in
theorem cs_b6w {P : Program} (found_w : P.find writeWordFn_2.name = some writeWordFn_2)
    (found_s : P.find subspanFn_2.name = some subspanFn_2)
    (spec_w : ∀ b o n W, Triple P writeWordFn_2 (WritePre 32 b o n W) (WritePost 32 4 b o n W))
    (spec_s : ∀ r t b o tg n i, Triple P subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n c30 c31 : Nat} {sp : Value} {x : Nat → Int}
    {vs0 : List Value}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 6 9 m0.next tb to tn sp n)
    (v30 : Val m (F copyShortFn L 6 9) 30 c30 (.int ⟨32, false⟩) (.int (wordOf 4 x)))
    (v31 : Val m (F copyShortFn L 6 9) 31 c31 (.int ⟨32, false⟩) (.int (wordOf 4 fun r => x (n - 4 + r))))
    (c31lo : m0.next + 66 ≤ c31) (c31hi : c31 < m.next) (mlo : m0.next + 66 ≤ m.next)
    (l26 : L[34]? = some (m0.next + 34)) (l27 : L[35]? = some (m0.next + 35)) (l28 : L[36]? = some (m0.next + 36))
    (tlt : tb < m0.next) (own0 : m0.Own tb) (fit0 : to + tn ≤ (m0.blocks tb).size)
    (h4 : 4 ≤ n) (h8 : n < 8) (ntn : n ≤ tn) (tnlt : tn < 2 ^ 64) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128) :
    Fin P o (St m k (F copyShortFn L 6 9)) (CopyPost tb to n x m0 vs0) := by
  have hn := I.next
  have ownT : ∀ {m' : Mem} {L' : List Nat}, Inv (TRs tb to n) (fun _ => False) m0 m' L' →
      m'.Own tb ∧ (m'.blocks tb).size = (m0.blocks tb).size :=
    fun I' => ⟨I'.keeps.owned tb tlt id own0, (I'.keeps.root tb _ tlt id own0.root).2.1⟩
  -- `writeWord(target, first)`.
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F copyShortFn L 6 9))
    (spec_w tb to tn (wordOf 4 x)) rfl rfl rfl
    (operands_cons (TbcHeap.Flow.op_at S.v5 S.o4 S.t0) (operands_cons (TbcHeap.Flow.op_at S.v5 S.o4 S.t8)
      (operands_cons v30.operand operands_nil))) found_w
    ⟨I.fresh, rfl, tnlt, wordOf_lt32 x, (ownT I).1, by rw [(ownT I).2]; exact fit0⟩
  cases r1 with
  | trap => exact absurd hp1.1 (by omega)
  | unwind _ => exact hp1.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp1.elim
  | none =>
  obtain ⟨-, rd1, W1⟩ := hp1
  replace W1 : Writes m m1 (.ptr tb to 0) 4 := W1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have R1 : Reach P o (St m k (F copyShortFn L 6 9)) (St m1 k1 (F copyShortFn L 6 10)) :=
    Reach.step ⟨n1, hs1⟩ (step_resume rfl)
  have I1 : Inv (TRs tb to n) (fun _ => False) m0 m1 L := inv_write (base := 0) I W1 (by omega)
  have S1 : Spans m1 L 6 10 m0.next tb to tn sp n :=
    S.keeps (fun _ _ => rfl) W1.keeps mlo fun c h1 _ _ _ _ e => by cases e; omega
  have v31' : Val m1 (F copyShortFn L 6 10) 31 c31 (.int ⟨32, false⟩) (.int (wordOf 4 fun r => x (n - 4 + r))) :=
    (v31.of_keeps W1.keeps c31hi fun _ _ _ e => by cases e; omega).next
  have first1 : ∀ r < 4, m1.read (.ptr tb (to + r) 0) i8 = some (.int (x r)) :=
    bytes_written4 (fun r hr => hx r (by omega)) rd1
  have hn1 := W1.next
  -- `live 34`, the span `target.subspan(count - 8)`.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := o) (fn := copyShortFn) (k := k1) (b := 6) (i := 10) I1 rfl l26 rfl
  generalize hL2 : L.set 34 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 34 → L2[y]? = L[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have len : 34 < L.length := Nat.lt_of_not_le fun h => by rw [List.getElem?_eq_none h] at l26; cases l26
  have l2 : L2[34]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self len
  -- `live 35`, `&span` into it.
  obtain ⟨m3, R3, v27, I3, n3, e3⟩ := live_assign (P := P) (o := o) (fn := copyShortFn) (k := k1) (b := 6) (i := 11) (x := 35) (ty := .ptr)
    (rv := .use (.addr 34)) (v := .ptr m1.next 0 0) I2 rfl (by rw [g2 35 (by decide)]; exact l27) rfl rfl
    (fun m' _ => by
      have : (L2.set 35 m2.next)[34]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l2]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 35 m2.next = L3 at R3 v27 I3
  have g3 : ∀ y, y ≠ 35 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have S3 : Spans m3 L3 6 31 m0.next tb to tn sp n :=
    S1.mv (fun y hy => by rw [g3 y (by omega), g2 y (by omega)]) fun c h1 h2 => by
      rw [e3 c (by omega) (by omega), e2 c (by omega) (by omega)]
  -- `live 36`, `count - 8` into it.
  obtain ⟨m4, R4, v28, I4, n4, e4⟩ := live_assign (P := P) (o := o) (fn := copyShortFn) (k := k1) (b := 6) (i := 13) (x := 36) (ty := u64)
    (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.const 4)) (v := .int ((n - 4 : Nat) : Int)) I3 rfl
    (by rw [g3 36 (by decide), g2 36 (by decide)]; exact l28) rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L3.set 36 m3.next) (b' := 6) (i' := 14) S3.v10
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (int_const 4) (sub_eval (by omega) h4))
    (holds64 (by omega))
  generalize hL4 : L3.set 36 m3.next = L4 at R4 v28 I4
  have g4 : ∀ y, y ≠ 36 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have S4 : Spans m4 L4 6 15 m0.next tb to tn sp n :=
    S3.mv (fun y hy => g4 y (by omega)) fun c h1 h2 => e4 c (by omega) (by omega)
  have v27' : Val m4 (F copyShortFn L4 6 15) 35 m2.next .ptr (.ptr m1.next 0 0) :=
    vmv v27 (g4 35 (by decide)) (e4 _ (by omega) (by omega))
  have own4 : m4.Own m1.next := own2.of_block_eq (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
  have size4 : (m4.blocks m1.next).size = 16 := by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)]; exact size2
  have T4 := ownT I4
  -- `target.subspan(count - 8)`.
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := o) (s := St m4 k1 (F copyShortFn L4 6 15))
    (spec_s (.ptr m1.next 0 0) (.ptr (m0.next + 59) 0 0) tb to 0 tn (n - 4)) rfl rfl rfl
    (operands_cons v27'.operand (operands_cons S4.v5.operand (operands_cons v28.operand
      (operands_cons (operand_const _) operands_nil)))) found_s
    ⟨I4.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own4.root 0, fun _ _ _ e => by cases e; rw [size4]; decide,
      S4.o4.root.canRead 0, S4.t0, S4.t8, tnlt, T4.1.1, by rw [T4.2]; exact fit0,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩
  cases r5 with
  | trap => exact absurd hp5.1 (by omega)
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨-, rp5, rn5, W5⟩ := hp5
  replace W5 : Writes m4 m5 (.ptr m1.next 0 0) 16 := W5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have I5 : Inv (TRs tb to n) (fun _ => False) m0 m5 L4 := inv_local I4 W5 (by omega)
  have own5 : m5.Own m1.next := W5.keeps.own _ (by omega) own4
  have v27'' : Val m5 (F copyShortFn L4 6 16) 35 m2.next .ptr (.ptr m1.next 0 0) :=
    (v27'.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have v31'' : Val m5 (F copyShortFn L4 6 16) 31 c31 (.int ⟨32, false⟩) (.int (wordOf 4 fun r => x (n - 4 + r))) := by
    have a := vmv (L' := L4) (b' := 6) (i' := 15) v31' (by rw [g4 31 (by decide), g3 31 (by decide), g2 31 (by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
    exact (a.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  have T5 := ownT I5
  have rd5 : ∀ i, m5.read (.ptr tb (to + i) 0) i8 = m1.read (.ptr tb (to + i) 0) i8 := fun i => by
    rw [W5.keeps.read tb _ 0 i8 (by omega) fun _ _ _ e => by cases e; exact Or.inl (by omega),
      read_of_block_eq (e4 tb (by omega) (by omega)), read_of_block_eq (e3 tb (by omega) (by omega)),
      read_of_block_eq (e2 tb (by omega) (by omega))]
  have rn5' : m5.read ((Value.ptr m1.next 0 0).shift 8) u64 = some (.int ((tn - (n - 4) : Nat) : Int)) := by
    rw [rn5]; congr 2; omega
  -- `writeWord(target.subspan(count - 8), last)`.
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := o) (s := St m5 k5 (F copyShortFn L4 6 16))
    (spec_w tb (to + (n - 4)) (tn - (n - 4)) (wordOf 4 fun r => x (n - 4 + r))) rfl rfl rfl
    (operands_cons (TbcHeap.Flow.op_at v27'' own5 rp5) (operands_cons (TbcHeap.Flow.op_at v27'' own5 rn5')
      (operands_cons v31''.operand operands_nil))) found_w
    ⟨I5.fresh, rfl, by omega, wordOf_lt32 _, T5.1, by rw [T5.2]; omega⟩
  cases r6 with
  | trap => exact absurd hp6.1 (by omega)
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp6.elim
  | none =>
  obtain ⟨-, rd6, W6⟩ := hp6
  replace W6 : Writes m5 m6 (.ptr tb (to + (n - 4)) 0) 4 := W6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have hn5 := W5.next
  have I6 : Inv (TRs tb to n) (fun _ => False) m0 m6 L4 := inv_write (base := n - 4) I5 W6 (by omega)
  have last6 : ∀ r < 4, m6.read (.ptr tb (to + (n - 4) + r) 0) i8 = some (.int (x (n - 4 + r))) :=
    bytes_written4 (fun r hr => hx _ (by omega)) rd6
  -- `dead 34`, and on to the return.
  have l26' : L4[34]? = some m1.next := by rw [g4 34 (by decide), g3 34 (by decide)]; exact l2
  obtain ⟨st7, I7⟩ := step_dead (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 6) (i := 17) I6 rfl l26'
  have st8 : P.step o (St (m6.endBlock m1.next) k6 (F copyShortFn L4 6 18)) =
      St (m6.endBlock m1.next) k6 (F copyShortFn L4 3 0) := step_goto' rfl
  have fin : ∀ i < n, (m6.endBlock m1.next).read (.ptr tb (to + i) 0) i8 = some (.int (x i)) := by
    intro i hi
    rw [read_endBlock_other (by omega)]
    by_cases hl : n - 4 ≤ i
    · have := last6 (i - (n - 4)) (by omega)
      rw [show to + (n - 4) + (i - (n - 4)) = to + i by omega, show n - 4 + (i - (n - 4)) = i by omega] at this
      exact this
    · rw [byte_keep W6.keeps (show tb < m5.next by omega) (Or.inl (by omega)), rd5 i]
      exact first1 i (by omega)
  have R : Reach P o (St m k (F copyShortFn L 6 9)) (St (m6.endBlock m1.next) k6 (F copyShortFn L4 3 0)) :=
    (((((((R1.step st2).trans R3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl)).trans ⟨n6, hs6⟩).step
      (step_resume rfl) |>.step st7).step st8
  exact R.fin (cs_ret I7 tlt own0 fin)

/-! ### Block 6: two 4-byte words, the first and the last, for 4 to 7 bytes -/

set_option maxHeartbeats 8000000 in
theorem cs_b6 {P : Program} (found_w : P.find writeWordFn_2.name = some writeWordFn_2)
    (found_s : P.find subspanFn_2.name = some subspanFn_2)
    (found_r : P.find readWordFn_2.name = some readWordFn_2) (found_l : P.find lastFn.name = some lastFn)
    (spec_w : ∀ b o n W, Triple P writeWordFn_2 (WritePre 32 b o n W) (WritePost 32 4 b o n W))
    (spec_s : ∀ r t b o tg n i, Triple P subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_r : ∀ b o tg n x, Triple P readWordFn_2 (WordPre 4 b o tg n x) (WordPost 4 n x))
    (spec_l : ∀ r t b o tg n c, Triple P lastFn (LastPre r t b o tg n c) (LastPost r b o tg n c))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n sb so : Nat} {stg : Tag} {x : Nat → Int}
    {vs0 : List Value}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 6 0 m0.next tb to tn (.ptr sb so stg) n)
    (mlo : m0.next + 66 ≤ m.next) (lx : ∀ y, 30 ≤ y → y ≤ 36 → L[y]? = some (m0.next + y))
    (tlt : tb < m0.next) (own0 : m0.Own tb) (fit0 : to + tn ≤ (m0.blocks tb).size)
    (n4 : 4 ≤ n) (n8 : n < 8) (ntn : n ≤ tn) (tnlt : tn < 2 ^ 64) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128)
    (slt : sb < m0.next) (SR : Src m sb so stg n x) :
    Fin P o (St m k (F copyShortFn L 6 0)) (CopyPost tb to n x m0 vs0) := by
  have hn := I.next
  have len : 36 < L.length := Nat.lt_of_not_le fun h => by
    have := lx 36 (by decide) (by decide); rw [List.getElem?_eq_none h] at this; cases this
  have ownT : ∀ {m' : Mem} {L' : List Nat}, Inv (TRs tb to n) (fun _ => False) m0 m' L' →
      m'.Own tb ∧ (m'.blocks tb).size = (m0.blocks tb).size :=
    fun I' => ⟨I'.keeps.owned tb tlt id own0, (I'.keeps.root tb _ tlt id own0.root).2.1⟩
  -- `live 30`, `readWord<uint32_t>(source)` into it.
  obtain ⟨m1, k1, R1, v30, I1, K1, lt1⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := copyShortFn)
    (callee := readWordFn_2) (b := 6) (i := 0) (x := 30) (ty := .int ⟨32, false⟩) (U := .int (wordOf 4 x)) I rfl
    (lx 30 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (TbcHeap.Flow.op_at (vmv (L' := L.set 30 m.next) (b' := 6) (i' := 1) S.v7
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (S.o6.of_block_eq (e _ (by omega) (by omega)))
        (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S.p0))
      (operands_cons (TbcHeap.Flow.op_at (vmv (L' := L.set 30 m.next) (b' := 6) (i' := 1) S.v7
        (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))) (S.o6.of_block_eq (e _ (by omega) (by omega)))
        (by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S.p8)) operands_nil))
    found_r (spec_r sb so stg n x)
    (fun m' I' e => by
      have SR' := SR.blk (e sb (by omega) (by omega))
      exact ⟨I'.fresh, rfl, by omega, SR'.alive, SR'.fit (by omega), SR'.can, fun _ r hr => SR'.rd r (by omega)⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    (holds32 (wordOf_lt32 _))
  generalize hL1 : L.set 30 m.next = L1 at R1 v30 I1
  have g1 : ∀ y, y ≠ 30 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have S1 : Spans m1 L1 6 2 m0.next tb to tn (.ptr sb so stg) n :=
    S.keepsO (fun y hy => g1 y (by omega)) K1 mlo fun c h1 h2 e => by omega
  have SR1 : Src m1 sb so stg n x := SR.keepsO K1 (by omega) (by omega)
  -- `live 31`, the last word's slot.
  obtain ⟨m2, st2, sl31, I2, n2, e2, -⟩ := live_val (P := P) (o := o) (k := k1) (fn := copyShortFn) (b := 6) (i := 2)
    (ty := .int ⟨32, false⟩) I1 rfl (by rw [g1 31 (by decide)]; exact lx 31 (by decide) (by decide)) rfl
  generalize hL2 : L1.set 31 m1.next = L2 at st2 sl31 I2
  have g2 : ∀ y, y ≠ 31 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 32`, `source.last(4)`'s object; `live 33`, `&32` into it.
  obtain ⟨m3, st3, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := o) (k := k1) (fn := copyShortFn) (b := 6) (i := 3)
    I2 rfl (by rw [g2 32 (by decide), g1 32 (by decide)]; exact lx 32 (by decide) (by decide)) rfl
  generalize hL3 : L2.set 32 m2.next = L3 at st3 I3
  have g3 : ∀ y, y ≠ 32 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have l3 : L3[32]? = some m2.next := by
    rw [← hL3]; exact List.getElem?_set_self (by rw [← hL2, ← hL1]; simp; omega)
  obtain ⟨m4, R4, v33, I4, n4', e4⟩ := live_assign (P := P) (o := o) (k := k1) (fn := copyShortFn) (b := 6) (i := 4)
    (x := 33) (ty := .ptr) (rv := .use (.addr 32)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3 33 (by decide), g2 33 (by decide), g1 33 (by decide)]; exact lx 33 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 33 m3.next)[32]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l3]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 33 m3.next = L4 at R4 v33 I4
  have g4 : ∀ y, y ≠ 33 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m.next < m1.next := lt1
  have S4 : Spans m4 L4 6 6 m0.next tb to tn (.ptr sb so stg) n :=
    S1.mv (fun y hy => by rw [g4 y (by omega), g3 y (by omega), g2 y (by omega)]) fun c h1 h2 => by
      rw [e4 c (by omega) (by omega), e3 c (by omega) (by omega), e2 c (by omega) (by omega)]
  have SR4 : Src m4 sb so stg n x :=
    ((SR1.blk (e2 sb (by omega) (by omega))).blk (e3 sb (by omega) (by omega))).blk (e4 sb (by omega) (by omega))
  have own4 : m4.Own m2.next := own3.of_block_eq (e4 _ (by omega) (by omega))
  have size4 : (m4.blocks m2.next).size = 16 := by rw [e4 _ (by omega) (by omega)]; exact size3
  -- `source.last(4)`.
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := o) (s := St m4 k1 (F copyShortFn L4 6 6))
    (spec_l (.ptr m2.next 0 0) (.ptr (m0.next + 61) 0 0) sb so stg n 4) rfl rfl rfl
    (operands_cons v33.operand (operands_cons S4.v7.operand (operands_cons (operand_const _) operands_nil))) found_l
    ⟨⟨I4.fresh, rfl, by omega, BoxInt.Mem.Root.canWrite own4.root 0, fun _ _ _ e => by cases e; rw [size4]; decide,
      S4.o6.root.canRead 0, S4.p0, S4.p8, by omega, SR4.alive, SR4.fit (by omega),
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega⟩, by decide⟩
  cases r5 with
  | trap => exact absurd hp5.1 (by omega)
  | unwind _ => exact hp5.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp5.elim
  | none =>
  obtain ⟨-, rp5, rn5, W5⟩ := hp5
  replace W5 : Writes m4 m5 (.ptr m2.next 0 0) 16 := W5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have hn4 := I4.next
  have hn5 := W5.next
  have I5 : Inv (TRs tb to n) (fun _ => False) m0 m5 L4 := inv_local I4 W5 (by omega)
  have own5 : m5.Own m2.next := W5.keeps.own _ (by omega) own4
  have SR5 : Src m5 sb so stg n x := SR4.keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega
  have v33' : Val m5 (F copyShortFn L4 6 7) 33 m3.next .ptr (.ptr m2.next 0 0) :=
    (v33.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).next
  -- `readWord<uint32_t>(source.last(4))` into 31.
  have SRd := SR5.drop (n - 4)
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := o) (s := St m5 k5 (F copyShortFn L4 6 7))
    (spec_r sb (so + (n - 4)) stg 4 fun r => x (n - 4 + r)) rfl rfl rfl
    (operands_cons (TbcHeap.Flow.op_at v33' own5 rp5) (operands_cons (TbcHeap.Flow.op_at v33' own5 rn5)
      operands_nil)) found_r
    ⟨I5.fresh, rfl, by decide, SRd.alive, by show so + (n - 4) + 4 ≤ (m5.blocks sb).size; have := SR5.fit (by omega); omega, SRd.can,
      fun _ r hr => SRd.rd r (by omega)⟩
  cases r6 with
  | trap => exact absurd hp6.1 (by omega)
  | unwind _ => exact hp6.elim
  | ret rv =>
  cases rv with
  | none => exact hp6.elim
  | some w6 =>
  obtain ⟨-, rfl, ld6⟩ := hp6
  replace ld6 : Loads m5 m6 := ld6
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have hn6 := ld6.next
  have sl31' : Slot m6 (F copyShortFn L4 6 7) 31 m1.next (.int ⟨32, false⟩) := by
    have a : Slot m4 (F copyShortFn L4 6 7) 31 m1.next (.int ⟨32, false⟩) :=
      TbcHeap.Flow.smv sl31 (by rw [g4 31 (by decide), g3 31 (by decide)])
        (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega)])
    exact (a.of_keeps W5.keeps (by omega)).of_keeps (ld6.keeps .null 0) (by omega)
  obtain ⟨m7, hw7, v31, o7, n7, f7, a7⟩ := sl31'.store (v := .int (wordOf 4 fun r => x (n - 4 + r)))
    (holds32 (wordOf_lt32 _))
  have st7 : P.step o { mem := m6, made := k6, stack := [F copyShortFn L4 6 7], status := .ret (some (.int (wordOf 4 fun r => x (n - 4 + r)))) } =
      St m7 k6 (F copyShortFn L4 6 8) :=
    step_resume_some rfl hw7
  have I6 : Inv (TRs tb to n) (fun _ => False) m0 m6 L4 := I5.loadsP ld6
  have I7 : Inv (TRs tb to n) (fun _ => False) m0 m7 L4 :=
    I6.local_ (fun c lt => o7 c (by omega)) (f7 I6.fresh) a7 (by omega)
  -- `dead 32`.
  have l32 : L4[32]? = some m2.next := by rw [g4 32 (by decide)]; exact l3
  obtain ⟨st8, I8⟩ := step_dead (P := P) (o := o) (k := k6) (fn := copyShortFn) (b := 6) (i := 8) I7 rfl l32
  have eD : ∀ c, c ≠ m2.next → (m7.endBlock m2.next).blocks c = m7.blocks c := fun c h => Mem.endBlock_other _ h
  have nD : (m7.endBlock m2.next).next = m7.next := rfl
  have hn7 : m7.next = m6.next := n7
  have mv8 : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val m7 (F copyShortFn L4 6 8) y c ty v → c ≠ m2.next →
      Val (m7.endBlock m2.next) (F copyShortFn L4 6 9) y c ty v := fun y c ty v h h1 => vmv h rfl (eD c h1)
  have S8 : Spans (m7.endBlock m2.next) L4 6 9 m0.next tb to tn (.ptr sb so stg) n :=
    (((S4.keeps (L' := L4) (b' := 6) (i' := 7) (fun _ _ => rfl) W5.keeps (by omega)
      fun c h1 h2 _ _ _ e => by cases e; omega).keeps (L' := L4) (b' := 6) (i' := 7)
      (fun _ _ => rfl) (ld6.keeps .null 0) (by omega) fun _ _ _ _ _ _ e => by cases e).mv (fun _ _ => rfl)
        fun c h1 h2 => by rw [eD c (by omega), o7 c (by omega)])
  have v30' : Val (m7.endBlock m2.next) (F copyShortFn L4 6 9) 30 m.next (.int ⟨32, false⟩) (.int (wordOf 4 x)) := by
    have a := vmv (L' := L4) (b' := 6) (i' := 6) v30 (by rw [g4 30 (by decide), g3 30 (by decide), g2 30 (by decide)])
      (by rw [e4 _ (by omega) (by omega), e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
    have b := ((a.of_keeps W5.keeps (by omega) fun _ _ _ e => by cases e; omega).of_keeps (ld6.keeps .null 0) (by omega)
      fun _ _ _ e => by cases e)
    exact mv8 _ _ _ _ (vmv (L' := L4) (b' := 6) (i' := 8) b rfl (o7 _ (by omega))) (by omega)
  have v31' := mv8 _ _ _ _ v31.next (by omega)
  have R : Reach P o (St m k (F copyShortFn L 6 0)) (St (m7.endBlock m2.next) k6 (F copyShortFn L4 6 9)) :=
    (((((((R1.step st2).step st3).trans R4).trans ⟨n5, hs5⟩).step (step_resume rfl)).trans ⟨n6, hs6⟩).step st7) |>.step st8
  have lG : ∀ y, 34 ≤ y → y ≤ 36 → L4[y]? = some (m0.next + y) := fun y h1 h2 => by
    rw [g4 y (by omega), g3 y (by omega), g2 y (by omega), g1 y (by omega)]; exact lx y (by omega) (by omega)
  exact R.fin (cs_b6w found_w found_s spec_w spec_s I8 S8 v30' v31' (by omega) (by omega) (by omega)
    (lG 34 (by decide) (by decide)) (lG 35 (by decide) (by decide)) (lG 36 (by decide) (by decide)) tlt own0 fit0
    n4 n8 ntn tnlt hx)

theorem holds8 {z : Int} (h : -128 ≤ z ∧ z < 128) : (i8 : MemTy).admits (.int z) = true := by
  simp [MemTy.admits, TbcCore.IntTy.holds]; omega

/-- `count >> 1`. -/
theorem shr1_eval {a : Nat} (ha : a < 2 ^ 64) : ShiftOp.eval .shr ⟨64, false⟩ a 1 = .ok ((a / 2 : Nat) : Int) := by
  have e1 : (⟨64, false⟩ : IntTy).bitsOf a = a := by
    simp only [IntTy.bitsOf]; rw [Int.emod_eq_of_lt (by omega) (by omega)]; rfl
  simp only [ShiftOp.eval, show (0 : Int) ≤ 1 by omega, show (1 : Int) < (64 : Nat) by omega, and_self, ite_true, e1]
  rw [show ((a : Int) / 2 ^ (1 : Int).toNat) = ((a / 2 : Nat) : Int) by rw [Int.natCast_ediv]; rfl,
    wrap64 (Nat.lt_of_le_of_lt (Nat.div_le_self _ _) ha)]

/-- `x = *p` of a `char` through a pointer local, into a live slot: the load changes the permissions of `p`'s block,
the store the slot's block, nothing else. -/
theorem load_into {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L : List Nat} {b i x y bx byy sb soff : Nat}
    {stg : Tag} {z : Int} {rs : List (Value × Nat)} {own : Nat → Prop}
    (I : Inv rs own m0 m L) (hs : (F fn L b i).stmt? = some (.assign (.var x) (.use (.copy (.«at» y 0 i8)))))
    (sx : Slot m (F fn L b i) x bx i8) (vy : Val m (F fn L b i) y byy .ptr (.ptr sb soff stg))
    (can : m.CanRead (.ptr sb soff stg)) (rd : m.read (.ptr sb soff stg) i8 = some (.int z))
    (adm : (i8 : MemTy).admits (.int z) = true) (hx : m0.next ≤ bx) (ne : bx ≠ sb) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ Val m' (F fn L b (i + 1)) x bx i8 (.int z) ∧
      Inv rs own m0 m' L ∧ m'.next = m.next ∧ (∀ c, c ≠ bx → c ≠ sb → m'.blocks c = m.blocks c) ∧
      (∀ off ty t, m'.read (.ptr sb off t) ty = m.read (.ptr sb off t) ty) ∧
      (∀ q, m.CanRead q → ∀ qb qo qt, q = .ptr qb qo qt → qb ≠ bx → m'.CanRead q) := by
  obtain ⟨m1, op, hl, hr, hn, hc, ho⟩ := operand_field (k := 0) vy.loc vy.own vy.read can (by simpa using rd)
  have sx1 : Slot m1 (F fn L b i) x bx i8 := sx.of_load hl
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sx1.store adm
  have I1 := I.load hl
  have hb := I.next
  refine ⟨m2, step_stmt hs (by simp) (exec_assign (rvalue_use op) hw), v2.next,
    I1.local_ (fun c lt => o2 c (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm), by rw [n2, hn],
    fun c h1 h2 => by rw [o2 c h1, ho c h2], fun off ty t => by rw [read_of_block_eq (o2 sb (Ne.symm ne)), hr],
    fun q cq qb qo qt e h => ?_⟩
  subst e
  exact canRead_of_block_eq (o2 qb h) (hc _ cq)

/-! ### Block 8: three bytes, read then written, for 1 to 3 -/

set_option maxHeartbeats 8000000 in
theorem cs_b8r {P : Program} (found_i : P.find operator__Fn_8.name = some operator__Fn_8)
    (spec_i : ∀ r b o tg n i, Triple P operator__Fn_8 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n sb so : Nat} {stg : Tag} {x : Nat → Int}
    {post : Outcome → Mem → Prop}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 8 0 m0.next tb to tn (.ptr sb so stg) n)
    (mlo : m0.next + 66 ≤ m.next) (lx : ∀ y, 39 ≤ y → y ≤ 58 → L[y]? = some (m0.next + y))
    (n1 : 1 ≤ n) (n3 : n < 4) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128)
    (slt : sb < m0.next) (SR : Src m sb so stg n x)
    (cont : ∀ m' k' L' c39 c42 c45, Inv (TRs tb to n) (fun _ => False) m0 m' L' →
      Spans m' L' 8 20 m0.next tb to tn (.ptr sb so stg) n →
      Val m' (F copyShortFn L' 8 20) 39 c39 i8 (.int (x 0)) →
      Val m' (F copyShortFn L' 8 20) 42 c42 i8 (.int (x (n / 2))) →
      Val m' (F copyShortFn L' 8 20) 45 c45 i8 (.int (x (n - 1))) →
      m0.next + 66 ≤ c39 → m0.next + 66 ≤ c42 → m0.next + 66 ≤ c45 → c39 < m'.next → c42 < m'.next →
      c45 < m'.next → m.next ≤ m'.next → (∀ y, 49 ≤ y → y ≤ 58 → L'[y]? = some (m0.next + y)) →
      Fin P o (St m' k' (F copyShortFn L' 8 20)) post) :
    Fin P o (St m k (F copyShortFn L 8 0)) post := by
  have hn := I.next
  have len : 58 < L.length := Nat.lt_of_not_le fun h => by
    have := lx 58 (by decide) (by decide); rw [List.getElem?_eq_none h] at this; cases this
  -- `live 39`, the first byte's slot.
  obtain ⟨m1, st1, sl39, I1, e1n, e1, -⟩ := live_val (P := P) (o := o) (k := k) (fn := copyShortFn) (b := 8) (i := 0)
    (ty := i8) I rfl (lx 39 (by decide) (by decide)) rfl
  generalize hL1 : L.set 39 m.next = L1 at st1 sl39 I1
  have g1 : ∀ y, y ≠ 39 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 40`, `0`.
  obtain ⟨m2, R2, v40, I2, e2n, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := copyShortFn) (b := 8) (i := 1)
    (x := 40) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I1 rfl
    (by rw [g1 40 (by decide)]; exact lx 40 (by decide) (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  generalize hL2 : L1.set 40 m1.next = L2 at R2 v40 I2
  have g2 : ∀ y, y ≠ 40 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have S2 : Spans m2 L2 8 3 m0.next tb to tn (.ptr sb so stg) n :=
    S.mv (fun y hy => by rw [g2 y (by omega), g1 y (by omega)]) fun c h1 h2 => by
      rw [e2 c (by omega) (by omega), e1 c (by omega) (by omega)]
  have SR2 : Src m2 sb so stg n x := (SR.blk (e1 sb (by omega) (by omega))).blk (e2 sb (by omega) (by omega))
  -- `live 41`, `source[0]`.
  obtain ⟨m3, k3, R3, v41, I3, K3, lt3⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := copyShortFn)
    (callee := operator__Fn_8) (b := 8) (i := 3) (x := 41) (ty := .ptr) (U := .ptr sb (so + 1 * 0) stg) I2 rfl
    (by rw [g2 41 (by decide), g1 41 (by decide)]; exact lx 41 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L2.set 41 m2.next) (b' := 8) (i' := 4) S2.v7 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand
      (operands_cons (vmv (L' := L2.set 41 m2.next) (b' := 8) (i' := 4) v40 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil))
    found_i (spec_i (.ptr (m0.next + 61) 0 0) sb so stg n 0)
    (fun m' I' e => ⟨I'.fresh, rfl, by decide, (S2.o6.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S2.p0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact S2.p8,
      by rw [e sb (by omega) (by omega)]; exact SR2.alive, by rw [e sb (by omega) (by omega)]; have := SR2.fit (by omega); omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld, _⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    rfl
  generalize hL3 : L2.set 41 m2.next = L3 at R3 v41 I3
  have g3 : ∀ y, y ≠ 41 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 : m2.next < m3.next := lt3
  have S3 : Spans m3 L3 8 5 m0.next tb to tn (.ptr sb so stg) n :=
    S2.keepsO (fun y hy => g3 y (by omega)) K3 (by omega) fun c h1 h2 e => by omega
  have SR3 : Src m3 sb so stg n x := SR2.keepsO K3 (by omega) (by omega)
  -- `39 = *source[0]`.
  have sl39' : Slot m3 (F copyShortFn L3 8 5) 39 m.next i8 :=
    TbcHeap.Flow.smvO (L' := L3) (b' := 8) (i' := 5)
      (TbcHeap.Flow.smv (L' := L2) (b' := 8) (i' := 3) sl39 (by rw [g2 39 (by decide)]) (e2 _ (by omega) (by omega)))
      (g3 39 (by decide)) K3 (by omega) (by omega)
  obtain ⟨m4, st4, v39, I4, e4n, e4, rd4, cr4⟩ := load_into (P := P) (o := o) (k := k3) I3 rfl sl39' v41 (SR3.can.move _)
    (by rw [show so + 1 * 0 = so + 0 by omega]; exact SR3.rd 0 (by omega)) (holds8 (hx 0 (by omega))) (by omega) (by omega)
  have SR4 : Src m4 sb so stg n x :=
    ⟨cr4 _ SR3.can _ _ _ rfl (by omega), fun i hi => by rw [rd4]; exact SR3.rd i hi⟩
  have S4 : Spans m4 L3 8 6 m0.next tb to tn (.ptr sb so stg) n :=
    S3.mv (fun _ _ => rfl) fun c h1 h2 => e4 c (by omega) (by omega)
  have hn3 : m3.next = m4.next := e4n.symm
  -- `live 42`, the middle byte's slot.
  obtain ⟨m5, st5, sl42, I5, e5n, e5, -⟩ := live_val (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 8) (i := 6)
    (ty := i8) I4 rfl (by rw [g3 42 (by decide), g2 42 (by decide), g1 42 (by decide)]; exact lx 42 (by decide) (by decide)) rfl
  generalize hL5 : L3.set 42 m4.next = L5 at st5 sl42 I5
  have g5 : ∀ y, y ≠ 42 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 43`, `count >> 1`.
  obtain ⟨m6, R6, v43, I6, e6n, e6⟩ := live_assign (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 8) (i := 7)
    (x := 43) (ty := u64) (rv := .shift .shr ⟨64, false⟩ (.copy (.var 10)) (.const 1)) (v := .int ((n / 2 : Nat) : Int)) I5 rfl
    (by rw [g5 43 (by decide), g3 43 (by decide), g2 43 (by decide), g1 43 (by decide)]; exact lx 43 (by decide) (by decide))
    rfl rfl
    (fun m' e => bits_rvalue_shift (vmv (L' := L5.set 43 m5.next) (b' := 8) (i' := 8) S4.v10
      (by rw [List.getElem?_set_ne (by decide), g5 10 (by decide)]) (by rw [e _ (by omega) (by omega), e5 _ (by omega) (by omega)])).int
      (int_const 1) (shr1_eval (by omega)))
    (holds64 (by omega))
  generalize hL6 : L5.set 43 m5.next = L6 at R6 v43 I6
  have g6 : ∀ y, y ≠ 43 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have S6 : Spans m6 L6 8 9 m0.next tb to tn (.ptr sb so stg) n :=
    S4.mv (fun y hy => by rw [g6 y (by omega), g5 y (by omega)]) fun c h1 h2 => by
      rw [e6 c (by omega) (by omega), e5 c (by omega) (by omega)]
  have SR6 : Src m6 sb so stg n x := (SR4.blk (e5 sb (by omega) (by omega))).blk (e6 sb (by omega) (by omega))
  -- `live 44`, `source[count >> 1]`.
  obtain ⟨m7, k7, R7, v44, I7, K7, lt7⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k3) (fn := copyShortFn)
    (callee := operator__Fn_8) (b := 8) (i := 9) (x := 44) (ty := .ptr) (U := .ptr sb (so + 1 * (n / 2)) stg) I6 rfl
    (by rw [g6 44 (by decide), g5 44 (by decide), g3 44 (by decide), g2 44 (by decide), g1 44 (by decide)]; exact lx 44 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L6.set 44 m6.next) (b' := 8) (i' := 10) S6.v7 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand
      (operands_cons (vmv (L' := L6.set 44 m6.next) (b' := 8) (i' := 10) v43 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil))
    found_i (spec_i (.ptr (m0.next + 61) 0 0) sb so stg n (n / 2))
    (fun m' I' e => ⟨I'.fresh, rfl, by omega, (S6.o6.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S6.p0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact S6.p8,
      by rw [e sb (by omega) (by omega)]; exact SR6.alive, by rw [e sb (by omega) (by omega)]; have := SR6.fit (by omega); omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld, _⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    rfl
  generalize hL7 : L6.set 44 m6.next = L7 at R7 v44 I7
  have g7 : ∀ y, y ≠ 44 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have hn6 : m6.next < m7.next := lt7
  have S7 : Spans m7 L7 8 11 m0.next tb to tn (.ptr sb so stg) n :=
    S6.keepsO (fun y hy => g7 y (by omega)) K7 (by omega) fun c h1 h2 e => by omega
  have SR7 : Src m7 sb so stg n x := SR6.keepsO K7 (by omega) (by omega)
  -- `42 = *source[count >> 1]`.
  have sl42' : Slot m7 (F copyShortFn L7 8 11) 42 m4.next i8 :=
    TbcHeap.Flow.smvO (L' := L7) (b' := 8) (i' := 11)
      (TbcHeap.Flow.smv (L' := L6) (b' := 8) (i' := 9) sl42 (by rw [g6 42 (by decide)]) (e6 _ (by omega) (by omega)))
      (g7 42 (by decide)) K7 (by omega) (by omega)
  obtain ⟨m8, st8, v42, I8, e8n, e8, rd8, cr8⟩ := load_into (P := P) (o := o) (k := k7) I7 rfl sl42' v44 (SR7.can.move _)
    (by rw [show so + 1 * (n / 2) = so + n / 2 by omega]; exact SR7.rd _ (by omega)) (holds8 (hx _ (by omega)))
    (by omega) (by omega)
  have SR8 : Src m8 sb so stg n x :=
    ⟨cr8 _ SR7.can _ _ _ rfl (by omega), fun i hi => by rw [rd8]; exact SR7.rd i hi⟩
  have S8 : Spans m8 L7 8 12 m0.next tb to tn (.ptr sb so stg) n :=
    S7.mv (fun _ _ => rfl) fun c h1 h2 => e8 c (by omega) (by omega)
  -- the first byte, across
  have v39' : Val m8 (F copyShortFn L7 8 12) 39 m.next i8 (.int (x 0)) := by
    have a := vmv (L' := L6) (b' := 8) (i' := 9) v39 (by rw [g6 39 (by decide), g5 39 (by decide)])
      (by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
    exact vmv (TbcHeap.Flow.vmvO (L' := L7) (b' := 8) (i' := 11) a (g7 39 (by decide)) K7 (by omega) (by omega)) rfl
      (e8 _ (by omega) (by omega))
  have hn7 : m7.next = m8.next := e8n.symm
  -- `live 45`, the last byte's slot.
  obtain ⟨m9, st9, sl45, I9, e9n, e9, -⟩ := live_val (P := P) (o := o) (k := k7) (fn := copyShortFn) (b := 8) (i := 12)
    (ty := i8) I8 rfl (by rw [g7 45 (by decide), g6 45 (by decide), g5 45 (by decide), g3 45 (by decide), g2 45 (by decide), g1 45 (by decide)]; exact lx 45 (by decide) (by decide)) rfl
  generalize hL9 : L7.set 45 m8.next = L9 at st9 sl45 I9
  have g9 : ∀ y, y ≠ 45 → L9[y]? = L7[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 46`, `1`; `live 47`, `count - 1`.
  obtain ⟨m10, R10, v46, I10, e10n, e10⟩ := live_assign (P := P) (o := o) (k := k7) (fn := copyShortFn) (b := 8) (i := 13)
    (x := 46) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I9 rfl
    (by rw [g9 46 (by decide), g7 46 (by decide), g6 46 (by decide), g5 46 (by decide), g3 46 (by decide), g2 46 (by decide), g1 46 (by decide)]; exact lx 46 (by decide) (by decide))
    rfl rfl (fun m' _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
  generalize hL10 : L9.set 46 m9.next = L10 at R10 v46 I10
  have g10 : ∀ y, y ≠ 46 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have S10 : Spans m10 L10 8 15 m0.next tb to tn (.ptr sb so stg) n :=
    S8.mv (fun y hy => by rw [g10 y (by omega), g9 y (by omega)]) fun c h1 h2 => by
      rw [e10 c (by omega) (by omega), e9 c (by omega) (by omega)]
  obtain ⟨m11, R11, v47, I11, e11n, e11⟩ := live_assign (P := P) (o := o) (k := k7) (fn := copyShortFn) (b := 8) (i := 15)
    (x := 47) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.copy (.var 46))) (v := .int ((n - 1 : Nat) : Int))
    I10 rfl
    (by rw [g10 47 (by decide), g9 47 (by decide), g7 47 (by decide), g6 47 (by decide), g5 47 (by decide), g3 47 (by decide), g2 47 (by decide), g1 47 (by decide)]; exact lx 47 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L10.set 47 m10.next) (b' := 8) (i' := 16) S10.v10 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (vmv (L' := L10.set 47 m10.next) (b' := 8) (i' := 16) v46
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (sub_eval (b := 1) (by omega) n1))
    (holds64 (by omega))
  generalize hL11 : L10.set 47 m10.next = L11 at R11 v47 I11
  have g11 : ∀ y, y ≠ 47 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have S11 : Spans m11 L11 8 17 m0.next tb to tn (.ptr sb so stg) n :=
    S10.mv (fun y hy => g11 y (by omega)) fun c h1 h2 => e11 c (by omega) (by omega)
  have SR11 : Src m11 sb so stg n x :=
    ((SR8.blk (e9 sb (by omega) (by omega))).blk (e10 sb (by omega) (by omega))).blk (e11 sb (by omega) (by omega))
  -- `live 48`, `source[count - 1]`.
  obtain ⟨m12, k12, R12, v48, I12, K12, lt12⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k7) (fn := copyShortFn)
    (callee := operator__Fn_8) (b := 8) (i := 17) (x := 48) (ty := .ptr) (U := .ptr sb (so + 1 * (n - 1)) stg) I11 rfl
    (by rw [g11 48 (by decide), g10 48 (by decide), g9 48 (by decide), g7 48 (by decide), g6 48 (by decide), g5 48 (by decide), g3 48 (by decide), g2 48 (by decide), g1 48 (by decide)]; exact lx 48 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L11.set 48 m11.next) (b' := 8) (i' := 18) S11.v7 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand
      (operands_cons (vmv (L' := L11.set 48 m11.next) (b' := 8) (i' := 18) v47 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil))
    found_i (spec_i (.ptr (m0.next + 61) 0 0) sb so stg n (n - 1))
    (fun m' I' e => ⟨I'.fresh, rfl, by omega, (S11.o6.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S11.p0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact S11.p8,
      by rw [e sb (by omega) (by omega)]; exact SR11.alive, by rw [e sb (by omega) (by omega)]; have := SR11.fit (by omega); omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld, _⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    rfl
  generalize hL12 : L11.set 48 m11.next = L12 at R12 v48 I12
  have g12 : ∀ y, y ≠ 48 → L12[y]? = L11[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  have hn11 : m11.next < m12.next := lt12
  have S12 : Spans m12 L12 8 19 m0.next tb to tn (.ptr sb so stg) n :=
    S11.keepsO (fun y hy => g12 y (by omega)) K12 (by omega) fun c h1 h2 e => by omega
  have SR12 : Src m12 sb so stg n x := SR11.keepsO K12 (by omega) (by omega)
  -- `45 = *source[count - 1]`.
  have sl45' : Slot m12 (F copyShortFn L12 8 19) 45 m8.next i8 := by
    have a := TbcHeap.Flow.smv (L' := L11) (b' := 8) (i' := 17) sl45 (by rw [g11 45 (by decide), g10 45 (by decide)])
      (by rw [e11 _ (by omega) (by omega), e10 _ (by omega) (by omega)])
    exact TbcHeap.Flow.smvO (L' := L12) (b' := 8) (i' := 19) a (g12 45 (by decide)) K12 (by omega) (by omega)
  obtain ⟨m13, st13, v45, I13, e13n, e13, rd13, cr13⟩ := load_into (P := P) (o := o) (k := k12) I12 rfl sl45' v48
    (SR12.can.move _) (by rw [show so + 1 * (n - 1) = so + (n - 1) by omega]; exact SR12.rd _ (by omega))
    (holds8 (hx _ (by omega))) (by omega) (by omega)
  have S13 : Spans m13 L12 8 20 m0.next tb to tn (.ptr sb so stg) n :=
    S12.mv (fun _ _ => rfl) fun c h1 h2 => e13 c (by omega) (by omega)
  have mvL : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val m8 (F copyShortFn L7 8 12) y c ty v → c < m8.next →
      m0.next + 66 ≤ c → y ≠ 45 → y ≠ 46 → y ≠ 47 → y ≠ 48 → Val m13 (F copyShortFn L12 8 20) y c ty v :=
    fun y c ty v h h1 h2 h3 h4 h5 h6 => by
      have a := vmv (L' := L11) (b' := 8) (i' := 17) h (by rw [g11 y h5, g10 y h4, g9 y h3])
        (by rw [e11 _ (by omega) (by omega), e10 _ (by omega) (by omega), e9 _ (by omega) (by omega)])
      exact vmv (TbcHeap.Flow.vmvO (L' := L12) (b' := 8) (i' := 19) a (g12 y h6) K12 (by omega) (by omega)) rfl
        (e13 _ (by omega) (by omega))
  have R : Reach P o (St m k (F copyShortFn L 8 0)) (St m13 k12 (F copyShortFn L12 8 20)) :=
    ((((Reach.one st1).trans R2).trans R3).step st4 |>.step st5 |>.trans R6 |>.trans R7 |>.step st8 |>.step st9
      |>.trans R10 |>.trans R11 |>.trans R12 |>.step st13)
  exact R.fin (cont m13 k12 L12 m.next m4.next m8.next I13 S13 (mvL _ _ _ _ v39' (by omega) (by omega) (by decide)
    (by decide) (by decide) (by decide)) (mvL _ _ _ _ v42 (by omega) (by omega) (by decide) (by decide) (by decide)
    (by decide)) v45 (by omega) (by omega) (by omega) (by omega) (by omega) (by omega) (by omega)
    fun y h1 h2 => by
      rw [g12 y (by omega), g11 y (by omega), g10 y (by omega), g9 y (by omega), g7 y (by omega), g6 y (by omega),
        g5 y (by omega), g3 y (by omega), g2 y (by omega), g1 y (by omega)]; exact lx y (by omega) (by omega))

/-- `*p = y` of a `char` into the target's byte `j`, within its first `n`. -/
theorem store_tgt {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L : List Nat} {b i r br y byy : Nat}
    {tb to n j : Nat} {z : Int} (I : Inv (TRs tb to n) (fun _ => False) m0 m L)
    (hs : (F fn L b i).stmt? = some (.assign (.«at» r 0 i8) (.use (.copy (.var y)))))
    (hr : Val m (F fn L b i) r br .ptr (.ptr tb (to + j) 0)) (vy : Val m (F fn L b i) y byy i8 (.int z))
    (ow : m.Own tb) (fits : to + j + 1 ≤ (m.blocks tb).size) (hj : j < n) (adm : (i8 : MemTy).admits (.int z) = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ Inv (TRs tb to n) (fun _ => False) m0 m' L ∧
      m'.read (.ptr tb (to + j) 0) i8 = some (.int z) ∧
      (∀ i', i' ≠ j → m'.read (.ptr tb (to + i') 0) i8 = m.read (.ptr tb (to + i') 0) i8) ∧ m'.Own tb ∧
      (∀ c, c ≠ tb → m'.blocks c = m.blocks c) ∧ m'.next = m.next := by
  obtain ⟨m', st, hs', rd, ow', oth⟩ := assign_at (P := P) (o := o) (k := k) (off := 0) hs hr ow
    (by simp [MemTy.width]; omega) (rvalue_use vy.operand) adm
  refine ⟨m', st, I.store hs' (List.mem_singleton_self _) (fun _ _ _ _ _ _ e1 e2 => by
      cases e1; cases e2; simp [MemTy.width]; omega) ⟨_, _, _, rfl⟩, rd, fun i' ne => ?_, ow', oth, ?_⟩
  · exact read_store_disjoint hs' fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; simp [MemTy.width]; omega
  · obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok hs'; rfl

set_option maxHeartbeats 8000000 in
theorem cs_b8w {P : Program} (found_i : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_i : ∀ r b o tg n i, Triple P operator__Fn_5 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r))
    {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {tb to tn n c39 c42 c45 : Nat} {sp : Value} {x : Nat → Int}
    {vs0 : List Value}
    (I : Inv (TRs tb to n) (fun _ => False) m0 m L) (S : Spans m L 8 20 m0.next tb to tn sp n)
    (v39 : Val m (F copyShortFn L 8 20) 39 c39 i8 (.int (x 0)))
    (v42 : Val m (F copyShortFn L 8 20) 42 c42 i8 (.int (x (n / 2))))
    (v45 : Val m (F copyShortFn L 8 20) 45 c45 i8 (.int (x (n - 1))))
    (c39lo : m0.next + 66 ≤ c39) (c42lo : m0.next + 66 ≤ c42) (c45lo : m0.next + 66 ≤ c45)
    (c39hi : c39 < m.next) (c42hi : c42 < m.next) (c45hi : c45 < m.next) (mlo : m0.next + 66 ≤ m.next)
    (lx : ∀ y, 49 ≤ y → y ≤ 58 → L[y]? = some (m0.next + y))
    (tlt : tb < m0.next) (own0 : m0.Own tb) (fit0 : to + tn ≤ (m0.blocks tb).size)
    (n1 : 1 ≤ n) (n3 : n < 4) (ntn : n ≤ tn) (tnlt : tn < 2 ^ 64) (hx : ∀ i < n, -128 ≤ x i ∧ x i < 128) :
    Fin P o (St m k (F copyShortFn L 8 20)) (CopyPost tb to n x m0 vs0) := by
  have hn := I.next
  have ownT : ∀ {m' : Mem} {L' : List Nat}, Inv (TRs tb to n) (fun _ => False) m0 m' L' →
      m'.Own tb ∧ (m'.blocks tb).size = (m0.blocks tb).size :=
    fun I' => ⟨I'.keeps.owned tb tlt id own0, (I'.keeps.root tb _ tlt id own0.root).2.1⟩
  -- `live 49`, the first byte.
  obtain ⟨m1, R1, v49, I1, e1n, e1⟩ := live_assign (P := P) (o := o) (k := k) (fn := copyShortFn) (b := 8) (i := 20)
    (x := 49) (ty := i8) (rv := .use (.copy (.var 39))) (v := .int (x 0)) I rfl (lx 49 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L.set 49 m.next) (b' := 8) (i' := 21) v39 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds8 (hx 0 (by omega)))
  generalize hL1 : L.set 49 m.next = L1 at R1 v49 I1
  have g1 : ∀ y, y ≠ 49 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 50`, `0`; `live 51`, `target[0]`.
  obtain ⟨m2, R2, v50, I2, e2n, e2⟩ := live_assign (P := P) (o := o) (k := k) (fn := copyShortFn) (b := 8) (i := 22)
    (x := 50) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I1 rfl
    (by rw [g1 50 (by decide)]; exact lx 50 (by decide) (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  generalize hL2 : L1.set 50 m1.next = L2 at R2 v50 I2
  have g2 : ∀ y, y ≠ 50 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have S2 : Spans m2 L2 8 24 m0.next tb to tn sp n :=
    S.mv (fun y hy => by rw [g2 y (by omega), g1 y (by omega)]) fun c h1 h2 => by
      rw [e2 c (by omega) (by omega), e1 c (by omega) (by omega)]
  have T2 := ownT I2
  obtain ⟨m3, k3, R3, v51, I3, K3, lt3⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k) (fn := copyShortFn)
    (callee := operator__Fn_5) (b := 8) (i := 24) (x := 51) (ty := .ptr) (U := .ptr tb (to + 1 * 0) 0) I2 rfl
    (by rw [g2 51 (by decide), g1 51 (by decide)]; exact lx 51 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L2.set 51 m2.next) (b' := 8) (i' := 25) S2.v5 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand
      (operands_cons (vmv (L' := L2.set 51 m2.next) (b' := 8) (i' := 25) v50 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil))
    found_i (spec_i (.ptr (m0.next + 59) 0 0) tb to 0 tn 0)
    (fun m' I' e => ⟨I'.fresh, rfl, by decide, (S2.o4.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S2.t0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact S2.t8,
      by rw [e tb (by omega) (by omega)]; exact T2.1.1, by rw [e tb (by omega) (by omega), T2.2]; omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld, _⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    rfl
  generalize hL3 : L2.set 51 m2.next = L3 at R3 v51 I3
  have g3 : ∀ y, y ≠ 51 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 : m2.next < m3.next := lt3
  have T3 := ownT I3
  -- `*target[0] = first`.
  have v49' : Val m3 (F copyShortFn L3 8 26) 49 m.next i8 (.int (x 0)) :=
    TbcHeap.Flow.vmvO (L' := L3) (b' := 8) (i' := 26)
      (vmv (L' := L2) (b' := 8) (i' := 24) v49 (by rw [g2 49 (by decide)]) (e2 _ (by omega) (by omega)))
      (g3 49 (by decide)) K3 (by omega) (by omega)
  obtain ⟨m4, st4, I4, rd4, kp4, ow4, ot4, n4'⟩ := store_tgt (P := P) (o := o) (k := k3) (j := 0) I3 rfl
    (by simpa using v51) v49' T3.1 (by rw [T3.2]; omega) (by omega) (holds8 (hx 0 (by omega)))
  have S4 : Spans m4 L3 8 27 m0.next tb to tn sp n :=
    (S2.keepsO (L' := L3) (b' := 8) (i' := 26) (fun y hy => g3 y (by omega)) K3 (by omega) fun c h1 h2 e => by omega).mv
      (fun _ _ => rfl) fun c h1 h2 => ot4 c (by omega)
  have hn4 : m4.next = m3.next := n4'
  have mvA : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val m (F copyShortFn L 8 20) y c ty v → c < m.next →
      m0.next + 66 ≤ c → y ≠ 49 → y ≠ 50 → y ≠ 51 → Val m4 (F copyShortFn L3 8 27) y c ty v :=
    fun y c ty v h h1 h2 h3 h4 h5 => by
      have a := vmv (L' := L2) (b' := 8) (i' := 24) h (by rw [g2 y h4, g1 y h3])
        (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
      exact vmv (TbcHeap.Flow.vmvO (L' := L3) (b' := 8) (i' := 26) a (g3 y h5) K3 (by omega) (by omega)) rfl
        (ot4 _ (by omega))
  -- `live 52`, the middle byte; `live 53`, `count >> 1`; `live 54`, `target[count >> 1]`.
  obtain ⟨m5, R5, v52, I5, e5n, e5⟩ := live_assign (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 8) (i := 27)
    (x := 52) (ty := i8) (rv := .use (.copy (.var 42))) (v := .int (x (n / 2))) I4 rfl
    (by rw [g3 52 (by decide), g2 52 (by decide), g1 52 (by decide)]; exact lx 52 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L3.set 52 m4.next) (b' := 8) (i' := 28)
      (mvA _ _ _ _ v42 (by omega) (by omega) (by decide) (by decide) (by decide)) (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds8 (hx _ (by omega)))
  generalize hL5 : L3.set 52 m4.next = L5 at R5 v52 I5
  have g5 : ∀ y, y ≠ 52 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m6, R6, v53, I6, e6n, e6⟩ := live_assign (P := P) (o := o) (k := k3) (fn := copyShortFn) (b := 8) (i := 29)
    (x := 53) (ty := u64) (rv := .shift .shr ⟨64, false⟩ (.copy (.var 10)) (.const 1)) (v := .int ((n / 2 : Nat) : Int))
    I5 rfl (by rw [g5 53 (by decide), g3 53 (by decide), g2 53 (by decide), g1 53 (by decide)]; exact lx 53 (by decide) (by decide))
    rfl rfl
    (fun m' e => bits_rvalue_shift (vmv (L' := L5.set 53 m5.next) (b' := 8) (i' := 30) S4.v10
      (by rw [List.getElem?_set_ne (by decide), g5 10 (by decide)]) (by rw [e _ (by omega) (by omega), e5 _ (by omega) (by omega)])).int
      (int_const 1) (shr1_eval (by omega)))
    (holds64 (by omega))
  generalize hL6 : L5.set 53 m5.next = L6 at R6 v53 I6
  have g6 : ∀ y, y ≠ 53 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have S6 : Spans m6 L6 8 31 m0.next tb to tn sp n :=
    S4.mv (fun y hy => by rw [g6 y (by omega), g5 y (by omega)]) fun c h1 h2 => by
      rw [e6 c (by omega) (by omega), e5 c (by omega) (by omega)]
  have T6 := ownT I6
  obtain ⟨m7, k7, R7, v54, I7, K7, lt7⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k3) (fn := copyShortFn)
    (callee := operator__Fn_5) (b := 8) (i := 31) (x := 54) (ty := .ptr) (U := .ptr tb (to + 1 * (n / 2)) 0) I6 rfl
    (by rw [g6 54 (by decide), g5 54 (by decide), g3 54 (by decide), g2 54 (by decide), g1 54 (by decide)]; exact lx 54 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L6.set 54 m6.next) (b' := 8) (i' := 32) S6.v5 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand
      (operands_cons (vmv (L' := L6.set 54 m6.next) (b' := 8) (i' := 32) v53 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil))
    found_i (spec_i (.ptr (m0.next + 59) 0 0) tb to 0 tn (n / 2))
    (fun m' I' e => ⟨I'.fresh, rfl, by omega, (S6.o4.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S6.t0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact S6.t8,
      by rw [e tb (by omega) (by omega)]; exact T6.1.1, by rw [e tb (by omega) (by omega), T6.2]; omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld, _⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    rfl
  generalize hL7 : L6.set 54 m6.next = L7 at R7 v54 I7
  have g7 : ∀ y, y ≠ 54 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have hn6 : m6.next < m7.next := lt7
  have T7 := ownT I7
  have v52' : Val m7 (F copyShortFn L7 8 33) 52 m4.next i8 (.int (x (n / 2))) :=
    TbcHeap.Flow.vmvO (L' := L7) (b' := 8) (i' := 33)
      (vmv (L' := L6) (b' := 8) (i' := 31) v52 (by rw [g6 52 (by decide)]) (e6 _ (by omega) (by omega)))
      (g7 52 (by decide)) K7 (by omega) (by omega)
  have rb7 : ∀ j, m7.read (.ptr tb (to + j) 0) i8 = m4.read (.ptr tb (to + j) 0) i8 := fun j => by
    rw [K7.read tb _ 0 i8 (by omega) (by omega) (by simp), read_of_block_eq (e6 tb (by omega) (by omega)),
      read_of_block_eq (e5 tb (by omega) (by omega))]
  obtain ⟨m8, st8, I8, rd8, kp8, ow8, ot8, n8'⟩ := store_tgt (P := P) (o := o) (k := k7) (j := n / 2) I7 rfl
    (by simpa using v54) v52' T7.1 (by rw [T7.2]; omega) (by omega) (holds8 (hx _ (by omega)))
  have S8 : Spans m8 L7 8 34 m0.next tb to tn sp n :=
    (S6.keepsO (L' := L7) (b' := 8) (i' := 33) (fun y hy => g7 y (by omega)) K7 (by omega) fun c h1 h2 e => by omega).mv
      (fun _ _ => rfl) fun c h1 h2 => ot8 c (by omega)
  have hn8 : m8.next = m7.next := n8'
  have mvB : ∀ (y c : Nat) (ty : MemTy) (v : Value), Val m4 (F copyShortFn L3 8 27) y c ty v → c < m4.next →
      m0.next + 66 ≤ c → y ≠ 52 → y ≠ 53 → y ≠ 54 → Val m8 (F copyShortFn L7 8 34) y c ty v :=
    fun y c ty v h h1 h2 h3 h4 h5 => by
      have a := vmv (L' := L6) (b' := 8) (i' := 31) h (by rw [g6 y h4, g5 y h3])
        (by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
      exact vmv (TbcHeap.Flow.vmvO (L' := L7) (b' := 8) (i' := 33) a (g7 y h5) K7 (by omega) (by omega)) rfl
        (ot8 _ (by omega))
  -- `live 55`, the last byte; `live 56`, `1`; `live 57`, `count - 1`; `live 58`, `target[count - 1]`.
  obtain ⟨m9, R9, v55, I9, e9n, e9⟩ := live_assign (P := P) (o := o) (k := k7) (fn := copyShortFn) (b := 8) (i := 34)
    (x := 55) (ty := i8) (rv := .use (.copy (.var 45))) (v := .int (x (n - 1))) I8 rfl
    (by rw [g7 55 (by decide), g6 55 (by decide), g5 55 (by decide), g3 55 (by decide), g2 55 (by decide), g1 55 (by decide)]; exact lx 55 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_use (vmv (L' := L7.set 55 m8.next) (b' := 8) (i' := 35)
      (mvB _ _ _ _ (mvA _ _ _ _ v45 (by omega) (by omega) (by decide) (by decide) (by decide)) (by omega) (by omega)
        (by decide) (by decide) (by decide)) (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (holds8 (hx _ (by omega)))
  generalize hL9 : L7.set 55 m8.next = L9 at R9 v55 I9
  have g9 : ∀ y, y ≠ 55 → L9[y]? = L7[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m10, R10, v56, I10, e10n, e10⟩ := live_assign (P := P) (o := o) (k := k7) (fn := copyShortFn) (b := 8) (i := 36)
    (x := 56) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I9 rfl
    (by rw [g9 56 (by decide), g7 56 (by decide), g6 56 (by decide), g5 56 (by decide), g3 56 (by decide), g2 56 (by decide), g1 56 (by decide)]; exact lx 56 (by decide) (by decide))
    rfl rfl (fun m' _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
  generalize hL10 : L9.set 56 m9.next = L10 at R10 v56 I10
  have g10 : ∀ y, y ≠ 56 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have S10 : Spans m10 L10 8 38 m0.next tb to tn sp n :=
    S8.mv (fun y hy => by rw [g10 y (by omega), g9 y (by omega)]) fun c h1 h2 => by
      rw [e10 c (by omega) (by omega), e9 c (by omega) (by omega)]
  obtain ⟨m11, R11, v57, I11, e11n, e11⟩ := live_assign (P := P) (o := o) (k := k7) (fn := copyShortFn) (b := 8) (i := 38)
    (x := 57) (ty := u64) (rv := .binop .sub ⟨64, false⟩ (.copy (.var 10)) (.copy (.var 56))) (v := .int ((n - 1 : Nat) : Int))
    I10 rfl
    (by rw [g10 57 (by decide), g9 57 (by decide), g7 57 (by decide), g6 57 (by decide), g5 57 (by decide), g3 57 (by decide), g2 57 (by decide), g1 57 (by decide)]; exact lx 57 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L10.set 57 m10.next) (b' := 8) (i' := 39) S10.v10 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).int (vmv (L' := L10.set 57 m10.next) (b' := 8) (i' := 39) v56
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (sub_eval (b := 1) (by omega) n1))
    (holds64 (by omega))
  generalize hL11 : L10.set 57 m10.next = L11 at R11 v57 I11
  have g11 : ∀ y, y ≠ 57 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have S11 : Spans m11 L11 8 40 m0.next tb to tn sp n :=
    S10.mv (fun y hy => g11 y (by omega)) fun c h1 h2 => e11 c (by omega) (by omega)
  have T11 := ownT I11
  obtain ⟨m12, k12, R12, v58, I12, K12, lt12⟩ := TbcHeap.Flow.live_call (P := P) (o := o) (k := k7) (fn := copyShortFn)
    (callee := operator__Fn_5) (b := 8) (i := 40) (x := 58) (ty := .ptr) (U := .ptr tb (to + 1 * (n - 1)) 0) I11 rfl
    (by rw [g11 58 (by decide), g10 58 (by decide), g9 58 (by decide), g7 58 (by decide), g6 58 (by decide), g5 58 (by decide), g3 58 (by decide), g2 58 (by decide), g1 58 (by decide)]; exact lx 58 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L11.set 58 m11.next) (b' := 8) (i' := 41) S11.v5 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand
      (operands_cons (vmv (L' := L11.set 58 m11.next) (b' := 8) (i' := 41) v57 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil))
    found_i (spec_i (.ptr (m0.next + 59) 0 0) tb to 0 tn (n - 1))
    (fun m' I' e => ⟨I'.fresh, rfl, by omega, (S11.o4.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [read_of_block_eq (e _ (by omega) (by omega))]; exact S11.t0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact S11.t8,
      by rw [e tb (by omega) (by omega)]; exact T11.1.1, by rw [e tb (by omega) (by omega), T11.2]; omega⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨_, e, ld, _⟩ => exact ⟨by rw [e], ld⟩
      | .trap, ⟨h, _⟩ => exact absurd h (by omega))
    rfl
  generalize hL12 : L11.set 58 m11.next = L12 at R12 v58 I12
  have hn11 : m11.next < m12.next := lt12
  have T12 := ownT I12
  have v55' : Val m12 (F copyShortFn L12 8 42) 55 m8.next i8 (.int (x (n - 1))) := by
    have a := vmv (L' := L11) (b' := 8) (i' := 40) v55 (by rw [g11 55 (by decide), g10 55 (by decide)])
      (by rw [e11 _ (by omega) (by omega), e10 _ (by omega) (by omega)])
    exact TbcHeap.Flow.vmvO (L' := L12) (b' := 8) (i' := 42) a
      (by rw [← hL12, List.getElem?_set_ne (by decide)]) K12 (by omega) (by omega)
  have rb12 : ∀ j, m12.read (.ptr tb (to + j) 0) i8 = m8.read (.ptr tb (to + j) 0) i8 := fun j => by
    rw [K12.read tb _ 0 i8 (by omega) (by omega) (by simp), read_of_block_eq (e11 tb (by omega) (by omega)),
      read_of_block_eq (e10 tb (by omega) (by omega)), read_of_block_eq (e9 tb (by omega) (by omega))]
  obtain ⟨m13, st13, I13, rd13, kp13, ow13, ot13, n13'⟩ := store_tgt (P := P) (o := o) (k := k12) (j := n - 1) I12 rfl
    (by simpa using v58) v55' T12.1 (by rw [T12.2]; omega) (by omega) (holds8 (hx _ (by omega)))
  have st14 : P.step o (St m13 k12 (F copyShortFn L12 8 43)) = St m13 k12 (F copyShortFn L12 3 0) := step_goto' rfl
  have fin : ∀ i < n, m13.read (.ptr tb (to + i) 0) i8 = some (.int (x i)) := by
    intro i hi
    have h3 : i = n - 1 ∨ (i ≠ n - 1 ∧ i = n / 2) ∨ (i ≠ n - 1 ∧ i ≠ n / 2 ∧ i = 0) := by omega
    rcases h3 with h | ⟨h1, h⟩ | ⟨h1, h2, h⟩
    · subst h; exact rd13
    · rw [kp13 i h1, rb12, h]; exact rd8
    · rw [kp13 i h1, rb12, kp8 i h2, rb7, h]; exact rd4
  have R : Reach P o (St m k (F copyShortFn L 8 20)) (St m13 k12 (F copyShortFn L12 3 0)) :=
    ((((R1.trans R2).trans R3).step st4 |>.trans R5 |>.trans R6 |>.trans R7 |>.step st8 |>.trans R9 |>.trans R10
      |>.trans R11 |>.trans R12 |>.step st13 |>.step st14))
  exact R.fin (cs_ret I13 tlt own0 fin)

/-! ### `copyShort`'s triple -/

set_option maxHeartbeats 16000000 in
/-- `copyShort(target, source)`: the target's first `count` bytes read as the source's did, for any `count ≤ 23`,
source and target in any blocks, the same included, at any offsets; nothing else is written. -/
theorem copyShort_correct (P : Program) (found_sz : P.find sizeFn_6.name = some sizeFn_6)
    (found_w : P.find writeWordFn.name = some writeWordFn) (found_w4 : P.find writeWordFn_2.name = some writeWordFn_2)
    (found_s : P.find subspanFn_2.name = some subspanFn_2) (found_s' : P.find subspanFn_3.name = some subspanFn_3)
    (found_r : P.find readWordFn.name = some readWordFn) (found_r4 : P.find readWordFn_2.name = some readWordFn_2)
    (found_l : P.find lastFn.name = some lastFn) (found_i : P.find operator__Fn_8.name = some operator__Fn_8)
    (found_i' : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_sz : ∀ r n, Triple P sizeFn_6 (SpanSizePre r n) (LeafSizeShapePost n r))
    (spec_w : ∀ b o n W, Triple P writeWordFn (WritePre 64 b o n W) (WritePost 64 8 b o n W))
    (spec_w4 : ∀ b o n W, Triple P writeWordFn_2 (WritePre 32 b o n W) (WritePost 32 4 b o n W))
    (spec_s : ∀ r t b o tg n i, Triple P subspanFn_2 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_s' : ∀ r t b o tg n i, Triple P subspanFn_3 (SubPre r t b o tg n i) (SubPost r b o tg n i))
    (spec_r : ∀ b o tg n x, Triple P readWordFn (WordPre 8 b o tg n x) (WordPost 8 n x))
    (spec_r4 : ∀ b o tg n x, Triple P readWordFn_2 (WordPre 4 b o tg n x) (WordPost 4 n x))
    (spec_l : ∀ r t b o tg n c, Triple P lastFn (LastPre r t b o tg n c) (LastPost r b o tg n c))
    (spec_i : ∀ r b o tg n i, Triple P operator__Fn_8 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r))
    (spec_i' : ∀ r b o tg n i, Triple P operator__Fn_5 (IndexPre 1 r b o tg n i) (LeafIndexPost 1 b o tg n i r)) :
    ∀ tb to tn sp n x, Triple P copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x) := by
  intro tb to tn sp n x orc m vs k ⟨fresh, hvs, n23, ntn, tnlt, own0, fit0, asp, hsrc⟩
  subst hvs
  have tlt : tb < m.next := Nat.lt_of_not_le fun le => by have := own0.1; rw [fresh tb le] at this; cases this
  have nlt : n < 2 ^ 64 := by omega
  have acc : copyShortFn.accepts [.ptr tb to 0, .int tn, sp, .int n] = true := by
    simp only [Func.accepts, copyShortFn, List.zip_cons_cons, List.zip_nil_right, List.all_cons, List.all_nil, asp]
    simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  -- The source's bytes are `char`s.
  have hx : ∀ i < n, -128 ≤ x i ∧ x i < 128 := by
    intro i hi
    rcases hsrc with h0 | ⟨sb, so, stg, -, -, -, rd⟩
    · omega
    · have := read_holds (rd i hi); simp [TbcCore.IntTy.holds] at this; omega
  let mE := (m.allocLocals copyShortFn.locals [.ptr tb to 0, .int tn, sp, .int n]).1
  let L0 := (entry copyShortFn m).locals
  have nE : mE.next = m.next + 59 := by rw [enter_next]; rfl
  have v0 : Val mE (F copyShortFn L0 0 0) 0 (m.next + 0) .ptr (.ptr tb to 0) := enter_param rfl rfl
  have v1 : Val mE (F copyShortFn L0 0 0) 1 (m.next + 1) u64 (.int tn) := enter_param rfl rfl
  have v2 : Val mE (F copyShortFn L0 0 0) 2 (m.next + 2) .ptr sp := enter_param rfl rfl asp
  have v3 : Val mE (F copyShortFn L0 0 0) 3 (m.next + 3) u64 (.int n) := enter_param rfl rfl
  have I0 : Inv (TRs tb to n) (fun _ => False) m mE L0 := Inv.enter fresh
  have lE : ∀ y, y < 59 → L0[y]? = some (m.next + y) := fun y hy => by
    show (List.range' m.next 59)[y]? = some (m.next + y)
    rw [List.getElem?_range' hy]; simp
  have st0 : copyShortFn.call m [.ptr tb to 0, .int tn, sp, .int n] k = St mE k (F copyShortFn L0 0 0) :=
    enter_call k acc
  -- `live 4`, the target's span; `live 5`, `&4`.
  obtain ⟨m1, st1, own1, size1, I1, n1, e1⟩ := live_obj (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 0)
    I0 rfl (lE 4 (by decide)) rfl
  generalize hL1 : L0.set 4 mE.next = L1 at st1 I1
  have g1 : ∀ y, y ≠ 4 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have l14 : L1[4]? = some mE.next := by rw [← hL1]; exact List.getElem?_set_self (by show 4 < (List.range' m.next 59).length; simp)
  obtain ⟨m2, R2, v5, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 1)
    (x := 5) (ty := .ptr) (rv := .use (.addr 4)) (v := .ptr mE.next 0 0) I1 rfl
    (by rw [g1 5 (by decide)]; exact lE 5 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L1.set 5 m1.next)[4]? = some mE.next := by rw [List.getElem?_set_ne (by decide), l14]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL2 : L1.set 5 m1.next = L2 at R2 v5 I2
  have g2 : ∀ y, y ≠ 5 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have own2 : m2.Own (m.next + 59) := by rw [← nE]; exact own1.of_block_eq (e2 _ (by omega) (by omega))
  have hn1 : m1.next = mE.next + 1 := n1
  have hn2 : m2.next = m1.next + 1 := n2
  -- `target.data_ = data`, `target.size_ = size`.
  obtain ⟨m3, st3, hs3, rd3, ow3, ot3⟩ := assign_at (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 3)
    (off := 0) (ty := .ptr) (v := .ptr tb to 0) rfl v5 (own1.of_block_eq (e2 _ (by omega) (by omega)))
    (by rw [e2 _ (by omega) (by omega), size1]; decide)
    (rvalue_use (vmv v0 (by rw [g2 0 (by decide), g1 0 (by decide)])
      (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) rfl
  have n3 : m3.next = m2.next := store_next hs3
  have I3 : Inv (TRs tb to n) (fun _ => False) m m3 L2 :=
    I2.local_ (fun c lt => ot3 c (by omega)) (I2.fresh.store hs3) (alive_store hs3) (by omega)
  have v5' : Val m3 (F copyShortFn L2 0 4) 5 m1.next .ptr (.ptr mE.next 0 0) := vmv v5 rfl (ot3 _ (by omega))
  obtain ⟨m4, st4, hs4, rd4, ow4, ot4⟩ := assign_at (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 4)
    (off := 8) (ty := u64) (v := .int tn) rfl v5' ow3
    (by rw [store_size hs3, e2 _ (by omega) (by omega), size1]; decide)
    (rvalue_use (vmv v1 (by rw [g2 1 (by decide), g1 1 (by decide)])
      (by rw [ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) (holds64 tnlt)
  have n4 : m4.next = m3.next := store_next hs4
  have I4 : Inv (TRs tb to n) (fun _ => False) m m4 L2 :=
    I3.local_ (fun c lt => ot4 c (by omega)) (I3.fresh.store hs4) (alive_store hs4) (by omega)
  have rd4' : m4.read (.ptr mE.next 0 0) .ptr = some (.ptr tb to 0) := by
    rw [read_store_disjoint hs4 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; simp [MemTy.width])]; exact rd3
  -- `live 6`, the source's span; `live 7`, `&6`.
  obtain ⟨m5, st5, own5, size5, I5, n5, e5⟩ := live_obj (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 5)
    I4 rfl (by rw [g2 6 (by decide), g1 6 (by decide)]; exact lE 6 (by decide)) rfl
  generalize hL5 : L2.set 6 m4.next = L5 at st5 I5
  have g5 : ∀ y, y ≠ 6 → L5[y]? = L2[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have l56 : L5[6]? = some m4.next := by
    rw [← hL5]; exact List.getElem?_set_self (by rw [← hL2, ← hL1]; show 6 < ((List.range' m.next 59).set 4 _ |>.set 5 _).length; simp)
  obtain ⟨m6, R6, v7, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 6)
    (x := 7) (ty := .ptr) (rv := .use (.addr 6)) (v := .ptr m4.next 0 0) I5 rfl
    (by rw [g5 7 (by decide), g2 7 (by decide), g1 7 (by decide)]; exact lE 7 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L5.set 7 m5.next)[6]? = some m4.next := by rw [List.getElem?_set_ne (by decide), l56]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL6 : L5.set 7 m5.next = L6 at R6 v7 I6
  have g6 : ∀ y, y ≠ 7 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  have hn5 : m5.next = m4.next + 1 := n5
  have hn6 : m6.next = m5.next + 1 := n6
  -- `source.data_ = data`, `source.size_ = size`.
  obtain ⟨m7, st7, hs7, rd7, ow7, ot7⟩ := assign_at (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 8)
    (off := 0) (ty := .ptr) (v := sp) rfl v7 (own5.of_block_eq (e6 _ (by omega) (by omega)))
    (by rw [e6 _ (by omega) (by omega), size5]; decide)
    (rvalue_use (vmv v2 (by rw [g6 2 (by decide), g5 2 (by decide), g2 2 (by decide), g1 2 (by decide)])
      (by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), ot4 _ (by omega), ot3 _ (by omega),
        e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) asp
  have n7 : m7.next = m6.next := store_next hs7
  have I7 : Inv (TRs tb to n) (fun _ => False) m m7 L6 :=
    I6.local_ (fun c lt => ot7 c (by omega)) (I6.fresh.store hs7) (alive_store hs7) (by omega)
  have v7' : Val m7 (F copyShortFn L6 0 9) 7 m5.next .ptr (.ptr m4.next 0 0) := vmv v7 rfl (ot7 _ (by omega))
  obtain ⟨m8, st8, hs8, rd8, ow8, ot8⟩ := assign_at (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 9)
    (off := 8) (ty := u64) (v := .int n) rfl v7' ow7
    (by rw [store_size hs7, e6 _ (by omega) (by omega), size5]; decide)
    (rvalue_use (vmv v3 (by rw [g6 3 (by decide), g5 3 (by decide), g2 3 (by decide), g1 3 (by decide)])
      (by rw [ot7 _ (by omega), e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), ot4 _ (by omega),
        ot3 _ (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])).operand) (holds64 nlt)
  have n8 : m8.next = m7.next := store_next hs8
  have I8 : Inv (TRs tb to n) (fun _ => False) m m8 L6 :=
    I7.local_ (fun c lt => ot8 c (by omega)) (I7.fresh.store hs8) (alive_store hs8) (by omega)
  have rd8' : m8.read (.ptr m4.next 0 0) .ptr = some sp := by
    rw [read_store_disjoint hs8 (fun _ _ _ _ _ e1 e2 => by cases e1; cases e2; simp [MemTy.width])]; exact rd7
  -- `live 8`, `8`; `live 9`, `4`.
  obtain ⟨m9, R9, -, I9, n9, e9⟩ := live_assign (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 10)
    (x := 8) (ty := u64) (rv := .use (.const 8)) (v := .int 8) I8 rfl
    (by rw [g6 8 (by decide), g5 8 (by decide), g2 8 (by decide), g1 8 (by decide)]; exact lE 8 (by decide)) rfl rfl
    (fun m' _ => rvalue_const) (by decide)
  generalize hL9 : L6.set 8 m8.next = L9 at R9 I9
  have g9 : ∀ y, y ≠ 8 → L9[y]? = L6[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m10, R10, -, I10, n10, e10⟩ := live_assign (P := P) (o := orc) (k := k) (fn := copyShortFn) (b := 0) (i := 12)
    (x := 9) (ty := u64) (rv := .use (.const 4)) (v := .int 4) I9 rfl
    (by rw [g9 9 (by decide), g6 9 (by decide), g5 9 (by decide), g2 9 (by decide), g1 9 (by decide)]; exact lE 9 (by decide)) rfl rfl
    (fun m' _ => rvalue_const) (by decide)
  generalize hL10 : L9.set 9 m9.next = L10 at R10 I10
  have g10 : ∀ y, y ≠ 9 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have hn9 : m9.next = m8.next + 1 := n9
  have hn10 : m10.next = m9.next + 1 := n10
  -- The spans, as stored.
  have hb4 : mE.next = m.next + 59 := nE
  have hb5 : m1.next = m.next + 60 := by omega
  have hb6 : m4.next = m.next + 61 := by omega
  have hb7 : m5.next = m.next + 62 := by omega
  have hb10 : m10.next = m.next + 65 := by
    have := hb7; rw [hn10, hn9, n8, n7, hn6]; omega
  have eT : ∀ c, m.next + 59 ≤ c → c ≤ m.next + 62 → m10.blocks c = m8.blocks c := fun c h1 h2 => by
    rw [e10 c (by omega) (by omega), e9 c (by omega) (by omega)]
  have V5 : Val m10 (F copyShortFn L10 0 14) 5 (m.next + 60) .ptr (.ptr (m.next + 59) 0 0) := by
    have a : Val m4 (F copyShortFn L2 0 5) 5 m1.next .ptr (.ptr mE.next 0 0) := vmv v5' rfl (ot4 _ (by omega))
    have b := vmv (L' := L10) (b' := 0) (i' := 14) a
      (by rw [g10 5 (by decide), g9 5 (by decide), g6 5 (by decide), g5 5 (by decide)])
      (by rw [eT _ (by omega) (by omega), ot8 _ (by omega), ot7 _ (by omega), e6 _ (by omega) (by omega),
        e5 _ (by omega) (by omega)])
    rwa [hb4, hb5] at b
  have V7 : Val m10 (F copyShortFn L10 0 14) 7 (m.next + 62) .ptr (.ptr (m.next + 61) 0 0) := by
    have a : Val m8 (F copyShortFn L6 0 10) 7 m5.next .ptr (.ptr m4.next 0 0) := vmv v7' rfl (ot8 _ (by omega))
    have b := vmv (L' := L10) (b' := 0) (i' := 14) a (by rw [g10 7 (by decide), g9 7 (by decide)]) (eT _ (by omega) (by omega))
    rwa [hb6, hb7] at b
  have own4' : m10.Own (m.next + 59) := by
    rw [← hb4]; exact ow4.of_block_eq (by rw [eT _ (by omega) (by omega), ot8 _ (by omega), ot7 _ (by omega),
      e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)])
  have own6' : m10.Own (m.next + 61) := by
    rw [← hb6]; exact ow8.of_block_eq (eT _ (by omega) (by omega))
  have size4' : (m10.blocks (m.next + 59)).size = 16 := by
    rw [eT _ (by omega) (by omega), ot8 _ (by omega), ot7 _ (by omega), e6 _ (by omega) (by omega),
      e5 _ (by omega) (by omega), ← hb4, store_size hs4, store_size hs3, e2 _ (by omega) (by omega), size1]
  have size6' : (m10.blocks (m.next + 61)).size = 16 := by
    rw [eT _ (by omega) (by omega), ← hb6, store_size hs8, store_size hs7, e6 _ (by omega) (by omega), size5]
  have t0' : m10.read (.ptr (m.next + 59) 0 0) .ptr = some (.ptr tb to 0) := by
    rw [read_of_block_eq (eT _ (by omega) (by omega)), read_of_block_eq (ot8 _ (by omega)),
      read_of_block_eq (ot7 _ (by omega)), read_of_block_eq (e6 _ (by omega) (by omega)),
      read_of_block_eq (e5 _ (by omega) (by omega)), ← hb4]; exact rd4'
  have t8' : m10.read (.ptr (m.next + 59) 8 0) u64 = some (.int tn) := by
    rw [read_of_block_eq (eT _ (by omega) (by omega)), read_of_block_eq (ot8 _ (by omega)),
      read_of_block_eq (ot7 _ (by omega)), read_of_block_eq (e6 _ (by omega) (by omega)),
      read_of_block_eq (e5 _ (by omega) (by omega)), ← hb4]; exact rd4
  have p0' : m10.read (.ptr (m.next + 61) 0 0) .ptr = some sp := by
    rw [read_of_block_eq (eT _ (by omega) (by omega)), ← hb6]; exact rd8'
  have p8' : m10.read (.ptr (m.next + 61) 8 0) u64 = some (.int n) := by
    rw [read_of_block_eq (eT _ (by omega) (by omega)), ← hb6]; exact rd8
  have low10 : ∀ c, c < m.next → m10.blocks c = m.blocks c := fun c lt => by
    rw [e10 c (by omega) (by omega), e9 c (by omega) (by omega), ot8 c (by omega), ot7 c (by omega),
      e6 c (by omega) (by omega), e5 c (by omega) (by omega), ot4 c (by omega), ot3 c (by omega),
      e2 c (by omega) (by omega), e1 c (by omega) (by omega), enter_low lt]
  -- `live 10`, `source.size()`.
  have lX : ∀ y, 10 ≤ y → y < 59 → L10[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g10 y (by omega), g9 y (by omega), g6 y (by omega), g5 y (by omega), g2 y (by omega), g1 y (by omega)]
    exact lE y h2
  obtain ⟨m11, k11, R11, v10, I11, K11, lt11⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k) (fn := copyShortFn)
    (callee := sizeFn_6) (b := 0) (i := 14) (x := 10) (ty := u64) (U := .int n) I10 rfl (lX 10 (by decide) (by decide)) rfl rfl
    (fun m' e => operands_cons (vmv (L' := L10.set 10 m10.next) (b' := 0) (i' := 15) V7 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand operands_nil)
    found_sz (spec_sz (.ptr (m.next + 61) 0 0) n)
    (fun m' I' e => ⟨I'.fresh, rfl, (own6'.of_block_eq (e _ (by omega) (by omega))).root.canRead 0,
      by rw [Mem.read_shift, read_of_block_eq (e _ (by omega) (by omega))]; exact p8'⟩)
    (fun m' r m'' h => by
      match r, h with
      | .ret (some _), ⟨e, ld, _, _⟩ => exact ⟨by rw [e], ld⟩)
    (holds64 nlt)
  generalize hL11 : L10.set 10 m10.next = L11 at R11 v10 I11
  have g11 : ∀ y, y ≠ 10 → L11[y]? = L10[y]? := fun y ne => by rw [← hL11, List.getElem?_set_ne (Ne.symm ne)]
  have hn11 : m10.next < m11.next := lt11
  -- `live 11`, `8 <= count`.
  obtain ⟨m12, R12, v11, I12, n12, e12⟩ := live_assign (P := P) (o := orc) (k := k11) (fn := copyShortFn) (b := 0) (i := 16)
    (x := 11) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.const 8) (.copy (.var 10))) (v := .int (if 8 ≤ n then 1 else 0))
    I11 rfl (by rw [g11 11 (by decide)]; exact lX 11 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop' (int_const 8) (vmv (L' := L11.set 11 m11.next) (b' := 0) (i' := 17) v10
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (le_eval (a := 8) (by decide) nlt))
    (by split <;> rfl)
  generalize hL12 : L11.set 11 m11.next = L12 at R12 v11 I12
  have g12 : ∀ y, y ≠ 11 → L12[y]? = L11[y]? := fun y ne => by rw [← hL12, List.getElem?_set_ne (Ne.symm ne)]
  -- What every branch is given.
  have rX : ∀ c, m.next + 59 ≤ c → c ≤ m.next + 62 → ∀ off ty, m12.read (.ptr c off 0) ty = m10.read (.ptr c off 0) ty :=
    fun c h1 h2 off ty => by
      rw [read_of_block_eq (e12 c (by omega) (by omega)), K11.read c off 0 ty (by omega) (by omega) (by simp)]
  have oX : ∀ c, m.next + 59 ≤ c → c ≤ m.next + 62 → m10.Own c → m12.Own c ∧ (m12.blocks c).size = (m10.blocks c).size :=
    fun c h1 h2 ow => ⟨(K11.owned c (by omega) (by omega) ow).of_block_eq (e12 c (by omega) (by omega)),
      by rw [e12 c (by omega) (by omega)]; exact (K11.root c _ (by omega) (by omega) ow.root).2.1⟩
  have SX : ∀ bb, Spans m12 L12 bb 0 m.next tb to tn sp n := fun bb =>
    ⟨vmv (TbcHeap.Flow.vmvO (L' := L11) (b' := 0) (i' := 16) V5 (g11 5 (by decide)) K11 (by omega) (by omega))
      (g12 5 (by decide)) (e12 _ (by omega) (by omega)),
     vmv (TbcHeap.Flow.vmvO (L' := L11) (b' := 0) (i' := 16) V7 (g11 7 (by decide)) K11 (by omega) (by omega))
      (g12 7 (by decide)) (e12 _ (by omega) (by omega)),
     by rw [← hb10]; exact vmv v10 (g12 10 (by decide)) (e12 _ (by omega) (by omega)),
     (oX _ (by omega) (by omega) own4').1, by rw [(oX _ (by omega) (by omega) own4').2]; exact size4',
     by rw [rX _ (by omega) (by omega)]; exact t0', by rw [rX _ (by omega) (by omega)]; exact t8',
     (oX _ (by omega) (by omega) own6').1, by rw [(oX _ (by omega) (by omega) own6').2]; exact size6',
     by rw [rX _ (by omega) (by omega)]; exact p0', by rw [rX _ (by omega) (by omega)]; exact p8'⟩
  have lY : ∀ y, 12 ≤ y → y < 59 → L12[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g12 y (by omega), g11 y (by omega)]; exact lX y (by omega) h2
  have SRX : ∀ sb so stg, sb < m.next → Src m sb so stg n x → Src m12 sb so stg n x := fun sb so stg lt h =>
    ((h.blk (low10 sb lt)).keepsO K11 (by omega) (by omega)).blk (e12 sb (by omega) (by omega))
  have hm12 : m.next + 66 ≤ m12.next := by have := I12.next; omega
  have R : Reach P orc (copyShortFn.call m [.ptr tb to 0, .int tn, sp, .int n] k) (St m12 k11 (F copyShortFn L12 0 18)) := by
    rw [st0]
    exact ((((((((((((Reach.one st1).trans R2).step st3).step st4).step st5).trans R6).step st7).step st8).trans R9).trans
      R10).trans R11).trans R12)
  by_cases h8 : 8 ≤ n
  · -- Block 1: eight bytes or more.
    have v11' : Val m12 (F copyShortFn L12 0 18) 11 m11.next bool (.int 1) := by rwa [ite_eq_left h8] at v11
    have st : P.step orc (St m12 k11 (F copyShortFn L12 0 18)) = St m12 k11 (F copyShortFn L12 1 0) :=
      step_branch' rfl v11'.int
    obtain ⟨sb, so, stg, rfl, can, -, rd⟩ := hsrc.resolve_left (by omega)
    have slt : sb < m.next := fresh.lt_of_canRead can
    exact (R.step st).fin (cs_b1 found_w found_s found_s' found_r found_l spec_w spec_s spec_s' spec_r spec_l I12 (SX 1)
      hm12 (fun y h1 h2 => lY y h1 (by omega)) tlt own0 fit0 h8 n23 ntn tnlt hx slt (SRX sb so stg slt ⟨can, rd⟩))
  -- Block 2: fewer than eight; `4 <= count`.
  have v11' : Val m12 (F copyShortFn L12 0 18) 11 m11.next bool (.int 0) := by rwa [ite_eq_right h8] at v11
  have st13 : P.step orc (St m12 k11 (F copyShortFn L12 0 18)) = St m12 k11 (F copyShortFn L12 2 0) :=
    step_branch' rfl v11'.int
  obtain ⟨m13, R13, v29, I13, n13, e13⟩ := live_assign (P := P) (o := orc) (k := k11) (fn := copyShortFn) (b := 2)
    (i := 0) (x := 29) (ty := bool) (rv := .binop .le ⟨64, false⟩ (.const 4) (.copy (.var 10)))
    (v := .int (if 4 ≤ n then 1 else 0)) I12 rfl (lY 29 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop' (int_const 4) (vmv (L' := L12.set 29 m12.next) (b' := 2) (i' := 1) (SX 2).v10
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int (le_eval (a := 4) (by decide) nlt))
    (by split <;> rfl)
  generalize hL13 : L12.set 29 m12.next = L13 at R13 v29 I13
  have g13 : ∀ y, y ≠ 29 → L13[y]? = L12[y]? := fun y ne => by rw [← hL13, List.getElem?_set_ne (Ne.symm ne)]
  have S13 : ∀ bb, Spans m13 L13 bb 0 m.next tb to tn sp n := fun bb =>
    (SX bb).mv (fun y hy => g13 y (by omega)) fun c h1 h2 => e13 c (by omega) (by omega)
  have SR13 : ∀ sb so stg, sb < m.next → Src m sb so stg n x → Src m13 sb so stg n x := fun sb so stg lt h =>
    (SRX sb so stg lt h).blk (e13 sb (by omega) (by omega))
  have hm13 : m.next + 66 ≤ m13.next := by have := I13.next; omega
  have R13' : Reach P orc (copyShortFn.call m [.ptr tb to 0, .int tn, sp, .int n] k) (St m13 k11 (F copyShortFn L13 2 2)) :=
    (R.step st13).trans R13
  by_cases h4 : 4 ≤ n
  · -- Block 6: four to seven bytes.
    have v29' : Val m13 (F copyShortFn L13 2 2) 29 m12.next bool (.int 1) := by rwa [ite_eq_left h4] at v29
    have st : P.step orc (St m13 k11 (F copyShortFn L13 2 2)) = St m13 k11 (F copyShortFn L13 6 0) :=
      step_branch' rfl v29'.int
    obtain ⟨sb, so, stg, rfl, can, -, rd⟩ := hsrc.resolve_left (by omega)
    have slt : sb < m.next := fresh.lt_of_canRead can
    exact (R13'.step st).fin (cs_b6 found_w4 found_s found_r4 found_l spec_w4 spec_s spec_r4 spec_l I13 (S13 6) hm13
      (fun y h1 h2 => by rw [g13 y (by omega)]; exact lY y (by omega) (by omega)) tlt own0 fit0 h4 (by omega) ntn tnlt hx
      slt (SR13 sb so stg slt ⟨can, rd⟩))
  -- Block 7: fewer than four; `0 < count`.
  have v29' : Val m13 (F copyShortFn L13 2 2) 29 m12.next bool (.int 0) := by rwa [ite_eq_right h4] at v29
  have st14 : P.step orc (St m13 k11 (F copyShortFn L13 2 2)) = St m13 k11 (F copyShortFn L13 7 0) :=
    step_branch' rfl v29'.int
  obtain ⟨m14, R14, v37, I14, n14, e14⟩ := live_assign (P := P) (o := orc) (k := k11) (fn := copyShortFn) (b := 7)
    (i := 0) (x := 37) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I13 rfl
    (by rw [g13 37 (by decide)]; exact lY 37 (by decide) (by decide)) rfl rfl
    (fun m' _ => rvalue_cast_eq (int_const 0) (by decide)) (by decide)
  generalize hL14 : L13.set 37 m13.next = L14 at R14 v37 I14
  have g14 : ∀ y, y ≠ 37 → L14[y]? = L13[y]? := fun y ne => by rw [← hL14, List.getElem?_set_ne (Ne.symm ne)]
  obtain ⟨m15, R15, v38, I15, n15, e15⟩ := live_assign (P := P) (o := orc) (k := k11) (fn := copyShortFn) (b := 7)
    (i := 2) (x := 38) (ty := bool) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 37)) (.copy (.var 10)))
    (v := .int (if 0 < n then 1 else 0)) I14 rfl
    (by rw [g14 38 (by decide), g13 38 (by decide)]; exact lY 38 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_binop' (vmv (L' := L14.set 38 m14.next) (b' := 7) (i' := 3) v37
      (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).int
      (vmv (L' := L14.set 38 m14.next) (b' := 7) (i' := 3) (S13 7).v10
      (by rw [List.getElem?_set_ne (by decide), g14 10 (by decide)])
      (by rw [e _ (by omega) (by omega), e14 _ (by omega) (by omega)])).int (lt_eval (a := 0) (by decide) nlt))
    (by split <;> rfl)
  generalize hL15 : L14.set 38 m14.next = L15 at R15 v38 I15
  have g15 : ∀ y, y ≠ 38 → L15[y]? = L14[y]? := fun y ne => by rw [← hL15, List.getElem?_set_ne (Ne.symm ne)]
  have hn14 : m14.next = m13.next + 1 := n14
  have R15' : Reach P orc (copyShortFn.call m [.ptr tb to 0, .int tn, sp, .int n] k) (St m15 k11 (F copyShortFn L15 7 4)) :=
    ((R13'.step st14).trans R14).trans R15
  by_cases h0 : 0 < n
  · -- Block 8: one to three bytes.
    have v38' : Val m15 (F copyShortFn L15 7 4) 38 m14.next bool (.int 1) := by rwa [ite_eq_left h0] at v38
    have st : P.step orc (St m15 k11 (F copyShortFn L15 7 4)) = St m15 k11 (F copyShortFn L15 8 0) :=
      step_branch' rfl v38'.int
    obtain ⟨sb, so, stg, rfl, can, -, rd⟩ := hsrc.resolve_left (by omega)
    have slt : sb < m.next := fresh.lt_of_canRead can
    have S15 : Spans m15 L15 8 0 m.next tb to tn (.ptr sb so stg) n :=
      (S13 8).mv (fun y hy => by rw [g15 y (by omega), g14 y (by omega)]) fun c h1 h2 => by
        rw [e15 c (by omega) (by omega), e14 c (by omega) (by omega)]
    have SR15 : Src m15 sb so stg n x :=
      ((SR13 sb so stg slt ⟨can, rd⟩).blk (e14 sb (by omega) (by omega))).blk (e15 sb (by omega) (by omega))
    refine (R15'.step st).fin (cs_b8r found_i spec_i I15 S15 (by omega)
      (fun y h1 h2 => by rw [g15 y (by omega), g14 y (by omega), g13 y (by omega)]; exact lY y (by omega) (by omega))
      (by omega) (by omega) hx slt SR15 ?_)
    intro m' k' L' c39 c42 c45 I' S' v39 v42 v45 l39 l42 l45 h39 h42 h45 hm' lx'
    exact cs_b8w found_i' spec_i' I' S' v39 v42 v45 l39 l42 l45 h39 h42 h45 (by have := I15.next; omega) lx' tlt own0
      fit0 (by omega) (by omega) ntn tnlt hx
  · -- Block 3, at once: no bytes.
    have v38' : Val m15 (F copyShortFn L15 7 4) 38 m14.next bool (.int 0) := by rwa [ite_eq_right h0] at v38
    have st : P.step orc (St m15 k11 (F copyShortFn L15 7 4)) = St m15 k11 (F copyShortFn L15 3 0) :=
      step_branch' rfl v38'.int
    exact (R15'.step st).fin (cs_ret I15 tlt own0 fun i hi => absurd hi (by omega))

theorem cfound_copyShort :
    program.find sizeFn_6.name = some sizeFn_6 ∧ program.find writeWordFn.name = some writeWordFn ∧
      program.find writeWordFn_2.name = some writeWordFn_2 ∧ program.find subspanFn_2.name = some subspanFn_2 ∧
      program.find subspanFn_3.name = some subspanFn_3 ∧ program.find readWordFn.name = some readWordFn ∧
      program.find readWordFn_2.name = some readWordFn_2 ∧ program.find lastFn.name = some lastFn ∧
      program.find operator__Fn_8.name = some operator__Fn_8 ∧ program.find operator__Fn_5.name = some operator__Fn_5 := by
  decide +kernel

/-- `copyShort` in `TbcHeap.Lowered.DsInt.program`. -/
theorem copyShort_program (tb to tn : Nat) (sp : Value) (n : Nat) (x : Nat → Int) :
    Triple program copyShortFn (CopyPre tb to tn sp n x) (CopyPost tb to n x) :=
  have f := cfound_copyShort
  copyShort_correct program f.1 f.2.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1 f.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.1
    f.2.2.2.2.2.2.2.2.1 f.2.2.2.2.2.2.2.2.2 cspanSize_shape write64_program write32_program spanSub_program cspanSub_program
    read64_program read32_program cspanLast_program cspanIndex_program spanIndex_program tb to tn sp n x
end Copy

end TbcHeap.Lowered.StringCopy
