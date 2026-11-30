import TbcHeap.StringSpec

/-!
# `ds::String<SystemAllocator>`'s reading members, as lowered

The triples of `tag()`, `onHeap()`, `size()`, `capacity()`, `empty()`, `data()`, `view()` and
`storageOf(Heap&)` against `StringSpec.lean`, each composed through `call_rule` from its callees'.
-/

namespace TbcHeap.Lowered.StringInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)

/-! ## What a `String` keeps -/

private theorem own_lt {m : Mem} {b : Nat} (o : m.Own b) (fresh : m.Fresh) : b < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh b le; rw [o.1] at this; cases this

/-- A call that keeps every object below `m.next` but `p`, apart from the `String` and its storage, keeps
the `String`. -/
private theorem StrAt.of_keeps {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} {p : Value} {n : Nat}
    (h : StrAt m pb off s t) (fresh : m.Fresh) (k : Keeps m.next m m' p n) (ap : Apart p pb)
    (aph : ∀ hb, Owns m pb off hb → Apart p hb) : StrAt m' pb off s t := by
  have rd : ∀ b o tg ty, b < m.next → Apart p b → m'.read (.ptr b o tg) ty = m.read (.ptr b o tg) ty :=
    fun b o tg ty lt a => k.read b o tg ty lt fun qb qo qt e => Or.inl (a qb qo qt e)
  have plt := h.lt fresh
  have text : ∀ b o x, b < m.next → Apart p b → TextAt m b o x → TextAt m' b o x :=
    fun b o x lt a ht => ht.of_reads fun o' ty => rd b o' 0 ty lt a
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, k.own pb plt h.own, by rw [(k.root pb _ plt h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rd _ _ _ _ plt ap]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hs, text _ _ _ plt ap ht, by rw [rd _ _ _ _ plt ap]; exact tg⟩
  · have hlt := own_lt ht.own fresh
    have ah := aph hb r8
    refine Or.inr ⟨hs, c1, c2, hb, ne, by rw [rd _ _ _ _ plt ap]; exact r8, by rw [rd _ _ _ _ plt ap]; exact r16,
      by rw [rd _ _ _ _ plt ap]; exact r24, ⟨k.own hb hlt ht.own, by rw [k.kind hb hlt]; exact ht.heap,
      by rw [(k.root hb _ hlt ht.own.root).2.1]; exact ht.size, text _ _ _ hlt ah ht.text⟩⟩

/-- A memory that keeps every object below `m.next`, as loads leave it, keeps the `String`. -/
theorem StrAt.of_keepsAll {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (k : KeepsAll m.next m m') : StrAt m' pb off s t :=
  h.of_keeps fresh (k .null 0) (fun _ _ _ e => by cases e) fun _ _ _ _ _ e => by cases e

/-- A call that only loads keeps the `String`. -/
theorem StrAt.of_loads {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (l : Loads m m') : StrAt m' pb off s t :=
  h.of_keepsAll fresh fun p n => l.keeps p n

/-! ## Runs and steps -/

attribute [local simp] Frame.stmt? Frame.term? Frame.unwind? Frame.next Frame.jump entry List.range'

/-- A run from `s` reaches `s'`. -/
private def Reach (P : Program) (o : Oracle) (s s' : State) : Prop := ∃ n, P.run o n s = s'

private theorem Reach.one {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') : Reach P o s s' := ⟨1, h⟩

private theorem Reach.trans {P : Program} {o : Oracle} {s s' s'' : State} (h : Reach P o s s') (h' : Reach P o s' s'') :
    Reach P o s s'' := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨b, hb⟩ := h'
  exact ⟨a + b, by rw [run_add, ha, hb]⟩

private theorem Reach.done {P : Program} {o : Oracle} {s s' : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (h : Reach P o s s') (e : s'.Ends r) (hp : post r s'.mem) : ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem := by
  obtain ⟨n, hn⟩ := h
  exact ⟨n, r, by rw [hn]; exact e, by rw [hn]; exact hp⟩

private theorem tmono {P : Program} {f : Func} {pre : Mem → List Value → Prop}
    {post post' : Mem → List Value → Outcome → Mem → Prop} (h : Triple P f pre post)
    (w : ∀ m vs r m', pre m vs → post m vs r m' → post' m vs r m') : Triple P f pre post' :=
  fun o m vs k hp => let ⟨n, r, e, q⟩ := h o m vs k hp; ⟨n, r, e, w _ _ _ _ hp q⟩

/-- A function that returns a value `Q` describes and changes nothing below the call. -/
private def UPost (Q : Mem → Value → Prop) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some v), m' => Q m v ∧ Untouched m m'
  | _, _ => False

private theorem _root_.TbcHeap.Untouched.loads {m m' : Mem} (h : Untouched m m') : Loads m m' :=
  Loads.of_all (KeepsAll.of_blocks h.low) h.fresh h.next h.gone

/-- From a triple that changes nothing below the call, one that only reads the `String`. -/
private theorem reads_of {P : Program} {f : Func} {pb off : Nat} {s : TbcDs.Str} {t : List Char}
    {Q : Mem → Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (core : Triple P f (StrPre pb off s t []) (UPost Q))
    (conv : ∀ m vs v m', Q m v → Reads pb off s t m m' → post m vs (.ret (some v)) m') :
    Triple P f (StrPre pb off s t []) post :=
  tmono core fun m vs r m' hp q => by
    cases r with
    | ret rv =>
      cases rv with
      | none => exact q.elim
      | some v => exact conv m vs v m' q.1 ⟨hp.2.2.of_loads hp.1 q.2.loads, q.2.loads⟩
    | trap => exact q.elim
    | unwind _ => exact q.elim

/-- A frame entered from `M`, at `m`, its locals `l`: `Inv`, and every block below `M.next` as it was. -/
private structure Fr (M m : Mem) (l : List Nat) : Prop where
  inv : Inv [] (fun _ => False) M m l
  low : ∀ b, b < M.next → m.blocks b = M.blocks b

private theorem Fr.enter {f : Func} {vs : List Value} {M : Mem} (fresh : M.Fresh) :
    Fr M (M.allocLocals f.locals vs).1 (entry f M).locals :=
  ⟨Inv.enter fresh, fun _ lt => enter_low lt⟩

private theorem Fr.str {M m : Mem} {l : List Nat} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (F : Fr M m l)
    (h : StrAt M pb off s t) (fresh : M.Fresh) : StrAt m pb off s t :=
  h.of_keepsAll fresh (KeepsAll.of_blocks F.low)

private theorem Fr.rd {M m : Mem} {l : List Nat} {b : Nat} (F : Fr M m l) (lt : b < M.next) (o : Nat) (tg : Tag)
    (ty : MemTy) : m.read (.ptr b o tg) ty = M.read (.ptr b o tg) ty :=
  read_of_block_eq (F.low b lt) o tg ty

/-- `live x`: a fresh block for `x`; the other locals as they were. -/
private theorem live_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {fr : Frame} {x b0 : Nat} {ty : MemTy}
    (F : Fr M m fr.locals) (hs : fr.stmt? = some (.live x)) (h0 : fr.locals[x]? = some b0)
    (ht : fr.func.locals[x]? = some (.val ty)) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [{ fr with locals := fr.locals.set x m.next }.next], status := .running } ∧
      Fr M m' ({ fr with locals := fr.locals.set x m.next }.next).locals ∧
      Slot m' { fr with locals := fr.locals.set x m.next }.next x m.next ty ∧ m'.next = m.next + 1 ∧
      (∀ x' b' ty' v', x' ≠ x → b' ≠ b0 → b' ≠ m.next → Val m fr x' b' ty' v' →
        Val m' { fr with locals := fr.locals.set x m.next }.next x' b' ty' v') ∧
      (∀ x' b' ty', x' ≠ x → b' ≠ b0 → b' ≠ m.next → Slot m fr x' b' ty' →
        Slot m' { fr with locals := fr.locals.set x m.next }.next x' b' ty') := by
  have hb0 : M.next ≤ b0 := F.inv.above b0 (List.mem_of_getElem? h0)
  have hn : M.next ≤ m.next := F.inv.next
  refine ⟨_, step_live hs h0 ht, ⟨F.inv.live h0 _, fun b lt => ?_⟩, live_slot h0 ht, by simp,
    fun _ _ _ _ ne nb nn v => v.live ne nb nn, fun _ _ _ ne nb nn v => v.live ne nb nn⟩
  rw [Mem.alloc_other _ _ (by simp; omega), Mem.endBlock_other _ (by omega)]
  exact F.low b lt

/-- `x := rv`, an rvalue that changes nothing. -/
private theorem assign_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {l : List Nat} {fr : Frame} {x b : Nat}
    {ty : MemTy} {rv : Rvalue} {v : Value} (F : Fr M m l) (S : Slot m fr x b ty) (hb : M.next ≤ b)
    (hs : fr.stmt? = some (.assign (.var x) rv)) (hr : m.rvalue fr rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m', made := k, stack := [fr.next], status := .running } ∧
      Fr M m' l ∧ Val m' fr.next x b ty v ∧ m'.next = m.next ∧
      (∀ x' b' ty' v', b' ≠ b → Val m fr x' b' ty' v' → Val m' fr.next x' b' ty' v') ∧
      (∀ x' b' ty', b' ≠ b → Slot m fr x' b' ty' → Slot m' fr.next x' b' ty') := by
  obtain ⟨m', hw, v', o', n', f', a'⟩ := S.store adm
  exact ⟨m', step_stmt hs (fun _ _ _ h => by cases h) (exec_assign hr hw),
    ⟨F.inv.local_ (fun b' lt => o' b' (by omega)) (f' F.inv.fresh) a' (by omega),
      fun b' lt => by rw [o' b' (by omega)]; exact F.low b' lt⟩,
    v'.next, n', fun _ _ _ _ ne w => (w.of_block_eq (o' _ ne)).next, fun _ _ _ ne w => (w.of_block_eq (o' _ ne)).next⟩

/-- Back from a call that changed nothing below it, its value into `x`. -/
private theorem resume_step {P : Program} {o : Oracle} {k : Nat} {M m m' : Mem} {l : List Nat} {fr : Frame}
    {x b : Nat} {ty : MemTy} {g : String} {args : List Operand} {v : Value} (F : Fr M m l) (u : Untouched m m')
    (S : Slot m fr x b ty) (blt : b < m.next) (hb : M.next ≤ b)
    (hs : fr.stmt? = some (.call (some (.var x)) g args)) (adm : ty.admits v = true) :
    ∃ m'', P.step o { mem := m', made := k, stack := [fr], status := .ret (some v) } =
        { mem := m'', made := k, stack := [fr.next], status := .running } ∧
      Fr M m'' l ∧ Val m'' fr.next x b ty v ∧ m.next ≤ m''.next ∧
      (∀ x' b' ty' v', b' < m.next → b' ≠ b → Val m fr x' b' ty' v' → Val m'' fr.next x' b' ty' v') ∧
      (∀ x' b' ty', b' < m.next → b' ≠ b → Slot m fr x' b' ty' → Slot m'' fr.next x' b' ty') := by
  have hn : M.next ≤ m.next := F.inv.next
  have un := u.next
  obtain ⟨m'', hw, v', o', n', f', a'⟩ := (S.of_block_eq (u.low b blt)).store adm
  refine ⟨m'', step_resume_some hs hw, ⟨(F.inv.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next).local_
    (fun b' lt => o' b' (by omega)) (f' u.fresh) a' (by omega), fun b' lt => ?_⟩, v'.next, by omega,
    fun _ _ _ _ lt ne w => ((w.of_block_eq (u.low _ lt)).of_block_eq (o' _ ne)).next,
    fun _ _ _ lt ne w => ((w.of_block_eq (u.low _ lt)).of_block_eq (o' _ ne)).next⟩
  rw [o' b' (by omega), u.low b' (by omega)]; exact F.low b' lt

/-- A call of a function whose triple changes nothing below it. -/
private theorem call_u {P : Program} {o : Oracle} {k : Nat} {m : Mem} {fr : Frame} {dest : Option Place} {g : String}
    {args : List Operand} {f : Func} {vs : List Value} {pre : Mem → List Value → Prop} {Q : Mem → Value → Prop}
    (spec : Triple P f pre (UPost Q)) (hs : fr.stmt? = some (.call dest g args)) (ev : m.operands fr args = .ok (m, vs))
    (found : P.find g = some f) (hp : pre m vs) :
    ∃ v m' k', Q m v ∧ Untouched m m' ∧ Reach P o { mem := m, made := k, stack := [fr], status := .running }
      { mem := m', made := k', stack := [fr], status := .ret (some v) } := by
  obtain ⟨n, r, m', hq, ha⟩ := call_rule (o := o) (s := { mem := m, made := k, stack := [fr], status := .running })
    spec rfl rfl hs ev found hp
  cases r with
  | ret rv =>
    cases rv with
    | none => exact hq.elim
    | some v =>
      obtain ⟨k', e⟩ := ha.ret_ex
      exact ⟨v, m', k', hq.1, hq.2, n, e⟩
  | trap => exact hq.elim
  | unwind _ => exact hq.elim

private theorem branch_step {P : Program} {o : Oracle} {k : Nat} {m : Mem} {fr : Frame} {x b : Nat} {ty : MemTy}
    {c : Bool} {yes no : Label} (hv : Val m fr x b ty (.int (if c then 1 else 0)))
    (ht : fr.term? = some (.branch (.copy (.var x)) yes no)) :
    P.step o { mem := m, made := k, stack := [fr], status := .running } =
      { mem := m, made := k, stack := [fr.jump (cond c yes no)], status := .running } := by
  rw [step_branch' ht hv.int]; cases c <;> rfl

private theorem ret_step {P : Program} {o : Oracle} {k : Nat} {M m : Mem} {fr : Frame} {x b : Nat} {ty : MemTy}
    {v : Value} (F : Fr M m fr.locals) (hv : Val m fr x b ty v) (ht : fr.term? = some (.ret (some (.copy (.var x))))) :
    P.step o { mem := m, made := k, stack := [fr], status := .running } =
        { mem := m.release fr, made := k, stack := [], status := .ret (some v) } ∧ Untouched M (m.release fr) :=
  ⟨step_ret' ht hv.operand, Untouched.release F.low F.inv.fresh F.inv.next F.inv.conf F.inv.above⟩

/-- A field of the object a pointer local points to, in a block reached only through its root. -/
private theorem op_at {m : Mem} {fr : Frame} {x b pb o k : Nat} {ty : MemTy} {v : Value}
    (hv : Val m fr x b .ptr (.ptr pb o 0)) (own : m.Own pb) (hr : m.read (.ptr pb (o + k) 0) ty = some v) :
    m.operand fr (.copy (.«at» x k ty)) = .ok (m, v) :=
  operand_at hv.loc hv.own hv.read (offset_of_read (by rw [hr]; simp)) (load_own own hr)

private theorem operands_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

private theorem operands_cons {m : Mem} {fr : Frame} {a : Operand} {as : List Operand} {v : Value} {vs : List Value}
    (ha : m.operand fr a = .ok (m, v)) (hs : m.operands fr as = .ok (m, vs)) : m.operands fr (a :: as) = .ok (m, v :: vs) := by
  simp only [Mem.operands, ha, hs, Res.ok_bind, Res.pure_eq]

private theorem wrap64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : IntTy).wrap a = a := by
  simp only [IntTy.wrap, Bool.false_eq_true, ite_false]
  exact Int.emod_eq_of_lt (by omega) (by omega)

private theorem holds64 {a : Nat} (ha : a < 2 ^ 64) : (u64 : MemTy).admits (.int a) = true := by
  simp [MemTy.admits, IntTy.holds]; omega

/-! ## The tag byte -/

private theorem wrap_u8_i8 {y : Int} (h0 : 0 ≤ y) (h1 : y < 256) :
    (⟨8, false⟩ : IntTy).wrap ((⟨8, true⟩ : IntTy).wrap y) = y := by
  simp only [IntTy.wrap, Bool.false_eq_true, ite_false, ite_true]
  change (Int.bmod y 256) % ((256 : Nat) : Int) = y
  rw [Int.bmod_emod]
  exact Int.emod_eq_of_lt h0 (by omega)

private theorem StrAt.size_le {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (hs : s.heap = false) : t.length ≤ 23 := by
  have := h.rep.2.1
  have := h.rep.2.2.1 hs
  rw [h.rep.1] at *
  simp [TbcDs.Str.inline] at *
  omega

/-- The byte at `+31`, read as a `char` and cast to `unsigned char`, is the tag. -/
private theorem StrAt.tag_read {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    ∃ x : Int, m.read (.ptr pb (off + 31) 0) i8 = some (.int x) ∧ (⟨8, false⟩ : IntTy).wrap x = tagOf s ∧
      tagOf s < 256 := by
  rcases h.repr with ⟨hs, -, tg⟩ | ⟨hs, c1, -, hb, -, -, -, r24, -⟩
  · have le := h.size_le hs
    have sz := h.rep.1
    refine ⟨_, tg, ?_, by simp [tagOf, hs]; omega⟩
    simp only [tagOf, hs, Bool.false_eq_true, ite_false, IntTy.wrap]
    rw [sz]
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


/-- The bounds of a `String`'s size and capacity. -/
private theorem StrAt.bounds {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    s.size = t.length ∧ s.size ≤ s.bytes.cap ∧ s.bytes.cap < 2 ^ 62 ∧ (s.heap = false → s.bytes.cap = 23) := by
  have r := h.rep
  refine ⟨r.1, r.2.1, ?_, fun hs => by have := r.2.2.1 hs; simpa [TbcDs.Str.inline] using this⟩
  rcases h.repr with ⟨hs, -, -⟩ | ⟨-, c1, -⟩
  · have := r.2.2.1 hs; simp [TbcDs.Str.inline] at this; omega
  · exact c1

private theorem bitsOf64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : IntTy).bitsOf a = a := by
  simp only [IntTy.bitsOf]
  rw [Int.emod_eq_of_lt (by omega) (by omega)]
  simp

/-- The tag's top bit is the heap flag. -/
private theorem and_tag {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    BitOp.eval .and ⟨64, false⟩ (tagOf s : Nat) (128 : Nat) = ((if s.heap then 128 else 0 : Nat) : Int) := by
  obtain ⟨e, le, lt, inl⟩ := h.bounds
  have k1 : ∀ y, y < 24 → y &&& 128 = 0 := by decide
  have k2 : ∀ c, c < 64 → (128 + c) &&& 128 = 128 := by decide
  have tl : tagOf s < 2 ^ 64 := by unfold tagOf; split <;> omega
  simp only [BitOp.eval, bitsOf64 tl, bitsOf64 (show 128 < 2 ^ 64 by decide)]
  cases hs : s.heap
  · have := inl hs
    simp only [tagOf, hs, Bool.false_eq_true, ite_false]
    rw [show Nat.land (23 - s.size) 128 = 0 from k1 _ (by omega)]
    rfl
  · simp only [tagOf, hs, ite_true]
    rw [show Nat.land (128 + s.bytes.cap / 2 ^ 56) 128 = 128 from k2 _ (by omega)]
    rfl

/-- The capacity, below the heap flag. -/
private theorem and_cap {c : Nat} (hc : c < 2 ^ 62) :
    BitOp.eval .and ⟨64, false⟩ ((c : Int) + (heapFlag : Nat)) (9223372036854775807 : Nat) = (c : Int) := by
  have e : ((c : Int) + (heapFlag : Nat)) = ((c + 2 ^ 63 : Nat) : Int) := by simp [heapFlag]
  rw [e]
  simp only [BitOp.eval, bitsOf64 (show c + 2 ^ 63 < 2 ^ 64 by omega), bitsOf64 (show 9223372036854775807 < 2 ^ 64 by decide)]
  rw [show Nat.land (c + 2 ^ 63) 9223372036854775807 = c by
    rw [show (9223372036854775807 : Nat) = 2 ^ 63 - 1 from rfl]
    show (c + 2 ^ 63) &&& 2 ^ 63 - 1 = c
    rw [Nat.and_two_pow_sub_one_eq_mod]; omega]
  exact wrap64 (by omega)

/-! ## `tag()` -/

set_option maxHeartbeats 1600000 in
private theorem tag_core (P : Program) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple P tagFn (StrPre pb off s t []) (UPost fun _ v => v = .int (tagOf s)) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨x, hx, ex, tlt⟩ := h.tag_read
  have acc : tagFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, tagFn, MemTy.admits]
  let mE := (m.allocLocals tagFn.locals [.ptr pb off 0]).1
  let fr := entry tagFn m
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  have ai23 : Triple P operator__Fn_5 (ArrIndexPre pb (off + 8) 0 23)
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
  have S1 := F1.str h fresh
  obtain ⟨m2, st2, F2, v1, e2, -, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr1)
    (v := .ptr pb (off + 8) 0) F1 s1 (by omega) rfl
    (rvalue_offset v0a.loc v0a.own v0a.read (offset_in 8 S1.own.1 (by have := S1.fits; omega))) rfl
  -- `live 2`; `operator[](23)` into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s2, e3, T3, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr2) (x := 2)
    (b0 := m.next + 2) F2 rfl (by simp [fr2, fr1, fr, tagFn]) rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 2 m2.next }.next
  have v1a := T3 1 _ _ _ (by decide) (by omega) (by omega) v1
  have S3 := F3.str h fresh
  obtain ⟨p, m4, k4, rfl, u4, R4⟩ := call_u (o := orc) (k := k) (fr := fr3) ai23 rfl
    (operands_cons v1a.operand (operands_cons (operand_const 23) operands_nil)) found_ai
    ⟨F3.inv.fresh, rfl, by decide, S3.own.1, by have := S3.fits; omega⟩
  obtain ⟨m5, st5, F5, v2, e5, -, -⟩ := resume_step (P := P) (o := orc) (k := k4) (fr := fr3) (v := .ptr pb (off + 8 + 23) 0) F3 u4 s2 (by omega)
    (by omega) rfl rfl
  -- `live 3`; the byte at `+31`, as `unsigned char`, into it.
  let fr5 := fr3.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := P) (o := orc) (k := k4) (fr := fr5) (x := 3)
    (b0 := m.next + 3) F5 rfl (by simp [fr5, fr3, fr2, fr1, fr, tagFn]) rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v2a := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  have S6 := F6.str h fresh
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

theorem tag_correct (P : Program) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off s t, Triple P tagFn (StrPre pb off s t []) (TagPost pb off s t) := fun pb off s t =>
  reads_of (tag_core P found_ai spec_ai pb off s t) fun _ _ _ _ q r => ⟨q, r⟩

/-! ## `onHeap()` -/

set_option maxHeartbeats 1600000 in
private theorem onHeap_core (P : Program) (found_tag : P.find tagFn.name = some tagFn)
    (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple P onHeapFn (StrPre pb off s t []) (UPost fun _ v => v = .int (if s.heap then 1 else 0)) := by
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
  obtain ⟨w, m2, k2, rfl, u2, R2⟩ := call_u (o := orc) (k := k) (fr := fr1) (tag_core P found_ai spec_ai pb off s t) rfl
    (operands_cons v0a.operand operands_nil) found_tag ⟨F1.inv.fresh, rfl, F1.str h fresh⟩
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
    (by rw [rvalue_bitop' v1a.int (int_const 128)]; exact congrArg (fun n => Res.ok (m4, Value.int n)) (and_tag h))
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

theorem onHeap_correct (P : Program) (found_tag : P.find tagFn.name = some tagFn)
    (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t) := fun pb off s t =>
  reads_of (onHeap_core P found_tag found_ai spec_ai pb off s t) fun _ _ _ _ q r => ⟨q, r⟩

/-! ## `size()` -/

set_option maxHeartbeats 3200000 in
private theorem size_core (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple P sizeFn_2 (StrPre pb off s t []) (UPost fun _ v => v = .int s.size) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨-, -, -, tlt⟩ := h.tag_read
  obtain ⟨e, le, clt, inl⟩ := h.bounds
  have acc : sizeFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, sizeFn_2, MemTy.admits]
  let mE := (m.allocLocals sizeFn_2.locals [.ptr pb off 0]).1
  let fr := entry sizeFn_2 m
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`, `live 2`; `onHeap()` into the second.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) F0 rfl (by simp [fr, sizeFn_2]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, st2, F2, s2, e2, T2, TS2⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr1) (x := 2)
    (b0 := m.next + 2) F1 rfl (by simp [fr1, fr, sizeFn_2]) rfl
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 2 m1.next }.next
  have v0b := T2 0 _ _ _ (by decide) (by omega) (by omega) v0a
  have s1a := TS2 1 _ _ (by decide) (by omega) (by omega) s1
  obtain ⟨w, m3, k3, rfl, u3, R3⟩ := call_u (o := orc) (k := k) (fr := fr2)
    (onHeap_core P found_tag found_ai spec_ai pb off s t) rfl
    (operands_cons v0b.operand operands_nil) found_oh ⟨F2.inv.fresh, rfl, F2.str h fresh⟩
  obtain ⟨m4, st4, F4, v2, e4, TV4, TS4⟩ := resume_step (P := P) (o := orc) (k := k3) (fr := fr2)
    (v := .int (if s.heap then 1 else 0)) F2 u3 s2 (by omega) (by omega) rfl (by cases s.heap <;> rfl)
  have v0c := TV4 0 _ _ _ (by omega) (by omega) v0b
  have s1b := TS4 1 _ _ (by omega) (by omega) s1a
  have stB := branch_step (P := P) (o := orc) (k := k3) v2 rfl
  have S4 := F4.str h fresh
  cases hh : s.heap
  · -- inline: `23 - tag()`.
    rw [hh] at stB
    have sle := inl hh
    let frI := fr2.next.jump 2
    obtain ⟨m5, st5, F5, s3, e5, T5, TS5⟩ := live_step (P := P) (o := orc) (k := k3) (fr := frI) (x := 3)
      (b0 := m.next + 3) F4 rfl (by simp [frI, fr2, fr1, fr, sizeFn_2]) rfl
    let frI1 : Frame := { frI with locals := frI.locals.set 3 m4.next }.next
    have v0d := T5 0 _ _ _ (by decide) (by omega) (by omega) (v0c.jump 2)
    have s1c := TS5 1 _ _ (by decide) (by omega) (by omega) (s1b.jump 2)
    obtain ⟨w, m6, k6, rfl, u6, R6⟩ := call_u (o := orc) (k := k3) (fr := frI1)
      (tag_core P found_ai spec_ai pb off s t) rfl
      (operands_cons v0d.operand operands_nil) found_tag ⟨F5.inv.fresh, rfl, F5.str h fresh⟩
    obtain ⟨m7, st7, F7, v3, e7, -, TS7⟩ := resume_step (P := P) (o := orc) (k := k6) (fr := frI1)
      (v := .int (tagOf s)) F5 u6 s3 (by omega) (by omega) rfl (holds64 (by omega))
    have s1d := TS7 1 _ _ (by omega) (by omega) s1c
    let frI2 := frI1.next
    obtain ⟨m8, st8, F8, s4, e8, T8, TS8⟩ := live_step (P := P) (o := orc) (k := k6) (fr := frI2) (x := 4)
      (b0 := m.next + 4) F7 rfl (by simp [frI2, frI1, frI, fr2, fr1, fr, sizeFn_2]) rfl
    let frI3 : Frame := { frI2 with locals := frI2.locals.set 4 m7.next }.next
    have v3a := T8 3 _ _ _ (by decide) (by omega) (by omega) v3
    have s1e := TS8 1 _ _ (by decide) (by omega) (by omega) s1d
    have tg : tagOf s = 23 - s.size := by simp [tagOf, hh]
    obtain ⟨m9, st9, F9, v4, e9, -, TS9⟩ := assign_step (P := P) (o := orc) (k := k6) (fr := frI3)
      (v := .int s.size) F8 s4 (by omega) rfl
      (by rw [rvalue_binop' (int_const 23) v3a.int (TbcHeap.Lowered.VecInt.sub_eval (a := 23) (b := tagOf s)
            (by omega) (by omega)), show 23 - tagOf s = s.size by omega])
      (holds64 (by omega))
    have s1f := TS9 1 _ _ (by omega) s1e
    obtain ⟨m10, st10, F10, v1, e10, -, -⟩ := assign_step (P := P) (o := orc) (k := k6) (fr := frI3.next)
      (v := .int s.size) F9 s1f (by omega) rfl v4.operand (holds64 (by omega))
    have stG := step_goto' (P := P) (o := orc) (k := k6) (m := m10) (more := []) (fr := frI3.next.next) (l := 3) rfl
    obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k6) (fr := frI3.next.next.jump 3) F10 (v1.jump 3) rfl
    have R : Reach P orc (sizeFn_2.call m [.ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans R3 |>.trans (Reach.one st4)
        |>.trans (Reach.one stB) |>.trans (Reach.one st5) |>.trans R6 |>.trans (Reach.one st7)
        |>.trans (Reach.one st8) |>.trans (Reach.one st9) |>.trans (Reach.one st10) |>.trans (Reach.one stG)
        |>.trans (Reach.one stR)
    exact R.done (r := .ret (some (.int s.size))) ⟨rfl, rfl⟩ ⟨rfl, U⟩
  · -- on the heap: `size` at `+16`.
    rw [hh] at stB
    obtain ⟨r16⟩ : m.read (.ptr pb (off + 16) 0) u64 = some (.int s.size) ∧ True := by
      rcases h.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, -, -, r16, -⟩
      · rw [hh] at hs; cases hs
      · rw [e]; exact ⟨r16, trivial⟩
    let frH := fr2.next.jump 1
    obtain ⟨m5, st5, F5, v1, e5, -, -⟩ := assign_step (P := P) (o := orc) (k := k3) (fr := frH)
      (v := .int s.size) F4 (s1b.jump 1) (by omega) rfl
      (rvalue_use (op_at (v0c.jump 1) S4.own (by rw [F4.rd plt]; exact r16))) (holds64 (by omega))
    have stG := step_goto' (P := P) (o := orc) (k := k3) (m := m5) (more := []) (fr := frH.next) (l := 3) rfl
    obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k3) (fr := frH.next.jump 3) F5 (v1.jump 3) rfl
    have R : Reach P orc (sizeFn_2.call m [.ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans R3 |>.trans (Reach.one st4)
        |>.trans (Reach.one stB) |>.trans (Reach.one st5) |>.trans (Reach.one stG) |>.trans (Reach.one stR)
    exact R.done (r := .ret (some (.int s.size))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

theorem size_correct (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off s t, Triple P sizeFn_2 (StrPre pb off s t []) (SizePost pb off s t) := fun pb off s t =>
  reads_of (size_core P found_oh found_tag found_ai spec_ai pb off s t) fun _ _ _ _ q r => ⟨q, r⟩

/-! ## `capacity()` -/

set_option maxHeartbeats 3200000 in
private theorem capacity_core (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (pb off : Nat) (s : TbcDs.Str) (t : List Char) :
    Triple P capacityFn_2 (StrPre pb off s t []) (UPost fun _ v => v = .int s.bytes.cap) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  obtain ⟨e, le, clt, inl⟩ := h.bounds
  have acc : capacityFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, capacityFn_2, MemTy.admits]
  let mE := (m.allocLocals capacityFn_2.locals [.ptr pb off 0]).1
  let fr := entry capacityFn_2 m
  have nE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`, `live 2`; `onHeap()` into the second.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) F0 rfl (by simp [fr, capacityFn_2]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, st2, F2, s2, e2, T2, TS2⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr1) (x := 2)
    (b0 := m.next + 2) F1 rfl (by simp [fr1, fr, capacityFn_2]) rfl
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 2 m1.next }.next
  have v0b := T2 0 _ _ _ (by decide) (by omega) (by omega) v0a
  have s1a := TS2 1 _ _ (by decide) (by omega) (by omega) s1
  obtain ⟨w, m3, k3, rfl, u3, R3⟩ := call_u (o := orc) (k := k) (fr := fr2)
    (onHeap_core P found_tag found_ai spec_ai pb off s t) rfl
    (operands_cons v0b.operand operands_nil) found_oh ⟨F2.inv.fresh, rfl, F2.str h fresh⟩
  obtain ⟨m4, st4, F4, v2, e4, TV4, TS4⟩ := resume_step (P := P) (o := orc) (k := k3) (fr := fr2)
    (v := .int (if s.heap then 1 else 0)) F2 u3 s2 (by omega) (by omega) rfl (by cases s.heap <;> rfl)
  have v0c := TV4 0 _ _ _ (by omega) (by omega) v0b
  have s1b := TS4 1 _ _ (by omega) (by omega) s1a
  have stB := branch_step (P := P) (o := orc) (k := k3) v2 rfl
  have S4 := F4.str h fresh
  cases hh : s.heap
  · -- inline: 23.
    rw [hh] at stB
    let frI := fr2.next.jump 2
    obtain ⟨m5, st5, F5, v1, e5, -, -⟩ := assign_step (P := P) (o := orc) (k := k3) (fr := frI)
      (v := .int s.bytes.cap) F4 (s1b.jump 2) (by omega) rfl (by rw [inl hh]; rfl) (holds64 (by omega))
    have stG := step_goto' (P := P) (o := orc) (k := k3) (m := m5) (more := []) (fr := frI.next) (l := 3) rfl
    obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k3) (fr := frI.next.jump 3) F5 (v1.jump 3) rfl
    have R : Reach P orc (capacityFn_2.call m [.ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans R3 |>.trans (Reach.one st4)
        |>.trans (Reach.one stB) |>.trans (Reach.one st5) |>.trans (Reach.one stG) |>.trans (Reach.one stR)
    exact R.done (r := .ret (some (.int s.bytes.cap))) ⟨rfl, rfl⟩ ⟨rfl, U⟩
  · -- on the heap: the flagged capacity at `+24`, its flag masked off.
    rw [hh] at stB
    obtain ⟨r24⟩ : m.read (.ptr pb (off + 24) 0) u64 = some (.int ((s.bytes.cap : Int) + (heapFlag : Nat))) ∧ True := by
      rcases h.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, -, -, -, r24, -⟩
      · rw [hh] at hs; cases hs
      · exact ⟨r24, trivial⟩
    let frH := fr2.next.jump 1
    obtain ⟨m5, st5, F5, s3, e5, T5, TS5⟩ := live_step (P := P) (o := orc) (k := k3) (fr := frH) (x := 3)
      (b0 := m.next + 3) F4 rfl (by simp [frH, fr2, fr1, fr, capacityFn_2]) rfl
    let frH1 : Frame := { frH with locals := frH.locals.set 3 m4.next }.next
    have v0d := T5 0 _ _ _ (by decide) (by omega) (by omega) (v0c.jump 1)
    have s1c := TS5 1 _ _ (by decide) (by omega) (by omega) (s1b.jump 1)
    have S5 := F5.str h fresh
    obtain ⟨m6, st6, F6, v3, e6, -, TS6⟩ := assign_step (P := P) (o := orc) (k := k3) (fr := frH1)
      (v := .int s.bytes.cap) F5 s3 (by omega) rfl
      (by rw [rvalue_bitop' (int_of_operand (op_at v0d S5.own (by rw [F5.rd plt]; exact r24))) (int_const _)]
          exact congrArg (fun n => Res.ok (m5, Value.int n)) (and_cap clt))
      (holds64 (by omega))
    have s1d := TS6 1 _ _ (by omega) s1c
    obtain ⟨m7, st7, F7, v1, e7, -, -⟩ := assign_step (P := P) (o := orc) (k := k3) (fr := frH1.next)
      (v := .int s.bytes.cap) F6 s1d (by omega) rfl v3.operand (holds64 (by omega))
    have stG := step_goto' (P := P) (o := orc) (k := k3) (m := m7) (more := []) (fr := frH1.next.next) (l := 3) rfl
    obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k3) (fr := frH1.next.next.jump 3) F7 (v1.jump 3) rfl
    have R : Reach P orc (capacityFn_2.call m [.ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans R3 |>.trans (Reach.one st4)
        |>.trans (Reach.one stB) |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans (Reach.one st7)
        |>.trans (Reach.one stG) |>.trans (Reach.one stR)
    exact R.done (r := .ret (some (.int s.bytes.cap))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

theorem capacity_correct (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off s t, Triple P capacityFn_2 (StrPre pb off s t []) (CapacityPost pb off s t) := fun pb off s t =>
  reads_of (capacity_core P found_oh found_tag found_ai spec_ai pb off s t) fun _ _ _ _ q r => ⟨q, r⟩

/-! ## `empty()` -/

set_option maxHeartbeats 1600000 in
theorem empty_correct (P : Program) (found_size : P.find sizeFn_2.name = some sizeFn_2)
    (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off s t, Triple P emptyFn_2 (StrPre pb off s t []) (EmptyPost pb off s t) := by
  intro pb off s t
  refine reads_of (Q := fun _ v => v = .int (if s.size = 0 then 1 else 0)) ?_ fun _ _ _ _ q r => ⟨q, r⟩
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨e, le, clt, inl⟩ := h.bounds
  have acc : emptyFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, emptyFn_2, MemTy.admits]
  let mE := (m.allocLocals emptyFn_2.locals [.ptr pb off 0]).1
  let fr := entry emptyFn_2 m
  have nE : mE.next = m.next + 4 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`; `size()` into it.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) F0 rfl (by simp [fr, emptyFn_2]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨w, m2, k2, rfl, u2, R2⟩ := call_u (o := orc) (k := k) (fr := fr1)
    (size_core P found_oh found_tag found_ai spec_ai pb off s t) rfl
    (operands_cons v0a.operand operands_nil) found_size ⟨F1.inv.fresh, rfl, F1.str h fresh⟩
  obtain ⟨m3, st3, F3, v1, e3, -, -⟩ := resume_step (P := P) (o := orc) (k := k2) (fr := fr1)
    (v := .int s.size) F1 u2 s1 (by omega) (by omega) rfl (holds64 (by omega))
  -- `live 2`; `0` into it.
  let fr3 := fr1.next
  obtain ⟨m4, st4, F4, s2, e4, T4, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := fr3) (x := 2)
    (b0 := m.next + 2) F3 rfl (by simp [fr3, fr1, fr, emptyFn_2]) rfl
  let fr4 : Frame := { fr3 with locals := fr3.locals.set 2 m3.next }.next
  have v1a := T4 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨m5, st5, F5, v2, e5, T5, -⟩ := assign_step (P := P) (o := orc) (k := k2) (fr := fr4)
    (v := .int ((0 : Nat) : Int)) F4 s2 (by omega) rfl (rvalue_cast_eq (int_const 0) (wrap64 (a := 0) (by decide)))
    (holds64 (by decide))
  have v1b := T5 1 _ _ _ (by omega) v1a
  -- `live 3`; `size == 0` into it; returned.
  let fr5 := fr4.next
  obtain ⟨m6, st6, F6, s3, e6, T6, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := fr5) (x := 3)
    (b0 := m.next + 3) F5 rfl (by simp [fr5, fr4, fr3, fr1, fr, emptyFn_2]) rfl
  let fr6 : Frame := { fr5 with locals := fr5.locals.set 3 m5.next }.next
  have v1c := T6 1 _ _ _ (by decide) (by omega) (by omega) v1b
  have v2a := T6 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m7, st7, F7, v3, e7, -, -⟩ := assign_step (P := P) (o := orc) (k := k2) (fr := fr6)
    (v := .int (if s.size = 0 then 1 else 0)) F6 s3 (by omega) rfl
    (rvalue_binop' v1c.int v2a.int (TbcHeap.Lowered.VecInt.eq_eval (by omega) (by decide)))
    (by split <;> rfl)
  obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k2) (fr := fr6.next) F7 v3 rfl
  have R : Reach P orc (emptyFn_2.call m [.ptr pb off 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3) |>.trans (Reach.one st4)
      |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans (Reach.one st7) |>.trans (Reach.one stR)
  exact R.done (r := .ret (some (.int (if s.size = 0 then 1 else 0)))) ⟨rfl, rfl⟩ ⟨rfl, U⟩

/-! ## `data()` -/

set_option maxHeartbeats 3200000 in
theorem data_correct (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_ad : P.find dataFn_4.name = some dataFn_4) (spec_ad : ∀ a, Triple P dataFn_4 (ArrDataPre a) (ArrDataPost a))
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ pb off s t, Triple P dataFn_2 (StrPre pb off s t []) (DataPost pb off s t) := by
  intro pb off s t
  refine reads_of (Q := fun m v => DataOf m pb off s v) ?_ fun _ _ _ _ q r => ⟨q, r⟩
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  have plt := h.lt fresh
  have acc : dataFn_2.accepts [.ptr pb off 0] = true := by simp [Func.accepts, dataFn_2, MemTy.admits]
  let mE := (m.allocLocals dataFn_2.locals [.ptr pb off 0]).1
  let fr := entry dataFn_2 m
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 1`, `live 2`; `onHeap()` into the second.
  obtain ⟨m1, st1, F1, s1, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 1)
    (b0 := m.next + 1) F0 rfl (by simp [fr, dataFn_2]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 1 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr pb off 0) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  obtain ⟨m2, st2, F2, s2, e2, T2, TS2⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr1) (x := 2)
    (b0 := m.next + 2) F1 rfl (by simp [fr1, fr, dataFn_2]) rfl
  let fr2 : Frame := { fr1 with locals := fr1.locals.set 2 m1.next }.next
  have v0b := T2 0 _ _ _ (by decide) (by omega) (by omega) v0a
  have s1a := TS2 1 _ _ (by decide) (by omega) (by omega) s1
  obtain ⟨w, m3, k3, rfl, u3, R3⟩ := call_u (o := orc) (k := k) (fr := fr2)
    (onHeap_core P found_tag found_ai spec_ai pb off s t) rfl
    (operands_cons v0b.operand operands_nil) found_oh ⟨F2.inv.fresh, rfl, F2.str h fresh⟩
  obtain ⟨m4, st4, F4, v2, e4, TV4, TS4⟩ := resume_step (P := P) (o := orc) (k := k3) (fr := fr2)
    (v := .int (if s.heap then 1 else 0)) F2 u3 s2 (by omega) (by omega) rfl (by cases s.heap <;> rfl)
  have v0c := TV4 0 _ _ _ (by omega) (by omega) v0b
  have s1b := TS4 1 _ _ (by omega) (by omega) s1a
  have stB := branch_step (P := P) (o := orc) (k := k3) v2 rfl
  have S4 := F4.str h fresh
  cases hh : s.heap
  · -- inline: the array's `data()`.
    rw [hh] at stB
    let frI := fr2.next.jump 2
    obtain ⟨m5, st5, F5, s3, e5, T5, TS5⟩ := live_step (P := P) (o := orc) (k := k3) (fr := frI) (x := 3)
      (b0 := m.next + 3) F4 rfl (by simp [frI, fr2, fr1, fr, dataFn_2]) rfl
    let frI1 : Frame := { frI with locals := frI.locals.set 3 m4.next }.next
    have v0d := T5 0 _ _ _ (by decide) (by omega) (by omega) (v0c.jump 2)
    have s1c := TS5 1 _ _ (by decide) (by omega) (by omega) (s1b.jump 2)
    have S5 := F5.str h fresh
    obtain ⟨m6, st6, F6, v3, e6, -, TS6⟩ := assign_step (P := P) (o := orc) (k := k3) (fr := frI1)
      (v := .ptr pb (off + 8) 0) F5 s3 (by omega) rfl
      (rvalue_offset v0d.loc v0d.own v0d.read (offset_in 8 S5.own.1 (by have := S5.fits; omega))) rfl
    have s1d := TS6 1 _ _ (by omega) s1c
    let frI2 := frI1.next
    obtain ⟨m7, st7, F7, s4, e7, T7, TS7⟩ := live_step (P := P) (o := orc) (k := k3) (fr := frI2) (x := 4)
      (b0 := m.next + 4) F6 rfl (by simp [frI2, frI1, frI, fr2, fr1, fr, dataFn_2]) rfl
    let frI3 : Frame := { frI2 with locals := frI2.locals.set 4 m6.next }.next
    have v3a := T7 3 _ _ _ (by decide) (by omega) (by omega) v3
    have s1e := TS7 1 _ _ (by decide) (by omega) (by omega) s1d
    have S7 := F7.str h fresh
    have ad : Triple P dataFn_4 (ArrDataPre (.ptr pb (off + 8) 0)) (UPost fun _ v => v = .ptr pb (off + 8) 0) :=
      tmono (spec_ad _) fun _ _ r _ _ q => by
        cases r with
        | ret rv =>
          cases rv with
          | none => exact q.elim
          | some v => exact q
        | trap => exact q.elim
        | unwind _ => exact q.elim
    obtain ⟨w, m8, k8, rfl, u8, R8⟩ := call_u (o := orc) (k := k3) (fr := frI3) ad rfl
      (operands_cons v3a.operand operands_nil) found_ad
      ⟨F7.inv.fresh, rfl, pb, off + 8, 0, rfl, S7.own.1, by have := S7.fits; omega⟩
    obtain ⟨m9, st9, F9, v4, e9, -, TS9⟩ := resume_step (P := P) (o := orc) (k := k8) (fr := frI3)
      (v := .ptr pb (off + 8) 0) F7 u8 s4 (by omega) (by omega) rfl rfl
    have s1f := TS9 1 _ _ (by omega) (by omega) s1e
    obtain ⟨m10, st10, F10, v1, e10, -, -⟩ := assign_step (P := P) (o := orc) (k := k8) (fr := frI3.next)
      (v := .ptr pb (off + 8) 0) F9 s1f (by omega) rfl v4.operand rfl
    have stG := step_goto' (P := P) (o := orc) (k := k8) (m := m10) (more := []) (fr := frI3.next.next) (l := 3) rfl
    obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k8) (fr := frI3.next.next.jump 3) F10 (v1.jump 3) rfl
    have R : Reach P orc (dataFn_2.call m [.ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans R3 |>.trans (Reach.one st4)
        |>.trans (Reach.one stB) |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans (Reach.one st7)
        |>.trans R8 |>.trans (Reach.one st9) |>.trans (Reach.one st10) |>.trans (Reach.one stG)
        |>.trans (Reach.one stR)
    exact R.done (r := .ret (some (.ptr pb (off + 8) 0))) ⟨rfl, rfl⟩ ⟨Or.inl ⟨hh, rfl⟩, U⟩
  · -- on the heap: `data` at `+8`.
    rw [hh] at stB
    obtain ⟨hb, r8⟩ : ∃ hb, Owns m pb off hb := by
      rcases h.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, -, r8, -⟩
      · rw [hh] at hs; cases hs
      · exact ⟨hb, r8⟩
    let frH := fr2.next.jump 1
    obtain ⟨m5, st5, F5, v1, e5, -, -⟩ := assign_step (P := P) (o := orc) (k := k3) (fr := frH)
      (v := .ptr hb 0 0) F4 (s1b.jump 1) (by omega) rfl
      (rvalue_use (op_at (v0c.jump 1) S4.own (by rw [F4.rd plt]; exact r8))) rfl
    have stG := step_goto' (P := P) (o := orc) (k := k3) (m := m5) (more := []) (fr := frH.next) (l := 3) rfl
    obtain ⟨stR, U⟩ := ret_step (P := P) (o := orc) (k := k3) (fr := frH.next.jump 3) F5 (v1.jump 3) rfl
    have R : Reach P orc (dataFn_2.call m [.ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans R3 |>.trans (Reach.one st4)
        |>.trans (Reach.one stB) |>.trans (Reach.one st5) |>.trans (Reach.one stG) |>.trans (Reach.one stR)
    exact R.done (r := .ret (some (.ptr hb 0 0))) ⟨rfl, rfl⟩ ⟨Or.inr ⟨hh, hb, r8, rfl⟩, U⟩

/-! ## Results through a slot -/

/-- A frame that changed nothing below `M.next`, whose last call wrote only the 16 bytes at the slot,
once it returns. -/
private theorem finish_write {M m m' : Mem} {fr : Frame} {rb ro : Nat} {rt : Tag} (F : Fr M m fr.locals)
    (W : Writes m m' (.ptr rb ro rt) 16) (rlt : rb < M.next) :
    Writes M (m'.release fr) (.ptr rb ro rt) 16 ∧
      ∀ o ty, (m'.release fr).read (.ptr rb o rt) ty = m'.read (.ptr rb o rt) ty := by
  have rel : ∀ b, b < M.next → (m'.release fr).blocks b = m'.blocks b := fun b lt => release_low F.inv.above lt
  exact ⟨⟨((Keeps.of_blocks F.low).trans (W.keeps.mono F.inv.next)).trans (Keeps.of_blocks rel),
    canWrite_of_block_eq (rel rb rlt) W.write, W.fresh.release fr,
    by rw [Mem.release_next]; exact Nat.le_trans F.inv.next W.next, (F.inv.conf.call W.keeps W.dead).release⟩,
    fun o ty => read_of_block_eq (rel rb rlt) o rt ty⟩

private theorem Fr.fits {M m : Mem} {l : List Nat} {rb ro : Nat} {rt : Tag} {n : Nat} (F : Fr M m l)
    (h : Fits M (.ptr rb ro rt) n) (rlt : rb < M.next) : Fits m (.ptr rb ro rt) n :=
  fun _ _ _ e => by cases e; rw [F.low rb rlt]; exact h _ _ _ rfl

/-! ## `storageOf(Heap&)` -/

set_option maxHeartbeats 1600000 in
theorem storageOf_correct (P : Program) (found_so : P.find spanOverFn_3.name = some spanOverFn_3)
    (spec_so : ∀ r p n, Triple P spanOverFn_3 (SpanCtorPre r p n) (SpanCtorPost r p n)) :
    ∀ r pb off hb cap, Triple P storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap) := by
  intro r pb off hb cap orc m vs k ⟨fresh, hvs, own, fit, hne, ow, r24, clt, hal, w, fits, dj⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have plt := own_lt own fresh
  have hlt : hb < m.next := Nat.lt_of_not_le fun le => by have := fresh hb le; rw [hal] at this; cases this
  have acc : storageOfFn.accepts [.ptr rb ro rt, .ptr pb (off + 8) 0] = true := by
    simp [Func.accepts, storageOfFn, MemTy.admits]
  let mE := (m.allocLocals storageOfFn.locals [.ptr rb ro rt, .ptr pb (off + 8) 0]).1
  let fr := entry storageOfFn m
  have nE : mE.next = m.next + 5 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr pb (off + 8) 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 2`; the capacity, its flag masked off, into it.
  obtain ⟨m1, st1, F1, s2, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 2)
    (b0 := m.next + 2) F0 rfl (by simp [fr, storageOfFn]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr rb ro rt) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have v1a : Val m1 fr1 1 (m.next + 1) .ptr (.ptr pb (off + 8) 0) := T1 1 _ _ _ (by decide) (by omega) (by omega) v1
  have own1 : m1.Own pb := Mem.Own.of_block_eq (F1.low pb plt) own
  obtain ⟨m2, st2, F2, v2, e2, TV2, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr1)
    (v := .int cap) F1 s2 (by omega) rfl
    (by rw [rvalue_bitop' (int_of_operand (op_at v1a own1 (by rw [show off + 8 + 16 = off + 24 by omega, F1.rd plt]; exact r24))) (int_const _)]
        exact congrArg (fun n => Res.ok (m1, Value.int n)) (and_cap clt))
    (holds64 (by omega))
  have v0b := TV2 0 _ _ _ (by omega) v0a
  have v1b := TV2 1 _ _ _ (by omega) v1a
  -- `live 3`; `1` into it.
  let fr2 := fr1.next
  obtain ⟨m3, st3, F3, s3, e3, T3, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr2) (x := 3)
    (b0 := m.next + 3) F2 rfl (by simp [fr2, fr1, fr, storageOfFn]) rfl
  let fr3 : Frame := { fr2 with locals := fr2.locals.set 3 m2.next }.next
  have v0c := T3 0 _ _ _ (by decide) (by omega) (by omega) v0b
  have v1c := T3 1 _ _ _ (by decide) (by omega) (by omega) v1b
  have v2a := T3 2 _ _ _ (by decide) (by omega) (by omega) v2
  obtain ⟨m4, st4, F4, v3, e4, TV4, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr3)
    (v := .int ((1 : Nat) : Int)) F3 s3 (by omega) rfl (rvalue_cast_eq (int_const 1) (wrap64 (a := 1) (by decide)))
    (holds64 (by decide))
  have v0d := TV4 0 _ _ _ (by omega) v0c
  have v1d := TV4 1 _ _ _ (by omega) v1c
  have v2b := TV4 2 _ _ _ (by omega) v2a
  -- `live 4`; `capacity + 1` into it.
  let fr4 := fr3.next
  obtain ⟨m5, st5, F5, s4, e5, T5, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr4) (x := 4)
    (b0 := m.next + 4) F4 rfl (by simp [fr4, fr3, fr2, fr1, fr, storageOfFn]) rfl
  let fr5 : Frame := { fr4 with locals := fr4.locals.set 4 m4.next }.next
  have v0e := T5 0 _ _ _ (by decide) (by omega) (by omega) v0d
  have v1e := T5 1 _ _ _ (by decide) (by omega) (by omega) v1d
  have v2c := T5 2 _ _ _ (by decide) (by omega) (by omega) v2b
  have v3a := T5 3 _ _ _ (by decide) (by omega) (by omega) v3
  obtain ⟨m6, st6, F6, v4, e6, TV6, -⟩ := assign_step (P := P) (o := orc) (k := k) (fr := fr5)
    (v := .int ((cap + 1 : Nat) : Int)) F5 s4 (by omega) rfl
    (rvalue_binop' v2c.int v3a.int (TbcHeap.Lowered.VecInt.add_eval (by omega) (by decide) (by omega)))
    (holds64 (by omega))
  have v0f := TV6 0 _ _ _ (by omega) v0e
  have v1f := TV6 1 _ _ _ (by omega) v1e
  -- `spanOver(data, capacity + 1)` into the result.
  have own6 : m6.Own pb := Mem.Own.of_block_eq (F6.low pb plt) own
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := { mem := m6, made := k, stack := [fr5.next], status := .running })
    (spec_so (.ptr rb ro rt) (.ptr hb 0 0) (cap + 1)) rfl rfl rfl
    (operands_cons v0f.operand (operands_cons (op_at v1f own6 (by rw [show off + 8 + 0 = off + 8 by omega, F6.rd plt]; exact ow))
      (operands_cons v4.next.operand operands_nil))) found_so
    ⟨F6.inv.fresh, rfl, canWrite_of_block_eq (F6.low rb rlt) w, F6.fits fits rlt, by omega,
      Or.inr ⟨hb, 0, 0, rfl, by rw [F6.low hb hlt]; exact hal⟩⟩
  cases r7 with
  | trap => exact hp7.elim
  | unwind _ => exact hp7.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp7.elim
  | none =>
  obtain ⟨rp, rn, W⟩ := hp7
  obtain ⟨k7, hs7⟩ := ha7.ret_ex
  have stR7 : P.step orc { mem := m7, made := k7, stack := [fr5.next], status := .ret none } =
      { mem := m7, made := k7, stack := [fr5.next.next], status := .running } := step_resume rfl
  have stR : P.step orc { mem := m7, made := k7, stack := [fr5.next.next], status := .running } =
      { mem := m7.release fr5.next.next, made := k7, stack := [], status := .ret none } := step_ret_none' rfl
  obtain ⟨Wf, rdf⟩ := finish_write (fr := fr5.next.next) F6 W rlt
  have R : Reach P orc (storageOfFn.call m [.ptr rb ro rt, .ptr pb (off + 8) 0] k) _ :=
    (Reach.one (by rw [enter_call k acc]; exact st1)).trans (Reach.one st2) |>.trans (Reach.one st3)
      |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6) |>.trans ⟨n7, hs7⟩
      |>.trans (Reach.one stR7) |>.trans (Reach.one stR)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨?_, ?_, Wf⟩
  · rw [rdf]; exact rp
  · rw [Mem.read_shift, rdf]; exact rn

/-! ## `view()` -/

set_option maxHeartbeats 3200000 in
theorem view_correct (P : Program) (found_oh : P.find onHeapFn.name = some onHeapFn)
    (found_vc : P.find basic_string_viewFn.name = some basic_string_viewFn)
    (spec_vc : ∀ r p n, Triple P basic_string_viewFn (ViewCtorPre r p n) (ViewCtorPost r p n))
    (found_ad : P.find dataFn_4.name = some dataFn_4) (spec_ad : ∀ a, Triple P dataFn_4 (ArrDataPre a) (ArrDataPost a))
    (found_tag : P.find tagFn.name = some tagFn) (found_ai : P.find operator__Fn_5.name = some operator__Fn_5)
    (spec_ai : ∀ b o tg i, Triple P operator__Fn_5 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i)) :
    ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t) := by
  intro r pb off s t orc m vs k ⟨fresh, hvs, h, w, fits, dj, djh⟩
  subst hvs
  obtain ⟨rb, ro, rt, rfl⟩ := w.canRead.ptr
  have rlt : rb < m.next := fresh.lt_of_canRead w.canRead
  have plt := h.lt fresh
  obtain ⟨-, -, -, tlt⟩ := h.tag_read
  obtain ⟨e, le, clt, inl⟩ := h.bounds
  have ap : Apart (.ptr rb ro rt) pb := fun _ _ _ e => by cases e; exact (dj _ _ _ _ _ _ rfl rfl).symm
  have aph : ∀ hb, Owns m pb off hb → Apart (.ptr rb ro rt) hb :=
    fun hb ow _ _ _ e => by cases e; exact (djh hb ow _ _ _ _ _ _ rfl rfl).symm
  have acc : viewFn_2.accepts [.ptr rb ro rt, .ptr pb off 0] = true := by simp [Func.accepts, viewFn_2, MemTy.admits]
  let mE := (m.allocLocals viewFn_2.locals [.ptr rb ro rt, .ptr pb off 0]).1
  let fr := entry viewFn_2 m
  have nE : mE.next = m.next + 7 := by rw [enter_next]; rfl
  have v0 : Val mE fr 0 (m.next + 0) .ptr (.ptr rb ro rt) := enter_param rfl rfl
  have v1 : Val mE fr 1 (m.next + 1) .ptr (.ptr pb off 0) := enter_param rfl rfl
  have F0 : Fr m mE fr.locals := Fr.enter fresh
  -- `live 2`; `onHeap()` into it.
  obtain ⟨m1, st1, F1, s2, e1, T1, -⟩ := live_step (P := P) (o := orc) (k := k) (fr := fr) (x := 2)
    (b0 := m.next + 2) F0 rfl (by simp [fr, viewFn_2]) rfl
  let fr1 : Frame := { fr with locals := fr.locals.set 2 mE.next }.next
  have v0a : Val m1 fr1 0 (m.next + 0) .ptr (.ptr rb ro rt) := T1 0 _ _ _ (by decide) (by omega) (by omega) v0
  have v1a : Val m1 fr1 1 (m.next + 1) .ptr (.ptr pb off 0) := T1 1 _ _ _ (by decide) (by omega) (by omega) v1
  obtain ⟨w, m2, k2, rfl, u2, R2⟩ := call_u (o := orc) (k := k) (fr := fr1)
    (onHeap_core P found_tag found_ai spec_ai pb off s t) rfl
    (operands_cons v1a.operand operands_nil) found_oh ⟨F1.inv.fresh, rfl, F1.str h fresh⟩
  obtain ⟨m3, st3, F3, v2, e3, TV3, -⟩ := resume_step (P := P) (o := orc) (k := k2) (fr := fr1)
    (v := .int (if s.heap then 1 else 0)) F1 u2 s2 (by omega) (by omega) rfl (by cases s.heap <;> rfl)
  have v0b := TV3 0 _ _ _ (by omega) (by omega) v0a
  have v1b := TV3 1 _ _ _ (by omega) (by omega) v1a
  have stB := branch_step (P := P) (o := orc) (k := k2) v2 rfl
  have S3 := F3.str h fresh
  -- The end: the `string_view` constructor's call, its return, the frame's.
  have finish : ∀ {mC : Mem} {kC : Nat} {frC : Frame} {p : Value} (FC : Fr m mC frC.locals) (DP : DataOf m pb off s p)
      (hsC : frC.stmt? = some (.call none basic_string_viewFn.name
        [.copy (.var 0), .copy (.var 4), .copy (.var 6)]) ∨
        frC.stmt? = some (.call none basic_string_viewFn.name
        [.copy (.var 0), .copy (.«at» 1 8 .ptr), .copy (.«at» 1 16 (.int ⟨64, false⟩))]))
      (htC : frC.next.term? = some (.ret none))
      (ev : ∀ args : List Operand, frC.stmt? = some (.call none basic_string_viewFn.name args) →
        mC.operands frC args = .ok (mC, [.ptr rb ro rt, p, .int s.size]))
      (adp : MemTy.ptr.admits p = true),
      ∃ n r, (P.run orc n { mem := mC, made := kC, stack := [frC], status := .running }).Ends r ∧
        ViewOfPost (.ptr rb ro rt) pb off s t m [.ptr rb ro rt, .ptr pb off 0] r
          (P.run orc n { mem := mC, made := kC, stack := [frC], status := .running }).mem := by
    intro mC kC frC p FC DP hsC htC ev adp
    obtain ⟨args, hs⟩ : ∃ args, frC.stmt? = some (.call none basic_string_viewFn.name args) := by
      rcases hsC with hs | hs <;> exact ⟨_, hs⟩
    obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := orc) (s := { mem := mC, made := kC, stack := [frC], status := .running })
      (spec_vc (.ptr rb ro rt) p s.size) rfl rfl hs (ev args hs) found_vc
      ⟨FC.inv.fresh, rfl, canWrite_of_block_eq (FC.low rb rlt) w, FC.fits fits rlt, adp,
        by simp [ptrdiffMax]; omega⟩
    cases r7 with
    | trap => exact hp7.elim
    | unwind _ => exact hp7.elim
    | ret rv =>
    cases rv with
    | some _ => exact hp7.elim
    | none =>
    obtain ⟨rp, rn, W⟩ := hp7
    obtain ⟨k7, hs7⟩ := ha7.ret_ex
    have stR7 : P.step orc { mem := m7, made := k7, stack := [frC], status := .ret none } =
        { mem := m7, made := k7, stack := [frC.next], status := .running } := step_resume hs
    have stR : P.step orc { mem := m7, made := k7, stack := [frC.next], status := .running } =
        { mem := m7.release frC.next, made := k7, stack := [], status := .ret none } := step_ret_none' htC
    obtain ⟨Wf, rdf⟩ := finish_write (fr := frC.next) FC W rlt
    have R : Reach P orc { mem := mC, made := kC, stack := [frC], status := .running } _ :=
      Reach.trans (P := P) (o := orc) ⟨n7, hs7⟩ (Reach.one stR7) |>.trans (Reach.one stR)
    refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨p, DP, by rw [rdf]; exact rp, by rw [Mem.read_shift, rdf]; exact rn,
      h.of_keeps fresh Wf.keeps ap aph, Wf⟩
  cases hh : s.heap
  · -- inline: the array's `data()` and `23 - tag()`.
    rw [hh] at stB
    let frI := fr1.next.jump 2
    obtain ⟨m4, st4, F4, s3, e4, T4, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := frI) (x := 3)
      (b0 := m.next + 3) F3 rfl (by simp [frI, fr1, fr, viewFn_2]) rfl
    let frI1 : Frame := { frI with locals := frI.locals.set 3 m3.next }.next
    have v0c := T4 0 _ _ _ (by decide) (by omega) (by omega) (v0b.jump 2)
    have v1c := T4 1 _ _ _ (by decide) (by omega) (by omega) (v1b.jump 2)
    have S4 := F4.str h fresh
    obtain ⟨m5, st5, F5, v3, e5, TV5, -⟩ := assign_step (P := P) (o := orc) (k := k2) (fr := frI1)
      (v := .ptr pb (off + 8) 0) F4 s3 (by omega) rfl
      (rvalue_offset v1c.loc v1c.own v1c.read (offset_in 8 S4.own.1 (by have := S4.fits; omega))) rfl
    have v0d := TV5 0 _ _ _ (by omega) v0c
    have v1d := TV5 1 _ _ _ (by omega) v1c
    let frI2 := frI1.next
    obtain ⟨m6, st6, F6, s4, e6, T6, -⟩ := live_step (P := P) (o := orc) (k := k2) (fr := frI2) (x := 4)
      (b0 := m.next + 4) F5 rfl (by simp [frI2, frI1, frI, fr1, fr, viewFn_2]) rfl
    let frI3 : Frame := { frI2 with locals := frI2.locals.set 4 m5.next }.next
    have v0e := T6 0 _ _ _ (by decide) (by omega) (by omega) v0d
    have v1e := T6 1 _ _ _ (by decide) (by omega) (by omega) v1d
    have v3a := T6 3 _ _ _ (by decide) (by omega) (by omega) v3
    have S6 := F6.str h fresh
    have ad : Triple P dataFn_4 (ArrDataPre (.ptr pb (off + 8) 0)) (UPost fun _ v => v = .ptr pb (off + 8) 0) :=
      tmono (spec_ad _) fun _ _ r _ _ q => by
        cases r with
        | ret rv =>
          cases rv with
          | none => exact q.elim
          | some v => exact q
        | trap => exact q.elim
        | unwind _ => exact q.elim
    obtain ⟨w, m7, k7, rfl, u7, R7⟩ := call_u (o := orc) (k := k2) (fr := frI3) ad rfl
      (operands_cons v3a.operand operands_nil) found_ad
      ⟨F6.inv.fresh, rfl, pb, off + 8, 0, rfl, S6.own.1, by have := S6.fits; omega⟩
    obtain ⟨m8, st8, F8, v4, e8, TV8, -⟩ := resume_step (P := P) (o := orc) (k := k7) (fr := frI3)
      (v := .ptr pb (off + 8) 0) F6 u7 s4 (by omega) (by omega) rfl rfl
    have v0f := TV8 0 _ _ _ (by omega) (by omega) v0e
    have v1f := TV8 1 _ _ _ (by omega) (by omega) v1e
    let frI4 := frI3.next
    obtain ⟨m9, st9, F9, s5, e9, T9, -⟩ := live_step (P := P) (o := orc) (k := k7) (fr := frI4) (x := 5)
      (b0 := m.next + 5) F8 rfl (by simp [frI4, frI3, frI2, frI1, frI, fr1, fr, viewFn_2]) rfl
    let frI5 : Frame := { frI4 with locals := frI4.locals.set 5 m8.next }.next
    have v0g := T9 0 _ _ _ (by decide) (by omega) (by omega) v0f
    have v1g := T9 1 _ _ _ (by decide) (by omega) (by omega) v1f
    have v4a := T9 4 _ _ _ (by decide) (by omega) (by omega) v4
    obtain ⟨w, m10, k10, rfl, u10, R10⟩ := call_u (o := orc) (k := k7) (fr := frI5)
      (tag_core P found_ai spec_ai pb off s t) rfl
      (operands_cons v1g.operand operands_nil) found_tag ⟨F9.inv.fresh, rfl, F9.str h fresh⟩
    obtain ⟨m11, st11, F11, v5, e11, TV11, -⟩ := resume_step (P := P) (o := orc) (k := k10) (fr := frI5)
      (v := .int (tagOf s)) F9 u10 s5 (by omega) (by omega) rfl (holds64 (by omega))
    have v0h := TV11 0 _ _ _ (by omega) (by omega) v0g
    have v4b := TV11 4 _ _ _ (by omega) (by omega) v4a
    let frI6 := frI5.next
    obtain ⟨m12, st12, F12, s6, e12, T12, -⟩ := live_step (P := P) (o := orc) (k := k10) (fr := frI6) (x := 6)
      (b0 := m.next + 6) F11 rfl (by simp [frI6, frI5, frI4, frI3, frI2, frI1, frI, fr1, fr, viewFn_2]) rfl
    let frI7 : Frame := { frI6 with locals := frI6.locals.set 6 m11.next }.next
    have v0i := T12 0 _ _ _ (by decide) (by omega) (by omega) v0h
    have v4c := T12 4 _ _ _ (by decide) (by omega) (by omega) v4b
    have v5a := T12 5 _ _ _ (by decide) (by omega) (by omega) v5
    have sle := inl hh
    have tg : tagOf s = 23 - s.size := by simp [tagOf, hh]
    obtain ⟨m13, st13, F13, v6, e13, TV13, -⟩ := assign_step (P := P) (o := orc) (k := k10) (fr := frI7)
      (v := .int s.size) F12 s6 (by omega) rfl
      (by rw [rvalue_binop' (int_const 23) v5a.int (TbcHeap.Lowered.VecInt.sub_eval (a := 23) (b := tagOf s)
            (by omega) (by omega)), show 23 - tagOf s = s.size by omega])
      (holds64 (by omega))
    have v0j := TV13 0 _ _ _ (by omega) v0i
    have v4d := TV13 4 _ _ _ (by omega) v4c
    obtain ⟨n, r, he, hp⟩ := finish (kC := k10) (frC := frI7.next) F13 (Or.inl ⟨hh, rfl⟩) (Or.inl rfl) rfl
      (fun args hs => by
        cases (show some (Stmt.call none basic_string_viewFn.name args) = _ from hs.symm.trans rfl)
        exact operands_cons v0j.operand (operands_cons v4d.operand (operands_cons v6.operand operands_nil))) rfl
    have R : Reach P orc (viewFn_2.call m [.ptr rb ro rt, .ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3)
        |>.trans (Reach.one stB) |>.trans (Reach.one st4) |>.trans (Reach.one st5) |>.trans (Reach.one st6)
        |>.trans R7 |>.trans (Reach.one st8) |>.trans (Reach.one st9) |>.trans R10 |>.trans (Reach.one st11)
        |>.trans (Reach.one st12) |>.trans (Reach.one st13)
    obtain ⟨a, ha⟩ := R
    exact ⟨a + n, r, by rw [run_add, ha]; exact he, by rw [run_add, ha]; exact hp⟩
  · -- on the heap: `data` and `size`.
    rw [hh] at stB
    obtain ⟨hb, r8, r16⟩ : ∃ hb, Owns m pb off hb ∧ m.read (.ptr pb (off + 16) 0) u64 = some (.int s.size) := by
      rcases h.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, -, r8, r16, -⟩
      · rw [hh] at hs; cases hs
      · rw [e]; exact ⟨hb, r8, r16⟩
    let frH := fr1.next.jump 1
    obtain ⟨n, r, he, hp⟩ := finish (kC := k2) (frC := frH) F3 (Or.inr ⟨hh, hb, r8, rfl⟩) (Or.inr rfl) rfl
      (fun args hs => by
        cases (show some (Stmt.call none basic_string_viewFn.name args) = _ from hs.symm.trans rfl)
        exact operands_cons (v0b.jump 1).operand (operands_cons (op_at (v1b.jump 1) S3.own (by rw [F3.rd plt]; exact r8))
          (operands_cons (op_at (v1b.jump 1) S3.own (by rw [F3.rd plt]; exact r16)) operands_nil))) rfl
    have R : Reach P orc (viewFn_2.call m [.ptr rb ro rt, .ptr pb off 0] k) _ :=
      (Reach.one (by rw [enter_call k acc]; exact st1)).trans R2 |>.trans (Reach.one st3) |>.trans (Reach.one stB)
    obtain ⟨a, ha⟩ := R
    exact ⟨a + n, r, by rw [run_add, ha]; exact he, by rw [run_add, ha]; exact hp⟩

end TbcHeap.Lowered.StringInt
