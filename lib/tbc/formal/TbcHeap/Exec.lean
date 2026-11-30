import TbcHeap.Run

/-!
# A frame's locals, a call's frame, and `memcpy`

What the proofs about `ds::Vec<int>` (`TbcHeap/VecInt.lean`) use beyond `TbcHeap/Steps.lean` and
`TbcHeap/Run.lean`, each stated through the memory lemmas, never the definitions of a block's bytes:

- `Slot` and `Val`: a scalar local of the running frame, alive, reached only through its root, of its
  type's width, and the value it reads; what `live`, a store into it, a block that did not change and
  a call's `Keeps` leave of them.
- `Loads`: what a call that only loads leaves of the memory it started from.
- `KeepsOut`: `Keeps` for several objects and blocks a call owns, whose state its postcondition gives.
- `memcpy_ok`: `memcpy` between two blocks copies the bytes of its range, so that what the destination
  reads inside it is what the source read, and changes nothing else but permissions.
-/

namespace TbcHeap

open TbcCore (Res Tag)

/-! ## Locals -/

/-- Local `x` of `fr` is block `b`, of type `ty`, alive in `m` and reached only through its root, of the
type's width. -/
structure Slot (m : Mem) (fr : Frame) (x : Local) (b : Nat) (ty : MemTy) : Prop where
  loc : fr.At x b ty
  own : m.Own b
  size : (m.blocks b).size = ty.width

/-- ... and reads `v`. -/
structure Val (m : Mem) (fr : Frame) (x : Local) (b : Nat) (ty : MemTy) (v : Value) : Prop extends
    Slot m fr x b ty where
  read : m.read (.ptr b 0 0) ty = some v

section Locals

variable {m m' : Mem} {fr fr' : Frame} {x : Local} {b : Nat} {ty : MemTy} {v : Value}

theorem Val.operand (h : Val m fr x b ty v) : m.operand fr (.copy (.var x)) = .ok (m, v) :=
  operand_var h.loc h.own h.read

theorem Val.int {n : Int} (h : Val m fr x b ty (.int n)) : m.int fr (.copy (.var x)) = .ok (m, n) :=
  int_var h.loc h.own h.read

/-- A frame with the same locals and function, as `next` and `jump` give. -/
theorem Slot.retarget (h : Slot m fr x b ty) (e1 : fr'.locals = fr.locals) (e2 : fr'.func = fr.func) :
    Slot m fr' x b ty :=
  ⟨⟨by rw [e1]; exact h.loc.1, by rw [e2]; exact h.loc.2⟩, h.own, h.size⟩

theorem Val.retarget (h : Val m fr x b ty v) (e1 : fr'.locals = fr.locals) (e2 : fr'.func = fr.func) :
    Val m fr' x b ty v :=
  ⟨h.toSlot.retarget e1 e2, h.read⟩

theorem Val.next (h : Val m fr x b ty v) : Val m fr.next x b ty v := h.retarget rfl rfl

theorem Val.jump (h : Val m fr x b ty v) (l : Label) : Val m (fr.jump l) x b ty v := h.retarget rfl rfl

theorem Slot.of_block_eq (h : Slot m fr x b ty) (e : m'.blocks b = m.blocks b) : Slot m' fr x b ty :=
  ⟨h.loc, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩

theorem Val.of_block_eq (h : Val m fr x b ty v) (e : m'.blocks b = m.blocks b) : Val m' fr x b ty v :=
  ⟨h.toSlot.of_block_eq e, by rw [read_of_block_eq e]; exact h.read⟩

/-- A call whose `Keeps` is about an object of another block keeps a local below its frame. -/
theorem Val.of_keeps {N : Nat} {p : Value} {n : Nat} (h : Val m fr x b ty v) (k : Keeps N m m' p n)
    (lt : b < N) (ap : Apart p b) : Val m' fr x b ty v := by
  refine ⟨⟨h.loc, k.own b lt h.own, ?_⟩, ?_⟩
  · have r := k.root b _ lt h.own.root
    exact r.2.1.trans h.size
  · rw [k.read b 0 0 ty lt fun pb poff pt e => Or.inl (ap pb poff pt e)]
    exact h.read

theorem Slot.of_keeps {N : Nat} {p : Value} {n : Nat} (h : Slot m fr x b ty) (k : Keeps N m m' p n) (lt : b < N) :
    Slot m' fr x b ty :=
  ⟨h.loc, k.own b lt h.own, (k.root b _ lt h.own.root).2.1.trans h.size⟩

/-- A store into the local writes it, and no other block. -/
theorem Slot.store (h : Slot m fr x b ty) (adm : ty.admits v = true) :
    ∃ m', m.write fr (.var x) v = .ok m' ∧ Val m' fr x b ty v ∧ (∀ b', b' ≠ b → m'.blocks b' = m.blocks b') ∧
      m'.next = m.next ∧ (m.Fresh → m'.Fresh) ∧ ∀ b', (m'.blocks b').alive = (m.blocks b').alive := by
  obtain ⟨m', hs, own', rd, sz, nx, oth⟩ := store_own (off := 0) h.own (by rw [h.size]; simp) adm
  refine ⟨m', write_var h.loc hs, ⟨⟨h.loc, own', by rw [sz]; exact h.size⟩, rd⟩, oth, nx, fun f => f.store hs,
    alive_store hs⟩

/-- `live x` of a local `x` whose block was `b0`: a fresh block at `m.next`, reached only through its
root; every block but `b0` and `m.next` as it was. -/
theorem live_slot (h0 : fr.locals[x]? = some b) (ht : fr.func.locals[x]? = some (.val ty)) :
    Slot ((m.endBlock b).alloc (Blk.fresh .«local» ty.width)) ({ fr with locals := fr.locals.set x m.next }.next) x
      m.next ty := by
  have lt : x < fr.locals.length := by
    rcases Nat.lt_or_ge x fr.locals.length with lt | ge
    · exact lt
    · rw [List.getElem?_eq_none ge] at h0; cases h0
  exact ⟨⟨List.getElem?_set_self lt, ht⟩, Mem.own_alloc_fresh _ _ _, size_fresh _ _ _⟩

/-- Another local keeps its block across `live x`. -/
theorem Val.live (h : Val m fr x b ty v) {y : Local} {b0 : Nat} (ne : x ≠ y) (nb : b ≠ b0) (nn : b ≠ m.next) :
    Val ((m.endBlock b0).alloc (Blk.fresh .«local» w)) ({ fr with locals := fr.locals.set y m.next }.next) x b ty v := by
  have e : ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks b = m.blocks b := by
    rw [Mem.alloc_other _ _ (by simpa using nn), Mem.endBlock_other _ nb]
  refine ⟨⟨⟨?_, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩, by rw [read_of_block_eq e]; exact h.read⟩
  show (fr.locals.set y m.next)[x]? = some b
  rw [List.getElem?_set_ne (Ne.symm ne)]
  exact h.loc.1

/-- Another live local keeps its block across `live y`. -/
theorem Slot.live (h : Slot m fr x b ty) {y : Local} {b0 : Nat} (ne : x ≠ y) (nb : b ≠ b0) (nn : b ≠ m.next) :
    Slot ((m.endBlock b0).alloc (Blk.fresh .«local» w)) ({ fr with locals := fr.locals.set y m.next }.next) x b ty := by
  have e : ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks b = m.blocks b := by
    rw [Mem.alloc_other _ _ (by simpa using nn), Mem.endBlock_other _ nb]
  refine ⟨⟨?_, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩
  show (fr.locals.set y m.next)[x]? = some b
  rw [List.getElem?_set_ne (Ne.symm ne)]
  exact h.loc.1

theorem Slot.next (h : Slot m fr x b ty) : Slot m fr.next x b ty := h.retarget rfl rfl

theorem Slot.jump (h : Slot m fr x b ty) (l : Label) : Slot m (fr.jump l) x b ty := h.retarget rfl rfl

/-- The step of `live x`. -/
theorem step_live {P : Program} {o : Oracle} {k : Nat} {more : List Frame} (hs : fr.stmt? = some (.live x))
    (h0 : fr.locals[x]? = some b) (ht : fr.func.locals[x]? = some (.val ty)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := (m.endBlock b).alloc (Blk.fresh .«local» ty.width), made := k,
        stack := { fr with locals := fr.locals.set x m.next }.next :: more, status := .running } :=
  step_stmt hs (by simp) (exec_live h0 ht)

end Locals

/-! ## Entry and return -/

section Entry

variable {f : Func} {m : Mem} {vs : List Value}

/-- The frame a call of `f` enters, its locals the blocks from `m.next` on. -/
def entry (f : Func) (m : Mem) : Frame := { func := f, locals := List.range' m.next f.locals.length }

theorem enter_call (k : Nat) (h : f.accepts vs = true) :
    f.call m vs k = { mem := (m.allocLocals f.locals vs).1, made := k, stack := [entry f m], status := .running } :=
  call_of_accepts k h

/-- Parameter `i` holds its argument. -/
theorem enter_param {i : Nat} {ty : MemTy} {v : Value} (hl : f.locals[i]? = some (.val ty)) (hv : vs[i]? = some v)
    (adm : ty.admits v = true := by first | (simp [MemTy.admits, TbcCore.IntTy.holds] <;> omega) | assumption) :
    Val (m.allocLocals f.locals vs).1 (entry f m) i (m.next + i) ty v := by
  have lt : i < f.locals.length := by
    rcases Nat.lt_or_ge i f.locals.length with lt | ge
    · exact lt
    · rw [List.getElem?_eq_none ge] at hl; cases hl
  have e := allocLocals_at m f.locals vs i _ hl
  rw [hv] at e
  obtain ⟨own, sz, rd⟩ := param_block _ ty v _ e adm
  exact ⟨⟨⟨by simp [entry, lt], hl⟩, own, sz⟩, rd⟩

theorem enter_next : (m.allocLocals f.locals vs).1.next = m.next + f.locals.length := allocLocals_next _ _ _

theorem enter_low {b : Nat} (lt : b < m.next) : (m.allocLocals f.locals vs).1.blocks b = m.blocks b :=
  allocLocals_other _ _ _ b (Or.inl lt)

theorem enter_fresh (fresh : m.Fresh) : (m.allocLocals f.locals vs).1.Fresh := fresh.allocLocals _ _

theorem enter_confined (fresh : m.Fresh) : Confined m.next (m.allocLocals f.locals vs).1 (entry f m).locals :=
  Confined.of_fresh (fresh.allocLocals _ _) fun b le lt => by
    rw [enter_next] at lt; simp only [entry, List.mem_range'_1]; omega

theorem enter_above : ∀ b ∈ (entry f m).locals, m.next ≤ b := fun b h => by
  simp only [entry, List.mem_range'_1] at h; omega

end Entry

/-- The blocks of a frame's locals from `N` on stay so when `live` gives one the next block. -/
theorem above_set {N x : Nat} {l : List Nat} (h : ∀ b ∈ l, N ≤ b) {n : Nat} (le : N ≤ n) : ∀ b ∈ l.set x n, N ≤ b :=
  fun b hb => by
    rcases List.mem_or_eq_of_mem_set hb with h' | h'
    · exact h b h'
    · omega

/-- What a return leaves below the frame's locals. -/
theorem release_low {N : Nat} {m : Mem} {fr : Frame} (h : ∀ b ∈ fr.locals, N ≤ b) {b : Nat} (lt : b < N) :
    (m.release fr).blocks b = m.blocks b :=
  Mem.release_other _ _ fun hb => by have := h b hb; omega

/-! ## Terminators, by what the frame is at -/

/-- The terminator a frame is at, once past its block's statements. -/
def Frame.term? (fr : Frame) : Option Terminator :=
  (fr.func.blocks[fr.block]?).bind fun blk => if (blk.stmts[fr.index]?).isNone then some blk.term else none

section Terms

variable {P : Program} {o : Oracle} {m m' : Mem} {k : Nat} {fr : Frame} {more : List Frame}

theorem Frame.term?_block {t : Terminator} (h : fr.term? = some t) :
    ∃ blk, fr.func.blocks[fr.block]? = some blk ∧ blk.stmts[fr.index]? = none ∧ blk.term = t := by
  unfold Frame.term? at h
  cases hb : fr.func.blocks[fr.block]? with
  | none => simp [hb] at h
  | some blk =>
    simp only [hb, Option.bind_some] at h
    split at h
    · rename_i hn
      cases h
      exact ⟨blk, rfl, Option.isNone_iff_eq_none.mp hn, rfl⟩
    · cases h

theorem step_branch' {c : Operand} {yes no : Label} {n : Int} (ht : fr.term? = some (.branch c yes no))
    (h : m.int fr c = .ok (m', n)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m', made := k, stack := fr.jump (if n = 0 then no else yes) :: more, status := .running } := by
  obtain ⟨blk, hb, hi, e⟩ := Frame.term?_block ht
  exact step_branch hb hi e h

theorem step_goto' {l : Label} (ht : fr.term? = some (.goto l)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m, made := k, stack := fr.jump l :: more, status := .running } := by
  obtain ⟨blk, hb, hi, e⟩ := Frame.term?_block ht
  exact step_goto hb hi e

theorem step_ret' {op : Operand} {v : Value} (ht : fr.term? = some (.ret (some op))) (h : m.operand fr op = .ok (m', v)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m'.release fr, made := k, stack := more, status := .ret (some v) } := by
  obtain ⟨blk, hb, hi, e⟩ := Frame.term?_block ht
  exact step_ret hb hi e h

theorem step_ret_none' (ht : fr.term? = some (.ret none)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m.release fr, made := k, stack := more, status := .ret none } := by
  obtain ⟨blk, hb, hi, e⟩ := Frame.term?_block ht
  exact step_ret_none hb hi e

theorem step_trap' {r : String} (ht : fr.term? = some (.trap r)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m, made := k, stack := fr :: more, status := .trap } := by
  obtain ⟨blk, hb, hi, e⟩ := Frame.term?_block ht
  exact step_trap hb hi e

theorem step_throw' {e : String} (ht : fr.term? = some (.throw e)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m, made := k, stack := fr :: more, status := .unwind e } := by
  obtain ⟨blk, hb, hi, h⟩ := Frame.term?_block ht
  exact step_throw hb hi h

/-- The unwind label of the block a frame is at. -/
def Frame.unwind? (fr : Frame) : Option Label := (fr.func.blocks[fr.block]?).bind (·.unwind)

theorem step_unwind_out' {e : String} (hu : fr.unwind? = none) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .unwind e } =
      { mem := m.release fr, made := k, stack := more, status := .unwind e } := by
  simp only [Program.step, State.unwindInto]
  unfold Frame.unwind? at hu
  rw [hu]

theorem unwindInto_out {e : String} (hu : fr.unwind? = none) :
    State.unwindInto m k fr more e = { mem := m.release fr, made := k, stack := more, status := .unwind e } := by
  unfold State.unwindInto
  unfold Frame.unwind? at hu
  rw [hu]

theorem unwindInto_pad {e : String} {l : Label} (hu : fr.unwind? = some l) :
    State.unwindInto m k fr more e =
      { mem := m, made := k, stack := Frame.mk fr.func fr.locals l 0 (some e) :: more, status := .running } := by
  unfold State.unwindInto
  unfold Frame.unwind? at hu
  rw [hu]
  rfl

end Terms

/-! ## The state after a call -/

theorem State.After.ret_eq {s : State} {fr : Frame} {more : List Frame} {v : Option Value} {m : Mem}
    (h : s.After fr more (.ret v) m) : s = { mem := m, made := s.made, stack := fr :: more, status := .ret v } := by
  obtain ⟨mem, made, stack, status⟩ := s
  obtain ⟨h1, h2, h3⟩ := h
  simp only at h1 h2 h3
  subst h1 h2 h3
  rfl

theorem run_zero {P : Program} {o : Oracle} {s : State} : P.run o 0 s = s := rfl

theorem State.After.ret_ex {s : State} {fr : Frame} {more : List Frame} {v : Option Value} {m : Mem}
    (h : s.After fr more (.ret v) m) : ∃ k', s = { mem := m, made := k', stack := fr :: more, status := .ret v } :=
  ⟨s.made, h.ret_eq⟩

theorem State.After.unwind_eq {s : State} {fr : Frame} {more : List Frame} {e : String} {m : Mem}
    (h : s.After fr more (.unwind e) m) : s = State.unwindInto m s.made fr more e := h

/-! ## What a call that touches nothing below its frame leaves -/

/-- From `m` to `m'`: every block below `m.next` as it was, and none from there on alive. -/
structure Untouched (m m' : Mem) : Prop where
  low : ∀ b, b < m.next → m'.blocks b = m.blocks b
  fresh : m'.Fresh
  next : m.next ≤ m'.next
  gone : m'.DeadFrom m.next

theorem Untouched.keeps {m m' : Mem} (h : Untouched m m') (p : Value) (n : Nat) : Keeps m.next m m' p n :=
  Keeps.of_blocks h.low

/-- A frame entered at `m.next` that changed nothing below it, once it returns. -/
theorem Untouched.release {m m1 : Mem} {fr : Frame} (low : ∀ b, b < m.next → m1.blocks b = m.blocks b)
    (fresh : m1.Fresh) (next : m.next ≤ m1.next) (conf : Confined m.next m1 fr.locals)
    (above : ∀ b ∈ fr.locals, m.next ≤ b) : Untouched m (m1.release fr) :=
  ⟨fun b lt => by rw [release_low above lt, low b lt], fresh.release _, by rw [Mem.release_next]; exact next,
   conf.release⟩

/-! ## What a call that only loads leaves -/

/-- From `m` to `m'`, below `m.next`, every block reads as before and keeps what it is, up to the
permissions of tags other than the root's that could not read; none from `m.next` on is alive. -/
structure Loads (m m' : Mem) : Prop where
  read : ∀ b off t ty, b < m.next → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty
  can : ∀ b off t, b < m.next → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)
  root : ∀ b k, b < m.next → m.Root b k → m'.Root b k
  own : ∀ b, b < m.next → m.Own b → m'.Own b
  dead : ∀ b, b < m.next → (m.blocks b).alive = false → (m'.blocks b).alive = false
  kind : ∀ b, b < m.next → (m'.blocks b).kind = (m.blocks b).kind
  fresh : m'.Fresh
  next : m.next ≤ m'.next
  gone : m'.DeadFrom m.next

theorem Loads.keeps {m m' : Mem} (h : Loads m m') (p : Value) (n : Nat) : Keeps m.next m m' p n :=
  ⟨fun b off t ty lt _ => h.read b off t ty lt, fun b off t lt _ c => h.can b off t lt c, h.root, h.own, h.dead,
   h.kind⟩

/-- Below `N` the same, and a fresh memory with nothing alive from `N` on. -/
theorem Loads.of_keeps {m m' : Mem} (k : ∀ p n, Keeps m.next m m' p n) (fresh : m'.Fresh) (next : m.next ≤ m'.next)
    (gone : m'.DeadFrom m.next) : Loads m m' :=
  have k := k .null 0
  ⟨fun b off t ty lt => k.read b off t ty lt (fun _ _ _ e => by cases e),
   fun b off t lt c => k.can b off t lt (fun _ _ _ e => by cases e) c, k.root, k.own, k.dead, k.kind, fresh, next, gone⟩

/-- A memory whose blocks below `N` are those of `m`, up to the permissions a load changes: what a
frame's loads and its own locals leave. -/
theorem Keeps.loads {N : Nat} {m m' : Mem} (h : ∀ p n, Keeps N m m' p n) (p : Value) (n : Nat) : Keeps N m m' p n := h p n

/-! ## Rvalues whose operands load -/

section Rvalues

variable {m m1 m2 : Mem} {fr : Frame}

theorem rvalue_binop' {op : TbcCore.BinOp} {ty : TbcCore.IntTy} {a b : Operand} {x y n : Int}
    (ha : m.int fr a = .ok (m1, x)) (hb : m1.int fr b = .ok (m2, y)) (hc : op.eval ty x y = .ok n) :
    m.rvalue fr (.binop op ty a b) = .ok (m2, .int n) := by
  simp only [Mem.rvalue, ha, hb, hc, Res.ok_bind, Res.pure_eq]

theorem rvalue_bitop' {op : BitOp} {ty : TbcCore.IntTy} {a b : Operand} {x y : Int}
    (ha : m.int fr a = .ok (m1, x)) (hb : m1.int fr b = .ok (m2, y)) :
    m.rvalue fr (.bitop op ty a b) = .ok (m2, .int (op.eval ty x y)) := by
  simp only [Mem.rvalue, ha, hb, Res.ok_bind, Res.pure_eq]

theorem rvalue_ptrcmp' {op : TbcCore.BinOp} {a b : Operand} {p q : Value} {n : Int}
    (ha : m.operand fr a = .ok (m1, p)) (hb : m1.operand fr b = .ok (m2, q)) (hc : m2.ptrCmp op p q = .ok n) :
    m.rvalue fr (.ptrcmp op a b) = .ok (m2, .int n) := by
  simp only [Mem.rvalue, ha, hb, hc, Res.ok_bind, Res.pure_eq]

theorem rvalue_offset' {a i : Operand} {scale : Nat} {p q : Value} {n : Int}
    (ha : m.operand fr a = .ok (m1, p)) (hi : m1.int fr i = .ok (m2, n)) (ho : m2.offset p n scale = .ok q) :
    m.rvalue fr (.offset a i scale) = .ok (m2, q) := by
  simp only [Mem.rvalue, ha, hi, ho, Res.ok_bind, Res.pure_eq]

theorem rvalue_cast {ty : TbcCore.IntTy} {a : Operand} {n : Int} (ha : m.int fr a = .ok (m1, n)) :
    m.rvalue fr (.cast ty a) = .ok (m1, .int (ty.wrap n)) := by
  simp only [Mem.rvalue, ha, Res.ok_bind, Res.pure_eq]

theorem rvalue_cast_eq {ty : TbcCore.IntTy} {a : Operand} {n : Int} (ha : m.int fr a = .ok (m1, n))
    (hw : ty.wrap n = n) : m.rvalue fr (.cast ty a) = .ok (m1, .int n) := by
  rw [rvalue_cast ha, hw]

theorem int_const (n : Int) : m.int fr (.const n) = .ok (m, n) := rfl

/-- A load of a field through `this`, a pointer local, whose block's root reads. -/
theorem field_load {r rb pb off k : Nat} {ty : MemTy} {v : Value} (hr : Val m fr r rb .ptr (.ptr pb off 0))
    (root : m.Root pb n) (hv : m.read (.ptr pb (off + k) 0) ty = some v) :
    ∃ m', m.operand fr (.copy (.«at» r k ty)) = .ok (m', v) ∧ (∀ p n, Keeps N m m' p n) ∧ m'.read = m.read ∧
      m'.next = m.next ∧ (∀ b', b' ≠ pb → m'.blocks b' = m.blocks b') ∧ (∀ b n', m.Root b n' → m'.Root b n') ∧
      (m.Fresh → m'.Fresh) ∧ (∀ b, (m'.blocks b).alive = (m.blocks b).alive) := by
  obtain ⟨m', op, hl, rd, nx, -, oth⟩ := operand_field hr.loc hr.own hr.read (root.canRead off) hv
  exact ⟨m', op, fun _ _ => Keeps.of_load hl, rd, nx, oth, fun _ _ r => load_keeps_root hl r, fun f => f.load hl,
    alive_load hl⟩

theorem int_of_field {a : Operand} {n : Int} (h : m.operand fr a = .ok (m1, .int n)) : m.int fr a = .ok (m1, n) :=
  int_of_operand h

end Rvalues

/-- Keeps of every object, as loads and the frame's own steps leave. -/
def KeepsAll (N : Nat) (m m' : Mem) : Prop := ∀ p n, Keeps N m m' p n

theorem KeepsAll.trans {N : Nat} {m m' m'' : Mem} (h : KeepsAll N m m') (h' : KeepsAll N m' m'') : KeepsAll N m m'' :=
  fun p n => (h p n).trans (h' p n)

theorem KeepsAll.of_blocks {N : Nat} {m m' : Mem} (e : ∀ b, b < N → m'.blocks b = m.blocks b) : KeepsAll N m m' :=
  fun _ _ => Keeps.of_blocks e

theorem KeepsAll.mono {N N' : Nat} {m m' : Mem} (h : KeepsAll N m m') (le : N' ≤ N) : KeepsAll N' m m' :=
  fun p n => (h p n).mono le

theorem Loads.of_all {m m' : Mem} (k : KeepsAll m.next m m') (fresh : m'.Fresh) (next : m.next ≤ m'.next)
    (gone : m'.DeadFrom m.next) : Loads m m' := Loads.of_keeps k fresh next gone

/-! ## What a call keeps of several objects -/

/-- Below `N`, `m'` is `m` but for the bytes of the objects `rs`, each a pointer and a size, and the
blocks `own` holds, which the caller's postcondition describes: as `Keeps`, for several objects. -/
structure KeepsOut (N : Nat) (m m' : Mem) (rs : List (Value × Nat)) (own : Nat → Prop) : Prop where
  read : ∀ b off t ty, b < N → ¬own b → (∀ r ∈ rs, Outside r.1 r.2 b off ty) →
    m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty
  can : ∀ b off t, b < N → ¬own b → (∀ r ∈ rs, Apart r.1 b) → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)
  root : ∀ b k, b < N → ¬own b → m.Root b k → m'.Root b k
  owned : ∀ b, b < N → ¬own b → m.Own b → m'.Own b
  dead : ∀ b, b < N → (m.blocks b).alive = false → (m'.blocks b).alive = false
  kind : ∀ b, b < N → (m'.blocks b).kind = (m.blocks b).kind

/-- The `n` bytes at `q` lie within the `n'` bytes at `p`. -/
def Within (q : Value) (n : Nat) (p : Value) (n' : Nat) : Prop :=
  ∀ qb qoff qt, q = .ptr qb qoff qt → ∃ poff pt, p = .ptr qb poff pt ∧ poff ≤ qoff ∧ qoff + n ≤ poff + n'

theorem Within.refl (q : Value) (n : Nat) : Within q n q n := fun _ qoff qt e => ⟨qoff, qt, e, Nat.le_refl _, Nat.le_refl _⟩

namespace KeepsOut

variable {N : Nat} {m m' m'' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop}

theorem of_keeps {p : Value} {n : Nat} (k : Keeps N m m' p n) (mem : ∃ n', (p, n') ∈ rs ∧ n ≤ n') :
    KeepsOut N m m' rs own := by
  obtain ⟨n', hm, le⟩ := mem
  refine ⟨fun b off t ty lt _ o => k.read b off t ty lt ?_, fun b off t lt _ a c => k.can b off t lt (a _ hm) c,
    fun b k' lt _ r => k.root b k' lt r, fun b lt _ o => k.own b lt o, k.dead, k.kind⟩
  intro pb poff pt e
  rcases o _ hm pb poff pt e with h | h | h
  · exact Or.inl h
  · exact Or.inr (Or.inl h)
  · exact Or.inr (Or.inr (by simp at h; omega))

/-- A call whose `Keeps` is about an object in a block the caller owns. -/
theorem of_keeps_in {q : Value} {n : Nat} (k : Keeps N m m' q n) (hq : ∀ qb off t, q = .ptr qb off t → own qb) :
    KeepsOut N m m' rs own :=
  ⟨fun b off t ty lt ng _ => k.read b off t ty lt fun qb _ _ e => Or.inl fun e' => ng (e' ▸ hq qb _ _ e),
   fun b off t lt ng _ c => k.can b off t lt (fun qb _ _ e e' => ng (e' ▸ hq qb _ _ e)) c,
   fun b k' lt _ r => k.root b k' lt r, fun b lt _ o => k.own b lt o, k.dead, k.kind⟩

/-- Keeps of every object: what loads leave. -/
theorem of_all (k : ∀ p n, Keeps N m m' p n) : KeepsOut N m m' rs own :=
  have k := k .null 0
  ⟨fun b off t ty lt _ _ => k.read b off t ty lt (fun _ _ _ e => by cases e),
   fun b off t lt _ _ c => k.can b off t lt (fun _ _ _ e => by cases e) c,
   fun b k' lt _ r => k.root b k' lt r, fun b lt _ o => k.own b lt o, k.dead, k.kind⟩

theorem of_loads (h : Loads m m') (le : N ≤ m.next) : KeepsOut N m m' rs own :=
  ⟨fun b off t ty lt _ _ => h.read b off t ty (by omega), fun b off t lt _ _ c => h.can b off t (by omega) c,
   fun b k lt _ r => h.root b k (by omega) r, fun b lt _ o => h.own b (by omega) o,
   fun b lt d => h.dead b (by omega) d, fun b lt => h.kind b (by omega)⟩

/-- Memories whose blocks below `N` are equal but for those the caller owns, which stay of their kind
and dead when they were. -/
theorem of_blocks (e : ∀ b, b < N → ¬own b → m'.blocks b = m.blocks b)
    (kind : ∀ b, b < N → (m'.blocks b).kind = (m.blocks b).kind)
    (dead : ∀ b, b < N → (m.blocks b).alive = false → (m'.blocks b).alive = false) : KeepsOut N m m' rs own :=
  ⟨fun b off t ty lt ng _ => read_of_block_eq (e b lt ng) off t ty,
   fun b _ _ lt ng _ c => canRead_of_block_eq (e b lt ng) c,
   fun b _ lt ng r => Mem.Root.of_block_eq (e b lt ng) r,
   fun b lt ng o => Mem.Own.of_block_eq (e b lt ng) o, dead, kind⟩

theorem of_eq (e : ∀ b, b < N → m'.blocks b = m.blocks b) : KeepsOut N m m' rs own :=
  of_blocks (fun b lt _ => e b lt) (fun b lt => by rw [e b lt]) (fun b lt d => by rw [e b lt]; exact d)

theorem refl : KeepsOut N m m rs own := of_eq fun _ _ => rfl

theorem trans (h : KeepsOut N m m' rs own) (h' : KeepsOut N m' m'' rs own) : KeepsOut N m m'' rs own :=
  ⟨fun b off t ty lt ng o => by rw [h'.read b off t ty lt ng o, h.read b off t ty lt ng o],
   fun b off t lt ng a c => h'.can b off t lt ng a (h.can b off t lt ng a c),
   fun b k lt ng r => h'.root b k lt ng (h.root b k lt ng r),
   fun b lt ng o => h'.owned b lt ng (h.owned b lt ng o),
   fun b lt d => h'.dead b lt (h.dead b lt d), fun b lt => by rw [h'.kind b lt, h.kind b lt]⟩

theorem mono {N' : Nat} (h : KeepsOut N m m' rs own) (le : N' ≤ N) : KeepsOut N' m m' rs own :=
  ⟨fun b off t ty lt ng o => h.read b off t ty (by omega) ng o, fun b off t lt ng a c => h.can b off t (by omega) ng a c,
   fun b k lt ng r => h.root b k (by omega) ng r, fun b lt ng o => h.owned b (by omega) ng o,
   fun b lt d => h.dead b (by omega) d, fun b lt => h.kind b (by omega)⟩

/-- More owned blocks, more objects. -/
theorem weaken {rs' : List (Value × Nat)} {own' : Nat → Prop} (h : KeepsOut N m m' rs own)
    (hr : ∀ r ∈ rs, ∃ n', (r.1, n') ∈ rs' ∧ r.2 ≤ n') (ho : ∀ b, own b → own' b) : KeepsOut N m m' rs' own' := by
  refine ⟨fun b off t ty lt ng o => h.read b off t ty lt (fun e => ng (ho b e)) ?_,
    fun b off t lt ng a c => h.can b off t lt (fun e => ng (ho b e)) (fun r hr' => ?_) c,
    fun b k lt ng r => h.root b k lt (fun e => ng (ho b e)) r, fun b lt ng o => h.owned b lt (fun e => ng (ho b e)) o,
    h.dead, h.kind⟩
  · intro r hr' pb poff pt e
    obtain ⟨n', hm, le⟩ := hr r hr'
    rcases o (r.1, n') hm pb poff pt e with h | h | h
    · exact Or.inl h
    · exact Or.inr (Or.inl h)
    · exact Or.inr (Or.inr (by simp at h; omega))
  · obtain ⟨n', hm, -⟩ := hr r hr'
    exact a (r.1, n') hm

/-- Objects within others, or in blocks owned. -/
theorem weaken' {rs' : List (Value × Nat)} {own' : Nat → Prop} (h : KeepsOut N m m' rs own)
    (hr : ∀ r ∈ rs, (∃ r' ∈ rs', Within r.1 r.2 r'.1 r'.2) ∨ ∀ qb qoff qt, r.1 = .ptr qb qoff qt → own' qb)
    (ho : ∀ b, own b → own' b) : KeepsOut N m m' rs' own' := by
  refine ⟨fun b off t ty lt ng o => h.read b off t ty lt (fun e => ng (ho b e)) ?_,
    fun b off t lt ng a c => h.can b off t lt (fun e => ng (ho b e)) (fun r hr' => ?_) c,
    fun b k lt ng r => h.root b k lt (fun e => ng (ho b e)) r, fun b lt ng o => h.owned b lt (fun e => ng (ho b e)) o,
    h.dead, h.kind⟩
  · intro r hr' qb qoff qt e
    rcases hr r hr' with ⟨r', hm, w⟩ | w
    · obtain ⟨poff, pt, ep, le1, le2⟩ := w qb qoff qt e
      rcases o r' hm qb poff pt ep with h | h | h
      · exact Or.inl h
      · exact Or.inr (Or.inl (by omega))
      · exact Or.inr (Or.inr (by omega))
    · exact Or.inl fun e' => ng (e' ▸ w qb qoff qt e)
  · intro qb qoff qt e e'
    rcases hr r hr' with ⟨r', hm, w⟩ | w
    · obtain ⟨poff, pt, ep, -, -⟩ := w qb qoff qt e
      exact a r' hm qb poff pt ep e'
    · exact ng (e' ▸ w qb qoff qt e)

/-- One object, no block owned: `Keeps`. -/
theorem single {p : Value} {n : Nat} (h : KeepsOut N m m' [(p, n)] (fun _ => False)) : Keeps N m m' p n :=
  ⟨fun b off t ty lt o => h.read b off t ty lt id (by simp [o]), fun b off t lt a c => h.can b off t lt id (by simp [a]) c,
   fun b k lt r => h.root b k lt id r, fun b lt o => h.owned b lt id o, h.dead, h.kind⟩

end KeepsOut

theorem KeepsOut.all {N : Nat} {m m' : Mem} (h : KeepsOut N m m' [] (fun _ => False)) : KeepsAll N m m' :=
  fun _ _ => ⟨fun b off t ty lt _ => h.read b off t ty lt id (by simp), fun b off t lt _ c => h.can b off t lt id (by simp) c,
    fun b k lt r => h.root b k lt id r, fun b lt o => h.owned b lt id o, h.dead, h.kind⟩

/-- A block reached only through its root is not changed by a load. -/
theorem Mem.Own.load_eq {m m' : Mem} {hb : Nat} {q : Value} {ty : MemTy} {w : Value} (o : m.Own hb) (hl : m.load q ty = .ok (m', w)) :
    m'.blocks hb = m.blocks hb := by
  unfold Mem.load at hl
  obtain ⟨⟨b1, off1, t1⟩, -, hl⟩ := bind_ok hl
  obtain ⟨a, ha, hl⟩ := bind_ok hl
  obtain ⟨_, -, hl⟩ := bind_ok hl
  cases (Prod.mk.inj (pure_ok hl)).1
  by_cases e : hb = b1
  · subst e
    have := Blk.access_rootOnly o.2 (ofOption_ok ha)
    rw [this]; exact Mem.set_self _ _ ▸ rfl
  · exact Mem.set_other _ _ e


theorem read_of_load {m m' : Mem} {q : Value} {ty : MemTy} {w : Value} (hl : m.load q ty = .ok (m', w)) :
    m'.read = m.read := by
  unfold Mem.load at hl
  obtain ⟨⟨b1, off1, t1⟩, -, hl⟩ := bind_ok hl
  obtain ⟨a, ha, hl⟩ := bind_ok hl
  obtain ⟨_, -, hl⟩ := bind_ok hl
  cases (Prod.mk.inj (pure_ok hl)).1
  exact read_set_same (Blk.access_same (ofOption_ok ha))

theorem Val.of_load {m m' : Mem} {fr : Frame} {x : Local} {b : Nat} {ty : MemTy} {v : Value} {q : Value} {t : MemTy}
    {w : Value} (h : Val m fr x b ty v) (hl : m.load q t = .ok (m', w)) : Val m' fr x b ty v :=
  h.of_block_eq (h.own.load_eq hl)

theorem Slot.of_load {m m' : Mem} {fr : Frame} {x : Local} {b : Nat} {ty : MemTy} {q : Value} {t : MemTy}
    {w : Value} (h : Slot m fr x b ty) (hl : m.load q t = .ok (m', w)) : Slot m' fr x b ty :=
  h.of_block_eq (h.own.load_eq hl)

/-- A scaled offset within a live block. -/
theorem offset_scaled {m : Mem} {b off : Nat} {t : Tag} (i s : Nat) (al : (m.blocks b).alive = true)
    (le : off + i * s ≤ (m.blocks b).size) : m.offset (.ptr b off t) (i : Int) s = .ok (.ptr b (off + i * s) t) := by
  simp only [Mem.offset]
  rw [ite_eq_left ⟨al, by omega, by push_cast; omega⟩]
  congr

/-! ## A frame's run, below and above it -/

/-- What a frame entered from `m` has left in `m'`, its locals `l`: a fresh memory with nothing alive from
`m.next` on but its locals; below `m.next`, `m` but for the objects `rs` and the blocks `own`. -/
structure Inv (rs : List (Value × Nat)) (own : Nat → Prop) (m m' : Mem) (l : List Nat) : Prop where
  fresh : m'.Fresh
  conf : Confined m.next m' l
  keeps : KeepsOut m.next m m' rs own
  next : m.next ≤ m'.next
  above : ∀ b ∈ l, m.next ≤ b
  below : ∀ b ∈ l, b < m'.next

namespace Inv

variable {rs : List (Value × Nat)} {own : Nat → Prop} {m m1 m2 : Mem} {l : List Nat}

theorem enter {f : Func} {vs : List Value} (fresh : m.Fresh) :
    Inv rs own m (m.allocLocals f.locals vs).1 (entry f m).locals :=
  ⟨enter_fresh fresh, enter_confined fresh, KeepsOut.of_eq fun _ lt => enter_low lt, by rw [enter_next]; omega,
   enter_above, fun b hb => by simp only [entry, List.mem_range'_1] at hb; rw [enter_next]; omega⟩

theorem live (h : Inv rs own m m1 l) {x b : Nat} (h0 : l[x]? = some b) (a : Blk) :
    Inv rs own m ((m1.endBlock b).alloc a) (l.set x m1.next) := by
  have hb : m.next ≤ b := h.above b (List.mem_of_getElem? h0)
  refine ⟨((h.fresh.endBlock _).alloc _), h.conf.live h0 a, h.keeps.trans (KeepsOut.of_eq fun b' lt => ?_),
    by simp; have := h.next; omega, above_set h.above h.next, fun b' hb' => ?_⟩
  · rw [Mem.alloc_other _ _ (by simp; have := h.next; omega), Mem.endBlock_other _ (by omega)]
  · simp only [Mem.alloc_next, Mem.endBlock_next]
    rcases List.mem_or_eq_of_mem_set hb' with h' | h'
    · have := h.below b' h'; omega
    · omega

/-- A step that changes no block below `m.next` and brings none to life. -/
theorem local_ (h : Inv rs own m m1 l) (e : ∀ b, b < m.next → m2.blocks b = m1.blocks b) (fresh : m2.Fresh)
    (alive : ∀ b, (m2.blocks b).alive = (m1.blocks b).alive) (next : m1.next ≤ m2.next) : Inv rs own m m2 l :=
  ⟨fresh, h.conf.of_alive alive, h.keeps.trans (KeepsOut.of_eq e), by have := h.next; omega, h.above,
   fun b hb => by have := h.below b hb; omega⟩

theorem load (h : Inv rs own m m1 l) {q : Value} {ty : MemTy} {w : Value} (hl : m1.load q ty = .ok (m2, w)) :
    Inv rs own m m2 l := by
  have nx : m2.next = m1.next := by
    unfold Mem.load at hl
    obtain ⟨_, -, hl⟩ := bind_ok hl
    obtain ⟨_, -, hl⟩ := bind_ok hl
    obtain ⟨_, -, hl⟩ := bind_ok hl
    cases (Prod.mk.inj (pure_ok hl)).1
    rfl
  exact ⟨h.fresh.load hl, h.conf.of_alive (alive_load hl), h.keeps.trans (KeepsOut.of_all fun _ _ => Keeps.of_load hl),
    by have := h.next; omega, h.above, fun b hb => by have := h.below b hb; omega⟩

/-- A call that left the blocks below it as `k` says, and none alive from its frame on. -/
theorem call (h : Inv rs own m m1 l) (k : KeepsOut m1.next m1 m2 rs own) (d : m2.DeadFrom m1.next) (fresh : m2.Fresh)
    (next : m1.next ≤ m2.next) : Inv rs own m m2 l := by
  refine ⟨fresh, fun b le al => ?_, h.keeps.trans (k.mono h.next), by have := h.next; omega, h.above,
    fun b hb => by have := h.below b hb; omega⟩
  by_cases lt : b < m1.next
  · cases hm : (m1.blocks b).alive with
    | true => exact h.conf b le hm
    | false => rw [k.dead b lt hm] at al; cases al
  · rw [d b (by omega)] at al; cases al

/-- A call that may write blocks from `m.next` on, below its own frame: `k` is about the blocks below
`m.next` only. -/
theorem call' (h : Inv rs own m m1 l) (k : KeepsOut m.next m1 m2 rs own)
    (kd : ∀ b, b < m1.next → (m1.blocks b).alive = false → (m2.blocks b).alive = false) (d : m2.DeadFrom m1.next)
    (fresh : m2.Fresh) (next : m1.next ≤ m2.next) : Inv rs own m m2 l := by
  refine ⟨fresh, fun b le al => ?_, h.keeps.trans k, by have := h.next; omega, h.above,
    fun b hb => by have := h.below b hb; omega⟩
  by_cases lt : b < m1.next
  · cases hm : (m1.blocks b).alive with
    | true => exact h.conf b le hm
    | false => rw [kd b lt hm] at al; cases al
  · rw [d b (by omega)] at al; cases al

/-- A store into one of the objects `rs`, below the frame. -/
theorem store (h : Inv rs own m m1 l) {q : Value} {ty : MemTy} {v : Value} {p : Value} {n : Nat}
    (hs : m1.store q ty v = .ok m2) (mem : (p, n) ∈ rs)
    (inside : ∀ pb poff pt qb qoff qt, p = .ptr pb poff pt → q = .ptr qb qoff qt →
      pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + n)
    (hp : ∃ pb poff pt, p = .ptr pb poff pt) : Inv rs own m m2 l := by
  have nx : m2.next = m1.next := by obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok hs; rfl
  exact ⟨h.fresh.store hs, h.conf.of_alive (alive_store hs),
    h.keeps.trans (KeepsOut.of_keeps (Keeps.of_store hs inside hp) ⟨n, mem, Nat.le_refl _⟩), by have := h.next; omega,
    h.above, fun b hb => by have := h.below b hb; omega⟩

theorem weaken {rs' : List (Value × Nat)} {own' : Nat → Prop} (h : Inv rs own m m1 l)
    (hr : ∀ r ∈ rs, ∃ n', (r.1, n') ∈ rs' ∧ r.2 ≤ n') (ho : ∀ b, own b → own' b) : Inv rs' own' m m1 l :=
  ⟨h.fresh, h.conf, h.keeps.weaken hr ho, h.next, h.above, h.below⟩

theorem weaken' {rs' : List (Value × Nat)} {own' : Nat → Prop} (h : Inv rs own m m1 l)
    (hr : ∀ r ∈ rs, (∃ r' ∈ rs', Within r.1 r.2 r'.1 r'.2) ∨ ∀ qb qoff qt, r.1 = .ptr qb qoff qt → own' qb)
    (ho : ∀ b, own b → own' b) : Inv rs' own' m m1 l :=
  ⟨h.fresh, h.conf, h.keeps.weaken' hr ho, h.next, h.above, h.below⟩

theorem release (h : Inv rs own m m1 l) {fr : Frame} (e : fr.locals = l) :
    KeepsOut m.next m (m1.release fr) rs own ∧ (m1.release fr).Fresh ∧ (m1.release fr).DeadFrom m.next ∧
      m.next ≤ (m1.release fr).next := by
  subst e
  refine ⟨h.keeps.trans (KeepsOut.of_eq fun b lt => release_low h.above lt), h.fresh.release _, h.conf.release,
    by rw [Mem.release_next]; exact h.next⟩

theorem not_mem_set {l : List Nat} {x hb n : Nat} (h : hb ∉ l) (ne : n ≠ hb) : hb ∉ l.set x n := fun hm => by
  rcases List.mem_or_eq_of_mem_set hm with h' | h'
  · exact h h'
  · exact ne h'.symm

/-- The return of a frame whose locals and one more block `hb`, which it allocated, are alive. -/
theorem release_but {hb : Nat} (h : Inv rs own m m1 (hb :: l)) {fr : Frame} (e : fr.locals = l) (hn : hb ∉ l) :
    KeepsOut m.next m (m1.release fr) rs own ∧ (m1.release fr).Fresh ∧
      (∀ b, m.next ≤ b → b ≠ hb → ((m1.release fr).blocks b).alive = false) ∧ m.next ≤ (m1.release fr).next ∧
      (m1.release fr).blocks hb = m1.blocks hb := by
  subst e
  refine ⟨h.keeps.trans (KeepsOut.of_eq fun b lt => release_low (fun b hb' => h.above b (List.mem_cons_of_mem _ hb')) lt),
    h.fresh.release _, h.conf.release_but, by rw [Mem.release_next]; exact h.next, Mem.release_other _ _ hn⟩

end Inv

/-- A call whose `KeepsOut` leaves a local below its frame, apart from its objects. -/
theorem Val.of_keepsOut {N : Nat} {m m' : Mem} {fr : Frame} {x : Local} {b : Nat} {ty : MemTy} {v : Value}
    {rs : List (Value × Nat)} {own : Nat → Prop} (h : Val m fr x b ty v) (k : KeepsOut N m m' rs own) (lt : b < N)
    (no : ¬own b) (ap : ∀ r ∈ rs, Apart r.1 b) : Val m' fr x b ty v := by
  refine ⟨⟨h.loc, k.owned b lt no h.own, (k.root b _ lt no h.own.root).2.1.trans h.size⟩, ?_⟩
  rw [k.read b 0 0 ty lt no fun r hr pb poff pt e => Or.inl (ap r hr pb poff pt e)]
  exact h.read

theorem Slot.of_keepsOut {N : Nat} {m m' : Mem} {fr : Frame} {x : Local} {b : Nat} {ty : MemTy}
    {rs : List (Value × Nat)} {own : Nat → Prop} (h : Slot m fr x b ty) (k : KeepsOut N m m' rs own) (lt : b < N)
    (no : ¬own b) : Slot m' fr x b ty :=
  ⟨h.loc, k.owned b lt no h.own, (k.root b _ lt no h.own.root).2.1.trans h.size⟩

/-- A store into a field of the object `this` points to, through the root of its block. -/
theorem field_store {m : Mem} {fr : Frame} {r rb pb off k n : Nat} {ty : MemTy} {v : Value}
    (hr : Val m fr r rb .ptr (.ptr pb off 0)) (root : m.Root pb n) (fits : off + k + ty.width ≤ n)
    (adm : ty.admits v = true) :
    ∃ m', m.write fr (.«at» r k ty) v = .ok m' ∧ m.store (.ptr pb (off + k) 0) ty v = .ok m' ∧
      m'.read (.ptr pb (off + k) 0) ty = some v ∧ m'.Root pb n ∧ m'.next = m.next ∧
      ∀ b', b' ≠ pb → m'.blocks b' = m.blocks b' := by
  have := ty.width_pos
  have hoff : m.offset (.ptr pb off 0) k 1 = .ok (.ptr pb (off + k) 0) :=
    offset_in k root.1 (by rw [root.2.1]; omega)
  obtain ⟨m', hs, rd, rt, nx, oth⟩ := store_root (off := off + k) root fits adm
  exact ⟨m', write_at hr.loc hr.own hr.read hoff hs, hs, rd, rt, nx, oth⟩

/-! ## `memcpy` -/

/-- What a pointer reads, at an offset from it. -/
theorem Mem.read_shift (m : Mem) (b off n : Nat) (t : Tag) (ty : MemTy) :
    m.read ((Value.ptr b off t).shift n) ty = m.read (.ptr b (off + n) t) ty := rfl

/-- `memcpy(d, s, n)` from a block that may be read into another that may be written, both ranges in
bounds: every cell inside the destination's range reads what the source's does at the same offset;
every cell of the destination's block apart from the range, and every other block, reads as before;
the blocks keep their sizes, liveness and kinds and their roots; the destination's tag may still
write, a tag of another block that could read still can; a block reached only through its root stays
so. -/
theorem memcpy_ok {o : Oracle} {k : Nat} {m : Mem} {bd od bs os n : Nat} {td ts : Tag}
    (wd : m.CanWrite (.ptr bd od td)) (rs : m.CanRead (.ptr bs os ts)) (ne : bd ≠ bs)
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size) :
    ∃ m', Extern.run o k m .memcpy [.ptr bd od td, .ptr bs os ts, .int n] = .ok (m', k, some (.ptr bd od td)) ∧
      (∀ off ty t, off + ty.width ≤ n →
        m'.read (.ptr bd (od + off) t) ty = m.read (.ptr bs (os + off) t) ty) ∧
      (∀ off ty t, off + ty.width ≤ od ∨ od + n ≤ off → m'.read (.ptr bd off t) ty = m.read (.ptr bd off t) ty) ∧
      (∀ b off t ty, b ≠ bd → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty) ∧
      (∀ b, b ≠ bd → b ≠ bs → m'.blocks b = m.blocks b) ∧
      (∀ b, (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).size = (m.blocks b).size ∧
        (m'.blocks b).kind = (m.blocks b).kind) ∧
      m'.CanWrite (.ptr bd od td) ∧ (∀ b off t, b ≠ bd → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)) ∧
      (∀ b n', m.Root b n' → m'.Root b n') ∧ (∀ b, m.Own b → m'.Own b) ∧ m'.next = m.next := by
  obtain ⟨_, _, _, e1, ald, cwd⟩ := wd
  cases e1
  obtain ⟨_, _, _, e2, als, crs⟩ := rs
  cases e2
  obtain ⟨a1, ha1⟩ := Blk.access_read als crs
  have same1 := Blk.access_same ha1
  let m1 := m.set bs a1
  have b1d : m1.blocks bd = m.blocks bd := Mem.set_other _ _ ne
  obtain ⟨a2, ha2, same2, cw2⟩ := Blk.access_write (a := m1.blocks bd) (by rw [b1d]; exact ald) (by rw [b1d]; exact cwd)
  let m' := m1.set bd (a2.copyFrom od (m.blocks bs) os n)
  have hrun : Extern.run o k m .memcpy [.ptr bd od td, .ptr bs os ts, .int n] = .ok (m', k, some (.ptr bd od td)) := by
    have r1 : m.range (.ptr bd od td) n = .ok (bd, od, td) := by simp [Mem.range, ald, fd]
    have r2 : m.range (.ptr bs os ts) n = .ok (bs, os, ts) := by simp [Mem.range, als, fs]
    simp only [Extern.run, show (0 : Int) ≤ (n : Int) from Int.natCast_nonneg n, ite_true, Int.toNat_natCast, r1, r2,
      Res.ok_bind, ne, false_and, ite_false, ha1, Res.ofOption]
    show (do
        let a ← Res.ofOption ((m1.blocks bd).access td .write)
        pure (m1.set bd (a.copyFrom od (m.blocks bs) os n), k, some (Value.ptr bd od td))) = _
    rw [ha2]
    rfl
  have bd' : m'.blocks bd = a2.copyFrom od (m.blocks bs) os n := Mem.set_same _ _ _
  have bs' : m'.blocks bs = a1 := by
    show (m1.set bd _).blocks bs = _
    rw [Mem.set_other _ _ (Ne.symm ne)]; exact Mem.set_same _ _ _
  have oth : ∀ b, b ≠ bd → b ≠ bs → m'.blocks b = m.blocks b := fun b n1 n2 => by
    show (m1.set bd _).blocks b = _
    rw [Mem.set_other _ _ n1]; exact Mem.set_other _ _ n2
  -- What the copy leaves of the destination's block.
  have dal : (m'.blocks bd).alive = (m.blocks bd).alive := by rw [bd', ← b1d]; exact same2.1.symm
  have dsz : (m'.blocks bd).size = (m.blocks bd).size := by rw [bd', ← b1d]; exact same2.2.1.symm
  have dbytes : ∀ c, (m'.blocks bd).bytes c =
      if od ≤ c ∧ c < od + n then (m.blocks bs).bytes (os + (c - od)) else (m.blocks bd).bytes c := by
    intro c
    rw [bd']
    simp only [Blk.copyFrom]
    rw [← same2.2.2, b1d]
  refine ⟨m', hrun, ?_, ?_, ?_, oth, ?_, ?_, ?_, ?_, ?_, rfl⟩
  · intro off ty t le
    have := ty.width_pos
    have hd : ((m'.blocks bd).alive = true ∧ od + off + ty.width ≤ (m'.blocks bd).size) := ⟨by rw [dal]; exact ald, by omega⟩
    have hs : ((m.blocks bs).alive = true ∧ os + off + ty.width ≤ (m.blocks bs).size) := ⟨als, by omega⟩
    simp only [Mem.read, hd, hs, and_self, ite_true]
    exact Blk.get_congr fun i hi => by
      rw [dbytes, ite_eq_left ⟨by omega, by omega⟩, show os + (od + off + i - od) = os + off + i by omega]
  · intro off ty t out
    have := ty.width_pos
    by_cases hr : (m.blocks bd).alive = true ∧ off + ty.width ≤ (m.blocks bd).size
    · have hr' : (m'.blocks bd).alive = true ∧ off + ty.width ≤ (m'.blocks bd).size := by rw [dal, dsz]; exact hr
      simp only [Mem.read, hr, hr', and_self, ite_true]
      exact Blk.get_congr fun i hi => by rw [dbytes, ite_eq_right (by omega)]
    · have hr' : ¬((m'.blocks bd).alive = true ∧ off + ty.width ≤ (m'.blocks bd).size) := by rw [dal, dsz]; exact hr
      simp only [Mem.read, hr, hr', ite_false]
  · intro b off t ty nb
    by_cases e : b = bs
    · subst e
      simp only [Mem.read, bs', ← same1.1, ← same1.2.1, Blk.get_of_bytes same1.2.2.symm]
    · exact read_of_block_eq (oth b nb e) off t ty
  · intro b
    by_cases e1 : b = bd
    · subst e1; refine ⟨dal, dsz, ?_⟩
      rw [bd']
      show a2.kind = _
      rw [← b1d]; exact Blk.access_kind ha2
    · by_cases e2 : b = bs
      · subst e2
        rw [bs']
        exact ⟨same1.1.symm, same1.2.1.symm, Blk.access_kind ha1⟩
      · rw [oth b e1 e2]; exact ⟨rfl, rfl, rfl⟩
  · refine ⟨bd, od, td, rfl, by rw [dal]; exact ald, ?_⟩
    rw [bd']
    exact cw2
  · intro b off t nb hq
    obtain ⟨_, _, _, e, al, hc⟩ := hq
    cases e
    refine ⟨b, off, t, rfl, ?_⟩
    by_cases e2 : b = bs
    · subst e2; rw [bs']; exact ⟨same1.1 ▸ al, Blk.access_read_keeps ha1 hc⟩
    · rw [oth b nb e2]; exact ⟨al, hc⟩
  · intro b n' r
    by_cases e1 : b = bd
    · subst e1
      unfold Mem.Root
      refine ⟨by rw [dal]; exact r.1, by rw [dsz]; exact r.2.1, ?_⟩
      rw [bd']
      show a2.perms 0 = _
      have := Blk.access_root ha2 (by rw [b1d]; exact r.2.2)
      exact this
    · by_cases e2 : b = bs
      · subst e2
        exact ⟨by rw [bs']; exact same1.1 ▸ r.1, by rw [bs']; exact same1.2.1 ▸ r.2.1,
          by rw [bs']; exact Blk.access_root ha1 r.2.2⟩
      · exact Mem.Root.of_block_eq (oth b e1 e2) r
  · intro b ow
    by_cases e1 : b = bd
    · subst e1
      have ha2' : (m.blocks b).access td .write = some a2 := by rw [← b1d]; exact ha2
      have := Blk.access_rootOnly ow.2 ha2'
      subst this
      unfold Mem.Own
      refine ⟨by rw [dal]; exact ow.1, ?_⟩
      rw [bd']
      exact ow.2
    · by_cases e2 : b = bs
      · subst e2
        have := Blk.access_rootOnly ow.2 ha1
        subst this
        exact Mem.Own.of_block_eq bs' ow
      · exact Mem.Own.of_block_eq (oth b e1 e2) ow

end TbcHeap

namespace TbcHeap

open TbcCore (Res Tag)

/-- `memmove` from a pointer that may read to one that may write, both ranges in bounds, overlapping
or not, in one block or two, through one tag when they are one block: the destination's range reads
what the source's read before the call, its block's other bytes and every other block read as before,
nothing else changes but permissions, and as for `memcpy_ok` what could read, write or was reached only
through its root still is. -/
theorem memmove_ok {o : Oracle} {k : Nat} {m : Mem} {bd od bs os n : Nat} {td ts : Tag}
    (wd : m.CanWrite (.ptr bd od td)) (rs : m.CanRead (.ptr bs os ts)) (tag : bd = bs → td = ts)
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size) :
    ∃ m', Extern.run o k m .memmove [.ptr bd od td, .ptr bs os ts, .int n] = .ok (m', k, some (.ptr bd od td)) ∧
      (∀ off ty t, off + ty.width ≤ n →
        m'.read (.ptr bd (od + off) t) ty = m.read (.ptr bs (os + off) t) ty) ∧
      (∀ off ty t, off + ty.width ≤ od ∨ od + n ≤ off → m'.read (.ptr bd off t) ty = m.read (.ptr bd off t) ty) ∧
      (∀ b off t ty, b ≠ bd → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty) ∧
      (∀ b, b ≠ bd → b ≠ bs → m'.blocks b = m.blocks b) ∧
      (∀ b, (m'.blocks b).alive = (m.blocks b).alive ∧ (m'.blocks b).size = (m.blocks b).size ∧
        (m'.blocks b).kind = (m.blocks b).kind) ∧
      m'.CanWrite (.ptr bd od td) ∧ (∀ b off t, b ≠ bd → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)) ∧
      (∀ b n', m.Root b n' → m'.Root b n') ∧ (∀ b, m.Own b → m'.Own b) ∧ m'.next = m.next := by
  obtain ⟨_, _, _, e1, ald, cwd⟩ := wd
  cases e1
  obtain ⟨_, _, _, e2, als, crs⟩ := rs
  cases e2
  obtain ⟨a1, ha1⟩ := Blk.access_read als crs
  have same1 := Blk.access_same ha1
  let m1 := m.set bs a1
  -- The destination's block after the read: as it was, up to permissions, and `td` may still write it.
  have h1 : (m1.blocks bd).alive = (m.blocks bd).alive ∧ (m1.blocks bd).size = (m.blocks bd).size ∧
      (m1.blocks bd).bytes = (m.blocks bd).bytes ∧ (m1.blocks bd).kind = (m.blocks bd).kind ∧
      (m1.blocks bd).CanWrite td ∧ ((m.blocks bd).perms 0 = some .active → (m1.blocks bd).perms 0 = some .active) := by
    by_cases e : bd = bs
    · subst e
      have t := tag rfl
      subst t
      have m1b : m1.blocks bd = a1 := Mem.set_same _ _ _
      rw [m1b]
      have p := Blk.access_read_perms ha1
      refine ⟨same1.1.symm, same1.2.1.symm, same1.2.2.symm, Blk.access_kind ha1, ⟨?_, ?_⟩, fun r => Blk.access_root ha1 r⟩
      · rw [p td]; simpa using cwd.1
      · rw [p 0]; simpa using cwd.2
    · have m1b : m1.blocks bd = m.blocks bd := Mem.set_other _ _ e
      rw [m1b]
      exact ⟨rfl, rfl, rfl, rfl, cwd, id⟩
  obtain ⟨al1, sz1, by1, kd1, cw1, rt1⟩ := h1
  obtain ⟨a2, ha2, same2, cw2⟩ := Blk.access_write (a := m1.blocks bd) (by rw [al1]; exact ald) cw1
  let m' := m1.set bd (a2.copyFrom od (m.blocks bs) os n)
  have hrun : Extern.run o k m .memmove [.ptr bd od td, .ptr bs os ts, .int n] = .ok (m', k, some (.ptr bd od td)) := by
    have r1 : m.range (.ptr bd od td) n = .ok (bd, od, td) := by simp [Mem.range, ald, fd]
    have r2 : m.range (.ptr bs os ts) n = .ok (bs, os, ts) := by simp [Mem.range, als, fs]
    simp only [Extern.run, show (0 : Int) ≤ (n : Int) from Int.natCast_nonneg n, ite_true, Int.toNat_natCast, r1, r2,
      Res.ok_bind, ha1, Res.ofOption]
    show (do
        let a ← Res.ofOption ((m1.blocks bd).access td .write)
        pure (m1.set bd (a.copyFrom od (m.blocks bs) os n), k, some (Value.ptr bd od td))) = _
    rw [ha2]
    rfl
  have bd' : m'.blocks bd = a2.copyFrom od (m.blocks bs) os n := Mem.set_same _ _ _
  have oth : ∀ b, b ≠ bd → b ≠ bs → m'.blocks b = m.blocks b := fun b n1 n2 => by
    show (m1.set bd _).blocks b = _
    rw [Mem.set_other _ _ n1]; exact Mem.set_other _ _ n2
  have bs' : bs ≠ bd → m'.blocks bs = a1 := fun ne => by
    show (m1.set bd _).blocks bs = _
    rw [Mem.set_other _ _ ne]; exact Mem.set_same _ _ _
  have dal : (m'.blocks bd).alive = (m.blocks bd).alive := by rw [bd', ← al1]; exact same2.1.symm
  have dsz : (m'.blocks bd).size = (m.blocks bd).size := by rw [bd', ← sz1]; exact same2.2.1.symm
  have dbytes : ∀ c, (m'.blocks bd).bytes c =
      if od ≤ c ∧ c < od + n then (m.blocks bs).bytes (os + (c - od)) else (m.blocks bd).bytes c := by
    intro c
    rw [bd']
    simp only [Blk.copyFrom]
    rw [← same2.2.2, by1]
  refine ⟨m', hrun, ?_, ?_, ?_, oth, ?_, ?_, ?_, ?_, ?_, rfl⟩
  · intro off ty t le
    have := ty.width_pos
    have hd : ((m'.blocks bd).alive = true ∧ od + off + ty.width ≤ (m'.blocks bd).size) := ⟨by rw [dal]; exact ald, by omega⟩
    have hs : ((m.blocks bs).alive = true ∧ os + off + ty.width ≤ (m.blocks bs).size) := ⟨als, by omega⟩
    simp only [Mem.read, hd, hs, and_self, ite_true]
    exact Blk.get_congr fun i hi => by
      rw [dbytes, ite_eq_left ⟨by omega, by omega⟩, show os + (od + off + i - od) = os + off + i by omega]
  · intro off ty t out
    have := ty.width_pos
    by_cases hr : (m.blocks bd).alive = true ∧ off + ty.width ≤ (m.blocks bd).size
    · have hr' : (m'.blocks bd).alive = true ∧ off + ty.width ≤ (m'.blocks bd).size := by rw [dal, dsz]; exact hr
      simp only [Mem.read, hr, hr', and_self, ite_true]
      exact Blk.get_congr fun i hi => by rw [dbytes, ite_eq_right (by omega)]
    · have hr' : ¬((m'.blocks bd).alive = true ∧ off + ty.width ≤ (m'.blocks bd).size) := by rw [dal, dsz]; exact hr
      simp only [Mem.read, hr, hr', ite_false]
  · intro b off t ty nb
    by_cases e : b = bs
    · subst e
      simp only [Mem.read, bs' nb, ← same1.1, ← same1.2.1, Blk.get_of_bytes same1.2.2.symm]
    · exact read_of_block_eq (oth b nb e) off t ty
  · intro b
    by_cases e1 : b = bd
    · subst e1; refine ⟨dal, dsz, ?_⟩
      rw [bd']
      show a2.kind = _
      rw [← kd1]; exact Blk.access_kind ha2
    · by_cases e2 : b = bs
      · subst e2
        rw [bs' e1]
        exact ⟨same1.1.symm, same1.2.1.symm, Blk.access_kind ha1⟩
      · rw [oth b e1 e2]; exact ⟨rfl, rfl, rfl⟩
  · refine ⟨bd, od, td, rfl, by rw [dal]; exact ald, ?_⟩
    rw [bd']
    exact cw2
  · intro b off t nb hq
    obtain ⟨_, _, _, e, al, hc⟩ := hq
    cases e
    refine ⟨b, off, t, rfl, ?_⟩
    by_cases e2 : b = bs
    · subst e2; rw [bs' nb]; exact ⟨same1.1 ▸ al, Blk.access_read_keeps ha1 hc⟩
    · rw [oth b nb e2]; exact ⟨al, hc⟩
  · intro b n' r
    by_cases e1 : b = bd
    · subst e1
      unfold Mem.Root
      refine ⟨by rw [dal]; exact r.1, by rw [dsz]; exact r.2.1, ?_⟩
      rw [bd']
      show a2.perms 0 = _
      exact Blk.access_root ha2 (rt1 r.2.2)
    · by_cases e2 : b = bs
      · subst e2
        exact ⟨by rw [bs' e1]; exact same1.1 ▸ r.1, by rw [bs' e1]; exact same1.2.1 ▸ r.2.1,
          by rw [bs' e1]; exact Blk.access_root ha1 r.2.2⟩
      · exact Mem.Root.of_block_eq (oth b e1 e2) r
  · intro b ow
    -- An access to a block reached only through its root changes nothing of it.
    have keep1 : m.Own bs → a1 = m.blocks bs := fun o => Blk.access_rootOnly o.2 ha1
    by_cases e1 : b = bd
    · subst e1
      have m1b : m1.blocks b = m.blocks b := by
        by_cases e : b = bs
        · subst e; exact (Mem.set_same _ _ _).trans (keep1 ow)
        · exact Mem.set_other _ _ e
      have ha2' : (m.blocks b).access td .write = some a2 := by rw [← m1b]; exact ha2
      have := Blk.access_rootOnly ow.2 ha2'
      subst this
      unfold Mem.Own
      refine ⟨by rw [dal]; exact ow.1, ?_⟩
      rw [bd']
      exact ow.2
    · by_cases e2 : b = bs
      · subst e2
        exact Mem.Own.of_block_eq ((bs' e1).trans (keep1 ow)) ow
      · exact Mem.Own.of_block_eq (oth b e1 e2) ow

end TbcHeap
