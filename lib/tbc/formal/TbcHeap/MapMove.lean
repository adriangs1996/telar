import TbcHeap.MapMore
import TbcHeap.MapClone
import TbcDs.MapMove

/-!
# `ds::Map`'s move assignment, `operator=(Map&&)`

The triple of `Map<int, int, SystemAllocator, KeyBits>::operator=(Map&&)` (`operator_Fn_3` of
`TbcHeap/Lowered/MapInt.lean`, run as `program`), against `TbcDs/MapMove.lean`'s `MoveAssign`. The C++
(lib/base/ds/ds.cppm) has three paths:

- self-assignment, `this == &other`: it returns `this` and only loads;
- the same allocator, `memory_ == other.memory_`: `release()`, then `control_`, `entries_`, `mask_`, `size_` and
  `growth_left_` taken from `other` by `std::exchange`, as the move constructor does (`mv_same`);
- another allocator: `clear()`, `reserve(other.size_)`, a loop over `other`'s `mask_` slots that `add`s the key and
  the value of each full one, hashed, into `this`, and `other.release()` (`mv_diff`). Only `reserve` allocates, and
  throws `std::bad_alloc` when `malloc` refuses the block; its `std::bad_array_new_length` cannot happen, as
  `other.size_` is below `2^59` (`MapAt.size_lt`, `reserveCap_small`).

`move_oracle`, `move_correct`, `move_grants`: `MovePre` takes the two `Map`s, their allocators objects (so that
`==` of the two pointers is defined, `AllocAt`), and either one `Map` or two apart (`Apart2`); `MovePost` says what
each path leaves, below.

The proof uses two callees' postconditions that state what they leave: `MapLife.life_release_correct`'s, with
the empty `Map` it leaves, which the same allocator's path and `other` need, and `MapUpdate.add_room_grow`'s, `add`
with room and the `growth_left_` it leaves: at most one less, which keeps the room `reserve` made, so that no `add`
of the loop grows. The loop's invariant, `LoopAt` and `Twin`: after the slots below `j`, `this` holds `other`'s
entries of the full slots below `j` (`TbcDs.MapM.HoldsBelow`), as many (`fullBelow`), with room for the rest
(`size + growth ≥ other.size`), in the storage `reserve` left; `other` as it was.

The frames are stepped with the kits of `MapUpdate.lean` (`FS`) and `MapGrow.lean` (`Env`); the exchanges'
triples are `MapMore.lean`'s.
-/

namespace TbcHeap.Lowered.MapMove

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)
open TbcHeap.Flow
open TbcHeap.Lowered.MapInt
open TbcHeap.Lowered.MapClone (g_le32)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## What the move assignment needs and gives -/

/-- `memory_` of the `Map` at `off` of `pb` points inside a live block, at `ab`, `ao`: an allocator is an
object, so `==` of two is defined. -/
def AllocAt (m : Mem) (pb off ab ao : Nat) : Prop :=
  ∃ t, m.read (.ptr pb off 0) .ptr = some (.ptr ab ao t) ∧ (m.blocks ab).alive = true ∧ ao < (m.blocks ab).size

/-- Two `Map`s apart, as two objects are: their 48 bytes do not overlap, neither's storage is the other's
block, and their storages are two blocks. -/
def Apart2 (m : Mem) (pb off ob ooff : Nat) : Prop :=
  (pb ≠ ob ∨ off + 48 ≤ ooff ∨ ooff + 48 ≤ off) ∧ (∀ hb, Storage m pb off hb → hb ≠ ob) ∧
    (∀ hb, Storage m ob ooff hb → hb ≠ pb) ∧ ∀ hb hb', Storage m pb off hb → Storage m ob ooff hb' → hb ≠ hb'

/-- What `operator=(Map&&)` needs: a fresh memory; `this` and `other` designating `Map`s, whose allocators,
at `ab`, `ao` and `ab'`, `ao'`, are objects; and either the same `Map`, or two apart. -/
def MovePre (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .ptr ob ooff 0] ∧ MapAt m pb off g st ∧ MapAt m ob ooff g so ∧
    AllocAt m pb off ab ao ∧ AllocAt m ob ooff ab' ao' ∧ ((pb = ob ∧ off = ooff) ∨ Apart2 m pb off ob ooff)

/-- On a return, `this`. Assigned to itself it only loaded. Otherwise `this` holds `other`'s entries, as many,
with its own allocator, as `TbcDs.MapM.MoveAssign` says with the same allocator or another, and `other` the
empty map with its allocator; below the call nothing changed but their 48 bytes and the storage they had.
With the same allocator `this` is `other`'s map, counts and storage, its own storage freed, and nothing is
allocated. With another, `other`'s storage is freed; where `this`'s storage, cleared, has room for
`other`'s entries (`growthOf mask`), it keeps it and nothing is allocated; else its old storage is freed and
its new one, a block from `m.next` on, is the only one alive from there. Only with another allocator and no
room does it unwind: `reserve`'s `std::bad_alloc` on `malloc`'s null, with `this` cleared in the storage it
had, `other` as it was, and nothing allocated. It never traps. -/
def MovePost (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret (some r), m' => r = .ptr pb off 0 ∧ m'.Fresh ∧ m.next ≤ m'.next ∧
      ((pb = ob ∧ off = ooff ∧ Loads m m') ∨
       (¬(pb = ob ∧ off = ooff) ∧ ∃ st', MapAt m' pb off g st' ∧ MapAt m' ob ooff g (emptyState so.memory) ∧
        st'.memory = st.memory ∧ st'.size = so.size ∧
        TbcDs.MapM.MoveAssign (decide (ab = ab' ∧ ao = ao')) so.map st'.map TbcDs.MapM.empty ∧
        KeepsOut m.next m m' [(.ptr pb off 0, 48), (.ptr ob ooff 0, 48)]
          (fun b => Storage m pb off b ∨ Storage m ob ooff b) ∧
        (ab = ab' ∧ ao = ao' → st' = { so with memory := st.memory } ∧
          (∀ hb, Storage m pb off hb → (m'.blocks hb).alive = false) ∧
          (∀ hb, Storage m' pb off hb ↔ Storage m ob ooff hb) ∧ m'.DeadFrom m.next) ∧
        (¬(ab = ab' ∧ ao = ao') → (∀ hb, Storage m ob ooff hb → (m'.blocks hb).alive = false) ∧
          (so.size ≤ TbcDs.MapM.growthOf st.map.mask →
            (∀ hb, Storage m' pb off hb ↔ Storage m pb off hb) ∧ m'.DeadFrom m.next) ∧
          (TbcDs.MapM.growthOf st.map.mask < so.size → (∀ hb, Storage m pb off hb → (m'.blocks hb).alive = false) ∧
            (∀ hb, Storage m' pb off hb → m.next ≤ hb) ∧
            ∀ b, m.next ≤ b → (m'.blocks b).alive = true → Storage m' pb off b))))
  | .unwind e, m' => ¬(pb = ob ∧ off = ooff) ∧ ¬(ab = ab' ∧ ao = ao') ∧
      TbcDs.MapM.growthOf st.map.mask < so.size ∧ e = "std::bad_alloc" ∧
      (∃ st1, MapAt m' pb off g st1 ∧ st1.memory = st.memory ∧ st1.map = st.map.clear ∧ st1.size = 0 ∧
        st1.growth = TbcDs.MapM.growthOf st.map.mask ∧ ∀ hb, Storage m' pb off hb ↔ Storage m pb off hb) ∧
      MapAt m' ob ooff g so ∧ KeepsOut m.next m m' [(.ptr pb off 0, 48)] (Storage m pb off) ∧ m'.Fresh ∧
      m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-! ## Frames across calls that write the objects -/

/-- A `KeepsOut` whose owned blocks below `N` are owned blocks of another. -/
private theorem _root_.TbcHeap.KeepsOut.lowOwn {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own own' : Nat → Prop}
    (k : KeepsOut N m m' rs own') (ho : ∀ b, b < N → own' b → own b) : KeepsOut N m m' rs own :=
  ⟨fun b off t ty lt no out => k.read b off t ty lt (fun h => no (ho b lt h)) out,
   fun b off t lt no ap c => k.can b off t lt (fun h => no (ho b lt h)) ap c,
   fun b k' lt no r => k.root b k' lt (fun h => no (ho b lt h)) r,
   fun b lt no o => k.owned b lt (fun h => no (ho b lt h)) o, k.dead, k.kind⟩

/-- A call that wrote within the frame's objects and owned blocks, and blocks none of its locals is: the
frame, `mz` refreshed, forgetting what it kept of other blocks. -/
private theorem _root_.TbcHeap.Lowered.MapInt.Env.callK {f : Func} {m0 m mz m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {rs' : List (Value × Nat)} {o' : Nat → Prop}
    (k : KeepsOut m.next m m' rs' o') (hr : ∀ r ∈ rs', ∃ r' ∈ rs, Within r.1 r.2 r'.1 r'.2)
    (ho : ∀ b, b < m0.next → o' b → own b) (hl : ∀ b ∈ L, ¬ o' b ∧ ∀ r ∈ rs', Apart r.1 b)
    (fresh : m'.Fresh) (dead : m'.DeadFrom m.next) (next : m.next ≤ m'.next) : Env f m0 rs own H Z m' m' L σ := by
  have K : KeepsOut m0.next m m' rs own :=
    (KeepsOut.lowOwn (k.mono (by have := E.inv.next; omega)) ho).weaken' (fun r hr' => Or.inl (hr r hr')) fun _ h => h
  have I := E.inv.call' K (fun b lt d => k.dead b lt d) dead fresh next
  refine ⟨I, E.nodup, E.apart, E.zap, (fun z hz => by have := E.zlt z hz; omega), (fun _ _ => rfl), E.len,
    fun x cs hx => ?_⟩
  obtain ⟨bx, t, hl', ht, ow, sz, rd⟩ := E.loc x cs hx
  have hb := E.below hl'
  obtain ⟨no, ap⟩ := hl bx (List.mem_of_getElem? hl')
  refine ⟨bx, t, hl', ht, k.owned bx hb.2 no ow, by rw [(k.root bx _ hb.2 no ow.root).2.1]; exact sz, fun c hc => ?_⟩
  rw [k.read bx c.1 0 c.2.1 hb.2 no fun r hr' pb po pt e => Or.inl (ap r hr' pb po pt e)]
  exact rd c hc

/-- The `Map` in a memory where its 48 bytes read the same, its block is reached only through its root and
of its size, and the global's block and its storage are the `Same`. -/
private theorem _root_.TbcHeap.Lowered.MapInt.MapAt.part {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st)
    (rp : ∀ o ty, off ≤ o → o + ty.width ≤ off + 48 → m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty)
    (op : m'.Own pb) (zp : (m'.blocks pb).size = (m.blocks pb).size)
    (sg : Same m m' g) (sh : ∀ hb, Storage m pb off hb → Same m m' hb) (e : m'.globals = m.globals) :
    MapAt m' pb off g st := by
  have w8 : MemTy.ptr.width = 8 := rfl
  have w64 : (u64 : MemTy).width = 8 := rfl
  have r0 := rp off .ptr (Nat.le_refl _) (by rw [w8]; omega)
  have r8 := rp (off + 8) .ptr (by omega) (by rw [w8]; omega)
  have r16 := rp (off + 16) .ptr (by omega) (by rw [w8]; omega)
  have r24 := rp (off + 24) u64 (by omega) (by rw [w64]; omega)
  have r32 := rp (off + 32) u64 (by omega) (by rw [w64]; omega)
  have r40 := rp (off + 40) u64 (by omega) (by rw [w64]; omega)
  refine ⟨op, by rw [zp]; exact h.fits, h.apart, h.global.same sg e, by rw [r0]; exact h.memory, h.memoryPtr,
    by rw [r24]; exact h.mask, by rw [r32]; exact h.size, by rw [r40]; exact h.growth, h.inv, h.probe, h.unique,
    h.bits, h.keys, h.count, h.noSentinel, ?_⟩
  rcases h.storage with ⟨h0, hg0, c8, c16, ct, en⟩ | ⟨h7, hr, hp, hb, n1, n2, c8, c16, sto⟩
  · exact Or.inl ⟨h0, hg0, by rw [r8]; exact c8, by rw [r16]; exact c16, ct.same sg, en⟩
  · have shb := sh hb ⟨⟨_, h.mask, by omega⟩, c8⟩
    exact Or.inr ⟨h7, hr, hp, hb, n1, n2, by rw [r8]; exact c8, by rw [r16]; exact c16, sto.same shb⟩

/-- Storage is the block `control_` points to while `mask_` is not 0: two memories that read the two fields
the same hold the same storage. -/
private theorem _root_.TbcHeap.Lowered.MapInt.Storage.of_reads {m m' : Mem} {pb off hb : Nat} (hs : Storage m pb off hb)
    (r24 : m'.read (.ptr pb (off + 24) 0) u64 = m.read (.ptr pb (off + 24) 0) u64)
    (r8 : m'.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr) : Storage m' pb off hb := by
  obtain ⟨⟨M, rM, pM⟩, c8⟩ := hs
  exact ⟨⟨M, by rw [r24]; exact rM, pM⟩, by rw [r8]; exact c8⟩

/-! ## One field's exchange -/

/-- What one field's exchange leaves, from `S` to `M`: `this`'s field `+k` holds `old`, `other`'s `new`, and
every other byte of the two blocks reads as it did. -/
structure Ph (S M : Mem) (pb off ob ooff k : Nat) (fty : MemTy) (old new : Value) : Prop where
  rd : ∀ b o ty, (b = pb ∨ b = ob) → (b ≠ pb ∨ o + ty.width ≤ off + k ∨ off + k + 8 ≤ o) →
    (b ≠ ob ∨ o + ty.width ≤ ooff + k ∨ ooff + k + 8 ≤ o) → M.read (.ptr b o 0) ty = S.read (.ptr b o 0) ty
  cp : M.read (.ptr pb (off + k) 0) fty = some old
  co : M.read (.ptr ob (ooff + k) 0) fty = some new
  op : M.Own pb
  zp : (M.blocks pb).size = (S.blocks pb).size
  oo : M.Own ob
  zo : (M.blocks ob).size = (S.blocks ob).size

/-- The exchange of field `+k`: `std::exchange` writes `other`'s 8 bytes (`mC` to `mX`), the frame takes
the value back (`mD`), stores it into `this`'s field (`mE`) and ends a local (`mF`). -/
theorem ph_mk {S mC mX mD mE mF : Mem} {pb off ob ooff k : Nat} {fty : MemTy} {old new : Value}
    (dj : pb ≠ ob ∨ off + 48 ≤ ooff ∨ ooff + 48 ≤ off) (wf : fty.width = 8)
    (gC : mC.blocks pb = S.blocks pb) (fC : mC.blocks ob = S.blocks ob)
    (WX : Writes mC mX (.ptr ob (ooff + k) 0) 8) (ltp : pb < mC.next) (lto : ob < mC.next)
    (ownCp : mC.Own pb) (ownCo : mC.Own ob)
    (rdX : mX.read (.ptr ob (ooff + k) 0) fty = some new)
    (fDp : mD.blocks pb = mX.blocks pb) (fDo : mD.blocks ob = mX.blocks ob)
    (opE : mE.Own pb) (zpE : (mE.blocks pb).size = (mD.blocks pb).size)
    (rdE : mE.read (.ptr pb (off + k) 0) fty = some old)
    (disE : ∀ off' ty' tg, off' + ty'.width ≤ off + k ∨ off + k + fty.width ≤ off' →
      mE.read (.ptr pb off' tg) ty' = mD.read (.ptr pb off' tg) ty')
    (othE : ∀ b', b' ≠ pb → mE.blocks b' = mD.blocks b')
    (fFp : mF.blocks pb = mE.blocks pb) (fFo : mF.blocks ob = mE.blocks ob) :
    Ph S mF pb off ob ooff k fty old new := by
  have rdC : ∀ b o ty, (b = pb ∨ b = ob) → (b ≠ ob ∨ o + ty.width ≤ ooff + k ∨ ooff + k + 8 ≤ o) →
      mD.read (.ptr b o 0) ty = S.read (.ptr b o 0) ty := fun b o ty hb h2 => by
    have lt : b < mC.next := by rcases hb with rfl | rfl <;> assumption
    have eD : mD.blocks b = mX.blocks b := by rcases hb with rfl | rfl <;> assumption
    have eC : mC.blocks b = S.blocks b := by rcases hb with rfl | rfl <;> assumption
    rw [read_of_block_eq eD, WX.keeps.read b o 0 ty lt (fun _ _ _ e => by
      cases e; rcases h2 with h2 | h2
      · exact Or.inl h2
      · exact Or.inr h2), read_of_block_eq eC]
  have rdE' : ∀ b o ty, (b = pb ∨ b = ob) → (b ≠ pb ∨ o + ty.width ≤ off + k ∨ off + k + 8 ≤ o) →
      mE.read (.ptr b o 0) ty = mD.read (.ptr b o 0) ty := fun b o ty hb h1 => by
    by_cases e : b = pb
    · subst e; exact disE o ty 0 (by rw [wf]; rcases h1 with h1 | h1; exact absurd rfl h1; exact h1)
    · exact read_of_block_eq (othE b e) o 0 ty
  have eF : ∀ b, (b = pb ∨ b = ob) → mF.blocks b = mE.blocks b := fun b hb => by
    rcases hb with rfl | rfl <;> assumption
  have ownX : mX.Own ob := WX.keeps.own ob lto ownCo
  have szX : (mX.blocks ob).size = (mC.blocks ob).size := (WX.keeps.root ob _ lto ownCo.root).2.1
  refine ⟨fun b o ty hb h1 h2 => by rw [read_of_block_eq (eF b hb), rdE' b o ty hb h1, rdC b o ty hb h2],
    by rw [read_of_block_eq fFp]; exact rdE, ?_, Mem.Own.of_block_eq fFp opE, ?_, ?_, ?_⟩
  · rw [read_of_block_eq fFo, rdE' ob _ fty (Or.inr rfl) (by
      by_cases e : ob = pb
      · subst e; right; rw [wf]; rcases dj with dj | dj; exact absurd rfl dj; omega
      · exact Or.inl e), read_of_block_eq fDo]
    exact rdX
  · rw [fFp, zpE, fDp, (WX.keeps.root pb _ ltp ownCp.root).2.1, gC]
  · refine Mem.Own.of_block_eq fFo ?_
    by_cases e : ob = pb
    · subst e; exact opE
    · exact Mem.Own.of_block_eq ((othE ob e).trans fDo) ownX
  · rw [fFo]
    by_cases e : ob = pb
    · subst e; rw [zpE, fDo, szX, fC]
    · rw [othE ob e, fDo, szX, fC]


/-- The locals a path of `operator=(Map&&)` starts from: `this` and `other`, its parameters. -/
def σ01 (pb off ob ooff : Nat) : Nat → Option Cells := fun x =>
  if x = 0 then some [(0, .ptr, .ptr pb off 0)] else if x = 1 then some [(0, .ptr, .ptr ob ooff 0)] else none

/-- A `Map`'s storage is a block of its own, neither the `Map`'s nor the global's, below `m.next`. -/
private theorem _root_.TbcHeap.Lowered.MapInt.MapAt.storage_ne {m : Mem} {pb off g hb : Nat} {st : MapState} (h : MapAt m pb off g st) (fresh : m.Fresh)
    (hs : Storage m pb off hb) : hb ≠ pb ∧ hb ≠ g ∧ hb < m.next := by
  obtain ⟨⟨M, hM, pos⟩, r8⟩ := hs
  rcases h.storage with ⟨h0, -, -, -, -, -⟩ | ⟨-, -, -, hb', n1, n2, r8', -, sto⟩
  · rw [h.mask] at hM; cases hM; omega
  · rw [r8'] at r8; cases r8; exact ⟨n1, n2, own_lt sto.own fresh⟩


/-- The objects the same-allocator path writes: `this`'s 48 bytes and `other`'s five fields after `memory_`. -/
def RSs (pb off ob ooff : Nat) : List (Value × Nat) :=
  [(.ptr pb off 0, 48), (.ptr ob (ooff + 8) 0, 8), (.ptr ob (ooff + 16) 0, 8), (.ptr ob (ooff + 24) 0, 8),
    (.ptr ob (ooff + 32) 0, 8), (.ptr ob (ooff + 40) 0, 8)]

set_option maxHeartbeats 4000000 in
/-- The same-allocator path's return: what the fields read gives the two `Map`s and the frame. -/
theorem ms_fin {pb off ob ooff g ab ao ab' ao' : Nat} {st so : MapState} {m mS5 mz : Mem} {L Z : List Nat}
    {σ : Nat → Option Cells} {cP eP : Value}
    (fresh : m.Fresh) (h : MapAt m pb off g st) (h' : MapAt m ob ooff g so)
    (so' : ∀ hb, Storage m ob ooff hb → hb ≠ pb)
    (ss : ∀ hb hb', Storage m pb off hb → Storage m ob ooff hb' → hb ≠ hb')
    (self : ¬(pb = ob ∧ off = ooff)) (same : ab = ab' ∧ ao = ao')
    (r8 : m.read (.ptr ob (ooff + 8) 0) .ptr = some cP) (r16 : m.read (.ptr ob (ooff + 16) 0) .ptr = some eP)
    (E5 : Env operator_Fn_3 m (RSs pb off ob ooff) (Storage m pb off) [] Z mz mS5 L σ)
    (gl : mS5.globals = m.globals)
    (PB5 : mS5.Own pb ∧ (mS5.blocks pb).size = (m.blocks pb).size)
    (OB5 : mS5.Own ob ∧ (mS5.blocks ob).size = (m.blocks ob).size)
    (t0 : mS5.read (.ptr pb off 0) .ptr = some st.memory) (t8 : mS5.read (.ptr pb (off + 8) 0) .ptr = some cP)
    (t16 : mS5.read (.ptr pb (off + 16) 0) .ptr = some eP)
    (t24 : mS5.read (.ptr pb (off + 24) 0) u64 = some (.int (so.map.mask : Nat)))
    (t32 : mS5.read (.ptr pb (off + 32) 0) u64 = some (.int (so.size : Nat)))
    (t40 : mS5.read (.ptr pb (off + 40) 0) u64 = some (.int (so.growth : Nat)))
    (o0 : mS5.read (.ptr ob ooff 0) .ptr = some so.memory) (o8 : mS5.read (.ptr ob (ooff + 8) 0) .ptr = some (.ptr g 0 0))
    (o16 : mS5.read (.ptr ob (ooff + 16) 0) .ptr = some .null) (o24 : mS5.read (.ptr ob (ooff + 24) 0) u64 = some (.int 0))
    (o32 : mS5.read (.ptr ob (ooff + 32) 0) u64 = some (.int 0)) (o40 : mS5.read (.ptr ob (ooff + 40) 0) u64 = some (.int 0))
    (DT : ∀ b, Storage m pb off b → (mS5.blocks b).alive = false) :
    MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] (.ret (some (.ptr pb off 0)))
      (mS5.release (F operator_Fn_3 L 3 43)) := by
  have plt : pb < m.next := own_lt h.own fresh
  have olt : ob < m.next := own_lt h'.own fresh
  have glt : g < m.next := own_lt h'.global.2.1 fresh
  have hgo : g ≠ ob := fun e => h'.apart e.symm
  have hgp : g ≠ pb := fun e => h.apart e.symm
  obtain ⟨kF, freshF, deadF, nextF⟩ := E5.release (b := 3) (i := 43)
  generalize hMF : mS5.release (F operator_Fn_3 L 3 43) = MF at kF freshF deadF nextF
  have bF : ∀ b, b < m.next → MF.blocks b = mS5.blocks b := fun b lt => by rw [← hMF]; exact E5.relLow lt 3 43
  have rB := fun b (lt : b < m.next) o ty => read_of_block_eq (bF b lt) o 0 ty
  have apg : ∀ r ∈ RSs pb off ob ooff, Apart r.1 g := fun r hr pb' po pt e => by
    simp [RSs] at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl <;> cases e
    · exact hgp
    all_goals exact hgo
  have nsg : ¬Storage m pb off g := fun hs => (h.storage_ne fresh hs).2.1 rfl
  have gF : MF.globals = m.globals := by rw [← hMF]; exact gl
  have GLF : GlobalAt empty_groupGlobal MF g := life_globalAt_keeps kF gF glt nsg apg h'.global
  have far : ∀ b o ty, b < m.next → b ≠ pb → b ≠ ob → ¬Storage m pb off b →
      MF.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty := fun b o ty lt n1 n2 n3 =>
    kF.read b o 0 ty lt n3 fun r hr pb' po pt e => by
      simp [RSs] at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl <;> cases e
      · exact Or.inl n1
      all_goals exact Or.inl n2
  have stoF : ∀ hb (s : TbcDs.MapM Int Int), StorageAt m hb s → hb ≠ pb → hb ≠ ob → ¬Storage m pb off hb →
      StorageAt MF hb s := fun hb s S n1 n2 n3 => by
    have hlt := own_lt S.own fresh
    exact ⟨kF.owned hb hlt n3 S.own, by rw [kF.kind hb hlt]; exact S.heap,
      by rw [(kF.root hb _ hlt n3 S.own.root).2.1]; exact S.size,
      fun i hi => by rw [far hb _ _ hlt n1 n2 n3]; exact S.ctrl i hi,
      fun i hi k' v' he => by rw [far hb _ _ hlt n1 n2 n3, far hb _ _ hlt n1 n2 n3]; exact S.entries i hi k' v' he⟩
  obtain ⟨einv, eprobe, euniq, ecount⟩ := emptyState_inv so.memory
  have hst' : MapAt MF pb off g { so with memory := st.memory } := by
    refine ⟨Mem.Own.of_block_eq (bF pb plt) PB5.1, by rw [bF pb plt, PB5.2]; exact h.fits, h.apart, GLF,
      by rw [rB pb plt]; exact t0, h.memoryPtr, by rw [rB pb plt]; exact t24, by rw [rB pb plt]; exact t32,
      by rw [rB pb plt]; exact t40, h'.inv, h'.probe, h'.unique, h'.bits, h'.keys, h'.count, h'.noSentinel, ?_⟩
    rcases h'.storage with ⟨h0, h1, r8', r16', ctl, ent⟩ | ⟨h7, hg, hp, hb, n1, n2, r8', r16', sto⟩
    · rw [r8'] at r8; cases r8
      rw [r16'] at r16; cases r16
      exact Or.inl ⟨h0, h1, by rw [rB pb plt]; exact t8, by rw [rB pb plt]; exact t16,
        fun i hi => by rw [far g _ _ glt hgp hgo nsg]; exact ctl i hi, ent⟩
    · rw [r8'] at r8; cases r8
      rw [r16'] at r16; cases r16
      have hso : Storage m ob ooff hb := ⟨⟨so.map.mask, h'.mask, by omega⟩, r8'⟩
      have hpb : hb ≠ pb := so' hb hso
      have nsh : ¬Storage m pb off hb := fun hs => ss hb hb hs hso rfl
      exact Or.inr ⟨h7, hg, hp, hb, hpb, n2, by rw [rB pb plt]; exact t8, by rw [rB pb plt]; exact t16,
        stoF hb so.map sto hpb n1 nsh⟩
  have hoF : MapAt MF ob ooff g (emptyState so.memory) :=
    ⟨Mem.Own.of_block_eq (bF ob olt) OB5.1, by rw [bF ob olt, OB5.2]; exact h'.fits, h'.apart, GLF,
      by rw [rB ob olt]; exact o0, h'.memoryPtr, by rw [rB ob olt]; exact o24, by rw [rB ob olt]; exact o32,
      by rw [rB ob olt]; exact o40, einv, eprobe, euniq, life_emptyGroup_bits so.memory,
      fun i hi => absurd hi (Nat.not_lt_zero _), ecount, fun i hi => absurd hi (Nat.not_lt_zero _),
      Or.inl ⟨rfl, rfl, by rw [rB ob olt]; exact o8, by rw [rB ob olt]; exact o16,
        fun i hi => by rw [Nat.zero_add]; exact GLF.emptyGroup i hi, fun _ => rfl⟩⟩
  refine ⟨rfl, freshF, nextF, Or.inr ⟨self, { so with memory := st.memory }, hst', hoF, rfl, rfl,
    by rw [decide_eq_true same]; exact TbcDs.MapM.moveAssign_same so.map, ?_,
    fun _ => ⟨rfl, fun hb hs => by rw [bF hb (h.storage_ne fresh hs).2.2]; exact DT hb hs,
      fun hb => ⟨fun ⟨⟨M, rM, pM⟩, r8'⟩ => ?_, fun ⟨⟨M, rM, pM⟩, r8'⟩ => ?_⟩, deadF⟩,
    fun hn => absurd same hn⟩⟩
  · refine kF.weaken' (fun r hr => Or.inl ?_) fun b o => Or.inl o
    simp [RSs] at hr
    rcases hr with rfl | rfl | rfl | rfl | rfl | rfl
    · exact ⟨_, List.mem_cons_self, Within.refl _ _⟩
    all_goals exact ⟨_, List.mem_cons_of_mem _ List.mem_cons_self, fun _ _ _ e => by
      cases e; exact ⟨ooff, 0, rfl, by omega, by omega⟩⟩
  · rw [rB pb plt, t24] at rM
    rw [rB pb plt, t8] at r8'
    exact ⟨⟨M, by rw [h'.mask]; exact rM, pM⟩, by rw [r8]; exact r8'⟩
  · rw [h'.mask] at rM
    rw [r8] at r8'
    exact ⟨⟨M, by rw [rB pb plt, t24]; exact rM, pM⟩, by rw [rB pb plt, t8]; exact r8'⟩

set_option maxHeartbeats 16000000 in
/-- The same allocator: `release()`, then `control_`, `entries_`, `mask_`, `size_` and `growth_left_` taken by
`std::exchange`, as the move constructor does. -/
theorem mv_same {pb off ob ooff g ab ao ab' ao' : Nat} {st so : MapState} {m M mz : Mem} {L : List Nat}
    {k1 k : Nat} (orc : Oracle) (fresh : m.Fresh) (h : MapAt m pb off g st) (h' : MapAt m ob ooff g so)
    (ap : Apart2 m pb off ob ooff) (self : ¬(pb = ob ∧ off = ooff)) (same : ab = ab' ∧ ao = ao')
    (acc : operator_Fn_3.accepts [.ptr pb off 0, .ptr ob ooff 0] = true)
    (RIn : Reach program orc (St (m.allocLocals operator_Fn_3.locals [.ptr pb off 0, .ptr ob ooff 0]).1 k
      (F operator_Fn_3 (List.range' m.next operator_Fn_3.locals.length) 0 0)) (St M k1 (F operator_Fn_3 L 3 0)))
    (E : Env operator_Fn_3 m [] (fun _ => False) [] [] mz M L (σ01 pb off ob ooff)) :
    ∃ n r, (program.run orc n (operator_Fn_3.call m [.ptr pb off 0, .ptr ob ooff 0] k)).Ends r ∧
      (MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r
          (program.run orc n (operator_Fn_3.call m [.ptr pb off 0, .ptr ob ooff 0] k)).mem ∧
        (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) := by
  obtain ⟨dj, sp, so', ss⟩ := ap
  have plt : pb < m.next := own_lt h.own fresh
  have olt : ob < m.next := own_lt h'.own fresh
  have glt : g < m.next := own_lt h'.global.2.1 fresh
  have hgo : g ≠ ob := fun e => h'.apart e.symm
  have hgp : g ≠ pb := fun e => h.apart e.symm
  have ofit := h'.fits
  have hlen : operator_Fn_3.locals.length = 35 := rfl
  have hL : L.length = 35 := E.len
  have fitp := h.fits
  have w64 : (u64 : MemTy).width = 8 := rfl
  have w8 : MemTy.ptr.width = 8 := rfl
  have djL : ∀ o (ty : MemTy) kk, ooff ≤ o → o + ty.width ≤ ooff + 48 → kk + 8 ≤ 48 →
      (ob ≠ pb ∨ o + ty.width ≤ off + kk ∨ off + kk + 8 ≤ o) := fun o ty kk h1 h2 h3 => by
    rcases dj with d | d | d
    · exact Or.inl (Ne.symm d)
    · right; right; omega
    · right; left; omega
  have djR : ∀ o (ty : MemTy) kk, off ≤ o → o + ty.width ≤ off + 48 → kk + 8 ≤ 48 →
      (pb ≠ ob ∨ o + ty.width ≤ ooff + kk ∨ ooff + kk + 8 ≤ o) := fun o ty kk h1 h2 h3 => by
    rcases dj with d | d | d
    · exact Or.inl d
    · right; left; omega
    · right; right; omega
  let rs : List (Value × Nat) := RSs pb off ob ooff
  have apg : ∀ r ∈ rs, Apart r.1 g := fun r hr pb' po pt e => by
    simp [rs, RSs] at hr; rcases hr with rfl | rfl | rfl | rfl | rfl | rfl <;> cases e
    · exact hgp
    all_goals exact hgo
  have M60 : so.map.mask < 2 ^ 60 := h'.locMaskLt
  -- `other`'s control and entries.
  obtain ⟨cP, eP, r8, r16, aC, aE⟩ : ∃ cP eP, m.read (.ptr ob (ooff + 8) 0) .ptr = some cP ∧
      m.read (.ptr ob (ooff + 16) 0) .ptr = some eP ∧ MemTy.ptr.admits cP = true ∧ MemTy.ptr.admits eP = true := by
    rcases h'.storage with ⟨-, -, r8, r16, -⟩ | ⟨-, -, -, hb, -, -, r8, r16, -⟩
    · exact ⟨_, _, r8, r16, rfl, rfl⟩
    · exact ⟨_, _, r8, r16, rfl, rfl⟩
  -- `this`'s storage, if any: the block `hbT`.
  obtain ⟨hbT, hTp, hTlt, hTs⟩ : ∃ hbT, hbT ≠ pb ∧ hbT < m.next ∧ ∀ b, Storage m pb off b → b = hbT := by
    rcases h.storage with ⟨h0, -⟩ | ⟨-, -, -, hb, n1, -, r8', -, sto⟩
    · exact ⟨g, hgp, glt, fun b ⟨⟨M', rM, pM⟩, _⟩ => by rw [h.mask, h0] at rM; cases rM; omega⟩
    · exact ⟨hb, n1, own_lt sto.own fresh, fun b ⟨_, r⟩ => by rw [r8'] at r; cases r; rfl⟩
  -- `release()`.
  have K := E.inv.keeps
  have gl0 : M.globals = m.globals := reach_glob RIn
  have hM : MapAt M pb off g st := h.locKeep' fresh (fun b o ty lt => K.read b o 0 ty lt id (by simp))
    (fun b lt ow => ⟨K.owned b lt id ow, (K.root b _ lt id ow.root).2.1⟩) (fun b lt => K.kind b lt) gl0
  have stoM : ∀ b, Storage M pb off b ↔ Storage m pb off b := fun b =>
    ⟨fun hs => Storage.of_reads hs (K.read pb _ 0 _ plt id (by simp)).symm (K.read pb _ 0 _ plt id (by simp)).symm,
     fun hs => Storage.of_reads hs (K.read pb _ 0 _ plt id (by simp)) (K.read pb _ 0 _ plt id (by simp))⟩
  obtain ⟨n1, r1, mS0, hp1, ha1⟩ := g_call (P := program) (o := orc) (k := k1) (b := 3) (i := 0) (f := operator_Fn_3)
    (dest := none) rfl (g_ops1 (E.var (x := 0) rfl (.head _) rfl)) (by decide +kernel) (life_release_correct pb off g st)
    ⟨E.inv.fresh, rfl, hM⟩
  obtain ⟨rfl, hE1, KO1, freed1, fresh1, dead1, next1⟩ : r1 = .ret none ∧ MapAt mS0 pb off g (emptyState st.memory) ∧
      KeepsOut M.next M mS0 [(.ptr pb off 0, 48)] (Storage M pb off) ∧
      (∀ hb, Storage M pb off hb → (mS0.blocks hb).alive = false) ∧ mS0.Fresh ∧ mS0.DeadFrom M.next ∧
      M.next ≤ mS0.next := by
    rcases r1 with ((_ | _) | _ | _) <;> try exact hp1.elim
    exact ⟨rfl, hp1⟩
  obtain ⟨k2, RR1⟩ := g_back rfl ha1
  have R0 := RIn.trans RR1
  have hMn : m.next ≤ M.next := E.inv.next
  have nsM : ∀ b, Storage M pb off b → b < m.next := fun b hs => ((h.storage_ne fresh ((stoM b).1 hs))).2.2
  have E0w := E.widen (rs' := rs) (own' := Storage m pb off) (by simp) (by simp)
  have E0c := E0w.callK KO1 (fun r hr => by simp at hr; subst hr; exact ⟨_, by simp [rs, RSs], Within.refl _ _⟩)
    (fun b _ hs => (stoM b).1 hs)
    (fun b hb => ⟨fun hs => by have := nsM b hs; have := E0w.inv.above b (List.mem_append_right _ hb); omega,
      fun r hr => by
        simp at hr; subst hr; intro _ _ _ e; cases e; have := E0w.inv.above b (List.mem_append_right _ hb); omega⟩)
    fresh1 dead1 next1
  have nLo : ob ∉ L := fun hm => by have := E0c.inv.above ob (List.mem_append_right _ hm); omega
  have nLp : pb ∉ L := fun hm => by have := E0c.inv.above pb (List.mem_append_right _ hm); omega
  have nLT : hbT ∉ L := fun hm => by have := E0c.inv.above hbT (List.mem_append_right _ hm); omega
  have E0 := ((E0c.track (z := ob) nLo (by omega)).track' (z := pb) nLp (by omega)).track' (z := hbT) nLT (by omega)
  have nsg : ¬Storage m pb off g := fun hs => (h.storage_ne fresh hs).2.1 rfl
  have nso : ¬Storage M pb off ob := fun hs => sp ob ((stoM ob).1 hs) rfl
  have nsp : ¬Storage M pb off pb := fun hs => (h.storage_ne fresh ((stoM pb).1 hs)).1 rfl
  have OB0 : mS0.Own ob ∧ (mS0.blocks ob).size = (m.blocks ob).size :=
    ⟨KO1.owned ob (by omega) nso (K.owned ob olt id h'.own),
      by rw [(KO1.root ob _ (by omega) nso (K.root ob _ olt id h'.own.root)).2.1]⟩
  have PB0 : mS0.Own pb ∧ (mS0.blocks pb).size = (m.blocks pb).size :=
    ⟨hE1.own, by rw [(KO1.root pb _ (by omega) nsp (K.root pb _ plt id h.own.root)).2.1]⟩
  have RO0 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → (o + ty.width ≤ ooff + 8 ∨ ooff + 8 ≤ o) →
      mS0.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty := fun o ty h1 h2 _ => by
    rw [KO1.read ob o 0 ty (by omega) nso (fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e
      rcases dj with d | d | d
      · exact Or.inl (Ne.symm d)
      · right; right; omega
      · right; left; omega), K.read ob o 0 ty olt id (by simp)]
  have DT0 : ∀ b, Storage m pb off b → (mS0.blocks b).alive = false := fun b hs => freed1 b ((stoM b).2 hs)
  -- `control_(std::exchange(other.control_, emptyControl()))`.
  obtain ⟨mA1, RA1, EA1, -⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 3) (i := 1) (x := 4)
    (v := .ptr ob (ooff + 8) 0) E0 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 8)
      (offset_in 8 (by rw [E.frz ob (by simp)]; exact OB0.1.1) (by rw [E.frz ob (by simp), OB0.2]; omega))) rfl
  obtain ⟨mY1, sY1, EY1, -⟩ := g_live (P := program) (o := orc) (k := k2) (b := 3) (i := 3) (x := 5) EA1 rfl rfl
  have glY1 : GlobalAt empty_groupGlobal mY1 g :=
    life_globalAt_keeps EY1.inv.keeps (reach_glob ((R0.trans RA1).step sY1)) glt nsg apg h'.global
  obtain ⟨nY1, rY1, mY2, hpY1, haY1⟩ := g_call (P := program) (o := orc) (k := k2) (b := 3) (i := 4) (f := operator_Fn_3)
    (dest := some (.var 5)) rfl operands_nil (by decide +kernel) (emptyControl_correct g) ⟨EY1.inv.fresh, rfl, glY1⟩
  obtain ⟨rfl, uY1⟩ : rY1 = .ret (some (.ptr g 0 0)) ∧ Untouched mY1 mY2 := by
    rcases rY1 with ((_ | w) | _ | _) <;> try exact hpY1.elim
    obtain ⟨rfl, u⟩ := hpY1; exact ⟨rfl, u⟩
  have ltY1 : pb < mY1.next ∧ ob < mY1.next := ⟨EY1.zlt pb (by simp), EY1.zlt ob (by simp)⟩
  obtain ⟨kY1, mY3, RY3, EY3, -⟩ := g_backv (EY1.loads (Untouched.loads uY1)) rfl haY1 (x := 5) rfl rfl rfl
  obtain ⟨mB1, RB1, EB1, -⟩ := g_live_assign (P := program) (o := orc) (k := kY1) (b := 3) (i := 5) (x := 6)
    (v := .ptr g 0 0) EY3 rfl rfl rfl (fun m' E => rvalue_use (E.var (x := 5) rfl (.head _) rfl)) rfl
  obtain ⟨mC1, sC1, EC1, -⟩ := g_live (P := program) (o := orc) (k := kY1) (b := 3) (i := 7) (x := 7) EB1 rfl rfl
  obtain ⟨ob1, zb1⟩ := EC1.ownsz (x := 6) (bx := mY3.next) rfl (by simp [hlen, hL]) rfl
  have bb1 := EC1.below (x := 6) (bx := mY3.next) (by simp [hlen, hL])
  have fC1 : mC1.blocks ob = mS0.blocks ob := by
    rw [EC1.frz ob (by simp), uY1.low ob ltY1.2, EY1.frz ob (by simp)]
  have gC1 : mC1.blocks pb = mS0.blocks pb := by
    rw [EC1.frz pb (by simp), uY1.low pb ltY1.1, EY1.frz pb (by simp)]
  obtain ⟨nX1, rX1, mX1, hpX1, haX1⟩ := g_call (P := program) (o := orc) (k := kY1) (b := 3) (i := 8)
    (f := operator_Fn_3) (dest := some (.var 7)) rfl (g_ops2 (EC1.var (x := 4) rfl (.head _) rfl) (g_addr (by simp [hlen, hL])))
    (by decide +kernel) (xchgWP_correct ob (ooff + 8) mY3.next 0 cP (.ptr g 0 0) rfl)
    ⟨EC1.inv.fresh, rfl, Mem.Own.of_block_eq fC1 OB0.1, by rw [fC1, OB0.2]; omega,
      by rw [read_of_block_eq fC1]; exact (RO0 (ooff + 8) .ptr (by omega) (by first | (rw [w8]; omega) | (rw [w64]; omega)) (Or.inr (by omega))).trans r8, aC, ob1, by omega,
      (EC1.cell (x := 6) rfl (bx := mY3.next) (by simp [hlen, hL]) (.head _)).2⟩
  obtain ⟨rfl, rdX1, WX1⟩ := xpost_ret hpX1
  have EX1 := EC1.keeps WX1.keeps WX1.fresh WX1.dead WX1.next (Or.inr ⟨8, by simp [rs, RSs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC1.below hl).1; omega)
  obtain ⟨kD1, mD1, RD1, ED1, -⟩ := g_backv EX1 rfl haX1 (x := 7) rfl rfl aC
  have ltp1 : pb < mC1.next := by have := EC1.zlt pb (by simp); omega
  have lto1 : ob < mC1.next := by have := EC1.zlt ob (by simp); omega
  have ownCp := Mem.Own.of_block_eq gC1 PB0.1
  have ownCo := Mem.Own.of_block_eq fC1 OB0.1
  have opD1 : mD1.Own pb := Mem.Own.of_block_eq (ED1.frz pb (by simp)) (WX1.keeps.own pb ltp1 ownCp)
  have zpD1 : (mD1.blocks pb).size = (mS0.blocks pb).size := by
    rw [ED1.frz pb (by simp), (WX1.keeps.root pb _ ltp1 ownCp.root).2.1, gC1]
  obtain ⟨mE1, sE1, EE1, opE1, zpE1, -, rdE1, disE1, othE1, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD1) (b := 3) (i := 9) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 8) (ty := .ptr) ED1
    rfl rfl (.head _) rfl opD1 plt (by rw [zpD1, PB0.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED1.var (x := 7) rfl (.head _) rfl)) aC (by simp [rs, RSs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS1, sF1, EF1, -⟩ := g_dead (P := program) (o := orc) (k := kD1) (b := 3) (i := 10) (x := 6) EE1 rfl
    (by simp [hlen, hL])
  have E1 := EF1.refresh
  have PH1 : Ph mS0 mS1 pb off ob ooff 8 .ptr cP (.ptr g 0 0) :=
    ph_mk dj rfl gC1 fC1 WX1 ltp1 lto1 ownCp ownCo rdX1 (ED1.frz pb (by simp)) (ED1.frz ob (by simp))
      opE1 zpE1 rdE1 disE1 othE1 (EF1.frz pb (by simp)) (EF1.frz ob (by simp))
  have hC1 : mC1.blocks hbT = mS0.blocks hbT := by rw [EC1.frz hbT (by simp), uY1.low hbT (by have := EY1.zlt hbT (by simp); omega), EY1.frz hbT (by simp)]
  have DH1 : (mS0.blocks hbT).alive = false → (mS1.blocks hbT).alive = false := fun d => by
    rw [EF1.frz hbT (by simp), othE1 hbT hTp, ED1.frz hbT (by simp)]
    exact WX1.keeps.dead hbT (by have := EC1.zlt hbT (by simp); omega) (by rw [hC1]; exact d)
  have OB1 : mS1.Own ob ∧ (mS1.blocks ob).size = (m.blocks ob).size := ⟨PH1.oo, by rw [PH1.zo, OB0.2]⟩
  have PB1 : mS1.Own pb ∧ (mS1.blocks pb).size = (m.blocks pb).size := ⟨PH1.op, by rw [PH1.zp, PB0.2]⟩
  have RO1 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → (o + ty.width ≤ ooff + 8 ∨ ooff + 16 ≤ o) →
      mS1.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty := fun o ty h1 h2 d => by
    rw [PH1.rd ob o ty (Or.inr rfl) (djL o ty _ h1 h2 (by omega)) (Or.inr (by omega))]; exact RO0 o ty h1 h2 (by omega)
  have R1 := R0.trans RA1 |>.step sY1 |>.trans RY3 |>.trans RB1 |>.step sC1 |>.trans RD1
    |>.step sE1 |>.step sF1

  -- `entries_ = std::exchange(other.entries_, nullptr)`.
  obtain ⟨mA2, RA2, EA2, -⟩ := g_live_assign (P := program) (o := orc) (k := kD1) (b := 3) (i := 11) (x := 8)
    (v := .ptr ob (ooff + 16) 0) E1 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 16)
      (offset_in 16 (by rw [E.frz ob (by simp)]; exact OB1.1.1) (by rw [E.frz ob (by simp), OB1.2]; omega))) rfl
  obtain ⟨mB2, RB2, EB2, -⟩ := g_live_assign (P := program) (o := orc) (k := kD1) (b := 3) (i := 13) (x := 9)
    (v := .null) EA2 rfl rfl rfl (fun m' E => rvalue_use operand_null) rfl
  obtain ⟨mC2, sC2, EC2, -⟩ := g_live (P := program) (o := orc) (k := kD1) (b := 3) (i := 15) (x := 10) EB2 rfl rfl
  obtain ⟨ob2, zb2⟩ := EC2.ownsz (x := 9) (bx := mA2.next) rfl (by simp [hlen, hL]) rfl
  have bb2 := EC2.below (x := 9) (bx := mA2.next) (by simp [hlen, hL])
  have fC2 : mC2.blocks ob = mS1.blocks ob := EC2.frz ob (by simp)
  have gC2 : mC2.blocks pb = mS1.blocks pb := EC2.frz pb (by simp)
  obtain ⟨nX2, rX2, mX2, hpX2, haX2⟩ := g_call (P := program) (o := orc) (k := kD1) (b := 3) (i := 16)
    (f := operator_Fn_3) (dest := some (.var 10)) rfl (g_ops2 (EC2.var (x := 8) rfl (.head _) rfl) (g_addr (by simp [hlen, hL])))
    (by decide +kernel) (xchgWN_correct ob (ooff + 16) mA2.next 0 eP .null )
    ⟨EC2.inv.fresh, rfl, Mem.Own.of_block_eq fC2 OB1.1, by rw [fC2, OB1.2]; omega,
      by rw [read_of_block_eq fC2]; exact (RO1 (ooff + 16) .ptr (by omega) (by first | (rw [w8]; omega) | (rw [w64]; omega)) (Or.inr (by omega))).trans r16, aE, ob2,
      by omega, (EC2.cell (x := 9) rfl (bx := mA2.next) (by simp [hlen, hL]) (.head _)).2⟩
  obtain ⟨rfl, rdX2, WX2⟩ := xpost_ret hpX2
  have EX2 := EC2.keeps WX2.keeps WX2.fresh WX2.dead WX2.next (Or.inr ⟨8, by simp [rs, RSs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC2.below hl).1; omega)
  obtain ⟨kD2, mD2, RD2, ED2, -⟩ := g_backv EX2 rfl haX2 (x := 10) rfl rfl aE
  have ltp2 : pb < mC2.next := by have := EC2.zlt pb (by simp); omega
  have lto2 : ob < mC2.next := by have := EC2.zlt ob (by simp); omega
  have ownCp2 := Mem.Own.of_block_eq gC2 PB1.1
  have ownCo2 := Mem.Own.of_block_eq fC2 OB1.1
  have opD2 : mD2.Own pb := Mem.Own.of_block_eq (ED2.frz pb (by simp)) (WX2.keeps.own pb ltp2 ownCp2)
  have zpD2 : (mD2.blocks pb).size = (mS1.blocks pb).size := by
    rw [ED2.frz pb (by simp), (WX2.keeps.root pb _ ltp2 ownCp2.root).2.1, gC2]
  obtain ⟨mE2, sE2, EE2, opE2, zpE2, -, rdE2, disE2, othE2, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD2) (b := 3) (i := 17) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 16) (ty := .ptr) ED2
    rfl rfl (.head _) rfl opD2 plt (by rw [zpD2, PB1.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED2.var (x := 10) rfl (.head _) rfl)) aE (by simp [rs, RSs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS2, sF2, EF2, -⟩ := g_dead (P := program) (o := orc) (k := kD2) (b := 3) (i := 18) (x := 9) EE2 rfl
    (by simp [hlen, hL])
  have E2 := EF2.refresh
  have PH2 : Ph mS1 mS2 pb off ob ooff 16 .ptr eP .null :=
    ph_mk dj rfl gC2 fC2 WX2 ltp2 lto2 ownCp2 ownCo2 rdX2 (ED2.frz pb (by simp)) (ED2.frz ob (by simp))
      opE2 zpE2 rdE2 disE2 othE2 (EF2.frz pb (by simp)) (EF2.frz ob (by simp))
  have hC2 : mC2.blocks hbT = mS1.blocks hbT := EC2.frz hbT (by simp)
  have DH2 : (mS1.blocks hbT).alive = false → (mS2.blocks hbT).alive = false := fun d => by
    rw [EF2.frz hbT (by simp), othE2 hbT hTp, ED2.frz hbT (by simp)]
    exact WX2.keeps.dead hbT (by have := EC2.zlt hbT (by simp); omega) (by rw [hC2]; exact d)
  have OB2 : mS2.Own ob ∧ (mS2.blocks ob).size = (m.blocks ob).size := ⟨PH2.oo, by rw [PH2.zo, OB1.2]⟩
  have PB2 : mS2.Own pb ∧ (mS2.blocks pb).size = (m.blocks pb).size := ⟨PH2.op, by rw [PH2.zp, PB1.2]⟩
  have RO2 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → (o + ty.width ≤ ooff + 8 ∨ ooff + 24 ≤ o) →
      mS2.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty := fun o ty h1 h2 d => by
    rw [PH2.rd ob o ty (Or.inr rfl) (djL o ty _ h1 h2 (by omega)) (Or.inr (by omega))]; exact RO1 o ty h1 h2 (by omega)
  have R2 := R1.trans RA2 |>.trans RB2 |>.step sC2 |>.trans RD2 |>.step sE2 |>.step sF2

  -- `mask_ = std::exchange(other.mask_, 0)`.
  obtain ⟨mA3, RA3, EA3, -⟩ := g_live_assign (P := program) (o := orc) (k := kD2) (b := 3) (i := 19) (x := 11)
    (v := .ptr ob (ooff + 24) 0) E2 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 24)
      (offset_in 24 (by rw [E.frz ob (by simp)]; exact OB2.1.1) (by rw [E.frz ob (by simp), OB2.2]; omega))) rfl
  obtain ⟨mB3, RB3, EB3, -⟩ := g_live_assign (P := program) (o := orc) (k := kD2) (b := 3) (i := 21) (x := 12)
    (v := .int 0) EA3 rfl rfl rfl (fun m' E => rvalue_use (operand_const 0)) rfl
  obtain ⟨mC3, sC3, EC3, -⟩ := g_live (P := program) (o := orc) (k := kD2) (b := 3) (i := 23) (x := 13) EB3 rfl rfl
  obtain ⟨ob3, zb3⟩ := EC3.ownsz (x := 12) (bx := mA3.next) rfl (by simp [hlen, hL]) rfl
  have bb3 := EC3.below (x := 12) (bx := mA3.next) (by simp [hlen, hL])
  have fC3 : mC3.blocks ob = mS2.blocks ob := EC3.frz ob (by simp)
  have gC3 : mC3.blocks pb = mS2.blocks pb := EC3.frz pb (by simp)
  obtain ⟨nX3, rX3, mX3, hpX3, haX3⟩ := g_call (P := program) (o := orc) (k := kD2) (b := 3) (i := 24)
    (f := operator_Fn_3) (dest := some (.var 13)) rfl (g_ops2 (EC3.var (x := 11) rfl (.head _) rfl) (g_addr (by simp [hlen, hL])))
    (by decide +kernel) (xchgWZ_correct ob (ooff + 24) mA3.next 0 (.int (so.map.mask : Nat)) (.int 0) rfl)
    ⟨EC3.inv.fresh, rfl, Mem.Own.of_block_eq fC3 OB2.1, by rw [fC3, OB2.2]; omega,
      by rw [read_of_block_eq fC3]; exact (RO2 (ooff + 24) u64 (by omega) (by first | (rw [w8]; omega) | (rw [w64]; omega)) (Or.inr (by omega))).trans h'.mask, (g_u64 (u64_lt h'.mask)), ob3,
      by omega, (EC3.cell (x := 12) rfl (bx := mA3.next) (by simp [hlen, hL]) (.head _)).2⟩
  obtain ⟨rfl, rdX3, WX3⟩ := xpost_ret hpX3
  have EX3 := EC3.keeps WX3.keeps WX3.fresh WX3.dead WX3.next (Or.inr ⟨8, by simp [rs, RSs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC3.below hl).1; omega)
  obtain ⟨kD3, mD3, RD3, ED3, -⟩ := g_backv EX3 rfl haX3 (x := 13) rfl rfl (g_u64 (u64_lt h'.mask))
  have ltp3 : pb < mC3.next := by have := EC3.zlt pb (by simp); omega
  have lto3 : ob < mC3.next := by have := EC3.zlt ob (by simp); omega
  have ownCp3 := Mem.Own.of_block_eq gC3 PB2.1
  have ownCo3 := Mem.Own.of_block_eq fC3 OB2.1
  have opD3 : mD3.Own pb := Mem.Own.of_block_eq (ED3.frz pb (by simp)) (WX3.keeps.own pb ltp3 ownCp3)
  have zpD3 : (mD3.blocks pb).size = (mS2.blocks pb).size := by
    rw [ED3.frz pb (by simp), (WX3.keeps.root pb _ ltp3 ownCp3.root).2.1, gC3]
  obtain ⟨mE3, sE3, EE3, opE3, zpE3, -, rdE3, disE3, othE3, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD3) (b := 3) (i := 25) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 24) (ty := u64) ED3
    rfl rfl (.head _) rfl opD3 plt (by rw [zpD3, PB2.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED3.var (x := 13) rfl (.head _) rfl)) (g_u64 (u64_lt h'.mask)) (by simp [rs, RSs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS3, sF3, EF3, -⟩ := g_dead (P := program) (o := orc) (k := kD3) (b := 3) (i := 26) (x := 12) EE3 rfl
    (by simp [hlen, hL])
  have E3 := EF3.refresh
  have PH3 : Ph mS2 mS3 pb off ob ooff 24 u64 (.int (so.map.mask : Nat)) (.int 0) :=
    ph_mk dj rfl gC3 fC3 WX3 ltp3 lto3 ownCp3 ownCo3 rdX3 (ED3.frz pb (by simp)) (ED3.frz ob (by simp))
      opE3 zpE3 rdE3 disE3 othE3 (EF3.frz pb (by simp)) (EF3.frz ob (by simp))
  have hC3 : mC3.blocks hbT = mS2.blocks hbT := EC3.frz hbT (by simp)
  have DH3 : (mS2.blocks hbT).alive = false → (mS3.blocks hbT).alive = false := fun d => by
    rw [EF3.frz hbT (by simp), othE3 hbT hTp, ED3.frz hbT (by simp)]
    exact WX3.keeps.dead hbT (by have := EC3.zlt hbT (by simp); omega) (by rw [hC3]; exact d)
  have OB3 : mS3.Own ob ∧ (mS3.blocks ob).size = (m.blocks ob).size := ⟨PH3.oo, by rw [PH3.zo, OB2.2]⟩
  have PB3 : mS3.Own pb ∧ (mS3.blocks pb).size = (m.blocks pb).size := ⟨PH3.op, by rw [PH3.zp, PB2.2]⟩
  have RO3 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → (o + ty.width ≤ ooff + 8 ∨ ooff + 32 ≤ o) →
      mS3.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty := fun o ty h1 h2 d => by
    rw [PH3.rd ob o ty (Or.inr rfl) (djL o ty _ h1 h2 (by omega)) (Or.inr (by omega))]; exact RO2 o ty h1 h2 (by omega)
  have R3 := R2.trans RA3 |>.trans RB3 |>.step sC3 |>.trans RD3 |>.step sE3 |>.step sF3

  -- `size_ = std::exchange(other.size_, 0)`.
  obtain ⟨mA4, RA4, EA4, -⟩ := g_live_assign (P := program) (o := orc) (k := kD3) (b := 3) (i := 27) (x := 14)
    (v := .ptr ob (ooff + 32) 0) E3 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 32)
      (offset_in 32 (by rw [E.frz ob (by simp)]; exact OB3.1.1) (by rw [E.frz ob (by simp), OB3.2]; omega))) rfl
  obtain ⟨mB4, RB4, EB4, -⟩ := g_live_assign (P := program) (o := orc) (k := kD3) (b := 3) (i := 29) (x := 15)
    (v := .int 0) EA4 rfl rfl rfl (fun m' E => rvalue_use (operand_const 0)) rfl
  obtain ⟨mC4, sC4, EC4, -⟩ := g_live (P := program) (o := orc) (k := kD3) (b := 3) (i := 31) (x := 16) EB4 rfl rfl
  obtain ⟨ob4, zb4⟩ := EC4.ownsz (x := 15) (bx := mA4.next) rfl (by simp [hlen, hL]) rfl
  have bb4 := EC4.below (x := 15) (bx := mA4.next) (by simp [hlen, hL])
  have fC4 : mC4.blocks ob = mS3.blocks ob := EC4.frz ob (by simp)
  have gC4 : mC4.blocks pb = mS3.blocks pb := EC4.frz pb (by simp)
  obtain ⟨nX4, rX4, mX4, hpX4, haX4⟩ := g_call (P := program) (o := orc) (k := kD3) (b := 3) (i := 32)
    (f := operator_Fn_3) (dest := some (.var 16)) rfl (g_ops2 (EC4.var (x := 14) rfl (.head _) rfl) (g_addr (by simp [hlen, hL])))
    (by decide +kernel) (xchgWZ_correct ob (ooff + 32) mA4.next 0 (.int (so.size : Nat)) (.int 0) rfl)
    ⟨EC4.inv.fresh, rfl, Mem.Own.of_block_eq fC4 OB3.1, by rw [fC4, OB3.2]; omega,
      by rw [read_of_block_eq fC4]; exact (RO3 (ooff + 32) u64 (by omega) (by first | (rw [w8]; omega) | (rw [w64]; omega)) (Or.inr (by omega))).trans h'.size, (g_u64 (u64_lt h'.size)), ob4,
      by omega, (EC4.cell (x := 15) rfl (bx := mA4.next) (by simp [hlen, hL]) (.head _)).2⟩
  obtain ⟨rfl, rdX4, WX4⟩ := xpost_ret hpX4
  have EX4 := EC4.keeps WX4.keeps WX4.fresh WX4.dead WX4.next (Or.inr ⟨8, by simp [rs, RSs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC4.below hl).1; omega)
  obtain ⟨kD4, mD4, RD4, ED4, -⟩ := g_backv EX4 rfl haX4 (x := 16) rfl rfl (g_u64 (u64_lt h'.size))
  have ltp4 : pb < mC4.next := by have := EC4.zlt pb (by simp); omega
  have lto4 : ob < mC4.next := by have := EC4.zlt ob (by simp); omega
  have ownCp4 := Mem.Own.of_block_eq gC4 PB3.1
  have ownCo4 := Mem.Own.of_block_eq fC4 OB3.1
  have opD4 : mD4.Own pb := Mem.Own.of_block_eq (ED4.frz pb (by simp)) (WX4.keeps.own pb ltp4 ownCp4)
  have zpD4 : (mD4.blocks pb).size = (mS3.blocks pb).size := by
    rw [ED4.frz pb (by simp), (WX4.keeps.root pb _ ltp4 ownCp4.root).2.1, gC4]
  obtain ⟨mE4, sE4, EE4, opE4, zpE4, -, rdE4, disE4, othE4, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD4) (b := 3) (i := 33) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 32) (ty := u64) ED4
    rfl rfl (.head _) rfl opD4 plt (by rw [zpD4, PB3.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED4.var (x := 16) rfl (.head _) rfl)) (g_u64 (u64_lt h'.size)) (by simp [rs, RSs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS4, sF4, EF4, -⟩ := g_dead (P := program) (o := orc) (k := kD4) (b := 3) (i := 34) (x := 15) EE4 rfl
    (by simp [hlen, hL])
  have E4 := EF4.refresh
  have PH4 : Ph mS3 mS4 pb off ob ooff 32 u64 (.int (so.size : Nat)) (.int 0) :=
    ph_mk dj rfl gC4 fC4 WX4 ltp4 lto4 ownCp4 ownCo4 rdX4 (ED4.frz pb (by simp)) (ED4.frz ob (by simp))
      opE4 zpE4 rdE4 disE4 othE4 (EF4.frz pb (by simp)) (EF4.frz ob (by simp))
  have hC4 : mC4.blocks hbT = mS3.blocks hbT := EC4.frz hbT (by simp)
  have DH4 : (mS3.blocks hbT).alive = false → (mS4.blocks hbT).alive = false := fun d => by
    rw [EF4.frz hbT (by simp), othE4 hbT hTp, ED4.frz hbT (by simp)]
    exact WX4.keeps.dead hbT (by have := EC4.zlt hbT (by simp); omega) (by rw [hC4]; exact d)
  have OB4 : mS4.Own ob ∧ (mS4.blocks ob).size = (m.blocks ob).size := ⟨PH4.oo, by rw [PH4.zo, OB3.2]⟩
  have PB4 : mS4.Own pb ∧ (mS4.blocks pb).size = (m.blocks pb).size := ⟨PH4.op, by rw [PH4.zp, PB3.2]⟩
  have RO4 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → (o + ty.width ≤ ooff + 8 ∨ ooff + 40 ≤ o) →
      mS4.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty := fun o ty h1 h2 d => by
    rw [PH4.rd ob o ty (Or.inr rfl) (djL o ty _ h1 h2 (by omega)) (Or.inr (by omega))]; exact RO3 o ty h1 h2 (by omega)
  have R4 := R3.trans RA4 |>.trans RB4 |>.step sC4 |>.trans RD4 |>.step sE4 |>.step sF4

  -- `growth_left_ = std::exchange(other.growth_left_, 0)`.
  obtain ⟨mA5, RA5, EA5, -⟩ := g_live_assign (P := program) (o := orc) (k := kD4) (b := 3) (i := 35) (x := 17)
    (v := .ptr ob (ooff + 40) 0) E4 rfl rfl rfl
    (fun m' E => rvalue_offset' (E.var (x := 1) rfl (.head _) rfl) (int_const 40)
      (offset_in 40 (by rw [E.frz ob (by simp)]; exact OB4.1.1) (by rw [E.frz ob (by simp), OB4.2]; omega))) rfl
  obtain ⟨mB5, RB5, EB5, -⟩ := g_live_assign (P := program) (o := orc) (k := kD4) (b := 3) (i := 37) (x := 18)
    (v := .int 0) EA5 rfl rfl rfl (fun m' E => rvalue_use (operand_const 0)) rfl
  obtain ⟨mC5, sC5, EC5, -⟩ := g_live (P := program) (o := orc) (k := kD4) (b := 3) (i := 39) (x := 19) EB5 rfl rfl
  obtain ⟨ob5, zb5⟩ := EC5.ownsz (x := 18) (bx := mA5.next) rfl (by simp [hlen, hL]) rfl
  have bb5 := EC5.below (x := 18) (bx := mA5.next) (by simp [hlen, hL])
  have fC5 : mC5.blocks ob = mS4.blocks ob := EC5.frz ob (by simp)
  have gC5 : mC5.blocks pb = mS4.blocks pb := EC5.frz pb (by simp)
  obtain ⟨nX5, rX5, mX5, hpX5, haX5⟩ := g_call (P := program) (o := orc) (k := kD4) (b := 3) (i := 40)
    (f := operator_Fn_3) (dest := some (.var 19)) rfl (g_ops2 (EC5.var (x := 17) rfl (.head _) rfl) (g_addr (by simp [hlen, hL])))
    (by decide +kernel) (xchgWZ_correct ob (ooff + 40) mA5.next 0 (.int (so.growth : Nat)) (.int 0) rfl)
    ⟨EC5.inv.fresh, rfl, Mem.Own.of_block_eq fC5 OB4.1, by rw [fC5, OB4.2]; omega,
      by rw [read_of_block_eq fC5]; exact (RO4 (ooff + 40) u64 (by omega) (by first | (rw [w8]; omega) | (rw [w64]; omega)) (Or.inr (by omega))).trans h'.growth, (g_u64 (u64_lt h'.growth)), ob5,
      by omega, (EC5.cell (x := 18) rfl (bx := mA5.next) (by simp [hlen, hL]) (.head _)).2⟩
  obtain ⟨rfl, rdX5, WX5⟩ := xpost_ret hpX5
  have EX5 := EC5.keeps WX5.keeps WX5.fresh WX5.dead WX5.next (Or.inr ⟨8, by simp [rs, RSs], Nat.le_refl _⟩)
    (fun _ _ _ e x cs hx hl => by cases e; have := (EC5.below hl).1; omega)
  obtain ⟨kD5, mD5, RD5, ED5, -⟩ := g_backv EX5 rfl haX5 (x := 19) rfl rfl (g_u64 (u64_lt h'.growth))
  have ltp5 : pb < mC5.next := by have := EC5.zlt pb (by simp); omega
  have lto5 : ob < mC5.next := by have := EC5.zlt ob (by simp); omega
  have ownCp5 := Mem.Own.of_block_eq gC5 PB4.1
  have ownCo5 := Mem.Own.of_block_eq fC5 OB4.1
  have opD5 : mD5.Own pb := Mem.Own.of_block_eq (ED5.frz pb (by simp)) (WX5.keeps.own pb ltp5 ownCp5)
  have zpD5 : (mD5.blocks pb).size = (mS4.blocks pb).size := by
    rw [ED5.frz pb (by simp), (WX5.keeps.root pb _ ltp5 ownCp5.root).2.1, gC5]
  obtain ⟨mE5, sE5, EE5, opE5, zpE5, -, rdE5, disE5, othE5, -⟩ := g_store_out (P := program) (o := orc)
    (k := kD5) (b := 3) (i := 41) (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 40) (ty := u64) ED5
    rfl rfl (.head _) rfl opD5 plt (by rw [zpD5, PB4.2]; simp [MemTy.width]; omega)
    (rvalue_use (ED5.var (x := 19) rfl (.head _) rfl)) (g_u64 (u64_lt h'.growth)) (by simp [rs, RSs])
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨mS5, sF5, EF5, -⟩ := g_dead (P := program) (o := orc) (k := kD5) (b := 3) (i := 42) (x := 18) EE5 rfl
    (by simp [hlen, hL])
  have E5 := EF5.refresh
  have PH5 : Ph mS4 mS5 pb off ob ooff 40 u64 (.int (so.growth : Nat)) (.int 0) :=
    ph_mk dj rfl gC5 fC5 WX5 ltp5 lto5 ownCp5 ownCo5 rdX5 (ED5.frz pb (by simp)) (ED5.frz ob (by simp))
      opE5 zpE5 rdE5 disE5 othE5 (EF5.frz pb (by simp)) (EF5.frz ob (by simp))
  have hC5 : mC5.blocks hbT = mS4.blocks hbT := EC5.frz hbT (by simp)
  have DH5 : (mS4.blocks hbT).alive = false → (mS5.blocks hbT).alive = false := fun d => by
    rw [EF5.frz hbT (by simp), othE5 hbT hTp, ED5.frz hbT (by simp)]
    exact WX5.keeps.dead hbT (by have := EC5.zlt hbT (by simp); omega) (by rw [hC5]; exact d)
  have OB5 : mS5.Own ob ∧ (mS5.blocks ob).size = (m.blocks ob).size := ⟨PH5.oo, by rw [PH5.zo, OB4.2]⟩
  have PB5 : mS5.Own pb ∧ (mS5.blocks pb).size = (m.blocks pb).size := ⟨PH5.op, by rw [PH5.zp, PB4.2]⟩
  have RO5 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → (o + ty.width ≤ ooff + 8 ∨ ooff + 48 ≤ o) →
      mS5.read (.ptr ob o 0) ty = m.read (.ptr ob o 0) ty := fun o ty h1 h2 d => by
    rw [PH5.rd ob o ty (Or.inr rfl) (djL o ty _ h1 h2 (by omega)) (Or.inr (by omega))]; exact RO4 o ty h1 h2 (by omega)
  have R5 := R4.trans RA5 |>.trans RB5 |>.step sC5 |>.trans RD5 |>.step sE5 |>.step sF5
  -- `return *this`.
  have R := R5.step (g_ret rfl (E5.var (x := 0) rfl (.head _) rfl))
  have gl5 := reach_glob R5
  -- `this`'s fields.
  have t0 : mS5.read (.ptr pb off 0) .ptr = some st.memory := by
    rw [PH5.rd pb off .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR off .ptr 40 (by omega) (by rw [w8]; omega) (by omega)),
      PH4.rd pb off .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR off .ptr 32 (by omega) (by rw [w8]; omega) (by omega)),
      PH3.rd pb off .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR off .ptr 24 (by omega) (by rw [w8]; omega) (by omega)),
      PH2.rd pb off .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR off .ptr 16 (by omega) (by rw [w8]; omega) (by omega)),
      PH1.rd pb off .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR off .ptr 8 (by omega) (by rw [w8]; omega) (by omega))]
    exact hE1.memory
  have t8 : mS5.read (.ptr pb (off + 8) 0) .ptr = some cP := by
    rw [PH5.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 40 (by omega) (by rw [w8]; omega) (by omega)),
      PH4.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 32 (by omega) (by rw [w8]; omega) (by omega)),
      PH3.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 24 (by omega) (by rw [w8]; omega) (by omega)),
      PH2.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 16 (by omega) (by rw [w8]; omega) (by omega))]
    exact PH1.cp
  have t16 : mS5.read (.ptr pb (off + 16) 0) .ptr = some eP := by
    rw [PH5.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 40 (by omega) (by rw [w8]; omega) (by omega)),
      PH4.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 32 (by omega) (by rw [w8]; omega) (by omega)),
      PH3.rd pb _ .ptr (Or.inl rfl) (Or.inr (Or.inl (by rw [w8]; omega))) (djR _ .ptr 24 (by omega) (by rw [w8]; omega) (by omega))]
    exact PH2.cp
  have t24 : mS5.read (.ptr pb (off + 24) 0) u64 = some (.int (so.map.mask : Nat)) := by
    rw [PH5.rd pb _ u64 (Or.inl rfl) (Or.inr (Or.inl (by rw [w64]; omega))) (djR _ u64 40 (by omega) (by rw [w64]; omega) (by omega)),
      PH4.rd pb _ u64 (Or.inl rfl) (Or.inr (Or.inl (by rw [w64]; omega))) (djR _ u64 32 (by omega) (by rw [w64]; omega) (by omega))]
    exact PH3.cp
  have t32 : mS5.read (.ptr pb (off + 32) 0) u64 = some (.int (so.size : Nat)) := by
    rw [PH5.rd pb _ u64 (Or.inl rfl) (Or.inr (Or.inl (by rw [w64]; omega))) (djR _ u64 40 (by omega) (by rw [w64]; omega) (by omega))]
    exact PH4.cp
  have t40 : mS5.read (.ptr pb (off + 40) 0) u64 = some (.int (so.growth : Nat)) := PH5.cp
  -- `other`'s fields.
  have o0 : mS5.read (.ptr ob ooff 0) .ptr = some so.memory := by
    rw [RO5 ooff .ptr (Nat.le_refl _) (by rw [w8]; omega) (Or.inl (by rw [w8]; omega))]; exact h'.memory
  have o8 : mS5.read (.ptr ob (ooff + 8) 0) .ptr = some (.ptr g 0 0) := by
    rw [PH5.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 40 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega))),
      PH4.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 32 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega))),
      PH3.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 24 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega))),
      PH2.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 16 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega)))]
    exact PH1.co
  have o16 : mS5.read (.ptr ob (ooff + 16) 0) .ptr = some .null := by
    rw [PH5.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 40 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega))),
      PH4.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 32 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega))),
      PH3.rd ob _ .ptr (Or.inr rfl) (djL _ .ptr 24 (by omega) (by rw [w8]; omega) (by omega)) (Or.inr (Or.inl (by rw [w8]; omega)))]
    exact PH2.co
  have o24 : mS5.read (.ptr ob (ooff + 24) 0) u64 = some (.int 0) := by
    rw [PH5.rd ob _ u64 (Or.inr rfl) (djL _ u64 40 (by omega) (by rw [w64]; omega) (by omega)) (Or.inr (Or.inl (by rw [w64]; omega))),
      PH4.rd ob _ u64 (Or.inr rfl) (djL _ u64 32 (by omega) (by rw [w64]; omega) (by omega)) (Or.inr (Or.inl (by rw [w64]; omega)))]
    exact PH3.co
  have o32 : mS5.read (.ptr ob (ooff + 32) 0) u64 = some (.int 0) := by
    rw [PH5.rd ob _ u64 (Or.inr rfl) (djL _ u64 40 (by omega) (by rw [w64]; omega) (by omega)) (Or.inr (Or.inl (by rw [w64]; omega)))]
    exact PH4.co
  have o40 : mS5.read (.ptr ob (ooff + 40) 0) u64 = some (.int 0) := PH5.co
  have DT5 : ∀ b, Storage m pb off b → (mS5.blocks b).alive = false := fun b hs => by
    have e := hTs b hs; subst e
    exact DH5 (DH4 (DH3 (DH2 (DH1 (DT0 _ hs)))))
  exact call_done (post := fun r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r m' ∧
    (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret (some (.ptr pb off 0))) acc R
    ⟨rfl, rfl⟩ fun _ => ⟨ms_fin fresh h h' so' ss self same r8 r16 E5 gl5 PB5 OB5 t0 t8 t16 t24
    t32 t40 o0 o8 o16 o24 o32 o40 DT5, fun _ _ _ e => by cases e⟩

/-! ## Between allocators -/

/-- The objects the path between allocators writes: the two `Map`s. -/
def RSd (pb off ob ooff : Nat) : List (Value × Nat) := [(.ptr pb off 0, 48), (.ptr ob ooff 0, 48)]

/-- The blocks below the call it may write or free: the two storages. -/
def OWNd (m0 : Mem) (pb off ob ooff : Nat) (b : Nat) : Prop := Storage m0 pb off b ∨ Storage m0 ob ooff b

/-- The loop's locals: `this`, `other`, the index. -/
def σL (pb off ob ooff j : Nat) : Nat → Option Cells := fun x =>
  if x = 0 then some [(0, .ptr, .ptr pb off 0)] else if x = 1 then some [(0, .ptr, .ptr ob ooff 0)] else
  if x = 20 then some [(0, u64, .int j)] else none

/-- A run keeps the globals. -/
private theorem _root_.TbcHeap.Lowered.MapInt.GReach.glob {P : Program} {o : Oracle} {s s' : State} (h : Reach P o s s') :
    s'.mem.globals = s.mem.globals := by
  obtain ⟨n, e⟩ := h; rw [← e]; exact TbcHeap.LoadFrame.run_globals n s

/-- `this` after the `add`s of `other`'s full slots below `j`, in the storage `reserve` left it (in `mR`), the
block `hbs` if any; and `other` as it was, its storage `hbo` if any. -/
structure Twin (mR m : Mem) (pb off ob ooff g : Nat) (st so : MapState) (hbs hbo j : Nat) : Prop where
  map : ∃ sj : MapState, MapAt m pb off g sj ∧ sj.memory = st.memory ∧ sj.size = so.map.fullBelow j ∧
    (∀ k v, sj.map.Holds k v ↔ so.map.HoldsBelow j k v) ∧ so.size ≤ sj.size + sj.growth
  sto : ∀ b, Storage m pb off b ↔ Storage mR pb off b
  hbs : ∀ b, Storage m pb off b → b = hbs
  other : MapAt m ob ooff g so
  hbo : ∀ b, Storage m ob ooff b → b = hbo

section Twin

variable {mR m m' : Mem} {pb off ob ooff g : Nat} {st so : MapState} {hbs hbo j : Nat}

theorem Twin.same (T : Twin mR m pb off ob ooff g st so hbs hbo j) (sp : Same m m' pb) (sob : Same m m' ob)
    (sg : Same m m' g) (shs : Same m m' hbs) (sho : Same m m' hbo) (gl : m'.globals = m.globals) :
    Twin mR m' pb off ob ooff g st so hbs hbo j := by
  obtain ⟨sj, hm, a, b, c, d⟩ := T.map
  have stoE : ∀ b, Storage m' pb off b ↔ Storage m pb off b := fun b =>
    ⟨fun hs => Storage.of_reads hs (sp.2.1 _ 0 _).symm (sp.2.1 _ 0 _).symm,
     fun hs => Storage.of_reads hs (sp.2.1 _ 0 _) (sp.2.1 _ 0 _)⟩
  have stoO : ∀ b, Storage m' ob ooff b ↔ Storage m ob ooff b := fun b =>
    ⟨fun hs => Storage.of_reads hs (sob.2.1 _ 0 _).symm (sob.2.1 _ 0 _).symm,
     fun hs => Storage.of_reads hs (sob.2.1 _ 0 _) (sob.2.1 _ 0 _)⟩
  exact ⟨⟨sj, hm.same sp sg (fun hb hs => by rw [T.hbs hb hs]; exact shs) gl, a, b, c, d⟩,
    fun b => (stoE b).trans (T.sto b), fun b hs => T.hbs b ((stoE b).1 hs),
    T.other.same sob sg (fun hb hs => by rw [T.hbo hb hs]; exact sho) gl, fun b hs => T.hbo b ((stoO b).1 hs)⟩

theorem Twin.blk (T : Twin mR m pb off ob ooff g st so hbs hbo j)
    (e : ∀ z, z ∈ [pb, ob, g, hbs, hbo] → m'.blocks z = m.blocks z) (gl : m'.globals = m.globals) :
    Twin mR m' pb off ob ooff g st so hbs hbo j :=
  T.same (Same.of_eq (e pb (by simp))) (Same.of_eq (e ob (by simp))) (Same.of_eq (e g (by simp)))
    (Same.of_eq (e hbs (by simp))) (Same.of_eq (e hbo (by simp))) gl

theorem Twin.keeps {N : Nat} {p : Value} {n : Nat} (T : Twin mR m pb off ob ooff g st so hbs hbo j)
    (kp : Keeps N m m' p n) (lt : ∀ z, z ∈ [pb, ob, g, hbs, hbo] → z < N)
    (ap : ∀ z, z ∈ [pb, ob, g, hbs, hbo] → Apart p z) (gl : m'.globals = m.globals) :
    Twin mR m' pb off ob ooff g st so hbs hbo j :=
  T.same (Same.of_keeps kp (lt pb (by simp)) (ap pb (by simp))) (Same.of_keeps kp (lt ob (by simp)) (ap ob (by simp)))
    (Same.of_keeps kp (lt g (by simp)) (ap g (by simp))) (Same.of_keeps kp (lt hbs (by simp)) (ap hbs (by simp)))
    (Same.of_keeps kp (lt hbo (by simp)) (ap hbo (by simp))) gl

theorem Twin.skip (T : Twin mR m pb off ob ooff g st so hbs hbo j) (hf : (so.map.control j).isFull = false) :
    Twin mR m pb off ob ooff g st so hbs hbo (j + 1) := by
  obtain ⟨sj, hm, a, b, c, d⟩ := T.map
  exact ⟨⟨sj, hm, a, by rw [TbcDs.MapM.fullBelow_succ, hf]; simpa using b,
    fun k v => (c k v).trans (TbcDs.MapM.holdsBelow_skip so.map hf k v).symm, d⟩, T.sto, T.hbs, T.other, T.hbo⟩

end Twin

/-- The frame's tracked blocks as they were at the last call: the `Map`s there. -/
private theorem _root_.TbcHeap.Lowered.MapInt.Env.twin {f : Func} {m0 mz m mR : Mem} {rs : List (Value × Nat)}
    {own : Nat → Prop} {H L : List Nat} {σ : Nat → Option Cells} {pb off ob ooff g hbT : Nat} {st so : MapState}
    {hbs hbo j : Nat} (E : Env f m0 rs own H [pb, ob, g, hbs, hbo, hbT] mz m L σ)
    (T : Twin mR mz pb off ob ooff g st so hbs hbo j) (gl : m.globals = mz.globals) :
    Twin mR m pb off ob ooff g st so hbs hbo j :=
  T.blk (fun z hz => E.frz z (by simp at hz; rcases hz with rfl | rfl | rfl | rfl | rfl <;> simp)) gl

/-- What the path between allocators keeps fixed: on entry, at `m0`, `other` and the two `Map`s apart; and
`this`'s storage after `reserve`, at `mR`, the block `hbs` if any, apart from `other` and its storage, a
block of `this`'s at `m0` if below `m0.next`. -/
structure DCtx (m0 mR : Mem) (pb off ob ooff g : Nat) (so : MapState) (hbs hbo : Nat) : Prop where
  fresh : m0.Fresh
  h' : MapAt m0 ob ooff g so
  dj : pb ≠ ob ∨ off + 48 ≤ ooff ∨ ooff + 48 ≤ off
  so' : ∀ hb, Storage m0 ob ooff hb → hb ≠ pb
  ho : ∀ b, Storage m0 ob ooff b → b = hbo
  plt : pb < m0.next
  pg : pb ≠ g
  hop : hbo ≠ pb
  hoR : ¬Storage mR pb off hbo
  nRob : ¬Storage mR pb off ob
  low : ∀ b, Storage mR pb off b → b < m0.next → Storage m0 pb off b

/-- The loop's head, block 5, after the slots below `j`. -/
structure LoopAt (m0 mR : Mem) (pb off ob ooff g : Nat) (st so : MapState) (hbs hbo hbT : Nat) (H : List Nat)
    (j : Nat) (mz m : Mem) (L : List Nat) : Prop where
  env : Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] mz m L
    (σL pb off ob ooff j)
  twin : Twin mR mz pb off ob ooff g st so hbs hbo j
  dT : (mR.blocks hbT).alive = false → (mz.blocks hbT).alive = false
  gl : m.globals = m0.globals
  glz : mz.globals = m0.globals
  jle : j ≤ so.map.mask

/-- The blocks a loop frame tracks: below its memory's next, none of its locals. -/
private theorem _root_.TbcHeap.Lowered.MapInt.Env.zall {f : Func} {m0 mz m : Mem} {rs : List (Value × Nat)} {own : Nat → Prop}
    {H L : List Nat} {σ : Nat → Option Cells} {a b c d e x : Nat} (E : Env f m0 rs own H [a, b, c, d, e, x] mz m L σ) :
    ∀ z, z ∈ [a, b, c, d, e] → z < m.next ∧ z ∉ L := fun z hz =>
  ⟨E.zlt z (List.mem_append_left [x] hz), E.zap z (List.mem_append_left [x] hz)⟩

/-- What a call returned to leaves of the globals: as the run started. -/
theorem after_glob {P : Program} {o : Oracle} {n : Nat} {s : State} {fr : Frame} {v : Option Value} {m' : Mem}
    (h : (P.run o n s).After fr [] (.ret v) m') : m'.globals = s.mem.globals := by
  rw [← h.1]; exact TbcHeap.LoadFrame.run_globals n s

/-- `other`'s storage, while it has slots. -/
theorem Twin.store {mR m : Mem} {pb off ob ooff g : Nat} {st so : MapState} {hbs hbo j : Nat}
    (T : Twin mR m pb off ob ooff g st so hbs hbo j) (hM : 0 < so.map.mask) :
    m.read (.ptr ob (ooff + 8) 0) .ptr = some (.ptr hbo 0 0) ∧
      m.read (.ptr ob (ooff + 16) 0) .ptr = some (.ptr hbo (so.map.mask + 9) 0) ∧ StorageAt m hbo so.map ∧
      hbo ≠ ob ∧ hbo ≠ g ∧ 9 * (so.map.mask + 1) ≤ ptrdiffMax := by
  rcases T.other.storage with ⟨h0, -⟩ | ⟨-, -, hpd, hb, n1, n2, r8, r16, sto⟩
  · omega
  have e : hb = hbo := T.hbo hb ⟨⟨_, T.other.mask, hM⟩, r8⟩
  subst e
  exact ⟨r8, r16, sto, n1, n2, hpd⟩

section Loop

variable {m0 mR : Mem} {pb off ob ooff g : Nat} {st so : MapState} {hbs hbo hbT : Nat} {H : List Nat}

theorem DCtx.olt (C : DCtx m0 mR pb off ob ooff g so hbs hbo) : ob < m0.next := own_lt C.h'.own C.fresh
theorem DCtx.glt (C : DCtx m0 mR pb off ob ooff g so hbs hbo) : g < m0.next := own_lt C.h'.global.2.1 C.fresh
theorem DCtx.Mlt (C : DCtx m0 mR pb off ob ooff g so hbs hbo) : so.map.mask < 2 ^ 60 := C.h'.locMaskLt

/-- Block 7, `++index`, back to the loop's head. -/
theorem lp_inc (C : DCtx m0 mR pb off ob ooff g so hbs hbo) {j : Nat} {mz m : Mem} {L : List Nat}
    {σ : Nat → Option Cells}
    (E : Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h1 : σ 1 = some [(0, .ptr, .ptr ob ooff 0)])
    (h20 : σ 20 = some [(0, u64, .int j)]) (T : Twin mR mz pb off ob ooff g st so hbs hbo (j + 1))
    (dT : (mR.blocks hbT).alive = false → (mz.blocks hbT).alive = false) (gl : m.globals = m0.globals)
    (glz : mz.globals = m0.globals) (hj : j < so.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m', Reach program orc (St m k (F operator_Fn_3 L 7 0)) (St m' k (F operator_Fn_3 L 5 0)) ∧
      LoopAt m0 mR pb off ob ooff g st so hbs hbo hbT H (j + 1) mz m' L := by
  have Mlt := C.Mlt
  obtain ⟨m1, s1, E1, -⟩ := g_assign (P := program) (o := orc) (k := k) (b := 7) (i := 0) (x := 20)
    (v := .int (j + 1 : Nat)) E rfl h20 rfl (rvalue_binop' (E.int (x := 20) h20 (.head _) rfl) (int_const 1)
      (g_add_eval (a := j) (b := 1) (by omega) (by decide) (by omega))) (g_u64 (by omega))
  have R := (Reach.one s1).step (g_goto rfl)
  refine ⟨m1, R, ⟨E1.weaken fun x cs h => ?_, T, dT, (Reach.glob R).trans gl, glz, by omega⟩⟩
  simp only [σL] at h
  refine ⟨cs, ?_, fun _ h => h⟩
  split at h
  · cases h; subst_vars; simpa [upd] using h0
  split at h
  · cases h; subst_vars; simpa [upd] using h1
  split at h
  · cases h; subst_vars; simp [upd]
  · cases h

set_option maxHeartbeats 16000000 in
/-- Block 9, a full slot `j` of `other`: its key hashed, and the key and its value `add`ed into `this`, which
has room. -/
theorem lp_full (C : DCtx m0 mR pb off ob ooff g so hbs hbo) {j : Nat} {mz m : Mem} {L : List Nat}
    {σ : Nat → Option Cells}
    (E0 : Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h1 : σ 1 = some [(0, .ptr, .ptr ob ooff 0)])
    (h20 : σ 20 = some [(0, u64, .int j)]) (T : Twin mR mz pb off ob ooff g st so hbs hbo j)
    (dT : (mR.blocks hbT).alive = false → (mz.blocks hbT).alive = false) (gl : m.globals = m0.globals)
    (glz : mz.globals = m0.globals) (hj : j < so.map.mask) (hf : (so.map.control j).isFull = true)
    (orc : Oracle) (k : Nat) :
    ∃ m' L' k', Reach program orc (St m k (F operator_Fn_3 L 9 0)) (St m' k' (F operator_Fn_3 L' 7 0)) ∧
      Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] m' m' L'
        (σL pb off ob ooff j) ∧
      Twin mR m' pb off ob ooff g st so hbs hbo (j + 1) ∧
      ((mR.blocks hbT).alive = false → (m'.blocks hbT).alive = false) ∧ m'.globals = m0.globals := by
  have Mlt := C.Mlt
  have hlen : L.length = 35 := by rw [E0.len]; rfl
  have E : Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] mz m L
      (σL pb off ob ooff j) := E0.weaken fun x cs h => by
    simp only [σL] at h
    refine ⟨cs, ?_, fun _ h => h⟩
    split at h
    · cases h; subst_vars; exact h0
    split at h
    · cases h; subst_vars; exact h1
    split at h
    · cases h; subst_vars; exact h20
    · cases h
  have Tm := E.twin T (gl.trans glz.symm)
  have Dm : (mR.blocks hbT).alive = false → (m.blocks hbT).alive = false := fun d => by
    rw [E.frz hbT (by simp)]; exact dT d
  obtain ⟨-, -, Sm, -, -, hpd⟩ := Tm.store (by omega)
  obtain ⟨⟨k0, v0⟩, he⟩ : ∃ e, so.map.entries j = some e := Option.isSome_iff_exists.1 (Tm.other.inv.2.2.2 j hj hf)
  obtain ⟨hk0, hv0⟩ := Tm.other.keys j hj k0 v0 he
  have hM9 : 9 * (so.map.mask + 1) ≤ ptrdiffMax := hpd
  -- `&other.entriesMut()[index]`.
  obtain ⟨m1, s1, E1, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 9) (i := 0) (x := 28) E rfl rfl
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 9) (i := 1) (x := 29)
    (v := .ptr m.next 0 0) E1 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨o28, z28⟩ := E2.ownsz (x := 28) (bx := m.next) rfl (by simp [hlen]) rfl
  have R2' := (Reach.one s1).trans R2
  have T2 := E2.twin T (by rw [Reach.glob R2', gl, glz])
  have D2 : (mR.blocks hbT).alive = false → (m2.blocks hbT).alive = false := fun d => by
    rw [E2.frz hbT (by simp)]; exact dT d
  obtain ⟨c8, c16, S2, -, -, -⟩ := T2.store (by omega)
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 9) (i := 3) (f := operator_Fn_3)
    (dest := none) rfl (g_ops2 (E2.var (x := 29) rfl (.head _) rfl) (E2.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (entriesMut_correct (.ptr m.next 0 0) ob ooff (.ptr hbo (so.map.mask + 9) 0) so.map.mask)
    ⟨E2.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o28.root 0,
      fun _ _ _ e => by cases e; rw [z28]; simp [LocalTy.size], T2.other.own, T2.other.fits, c16, T2.other.mask,
      by show so.map.mask < 2 ^ 64; omega, Or.inr ⟨hbo, so.map.mask + 9, rfl, S2.own.1⟩,
      fun _ _ _ e => by cases e; have := C.olt; have := E2.inv.next; have := E.inv.next; omega⟩
  rcases r3 with ((_ | _) | _ | _) <;> try exact hp3.elim
  obtain ⟨rp3, rn3, W3⟩ := hp3
  obtain ⟨k3, R3⟩ := g_back rfl ha3
  have E3 := E2.wrote (x := 28) (by simp [hlen]) rfl rfl W3
    [(0, .ptr, .ptr hbo (so.map.mask + 9) 0), (8, u64, .int (so.map.mask : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp3; exact rn3)
  have T3 := T2.keeps W3.keeps (fun z hz => (E2.zall z hz).1)
    (fun z hz _ _ _ e => by cases e; exact E2.zne (x := 28) (bx := m.next) (List.mem_append_left [hbT] hz) (by simp [hlen]))
    (Reach.glob R3)
  have D3 : (mR.blocks hbT).alive = false → (m3.blocks hbT).alive = false := fun d =>
    W3.keeps.dead hbT (E2.zlt hbT (by simp)) (D2 d)
  obtain ⟨m4, s4, E4, -⟩ := g_live (P := program) (o := orc) (k := k3) (b := 9) (i := 4) (x := 30) E3 rfl rfl
  obtain ⟨o28', r28a⟩ := E4.cell (x := 28) rfl (bx := m.next) (by simp [hlen]) (.head _)
  have r28b := (E4.cell (x := 28) rfl (bx := m.next) (by simp [hlen]) (.tail _ (.head _))).2
  have T4 := E4.twin T3 (Reach.glob (Reach.one s4))
  obtain ⟨-, -, S4, -, -, -⟩ := T4.store (by omega)
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := g_call (P := program) (o := orc) (k := k3) (b := 9) (i := 5) (f := operator_Fn_3)
    (dest := some (.var 30)) rfl (g_ops2 (E4.var (x := 29) rfl (.head _) rfl) (E4.var (x := 20) rfl (.head _) rfl))
    (by decide +kernel) (indexEntry_correct (.ptr m.next 0 0) hbo (so.map.mask + 9) 0 so.map.mask j)
    ⟨E4.inv.fresh, rfl, by omega, o28'.root.canRead 0, r28a, r28b, S4.own.1, by rw [S4.size]; omega⟩
  obtain ⟨p5, rfl⟩ : ∃ p, r5 = .ret (some p) := by
    rcases r5 with ((_ | p) | _ | _)
    · exact hp5.elim
    · exact ⟨p, rfl⟩
    · exact absurd hp5.1 (by omega)
    · exact hp5.elim
  obtain ⟨-, rfl, ld5⟩ := hp5
  have E5l := E4.loads ld5
  have T5 := T4.keeps (ld5.keeps .null 0) (fun z hz => (E4.zall z hz).1) (fun z hz _ _ _ e => by cases e)
    (after_glob ha5)
  have g4 : m4.globals = m0.globals := (Reach.glob ((R2'.trans R3).step s4)).trans gl
  have g5 : m5.globals = m0.globals := (after_glob ha5).trans g4
  have D5 : (mR.blocks hbT).alive = false → (m5.blocks hbT).alive = false := fun d =>
    ld5.dead hbT (E4.zlt hbT (by simp)) (by rw [E4.frz hbT (by simp)]; exact D3 d)
  obtain ⟨k5, m6, R6, E6, -⟩ := g_backv E5l rfl ha5 (x := 30) rfl rfl rfl
  -- `auto& entry = ...`, the entries' span ends.
  obtain ⟨m7, R7, E7, -⟩ := g_live_assign (P := program) (o := orc) (k := k5) (b := 9) (i := 6) (x := 31)
    (v := .ptr hbo (so.map.mask + 9 + 8 * j) 0) E6 rfl rfl rfl
    (fun m' E' => rvalue_use (E'.var (x := 30) rfl (.head _) rfl)) rfl
  obtain ⟨m8, s8, E8, -⟩ := g_dead (P := program) (o := orc) (k := k5) (b := 9) (i := 8) (x := 28) E7 rfl
    (by rw [E7.len]; decide)
  have P8 := (((R2'.trans R3).step s4).trans R6 |>.trans R7).step s8
  have g8 : m8.globals = m0.globals := (Reach.glob P8).trans gl
  -- `hashOf(entry.key)`.
  obtain ⟨m9, s9, E9, -⟩ := g_live (P := program) (o := orc) (k := k5) (b := 9) (i := 9) (x := 32) E8 rfl rfl
  have g9 : m9.globals = m0.globals := (Reach.glob (P8.step s9)).trans gl
  have T9 := E9.twin T5 (g9.trans g5.symm)
  obtain ⟨-, -, S9, -, -, -⟩ := T9.store (by omega)
  obtain ⟨n10, r10, m10, hp10, ha10⟩ := g_call (P := program) (o := orc) (k := k5) (b := 9) (i := 10)
    (f := operator_Fn_3) (dest := some (.var 32)) rfl
    (g_ops1 (E9.at (r := 31) (off := 0) rfl (.head _) rfl S9.own (by rw [Nat.add_zero]; exact (S9.entries j hj k0 v0 he).1)))
    (by decide +kernel) (hashOf_correct k0 hk0) ⟨E9.inv.fresh, rfl⟩
  obtain ⟨rfl, u10⟩ : r10 = .ret (some (.int (hashOf k0))) ∧ Untouched m9 m10 := by
    rcases r10 with ((_ | w) | _ | _) <;> try exact hp10.elim
    obtain ⟨rfl, u⟩ := hp10; exact ⟨rfl, u⟩
  have ld10 := Untouched.loads u10
  have g10 : m10.globals = m0.globals := (after_glob ha10).trans g9
  have T10 := T9.keeps (ld10.keeps .null 0) (fun z hz => (E9.zall z hz).1) (fun z hz _ _ _ e => by cases e)
    (after_glob ha10)
  have D10 : (mR.blocks hbT).alive = false → (m10.blocks hbT).alive = false := fun d =>
    ld10.dead hbT (E9.zlt hbT (by simp)) (by rw [E9.frz hbT (by simp)]; exact D5 d)
  obtain ⟨k10, m11, R11, E11, -⟩ := g_backv (E9.loads ld10) rfl ha10 (x := 32) rfl rfl
    (g_u64 (LocateProof.hashOf_lt k0))
  -- `&entry.key`, `&entry.value`.
  obtain ⟨-, -, S10, -, -, -⟩ := T10.store (by omega)
  obtain ⟨m12, R12, E12, -⟩ := g_live_assign (P := program) (o := orc) (k := k10) (b := 9) (i := 11) (x := 33)
    (v := .ptr hbo (so.map.mask + 9 + 8 * j) 0) E11 rfl rfl rfl
    (fun m' E' => by
      have a1 : (m'.blocks hbo).alive = true := by rw [E'.frz hbo (by simp)]; exact S10.own.1
      have a2 : (m'.blocks hbo).size = 9 * (so.map.mask + 1) := by rw [E'.frz hbo (by simp), S10.size]
      exact rvalue_offset' (E'.var (x := 31) rfl (.head _) rfl) (int_const 0)
        (by simpa using offset_in (m := m') (t := 0) (off := so.map.mask + 9 + 8 * j) 0 a1 (by omega))) rfl
  obtain ⟨m14, R14, E14, -⟩ := g_live_assign (P := program) (o := orc) (k := k10) (b := 9) (i := 13) (x := 34)
    (v := .ptr hbo (so.map.mask + 9 + 8 * j + 4) 0) E12 rfl rfl rfl
    (fun m' E' => by
      have a1 : (m'.blocks hbo).alive = true := by rw [E'.frz hbo (by simp)]; exact S10.own.1
      have a2 : (m'.blocks hbo).size = 9 * (so.map.mask + 1) := by rw [E'.frz hbo (by simp), S10.size]
      exact rvalue_offset' (E'.var (x := 31) rfl (.head _) rfl) (int_const 4)
        (offset_in (m := m') (t := 0) (off := so.map.mask + 9 + 8 * j) 4 a1 (by omega))) rfl
  have P14 := ((P8.step s9).trans R11).trans R12 |>.trans R14
  have g14 : m14.globals = m0.globals := (Reach.glob P14).trans gl
  have T14 := E14.twin T10 (g14.trans g10.symm)
  have D14 : (mR.blocks hbT).alive = false → (m14.blocks hbT).alive = false := fun d => by
    rw [E14.frz hbT (by simp)]; exact D10 d
  -- `add(hash, std::move(entry.key), std::move(entry.value))`.
  obtain ⟨sj, hmj, hmem, hsz, hhold, hroom⟩ := T14.map
  obtain ⟨-, -, S14, -, nog14, -⟩ := T14.store (by omega)
  obtain ⟨rk14, rv14⟩ := S14.entries j hj k0 v0 he
  have absent : ∀ w, ¬ sj.map.Holds k0 w := fun w hw =>
    TbcDs.MapM.holdsBelow_fresh Tm.other.unique hj hf he w ((hhold k0 w).1 hw)
  have room : 0 < sj.growth := by
    have := TbcDs.MapM.fullBelow_lt so.map hj hf
    have hc := T14.other.count
    omega
  have hblt : hbo < m14.next := own_lt S14.own E14.inv.fresh
  obtain ⟨n15, r15, m15, hp15, ha15⟩ := g_call (P := program) (o := orc) (k := k10) (b := 9) (i := 15)
    (f := operator_Fn_3) (dest := none) rfl (g_ops4 (E14.var (x := 0) rfl (.head _) rfl)
      (E14.var (x := 32) rfl (.head _) rfl) (E14.var (x := 33) rfl (.head _) rfl) (E14.var (x := 34) rfl (.head _) rfl))
    (by decide +kernel) (add_room_grow pb off g sj (.ptr hbo (so.map.mask + 9 + 8 * j) 0)
      (.ptr hbo (so.map.mask + 9 + 8 * j + 4) 0) k0 v0)
    ⟨⟨E14.inv.fresh, rfl, hmj, hk0, hv0, absent, rk14, rv14, S14.own.root.canRead _, S14.own.root.canRead _,
      fun q hq b o t e => by
        simp at hq
        rcases hq with rfl | rfl <;> cases e <;>
          exact ⟨C.hop, nog14, hblt, fun hb hs e' => C.hoR (e' ▸ (T14.sto hb).1 hs)⟩⟩, room⟩
  rcases r15 with ((_ | _) | _ | _) <;> try exact hp15.elim
  obtain ⟨st', hm', hmem', hsz', hgr', hhold', MF⟩ := hp15
  obtain ⟨k15, R15⟩ := g_back rfl ha15
  have g15 : m15.globals = m0.globals := (after_glob ha15).trans g14
  have E15 := E14.callK MF.keeps (fun r hr => by simp at hr; subst hr; exact ⟨_, by simp [RSd], Within.refl _ _⟩)
    (fun b lt hs => Or.inl (C.low b ((T14.sto b).1 hs) lt))
    (fun b hb => ⟨fun hs => (E14.zall hbs (by simp)).2 (T14.hbs b hs ▸ hb), fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e; exact fun h => (E14.zall pb (by simp)).2 (h ▸ hb)⟩)
    MF.fresh MF.dead MF.next
  have plt14 : pb < m14.next := (E14.zall pb (by simp)).1
  have olt14 : ob < m14.next := (E14.zall ob (by simp)).1
  have glt14 : g < m14.next := (E14.zall g (by simp)).1
  have nso14 : ¬Storage m14 pb off ob := fun hs => C.nRob ((T14.sto ob).1 hs)
  have rp : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → m15.read (.ptr ob o 0) ty = m14.read (.ptr ob o 0) ty :=
    fun o ty h1 h2 => MF.keeps.read ob o 0 ty olt14 nso14 (fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e
      rcases C.dj with d | d | d
      · exact Or.inl (Ne.symm d)
      · right; right; omega
      · right; left; omega)
  have T15 : Twin mR m15 pb off ob ooff g st so hbs hbo (j + 1) := by
    refine ⟨⟨st', hm', hmem'.trans hmem, by rw [hsz', hsz, TbcDs.MapM.fullBelow_succ, if_pos hf], fun k' w => ?_,
      by omega⟩, fun b => ⟨fun hs => (T14.sto b).1 (MF.same b hs), fun hs => ?_⟩,
      fun b hs => T14.hbs b (MF.same b hs), ?_, fun b hs => T14.hbo b (Storage.of_reads hs
        (rp (ooff + 24) u64 (by omega) (by simp [MemTy.width])).symm (rp (ooff + 8) .ptr (by omega) (by simp [MemTy.width])).symm)⟩
    · rw [hhold' k' w, TbcDs.MapM.holdsBelow_succ so.map hj k' w, hhold k' w]
      constructor
      · rintro (⟨rfl, rfl⟩ | h)
        · exact Or.inr ⟨hf, he⟩
        · exact Or.inl h
      · rintro (h | ⟨-, h⟩)
        · exact Or.inr h
        · rw [he] at h; cases h; exact Or.inl ⟨rfl, rfl⟩
    · have hs14 := (T14.sto b).2 hs
      have hc' := hm'.count
      have cle := TbcDs.MapM.countBelow_mono (fun i => (st'.map.control i).isFull) (Nat.zero_le st'.map.mask)
      rcases hm'.storage with ⟨h0', -⟩ | ⟨-, -, -, hb', -, -, r8', -, -⟩
      · have : st'.map.fullCount = 0 := by unfold TbcDs.MapM.fullCount; rw [h0']; rfl
        omega
      have s' : Storage m15 pb off hb' := ⟨⟨_, hm'.mask, by
        have := countBelow_le (fun i => (st'.map.control i).isFull) st'.map.mask
        unfold TbcDs.MapM.fullCount at hc'; omega⟩, r8'⟩
      have e1 := T14.hbs hb' (MF.same hb' s')
      have e2 := T14.hbs b hs14
      rw [e2, ← e1]; exact s'
    · refine T14.other.part rp (MF.keeps.owned ob olt14 nso14 T14.other.own)
        (MF.keeps.root ob _ olt14 nso14 T14.other.own.root).2.1
        (Same.of_keepsOut MF.keeps glt14 (fun hs => (hmj.storage_ne E14.inv.fresh hs).2.1 rfl)
          (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact Ne.symm C.pg))
        (fun hb hs => by
          rw [T14.hbo hb hs]
          exact Same.of_keepsOut MF.keeps hblt (fun hs' => C.hoR ((T14.sto hbo).1 hs'))
            (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact C.hop))
        (after_glob ha15)
  have D15 : (mR.blocks hbT).alive = false → (m15.blocks hbT).alive = false := fun d =>
    MF.keeps.dead hbT (E14.zlt hbT (by simp)) (D14 d)
  refine ⟨m15, _, k15, P14.trans R15 |>.step (g_goto rfl), E15.weaken fun x cs h => ?_, T15, D15, g15⟩
  simp only [σL] at h
  refine ⟨cs, ?_, fun _ h => h⟩
  split at h
  · rename_i hx; subst hx; cases h; rfl
  split at h
  · rename_i hx; subst hx; cases h; rfl
  split at h
  · rename_i hx; subst hx; cases h; rfl
  · cases h


set_option maxHeartbeats 16000000 in
/-- One slot: blocks 5 and 6, `other`'s control byte; block 9 for a full slot; block 7. -/
theorem lp_iter (C : DCtx m0 mR pb off ob ooff g so hbs hbo) {j : Nat} {mz m : Mem} {L : List Nat}
    (LA : LoopAt m0 mR pb off ob ooff g st so hbs hbo hbT H j mz m L) (hj : j < so.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m' L' mz' k', Reach program orc (St m k (F operator_Fn_3 L 5 0)) (St m' k' (F operator_Fn_3 L' 5 0)) ∧
      LoopAt m0 mR pb off ob ooff g st so hbs hbo hbT H (j + 1) mz' m' L' := by
  have E := LA.env
  have T := LA.twin
  have Mlt := C.Mlt
  have hlen : L.length = 35 := by rw [E.len]; rfl
  have Tm := E.twin T (LA.gl.trans LA.glz.symm)
  obtain ⟨-, -, Sm, -, -, hpd⟩ := Tm.store (by omega)
  have cb := ctrlByte_bounds (Tm.other.bits j (by omega))
  -- Block 5: `index < other.mask_`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 22) (v := .int 1)
    E rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 20) rfl (.head _) rfl)
      (E'.atInt (r := 1) rfl (.head _) rfl (Mem.Own.of_block_eq (E'.frz ob (by simp)) T.other.own)
        (by rw [read_of_block_eq (E'.frz ob (by simp))]; exact T.other.mask))
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_left hj])) rfl
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 5) (i := 2) (l := 6) rfl (E1.int (x := 22) rfl (.head _) rfl) rfl
  -- Block 6: `other.controlView()[index]`.
  obtain ⟨m3, s3, E3, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 6) (i := 0) (x := 23) E1 rfl rfl
  obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 1) (x := 24)
    (v := .ptr m1.next 0 0) E3 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨o23, z23⟩ := E4.ownsz (x := 23) (bx := m1.next) rfl (by simp [hlen]) rfl
  have P4 := (R1.step s2 |>.step s3).trans R4
  have g4 : m4.globals = m0.globals := (Reach.glob P4).trans LA.gl
  have T4 := E4.twin T (g4.trans LA.glz.symm)
  have D4 : (mR.blocks hbT).alive = false → (m4.blocks hbT).alive = false := fun d => by
    rw [E4.frz hbT (by simp)]; exact LA.dT d
  obtain ⟨c8, -, S4, -, -, -⟩ := T4.store (by omega)
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := g_call (P := program) (o := orc) (k := k) (b := 6) (i := 3) (f := operator_Fn_3)
    (dest := none) rfl (g_ops2 (E4.var (x := 24) rfl (.head _) rfl) (E4.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (controlView_correct (.ptr m1.next 0 0) ob ooff (.ptr hbo 0 0) so.map.mask)
    ⟨E4.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o23.root 0,
      fun _ _ _ e => by cases e; rw [z23]; simp [LocalTy.size], T4.other.own, T4.other.fits, c8, T4.other.mask,
      by show so.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hbo, 0, rfl, S4.own.1⟩,
      fun _ _ _ e => by cases e; have := C.olt; have := E.inv.next; have := E1.inv.next; omega⟩
  rcases r5 with ((_ | _) | _ | _) <;> try exact hp5.elim
  obtain ⟨rp5, rn5, W5⟩ := hp5
  obtain ⟨k5, R5⟩ := g_back rfl ha5
  have E5 := E4.wrote (x := 23) (by simp [hlen]) rfl rfl W5 [(0, .ptr, .ptr hbo 0 0), (8, u64, .int (so.map.mask + 8 : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp5; exact rn5)
  have T5 := T4.keeps W5.keeps (fun z hz => (E4.zall z hz).1)
    (fun z hz _ _ _ e => by cases e; exact E4.zne (x := 23) (bx := m1.next) (List.mem_append_left [hbT] hz) (by simp [hlen]))
    (Reach.glob R5)
  have g5 : m5.globals = m0.globals := (Reach.glob R5).trans g4
  have D5 : (mR.blocks hbT).alive = false → (m5.blocks hbT).alive = false := fun d =>
    W5.keeps.dead hbT (E4.zlt hbT (by simp)) (D4 d)
  obtain ⟨m6, s6, E6, -⟩ := g_live (P := program) (o := orc) (k := k5) (b := 6) (i := 4) (x := 25) E5 rfl rfl
  obtain ⟨o23', r23a⟩ := E6.cell (x := 23) rfl (bx := m1.next) (by simp [hlen]) (.head _)
  have r23b := (E6.cell (x := 23) rfl (bx := m1.next) (by simp [hlen]) (.tail _ (.head _))).2
  have g6 : m6.globals = m0.globals := (Reach.glob (Reach.one s6)).trans g5
  have T6 := E6.twin T5 (g6.trans g5.symm)
  obtain ⟨-, -, S6, -, -, -⟩ := T6.store (by omega)
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := g_call (P := program) (o := orc) (k := k5) (b := 6) (i := 5) (f := operator_Fn_3)
    (dest := some (.var 25)) rfl (g_ops2 (E6.var (x := 24) rfl (.head _) rfl) (E6.var (x := 20) rfl (.head _) rfl))
    (by decide +kernel) (indexConstByte_correct (.ptr m1.next 0 0) hbo 0 0 (so.map.mask + 8) j)
    ⟨E6.inv.fresh, rfl, by omega, o23'.root.canRead 0, r23a, r23b, S6.own.1, by rw [S6.size]; omega⟩
  obtain ⟨p7, rfl⟩ : ∃ p, r7 = .ret (some p) := by
    rcases r7 with ((_ | p) | _ | _)
    · exact hp7.elim
    · exact ⟨p, rfl⟩
    · exact absurd hp7.1 (by omega)
    · exact hp7.elim
  obtain ⟨-, rfl, ld7⟩ := hp7
  rw [show 0 + 1 * j = j by omega] at ha7
  have T7 := T6.keeps (ld7.keeps .null 0) (fun z hz => (E6.zall z hz).1) (fun z hz _ _ _ e => by cases e)
    (after_glob ha7)
  have g7 : m7.globals = m0.globals := (after_glob ha7).trans g6
  have D7 : (mR.blocks hbT).alive = false → (m7.blocks hbT).alive = false := fun d =>
    ld7.dead hbT (E6.zlt hbT (by simp)) (by rw [E6.frz hbT (by simp)]; exact D5 d)
  obtain ⟨k7, m8, R8, E8, -⟩ := g_backv (E6.loads ld7) rfl ha7 (x := 25) rfl rfl rfl
  -- `(int) byte >= 0`.
  obtain ⟨-, -, S7, -, -, -⟩ := T7.store (by omega)
  obtain ⟨m9, R9, E9, -⟩ := g_live_assign (P := program) (o := orc) (k := k7) (b := 6) (i := 6) (x := 26)
    (v := .int (ctrlByte (so.map.control j))) E8 rfl rfl rfl
    (fun m' E' => rvalue_cast_eq (E'.atInt (r := 25) (off := 0) rfl (.head _) rfl
      (Mem.Own.of_block_eq (E'.frz hbo (by simp)) S7.own)
      (by
        rw [Nat.add_zero, read_of_block_eq (E'.frz hbo (by simp))]
        have := S7.ctrl j (by omega)
        rwa [Nat.zero_add] at this)) (g_wrap32 (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  obtain ⟨m10, R10, E10, -⟩ := g_live_assign (P := program) (o := orc) (k := k7) (b := 6) (i := 8) (x := 27)
    (v := .int (if 0 ≤ ctrlByte (so.map.control j) then 1 else 0)) E9 rfl rfl rfl
    (fun m' E' => rvalue_binop' (int_const 0) (E'.int (x := 26) rfl (.head _) rfl) (g_le32 (by omega) (by omega)))
    (by split <;> rfl)
  obtain ⟨m11, s11, E11, -⟩ := g_dead (P := program) (o := orc) (k := k7) (b := 6) (i := 10) (x := 23) E10 rfl
    (by rw [E10.len]; decide)
  have P11 := (((((P4.trans R5).step s6).trans R8).trans R9).trans R10).step s11
  have g11 : m11.globals = m0.globals := (Reach.glob P11).trans LA.gl
  by_cases hf : (so.map.control j).isFull = true
  · have pos : 0 ≤ ctrlByte (so.map.control j) := by
      rcases Int.lt_or_le (ctrlByte (so.map.control j)) 0 with h | h
      · have := (ctrlByte_neg (c := so.map.control j)).1 h; rw [hf] at this; cases this
      · exact h
    have s12 := g_br (P := program) (o := orc) (k := k7) (m := m11) (f := operator_Fn_3) (b := 6) (i := 11) (l := 9) rfl
      (E11.int (x := 27) rfl (.head _) rfl) (by simp [pos])
    obtain ⟨m13, L13, k13, R13, E13, T13, D13, g13⟩ := lp_full C E11 rfl rfl rfl T7 D7 g11 g7 hj hf orc k7
    obtain ⟨m14, R14, LA14⟩ := lp_inc C E13 rfl rfl rfl T13 D13 g13 g13 hj orc k13
    exact ⟨m14, L13, m13, k13, P11.step s12 |>.trans R13 |>.trans R14, LA14⟩
  · have neg : ctrlByte (so.map.control j) < 0 := ctrlByte_neg.2 (by simpa using hf)
    have s12 := g_br (P := program) (o := orc) (k := k7) (m := m11) (f := operator_Fn_3) (b := 6) (i := 11) (l := 7) rfl
      (E11.int (x := 27) rfl (.head _) rfl) (by simp [show ¬ 0 ≤ ctrlByte (so.map.control j) by omega])
    obtain ⟨m14, R14, LA14⟩ := lp_inc C E11 rfl rfl rfl (T7.skip (by simpa using hf)) D7 g11 g7 hj orc k7
    exact ⟨m14, _, m7, k7, P11.step s12 |>.trans R14, LA14⟩

/-- The loop, to its last slot. -/
theorem lp_loop (C : DCtx m0 mR pb off ob ooff g so hbs hbo) (orc : Oracle) :
    ∀ d j (mz m : Mem) (L : List Nat) (k : Nat), so.map.mask - j = d →
      LoopAt m0 mR pb off ob ooff g st so hbs hbo hbT H j mz m L →
      ∃ m' L' mz' k', Reach program orc (St m k (F operator_Fn_3 L 5 0)) (St m' k' (F operator_Fn_3 L' 5 0)) ∧
        LoopAt m0 mR pb off ob ooff g st so hbs hbo hbT H so.map.mask mz' m' L'
  | 0, j, mz, m, L, k, hd, LA => by
    have : j = so.map.mask := by have := LA.jle; omega
    subst this
    exact ⟨m, L, mz, k, Reach.refl _, LA⟩
  | d + 1, j, mz, m, L, k, hd, LA => by
    obtain ⟨m1, L1, mz1, k1, R1, LA1⟩ := lp_iter C LA (by omega) orc k
    obtain ⟨m', L', mz', k', R', LA'⟩ := lp_loop C orc d (j + 1) mz1 m1 L1 k1 (by omega) LA1
    exact ⟨m', L', mz', k', R1.trans R', LA'⟩

/-- `other`'s storage on entry, while it has slots. -/
theorem DCtx.sto0 (C : DCtx m0 mR pb off ob ooff g so hbs hbo) (hM : 0 < so.map.mask) : Storage m0 ob ooff hbo := by
  rcases C.h'.storage with ⟨h0, -⟩ | ⟨-, -, -, hb, -, -, r8, -, -⟩
  · omega
  have hs : Storage m0 ob ooff hb := ⟨⟨_, C.h'.mask, hM⟩, r8⟩
  rw [← C.ho hb hs]; exact hs

set_option maxHeartbeats 16000000 in
/-- The loop's exit: block 5 past the last slot, and block 8's `other.release()`, which leaves `other` empty and
frees its storage. -/
theorem lp_exit (C : DCtx m0 mR pb off ob ooff g so hbs hbo) {mz m : Mem} {L : List Nat}
    (LA : LoopAt m0 mR pb off ob ooff g st so hbs hbo hbT H so.map.mask mz m L) (orc : Oracle) (k : Nat) :
    ∃ m' L' k', Reach program orc (St m k (F operator_Fn_3 L 5 0)) (St m' k' (F operator_Fn_3 L' 8 1)) ∧
      Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] m' m' L'
        (σL pb off ob ooff so.map.mask) ∧
      (∃ sF : MapState, MapAt m' pb off g sF ∧ sF.memory = st.memory ∧ sF.size = so.size ∧
        ∀ k v, sF.map.Holds k v ↔ so.map.Holds k v) ∧
      (∀ b, Storage m' pb off b ↔ Storage mR pb off b) ∧ MapAt m' ob ooff g (emptyState so.memory) ∧
      (∀ hb, Storage m0 ob ooff hb → (m'.blocks hb).alive = false) ∧
      ((mR.blocks hbT).alive = false → (m'.blocks hbT).alive = false) ∧ m'.globals = m0.globals := by
  have E := LA.env
  have Mlt := C.Mlt
  have hlen : L.length = 35 := by rw [E.len]; rfl
  -- Block 5: `index < other.mask_`, no more.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 22) (v := .int 0)
    E rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 20) rfl (.head _) rfl)
      (E'.atInt (r := 1) rfl (.head _) rfl (Mem.Own.of_block_eq (E'.frz ob (by simp)) LA.twin.other.own)
        (by rw [read_of_block_eq (E'.frz ob (by simp))]; exact LA.twin.other.mask))
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_right (by omega)])) rfl
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 5) (i := 2) (l := 8) rfl (E1.int (x := 22) rfl (.head _) rfl) rfl
  have P2 := R1.step s2
  have g2 : m1.globals = m0.globals := (Reach.glob P2).trans LA.gl
  have T := E1.twin LA.twin (g2.trans LA.glz.symm)
  have D1 : (mR.blocks hbT).alive = false → (m1.blocks hbT).alive = false := fun d => by
    rw [E1.frz hbT (by simp)]; exact LA.dT d
  -- Block 8: `other.release()`.
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 8) (i := 0) (f := operator_Fn_3)
    (dest := none) rfl (g_ops1 (E1.var (x := 1) rfl (.head _) rfl)) (by decide +kernel) (life_release_correct ob ooff g so)
    ⟨E1.inv.fresh, rfl, T.other⟩
  obtain ⟨rfl, hE3, KO3, freed3, fresh3, dead3, next3⟩ : r3 = .ret none ∧ MapAt m3 ob ooff g (emptyState so.memory) ∧
      KeepsOut m1.next m1 m3 [(.ptr ob ooff 0, 48)] (Storage m1 ob ooff) ∧
      (∀ hb, Storage m1 ob ooff hb → (m3.blocks hb).alive = false) ∧ m3.Fresh ∧ m3.DeadFrom m1.next ∧
      m1.next ≤ m3.next := by
    rcases r3 with ((_ | _) | _ | _) <;> try exact hp3.elim
    exact ⟨rfl, hp3⟩
  obtain ⟨k3, R3⟩ := g_back rfl ha3
  have g3 : m3.globals = m0.globals := (after_glob ha3).trans g2
  have plt1 : pb < m1.next := (E1.zall pb (by simp)).1
  have glt1 : g < m1.next := (E1.zall g (by simp)).1
  obtain ⟨sF, hmF, hmem, hsz, hhold, -⟩ := T.map
  have nsp : ¬Storage m1 ob ooff pb := fun hs => C.hop ((T.hbo pb hs).symm)
  have nsg : ¬Storage m1 ob ooff g := fun hs => (T.other.storage_ne E1.inv.fresh hs).2.1 rfl
  have nss : ∀ b, Storage m1 pb off b → ¬Storage m1 ob ooff b := fun b hs ho => by
    have e := T.hbo b ho; subst e; exact C.hoR ((T.sto _).1 hs)
  have rp : ∀ o ty, off ≤ o → o + ty.width ≤ off + 48 → m3.read (.ptr pb o 0) ty = m1.read (.ptr pb o 0) ty :=
    fun o ty h1 h2 => KO3.read pb o 0 ty plt1 nsp (fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e
      rcases C.dj with d | d | d
      · exact Or.inl d
      · right; left; omega
      · right; right; omega)
  have hm3 : MapAt m3 pb off g sF := hmF.part rp (KO3.owned pb plt1 nsp hmF.own)
    (KO3.root pb _ plt1 nsp hmF.own.root).2.1
    (Same.of_keepsOut KO3 glt1 nsg (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact fun e => T.other.apart e.symm))
    (fun hb hs => Same.of_keepsOut KO3 (hmF.storage_ne E1.inv.fresh hs).2.2 (nss hb hs) (fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e; exact fun e' => C.nRob (e' ▸ (T.sto hb).1 hs)))
    (after_glob ha3)
  have sto3 : ∀ b, Storage m3 pb off b ↔ Storage mR pb off b := fun b =>
    ⟨fun hs => (T.sto b).1 (Storage.of_reads hs (rp (off + 24) u64 (by omega) (by simp [MemTy.width])).symm
        (rp (off + 8) .ptr (by omega) (by simp [MemTy.width])).symm),
     fun hs => Storage.of_reads ((T.sto b).2 hs) (rp (off + 24) u64 (by omega) (by simp [MemTy.width]))
        (rp (off + 8) .ptr (by omega) (by simp [MemTy.width]))⟩
  have E3 := E1.callK KO3 (fun r hr => by simp at hr; subst hr; exact ⟨_, by simp [RSd], Within.refl _ _⟩)
    (fun b lt hs => Or.inr (by
      have e := T.hbo b hs; subst e
      have hM : 0 < so.map.mask := by obtain ⟨⟨M, rM, pM⟩, -⟩ := hs; rw [T.other.mask] at rM; cases rM; omega
      exact C.sto0 hM))
    (fun b hb => ⟨fun hs => (E1.zall hbo (by simp)).2 (T.hbo b hs ▸ hb), fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e; exact fun h => (E1.zall ob (by simp)).2 (h ▸ hb)⟩)
    fresh3 dead3 next3
  refine ⟨m3, _, k3, P2.trans R3, E3.weaken fun x cs h => ?_,
    ⟨sF, hm3, hmem, by rw [hsz, TbcDs.MapM.fullBelow_mask, T.other.count],
      fun k v => (hhold k v).trans (TbcDs.MapM.holdsBelow_mask so.map k v)⟩,
    sto3, hE3, fun hb hs => ?_, fun d => KO3.dead hbT (E1.zlt hbT (by simp)) (D1 d), g3⟩
  · simp only [σL] at h
    refine ⟨cs, ?_, fun _ h => h⟩
    split at h
    · rename_i hx; subst hx; cases h; rfl
    split at h
    · rename_i hx; subst hx; cases h; rfl
    split at h
    · rename_i hx; subst hx; cases h; rfl
    · cases h
  · have e := C.ho hb hs; subst e
    have hM : 0 < so.map.mask := by
      obtain ⟨⟨M, rM, pM⟩, -⟩ := hs; rw [C.h'.mask] at rM; cases rM; omega
    obtain ⟨c8, -, -, -, -, -⟩ := T.store hM
    exact freed3 _ ⟨⟨_, T.other.mask, hM⟩, c8⟩

end Loop


/-! ## Before and after the loop -/

/-- A `Map`'s size is below `2^59`: its full slots are at most its slots, whose block fits `PTRDIFF_MAX`. -/
private theorem _root_.TbcHeap.Lowered.MapInt.MapAt.size_lt {m : Mem} {pb off g : Nat} {st : MapState}
    (h : MapAt m pb off g st) : st.size < 2 ^ 59 := by
  have hc := h.count
  have hle := countBelow_le (fun i => (st.map.control i).isFull) st.map.mask
  have hf : st.map.fullCount ≤ st.map.mask := hle
  rcases h.storage with ⟨h0, -⟩ | ⟨-, -, hpd, -⟩
  · omega
  · obtain ⟨k, hk⟩ := h.inv.1
    have k59 : k ≤ 59 := by
      refine Nat.le_of_not_lt fun hk' => ?_
      have : 2 ^ 60 ≤ 2 ^ k := Nat.pow_le_pow_right (by decide) (by omega)
      simp only [ptrdiffMax] at hpd
      omega
    have : 2 ^ k ≤ 2 ^ 59 := Nat.pow_le_pow_right (by decide) k59
    omega

/-- `reserve`'s capacity for a count below `2^59` is at most `2^60 - 1`: `allocateBlock` takes it. -/
theorem reserveCap_small {count : Nat} (hc : count < 2 ^ 59) : TbcDs.MapM.reserveCap count + 1 ≤ 2 ^ 60 := by
  obtain ⟨i, h1, -, -, h4⟩ := TbcDs.MapM.reserveCap_rep (count := count) (by omega)
  refine Nat.le_of_not_lt fun hlt => ?_
  have i58 : 58 ≤ i := by
    refine Nat.le_of_not_lt fun hi => ?_
    have : 2 ^ (i + 3) ≤ 2 ^ 60 := Nat.pow_le_pow_right (by decide) (by omega)
    omega
  rcases h4 with h | h
  · omega
  · have hp : 2 ^ 60 ≤ 2 ^ (i + 2) := Nat.pow_le_pow_right (by decide) (by omega)
    unfold TbcDs.MapM.growthOf at h
    have e : 2 ^ (i + 2) - 1 + 1 = 2 ^ (i + 2) := by have := Nat.two_pow_pos (i + 2); omega
    rw [e] at h
    omega

/-- A frame after a call that allocated `hb`, the only block alive from the call's frame on, and wrote below
it within the frame's objects and owned blocks: `hb` alive with its locals. -/
private theorem _root_.TbcHeap.Lowered.MapInt.Env.grown {f : Func} {m0 m mz m' : Mem} {rs : List (Value × Nat)}
    {own : Nat → Prop} {Z L : List Nat} {σ : Nat → Option Cells} (E : Env f m0 rs own [] Z mz m L σ)
    {rs' : List (Value × Nat)} {o' : Nat → Prop} {hb : Nat}
    (k : KeepsOut m.next m m' rs' o') (hr : ∀ r ∈ rs', ∃ r' ∈ rs, Within r.1 r.2 r'.1 r'.2)
    (ho : ∀ b, b < m0.next → o' b → own b) (hl : ∀ b ∈ L, ¬ o' b ∧ ∀ r ∈ rs', Apart r.1 b)
    (fresh : m'.Fresh) (only : ∀ b, m.next ≤ b → (m'.blocks b).alive = true → b = hb) (le : m.next ≤ hb)
    (lt : hb < m'.next) : Env f m0 rs own [hb] Z m' m' L σ := by
  have K : KeepsOut m0.next m m' rs own :=
    (KeepsOut.lowOwn (k.mono (by have := E.inv.next; omega)) ho).weaken' (fun r hr' => Or.inl (hr r hr')) fun _ h => h
  have nx := E.inv.next
  have I : Inv rs own m0 m' ([hb] ++ L) := by
    refine ⟨fresh, fun b le' alv => ?_, E.inv.keeps.trans K, by omega, fun b hb' => ?_, fun b hb' => ?_⟩
    · by_cases lt' : b < m.next
      · cases hm : (m.blocks b).alive with
        | true => exact List.mem_cons_of_mem _ (by simpa using E.inv.conf b le' hm)
        | false => rw [k.dead b lt' hm] at alv; cases alv
      · rw [only b (by omega) alv]; exact List.mem_cons_self
    · rcases List.mem_cons.1 hb' with rfl | hl'
      · omega
      · exact E.inv.above b (by simpa using hl')
    · rcases List.mem_cons.1 hb' with rfl | hl'
      · exact lt
      · have := E.inv.below b (by simpa using hl'); omega
  refine ⟨I, E.nodup, fun h hh hm => ?_, E.zap, fun z hz => by have := E.zlt z hz; omega, fun _ _ => rfl, E.len,
    fun x cs hx => ?_⟩
  · rcases List.mem_singleton.1 hh with rfl
    have := E.inv.below _ (List.mem_append_right _ hm); omega
  · obtain ⟨bx, t, hl', ht, ow, sz, rd⟩ := E.loc x cs hx
    have hbx := E.below hl'
    obtain ⟨no, ap⟩ := hl bx (List.mem_of_getElem? hl')
    refine ⟨bx, t, hl', ht, k.owned bx hbx.2 no ow, by rw [(k.root bx _ hbx.2 no ow.root).2.1]; exact sz,
      fun c hc => ?_⟩
    rw [k.read bx c.1 0 c.2.1 hbx.2 no fun r hr' pb po pt e => Or.inl (ap r hr' pb po pt e)]
    exact rd c hc


set_option maxHeartbeats 4000000 in
/-- The path between allocators' return: the two `Map`s and the frame, from what the loop and the frame's
release leave. -/
theorem md_fin {pb off ob ooff g ab ao ab' ao' : Nat} {st so : MapState} {m mR mF MF : Mem}
    (fresh : m.Fresh) (h : MapAt m pb off g st) (h' : MapAt m ob ooff g so) (self : ¬(pb = ob ∧ off = ooff))
    (same : ¬(ab = ab' ∧ ao = ao'))
    (hF : ∃ sF : MapState, MapAt mF pb off g sF ∧ sF.memory = st.memory ∧ sF.size = so.size ∧
      ∀ k v, sF.map.Holds k v ↔ so.map.Holds k v)
    (stoF : ∀ b, Storage mF pb off b ↔ Storage mR pb off b) (hoF : MapAt mF ob ooff g (emptyState so.memory))
    (freedO : ∀ hb, Storage m ob ooff hb → (mF.blocks hb).alive = false)
    (kF : KeepsOut m.next m MF (RSd pb off ob ooff) (OWNd m pb off ob ooff)) (freshF : MF.Fresh)
    (nextF : m.next ≤ MF.next) (lowF : ∀ b, b < m.next → MF.blocks b = mF.blocks b)
    (stoBlk : ∀ b, Storage mR pb off b → MF.blocks b = mF.blocks b) (glF : MF.globals = mF.globals)
    (room : so.size ≤ TbcDs.MapM.growthOf st.map.mask →
      (∀ b, Storage mR pb off b ↔ Storage m pb off b) ∧ MF.DeadFrom m.next)
    (grew : TbcDs.MapM.growthOf st.map.mask < so.size →
      (∀ hb, Storage m pb off hb → (MF.blocks hb).alive = false) ∧ (∀ b, Storage mR pb off b → m.next ≤ b) ∧
        ∀ b, m.next ≤ b → (MF.blocks b).alive = true → Storage mR pb off b) :
    MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] (.ret (some (.ptr pb off 0))) MF := by
  have plt : pb < m.next := own_lt h.own fresh
  have olt : ob < m.next := own_lt h'.own fresh
  have glt : g < m.next := own_lt h'.global.2.1 fresh
  obtain ⟨sF, hmF, hmem, hsz, hhold⟩ := hF
  have rP : ∀ o ty, MF.read (.ptr pb o 0) ty = mF.read (.ptr pb o 0) ty := fun o ty =>
    read_of_block_eq (lowF pb plt) o 0 ty
  have stoMF : ∀ b, Storage MF pb off b ↔ Storage mF pb off b := fun b =>
    ⟨fun hs => Storage.of_reads hs (rP _ _).symm (rP _ _).symm, fun hs => Storage.of_reads hs (rP _ _) (rP _ _)⟩
  have hmMF : MapAt MF pb off g sF := hmF.blk (fun b hb => by
    rcases hb with rfl | rfl | hs
    · exact lowF _ plt
    · exact lowF _ glt
    · exact stoBlk b ((stoF b).1 hs)) glF
  have hoMF : MapAt MF ob ooff g (emptyState so.memory) := hoF.blk (fun b hb => by
    rcases hb with rfl | rfl | ⟨⟨M, rM, pM⟩, -⟩
    · exact lowF _ olt
    · exact lowF _ glt
    · rw [hoF.mask] at rM; cases rM; simp [emptyState] at pM) glF
  refine ⟨rfl, freshF, nextF, Or.inr ⟨self, sF, hmMF, hoMF, hmem, hsz,
    ⟨rfl, fun hc => absurd (of_decide_eq_true hc) same, hhold⟩, kF, fun hs => absurd hs same, fun _ => ⟨?_, ?_, ?_⟩⟩⟩
  · intro hb hs
    rw [lowF hb (h'.storage_ne fresh hs).2.2]; exact freedO hb hs
  · intro hr
    obtain ⟨hR, dF⟩ := room hr
    exact ⟨fun b => (stoMF b).trans ((stoF b).trans (hR b)), dF⟩
  · intro hr
    obtain ⟨fr, nw, only⟩ := grew hr
    exact ⟨fr, fun b hs => nw b ((stoF b).1 ((stoMF b).1 hs)),
      fun b le al => (stoMF b).2 ((stoF b).2 (only b le al))⟩


set_option maxHeartbeats 16000000 in
/-- After `reserve`: block 4's `index = 0`, the loop, and block 8's `other.release()`. -/
theorem df_tail {m0 M2 : Mem} {pb off ob ooff g : Nat} {st so : MapState} {hbs hbo hbT : Nat}
    (C : DCtx m0 M2 pb off ob ooff g so hbs hbo) {H L : List Nat} {σ : Nat → Option Cells} {k3 : Nat}
    (E2 : Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [] M2 M2 L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h1 : σ 1 = some [(0, .ptr, .ptr ob ooff 0)])
    (hZ : ∀ z, z ∈ [pb, ob, g, hbs, hbo, hbT] → z ∉ L ∧ z < M2.next)
    (T : Twin M2 M2 pb off ob ooff g st so hbs hbo 0) (gl : M2.globals = m0.globals) (orc : Oracle) :
    ∃ mF LF kF, Reach program orc (St M2 k3 (F operator_Fn_3 L 4 2)) (St mF kF (F operator_Fn_3 LF 8 1)) ∧
      Env operator_Fn_3 m0 (RSd pb off ob ooff) (OWNd m0 pb off ob ooff) H [pb, ob, g, hbs, hbo, hbT] mF mF LF
        (σL pb off ob ooff so.map.mask) ∧
      (∃ sF : MapState, MapAt mF pb off g sF ∧ sF.memory = st.memory ∧ sF.size = so.size ∧
        ∀ k v, sF.map.Holds k v ↔ so.map.Holds k v) ∧
      (∀ b, Storage mF pb off b ↔ Storage M2 pb off b) ∧ MapAt mF ob ooff g (emptyState so.memory) ∧
      (∀ hb, Storage m0 ob ooff hb → (mF.blocks hb).alive = false) ∧
      ((M2.blocks hbT).alive = false → (mF.blocks hbT).alive = false) ∧ mF.globals = m0.globals := by
  have hlen : L.length = 35 := by rw [E2.len]; rfl
  have z := fun x (hx : x ∈ [pb, ob, g, hbs, hbo, hbT]) => hZ x hx
  have Et := (((((E2.track (z := hbT) (z hbT (by simp)).1 (z hbT (by simp)).2).track' (z := hbo) (z hbo (by simp)).1
    (z hbo (by simp)).2).track' (z := hbs) (z hbs (by simp)).1 (z hbs (by simp)).2).track' (z := g) (z g (by simp)).1
    (z g (by simp)).2).track' (z := ob) (z ob (by simp)).1 (z ob (by simp)).2).track' (z := pb) (z pb (by simp)).1
    (z pb (by simp)).2
  -- `std::size_t index = 0`.
  obtain ⟨m3, s3, E3, -⟩ := g_live (P := program) (o := orc) (k := k3) (b := 4) (i := 2) (x := 20) Et rfl rfl
  obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 4) (i := 3) (x := 21)
    (v := .int ((0 : Nat) : Int)) E3 rfl rfl rfl (fun _ _ => rvalue_cast_eq (int_const 0) rfl) (g_u64 (by decide))
  obtain ⟨m5, s5, E5, -⟩ := g_assign (P := program) (o := orc) (k := k3) (b := 4) (i := 5) (x := 20)
    (cs := []) (v := .int ((0 : Nat) : Int)) E4 rfl rfl rfl (rvalue_use (E4.var (x := 21) rfl (.head _) rfl))
    (g_u64 (by decide))
  have R5 := ((Reach.one s3).trans R4).step s5 |>.step (g_goto rfl)
  have g5 : m5.globals = m0.globals := (Reach.glob R5).trans gl
  have E5' := E5.weaken (σ' := σL pb off ob ooff 0) fun x cs hx => by
    simp only [σL] at hx
    refine ⟨cs, ?_, fun _ h => h⟩
    split at hx
    · cases hx; subst_vars; simpa [upd] using h0
    split at hx
    · cases hx; subst_vars; simpa [upd] using h1
    split at hx
    · cases hx; subst_vars; simp [upd]
    · cases hx
  have LA : LoopAt m0 M2 pb off ob ooff g st so hbs hbo hbT H 0 M2 m5 _ := ⟨E5', T, id, g5, gl, Nat.zero_le _⟩
  obtain ⟨m6, L6, mz6, k6, R6, LA6⟩ := lp_loop C orc (so.map.mask - 0) 0 M2 m5 _ k3 rfl LA
  obtain ⟨mF, LF, kF, RF, EF, rest⟩ := lp_exit C LA6 orc k6
  exact ⟨mF, LF, kF, R5.trans R6 |>.trans RF, EF, rest⟩


set_option maxHeartbeats 16000000 in
/-- Another allocator: `clear()`, `reserve(other.size_)`, the loop, `other.release()`; `reserve`'s exception
when `malloc` refuses the block. -/
theorem mv_diff {pb off ob ooff g ab ao ab' ao' : Nat} {st so : MapState} {m M mz : Mem} {L : List Nat}
    {k1 k : Nat} (orc : Oracle) (fresh : m.Fresh) (h : MapAt m pb off g st) (h' : MapAt m ob ooff g so)
    (ap : Apart2 m pb off ob ooff) (self : ¬(pb = ob ∧ off = ooff)) (same : ¬(ab = ab' ∧ ao = ao'))
    (acc : operator_Fn_3.accepts [.ptr pb off 0, .ptr ob ooff 0] = true)
    (RIn : Reach program orc (St (m.allocLocals operator_Fn_3.locals [.ptr pb off 0, .ptr ob ooff 0]).1 k
      (F operator_Fn_3 (List.range' m.next operator_Fn_3.locals.length) 0 0)) (St M k1 (F operator_Fn_3 L 4 0)))
    (E : Env operator_Fn_3 m [] (fun _ => False) [] [] mz M L (σ01 pb off ob ooff)) :
    ∃ n r, (program.run orc n (operator_Fn_3.call m [.ptr pb off 0, .ptr ob ooff 0] k)).Ends r ∧
      (MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r
          (program.run orc n (operator_Fn_3.call m [.ptr pb off 0, .ptr ob ooff 0] k)).mem ∧
        (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) := by
  obtain ⟨dj, sp, so', ss⟩ := ap
  have plt : pb < m.next := own_lt h.own fresh
  have olt : ob < m.next := own_lt h'.own fresh
  have glt : g < m.next := own_lt h'.global.2.1 fresh
  have hgo : g ≠ ob := fun e => h'.apart e.symm
  have hgp : g ≠ pb := fun e => h.apart e.symm
  have hL : L.length = 35 := E.len
  have K := E.inv.keeps
  have gl0 : M.globals = m.globals := reach_glob RIn
  have hMn : m.next ≤ M.next := E.inv.next
  have rdM : ∀ b o ty, b < m.next → M.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty :=
    fun b o ty lt => K.read b o 0 ty lt id (by simp)
  have hM : MapAt M pb off g st := h.locKeep' fresh rdM (fun b lt ow => ⟨K.owned b lt id ow, (K.root b _ lt id ow.root).2.1⟩)
    (fun b lt => K.kind b lt) gl0
  have hM' : MapAt M ob ooff g so := h'.locKeep' fresh rdM
    (fun b lt ow => ⟨K.owned b lt id ow, (K.root b _ lt id ow.root).2.1⟩) (fun b lt => K.kind b lt) gl0
  have stoM : ∀ b, Storage M pb off b ↔ Storage m pb off b := fun b =>
    ⟨fun hs => Storage.of_reads hs (rdM _ _ _ plt).symm (rdM _ _ _ plt).symm,
     fun hs => Storage.of_reads hs (rdM _ _ _ plt) (rdM _ _ _ plt)⟩
  -- `this`'s storage on entry, if any: the block `hbT`; `other`'s: `hbo`.
  obtain ⟨hbT, hTp, hTlt, hTs⟩ : ∃ hbT, hbT ≠ pb ∧ hbT < m.next ∧ ∀ b, Storage m pb off b → b = hbT := by
    rcases h.storage with ⟨h0, -⟩ | ⟨-, -, -, hb, n1, -, r8', -, sto⟩
    · exact ⟨g, hgp, glt, fun b ⟨⟨M', rM, pM⟩, _⟩ => by rw [h.mask, h0] at rM; cases rM; omega⟩
    · exact ⟨hb, n1, own_lt sto.own fresh, fun b ⟨_, r⟩ => by rw [r8'] at r; cases r; rfl⟩
  obtain ⟨hbo, hop, holt, hos, hoS⟩ : ∃ hbo, hbo ≠ pb ∧ hbo < m.next ∧ (∀ b, Storage m ob ooff b → b = hbo) ∧
      ¬Storage m pb off hbo := by
    rcases h'.storage with ⟨h0, -⟩ | ⟨h7, -, -, hb, n1, n2, r8', -, sto⟩
    · exact ⟨g, hgp, glt, fun b ⟨⟨M', rM, pM⟩, _⟩ => by rw [h'.mask, h0] at rM; cases rM; omega,
        fun hs => (h.storage_ne fresh hs).2.1 rfl⟩
    · have hs : Storage m ob ooff hb := ⟨⟨_, h'.mask, by omega⟩, r8'⟩
      exact ⟨hb, so' hb hs, own_lt sto.own fresh, fun b ⟨_, r⟩ => by rw [r8'] at r; cases r; rfl,
        fun hs' => ss hb hb hs' hs rfl⟩
  -- `clear()`.
  obtain ⟨n1, r1, M1, hp1, ha1⟩ := g_call (P := program) (o := orc) (k := k1) (b := 4) (i := 0) (f := operator_Fn_3)
    (dest := none) rfl (g_ops1 (E.var (x := 0) rfl (.head _) rfl)) (by decide +kernel) (MapMore.clear_correct pb off g st)
    ⟨E.inv.fresh, rfl, hM⟩
  obtain ⟨rfl, st1, hm1, hmem1, hmap1, hsz1, hgr1, MF1⟩ : r1 = .ret none ∧ ∃ st1 : MapState, MapAt M1 pb off g st1 ∧
      st1.memory = st.memory ∧ st1.map = st.map.clear ∧ st1.size = 0 ∧
      st1.growth = TbcDs.MapM.growthOf st.map.mask ∧ MapFrame M M1 pb off := by
    rcases r1 with ((_ | _) | _ | _) <;> try exact hp1.elim
    exact ⟨rfl, hp1⟩
  obtain ⟨k2, R1⟩ := g_back rfl ha1
  have gl1 : M1.globals = m.globals := (after_glob ha1).trans gl0
  have E1w := E.widen (rs' := [(.ptr pb off 0, 48)]) (own' := Storage m pb off) (by simp) (by simp)
  have E1 := E1w.callK MF1.keeps (fun r hr => by simp at hr; subst hr; exact ⟨_, by simp, Within.refl _ _⟩)
    (fun b _ hs => (stoM b).1 hs)
    (fun b hb => ⟨fun hs => by
        have := (h.storage_ne fresh ((stoM b).1 hs)).2.2
        have := E1w.inv.above b (List.mem_append_right _ hb); omega,
      fun r hr => by
        simp at hr; subst hr; intro _ _ _ e; cases e; have := E1w.inv.above b (List.mem_append_right _ hb); omega⟩)
    MF1.fresh MF1.dead MF1.next
  have nsoM : ¬Storage M pb off ob := fun hs => sp ob ((stoM ob).1 hs) rfl
  have rp1 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → M1.read (.ptr ob o 0) ty = M.read (.ptr ob o 0) ty :=
    fun o ty h1 h2 => MF1.keeps.read ob o 0 ty (by omega) nsoM (fun r hr => by
      simp at hr; subst hr; intro _ _ _ e; cases e
      rcases dj with d | d | d
      · exact Or.inl (Ne.symm d)
      · right; right; omega
      · right; left; omega)
  have hm1' : MapAt M1 ob ooff g so := hM'.part rp1 (MF1.keeps.owned ob (by omega) nsoM hM'.own)
    (MF1.keeps.root ob _ (by omega) nsoM hM'.own.root).2.1
    (Same.of_keepsOut MF1.keeps (by omega) (fun hs => (hM.storage_ne E.inv.fresh hs).2.1 rfl)
      (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact hgp))
    (fun hb hs => Same.of_keepsOut MF1.keeps (by have := (hM'.storage_ne E.inv.fresh hs).2.2; omega)
      (fun hs' => ss hb hb ((stoM hb).1 hs') (Storage.of_reads hs (rdM _ _ _ olt).symm (rdM _ _ _ olt).symm) rfl)
      (fun r hr => by
        simp at hr; subst hr; intro _ _ _ e; cases e
        exact so' hb (Storage.of_reads hs (rdM _ _ _ olt).symm (rdM _ _ _ olt).symm)))
    (after_glob ha1)
  have sto1 : ∀ b, Storage M1 pb off b ↔ Storage m pb off b := fun b =>
    ⟨fun hs => (stoM b).1 (MF1.same b hs), fun hs => by
      have hsM := (stoM b).2 hs
      obtain ⟨⟨Mk, rM, pM⟩, -⟩ := hs
      rw [h.mask] at rM; cases rM
      have hpos : 0 < st1.map.mask := by rw [hmap1, TbcDs.MapM.clear_mask]; omega
      rcases hm1.storage with ⟨h0', -⟩ | ⟨-, -, -, hb', -, -, r8', -, -⟩
      · omega
      have s' : Storage M1 pb off hb' := ⟨⟨_, hm1.mask, hpos⟩, r8'⟩
      obtain ⟨-, c1⟩ := MF1.same hb' s'
      obtain ⟨-, c2⟩ := hsM
      rw [c1] at c2; cases c2; exact s'⟩
  -- `reserve(other.size_)`.
  have cS := h'.size_lt
  have rcs := reserveCap_small cS
  obtain ⟨n2, r2, M2, hp2, ha2⟩ := g_call_oracle (P := program) (o := orc) (k := k2) (b := 4) (i := 1)
    (f := operator_Fn_3) (dest := none) rfl
    (g_ops2 (E1.var (x := 0) rfl (.head _) rfl) (E1.at (r := 1) (off := 32) rfl (.head _) rfl hm1'.own hm1'.size))
    (by decide +kernel) (MapMore.reserve_oracle pb off g st1 so.size) ⟨⟨E1.inv.fresh, rfl, hm1⟩, by omega⟩
  rcases r2 with ((_ | _) | _ | e)
  rotate_left
  · exact hp2.1.elim
  · exact hp2.1.elim
  · -- `reserve` throws: `std::bad_alloc`, the exception leaves the frame.
    obtain ⟨⟨room, hm2, ld2, err⟩, granted⟩ := hp2
    have he : e = "std::bad_alloc" := by
      rcases err with ⟨rfl, h63 | h60⟩ | ⟨rfl, -⟩
      · omega
      · omega
      · rfl
    have hU := ha2.unwind_eq
    rw [unwindInto_out (by rfl)] at hU
    have E2 := E1.loads ld2
    refine call_done (post := fun r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r m' ∧
      (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) (r := .unwind e) acc
      ((RIn.trans R1).trans ⟨n2, hU⟩) ⟨rfl, rfl⟩ fun glF => ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := 4) (i := 1)
    have bF : ∀ b, b < m.next → (M2.release (F operator_Fn_3 L 4 1)).blocks b = M2.blocks b :=
      fun b lt => E2.relLow lt 4 1
    have glM : (M2.release (F operator_Fn_3 L 4 1)).globals = M2.globals := rfl
    have rd2 : ∀ b o ty, b < m.next → (M2.release (F operator_Fn_3 L 4 1)).read (.ptr b o 0) ty =
        M1.read (.ptr b o 0) ty := fun b o ty lt => by
      rw [read_of_block_eq (bF b lt), ld2.read b o 0 ty (by have := E1.inv.next; omega)]
    have sto2 : ∀ b, Storage (M2.release (F operator_Fn_3 L 4 1)) pb off b ↔ Storage m pb off b := fun b =>
      (⟨fun hs => Storage.of_reads hs (rd2 _ _ _ plt).symm (rd2 _ _ _ plt).symm,
        fun hs => Storage.of_reads hs (rd2 _ _ _ plt) (rd2 _ _ _ plt)⟩ : _ ↔ _).trans (sto1 b)
    have rd12 : ∀ b o ty, b < m.next → M2.read (.ptr b o 0) ty = M1.read (.ptr b o 0) ty := fun b o ty lt =>
      ld2.read b o 0 ty (by have := E1.inv.next; omega)
    have hmF : MapAt (M2.release (F operator_Fn_3 L 4 1)) pb off g st1 := hm2.blk (fun b hb => by
      rcases hb with rfl | rfl | hs
      · exact bF _ plt
      · exact bF _ glt
      · exact bF _ (h.storage_ne fresh ((sto1 b).1 (Storage.of_reads hs (rd12 _ _ _ plt).symm
          (rd12 _ _ _ plt).symm))).2.2) glM
    have hoF : MapAt (M2.release (F operator_Fn_3 L 4 1)) ob ooff g so := hm1'.same
      ((Same.of_keeps (ld2.keeps .null 0) (by have := E1.inv.next; omega) (fun _ _ _ e => by cases e)).trans (Same.of_eq (bF ob olt)))
      ((Same.of_keeps (ld2.keeps .null 0) (by have := E1.inv.next; omega) (fun _ _ _ e => by cases e)).trans (Same.of_eq (bF g glt)))
      (fun hb hs => by
        have lt := (hm1'.storage_ne E1.inv.fresh hs).2.2
        have lt' : hb < m.next := by
          rw [hos hb (Storage.of_reads (Storage.of_reads hs (rp1 (ooff + 24) u64 (by omega) (by simp [MemTy.width])).symm
            (rp1 (ooff + 8) .ptr (by omega) (by simp [MemTy.width])).symm) (rdM _ _ _ olt).symm (rdM _ _ _ olt).symm)]
          exact holt
        exact (Same.of_keeps (ld2.keeps .null 0) lt (fun _ _ _ e => by cases e)).trans (Same.of_eq (bF hb lt')))
      (glF.trans gl1.symm)
    exact ⟨⟨self, same, by omega, he, ⟨st1, hmF, hmem1, hmap1, hsz1, hgr1, sto2⟩, hoF, kF, freshF, deadF, nextF⟩,
      granted⟩
  · -- `reserve` returns.
    obtain ⟨⟨st2, hm2, hmem2, hsz2, hhold2, hcnt2, alt⟩, -⟩ := hp2
    obtain ⟨k3, R2⟩ := g_back rfl ha2
    have gl2 : M2.globals = m.globals := (after_glob ha2).trans gl1
    have E1n := E1.inv.next
    have nH : ∀ k' w, ¬ so.map.HoldsBelow 0 k' w := TbcDs.MapM.holdsBelow_zero so.map
    have nC : ∀ k' w, ¬ st1.map.Holds k' w := fun k' w hh => (TbcDs.MapM.clear_rep h.inv h.probe).1 k' w (hmap1 ▸ hh)
    rcases alt with ⟨hroom, rfl, ld2⟩ | ⟨hnr, hmask, hsg, GF2⟩
    · -- Room: the storage `this` had.
      have rd12 : ∀ b o ty, b < m.next → M2.read (.ptr b o 0) ty = M1.read (.ptr b o 0) ty :=
        fun b o ty lt => ld2.read b o 0 ty (by omega)
      have sto2 : ∀ b, Storage M2 pb off b ↔ Storage m pb off b := fun b =>
        (⟨fun hs => Storage.of_reads hs (rd12 _ _ _ plt).symm (rd12 _ _ _ plt).symm,
          fun hs => Storage.of_reads hs (rd12 _ _ _ plt) (rd12 _ _ _ plt)⟩ : _ ↔ _).trans (sto1 b)
      have hm2' : MapAt M2 ob ooff g so := hm1'.locKeep E1.inv.fresh ld2 (after_glob ha2)
      have toM : ∀ b, Storage M2 ob ooff b → Storage m ob ooff b := fun b hs =>
        Storage.of_reads (Storage.of_reads (Storage.of_reads hs (rd12 _ _ _ olt).symm (rd12 _ _ _ olt).symm)
          (rp1 (ooff + 24) u64 (by omega) (by simp [MemTy.width])).symm
          (rp1 (ooff + 8) .ptr (by omega) (by simp [MemTy.width])).symm) (rdM _ _ _ olt).symm (rdM _ _ _ olt).symm
      have C : DCtx m M2 pb off ob ooff g so hbT hbo := ⟨fresh, h', dj, so', hos, plt, fun e => hgp e.symm, hop,
        fun hs => hoS ((sto2 hbo).1 hs), fun hs => sp ob ((sto2 ob).1 hs) rfl, fun b hs _ => (sto2 b).1 hs⟩
      have T : Twin M2 M2 pb off ob ooff g st so hbT hbo 0 :=
        ⟨⟨st2, hm2, hmem1, by rw [hsz1]; rfl, fun k' w => ⟨fun hh => absurd hh (nC k' w), fun hh => absurd hh (nH k' w)⟩,
          hcnt2⟩, fun _ => Iff.rfl, fun b hs => hTs b ((sto2 b).1 hs), hm2', fun b hs => hos b (toM b hs)⟩
      have E2 := (E1.loads ld2).widen (rs' := RSd pb off ob ooff) (own' := OWNd m pb off ob ooff)
        (by simp [RSd]) (fun b hb => Or.inl hb)
      obtain ⟨mF, LF, kF, RF, EF, hF, stoF, hoF, freedO, -, glF⟩ := df_tail (k3 := k3) C E2 rfl rfl
        (fun z hz => by
          have zl : z < m.next := by
            simp only [List.mem_cons, List.not_mem_nil, or_false] at hz
            rcases hz with rfl | rfl | rfl | rfl | rfl | rfl <;> assumption
          have := E2.inv.next
          exact ⟨fun hm => by have := E2.inv.above z (List.mem_append_right _ hm); omega, by omega⟩) T gl2 orc
      have stE := g_ret (P := program) (o := orc) (k := kF) (b := 8) (i := 1) rfl (EF.var (x := 0) rfl (.head _) rfl)
      obtain ⟨kR, freshR, deadR, nextR⟩ := EF.release (b := 8) (i := 1)
      refine call_done (post := fun r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r m' ∧
        (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret (some (.ptr pb off 0))) acc
        (((RIn.trans R1).trans R2).trans RF |>.step stE) ⟨rfl, rfl⟩ fun _ => ⟨?_, fun _ _ _ e => by cases e⟩
      exact md_fin fresh h h' self same hF stoF hoF freedO kR freshR nextR (fun b lt => EF.relLow lt 8 1)
        (fun b hs => EF.relLow ((h.storage_ne fresh ((sto2 b).1 hs)).2.2) 8 1) rfl
        (fun _ => ⟨sto2, deadR⟩) (fun hr => absurd hroom (by omega))
    · -- No room: new storage.
      have hpos : 0 < st2.map.mask := by
        obtain ⟨i, hi, -⟩ := TbcDs.MapM.reserveCap_rep (count := so.size) (by omega)
        have := Nat.pow_le_pow_right (show 0 < 2 by decide) (show 3 ≤ i + 3 by omega)
        rw [hmask]; omega
      rcases hm2.storage with ⟨h0', -⟩ | ⟨-, -, -, hbN, nNp, nNg, r8N, -, stoN⟩
      · omega
      have hsN : Storage M2 pb off hbN := ⟨⟨_, hm2.mask, hpos⟩, r8N⟩
      have uN : ∀ b, Storage M2 pb off b → b = hbN := fun b ⟨_, r⟩ => by rw [r8N] at r; cases r; rfl
      have hNle : M1.next ≤ hbN := GF2.new hbN hsN
      have hNlt : hbN < M2.next := own_lt stoN.own GF2.fresh
      have nso1 : ¬Storage M1 pb off ob := fun hs => sp ob ((sto1 ob).1 hs) rfl
      have rp2 : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 48 → M2.read (.ptr ob o 0) ty = M1.read (.ptr ob o 0) ty :=
        fun o ty h1 h2 => GF2.keeps.read ob o 0 ty (by omega) nso1 (fun r hr => by
          simp at hr; subst hr; intro _ _ _ e; cases e
          rcases dj with d | d | d
          · exact Or.inl (Ne.symm d)
          · right; right; omega
          · right; left; omega)
      have toM : ∀ b, Storage M2 ob ooff b → Storage m ob ooff b := fun b hs =>
        Storage.of_reads (Storage.of_reads (Storage.of_reads hs
          (rp2 (ooff + 24) u64 (by omega) (by simp [MemTy.width])).symm (rp2 (ooff + 8) .ptr (by omega) (by simp [MemTy.width])).symm)
          (rp1 (ooff + 24) u64 (by omega) (by simp [MemTy.width])).symm
          (rp1 (ooff + 8) .ptr (by omega) (by simp [MemTy.width])).symm) (rdM _ _ _ olt).symm (rdM _ _ _ olt).symm
      have hm2' : MapAt M2 ob ooff g so := hm1'.part rp2 (GF2.keeps.owned ob (by omega) nso1 hm1'.own)
        (GF2.keeps.root ob _ (by omega) nso1 hm1'.own.root).2.1
        (Same.of_keepsOut GF2.keeps (by omega) (fun hs => (hm1.storage_ne E1.inv.fresh hs).2.1 rfl)
          (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact hgp))
        (fun hb hs => by
          have e := hos hb (Storage.of_reads (Storage.of_reads hs (rp1 (ooff + 24) u64 (by omega)
            (by simp [MemTy.width])).symm (rp1 (ooff + 8) .ptr (by omega) (by simp [MemTy.width])).symm)
            (rdM _ _ _ olt).symm (rdM _ _ _ olt).symm)
          subst e
          exact Same.of_keepsOut GF2.keeps (by omega) (fun hs' => hoS ((sto1 _).1 hs'))
            (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact hop))
        (after_glob ha2)
      have C : DCtx m M2 pb off ob ooff g so hbN hbo := ⟨fresh, h', dj, so', hos, plt, fun e => hgp e.symm, hop,
        fun hs => by have := uN _ hs; omega, fun hs => by have := uN _ hs; omega,
        fun b hs lt => by have := uN _ hs; omega⟩
      have T : Twin M2 M2 pb off ob ooff g st so hbN hbo 0 :=
        ⟨⟨st2, hm2, hmem2.trans hmem1, by rw [hsz2, hsz1]; rfl,
          fun k' w => ⟨fun hh => absurd ((hhold2 k' w).1 hh) (nC k' w), fun hh => absurd hh (nH k' w)⟩, hcnt2⟩,
          fun _ => Iff.rfl, uN, hm2', fun b hs => hos b (toM b hs)⟩
      have E2 := (E1.grown GF2.keeps (fun r hr => ⟨_, List.mem_cons_self, by simp at hr; subst hr; exact Within.refl _ _⟩)
        (fun b _ hs => (sto1 b).1 hs)
        (fun b hb => ⟨fun hs => by
            have := (h.storage_ne fresh ((sto1 b).1 hs)).2.2
            have := E1.inv.above b (List.mem_append_right _ hb); omega,
          fun r hr => by
            simp at hr; subst hr; intro _ _ _ e; cases e; have := E1.inv.above b (List.mem_append_right _ hb); omega⟩)
        GF2.fresh (fun b le al => uN b (GF2.only b le al)) hNle hNlt).widen (rs' := RSd pb off ob ooff)
        (own' := OWNd m pb off ob ooff) (by simp [RSd]) (fun b hb => Or.inl hb)
      obtain ⟨mF, LF, kF, RF, EF, hF, stoF, hoF, freedO, dT, glF⟩ := df_tail (k3 := k3) (hbT := hbT) C E2 rfl rfl
        (fun z hz => by
          simp at hz
          have := E2.inv.next
          refine ⟨fun hm => ?_, ?_⟩
          · have := E2.inv.above z (List.mem_append_right _ hm)
            have := E2.apart hbN (List.mem_singleton_self _)
            rcases hz with rfl | rfl | rfl | rfl | rfl | rfl
            all_goals first | omega | exact this hm
          · rcases hz with rfl | rfl | rfl | rfl | rfl | rfl <;> omega) T gl2 orc
      have stE := g_ret (P := program) (o := orc) (k := kF) (b := 8) (i := 1) rfl (EF.var (x := 0) rfl (.head _) rfl)
      obtain ⟨kR, freshR, deadR, nextR, keepN⟩ := EF.release1 8 1
      refine call_done (post := fun r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r m' ∧
        (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret (some (.ptr pb off 0))) acc
        (((RIn.trans R1).trans R2).trans RF |>.step stE) ⟨rfl, rfl⟩ fun _ => ⟨?_, fun _ _ _ e => by cases e⟩
      refine md_fin fresh h h' self same hF stoF hoF freedO kR freshR nextR (fun b lt => EF.relLow lt 8 1)
        (fun b hs => by rw [uN b hs]; exact keepN) rfl (fun hr => absurd hnr (by omega)) (fun _ => ⟨?_, ?_, ?_⟩)
      · intro hb hs
        have e := hTs hb hs; subst e
        rw [EF.relLow hTlt 8 1]
        exact dT (GF2.freed _ ((sto1 _).2 hs))
      · intro b hs; have := uN b hs; omega
      · intro b le al
        by_cases e : b = hbN
        · rw [e]; exact hsN
        · rw [deadR b le e] at al; cases al


/-! ## `operator=(Map&&)` -/

/-- Forget the blocks the frame kept as they were. -/
private theorem _root_.TbcHeap.Lowered.MapInt.Env.dropZ {f : Func} {m0 mz m : Mem} {rs : List (Value × Nat)} {own : Nat → Prop}
    {H Z L : List Nat} {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) : Env f m0 rs own H [] mz m L σ :=
  ⟨E.inv, E.nodup, E.apart, (fun _ h => by cases h), (fun _ h => by cases h), (fun _ h => by cases h), E.len, E.loc⟩

set_option maxHeartbeats 16000000 in
/-- The move assignment: `this == &other`; then `memory_ == other.memory_`; then the same allocator's path
(`mv_same`) or another's (`mv_diff`). -/
theorem move_main (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) :
    TripleO program operator_Fn_3 (MovePre pb off ob ooff g st so ab ao ab' ao')
      (fun o m vs r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m vs r m' ∧
        (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, h', al, al', rel⟩
  subst hvs
  have acc : operator_Fn_3.accepts [.ptr pb off 0, .ptr ob ooff 0] = true := by
    simp [Func.accepts, operator_Fn_3, MemTy.admits]
  have plt : pb < m.next := own_lt h.own fresh
  have olt : ob < m.next := own_lt h'.own fresh
  obtain ⟨at0, ra, ala, aol⟩ := al
  obtain ⟨at0', ra', ala', aol'⟩ := al'
  have alt : ab < m.next := Nat.lt_of_not_le fun le => by rw [fresh ab le] at ala; cases ala
  have alt' : ab' < m.next := Nat.lt_of_not_le fun le => by rw [fresh ab' le] at ala'; cases ala'
  have E00 := Env.enter (f := operator_Fn_3) fresh acc
  have nL : ∀ z, z < m.next → z ∉ List.range' m.next operator_Fn_3.locals.length := fun z lt hm => by
    simp [List.mem_range'] at hm; omega
  have hn : m.next ≤ (m.allocLocals operator_Fn_3.locals [.ptr pb off 0, .ptr ob ooff 0]).1.next := by
    rw [enter_next]; omega
  have E0 := (((E00.track (z := ab') (nL ab' alt') (by omega)).track' (z := ab) (nL ab alt) (by omega)).track'
    (z := ob) (nL ob olt) (by omega)).track' (z := pb) (nL pb plt) (by omega)
  have low : ∀ b, b < m.next → (m.allocLocals operator_Fn_3.locals [.ptr pb off 0, .ptr ob ooff 0]).1.blocks b =
      m.blocks b := fun b lt => enter_low lt
  -- `this == &other`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2)
    (v := .int (if pb = ob ∧ off = ooff then 1 else 0)) E0 rfl rfl rfl
    (fun m' E' => rvalue_ptrcmp' (E'.var (x := 0) rfl (.head _) rfl) (E'.var (x := 1) rfl (.head _) rfl)
      (ptrCmp_obj (by rw [E'.frz pb (by simp), low pb plt]; exact h.own.1)
        (by rw [E'.frz ob (by simp), low ob olt]; exact h'.own.1)
        (by rw [E'.frz pb (by simp), low pb plt]; have := h.fits; omega)
        (by rw [E'.frz ob (by simp), low ob olt]; have := h'.fits; omega))) (by split <;> rfl)
  by_cases self : pb = ob ∧ off = ooff
  · have s2 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 2) (l := 1) rfl (E1.int (x := 2) rfl (.head _) rfl)
      (by simp [self])
    have stE := g_ret (P := program) (o := orc) (k := k) (b := 1) (i := 0) rfl (E1.var (x := 0) rfl (.head _) rfl)
    obtain ⟨kF, freshF, deadF, nextF⟩ := E1.release (b := 1) (i := 0)
    refine call_done (post := fun r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m [.ptr pb off 0, .ptr ob ooff 0] r m' ∧
      (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret (some (.ptr pb off 0))) acc
      ((R1.step s2).step stE) ⟨rfl, rfl⟩ fun _ => ⟨⟨rfl, freshF, nextF, Or.inl ⟨self.1, self.2,
        Loads.of_all kF.all freshF nextF deadF⟩⟩, fun _ _ _ e => by cases e⟩
  have apart : Apart2 m pb off ob ooff := by rcases rel with h1 | h1; exact absurd h1 self; exact h1
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 2) (l := 2) rfl (E1.int (x := 2) rfl (.head _) rfl)
    (by simp [self])
  -- `memory_ == other.memory_`.
  obtain ⟨m3, R3, E3, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 2) (i := 0) (x := 3)
    (v := .int (if ab = ab' ∧ ao = ao' then 1 else 0)) E1 rfl rfl rfl
    (fun m' E' => rvalue_ptrcmp'
      (E'.at (r := 0) (off := 0) rfl (.head _) rfl
        (Mem.Own.of_block_eq ((E'.frz pb (by simp)).trans (low pb plt)) h.own)
        (by rw [Nat.add_zero, read_of_block_eq ((E'.frz pb (by simp)).trans (low pb plt))]; exact ra))
      (E'.at (r := 1) (off := 0) rfl (.head _) rfl
        (Mem.Own.of_block_eq ((E'.frz ob (by simp)).trans (low ob olt)) h'.own)
        (by rw [Nat.add_zero, read_of_block_eq ((E'.frz ob (by simp)).trans (low ob olt))]; exact ra'))
      (ptrCmp_obj (by rw [E'.frz ab (by simp), low ab alt]; exact ala) (by rw [E'.frz ab' (by simp), low ab' alt']; exact ala')
        (by rw [E'.frz ab (by simp), low ab alt]; exact aol) (by rw [E'.frz ab' (by simp), low ab' alt']; exact aol')))
    (by split <;> rfl)
  have RIn := (R1.step s2).trans R3
  have E3' := E3.dropZ.weaken (σ' := σ01 pb off ob ooff) fun x cs hx => by
    simp only [σ01] at hx
    refine ⟨cs, ?_, fun _ h => h⟩
    split at hx
    · cases hx; subst_vars; rfl
    split at hx
    · cases hx; subst_vars; rfl
    · cases hx
  by_cases same : ab = ab' ∧ ao = ao'
  · have s4 := g_br (P := program) (o := orc) (k := k) (b := 2) (i := 2) (l := 3) rfl (E3.int (x := 3) rfl (.head _) rfl)
      (by simp [same])
    exact mv_same orc fresh h h' apart self same acc (RIn.step s4) E3'
  · have s4 := g_br (P := program) (o := orc) (k := k) (b := 2) (i := 2) (l := 4) rfl (E3.int (x := 3) rfl (.head _) rfl)
      (by simp [same])
    exact mv_diff orc fresh h h' apart self same acc (RIn.step s4) E3'


/-! ## The triples -/

/-- `operator=(Map&&)`'s triple, and under an oracle that `Grants` it does not throw where the block of
`reserve`'s capacity for `other`'s size, `9 * (reserveCap other.size_ + 1)` bytes, is within `PTRDIFF_MAX`. -/
theorem move_oracle (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) :
    TripleO program operator_Fn_3 (MovePre pb off ob ooff g st so ab ao ab' ao')
      (fun o m vs r m' => MovePost pb off ob ooff g st so ab ao ab' ao' m vs r m' ∧
        (9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax → Granted o r)) :=
  move_main pb off ob ooff g st so ab ao ab' ao'

/-- `operator=(Map&&)` over the lowered program, whose finds `decide +kernel` discharges. -/
theorem move_correct (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) :
    Triple program operator_Fn_3 (MovePre pb off ob ooff g st so ab ao ab' ao')
      (MovePost pb off ob ooff g st so ab ao ab' ao') :=
  (move_oracle pb off ob ooff g st so ab ao ab' ao').triple fun _ _ _ _ _ h => h.1

theorem move_program (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) :
    Triple program operator_Fn_3 (MovePre pb off ob ooff g st so ab ao ab' ao')
      (MovePost pb off ob ooff g st so ab ao ab' ao') :=
  move_correct pb off ob ooff g st so ab ao ab' ao'

/-- Under an oracle that gives every allocation, the move assignment returns where `reserve`'s block for
`other`'s size is within `PTRDIFF_MAX`: its exception needs `malloc`'s null. -/
theorem move_grants (pb off ob ooff g : Nat) (st so : MapState) (ab ao ab' ao' : Nat) {o : Oracle} (hg : Grants o)
    (small : 9 * (TbcDs.MapM.reserveCap so.size + 1) ≤ ptrdiffMax) {m : Mem} {vs : List Value} (k : Nat)
    (h : MovePre pb off ob ooff g st so ab ao ab' ao' m vs) :
    ∃ n r, (program.run o n (operator_Fn_3.call m vs k)).Ends (.ret r) := by
  obtain ⟨n, r, e, p, gr⟩ := move_oracle pb off ob ooff g st so ab ao ab' ao' o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr small hg x)

end TbcHeap.Lowered.MapMove
