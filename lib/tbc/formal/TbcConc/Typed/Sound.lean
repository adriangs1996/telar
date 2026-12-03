import TbcConc.Typed.Mem

/-!
# A well-typed program never races

`raceFree p hp hs : ¬ Race p s`: if `p.wellTyped`, no state `s` it reaches has two distinct threads
whose enabled steps make plain accesses to the same location, one of them a write. Enabled means
`step` runs it; plain means `step` reports it, which an atomic access, a lock and an `arc`'s count
never are. An access under a held mutex is plain and counted: the lock is what orders it.

The proof is an invariant over reachable states, `Inv`: each thread's variables have the types its
remaining code is checked against, threads not started are empty, and the ownership accounting
`MemOk` of `TbcConc.Typed.Mem` holds: every plain location is held for writing by one variable, or
by the variables of one thread when an `rc`'s count or the inside of a shared `cell` (`localWrite`),
or only read; a free mutex holds what it guards, a held one leaves it to its single guard.
`Inv.preserve` shows every step keeps it, using the typing at three places: a write goes through an
owned path or a shared `cell`, a `&` is taken only through a shared path, and what `spawn` moves is
`Send`, which (`Val.traits_atoms`, `Val.traits_mutexes`) has no `localWrite` and guards nothing that
has one. `Inv.access` shows the plain access of an enabled step is one its thread holds, and
`Compat` lets no other thread hold the location then.

What the theorem covers: threads with their own variables, spawned with moved captures and
joined, or never joined (a detached thread keeps running and the theorem still holds), spawning
in turn; atomics; mutexes, nested in what they guard or in an `arc`; `arc`, `rc`, `cell` and `&`
over any type the grammar builds; any interleaving.

What it leaves out:
- Orderings other than sequential consistency: the semantics interleaves steps, and an atomic is
  never a race by definition. Mixed plain and atomic accesses to one location do not arise.
- Scoped threads and borrowing a thread's variables: a `&` points into an `arc` or an `rc`, or at a
  fresh value that `new` of a `&T` leaks, never at a thread's variables; memory is never freed, so
  lifetimes and `'static` are not modeled; there is no `&mut` and no borrow checker.
- Records and tuples: each type has one component at most, so a value is a chain (`Ty`), never two
  fields side by side.
- The `Send` half of the rule for `arc T`: in this grammar every `Sync` type is `Send`
  (`Ty.sync_send`, in `TbcConc.Typed.Examples`), so that conjunct never rejects; and the model never
  drops what an `arc` holds when its last clone goes, the case Rust's `Send` conjunct guards.
- Values flowing between statements: `read` returns no value, `join` returns nothing from the
  thread, and no statement moves a value from one variable to another.
- Moving a value into or out of a mutex, a cell, an `arc` or an `rc` after it is built (`new` builds
  a value whole), `get_mut`, `try_unwrap`, and freeing memory; a `cell` is written only as an
  integer.
- Branches and loops: a thread's code is a list of statements.
- Progress: a well-typed program may wait forever on a lock or a join. What is proven is that
  nothing else waits (`enabled`, in `TbcConc.Typed.Enabled`): in a reachable state, a thread whose
  next statement is neither a `lock` nor a `join` can run it.
- The link from tbc's C++ check to this model is trusted: that tbc infers the traits as `Ty.traits`
  does, that its thread boundaries are `spawn`, and that `ds::Arc`, `std::mutex`, `std::atomic` and
  the rest behave as their counterparts here. tbc's check is stricter: a sent value may not borrow
  at all, where the model accepts a `&` into an `arc` or at a leaked value.
-/

namespace TbcConc.Typed

def State.mem (s : State) : Mem := ⟨fun t x => (s.threads t).slots x, s.heap, s.next⟩

theorem State.mem_setCode (s : State) (t : Nat) (c : List Stmt) : (s.setCode t c).mem = s.mem := by
  simp only [State.mem, State.setCode, upd, Mem.mk.injEq, and_true]
  funext t' x'
  split <;> simp_all

theorem State.mem_setSlot (s : State) (t x : Nat) (o : Option Slot) :
    (s.setSlot t x o).mem = s.mem.set t x o := by
  simp only [State.mem, State.setSlot, Mem.set, upd, Mem.mk.injEq, and_true]
  funext t' x'
  by_cases h1 : t' = t <;> by_cases h2 : x' = x <;> simp [h1, h2, upd]

theorem State.mem_setHeap (s : State) (l : Nat) (c : Cell) :
    (s.setHeap l c).mem = { s.mem with heap := upd s.heap l c } := rfl

@[simp] theorem State.setCode_self (s : State) (t : Nat) (c : List Stmt) :
    (s.setCode t c).threads t = { s.threads t with code := c } := by simp [State.setCode, upd]

@[simp] theorem State.setCode_ne (s : State) {t t' : Nat} (c : List Stmt) (h : t' ≠ t) :
    (s.setCode t c).threads t' = s.threads t' := by simp [State.setCode, upd, h]

@[simp] theorem State.setSlot_self (s : State) (t x : Nat) (o : Option Slot) :
    (s.setSlot t x o).threads t = { s.threads t with slots := upd (s.threads t).slots x o } := by
  simp [State.setSlot, upd]

@[simp] theorem State.setSlot_ne (s : State) {t t' : Nat} (x : Nat) (o : Option Slot) (h : t' ≠ t) :
    (s.setSlot t x o).threads t' = s.threads t' := by simp [State.setSlot, upd, h]

@[simp] theorem State.setHeap_threads (s : State) (l : Nat) (c : Cell) : (s.setHeap l c).threads = s.threads := rfl

@[simp] theorem State.setCode_count (s : State) (t : Nat) (c : List Stmt) : (s.setCode t c).count = s.count := rfl

@[simp] theorem State.setSlot_count (s : State) (t x : Nat) (o : Option Slot) :
    (s.setSlot t x o).count = s.count := rfl

@[simp] theorem State.setHeap_count (s : State) (l : Nat) (c : Cell) : (s.setHeap l c).count = s.count := rfl

def SlotsTyped (slots : Nat → Option Slot) (Γ : Ctx) : Prop := ∀ x, (slots x).map Slot.ty = Γ x

def ThreadOk (p : Program) (th : Thread) : Prop :=
  ∃ Γ, SlotsTyped th.slots Γ ∧ (checkBlock p Γ th.code).isSome = true

structure Inv (p : Program) (s : State) : Prop where
  threads : ∀ t, ThreadOk p (s.threads t)
  empty : ∀ t, s.count ≤ t → s.threads t = Thread.empty
  mem : MemOk s.mem

theorem SlotsTyped.upd {slots : Nat → Option Slot} {Γ : Ctx} (h : SlotsTyped slots Γ) (x : Nat)
    (o : Option Slot) : SlotsTyped (TbcConc.Typed.upd slots x o) (TbcConc.Typed.upd Γ x (o.map Slot.ty)) := by
  intro y
  simp only [TbcConc.Typed.upd]
  split
  · rfl
  · exact h y

theorem SlotsTyped.none {slots : Nat → Option Slot} {Γ : Ctx} (h : SlotsTyped slots Γ) {x : Nat}
    (hx : Γ x = none) : slots x = none := by
  have := h x; rw [hx] at this
  cases e : slots x with
  | none => rfl
  | some _ => rw [e] at this; cases this

theorem path_typed {slots : Nat → Option Slot} {Γ : Ctx} (hΓ : SlotsTyped slots Γ) {x k : Nat}
    {v : Val} {m : Mode} (h : ((slots x).bind fun sl => sl.path k) = some (v, m)) :
    ∃ sl, slots x = some sl ∧ sl.path k = some (v, m) ∧ Γ.path x k = some (v.ty, m) := by
  obtain ⟨sl, hsl, hp⟩ := Option.bind_eq_some_iff.mp h
  refine ⟨sl, hsl, hp, ?_⟩
  have hx := hΓ x
  rw [hsl] at hx
  simp only [Ctx.path, ← hx, Option.map_some, Option.bind_some]
  exact Slot.path_ty hp

/-- The step of thread `t` changes only its own variables and code. -/
theorem Inv.local {p : Program} {s s' : State} {t : Nat} {rest : List Stmt} {Γ' : Ctx}
    (hI : Inv p s) (ht : t < s.count) (hcode : (s'.threads t).code = rest)
    (hoth : ∀ t', t' ≠ t → s'.threads t' = s.threads t') (hcount : s'.count = s.count)
    (hmem : MemOk s'.mem) (hΓ : SlotsTyped (s'.threads t).slots Γ')
    (hc : (checkBlock p Γ' rest).isSome = true) : Inv p s' := by
  refine ⟨fun t' => ?_, fun t' ht' => ?_, hmem⟩
  · by_cases e : t' = t
    · subst e; exact ⟨Γ', hΓ, hcode ▸ hc⟩
    · rw [hoth t' e]; exact hI.threads t'
  · rw [hoth t' (by omega)]; exact hI.empty t' (by omega)

theorem Slot.sendable_of {sl : Slot} (h : sl.ty.send = true) : sl.Sendable := by
  cases sl with
  | val v => exact h
  | guard _ _ => simp [Slot.ty, STy.send] at h
  | handle _ => trivial

theorem nodup_contains {caps : List Nat} {i y : Nat} (h : caps[i]? = some y) : caps.contains y = true :=
  List.contains_iff_mem.mpr (List.mem_of_getElem? h)

/-- Every step of a well-typed program keeps the invariant. -/
theorem Inv.preserve {p : Program} {s s' : State} {t : Nat} {a : Option Access} (hp : p.wellTyped = true)
    (hI : Inv p s) (hs : step p s t = some (s', a)) : Inv p s' := by
  cases hcode : (s.threads t).code with
  | nil => simp [step, hcode] at hs
  | cons c rest =>
  have ht : t < s.count := by
    apply Classical.byContradiction; intro hge
    have := hI.empty t (by omega)
    rw [this] at hcode; cases hcode
  obtain ⟨Γ, hΓ, hck⟩ := hI.threads t
  rw [hcode] at hck
  simp only [checkBlock] at hck
  obtain ⟨Γ', hc1, hc2⟩ : ∃ Γ', checkStmt p Γ c = some Γ' ∧ (checkBlock p Γ' rest).isSome = true := by
    cases e : checkStmt p Γ c with
    | none => rw [e] at hck; cases hck
    | some Γ' => rw [e] at hck; exact ⟨Γ', rfl, hck⟩
  have hM := hI.mem
  cases c with
  | new x ty =>
    simp only [step, hcode] at hs
    obtain ⟨rfl, rfl⟩ := hs
    simp only [checkStmt] at hc1
    split at hc1
    · cases hc1
      have hx := hΓ.none ‹_›
      obtain ⟨_, hty, _⟩ := alloc_props ty s.next
      refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
      · show MemOk { (((s.setCode t rest).setSlot t x (some (.val (alloc ty s.next)))).mem) with
          heap := _, next := _ }
        rw [State.mem_setSlot, State.mem_setCode]
        exact hM.new hx ty
      · have := hΓ.upd x (some (.val (alloc ty s.next)))
        simpa [Slot.ty, hty] using this
    · cases hc1
  | read x k =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i l m hpath
      obtain ⟨rfl, rfl⟩ := hs
      obtain ⟨_, _, _, hty⟩ := path_typed hΓ hpath
      simp only [checkStmt, hty, Val.ty] at hc1
      cases hc1
      refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
      · rw [State.mem_setCode]; exact hM
      · simpa using hΓ
    · cases hs
  | write x k n =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i l m hpath
      obtain ⟨_, _, _, hty⟩ := path_typed hΓ hpath
      split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        have hΓ' : Γ' = Γ := by
          simp only [checkStmt, hty, Val.ty] at hc1
          cases m <;> simp at hc1 <;> exact hc1.symm
        subst hΓ'
        refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
        · rw [State.mem_setHeap, State.mem_setCode]
          exact hM.setHeap (fun u w e => by simp [State.mem] at e; rw [hcell] at e; cases e)
            (fun u w e => by cases e)
        · simpa using hΓ
      · cases hs
    · cases hs
  | fetchAdd x k n =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i l m hpath
      obtain ⟨_, _, _, hty⟩ := path_typed hΓ hpath
      split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        simp only [checkStmt, hty, Val.ty] at hc1
        cases hc1
        refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
        · rw [State.mem_setHeap, State.mem_setCode]
          exact hM.setHeap (fun u w e => by simp [State.mem] at e; rw [hcell] at e; cases e)
            (fun u w e => by cases e)
        · simpa using hΓ
      · cases hs
    · cases hs
  | lock g x k =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i f w0 m hpath
      obtain ⟨src, hsrc, hp', hty⟩ := path_typed hΓ hpath
      split at hs
      · rename_i w hcell
        obtain ⟨rfl, rfl⟩ := hs
        simp only [checkStmt, hty, Val.ty] at hc1
        split at hc1
        · cases hc1
          have hg := hΓ.none ‹_›
          have hf : (f, w0) ∈ src.mutexes := (Slot.path_sub hp').2.1 _ (by simp [Val.mutexes])
          have hw : w = w0 := by
            obtain ⟨u, hu⟩ := hM.occ t x src f w0 hsrc hf
            simp only [State.mem] at hu; rw [hcell] at hu; cases hu; rfl
          subst hw
          refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
          · rw [State.mem_setSlot, State.mem_setHeap, State.mem_setCode]
            exact hM.lock (u := t) (x := x) hsrc hf hcell hg
          · have := hΓ.upd g (some (.guard f w))
            simpa [Slot.ty] using this
        · cases hc1
      · cases hs
    · cases hs
  | unlock g =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i f w' hgd
      split at hs
      · rename_i k w hcell
        obtain ⟨rfl, rfl⟩ := hs
        have hty := hΓ g
        rw [hgd] at hty
        simp only [checkStmt, ← hty, Option.map_some, Slot.ty] at hc1
        cases hc1
        refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
        · rw [State.mem_setSlot, State.mem_setHeap, State.mem_setCode]
          exact hM.unlock (u := t) hgd hcell
        · have := hΓ.upd g none
          simpa using this
      · cases hs
    · cases hs
  | clone y x k =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i c w m hpath
      obtain ⟨src, hsrc, hp', hty⟩ := path_typed hΓ hpath
      obtain ⟨hA, hMu, hL⟩ := Slot.path_sub hp'
      split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        simp only [checkStmt, hty, Val.ty] at hc1
        split at hc1
        · cases hc1
          have hy := hΓ.none ‹_›
          refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
          · rw [State.mem_setSlot, State.mem_setHeap, State.mem_setCode]
            have hM1 := hM.setHeap (l := c) (c := .atom (n0 + 1))
              (fun u w e => by simp [State.mem] at e; rw [hcell] at e; cases e) (fun u w e => by cases e)
            refine hM1.add (t := t) (y := y) hy (fun _ _ e => by cases e) ?_ ?_ ?_
            · intro a ha
              exact ⟨Val.atoms_notWrite (m := .shared) (by simp) ha, x, src, hsrc, hA a ha⟩
            · intro q hq; exact ⟨x, src, hsrc, hMu q hq⟩
            · intro l hl; exact hM.below t x src hsrc l (hL l hl)
          · have := hΓ.upd y (some (.val (.arc c w)))
            simpa [Slot.ty, Val.ty] using this
        · cases hc1
      · cases hs
    · rename_i c w m hpath
      obtain ⟨src, hsrc, hp', hty⟩ := path_typed hΓ hpath
      obtain ⟨hA, hMu, hL⟩ := Slot.path_sub hp'
      split at hs
      · rename_i n0 hcell
        obtain ⟨rfl, rfl⟩ := hs
        simp only [checkStmt, hty, Val.ty] at hc1
        split at hc1
        · cases hc1
          have hy := hΓ.none ‹_›
          refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
          · rw [State.mem_setSlot, State.mem_setHeap, State.mem_setCode]
            have hM1 := hM.setHeap (l := c) (c := .plain (n0 + 1))
              (fun u w e => by simp [State.mem] at e; rw [hcell] at e; cases e) (fun u w e => by cases e)
            refine hM1.add (t := t) (y := y) hy (fun _ _ e => by cases e) ?_ ?_ ?_
            · intro a ha
              refine ⟨?_, x, src, hsrc, hA a ha⟩
              simp only [Slot.atoms, Val.atoms, List.mem_cons] at ha
              rcases ha with rfl | ha
              · simp
              · exact Val.atoms_notWrite (m := .shared) (by simp) ha
            · intro q hq; exact ⟨x, src, hsrc, hMu q hq⟩
            · intro l hl; exact hM.below t x src hsrc l (hL l hl)
          · have := hΓ.upd y (some (.val (.rc c w)))
            simpa [Slot.ty, Val.ty] using this
        · cases hc1
      · cases hs
    · cases hs
  | drop x =>
    simp only [step, hcode] at hs
    have hty := hΓ x
    have finish : ∀ v, (s.threads t).slots x = some (.val v) → ∀ s1 : State, s1.threads = s.threads →
        s1.count = s.count → s1.next = s.next → MemOk { s.mem with heap := s1.heap } →
        Inv p ((s1.setCode t rest).setSlot t x none) := by
      intro v hv s1 hth hcnt hnx hm1
      rw [hv] at hty
      simp only [checkStmt, ← hty, Option.map_some, Slot.ty] at hc1
      cases hc1
      refine hI.local ht (by simp) (fun t' h => by simp [h, hth]) (by simp [hcnt]) ?_ ?_ hc2
      · rw [State.mem_setSlot, State.mem_setCode]
        have : s1.mem = { s.mem with heap := s1.heap } := by
          simp only [State.mem, hth, hnx]
        rw [this]
        exact hm1.remove t x
      · have := hΓ.upd x none
        simpa [hth] using this
    cases hsx : (s.threads t).slots x with
    | none => rw [hsx] at hs; cases hs
    | some sl =>
      rw [hsx] at hs
      have hty' := hty
      rw [hsx] at hty'
      cases sl with
      | guard f w => simp only [checkStmt, ← hty', Option.map_some, Slot.ty] at hc1; cases hc1
      | handle _ => simp only [checkStmt, ← hty', Option.map_some, Slot.ty] at hc1; cases hc1
      | val v =>
        cases v with
        | arc c w =>
          simp only at hs
          split at hs
          · rename_i n0 hcell
            obtain ⟨rfl, rfl⟩ := hs
            have : (s.setCode t rest).setHeap c (.atom (n0 - 1)) =
                (s.setHeap c (.atom (n0 - 1))).setCode t rest := rfl
            rw [this]
            refine finish _ hsx _ rfl rfl rfl ?_
            exact hM.setHeap (fun u w e => by simp [State.mem] at e; rw [hcell] at e; cases e)
              (fun u w e => by cases e)
          · cases hs
        | rc c w =>
          simp only at hs
          split at hs
          · rename_i n0 hcell
            obtain ⟨rfl, rfl⟩ := hs
            have : (s.setCode t rest).setHeap c (.plain (n0 - 1)) =
                (s.setHeap c (.plain (n0 - 1))).setCode t rest := rfl
            rw [this]
            refine finish _ hsx _ rfl rfl rfl ?_
            exact hM.setHeap (fun u w e => by simp [State.mem] at e; rw [hcell] at e; cases e)
              (fun u w e => by cases e)
          · cases hs
        | int _ => simp only at hs; obtain ⟨rfl, rfl⟩ := hs; exact finish _ hsx s rfl rfl rfl hM
        | atomic _ => simp only at hs; obtain ⟨rfl, rfl⟩ := hs; exact finish _ hsx s rfl rfl rfl hM
        | cell _ => simp only at hs; obtain ⟨rfl, rfl⟩ := hs; exact finish _ hsx s rfl rfl rfl hM
        | mutex _ _ => simp only at hs; obtain ⟨rfl, rfl⟩ := hs; exact finish _ hsx s rfl rfl rfl hM
        | ref _ => simp only at hs; obtain ⟨rfl, rfl⟩ := hs; exact finish _ hsx s rfl rfl rfl hM
  | deref y x k =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i w m hpath
      obtain ⟨rfl, rfl⟩ := hs
      obtain ⟨src, hsrc, hp', hty⟩ := path_typed hΓ hpath
      obtain ⟨hA, hMu, hL⟩ := Slot.path_sub hp'
      simp only [checkStmt, hty] at hc1
      split at hc1
      · rename_i u _ he
        cases he
        split at hc1
        · cases hc1
          have hy := hΓ.none ‹_›
          refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
          · rw [State.mem_setSlot, State.mem_setCode]
            refine hM.add (t := t) (y := y) hy (fun _ _ e => by cases e) ?_ ?_ ?_
            · intro a ha
              exact ⟨Val.atoms_notWrite (m := .shared) (by simp) ha, x, src, hsrc, hA a ha⟩
            · intro q hq; exact ⟨x, src, hsrc, hMu q hq⟩
            · intro l hl; exact hM.below t x src hsrc l (hL l hl)
          · have := hΓ.upd y (some (.val (.ref w)))
            simpa [Slot.ty, Val.ty] using this
        · cases hc1
      · cases hc1
    · cases hs
  | spawn h fi caps =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i fn hfn
      obtain ⟨hs', rfl⟩ := Prod.mk.inj (Option.some.inj hs)
      simp only [checkStmt, hfn] at hc1
      split at hc1
      · rename_i hcond
        obtain ⟨hh, hmap, hsend, hnd, hnh⟩ := hcond
        cases hc1
        have hh' := hΓ.none hh
        have hct : s.count ≠ t := by omega
        have hmemEq : s'.mem = (s.mem.move t s.count caps).set t h (some (.handle s.count)) := by
          rw [← hs']
          simp only [State.mem, Mem.move, Mem.set, upd, Mem.mk.injEq, and_true]
          funext t' x'
          by_cases e1 : t' = s.count
          · subst e1; simp [hct]
          · by_cases e2 : t' = t
            · subst e2
              by_cases e3 : x' = h
              · subst e3; simp [e1, upd]
              · simp [e1, e3, upd]
            · simp [e1, e2]
        subst hs'
        let slots := (s.threads t).slots
        -- What a capture moves is `Send`.
        have hcap : ∀ y ∈ caps, ∀ sl, (s.threads t).slots y = some sl → sl.Sendable := by
          intro y hy sl hsl
          have hmem : Γ y ∈ fn.params.map some := hmap ▸ List.mem_map_of_mem hy
          obtain ⟨P, hP, hPe⟩ := List.mem_map.mp hmem
          have := hΓ y; rw [hsl] at this
          rw [← this] at hPe; cases hPe
          exact Slot.sendable_of (List.all_eq_true.mp hsend _ hP)
        have hidx : ∀ i : Nat, (caps[i]?).map Γ = (fn.params[i]?).map some := by
          intro i
          have := congrArg (fun l : List (Option STy) => l[i]?) hmap
          simpa using this
        refine ⟨fun t' => ?_, fun t' ht' => ?_, ?_⟩
        · simp only [upd]
          split
          · -- The child.
            refine ⟨fn.ctx, fun i => ?_, ?_⟩
            · have hi := hidx i
              simp only [Fn.ctx]
              cases e : caps[i]? with
              | none =>
                rw [e] at hi
                cases e' : fn.params[i]? with
                | none => simp
                | some _ => rw [e'] at hi; cases hi
              | some y =>
                rw [e] at hi
                cases e' : fn.params[i]? with
                | none => rw [e'] at hi; cases hi
                | some P =>
                  rw [e'] at hi
                  simp only [Option.map_some, Option.some.injEq] at hi
                  simp only [Option.bind_some, hΓ y, hi]
            · simp only [Program.wellTyped, Bool.and_eq_true, List.all_eq_true] at hp
              exact hp.2 fn (List.mem_of_getElem? hfn)
          · split
            · -- The parent.
              refine ⟨_, fun y => ?_, hc2⟩
              simp only [upd]
              split
              · rfl
              · split
                · rfl
                · exact hΓ y
            · exact hI.threads t'
        · have ht'' : s.count + 1 ≤ t' := ht'
          simp only [upd]
          rw [ite_eq_right (by omega), ite_eq_right (by omega)]
          exact hI.empty t' (by omega)
        · have hmv := hM.move (t := t) (c := s.count) (caps := caps) hct hnd hcap
          have hy : (s.mem.move t s.count caps).sl t h = none := by
            simp only [Mem.move, ite_eq_right (Ne.symm hct), hnh, State.mem]
            exact hh'
          have hadd := hmv.add (t := t) (y := h) (new := .handle s.count) hy (fun _ _ e => by cases e)
            (fun a ha => by simp [Slot.atoms] at ha) (fun q hq => by simp [Slot.mutexes] at hq)
            (fun l hl => by simp [Slot.locs] at hl)
          rw [hmemEq]; exact hadd
      · cases hc1
    · cases hs
  | join h =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i c hh
      split at hs
      · obtain ⟨rfl, rfl⟩ := hs
        have hty := hΓ h
        rw [hh] at hty
        simp only [checkStmt, ← hty, Option.map_some, Slot.ty] at hc1
        cases hc1
        refine hI.local ht (by simp) (fun t' h => by simp [h]) rfl ?_ ?_ hc2
        · rw [State.mem_setSlot, State.mem_setCode]
          exact hM.remove t h
        · have := hΓ.upd h none
          simpa using this
      · cases hs
    · cases hs

/-- A plain access thread `t`'s next step makes is one a variable of `t` holds a permission for, and a
write one it may write. -/
theorem Inv.access {p : Program} {s s' : State} {t : Nat} {a : Access} (hI : Inv p s)
    (hs : step p s t = some (s', some a)) :
    ∃ x pm, Holds s.mem t (.slot t x) (a.loc, pm) ∧ (a.write = true → pm ≠ .read) := by
  cases hcode : (s.threads t).code with
  | nil => simp [step, hcode] at hs
  | cons c rest =>
  obtain ⟨Γ, hΓ, hck⟩ := hI.threads t
  rw [hcode] at hck
  simp only [checkBlock] at hck
  obtain ⟨Γ', hc1, -⟩ : ∃ Γ', checkStmt p Γ c = some Γ' ∧ (checkBlock p Γ' rest).isSome = true := by
    cases e : checkStmt p Γ c with
    | none => rw [e] at hck; cases hck
    | some Γ' => rw [e] at hck; exact ⟨Γ', rfl, hck⟩
  cases c with
  | read x k =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i l m hpath
      obtain ⟨rfl, rfl⟩ := hs
      obtain ⟨src, hsrc, hp', _⟩ := path_typed hΓ hpath
      exact ⟨x, m.perm, ⟨rfl, src, hsrc, (Slot.path_sub hp').1 _ (by simp [Val.atoms])⟩, fun h => by cases h⟩
    · cases hs
  | write x k n =>
    simp only [step, hcode] at hs
    split at hs
    · rename_i l m hpath
      split at hs
      · obtain ⟨rfl, rfl⟩ := hs
        obtain ⟨src, hsrc, hp', hty⟩ := path_typed hΓ hpath
        refine ⟨x, m.perm, ⟨rfl, src, hsrc, (Slot.path_sub hp').1 _ (by simp [Val.atoms])⟩, fun _ => ?_⟩
        simp only [checkStmt, hty, Val.ty] at hc1
        cases m <;> simp_all [Mode.perm]
      · cases hs
    · cases hs
  | clone y x k =>
    simp only [step, hcode] at hs
    split at hs
    · split at hs <;> cases hs
    · rename_i c w m hpath
      split at hs
      · obtain ⟨rfl, rfl⟩ := hs
        obtain ⟨src, hsrc, hp', _⟩ := path_typed hΓ hpath
        exact ⟨x, .localWrite, ⟨rfl, src, hsrc, (Slot.path_sub hp').1 _ (by simp [Val.atoms])⟩, fun _ h => by cases h⟩
      · cases hs
    · cases hs
  | drop x =>
    simp only [step, hcode] at hs
    split at hs
    · split at hs <;> cases hs
    · rename_i c w hv
      split at hs
      · obtain ⟨rfl, rfl⟩ := hs
        exact ⟨x, .localWrite, ⟨rfl, _, hv, by simp [Slot.atoms, Val.atoms]⟩, fun _ h => by cases h⟩
      · cases hs
    · cases hs
    · cases hs
  | new => simp only [step, hcode] at hs; simp at hs
  | fetchAdd x k n =>
    simp only [step, hcode] at hs
    split at hs
    · split at hs
      · simp at hs
      · cases hs
    · cases hs
  | lock g x k =>
    simp only [step, hcode] at hs
    split at hs
    · split at hs
      · simp at hs
      · cases hs
    · cases hs
  | unlock g =>
    simp only [step, hcode] at hs
    split at hs
    · split at hs
      · simp at hs
      · cases hs
    · cases hs
  | deref y x k =>
    simp only [step, hcode] at hs
    split at hs
    · simp at hs
    · cases hs
  | spawn h fi caps =>
    simp only [step, hcode] at hs
    split at hs
    · simp at hs
    · cases hs
  | join h =>
    simp only [step, hcode] at hs
    split at hs
    · split at hs
      · simp at hs
      · cases hs
    · cases hs

theorem Inv.noRace {p : Program} {s : State} (hI : Inv p s) : ¬ Race p s := by
  rintro ⟨i, j, a, b, s₁, s₂, hij, hi, hj, hl, hw⟩
  obtain ⟨x, pa, Ha, hwa⟩ := hI.access hi
  obtain ⟨y, pb, Hb, hwb⟩ := hI.access hj
  obtain ⟨hp, hW, hL⟩ := hI.mem.compat _ _ _ _ _ _ Ha Hb hl
  simp only at hp hW hL
  have hpa : pa ≠ .read := by
    rcases hw with hw | hw
    · exact hwa hw
    · rw [hp]; exact hwb hw
  cases pa with
  | write =>
    have := hW rfl
    simp only [HId.slot.injEq] at this
    exact hij this.1
  | localWrite => exact hij (hL rfl)
  | read => exact hpa rfl

theorem Inv.initial {p : Program} (hp : p.wellTyped = true) : Inv p (State.initial p) := by
  simp only [Program.wellTyped, Bool.and_eq_true] at hp
  refine ⟨fun t => ?_, fun t ht => ?_, ?_⟩
  · simp only [State.initial, upd]
    split
    · exact ⟨fun _ => none, fun _ => rfl, hp.1⟩
    · exact ⟨fun _ => none, fun _ => rfl, rfl⟩
  · simp only [State.initial] at ht
    simp only [State.initial, upd, ite_eq_right (show t ≠ 0 by omega)]
  · have hnone : ∀ t x, (State.initial p).mem.sl t x = none := by
      intro t x; simp only [State.mem, State.initial, upd]; split <;> rfl
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
    · intro t x sl h; simp [hnone] at h
    · intro t x sl f w h; simp [hnone] at h
    · intro t x f w h; simp [hnone] at h
    · intro t x t' x' f w w' h; simp [hnone] at h
    · intro u g f w t x sl l h; simp [hnone] at h
    · intro t h a t' h' a' H
      cases h with
      | slot t0 x => obtain ⟨_, sl, hs, _⟩ := H; simp [hnone] at hs
      | mtx f => obtain ⟨x, sl, _, hs, _⟩ := H; simp [hnone] at hs

theorem Reach.inv {p : Program} {s : State} (hp : p.wellTyped = true) (h : Reach p s) : Inv p s := by
  induction h with
  | init => exact Inv.initial hp
  | step _ hs ih => exact ih.preserve hp hs

/-- **Data-race freedom.** A well-typed program never reaches a state where two threads each have
an enabled step that makes a plain access to the same location, one of them a write. -/
theorem raceFree (p : Program) (hp : p.wellTyped = true) {s : State} (hs : Reach p s) : ¬ Race p s :=
  (hs.inv hp).noRace

end TbcConc.Typed
