import TbcCore

/-!
# tbc-verify

The verified checker and the interpreter of tbc-core.

`tbc-verify check FILE...` checks every function of each file and prints `accepted NAME`,
`rejected NAME` or `unsupported NAME REASON`; it fails when one is rejected.

`tbc-verify run FILE NAME ARG...` runs one function on integer arguments and prints `done N`,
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
          IO.println s!"accepted {f.name}"
        else
          IO.println s!"rejected {f.name}"
          rejected := true
      | .unsupported name reason => IO.println s!"unsupported {name} {reason}"
  pure (if rejected then 1 else 0)

def run (path name : String) (args : List String) : IO UInt32 := do
  let some f := (← load path).findSome? fun
      | .func f => if f.name == name then some f else none
      | .unsupported .. => none
    | throw (IO.userError s!"{path}: no function {name}")
  let args ← args.mapM fun a => match a.toInt? with
    | some n => pure n
    | none => throw (IO.userError s!"not an integer: {a}")
  let final := f.run 1000000 (f.start args)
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
