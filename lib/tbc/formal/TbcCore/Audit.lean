import TbcCore.Soundness

/-!
# What the theorems rest on

The build fails if a theorem below comes to depend on more than Lean's three standard axioms
(`propext`, `Classical.choice`, `Quot.sound`): a `sorry` shows up here as `sorryAx`, and any axiom
added to the development as itself.
-/

/-- info: 'TbcCore.Func.check_sound' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.check_sound

/-- info: 'TbcCore.Func.verify_sound' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.verify_sound
