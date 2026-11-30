/-!
# Data-race freedom of the `Send` and `Sync` discipline

A model of structured spawn and join, without types or executions: a main thread spawns its
children, makes the accesses `during` while they run, and joins them. Each access reads or writes a
location, which is atomic or plain. What the main thread does before the spawn and after the join is
ordered with every child, as `thread::spawn` and `join` order it, so it cannot race and is left out.
What is concurrent: `during` and each child, and any two children. A data race is two concurrent
accesses to the same plain location, one of them a write.

The discipline: each child is given the locations it takes, `moved`, as values moved into a Rust
closure are, and may read the locations that are `shared`, as a `&T` of a `Sync` `T`; the children's
moved locations are disjoint, the main thread touches none of them while they run, and no one
writes a shared location while they run, as a `&T` freezes it. Atomics are `Sync` and anyone may
access them. A type is `Send` when every location it reaches can be moved: `Rc`'s count is a plain
location its every clone writes, so moving one clone to a child while the main thread keeps another
is a race this checker rejects, as Rust rejects `Rc: Send`.

`accepts p = true → raceFree p`: a program the checker accepts has no pair of concurrent accesses
that race. The theorem is about a partition of ownership: it has no notion of `Send` or `Sync` types,
which the model replaces by the locations they reach, and it leaves out detached threads, nested
spawns, transfers of ownership after the spawn, mutexes, orderings other than sequential
consistency, and interior mutability behind a `&T`.

`TbcConc.Typed.raceFree` supersedes it: types whose `Send` and `Sync` are computed structurally, an
executable interleaving semantics, a type checker, and the theorem over every reachable state. This
file is kept as the untyped sketch of the same partition, which `docs/rust-parity.md` cites.
-/

namespace TbcConc

abbrev Loc := Nat

inductive Op where
  | read
  | write
  deriving DecidableEq, Repr

structure Access where
  op : Op
  loc : Loc
  deriving DecidableEq, Repr

structure Child where
  body : List Access
  /-- The plain locations moved into the child. -/
  moved : List Loc

structure Program where
  /-- Whether a location is atomic. -/
  atomic : Loc → Bool
  during : List Access
  children : List Child
  /-- The plain locations every child may read and no one writes while they run. -/
  shared : List Loc

/-- Two accesses conflict when they reach the same plain location and one writes. -/
def conflict (atomic : Loc → Bool) (a b : Access) : Prop :=
  a.loc = b.loc ∧ atomic a.loc = false ∧ (a.op = .write ∨ b.op = .write)

/-- Two concurrent accesses that conflict: `during` against a child, or two children. -/
def Race (p : Program) : Prop :=
  (∃ c ∈ p.children, ∃ a ∈ p.during, ∃ b ∈ c.body, conflict p.atomic a b) ∨
  (∃ i j : Nat, i ≠ j ∧ ∃ ci cj : Child, p.children[i]? = some ci ∧ p.children[j]? = some cj ∧
    ∃ a ∈ ci.body, ∃ b ∈ cj.body, conflict p.atomic a b)

def raceFree (p : Program) : Prop := ¬ Race p

/-- A child's access the discipline allows: an atomic, a moved location, or a read of a shared one. -/
def childOk (p : Program) (c : Child) (a : Access) : Bool :=
  p.atomic a.loc || c.moved.contains a.loc || (a.op == .read && p.shared.contains a.loc)

/-- A main-thread access while the children run: an atomic, or a plain location no child took,
written only if no child may read it. -/
def duringOk (p : Program) (a : Access) : Bool :=
  p.atomic a.loc ||
    (p.children.all (fun c => !c.moved.contains a.loc) && (a.op == .read || !p.shared.contains a.loc))

/-- The children's moved locations are disjoint, and none is shared. -/
def disjoint (p : Program) : Bool :=
  (List.range p.children.length).all fun i =>
    (List.range p.children.length).all fun j =>
      i == j || match p.children[i]?, p.children[j]? with
        | some ci, some cj => ci.moved.all fun l => !cj.moved.contains l
        | _, _ => true

def sharedFree (p : Program) : Bool :=
  p.children.all fun c => c.moved.all fun l => !p.shared.contains l

/-- The checker. -/
def accepts (p : Program) : Bool :=
  p.children.all (fun c => c.body.all (childOk p c)) && p.during.all (duringOk p) && disjoint p && sharedFree p

theorem childOk_cases {p : Program} {c : Child} {a : Access} (h : childOk p c a = true) :
    p.atomic a.loc = true ∨ a.loc ∈ c.moved ∨ (a.op = .read ∧ a.loc ∈ p.shared) := by
  unfold childOk at h
  cases hat : p.atomic a.loc <;> cases hm : c.moved.contains a.loc <;> cases hop : a.op <;>
    cases hs : p.shared.contains a.loc <;> simp_all [List.contains_iff_mem]

theorem duringOk_cases {p : Program} {a : Access} (h : duringOk p a = true) :
    p.atomic a.loc = true ∨ ((∀ c ∈ p.children, a.loc ∉ c.moved) ∧ (a.op = .read ∨ a.loc ∉ p.shared)) := by
  unfold duringOk at h
  cases hat : p.atomic a.loc
  · right
    simp only [hat, Bool.false_or, Bool.and_eq_true, List.all_eq_true, Bool.not_eq_true'] at h
    obtain ⟨hc, hw⟩ := h
    refine ⟨fun c mc hm => ?_, ?_⟩
    · have := hc c mc
      rw [show c.moved.contains a.loc = true from List.contains_iff_mem.mpr hm] at this
      cases this
    · cases hop : a.op
      · exact Or.inl rfl
      · right
        intro hm
        rw [hop] at hw
        simp only [beq_self_eq_true, Bool.true_or, Bool.or_eq_true] at hw
        rcases hw with hw | hw
        · cases hw
        · rw [show p.shared.contains a.loc = true from List.contains_iff_mem.mpr hm] at hw; cases hw
  · exact Or.inl rfl

theorem disjoint_spec {p : Program} (h : disjoint p = true) {i j : Nat} (hij : i ≠ j) {ci cj : Child}
    (hi : p.children[i]? = some ci) (hj : p.children[j]? = some cj) : ∀ l ∈ ci.moved, l ∉ cj.moved := by
  intro l hl hl'
  have hin : i < p.children.length := (List.getElem?_eq_some_iff.mp hi).1
  have hjn : j < p.children.length := (List.getElem?_eq_some_iff.mp hj).1
  unfold disjoint at h
  simp only [List.all_eq_true, List.mem_range] at h
  have := h i hin j hjn
  rw [hi, hj] at this
  simp only [Bool.or_eq_true, beq_iff_eq, hij, false_or, List.all_eq_true, Bool.not_eq_true'] at this
  have := this l hl
  rw [show cj.moved.contains l = true from List.contains_iff_mem.mpr hl'] at this
  cases this

theorem sharedFree_spec {p : Program} (h : sharedFree p = true) {c : Child} (hc : c ∈ p.children) :
    ∀ l ∈ c.moved, l ∉ p.shared := by
  intro l hl hs
  unfold sharedFree at h
  simp only [List.all_eq_true, Bool.not_eq_true'] at h
  have := h c hc l hl
  rw [show p.shared.contains l = true from List.contains_iff_mem.mpr hs] at this
  cases this

theorem accepts_raceFree (p : Program) (h : accepts p = true) : raceFree p := by
  simp only [accepts, Bool.and_eq_true, List.all_eq_true] at h
  obtain ⟨⟨⟨hchild, hduring⟩, hdis⟩, hsh⟩ := h
  rintro (⟨c, hc, a, ha, b, hb, hl, hat, hw⟩ | ⟨i, j, hij, ci, cj, hi, hj, a, ha, b, hb, hl, hat, hw⟩)
  · -- `during` against a child.
    rcases duringOk_cases (hduring a ha) with h1 | ⟨hnot, hro⟩
    · rw [h1] at hat; cases hat
    · rcases childOk_cases (hchild c hc b hb) with h2 | h2 | ⟨hread, hshared⟩
      · rw [hl] at hat; rw [h2] at hat; cases hat
      · exact hnot c hc (hl ▸ h2)
      · rcases hw with hwa | hwb
        · rcases hro with hra | hrs
          · rw [hwa] at hra; cases hra
          · exact hrs (hl ▸ hshared)
        · rw [hwb] at hread; cases hread
  · -- Two children.
    have hci := List.mem_of_getElem? hi
    have hcj := List.mem_of_getElem? hj
    rcases childOk_cases (hchild ci hci a ha) with h1 | h1 | ⟨ra, sa⟩
    · rw [h1] at hat; cases hat
    · rcases childOk_cases (hchild cj hcj b hb) with h2 | h2 | ⟨rb, sb⟩
      · rw [hl] at hat; rw [h2] at hat; cases hat
      · exact disjoint_spec hdis hij hi hj a.loc h1 (hl ▸ h2)
      · exact sharedFree_spec hsh hci a.loc h1 (hl ▸ sb)
    · rcases childOk_cases (hchild cj hcj b hb) with h2 | h2 | ⟨rb, sb⟩
      · rw [hl] at hat; rw [h2] at hat; cases hat
      · exact sharedFree_spec hsh hcj b.loc h2 (hl ▸ sa)
      · rcases hw with hwa | hwb
        · rw [hwa] at ra; cases ra
        · rw [hwb] at rb; cases rb

/-! ## Why `Rc` is not `Send`

Two clones of an `Rc` reach one plain count, which each clone's drop writes. Moving one clone to a
child while the main thread drops the other is a race, and the checker rejects the program whatever
it says the child takes: the count would have to be moved, and the main thread writes it. -/

def rcClone : Program :=
  { atomic := fun _ => false
    during := [⟨.write, 0⟩]
    children := [⟨[⟨.write, 0⟩], [0]⟩]
    shared := [] }

example : Race rcClone := by
  let w : Access := { op := .write, loc := 0 }
  let c : Child := { body := [w], moved := [0] }
  exact Or.inl ⟨c, List.mem_singleton.mpr rfl, w, List.mem_singleton.mpr rfl, w, List.mem_singleton.mpr rfl,
    rfl, rfl, Or.inl rfl⟩

example : accepts rcClone = false := by decide

/-- `Arc`'s count is atomic: the same program is accepted, and race free. -/
def arcClone : Program := { rcClone with atomic := fun _ => true, children := [⟨[⟨.write, 0⟩], []⟩] }

example : accepts arcClone = true := by decide

end TbcConc
