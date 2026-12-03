/-!
# A typed concurrent language with `Send` and `Sync`

The model of `TbcConc.Typed.raceFree`: types whose auto traits are computed structurally, as Rust
computes them; a small concurrent language with an executable small-step semantics over a pool of
threads that interleave; and a type checker whose rule at a thread boundary is the one tbc checks,
that what a spawned closure captures is `Send`.

## Types

`int` is plain data, `atomic` an atomic integer, `cell T` a `Cell<T>`, `mutex T` a `Mutex<T>`,
`arc T` an `Arc<T>`, `rc T` an `Rc<T>`, `ref T` a `&T`. `Ty.traits` gives `(Send, Sync)`:

- `int` and `atomic` are both.
- `cell T` is `Send` when `T` is, and never `Sync`.
- `mutex T` is `Send` and `Sync` when `T` is `Send`.
- `arc T` is `Send` and `Sync` when `T` is both.
- `rc T` is neither.
- `ref T` is `Send` and `Sync` when `T` is `Sync`.

## Values and the heap

Each type has one component at most, so a value is a chain: `alloc` lays a type out on fresh
locations, one for each `int`, `atomic`, `mutex` (its lock), `arc` and `rc` (their counts). The
heap maps a location to a cell: a plain integer, an atomic one, or a lock, which records its holder
(`0` when free, `t + 1` when thread `t` holds it) and the layout of what it guards, which `lock`
hands to the guard. `arc`'s count is atomic, `rc`'s is plain: cloning or dropping an `rc` writes it
with a plain access. Memory is never freed.

## Statements

A thread has its own variables, numbered, each empty or holding a slot: a value, a guard of a held
mutex, or the handle of a spawned thread. A statement names a variable and a path, the number of
components to go through from it (through a `cell`, an `arc`, an `rc`, a `ref` or a guard, not
through a `mutex`, which is reached only by locking it):

- `new x T`: a fresh `T` in `x`.
- `read x k`, `write x k n`: a plain access to the `int` at the end of the path.
- `fetchAdd x k n`: an atomic access.
- `lock g x k`: waits for the mutex at the end of the path to be free, takes it and puts its guard in
  `g`. `unlock g` frees it.
- `clone y x k`: clones the `arc` or `rc` at the end of the path into `y`. `drop x` empties `x`; it
  decrements a count only when `x` holds an `arc` or an `rc` itself, at the root. One nested in what
  `x` holds, as in a `cell (rc int)`, keeps its count, and dropping a `&` to an `arc` touches none.
- `deref y x k`: a `&` to what is at the end of the path, in `y`; the path must be shared.
- `spawn h f caps`: starts a thread running the closure `f`, whose variables `0, 1, ...` are the
  variables `caps` of the spawner, moved: the spawner loses them, and gets the handle in `h`.
- `join h`: waits for the thread of `h` to finish.

`step p s t` runs one statement of thread `t` and returns the plain access it made, if any. A data
race is a state where two threads each have an enabled step that makes a plain access to the same
location, one of them a write. Atomic accesses are not plain; an access under a held mutex is plain,
and the mutex is what keeps it from racing.

## The type checker

`checkStmt` follows the variables' types through straight-line code. Only an owned path writes an
`int`: through an `arc`, an `rc` or a `&` a path is shared, and only a `cell` reached through one
writes again, as `Cell::set` does through `&Cell`. `deref` takes a `&` only through a shared path, so
a `&` never aliases what its thread owns. At `spawn`, every capture must be `Send`; a guard is not.

Captured values are moved, and a `&` can only point into an `arc` or an `rc`, or at a fresh value
that `new` of a `&T` leaks, as `Box::leak` does; memory is never freed. No `&` reaches a thread's
variables, so lifetimes and `'static` are not modeled: the model has tbc's rule as it stands, where a
sent value may not borrow from the spawner, and not scoped threads.
-/

namespace TbcConc.Typed


inductive Ty where
  | int
  | atomic
  | cell (t : Ty)
  | mutex (t : Ty)
  | arc (t : Ty)
  | rc (t : Ty)
  | ref (t : Ty)
  deriving DecidableEq, Repr

/-- `(Send, Sync)`. -/
def Ty.traits : Ty → Bool × Bool
  | .int => (true, true)
  | .atomic => (true, true)
  | .cell t => (t.traits.1, false)
  | .mutex t => (t.traits.1, t.traits.1)
  | .arc t => (t.traits.1 && t.traits.2, t.traits.1 && t.traits.2)
  | .rc _ => (false, false)
  | .ref t => (t.traits.2, t.traits.2)

def Ty.send (t : Ty) : Bool := t.traits.1

def Ty.sync (t : Ty) : Bool := t.traits.2

/-- How a path reaches a component: owned, through a `cell` that is reached shared (`interior`), or
shared. -/
inductive Mode where
  | own
  | interior
  | shared
  deriving DecidableEq, Repr

/-- The mode inside a `cell`: owned stays owned, a shared `cell` is written through. -/
def Mode.cell : Mode → Mode
  | .own => .own
  | _ => .interior

/-- The component `k` steps down from a `t` reached in mode `m`, and the mode it is reached in. -/
def Ty.at : Ty → Mode → Nat → Option (Ty × Mode)
  | t, m, 0 => some (t, m)
  | .cell t, m, k + 1 => t.at m.cell k
  | .arc t, _, k + 1 => t.at .shared k
  | .rc t, _, k + 1 => t.at .shared k
  | .ref t, _, k + 1 => t.at .shared k
  | _, _, _ + 1 => none

def Ty.size : Ty → Nat
  | .int => 1
  | .atomic => 1
  | .cell t => t.size
  | .mutex t => t.size + 1
  | .arc t => t.size + 1
  | .rc t => t.size + 1
  | .ref t => t.size

inductive Val where
  | int (l : Nat)
  | atomic (l : Nat)
  | cell (v : Val)
  | mutex (f : Nat) (v : Val)
  | arc (c : Nat) (v : Val)
  | rc (c : Nat) (v : Val)
  | ref (v : Val)
  deriving DecidableEq, Repr

def Val.ty : Val → Ty
  | .int _ => .int
  | .atomic _ => .atomic
  | .cell v => .cell v.ty
  | .mutex _ v => .mutex v.ty
  | .arc _ v => .arc v.ty
  | .rc _ v => .rc v.ty
  | .ref v => .ref v.ty

/-- `Ty.at` over a value: the path the semantics follows. -/
def Val.at : Val → Mode → Nat → Option (Val × Mode)
  | v, m, 0 => some (v, m)
  | .cell v, m, k + 1 => v.at m.cell k
  | .arc _ v, _, k + 1 => v.at .shared k
  | .rc _ v, _, k + 1 => v.at .shared k
  | .ref v, _, k + 1 => v.at .shared k
  | _, _, _ + 1 => none

/-- A fresh `t` on the locations from `n`. -/
def alloc : Ty → Nat → Val
  | .int, n => .int n
  | .atomic, n => .atomic n
  | .cell t, n => .cell (alloc t n)
  | .mutex t, n => .mutex n (alloc t (n + 1))
  | .arc t, n => .arc n (alloc t (n + 1))
  | .rc t, n => .rc n (alloc t (n + 1))
  | .ref t, n => .ref (alloc t n)

/-- A guard is a slot of its own, not a value: it cannot be put in a type. -/
inductive Slot where
  | val (v : Val)
  | guard (f : Nat) (v : Val)
  | handle (t : Nat)
  deriving DecidableEq, Repr

/-- The component `k` steps down from a variable: a guard starts at what it guards, owned. -/
def Slot.path : Slot → Nat → Option (Val × Mode)
  | .val v, k => v.at .own k
  | .guard _ v, k => v.at .own k
  | .handle _, _ => none

inductive STy where
  | val (t : Ty)
  | guard (t : Ty)
  | handle
  deriving DecidableEq, Repr

def Slot.ty : Slot → STy
  | .val v => .val v.ty
  | .guard _ v => .guard v.ty
  | .handle _ => .handle

def STy.path : STy → Nat → Option (Ty × Mode)
  | .val t, k => t.at .own k
  | .guard t, k => t.at .own k
  | .handle, _ => none

/-- What a closure may capture: a `Send` value or a handle, as `JoinHandle` is `Send`; a guard is
not, as `MutexGuard` is not. -/
def STy.send : STy → Bool
  | .val t => t.send
  | .guard _ => false
  | .handle => true

inductive Cell where
  | free
  | plain (n : Nat)
  | atom (n : Nat)
  /-- A lock: `holder` is `0` when free and `t + 1` when thread `t` holds it. -/
  | mutex (holder : Nat) (payload : Val)
  deriving DecidableEq, Repr

/-- The cells a fresh value starts with: integers and atomics at `0`, counts at `1`, locks free. -/
def Val.init : Val → Nat → Option Cell
  | .int l, x => if x = l then some (.plain 0) else none
  | .atomic l, x => if x = l then some (.atom 0) else none
  | .cell v, x => v.init x
  | .mutex f v, x => if x = f then some (.mutex 0 v) else v.init x
  | .arc c v, x => if x = c then some (.atom 1) else v.init x
  | .rc c v, x => if x = c then some (.plain 1) else v.init x
  | .ref v, x => v.init x

inductive Stmt where
  | new (x : Nat) (t : Ty)
  | read (x k : Nat)
  | write (x k n : Nat)
  | fetchAdd (x k n : Nat)
  | lock (g x k : Nat)
  | unlock (g : Nat)
  | clone (y x k : Nat)
  | drop (x : Nat)
  | deref (y x k : Nat)
  | spawn (h f : Nat) (caps : List Nat)
  | join (h : Nat)
  deriving Repr

/-- A closure: the types of its captures, which are its variables `0, 1, ...`, and its body. -/
structure Fn where
  params : List STy
  body : List Stmt

structure Program where
  main : List Stmt
  fns : List Fn

structure Thread where
  code : List Stmt
  slots : Nat → Option Slot

def Thread.empty : Thread := ⟨[], fun _ => none⟩

structure State where
  threads : Nat → Thread
  /-- Threads `0` to `count - 1` have been started. -/
  count : Nat
  heap : Nat → Cell
  /-- The first location never allocated. -/
  next : Nat

def upd {α : Type} (f : Nat → α) (x : Nat) (v : α) : Nat → α := fun y => if y = x then v else f y

def State.setCode (s : State) (t : Nat) (c : List Stmt) : State :=
  { s with threads := upd s.threads t { s.threads t with code := c } }

def State.setSlot (s : State) (t x : Nat) (o : Option Slot) : State :=
  { s with threads := upd s.threads t { s.threads t with slots := upd (s.threads t).slots x o } }

def State.setHeap (s : State) (l : Nat) (c : Cell) : State := { s with heap := upd s.heap l c }

def State.initial (p : Program) : State :=
  { threads := upd (fun _ => Thread.empty) 0 ⟨p.main, fun _ => none⟩, count := 1
    heap := fun _ => .free, next := 0 }

/-- A plain access. -/
structure Access where
  loc : Nat
  write : Bool
  deriving DecidableEq, Repr

/-- One statement of thread `t`, and the plain access it makes. `none` when the thread has finished,
waits (on a held lock, or on a thread it joins) or is stuck. -/
def step (p : Program) (s : State) (t : Nat) : Option (State × Option Access) :=
  match (s.threads t).code with
  | [] => none
  | c :: rest =>
    let s0 := s.setCode t rest
    let slots := (s.threads t).slots
    let path (x k : Nat) : Option (Val × Mode) := (slots x).bind (·.path k)
    match c with
    | .new x ty =>
      let v := alloc ty s.next
      some ({ s0.setSlot t x (some (.val v)) with
              heap := fun l => (v.init l).getD (s.heap l), next := s.next + ty.size }, none)
    | .read x k =>
      match path x k with
      | some (.int l, _) => some (s0, some ⟨l, false⟩)
      | _ => none
    | .write x k n =>
      match path x k with
      | some (.int l, _) =>
        match s.heap l with
        | .plain _ => some (s0.setHeap l (.plain n), some ⟨l, true⟩)
        | _ => none
      | _ => none
    | .fetchAdd x k n =>
      match path x k with
      | some (.atomic l, _) =>
        match s.heap l with
        | .atom a => some (s0.setHeap l (.atom (a + n)), none)
        | _ => none
      | _ => none
    | .lock g x k =>
      match path x k with
      | some (.mutex f _, _) =>
        match s.heap f with
        | .mutex 0 w => some ((s0.setHeap f (.mutex (t + 1) w)).setSlot t g (some (.guard f w)), none)
        | _ => none
      | _ => none
    | .unlock g =>
      match slots g with
      | some (.guard f _) =>
        match s.heap f with
        | .mutex _ w => some ((s0.setHeap f (.mutex 0 w)).setSlot t g none, none)
        | _ => none
      | _ => none
    | .clone y x k =>
      match path x k with
      | some (.arc c w, _) =>
        match s.heap c with
        | .atom n => some ((s0.setHeap c (.atom (n + 1))).setSlot t y (some (.val (.arc c w))), none)
        | _ => none
      | some (.rc c w, _) =>
        match s.heap c with
        | .plain n => some ((s0.setHeap c (.plain (n + 1))).setSlot t y (some (.val (.rc c w))),
                           some ⟨c, true⟩)
        | _ => none
      | _ => none
    | .drop x =>
      match slots x with
      | some (.val (.arc c _)) =>
        match s.heap c with
        | .atom n => some ((s0.setHeap c (.atom (n - 1))).setSlot t x none, none)
        | _ => none
      | some (.val (.rc c _)) =>
        match s.heap c with
        | .plain n => some ((s0.setHeap c (.plain (n - 1))).setSlot t x none, some ⟨c, true⟩)
        | _ => none
      | some _ => some (s0.setSlot t x none, none)
      | none => none
    | .deref y x k =>
      match path x k with
      | some (w, _) => some (s0.setSlot t y (some (.val (.ref w))), none)
      | none => none
    | .spawn h fi caps =>
      match p.fns[fi]? with
      | some fn =>
        let child : Thread := ⟨fn.body, fun i => (caps[i]?).bind slots⟩
        let parent : Thread :=
          ⟨rest, upd (fun y => if caps.contains y then none else slots y) h (some (.handle s.count))⟩
        some ({ s with threads := upd (upd s.threads t parent) s.count child, count := s.count + 1 }, none)
      | none => none
    | .join h =>
      match slots h with
      | some (.handle c) => if (s.threads c).code.isEmpty then some (s0.setSlot t h none, none) else none
      | _ => none

inductive Reach (p : Program) : State → Prop
  | init : Reach p (State.initial p)
  | step {s s' : State} {t : Nat} {a : Option Access} : Reach p s → step p s t = some (s', a) → Reach p s'

/-- Two distinct threads each have an enabled step that makes a plain access to the same location,
one of them a write. -/
def Race (p : Program) (s : State) : Prop :=
  ∃ i j a b s₁ s₂, i ≠ j ∧ step p s i = some (s₁, some a) ∧ step p s j = some (s₂, some b) ∧
    a.loc = b.loc ∧ (a.write = true ∨ b.write = true)

/-! ## The type checker -/

abbrev Ctx := Nat → Option STy

def Ctx.path (Γ : Ctx) (x k : Nat) : Option (Ty × Mode) := (Γ x).bind (·.path k)

def nodup : List Nat → Bool
  | [] => true
  | x :: xs => !xs.contains x && nodup xs

def checkStmt (p : Program) (Γ : Ctx) : Stmt → Option Ctx
  | .new x t => if Γ x = none then some (upd Γ x (some (.val t))) else none
  | .read x k =>
    match Γ.path x k with
    | some (.int, _) => some Γ
    | _ => none
  | .write x k _ =>
    match Γ.path x k with
    | some (.int, .own) => some Γ
    | some (.int, .interior) => some Γ
    | _ => none
  | .fetchAdd x k _ =>
    match Γ.path x k with
    | some (.atomic, _) => some Γ
    | _ => none
  | .lock g x k =>
    match Γ.path x k with
    | some (.mutex u, _) => if Γ g = none then some (upd Γ g (some (.guard u))) else none
    | _ => none
  | .unlock g =>
    match Γ g with
    | some (.guard _) => some (upd Γ g none)
    | _ => none
  | .clone y x k =>
    match Γ.path x k with
    | some (.arc u, _) => if Γ y = none then some (upd Γ y (some (.val (.arc u)))) else none
    | some (.rc u, _) => if Γ y = none then some (upd Γ y (some (.val (.rc u)))) else none
    | _ => none
  | .drop x =>
    match Γ x with
    | some (.val _) => some (upd Γ x none)
    | _ => none
  | .deref y x k =>
    match Γ.path x k with
    | some (u, .shared) => if Γ y = none then some (upd Γ y (some (.val (.ref u)))) else none
    | _ => none
  | .spawn h fi caps =>
    match p.fns[fi]? with
    | some fn =>
      if Γ h = none ∧ caps.map Γ = fn.params.map some ∧ fn.params.all STy.send = true ∧
          nodup caps = true ∧ caps.contains h = false then
        some (upd (fun y => if caps.contains y then none else Γ y) h (some .handle))
      else none
    | none => none
  | .join h =>
    match Γ h with
    | some .handle => some (upd Γ h none)
    | _ => none

def checkBlock (p : Program) : Ctx → List Stmt → Option Ctx
  | Γ, [] => some Γ
  | Γ, c :: cs => (checkStmt p Γ c).bind fun Γ' => checkBlock p Γ' cs

def Fn.ctx (fn : Fn) : Ctx := fun i => fn.params[i]?

def Program.wellTyped (p : Program) : Bool :=
  (checkBlock p (fun _ => none) p.main).isSome && p.fns.all fun fn => (checkBlock p fn.ctx fn.body).isSome

end TbcConc.Typed
