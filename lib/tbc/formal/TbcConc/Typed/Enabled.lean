import TbcConc.Typed.Sound

/-!
# What a well-typed thread can always run

`enabled p hp hs hc hl hj`: in a state a well-typed program reaches, a thread whose next statement
is neither `lock` nor `join` has its step enabled, `step` returns `some`. So `Race` quantifies over
steps that really run: the only statements that wait are a `lock` of a held mutex and a `join` of a
thread that has not finished, as in Rust; a well-typed program never gets stuck elsewhere.

Typing gives the shape of what a path reaches (an `int` to write, an `arc` to clone); what it does
not give is the kind of the heap cell there, which `step` also matches on. `State.Shaped` adds it:
every location of every variable holds a cell of the kind its value gives it, and a mutex's lock
cell the layout it guards. It holds initially and every step keeps it, because no step changes the
kind of an allocated cell and `new` writes only above `next`.
-/

namespace TbcConc.Typed

/-- `c'` has the kind of `c`: a plain integer stays one, an atomic stays one, and a lock keeps the
layout it guards. -/
def Cell.Kin : Cell → Cell → Prop
  | .free, _ => True
  | .plain _, c => ∃ n, c = .plain n
  | .atom _, c => ∃ n, c = .atom n
  | .mutex _ w, c => ∃ u, c = .mutex u w

theorem Cell.Kin.refl : ∀ c : Cell, c.Kin c
  | .free => trivial
  | .plain n => ⟨n, rfl⟩
  | .atom n => ⟨n, rfl⟩
  | .mutex u _ => ⟨u, rfl⟩

/-- Each location of a value holds a cell of the kind the value gives it. -/
def Val.Shaped (h : Nat → Cell) : Val → Prop
  | .int l => ∃ n, h l = .plain n
  | .atomic l => ∃ n, h l = .atom n
  | .cell v => v.Shaped h
  | .mutex f v => (∃ u, h f = .mutex u v) ∧ v.Shaped h
  | .arc c v => (∃ n, h c = .atom n) ∧ v.Shaped h
  | .rc c v => (∃ n, h c = .plain n) ∧ v.Shaped h
  | .ref v => v.Shaped h

def Slot.Shaped (h : Nat → Cell) : Slot → Prop
  | .val v => v.Shaped h
  | .guard f v => (∃ u, h f = .mutex u v) ∧ v.Shaped h
  | .handle _ => True

theorem Cell.Kin.of_eq {c c' : Cell} (hk : c.Kin c') :
    (∀ n, c = .plain n → ∃ n', c' = .plain n') ∧ (∀ n, c = .atom n → ∃ n', c' = .atom n') ∧
      (∀ u w, c = .mutex u w → ∃ u', c' = .mutex u' w) := by
  refine ⟨fun n e => ?_, fun n e => ?_, fun u w e => ?_⟩ <;> subst e <;> exact hk

theorem Val.Shaped.mono {h h' : Nat → Cell} :
    ∀ {v : Val}, v.Shaped h → (∀ l ∈ v.locs, (h l).Kin (h' l)) → v.Shaped h'
  | .int l, ⟨n, e⟩, hk => (hk l (by simp [Val.locs])).of_eq.1 n e
  | .atomic l, ⟨n, e⟩, hk => (hk l (by simp [Val.locs])).of_eq.2.1 n e
  | .cell v, hv, hk => Val.Shaped.mono (v := v) hv hk
  | .mutex f v, ⟨⟨u, e⟩, hv⟩, hk =>
    ⟨(hk f (by simp [Val.locs])).of_eq.2.2 u v e,
      Val.Shaped.mono hv fun l hl => hk l (List.mem_cons_of_mem _ hl)⟩
  | .arc c v, ⟨⟨n, e⟩, hv⟩, hk =>
    ⟨(hk c (by simp [Val.locs])).of_eq.2.1 n e,
      Val.Shaped.mono hv fun l hl => hk l (List.mem_cons_of_mem _ hl)⟩
  | .rc c v, ⟨⟨n, e⟩, hv⟩, hk =>
    ⟨(hk c (by simp [Val.locs])).of_eq.1 n e,
      Val.Shaped.mono hv fun l hl => hk l (List.mem_cons_of_mem _ hl)⟩
  | .ref v, hv, hk => Val.Shaped.mono (v := v) hv hk

theorem Slot.Shaped.mono {h h' : Nat → Cell} {sl : Slot} (hs : sl.Shaped h)
    (hk : ∀ l ∈ sl.locs, (h l).Kin (h' l)) : sl.Shaped h' := by
  cases sl with
  | val v => exact Val.Shaped.mono (v := v) hs hk
  | guard f v =>
    obtain ⟨⟨u, e⟩, hv⟩ := hs
    exact ⟨(hk f (by simp [Slot.locs])).of_eq.2.2 u v e,
      Val.Shaped.mono hv fun l hl => hk l (List.mem_cons_of_mem _ hl)⟩
  | handle _ => trivial

/-- What a path reaches is shaped when where it starts is. -/
theorem Val.Shaped.at {h : Nat → Cell} :
    ∀ {k : Nat} {v : Val} {m : Mode} {w : Val} {m' : Mode}, v.Shaped h → v.at m k = some (w, m') →
      w.Shaped h
  | 0, _, _, _, _, hv, e => by
    simp only [Val.at, Option.some.injEq, Prod.mk.injEq] at e
    obtain ⟨rfl, rfl⟩ := e; exact hv
  | k + 1, v, _, _, _, hv, e => by
    cases v with
    | int _ => simp [Val.at] at e
    | atomic _ => simp [Val.at] at e
    | mutex _ _ => simp [Val.at] at e
    | cell u => exact Val.Shaped.at (k := k) (v := u) hv e
    | arc _ u => exact Val.Shaped.at (k := k) (v := u) hv.2 e
    | rc _ u => exact Val.Shaped.at (k := k) (v := u) hv.2 e
    | ref u => exact Val.Shaped.at (k := k) (v := u) hv e

theorem Slot.Shaped.path {h : Nat → Cell} {sl : Slot} {k : Nat} {w : Val} {m : Mode} (hs : sl.Shaped h)
    (e : sl.path k = some (w, m)) : w.Shaped h := by
  cases sl with
  | val v => exact Val.Shaped.at (v := v) hs e
  | guard f v => exact Val.Shaped.at (v := v) hs.2 e
  | handle _ => simp [Slot.path] at e

/-- A fresh value is shaped by a heap that holds the cells it starts with. -/
theorem Inc.shaped {H : Nat → Cell} :
    ∀ {v : Val} {n : Nat}, Inc n v → (∀ l c, v.init l = some c → H l = c) → v.Shaped H
  | .int l, _, _, hH => ⟨0, hH l _ (by simp [Val.init])⟩
  | .atomic l, _, _, hH => ⟨0, hH l _ (by simp [Val.init])⟩
  | .cell v, _, hi, hH => Inc.shaped (v := v) hi hH
  | .mutex f v, _, hi, hH => by
    refine ⟨⟨0, hH f _ (by simp [Val.init])⟩, Inc.shaped hi.2 fun l c e => hH l c ?_⟩
    have hl : l ≠ f := by
      rintro rfl; rw [Inc.init_below hi.2 (by omega)] at e; cases e
    simp [Val.init, hl, e]
  | .arc c v, _, hi, hH => by
    refine ⟨⟨1, hH c _ (by simp [Val.init])⟩, Inc.shaped hi.2 fun l d e => hH l d ?_⟩
    have hl : l ≠ c := by
      rintro rfl; rw [Inc.init_below hi.2 (by omega)] at e; cases e
    simp [Val.init, hl, e]
  | .rc c v, _, hi, hH => by
    refine ⟨⟨1, hH c _ (by simp [Val.init])⟩, Inc.shaped hi.2 fun l d e => hH l d ?_⟩
    have hl : l ≠ c := by
      rintro rfl; rw [Inc.init_below hi.2 (by omega)] at e; cases e
    simp [Val.init, hl, e]
  | .ref v, _, hi, hH => Inc.shaped (v := v) hi hH

/-- Every variable of every thread is shaped by the heap. -/
def State.Shaped (s : State) : Prop := ∀ t x sl, (s.threads t).slots x = some sl → sl.Shaped s.heap

theorem State.slots_setCode (s : State) (t : Nat) (c : List Stmt) (t' : Nat) :
    ((s.setCode t c).threads t').slots = (s.threads t').slots := by
  by_cases e : t' = t
  · subst e; simp
  · simp [e]

theorem State.slots_setSlot (s : State) (t x : Nat) (o : Option Slot) (t' x' : Nat) :
    ((s.setSlot t x o).threads t').slots x' = if t' = t ∧ x' = x then o else (s.threads t').slots x' := by
  by_cases e : t' = t
  · subst e; by_cases e' : x' = x <;> simp [e', upd]
  · simp [e]

/-- The general step: the heap keeps the kind of every cell a variable reaches, and every variable
afterwards is an old one or a new one that is shaped. -/
theorem State.Shaped.of {s s' : State} (hS : s.Shaped)
    (hk : ∀ t x sl, (s.threads t).slots x = some sl → ∀ l ∈ sl.locs, (s.heap l).Kin (s'.heap l))
    (hsl : ∀ t x sl, (s'.threads t).slots x = some sl →
      (∃ t0 x0, (s.threads t0).slots x0 = some sl) ∨ sl.Shaped s'.heap) : s'.Shaped := by
  intro t x sl e
  rcases hsl t x sl e with ⟨t0, x0, e0⟩ | h
  · exact (hS t0 x0 sl e0).mono (hk t0 x0 sl e0)
  · exact h

/-- One location changes, keeping its kind. -/
theorem kin_upd {h : Nat → Cell} {l : Nat} {c : Cell} (hc : (h l).Kin c) (l' : Nat) :
    (h l').Kin (upd h l c l') := by
  simp only [upd]; split
  · subst l'; exact hc
  · exact Cell.Kin.refl _

/-- Every step keeps the heap shaped. Only `new` uses the ownership invariant: what it allocates
lies at or above `next`, above every location a variable reaches. -/
theorem State.Shaped.preserve {p : Program} {s s' : State} {t : Nat} {a : Option Access} (hI : Inv p s)
    (hS : s.Shaped) (hs : step p s t = some (s', a)) : s'.Shaped := by
  cases hcode : (s.threads t).code with
  | nil => simp [step, hcode] at hs
  | cons c rest =>
  -- Shorthands for the common forms of the new state.
  have same : ∀ s1 : State, s1.heap = s.heap → (∀ t' x', (s1.threads t').slots x' = (s.threads t').slots x') →
      s1.Shaped := fun s1 hh hsl =>
    hS.of (fun _ _ _ _ l _ => hh ▸ Cell.Kin.refl _) fun t' x' sl e => Or.inl ⟨t', x', (hsl t' x') ▸ e⟩
  have setOne : ∀ s1 : State, ∀ l c', (s.heap l).Kin c' → s1.heap = upd s.heap l c' →
      (∀ t' x' sl, (s1.threads t').slots x' = some sl →
        (∃ t0 x0, (s.threads t0).slots x0 = some sl) ∨ sl.Shaped s1.heap) → s1.Shaped :=
    fun s1 l c' hc hh hsl => hS.of (fun _ _ _ _ l' _ => hh ▸ kin_upd hc l') hsl
  cases c <;> simp only [step, hcode] at hs
  case new x ty =>
    obtain ⟨rfl, rfl⟩ := hs
    obtain ⟨hinc, _, _⟩ := alloc_props ty s.next
    refine hS.of (fun t' x' sl e l hl => ?_) fun t' x' sl e => ?_
    · have hlt := hI.mem.below t' x' sl e l hl
      show (s.heap l).Kin (((alloc ty s.next).init l).getD (s.heap l))
      rw [Inc.init_below hinc hlt]; exact Cell.Kin.refl _
    · simp only [State.slots_setSlot, State.slots_setCode] at e
      split at e
      · cases e
        exact Or.inr (Inc.shaped (H := fun l => ((alloc ty s.next).init l).getD (s.heap l)) hinc
          fun l c e => by simp only [e, Option.getD_some])
      · exact Or.inl ⟨t', x', e⟩
  case read x k =>
    split at hs
    · obtain ⟨rfl, rfl⟩ := hs; exact same _ rfl fun t' x' => by simp only [State.slots_setCode]
    · cases hs
  case write x k n =>
    split at hs
    · split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        refine setOne _ _ _ (by rw [hcell]; exact ⟨n, rfl⟩) rfl fun t' x' sl e => Or.inl ⟨t', x', ?_⟩
        simpa [State.setHeap_threads, State.slots_setCode] using e
      · cases hs
    · cases hs
  case fetchAdd x k n =>
    split at hs
    · split at hs
      · rename_i a0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        refine setOne _ _ _ (by rw [hcell]; exact ⟨_, rfl⟩) rfl fun t' x' sl e => Or.inl ⟨t', x', ?_⟩
        simpa [State.setHeap_threads, State.slots_setCode] using e
      · cases hs
    · cases hs
  case lock g x k =>
    split at hs
    · rename_i f w0 m hpath
      split at hs
      · rename_i w hcell
        obtain ⟨rfl, rfl⟩ := hs
        obtain ⟨src, hsrc, hp⟩ := Option.bind_eq_some_iff.mp hpath
        obtain ⟨⟨u, hu⟩, hw0⟩ := (hS t x src hsrc).path hp
        rw [hcell] at hu
        have hw : w0 = w := (Cell.mutex.inj hu).2.symm
        have hw0 : w.Shaped s.heap := hw ▸ hw0
        have hk : (s.heap f).Kin (.mutex (t + 1) w) := by rw [hcell]; exact ⟨_, rfl⟩
        refine setOne _ _ _ hk rfl fun t' x' sl e => ?_
        simp only [State.slots_setSlot, State.setHeap_threads, State.slots_setCode] at e
        split at e
        · cases e
          refine Or.inr ⟨⟨t + 1, by simp [State.setSlot, State.setHeap, upd]⟩, ?_⟩
          exact hw0.mono fun l _ => kin_upd hk l
        · exact Or.inl ⟨t', x', e⟩
      · cases hs
    · cases hs
  case unlock g =>
    split at hs
    · split at hs
      · rename_i f w' _ k w hcell
        obtain ⟨rfl, rfl⟩ := hs
        refine setOne _ _ _ (by rw [hcell]; exact ⟨_, rfl⟩) rfl fun t' x' sl e => ?_
        simp only [State.slots_setSlot, State.setHeap_threads, State.slots_setCode] at e
        split at e
        · cases e
        · exact Or.inl ⟨t', x', e⟩
      · cases hs
    · cases hs
  case clone y x k =>
    split at hs
    · rename_i c w m hpath
      split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        obtain ⟨src, hsrc, hp⟩ := Option.bind_eq_some_iff.mp hpath
        have hv := (hS t x src hsrc).path hp
        have hk : (s.heap c).Kin (.atom (n0 + 1)) := by rw [hcell]; exact ⟨_, rfl⟩
        refine setOne _ _ _ hk rfl fun t' x' sl e => ?_
        simp only [State.slots_setSlot, State.setHeap_threads, State.slots_setCode] at e
        split at e
        · cases e
          exact Or.inr (Val.Shaped.mono (v := .arc c w) hv fun l _ => kin_upd hk l)
        · exact Or.inl ⟨t', x', e⟩
      · cases hs
    · rename_i c w m hpath
      split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        obtain ⟨src, hsrc, hp⟩ := Option.bind_eq_some_iff.mp hpath
        have hv := (hS t x src hsrc).path hp
        have hk : (s.heap c).Kin (.plain (n0 + 1)) := by rw [hcell]; exact ⟨_, rfl⟩
        refine setOne _ _ _ hk rfl fun t' x' sl e => ?_
        simp only [State.slots_setSlot, State.setHeap_threads, State.slots_setCode] at e
        split at e
        · cases e
          exact Or.inr (Val.Shaped.mono (v := .rc c w) hv fun l _ => kin_upd hk l)
        · exact Or.inl ⟨t', x', e⟩
      · cases hs
    · cases hs
  case drop x =>
    have rm : ∀ s1 : State, (s1.Shaped → ((s1.setCode t rest).setSlot t x none).Shaped) := by
      intro s1 h1 t' x' sl e
      simp only [State.slots_setSlot, State.slots_setCode] at e
      split at e
      · cases e
      · exact h1 t' x' sl e
    have rm' : ∀ s1 : State, s1.Shaped → (s1.setSlot t x none).Shaped := by
      intro s1 h1 t' x' sl e
      simp only [State.slots_setSlot] at e
      split at e
      · cases e
      · exact h1 t' x' sl e
    split at hs
    · split at hs
      · rename_i hcell
        obtain ⟨rfl, rfl⟩ := hs
        exact rm' _ (setOne _ _ _ (by rw [hcell]; exact ⟨_, rfl⟩) rfl fun t' x' sl e =>
          Or.inl ⟨t', x', by simpa [State.slots_setCode] using e⟩)
      · cases hs
    · split at hs
      · rename_i hcell
        obtain ⟨rfl, rfl⟩ := hs
        exact rm' _ (setOne _ _ _ (by rw [hcell]; exact ⟨_, rfl⟩) rfl fun t' x' sl e =>
          Or.inl ⟨t', x', by simpa [State.slots_setCode] using e⟩)
      · cases hs
    · obtain ⟨rfl, rfl⟩ := hs; exact rm _ hS
    · cases hs
  case deref y x k =>
    split at hs
    · rename_i w m hpath
      obtain ⟨rfl, rfl⟩ := hs
      obtain ⟨src, hsrc, hp⟩ := Option.bind_eq_some_iff.mp hpath
      have hv := (hS t x src hsrc).path hp
      refine hS.of (fun _ _ _ _ l _ => Cell.Kin.refl _) fun t' x' sl e => ?_
      simp only [State.slots_setSlot, State.slots_setCode] at e
      split at e
      · cases e; exact Or.inr (show Val.Shaped _ (.ref w) from hv)
      · exact Or.inl ⟨t', x', e⟩
    · cases hs
  case spawn h fi caps =>
    split at hs
    · obtain ⟨rfl, rfl⟩ := hs
      refine hS.of (fun _ _ _ _ l _ => Cell.Kin.refl _) fun t' x' sl e => ?_
      by_cases e1 : t' = s.count
      · subst e1
        simp only [upd, ite_true] at e
        obtain ⟨y, -, ey⟩ := Option.bind_eq_some_iff.mp e
        exact Or.inl ⟨t, y, ey⟩
      · by_cases e2 : t' = t
        · subst e2
          simp only [upd, e1, ite_true, ite_false] at e
          by_cases e3 : x' = h
          · simp only [e3, ite_true] at e; cases e; exact Or.inr trivial
          · simp only [e3, ite_false] at e
            split at e
            · cases e
            · exact Or.inl ⟨t', x', e⟩
        · simp only [upd, e1, e2, ite_false] at e
          exact Or.inl ⟨t', x', e⟩
    · cases hs
  case join h =>
    split at hs
    · split at hs
      · obtain ⟨rfl, rfl⟩ := hs
        intro t' x' sl e
        simp only [State.slots_setSlot, State.slots_setCode] at e
        split at e
        · cases e
        · exact hS t' x' sl e
      · cases hs
    · cases hs

theorem Reach.shaped {p : Program} {s : State} (hp : p.wellTyped = true) (h : Reach p s) : s.Shaped := by
  induction h with
  | init =>
    intro t x sl e
    simp only [State.initial, upd] at e
    split at e <;> cases e
  | step hr hs ih => exact ih.preserve (hr.inv hp) hs

/-- Typing gives what a path reaches. -/
theorem typed_path {slots : Nat → Option Slot} {Γ : Ctx} (hΓ : SlotsTyped slots Γ) {x k : Nat} {T : Ty}
    {m : Mode} (h : Γ.path x k = some (T, m)) :
    ∃ sl v, slots x = some sl ∧ sl.path k = some (v, m) ∧ v.ty = T := by
  obtain ⟨st, hst, hp⟩ := Option.bind_eq_some_iff.mp h
  have hx := hΓ x
  rw [hst] at hx
  obtain ⟨sl, hsl, rfl⟩ := Option.map_eq_some_iff.mp hx
  have key : ∀ u : Val, (u.at .own k).map (fun q => (q.1.ty, q.2)) = some (T, m) →
      ∃ v, u.at .own k = some (v, m) ∧ v.ty = T := by
    intro u e
    obtain ⟨⟨v, m'⟩, e1, e2⟩ := Option.map_eq_some_iff.mp e
    simp only [Prod.mk.injEq] at e2
    obtain ⟨rfl, rfl⟩ := e2
    exact ⟨v, e1, rfl⟩
  cases sl with
  | val u =>
    obtain ⟨v, e, hv⟩ := key u (by rw [Val.at_ty]; exact hp)
    exact ⟨_, v, hsl, e, hv⟩
  | guard f u =>
    obtain ⟨v, e, hv⟩ := key u (by rw [Val.at_ty]; exact hp)
    exact ⟨_, v, hsl, e, hv⟩
  | handle _ => simp [Slot.ty, STy.path] at hp

/-- **Enabling.** In a state a well-typed program reaches, a thread whose next statement is neither a
`lock` nor a `join` can run it. -/
theorem enabled (p : Program) (hp : p.wellTyped = true) {s : State} (hs : Reach p s) {t : Nat}
    {c : Stmt} {rest : List Stmt} (hc : (s.threads t).code = c :: rest)
    (hl : ∀ g x k, c ≠ .lock g x k) (hj : ∀ h, c ≠ .join h) : (step p s t).isSome = true := by
  have hI := hs.inv hp
  have hS := hs.shaped hp
  obtain ⟨Γ, hΓ, hck⟩ := hI.threads t
  rw [hc] at hck
  simp only [checkBlock] at hck
  obtain ⟨Γ', hc1, -⟩ : ∃ Γ', checkStmt p Γ c = some Γ' ∧ (checkBlock p Γ' rest).isSome = true := by
    cases e : checkStmt p Γ c with
    | none => rw [e] at hck; cases hck
    | some Γ' => rw [e] at hck; exact ⟨Γ', rfl, hck⟩
  -- What a typed path reaches, as `step` reads it.
  have reach : ∀ {x k T m}, Γ.path x k = some (T, m) → ∃ sl v, (s.threads t).slots x = some sl ∧
      ((s.threads t).slots x).bind (·.path k) = some (v, m) ∧ v.ty = T ∧ v.Shaped s.heap := by
    intro x k T m h
    obtain ⟨sl, v, hsl, hpv, hv⟩ := typed_path hΓ h
    exact ⟨sl, v, hsl, by rw [hsl]; exact hpv, hv, (hS t x sl hsl).path hpv⟩
  cases c with
  | new x ty => simp [step, hc]
  | read x k =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    · rename_i m he
      obtain ⟨_, v, _, hpv, hv, _⟩ := reach he
      cases v <;> simp [Val.ty] at hv
      simp only [hpv]; rfl
    · cases hc1
  | write x k n =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    all_goals first
      | rename_i he
        obtain ⟨_, v, _, hpv, hv, hsh⟩ := reach he
        cases v <;> simp [Val.ty] at hv
        obtain ⟨n0, e⟩ := hsh
        simp only [hpv, e]; rfl
      | cases hc1
  | fetchAdd x k n =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    · rename_i m he
      obtain ⟨_, v, _, hpv, hv, hsh⟩ := reach he
      cases v <;> simp [Val.ty] at hv
      obtain ⟨n0, e⟩ := hsh
      simp only [hpv, e]; rfl
    · cases hc1
  | lock g x k => exact absurd rfl (hl g x k)
  | unlock g =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    · rename_i u he
      have hx := hΓ g
      rw [he] at hx
      obtain ⟨sl, hsl, hty⟩ := Option.map_eq_some_iff.mp hx
      cases sl with
      | guard f w =>
        obtain ⟨⟨u', e⟩, _⟩ := hS t g _ hsl
        simp only [hsl, e]; rfl
      | val _ => simp [Slot.ty] at hty
      | handle _ => simp [Slot.ty] at hty
    · cases hc1
  | clone y x k =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    · rename_i u m he
      obtain ⟨_, v, _, hpv, hv, hsh⟩ := reach he
      cases v <;> simp [Val.ty] at hv
      obtain ⟨⟨n0, e⟩, _⟩ := hsh
      simp only [hpv, e]; rfl
    · rename_i u m he
      obtain ⟨_, v, _, hpv, hv, hsh⟩ := reach he
      cases v <;> simp [Val.ty] at hv
      obtain ⟨⟨n0, e⟩, _⟩ := hsh
      simp only [hpv, e]; rfl
    · cases hc1
  | drop x =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    · rename_i u he
      have hx := hΓ x
      rw [he] at hx
      obtain ⟨sl, hsl, hty⟩ := Option.map_eq_some_iff.mp hx
      have hsh := hS t x sl hsl
      cases sl with
      | val v =>
        cases v with
        | arc c w => obtain ⟨⟨n0, e⟩, _⟩ := hsh; simp only [hsl, e]; rfl
        | rc c w => obtain ⟨⟨n0, e⟩, _⟩ := hsh; simp only [hsl, e]; rfl
        | int _ => simp only [hsl]; rfl
        | atomic _ => simp only [hsl]; rfl
        | cell _ => simp only [hsl]; rfl
        | mutex _ _ => simp only [hsl]; rfl
        | ref _ => simp only [hsl]; rfl
      | guard _ _ => simp [Slot.ty] at hty
      | handle _ => simp [Slot.ty] at hty
    · cases hc1
  | deref y x k =>
    simp only [step, hc]
    simp only [checkStmt] at hc1
    split at hc1
    · rename_i u he
      obtain ⟨_, v, _, hpv, _, _⟩ := reach he
      simp only [hpv]; rfl
    · cases hc1
  | spawn h fi caps =>
    simp only [step, hc]
    cases e : p.fns[fi]? with
    | none => simp [checkStmt, e] at hc1
    | some fn => simp
  | join h => exact absurd rfl (hj h)

end TbcConc.Typed
