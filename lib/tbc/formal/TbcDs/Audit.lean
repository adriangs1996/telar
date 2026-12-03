import TbcDs
import TbcCore.Sweep

/-!
# What the proofs of `ds` rest on

The build fails if a theorem of `ds` rests on more than Lean's standard axioms; a `sorry` would show
up here as `sorryAx`. It imports the library's root, `TbcDs.lean`, so that the sweep at the end covers every
module the library holds; the root does not import it, and `lakefile.toml` builds it with the library.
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

/-- info: 'TbcDs.Opt.reset_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.reset_rep

/-- info: 'TbcDs.Opt.emplace_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.emplace_rep

/-- info: 'TbcDs.Opt.get_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.get_rep

/-- info: 'TbcDs.Opt.take_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.take_rep

/-- info: 'TbcDs.Opt.assignFrom_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.assignFrom_rep

/-- info: 'TbcDs.Opt.assignValue_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.assignValue_rep

/-- info: 'TbcDs.BoxM.make_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.make_rep

/-- info: 'TbcDs.BoxM.drop_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.drop_rep

/-- info: 'TbcDs.BoxM.get_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.get_rep

/-- info: 'TbcDs.BoxM.moveFrom_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.moveFrom_rep

/-- info: 'TbcDs.Vec.resize_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.resize_rep

/-- info: 'TbcDs.Vec.extend_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.extend_rep

/-- info: 'TbcDs.Vec.shrinkToFit_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.shrinkToFit_rep

/-- info: 'TbcDs.Vec.clone_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.clone_rep

/-- info: 'TbcDs.Vec.drop_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.drop_rep

/-- info: 'TbcDs.Vec.equal_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.equal_rep

/-- info: 'TbcDs.Vec.retain_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.retain_rep

/-- info: 'TbcDs.Str.push_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.push_rep

/-- info: 'TbcDs.Str.append_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.append_rep

/-- info: 'TbcDs.Str.remove_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.remove_rep

/-- info: 'TbcDs.Str.replace_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.replace_rep

/-- info: 'TbcDs.Str.get_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.get_rep

/-- info: 'TbcDs.MapM.locate_safe' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.locate_safe

/-- info: 'TbcDs.tri_surj' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.tri_surj

/-- info: 'TbcDs.MapM.locate_ends' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.locate_ends

/-- info: 'TbcDs.MapM.locate_ends_empty' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.locate_ends_empty

/-- info: 'TbcDs.MapM.locate_finds' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.locate_finds

/-- info: 'TbcDs.MapM.firstFree_some' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.firstFree_some

/-- info: 'TbcDs.MapM.add_inv' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.add_inv

/-- info: 'TbcDs.MapM.erase_inv' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.erase_inv

/-- info: 'TbcDs.MapM.fresh_inv' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.fresh_inv

/-- info: 'TbcDs.MapM.add_holds' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.add_holds

/-- info: 'TbcDs.MapM.erase_holds' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.erase_holds

/-- info: 'TbcDs.MapM.set_fullCount' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.set_fullCount

/-- info: 'TbcDs.MapM.set_emptyCount' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.set_emptyCount

/-- info: 'TbcDs.MapM.add_slot' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.add_slot

/-- info: 'TbcDs.MapM.empty_of_count' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.empty_of_count

/-! The models of the rest of the public API (M7). -/

/-- info: 'TbcDs.Opt.ofValue_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.Opt.ofValue_rep

/-- info: 'TbcDs.Opt.hasValue_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.Opt.hasValue_rep

/-- info: 'TbcDs.Opt.valueOr_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Opt.valueOr_rep

/-- info: 'TbcDs.BoxM.hasValue_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.hasValue_rep

/-- info: 'TbcDs.BoxM.moveNew_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.moveNew_rep

/-- info: 'TbcDs.BoxM.intoRaw_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.intoRaw_rep

/-- info: 'TbcDs.BoxM.fromRaw_rep' does not depend on any axioms -/
#guard_msgs in
#print axioms TbcDs.BoxM.fromRaw_rep

/-- info: 'TbcDs.Vec.new_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Vec.new_rep

/-- info: 'TbcDs.Vec.front_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.front_rep

/-- info: 'TbcDs.Vec.back_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.back_rep

/-- info: 'TbcDs.Vec.clear_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.clear_rep

/-- info: 'TbcDs.Vec.moveFrom_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.Vec.moveFrom_rep

/-- info: 'TbcDs.Vec.empty_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.empty_rep

/-- info: 'TbcDs.Vec.moveAssign_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Vec.moveAssign_rep

/-- info: 'TbcDs.Str.clear_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.clear_rep

/-- info: 'TbcDs.Str.truncate_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.truncate_rep

/-- info: 'TbcDs.Str.resizeForOverwrite_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.resizeForOverwrite_rep

/-- info: 'TbcDs.Str.resize_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.resize_rep

/-- info: 'TbcDs.Str.pop_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.pop_rep

/-- info: 'TbcDs.Str.ofText_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.ofText_rep

/-- info: 'TbcDs.Str.shrinkToFit_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.shrinkToFit_rep

/-- info: 'TbcDs.Str.moveAssign_rep' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.Str.moveAssign_rep

/-- info: 'TbcDs.MapM.replace_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.replace_rep

/-- info: 'TbcDs.MapM.clear_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.clear_rep

/-- info: 'TbcDs.MapM.reserveCap_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.reserveCap_rep

/-- info: 'TbcDs.MapM.clone_rep' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcDs.MapM.clone_rep

/-- info: 'TbcDs.MapM.moveAssign_rep' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcDs.MapM.moveAssign_rep

/-! Every declaration of a `TbcDs` module, private ones and the lemmas' too, rests on the standard axioms only,
and none is `opaque`, `partial`, `unsafe`, `@[implemented_by]` or `@[extern]`: the sweep below fails the build
otherwise. -/

run_cmd TbcCore.sweep `TbcDs
