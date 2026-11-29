import TbcCore.Soundness

/-!
# What justifies `noalias` on a reference parameter

The lowering passes a C++ `int&` or `const int&` parameter as its referent, a hidden integer local
`h`, and borrows it on entry, as the first statement of the function: `r = &mut h` or `r = &h`. The
body never names `h` again. Then every pointer to `h` that ever exists is a copy of that borrow: it
carries the tag the borrow created, `1`, the first fresh tag. Every access to `h` after the entry
goes through such a pointer, so through that one tag: no other pointer reaches the referent while
the function runs, which is what LLVM's `noalias` on the parameter asks and what Rust emits for a
`&mut T` argument, and a `&` parameter's referent is only read, which is what `readonly` asks.

`Func.noalias` proves the first part for any function, accepted or not, in which `borrow _ h` is
the first statement of block 0 and appears nowhere else, and no terminator jumps back to block 0:
in every state of every run, a pointer to `h` carries tag 1. That the body names `h` in no other
place is the lowering's, checked by `Func.namesOnlyAtEntry`.
-/

namespace TbcCore

/-- `r` is a value satisfying `P`, or a trap or undefined behavior, about which it says nothing. -/
def Res.All {α : Type} (P : α → Prop) : Res α → Prop
  | .ok a => P a
  | _ => True

theorem Res.All.bind {α β : Type} {x : Res α} {f : α → Res β} {Q : β → Prop}
    (h : x.All fun a => (f a).All Q) : (x >>= f).All Q := by
  cases x <;> simp_all [Res.All, Bind.bind, Res.bind]

theorem Res.All.mono {α : Type} {r : Res α} {P Q : α → Prop} (h : r.All P) (hpq : ∀ a, P a → Q a) :
    r.All Q := by
  cases r <;> simp_all [Res.All]

theorem Res.All.ofOption {α : Type} {o : Option α} {P : α → Prop} (h : ∀ a, o = some a → P a) :
    (Res.ofOption o).All P := by
  cases o <;> simp_all [Res.All, Res.ofOption]

/-- Every pointer to `h` in memory carries tag `t`. -/
def PtrsTo (h t : Nat) (m : Mem) : Prop := ∀ x tag, (m.allocs x).cell = some (.ptr h tag) → tag = t

/-- A value that, if it points to `h`, carries tag `t`. -/
def ValTo (h t : Nat) (v : Value) : Prop := ∀ tag, v = .ptr h tag → tag = t

theorem Alloc.access_cell {a a' : Alloc} {t : Tag} {k : AccessKind} (e : a.access t k = some a') :
    a'.cell = a.cell := by
  unfold Alloc.access at e
  split at e
  · split at e
    · split at e
      · cases e; rfl
      · cases e
    · cases e
  · cases e

theorem PtrsTo.set {h t : Nat} {m : Mem} {x : Nat} {a : Alloc} (hm : PtrsTo h t m)
    (ha : ∀ tag, a.cell = some (.ptr h tag) → tag = t) : PtrsTo h t (m.set x a) := by
  intro y tag hy
  by_cases e : y = x
  · subst e; simp [Mem.set] at hy; exact ha tag hy
  · simp [Mem.set, update, e] at hy; exact hm y tag hy

theorem PtrsTo.access {h t : Nat} {m : Mem} {x : Nat} {a : Alloc} {tg : Tag} {k : AccessKind}
    (hm : PtrsTo h t m) (e : (m.allocs x).access tg k = some a) : PtrsTo h t (m.set x a) :=
  hm.set fun tag hc => hm x tag (by rw [← Alloc.access_cell e]; exact hc)

theorem readVar_ptrs {h t : Nat} {m : Mem} {y : Local} (hm : PtrsTo h t m) :
    (m.readVar y).All fun r => PtrsTo h t r.1 ∧ ValTo h t r.2 := by
  unfold Mem.readVar
  apply Res.All.bind
  apply Res.All.ofOption
  intro a e
  apply Res.All.bind
  apply Res.All.ofOption
  intro v ev
  exact ⟨hm.access e, fun tag ev' => hm y tag (by simp only at ev'; rw [← Alloc.access_cell e, ev, ev'])⟩

theorem target_ptrs {h t : Nat} {m : Mem} {r : Local} (hm : PtrsTo h t m) :
    (m.target r).All fun res => PtrsTo h t res.1 := by
  unfold Mem.target
  apply Res.All.bind
  refine (readVar_ptrs hm).mono ?_
  rintro ⟨m', v⟩ ⟨hm', _⟩
  cases v <;> simp [Res.All, hm']

theorem readPlace_ptrs {h t : Nat} {m : Mem} {p : Place} (hm : PtrsTo h t m) :
    (m.readPlace p).All fun r => PtrsTo h t r.1 ∧ ValTo h t r.2 := by
  cases p with
  | var x => exact readVar_ptrs hm
  | deref r =>
    unfold Mem.readPlace
    apply Res.All.bind
    refine (target_ptrs hm).mono ?_
    rintro ⟨m', b, tg⟩ hm'
    apply Res.All.bind
    apply Res.All.ofOption
    intro a e
    apply Res.All.bind
    apply Res.All.ofOption
    intro v ev
    exact ⟨hm'.access e, fun tag ev' => hm' b tag (by simp only at ev'; rw [← Alloc.access_cell e, ev, ev'])⟩

theorem writePlace_ptrs {h t : Nat} {m : Mem} {p : Place} {v : Value} (hm : PtrsTo h t m) (hv : ValTo h t v) :
    (m.writePlace p v).All fun m' => PtrsTo h t m' := by
  cases p with
  | var x =>
    unfold Mem.writePlace
    apply Res.All.bind
    apply Res.All.ofOption
    intro a _
    exact hm.set fun tag e => hv tag (by simpa using e)
  | deref r =>
    unfold Mem.writePlace
    apply Res.All.bind
    refine (target_ptrs hm).mono ?_
    rintro ⟨m', b, tg⟩ hm'
    apply Res.All.bind
    apply Res.All.ofOption
    intro a _
    exact hm'.set fun tag e => hv tag (by simpa using e)

theorem operand_ptrs {h t : Nat} {m : Mem} {o : Operand} (hm : PtrsTo h t m) :
    (m.operand o).All fun r => PtrsTo h t r.1 ∧ ValTo h t r.2 := by
  cases o with
  | const n => exact ⟨hm, fun _ e => by cases e⟩
  | copy p => exact readPlace_ptrs hm

theorem int_ptrs {h t : Nat} {m : Mem} {o : Operand} (hm : PtrsTo h t m) :
    (m.int o).All fun r => PtrsTo h t r.1 := by
  unfold Mem.int
  apply Res.All.bind
  refine (operand_ptrs hm).mono ?_
  rintro ⟨m', v⟩ ⟨hm', _⟩
  cases v <;> simp [Res.All, hm']

theorem callArgs_ptrs {h t : Nat} {g : String} {args : List CallArg} :
    ∀ {m : Mem} {i : Nat}, PtrsTo h t m → (m.callArgs g i args).All fun r => PtrsTo h t r.1 := by
  induction args with
  | nil => intro m i hm; exact hm
  | cons arg rest ih =>
    intro m i hm
    cases arg with
    | value o =>
      unfold Mem.callArgs
      apply Res.All.bind
      refine (int_ptrs hm).mono ?_
      rintro ⟨m', n⟩ hm'
      apply Res.All.bind
      refine (ih hm').mono ?_
      rintro ⟨m'', ns⟩ hm''
      exact hm''
    | shared r =>
      unfold Mem.callArgs
      apply Res.All.bind
      refine (int_ptrs hm).mono ?_
      rintro ⟨m', n⟩ hm'
      apply Res.All.bind
      refine (ih hm').mono ?_
      rintro ⟨m'', ns⟩ hm''
      exact hm''
    | unique r =>
      unfold Mem.callArgs
      apply Res.All.bind
      refine (writePlace_ptrs hm (fun _ e => by cases e)).mono ?_
      intro m' hm'
      exact ih hm'

theorem borrow_ptrs {h t : Nat} {m : Mem} {k : Kind} {x : Local} (hm : PtrsTo h t m) (hx : x = h → m.next = t) :
    (m.borrow k x).All fun r => PtrsTo h t r.1 ∧ ValTo h t r.2 := by
  unfold Mem.borrow
  apply Res.All.bind
  apply Res.All.ofOption
  intro a e
  refine ⟨?_, fun tag ev => ?_⟩
  · intro y tag hy
    by_cases ey : y = x
    · subst ey
      simp only [update_same] at hy
      exact hm y tag (by rw [← Alloc.access_cell e]; exact hy)
    · simp only [update, ey, if_false] at hy
      exact hm y tag hy
  · cases ev
    exact hx rfl

/-- Whether an rvalue borrows `h`. -/
def Rvalue.borrows (h : Local) : Rvalue → Bool
  | .borrow _ x => x == h
  | _ => false

theorem rvalue_ptrs {h t : Nat} {m : Mem} {rv : Rvalue} (hm : PtrsTo h t m) (hb : rv.borrows h = true → m.next = t) :
    (m.rvalue rv).All fun r => PtrsTo h t r.1 ∧ ValTo h t r.2 := by
  cases rv with
  | use o => exact operand_ptrs hm
  | binop op ty a b =>
    unfold Mem.rvalue
    apply Res.All.bind
    refine (int_ptrs hm).mono ?_
    rintro ⟨m1, x⟩ hm1
    apply Res.All.bind
    refine (int_ptrs hm1).mono ?_
    rintro ⟨m2, y⟩ hm2
    apply Res.All.bind
    cases op.eval ty x y with
    | ok n => exact ⟨hm2, fun _ e => by cases e⟩
    | trap => trivial
    | ub => trivial
  | borrow k x =>
    exact borrow_ptrs hm (fun e => hb (by simp [Rvalue.borrows, e]))
  | cast ty o =>
    unfold Mem.rvalue
    apply Res.All.bind
    refine (int_ptrs hm).mono ?_
    rintro ⟨m1, n⟩ hm1
    exact ⟨hm1, fun _ e => by cases e⟩
  | call g ty args =>
    unfold Mem.rvalue
    apply Res.All.bind
    refine (callArgs_ptrs hm).mono ?_
    rintro ⟨m1, ns⟩ hm1
    dsimp only
    cases hres : m1.calls.result m1.made g ns with
    | some n => exact ⟨hm1, fun _ e => by cases e⟩
    | none => trivial

/-- Whether a statement borrows `h`. -/
def Stmt.borrows (h : Local) : Stmt → Bool
  | .assign _ rv => rv.borrows h
  | _ => false

theorem exec_ptrs {h t : Nat} {m : Mem} {s : Stmt} (hm : PtrsTo h t m) (hb : s.borrows h = true → m.next = t) :
    (m.exec s).All fun m' => PtrsTo h t m' := by
  cases s with
  | assign p rv =>
    unfold Mem.exec
    apply Res.All.bind
    refine (rvalue_ptrs hm hb).mono ?_
    rintro ⟨m1, v⟩ ⟨hm1, hv⟩
    exact writePlace_ptrs hm1 hv
  | live x =>
    exact hm.set fun tag e => by simp [Alloc.fresh] at e
  | dead x =>
    exact hm.set fun tag e => hm x tag e

/-- The shape the lowering gives a function with reference parameters: block 0 begins with a borrow
into a reference local per parameter, the `j`-th of the referent `h`; no other statement borrows `h`,
and no terminator returns to block 0. -/
def Func.borrowsOnlyAtEntry (f : Func) (h : Local) (j : Nat) : Prop :=
  (∀ blk : Block, f.blocks[0]? = some blk →
    (∀ i < j, ∃ r k x, x ≠ h ∧ blk.stmts[i]? = some (.assign (.var r) (.borrow k x))) ∧
    ∃ p k, blk.stmts[j]? = some (.assign p (.borrow k h))) ∧
  (∀ (b : Label) (blk : Block), f.blocks[b]? = some blk → ∀ i st, blk.stmts[i]? = some st → st.borrows h = true → b = 0 ∧ i = j) ∧
  (∀ (b : Label) (blk : Block), f.blocks[b]? = some blk →
    (∀ l, blk.term = .goto l → l ≠ 0) ∧ (∀ c yes no, blk.term = .branch c yes no → yes ≠ 0 ∧ no ≠ 0))

/-- What holds of every state of a run: pointers to `h` carry tag `j + 1`, and while control is in the
prologue, at its `i`-th borrow, the next fresh tag is `i + 1`. -/
def NoAliasState (h j : Nat) (s : State) : Prop :=
  PtrsTo h (j + 1) s.mem ∧ (∀ i ≤ j, s.status = .running 0 i → s.mem.next = i + 1)

/-- A borrow into a reference local takes one fresh tag. -/
theorem exec_borrow_next {m m' : Mem} {r : Local} {k : Kind} {x : Local}
    (e : m.exec (.assign (.var r) (.borrow k x)) = .ok m') : m'.next = m.next + 1 := by
  simp only [Mem.exec, Mem.rvalue, Mem.borrow] at e
  cases ha : (m.allocs x).access 0 .read with
  | none => simp [ha, Res.ofOption] at e
  | some a =>
    simp only [ha, Res.ofOption, Res.ok_bind, Res.pure_eq, Mem.writePlace] at e
    cases hw : ((update m.allocs x { a with perms := update a.perms m.next (some k.perm) }) r).access 0 .write with
    | none => simp [hw, Res.ofOption] at e
    | some w =>
      simp only [hw, Res.ofOption, Res.ok_bind, Res.pure_eq] at e
      cases e
      rfl

theorem Func.noalias_step {f : Func} {h j : Nat} (hf : f.borrowsOnlyAtEntry h j) {s : State}
    (hs : NoAliasState h j s) : NoAliasState h j (f.step s) := by
  obtain ⟨hp, hn⟩ := hs
  obtain ⟨mem, status⟩ := s
  obtain ⟨hentry, honly, hterms⟩ := hf
  simp only at hp hn
  cases status with
  | running b i =>
    cases hblk : f.blocks[b]? with
    | none =>
      simp only [Func.step, hblk]
      exact ⟨hp, fun _ _ e => by cases e⟩
    | some blk =>
      cases hst : blk.stmts[i]? with
      | some st =>
        have hb : st.borrows h = true → mem.next = j + 1 := by
          intro e
          obtain ⟨hb0, hij⟩ := honly b blk hblk i st hst e
          subst hb0
          rw [hn i (by omega) rfl, hij]
        have good := exec_ptrs hp hb
        cases hex : mem.exec st with
        | ok m' =>
          simp only [Func.step, hblk, hst, hex]
          rw [hex] at good
          refine ⟨good, fun i' hi' e => ?_⟩
          simp only [Status.running.injEq] at e
          obtain ⟨rfl, rfl⟩ := e
          -- A step to the prologue's next borrow: the one before took one fresh tag.
          obtain ⟨hpro, -⟩ := hentry blk hblk
          obtain ⟨r, k, x, -, hsi⟩ := hpro i (by omega)
          rw [hst] at hsi
          cases hsi
          rw [exec_borrow_next hex, hn i (by omega) rfl]
        | trap =>
          simp only [Func.step, hblk, hst, hex]
          exact ⟨hp, fun _ _ e => by cases e⟩
        | ub =>
          simp only [Func.step, hblk, hst, hex]
          exact ⟨hp, fun _ _ e => by cases e⟩
      | none =>
        obtain ⟨hg, hbr⟩ := hterms b blk hblk
        cases ht : blk.term with
        | goto l =>
          simp only [Func.step, hblk, hst, ht]
          refine ⟨hp, fun _ _ e => ?_⟩
          simp only [Status.running.injEq] at e
          exact (hg l ht e.1).elim
        | branch c yes no =>
          have good := int_ptrs (o := c) hp
          cases hc : mem.int c with
          | ok r =>
            obtain ⟨m', n⟩ := r
            rw [hc] at good
            simp only [Func.step, hblk, hst, ht, hc]
            refine ⟨good, fun _ _ e => ?_⟩
            obtain ⟨hy, hno⟩ := hbr c yes no ht
            simp only [Status.running.injEq] at e
            by_cases z : n = 0
            · rw [if_pos z] at e; exact (hno e.1).elim
            · rw [if_neg z] at e; exact (hy e.1).elim
          | trap =>
            simp only [Func.step, hblk, hst, ht, hc]
            exact ⟨hp, fun _ _ e => by cases e⟩
          | ub =>
            simp only [Func.step, hblk, hst, ht, hc]
            exact ⟨hp, fun _ _ e => by cases e⟩
        | ret o =>
          have good := int_ptrs (o := o) hp
          cases hc : mem.int o with
          | ok r =>
            rw [hc] at good
            simp only [Func.step, hblk, hst, ht, hc]
            exact ⟨good, fun _ _ e => by cases e⟩
          | trap =>
            simp only [Func.step, hblk, hst, ht, hc]
            exact ⟨hp, fun _ _ e => by cases e⟩
          | ub =>
            simp only [Func.step, hblk, hst, ht, hc]
            exact ⟨hp, fun _ _ e => by cases e⟩
        | unreachable =>
          simp only [Func.step, hblk, hst, ht]
          exact ⟨hp, fun _ _ e => by cases e⟩
  | done n => exact ⟨hp, fun _ _ e => by cases e⟩
  | trap => exact ⟨hp, fun _ _ e => by cases e⟩
  | ub => exact ⟨hp, fun _ _ e => by cases e⟩

/-- **`noalias`.** In a function whose prologue borrows `h` as its `j`-th statement and nowhere else,
every pointer to `h` in every state of every run carries tag `j + 1`, the tag that borrow created:
whatever the arguments, however the functions it calls behave, and whether or not the checker
accepts it. -/
theorem Func.noalias {f : Func} {h j : Nat} (hf : f.borrowsOnlyAtEntry h j) (args : List Int) (calls : Calls) (n : Nat) :
    PtrsTo h (j + 1) (f.run n (f.start args calls)).mem := by
  have start : NoAliasState h j (f.start args calls) := by
    refine ⟨?_, fun i _ e => ?_⟩
    · intro x tag hx
      simp only [Func.start, Func.entry] at hx
      split at hx
      · split at hx
        · cases e : (args[x]?) with
          | none => rw [e] at hx; simp at hx
          | some a =>
            rw [e] at hx
            simp only [Option.map_some, Option.some.injEq, Func.argument] at hx
            split at hx <;> cases hx
        · simp [Alloc.fresh] at hx
      · simp [Alloc.fresh] at hx
    · simp only [Func.start, Status.running.injEq] at e
      obtain ⟨-, rfl⟩ := e
      rfl
  suffices ∀ n s, NoAliasState h j s → NoAliasState h j (f.run n s) from (this n _ start).1
  intro n
  induction n with
  | zero => intro s hs; exact hs
  | succ n ih => intro s hs; exact ih _ (Func.noalias_step hf hs)

end TbcCore
