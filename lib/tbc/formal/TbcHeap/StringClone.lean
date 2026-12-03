import TbcHeap.StringAppendMore
import TbcHeap.StringSize

/-!
# `ds::String<SystemAllocator>::clone() const`, as lowered

The triple of `clone()` (`cloneFn_2`): `String copy{*memory_}` (`StringFn`, `StringInt.ctor_program`) into the
result, the `sret` pointer `var 0`; then `copy.append(view())` (`appendFn`, whose triple is a hypothesis here,
`TbcHeap/StringAppendMore.lean`), in a block whose landing pad ends the view's locals, runs `~String` on the result
and `resume`s. The
copy holds the original's text, as `TbcDs`'s `append` of it to the empty string gives it; the original is as it
was. Where `append` throws, the copy, still the empty inline `String`, is destroyed, and nothing is allocated.

The shared lemmas of this file (`StrAt.keepOut`, `textFrom_data`, `append_inplace_heap`, `owns_back`) are public:
`TbcHeap/StringMoveAssign.lean` uses them too.
-/

namespace TbcHeap.Lowered.StringClone

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.StringInt
open TbcHeap.Lowered.StringAppendMore
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)
open TbcHeap.Flow (step_resume_term Reach Reach.one Reach.trans Reach.step Reach.done Fin F St operands_cons operands_nil
  vmv live_val live_obj live_assign step_dead op_at own_lt)

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-! ## The `String` across calls -/

/-- A call whose `KeepsOut` leaves the `String`'s 32 bytes outside its objects, and its block and storage not
owned, keeps the `String`. -/
theorem StrAt.keepOut {N : Nat} {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char}
    {rs : List (Value × Nat)} {own : Nat → Prop} (h : StrAt m pb off s t) (fresh : m.Fresh)
    (k : KeepsOut N m m' rs own) (le : m.next ≤ N) (np : ¬own pb)
    (out : ∀ o ty, off ≤ o → o + ty.width ≤ off + 32 → ∀ r ∈ rs, Outside r.1 r.2 pb o ty)
    (nh : ∀ hb, Owns m pb off hb → ¬own hb ∧ ∀ r ∈ rs, Apart r.1 hb) : StrAt m' pb off s t := by
  have plt := h.lt fresh
  have rdp : ∀ o ty, off ≤ o → o + ty.width ≤ off + 32 → m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty :=
    fun o ty h1 h2 => k.read pb o 0 ty (by omega) np (out o ty h1 h2)
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, k.owned pb (by omega) np h.own, by rw [(k.root pb _ (by omega) np h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rdp off .ptr (by omega) (by simp [BoxInt.ptr_width])]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · have l23 : t.length ≤ 23 := by
      obtain ⟨e1, e2, e3, -⟩ := h.rep; rw [e3 hs] at e2; simp [TbcDs.Str.inline] at e2; omega
    refine Or.inl ⟨hs, ⟨fun i hi => ?_, ?_⟩, ?_⟩
    · rw [rdp _ i8 (by omega) (by simp [MemTy.width]; omega)]; exact ht.1 i hi
    · rw [rdp _ i8 (by omega) (by simp [MemTy.width]; omega)]; exact ht.2
    · rw [rdp _ i8 (by omega) (by simp [MemTy.width])]; exact tg
  · have hlt := own_lt ht.own fresh
    obtain ⟨no, ap⟩ := nh hb r8
    have rdh : ∀ o ty, m'.read (.ptr hb o 0) ty = m.read (.ptr hb o 0) ty := fun o ty =>
      k.read hb o 0 ty (by omega) no fun r hr _ _ _ e => Or.inl (ap r hr _ _ _ e)
    refine Or.inr ⟨hs, c1, c2, hb, ne, by rw [rdp _ .ptr (by omega) (by simp [BoxInt.ptr_width])]; exact r8,
      by rw [rdp _ u64 (by omega) (by simp [MemTy.width])]; exact r16,
      by rw [rdp _ u64 (by omega) (by simp [MemTy.width])]; exact r24,
      ⟨k.owned hb (by omega) no ht.own, by rw [k.kind hb (by omega)]; exact ht.heap,
        by rw [(k.root hb _ (by omega) no ht.own.root).2.1]; exact ht.size, ht.text.of_reads fun o ty => rdh o ty⟩⟩

/-- The blocks a `String` owns, through its `data` at `+8`, read as the same pointer where those bytes do. -/
theorem owns_of_read {m m' : Mem} {pb off : Nat} (e : m'.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr)
    (hb : Nat) : Owns m' pb off hb ↔ Owns m pb off hb := by
  unfold Owns; rw [e]

/-- What `view()` gives of a `String`, `data()`, reads its text from a block other than another `String`'s
(`rb`, which owns nothing), and other than the storage of that one: the text `append` asks of it. -/
theorem textFrom_data {m : Mem} {pb off rb roff : Nat} {s : TbcDs.Str} {t : List Char} {p : Value}
    (h : StrAt m pb off s t) (hd : DataOf m pb off s p) (ne : rb ≠ pb) (nst : ∀ hb, Owns m pb off hb → hb ≠ rb)
    (no : ∀ hb, ¬Owns m rb roff hb) : TextFrom m rb roff p t := by
  have adm : MemTy.ptr.admits p = true := by
    rcases hd with ⟨-, rfl⟩ | ⟨-, hb, -, rfl⟩ <;> rfl
  refine ⟨adm, h.bytes, Or.inr ?_⟩
  rcases hd with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
  · obtain ⟨-, ht, -⟩ := h.repr.resolve_right fun hh => by rw [hh.1] at hs; cases hs
    have l23 : t.length ≤ 23 := by
      obtain ⟨e1, e2, e3, -⟩ := h.rep; rw [e3 hs] at e2; simp [TbcDs.Str.inline] at e2; omega
    exact ⟨pb, off + 8, 0, rfl, h.own.root.canRead _, by have := h.fits; omega, fun i hi => ht.1 i hi, Ne.symm ne,
      fun hb' ow' => absurd ow' (no hb')⟩
  · obtain ⟨-, c1, -, hb', -, r8, -, -, ht⟩ := h.repr.resolve_left fun hh => by rw [hh.1] at hs; cases hs
    have e : hb' = hb := by unfold Owns at ow; rw [r8] at ow; cases ow; rfl
    subst e
    have sz := h.rep.1; have sc := h.rep.2.1
    exact ⟨hb', 0, 0, rfl, ht.own.root.canRead _, by rw [ht.size]; omega, fun i hi => by simpa using ht.text.1 i hi,
      nst hb' ow, fun hb'' ow' => absurd ow' (no hb'')⟩

/-- `append` in place keeps where the bytes are: on the heap or inline. -/
theorem append_inplace_heap {M : Nat} {s s' : TbcDs.Str} {cs : List Char} (h : s.append M (.outside cs) = .ok s')
    (fit : cs.length ≤ s.bytes.cap - s.size) : s'.heap = s.heap := by
  unfold TbcDs.Str.append at h
  simp only [TbcDs.Str.chars, Res.ok_bind] at h
  by_cases e : cs = []
  · rw [ite_eq_left e] at h; cases h; rfl
  · rw [ite_eq_right e, ite_eq_left fit] at h
    cases hw : s.bytes.writeN s.size cs with
    | ok b =>
      rw [hw, Res.ok_bind] at h
      unfold TbcDs.Str.setSize at h
      cases h1 : b.write (s.size + cs.length) '\x00' with
      | ok b1 =>
        rw [h1, Res.ok_bind] at h
        cases hh : s.heap
        · simp only [hh, Bool.false_eq_true, ite_false] at h
          cases h2 : b1.write TbcDs.Str.inline (Char.ofNat (TbcDs.Str.inline - (s.size + cs.length))) with
          | ok b2 => rw [h2] at h; simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at h; subst h; rfl
          | trap => rw [h2] at h; cases h
          | ub => rw [h2] at h; cases h
        · simp only [hh, ite_true, Res.pure_eq, Res.ok_bind, Res.ok.injEq] at h; subst h; rfl
      | trap => rw [h1] at h; cases h
      | ub => rw [h1] at h; cases h
    | trap => rw [hw] at h; cases h
    | ub => rw [hw] at h; cases h

/-- A `String` that stayed where its bytes were and kept what it owned owns nothing more. -/
theorem owns_back {m m' : Mem} {pb off : Nat} {s s' : TbcDs.Str} {t t' : List Char} (h : StrAt m pb off s t)
    (h' : StrAt m' pb off s' t') (hh : s'.heap = s.heap) (keep : ∀ hb, Owns m pb off hb → Owns m' pb off hb) :
    ∀ hb, Owns m' pb off hb → Owns m pb off hb := by
  intro hb ow
  cases hs : s.heap
  · exact absurd ow (StringSize.str_no_owns h' (by rw [hh, hs]) hb)
  · obtain ⟨-, -, -, hb0, -, r8, -⟩ := h.repr.resolve_left fun x => by rw [x.1] at hs; cases hs
    rw [StringSize.owns_unique ow (keep hb0 r8)]; exact r8

/-! ## `clone()` -/

/-- The object `clone()` writes below its frame: the result's 32 bytes. -/
abbrev RS (rb roff : Nat) : List (Value × Nat) := [(.ptr rb roff 0, 32)]

theorem outRS {rb roff b o : Nat} {ty : MemTy} (ne : b ≠ rb) : ∀ r ∈ RS rb roff, Outside r.1 r.2 b o ty := by
  intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Or.inl ne

theorem apRS {rb roff b : Nat} (ne : b ≠ rb) : ∀ r ∈ RS rb roff, Apart r.1 b := by
  intro r hr; simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact ne

/-- What `clone()` needs: a fresh memory; the result, `sret noalias`, 32 bytes of a block reached only through its
root, its bytes whatever they are, in another block than the original's and its storage: `append` copies the
original's text into it, which its `TextFrom` asks outside the result's block; the original `String`; and
`std::ranges::data` and `size` loaded, which `append` reads on its inline path. -/
def ClonePre (rb roff pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb roff 0, .ptr pb off 0] ∧ m.Own rb ∧ roff + 32 ≤ (m.blocks rb).size ∧ StrAt m pb off s t ∧
    rb ≠ pb ∧ (∀ hb, Owns m pb off hb → hb ≠ rb) ∧ (∃ g, m.globals dataGlobal.name = some g) ∧
    (∃ g, m.globals sizeGlobal.name = some g)

/-- On a return, the result holds the original's text, as `TbcDs`'s `append` of it to the empty `String` gives it,
with the original's allocator; the original is as it was; nothing below the call changed but the result's 32
bytes, the storage the result owns is a block from `m.next` on, new, and no block from `m.next` on is alive but
it. Where `append` throws, past the maximum where `TbcDs`'s `append` traps or, past the empty `String`'s 23 bytes
inline, on `malloc`'s null, the landing pad destroys the result, which `append` left the empty `String`, and
nothing is allocated; the result's bytes, of an object never returned, are then any. -/
def ClonePost (rb roff pb off : Nat) (s : TbcDs.Str) (t : List Char) (m : Mem) (_ : List Value) :
    Outcome → Mem → Prop
  | .ret none, m' => ∃ s', TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) = .ok s' ∧ StrAt m' rb roff s' t ∧
      m'.read (.ptr rb roff 0) .ptr = m.read (.ptr pb off 0) .ptr ∧ StrAt m' pb off s t ∧
      KeepsOut m.next m m' (RS rb roff) (fun _ => False) ∧ (∀ hb, Owns m' rb roff hb → m.next ≤ hb) ∧
      (∀ b, m.next ≤ b → (m'.blocks b).alive = true → Owns m' rb roff b) ∧ m'.Fresh ∧ m.next ≤ m'.next
  | .unwind e, m' => ((e = "std::bad_array_new_length" ∧ TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) = .trap) ∨
      (e = "std::bad_alloc" ∧ 23 < t.length ∧ TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) ≠ .trap)) ∧
      StrAt m' pb off s t ∧
      KeepsOut m.next m m' (RS rb roff) (fun _ => False) ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

set_option maxHeartbeats 16000000 in
theorem clone_correct (P : Program)
    (found_ct : P.find StringFn.name = some StringFn) (found_vw : P.find viewFn_2.name = some viewFn_2)
    (found_ap : P.find appendFn.name = some appendFn) (found_dt : P.find _StringFn.name = some _StringFn)
    (spec_ct : ∀ pb off q, Triple P StringFn (CtorPre pb off q) (CtorPost pb off q))
    (spec_vw : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_ap : ∀ pb off s t p x, TripleO P appendFn (AppendPre pb off s t p x)
      (fun o m vs r m' => AppendPost pb off s t x m vs r m' ∧ (s.append maximum x ≠ .trap → Granted o r)))
    (spec_dt : ∀ pb off s t, Triple P _StringFn (StrPre pb off s t []) (DtorPost pb off))
    (rb roff pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    TripleO P cloneFn_2 (ClonePre rb roff pb off s t)
      (fun o m vs r m' => ClonePost rb roff pb off s t m vs r m' ∧
        (TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) ≠ .trap → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, orb, frb, h, ne, nst, gd, gs⟩
  subst hvs
  have plt := h.lt fresh
  have rlt := own_lt orb fresh
  obtain ⟨q, hq, aq⟩ := h.memory
  have acc : cloneFn_2.accepts [.ptr rb roff 0, .ptr pb off 0] = true := by
    simp [Func.accepts, cloneFn_2, MemTy.admits]
  show Fin P orc _ (fun r m' => ClonePost rb roff pb off s t m [.ptr rb roff 0, .ptr pb off 0] r m' ∧
    (TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) ≠ .trap → Granted orc r))
  rw [enter_call k acc]
  let mE := (m.allocLocals cloneFn_2.locals [.ptr rb roff 0, .ptr pb off 0]).1
  let L0 := (entry cloneFn_2 m).locals
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have gE : mE.globals = m.globals := TbcHeap.Lowered.MapInt.bits_globals_allocLocals _ _
  have v0 : Val mE (F cloneFn_2 L0 0 0) 0 (m.next + 0) .ptr (.ptr rb roff 0) := enter_param rfl rfl
  have v1 : Val mE (F cloneFn_2 L0 0 0) 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have I0 : Inv (RS rb roff) (fun _ => False) m mE L0 := Inv.enter fresh
  have lE : ∀ y, y < 5 → L0[y]? = some (m.next + y) := fun y hy => by
    show (List.range' m.next 5)[y]? = some (m.next + y)
    rw [List.getElem?_range' hy]; simp
  have pE : mE.Own pb := Mem.Own.of_block_eq (enter_low plt) h.own
  have ownsM : ∀ {mm : Mem} {L' : List Nat}, Inv (RS rb roff) (fun _ => False) m mm L' → ∀ hb, Owns mm pb off hb →
      Owns m pb off hb := fun I' hb ow => (owns_of_read (I'.keeps.read pb _ 0 .ptr plt id (outRS (Ne.symm ne))) hb).1 ow
  have ownsI : ∀ {mm : Mem} {L' : List Nat}, Inv (RS rb roff) (fun _ => False) m mm L' → ∀ hb, Owns mm pb off hb →
      hb < m.next := fun I' hb ow => StringSize.str_owns_lt h fresh hb (ownsM I' hb ow)
  -- `live 2`, `memory_` into it.
  obtain ⟨m1, R1, v2, I1, n1, e1⟩ := live_assign (P := P) (o := orc) (k := k) (fn := cloneFn_2) (b := 0) (i := 0)
    (x := 2) (ty := .ptr) (rv := .use (.copy (.«at» 1 0 .ptr))) (v := q) I0 rfl (lE 2 (by decide)) rfl rfl
    (fun m1 e => rvalue_use (op_at (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v1 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))) (pE.of_block_eq (e pb (by omega) (by omega)))
      (by rw [Nat.add_zero, read_of_block_eq (e pb (by omega) (by omega)), read_of_block_eq (enter_low plt)]; exact hq)))
    aq
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 : Val m1 (F cloneFn_2 L1 0 2) 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
    vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  have v11 : Val m1 (F cloneFn_2 L1 0 2) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    vmv v1 (g1 1 (by decide)) (e1 _ (by omega) (by omega))
  -- `String(memory)` into the result.
  have orb1 : m1.Own rb := I1.keeps.owned rb rlt id orb
  have frb1 : roff + 32 ≤ (m1.blocks rb).size := by rw [(I1.keeps.root rb _ rlt id orb.root).2.1]; exact frb
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := orc) (s := St m1 k (F cloneFn_2 L1 0 2)) (dest := none)
    (spec_ct rb roff q) rfl rfl rfl (operands_cons v01.operand (operands_cons v2.operand operands_nil)) found_ct
    ⟨I1.fresh, rfl, orb1, frb1, aq⟩
  rcases r2 with ((_ | _) | _ | _) <;> try exact hp2.elim
  obtain ⟨S2, rq2, KO2, fr2, d2, nx2⟩ := hp2
  obtain ⟨k2, hs2⟩ := ha2.ret_ex
  have I2 : Inv (RS rb roff) (fun _ => False) m m2 L1 := I1.call KO2 d2 fr2 nx2
  have st2 : P.step orc { mem := m2, made := k2, stack := [F cloneFn_2 L1 0 2], status := .ret none } =
      St m2 k2 (F cloneFn_2 L1 0 3) := step_resume rfl
  have st3 : P.step orc (St m2 k2 (F cloneFn_2 L1 0 3)) = St m2 k2 (F cloneFn_2 L1 1 0) := step_goto' rfl
  have hn1 : m1.next = m.next + 6 := by rw [n1, nE]
  have hn2 : m1.next ≤ m2.next := nx2
  have mv2 : ∀ {y c ty v}, Val m1 (F cloneFn_2 L1 0 2) y c ty v → c < m1.next → c ≠ rb →
      Val m2 (F cloneFn_2 L1 1 0) y c ty v := fun hv lt ne' =>
    (hv.of_keepsOut KO2 lt id (apRS ne')).retarget rfl rfl
  have v02 := mv2 v01 (by omega) (by omega)
  have v12 := mv2 v11 (by omega) (by omega)
  -- `live 3`, the view; `live 4`, `&3`.
  obtain ⟨m3, st4, own3, size3, I3, n3, e3⟩ := live_obj (P := P) (o := orc) (k := k2) (fn := cloneFn_2) (b := 1) (i := 0)
    I2 rfl (by rw [g1 3 (by decide)]; exact lE 3 (by decide)) rfl
  generalize hL3 : L1.set 3 m2.next = L3 at st4 I3
  have g3 : ∀ y, y ≠ 3 → L3[y]? = L1[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have l33 : L3[3]? = some m2.next := by
    rw [← hL3]; exact List.getElem?_set_self (by rw [← hL1, List.length_set]; show 3 < (List.range' m.next 5).length; simp)
  obtain ⟨m4, R4, v4, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k2) (fn := cloneFn_2) (b := 1) (i := 1)
    (x := 4) (ty := .ptr) (rv := .use (.addr 3)) (v := .ptr m2.next 0 0) I3 rfl
    (by rw [g3 4 (by decide), g1 4 (by decide)]; exact lE 4 (by decide)) rfl rfl
    (fun m' _ => by
      have : (L3.set 4 m3.next)[3]? = some m2.next := by rw [List.getElem?_set_ne (by decide), l33]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL4 : L3.set 4 m3.next = L4 at R4 v4 I4
  have g4 : ∀ y, y ≠ 4 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
  have hn3 : m3.next = m2.next + 1 := n3
  have hn4 : m4.next = m3.next + 1 := n4
  have e34 : ∀ c, c ≠ m.next + 3 → c ≠ m.next + 4 → c < m2.next → m4.blocks c = m2.blocks c := fun c h3 h4 lt => by
    rw [e4 c h4 (by omega), e3 c h3 (by omega)]
  have own4 : m4.Own m2.next := own3.of_block_eq (e4 _ (by omega) (by omega))
  have size4 : (m4.blocks m2.next).size = 16 := by rw [e4 _ (by omega) (by omega)]; exact size3
  have v14 : Val m4 (F cloneFn_2 L4 1 3) 1 (m.next + 1) .ptr (.ptr pb off 0) :=
    vmv v12 (by rw [g4 1 (by decide), g3 1 (by decide)]) (e34 _ (by omega) (by omega) (by omega))
  have v04 : Val m4 (F cloneFn_2 L4 1 3) 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
    vmv v02 (by rw [g4 0 (by decide), g3 0 (by decide)]) (e34 _ (by omega) (by omega) (by omega))
  have S4 : StrAt m4 pb off s t :=
    StrAt.keepOut h fresh I4.keeps (Nat.le_refl _) id (fun _ _ _ _ => outRS (Ne.symm ne))
      fun hb ow => ⟨id, apRS (nst hb ow)⟩
  -- `view()` into the view.
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := call_rule (o := orc) (s := St m4 k2 (F cloneFn_2 L4 1 3)) (dest := none)
    (spec_vw (.ptr m2.next 0 0) pb off s t) rfl rfl rfl (operands_cons v4.operand (operands_cons v14.operand operands_nil))
    found_vw
    ⟨I4.fresh, rfl, S4, BoxInt.Mem.Root.canWrite own4.root 0, fun _ _ _ e => by cases e; rw [size4]; decide,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      fun hb ow _ _ _ _ _ _ e1 e2 => by
        cases e1; cases e2
        have := ownsI I4 hb ow
        omega⟩
  rcases r5 with ((_ | _) | _ | _) <;> try exact hp5.elim
  obtain ⟨p, hd, rp5, rn5, S5, W5⟩ := hp5
  replace W5 : Writes m4 m5 (.ptr m2.next 0 0) 16 := W5
  obtain ⟨k5, hs5⟩ := ha5.ret_ex
  have I5 : Inv (RS rb roff) (fun _ => False) m m5 L4 := StringAppend.inv_local' I4 W5 (by omega)
  have st5 : P.step orc { mem := m5, made := k5, stack := [F cloneFn_2 L4 1 3], status := .ret none } =
      St m5 k5 (F cloneFn_2 L4 1 4) := step_resume rfl
  have hn5 : m4.next ≤ m5.next := W5.next
  have mv5 : ∀ {y c ty v}, Val m4 (F cloneFn_2 L4 1 3) y c ty v → c < m4.next → c ≠ m2.next →
      Val m5 (F cloneFn_2 L4 1 4) y c ty v := fun hv lt ne' =>
    (hv.of_keeps W5.keeps lt fun _ _ _ e => by cases e; exact ne').retarget rfl rfl
  have v05 := mv5 v04 (by omega) (by omega)
  have v45 := mv5 v4 (by omega) (by omega)
  have own5 : m5.Own m2.next := W5.keeps.own _ (by omega) own4
  have sz : s.size = t.length := h.rep.1
  have rp5' : m5.read (.ptr m2.next (0 + 0) 0) .ptr = some p := rp5
  have rn5' : m5.read (.ptr m2.next (0 + 8) 0) u64 = some (.int t.length) := by rw [← sz]; exact rn5
  -- The result, empty, and the text the view gives of the original.
  have SR4 : StrAt m4 rb roff TbcDs.Str.empty [] :=
    strBlocks S2 (e34 rb (by omega) (by omega) (by omega)) fun hb ow => absurd ow (StringSize.str_no_owns S2 rfl hb)
  have SR5 : StrAt m5 rb roff TbcDs.Str.empty [] :=
    StrAt.keepOut SR4 I4.fresh (KeepsOut.of_keeps (rs := [(.ptr m2.next 0 0, 16)]) (own := fun _ => False) W5.keeps
      ⟨16, by simp, Nat.le_refl _⟩) (Nat.le_refl _) id
      (fun _ _ _ _ r hr => by simp only [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact Or.inl (by omega))
      fun hb ow => absurd ow (StringSize.str_no_owns SR4 rfl hb)
  have noR : ∀ hb, ¬Owns m5 rb roff hb := StringSize.str_no_owns SR5 rfl
  have e8 : m5.read (.ptr pb (off + 8) 0) .ptr = m4.read (.ptr pb (off + 8) 0) .ptr :=
    W5.keeps.read pb _ 0 .ptr (by omega) fun _ _ _ e => by cases e; exact Or.inl (by omega)
  have hd5 : DataOf m5 pb off s p := by
    rcases hd with h1 | ⟨hs, hb, ow, rfl⟩
    · exact Or.inl h1
    · exact Or.inr ⟨hs, hb, (owns_of_read e8 hb).2 ow, rfl⟩
  have TF : TextFrom m5 rb roff p t := textFrom_data S5 hd5 ne (fun hb ow => nst hb (ownsM I5 hb ow)) noR
  have tlt : t.length < 2 ^ 64 := by
    have c := h.rep.2.1
    rcases h.repr with ⟨hs, -⟩ | ⟨-, c1, -⟩
    · have := h.rep.2.2.1 hs; simp [TbcDs.Str.inline] at this; omega
    · omega
  have R5 : Reach P orc (St mE k (F cloneFn_2 L0 0 0)) (St m5 k5 (F cloneFn_2 L4 1 4)) :=
    (((((R1.trans ⟨n2, hs2⟩).step st2).step st3).step st4).trans R4).trans ⟨n5, hs5⟩ |>.step st5
  have gl5 : m5.globals = m.globals := (StringAppend.Flow.Reach.globals R5).trans gE
  -- `append(view)`.
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := call_rule_oracle (o := orc) (s := St m5 k5 (F cloneFn_2 L4 1 4)) (dest := none)
    (spec_ap rb roff TbcDs.Str.empty [] p (.outside t)) rfl rfl rfl
    (operands_cons v05.operand (operands_cons (op_at v45 own5 rp5') (operands_cons (op_at v45 own5 rn5') operands_nil)))
    found_ap
    ⟨⟨I5.fresh, rfl, SR5⟩, tlt, TF, by obtain ⟨g, hg⟩ := gd; exact ⟨g, by rw [gl5]; exact hg⟩,
      by obtain ⟨g, hg⟩ := gs; exact ⟨g, by rw [gl5]; exact hg⟩⟩
  have outP : ∀ (o : Nat) (ty : MemTy), off ≤ o → o + ty.width ≤ off + 32 → ∀ r ∈ RS rb roff, Outside r.1 r.2 pb o ty :=
    fun _ _ _ _ => outRS (Ne.symm ne)
  rcases r6 with ((_ | _) | _ | e) <;> try exact hp6.1.elim
  · -- It returned: `dead 3`, and the return.
    obtain ⟨⟨s', hap, S6, mem6, RW, arms⟩, -⟩ := hp6
    replace RW : Rewrites rb roff m5 m6 := RW
    replace arms : (t.length ≤ TbcDs.Str.empty.bytes.cap - TbcDs.Str.empty.size ∧
        (∀ hb, Owns m5 rb roff hb → Owns m6 rb roff hb) ∧ m6.DeadFrom m5.next) ∨
        (TbcDs.Str.empty.bytes.cap - TbcDs.Str.empty.size < t.length ∧
          (∀ hb, Owns m5 rb roff hb → (m6.blocks hb).alive = false) ∧ ∃ hb, Owns m6 rb roff hb ∧ m5.next ≤ hb) := arms
    replace mem6 : m6.read (.ptr rb roff 0) .ptr = m5.read (.ptr rb roff 0) .ptr := mem6
    obtain ⟨k6, hs6⟩ := ha6.ret_ex
    have l3' : L4[3]? = some m2.next := by rw [g4 3 (by decide)]; exact l33
    have st6 : P.step orc { mem := m6, made := k6, stack := [F cloneFn_2 L4 1 4], status := .ret none } =
        St m6 k6 (F cloneFn_2 L4 1 5) := step_resume rfl
    have st7 : P.step orc (St m6 k6 (F cloneFn_2 L4 1 5)) = St (m6.endBlock m2.next) k6 (F cloneFn_2 L4 1 6) :=
      step_stmt rfl (by simp) (by simp only [Mem.exec, l3']; rfl)
    have st8 : P.step orc (St (m6.endBlock m2.next) k6 (F cloneFn_2 L4 1 6)) =
        { mem := (m6.endBlock m2.next).release (F cloneFn_2 L4 1 6), made := k6, stack := [], status := .ret none } :=
      step_ret_none' rfl
    have locs : ∀ b ∈ L4, m.next ≤ b ∧ b < m5.next := fun b hb => ⟨I5.above b hb, I5.below b hb⟩
    have rel : ∀ b, (b < m.next ∨ m5.next ≤ b) →
        ((m6.endBlock m2.next).release (F cloneFn_2 L4 1 6)).blocks b = m6.blocks b := fun b hb => by
      rw [Mem.release_other _ (F cloneFn_2 L4 1 6) (fun hm => by have := locs b hm; omega), Mem.endBlock_other _ (by omega)]
    have S6' : StrAt m6 rb roff s' t := by simpa [TbcDs.Str.textOf] using S6
    have own6 : ∀ hb, Owns m6 rb roff hb → m5.next ≤ hb := fun hb ow => by
      rcases arms with ⟨fit, keep, -⟩ | ⟨-, -, hb0, ow0, le0⟩
      · exact absurd ((owns_back SR5 S6' (append_inplace_heap hap fit) keep) hb ow) (noR hb)
      · rw [StringSize.owns_unique ow ow0]; exact le0
    have KF : KeepsOut m.next m ((m6.endBlock m2.next).release (F cloneFn_2 L4 1 6)) (RS rb roff) (fun _ => False) :=
      (I5.keeps.trans ((RW.keeps.weaken (rs' := RS rb roff) (by simp) fun b o => absurd o (noR b)).mono I5.next)).trans
        (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
    have rF : ((m6.endBlock m2.next).release (F cloneFn_2 L4 1 6)).read (.ptr rb (roff + 8) 0) .ptr =
        m6.read (.ptr rb (roff + 8) 0) .ptr := read_of_block_eq (rel rb (Or.inl rlt)) _ _ _
    refine (R5.trans ⟨n6, hs6⟩ |>.step st6 |>.step st7 |>.step st8).done (r := .ret none) ⟨rfl, rfl⟩
      ⟨⟨s', hap, strBlocks S6' (rel rb (Or.inl rlt)) (fun hb ow => rel hb (Or.inr (own6 hb ow))), ?_,
        StrAt.keepOut h fresh KF (Nat.le_refl _) id outP fun hb ow => ⟨id, apRS (nst hb ow)⟩, KF,
        fun hb ow => Nat.le_trans I5.next (own6 hb ((owns_of_read rF hb).1 ow)), ?_, (RW.fresh.endBlock _).release _, ?_⟩,
        fun _ _ _ he => by cases he⟩
    · rw [read_of_block_eq (rel rb (Or.inl rlt)), mem6,
        W5.keeps.read rb roff 0 .ptr (by omega) (fun _ _ _ e => by cases e; exact Or.inl (by omega)),
        read_of_block_eq (e34 rb (by omega) (by omega) (by omega)), rq2, hq]
    · intro b le alv
      by_cases hm : b ∈ L4
      · rw [Mem.release_local _ (F cloneFn_2 L4 1 6) hm] at alv; cases alv
      · rw [Mem.release_other _ (F cloneFn_2 L4 1 6) hm] at alv
        by_cases e2 : b = m2.next
        · subst e2; simp [Mem.endBlock] at alv
        · rw [Mem.endBlock_other _ e2] at alv
          by_cases lt : b < m5.next
          · exfalso
            cases hm2 : (m5.blocks b).alive with
            | true => exact hm (I5.conf b le hm2)
            | false => rw [RW.keeps.dead b lt hm2] at alv; cases alv
          · exact (owns_of_read rF b).2 (RW.new b (by omega) alv)
    · simp only [Mem.release_next, Mem.endBlock_next]; have := RW.next; have := I5.next; omega
  · -- `append` threw: the landing pad, `dead 4`, `dead 3`, `~String` of the result, and `resume`.
    obtain ⟨⟨exc, SU, KA, frU, dU, nxU⟩, gr⟩ := hp6
    replace KA : KeepsAll m5.next m5 m6 := KA
    replace dU : m6.DeadFrom m5.next := dU
    replace nxU : m5.next ≤ m6.next := nxU
    have hU := ha6.unwind_eq
    rw [unwindInto_pad (l := 2) rfl] at hU
    let fr2 : Frame := ⟨cloneFn_2, L4, 2, 0, some e⟩
    have IU : Inv (RS rb roff) (fun _ => False) m m6 L4 := I5.call (KeepsOut.of_all KA) dU frU nxU
    have l44 : L4[4]? = some m3.next := by
      rw [← hL4]; exact List.getElem?_set_self (by
        rw [← hL3, ← hL1, List.length_set, List.length_set]; show 4 < (List.range' m.next 5).length; simp)
    have l43 : L4[3]? = some m2.next := by rw [g4 3 (by decide)]; exact l33
    -- `dead 4`, `dead 3`: the view's blocks, from `m.next` on, end.
    let mD := (m6.endBlock m3.next).endBlock m2.next
    let kU := (P.run orc n6 (St m5 k5 (F cloneFn_2 L4 1 4))).made
    have stA : P.step orc (St m6 kU fr2) = St (m6.endBlock m3.next) kU fr2.next :=
      step_stmt rfl (by simp) (by simp only [Mem.exec, show fr2.locals = L4 from rfl, l44])
    have stB : P.step orc (St (m6.endBlock m3.next) kU fr2.next) = St mD kU fr2.next.next :=
      step_stmt rfl (by simp) (by simp only [Mem.exec, show fr2.next.locals = L4 from rfl, l43]; rfl)
    have IA := (step_dead (P := P) (o := orc) (k := 0) (fn := cloneFn_2) (b := 2) (i := 0) IU rfl l44).2
    have IB : Inv (RS rb roff) (fun _ => False) m mD L4 :=
      (step_dead (P := P) (o := orc) (k := 0) (fn := cloneFn_2) (b := 2) (i := 1) IA rfl l43).2
    have eD : ∀ c, c < m2.next → mD.blocks c = m6.blocks c := fun c lt => by
      rw [Mem.endBlock_other _ (show c ≠ m2.next by omega), Mem.endBlock_other _ (show c ≠ m3.next by omega)]
    have v06 : Val mD fr2.next.next 0 (m.next + 0) .ptr (.ptr rb roff 0) :=
      (vmv (b' := 2) (i' := 2) (TbcHeap.Flow.vmvK (b' := 2) (i' := 0) v05 rfl KA (by omega)) rfl
        (eD (m.next + 0) (by omega))).retarget rfl rfl
    have SD : StrAt mD rb roff TbcDs.Str.empty [] :=
      strBlocks SU (eD rb (by omega)) fun hb ow => absurd ow (StringSize.str_no_owns SU rfl hb)
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc)
      (s := St mD kU fr2.next.next)
      (dest := none) (spec_dt rb roff TbcDs.Str.empty []) rfl rfl rfl (operands_cons v06.operand operands_nil) found_dt
      ⟨IB.fresh, rfl, SD⟩
    rcases r7 with ((_ | _) | _ | _) <;> try exact hp7.elim
    obtain ⟨KD, -, frD, dD, nxD⟩ := hp7
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have ID : Inv (RS rb roff) (fun _ => False) m m7 L4 :=
      IB.call (KD.weaken (by simp) fun b o => absurd o (StringSize.str_no_owns SD rfl b)) dD frD nxD
    have st9 : P.step orc { mem := m7, made := k7, stack := [fr2.next.next], status := .ret none } =
        { mem := m7, made := k7, stack := [fr2.next.next.next], status := .running } := step_resume rfl
    have st10 : P.step orc { mem := m7, made := k7, stack := [fr2.next.next.next], status := .running } =
        { mem := m7.release fr2.next.next.next, made := k7, stack := [], status := .unwind e } :=
      step_resume_term rfl rfl
    obtain ⟨KF, freshF, deadF, nextF⟩ := ID.release (fr := fr2.next.next.next) rfl
    refine (R5.trans ⟨n6, hU⟩ |>.step stA |>.step stB |>.trans ⟨n7, hs7⟩ |>.step st9 |>.step st10).done
      (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨?_, StrAt.keepOut h fresh KF (Nat.le_refl _) id outP fun hb ow => ⟨id, apRS (nst hb ow)⟩, KF, freshF, deadF,
        nextF⟩, gr⟩
    rcases exc with ⟨he, ht⟩ | ⟨he, room, hnt⟩
    · exact Or.inl ⟨he, ht⟩
    · exact Or.inr ⟨he, by simpa [TbcDs.Str.empty, TbcDs.Str.inline, TbcDs.Str.textLength] using room, hnt⟩

/-! ## Over the lowered program -/

theorem cfound_clone : program.find StringFn.name = some StringFn ∧ program.find viewFn_2.name = some viewFn_2 ∧
    program.find appendFn.name = some appendFn ∧ program.find _StringFn.name = some _StringFn := by
  decide +kernel

/-! ## Over the lowered program -/

/-- `clone()` in `TbcHeap.Lowered.DsInt.program`. -/
theorem clone_program_oracle (rb roff pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    TripleO program cloneFn_2 (ClonePre rb roff pb off s t)
      (fun o m vs r m' => ClonePost rb roff pb off s t m vs r m' ∧
        (TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) ≠ .trap → Granted o r)) :=
  have f := cfound_clone
  clone_correct program f.1 f.2.1 f.2.2.1 f.2.2.2 ctor_program view_program
    StringAppendMore.append_program_oracle dtor_program rb roff pb off s t

theorem clone_program (rb roff pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple program cloneFn_2 (ClonePre rb roff pb off s t) (ClonePost rb roff pb off s t) :=
  (clone_program_oracle rb roff pb off s t).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `clone()` returns where `TbcDs`'s `append` of the text to the
empty `String` does not trap. -/
theorem clone_grants (rb roff pb off : Nat) (s : TbcDs.Str) (t : List Char) {o : Oracle} (hg : Grants o)
    (ok : TbcDs.Str.append maximum TbcDs.Str.empty (.outside t) ≠ .trap) {m : Mem} {vs : List Value} (k : Nat)
    (h : ClonePre rb roff pb off s t m vs) : ∃ n w, (program.run o n (cloneFn_2.call m vs k)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := clone_program_oracle rb roff pb off s t o m vs k h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr ok hg x)

/-- `clone()` never reaches undefined behavior, at any fuel. -/
theorem clone_not_ub {rb roff pb off : Nat} {s : TbcDs.Str} {t : List Char} {m : Mem} {vs : List Value}
    (h : ClonePre rb roff pb off s t m vs) (orc : Oracle) (k : Nat) :
    ∀ n, (program.run orc n (cloneFn_2.call m vs k)).status ≠ .ub :=
  (clone_program rb roff pb off s t).no_ub orc k h

end TbcHeap.Lowered.StringClone
