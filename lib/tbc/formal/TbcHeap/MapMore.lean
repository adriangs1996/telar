import TbcHeap.MapGrow
import TbcDs.MapRest

/-!
# `ds::Map`'s `findMut`, `assign`, `clear`, `reserve` and move constructor

The triples of more members of `ds::Map<int, int, SystemAllocator, KeyBits>`, as `TbcHeap/Lowered/MapInt.lean`
holds them, run as `program`, against `TbcDs/Map.lean` and the operations `TbcDs/MapRest.lean` adds:

- `findMut_correct`: `findMut(key)` as `find` (`FindPost`), through `entriesMut()`.
- `assign_oracle`, `assign_correct`, `assign_grants`: `assign(key, value)` writes the value of the key's entry,
  the model's `replace`, and its 8 bytes alone; or adds the key as `insert` does, growing when it has no slot to
  spare, whose `std::bad_alloc` needs `malloc`'s null.
- `clear_correct`: the model's `clear`, every slot of the storage it keeps empty, `size_` 0 and `growth_left_` the
  capacity's growth.
- `reserve_oracle`, `reserve_correct`, `reserve_grants`: nothing when `size_ + growth_left_` reaches the count;
  else `rehash` into the model's `reserveCap count` slots, the doubling loop run against `TbcDs.MapM.capLoop`;
  `std::bad_array_new_length` past `SIZE_MAX / 2` or where `allocateBlock`'s bytes overflow (`allocateBlock_big`,
  `rehash_big`), and `std::bad_alloc` when `malloc` refuses the block.
- `insert_room_keeps_growth`: a new key's `insert` with a slot to spare keeps the storage and does not lower
  `size_ + growth_left_`, so the inserts that `reserve` made room for stay in its storage.
- `moveCtor_correct`: `this` takes `other`'s map, allocator and storage through five `std::exchange`s, and
  `other` is left empty; only the two `Map`s' 48 bytes change.

The proofs step frames with the kits of `MapUpdate.lean` (`FS`) and `MapGrow.lean` (`Env`). `rehash`'s triple
is `MapGrow.lean`'s, whose postcondition states the mask and growth it stores, which `reserve` states.

Not proven here: the move assignment, `operator=(Map&&)`.
-/

namespace TbcHeap.Lowered.MapMore

open TbcHeap.Lowered.MapInt



/-- What `reserve(count)` needs: the `Map` and a count, a `std::size_t`. -/
def ReservePre (pb off g : Nat) (st : MapState) (count : Nat) (m : Mem) (vs : List Value) : Prop :=
  MapPre pb off g st [.int count] m vs ∧ count < 2 ^ 64

/-- `reserve(count)`: the map as it was when it has room for `count` entries already; else the same entries,
in new storage of the model's `reserveCap count` slots, whose growth, `size_ + growth_left_`, reaches the
count, the old storage freed. Past `SIZE_MAX / 2`, or past the largest capacity whose block's bytes fit a
`std::size_t`, `std::bad_array_new_length`, and when `malloc` refuses the block, `std::bad_alloc`; either
with the `Map` as it was and nothing allocated. It never traps. -/
def ReservePost (pb off g : Nat) (st : MapState) (count : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ st', MapAt m' pb off g st' ∧ st'.memory = st.memory ∧ st'.size = st.size ∧
      (∀ k w, st'.map.Holds k w ↔ st.map.Holds k w) ∧ count ≤ st'.size + st'.growth ∧
      ((count ≤ st.size + st.growth ∧ st' = st ∧ Loads m m') ∨
        (st.size + st.growth < count ∧ st'.map.mask = TbcDs.MapM.reserveCap count ∧
          st'.size + st'.growth = TbcDs.MapM.growthOf st'.map.mask ∧ GrowFrame m m' pb off))
  | .unwind e, m' => st.size + st.growth < count ∧ MapAt m' pb off g st ∧ Loads m m' ∧
      ((e = "std::bad_array_new_length" ∧ (2 ^ 63 ≤ count ∨ 2 ^ 60 < TbcDs.MapM.reserveCap count + 1)) ∨
        (e = "std::bad_alloc" ∧ count < 2 ^ 63 ∧ TbcDs.MapM.reserveCap count + 1 ≤ 2 ^ 60))
  | _, _ => False


/-- `assign(key, value)`: false, the key's entry holding the value in its slot, every other byte as it
was but the entry's 8 bytes, when the map holds the key; true and what `insert` gives otherwise: the map
holding the key with the value besides what it held, one more entry, in the same storage when it had a slot
to spare, the table then the model's `add` (`Added`), else in new storage. When growing fails, the exception, and the `Map` as it was with nothing
allocated. It never traps. -/
def AssignPost (pb off g : Nat) (st : MapState) (k v : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => ∃ st', MapAt m' pb off g st' ∧ st'.memory = st.memory ∧
      ((r = .int 0 ∧ ∃ i w hb, i < st.map.mask ∧ (st.map.control i).isFull = true ∧ st.map.entries i = some (k, w) ∧
          Storage m pb off hb ∧ st' = { st with map := st.map.replace i v } ∧
          Writes m m' (.ptr hb (st.map.mask + 9 + 8 * i) 0) 8) ∨
        (r = .int 1 ∧ (∀ w, ¬ st.map.Holds k w) ∧ st'.size = st.size + 1 ∧
          (∀ k' w, st'.map.Holds k' w ↔ (k' = k ∧ w = v) ∨ st.map.Holds k' w) ∧
          (0 < st.growth → MapFrame m m' pb off) ∧ (st.growth = 0 → GrowFrame m m' pb off) ∧
          (0 < st.growth → Added st st' k v)))
  | .unwind e, m' => st.growth = 0 ∧ (∀ w, ¬ st.map.Holds k w) ∧
      e = "std::bad_alloc" ∧ MapAt m' pb off g st ∧ Loads m m'
  | _, _ => False



/-- What the move constructor needs: `this`, 48 bytes of a block reached only through its root, apart
from the global and from the storage of `other`, a `Map` in another block. -/
def MoveCtorPre (pb off ob ooff g : Nat) (st : MapState) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .ptr ob ooff 0] ∧ m.Own pb ∧ off + 48 ≤ (m.blocks pb).size ∧ pb ≠ g ∧ pb ≠ ob ∧
    (∀ hb, Storage m ob ooff hb → pb ≠ hb) ∧ MapAt m ob ooff g st

/-- `this` holds `other`'s map, allocator and storage, the same block, and `other` the empty map with its
allocator; only the two `Map`s' 48 bytes change. It neither traps nor throws. -/
def MoveCtorPost (pb off ob ooff g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => MapAt m' pb off g st ∧ MapAt m' ob ooff g (emptyState st.memory) ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 48), (.ptr ob ooff 0, 48)] (fun _ => False) ∧
      (∀ hb, Storage m' pb off hb ↔ Storage m ob ooff hb) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False



end TbcHeap.Lowered.MapMore

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits Mem.Root.canWrite)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)
open TbcHeap.Flow


/-! ## `allocateBlock` and `rehash` past the largest capacity -/

/-- What `allocateBlock(memory, capacity)` needs where the block's bytes overflow a `std::size_t`: the
result's slot, the allocator, and a capacity whose entries do not fit after their offset `e`. -/
private def ABlockBigPre (rb ro : Nat) (q : Value) (c e : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0, q, .int c] ∧ MemTy.ptr.admits q = true ∧ c < 2 ^ 64 ∧ entriesOffsetW c = e ∧
    e < 2 ^ 64 ∧ (2 ^ 64 - 1 - e) / 8 < c

/-- `std::bad_array_new_length`, before any allocation: it only loads. -/
private def ABlockBigPost (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .unwind e, m' => e = "std::bad_array_new_length" ∧ Loads m m'
  | _, _ => False

private theorem allocateBlock_big (rb ro : Nat) (q : Value) (c e : Nat) :
    Triple program allocateBlockFn (ABlockBigPre rb ro q c e) ABlockBigPost := by
  intro orc m vs k ⟨fresh, hvs, aq, hc, he, hel, big⟩
  subst hvs
  have acc : allocateBlockFn.accepts [.ptr rb ro 0, q, .int c] = true := by
    simp only [Func.accepts, allocateBlockFn, List.length_cons, List.length_nil, List.zip_cons_cons, List.zip_nil_right,
      List.all_cons, List.all_nil, aq]
    simp [MemTy.admits, IntTy.holds] <;> omega
  let f := allocateBlockFn
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 3) E0 rfl rfl rfl
    (fun m' E => rvalue_use (E.var (x := 2) rfl (.head _) rfl)) (g_u64 (n := c) (by omega))
  obtain ⟨m2, s2, E2, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 4) E1 rfl rfl
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 3) (f := f)
    (dest := some (.var 4)) rfl (g_ops1 (E2.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (life_entriesOffset_correct c hc) ⟨E2.inv.fresh, rfl⟩
  obtain ⟨rfl, ld3⟩ := retPost_val hp3
  rw [he] at ha3
  obtain ⟨k3, m4, R4, E4, -⟩ := g_backv (E2.loads ld3) rfl ha3 (x := 4) rfl rfl (g_u64 (n := e) hel)
  obtain ⟨m5, R5, E5, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 0) (i := 4) (x := 5) E4 rfl rfl rfl
    (fun m' E => rvalue_binop' (int_const 18446744073709551615) (E.int (x := 4) rfl (.head _) rfl)
      (VecInt.sub_eval (a := 18446744073709551615) (b := e) (by decide) (by omega)))
    (g_u64 (n := 18446744073709551615 - e) (by omega))
  obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 0) (i := 6) (x := 6) E5 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 5) rfl (.head _) rfl) (int_const 8) (g_div_eval (by omega)))
    (g_u64 (n := (18446744073709551615 - e) / 8) (by omega))
  obtain ⟨m7, R7, E7, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 0) (i := 8) (x := 7) (v := .int 1)
    E6 rfl rfl rfl (fun m' E => rvalue_binop' (E.int (x := 6) rfl (.head _) rfl) (E.int (x := 3) rfl (.head _) rfl)
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_left (by omega)])) rfl
  have s8 := g_br (P := program) (o := orc) (k := k3) (b := 0) (i := 10) (l := 1) rfl (E7.int (x := 7) rfl (.head _) rfl) rfl
  -- Block 1: `throw std::bad_array_new_length{}`, out of the frame.
  have R := R1.step s2 |>.trans R4 |>.trans R5 |>.trans R6 |>.trans R7 |>.step s8
    |>.step (step_throw' (e := "std::bad_array_new_length") rfl) |>.step (step_unwind_out' rfl)
  rw [enter_call k acc]
  refine R.done (r := .unwind "std::bad_array_new_length") ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E7.release (b := 1) (i := 0)
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

/-- `rehash(capacity)` past the largest capacity: `allocateBlock`'s `std::bad_array_new_length`, before
any allocation. -/
private theorem rehash_big (pb off g : Nat) (st : MapState) (c e : Nat) :
    Triple program rehashFn (fun m vs => m.Fresh ∧ vs = [.ptr pb off 0, .int c] ∧ MapAt m pb off g st ∧ c < 2 ^ 64 ∧
      entriesOffsetW c = e ∧ e < 2 ^ 64 ∧ (2 ^ 64 - 1 - e) / 8 < c) ABlockBigPost := by
  intro orc m vs k ⟨fresh, hvs, h, hc, he, hel, big⟩
  subst hvs
  have plt : pb < m.next := own_lt h.own fresh
  have acc : rehashFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, rehashFn, MemTy.admits, IntTy.holds] <;> omega
  let f := rehashFn
  have hlen : f.locals.length = 48 := rfl
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 1) (x := 3)
    (v := .ptr (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next 0 0) E1 rfl rfl rfl
    (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨m3, R3, E3, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 3) (x := 4)
    (v := st.memory) E2 rfl rfl rfl
    (fun m' E' => rvalue_use (E'.at (r := 0) rfl (.head _) rfl (E'.inv.keeps.owned pb plt id h.own)
      (by rw [E'.inv.keeps.read pb _ 0 _ plt id (by simp), Nat.add_zero]; exact h.memory))) h.memoryPtr
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 5) (f := f)
    (dest := none) rfl (g_ops3 (E3.var (x := 3) rfl (.head _) rfl) (E3.var (x := 4) rfl (.head _) rfl)
      (E3.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (allocateBlock_big (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next 0 st.memory c e)
    ⟨E3.inv.fresh, rfl, h.memoryPtr, hc, he, hel, big⟩
  match r4, hp4, ha4 with
  | .unwind e', hp4, ha4 =>
    obtain ⟨rfl, ld4⟩ := hp4
    have hU := ha4.unwind_eq
    rw [unwindInto_out (by rfl)] at hU
    have E4 := E3.loads ld4
    have R := (Reach.one s1).trans R2 |>.trans R3 |>.trans (⟨n4, hU⟩ : Reach program orc _ _)
    rw [enter_call k acc]
    refine R.done (r := .unwind "std::bad_array_new_length") ⟨rfl, rfl⟩ ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E4.release (b := 0) (i := 5)
    exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩
  | .ret _, hp4, _ => exact hp4.elim
  | .trap, hp4, _ => exact hp4.elim

/-! ## `reserve`'s loop -/

/-- The locals `reserve`'s loop keeps: `this`, the count, and the capacity. -/
private def σR (pb off count c : Nat) : Nat → Option Cells := fun x =>
  if x = 0 then some [(0, .ptr, .ptr pb off 0)] else if x = 1 then some [(0, u64, .int count)]
  else if x = 8 then some [(0, u64, .int c)] else none

private theorem σR_of {σ : Nat → Option Cells} {pb off count c : Nat}
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h1 : σ 1 = some [(0, u64, .int count)])
    (h8 : σ 8 = some [(0, u64, .int c)]) :
    ∀ x cs, σR pb off count c x = some cs → ∃ cs', σ x = some cs' ∧ ∀ c ∈ cs, c ∈ cs' := by
  intro x cs hx
  unfold σR at hx
  split at hx
  · subst_vars; cases hx; exact ⟨_, h0, fun _ h => h⟩
  · split at hx
    · subst_vars; cases hx; exact ⟨_, h1, fun _ h => h⟩
    · split at hx
      · subst_vars; cases hx; exact ⟨_, h8, fun _ h => h⟩
      · cases hx

/-- `growthOf` as the C++ computes it, on `std::size_t`, against the model's, for the capacities the loop
visits: they agree below `2^63`, and at `2^64 - 1` both reach every count below `2^63`. -/
private theorem growth_iff {j count : Nat} (hj : j ≤ 61) (hc : count < 2 ^ 63) :
    growthW (2 ^ (j + 3) - 1) < count ↔ TbcDs.MapM.growthOf (2 ^ (j + 3) - 1) < count := by
  rcases Nat.lt_or_ge j 61 with lt | ge
  · have : 2 ^ (j + 3) ≤ 2 ^ 63 := Nat.pow_le_pow_right (by decide) (by omega)
    have := Nat.two_pow_pos (j + 3)
    rw [growthW_eq (by omega)]; rfl
  · have e : j = 61 := by omega
    subst e
    constructor <;> intro h <;> exfalso
    · have : growthW (2 ^ (61 + 3) - 1) = 2 ^ 64 - 1 := by decide
      omega
    · have : TbcDs.MapM.growthOf (2 ^ (61 + 3) - 1) = 2 ^ 64 - 1 - 2 ^ 61 := by decide
      omega

private theorem growthW_lt (c : Nat) : growthW c < 2 ^ 64 := Nat.mod_lt _ (by decide)

private theorem rs_finds : program.find growthOfFn.name = some growthOfFn ∧ program.find rehashFn.name = some rehashFn := by
  constructor <;> decide +kernel

set_option maxHeartbeats 4000000 in
/-- Block 5, the head of `reserve`'s loop at capacity `2^(j+3) - 1`: `growthOf(capacity) < count`, to block
6 when the model's growth falls short of the count, else to block 7. -/
private theorem rs_head {pb off count j : Nat} {m0 mz m : Mem} {L : List Nat} {k : Nat} (hj : j ≤ 61)
    (hcount : count < 2 ^ 63) (orc : Oracle)
    (E : Env reserveFn m0 [] (fun _ => False) [] [] mz m L (σR pb off count (2 ^ (j + 3) - 1))) :
    ∃ m' L' mz' k' σ', Reach program orc (St m k (F reserveFn L 5 0))
        (St m' k' (F reserveFn L' (if TbcDs.MapM.growthOf (2 ^ (j + 3) - 1) < count then 6 else 7) 0)) ∧
      Env reserveFn m0 [] (fun _ => False) [] [] mz' m' L' σ' ∧ σ' 0 = some [(0, .ptr, .ptr pb off 0)] ∧
      σ' 1 = some [(0, u64, .int count)] ∧ σ' 8 = some [(0, u64, .int (2 ^ (j + 3) - 1 : Nat))] := by
  have hp : 2 ^ (j + 3) ≤ 2 ^ 64 := Nat.pow_le_pow_right (by decide) (by omega)
  have hc : 2 ^ (j + 3) - 1 < 2 ^ 64 := by omega
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 11) E rfl rfl
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 5) (i := 1) (f := reserveFn)
    (dest := some (.var 11)) rfl (g_ops1 (E1.var (x := 8) rfl (.head _) rfl)) rs_finds.1 (growthOf_correct _ hc)
    ⟨E1.inv.fresh, rfl⟩
  obtain ⟨rfl, ld2⟩ := retPost_val hp2
  obtain ⟨k2, m3, R3, E3, -⟩ := g_backv (E1.loads ld2) rfl ha2 (x := 11) rfl rfl (g_u64 (growthW_lt _))
  obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 5) (i := 2) (x := 12)
    (v := .int (if growthW (2 ^ (j + 3) - 1) < count then 1 else 0)) E3 rfl rfl rfl
    (fun m' E' => rvalue_binop' (E'.int (x := 11) rfl (.head _) rfl) (E'.int (x := 1) rfl (.head _) rfl)
      (VecInt.lt_eval (growthW_lt _) (by omega))) (by split <;> rfl)
  have s5 := g_br (P := program) (o := orc) (k := k2) (b := 5) (i := 4)
    (l := if TbcDs.MapM.growthOf (2 ^ (j + 3) - 1) < count then 6 else 7) rfl (E4.int (x := 12) rfl (.head _) rfl)
    (by
      by_cases hh : growthW (2 ^ (j + 3) - 1) < count
      · rw [if_pos hh, if_pos ((growth_iff hj hcount).1 hh)]; rfl
      · rw [if_neg hh, if_neg (fun h => hh ((growth_iff hj hcount).2 h))]; rfl)
  exact ⟨m4, _, _, k2, _, (((Reach.one s1).trans R3).trans R4).step s5, E4, rfl, rfl, rfl⟩

set_option maxHeartbeats 4000000 in
/-- Block 6: the capacity doubled, `capacity * 2 + 1`, back to the loop's head. -/
private theorem rs_step {pb off count j : Nat} {m0 mz m : Mem} {L : List Nat} {k : Nat} {σ : Nat → Option Cells}
    (hj : j < 61) (orc : Oracle) (E : Env reserveFn m0 [] (fun _ => False) [] [] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h1 : σ 1 = some [(0, u64, .int count)])
    (h8 : σ 8 = some [(0, u64, .int (2 ^ (j + 3) - 1 : Nat))]) :
    ∃ m' L' mz', Reach program orc (St m k (F reserveFn L 6 0)) (St m' k (F reserveFn L' 5 0)) ∧
      Env reserveFn m0 [] (fun _ => False) [] [] mz' m' L' (σR pb off count (2 ^ (j + 1 + 3) - 1)) := by
  have hp : 2 ^ (j + 3) ≤ 2 ^ 63 := Nat.pow_le_pow_right (by decide) (by omega)
  have hp0 : 0 < 2 ^ (j + 3) := Nat.two_pow_pos _
  have e2 : 2 ^ (j + 1 + 3) = 2 ^ (j + 3) * 2 := by rw [← Nat.pow_succ]
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 0) (x := 13)
    (v := .int ((2 : Nat) : Int)) E rfl rfl rfl (fun m' E' => rvalue_cast_eq (int_const 2) rfl) rfl
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 2) (x := 14)
    (v := .int (((2 ^ (j + 3) - 1) * 2 : Nat) : Int)) E1 rfl rfl rfl
    (fun m' E' => rvalue_binop'
      (E'.int (x := 8) (cs := [(0, u64, .int ((2 ^ (j + 3) - 1 : Nat) : Int))]) (by simp [upd, h8]) (.head _) rfl)
      (E'.int (x := 13) rfl (.head _) rfl) (VecInt.mul_eval (by omega) (by decide) (by omega)))
    (g_u64 (by omega))
  obtain ⟨m3, R3, E3, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 4) (x := 15)
    (v := .int ((1 : Nat) : Int)) E2 rfl rfl rfl (fun m' E' => rvalue_cast_eq (int_const 1) rfl) rfl
  obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 6) (x := 16)
    (v := .int ((2 ^ (j + 1 + 3) - 1 : Nat) : Int)) E3 rfl rfl rfl
    (fun m' E' => rvalue_binop' (E'.int (x := 14) rfl (.head _) rfl)
      (E'.int (x := 15) rfl (.head _) rfl)
      (by rw [TbcHeap.Lowered.VecInt.add_eval (by omega) (by decide) (by omega)]; congr 2; omega)) (g_u64 (by omega))
  obtain ⟨m5, s5, E5, -⟩ := g_assign (P := program) (o := orc) (k := k) (b := 6) (i := 8) (x := 8)
    (cs := [(0, u64, .int (2 ^ (j + 3) - 1 : Nat))]) (v := .int ((2 ^ (j + 1 + 3) - 1 : Nat) : Int)) E4 rfl
    (by simp [upd, h8]) rfl (rvalue_use (E4.var (x := 16) rfl (.head _) rfl)) (g_u64 (by omega))
  exact ⟨m5, _, _, (((R1.trans R2).trans R3).trans R4).step s5 |>.step (g_goto rfl),
    E5.weaken (σR_of (by simp [upd, h0]) (by simp [upd, h1]) (by simp [upd]))⟩

set_option maxHeartbeats 4000000 in
/-- `reserve`'s loop from the head of block 5 at capacity `2^(j+3) - 1`, with `fuel` doublings of the model
left: it reaches block 7 at the model's capacity. -/
private theorem rs_loop {pb off count : Nat} {m0 : Mem} (hcount : count < 2 ^ 63) (orc : Oracle) :
    ∀ fuel j mz m L k, j + fuel = 61 → (j = 0 ∨ TbcDs.MapM.growthOf (2 ^ (j + 2) - 1) < count) →
      TbcDs.MapM.capLoop count fuel (2 ^ (j + 3) - 1) = TbcDs.MapM.reserveCap count →
      Env reserveFn m0 [] (fun _ => False) [] [] mz m L (σR pb off count (2 ^ (j + 3) - 1)) →
      ∃ m' L' mz' k', Reach program orc (St m k (F reserveFn L 5 0)) (St m' k' (F reserveFn L' 7 0)) ∧
        Env reserveFn m0 [] (fun _ => False) [] [] mz' m' L' (σR pb off count (TbcDs.MapM.reserveCap count)) := by
  intro fuel
  induction fuel with
  | zero =>
    intro j mz m L k hj prev hcap E
    have e : j = 61 := by omega
    subst e
    obtain ⟨m', L', mz', k', σ', R, E', h0, h1, h8⟩ := rs_head (k := k) (by omega) hcount orc E
    have ng : ¬ TbcDs.MapM.growthOf (2 ^ (61 + 3) - 1) < count := by
      have : TbcDs.MapM.growthOf (2 ^ (61 + 3) - 1) = 2 ^ 64 - 1 - 2 ^ 61 := by decide
      omega
    rw [if_neg ng] at R
    have hc : 2 ^ (61 + 3) - 1 = TbcDs.MapM.reserveCap count := hcap
    rw [hc] at h8
    exact ⟨m', L', mz', k', R, E'.weaken (σR_of h0 h1 h8)⟩
  | succ fuel ih =>
    intro j mz m L k hj prev hcap E
    obtain ⟨m', L', mz', k', σ', R, E', h0, h1, h8⟩ := rs_head (k := k) (by omega) hcount orc E
    by_cases lt : TbcDs.MapM.growthOf (2 ^ (j + 3) - 1) < count
    · rw [if_pos lt] at R
      have hj61 : j < 61 := by
        refine Nat.lt_of_not_le fun h61 => ?_
        have e : j = 61 := by omega
        subst e
        have : TbcDs.MapM.growthOf (2 ^ (61 + 3) - 1) = 2 ^ 64 - 1 - 2 ^ 61 := by decide
        omega
      obtain ⟨m'', L'', mz'', R', E''⟩ := rs_step (k := k') hj61 orc E' h0 h1 h8
      have hp0 : 0 < 2 ^ (j + 3) := Nat.two_pow_pos _
      have e2 : 2 * (2 ^ (j + 3) - 1) + 1 = 2 ^ (j + 1 + 3) - 1 := by
        rw [show 2 ^ (j + 1 + 3) = 2 ^ (j + 3) * 2 by rw [← Nat.pow_succ]]; omega
      have hcap' : TbcDs.MapM.capLoop count fuel (2 ^ (j + 1 + 3) - 1) = TbcDs.MapM.reserveCap count := by
        rw [← hcap, TbcDs.MapM.capLoop_step, if_pos lt, e2]
      obtain ⟨m3, L3, mz3, k3, R3, E3⟩ := ih (j + 1) mz'' m'' L'' k' (by omega)
        (Or.inr (by rw [show j + 1 + 2 = j + 3 by omega]; exact lt)) hcap' E''
      exact ⟨m3, L3, mz3, k3, (R.trans R').trans R3, E3⟩
    · rw [if_neg lt] at R
      have hc : 2 ^ (j + 3) - 1 = TbcDs.MapM.reserveCap count := by
        rw [← hcap, TbcDs.MapM.capLoop_step, if_neg lt]
      rw [hc] at h8
      exact ⟨m', L', mz', k', R, E'.weaken (σR_of h0 h1 h8)⟩

/-- A run of a call, from the frame it enters, that ends: the triple's form, the run keeping the globals. -/
theorem call_done {P : Program} {o : Oracle} {f : Func} {m : Mem} {vs : List Value} {k : Nat} {s : State}
    {r : Outcome} {post : Outcome → Mem → Prop} (acc : f.accepts vs = true)
    (R : Reach P o (St (m.allocLocals f.locals vs).1 k (F f (List.range' m.next f.locals.length) 0 0)) s)
    (e : s.Ends r) (hp : s.mem.globals = m.globals → post r s.mem) :
    ∃ n r, (P.run o n (f.call m vs k)).Ends r ∧ post r (P.run o n (f.call m vs k)).mem := by
  obtain ⟨n, hn⟩ := R
  have hn' : P.run o n (f.call m vs k) = s := by rw [enter_call k acc]; exact hn
  have gl : s.mem.globals = m.globals := by
    rw [← hn']; exact (TbcHeap.Lowered.MapInt.bits_run_globals n _).trans (TbcHeap.LoadFrame.call_globals _ _)
  exact ⟨n, r, by rw [hn']; exact e, by rw [hn']; exact hp gl⟩

/-- The globals along a run from a call's frame. -/
theorem reach_glob {P : Program} {o : Oracle} {f : Func} {m : Mem} {vs : List Value} {k : Nat} {s : State}
    (R : Reach P o (St (m.allocLocals f.locals vs).1 k (F f (List.range' m.next f.locals.length) 0 0)) s) :
    s.mem.globals = m.globals := by
  obtain ⟨n, hn⟩ := R
  rw [← hn]; exact (TbcHeap.Lowered.MapInt.bits_run_globals n _).trans (bits_globals_allocLocals _ _)



/-- The return of a frame that wrote nothing itself, after a call that grew the `Map` below it: what
`GrowFrame` says of the call, it says of the frame's whole run, as in `grow_tail`. -/
theorem tail_grow {fn : Func} {m0 m1 m2 mz : Mem} {L : List Nat} {σ : Nat → Option Cells} {pb off g : Nat}
    {st st' : MapState} {b i : Nat} (fresh0 : m0.Fresh) (h0 : MapAt m0 pb off g st)
    (E : Env fn m0 [] (fun _ => False) [] [] mz m1 L σ) (hm2 : MapAt m2 pb off g st') (gf : GrowFrame m1 m2 pb off)
    (hst : ∀ hb, Storage m2 pb off hb → m1.next ≤ hb) :
    MapAt (m2.release (F fn L b i)) pb off g st' ∧ GrowFrame m0 (m2.release (F fn L b i)) pb off ∧
      ∀ o ty, (m2.release (F fn L b i)).read (.ptr pb o 0) ty = m2.read (.ptr pb o 0) ty := by
  have hpb : pb < m0.next := own_lt h0.own fresh0
  have K := E.inv.keeps
  have above : ∀ b ∈ L, m0.next ≤ b := fun b h => E.inv.above b (by simpa using h)
  have below : ∀ b ∈ L, b < m1.next := fun b h => E.inv.below b (by simpa using h)
  have rel : ∀ b', b' ∉ L → (m2.release (F fn L b i)).blocks b' = m2.blocks b' :=
    fun b' h => Mem.release_other _ _ h
  have nL : ∀ b', b' < m0.next → b' ∉ L := fun b' lt h => by have := above b' h; omega
  have glt : g < m0.next := own_lt h0.global.2.1 fresh0
  have rp : ∀ o ty, (m2.release (F fn L b i)).read (.ptr pb o 0) ty = m2.read (.ptr pb o 0) ty :=
    fun o ty => read_of_block_eq (rel pb (nL pb hpb)) o 0 ty
  have sto10 : ∀ b', Storage m1 pb off b' → Storage m0 pb off b' := fun b' ⟨⟨M, rM, pM⟩, r8⟩ =>
    ⟨⟨M, by rw [← K.read pb _ 0 _ hpb id (by simp)]; exact rM, pM⟩, by rw [← K.read pb _ 0 _ hpb id (by simp)]; exact r8⟩
  have sto01 : ∀ b', Storage m0 pb off b' → Storage m1 pb off b' := fun b' ⟨⟨M, rM, pM⟩, r8⟩ =>
    ⟨⟨M, by rw [K.read pb _ 0 _ hpb id (by simp)]; exact rM, pM⟩, by rw [K.read pb _ 0 _ hpb id (by simp)]; exact r8⟩
  refine ⟨hm2.blk (fun b' hb => ?_) rfl, ⟨?_, fun hb h => ?_, fun b' le al => ?_,
      fun hb ⟨⟨M, rM, pM⟩, r8⟩ => by
        have := hst hb ⟨⟨M, by rw [← rp]; exact rM, pM⟩, by rw [← rp]; exact r8⟩
        have := E.inv.next
        omega,
      gf.fresh.release _, by rw [Mem.release_next]; have := gf.next; have := E.inv.next; omega⟩, rp⟩
  · rcases hb with rfl | rfl | hs'
    · exact rel _ (nL _ hpb)
    · exact rel _ (nL _ glt)
    · exact rel _ fun h => by have := below b' h; have := hst b' hs'; omega
  · exact ((K.weaken (rs' := [(.ptr pb off 0, 48)]) (own' := Storage m0 pb off) (by simp) (by simp)).trans
      ((gf.keeps.mono E.inv.next).weaken (by simp) sto10)).trans
      (KeepsOut.of_eq fun b' lt => rel b' (nL b' lt))
  · have d := gf.freed hb (sto01 hb h)
    by_cases e : hb ∈ L
    · exact Mem.release_local _ _ e
    · rw [rel hb e]; exact d
  · have nl : b' ∉ L := fun h => by rw [Mem.release_local _ _ h] at al; cases al
    rw [rel b' nl] at al
    by_cases lt : b' < m1.next
    · cases hm : (m1.blocks b').alive with
      | true => exact absurd (by simpa using E.inv.conf b' le hm) nl
      | false => rw [gf.keeps.dead b' lt hm] at al; cases al
    · have ⟨⟨M, rM, pM⟩, r8⟩ := gf.only b' (by omega) al
      exact ⟨⟨M, by rw [rp]; exact rM, pM⟩, by rw [rp]; exact r8⟩

set_option maxHeartbeats 4000000 in
/-- Block 7: `rehash(capacity)` at the model's capacity, and the return; past the largest capacity
`allocateBlock`'s exception. -/
private theorem rs_tail {pb off g count : Nat} {st : MapState} {m0 m1 mz : Mem} {L : List Nat} {k1 k : Nat}
    (orc : Oracle) (fresh0 : m0.Fresh) (h0 : MapAt m0 pb off g st) (hcount : count < 2 ^ 63)
    (room : st.size + st.growth < count) (acc : reserveFn.accepts [.ptr pb off 0, .int count] = true)
    (R0 : Reach program orc (St (m0.allocLocals reserveFn.locals [.ptr pb off 0, .int count]).1 k
      (F reserveFn (List.range' m0.next reserveFn.locals.length) 0 0)) (St m1 k1 (F reserveFn L 7 0)))
    (E : Env reserveFn m0 [] (fun _ => False) [] [] mz m1 L (σR pb off count (TbcDs.MapM.reserveCap count))) :
    ∃ n r, (program.run orc n (reserveFn.call m0 [.ptr pb off 0, .int count] k)).Ends r ∧
      (MapMore.ReservePost pb off g st count m0 [.ptr pb off 0, .int count] r
          (program.run orc n (reserveFn.call m0 [.ptr pb off 0, .int count] k)).mem ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted orc r)) := by
  obtain ⟨i, hC, hi61, hroom, -⟩ := TbcDs.MapM.reserveCap_rep hcount
  have hpb : pb < m0.next := own_lt h0.own fresh0
  have gl1 : m1.globals = m0.globals := reach_glob R0
  have K := E.inv.keeps
  have h1 : MapAt m1 pb off g st := h0.locKeep' fresh0 (fun b o ty lt => K.read b o 0 ty lt id (by simp))
    (fun b lt ow => ⟨K.owned b lt id ow, (K.root b _ lt id ow.root).2.1⟩) (fun b lt => K.kind b lt) gl1
  have ev : m1.operands (F reserveFn L 7 0) [.copy (.var 0), .copy (.var 8)] =
      .ok (m1, [.ptr pb off 0, .int (TbcDs.MapM.reserveCap count : Nat)]) :=
    g_ops2 (E.var (x := 0) rfl (.head _) rfl) (E.var (x := 8) rfl (.head _) rfl)
  have hp0 : 0 < 2 ^ (i + 3) := Nat.two_pow_pos _
  have hp64 : 2 ^ (i + 3) ≤ 2 ^ 64 := Nat.pow_le_pow_right (by decide) (by omega)
  by_cases small : TbcDs.MapM.reserveCap count + 1 ≤ 2 ^ 60
  · have cap : CapOk (TbcDs.MapM.reserveCap count) := ⟨⟨i, hC⟩, small⟩
    have gW : growthW (TbcDs.MapM.reserveCap count) = TbcDs.MapM.growthOf (TbcDs.MapM.reserveCap count) :=
      growthW_eq (by omega)
    obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call_oracle (P := program) (o := orc) (k := k1) (b := 7) (i := 0) (f := reserveFn)
      (dest := none) rfl ev rs_finds.2 (rehash_grow pb off g st (TbcDs.MapM.reserveCap count))
      ⟨E.inv.fresh, rfl, h1, cap, by rw [gW]; omega⟩
    match r2, hp2, ha2 with
    | .ret (some _), hp2, _ => exact hp2.1.elim
    | .trap, hp2, _ => exact hp2.1.elim
    | .unwind e, hp2, ha2 =>
      obtain ⟨⟨he, -, ld2⟩, -, -, granted⟩ := hp2
      have hU := ha2.unwind_eq
      rw [unwindInto_out (by rfl)] at hU
      have E2 := E.loads ld2
      refine call_done (post := fun r m' => MapMore.ReservePost pb off g st count m0 [.ptr pb off 0, .int count] r m' ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted orc r)) (r := .unwind e) acc (R0.trans ⟨n2, hU⟩) ⟨rfl, rfl⟩ fun gl => ?_
      obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 7) (i := 0)
      have ldF := Loads.of_all kF.all freshF nextF deadF
      exact ⟨⟨room, h0.locKeep fresh0 ldF gl, ldF, Or.inr ⟨he, hcount, small⟩⟩, granted⟩
    | .ret none, hp2, ha2 =>
      obtain ⟨⟨st', hm2, hmem, hsize, -, hhold, gf⟩, hst, hrd, -⟩ := hp2
      obtain ⟨h24, h40⟩ := hrd rfl
      obtain ⟨k2, R2⟩ := g_back rfl ha2
      have R := (R0.trans R2).step (g_retn rfl)
      refine call_done (post := fun r m' => MapMore.ReservePost pb off g st count m0 [.ptr pb off 0, .int count] r m' ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret none) acc R ⟨rfl, rfl⟩ fun _ => ?_
      obtain ⟨hmF, gF, -⟩ := tail_grow (b := 7) (i := 1) fresh0 h0 E hm2 gf (hst rfl)
      have mk : st'.map.mask = TbcDs.MapM.reserveCap count := by
        have := hm2.mask; rw [h24] at this
        simp only [Option.some.injEq, Value.int.injEq] at this; omega
      have gk : st'.growth = growthW (TbcDs.MapM.reserveCap count) - st.size := by
        have := hm2.growth; rw [h40] at this
        simp only [Option.some.injEq, Value.int.injEq] at this; omega
      refine ⟨⟨st', hmF, hmem, hsize, hhold, by rw [hsize, gk, gW]; omega, Or.inr ⟨room, mk, ?_, gF⟩⟩,
        fun _ _ _ e => by cases e⟩
      rw [hsize, gk, mk, gW]; omega
  · have i58 : 58 ≤ i := by
      refine Nat.le_of_not_lt fun lt => small ?_
      have : 2 ^ (i + 3) ≤ 2 ^ 60 := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    obtain ⟨e, he, hel, hbig⟩ : ∃ e, entriesOffsetW (TbcDs.MapM.reserveCap count) = e ∧ e < 2 ^ 64 ∧
        (2 ^ 64 - 1 - e) / 8 < TbcDs.MapM.reserveCap count := by
      have hCv : TbcDs.MapM.reserveCap count = 2 ^ (i + 3) - 1 := by omega
      rw [hCv]
      have : i = 58 ∨ i = 59 ∨ i = 60 ∨ i = 61 := by omega
      rcases this with rfl | rfl | rfl | rfl <;> exact ⟨_, rfl, by decide, by decide⟩
    obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k1) (b := 7) (i := 0) (f := reserveFn)
      (dest := none) rfl ev rs_finds.2 (rehash_big pb off g st (TbcDs.MapM.reserveCap count) e)
      ⟨E.inv.fresh, rfl, h1, by omega, he, hel, hbig⟩
    match r2, hp2, ha2 with
    | .unwind e', hp2, ha2 =>
      obtain ⟨rfl, ld2⟩ := hp2
      have hU := ha2.unwind_eq
      rw [unwindInto_out (by rfl)] at hU
      have E2 := E.loads ld2
      refine call_done (post := fun r m' => MapMore.ReservePost pb off g st count m0 [.ptr pb off 0, .int count] r m' ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted orc r)) (r := .unwind "std::bad_array_new_length") acc (R0.trans ⟨n2, hU⟩) ⟨rfl, rfl⟩ fun gl => ?_
      obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 7) (i := 0)
      have ldF := Loads.of_all kF.all freshF nextF deadF
      exact ⟨⟨room, h0.locKeep fresh0 ldF gl, ldF, Or.inl ⟨rfl, Or.inr (by omega)⟩⟩,
        fun hs => absurd hs (by unfold ptrdiffMax; omega)⟩
    | .ret _, hp2, _ => exact hp2.elim
    | .trap, hp2, _ => exact hp2.elim

set_option maxHeartbeats 4000000 in
private theorem reserve_main (pb off g : Nat) (st : MapState) (count : Nat) :
    TripleO program reserveFn (MapMore.ReservePre pb off g st count)
      (fun o m vs r m' => MapMore.ReservePost pb off g st count m vs r m' ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs k ⟨⟨fresh, hvs, h⟩, hcl⟩
  subst hvs
  have hpb : pb < m.next := own_lt h.own fresh
  have acc : reserveFn.accepts [.ptr pb off 0, .int count] = true := by
    simp [Func.accepts, reserveFn, MemTy.admits, IntTy.holds]; omega
  let f := reserveFn
  have E0 := Env.enter (f := f) fresh acc
  have rd : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env f m [] (fun _ => False) [] [] mz' mm L' σ' →
      mm.Own pb ∧ ∀ o ty, mm.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty :=
    fun E' => ⟨E'.inv.keeps.owned pb hpb id h.own, fun o ty => E'.inv.keeps.read pb o 0 ty hpb id (by simp)⟩
  have Mlt : st.map.mask < 2 ^ 60 := h.locMaskLt
  have sg : st.size + st.growth ≤ st.map.mask := by
    have := full_empty_le st.map; have := h.count
    rcases h.storage with ⟨_, h1, -⟩ | ⟨_, h1, -⟩ <;> omega
  -- Block 0: `count <= size_ + growth_left_`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2)
    (v := .int ((st.size + st.growth : Nat) : Int)) E0 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 32) rfl (.head _) rfl (rd E).1 (by rw [(rd E).2]; exact h.size))
      (E.atInt (r := 0) (off := 40) rfl (.head _) rfl (rd E).1 (by rw [(rd E).2]; exact h.growth))
      (TbcHeap.Lowered.VecInt.add_eval (by omega) (by omega) (by omega))) (g_u64 (by omega))
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 3)
    (v := .int (if count ≤ st.size + st.growth then 1 else 0)) E1 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 1) rfl (.head _) rfl) (E.int (x := 2) rfl (.head _) rfl)
      (VecInt.le_eval hcl (by omega))) (by split <;> rfl)
  by_cases hle : count ≤ st.size + st.growth
  · -- Block 1: room already.
    have s3 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 4) (l := 1) rfl (E2.int (x := 3) rfl (.head _) rfl)
      (by rw [if_pos hle]; rfl)
    refine call_done (post := fun r m' => MapMore.ReservePost pb off g st count m [.ptr pb off 0, .int count] r m' ∧
      (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret none) acc
      (((R1.trans R2).step s3).step (g_retn rfl)) ⟨rfl, rfl⟩ fun gl => ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 1) (i := 0)
    have ld := Loads.of_all kF.all freshF nextF deadF
    exact ⟨⟨st, h.locKeep fresh ld gl, rfl, rfl, fun _ _ => Iff.rfl, hle, Or.inl ⟨hle, rfl, ld⟩⟩, fun _ _ _ e => by cases e⟩
  · have s3 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 4) (l := 2) rfl (E2.int (x := 3) rfl (.head _) rfl)
      (by rw [if_neg hle]; rfl)
    -- Block 2: `count > SIZE_MAX / 2`.
    obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 2) (i := 0) (x := 4)
      (v := .int count) E2 rfl rfl rfl (fun m' E => rvalue_use (E.var (x := 1) rfl (.head _) rfl)) (g_u64 hcl)
    obtain ⟨m5, R5, E5, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 2) (i := 2) (x := 5)
      (v := .int ((2 : Nat) : Int)) E4 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 2) rfl) rfl
    obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 2) (i := 4) (x := 6)
      (v := .int ((9223372036854775807 : Nat) : Int)) E5 rfl rfl rfl
      (fun m' E => rvalue_binop' (int_const 18446744073709551615) (E.int (x := 5) rfl (.head _) rfl) rfl)
      (g_u64 (by decide))
    obtain ⟨m7, R7, E7, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 2) (i := 6) (x := 7)
      (v := .int (if 9223372036854775807 < count then 1 else 0)) E6 rfl rfl rfl
      (fun m' E => rvalue_binop' (E.int (x := 6) rfl (.head _) rfl) (E.int (x := 4) rfl (.head _) rfl)
        (VecInt.lt_eval (by decide) hcl)) (by split <;> rfl)
    have R7' := (((((R1.trans R2).step s3).trans R4).trans R5).trans R6).trans R7
    by_cases hbig : 2 ^ 63 ≤ count
    · -- Block 3: `throw std::bad_array_new_length{}`.
      have s8 := g_br (P := program) (o := orc) (k := k) (b := 2) (i := 8) (l := 3) rfl (E7.int (x := 7) rfl (.head _) rfl)
        (by rw [if_pos (show 9223372036854775807 < count by omega)]; rfl)
      refine call_done (post := fun r m' => MapMore.ReservePost pb off g st count m [.ptr pb off 0, .int count] r m' ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted orc r))
        (r := .unwind "std::bad_array_new_length") acc
        (R7'.step s8 |>.step (step_throw' (e := "std::bad_array_new_length") rfl) |>.step (step_unwind_out' rfl))
        ⟨rfl, rfl⟩ fun gl => ?_
      obtain ⟨kF, freshF, deadF, nextF⟩ := E7.release (b := 3) (i := 0)
      have ld := Loads.of_all kF.all freshF nextF deadF
      refine ⟨⟨by omega, h.locKeep fresh ld gl, ld, Or.inl ⟨rfl, Or.inl hbig⟩⟩, fun hs => absurd hs ?_⟩
      rw [TbcDs.MapM.reserveCap_big hbig]; unfold ptrdiffMax; omega
    · -- Block 4: `capacity = Group::width - 1`, then the loop.
      have s8 := g_br (P := program) (o := orc) (k := k) (b := 2) (i := 8) (l := 4) rfl (E7.int (x := 7) rfl (.head _) rfl)
        (by rw [if_neg (show ¬ 9223372036854775807 < count by omega)]; rfl)
      obtain ⟨m9, s9, E9, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 4) (i := 0) (x := 8) E7 rfl rfl
      obtain ⟨m10, R10, E10, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 4) (i := 1) (x := 9)
        (v := .int ((1 : Nat) : Int)) E9 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 1) rfl) rfl
      obtain ⟨m11, R11, E11, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 4) (i := 3) (x := 10)
        (v := .int ((7 : Nat) : Int)) E10 rfl rfl rfl
        (fun m' E => rvalue_binop' (int_const 8) (E.int (x := 9) rfl (.head _) rfl)
          (VecInt.sub_eval (a := 8) (b := 1) (by decide) (by decide))) rfl
      obtain ⟨m12, s12, E12, -⟩ := g_assign (P := program) (o := orc) (k := k) (b := 4) (i := 5) (x := 8) (cs := [])
        (v := .int ((7 : Nat) : Int)) E11 rfl rfl rfl (rvalue_use (E11.var (x := 10) rfl (.head _) rfl)) rfl
      have E12' := E12.weaken (σR_of (pb := pb) (off := off) (count := count) (c := 7) rfl rfl rfl)
      have Lp := @rs_loop pb off count m (by omega) orc 61 0
      simp only [Nat.reducePow, Nat.reduceSub, Nat.zero_add] at Lp
      obtain ⟨m13, L13, mz13, k13, R13, E13⟩ := Lp _ m12 _ k trivial (Or.inl trivial) rfl E12'
      exact rs_tail orc fresh h (by omega) (by omega) acc
        (R7'.step s8 |>.step s9 |>.trans R10 |>.trans R11 |>.step s12 |>.step (g_goto rfl) |>.trans R13) E13


/-- The `Map` after a write of slot `i`'s entry, its key as it was and its value `v`: the model's
`replace`, every other byte below `m.next` as it was. -/
private theorem MapAt.replace {m m' : Mem} {pb off g hb i : Nat} {st : MapState} {k w v : Int} (h : MapAt m pb off g st)
    (fresh : m.Fresh) (hi : i < st.map.mask) (hf : (st.map.control i).isFull = true)
    (he : st.map.entries i = some (k, w)) (hv : IntOk v) (hst : Storage m pb off hb)
    (kp : Keeps m.next m m' (.ptr hb (st.map.mask + 9 + 8 * i) 0) 8)
    (rk : m'.read (.ptr hb (st.map.mask + 9 + 8 * i) 0) i32 = some (.int k))
    (rv : m'.read (.ptr hb (st.map.mask + 9 + 8 * i + 4) 0) i32 = some (.int v)) (gl : m'.globals = m.globals) :
    MapAt m' pb off g { st with map := st.map.replace i v } := by
  obtain ⟨h7, hgr, hp, hb', hbp, hbg, rc, re, sto⟩ := h.storage.resolve_left fun ⟨h0, _⟩ => by omega
  have e : hb' = hb := by have := hst.2; rw [rc] at this; cases this; rfl
  subst e
  have plt := own_lt h.own fresh
  have glt := own_lt h.global.2.1 fresh
  have hblt := own_lt sto.own fresh
  have rdo : ∀ b o ty, b < m.next → b ≠ hb' → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun b o ty lt ne => kp.read b o 0 ty lt fun _ _ _ e => by cases e; exact Or.inl ne
  have rdh : ∀ o ty, o + ty.width ≤ st.map.mask + 9 + 8 * i ∨ st.map.mask + 9 + 8 * i + 8 ≤ o →
      m'.read (.ptr hb' o 0) ty = m.read (.ptr hb' o 0) ty :=
    fun o ty d => kp.read hb' o 0 ty hblt fun _ _ _ e => by cases e; exact Or.inr d
  obtain ⟨gn, gown, gsz, gcells⟩ := h.global
  have np : pb ≠ hb' := Ne.symm hbp
  have ng : g ≠ hb' := Ne.symm hbg
  have ri := TbcDs.MapM.replace_inv h.inv h.probe i v
  refine ⟨kp.own pb plt h.own, by rw [(kp.root pb _ plt h.own.root).2.1]; exact h.fits, h.apart,
    ⟨by rw [gl]; exact gn, kp.own g glt gown, by rw [(kp.root g _ glt gown.root).2.1]; exact gsz,
      fun c hc => by rw [rdo g _ _ glt ng]; exact gcells c hc⟩,
    by rw [rdo pb _ _ plt np]; exact h.memory, h.memoryPtr, by rw [rdo pb _ _ plt np]; exact h.mask,
    by rw [rdo pb _ _ plt np]; exact h.size, by rw [rdo pb _ _ plt np]; exact h.growth, ri.1, ri.2,
    (TbcDs.MapM.replace_rep h.unique hi hf he v).2, h.bits, fun p hp k' v' hpe => ?_, h.count, h.noSentinel,
    Or.inr ⟨h7, hgr, hp, hb', hbp, hbg, by rw [rdo pb _ _ plt np]; exact rc, by rw [rdo pb _ _ plt np]; exact re,
      ⟨kp.own hb' hblt sto.own, by rw [kp.kind hb' hblt]; exact sto.heap,
        by rw [(kp.root hb' _ hblt sto.own.root).2.1]; exact sto.size,
        fun j (hj : j < st.map.mask + 8) => by rw [rdh _ _ (Or.inl (by rw [i8_w]; omega))]; exact sto.ctrl j hj,
        fun p hp k' v' hpe => ?_⟩⟩⟩
  · simp only [TbcDs.MapM.replace] at hpe
    by_cases e : p = i
    · subst e
      rw [ite_eq_left rfl, he] at hpe
      simp only [Option.map_some, Option.some.injEq, Prod.mk.injEq] at hpe
      obtain ⟨rfl, rfl⟩ := hpe
      exact ⟨(h.keys p hi k w he).1, hv⟩
    · rw [ite_eq_right e] at hpe
      exact h.keys p hp k' v' hpe
  · have hp' : p < st.map.mask := hp
    show m'.read (.ptr hb' (st.map.mask + 9 + 8 * p) 0) i32 = some (.int k') ∧
      m'.read (.ptr hb' (st.map.mask + 9 + 8 * p + 4) 0) i32 = some (.int v')
    simp only [TbcDs.MapM.replace] at hpe
    by_cases e : p = i
    · subst e
      rw [ite_eq_left rfl, he] at hpe
      simp only [Option.map_some, Option.some.injEq, Prod.mk.injEq] at hpe
      obtain ⟨rfl, rfl⟩ := hpe
      exact ⟨rk, rv⟩
    · rw [ite_eq_right e] at hpe
      have := sto.entries p hp' k' v' hpe
      rcases Nat.lt_or_gt_of_ne e with lt | gt
      · rw [rdh (st.map.mask + 9 + 8 * p) i32 (Or.inl (by rw [i32_w]; omega)),
          rdh (st.map.mask + 9 + 8 * p + 4) i32 (Or.inl (by rw [i32_w]; omega))]; exact this
      · rw [rdh (st.map.mask + 9 + 8 * p) i32 (Or.inr (by omega)),
          rdh (st.map.mask + 9 + 8 * p + 4) i32 (Or.inr (by omega))]; exact this

set_option maxHeartbeats 4000000 in
/-- `assign`, given what `add` does without room: `insert_gen` of `MapUpdate.lean`, but for the found key's
branch. -/
private theorem assign_gen (pb off g : Nat) (st : MapState) (k v : Int)
    (addG : st.growth = 0 → (∀ w, ¬ st.map.Holds k w) → ∀ kp vp, TripleO program addFn
      (fun m vs => AddPre pb off g st kp vp k v m vs ∧ st.growth = 0)
      (fun o m vs r m' => (AddPost pb off g st k v m vs r m' ∧ ∀ hb, r = .ret none → Storage m' pb off hb → m.next ≤ hb) ∧
        (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r))) :
    TripleO program assignFn (InsertAnyPre pb off g st k v)
      (fun o m vs r m' => MapMore.AssignPost pb off g st k v m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs kk ⟨⟨fresh, hvs, hm⟩, hk, hv⟩
  subst hvs
  have acc : assignFn.accepts [.ptr pb off 0, .int k, .int v] = true := by
    unfold IntOk at hk hv; simp [Func.accepts, assignFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call kk acc]
  change Fin program orc _ (fun r m' => MapMore.AssignPost pb off g st k v m _ r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted orc r))
  refine Fin.glob ?_
  show Fin program orc (St _ kk (F assignFn _ 0 0)) _
  generalize hvs : [Value.ptr pb off 0, .int k, .int v] = vs at *
  have S0 : FS assignFn [] (fun _ => False) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has assignFn _ _ 0 (.ptr pb off 0) := has_param (f := assignFn) (m := m) (vs := vs) (i := 0) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h1 : Has assignFn _ _ 1 (.int k) := has_param (f := assignFn) (m := m) (vs := vs) (i := 1) (ty := i32) rfl
    (by rw [← hvs]; rfl) (i32_adm hk)
  have h2 : Has assignFn _ _ 2 (.int v) := has_param (f := assignFn) (m := m) (vs := vs) (i := 2) (ty := i32) rfl
    (by rw [← hvs]; rfl) (i32_adm hv)
  have LE : Lw m.next (fun _ => False) m (m.allocLocals assignFn.locals vs).1 := Lw.of_low fun c lt => enter_low lt
  have gE : (m.allocLocals assignFn.locals vs).1.globals = m.globals := bits_globals_allocLocals _ _
  have plt := own_lt hm.own fresh
  -- `hash = hashOf(key)`, `index = locate(key, hash)`.
  obtain ⟨m1, st1, S1, -, sl3, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 3)
    (ty := u64) S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, kk2, R2, S2, h3, K2, L2, -⟩ := s_callv (P := program) (o := orc) (k := kk) (b := 0) (i := 1) (x := 3)
    S1 rfl (operands_cons (h1.tr K1 (by decide)).op operands_nil) ffind_hashOf (hashOf_correct k hk) ⟨S1.inv.fresh, rfl⟩
    ret_loads sl3 (adm64 (hashOf_lt k))
  refine R2.fin ?_
  obtain ⟨m3, st3, S3, -, sl4, K3, lo3⟩ := s_live_val (P := program) (o := orc) (k := kk2) (b := 0) (i := 2) (x := 4)
    (ty := u64) S2 rfl rfl
  refine Fin.step st3 ?_
  have LA := ((LE.trans (Lw.of_low lo1)).trans L2).trans (Lw.of_low lo3)
  have gl3 : m3.globals = m.globals := (step_glob st3).trans ((Reach.glob R2).trans ((step_glob st1).trans gE))
  have hm3 := hm.lw fresh LA id id (fun _ _ => id) gl3
  have KA := (K1.trans K2).trans K3
  obtain ⟨U, m4, kk4, ⟨r, rfl, hr⟩, R4, S4, h4, K4, -, -, L4⟩ :=
    s_callq (P := program) (o := orc) (k := kk2) (b := 0) (i := 3) (x := 4) (ty := u64)
    (Q := fun U => ∃ r : Int, U = .int r ∧ ((r = 2 ^ 64 - 1 ∧ ∀ w, ¬ st.map.Holds k w) ∨
      ∃ i : Nat, ∃ w, r = i ∧ i < st.map.mask ∧ (st.map.control i).isFull = true ∧ st.map.entries i = some (k, w))) S3 rfl
    (operands_cons (h0.tr KA (by decide)).op (operands_cons (h1.tr KA (by decide)).op (operands_cons (h3.tr K3 (by decide)).op operands_nil)))
    ffind_locate (locate_correct pb off g st k hk) ⟨S3.inv.fresh, rfl, hm3⟩
    (fun r m' hp => by
      cases r with
      | ret w => cases w with
        | some w => cases w with
          | int r =>
            obtain ⟨ld, -, res⟩ := hp
            refine ⟨_, rfl, ?_, ⟨r, rfl, res⟩, ld⟩
            have := hm.locMaskLt
            rcases res with ⟨e, -⟩ | ⟨i, w, e, hi, -⟩ <;> subst e <;> simp [MemTy.admits, IntTy.holds] <;> omega
          | _ => exact hp.elim
        | none => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) sl4
  refine R4.fin ?_
  have hrr : 0 ≤ r ∧ r < 2 ^ 64 := by
    have := hm.locMaskLt
    rcases hr with ⟨e, -⟩ | ⟨i, w, e, hi, -⟩ <;> subst e <;> omega
  obtain ⟨m5, st5, S5, -, sl5, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := kk4) (b := 0) (i := 4) (x := 5)
    (ty := .int ⟨1, false⟩) S4 rfl rfl
  refine Fin.step st5 ?_
  obtain ⟨m6, st6, S6, -, h5, K6, lo6⟩ := s_assign (P := program) (o := orc) (k := kk4) (b := 0) (i := 5) S5 rfl sl5
    (rvalue_binop' (h4.tr K5 (by decide)).int (int_const _) (ne64 hrr (by decide))) (by split <;> rfl)
  refine Fin.step st6 ?_
  refine Fin.step (s_branch (b := 0) (i := 6) rfl h5) ?_
  have LA := ((LA.trans L4).trans (Lw.of_low lo5)).trans (Lw.of_low lo6)
  have gl6 : m6.globals = m.globals := (step_glob st6).trans ((step_glob st5).trans ((Reach.glob R4).trans gl3))
  rcases hr with ⟨rfl, absent⟩ | ⟨i, w, rfl, hi, hfull, hent⟩
  · -- Not there: `add`.
    simp only [show ((2 : Int) ^ 64 - 1 = 18446744073709551615) from by decide, ↓reduceIte]
    have KB := ((KA.trans K4).trans K5).trans K6
    obtain ⟨c1, v1⟩ := (h1.tr KB (by decide)).val' (ty := i32) rfl 2 0
    obtain ⟨c2, v2⟩ := (h2.tr KB (by decide)).val' (ty := i32) rfl 2 0
    have l1 := S6.lt v1.loc.1
    have l2 := S6.lt v2.loc.1
    have hm6 := hm.lw fresh LA id id (fun _ _ => id) gl6
    have spb := LA pb plt id
    have glt := own_lt hm.global.2.1 fresh
    have hops : m6.operands (F assignFn _ 2 0) [.copy (.var 0), .copy (.var 3), .addr 1, .addr 2] =
        .ok (m6, [.ptr pb off 0, .int (hashOf k : Int), .ptr c1 0 0, .ptr c2 0 0]) :=
      operands_cons (h0.tr KB (by decide)).op (operands_cons (h3.tr (((K3.trans K4).trans K5).trans K6) (by decide)).op
        (operands_cons (op_addr v1.loc.1) (operands_cons (op_addr v2.loc.1) operands_nil)))
    have hpre : AddPre pb off g st (.ptr c1 0 0) (.ptr c2 0 0) k v m6 _ :=
      ⟨S6.inv.fresh, rfl, hm6, hk, hv, absent, v1.read, v2.read, v1.own.root.canRead 0, v2.own.root.canRead 0,
        fun q hq b o t e => by
          simp only [List.mem_cons, List.mem_nil_iff, or_false] at hq
          rcases hq with rfl | rfl <;> cases e <;>
            exact ⟨by omega, by omega, by (try dsimp only); omega, fun hb hs => by
              have := hm.storage_lt fresh (hs.same spb); omega⟩⟩
    rcases Nat.eq_zero_or_pos st.growth with hg0 | hroom'
    · -- No room: `add` grows, or throws `grow`'s exception, which leaves `insert` too.
      obtain ⟨n, out, mA, ⟨⟨hpost, hnew⟩, granted⟩, ha⟩ := call_rule_oracle (o := orc) (s := St m6 kk4 (F assignFn _ 2 0))
        (addG hg0 absent (.ptr c1 0 0) (.ptr c2 0 0)) rfl rfl rfl hops ffind_add ⟨hpre, hg0⟩
      cases out with
      | trap => exact hpost.elim
      | unwind e =>
        obtain ⟨-, he, -, ld⟩ := hpost
        have hs := ha.unwind_eq
        rw [unwindInto_out rfl] at hs
        obtain ⟨kF, freshF, deadF, nextF⟩ :=
          (S6.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next).release (fr := F assignFn _ 2 0) rfl
        have ldF : Loads m (mA.release (F assignFn _ 2 0)) := Loads.of_all kF.all freshF nextF deadF
        refine ⟨n, .unwind e, by rw [hs]; exact ⟨rfl, rfl⟩, ?_⟩
        rw [hs]
        intro gl
        exact ⟨⟨hg0, absent, he, hm.lw fresh (Lw.of_loads ldF (Nat.le_refl _)) id id (fun _ _ => id) (gl.trans gE), ldF⟩,
          granted⟩
      | ret rv =>
      cases rv with
      | some _ => exact hpost.elim
      | none =>
      obtain ⟨st', hmA, hmem, hsz, hhold, -, hgf⟩ := hpost
      obtain ⟨kA, eA⟩ := ha.ret_ex
      refine (Reach.trans ⟨n, eA⟩ (Reach.one (s_resume_none (b := 2) (i := 0) rfl))).fin ?_
      refine Fin.step (step_ret' (fr := F assignFn _ 2 1) rfl (operand_const 1)) ?_
      refine Fin.done (r := .ret (some (.int 1))) ⟨rfl, rfl⟩ fun gl => ?_
      have RL := fun c (lt : c < m.next) => release_low (m := mA) (fr := F assignFn _ 2 1) S6.inv.above lt
      have hmF : MapAt (mA.release (F assignFn _ 2 1)) pb off g st' :=
        hmA.same (Same.of_eq (RL pb plt)) (Same.of_eq (RL g glt))
          (fun hb hs => Same.of_eq (Mem.release_other _ _ fun hl => by
            have := hnew hb rfl hs; have := S6.inv.below hb hl; omega)) rfl
      exact ⟨⟨st', hmF, hmem, Or.inr ⟨rfl, absent, hsz, hhold, fun h => absurd h (by omega),
        fun h => S6.grow_release (hgf h) plt (fun hb hs => hm.storage_lt fresh hs) spb rfl, fun h => absurd h (by omega)⟩⟩,
        fun _ _ _ e => by cases e⟩
    obtain ⟨n, out, mA, hpost, ha⟩ := call_rule (o := orc) (s := St m6 kk4 (F assignFn _ 2 0))
      (add_room_grow pb off g st (.ptr c1 0 0) (.ptr c2 0 0) k v) rfl rfl rfl hops ffind_add ⟨hpre, hroom'⟩
    cases out with
    | trap => exact hpost.elim
    | unwind e => exact hpost.elim
    | ret rv =>
    cases rv with
    | some _ => exact hpost.elim
    | none =>
    obtain ⟨st', hmA, hmem, hsz, -, hhold, had, fr⟩ := hpost
    have hsto := fr.same
    obtain ⟨kA, eA⟩ := ha.ret_ex
    have S7 : FS assignFn [(.ptr pb off 0, 48)] (Storage m pb off) m mA _ :=
      ⟨(S6.inv.weaken (fun r hr => by cases hr) (fun _ h => h.elim)).call
        (fr.keeps.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b hb => hb.same spb) fr.dead fr.fresh fr.next,
        S6.dist, S6.len⟩
    refine (Reach.trans ⟨n, eA⟩ (Reach.one (s_resume_none (b := 2) (i := 0) rfl))).fin ?_
    refine Fin.step (step_ret' (fr := F assignFn _ 2 1) rfl (operand_const 1)) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S7.inv.release (fr := F assignFn _ 2 1) rfl
    refine Fin.done (r := .ret (some (.int 1))) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := mA) (fr := F assignFn _ 2 1) S7.inv.above lt
    have hmF : MapAt (mA.release (F assignFn _ 2 1)) pb off g st' :=
      hmA.same (Same.of_eq (RL pb plt)) (Same.of_eq (RL g glt))
        (fun hb hs => Same.of_eq (RL hb (hm.storage_lt fresh ((hsto hb hs).same spb)))) rfl
    exact ⟨⟨st', hmF, hmem, Or.inr ⟨rfl, absent, hsz, hhold, fun _ => ⟨kF, freshF, deadF, nextF,
      fun hb hs => (hsto hb (hs.same (Same.of_eq (RL pb plt)))).same spb⟩, fun h => absurd h (by omega), fun _ => had⟩⟩,
      fun _ _ _ e => by cases e⟩
  · -- There: `entriesMut()[index].value = value`, false.
    have hne : ((i : Nat) : Int) ≠ 18446744073709551615 := by have := hm.locMaskLt; omega
    simp only [hne, ↓reduceIte]
    obtain ⟨-, -, hpd, hb, hbp, hbg, rctl, rent, sto⟩ := hm.storage.resolve_left fun ⟨h0', _⟩ => by omega
    have hM60 : st.map.mask < 2 ^ 60 := hm.locMaskLt
    have hst : Storage m pb off hb := ⟨⟨_, hm.mask, by omega⟩, rctl⟩
    have hblt := own_lt sto.own fresh
    have re := sto.entries i hi k w hent
    have KB := ((KA.trans K4).trans K5).trans K6
    have S6w : FS assignFn [(.ptr hb (st.map.mask + 9 + 8 * i) 0, 8)] (fun _ => False) m m6 _ :=
      ⟨S6.inv.weaken (by simp) (fun _ h => h), S6.dist, S6.len⟩
    -- `value`, into local 6.
    obtain ⟨m7, st7, S7, -, sl6, K7, lo7⟩ := s_live_val (P := program) (o := orc) (k := kk4) (b := 1) (i := 0) (x := 6)
      (ty := i32) S6w rfl rfl
    refine Fin.step st7 ?_
    obtain ⟨m8, st8, S8, -, h6, K8, lo8⟩ := s_assign (P := program) (o := orc) (k := kk4) (b := 1) (i := 1) S7 rfl sl6
      (rvalue_use (h2.tr (KB.trans K7) (by decide)).op) (i32_adm hv)
    refine Fin.step st8 ?_
    -- `entriesMut()` into local 7, through local 8.
    obtain ⟨m9, st9, S9, -, ob7, K9, lo9⟩ := s_live_obj (P := program) (o := orc) (k := kk4) (b := 1) (i := 2) (x := 7)
      S8 rfl rfl
    refine Fin.step st9 ?_
    obtain ⟨m10, st10, S10, -, sl8, K10, lo10⟩ := s_live_val (P := program) (o := orc) (k := kk4) (b := 1) (i := 3) (x := 8)
      (ty := .ptr) S9 rfl rfl
    refine Fin.step st10 ?_
    have ob7 := ob7.tr K10 (by decide)
    obtain ⟨m11, st11, S11, -, h8, K11, lo11⟩ := s_assign (P := program) (o := orc) (k := kk4) (b := 1) (i := 4) S10 rfl sl8
      (rv_addr ob7.1) rfl
    refine Fin.step st11 ?_
    have ob7 := ob7.tr K11 (by decide)
    have c7 := (S11.lt ob7.1).1
    have LB := ((((LA.trans (Lw.of_low lo7)).trans (Lw.of_low lo8)).trans (Lw.of_low lo9)).trans (Lw.of_low lo10)).trans
      (Lw.of_low lo11)
    have KC := ((((KB.trans K7).trans K8).trans K9).trans K10).trans K11
    obtain ⟨m12, kk12, R12, S12, post12, ob7, K12, -, -, L12⟩ := s_call_obj (P := program) (o := orc) (k := kk4) (b := 1)
      (i := 5) S11 rfl (operands_cons h8.op (operands_cons (h0.tr KC (by decide)).op operands_nil)) ffind_entriesMut
      (entriesMut_correct (.ptr _ 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
      ⟨S11.inv.fresh, rfl, Mem.Root.canWrite ob7.2.2.1.root 0,
        fun _ _ _ e => by cases e; have := ob7.2.2.2; omega, ((LB pb plt id).1 hm.own).1,
        by rw [((LB pb plt id).1 hm.own).2]; exact hm.fits, by rw [(LB pb plt id).2.1]; exact rent,
        by rw [(LB pb plt id).2.1]; exact hm.mask, by show st.map.mask < 2 ^ 64; omega,
        Or.inr ⟨hb, _, rfl, ((LB hb hblt id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
      ob7 view_post
    refine R12.fin ?_
    have sp7 : Sp m12 _ (.ptr hb (st.map.mask + 9) 0) st.map.mask := ⟨post12.1, post12.2.1⟩
    have LB := LB.trans L12
    -- `[index]`, the entry, into local 9.
    obtain ⟨m13, st13, S13, -, sl9, K13, lo13⟩ := s_live_val (P := program) (o := orc) (k := kk12) (b := 1) (i := 6) (x := 9)
      (ty := .ptr) S12 rfl rfl
    refine Fin.step st13 ?_
    have LB := LB.trans (Lw.of_low lo13)
    have KD := ((((((K5.trans K6).trans K7).trans K8).trans K9).trans K10).trans K11).trans (K12.trans K13)
    obtain ⟨U, m14, kk14, rfl, R14, S14, h9, K14, -, -, L14⟩ :=
      s_callq (P := program) (o := orc) (k := kk12) (b := 1) (i := 7) (x := 9) (ty := .ptr)
      (Q := fun U => U = .ptr hb (st.map.mask + 9 + 8 * i) 0) S13 rfl
      (operands_cons (h8.tr (K12.trans K13) (by decide)).op (operands_cons (h4.tr KD (by decide)).op operands_nil))
      ffind_indexEntry (indexEntry_correct (.ptr _ 0 0) hb (st.map.mask + 9) 0 st.map.mask i)
      ⟨S13.inv.fresh, rfl, by omega, (ob7.tr K13 (by decide)).2.2.1.root.canRead 0, (sp7.tr K13 (by decide) ob7.1).1,
        (sp7.tr K13 (by decide) ob7.1).2, ((LB hb hblt id).1 sto.own).1.1,
        by rw [((LB hb hblt id).1 sto.own).2, sto.size]; omega⟩
      (fun r m' hp => by
        cases r with
        | ret w => cases w with
          | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨_, rfl, rfl, rfl, ld⟩
          | none => exact hp.elim
        | trap => exact absurd hp.1 (by omega)
        | unwind _ => exact hp.elim) sl9
    refine R14.fin ?_
    have LB := LB.trans L14
    -- `.value = value`, into the storage.
    have ohb := (LB hb hblt id).1 sto.own
    obtain ⟨m15, st15, S15, -, rd15, dis15, -, -, K15, oth15⟩ := s_store_rs (P := program) (o := orc) (k := kk14) (b := 1)
      (i := 8) (r := 9) (pb := hb) (po := st.map.mask + 9 + 8 * i) (off := 4) (n := 8) S14 rfl h9 rfl ohb.1 hblt
      (by rw [ohb.2, sto.size, i32_w]; omega) (List.mem_singleton_self _) (by rw [i32_w]; omega)
      (rvalue_use (h6.tr ((((((K9.trans K10).trans K11).trans K12).trans K13).trans K14)) (by decide)).op) (i32_adm hv)
    refine Fin.step st15 ?_
    obtain ⟨m16, st16, S16, -, lo16, -⟩ := s_dead' (P := program) (o := orc) (k := kk14) (b := 1) (i := 9) (x := 7) S15 rfl
      (ob7.tr ((K13.trans K14).trans K15) (by decide)).1
    refine Fin.step st16 ?_
    refine Fin.step (step_ret' (fr := F assignFn _ 1 10) rfl (operand_const 0)) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S16.inv.release (fr := F assignFn _ 1 10) rfl
    refine Fin.done (r := .ret (some (.int 0))) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := m16) (fr := F assignFn _ 1 10) S16.inv.above lt
    have kp := kF.single
    have rk := (read_of_block_eq (RL hb hblt) _ _ i32).trans ((read_of_block_eq (lo16 hb hblt) _ _ i32).trans
      ((dis15 (st.map.mask + 9 + 8 * i) i32 (Or.inl (by rw [i32_w]; omega))).trans ((LB hb hblt id).2.1 _ _ i32)))
    have rv := (read_of_block_eq (RL hb hblt) _ _ i32).trans ((read_of_block_eq (lo16 hb hblt) _ _ i32).trans rd15)
    exact ⟨⟨_, MapAt.replace hm fresh hi hfull hent hv hst kp (rk.trans re.1) rv (gl.trans gE), rfl,
      Or.inl ⟨rfl, i, w, hb, hi, hfull, hent, hst, rfl,
        ⟨kp, Mem.Root.canWrite (kp.own hb hblt sto.own).root _, freshF, nextF, deadF⟩⟩⟩, fun _ _ _ e => by cases e⟩



/-! ## `std::exchange` of the `Map`'s fields -/

/-- What `std::__exchange(obj, value)` needs: `obj`, a cell of type `fty` in a block reached only through
its root, holding `v`, and the new value's place, in another block reached only through its root, whose
cell of type `ty` holds `w`. -/
def XPre (fty ty : MemTy) (ob oo qb qo : Nat) (v w : Value) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr ob oo 0, .ptr qb qo 0] ∧ m.Own ob ∧ oo + 8 ≤ (m.blocks ob).size ∧
    m.read (.ptr ob oo 0) fty = some v ∧ fty.admits v = true ∧ m.Own qb ∧ qb ≠ ob ∧ m.read (.ptr qb qo 0) ty = some w

/-- It returns `v`, `obj` holds `w'`, and it writes only `obj`'s 8 bytes. -/
def XPost (fty : MemTy) (ob oo : Nat) (v w' : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some r), m' => r = v ∧ m'.read (.ptr ob oo 0) fty = some w' ∧ Writes m m' (.ptr ob oo 0) 8
  | _, _ => False

theorem xpost_ret {fty : MemTy} {ob oo : Nat} {v w' : Value} {m m' : Mem} {vs : List Value} {r : Outcome}
    (h : XPost fty ob oo v w' m vs r m') : r = .ret (some v) ∧ m'.read (.ptr ob oo 0) fty = some w' ∧
      Writes m m' (.ptr ob oo 0) 8 := by
  rcases r with ((_ | r) | _ | _) <;> try exact h.elim
  obtain ⟨rfl, a, b⟩ := h
  exact ⟨rfl, a, b⟩


/-- `std::__exchange(obj, value)` of a pointer, from another's place. -/
theorem xchgP_correct (ob oo qb qo : Nat) (v w : Value) (aw : MemTy.ptr.admits w = true) :
    Triple program __exchangeFn (XPre .ptr .ptr ob oo qb qo v w) (XPost .ptr ob oo v w) := by
  intro orc m vs k ⟨fresh, hvs, owo, fo, rvo, av, owq, nq, rwq⟩
  subst hvs
  have olt : ob < m.next := own_lt owo fresh
  have qlt : qb < m.next := own_lt owq fresh
  have acc : __exchangeFn.accepts [.ptr ob oo 0, .ptr qb qo 0] = true := by
    simp [Func.accepts, __exchangeFn, MemTy.admits]
  let f := __exchangeFn
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) (v := v) E0 rfl
    rfl rfl (fun m' E => rvalue_use (E.at (r := 0) (off := 0) rfl (.head _) rfl (E.inv.keeps.owned ob olt id owo)
      (by rw [E.inv.keeps.read ob _ 0 _ olt id (by simp), Nat.add_zero]; exact rvo))) av
  have rq : m1.read (.ptr qb qo 0) .ptr = some w := by rw [E1.inv.keeps.read qb _ 0 _ qlt id (by simp)]; exact rwq
  have oq1 := E1.inv.keeps.owned qb qlt id owq

  have E1w := E1.widen (rs' := [(.ptr ob oo 0, 8)]) (own' := fun _ => False) (by simp) (by simp)
  obtain ⟨m2, s2, E2, -, -, -, rd2, -, -, -⟩ := g_store_out (P := program) (o := orc) (k := k) (b := 0) (i := 2)
    (q := .ptr ob oo 0) (n := 8) (pb := ob) (po := oo) (off := 0) (ty := .ptr) E1w rfl rfl (.head _) rfl
    (E1.inv.keeps.owned ob olt id owo) olt
    (by rw [(E1.inv.keeps.root ob _ olt id owo.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use (E1w.at (r := 1) (off := 0) rfl (.head _) rfl oq1 (by rw [Nat.add_zero]; exact rq))) aw (.head _)
    (fun qb' qo' qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have R := R1.step s2 |>.step (g_ret rfl (E2.var (x := 2) rfl (.head _) rfl))
  rw [enter_call k acc]
  refine R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 0) (i := 3)
  refine ⟨rfl, by rw [read_of_block_eq (E2.relLow olt 0 3), ← Nat.add_zero oo]; exact rd2, kF.single, ?_, freshF, nextF,
    deadF⟩
  exact TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned ob olt id owo).root oo

/-- `std::__exchange(obj, value)` of a pointer, with null. -/
theorem xchgN_correct (ob oo qb qo : Nat) (v w : Value)  :
    Triple program __exchangeFn_2 (XPre .ptr .ptr ob oo qb qo v w) (XPost .ptr ob oo v .null) := by
  intro orc m vs k ⟨fresh, hvs, owo, fo, rvo, av, owq, nq, rwq⟩
  subst hvs
  have olt : ob < m.next := own_lt owo fresh
  have qlt : qb < m.next := own_lt owq fresh
  have acc : __exchangeFn_2.accepts [.ptr ob oo 0, .ptr qb qo 0] = true := by
    simp [Func.accepts, __exchangeFn_2, MemTy.admits]
  let f := __exchangeFn_2
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) (v := v) E0 rfl
    rfl rfl (fun m' E => rvalue_use (E.at (r := 0) (off := 0) rfl (.head _) rfl (E.inv.keeps.owned ob olt id owo)
      (by rw [E.inv.keeps.read ob _ 0 _ olt id (by simp), Nat.add_zero]; exact rvo))) av
  have rq : m1.read (.ptr qb qo 0) .ptr = some w := by rw [E1.inv.keeps.read qb _ 0 _ qlt id (by simp)]; exact rwq
  have oq1 := E1.inv.keeps.owned qb qlt id owq

  have E1w := E1.widen (rs' := [(.ptr ob oo 0, 8)]) (own' := fun _ => False) (by simp) (by simp)
  obtain ⟨m2, s2, E2, -, -, -, rd2, -, -, -⟩ := g_store_out (P := program) (o := orc) (k := k) (b := 0) (i := 2)
    (q := .ptr ob oo 0) (n := 8) (pb := ob) (po := oo) (off := 0) (ty := .ptr) E1w rfl rfl (.head _) rfl
    (E1.inv.keeps.owned ob olt id owo) olt
    (by rw [(E1.inv.keeps.root ob _ olt id owo.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use operand_null) rfl (.head _)
    (fun qb' qo' qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have R := R1.step s2 |>.step (g_ret rfl (E2.var (x := 2) rfl (.head _) rfl))
  rw [enter_call k acc]
  refine R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 0) (i := 3)
  refine ⟨rfl, by rw [read_of_block_eq (E2.relLow olt 0 3), ← Nat.add_zero oo]; exact rd2, kF.single, ?_, freshF, nextF,
    deadF⟩
  exact TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned ob olt id owo).root oo

/-- `std::__exchange(obj, value)` of a `std::size_t`, from an `int` 0. -/
theorem xchgZ_correct (ob oo qb qo : Nat) (v w : Value) (hw : w = .int 0) :
    Triple program __exchangeFn_3 (XPre u64 i32 ob oo qb qo v w) (XPost u64 ob oo v (.int 0)) := by
  intro orc m vs k ⟨fresh, hvs, owo, fo, rvo, av, owq, nq, rwq⟩
  subst hvs
  have olt : ob < m.next := own_lt owo fresh
  have qlt : qb < m.next := own_lt owq fresh
  have acc : __exchangeFn_3.accepts [.ptr ob oo 0, .ptr qb qo 0] = true := by
    simp [Func.accepts, __exchangeFn_3, MemTy.admits]
  let f := __exchangeFn_3
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) (v := v) E0 rfl
    rfl rfl (fun m' E => rvalue_use (E.at (r := 0) (off := 0) rfl (.head _) rfl (E.inv.keeps.owned ob olt id owo)
      (by rw [E.inv.keeps.read ob _ 0 _ olt id (by simp), Nat.add_zero]; exact rvo))) av
  have rq : m1.read (.ptr qb qo 0) i32 = some w := by rw [E1.inv.keeps.read qb _ 0 _ qlt id (by simp)]; exact rwq
  have oq1 := E1.inv.keeps.owned qb qlt id owq
  obtain ⟨m1', R1', E1', -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 3)
    (v := .int 0) E1 rfl rfl rfl
    (fun m' E => rvalue_cast_eq (E.atInt (r := 1) (off := 0) rfl (.head _) rfl (E.inv.keeps.owned qb qlt id owq)
      (by rw [E.inv.keeps.read qb _ 0 _ qlt id (by simp), Nat.add_zero, rwq, hw])) rfl) rfl
  have E1w := E1'.widen (rs' := [(.ptr ob oo 0, 8)]) (own' := fun _ => False) (by simp) (by simp)
  obtain ⟨m2, s2, E2, -, -, -, rd2, -, -, -⟩ := g_store_out (P := program) (o := orc) (k := k) (b := 0) (i := 4)
    (q := .ptr ob oo 0) (n := 8) (pb := ob) (po := oo) (off := 0) (ty := u64) E1w rfl rfl (.head _) rfl
    (E1'.inv.keeps.owned ob olt id owo) olt
    (by rw [(E1'.inv.keeps.root ob _ olt id owo.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use (E1w.var (x := 3) rfl (.head _) rfl)) rfl (.head _)
    (fun qb' qo' qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have R := (R1.trans R1').step s2 |>.step (g_ret rfl (E2.var (x := 2) rfl (.head _) rfl))
  rw [enter_call k acc]
  refine R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 0) (i := 5)
  refine ⟨rfl, by rw [read_of_block_eq (E2.relLow olt 0 5), ← Nat.add_zero oo]; exact rd2, kF.single, ?_, freshF, nextF,
    deadF⟩
  exact TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned ob olt id owo).root oo

/-- `std::exchange(obj, value)`, through `std::__exchange`. -/
theorem xchgWP_correct (ob oo qb qo : Nat) (v w : Value) (aw : MemTy.ptr.admits w = true) :
    Triple program exchangeFn (XPre .ptr .ptr ob oo qb qo v w) (XPost .ptr ob oo v w) := by
  intro orc m vs k ⟨fresh, hvs, owo, fo, rvo, av, owq, nq, rwq⟩
  subst hvs
  have olt : ob < m.next := own_lt owo fresh
  have qlt : qb < m.next := own_lt owq fresh
  have acc : exchangeFn.accepts [.ptr ob oo 0, .ptr qb qo 0] = true := by
    simp [Func.accepts, exchangeFn, MemTy.admits]
  let f := exchangeFn
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  have K1 := E1.inv.keeps
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 2)) rfl (g_ops2 (E1.var (x := 0) rfl (.head _) rfl) (E1.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (xchgP_correct ob oo qb qo v w aw)
    ⟨E1.inv.fresh, rfl, K1.owned ob olt id owo, by rw [(K1.root ob _ olt id owo.root).2.1]; exact fo,
      by rw [K1.read ob _ 0 _ olt id (by simp)]; exact rvo, av, K1.owned qb qlt id owq, nq,
      by rw [K1.read qb _ 0 _ qlt id (by simp)]; exact rwq⟩
  obtain ⟨rfl, rd2, W2⟩ := xpost_ret hp2
  have E1w := E1.widen (rs' := [(.ptr ob oo 0, 8)]) (own' := fun _ => False) (by simp) (by simp)
  have E2' := E1w.keeps W2.keeps W2.fresh W2.dead W2.next (Or.inr ⟨8, .head _, Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (E1w.below hl).1; omega)
  have E2 := E2'.track (z := ob) (fun hm => by have := E2'.inv.above ob (List.mem_append_right _ hm); omega)
    (by have := E2'.inv.next; omega)
  obtain ⟨k3, m3, R3, E3, -⟩ := g_backv E2 rfl ha2 (x := 2) rfl rfl av
  have R := ((Reach.one s1).trans R3).step (g_ret rfl (E3.var (x := 2) rfl (.head _) rfl))
  rw [enter_call k acc]
  refine R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E3.release (b := 0) (i := 2)
  refine ⟨rfl, by rw [read_of_block_eq (E3.relLow olt 0 2), read_of_block_eq (E3.frz ob (by simp))]; exact rd2,
    kF.single, ?_, freshF, nextF, deadF⟩
  exact TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned ob olt id owo).root oo

/-- `std::exchange(obj, value)`, through `std::__exchange`. -/
theorem xchgWN_correct (ob oo qb qo : Nat) (v w : Value)  :
    Triple program exchangeFn_2 (XPre .ptr .ptr ob oo qb qo v w) (XPost .ptr ob oo v .null) := by
  intro orc m vs k ⟨fresh, hvs, owo, fo, rvo, av, owq, nq, rwq⟩
  subst hvs
  have olt : ob < m.next := own_lt owo fresh
  have qlt : qb < m.next := own_lt owq fresh
  have acc : exchangeFn_2.accepts [.ptr ob oo 0, .ptr qb qo 0] = true := by
    simp [Func.accepts, exchangeFn_2, MemTy.admits]
  let f := exchangeFn_2
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  have K1 := E1.inv.keeps
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 2)) rfl (g_ops2 (E1.var (x := 0) rfl (.head _) rfl) (E1.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (xchgN_correct ob oo qb qo v w )
    ⟨E1.inv.fresh, rfl, K1.owned ob olt id owo, by rw [(K1.root ob _ olt id owo.root).2.1]; exact fo,
      by rw [K1.read ob _ 0 _ olt id (by simp)]; exact rvo, av, K1.owned qb qlt id owq, nq,
      by rw [K1.read qb _ 0 _ qlt id (by simp)]; exact rwq⟩
  obtain ⟨rfl, rd2, W2⟩ := xpost_ret hp2
  have E1w := E1.widen (rs' := [(.ptr ob oo 0, 8)]) (own' := fun _ => False) (by simp) (by simp)
  have E2' := E1w.keeps W2.keeps W2.fresh W2.dead W2.next (Or.inr ⟨8, .head _, Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (E1w.below hl).1; omega)
  have E2 := E2'.track (z := ob) (fun hm => by have := E2'.inv.above ob (List.mem_append_right _ hm); omega)
    (by have := E2'.inv.next; omega)
  obtain ⟨k3, m3, R3, E3, -⟩ := g_backv E2 rfl ha2 (x := 2) rfl rfl av
  have R := ((Reach.one s1).trans R3).step (g_ret rfl (E3.var (x := 2) rfl (.head _) rfl))
  rw [enter_call k acc]
  refine R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E3.release (b := 0) (i := 2)
  refine ⟨rfl, by rw [read_of_block_eq (E3.relLow olt 0 2), read_of_block_eq (E3.frz ob (by simp))]; exact rd2,
    kF.single, ?_, freshF, nextF, deadF⟩
  exact TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned ob olt id owo).root oo

/-- `std::exchange(obj, value)`, through `std::__exchange`. -/
theorem xchgWZ_correct (ob oo qb qo : Nat) (v w : Value) (hw : w = .int 0) :
    Triple program exchangeFn_3 (XPre u64 i32 ob oo qb qo v w) (XPost u64 ob oo v (.int 0)) := by
  intro orc m vs k ⟨fresh, hvs, owo, fo, rvo, av, owq, nq, rwq⟩
  subst hvs
  have olt : ob < m.next := own_lt owo fresh
  have qlt : qb < m.next := own_lt owq fresh
  have acc : exchangeFn_3.accepts [.ptr ob oo 0, .ptr qb qo 0] = true := by
    simp [Func.accepts, exchangeFn_3, MemTy.admits]
  let f := exchangeFn_3
  have E0 := Env.enter (f := f) fresh acc
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  have K1 := E1.inv.keeps
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 2)) rfl (g_ops2 (E1.var (x := 0) rfl (.head _) rfl) (E1.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (xchgZ_correct ob oo qb qo v w hw)
    ⟨E1.inv.fresh, rfl, K1.owned ob olt id owo, by rw [(K1.root ob _ olt id owo.root).2.1]; exact fo,
      by rw [K1.read ob _ 0 _ olt id (by simp)]; exact rvo, av, K1.owned qb qlt id owq, nq,
      by rw [K1.read qb _ 0 _ qlt id (by simp)]; exact rwq⟩
  obtain ⟨rfl, rd2, W2⟩ := xpost_ret hp2
  have E1w := E1.widen (rs' := [(.ptr ob oo 0, 8)]) (own' := fun _ => False) (by simp) (by simp)
  have E2' := E1w.keeps W2.keeps W2.fresh W2.dead W2.next (Or.inr ⟨8, .head _, Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (E1w.below hl).1; omega)
  have E2 := E2'.track (z := ob) (fun hm => by have := E2'.inv.above ob (List.mem_append_right _ hm); omega)
    (by have := E2'.inv.next; omega)
  obtain ⟨k3, m3, R3, E3, -⟩ := g_backv E2 rfl ha2 (x := 2) rfl rfl av
  have R := ((Reach.one s1).trans R3).step (g_ret rfl (E3.var (x := 2) rfl (.head _) rfl))
  rw [enter_call k acc]
  refine R.done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E3.release (b := 0) (i := 2)
  refine ⟨rfl, by rw [read_of_block_eq (E3.relLow olt 0 2), read_of_block_eq (E3.frz ob (by simp))]; exact rd2,
    kF.single, ?_, freshF, nextF, deadF⟩
  exact TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned ob olt id owo).root oo




/-- A frame whose blocks of `Z` are as they are now. -/
theorem Env.refresh {f : Func} {m0 mz m : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) : Env f m0 rs own H Z m m L σ :=
  ⟨E.inv, E.nodup, E.apart, E.zap, E.zlt, fun _ _ => rfl, E.len, E.loc⟩

/-- What one field's exchange leaves, from `S` to `M`: `this`'s field `+k` holds `old`, `other`'s `new`, and
the two blocks are as they were elsewhere. -/
private structure Ph (S M : Mem) (pb off ob ooff k : Nat) (fty : MemTy) (old new : Value) : Prop where
  rp : ∀ o ty, o + ty.width ≤ off + k ∨ off + k + 8 ≤ o → M.read (.ptr pb o 0) ty = S.read (.ptr pb o 0) ty
  cp : M.read (.ptr pb (off + k) 0) fty = some old
  op : M.Own pb
  zp : (M.blocks pb).size = (S.blocks pb).size
  ro : ∀ o ty, o + ty.width ≤ ooff + k ∨ ooff + k + 8 ≤ o → M.read (.ptr ob o 0) ty = S.read (.ptr ob o 0) ty
  co : M.read (.ptr ob (ooff + k) 0) fty = some new
  oo : M.Own ob
  zo : (M.blocks ob).size = (S.blocks ob).size


set_option maxHeartbeats 4000000 in
/-- The move constructor's return: what the fields read gives the two `Map`s. -/
private theorem mv_fin {m m5 mz : Mem} {L : List Nat} {σ : Nat → Option Cells} {Z : List Nat}
    {pb off ob ooff g : Nat} {st : MapState} {cP eP : Value}
    (fresh : m.Fresh) (h : MapAt m ob ooff g st) (fitp : off + 48 ≤ (m.blocks pb).size) (pg : pb ≠ g) (pob : pb ≠ ob)
    (phb : ∀ hb, Storage m ob ooff hb → pb ≠ hb) (plt : pb < m.next) (olt : ob < m.next) (glt : g < m.next)
    (hgo : g ≠ ob) (ofit : ooff + 48 ≤ (m.blocks ob).size)
    (r8 : m.read (.ptr ob (ooff + 8) 0) .ptr = some cP) (r16 : m.read (.ptr ob (ooff + 16) 0) .ptr = some eP)
    (E5 : Env MapFn_2 m [(.ptr pb off 0, 48), (.ptr ob (ooff + 8) 0, 8), (.ptr ob (ooff + 16) 0, 8),
      (.ptr ob (ooff + 24) 0, 8), (.ptr ob (ooff + 32) 0, 8), (.ptr ob (ooff + 40) 0, 8)] (fun _ => False) [] Z mz m5 L σ)
    (gl : m5.globals = m.globals)
    (PB5 : m5.Own pb ∧ (m5.blocks pb).size = (m.blocks pb).size)
    (OB5 : m5.Own ob ∧ (m5.blocks ob).size = (m.blocks ob).size)
    (t0 : m5.read (.ptr pb off 0) .ptr = some st.memory) (t8 : m5.read (.ptr pb (off + 8) 0) .ptr = some cP)
    (t16 : m5.read (.ptr pb (off + 16) 0) .ptr = some eP)
    (t24 : m5.read (.ptr pb (off + 24) 0) u64 = some (.int (st.map.mask : Nat)))
    (t32 : m5.read (.ptr pb (off + 32) 0) u64 = some (.int (st.size : Nat)))
    (t40 : m5.read (.ptr pb (off + 40) 0) u64 = some (.int (st.growth : Nat)))
    (o0 : m5.read (.ptr ob ooff 0) .ptr = some st.memory) (o8 : m5.read (.ptr ob (ooff + 8) 0) .ptr = some (.ptr g 0 0))
    (o16 : m5.read (.ptr ob (ooff + 16) 0) .ptr = some .null) (o24 : m5.read (.ptr ob (ooff + 24) 0) u64 = some (.int 0))
    (o32 : m5.read (.ptr ob (ooff + 32) 0) u64 = some (.int 0)) (o40 : m5.read (.ptr ob (ooff + 40) 0) u64 = some (.int 0)) :
    MapMore.MoveCtorPost pb off ob ooff g st m [.ptr pb off 0, .ptr ob ooff 0] (.ret none)
      (m5.release (F MapFn_2 L 0 43)) := by
  obtain ⟨kF, freshF, deadF, nextF⟩ := E5.release (b := 0) (i := 43)
  have bF : ∀ b, b < m.next → (m5.release (F MapFn_2 L 0 43)).blocks b = m5.blocks b := fun b lt => E5.relLow lt 0 43
  have rB := fun b (lt : b < m.next) o ty => read_of_block_eq (bF b lt) o 0 ty
  have apg : ∀ r ∈ [(Value.ptr pb off 0, 48), (.ptr ob (ooff + 8) 0, 8), (.ptr ob (ooff + 16) 0, 8),
      (.ptr ob (ooff + 24) 0, 8), (.ptr ob (ooff + 32) 0, 8), (.ptr ob (ooff + 40) 0, 8)], Apart r.1 g :=
    fun r hr pb' po pt e => by
      simp at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl <;> cases e
      · exact Ne.symm pg
      all_goals exact hgo
  -- Every other block below `m.next`: as it was.
  have far : ∀ b o ty, b < m.next → b ≠ pb → b ≠ ob →
      (m5.release (F MapFn_2 L 0 43)).read (.ptr b o 0) ty = m.read (.ptr b o 0) ty := fun b o ty lt n1 n2 =>
    kF.read b o 0 ty lt id fun r hr pb' po pt e => by
      simp at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl <;> cases e
      · exact Or.inl n1
      all_goals exact Or.inl n2
  have GLF : GlobalAt empty_groupGlobal (m5.release (F MapFn_2 L 0 43)) g := life_globalAt_keeps kF gl glt id apg h.global
  have stoF : ∀ hb (s : TbcDs.MapM Int Int), StorageAt m hb s → hb ≠ pb → hb ≠ ob →
      StorageAt (m5.release (F MapFn_2 L 0 43)) hb s := fun hb s S n1 n2 => by
    have hlt := own_lt S.own fresh
    exact ⟨kF.owned hb hlt id S.own, by rw [kF.kind hb hlt]; exact S.heap,
      by rw [(kF.root hb _ hlt id S.own.root).2.1]; exact S.size,
      fun i hi => by rw [far hb _ _ hlt n1 n2]; exact S.ctrl i hi,
      fun i hi k' v' he => by rw [far hb _ _ hlt n1 n2, far hb _ _ hlt n1 n2]; exact S.entries i hi k' v' he⟩
  obtain ⟨einv, eprobe, euniq, ecount⟩ := emptyState_inv st.memory
  refine ⟨⟨Mem.Own.of_block_eq (bF pb plt) PB5.1, by rw [bF pb plt, PB5.2]; exact fitp, pg, GLF,
      by rw [rB pb plt]; exact t0, h.memoryPtr, by rw [rB pb plt]; exact t24, by rw [rB pb plt]; exact t32,
      by rw [rB pb plt]; exact t40, h.inv, h.probe, h.unique, h.bits, h.keys, h.count, h.noSentinel, ?_⟩,
    ⟨Mem.Own.of_block_eq (bF ob olt) OB5.1, by rw [bF ob olt, OB5.2]; exact ofit, h.apart, GLF,
      by rw [rB ob olt]; exact o0, h.memoryPtr, by rw [rB ob olt]; exact o24, by rw [rB ob olt]; exact o32,
      by rw [rB ob olt]; exact o40, einv, eprobe, euniq, life_emptyGroup_bits st.memory,
      fun i hi => absurd hi (Nat.not_lt_zero _), ecount, fun i hi => absurd hi (Nat.not_lt_zero _),
      Or.inl ⟨rfl, rfl, by rw [rB ob olt]; exact o8, by rw [rB ob olt]; exact o16,
        fun i hi => by rw [Nat.zero_add]; exact GLF.emptyGroup i hi, fun _ => rfl⟩⟩,
    kF.weaken' (fun r hr => by
      simp at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl
      · exact Or.inl ⟨_, .head _, Within.refl _ _⟩
      all_goals exact Or.inl ⟨_, .tail _ (.head _), fun _ _ _ e => by cases e; exact ⟨ooff, 0, rfl, by omega, by omega⟩⟩)
      fun _ h => h,
    fun hb => ⟨fun ⟨⟨M, rM, pM⟩, r8'⟩ => ?_, fun ⟨⟨M, rM, pM⟩, r8'⟩ => ?_⟩, freshF, deadF, nextF⟩
  · rcases h.storage with ⟨h0, h1, r8', r16', ctl, ent⟩ | ⟨h7, hg, hp, hb, n1, n2, r8', r16', sto⟩
    · rw [r8'] at r8; cases r8
      rw [r16'] at r16; cases r16
      exact Or.inl ⟨h0, h1, by rw [rB pb plt]; exact t8, by rw [rB pb plt]; exact t16,
        fun i hi => by rw [far g _ _ glt (Ne.symm pg) hgo]; exact ctl i hi, ent⟩
    · rw [r8'] at r8; cases r8
      rw [r16'] at r16; cases r16
      have hpb : hb ≠ pb := fun e => phb hb ⟨⟨st.map.mask, h.mask, by omega⟩, r8'⟩ e.symm
      exact Or.inr ⟨h7, hg, hp, hb, hpb, n2, by rw [rB pb plt]; exact t8, by rw [rB pb plt]; exact t16,
        stoF hb st.map sto hpb n1⟩
  · rw [rB pb plt, t24] at rM
    rw [rB pb plt, t8] at r8'
    exact ⟨⟨M, by rw [h.mask]; exact rM, pM⟩, by rw [r8]; exact r8'⟩
  · rw [h.mask] at rM
    rw [r8] at r8'
    exact ⟨⟨M, by rw [rB pb plt, t24]; exact rM, pM⟩, by rw [rB pb plt, t8]; exact r8'⟩

set_option maxHeartbeats 16000000 in
private theorem moveCtor_main (pb off ob ooff g : Nat) (st : MapState) :
    Triple program MapFn_2 (MapMore.MoveCtorPre pb off ob ooff g st) (MapMore.MoveCtorPost pb off ob ooff g st) := by
  intro orc m vs k ⟨fresh, hvs, owp, fitp, pg, pob, phb, h⟩
  subst hvs
  have plt : pb < m.next := own_lt owp fresh
  have olt : ob < m.next := own_lt h.own fresh
  have glt : g < m.next := own_lt h.global.2.1 fresh
  have hgo : g ≠ ob := fun e => h.apart e.symm
  have ofit := h.fits
  have acc : MapFn_2.accepts [.ptr pb off 0, .ptr ob ooff 0] = true := by simp [Func.accepts, MapFn_2, MemTy.admits]
  let f := MapFn_2
  have hlen : f.locals.length = 18 := rfl
  have w64 : (u64 : MemTy).width = 8 := rfl
  have w8 : MemTy.ptr.width = 8 := rfl
  let rs : List (Value × Nat) := [(.ptr pb off 0, 48), (.ptr ob (ooff + 8) 0, 8), (.ptr ob (ooff + 16) 0, 8),
    (.ptr ob (ooff + 24) 0, 8), (.ptr ob (ooff + 32) 0, 8), (.ptr ob (ooff + 40) 0, 8)]
  have apg : ∀ r ∈ rs, Apart r.1 g := fun r hr pb' po pt e => by
    simp [rs] at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl <;> cases e
    · exact Ne.symm pg
    all_goals exact hgo
  have M60 : st.map.mask < 2 ^ 60 := h.locMaskLt
  -- `other`'s control and entries.
  obtain ⟨cP, eP, r8, r16, aC, aE⟩ : ∃ cP eP, m.read (.ptr ob (ooff + 8) 0) .ptr = some cP ∧
      m.read (.ptr ob (ooff + 16) 0) .ptr = some eP ∧ MemTy.ptr.admits cP = true ∧ MemTy.ptr.admits eP = true := by
    rcases h.storage with ⟨-, -, r8, r16, -⟩ | ⟨-, -, -, hb, -, -, r8, r16, -⟩
    · exact ⟨_, _, r8, r16, rfl, rfl⟩
    · exact ⟨_, _, r8, r16, rfl, rfl⟩
  have E00 := Env.enter (f := f) fresh acc
  have K00 := E00.inv.keeps
  have E0w := E00.widen (rs' := rs) (own' := fun _ => False) (by simp) (by simp)
  have E0a := E0w.track (z := ob) (fun hm => by have := E00.inv.above ob (List.mem_append_right _ hm); omega)
    (by have := E00.inv.next; omega)
  have E0b := E0a.track' (z := pb) (fun hm => by have := E00.inv.above pb (List.mem_append_right _ hm); omega)
    (by have := E00.inv.next; omega)
  -- `memory_(other.memory_)`.
  obtain ⟨mS0, s0, E0, opE0, zpE0, -, rd0, dis0, oth0, -⟩ := g_store_out (P := program) (o := orc) (k := k) (b := 0)
    (i := 0) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 0) (ty := .ptr) E0b rfl rfl (.head _) rfl
    (K00.owned pb plt id owp) plt (by rw [(K00.root pb _ plt id owp.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use (E0b.at (r := 1) (off := 0) rfl (.head _) rfl (K00.owned ob olt id h.own)
      (by rw [K00.read ob _ 0 _ olt id (by simp)]; exact h.memory))) h.memoryPtr (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have R0 := Reach.one s0
  have OB0 : mS0.Own ob ∧ (mS0.blocks ob).size = (m.blocks ob).size :=
    ⟨Mem.Own.of_block_eq (oth0 ob (Ne.symm pob)) (K00.owned ob olt id h.own),
      by rw [oth0 ob (Ne.symm pob)]; exact (K00.root ob _ olt id h.own.root).2.1⟩
  have PB0 : mS0.Own pb ∧ (mS0.blocks pb).size = (m.blocks pb).size := ⟨opE0, by rw [zpE0, (K00.root pb _ plt id owp.root).2.1]⟩
  have RO0 : ∀ o ty, o + ty.width ≤ ooff + 8 ∨ ooff + 8 ≤ o → mS0.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty :=
    fun o ty _ => by rw [read_of_block_eq (oth0 ob (Ne.symm pob)), K00.read ob o 0 ty olt id (by simp)]
  -- `control_(std::exchange(other.control_, emptyControl()))`.
  obtain ⟨mA1, RA1, EA1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 1) (x := 2)
    (v := .ptr ob (ooff + 8) 0) E0 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 8)
      (offset_in 8 (by rw [E.frz ob (by simp)]; exact OB0.1.1) (by rw [E.frz ob (by simp), OB0.2]; omega))) rfl
  obtain ⟨mY1, sY1, EY1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 3) (x := 3) EA1 rfl rfl
  have glY1 : GlobalAt empty_groupGlobal mY1 g :=
    life_globalAt_keeps EY1.inv.keeps (reach_glob ((R0.trans RA1).step sY1)) glt id apg h.global
  obtain ⟨nY1, rY1, mY2, hpY1, haY1⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 4) (f := f)
    (dest := some (.var 3)) rfl operands_nil (by decide +kernel) (emptyControl_correct g) ⟨EY1.inv.fresh, rfl, glY1⟩
  obtain ⟨rfl, uY1⟩ : rY1 = .ret (some (.ptr g 0 0)) ∧ Untouched mY1 mY2 := by
    rcases rY1 with ((_ | w) | _ | _) <;> try exact hpY1.elim
    obtain ⟨rfl, u⟩ := hpY1; exact ⟨rfl, u⟩
  have ltY1 : pb < mY1.next ∧ ob < mY1.next := ⟨EY1.zlt pb (by simp), EY1.zlt ob (by simp)⟩
  obtain ⟨kY1, mY3, RY3, EY3, -⟩ := g_backv (EY1.loads (Untouched.loads uY1)) rfl haY1 (x := 3) rfl rfl rfl
  obtain ⟨mB1, RB1, EB1, -⟩ := g_live_assign (P := program) (o := orc) (k := kY1) (b := 0) (i := 5) (x := 4)
    (v := .ptr g 0 0) EY3 rfl rfl rfl (fun m' E => rvalue_use (E.var (x := 3) rfl (.head _) rfl)) rfl
  obtain ⟨mC1, sC1, EC1, -⟩ := g_live (P := program) (o := orc) (k := kY1) (b := 0) (i := 7) (x := 5) EB1 rfl rfl
  obtain ⟨ob1, zb1⟩ := EC1.ownsz (x := 4) (bx := mY3.next) rfl (by simp [hlen]) rfl
  have bb1 := EC1.below (x := 4) (bx := mY3.next) (by simp [hlen])
  have fC1 : mC1.blocks ob = mS0.blocks ob := by
    rw [EC1.frz ob (by simp), uY1.low ob ltY1.2, EY1.frz ob (by simp)]
  have gC1 : mC1.blocks pb = mS0.blocks pb := by
    rw [EC1.frz pb (by simp), uY1.low pb ltY1.1, EY1.frz pb (by simp)]
  obtain ⟨nX1, rX1, mX1, hpX1, haX1⟩ := g_call (P := program) (o := orc) (k := kY1) (b := 0) (i := 8)
    (f := MapFn_2) (dest := some (.var 5)) rfl (g_ops2 (EC1.var (x := 2) rfl (.head _) rfl) (g_addr (by simp [hlen])))
    (by decide +kernel) (xchgWP_correct ob (ooff + 8) mY3.next 0 cP (.ptr g 0 0) rfl)
    ⟨EC1.inv.fresh, rfl, Mem.Own.of_block_eq fC1 OB0.1, by rw [fC1, OB0.2]; omega,
      by rw [read_of_block_eq fC1]; exact (RO0 (ooff + 8) .ptr (Or.inr (Nat.le_refl _))).trans r8, aC, ob1, by omega,
      (EC1.cell (x := 4) rfl (bx := mY3.next) (by simp [hlen]) (.head _)).2⟩
  obtain ⟨rfl, rdX1, WX1⟩ := xpost_ret hpX1
  have EX1 := EC1.keeps WX1.keeps WX1.fresh WX1.dead WX1.next (Or.inr ⟨8, by simp [rs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC1.below hl).1; omega)
  obtain ⟨kD1, mD1, RD1, ED1, -⟩ := g_backv EX1 rfl haX1 (x := 5) rfl rfl aC
  have ltp1 : pb < mC1.next := by have := EC1.zlt pb (by simp); omega
  have lto1 : ob < mC1.next := by have := EC1.zlt ob (by simp); omega
  have ownCp := Mem.Own.of_block_eq gC1 PB0.1
  have ownCo := Mem.Own.of_block_eq fC1 OB0.1
  have opD1 : mD1.Own pb := Mem.Own.of_block_eq (ED1.frz pb (by simp)) (WX1.keeps.own pb ltp1 ownCp)
  have zpD1 : (mD1.blocks pb).size = (mS0.blocks pb).size := by
    rw [ED1.frz pb (by simp), (WX1.keeps.root pb _ ltp1 ownCp.root).2.1, gC1]
  obtain ⟨mE1, sE1, EE1, opE1, zpE1, -, rdE1, disE1, othE1, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD1) (b := 0) (i := 9) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 8) (ty := .ptr) ED1
    rfl rfl (.head _) rfl opD1 plt (by rw [zpD1, PB0.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED1.var (x := 5) rfl (.head _) rfl)) aC (by simp [rs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS1, sF1, EF1, -⟩ := g_dead (P := program) (o := orc) (k := kD1) (b := 0) (i := 10) (x := 4) EE1 rfl
    (by simp [hlen])
  have E1 := EF1.refresh
  have PH1 : Ph mS0 mS1 pb off ob ooff 8 .ptr cP (.ptr g 0 0) := by
    have fFo : mS1.blocks ob = mE1.blocks ob := EF1.frz ob (by simp)
    have fFp : mS1.blocks pb = mE1.blocks pb := EF1.frz pb (by simp)
    have fDo : mD1.blocks ob = mX1.blocks ob := ED1.frz ob (by simp)
    have fDp : mD1.blocks pb = mX1.blocks pb := ED1.frz pb (by simp)
    have oEo : mE1.blocks ob = mD1.blocks ob := othE1 ob (Ne.symm pob)
    refine ⟨fun o ty d => ?_, ?_, Mem.Own.of_block_eq fFp opE1, ?_, fun o ty d => ?_, ?_, ?_, ?_⟩
    · rw [read_of_block_eq fFp, disE1 o ty 0 (by rw [w8]; omega), read_of_block_eq fDp,
        WX1.keeps.read pb o 0 ty ltp1 (fun _ _ _ e => by cases e; exact Or.inl pob), read_of_block_eq gC1]
    · rw [read_of_block_eq fFp]; exact rdE1
    · rw [fFp, zpE1, zpD1]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo,
        WX1.keeps.read ob o 0 ty lto1 (fun _ _ _ e => by cases e; exact Or.inr d), read_of_block_eq fC1]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo]; exact rdX1
    · exact Mem.Own.of_block_eq (fFo.trans (oEo.trans fDo)) (WX1.keeps.own ob lto1 ownCo)
    · rw [fFo, oEo, fDo, (WX1.keeps.root ob _ lto1 ownCo.root).2.1, fC1]
  have OB1 : mS1.Own ob ∧ (mS1.blocks ob).size = (m.blocks ob).size := ⟨PH1.oo, by rw [PH1.zo, OB0.2]⟩
  have PB1 : mS1.Own pb ∧ (mS1.blocks pb).size = (m.blocks pb).size := ⟨PH1.op, by rw [PH1.zp, PB0.2]⟩
  have RO1 : ∀ o ty, o + ty.width ≤ ooff + 8 ∨ ooff + 16 ≤ o → mS1.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty :=
    fun o ty d => by rw [PH1.ro o ty (by omega)]; exact RO0 o ty (by omega)
  have R1 := R0.trans RA1 |>.step sY1 |>.trans RY3 |>.trans RB1 |>.step sC1 |>.trans RD1
    |>.step sE1 |>.step sF1

  -- `entries_ = std::exchange(other.entries_, nullptr)`.
  obtain ⟨mA2, RA2, EA2, -⟩ := g_live_assign (P := program) (o := orc) (k := kD1) (b := 0) (i := 11) (x := 6)
    (v := .ptr ob (ooff + 16) 0) E1 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 16)
      (offset_in 16 (by rw [E.frz ob (by simp)]; exact OB1.1.1) (by rw [E.frz ob (by simp), OB1.2]; omega))) rfl
  obtain ⟨mB2, RB2, EB2, -⟩ := g_live_assign (P := program) (o := orc) (k := kD1) (b := 0) (i := 13) (x := 7)
    (v := .null) EA2 rfl rfl rfl (fun m' E => rvalue_use operand_null) rfl
  obtain ⟨mC2, sC2, EC2, -⟩ := g_live (P := program) (o := orc) (k := kD1) (b := 0) (i := 15) (x := 8) EB2 rfl rfl
  obtain ⟨ob2, zb2⟩ := EC2.ownsz (x := 7) (bx := mA2.next) rfl (by simp [hlen]) rfl
  have bb2 := EC2.below (x := 7) (bx := mA2.next) (by simp [hlen])
  have fC2 : mC2.blocks ob = mS1.blocks ob := EC2.frz ob (by simp)
  have gC2 : mC2.blocks pb = mS1.blocks pb := EC2.frz pb (by simp)
  obtain ⟨nX2, rX2, mX2, hpX2, haX2⟩ := g_call (P := program) (o := orc) (k := kD1) (b := 0) (i := 16)
    (f := MapFn_2) (dest := some (.var 8)) rfl (g_ops2 (EC2.var (x := 6) rfl (.head _) rfl) (g_addr (by simp [hlen])))
    (by decide +kernel) (xchgWN_correct ob (ooff + 16) mA2.next 0 eP .null )
    ⟨EC2.inv.fresh, rfl, Mem.Own.of_block_eq fC2 OB1.1, by rw [fC2, OB1.2]; omega,
      by rw [read_of_block_eq fC2]; exact (RO1 (ooff + 16) .ptr (Or.inr (Nat.le_refl _))).trans r16, aE, ob2,
      by omega, (EC2.cell (x := 7) rfl (bx := mA2.next) (by simp [hlen]) (.head _)).2⟩
  obtain ⟨rfl, rdX2, WX2⟩ := xpost_ret hpX2
  have EX2 := EC2.keeps WX2.keeps WX2.fresh WX2.dead WX2.next (Or.inr ⟨8, by simp [rs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC2.below hl).1; omega)
  obtain ⟨kD2, mD2, RD2, ED2, -⟩ := g_backv EX2 rfl haX2 (x := 8) rfl rfl aE
  have ltp2 : pb < mC2.next := by have := EC2.zlt pb (by simp); omega
  have lto2 : ob < mC2.next := by have := EC2.zlt ob (by simp); omega
  have ownCp2 := Mem.Own.of_block_eq gC2 PB1.1
  have ownCo2 := Mem.Own.of_block_eq fC2 OB1.1
  have opD2 : mD2.Own pb := Mem.Own.of_block_eq (ED2.frz pb (by simp)) (WX2.keeps.own pb ltp2 ownCp2)
  have zpD2 : (mD2.blocks pb).size = (mS1.blocks pb).size := by
    rw [ED2.frz pb (by simp), (WX2.keeps.root pb _ ltp2 ownCp2.root).2.1, gC2]
  obtain ⟨mE2, sE2, EE2, opE2, zpE2, -, rdE2, disE2, othE2, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD2) (b := 0) (i := 17) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 16) (ty := .ptr) ED2
    rfl rfl (.head _) rfl opD2 plt (by rw [zpD2, PB1.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED2.var (x := 8) rfl (.head _) rfl)) aE (by simp [rs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS2, sF2, EF2, -⟩ := g_dead (P := program) (o := orc) (k := kD2) (b := 0) (i := 18) (x := 7) EE2 rfl
    (by simp [hlen])
  have E2 := EF2.refresh
  have PH2 : Ph mS1 mS2 pb off ob ooff 16 .ptr eP .null := by
    have fFo : mS2.blocks ob = mE2.blocks ob := EF2.frz ob (by simp)
    have fFp : mS2.blocks pb = mE2.blocks pb := EF2.frz pb (by simp)
    have fDo : mD2.blocks ob = mX2.blocks ob := ED2.frz ob (by simp)
    have fDp : mD2.blocks pb = mX2.blocks pb := ED2.frz pb (by simp)
    have oEo : mE2.blocks ob = mD2.blocks ob := othE2 ob (Ne.symm pob)
    refine ⟨fun o ty d => ?_, ?_, Mem.Own.of_block_eq fFp opE2, ?_, fun o ty d => ?_, ?_, ?_, ?_⟩
    · rw [read_of_block_eq fFp, disE2 o ty 0 (by rw [w8]; omega), read_of_block_eq fDp,
        WX2.keeps.read pb o 0 ty ltp2 (fun _ _ _ e => by cases e; exact Or.inl pob), read_of_block_eq gC2]
    · rw [read_of_block_eq fFp]; exact rdE2
    · rw [fFp, zpE2, zpD2]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo,
        WX2.keeps.read ob o 0 ty lto2 (fun _ _ _ e => by cases e; exact Or.inr d), read_of_block_eq fC2]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo]; exact rdX2
    · exact Mem.Own.of_block_eq (fFo.trans (oEo.trans fDo)) (WX2.keeps.own ob lto2 ownCo2)
    · rw [fFo, oEo, fDo, (WX2.keeps.root ob _ lto2 ownCo2.root).2.1, fC2]
  have OB2 : mS2.Own ob ∧ (mS2.blocks ob).size = (m.blocks ob).size := ⟨PH2.oo, by rw [PH2.zo, OB1.2]⟩
  have PB2 : mS2.Own pb ∧ (mS2.blocks pb).size = (m.blocks pb).size := ⟨PH2.op, by rw [PH2.zp, PB1.2]⟩
  have RO2 : ∀ o ty, o + ty.width ≤ ooff + 8 ∨ ooff + 24 ≤ o → mS2.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty :=
    fun o ty d => by rw [PH2.ro o ty (by omega)]; exact RO1 o ty (by omega)
  have R2 := R1.trans RA2 |>.trans RB2 |>.step sC2 |>.trans RD2 |>.step sE2 |>.step sF2

  -- `mask_ = std::exchange(other.mask_, 0)`.
  obtain ⟨mA3, RA3, EA3, -⟩ := g_live_assign (P := program) (o := orc) (k := kD2) (b := 0) (i := 19) (x := 9)
    (v := .ptr ob (ooff + 24) 0) E2 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 24)
      (offset_in 24 (by rw [E.frz ob (by simp)]; exact OB2.1.1) (by rw [E.frz ob (by simp), OB2.2]; omega))) rfl
  obtain ⟨mB3, RB3, EB3, -⟩ := g_live_assign (P := program) (o := orc) (k := kD2) (b := 0) (i := 21) (x := 10)
    (v := .int 0) EA3 rfl rfl rfl (fun m' E => rvalue_use (operand_const 0)) rfl
  obtain ⟨mC3, sC3, EC3, -⟩ := g_live (P := program) (o := orc) (k := kD2) (b := 0) (i := 23) (x := 11) EB3 rfl rfl
  obtain ⟨ob3, zb3⟩ := EC3.ownsz (x := 10) (bx := mA3.next) rfl (by simp [hlen]) rfl
  have bb3 := EC3.below (x := 10) (bx := mA3.next) (by simp [hlen])
  have fC3 : mC3.blocks ob = mS2.blocks ob := EC3.frz ob (by simp)
  have gC3 : mC3.blocks pb = mS2.blocks pb := EC3.frz pb (by simp)
  obtain ⟨nX3, rX3, mX3, hpX3, haX3⟩ := g_call (P := program) (o := orc) (k := kD2) (b := 0) (i := 24)
    (f := MapFn_2) (dest := some (.var 11)) rfl (g_ops2 (EC3.var (x := 9) rfl (.head _) rfl) (g_addr (by simp [hlen])))
    (by decide +kernel) (xchgWZ_correct ob (ooff + 24) mA3.next 0 (.int (st.map.mask : Nat)) (.int 0) rfl)
    ⟨EC3.inv.fresh, rfl, Mem.Own.of_block_eq fC3 OB2.1, by rw [fC3, OB2.2]; omega,
      by rw [read_of_block_eq fC3]; exact (RO2 (ooff + 24) u64 (Or.inr (Nat.le_refl _))).trans h.mask, (g_u64 (u64_lt h.mask)), ob3,
      by omega, (EC3.cell (x := 10) rfl (bx := mA3.next) (by simp [hlen]) (.head _)).2⟩
  obtain ⟨rfl, rdX3, WX3⟩ := xpost_ret hpX3
  have EX3 := EC3.keeps WX3.keeps WX3.fresh WX3.dead WX3.next (Or.inr ⟨8, by simp [rs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC3.below hl).1; omega)
  obtain ⟨kD3, mD3, RD3, ED3, -⟩ := g_backv EX3 rfl haX3 (x := 11) rfl rfl (g_u64 (u64_lt h.mask))
  have ltp3 : pb < mC3.next := by have := EC3.zlt pb (by simp); omega
  have lto3 : ob < mC3.next := by have := EC3.zlt ob (by simp); omega
  have ownCp3 := Mem.Own.of_block_eq gC3 PB2.1
  have ownCo3 := Mem.Own.of_block_eq fC3 OB2.1
  have opD3 : mD3.Own pb := Mem.Own.of_block_eq (ED3.frz pb (by simp)) (WX3.keeps.own pb ltp3 ownCp3)
  have zpD3 : (mD3.blocks pb).size = (mS2.blocks pb).size := by
    rw [ED3.frz pb (by simp), (WX3.keeps.root pb _ ltp3 ownCp3.root).2.1, gC3]
  obtain ⟨mE3, sE3, EE3, opE3, zpE3, -, rdE3, disE3, othE3, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD3) (b := 0) (i := 25) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 24) (ty := u64) ED3
    rfl rfl (.head _) rfl opD3 plt (by rw [zpD3, PB2.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED3.var (x := 11) rfl (.head _) rfl)) (g_u64 (u64_lt h.mask)) (by simp [rs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS3, sF3, EF3, -⟩ := g_dead (P := program) (o := orc) (k := kD3) (b := 0) (i := 26) (x := 10) EE3 rfl
    (by simp [hlen])
  have E3 := EF3.refresh
  have PH3 : Ph mS2 mS3 pb off ob ooff 24 u64 (.int (st.map.mask : Nat)) (.int 0) := by
    have fFo : mS3.blocks ob = mE3.blocks ob := EF3.frz ob (by simp)
    have fFp : mS3.blocks pb = mE3.blocks pb := EF3.frz pb (by simp)
    have fDo : mD3.blocks ob = mX3.blocks ob := ED3.frz ob (by simp)
    have fDp : mD3.blocks pb = mX3.blocks pb := ED3.frz pb (by simp)
    have oEo : mE3.blocks ob = mD3.blocks ob := othE3 ob (Ne.symm pob)
    refine ⟨fun o ty d => ?_, ?_, Mem.Own.of_block_eq fFp opE3, ?_, fun o ty d => ?_, ?_, ?_, ?_⟩
    · rw [read_of_block_eq fFp, disE3 o ty 0 (by rw [w64]; omega), read_of_block_eq fDp,
        WX3.keeps.read pb o 0 ty ltp3 (fun _ _ _ e => by cases e; exact Or.inl pob), read_of_block_eq gC3]
    · rw [read_of_block_eq fFp]; exact rdE3
    · rw [fFp, zpE3, zpD3]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo,
        WX3.keeps.read ob o 0 ty lto3 (fun _ _ _ e => by cases e; exact Or.inr d), read_of_block_eq fC3]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo]; exact rdX3
    · exact Mem.Own.of_block_eq (fFo.trans (oEo.trans fDo)) (WX3.keeps.own ob lto3 ownCo3)
    · rw [fFo, oEo, fDo, (WX3.keeps.root ob _ lto3 ownCo3.root).2.1, fC3]
  have OB3 : mS3.Own ob ∧ (mS3.blocks ob).size = (m.blocks ob).size := ⟨PH3.oo, by rw [PH3.zo, OB2.2]⟩
  have PB3 : mS3.Own pb ∧ (mS3.blocks pb).size = (m.blocks pb).size := ⟨PH3.op, by rw [PH3.zp, PB2.2]⟩
  have RO3 : ∀ o ty, o + ty.width ≤ ooff + 8 ∨ ooff + 32 ≤ o → mS3.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty :=
    fun o ty d => by rw [PH3.ro o ty (by omega)]; exact RO2 o ty (by omega)
  have R3 := R2.trans RA3 |>.trans RB3 |>.step sC3 |>.trans RD3 |>.step sE3 |>.step sF3

  -- `size_ = std::exchange(other.size_, 0)`.
  obtain ⟨mA4, RA4, EA4, -⟩ := g_live_assign (P := program) (o := orc) (k := kD3) (b := 0) (i := 27) (x := 12)
    (v := .ptr ob (ooff + 32) 0) E3 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 32)
      (offset_in 32 (by rw [E.frz ob (by simp)]; exact OB3.1.1) (by rw [E.frz ob (by simp), OB3.2]; omega))) rfl
  obtain ⟨mB4, RB4, EB4, -⟩ := g_live_assign (P := program) (o := orc) (k := kD3) (b := 0) (i := 29) (x := 13)
    (v := .int 0) EA4 rfl rfl rfl (fun m' E => rvalue_use (operand_const 0)) rfl
  obtain ⟨mC4, sC4, EC4, -⟩ := g_live (P := program) (o := orc) (k := kD3) (b := 0) (i := 31) (x := 14) EB4 rfl rfl
  obtain ⟨ob4, zb4⟩ := EC4.ownsz (x := 13) (bx := mA4.next) rfl (by simp [hlen]) rfl
  have bb4 := EC4.below (x := 13) (bx := mA4.next) (by simp [hlen])
  have fC4 : mC4.blocks ob = mS3.blocks ob := EC4.frz ob (by simp)
  have gC4 : mC4.blocks pb = mS3.blocks pb := EC4.frz pb (by simp)
  obtain ⟨nX4, rX4, mX4, hpX4, haX4⟩ := g_call (P := program) (o := orc) (k := kD3) (b := 0) (i := 32)
    (f := MapFn_2) (dest := some (.var 14)) rfl (g_ops2 (EC4.var (x := 12) rfl (.head _) rfl) (g_addr (by simp [hlen])))
    (by decide +kernel) (xchgWZ_correct ob (ooff + 32) mA4.next 0 (.int (st.size : Nat)) (.int 0) rfl)
    ⟨EC4.inv.fresh, rfl, Mem.Own.of_block_eq fC4 OB3.1, by rw [fC4, OB3.2]; omega,
      by rw [read_of_block_eq fC4]; exact (RO3 (ooff + 32) u64 (Or.inr (Nat.le_refl _))).trans h.size, (g_u64 (u64_lt h.size)), ob4,
      by omega, (EC4.cell (x := 13) rfl (bx := mA4.next) (by simp [hlen]) (.head _)).2⟩
  obtain ⟨rfl, rdX4, WX4⟩ := xpost_ret hpX4
  have EX4 := EC4.keeps WX4.keeps WX4.fresh WX4.dead WX4.next (Or.inr ⟨8, by simp [rs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC4.below hl).1; omega)
  obtain ⟨kD4, mD4, RD4, ED4, -⟩ := g_backv EX4 rfl haX4 (x := 14) rfl rfl (g_u64 (u64_lt h.size))
  have ltp4 : pb < mC4.next := by have := EC4.zlt pb (by simp); omega
  have lto4 : ob < mC4.next := by have := EC4.zlt ob (by simp); omega
  have ownCp4 := Mem.Own.of_block_eq gC4 PB3.1
  have ownCo4 := Mem.Own.of_block_eq fC4 OB3.1
  have opD4 : mD4.Own pb := Mem.Own.of_block_eq (ED4.frz pb (by simp)) (WX4.keeps.own pb ltp4 ownCp4)
  have zpD4 : (mD4.blocks pb).size = (mS3.blocks pb).size := by
    rw [ED4.frz pb (by simp), (WX4.keeps.root pb _ ltp4 ownCp4.root).2.1, gC4]
  obtain ⟨mE4, sE4, EE4, opE4, zpE4, -, rdE4, disE4, othE4, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD4) (b := 0) (i := 33) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 32) (ty := u64) ED4
    rfl rfl (.head _) rfl opD4 plt (by rw [zpD4, PB3.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED4.var (x := 14) rfl (.head _) rfl)) (g_u64 (u64_lt h.size)) (by simp [rs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS4, sF4, EF4, -⟩ := g_dead (P := program) (o := orc) (k := kD4) (b := 0) (i := 34) (x := 13) EE4 rfl
    (by simp [hlen])
  have E4 := EF4.refresh
  have PH4 : Ph mS3 mS4 pb off ob ooff 32 u64 (.int (st.size : Nat)) (.int 0) := by
    have fFo : mS4.blocks ob = mE4.blocks ob := EF4.frz ob (by simp)
    have fFp : mS4.blocks pb = mE4.blocks pb := EF4.frz pb (by simp)
    have fDo : mD4.blocks ob = mX4.blocks ob := ED4.frz ob (by simp)
    have fDp : mD4.blocks pb = mX4.blocks pb := ED4.frz pb (by simp)
    have oEo : mE4.blocks ob = mD4.blocks ob := othE4 ob (Ne.symm pob)
    refine ⟨fun o ty d => ?_, ?_, Mem.Own.of_block_eq fFp opE4, ?_, fun o ty d => ?_, ?_, ?_, ?_⟩
    · rw [read_of_block_eq fFp, disE4 o ty 0 (by rw [w64]; omega), read_of_block_eq fDp,
        WX4.keeps.read pb o 0 ty ltp4 (fun _ _ _ e => by cases e; exact Or.inl pob), read_of_block_eq gC4]
    · rw [read_of_block_eq fFp]; exact rdE4
    · rw [fFp, zpE4, zpD4]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo,
        WX4.keeps.read ob o 0 ty lto4 (fun _ _ _ e => by cases e; exact Or.inr d), read_of_block_eq fC4]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo]; exact rdX4
    · exact Mem.Own.of_block_eq (fFo.trans (oEo.trans fDo)) (WX4.keeps.own ob lto4 ownCo4)
    · rw [fFo, oEo, fDo, (WX4.keeps.root ob _ lto4 ownCo4.root).2.1, fC4]
  have OB4 : mS4.Own ob ∧ (mS4.blocks ob).size = (m.blocks ob).size := ⟨PH4.oo, by rw [PH4.zo, OB3.2]⟩
  have PB4 : mS4.Own pb ∧ (mS4.blocks pb).size = (m.blocks pb).size := ⟨PH4.op, by rw [PH4.zp, PB3.2]⟩
  have RO4 : ∀ o ty, o + ty.width ≤ ooff + 8 ∨ ooff + 40 ≤ o → mS4.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty :=
    fun o ty d => by rw [PH4.ro o ty (by omega)]; exact RO3 o ty (by omega)
  have R4 := R3.trans RA4 |>.trans RB4 |>.step sC4 |>.trans RD4 |>.step sE4 |>.step sF4

  -- `growth_left_ = std::exchange(other.growth_left_, 0)`.
  obtain ⟨mA5, RA5, EA5, -⟩ := g_live_assign (P := program) (o := orc) (k := kD4) (b := 0) (i := 35) (x := 15)
    (v := .ptr ob (ooff + 40) 0) E4 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 40)
      (offset_in 40 (by rw [E.frz ob (by simp)]; exact OB4.1.1) (by rw [E.frz ob (by simp), OB4.2]; omega))) rfl
  obtain ⟨mB5, RB5, EB5, -⟩ := g_live_assign (P := program) (o := orc) (k := kD4) (b := 0) (i := 37) (x := 16)
    (v := .int 0) EA5 rfl rfl rfl (fun m' E => rvalue_use (operand_const 0)) rfl
  obtain ⟨mC5, sC5, EC5, -⟩ := g_live (P := program) (o := orc) (k := kD4) (b := 0) (i := 39) (x := 17) EB5 rfl rfl
  obtain ⟨ob5, zb5⟩ := EC5.ownsz (x := 16) (bx := mA5.next) rfl (by simp [hlen]) rfl
  have bb5 := EC5.below (x := 16) (bx := mA5.next) (by simp [hlen])
  have fC5 : mC5.blocks ob = mS4.blocks ob := EC5.frz ob (by simp)
  have gC5 : mC5.blocks pb = mS4.blocks pb := EC5.frz pb (by simp)
  obtain ⟨nX5, rX5, mX5, hpX5, haX5⟩ := g_call (P := program) (o := orc) (k := kD4) (b := 0) (i := 40)
    (f := MapFn_2) (dest := some (.var 17)) rfl (g_ops2 (EC5.var (x := 15) rfl (.head _) rfl) (g_addr (by simp [hlen])))
    (by decide +kernel) (xchgWZ_correct ob (ooff + 40) mA5.next 0 (.int (st.growth : Nat)) (.int 0) rfl)
    ⟨EC5.inv.fresh, rfl, Mem.Own.of_block_eq fC5 OB4.1, by rw [fC5, OB4.2]; omega,
      by rw [read_of_block_eq fC5]; exact (RO4 (ooff + 40) u64 (Or.inr (Nat.le_refl _))).trans h.growth, (g_u64 (u64_lt h.growth)), ob5,
      by omega, (EC5.cell (x := 16) rfl (bx := mA5.next) (by simp [hlen]) (.head _)).2⟩
  obtain ⟨rfl, rdX5, WX5⟩ := xpost_ret hpX5
  have EX5 := EC5.keeps WX5.keeps WX5.fresh WX5.dead WX5.next (Or.inr ⟨8, by simp [rs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC5.below hl).1; omega)
  obtain ⟨kD5, mD5, RD5, ED5, -⟩ := g_backv EX5 rfl haX5 (x := 17) rfl rfl (g_u64 (u64_lt h.growth))
  have ltp5 : pb < mC5.next := by have := EC5.zlt pb (by simp); omega
  have lto5 : ob < mC5.next := by have := EC5.zlt ob (by simp); omega
  have ownCp5 := Mem.Own.of_block_eq gC5 PB4.1
  have ownCo5 := Mem.Own.of_block_eq fC5 OB4.1
  have opD5 : mD5.Own pb := Mem.Own.of_block_eq (ED5.frz pb (by simp)) (WX5.keeps.own pb ltp5 ownCp5)
  have zpD5 : (mD5.blocks pb).size = (mS4.blocks pb).size := by
    rw [ED5.frz pb (by simp), (WX5.keeps.root pb _ ltp5 ownCp5.root).2.1, gC5]
  obtain ⟨mE5, sE5, EE5, opE5, zpE5, -, rdE5, disE5, othE5, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD5) (b := 0) (i := 41) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 40) (ty := u64) ED5
    rfl rfl (.head _) rfl opD5 plt (by rw [zpD5, PB4.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED5.var (x := 17) rfl (.head _) rfl)) (g_u64 (u64_lt h.growth)) (by simp [rs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS5, sF5, EF5, -⟩ := g_dead (P := program) (o := orc) (k := kD5) (b := 0) (i := 42) (x := 16) EE5 rfl
    (by simp [hlen])
  have E5 := EF5.refresh
  have PH5 : Ph mS4 mS5 pb off ob ooff 40 u64 (.int (st.growth : Nat)) (.int 0) := by
    have fFo : mS5.blocks ob = mE5.blocks ob := EF5.frz ob (by simp)
    have fFp : mS5.blocks pb = mE5.blocks pb := EF5.frz pb (by simp)
    have fDo : mD5.blocks ob = mX5.blocks ob := ED5.frz ob (by simp)
    have fDp : mD5.blocks pb = mX5.blocks pb := ED5.frz pb (by simp)
    have oEo : mE5.blocks ob = mD5.blocks ob := othE5 ob (Ne.symm pob)
    refine ⟨fun o ty d => ?_, ?_, Mem.Own.of_block_eq fFp opE5, ?_, fun o ty d => ?_, ?_, ?_, ?_⟩
    · rw [read_of_block_eq fFp, disE5 o ty 0 (by rw [w64]; omega), read_of_block_eq fDp,
        WX5.keeps.read pb o 0 ty ltp5 (fun _ _ _ e => by cases e; exact Or.inl pob), read_of_block_eq gC5]
    · rw [read_of_block_eq fFp]; exact rdE5
    · rw [fFp, zpE5, zpD5]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo,
        WX5.keeps.read ob o 0 ty lto5 (fun _ _ _ e => by cases e; exact Or.inr d), read_of_block_eq fC5]
    · rw [read_of_block_eq fFo, read_of_block_eq oEo, read_of_block_eq fDo]; exact rdX5
    · exact Mem.Own.of_block_eq (fFo.trans (oEo.trans fDo)) (WX5.keeps.own ob lto5 ownCo5)
    · rw [fFo, oEo, fDo, (WX5.keeps.root ob _ lto5 ownCo5.root).2.1, fC5]
  have OB5 : mS5.Own ob ∧ (mS5.blocks ob).size = (m.blocks ob).size := ⟨PH5.oo, by rw [PH5.zo, OB4.2]⟩
  have PB5 : mS5.Own pb ∧ (mS5.blocks pb).size = (m.blocks pb).size := ⟨PH5.op, by rw [PH5.zp, PB4.2]⟩
  have RO5 : ∀ o ty, o + ty.width ≤ ooff + 8 ∨ ooff + 48 ≤ o → mS5.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty :=
    fun o ty d => by rw [PH5.ro o ty (by omega)]; exact RO4 o ty (by omega)
  have R5 := R4.trans RA5 |>.trans RB5 |>.step sC5 |>.trans RD5 |>.step sE5 |>.step sF5
  -- The return.
  have R := R5.step (g_retn rfl)
  rw [enter_call k acc]
  have gl5 := reach_glob R5
  -- `this`'s fields.
  have tp : ∀ o ty, o + ty.width ≤ off + 8 → mS5.read (.ptr pb o 0) ty = mS0.read (.ptr pb o 0) ty := fun o ty d => by
    rw [PH5.rp o ty (by omega), PH4.rp o ty (by omega), PH3.rp o ty (by omega), PH2.rp o ty (by omega),
      PH1.rp o ty (by omega)]
  have t0 : mS5.read (.ptr pb off 0) .ptr = some st.memory := by
    rw [tp off .ptr (by rw [w8]; omega), ← Nat.add_zero off]; exact rd0
  have t8 : mS5.read (.ptr pb (off + 8) 0) .ptr = some cP := by
    rw [PH5.rp _ .ptr (by rw [w8]; omega), PH4.rp _ .ptr (by rw [w8]; omega), PH3.rp _ .ptr (by rw [w8]; omega),
      PH2.rp _ .ptr (by rw [w8]; omega)]; exact PH1.cp
  have t16 : mS5.read (.ptr pb (off + 16) 0) .ptr = some eP := by
    rw [PH5.rp _ .ptr (by rw [w8]; omega), PH4.rp _ .ptr (by rw [w8]; omega), PH3.rp _ .ptr (by rw [w8]; omega)]
    exact PH2.cp
  have t24 : mS5.read (.ptr pb (off + 24) 0) u64 = some (.int (st.map.mask : Nat)) := by
    rw [PH5.rp _ u64 (by rw [w64]; omega), PH4.rp _ u64 (by rw [w64]; omega)]; exact PH3.cp
  have t32 : mS5.read (.ptr pb (off + 32) 0) u64 = some (.int (st.size : Nat)) := by
    rw [PH5.rp _ u64 (by rw [w64]; omega)]; exact PH4.cp
  have t40 : mS5.read (.ptr pb (off + 40) 0) u64 = some (.int (st.growth : Nat)) := PH5.cp
  -- `other`'s fields.
  have o0 : mS5.read (.ptr ob ooff 0) .ptr = some st.memory := by
    rw [RO5 ooff .ptr (Or.inl (by rw [w8]; omega))]; exact h.memory
  have o8 : mS5.read (.ptr ob (ooff + 8) 0) .ptr = some (.ptr g 0 0) := by
    rw [PH5.ro _ .ptr (by rw [w8]; omega), PH4.ro _ .ptr (by rw [w8]; omega), PH3.ro _ .ptr (by rw [w8]; omega),
      PH2.ro _ .ptr (by rw [w8]; omega)]; exact PH1.co
  have o16 : mS5.read (.ptr ob (ooff + 16) 0) .ptr = some .null := by
    rw [PH5.ro _ .ptr (by rw [w8]; omega), PH4.ro _ .ptr (by rw [w8]; omega), PH3.ro _ .ptr (by rw [w8]; omega)]
    exact PH2.co
  have o24 : mS5.read (.ptr ob (ooff + 24) 0) u64 = some (.int 0) := by
    rw [PH5.ro _ u64 (by rw [w64]; omega), PH4.ro _ u64 (by rw [w64]; omega)]; exact PH3.co
  have o32 : mS5.read (.ptr ob (ooff + 32) 0) u64 = some (.int 0) := by
    rw [PH5.ro _ u64 (by rw [w64]; omega)]; exact PH4.co
  have o40 : mS5.read (.ptr ob (ooff + 40) 0) u64 = some (.int 0) := PH5.co
  exact R.done (r := .ret none) ⟨rfl, rfl⟩
    (mv_fin fresh h fitp pg pob phb plt olt glt hgo ofit r8 r16 E5 gl5 PB5 OB5 t0 t8 t16 t24 t32 t40 o0 o8 o16 o24 o32 o40)



end TbcHeap.Lowered.MapInt

namespace TbcHeap.Lowered.MapMore

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)
open TbcHeap.Flow
open TbcHeap.Lowered.MapInt

section FindMut

open TbcHeap.LoadFrame
open TbcHeap.Lowered.MapInt.LocateProof

theorem findMut_finds :
    program.find entriesMutFn.name = some entriesMutFn ∧ program.find operator__Fn_4.name = some operator__Fn_4 :=
  ⟨find_of_index 27 rfl (by decide +kernel), find_of_index 56 rfl (by decide +kernel)⟩

theorem findMut_correct (pb off g : Nat) (st : MapState) (k : Int) (hk : IntOk k) :
    Triple program findMutFn (MapPre pb off g st [.int k]) (FindPost pb off g st k) := by
  intro orc m vs kk ⟨fresh, hvs, hmap⟩
  subst hvs
  have hM := hmap.locMaskLt
  have hh := LocateProof.hashOf_lt k
  have plt := own_lt hmap.own fresh
  have hacc : findMutFn.accepts [.ptr pb off 0, .int k] = true := by
    obtain ⟨h1, h2⟩ := hk
    simp [Func.accepts, findMutFn, MemTy.admits, TbcCore.IntTy.holds]
    omega
  have adk : (i32 : MemTy).admits (.int k) = true := by
    obtain ⟨h1, h2⟩ := hk; simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  show Fin program orc (findMutFn.call m _ kk) (FindPost pb off g st k m _)
  rw [enter_call kk hacc]
  have v0 := enter_param (f := findMutFn) (m := m) (vs := [.ptr pb off 0, .int k]) (i := 0) (ty := .ptr) rfl rfl rfl
  have v1 := enter_param (f := findMutFn) (m := m) (vs := [.ptr pb off 0, .int k]) (i := 1) (ty := i32) rfl rfl adk
  have I0 : LInv findMutFn m (m.allocLocals findMutFn.locals [.ptr pb off 0, .int k]).1
      (List.range' m.next findMutFn.locals.length)
      (lupd (lupd (fun _ => none) 0 (some [(0, .ptr, .ptr pb off 0)])) 1 (some [(0, i32, .int k)])) := by
    refine LInv.enter fresh _ fun x cs hx => ?_
    by_cases e1 : x = 1
    · subst e1; simp only [lupd_self, Option.some.injEq] at hx; subst hx
      exact ⟨_, _, v1.loc.1, v1.loc.2, v1.own, v1.size, by simpa using v1.read⟩
    by_cases e0 : x = 0
    · subst e0; simp [lupd] at hx; subst hx
      exact ⟨_, _, v0.loc.1, v0.loc.2, v0.own, v0.size, by simpa using v0.read⟩
    simp [lupd, e0, e1] at hx
  -- `hashOf(key)`, then `locate(key, hash)`.
  refine I0.live (x := 2) rfl rfl fun m1 I1 l2 => ?_
  refine I1.live (x := 3) rfl rfl fun m2 I2 l3 => ?_
  refine I2.assign (x := 3) (v := .int k) rfl (by simp [lupd]) rfl (I2.opv1 (x := 1) (by simp [lupd]) rfl) adk
    fun m3 I3 => ?_
  refine I3.live (x := 4) rfl rfl fun m4 I4 l4 => ?_
  refine I4.callv (x := 4) (vs := [.int k]) (U := .int (hashOf k : Nat)) rfl (by simp [lupd]) rfl
    (operands_cons (I4.opv1 (x := 1) (by simp [lupd]) rfl) operands_nil) locate_finds_prog.2.2.2.2.2.2.2.2.2.1
    (hashOf_correct k hk) ⟨I4.inv.fresh, rfl⟩ (fun r m' hp => ret_post hp) (holds64 hh) fun m5 kk5 I5 => ?_
  refine I5.callvQ (x := 2) (vs := [.ptr pb off 0, .int k, .int (hashOf k : Nat)]) (Q := LocRes st.map k) rfl
    (by simp [lupd]) rfl
    (operands_cons (I5.opv1 (x := 0) (by simp [lupd]) rfl) (operands_cons (I5.opv1 (x := 3) (by simp [lupd]) rfl)
      (operands_cons (I5.opv1 (x := 4) (by simp [lupd]) rfl) operands_nil)))
    locate_finds_prog.2.2.2.2.2.2.2.2.2.2 (locate_correct pb off g st k hk) ⟨I5.inv.fresh, rfl, I5.mapAt hmap fresh⟩
    (fun r m' hp => locate_post_res hM hp) fun m6 kk6 U hU I6 => ?_
  obtain ⟨n, rfl, hn⟩ := hU
  have hn64 : n < 2 ^ 64 := by rcases hn with ⟨rfl, -⟩ | ⟨-, hi, -⟩ <;> omega
  -- `if (index == not_found)`.
  refine I6.live (x := 5) rfl rfl fun m7 I7 l5 => ?_
  refine I7.live (x := 6) rfl rfl fun m8 I8 l6 => ?_
  refine I8.assign (x := 6) (v := .int (if n = 18446744073709551615 then 1 else 0)) rfl (by simp [lupd]) rfl
    (rvalue_binop' (I8.intv1 (x := 2) (by simp [lupd]) rfl) (int_const _)
      (Lowered.VecInt.eq_eval (a := n) (b := 18446744073709551615) hn64 (by decide)))
    (admitsBool (by split <;> simp)) fun m9 I9 => ?_
  refine I9.branch1 (n := if n = 18446744073709551615 then 1 else 0) rfl (by simp [lupd]) rfl ?_
  by_cases hnf : n = 18446744073709551615
  · -- Block 1: null.
    have hno : ∀ v, ¬ st.map.Holds k v := by
      rcases hn with ⟨-, h⟩ | ⟨-, hi, -⟩
      · exact h
      · omega
    simp only [hnf, ite_true]
    refine I9.assign (x := 5) (v := .null) rfl (by simp [lupd]) rfl rfl rfl fun m10 I10 => ?_
    refine LInv.goto rfl ?_
    exact I10.ret rfl (I10.opv1 (x := 5) (by simp [lupd]) rfl) fun m' ld gl =>
      ⟨ld, hmap.locKeep fresh ld gl, Or.inl ⟨rfl, hno⟩⟩
  · -- Block 2: `&entriesView()[index].value`.
    obtain ⟨v, hi, hf, hkv⟩ : ∃ v, n < st.map.mask ∧ (st.map.control n).isFull = true ∧ st.map.entries n = some (k, v) := by
      rcases hn with ⟨h, -⟩ | h
      · exact absurd (by rw [h]) hnf
      · exact h
    simp only [hnf, ite_false]
    obtain ⟨-, -, -, hb, -, -, rc, re, S⟩ := hmap.storage.resolve_left fun ⟨h0, _⟩ => by omega
    have hblt := own_lt S.own fresh
    refine I9.live (x := 7) rfl rfl fun m10 I10 l7 => ?_
    refine I10.live (x := 8) rfl rfl fun m11 I11 l8 => ?_
    have l7a : ((((((List.range' m.next findMutFn.locals.length).set 2 m.next).set 3 m1.next).set 4 m3.next).set 5
        m6.next).set 6 m7.next |>.set 7 m9.next |>.set 8 m10.next)[7]? = some m9.next := by lget l7
    refine I11.assign (x := 8) rfl (by simp [lupd]) rfl (LInv.addr l7a) rfl fun m12 I12 => ?_
    obtain ⟨o7, s7, ge7, -⟩ := I12.blk (x := 7) l7a (by simp [lupd]) rfl
    refine I12.calln (x := 7) (c := m9.next) (vs := [.ptr m9.next 0 0, .ptr pb off 0])
      (cells := [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Int))]) rfl l7a (by simp [lupd])
      (operands_cons (I12.opv1 (x := 8) (by simp [lupd]) rfl) (operands_cons (I12.opv1 (x := 0) (by simp [lupd]) rfl) operands_nil))
      findMut_finds.1 (entriesMut_correct (.ptr m9.next 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
      ⟨I12.inv.fresh, rfl, Lowered.BoxInt.Mem.Root.canWrite o7.root 0, fun _ _ _ e => by cases e; rw [s7]; decide,
        I12.own0 plt hmap.own, by rw [I12.size0 plt hmap.own]; exact hmap.fits, by rw [I12.read0 plt]; exact re,
        by rw [I12.read0 plt]; exact hmap.mask, by show st.map.mask < 2 ^ 64; omega,
        Or.inr ⟨hb, _, rfl, (I12.own0 hblt S.own).1⟩, fun rb _ _ e => by cases e; omega⟩
      (fun r m' hp => by
        obtain ⟨e, W, a, b⟩ := fv_post hp
        exact ⟨e, W, cells2 a b⟩) fun m13 kk13 I13 => ?_
    refine I13.live (x := 9) rfl rfl fun m14 I14 l9 => ?_
    have l7b : (((((((List.range' m.next findMutFn.locals.length).set 2 m.next).set 3 m1.next).set 4 m3.next).set 5
        m6.next).set 6 m7.next |>.set 7 m9.next |>.set 8 m10.next).set 9 m13.next)[7]? = some m9.next := by lget l7
    obtain ⟨ra, o7'⟩ := I14.cell (x := 7) (cs := [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Int))])
      (cl := (0, .ptr, .ptr hb (st.map.mask + 9) 0)) l7b (by simp [lupd]) (by simp)
    obtain ⟨rb, -⟩ := I14.cell (x := 7) (cs := [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Int))])
      (cl := (8, u64, .int (st.map.mask : Int))) l7b (by simp [lupd]) (by simp)
    have hbown14 := I14.own0 hblt S.own
    have hbsz14 : (m14.blocks hb).size = 9 * (st.map.mask + 1) := by rw [I14.size0 hblt S.own, S.size]
    refine I14.callv (x := 9) (vs := [.ptr m9.next 0 0, .int (n : Nat)]) (U := .ptr hb (st.map.mask + 9 + 8 * n) 0) rfl
      (by simp [lupd]) rfl
      (operands_cons (I14.opv1 (x := 8) (by simp [lupd]) rfl) (operands_cons (I14.opv1 (x := 2) (by simp [lupd]) rfl) operands_nil))
      findMut_finds.2 (indexEntry_correct (.ptr m9.next 0 0) hb (st.map.mask + 9) 0 st.map.mask n)
      ⟨I14.inv.fresh, rfl, by omega, o7'.root.canRead 0, ra, rb, hbown14.1, by omega⟩
      (fun r m' hp => index_post hi hp) rfl fun m15 kk15 I15 => ?_
    refine I15.live (x := 10) rfl rfl fun m16 I16 l10 => ?_
    have hbal : (m16.blocks hb).alive = true := (I16.own0 hblt S.own).1
    have hbsz16 : (m16.blocks hb).size = 9 * (st.map.mask + 1) := by rw [I16.size0 hblt S.own, S.size]
    refine I16.assign (x := 10) (v := .ptr hb (st.map.mask + 9 + 8 * n + 4) 0) rfl (by simp [lupd]) rfl
      (rvalue_offset' (I16.opv1 (x := 9) (by simp [lupd]) rfl) (int_const 4)
        (offset_in (m := m16) 4 hbal (by rw [hbsz16]; omega))) rfl fun m17 I17 => ?_
    refine I17.assign (x := 5) (v := .ptr hb (st.map.mask + 9 + 8 * n + 4) 0) rfl (by simp [lupd]) rfl
      (I17.opv1 (x := 10) (by simp [lupd]) rfl) rfl fun m18 I18 => ?_
    refine LInv.goto rfl ?_
    exact I18.ret rfl (I18.opv1 (x := 5) (by simp [lupd]) rfl) fun m' ld gl =>
      ⟨ld, hmap.locKeep fresh ld gl, Or.inr ⟨n, v, hb, hi, hf, hkv, ⟨⟨st.map.mask, hmap.mask, by omega⟩, rc⟩, rfl,
        by rw [ld.read _ _ _ _ hblt]; exact (S.entries n hi k v hkv).2⟩⟩

end FindMut

/-- `clear()`: the model's `clear`, every slot empty in the storage it had, no entry, `size_` 0 and
`growth_left_` the capacity's growth; only the `Map` and its storage change, and the storage is the one
it had. It neither traps nor throws. -/
def ClearPost (pb off g : Nat) (st : MapState) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ st', MapAt m' pb off g st' ∧ st'.memory = st.memory ∧ st'.map = st.map.clear ∧ st'.size = 0 ∧
      st'.growth = TbcDs.MapM.growthOf st.map.mask ∧ MapFrame m m' pb off
  | _, _ => False

theorem clear_finds :
    program.find clearFn.name = some clearFn ∧ program.find destroyEntriesFn.name = some destroyEntriesFn ∧
      program.find controlMutFn.name = some controlMutFn ∧ program.find resetControlFn.name = some resetControlFn ∧
      program.find growthOfFn.name = some growthOfFn := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩ <;> decide +kernel

set_option maxHeartbeats 4000000 in
theorem clear_correct (pb off g : Nat) (st : MapState) :
    Triple program clearFn (MapPre pb off g st []) (ClearPost pb off g st) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have hpb : pb < m.next := own_lt h.own fresh
  have glt : g < m.next := own_lt h.global.2.1 fresh
  have acc : clearFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, clearFn, MemTy.admits]
  let f := clearFn
  have hlen : f.locals.length = 7 := rfl
  have E0 := Env.enter (f := f) fresh acc
  have Mlt : st.map.mask < 2 ^ 60 := h.locMaskLt
  -- Block 0: `mask_ == 0`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 1)
    (v := .int ((0 : Nat) : Int)) E0 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 0) rfl) rfl
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 2)
    (v := .int (if st.map.mask = 0 then 1 else 0)) E1 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 24) rfl (.head _) rfl (E.inv.keeps.owned pb hpb id h.own)
        (by rw [E.inv.keeps.read pb _ 0 _ hpb id (by simp)]; exact h.mask))
      (E.int (x := 1) (cs := [(0, u64, .int ((0 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)
      (VecInt.eq_eval (a := st.map.mask) (b := 0) (by omega) (by decide)))
    (by split <;> rfl)
  by_cases hM : st.map.mask = 0
  · -- Block 1: the empty map stays as it is.
    have s3 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 4) (l := 1) rfl (E2.int (x := 2) rfl (.head _) rfl)
      (by rw [ite_eq_left hM]; rfl)
    have R := ((R1.trans R2).step s3).step (g_retn rfl)
    refine call_done (r := .ret none) acc R ⟨rfl, rfl⟩ fun gl => ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 1) (i := 0)
    have ld : Loads m (m2.release (F f _ 1 0)) := Loads.of_all kF.all freshF nextF deadF
    have e0 : st.size = 0 := by rw [h.count]; unfold TbcDs.MapM.fullCount; rw [hM]; rfl
    have g0 : st.growth = 0 := by
      rcases h.storage with ⟨-, h1, -⟩ | ⟨h7, -⟩
      · exact h1
      · omega
    refine ⟨st, h.locKeep fresh ld gl, rfl, by simp [TbcDs.MapM.clear, hM], e0, by rw [g0, hM]; rfl,
      ⟨KeepsOut.of_loads ld (Nat.le_refl _), ld.fresh, ld.gone, ld.next, fun hb ⟨⟨M, rM, pM⟩, r8⟩ => ?_⟩⟩
    rw [ld.read pb _ 0 _ hpb, h.mask] at rM
    cases rM
    omega
  · -- Storage: `destroyEntries()`, `resetControl(controlMut())`, `size_ = 0`, `growth_left_ = growthOf(mask_)`.
    obtain ⟨h7, -, hp, hb, hbp, hbg, r8, r16, sto⟩ := h.storage.resolve_left fun ⟨hz, _⟩ => hM hz
    have hhb : hb < m.next := own_lt sto.own fresh
    have hpM : 9 * (st.map.mask + 1) ≤ ptrdiffMax := hp
    have s3 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 4) (l := 2) rfl (E2.int (x := 2) rfl (.head _) rfl)
      (by rw [ite_eq_right hM]; rfl)
    -- `destroyEntries()`, which does nothing for `int`s.
    obtain ⟨n4, r4, m4, hp4, ha4⟩ := g_call (P := program) (o := orc) (k := k) (b := 2) (i := 0) (f := f) (dest := none)
      rfl (g_ops1 (E2.var (x := 0) rfl (.head _) rfl)) clear_finds.2.1 (life_destroyEntries_correct (.ptr pb off 0) rfl)
      ⟨E2.inv.fresh, rfl⟩
    obtain ⟨rfl, u4⟩ := hp4
    obtain ⟨k4, R4⟩ := g_back rfl ha4
    have E4 := E2.loads (Untouched.loads u4)
    -- `controlMut()` into local 3, through local 4.
    obtain ⟨m5, s5, E5, -⟩ := g_live (P := program) (o := orc) (k := k4) (b := 2) (i := 1) (x := 3) E4 rfl rfl
    obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k4) (b := 2) (i := 2) (x := 4)
      (v := .ptr m4.next 0 0) E5 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨o3, z3⟩ := E6.ownsz (x := 3) (bx := m4.next) rfl (by simp [hlen]) rfl
    have b3 := E6.below (x := 3) (bx := m4.next) (by simp [hlen])
    have own6 : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env f m [] (fun _ => False) [] [] mz' mm L' σ' →
        mm.Own pb ∧ (mm.blocks pb).size = (m.blocks pb).size ∧ (∀ o ty, mm.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty) ∧
        mm.Own hb ∧ (mm.blocks hb).size = (m.blocks hb).size ∧ (mm.blocks hb).kind = (m.blocks hb).kind ∧
        (∀ o ty, mm.read (.ptr hb o 0) ty = m.read (.ptr hb o 0) ty) :=
      fun E' => ⟨E'.inv.keeps.owned pb hpb id h.own, (E'.inv.keeps.root pb _ hpb id h.own.root).2.1,
        fun o ty => E'.inv.keeps.read pb o 0 ty hpb id (by simp), E'.inv.keeps.owned hb hhb id sto.own,
        (E'.inv.keeps.root hb _ hhb id sto.own.root).2.1, E'.inv.keeps.kind hb hhb,
        fun o ty => E'.inv.keeps.read hb o 0 ty hhb id (by simp)⟩
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := g_call (P := program) (o := orc) (k := k4) (b := 2) (i := 4) (f := f)
      (dest := none) rfl (g_ops2 (E6.var (x := 4) rfl (.head _) rfl) (E6.var (x := 0) rfl (.head _) rfl))
      clear_finds.2.2.1 (controlMut_correct (.ptr m4.next 0 0) pb off (.ptr hb 0 0) st.map.mask)
      ⟨E6.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o3.root 0,
        fun _ _ _ e => by cases e; rw [z3]; simp [LocalTy.size], (own6 E6).1,
        by rw [(own6 E6).2.1]; exact h.fits, by rw [(own6 E6).2.2.1]; exact r8,
        by rw [(own6 E6).2.2.1]; exact h.mask, by show st.map.mask + 8 < 2 ^ 64; omega,
        Or.inr ⟨hb, 0, rfl, (own6 E6).2.2.2.1.1⟩, fun _ _ _ e => by cases e; omega⟩
    rcases r7 with ((_ | _) | _ | _) <;> try exact hp7.elim
    obtain ⟨rp7, rn7, W7⟩ := hp7
    obtain ⟨k7, R7⟩ := g_back rfl ha7
    have E7 := E6.wrote (x := 3) (by simp [hlen]) rfl rfl W7
      [(0, .ptr, .ptr hb 0 0), (8, u64, .int (st.map.mask + 8 : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp7; exact rn7)
    -- `resetControl(...)`, the storage's control bytes.
    obtain ⟨o3', r3a⟩ := E7.cell (x := 3) rfl (bx := m4.next) (by simp [hlen]) (.head _)
    have r3b := (E7.cell (x := 3) rfl (bx := m4.next) (by simp [hlen]) (.tail _ (.head _))).2
    have O7 := own6 E7
    have E7w := E7.widen (rs' := [(.ptr hb 0 0, st.map.mask + 8)]) (own' := fun _ => False) (by simp) (by simp)
    obtain ⟨n8, r8', m8, hp8, ha8⟩ := g_call (P := program) (o := orc) (k := k7) (b := 2) (i := 5) (f := f)
      (dest := none) rfl (g_ops2 (E7w.at (r := 4) (off := 0) rfl (.head _) rfl o3' r3a)
        (E7w.at (r := 4) (off := 8) rfl (.head _) rfl o3' r3b))
      clear_finds.2.2.2.1 (resetControl_grow hb st.map.mask)
      ⟨E7w.inv.fresh, rfl, O7.2.2.2.1, by rw [O7.2.2.2.2.1, sto.size]; omega, by omega⟩
    rcases r8' with ((_ | _) | _ | _) <;> try exact hp8.elim
    obtain ⟨rc8, kp8, own8, fr8, dd8, nx8⟩ := hp8
    obtain ⟨k8, R8⟩ := g_back rfl ha8
    have E8 := E7w.keeps kp8 fr8 dd8 nx8 (Or.inr ⟨_, .head _, Nat.le_refl _⟩)
      (fun pb' po pt e x cs hx hl => by
        cases e
        obtain ⟨bx, t, hl', -⟩ := E7w.loc x cs hx
        rw [hl'] at hl; cases hl
        have := (E7w.below hl').1; omega)
    have m7lt : m.next ≤ m7.next := E7.inv.next
    have rdP8 : ∀ o ty, m8.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun o ty => by
      rw [kp8.read pb o 0 ty (by omega) fun _ _ _ e => by cases e; exact Or.inl (Ne.symm hbp), O7.2.2.1]
    have S8 : StorageAt m8 hb st.map.clear := by
      have hc : st.map.clear = TbcDs.MapM.fresh st.map.mask := by simp [TbcDs.MapM.clear, hM]
      rw [hc]
      refine ⟨own8, by rw [kp8.kind hb (by omega), O7.2.2.2.2.2.1]; exact sto.heap,
        by rw [(kp8.root hb _ (by omega) O7.2.2.2.1.root).2.1, O7.2.2.2.2.1]; exact sto.size, fun i hi => ?_,
        fun i _ k' v' he => by simp [TbcDs.MapM.fresh] at he⟩
      rw [Nat.zero_add, rc8 i hi]
      simp only [TbcDs.MapM.fresh]
      by_cases e : i = st.map.mask
      · rw [ite_eq_left e, ite_eq_left e]; rfl
      · rw [ite_eq_right e, ite_eq_right e]; rfl
    have E8z := (E8.track (z := hb) (fun hm => by have := (E8.inv.above hb (List.mem_append_right _ hm)); omega)
      (by have := E8.inv.next; omega)).track' (z := pb)
      (fun hm => by have := (E8.inv.above pb (List.mem_append_right _ hm)); omega) (by have := E8.inv.next; omega)
    have w64 : (u64 : MemTy).width = 8 := rfl
    -- `dead 3`, `size_ = 0`.
    obtain ⟨m9, s9, E9, -⟩ := g_dead (P := program) (o := orc) (k := k8) (b := 2) (i := 6) (x := 3) E8z rfl
      (by simp [hlen])
    obtain ⟨m10, R10, E10, -⟩ := g_live_assign (P := program) (o := orc) (k := k8) (b := 2) (i := 7) (x := 5)
      (v := .int ((0 : Nat) : Int)) E9 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 0) rfl) rfl
    have rd10 : ∀ o ty, m10.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun o ty => by
      rw [read_of_block_eq (E10.frz pb (by simp)), rdP8]
    have S10 : StorageAt m10 hb st.map.clear := S8.blk (E10.frz hb (by simp))
    have E10w := E10.widen (rs' := [(.ptr hb 0 0, st.map.mask + 8), (.ptr pb off 0, 48)]) (own' := fun _ => False)
      (by simp) (by simp)
    have own10 : m10.Own pb := Mem.Own.of_block_eq (E10.frz pb (by simp)) (kp8.own pb (by omega) O7.1)
    have sz10 : (m10.blocks pb).size = (m.blocks pb).size := by
      rw [E10.frz pb (by simp), (kp8.root pb _ (by omega) O7.1.root).2.1, O7.2.1]
    obtain ⟨m11, s11, E11, own11, sz11, -, rd11, dis11, oth11, -⟩ := g_store_out (P := program) (o := orc) (k := k8)
      (b := 2) (i := 9) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 32) (ty := u64) E10w rfl rfl
      (.head _) rfl own10 hpb (by rw [sz10]; have := h.fits; simp [MemTy.width]; omega)
      (rvalue_use (E10w.var (x := 5) rfl (.head _) rfl)) rfl (.tail _ (.head _))
      (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
    have S11 : StorageAt m11 hb st.map.clear := S10.blk (oth11 hb hbp)
    -- `growth_left_ = growthOf(mask_)`.
    obtain ⟨m12, s12, E12, -⟩ := g_live (P := program) (o := orc) (k := k8) (b := 2) (i := 10) (x := 6) E11 rfl rfl
    have rd12 : ∀ o ty, o + ty.width ≤ off + 32 ∨ off + 40 ≤ o →
        m12.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun o ty d => by
      rw [read_of_block_eq (E12.frz pb (by simp)), dis11 o ty 0 (by rw [w64]; omega), rd10]
    have own12 : m12.Own pb := Mem.Own.of_block_eq (E12.frz pb (by simp)) own11
    obtain ⟨n13, r13, m13, hp13, ha13⟩ := g_call (P := program) (o := orc) (k := k8) (b := 2) (i := 11) (f := f)
      (dest := some (.var 6)) rfl
      (g_ops1 (E12.at (r := 0) (off := 24) rfl (.head _) rfl own12 (by rw [rd12 _ _ (by simp [MemTy.width])]; exact h.mask)))
      clear_finds.2.2.2.2 (growthOf_correct st.map.mask (by omega)) ⟨E12.inv.fresh, rfl⟩
    obtain ⟨rfl, ld13⟩ := retPost_val hp13
    have gW : growthW st.map.mask = st.map.mask - (st.map.mask + 1) / 8 := growthW_eq (by omega)
    obtain ⟨k13, m14, R14, E14, -⟩ := g_backv (E12.loads ld13) rfl ha13 (x := 6) rfl rfl (g_u64 (by omega))
    have lt12 : pb < m12.next := by have := E12.zlt pb (by simp); omega
    have hlt12 : hb < m12.next := by have := E12.zlt hb (by simp); omega
    have S14 : StorageAt m14 hb st.map.clear := ((S11.blk (E12.frz hb (by simp))).loads ld13 hlt12).blk (E14.frz hb (by simp))
    have rd14 : ∀ o ty, m14.read (.ptr pb o 0) ty = m11.read (.ptr pb o 0) ty := fun o ty => by
      rw [read_of_block_eq (E14.frz pb (by simp)), ld13.read pb o 0 ty lt12, read_of_block_eq (E12.frz pb (by simp))]
    have own14 : m14.Own pb := Mem.Own.of_block_eq (E14.frz pb (by simp)) (ld13.own pb lt12 own12)
    have sz14 : (m14.blocks pb).size = (m.blocks pb).size := by
      rw [E14.frz pb (by simp), (ld13.root pb _ lt12 own12.root).2.1, E12.frz pb (by simp), sz11, sz10]
    obtain ⟨m15, s15, E15, -, -, -, rd15, dis15, oth15, -⟩ := g_store_out (P := program) (o := orc) (k := k13)
      (b := 2) (i := 12) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 40) (ty := u64) E14 rfl rfl
      (.head _) rfl own14 hpb (by rw [sz14]; have := h.fits; simp [MemTy.width]; omega)
      (rvalue_use (E14.var (x := 6) rfl (.head _) rfl)) (g_u64 (by omega)) (.tail _ (.head _))
      (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
    have R := ((((((((((R1.trans R2).step s3).trans R4).step s5).trans R6).trans R7).trans R8).step s9).trans R10).step s11
      |>.step s12 |>.trans R14 |>.step s15 |>.step (g_retn rfl))
    refine call_done (r := .ret none) acc R ⟨rfl, rfl⟩ fun gl => ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E15.release (b := 2) (i := 13)
    have bF : ∀ b, b < m.next → (m15.release (F f _ 2 13)).blocks b = m15.blocks b := fun b lt => E15.relLow lt 2 13
    have SF := (S14.blk (oth15 hb hbp)).blk (bF hb hhb)
    -- What the `Map` reads at the end.
    have rF : ∀ o ty, o + ty.width ≤ off + 32 ∨ off + 48 ≤ o → m15.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty :=
      fun o ty d => by rw [dis15 o ty 0 (by rw [w64]; omega), rd14, dis11 o ty 0 (by rw [w64]; omega), rd10]
    have f32 : m15.read (.ptr pb (off + 32) 0) u64 = some (.int ((0 : Nat) : Int)) := by
      rw [dis15 _ _ 0 (by rw [w64]; omega), rd14]; exact rd11
    have f40 : m15.read (.ptr pb (off + 40) 0) u64 = some (.int (TbcDs.MapM.growthOf st.map.mask : Nat)) := by
      rw [rd15]; unfold TbcDs.MapM.growthOf; rw [← gW]
    have rB := fun o ty => read_of_block_eq (bF pb hpb) o 0 ty
    obtain ⟨nh, un, fc, ec, cinv, cprobe⟩ := TbcDs.MapM.clear_rep (start := start st.map.mask) (tag := tag) h.inv h.probe
    have cm : st.map.clear.mask = st.map.mask := TbcDs.MapM.clear_mask _
    have hc : st.map.clear = TbcDs.MapM.fresh st.map.mask := by simp [TbcDs.MapM.clear, hM]
    refine ⟨⟨st.map.clear, 0, TbcDs.MapM.growthOf st.map.mask, st.memory⟩, ⟨?_, ?_, h.apart, ?_, ?_, h.memoryPtr, ?_,
      by rw [rB]; exact f32, by rw [rB]; exact f40, cinv, by rw [cm]; exact cprobe, un, ?_, ?_, fc.symm,
      by rw [hc]; exact TbcDs.MapM.fresh_noSentinel _,
      Or.inr ⟨by rw [cm]; exact h7, ?_, by rw [cm]; exact hpM, hb, hbp, hbg,
        by rw [rB, rF _ _ (by simp [MemTy.width])]; exact r8, by rw [rB, rF _ _ (by simp [MemTy.width]), cm]; exact r16,
        SF⟩⟩, rfl, rfl, rfl, rfl, ⟨?_, freshF, deadF, nextF, fun b' ⟨⟨M', rM, pM⟩, r8'⟩ => ?_⟩⟩
    · exact kF.owned pb hpb id h.own
    · rw [(kF.root pb _ hpb id h.own.root).2.1]; exact h.fits
    · exact life_globalAt_keeps kF gl glt id (fun r hr pb' po pt e => by
        simp at hr; rcases hr with rfl | rfl <;> cases e
        · exact Ne.symm hbg
        · exact fun e' => h.apart e'.symm) h.global
    · rw [rB, rF _ _ (Or.inl (by show off + 8 ≤ off + 32; omega)), ← Nat.add_zero off]; exact h.memory
    · rw [rB, rF _ _ (by simp [MemTy.width]), cm]; exact h.mask
    · intro i _ b' hb'; rw [hc] at hb'; simp only [TbcDs.MapM.fresh] at hb'; split at hb' <;> cases hb'
    · intro i _ k' v' he; rw [hc] at he; simp [TbcDs.MapM.fresh] at he
    · rw [ec hM]; show TbcDs.MapM.growthOf st.map.mask + 1 ≤ st.map.mask; unfold TbcDs.MapM.growthOf; omega
    · exact kF.weaken' (fun r hr => by
        simp at hr; rcases hr with rfl | rfl
        · exact Or.inr fun qb qo qt e => by cases e; exact ⟨⟨st.map.mask, h.mask, by omega⟩, r8⟩
        · exact Or.inl ⟨_, .head _, Within.refl _ _⟩) fun _ h => h.elim
    · rw [rB, rF _ _ (by simp [MemTy.width])] at rM r8'
      exact ⟨⟨M', rM, pM⟩, r8'⟩


/-- `reserve`'s triple, and under an oracle that `Grants` it does not throw where the block of the model's
capacity, `9 * (reserveCap count + 1)` bytes, is within `PTRDIFF_MAX`. -/
theorem reserve_oracle (pb off g : Nat) (st : MapState) (count : Nat) :
    TripleO program reserveFn (ReservePre pb off g st count)
      (fun o m vs r m' => ReservePost pb off g st count m vs r m' ∧
        (9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax → Granted o r)) :=
  reserve_main pb off g st count

theorem reserve_correct (pb off g : Nat) (st : MapState) (count : Nat) :
    Triple program reserveFn (ReservePre pb off g st count) (ReservePost pb off g st count) :=
  (reserve_oracle pb off g st count).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `reserve` returns where the block of the model's capacity
is within `PTRDIFF_MAX`: its exceptions need `malloc`'s null or a count past it. -/
theorem reserve_grants (pb off g : Nat) (st : MapState) (count : Nat) {o : Oracle} (hg : Grants o)
    (small : 9 * (TbcDs.MapM.reserveCap count + 1) ≤ ptrdiffMax) {m : Mem} {vs : List Value} (kk : Nat)
    (h : ReservePre pb off g st count m vs) :
    ∃ n, (program.run o n (reserveFn.call m vs kk)).Ends (.ret none) := by
  obtain ⟨n, r, e, p, gr⟩ := reserve_oracle pb off g st count o m vs kk h
  match r, e, p, gr with
  | .ret none, e, _, _ => exact ⟨n, e⟩
  | .ret (some _), _, p, _ => exact p.elim
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr small hg x)


/-- `assign`'s triple, and under an oracle that `Grants` it does not throw where the doubled storage,
`18 * (mask + 1)` bytes, is within `PTRDIFF_MAX`. -/
theorem assign_oracle (pb off g : Nat) (st : MapState) (k v : Int) :
    TripleO program assignFn (InsertAnyPre pb off g st k v)
      (fun o m vs r m' => AssignPost pb off g st k v m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) :=
  assign_gen pb off g st k v fun _ _ kp vp => add_grow_strong (grow_fresh grow_oracle) pb off g st kp vp k v

theorem assign_correct (pb off g : Nat) (st : MapState) (k v : Int) :
    Triple program assignFn (InsertAnyPre pb off g st k v) (AssignPost pb off g st k v) :=
  (assign_oracle pb off g st k v).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `assign` returns where the doubled storage is within
`PTRDIFF_MAX`: its exception needs `malloc`'s null. -/
theorem assign_grants (pb off g : Nat) (st : MapState) (k v : Int) {o : Oracle} (hg : Grants o)
    (small : 18 * (st.map.mask + 1) ≤ ptrdiffMax) {m : Mem} {vs : List Value} (kk : Nat)
    (h : InsertAnyPre pb off g st k v m vs) :
    ∃ n w, (program.run o n (assignFn.call m vs kk)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := assign_oracle pb off g st k v o m vs kk h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr small hg x)

/-- A new key's `insert` with a slot to spare keeps the storage and does not lower `size_ + growth_left_`: so after
`reserve(count)`, which leaves `count ≤ size_ + growth_left_`, a map of fewer than `count` entries has a slot to
spare, and each new key's `insert` up to `count` entries stays in that storage. -/
theorem insert_room_keeps_growth {pb off g : Nat} {st : MapState} {k v : Int} {m m' : Mem} {vs : List Value}
    (h : InsertPost pb off g st k v m vs (.ret (some (.int 1))) m') (room : 0 < st.growth) :
    ∃ st', MapAt m' pb off g st' ∧ st.size + st.growth ≤ st'.size + st'.growth ∧ MapFrame m m' pb off := by
  obtain ⟨st', hm', -, ⟨e, -⟩ | ⟨-, -, hsz, -, F, -, had⟩⟩ := h
  · cases e
  · obtain ⟨_, _, -, -, -, hg⟩ := had room
    exact ⟨st', hm', by rw [hsz, hg]; split <;> omega, F room⟩

/-- The move constructor: `this` holds `other`'s map in `other`'s storage, and `other` the empty map. -/
theorem moveCtor_correct (pb off ob ooff g : Nat) (st : MapState) :
    Triple program MapFn_2 (MoveCtorPre pb off ob ooff g st) (MoveCtorPost pb off ob ooff g st) :=
  moveCtor_main pb off ob ooff g st

end TbcHeap.Lowered.MapMore
