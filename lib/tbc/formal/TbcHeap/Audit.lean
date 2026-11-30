import TbcHeap.Option
import TbcHeap.OptionInt
import Lean

/-!
# What the proofs of tbc-heap rest on

The build fails if a declaration of tbc-heap rests on more than Lean's standard axioms (`propext`,
`Classical.choice`, `Quot.sound`): a `sorry` shows up here as `sorryAx`, an added axiom as itself,
and `native_decide` as `Lean.ofReduceBool`. The parse of `getText` into `getFn` is checked by
`#guard` in `TbcHeap/Option.lean`, which evaluates it when the file builds; that the lowering of the
current code is the terms of `TbcHeap/Lowered/OptionInt.lean`, by the test `tbc.heap`
(`tbc-verify match`).
-/

/-! The theorems the milestone stands on, by name, so that one that is renamed or removed fails
here. -/

/-- info: 'TbcHeap.OptionInt.get_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.OptionInt.get_correct

/-- info: 'TbcHeap.OptionInt.get_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.OptionInt.get_not_ub

/-- info: 'TbcHeap.OptionInt.client_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.OptionInt.client_correct

/-- info: 'TbcHeap.Lowered.OptionInt.get_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.get_correct

/-- info: 'TbcHeap.Lowered.OptionInt.__destroy_at_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.__destroy_at_correct

/-- info: 'TbcHeap.Lowered.OptionInt.destroy_at_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.destroy_at_correct

/-- info: 'TbcHeap.Lowered.OptionInt.construct_at_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.construct_at_correct

/-- info: 'TbcHeap.Lowered.OptionInt.reset_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.reset_correct

/-- info: 'TbcHeap.Lowered.OptionInt.emplace_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.emplace_correct

/-- info: 'TbcHeap.Lowered.OptionInt.program_finds' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.program_finds

/-- info: 'TbcHeap.Lowered.OptionInt.reset_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.reset_program

/-- info: 'TbcHeap.Lowered.OptionInt.emplace_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.emplace_program

/-- info: 'TbcHeap.Lowered.OptionInt.emplace_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.emplace_not_ub

/-- info: 'TbcHeap.call_rule' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.call_rule

/-- info: 'TbcHeap.run_fresh' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.run_fresh

/-- info: 'TbcHeap.useAfterScope_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.useAfterScope_ub

/-- info: 'TbcHeap.loopEscape_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.loopEscape_ub

/-! Every declaration under `TbcHeap`, the lemmas' and the examples' too, rests on the standard
axioms only: the sweep below fails the build otherwise. -/

run_cmd do
  let env ← Lean.getEnv
  let ok : List Lean.Name := [``propext, ``Classical.choice, ``Quot.sound]
  let mut n : Nat := 0
  let mut bad : Array (Lean.Name × Array Lean.Name) := #[]
  for (c, _) in env.constants.toList do
    if (`TbcHeap).isPrefixOf c then
      n := n + 1
      let ax ← Lean.Elab.Command.liftCoreM (Lean.collectAxioms c)
      let extra := ax.filter (fun a => !ok.contains a)
      if !extra.isEmpty then bad := bad.push (c, extra)
  if !bad.isEmpty then throwError m!"declarations under TbcHeap on non-standard axioms: {bad}"
  Lean.logInfo m!"{n} declarations under TbcHeap, all on the standard axioms"
