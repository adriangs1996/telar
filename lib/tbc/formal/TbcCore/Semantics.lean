import TbcCore.Syntax

/-!
# tbc-core semantics

An executable small-step semantics. Memory is one allocation per local, holding one value or
nothing (uninitialized). Every pointer carries a tag, and every allocation keeps the permission of
each tag, as Tree Borrows does: a local's own accesses go through the root tag 0, and each borrow
adds a child of the root. An access is a *child* access for the tag it goes through and for the
root, and a *foreign* access for every other tag; the transitions are Tree Borrows' for
unprotected tags (Villani, Hostert, Dreyer, Jung, "Tree Borrows", PLDI 2025, Fig. 4).

A step either continues, traps (defined: the program stops, as a Rust panic with `panic=abort`),
or reaches undefined behavior. The soundness theorem says a checked function never reaches it.
-/

namespace TbcCore

/-- A tag names one pointer's permission inside an allocation. Tag 0 is the allocation's root. -/
abbrev Tag := Nat

/-- Tree Borrows' permissions. `reserved` is a `&mut` not yet written through; `active` one that
was; `frozen` is a `&`; `disabled` may not be used again. -/
inductive Perm where
  | reserved
  | active
  | frozen
  | disabled
  deriving DecidableEq, Repr, Inhabited

inductive AccessKind where
  | read
  | write
  deriving DecidableEq, Repr, Inhabited

/-- The transition of a tag the access goes through, or of one of its ancestors; `none` is
undefined behavior. -/
def Perm.child : AccessKind → Perm → Option Perm
  | .read, .disabled => none
  | .read, p => some p
  | .write, .reserved => some .active
  | .write, .active => some .active
  | .write, _ => none

/-- The transition of every other tag of the allocation. Foreign accesses are never undefined
behavior for an unprotected tag; they only restrict what the tag may do next. -/
def Perm.foreign : AccessKind → Perm → Perm
  | .read, .active => .frozen
  | .read, p => p
  | .write, _ => .disabled

inductive Value where
  | int (n : Int)
  | ptr (block : Nat) (tag : Tag)
  deriving DecidableEq, Repr, Inhabited

structure Alloc where
  alive : Bool
  cell : Option Value
  perms : Tag → Option Perm

/-- What the functions a function calls do: what each returns for the integers it is given, or
`none` when it traps, and what it writes through the `&mut` it is given at each position. A callee
reaches its own undefined behavior or none, which is its own soundness. It reaches the caller's
memory only through the references it is given: a `&` it reads, a `&mut` it may write, which the
semantics makes it do. The caller's soundness holds for every `Calls`. -/
structure Calls where
  /-- What the `n`-th call of a run returns, by callee and arguments: a callee may keep state, so
  two calls with the same arguments may return different values. -/
  result : Nat → String → List Int → Option Int
  /-- What the `n`-th call writes through its `&mut` argument at each position. -/
  writes : Nat → String → Nat → Int

structure Mem where
  allocs : Nat → Alloc
  /-- The next fresh tag: every tag in use is below it. -/
  next : Tag
  calls : Calls
  /-- How many calls the run has made. -/
  made : Nat

/-- `f` with `x` mapped to `v`. -/
def update {α : Type} (f : Nat → α) (x : Nat) (v : α) : Nat → α :=
  fun y => if y = x then v else f y

/-- The result of a step of evaluation: a value, a trap, or undefined behavior. -/
inductive Res (α : Type) where
  | ok (a : α)
  | trap
  | ub
  deriving Repr

def Res.bind {α β : Type} : Res α → (α → Res β) → Res β
  | .ok a, f => f a
  | .trap, _ => .trap
  | .ub, _ => .ub

instance : Monad Res where
  pure := .ok
  bind := Res.bind

@[simp] theorem Res.ok_bind {α β : Type} (a : α) (f : α → Res β) : (Res.ok a >>= f) = f a := rfl
@[simp] theorem Res.trap_bind {α β : Type} (f : α → Res β) : ((Res.trap : Res α) >>= f) = .trap := rfl
@[simp] theorem Res.ub_bind {α β : Type} (f : α → Res β) : ((Res.ub : Res α) >>= f) = .ub := rfl
@[simp] theorem Res.pure_eq {α : Type} (a : α) : (Pure.pure a : Res α) = .ok a := rfl

/-- An `Option` whose `none` is undefined behavior. -/
def Res.ofOption {α : Type} : Option α → Res α
  | some a => .ok a
  | none => .ub

/-- A fresh allocation, as `StorageLive` makes it: alive, uninitialized, its root active. -/
def Alloc.fresh : Alloc :=
  { alive := true, cell := none, perms := fun t => if t = 0 then some .active else none }

/-- An access to an allocation through tag `t`. -/
def Alloc.access (a : Alloc) (t : Tag) (k : AccessKind) : Option Alloc :=
  if a.alive then
    match a.perms t, a.perms 0 with
    | some p, some p0 =>
      match p.child k, p0.child k with
      | some p', some p0' =>
        some { a with perms := fun u =>
          if u = t then some p' else if u = 0 then some p0' else (a.perms u).map (Perm.foreign k) }
      | _, _ => none
    | _, _ => none
  else
    none

def Mem.set (m : Mem) (b : Nat) (a : Alloc) : Mem :=
  { m with allocs := update m.allocs b a }

/-- Reads the value of local `x` through its root. -/
def Mem.readVar (m : Mem) (x : Local) : Res (Mem × Value) := do
  let a ← Res.ofOption ((m.allocs x).access 0 .read)
  let v ← Res.ofOption a.cell
  pure (m.set x a, v)

/-- The referent of reference local `r`: its block and tag. -/
def Mem.target (m : Mem) (r : Local) : Res (Mem × Nat × Tag) := do
  let (m, v) ← m.readVar r
  match v with
  | .ptr b t => pure (m, b, t)
  | .int _ => .ub

def Mem.readPlace (m : Mem) : Place → Res (Mem × Value)
  | .var x => m.readVar x
  | .deref r => do
    let (m, b, t) ← m.target r
    let a ← Res.ofOption ((m.allocs b).access t .read)
    let v ← Res.ofOption a.cell
    pure (m.set b a, v)

def Mem.writePlace (m : Mem) (p : Place) (v : Value) : Res Mem :=
  match p with
  | .var x => do
    let a ← Res.ofOption ((m.allocs x).access 0 .write)
    pure (m.set x { a with cell := some v })
  | .deref r => do
    let (m, b, t) ← m.target r
    let a ← Res.ofOption ((m.allocs b).access t .write)
    pure (m.set b { a with cell := some v })

def Mem.operand (m : Mem) : Operand → Res (Mem × Value)
  | .const n => pure (m, .int n)
  | .copy p => m.readPlace p

def Mem.int (m : Mem) (o : Operand) : Res (Mem × Int) := do
  let (m, v) ← m.operand o
  match v with
  | .int n => pure (m, n)
  | .ptr _ _ => .ub

/-- `n` wrapped into the range of `ty`. -/
def IntTy.wrap (ty : IntTy) (n : Int) : Int :=
  if ty.signed then n.bmod (2 ^ ty.bits) else n % ((2 : Int) ^ ty.bits)

/-- Whether `n` is a value of `ty`. -/
def IntTy.holds (ty : IntTy) (n : Int) : Bool :=
  if ty.signed then -((2 : Int) ^ (ty.bits - 1)) ≤ n && n < (2 : Int) ^ (ty.bits - 1)
  else 0 ≤ n && n < (2 : Int) ^ ty.bits

/-- The smallest value of a signed type, which divided by -1 overflows. -/
def IntTy.min (ty : IntTy) : Int :=
  if ty.signed then -((2 : Int) ^ (ty.bits - 1)) else 0

/-- The type of an operation's result on `ty`: a comparison gives a bool, 0 or 1, as in C++. -/
def BinOp.result (op : BinOp) (ty : IntTy) : IntTy :=
  match op with
  | .lt | .le | .eq | .ne | .flt | .fle | .feq | .fne => ⟨1, false⟩
  | .sitof | .uitof | .ftoui => ⟨64, false⟩
  | .ftosi => ⟨64, true⟩
  | _ => ty

/-- The result `r` of dividing `x` by `y`, values of `ty`: a trap for a zero divisor, undefined for
the minimum divided by -1. -/
def IntTy.divide (ty : IntTy) (x y r : Int) : Res Int :=
  if y = 0 then .trap else if ty.signed ∧ x = ty.min ∧ y = -1 then .ub else .ok (ty.wrap r)

/-- The bits of `n` in `ty`: `n` modulo `2 ^ bits`, as an unsigned number. -/
def IntTy.rawBits (ty : IntTy) (n : Int) : Nat := (n % ((2 : Int) ^ ty.bits)).toNat

/-- An operation on the values of its operands in `ty`. Division by zero and oversized shifts trap,
as the build makes them trap and Rust panics; dividing the minimum by -1 is undefined, as it is in
C++ and LLVM, which no flag traps. Comparisons give 1 or 0. -/
def BinOp.eval (op : BinOp) (ty : IntTy) (a b : Int) : Res Int :=
  match op with
  | .add => .ok (ty.wrap (ty.wrap a + ty.wrap b))
  | .sub => .ok (ty.wrap (ty.wrap a - ty.wrap b))
  | .mul => .ok (ty.wrap (ty.wrap a * ty.wrap b))
  | .div => ty.divide (ty.wrap a) (ty.wrap b) ((ty.wrap a).tdiv (ty.wrap b))
  | .rem => ty.divide (ty.wrap a) (ty.wrap b) ((ty.wrap a).tmod (ty.wrap b))
  | .bitand => .ok (ty.wrap (Nat.land (ty.rawBits a) (ty.rawBits b)))
  | .bitor => .ok (ty.wrap (Nat.lor (ty.rawBits a) (ty.rawBits b)))
  | .bitxor => .ok (ty.wrap (Nat.xor (ty.rawBits a) (ty.rawBits b)))
  | .shl =>
    let n := ty.wrap b
    if 0 ≤ n ∧ n < ty.bits then .ok (ty.wrap (ty.rawBits a * 2 ^ n.toNat)) else .trap
  | .shr =>
    let n := ty.wrap b
    if 0 ≤ n ∧ n < ty.bits then
      .ok (ty.wrap (if ty.signed then (ty.wrap a).fdiv (2 ^ n.toNat) else ty.rawBits a / 2 ^ n.toNat))
    else .trap
  | .lt => .ok (if ty.wrap a < ty.wrap b then 1 else 0)
  | .le => .ok (if ty.wrap a ≤ ty.wrap b then 1 else 0)
  | .eq => .ok (if ty.wrap a = ty.wrap b then 1 else 0)
  | .ne => .ok (if ty.wrap a = ty.wrap b then 0 else 1)
  | .fadd => .ok (ty.wrap (Float.toBits (Float.ofBits (UInt64.ofNat (ty.rawBits a)) + Float.ofBits (UInt64.ofNat (ty.rawBits b)))).toNat)
  | .fsub => .ok (ty.wrap (Float.toBits (Float.ofBits (UInt64.ofNat (ty.rawBits a)) - Float.ofBits (UInt64.ofNat (ty.rawBits b)))).toNat)
  | .fmul => .ok (ty.wrap (Float.toBits (Float.ofBits (UInt64.ofNat (ty.rawBits a)) * Float.ofBits (UInt64.ofNat (ty.rawBits b)))).toNat)
  | .fdiv => .ok (ty.wrap (Float.toBits (Float.ofBits (UInt64.ofNat (ty.rawBits a)) / Float.ofBits (UInt64.ofNat (ty.rawBits b)))).toNat)
  | .flt => .ok (if Float.ofBits (UInt64.ofNat (ty.rawBits a)) < Float.ofBits (UInt64.ofNat (ty.rawBits b)) then 1 else 0)
  | .fle => .ok (if Float.ofBits (UInt64.ofNat (ty.rawBits a)) ≤ Float.ofBits (UInt64.ofNat (ty.rawBits b)) then 1 else 0)
  | .feq => .ok (if Float.ofBits (UInt64.ofNat (ty.rawBits a)) == Float.ofBits (UInt64.ofNat (ty.rawBits b)) then 1 else 0)
  | .fne => .ok (if Float.ofBits (UInt64.ofNat (ty.rawBits a)) != Float.ofBits (UInt64.ofNat (ty.rawBits b)) then 1 else 0)
  | .sitof => .ok (IntTy.wrap ⟨64, false⟩ (Float.toBits (Float.ofInt (ty.wrap a))).toNat)
  | .uitof => .ok (IntTy.wrap ⟨64, false⟩ (Float.toBits (Float.ofNat (ty.rawBits a))).toNat)
  | .ftosi => .ok (IntTy.wrap ⟨64, true⟩ (Float.toInt64 (Float.ofBits (UInt64.ofNat (ty.rawBits a)))).toInt)
  | .ftoui => .ok (IntTy.wrap ⟨64, false⟩ (Float.toUInt64 (Float.ofBits (UInt64.ofNat (ty.rawBits a)))).toNat)

/-- The permission a fresh reference starts with: a `&` frozen, a `&mut` reserved. -/
def Kind.perm : Kind → Perm
  | .shared => .frozen
  | .unique => .reserved

/-- A borrow retags: it reads through the parent, here the root, and adds a fresh child. -/
def Mem.borrow (m : Mem) (k : Kind) (x : Local) : Res (Mem × Value) := do
  let a ← Res.ofOption ((m.allocs x).access 0 .read)
  let a := { a with perms := update a.perms m.next (some k.perm) }
  pure ({ m with allocs := update m.allocs x a, next := m.next + 1 }, .ptr x m.next)

/-- The arguments of a call of `g`, left to right, and the integers it is given. A `&` argument is
read through, and its referent's value is given; a `&mut` argument is written through with the value
the callee leaves in it, as the strongest access it may make. -/
def Mem.callArgs (m : Mem) (g : String) : Nat → List CallArg → Res (Mem × List Int)
  | _, [] => pure (m, [])
  | i, .value o :: rest => do
    let (m, n) ← m.int o
    let (m, ns) ← m.callArgs g (i + 1) rest
    pure (m, n :: ns)
  | i, .shared r :: rest => do
    let (m, n) ← m.int (.copy (.deref r))
    let (m, ns) ← m.callArgs g (i + 1) rest
    pure (m, n :: ns)
  | i, .unique r :: rest => do
    let m ← m.writePlace (.deref r) (.int (m.calls.writes m.made g i))
    m.callArgs g (i + 1) rest

def Mem.rvalue (m : Mem) : Rvalue → Res (Mem × Value)
  | .use o => m.operand o
  | .binop op ty a b => do
    let (m, x) ← m.int a
    let (m, y) ← m.int b
    let n ← op.eval ty x y
    pure (m, .int n)
  | .borrow k x => m.borrow k x
  | .cast ty o => do
    let (m, n) ← m.int o
    pure (m, .int (ty.wrap n))
  | .call g ty args => do
    let (m, ns) ← m.callArgs g 0 args
    match m.calls.result m.made g ns with
    | some n => pure ({ m with made := m.made + 1 }, .int (ty.wrap n))
    | none => .trap

def Mem.exec (m : Mem) : Stmt → Res Mem
  | .assign p rv => do
    let (m, v) ← m.rvalue rv
    m.writePlace p v
  | .live x => pure (m.set x Alloc.fresh)
  | .dead x => pure (m.set x { m.allocs x with alive := false })

inductive Status where
  | running (block : Label) (index : Nat)
  | done (value : Int)
  | trap
  | ub
  deriving DecidableEq, Repr, Inhabited

structure State where
  mem : Mem
  status : Status

def State.of (m : Mem) : Res Status → State
  | .ok s => { mem := m, status := s }
  | .trap => { mem := m, status := .trap }
  | .ub => { mem := m, status := .ub }

def Func.step (f : Func) (s : State) : State :=
  match s.status with
  | .running b i =>
    match f.blocks[b]? with
    | none => { s with status := .ub }
    | some blk =>
      match blk.stmts[i]? with
      | some st =>
        match s.mem.exec st with
        | .ok m => { mem := m, status := .running b (i + 1) }
        | .trap => { s with status := .trap }
        | .ub => { s with status := .ub }
      | none =>
        match blk.term with
        | .goto l => { s with status := .running l 0 }
        | .branch c yes no =>
          match s.mem.int c with
          | .ok (m, n) => { mem := m, status := .running (if n = 0 then no else yes) 0 }
          | .trap => { s with status := .trap }
          | .ub => { s with status := .ub }
        | .ret o =>
          match s.mem.int o with
          | .ok (m, n) => { mem := m, status := .done n }
          | .trap => { s with status := .trap }
          | .ub => { s with status := .ub }
        | .unreachable => { s with status := .ub }
  | _ => s

def Func.run (f : Func) : Nat → State → State
  | 0, s => s
  | n + 1, s => f.run n (f.step s)

/-- An argument converted to its parameter's type, as a C++ call converts it. -/
def Func.argument (f : Func) (x : Local) (n : Int) : Value :=
  match f.ty x with
  | .int ty => .int (ty.wrap n)
  | .ref _ => .int n

/-- The memory on entry: every local's storage live, the parameters holding the arguments, and
every other allocation dead; `calls` is what the functions it calls return. -/
def Func.entry (f : Func) (args : List Int) (calls : Calls) : Mem :=
  { allocs := fun x =>
      if x < f.locals.length then
        { Alloc.fresh with cell := if x < f.params then (args[x]?).map (f.argument x) else none }
      else
        { Alloc.fresh with alive := false }
    next := 1
    calls
    made := 0 }

/-- A run from the entry; by default every call traps. -/
def Func.start (f : Func) (args : List Int) (calls : Calls := ⟨fun _ _ _ => none, fun _ _ _ => 0⟩) : State :=
  { mem := f.entry args calls, status := .running 0 0 }

end TbcCore
