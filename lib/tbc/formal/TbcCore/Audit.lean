import TbcCore.Soundness
import TbcCore.NoAlias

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
