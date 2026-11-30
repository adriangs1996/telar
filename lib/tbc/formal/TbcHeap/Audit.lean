import TbcHeap
import Lean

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

/-! Every declaration of a `TbcHeap` module, private ones, the lemmas', the examples' and those it adds to
other namespaces (`TbcCore.IntTy.ofBytes_encode`) too, rests on the standard axioms only, and none is
`opaque`, `partial`, `unsafe`, `@[implemented_by]` or `@[extern]`, whose body the kernel does not check
or code replaces: the sweep below fails the build otherwise. -/

run_cmd do
  let env ← Lean.getEnv
  let ok : List Lean.Name := [``propext, ``Classical.choice, ``Quot.sound]
  let mut n : Nat := 0
  let mut bad : Array (Lean.Name × Array Lean.Name) := #[]
  let mut unchecked : Array Lean.Name := #[]
  for (c, info) in env.constants.toList do
    let module := match env.getModuleIdxFor? c with
      | some i => env.header.moduleNames[i.toNat]!
      | none => env.mainModule
    if (`TbcHeap).isPrefixOf module then
      n := n + 1
      let ax ← Lean.Elab.Command.liftCoreM (Lean.collectAxioms c)
      let extra := ax.filter (fun a => !ok.contains a)
      if !extra.isEmpty then bad := bad.push (c, extra)
      let isOpaque := match info with
        | .opaqueInfo _ => true
        | _ => false
      -- Lean gives each inductive a `ctorIdx`, which code computes by `ctorIdx._impl`.
      let generated := c.isInternal || (c matches .str _ "ctorIdx" && (env.find? c.getPrefix).any (·.isInductive))
      if !generated && (isOpaque || info.isUnsafe || (Lean.Compiler.implementedByAttr.getParam? env c).isSome ||
          Lean.isExtern env c) then
        unchecked := unchecked.push c
  if !bad.isEmpty then throwError m!"declarations of the TbcHeap modules on non-standard axioms: {bad}"
  if !unchecked.isEmpty then throwError m!"opaque, partial, unsafe, implemented_by or extern declarations of the TbcHeap modules: {unchecked}"
  Lean.logInfo m!"{n} declarations of the TbcHeap modules, all on the standard axioms"
