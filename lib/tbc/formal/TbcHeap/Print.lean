import TbcHeap.Text

/-!
# tbc-heap as Lean source

`tbc-verify print-lean FILE` prints the functions of a file of tbc-heap as Lean definitions, which
the proofs are stated about (`TbcHeap/Lowered/`). The printed file is generated, not trusted:
`tbc-verify match FILE` checks that what the reader makes of FILE is equal to the definitions, so a
proof is about the terms the lowering of the current code gives.

Each function becomes `def NAMEFn : Func`, NAME the last component of its C++ name without template
arguments, every character that is not a letter, a digit or `_` spelled `_`, and a number after it
when another function took the name; `items` lists every item of the file in order, those that could
not be lowered too, and `program` the functions.
-/

namespace TbcHeap.Print

open TbcCore (IntTy BinOp)

def intTy (t : IntTy) : String := s!"⟨{t.bits}, {t.signed}⟩"

def memTy : MemTy → String
  | .ptr => ".ptr"
  | .int t => s!"(.int {intTy t})"

def localTy : LocalTy → String
  | .val t => s!".val {memTy t}"
  | .obj n => s!".obj {n}"

def int (n : Int) : String := if n < 0 then s!"({n})" else s!"{n}"

def place : Place → String
  | .var x => s!"(.var {x})"
  | .«at» r off t => s!"(.«at» {r} {off} {memTy t})"

def operand : Operand → String
  | .const n => s!"(.const {int n})"
  | .copy p => s!"(.copy {place p})"
  | .null => ".null"
  | .addr x => s!"(.addr {x})"
  | .global g => s!"(.global {g.quote})"

def binOp : BinOp → String
  | .add => ".add"
  | .sub => ".sub"
  | .mul => ".mul"
  | .div => ".div"
  | .rem => ".rem"
  | .bitand => ".bitand"
  | .bitor => ".bitor"
  | .bitxor => ".bitxor"
  | .shl => ".shl"
  | .shr => ".shr"
  | .lt => ".lt"
  | .le => ".le"
  | .eq => ".eq"
  | .ne => ".ne"
  | .fadd => ".fadd"
  | .fsub => ".fsub"
  | .fmul => ".fmul"
  | .fdiv => ".fdiv"
  | .flt => ".flt"
  | .fle => ".fle"
  | .feq => ".feq"
  | .fne => ".fne"
  | .sitof => ".sitof"
  | .uitof => ".uitof"
  | .ftosi => ".ftosi"
  | .ftoui => ".ftoui"

def bitOp : BitOp → String
  | .and => ".and"
  | .or => ".or"
  | .xor => ".xor"

def shiftOp : ShiftOp → String
  | .shl => ".shl"
  | .shr => ".shr"

def countOp : CountOp → String
  | .ctz => ".ctz"
  | .clz => ".clz"

def rvalue : Rvalue → String
  | .use o => s!"(.use {operand o})"
  | .binop op t a b => s!"(.binop {binOp op} {intTy t} {operand a} {operand b})"
  | .cast t o => s!"(.cast {intTy t} {operand o})"
  | .offset p i scale => s!"(.offset {operand p} {operand i} {scale})"
  | .ptrcmp op a b => s!"(.ptrcmp {binOp op} {operand a} {operand b})"
  | .bitop op t a b => s!"(.bitop {bitOp op} {intTy t} {operand a} {operand b})"
  | .shift op t a b => s!"(.shift {shiftOp op} {intTy t} {operand a} {operand b})"
  | .count op t a f => s!"(.count {countOp op} {intTy t} {operand a} {operand f})"

def list (items : List String) : String := "[" ++ ", ".intercalate items ++ "]"

def stmt : Stmt → String
  | .assign p rv => s!".assign {place p} {rvalue rv}"
  | .kill p => s!".kill {place p}"
  | .live x => s!".live {x}"
  | .dead x => s!".dead {x}"
  | .call none g args => s!".call none {g.quote} {list (args.map operand)}"
  | .call (some p) g args => s!".call (some {place p}) {g.quote} {list (args.map operand)}"

def terminator : Terminator → String
  | .goto l => s!".goto {l}"
  | .branch c yes no => s!".branch {operand c} {yes} {no}"
  | .ret none => ".ret none"
  | .ret (some o) => s!".ret (some {operand o})"
  | .unreachable => ".unreachable"
  | .trap r => s!".trap {r.quote}"
  | .throw e => s!".throw {e.quote}"
  | .resume => ".resume"

def block (b : Block) : String :=
  let unwind := match b.unwind with
    | none => "none"
    | some l => s!"some {l}"
  s!"\{ stmts := {list (b.stmts.map stmt)}, term := {terminator b.term}, unwind := {unwind} }"

/-- The text between the last `::` and the template arguments of a C++ name, in characters Lean
takes in an identifier. -/
def baseName (display : String) : String :=
  let qualified := (display.splitOn "(").headD display
  let (bare, _) := qualified.toList.foldl (init := ("", 0)) fun (acc, depth) c =>
    if c == '<' then (acc, depth + 1)
    else if c == '>' then (acc, depth - 1)
    else if depth == 0 then (acc.push c, depth) else (acc, depth)
  let last := (bare.splitOn "::").getLastD bare
  String.ofList (last.toList.map fun c => if c.isAlphanum || c == '_' then c else '_')

/-- The name of each item, by its C++ name, in order: its base name and `suffix`, numbered when
another took it, as two instances of one template have one base name. -/
def names (suffix : String) (displays : List String) : List String :=
  let (out, _) := displays.foldl (init := (#[], ([] : List String))) fun (out, taken) display =>
    let base := baseName display ++ suffix
    let count := (taken.filter (· == base)).length
    (out.push (if count == 0 then base else s!"{base}_{count + 1}"), base :: taken)
  out.toList

#guard names "Global" ["table<1>", "table<2>"] = ["tableGlobal", "tableGlobal_2"]

def func (name : String) (f : Func) : String :=
  let blocks := ",\n        ".intercalate (f.blocks.map block)
  s!"/-- `{f.display}` -/\ndef {name} : Func :=\n  \{ name := {f.name.quote}\n    display := {f.display.quote}\n    locals := {list (f.locals.map localTy)}\n    params := {f.params}\n    blocks :=\n      [ {blocks} ] }\n"

def cell (c : Nat × MemTy × Int) : String := s!"({c.1}, {memTy c.2.1}, {int c.2.2})"

/-- A global as `def NAMEGlobal : Global`, NAME as a function's, numbered as a function's is. -/
def global (name : String) (g : Global) : String :=
  s!"/-- `{g.display}` -/\ndef {name} : Global :=\n  \{ name := {g.name.quote}\n    display := {g.display.quote}\n    size := {g.size}\n    cells := {list (g.cells.map cell)} }\n"

/-- The Lean file for the items of a file of tbc-heap, in namespace `space`. -/
def file (space : String) (items : List Item) : String :=
  let fs := funcs items
  let gs := items.filterMap fun
    | .global g => some g
    | _ => none
  let ns := names "Fn" (fs.map (·.display))
  let named := fs.zip ns
  let nameOf (f : Func) : String := ((named.find? (·.1 == f)).map (·.2)).getD "?"
  let gnamed := gs.zip (names "Global" (gs.map (·.display)))
  let gnameOf (g : Global) : String := ((gnamed.find? (·.1 == g)).map (·.2)).getD "?"
  let defs := "\n".intercalate (named.map fun (f, n) => func n f) ++
    String.join (gnamed.map fun (g, n) => "\n" ++ global n g)
  let entries := items.map fun
    | .func f => s!".func {nameOf f}"
    | .unsupported name display reason => s!".unsupported {name.quote} {display.quote} {reason.quote}"
    | .global g => s!".global {gnameOf g}"
  "import TbcHeap.Text\n\n" ++
  "/-!\n# Generated by `tbc-verify print-lean`: do not edit\n\n" ++
  "The tbc-heap terms `tbc-lint --emit-heap` lowers a unit's instantiations to, with the functions\n" ++
  "of other units they call (`mergeItems`), with the build's flags (cmake/scripts/heap.cmake). Not\n" ++
  "trusted: the theorems are about these terms, and the test `tbc.heap` fails when the lowering of the\n" ++
  "current code is not equal to them (`tbc-verify match`).\n-/\n\n" ++
  s!"namespace {space}\n\nopen TbcHeap\n\n" ++ defs ++
  s!"\n/-- Every item of the file, in order. -/\ndef items : List Item :=\n  [ {",\n    ".intercalate entries} ]\n" ++
  "\n/-- The functions of the file, which may call one another: those of `items`, which `tbc-verify match`\nchecks. -/\ndef program : Program := ⟨funcs items⟩\n" ++
  (if gs.isEmpty then "" else
    s!"\n/-- The constant globals the functions take the address of. -/\ndef globals : List Global := {list (gnamed.map (·.2))}\n") ++
  s!"\nend {space}\n"

end TbcHeap.Print
