import TbcCore.Semantics

/-!
# The checker

The checker is a forward analysis over a function's control-flow graph, as the borrow checker of
`tbc` is. At each point it knows, of each local, whether its storage is live, whether it holds a
value, and, of a reference local, whether the reference is still valid and what it designates.

An access does what Tree Borrows makes it do to the other references of the allocation, and the
checker follows it: a write through any path invalidates every other reference to the place, and
a read invalidates every other `&mut` to it. A reference that has been invalidated may still be
copied or overwritten, but not used to reach its referent: that use is what Rust's borrow checker
rejects in these cases, and what `tbc` reports as `tbc-invalidated-borrow` or
`tbc-conflicting-borrow`. The checker is not Rust's borrow checker: it follows what the accesses do
to permissions rather than loans and their liveness, so it accepts some programs Rust rejects that
reach no undefined behavior, and rejects some that Rust accepts, such as a pointer that designates
one of two locals depending on a branch.

The analysis computes a state for the entry of each block. `Func.verify` checks that those states
are a solution: the entry block starts from a state the function's entry satisfies, every
statement and terminator of a reachable block is accepted, and every successor's state is implied
by the state that flows into it. Soundness rests on `verify` alone, so the states may come from
anywhere: the analysis below, or `tbc` itself as a certificate.
-/

namespace TbcCore

/-- What the checker knows of a reference local's value. -/
inductive RState where
  /-- It designates `target` with the permission `kind` grants, and that permission still holds. -/
  | valid (kind : Kind) (target : Local)
  | invalid
  deriving DecidableEq, Repr, Inhabited

/-- What the checker knows of an integer local's value range, for signed division/remainder. -/
inductive VRange where
  | any
  /-- Holds an integer whose wrapped value in its type is not `-1`. -/
  | notNegOne
  /-- Holds an integer in `[0, 2 ^ bits)`. -/
  | bounded (bits : Nat)
  deriving DecidableEq, Repr, Inhabited

/-- What a boolean local being nonzero (`sense = true`) or zero (`sense = false`) implies about an
integer local `x`: that its wrapped value is not `-1`. -/
inductive Guard where
  | none
  | notNegOne (x : Local) (sense : Bool)
  deriving DecidableEq, Repr, Inhabited

structure AState where
  live : Local → Bool
  init : Local → Bool
  refs : Local → RState
  vrange : Local → VRange
  guards : Local → Guard

namespace AState

/-- Every reference to `x` whose kind `which` selects, except the local `keep`, becomes invalid. -/
def invalidate (a : AState) (x : Local) (which : Kind → Bool) (keep : Option Local) : AState :=
  { a with refs := fun s =>
      match a.refs s with
      | .valid k t => if t = x ∧ which k = true ∧ keep ≠ some s then .invalid else .valid k t
      | .invalid => .invalid }

def setInit (a : AState) (x : Local) (v : Bool) : AState :=
  { a with init := update a.init x v }

def setLive (a : AState) (x : Local) (v : Bool) : AState :=
  { a with live := update a.live x v }

def setRef (a : AState) (x : Local) (r : RState) : AState :=
  { a with refs := update a.refs x r }

def clearVal (a : AState) (x : Local) : AState :=
  { a with
    vrange := update a.vrange x .any
    guards := fun s =>
      if s = x then .none
      else match a.guards s with
        | .notNegOne t _ => if t = x then .none else a.guards s
        | .none => .none }

def setVRange (a : AState) (x : Local) (vr : VRange) : AState :=
  { a with vrange := update a.vrange x vr }

def setGuard (a : AState) (x : Local) (g : Guard) : AState :=
  { a with guards := update a.guards x g }

/-- The kinds a read invalidates: only `&mut`, which a foreign read freezes. -/
def uniques (k : Kind) : Bool := k == .unique

/-- The kinds a write invalidates: every one, which a foreign write disables. -/
def every (_ : Kind) : Bool := true

end AState

/-- The integer type of a local, if it is an integer. -/
def Ty.intTy : Ty → Option IntTy
  | .int ty => some ty
  | .ref _ => none

namespace Func

variable (f : Func)

def inRange (x : Local) : Bool := x < f.locals.length

def isInt (x : Local) : Bool := (f.ty x).intTy.isSome

/-- A read of a place: the state after it, the type it yields, and, for a reference local read
as a value, what the copy knows. -/
def readPlace (a : AState) : Place → Option (AState × Ty × RState)
  | .var y =>
    if f.inRange y ∧ a.live y ∧ a.init y then
      some (a.invalidate y AState.uniques none, f.ty y, a.refs y)
    else none
  | .deref r =>
    if f.inRange r ∧ a.live r ∧ a.init r ∧ (f.ty r).intTy.isNone then
      match a.refs r with
      | .valid _ t =>
        if f.inRange t ∧ f.isInt t ∧ a.live t ∧ a.init t then
          some (a.invalidate t AState.uniques (some r), f.ty t, .invalid)
        else none
      | .invalid => none
    else none

def operand (a : AState) : Operand → Option (AState × Ty × RState)
  | .const _ => some (a, .int ⟨64, true⟩, .invalid)
  | .copy p => f.readPlace a p

/-- An operand that must be an integer. -/
def intOperand (a : AState) (o : Operand) : Option AState :=
  match f.operand a o with
  | some (a, .int _, _) => some a
  | _ => none

/-- A write of an integer through reference local `r`: it must be a valid `&mut` to a live integer
local, and every other reference to that local becomes invalid. -/
def writeDeref (a : AState) (r : Local) : Option AState :=
  if f.inRange r ∧ a.live r ∧ a.init r ∧ f.ty r = .ref .unique then
    match a.refs r with
    | .valid .unique t =>
      if f.inRange t ∧ f.isInt t ∧ a.live t then
        some (((a.invalidate t AState.every (some r)).setInit t true).clearVal t)
      else none
    | _ => none
  else none

/-- The referents a call's reference arguments designate, each with whether it is `&mut`. -/
def argTargets (a : AState) : List CallArg → List (Local × Bool)
  | [] => []
  | .value _ :: rest => argTargets a rest
  | .shared r :: rest =>
    match a.refs r with
    | .valid _ t => (t, false) :: argTargets a rest
    | .invalid => argTargets a rest
  | .unique r :: rest =>
    match a.refs r with
    | .valid _ t => (t, true) :: argTargets a rest
    | .invalid => argTargets a rest

/-- No referent is passed twice when one of the times is `&mut`: a callee is given each `&mut` with
nothing else reaching its referent, as Rust's argument protectors give it. -/
def argsDisjoint (a : AState) (args : List CallArg) : Bool :=
  let ts := argTargets a args
  (List.range ts.length).all fun i => (List.range ts.length).all fun j =>
    i == j || match ts[i]?, ts[j]? with
      | some (t, u), some (t', u') => t != t' || (!u && !u')
      | _, _ => true

/-- A referent a call is given holds a value: the callee reads it as its own initialized local. -/
def targetInit (a : AState) (r : Local) : Bool :=
  match a.refs r with
  | .valid _ t => a.init t
  | .invalid => false

/-- The arguments of a call, left to right: an integer, a read through a `&`, a write through a
`&mut`. -/
def callArgs (a : AState) : List CallArg → Option AState
  | [] => some a
  | .value o :: rest => do
    let a ← f.intOperand a o
    callArgs a rest
  | .shared r :: rest => do
    let a ← f.intOperand a (.copy (.deref r))
    callArgs a rest
  | .unique r :: rest => do
    let a ← f.writeDeref a r
    callArgs a rest

/-- An operand of an operation on `ty`: a constant within its range, or a place of that type. -/
def operandOf (a : AState) (o : Operand) (ty : IntTy) : Option AState :=
  match o with
  | .const n => if ty.holds n then some a else none
  | .copy p =>
    match f.readPlace a p with
    | some (a, .int t, _) => if t = ty then some a else none
    | _ => none

/-- A signed division or remainder cannot overflow when the dividend is a constant other than `min`,
or the divisor is a constant other than `-1`, or a local proven not `-1`. -/
def divOk (a : AState) (op : BinOp) (ty : IntTy) (dividend divisor : Operand) : Bool :=
  match op with
  | .div | .rem =>
    !ty.signed ||
      (match dividend with
       | .const c => ty.wrap c != ty.min
       | .copy _ => false) ||
      (match divisor with
       | .const c => ty.wrap c != -1
       | .copy (.var y) => a.vrange y == .notNegOne
       | .copy (.deref _) => false)
  | _ => true

def rvalue (a : AState) : Rvalue → Option (AState × Ty × RState)
  | .use o => f.operand a o
  | .binop op ty x y => do
    let a ← f.operandOf a x ty
    let a ← f.operandOf a y ty
    if divOk a op ty x y then some (a, .int (op.result ty), .invalid) else none
  | .cast ty o => do
    let a ← f.intOperand a o
    pure (a, .int ty, .invalid)
  | .borrow k x =>
    if f.inRange x ∧ f.isInt x ∧ a.live x ∧ (k = .unique ∨ a.init x) then
      some (a.invalidate x AState.uniques none, .ref k, .valid k x)
    else none
  | .call _ ty args =>
    if argsDisjoint a args then do
      let a ← f.callArgs a args
      pure (a, .int ty, .invalid)
    else none

/-- Whether a value of type `src` may be stored in a local of type `dst`: the same type, so every
value a local holds is in its type's range. -/
def assignable : Ty → Ty → Bool
  | .int t, .int t' => t == t'
  | .ref k, .ref k' => k == k'
  | _, _ => false

/-- Whether the value of `rv`, of type `src`, may be stored in a local of type `dst`. A constant
takes the type of where it is stored, and must be within its range. -/
def storable : Rvalue → Ty → Ty → Bool
  | .use (.const n), _, .int t => t.holds n
  | .use (.const _), _, .ref _ => false
  | _, src, dst => assignable src dst

/-- Value range established for `x` by `rv` evaluated in state `a`. -/
def rvalueVRange (a : AState) (x : Local) : Rvalue → VRange
  | .call _ ty _ => if !ty.signed then .bounded ty.bits else .any
  | .binop op ty _ _ => if !(op.result ty).signed then .bounded (op.result ty).bits else .any
  | .cast dst (.copy (.var y)) =>
    if !dst.signed then .bounded dst.bits
    else match a.vrange y with
      | .bounded b => if b < dst.bits then .notNegOne else .any
      | _ => .any
  | .cast dst (.copy (.deref r)) =>
    if !dst.signed then .bounded dst.bits
    else match a.refs r with
      | .valid _ t =>
        match a.vrange t with
        | .bounded b => if b < dst.bits then .notNegOne else .any
        | _ => .any
      | _ => .any
  | .cast dst _ => if !dst.signed then .bounded dst.bits else .any
  | .use (.const c) =>
    match f.ty x with
    | .int ty =>
      if !ty.signed && ty.holds c then .bounded ty.bits
      else if ty.wrap c != -1 then .notNegOne
      else .any
    | _ => .any
  | .use (.copy (.var y)) =>
    if y == x then .any
    else match f.ty x, f.ty y with
      | .int tx, .int ty => if tx == ty then a.vrange y else .any
      | _, _ => .any
  | .use (.copy (.deref r)) =>
    match a.refs r with
    | .valid _ t =>
      if t == x then .any
      else match f.ty x, f.ty t with
        | .int tx, .int ty => if tx == ty then a.vrange t else .any
        | _, _ => .any
    | _ => .any
  | _ => .any

/-- Branch guard established for `x` by `rv` evaluated in state `a`. -/
def rvalueGuard (a : AState) (x : Local) : Rvalue → Guard
  | .use (.copy (.var y)) =>
    match a.guards y with
    | .notNegOne t s => if t == x then .none else .notNegOne t s
    | .none => .none
  | .binop .le ty (.copy (.var y)) (.const c) =>
    if y != x && ty.signed && ty.wrap c ≥ -1 then .notNegOne y false else .none
  | .binop .lt ty (.copy (.var y)) (.const c) =>
    if y != x && ty.signed && ty.wrap c ≥ 0 then .notNegOne y false else .none
  | .binop .lt ty (.const c) (.copy (.var y)) =>
    if y != x && ty.signed && ty.wrap c ≥ -1 then .notNegOne y true else .none
  | .binop .le ty (.const c) (.copy (.var y)) =>
    if y != x && ty.signed && ty.wrap c ≥ 0 then .notNegOne y true else .none
  | .binop .eq ty (.copy (.var y)) (.const c) =>
    if y != x && ty.wrap c == -1 then .notNegOne y false else .none
  | .binop .ne ty (.copy (.var y)) (.const c) =>
    if y != x && ty.wrap c == -1 then .notNegOne y true else .none
  | _ => .none

def stmt (a : AState) : Stmt → Option AState
  | .assign (.var x) rv => do
    let (a1, ty, r) ← f.rvalue a rv
    if f.inRange x ∧ a1.live x ∧ storable rv ty (f.ty x) then
      let vr := f.rvalueVRange a1 x rv
      let gd := rvalueGuard a1 x rv
      some ((((((a1.invalidate x AState.every none).setInit x true).setRef x r).clearVal x).setVRange x vr).setGuard x gd)
    else none
  | .assign (.deref r) rv => do
    let (a, ty, _) ← f.rvalue a rv
    if f.inRange r ∧ a.live r ∧ a.init r ∧ f.ty r = .ref .unique ∧ ty.intTy.isSome then
      match a.refs r with
      | .valid .unique t =>
        if f.inRange t ∧ f.isInt t ∧ a.live t ∧ storable rv ty (f.ty t) then
          some (((a.invalidate t AState.every (some r)).setInit t true).clearVal t)
        else none
      | _ => none
    else none
  | .live x =>
    if f.inRange x then
      some ((((a.invalidate x AState.every none).setLive x true).setInit x false).clearVal x)
    else none
  | .dead x =>
    if f.inRange x then
      some ((((a.invalidate x AState.every none).setLive x false).setInit x false).clearVal x)
    else none

def stmts (a : AState) : List Stmt → Option AState
  | [] => some a
  | s :: rest => do
    let a ← f.stmt a s
    stmts a rest

/-- The successors of a terminator with the state that flows into each, or `none` when the
terminator is rejected. A return has none. -/
def terminator (a : AState) : Terminator → Option (List (Label × AState))
  | .goto l => some [(l, a)]
  | .branch c yes no => do
    let a ← f.intOperand a c
    match c with
    | .copy (.var cv) =>
      match a.guards cv with
      | .notNegOne y true => pure [(yes, a.setVRange y .notNegOne), (no, a)]
      | .notNegOne y false => pure [(yes, a), (no, a.setVRange y .notNegOne)]
      | .none => pure [(yes, a), (no, a)]
    | _ => pure [(yes, a), (no, a)]
  | .ret o => do
    let _ ← f.intOperand a o
    pure []
  | .unreachable => none

/-- `a` implies `b` on the function's locals: everything `b` claims, `a` claims too. -/
def implies (a b : AState) : Bool :=
  (List.range f.locals.length).all fun x =>
    (!b.live x || a.live x) && (!b.init x || a.init x) &&
      (match b.refs x with
       | .valid k t => a.refs x == .valid k t
       | .invalid => true) &&
      (match b.vrange x with
       | .any => true
       | vr => a.vrange x == vr) &&
      (match b.guards x with
       | .none => true
       | gd => a.guards x == gd)

/-- What the checker knows on entry: every local live, the parameters initialized. -/
def entryState : AState :=
  { live := fun _ => true
    init := fun x => decide (x < f.params)
    refs := fun _ => .invalid
    vrange := fun x =>
      if x < f.params then
        match f.ty x with
        | .int ty => if !ty.signed then .bounded ty.bits else .any
        | _ => .any
      else .any
    guards := fun _ => .none }

/-- Whether `cert`, a state for the entry of each reachable block, is a solution. -/
def verify (cert : List (Option AState)) : Bool :=
  0 < f.blocks.length &&
  f.params ≤ f.locals.length &&
  (List.range f.params).all (fun x => (f.ty x).intTy.isSome) &&
  match cert[0]? with
  | some (some a0) =>
    f.implies f.entryState a0 &&
    (List.range f.blocks.length).all fun b =>
      match cert[b]?, f.blocks[b]? with
      | some (some a), some blk =>
        match f.stmts a blk.stmts with
        | some out =>
          match f.terminator out blk.term with
          | some succs =>
            succs.all fun (l, s) =>
              match cert[l]? with
              | some (some target) => decide (l < f.blocks.length) && f.implies s target
              | _ => false
          | none => false
        | none => false
      | some none, _ => true
      | _, _ => false
  | _ => false

/-- `a` as tables over the function's locals, so a state's facts are read in constant time however
many joins and statements built it. A local past the tables is dead, uninitialized and holds no
valid reference, which the checker never asks of it. -/
def _root_.TbcCore.AState.table (n : Nat) (a : AState) : AState :=
  let live := Array.ofFn (n := n) fun i => a.live i
  let init := Array.ofFn (n := n) fun i => a.init i
  let refs := Array.ofFn (n := n) fun i => a.refs i
  let vrange := Array.ofFn (n := n) fun i => a.vrange i
  let guards := Array.ofFn (n := n) fun i => a.guards i
  { live := fun x => live.getD x false
    init := fun x => init.getD x false
    refs := fun x => refs.getD x .invalid
    vrange := fun x => vrange.getD x .any
    guards := fun x => guards.getD x .none }

/-- The join of two states: what both claim. -/
def _root_.TbcCore.AState.join (a b : AState) : AState :=
  { live := fun x => a.live x && b.live x
    init := fun x => a.init x && b.init x
    refs := fun x => if a.refs x = b.refs x then a.refs x else .invalid
    vrange := fun x => if a.vrange x = b.vrange x then a.vrange x else .any
    guards := fun x => if a.guards x = b.guards x then a.guards x else .none }

def _root_.TbcCore.AState.joinInto (a : Option AState) (b : AState) : Option AState :=
  match a with
  | some a => some (a.join b)
  | none => some b

/-- One round of the analysis: every reached block passes its state on to its successors. -/
def round (cert : List (Option AState)) : List (Option AState) :=
  (List.range f.blocks.length).foldl (fun acc b =>
    match acc[b]?, f.blocks[b]? with
    | some (some a), some blk =>
      match f.stmts a blk.stmts with
      | some out =>
        match f.terminator out blk.term with
        | some succs =>
          succs.foldl (fun acc (l, s) => acc.set l ((AState.joinInto acc[l]?.join s).map (·.table f.locals.length))) acc
        | none => acc
      | none => acc
    | _, _ => acc) cert

def same (a b : List (Option AState)) : Bool :=
  a.length == b.length && (List.range a.length).all fun i =>
    match a[i]?.join, b[i]?.join with
    | some x, some y => f.implies x y && f.implies y x
    | none, none => true
    | _, _ => false

/-- The analysis: rounds from the entry state until nothing changes. Each local's facts only
weaken, so the rounds are bounded by the facts there are to lose. -/
def analyze : List (Option AState) :=
  let start := (List.replicate f.blocks.length (none : Option AState)).set 0 (some f.entryState)
  let fuel := (f.blocks.length + 1) * (3 * f.locals.length + 2)
  go fuel start
where
  go : Nat → List (Option AState) → List (Option AState)
    | 0, cert => cert
    | n + 1, cert =>
      let next := f.round cert
      if f.same next cert then cert else go n next

/-- The checker: the analysis, and its result verified. -/
def check : Bool := f.verify f.analyze

end Func

end TbcCore
