import TbcCore.Checker

/-!
# Soundness of the checker

The theorem: a function the checker accepts never reaches undefined behavior, from any arguments
and for any number of steps (`Func.check_sound`).

The proof is a simulation. `Inv f a m` says that what the checker knows (`a`) holds of the
concrete memory (`m`): a local it calls initialized holds a value of its kind (an integer or a
pointer; the integer's range is the semantics' and the checker's, not the invariant's), a reference it calls
valid holds a pointer whose tag still has a permission of its kind, every live allocation's root is
active, and every tag in use is below the next fresh one. Each statement the checker accepts runs
without undefined behavior from a memory where `Inv` holds, and leaves one where it holds of the
state the checker computed next (`exec_sound`). Terminators do the same inside `Func.step_safe`, and
the states the checker verified at the entry of each block are implied by what flows into them,
which `Inv` survives (`Inv.weaken`).

The heart is `Inv.access`: an access through a tag does to every other tag of the allocation what
Tree Borrows says, and the checker's invalidation throws away every reference whose permission
that could have made unusable, and possibly more.
-/

namespace TbcCore

/-! ## A Hoare logic for `Res` -/

/-- `r` is not undefined behavior, and a value it yields satisfies `P`. A trap is allowed. -/
def Res.Good {α : Type} (r : Res α) (P : α → Prop) : Prop :=
  match r with
  | .ok a => P a
  | .trap => True
  | .ub => False

theorem Res.Good.bind {α β : Type} {x : Res α} {f : α → Res β} {Q : β → Prop}
    (h : x.Good fun a => (f a).Good Q) : (x >>= f).Good Q := by
  cases x <;> simp_all [Res.Good]

theorem Res.Good.pure {α : Type} {a : α} {P : α → Prop} (h : P a) : (Pure.pure a : Res α).Good P := h

theorem Res.Good.ofOption {α : Type} {o : Option α} {P : α → Prop} (h : ∃ a, o = some a ∧ P a) :
    (Res.ofOption o).Good P := by
  obtain ⟨a, rfl, hp⟩ := h
  exact hp

theorem Res.Good.mono {α : Type} {r : Res α} {P Q : α → Prop} (h : r.Good P) (hpq : ∀ a, P a → Q a) :
    r.Good Q := by
  cases r <;> simp_all [Res.Good]

theorem Res.Good.not_ub {α : Type} {r : Res α} {P : α → Prop} (h : r.Good P) : r ≠ .ub := by
  intro e; subst e; exact h

/-! ## The invariant -/

/-- A value fits a local: an integer local holds an integer, a reference local a pointer. -/
def typed (f : Func) (x : Local) : Value → Prop
  | .int _ => f.isInt x = true
  | .ptr _ _ => f.isInt x = false

/-- The permissions a reference of each kind may hold: a `&` is frozen, a `&mut` reserved or active. -/
def compat : Kind → Perm → Prop
  | .shared, p => p = .frozen
  | .unique, p => p = .reserved ∨ p = .active

/-- What a valid reference local holds: a pointer to a live integer local, through a tag that is
not the root and still has a permission of the reference's kind. -/
def RefOk (f : Func) (m : Mem) (r : Local) (k : Kind) (t : Local) : Prop :=
  ∃ tag, (m.allocs r).cell = some (.ptr t tag) ∧ tag ≠ 0 ∧ f.inRange t = true ∧ f.isInt t = true ∧
    (m.allocs t).alive = true ∧ ∃ p, (m.allocs t).perms tag = some p ∧ compat k p

def VRangeOk (f : Func) (m : Mem) (x : Local) : VRange → Prop
  | .any => True
  | .notNegOne => ∃ ty n, f.ty x = .int ty ∧ (m.allocs x).cell = some (.int n) ∧ ty.wrap n ≠ -1
  | .bounded b => ∃ n, (m.allocs x).cell = some (.int n) ∧ 0 ≤ n ∧ n < (2 : Int) ^ b

def GuardOk (f : Func) (m : Mem) (c : Local) : Guard → Prop
  | .none => True
  | .notNegOne x sense =>
    ∀ nc, (m.allocs c).cell = some (.int nc) →
      (if sense then nc ≠ 0 else nc = 0) →
      ∃ ty n, f.ty x = .int ty ∧ (m.allocs x).cell = some (.int n) ∧ ty.wrap n ≠ -1

structure Inv (f : Func) (a : AState) (m : Mem) : Prop where
  live : ∀ x, f.inRange x = true → a.live x = true → (m.allocs x).alive = true
  init : ∀ x, f.inRange x = true → a.init x = true → ∃ v, (m.allocs x).cell = some v ∧ typed f x v
  root : ∀ x, (m.allocs x).alive = true → (m.allocs x).perms 0 = some .active
  refs : ∀ r k t, f.inRange r = true → a.init r = true → f.isInt r = false →
    a.refs r = .valid k t → RefOk f m r k t
  fresh : ∀ b tag, (m.allocs b).perms tag ≠ none → tag < m.next
  next_pos : 0 < m.next
  vrange : ∀ x, f.inRange x = true → VRangeOk f m x (a.vrange x)
  guards : ∀ c, f.inRange c = true → GuardOk f m c (a.guards c)

/-! ## Basic facts -/

@[simp] theorem update_same {α : Type} (g : Nat → α) (x : Nat) (v : α) : update g x v x = v := by
  simp [update]

@[simp] theorem update_other {α : Type} (g : Nat → α) {x y : Nat} (v : α) (h : y ≠ x) :
    update g x v y = g y := by
  simp [update, h]

theorem update_apply {α : Type} (g : Nat → α) (x : Nat) (v : α) (y : Nat) :
    update g x v y = if y = x then v else g y := rfl

@[simp] theorem Mem.set_allocs (m : Mem) (b : Nat) (a : Alloc) : (m.set b a).allocs = update m.allocs b a := rfl
@[simp] theorem Mem.set_next (m : Mem) (b : Nat) (a : Alloc) : (m.set b a).next = m.next := rfl
@[simp] theorem Mem.set_calls (m : Mem) (b : Nat) (a : Alloc) : (m.set b a).calls = m.calls := rfl

theorem Perm.child_active (k : AccessKind) : Perm.active.child k = some .active := by
  cases k <;> rfl

/-- The allocation an access through `t` leaves, when the tag's own permission becomes `p'`. -/
def Alloc.after (a : Alloc) (t : Tag) (k : AccessKind) (p' : Perm) : Alloc :=
  { a with perms := fun u =>
      if u = t then some p' else if u = 0 then some .active else (a.perms u).map (Perm.foreign k) }

theorem Alloc.access_eq {a : Alloc} {t : Tag} {k : AccessKind} {p p' : Perm}
    (alive : a.alive = true) (h0 : a.perms 0 = some .active) (ht : a.perms t = some p)
    (hc : p.child k = some p') : a.access t k = some (a.after t k p') := by
  simp [Alloc.access, alive, h0, ht, hc, Perm.child_active, Alloc.after]

/-- A reference's permission survives a child access of the kind the checker allows it. -/
theorem compat_child {k : Kind} {ak : AccessKind} {p : Perm} (hk : compat k p)
    (hw : ak = .write → k = .unique) : ∃ p', p.child ak = some p' ∧ compat k p' := by
  cases k <;> cases ak <;> simp_all [compat, Perm.child] <;>
    rcases hk with rfl | rfl <;> simp [Perm.child]

/-- A reference the checker keeps after a foreign access keeps a permission of its kind. -/
theorem compat_foreign {k : Kind} {ak : AccessKind} {p : Perm} (hk : compat k p)
    (hr : ak = .read → k = .shared) (hw : ak = .write → False) : compat k (p.foreign ak) := by
  cases ak
  · simp at hr; subst hr; simp_all [compat, Perm.foreign]
  · exact absurd rfl hw


/-- The kinds of reference an access of each kind invalidates, as the checker invalidates them. -/
def accessWhich : AccessKind → Kind → Bool
  | .read => AState.uniques
  | .write => AState.every

@[simp] theorem AState.invalidate_live (a : AState) (x : Local) (w : Kind → Bool) (keep : Option Local) :
    (a.invalidate x w keep).live = a.live := rfl
@[simp] theorem AState.invalidate_init (a : AState) (x : Local) (w : Kind → Bool) (keep : Option Local) :
    (a.invalidate x w keep).init = a.init := rfl

/-- What survives invalidation was valid before, and was not selected. -/
@[simp] theorem AState.invalidate_vrange (a : AState) (x : Local) (w : Kind → Bool) (keep : Option Local) :
    (a.invalidate x w keep).vrange = a.vrange := rfl
@[simp] theorem AState.invalidate_guards (a : AState) (x : Local) (w : Kind → Bool) (keep : Option Local) :
    (a.invalidate x w keep).guards = a.guards := rfl
@[simp] theorem AState.setInit_vrange (a : AState) (x : Local) (v : Bool) : (a.setInit x v).vrange = a.vrange := rfl
@[simp] theorem AState.setInit_guards (a : AState) (x : Local) (v : Bool) : (a.setInit x v).guards = a.guards := rfl
@[simp] theorem AState.setLive_vrange (a : AState) (x : Local) (v : Bool) : (a.setLive x v).vrange = a.vrange := rfl
@[simp] theorem AState.setLive_guards (a : AState) (x : Local) (v : Bool) : (a.setLive x v).guards = a.guards := rfl
@[simp] theorem AState.setRef_vrange (a : AState) (x : Local) (r : RState) : (a.setRef x r).vrange = a.vrange := rfl
@[simp] theorem AState.setRef_guards (a : AState) (x : Local) (r : RState) : (a.setRef x r).guards = a.guards := rfl
@[simp] theorem AState.clearVal_live (a : AState) (x : Local) : (a.clearVal x).live = a.live := rfl
@[simp] theorem AState.clearVal_init (a : AState) (x : Local) : (a.clearVal x).init = a.init := rfl
@[simp] theorem AState.clearVal_refs (a : AState) (x : Local) : (a.clearVal x).refs = a.refs := rfl
@[simp] theorem AState.setVRange_live (a : AState) (x : Local) (vr : VRange) : (a.setVRange x vr).live = a.live := rfl
@[simp] theorem AState.setVRange_init (a : AState) (x : Local) (vr : VRange) : (a.setVRange x vr).init = a.init := rfl
@[simp] theorem AState.setVRange_refs (a : AState) (x : Local) (vr : VRange) : (a.setVRange x vr).refs = a.refs := rfl
@[simp] theorem AState.setVRange_guards (a : AState) (x : Local) (vr : VRange) : (a.setVRange x vr).guards = a.guards := rfl
@[simp] theorem AState.setGuard_live (a : AState) (x : Local) (g : Guard) : (a.setGuard x g).live = a.live := rfl
@[simp] theorem AState.setGuard_init (a : AState) (x : Local) (g : Guard) : (a.setGuard x g).init = a.init := rfl
@[simp] theorem AState.setGuard_refs (a : AState) (x : Local) (g : Guard) : (a.setGuard x g).refs = a.refs := rfl
@[simp] theorem AState.setGuard_vrange (a : AState) (x : Local) (g : Guard) : (a.setGuard x g).vrange = a.vrange := rfl

theorem VRangeOk.of_cells {f : Func} {m m' : Mem} {x : Local} {vr : VRange}
    (h : VRangeOk f m x vr) (he : ∀ y, (m'.allocs y).cell = (m.allocs y).cell) : VRangeOk f m' x vr := by
  cases vr with
  | any => trivial
  | notNegOne => obtain ⟨ty, n, hty, hc, hne⟩ := h; exact ⟨ty, n, hty, by rw [he]; exact hc, hne⟩
  | bounded b => obtain ⟨n, hc, h0, h1⟩ := h; exact ⟨n, by rw [he]; exact hc, h0, h1⟩

theorem GuardOk.of_cells {f : Func} {m m' : Mem} {c : Local} {g : Guard}
    (h : GuardOk f m c g) (he : ∀ y, (m'.allocs y).cell = (m.allocs y).cell) : GuardOk f m' c g := by
  cases g with
  | none => trivial
  | notNegOne x s =>
    intro nc hc hs
    obtain ⟨ty, n, hty, hx, hne⟩ := h nc (by rw [← he]; exact hc) hs
    exact ⟨ty, n, hty, by rw [he]; exact hx, hne⟩

theorem VRangeOk.clearVal_set {f : Func} {a : AState} {m : Mem} {x y : Local} (al : Alloc)
    (h : VRangeOk f m y (a.vrange y)) : VRangeOk f (m.set x al) y ((a.clearVal x).vrange y) := by
  by_cases e : y = x
  · subst e; simp [AState.clearVal, VRangeOk]
  · simp only [AState.clearVal, update_other _ _ e]
    cases hvr : a.vrange y with
    | any => trivial
    | notNegOne => rw [hvr] at h; obtain ⟨ty, n, hty, hc, hne⟩ := h; exact ⟨ty, n, hty, by simpa [e] using hc, hne⟩
    | bounded b => rw [hvr] at h; obtain ⟨n, hc, h0, h1⟩ := h; exact ⟨n, by simpa [e] using hc, h0, h1⟩

theorem GuardOk.clearVal_set {f : Func} {a : AState} {m : Mem} {x c : Local} (al : Alloc)
    (h : GuardOk f m c (a.guards c)) : GuardOk f (m.set x al) c ((a.clearVal x).guards c) := by
  by_cases ec : c = x
  · subst ec; simp [AState.clearVal, GuardOk]
  · simp only [AState.clearVal, ec, ite_false]
    cases hg : a.guards c with
    | none => trivial
    | notNegOne t s =>
      by_cases et : t = x
      · simp [et, GuardOk]
      · simp only [et, ite_false]
        rw [hg] at h
        intro nc hc hs
        obtain ⟨ty, n, hty, ht, hne⟩ := h nc (by simpa [ec] using hc) hs
        exact ⟨ty, n, hty, by simpa [et] using ht, hne⟩

theorem AState.invalidate_valid {a : AState} {x : Local} {w : Kind → Bool} {keep : Option Local}
    {r : Local} {k : Kind} {t : Local} (h : (a.invalidate x w keep).refs r = .valid k t) :
    a.refs r = .valid k t ∧ ¬(t = x ∧ w k = true ∧ keep ≠ some r) := by
  simp only [AState.invalidate] at h
  split at h
  · rename_i k0 t0 hr
    split at h
    · cases h
    · cases h; exact ⟨hr, by assumption⟩
  · cases h

@[simp] theorem Alloc.after_alive (a : Alloc) (t : Tag) (k : AccessKind) (p : Perm) :
    (a.after t k p).alive = a.alive := rfl
@[simp] theorem Alloc.after_cell (a : Alloc) (t : Tag) (k : AccessKind) (p : Perm) :
    (a.after t k p).cell = a.cell := rfl

theorem Alloc.after_perms (a : Alloc) (t : Tag) (k : AccessKind) (p : Perm) (u : Tag) :
    (a.after t k p).perms u =
      if u = t then some p else if u = 0 then some .active else (a.perms u).map (Perm.foreign k) := rfl

/-- An access to local `x` through tag `tg`, which the reference local `keep` holds when it
is not the root, and the checker's invalidation of the references it may disable. -/
theorem Inv.access {f : Func} {a : AState} {m : Mem} {x : Local} {tg : Tag} {ak : AccessKind}
    {p p' : Perm} {keep : Option Local}
    (inv : Inv f a m) (halive : (m.allocs x).alive = true)
    (hp : (m.allocs x).perms tg = some p) (hp' : p.child ak = some p')
    (hkeep : ∀ r0, keep = some r0 → (m.allocs r0).cell = some (.ptr x tg) ∧
      ∀ k t, a.refs r0 = .valid k t → ak = .write → k = .unique)
    (hroot : tg = 0 → keep = none) :
    Inv f (a.invalidate x (accessWhich ak) keep) (m.set x ((m.allocs x).after tg ak p')) := by
  have root_x := inv.root x halive
  constructor
  · intro y hy hl
    by_cases e : y = x
    · subst e; simpa using halive
    · simpa [e] using inv.live y hy hl
  · intro y hy hi
    obtain ⟨v, hv, ht⟩ := inv.init y hy hi
    by_cases e : y = x
    · subst e; exact ⟨v, by simpa using hv, ht⟩
    · exact ⟨v, by simpa [e] using hv, ht⟩
  · intro y hy
    by_cases e : y = x
    · subst e
      simp only [Mem.set_allocs, update_same, Alloc.after_alive] at hy
      simp only [Mem.set_allocs, update_same, Alloc.after_perms]
      by_cases h0 : (0 : Tag) = tg
      · subst h0; simp only [if_pos rfl]
        rw [root_x] at hp; cases hp; rw [Perm.child_active] at hp'; cases hp'; rfl
      · rw [if_neg h0]; simp
    · simpa [e] using inv.root y (by simpa [e] using hy)
  · intro r k t hr hi hint hv0
    obtain ⟨hv, hsel⟩ := AState.invalidate_valid hv0
    obtain ⟨tag, hcell, htag, ht, htint, htalive, pr, hpr, hcompat⟩ := inv.refs r k t hr hi hint hv
    refine ⟨tag, ?_, htag, ht, htint, ?_, ?_⟩
    · by_cases e : r = x
      · subst e; simpa using hcell
      · simpa [e] using hcell
    · by_cases e : t = x
      · subst e; simpa using htalive
      · simpa [e] using htalive
    · by_cases e : t = x
      · subst e
        simp only [Mem.set_allocs, update_same, Alloc.after_perms, htag, if_false]
        by_cases et : tag = tg
        · subst et
          rw [hp] at hpr; cases hpr
          refine ⟨p', by simp, ?_⟩
          by_cases ek : keep = some r
          · obtain ⟨_, hk⟩ := hkeep r ek
            exact (compat_child hcompat (hk k t hv)).elim fun q ⟨hq, hc⟩ => by rw [hp'] at hq; cases hq; exact hc
          · have hw : accessWhich ak k = false := by
              cases hw : accessWhich ak k
              · rfl
              · exact absurd ⟨rfl, hw, ek⟩ hsel
            cases ak
            · cases k
              · simp [compat] at hcompat; subst hcompat; simp [Perm.child] at hp'; subst hp'; rfl
              · simp [accessWhich, AState.uniques] at hw
            · simp [accessWhich, AState.every] at hw
        · refine ⟨pr.foreign ak, by simp [et, hpr], ?_⟩
          have hk : keep ≠ some r := by
            intro ek; obtain ⟨hc, _⟩ := hkeep r ek; rw [hcell] at hc; cases hc; exact et rfl
          have hw : accessWhich ak k = false := by
            cases hw : accessWhich ak k
            · rfl
            · exact absurd ⟨rfl, hw, hk⟩ hsel
          cases ak
          · cases k
            · exact compat_foreign hcompat (fun _ => rfl) (fun h => by cases h)
            · simp [accessWhich, AState.uniques] at hw
          · simp [accessWhich, AState.every] at hw
      · exact ⟨pr, by simpa [e] using hpr, hcompat⟩
  · intro b tag hne
    by_cases e : b = x
    · subst e
      simp only [Mem.set_allocs, update_same, Alloc.after_perms] at hne
      by_cases et : tag = tg
      · subst et; exact inv.fresh b tag (by simp [hp])
      · by_cases e0 : tag = 0
        · subst e0; exact inv.fresh b 0 (by simp [root_x])
        · simp only [et, e0, if_false] at hne
          exact inv.fresh b tag (by intro h; simp [h] at hne)
    · exact inv.fresh b tag (by simpa [e] using hne)
  · exact inv.next_pos
  · intro y hy
    exact (inv.vrange y hy).of_cells (fun z => by by_cases e : z = x <;> simp [e, Alloc.after])
  · intro c hc
    exact (inv.guards c hc).of_cells (fun z => by by_cases e : z = x <;> simp [e, Alloc.after])


/-! ## Values -/

/-- A value of type `ty`: an integer for an integer type, a pointer for a reference. -/
def fits : Ty → Value → Prop
  | .int _, .int _ => True
  | .ref _, .ptr _ _ => True
  | _, _ => False

theorem typed_iff_fits {f : Func} {x : Local} {v : Value} : typed f x v ↔ fits (f.ty x) v := by
  unfold typed fits Func.isInt
  cases h : f.ty x <;> cases v <;> simp [Ty.intTy, h]

theorem fits_assignable {src dst : Ty} {v : Value} (h : Func.assignable src dst = true) (hv : fits src v) :
    fits dst v := by
  cases src <;> cases dst <;> cases v <;> simp_all [Func.assignable, fits]

/-- A pointer a valid reference of kind `k` to `t` may hold. -/
def ValRef (f : Func) (m : Mem) (v : Value) (k : Kind) (t : Local) : Prop :=
  ∃ tag, v = .ptr t tag ∧ tag ≠ 0 ∧ f.inRange t = true ∧ f.isInt t = true ∧
    (m.allocs t).alive = true ∧ ∃ p, (m.allocs t).perms tag = some p ∧ compat k p

theorem RefOk.valRef {f : Func} {m : Mem} {r : Local} {k : Kind} {t : Local} (h : RefOk f m r k t) :
    ∃ v, (m.allocs r).cell = some v ∧ ValRef f m v k t := by
  obtain ⟨tag, hc, rest⟩ := h
  exact ⟨_, hc, tag, rfl, rest⟩

theorem RefOk.ofValRef {f : Func} {m : Mem} {r : Local} {k : Kind} {t : Local} {v : Value}
    (hc : (m.allocs r).cell = some v) (h : ValRef f m v k t) : RefOk f m r k t := by
  obtain ⟨tag, rfl, rest⟩ := h
  exact ⟨tag, hc, rest⟩

/-- A pointer to an integer local survives a change to another allocation. -/
theorem ValRef.set {f : Func} {m : Mem} {v : Value} {k : Kind} {t x : Local} (a : Alloc)
    (h : ValRef f m v k t) (hx : t ≠ x) : ValRef f (m.set x a) v k t := by
  obtain ⟨tag, hv, rest⟩ := h
  exact ⟨tag, hv, by simpa [hx] using rest⟩

theorem isInt_false_iff {f : Func} {x : Local} : f.isInt x = false ↔ (f.ty x).intTy.isNone = true := by
  unfold Func.isInt; cases (f.ty x).intTy <;> simp

/-! ## Reads -/

/-- An access to a reference local does nothing to the checker's references: none designates a
reference local. -/
theorem Inv.restore {f : Func} {a : AState} {m m' : Mem} {x : Local} {w : Kind → Bool}
    {keep : Option Local} (inv : Inv f a m) (inv' : Inv f (a.invalidate x w keep) m')
    (hx : f.isInt x = false) : Inv f a m' := by
  refine ⟨inv'.live, inv'.init, inv'.root, ?_, inv'.fresh, inv'.next_pos, inv'.vrange, inv'.guards⟩
  intro r k t hr hi hint hv
  by_cases e : t = x
  · subst e
    obtain ⟨_, _, _, _, htint, _⟩ := inv.refs r k t hr hi hint hv
    simp [hx] at htint
  · exact inv'.refs r k t hr hi hint (by simp [AState.invalidate, hv, e])

theorem readVar_sound {f : Func} {a : AState} {m : Mem} {y : Local} (inv : Inv f a m)
    (hr : f.inRange y = true) (hl : a.live y = true) (hi : a.init y = true) :
    (m.readVar y).Good fun (m', v) =>
      Inv f (a.invalidate y AState.uniques none) m' ∧ (m'.allocs y).cell = some v ∧ typed f y v := by
  have alive := inv.live y hr hl
  have root := inv.root y alive
  obtain ⟨v, hv, ht⟩ := inv.init y hr hi
  have hacc := Alloc.access_eq (k := .read) alive root root (Perm.child_active .read)
  simp only [Mem.readVar, hacc, Res.ofOption, Res.ok_bind, Alloc.after_cell, hv, Res.pure_eq, Res.Good]
  exact ⟨Inv.access (ak := .read) inv alive root (Perm.child_active _) (by intro r0 h; cases h) (fun _ => rfl),
    by simpa using hv, ht⟩

theorem target_sound {f : Func} {a : AState} {m : Mem} {r : Local} {k : Kind} {t : Local}
    (inv : Inv f a m) (hr : f.inRange r = true) (hl : a.live r = true) (hi : a.init r = true)
    (hint : f.isInt r = false) (hv : a.refs r = .valid k t) :
    (m.target r).Good fun (m', b, tag) =>
      Inv f a m' ∧ b = t ∧ (m'.allocs r).cell = some (.ptr b tag) ∧ ValRef f m' (.ptr b tag) k t := by
  have h := readVar_sound inv hr hl hi
  unfold Mem.target
  apply Res.Good.bind
  refine h.mono ?_
  rintro ⟨m', v⟩ ⟨inv', hc, _⟩
  have inv2 : Inv f a m' := Inv.restore inv inv' hint
  obtain ⟨v', hc', hval⟩ := (inv2.refs r k t hr hi hint hv).valRef
  rw [hc] at hc'; cases hc'
  obtain ⟨tag, rfl, rest⟩ := hval
  exact ⟨inv2, rfl, hc, tag, rfl, rest⟩

/-- What a read yields: a value of its type, and for a reference local read as a value, a pointer
that is valid as the checker says. -/
def ReadOk (f : Func) (a' : AState) (ty : Ty) (rs : RState) (r : Mem × Value) : Prop :=
  Inv f a' r.1 ∧ fits ty r.2 ∧ ∀ k t, rs = .valid k t → (∃ k0, ty = .ref k0) → ValRef f r.1 r.2 k t

theorem readPlace_sound {f : Func} {a a' : AState} {m : Mem} {p : Place} {ty : Ty} {rs : RState}
    (inv : Inv f a m) (h : f.readPlace a p = some (a', ty, rs)) :
    (m.readPlace p).Good (ReadOk f a' ty rs) := by
  cases p with
  | var y =>
    simp only [Func.readPlace] at h
    split at h
    · rename_i hc
      obtain ⟨hr, hl, hi⟩ := by simpa using hc
      cases h
      refine (readVar_sound inv hr hl hi).mono ?_
      rintro ⟨m', v⟩ ⟨inv', hcell, ht⟩
      refine ⟨inv', typed_iff_fits.mp ht, ?_⟩
      rintro k t hv ⟨k0, hk0⟩
      have hint : f.isInt y = false := by simp [Func.isInt, hk0, Ty.intTy]
      obtain ⟨v', hc', hval⟩ := (inv'.refs y k t hr hi hint (by
        have := (inv.refs y k t hr hi hint hv)
        obtain ⟨_, _, _, _, htint, _⟩ := this
        have : t ≠ y := by intro e; subst e; simp [hint] at htint
        simp [AState.invalidate, hv, this])).valRef
      rw [hcell] at hc'; cases hc'; exact hval
    · cases h
  | deref r =>
    simp only [Func.readPlace] at h
    split at h
    · rename_i hc
      obtain ⟨hr, hl, hi, hnone⟩ := by simpa using hc
      have hint : f.isInt r = false := isInt_false_iff.mpr (by simpa using hnone)
      split at h
      · rename_i k t hv
        split at h
        · rename_i hc2
          obtain ⟨ht, htint, htl, hti⟩ := by simpa using hc2
          cases h
          unfold Mem.readPlace
          apply Res.Good.bind
          refine (target_sound inv hr hl hi hint hv).mono ?_
          rintro ⟨m1, b, tag⟩ ⟨inv1, rfl, hcr, tag', htag, hne, -, -, halive, p, hp, hcompat⟩
          cases htag
          obtain ⟨p', hp', hc'⟩ := compat_child (ak := .read) hcompat (fun h => by cases h)
          have root := inv1.root b halive
          obtain ⟨v, hv1, htv⟩ := inv1.init b ht hti
          have hacc := Alloc.access_eq (k := .read) halive root hp hp'
          simp only [hacc, Res.ofOption, Res.ok_bind, Alloc.after_cell, hv1, Res.pure_eq, Res.Good]
          refine ⟨Inv.access inv1 halive hp hp' ?_ ?_, typed_iff_fits.mp htv, ?_⟩
          · intro r0 e; cases e; exact ⟨hcr, fun _ _ _ h => by cases h⟩
          · intro e; exact absurd e hne
          · intro _ _ h; cases h
        · cases h
      · cases h
    · cases h

theorem operand_sound {f : Func} {a a' : AState} {m : Mem} {o : Operand} {ty : Ty} {rs : RState}
    (inv : Inv f a m) (h : f.operand a o = some (a', ty, rs)) :
    (m.operand o).Good (ReadOk f a' ty rs) := by
  cases o with
  | const n =>
    simp only [Func.operand, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl, rfl⟩ := h
    exact ⟨inv, trivial, fun _ _ h => by cases h⟩
  | copy p => exact readPlace_sound inv h

theorem int_sound {f : Func} {a a' : AState} {m : Mem} {o : Operand} (inv : Inv f a m)
    (h : f.intOperand a o = some a') : (m.int o).Good fun r => Inv f a' r.1 := by
  unfold Func.intOperand at h
  split at h
  · rename_i a1 ity rs hop
    cases h
    unfold Mem.int
    apply Res.Good.bind
    refine (operand_sound inv hop).mono ?_
    rintro ⟨m', v⟩ ⟨inv', hfit, _⟩
    cases v with
    | int n => exact inv'
    | ptr _ _ => exact absurd hfit (by simp [fits])
  · cases h


/-! ## Borrows and stores -/

theorem update_update {α : Type} (g : Nat → α) (x : Nat) (v w : α) : update (update g x v) x w = update g x w := by
  funext y; by_cases e : y = x <;> simp [update, e]

@[simp] theorem Mem.set_set (m : Mem) (x : Nat) (a b : Alloc) : (m.set x a).set x b = m.set x b := by
  simp [Mem.set, update_update]

/-- A borrow's fresh tag: a new child of the root, which no reference held before. -/
theorem Inv.addTag {f : Func} {a : AState} {m : Mem} {x : Local} {p : Perm} (inv : Inv f a m)
    (alive : (m.allocs x).alive = true) :
    Inv f a { m with
      allocs := update m.allocs x ({ (m.allocs x) with perms := update (m.allocs x).perms m.next (some p) }),
      next := m.next + 1 } := by
  have pos := inv.next_pos
  constructor
  · intro y hy hl
    by_cases e : y = x
    · subst e; simpa using inv.live y hy hl
    · simpa [e] using inv.live y hy hl
  · intro y hy hi
    by_cases e : y = x
    · subst e; simpa using inv.init y hy hi
    · simpa [e] using inv.init y hy hi
  · intro y hy
    by_cases e : y = x
    · subst e
      simp only [update_same] at hy ⊢
      rw [update_other _ _ (Nat.ne_of_lt pos)]
      exact inv.root y hy
    · simpa [e] using inv.root y (by simpa [e] using hy)
  · intro r k t hr hi hint hv
    obtain ⟨tag, hc, hne, ht, hti, ha, q, hq, hcomp⟩ := inv.refs r k t hr hi hint hv
    refine ⟨tag, ?_, hne, ht, hti, ?_, q, ?_, hcomp⟩
    · by_cases e : r = x
      · subst e; simpa using hc
      · simpa [e] using hc
    · by_cases e : t = x
      · subst e; simpa using ha
      · simpa [e] using ha
    · by_cases e : t = x
      · subst e
        have : tag < m.next := inv.fresh t tag (by simp [hq])
        simp only [update_same]
        rw [update_other _ _ (Nat.ne_of_lt this)]
        exact hq
      · simpa [e] using hq
  · intro b tag h
    show tag < m.next + 1
    by_cases e : b = x
    · subst e
      by_cases et : tag = m.next
      · exact et ▸ Nat.lt_succ_self _
      · exact Nat.lt_succ_of_lt (inv.fresh b tag (by simpa [et] using h))
    · exact Nat.lt_succ_of_lt (inv.fresh b tag (by simpa [e] using h))
  · exact Nat.succ_pos _
  · intro y hy
    exact (inv.vrange y hy).of_cells (fun z => by by_cases e : z = x <;> simp [e])
  · intro c hc
    exact (inv.guards c hc).of_cells (fun z => by by_cases e : z = x <;> simp [e])

theorem borrow_sound {f : Func} {a : AState} {m : Mem} {k : Kind} {x : Local} (inv : Inv f a m)
    (hr : f.inRange x = true) (hx : f.isInt x = true) (hl : a.live x = true) :
    (m.borrow k x).Good fun r =>
      Inv f (a.invalidate x AState.uniques none) r.1 ∧ ValRef f r.1 r.2 k x := by
  have alive := inv.live x hr hl
  have root := inv.root x alive
  have hacc := Alloc.access_eq (k := .read) alive root root (Perm.child_active .read)
  have inv1 := Inv.access (ak := .read) inv alive root (Perm.child_active _) (keep := none)
    (by intro r0 h; cases h) (fun _ => rfl)
  have alive1 : ((m.set x ((m.allocs x).after 0 .read .active)).allocs x).alive = true := by simpa using alive
  have inv2 := Inv.addTag (p := k.perm) inv1 alive1
  simp only [Mem.set_allocs, update_same, update_update, Mem.set_next] at inv2
  simp only [Mem.borrow, hacc, Res.ofOption, Res.ok_bind, Res.pure_eq, Res.Good]
  refine ⟨inv2, ?_⟩
  have hne : m.next ≠ 0 := Nat.ne_of_gt inv.next_pos
  refine ⟨m.next, rfl, hne, hr, hx, by simpa using alive, k.perm, by simp, ?_⟩
  cases k <;> simp [compat, Kind.perm]

/-! ## Operations -/

theorem Func.operandOf_int {f : Func} {a a' : AState} {o : Operand} {ty : IntTy}
    (h : f.operandOf a o ty = some a') : f.intOperand a o = some a' := by
  cases o with
  | const n =>
    simp only [Func.operandOf] at h
    split at h
    · cases h; rfl
    · cases h
  | copy p =>
    simp only [Func.operandOf] at h
    unfold Func.intOperand Func.operand
    split at h
    · rename_i a1 t rs hp
      split at h
      · cases h; simp [hp]
      · cases h
    · cases h

/-- An operation is undefined only when it divides the minimum by -1. -/
theorem BinOp.eval_good {op : BinOp} {ty : IntTy} {a b : Int}
    (h : (op = .div ∨ op = .rem) → ty.signed = true → ty.wrap a = ty.min → ty.wrap b ≠ -1) :
    (op.eval ty a b).Good fun _ => True := by
  cases op
  all_goals simp only [BinOp.eval, Res.Good]
  all_goals first
    | trivial
    | (by_cases hsh : 0 ≤ ty.wrap b ∧ ty.wrap b < ty.bits <;> simp [hsh])
    | (unfold IntTy.divide
       by_cases hy : ty.wrap b = 0
       · simp [hy]
       · by_cases hm : ty.signed = true ∧ ty.wrap a = ty.min ∧ ty.wrap b = -1
         · exact absurd hm.2.2 (h (by simp) hm.1 hm.2.1)
         · simp [hy, hm])

@[simp] theorem AState.setInit_live (a : AState) (x : Local) (v : Bool) : (a.setInit x v).live = a.live := rfl
@[simp] theorem AState.setInit_refs (a : AState) (x : Local) (v : Bool) : (a.setInit x v).refs = a.refs := rfl
@[simp] theorem AState.setInit_init (a : AState) (x : Local) (v : Bool) : (a.setInit x v).init = update a.init x v := rfl
@[simp] theorem AState.setRef_live (a : AState) (x : Local) (r : RState) : (a.setRef x r).live = a.live := rfl
@[simp] theorem AState.setRef_init (a : AState) (x : Local) (r : RState) : (a.setRef x r).init = a.init := rfl
@[simp] theorem AState.setRef_refs (a : AState) (x : Local) (r : RState) : (a.setRef x r).refs = update a.refs x r := rfl
@[simp] theorem AState.setLive_live (a : AState) (x : Local) (v : Bool) : (a.setLive x v).live = update a.live x v := rfl
@[simp] theorem AState.setLive_init (a : AState) (x : Local) (v : Bool) : (a.setLive x v).init = a.init := rfl
@[simp] theorem AState.setLive_refs (a : AState) (x : Local) (v : Bool) : (a.setLive x v).refs = a.refs := rfl

/-- A store into a local's cell, which the checker now calls initialized; a reference local takes
what the checker knows of the value. -/
theorem Inv.store {f : Func} {b : AState} {m : Mem} {x : Local} {v : Value} {r : RState}
    (inv : Inv f b m) (hfit : fits (f.ty x) v)
    (hr : f.isInt x = false → ∀ k t, r = .valid k t → ValRef f m v k t) :
    Inv f (((b.setInit x true).setRef x r).clearVal x) (m.set x { m.allocs x with cell := some v }) := by
  constructor
  · intro y hy hl
    by_cases e : y = x
    · subst e; simpa using inv.live y hy hl
    · simpa [e] using inv.live y hy hl
  · intro y hy hi
    by_cases e : y = x
    · subst e; exact ⟨v, by simp, typed_iff_fits.mpr hfit⟩
    · simp only [AState.clearVal_init, AState.setRef_init, AState.setInit_init, update_other _ _ e] at hi
      simpa [e] using inv.init y hy hi
  · intro y hy
    by_cases e : y = x
    · subst e; simpa using inv.root y (by simpa using hy)
    · simpa [e] using inv.root y (by simpa [e] using hy)
  · intro r' k t hr' hi hint hv
    by_cases e : r' = x
    · subst e
      simp only [AState.clearVal_refs, AState.setRef_refs, update_same] at hv
      obtain ⟨tag, rfl, hne, ht, hti, ha, q, hq, hc⟩ := hr hint k t hv
      have tx : t ≠ r' := by intro e; subst e; simp [hint] at hti
      exact ⟨tag, by simp, hne, ht, hti, by simpa [tx] using ha, q, by simpa [tx] using hq, hc⟩
    · simp only [AState.clearVal_refs, AState.setRef_refs, update_other _ _ e] at hv
      simp only [AState.clearVal_init, AState.setRef_init, AState.setInit_init, update_other _ _ e] at hi
      obtain ⟨tag, hc, hne, ht, hti, ha, q, hq, hcomp⟩ := inv.refs r' k t hr' hi hint hv
      refine ⟨tag, by simpa [e] using hc, hne, ht, hti, ?_, q, ?_, hcomp⟩
      · by_cases et : t = x
        · subst et; simpa using ha
        · simpa [et] using ha
      · by_cases et : t = x
        · subst et; simpa using hq
        · simpa [et] using hq
  · intro b' tag h
    by_cases e : b' = x
    · subst e; exact inv.fresh b' tag (by simpa using h)
    · exact inv.fresh b' tag (by simpa [e] using h)
  · exact inv.next_pos
  · intro y hy
    exact VRangeOk.clearVal_set _ (inv.vrange y hy)
  · intro c hc
    exact GuardOk.clearVal_set _ (inv.guards c hc)

/-- A store of an integer into an integer local, which the checker now calls initialized. -/
theorem Inv.storeInt {f : Func} {b : AState} {m : Mem} {x : Local} {n : Int}
    (inv : Inv f b m) (hx : f.isInt x = true) :
    Inv f ((b.setInit x true).clearVal x) (m.set x { m.allocs x with cell := some (.int n) }) := by
  constructor
  · intro y hy hl
    by_cases e : y = x
    · subst e; simpa using inv.live y hy hl
    · simpa [e] using inv.live y hy hl
  · intro y hy hi
    by_cases e : y = x
    · subst e; exact ⟨.int n, by simp, hx⟩
    · simp only [AState.clearVal_init, AState.setInit_init, update_other _ _ e] at hi
      simpa [e] using inv.init y hy hi
  · intro y hy
    by_cases e : y = x
    · subst e; simpa using inv.root y (by simpa using hy)
    · simpa [e] using inv.root y (by simpa [e] using hy)
  · intro r' k t hr' hi hint hv
    have e : r' ≠ x := by intro e; subst e; simp [hx] at hint
    simp only [AState.clearVal_init, AState.setInit_init, update_other _ _ e] at hi
    obtain ⟨tag, hc, hne, ht, hti, ha, q, hq, hcomp⟩ := inv.refs r' k t hr' hi hint hv
    refine ⟨tag, by simpa [e] using hc, hne, ht, hti, ?_, q, ?_, hcomp⟩
    · by_cases et : t = x
      · subst et; simpa using ha
      · simpa [et] using ha
    · by_cases et : t = x
      · subst et; simpa using hq
      · simpa [et] using hq
  · intro b' tag h
    by_cases e : b' = x
    · subst e; exact inv.fresh b' tag (by simpa using h)
    · exact inv.fresh b' tag (by simpa [e] using h)
  · exact inv.next_pos
  · intro y hy
    exact VRangeOk.clearVal_set _ (inv.vrange y hy)
  · intro c hc
    exact GuardOk.clearVal_set _ (inv.guards c hc)


/-! ## Statements -/

theorem ty_of_isInt_false {f : Func} {x : Local} (h : f.isInt x = false) : ∃ k, f.ty x = .ref k := by
  unfold Func.isInt at h
  cases e : f.ty x <;> simp_all [Ty.intTy]

theorem assignable_ref {src : Ty} {k : Kind} (h : Func.assignable src (.ref k) = true) : ∃ k0, src = .ref k0 := by
  cases src <;> simp_all [Func.assignable]

theorem fits_storable {rv : Rvalue} {src dst : Ty} {v : Value} (h : Func.storable rv src dst = true)
    (hv : fits src v) (hsrc : ∀ n, rv = .use (.const n) → ∃ t, src = .int t) : fits dst v := by
  unfold Func.storable at h
  split at h
  · rename_i n t
    obtain ⟨t0, rfl⟩ := hsrc n rfl
    cases v <;> simp_all [fits]
  · cases h
  · exact fits_assignable h hv

theorem storable_ref {rv : Rvalue} {src : Ty} {k : Kind} (h : Func.storable rv src (.ref k) = true) :
    Func.assignable src (.ref k) = true := by
  unfold Func.storable at h
  split at h <;> simp_all

/-- `StorageLive`: a fresh allocation, whose old references the checker invalidates. -/
theorem Inv.liveStmt {f : Func} {a : AState} {m : Mem} (inv : Inv f a m) (x : Local) :
    Inv f ((((a.invalidate x AState.every none).setLive x true).setInit x false).clearVal x) (m.set x Alloc.fresh) := by
  constructor
  · intro y hy hl
    by_cases e : y = x
    · subst e; simp [Alloc.fresh]
    · simp only [AState.clearVal_live, AState.setInit_live, AState.setLive_live, update_other _ _ e] at hl
      simpa [e] using inv.live y hy hl
  · intro y hy hi
    by_cases e : y = x
    · subst e; simp at hi
    · simp only [AState.clearVal_init, AState.setInit_init, update_other _ _ e] at hi
      simpa [e] using inv.init y hy hi
  · intro y hy
    by_cases e : y = x
    · subst e; simp [Alloc.fresh]
    · simpa [e] using inv.root y (by simpa [e] using hy)
  · intro r k t hr hi hint hv
    have hr' : r ≠ x := by intro e; subst e; simp at hi
    simp only [AState.clearVal_init, AState.setInit_init, update_other _ _ hr'] at hi
    simp only [AState.clearVal_refs, AState.setInit_refs, AState.setLive_refs] at hv
    obtain ⟨hv, hsel⟩ := AState.invalidate_valid hv
    have ht : t ≠ x := by intro e; exact hsel ⟨e, rfl, by simp⟩
    obtain ⟨tag, hc, hne, htr, hti, ha, q, hq, hcomp⟩ := inv.refs r k t hr hi hint hv
    exact ⟨tag, by simpa [hr'] using hc, hne, htr, hti, by simpa [ht] using ha, q, by simpa [ht] using hq, hcomp⟩
  · intro b tag h
    by_cases e : b = x
    · subst e
      have : tag = 0 := by
        simp only [Mem.set_allocs, update_same, Alloc.fresh] at h
        by_cases e0 : tag = 0
        · exact e0
        · simp [e0] at h
      subst this; simpa using inv.next_pos
    · exact inv.fresh b tag (by simpa [e] using h)
  · exact inv.next_pos
  · intro y hy
    exact VRangeOk.clearVal_set _ (inv.vrange y hy)
  · intro c hc
    exact GuardOk.clearVal_set _ (inv.guards c hc)

/-- `StorageDead`: the allocation dies, and the checker invalidates the references to it. -/
theorem Inv.deadStmt {f : Func} {a : AState} {m : Mem} (inv : Inv f a m) (x : Local) :
    Inv f ((((a.invalidate x AState.every none).setLive x false).setInit x false).clearVal x)
      (m.set x { m.allocs x with alive := false }) := by
  constructor
  · intro y hy hl
    by_cases e : y = x
    · subst e; simp at hl
    · simp only [AState.clearVal_live, AState.setInit_live, AState.setLive_live, update_other _ _ e] at hl
      simpa [e] using inv.live y hy hl
  · intro y hy hi
    by_cases e : y = x
    · subst e; simp at hi
    · simp only [AState.clearVal_init, AState.setInit_init, update_other _ _ e] at hi
      simpa [e] using inv.init y hy hi
  · intro y hy
    by_cases e : y = x
    · subst e; simp at hy
    · simpa [e] using inv.root y (by simpa [e] using hy)
  · intro r k t hr hi hint hv
    have hr' : r ≠ x := by intro e; subst e; simp at hi
    simp only [AState.clearVal_init, AState.setInit_init, update_other _ _ hr'] at hi
    simp only [AState.clearVal_refs, AState.setInit_refs, AState.setLive_refs] at hv
    obtain ⟨hv, hsel⟩ := AState.invalidate_valid hv
    have ht : t ≠ x := by intro e; exact hsel ⟨e, rfl, by simp⟩
    obtain ⟨tag, hc, hne, htr, hti, ha, q, hq, hcomp⟩ := inv.refs r k t hr hi hint hv
    exact ⟨tag, by simpa [hr'] using hc, hne, htr, hti, by simpa [ht] using ha, q, by simpa [ht] using hq, hcomp⟩
  · intro b tag h
    by_cases e : b = x
    · subst e; exact inv.fresh b tag (by simpa using h)
    · exact inv.fresh b tag (by simpa [e] using h)
  · exact inv.next_pos
  · intro y hy
    exact VRangeOk.clearVal_set _ (inv.vrange y hy)
  · intro c hc
    exact GuardOk.clearVal_set _ (inv.guards c hc)

/-- A write of an integer through a valid `&mut`: the checker's `writeDeref`. -/
theorem writeDeref_sound {f : Func} {a a' : AState} {m : Mem} {r : Local} {n : Int} (inv : Inv f a m)
    (h : f.writeDeref a r = some a') : (m.writePlace (.deref r) (.int n)).Good fun m' => Inv f a' m' := by
  unfold Func.writeDeref at h
  split at h
  · rename_i hc
    obtain ⟨hr, hl, hi, hty⟩ := by simpa using hc
    cases hv : a.refs r with
    | invalid => simp [hv] at h
    | valid k t =>
      cases k with
      | shared => simp [hv] at h
      | unique =>
        simp only [hv] at h
        split at h
        · rename_i hc2
          obtain ⟨ht, htint, htl⟩ := by simpa using hc2
          cases h
          have hrint : f.isInt r = false := by simp [Func.isInt, hty, Ty.intTy]
          unfold Mem.writePlace
          apply Res.Good.bind
          refine (target_sound inv hr hl hi hrint hv).mono ?_
          rintro ⟨m2, b, tag⟩ ⟨inv2, rfl, hcr, tag', htag, hne, -, -, halive, p, hp, hcompat⟩
          cases htag
          dsimp only
          obtain ⟨p', hp', -⟩ := compat_child (ak := .write) hcompat (fun _ => rfl)
          have root := inv2.root b halive
          have hacc := Alloc.access_eq (k := .write) halive root hp hp'
          simp only [hacc, Res.ofOption, Res.ok_bind, Res.pure_eq, Res.Good]
          have inv3 := Inv.access (ak := .write) inv2 halive hp hp' (keep := some r)
            (by
              intro r0 e; cases e
              exact ⟨hcr, fun k t' hk _ => by rw [hv] at hk; cases hk; rfl⟩)
            (fun e => absurd e hne)
          have inv4 := Inv.storeInt (n := n) inv3 htint
          simpa [accessWhich] using inv4
        · cases h
  · cases h

theorem callArgs_sound {f : Func} {a a' : AState} {m : Mem} {g : String} {i : Nat} {args : List CallArg}
    (inv : Inv f a m) (h : f.callArgs a args = some a') :
    (m.callArgs g i args).Good fun r => Inv f a' r.1 := by
  induction args generalizing a m i with
  | nil =>
    simp only [Func.callArgs, Option.some.injEq] at h
    subst h
    exact inv
  | cons arg rest ih =>
    cases arg with
    | value o =>
      simp only [Func.callArgs] at h
      cases h1 : f.intOperand a o with
      | none => simp [h1] at h
      | some a1 =>
        simp only [h1, Option.bind_eq_bind, Option.bind_some] at h
        unfold Mem.callArgs
        apply Res.Good.bind
        refine (int_sound inv h1).mono ?_
        rintro ⟨m1, n⟩ inv1
        apply Res.Good.bind
        refine (ih inv1 h).mono ?_
        rintro ⟨m2, ns⟩ inv2
        exact inv2
    | shared r =>
      simp only [Func.callArgs] at h
      cases h1 : f.intOperand a (.copy (.deref r)) with
      | none => simp [h1] at h
      | some a1 =>
        simp only [h1, Option.bind_eq_bind, Option.bind_some] at h
        unfold Mem.callArgs
        apply Res.Good.bind
        refine (int_sound inv h1).mono ?_
        rintro ⟨m1, n⟩ inv1
        apply Res.Good.bind
        refine (ih inv1 h).mono ?_
        rintro ⟨m2, ns⟩ inv2
        exact inv2
    | unique r =>
      simp only [Func.callArgs] at h
      cases h1 : f.writeDeref a r with
      | none => simp [h1] at h
      | some a1 =>
        simp only [h1, Option.bind_eq_bind, Option.bind_some] at h
        unfold Mem.callArgs
        apply Res.Good.bind
        refine (writeDeref_sound inv h1).mono ?_
        intro m1 inv1
        exact ih inv1 h

theorem IntTy.wrap_unsigned_bounds (ty : IntTy) (hs : ty.signed = false) (n : Int) :
    0 ≤ ty.wrap n ∧ ty.wrap n < (2 : Int) ^ ty.bits := by
  simp only [IntTy.wrap, hs, Bool.false_eq_true, ite_false]
  have hpos : (0 : Int) < (2 : Int) ^ ty.bits := by
    have : (0 : Nat) < 2 ^ ty.bits := Nat.two_pow_pos ty.bits
    exact_mod_cast this
  exact ⟨Int.emod_nonneg n (by omega), Int.emod_lt_of_pos n hpos⟩

theorem IntTy.wrap_signed_of_bounded {dst : IntTy} {b : Nat} {n : Int}
    (hs : dst.signed = true) (hb : b < dst.bits) (h0 : 0 ≤ n) (h1 : n < (2 : Int) ^ b) :
    dst.wrap n ≠ -1 := by
  simp only [IntTy.wrap, hs, ite_true]
  have hle_nat : 2 ^ b ≤ 2 ^ (dst.bits - 1) := Nat.pow_le_pow_right (by omega) (by omega)
  have hle : (2 : Int) ^ b ≤ (2 : Int) ^ (dst.bits - 1) := by exact_mod_cast hle_nat
  have h2_nat : 2 ^ dst.bits = 2 * 2 ^ (dst.bits - 1) := by
    cases hdb : dst.bits with
    | zero => omega
    | succ k => simp [Nat.pow_succ, Nat.mul_comm]
  have h2 : ((2 ^ dst.bits : Nat) : Int) = 2 * (2 : Int) ^ (dst.bits - 1) := by exact_mod_cast h2_nat
  have hmod : n % ((2 ^ dst.bits : Nat) : Int) = n := Int.emod_eq_of_lt h0 (by omega)
  rw [Int.bmod_def, hmod, h2]
  have hdiv : (2 * (2 : Int) ^ (dst.bits - 1) + 1) / 2 = (2 : Int) ^ (dst.bits - 1) := by omega
  rw [hdiv]
  split <;> omega

theorem rvalueGuard_ne {a : AState} {c t : Local} {rv : Rvalue} {s : Bool}
    (h : Func.rvalueGuard a c rv = .notNegOne t s) : t ≠ c := by
  unfold Func.rvalueGuard at h
  split at h
  · split at h
    · split at h
      · cases h
      · cases h; simp_all
    · cases h
  · split at h <;> cases h; simp_all
  · split at h <;> cases h; simp_all
  · split at h <;> cases h; simp_all
  · split at h <;> cases h; simp_all
  · split at h <;> cases h; simp_all
  · split at h <;> cases h; simp_all
  · cases h

theorem IntTy.wrap_wrap (ty : IntTy) (n : Int) : ty.wrap (ty.wrap n) = ty.wrap n := by
  unfold IntTy.wrap
  cases ty.signed with
  | false => simp [Int.emod_emod]
  | true => simp [Int.bmod_bmod]

theorem BinOp.eval_unsigned_bounds {op : BinOp} {ty : IntTy} {a b n : Int}
    (hs : (op.result ty).signed = false) (he : op.eval ty a b = .ok n) :
    0 ≤ n ∧ n < (2 : Int) ^ (op.result ty).bits := by
  cases op <;> simp only [BinOp.eval, BinOp.result] at hs he ⊢
  all_goals (try cases hs)
  all_goals (try simp only [IntTy.divide] at he)
  all_goals (try split at he)
  all_goals (try split at he)
  all_goals cases he
  all_goals first
    | exact IntTy.wrap_unsigned_bounds ty hs _
    | exact IntTy.wrap_unsigned_bounds ⟨64, false⟩ rfl _
    | omega

def VRangeVal (f : Func) (x : Local) (v : Value) : VRange → Prop
  | .any => True
  | .notNegOne => ∃ ty n, f.ty x = .int ty ∧ v = .int n ∧ ty.wrap n ≠ -1
  | .bounded b => ∃ n, v = .int n ∧ 0 ≤ n ∧ n < (2 : Int) ^ b

def GuardVal (f : Func) (m : Mem) (v : Value) : Guard → Prop
  | .none => True
  | .notNegOne y sense =>
    ∀ nc, v = .int nc →
      (if sense then nc ≠ 0 else nc = 0) →
      ∃ ty n, f.ty y = .int ty ∧ (m.allocs y).cell = some (.int n) ∧ ty.wrap n ≠ -1

theorem int_var_cell {f : Func} {a a' : AState} {m m' : Mem} {y : Local} {n : Int}
    (inv : Inv f a m) (h : f.intOperand a (.copy (.var y)) = some a')
    (he : m.int (.copy (.var y)) = .ok (m', n)) :
    (m.allocs y).cell = some (.int n) ∧ (∀ z, (m'.allocs z).cell = (m.allocs z).cell) := by
  simp only [Mem.int, Mem.operand, Mem.readPlace, Mem.readVar] at he
  cases hacc : (m.allocs y).access 0 .read with
  | none => simp [hacc, Res.ofOption] at he
  | some al =>
    simp only [hacc, Res.ofOption, Res.ok_bind] at he
    cases hc : al.cell with
    | none => simp [hc, Res.ofOption] at he
    | some v =>
      simp only [hc, Res.ofOption, Res.ok_bind] at he
      cases v with
      | ptr _ _ => simp at he
      | int nv =>
        simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at he
        obtain ⟨rfl, rfl⟩ := he
        have hcell : al.cell = (m.allocs y).cell := by
          unfold Alloc.access at hacc
          split at hacc
          · split at hacc
            · split at hacc
              · cases hacc; rfl
              · cases hacc
            · cases hacc
          · cases hacc
        refine ⟨hcell ▸ hc, fun z => by by_cases e : z = y <;> simp [e, hcell]⟩

theorem readDeref_cell {f : Func} {a a' : AState} {m m' : Mem} {r : Local} {ty : Ty} {rs : RState} {v : Value}
    (inv : Inv f a m) (h : f.readPlace a (.deref r) = some (a', ty, rs))
    (he : m.readPlace (.deref r) = .ok (m', v)) :
    ∀ k t, a'.refs r = .valid k t → f.inRange t = true ∧ (m'.allocs t).cell = some v := by
  simp only [Func.readPlace] at h
  split at h
  · rename_i hc
    obtain ⟨hr, hl, hi, hrf⟩ := hc
    cases href : a.refs r with
    | invalid => simp [href] at h
    | valid k0 t0 =>
      simp only [href] at h
      split at h
      · rename_i ht0
        simp only [Option.some.injEq, Prod.mk.injEq] at h
        obtain ⟨rfl, rfl, rfl⟩ := h
        intro k t hkt
        have hkeep : (a.invalidate t0 AState.uniques (some r)).refs r = a.refs r := by
          unfold AState.invalidate; simp [href]
        rw [hkeep, href] at hkt
        simp only [RState.valid.injEq] at hkt
        obtain ⟨rfl, rfl⟩ := hkt
        have hv0 := inv.refs r k0 t0 hr hi (by unfold Func.isInt; cases e : (f.ty r).intTy <;> simp_all) href
        obtain ⟨tag, hptr, _⟩ := hv0
        simp only [Mem.readPlace, Mem.target, Mem.readVar] at he
        cases hacc1 : (m.allocs r).access 0 .read with
        | none => simp [hacc1, Res.ofOption] at he
        | some al1 =>
          simp only [hacc1, Res.ofOption, Res.ok_bind] at he
          have hcell1 : al1.cell = (m.allocs r).cell := by
            unfold Alloc.access at hacc1
            split at hacc1
            · split at hacc1
              · split at hacc1
                · cases hacc1; rfl
                · cases hacc1
              · cases hacc1
            · cases hacc1
          rw [hcell1, hptr] at he
          simp only [Res.ofOption, Res.ok_bind, Res.pure_eq, Mem.set] at he
          cases hacc2 : (update m.allocs r al1 t0).access tag .read with
          | none => simp [hacc2] at he
          | some al2 =>
            simp only [hacc2, Res.ok_bind] at he
            cases hc2 : al2.cell with
            | none => simp [hc2] at he
            | some v0 =>
              simp only [hc2, Res.ok_bind, Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at he
              obtain ⟨rfl, rfl⟩ := he
              refine ⟨ht0.1, ?_⟩
              simp [update_same, hc2]
      · cases h
  · cases h

theorem int_deref_cell {f : Func} {a a' : AState} {m m' : Mem} {r : Local} {n : Int}
    (inv : Inv f a m) (h : f.intOperand a (.copy (.deref r)) = some a')
    (he : m.int (.copy (.deref r)) = .ok (m', n)) :
    ∀ k t, a'.refs r = .valid k t → f.inRange t = true ∧ (m'.allocs t).cell = some (.int n) := by
  simp only [Func.intOperand, Func.operand] at h
  split at h
  · rename_i hread
    cases h
    simp only [Mem.int, Mem.operand] at he
    cases hp : m.readPlace (.deref r) with
    | ub => simp [hp] at he
    | trap => simp [hp] at he
    | ok res =>
      obtain ⟨m1, v⟩ := res
      simp only [hp, Res.ok_bind] at he
      cases v with
      | ptr _ _ => simp at he
      | int n0 =>
        simp only [Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at he
        obtain ⟨rfl, rfl⟩ := he
        exact readDeref_cell inv hread hp
  · cases h

theorem operandOf_var_ty {f : Func} {a a' : AState} {y : Local} {ty : IntTy}
    (h : f.operandOf a (.copy (.var y)) ty = some a') :
    f.inRange y = true ∧ f.ty y = .int ty := by
  simp only [Func.operandOf, Func.operand, Func.readPlace] at h
  split at h
  · rename_i hc
    split at hc
    · rename_i hr
      simp only [Option.some.injEq, Prod.mk.injEq] at hc
      split at h
      · rename_i heq; exact ⟨hr.1, hc.2.1.trans (congrArg Ty.int (by simpa using heq))⟩
      · cases h
    · cases hc
  · cases h

theorem int_sound_val {f : Func} {a a' : AState} {m : Mem} {o : Operand} (inv : Inv f a m)
    (h : f.intOperand a o = some a') :
    (m.int o).Good fun r =>
      Inv f a' r.1 ∧
      (∀ c, o = .const c → r.2 = c ∧ r.1 = m) ∧
      (∀ y, o = .copy (.var y) → f.inRange y = true ∧ (r.1.allocs y).cell = some (.int r.2) ∧ ∀ z, (r.1.allocs z).cell = (m.allocs z).cell) := by
  have hi := int_sound inv h
  cases hres : m.int o with
  | ub => rw [hres] at hi; exact hi.elim
  | trap => trivial
  | ok r =>
    obtain ⟨m', n⟩ := r
    rw [hres] at hi
    refine ⟨hi, ?_, ?_⟩
    · intro c e; subst e
      simp only [Mem.int, Mem.operand, Res.pure_eq, Res.ok_bind, Res.ok.injEq, Prod.mk.injEq] at hres
      exact ⟨hres.2.symm, hres.1.symm⟩
    · intro y e; subst e
      obtain ⟨hcell, hcells⟩ := int_var_cell inv h hres
      have hry : f.inRange y = true := by
        simp only [Func.intOperand, Func.operand, Func.readPlace] at h
        split at h
        · rename_i hc
          split at hc
          · rename_i hr; exact hr.1
          · cases hc
        · cases h
      exact ⟨hry, by rw [hcells]; exact hcell, hcells⟩

theorem rvalue_sound {f : Func} {a a' : AState} {m : Mem} {rv : Rvalue} {ty : Ty} {rs : RState}
    (inv : Inv f a m) (h : f.rvalue a rv = some (a', ty, rs)) :
    (m.rvalue rv).Good fun r =>
      ReadOk f a' ty rs r ∧
      (∀ x, f.inRange x = true → Func.storable rv ty (f.ty x) = true →
        VRangeVal f x r.2 (f.rvalueVRange a' x rv) ∧ GuardVal f r.1 r.2 (Func.rvalueGuard a' x rv)) := by
  cases rv with
  | use o =>
    cases o with
    | const c =>
      simp only [Func.rvalue, Func.operand, Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl, rfl⟩ := h
      simp only [Mem.rvalue, Mem.operand, Res.pure_eq, Res.Good]
      refine ⟨⟨inv, trivial, fun _ _ h => by cases h⟩, fun x _ hst => ?_⟩
      refine ⟨?_, by simp [Func.rvalueGuard, GuardVal]⟩
      simp only [Func.rvalueVRange]
      cases htx : f.ty x with
      | ref _ => simp [Func.storable, htx] at hst
      | int tx =>
        simp only [Func.storable, htx] at hst
        simp only [htx]
        split
        · rename_i h1
          have hns : tx.signed = false := by simp_all
          simp only [IntTy.holds, hns, Bool.false_eq_true, ite_false, Bool.and_eq_true, decide_eq_true_eq] at hst
          exact ⟨c, rfl, hst.1, hst.2⟩
        · split
          · rename_i h2
            exact ⟨tx, c, htx, rfl, by simpa using h2⟩
          · trivial
    | copy p =>
      cases p with
      | var y =>
        simp only [Func.rvalue] at h
        have hok := operand_sound inv h
        simp only [Mem.rvalue]
        cases hres : m.operand (.copy (.var y)) with
        | ub => rw [hres] at hok; exact hok.elim
        | trap => trivial
        | ok r =>
          obtain ⟨m1, v⟩ := r
          rw [hres] at hok
          refine ⟨hok, fun x _ hst => ?_⟩
          have hry : f.inRange y = true := by
            simp only [Func.operand, Func.readPlace] at h
            split at h
            · rename_i hc; exact (by simpa using hc : f.inRange y = true ∧ _).1
            · cases h
          have hcell : (m1.allocs y).cell = some v := by
            simp only [Mem.operand, Mem.readPlace, Mem.readVar] at hres
            cases hacc : (m.allocs y).access 0 .read with
            | none => simp [hacc, Res.ofOption] at hres
            | some al =>
              simp only [hacc, Res.ofOption, Res.ok_bind] at hres
              cases hc : al.cell with
              | none => simp [hc, Res.ofOption] at hres
              | some vv =>
                simp only [hc, Res.ofOption, Res.ok_bind, Res.pure_eq, Res.ok.injEq, Prod.mk.injEq] at hres
                obtain ⟨rfl, rfl⟩ := hres
                simp [hc]
          refine ⟨?_, ?_⟩
          · simp only [Func.rvalueVRange]
            split
            · trivial
            · cases htx : f.ty x with
              | ref _ => simp only [htx]; trivial
              | int tx =>
                cases hty : f.ty y with
                | ref _ => simp only [htx, hty]; trivial
                | int tyy =>
                  simp only [htx, hty]
                  split
                  · rename_i heq
                    have heq' : tx = tyy := by simpa using heq
                    subst heq'
                    have hvry := hok.1.vrange y hry
                    cases hvr : a'.vrange y with
                    | any => trivial
                    | notNegOne =>
                      rw [hvr] at hvry
                      obtain ⟨ty0, n0, hty0, hc0, hne0⟩ := hvry
                      rw [hcell] at hc0; cases hc0
                      rw [hty] at hty0; cases hty0
                      exact ⟨tx, n0, htx, rfl, hne0⟩
                    | bounded b =>
                      rw [hvr] at hvry
                      obtain ⟨n0, hc0, h0, h1⟩ := hvry
                      rw [hcell] at hc0; cases hc0
                      exact ⟨n0, rfl, h0, h1⟩
                  · trivial
          · simp only [Func.rvalueGuard]
            have hgdy := hok.1.guards y hry
            cases hgd : a'.guards y with
            | none => simp only [hgd]; trivial
            | notNegOne t s =>
              simp only [hgd]
              split
              · trivial
              · rw [hgd] at hgdy
                intro nc hv hs
                subst hv
                exact hgdy nc hcell hs
      | deref r =>
        simp only [Func.rvalue] at h
        have hok := operand_sound inv h
        simp only [Mem.rvalue]
        cases hres : m.operand (.copy (.deref r)) with
        | ub => rw [hres] at hok; exact hok.elim
        | trap => trivial
        | ok res =>
          obtain ⟨m1, v⟩ := res
          rw [hres] at hok
          refine ⟨hok, fun x _ _ => ?_⟩
          refine ⟨?_, by simp [Func.rvalueGuard, GuardVal]⟩
          simp only [Func.rvalueVRange]
          cases hrf : a'.refs r with
          | invalid => simp only [hrf]; trivial
          | valid k t =>
            simp only [hrf]
            obtain ⟨hrt, hcell⟩ := readDeref_cell inv h hres k t hrf
            split
            · trivial
            · cases htx : f.ty x with
              | ref _ => simp only [htx]; trivial
              | int tx =>
                cases htt : f.ty t with
                | ref _ => simp only [htx, htt]; trivial
                | int tt =>
                  simp only [htx, htt]
                  split
                  · rename_i heq
                    have heq' : tx = tt := by simpa using heq
                    subst heq'
                    have hvrt := hok.1.vrange t hrt
                    cases hvr : a'.vrange t with
                    | any => trivial
                    | notNegOne =>
                      rw [hvr] at hvrt
                      obtain ⟨ty0, n0, hty0, hc0, hne0⟩ := hvrt
                      rw [hcell] at hc0; cases hc0
                      rw [htt] at hty0; cases hty0
                      exact ⟨tx, n0, htx, rfl, hne0⟩
                    | bounded b =>
                      rw [hvr] at hvrt
                      obtain ⟨n0, hc0, h0, h1⟩ := hvrt
                      rw [hcell] at hc0; cases hc0
                      exact ⟨n0, rfl, h0, h1⟩
                  · trivial
  | binop op ity x y =>
    simp only [Func.rvalue] at h
    cases h1 : f.operandOf a x ity with
    | none => simp [h1] at h
    | some a1 =>
      cases h2 : f.operandOf a1 y ity with
      | none => simp [h1, h2] at h
      | some a2 =>
        simp only [h1, h2, Option.bind_eq_bind, Option.bind_some] at h
        split at h
        · rename_i hdiv
          simp only [Option.some.injEq, Prod.mk.injEq] at h
          obtain ⟨rfl, rfl, rfl⟩ := h
          unfold Mem.rvalue
          apply Res.Good.bind
          refine (int_sound_val inv (Func.operandOf_int h1)).mono ?_
          rintro ⟨m1, n1⟩ ⟨inv1, hx_const, hx_var⟩
          dsimp only
          apply Res.Good.bind
          refine (int_sound_val inv1 (Func.operandOf_int h2)).mono ?_
          rintro ⟨m2, n2⟩ ⟨inv2, hy_const, hy_var⟩
          dsimp only
          have hgood : (op.eval ity n1 n2).Good fun _ => True := by
            refine BinOp.eval_good fun hop hs hmin => ?_
            simp only [Func.divOk] at hdiv
            rcases hop with rfl | rfl <;> simp only [hs, Bool.not_true, Bool.false_or, Bool.or_eq_true] at hdiv
            all_goals
              rcases hdiv with hdiv | hdiv
              · cases x with
                | const cx =>
                  obtain ⟨rfl, _⟩ := hx_const cx rfl
                  simp at hdiv; exact absurd hmin hdiv
                | copy _ => simp at hdiv
              · cases y with
                | const cy =>
                  obtain ⟨rfl, _⟩ := hy_const cy rfl
                  simpa using hdiv
                | copy py =>
                  cases py with
                  | deref _ => simp at hdiv
                  | var vy =>
                    obtain ⟨hrvy, hcy, _⟩ := hy_var vy rfl
                    obtain ⟨_, htyvy⟩ := operandOf_var_ty h2
                    have hvry := inv2.vrange vy hrvy
                    have heq : a2.vrange vy = .notNegOne := by simpa using hdiv
                    rw [heq] at hvry
                    obtain ⟨ty0, n0, hty0, hc0, hne0⟩ := hvry
                    rw [hcy] at hc0; cases hc0
                    rw [htyvy] at hty0; cases hty0
                    exact hne0
          cases hev : op.eval ity n1 n2 with
          | ub => rw [hev] at hgood; exact hgood.elim
          | trap => simp [Res.Good]
          | ok res =>
            simp only [Res.pure_eq, Res.Good]
            refine ⟨⟨inv2, trivial, fun _ _ h => by cases h⟩, fun dst _ _ => ?_⟩
            refine ⟨?_, ?_⟩
            · simp only [Func.rvalueVRange]
              split
              · rename_i hns
                exact ⟨res, rfl, BinOp.eval_unsigned_bounds (by simpa using hns) hev⟩
              · trivial
            · unfold Func.rvalueGuard
              split
              · rename_i heq; cases heq
              · rename_i vy cy heq; cases heq
                split
                · rename_i hcnd
                  obtain ⟨_, htyvy⟩ := operandOf_var_ty h1
                  obtain ⟨_, hcx, _⟩ := hx_var vy rfl
                  obtain ⟨hn2, hm2⟩ := hy_const cy rfl
                  dsimp only at hcx hn2 hm2
                  intro nc hnc hs
                  cases hnc
                  simp only [Bool.false_eq_true, ite_false] at hs
                  simp only [BinOp.eval, Res.ok.injEq] at hev
                  have hge : ity.wrap cy ≥ -1 := by simp_all
                  have hnotle : ¬(ity.wrap n1 ≤ ity.wrap cy) := by
                    intro hle; rw [hn2] at hev; simp [hle] at hev; omega
                  exact ⟨ity, n1, htyvy, hm2 ▸ hcx, by omega⟩
                · trivial
              · rename_i vy cy heq; cases heq
                split
                · rename_i hcnd
                  obtain ⟨_, htyvy⟩ := operandOf_var_ty h1
                  obtain ⟨_, hcx, _⟩ := hx_var vy rfl
                  obtain ⟨hn2, hm2⟩ := hy_const cy rfl
                  dsimp only at hcx hn2 hm2
                  intro nc hnc hs
                  cases hnc
                  simp only [Bool.false_eq_true, ite_false] at hs
                  simp only [BinOp.eval, Res.ok.injEq] at hev
                  have hge : ity.wrap cy ≥ 0 := by simp_all
                  have hnotlt : ¬(ity.wrap n1 < ity.wrap cy) := by
                    intro hlt; rw [hn2] at hev; simp [hlt] at hev; omega
                  exact ⟨ity, n1, htyvy, hm2 ▸ hcx, by omega⟩
                · trivial
              · rename_i cx vy heq; cases heq
                split
                · rename_i hcnd
                  obtain ⟨_, htyvy⟩ := operandOf_var_ty h2
                  obtain ⟨_, hcy, _⟩ := hy_var vy rfl
                  obtain ⟨hn1, _⟩ := hx_const cx rfl
                  dsimp only at hcy hn1
                  intro nc hnc hs
                  cases hnc
                  simp only [ite_true] at hs
                  simp only [BinOp.eval, Res.ok.injEq] at hev
                  have hge : ity.wrap cx ≥ -1 := by simp_all
                  have hlt : ity.wrap cx < ity.wrap n2 := by
                    by_cases hlt : ity.wrap cx < ity.wrap n2
                    · exact hlt
                    · rw [hn1] at hev; simp [hlt] at hev; exact absurd hev.symm hs
                  exact ⟨ity, n2, htyvy, hcy, by omega⟩
                · trivial
              · rename_i cx vy heq; cases heq
                split
                · rename_i hcnd
                  obtain ⟨_, htyvy⟩ := operandOf_var_ty h2
                  obtain ⟨_, hcy, _⟩ := hy_var vy rfl
                  obtain ⟨hn1, _⟩ := hx_const cx rfl
                  dsimp only at hcy hn1
                  intro nc hnc hs
                  cases hnc
                  simp only [ite_true] at hs
                  simp only [BinOp.eval, Res.ok.injEq] at hev
                  have hge : ity.wrap cx ≥ 0 := by simp_all
                  have hle : ity.wrap cx ≤ ity.wrap n2 := by
                    by_cases hle : ity.wrap cx ≤ ity.wrap n2
                    · exact hle
                    · rw [hn1] at hev; simp [hle] at hev; exact absurd hev.symm hs
                  exact ⟨ity, n2, htyvy, hcy, by omega⟩
                · trivial
              · rename_i vy cy heq; cases heq
                split
                · rename_i hcnd
                  obtain ⟨_, htyvy⟩ := operandOf_var_ty h1
                  obtain ⟨_, hcx, _⟩ := hx_var vy rfl
                  obtain ⟨hn2, hm2⟩ := hy_const cy rfl
                  dsimp only at hcx hn2 hm2
                  intro nc hnc hs
                  cases hnc
                  simp only [Bool.false_eq_true, ite_false] at hs
                  simp only [BinOp.eval, Res.ok.injEq] at hev
                  have heq1 : ity.wrap cy = -1 := by simp_all
                  have hne : ity.wrap n1 ≠ ity.wrap cy := by
                    intro heq; rw [hn2] at hev; simp [heq] at hev; omega
                  exact ⟨ity, n1, htyvy, hm2 ▸ hcx, heq1 ▸ hne⟩
                · trivial
              · rename_i vy cy heq; cases heq
                split
                · rename_i hcnd
                  obtain ⟨_, htyvy⟩ := operandOf_var_ty h1
                  obtain ⟨_, hcx, _⟩ := hx_var vy rfl
                  obtain ⟨hn2, hm2⟩ := hy_const cy rfl
                  dsimp only at hcx hn2 hm2
                  intro nc hnc hs
                  cases hnc
                  simp only [ite_true] at hs
                  simp only [BinOp.eval, Res.ok.injEq] at hev
                  have heq1 : ity.wrap cy = -1 := by simp_all
                  have hne : ity.wrap n1 ≠ ity.wrap cy := by
                    intro heq; rw [hn2] at hev; simp [heq] at hev; exact absurd hev.symm hs
                  exact ⟨ity, n1, htyvy, hm2 ▸ hcx, heq1 ▸ hne⟩
                · trivial
              · trivial
        · cases h
  | cast ity o =>
    simp only [Func.rvalue] at h
    cases h1 : f.intOperand a o with
    | none => simp [h1] at h
    | some a1 =>
      simp only [h1, Option.bind_eq_bind, Option.bind_some, Option.pure_def, Option.some.injEq,
        Prod.mk.injEq] at h
      obtain ⟨rfl, rfl, rfl⟩ := h
      simp only [Mem.rvalue]
      have hi := int_sound_val inv h1
      cases hres : m.int o with
      | ub => rw [hres] at hi; exact hi.elim
      | trap => simp [Res.Good]
      | ok res =>
        obtain ⟨m1, n1⟩ := res
        rw [hres] at hi
        obtain ⟨inv1, _, ho_var⟩ := hi
        simp only [Res.ok_bind, Res.pure_eq, Res.Good]
        refine ⟨⟨inv1, trivial, fun _ _ h => by cases h⟩, fun dst _ hst => ?_⟩
        refine ⟨?_, by simp [Func.rvalueGuard, GuardVal]⟩
        cases o with
        | const _ =>
          simp only [Func.rvalueVRange]
          split
          · rename_i hns; exact ⟨ity.wrap n1, rfl, IntTy.wrap_unsigned_bounds ity (by simpa using hns) n1⟩
          · trivial
        | copy p =>
          cases p with
          | deref r =>
            simp only [Func.rvalueVRange]
            split
            · rename_i hns; exact ⟨ity.wrap n1, rfl, IntTy.wrap_unsigned_bounds ity (by simpa using hns) n1⟩
            · rename_i hs
              have hst' : f.ty dst = .int ity := by
                simp only [Func.storable, Func.assignable] at hst
                cases htd : f.ty dst <;> simp_all
              cases hrf : a1.refs r with
              | invalid => simp only [hrf]; trivial
              | valid k t =>
                simp only [hrf]
                cases hvr : a1.vrange t with
                | any => simp only [hvr]; trivial
                | notNegOne => simp only [hvr]; trivial
                | bounded b =>
                  simp only [hvr]
                  split
                  · rename_i hlt
                    obtain ⟨hrt, hct⟩ := int_deref_cell inv h1 hres k t hrf
                    have hvrt := inv1.vrange t hrt
                    rw [hvr] at hvrt
                    obtain ⟨n0, hc0, h0, h1b⟩ := hvrt
                    rw [hct] at hc0; cases hc0
                    have hs' : ity.signed = true := by cases e : ity.signed <;> simp_all
                    have hne := IntTy.wrap_signed_of_bounded hs' (by simpa using hlt) h0 h1b
                    exact ⟨ity, ity.wrap n1, hst', rfl, by rw [IntTy.wrap_wrap]; exact hne⟩
                  · trivial
          | var vy =>
            simp only [Func.rvalueVRange]
            split
            · rename_i hns; exact ⟨ity.wrap n1, rfl, IntTy.wrap_unsigned_bounds ity (by simpa using hns) n1⟩
            · rename_i hs
              have hst' : f.ty dst = .int ity := by
                simp only [Func.storable, Func.assignable] at hst
                cases htd : f.ty dst <;> simp_all
              cases hvr : a1.vrange vy with
              | any => simp only [hvr]; trivial
              | notNegOne => simp only [hvr]; trivial
              | bounded b =>
                simp only [hvr]
                split
                · rename_i hlt
                  obtain ⟨hrvy, hcy, _⟩ := ho_var vy rfl
                  have hvry := inv1.vrange vy hrvy
                  rw [hvr] at hvry
                  obtain ⟨n0, hc0, h0, h1b⟩ := hvry
                  rw [hcy] at hc0; cases hc0
                  have hs' : ity.signed = true := by cases e : ity.signed <;> simp_all
                  have hne := IntTy.wrap_signed_of_bounded hs' (by simpa using hlt) h0 h1b
                  exact ⟨ity, ity.wrap n1, hst', rfl, by rw [IntTy.wrap_wrap]; exact hne⟩
                · trivial
  | borrow k x =>
    simp only [Func.rvalue] at h
    split at h
    · rename_i hc
      obtain ⟨hr, hx, hl, -⟩ := by simpa using hc
      cases h
      unfold Mem.rvalue
      refine (borrow_sound inv hr hx hl).mono ?_
      rintro ⟨m', v⟩ ⟨inv', hv⟩
      refine ⟨⟨inv', ?_, fun k' t' e _ => by cases e; exact hv⟩, fun _ _ _ => ⟨by simp [Func.rvalueVRange, VRangeVal], by simp [Func.rvalueGuard, GuardVal]⟩⟩
      obtain ⟨tag, rfl, _⟩ := hv
      trivial
    · cases h
  | call g ity args =>
    simp only [Func.rvalue] at h
    split at h
    · cases h1 : f.callArgs a args with
      | none => simp [h1] at h
      | some a1 =>
        simp only [h1, Option.bind_eq_bind, Option.bind_some, Option.pure_def, Option.some.injEq,
          Prod.mk.injEq] at h
        obtain ⟨rfl, rfl, rfl⟩ := h
        unfold Mem.rvalue
        apply Res.Good.bind
        refine (callArgs_sound inv h1).mono ?_
        rintro ⟨m1, ns⟩ inv1
        dsimp only
        cases m1.calls.result m1.made g ns with
        | some n =>
          refine ⟨⟨⟨inv1.live, inv1.init, inv1.root, inv1.refs, inv1.fresh, inv1.next_pos, inv1.vrange, inv1.guards⟩, trivial, fun _ _ h => by cases h⟩, fun _ _ _ => ?_⟩
          refine ⟨?_, by simp [Func.rvalueGuard, GuardVal]⟩
          simp only [Func.rvalueVRange]
          split
          · rename_i hns; exact ⟨ity.wrap n, rfl, IntTy.wrap_unsigned_bounds ity (by simpa using hns) n⟩
          · trivial
        | none => trivial
    · cases h

/-- Every statement the checker accepts runs without undefined behavior, into a memory where what
the checker knows next holds. -/
theorem exec_sound {f : Func} {a a' : AState} {m : Mem} {s : Stmt} (inv : Inv f a m)
    (h : f.stmt a s = some a') : (m.exec s).Good fun m' => Inv f a' m' := by
  cases s with
  | assign p rv =>
    cases p with
    | var x =>
      simp only [Func.stmt] at h
      cases h1 : f.rvalue a rv with
      | none => simp [h1] at h
      | some res =>
        obtain ⟨a1, ty, r⟩ := res
        simp only [h1, Option.bind_eq_bind, Option.bind_some] at h
        split at h
        · rename_i hc
          obtain ⟨hr, hl, hasg⟩ := by simpa using hc
          cases h
          unfold Mem.exec
          apply Res.Good.bind
          refine (rvalue_sound inv h1).mono ?_
          rintro ⟨m1, v⟩ ⟨⟨inv1, hfit, hval⟩, hvg⟩
          dsimp only
          have alive := inv1.live x hr hl
          have root := inv1.root x alive
          have hacc := Alloc.access_eq (k := .write) alive root root (Perm.child_active .write)
          simp only [Mem.writePlace, hacc, Res.ofOption, Res.ok_bind, Res.pure_eq, Res.Good]
          have inv2 := Inv.access (ak := .write) inv1 alive root (Perm.child_active _) (keep := none)
            (by intro r0 h; cases h) (fun _ => rfl)
          have hconst : ∀ n, rv = .use (.const n) → ∃ t, ty = .int t := by
            intro n e; subst e
            simp only [Func.rvalue, Func.operand, Option.some.injEq, Prod.mk.injEq] at h1
            exact ⟨_, h1.2.1.symm⟩
          have inv3 := Inv.store (x := x) (v := v) (r := r) inv2 (fits_storable hasg hfit hconst) (by
            intro hint k t hrt
            obtain ⟨kx, hkx⟩ := ty_of_isInt_false hint
            have hty := assignable_ref (storable_ref (hkx ▸ hasg))
            have hv := hval k t hrt hty
            have hti : f.isInt t = true := by obtain ⟨_, _, _, _, h, _⟩ := hv; exact h
            exact hv.set _ (by intro e; subst e; simp [hint] at hti))
          obtain ⟨hvr_val, hgd_val⟩ := hvg x hr hasg
          have inv3' : Inv f ((((a1.invalidate x AState.every none).setInit x true).setRef x r).clearVal x)
              (m1.set x { (m1.allocs x).after 0 .write .active with cell := some v }) := by
            simpa [accessWhich] using inv3
          refine ⟨inv3'.live, inv3'.init, inv3'.root, inv3'.refs, inv3'.fresh, inv3'.next_pos, ?_, ?_⟩
          · intro y hy
            by_cases e : y = x
            · subst e
              simp only [AState.setGuard_vrange, AState.setVRange, update_same]
              cases hvr : f.rvalueVRange a1 y rv with
              | any => trivial
              | notNegOne =>
                rw [hvr] at hvr_val
                obtain ⟨ty0, n0, hty0, rfl, hne0⟩ := hvr_val
                exact ⟨ty0, n0, hty0, by simp, hne0⟩
              | bounded b =>
                rw [hvr] at hvr_val
                obtain ⟨n0, rfl, h0, h1b⟩ := hvr_val
                exact ⟨n0, by simp, h0, h1b⟩
            · simp only [AState.setGuard_vrange, AState.setVRange, update_other _ _ e]
              exact inv3'.vrange y hy
          · intro c hc
            by_cases e : c = x
            · subst e
              simp only [AState.setGuard, update_same]
              cases hgd : Func.rvalueGuard a1 c rv with
              | none => trivial
              | notNegOne t s =>
                rw [hgd] at hgd_val
                have htne : t ≠ c := rvalueGuard_ne hgd
                intro nc hnc hs
                simp only [Mem.set_allocs, update_same, Option.some.injEq] at hnc
                obtain ⟨ty0, n0, hty0, hct, hne0⟩ := hgd_val nc hnc hs
                exact ⟨ty0, n0, hty0, by simpa [htne] using hct, hne0⟩
            · simp only [AState.setGuard, update_other _ _ e]
              exact inv3'.guards c hc
        · cases h
    | deref r =>
      simp only [Func.stmt] at h
      cases h1 : f.rvalue a rv with
      | none => simp [h1] at h
      | some res =>
        obtain ⟨a1, ty, rs⟩ := res
        simp only [h1, Option.bind_eq_bind, Option.bind_some] at h
        split at h
        · rename_i hc
          obtain ⟨hr, hl, hi, hty, hint⟩ := by simpa using hc
          cases hv : a1.refs r with
          | invalid => simp [hv] at h
          | valid k t =>
            cases k with
            | shared => simp [hv] at h
            | unique =>
              simp only [hv] at h
              split at h
              · rename_i hc2
                obtain ⟨ht, htint, htl⟩ := by simpa using hc2
                cases h
                unfold Mem.exec
                apply Res.Good.bind
                refine (rvalue_sound inv h1).mono ?_
                rintro ⟨m1, v⟩ ⟨⟨inv1, hfit, -⟩, -⟩
                dsimp only
                cases ty with
                | ref _ => simp [Ty.intTy] at hint
                | int ity =>
                  cases v with
                  | ptr _ _ => exact absurd hfit (by simp [fits])
                  | int n =>
                    have hw : f.writeDeref a1 r = some (((a1.invalidate t AState.every (some r)).setInit t true).clearVal t) := by
                      simp [Func.writeDeref, hr, hl, hi, hty, hv, ht, htint, htl]
                    exact writeDeref_sound inv1 hw
              · cases h
        · cases h
  | live x =>
    simp only [Func.stmt] at h
    split at h
    · cases h
      simp only [Mem.exec, Res.pure_eq, Res.Good]
      exact inv.liveStmt x
    · cases h
  | dead x =>
    simp only [Func.stmt] at h
    split at h
    · cases h
      simp only [Mem.exec, Res.pure_eq, Res.Good]
      exact inv.deadStmt x
    · cases h


/-! ## Control flow -/

theorem Func.implies_spec {f : Func} {a b : AState} (h : f.implies a b = true) {x : Local}
    (hx : f.inRange x = true) :
    (b.live x = true → a.live x = true) ∧ (b.init x = true → a.init x = true) ∧
      (∀ k t, b.refs x = .valid k t → a.refs x = .valid k t) ∧
      (b.vrange x ≠ .any → a.vrange x = b.vrange x) ∧
      (b.guards x ≠ .none → a.guards x = b.guards x) := by
  unfold Func.implies at h
  have hx' : x ∈ List.range f.locals.length := List.mem_range.mpr (by simpa [Func.inRange] using hx)
  have := List.all_eq_true.mp h x hx'
  simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at this
  obtain ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩ := this
  refine ⟨fun hb => ?_, fun hb => ?_, fun k t hv => ?_, fun hvr => ?_, fun hgd => ?_⟩
  · rcases h1 with h1 | h1 <;> simp_all
  · rcases h2 with h2 | h2 <;> simp_all
  · simp only [hv] at h3; simpa using h3
  · cases e : b.vrange x <;> simp_all
  · cases e : b.guards x <;> simp_all

theorem Inv.weaken {f : Func} {a b : AState} {m : Mem} (inv : Inv f a m) (h : f.implies a b = true) :
    Inv f b m :=
  ⟨fun x hx hl => inv.live x hx ((f.implies_spec h hx).1 hl),
   fun x hx hi => inv.init x hx ((f.implies_spec h hx).2.1 hi),
   inv.root,
   fun r k t hr hi hint hv => inv.refs r k t hr ((f.implies_spec h hr).2.1 hi) hint ((f.implies_spec h hr).2.2.1 k t hv),
   inv.fresh, inv.next_pos,
   fun x hx => by
     by_cases e : b.vrange x = .any
     · rw [e]; trivial
     · rw [← (f.implies_spec h hx).2.2.2.1 e]; exact inv.vrange x hx,
   fun c hc => by
     by_cases e : b.guards c = .none
     · rw [e]; trivial
     · rw [← (f.implies_spec h hc).2.2.2.2 e]; exact inv.guards c hc⟩

theorem Inv.entry (f : Func) (args : List Int) (calls : Calls) (hargs : args.length = f.params)
    (hp : f.params ≤ f.locals.length) (hint : ∀ x, x < f.params → f.isInt x = true) :
    Inv f f.entryState (f.entry args calls) := by
  constructor
  · intro x hx _
    simp only [Func.inRange, decide_eq_true_eq] at hx
    simp [Func.entry, hx, Alloc.fresh]
  · intro x hx hi
    simp only [Func.inRange, decide_eq_true_eq] at hx
    have hi' : x < f.params := by simpa [Func.entryState] using hi
    have hxa : x < args.length := hargs ▸ hi'
    have hx' := hint x hi'
    refine ⟨f.argument x args[x], by simp [Func.entry, hx, hi', hxa], ?_⟩
    unfold Func.argument typed
    unfold Func.isInt at hx'
    cases e : f.ty x <;> simp_all [Ty.intTy, Func.isInt]
  · intro x hx
    by_cases e : x < f.locals.length <;> simp_all [Func.entry, Alloc.fresh]
  · intro r k t _ _ _ hv
    simp [Func.entryState] at hv
  · intro b tag h
    show tag < 1
    by_cases e : b < f.locals.length <;> by_cases e0 : tag = 0 <;> simp_all [Func.entry, Alloc.fresh]
  · show 0 < 1
    exact Nat.zero_lt_one
  · intro x hx
    simp only [Func.entryState]
    by_cases hxp : x < f.params
    · simp only [if_pos hxp]
      cases htx : f.ty x with
      | ref _ => trivial
      | int ty =>
        by_cases hns : ty.signed = false
        · simp only [hns, Bool.not_false, ite_true]
          have hx' : x < f.locals.length := by simpa [Func.inRange] using hx
          have hxa : x < args.length := hargs ▸ hxp
          refine ⟨ty.wrap args[x], ?_, IntTy.wrap_unsigned_bounds ty hns args[x]⟩
          simp [Func.entry, hx', hxp, hxa, Func.argument, htx]
        · have hs : ty.signed = true := by cases e : ty.signed <;> simp_all
          simp only [hs, Bool.not_true, Bool.false_eq_true, ite_false]; trivial
    · simp only [if_neg hxp]; trivial
  · intro _ _; trivial

/-- The successors a verified block may enter, each with a state its own verified state follows from. -/
def SuccOk (f : Func) (cert : List (Option AState)) (succs : List (Label × AState)) : Prop :=
  ∀ l s, (l, s) ∈ succs → l < f.blocks.length ∧ ∃ tgt, cert[l]? = some (some tgt) ∧ f.implies s tgt = true

theorem Func.verify_entry {f : Func} {cert : List (Option AState)} (h : f.verify cert = true) :
    0 < f.blocks.length ∧ f.params ≤ f.locals.length ∧ (∀ x, x < f.params → f.isInt x = true) ∧
      ∃ a0, cert[0]? = some (some a0) ∧ f.implies f.entryState a0 = true := by
  unfold Func.verify at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨hb, hp⟩, hints⟩, hrest⟩ := h
  refine ⟨hb, hp, fun x hx => ?_, ?_⟩
  · have := List.all_eq_true.mp hints x (List.mem_range.mpr hx)
    simpa [Func.isInt] using this
  · split at hrest
    · rename_i a0 hc
      simp only [Bool.and_eq_true] at hrest
      exact ⟨a0, hc, hrest.1⟩
    · cases hrest

theorem Func.verify_block {f : Func} {cert : List (Option AState)} (h : f.verify cert = true)
    {b : Label} {blk : Block} {a : AState} (hc : cert[b]? = some (some a)) (hb : f.blocks[b]? = some blk) :
    ∃ out succs, f.stmts a blk.stmts = some out ∧ f.terminator out blk.term = some succs ∧
      SuccOk f cert succs := by
  unfold Func.verify at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨_, hrest⟩ := h
  split at hrest
  · simp only [Bool.and_eq_true] at hrest
    have hlt : b < f.blocks.length := (List.getElem?_eq_some_iff.mp hb).1
    have := List.all_eq_true.mp hrest.2 b (List.mem_range.mpr hlt)
    rw [hc, hb] at this
    simp only at this
    split at this
    · rename_i out hout
      split at this
      · rename_i succs hsuccs
        refine ⟨out, succs, hout, hsuccs, fun l s hmem => ?_⟩
        have := List.all_eq_true.mp this (l, s) hmem
        simp only at this
        split at this
        · rename_i tgt htgt
          simp only [Bool.and_eq_true, decide_eq_true_eq] at this
          exact ⟨this.1, tgt, htgt, this.2⟩
        · cases this
      · cases this
    · cases this
  · cases hrest

/-- A state the checker vouches for: it has not reached undefined behavior, and a running one sits
in a block whose remaining statements and terminator the checker accepted from a state its memory
satisfies. -/
def Safe (f : Func) (cert : List (Option AState)) (s : State) : Prop :=
  match s.status with
  | .ub => False
  | .running b i => ∃ blk a out succs, f.blocks[b]? = some blk ∧ Inv f a s.mem ∧
      f.stmts a (blk.stmts.drop i) = some out ∧ f.terminator out blk.term = some succs ∧ SuccOk f cert succs
  | _ => True

theorem Safe.enter {f : Func} {cert : List (Option AState)} (hver : f.verify cert = true)
    {l : Label} {s tgt : AState} {m : Mem} (hl : l < f.blocks.length) (htgt : cert[l]? = some (some tgt))
    (hs : f.implies s tgt = true) (inv : Inv f s m) : Safe f cert { mem := m, status := .running l 0 } := by
  have hb : f.blocks[l]? = some f.blocks[l] := List.getElem?_eq_getElem hl
  obtain ⟨out, succs, hout, hterm, hsucc⟩ := f.verify_block hver htgt hb
  exact ⟨f.blocks[l], tgt, out, succs, hb, inv.weaken hs, by simpa using hout, hterm, hsucc⟩

theorem Func.step_safe {f : Func} {cert : List (Option AState)} (hver : f.verify cert = true)
    {s : State} (hs : Safe f cert s) : Safe f cert (f.step s) := by
  obtain ⟨mem, status⟩ := s
  cases status with
  | running b i =>
    obtain ⟨blk, a, out, succs, hblk, inv, hstmts, hterm, hsucc⟩ := hs
    cases hst : blk.stmts[i]? with
    | some st =>
      have hlt : i < blk.stmts.length := (List.getElem?_eq_some_iff.mp hst).1
      have hsteq : blk.stmts[i] = st := (List.getElem?_eq_some_iff.mp hst).2
      rw [List.drop_eq_getElem_cons hlt, hsteq] at hstmts
      simp only [Func.stmts] at hstmts
      cases h1 : f.stmt a st with
      | none => simp [h1] at hstmts
      | some a' =>
        simp only [h1, Option.bind_eq_bind, Option.bind_some] at hstmts
        have good := exec_sound inv h1
        simp only [Func.step, hblk, hst]
        cases hex : mem.exec st with
        | ok m' =>
          simp only [hex, Res.Good] at good
          exact ⟨blk, a', out, succs, hblk, good, hstmts, hterm, hsucc⟩
        | trap => simp [Safe]
        | ub => rw [hex] at good; exact good.elim
    | none =>
      have hle : blk.stmts.length ≤ i := List.getElem?_eq_none_iff.mp hst
      rw [List.drop_eq_nil_of_le hle] at hstmts
      simp only [Func.stmts, Option.some.injEq] at hstmts
      subst hstmts
      simp only [Func.step, hblk, hst]
      cases ht : blk.term with
      | goto l =>
        rw [ht] at hterm
        simp only [Func.terminator, Option.some.injEq] at hterm
        subst hterm
        obtain ⟨hl, tgt, htgt, himp⟩ := hsucc l a (by simp)
        exact Safe.enter hver hl htgt himp inv
      | branch c yes no =>
        rw [ht] at hterm
        simp only [Func.terminator] at hterm
        cases h1 : f.intOperand a c with
        | none => simp [h1] at hterm
        | some a1 =>
          simp only [h1, Option.bind_eq_bind, Option.bind_some] at hterm
          have good := int_sound_val (m := mem) inv h1
          cases hc : mem.int c with
          | ok r =>
            obtain ⟨m', n⟩ := r
            simp only [hc, Res.Good] at good
            obtain ⟨inv1, _, hvar⟩ := good
            simp only [ht, hc]
            cases c with
            | const _ =>
              simp only [Option.pure_def, Option.some.injEq] at hterm
              subst hterm
              by_cases hn : n = 0
              · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc no a1 (by simp)
                simpa [hn] using Safe.enter hver hl htgt himp inv1
              · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc yes a1 (by simp)
                simpa [hn] using Safe.enter hver hl htgt himp inv1
            | copy p =>
              cases p with
              | deref _ =>
                simp only [Option.pure_def, Option.some.injEq] at hterm
                subst hterm
                by_cases hn : n = 0
                · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc no a1 (by simp)
                  simpa [hn] using Safe.enter hver hl htgt himp inv1
                · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc yes a1 (by simp)
                  simpa [hn] using Safe.enter hver hl htgt himp inv1
              | var cv =>
                obtain ⟨hrcv, hccv, _⟩ := hvar cv rfl
                have hgd := inv1.guards cv hrcv
                cases hgc : a1.guards cv with
                | none =>
                  simp only [hgc, Option.pure_def, Option.some.injEq] at hterm
                  subst hterm
                  by_cases hn : n = 0
                  · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc no a1 (by simp)
                    simpa [hn] using Safe.enter hver hl htgt himp inv1
                  · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc yes a1 (by simp)
                    simpa [hn] using Safe.enter hver hl htgt himp inv1
                | notNegOne y sense =>
                  rw [hgc] at hgd
                  cases sense with
                  | true =>
                    simp only [hgc, Option.pure_def, Option.some.injEq] at hterm
                    subst hterm
                    by_cases hn : n = 0
                    · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc no a1 (by simp)
                      simpa [hn] using Safe.enter hver hl htgt himp inv1
                    · have inv_yes : Inv f (a1.setVRange y .notNegOne) m' :=
                        ⟨inv1.live, inv1.init, inv1.root, inv1.refs, inv1.fresh, inv1.next_pos,
                         fun z hz => by
                           by_cases e : z = y
                           · subst e; simp only [AState.setVRange, update_same]; exact hgd n hccv hn
                           · simp only [AState.setVRange, update_other _ _ e]; exact inv1.vrange z hz,
                         inv1.guards⟩
                      obtain ⟨hl, tgt, htgt, himp⟩ := hsucc yes (a1.setVRange y .notNegOne) (by simp)
                      simpa [hn] using Safe.enter hver hl htgt himp inv_yes
                  | false =>
                    simp only [hgc, Option.pure_def, Option.some.injEq] at hterm
                    subst hterm
                    by_cases hn : n = 0
                    · have inv_no : Inv f (a1.setVRange y .notNegOne) m' :=
                        ⟨inv1.live, inv1.init, inv1.root, inv1.refs, inv1.fresh, inv1.next_pos,
                         fun z hz => by
                           by_cases e : z = y
                           · subst e; simp only [AState.setVRange, update_same]; exact hgd n hccv hn
                           · simp only [AState.setVRange, update_other _ _ e]; exact inv1.vrange z hz,
                         inv1.guards⟩
                      obtain ⟨hl, tgt, htgt, himp⟩ := hsucc no (a1.setVRange y .notNegOne) (by simp)
                      simpa [hn] using Safe.enter hver hl htgt himp inv_no
                    · obtain ⟨hl, tgt, htgt, himp⟩ := hsucc yes a1 (by simp)
                      simpa [hn] using Safe.enter hver hl htgt himp inv1
          | trap => simp [ht, hc, Safe]
          | ub => rw [hc] at good; exact good.elim
      | ret o =>
        rw [ht] at hterm
        simp only [Func.terminator] at hterm
        cases h1 : f.intOperand a o with
        | none => simp [h1] at hterm
        | some a1 =>
          have good := int_sound (m := mem) inv h1
          cases hc : mem.int o with
          | ok r => simp [ht, hc, Safe]
          | trap => simp [ht, hc, Safe]
          | ub => rw [hc] at good; exact good.elim
      | unreachable =>
        rw [ht] at hterm
        simp [Func.terminator] at hterm
  | done v => exact hs
  | trap => exact hs
  | ub => exact hs.elim

theorem Func.run_safe {f : Func} {cert : List (Option AState)} (hver : f.verify cert = true) :
    ∀ (n : Nat) (s : State), Safe f cert s → Safe f cert (f.run n s)
  | 0, _, hs => hs
  | n + 1, _, hs => Func.run_safe hver n _ (f.step_safe hver hs)

theorem Safe.not_ub {f : Func} {cert : List (Option AState)} {s : State} (hs : Safe f cert s) :
    s.status ≠ .ub := by
  intro e
  unfold Safe at hs
  rw [e] at hs
  exact hs

/-- **Soundness.** If states verified by `Func.verify` exist for a function, running it on its
arguments never reaches undefined behavior, however many steps it takes and whatever the functions
it calls return. -/
theorem Func.verify_sound {f : Func} {cert : List (Option AState)} (hver : f.verify cert = true)
    (args : List Int) (hargs : args.length = f.params) (calls : Calls) (n : Nat) :
    (f.run n (f.start args calls)).status ≠ .ub := by
  obtain ⟨hb, hp, hint, a0, h0, himp⟩ := f.verify_entry hver
  have start : Safe f cert (f.start args calls) :=
    Safe.enter hver hb h0 himp (Inv.entry f args calls hargs hp hint)
  exact (Func.run_safe hver n _ start).not_ub

/-- **Soundness of the checker.** A function `Func.check` accepts never reaches undefined behavior
when it runs on its arguments: no use of a dead allocation or of an invalidated reference, no read
of an uninitialized local, no access Tree Borrows forbids; whatever the functions it calls return,
which is sound when they reach no undefined behavior themselves. -/
theorem Func.check_sound {f : Func} (h : f.check = true) (args : List Int)
    (hargs : args.length = f.params) (calls : Calls) (n : Nat) :
    (f.run n (f.start args calls)).status ≠ .ub :=
  Func.verify_sound h args hargs calls n

end TbcCore
