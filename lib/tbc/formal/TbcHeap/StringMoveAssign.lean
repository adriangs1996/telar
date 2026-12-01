import TbcHeap.StringClone
import TbcHeap.MoveClone
import TbcHeap.VecClone
import TbcDs.StringShrink

/-!
# `ds::String<SystemAllocator>::operator=(String&&)`, as lowered

The triple of the move assignment (`operator_Fn_7`) against `TbcDs.Str.moveAssign` (`TbcDs/StringShrink.lean`):

- `this == &other` (block 0): nothing changes;
- `memory_ == other.memory_ || !other.onHeap()` (blocks 2, 5): `release()` of `this`'s storage, the representation
  copied by `memcpy`, and `other.setInlineSize(0)` (`ma_move`, block 3), as `String(String&&)` moves
  (`TbcHeap/MoveClone.lean`);
- else (`ma_copy`, block 4): `clear()`, `append(other.view())` (`appendFn`, whose triple is a hypothesis here,
  `TbcHeap/StringAppendMore.lean`), `other.release()` and `other.setInlineSize(0)`. `append` may throw, past the
  maximum or on `malloc`'s null; `this` is then left cleared, the other as it was.

`same`, whether the two allocators compare equal, is a parameter: the precondition asks the comparison defined.
-/

namespace TbcHeap.Lowered.StringMoveAssign

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.StringAppendMore
open TbcHeap.Lowered.StringClone
open TbcHeap.Lowered.BoxInt (u64 Fits ptr_width)
open TbcHeap.Flow (Reach Reach.one Reach.trans Reach.step Reach.done Fin F St operands_cons operands_nil vmv
  live_val live_obj live_assign step_dead op_at own_lt outside_ptr outs_cons outs_nil within_ptr)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## Specification -/

/-- The objects the move assignment writes: the two `String`s' 32 bytes. -/
abbrev RS2 (pb off ob ooff : Nat) : List (Value × Nat) := [(.ptr pb off 0, 32), (.ptr ob ooff 0, 32)]

/-- What `operator=(String&&)` needs: a fresh memory; `this` and the other `String`; either the same object, or two
apart, in different blocks or with 32 bytes that do not overlap, as the `memcpy` of the representation needs, neither
in the other's storage and their storages different blocks; the two allocators' pointers comparable by `==`, `same`
the result; and `std::ranges::data` and `size` loaded, which `append` reads. -/
def MovePre (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (so : TbcDs.Str) (u : List Char) (same : Bool)
    (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .ptr ob ooff 0] ∧ StrAt m pb off s t ∧ StrAt m ob ooff so u ∧
    ((pb = ob ∧ off = ooff) ∨
      ((pb ≠ ob ∨ off + 32 ≤ ooff ∨ ooff + 32 ≤ off) ∧ (∀ hb, Owns m ob ooff hb → hb ≠ pb) ∧
        (∀ hb, Owns m pb off hb → hb ≠ ob) ∧ (∀ hb hb', Owns m pb off hb → Owns m ob ooff hb' → hb ≠ hb') ∧
        (∃ q q', m.read (.ptr pb off 0) .ptr = some q ∧ m.read (.ptr ob ooff 0) .ptr = some q' ∧
          m.ptrEq q q' = .ok same) ∧
        (∃ g, m.globals dataGlobal.name = some g) ∧ (∃ g, m.globals sizeGlobal.name = some g)))

/-- It returns `this`. From itself, nothing changed. Otherwise `this` holds the other's text and the other none, as
`TbcDs`'s `moveAssign` gives them, each with its allocator as it was; nothing below the call changed but the two
objects' 32 bytes and the storage they owned. With one allocator or the other inline, `this`'s storage is freed and
the other's, if any, is `this`'s, nothing allocated; between two allocators, the other's storage is freed and, with
room for the other's text in `this`'s capacity, `this` keeps its own storage, nothing allocated; without, it frees
it for grown storage, a block from `m.next` on, new, and the only one alive. Between two allocators `append` may
throw, where `moveAssign` traps or, without room, on `malloc`'s null: `this` is then the cleared `String`, its
storage kept, the other as it was, nothing allocated. -/
def MovePost (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (so : TbcDs.Str) (u : List Char) (same : Bool)
    (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => v = .ptr pb off 0 ∧
      ((pb = ob ∧ off = ooff ∧ StrAt m' pb off s t ∧ Untouched m m') ∨
       (∃ s' o', s.moveAssign maximum same so = .ok (s', o') ∧ StrAt m' pb off s' u ∧ StrAt m' ob ooff o' [] ∧
         m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
         m'.read (.ptr ob ooff 0) .ptr = m.read (.ptr ob ooff 0) .ptr ∧
         KeepsOut m.next m m' (RS2 pb off ob ooff) (fun b => Owns m pb off b ∨ Owns m ob ooff b) ∧
         ((same = true ∨ so.heap = false) → (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
           (∀ hb, Owns m ob ooff hb → Owns m' pb off hb) ∧ m'.DeadFrom m.next) ∧
         ((same = false ∧ so.heap = true) → (∀ hb, Owns m ob ooff hb → (m'.blocks hb).alive = false) ∧
           (u.length ≤ s.bytes.cap → (∀ hb, Owns m pb off hb → Owns m' pb off hb) ∧ m'.DeadFrom m.next) ∧
           (s.bytes.cap < u.length → (∀ hb, Owns m pb off hb → (m'.blocks hb).alive = false) ∧
             (∀ hb, Owns m' pb off hb → m.next ≤ hb) ∧
             (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' pb off b))) ∧
         m'.Fresh ∧ m.next ≤ m'.next))
  | .unwind e, m' => ¬(pb = ob ∧ off = ooff) ∧ same = false ∧ so.heap = true ∧
      ((e = "std::bad_array_new_length" ∧ s.moveAssign maximum same so = .trap) ∨
        (e = "std::bad_alloc" ∧ s.bytes.cap < u.length ∧ s.moveAssign maximum same so ≠ .trap)) ∧
      (∃ s1, s.clear = .ok s1 ∧ StrAt m' pb off s1 []) ∧ StrAt m' ob ooff so u ∧
      m'.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr ∧
      KeepsOut m.next m m' [(.ptr pb off 0, 32)] (Owns m pb off) ∧ (∀ hb, Owns m pb off hb → Owns m' pb off hb) ∧
      m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

/-! ## Facts -/

/-- Between two allocators, the model's move assignment is the append of the other's text to the cleared `this`. -/
theorem moveAssign_copy {M : Nat} {s s1 so : TbcDs.Str} {u : List Char} (hc : s.clear = .ok s1) (ho : so.Rep u)
    (hh : so.heap = true) : s.moveAssign M false so = (do let s2 ← s1.append M (.outside u); pure (s2, TbcDs.Str.empty)) := by
  unfold TbcDs.Str.moveAssign
  simp only [hh, Bool.not_true, Bool.false_or, Bool.false_eq_true, ite_false, hc, Res.ok_bind, ho.read]

/-- `==` of two pointers into blocks below `m.next`, which did not change. -/
theorem ptrEq_congr {m m' : Mem} {q q' : Value} {c : Bool} (fresh : m.Fresh)
    (e : ∀ b, b < m.next → m'.blocks b = m.blocks b) (h : m.ptrEq q q' = .ok c) : m'.ptrEq q q' = .ok c := by
  have lt : ∀ b, (m.blocks b).alive = true → b < m.next := fun b al =>
    Nat.lt_of_not_le fun le => by rw [fresh b le] at al; cases al
  match q, q' with
  | .null, .null => exact h
  | .null, .ptr b o tg =>
    simp only [Mem.ptrEq] at h ⊢
    by_cases al : (m.blocks b).alive = true
    · rw [e b (lt b al)]; exact h
    · simp [al] at h
  | .ptr b o tg, .null =>
    simp only [Mem.ptrEq] at h ⊢
    by_cases al : (m.blocks b).alive = true
    · rw [e b (lt b al)]; exact h
    · simp [al] at h
  | .ptr b o tg, .ptr b' o' tg' =>
    simp only [Mem.ptrEq] at h ⊢
    by_cases al : (m.blocks b).alive = true ∧ (m.blocks b').alive = true
    · rw [e b (lt b al.1), e b' (lt b' al.2)]; exact h
    · simp [al] at h
  | .int _, _ => simp [Mem.ptrEq] at h
  | .null, .int _ => simp [Mem.ptrEq] at h
  | .ptr _ _ _, .int _ => simp [Mem.ptrEq] at h

/-- With one allocator or the other inline, the model moves the other's representation. -/
theorem moveAssign_move {M : Nat} {same : Bool} {s so : TbcDs.Str} (h : same = true ∨ so.heap = false) :
    s.moveAssign M same so = .ok (so, TbcDs.Str.empty) := by
  unfold TbcDs.Str.moveAssign
  rcases h with h | h <;> simp [h]

/-! ## Block 3: `release()`, the representation copied, `other.setInlineSize(0)` -/

set_option maxHeartbeats 16000000 in
theorem ma_move {P : Program} (nm : P.find "memcpy" = none)
    (found_rl : P.find releaseFn_2.name = some releaseFn_2) (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_rl : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    {orc : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off ob ooff : Nat} {s : TbcDs.Str} {t : List Char}
    {so : TbcDs.Str} {u : List Char} {same : Bool} {vs0 : List Value}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (ho0 : StrAt m0 ob ooff so u)
    (ap : pb ≠ ob ∨ off + 32 ≤ ooff ∨ ooff + 32 ≤ off) (no1 : ∀ hb, Owns m0 ob ooff hb → hb ≠ pb)
    (no2 : ∀ hb, Owns m0 pb off hb → hb ≠ ob) (no3 : ∀ hb hb', Owns m0 pb off hb → Owns m0 ob ooff hb' → hb ≠ hb')
    (hcond : same = true ∨ so.heap = false)
    (I : Inv [] (fun _ => False) m0 m L)
    (v0 : Val m (F operator_Fn_7 L 3 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v1 : Val m (F operator_Fn_7 L 3 0) 1 (m0.next + 1) .ptr (.ptr ob ooff 0))
    (lx : ∀ y, 5 ≤ y → y ≤ 7 → L[y]? = some (m0.next + y)) (mlo : m0.next + 11 ≤ m.next) :
    Fin P orc (St m k (F operator_Fn_7 L 3 0)) (fun r m' => MovePost pb off ob ooff s t so u same m0 vs0 r m' ∧
      (s.moveAssign maximum same so ≠ .trap → Granted orc r)) := by
  have plt := h0.lt fresh0
  have olt := ho0.lt fresh0
  have hn := I.next
  have nsp : ¬(pb = ob ∧ off = ooff) := fun ⟨e1, e2⟩ => by subst e1; subst e2; omega
  have npp : ¬Owns m0 pb off pb := fun ow => (StringSize.str_owns_lt h0 fresh0 pb ow) |> fun _ => by
    rcases h0.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, ne, r8, -⟩
    · exact StringSize.str_no_owns h0 hs pb ow
    · exact ne (by rw [StringSize.owns_unique ow r8])
  have npo : ¬Owns m0 pb off ob := fun ow => no2 ob ow rfl
  have h : StrAt m pb off s t := StrAt.of_keepsAll h0 fresh0 I.keeps.all
  have ownsP : ∀ hb, Owns m pb off hb ↔ Owns m0 pb off hb :=
    owns_of_read (I.keeps.read pb _ 0 .ptr plt id (by simp))
  -- `release()`.
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := St m k (F operator_Fn_7 L 3 0)) (dest := none)
    (spec_rl pb off s t) rfl rfl rfl (operands_cons v0.operand operands_nil) found_rl ⟨I.fresh, rfl, h⟩
  rcases r1 with ((_ | _) | _ | _) <;> try exact hp1.elim
  obtain ⟨KO1, freed1, fr1, d1, nx1⟩ := hp1
  replace KO1 : KeepsOut m.next m m1 [] (Owns m pb off) := KO1
  replace nx1 : m.next ≤ m1.next := nx1
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv (RS2 pb off ob ooff) (Owns m0 pb off) m0 m1 L :=
    (I.weaken (by simp) (fun _ h => h.elim)).call (KO1.weaken (by simp) fun b o => (ownsP b).1 o) d1 fr1 nx1
  have st1 : P.step orc { mem := m1, made := k1, stack := [F operator_Fn_7 L 3 0], status := .ret none } =
      St m1 k1 (F operator_Fn_7 L 3 1) := step_resume rfl
  have v01 : Val m1 (F operator_Fn_7 L 3 1) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    (v0.of_keepsOut KO1 (by omega) (fun o => by have := StringSize.str_owns_lt h0 fresh0 _ ((ownsP _).1 o); omega) (by simp)).retarget rfl rfl
  have v11 : Val m1 (F operator_Fn_7 L 3 1) 1 (m0.next + 1) .ptr (.ptr ob ooff 0) :=
    (v1.of_keepsOut KO1 (by omega) (fun o => by have := StringSize.str_owns_lt h0 fresh0 _ ((ownsP _).1 o); omega) (by simp)).retarget rfl rfl
  have rp1 : m1.Root pb (m0.blocks pb).size := I1.keeps.root pb _ plt npp h0.own.root
  have ro1 : m1.Root ob (m0.blocks ob).size := I1.keeps.root ob _ olt npo ho0.own.root
  have fo : ooff + 32 ≤ (m0.blocks ob).size := ho0.fits
  have fp : off + 32 ≤ (m0.blocks pb).size := h0.fits
  -- `live 5`, `&other + 8`; `live 6`, `this + 8`.
  obtain ⟨m2, R2, v52, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := operator_Fn_7) (b := 3) (i := 1)
    (x := 5) (ty := .ptr) (rv := .offset (.copy (.var 1)) (.const 8) 1) (v := .ptr ob (ooff + 8) 0) I1 rfl (lx 5 (by decide) (by decide))
    rfl rfl
    (fun m' e => rvalue_offset' (vmv v11 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
      (int_const 8) (offset_in 8 (by rw [e _ (by omega) (by omega)]; exact ro1.1)
        (by rw [e _ (by omega) (by omega), ro1.2.1]; omega))) rfl
  generalize hL2 : L.set 5 m1.next = L2 at R2 v52 I2
  have g2 : ∀ y, y ≠ 5 → L2[y]? = L[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 : Val m2 (F operator_Fn_7 L2 3 3) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v01 (g2 0 (by decide)) (e2 _ (by omega) (by omega))
  obtain ⟨m3, R3, v63, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := operator_Fn_7) (b := 3) (i := 3)
    (x := 6) (ty := .ptr) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I2 rfl
    (by rw [g2 6 (by decide)]; exact lx 6 (by decide) (by decide)) rfl rfl
    (fun m' e => rvalue_offset' (vmv v02 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
      (int_const 8) (offset_in 8 (by rw [e _ (by omega) (by omega), e2 _ (by omega) (by omega)]; exact rp1.1)
        (by rw [e _ (by omega) (by omega), e2 _ (by omega) (by omega), rp1.2.1]; omega))) rfl
  generalize hL3 : L2.set 6 m2.next = L3 at R3 v63 I3
  have g3 : ∀ y, y ≠ 6 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn1 : m0.next + 11 ≤ m1.next := by omega
  have hn2 : m2.next = m1.next + 1 := n2
  have hn3 : m3.next = m2.next + 1 := n3
  have ep3 : ∀ c, c < m0.next → m3.blocks c = m1.blocks c := fun c lt => by
    rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)]
  have v53 : Val m3 (F operator_Fn_7 L3 3 5) 5 m1.next .ptr (.ptr ob (ooff + 8) 0) :=
    vmv v52 (g3 5 (by decide)) (e3 _ (by omega) (by omega))
  have v13 : Val m3 (F operator_Fn_7 L3 3 5) 1 (m0.next + 1) .ptr (.ptr ob ooff 0) :=
    vmv v11 (by rw [g3 1 (by decide), g2 1 (by decide)]) (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  -- `memcpy(this + 8, &other + 8, 24)`, the two apart: a `memmove`.
  have rp3 : m3.Root pb (m0.blocks pb).size := Mem.Root.of_block_eq (ep3 pb plt) rp1
  have ro3 : m3.Root ob (m0.blocks ob).size := Mem.Root.of_block_eq (ep3 ob olt) ro1
  obtain ⟨m4, hmv, cp, kmv, fresh4, n4, al4, oth4, -⟩ := MoveClone.move_keeps (o := orc) (k := k1) (n := 24)
    (BoxInt.Mem.Root.canWrite rp3 (off + 8)) (ro3.canRead (ooff + 8)) (by rw [rp3.2.1]; omega) (by rw [ro3.2.1]; omega)
    I3.fresh
  have ev4 : m3.operands (F operator_Fn_7 L3 3 5) [.copy (.var 6), .copy (.var 5), .const 24] =
      .ok (m3, [.ptr pb (off + 8) 0, .ptr ob (ooff + 8) 0, .int 24]) :=
    operands_cons v63.operand (operands_cons v53.operand (operands_cons rfl operands_nil))
  have st4 : P.step orc (St m3 k1 (F operator_Fn_7 L3 3 5)) =
      { mem := m4, made := k1, stack := [F operator_Fn_7 L3 3 5], status := .ret (some (.ptr pb (off + 8) 0)) } :=
    step_extern rfl nm rfl ev4 ((MoveClone.memcpy_apart (n := 24) (by omega)).trans hmv)
  have st5 : P.step orc { mem := m4, made := k1, stack := [F operator_Fn_7 L3 3 5], status := .ret (some (.ptr pb (off + 8) 0)) } =
      St m4 k1 (F operator_Fn_7 L3 3 6) := step_resume rfl
  have I4 : Inv (RS2 pb off ob ooff) (Owns m0 pb off) m0 m4 L3 :=
    I3.call ((KeepsOut.of_keeps (rs := [(.ptr pb (off + 8) 0, 24)]) (own := Owns m0 pb off) kmv ⟨24, by simp, Nat.le_refl _⟩).weaken'
      (fun r hr => by
        simp only [List.mem_singleton] at hr; subst hr
        exact Or.inl ⟨_, List.mem_cons_self .., within_ptr (by omega) (by omega)⟩) (fun _ h => h))
      (fun b le => fresh4 b (by rw [n4]; exact le)) fresh4 (Nat.le_of_eq n4.symm)
  have v14 : Val m4 (F operator_Fn_7 L3 3 6) 1 (m0.next + 1) .ptr (.ptr ob ooff 0) :=
    (v13.of_keeps kmv (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v04 : Val m4 (F operator_Fn_7 L3 3 6) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    ((vmv v02 (g3 0 (by decide)) (e3 _ (by omega) (by omega))).of_keeps kmv (by omega)
      fun _ _ _ e => by cases e; omega).retarget rfl rfl
  -- `live 7`, `0` into it.
  obtain ⟨m5, R5, v75, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := operator_Fn_7) (b := 3) (i := 6)
    (x := 7) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I4 rfl
    (by rw [g3 7 (by decide), g2 7 (by decide)]; exact lx 7 (by decide) (by decide)) rfl rfl
    (fun _ _ => rvalue_cast_eq (int_const 0) rfl) rfl
  generalize hL5 : L3.set 7 m4.next = L5 at R5 v75 I5
  have g5 : ∀ y, y ≠ 7 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v15 : Val m5 (F operator_Fn_7 L5 3 8) 1 (m0.next + 1) .ptr (.ptr ob ooff 0) :=
    vmv v14 (g5 1 (by decide)) (e5 _ (by omega) (by omega))
  have v05 : Val m5 (F operator_Fn_7 L5 3 8) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v04 (g5 0 (by decide)) (e5 _ (by omega) (by omega))
  -- `other.setInlineSize(0)`.
  have ro5 : m5.Own ob := I5.keeps.owned ob olt npo ho0.own
  have so5 : (m5.blocks ob).size = (m0.blocks ob).size := (I5.keeps.root ob _ olt npo ho0.own.root).2.1
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule (o := orc) (s := St m5 k1 (F operator_Fn_7 L5 3 8)) (dest := none)
    (spec_si ob ooff 0) rfl rfl rfl (operands_cons v15.operand (operands_cons v75.operand operands_nil)) found_si
    ⟨I5.fresh, rfl, ro5, by rw [so5]; exact fo, by decide⟩
  rcases r6 with ((_ | _) | _ | _) <;> try exact hp6.elim
  rotate_left
  · exact absurd hp6.1 (by decide)
  obtain ⟨-, r8, r31, own6, kk, fresh6, dead6, next6⟩ := hp6
  replace kk : KeepsOut m5.next m5 m6 [(.ptr ob (ooff + 8 + 0) 0, 1), (.ptr ob (ooff + 31) 0, 1)] (fun _ => False) := kk
  obtain ⟨k6, hs6⟩ := ha6.ret_ex
  have I6 : Inv (RS2 pb off ob ooff) (Owns m0 pb off) m0 m6 L5 := I5.call (kk.weaken' (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl
      · exact Or.inl ⟨(.ptr ob ooff 0, 32), by simp, within_ptr (by omega) (by omega)⟩
      · exact Or.inl ⟨(.ptr ob ooff 0, 32), by simp, within_ptr (by omega) (by omega)⟩) fun _ h => h.elim)
    dead6 fresh6 next6
  have v06 : Val m6 (F operator_Fn_7 L5 3 9) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    (v05.of_keepsOut kk (by omega) id (fun r hr => by
      simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
      rcases hr with rfl | rfl <;> intro _ _ _ e <;> cases e <;> omega)).retarget rfl rfl
  have st6 : P.step orc { mem := m6, made := k6, stack := [F operator_Fn_7 L5 3 8], status := .ret none } =
      St m6 k6 (F operator_Fn_7 L5 3 9) := step_resume rfl
  have st7 : P.step orc (St m6 k6 (F operator_Fn_7 L5 3 9)) =
      { mem := m6.release (F operator_Fn_7 L5 3 9), made := k6, stack := [], status := .ret (some (.ptr pb off 0)) } :=
    step_ret' rfl v06.operand
  -- What the run leaves.
  obtain ⟨KF, freshF, deadF, nextF⟩ := I6.release (fr := F operator_Fn_7 L5 3 9) rfl
  have eF : ∀ c, c < m0.next → (m6.release (F operator_Fn_7 L5 3 9)).blocks c = m6.blocks c :=
    fun c lt => release_low I6.above lt
  have ekk : ∀ b o ty, (b ≠ ob ∨ o + ty.width ≤ ooff + 8 ∨ ooff + 32 ≤ o) → b < m5.next →
      m6.read (.ptr b o 0) ty = m5.read (.ptr b o 0) ty := fun b o ty hb lt =>
    kk.read b o 0 ty lt id (outs_cons (fun _ _ _ e => by cases e; simp [MemTy.width] at hb ⊢; omega)
      (outs_cons (fun _ _ _ e => by cases e; simp [MemTy.width] at hb ⊢; omega) outs_nil))
  have rO1 : ∀ o ty, m1.read (.ptr ob o 0) ty = m0.read (.ptr ob o 0) ty := fun o ty => by
    rw [KO1.read ob o 0 ty (by omega) (fun ow => npo ((ownsP ob).1 ow)) (by simp), I.keeps.read ob o 0 ty olt id (by simp)]
  -- `this`'s representation reads what the other's read.
  have tr : ∀ j ty, j + ty.width ≤ 24 →
      (m6.release (F operator_Fn_7 L5 3 9)).read (.ptr pb (off + 8 + j) 0) ty = m0.read (.ptr ob (ooff + 8 + j) 0) ty := by
    intro j ty hj
    rw [read_of_block_eq (eF pb plt), ekk pb _ ty (by omega) (by omega), read_of_block_eq (e5 pb (by omega) (by omega)),
      cp j ty 0 hj, read_of_block_eq (ep3 ob olt), rO1]
  obtain ⟨q, hq, aq⟩ := h0.memory
  obtain ⟨q', hq', aq'⟩ := ho0.memory
  have rq : (m6.release (F operator_Fn_7 L5 3 9)).read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr := by
    rw [read_of_block_eq (eF pb plt), ekk pb off .ptr (by simp [MemTy.width]; omega) (by omega),
      read_of_block_eq (e5 pb (by omega) (by omega)),
      kmv.read pb off 0 .ptr (by omega) (outside_ptr 8 rfl (by omega)), read_of_block_eq (ep3 pb plt),
      KO1.read pb off 0 .ptr (by omega) (fun ow => npp ((ownsP pb).1 ow)) (by simp),
      I.keeps.read pb off 0 .ptr plt id (by simp)]
  have oq : (m6.release (F operator_Fn_7 L5 3 9)).read (.ptr ob ooff 0) .ptr = m0.read (.ptr ob ooff 0) .ptr := by
    rw [read_of_block_eq (eF ob olt), ekk ob ooff .ptr (by simp [MemTy.width]) (by omega),
      read_of_block_eq (e5 ob (by omega) (by omega)),
      kmv.read ob ooff 0 .ptr (by omega) (outside_ptr 8 rfl (by omega)), read_of_block_eq (ep3 ob olt), rO1]
  have rootP : (m6.release (F operator_Fn_7 L5 3 9)).Root pb (m0.blocks pb).size := KF.root pb _ plt npp h0.own.root
  have rootO : (m6.release (F operator_Fn_7 L5 3 9)).Root ob (m0.blocks ob).size := KF.root ob _ olt npo ho0.own.root
  have R1 : Reach P orc (St m k (F operator_Fn_7 L 3 0))
      { mem := m1, made := k1, stack := [F operator_Fn_7 L 3 0], status := .ret none } := ⟨n1, hs1⟩
  refine (((((R1.step st1).trans R2).trans R3).step st4).step st5).trans R5
    |>.trans ⟨n6, hs6⟩ |>.step st6 |>.step st7 |>.done (r := .ret (some (.ptr pb off 0))) ⟨rfl, rfl⟩
    ⟨⟨rfl, Or.inr ⟨so, TbcDs.Str.empty, moveAssign_move hcond, ⟨ho0.rep, ho0.bytes, KF.owned pb plt npp h0.own,
      by rw [rootP.2.1]; exact fp, ⟨q, by rw [rq]; exact hq, aq⟩, ?_⟩,
      ⟨TbcDs.Str.empty_rep, (fun _ h => by cases h), KF.owned ob olt npo ho0.own, by rw [rootO.2.1]; exact fo,
        ⟨q', by rw [oq]; exact hq', aq'⟩, Or.inl ⟨rfl, ⟨(fun i h => by cases h), by rw [read_of_block_eq (eF ob olt)]; exact r8⟩,
          by rw [read_of_block_eq (eF ob olt)]; exact r31⟩⟩,
      rq, oq, KF.weaken (by simp) (fun b o => Or.inl o), fun _ => ⟨?_, ?_, deadF⟩,
      fun ⟨h1, h2⟩ => absurd hcond (by rw [h1, h2]; simp), freshF, nextF⟩⟩, fun _ _ _ he => by cases he⟩
  · -- `this`'s representation.
    rcases ho0.repr with ⟨hh, tx, tg⟩ | ⟨hh, c1, c2, hb, ne, r8', r16, r24, ht⟩
    · have le23 : u.length ≤ 23 := by
        have := ho0.rep; obtain ⟨e1, e2, e3, -⟩ := this; rw [e3 hh] at e2; simp [TbcDs.Str.inline] at e2; omega
      refine Or.inl ⟨hh, ⟨fun i hi => ?_, ?_⟩, ?_⟩
      · rw [tr i i8 (by simp [MemTy.width]; omega)]; exact tx.1 i hi
      · rw [tr _ i8 (by simp [MemTy.width]; omega)]; exact tx.2
      · rw [show off + 31 = off + 8 + 23 by omega, tr 23 i8 (by simp [MemTy.width]),
          show ooff + 8 + 23 = ooff + 31 by omega]
        exact tg
    · have hbp : hb ≠ pb := no1 hb r8'
      have hlt : hb < m0.next := own_lt ht.own fresh0
      have nown : ¬Owns m0 pb off hb := fun ow => no3 hb hb ow r8' rfl
      refine Or.inr ⟨hh, c1, c2, hb, hbp, ?_, ?_, ?_, MoveClone.heapText_keep ht KF hlt nown ?_⟩
      · rw [show off + 8 = off + 8 + 0 by omega, tr 0 .ptr (by simp [ptr_width])]; simpa using r8'
      · rw [show off + 16 = off + 8 + 8 by omega, tr 8 u64 (by simp [MemTy.width]),
          show ooff + 8 + 8 = ooff + 16 by omega]; exact r16
      · rw [show off + 24 = off + 8 + 16 by omega, tr 16 u64 (by simp [MemTy.width]),
          show ooff + 8 + 16 = ooff + 24 by omega]; exact r24
      · intro r hr
        simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
        rcases hr with rfl | rfl <;> intro _ _ _ e <;> cases e
        · exact hbp
        · exact ne
  · -- `this`'s storage, freed.
    intro hb ow
    have hlt : hb < m0.next := StringSize.str_owns_lt h0 fresh0 hb ow
    have d1 := freed1 hb ((ownsP hb).2 ow)
    have d3 : (m3.blocks hb).alive = false := by rw [ep3 hb hlt]; exact d1
    have d4 : (m4.blocks hb).alive = false := kmv.dead hb (by omega) d3
    have d5 : (m5.blocks hb).alive = false := by rw [e5 hb (by omega) (by omega)]; exact d4
    rw [eF hb hlt]; exact kk.dead hb (by omega) d5
  · -- The other's storage, now `this`'s.
    intro hb ow
    unfold Owns at ow ⊢
    rw [show off + 8 = off + 8 + 0 by omega, tr 0 .ptr (by simp [ptr_width])]; simpa using ow

/-! ## Block 4: `clear()`, `append(other.view())`, `other.release()`, `other.setInlineSize(0)` -/

/-- `StrAt.keepOut` below any `N` past the `String`'s block and storage. -/
theorem StrAt.keepLow {N : Nat} {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char}
    {rs : List (Value × Nat)} {own : Nat → Prop} (h : StrAt m pb off s t)
    (k : KeepsOut N m m' rs own) (plt : pb < N) (hlt : ∀ hb, Owns m pb off hb → hb < N) (np : ¬own pb)
    (out : ∀ o ty, off ≤ o → o + ty.width ≤ off + 32 → ∀ r ∈ rs, Outside r.1 r.2 pb o ty)
    (nh : ∀ hb, Owns m pb off hb → ¬own hb ∧ ∀ r ∈ rs, Apart r.1 hb) : StrAt m' pb off s t := by
  have rdp : ∀ o ty, off ≤ o → o + ty.width ≤ off + 32 → m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty :=
    fun o ty h1 h2 => k.read pb o 0 ty plt np (out o ty h1 h2)
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, k.owned pb plt np h.own, by rw [(k.root pb _ plt np h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rdp off .ptr (by omega) (by simp [ptr_width])]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · have l23 : t.length ≤ 23 := by
      obtain ⟨e1, e2, e3, -⟩ := h.rep; rw [e3 hs] at e2; simp [TbcDs.Str.inline] at e2; omega
    refine Or.inl ⟨hs, ⟨fun i hi => ?_, ?_⟩, ?_⟩
    · rw [rdp _ i8 (by omega) (by simp [MemTy.width]; omega)]; exact ht.1 i hi
    · rw [rdp _ i8 (by omega) (by simp [MemTy.width]; omega)]; exact ht.2
    · rw [rdp _ i8 (by omega) (by simp [MemTy.width])]; exact tg
  · have hlt' := hlt hb r8
    obtain ⟨no, ap⟩ := nh hb r8
    have rdh : ∀ o ty, m'.read (.ptr hb o 0) ty = m.read (.ptr hb o 0) ty := fun o ty =>
      k.read hb o 0 ty hlt' no fun r hr _ _ _ e => Or.inl (ap r hr _ _ _ e)
    refine Or.inr ⟨hs, c1, c2, hb, ne, by rw [rdp _ .ptr (by omega) (by simp [ptr_width])]; exact r8,
      by rw [rdp _ u64 (by omega) (by simp [MemTy.width])]; exact r16,
      by rw [rdp _ u64 (by omega) (by simp [MemTy.width])]; exact r24,
      ⟨k.owned hb hlt' no ht.own, by rw [k.kind hb hlt']; exact ht.heap,
        by rw [(k.root hb _ hlt' no ht.own.root).2.1]; exact ht.size, ht.text.of_reads fun o ty => rdh o ty⟩⟩

/-- `clear()` keeps where the bytes are. -/
theorem clear_heap {s s1 : TbcDs.Str} {t : List Char} (h : s.Rep t) (hc : s.clear = .ok s1) : s1.heap = s.heap := by
  obtain ⟨s', he, hh, -⟩ := TbcDs.Str.setSize_ok (s := s) (n := 0) (Nat.zero_le _) h.2.2.1
  unfold TbcDs.Str.clear at hc
  rw [he] at hc; cases hc; exact hh

/-- `clear()` leaves the whole capacity as room. -/
theorem clear_room {s s1 : TbcDs.Str} {t : List Char} (h : s.Rep t) (hc : s.clear = .ok s1) :
    s1.bytes.cap - s1.size = s.bytes.cap := by
  obtain ⟨s', he, -, hz, hcap, -⟩ := TbcDs.Str.setSize_ok (s := s) (n := 0) (Nat.zero_le _) h.2.2.1
  unfold TbcDs.Str.clear at hc
  rw [he] at hc; cases hc; rw [hz, hcap]; rfl

theorem inv_perm {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m : Mem} {l l' : List Nat} (h : Inv rs own m0 m l)
    (e : ∀ b, b ∈ l ↔ b ∈ l') : Inv rs own m0 m l' :=
  ⟨h.fresh, fun b le al => (e b).1 (h.conf b le al), h.keeps, h.next, fun b hb => h.above b ((e b).2 hb),
    fun b hb => h.below b ((e b).2 hb)⟩

section StepsX

variable {P : Program} {o : Oracle} {k : Nat} {fn : Func} {m0 m : Mem} {L X : List Nat} {b i x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

/-- `live x` then `x = rv`, under an invariant whose locals are the frame's and blocks `X` callees allocated. -/
theorem live_assign_x {ty : MemTy} {rv : Rvalue} {v : Value} (I : Inv rs own m0 m (L ++ X))
    (hs1 : (F fn L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : fn.locals[x]? = some (.val ty))
    (hs2 : (F fn L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.rvalue (F fn (L.set x m.next) b (i + 1)) rv = .ok (m1, v))
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F fn L b i)) (St m' k (F fn (L.set x m.next) b (i + 2))) ∧
      Val m' (F fn (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (L.set x m.next ++ X) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) := by
  have lt : x < L.length := Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at h0; cases h0
  have h0' : (L ++ X)[x]? = some b0 := by rw [List.getElem?_append_left lt]; exact h0
  have I1 := I.live h0' (Blk.fresh .«local» ty.width)
  rw [List.set_append_left _ _ lt] at I1
  have st1 : P.step o (St m k (F fn L b i)) =
      St ((m.endBlock b0).alloc (Blk.fresh .«local» ty.width)) k (F fn (L.set x m.next) b (i + 1)) :=
    step_live (fr := F fn L b i) hs1 h0 ht
  have sl1 : Slot ((m.endBlock b0).alloc (Blk.fresh .«local» ty.width)) (F fn (L.set x m.next) b (i + 1)) x m.next ty :=
    live_slot (fr := F fn L b i) h0 ht
  have e1 := TbcHeap.Flow.live_eq m b0 ty.width
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sl1.store adm
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_append_left _ (List.mem_of_getElem? h0))
  have hn := I.next
  refine ⟨m2, (Reach.one st1).step (step_stmt hs2 (by simp) (exec_assign (hr _ e1) hw)), v2.next,
    I1.local_ (fun c lt => o2 c (by simp; omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm), by rw [n2]; simp,
    fun c n1' n2' => by rw [o2 c (by simpa using n2'), e1 c n1' n2']⟩

/-- `dead x` of a local from `m0.next` on, under any invariant. -/
theorem step_dead_x {l : List Nat} (I : Inv rs own m0 m l) (hs : (F fn L b i).stmt? = some (.dead x))
    (h0 : L[x]? = some b0) (hb : m0.next ≤ b0) :
    P.step o (St m k (F fn L b i)) = St (m.endBlock b0) k (F fn L b (i + 1)) ∧ Inv rs own m0 (m.endBlock b0) l := by
  refine ⟨step_stmt hs (by simp) (by simp only [Mem.exec, h0]; rfl), ?_⟩
  exact I.call' (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega))
    (fun c _ d => by by_cases e : c = b0 <;> simp [Mem.endBlock, e, d])
    (fun c le => by have := I.fresh c le; by_cases e : c = b0 <;> simp [Mem.endBlock, e, this]) (I.fresh.endBlock _)
    (Nat.le_refl _)

end StepsX

set_option maxHeartbeats 32000000 in
theorem ma_copy {P : Program}
    (found_cl : P.find clearFn_2.name = some clearFn_2) (found_vw : P.find viewFn_2.name = some viewFn_2)
    (found_ap : P.find appendFn.name = some appendFn) (found_rl : P.find releaseFn_2.name = some releaseFn_2)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_cl : ∀ pb off s t, Triple P clearFn_2 (StrPre pb off s t []) (StringSize.ClearPost pb off s))
    (spec_vw : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_ap : ∀ pb off s t p x, TripleO P appendFn (AppendPre pb off s t p x)
      (fun o m vs r m' => AppendPost pb off s t x m vs r m' ∧ (s.append maximum x ≠ .trap → Granted o r)))
    (spec_rl : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    {orc : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {pb off ob ooff : Nat} {s : TbcDs.Str} {t : List Char}
    {so : TbcDs.Str} {u : List Char} {same : Bool} {vs0 : List Value}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (ho0 : StrAt m0 ob ooff so u)
    (ap : pb ≠ ob ∨ off + 32 ≤ ooff ∨ ooff + 32 ≤ off) (no1 : ∀ hb, Owns m0 ob ooff hb → hb ≠ pb)
    (no2 : ∀ hb, Owns m0 pb off hb → hb ≠ ob) (no3 : ∀ hb hb', Owns m0 pb off hb → Owns m0 ob ooff hb' → hb ≠ hb')
    (hc : same = false) (hh : so.heap = true)
    (I : Inv [] (fun _ => False) m0 m L)
    (v0 : Val m (F operator_Fn_7 L 4 0) 0 (m0.next + 0) .ptr (.ptr pb off 0))
    (v1 : Val m (F operator_Fn_7 L 4 0) 1 (m0.next + 1) .ptr (.ptr ob ooff 0))
    (lx : ∀ y, 8 ≤ y → y ≤ 10 → L[y]? = some (m0.next + y)) (mlo : m0.next + 11 ≤ m.next)
    (gd : ∃ g, m.globals dataGlobal.name = some g) (gs : ∃ g, m.globals sizeGlobal.name = some g) :
    Fin P orc (St m k (F operator_Fn_7 L 4 0)) (fun r m' => MovePost pb off ob ooff s t so u same m0 vs0 r m' ∧
      (s.moveAssign maximum same so ≠ .trap → Granted orc r)) := by
  have plt := h0.lt fresh0
  have olt := ho0.lt fresh0
  have hn := I.next
  have nsp : ¬(pb = ob ∧ off = ooff) := fun ⟨e1, e2⟩ => by subst e1; subst e2; omega
  have npp : ¬Owns m0 pb off pb := fun ow => by
    rcases h0.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, ne, r8, -⟩
    · exact StringSize.str_no_owns h0 hs pb ow
    · exact ne (by rw [StringSize.owns_unique ow r8])
  have npo : ¬Owns m0 pb off ob := fun ow => no2 ob ow rfl
  have nop : ¬Owns m0 ob ooff pb := fun ow => no1 pb ow rfl
  obtain ⟨-, oc1, oc2, ohb, ohne, or8, or16, or24, oht⟩ := ho0.repr.resolve_left fun x => by rw [x.1] at hh; cases hh
  have noo : ¬Owns m0 ob ooff ob := fun ow => ohne (by rw [StringSize.owns_unique ow or8])
  have ohlt : ohb < m0.next := own_lt oht.own fresh0
  have ohP : ∀ hb, Owns m0 pb off hb → hb ≠ ohb := fun hb ow => no3 hb ohb ow or8
  have pown : ∀ hb, Owns m0 pb off hb → hb < m0.next := StringSize.str_owns_lt h0 fresh0
  have h : StrAt m pb off s t := StrAt.of_keepsAll h0 fresh0 I.keeps.all
  have ho : StrAt m ob ooff so u := StrAt.of_keepsAll ho0 fresh0 I.keeps.all
  have ownsP : ∀ hb, Owns m pb off hb ↔ Owns m0 pb off hb :=
    owns_of_read (I.keeps.read pb _ 0 .ptr plt id (by simp))
  -- `clear()`.
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := call_rule (o := orc) (s := St m k (F operator_Fn_7 L 4 0)) (dest := none)
    (spec_cl pb off s t) rfl rfl rfl (operands_cons v0.operand operands_nil) found_cl ⟨I.fresh, rfl, h⟩
  rcases r1 with ((_ | _) | _ | _) <;> try exact hp1.elim
  obtain ⟨s1, hcl, S1, IP⟩ := hp1
  replace IP : StringSize.InPlace pb off m m1 := IP
  obtain ⟨k1, hs1⟩ := ha1.ret_ex
  have I1 : Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 m1 L :=
    (I.weaken (by simp) (fun _ h => h.elim)).call (IP.keeps.weaken (by simp) fun b o => (ownsP b).1 o) IP.dead IP.fresh
      IP.next
  have hn1 := IP.next
  have heap1 : s1.heap = s.heap := clear_heap h.rep hcl
  have owns1 : ∀ hb, Owns m1 pb off hb → Owns m0 pb off hb := fun hb ow =>
    (ownsP hb).1 (owns_back h S1 heap1 IP.owns hb ow)
  have st1 : P.step orc { mem := m1, made := k1, stack := [F operator_Fn_7 L 4 0], status := .ret none } =
      St m1 k1 (F operator_Fn_7 L 4 1) := step_resume rfl
  have mv1 : ∀ {y c ty v}, Val m (F operator_Fn_7 L 4 0) y c ty v → m0.next ≤ c → c < m.next →
      Val m1 (F operator_Fn_7 L 4 1) y c ty v := fun hv le lt =>
    (hv.of_keepsOut IP.keeps lt (fun o => by have := pown _ ((ownsP _).1 o); omega)
      (by intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega)).retarget rfl rfl
  have v01 := mv1 v0 (by omega) (by omega)
  have v11 := mv1 v1 (by omega) (by omega)
  -- `live 8`, the view; `live 9`, `&8`.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := orc) (k := k1) (fn := operator_Fn_7) (b := 4)
    (i := 1) I1 rfl (lx 8 (by decide) (by decide)) rfl
  generalize hL2 : L.set 8 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 8 → L2[y]? = L[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have lenL : 10 < L.length := Nat.lt_of_not_le fun hh => by
    have := lx 10 (by decide) (by decide); rw [List.getElem?_eq_none hh] at this; cases this
  have l88 : L2[8]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self (by omega)
  obtain ⟨m3, R3, v9, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (fn := operator_Fn_7) (b := 4) (i := 2)
    (x := 9) (ty := .ptr) (rv := .use (.addr 8)) (v := .ptr m1.next 0 0) I2 rfl
    (by rw [g2 9 (by decide)]; exact lx 9 (by decide) (by decide)) rfl rfl
    (fun m' _ => by
      have : (L2.set 9 m2.next)[8]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l88]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 9 m2.next = L3 at R3 v9 I3
  have g3 : ∀ y, y ≠ 9 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 : m2.next = m1.next + 1 := n2
  have hn3 : m3.next = m2.next + 1 := n3
  have e13 : ∀ c, c ≠ m0.next + 8 → c ≠ m0.next + 9 → c < m1.next → m3.blocks c = m1.blocks c := fun c h8 h9 lt => by
    rw [e3 c h9 (by omega), e2 c h8 (by omega)]
  have own3 : m3.Own m1.next := own2.of_block_eq (e3 _ (by omega) (by omega))
  have size3 : (m3.blocks m1.next).size = 16 := by rw [e3 _ (by omega) (by omega)]; exact size2
  have v13 : Val m3 (F operator_Fn_7 L3 4 4) 1 (m0.next + 1) .ptr (.ptr ob ooff 0) :=
    vmv v11 (by rw [g3 1 (by decide), g2 1 (by decide)]) (e13 _ (by omega) (by omega) (by omega))
  have v03 : Val m3 (F operator_Fn_7 L3 4 4) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
    vmv v01 (by rw [g3 0 (by decide), g2 0 (by decide)]) (e13 _ (by omega) (by omega) (by omega))
  -- The other at `m3`.
  have outO : ∀ (o : Nat) (ty : MemTy), ooff ≤ o → o + ty.width ≤ ooff + 32 →
      ∀ r ∈ [(Value.ptr pb off 0, 32)], Outside r.1 r.2 ob o ty := by
    intro o ty h1 h2 r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega
  have ho3 : StrAt m3 ob ooff so u :=
    StrAt.keepLow ho0 I3.keeps olt (fun hb ow => by rw [StringSize.owns_unique ow or8]; exact ohlt) npo outO
      fun hb ow => ⟨fun o => no3 hb hb o ow rfl, by
        intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact no1 hb ow⟩
  have ownsO3 : ∀ hb, Owns m3 ob ooff hb → Owns m0 ob ooff hb :=
    fun hb => (owns_of_read (I3.keeps.read ob _ 0 .ptr olt npo (outO _ .ptr (by omega) (by simp only [ptr_width]; omega))) hb).1
  -- `view()` of the other into 8.
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := orc) (s := St m3 k1 (F operator_Fn_7 L3 4 4)) (dest := none)
    (spec_vw (.ptr m1.next 0 0) ob ooff so u) rfl rfl rfl (operands_cons v9.operand (operands_cons v13.operand operands_nil))
    found_vw
    ⟨I3.fresh, rfl, ho3, BoxInt.Mem.Root.canWrite own3.root 0, fun _ _ _ e => by cases e; rw [size3]; decide,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      fun hb ow _ _ _ _ _ _ e1 e2 => by
        cases e1; cases e2; have e := StringSize.owns_unique (ownsO3 hb ow) or8; omega⟩
  rcases r4 with ((_ | _) | _ | _) <;> try exact hp4.elim
  obtain ⟨p, hd, rp4, rn4, So4, W4⟩ := hp4
  replace W4 : Writes m3 m4 (.ptr m1.next 0 0) 16 := W4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have I4 : Inv [(.ptr pb off 0, 32)] (Owns m0 pb off) m0 m4 L3 :=
    I3.call' ((TbcHeap.Lowered.MapInt.bits_keepsOut_of_keeps W4.keeps I3.next fun _ _ _ e => by cases e; omega).weaken
      (fun _ h => absurd h List.not_mem_nil) (fun _ h => h.elim)) W4.keeps.dead W4.dead W4.fresh W4.next
  have hn4 : m3.next ≤ m4.next := W4.next
  have st4 : P.step orc { mem := m4, made := k4, stack := [F operator_Fn_7 L3 4 4], status := .ret none } =
      St m4 k4 (F operator_Fn_7 L3 4 5) := step_resume rfl
  have mv4 : ∀ {y c ty v}, Val m3 (F operator_Fn_7 L3 4 4) y c ty v → c < m3.next → c ≠ m1.next →
      Val m4 (F operator_Fn_7 L3 4 5) y c ty v := fun hv lt ne' =>
    (hv.of_keeps W4.keeps lt fun _ _ _ e => by cases e; exact ne').retarget rfl rfl
  have v04 := mv4 v03 (by omega) (by omega)
  have v14 := mv4 v13 (by omega) (by omega)
  have v94 := mv4 v9 (by omega) (by omega)
  have own4 : m4.Own m1.next := W4.keeps.own _ (by omega) own3
  have K14 : KeepsOut m0.next m1 m4 [(.ptr m1.next 0 0, 16)] (fun _ => False) :=
    (KeepsOut.of_eq fun c lt => e13 c (by omega) (by omega) (by omega)).trans
      (KeepsOut.of_keeps (W4.keeps.mono (by omega)) ⟨16, by simp, Nat.le_refl _⟩)
  have out14 : ∀ b o ty, b < m0.next → ∀ r ∈ [(Value.ptr m1.next 0 0, 16)], Outside r.1 r.2 b o ty := by
    intro b o ty lt r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega
  have S14 : StrAt m4 pb off s1 [] :=
    StrAt.keepLow S1 K14 plt (fun hb ow => pown hb (owns1 hb ow)) id (fun o ty _ _ => out14 pb o ty plt)
      fun hb ow => ⟨id, by intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e
                           have := pown hb (owns1 hb ow); omega⟩
  have owns4 : ∀ hb, Owns m4 pb off hb → Owns m0 pb off hb := fun hb ow =>
    owns1 hb ((owns_of_read (K14.read pb _ 0 .ptr plt id (out14 pb _ .ptr plt)) hb).1 ow)
  -- The text: the other's storage.
  obtain ⟨-, -, -, hb4, -, r84, -, -, ht4⟩ := So4.repr.resolve_left fun x => by rw [x.1] at hh; cases hh
  have e4 : hb4 = ohb := StringSize.owns_unique
    (ownsO3 hb4 ((owns_of_read (W4.keeps.read ob _ 0 .ptr (by omega) fun _ _ _ e => by cases e; exact Or.inl (by omega)) hb4).1 r84)) or8
  rw [e4] at r84 ht4
  have hp : p = .ptr ohb 0 0 := by
    rcases hd with ⟨hs', -⟩ | ⟨-, hb, ow, rfl⟩
    · rw [hh] at hs'; cases hs'
    · rw [StringSize.owns_unique (ownsO3 hb ow) or8]
  subst hp
  have szo : so.size = u.length := ho0.rep.1
  have ulen : u.length < 2 ^ 64 := by have := ho0.rep.2.1; omega
  have TF : TextFrom m4 pb off (.ptr ohb 0 0) u :=
    ⟨rfl, ho0.bytes, Or.inr ⟨ohb, 0, 0, rfl, ht4.own.root.canRead 0, by rw [ht4.size]; have := ho0.rep.2.1; omega,
      fun i hi => by simpa using ht4.text.1 i hi, no1 ohb or8, fun hb ow e => ohP hb (owns4 hb ow) e.symm⟩⟩
  have rp4' : m4.read (.ptr m1.next (0 + 0) 0) .ptr = some (.ptr ohb 0 0) := rp4
  have rn4' : m4.read (.ptr m1.next (0 + 8) 0) u64 = some (.int u.length) := by rw [← szo]; exact rn4
  have R4 : Reach P orc (St m k (F operator_Fn_7 L 4 0)) (St m4 k4 (F operator_Fn_7 L3 4 5)) :=
    have R1 : Reach P orc (St m k (F operator_Fn_7 L 4 0))
        { mem := m1, made := k1, stack := [F operator_Fn_7 L 4 0], status := .ret none } := ⟨n1, hs1⟩
    ((((R1.step st1).step st2).trans R3).trans ⟨n4, hs4⟩).step st4
  have gl4 : m4.globals = m.globals := StringAppend.Flow.Reach.globals R4
  -- `append(view)`.
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule_oracle (o := orc) (s := St m4 k4 (F operator_Fn_7 L3 4 5)) (dest := none)
    (spec_ap pb off s1 [] (.ptr ohb 0 0) (.outside u)) rfl rfl rfl
    (operands_cons v04.operand (operands_cons (op_at v94 own4 rp4') (operands_cons (op_at v94 own4 rn4') operands_nil)))
    found_ap
    ⟨⟨I4.fresh, rfl, S14⟩, ulen, TF, by obtain ⟨g, hg⟩ := gd; exact ⟨g, by rw [gl4]; exact hg⟩,
      by obtain ⟨g, hg⟩ := gs; exact ⟨g, by rw [gl4]; exact hg⟩⟩
  have mvA : s.moveAssign maximum same so = .trap ↔ s1.append maximum (.outside u) = .trap := by
    rw [hc, moveAssign_copy hcl ho0.rep hh]
    cases s1.append maximum (.outside u) <;> simp
  have memP4 : m4.read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr := by
    rw [K14.read pb off 0 .ptr plt id (out14 pb _ .ptr plt), IP.memory, I.keeps.read pb off 0 .ptr plt id (by simp)]
  have outP : ∀ (o : Nat) (ty : MemTy), off ≤ o → o + ty.width ≤ off + 32 →
      ∀ r ∈ [(Value.ptr ob ooff 0, 32)], Outside r.1 r.2 pb o ty := by
    intro o ty h1 h2 r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega
  rcases r5 with ((_ | _) | _ | e) <;> try exact hp5.1.elim
  · -- `append` returned.
    obtain ⟨⟨s2, hap, S5, mem5, RW, arms⟩, -⟩ := hp5
    replace RW : Rewrites pb off m4 m5 := RW
    replace mem5 : m5.read (.ptr pb off 0) .ptr = m4.read (.ptr pb off 0) .ptr := mem5
    replace arms : (u.length ≤ s1.bytes.cap - s1.size ∧ (∀ hb, Owns m4 pb off hb → Owns m5 pb off hb) ∧
        m5.DeadFrom m4.next) ∨ (s1.bytes.cap - s1.size < u.length ∧
          (∀ hb, Owns m4 pb off hb → (m5.blocks hb).alive = false) ∧ ∃ hb, Owns m5 pb off hb ∧ m4.next ≤ hb) := arms
    obtain ⟨k5, hs5⟩ := ha5.ret_ex
    have S5' : StrAt m5 pb off s2 u := by simpa [TbcDs.Str.textOf] using S5
    have K5 : KeepsOut m4.next m4 m5 (RS2 pb off ob ooff) (fun b => Owns m0 pb off b ∨ Owns m0 ob ooff b) :=
      RW.keeps.weaken (by simp) fun b o => Or.inl (owns4 b o)
    have I4' : Inv (RS2 pb off ob ooff) (fun b => Owns m0 pb off b ∨ Owns m0 ob ooff b) m0 m4 L3 :=
      I4.weaken (by simp) fun b o => Or.inl o
    have hn5 := RW.next
    obtain ⟨X, I5, hX, sto, xo⟩ : ∃ X : List Nat,
        Inv (RS2 pb off ob ooff) (fun b => Owns m0 pb off b ∨ Owns m0 ob ooff b) m0 m5 (L3 ++ X) ∧
        (∀ b ∈ X, m4.next ≤ b ∧ b < m5.next) ∧ (∀ hb, Owns m5 pb off hb → Owns m0 pb off hb ∨ hb ∈ X) ∧
        ∀ b ∈ X, Owns m5 pb off b := by
      rcases arms with ⟨fit, keep, d5⟩ | ⟨-, -, hbN, owN, leN⟩
      · refine ⟨[], by rw [List.append_nil]; exact I4'.call K5 d5 RW.fresh RW.next, by simp, fun hb ow => Or.inl ?_, by simp⟩
        exact owns4 hb (owns_back S14 S5' (append_inplace_heap hap fit) keep hb ow)
      · have hlt : hbN < m5.next := StringSize.str_owns_lt S5' RW.fresh hbN owN
        refine ⟨[hbN], inv_perm (VecClone.inv_new I4' K5 (fun b le ne => ?_) RW.fresh leN hlt) (fun b => by simp [or_comm]),
          by simp; exact ⟨leN, hlt⟩, fun hb ow => Or.inr (by simp; exact StringSize.owns_unique ow owN),
          by simp; exact owN⟩
        cases al : (m5.blocks b).alive with
        | false => rfl
        | true => exact absurd (StringSize.owns_unique (RW.new b le al) owN) ne
    have stoX : ∀ hb, Owns m5 pb off hb → hb ≠ ohb ∧ hb ≠ ob ∧ hb ≠ m1.next ∧ hb < m5.next := fun hb ow => by
      have := StringSize.str_owns_lt S5' RW.fresh hb ow
      rcases sto hb ow with o | x
      · have := pown hb o; exact ⟨ohP hb o, no2 hb o, by omega, by omega⟩
      · have := hX hb x; exact ⟨by omega, by omega, by omega, by omega⟩
    have st6 : P.step orc { mem := m5, made := k5, stack := [F operator_Fn_7 L3 4 5], status := .ret none } =
        St m5 k5 (F operator_Fn_7 L3 4 6) := step_resume rfl
    -- `dead 8`.
    have l8 : L3[8]? = some m1.next := by rw [g3 8 (by decide)]; exact l88
    obtain ⟨st7, ID⟩ := step_dead_x (P := P) (o := orc) (k := k5) (fn := operator_Fn_7) (b := 4) (i := 6) I5 rfl l8
      (by omega)
    -- The other, and locals 0 and 1, at `m5.endBlock m1.next`.
    have npo4 : ¬Owns m4 pb off ob := fun o => npo (owns4 ob o)
    have ho5 : StrAt m5 ob ooff so u :=
      StrAt.keepLow So4 RW.keeps (by omega) (fun hb ow => by
          have := StringSize.str_owns_lt So4 I4.fresh hb ow; exact this) npo4 outO
        fun hb ow => ⟨fun o => by
            have e := StringSize.owns_unique (ownsO3 hb ((owns_of_read (W4.keeps.read ob _ 0 .ptr (by omega)
              fun _ _ _ e => by cases e; exact Or.inl (by omega)) hb).1 ow)) or8
            rw [e] at o; exact ohP ohb (owns4 ohb o) rfl, by
          intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e
          have e := StringSize.owns_unique (ownsO3 hb ((owns_of_read (W4.keeps.read ob _ 0 .ptr (by omega)
            fun _ _ _ e => by cases e; exact Or.inl (by omega)) hb).1 ow)) or8
          rw [e]; exact no1 ohb or8⟩
    have rO5 : ∀ o ty, m5.read (.ptr ob o 0) ty = m0.read (.ptr ob o 0) ty →
        (m5.endBlock m1.next).read (.ptr ob o 0) ty = m0.read (.ptr ob o 0) ty := fun o ty h =>
      by rw [read_endBlock_other (by omega)]; exact h
    have ownsOD : ∀ hb, Owns (m5.endBlock m1.next) ob ooff hb → Owns m0 ob ooff hb := fun hb ow => by
      have r1 := (owns_of_read (read_endBlock_other (m := m5) (b := m1.next) (b' := ob) (by omega) (ooff + 8) 0 .ptr) hb).1 ow
      have r2 := (owns_of_read (RW.keeps.read ob _ 0 .ptr (by omega) npo4 (outO _ .ptr (by omega) (by simp only [ptr_width]; omega))) hb).1 r1
      have r3 := (owns_of_read (W4.keeps.read ob _ 0 .ptr (by omega) fun _ _ _ e => by cases e; exact Or.inl (by omega)) hb).1 r2
      exact ownsO3 hb r3
    have hoD : StrAt (m5.endBlock m1.next) ob ooff so u :=
      strBlocks ho5 (Mem.endBlock_other _ (by omega)) fun hb ow => Mem.endBlock_other _ (by
        have := StringSize.owns_unique (ownsO3 hb ((owns_of_read (W4.keeps.read ob _ 0 .ptr (by omega)
          fun _ _ _ e => by cases e; exact Or.inl (by omega)) hb).1 ((owns_of_read (RW.keeps.read ob _ 0 .ptr (by omega) npo4
            (outO _ .ptr (by omega) (by simp only [ptr_width]; omega))) hb).1 ow))) or8
        omega)
    have mv5 : ∀ {y c ty v}, Val m4 (F operator_Fn_7 L3 4 5) y c ty v → m0.next ≤ c → c < m4.next → c ≠ m1.next →
        Val (m5.endBlock m1.next) (F operator_Fn_7 L3 4 7) y c ty v := fun hv le lt ne' =>
      ((hv.of_keepsOut RW.keeps lt (fun o => by have := pown _ (owns4 _ o); omega)
        (by intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega)).of_block_eq
        (Mem.endBlock_other _ ne')).retarget rfl rfl
    have v1D := mv5 v14 (by omega) (by omega) (by omega)
    have v0D := mv5 v04 (by omega) (by omega) (by omega)
    -- `other.release()`.
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := St (m5.endBlock m1.next) k5 (F operator_Fn_7 L3 4 7))
      (dest := none) (spec_rl ob ooff so u) rfl rfl rfl (operands_cons v1D.operand operands_nil) found_rl
      ⟨ID.fresh, rfl, hoD⟩
    rcases r7 with ((_ | _) | _ | _) <;> try exact hp7.elim
    obtain ⟨KO7, freed7, fr7, d7, nx7⟩ := hp7
    replace KO7 : KeepsOut (m5.endBlock m1.next).next (m5.endBlock m1.next) m7 [] (Owns (m5.endBlock m1.next) ob ooff) := KO7
    replace nx7 : (m5.endBlock m1.next).next ≤ m7.next := nx7
    replace d7 : m7.DeadFrom (m5.endBlock m1.next).next := d7
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have I7 := ID.call (KO7.weaken (by simp) fun b o => Or.inr (ownsOD b o)) d7 fr7 nx7
    have nD : (m5.endBlock m1.next).next = m5.next := rfl
    have st8 : P.step orc { mem := m7, made := k7, stack := [F operator_Fn_7 L3 4 7], status := .ret none } =
        St m7 k7 (F operator_Fn_7 L3 4 8) := step_resume rfl
    have nOD' : ∀ c, Owns (m5.endBlock m1.next) ob ooff c → c = ohb := fun c o =>
      StringSize.owns_unique (ownsOD c o) or8
    have mv7 : ∀ {y c ty v}, Val (m5.endBlock m1.next) (F operator_Fn_7 L3 4 7) y c ty v → m0.next ≤ c → c < m5.next →
        Val m7 (F operator_Fn_7 L3 4 8) y c ty v := fun hv le lt =>
      (hv.of_keepsOut KO7 lt (fun o => by have := nOD' _ o; omega) (by simp)).retarget rfl rfl
    have v17 := mv7 v1D (by omega) (by omega)
    have v07 := mv7 v0D (by omega) (by omega)
    -- `live 10`, `0` into it.
    have l10 : L3[10]? = some (m0.next + 10) := by
      rw [g3 10 (by decide), g2 10 (by decide)]; exact lx 10 (by decide) (by decide)
    obtain ⟨m9, R9, v10, I9, n9, e9⟩ := live_assign_x (P := P) (o := orc) (k := k7) (fn := operator_Fn_7) (b := 4)
      (i := 8) (x := 10) (ty := u64) (rv := .cast ⟨64, false⟩ (.const 0)) (v := .int 0) I7 rfl l10 rfl rfl
      (fun _ _ => rvalue_cast_eq (int_const 0) rfl) rfl
    generalize hL9 : L3.set 10 m7.next = L9 at R9 v10 I9
    have g9 : ∀ y, y ≠ 10 → L9[y]? = L3[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
    have hn7 : m5.next ≤ m7.next := nx7
    have v19 : Val m9 (F operator_Fn_7 L9 4 10) 1 (m0.next + 1) .ptr (.ptr ob ooff 0) :=
      vmv v17 (g9 1 (by decide)) (e9 _ (by omega) (by omega))
    have v09 : Val m9 (F operator_Fn_7 L9 4 10) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
      vmv v07 (g9 0 (by decide)) (e9 _ (by omega) (by omega))
    -- `other.setInlineSize(0)`.
    have nown : ¬(Owns m0 pb off ob ∨ Owns m0 ob ooff ob) := fun h => h.elim npo noo
    have ro9 : m9.Own ob := I9.keeps.owned ob olt nown ho0.own
    have so9 : (m9.blocks ob).size = (m0.blocks ob).size := (I9.keeps.root ob _ olt nown ho0.own.root).2.1
    obtain ⟨n10, r10, m10, hp10, ha10⟩ := call_rule (o := orc) (s := St m9 k7 (F operator_Fn_7 L9 4 10)) (dest := none)
      (spec_si ob ooff 0) rfl rfl rfl (operands_cons v19.operand (operands_cons v10.operand operands_nil)) found_si
      ⟨I9.fresh, rfl, ro9, by rw [so9]; exact ho0.fits, by decide⟩
    rcases r10 with ((_ | _) | _ | _) <;> try exact hp10.elim
    rotate_left
    · exact absurd hp10.1 (by decide)
    obtain ⟨-, r8, r31, -, kk, fresh10, dead10, next10⟩ := hp10
    replace kk : KeepsOut m9.next m9 m10 [(.ptr ob (ooff + 8 + 0) 0, 1), (.ptr ob (ooff + 31) 0, 1)] (fun _ => False) := kk
    obtain ⟨k10, hs10⟩ := ha10.ret_ex
    have I10 := I9.call (kk.weaken' (fun r hr => by
        simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
        rcases hr with rfl | rfl
        · exact Or.inl ⟨(.ptr ob ooff 0, 32), by simp, within_ptr (by omega) (by omega)⟩
        · exact Or.inl ⟨(.ptr ob ooff 0, 32), by simp, within_ptr (by omega) (by omega)⟩) fun _ h => h.elim)
      dead10 fresh10 next10
    have outK : ∀ b o ty, (b ≠ ob ∨ o + ty.width ≤ ooff + 8 ∨ ooff + 32 ≤ o) →
        ∀ r ∈ [(Value.ptr ob (ooff + 8 + 0) 0, 1), (.ptr ob (ooff + 31) 0, 1)], Outside r.1 r.2 b o ty := fun b o ty hb =>
      outs_cons (fun _ _ _ e => by cases e; simp [MemTy.width] at hb ⊢; omega)
        (outs_cons (fun _ _ _ e => by cases e; simp [MemTy.width] at hb ⊢; omega) outs_nil)
    have v010 : Val m10 (F operator_Fn_7 L9 4 11) 0 (m0.next + 0) .ptr (.ptr pb off 0) :=
      (v09.of_keepsOut kk (by omega) id fun r hr => by
        simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
        rcases hr with rfl | rfl <;> intro _ _ _ e <;> cases e <;> omega).retarget rfl rfl
    have st11 : P.step orc { mem := m10, made := k10, stack := [F operator_Fn_7 L9 4 10], status := .ret none } =
        St m10 k10 (F operator_Fn_7 L9 4 11) := step_resume rfl
    have st12 : P.step orc (St m10 k10 (F operator_Fn_7 L9 4 11)) =
        { mem := m10.release (F operator_Fn_7 L9 4 11), made := k10, stack := [],
          status := .ret (some (.ptr pb off 0)) } := step_ret' rfl v010.operand
    -- What the run leaves.
    have hx : ∀ b ∈ X, b ∉ L9 := fun b hb hm => by
      have := hX b hb
      rw [← hL9] at hm
      rcases List.mem_or_eq_of_mem_set hm with h' | h'
      · have := I4.below b h'; omega
      · omega
    obtain ⟨KF, freshF, aliveF, nextF, keepX⟩ := VecClone.inv_release_x (inv_perm I10 (fun b => by simp [or_comm]))
      (fr := F operator_Fn_7 L9 4 11) rfl hx
    have eF : ∀ c, c < m0.next → (m10.release (F operator_Fn_7 L9 4 11)).blocks c = m10.blocks c :=
      fun c lt => release_low (fun b hb => I10.above b (List.mem_append_left _ hb)) lt
    have hn9 : m9.next = m7.next + 1 := n9
    have hn10 : m9.next ≤ m10.next := next10
    have nOpb : ¬Owns (m5.endBlock m1.next) ob ooff pb := fun o => no1 ohb or8 (nOD' pb o).symm
    -- `this` through the last steps.
    have rdPF : ∀ o ty, off ≤ o → o + ty.width ≤ off + 32 →
        (m10.release (F operator_Fn_7 L9 4 11)).read (.ptr pb o 0) ty = m5.read (.ptr pb o 0) ty := by
      intro o ty h1 h2
      rw [read_of_block_eq (eF pb plt), kk.read pb o 0 ty (by omega) id (outK pb o ty (by omega)),
        read_of_block_eq (e9 pb (by omega) (by omega)), KO7.read pb o 0 ty (by simp; omega) nOpb (by simp),
        read_endBlock_other (by omega)]
    have ownsF : ∀ hb, Owns (m10.release (F operator_Fn_7 L9 4 11)) pb off hb ↔ Owns m5 pb off hb :=
      owns_of_read (rdPF (off + 8) .ptr (by omega) (by simp only [ptr_width]; omega))
    have eD : (m5.endBlock m1.next).read (.ptr pb (off + 8) 0) .ptr = m5.read (.ptr pb (off + 8) 0) .ptr :=
      read_endBlock_other (by omega) _ _ _
    have e7 : m7.read (.ptr pb (off + 8) 0) .ptr = m5.read (.ptr pb (off + 8) 0) .ptr := by
      rw [KO7.read pb _ 0 .ptr (by simp; omega) nOpb (by simp), eD]
    have e9' : m9.read (.ptr pb (off + 8) 0) .ptr = m5.read (.ptr pb (off + 8) 0) .ptr := by
      rw [read_of_block_eq (e9 pb (by omega) (by omega)), e7]
    have e10 : m10.read (.ptr pb (off + 8) 0) .ptr = m5.read (.ptr pb (off + 8) 0) .ptr := by
      rw [kk.read pb _ 0 .ptr (by omega) id (outK pb _ .ptr (by simp only [ptr_width]; omega)), e9']
    have SD : StrAt (m5.endBlock m1.next) pb off s2 u :=
      strBlocks S5' (Mem.endBlock_other _ (by omega)) fun hb ow => Mem.endBlock_other _ (stoX hb ow).2.2.1
    have S7 : StrAt m7 pb off s2 u :=
      StrAt.keepLow SD KO7 (by simp; omega) (fun hb ow => by have := (stoX hb ((owns_of_read eD hb).1 ow)).2.2.2; simp; omega)
        nOpb (by simp) fun hb ow => ⟨fun o => (stoX hb ((owns_of_read eD hb).1 ow)).1 (nOD' hb o), by simp⟩
    have S9 : StrAt m9 pb off s2 u :=
      strBlocks S7 (e9 pb (by omega) (by omega)) fun hb ow => by
        have := stoX hb ((owns_of_read e7 hb).1 ow); exact e9 hb (by
          rcases sto hb ((owns_of_read e7 hb).1 ow) with o | x
          · have := pown hb o; omega
          · have := hX hb x; omega) (by omega)
    have S10 : StrAt m10 pb off s2 u :=
      StrAt.keepLow S9 kk (by omega) (fun hb ow => by have := (stoX hb ((owns_of_read e9' hb).1 ow)).2.2.2; omega) id
        (fun o ty h1 h2 => outK pb o ty (by omega)) fun hb ow => ⟨id, by
          intro r hr; simp only [List.mem_cons, List.mem_nil_iff, or_false] at hr
          have := (stoX hb ((owns_of_read e9' hb).1 ow)).2.1
          rcases hr with rfl | rfl <;> intro _ _ _ e <;> cases e <;> exact this⟩
    have SF : StrAt (m10.release (F operator_Fn_7 L9 4 11)) pb off s2 u :=
      strBlocks S10 (eF pb plt) fun hb ow => by
        rcases sto hb ((owns_of_read e10 hb).1 ow) with o | x
        · exact eF hb (pown hb o)
        · exact keepX hb x
    -- The other through the last steps.
    have nOob : ¬Owns (m5.endBlock m1.next) ob ooff ob := fun o => ohne (nOD' ob o).symm
    have rO : ∀ o ty, ooff ≤ o → o + ty.width ≤ ooff + 8 →
        (m10.release (F operator_Fn_7 L9 4 11)).read (.ptr ob o 0) ty = m0.read (.ptr ob o 0) ty := by
      intro o ty h1 h2
      rw [read_of_block_eq (eF ob olt), kk.read ob o 0 ty (by omega) id (outK ob o ty (by omega)),
        read_of_block_eq (e9 ob (by omega) (by omega)), KO7.read ob o 0 ty (by simp; omega) nOob (by simp),
        read_endBlock_other (by omega), RW.keeps.read ob o 0 ty (by omega) npo4 (outO o ty h1 (by omega)),
        W4.keeps.read ob o 0 ty (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
        I3.keeps.read ob o 0 ty olt npo (outO o ty h1 (by omega))]
    have eOD : (m5.endBlock m1.next).read (.ptr ob (ooff + 8) 0) .ptr = m0.read (.ptr ob (ooff + 8) 0) .ptr := by
      rw [read_endBlock_other (by omega), RW.keeps.read ob _ 0 .ptr (by omega) npo4 (outO _ .ptr (by omega) (by simp only [ptr_width]; omega)),
        W4.keeps.read ob _ 0 .ptr (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
        I3.keeps.read ob _ 0 .ptr olt npo (outO _ .ptr (by omega) (by simp only [ptr_width]; omega))]
    obtain ⟨q', hq', aq'⟩ := ho0.memory
    have rootO : (m10.release (F operator_Fn_7 L9 4 11)).Root ob (m0.blocks ob).size := KF.root ob _ olt nown ho0.own.root
    have R12 : Reach P orc (St m k (F operator_Fn_7 L 4 0))
        { mem := m10.release (F operator_Fn_7 L9 4 11), made := k10, stack := [], status := .ret (some (.ptr pb off 0)) } :=
      R4.trans ⟨n5, hs5⟩ |>.step st6 |>.step st7 |>.trans ⟨n7, hs7⟩ |>.step st8 |>.trans R9 |>.trans ⟨n10, hs10⟩
        |>.step st11 |>.step st12
    have o4 : ∀ hb, Owns m0 pb off hb → Owns m4 pb off hb := fun hb ow =>
      (owns_of_read (K14.read pb _ 0 .ptr plt id (out14 pb _ .ptr plt)) hb).2 (IP.owns hb ((ownsP hb).2 ow))
    refine R12.done (r := .ret (some (.ptr pb off 0))) ⟨rfl, rfl⟩ ⟨⟨rfl, Or.inr ⟨s2, TbcDs.Str.empty,
      by rw [hc, moveAssign_copy hcl ho0.rep hh, hap]; rfl, SF,
      ⟨TbcDs.Str.empty_rep, (fun _ h => by cases h), KF.owned ob olt nown ho0.own, by rw [rootO.2.1]; exact ho0.fits,
        ⟨q', by rw [rO ooff .ptr (by omega) (by simp only [ptr_width]; omega)]; exact hq', aq'⟩,
        Or.inl ⟨rfl, ⟨(fun i h => by cases h), by rw [read_of_block_eq (eF ob olt)]; exact r8⟩,
          by rw [read_of_block_eq (eF ob olt)]; exact r31⟩⟩,
      by rw [rdPF off .ptr (by omega) (by simp only [ptr_width]; omega), mem5, memP4],
      rO ooff .ptr (by omega) (by simp only [ptr_width]; omega), KF, fun hm => absurd hm (by rw [hc, hh]; simp),
      fun _ => ⟨?_, fun room => ?_, fun room => ?_⟩, freshF, nextF⟩⟩, fun _ _ _ he => by cases he⟩
    · intro hb ow
      have e := StringSize.owns_unique ow or8
      subst e
      have d7' := freed7 hb ((owns_of_read eOD hb).2 ow)
      have d9 : (m9.blocks hb).alive = false := by rw [e9 hb (by omega) (by omega)]; exact d7'
      rw [eF hb ohlt]; exact kk.dead hb (by omega) d9
    · rcases arms with ⟨fit, keep, -⟩ | ⟨nf, -⟩
      · refine ⟨fun hb ow => (ownsF hb).2 (keep hb (o4 hb ow)), fun b le => ?_⟩
        cases al : ((m10.release (F operator_Fn_7 L9 4 11)).blocks b).alive with
        | false => rfl
        | true =>
          have x := aliveF b le al
          have := pown b (owns4 b (owns_back S14 S5' (append_inplace_heap hap fit) keep b (xo b x)))
          have := (hX b x).1
          have := I4.next
          omega
      · rw [clear_room h0.rep hcl] at nf; omega
    · rcases arms with ⟨fit, -⟩ | ⟨-, dead5, hbN, owN, leN⟩
      · rw [clear_room h0.rep hcl] at fit; omega
      refine ⟨fun hb ow => ?_, fun hb ow => ?_, fun b le al => (ownsF b).2 (xo b (aliveF b le al))⟩
      · have hlt := pown hb ow
        have dD : ((m5.endBlock m1.next).blocks hb).alive = false := by
          rw [Mem.endBlock_other _ (by omega)]; exact dead5 hb (o4 hb ow)
        have d7' : (m7.blocks hb).alive = false := KO7.dead hb (by simp; omega) dD
        have d9 : (m9.blocks hb).alive = false := by rw [e9 hb (by omega) (by omega)]; exact d7'
        rw [eF hb hlt]; exact kk.dead hb (by omega) d9
      · rw [StringSize.owns_unique ((ownsF hb).1 ow) owN]; have := I4.next; omega
  · -- `append` threw: it unwinds out of the frame.
    obtain ⟨⟨exc, SU, KA, frU, dU, nxU⟩, gr⟩ := hp5
    replace KA : KeepsAll m4.next m4 m5 := KA
    replace dU : m5.DeadFrom m4.next := dU
    replace nxU : m4.next ≤ m5.next := nxU
    have hU := ha5.unwind_eq
    rw [unwindInto_out rfl] at hU
    have IU := I4.call (KeepsOut.of_all KA) dU frU nxU
    obtain ⟨KF, freshF, deadF, nextF⟩ := IU.release (fr := F operator_Fn_7 L3 4 5) rfl
    have eF : ∀ c, c < m0.next → (m5.release (F operator_Fn_7 L3 4 5)).blocks c = m5.blocks c :=
      fun c lt => release_low IU.above lt
    have owns5 : ∀ hb, Owns m5 pb off hb ↔ Owns m4 pb off hb :=
      owns_of_read ((KA .null 0).read pb _ 0 .ptr (by omega) fun _ _ _ e => by cases e)
    refine (R4.trans ⟨n5, hU⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨nsp, hc, hh, ?_, ⟨s1, hcl, strBlocks SU (eF pb plt)
          fun hb ow => eF hb (pown hb (owns4 hb ((owns5 hb).1 ow)))⟩,
        StrAt.keepLow ho0 KF olt (fun hb ow => by rw [StringSize.owns_unique ow or8]; exact ohlt) npo (fun o ty _ _ r hr => by
            simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; omega)
          fun hb ow => ⟨fun o => no3 hb hb o ow rfl, by
            intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact no1 hb ow⟩,
        by rw [read_of_block_eq (eF pb plt), (KA .null 0).read pb off 0 .ptr (by omega) (fun _ _ _ e => by cases e), memP4],
        KF, fun hb ow => ?_, freshF, deadF, nextF⟩, fun nt => gr fun t => nt (mvA.2 t)⟩
    · rcases exc with ⟨he, ht⟩ | ⟨he, room, hnt⟩
      · exact Or.inl ⟨he, mvA.2 ht⟩
      · exact Or.inr ⟨he, by rw [clear_room h0.rep hcl] at room; exact room, fun t => hnt (mvA.1 t)⟩
    · have hlt := pown hb ow
      have o4 : Owns m4 pb off hb := (owns_of_read (K14.read pb _ 0 .ptr plt id (out14 pb _ .ptr plt)) hb).2
        (IP.owns hb ((ownsP hb).2 ow))
      unfold Owns at o4 ⊢
      rw [read_of_block_eq (eF pb plt), (KA .null 0).read pb _ 0 .ptr (by omega) (fun _ _ _ e => by cases e)]; exact o4

/-! ## `operator=(String&&)` -/

set_option maxHeartbeats 32000000 in
theorem moveAssign_correct (P : Program) (nm : P.find "memcpy" = none)
    (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_cl : P.find clearFn_2.name = some clearFn_2) (found_vw : P.find viewFn_2.name = some viewFn_2)
    (found_ap : P.find appendFn.name = some appendFn) (found_rl : P.find releaseFn_2.name = some releaseFn_2)
    (found_si : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t))
    (spec_cl : ∀ pb off s t, Triple P clearFn_2 (StrPre pb off s t []) (StringSize.ClearPost pb off s))
    (spec_vw : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_ap : ∀ pb off s t p x, TripleO P appendFn (AppendPre pb off s t p x)
      (fun o m vs r m' => AppendPost pb off s t x m vs r m' ∧ (s.append maximum x ≠ .trap → Granted o r)))
    (spec_rl : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off))
    (spec_si : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (so : TbcDs.Str) (u : List Char) (same : Bool) :
    TripleO P operator_Fn_7 (MovePre pb off ob ooff s t so u same)
      (fun o m vs r m' => MovePost pb off ob ooff s t so u same m vs r m' ∧
        (s.moveAssign maximum same so ≠ .trap → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, ho, hsa⟩
  subst hvs
  have plt := h.lt fresh
  have olt := ho.lt fresh
  have acc : operator_Fn_7.accepts [.ptr pb off 0, .ptr ob ooff 0] = true := by
    simp [Func.accepts, operator_Fn_7, MemTy.admits]
  show Fin P orc _ (fun r m' => MovePost pb off ob ooff s t so u same m [.ptr pb off 0, .ptr ob ooff 0] r m' ∧
    (s.moveAssign maximum same so ≠ .trap → Granted orc r))
  rw [enter_call k acc]
  let mE := (m.allocLocals operator_Fn_7.locals [.ptr pb off 0, .ptr ob ooff 0]).1
  let L0 := (entry operator_Fn_7 m).locals
  have nE : mE.next = m.next + 11 := by rw [enter_next]; rfl
  have gE : mE.globals = m.globals := TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  have v0 : Val mE (F operator_Fn_7 L0 0 0) 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val mE (F operator_Fn_7 L0 0 0) 1 (m.next + 1) .ptr (.ptr ob ooff 0) := enter_param rfl rfl
  have I0 : Inv [] (fun _ => False) m mE L0 := Inv.enter fresh
  have lE : ∀ y, y < 11 → L0[y]? = some (m.next + y) := fun y hy => by
    show (List.range' m.next 11)[y]? = some (m.next + y)
    rw [List.getElem?_range' hy]; simp
  have alP : (m.blocks pb).alive = true := h.own.1
  have alO : (m.blocks ob).alive = true := ho.own.1
  have szP : off < (m.blocks pb).size := by have := h.fits; omega
  have szO : ooff < (m.blocks ob).size := by have := ho.fits; omega
  have eP : mE.blocks pb = m.blocks pb := enter_low plt
  have eO : mE.blocks ob = m.blocks ob := enter_low olt
  by_cases hs : pb = ob ∧ off = ooff
  · -- `this == &other`: back.
    obtain ⟨rfl, rfl⟩ := hs
    obtain ⟨m1, R1, v2, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := operator_Fn_7) (b := 0) (i := 0)
      (x := 2) (ty := .int ⟨1, false⟩) (rv := .ptrcmp .eq (.copy (.var 0)) (.copy (.var 1))) (v := .int 1) I0 rfl
      (lE 2 (by decide)) rfl rfl
      (fun m1 e => rvalue_ptrcmp' (vmv v0 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
        (vmv v1 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
        (by simp [Mem.ptrCmp, Mem.ptrEq, e pb (by omega) (by omega), eP, alP])) rfl
    generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
    have v01 : Val m1 (F operator_Fn_7 L1 1 0) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      vmv v0 (by rw [← hL1, List.getElem?_set_ne (by decide)]) (e1 _ (by omega) (by omega))
    have stb : P.step orc (St m1 k (F operator_Fn_7 L1 0 2)) = St m1 k (F operator_Fn_7 L1 1 0) := step_branch' rfl v2.int
    have str : P.step orc (St m1 k (F operator_Fn_7 L1 1 0)) =
        { mem := m1.release (F operator_Fn_7 L1 1 0), made := k, stack := [], status := .ret (some (.ptr pb off 0)) } :=
      step_ret' rfl v01.operand
    have U : Untouched m (m1.release (F operator_Fn_7 L1 1 0)) :=
      Untouched.release (fun b lt => by rw [e1 b (by omega) (by omega), enter_low lt]) I1.fresh I1.next I1.conf I1.above
    exact ((R1.step stb).step str).done (r := .ret (some (.ptr pb off 0))) ⟨rfl, rfl⟩
      ⟨⟨rfl, Or.inl ⟨rfl, rfl, StrAt.of_loads h fresh U.loads, U⟩⟩, fun _ _ _ he => by cases he⟩
  obtain ⟨ap, no1, no2, no3, ⟨q, q', hq, hq', hpe⟩, gd, gs⟩ := hsa.resolve_left hs
  -- `this == &other` is false.
  obtain ⟨m1, R1, v2, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := operator_Fn_7) (b := 0) (i := 0)
    (x := 2) (ty := .int ⟨1, false⟩) (rv := .ptrcmp .eq (.copy (.var 0)) (.copy (.var 1))) (v := .int 0) I0 rfl
    (lE 2 (by decide)) rfl rfl
    (fun m1 e => rvalue_ptrcmp' (vmv v0 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand
      (vmv v1 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega))).operand (by
        simp only [Mem.ptrCmp, Mem.ptrEq, e pb (by omega) (by omega), e ob (by omega) (by omega), eP, eO]
        by_cases e' : pb = ob
        · subst e'
          have : off ≠ ooff := fun x => hs ⟨rfl, x⟩
          simp [alP, this]
        · simp [alP, alO, e', szP, szO])) rfl
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have stb : P.step orc (St m1 k (F operator_Fn_7 L1 0 2)) = St m1 k (F operator_Fn_7 L1 2 0) := step_branch' rfl v2.int
  have hn1 : m1.next = m.next + 12 := by rw [n1, nE]
  -- `memory_ == other.memory_`.
  have v01 : Val m1 (F operator_Fn_7 L1 2 0) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F operator_Fn_7 L1 2 0) 1 (m.next + 1) .ptr (.ptr ob ooff 0) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  have low1 : ∀ b, b < m.next → m1.blocks b = m.blocks b := fun b lt => by
    rw [e1 b (by omega) (by omega), enter_low lt]
  obtain ⟨m2, R2, v3, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k) (fn := operator_Fn_7) (b := 2) (i := 0)
    (x := 3) (ty := .int ⟨1, false⟩) (rv := .ptrcmp .eq (.copy (.«at» 0 0 .ptr)) (.copy (.«at» 1 0 .ptr)))
    (v := .int (if same then 1 else 0)) I1 rfl (by rw [g1 3 (by decide)]; exact lE 3 (by decide)) rfl rfl
    (fun m2 e => rvalue_ptrcmp'
      (op_at (vmv v01 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
        (h.own.of_block_eq (by rw [e pb (by omega) (by omega), low1 pb plt]))
        (by rw [Nat.add_zero, read_of_block_eq (e pb (by omega) (by omega)), read_of_block_eq (low1 pb plt)]; exact hq))
      (op_at (vmv v11 (List.getElem?_set_ne (by decide)) (e _ (by omega) (by omega)))
        (ho.own.of_block_eq (by rw [e ob (by omega) (by omega), low1 ob olt]))
        (by rw [Nat.add_zero, read_of_block_eq (e ob (by omega) (by omega)), read_of_block_eq (low1 ob olt)]; exact hq'))
      (by
        have := ptrEq_congr fresh (fun b lt => by rw [e b (by omega) (by omega), low1 b lt]) hpe
        simp [Mem.ptrCmp, this]))
    (by split <;> rfl)
  generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
  have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 : m2.next = m1.next + 1 := n2
  have v02 : Val m2 (F operator_Fn_7 L2 2 2) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    vmv v01 (g2 0 (by decide)) (e2 _ (by omega) (by omega))
  have v12 : Val m2 (F operator_Fn_7 L2 2 2) 1 (m.next + 1) .ptr (.ptr ob ooff 0) :=
    vmv v11 (g2 1 (by decide)) (e2 _ (by omega) (by omega))
  have R2' := (R1.step stb).trans R2
  have lx2 : ∀ y, 4 ≤ y → y ≤ 10 → L2[y]? = some (m.next + y) := fun y h1 h2 => by
    rw [g2 y (by omega), g1 y (by omega)]; exact lE y (by omega)
  cases same with
  | true =>
    have st : P.step orc (St m2 k (F operator_Fn_7 L2 2 2)) = St m2 k (F operator_Fn_7 L2 3 0) := step_branch' rfl v3.int
    exact (R2'.step st).fin (ma_move nm found_rl found_si spec_rl spec_si fresh h ho ap no1 no2 no3 (Or.inl rfl) I2
      (v02.retarget rfl rfl) (v12.retarget rfl rfl) (fun y h1 h2 => lx2 y (by omega) (by omega)) (by omega))
  | false =>
    have st : P.step orc (St m2 k (F operator_Fn_7 L2 2 2)) = St m2 k (F operator_Fn_7 L2 5 0) := step_branch' rfl v3.int
    -- `other.onHeap()`.
    obtain ⟨m3, k3, R3, v4, I3, KO3, lt3⟩ := TbcHeap.Flow.live_call (P := P) (o := orc) (k := k) (fn := operator_Fn_7) (callee := onHeapFn)
      (b := 5) (i := 0) (x := 4) (ty := .int ⟨1, false⟩) (U := .int (if so.heap then 1 else 0))
      (vs := [.ptr ob ooff 0]) I2 rfl (lx2 4 (by decide) (by decide)) rfl rfl
      (fun m' e => operands_cons (vmv (L' := L2.set 4 m2.next) (b' := 5) (i' := 1) v12 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand operands_nil)
      found_oh (spec_oh ob ooff so u) (fun m' I' _ => ⟨I'.fresh, rfl, StrAt.of_keepsAll ho fresh I'.keeps.all⟩)
      (fun m1 r m' hp => by
        match r, hp with
        | .ret (some _), ⟨e, R⟩ => exact ⟨by rw [e], R.2⟩)
      (by split <;> rfl)
    generalize hL3 : L2.set 4 m2.next = L3 at R3 v4 I3
    have g3 : ∀ y, y ≠ 4 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
    have lx3 : ∀ y, 5 ≤ y → y ≤ 10 → L3[y]? = some (m.next + y) := fun y h1 h2 => by
      rw [g3 y (by omega)]; exact lx2 y (by omega) h2
    have v03 : Val m3 (F operator_Fn_7 L3 5 2) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
      TbcHeap.Flow.vmvO v02 (g3 0 (by decide)) KO3 (by omega) (by omega)
    have v13 : Val m3 (F operator_Fn_7 L3 5 2) 1 (m.next + 1) .ptr (.ptr ob ooff 0) :=
      TbcHeap.Flow.vmvO v12 (g3 1 (by decide)) KO3 (by omega) (by omega)
    have R3' := (R2'.step st).trans R3
    have hn3 : m2.next < m3.next := lt3
    cases hh : so.heap with
    | true =>
      rw [hh] at v4
      have st' : P.step orc (St m3 k3 (F operator_Fn_7 L3 5 2)) = St m3 k3 (F operator_Fn_7 L3 4 0) :=
        step_branch' rfl v4.int
      have gl : m3.globals = m.globals := (StringAppend.Flow.Reach.globals (R3'.step st')).trans gE
      exact (R3'.step st').fin (ma_copy found_cl found_vw found_ap found_rl found_si spec_cl spec_vw spec_ap spec_rl
        spec_si fresh h ho ap no1 no2 no3 rfl hh I3 (v03.retarget rfl rfl) (v13.retarget rfl rfl)
        (fun y h1 h2 => lx3 y (by omega) h2) (by omega)
        (by obtain ⟨g, hg⟩ := gd; exact ⟨g, by rw [gl]; exact hg⟩)
        (by obtain ⟨g, hg⟩ := gs; exact ⟨g, by rw [gl]; exact hg⟩))
    | false =>
      rw [hh] at v4
      have st' : P.step orc (St m3 k3 (F operator_Fn_7 L3 5 2)) = St m3 k3 (F operator_Fn_7 L3 3 0) :=
        step_branch' rfl v4.int
      exact (R3'.step st').fin (ma_move nm found_rl found_si spec_rl spec_si fresh h ho ap no1 no2 no3 (Or.inr hh) I3
        (v03.retarget rfl rfl) (v13.retarget rfl rfl) (fun y h1 h2 => lx3 y (by omega) (by omega)) (by omega))

/-! ## Over the lowered program -/

theorem mfound : program.find "memcpy" = none ∧ program.find onHeapFn.name = some onHeapFn ∧
    program.find clearFn_2.name = some clearFn_2 ∧ program.find viewFn_2.name = some viewFn_2 ∧
    program.find appendFn.name = some appendFn ∧ program.find releaseFn_2.name = some releaseFn_2 ∧
    program.find setInlineSizeFn.name = some setInlineSizeFn := by
  decide +kernel

/-! ## Over the lowered program -/

/-- `operator=(String&&)` in `TbcHeap.Lowered.DsInt.program`. -/
theorem moveAssign_program_oracle (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (so : TbcDs.Str)
    (u : List Char) (same : Bool) :
    TripleO program operator_Fn_7 (MovePre pb off ob ooff s t so u same)
      (fun o m vs r m' => MovePost pb off ob ooff s t so u same m vs r m' ∧
        (s.moveAssign maximum same so ≠ .trap → Granted o r)) :=
  have f := mfound
  moveAssign_correct program f.1 f.2.1 f.2.2.1 f.2.2.2.1 f.2.2.2.2.1 f.2.2.2.2.2.1 f.2.2.2.2.2.2 onHeap_program
    StringSize.clear_program view_program StringAppendMore.append_program_oracle release_program setInline_program
    pb off ob ooff s t so u same

theorem moveAssign_program (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (so : TbcDs.Str) (u : List Char)
    (same : Bool) :
    Triple program operator_Fn_7 (MovePre pb off ob ooff s t so u same) (MovePost pb off ob ooff s t so u same) :=
  (moveAssign_program_oracle pb off ob ooff s t so u same).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `operator=(String&&)` returns where `TbcDs`'s `moveAssign` does not
trap. -/
theorem moveAssign_grants (pb off ob ooff : Nat) (s : TbcDs.Str) (t : List Char) (so : TbcDs.Str) (u : List Char)
    (same : Bool) {o : Oracle} (hg : Grants o) (ok : s.moveAssign maximum same so ≠ .trap) {m : Mem} {vs : List Value}
    (k : Nat) (h : MovePre pb off ob ooff s t so u same m vs) :
    ∃ n w, (program.run o n (operator_Fn_7.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := moveAssign_program_oracle pb off ob ooff s t so u same o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

/-- `operator=(String&&)` never reaches undefined behavior, at any fuel. -/
theorem moveAssign_not_ub {pb off ob ooff : Nat} {s : TbcDs.Str} {t : List Char} {so : TbcDs.Str} {u : List Char}
    {same : Bool} {m : Mem} {vs : List Value} (h : MovePre pb off ob ooff s t so u same m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (operator_Fn_7.call m vs k)).status ≠ .ub :=
  (moveAssign_program pb off ob ooff s t so u same).no_ub orc k h

end TbcHeap.Lowered.StringMoveAssign
