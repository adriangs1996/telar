import TbcCore
import TbcCore.Sweep

/-!
# What the theorems rest on

The build fails if a theorem below comes to depend on more than Lean's three standard axioms
(`propext`, `Classical.choice`, `Quot.sound`): a `sorry` shows up here as `sorryAx`, and any axiom
added to the development as itself. It imports the library's root, `TbcCore.lean`, so that the sweep at the
end covers every module the library holds; the root does not import it, and `lakefile.toml` builds it with
the library.
-/

/-- info: 'TbcCore.Func.check_sound' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.check_sound

/-- info: 'TbcCore.Func.verify_sound' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.verify_sound

/-! ## The semantics is not vacuous

The theorem would hold of a semantics without undefined behavior. These programs, which the checker
rejects, do reach it, and the kernel checks each by evaluation. -/

namespace TbcCore.Audit

open TbcCore

private def i32 : IntTy := ⟨32, true⟩

/-- `int x = a; const int& r = x; } return r;`: the reference outlives its local. -/
private def dangling : Func :=
  { name := "dangling", display := "dangling", locals := [.int i32, .int i32, .ref .shared], params := 1
    blocks := [{ stmts := [.assign (.var 1) (.use (.copy (.var 0))), .assign (.var 2) (.borrow .shared 1), .dead 1]
                 term := .ret (.copy (.deref 2)) }] }

/-- `int x = a; int& r = x; x = 2; return r;`: the write to `x` disables `r`. -/
private def invalidated : Func :=
  { name := "invalidated", display := "invalidated", locals := [.int i32, .int i32, .ref .unique], params := 1
    blocks := [{ stmts := [.assign (.var 1) (.use (.copy (.var 0))), .assign (.var 2) (.borrow .unique 1),
                           .assign (.var 1) (.use (.const 2))]
                 term := .ret (.copy (.deref 2)) }] }

/-- `return a / b;` with a variable divisor. -/
private def quotient : Func :=
  { name := "quotient", display := "quotient", locals := [.int i32, .int i32, .int i32], params := 2
    blocks := [{ stmts := [.assign (.var 2) (.binop .div i32 (.copy (.var 0)) (.copy (.var 1)))]
                 term := .ret (.copy (.var 2)) }] }

private def falls : Func :=
  { name := "falls", display := "falls", locals := [.int i32], params := 1
    blocks := [{ stmts := [], term := .unreachable }] }

example : (dangling.run 5 (dangling.start [5])).status = .ub := by decide
example : (invalidated.run 5 (invalidated.start [5])).status = .ub := by decide
example : (quotient.run 5 (quotient.start [-2147483648, -1])).status = .ub := by decide
example : (falls.run 5 (falls.start [0])).status = .ub := by decide
example : dangling.check = false ∧ invalidated.check = false ∧ quotient.check = false ∧ falls.check = false := by decide

end TbcCore.Audit

/-- info: 'TbcCore.Func.noalias' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.noalias

/-- info: 'TbcCore.Func.frame' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.frame

/-- info: 'TbcCore.Func.frame_load' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.frame_load

/-- info: 'TbcCore.Func.frame_store' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.frame_store

/-- info: 'TbcCore.Func.frame_status' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.frame_status

/-- info: 'TbcCore.Func.frame_nofree' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms TbcCore.Func.frame_nofree

/-! ## The frame theorem is not vacuous

Its hypotheses hold of a function as the lowering gives one with a reference parameter: `void
bump(int& x) { x = x + 1; }`, its referent passed in as local 0 and borrowed on entry. A call makes a
function fall outside them, and so does one that ends a parameter's storage, which the checker
accepts and which `frame_nofree` needs to leave out: its referent is dead once the call returns. -/

namespace TbcCore.Audit

open TbcCore

private def bump : Func :=
  { name := "bump", display := "bump", locals := [.int i32, .ref .unique, .int i32], params := 1
    blocks := [{ stmts := [.assign (.var 1) (.borrow .unique 0),
                           .assign (.var 2) (.binop .add i32 (.copy (.deref 1)) (.const 1)),
                           .assign (.deref 1) (.use (.copy (.var 2)))]
                 term := .ret (.const 0) }] }

private def calling : Func :=
  { name := "calling", display := "calling", locals := [.int i32], params := 0
    blocks := [{ stmts := [.assign (.var 0) (.call "g" i32 [])], term := .ret (.copy (.var 0)) }] }

/-- `StorageDead` of the parameter local, which the lowering never writes. -/
private def kills : Func :=
  { name := "kills", display := "kills", locals := [.int i32], params := 1
    blocks := [{ stmts := [.dead 0], term := .ret (.const 0) }] }

example : bump.check = true ∧ bump.callFree = true ∧ bump.keepsParams = true := by decide
example : calling.check = true ∧ calling.callFree = false := by decide
example : kills.check = true ∧ kills.callFree = true ∧ kills.keepsParams = false := by decide
example : ((kills.run 2 (kills.start [5])).mem.allocs 0).alive = false := by decide

end TbcCore.Audit

/-! Every declaration of a `TbcCore` module, private ones and the lemmas' too, rests on the standard axioms
only, and none but the reader of `tbc-verify`'s files, `TbcCore.Text`'s `partial` parser and the `Repr` derived
for its S-expressions, which no theorem is about, is `opaque`, `partial`, `unsafe`, `@[implemented_by]` or
`@[extern]`: the sweep below fails the build otherwise. -/

run_cmd TbcCore.sweep `TbcCore [`TbcCore.Sexp.tokens, `TbcCore.Sexp.tokens.go, `TbcCore.Sexp.parseOne,
  `TbcCore.Sexp.parseAll, `TbcCore.instReprSexp.repr]
