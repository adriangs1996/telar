import TbcCore

/-!
# tbc-verify

The verified checker and the interpreter of tbc-core.

`tbc-verify check FILE...` checks every function of each file and prints `accepted ID NAME`,
`rejected ID NAME` or `unsupported ID NAME: REASON`; it fails when one is rejected.

`tbc-verify run FILE ID ARG...` runs one function, named by its ID, on integer arguments and prints `done N`,
`trap`, `ub` or `fuel`, when it runs a million steps without finishing.
-/

open TbcCore

def load (path : String) : IO (List Item) := do
  match parseItems (← IO.FS.readFile path) with
  | .ok items => pure items
  | .error e => throw (IO.userError s!"{path}: {e}")

def check (paths : List String) : IO UInt32 := do
  let mut rejected := false
  for path in paths do
    for item in ← load path do
      match item with
      | .func f =>
        if f.check then
          IO.println s!"accepted {f.name} {f.display}"
        else
          IO.println s!"rejected {f.name} {f.display}"
          rejected := true
      | .unsupported name display reason => IO.println s!"unsupported {name} {display}: {reason}"
  pure (if rejected then 1 else 0)

/-- Calls as the functions of the file run them, `depth` calls deep; a function the file does not
have traps, and a `&mut` argument is left 0. -/
def callsOf (fs : List Func) : Nat → Calls
  | 0 => ⟨fun _ _ _ => none, fun _ _ _ => 0⟩
  | depth + 1 =>
    ⟨fun _ g ns =>
      match fs.find? (·.name == g) with
      | some callee =>
        match (callee.run 1000000 (callee.start ns (callsOf fs depth))).status with
        | .done n => some n
        | _ => none
      | none => none,
     fun _ _ _ => 0⟩

def run (path name : String) (args : List String) : IO UInt32 := do
  let fs := (← load path).filterMap fun
    | .func f => some f
    | .unsupported .. => none
  let some f := fs.find? (·.name == name)
    | throw (IO.userError s!"{path}: no function {name}")
  let args ← args.mapM fun a => match a.toInt? with
    | some n => pure n
    | none => throw (IO.userError s!"not an integer: {a}")
  if args.length != f.params then
    throw (IO.userError s!"{f.display} takes {f.params} arguments, not {args.length}")
  let final := f.run 1000000 (f.start args (callsOf fs 16))
  match final.status with
  | .done n => IO.println s!"done {n}"
  | .trap => IO.println "trap"
  | .ub => IO.println "ub"
  | .running .. => IO.println "fuel"
  pure 0

def main : List String → IO UInt32
  | "check" :: paths => check paths
  | ["run", path, name] => run path name []
  | "run" :: path :: name :: args => run path name args
  | _ => do
    IO.eprintln "usage: tbc-verify check FILE... | tbc-verify run FILE NAME ARG..."
    pure 2
