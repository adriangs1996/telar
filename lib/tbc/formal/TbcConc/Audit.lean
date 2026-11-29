import TbcConc.Race

/-!
# What the concurrency proof rests on

The build fails if data-race freedom rests on more than Lean's standard axioms.
-/

/-- info: 'TbcConc.accepts_raceFree' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcConc.accepts_raceFree
