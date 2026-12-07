import TbcCore
import TbcHeap.Print
import TbcHeap.Semantics
import TbcHeap.Lowered.DsInt
import TbcHeap.Lowered.MapInt
import Std.Data.HashMap

/-!
# tbc-verify

The verified checker and the interpreter of tbc-core.

`tbc-verify check FILE...` checks every function of each file and prints `accepted ID NAME`,
`rejected ID NAME` or `unsupported ID NAME: REASON`; it fails when any function is rejected or
unsupported.

`tbc-verify frame FILE...` prints, as `tbc` wrote it, every function the checker accepts whose body
makes no call and ends no parameter's storage, and whose ID is its mangled name alone and given no
other text by any item: the functions `Func.frame` gives LLVM's `memory(argmem: readwrite)` and
`Func.frame_nofree` its `nofree`, which the build's pass attaches to a definition whose lowering is
still this text (`lib/tbc/linter/frame_attributes.cpp`).

`tbc-verify print-lean [--program NAME] FILE...` prints the program of files of tbc-heap, one per
unit, as the Lean definitions of `TbcHeap/Lowered/NAME.lean`, `DsInt` unless NAME says `MapInt`
(`TbcHeap/Print.lean`): the first file's items, with what the others define that they call
(`TbcHeap.mergeItems`), and fails when two files give one function different bodies, or one global
different bytes (`TbcHeap.conflict`). `tbc-verify match [--program NAME] FILE...` checks that the program the reader
makes of the files is equal to those definitions, and fails otherwise: the proofs of `TbcHeap` are
about them, so a lowering they do not cover fails the build.

`tbc-verify run FILE ID ARG...` runs one function, named by its ID, on integer arguments and prints `done N`,
`trap`, `ub` or `fuel`, when it runs a million steps without finishing.
-/

open TbcCore

def load (path : String) : IO (List Item) := do
  match parseItems (← IO.FS.readFile path) with
  | .ok items => pure items
  | .error e => throw (IO.userError s!"{path}: {e}")

def isBannedStdContainer (callee : String) : Bool :=
  callee.startsWith "__tbc_std_container_" ||
  ["_ZNSt3__16vector", "_ZNKSt3__16vector",
   "_ZNSt3__112basic_stringI", "_ZNKSt3__112basic_stringI",
   "_ZNSt3__113unordered_map", "_ZNKSt3__113unordered_map",
   "_ZNSt3__113unordered_set", "_ZNKSt3__113unordered_set",
   "_ZNSt3__13map", "_ZNKSt3__13map",
   "_ZNSt3__13set", "_ZNKSt3__13set",
   "_ZNSt3__14list", "_ZNKSt3__14list",
   "_ZNSt3__15deque", "_ZNKSt3__15deque"].any (fun p => callee.startsWith p)

def isSyntheticCallee (callee : String) : Bool :=
  !callee.startsWith "__tbc_std_container_" &&
  (callee.startsWith "__tbc_" || callee.startsWith "__dtor_" || callee.startsWith "__cxa_")

def syntheticCallees (f : Func) : List String :=
  f.blocks.foldl (init := []) fun acc blk =>
    blk.stmts.foldl (init := acc) fun acc st =>
      match st with
      | .assign _ (.call callee _ _) =>
        if isSyntheticCallee callee && !acc.contains callee then acc ++ [callee] else acc
      | _ => acc

def hasSyntheticCall (f : Func) : Bool :=
  !(syntheticCallees f).isEmpty

inductive Verdict where
  | accepted
  | approximate (reasons : List String)
  | rejected
  deriving DecidableEq, Repr, Inhabited

def approximationReasons (f : Func) (approx : List String) : List String :=
  (approx ++ syntheticCallees f).eraseDups

/-- Single verdict implementation shared by `check`, `calls`, and `frame`. -/
def verdict (f : Func) (approx : List String) : Verdict :=
  if !f.check then
    .rejected
  else
    let reasons := approximationReasons f approx
    if reasons.isEmpty then .accepted else .approximate reasons

def isApproximate (f : Func) (approx : List String) : Bool :=
  match verdict f approx with
  | .approximate _ => true
  | _ => false

def check (paths : List String) : IO UInt32 := do
  let mut rejected := false
  for path in paths do
    for item in ← load path do
      match item with
      | .func f approx =>
        match verdict f approx with
        | .accepted =>
          IO.println s!"accepted {f.name} {f.display}"
        | .approximate reasons =>
          IO.println s!"approximate {f.name} {f.display}: {", ".intercalate reasons}"
        | .rejected =>
          IO.println s!"rejected {f.name} {f.display}"
          rejected := true
      | .skipped .. => pure ()
      | .unsupported name display reason =>
        IO.println s!"unsupported {name} {display}: {reason}"
        rejected := true
  pure (if rejected then 1 else 0)

/-- One row per emitted item, in source-map order. Lossy rejections are not parity evidence. -/
def coverage (path : String) : IO UInt32 := do
  for item in ← load path do
    match item with
    | .func f approx =>
      match verdict f approx with
      | .accepted => IO.println s!"accepted\t{f.name}\t{f.display}"
      | .approximate reasons => IO.println s!"approximate\t{f.name}\t{String.intercalate ", " reasons}"
      | .rejected =>
        let reasons := approximationReasons f approx
        if reasons.isEmpty then
          IO.println s!"rejected\t{f.name}\t{f.display}"
        else
          IO.println s!"approximate-rejected\t{f.name}\t{String.intercalate ", " reasons}"
    | .skipped name _ reason => IO.println s!"skipped\t{name}\t{reason}"
    | .unsupported name _ reason => IO.println s!"unsupported\t{name}\t{reason}"
  pure 0

/-- The items of a file with the text `tbc` wrote of each: an item begins on a line that begins with
`(`, and its other lines are indented. -/
def chunks (text : String) : List String :=
  let close (acc : Array String) (cur : String) := if cur.isEmpty then acc else acc.push cur
  let (acc, cur) := (text.splitOn "\n").foldl (init := (#[], "")) fun (acc, cur) line =>
    if line.startsWith "(" then (close acc cur, line)
    else if line.isEmpty then (acc, cur)
    else (acc, cur ++ "\n" ++ line)
  (close acc cur).toList

/-- The call-free functions the checker accepts that end no parameter's storage, each once, in the
order the files give them. An ID that names a unit or a closure's number is left out: the pass finds
a function by its symbol alone. So is an ID that any two items give different texts, whatever their
verdicts: two programs of one tree may each define a function of that name, and the pass, which
cannot tell them apart, would vouch for one with the other's text. -/
def frame (paths : List String) : IO UInt32 := do
  let mut texts : Std.HashMap String String := {}
  let mut order : Array String := #[]
  let mut ambiguous : Std.HashMap String Unit := {}
  for path in paths do
    for text in chunks (← IO.FS.readFile path) do
      let (name, framed) ← match parseItems text with
        | .ok [.func f approx] =>
          pure (f.name, verdict f approx == .accepted && f.callFree && f.keepsParams && !f.name.contains '@' && !f.name.contains '#')
        | .ok [.skipped name ..] => pure (name, false)
        | .ok [.unsupported name ..] => pure (name, false)
        | .ok _ => throw (IO.userError s!"{path}: an item that is not one function: {text.take 80}")
        | .error e => throw (IO.userError s!"{path}: {e}")
      match texts[name]? with
      | some known => if known != text then ambiguous := ambiguous.insert name ()
      | none =>
        texts := texts.insert name text
        if framed then order := order.push name
  for name in order do
    if !ambiguous.contains name then
      if let some text := texts[name]? then IO.println text
  pure 0

/-- Outcome of running a function in `tbc-verify run`, keeping missing callees, fuel/depth limits,
and dynamically executed abstracted `&mut` calls distinct from native traps and UB. -/
inductive RunOutcome where
  | done (value : Int)
  | trap
  | ub
  | fuel
  | missingCallee (name : String)
  | nonComparable
  deriving DecidableEq, Repr, Inhabited

def hasUniqueArg (args : List CallArg) : Bool :=
  args.any fun
    | .unique _ => true
    | _ => false

/-- Check that a call passes the callee's exact parameter count and matching integer representations
for each argument. `target unique r` names the local reference `r` points to, or `none` when it
cannot be resolved or, for `unique`, must not be accepted. -/
def callArgsMatch (caller callee : Func) (target : Bool → Local → Option Local) (callArgs : List CallArg) : Bool :=
  if callArgs.length != callee.params then
    false
  else
    let sameInt (paramTy : IntTy) : Option Local → Bool
      | some x =>
        match caller.locals[x]? with
        | some (.int argTy) => argTy == paramTy
        | _ => false
      | none => false
    let rec go (idx : Nat) : List CallArg → Bool
      | [] => true
      | arg :: rest =>
        let ok :=
          match callee.locals[idx]? with
          | some (.int paramTy) =>
            match arg with
            | .value (.const n) => paramTy.bits > 0 || n == 0
            | .value (.copy (.var x)) => sameInt paramTy (some x)
            | .value (.copy (.deref r)) | .shared r => sameInt paramTy (target false r)
            | .unique r => sameInt paramTy (target true r)
          | _ => false
        ok && go (idx + 1) rest
    go 0 callArgs

/-- Runtime check for a nested call, so signature mismatches fail closed as `non-comparable`;
dynamically executed `&mut` arguments are never comparable. -/
def callArgsCompatible (caller callee : Func) (mem : Mem) (callArgs : List CallArg) : Bool :=
  callArgsMatch caller callee (fun unique r =>
    if unique then none
    else match (mem.allocs r).cell with
      | some (.ptr blk _) => some blk
      | _ => none) callArgs

/-- Step a function up to `steps` steps and `depth` nested calls. Call statements are intercepted so
missing callees, call-depth exhaustion, signature mismatches, callee UB, and dynamically executed
`&mut` calls are never collapsed into a native `trap`. -/
partial def evalFunc (fs : List Func) (depth : Nat) (f : Func) (args : List Int) : RunOutcome :=
  let rec loop (fuel : Nat) (s : State) : RunOutcome :=
    match fuel with
    | 0 => .fuel
    | fuel' + 1 =>
      match s.status with
      | .done n => .done n
      | .trap => .trap
      | .ub => .ub
      | .running b i =>
        match f.blocks[b]? with
        | none => .ub
        | some blk =>
          match blk.stmts[i]? with
          | some (.assign p (.call g ty callArgs)) =>
            match s.mem.callArgs g 0 callArgs with
            | .trap => .trap
            | .ub => .ub
            | .ok (m, ns) =>
              if hasUniqueArg callArgs then
                .nonComparable
              else
                match fs.find? (·.name == g) with
                | none => .missingCallee g
                | some callee =>
                  if ns.length != callee.params || !callArgsCompatible f callee s.mem callArgs then
                    .nonComparable
                  else
                    match depth with
                    | 0 => .fuel
                    | depth' + 1 =>
                      match evalFunc fs depth' callee ns with
                      | .done n =>
                        let m' := { m with made := m.made + 1 }
                        match m'.writePlace p (.int (ty.wrap n)) with
                        | .ok m'' => loop fuel' { mem := m'', status := .running b (i + 1) }
                        | .trap => .trap
                        | .ub => .ub
                      | other => other
          | _ => loop fuel' (f.step s)
  loop 1000000 (f.start args)

def run (path name : String) (args : List String) : IO UInt32 := do
  let fs := (← load path).filterMap fun
    | .func f _ => some f
    | .skipped .. => none
    | .unsupported .. => none
  let some f := fs.find? (·.name == name)
    | throw (IO.userError s!"{path}: no function {name}")
  let args ← args.mapM fun a => match a.toInt? with
    | some n => pure n
    | none => throw (IO.userError s!"not an integer: {a}")
  if args.length != f.params then
    throw (IO.userError s!"{f.display} takes {f.params} arguments, not {args.length}")
  match evalFunc fs 16 f args with
  | .done n => IO.println s!"done {n}"
  | .trap => IO.println "trap"
  | .ub => IO.println "ub"
  | .fuel => IO.println "fuel"
  | .missingCallee _ => IO.println "missing-callee"
  | .nonComparable => IO.println "non-comparable"
  pure 0

def loadHeap (path : String) : IO (List TbcHeap.Item) := do
  match TbcHeap.parseItems (← IO.FS.readFile path) with
  | .ok items => pure items
  | .error e => throw (IO.userError s!"{path}: {e}")

def loadProgram (paths : List String) : IO (List TbcHeap.Item) := do
  let units ← paths.mapM loadHeap
  match TbcHeap.conflict units with
  | some name => throw (IO.userError s!"{name} has different definitions in {", ".intercalate paths}: the program would use one unit's")
  | none => pure (TbcHeap.mergeItems units)

/-- The lowered programs the proofs are about, by the name of their file in `TbcHeap/Lowered/`. -/
def programs : List (String × List TbcHeap.Item) :=
  [("DsInt", TbcHeap.Lowered.DsInt.items), ("MapInt", TbcHeap.Lowered.MapInt.items)]

/-- The program `--program NAME` names, `DsInt` without it, and the files after it. -/
def chosen : List String → Except String (String × List TbcHeap.Item × List String)
  | "--program" :: name :: paths =>
    match programs.lookup name with
    | some items => .ok (name, items, paths)
    | none => .error s!"no lowered program {name}"
  | paths => .ok ("DsInt", TbcHeap.Lowered.DsInt.items, paths)

def printLean (args : List String) : IO UInt32 := do
  let (name, _, paths) ← IO.ofExcept (chosen args)
  IO.print (TbcHeap.Print.file s!"TbcHeap.Lowered.{name}" (← loadProgram paths))
  pure 0

def matchLowered (args : List String) : IO UInt32 := do
  let (space, expected, paths) ← IO.ofExcept (chosen args)
  let space := s!"TbcHeap.Lowered.{space}"
  let read ← loadProgram paths
  let path := ", ".intercalate paths
  if read == expected then
    IO.println s!"match: the {read.length} items of {path} are {space}.items"
    return 0
  let name : TbcHeap.Item → String
    | .func f => f.display
    | .unsupported _ display _ => display
    | .global g => g.display
  match ((read.zip expected).zip (List.range read.length)).find? (fun ((a, b), _) => a != b) with
  | some ((a, b), i) =>
    IO.eprintln s!"mismatch: item {i} of {path}, {name a}, is not {space}'s, {name b}; regenerate its file in TbcHeap/Lowered/ with tbc-verify print-lean and repair the proofs"
  | none => IO.eprintln s!"mismatch: {path} has {read.length} items, {space} {expected.length}"
  pure 1

def diagnose (f : Func) : String := Id.run do
  let cert := f.analyze
  if !(0 < f.blocks.length) then return "no blocks"
  if !(f.params ≤ f.locals.length) then return "params > locals"
  if !((List.range f.params).all (fun x => (f.ty x).intTy.isSome)) then return "non-int param"
  for b in List.range f.blocks.length do
    match cert[b]?, f.blocks[b]? with
    | some (some a), some blk =>
      let mut cur := a
      let mut i := 0
      for st in blk.stmts do
        match f.stmt cur st with
        | some a' => cur := a'; i := i + 1
        | none => return s!"block {b} stmt {i}: {repr st}"
      match f.terminator cur blk.term with
      | none => return s!"block {b} term {repr blk.term}"
      | some succs =>
        for (l, s) in succs do
          match cert[l]? with
          | some (some target) =>
            if !(decide (l < f.blocks.length) && f.implies s target) then
              return s!"block {b} succ {l}"
          | _ => return s!"block {b} succ {l} missing"
    | _, _ => pure ()
  return "implies/entry failed"

def explain (paths : List String) : IO UInt32 := do
  for path in paths do
    for item in ← load path do
      match item with
      | .func f _ =>
        if !f.check then
          IO.println s!"rejected {f.name} {f.display} :: {diagnose f}"
      | .skipped .. => pure ()
      | .unsupported .. => pure ()
  pure 0

def isSubstr (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

def isStdSymbol (callee : String) : Bool :=
  callee.startsWith "_ZNSt" || callee.startsWith "_ZNKSt" || callee.startsWith "_ZSt"

def isTelarDsOrMemory (callee : String) : Bool :=
  isSubstr callee "telar2ds" || isSubstr callee "W2ds" ||
  isSubstr callee "telar6memory" || isSubstr callee "W6memory"

/-- Static check of a call site against a verified callee definition, resolving references through
the checker's abstract state before the call. -/
def callSiteCompatible (caller callee : Func) (a? : Option AState) (callArgs : List CallArg) : Bool :=
  callArgsMatch caller callee (fun unique r =>
    match a?.map (fun a => a.refs r) with
    | some (RState.valid k t) => if !unique || k == .unique then some t else none
    | _ => none) callArgs

/-- Audits every `(call ...)` in all accepted/approximate functions, partitioning callees into:
verified safe functions with compatible call signatures, incompatible calls to verified symbols,
functions present in the `TbcHeap` lowered fixtures (`in_heap_fixture`), other `telar::ds`/`telar::memory`,
`std::` views/utilities, banned `std::` owning containers, other `telar::` templates/headers,
FFI/external, and synthetic `__tbc_*`. -/
def auditCalls (args : List String) : IO UInt32 := do
  let (denyStdContainers, paths) := match args with
    | "--deny-std-containers" :: rest => (true, rest)
    | rest => (false, rest)
  let mut verified : Std.HashMap String Func := {}
  let mut nonPreciseNames : Std.HashMap String Unit := {}
  let mut conflictNames : Std.HashMap String Unit := {}
  let mut skippedDefs : Std.HashMap String Unit := {}
  let mut funcs : Array Func := #[]
  let mut preciseFuncs : Array Func := #[]
  let mut seen : Std.HashMap String (Array (Func × List String × String)) := {}
  let mut conflicts : Array String := #[]
  for path in paths do
    for item in ← load path do
      match item with
      | .func f approx =>
        let existing := seen.getD f.name #[]
        if !existing.any (fun (g, a, _) => g == f && a == approx) then
          if let some (_, _, firstPath) := existing[0]? then
            conflictNames := conflictNames.insert f.name ()
            conflicts := conflicts.push s!"  conflict {f.name} ({f.display}): {firstPath} vs {path}"
          seen := seen.insert f.name (existing.push (f, approx, path))
          match verdict f approx with
          | .accepted =>
            funcs := funcs.push f
            preciseFuncs := preciseFuncs.push f
          | .approximate _ =>
            funcs := funcs.push f
            nonPreciseNames := nonPreciseNames.insert f.name ()
          | .rejected =>
            nonPreciseNames := nonPreciseNames.insert f.name ()
      | .skipped name _ _ =>
        skippedDefs := skippedDefs.insert name ()
      | .unsupported .. => pure ()
  for f in preciseFuncs do
    if !nonPreciseNames.contains f.name && !conflictNames.contains f.name then
      verified := verified.insert f.name f
  let mut inHeapFixture : Std.HashMap String Unit := {}
  for item in TbcHeap.Lowered.DsInt.items ++ TbcHeap.Lowered.MapInt.items do
    match item with
    | .func hf => inHeapFixture := inHeapFixture.insert hf.name ()
    | _ => pure ()
  let mut nVerified : Nat := 0
  let mut nIncompatible : Nat := 0
  let mut nSkipped : Nat := 0
  let mut nInHeapFixture : Nat := 0
  let mut nDsOther : Nat := 0
  let mut nStdUtil : Nat := 0
  let mut nStdContainer : Nat := 0
  let mut nTelarOther : Nat := 0
  let mut nFfi : Nat := 0
  let mut nSynthetic : Nat := 0
  let mut stdViolations : Array String := #[]
  for f in funcs do
    let hasVerifiedCall := f.blocks.any fun blk =>
      blk.stmts.any fun
        | .assign _ (.call callee _ _) => verified.contains callee
        | _ => false
    let cert := if hasVerifiedCall then f.analyze else []
    for b in List.range f.blocks.length do
      match f.blocks[b]? with
      | none => pure ()
      | some blk =>
        let mut cur? : Option AState :=
          match cert[b]? with
          | some (some a0) => some a0
          | _ => none
        for st in blk.stmts do
          match st with
          | .assign _ (.call callee _ callArgs) =>
            if isBannedStdContainer callee then
              nStdContainer := nStdContainer + 1
              if stdViolations.size < 20 then
                stdViolations := stdViolations.push s!"  {f.display} -> {callee}"
            else if let some calleeFunc := verified[callee]? then
              if callSiteCompatible f calleeFunc cur? callArgs then
                nVerified := nVerified + 1
              else
                nIncompatible := nIncompatible + 1
            else if skippedDefs.contains callee then
              nSkipped := nSkipped + 1
            else if isSyntheticCallee callee then
              nSynthetic := nSynthetic + 1
            else if inHeapFixture.contains callee then
              nInHeapFixture := nInHeapFixture + 1
            else if isTelarDsOrMemory callee then
              nDsOther := nDsOther + 1
            else if isStdSymbol callee then
              nStdUtil := nStdUtil + 1
            else if isSubstr callee "5telar" then
              nTelarOther := nTelarOther + 1
            else
              nFfi := nFfi + 1
          | _ => pure ()
          cur? := cur?.bind fun cur => f.stmt cur st
  let total := nVerified + nIncompatible + nSkipped + nInHeapFixture + nDsOther + nStdUtil + nStdContainer + nTelarOther + nFfi + nSynthetic
  IO.println s!"calls total={total} verified={nVerified} incompatible={nIncompatible} skipped={nSkipped} skipped_defs={skippedDefs.size} in_heap_fixture={nInHeapFixture} ds_other={nDsOther} std_util={nStdUtil} std_container={nStdContainer} telar_other={nTelarOther} ffi={nFfi} synthetic={nSynthetic} conflicts={conflicts.size}"
  if !conflicts.isEmpty then
    for c in conflicts do
      IO.eprintln c
  if denyStdContainers && nStdContainer > 0 then
    for v in stdViolations do
      IO.eprintln v
    return 1
  pure 0

def runHeap (path name : String) (args : List String) : IO UInt32 := do
  let items ← loadHeap path
  let fns := TbcHeap.funcs items
  let program : TbcHeap.Program := ⟨fns⟩
  let some f := fns.find? (fun f => f.name == name || f.display == name)
    | throw (IO.userError s!"{path}: no heap function {name}")
  let vals ← args.mapM fun a => match a.toInt? with
    | some n => pure (TbcHeap.Value.int n)
    | none => throw (IO.userError s!"not an integer: {a}")
  match (program.run (fun _ _ => true) 100000 (f.start TbcHeap.Mem.empty vals)).status with
  | .ret (some (.int n)) => IO.println s!"done {n}"
  | .ret _ => IO.println "done"
  | .trap => IO.println "trap"
  | .ub => IO.println "ub"
  | .running => IO.println "fuel"
  | .unwind _ => IO.println "unwind"
  pure 0

def main : List String → IO UInt32
  | "check" :: paths => check paths
  | ["coverage", path] => coverage path
  | "explain" :: paths => explain paths
  | "calls" :: args => auditCalls args
  | "frame" :: paths => frame paths
  | "print-lean" :: args@(_ :: _) => printLean args
  | "match" :: args@(_ :: _) => matchLowered args
  | ["run", path, name] => run path name []
  | "run" :: path :: name :: args => run path name args
  | ["run-heap", path, name] => runHeap path name []
  | "run-heap" :: path :: name :: args => runHeap path name args
  | _ => do
    IO.eprintln "usage: tbc-verify check FILE... | tbc-verify coverage FILE | tbc-verify calls [--deny-std-containers] FILE... | tbc-verify frame FILE... | tbc-verify print-lean [--program NAME] FILE... | tbc-verify match [--program NAME] FILE... | tbc-verify run FILE NAME ARG... | tbc-verify run-heap FILE NAME ARG..."
    pure 2
