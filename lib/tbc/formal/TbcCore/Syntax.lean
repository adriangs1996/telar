/-!
# tbc-core syntax

tbc-core is the language `tbc` lowers checked C++ into: a function is a list of locals and a
control-flow graph of basic blocks, as Rust's MIR is. A local holds an integer or a reference to an
integer local; a place is a local or the referent of a reference local. A function may call others
with integers and references; what they do is theirs, and the soundness theorem holds whatever they
return and write through the `&mut` they are given.
-/

namespace TbcCore

/-- A local of a function, by its index. Local `x` lives in memory block `x`. -/
abbrev Local := Nat

/-- A basic block of a function, by its index. Block 0 is the entry. -/
abbrev Label := Nat

/-- How a reference may access its referent: `shared` is Rust's `&T`, `unique` its `&mut T`. -/
inductive Kind where
  | shared
  | unique
  deriving DecidableEq, Repr, Inhabited

/-- An integer of `bits` bits, signed or not. Arithmetic wraps, as `-fwrapv` and Rust's release
builds make it. -/
structure IntTy where
  bits : Nat
  signed : Bool
  deriving DecidableEq, Repr, Inhabited

/-- The type of a local: an integer, or a reference to an integer local. -/
inductive Ty where
  | int (ty : IntTy)
  | ref (kind : Kind)
  deriving DecidableEq, Repr, Inhabited

/-- Storage: a local, or what a reference local designates. -/
inductive Place where
  | var (x : Local)
  | deref (r : Local)
  deriving DecidableEq, Repr, Inhabited

inductive Operand where
  | const (n : Int)
  | copy (p : Place)
  deriving DecidableEq, Repr, Inhabited

inductive BinOp where
  | add
  | sub
  | mul
  | div
  | rem
  | bitand
  | bitor
  | bitxor
  | shl
  | shr
  | lt
  | le
  | eq
  | ne
  | fadd
  | fsub
  | fmul
  | fdiv
  | flt
  | fle
  | feq
  | fne
  | sitof
  | uitof
  | ftosi
  | ftoui
  deriving DecidableEq, Repr, Inhabited

/-- An argument of a call: an integer passed by value, or the referent of a reference local passed
as `&` or `&mut`. -/
inductive CallArg where
  | value (o : Operand)
  | shared (r : Local)
  | unique (r : Local)
  deriving DecidableEq, Repr, Inhabited

inductive Rvalue where
  | use (o : Operand)
  /-- An operation on integers of type `ty`. -/
  | binop (op : BinOp) (ty : IntTy) (a b : Operand)
  /-- `&x` or `&mut x`. -/
  | borrow (kind : Kind) (x : Local)
  /-- An integer converted to `ty`, wrapping, as C++'s integral conversions do. -/
  | cast (ty : IntTy) (o : Operand)
  /-- A call of another function, named by its identifier; its result is an integer of `ty`. -/
  | call (callee : String) (ty : IntTy) (args : List CallArg)
  deriving DecidableEq, Repr, Inhabited

inductive Stmt where
  | assign (p : Place) (rv : Rvalue)
  /-- The local's storage begins, uninitialized: MIR's `StorageLive`. -/
  | live (x : Local)
  /-- The local's storage ends: MIR's `StorageDead`. -/
  | dead (x : Local)
  deriving DecidableEq, Repr, Inhabited

inductive Terminator where
  | goto (target : Label)
  /-- To `yes` when the operand is not zero, to `no` otherwise. -/
  | branch (cond : Operand) (yes no : Label)
  | ret (value : Operand)
  /-- Control never reaches it; reaching it is undefined behavior, as falling off the end of a C++
  function that returns a value is. -/
  | unreachable
  deriving DecidableEq, Repr, Inhabited

structure Block where
  stmts : List Stmt
  term : Terminator
  deriving DecidableEq, Repr, Inhabited

/-- A function. Its first `params` locals are its integer parameters, initialized on entry. `name`
identifies it (the C++ mangled name); `display` is how a reader knows it. -/
structure Func where
  name : String
  display : String
  locals : List Ty
  params : Nat
  blocks : List Block
  deriving DecidableEq, Repr, Inhabited

/-- The type of a local; a local out of range reads as an integer, and the checker rejects it. -/
def Func.ty (f : Func) (x : Local) : Ty :=
  f.locals.getD x (.int ⟨64, true⟩)

end TbcCore
