import TbcHeap.Syntax

/-!
# tbc-heap semantics

An executable small-step semantics over a stack of frames. A frame is a function, the blocks of its
locals and where it is; the running frame is the head of the stack. A call pushes the callee's
frame; a return pops it, ends its locals and hands the caller the value (`Status.ret`); an exception
pops frames (`Status.unwind`) until one whose block has an unwind label. A step either continues,
traps, or reaches undefined behavior, which is final.

A local's storage lives from its `live` to its `dead`, its next `live`, or the end of its frame; a
parameter's from entry. Each lifetime is a block of its own, so a pointer into one that ended is
dead even when the local lives again.

A run ends when its status is `trap` or `ub`, or when `ret` or `unwind` reaches an empty stack: the
function it started returned or threw. The oracle that decides each `malloc` is a parameter of the
run, constant along it.
-/

namespace TbcHeap

open TbcCore (IntTy BinOp Res)

structure Frame where
  func : Func
  /-- The block of each local. -/
  locals : List Nat
  block : Label := 0
  index : Nat := 0
  /-- The exception a landing pad is handling, which `resume` throws on. -/
  exn : Option String := none

def Frame.next (fr : Frame) : Frame := { fr with index := fr.index + 1 }

def Frame.jump (fr : Frame) (l : Label) : Frame := { fr with block := l, index := 0 }

/-- The statement the frame is at, if any. -/
def Frame.stmt? (fr : Frame) : Option Stmt := (fr.func.blocks[fr.block]?).bind (·.stmts[fr.index]?)

/-- A scalar local's address, through its root, and type. -/
def Frame.var (fr : Frame) (x : Local) : Res (Value × MemTy) :=
  match fr.locals[x]?, fr.func.locals[x]? with
  | some b, some (.val ty) => .ok (.ptr b 0 0, ty)
  | _, _ => .ub

/-- The pointer and type of a place: `at r off ty` loads `r` and adds `off`. -/
def Mem.place (m : Mem) (fr : Frame) : Place → Res (Mem × Value × MemTy)
  | .var x => do
    let (p, ty) ← fr.var x
    pure (m, p, ty)
  | .«at» r off ty => do
    let (pr, tr) ← fr.var r
    let (m, base) ← m.load pr tr
    let p ← m.offset base off 1
    pure (m, p, ty)

def Mem.operand (m : Mem) (fr : Frame) : Operand → Res (Mem × Value)
  | .const n => pure (m, .int n)
  | .copy p => do
    let (m, ptr, ty) ← m.place fr p
    m.load ptr ty
  | .null => pure (m, .null)
  | .addr x => do
    let b ← Res.ofOption fr.locals[x]?
    pure (m, .ptr b 0 0)
  | .global g => do
    let b ← Res.ofOption (m.globals g)
    pure (m, .ptr b 0 0)

def Mem.int (m : Mem) (fr : Frame) (o : Operand) : Res (Mem × Int) := do
  let (m, v) ← m.operand fr o
  match v with
  | .int n => pure (m, n)
  | _ => .ub

def Mem.operands (m : Mem) (fr : Frame) : List Operand → Res (Mem × List Value)
  | [] => pure (m, [])
  | o :: os => do
    let (m, v) ← m.operand fr o
    let (m, vs) ← m.operands fr os
    pure (m, v :: vs)

/-- The bits of `n` in `ty`: `n` modulo `2 ^ bits`, as an unsigned number. -/
def _root_.TbcCore.IntTy.bitsOf (ty : IntTy) (n : Int) : Nat := (n % (2 : Int) ^ ty.bits).toNat

/-- A bitwise operation on the bits of `x` and `y` in `ty`, read back as a value of `ty`. -/
def BitOp.eval (op : BitOp) (ty : IntTy) (x y : Int) : Int :=
  let f : Nat → Nat → Nat := match op with
    | .and => Nat.land
    | .or => Nat.lor
    | .xor => Nat.xor
  ty.wrap (f (ty.bitsOf x) (ty.bitsOf y))

/-- `x << n` and `x >> n` on the bits of `x` in `ty`, read back as a value of `ty`: LLVM's `shl` and
`lshr`, defined for `0 ≤ n < bits`, as C++ defines them on an unsigned `x`; any other `n` is undefined. -/
def ShiftOp.eval (op : ShiftOp) (ty : IntTy) (x n : Int) : Res Int :=
  if 0 ≤ n ∧ n < ty.bits then
    match op with
    | .shl => .ok (ty.wrap (ty.bitsOf x * 2 ^ n.toNat))
    | .shr => .ok (ty.wrap (ty.bitsOf x / 2 ^ n.toNat))
  else .ub

/-- The trailing zero bits of `n` among its lowest `w`. -/
def trailingZeros : Nat → Nat → Nat
  | 0, _ => 0
  | w + 1, n => if n % 2 = 1 then 0 else trailingZeros w (n / 2) + 1

/-- The trailing or leading zero bits of the bits of `x` in `ty`, or `fallback` when they are 0. -/
def CountOp.eval (op : CountOp) (ty : IntTy) (x fallback : Int) : Int :=
  let b := ty.bitsOf x
  if b = 0 then fallback
  else
    match op with
    | .ctz => trailingZeros ty.bits b
    | .clz => ty.bits - (Nat.log2 b + 1)

def Mem.rvalue (m : Mem) (fr : Frame) : Rvalue → Res (Mem × Value)
  | .use o => m.operand fr o
  | .binop op ty a b => do
    let (m, x) ← m.int fr a
    let (m, y) ← m.int fr b
    let n ← op.eval ty x y
    pure (m, .int n)
  | .cast ty o => do
    let (m, n) ← m.int fr o
    pure (m, .int (ty.wrap n))
  | .offset p i scale => do
    let (m, p) ← m.operand fr p
    let (m, i) ← m.int fr i
    let q ← m.offset p i scale
    pure (m, q)
  | .ptrcmp op a b => do
    let (m, p) ← m.operand fr a
    let (m, q) ← m.operand fr b
    let n ← m.ptrCmp op p q
    pure (m, .int n)
  | .bitop op ty a b => do
    let (m, x) ← m.int fr a
    let (m, y) ← m.int fr b
    pure (m, .int (op.eval ty x y))
  | .shift op ty a b => do
    let (m, x) ← m.int fr a
    let (m, n) ← m.int fr b
    let r ← op.eval ty x n
    pure (m, .int r)
  | .count op ty a f => do
    let (m, x) ← m.int fr a
    let (m, y) ← m.int fr f
    pure (m, .int (op.eval ty x y))

def Mem.write (m : Mem) (fr : Frame) (p : Place) (v : Value) : Res Mem := do
  let (m, ptr, ty) ← m.place fr p
  m.store ptr ty v

/-- A statement but a call: the memory after it, and the frame at the next statement. -/
def Mem.exec (m : Mem) (fr : Frame) : Stmt → Res (Mem × Frame)
  | .assign p rv => do
    let (m, v) ← m.rvalue fr rv
    let m ← m.write fr p v
    pure (m, fr.next)
  | .kill p => do
    let (m, ptr, ty) ← m.place fr p
    let m ← m.kill ptr ty
    pure (m, fr.next)
  | .live x =>
    match fr.locals[x]?, fr.func.locals[x]? with
    | some b, some t =>
      .ok ((m.endBlock b).alloc (Blk.fresh .«local» t.size), { fr with locals := fr.locals.set x m.next }.next)
    | _, _ => .ub
  | .dead x =>
    match fr.locals[x]? with
    | some b => .ok (m.endBlock b, fr.next)
    | none => .ub
  | .call .. => .ub

/-- The locals of a frame end. -/
def Mem.release (m : Mem) (fr : Frame) : Mem :=
  { m with blocks := fun b => if b ∈ fr.locals then { m.blocks b with alive := false } else m.blocks b }

theorem Mem.release_other (m : Mem) (fr : Frame) {b : Nat} (h : b ∉ fr.locals) :
    (m.release fr).blocks b = m.blocks b := by
  simp [Mem.release, h]

theorem Mem.release_local (m : Mem) (fr : Frame) {b : Nat} (h : b ∈ fr.locals) :
    ((m.release fr).blocks b).alive = false := by
  simp [Mem.release, h]

@[simp] theorem Mem.release_next (m : Mem) (fr : Frame) : (m.release fr).next = m.next := rfl

theorem read_release_local (m : Mem) (fr : Frame) {b : Nat} (h : b ∈ fr.locals) (off : Nat) (t : TbcCore.Tag)
    (ty : MemTy) : (m.release fr).read (.ptr b off t) ty = none :=
  read_dead (Mem.release_local m fr h) off t ty

theorem read_release_other (m : Mem) (fr : Frame) {b : Nat} (h : b ∉ fr.locals) (off : Nat) (t : TbcCore.Tag)
    (ty : MemTy) : (m.release fr).read (.ptr b off t) ty = m.read (.ptr b off t) ty :=
  read_of_block_eq (Mem.release_other m fr h) off t ty

/-- A local's block on entry: a parameter's, alive, holds its argument; any other's is dead until a
`live` of it. -/
def LocalTy.block (t : LocalTy) (arg : Option Value) : Blk :=
  match t, arg with
  | .val ty, some v => (Blk.fresh .«local» ty.width).put 0 ty v
  | t, _ => { Blk.fresh .«local» t.size with alive := false }

/-- A parameter's block holds its argument, read through any tag. -/
theorem read_param (m : Mem) (ty : MemTy) (v : Value) (t : TbcCore.Tag) (adm : ty.admits v = true := by rfl) :
    (m.alloc (LocalTy.block (.val ty) (some v))).read (.ptr m.next 0 t) ty = some v := by
  simp [Mem.read, Mem.alloc_same, LocalTy.block, Blk.fresh, Blk.get_put_same _ _ _ _ adm]

theorem root_param (m : Mem) (ty : MemTy) (v : Value) :
    (m.alloc (LocalTy.block (.val ty) (some v))).Root m.next ty.width := by
  simp [Mem.Root, Mem.alloc_same, LocalTy.block, Blk.fresh]

def Mem.allocLocals (m : Mem) : List LocalTy → List Value → Mem × List Nat
  | [], _ => (m, [])
  | t :: ts, vs =>
    let (m', bs) := (m.alloc (t.block vs.head?)).allocLocals ts vs.tail
    (m', m.next :: bs)

/-- Whether arguments fit the parameters: one scalar of the parameter's type each. -/
def Func.accepts (f : Func) (args : List Value) : Bool :=
  args.length == f.params && f.params ≤ f.locals.length &&
    (f.locals.zip args).all fun (t, v) =>
      match t with
      | .val ty => ty.admits v
      | .obj _ => false

/-- A frame of `f` on its arguments, its locals fresh blocks; arguments that do not fit are
undefined. -/
def Func.enter (f : Func) (m : Mem) (args : List Value) : Res (Mem × Frame) :=
  if f.accepts args then
    let (m, bs) := m.allocLocals f.locals args
    .ok (m, { func := f, locals := bs })
  else .ub

inductive Status where
  | running
  /-- The top frame returned this value to the frame below, or the run's function returned it when
  the stack is empty. -/
  | ret (value : Option Value)
  /-- An exception of this type is unwinding into the top frame, or out of the run's function when
  the stack is empty. -/
  | unwind (exn : String)
  | trap
  | ub
  deriving DecidableEq, Repr, Inhabited

structure State where
  mem : Mem
  /-- How many `malloc`s the run has made: the oracle's index. -/
  made : Nat
  stack : List Frame
  status : Status

/-- What the running frame does: the memory, mallocs and status after it, and the frames that
replace it at the top of the stack. It never looks below the frame. -/
def Program.instr (P : Program) (o : Oracle) (m : Mem) (k : Nat) (fr : Frame) :
    Res (Mem × Nat × List Frame × Status) :=
  match fr.func.blocks[fr.block]? with
  | none => .ub
  | some blk =>
    match blk.stmts[fr.index]? with
    | some (.call _ g args) => do
      let (m, vs) ← m.operands fr args
      match P.find g with
      | some f => do
        let (m, callee) ← f.enter m vs
        pure (m, k, [callee, fr], .running)
      | none =>
        match Extern.ofName g with
        | some e => do
          let (m, k, v) ← e.run o k m vs
          pure (m, k, [fr], .ret v)
        | none => .ub
    | some st => do
      let (m, fr) ← m.exec fr st
      pure (m, k, [fr], .running)
    | none =>
      match blk.term with
      | .goto l => pure (m, k, [fr.jump l], .running)
      | .branch c yes no => do
        let (m, n) ← m.int fr c
        pure (m, k, [fr.jump (if n = 0 then no else yes)], .running)
      | .ret none => pure (m.release fr, k, [], .ret none)
      | .ret (some op) => do
        let (m, v) ← m.operand fr op
        pure (m.release fr, k, [], .ret (some v))
      | .unreachable => .ub
      | .trap _ => .trap
      | .throw e => pure (m, k, [fr], .unwind e)
      | .resume =>
        match fr.exn with
        | some e => pure (m.release fr, k, [], .unwind e)
        | none => .ub

/-- A value returned to a frame at a call goes to the call's destination. -/
def Mem.resume (m : Mem) (fr : Frame) (v : Option Value) : Res Mem :=
  match fr.stmt? with
  | some (.call (some p) _ _) =>
    match v with
    | some v => m.write fr p v
    | none => .ub
  | some (.call none _ _) => .ok m
  | _ => .ub

/-- An exception `e` unwinding into frame `fr`, above `more`, in memory `m`: the unwind label of
`fr`'s block catches it, or `fr` ends and `e` goes on unwinding into `more`. -/
def State.unwindInto (m : Mem) (k : Nat) (fr : Frame) (more : List Frame) (e : String) : State :=
  match (fr.func.blocks[fr.block]?).bind (·.unwind) with
  | some l => { mem := m, made := k, stack := { fr.jump l with exn := some e } :: more, status := .running }
  | none => { mem := m.release fr, made := k, stack := more, status := .unwind e }

@[simp] theorem State.unwindInto_made (m : Mem) (k : Nat) (fr : Frame) (more : List Frame) (e : String) :
    (State.unwindInto m k fr more e).made = k := by
  unfold State.unwindInto; split <;> rfl

def Program.step (P : Program) (o : Oracle) (s : State) : State :=
  match s.status, s.stack with
  | .running, fr :: more =>
    match P.instr o s.mem s.made fr with
    | .ok (m, k, top, st) => { mem := m, made := k, stack := top ++ more, status := st }
    | .trap => { s with status := .trap }
    | .ub => { s with status := .ub }
  | .running, [] => { s with status := .ub }
  | .ret v, fr :: more =>
    match s.mem.resume fr v with
    | .ok m => { s with mem := m, stack := fr.next :: more, status := .running }
    | .trap => { s with status := .trap }
    | .ub => { s with status := .ub }
  | .unwind e, fr :: more => State.unwindInto s.mem s.made fr more e
  | _, _ => s

def Program.run (P : Program) (o : Oracle) : Nat → State → State
  | 0, s => s
  | n + 1, s => P.run o n (P.step o s)

/-- `f` alone on the stack, entered on `args` in `m`, `k` mallocs into the run. -/
def Func.call (f : Func) (m : Mem) (args : List Value) (k : Nat) : State :=
  match f.enter m args with
  | .ok (m', fr) => { mem := m', made := k, stack := [fr], status := .running }
  | .trap => { mem := m, made := k, stack := [], status := .trap }
  | .ub => { mem := m, made := k, stack := [], status := .ub }

/-- A run of `f` from memory `m0` on `args`: `P.run oracle n (f.start m0 args)`. A result may be a
pointer, as a function returning `T&` does. -/
def Func.start (f : Func) (m0 : Mem) (args : List Value) : State := f.call m0 args 0

/-! ## Every step keeps the memory fresh

No block from `next` on is ever alive, so a block a `live`, an entry or a `malloc` allocates is
new: no pointer the program holds is into it. -/

section Fresh

variable {P : Program} {o : Oracle} {fr : Frame}

theorem Mem.Fresh.place {m m' : Mem} {p : Place} {ptr : Value} {ty : MemTy} (fresh : m.Fresh)
    (h : m.place fr p = .ok (m', ptr, ty)) : m'.Fresh := by
  cases p with
  | var x =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact fresh
  | «at» r off ty =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    obtain ⟨⟨m1, base⟩, h1, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact fresh.load h1

theorem Mem.Fresh.operand {m m' : Mem} {op : Operand} {v : Value} (fresh : m.Fresh)
    (h : m.operand fr op = .ok (m', v)) : m'.Fresh := by
  cases op with
  | const n => cases (Prod.mk.inj (pure_ok h)).1; exact fresh
  | copy p =>
    unfold Mem.operand at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    exact (fresh.place h1).load h
  | null => cases (Prod.mk.inj (pure_ok h)).1; exact fresh
  | addr x =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact fresh
  | global g =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact fresh

theorem Mem.Fresh.int {m m' : Mem} {op : Operand} {n : Int} (fresh : m.Fresh)
    (h : m.int fr op = .ok (m', n)) : m'.Fresh := by
  unfold Mem.int at h
  obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
  cases v with
  | int _ => cases (Prod.mk.inj (pure_ok h)).1; exact fresh.operand h1
  | _ => cases h

theorem Mem.Fresh.operands {m m' : Mem} {ops : List Operand} {vs : List Value} (fresh : m.Fresh)
    (h : m.operands fr ops = .ok (m', vs)) : m'.Fresh := by
  induction ops generalizing m vs with
  | nil => cases (Prod.mk.inj (pure_ok h)).1; exact fresh
  | cons op ops ih =>
    unfold Mem.operands at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, vs'⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact ih (fresh.operand h1) h2

theorem Mem.Fresh.rvalue {m m' : Mem} {rv : Rvalue} {v : Value} (fresh : m.Fresh)
    (h : m.rvalue fr rv = .ok (m', v)) : m'.Fresh := by
  cases rv with
  | use op => exact fresh.operand h
  | binop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.int h1).int h2
  | cast ty a =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact fresh.int h1
  | offset a i scale =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.operand h1).int h2
  | ptrcmp op a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.operand h1).operand h2
  | bitop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.int h1).int h2
  | shift op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.int h1).int h2
  | count op ty a f =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.int h1).int h2

theorem Mem.Fresh.write {m m' : Mem} {p : Place} {v : Value} (fresh : m.Fresh)
    (h : m.write fr p v = .ok m') : m'.Fresh := by
  unfold Mem.write at h
  obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
  exact (fresh.place h1).store h

theorem Mem.Fresh.exec {m m' : Mem} {st : Stmt} {fr' : Frame} (fresh : m.Fresh)
    (h : m.exec fr st = .ok (m', fr')) : m'.Fresh := by
  cases st with
  | assign p rv =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.rvalue h1).write h2
  | kill p =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (fresh.place h1).kill h2
  | live x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1
      exact (fresh.endBlock _).alloc _
    · cases h
  | dead x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1
      exact fresh.endBlock _
    · cases h
  | call => cases h

theorem Mem.Fresh.release {m : Mem} (fresh : m.Fresh) (fr : Frame) : (m.release fr).Fresh := by
  intro b le
  by_cases h : b ∈ fr.locals
  · exact Mem.release_local m fr h
  · rw [Mem.release_other m fr h]; exact fresh b le

theorem Mem.Fresh.allocLocals {m : Mem} (fresh : m.Fresh) (ts : List LocalTy) (vs : List Value) :
    (m.allocLocals ts vs).1.Fresh := by
  induction ts generalizing m vs with
  | nil => exact fresh
  | cons t ts ih => exact ih (fresh.alloc _) vs.tail

theorem Mem.Fresh.enter {f : Func} {m m' : Mem} {vs : List Value} {fr' : Frame} (fresh : m.Fresh)
    (h : f.enter m vs = .ok (m', fr')) : m'.Fresh := by
  unfold Func.enter at h
  split at h
  · cases (Prod.mk.inj (Res.ok.inj h)).1
    exact fresh.allocLocals _ _
  · cases h

theorem Mem.Fresh.instr {m m' : Mem} {k k' : Nat} {top : List Frame} {st : Status} (fresh : m.Fresh)
    (h : P.instr o m k fr = .ok (m', k', top, st)) : m'.Fresh := by
  unfold Program.instr at h
  split at h
  · cases h
  · split at h
    · obtain ⟨⟨m1, vs⟩, h1, h⟩ := bind_ok h
      dsimp only at h
      split at h
      · obtain ⟨⟨m2, callee⟩, h2, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact (fresh.operands h1).enter h2
      · split at h
        · obtain ⟨⟨m2, k2, v⟩, h2, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          exact (fresh.operands h1).extern h2
        · cases h
    · obtain ⟨⟨m1, fr1⟩, h1, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact fresh.exec h1
    · split at h
      · cases (Prod.mk.inj (pure_ok h)).1; exact fresh
      · obtain ⟨⟨m1, n⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact fresh.int h1
      · cases (Prod.mk.inj (pure_ok h)).1; exact fresh.release fr
      · obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact (fresh.operand h1).release fr
      · cases h
      · cases h
      · cases (Prod.mk.inj (pure_ok h)).1; exact fresh
      · split at h
        · cases (Prod.mk.inj (pure_ok h)).1; exact fresh.release fr
        · cases h

theorem Mem.Fresh.resume {m m' : Mem} {v : Option Value} (fresh : m.Fresh) (h : m.resume fr v = .ok m') :
    m'.Fresh := by
  unfold Mem.resume at h
  split at h
  · split at h
    · exact fresh.write h
    · cases h
  · cases h; exact fresh
  · cases h

/-- Every step keeps the memory fresh. -/
theorem step_fresh {s : State} (fresh : s.mem.Fresh) : (P.step o s).mem.Fresh := by
  obtain ⟨mem, made, stack, status⟩ := s
  simp only at fresh
  unfold Program.step
  cases status with
  | running =>
    cases stack with
    | nil => exact fresh
    | cons fr more =>
      simp only
      split
      · rename_i h; exact fresh.instr h
      · exact fresh
      · exact fresh
  | ret v =>
    cases stack with
    | nil => exact fresh
    | cons fr more =>
      simp only
      split
      · rename_i h; exact fresh.resume h
      · exact fresh
      · exact fresh
  | unwind e =>
    cases stack with
    | nil => exact fresh
    | cons fr more =>
      simp only [State.unwindInto]
      split
      · exact fresh
      · exact fresh.release fr
  | trap => exact fresh
  | ub => exact fresh

theorem run_fresh : ∀ (n : Nat) {s : State}, s.mem.Fresh → (P.run o n s).mem.Fresh
  | 0, _, fresh => fresh
  | n + 1, _, fresh => run_fresh n (step_fresh fresh)

/-- A function entered in a fresh memory is in a fresh memory. -/
theorem call_fresh {f : Func} {m : Mem} (fresh : m.Fresh) (vs : List Value) (k : Nat) : (f.call m vs k).mem.Fresh := by
  unfold Func.call
  split
  · rename_i h; exact fresh.enter h
  · exact fresh
  · exact fresh

end Fresh

/-! ## Lifetimes, decided

A pointer into a local outlives the local's scope, and using it is undefined, also when the local
lives again in the next iteration of a loop. The kernel decides each run, of a program with no
other function and with every `malloc` succeeding; none of them calls. -/

/-- `int* p; { int x = 1; p = &x; } *p = 2; return *p;`: `p` is local 0, `x` local 1, whose scope ends
at `dead 1`; without `ends`, the scope does not end, and the run returns 2. -/
def useAfterScope (ends : Bool) : Func :=
  { name := "useAfterScope", display := "use after scope", locals := [.val .ptr, .val i32], params := 0,
    blocks :=
      [ { stmts := [.live 0, .live 1, .assign (.var 1) (.use (.const 1)), .assign (.var 0) (.use (.addr 1))] ++
            (if ends then [.dead 1] else []) ++ [.assign (.«at» 0 0 i32) (.use (.const 2))],
          term := .ret (some (.copy (.«at» 0 0 i32))) } ] }

theorem useAfterScope_ub :
    ((Program.mk []).run (fun _ _ => true) 10 ((useAfterScope true).start Mem.empty [])).status =
      .ub := by
  decide +kernel

theorem useInScope_ret :
    ((Program.mk []).run (fun _ _ => true) 10 ((useAfterScope false).start Mem.empty [])).status =
      .ret (some (.int 2)) := by
  decide +kernel

/-- `int* p; for (int i = 0;; i = 1) { int x = i; if (i == 0) { p = &x; continue; } *p = 5; return; }`:
`p`, `i`, `x` and the condition are locals 0 to 3. The second iteration's store goes through a pointer
to the first iteration's `x`, dead although `x` lives again. With `fresh`, it stores into the live `x`
instead, and returns. -/
def loopEscape (fresh : Bool) : Func :=
  { name := "loopEscape", display := "loop escape", locals := [.val .ptr, .val i32, .val i32, .val bool],
    params := 0,
    blocks :=
      [ { stmts := [.live 0, .live 1, .live 3, .assign (.var 1) (.use (.const 0))], term := .goto 1 },
        { stmts :=
            [.live 2, .assign (.var 2) (.use (.copy (.var 1))),
             .assign (.var 3) (.binop .eq ⟨32, true⟩ (.copy (.var 1)) (.const 0))],
          term := .branch (.copy (.var 3)) 2 3 },
        { stmts := [.assign (.var 0) (.use (.addr 2)), .dead 2, .assign (.var 1) (.use (.const 1))],
          term := .goto 1 },
        { stmts := [.assign (if fresh then .var 2 else .«at» 0 0 i32) (.use (.const 5))], term := .ret none } ] }

theorem loopEscape_ub :
    ((Program.mk []).run (fun _ _ => true) 30 ((loopEscape false).start Mem.empty [])).status =
      .ub := by
  decide +kernel

theorem loopFresh_ret :
    ((Program.mk []).run (fun _ _ => true) 30 ((loopEscape true).start Mem.empty [])).status =
      .ret none := by
  decide +kernel

/-! ## Bytes, decided

A `std::size_t` stored and read back byte by byte, as `ds::String` reads its tag: the last byte of a
heap string's capacity, whose top bit is the heap flag. -/

/-- `std::size_t c = 0x8000000000000017; return (unsigned char)((char*)&c)[byte] & mask;`: `c` is
local 0, a pointer to it local 1, the byte local 2, as `unsigned char` local 3, the result local 4. -/
def byteOf (byte : Nat) (mask : Int) : Func :=
  { name := "byteOf", display := "byte of", locals := [.obj 8, .val .ptr, .val (.int ⟨8, true⟩), .val (.int ⟨8, false⟩),
      .val (.int ⟨8, false⟩)], params := 0,
    blocks :=
      [ { stmts :=
            [.live 0, .live 1, .assign (.var 1) (.use (.addr 0)),
             .assign (.«at» 1 0 (.int ⟨64, false⟩)) (.use (.const 0x8000000000000017)),
             .live 2, .assign (.var 2) (.use (.copy (.«at» 1 byte (.int ⟨8, true⟩)))),
             .live 3, .assign (.var 3) (.cast ⟨8, false⟩ (.copy (.var 2))),
             .live 4, .assign (.var 4) (.bitop .and ⟨8, false⟩ (.copy (.var 3)) (.const mask))],
          term := .ret (some (.copy (.var 4))) } ] }

/-- The top byte is `0x80`, its flag set. -/
theorem byteOf_top :
    ((Program.mk []).run (fun _ _ => true) 20 ((byteOf 7 0x80).start Mem.empty [])).status = .ret (some (.int 0x80)) := by
  decide +kernel

/-- The low byte is `0x17`. -/
theorem byteOf_low :
    ((Program.mk []).run (fun _ _ => true) 20 ((byteOf 0 0xff).start Mem.empty [])).status = .ret (some (.int 0x17)) := by
  decide +kernel

/-- A byte past the 8 the store wrote was never written: reading it is undefined. -/
theorem byteOf_past :
    ((Program.mk []).run (fun _ _ => true) 20 ((byteOf 8 0xff).start Mem.empty [])).status = .ub := by
  decide +kernel

end TbcHeap
