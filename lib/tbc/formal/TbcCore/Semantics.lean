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

structure Mem where
  allocs : Nat → Alloc
  /-- The next fresh tag: every tag in use is below it. -/
  next : Tag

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

/-- The smallest value of a signed type, which divided by -1 overflows. -/
def IntTy.min (ty : IntTy) : Int :=
  if ty.signed then -((2 : Int) ^ (ty.bits - 1)) else 0

/-- An operation's result; `none` traps, as Rust panics on division by zero and on the one
overflowing division. Comparisons give 1 or 0. -/
def BinOp.eval (op : BinOp) (ty : IntTy) (a b : Int) : Option Int :=
  match op with
  | .add => some (ty.wrap (a + b))
  | .sub => some (ty.wrap (a - b))
  | .mul => some (ty.wrap (a * b))
  | .div => if b = 0 ∨ (ty.signed ∧ a = ty.min ∧ b = -1) then none else some (ty.wrap (a.tdiv b))
  | .rem => if b = 0 ∨ (ty.signed ∧ a = ty.min ∧ b = -1) then none else some (ty.wrap (a.tmod b))
  | .lt => some (if a < b then 1 else 0)
  | .le => some (if a ≤ b then 1 else 0)
  | .eq => some (if a = b then 1 else 0)
  | .ne => some (if a = b then 0 else 1)

/-- The permission a fresh reference starts with: a `&` frozen, a `&mut` reserved. -/
def Kind.perm : Kind → Perm
  | .shared => .frozen
  | .unique => .reserved

/-- A borrow retags: it reads through the parent, here the root, and adds a fresh child. -/
def Mem.borrow (m : Mem) (k : Kind) (x : Local) : Res (Mem × Value) := do
  let a ← Res.ofOption ((m.allocs x).access 0 .read)
  let a := { a with perms := update a.perms m.next (some k.perm) }
  pure ({ allocs := update m.allocs x a, next := m.next + 1 }, .ptr x m.next)

def Mem.rvalue (m : Mem) : Rvalue → Res (Mem × Value)
  | .use o => m.operand o
  | .binop op ty a b => do
    let (m, x) ← m.int a
    let (m, y) ← m.int b
    match op.eval ty x y with
    | some n => pure (m, .int n)
    | none => .trap
  | .borrow k x => m.borrow k x
  | .cast ty o => do
    let (m, n) ← m.int o
    pure (m, .int (ty.wrap n))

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
  | _ => s

def Func.run (f : Func) : Nat → State → State
  | 0, s => s
  | n + 1, s => f.run n (f.step s)

/-- The memory on entry: every local's storage live, the parameters holding the arguments, and
every other allocation dead. -/
def Func.entry (f : Func) (args : List Int) : Mem :=
  { allocs := fun x =>
      if x < f.locals.length then
        { Alloc.fresh with cell := if x < f.params then (args[x]?).map Value.int else none }
      else
        { Alloc.fresh with alive := false }
    next := 1 }

def Func.start (f : Func) (args : List Int) : State :=
  { mem := f.entry args, status := .running 0 0 }

end TbcCore
