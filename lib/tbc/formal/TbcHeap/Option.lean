import TbcHeap.Calls
import TbcHeap.Text
import TbcDs.Option

/-!
# `ds::Option<int>::get` against `TbcDs.Opt.get`

`ds::Option<Value>` (lib/base/ds/values/values.cppm) is an anonymous union `{char empty_; Value
value_;}` followed by `bool full_`. For `Value = int` the union is at offset 0, 4 bytes, `full_` at
offset 4, and the object takes 8 bytes. `get` is

```
TELAR_CHECK(full_);
return value_;
```

with `TELAR_CHECK(c)` expanding to `c ? void() : __builtin_verbose_trap("telar check", "full_")`.
`getText` is what it lowers to, written by hand: `this` is local 0; the branch loads `full_` at
`this + 4`; the result is `&value_`, `this + 0`.

`OptAt m p o x` says that `p` designates, in `m`, a `ds::Option<int>` whose model is `o`, holding
`x` as `TbcDs`'s `Opt.Rep` says. `get_correct` is `get`'s triple: from a fresh memory where `this`
is such an `Option`, `get` returns `this` itself exactly when `Opt.get` gives a value, and a load of
`int` through it reads that value; it traps exactly when `Opt.get` traps; it never throws; and on
either outcome it has only read the memory, its own local dead again when it returns.
`get_not_ub` follows: it never reaches undefined behavior. `client_correct` proves a caller of
`get` through the call rule, from `get`'s triple and not its code.

The proofs state and change memory only through the lemmas of `TbcHeap/Memory.lean` and
`TbcHeap/Semantics.lean`.

Trusted: that `getText` is what Clang compiles `get` to, up to the layout above. `TbcHeap/OptionInt.lean`
proves the same triple of the `get` tbc lowers from Clang's AST (`TbcHeap.Lowered.OptionInt.getFn`),
which holds `&value_` in a temporary; this hand-written one stays as a cross-check of the two.
-/

namespace TbcHeap.OptionInt

open TbcCore (Res)

def getText : String := "
(heapfunc _ZNK5telar2dsW5telarW4baseW2dsW6values6OptionIiE3getEv \"telar::ds::Option<int>::get() const\"
  (locals (ptr))
  (params 1)
  (block () (branch (copy (at 0 4 (int 1 unsigned))) 1 2))
  (block () (ret (copy (var 0))))
  (block () (trap \"telar check: full_\")))
"

def getFn : Func :=
  { name := "_ZNK5telar2dsW5telarW4baseW2dsW6values6OptionIiE3getEv"
    display := "telar::ds::Option<int>::get() const"
    locals := [.val .ptr]
    params := 1
    blocks :=
      [ { stmts := [], term := .branch (.copy (.«at» 0 4 bool)) 1 2 },
        { stmts := [], term := .ret (some (.copy (.var 0))) },
        { stmts := [], term := .trap "telar check: full_" } ] }

-- The text reads as `getFn`, which the theorems are about.
#guard match parseItems getText with
  | .ok [.func f] => f == getFn
  | _ => false

/-- `p` designates a `ds::Option<int>` whose model is `o`, which holds `x`: `full_`, at `p + 4`,
is `o.full`; a constructed cell is the `int` at `p`; `p`'s tag may read. -/
structure OptAt (m : Mem) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) : Prop where
  rep : o.Rep x
  can : m.CanRead p
  full : m.read (p.shift 4) bool = some (.int (if o.full then 1 else 0))
  value : ∀ y, o.cell = some y → m.read p i32 = some (.int y)

/-- An `Option` in a block that did not change is the same `Option`. -/
theorem OptAt.of_block_eq {m m' : Mem} {p : Value} {o : TbcDs.Opt Int} {x : Option Int} (h : OptAt m p o x)
    (e : ∀ b off t, p = .ptr b off t → m'.blocks b = m.blocks b) : OptAt m' p o x := by
  obtain ⟨b, off, t, rfl⟩ := h.can.ptr
  have e := e b off t rfl
  exact { rep := h.rep, can := canRead_of_block_eq e h.can,
          full := by rw [Value.shift, read_of_block_eq e]; exact h.full,
          value := fun y hy => by rw [read_of_block_eq e]; exact h.value y hy }

/-- What `get` needs: a fresh memory, and `this`, its one argument, designating a
`ds::Option<int>` whose model is `o`. -/
def GetPre (p : Value) (o : TbcDs.Opt Int) (x : Option Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [p] ∧ OptAt m p o x

/-- What `get` does from `m`. On a return, `Opt.get` gives `y`; the result is `this`, through which
a load of `int` reads `y`; `get` has only read; and its local, at `m.next`, is dead again, as is
every block from there. On a trap, `Opt.get` traps and `get` has only read. It never throws. -/
def GetPost (p : Value) (o : TbcDs.Opt Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, m' => ∃ y, o.get = .ok y ∧ v = some p ∧ m'.CanRead p ∧ m'.read p i32 = some (.int y) ∧
      ReadOnly m m' p ∧ m'.DeadFrom m.next
  | .trap, m' => o.get = .trap ∧ ReadOnly m m' p
  | .unwind _, _ => False

/-- The frame of `get` on entry. -/
def entryFrame (m : Mem) : Frame := { func := getFn, locals := [m.next] }

/-- The memory on entry: `this` in a fresh block. -/
def entryMem (m : Mem) (p : Value) : Mem := m.alloc (LocalTy.block (.val .ptr) (some p))

theorem call_eq (m : Mem) (b off : Nat) (t : TbcCore.Tag) (k : Nat) :
    getFn.call m [.ptr b off t] k =
      { mem := entryMem m (.ptr b off t), made := k, stack := [entryFrame m], status := .running } := rfl

theorem get_correct (P : Program) (p : Value) (o : TbcDs.Opt Int) (x : Option Int) :
    Triple P getFn (GetPre p o x) (GetPost p o) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.can
  have hb : b ≠ m.next := Nat.ne_of_lt hlt
  let m1 := entryMem m (.ptr b off t)
  let fr := entryFrame m
  have m1b : ∀ b', b' ≠ m.next → m1.blocks b' = m.blocks b' := fun _ ne => Mem.alloc_other _ _ ne
  -- The load of `this`, through the root of its block.
  have root1 : m1.Root m.next MemTy.ptr.width := root_param m .ptr _
  have r_this : m1.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := read_param m .ptr _ 0
  obtain ⟨m2, l1, r2, -, c2, f2⟩ := load_of_read r_this (root1.canRead 0)
  have can1 : m1.CanRead (.ptr b off t) := canRead_of_block_eq (m1b b hb) h.can
  -- `full_` at `this + 4`.
  have r_full : m2.read (.ptr b (off + 4) t) bool = some (.int (if o.full then 1 else 0)) := by
    rw [r2, read_of_block_eq (m1b b hb)]; exact h.full
  have hoff : m2.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_of_read (m := m2) (n := 4) (ty := bool) (by rw [r_full]; simp)
  obtain ⟨m3, l2, r3, -, c3, f3⟩ := load_of_read r_full ((c2 _ can1).move (off + 4))
  have hint : m1.int fr (.copy (.«at» 0 4 bool)) = .ok (m3, if o.full then 1 else 0) := by
    simp only [Mem.int, Mem.operand, Mem.place, fr, entryFrame, Frame.var, getFn]
    simp only [List.getElem?_cons_zero, Res.ok_bind, Res.pure_eq, l1, hoff, l2]
  have step1 : P.step orc { mem := m1, made := k, stack := [fr], status := .running } =
      { mem := m3, made := k, stack := [fr.jump (if o.full then 1 else 2)], status := .running } := by
    simp only [Program.step, Program.instr]
    have hb0 : fr.func.blocks[fr.block]? = some { stmts := [], term := .branch (.copy (.«at» 0 4 bool)) 1 2 } := rfl
    rw [hb0]
    simp only [List.getElem?_nil, hint, Res.ok_bind]
    cases o.full <;> rfl
  -- What both outcomes share: up to `m3`, `get` has only read.
  have fresh3 : m3.Fresh := ((fresh.alloc _).load l1).load l2
  have read3 : ∀ b' off' t' ty, b' < m.next → m3.read (.ptr b' off' t') ty = m.read (.ptr b' off' t') ty := by
    intro b' off' t' ty lt
    rw [r3, r2, read_of_block_eq (m1b b' (Nat.ne_of_lt lt))]
  have can3 : ∀ q, m.CanRead q → m3.CanRead q := by
    intro q hq
    obtain ⟨b', off', t', rfl⟩ := hq.ptr
    exact c3 _ (c2 _ (canRead_of_block_eq (m1b b' (Nat.ne_of_lt (fresh.lt_of_canRead hq))) hq))
  have other3 : ∀ b', b' < m.next → b' ≠ b → m3.blocks b' = m.blocks b' := by
    intro b' lt ne
    have ne' := Nat.ne_of_lt lt
    rw [f3 _ _ _ rfl _ ne, f2 _ _ _ rfl _ ne', m1b b' ne']
  have hrep := TbcDs.Opt.get_rep h.rep
  cases hf : o.full with
  | true =>
    -- `full_` is set: `get` returns `this`.
    obtain ⟨y, rfl⟩ : ∃ y, x = some y := by
      have := h.rep.1; rw [hf] at this; cases x with
      | none => cases this
      | some y => exact ⟨y, rfl⟩
    have hget : o.get = .ok y := hrep.1 y rfl
    have r_val : m.read (.ptr b off t) i32 = some (.int y) := h.value y h.rep.2
    have r_this3 : m3.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by rw [r3, r2]; exact r_this
    obtain ⟨m4, l3, r4, -, c4, f4⟩ := load_of_read r_this3 (c3 _ (c2 _ (root1.canRead 0)))
    let fr1 := fr.jump 1
    have step2 : P.step orc { mem := m3, made := k, stack := [fr1], status := .running } =
        { mem := m4.release fr1, made := k, stack := [], status := .ret (some (.ptr b off t)) } := by
      simp only [Program.step, Program.instr]
      have hb1 : fr1.func.blocks[fr1.block]? = some { stmts := [], term := .ret (some (.copy (.var 0))) } := rfl
      rw [hb1]
      have hv : fr1.var 0 = .ok (.ptr m.next 0 0, .ptr) := rfl
      simp only [List.getElem?_nil, Mem.operand, Mem.place, hv, Res.ok_bind, Res.pure_eq, l3]
      rfl
    have hrun : P.run orc 2 (getFn.call m [.ptr b off t] k) =
        { mem := m4.release fr1, made := k, stack := [], status := .ret (some (.ptr b off t)) } := by
      rw [call_eq]
      show P.run orc 0 (P.step orc (P.step orc { mem := m1, made := k, stack := [fr], status := .running })) = _
      rw [step1, hf]
      exact step2
    refine ⟨2, .ret (some (.ptr b off t)), ?_, ?_⟩
    · rw [hrun]; exact ⟨rfl, rfl⟩
    rw [hrun]
    -- `get`'s one local is `m.next`; the release ends it and nothing else.
    have loc : fr1.locals = [m.next] := rfl
    have rel : ∀ b', b' ≠ m.next → (m4.release fr1).blocks b' = m4.blocks b' :=
      fun b' ne => Mem.release_other m4 fr1 (by rw [loc]; simpa using ne)
    have read5 : ∀ b' off' t' ty, b' < m.next →
        (m4.release fr1).read (.ptr b' off' t') ty = m.read (.ptr b' off' t') ty := by
      intro b' off' t' ty lt
      rw [read_of_block_eq (rel b' (Nat.ne_of_lt lt)), r4]
      exact read3 b' off' t' ty lt
    refine ⟨y, hget, rfl, canRead_of_block_eq (rel b hb) (c4 _ (c3 _ (c2 _ can1))),
      by rw [read5 b off t i32 hlt]; exact r_val, ⟨read5, ?_, ?_, ?_⟩, ?_⟩
    · intro q hq
      obtain ⟨b', off', t', rfl⟩ := hq.ptr
      exact canRead_of_block_eq (rel b' (Nat.ne_of_lt (fresh.lt_of_canRead hq))) (c4 _ (can3 _ hq))
    · intro b0 off0 t0 e b' lt ne
      cases e
      rw [rel b' (Nat.ne_of_lt lt), f4 _ _ _ rfl _ (Nat.ne_of_lt lt)]
      exact other3 b' lt ne
    · exact (fresh3.load l3).release fr1
    · intro b' le
      by_cases e : b' = m.next
      · exact Mem.release_local m4 fr1 (by rw [loc, e]; simp)
      · have gt : m.next < b' := Nat.lt_of_le_of_ne le (Ne.symm e)
        rw [rel b' e, f4 _ _ _ rfl _ e, f3 _ _ _ rfl _ (by omega), f2 _ _ _ rfl _ e, m1b b' e]
        exact fresh b' le
  | false =>
    -- `full_` is clear: `get` traps.
    have hget : o.get = .trap := by
      apply hrep.2
      have e := h.rep.1
      rw [hf] at e
      cases x with
      | none => rfl
      | some _ => cases e
    have hrun : P.run orc 2 (getFn.call m [.ptr b off t] k) =
        { mem := m3, made := k, stack := [fr.jump 2], status := .trap } := by
      rw [call_eq]
      show P.run orc 1 (P.step orc { mem := m1, made := k, stack := [fr], status := .running }) = _
      rw [step1, hf]
      rfl
    refine ⟨2, .trap, ?_, ?_⟩
    · rw [hrun]; exact ⟨by simp, rfl⟩
    rw [hrun]
    exact ⟨hget, read3, can3, fun b0 off0 t0 e b' lt ne => by cases e; exact other3 b' lt ne, fresh3⟩

/-- `get` never reaches undefined behavior, at any fuel. -/
theorem get_not_ub {m : Mem} (fresh : m.Fresh) {p : Value} {o : TbcDs.Opt Int} {x : Option Int}
    (h : OptAt m p o x) (P : Program) (orc : Oracle) (k : Nat) :
    ∀ n, (P.run orc n (getFn.call m [p] k)).status ≠ .ub :=
  (get_correct P p o x).no_ub orc k ⟨fresh, rfl, h⟩

/-! ## A caller, through the call rule -/

/-- `int client(const ds::Option<int>& o) { return o.get(); }`: `o` is local 0; the reference `get`
returns, local 1, lives from the call on; the result is the `int` read through it. -/
def clientFn : Func :=
  { name := "client"
    display := "int client(const telar::ds::Option<int>&)"
    locals := [.val .ptr, .val .ptr]
    params := 1
    blocks :=
      [ { stmts := [.live 1, .call (some (.var 1)) getFn.name [.copy (.var 0)]],
          term := .ret (some (.copy (.«at» 1 0 i32))) } ] }

/-- What the client does: it returns the value `Opt.get` gives, or traps when it traps. -/
def ClientPost (o : TbcDs.Opt Int) (_ : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret v, _ => ∃ y, o.get = .ok y ∧ v = some (.int y)
  | .trap, _ => o.get = .trap
  | .unwind _, _ => False

theorem client_correct (P : Program) (found : P.find getFn.name = some getFn) (p : Value)
    (o : TbcDs.Opt Int) (x : Option Int) : Triple P clientFn (GetPre p o x) (ClientPost o) := by
  intro orc m vs k ⟨fresh, hvs, h⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := h.can.ptr
  have hlt : b < m.next := fresh.lt_of_canRead h.can
  -- Entry: `o` at `m.next`, local 1 dead at `m.next + 1`; `live 1` begins it at `m.next + 2`.
  let mA := m.alloc (LocalTy.block (.val .ptr) (some (.ptr b off t)))
  let mB := mA.alloc (LocalTy.block (.val .ptr) none)
  let mL := (mB.endBlock (m.next + 1)).alloc (Blk.fresh .«local» MemTy.ptr.width)
  let fr0 : Frame := { func := clientFn, locals := [m.next, m.next + 1] }
  let fr1 : Frame := { func := clientFn, locals := [m.next, m.next + 2], index := 1 }
  have hcall : clientFn.call m [.ptr b off t] k = { mem := mB, made := k, stack := [fr0], status := .running } := rfl
  have step1 : P.step orc { mem := mB, made := k, stack := [fr0], status := .running } =
      { mem := mL, made := k, stack := [fr1], status := .running } := rfl
  -- Below `m.next`, nothing changed; `o`'s block holds `o`; local 1's block is fresh.
  have lowL : ∀ b', b' < m.next → mL.blocks b' = m.blocks b' := by
    intro b' lt
    show ((mB.endBlock (m.next + 1)).alloc _).blocks b' = _
    rw [Mem.alloc_other _ _ (by simp only [mB, mA, Mem.alloc_next, Mem.endBlock_next]; omega),
      Mem.endBlock_other _ (by omega),
      Mem.alloc_other _ _ (by simp only [mA, Mem.alloc_next]; omega), Mem.alloc_other _ _ (by omega)]
  have paramL : mL.blocks m.next = mA.blocks m.next := by
    show ((mB.endBlock (m.next + 1)).alloc _).blocks m.next = _
    rw [Mem.alloc_other _ _ (by simp only [mB, mA, Mem.alloc_next, Mem.endBlock_next]; omega),
      Mem.endBlock_other _ (by omega),
      Mem.alloc_other _ _ (by simp only [mA, Mem.alloc_next]; omega)]
  have rootL : mL.Root (m.next + 2) MemTy.ptr.width := Mem.root_alloc_fresh _ _ _
  have r_o : mL.read (.ptr m.next 0 0) .ptr = some (.ptr b off t) := by
    rw [read_of_block_eq paramL]; exact read_param m .ptr _ 0
  obtain ⟨mE, lE, rE, nE, cE, fE⟩ :=
    load_of_read r_o ((Mem.Root.of_block_eq paramL (root_param m .ptr _)).canRead 0)
  have eval : mL.operands fr1 [.copy (.var 0)] = .ok (mE, [.ptr b off t]) := by
    have hv : fr1.var 0 = .ok (.ptr m.next 0 0, .ptr) := rfl
    simp only [Mem.operands, Mem.operand, Mem.place, hv, Res.ok_bind, Res.pure_eq, lE]
  have freshE : mE.Fresh := (((fresh.alloc _).alloc _).endBlock _).alloc _ |>.load lE
  have nextE : mE.next = m.next + 3 := nE
  have preE : GetPre (.ptr b off t) o x mE [.ptr b off t] := by
    refine ⟨freshE, rfl, h.of_block_eq ?_⟩
    intro b0 off0 t0 e
    cases e
    rw [fE _ _ _ rfl _ (Nat.ne_of_lt hlt), lowL b hlt]
  obtain ⟨n, r, m', hpost, hafter⟩ :=
    call_rule (o := orc) (s := { mem := mL, made := k, stack := [fr1], status := .running })
      (get_correct P (.ptr b off t) o x) rfl rfl rfl eval found preE
  have hrun1 : ∀ d, P.run orc (1 + d) (clientFn.call m [.ptr b off t] k) =
      P.run orc d { mem := mL, made := k, stack := [fr1], status := .running } := by
    intro d
    have e1 : P.run orc 1 { mem := mB, made := k, stack := [fr0], status := .running } =
        { mem := mL, made := k, stack := [fr1], status := .running } := step1
    rw [hcall, run_add, e1]
  cases r with
  | ret v =>
    obtain ⟨y, hget, rfl, can', r', ro, -⟩ := hpost
    generalize hs : P.run orc n { mem := mL, made := k, stack := [fr1], status := .running } = s at hafter
    obtain ⟨sm, sk, sstack, sstatus⟩ := s
    obtain ⟨rfl, rfl, rfl⟩ := hafter
    -- The reference goes to local 1, whose block `get` did not touch.
    have root' : sm.Root (m.next + 2) MemTy.ptr.width := by
      refine Mem.Root.of_block_eq (ro.other b off t rfl (m.next + 2) (by omega) (by omega)) ?_
      exact Mem.Root.of_block_eq (fE _ _ _ rfl _ (by omega)) rootL
    obtain ⟨mS, hS, rS, rootS, -, oS⟩ := store_root (off := 0) (ty := .ptr) (v := .ptr b off t) root' (by simp) rfl
    have resume : sm.resume fr1 (some (.ptr b off t)) = .ok mS := by
      simp only [Mem.resume, Frame.stmt?, Mem.write, Mem.place, Res.pure_eq]
      exact hS
    have step2 : P.step orc { mem := sm, made := sk, stack := [fr1], status := .ret (some (.ptr b off t)) } =
        { mem := mS, made := sk, stack := [fr1.next], status := .running } := by
      simp only [Program.step, resume]
    -- `return *ref`: the reference, then the `int` through it.
    have nb : b ≠ m.next + 2 := by omega
    obtain ⟨mT, lT, rT, -, cT, -⟩ := load_of_read rS (rootS.canRead 0)
    have r_y : mT.read (.ptr b off t) i32 = some (.int y) := by
      rw [rT, read_of_block_eq (oS b nb)]; exact r'
    have canT : mT.CanRead (.ptr b off t) := cT _ (canRead_of_block_eq (oS b nb) can')
    have hoff : mT.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) :=
      offset_of_read (m := mT) (n := 0) (ty := i32) (by rw [Nat.add_zero, r_y]; simp)
    obtain ⟨mU, lU, -⟩ := load_of_read r_y canT
    have step3 : P.step orc { mem := mS, made := sk, stack := [fr1.next], status := .running } =
        { mem := mU.release fr1.next, made := sk, stack := [], status := .ret (some (.int y)) } := by
      have hv : fr1.next.var 1 = .ok (.ptr (m.next + 2) 0 0, .ptr) := rfl
      have hi : P.instr orc mS sk fr1.next = (do
          let (m, v) ← mS.operand fr1.next (.copy (.«at» 1 0 i32))
          pure (m.release fr1.next, sk, [], Status.ret (some v))) := rfl
      have hi' : P.instr orc mS sk fr1.next = .ok (mU.release fr1.next, sk, [], .ret (some (.int y))) := by
        rw [hi]
        simp only [Mem.operand, Mem.place, hv, Res.ok_bind, Res.pure_eq, lT, hoff, lU]
      simp only [Program.step, hi']
      rfl
    refine ⟨1 + n + 2, .ret (some (.int y)), ?_, y, hget, rfl⟩
    rw [run_add, hrun1, hs]
    show (P.step orc (P.step orc _)).Ends _
    rw [step2, step3]
    exact ⟨rfl, rfl⟩
  | trap =>
    refine ⟨1 + n, .trap, ?_, hpost.1⟩
    rw [hrun1]
    exact ⟨hafter.2.1, hafter.2.2⟩
  | unwind e => exact hpost.elim

/-- The program of the client and `get` finds `get`: `client_correct`'s hypothesis holds. -/
theorem client_found : (Program.mk [clientFn, getFn]).find getFn.name = some getFn := by
  decide +kernel

end TbcHeap.OptionInt
