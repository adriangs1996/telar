import TbcHeap.Memory

/-!
# Writes, locals and what a call keeps

What the proofs about the lowered `ds` need of memory beyond `TbcHeap/Memory.lean`, proven from the
definitions there:

- `CanWrite`: a tag that may write a block, as a `&mut` not yet written through or one that was;
  a store or a pseudo-destructor through it is defined, and a read or write through it keeps it.
- `Own`: a block reached only through its root, which is active, as a local is. A load through the
  root changes nothing of the memory, and a store keeps it so.
- `Keeps N m m' p n`: below block `N`, `m'` is `m` but for the `n` bytes at `p`, up to permissions:
  every other byte reads as before, a pointer apart from `p`'s block that could read still can, every
  root and every local is kept, and every block is of the kind it was, the heap's or a frame's. Loads, stores into the object and the steps of a frame on its
  own locals keep it, and it composes, so a call's postcondition states it of its whole run.
-/

namespace TbcHeap

open TbcCore (Perm AccessKind Res Tag update)

/-! ## Writing through a tag -/

/-- Tag `t` may write the block: it and the root are reserved or active. -/
def Blk.CanWrite (a : Blk) (t : Tag) : Prop :=
  (a.perms t = some .reserved ∨ a.perms t = some .active) ∧ (a.perms 0 = some .reserved ∨ a.perms 0 = some .active)

/-- `p` is a pointer into a live block whose tag may write it. -/
def Mem.CanWrite (m : Mem) (p : Value) : Prop :=
  ∃ b off t, p = .ptr b off t ∧ (m.blocks b).alive = true ∧ (m.blocks b).CanWrite t

theorem Blk.CanWrite.canRead {a : Blk} {t : Tag} (h : a.CanWrite t) : a.CanRead t := by
  obtain ⟨ht, h0⟩ := h
  rcases ht with ht | ht <;> rcases h0 with h0 | h0 <;> exact ⟨_, _, ht, h0, by decide, by decide⟩

theorem Mem.CanWrite.canRead {m : Mem} {p : Value} (h : m.CanWrite p) : m.CanRead p := by
  obtain ⟨b, off, t, rfl, al, hw⟩ := h
  exact ⟨b, off, t, rfl, al, hw.canRead⟩

/-- Whether a pointer may write does not depend on its offset. -/
theorem Mem.CanWrite.move {m : Mem} {b off : Nat} {t : Tag} (h : m.CanWrite (.ptr b off t)) (off' : Nat) :
    m.CanWrite (.ptr b off' t) := by
  obtain ⟨_, _, _, e, al, c⟩ := h
  cases e
  exact ⟨b, off', t, rfl, al, c⟩

theorem Mem.CanWrite.alive {m : Mem} {b off : Nat} {t : Tag} (h : m.CanWrite (.ptr b off t)) :
    (m.blocks b).alive = true := by
  obtain ⟨_, _, _, e, al, -⟩ := h
  cases e
  exact al

theorem canWrite_of_block_eq {m m' : Mem} {b off : Nat} {t : Tag} (e : m'.blocks b = m.blocks b)
    (h : m.CanWrite (.ptr b off t)) : m'.CanWrite (.ptr b off t) := by
  obtain ⟨_, _, _, he, al, c⟩ := h
  cases he
  exact ⟨b, off, t, rfl, e ▸ al, e ▸ c⟩

/-- A write through a tag that may write is defined, and leaves the tag and the root active. -/
theorem Blk.access_write {a : Blk} {t : Tag} (alive : a.alive = true) (h : a.CanWrite t) :
    ∃ a', a.access t .write = some a' ∧ a.Same a' ∧ a'.CanWrite t := by
  obtain ⟨ht, h0⟩ := h
  have hc : ∀ p : Perm, (p = .reserved ∨ p = .active) → p.child .write = some .active := by
    intro p hp; rcases hp with rfl | rfl <;> rfl
  obtain ⟨pt, hpt, ept⟩ : ∃ pt, a.perms t = some pt ∧ (pt = .reserved ∨ pt = .active) := by
    rcases ht with h | h <;> exact ⟨_, h, by simp⟩
  obtain ⟨p0, hp0, ep0⟩ : ∃ p0, a.perms 0 = some p0 ∧ (p0 = .reserved ∨ p0 = .active) := by
    rcases h0 with h | h <;> exact ⟨_, h, by simp⟩
  let perms : Tag → Option Perm := fun u =>
    if u = t then some Perm.active else if u = 0 then some Perm.active else (a.perms u).map (Perm.foreign .write)
  have e : a.access t .write = some { a with perms } := by
    simp only [Blk.access, alive, ite_true, hpt, hp0, hc pt ept, hc p0 ep0]
    rfl
  refine ⟨_, e, Blk.access_same e, ?_, ?_⟩
  · simp [perms]
  · by_cases z : (0 : Nat) = t <;> simp [perms, z]

/-- A read through a tag that may write keeps it able to. -/
theorem Blk.access_read_canWrite {a a' : Blk} {t : Tag} (h : a.access t .read = some a') (hw : a.CanWrite t) :
    a'.CanWrite t := by
  have e := Blk.access_read_perms h
  obtain ⟨ht, h0⟩ := hw
  refine ⟨?_, ?_⟩
  · rw [e t]; simpa using ht
  · rw [e 0]; simpa using h0

/-- An access keeps an active root active. -/
theorem Blk.access_root {a a' : Blk} {t : Tag} {k : AccessKind} (h : a.access t k = some a')
    (root : a.perms 0 = some .active) : a'.perms 0 = some .active := by
  unfold Blk.access at h
  split at h
  · split at h
    · rename_i p p0 hp hp0
      rw [root] at hp0
      cases hp0
      split at h
      · rename_i p' p0' c c0
        have : p0' = .active := by cases k <;> simp [Perm.child] at c0 <;> exact c0.symm
        subst this
        cases h
        by_cases z : (0 : Nat) = t
        · subst z
          rw [root] at hp
          cases hp
          have : p' = .active := by cases k <;> simp [Perm.child] at c <;> exact c.symm
          subst this
          simp
        · simp [z]
      · cases h
    · cases h
  · cases h

/-! ## Blocks reached only through their root -/

/-- The permissions of a block reached only through its root, which is active. -/
def rootOnly : Tag → Option Perm := fun t => if t = 0 then some .active else none

/-- Block `b` is alive and reached only through its root, which is active: a local's. -/
def Mem.Own (m : Mem) (b : Nat) : Prop := (m.blocks b).alive = true ∧ (m.blocks b).perms = rootOnly

/-- An access to such a block changes nothing. -/
theorem Blk.access_rootOnly {a a' : Blk} {t : Tag} {k : AccessKind} (hp : a.perms = rootOnly)
    (h : a.access t k = some a') : a' = a := by
  unfold Blk.access at h
  split at h
  · split at h
    · rename_i p p0 ht h0
      have e0 : p0 = .active := by rw [hp] at h0; simp [rootOnly] at h0; exact h0.symm
      subst e0
      by_cases z : t = 0
      · subst z
        rw [h0] at ht
        cases ht
        split at h
        · rename_i p' p0' c c0
          have : p0' = .active := by cases k <;> simp [Perm.child] at c0 <;> exact c0.symm
          subst this
          rw [c] at c0
          cases c0
          cases h
          obtain ⟨alive, kind, size, cells, perms⟩ := a
          simp only at hp ⊢
          subst hp
          congr
          funext u
          by_cases e : u = 0 <;> simp [e, rootOnly]
        · cases h
      · rw [hp] at ht; simp [rootOnly, z] at ht
    · cases h
  · cases h

theorem Mem.set_self (m : Mem) (b : Nat) : m.set b (m.blocks b) = m := by
  obtain ⟨blocks, next⟩ := m
  simp only [Mem.set, Mem.mk.injEq, and_true]
  funext b'
  by_cases e : b' = b <;> simp [update, e]

theorem Mem.Own.root {m : Mem} {b : Nat} (h : m.Own b) : m.Root b (m.blocks b).size :=
  ⟨h.1, rfl, by rw [h.2]; rfl⟩

theorem Mem.Own.of_block_eq {m m' : Mem} {b : Nat} (e : m'.blocks b = m.blocks b) (h : m.Own b) : m'.Own b := by
  unfold Mem.Own; rw [e]; exact h

/-- What reads is in a live block, in bounds. -/
theorem Mem.read_bounds {m : Mem} {b off : Nat} {t : Tag} {ty : MemTy} {v : Value}
    (h : m.read (.ptr b off t) ty = some v) : (m.blocks b).alive = true ∧ off + ty.width ≤ (m.blocks b).size := by
  simp only [Mem.read] at h
  split at h
  · assumption
  · cases h

/-- Reads do not depend on the tag. -/
theorem Mem.read_tag (m : Mem) (b off : Nat) (t t' : Tag) (ty : MemTy) :
    m.read (.ptr b off t) ty = m.read (.ptr b off t') ty := rfl

/-- A load of a local, through its root, reads what `read` says and changes nothing. -/
theorem load_own {m : Mem} {b off : Nat} {ty : MemTy} {v : Value} (own : m.Own b)
    (h : m.read (.ptr b off 0) ty = some v) : m.load (.ptr b off 0) ty = .ok (m, v) := by
  obtain ⟨a', ha⟩ := Blk.access_read own.1 (own.root.canRead off |> fun ⟨_, _, _, e, _, c⟩ => by cases e; exact c)
  have e := Blk.access_rootOnly own.2 ha
  subst e
  simp only [Mem.read] at h
  split at h
  · rename_i hr
    simp only [Mem.load, Mem.range, ite_eq_left hr, Res.ok_bind, ha, Res.ofOption, h, Res.pure_eq,
      Mem.set_self]
  · cases h

@[simp] theorem Blk.put_perms (a : Blk) (off : Nat) (ty : MemTy) (v : Value) : (a.put off ty v).perms = a.perms := rfl
@[simp] theorem Blk.erase_perms (a : Blk) (off w : Nat) : (a.erase off w).perms = a.perms := rfl

/-- A store to a local, through its root, in bounds, of a value of its type, is defined and keeps the
local reached only through its root. -/
theorem store_own {m : Mem} {b off : Nat} {ty : MemTy} {v : Value} (own : m.Own b)
    (fits : off + ty.width ≤ (m.blocks b).size) (adm : ty.admits v = true) :
    ∃ m', m.store (.ptr b off 0) ty v = .ok m' ∧ m'.Own b ∧ m'.read (.ptr b off 0) ty = some v ∧
      (m'.blocks b).size = (m.blocks b).size ∧ m'.next = m.next ∧ ∀ b', b' ≠ b → m'.blocks b' = m.blocks b' := by
  obtain ⟨a', ha, -, -⟩ := Blk.access_root_write own.1 (by rw [own.2]; rfl)
  have e := Blk.access_rootOnly own.2 ha
  subst e
  have hs : m.store (.ptr b off 0) ty v = .ok (m.set b ((m.blocks b).put off ty v)) := by
    simp only [Mem.store, adm, ite_true, Mem.range, own.1, fits, and_self, ite_true, Res.ok_bind, ha,
      Res.ofOption]
    rfl
  refine ⟨_, hs, ⟨?_, ?_⟩, read_store_same hs, by simp, rfl, fun b' ne => Mem.set_other _ _ ne⟩
  · simp [own.1]
  · simp [own.2]

/-- A fresh block is alive and reached only through its root. -/
theorem Mem.own_alloc_fresh (m : Mem) (kind : BlockKind) (n : Nat) : (m.alloc (Blk.fresh kind n)).Own m.next := by
  refine ⟨by simp [Mem.alloc_same, Blk.fresh], ?_⟩
  rw [Mem.alloc_same]
  rfl

/-! ## Stores and pseudo-destructors through a tag that may write -/

theorem Mem.range_ok {m : Mem} {q : Value} {w b off : Nat} {t : Tag} (h : m.range q w = .ok (b, off, t)) :
    q = .ptr b off t ∧ (m.blocks b).alive = true ∧ off + w ≤ (m.blocks b).size := by
  cases q with
  | ptr b' off' t' =>
    simp only [Mem.range] at h
    split at h
    · rename_i hr
      cases h
      exact ⟨rfl, hr.1, hr.2⟩
    · cases h
  | _ => simp [Mem.range] at h

theorem Blk.get_erase_disjoint (a : Blk) {off off' w : Nat} {ty' : MemTy}
    (disj : off' + ty'.width ≤ off ∨ off + w ≤ off') : (a.erase off w).get off' ty' = a.get off' ty' := by
  simp only [Blk.erase, Blk.get]
  cases hc : a.cells off' with
  | none => rfl
  | some c =>
    obtain ⟨ty'', v⟩ := c
    simp only
    by_cases e : ty'' = ty'
    · subst e
      have : ¬ overlaps off' ty'' off w := by unfold overlaps; omega
      rw [ite_eq_right this]
    · by_cases o : overlaps off' ty'' off w
      · rw [ite_eq_left o]; simp [e]
      · rw [ite_eq_right o]

/-- A store through a tag that may write, in bounds, of a value of its type, is defined: it writes the
value, keeps the tag able to write, and changes no other block. -/
theorem store_canWrite {m : Mem} {b off : Nat} {t : Tag} {ty : MemTy} {v : Value} (h : m.CanWrite (.ptr b off t))
    (fits : off + ty.width ≤ (m.blocks b).size) (adm : ty.admits v = true) :
    ∃ m', m.store (.ptr b off t) ty v = .ok m' ∧ m'.CanWrite (.ptr b off t) ∧
      m'.read (.ptr b off t) ty = some v ∧ (m'.blocks b).size = (m.blocks b).size ∧ m'.next = m.next ∧
      ∀ b', b' ≠ b → m'.blocks b' = m.blocks b' := by
  obtain ⟨_, _, _, e, al, hw⟩ := h
  cases e
  obtain ⟨a', ha, same, hw'⟩ := Blk.access_write al hw
  have hs : m.store (.ptr b off t) ty v = .ok (m.set b (a'.put off ty v)) := by
    simp only [Mem.store, adm, ite_true, Mem.range, al, fits, and_self, ite_true, Res.ok_bind, ha,
      Res.ofOption]
    rfl
  refine ⟨_, hs, ⟨b, off, t, rfl, ?_, ?_⟩, read_store_same hs, ?_, rfl, fun b' ne => Mem.set_other _ _ ne⟩
  · simp [← same.1, al]
  · simpa [Blk.CanWrite] using hw'
  · simp [← same.2.1]

/-- A pseudo-destructor through a tag that may write, of an object that reads, is defined: the object
reads nothing after it, the other bytes of its block read as before, and the tag may still write. -/
theorem kill_canWrite {m : Mem} {b off : Nat} {t : Tag} {ty : MemTy} {v : Value} (h : m.CanWrite (.ptr b off t))
    (r : m.read (.ptr b off t) ty = some v) :
    ∃ m', m.kill (.ptr b off t) ty = .ok m' ∧ m'.CanWrite (.ptr b off t) ∧ m'.read (.ptr b off t) ty = none ∧
      (∀ off' t' ty', off' + ty'.width ≤ off ∨ off + ty.width ≤ off' →
        m'.read (.ptr b off' t') ty' = m.read (.ptr b off' t') ty') ∧
      (m'.blocks b).size = (m.blocks b).size ∧ m'.next = m.next ∧ ∀ b', b' ≠ b → m'.blocks b' = m.blocks b' := by
  obtain ⟨_, _, _, e, al, hw⟩ := h
  cases e
  obtain ⟨a', ha, same, hw'⟩ := Blk.access_write al hw
  simp only [Mem.read] at r
  split at r
  · rename_i hr
    have hk : m.kill (.ptr b off t) ty = .ok (m.set b (a'.erase off ty.width)) := by
      simp only [Mem.kill, Mem.range, ite_eq_left hr, Res.ok_bind, r, Res.ofOption, ha]
      rfl
    refine ⟨_, hk, ⟨b, off, t, rfl, ?_, ?_⟩, read_kill hk, ?_, ?_, rfl, fun b' ne => Mem.set_other _ _ ne⟩
    · simp [← same.1, al]
    · simpa [Blk.CanWrite] using hw'
    · intro off' t' ty' disj
      have hg : (a'.erase off ty.width).get off' ty' = (m.blocks b).get off' ty' := by
        rw [Blk.get_erase_disjoint a' disj]; simp [Blk.get, same.2.2]
      simp only [Mem.read, Mem.set_same, Blk.erase_alive, Blk.erase_size, hg, ← same.1, ← same.2.1]
    · simp [← same.2.1]
  · cases r

/-- A load through a tag that may write reads what `read` says, and keeps the tag able to write. -/
theorem load_canWrite {m : Mem} {b off off' : Nat} {t : Tag} {ty : MemTy} {v : Value} (h : m.CanWrite (.ptr b off t))
    (r : m.read (.ptr b off' t) ty = some v) :
    ∃ m', m.load (.ptr b off' t) ty = .ok (m', v) ∧ m'.CanWrite (.ptr b off t) ∧ m'.read = m.read ∧ m'.next = m.next ∧
      ∀ b', b' ≠ b → m'.blocks b' = m.blocks b' := by
  obtain ⟨m', hl, hr, hn, -, ho⟩ := load_of_read r ((h.move off').canRead)
  refine ⟨m', hl, ?_, hr, hn, fun b' ne => ho b off' t rfl b' ne⟩
  -- The load is a read access through `t`, which keeps it able to write.
  obtain ⟨_, _, _, e, al, hw⟩ := h
  cases e
  unfold Mem.load at hl
  obtain ⟨⟨b1, off1, t1⟩, hrange, hl⟩ := bind_ok hl
  obtain ⟨a', ha, hl⟩ := bind_ok hl
  obtain ⟨w, -, hl⟩ := bind_ok hl
  cases (Prod.mk.inj (pure_ok hl)).1
  obtain ⟨e, -, -⟩ := Mem.range_ok hrange
  cases e
  have ha := ofOption_ok ha
  refine ⟨b, off, t, rfl, ?_, ?_⟩
  · simp [← (Blk.access_same ha).1, al]
  · simpa using Blk.access_read_canWrite ha hw

/-! ## What a call keeps -/

/-- The block, offset and size `[off, off + n)` of the object at `p` do not overlap the cell of `ty`
at `off'` of block `b`. -/
def Outside (p : Value) (n b off : Nat) (ty : MemTy) : Prop :=
  ∀ pb poff pt, p = .ptr pb poff pt → b ≠ pb ∨ off + ty.width ≤ poff ∨ poff + n ≤ off

/-- Block `b` is not `p`'s. -/
def Apart (p : Value) (b : Nat) : Prop := ∀ pb poff pt, p = .ptr pb poff pt → b ≠ pb

/-- Below block `N`, `m'` is `m` but for the `n` bytes at `p`, up to permissions: no block comes
alive again. -/
structure Keeps (N : Nat) (m m' : Mem) (p : Value) (n : Nat) : Prop where
  read : ∀ b off t ty, b < N → Outside p n b off ty → m'.read (.ptr b off t) ty = m.read (.ptr b off t) ty
  can : ∀ b off t, b < N → Apart p b → m.CanRead (.ptr b off t) → m'.CanRead (.ptr b off t)
  root : ∀ b k, b < N → m.Root b k → m'.Root b k
  own : ∀ b, b < N → m.Own b → m'.Own b
  dead : ∀ b, b < N → (m.blocks b).alive = false → (m'.blocks b).alive = false
  kind : ∀ b, b < N → (m'.blocks b).kind = (m.blocks b).kind

/-- An access changes a block's permissions only. -/
theorem Blk.access_kind {a a' : Blk} {t : Tag} {k : AccessKind} (h : a.access t k = some a') : a'.kind = a.kind := by
  unfold Blk.access at h
  split at h
  · split at h
    · split at h
      · cases h; rfl
      · cases h
    · cases h
  · cases h

namespace Keeps

variable {N : Nat} {m m' m'' : Mem} {p : Value} {n : Nat}

theorem refl (N : Nat) (m : Mem) (p : Value) (n : Nat) : Keeps N m m p n :=
  ⟨fun _ _ _ _ _ _ => rfl, fun _ _ _ _ _ h => h, fun _ _ _ h => h, fun _ _ h => h, fun _ _ h => h, fun _ _ => rfl⟩

theorem trans (h : Keeps N m m' p n) (h' : Keeps N m' m'' p n) : Keeps N m m'' p n :=
  ⟨fun b off t ty lt o => by rw [h'.read b off t ty lt o, h.read b off t ty lt o],
   fun b off t lt a c => h'.can b off t lt a (h.can b off t lt a c),
   fun b k lt r => h'.root b k lt (h.root b k lt r),
   fun b lt o => h'.own b lt (h.own b lt o),
   fun b lt d => h'.dead b lt (h.dead b lt d),
   fun b lt => by rw [h'.kind b lt, h.kind b lt]⟩

theorem mono {N' : Nat} (h : Keeps N m m' p n) (le : N' ≤ N) : Keeps N' m m' p n :=
  ⟨fun b off t ty lt o => h.read b off t ty (by omega) o, fun b off t lt a c => h.can b off t (by omega) a c,
   fun b k lt r => h.root b k (by omega) r, fun b lt o => h.own b (by omega) o,
   fun b lt d => h.dead b (by omega) d, fun b lt => h.kind b (by omega)⟩

/-- The object grows: what is outside the larger one is outside the smaller. -/
theorem widen {n' : Nat} (h : Keeps N m m' p n) (le : n ≤ n') : Keeps N m m' p n' :=
  ⟨fun b off t ty lt o => h.read b off t ty lt fun pb poff pt e => by
     rcases o pb poff pt e with o | o | o
     · exact Or.inl o
     · exact Or.inr (Or.inl o)
     · exact Or.inr (Or.inr (by omega)),
   h.can, h.root, h.own, h.dead, h.kind⟩

/-- Memories whose blocks below `N` are equal. -/
theorem of_blocks (e : ∀ b, b < N → m'.blocks b = m.blocks b) : Keeps N m m' p n :=
  ⟨fun b off t ty lt _ => read_of_block_eq (e b lt) off t ty,
   fun b _ _ lt _ c => canRead_of_block_eq (e b lt) c,
   fun b _ lt r => Mem.Root.of_block_eq (e b lt) r,
   fun b lt o => Mem.Own.of_block_eq (e b lt) o,
   fun b lt d => by rw [e b lt]; exact d,
   fun b lt => by rw [e b lt]⟩

/-- A load changes only permissions, which keep every root, local and pointer that could read. -/
theorem of_load {q : Value} {ty : MemTy} {v : Value} (h : m.load q ty = .ok (m', v)) : Keeps N m m' p n := by
  unfold Mem.load at h
  obtain ⟨⟨b1, off1, t1⟩, -, h⟩ := bind_ok h
  obtain ⟨a', ha, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  have ha := ofOption_ok ha
  have same := Blk.access_same ha
  refine ⟨fun b off t ty _ _ => by rw [read_set_same same], ?_, ?_, ?_, ?_, ?_⟩
  · intro b off t _ _ c
    obtain ⟨_, _, _, e, al, hc⟩ := c
    cases e
    refine ⟨b, off, t, rfl, ?_⟩
    by_cases e : b = b1
    · subst e; simp only [Mem.set_same]; exact ⟨same.1 ▸ al, Blk.access_read_keeps ha hc⟩
    · simp only [Mem.set_other _ _ e]; exact ⟨al, hc⟩
  · intro b k _ r
    by_cases e : b = b1
    · subst e
      exact ⟨by simp [← same.1, r.1], by simp [← same.2.1, r.2.1], by simpa using Blk.access_root ha r.2.2⟩
    · exact Mem.Root.of_block_eq (Mem.set_other _ _ e) r
  · intro b _ o
    by_cases e : b = b1
    · subst e
      have := Blk.access_rootOnly o.2 ha
      subst this
      simpa [Mem.Own] using o
    · exact Mem.Own.of_block_eq (Mem.set_other _ _ e) o
  · intro b _ d
    by_cases e : b = b1
    · subst e; simp [← same.1, d]
    · rw [Mem.set_other _ _ e]; exact d
  · intro b _
    by_cases e : b = b1
    · subst e; simp [Blk.access_kind ha]
    · rw [Mem.set_other _ _ e]

/-- A store or a pseudo-destructor of the cell of `w` bytes at `off` of block `b`, inside the object at
`p`, through an access that keeps the root, changes only that cell and permissions. -/
theorem of_cell {b off w : Nat} {a a' : Blk} (inside : ∀ pb poff pt, p = .ptr pb poff pt → pb = b ∧ poff ≤ off ∧ off + w ≤ poff + n)
    (pb poff pt) (hp : p = .ptr pb poff pt) {t : Tag} {k : AccessKind}
    (ha : (m.blocks b).access t k = some a)
    (cells : ∀ off' ty', off' + ty'.width ≤ off ∨ off + w ≤ off' → a'.get off' ty' = (m.blocks b).get off' ty')
    (alive : a'.alive = a.alive) (size : a'.size = a.size) (perms : a'.perms = a.perms) (kind : a'.kind = a.kind)
    (e : m' = m.set b a') : Keeps N m m' p n := by
  subst e
  obtain ⟨rfl, lo, hi⟩ := inside pb poff pt hp
  have same := Blk.access_same ha
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro b' off' t' ty _ o
    by_cases e : b' = pb
    · subst e
      have disj : off' + ty.width ≤ off ∨ off + w ≤ off' := by
        rcases o _ _ _ hp with o | o | o
        · exact absurd rfl o
        · exact Or.inl (by omega)
        · exact Or.inr (by omega)
      simp only [Mem.read, Mem.set_same, alive, size, cells off' ty disj, ← same.1, ← same.2.1]
    · exact read_set_other e _ _ _
  · intro b' off' t' _ ap c
    have ne : b' ≠ pb := ap _ _ _ hp
    exact canRead_of_block_eq (Mem.set_other _ _ ne) c
  · intro b' k' _ r
    by_cases e : b' = pb
    · subst e
      exact ⟨by simp [alive, ← same.1, r.1], by simp [size, ← same.2.1, r.2.1], by
        simpa [perms] using Blk.access_root ha r.2.2⟩
    · exact Mem.Root.of_block_eq (Mem.set_other _ _ e) r
  · intro b' _ o
    by_cases e : b' = pb
    · subst e
      have := Blk.access_rootOnly o.2 ha
      subst this
      exact ⟨by simp [alive, o.1], by simp [perms, o.2]⟩
    · exact Mem.Own.of_block_eq (Mem.set_other _ _ e) o
  · intro b' _ d
    by_cases e : b' = pb
    · subst e; simp [alive, ← same.1, d]
    · rw [Mem.set_other _ _ e]; exact d
  · intro b' _
    by_cases e : b' = pb
    · subst e; simp [kind, Blk.access_kind ha]
    · rw [Mem.set_other _ _ e]

/-- A store inside the object at `p` keeps the rest. -/
theorem of_store {q : Value} {ty : MemTy} {v : Value} (h : m.store q ty v = .ok m')
    (inside : ∀ pb poff pt qb qoff qt, p = .ptr pb poff pt → q = .ptr qb qoff qt →
      pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + n)
    (hp : ∃ pb poff pt, p = .ptr pb poff pt) : Keeps N m m' p n := by
  obtain ⟨pb, poff, pt, hp⟩ := hp
  unfold Mem.store at h
  split at h
  · obtain ⟨⟨b1, off1, t1⟩, hr, h⟩ := bind_ok h
    obtain ⟨a, ha, h⟩ := bind_ok h
    cases pure_ok h
    have ha := ofOption_ok ha
    obtain ⟨rfl, -, -⟩ := Mem.range_ok hr
    refine of_cell (b := b1) (off := off1) (w := ty.width) (a := a) (a' := a.put off1 ty v)
      (fun pb' poff' pt' hp' => inside pb' poff' pt' b1 off1 t1 hp' rfl) pb poff pt hp ha ?_ rfl rfl rfl rfl rfl
    intro off' ty' disj
    rw [Blk.get_put_disjoint a v disj]
    simp [Blk.get, (Blk.access_same ha).2.2]
  · cases h

/-- A pseudo-destructor inside the object at `p` keeps the rest. -/
theorem of_kill {q : Value} {ty : MemTy} (h : m.kill q ty = .ok m')
    (inside : ∀ pb poff pt qb qoff qt, p = .ptr pb poff pt → q = .ptr qb qoff qt →
      pb = qb ∧ poff ≤ qoff ∧ qoff + ty.width ≤ poff + n)
    (hp : ∃ pb poff pt, p = .ptr pb poff pt) : Keeps N m m' p n := by
  obtain ⟨pb, poff, pt, hp⟩ := hp
  unfold Mem.kill at h
  obtain ⟨⟨b1, off1, t1⟩, hr, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨a, ha, h⟩ := bind_ok h
  cases pure_ok h
  have ha := ofOption_ok ha
  obtain ⟨rfl, -, -⟩ := Mem.range_ok hr
  refine of_cell (b := b1) (off := off1) (w := ty.width) (a := a) (a' := a.erase off1 ty.width)
    (fun pb' poff' pt' hp' => inside pb' poff' pt' b1 off1 t1 hp' rfl) pb poff pt hp ha ?_ rfl rfl rfl rfl rfl
  intro off' ty' disj
  rw [Blk.get_erase_disjoint a disj]
  simp [Blk.get, (Blk.access_same ha).2.2]

end Keeps

/-! ## Liveness -/

/-- A load, a store and a pseudo-destructor leave every block as alive as it was. -/
theorem alive_load {m m' : Mem} {q : Value} {ty : MemTy} {v : Value} (h : m.load q ty = .ok (m', v)) (b : Nat) :
    (m'.blocks b).alive = (m.blocks b).alive := by
  unfold Mem.load at h
  obtain ⟨⟨b1, off1, t1⟩, -, h⟩ := bind_ok h
  obtain ⟨a', ha, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  by_cases e : b = b1
  · subst e; simp [← (Blk.access_same (ofOption_ok ha)).1]
  · rw [Mem.set_other _ _ e]

theorem alive_store {m m' : Mem} {q : Value} {ty : MemTy} {v : Value} (h : m.store q ty v = .ok m') (b : Nat) :
    (m'.blocks b).alive = (m.blocks b).alive := by
  obtain ⟨b1, off, t, a, -, same, -, -, rfl⟩ := store_ok h
  by_cases e : b = b1
  · subst e; simp [← same.1]
  · rw [Mem.set_other _ _ e]

theorem alive_kill {m m' : Mem} {q : Value} {ty : MemTy} (h : m.kill q ty = .ok m') (b : Nat) :
    (m'.blocks b).alive = (m.blocks b).alive := by
  unfold Mem.kill at h
  obtain ⟨⟨b1, off1, t1⟩, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨a, ha, h⟩ := bind_ok h
  cases pure_ok h
  by_cases e : b = b1
  · subst e; simp [← (Blk.access_same (ofOption_ok ha)).1]
  · rw [Mem.set_other _ _ e]

end TbcHeap
