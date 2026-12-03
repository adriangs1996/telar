import TbcHeap.Calls
import TbcHeap.Write

/-!
# One step at a time

What one step of a frame does, as an equation between states, for the statements and terminators
the lowering emits, and what the operands, places and statements of a frame evaluate to when its
locals are reached through their roots (`Mem.Own`). The proofs about lowered functions chain these
equations with `run_add`, and a call with `call_rule`.
-/

namespace TbcHeap

open TbcCore (Res)

/-- Local `x` of the frame is block `b`, a scalar local of type `ty`. -/
def Frame.At (fr : Frame) (x : Local) (b : Nat) (ty : MemTy) : Prop :=
  fr.locals[x]? = some b ∧ fr.func.locals[x]? = some (.val ty)

theorem Frame.At.var {fr : Frame} {x : Local} {b : Nat} {ty : MemTy} (h : fr.At x b ty) :
    fr.var x = .ok (.ptr b 0 0, ty) := by
  simp [Frame.var, h.1, h.2]

/-- A local keeps its block when the frame moves on. -/
theorem Frame.At.next {fr : Frame} {x : Local} {b : Nat} {ty : MemTy} (h : fr.At x b ty) : fr.next.At x b ty := h

theorem Frame.At.jump {fr : Frame} {x : Local} {b : Nat} {ty : MemTy} (h : fr.At x b ty) (l : Label) :
    (fr.jump l).At x b ty := h

section Steps

variable {P : Program} {o : Oracle} {s : State} {m m' : Mem} {k : Nat} {fr fr' : Frame} {more : List Frame}

theorem Frame.stmt?_block {st : Stmt} (hs : fr.stmt? = some st) :
    ∃ blk, fr.func.blocks[fr.block]? = some blk ∧ blk.stmts[fr.index]? = some st := by
  unfold Frame.stmt? at hs
  cases hb : fr.func.blocks[fr.block]? with
  | none => simp [hb] at hs
  | some blk => exact ⟨blk, rfl, by simpa [hb] using hs⟩

theorem run_one : P.run o 1 s = P.step o s := rfl

theorem run_two : P.run o 2 s = P.step o (P.step o s) := rfl

theorem run_three : P.run o 3 s = P.step o (P.step o (P.step o s)) := rfl

/-- A statement but a call. -/
theorem step_stmt {st : Stmt} (hs : fr.stmt? = some st) (nc : ∀ d g a, st ≠ .call d g a)
    (h : m.exec fr st = .ok (m', fr')) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m', made := k, stack := fr' :: more, status := .running } := by
  obtain ⟨blk, hb, hst⟩ := Frame.stmt?_block hs
  cases st with
  | call d g a => exact absurd rfl (nc d g a)
  | _ => simp [Program.step, Program.instr, hb, hst, h]

theorem step_goto {blk : Block} {l : Label} (hb : fr.func.blocks[fr.block]? = some blk)
    (hi : blk.stmts[fr.index]? = none) (ht : blk.term = .goto l) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m, made := k, stack := fr.jump l :: more, status := .running } := by
  simp [Program.step, Program.instr, hb, hi, ht]

theorem step_branch {blk : Block} {c : Operand} {yes no : Label} {n : Int}
    (hb : fr.func.blocks[fr.block]? = some blk) (hi : blk.stmts[fr.index]? = none)
    (ht : blk.term = .branch c yes no) (h : m.int fr c = .ok (m', n)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m', made := k, stack := fr.jump (if n = 0 then no else yes) :: more, status := .running } := by
  simp [Program.step, Program.instr, hb, hi, ht, h]

theorem step_ret {blk : Block} {op : Operand} {v : Value}
    (hb : fr.func.blocks[fr.block]? = some blk) (hi : blk.stmts[fr.index]? = none)
    (ht : blk.term = .ret (some op)) (h : m.operand fr op = .ok (m', v)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m'.release fr, made := k, stack := more, status := .ret (some v) } := by
  simp [Program.step, Program.instr, hb, hi, ht, h]

theorem step_ret_none {blk : Block} (hb : fr.func.blocks[fr.block]? = some blk)
    (hi : blk.stmts[fr.index]? = none) (ht : blk.term = .ret none) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m.release fr, made := k, stack := more, status := .ret none } := by
  simp [Program.step, Program.instr, hb, hi, ht]

theorem step_trap {blk : Block} {r : String} (hb : fr.func.blocks[fr.block]? = some blk)
    (hi : blk.stmts[fr.index]? = none) (ht : blk.term = .trap r) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .running } =
      { mem := m, made := k, stack := fr :: more, status := .trap } := by
  simp [Program.step, Program.instr, hb, hi, ht]

/-- A call without a destination, back from its callee. -/
theorem step_resume {g : String} {args : List Operand} {v : Option Value}
    (hs : fr.stmt? = some (.call none g args)) :
    P.step o { mem := m, made := k, stack := fr :: more, status := .ret v } =
      { mem := m, made := k, stack := fr.next :: more, status := .running } := by
  simp [Program.step, Mem.resume, hs]

end Steps

/-! ## Operands, places and statements -/

section Eval

variable {m m' m1 : Mem} {fr : Frame}

theorem operand_var {x : Local} {b : Nat} {ty : MemTy} {v : Value} (h : fr.At x b ty) (own : m.Own b)
    (r : m.read (.ptr b 0 0) ty = some v) : m.operand fr (.copy (.var x)) = .ok (m, v) := by
  simp only [Mem.operand, Mem.place, h.var, Res.ok_bind, Res.pure_eq, load_own own r]

/-- `p + n` within a live block. -/
theorem offset_in {b off : Nat} {t : TbcCore.Tag} (n : Nat) (al : (m.blocks b).alive = true)
    (le : off + n ≤ (m.blocks b).size) : m.offset (.ptr b off t) n 1 = .ok (.ptr b (off + n) t) := by
  simp only [Mem.offset]
  rw [ite_eq_left ⟨al, by omega, by omega⟩]
  congr
  omega

theorem place_at {r : Local} {b off : Nat} {ty : MemTy} {base q : Value} (h : fr.At r b .ptr) (own : m.Own b)
    (rd : m.read (.ptr b 0 0) .ptr = some base) (hoff : m.offset base off 1 = .ok q) :
    m.place fr (.«at» r off ty) = .ok (m, q, ty) := by
  simp only [Mem.place, h.var, Res.ok_bind, load_own own rd, hoff, Res.pure_eq]

theorem operand_at {r : Local} {b off : Nat} {ty : MemTy} {base q v : Value} (h : fr.At r b .ptr) (own : m.Own b)
    (rd : m.read (.ptr b 0 0) .ptr = some base) (hoff : m.offset base off 1 = .ok q)
    (hl : m.load q ty = .ok (m', v)) : m.operand fr (.copy (.«at» r off ty)) = .ok (m', v) := by
  simp only [Mem.operand, place_at h own rd hoff, Res.ok_bind, hl]

theorem int_of_operand {op : Operand} {n : Int} (h : m.operand fr op = .ok (m', .int n)) :
    m.int fr op = .ok (m', n) := by
  simp only [Mem.int, h, Res.ok_bind]
  rfl

theorem write_var {x : Local} {b : Nat} {ty : MemTy} {v : Value} (h : fr.At x b ty)
    (hs : m.store (.ptr b 0 0) ty v = .ok m') : m.write fr (.var x) v = .ok m' := by
  simp only [Mem.write, Mem.place, h.var, Res.ok_bind, Res.pure_eq, hs]

theorem write_at {r : Local} {b off : Nat} {ty : MemTy} {base q v : Value} (h : fr.At r b .ptr) (own : m.Own b)
    (rd : m.read (.ptr b 0 0) .ptr = some base) (hoff : m.offset base off 1 = .ok q)
    (hs : m.store q ty v = .ok m') : m.write fr (.«at» r off ty) v = .ok m' := by
  simp only [Mem.write, place_at h own rd hoff, Res.ok_bind, hs]

theorem exec_assign {p : Place} {rv : Rvalue} {v : Value} (hr : m.rvalue fr rv = .ok (m1, v))
    (hw : m1.write fr p v = .ok m') : m.exec fr (.assign p rv) = .ok (m', fr.next) := by
  simp only [Mem.exec, hr, Res.ok_bind, hw, Res.pure_eq]

theorem exec_kill {p : Place} {q : Value} {ty : MemTy} (hp : m.place fr p = .ok (m1, q, ty))
    (hk : m1.kill q ty = .ok m') : m.exec fr (.kill p) = .ok (m', fr.next) := by
  simp only [Mem.exec, hp, Res.ok_bind, hk, Res.pure_eq]

theorem exec_live {x : Local} {b : Nat} {t : LocalTy} (h1 : fr.locals[x]? = some b) (h2 : fr.func.locals[x]? = some t) :
    m.exec fr (.live x) = .ok ((m.endBlock b).alloc (Blk.fresh .«local» t.size), { fr with locals := fr.locals.set x m.next }.next) := by
  simp [Mem.exec, h1, h2]

/-- `&p->field`, `p + n`, of a pointer local. -/
theorem rvalue_offset {y : Local} {b : Nat} {base q : Value} {n : Int} (h : fr.At y b .ptr) (own : m.Own b)
    (rd : m.read (.ptr b 0 0) .ptr = some base) (hoff : m.offset base n 1 = .ok q) :
    m.rvalue fr (.offset (.copy (.var y)) (.const n) 1) = .ok (m, q) := by
  have e : m.rvalue fr (.offset (.copy (.var y)) (.const n) 1) = (do
      let (m, p) ← m.operand fr (.copy (.var y))
      let (m, i) ← m.int fr (.const n)
      let q ← m.offset p i 1
      pure (m, q)) := rfl
  rw [e, operand_var h own rd]
  simp [Mem.int, Mem.operand, hoff]

theorem rvalue_const {n : Int} : m.rvalue fr (.use (.const n)) = .ok (m, .int n) := rfl

/-! ## Entry -/

/-- A parameter's block is alive and reached only through its root. -/
theorem own_param (m : Mem) (ty : MemTy) (v : Value) : (m.alloc (LocalTy.block (.val ty) (some v))).Own m.next := by
  refine ⟨by simp [Mem.alloc_same, LocalTy.block, Blk.fresh], ?_⟩
  rw [Mem.alloc_same]
  rfl

theorem size_param (m : Mem) (ty : MemTy) (v : Value) :
    ((m.alloc (LocalTy.block (.val ty) (some v))).blocks m.next).size = ty.width := by
  simp [Mem.alloc_same, LocalTy.block, Blk.fresh]

/-- Any other local's block is dead until a `live` of it. -/
theorem dead_local (m : Mem) (t : LocalTy) : ((m.alloc (LocalTy.block t none)).blocks m.next).alive = false := by
  cases t <;> simp [Mem.alloc_same, LocalTy.block]

theorem size_fresh (m : Mem) (kind : BlockKind) (n : Nat) : ((m.alloc (Blk.fresh kind n)).blocks m.next).size = n := by
  simp [Mem.alloc_same, Blk.fresh]

end Eval

/-! ## The blocks a frame keeps alive -/

/-- Every block from `N` on that is alive is one of `locals`: from `N` on, a frame has nothing alive
but its locals. -/
def Confined (N : Nat) (m : Mem) (locals : List Nat) : Prop :=
  ∀ b, N ≤ b → (m.blocks b).alive = true → b ∈ locals

namespace Confined

variable {N : Nat} {m m' : Mem} {l : List Nat}

/-- A frame entered at `N` in a fresh memory, whose locals are every block allocated since. -/
theorem of_fresh (fresh : m.Fresh) (h : ∀ b, N ≤ b → b < m.next → b ∈ l) : Confined N m l := by
  intro b le al
  by_cases lt : b < m.next
  · exact h b le lt
  · rw [fresh b (by omega)] at al; cases al

theorem of_alive (h : Confined N m l) (e : ∀ b, (m'.blocks b).alive = (m.blocks b).alive) : Confined N m' l :=
  fun b le al => h b le (by rw [← e b]; exact al)

theorem of_blocks (h : Confined N m l) (e : ∀ b, (m'.blocks b).alive = true → m'.blocks b = m.blocks b) :
    Confined N m' l :=
  fun b le al => h b le (by rw [← e b al]; exact al)

/-- A call that brings no block below `N'` back to life and leaves every block from `N'` dead. -/
theorem call {N' : Nat} {p : Value} {n : Nat} (h : Confined N m l) (k : Keeps N' m m' p n) (d : m'.DeadFrom N') :
    Confined N m' l := by
  intro b le al
  by_cases lt : b < N'
  · cases hm : (m.blocks b).alive with
    | true => exact h b le hm
    | false => rw [k.dead b lt hm] at al; cases al
  · rw [d b (by omega)] at al; cases al

/-- `live x` ends the block local `x` had and begins a new one, at `next`, which the local now has. -/
theorem live {x b : Nat} (h : Confined N m l) (hx : l[x]? = some b) (a : Blk) :
    Confined N ((m.endBlock b).alloc a) (l.set x m.next) := by
  intro b' le al
  have lt : x < l.length := by
    rcases Nat.lt_or_ge x l.length with lt | ge
    · exact lt
    · rw [List.getElem?_eq_none ge] at hx; cases hx
  by_cases e : b' = m.next
  · subst e
    exact List.mem_iff_getElem?.2 ⟨x, List.getElem?_set_self lt⟩
  · rw [Mem.alloc_other _ _ (by simpa using e)] at al
    by_cases e2 : b' = b
    · subst e2; simp [Mem.endBlock] at al
    · rw [Mem.endBlock_other _ e2] at al
      obtain ⟨i, hi⟩ := List.mem_iff_getElem?.1 (h b' le al)
      refine List.mem_iff_getElem?.2 ⟨i, ?_⟩
      have ne : x ≠ i := fun e => by subst e; rw [hx] at hi; exact e2 (Option.some.inj hi).symm
      rw [List.getElem?_set_ne ne]; exact hi

/-- When the frame returns, every block from `N` on is dead. -/
theorem release {fr : Frame} (h : Confined N m fr.locals) : (m.release fr).DeadFrom N := by
  intro b le
  by_cases hb : b ∈ fr.locals
  · exact Mem.release_local m fr hb
  · rw [Mem.release_other m fr hb]
    cases e : (m.blocks b).alive with
    | false => rfl
    | true => exact absurd (h b le e) hb

end Confined

/-- What a call from `m` that writes only the `n` bytes at `p` leaves in `m'`: the rest as it was,
up to permissions (`Keeps`); `p`'s tag still able to write; `m'` fresh; and the call's locals, from
`m.next` on, dead again, `m'` allocating no block below `m.next`. -/
structure Writes (m m' : Mem) (p : Value) (n : Nat) : Prop where
  keeps : Keeps m.next m m' p n
  write : m'.CanWrite p
  fresh : m'.Fresh
  next : m.next ≤ m'.next
  dead : m'.DeadFrom m.next

end TbcHeap
