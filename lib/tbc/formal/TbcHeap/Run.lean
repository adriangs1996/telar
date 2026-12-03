import TbcHeap.Steps

/-!
# Entering a frame, externals and exceptions, one step at a time

What the proofs about `ds::Box<int>` (`TbcHeap/BoxInt.lean`) need beyond `TbcHeap/Steps.lean`: the
memory a function's entry leaves, for any list of locals (`allocLocals_*`, `call_of_accepts`); the step
of a call of an external and the return of its value to the call's destination; and the steps of a
`throw`, of an exception unwinding out of a frame, and of a store to a local.
-/

namespace TbcHeap

open TbcCore (Res)

/-! ## Entry -/

theorem allocLocals_next : ∀ (m : Mem) (ts : List LocalTy) (vs : List Value),
    (m.allocLocals ts vs).1.next = m.next + ts.length
  | _, [], _ => rfl
  | m, t :: ts, vs => by
    simp only [Mem.allocLocals]
    rw [allocLocals_next]
    simp only [Mem.alloc_next, List.length_cons]
    omega

theorem allocLocals_locals : ∀ (m : Mem) (ts : List LocalTy) (vs : List Value),
    (m.allocLocals ts vs).2 = List.range' m.next ts.length
  | _, [], _ => rfl
  | m, t :: ts, vs => by
    simp only [Mem.allocLocals]
    rw [allocLocals_locals]
    simp [List.range'_succ]

/-- The entry changes no block outside the locals it allocates. -/
theorem allocLocals_other : ∀ (m : Mem) (ts : List LocalTy) (vs : List Value) (b : Nat),
    (b < m.next ∨ m.next + ts.length ≤ b) → (m.allocLocals ts vs).1.blocks b = m.blocks b
  | _, [], _, _, _ => rfl
  | m, t :: ts, vs, b, h => by
    simp only [Mem.allocLocals]
    rw [allocLocals_other _ ts vs.tail b (by simp only [Mem.alloc_next, List.length_cons] at h ⊢; omega),
      Mem.alloc_other _ _ (by simp only [List.length_cons] at h; omega)]

/-- Local `i` is block `m.next + i`, holding its argument if it is a parameter. -/
theorem allocLocals_at : ∀ (m : Mem) (ts : List LocalTy) (vs : List Value) (i : Nat) (t : LocalTy),
    ts[i]? = some t → (m.allocLocals ts vs).1.blocks (m.next + i) = t.block vs[i]?
  | _, [], _, _, _, h => by simp at h
  | m, t :: ts, vs, 0, t', h => by
    simp only [List.getElem?_cons_zero, Option.some.injEq] at h
    subst h
    simp only [Mem.allocLocals, Nat.add_zero]
    rw [allocLocals_other _ _ _ _ (Or.inl (by simp)), Mem.alloc_same]
    cases vs <;> rfl
  | m, t :: ts, vs, i + 1, t', h => by
    simp only [List.getElem?_cons_succ] at h
    simp only [Mem.allocLocals]
    have e := allocLocals_at (m.alloc (t.block vs.head?)) ts vs.tail i t' h
    simp only [Mem.alloc_next] at e
    rw [show m.next + (i + 1) = m.next + 1 + i by omega, e]
    cases vs <;> simp

theorem call_of_accepts {f : Func} {m : Mem} {vs : List Value} (k : Nat) (h : f.accepts vs = true) :
    f.call m vs k =
      { mem := (m.allocLocals f.locals vs).1, made := k,
        stack := [{ func := f, locals := List.range' m.next f.locals.length }], status := .running } := by
  simp only [Func.call, Func.enter, h, ite_true, allocLocals_locals]

/-- An argument `f` accepts is a value of its parameter's type. -/
theorem Func.accepts_admits {f : Func} {vs : List Value} {i : Nat} {ty : MemTy} {v : Value} (acc : f.accepts vs = true)
    (hl : f.locals[i]? = some (.val ty)) (hv : vs[i]? = some v) : ty.admits v = true := by
  simp only [Func.accepts, Bool.and_eq_true] at acc
  have mem : (LocalTy.val ty, v) ∈ f.locals.zip vs := List.mem_of_getElem? (List.getElem?_zip_eq_some.2 ⟨hl, hv⟩)
  exact List.all_eq_true.1 acc.2 _ mem

/-- A parameter's block on entry: reached only through its root, of its type's width, holding the
argument. -/
theorem param_block (m : Mem) (ty : MemTy) (v : Value) (b : Nat) (e : m.blocks b = LocalTy.block (.val ty) (some v))
    (adm : ty.admits v = true := by first | (simp [MemTy.admits, TbcCore.IntTy.holds] <;> omega) | assumption) :
    m.Own b ∧ (m.blocks b).size = ty.width ∧ m.read (.ptr b 0 0) ty = some v := by
  refine ⟨⟨by rw [e]; rfl, by rw [e]; rfl⟩, by rw [e]; rfl, ?_⟩
  simp [Mem.read, e, LocalTy.block, Blk.fresh, Blk.get_put_same _ _ _ _ adm]

theorem dead_block (m : Mem) (t : LocalTy) (b : Nat) (e : m.blocks b = LocalTy.block t none) :
    (m.blocks b).alive = false := by
  rw [e]; cases t <;> rfl

/-- What `live` leaves: the new block, reached only through its root, of the local's width; every other
block but the one the local had as it was. -/
theorem live_facts (m : Mem) (b w : Nat) :
    ((m.endBlock b).alloc (Blk.fresh .«local» w)).Own m.next ∧
      (((m.endBlock b).alloc (Blk.fresh .«local» w)).blocks m.next).size = w ∧
      ((m.endBlock b).alloc (Blk.fresh .«local» w)).next = m.next + 1 ∧
      ∀ b', b' ≠ b → b' ≠ m.next → ((m.endBlock b).alloc (Blk.fresh .«local» w)).blocks b' = m.blocks b' := by
  refine ⟨Mem.own_alloc_fresh _ _ _, size_fresh _ _ _, rfl, fun b' n1 n2 => ?_⟩
  rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]

/-! ## Steps -/

section Steps

variable {P : Program} {o : Oracle} {m m' m1 : Mem} {k k' : Nat} {fr : Frame} {more : List Frame}

/-- A call of an external the program does not define: its value, if any, goes back to the frame. -/
theorem step_extern {dest : Option Place} {g : String} {args : List Operand} {e : Extern} {vs : List Value}
    {v : Option Value} (hs : fr.stmt? = some (.call dest g args)) (nf : P.find g = none)
    (he : Extern.ofName g = some e) (ev : m.operands fr args = .ok (m1, vs)) (hr : e.run o k m1 vs = .ok (m', k', v)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m', made := k', stack := fr :: more, status := .ret v } := by
  obtain ⟨blk, hb, hst⟩ := Frame.stmt?_block hs
  simp [Program.step, Program.instr, hb, hst, ev, nf, he, hr]

/-- A call with a destination, back from its callee with a value: the value goes to the destination. -/
theorem step_resume_some {p : Place} {g : String} {args : List Operand} {v : Value}
    (hs : fr.stmt? = some (.call (some p) g args)) (hw : m.write fr p v = .ok m') :
    P.step o { mem := m, made := k, stack := fr :: more, status := .ret (some v) } =
      { mem := m', made := k, stack := fr.next :: more, status := .running } := by
  simp [Program.step, Mem.resume, hs, hw]

theorem step_throw {blk : Block} {e : String} (hb : fr.func.blocks[fr.block]? = some blk)
    (hi : blk.stmts[fr.index]? = none) (ht : blk.term = .throw e) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m, made := k, stack := fr :: more, status := .unwind e } := by
  simp [Program.step, Program.instr, hb, hi, ht]

/-- An exception unwinding into a frame whose block has no unwind label goes on out of it. -/
theorem step_unwind_out {blk : Block} {e : String} (hb : fr.func.blocks[fr.block]? = some blk)
    (hu : blk.unwind = none) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .unwind e } =
      { mem := m.release fr, made := k, stack := more, status := .unwind e } := by
  simp [Program.step, State.unwindInto, hb, hu]

end Steps

/-! ## Operands -/

section Operands

variable {m m' : Mem} {fr : Frame}

theorem operand_const (n : Int) : m.operand fr (.const n) = .ok (m, .int n) := rfl

theorem operand_null : m.operand fr .null = .ok (m, .null) := rfl

theorem int_var {x : Local} {b : Nat} {ty : MemTy} {n : Int} (h : fr.At x b ty) (own : m.Own b)
    (r : m.read (.ptr b 0 0) ty = some (.int n)) : m.int fr (.copy (.var x)) = .ok (m, n) :=
  int_of_operand (operand_var h own r)

/-- A comparison of two operands that change nothing. -/
theorem rvalue_ptrcmp {op : TbcCore.BinOp} {a b : Operand} {p q : Value} {n : Int}
    (ha : m.operand fr a = .ok (m, p)) (hb : m.operand fr b = .ok (m, q)) (hc : m.ptrCmp op p q = .ok n) :
    m.rvalue fr (.ptrcmp op a b) = .ok (m, .int n) := by
  simp only [Mem.rvalue, ha, hb, hc, Res.ok_bind, Res.pure_eq]

theorem rvalue_binop {op : TbcCore.BinOp} {ty : TbcCore.IntTy} {a b : Operand} {x y n : Int}
    (ha : m.int fr a = .ok (m, x)) (hb : m.int fr b = .ok (m, y)) (hc : op.eval ty x y = .ok n) :
    m.rvalue fr (.binop op ty a b) = .ok (m, .int n) := by
  simp only [Mem.rvalue, ha, hb, hc, Res.ok_bind, Res.pure_eq]

theorem rvalue_use {a : Operand} {v : Value} (h : m.operand fr a = .ok (m', v)) : m.rvalue fr (.use a) = .ok (m', v) := h

end Operands

/-- A load of a field through a pointer local: it reads what `read` says, and changes only the
permissions of the field's block. -/
theorem operand_field {m : Mem} {fr : Frame} {r b pb off k : Nat} {t : TbcCore.Tag} {ty : MemTy} {v : Value}
    (h : fr.At r b .ptr) (own : m.Own b) (rd : m.read (.ptr b 0 0) .ptr = some (.ptr pb off t))
    (can : m.CanRead (.ptr pb off t)) (hv : m.read (.ptr pb (off + k) t) ty = some v) :
    ∃ m', m.operand fr (.copy (.«at» r k ty)) = .ok (m', v) ∧ m.load (.ptr pb (off + k) t) ty = .ok (m', v) ∧
      m'.read = m.read ∧ m'.next = m.next ∧ (∀ q, m.CanRead q → m'.CanRead q) ∧
      (∀ b', b' ≠ pb → m'.blocks b' = m.blocks b') := by
  obtain ⟨m', hl, hr, hn, hc, ho⟩ := load_of_read hv (can.move (off + k))
  exact ⟨m', operand_at h own rd (offset_of_read (by rw [hv]; simp)) hl, hl, hr, hn, hc, fun b' ne => ho _ _ _ rfl b' ne⟩

/-- Pointers into live blocks: null is not one. -/
theorem ptrEq_ptr_null {m : Mem} {b off : Nat} {t : TbcCore.Tag} (al : (m.blocks b).alive = true) :
    m.ptrEq (.ptr b off t) .null = .ok false := by
  simp [Mem.ptrEq, al]

theorem ptrEq_null_null {m : Mem} : m.ptrEq .null .null = .ok true := rfl

/-! ## The blocks a frame keeps alive, with what it allocates -/

namespace Confined

variable {N : Nat} {m : Mem} {l : List Nat}

/-- A block a frame allocates, as `malloc` does, joins the blocks it keeps alive. -/
theorem alloc (h : Confined N m l) (a : Blk) : Confined N (m.alloc a) (m.next :: l) := by
  intro b le al
  by_cases e : b = m.next
  · exact e ▸ List.mem_cons_self
  · rw [Mem.alloc_other _ _ e] at al
    exact List.mem_cons_of_mem _ (h b le al)

theorem endBlock (h : Confined N m l) (b : Nat) : Confined N (m.endBlock b) l := by
  intro b' le al
  by_cases e : b' = b
  · subst e; simp [Mem.endBlock] at al
  · rw [Mem.endBlock_other _ e] at al; exact h b' le al

/-- When the frame returns, the only block from `N` on alive is the one it allocated. -/
theorem release_but {fr : Frame} {h0 : Nat} (h : Confined N m (h0 :: fr.locals)) :
    ∀ b, N ≤ b → b ≠ h0 → ((m.release fr).blocks b).alive = false := by
  intro b le ne
  by_cases hb : b ∈ fr.locals
  · exact Mem.release_local m fr hb
  · rw [Mem.release_other m fr hb]
    cases e : (m.blocks b).alive with
    | false => rfl
    | true =>
      rcases List.mem_cons.1 (h b le e) with e' | e'
      · exact absurd e' ne
      · exact absurd e' hb

end Confined

end TbcHeap
