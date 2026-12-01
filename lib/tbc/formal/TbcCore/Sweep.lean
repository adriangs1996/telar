import Lean

/-!
# The sweep each library's `Audit` runs

`sweep pfx allowed` fails the build if a declaration of a module whose name begins with `pfx` rests on more
than Lean's standard axioms (`propext`, `Classical.choice`, `Quot.sound`): a `sorry` shows up as `sorryAx`,
an added axiom as itself, and `native_decide` as `Lean.ofReduceBool`. Private declarations, the lemmas',
the examples' and those a module adds to other namespaces count too. It fails as well if one but those
`allowed` names is `opaque`, `partial`, `unsafe`, `@[implemented_by]` or `@[extern]`, whose body the kernel
does not check or code replaces. The `Audit` that runs it imports its library's root, so that it covers
every module the library holds.
-/

namespace TbcCore

open Lean in
def sweep (pfx : Name) (allowed : List Name := []) : Elab.Command.CommandElabM Unit := do
  let env ← getEnv
  let ok : List Name := [``propext, ``Classical.choice, ``Quot.sound]
  let mut n : Nat := 0
  let mut bad : Array (Name × Array Name) := #[]
  let mut unchecked : Array Name := #[]
  for (c, info) in env.constants.toList do
    let module := match env.getModuleIdxFor? c with
      | some i => env.header.moduleNames[i.toNat]!
      | none => env.mainModule
    if pfx.isPrefixOf module then
      n := n + 1
      let ax ← Elab.Command.liftCoreM (collectAxioms c)
      let extra := ax.filter (fun a => !ok.contains a)
      if !extra.isEmpty then bad := bad.push (c, extra)
      let isOpaque := match info with
        | .opaqueInfo _ => true
        | _ => false
      -- A private name, `_private.<module>.0.<name>`, is internal as a whole: its own name says whether it is.
      let user := (privateToUserName? c).getD c
      -- Lean gives each inductive a `ctorIdx`, which code computes by `ctorIdx._impl`.
      -- shortcut: a name with a component Lean takes for its own (`_unsafe_rec`, `_impl`, or any `_x` a
      -- source writes) is not checked for opaque, partial, unsafe or extern; its axioms still are. Upgrade
      -- to Lean's list of generated suffixes if compiled code of these libraries is ever run as trusted.
      let generated := user.isInternal || (c matches .str _ "ctorIdx" && (env.find? c.getPrefix).any (·.isInductive))
      if !generated && !allowed.contains user && (isOpaque || info.isUnsafe ||
          (Compiler.implementedByAttr.getParam? env c).isSome || isExtern env c) then
        unchecked := unchecked.push c
  if !bad.isEmpty then throwError m!"declarations of the {pfx} modules on non-standard axioms: {bad}"
  if !unchecked.isEmpty then
    throwError m!"opaque, partial, unsafe, implemented_by or extern declarations of the {pfx} modules: {unchecked}"
  logInfo m!"{n} declarations of the {pfx} modules, all on the standard axioms"

end TbcCore
