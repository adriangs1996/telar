import TbcConc.Race
import TbcConc.Typed.Examples
import Lean

/-!
# What the concurrency proofs rest on

The build fails if data-race freedom, or one of the examples that show the model is not vacuous,
rests on more than Lean's standard axioms (`propext`, `Classical.choice`, `Quot.sound`): a `sorry`
shows up here as `sorryAx`, an added axiom as itself, and `native_decide` as `Lean.ofReduceBool`.
-/

/-- info: 'TbcConc.accepts_raceFree' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.accepts_raceFree

/-! Every declaration under `TbcConc`, the examples' and the lemmas' too, rests on the standard
axioms only: the sweep below fails the build otherwise. -/

run_cmd do
  let env ← Lean.getEnv
  let ok : List Lean.Name := [``propext, ``Classical.choice, ``Quot.sound]
  let mut n : Nat := 0
  let mut bad : Array (Lean.Name × Array Lean.Name) := #[]
  for (c, _) in env.constants.toList do
    if (`TbcConc).isPrefixOf c then
      n := n + 1
      let ax ← Lean.Elab.Command.liftCoreM (Lean.collectAxioms c)
      let extra := ax.filter (fun a => !ok.contains a)
      if !extra.isEmpty then bad := bad.push (c, extra)
  if !bad.isEmpty then throwError m!"declarations under TbcConc on non-standard axioms: {bad}"
  Lean.logInfo m!"{n} declarations under TbcConc, all on the standard axioms"

/-! ## The typed model: `TbcConc.Typed` -/

/-- info: 'TbcConc.Typed.raceFree' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.raceFree

/-- info: 'TbcConc.Typed.Inv.preserve' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.Inv.preserve

/-- info: 'TbcConc.Typed.Inv.noRace' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.Inv.noRace

/-- info: 'TbcConc.Typed.enabled' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.enabled

/-! ## The examples, decided by the kernel -/

/-- info: 'TbcConc.Typed.rcSent_illTyped' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.rcSent_illTyped

/-- info: 'TbcConc.Typed.rcSent_races' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.rcSent_races

/-- info: 'TbcConc.Typed.arcMutex_wellTyped' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.arcMutex_wellTyped

/-- info: 'TbcConc.Typed.arcMutex_raceFree' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.arcMutex_raceFree

/-- info: 'TbcConc.Typed.arcMutex_nonVacuous' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.arcMutex_nonVacuous

/-- info: 'TbcConc.Typed.arcCell_illTyped' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.arcCell_illTyped

/-- info: 'TbcConc.Typed.arcCell_races' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.arcCell_races

/-- info: 'TbcConc.Typed.refCell_illTyped' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.refCell_illTyped

/-- info: 'TbcConc.Typed.refCell_races' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.refCell_races

/-- info: 'TbcConc.Typed.refInt_wellTyped' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.refInt_wellTyped

/-- info: 'TbcConc.Typed.mutexRc_illTyped' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcConc.Typed.mutexRc_illTyped

/-- info: 'TbcConc.Typed.mutexRc_races' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.Typed.mutexRc_races
