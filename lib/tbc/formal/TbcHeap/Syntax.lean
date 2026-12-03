import TbcHeap.Memory

/-!
# tbc-heap syntax

A function is a list of locals and a control-flow graph of basic blocks, as in tbc-core, but a
local is a block of bytes, a place is a typed object at a pointer plus an offset, and a call runs
the callee's own code. A program is the functions it may call; `malloc`, `free`, `posix_memalign`,
`memcpy`, `memmove` and `memset` are externals whose semantics `Extern.run` gives. Calling anything
else is undefined. A constant global is a block the memory names by its symbol (`Mem.globals`),
whose bytes a `Global` of the lowered file gives.
-/

namespace TbcHeap

open TbcCore (IntTy BinOp)

abbrev Local := Nat
abbrev Label := Nat

/-- A local: a scalar, a block of its width holding one cell at offset 0, or an object of `size`
bytes, which code reaches through its address. -/
inductive LocalTy where
  | val (ty : MemTy)
  | obj (size : Nat)
  deriving DecidableEq, Repr, Inhabited

def LocalTy.size : LocalTy → Nat
  | .val ty => ty.width
  | .obj n => n

/-- An object. `var x` is scalar local `x`; `at r off ty` is the object of type `ty` at the pointer
local `r` holds plus `off` bytes: a field at its layout offset, a dereference, an element. -/
inductive Place where
  | var (x : Local)
  | «at» (r : Local) (off : Nat) (ty : MemTy)
  deriving DecidableEq, Repr, Inhabited

inductive Operand where
  | const (n : Int)
  | copy (p : Place)
  | null
  /-- The address of local `x`, through its root tag. -/
  | addr (x : Local)
  /-- The address of the global of this symbol, through its root tag. -/
  | global (name : String)
  deriving DecidableEq, Repr, Inhabited

/-- A bitwise operation. -/
inductive BitOp where
  | and
  | or
  | xor
  deriving DecidableEq, Repr, Inhabited

/-- A shift, as LLVM's `shl` and `lshr`: the bits moved toward the top, or toward the bottom with
zeros shifted in. -/
inductive ShiftOp where
  | shl
  | shr
  deriving DecidableEq, Repr, Inhabited

/-- A count of zero bits, as LLVM's `cttz` and `ctlz`: the trailing ones, or the leading ones. -/
inductive CountOp where
  | ctz
  | clz
  deriving DecidableEq, Repr, Inhabited

inductive Rvalue where
  | use (o : Operand)
  /-- tbc-core's operations on integers of `ty`. -/
  | binop (op : BinOp) (ty : IntTy) (a b : Operand)
  /-- The integer wrapped into `ty`, as tbc-core's `cast`: modulo `2 ^ bits`. A cast to `bool`,
  `(int 1 unsigned)`, is `n % 2`, not `n != 0`, so the lowering must emit `ne` against 0 for a
  conversion of an integer to `bool`, never this. -/
  | cast (ty : IntTy) (o : Operand)
  /-- `p + i * scale`, in bytes. -/
  | offset (p i : Operand) (scale : Nat)
  /-- A comparison of pointers: `eq`, `ne`, `lt` or `le`. -/
  | ptrcmp (op : BinOp) (a b : Operand)
  /-- `&`, `|` or `^` of two integers of `ty`: on the bits of their values modulo `2 ^ bits`, as
  LLVM's `and`, `or` and `xor` on `iN`, read back as a value of `ty`. -/
  | bitop (op : BitOp) (ty : IntTy) (a b : Operand)
  /-- `a` shifted by `b` bits, on its bits in `ty`, read back as a value of `ty`; undefined unless `b`
  is below the width, as C++ makes it and as LLVM gives poison. -/
  | shift (op : ShiftOp) (ty : IntTy) (a b : Operand)
  /-- The zero bits of `a`'s bits in `ty`, or `fallback` when they are all zero, as `__builtin_ctzg` and
  `__builtin_clzg` with a fallback compute them. -/
  | count (op : CountOp) (ty : IntTy) (a fallback : Operand)
  deriving DecidableEq, Repr, Inhabited

inductive Stmt where
  | assign (p : Place) (rv : Rvalue)
  /-- A pseudo-destructor: the scalar object ends, its bytes uninitialized. Construction is a store. -/
  | kill (p : Place)
  /-- The local's storage begins a lifetime, as MIR's `StorageLive`: in a fresh block, every byte
  uninitialized, whose root is active. A lifetime it was in ends first, so a pointer into it is dead. -/
  | live (x : Local)
  /-- The local's storage ends, as MIR's `StorageDead`: any access through a pointer into it is
  undefined from here on. -/
  | dead (x : Local)
  /-- A call of a function of the program or of an external; its result, if any, goes to `dest`.
  When it unwinds, control goes to the block's unwind label. -/
  | call (dest : Option Place) (callee : String) (args : List Operand)
  deriving DecidableEq, Repr, Inhabited

inductive Terminator where
  | goto (target : Label)
  | branch (cond : Operand) (yes no : Label)
  /-- A return, with a value or none. A reference is returned as a pointer; an aggregate through a
  hidden result pointer the caller passes. -/
  | ret (value : Option Operand)
  | unreachable
  /-- `__builtin_verbose_trap`, as `TELAR_CHECK` expands to: the program stops, defined. -/
  | trap (reason : String)
  /-- `throw` of an exception of type `exn`. -/
  | throw (exn : String)
  /-- The exception the landing pad caught goes on unwinding out of the function. -/
  | resume
  deriving DecidableEq, Repr, Inhabited

/-- A basic block. A call or `throw` in it that unwinds goes to `unwind` with the exception; with
none, the function unwinds. -/
structure Block where
  stmts : List Stmt
  term : Terminator
  unwind : Option Label := none
  deriving DecidableEq, Repr, Inhabited

/-- A function. Its first `params` locals are its parameters, scalars, alive and initialized on
entry; every other local is dead until a `live` of it, as a C++ variable is outside its scope. -/
structure Func where
  name : String
  display : String
  locals : List LocalTy
  params : Nat
  blocks : List Block
  deriving DecidableEq, Repr, Inhabited

/-- A constant global: its symbol, its size in bytes, and the integer cells its constant initializer
gives, as `(offset, type, value)`. -/
structure Global where
  name : String
  display : String
  size : Nat
  cells : List (Nat × MemTy × Int)
  deriving DecidableEq, Repr, Inhabited

/-- The functions a program may call, found by name. -/
structure Program where
  funcs : List Func

def Program.find (P : Program) (g : String) : Option Func := P.funcs.find? (·.name == g)

end TbcHeap
