import TbcHeap.MapBits

/-!
# `ds::Map`'s lookups

`locate(key, hash)`, run to its end: from a `Map` that keeps its invariants, the loop over groups
loads each group of the key's probe, compares the keys of the slots `match` reports, and stops at the
key's slot or at a group with an empty slot, as `TbcDs.MapM.locate` does with the fuel
`TbcDs.MapM.locate_ends` gives; `find` and `contains` over it.

The run follows the model: the loop over groups by induction on the model's fuel
(`LocateProof.outer`), the loop over the ranks `match` reports by induction on how many are left
(`LocateProof.inner`), each stretch of blocks a lemma that hands the rest of the run to a
continuation. The frame changes nothing below itself but its locals (`LoadFrame.LInv`), and no run
changes the globals (`LoadFrame.run_globals`), so the run ends with the `Map` it started with.
-/

namespace TbcHeap.LoadFrame

open TbcCore (Res)

/-- A local's block in a list of blocks `set` changed elsewhere since `h` said where it is. -/
syntax "lget " term : tactic
macro_rules
  | `(tactic| lget $h) => `(tactic| (simp (disch := decide) only [List.getElem?_set_ne]; exact $h))

/-! ## No step changes the globals

The `Map` names `empty_group` through `Mem.globals`, which a load, a store, an allocation and a
call leave as they were: what a run ends in names the global as its start did. -/

section Globals

variable {P : Program} {o : Oracle} {fr : Frame} {m m' : Mem}

private theorem locate_gl_load {p : Value} {ty : MemTy} {v : Value} (h : m.load p ty = .ok (m', v)) :
    m'.globals = m.globals := by
  unfold Mem.load at h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  rfl

private theorem locate_gl_store {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    m'.globals = m.globals := by
  unfold Mem.store at h
  split at h
  · obtain ⟨_, -, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases pure_ok h
    rfl
  · cases h

private theorem locate_gl_kill {p : Value} {ty : MemTy} (h : m.kill p ty = .ok m') : m'.globals = m.globals := by
  unfold Mem.kill at h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  cases pure_ok h
  rfl

private theorem locate_gl_place {p : Place} {ptr : Value} {ty : MemTy} (h : m.place fr p = .ok (m', ptr, ty)) :
    m'.globals = m.globals := by
  cases p with
  | var x =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | «at» r off ty =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    obtain ⟨⟨m1, base⟩, h1, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact locate_gl_load h1

private theorem locate_gl_operand {op : Operand} {v : Value} (h : m.operand fr op = .ok (m', v)) :
    m'.globals = m.globals := by
  cases op with
  | copy p =>
    unfold Mem.operand at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    exact (locate_gl_load h).trans (locate_gl_place h1)
  | addr x =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | global g =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | _ => cases (Prod.mk.inj (pure_ok h)).1; rfl

private theorem locate_gl_int {op : Operand} {n : Int} (h : m.int fr op = .ok (m', n)) : m'.globals = m.globals := by
  unfold Mem.int at h
  obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
  cases v with
  | int _ => cases (Prod.mk.inj (pure_ok h)).1; exact locate_gl_operand h1
  | _ => cases h

private theorem locate_gl_operands {ops : List Operand} {vs : List Value} (h : m.operands fr ops = .ok (m', vs)) :
    m'.globals = m.globals := by
  induction ops generalizing m vs with
  | nil => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | cons op ops ih =>
    unfold Mem.operands at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, vs'⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (ih h2).trans (locate_gl_operand h1)

private theorem locate_gl_rvalue {rv : Rvalue} {v : Value} (h : m.rvalue fr rv = .ok (m', v)) :
    m'.globals = m.globals := by
  cases rv with
  | use op => exact locate_gl_operand h
  | cast ty a =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact locate_gl_int h1
  | offset a i scale =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_int h2).trans (locate_gl_operand h1)
  | ptrcmp op a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_operand h2).trans (locate_gl_operand h1)
  | bitop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_int h2).trans (locate_gl_int h1)
  | count op ty a f =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_int h2).trans (locate_gl_int h1)
  | binop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_int h2).trans (locate_gl_int h1)
  | shift op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_int h2).trans (locate_gl_int h1)

private theorem locate_gl_write {p : Place} {v : Value} (h : m.write fr p v = .ok m') : m'.globals = m.globals := by
  unfold Mem.write at h
  obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
  exact (locate_gl_store h).trans (locate_gl_place h1)

private theorem locate_gl_exec {st : Stmt} {fr' : Frame} (h : m.exec fr st = .ok (m', fr')) : m'.globals = m.globals := by
  cases st with
  | assign p rv =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_write h2).trans (locate_gl_rvalue h1)
  | kill p =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (locate_gl_kill h2).trans (locate_gl_place h1)
  | live x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  | dead x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  | call => cases h

private theorem locate_gl_allocLocals : ∀ (m : Mem) (ts : List LocalTy) (vs : List Value),
    (m.allocLocals ts vs).1.globals = m.globals
  | _, [], _ => rfl
  | m, t :: ts, vs => (locate_gl_allocLocals (m.alloc (t.block vs.head?)) ts vs.tail).trans rfl

private theorem locate_gl_enter {f : Func} {vs : List Value} {fr' : Frame} (h : f.enter m vs = .ok (m', fr')) :
    m'.globals = m.globals := by
  unfold Func.enter at h
  split at h
  · cases (Prod.mk.inj (Res.ok.inj h)).1
    exact locate_gl_allocLocals _ _ _
  · cases h

private theorem locate_gl_extern {k : Nat} {e : Extern} {vs : List Value} {k' : Nat} {v : Option Value}
    (h : e.run o k m vs = .ok (m', k', v)) : m'.globals = m.globals := by
  unfold Extern.run at h
  split at h
  · split at h
    · split at h
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  · split at h
    · split at h
      · split at h
        · obtain ⟨m1, h1, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          have := locate_gl_store h1
          exact this
        · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
  · split at h
    · obtain ⟨a, ha, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨_, -, h⟩ := bind_ok h
      obtain ⟨_, -, h⟩ := bind_ok h
      split at h
      · cases h
      · obtain ⟨_, -, h⟩ := bind_ok h
        obtain ⟨_, -, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨_, -, h⟩ := bind_ok h
      obtain ⟨_, -, h⟩ := bind_ok h
      obtain ⟨_, -, h⟩ := bind_ok h
      obtain ⟨_, -, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨_, -, h⟩ := bind_ok h
      obtain ⟨_, -, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · cases h

private theorem locate_gl_instr {k k' : Nat} {top : List Frame} {st : Status}
    (h : P.instr o m k fr = .ok (m', k', top, st)) : m'.globals = m.globals := by
  unfold Program.instr at h
  split at h
  · cases h
  · split at h
    · obtain ⟨⟨m1, vs⟩, h1, h⟩ := bind_ok h
      dsimp only at h
      split at h
      · obtain ⟨⟨m2, callee⟩, h2, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact (locate_gl_enter h2).trans (locate_gl_operands h1)
      · split at h
        · obtain ⟨⟨m2, k2, v⟩, h2, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          exact (locate_gl_extern h2).trans (locate_gl_operands h1)
        · cases h
    · obtain ⟨⟨m1, fr1⟩, h1, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact locate_gl_exec h1
    · split at h
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · obtain ⟨⟨m1, n⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact locate_gl_int h1
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        have := locate_gl_operand h1
        exact this
      · cases h
      · cases h
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · split at h
        · cases (Prod.mk.inj (pure_ok h)).1; rfl
        · cases h

private theorem locate_gl_resume {v : Option Value} (h : m.resume fr v = .ok m') : m'.globals = m.globals := by
  unfold Mem.resume at h
  split at h
  · split at h
    · exact locate_gl_write h
    · cases h
  · cases h; rfl
  · cases h

private theorem locate_gl_step (s : State) : (P.step o s).mem.globals = s.mem.globals := by
  obtain ⟨mem, made, stack, status⟩ := s
  unfold Program.step
  cases status with
  | running =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only
      split
      · rename_i h; exact locate_gl_instr h
      · rfl
      · rfl
  | ret v =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only
      split
      · rename_i h; exact locate_gl_resume h
      · rfl
      · rfl
  | unwind e =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only [State.unwindInto]
      split <;> rfl
  | trap => rfl
  | ub => rfl

/-- No run changes the globals. -/
theorem run_globals : ∀ (n : Nat) (s : State), (P.run o n s).mem.globals = s.mem.globals
  | 0, _ => rfl
  | n + 1, s => (run_globals n (P.step o s)).trans (locate_gl_step s)

theorem call_globals {f : Func} (vs : List Value) (k : Nat) : (f.call m vs k).mem.globals = m.globals := by
  unfold Func.call
  split
  · rename_i h; exact locate_gl_enter h
  · rfl
  · rfl

end Globals

/-! ## A frame that only loads

A frame of `f` whose run changes nothing below it but its own locals (`Inv [] (fun _ => False)`),
stepped in continuation-passing style: each lemma takes the rest of the run from the state after its
statement. `σ` says, for each live local, what the cells of its block read. -/

section Frame

/-- What a live local's block reads: offsets, types and values. -/
abbrev Cells := List (Nat × MemTy × Value)

/-- A frame of `f` at block `b`, statement `i`, its locals `L`. -/
abbrev LF (f : Func) (L : List Nat) (b i : Nat) : Frame := { func := f, locals := L, block := b, index := i, exn := none }

/-- That frame alone on the stack, running. -/
abbrev LS (m : Mem) (k : Nat) (fr : Frame) : State := { mem := m, made := k, stack := [fr], status := .running }

/-- Every run from `s` ends, as `post` says. -/
def LFin (P : Program) (o : Oracle) (s : State) (post : Outcome → Mem → Prop) : Prop :=
  ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem

theorem LFin.of_run {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} {n : Nat}
    (h : P.run o n s = s') (f : LFin P o s' post) : LFin P o s post := by
  obtain ⟨a, r, e, p⟩ := f
  exact ⟨n + a, r, by rw [run_add, h]; exact e, by rw [run_add, h]; exact p⟩

theorem LFin.of_step {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop}
    (h : P.step o s = s') (f : LFin P o s' post) : LFin P o s post := LFin.of_run (n := 1) h f

theorem LFin.mono {P : Program} {o : Oracle} {s : State} {post post' : Outcome → Mem → Prop} (f : LFin P o s post)
    (h : ∀ r m', post r m' → post' r m') : LFin P o s post' := by
  obtain ⟨n, r, e, p⟩ := f
  exact ⟨n, r, e, h _ _ p⟩

theorem rvalue_shift' {m m1 m2 : Mem} {fr : Frame} {op : ShiftOp} {ty : TbcCore.IntTy} {a b : Operand} {x y n : Int}
    (ha : m.int fr a = .ok (m1, x)) (hb : m1.int fr b = .ok (m2, y)) (hc : op.eval ty x y = .ok n) :
    m.rvalue fr (.shift op ty a b) = .ok (m2, .int n) := by
  simp only [Mem.rvalue, ha, hb, hc, Res.ok_bind, Res.pure_eq]

/-- `σ` with local `x` mapped to `w`. -/
def lupd (σ : Nat → Option Cells) (x : Nat) (w : Option Cells) : Nat → Option Cells :=
  fun y => if y = x then w else σ y

@[simp] theorem lupd_self (σ : Nat → Option Cells) (x : Nat) (w : Option Cells) : lupd σ x w x = w := by
  simp [lupd]

theorem lupd_ne (σ : Nat → Option Cells) {x y : Nat} (w : Option Cells) (h : y ≠ x) : lupd σ x w y = σ y := by
  simp [lupd, h]

/-- Each local that `σ` maps to cells is live: its block, reached only through its root, of the
local's size, reads them. -/
def LEnv (f : Func) (m : Mem) (L : List Nat) (σ : Nat → Option Cells) : Prop :=
  ∀ x cs, σ x = some cs → ∃ c t, L[x]? = some c ∧ f.locals[x]? = some t ∧ m.Own c ∧ (m.blocks c).size = t.size ∧
    ∀ cl ∈ cs, m.read (.ptr c cl.1 0) cl.2.1 = some cl.2.2

/-- No two locals share a block. -/
def LInj (L : List Nat) : Prop := ∀ x y c : Nat, L[x]? = some c → L[y]? = some c → x = y

/-- The frame of `f` entered from `m0`, now in `m`: it changed nothing below `m0.next`, its locals are
apart, and `σ` holds of them. -/
structure LInv (f : Func) (m0 m : Mem) (L : List Nat) (σ : Nat → Option Cells) : Prop where
  inv : Inv [] (fun _ => False) m0 m L
  inj : LInj L
  len : L.length = f.locals.length
  env : LEnv f m L σ
  gl : m.globals = m0.globals

variable {f : Func} {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {σ : Nat → Option Cells}
  {b i : Nat} {post : Outcome → Mem → Prop}

namespace LInv

theorem read0 (I : LInv f m0 m L σ) {c : Nat} (lt : c < m0.next) (off : Nat) (t : TbcCore.Tag) (ty : MemTy) :
    m.read (.ptr c off t) ty = m0.read (.ptr c off t) ty :=
  I.inv.keeps.read c off t ty lt id (by simp)

theorem own0 (I : LInv f m0 m L σ) {c : Nat} (lt : c < m0.next) (h : m0.Own c) : m.Own c :=
  I.inv.keeps.owned c lt id h

theorem size0 (I : LInv f m0 m L σ) {c : Nat} (lt : c < m0.next) (h : m0.Own c) :
    (m.blocks c).size = (m0.blocks c).size :=
  (I.inv.keeps.root c _ lt id h.root).2.1

theorem lt_of_mem (I : LInv f m0 m L σ) {x c : Nat} (h : L[x]? = some c) : c < m.next :=
  I.inv.below c (List.mem_of_getElem? h)

theorem ge_of_mem (I : LInv f m0 m L σ) {x c : Nat} (h : L[x]? = some c) : m0.next ≤ c :=
  I.inv.above c (List.mem_of_getElem? h)

/-- A cell a local's block reads. -/
theorem cell (I : LInv f m0 m L σ) {x c : Nat} {cs : Cells} (h0 : L[x]? = some c) (hx : σ x = some cs)
    {cl : Nat × MemTy × Value} (hc : cl ∈ cs) : m.read (.ptr c cl.1 0) cl.2.1 = some cl.2.2 ∧ m.Own c := by
  obtain ⟨c', t, h1, -, own, -, rd⟩ := I.env x cs hx
  rw [h0] at h1
  cases h1
  exact ⟨rd cl hc, own⟩

theorem opv (I : LInv f m0 m L σ) {x : Nat} {cs : Cells} {ty : MemTy} {v : Value} (hx : σ x = some cs)
    (hc : (0, ty, v) ∈ cs) (ht : f.locals[x]? = some (.val ty)) : m.operand (LF f L b i) (.copy (.var x)) = .ok (m, v) := by
  obtain ⟨c, t, h0, -, own, -, rd⟩ := I.env x cs hx
  exact operand_var ⟨h0, ht⟩ own (rd _ hc)

theorem intv (I : LInv f m0 m L σ) {x : Nat} {cs : Cells} {ty : MemTy} {n : Int} (hx : σ x = some cs)
    (hc : (0, ty, .int n) ∈ cs) (ht : f.locals[x]? = some (.val ty)) : m.int (LF f L b i) (.copy (.var x)) = .ok (m, n) :=
  int_of_operand (I.opv hx hc ht)

theorem opv1 (I : LInv f m0 m L σ) {x : Nat} {ty : MemTy} {v : Value} (hx : σ x = some [(0, ty, v)])
    (ht : f.locals[x]? = some (.val ty)) : m.operand (LF f L b i) (.copy (.var x)) = .ok (m, v) :=
  I.opv hx (List.mem_singleton_self _) ht

theorem intv1 (I : LInv f m0 m L σ) {x : Nat} {ty : MemTy} {n : Int} (hx : σ x = some [(0, ty, .int n)])
    (ht : f.locals[x]? = some (.val ty)) : m.int (LF f L b i) (.copy (.var x)) = .ok (m, n) :=
  I.intv hx (List.mem_singleton_self _) ht

/-- A field through a pointer local, into a block reached only through its root. -/
theorem opat (I : LInv f m0 m L σ) {y : Nat} {cs : Cells} {c o' off : Nat} {ty : MemTy} {v : Value} (hy : σ y = some cs)
    (hc : (0, .ptr, .ptr c o' 0) ∈ cs) (ht : f.locals[y]? = some (.val .ptr)) (own : m.Own c)
    (hr : m.read (.ptr c (o' + off) 0) ty = some v) : m.operand (LF f L b i) (.copy (.«at» y off ty)) = .ok (m, v) := by
  obtain ⟨cy, t, h0, -, owny, -, rd⟩ := I.env y cs hy
  exact operand_at ⟨h0, ht⟩ owny (rd _ hc) (offset_of_read (by rw [hr]; simp)) (load_own own hr)

theorem addr {x c : Nat} (h0 : L[x]? = some c) : m.operand (LF f L b i) (.addr x) = .ok (m, .ptr c 0 0) := by
  simp [Mem.operand, h0]; rfl

end LInv

theorem LInj.set {L : List Nat} (h : LInj L) {n : Nat} (hn : ∀ c ∈ L, c < n) (x : Nat) : LInj (L.set x n) := by
  intro y z c hy hz
  by_cases ey : x = y
  · by_cases ez : x = z
    · rw [← ey, ← ez]
    · rw [List.getElem?_set_ne ez] at hz
      rw [ey, List.getElem?_set] at hy
      simp only [ite_true] at hy
      split at hy
      · cases hy; exact absurd (hn _ (List.mem_of_getElem? hz)) (Nat.lt_irrefl _)
      · cases hy
  · rw [List.getElem?_set_ne ey] at hy
    by_cases ez : x = z
    · rw [ez, List.getElem?_set] at hz
      simp only [ite_true] at hz
      split at hz
      · cases hz; exact absurd (hn _ (List.mem_of_getElem? hy)) (Nat.lt_irrefl _)
      · cases hz
    · rw [List.getElem?_set_ne ez] at hz
      exact h y z c hy hz

namespace LInv

/-- `live x`: a fresh block at `m.next`, which `σ` maps to no cell yet. -/
theorem live (I : LInv f m0 m L σ) {x : Nat} {t : LocalTy} (hs : (LF f L b i).stmt? = some (.live x))
    (ht : f.locals[x]? = some t)
    (K : ∀ m', LInv f m0 m' (L.set x m.next) (lupd σ x (some [])) → (L.set x m.next)[x]? = some m.next →
      LFin P o (LS m' k (LF f (L.set x m.next) b (i + 1))) post) :
    LFin P o (LS m k (LF f L b i)) post := by
  have hlt : x < L.length := by
    rw [I.len]
    rcases Nat.lt_or_ge x f.locals.length with lt | ge
    · exact lt
    · rw [List.getElem?_eq_none ge] at ht; cases ht
  obtain ⟨b0, h0⟩ : ∃ b0, L[x]? = some b0 := ⟨L[x], List.getElem?_eq_getElem hlt⟩
  have st := step_stmt (P := P) (o := o) (k := k) (more := []) (m := m) hs (by simp) (exec_live h0 ht)
  refine LFin.of_step st (K _ ⟨I.inv.live h0 _, I.inj.set (fun c hc => I.inv.below c hc) x, by simp [I.len], ?_, I.gl⟩
    (List.getElem?_set_self hlt))
  intro y cs hy
  by_cases e : y = x
  · subst e
    simp only [lupd_self, Option.some.injEq] at hy
    subst hy
    exact ⟨m.next, t, List.getElem?_set_self hlt, ht, Mem.own_alloc_fresh _ _ _, size_fresh _ _ _, by simp⟩
  · rw [lupd_ne _ _ e] at hy
    obtain ⟨c, t', h1, h2, own, sz, rd⟩ := I.env y cs hy
    have ne0 : c ≠ b0 := fun ec => e (I.inj y x c h1 (ec ▸ h0))
    have ne1 : c ≠ m.next := Nat.ne_of_lt (I.lt_of_mem h1)
    have eb : ((m.endBlock b0).alloc (Blk.fresh .«local» t.size)).blocks c = m.blocks c := by
      rw [Mem.alloc_other _ _ (by simpa using ne1), Mem.endBlock_other _ ne0]
    refine ⟨c, t', by rw [List.getElem?_set_ne (Ne.symm e)]; exact h1, h2, Mem.Own.of_block_eq eb own, by rw [eb]; exact sz,
      fun cl hc => by rw [read_of_block_eq eb]; exact rd cl hc⟩

/-- A store into a live scalar local `x`, whose block is `c`: `σ` maps it to the value. -/
theorem store (I : LInv f m0 m L σ) {x c : Nat} {ty : MemTy} {v : Value} {cs : Cells} (hx : σ x = some cs)
    (h0 : L[x]? = some c) (ht : f.locals[x]? = some (.val ty)) (adm : ty.admits v = true) :
    ∃ m', m.write (LF f L b i) (.var x) v = .ok m' ∧ LInv f m0 m' L (lupd σ x (some [(0, ty, v)])) := by
  obtain ⟨c', t, h1, h2, own, sz, -⟩ := I.env x cs hx
  rw [h0] at h1; cases h1
  rw [ht] at h2; cases h2
  obtain ⟨m', hw, val, oth, nx, fr, al⟩ := Slot.store (fr := LF f L b i) ⟨⟨h0, ht⟩, own, sz⟩ adm
  have hc0 := I.ge_of_mem h0
  refine ⟨m', hw, ⟨I.inv.local_ (fun c' lt => oth c' (by omega)) (fr I.inv.fresh) al (Nat.le_of_eq nx.symm), I.inj, I.len,
    ?_, ?_⟩⟩
  · intro y cs' hy
    by_cases e : y = x
    · subst e
      simp only [lupd_self, Option.some.injEq] at hy
      subst hy
      exact ⟨c, .val ty, h0, ht, val.own, val.size, by simpa using val.read⟩
    · rw [lupd_ne _ _ e] at hy
      obtain ⟨c2, t', h1, h2, own2, sz2, rd2⟩ := I.env y cs' hy
      have ne : c2 ≠ c := fun ec => e (I.inj y x c2 h1 (ec ▸ h0))
      have eb := oth c2 ne
      exact ⟨c2, t', h1, h2, Mem.Own.of_block_eq eb own2, by rw [eb]; exact sz2,
        fun cl hc => by rw [read_of_block_eq eb]; exact rd2 cl hc⟩
  · rw [← I.gl]; exact locate_gl_write hw

/-- `x = rv`, `rv` changing nothing. -/
theorem assign (I : LInv f m0 m L σ) {x : Nat} {rv : Rvalue} {ty : MemTy} {v : Value}
    (hs : (LF f L b i).stmt? = some (.assign (.var x) rv)) (hx' : (σ x).isSome = true) (ht : f.locals[x]? = some (.val ty))
    (hr : m.rvalue (LF f L b i) rv = .ok (m, v)) (adm : ty.admits v = true)
    (K : ∀ m', LInv f m0 m' L (lupd σ x (some [(0, ty, v)])) → LFin P o (LS m' k (LF f L b (i + 1))) post) :
    LFin P o (LS m k (LF f L b i)) post := by
  obtain ⟨cs, hx⟩ := Option.isSome_iff_exists.mp hx'
  obtain ⟨c, t, h0, -, -, -, -⟩ := I.env x cs hx
  obtain ⟨m', hw, I'⟩ := I.store (b := b) (i := i) hx h0 ht adm
  exact LFin.of_step (step_stmt (P := P) (o := o) (k := k) (more := []) hs (by simp) (exec_assign hr hw)) (K m' I')

/-- `dead x`: the block ends. -/
theorem dead (I : LInv f m0 m L σ) {x c : Nat} (hs : (LF f L b i).stmt? = some (.dead x)) (h0 : L[x]? = some c)
    (K : LInv f m0 (m.endBlock c) L (lupd σ x none) → LFin P o (LS (m.endBlock c) k (LF f L b (i + 1))) post) :
    LFin P o (LS m k (LF f L b i)) post := by
  refine LFin.of_step (step_stmt (P := P) (o := o) (k := k) (more := []) hs (by simp) (by simp only [Mem.exec, h0]; rfl)) (K ⟨?_, I.inj, I.len, ?_, I.gl⟩)
  · have hb : m0.next ≤ c := I.ge_of_mem h0
    exact I.inv.call' (KeepsOut.of_eq fun c' lt => Mem.endBlock_other _ (by omega))
      (fun c' _ d => by by_cases e : c' = c <;> simp [Mem.endBlock, e, d])
      (fun c' le => by have := I.inv.fresh c' le; by_cases e : c' = c <;> simp [Mem.endBlock, e, this])
      (I.inv.fresh.endBlock _) (Nat.le_refl _)
  · intro y cs hy
    by_cases e : y = x
    · subst e; simp at hy
    · rw [lupd_ne _ _ e] at hy
      obtain ⟨c2, t', h1, h2, own2, sz2, rd2⟩ := I.env y cs hy
      have ne : c2 ≠ c := fun ec => e (I.inj y x c2 h1 (ec ▸ h0))
      have eb := Mem.endBlock_other m ne
      exact ⟨c2, t', h1, h2, Mem.Own.of_block_eq eb own2, by rw [eb]; exact sz2,
        fun cl hc => by rw [read_of_block_eq eb]; exact rd2 cl hc⟩

/-- A call of a function that only loads and returns `U` into the live scalar local `x`. -/
theorem callv (I : LInv f m0 m L σ) {x : Nat} {g : String} {args : List Operand} {vs : List Value} {fn : Func}
    {pre : Mem → List Value → Prop} {post' : Mem → List Value → Outcome → Mem → Prop} {ty : MemTy} {U : Value}
    (hs : (LF f L b i).stmt? = some (.call (some (.var x)) g args)) (hx' : (σ x).isSome = true)
    (ht : f.locals[x]? = some (.val ty))
    (ev : m.operands (LF f L b i) args = .ok (m, vs)) (found : P.find g = some fn) (spec : Triple P fn pre post')
    (hpre : pre m vs) (hpost : ∀ r m', post' m vs r m' → r = .ret (some U) ∧ Loads m m') (adm : ty.admits U = true)
    (K : ∀ m' k', LInv f m0 m' L (lupd σ x (some [(0, ty, U)])) → LFin P o (LS m' k' (LF f L b (i + 1))) post) :
    LFin P o (LS m k (LF f L b i)) post := by
  obtain ⟨cs, hx⟩ := Option.isSome_iff_exists.mp hx'
  obtain ⟨n, r, m2, hp, ha⟩ := call_rule (o := o) (s := LS m k (LF f L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, ld⟩ := hpost r m2 hp
  have hg : m2.globals = m.globals := by
    have := run_globals (P := P) (o := o) n (LS m k (LF f L b i)); rw [ha.1] at this; exact this
  obtain ⟨k2, hs2⟩ := ha.ret_ex
  have I2 : LInv f m0 m2 L σ := by
    refine ⟨I.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next, I.inj, I.len, ?_, hg.trans I.gl⟩
    intro y cs' hy
    obtain ⟨c2, t', h1, h2, own2, sz2, rd2⟩ := I.env y cs' hy
    have lt := I.lt_of_mem h1
    exact ⟨c2, t', h1, h2, ld.own c2 lt own2, (ld.root c2 _ lt own2.root).2.1.trans sz2,
      fun cl hc => by rw [ld.read _ _ _ _ lt]; exact rd2 cl hc⟩
  obtain ⟨c, -, h0, -, -, -, -⟩ := I.env x cs hx
  obtain ⟨m3, hw, I3⟩ := I2.store (b := b) (i := i) hx h0 ht adm
  exact LFin.of_run hs2 (LFin.of_step (step_resume_some hs hw) (K m3 k2 I3))

/-- A call that only loads and returns into the live scalar local `x` a value its postcondition
describes by `Q`. -/
theorem callvQ (I : LInv f m0 m L σ) {x : Nat} {g : String} {args : List Operand} {vs : List Value} {fn : Func}
    {pre : Mem → List Value → Prop} {post' : Mem → List Value → Outcome → Mem → Prop} {ty : MemTy} {Q : Value → Prop}
    (hs : (LF f L b i).stmt? = some (.call (some (.var x)) g args)) (hx' : (σ x).isSome = true)
    (ht : f.locals[x]? = some (.val ty))
    (ev : m.operands (LF f L b i) args = .ok (m, vs)) (found : P.find g = some fn) (spec : Triple P fn pre post')
    (hpre : pre m vs) (hpost : ∀ r m', post' m vs r m' → ∃ U, r = .ret (some U) ∧ Loads m m' ∧ ty.admits U = true ∧ Q U)
    (K : ∀ m' k' U, Q U → LInv f m0 m' L (lupd σ x (some [(0, ty, U)])) → LFin P o (LS m' k' (LF f L b (i + 1))) post) :
    LFin P o (LS m k (LF f L b i)) post := by
  obtain ⟨cs, hx⟩ := Option.isSome_iff_exists.mp hx'
  obtain ⟨n, r, m2, hp, ha⟩ := call_rule (o := o) (s := LS m k (LF f L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨U, rfl, ld, adm, hq⟩ := hpost r m2 hp
  have hg : m2.globals = m.globals := by
    have := run_globals (P := P) (o := o) n (LS m k (LF f L b i)); rw [ha.1] at this; exact this
  obtain ⟨k2, hs2⟩ := ha.ret_ex
  have I2 : LInv f m0 m2 L σ := by
    refine ⟨I.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next, I.inj, I.len, ?_, hg.trans I.gl⟩
    intro y cs' hy
    obtain ⟨c2, t', h1, h2, own2, sz2, rd2⟩ := I.env y cs' hy
    have lt := I.lt_of_mem h1
    exact ⟨c2, t', h1, h2, ld.own c2 lt own2, (ld.root c2 _ lt own2.root).2.1.trans sz2,
      fun cl hc => by rw [ld.read _ _ _ _ lt]; exact rd2 cl hc⟩
  obtain ⟨c, -, h0, -, -, -, -⟩ := I.env x cs hx
  obtain ⟨m3, hw, I3⟩ := I2.store (b := b) (i := i) hx h0 ht adm
  exact LFin.of_run hs2 (LFin.of_step (step_resume_some hs hw) (K m3 k2 U hq I3))

/-- A call that writes the 16 bytes of the live object local `x`, whose block is `c`, as `cells` say. -/
theorem calln (I : LInv f m0 m L σ) {x c : Nat} {g : String} {args : List Operand} {vs : List Value} {fn : Func}
    {pre : Mem → List Value → Prop} {post' : Mem → List Value → Outcome → Mem → Prop} {cells : Cells}
    (hs : (LF f L b i).stmt? = some (.call none g args)) (h0 : L[x]? = some c) (hx' : (σ x).isSome = true)
    (ev : m.operands (LF f L b i) args = .ok (m, vs)) (found : P.find g = some fn) (spec : Triple P fn pre post')
    (hpre : pre m vs)
    (hpost : ∀ r m', post' m vs r m' → r = .ret none ∧ Writes m m' (.ptr c 0 0) 16 ∧
      ∀ cl ∈ cells, m'.read (.ptr c cl.1 0) cl.2.1 = some cl.2.2)
    (K : ∀ m' k', LInv f m0 m' L (lupd σ x (some cells)) → LFin P o (LS m' k' (LF f L b (i + 1))) post) :
    LFin P o (LS m k (LF f L b i)) post := by
  obtain ⟨cs, hx⟩ := Option.isSome_iff_exists.mp hx'
  obtain ⟨n, r, m2, hp, ha⟩ := call_rule (o := o) (s := LS m k (LF f L b i)) spec rfl rfl hs ev found hpre
  obtain ⟨rfl, W, rd⟩ := hpost r m2 hp
  have hg : m2.globals = m.globals := by
    have := run_globals (P := P) (o := o) n (LS m k (LF f L b i)); rw [ha.1] at this; exact this
  obtain ⟨k2, hs2⟩ := ha.ret_ex
  have hc0 := I.ge_of_mem h0
  have hn := I.inv.next
  have K2 : KeepsAll m0.next m m2 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W.keeps.mono hn) fun _ _ _ e => by cases e; omega
  have I2 : LInv f m0 m2 L (lupd σ x (some cells)) := by
    refine ⟨I.inv.call' (KeepsOut.of_all K2) (fun b lt d => W.keeps.dead b lt d) W.dead W.fresh W.next, I.inj, I.len, ?_,
      hg.trans I.gl⟩
    intro y cs' hy
    by_cases e : y = x
    · subst e
      simp only [lupd_self, Option.some.injEq] at hy
      subst hy
      obtain ⟨c', t, h1, h2, own, sz, -⟩ := I.env y cs hx
      rw [h0] at h1; cases h1
      have lt := I.lt_of_mem h0
      exact ⟨c, t, h0, h2, W.keeps.own c lt own, (W.keeps.root c _ lt own.root).2.1.trans sz, rd⟩
    · rw [lupd_ne _ _ e] at hy
      obtain ⟨c2, t', h1, h2, own2, sz2, rd2⟩ := I.env y cs' hy
      have ne : c2 ≠ c := fun ec => e (I.inj y x c2 h1 (ec ▸ h0))
      have lt := I.lt_of_mem h1
      exact ⟨c2, t', h1, h2, W.keeps.own c2 lt own2, (W.keeps.root c2 _ lt own2.root).2.1.trans sz2,
        fun cl hc => by
          rw [W.keeps.read _ _ _ _ lt fun _ _ _ e' => by cases e'; exact Or.inl ne]; exact rd2 cl hc⟩
  exact LFin.of_run hs2 (LFin.of_step (step_resume hs) (K m2 k2 I2))

theorem branch (I : LInv f m0 m L σ) {x : Nat} {cs : Cells} {ty : MemTy} {n : Int} {yes no : Nat}
    (ht : (LF f L b i).term? = some (.branch (.copy (.var x)) yes no)) (hx : σ x = some cs) (hc : (0, ty, .int n) ∈ cs)
    (hty : f.locals[x]? = some (.val ty))
    (K : LFin P o (LS m k (LF f L (if n = 0 then no else yes) 0)) post) : LFin P o (LS m k (LF f L b i)) post :=
  LFin.of_step (step_branch' (P := P) (o := o) (k := k) (more := []) ht (I.intv hx hc hty)) K

theorem branch1 (I : LInv f m0 m L σ) {x : Nat} {ty : MemTy} {n : Int} {yes no : Nat}
    (ht : (LF f L b i).term? = some (.branch (.copy (.var x)) yes no)) (hx : σ x = some [(0, ty, .int n)])
    (hty : f.locals[x]? = some (.val ty))
    (K : LFin P o (LS m k (LF f L (if n = 0 then no else yes) 0)) post) : LFin P o (LS m k (LF f L b i)) post :=
  I.branch ht hx (List.mem_singleton_self _) hty K

theorem goto {l : Nat} (ht : (LF f L b i).term? = some (.goto l)) (K : LFin P o (LS m k (LF f L l 0)) post) :
    LFin P o (LS m k (LF f L b i)) post :=
  LFin.of_step (step_goto' (P := P) (o := o) (k := k) (more := []) ht) K

/-- The return: what the frame leaves, once its locals end, only loaded below it. -/
theorem ret (I : LInv f m0 m L σ) {op : Operand} {v : Value} (ht : (LF f L b i).term? = some (.ret (some op)))
    (hop : m.operand (LF f L b i) op = .ok (m, v))
    (K : ∀ m', Loads m0 m' → m'.globals = m0.globals → post (.ret (some v)) m') : LFin P o (LS m k (LF f L b i)) post := by
  refine LFin.of_step (step_ret' (P := P) (o := o) (k := k) (more := []) ht hop) ⟨0, .ret (some v), ⟨rfl, rfl⟩, ?_⟩
  obtain ⟨kF, freshF, deadF, nextF⟩ := I.inv.release (fr := LF f L b i) rfl
  exact K _ (Loads.of_all kF.all freshF nextF deadF) I.gl

/-- A live local's block. -/
theorem blk (I : LInv f m0 m L σ) {x c : Nat} {t : LocalTy} (h0 : L[x]? = some c) (hx' : (σ x).isSome = true)
    (ht : f.locals[x]? = some t) : m.Own c ∧ (m.blocks c).size = t.size ∧ m0.next ≤ c ∧ c < m.next := by
  obtain ⟨cs, hx⟩ := Option.isSome_iff_exists.mp hx'
  obtain ⟨c', t', h1, h2, own, sz, -⟩ := I.env x cs hx
  rw [h0] at h1; cases h1
  rw [ht] at h2; cases h2
  exact ⟨own, sz, I.ge_of_mem h0, I.lt_of_mem h0⟩

end LInv

theorem ops_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

theorem ops_cons {m : Mem} {fr : Frame} {a : Operand} {as : List Operand} {v : Value} {vs : List Value}
    (ha : m.operand fr a = .ok (m, v)) (has : m.operands fr as = .ok (m, vs)) : m.operands fr (a :: as) = .ok (m, v :: vs) := by
  simp only [Mem.operands, ha, has, Res.ok_bind, Res.pure_eq]

theorem op_const {m : Mem} {fr : Frame} (n : Int) : m.operand fr (.const n) = .ok (m, .int n) := rfl

/-- The frame a call enters, its parameters `vs`. -/
theorem LInv.enter {vs : List Value} (fresh : m0.Fresh) (σ : Nat → Option Cells)
    (henv : LEnv f (m0.allocLocals f.locals vs).1 (List.range' m0.next f.locals.length) σ) :
    LInv f m0 (m0.allocLocals f.locals vs).1 (List.range' m0.next f.locals.length) σ :=
  ⟨Inv.enter (f := f) fresh, fun x y c hx hy => by
      have lx : x < f.locals.length := by
        rcases Nat.lt_or_ge x f.locals.length with lt | ge
        · exact lt
        · rw [List.getElem?_eq_none (by simpa using ge)] at hx; cases hx
      have ly : y < f.locals.length := by
        rcases Nat.lt_or_ge y f.locals.length with lt | ge
        · exact lt
        · rw [List.getElem?_eq_none (by simpa using ge)] at hy; cases hy
      rw [List.getElem?_range' lx] at hx
      rw [List.getElem?_range' ly] at hy
      simp only [Option.some.injEq] at hx hy
      omega,
    by simp, henv, locate_gl_allocLocals _ _ _⟩

end Frame

end TbcHeap.LoadFrame

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)
open TbcHeap.LoadFrame

namespace LocateProof

/-! ## The model's lookup

What the C++ loop needs of `TbcDs.MapM.locate`: more fuel ends the same; the slot it returns is full;
the slots `candidates` reports, as a list of ranks; and whether a group has an empty slot. -/

section Model

open TbcDs.MapM

variable {κ ν : Type} [DecidableEq κ] {bits : Nat} {extra : Nat → Nat → Bool} {key : κ}

/-- More fuel ends the same. -/
theorem locate_fuel_add {m : TbcDs.MapM κ ν} :
    ∀ fuel o s r, m.locate bits extra key fuel o s = .ok r → ∀ d, m.locate bits extra key (fuel + d) o s = .ok r := by
  intro fuel
  induction fuel with
  | zero => intro o s r h; simp [TbcDs.MapM.locate] at h
  | succ fuel ih =>
    intro o s r h d
    rw [show fuel + 1 + d = (fuel + d) + 1 by omega]
    simp only [TbcDs.MapM.locate] at h ⊢
    cases hc : m.candidates bits extra o 8 with
    | trap => rw [hc] at h; simp at h
    | ub => rw [hc] at h; simp at h
    | ok l =>
      rw [hc] at h
      simp only [Res.ok_bind] at h ⊢
      cases hf : m.firstWith key l with
      | trap => rw [hf] at h; simp at h
      | ub => rw [hf] at h; simp at h
      | ok fd =>
        rw [hf] at h
        simp only [Res.ok_bind] at h ⊢
        cases fd with
        | some i => exact h
        | none =>
          simp only at h ⊢
          cases he : m.hasEmpty o 8 with
          | trap => rw [he] at h; simp at h
          | ub => rw [he] at h; simp at h
          | ok e =>
            rw [he] at h
            simp only [Res.ok_bind] at h ⊢
            cases e with
            | true => exact h
            | false => simp only [Bool.false_eq_true, ite_false] at h ⊢; exact ih _ _ _ h d

theorem firstWith_mem {m : TbcDs.MapM κ ν} : ∀ (l : List Nat) {i : Nat}, m.firstWith key l = .ok (some i) → i ∈ l
  | [], _, h => by simp [TbcDs.MapM.firstWith] at h
  | x :: rest, i, h => by
    simp only [TbcDs.MapM.firstWith] at h
    cases hk : m.keyAt x with
    | trap => rw [hk] at h; simp at h
    | ub => rw [hk] at h; simp at h
    | ok k' =>
      rw [hk] at h
      simp only [Res.ok_bind] at h
      split at h
      · cases h; exact List.mem_cons_self ..
      · exact List.mem_cons_of_mem _ (firstWith_mem rest h)

/-- Each slot `candidates` reports is full. -/
theorem candidates_full {m : TbcDs.MapM κ ν} (inv : m.Inv) {o : Nat} (ho : o ≤ m.mask) :
    ∀ n ≤ 8, ∀ l, m.candidates bits extra o n = .ok l → ∀ i ∈ l, (m.control i).isFull = true := by
  intro n
  induction n with
  | zero => intro _ l h i hi; simp [TbcDs.MapM.candidates] at h; subst h; cases hi
  | succ n ih =>
    intro hn l h i hi
    obtain ⟨hin, hfull⟩ := reported_in_bounds inv ho (r := 8 - (n + 1)) (by omega)
    simp only [TbcDs.MapM.candidates, controlAt_ok hin, Res.ok_bind] at h
    cases hrest : m.candidates bits extra o n with
    | trap => rw [hrest] at h; simp at h
    | ub => rw [hrest] at h; simp at h
    | ok rest =>
      rw [hrest] at h
      simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at h
      subst h
      split at hi
      · rename_i hr
        rcases List.mem_cons.mp hi with e | e
        · subst e
          have hf := reports_full hr
          obtain ⟨lt, -⟩ := hfull hf
          have hsh := inv.2.2.1
          rcases hsh with ⟨h0, -⟩ | ⟨h7, -⟩
          · omega
          · rw [← control_ring inv h7 ho (by omega)]; exact hf
        · exact ih (by omega) rest hrest i e
      · exact ih (by omega) rest hrest i hi

/-- The slot a lookup returns is full. -/
theorem locate_full {m : TbcDs.MapM κ ν} (inv : m.Inv) :
    ∀ fuel o s i, o ≤ m.mask → m.locate bits extra key fuel o s = .ok (some i) → (m.control i).isFull = true := by
  intro fuel
  induction fuel with
  | zero => intro o s i _ h; simp [TbcDs.MapM.locate] at h
  | succ fuel ih =>
    intro o s i ho h
    obtain ⟨l, hl, -⟩ := candidates_ok (bits := bits) (extra := extra) inv ho 8 (Nat.le_refl _)
    simp only [TbcDs.MapM.locate, hl, Res.ok_bind] at h
    cases hf : m.firstWith key l with
    | trap => rw [hf] at h; simp at h
    | ub => rw [hf] at h; simp at h
    | ok fd =>
      rw [hf] at h
      simp only [Res.ok_bind] at h
      cases fd with
      | some j =>
        simp only [Res.pure_eq, Res.ok.injEq, Option.some.injEq] at h
        subst h
        exact candidates_full inv ho 8 (Nat.le_refl _) l hl _ (firstWith_mem l hf)
      | none =>
        simp only at h
        cases he : m.hasEmpty o 8 with
        | trap => rw [he] at h; simp at h
        | ub => rw [he] at h; simp at h
        | ok e =>
          rw [he] at h
          simp only [Res.ok_bind] at h
          cases e with
          | true => simp at h
          | false =>
            simp only [Bool.false_eq_true, ite_false] at h
            exact ih _ _ _ (Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))) h

/-- The slots of the ranks `q` picks of the group at `o`, in rank order. -/
def slotsOf (M o : Nat) (q : Nat → Bool) : List Nat := ((List.range' 0 8).filter q).map fun r => (o + r) % (M + 1)

/-- `candidates` is the slots of the ranks it reports. -/
theorem candidates_eq {m : TbcDs.MapM κ ν} {o : Nat} (ho : o ≤ m.mask) {q : Nat → Bool}
    (hq : ∀ r < 8, reports bits extra o r (m.control (o + r)) = q r) :
    ∀ n ≤ 8, m.candidates bits extra o n = .ok (((List.range' (8 - n) n).filter q).map fun r => (o + r) % (m.mask + 1)) := by
  intro n
  induction n with
  | zero => intro _; rfl
  | succ n ih =>
    intro hn
    simp only [TbcDs.MapM.candidates, controlAt_ok (show o + (8 - (n + 1)) < m.mask + 8 by omega), Res.ok_bind,
      ih (by omega), Res.pure_eq, hq _ (show 8 - (n + 1) < 8 by omega)]
    rw [show List.range' (8 - (n + 1)) (n + 1) = (8 - (n + 1)) :: List.range' (8 - n) n by
      rw [List.range'_succ]; congr 2; omega]
    rw [List.filter_cons]
    split <;> simp

/-- `hasEmpty` of a group says whether one of its bytes is empty. -/
theorem hasEmpty_iff {m : TbcDs.MapM κ ν} {o : Nat} (ho : o ≤ m.mask) :
    ∃ e, m.hasEmpty o 8 = .ok e ∧ (e = true ↔ ∃ r < 8, m.control (o + r) = .empty) := by
  obtain ⟨e, he⟩ := hasEmpty_ok (m := m) ho 8 (Nat.le_refl _)
  refine ⟨e, he, fun h => ?_, fun ⟨r, hr, h⟩ => ?_⟩
  · subst h; exact hasEmpty_exists ho 8 (Nat.le_refl _) he
  · have := hasEmpty_true ho 8 (Nat.le_refl _) r hr h
    rw [he] at this; cases this; rfl

end Model

/-- The ranks `q` picks are the lowest, `first`'s, then those `m & (m - 1)` leaves. -/
theorem filter_first (q : Nat → Bool) {f : Nat} (hf : f < 8) (hq : q f = true) (hb : ∀ r < f, q r = false) :
    (List.range' 0 8).filter q = f :: (List.range' 0 8).filter (fun r => q r && r != f) := by
  have e : List.range' 0 8 = List.range' 0 f ++ f :: List.range' (f + 1) (7 - f) := by
    match f, hf with
    | 0, _ => rfl | 1, _ => rfl | 2, _ => rfl | 3, _ => rfl | 4, _ => rfl | 5, _ => rfl | 6, _ => rfl | 7, _ => rfl
  rw [e, List.filter_append, List.filter_append, List.filter_cons, List.filter_cons]
  simp only [hq, ite_true]
  have h1 : (List.range' 0 f).filter q = [] :=
    List.filter_eq_nil_iff.mpr fun r hr => by simp [List.mem_range'] at hr; simp [hb r (by omega)]
  have h2 : (List.range' 0 f).filter (fun r => q r && r != f) = [] :=
    List.filter_eq_nil_iff.mpr fun r hr => by simp [List.mem_range'] at hr; simp [hb r (by omega)]
  have h3 : (List.range' (f + 1) (7 - f)).filter (fun r => q r && r != f) = (List.range' (f + 1) (7 - f)).filter q :=
    List.filter_congr fun r hr => by
      simp [List.mem_range'] at hr
      simp [show r ≠ f by omega]
  rw [h1, h2, h3]
  simp

/-! ## The words and indices `locate` computes, on `uint64_t` -/

theorem bits64 {a : Nat} (ha : a < 2 ^ 64) : (⟨64, false⟩ : IntTy).bitsOf (a : Int) = a := by
  simp only [IntTy.bitsOf]
  rw [Int.emod_eq_of_lt (by omega) (by omega)]
  exact Int.toNat_natCast _

theorem shr7_eval {h : Nat} (hh : h < 2 ^ 64) :
    ShiftOp.eval .shr ⟨64, false⟩ (h : Int) 7 = .ok ((h / 128 : Nat) : Int) := by
  simp only [ShiftOp.eval]
  rw [ite_eq_left (show (0 : Int) ≤ 7 ∧ (7 : Int) < (⟨64, false⟩ : IntTy).bits by decide), bits64 hh]
  simp only [show (7 : Int).toNat = 7 from rfl]
  rw [show (2 : Int) ^ 7 = 128 from rfl, show (h : Int) / 128 = ((h / 128 : Nat) : Int) by omega]
  exact congrArg Res.ok (TbcHeap.Lowered.VecInt.wrap64 (by omega))

/-- `x & mask` is `x` modulo `mask + 1`, a power of two. -/
theorem and_mask_eval {a M j : Nat} (ha : a < 2 ^ 64) (hM : M < 2 ^ 64) (hj : M + 1 = 2 ^ j) :
    BitOp.eval .and ⟨64, false⟩ (a : Int) (M : Int) = ((a % (M + 1) : Nat) : Int) := by
  simp only [BitOp.eval, bits64 ha, bits64 hM]
  have e : Nat.land a M = a % (M + 1) := by
    show a &&& M = _
    rw [show M = 2 ^ j - 1 by omega, Nat.and_two_pow_sub_one_eq_mod]
    congr 1; omega
  rw [e]
  exact TbcHeap.Lowered.VecInt.wrap64 (by have := Nat.mod_le a (M + 1); omega)

theorem and_eval {a c : Nat} (ha : a < 2 ^ 64) (hc : c < 2 ^ 64) :
    BitOp.eval .and ⟨64, false⟩ (a : Int) (c : Int) = ((a &&& c : Nat) : Int) := by
  simp only [BitOp.eval, bits64 ha, bits64 hc]
  exact TbcHeap.Lowered.VecInt.wrap64 (by have : a &&& c ≤ a := Nat.and_le_left; exact Nat.lt_of_le_of_lt this ha)

/-- `==` of two `int`s. -/
theorem eq32_eval {a b : Int} (ha : IntOk a) (hb : IntOk b) :
    TbcCore.BinOp.eval .eq ⟨32, true⟩ a b = .ok (if a = b then 1 else 0) := by
  have w : ∀ x : Int, IntOk x → (⟨32, true⟩ : IntTy).wrap x = x := fun x hx => by
    simp only [IntTy.wrap, ite_true]
    obtain ⟨h1, h2⟩ := hx
    exact Int.bmod_eq_of_le (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, w a ha, w b hb]

theorem admits64 {a : Nat} (ha : a < 2 ^ 64) : (u64 : MemTy).admits (.int a) = true := by
  simp [MemTy.admits, IntTy.holds]; omega

theorem admitsBool {a : Int} (ha : a = 0 ∨ a = 1) : (MemTy.int ⟨1, false⟩).admits (.int a) = true := by
  rcases ha with rfl | rfl <;> decide

/-! ## What the lookups read of the `Map` -/

theorem locate_own_lt {m : Mem} {b : Nat} (o : m.Own b) (fresh : m.Fresh) : b < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh b le; rw [o.1] at this; cases this

/-- What `locate` reads of the `Map` at `off` in block `pb`: its fields, the control bytes at `cb`
and the entries `ep` points to. -/
structure Tbl (m : Mem) (pb off : Nat) (s : TbcDs.MapM Int Int) (cb : Nat) (ep : Value) : Prop where
  own : m.Own pb
  fits : off + 48 ≤ (m.blocks pb).size
  ctrlp : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr cb 0 0)
  entp : m.read (.ptr pb (off + 16) 0) .ptr = some ep
  mask : m.read (.ptr pb (off + 24) 0) u64 = some (.int s.mask)
  cown : m.Own cb
  csize : s.mask + 8 ≤ (m.blocks cb).size
  ctrl : CtrlAt m cb 0 s
  apart : cb ≠ pb
  ents : (ep = .null ∧ s.mask = 0) ∨
    ∃ hb, ep = .ptr hb (s.mask + 9) 0 ∧ hb ≠ pb ∧ m.Own hb ∧ 9 * (s.mask + 1) ≤ (m.blocks hb).size ∧
      EntriesAt m hb (s.mask + 9) s

theorem _root_.TbcHeap.Lowered.MapInt.MapAt.locTbl {m : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) :
    ∃ cb ep, Tbl m pb off st.map cb ep := by
  rcases h.storage with ⟨h0, -, rc, re, ctl, -⟩ | ⟨-, -, -, hb, n1, n2, rc, re, S⟩
  · obtain ⟨-, own, sz, -⟩ := h.global
    exact ⟨g, .null, h.own, h.fits, rc, re, h.mask, own, by rw [sz, h0]; exact Nat.le_refl _, ctl, Ne.symm h.apart, Or.inl ⟨rfl, h0⟩⟩
  · exact ⟨hb, .ptr hb (st.map.mask + 9) 0, h.own, h.fits, rc, re, h.mask, S.own, by rw [S.size]; omega, S.ctrl, n1,
      Or.inr ⟨hb, rfl, n1, S.own, by rw [S.size]; exact Nat.le_refl _, S.entries⟩⟩

/-- A memory that reads and owns the same below `m.next`. -/
theorem Tbl.keep {m m' : Mem} {pb off : Nat} {s : TbcDs.MapM Int Int} {cb : Nat} {ep : Value}
    (h : Tbl m pb off s cb ep) (fresh : m.Fresh)
    (rd : ∀ b o ty, b < m.next → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty)
    (own : ∀ b, b < m.next → m.Own b → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size) :
    Tbl m' pb off s cb ep := by
  have plt := locate_own_lt h.own fresh
  have clt := locate_own_lt h.cown fresh
  refine ⟨(own pb plt h.own).1, by rw [(own pb plt h.own).2]; exact h.fits, by rw [rd _ _ _ plt]; exact h.ctrlp,
    by rw [rd _ _ _ plt]; exact h.entp, by rw [rd _ _ _ plt]; exact h.mask, (own cb clt h.cown).1,
    by rw [(own cb clt h.cown).2]; exact h.csize, fun i hi => by rw [rd _ _ _ clt]; exact h.ctrl i hi, h.apart, ?_⟩
  rcases h.ents with e | ⟨hb, e, ne, ow, sz, en⟩
  · exact Or.inl e
  · have hlt := locate_own_lt ow fresh
    refine Or.inr ⟨hb, e, ne, (own hb hlt ow).1, by rw [(own hb hlt ow).2]; exact sz, fun i hi k v hk => ?_⟩
    rw [rd _ _ _ hlt, rd _ _ _ hlt]; exact en i hi k v hk

theorem _root_.TbcHeap.LoadFrame.LInv.tbl {f : Func} {m0 m : Mem} {L : List Nat} {σ : Nat → Option Cells} (I : LInv f m0 m L σ)
    {pb off : Nat} {s : TbcDs.MapM Int Int} {cb : Nat} {ep : Value} (h : Tbl m0 pb off s cb ep) (fresh : m0.Fresh) :
    Tbl m pb off s cb ep :=
  h.keep fresh (fun _ o ty lt => I.read0 lt o 0 ty) fun _ lt ow => ⟨I.own0 lt ow, I.size0 lt ow⟩

/-- A memory that reads, owns and keeps the kind of every block below `m.next`, and names the globals
as `m` does, holds the same `Map`. -/
theorem _root_.TbcHeap.Lowered.MapInt.MapAt.locKeep' {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) (fresh : m.Fresh)
    (rd : ∀ b o ty, b < m.next → m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty)
    (own : ∀ b, b < m.next → m.Own b → m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size)
    (kind : ∀ b, b < m.next → (m'.blocks b).kind = (m.blocks b).kind) (gl : m'.globals = m.globals) :
    MapAt m' pb off g st := by
  have plt := locate_own_lt h.own fresh
  obtain ⟨gn, gown, gsz, gcells⟩ := h.global
  have glt := locate_own_lt gown fresh
  refine ⟨(own pb plt h.own).1, by rw [(own pb plt h.own).2]; exact h.fits, h.apart,
    ⟨by rw [gl]; exact gn, (own g glt gown).1, by rw [(own g glt gown).2]; exact gsz,
      fun c hc => by rw [rd _ _ _ glt]; exact gcells c hc⟩,
    by rw [rd _ _ _ plt]; exact h.memory, h.memoryPtr, by rw [rd _ _ _ plt]; exact h.mask,
    by rw [rd _ _ _ plt]; exact h.size, by rw [rd _ _ _ plt]; exact h.growth, h.inv, h.probe, h.unique, h.bits, h.keys,
    h.count, ?_⟩
  rcases h.storage with ⟨h0, h1, rc, re, ctl, en⟩ | ⟨h7, h1, h2, hb, n1, n2, rc, re, S⟩
  · exact Or.inl ⟨h0, h1, by rw [rd _ _ _ plt]; exact rc, by rw [rd _ _ _ plt]; exact re,
      fun i hi => by rw [rd _ _ _ glt]; exact ctl i hi, en⟩
  · have hlt := locate_own_lt S.own fresh
    refine Or.inr ⟨h7, h1, h2, hb, n1, n2, by rw [rd _ _ _ plt]; exact rc, by rw [rd _ _ _ plt]; exact re,
      ⟨(own hb hlt S.own).1, by rw [kind hb hlt]; exact S.heap, by rw [(own hb hlt S.own).2]; exact S.size,
        fun i hi => by rw [rd _ _ _ hlt]; exact S.ctrl i hi, fun i hi k v hk => ?_⟩⟩
    rw [rd _ _ _ hlt, rd _ _ _ hlt]; exact S.entries i hi k v hk

/-- A call that only loaded leaves the `Map` as it was. -/
theorem _root_.TbcHeap.Lowered.MapInt.MapAt.locKeep {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) (fresh : m.Fresh)
    (ld : Loads m m') (gl : m'.globals = m.globals) : MapAt m' pb off g st :=
  h.locKeep' fresh (fun b o ty lt => ld.read b o 0 ty lt) (fun b lt ow => ⟨ld.own b lt ow, (ld.root b _ lt ow.root).2.1⟩)
    ld.kind gl

theorem _root_.TbcHeap.LoadFrame.LInv.mapAt {f : Func} {m0 m : Mem} {L : List Nat} {σ : Nat → Option Cells}
    (I : LInv f m0 m L σ) {pb off g : Nat} {st : MapState} (h : MapAt m0 pb off g st) (fresh : m0.Fresh) :
    MapAt m pb off g st :=
  h.locKeep' fresh (fun _ o ty lt => I.read0 lt o 0 ty) (fun _ lt ow => ⟨I.own0 lt ow, I.size0 lt ow⟩)
    (fun b lt => I.inv.keeps.kind b lt) I.gl

theorem _root_.TbcHeap.Lowered.MapInt.MapAt.locMaskLt {m : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st) : st.map.mask < 2 ^ 60 := by
  rcases h.storage with ⟨h0, -⟩ | ⟨-, -, h2, -⟩
  · rw [h0]; decide
  · simp only [ptrdiffMax] at h2; omega

/-! ## `locate`'s loop

`LCtx` fixes what the loop reads: the `Map` in the memory it started from, its model, the key, and the
ranks `P o` that `match` reports at each offset `o`. Each lemma runs one stretch of the lowered loop,
handing the rest of the run to its continuation. -/

theorem find?_of_index {α : Type} {p : α → Bool} : ∀ (l : List α) (i : Nat) {a : α}, l[i]? = some a → p a = true →
    ((l.take i).all fun x => !p x) = true → l.find? p = some a
  | [], i, a, h, _, _ => by simp at h
  | x :: xs, 0, a, h, hp, _ => by simp at h; subst h; simp [hp]
  | x :: xs, i + 1, a, h, hp, hb => by
    simp only [List.getElem?_cons_succ] at h
    simp only [List.take_succ_cons, List.all_cons, Bool.and_eq_true, Bool.not_eq_true'] at hb
    simp [hb.1, find?_of_index xs i h hp hb.2]

/-- A program finds the function at index `i` by its name when no function before it has that name:
the kernel compares only the names. -/
theorem find_of_index {P : Program} {f : Func} (i : Nat) (hi : P.funcs[i]? = some f)
    (hb : ((P.funcs.take i).all fun h => !(h.name == f.name)) = true) : P.find f.name = some f :=
  find?_of_index P.funcs i hi (by simp) hb

theorem locate_finds_prog :
    program.find tagOfFn.name = some tagOfFn ∧ program.find controlViewFn.name = some controlViewFn ∧
      program.find subspanFn.name = some subspanFn ∧ program.find loadFn.name = some loadFn ∧
      program.find matchFn.name = some matchFn ∧ program.find firstFn.name = some firstFn ∧
      program.find entriesViewFn.name = some entriesViewFn ∧ program.find operator__Fn_3.name = some operator__Fn_3 ∧
      program.find matchEmptyFn.name = some matchEmptyFn ∧ program.find hashOfFn.name = some hashOfFn ∧
      program.find locateFn.name = some locateFn :=
  ⟨find_of_index 27 rfl (by decide +kernel), find_of_index 22 rfl (by decide +kernel),
    find_of_index 61 rfl (by decide +kernel), find_of_index 62 rfl (by decide +kernel),
    find_of_index 74 rfl (by decide +kernel), find_of_index 65 rfl (by decide +kernel),
    find_of_index 24 rfl (by decide +kernel), find_of_index 51 rfl (by decide +kernel),
    find_of_index 63 rfl (by decide +kernel), find_of_index 21 rfl (by decide +kernel),
    find_of_index 36 rfl (by decide +kernel)⟩

theorem loads_of_untouched {m m' : Mem} (h : Untouched m m') : Loads m m' :=
  Loads.of_all (KeepsAll.of_blocks h.low) h.fresh h.next h.gone

/-- The word of the group at `o`. -/
def grpWord (s : TbcDs.MapM Int Int) (o : Nat) : Nat := wordOf fun r => s.control (o + r)

theorem grpWord_eq (s : TbcDs.MapM Int Int) (o : Nat) : grpWord s o = word8 fun r => ctrlByte (s.control (o + r)) := by
  unfold grpWord wordOf; rfl

theorem grpWord_lt (s : TbcDs.MapM Int Int) (o : Nat) : grpWord s o < 2 ^ 64 := by
  rw [grpWord_eq]; exact word8_lt _

/-- What the loop of `locate` keeps fixed. -/
structure LCtx (m0 : Mem) (pb off : Nat) (s : TbcDs.MapM Int Int) (key : Int) (cb : Nat) (ep : Value)
    (P : Nat → Nat → Bool) : Prop where
  fresh : m0.Fresh
  tbl : Tbl m0 pb off s cb ep
  inv : s.Inv
  lt : s.mask < 2 ^ 60
  bits : ∀ i < s.mask + 8, ∀ b, s.control i = .full b → b < 128
  keys : ∀ i < s.mask, ∀ k v, s.entries i = some (k, v) → IntOk k ∧ IntOk v
  hkey : IntOk key
  pm : ∀ o ≤ s.mask, matchW (grpWord s o) (tag key) = maskOf (P o) ∧
    (∀ r < 8, P o r = true → (s.control (o + r)).isFull = true) ∧
    ∀ r < 8, s.control (o + r) = .full (tag key) → P o r = true

theorem cast_const64 {m : Mem} {fr : Frame} (n : Nat) (h : n < 2 ^ 64) :
    m.rvalue fr (.cast ⟨64, false⟩ (.const (n : Int))) = .ok (m, .int (n : Int)) :=
  rvalue_cast_eq (int_const _) (Lowered.VecInt.wrap64 h)

/-! ### What the callees' postconditions give -/

theorem ret_post {v : Value} {m m' : Mem} {vs : List Value} {r : Outcome} (h : RetPost v m vs r m') :
    r = .ret (some v) ∧ Loads m m' := by
  cases r with
  | ret w =>
    cases w with
    | some w => obtain ⟨rfl, u⟩ := h; exact ⟨rfl, loads_of_untouched u⟩
    | none => exact h.elim
  | trap => exact h.elim
  | unwind _ => exact h.elim

theorem fv_post {count : Nat → Nat} {r p : Value} {M : Nat} {m m' : Mem} {vs : List Value} {o : Outcome}
    (h : FieldViewPost count r p M m vs o m') :
    o = .ret none ∧ Writes m m' r 16 ∧ m'.read r .ptr = some p ∧ m'.read (r.shift 8) u64 = some (.int (count M)) := by
  cases o with
  | ret w =>
    cases w with
    | none => obtain ⟨a, b, W⟩ := h; exact ⟨rfl, W, a, b⟩
    | some _ => exact h.elim
  | trap => exact h.elim
  | unwind _ => exact h.elim

theorem subspan_post {r : Value} {b o n i : Nat} {m m' : Mem} {vs : List Value} {out : Outcome} (hi : i ≤ n)
    (h : SubspanPost r b o n i m vs out m') :
    out = .ret none ∧ Writes m m' r 16 ∧ m'.read r .ptr = some (.ptr b (o + i) 0) ∧
      m'.read (r.shift 8) u64 = some (.int (n - i : Nat)) := by
  cases out with
  | ret w =>
    cases w with
    | none =>
      obtain ⟨-, a, b, W⟩ := h
      have e : ((n - i : Nat) : Int) = (n : Int) - i := by omega
      exact ⟨rfl, W, a, by rw [e]; exact b⟩
    | some _ => exact h.elim
  | trap => exact absurd h.1 (by omega)
  | unwind _ => exact h.elim

theorem load_post {n : Nat} {x : Nat → Int} {m m' : Mem} {vs : List Value} {out : Outcome} (hn : 8 ≤ n)
    (h : LoadPost n x m vs out m') : out = .ret (some (.int (word8 x))) ∧ Loads m m' := by
  cases out with
  | ret w =>
    cases w with
    | some w => obtain ⟨-, rfl, ld⟩ := h; exact ⟨rfl, ld⟩
    | none => exact h.elim
  | trap => exact absurd h.1 (by omega)
  | unwind _ => exact h.elim

theorem index_post {sz b o : Nat} {tg : TbcCore.Tag} {n i : Nat} {m m' : Mem} {vs : List Value} {out : Outcome}
    (hi : i < n) (h : IndexPost sz b o tg n i m vs out m') :
    out = .ret (some (.ptr b (o + sz * i) tg)) ∧ Loads m m' := by
  cases out with
  | ret w =>
    cases w with
    | some w => obtain ⟨-, rfl, ld⟩ := h; exact ⟨rfl, ld⟩
    | none => exact h.elim
  | trap => exact absurd h.1 (by omega)
  | unwind _ => exact h.elim

theorem cells2 {m : Mem} {c a a' : Nat} {t t' : MemTy} {v v' : Value} (h : m.read (.ptr c a 0) t = some v)
    (h' : m.read (.ptr c a' 0) t' = some v') : ∀ cl ∈ [(a, t, v), (a', t', v')], m.read (.ptr c cl.1 0) cl.2.1 = some cl.2.2 := by
  intro cl hc
  simp only [List.mem_cons, List.not_mem_nil, or_false] at hc
  rcases hc with rfl | rfl
  · exact h
  · exact h'

section Loop

variable {m0 : Mem} {pb off : Nat} {s : TbcDs.MapM Int Int} {key : Int} {cb : Nat} {ep : Value}
  {P : Nat → Nat → Bool} {orc : Oracle} {post : Outcome → Mem → Prop}

/-- Block 1: the group at the offset loaded, `match` of the key's byte. -/
theorem blk1 (C : LCtx m0 pb off s key cb ep P) {m : Mem} {L : List Nat} {σ : Nat → Option Cells} {kk o : Nat}
    (I : LInv locateFn m0 m L σ) (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)])
    (h3 : σ 3 = some [(0, u8, .int (tag key : Nat))]) (h4 : σ 4 = some [(0, u64, .int (o : Nat))]) (ho : o ≤ s.mask)
    (K : ∀ m' L' σ' kk', LInv locateFn m0 m' L' σ' → (∀ x, x < 10 → σ' x = σ x) →
      σ' 10 = some [(0, u64, .int (grpWord s o : Nat))] → σ' 17 = some [(0, u64, .int (maskOf (P o) : Nat))] →
      LFin program orc (LS m' kk' (LF locateFn L' 2 0)) post) :
    LFin program orc (LS m kk (LF locateFn L 1 0)) post := by
  have hM := C.lt
  refine I.live (x := 10) rfl rfl fun m1 I1 l10 => ?_
  refine I1.live (x := 11) rfl rfl fun m2 I2 l11 => ?_
  refine I2.live (x := 12) rfl rfl fun m3 I3 l12 => ?_
  have l11a : ((L.set 10 m.next).set 11 m1.next |>.set 12 m2.next)[11]? = some m1.next := by
    rw [List.getElem?_set_ne (by decide)]; exact l11
  refine I3.assign (x := 12) rfl (by simp [lupd]) rfl (LInv.addr l11a) rfl fun m4 I4 => ?_
  refine I4.live (x := 13) rfl rfl fun m5 I5 l13 => ?_
  refine I5.live (x := 14) rfl rfl fun m6 I6 l14 => ?_
  have l13a : ((((L.set 10 m.next).set 11 m1.next |>.set 12 m2.next).set 13 m4.next).set 14 m5.next)[13]? = some m4.next := by
    rw [List.getElem?_set_ne (by decide)]; exact l13
  refine I6.assign (x := 14) rfl (by simp [lupd]) rfl (LInv.addr l13a) rfl fun m7 I7 => ?_
  have plt := locate_own_lt C.tbl.own C.fresh
  -- `controlView()` into the span `13`.
  have T7 := I7.tbl C.tbl C.fresh
  obtain ⟨o13, s13, ge13, -⟩ := I7.blk (x := 13) l13a (by simp [lupd]) rfl
  refine I7.calln (x := 13) (c := m4.next) (vs := [.ptr m4.next 0 0, .ptr pb off 0])
    (cells := [(0, .ptr, .ptr cb 0 0), (8, u64, .int ((s.mask + 8 : Nat) : Int))]) rfl l13a (by simp [lupd])
    (ops_cons (I7.opv1 (x := 14) (by simp [lupd]) rfl) (ops_cons (I7.opv1 (x := 0) (by simp [lupd, h0]) rfl) ops_nil))
    locate_finds_prog.2.1 (controlView_correct (.ptr m4.next 0 0) pb off (.ptr cb 0 0) s.mask)
    ⟨I7.inv.fresh, rfl, Lowered.BoxInt.Mem.Root.canWrite o13.root 0, fun _ _ _ e => by cases e; rw [s13]; decide,
      T7.own, T7.fits, T7.ctrlp, T7.mask, by show s.mask + 8 < 2 ^ 64; omega, Or.inr ⟨cb, 0, rfl, T7.cown.1⟩,
      fun rb _ _ e => by cases e; omega⟩
    (fun r m' hp => by
      obtain ⟨e, W, a, b⟩ := fv_post hp
      exact ⟨e, W, cells2 a b⟩) fun m8 kk8 I8 => ?_
  -- `offset` as `size_t`, then `subspan(offset)` into the span `11`.
  refine I8.live (x := 15) rfl rfl fun m9 I9 l15 => ?_
  refine I9.assign (x := 15) rfl (by simp [lupd]) rfl
    (rvalue_cast_eq (I9.intv1 (x := 4) (n := (o : Int)) (by simp [lupd, h4]) rfl) (Lowered.VecInt.wrap64 (by omega)))
    (admits64 (by omega)) fun m10 I10 => ?_
  have T10 := I10.tbl C.tbl C.fresh
  have l11b : ((((((L.set 10 m.next).set 11 m1.next).set 12 m2.next).set 13 m4.next).set 14 m5.next).set 15 m8.next)[11]? =
      some m1.next := by
    simp (disch := decide) only [List.getElem?_set_ne]; exact l11
  have l13b : ((((((L.set 10 m.next).set 11 m1.next).set 12 m2.next).set 13 m4.next).set 14 m5.next).set 15 m8.next)[13]? =
      some m4.next := by
    simp (disch := decide) only [List.getElem?_set_ne]; exact l13
  obtain ⟨o11, s11, ge11, -⟩ := I10.blk (x := 11) l11b (by simp [lupd]) rfl
  obtain ⟨r13a, o13'⟩ := I10.cell (x := 13) (cs := [(0, .ptr, .ptr cb 0 0), (8, u64, .int ((s.mask + 8 : Nat) : Int))])
    (cl := (0, .ptr, .ptr cb 0 0)) l13b (by simp [lupd]) (by simp)
  obtain ⟨r13b, -⟩ := I10.cell (x := 13) (cs := [(0, .ptr, .ptr cb 0 0), (8, u64, .int ((s.mask + 8 : Nat) : Int))])
    (cl := (8, u64, .int ((s.mask + 8 : Nat) : Int))) l13b (by simp [lupd]) (by simp)
  have ne1113 : m1.next ≠ m4.next := by
    intro e; have := I10.inj 11 13 _ l11b (e ▸ l13b); cases this
  refine I10.calln (x := 11) (c := m1.next)
    (vs := [.ptr m1.next 0 0, .ptr m4.next 0 0, .int (o : Nat), .int 18446744073709551615])
    (cells := [(0, .ptr, .ptr cb (0 + o) 0), (8, u64, .int ((s.mask + 8 - o : Nat) : Int))]) rfl l11b (by simp [lupd])
    (ops_cons (I10.opv1 (x := 12) (by simp [lupd]) rfl) (ops_cons (I10.opv1 (x := 14) (by simp [lupd]) rfl)
      (ops_cons (I10.opv1 (x := 15) (by simp [lupd]) rfl) (ops_cons (op_const _) ops_nil))))
    locate_finds_prog.2.2.1 (subspan_correct (.ptr m1.next 0 0) (.ptr m4.next 0 0) cb 0 (s.mask + 8) o)
    ⟨I10.inv.fresh, rfl, by omega, Lowered.BoxInt.Mem.Root.canWrite o11.root 0, fun _ _ _ e => by cases e; rw [s11]; decide,
      o13'.root.canRead 0, r13a, r13b, by omega, T10.cown.1, by have := T10.csize; omega,
      fun _ _ _ _ _ _ e e' => by cases e; cases e'; exact Ne.symm ne1113⟩
    (fun r m' hp => by
      obtain ⟨e, W, a, b⟩ := subspan_post (by omega) hp
      exact ⟨e, W, cells2 a b⟩) fun m11 kk11 I11 => ?_
  -- `Group::load` of the subspan into `16`, then `10`.
  refine I11.live (x := 16) rfl rfl fun m12 I12 l16 => ?_
  have T12 := I12.tbl C.tbl C.fresh
  have l11c : (((((((L.set 10 m.next).set 11 m1.next).set 12 m2.next).set 13 m4.next).set 14 m5.next).set 15 m8.next).set
      16 m11.next)[11]? = some m1.next := by lget l11
  have l13c : (((((((L.set 10 m.next).set 11 m1.next).set 12 m2.next).set 13 m4.next).set 14 m5.next).set 15 m8.next).set
      16 m11.next)[13]? = some m4.next := by lget l13
  obtain ⟨ra, o11'⟩ := I12.cell (x := 11)
    (cs := [(0, .ptr, .ptr cb (0 + o) 0), (8, u64, .int ((s.mask + 8 - o : Nat) : Int))])
    (cl := (0, .ptr, .ptr cb (0 + o) 0)) l11c (by simp [lupd]) (by simp)
  obtain ⟨rb, -⟩ := I12.cell (x := 11)
    (cs := [(0, .ptr, .ptr cb (0 + o) 0), (8, u64, .int ((s.mask + 8 - o : Nat) : Int))])
    (cl := (8, u64, .int ((s.mask + 8 - o : Nat) : Int))) l11c (by simp [lupd]) (by simp)
  refine I12.callv (x := 16) (vs := [.ptr cb (0 + o) 0, .int ((s.mask + 8 - o : Nat) : Int)])
    (U := .int (grpWord s o : Nat)) rfl (by simp [lupd]) rfl
    (ops_cons (I12.opat (y := 12) (cs := [(0, .ptr, .ptr m1.next 0 0)]) (c := m1.next) (o' := 0) (by simp [lupd])
        (by simp) rfl o11' ra)
      (ops_cons (I12.opat (y := 12) (cs := [(0, .ptr, .ptr m1.next 0 0)]) (c := m1.next) (o' := 0) (by simp [lupd])
        (by simp) rfl o11' rb) ops_nil))
    locate_finds_prog.2.2.2.1 (load_correct cb (0 + o) (s.mask + 8 - o) fun r => ctrlByte (s.control (o + r)))
    ⟨I12.inv.fresh, rfl, by omega, T12.cown.1, by have := T12.csize; omega, T12.cown.root.canRead _, fun _ r hr => by
      rw [show 0 + o + r = 0 + (o + r) by omega]; exact T12.ctrl _ (by omega)⟩
    (fun r m' hp => by rw [grpWord_eq]; exact load_post (by omega) hp) (admits64 (grpWord_lt s o)) fun m13 kk13 I13 => ?_
  refine I13.assign (x := 10) rfl (by simp [lupd]) rfl (I13.opv1 (x := 16) (by simp [lupd]) rfl)
    (admits64 (grpWord_lt s o)) fun m14 I14 => ?_
  refine I14.dead (x := 13) rfl l13c fun I15 => ?_
  refine I15.dead (x := 11) rfl l11c fun I16 => ?_
  -- `match(group, tag)` into `17`.
  refine I16.live (x := 17) rfl rfl fun m17 I17 l17 => ?_
  have htag : tag key < 128 := Nat.mod_lt _ (by decide)
  refine I17.callv (x := 17) (vs := [.int (grpWord s o : Nat), .int (tag key : Nat)]) (U := .int (maskOf (P o) : Nat))
    rfl (by simp [lupd]) rfl
    (ops_cons (I17.opv1 (x := 10) (by simp [lupd]) rfl) (ops_cons (I17.opv1 (x := 3) (by simp [lupd, h3]) rfl) ops_nil))
    locate_finds_prog.2.2.2.2.1 (match_correct (grpWord s o) (tag key))
    ⟨I17.inv.fresh, rfl, grpWord_lt s o, by omega⟩
    (fun r m' hp => by
      obtain ⟨e, ld⟩ := ret_post hp
      rw [(C.pm o ho).1] at e
      exact ⟨e, ld⟩) (admits64 (maskOf_lt _)) fun m18 kk18 I18 => ?_
  refine LInv.goto rfl (K _ _ _ _ I18 (fun x hx => ?_) (by simp [lupd]) (by simp [lupd]))
  simp (disch := omega) only [lupd_ne]

/-- Block 2: whether `match` left a rank to try. -/
theorem blk2 {m : Mem} {L : List Nat} {σ : Nat → Option Cells} {kk : Nat} {q : Nat → Bool}
    (I : LInv locateFn m0 m L σ) (h17 : σ 17 = some [(0, u64, .int (maskOf q : Nat))])
    (K : ∀ m' L' σ', LInv locateFn m0 m' L' σ' → (∀ x, x < 18 → σ' x = σ x) →
      LFin program orc (LS m' kk (LF locateFn L' (if maskOf q = 0 then 5 else 3) 0)) post) :
    LFin program orc (LS m kk (LF locateFn L 2 0)) post := by
  have hq := maskOf_lt q
  refine I.live (x := 18) rfl rfl fun m1 I1 l18 => ?_
  refine I1.assign (x := 18) rfl (by simp [lupd]) rfl (cast_const64 0 (by decide)) (admits64 (by decide))
    fun m2 I2 => ?_
  refine I2.live (x := 19) rfl rfl fun m3 I3 l19 => ?_
  refine I3.assign (x := 19) rfl (by simp [lupd]) rfl
    (rvalue_binop' (I3.intv1 (x := 17) (by simp [lupd, h17]) rfl) (I3.intv1 (x := 18) (by simp [lupd]) rfl)
      (Lowered.VecInt.ne_eval (a := maskOf q) (b := 0) hq (by decide)))
    (admitsBool (by split <;> simp)) fun m4 I4 => ?_
  refine I4.branch1 (n := if maskOf q = 0 then 0 else 1) rfl (by simp [lupd]) rfl ?_
  have e : (if (if maskOf q = 0 then (0 : Int) else 1) = 0 then 5 else 3) = (if maskOf q = 0 then 5 else 3) := by
    split <;> simp_all
  rw [e]
  exact K _ _ _ I4 fun x hx => by simp (disch := omega) only [lupd_ne]

/-- The slot of the first rank `q` picks at offset `o`. -/
def firstSlot (M o : Nat) (q : Nat → Bool) : Nat := (o + firstW (maskOf q)) % (M + 1)

/-- Block 3: the key of the first slot `match` reports, read and compared. -/
theorem blk3 (C : LCtx m0 pb off s key cb ep P) {o : Nat} (ho : o ≤ s.mask) {q : Nat → Bool}
    (hq : ∀ r < 8, q r = true → P o r = true) (hne : ∃ r < 8, q r = true) {m : Mem} {L : List Nat}
    {σ : Nat → Option Cells} {kk : Nat} (I : LInv locateFn m0 m L σ) (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)])
    (h1 : σ 1 = some [(0, i32, .int key)]) (h4 : σ 4 = some [(0, u64, .int (o : Nat))])
    (h17 : σ 17 = some [(0, u64, .int (maskOf q : Nat))])
    (K : ∀ m' L' σ' kk' (k' v' : Int), LInv locateFn m0 m' L' σ' → (∀ x, x < 20 → σ' x = σ x) →
      firstSlot s.mask o q < s.mask → s.entries (firstSlot s.mask o q) = some (k', v') →
      σ' 20 = some [(0, u64, .int (firstSlot s.mask o q : Nat))] →
      LFin program orc (LS m' kk' (LF locateFn L' (if k' = key then 6 else 4) 0)) post) :
    LFin program orc (LS m kk (LF locateFn L 3 0)) post := by
  have hM := C.lt
  have plt := locate_own_lt C.tbl.own C.fresh
  obtain ⟨fl, qf, -⟩ := firstW_maskOf q hne
  have hfull := (C.pm o ho).2.1 _ fl (hq _ fl qf)
  obtain ⟨-, hin⟩ := TbcDs.MapM.reported_in_bounds C.inv ho fl
  obtain ⟨slt, hsome⟩ := hin hfull
  obtain ⟨⟨k', v'⟩, hkv⟩ := Option.isSome_iff_exists.mp hsome
  have hk' := (C.keys _ slt k' v' hkv).1
  have slt' : firstSlot s.mask o q < s.mask := slt
  obtain ⟨j, hj⟩ := C.inv.1
  -- `index = (offset + first(matches)) & mask`.
  refine I.live (x := 20) rfl rfl fun m1 I1 l20 => ?_
  refine I1.live (x := 21) rfl rfl fun m2 I2 l21 => ?_
  refine I2.assign (x := 21) (v := .int (o : Nat)) rfl (by simp [lupd]) rfl (I2.opv1 (x := 4) (by simp [lupd, h4]) rfl)
    (admits64 (by omega))
    fun m3 I3 => ?_
  refine I3.live (x := 22) rfl rfl fun m4 I4 l22 => ?_
  refine I4.callv (x := 22) (vs := [.int (maskOf q : Nat)]) (U := .int (firstW (maskOf q) : Nat)) rfl (by simp [lupd]) rfl
    (ops_cons (I4.opv1 (x := 17) (by simp [lupd, h17]) rfl) ops_nil) locate_finds_prog.2.2.2.2.2.1
    (first_correct (maskOf q)) ⟨I4.inv.fresh, rfl, maskOf_lt q⟩ (fun r m' hp => ret_post hp) (admits64 (by omega))
    fun m5 kk5 I5 => ?_
  refine I5.live (x := 23) rfl rfl fun m6 I6 l23 => ?_
  refine I6.assign (x := 23) rfl (by simp [lupd]) rfl
    (rvalue_cast_eq (I6.intv1 (x := 22) (n := (firstW (maskOf q) : Int)) (by simp [lupd]) rfl)
      (Lowered.VecInt.wrap64 (by omega))) (admits64 (by omega)) fun m7 I7 => ?_
  refine I7.live (x := 24) rfl rfl fun m8 I8 l24 => ?_
  refine I8.assign (x := 24) rfl (by simp [lupd]) rfl
    (rvalue_binop' (I8.intv1 (x := 21) (n := (o : Int)) (by simp [lupd]) rfl)
      (I8.intv1 (x := 23) (n := (firstW (maskOf q) : Int)) (by simp [lupd]) rfl)
      (Lowered.VecInt.add_eval (by omega) (by omega) (by omega))) (admits64 (by omega)) fun m9 I9 => ?_
  refine I9.live (x := 25) rfl rfl fun m10 I10 l25 => ?_
  have T10 := I10.tbl C.tbl C.fresh
  refine I10.assign (x := 25) rfl (by simp [lupd]) rfl
    (rvalue_cast_eq (int_of_operand (I10.opat (y := 0) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [lupd, h0])
      (List.mem_singleton_self _) rfl T10.own T10.mask)) (Lowered.VecInt.wrap64 (by omega))) (admits64 (by omega))
    fun m11 I11 => ?_
  refine I11.live (x := 26) rfl rfl fun m12 I12 l26 => ?_
  have hand : m12.rvalue (LF locateFn ((((((((L.set 20 m.next).set 21 m1.next).set 22 m3.next).set 23 m5.next).set 24
      m7.next).set 25 m9.next).set 26 m11.next)) 3 12) (.bitop .and ⟨64, false⟩ (.copy (.var 24)) (.copy (.var 25))) =
      .ok (m12, .int (firstSlot s.mask o q : Nat)) := by
    rw [rvalue_bitop' (I12.intv1 (x := 24) (n := ((o + firstW (maskOf q) : Nat) : Int)) (by simp [lupd]) rfl)
      (I12.intv1 (x := 25) (n := (s.mask : Int)) (by simp [lupd]) rfl), and_mask_eval (by omega) (by omega) hj]
    rfl
  refine I12.assign (x := 26) rfl (by simp [lupd]) rfl hand (admits64 (by simp only [firstSlot]; omega)) fun m13 I13 => ?_
  refine I13.assign (x := 20) (v := .int (firstSlot s.mask o q : Nat)) rfl (by simp [lupd]) rfl
    (I13.opv1 (x := 26) (by simp [lupd]) rfl)
    (admits64 (by simp only [firstSlot]; omega)) fun m14 I14 => ?_
  -- `entriesView()[index]`.
  have T14 := I14.tbl C.tbl C.fresh
  obtain ⟨hb, rfl, hbne, -, -, -⟩ : ∃ hb, ep = .ptr hb (s.mask + 9) 0 ∧ hb ≠ pb ∧ m14.Own hb ∧
      9 * (s.mask + 1) ≤ (m14.blocks hb).size ∧ EntriesAt m14 hb (s.mask + 9) s := by
    rcases T14.ents with ⟨-, h⟩ | h
    · omega
    · exact h
  refine I14.live (x := 27) rfl rfl fun m15 I15 l27 => ?_
  refine I15.live (x := 28) rfl rfl fun m16 I16 l28 => ?_
  have l27a : (((((((((L.set 20 m.next).set 21 m1.next).set 22 m3.next).set 23 m5.next).set 24 m7.next).set 25
      m9.next).set 26 m11.next).set 27 m14.next).set 28 m15.next)[27]? = some m14.next := by lget l27
  refine I16.assign (x := 28) rfl (by simp [lupd]) rfl (LInv.addr l27a) rfl fun m17 I17 => ?_
  have T17 := I17.tbl C.tbl C.fresh
  obtain ⟨o27, s27, ge27, -⟩ := I17.blk (x := 27) l27a (by simp [lupd]) rfl
  have hbo : m17.Own hb := by
    rcases T17.ents with ⟨e, -⟩ | ⟨hb', e, -, h, -⟩
    · cases e
    · cases e; exact h
  refine I17.calln (x := 27) (c := m14.next) (vs := [.ptr m14.next 0 0, .ptr pb off 0])
    (cells := [(0, .ptr, .ptr hb (s.mask + 9) 0), (8, u64, .int (s.mask : Int))]) rfl l27a (by simp [lupd])
    (ops_cons (I17.opv1 (x := 28) (by simp [lupd]) rfl) (ops_cons (I17.opv1 (x := 0) (by simp [lupd, h0]) rfl) ops_nil))
    locate_finds_prog.2.2.2.2.2.2.1 (entriesView_correct (.ptr m14.next 0 0) pb off (.ptr hb (s.mask + 9) 0) s.mask)
    ⟨I17.inv.fresh, rfl, Lowered.BoxInt.Mem.Root.canWrite o27.root 0, fun _ _ _ e => by cases e; rw [s27]; decide,
      T17.own, T17.fits, T17.entp, T17.mask, by show s.mask < 2 ^ 64; omega, Or.inr ⟨hb, _, rfl, hbo.1⟩,
      fun rb _ _ e => by cases e; omega⟩
    (fun r m' hp => by
      obtain ⟨e, W, a, b⟩ := fv_post hp
      exact ⟨e, W, cells2 a b⟩) fun m18 kk18 I18 => ?_
  refine I18.live (x := 29) rfl rfl fun m19 I19 l29 => ?_
  refine I19.assign (x := 29) (v := .int (firstSlot s.mask o q : Nat)) rfl (by simp [lupd]) rfl
    (rvalue_cast_eq (I19.intv1 (x := 20) (by simp [lupd]) rfl) (Lowered.VecInt.wrap64 (by omega)))
    (admits64 (by omega)) fun m20 I20 => ?_
  refine I20.live (x := 30) rfl rfl fun m21 I21 l30 => ?_
  have l27b : (((((((((((L.set 20 m.next).set 21 m1.next).set 22 m3.next).set 23 m5.next).set 24 m7.next).set 25
      m9.next).set 26 m11.next).set 27 m14.next).set 28 m15.next).set 29 m18.next).set 30 m20.next)[27]? =
      some m14.next := by lget l27
  obtain ⟨ra, o27'⟩ := I21.cell (x := 27) (cs := [(0, .ptr, .ptr hb (s.mask + 9) 0), (8, u64, .int (s.mask : Int))])
    (cl := (0, .ptr, .ptr hb (s.mask + 9) 0)) l27b (by simp [lupd]) (by simp)
  obtain ⟨rb, -⟩ := I21.cell (x := 27) (cs := [(0, .ptr, .ptr hb (s.mask + 9) 0), (8, u64, .int (s.mask : Int))])
    (cl := (8, u64, .int (s.mask : Int))) l27b (by simp [lupd]) (by simp)
  have T21 := I21.tbl C.tbl C.fresh
  have hbsz : 9 * (s.mask + 1) ≤ (m21.blocks hb).size := by
    rcases T21.ents with ⟨e, -⟩ | ⟨hb', e, -, -, h, -⟩
    · cases e
    · cases e; exact h
  have hbown : m21.Own hb := by
    rcases T21.ents with ⟨e, -⟩ | ⟨hb', e, -, h, -⟩
    · cases e
    · cases e; exact h
  refine I21.callv (x := 30) (vs := [.ptr m14.next 0 0, .int (firstSlot s.mask o q : Nat)])
    (U := .ptr hb (s.mask + 9 + 8 * firstSlot s.mask o q) 0) rfl (by simp [lupd]) rfl
    (ops_cons (I21.opv1 (x := 28) (by simp [lupd]) rfl) (ops_cons (I21.opv1 (x := 29) (by simp [lupd]) rfl) ops_nil))
    locate_finds_prog.2.2.2.2.2.2.2.1
    (indexConstEntry_correct (.ptr m14.next 0 0) hb (s.mask + 9) 0 s.mask (firstSlot s.mask o q))
    ⟨I21.inv.fresh, rfl, by omega, o27'.root.canRead 0, ra, rb, hbown.1, by omega⟩
    (fun r m' hp => index_post slt hp) rfl fun m22 kk22 I22 => ?_
  -- `entry.key == key`.
  refine I22.live (x := 31) rfl rfl fun m23 I23 l31 => ?_
  have T23 := I23.tbl C.tbl C.fresh
  have hent23 : EntriesAt m23 hb (s.mask + 9) s := by
    rcases T23.ents with ⟨e, -⟩ | ⟨hb', e, -, -, -, h⟩
    · cases e
    · cases e; exact h
  have hbown23 : m23.Own hb := by
    rcases T23.ents with ⟨e, -⟩ | ⟨hb', e, -, h, -⟩
    · cases e
    · cases e; exact h
  refine I23.assign (x := 31) (v := .int (if k' = key then 1 else 0)) rfl (by simp [lupd]) rfl
    (rvalue_binop' (int_of_operand (I23.opat (y := 30) (cs := [(0, .ptr, .ptr hb (s.mask + 9 + 8 * firstSlot s.mask o q) 0)])
        (by simp [lupd]) (List.mem_singleton_self _) rfl hbown23 (hent23 _ slt k' v' hkv).1))
      (I23.intv1 (x := 1) (by simp [lupd, h1]) rfl) (eq32_eval hk' C.hkey))
    (admitsBool (by split <;> simp)) fun m24 I24 => ?_
  have l27c : ((((((((((((L.set 20 m.next).set 21 m1.next).set 22 m3.next).set 23 m5.next).set 24 m7.next).set 25
      m9.next).set 26 m11.next).set 27 m14.next).set 28 m15.next).set 29 m18.next).set 30 m20.next).set 31 m22.next)[27]? =
      some m14.next := by lget l27
  refine I24.dead (x := 27) rfl l27c fun I25 => ?_
  refine I25.branch1 (n := if k' = key then 1 else 0) rfl (by simp [lupd]) rfl ?_
  have e : (if (if k' = key then (1 : Int) else 0) = 0 then 4 else 6) = (if k' = key then 6 else 4) := by
    split <;> simp_all
  rw [e]
  exact K _ _ _ _ k' v' I25 (fun x hx => by simp (disch := omega) only [lupd_ne]) slt hkv (by simp [lupd])

/-- The inner loop, blocks 2, 3, 4 and 6: the reported slots tried in rank order, as `firstWith`
tries them; a slot that holds the key returned, else on to block 5. -/
theorem inner (C : LCtx m0 pb off s key cb ep P) {o : Nat} (ho : o ≤ s.mask) :
    ∀ n (q : Nat → Bool) (m : Mem) (L : List Nat) (σ : Nat → Option Cells) (kk : Nat) (found : Option Nat),
      ((List.range' 0 8).filter q).length = n → (∀ r < 8, q r = true → P o r = true) →
      LInv locateFn m0 m L σ → σ 0 = some [(0, .ptr, .ptr pb off 0)] → σ 1 = some [(0, i32, .int key)] →
      σ 4 = some [(0, u64, .int (o : Nat))] → σ 17 = some [(0, u64, .int (maskOf q : Nat))] →
      s.firstWith key (slotsOf s.mask o q) = .ok found →
      (∀ i m', found = some i → Loads m0 m' → m'.globals = m0.globals → post (.ret (some (.int (i : Nat)))) m') →
      (found = none → ∀ m' L' σ' kk', LInv locateFn m0 m' L' σ' → (∀ x, x < 17 → σ' x = σ x) →
        LFin program orc (LS m' kk' (LF locateFn L' 5 0)) post) →
      LFin program orc (LS m kk (LF locateFn L 2 0)) post := by
  intro n
  induction n with
  | zero =>
    intro q m L σ kk found hn hq I h0 h1 h4 h17 hf Kr K5
    have hnil : (List.range' 0 8).filter q = [] := List.length_eq_zero_iff.mp hn
    have hall : ∀ r < 8, q r = false := fun r hr => by
      have := List.filter_eq_nil_iff.mp hnil r (List.mem_range'.mpr ⟨r, hr, by omega⟩)
      simpa using this
    have hz : maskOf q = 0 := (maskOf_eq_zero q).mpr hall
    have hfn : found = none := by
      simp only [slotsOf, hnil, List.map_nil, TbcDs.MapM.firstWith, Res.ok.injEq] at hf
      exact hf.symm
    refine blk2 I h17 fun m1 L1 σ1 I1 hσ1 => ?_
    rw [ite_eq_left hz]
    exact K5 hfn m1 L1 σ1 kk I1 fun x hx => hσ1 x (by omega)
  | succ n ih =>
    intro q m L σ kk found hn hq I h0 h1 h4 h17 hf Kr K5
    have hne : ∃ r < 8, q r = true := by
      obtain ⟨r, hr⟩ := List.exists_mem_of_length_pos (l := (List.range' 0 8).filter q) (by omega)
      obtain ⟨hr1, hr2⟩ := List.mem_filter.mp hr
      exact ⟨r, by simp [List.mem_range'] at hr1; omega, hr2⟩
    have hz : maskOf q ≠ 0 := fun h => by
      obtain ⟨r, hr, hqr⟩ := hne
      rw [(maskOf_eq_zero q).mp h r hr] at hqr; cases hqr
    have hql := maskOf_lt q
    obtain ⟨fl, qf, qlow⟩ := firstW_maskOf q hne
    refine blk2 I h17 fun m1 L1 σ1 I1 hσ1 => ?_
    rw [ite_eq_right hz]
    refine blk3 C ho hq hne I1 (by rw [hσ1 0 (by omega)]; exact h0) (by rw [hσ1 1 (by omega)]; exact h1)
      (by rw [hσ1 4 (by omega)]; exact h4) (by rw [hσ1 17 (by omega)]; exact h17)
      fun m2 L2 σ2 kk2 k' v' I2 hσ2 slt hkv h20 => ?_
    have hsl : slotsOf s.mask o q =
        firstSlot s.mask o q :: slotsOf s.mask o (fun r => q r && r != firstW (maskOf q)) := by
      unfold slotsOf firstSlot; rw [filter_first q fl qf qlow]; rfl
    have hkey : s.keyAt (firstSlot s.mask o q) = .ok k' := by simp [TbcDs.MapM.keyAt, slt, hkv]
    rw [hsl] at hf
    simp only [TbcDs.MapM.firstWith, hkey, Res.ok_bind] at hf
    by_cases hk : k' = key
    · -- Block 6: `return index`.
      rw [ite_eq_left hk] at hf
      simp only [Res.pure_eq, Res.ok.injEq] at hf
      rw [ite_eq_left hk]
      have hM := C.lt
      have slt' : firstSlot s.mask o q < s.mask := slt
      refine I2.live (x := 32) rfl rfl fun m3 I3 l32 => ?_
      refine I3.assign (x := 32) (v := .int (firstSlot s.mask o q : Nat)) rfl (by simp [lupd]) rfl
        (rvalue_cast_eq (I3.intv1 (x := 20) (by simp [lupd, h20]) rfl) (Lowered.VecInt.wrap64 (by omega)))
        (admits64 (by omega)) fun m4 I4 => ?_
      exact I4.ret rfl (I4.opv1 (x := 32) (by simp [lupd]) rfl) fun m' ld gl => Kr _ m' hf.symm ld gl
    · -- Block 4: `matches &= matches - 1`, back to block 2.
      rw [ite_eq_right hk] at hf
      rw [ite_eq_right hk]
      have h17' : σ2 17 = some [(0, u64, .int (maskOf q : Nat))] := by
        rw [hσ2 17 (by omega), hσ1 17 (by omega)]; exact h17
      refine I2.live (x := 33) rfl rfl fun m3 I3 l33 => ?_
      refine I3.assign (x := 33) (v := .int ((1 : Nat) : Int)) rfl (by simp [lupd]) rfl (cast_const64 1 (by decide))
        (admits64 (by decide)) fun m4 I4 => ?_
      refine I4.live (x := 34) rfl rfl fun m5 I5 l34 => ?_
      refine I5.assign (x := 34) (v := .int ((maskOf q - 1 : Nat) : Int)) rfl (by simp [lupd]) rfl
        (rvalue_binop' (I5.intv1 (x := 17) (by simp [lupd, h17']) rfl) (I5.intv1 (x := 33) (by simp [lupd]) rfl)
          (Lowered.VecInt.sub_eval hql (by omega))) (admits64 (by omega)) fun m6 I6 => ?_
      have hand : m6.rvalue (LF locateFn ((L2.set 33 m2.next).set 34 m4.next) 4 4)
          (.bitop .and ⟨64, false⟩ (.copy (.var 17)) (.copy (.var 34))) =
          .ok (m6, .int (maskOf (fun r => q r && r != firstW (maskOf q)) : Nat)) := by
        rw [rvalue_bitop' (I6.intv1 (x := 17) (n := (maskOf q : Int)) (by simp [lupd, h17']) rfl)
          (I6.intv1 (x := 34) (n := ((maskOf q - 1 : Nat) : Int)) (by simp [lupd]) rfl),
          and_eval (a := maskOf q) (c := maskOf q - 1) hql (by omega), maskOf_clear q hne]
      refine I6.assign (x := 17) rfl (by simp [lupd, h17']) rfl hand (admits64 (maskOf_lt _)) fun m7 I7 => ?_
      have hn' : ((List.range' 0 8).filter fun r => q r && r != firstW (maskOf q)).length = n := by
        rw [filter_first q fl qf qlow] at hn; simpa using hn
      have hσ : ∀ x, x < 17 → lupd (lupd (lupd (lupd (lupd σ2 33 (some [])) 33 (some [(0, u64, .int ((1 : Nat) : Int))]))
          34 (some [])) 34 (some [(0, u64, .int ((maskOf q - 1 : Nat) : Int))])) 17
          (some [(0, u64, .int (maskOf (fun r => q r && r != firstW (maskOf q)) : Nat))]) x = σ x := by
        intro x hx
        simp (disch := omega) only [lupd_ne]
        rw [hσ2 x (by omega), hσ1 x (by omega)]
      refine LInv.goto rfl (ih _ m7 _ _ _ found hn' (fun r hr h => hq r hr (by simp at h; exact h.1)) I7
        (by rw [hσ 0 (by omega)]; exact h0) (by rw [hσ 1 (by omega)]; exact h1) (by rw [hσ 4 (by omega)]; exact h4)
        (by simp [lupd]) hf Kr fun hfn m' L' σ' kk' I' hσ' => K5 hfn m' L' σ' kk' I' fun x hx => by
          rw [hσ' x hx, hσ x hx])

/-- Block 5, then 7 or 8: `matchEmpty` of the group, `not_found` when it has an empty slot, else the
next offset and stride, back to block 1. -/
theorem blk5 (C : LCtx m0 pb off s key cb ep P) {o st : Nat} (ho : o ≤ s.mask) (hst : st + 8 ≤ 2 ^ 62) {m : Mem}
    {L : List Nat} {σ : Nat → Option Cells} {kk : Nat} (I : LInv locateFn m0 m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h4 : σ 4 = some [(0, u64, .int (o : Nat))])
    (h8 : σ 8 = some [(0, u64, .int (st : Nat))]) (h10 : σ 10 = some [(0, u64, .int (grpWord s o : Nat))])
    (Kn : (∃ r < 8, s.control (o + r) = .empty) → ∀ m', Loads m0 m' → m'.globals = m0.globals →
      post (.ret (some (.int 18446744073709551615))) m')
    (K1 : (¬ ∃ r < 8, s.control (o + r) = .empty) → ∀ m' L' σ' kk', LInv locateFn m0 m' L' σ' →
      (∀ x, x < 4 → σ' x = σ x) → σ' 4 = some [(0, u64, .int ((o + st + 8) % (s.mask + 1) : Nat))] →
      σ' 8 = some [(0, u64, .int (st + 8 : Nat))] → LFin program orc (LS m' kk' (LF locateFn L' 1 0)) post) :
    LFin program orc (LS m kk (LF locateFn L 5 0)) post := by
  have hM := C.lt
  have hc : ∀ r < 8, ∀ b, s.control (o + r) = .full b → b < 128 := fun r hr b h => C.bits _ (by omega) b h
  have hE := matchEmptyW_wordOf (fun r => s.control (o + r)) hc
  refine I.live (x := 35) rfl rfl fun m1 I1 l35 => ?_
  refine I1.callv (x := 35) (vs := [.int (grpWord s o : Nat)])
    (U := .int (maskOf (fun r => s.control (o + r) == .empty) : Nat)) rfl (by simp [lupd]) rfl
    (ops_cons (I1.opv1 (x := 10) (by simp [lupd, h10]) rfl) ops_nil) locate_finds_prog.2.2.2.2.2.2.2.2.1
    (matchEmpty_correct (grpWord s o)) ⟨I1.inv.fresh, rfl, grpWord_lt s o⟩
    (fun r m' hp => by
      obtain ⟨e, ld⟩ := ret_post hp
      unfold grpWord at e; rw [hE] at e
      exact ⟨e, ld⟩) (admits64 (maskOf_lt _)) fun m2 kk2 I2 => ?_
  refine I2.live (x := 36) rfl rfl fun m3 I3 l36 => ?_
  refine I3.assign (x := 36) (v := .int ((0 : Nat) : Int)) rfl (by simp [lupd]) rfl (cast_const64 0 (by decide))
    (admits64 (by decide)) fun m4 I4 => ?_
  refine I4.live (x := 37) rfl rfl fun m5 I5 l37 => ?_
  have hl := maskOf_lt fun r => s.control (o + r) == .empty
  refine I5.assign (x := 37) rfl (by simp [lupd]) rfl
    (rvalue_binop' (I5.intv1 (x := 35) (by simp [lupd]) rfl) (I5.intv1 (x := 36) (n := ((0 : Nat) : Int)) (by simp [lupd]) rfl)
      (Lowered.VecInt.ne_eval (b := 0) hl (by decide)))
    (admitsBool (by split <;> simp)) fun m6 I6 => ?_
  refine I6.branch1 (n := if maskOf (fun r => s.control (o + r) == .empty) = 0 then 0 else 1) rfl (by simp [lupd]) rfl ?_
  by_cases hz : maskOf (fun r => s.control (o + r) == .empty) = 0
  · -- Block 8: the next group.
    have hno : ¬ ∃ r < 8, s.control (o + r) = .empty := fun ⟨r, hr, he⟩ => by
      have := (maskOf_eq_zero _).mp hz r hr
      simp [he] at this
    simp only [hz, ite_true]
    refine I6.assign (x := 8) (v := .int ((st + 8 : Nat) : Int)) rfl (by simp [lupd, h8]) rfl
      (rvalue_binop' (I6.intv1 (x := 8) (by simp [lupd, h8]) rfl) (int_const _)
        (Lowered.VecInt.add_eval (b := 8) (by omega) (by decide) (by omega))) (admits64 (by omega)) fun m7 I7 => ?_
    refine I7.live (x := 38) rfl rfl fun m8 I8 l38 => ?_
    refine I8.assign (x := 38) (v := .int ((st + 8 : Nat) : Int)) rfl (by simp [lupd]) rfl
      (rvalue_cast_eq (I8.intv1 (x := 8) (by simp [lupd]) rfl) (Lowered.VecInt.wrap64 (by omega)))
      (admits64 (by omega)) fun m9 I9 => ?_
    refine I9.live (x := 39) rfl rfl fun m10 I10 l39 => ?_
    refine I10.assign (x := 39) (v := .int ((o + (st + 8) : Nat) : Int)) rfl (by simp [lupd]) rfl
      (rvalue_binop' (I10.intv1 (x := 4) (n := (o : Int)) (by simp [lupd, h4]) rfl)
        (I10.intv1 (x := 38) (n := ((st + 8 : Nat) : Int)) (by simp [lupd]) rfl)
        (Lowered.VecInt.add_eval (by omega) (by omega) (by omega))) (admits64 (by omega)) fun m11 I11 => ?_
    refine I11.live (x := 40) rfl rfl fun m12 I12 l40 => ?_
    have T12 := I12.tbl C.tbl C.fresh
    refine I12.assign (x := 40) (v := .int (s.mask : Int)) rfl (by simp [lupd]) rfl
      (rvalue_cast_eq (int_of_operand (I12.opat (y := 0) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [lupd, h0])
        (List.mem_singleton_self _) rfl T12.own T12.mask)) (Lowered.VecInt.wrap64 (by omega))) (admits64 (by omega))
      fun m13 I13 => ?_
    refine I13.live (x := 41) rfl rfl fun m14 I14 l41 => ?_
    obtain ⟨j, hj⟩ := C.inv.1
    have hmod := Nat.mod_lt (o + (st + 8)) (show 0 < s.mask + 1 by omega)
    refine I14.assign (x := 41) (v := .int ((o + (st + 8)) % (s.mask + 1) : Nat)) rfl (by simp [lupd]) rfl
      (by
        rw [rvalue_bitop' (I14.intv1 (x := 39) (n := ((o + (st + 8) : Nat) : Int)) (by simp [lupd]) rfl)
          (I14.intv1 (x := 40) (n := (s.mask : Int)) (by simp [lupd]) rfl), and_mask_eval (by omega) (by omega) hj])
      (admits64 (by omega)) fun m15 I15 => ?_
    refine I15.assign (x := 4) (v := .int ((o + (st + 8)) % (s.mask + 1) : Nat)) rfl (by simp [lupd, h4]) rfl
      (I15.opv1 (x := 41) (by simp [lupd]) rfl) (admits64 (by omega)) fun m16 I16 => ?_
    refine LInv.goto rfl (K1 hno _ _ _ _ I16 (fun x hx => by simp (disch := omega) only [lupd_ne]) ?_ (by simp [lupd]))
    simp only [lupd_self]
    rw [show o + st + 8 = o + (st + 8) by omega]
  · -- Block 7: `not_found`.
    have hyes : ∃ r < 8, s.control (o + r) = .empty := by
      apply Classical.byContradiction
      intro hn
      exact hz ((maskOf_eq_zero _).mpr fun r hr => by
        cases h : s.control (o + r) <;> simp_all)
    simp only [hz, ite_false]
    exact I6.ret rfl (op_const _) (Kn hyes)

/-- What `locate` returns for the model's result: the slot, or `not_found`. -/
def locEnc : Option Nat → Int
  | none => 18446744073709551615
  | some i => i

/-- `locate` returned the model's result and only loaded. -/
def LocFinal (m0 : Mem) (res : Option Nat) (r : Outcome) (m' : Mem) : Prop :=
  r = .ret (some (.int (locEnc res))) ∧ Loads m0 m' ∧ m'.globals = m0.globals

/-- The model's `reports`, with `extra` the ranks `match` reports, is what `match` reports. -/
theorem reports_P (C : LCtx m0 pb off s key cb ep P) {o : Nat} (ho : o ≤ s.mask) :
    ∀ r < 8, TbcDs.MapM.reports (tag key) P o r (s.control (o + r)) = P o r := by
  intro r hr
  obtain ⟨-, h1, h2⟩ := C.pm o ho
  unfold TbcDs.MapM.reports
  cases hp : P o r
  · have : s.control (o + r) ≠ .full (tag key) := fun e => by rw [h2 r hr e] at hp; cases hp
    simp [this]
  · simp [h1 r hr hp]

/-- The outer loop: from block 1 at the offset and stride the model's `locate` takes, the run ends
with the model's result. -/
theorem outer (C : LCtx m0 pb off s key cb ep P) :
    ∀ fuel o st (m : Mem) (L : List Nat) (σ : Nat → Option Cells) (kk : Nat) (res : Option Nat),
      LInv locateFn m0 m L σ → σ 0 = some [(0, .ptr, .ptr pb off 0)] → σ 1 = some [(0, i32, .int key)] →
      σ 3 = some [(0, u8, .int (tag key : Nat))] → σ 4 = some [(0, u64, .int (o : Nat))] →
      σ 8 = some [(0, u64, .int (st : Nat))] → o ≤ s.mask → st + 8 * fuel ≤ 2 ^ 62 →
      s.locate (tag key) P key fuel o st = .ok res →
      LFin program orc (LS m kk (LF locateFn L 1 0)) (LocFinal m0 res) := by
  intro fuel
  induction fuel with
  | zero => intro o st m L σ kk res _ _ _ _ _ _ _ _ hl; simp [TbcDs.MapM.locate] at hl
  | succ fuel ih =>
    intro o st m L σ kk res I h0 h1 h3 h4 h8 ho hst hl
    have hc : s.candidates (tag key) P o 8 = .ok (slotsOf s.mask o (P o)) :=
      candidates_eq (bits := tag key) (extra := P) (m := s) ho (reports_P C ho) 8 (Nat.le_refl _)
    obtain ⟨e, he, hiff⟩ := hasEmpty_iff (m := s) ho
    simp only [TbcDs.MapM.locate, hc, Res.ok_bind] at hl
    cases hf : s.firstWith key (slotsOf s.mask o (P o)) with
    | trap => rw [hf] at hl; simp at hl
    | ub => rw [hf] at hl; simp at hl
    | ok found =>
      rw [hf] at hl
      simp only [Res.ok_bind] at hl
      refine blk1 C I h0 h3 h4 ho fun m1 L1 σ1 kk1 I1 hσ1 h10 h17 => ?_
      refine inner C ho _ (P o) m1 L1 σ1 kk1 found rfl (fun r _ h => h) I1 (by rw [hσ1 0 (by omega)]; exact h0)
        (by rw [hσ1 1 (by omega)]; exact h1) (by rw [hσ1 4 (by omega)]; exact h4) h17 hf ?_ ?_
      · intro i m' hi ld gl
        subst hi
        simp only [Res.pure_eq, Res.ok.injEq] at hl
        subst hl
        exact ⟨rfl, ld, gl⟩
      · intro hfn m2 L2 σ2 kk2 I2 hσ2
        subst hfn
        simp only [he, Res.ok_bind] at hl
        have hσ21 : ∀ x, x < 10 → σ2 x = σ x := fun x hx => by rw [hσ2 x (by omega), hσ1 x hx]
        refine blk5 C (st := st) ho (by omega) I2 (by rw [hσ21 0 (by omega)]; exact h0) (by rw [hσ21 4 (by omega)]; exact h4)
          (by rw [hσ21 8 (by omega)]; exact h8) (by rw [hσ2 10 (by omega)]; exact h10) ?_ ?_
        · intro hyes m' ld gl
          have : e = true := hiff.mpr hyes
          subst this
          simp only [ite_true, Res.pure_eq, Res.ok.injEq] at hl
          subst hl
          exact ⟨rfl, ld, gl⟩
        · intro hno m3 L3 σ3 kk3 I3 hσ3 h4' h8'
          have : e = false := by
            cases e
            · rfl
            · exact absurd (hiff.mp rfl) hno
          subst this
          simp only [Bool.false_eq_true, ite_false] at hl
          exact ih _ _ m3 L3 σ3 kk3 res I3 (by rw [hσ3 0 (by omega), hσ21 0 (by omega)]; exact h0)
            (by rw [hσ3 1 (by omega), hσ21 1 (by omega)]; exact h1) (by rw [hσ3 3 (by omega), hσ21 3 (by omega)]; exact h3)
            h4' h8' (Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))) (by omega) hl

theorem hashOf_lt (k : Int) : hashOf k < 2 ^ 64 := by unfold hashOf; omega

/-- Block 0: the key's byte, the probe's start `(hash >> 7) & mask` and the stride 0. -/
theorem blk0 (C : LCtx m0 pb off s key cb ep P) {m : Mem} {L : List Nat} {σ : Nat → Option Cells} {kk : Nat}
    (I : LInv locateFn m0 m L σ) (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)])
    (h2 : σ 2 = some [(0, u64, .int (hashOf key : Nat))])
    (K : ∀ m' L' σ' kk', LInv locateFn m0 m' L' σ' → (∀ x, x < 3 → σ' x = σ x) →
      σ' 3 = some [(0, u8, .int (tag key : Nat))] → σ' 4 = some [(0, u64, .int (start s.mask key : Nat))] →
      σ' 8 = some [(0, u64, .int ((0 : Nat) : Int))] → LFin program orc (LS m' kk' (LF locateFn L' 1 0)) post) :
    LFin program orc (LS m kk (LF locateFn L 0 0)) post := by
  have hM := C.lt
  have hh := hashOf_lt key
  have htag : tag key < 128 := Nat.mod_lt _ (by decide)
  obtain ⟨j, hj⟩ := C.inv.1
  refine I.live (x := 3) rfl rfl fun m1 I1 l3 => ?_
  refine I1.callv (x := 3) (vs := [.int (hashOf key : Nat)]) (U := .int (tag key : Nat)) rfl (by simp [lupd]) rfl
    (ops_cons (I1.opv1 (x := 2) (by simp [lupd, h2]) rfl) ops_nil) locate_finds_prog.1 (tagOf_correct (hashOf key) hh)
    ⟨I1.inv.fresh, rfl⟩ (fun r m' hp => ret_post hp) (by simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
    fun m2 kk2 I2 => ?_
  refine I2.live (x := 4) rfl rfl fun m3 I3 l4 => ?_
  refine I3.live (x := 5) rfl rfl fun m4 I4 l5 => ?_
  refine I4.assign (x := 5) (v := .int (hashOf key / 128 : Nat)) rfl (by simp [lupd]) rfl
    (rvalue_shift' (I4.intv1 (x := 2) (by simp [lupd, h2]) rfl) (int_const 7) (shr7_eval hh)) (admits64 (by omega))
    fun m5 I5 => ?_
  refine I5.live (x := 6) rfl rfl fun m6 I6 l6 => ?_
  have T6 := I6.tbl C.tbl C.fresh
  refine I6.assign (x := 6) (v := .int (s.mask : Int)) rfl (by simp [lupd]) rfl
    (rvalue_cast_eq (int_of_operand (I6.opat (y := 0) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [lupd, h0])
      (List.mem_singleton_self _) rfl T6.own T6.mask)) (Lowered.VecInt.wrap64 (by omega))) (admits64 (by omega))
    fun m7 I7 => ?_
  refine I7.live (x := 7) rfl rfl fun m8 I8 l7 => ?_
  have hst : start s.mask key < s.mask + 1 := Nat.mod_lt _ (Nat.succ_pos _)
  refine I8.assign (x := 7) (v := .int (start s.mask key : Nat)) rfl (by simp [lupd]) rfl
    (by
      rw [rvalue_bitop' (I8.intv1 (x := 5) (n := ((hashOf key / 128 : Nat) : Int)) (by simp [lupd]) rfl)
        (I8.intv1 (x := 6) (n := (s.mask : Int)) (by simp [lupd]) rfl), and_mask_eval (by omega) (by omega) hj]
      rfl)
    (admits64 (by omega)) fun m9 I9 => ?_
  refine I9.assign (x := 4) (v := .int (start s.mask key : Nat)) rfl (by simp [lupd]) rfl
    (I9.opv1 (x := 7) (by simp [lupd]) rfl) (admits64 (by omega)) fun m10 I10 => ?_
  refine I10.live (x := 8) rfl rfl fun m11 I11 l8 => ?_
  refine I11.live (x := 9) rfl rfl fun m12 I12 l9 => ?_
  refine I12.assign (x := 9) (v := .int ((0 : Nat) : Int)) rfl (by simp [lupd]) rfl (cast_const64 0 (by decide))
    (admits64 (by decide)) fun m13 I13 => ?_
  refine I13.assign (x := 8) (v := .int ((0 : Nat) : Int)) rfl (by simp [lupd]) rfl
    (I13.opv1 (x := 9) (by simp [lupd]) rfl) (admits64 (by decide)) fun m14 I14 => ?_
  exact LInv.goto rfl (K _ _ _ _ I14 (fun x hx => by simp (disch := omega) only [lupd_ne]) (by simp [lupd])
    (by simp [lupd]) (by simp [lupd]))

end Loop

/-- The entry: the parameters `this`, `key` and `hash` in locals 0, 1 and 2. -/
def locParams (pb off : Nat) (k : Int) : Nat → Option Cells :=
  lupd (lupd (lupd (fun _ => none) 0 (some [(0, .ptr, .ptr pb off 0)])) 1 (some [(0, i32, .int k)])) 2
    (some [(0, u64, .int (hashOf k : Nat))])

/-- The ranks `match` reports at each offset of the table, chosen once for all of them. -/
theorem match_ranks {m : Mem} {pb off g : Nat} {st : MapState} (hmap : MapAt m pb off g st) (k : Int) :
    ∃ P : Nat → Nat → Bool, ∀ o ≤ st.map.mask, matchW (grpWord st.map o) (tag k) = maskOf (P o) ∧
      (∀ r < 8, P o r = true → (st.map.control (o + r)).isFull = true) ∧
      ∀ r < 8, st.map.control (o + r) = .full (tag k) → P o r = true := by
  have hc : ∀ o ≤ st.map.mask, ∀ r < 8, ∀ b, st.map.control (o + r) = .full b → b < 128 :=
    fun o ho r hr b h => hmap.bits _ (by omega) b h
  have := Classical.axiomOfChoice (β := fun _ => Nat → Bool)
    (r := fun o p => o ≤ st.map.mask → matchW (grpWord st.map o) (tag k) = maskOf p ∧
      (∀ r < 8, p r = true → (st.map.control (o + r)).isFull = true) ∧
      ∀ r < 8, st.map.control (o + r) = .full (tag k) → p r = true) fun o => by
    by_cases ho : o ≤ st.map.mask
    · obtain ⟨p, h1, h2, h3⟩ := matchW_wordOf (fun r => st.map.control (o + r)) (hc o ho) (tag k) (Nat.mod_lt _ (by decide))
      refine ⟨p, fun _ => ⟨?_, h2, h3⟩⟩
      unfold grpWord; exact h1
    · exact ⟨fun _ => false, fun h => absurd h ho⟩
  obtain ⟨P, hP⟩ := this
  exact ⟨P, fun o ho => hP o ho⟩

/-- The model's lookup from the key's probe start ends, with the fuel the C++ stride allows. -/
theorem locate_fuel {m : Mem} {pb off g : Nat} {st : MapState} (hmap : MapAt m pb off g st) (k : Int)
    (P : Nat → Nat → Bool) :
    ∃ F res, st.map.locate (tag k) P k F (start st.map.mask k) 0 = .ok res ∧ 8 * F ≤ 2 ^ 62 := by
  have hs : start st.map.mask k ≤ st.map.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
  have nt : ∃ F, st.map.locate (tag k) P k F (start st.map.mask k) 0 ≠ .trap ∧ 8 * F ≤ 2 ^ 62 := by
    rcases hmap.storage with ⟨h0, -⟩ | ⟨h7, hg, hpd, -⟩
    · refine ⟨1, ?_, by decide⟩
      have := TbcDs.MapM.locate_ends_empty (bits := tag k) (extra := P) hmap.inv h0 k
      rwa [show start st.map.mask k = 0 by simp [start, h0, Nat.mod_one]]
    · obtain ⟨j, hj⟩ := hmap.inv.1
      obtain ⟨j', rfl⟩ : ∃ j', j = j' + 3 := by
        match j, hj with
        | 0, hj => simp at hj; omega
        | 1, hj => simp at hj; omega
        | 2, hj => simp at hj; omega
        | j' + 3, _ => exact ⟨j', rfl⟩
      obtain ⟨e, he, hemp⟩ := TbcDs.MapM.empty_of_count (m := st.map) (by omega)
      refine ⟨2 ^ j', TbcDs.MapM.locate_ends hmap.inv hj he hemp k hs, ?_⟩
      have : 2 ^ (j' + 3) = 8 * 2 ^ j' := by rw [Nat.pow_add]; simp [Nat.mul_comm]
      simp only [ptrdiffMax] at hpd
      omega
  obtain ⟨F, hnt, hF⟩ := nt
  have hnu := (TbcDs.MapM.locate_safe (bits := tag k) (extra := P) hmap.inv k F _ 0 hs).1
  cases h : st.map.locate (tag k) P k F (start st.map.mask k) 0 with
  | ok res => exact ⟨F, res, h, hF⟩
  | trap => exact absurd h hnt
  | ub => exact absurd h hnu

end LocateProof

open LocateProof

theorem locate_correct (pb off g : Nat) (st : MapState) (k : Int) (hk : IntOk k) :
    Triple program locateFn (MapPre pb off g st [.int k, .int (hashOf k)]) (LocatePost pb off g st k) := by
  intro orc m vs kk ⟨fresh, hvs, hmap⟩
  subst hvs
  obtain ⟨cb, ep, T0⟩ := hmap.locTbl
  obtain ⟨P, hP⟩ := match_ranks hmap k
  have C : LCtx m pb off st.map k cb ep P := ⟨fresh, T0, hmap.inv, hmap.locMaskLt, hmap.bits, hmap.keys, hk, hP⟩
  obtain ⟨F, res, hres, hF⟩ := locate_fuel hmap k P
  have hs : start st.map.mask k ≤ st.map.mask := Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
  have hh := hashOf_lt k
  have hacc : locateFn.accepts [.ptr pb off 0, .int k, .int (hashOf k)] = true := by
    obtain ⟨h1, h2⟩ := hk
    simp [Func.accepts, locateFn, MemTy.admits, TbcCore.IntTy.holds]
    omega
  show LFin program orc (locateFn.call m _ kk) (LocatePost pb off g st k m _)
  rw [enter_call kk hacc]
  have v0 := enter_param (f := locateFn) (m := m) (vs := [.ptr pb off 0, .int k, .int (hashOf k)]) (i := 0)
    (ty := .ptr) rfl rfl rfl
  have v1 := enter_param (f := locateFn) (m := m) (vs := [.ptr pb off 0, .int k, .int (hashOf k)]) (i := 1)
    (ty := i32) rfl rfl (by obtain ⟨h1, h2⟩ := hk; simp [MemTy.admits, TbcCore.IntTy.holds]; omega)
  have v2 := enter_param (f := locateFn) (m := m) (vs := [.ptr pb off 0, .int k, .int (hashOf k)]) (i := 2)
    (ty := u64) rfl rfl (admits64 hh)
  have I0 : LInv locateFn m (m.allocLocals locateFn.locals [.ptr pb off 0, .int k, .int (hashOf k)]).1
      (List.range' m.next locateFn.locals.length) (locParams pb off k) := by
    refine LInv.enter fresh _ fun x cs hx => ?_
    unfold locParams at hx
    by_cases e2 : x = 2
    · subst e2; simp only [lupd_self, Option.some.injEq] at hx; subst hx
      exact ⟨_, _, v2.loc.1, v2.loc.2, v2.own, v2.size, by simpa using v2.read⟩
    by_cases e1 : x = 1
    · subst e1; simp [lupd] at hx; subst hx
      exact ⟨_, _, v1.loc.1, v1.loc.2, v1.own, v1.size, by simpa using v1.read⟩
    by_cases e0 : x = 0
    · subst e0; simp [lupd] at hx; subst hx
      exact ⟨_, _, v0.loc.1, v0.loc.2, v0.own, v0.size, by simpa using v0.read⟩
    simp [lupd, e0, e1, e2] at hx
  refine (blk0 (orc := orc) C I0 (by simp [locParams, lupd]) (by simp [locParams, lupd])
    fun m' L' σ' kk' I' hσ h3 h4 h8 => outer C F _ 0 m' L' σ' kk' res I'
      (by rw [hσ 0 (by omega)]; simp [locParams, lupd]) (by rw [hσ 1 (by omega)]; simp [locParams, lupd]) h3 h4 h8 hs
      (by omega) hres).mono ?_
  intro r m' ⟨hr, ld, gl⟩
  subst hr
  refine ⟨ld, hmap.locKeep fresh ld gl, ?_⟩
  cases res with
  | none =>
    refine Or.inl ⟨by decide, fun v ⟨i, hi, hf, hkv⟩ => ?_⟩
    have h7 : 7 ≤ st.map.mask := by
      rcases hmap.storage with ⟨h0, -⟩ | ⟨h7, -⟩
      · omega
      · exact h7
    obtain ⟨F', j, hj⟩ := TbcDs.MapM.locate_finds (extra := P) hmap.inv h7 hmap.probe hi hf hkv hs
    have a := locate_fuel_add _ _ _ _ hres F'
    have b := locate_fuel_add _ _ _ _ hj F
    rw [Nat.add_comm F' F, a] at b
    cases b
  | some i =>
    obtain ⟨hi, v, hv⟩ := (TbcDs.MapM.locate_safe (bits := tag k) (extra := P) hmap.inv k F _ 0 hs).2 i hres
    exact Or.inr ⟨i, v, rfl, hi, locate_full hmap.inv F _ 0 i hs hres, hv⟩

/-! ## `find` and `contains`: `hashOf`, then `locate` -/

namespace LocateProof

/-- What `locate` returns, as its callers see it: `not_found` when the map does not hold the key,
else the full slot that holds it. -/
def LocRes (s : TbcDs.MapM Int Int) (k : Int) (U : Value) : Prop :=
  ∃ n : Nat, U = .int n ∧ ((n = 2 ^ 64 - 1 ∧ ∀ v, ¬ s.Holds k v) ∨
    ∃ v, n < s.mask ∧ (s.control n).isFull = true ∧ s.entries n = some (k, v))

theorem locate_post_res {pb off g : Nat} {st : MapState} {k : Int} {m m' : Mem} {vs : List Value} {r : Outcome}
    (hM : st.map.mask < 2 ^ 60) (h : LocatePost pb off g st k m vs r m') :
    ∃ U, r = .ret (some U) ∧ Loads m m' ∧ (u64 : MemTy).admits U = true ∧ LocRes st.map k U := by
  match r, h with
  | .ret (some (.int x)), ⟨ld, _, hx⟩ =>
    rcases hx with ⟨rfl, hn⟩ | ⟨i, v, rfl, hi, hf, he⟩
    · exact ⟨_, rfl, ld, by decide, 2 ^ 64 - 1, by decide, Or.inl ⟨rfl, hn⟩⟩
    · exact ⟨_, rfl, ld, admits64 (by omega), i, rfl, Or.inr ⟨v, hi, hf, he⟩⟩
  | .ret (some (.ptr _ _ _)), h => exact h.elim
  | .ret (some .null), h => exact h.elim
  | .ret none, h => exact h.elim
  | .trap, h => exact h.elim
  | .unwind _, h => exact h.elim

end LocateProof

theorem find_correct (pb off g : Nat) (st : MapState) (k : Int) (hk : IntOk k) :
    Triple program findFn (MapPre pb off g st [.int k]) (FindPost pb off g st k) := by
  intro orc m vs kk ⟨fresh, hvs, hmap⟩
  subst hvs
  have hM := hmap.locMaskLt
  have hh := hashOf_lt k
  have plt := locate_own_lt hmap.own fresh
  have hacc : findFn.accepts [.ptr pb off 0, .int k] = true := by
    obtain ⟨h1, h2⟩ := hk
    simp [Func.accepts, findFn, MemTy.admits, TbcCore.IntTy.holds]
    omega
  have adk : (i32 : MemTy).admits (.int k) = true := by
    obtain ⟨h1, h2⟩ := hk; simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  show LFin program orc (findFn.call m _ kk) (FindPost pb off g st k m _)
  rw [enter_call kk hacc]
  have v0 := enter_param (f := findFn) (m := m) (vs := [.ptr pb off 0, .int k]) (i := 0) (ty := .ptr) rfl rfl rfl
  have v1 := enter_param (f := findFn) (m := m) (vs := [.ptr pb off 0, .int k]) (i := 1) (ty := i32) rfl rfl adk
  have I0 : LInv findFn m (m.allocLocals findFn.locals [.ptr pb off 0, .int k]).1
      (List.range' m.next findFn.locals.length)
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
    (ops_cons (I4.opv1 (x := 1) (by simp [lupd]) rfl) ops_nil) locate_finds_prog.2.2.2.2.2.2.2.2.2.1
    (hashOf_correct k hk) ⟨I4.inv.fresh, rfl⟩ (fun r m' hp => ret_post hp) (admits64 hh) fun m5 kk5 I5 => ?_
  refine I5.callvQ (x := 2) (vs := [.ptr pb off 0, .int k, .int (hashOf k : Nat)]) (Q := LocRes st.map k) rfl
    (by simp [lupd]) rfl
    (ops_cons (I5.opv1 (x := 0) (by simp [lupd]) rfl) (ops_cons (I5.opv1 (x := 3) (by simp [lupd]) rfl)
      (ops_cons (I5.opv1 (x := 4) (by simp [lupd]) rfl) ops_nil)))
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
    have hblt := locate_own_lt S.own fresh
    refine I9.live (x := 7) rfl rfl fun m10 I10 l7 => ?_
    refine I10.live (x := 8) rfl rfl fun m11 I11 l8 => ?_
    have l7a : ((((((List.range' m.next findFn.locals.length).set 2 m.next).set 3 m1.next).set 4 m3.next).set 5
        m6.next).set 6 m7.next |>.set 7 m9.next |>.set 8 m10.next)[7]? = some m9.next := by lget l7
    refine I11.assign (x := 8) rfl (by simp [lupd]) rfl (LInv.addr l7a) rfl fun m12 I12 => ?_
    obtain ⟨o7, s7, ge7, -⟩ := I12.blk (x := 7) l7a (by simp [lupd]) rfl
    refine I12.calln (x := 7) (c := m9.next) (vs := [.ptr m9.next 0 0, .ptr pb off 0])
      (cells := [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Int))]) rfl l7a (by simp [lupd])
      (ops_cons (I12.opv1 (x := 8) (by simp [lupd]) rfl) (ops_cons (I12.opv1 (x := 0) (by simp [lupd]) rfl) ops_nil))
      locate_finds_prog.2.2.2.2.2.2.1 (entriesView_correct (.ptr m9.next 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
      ⟨I12.inv.fresh, rfl, Lowered.BoxInt.Mem.Root.canWrite o7.root 0, fun _ _ _ e => by cases e; rw [s7]; decide,
        I12.own0 plt hmap.own, by rw [I12.size0 plt hmap.own]; exact hmap.fits, by rw [I12.read0 plt]; exact re,
        by rw [I12.read0 plt]; exact hmap.mask, by show st.map.mask < 2 ^ 64; omega,
        Or.inr ⟨hb, _, rfl, (I12.own0 hblt S.own).1⟩, fun rb _ _ e => by cases e; omega⟩
      (fun r m' hp => by
        obtain ⟨e, W, a, b⟩ := fv_post hp
        exact ⟨e, W, cells2 a b⟩) fun m13 kk13 I13 => ?_
    refine I13.live (x := 9) rfl rfl fun m14 I14 l9 => ?_
    have l7b : (((((((List.range' m.next findFn.locals.length).set 2 m.next).set 3 m1.next).set 4 m3.next).set 5
        m6.next).set 6 m7.next |>.set 7 m9.next |>.set 8 m10.next).set 9 m13.next)[7]? = some m9.next := by lget l7
    obtain ⟨ra, o7'⟩ := I14.cell (x := 7) (cs := [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Int))])
      (cl := (0, .ptr, .ptr hb (st.map.mask + 9) 0)) l7b (by simp [lupd]) (by simp)
    obtain ⟨rb, -⟩ := I14.cell (x := 7) (cs := [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Int))])
      (cl := (8, u64, .int (st.map.mask : Int))) l7b (by simp [lupd]) (by simp)
    have hbown14 := I14.own0 hblt S.own
    have hbsz14 : (m14.blocks hb).size = 9 * (st.map.mask + 1) := by rw [I14.size0 hblt S.own, S.size]
    refine I14.callv (x := 9) (vs := [.ptr m9.next 0 0, .int (n : Nat)]) (U := .ptr hb (st.map.mask + 9 + 8 * n) 0) rfl
      (by simp [lupd]) rfl
      (ops_cons (I14.opv1 (x := 8) (by simp [lupd]) rfl) (ops_cons (I14.opv1 (x := 2) (by simp [lupd]) rfl) ops_nil))
      locate_finds_prog.2.2.2.2.2.2.2.1 (indexConstEntry_correct (.ptr m9.next 0 0) hb (st.map.mask + 9) 0 st.map.mask n)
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

theorem contains_correct (pb off g : Nat) (st : MapState) (k : Int) (hk : IntOk k) :
    Triple program containsFn (MapPre pb off g st [.int k]) (ContainsPost pb off g st k) := by
  intro orc m vs kk ⟨fresh, hvs, hmap⟩
  subst hvs
  have hM := hmap.locMaskLt
  have hh := hashOf_lt k
  have hacc : containsFn.accepts [.ptr pb off 0, .int k] = true := by
    obtain ⟨h1, h2⟩ := hk
    simp [Func.accepts, containsFn, MemTy.admits, TbcCore.IntTy.holds]
    omega
  have adk : (i32 : MemTy).admits (.int k) = true := by
    obtain ⟨h1, h2⟩ := hk; simp [MemTy.admits, TbcCore.IntTy.holds]; omega
  show LFin program orc (containsFn.call m _ kk) (ContainsPost pb off g st k m _)
  rw [enter_call kk hacc]
  have v0 := enter_param (f := containsFn) (m := m) (vs := [.ptr pb off 0, .int k]) (i := 0) (ty := .ptr) rfl rfl rfl
  have v1 := enter_param (f := containsFn) (m := m) (vs := [.ptr pb off 0, .int k]) (i := 1) (ty := i32) rfl rfl adk
  have I0 : LInv containsFn m (m.allocLocals containsFn.locals [.ptr pb off 0, .int k]).1
      (List.range' m.next containsFn.locals.length)
      (lupd (lupd (fun _ => none) 0 (some [(0, .ptr, .ptr pb off 0)])) 1 (some [(0, i32, .int k)])) := by
    refine LInv.enter fresh _ fun x cs hx => ?_
    by_cases e1 : x = 1
    · subst e1; simp only [lupd_self, Option.some.injEq] at hx; subst hx
      exact ⟨_, _, v1.loc.1, v1.loc.2, v1.own, v1.size, by simpa using v1.read⟩
    by_cases e0 : x = 0
    · subst e0; simp [lupd] at hx; subst hx
      exact ⟨_, _, v0.loc.1, v0.loc.2, v0.own, v0.size, by simpa using v0.read⟩
    simp [lupd, e0, e1] at hx
  refine I0.live (x := 2) rfl rfl fun m1 I1 l2 => ?_
  refine I1.assign (x := 2) (v := .int k) rfl (by simp [lupd]) rfl (I1.opv1 (x := 1) (by simp [lupd]) rfl) adk
    fun m2 I2 => ?_
  refine I2.live (x := 3) rfl rfl fun m3 I3 l3 => ?_
  refine I3.callv (x := 3) (vs := [.int k]) (U := .int (hashOf k : Nat)) rfl (by simp [lupd]) rfl
    (ops_cons (I3.opv1 (x := 1) (by simp [lupd]) rfl) ops_nil) locate_finds_prog.2.2.2.2.2.2.2.2.2.1
    (hashOf_correct k hk) ⟨I3.inv.fresh, rfl⟩ (fun r m' hp => ret_post hp) (admits64 hh) fun m4 kk4 I4 => ?_
  refine I4.live (x := 4) rfl rfl fun m5 I5 l4 => ?_
  refine I5.callvQ (x := 4) (vs := [.ptr pb off 0, .int k, .int (hashOf k : Nat)]) (Q := LocRes st.map k) rfl
    (by simp [lupd]) rfl
    (ops_cons (I5.opv1 (x := 0) (by simp [lupd]) rfl) (ops_cons (I5.opv1 (x := 2) (by simp [lupd]) rfl)
      (ops_cons (I5.opv1 (x := 3) (by simp [lupd]) rfl) ops_nil)))
    locate_finds_prog.2.2.2.2.2.2.2.2.2.2 (locate_correct pb off g st k hk) ⟨I5.inv.fresh, rfl, I5.mapAt hmap fresh⟩
    (fun r m' hp => locate_post_res hM hp) fun m6 kk6 U hU I6 => ?_
  obtain ⟨n, rfl, hn⟩ := hU
  have hn64 : n < 2 ^ 64 := by rcases hn with ⟨rfl, -⟩ | ⟨-, hi, -⟩ <;> omega
  refine I6.live (x := 5) rfl rfl fun m7 I7 l5 => ?_
  refine I7.assign (x := 5) (v := .int (if n = 18446744073709551615 then 0 else 1)) rfl (by simp [lupd]) rfl
    (rvalue_binop' (I7.intv1 (x := 4) (by simp [lupd]) rfl) (int_const _)
      (Lowered.VecInt.ne_eval (a := n) (b := 18446744073709551615) hn64 (by decide)))
    (admitsBool (by split <;> simp)) fun m8 I8 => ?_
  refine I8.ret rfl (I8.opv1 (x := 5) (v := .int (if n = 18446744073709551615 then 0 else 1)) (by simp [lupd]) rfl)
    fun m' ld gl => ⟨ld, hmap.locKeep fresh ld gl, ?_⟩
  by_cases hnf : n = 18446744073709551615
  · rcases hn with ⟨-, h⟩ | ⟨-, hi, -⟩
    · exact Or.inr ⟨by simp [hnf], h⟩
    · omega
  · rcases hn with ⟨h, -⟩ | ⟨v, hi, hf, hkv⟩
    · exact absurd (by rw [h]) hnf
    · exact Or.inl ⟨by simp [hnf], v, n, hi, hf, hkv⟩

end TbcHeap.Lowered.MapInt
