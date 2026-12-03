import TbcCore.Syntax

/-!
# The textual form of tbc-core

`tbc` writes the functions it lowers as S-expressions, one `func` each:

```
(func ID "NAME" (locals TY ...) (params N) (block (STMT ...) TERM) ...)
TY       := (int BITS signed) | (int BITS unsigned) | (ref shared) | (ref unique)
STMT     := (assign PLACE RVALUE) | (live X) | (dead X)
PLACE    := (var X) | (deref X)
OPERAND  := (const N) | (copy PLACE)
RVALUE   := (use OPERAND) | (binop OP INT OPERAND OPERAND) | (borrow KIND X) | (cast INT OPERAND)
          | (call ID INT ARG ...)
ARG      := OPERAND | (shared X) | (unique X)
OP       := add | sub | mul | div | rem | lt | le | eq | ne
TERM     := (goto L) | (branch OPERAND L L) | (ret OPERAND) | (unreachable)
```

ID is the function's mangled name, followed by `@` and its unit for `main` and a function of
internal linkage, and by `#N` for the Nth function of a unit whose name an earlier one took, so no
other function shares it; NAME is how a reader knows it. A
function `tbc` cannot lower is written `(unsupported ID "NAME" "reason")`.
-/

namespace TbcCore

inductive Sexp where
  | atom (text : String)
  | list (items : List Sexp)
  deriving Repr, Inhabited

namespace Sexp

/-- The tokens: parentheses, quoted strings (kept with their quotes) and atoms. -/
partial def tokens (input : String) : List String :=
  go input.toList [] ""
where
  flush (acc : List String) (cur : String) : List String :=
    if cur.isEmpty then acc else cur :: acc
  go : List Char → List String → String → List String
    | [], acc, cur => (flush acc cur).reverse
    | '(' :: rest, acc, cur => go rest ("(" :: flush acc cur) ""
    | ')' :: rest, acc, cur => go rest (")" :: flush acc cur) ""
    | ';' :: rest, acc, cur => go (rest.dropWhile (· != '\n')) (flush acc cur) ""
    | '"' :: rest, acc, cur =>
      let body := rest.takeWhile (· != '"')
      go (rest.drop (body.length + 1)) (("\"" ++ String.ofList body ++ "\"") :: flush acc cur) ""
    | c :: rest, acc, cur =>
      if c.isWhitespace then go rest (flush acc cur) "" else go rest acc (cur.push c)

partial def parseOne : List String → Except String (Sexp × List String)
  | [] => .error "unexpected end of input"
  | "(" :: rest => do
    let mut items := #[]
    let mut rest := rest
    repeat
      match rest with
      | ")" :: more =>
        return (.list items.toList, more)
      | [] => throw "unclosed list"
      | _ =>
        let (item, more) ← parseOne rest
        items := items.push item
        rest := more
    throw "unreachable"
  | ")" :: _ => .error "unexpected ')'"
  | t :: rest => .ok (.atom t, rest)

partial def parseAll (input : String) : Except String (List Sexp) := do
  let mut toks := tokens input
  let mut out := #[]
  while !toks.isEmpty do
    let (s, rest) ← parseOne toks
    out := out.push s
    toks := rest
  return out.toList

end Sexp

open Sexp

def nat : Sexp → Except String Nat
  | .atom t => match t.toNat? with
    | some n => .ok n
    | none => .error s!"expected a number, not {t}"
  | s => .error s!"expected a number, not {repr s}"

def int : Sexp → Except String Int
  | .atom t => match t.toInt? with
    | some n => .ok n
    | none => .error s!"expected an integer, not {t}"
  | s => .error s!"expected an integer, not {repr s}"

def kind : Sexp → Except String Kind
  | .atom "shared" => .ok .shared
  | .atom "unique" => .ok .unique
  | s => .error s!"expected a kind, not {repr s}"

def intTy : Sexp → Except String IntTy
  | .list [.atom "int", bits, .atom "signed"] => do pure ⟨← nat bits, true⟩
  | .list [.atom "int", bits, .atom "unsigned"] => do pure ⟨← nat bits, false⟩
  | s => .error s!"expected an integer type, not {repr s}"

def ty : Sexp → Except String Ty
  | .list [.atom "ref", k] => do pure (.ref (← kind k))
  | s => do pure (.int (← intTy s))

def place : Sexp → Except String Place
  | .list [.atom "var", x] => do pure (.var (← nat x))
  | .list [.atom "deref", x] => do pure (.deref (← nat x))
  | s => .error s!"expected a place, not {repr s}"

def operand : Sexp → Except String Operand
  | .list [.atom "const", n] => do pure (.const (← int n))
  | .list [.atom "copy", p] => do pure (.copy (← place p))
  | s => .error s!"expected an operand, not {repr s}"

def binOp : Sexp → Except String BinOp
  | .atom "add" => .ok .add
  | .atom "sub" => .ok .sub
  | .atom "mul" => .ok .mul
  | .atom "div" => .ok .div
  | .atom "rem" => .ok .rem
  | .atom "bitand" => .ok .bitand
  | .atom "bitor" => .ok .bitor
  | .atom "bitxor" => .ok .bitxor
  | .atom "shl" => .ok .shl
  | .atom "shr" => .ok .shr
  | .atom "lt" => .ok .lt
  | .atom "le" => .ok .le
  | .atom "eq" => .ok .eq
  | .atom "ne" => .ok .ne
  | .atom "fadd" => .ok .fadd
  | .atom "fsub" => .ok .fsub
  | .atom "fmul" => .ok .fmul
  | .atom "fdiv" => .ok .fdiv
  | .atom "flt" => .ok .flt
  | .atom "fle" => .ok .fle
  | .atom "feq" => .ok .feq
  | .atom "fne" => .ok .fne
  | .atom "sitof" => .ok .sitof
  | .atom "uitof" => .ok .uitof
  | .atom "ftosi" => .ok .ftosi
  | .atom "ftoui" => .ok .ftoui
  | s => .error s!"expected an operation, not {repr s}"

def callArg : Sexp → Except String CallArg
  | .list [.atom "shared", x] => do pure (.shared (← nat x))
  | .list [.atom "unique", x] => do pure (.unique (← nat x))
  | s => do pure (.value (← operand s))

def rvalue : Sexp → Except String Rvalue
  | .list [.atom "use", o] => do pure (.use (← operand o))
  | .list [.atom "binop", op, t, a, b] => do pure (.binop (← binOp op) (← intTy t) (← operand a) (← operand b))
  | .list [.atom "borrow", k, x] => do pure (.borrow (← kind k) (← nat x))
  | .list [.atom "cast", t, o] => do pure (.cast (← intTy t) (← operand o))
  | .list (.atom "call" :: .atom g :: t :: args) => do pure (.call g (← intTy t) (← args.mapM callArg))
  | s => .error s!"expected an rvalue, not {repr s}"

def stmt : Sexp → Except String Stmt
  | .list [.atom "assign", p, rv] => do pure (.assign (← place p) (← rvalue rv))
  | .list [.atom "live", x] => do pure (.live (← nat x))
  | .list [.atom "dead", x] => do pure (.dead (← nat x))
  | s => .error s!"expected a statement, not {repr s}"

def terminator : Sexp → Except String Terminator
  | .list [.atom "goto", l] => do pure (.goto (← nat l))
  | .list [.atom "branch", c, yes, no] => do pure (.branch (← operand c) (← nat yes) (← nat no))
  | .list [.atom "ret", o] => do pure (.ret (← operand o))
  | .list [.atom "unreachable"] => .ok .unreachable
  | s => .error s!"expected a terminator, not {repr s}"

def block : Sexp → Except String Block
  | .list [.atom "block", .list ss, t] => do pure { stmts := ← ss.mapM stmt, term := ← terminator t }
  | s => .error s!"expected a block, not {repr s}"

/-- One item of a file: a function (with optional approximation reasons), a deliberately skipped
definition (template instantiation or implicit), or one `tbc` could not lower and why. -/
inductive Item where
  | func (f : Func) (approx : List String := [])
  | skipped (name display reason : String)
  | unsupported (name display reason : String)

/-- The text of a quoted atom. -/
def quoted : Sexp → Except String String
  | .atom t =>
    if t.startsWith "\"" && t.endsWith "\"" && t.length ≥ 2 then .ok ((t.drop 1).dropRight 1).toString
    else .error s!"expected a quoted string, not {t}"
  | s => .error s!"expected a quoted string, not {repr s}"

def item : Sexp → Except String Item
  | .list (.atom "func" :: .atom name :: display :: .list (.atom "approx" :: reasons) :: .list (.atom "locals" :: ts) :: .list [.atom "params", n] :: bs) => do
    pure (.func { name, display := ← quoted display, locals := ← ts.mapM ty, params := ← nat n, blocks := ← bs.mapM block } (← reasons.mapM quoted))
  | .list (.atom "func" :: .atom name :: display :: .list (.atom "locals" :: ts) :: .list [.atom "params", n] :: bs) => do
    pure (.func { name, display := ← quoted display, locals := ← ts.mapM ty, params := ← nat n, blocks := ← bs.mapM block } [])
  | .list [.atom "skipped", .atom name, display, reason] => do
    pure (.skipped name (← quoted display) (← quoted reason))
  | .list [.atom "unsupported", .atom name, display, reason] => do
    pure (.unsupported name (← quoted display) (← quoted reason))
  | s => .error s!"expected a function, not {repr s}"

def parseItems (input : String) : Except String (List Item) := do
  (← Sexp.parseAll input).mapM item

end TbcCore
