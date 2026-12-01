import TbcHeap
import TbcCore.Sweep

/-!
# What the proofs of tbc-heap rest on

The build fails if a declaration of tbc-heap rests on more than Lean's standard axioms (`propext`,
`Classical.choice`, `Quot.sound`): a `sorry` shows up here as `sorryAx`, an added axiom as itself,
and `native_decide` as `Lean.ofReduceBool`. The parse of `getText` into `getFn` is checked by
`#guard` in `TbcHeap/Option.lean`, which evaluates it when the file builds; that the lowering of the
current code is the terms of `TbcHeap/Lowered/DsInt.lean`, by the test `tbc.heap`
(`tbc-verify match`).

It imports the library's root, `TbcHeap.lean`, so that the sweep below covers every module the library
holds; the root does not import it, and `lakefile.toml` builds it with the library.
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

/-- info: 'TbcHeap.Lowered.BoxInt.allocate_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.allocate_correct

/-- info: 'TbcHeap.Lowered.BoxInt.deallocate_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.deallocate_correct

/-- info: 'TbcHeap.Lowered.BoxInt.allocateBytes_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.allocateBytes_correct

/-- info: 'TbcHeap.Lowered.BoxInt.ctor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.ctor_correct

/-- info: 'TbcHeap.Lowered.BoxInt.makeBox_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.makeBox_correct

/-- info: 'TbcHeap.Lowered.BoxInt.get_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.get_correct

/-- info: 'TbcHeap.Lowered.BoxInt.drop_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.drop_correct

/-- info: 'TbcHeap.Lowered.BoxInt.dtor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.dtor_correct

/-- info: 'TbcHeap.Lowered.BoxInt.reset_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.reset_correct

/-- info: 'TbcHeap.Lowered.BoxInt.program_finds' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.program_finds

/-- info: 'TbcHeap.Lowered.BoxInt.makeBox_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.makeBox_program

/-- info: 'TbcHeap.Lowered.BoxInt.get_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.get_program

/-- info: 'TbcHeap.Lowered.BoxInt.dtor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.dtor_program

/-- info: 'TbcHeap.Lowered.BoxInt.makeBox_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.makeBox_not_ub

/-- info: 'TbcHeap.Lowered.BoxInt.exchange_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.exchange_correct

/-- info: 'TbcHeap.Lowered.BoxInt.__exchange_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.__exchange_correct

/-- info: 'TbcHeap.Lowered.BoxInt.moveAssign_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.moveAssign_correct

/-- info: 'TbcHeap.Lowered.BoxInt.moveAssign_takes_first' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.moveAssign_takes_first

/-- info: 'TbcHeap.Lowered.BoxInt.drops_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.drops_correct

/-- info: 'TbcHeap.Lowered.BoxInt.program_finds_exchange' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.program_finds_exchange

/-- info: 'TbcHeap.Lowered.BoxInt.moveAssign_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.moveAssign_program

/-- info: 'TbcHeap.Lowered.VecInt.index_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.index_program

/-- info: 'TbcHeap.Lowered.VecInt.atMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.atMut_program

/-- info: 'TbcHeap.Lowered.VecInt.dtor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.dtor_program

/-- info: 'TbcHeap.Lowered.VecInt.pop_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.pop_program

/-- info: 'TbcHeap.Lowered.VecInt.reserve_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.reserve_program

/-- info: 'TbcHeap.Lowered.VecInt.push_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.push_program

/-- info: 'TbcHeap.Lowered.StringInt.ctor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.ctor_program

/-- info: 'TbcHeap.Lowered.StringInt.size_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.size_program

/-- info: 'TbcHeap.Lowered.StringInt.capacity_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.capacity_program

/-- info: 'TbcHeap.Lowered.StringInt.empty_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.empty_program

/-- info: 'TbcHeap.Lowered.StringInt.data_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.data_program

/-- info: 'TbcHeap.Lowered.StringInt.view_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.view_program

/-- info: 'TbcHeap.Lowered.StringInt.dtor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.dtor_program

/-- info: 'TbcHeap.Lowered.StringInt.reallocate_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.reallocate_program

/-- info: 'TbcHeap.Lowered.StringInt.reserve_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.reserve_program

/-- info: 'TbcHeap.Lowered.StringInt.push_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.push_program

/-- info: 'TbcHeap.Lowered.StringInt.push_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.push_not_ub

/-- info: 'TbcHeap.Lowered.StringInt.reserve_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.reserve_not_ub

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

/-- info: 'TbcHeap.Lowered.MapInt.matchW_wordOf' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.matchW_wordOf

/-- info: 'TbcHeap.Lowered.MapInt.matchEmptyW_wordOf' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.matchEmptyW_wordOf

/-- info: 'TbcHeap.Lowered.MapInt.matchFreeW_wordOf' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.matchFreeW_wordOf

/-- info: 'TbcHeap.Lowered.MapInt.load_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.load_correct

/-- info: 'TbcHeap.Lowered.MapInt.locate_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.locate_correct

/-- info: 'TbcHeap.Lowered.MapInt.find_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.find_correct

/-- info: 'TbcHeap.Lowered.MapInt.contains_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.contains_correct

/-- info: 'TbcHeap.Lowered.MapInt.firstFree_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.firstFree_correct

/-- info: 'TbcHeap.Lowered.MapInt.insert_room_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.insert_room_correct

/-- info: 'TbcHeap.Lowered.MapInt.insert_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.insert_correct

/-- info: 'TbcHeap.Lowered.MapInt.erase_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.erase_correct

/-- info: 'TbcHeap.Lowered.MapInt.eraseEmpties_of_test' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.eraseEmpties_of_test

/-- info: 'TbcHeap.Lowered.MapInt.remove_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.remove_correct

/-- info: 'TbcHeap.Lowered.MapInt.grow_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.grow_correct

/-- info: 'TbcHeap.Lowered.MapInt.ctor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.ctor_correct

/-- info: 'TbcHeap.Lowered.MapInt.dtor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.dtor_correct

/-- info: 'TbcHeap.Lowered.MapInt.find_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.find_not_ub

/-- info: 'TbcHeap.Lowered.MapInt.insert_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.insert_not_ub

/-- info: 'TbcHeap.Lowered.MapInt.remove_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.remove_not_ub

/-- info: 'TbcHeap.Lowered.MapInt.dtor_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.dtor_not_ub

/-- info: 'TbcHeap.Lowered.MapInt.insert_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.insert_grants

/-- info: 'TbcHeap.Lowered.VecInt.reserve_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.reserve_grants

/-- info: 'TbcHeap.Lowered.VecInt.push_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.push_grants

/-- info: 'TbcHeap.Lowered.StringInt.reserve_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.reserve_grants

/-- info: 'TbcHeap.Lowered.StringInt.push_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringInt.push_grants

/-! The theorems of the rest of the public API (M7), by name. -/

/-- info: 'TbcHeap.Lowered.OptionRest.none_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.none_program

/-- info: 'TbcHeap.Lowered.OptionRest.value_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.value_program

/-- info: 'TbcHeap.Lowered.OptionRest.hasValue_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.hasValue_program

/-- info: 'TbcHeap.Lowered.OptionRest.bool_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.bool_program

/-- info: 'TbcHeap.Lowered.OptionRest.getMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.getMut_program

/-- info: 'TbcHeap.Lowered.OptionRest.deref_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.deref_program

/-- info: 'TbcHeap.Lowered.OptionRest.arrow_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.arrow_program

/-- info: 'TbcHeap.Lowered.OptionRest.valueOr_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.valueOr_program

/-- info: 'TbcHeap.Lowered.OptionRest.take_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionRest.take_program

/-- info: 'TbcHeap.Lowered.BoxRest.moveNew_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.moveNew_program

/-- info: 'TbcHeap.Lowered.BoxRest.hasValue_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.hasValue_program

/-- info: 'TbcHeap.Lowered.BoxRest.bool_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.bool_program

/-- info: 'TbcHeap.Lowered.BoxRest.fromRaw_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.fromRaw_program

/-- info: 'TbcHeap.Lowered.BoxRest.intoRaw_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.intoRaw_program

/-- info: 'TbcHeap.Lowered.BoxRest.get_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.get_program

/-- info: 'TbcHeap.Lowered.BoxRest.getMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.getMut_program

/-- info: 'TbcHeap.Lowered.BoxRest.deref_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.deref_program

/-- info: 'TbcHeap.Lowered.BoxRest.arrow_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxRest.arrow_program

/-- info: 'TbcHeap.Lowered.VecRead.size_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.size_program

/-- info: 'TbcHeap.Lowered.VecRead.capacity_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.capacity_program

/-- info: 'TbcHeap.Lowered.VecRead.empty_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.empty_program

/-- info: 'TbcHeap.Lowered.VecRead.data_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.data_program

/-- info: 'TbcHeap.Lowered.VecRead.dataMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.dataMut_program

/-- info: 'TbcHeap.Lowered.VecRead.begin_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.begin_program

/-- info: 'TbcHeap.Lowered.VecRead.end_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.end_program

/-- info: 'TbcHeap.Lowered.VecRead.memory_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.memory_program

/-- info: 'TbcHeap.Lowered.VecRead.front_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.front_program

/-- info: 'TbcHeap.Lowered.VecRead.frontMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.frontMut_program

/-- info: 'TbcHeap.Lowered.VecRead.back_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.back_program

/-- info: 'TbcHeap.Lowered.VecRead.view_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.view_program

/-- info: 'TbcHeap.Lowered.VecRead.viewMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.viewMut_program

/-- info: 'TbcHeap.Lowered.VecEdit.new_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecEdit.new_program

/-- info: 'TbcHeap.Lowered.VecEdit.moveCtor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecEdit.moveCtor_program

/-- info: 'TbcHeap.Lowered.VecEdit.truncate_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecEdit.truncate_program

/-- info: 'TbcHeap.Lowered.VecEdit.clear_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecEdit.clear_program

/-- info: 'TbcHeap.Lowered.VecEdit.shrink_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecEdit.shrink_program

/-- info: 'TbcHeap.Lowered.VecEdit.shrink_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecEdit.shrink_grants

/-- info: 'TbcHeap.Lowered.VecInsert.insert_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInsert.insert_program

/-- info: 'TbcHeap.Lowered.VecInsert.insert_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInsert.insert_grants

/-- info: 'TbcHeap.Lowered.VecInsert.insert_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInsert.insert_not_ub

/-- info: 'TbcHeap.Lowered.VecExtend.copy_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecExtend.copy_program

/-- info: 'TbcHeap.Lowered.VecExtend.extend_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecExtend.extend_program

/-- info: 'TbcHeap.Lowered.VecExtend.extend_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecExtend.extend_grants

/-- info: 'TbcHeap.Lowered.VecExtend.ctor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecExtend.ctor_program

/-- info: 'TbcHeap.Lowered.VecExtend.ctor_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecExtend.ctor_grants

/-- info: 'TbcHeap.Lowered.VecMove.move_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecMove.move_program

/-- info: 'TbcHeap.Lowered.VecMove.move_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecMove.move_grants

/-- info: 'TbcHeap.Lowered.MoveClone.boxNew_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MoveClone.boxNew_program

/-- info: 'TbcHeap.Lowered.MoveClone.strMove_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MoveClone.strMove_program

/-- info: 'TbcHeap.Lowered.MoveClone.remove_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MoveClone.remove_program

/-- info: 'TbcHeap.Lowered.VecClone.clone_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecClone.clone_program

/-- info: 'TbcHeap.Lowered.VecClone.clone_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecClone.clone_grants

/-- info: 'TbcHeap.Lowered.VecClone.vecNew_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecClone.vecNew_program

/-- info: 'TbcHeap.Lowered.VecRetain.keep_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRetain.keep_program

/-- info: 'TbcHeap.Lowered.VecRetain.indexConstInt_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRetain.indexConstInt_program

/-- info: 'TbcHeap.Lowered.VecRetain.indexInt_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRetain.indexInt_program

/-- info: 'TbcHeap.Lowered.VecRetain.retain_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRetain.retain_program

/-- info: 'TbcHeap.Lowered.StringAccess.spanData_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.spanData_program

/-- info: 'TbcHeap.Lowered.StringAccess.arrSpanData_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.arrSpanData_program

/-- info: 'TbcHeap.Lowered.StringAccess.spanArr_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.spanArr_program

/-- info: 'TbcHeap.Lowered.StringAccess.first_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.first_program

/-- info: 'TbcHeap.Lowered.StringAccess.subspan_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.subspan_program

/-- info: 'TbcHeap.Lowered.StringAccess.viewIndex_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.viewIndex_program

/-- info: 'TbcHeap.Lowered.StringAccess.storageMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.storageMut_program

/-- info: 'TbcHeap.Lowered.StringAccess.dataMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.dataMut_program

/-- info: 'TbcHeap.Lowered.StringAccess.atMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.atMut_program

/-- info: 'TbcHeap.Lowered.StringAccess.index_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.index_program

/-- info: 'TbcHeap.Lowered.StringAccess.viewMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.viewMut_program

/-- info: 'TbcHeap.Lowered.StringAccess.toView_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.toView_program

/-- info: 'TbcHeap.Lowered.StringAccess.memory_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.memory_program

/-- info: 'TbcHeap.Lowered.StringAccess.moveBytes_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAccess.moveBytes_program

/-- info: 'TbcHeap.Lowered.StringSize.setSize_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.setSize_program

/-- info: 'TbcHeap.Lowered.StringSize.clear_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.clear_program

/-- info: 'TbcHeap.Lowered.StringSize.truncate_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.truncate_program

/-- info: 'TbcHeap.Lowered.StringSize.resizeForOverwrite_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs (whitespace := lax) in
#print axioms TbcHeap.Lowered.StringSize.resizeForOverwrite_program

/-- info: 'TbcHeap.Lowered.StringSize.resize_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.resize_program

/-- info: 'TbcHeap.Lowered.StringSize.back_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.back_program

/-- info: 'TbcHeap.Lowered.StringSize.none_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.none_program

/-- info: 'TbcHeap.Lowered.StringSize.some_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.some_program

/-- info: 'TbcHeap.Lowered.StringSize.pop_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.pop_program

/-- info: 'TbcHeap.Lowered.StringSize.resizeForOverwrite_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs (whitespace := lax) in
#print axioms TbcHeap.Lowered.StringSize.resizeForOverwrite_grants

/-- info: 'TbcHeap.Lowered.StringSize.resize_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringSize.resize_grants

/-- info: 'TbcHeap.Lowered.StringRemove.remove_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringRemove.remove_program

/-- info: 'TbcHeap.Lowered.StringCopy.cspanCtor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.cspanCtor_program

/-- info: 'TbcHeap.Lowered.StringCopy.spanCtor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.spanCtor_program

/-- info: 'TbcHeap.Lowered.StringCopy.cspanFirst_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.cspanFirst_program

/-- info: 'TbcHeap.Lowered.StringCopy.spanFirst_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.spanFirst_program

/-- info: 'TbcHeap.Lowered.StringCopy.cspanSub_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.cspanSub_program

/-- info: 'TbcHeap.Lowered.StringCopy.spanSub_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.spanSub_program

/-- info: 'TbcHeap.Lowered.StringCopy.cspanIndex_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.cspanIndex_program

/-- info: 'TbcHeap.Lowered.StringCopy.spanIndex_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.spanIndex_program

/-- info: 'TbcHeap.Lowered.StringCopy.cspanLast_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.cspanLast_program

/-- info: 'TbcHeap.Lowered.StringCopy.read64_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.read64_program

/-- info: 'TbcHeap.Lowered.StringCopy.read32_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.read32_program

/-- info: 'TbcHeap.Lowered.StringCopy.write64_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.write64_program

/-- info: 'TbcHeap.Lowered.StringCopy.write32_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.write32_program

/-- info: 'TbcHeap.Lowered.StringCopy.copyShort_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringCopy.copyShort_program

/-- info: 'TbcHeap.Lowered.StringAppend.cpoData_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.cpoData_program

/-- info: 'TbcHeap.Lowered.StringAppend.cpoSize_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.cpoSize_program

/-- info: 'TbcHeap.Lowered.StringAppend.spanView_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.spanView_program

/-- info: 'TbcHeap.Lowered.StringAppend.data24_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.data24_program

/-- info: 'TbcHeap.Lowered.StringAppend.span24_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.span24_program

/-- info: 'TbcHeap.Lowered.StringAppend.ctorText_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.ctorText_program

/-- info: 'TbcHeap.Lowered.StringAppend.ctorText_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.ctorText_grants

/-- info: 'TbcHeap.Lowered.StringAppend.ctorText_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppend.ctorText_not_ub

/-- info: 'TbcHeap.Lowered.StringAppendMore.sub24_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppendMore.sub24_program

/-- info: 'TbcHeap.Lowered.StringAppendMore.append_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppendMore.append_program

/-- info: 'TbcHeap.Lowered.StringAppendMore.append_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppendMore.append_grants

/-- info: 'TbcHeap.Lowered.StringAppendMore.append_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringAppendMore.append_not_ub

/-- info: 'TbcHeap.Lowered.StringClone.clone_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringClone.clone_program

/-- info: 'TbcHeap.Lowered.StringClone.clone_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringClone.clone_grants

/-- info: 'TbcHeap.Lowered.StringClone.clone_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringClone.clone_not_ub

/-- info: 'TbcHeap.Lowered.StringShrink.spanMove_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringShrink.spanMove_program

/-- info: 'TbcHeap.Lowered.StringShrink.shrinkToFit_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringShrink.shrinkToFit_program

/-- info: 'TbcHeap.Lowered.StringShrink.shrinkToFit_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringShrink.shrinkToFit_grants

/-- info: 'TbcHeap.Lowered.StringShrink.shrinkToFit_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringShrink.shrinkToFit_not_ub

/-- info: 'TbcHeap.Lowered.StringMoveAssign.moveAssign_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringMoveAssign.moveAssign_program

/-- info: 'TbcHeap.Lowered.StringMoveAssign.moveAssign_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringMoveAssign.moveAssign_grants

/-- info: 'TbcHeap.Lowered.StringMoveAssign.moveAssign_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.StringMoveAssign.moveAssign_not_ub

/-- info: 'TbcHeap.Lowered.MapInt.xchgP_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.xchgP_correct

/-- info: 'TbcHeap.Lowered.MapInt.xchgN_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.xchgN_correct

/-- info: 'TbcHeap.Lowered.MapInt.xchgZ_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.xchgZ_correct

/-- info: 'TbcHeap.Lowered.MapInt.xchgWP_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.xchgWP_correct

/-- info: 'TbcHeap.Lowered.MapInt.xchgWN_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.xchgWN_correct

/-- info: 'TbcHeap.Lowered.MapInt.xchgWZ_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapInt.xchgWZ_correct

/-- info: 'TbcHeap.Lowered.MapMore.findMut_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.findMut_correct

/-- info: 'TbcHeap.Lowered.MapMore.clear_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.clear_correct

/-- info: 'TbcHeap.Lowered.MapMore.reserve_oracle' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.reserve_oracle

/-- info: 'TbcHeap.Lowered.MapMore.reserve_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.reserve_correct

/-- info: 'TbcHeap.Lowered.MapMore.reserve_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.reserve_grants

/-- info: 'TbcHeap.Lowered.MapMore.assign_oracle' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.assign_oracle

/-- info: 'TbcHeap.Lowered.MapMore.assign_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.assign_correct

/-- info: 'TbcHeap.Lowered.MapMore.assign_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.assign_grants

/-- info: 'TbcHeap.Lowered.MapMore.moveCtor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.moveCtor_correct

/-- info: 'TbcHeap.Lowered.MapMove.move_oracle' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMove.move_oracle

/-- info: 'TbcHeap.Lowered.MapMove.move_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMove.move_correct

/-- info: 'TbcHeap.Lowered.MapMove.move_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMove.move_program

/-- info: 'TbcHeap.Lowered.MapMove.move_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMove.move_grants

/-- info: 'TbcHeap.Lowered.MapIter.leadingEmptyOrRemoved_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs (whitespace := lax) in
#print axioms TbcHeap.Lowered.MapIter.leadingEmptyOrRemoved_correct

/-- info: 'TbcHeap.Lowered.MapIter.deref_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.deref_correct

/-- info: 'TbcHeap.Lowered.MapIter.arrow_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.arrow_correct

/-- info: 'TbcHeap.Lowered.MapIter.skip_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.skip_correct

/-- info: 'TbcHeap.Lowered.MapIter.ctor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.ctor_correct

/-- info: 'TbcHeap.Lowered.MapIter.begin_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.begin_correct

/-- info: 'TbcHeap.Lowered.MapIter.leadingEmptyOrRemoved_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs (whitespace := lax) in
#print axioms TbcHeap.Lowered.MapIter.leadingEmptyOrRemoved_program

/-- info: 'TbcHeap.Lowered.MapIter.skip_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.skip_program

/-- info: 'TbcHeap.Lowered.MapIter.ctor_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.ctor_program

/-- info: 'TbcHeap.Lowered.MapIter.begin_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.begin_program

/-- info: 'TbcHeap.Lowered.MapIter.deref_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.deref_program

/-- info: 'TbcHeap.Lowered.MapIter.arrow_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIter.arrow_program

/-- info: 'TbcHeap.Lowered.MapIterEnd.toAddrEntry_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.toAddrEntry_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.field0_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.field0_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.spanDataEntry_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.spanDataEntry_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.wrapArrow_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.wrapArrow_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.toAddrWrap_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.toAddrWrap_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.toAddr_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.toAddr_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.wrapCtor_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.wrapCtor_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.spanEnd_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.spanEnd_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.inc_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.inc_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.end_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.end_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.wrapArrow_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.wrapArrow_program

/-- info: 'TbcHeap.Lowered.MapIterEnd.toAddrWrap_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.toAddrWrap_program

/-- info: 'TbcHeap.Lowered.MapIterEnd.toAddr_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.toAddr_program

/-- info: 'TbcHeap.Lowered.MapIterEnd.spanEnd_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.spanEnd_program

/-- info: 'TbcHeap.Lowered.MapIterEnd.inc_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.inc_program

/-- info: 'TbcHeap.Lowered.MapIterEnd.end_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.end_program

/-- info: 'TbcHeap.Lowered.MapClone.copyEntry_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapClone.copyEntry_correct

/-- info: 'TbcHeap.Lowered.MapClone.clone_oracle' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapClone.clone_oracle

/-- info: 'TbcHeap.Lowered.MapClone.clone_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapClone.clone_correct

/-- info: 'TbcHeap.Lowered.MapClone.clone_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapClone.clone_grants

/-- info: 'TbcHeap.Lowered.MapClone.clone_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapClone.clone_not_ub

/-- info: 'TbcHeap.read_admits' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.read_admits

/-- info: 'TbcHeap.read_of_not_ptr' depends on axioms: [propext] -/
#guard_msgs in
#print axioms TbcHeap.read_of_not_ptr

/-- info: 'TbcHeap.Lowered.BoxInt.makeBox_oracle' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.makeBox_oracle

/-- info: 'TbcHeap.Lowered.BoxInt.makeBox_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.makeBox_grants

/-- info: 'TbcHeap.Lowered.BoxInt.drop_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.drop_program

/-- info: 'TbcHeap.Lowered.BoxInt.reset_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.BoxInt.reset_program

/-- info: 'TbcHeap.Lowered.OptionInt.get_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.OptionInt.get_program

/-- info: 'TbcHeap.Lowered.VecRead.backMut_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecRead.backMut_program

/-- info: 'TbcHeap.Lowered.VecInt.emplaceV_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.emplaceV_program

/-- info: 'TbcHeap.Lowered.VecInt.emplaceV_grants' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.VecInt.emplaceV_grants

/-- info: 'TbcHeap.Lowered.MapMore.insert_room_keeps_growth' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapMore.insert_room_keeps_growth

/-- info: 'TbcHeap.Lowered.MapIterEnd.eq_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.eq_correct

/-- info: 'TbcHeap.Lowered.MapIterEnd.eq_program' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapIterEnd.eq_program

/-- info: 'TbcHeap.Lowered.MapRetain.keep_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapRetain.keep_correct

/-- info: 'TbcHeap.Lowered.MapRetain.retain_correct' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapRetain.retain_correct

/-- info: 'TbcHeap.Lowered.MapRetain.retain_not_ub' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcHeap.Lowered.MapRetain.retain_not_ub

/-! Every declaration of a `TbcHeap` module, private ones, the lemmas', the examples' and those it adds to
other namespaces (`TbcCore.IntTy.ofBytes_encode`) too, rests on the standard axioms only, and none is
`opaque`, `partial`, `unsafe`, `@[implemented_by]` or `@[extern]`, whose body the kernel does not check
or code replaces: the sweep below fails the build otherwise. -/

run_cmd TbcCore.sweep `TbcHeap
