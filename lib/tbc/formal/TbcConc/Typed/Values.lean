import TbcConc.Typed.Model

/-!
# What a value gives access to

`Val.atoms v m` lists the plain locations a `v` reached in mode `m` lets its thread access, each
with a permission: `write` for one that only this value reaches, `localWrite` for one that clones
or `&`s of it on the same thread write too (an `rc`'s count, the inside of a `cell` reached
shared), `read` for one it may only read. An atomic gives no permission, as no plain access
reaches it, and neither does a `mutex`: what it guards is reached through a guard. `Val.mutexes`
lists the mutexes in a value, nested ones too, with what each guards.

The lemmas here say how the auto traits bound those permissions: a `Send` value has no
`localWrite`, a `Sync` one reached shared only reads, and a mutex inside a `Send` or `Sync` value
guards a `Send` value. And how a fresh value's locations are laid out (`Inc`): each once, deeper
ones higher.
-/

namespace TbcConc.Typed

inductive Perm where
  | write
  | localWrite
  | read
  deriving DecidableEq, Repr

def Mode.perm : Mode → Perm
  | .own => .write
  | .interior => .localWrite
  | .shared => .read

def Val.atoms : Val → Mode → List (Nat × Perm)
  | .int l, m => [(l, m.perm)]
  | .atomic _, _ => []
  | .cell v, m => v.atoms m.cell
  | .mutex _ _, _ => []
  | .arc _ v, _ => v.atoms .shared
  | .rc c v, _ => (c, .localWrite) :: v.atoms .shared
  | .ref v, _ => v.atoms .shared

def Val.mutexes : Val → List (Nat × Val)
  | .int _ => []
  | .atomic _ => []
  | .cell v => v.mutexes
  | .mutex f v => (f, v) :: v.mutexes
  | .arc _ v => v.mutexes
  | .rc _ v => v.mutexes
  | .ref v => v.mutexes

def Val.locs : Val → List Nat
  | .int l => [l]
  | .atomic l => [l]
  | .cell v => v.locs
  | .mutex f v => f :: v.locs
  | .arc c v => c :: v.locs
  | .rc c v => c :: v.locs
  | .ref v => v.locs

def Slot.atoms : Slot → List (Nat × Perm)
  | .val v => v.atoms .own
  | .guard _ v => v.atoms .own
  | .handle _ => []

def Slot.mutexes : Slot → List (Nat × Val)
  | .val v => v.mutexes
  | .guard _ v => v.mutexes
  | .handle _ => []

def Slot.locs : Slot → List Nat
  | .val v => v.locs
  | .guard f v => f :: v.locs
  | .handle _ => []

/-- A value a closure may capture. -/
def Slot.Sendable : Slot → Prop
  | .val v => v.ty.send = true
  | .guard _ _ => False
  | .handle _ => True

theorem Val.at_ty : ∀ (v : Val) (m : Mode) (k : Nat),
    (v.at m k).map (fun p => (p.1.ty, p.2)) = v.ty.at m k
  | v, _, 0 => by cases v <;> rfl
  | .int _, _, _ + 1 => rfl
  | .atomic _, _, _ + 1 => rfl
  | .cell v, m, k + 1 => Val.at_ty v m.cell k
  | .mutex _ _, _, _ + 1 => rfl
  | .arc _ v, _, k + 1 => Val.at_ty v .shared k
  | .rc _ v, _, k + 1 => Val.at_ty v .shared k
  | .ref v, _, k + 1 => Val.at_ty v .shared k

theorem Slot.path_ty {sl : Slot} {k : Nat} {v : Val} {m : Mode} (h : sl.path k = some (v, m)) :
    sl.ty.path k = some (v.ty, m) := by
  cases sl with
  | val u => have := Val.at_ty u .own k; simp only [Slot.path] at h; rw [h] at this; exact this.symm
  | guard f u => have := Val.at_ty u .own k; simp only [Slot.path] at h; rw [h] at this; exact this.symm
  | handle _ => simp [Slot.path] at h

/-- What a path reaches gives no more than where it starts. -/
theorem Val.at_sub : ∀ {k : Nat} {v : Val} {m : Mode} {w : Val} {m' : Mode}, v.at m k = some (w, m') →
    (∀ a ∈ w.atoms m', a ∈ v.atoms m) ∧ (∀ q ∈ w.mutexes, q ∈ v.mutexes) ∧ (∀ l ∈ w.locs, l ∈ v.locs)
  | 0, v, m, w, m', h => by
    simp only [Val.at, Option.some.injEq, Prod.mk.injEq] at h
    obtain ⟨rfl, rfl⟩ := h
    exact ⟨fun _ h => h, fun _ h => h, fun _ h => h⟩
  | k + 1, v, m, w, m', h => by
    cases v with
    | int _ => simp [Val.at] at h
    | atomic _ => simp [Val.at] at h
    | mutex _ _ => simp [Val.at] at h
    | cell u =>
      obtain ⟨h1, h2, h3⟩ := Val.at_sub (k := k) h
      exact ⟨h1, h2, h3⟩
    | arc c u =>
      obtain ⟨h1, h2, h3⟩ := Val.at_sub (k := k) h
      exact ⟨h1, h2, fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
    | rc c u =>
      obtain ⟨h1, h2, h3⟩ := Val.at_sub (k := k) h
      exact ⟨fun a ha => List.mem_cons_of_mem _ (h1 a ha), h2, fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
    | ref u =>
      obtain ⟨h1, h2, h3⟩ := Val.at_sub (k := k) h
      exact ⟨h1, h2, h3⟩

theorem Slot.path_sub {sl : Slot} {k : Nat} {w : Val} {m : Mode} (h : sl.path k = some (w, m)) :
    (∀ a ∈ w.atoms m, a ∈ sl.atoms) ∧ (∀ q ∈ w.mutexes, q ∈ sl.mutexes) ∧ (∀ l ∈ w.locs, l ∈ sl.locs) := by
  cases sl with
  | val v => exact Val.at_sub h
  | guard f v =>
    obtain ⟨h1, h2, h3⟩ := Val.at_sub h
    exact ⟨h1, h2, fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
  | handle _ => simp [Slot.path] at h

theorem Val.atoms_locs : ∀ {v : Val} {m : Mode} {a : Nat × Perm}, a ∈ v.atoms m → a.1 ∈ v.locs
  | .int l, m, a, h => by simp [Val.atoms] at h; subst h; simp [Val.locs]
  | .atomic _, _, _, h => by simp [Val.atoms] at h
  | .cell v, _, _, h => Val.atoms_locs (v := v) h
  | .mutex _ _, _, _, h => by simp [Val.atoms] at h
  | .arc _ v, _, _, h => List.mem_cons_of_mem _ (Val.atoms_locs (v := v) h)
  | .rc c v, _, a, h => by
    simp only [Val.atoms, List.mem_cons] at h
    rcases h with h | h
    · subst h; simp [Val.locs]
    · exact List.mem_cons_of_mem _ (Val.atoms_locs h)
  | .ref v, _, _, h => Val.atoms_locs (v := v) h

/-- Only an owned path writes exclusively. -/
theorem Val.atoms_notWrite : ∀ {v : Val} {m : Mode} {a : Nat × Perm}, m ≠ .own → a ∈ v.atoms m → a.2 ≠ .write
  | .int l, m, a, hm, h => by
    simp [Val.atoms] at h; subst h; cases m <;> simp_all [Mode.perm]
  | .atomic _, _, _, _, h => by simp [Val.atoms] at h
  | .cell v, m, _, hm, h => by
    have : m.cell ≠ .own := by cases m <;> simp_all [Mode.cell]
    exact Val.atoms_notWrite (v := v) this h
  | .mutex _ _, _, _, _, h => by simp [Val.atoms] at h
  | .arc _ v, _, _, _, h => Val.atoms_notWrite (v := v) (by simp) h
  | .rc c v, _, a, _, h => by
    simp only [Val.atoms, List.mem_cons] at h
    rcases h with h | h
    · subst h; simp
    · exact Val.atoms_notWrite (by simp) h
  | .ref v, _, _, _, h => Val.atoms_notWrite (v := v) (by simp) h

theorem Val.mutexes_sub : ∀ {v : Val} {f : Nat} {w : Val}, (f, w) ∈ v.mutexes →
    f ∈ v.locs ∧ (∀ q ∈ w.mutexes, q ∈ v.mutexes) ∧ (∀ l ∈ w.locs, l ∈ v.locs)
  | .int _, _, _, h => by simp [Val.mutexes] at h
  | .atomic _, _, _, h => by simp [Val.mutexes] at h
  | .cell v, _, _, h => Val.mutexes_sub (v := v) h
  | .mutex g v, f, w, h => by
    simp only [Val.mutexes, List.mem_cons, Prod.mk.injEq] at h
    rcases h with ⟨rfl, rfl⟩ | h
    · exact ⟨by simp [Val.locs], fun q hq => List.mem_cons_of_mem _ hq, fun l hl => List.mem_cons_of_mem _ hl⟩
    · obtain ⟨h1, h2, h3⟩ := Val.mutexes_sub h
      exact ⟨List.mem_cons_of_mem _ h1, fun q hq => List.mem_cons_of_mem _ (h2 q hq),
        fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
  | .arc _ v, _, _, h => by
    obtain ⟨h1, h2, h3⟩ := Val.mutexes_sub (v := v) h
    exact ⟨List.mem_cons_of_mem _ h1, h2, fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
  | .rc _ v, _, _, h => by
    obtain ⟨h1, h2, h3⟩ := Val.mutexes_sub (v := v) h
    exact ⟨List.mem_cons_of_mem _ h1, h2, fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
  | .ref v, _, _, h => Val.mutexes_sub (v := v) h

theorem Slot.mutexes_sub {sl : Slot} {f : Nat} {w : Val} (h : (f, w) ∈ sl.mutexes) :
    (∀ q ∈ w.mutexes, q ∈ sl.mutexes) ∧ (∀ l ∈ w.locs, l ∈ sl.locs) := by
  cases sl with
  | val v => exact (Val.mutexes_sub h).2
  | guard g v =>
    obtain ⟨_, h2, h3⟩ := Val.mutexes_sub (v := v) h
    exact ⟨h2, fun l hl => List.mem_cons_of_mem _ (h3 l hl)⟩
  | handle _ => simp [Slot.mutexes] at h

theorem Slot.atoms_locs {sl : Slot} {a : Nat × Perm} (h : a ∈ sl.atoms) : a.1 ∈ sl.locs := by
  cases sl with
  | val v => exact Val.atoms_locs h
  | guard f v => exact List.mem_cons_of_mem _ (Val.atoms_locs h)
  | handle _ => simp [Slot.atoms] at h

theorem Slot.mutexes_locs {sl : Slot} {f : Nat} {w : Val} (h : (f, w) ∈ sl.mutexes) : f ∈ sl.locs := by
  cases sl with
  | val v => exact (Val.mutexes_sub h).1
  | guard g v => exact List.mem_cons_of_mem _ (Val.mutexes_sub h).1
  | handle _ => simp [Slot.mutexes] at h

/-! ## The auto traits bound the permissions -/

theorem Val.traits_atoms : ∀ v : Val,
    (v.ty.send = true → ∀ a ∈ v.atoms .own, a.2 ≠ .localWrite) ∧
    (v.ty.sync = true → ∀ a ∈ v.atoms .shared, a.2 = .read)
  | .int l => by
    refine ⟨fun _ a ha => ?_, fun _ a ha => ?_⟩ <;> simp [Val.atoms] at ha <;> subst ha <;> simp [Mode.perm]
  | .atomic _ => by simp [Val.atoms]
  | .cell v => by
    have ih := Val.traits_atoms v
    refine ⟨fun hs => ih.1 hs, fun hs => ?_⟩
    simp [Val.ty, Ty.sync, Ty.traits] at hs
  | .mutex _ _ => by simp [Val.atoms]
  | .arc c v => by
    have ih := Val.traits_atoms v
    have key : (Val.arc c v).ty.send = true ∨ (Val.arc c v).ty.sync = true → v.ty.sync = true := by
      simp [Val.ty, Ty.send, Ty.sync, Ty.traits]
    refine ⟨fun hs a ha h => ?_, fun hs a ha => ih.2 (key (Or.inr hs)) a ha⟩
    have := ih.2 (key (Or.inl hs)) a ha
    rw [this] at h; cases h
  | .rc _ _ => by simp [Val.ty, Ty.send, Ty.sync, Ty.traits]
  | .ref v => by
    have ih := Val.traits_atoms v
    refine ⟨fun hs a ha h => ?_, fun hs a ha => ih.2 hs a ha⟩
    have := ih.2 hs a ha
    rw [this] at h; cases h

theorem Val.traits_mutexes : ∀ v : Val, (v.ty.send = true ∨ v.ty.sync = true) →
    ∀ f w, (f, w) ∈ v.mutexes → w.ty.send = true
  | .int _, _, _, _, h => by simp [Val.mutexes] at h
  | .atomic _, _, _, _, h => by simp [Val.mutexes] at h
  | .cell v, hs, f, w, h => by
    have : v.ty.send = true := by
      rcases hs with hs | hs <;> simp_all [Val.ty, Ty.send, Ty.sync, Ty.traits]
    exact Val.traits_mutexes v (Or.inl this) f w h
  | .mutex g v, hs, f, w, h => by
    have hv : v.ty.send = true := by
      rcases hs with hs | hs <;> simp_all [Val.ty, Ty.send, Ty.sync, Ty.traits]
    simp only [Val.mutexes, List.mem_cons, Prod.mk.injEq] at h
    rcases h with ⟨rfl, rfl⟩ | h
    · exact hv
    · exact Val.traits_mutexes v (Or.inl hv) f w h
  | .arc _ v, hs, f, w, h => by
    have : v.ty.send = true := by
      rcases hs with hs | hs <;> simp_all [Val.ty, Ty.send, Ty.sync, Ty.traits]
    exact Val.traits_mutexes v (Or.inl this) f w h
  | .rc _ _, hs, _, _, _ => by
    rcases hs with hs | hs <;> simp [Val.ty, Ty.send, Ty.sync, Ty.traits] at hs
  | .ref v, hs, f, w, h => by
    have : v.ty.sync = true := by
      rcases hs with hs | hs <;> simp_all [Val.ty, Ty.send, Ty.sync, Ty.traits]
    exact Val.traits_mutexes v (Or.inr this) f w h

/-- What a closure captures has no `localWrite`, and guards nothing that has one. -/
theorem Slot.Sendable.noLocal {sl : Slot} (h : sl.Sendable) :
    (∀ a ∈ sl.atoms, a.2 ≠ .localWrite) ∧
    (∀ f w, (f, w) ∈ sl.mutexes → ∀ a ∈ w.atoms .own, a.2 ≠ .localWrite) := by
  cases sl with
  | val v =>
    exact ⟨(Val.traits_atoms v).1 h, fun f w hw =>
      (Val.traits_atoms w).1 (Val.traits_mutexes v (Or.inl h) f w hw)⟩
  | guard _ _ => exact h.elim
  | handle _ => simp [Slot.atoms, Slot.mutexes]

/-! ## Fresh values -/

/-- Every location of `v` is at least `n`, and a component's are above its own. -/
def Inc : Nat → Val → Prop
  | n, .int l => n ≤ l
  | n, .atomic l => n ≤ l
  | n, .cell v => Inc n v
  | n, .mutex f v => n ≤ f ∧ Inc (f + 1) v
  | n, .arc c v => n ≤ c ∧ Inc (c + 1) v
  | n, .rc c v => n ≤ c ∧ Inc (c + 1) v
  | n, .ref v => Inc n v

theorem alloc_props : ∀ (t : Ty) (n : Nat),
    Inc n (alloc t n) ∧ (alloc t n).ty = t ∧ ∀ l ∈ (alloc t n).locs, l < n + t.size
  | .int, n => by simp [alloc, Inc, Val.ty, Val.locs, Ty.size]
  | .atomic, n => by simp [alloc, Inc, Val.ty, Val.locs, Ty.size]
  | .cell t, n => by
    obtain ⟨h1, h2, h3⟩ := alloc_props t n
    exact ⟨h1, by simp [alloc, Val.ty, h2], h3⟩
  | .mutex t, n => by
    obtain ⟨h1, h2, h3⟩ := alloc_props t (n + 1)
    refine ⟨⟨Nat.le_refl _, h1⟩, by simp [alloc, Val.ty, h2], fun l hl => ?_⟩
    have hs : (Ty.mutex t).size = t.size + 1 := rfl
    simp only [alloc, Val.locs, List.mem_cons] at hl
    rw [hs]
    rcases hl with rfl | hl
    ·       omega
    · have := h3 l hl; omega
  | .arc t, n => by
    obtain ⟨h1, h2, h3⟩ := alloc_props t (n + 1)
    refine ⟨⟨Nat.le_refl _, h1⟩, by simp [alloc, Val.ty, h2], fun l hl => ?_⟩
    have hs : (Ty.arc t).size = t.size + 1 := rfl
    simp only [alloc, Val.locs, List.mem_cons] at hl
    rw [hs]
    rcases hl with rfl | hl
    · omega
    · have := h3 l hl; omega
  | .rc t, n => by
    obtain ⟨h1, h2, h3⟩ := alloc_props t (n + 1)
    refine ⟨⟨Nat.le_refl _, h1⟩, by simp [alloc, Val.ty, h2], fun l hl => ?_⟩
    have hs : (Ty.rc t).size = t.size + 1 := rfl
    simp only [alloc, Val.locs, List.mem_cons] at hl
    rw [hs]
    rcases hl with rfl | hl
    · omega
    · have := h3 l hl; omega
  | .ref t, n => by
    obtain ⟨h1, h2, h3⟩ := alloc_props t n
    exact ⟨h1, by simp [alloc, Val.ty, h2], h3⟩

theorem Inc.locs : ∀ {v : Val} {n l : Nat}, Inc n v → l ∈ v.locs → n ≤ l
  | .int _, _, _, h, hl => by simp [Val.locs] at hl; subst hl; exact h
  | .atomic _, _, _, h, hl => by simp [Val.locs] at hl; subst hl; exact h
  | .cell v, _, _, h, hl => Inc.locs (v := v) h hl
  | .mutex _ v, _, _, h, hl => by
    simp only [Val.locs, List.mem_cons] at hl
    obtain ⟨h1, h2⟩ := h
    rcases hl with rfl | hl
    · exact h1
    · have := Inc.locs h2 hl; omega
  | .arc _ v, _, _, h, hl => by
    simp only [Val.locs, List.mem_cons] at hl
    obtain ⟨h1, h2⟩ := h
    rcases hl with rfl | hl
    · exact h1
    · have := Inc.locs h2 hl; omega
  | .rc _ v, _, _, h, hl => by
    simp only [Val.locs, List.mem_cons] at hl
    obtain ⟨h1, h2⟩ := h
    rcases hl with rfl | hl
    · exact h1
    · have := Inc.locs h2 hl; omega
  | .ref v, _, _, h, hl => Inc.locs (v := v) h hl

theorem Inc.atoms_func : ∀ {v : Val} {n : Nat} {m : Mode} {l : Nat} {p p' : Perm},
    Inc n v → (l, p) ∈ v.atoms m → (l, p') ∈ v.atoms m → p = p'
  | .int _, _, _, _, _, _, _, h, h' => by simp [Val.atoms] at h h'; rw [h.2, h'.2]
  | .atomic _, _, _, _, _, _, _, h, _ => by simp [Val.atoms] at h
  | .cell v, _, _, _, _, _, hi, h, h' => Inc.atoms_func (v := v) hi h h'
  | .mutex _ _, _, _, _, _, _, _, h, _ => by simp [Val.atoms] at h
  | .arc _ v, _, _, _, _, _, hi, h, h' => Inc.atoms_func (v := v) hi.2 h h'
  | .rc c v, _, _, l, _, _, hi, h, h' => by
    simp only [Val.atoms, List.mem_cons, Prod.mk.injEq] at h h'
    have hc : ∀ q, (l, q) ∈ v.atoms .shared → l ≠ c := fun q hq => by
      have := Inc.locs hi.2 (Val.atoms_locs hq); simp at this; omega
    rcases h with ⟨rfl, rfl⟩ | h <;> rcases h' with ⟨h1, rfl⟩ | h'
    · rfl
    · exact absurd rfl (hc _ h')
    · exact absurd h1 (hc _ h)
    · exact Inc.atoms_func hi.2 h h'
  | .ref v, _, _, _, _, _, hi, h, h' => Inc.atoms_func (v := v) hi h h'

theorem Inc.mutex_inc : ∀ {v : Val} {n f : Nat} {w : Val}, Inc n v → (f, w) ∈ v.mutexes → n ≤ f ∧ Inc (f + 1) w
  | .int _, _, _, _, _, h => by simp [Val.mutexes] at h
  | .atomic _, _, _, _, _, h => by simp [Val.mutexes] at h
  | .cell v, _, _, _, hi, h => Inc.mutex_inc (v := v) hi h
  | .mutex g v, _, _, _, hi, h => by
    simp only [Val.mutexes, List.mem_cons, Prod.mk.injEq] at h
    rcases h with ⟨rfl, rfl⟩ | h
    · exact hi
    · have h1 := Inc.mutex_inc hi.2 h; have h0 := hi.1; exact ⟨by omega, h1.2⟩
  | .arc _ v, _, _, _, hi, h => by
    have h0 := hi.1; have h1 := Inc.mutex_inc (v := v) hi.2 h; exact ⟨by omega, h1.2⟩
  | .rc _ v, _, _, _, hi, h => by
    have h0 := hi.1; have h1 := Inc.mutex_inc (v := v) hi.2 h; exact ⟨by omega, h1.2⟩
  | .ref v, _, _, _, hi, h => Inc.mutex_inc (v := v) hi h

/-- What a fresh mutex guards is reached only through it. -/
theorem Inc.mutex_disj : ∀ {v : Val} {n : Nat} {m : Mode} {f : Nat} {w : Val} {l : Nat} {p p' : Perm},
    Inc n v → (f, w) ∈ v.mutexes → (l, p) ∈ w.atoms .own → (l, p') ∈ v.atoms m → False
  | .int _, _, _, _, _, _, _, _, _, h, _, _ => by simp [Val.mutexes] at h
  | .atomic _, _, _, _, _, _, _, _, _, h, _, _ => by simp [Val.mutexes] at h
  | .cell v, _, _, _, _, _, _, _, hi, h, ha, h' => Inc.mutex_disj (v := v) hi h ha h'
  | .mutex _ _, _, _, _, _, _, _, _, _, _, _, h' => by simp [Val.atoms] at h'
  | .arc _ v, _, _, _, _, _, _, _, hi, h, ha, h' => Inc.mutex_disj (v := v) hi.2 h ha h'
  | .rc c v, _, _, _, _, l, _, _, hi, h, ha, h' => by
    simp only [Val.atoms, List.mem_cons, Prod.mk.injEq] at h'
    rcases h' with ⟨rfl, _⟩ | h'
    · have h1 := Inc.mutex_inc hi.2 h
      have := Inc.locs h1.2 (Val.atoms_locs ha); simp at this; omega
    · exact Inc.mutex_disj hi.2 h ha h'
  | .ref v, _, _, _, _, _, _, _, hi, h, ha, h' => Inc.mutex_disj (v := v) hi h ha h'

theorem Val.mutexes_chain : ∀ {v : Val} {f : Nat} {w : Val} {f' : Nat} {w' : Val},
    (f, w) ∈ v.mutexes → (f', w') ∈ v.mutexes → (f, w) = (f', w') ∨ (f', w') ∈ w.mutexes ∨ (f, w) ∈ w'.mutexes
  | .int _, _, _, _, _, h, _ => by simp [Val.mutexes] at h
  | .atomic _, _, _, _, _, h, _ => by simp [Val.mutexes] at h
  | .cell v, _, _, _, _, h, h' => Val.mutexes_chain (v := v) h h'
  | .mutex g v, f, w, f', w', h, h' => by
    simp only [Val.mutexes, List.mem_cons] at h h'
    rcases h with h | h <;> rcases h' with h' | h'
    · exact Or.inl (h.trans h'.symm)
    · cases h; exact Or.inr (Or.inl h')
    · cases h'; exact Or.inr (Or.inr h)
    · exact Val.mutexes_chain h h'
  | .arc _ v, _, _, _, _, h, h' => Val.mutexes_chain (v := v) h h'
  | .rc _ v, _, _, _, _, h, h' => Val.mutexes_chain (v := v) h h'
  | .ref v, _, _, _, _, h, h' => Val.mutexes_chain (v := v) h h'

/-- Two fresh mutexes guard disjoint locations. -/
theorem Inc.mutex_pair {v : Val} {n : Nat} {f f' : Nat} {w w' : Val} {l : Nat} {p p' : Perm}
    (hi : Inc n v) (h : (f, w) ∈ v.mutexes) (h' : (f', w') ∈ v.mutexes)
    (ha : (l, p) ∈ w.atoms .own) (ha' : (l, p') ∈ w'.atoms .own) : f = f' ∧ p = p' := by
  rcases Val.mutexes_chain h h' with he | hin | hin
  · cases he; exact ⟨rfl, Inc.atoms_func (Inc.mutex_inc hi h).2 ha ha'⟩
  · exact (Inc.mutex_disj (Inc.mutex_inc hi h).2 hin ha' ha).elim
  · exact (Inc.mutex_disj (Inc.mutex_inc hi h').2 hin ha ha').elim

theorem Inc.init_below : ∀ {v : Val} {n l : Nat}, Inc n v → l < n → v.init l = none
  | .int _, _, _, h, hl => by
    simp only [Inc] at h; simp only [Val.init]; split
    · exfalso; omega
    · rfl
  | .atomic _, _, _, h, hl => by
    simp only [Inc] at h; simp only [Val.init]; split
    · exfalso; omega
    · rfl
  | .cell v, _, _, h, hl => Inc.init_below (v := v) h hl
  | .mutex _ v, _, _, h, hl => by
    obtain ⟨h1, h2⟩ := h
    simp only [Val.init]; split
    · exfalso; omega
    · exact Inc.init_below h2 (by omega)
  | .arc _ v, _, _, h, hl => by
    obtain ⟨h1, h2⟩ := h
    simp only [Val.init]; split
    · exfalso; omega
    · exact Inc.init_below h2 (by omega)
  | .rc _ v, _, _, h, hl => by
    obtain ⟨h1, h2⟩ := h
    simp only [Val.init]; split
    · exfalso; omega
    · exact Inc.init_below h2 (by omega)
  | .ref v, _, _, h, hl => Inc.init_below (v := v) h hl

theorem Inc.init_mutex : ∀ {v : Val} {n f : Nat} {w : Val}, Inc n v → (f, w) ∈ v.mutexes →
    v.init f = some (.mutex 0 w)
  | .int _, _, _, _, _, h => by simp [Val.mutexes] at h
  | .atomic _, _, _, _, _, h => by simp [Val.mutexes] at h
  | .cell v, _, _, _, hi, h => Inc.init_mutex (v := v) hi h
  | .mutex g v, _, f, w, hi, h => by
    simp only [Val.mutexes, List.mem_cons, Prod.mk.injEq] at h
    rcases h with ⟨rfl, rfl⟩ | h
    · simp [Val.init]
    · have := (Inc.mutex_inc hi.2 h).1
      simp only [Val.init]; split
      · exfalso; omega
      · exact Inc.init_mutex hi.2 h
  | .arc c v, _, f, _, hi, h => by
    have := (Inc.mutex_inc hi.2 h).1
    simp only [Val.init]; split
    · exfalso; omega
    · exact Inc.init_mutex hi.2 h
  | .rc c v, _, f, _, hi, h => by
    have := (Inc.mutex_inc hi.2 h).1
    simp only [Val.init]; split
    · exfalso; omega
    · exact Inc.init_mutex hi.2 h
  | .ref v, _, _, _, hi, h => Inc.init_mutex (v := v) hi h

end TbcConc.Typed
