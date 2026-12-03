import TbcConc.Typed.Values

/-!
# The ownership invariant

Who may access each plain location, read off the variables of every thread. A holder is a variable
of a thread, or a free mutex, which holds what it guards on each thread it is reachable from; a
held mutex holds nothing, its guard does. `Compat` says that the holders of one location agree on
its permission, that a `write` has one holder, and that a `localWrite` has holders on one thread
only. `MemOk` adds what keeps that true: locations below `next`, a lock cell for every mutex with
the layout it guards, a guard only on the thread its lock names and one guard per lock, and that a
held mutex that guards a `localWrite` is reachable only from the thread holding it.

Each lemma below is one way a step changes the variables: removing one, adding one derived from a
variable of the same thread, locking, unlocking, allocating, and moving variables to a new thread.
-/

namespace TbcConc.Typed

structure Mem where
  sl : Nat → Nat → Option Slot
  heap : Nat → Cell
  next : Nat

def Mem.set (m : Mem) (t x : Nat) (o : Option Slot) : Mem :=
  { m with sl := fun t' x' => if t' = t ∧ x' = x then o else m.sl t' x' }

inductive HId where
  | slot (t x : Nat)
  | mtx (f : Nat)
  deriving DecidableEq

/-- Holder `h`, on thread `t`, gives permission `a.2` on location `a.1`. -/
def Holds (m : Mem) (t : Nat) : HId → Nat × Perm → Prop
  | .slot t' x, a => t' = t ∧ ∃ sl, m.sl t x = some sl ∧ a ∈ sl.atoms
  | .mtx f, a => ∃ x sl w, m.sl t x = some sl ∧ (f, w) ∈ sl.mutexes ∧ m.heap f = .mutex 0 w ∧ a ∈ w.atoms .own

def Compat (m : Mem) : Prop :=
  ∀ t h a t' h' a', Holds m t h a → Holds m t' h' a' → a.1 = a'.1 →
    a.2 = a'.2 ∧ (a.2 = .write → h = h') ∧ (a.2 = .localWrite → t = t')

structure MemOk (m : Mem) : Prop where
  below : ∀ t x sl, m.sl t x = some sl → ∀ l ∈ sl.locs, l < m.next
  occ : ∀ t x sl f w, m.sl t x = some sl → (f, w) ∈ sl.mutexes → ∃ u, m.heap f = .mutex u w
  guard : ∀ t x f w, m.sl t x = some (.guard f w) → m.heap f = .mutex (t + 1) w
  guardUniq : ∀ t x t' x' f w w', m.sl t x = some (.guard f w) → m.sl t' x' = some (.guard f w') →
    t = t' ∧ x = x'
  single : ∀ u g f w t x sl l, m.sl u g = some (.guard f w) → m.sl t x = some sl → (f, w) ∈ sl.mutexes →
    (l, .localWrite) ∈ w.atoms .own → t = u
  compat : Compat m

/-- `Compat` carries over when each new holding is an old one, on the same thread when it is a
`localWrite`, and new `write` holders are told apart by the old ones they come from. -/
theorem Compat.transfer {m m' : Mem} (hc : Compat m) (ψ : HId → HId)
    (hφ : ∀ t h a, Holds m' t h a → ∃ t0 h0, Holds m t0 h0 a ∧ (a.2 = .localWrite → t0 = t) ∧
      (a.2 = .write → h0 = ψ h))
    (hψ : ∀ t h a t' h' a', Holds m' t h a → Holds m' t' h' a' → a.1 = a'.1 → a.2 = .write →
      ψ h = ψ h' → h = h') : Compat m' := by
  intro t h a t' h' a' H H' heq
  obtain ⟨t0, h0, H0, hl, hw⟩ := hφ _ _ _ H
  obtain ⟨t0', h0', H0', hl', hw'⟩ := hφ _ _ _ H'
  obtain ⟨hp, hW, hL⟩ := hc _ _ _ _ _ _ H0 H0' heq
  refine ⟨hp, fun hwr => hψ _ _ _ _ _ _ H H' heq hwr ?_, fun hlw => ?_⟩
  · exact (hw hwr).symm.trans ((hW hwr).trans (hw' (hp.symm.trans hwr)))
  · exact (hl hlw).symm.trans ((hL hlw).trans (hl' (hp.symm.trans hlw)))

theorem Mem.set_sl {m : Mem} {t x t' x' : Nat} {o : Option Slot} :
    (m.set t x o).sl t' x' = if t' = t ∧ x' = x then o else m.sl t' x' := rfl

theorem Mem.set_some {m : Mem} {t x t' x' : Nat} {o : Option Slot} {sl : Slot}
    (h : (m.set t x o).sl t' x' = some sl) :
    (t' = t ∧ x' = x ∧ o = some sl) ∨ (¬ (t' = t ∧ x' = x) ∧ m.sl t' x' = some sl) := by
  rw [Mem.set_sl] at h
  split at h
  · exact Or.inl ⟨‹_ ∧ _›.1, ‹_ ∧ _›.2, h⟩
  · exact Or.inr ⟨‹_›, h⟩

/-- Fewer variables, and the same locks. -/
theorem MemOk.sub {m m' : Mem} (h : MemOk m) (hsl : ∀ t x sl, m'.sl t x = some sl → m.sl t x = some sl)
    (hn : m'.next = m.next) (hh : ∀ f u w, m'.heap f = .mutex u w ↔ m.heap f = .mutex u w) : MemOk m' := by
  have hH : ∀ t hid a, Holds m' t hid a → Holds m t hid a := by
    intro t hid a H
    cases hid with
    | slot t' x =>
      obtain ⟨rfl, sl, hs, ha⟩ := H
      exact ⟨rfl, sl, hsl _ _ _ hs, ha⟩
    | mtx f =>
      obtain ⟨x, sl, w, hs, hm, hf, ha⟩ := H
      exact ⟨x, sl, w, hsl _ _ _ hs, hm, (hh _ _ _).mp hf, ha⟩
  refine ⟨fun t x sl hs l hl => hn ▸ h.below t x sl (hsl _ _ _ hs) l hl, fun t x sl f w hs hm => ?_,
    fun t x f w hs => (hh _ _ _).mpr (h.guard t x f w (hsl _ _ _ hs)),
    fun t x t' x' f w w' hs hs' => h.guardUniq t x t' x' f w w' (hsl _ _ _ hs) (hsl _ _ _ hs'),
    fun u g f w t x sl l hg hs hm hl => h.single u g f w t x sl l (hsl _ _ _ hg) (hsl _ _ _ hs) hm hl, ?_⟩
  · obtain ⟨u, hu⟩ := h.occ t x sl f w (hsl _ _ _ hs) hm
    exact ⟨u, (hh _ _ _).mpr hu⟩
  · exact h.compat.transfer id (fun t hid a H => ⟨t, hid, hH t hid a H, fun _ => rfl, fun _ => rfl⟩)
      (fun _ _ _ _ _ _ _ _ _ _ he => he)

theorem MemOk.remove {m : Mem} (h : MemOk m) (t x : Nat) : MemOk (m.set t x none) :=
  h.sub (fun t' x' sl hs => by
    rcases Mem.set_some hs with ⟨_, _, h'⟩ | ⟨_, h'⟩
    · cases h'
    · exact h') rfl (fun _ _ _ => Iff.rfl)

/-- A write to a cell that is not a lock. -/
theorem MemOk.setHeap {m : Mem} (h : MemOk m) {l : Nat} {c : Cell} (hl : ∀ u w, m.heap l ≠ .mutex u w)
    (hc : ∀ u w, c ≠ .mutex u w) : MemOk { m with heap := upd m.heap l c } :=
  h.sub (fun _ _ _ hs => hs) rfl (fun f u w => by
    simp only [upd]
    split
    · subst f; exact ⟨fun e => absurd e (hc u w), fun e => absurd e (hl u w)⟩
    · exact Iff.rfl)

/-- A new variable whose permissions, mutexes and locations are those of a variable of the same
thread, without a `write`: a clone, a `&`, a handle. -/
theorem MemOk.add {m : Mem} (h : MemOk m) {t y : Nat} (hy : m.sl t y = none) {new : Slot}
    (hG : ∀ f w, new ≠ .guard f w)
    (hA : ∀ a ∈ new.atoms, a.2 ≠ .write ∧ ∃ x src, m.sl t x = some src ∧ a ∈ src.atoms)
    (hM : ∀ q ∈ new.mutexes, ∃ x src, m.sl t x = some src ∧ q ∈ src.mutexes)
    (hL : ∀ l ∈ new.locs, l < m.next) : MemOk (m.set t y (some new)) := by
  have cases' : ∀ {t' x' sl}, (m.set t y (some new)).sl t' x' = some sl →
      (t' = t ∧ x' = y ∧ sl = new) ∨ m.sl t' x' = some sl := by
    intro t' x' sl hs
    rcases Mem.set_some hs with ⟨h1, h2, h3⟩ | ⟨_, h'⟩
    · exact Or.inl ⟨h1, h2, (Option.some.inj h3).symm⟩
    · exact Or.inr h'
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro t' x' sl hs
    rcases cases' hs with ⟨_, _, rfl⟩ | hs
    · exact hL
    · exact h.below _ _ _ hs
  · intro t' x' sl f w hs hm
    rcases cases' hs with ⟨_, _, rfl⟩ | hs
    · obtain ⟨x, src, hx, hq⟩ := hM _ hm
      exact h.occ _ _ _ _ _ hx hq
    · exact h.occ _ _ _ _ _ hs hm
  · intro t' x' f w hs
    rcases cases' hs with ⟨_, _, he⟩ | hs
    · exact absurd he.symm (hG f w)
    · exact h.guard _ _ _ _ hs
  · intro t1 x1 t2 x2 f w w' hs hs'
    rcases cases' hs with ⟨_, _, he⟩ | hs
    · exact absurd he.symm (hG f w)
    rcases cases' hs' with ⟨_, _, he⟩ | hs'
    · exact absurd he.symm (hG f w')
    exact h.guardUniq _ _ _ _ _ _ _ hs hs'
  · intro u g f w t' x' sl l hg hs hm hl
    rcases cases' hg with ⟨_, _, he⟩ | hg0
    · exact absurd he.symm (hG f w)
    rcases cases' hs with ⟨rfl, _, rfl⟩ | hs0
    · obtain ⟨x, src, hx, hq⟩ := hM _ hm
      exact h.single _ _ _ _ _ _ _ _ hg0 hx hq hl
    · exact h.single _ _ _ _ _ _ _ _ hg0 hs0 hm hl
  · refine h.compat.transfer id (fun t0 hid a H => ?_) (fun _ _ _ _ _ _ _ _ _ _ he => he)
    cases hid with
    | slot t' x' =>
      obtain ⟨rfl, sl, hs, ha⟩ := H
      rcases cases' hs with ⟨rfl, _, rfl⟩ | hs
      · obtain ⟨hw, x, src, hx, ha'⟩ := hA a ha
        exact ⟨t', .slot t' x, ⟨rfl, src, hx, ha'⟩, fun _ => rfl, fun e => absurd e hw⟩
      · exact ⟨t', .slot t' x', ⟨rfl, sl, hs, ha⟩, fun _ => rfl, fun _ => rfl⟩
    | mtx f =>
      obtain ⟨x', sl, w, hs, hm, hf, ha⟩ := H
      rcases cases' hs with ⟨rfl, _, rfl⟩ | hs
      · obtain ⟨x, src, hx, hq⟩ := hM _ hm
        exact ⟨t0, .mtx f, ⟨x, src, w, hx, hq, hf, ha⟩, fun _ => rfl, fun _ => rfl⟩
      · exact ⟨t0, .mtx f, ⟨x', sl, w, hs, hm, hf, ha⟩, fun _ => rfl, fun _ => rfl⟩

/-- Thread `u` takes the free mutex `f`, reached from its variable `x`, into the guard `g`. -/
theorem MemOk.lock {m : Mem} (h : MemOk m) {u x g f : Nat} {src : Slot} {w0 w : Val}
    (hx : m.sl u x = some src) (hf : (f, w0) ∈ src.mutexes) (hh : m.heap f = .mutex 0 w)
    (hg : m.sl u g = none) :
    MemOk ({ m with heap := upd m.heap f (.mutex (u + 1) w) }.set u g (some (.guard f w))) := by
  have hw : w0 = w := by
    obtain ⟨k, hk⟩ := h.occ _ _ _ _ _ hx hf
    rw [hh] at hk; cases hk; rfl
  subst hw
  have hsub := Slot.mutexes_sub hf
  let m' := { m with heap := upd m.heap f (.mutex (u + 1) w0) }.set u g (some (.guard f w0))
  have cases' : ∀ {t' x' sl}, m'.sl t' x' = some sl →
      (t' = u ∧ x' = g ∧ sl = .guard f w0) ∨ (¬ (t' = u ∧ x' = g) ∧ m.sl t' x' = some sl) := by
    intro t' x' sl hs
    rcases Mem.set_some hs with ⟨h1, h2, h3⟩ | ⟨hn, h'⟩
    · exact Or.inl ⟨h1, h2, (Option.some.inj h3).symm⟩
    · exact Or.inr ⟨hn, h'⟩
  have heap' : ∀ f', m'.heap f' = if f' = f then .mutex (u + 1) w0 else m.heap f' := fun _ => rfl
  -- An old mutex keeps its layout.
  have occ' : ∀ f' w' k, m.heap f' = .mutex k w' → ∃ k', m'.heap f' = .mutex k' w' := by
    intro f' w' k hk
    rw [heap']
    split
    · subst f'; rw [hh] at hk; cases hk; exact ⟨_, rfl⟩
    · exact ⟨k, hk⟩
  -- No old guard is for `f`.
  have noGuard : ∀ t' x' w', m.sl t' x' ≠ some (.guard f w') := by
    intro t' x' w' hs
    have := h.guard _ _ _ _ hs
    rw [hh] at this; cases this
  -- Every mutex the new guard reaches was reachable from `x`.
  have newMx : ∀ q ∈ (Slot.guard f w0).mutexes, q ∈ src.mutexes := hsub.1
  -- `m'` holds nothing through `f`.
  have noMtx : ∀ t a, ¬ Holds m' t (.mtx f) a := by
    intro t a ⟨_, _, _, _, _, hf', _⟩
    rw [heap', ite_eq_left rfl] at hf'; cases hf'
  have hH : ∀ t0 hid a, Holds m' t0 hid a → ∃ t1 h1, Holds m t1 h1 a ∧ (a.2 = .localWrite → t1 = t0) ∧
      (a.2 = .write → h1 = if hid = .slot u g then .mtx f else hid) := by
    intro t0 hid a H
    cases hid with
    | slot t' x' =>
      obtain ⟨rfl, sl, hs, ha⟩ := H
      rcases cases' hs with ⟨rfl, rfl, rfl⟩ | ⟨hn, hs⟩
      · exact ⟨t', .mtx f, ⟨x, src, w0, hx, hf, hh, ha⟩, fun _ => rfl, fun _ => by simp⟩
      · refine ⟨t', .slot t' x', ⟨rfl, sl, hs, ha⟩, fun _ => rfl, fun _ => ?_⟩
        rw [ite_eq_right]; intro he; cases he; exact hn ⟨rfl, rfl⟩
    | mtx f' =>
      have hne : f' ≠ f := by rintro rfl; exact noMtx _ _ H
      obtain ⟨x', sl, w', hs, hm, hf', ha⟩ := H
      rw [heap', ite_eq_right hne] at hf'
      rcases cases' hs with ⟨rfl, rfl, rfl⟩ | ⟨_, hs⟩
      · exact ⟨t0, .mtx f', ⟨x, src, w', hx, newMx _ hm, hf', ha⟩, fun _ => rfl, fun _ => by simp⟩
      · exact ⟨t0, .mtx f', ⟨x', sl, w', hs, hm, hf', ha⟩, fun _ => rfl, fun _ => by simp⟩
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro t' x' sl hs l hl
    rcases cases' hs with ⟨rfl, rfl, rfl⟩ | ⟨_, hs⟩
    · simp only [Slot.locs, List.mem_cons] at hl
      rcases hl with rfl | hl
      · exact h.below _ _ _ hx _ (Slot.mutexes_locs hf)
      · exact h.below _ _ _ hx _ (hsub.2 _ hl)
    · exact h.below _ _ _ hs _ hl
  · intro t' x' sl f' w' hs hm
    rcases cases' hs with ⟨rfl, rfl, rfl⟩ | ⟨_, hs⟩
    · obtain ⟨k, hk⟩ := h.occ _ _ _ _ _ hx (newMx _ hm)
      exact occ' _ _ _ hk
    · obtain ⟨k, hk⟩ := h.occ _ _ _ _ _ hs hm
      exact occ' _ _ _ hk
  · intro t' x' f' w' hs
    rcases cases' hs with ⟨rfl, rfl, he⟩ | ⟨_, hs⟩
    · cases he; rw [heap', ite_eq_left rfl]
    · have hk := h.guard _ _ _ _ hs
      rw [heap']
      split
      · subst f'; exact absurd hs (noGuard _ _ _)
      · exact hk
  · intro t1 x1 t2 x2 f' w1 w2 hs hs'
    rcases cases' hs with ⟨rfl, rfl, he⟩ | ⟨hn, hs0⟩ <;>
      rcases cases' hs' with ⟨rfl, rfl, he'⟩ | ⟨hn', hs1⟩
    · exact ⟨rfl, rfl⟩
    · cases he; exact absurd hs1 (noGuard _ _ _)
    · cases he'; exact absurd hs0 (noGuard _ _ _)
    · exact h.guardUniq _ _ _ _ _ _ _ hs0 hs1
  · intro u' g' f' w' t' x' sl l hgd hs hm hl
    rcases cases' hgd with ⟨rfl, rfl, he⟩ | ⟨_, hgd0⟩
    · cases he
      rcases cases' hs with ⟨rfl, rfl, rfl⟩ | ⟨_, hs0⟩
      · rfl
      · exact ((h.compat t' (.mtx f) (l, .localWrite) u' (.mtx f) (l, .localWrite)
          ⟨x', sl, w0, hs0, hm, hh, hl⟩ ⟨x, src, w0, hx, hf, hh, hl⟩ rfl).2.2 rfl)
    · rcases cases' hs with ⟨rfl, rfl, rfl⟩ | ⟨_, hs0⟩
      · exact h.single _ _ _ _ _ _ _ _ hgd0 hx (newMx _ hm) hl
      · exact h.single _ _ _ _ _ _ _ _ hgd0 hs0 hm hl
  · refine h.compat.transfer (fun hid => if hid = .slot u g then .mtx f else hid) hH ?_
    intro t1 h1 a1 t2 h2 a2 H1 H2 _ _ he
    have nm : ∀ t hid a, Holds m' t hid a → hid ≠ .mtx f := by
      rintro t hid a H rfl; exact noMtx _ _ H
    have n1 := nm _ _ _ H1
    have n2 := nm _ _ _ H2
    by_cases e1 : h1 = .slot u g <;> by_cases e2 : h2 = .slot u g <;> simp only [e1, e2, ite_true, ite_false] at he
    · rw [e1, e2]
    · exact absurd he.symm n2
    · exact absurd he n1
    · exact he

/-- Thread `u` frees the mutex of its guard `g`. -/
theorem MemOk.unlock {m : Mem} (h : MemOk m) {u g f k : Nat} {w w' : Val}
    (hg : m.sl u g = some (.guard f w')) (hh : m.heap f = .mutex k w) :
    MemOk ({ m with heap := upd m.heap f (.mutex 0 w) }.set u g none) := by
  have hw : w' = w ∧ k = u + 1 := by
    have := h.guard _ _ _ _ hg
    rw [hh] at this; cases this; exact ⟨rfl, rfl⟩
  obtain ⟨rfl, rfl⟩ := hw
  let m' := { m with heap := upd m.heap f (.mutex 0 w') }.set u g none
  have old : ∀ {t' x' sl}, m'.sl t' x' = some sl → ¬ (t' = u ∧ x' = g) ∧ m.sl t' x' = some sl := by
    intro t' x' sl hs
    rcases Mem.set_some hs with ⟨_, _, h3⟩ | ⟨hn, h'⟩
    · cases h3
    · exact ⟨hn, h'⟩
  have heap' : ∀ f', m'.heap f' = if f' = f then .mutex 0 w' else m.heap f' := fun _ => rfl
  have noSlot : ∀ t a, ¬ Holds m' t (.slot u g) a := by
    rintro t a ⟨rfl, sl, hs, _⟩
    exact (old hs).1 ⟨rfl, rfl⟩
  have hH : ∀ t0 hid a, Holds m' t0 hid a → ∃ t1 h1, Holds m t1 h1 a ∧ (a.2 = .localWrite → t1 = t0) ∧
      (a.2 = .write → h1 = if hid = .mtx f then .slot u g else hid) := by
    intro t0 hid a H
    cases hid with
    | slot t' x' =>
      obtain ⟨rfl, sl, hs, ha⟩ := H
      exact ⟨t', .slot t' x', ⟨rfl, sl, (old hs).2, ha⟩, fun _ => rfl, fun _ => by simp⟩
    | mtx f' =>
      obtain ⟨x', sl, w'', hs, hm, hf', ha⟩ := H
      have hs := (old hs).2
      rw [heap'] at hf'
      split at hf'
      · subst f'; cases hf'
        refine ⟨u, .slot u g, ⟨rfl, _, hg, ha⟩, fun hl => ?_, fun _ => by simp⟩
        exact (h.single _ _ _ _ _ _ _ a.1 hg hs hm (hl ▸ ha)).symm
      · exact ⟨t0, .mtx f', ⟨x', sl, w'', hs, hm, hf', ha⟩, fun _ => rfl, fun _ => by simp [*]⟩
  refine ⟨fun t' x' sl hs => h.below _ _ _ (old hs).2, ?_, ?_, ?_, ?_, ?_⟩
  · intro t' x' sl f' w'' hs hm
    obtain ⟨k, hk⟩ := h.occ _ _ _ _ _ (old hs).2 hm
    rw [heap']
    split
    · subst f'; rw [hh] at hk; cases hk; exact ⟨0, rfl⟩
    · exact ⟨k, hk⟩
  · intro t' x' f' w'' hs
    have ⟨hn, hs⟩ := old hs
    rw [heap']
    split
    · subst f'; exact absurd (h.guardUniq _ _ _ _ _ _ _ hs hg) (fun ⟨a, b⟩ => hn ⟨a, b⟩)
    · exact h.guard _ _ _ _ hs
  · intro t1 x1 t2 x2 f' w1 w2 hs hs'
    exact h.guardUniq _ _ _ _ _ _ _ (old hs).2 (old hs').2
  · intro u' g' f' w'' t' x' sl l hgd hs hm hl
    exact h.single _ _ _ _ _ _ _ _ (old hgd).2 (old hs).2 hm hl
  · refine h.compat.transfer (fun hid => if hid = .mtx f then .slot u g else hid) hH ?_
    intro t1 h1 a1 t2 h2 a2 H1 H2 _ _ he
    have nm : ∀ t hid a, Holds m' t hid a → hid ≠ .slot u g := by
      rintro t hid a H rfl; exact noSlot _ _ H
    have n1 := nm _ _ _ H1
    have n2 := nm _ _ _ H2
    by_cases e1 : h1 = .mtx f <;> by_cases e2 : h2 = .mtx f <;> simp only [e1, e2, ite_true, ite_false] at he
    · rw [e1, e2]
    · exact absurd he.symm n2
    · exact absurd he n1
    · exact he

/-- A fresh value in thread `t`'s empty variable `x`. -/
theorem MemOk.new {m : Mem} (h : MemOk m) {t x : Nat} (hx : m.sl t x = none) (ty : Ty) :
    MemOk ({ m with heap := fun l => ((alloc ty m.next).init l).getD (m.heap l), next := m.next + ty.size }.set
      t x (some (.val (alloc ty m.next)))) := by
  obtain ⟨hinc, _, hlt⟩ := alloc_props ty m.next
  generalize alloc ty m.next = v at hinc hlt ⊢
  let m' := { m with heap := fun l => (v.init l).getD (m.heap l), next := m.next + ty.size }.set
      t x (some (.val v))
  have cases' : ∀ {t' x' sl}, m'.sl t' x' = some sl →
      (t' = t ∧ x' = x ∧ sl = .val v) ∨ m.sl t' x' = some sl := by
    intro t' x' sl hs
    rcases Mem.set_some hs with ⟨h1, h2, h3⟩ | ⟨_, h'⟩
    · exact Or.inl ⟨h1, h2, (Option.some.inj h3).symm⟩
    · exact Or.inr h'
  have heapOld : ∀ l, l < m.next → m'.heap l = m.heap l := by
    intro l hl; show (v.init l).getD (m.heap l) = m.heap l
    rw [Inc.init_below hinc hl]; rfl
  have heapNew : ∀ f w, (f, w) ∈ v.mutexes → m'.heap f = .mutex 0 w := by
    intro f w hm; show (v.init f).getD (m.heap f) = _
    rw [Inc.init_mutex hinc hm]; rfl
  have geNew : ∀ l ∈ v.locs, m.next ≤ l := fun l hl => Inc.locs hinc hl
  -- A holding is old, below `next`, or fresh, at or above it.
  have hH : ∀ t0 hid a, Holds m' t0 hid a →
      (Holds m t0 hid a ∧ a.1 < m.next) ∨
      (m.next ≤ a.1 ∧ t0 = t ∧ ((hid = .slot t x ∧ a ∈ v.atoms .own) ∨
        ∃ f w, hid = .mtx f ∧ (f, w) ∈ v.mutexes ∧ a ∈ w.atoms .own)) := by
    intro t0 hid a H
    cases hid with
    | slot t' x' =>
      obtain ⟨rfl, sl, hs, ha⟩ := H
      rcases cases' hs with ⟨rfl, rfl, rfl⟩ | hs
      · exact Or.inr ⟨geNew _ (Val.atoms_locs ha), rfl, Or.inl ⟨rfl, ha⟩⟩
      · exact Or.inl ⟨⟨rfl, sl, hs, ha⟩, h.below _ _ _ hs _ (Slot.atoms_locs ha)⟩
    | mtx f =>
      obtain ⟨x', sl, w, hs, hm, hf, ha⟩ := H
      rcases cases' hs with ⟨rfl, rfl, rfl⟩ | hs
      · rw [heapNew _ _ hm] at hf; cases hf
        have := (Inc.mutex_inc hinc hm).2
        exact Or.inr ⟨by have := Inc.locs this (Val.atoms_locs ha); have := (Inc.mutex_inc hinc hm).1; omega,
          rfl, Or.inr ⟨f, w, rfl, hm, ha⟩⟩
      · have hfl := h.below _ _ _ hs _ (Slot.mutexes_locs hm)
        rw [heapOld _ hfl] at hf
        exact Or.inl ⟨⟨x', sl, w, hs, hm, hf, ha⟩,
          h.below _ _ _ hs _ ((Slot.mutexes_sub hm).2 _ (Val.atoms_locs ha))⟩
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro t' x' sl hs l hl
    show l < m.next + ty.size
    rcases cases' hs with ⟨_, _, rfl⟩ | hs
    · exact hlt l hl
    · have := h.below _ _ _ hs l hl; omega
  · intro t' x' sl f w hs hm
    rcases cases' hs with ⟨_, _, rfl⟩ | hs
    · exact ⟨0, heapNew _ _ hm⟩
    · rw [heapOld _ (h.below _ _ _ hs _ (Slot.mutexes_locs hm))]
      exact h.occ _ _ _ _ _ hs hm
  · intro t' x' f w hs
    rcases cases' hs with ⟨_, _, he⟩ | hs
    · cases he
    · rw [heapOld _ (h.below _ _ _ hs _ (by simp [Slot.locs]))]
      exact h.guard _ _ _ _ hs
  · intro t1 x1 t2 x2 f w w' hs hs'
    rcases cases' hs with ⟨_, _, he⟩ | hs
    · cases he
    rcases cases' hs' with ⟨_, _, he⟩ | hs'
    · cases he
    exact h.guardUniq _ _ _ _ _ _ _ hs hs'
  · intro u g f w t' x' sl l hg hs hm hl
    rcases cases' hg with ⟨_, _, he⟩ | hg
    · cases he
    rcases cases' hs with ⟨_, _, rfl⟩ | hs
    · have h1 := h.below _ _ _ hg f (by simp [Slot.locs])
      have h2 := (Inc.mutex_inc hinc hm).1
      omega
    · exact h.single _ _ _ _ _ _ _ _ hg hs hm hl
  · intro t1 h1 a1 t2 h2 a2 H1 H2 heq
    rcases hH _ _ _ H1 with ⟨H1, l1⟩ | ⟨l1, rfl, F1⟩ <;> rcases hH _ _ _ H2 with ⟨H2, l2⟩ | ⟨l2, rfl, F2⟩
    · exact h.compat _ _ _ _ _ _ H1 H2 heq
    · omega
    · omega
    · obtain ⟨l, p⟩ := a1
      obtain ⟨l', p'⟩ := a2
      simp only at heq; subst heq
      refine ⟨?_, ?_, fun _ => rfl⟩ <;>
      rcases F1 with ⟨rfl, ha⟩ | ⟨f, w, rfl, hm, ha⟩ <;> rcases F2 with ⟨rfl, ha'⟩ | ⟨f', w', rfl, hm', ha'⟩
      · exact Inc.atoms_func hinc ha ha'
      · exact (Inc.mutex_disj hinc hm' ha' ha).elim
      · exact (Inc.mutex_disj hinc hm ha ha').elim
      · exact (Inc.mutex_pair hinc hm hm' ha ha').2
      · exact fun _ => rfl
      · exact (Inc.mutex_disj hinc hm' ha' ha).elim
      · exact (Inc.mutex_disj hinc hm ha ha').elim
      · exact fun _ => by rw [(Inc.mutex_pair hinc hm hm' ha ha').1]

theorem nodup_index : ∀ {caps : List Nat} {i j y : Nat}, nodup caps = true → caps[i]? = some y →
    caps[j]? = some y → i = j
  | [], _, _, _, _, h, _ => by simp at h
  | x :: xs, i, j, y, hn, hi, hj => by
    simp only [nodup, Bool.and_eq_true, Bool.not_eq_true'] at hn
    cases i with
    | zero =>
      cases j with
      | zero => rfl
      | succ j =>
        simp at hi hj; subst hi
        have := List.mem_of_getElem? hj
        rw [List.contains_iff_mem.mpr this] at hn; cases hn.1
    | succ i =>
      cases j with
      | zero =>
        simp at hi hj; subst hj
        have := List.mem_of_getElem? hi
        rw [List.contains_iff_mem.mpr this] at hn; cases hn.1
      | succ j =>
        simp at hi hj
        exact congrArg (· + 1) (nodup_index hn.2 hi hj)

/-- Variables of thread `t` moved to the new thread `c`, as its `0, 1, ...`. -/
def Mem.move (m : Mem) (t c : Nat) (caps : List Nat) : Mem :=
  { m with sl := fun t' x' => if t' = c then (caps[x']?).bind (m.sl t)
                              else if t' = t then (if caps.contains x' then none else m.sl t x') else m.sl t' x' }

theorem MemOk.move {m : Mem} (h : MemOk m) {t c : Nat} {caps : List Nat} (hct : c ≠ t)
    (hnd : nodup caps = true) (hs : ∀ y ∈ caps, ∀ sl, m.sl t y = some sl → sl.Sendable) :
    MemOk (m.move t c caps) := by
  let m' := m.move t c caps
  have src : ∀ {t' x' sl}, m'.sl t' x' = some sl →
      (t' = c ∧ ∃ y, caps[x']? = some y ∧ m.sl t y = some sl ∧ sl.Sendable) ∨
      (t' ≠ c ∧ (t' = t → caps.contains x' = false) ∧ m.sl t' x' = some sl) := by
    intro t' x' sl h'
    simp only [m', Mem.move] at h'
    by_cases e1 : t' = c
    · rw [ite_eq_left e1] at h'
      obtain ⟨y, hy, hsl⟩ := Option.bind_eq_some_iff.mp h'
      exact Or.inl ⟨e1, y, hy, hsl, hs y (List.mem_of_getElem? hy) sl hsl⟩
    · rw [ite_eq_right e1] at h'
      by_cases e2 : t' = t
      · subst e2
        rw [ite_eq_left rfl] at h'
        cases e3 : caps.contains x'
        · rw [e3] at h'; exact Or.inr ⟨e1, fun _ => rfl, h'⟩
        · rw [e3] at h'; cases h'
      · rw [ite_eq_right e2] at h'
        exact Or.inr ⟨e1, fun e => absurd e e2, h'⟩
  have old : ∀ {t' x' sl}, m'.sl t' x' = some sl → ∃ t'' x'', m.sl t'' x'' = some sl := by
    intro t' x' sl h'
    rcases src h' with ⟨_, y, _, hy, _⟩ | ⟨_, _, hy⟩
    · exact ⟨_, _, hy⟩
    · exact ⟨_, _, hy⟩
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro t' x' sl h'
    obtain ⟨_, _, hy⟩ := old h'
    exact h.below _ _ _ hy
  · intro t' x' sl f w h' hm
    obtain ⟨_, _, hy⟩ := old h'
    exact h.occ _ _ _ _ _ hy hm
  · intro t' x' f w h'
    rcases src h' with ⟨_, _, _, _, hsd⟩ | ⟨_, _, hy⟩
    · exact hsd.elim
    · exact h.guard _ _ _ _ hy
  · intro t1 x1 t2 x2 f w w' h1 h2
    rcases src h1 with ⟨_, _, _, _, hsd⟩ | ⟨_, _, hy1⟩
    · exact hsd.elim
    rcases src h2 with ⟨_, _, _, _, hsd⟩ | ⟨_, _, hy2⟩
    · exact hsd.elim
    exact h.guardUniq _ _ _ _ _ _ _ hy1 hy2
  · intro u g f w t' x' sl l hg h' hm hl
    rcases src hg with ⟨_, _, _, _, hsd⟩ | ⟨_, _, hg⟩
    · exact hsd.elim
    rcases src h' with ⟨_, y, _, hy, hsd⟩ | ⟨_, _, hy⟩
    · exact absurd rfl (hsd.noLocal.2 f w hm _ hl)
    · exact h.single _ _ _ _ _ _ _ _ hg hy hm hl
  · let ψ : HId → HId := fun hid => match hid with
      | .slot t' x' => if t' = c then .slot t (caps.getD x' 0) else .slot t' x'
      | .mtx f => .mtx f
    refine h.compat.transfer ψ (fun t0 hid a H => ?_) ?_
    · cases hid with
      | slot t' x' =>
        obtain ⟨rfl, sl, h', ha⟩ := H
        rcases src h' with ⟨rfl, y, hy, hsl, hsd⟩ | ⟨hn, _, hsl⟩
        · refine ⟨t, .slot t y, ⟨rfl, sl, hsl, ha⟩, fun e => absurd e (hsd.noLocal.1 a ha), fun _ => ?_⟩
          simp only [ψ, ite_true, List.getD_eq_getElem?_getD, hy, Option.getD_some]
        · exact ⟨t', .slot t' x', ⟨rfl, sl, hsl, ha⟩, fun _ => rfl, fun _ => by simp [ψ, hn]⟩
      | mtx f =>
        obtain ⟨x', sl, w, h', hm, hf, ha⟩ := H
        rcases src h' with ⟨rfl, y, hy, hsl, hsd⟩ | ⟨hn, _, hsl⟩
        · exact ⟨t, .mtx f, ⟨y, sl, w, hsl, hm, hf, ha⟩, fun e => absurd e (hsd.noLocal.2 f w hm a ha),
            fun _ => rfl⟩
        · exact ⟨t0, .mtx f, ⟨x', sl, w, hsl, hm, hf, ha⟩, fun _ => rfl, fun _ => rfl⟩
    · intro t1 h1 a1 t2 h2 a2 H1 H2 _ _ he
      cases h1 with
      | mtx f1 => cases h2 with
        | mtx f2 => exact he
        | slot t2' x2 => simp only [ψ] at he; split at he <;> cases he
      | slot t1' x1 =>
        cases h2 with
        | mtx f2 => simp only [ψ] at he; split at he <;> cases he
        | slot t2' x2 =>
          obtain ⟨rfl, sl1, h1', _⟩ := H1
          obtain ⟨rfl, sl2, h2', _⟩ := H2
          simp only [ψ] at he
          rcases src h1' with ⟨rfl, y1, hy1, _⟩ | ⟨hn1, hc1, _⟩ <;>
            rcases src h2' with ⟨rfl, y2, hy2, _⟩ | ⟨hn2, hc2, _⟩
          · simp only [ite_true, HId.slot.injEq, List.getD_eq_getElem?_getD, hy1, hy2,
              Option.getD_some] at he
            rw [nodup_index hnd hy1 (he.2 ▸ hy2)]
          · simp only [ite_true, hn2, ite_false, HId.slot.injEq, List.getD_eq_getElem?_getD, hy1,
              Option.getD_some] at he
            obtain ⟨rfl, rfl⟩ := he
            have := hc2 rfl
            rw [List.contains_iff_mem.mpr (List.mem_of_getElem? hy1)] at this; cases this
          · simp only [ite_true, hn1, ite_false, HId.slot.injEq, List.getD_eq_getElem?_getD, hy2,
              Option.getD_some] at he
            obtain ⟨rfl, rfl⟩ := he
            have := hc1 rfl
            rw [List.contains_iff_mem.mpr (List.mem_of_getElem? hy2)] at this; cases this
          · simp only [hn1, hn2, ite_false] at he
            exact he

end TbcConc.Typed
