import TbcDs.Vec

/-!
# What the proofs of `ds` rest on

The build fails if a theorem of `ds` rests on more than Lean's standard axioms; a `sorry` would show
up here as `sorryAx`.
-/

/-- info: 'TbcDs.Vec.push_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.push_rep

/-- info: 'TbcDs.Vec.insert_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.insert_rep

/-- info: 'TbcDs.Vec.remove_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.remove_rep

/-- info: 'TbcDs.Vec.pop_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.pop_rep

/-- info: 'TbcDs.Vec.get_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.get_rep

/-- info: 'TbcDs.Vec.truncate_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.truncate_rep

/-- info: 'TbcDs.Vec.reserve_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.reserve_rep
