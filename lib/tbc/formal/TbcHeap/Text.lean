import TbcCore.Text
import TbcHeap.Syntax

/-!
# The textual form of tbc-heap

A superset of tbc-core's S-expressions, read with tbc-core's reader, one `heapfunc` per function:

```
(heapfunc ID "NAME" (locals TY ...) (params N) BLOCK ...)
(heapglobal ID "NAME" SIZE (cells (OFF SCALAR N) ...))
TY       := SCALAR | (obj BYTES)
SCALAR   := (int BITS signed) | (int BITS unsigned) | (ptr)
BLOCK    := (block (STMT ...) TERM) | (block (STMT ...) TERM (unwind L))
STMT     := (assign PLACE RVALUE) | (kill PLACE) | (live X) | (dead X) | (call DEST ID OPERAND ...)
DEST     := _ | PLACE
PLACE    := (var X) | (at X OFF SCALAR)
OPERAND  := (const N) | (copy PLACE) | (null) | (addr X) | (global ID)
RVALUE   := (use OPERAND) | (binop OP INT OPERAND OPERAND) | (cast INT OPERAND)
          | (offset OPERAND OPERAND SCALE) | (ptrcmp OP OPERAND OPERAND)
          | (bitop BITOP INT OPERAND OPERAND) | (shift SHIFT INT OPERAND OPERAND)
          | (count COUNT INT OPERAND OPERAND)
OP       := add | sub | mul | div | rem | lt | le | eq | ne
BITOP    := and | or | xor
SHIFT    := shl | shr
COUNT    := ctz | clz
TERM     := (goto L) | (branch OPERAND L L) | (ret OPERAND) | (ret) | (unreachable)
          | (trap "REASON") | (throw "TYPE") | (resume)
```

`(at X OFF SCALAR)` is the object of type SCALAR at the pointer local X holds plus OFF bytes. ID
is the callee's identifier as in tbc-core; `malloc`, `free`, `posix_memalign`, `memcpy`, `memmove`
and `memset` name the externals. A `heapglobal` is a constant global, `(global ID)` its address. A
function or global that cannot be lowered is written `(unsupported ID "NAME" "reason")`.
-/

namespace TbcHeap

open TbcCore (Sexp nat int intTy binOp quoted)

def memTy : Sexp → Except String MemTy
  | .list [.atom "ptr"] => .ok .ptr
  | s => do pure (.int (← intTy s))

def localTy : Sexp → Except String LocalTy
  | .list [.atom "obj", n] => do pure (.obj (← nat n))
  | s => do pure (.val (← memTy s))

def place : Sexp → Except String Place
  | .list [.atom "var", x] => do pure (.var (← nat x))
  | .list [.atom "at", x, off, t] => do pure (.«at» (← nat x) (← nat off) (← memTy t))
  | s => .error s!"expected a place, not {repr s}"

def operand : Sexp → Except String Operand
  | .list [.atom "const", n] => do pure (.const (← int n))
  | .list [.atom "copy", p] => do pure (.copy (← place p))
  | .list [.atom "null"] => .ok .null
  | .list [.atom "addr", x] => do pure (.addr (← nat x))
  | .list [.atom "global", .atom g] => .ok (.global g)
  | s => .error s!"expected an operand, not {repr s}"

def bitOp : Sexp → Except String BitOp
  | .atom "and" => .ok .and
  | .atom "or" => .ok .or
  | .atom "xor" => .ok .xor
  | s => .error s!"expected a bitwise operation, not {repr s}"

def shiftOp : Sexp → Except String ShiftOp
  | .atom "shl" => .ok .shl
  | .atom "shr" => .ok .shr
  | s => .error s!"expected a shift, not {repr s}"

def countOp : Sexp → Except String CountOp
  | .atom "ctz" => .ok .ctz
  | .atom "clz" => .ok .clz
  | s => .error s!"expected a count, not {repr s}"

def rvalue : Sexp → Except String Rvalue
  | .list [.atom "use", o] => do pure (.use (← operand o))
  | .list [.atom "binop", op, t, a, b] =>
    do pure (.binop (← binOp op) (← intTy t) (← operand a) (← operand b))
  | .list [.atom "cast", t, o] => do pure (.cast (← intTy t) (← operand o))
  | .list [.atom "offset", p, i, scale] => do pure (.offset (← operand p) (← operand i) (← nat scale))
  | .list [.atom "ptrcmp", op, a, b] => do pure (.ptrcmp (← binOp op) (← operand a) (← operand b))
  | .list [.atom "bitop", op, t, a, b] =>
    do pure (.bitop (← bitOp op) (← intTy t) (← operand a) (← operand b))
  | .list [.atom "shift", op, t, a, b] =>
    do pure (.shift (← shiftOp op) (← intTy t) (← operand a) (← operand b))
  | .list [.atom "count", op, t, a, f] =>
    do pure (.count (← countOp op) (← intTy t) (← operand a) (← operand f))
  | s => .error s!"expected an rvalue, not {repr s}"

def dest : Sexp → Except String (Option Place)
  | .atom "_" => .ok none
  | s => do pure (some (← place s))

def stmt : Sexp → Except String Stmt
  | .list [.atom "assign", p, rv] => do pure (.assign (← place p) (← rvalue rv))
  | .list [.atom "kill", p] => do pure (.kill (← place p))
  | .list [.atom "live", x] => do pure (.live (← nat x))
  | .list [.atom "dead", x] => do pure (.dead (← nat x))
  | .list (.atom "call" :: d :: .atom g :: args) => do pure (.call (← dest d) g (← args.mapM operand))
  | s => .error s!"expected a statement, not {repr s}"

def terminator : Sexp → Except String Terminator
  | .list [.atom "goto", l] => do pure (.goto (← nat l))
  | .list [.atom "branch", c, yes, no] => do pure (.branch (← operand c) (← nat yes) (← nat no))
  | .list [.atom "ret", o] => do pure (.ret (some (← operand o)))
  | .list [.atom "ret"] => .ok (.ret none)
  | .list [.atom "unreachable"] => .ok .unreachable
  | .list [.atom "trap", r] => do pure (.trap (← quoted r))
  | .list [.atom "throw", e] => do pure (.throw (← quoted e))
  | .list [.atom "resume"] => .ok .resume
  | s => .error s!"expected a terminator, not {repr s}"

def block : Sexp → Except String Block
  | .list [.atom "block", .list ss, t] => do
    pure { stmts := ← ss.mapM stmt, term := ← terminator t }
  | .list [.atom "block", .list ss, t, .list [.atom "unwind", l]] => do
    pure { stmts := ← ss.mapM stmt, term := ← terminator t, unwind := some (← nat l) }
  | s => .error s!"expected a block, not {repr s}"

/-- One item of a file: a function, a constant global, or one that could not be lowered and why. -/
inductive Item where
  | func (f : Func)
  | unsupported (name display reason : String)
  | global (g : Global)
  deriving DecidableEq, Repr

def cell : Sexp → Except String (Nat × MemTy × Int)
  | .list [off, t, n] => do pure (← nat off, ← memTy t, ← int n)
  | s => .error s!"expected a cell, not {repr s}"

def item : Sexp → Except String Item
  | .list (.atom "heapfunc" :: .atom name :: display :: .list (.atom "locals" :: ts) ::
      .list [.atom "params", n] :: bs) => do
    pure (.func { name, display := ← quoted display, locals := ← ts.mapM localTy, params := ← nat n,
                  blocks := ← bs.mapM block })
  | .list [.atom "unsupported", .atom name, display, reason] => do
    pure (.unsupported name (← quoted display) (← quoted reason))
  | .list [.atom "heapglobal", .atom name, display, size, .list (.atom "cells" :: cs)] => do
    pure (.global { name, display := ← quoted display, size := ← nat size, cells := ← cs.mapM cell })
  | s => .error s!"expected a function, not {repr s}"

def parseItems (input : String) : Except String (List Item) := do
  (← Sexp.parseAll input).mapM item

def Item.name : Item → String
  | .func f => f.name
  | .unsupported name .. => name
  | .global g => g.name

/-- The functions among the items, in order. -/
def funcs (items : List Item) : List Func :=
  items.filterMap fun
    | .func f => some f
    | _ => none

/-- The functions a function calls, by name. -/
def Func.callees (f : Func) : List String :=
  f.blocks.flatMap fun b => b.stmts.filterMap fun
    | .call _ g _ => some g
    | _ => none

/-- The reason a unit gives a function it calls but does not define. -/
def noBody : String := "a function whose body the unit does not have"

/-- A name two units define differently, as two definitions of one inline function compiled with
other flags, or a global of other bytes, or the first such: then which definition the program uses
depends on the unit, and no program is made. -/
def conflict (units : List (List Item)) : Option String :=
  let defined := units.flatten.filter fun
    | .unsupported .. => false
    | _ => true
  defined.findSome? fun i => if defined.any (fun j => j.name == i.name && j != i) then some i.name else none

/-- `h` returning `n`, as two units may compile one inline function differently. -/
private def returning (n : Int) : Item :=
  .func { name := "h", display := "h()", locals := [], params := 0, blocks := [{ stmts := [], term := .ret (some (.const n)) }] }

#guard conflict [[returning 1], [returning 2]] = some "h"
#guard conflict [[returning 1], [returning 1, .unsupported "h" "h()" noBody]] = none

/-- A global `g` of one cell holding `n`. -/
private def holding (n : Int) : Item :=
  .global { name := "g", display := "g", size := 1, cells := [(0, .int ⟨8, false⟩, n)] }

#guard conflict [[holding 1], [holding 2]] = some "g"
#guard conflict [[holding 1], [holding 1]] = none

/-- The program of several units, which `conflict` finds none in: the first unit's items, a function another unit defines in place of
the first's `noBody` item for it, and then, transitively, what the functions so far call that only
another unit has, a definition before a `noBody` item. The other units' other items are left out, as
what they hold beyond the calls may differ with the build's configuration. -/
def mergeItems (units : List (List Item)) : List Item :=
  match units with
  | [] => []
  | first :: rest =>
    let others := rest.flatten
    let defined (g : String) : Option Item :=
      match others.find? (fun i => match i with | .func f => f.name == g | _ => false) with
      | some i => some i
      | none => others.find? (·.name == g)
    let start := first.map fun i => match i with
      | .unsupported name _ reason => if reason == noBody then (defined name).getD i else i
      | i => i
    -- Each round adds at least one item or stops, and there are at most `others.length` to add.
    let grow := fun (items : List Item) =>
      let called := items.flatMap fun i => match i with
        | .func f => f.callees
        | _ => []
      called.foldl (init := items) fun acc g =>
        if acc.any (·.name == g) then acc
        else match defined g with
          | some i => acc ++ [i]
          | none => acc
    (List.range (others.length + 1)).foldl (init := start) fun acc _ => grow acc

end TbcHeap
