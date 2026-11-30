import TbcHeap.MapLife

/-!
# A `ds::Map`'s growth

`grow()` rehashes into as many slots or twice as many: `allocateBlock` takes a block of the
allocator, `resetControl` empties it (a `memset`, `memset_ok`), and `rehash` moves each full slot's
entry into the first free slot of its key's probe in the new block, as `TbcDs.MapM.add` does, then
frees the old block. When the allocation fails, `std::bad_alloc` unwinds with the `Map` as it was and
nothing allocated. With it, `insert` in general.

The proofs step a frame alone on the stack (`GF`, `GS`, `GReach`) and keep what its steps leave in
`Env`: its `Inv`, its locals distinct, the blocks it watches as they were, and the cells of the locals
it tracks. At the head of `rehash`'s loop (`LoopAt`), the new block holds a table that `RInv` relates
to the old slots done; `rh_iter` moves one slot, and `rh_loop` runs the loop to the last one.
-/

namespace TbcHeap

open TbcCore (Res Tag)

/-! ## `memset` -/

/-- `memset(d, c, n)` into a block that may be written, in bounds: every byte of the range holds `c`
as an `unsigned char`, which a load of a `char` reads wrapped; every cell of the block apart from the
range, and every other block, as before; the block keeps its size, liveness, kind and root; the
tag may still write; a block reached only through its root stays so. -/
theorem memset_ok {o : Oracle} {k : Nat} {m : Mem} {bd od n : Nat} {td : Tag} {c : Int}
    (wd : m.CanWrite (.ptr bd od td)) (fd : od + n ≤ (m.blocks bd).size) :
    ∃ m', Extern.run o k m .memset [.ptr bd od td, .int c, .int n] = .ok (m', k, some (.ptr bd od td)) ∧
      (∀ j t s, j < n → m'.read (.ptr bd (od + j) t) (.int ⟨8, s⟩) = some (.int ((⟨8, s⟩ : TbcCore.IntTy).wrap (c % 256).toNat))) ∧
      (∀ off ty t, off + ty.width ≤ od ∨ od + n ≤ off → m'.read (.ptr bd off t) ty = m.read (.ptr bd off t) ty) ∧
      (∀ b, b ≠ bd → m'.blocks b = m.blocks b) ∧
      (m'.blocks bd).alive = (m.blocks bd).alive ∧ (m'.blocks bd).size = (m.blocks bd).size ∧
      (m'.blocks bd).kind = (m.blocks bd).kind ∧
      m'.CanWrite (.ptr bd od td) ∧ (∀ n', m.Root bd n' → m'.Root bd n') ∧ (m.Own bd → m'.Own bd) ∧
      m'.next = m.next := by
  obtain ⟨_, _, _, e1, ald, cwd⟩ := wd
  cases e1
  obtain ⟨a, ha, same, cw⟩ := Blk.access_write ald cwd
  let m' := m.set bd (a.fill od n (c % 256).toNat)
  have hrun : Extern.run o k m .memset [.ptr bd od td, .int c, .int n] = .ok (m', k, some (.ptr bd od td)) := by
    have r1 : m.range (.ptr bd od td) n = .ok (bd, od, td) := by simp [Mem.range, ald, fd]
    simp only [Extern.run, show (0 : Int) ≤ (n : Int) from Int.natCast_nonneg n, ite_true, Int.toNat_natCast, r1,
      Res.ok_bind, ha, Res.ofOption]
    rfl
  have bd' : m'.blocks bd = a.fill od n (c % 256).toNat := Mem.set_same _ _ _
  have dal : (m'.blocks bd).alive = (m.blocks bd).alive := by rw [bd']; exact same.1.symm
  have dsz : (m'.blocks bd).size = (m.blocks bd).size := by rw [bd']; exact same.2.1.symm
  have dbytes : ∀ x, (m'.blocks bd).bytes x =
      if od ≤ x ∧ x < od + n then some (.int (c % 256).toNat) else (m.blocks bd).bytes x := by
    intro x
    rw [bd']
    simp only [Blk.fill]
    rw [← same.2.2]
  have lt256 : (c % 256).toNat < 256 := by omega
  refine ⟨m', hrun, ?_, ?_, fun b ne => Mem.set_other _ _ ne, dal, dsz, ?_, ?_, ?_, ?_, rfl⟩
  · intro j t s hj
    exact read_byte s (by rw [dal]; exact ald) (by rw [dsz]; omega)
      (by rw [dbytes, ite_eq_left ⟨by omega, by omega⟩]) lt256
  · intro off ty t out
    have := ty.width_pos
    by_cases hr : (m.blocks bd).alive = true ∧ off + ty.width ≤ (m.blocks bd).size
    · have hr' : (m'.blocks bd).alive = true ∧ off + ty.width ≤ (m'.blocks bd).size := by rw [dal, dsz]; exact hr
      simp only [Mem.read, hr, hr', and_self, ite_true]
      exact Blk.get_congr fun i hi => by rw [dbytes, ite_eq_right (by omega)]
    · have hr' : ¬((m'.blocks bd).alive = true ∧ off + ty.width ≤ (m'.blocks bd).size) := by rw [dal, dsz]; exact hr
      simp only [Mem.read, hr, hr', ite_false]
  · rw [bd']; exact (Blk.access_kind ha : a.kind = _)
  · exact ⟨bd, od, td, rfl, by rw [dal]; exact ald, by rw [bd']; exact cw⟩
  · intro n' r
    exact ⟨by rw [dal]; exact r.1, by rw [dsz]; exact r.2.1, by rw [bd']; exact (Blk.access_root ha r.2.2 : a.perms 0 = _)⟩
  · intro ow
    have := Blk.access_rootOnly ow.2 ha
    subst this
    exact ⟨by rw [dal]; exact ow.1, by rw [bd']; exact ow.2⟩

end TbcHeap

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits)
open TbcHeap.Lowered.StringInt (i8 u8 IdPre IdPost SpanCtorPost SpanSizePre ViewSizePost ViewPre ViewDataPost)
open TbcDs (Ctrl)

/-! ## Frames, runs and a frame's locals

A frame `GF f L b i` of `f` at block `b`, statement `i`, its locals `L`, alone on the stack. `Env`
gathers what its steps keep: the frame's `Inv`, with the blocks `H` it allocated, its locals distinct,
the blocks `Z` that are none of its locals as they were in `mz`, and each local `σ` tracks alive, reached only through its root, of its size, with
cells reading their values. Every pointer here goes through the root of a block reached only through
it, so a load changes nothing, and a step changes only what it writes. -/

/-- A frame of `f` at block `b`, statement `i`, its locals `L`. -/
private abbrev GF (f : Func) (L : List Nat) (b i : Nat) : Frame :=
  { func := f, locals := L, block := b, index := i, exn := none }

/-- The frame alone on the stack, running. -/
private abbrev GS (m : Mem) (k : Nat) (fr : Frame) : State :=
  { mem := m, made := k, stack := [fr], status := .running }

/-- A run from `s` reaches `s'`. -/
private def GReach (P : Program) (o : Oracle) (s s' : State) : Prop := ∃ n, P.run o n s = s'

private theorem GReach.refl {P : Program} {o : Oracle} (s : State) : GReach P o s s := ⟨0, rfl⟩

private theorem GReach.one {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') : GReach P o s s' := ⟨1, h⟩

private theorem GReach.trans {P : Program} {o : Oracle} {s s' s'' : State} (h : GReach P o s s')
    (h' : GReach P o s' s'') : GReach P o s s'' := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨b, hb⟩ := h'
  exact ⟨a + b, by rw [run_add, ha, hb]⟩

private theorem GReach.step {P : Program} {o : Oracle} {s s' s'' : State} (h : GReach P o s s')
    (h' : P.step o s' = s'') : GReach P o s s'' := h.trans (GReach.one h')

private theorem GReach.done {P : Program} {o : Oracle} {s s' : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (h : GReach P o s s') (e : s'.Ends r) (hp : post r s'.mem) :
    ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem := by
  obtain ⟨n, hn⟩ := h
  exact ⟨n, r, by rw [hn]; exact e, by rw [hn]; exact hp⟩

/-- The values a local's block holds: cells at offsets, of types. -/
private abbrev Cells := List (Nat × MemTy × Value)

/-- `σ` with local `x`'s cells `c`. -/
private def upd (σ : Nat → Option Cells) (x : Nat) (c : Option Cells) : Nat → Option Cells :=
  fun y => if y = x then c else σ y

private structure Env (f : Func) (m0 : Mem) (rs : List (Value × Nat)) (own : Nat → Prop) (H Z : List Nat) (mz : Mem)
    (m : Mem) (L : List Nat) (σ : Nat → Option Cells) : Prop where
  inv : Inv rs own m0 m (H ++ L)
  nodup : L.Nodup
  apart : ∀ h ∈ H, h ∉ L
  zap : ∀ z ∈ Z, z ∉ L
  zlt : ∀ z ∈ Z, z < m.next
  frz : ∀ z ∈ Z, m.blocks z = mz.blocks z
  len : L.length = f.locals.length
  loc : ∀ x cs, σ x = some cs → ∃ b t, L[x]? = some b ∧ f.locals[x]? = some t ∧ m.Own b ∧
    (m.blocks b).size = t.size ∧ ∀ c ∈ cs, m.read (.ptr b c.1 0) c.2.1 = some c.2.2

private theorem nodup_set {L : List Nat} {x a : Nat} (h : L.Nodup) (ha : a ∉ L) : (L.set x a).Nodup := by
  rw [List.nodup_iff_eq_of_getElem_eq] at h ⊢
  intro i j hi hj e
  simp only [List.length_set] at hi hj
  simp only [List.getElem_set] at e
  split at e <;> split at e
  · omega
  · exact absurd (e ▸ List.getElem_mem _) ha
  · exact absurd (e.symm ▸ List.getElem_mem _) ha
  · exact h i j hi hj e

/-- Two locals of a frame are two blocks. -/
private theorem nd_ne {L : List Nat} (h : L.Nodup) {x y a b : Nat} (hx : L[x]? = some a) (hy : L[y]? = some b)
    (ne : x ≠ y) : a ≠ b := by
  intro e
  subst e
  have hxl : x < L.length := (List.getElem?_eq_some_iff.1 hx).1
  exact ne ((h.getElem?_inj hxl).1 (hx.trans hy.symm))

private theorem get_of_lt {L : List Nat} {x : Nat} (h : x < L.length) : ∃ b, L[x]? = some b :=
  ⟨L[x], List.getElem?_eq_getElem h⟩

section Env

variable {P : Program} {o : Oracle} {k : Nat} {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop}
  {H Z L : List Nat} {σ : Nat → Option Cells} {b i : Nat}

private theorem Env.below (E : Env f m0 rs own H Z mz m L σ) {x bx : Nat} (h : L[x]? = some bx) :
    m0.next ≤ bx ∧ bx < m.next := by
  have mem : bx ∈ H ++ L := List.mem_append_right _ (List.mem_of_getElem? h)
  exact ⟨E.inv.above bx mem, E.inv.below bx mem⟩

private theorem Env.hlt (E : Env f m0 rs own H Z mz m L σ) {z : Nat} (h : z ∈ H) : m0.next ≤ z ∧ z < m.next :=
  ⟨E.inv.above z (List.mem_append_left _ h), E.inv.below z (List.mem_append_left _ h)⟩

/-- A cell of a tracked local. -/
private theorem Env.cell (E : Env f m0 rs own H Z mz m L σ) {x bx : Nat} {cs : Cells} (hx : σ x = some cs)
    (hb : L[x]? = some bx) {c : Nat × MemTy × Value} (hc : c ∈ cs) :
    m.Own bx ∧ m.read (.ptr bx c.1 0) c.2.1 = some c.2.2 := by
  obtain ⟨b', t, hl, -, ow, -, rd⟩ := E.loc x cs hx
  rw [hb] at hl; cases hl
  exact ⟨ow, rd c hc⟩

private theorem Env.slot (E : Env f m0 rs own H Z mz m L σ) {x : Nat} {cs : Cells} {ty : MemTy} (hx : σ x = some cs)
    (ht : f.locals[x]? = some (.val ty)) : ∃ bx, L[x]? = some bx ∧ Slot m (GF f L b i) x bx ty := by
  obtain ⟨bx, t, hl, ht', ow, sz, -⟩ := E.loc x cs hx
  rw [ht] at ht'; cases ht'
  exact ⟨bx, hl, ⟨⟨hl, ht⟩, ow, sz⟩⟩

private theorem Env.var (E : Env f m0 rs own H Z mz m L σ) {x : Nat} {cs : Cells} {ty : MemTy} {v : Value}
    (hx : σ x = some cs) (hc : (0, ty, v) ∈ cs) (ht : f.locals[x]? = some (.val ty)) :
    m.operand (GF f L b i) (.copy (.var x)) = .ok (m, v) := by
  obtain ⟨bx, t, hl, ht', ow, -, rd⟩ := E.loc x cs hx
  rw [ht] at ht'; cases ht'
  exact operand_var ⟨hl, ht⟩ ow (rd _ hc)

private theorem Env.int (E : Env f m0 rs own H Z mz m L σ) {x : Nat} {cs : Cells} {ty : MemTy} {n : Int}
    (hx : σ x = some cs) (hc : (0, ty, .int n) ∈ cs) (ht : f.locals[x]? = some (.val ty)) :
    m.int (GF f L b i) (.copy (.var x)) = .ok (m, n) :=
  int_of_operand (E.var hx hc ht)

/-- `*(r + off)`, through a pointer local into a block reached only through its root. -/
private theorem Env.at (E : Env f m0 rs own H Z mz m L σ) {r : Nat} {cs : Cells} {pb po off : Nat} {ty : MemTy} {v : Value}
    (hx : σ r = some cs) (hc : (0, .ptr, .ptr pb po 0) ∈ cs) (ht : f.locals[r]? = some (.val .ptr))
    (ow : m.Own pb) (rd : m.read (.ptr pb (po + off) 0) ty = some v) :
    m.operand (GF f L b i) (.copy (.«at» r off ty)) = .ok (m, v) := by
  obtain ⟨bx, t, hl, ht', owx, -, rdx⟩ := E.loc r cs hx
  rw [ht] at ht'; cases ht'
  exact operand_at ⟨hl, ht⟩ owx (rdx _ hc) (offset_of_read (by rw [rd]; simp)) (load_own ow rd)

private theorem Env.atInt (E : Env f m0 rs own H Z mz m L σ) {r : Nat} {cs : Cells} {pb po off : Nat} {ty : TbcCore.IntTy} {n : Int}
    (hx : σ r = some cs) (hc : (0, .ptr, .ptr pb po 0) ∈ cs) (ht : f.locals[r]? = some (.val .ptr))
    (ow : m.Own pb) (rd : m.read (.ptr pb (po + off) 0) (.int ty) = some (.int n)) :
    m.int (GF f L b i) (.copy (.«at» r off (.int ty))) = .ok (m, n) :=
  int_of_operand (E.at hx hc ht ow rd)

private theorem g_addr {m : Mem} {fr : Frame} {x bx : Nat} (h : fr.locals[x]? = some bx) :
    m.operand fr (.addr x) = .ok (m, .ptr bx 0 0) := by
  simp [Mem.operand, h, Res.ofOption]

/-- Forget what `σ'` does not track. -/
private theorem Env.weaken (E : Env f m0 rs own H Z mz m L σ) {σ' : Nat → Option Cells}
    (h : ∀ x cs, σ' x = some cs → ∃ cs', σ x = some cs' ∧ ∀ c ∈ cs, c ∈ cs') : Env f m0 rs own H Z mz m L σ' := by
  refine ⟨E.inv, E.nodup, E.apart, E.zap, E.zlt, E.frz, E.len, fun x cs hx => ?_⟩
  obtain ⟨cs', h1, h2⟩ := h x cs hx
  obtain ⟨bx, t, hl, ht, ow, sz, rd⟩ := E.loc x cs' h1
  exact ⟨bx, t, hl, ht, ow, sz, fun c hc => rd c (h2 c hc)⟩

private theorem Env.drop (E : Env f m0 rs own H Z mz m L σ) (x : Nat) : Env f m0 rs own H Z mz m L (upd σ x none) :=
  E.weaken fun y cs h => by
    simp only [upd] at h
    split at h
    · cases h
    · exact ⟨cs, h, fun _ h => h⟩

/-- Local `x`'s block holds the cells `cs`. -/
private theorem Env.set (E : Env f m0 rs own H Z mz m L σ) {x bx : Nat} {t : LocalTy} (hl : L[x]? = some bx)
    (ht : f.locals[x]? = some t) (ow : m.Own bx) (sz : (m.blocks bx).size = t.size) (cs : Cells)
    (rd : ∀ c ∈ cs, m.read (.ptr bx c.1 0) c.2.1 = some c.2.2) : Env f m0 rs own H Z mz m L (upd σ x (some cs)) := by
  refine ⟨E.inv, E.nodup, E.apart, E.zap, E.zlt, E.frz, E.len, fun y cs' hy => ?_⟩
  simp only [upd] at hy
  split at hy
  · cases hy; subst_vars; exact ⟨bx, t, hl, ht, ow, sz, rd⟩
  · exact E.loc y cs' hy

/-- The same blocks but those of the frame's locals, which keep their size and are reached only
through their root; the tracked locals but `x` read the same. -/
private theorem Env.frame (E : Env f m0 rs own H Z mz m L σ) {m' : Mem} {x bx : Nat} (hl : L[x]? = some bx)
    (eq : ∀ b', b' ≠ bx → m'.blocks b' = m.blocks b') (I : Inv rs own m0 m' (H ++ L)) (nx : m.next ≤ m'.next) :
    Env f m0 rs own H Z mz m' L (upd σ x none) := by
  refine ⟨I, E.nodup, E.apart, E.zap, fun z hz => by have := E.zlt z hz; omega,
    fun z hz => by rw [eq z (fun e => E.zap z hz (e ▸ List.mem_of_getElem? hl))]; exact E.frz z hz, E.len,
    fun y cs hy => ?_⟩
  simp only [upd] at hy
  split at hy
  · cases hy
  · rename_i ne
    obtain ⟨b', t, hl', ht, ow, sz, rd⟩ := E.loc y cs hy
    have e := eq b' (nd_ne E.nodup hl' hl ne)
    exact ⟨b', t, hl', ht, Mem.Own.of_block_eq e ow, by rw [e]; exact sz,
      fun c hc => by rw [read_of_block_eq e]; exact rd c hc⟩

/-! ### Steps -/

/-- `live x`: a fresh block for the local, which `σ` tracks with no cell. -/
private theorem g_live {x : Nat} {t : LocalTy} (E : Env f m0 rs own H Z mz m L σ)
    (hs : (GF f L b i).stmt? = some (.live x)) (ht : f.locals[x]? = some t) :
    ∃ m', P.step o (GS m k (GF f L b i)) = GS m' k (GF f (L.set x m.next) b (i + 1)) ∧
      Env f m0 rs own H Z mz m' (L.set x m.next) (upd σ x (some [])) ∧ m'.next = m.next + 1 := by
  have hxl : x < L.length := by
    rw [E.len]; exact (List.getElem?_eq_some_iff.1 ht).1
  obtain ⟨b0, h0⟩ := get_of_lt hxl
  have hb0 := E.below h0
  let m' := (m.endBlock b0).alloc (Blk.fresh .«local» t.size)
  have eq : ∀ b', b' ≠ b0 → b' ≠ m.next → m'.blocks b' = m.blocks b' := fun b' n1 n2 => by
    rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]
  have hZ : (H ++ L)[H.length + x]? = some b0 := by
    rw [List.getElem?_append_right (by omega), Nat.add_sub_cancel_left]; exact h0
  have I := E.inv.live hZ (Blk.fresh .«local» t.size)
  rw [List.set_append_right _ _ (by omega), Nat.add_sub_cancel_left] at I
  have nin : m.next ∉ L := fun hm => by
    have := E.inv.below m.next (List.mem_append_right _ hm); omega
  refine ⟨m', step_stmt hs (by simp) (exec_live h0 ht), ⟨I, nodup_set E.nodup nin, fun z hz hm => ?_,
    fun z hz hm => ?_, fun z hz => by have := E.zlt z hz; simp [m']; omega,
    fun z hz => ?_, by rw [List.length_set, E.len], fun y cs hy => ?_⟩, by simp [m']⟩
  · rcases List.mem_or_eq_of_mem_set hm with h | h
    · exact E.apart z hz h
    · have := (E.hlt hz).2; omega
  · rcases List.mem_or_eq_of_mem_set hm with h | h
    · exact E.zap z hz h
    · have := E.zlt z hz; omega
  · have hzL : z ≠ b0 := fun e => E.zap z hz (e ▸ List.mem_of_getElem? h0)
    rw [eq z hzL (by have := E.zlt z hz; omega)]; exact E.frz z hz
  · simp only [upd] at hy
    split at hy
    · cases hy; subst_vars
      exact ⟨m.next, t, List.getElem?_set_self hxl, ht, Mem.own_alloc_fresh _ _ _, size_fresh _ _ _,
        fun c hc => by cases hc⟩
    · rename_i ne
      obtain ⟨b', t', hl', ht', ow, sz, rd⟩ := E.loc y cs hy
      have n1 := nd_ne E.nodup hl' h0 ne
      have n2 : b' ≠ m.next := by have := (E.below hl').2; omega
      have e := eq b' n1 n2
      exact ⟨b', t', by rw [List.getElem?_set_ne (Ne.symm ne)]; exact hl', ht', Mem.Own.of_block_eq e ow,
        by rw [e]; exact sz, fun c hc => by rw [read_of_block_eq e]; exact rd c hc⟩

/-- `x = rv`, `rv` changing nothing, into a scalar local `σ` tracks. -/
private theorem g_assign {x : Nat} {cs : Cells} {ty : MemTy} {rv : Rvalue} {v : Value} (E : Env f m0 rs own H Z mz m L σ)
    (hs : (GF f L b i).stmt? = some (.assign (.var x) rv)) (hx : σ x = some cs) (ht : f.locals[x]? = some (.val ty))
    (hr : m.rvalue (GF f L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (GS m k (GF f L b i)) = GS m' k (GF f L b (i + 1)) ∧
      Env f m0 rs own H Z mz m' L (upd σ x (some [(0, ty, v)])) ∧ m'.next = m.next := by
  obtain ⟨bx, hl, sl⟩ := E.slot (b := b) (i := i) hx ht
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sl.store adm
  have hb := E.below hl
  have E2 := E.frame hl o2 (E.inv.local_ (fun b' lt => o2 b' (by omega)) (f2 E.inv.fresh) a2 (by omega)) (by omega)
  refine ⟨m2, step_stmt hs (by simp) (exec_assign hr hw), ?_, n2⟩
  have E3 := E2.set hl ht v2.own v2.size [(0, ty, v)] (fun c hc => by
    simp only [List.mem_singleton] at hc; subst hc; exact v2.read)
  refine E3.weaken fun y cs' hy => ⟨cs', ?_, fun _ h => h⟩
  simp only [upd] at hy ⊢
  split at hy <;> simp_all

/-- `live x` then `x = rv`. -/
private theorem g_live_assign {x : Nat} {ty : MemTy} {rv : Rvalue} {v : Value} (E : Env f m0 rs own H Z mz m L σ)
    (hs : (GF f L b i).stmt? = some (.live x)) (ht : f.locals[x]? = some (.val ty))
    (hs2 : (GF f (L.set x m.next) b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m' : Mem, Env f m0 rs own H Z mz m' (L.set x m.next) (upd σ x (some [])) →
      m'.rvalue (GF f (L.set x m.next) b (i + 1)) rv = .ok (m', v)) (adm : ty.admits v = true) :
    ∃ m', GReach P o (GS m k (GF f L b i)) (GS m' k (GF f (L.set x m.next) b (i + 2))) ∧
      Env f m0 rs own H Z mz m' (L.set x m.next) (upd (upd σ x (some [])) x (some [(0, ty, v)])) ∧
      m'.next = m.next + 1 := by
  obtain ⟨m1, st1, E1, n1⟩ := g_live (P := P) (o := o) (k := k) E hs ht
  obtain ⟨m2, st2, E2, n2⟩ := g_assign (P := P) (o := o) (k := k) (cs := []) E1 hs2 (by simp [upd]) ht (hr m1 E1) adm
  exact ⟨m2, (GReach.one st1).step st2, E2, by omega⟩

/-- `dead x`: the local's block ends. -/
private theorem g_dead {x : Nat} (E : Env f m0 rs own H Z mz m L σ) (hs : (GF f L b i).stmt? = some (.dead x))
    (hxl : x < L.length) :
    ∃ m', P.step o (GS m k (GF f L b i)) = GS m' k (GF f L b (i + 1)) ∧ Env f m0 rs own H Z mz m' L (upd σ x none) ∧
      m'.next = m.next := by
  obtain ⟨bx, hl⟩ := get_of_lt hxl
  refine ⟨m.endBlock bx, step_stmt hs (by simp) (by simp [Mem.exec, hl]; rfl), ?_, rfl⟩
  have hb := E.below hl
  exact E.frame hl (fun b' ne => Mem.endBlock_other _ ne)
    ⟨E.inv.fresh.endBlock _, E.inv.conf.endBlock _,
      E.inv.keeps.trans (KeepsOut.of_eq fun b' lt => Mem.endBlock_other _ (by omega)), E.inv.next, E.inv.above,
      E.inv.below⟩ (by simp)

/-- A call that keeps every block below it but for the `n` bytes at `p`, in a block from `m0.next`
on or within one of the objects `rs`, that no tracked local holds: what `σ` tracks reads the same. -/
private theorem Env.keeps (E : Env f m0 rs own H Z mz m L σ) {m' : Mem} {p : Value} {n : Nat} (kp : Keeps m.next m m' p n)
    (fresh : m'.Fresh) (dead : m'.DeadFrom m.next) (next : m.next ≤ m'.next)
    (hp : (∀ pb po pt, p = .ptr pb po pt → m0.next ≤ pb) ∨ ∃ n', (p, n') ∈ rs ∧ n ≤ n')
    (hl : ∀ pb po pt, p = .ptr pb po pt → ∀ x cs, σ x = some cs → L[x]? ≠ some pb) :
    Env f m0 rs own H Z m' m' L σ := by
  have K : KeepsOut m0.next m m' rs own := by
    rcases hp with hp | hp
    · exact KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (kp.mono E.inv.next) hp
    · exact KeepsOut.of_keeps (kp.mono E.inv.next) hp
  have I := E.inv.call' K (fun b' lt d => kp.dead b' lt d) dead fresh next
  refine ⟨I, E.nodup, E.apart, E.zap, fun z hz => by have := E.zlt z hz; omega, fun _ _ => rfl, E.len,
    fun x cs hx => ?_⟩
  obtain ⟨bx, t, hl', ht, ow, sz, rd⟩ := E.loc x cs hx
  have lt := (E.below hl').2
  have ap : Apart p bx := fun pb po pt e h => hl pb po pt e x cs hx (h ▸ hl')
  refine ⟨bx, t, hl', ht, kp.own bx lt ow, by rw [(kp.root bx _ lt ow.root).2.1]; exact sz, fun c hc => ?_⟩
  rw [kp.read bx c.1 0 c.2.1 lt fun pb po pt e => Or.inl (ap pb po pt e)]
  exact rd c hc

/-- A call that only loads. -/
private theorem Env.loads (E : Env f m0 rs own H Z mz m L σ) {m' : Mem} (ld : Loads m m') :
    Env f m0 rs own H Z m' m' L σ :=
  E.keeps (ld.keeps .null 0) ld.fresh ld.gone ld.next (Or.inl fun _ _ _ e => by cases e) fun _ _ _ e => by cases e

/-- `*(r + off) = rv` into a block below the frame, reached only through its root, within one of
the objects `rs` the frame may write. -/
private theorem g_store_out {r : Nat} {cs : Cells} {pb po off : Nat} {ty : MemTy} {rv : Rvalue} {v : Value}
    {q : Value} {n : Nat} (E : Env f m0 rs own H Z mz m L σ) (hs : (GF f L b i).stmt? = some (.assign (.«at» r off ty) rv))
    (hx : σ r = some cs) (hc : (0, .ptr, .ptr pb po 0) ∈ cs) (ht : f.locals[r]? = some (.val .ptr))
    (ow : m.Own pb) (lt : pb < m0.next) (fits : po + off + ty.width ≤ (m.blocks pb).size)
    (hr : m.rvalue (GF f L b i) rv = .ok (m, v)) (adm : ty.admits v = true) (mem : (q, n) ∈ rs)
    (inside : ∀ qb qo qt, q = .ptr qb qo qt → qb = pb ∧ qo ≤ po + off ∧ po + off + ty.width ≤ qo + n)
    (hq : ∃ qb qo qt, q = .ptr qb qo qt) :
    ∃ m', P.step o (GS m k (GF f L b i)) = GS m' k (GF f L b (i + 1)) ∧ Env f m0 rs own H Z m' m' L σ ∧
      m'.Own pb ∧ (m'.blocks pb).size = (m.blocks pb).size ∧ (m'.blocks pb).kind = (m.blocks pb).kind ∧
      m'.read (.ptr pb (po + off) 0) ty = some v ∧
      (∀ off' ty' tg, off' + ty'.width ≤ po + off ∨ po + off + ty.width ≤ off' →
        m'.read (.ptr pb off' tg) ty' = m.read (.ptr pb off' tg) ty') ∧
      (∀ b', b' ≠ pb → m'.blocks b' = m.blocks b') ∧ m'.next = m.next := by
  obtain ⟨bx, t, hl, ht', owx, -, rdx⟩ := E.loc r cs hx
  rw [ht] at ht'; cases ht'
  obtain ⟨a', ha, -, -⟩ := Blk.access_root_write ow.1 (by rw [ow.2]; rfl)
  have e := Blk.access_rootOnly ow.2 ha
  subst e
  have hs' : m.store (.ptr pb (po + off) 0) ty v = .ok (m.set pb ((m.blocks pb).put (po + off) ty v)) := by
    simp only [Mem.store, adm, ite_true, Mem.range, ow.1, fits, and_self, ite_true, Res.ok_bind, ha, Res.ofOption]
    rfl
  have hoff : m.offset (.ptr pb po 0) off 1 = .ok (.ptr pb (po + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  have hw : m.write (GF f L b i) (.«at» r off ty) v = .ok _ := write_at ⟨hl, ht⟩ owx (rdx _ hc) hoff hs'
  let m' := m.set pb ((m.blocks pb).put (po + off) ty v)
  have oth : ∀ b', b' ≠ pb → m'.blocks b' = m.blocks b' := fun b' ne => Mem.set_other _ _ ne
  have I : Inv rs own m0 m' (H ++ L) := E.inv.store hs' mem
    (fun qb qo qt pb' po' pt e1 e2 => by cases e2; obtain ⟨h1, h2, h3⟩ := inside qb qo qt e1; exact ⟨h1, h2, h3⟩) hq
  have ow' : m'.Own pb := ⟨by simp [m', ow.1], by simp [m', ow.2]⟩
  refine ⟨m', step_stmt hs (by simp) (exec_assign hr hw), ⟨I, E.nodup, E.apart, E.zap, E.zlt, fun _ _ => rfl, E.len,
    fun y cs' hy => ?_⟩, ow', by simp [m'], by simp [m'], read_store_same hs',
    fun off' ty' tg d => read_store_disjoint hs' fun _ _ _ _ _ e e' => by cases e; cases e'; exact d, oth, rfl⟩
  obtain ⟨b', t', hl', ht', ow'', sz, rd⟩ := E.loc y cs' hy
  have e := oth b' (by have := (E.below hl').1; omega)
  exact ⟨b', t', hl', ht', Mem.Own.of_block_eq e ow'', by rw [e]; exact sz,
    fun c hc => by rw [read_of_block_eq e]; exact rd c hc⟩

/-! ### Calls -/

/-- The call of a function of the program whose triple holds, from the frame: some outcome, after
which the frame takes over. -/
private theorem g_call {dest : Option Place} {g : String} {args : List Operand} {vs : List Value} {fn : Func}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (hs : (GF f L b i).stmt? = some (.call dest g args)) (ev : m.operands (GF f L b i) args = .ok (m, vs))
    (found : P.find g = some fn) (spec : Triple P fn pre post) (hpre : pre m vs) :
    ∃ n r m', post m vs r m' ∧ (P.run o n (GS m k (GF f L b i))).After (GF f L b i) [] r m' :=
  call_rule spec rfl rfl hs ev found hpre

private theorem g_call_oracle {dest : Option Place} {g : String} {args : List Operand} {vs : List Value} {fn : Func}
    {pre : Mem → List Value → Prop} {post : Oracle → Mem → List Value → Outcome → Mem → Prop}
    (hs : (GF f L b i).stmt? = some (.call dest g args)) (ev : m.operands (GF f L b i) args = .ok (m, vs))
    (found : P.find g = some fn) (spec : TripleO P fn pre post) (hpre : pre m vs) :
    ∃ n r m', post o m vs r m' ∧ (P.run o n (GS m k (GF f L b i))).After (GF f L b i) [] r m' :=
  call_rule_oracle spec rfl rfl hs ev found hpre

/-- Back from a call without a destination. -/
private theorem g_back {g : String} {args : List Operand} {n : Nat} {s : State} {m' : Mem}
    (hs : (GF f L b i).stmt? = some (.call none g args)) (h : (P.run o n s).After (GF f L b i) [] (.ret none) m') :
    ∃ k', GReach P o s (GS m' k' (GF f L b (i + 1))) := by
  obtain ⟨k', hk⟩ := h.ret_ex
  exact ⟨k', GReach.step ⟨n, hk⟩ (step_resume hs)⟩

/-- Back from a call whose value goes to a scalar local `σ` tracks. -/
private theorem g_backv {g : String} {args : List Operand} {n : Nat} {s : State} {m' : Mem} {x : Nat} {cs : Cells}
    {ty : MemTy} {u : Value} (E : Env f m0 rs own H Z mz m' L σ)
    (hs : (GF f L b i).stmt? = some (.call (some (.var x)) g args))
    (h : (P.run o n s).After (GF f L b i) [] (.ret (some u)) m') (hx : σ x = some cs)
    (ht : f.locals[x]? = some (.val ty)) (adm : ty.admits u = true) :
    ∃ k' m'', GReach P o s (GS m'' k' (GF f L b (i + 1))) ∧
      Env f m0 rs own H Z mz m'' L (upd σ x (some [(0, ty, u)])) ∧ m''.next = m'.next := by
  obtain ⟨k', hk⟩ := h.ret_ex
  obtain ⟨bx, hl, sl⟩ := E.slot (b := b) (i := i) hx ht
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sl.store adm
  have hb := E.below hl
  have E2 := E.frame hl o2 (E.inv.local_ (fun b' lt => o2 b' (by omega)) (f2 E.inv.fresh) a2 (by omega)) (by omega)
  refine ⟨k', m2, GReach.step ⟨n, hk⟩ (step_resume_some hs hw), ?_, n2⟩
  have E3 := E2.set hl ht v2.own v2.size [(0, ty, u)] (fun c hc => by
    simp only [List.mem_singleton] at hc; subst hc; exact v2.read)
  refine E3.weaken fun y cs' hy => ⟨cs', ?_, fun _ h => h⟩
  simp only [upd] at hy ⊢
  split at hy <;> simp_all

private theorem g_ops1 {m : Mem} {fr : Frame} {a : Operand} {v : Value} (h1 : m.operand fr a = .ok (m, v)) :
    m.operands fr [a] = .ok (m, [v]) := by
  simp only [Mem.operands, h1, Res.ok_bind, Res.pure_eq]

private theorem g_ops2 {m : Mem} {fr : Frame} {a b : Operand} {v w : Value} (h1 : m.operand fr a = .ok (m, v))
    (h2 : m.operand fr b = .ok (m, w)) : m.operands fr [a, b] = .ok (m, [v, w]) := by
  simp only [Mem.operands, h1, h2, Res.ok_bind, Res.pure_eq]

private theorem g_ops3 {m : Mem} {fr : Frame} {a b c : Operand} {v w u : Value} (h1 : m.operand fr a = .ok (m, v))
    (h2 : m.operand fr b = .ok (m, w)) (h3 : m.operand fr c = .ok (m, u)) : m.operands fr [a, b, c] = .ok (m, [v, w, u]) := by
  simp only [Mem.operands, h1, h2, h3, Res.ok_bind, Res.pure_eq]

private theorem g_ops4 {m : Mem} {fr : Frame} {a b c d : Operand} {v w u z : Value} (h1 : m.operand fr a = .ok (m, v))
    (h2 : m.operand fr b = .ok (m, w)) (h3 : m.operand fr c = .ok (m, u)) (h4 : m.operand fr d = .ok (m, z)) :
    m.operands fr [a, b, c, d] = .ok (m, [v, w, u, z]) := by
  simp only [Mem.operands, h1, h2, h3, h4, Res.ok_bind, Res.pure_eq]

/-! ### Entry and return -/

/-- The frame a call of `f` enters, its parameters' cells tracked. -/
private theorem Env.enter {vs : List Value} (fresh : m.Fresh) (acc : f.accepts vs = true) :
    Env f m [] (fun _ => False) [] [] (m.allocLocals f.locals vs).1 (m.allocLocals f.locals vs).1
      (List.range' m.next f.locals.length)
      (fun x => if x < f.params then (match f.locals[x]?, vs[x]? with
        | some (.val ty), some v => some [(0, ty, v)]
        | _, _ => none) else none) := by
  refine ⟨Inv.enter fresh, List.nodup_range', fun _ h => (by cases h), fun _ h => (by cases h), fun _ h => (by cases h),
    fun _ h => (by cases h), by simp, fun x cs hx => ?_⟩
  split at hx
  · split at hx
    · rename_i ty v hl hv
      cases hx
      have adm := Func.accepts_admits acc hl hv
      have V := enter_param (m := m) hl hv adm
      exact ⟨m.next + x, .val ty, V.loc.1, hl, V.own, V.size, fun c hc => by
        simp only [List.mem_singleton] at hc; subst hc; exact V.read⟩
    · cases hx
  · cases hx

/-- The return, from what the frame keeps. -/
private theorem Env.release (E : Env f m0 rs own [] Z mz m L σ) :
    KeepsOut m0.next m0 (m.release (GF f L b i)) rs own ∧ (m.release (GF f L b i)).Fresh ∧
      (m.release (GF f L b i)).DeadFrom m0.next ∧ m0.next ≤ (m.release (GF f L b i)).next :=
  E.inv.release rfl

end Env

/-! ## The sizes of a block: `entriesOffset` and `blockBytes` -/

/-- A capacity `rehash` takes: one less than a power of two of at least 8, whose block's bytes fit a
`std::size_t`. -/
private def CapOk (c : Nat) : Prop := (∃ j, c + 1 = 2 ^ (j + 3)) ∧ c + 1 ≤ 2 ^ 60

/-- It returns `v` and only loads. -/
private def ValPost (v : Value) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret (some w), m' => w = v ∧ Loads m m'
  | _, _ => False

private theorem g_add_eval {a b : Nat} (ha : a < 2 ^ 64) (hb : b < 2 ^ 64) (hab : a + b < 2 ^ 64) :
    TbcCore.BinOp.eval .add ⟨64, false⟩ a b = .ok ((a + b : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (b : Int) % 2 ^ 64 = b := Int.emod_eq_of_lt (by omega) (by omega)
  have e3 : ((a : Int) + b) % 2 ^ 64 = a + b := Int.emod_eq_of_lt (by omega) (by omega)
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2, e3]
  congr 1

private theorem g_u64 {n : Nat} (h : n < 2 ^ 64) : u64.admits (.int n) = true := by
  simp [MemTy.admits, IntTy.holds]; omega

/-- A leaf's `RetPost` is a `ValPost`. -/
private theorem retPost_val {v : Value} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : RetPost v m vs r m') :
    r = .ret (some v) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, u⟩ := hp
  exact ⟨rfl, Loads.of_all (KeepsAll.of_blocks u.low) u.fresh u.next u.gone⟩

private theorem valPost_val {v : Value} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : ValPost v m vs r m') :
    r = .ret (some v) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, ld⟩ := hp
  exact ⟨rfl, ld⟩

/-- `(4q + 2) & ~3`, on 64 bits: `4q`. -/
private theorem and_not3 {q : Nat} (hq : q < 2 ^ 62) : Nat.land (4 * q + 2) (2 ^ 64 - 4) = 4 * q := by
  have e1 : 2 ^ 64 - 4 = 2 ^ 2 * (2 ^ 62 - 1) + 0 := by decide
  have e2 : 4 * q + 2 = 2 ^ 2 * q + 2 := rfl
  have e3 : 4 * q = 2 ^ 2 * q := rfl
  show (4 * q + 2) &&& (2 ^ 64 - 4) = 4 * q
  rw [e1, e2, e3]
  apply Nat.eq_of_testBit_eq
  intro j
  rw [Nat.testBit_and, Nat.testBit_two_pow_mul_add _ (by decide), Nat.testBit_two_pow_mul_add _ (by decide),
    Nat.testBit_two_pow_mul]
  by_cases hj : j < 2
  · have : ¬ (j ≥ 2) := by omega
    simp [hj, this, Nat.testBit_lt_two_pow (show 0 < 2 ^ j from Nat.two_pow_pos j)]
  · simp only [hj, ite_false, Nat.testBit_two_pow_sub_one]
    by_cases hj' : j - 2 < 62
    · simp [hj', show j ≥ 2 by omega]
    · have : q.testBit (j - 2) = false := Nat.testBit_lt_two_pow (Nat.lt_of_lt_of_le hq (Nat.pow_le_pow_right (by decide) (by omega)))
      simp [hj', this]

theorem grow_entriesOffset_correct (c : Nat) (hc : CapOk c) :
    Triple program entriesOffsetFn (ArgsPre [.int c]) (ValPost (.int (c + 9))) := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  obtain ⟨⟨j, hj⟩, hcl⟩ := hc
  have hp8 : 8 ≤ 2 ^ (j + 3) := by
    have e : 2 ^ (j + 3) = 2 ^ j * 8 := by rw [Nat.pow_add]
    have := Nat.two_pow_pos j; omega
  have acc : entriesOffsetFn.accepts [.int c] = true := by
    simp [Func.accepts, entriesOffsetFn, MemTy.admits, IntTy.holds] <;> omega
  let f := entriesOffsetFn
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  obtain ⟨m1, s1, E1, n1⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 1) E0 rfl rfl
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 1)) rfl (g_ops1 (E1.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (controlBytes_correct c (by omega)) ⟨E1.inv.fresh, rfl⟩
  obtain ⟨rfl, ld2⟩ := retPost_val hp2
  have hc8 : ((c : Int) + 8) % 2 ^ 64 = ((c + 8 : Nat) : Int) := by omega
  rw [hc8] at ha2
  obtain ⟨k2, m3, R3, E3, n3⟩ := g_backv (E1.loads ld2) rfl ha2 (x := 1) rfl rfl (g_u64 (by omega))
  obtain ⟨m4, R4, E4, n4⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 2) (x := 2) E3 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 1) rfl (.head _) rfl)
      (int_const 4) (g_add_eval (a := c + 8) (b := 4) (by omega) (by decide) (by omega))) (g_u64 (n := c + 8 + 4) (by omega))
  obtain ⟨m5, R5, E5, n5⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 4) (x := 3) E4 rfl rfl rfl
    (fun m' E => rvalue_cast_eq (int_const 1) rfl) (g_u64 (n := 1) (by omega))
  obtain ⟨m6, R6, E6, n6⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 6) (x := 4) E5 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 2) rfl (.head _) rfl)
      (E.int (x := 3) rfl (.head _) rfl)
      (VecInt.sub_eval (a := c + 8 + 4) (b := 1) (by omega) (by omega))) (g_u64 (n := c + 8 + 4 - 1) (by omega))
  obtain ⟨q, hq⟩ : ∃ q, c + 8 + 4 - 1 = 4 * q + 2 := ⟨(c + 9) / 4, by
    have : (c + 1) % 4 = 0 := by rw [hj, Nat.pow_add]; omega
    omega⟩
  have band : BitOp.eval .and ⟨64, false⟩ ((c + 8 + 4 - 1 : Nat) : Int) 18446744073709551612 = ((c + 9 : Nat) : Int) := by
    have e1 : (⟨64, false⟩ : IntTy).bitsOf ((c + 8 + 4 - 1 : Nat) : Int) = 4 * q + 2 := by
      simp only [IntTy.bitsOf]; rw [Int.emod_eq_of_lt (by omega) (by omega), hq]; rfl
    have e2 : (⟨64, false⟩ : IntTy).bitsOf 18446744073709551612 = 2 ^ 64 - 4 := rfl
    simp only [BitOp.eval, e1, e2, and_not3 (show q < 2 ^ 62 by omega)]
    rw [VecInt.wrap64 (by omega)]
    omega
  obtain ⟨m7, R7, E7, n7⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 8) (x := 5) E6 rfl rfl rfl
    (fun m' E => by
      have := rvalue_bitop' (op := .and) (ty := ⟨64, false⟩)
        (E.int (x := 4) rfl (.head _) rfl)
        (int_const (m := m') (fr := GF f _ 0 9) 18446744073709551612)
      rw [band] at this; exact this) (g_u64 (n := c + 9) (by omega))
  have stE := step_ret' (P := program) (o := orc) (k := k2) (more := []) (m := m7) (fr := GF f _ 0 10) rfl
    (E7.var (x := 5) rfl (.head _) rfl)
  have R : GReach program orc (GS (m.allocLocals f.locals [.int c]).1 k (GF f (List.range' m.next f.locals.length) 0 0))
      { mem := m7.release (GF f _ 0 10), made := k2, stack := [], status := .ret (some (.int (c + 9 : Nat))) } :=
    (((((GReach.one s1).trans R3).trans R4).trans R5).trans R6).trans R7 |>.step stE
  refine R.done (r := .ret (some (.int (c + 9 : Nat)))) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E7.release (b := 0) (i := 10)
  exact ⟨by simp, Loads.of_all kF.all freshF nextF deadF⟩

theorem grow_blockBytes_correct (c : Nat) (hc : CapOk c) :
    Triple program blockBytesFn (ArgsPre [.int c]) (ValPost (.int (9 * (c + 1)))) := by
  intro orc m vs k ⟨fresh, hvs⟩
  subst hvs
  have hcl := hc.2
  have acc : blockBytesFn.accepts [.int c] = true := by
    simp [Func.accepts, blockBytesFn, MemTy.admits, IntTy.holds] <;> omega
  let f := blockBytesFn
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  obtain ⟨m1, s1, E1, n1⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 1) E0 rfl rfl
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 1)) rfl (g_ops1 (E1.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (grow_entriesOffset_correct c hc) ⟨E1.inv.fresh, rfl⟩
  obtain ⟨rfl, ld2⟩ := valPost_val hp2
  obtain ⟨k2, m3, R3, E3, n3⟩ := g_backv (E1.loads ld2) rfl ha2 (x := 1) rfl rfl (g_u64 (n := c + 9) (by omega))
  obtain ⟨m4, R4, E4, n4⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 2) (x := 2) E3 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 0) rfl (.head _) rfl) (int_const 8)
      (VecInt.mul_eval (a := c) (b := 8) (by omega) (by decide) (by omega))) (g_u64 (n := c * 8) (by omega))
  obtain ⟨m5, R5, E5, n5⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 4) (x := 3) E4 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 1) rfl (.head _) rfl) (E.int (x := 2) rfl (.head _) rfl)
      (g_add_eval (a := c + 9) (b := c * 8) (by omega) (by omega) (by omega))) (g_u64 (n := c + 9 + c * 8) (by omega))
  have stE := step_ret' (P := program) (o := orc) (k := k2) (more := []) (m := m5) (fr := GF f _ 0 6) rfl
    (E5.var (x := 3) rfl (.head _) rfl)
  have R : GReach program orc (GS (m.allocLocals f.locals [.int c]).1 k (GF f (List.range' m.next f.locals.length) 0 0))
      { mem := m5.release (GF f _ 0 6), made := k2, stack := [], status := .ret (some (.int (c + 9 + c * 8 : Nat))) } :=
    (((GReach.one s1).trans R3).trans R4).trans R5 |>.step stE
  refine R.done (r := .ret (some (.int (c + 9 + c * 8 : Nat)))) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E5.release (b := 0) (i := 6)
  exact ⟨congrArg Value.int (by omega), Loads.of_all kF.all freshF nextF deadF⟩

/-- An integer that reads is a value of its type. -/
private theorem g_read_holds {m : Mem} {p : Value} {ty : IntTy} {n : Int} (h : m.read p (.int ty) = some (.int n)) :
    ty.holds n = true := by
  cases p with
  | ptr b off t =>
    simp only [Mem.read] at h
    split at h
    · simp only [Blk.get] at h
      obtain ⟨N, -, hN⟩ := Option.bind_eq_some_iff.1 h
      simp only [TbcCore.IntTy.ofBytes] at hN
      have key : ∀ v : Int, (if ty.holds v then some (Value.int v) else none) = some (.int n) → ty.holds n = true := by
        intro v hv
        by_cases hh : ty.holds v = true
        · rw [ite_eq_left hh] at hv; cases hv; exact hh
        · rw [ite_eq_right hh] at hv; cases hv
      exact key _ hN
    · cases h
  | _ => cases h

private theorem g_u64_lt {m : Mem} {p : Value} {n : Nat} (h : m.read p u64 = some (.int n)) : n < 2 ^ 64 := by
  have := g_read_holds h
  simp [TbcCore.IntTy.holds] at this
  omega

/-! ### Terminators -/

section Terms

variable {P : Program} {o : Oracle} {k : Nat} {f : Func} {m : Mem} {L : List Nat} {b i : Nat}

private theorem g_goto {l : Nat} (ht : (GF f L b i).term? = some (.goto l)) :
    P.step o (GS m k (GF f L b i)) = GS m k (GF f L l 0) := step_goto' ht

private theorem g_br {c : Operand} {yes no l : Nat} {n : Int} (ht : (GF f L b i).term? = some (.branch c yes no))
    (h : m.int (GF f L b i) c = .ok (m, n)) (hl : (if n = 0 then no else yes) = l) :
    P.step o (GS m k (GF f L b i)) = GS m k (GF f L l 0) := by
  rw [step_branch' ht h, hl]; rfl

private theorem g_ret {op : Operand} {v : Value} (ht : (GF f L b i).term? = some (.ret (some op)))
    (h : m.operand (GF f L b i) op = .ok (m, v)) :
    P.step o (GS m k (GF f L b i)) = { mem := m.release (GF f L b i), made := k, stack := [], status := .ret (some v) } :=
  step_ret' ht h

private theorem g_retn (ht : (GF f L b i).term? = some (.ret none)) :
    P.step o (GS m k (GF f L b i)) = { mem := m.release (GF f L b i), made := k, stack := [], status := .ret none } :=
  step_ret_none' ht

end Terms

/-- A block the frame keeps as in `mz`, after its return. -/
private theorem Env.relZ {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {z : Nat} (hz : z ∈ Z) (b i : Nat) :
    (m.release (GF f L b i)).blocks z = mz.blocks z := by
  rw [Mem.release_other _ _ (E.zap z hz), E.frz z hz]

/-! ## `std::span<std::byte>`, which `allocateBlock` makes of the block -/

/-- A function of one pointer that returns it: `std::__to_address<std::byte>`. -/
private theorem toAddrRaw_grow (q : Value) : Triple program __to_addressFn_6 (IdPre q) (ValPost q) := by
  intro orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : __to_addressFn_6.accepts [q] = true := by simp [Func.accepts, __to_addressFn_6, aq]
  let f := __to_addressFn_6
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  have stE := step_ret' (P := program) (o := orc) (k := k) (more := []) (fr := GF f (List.range' m.next f.locals.length) 0 0)
    rfl (E0.var (x := 0) rfl (.head _) rfl)
  refine (GReach.one stE).done (r := .ret (some q)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E0.release (b := 0) (i := 0)
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

private theorem toAddr_grow (q : Value) : Triple program to_addressFn_6 (IdPre q) (ValPost q) := by
  intro orc m vs k ⟨fresh, hvs, aq⟩
  subst hvs
  have acc : to_addressFn_6.accepts [q] = true := by simp [Func.accepts, to_addressFn_6, aq]
  let f := to_addressFn_6
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  obtain ⟨m1, s1, E1, n1⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 1) E0 rfl rfl
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 1)) rfl (g_ops1 (E1.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (toAddrRaw_grow q) ⟨E1.inv.fresh, rfl, aq⟩
  obtain ⟨rfl, ld2⟩ := valPost_val hp2
  obtain ⟨k2, m3, R3, E3, n3⟩ := g_backv (E1.loads ld2) rfl ha2 (x := 1) rfl rfl aq
  have stE := step_ret' (P := program) (o := orc) (k := k2) (more := []) (m := m3) (fr := GF f _ 0 2) rfl
    (E3.var (x := 1) rfl (.head _) rfl)
  refine ((GReach.one s1).trans R3 |>.step stE).done (r := .ret (some q)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E3.release (b := 0) (i := 2)
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

/-- What `std::span<std::byte>(data, count)` needs here: the slot, 16 bytes of a block below reached
only through its root, and a count, not 0, of bytes at a pointer into a live block. -/
private def ByteSpanPre (rb ro : Nat) (pb po n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0, .ptr pb po 0, .int n] ∧ m.Own rb ∧ ro + 16 ≤ (m.blocks rb).size ∧
    m.Own pb ∧ 0 < n ∧ n < 2 ^ 64

private theorem spanCtorByte_grow (rb ro pb po n : Nat) :
    Triple program spanFn_5 (ByteSpanPre rb ro pb po n) (SpanCtorPost (.ptr rb ro 0) (.ptr pb po 0) n) := by
  intro orc m vs k ⟨fresh, hvs, owr, fits, owp0, n0, nlt⟩
  subst hvs
  have rlt : rb < m.next := Nat.lt_of_not_le fun h => by have := fresh rb h; rw [owr.1] at this; cases this
  have plt : pb < m.next := Nat.lt_of_not_le fun h => by have := fresh pb h; rw [owp0.1] at this; cases this
  have acc : spanFn_5.accepts [.ptr rb ro 0, .ptr pb po 0, .int n] = true := by
    simp [Func.accepts, spanFn_5, MemTy.admits, IntTy.holds] <;> omega
  let f := spanFn_5
  let rs : List (Value × Nat) := [(.ptr rb ro 0, 16)]
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m rs (fun _ => False) [] [rb, pb] (m.allocLocals f.locals [.ptr rb ro 0, .ptr pb po 0, .int n]).1 _ _ _ :=
    ⟨E00.inv.weaken (by simp) (by simp), E00.nodup, E00.apart,
      fun z hz hm => by simp at hz hm; omega, fun z hz => by simp at hz; rw [enter_next]; omega,
      fun _ _ => rfl, E00.len, E00.loc⟩
  rw [enter_call k acc]
  -- `live 3`, `to_address(data)` into it.
  obtain ⟨m1, s1, E1, n1⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 3) E0 rfl rfl
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 1) (f := f)
    (dest := some (.var 3)) rfl (g_ops1 (E1.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (toAddr_grow (.ptr pb po 0)) ⟨E1.inv.fresh, rfl, rfl⟩
  obtain ⟨rfl, ld2⟩ := valPost_val hp2
  obtain ⟨k2, m3, R3, E3, n3⟩ := g_backv (E1.loads ld2) rfl ha2 (x := 3) rfl rfl rfl
  -- The data and the count into the slot.
  obtain ⟨m4, s4, E4, ow4, sz4, -, rd4, -, -, n4⟩ := g_store_out (P := program) (o := orc) (k := k2) (b := 0) (i := 2)
    (q := .ptr rb ro 0) (n := 16) (pb := rb) (po := ro) E3 rfl rfl (.head _) rfl (E3.inv.keeps.owned rb rlt id owr) rlt
    (by rw [(E3.inv.keeps.root rb _ rlt id owr.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use (E3.var (x := 3) rfl (.head _) rfl)) rfl (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨m5, s5, E5, ow5, sz5, -, rd5, dis5, -, n5⟩ := g_store_out (P := program) (o := orc) (k := k2) (b := 0) (i := 3)
    (q := .ptr rb ro 0) (n := 16) (pb := rb) (po := ro) (off := 8) (ty := u64) E4 rfl rfl (.head _) rfl ow4 rlt
    (by rw [sz4, (E3.inv.keeps.root rb _ rlt id owr.root).2.1]; simp [MemTy.width]; omega)
    (rvalue_use (E4.var (x := 2) rfl (.head _) rfl)) (g_u64 nlt) (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have rd5' : m5.read (.ptr rb (ro + 0) 0) .ptr = some (.ptr pb po 0) := by
    rw [dis5 _ _ _ (Or.inl (by simp [MemTy.width]))]; exact rd4
  -- `count == 0`, false.
  obtain ⟨m6, s6, E6, n6⟩ := g_live (P := program) (o := orc) (k := k2) (b := 0) (i := 4) (x := 4) E5 rfl rfl
  obtain ⟨m7, R7, E7, n7⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 5) (x := 5) E6 rfl rfl rfl
    (fun m' E => rvalue_cast_eq (int_const 0) rfl) (g_u64 (n := 0) (by omega))
  obtain ⟨m8, R8, E8, n8⟩ := g_live_assign (P := program) (o := orc) (k := k2) (b := 0) (i := 7) (x := 6) E7 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 2) rfl (.head _) rfl) (E.int (x := 5) rfl (.head _) rfl)
      (VecInt.eq_eval (a := n) (b := 0) nlt (by omega))) (by split <;> rfl)
  have s9 := g_br (P := program) (o := orc) (k := k2) (m := m8) (f := f) (b := 0) (i := 9) (l := 6) rfl
    (E8.int (x := 6) rfl (.head _) rfl) (by simp [show n ≠ 0 by omega])
  -- Block 6: `to_address(data) != nullptr`, true.
  obtain ⟨m10, s10, E10, n10⟩ := g_live (P := program) (o := orc) (k := k2) (b := 6) (i := 0) (x := 7) E8 rfl rfl
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := g_call (P := program) (o := orc) (k := k2) (b := 6) (i := 1) (f := f)
    (dest := some (.var 7)) rfl (g_ops1 (E10.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (toAddr_grow (.ptr pb po 0)) ⟨E10.inv.fresh, rfl, rfl⟩
  obtain ⟨rfl, ld11⟩ := valPost_val hp11
  obtain ⟨k12, m12, R12, E12, n12⟩ := g_backv (E10.loads ld11) rfl ha11 (x := 7) rfl rfl rfl
  have owp : m12.Own pb := E12.inv.keeps.owned pb plt id owp0
  have al11 : (m11.blocks pb).alive = true := by rw [← E12.frz pb (by simp)]; exact owp.1
  obtain ⟨m13, R13, E13, n13⟩ := g_live_assign (P := program) (o := orc) (k := k12) (b := 6) (i := 2) (x := 8)
    (v := .int 1) E12 rfl rfl rfl
    (fun m' E => rvalue_ptrcmp' (E.var (x := 7) rfl (.head _) rfl) operand_null
      (by simp [Mem.ptrCmp, Mem.ptrEq, E.frz pb (by simp), al11])) rfl
  have s14 := g_br (P := program) (o := orc) (k := k12) (m := m13) (f := f) (b := 6) (i := 4) (l := 3) rfl
    (E13.int (x := 8) rfl (.head _) rfl) rfl
  -- Block 3: `true`; block 5: its cast, and the return.
  obtain ⟨m15, s15, E15, n15⟩ := g_assign (P := program) (o := orc) (k := k12) (f := f) (b := 3) (i := 0) (x := 4)
    (v := .int 1) E13 rfl rfl rfl rvalue_const rfl
  obtain ⟨m17, R17, E17, n17⟩ := g_live_assign (P := program) (o := orc) (k := k12) (b := 5) (i := 0) (x := 9)
    (v := .int 1) E15 rfl rfl rfl (fun m' E => rvalue_cast_eq (E.int (x := 4) rfl (.head _) rfl) rfl) rfl
  have s18 := g_br (P := program) (o := orc) (k := k12) (m := m17) (f := f) (b := 5) (i := 2) (l := 2) rfl
    (E17.int (x := 9) rfl (.head _) rfl) rfl
  have R := (((((((((((((GReach.one s1).trans R3).step s4).step s5).step s6).trans R7).trans R8).step s9).step s10).trans
    R12).trans R13).step s14).step s15).step (g_goto (l := 5) rfl) |>.trans R17 |>.step s18 |>.step (g_retn rfl)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E17.release (b := 2) (i := 0)
  have bF := E17.relZ (z := rb) (by simp) 2 0
  have b10 := E10.frz rb (by simp)
  have rdF : ∀ o' ty, (m17.release (GF f _ 2 0)).read (.ptr rb o' 0) ty = m5.read (.ptr rb o' 0) ty := fun o' ty => by
    rw [read_of_block_eq bF, ld11.read rb o' 0 ty (by have := E10.zlt rb (by simp); omega), read_of_block_eq b10]
  refine ⟨by rw [rdF]; exact rd5', by rw [Value.shift, rdF]; exact rd5, kF.single,
    TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned rb rlt id owr).root ro, freshF, nextF, deadF⟩


private theorem spanOverByte_grow (rb ro pb po n : Nat) :
    Triple program spanOverFn_5 (ByteSpanPre rb ro pb po n) (SpanCtorPost (.ptr rb ro 0) (.ptr pb po 0) n) := by
  intro orc m vs k ⟨fresh, hvs, owr, fits, owp0, n0, nlt⟩
  subst hvs
  have rlt : rb < m.next := Nat.lt_of_not_le fun h => by have := fresh rb h; rw [owr.1] at this; cases this
  have plt : pb < m.next := Nat.lt_of_not_le fun h => by have := fresh pb h; rw [owp0.1] at this; cases this
  have acc : spanOverFn_5.accepts [.ptr rb ro 0, .ptr pb po 0, .int n] = true := by
    simp [Func.accepts, spanOverFn_5, MemTy.admits, IntTy.holds] <;> omega
  let f := spanOverFn_5
  let rs : List (Value × Nat) := [(.ptr rb ro 0, 16)]
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m rs (fun _ => False) [] [] (m.allocLocals f.locals [.ptr rb ro 0, .ptr pb po 0, .int n]).1 _ _ _ :=
    ⟨E00.inv.weaken (by simp) (by simp), E00.nodup, E00.apart, E00.zap, E00.zlt, E00.frz, E00.len, E00.loc⟩
  rw [enter_call k acc]
  have lowE := fun b' (lt : b' < m.next) => enter_low (f := f) (vs := [.ptr rb ro 0, .ptr pb po 0, .int n]) lt
  obtain ⟨n1, r1, m1, hp1, ha1⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 0) (f := f)
    (dest := none) rfl (g_ops3 (E0.var (x := 0) rfl (.head _) rfl) (E0.var (x := 1) rfl (.head _) rfl)
      (E0.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (spanCtorByte_grow rb ro pb po n)
    ⟨E0.inv.fresh, rfl, Mem.Own.of_block_eq (lowE rb rlt) owr, by rw [lowE rb rlt]; exact fits,
      Mem.Own.of_block_eq (lowE pb plt) owp0, n0, nlt⟩
  rcases r1 with ((_ | _) | _ | _) <;> try exact hp1.elim
  obtain ⟨rp1, rn1, W⟩ := hp1
  obtain ⟨k1, R1⟩ := g_back rfl ha1
  have E1 := E0.keeps W.keeps W.fresh W.dead W.next (Or.inr ⟨16, .head _, Nat.le_refl _⟩)
    (fun pb' po pt e x cs hx hl => by
      cases e
      have := (E0.below hl).1
      omega)
  refine (R1.step (g_retn rfl)).done (r := .ret none) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E1.release (b := 0) (i := 1)
  have bF : (m1.release (GF f _ 0 1)).blocks rb = m1.blocks rb :=
    Mem.release_other _ _ fun h => by have := (E1.inv.above rb (List.mem_append_right _ h)); omega
  exact ⟨(read_of_block_eq bF ro 0 .ptr).trans rp1, (read_of_block_eq bF (ro + 8) 0 u64).trans rn1, kF.single,
    TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (kF.owned rb rlt id owr).root ro, freshF, nextF, deadF⟩

/-- What a function of a span, by reference, needs here: `this` 16 bytes of a block below reached only
through its root, its count `n` at `+8`. -/
private def ByteSpanAt (rb ro : Nat) (n : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0] ∧ m.Own rb ∧ m.read (.ptr rb (ro + 8) 0) u64 = some (.int n)

private theorem spanSizeByte_grow (rb ro n : Nat) : Triple program sizeFn_6 (ByteSpanAt rb ro n) (ValPost (.int n)) := by
  intro orc m vs k ⟨fresh, hvs, owr, rd⟩
  subst hvs
  have rlt : rb < m.next := Nat.lt_of_not_le fun h => by have := fresh rb h; rw [owr.1] at this; cases this
  have acc : sizeFn_6.accepts [.ptr rb ro 0] = true := by simp [Func.accepts, sizeFn_6, MemTy.admits]
  let f := sizeFn_6
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  have lowE := fun b' (lt : b' < m.next) => enter_low (f := f) (vs := [.ptr rb ro 0]) lt
  have stE := g_ret (P := program) (o := orc) (k := k) (b := 0) (i := 0) rfl
    (E0.at (r := 0) rfl (.head _) rfl (Mem.Own.of_block_eq (lowE rb rlt) owr) (by rw [read_of_block_eq (lowE rb rlt)]; exact rd))
  refine (GReach.one stE).done (r := .ret (some (.int n))) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E0.release (b := 0) (i := 0)
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

/-- What `std::span<std::byte>::operator[](i)` needs here: `this` a span of `n` bytes at `pb`, `po`, of a
block reached only through its root, and an index below `n`. -/
private def ByteIndexPre (rb ro pb po n i : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0, .int i] ∧ m.Own rb ∧ m.read (.ptr rb ro 0) .ptr = some (.ptr pb po 0) ∧
    m.read (.ptr rb (ro + 8) 0) u64 = some (.int n) ∧ m.Own pb ∧ po + n ≤ (m.blocks pb).size ∧ i < n

private theorem indexByte_grow (rb ro pb po n i : Nat) :
    Triple program operator__Fn_4 (ByteIndexPre rb ro pb po n i) (ValPost (.ptr pb (po + i) 0)) := by
  intro orc m vs k ⟨fresh, hvs, owr, rp, rn, owp, fitp, il⟩
  subst hvs
  have rlt : rb < m.next := Nat.lt_of_not_le fun h => by have := fresh rb h; rw [owr.1] at this; cases this
  have plt : pb < m.next := Nat.lt_of_not_le fun h => by have := fresh pb h; rw [owp.1] at this; cases this
  have nlt : n < 2 ^ 64 := g_u64_lt rn
  have acc : operator__Fn_4.accepts [.ptr rb ro 0, .int i] = true := by
    simp [Func.accepts, operator__Fn_4, MemTy.admits, IntTy.holds] <;> omega
  let f := operator__Fn_4
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m [] (fun _ => False) [] [rb, pb] (m.allocLocals f.locals [.ptr rb ro 0, .int i]).1 _ _ _ :=
    ⟨E00.inv, E00.nodup, E00.apart, fun z hz hm => by simp at hz hm; omega,
      fun z hz => by simp at hz; rw [enter_next]; omega, fun _ _ => rfl, E00.len, E00.loc⟩
  rw [enter_call k acc]
  have lowE := fun b' (lt : b' < m.next) => enter_low (f := f) (vs := [.ptr rb ro 0, .int i]) lt
  obtain ⟨m2, R2, E2, n2⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl rfl
    (fun m' E => rvalue_use (E.var (x := 1) rfl (.head _) rfl)) (g_u64 (n := i) (by omega))
  obtain ⟨m3, s3, E3, n3⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 3) E2 rfl rfl
  have own3 : m3.Own rb := E3.inv.keeps.owned rb rlt id owr
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 3) (f := f)
    (dest := some (.var 3)) rfl (g_ops1 (E3.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (spanSizeByte_grow rb ro n)
    ⟨E3.inv.fresh, rfl, own3, by rw [E3.inv.keeps.read rb _ 0 _ rlt id (by simp)]; exact rn⟩
  obtain ⟨rfl, ld4⟩ := valPost_val hp4
  obtain ⟨k4, m5, R5, E5, n5⟩ := g_backv (E3.loads ld4) rfl ha4 (x := 3) rfl rfl (g_u64 nlt)
  obtain ⟨m6, R6, E6, n6⟩ := g_live_assign (P := program) (o := orc) (k := k4) (b := 0) (i := 4) (x := 4) (v := .int 1)
    E5 rfl rfl rfl (fun m' E => rvalue_binop' (E.int (x := 2) rfl (.head _) rfl) (E.int (x := 3) rfl (.head _) rfl)
      (by rw [VecInt.lt_eval (by omega) nlt, ite_eq_left il])) rfl
  obtain ⟨m7, R7, E7, n7⟩ := g_live_assign (P := program) (o := orc) (k := k4) (b := 0) (i := 6) (x := 5) (v := .int 1)
    E6 rfl rfl rfl (fun m' E => rvalue_cast_eq (E.int (x := 4) rfl (.head _) rfl) rfl) rfl
  have s8 := g_br (P := program) (o := orc) (k := k4) (b := 0) (i := 8) (l := 2) rfl (E7.int (x := 5) rfl (.head _) rfl) rfl
  -- The reads of the span and its block, as on entry.
  have rdK : ∀ (mm mz : Mem) (L : List Nat) σ, Env f m [] (fun _ => False) [] [rb, pb] mz mm L σ →
      mm.read (.ptr rb ro 0) .ptr = some (.ptr pb po 0) ∧ (mm.blocks pb).alive = true ∧ po + n ≤ (mm.blocks pb).size ∧
        mm.Own rb := fun mm mz L σ E => by
    have K := E.inv.keeps
    exact ⟨by rw [K.read rb _ 0 _ rlt id (by simp)]; exact rp, (K.owned pb plt id owp).1,
      by rw [(K.root pb _ plt id owp.root).2.1]; exact fitp, K.owned rb rlt id owr⟩
  obtain ⟨m9, R9, E9, n9⟩ := g_live_assign (P := program) (o := orc) (k := k4) (b := 2) (i := 0) (x := 6)
    (v := .ptr pb (po + i) 0) E7 rfl rfl rfl (fun m' E => by
      obtain ⟨r1, al, ft, ow⟩ := rdK _ _ _ _ E
      exact rvalue_offset' (E.at (r := 0) rfl (.head _) rfl ow (by simpa using r1)) (E.int (x := 1) rfl (.head _) rfl)
        (offset_in i al (by omega))) rfl
  refine ((((R2.step s3).trans R5).trans R6).trans R7 |>.step s8 |>.trans R9 |>.step
    (g_ret rfl (E9.var (x := 6) rfl (.head _) rfl))).done (r := .ret (some (.ptr pb (po + i) 0))) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E9.release (b := 2) (i := 2)
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

/-- A call that allocated `hb`, as `allocateBytes` does, and changed nothing below it: the frame keeps
`hb` alive with its locals. -/
private theorem Env.alloc {f : Func} {m0 m mz m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} {n hb : Nat} (E : Env f m0 rs own H Z mz m L σ)
    (al : TbcHeap.Lowered.BoxInt.Alloc m m' n (.ptr hb 0 0)) :
    Env f m0 rs own (hb :: H) Z m' m' L σ ∧ m.next ≤ hb ∧ hb < m'.next ∧ m'.blocks hb = Blk.fresh .heap n := by
  rcases al.result with ⟨e, -⟩ | ⟨hb', le, e, blk, dead⟩
  · cases e
  cases e
  have hblt : hb < m'.next := Nat.lt_of_not_le fun h' => by have := al.fresh hb h'; rw [blk] at this; cases this
  have nx := al.next
  have I : Inv rs own m0 m' ((hb :: H) ++ L) := by
    refine ⟨al.fresh, fun b le' alv => ?_, E.inv.keeps.trans (KeepsOut.of_eq fun b lt => al.low b (by have := E.inv.next; omega)),
      by have := E.inv.next; omega, fun b hb'' => ?_, fun b hb'' => ?_⟩
    · by_cases lt : b < m.next
      · rw [al.low b lt] at alv; exact List.mem_cons_of_mem _ (E.inv.conf b le' alv)
      · by_cases e : b = hb
        · exact e ▸ List.mem_cons_self
        · rw [dead b (by omega) e] at alv; cases alv
    · rcases List.mem_cons.1 hb'' with rfl | hl
      · have := E.inv.next; omega
      · exact E.inv.above b hl
    · rcases List.mem_cons.1 hb'' with rfl | hl
      · exact hblt
      · have := E.inv.below b hl; omega
  refine ⟨⟨I, E.nodup, fun h hh => ?_, E.zap, fun z hz => by have := E.zlt z hz; omega, fun _ _ => rfl, E.len,
    fun x cs hx => ?_⟩, le, hblt, blk⟩
  · rcases List.mem_cons.1 hh with rfl | hh'
    · intro hm; have := E.inv.below _ (List.mem_append_right _ hm); omega
    · exact E.apart h hh'
  · obtain ⟨bx, t, hl, ht, ow, sz, rd⟩ := E.loc x cs hx
    have e := al.low bx (E.below hl).2
    exact ⟨bx, t, hl, ht, Mem.Own.of_block_eq e ow, by rw [e]; exact sz, fun c hc => by rw [read_of_block_eq e]; exact rd c hc⟩


/-- More objects the frame may write. -/
private theorem Env.widen {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {rs' : List (Value × Nat)} {own' : Nat → Prop}
    (hr : ∀ r ∈ rs, ∃ n', (r.1, n') ∈ rs' ∧ r.2 ≤ n') (ho : ∀ b, own b → own' b) : Env f m0 rs' own' H Z mz m L σ :=
  ⟨E.inv.weaken hr ho, E.nodup, E.apart, E.zap, E.zlt, E.frz, E.len, E.loc⟩

/-- One more block kept as it is now, none of the frame's locals. -/
private theorem Env.track {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H [] mz m L σ) {z : Nat} (hz : z ∉ L) (lt : z < m.next) :
    Env f m0 rs own H [z] m m L σ :=
  ⟨E.inv, E.nodup, E.apart, fun z' h => by rcases List.mem_singleton.1 h with rfl; exact hz,
    fun z' h => by rcases List.mem_singleton.1 h with rfl; exact lt, fun _ _ => rfl, E.len, E.loc⟩

/-- The return of a frame that allocated `hb`, from what it keeps. -/
private theorem Env.release1 {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {Z L : List Nat}
    {σ : Nat → Option Cells} {hb : Nat} (E : Env f m0 rs own [hb] Z mz m L σ) (b i : Nat) :
    KeepsOut m0.next m0 (m.release (GF f L b i)) rs own ∧ (m.release (GF f L b i)).Fresh ∧
      (∀ b', m0.next ≤ b' → b' ≠ hb → ((m.release (GF f L b i)).blocks b').alive = false) ∧
      m0.next ≤ (m.release (GF f L b i)).next ∧ (m.release (GF f L b i)).blocks hb = m.blocks hb :=
  E.inv.release_but rfl (E.apart hb (List.mem_singleton_self _))

/-- A call that wrote only the object local `x`, whose cells are now `cs'`. -/
private theorem Env.wrote {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {m' : Mem} {x bx n : Nat} {t : LocalTy} {cs : Cells}
    (hl : L[x]? = some bx) (ht : f.locals[x]? = some t) (hx : σ x = some cs) (W : Writes m m' (.ptr bx 0 0) n)
    (cs' : Cells) (rd : ∀ c ∈ cs', m'.read (.ptr bx c.1 0) c.2.1 = some c.2.2) :
    Env f m0 rs own H Z m' m' L (upd σ x (some cs')) := by
  obtain ⟨ow, sz⟩ : m.Own bx ∧ (m.blocks bx).size = t.size := by
    obtain ⟨b', t', hl', ht', ow, sz, -⟩ := E.loc x cs hx
    rw [hl] at hl'; cases hl'
    rw [ht] at ht'; cases ht'
    exact ⟨ow, sz⟩
  have hb := E.below hl
  have E2 := (E.drop x).keeps W.keeps W.fresh W.dead W.next (Or.inl fun _ _ _ e => by cases e; exact hb.1)
    (fun pb' po pt e y cs'' hy h => by
      cases e
      simp only [upd] at hy
      split at hy
      · cases hy
      · rename_i ne
        exact nd_ne E.nodup h hl ne rfl)
  refine (E2.set hl ht (W.keeps.own bx hb.2 ow) (by rw [(W.keeps.root bx _ hb.2 ow.root).2.1, sz]) cs' rd).weaken
    fun y cs'' hy => ⟨cs'', ?_, fun _ h => h⟩
  simp only [upd] at hy ⊢
  split at hy <;> simp_all


/-- A tracked local's block: reached only through its root, of the local's size. -/
private theorem Env.ownsz {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {x bx : Nat} {cs : Cells} {t : LocalTy}
    (hx : σ x = some cs) (hl : L[x]? = some bx) (ht : f.locals[x]? = some t) :
    m.Own bx ∧ (m.blocks bx).size = t.size := by
  obtain ⟨b', t', hl', ht', ow, sz, -⟩ := E.loc x cs hx
  rw [hl] at hl'; cases hl'
  rw [ht] at ht'; cases ht'
  exact ⟨ow, sz⟩

/-- A block below the frame, after its return. -/
private theorem Env.relLow {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {b : Nat} (lt : b < m0.next) (bk i : Nat) :
    (m.release (GF f L bk i)).blocks b = m.blocks b :=
  release_low (fun b' h => E.inv.above b' (List.mem_append_right _ h)) lt

private theorem g_div_eval {a : Nat} (ha : a < 2 ^ 64) :
    TbcCore.BinOp.eval .div ⟨64, false⟩ a 8 = .ok ((a / 8 : Nat) : Int) := by
  have e1 : (a : Int) % 2 ^ 64 = a := Int.emod_eq_of_lt (by omega) (by omega)
  have e2 : (8 : Int) % 2 ^ 64 = 8 := by decide
  simp only [TbcCore.BinOp.eval, TbcCore.IntTy.divide, TbcCore.IntTy.wrap, Bool.false_eq_true, ite_false, e1, e2]
  rw [ite_eq_right (by decide), ite_eq_right (by simp), Int.tdiv_eq_ediv_of_nonneg (by omega)]
  congr 1
  omega

/-- What `allocateBlock(memory, capacity)` needs: the result's slot, 16 bytes of a block below reached
only through its root, the allocator, and a capacity `rehash` takes. -/
private def ABlockPre (rb ro : Nat) (q : Value) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr rb ro 0, q, .int c] ∧ m.Own rb ∧ ro + 16 ≤ (m.blocks rb).size ∧ MemTy.ptr.admits q = true ∧
    CapOk c

/-- It writes into the slot a heap block of `9 * (capacity + 1)` bytes, reached only through its root, and
the place of its entries, and changes nothing else below the call; the block is the only one alive from
`m.next` on. When `malloc` gives null, `std::bad_alloc`, and it only loads; `CapOk` keeps the block within
`PTRDIFF_MAX` bytes, so an oracle that `Grants` gives it. -/
private def ABlockPost (rb ro c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => ∃ hb, m.next ≤ hb ∧ hb < m'.next ∧ m'.Own hb ∧ (m'.blocks hb).kind = .heap ∧
      (m'.blocks hb).size = 9 * (c + 1) ∧ 9 * (c + 1) ≤ ptrdiffMax ∧
      m'.read (.ptr rb ro 0) .ptr = some (.ptr hb 0 0) ∧ m'.read (.ptr rb (ro + 8) 0) .ptr = some (.ptr hb (c + 9) 0) ∧
      Keeps m.next m m' (.ptr rb ro 0) 16 ∧ m'.Fresh ∧ (∀ b, m.next ≤ b → b ≠ hb → (m'.blocks b).alive = false) ∧
      m.next ≤ m'.next
  | .unwind e, m' => e = "std::bad_alloc" ∧ Loads m m'
  | _, _ => False

private theorem allocateBlock_grow (rb ro : Nat) (q : Value) (c : Nat) :
    TripleO program allocateBlockFn (ABlockPre rb ro q c) (fun o m vs r m' => ABlockPost rb ro c m vs r m' ∧ (9 * (c + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, owr, fits, aq, hc⟩
  subst hvs
  have hcl := hc.2
  have c7 : 7 ≤ c := by
    obtain ⟨j, hj⟩ := hc.1
    have e : 2 ^ (j + 3) = 2 ^ j * 8 := by rw [Nat.pow_add]
    have := Nat.two_pow_pos j; omega
  have rlt : rb < m.next := Nat.lt_of_not_le fun h => by have := fresh rb h; rw [owr.1] at this; cases this
  have acc : allocateBlockFn.accepts [.ptr rb ro 0, q, .int c] = true := by
    simp only [Func.accepts, allocateBlockFn, List.length_cons, List.length_nil, List.zip_cons_cons, List.zip_nil_right,
      List.all_cons, List.all_nil, aq]
    simp [MemTy.admits, IntTy.holds] <;> omega
  let f := allocateBlockFn
  have hlen : f.locals.length = 18 := rfl
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  -- Block 0: `capacity > (SIZE_MAX - entriesOffset(capacity)) / sizeof(Entry)`, false.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 3) E0 rfl rfl rfl
    (fun m' E => rvalue_use (E.var (x := 2) rfl (.head _) rfl)) (g_u64 (n := c) (by omega))
  obtain ⟨m2, s2, E2, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 4) E1 rfl rfl
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 3) (f := f)
    (dest := some (.var 4)) rfl (g_ops1 (E2.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (grow_entriesOffset_correct c hc) ⟨E2.inv.fresh, rfl⟩
  obtain ⟨rfl, ld3⟩ := valPost_val hp3
  obtain ⟨k3, m4, R4, E4, -⟩ := g_backv (E2.loads ld3) rfl ha3 (x := 4) rfl rfl (g_u64 (n := c + 9) (by omega))
  obtain ⟨m5, R5, E5, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 0) (i := 4) (x := 5) E4 rfl rfl rfl
    (fun m' E => rvalue_binop' (int_const 18446744073709551615) (E.int (x := 4) rfl (.head _) rfl)
      (VecInt.sub_eval (a := 18446744073709551615) (b := c + 9) (by decide) (by omega)))
    (g_u64 (n := 18446744073709551615 - (c + 9)) (by omega))
  obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 0) (i := 6) (x := 6) E5 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.int (x := 5) rfl (.head _) rfl) (int_const 8) (g_div_eval (by omega)))
    (g_u64 (n := (18446744073709551615 - (c + 9)) / 8) (by omega))
  obtain ⟨m7, R7, E7, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 0) (i := 8) (x := 7) (v := .int 0)
    E6 rfl rfl rfl (fun m' E => rvalue_binop' (E.int (x := 6) rfl (.head _) rfl) (E.int (x := 3) rfl (.head _) rfl)
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_right (by omega)])) rfl
  have s8 := g_br (P := program) (o := orc) (k := k3) (b := 0) (i := 10) (l := 2) rfl (E7.int (x := 7) rfl (.head _) rfl) rfl
  -- Block 2: `allocateBytes(memory, blockBytes(capacity), block_alignment)`.
  obtain ⟨m9, s9, E9, -⟩ := g_live (P := program) (o := orc) (k := k3) (b := 2) (i := 0) (x := 8) E7 rfl rfl
  obtain ⟨m10, R10, E10, -⟩ := g_live_assign (P := program) (o := orc) (k := k3) (b := 2) (i := 1) (x := 9) E9 rfl rfl rfl
    (fun m' E => rvalue_use (E.var (x := 1) rfl (.head _) rfl)) aq
  obtain ⟨m11, s11, E11, -⟩ := g_live (P := program) (o := orc) (k := k3) (b := 2) (i := 3) (x := 10) E10 rfl rfl
  obtain ⟨n12, r12, m12, hp12, ha12⟩ := g_call (P := program) (o := orc) (k := k3) (b := 2) (i := 4) (f := f)
    (dest := some (.var 10)) rfl (g_ops1 (E11.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (grow_blockBytes_correct c hc) ⟨E11.inv.fresh, rfl⟩
  obtain ⟨rfl, ld12⟩ := valPost_val hp12
  obtain ⟨k12, m13, R13, E13, -⟩ := g_backv (E11.loads ld12) rfl ha12 (x := 10) rfl rfl
    (g_u64 (n := 9 * (c + 1)) (by omega))
  have specB := fun q n a =>
    TbcHeap.Lowered.BoxInt.allocateBytes_oracle program (by decide +kernel) (by decide +kernel) q n a
  obtain ⟨n14, r14, m14, ⟨hp14, granted⟩, ha14⟩ := g_call_oracle (P := program) (o := orc) (k := k12) (b := 2) (i := 5) (f := f)
    (dest := some (.var 8)) rfl (g_ops3 (E13.var (x := 9) rfl (.head _) rfl) (E13.var (x := 10) rfl (.head _) rfl)
      (operand_const 8))
    (by decide +kernel) (specB q (9 * (c + 1) : Nat) 8) ⟨E13.inv.fresh, rfl, aq, by omega, by omega, by decide, by decide⟩
  match r14, hp14, ha14 with
  | .ret none, hp14, _ => exact hp14.elim
  | .trap, hp14, _ => exact hp14.elim
  | .unwind e14, hp14, ha14 =>
    -- `malloc` gave null: `std::bad_alloc` unwinds out.
    obtain ⟨rfl, al⟩ := hp14
    have d14 : m14.DeadFrom m13.next := by
      rcases al.result with ⟨-, d⟩ | ⟨_, _, e, _⟩
      · exact d
      · cases e
    have E14 := E13.keeps (Keeps.of_blocks (p := .null) (n := 0) al.low) al.fresh d14 al.next
      (Or.inl fun _ _ _ e => by cases e) fun _ _ _ e => by cases e
    have hU := ha14.unwind_eq
    rw [unwindInto_out (by rfl)] at hU
    have R := R1.step s2 |>.trans R4 |>.trans R5 |>.trans R6 |>.trans R7 |>.step s8 |>.step s9 |>.trans R10 |>.step s11
      |>.trans R13 |>.trans (⟨n14, hU⟩ : GReach program orc _ _)
    refine R.done (post := fun r m' => ABlockPost rb ro c m _ r m' ∧ (9 * (c + 1) ≤ ptrdiffMax → Granted orc r)) (r := .unwind "std::bad_alloc") ⟨rfl, rfl⟩ ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E14.release (b := 2) (i := 5)
    exact ⟨⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩,
      fun hc => granted (by show ((9 * (c + 1) : Nat) : Int).toNat ≤ ptrdiffMax; exact hc)⟩
  | .ret (some v14), hp14, ha14 =>
  obtain ⟨al, nn⟩ := hp14
  obtain ⟨hb, rfl⟩ : ∃ hb, v14 = .ptr hb 0 0 := by
    rcases al.result with ⟨e, -⟩ | ⟨hb, -, e, -⟩
    · exact absurd e nn
    · exact ⟨hb, e⟩
  have small := al.small nn
  obtain ⟨E14, le14, lt14, blk14⟩ := E13.alloc al
  have ow14 : m14.Own hb := ⟨by rw [blk14]; rfl, by rw [blk14]; rfl⟩
  have E14 := E14.track (z := hb) (E14.apart hb (by simp)) lt14
  obtain ⟨k15, m15, R15, E15, n15⟩ := g_backv E14 rfl ha14 (x := 8) rfl rfl rfl
  -- `&spanOver(block, blockBytes(capacity))[entriesOffset(capacity)]`.
  obtain ⟨m16, s16, E16, -⟩ := g_live (P := program) (o := orc) (k := k15) (b := 2) (i := 6) (x := 11) E15 rfl rfl
  obtain ⟨m17, s17, E17, -⟩ := g_live (P := program) (o := orc) (k := k15) (b := 2) (i := 7) (x := 12) E16 rfl rfl
  obtain ⟨m18, R18, E18, -⟩ := g_live_assign (P := program) (o := orc) (k := k15) (b := 2) (i := 8) (x := 13)
    (v := .ptr m16.next 0 0) E17 rfl rfl rfl (fun m' E => rvalue_use (g_addr (by simp [hlen]))) rfl
  -- What the block is, through the calls that follow.
  have HB : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env f m [] (fun _ => False) [hb] [hb] mz' mm L' σ' →
      mz'.Own hb ∧ (mz'.blocks hb).kind = .heap ∧ (mz'.blocks hb).size = 9 * (c + 1) →
      mm.Own hb ∧ (mm.blocks hb).kind = .heap ∧ (mm.blocks hb).size = 9 * (c + 1) := fun E' ⟨o, kd, sz⟩ => by
    have e := E'.frz hb (by simp)
    exact ⟨Mem.Own.of_block_eq e o, by rw [e]; exact kd, by rw [e]; exact sz⟩
  have hb14 : m14.Own hb ∧ (m14.blocks hb).kind = .heap ∧ (m14.blocks hb).size = 9 * (c + 1) := by
    exact ⟨⟨by rw [blk14]; rfl, by rw [blk14]; rfl⟩, by rw [blk14]; rfl, by rw [blk14]; simp [Blk.fresh]; omega⟩
  obtain ⟨m19, R19, E19, -⟩ := g_live_assign (P := program) (o := orc) (k := k15) (b := 2) (i := 10) (x := 14)
    (v := .ptr hb 0 0) E18 rfl rfl rfl (fun m' E => rvalue_use (E.var (x := 8) rfl (.head _) rfl)) rfl
  obtain ⟨m20, s20, E20, -⟩ := g_live (P := program) (o := orc) (k := k15) (b := 2) (i := 12) (x := 15) E19 rfl rfl
  obtain ⟨n21, r21, m21, hp21, ha21⟩ := g_call (P := program) (o := orc) (k := k15) (b := 2) (i := 13) (f := f)
    (dest := some (.var 15)) rfl (g_ops1 (E20.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (grow_blockBytes_correct c hc) ⟨E20.inv.fresh, rfl⟩
  obtain ⟨rfl, ld21⟩ := valPost_val hp21
  have hb20 := HB E20 hb14
  obtain ⟨k21, m22, R22, E22, -⟩ := g_backv (E20.loads ld21) rfl ha21 (x := 15) rfl rfl
    (g_u64 (n := 9 * (c + 1)) (by omega))
  have hb22 : m22.Own hb ∧ (m22.blocks hb).kind = .heap ∧ (m22.blocks hb).size = 9 * (c + 1) := by
    have lt := E20.zlt hb (by simp)
    exact HB E22 ⟨ld21.own hb lt hb20.1, by rw [ld21.kind hb lt]; exact hb20.2.1,
      by rw [(ld21.root hb _ lt hb20.1.root).2.1]; exact hb20.2.2⟩
  obtain ⟨o12, z12⟩ := E22.ownsz (x := 12) (bx := m16.next) rfl (by simp [hlen]) rfl
  have b12 := E22.below (x := 12) (bx := m16.next) (by simp [hlen])
  obtain ⟨n23, r23, m23, hp23, ha23⟩ := g_call (P := program) (o := orc) (k := k21) (b := 2) (i := 14) (f := f)
    (dest := none) rfl (g_ops3 (E22.var (x := 13) rfl (.head _) rfl) (E22.var (x := 14) rfl (.head _) rfl)
      (E22.var (x := 15) rfl (.head _) rfl))
    (by decide +kernel) (spanOverByte_grow m16.next 0 hb 0 (9 * (c + 1)))
    ⟨E22.inv.fresh, rfl, o12, by rw [z12]; decide, hb22.1, by omega, by omega⟩
  rcases r23 with ((_ | _) | _ | _) <;> try exact hp23.elim
  obtain ⟨rp23, rn23, W23⟩ := hp23
  obtain ⟨k23, R23⟩ := g_back rfl ha23
  have hb23 : m23.Own hb ∧ (m23.blocks hb).kind = .heap ∧ (m23.blocks hb).size = 9 * (c + 1) := by
    have lt := E22.zlt hb (by simp)
    exact ⟨W23.keeps.own hb lt hb22.1, by rw [W23.keeps.kind hb lt]; exact hb22.2.1,
      by rw [(W23.keeps.root hb _ lt hb22.1.root).2.1]; exact hb22.2.2⟩
  have E23 := E22.wrote (x := 12) (by simp [hlen]) rfl rfl W23 [(0, .ptr, .ptr hb 0 0), (8, u64, .int (9 * (c + 1) : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp23; exact rn23)
  -- `entriesOffset(capacity)`, and the place of the entries.
  obtain ⟨m24, s24, E24, -⟩ := g_live (P := program) (o := orc) (k := k23) (b := 2) (i := 15) (x := 16) E23 rfl rfl
  obtain ⟨n25, r25, m25, hp25, ha25⟩ := g_call (P := program) (o := orc) (k := k23) (b := 2) (i := 16) (f := f)
    (dest := some (.var 16)) rfl (g_ops1 (E24.var (x := 2) rfl (.head _) rfl))
    (by decide +kernel) (grow_entriesOffset_correct c hc) ⟨E24.inv.fresh, rfl⟩
  obtain ⟨rfl, ld25⟩ := valPost_val hp25
  have hb24 := HB E24 hb23
  obtain ⟨k25, m26, R26, E26, -⟩ := g_backv (E24.loads ld25) rfl ha25 (x := 16) rfl rfl (g_u64 (n := c + 9) (by omega))
  have hb25 : m25.Own hb ∧ (m25.blocks hb).kind = .heap ∧ (m25.blocks hb).size = 9 * (c + 1) := by
    have lt := E24.zlt hb (by simp)
    exact ⟨ld25.own hb lt hb24.1, by rw [ld25.kind hb lt]; exact hb24.2.1,
      by rw [(ld25.root hb _ lt hb24.1.root).2.1]; exact hb24.2.2⟩
  obtain ⟨m27, s27, E27, -⟩ := g_live (P := program) (o := orc) (k := k25) (b := 2) (i := 17) (x := 17) E26 rfl rfl
  have hb27 := HB E27 hb25
  obtain ⟨o12', r12a⟩ := E27.cell (x := 12) rfl (bx := m16.next) (by simp [hlen]) (.head _)
  have r12b := (E27.cell (x := 12) rfl (bx := m16.next) (by simp [hlen]) (.tail _ (.head _))).2
  obtain ⟨n28, r28, m28, hp28, ha28⟩ := g_call (P := program) (o := orc) (k := k25) (b := 2) (i := 18) (f := f)
    (dest := some (.var 17)) rfl (g_ops2 (E27.var (x := 13) rfl (.head _) rfl) (E27.var (x := 16) rfl (.head _) rfl))
    (by decide +kernel) (indexByte_grow m16.next 0 hb 0 (9 * (c + 1)) (c + 9))
    ⟨E27.inv.fresh, rfl, o12', r12a, r12b, hb27.1, by rw [hb27.2.2]; omega, by omega⟩
  obtain ⟨rfl, ld28⟩ := valPost_val hp28
  obtain ⟨k28, m29, R29, E29, -⟩ := g_backv (E27.loads ld28) rfl ha28 (x := 17) rfl rfl rfl
  have hb28 : m28.Own hb ∧ (m28.blocks hb).kind = .heap ∧ (m28.blocks hb).size = 9 * (c + 1) := by
    have lt := E27.zlt hb (by simp)
    exact ⟨ld28.own hb lt hb27.1, by rw [ld28.kind hb lt]; exact hb27.2.1,
      by rw [(ld28.root hb _ lt hb27.1.root).2.1]; exact hb27.2.2⟩
  obtain ⟨m30, s30, E30, -⟩ := g_assign (P := program) (o := orc) (k := k28) (f := f) (b := 2) (i := 19) (x := 11)
    (v := .ptr hb (0 + (c + 9)) 0) E29 rfl rfl rfl (rvalue_use (E29.var (x := 17) rfl (.head _) rfl)) rfl
  obtain ⟨m31, s31, E31, -⟩ := g_dead (P := program) (o := orc) (k := k28) (b := 2) (i := 20) (x := 12) E30 rfl
    (by rw [E30.len]; decide)
  have hb31 := HB E31 hb28
  -- The block and the place of its entries into the result.
  have E31' := E31.widen (rs' := [(.ptr rb ro 0, 16)]) (own' := fun _ => False) (by simp) (by simp)
  have szr : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env f m [(.ptr rb ro 0, 16)] (fun _ => False) [hb] [hb] mz' mm L' σ' →
      mm.Own rb ∧ (mm.blocks rb).size = (m.blocks rb).size := fun E' =>
    ⟨E'.inv.keeps.owned rb rlt id owr, (E'.inv.keeps.root rb _ rlt id owr.root).2.1⟩
  obtain ⟨m32, s32, E32, -, sz32, -, rd32, -, oth32, -⟩ := g_store_out (P := program) (o := orc) (k := k28) (b := 2) (i := 21)
    (q := .ptr rb ro 0) (n := 16) (pb := rb) (po := ro) (off := 0) (ty := .ptr) E31' rfl rfl (.head _) rfl (szr E31').1 rlt
    (by rw [(szr E31').2]; simp [MemTy.width]; omega) (rvalue_use (E31'.var (x := 8) rfl (.head _) rfl)) rfl (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  obtain ⟨m33, s33, E33, -, -, -, rd33, dis33, oth33, -⟩ := g_store_out (P := program) (o := orc) (k := k28) (b := 2)
    (i := 22) (q := .ptr rb ro 0) (n := 16) (pb := rb) (po := ro) (off := 8) (ty := .ptr) E32 rfl rfl (.head _) rfl
    (szr E32).1 rlt (by rw [(szr E32).2]; simp [MemTy.width]; omega) (rvalue_use (E32.var (x := 11) rfl (.head _) rfl)) rfl
    (.head _) (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have R := R1.step s2 |>.trans R4 |>.trans R5 |>.trans R6 |>.trans R7 |>.step s8 |>.step s9 |>.trans R10 |>.step s11
    |>.trans R13 |>.trans R15 |>.step s16 |>.step s17 |>.trans R18 |>.trans R19 |>.step s20 |>.trans R22 |>.trans R23
    |>.step s24 |>.trans R26 |>.step s27 |>.trans R29 |>.step s30 |>.step s31 |>.step s32 |>.step s33 |>.step (g_retn rfl)
  refine R.done (post := fun r m' => ABlockPost rb ro c m _ r m' ∧ (9 * (c + 1) ≤ ptrdiffMax → Granted orc r)) (r := .ret none) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := E33.release1 2 23
  have hbne : hb ≠ rb := by have := E13.inv.next; omega
  have b33 : m33.blocks hb = m31.blocks hb := by rw [oth33 hb hbne, oth32 hb hbne]
  have relrb := E33.relLow rlt 2 23
  refine ⟨⟨hb, by have := E13.inv.next; omega, by rw [Mem.release_next]; have := E33.inv.below hb (by simp); exact this,
    Mem.Own.of_block_eq (bF.trans b33) hb31.1, by rw [bF, b33]; exact hb31.2.1, by rw [bF, b33]; exact hb31.2.2,
    by have := small; simp at this; omega, by rw [read_of_block_eq relrb, dis33 _ _ _ (Or.inl (by simp [MemTy.width]))]; simpa using rd32,
    by rw [read_of_block_eq relrb]; simpa using rd33, kF.single, freshF, deadF, nextF⟩, fun _ _ _ e => by cases e⟩

/-- A function of `this` that returns its field of type `ty` at `+j`: `size()` and `data()` of a span. -/
private theorem field_grow (f : Func) (hl : f.locals = [.val .ptr]) (hp : f.params = 1) (j : Nat) (ty : MemTy)
    (hb : f.blocks = [{ stmts := [], term := .ret (some (.copy (.«at» 0 j ty))), unwind := none }])
    (rb ro : Nat) (v : Value) :
    Triple program f (fun m vs => m.Fresh ∧ vs = [.ptr rb ro 0] ∧ m.Own rb ∧ m.read (.ptr rb (ro + j) 0) ty = some v)
      (ValPost v) := by
  intro orc m vs k ⟨fresh, hvs, owr, rd⟩
  subst hvs
  have rlt : rb < m.next := Nat.lt_of_not_le fun h => by have := fresh rb h; rw [owr.1] at this; cases this
  have acc : f.accepts [.ptr rb ro 0] = true := by simp [Func.accepts, hl, hp, MemTy.admits]
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  have lowE := fun b' (lt : b' < m.next) => enter_low (f := f) (vs := [.ptr rb ro 0]) lt
  have stE := g_ret (P := program) (o := orc) (k := k) (b := 0) (i := 0) (op := .copy (.«at» 0 j ty))
    (by simp [Frame.term?, hb])
    (E0.at (r := 0) (cs := [(0, .ptr, .ptr rb ro 0)]) (pb := rb) (po := ro) (off := j) (ty := ty) (v := v)
      (by simp [hl, hp]) (.head _) (by simp [hl]) (Mem.Own.of_block_eq (lowE rb rlt) owr)
      (by rw [read_of_block_eq (lowE rb rlt)]; exact rd))
  refine (GReach.one stE).done (r := .ret (some v)) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E0.release (b := 0) (i := 0)
  exact ⟨rfl, Loads.of_all kF.all freshF nextF deadF⟩

private theorem spanSize8_grow (rb ro n : Nat) :
    Triple program sizeFn_2 (fun m vs => m.Fresh ∧ vs = [.ptr rb ro 0] ∧ m.Own rb ∧
      m.read (.ptr rb (ro + 8) 0) u64 = some (.int n)) (ValPost (.int n)) :=
  field_grow sizeFn_2 rfl rfl 8 u64 rfl rb ro _

private theorem spanData8_grow (rb ro : Nat) (p : Value) :
    Triple program dataFn_2 (fun m vs => m.Fresh ∧ vs = [.ptr rb ro 0] ∧ m.Own rb ∧
      m.read (.ptr rb (ro + 0) 0) .ptr = some p) (ValPost p) :=
  field_grow dataFn_2 rfl rfl 0 .ptr rfl rb ro _

private theorem upd_upd (σ : Nat → Option Cells) (x : Nat) (a b : Option Cells) : upd (upd σ x a) x b = upd σ x b :=
  funext fun y => by simp only [upd]; split <;> rfl

section Store

variable {P : Program} {o : Oracle} {k : Nat} {f : Func} {m0 m mz : Mem} {rs : List (Value × Nat)} {own : Nat → Prop}
  {H Z L : List Nat} {σ : Nat → Option Cells} {b i : Nat}

/-- `*(r + off) = rv` into the object local `y`, `r` holding its address: the cell written, the cells
`cs'` of its others apart from it kept. -/
private theorem g_store_loc {r y by_ off : Nat} {cs cy cs' : Cells} {ty : MemTy} {t : LocalTy} {rv : Rvalue} {v : Value}
    (E : Env f m0 rs own H Z mz m L σ) (hs : (GF f L b i).stmt? = some (.assign (.«at» r off ty) rv))
    (hx : σ r = some cs) (hc : (0, .ptr, .ptr by_ 0 0) ∈ cs) (ht : f.locals[r]? = some (.val .ptr))
    (hy : σ y = some cy) (hl : L[y]? = some by_) (hty : f.locals[y]? = some t) (fits : off + ty.width ≤ t.size)
    (hr : m.rvalue (GF f L b i) rv = .ok (m, v)) (adm : ty.admits v = true)
    (hcs : ∀ c ∈ cs', c ∈ cy ∧ (c.1 + c.2.1.width ≤ off ∨ off + ty.width ≤ c.1)) :
    ∃ m', P.step o (GS m k (GF f L b i)) = GS m' k (GF f L b (i + 1)) ∧
      Env f m0 rs own H Z mz m' L (upd σ y (some ((off, ty, v) :: cs'))) ∧ m'.next = m.next := by
  obtain ⟨bx, t', hl', ht', owx, -, rdx⟩ := E.loc r cs hx
  rw [ht] at ht'; cases ht'
  obtain ⟨b2, t2, hl2, ht2, ow, sz, rdy⟩ := E.loc y cy hy
  rw [hl] at hl2; cases hl2
  rw [hty] at ht2; cases ht2
  obtain ⟨a', ha, -, -⟩ := Blk.access_root_write ow.1 (by rw [ow.2]; rfl)
  have e := Blk.access_rootOnly ow.2 ha
  subst e
  have fits' : off + ty.width ≤ (m.blocks by_).size := by rw [sz]; exact fits
  have hs' : m.store (.ptr by_ off 0) ty v = .ok (m.set by_ ((m.blocks by_).put off ty v)) := by
    simp only [Mem.store, adm, ite_true, Mem.range, ow.1, fits', and_self, ite_true, Res.ok_bind, ha, Res.ofOption]
    rfl
  have hoff : m.offset (.ptr by_ 0 0) off 1 = .ok (.ptr by_ (0 + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  rw [Nat.zero_add] at hoff
  have hw : m.write (GF f L b i) (.«at» r off ty) v = .ok _ := write_at ⟨hl', ht⟩ owx (rdx _ hc) hoff hs'
  let m' := m.set by_ ((m.blocks by_).put off ty v)
  have oth : ∀ b', b' ≠ by_ → m'.blocks b' = m.blocks b' := fun b' ne => Mem.set_other _ _ ne
  have hb := E.below hl
  have E2 := E.frame hl oth (E.inv.local_ (fun b' lt => oth b' (by omega)) (E.inv.fresh.store hs') (alive_store hs') (by simp [m']))
    (by simp [m'])
  have ow' : m'.Own by_ := ⟨by simp [m', ow.1], by simp [m', ow.2]⟩
  refine ⟨m', step_stmt hs (by simp) (exec_assign hr hw), ?_, rfl⟩
  rw [← upd_upd σ y none]
  refine E2.set hl hty ow' (by simp [m', sz]) _ fun c hc' => ?_
  rcases List.mem_cons.1 hc' with rfl | hc'
  · exact read_store_same hs'
  · obtain ⟨hin, dj⟩ := hcs c hc'
    rw [read_store_disjoint hs' fun _ _ _ _ _ e e' => by cases e; cases e'; exact dj]
    exact rdy c hin


/-- `memset(d, c, n)` from the frame, into a block reached only through its root that no tracked
local holds. -/
private theorem g_memset {a1 a2 a3 : Operand} {hb od n : Nat} {cc : Int} (E : Env f m0 rs own H Z mz m L σ)
    (nm : P.find "memset" = none) (hs : (GF f L b i).stmt? = some (.call none "memset" [a1, a2, a3]))
    (ev : m.operands (GF f L b i) [a1, a2, a3] = .ok (m, [.ptr hb od 0, .int cc, .int n]))
    (ow : m.Own hb) (fd : od + n ≤ (m.blocks hb).size)
    (hp : (m0.next ≤ hb) ∨ ∃ n', (.ptr hb od 0, n') ∈ rs ∧ n ≤ n')
    (hl : ∀ x cs, σ x = some cs → L[x]? ≠ some hb) :
    ∃ m', GReach P o (GS m k (GF f L b i)) (GS m' k (GF f L b (i + 1))) ∧ Env f m0 rs own H Z m' m' L σ ∧
      (∀ j s, j < n → m'.read (.ptr hb (od + j) 0) (.int ⟨8, s⟩) =
        some (.int ((⟨8, s⟩ : TbcCore.IntTy).wrap (cc % 256).toNat))) ∧
      Keeps m.next m m' (.ptr hb od 0) n ∧ m'.Own hb ∧ m'.next = m.next ∧
      (m'.blocks hb).size = (m.blocks hb).size ∧ (m'.blocks hb).kind = (m.blocks hb).kind := by
  obtain ⟨m', hrun, rd, out, oth, al, sz, kd, -, root, own', nx⟩ :=
    memset_ok (o := o) (k := k) (c := cc) (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ow.root od) fd
  have st1 : P.step o (GS m k (GF f L b i)) = { mem := m', made := k, stack := [GF f L b i], status := .ret (some (.ptr hb od 0)) } :=
    step_extern (dest := none) hs nm rfl ev hrun
  have st2 : P.step o { mem := m', made := k, stack := [GF f L b i], status := .ret (some (.ptr hb od 0)) } =
      GS m' k (GF f L b (i + 1)) := step_resume hs
  have kp : Keeps m.next m m' (.ptr hb od 0) n := by
    refine ⟨fun b' o' t' ty _ outs => ?_, fun b' o' t' _ ap c' => ?_, fun b' n' _ r => ?_, fun b' _ ow' => ?_,
      fun b' _ d => ?_, fun b' _ => ?_⟩
    · by_cases e : b' = hb
      · subst e
        rcases outs _ _ _ rfl with h | h | h
        · exact absurd rfl h
        · rw [Mem.read_tag m' b' o' t' 0, Mem.read_tag m b' o' t' 0]; exact out o' ty 0 (Or.inl h)
        · rw [Mem.read_tag m' b' o' t' 0, Mem.read_tag m b' o' t' 0]; exact out o' ty 0 (Or.inr h)
      · exact read_of_block_eq (oth b' e) o' t' ty
    · exact canRead_of_block_eq (oth b' (ap _ _ _ rfl)) c'
    · by_cases e : b' = hb
      · subst e; exact root n' r
      · exact Mem.Root.of_block_eq (oth b' e) r
    · by_cases e : b' = hb
      · subst e; exact own' ow'
      · exact Mem.Own.of_block_eq (oth b' e) ow'
    · by_cases e : b' = hb
      · subst e; rw [al]; exact d
      · rw [oth b' e]; exact d
    · by_cases e : b' = hb
      · subst e; exact kd
      · rw [oth b' e]
  have fresh' : m'.Fresh := E.inv.fresh.extern hrun
  have dead' : m'.DeadFrom m.next := fun b' le => fresh' b' (by rw [nx]; exact le)
  refine ⟨m', (GReach.one st1).step st2, E.keeps kp fresh' dead' (by omega)
    (hp.imp (fun h pb po pt e => by cases e; exact h) id) (fun pb po pt e => by cases e; exact hl),
    fun j s hj => by rw [Mem.read_tag m' hb _ 0 0]; exact rd j 0 s hj, kp, own' ow, nx, sz, kd⟩


/-- `memcpy(d, s, n)` from the frame, between two blocks reached only through their root, into one
no tracked local holds. -/
private theorem g_memcpy {a1 a2 a3 : Operand} {bd od bs os n : Nat} (E : Env f m0 rs own H Z mz m L σ)
    (nm : P.find "memcpy" = none) (hs : (GF f L b i).stmt? = some (.call none "memcpy" [a1, a2, a3]))
    (ev : m.operands (GF f L b i) [a1, a2, a3] = .ok (m, [.ptr bd od 0, .ptr bs os 0, .int n]))
    (owd : m.Own bd) (ows : m.Own bs) (ne : bd ≠ bs) (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size)
    (hp : (m0.next ≤ bd) ∨ ∃ n', (.ptr bd od 0, n') ∈ rs ∧ n ≤ n')
    (hl : ∀ x cs, σ x = some cs → L[x]? ≠ some bd) :
    ∃ m', GReach P o (GS m k (GF f L b i)) (GS m' k (GF f L b (i + 1))) ∧ Env f m0 rs own H Z m' m' L σ ∧
      (∀ off ty, off + ty.width ≤ n → m'.read (.ptr bd (od + off) 0) ty = m.read (.ptr bs (os + off) 0) ty) ∧
      Keeps m.next m m' (.ptr bd od 0) n ∧ m'.Own bd ∧ m'.next = m.next := by
  obtain ⟨m', hrun, cp, outd, oth, eqo, same, -, can, root, ownk, nx⟩ :=
    memcpy_ok (o := o) (k := k) (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite owd.root od) (ows.root.canRead os) ne fd fs
  have st1 : P.step o (GS m k (GF f L b i)) = { mem := m', made := k, stack := [GF f L b i], status := .ret (some (.ptr bd od 0)) } :=
    step_extern (dest := none) hs nm rfl ev hrun
  have st2 : P.step o { mem := m', made := k, stack := [GF f L b i], status := .ret (some (.ptr bd od 0)) } =
      GS m' k (GF f L b (i + 1)) := step_resume hs
  have kp : Keeps m.next m m' (.ptr bd od 0) n := by
    refine ⟨fun b' o' t' ty _ out => ?_, fun b' o' t' _ ap c' => can b' o' t' (ap _ _ _ rfl) c',
      fun b' k' _ r => root b' k' r, fun b' _ ow => ownk b' ow, fun b' _ d' => by rw [(same b').1]; exact d',
      fun b' _ => (same b').2.2⟩
    by_cases e : b' = bd
    · subst e
      rcases out _ _ _ rfl with h | h | h
      · exact absurd rfl h
      · exact outd o' ty t' (Or.inl h)
      · exact outd o' ty t' (Or.inr (by omega))
    · exact oth b' o' t' ty e
  have fresh' : m'.Fresh := E.inv.fresh.extern hrun
  have dead' : m'.DeadFrom m.next := fun b' le => fresh' b' (by rw [nx]; exact le)
  exact ⟨m', (GReach.one st1).step st2, E.keeps kp fresh' dead' (by omega)
    (hp.imp (fun h pb po pt e => by cases e; exact h) id) (fun pb po pt e => by cases e; exact hl),
    fun off ty h => cp off ty 0 h, kp, ownk bd owd, nx⟩


/-- A call that allocated `hb`, the only block alive from its frame on, and wrote only the `n` bytes at
`p`, in a block from `m0.next` on that no tracked local holds. -/
private theorem Env.allocK (E : Env f m0 rs own H Z mz m L σ) {m' : Mem} {p : Value} {n hb : Nat}
    (kp : Keeps m.next m m' p n) (fresh : m'.Fresh) (next : m.next ≤ m'.next)
    (le : m.next ≤ hb) (lt : hb < m'.next) (only : ∀ b, m.next ≤ b → b ≠ hb → (m'.blocks b).alive = false)
    (hp : ∀ pb po pt, p = .ptr pb po pt → m0.next ≤ pb)
    (hl : ∀ pb po pt, p = .ptr pb po pt → ∀ x cs, σ x = some cs → L[x]? ≠ some pb) :
    Env f m0 rs own (hb :: H) Z m' m' L σ := by
  have n0 := E.inv.next
  have I : Inv rs own m0 m' ((hb :: H) ++ L) := by
    refine ⟨fresh, fun b le' alv => ?_,
      E.inv.keeps.trans (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (kp.mono n0) hp),
      by omega, fun b hb'' => ?_, fun b hb'' => ?_⟩
    · by_cases lt' : b < m.next
      · cases hm : (m.blocks b).alive with
        | true => exact List.mem_cons_of_mem _ (E.inv.conf b le' hm)
        | false => rw [kp.dead b lt' hm] at alv; cases alv
      · by_cases e : b = hb
        · exact e ▸ List.mem_cons_self
        · rw [only b (by omega) e] at alv; cases alv
    · rcases List.mem_cons.1 hb'' with rfl | hl'
      · omega
      · exact E.inv.above b hl'
    · rcases List.mem_cons.1 hb'' with rfl | hl'
      · exact lt
      · have := E.inv.below b hl'; omega
  refine ⟨I, E.nodup, fun h hh => ?_, E.zap, fun z hz => by have := E.zlt z hz; omega, fun _ _ => rfl, E.len,
    fun x cs hx => ?_⟩
  · rcases List.mem_cons.1 hh with rfl | hh'
    · intro hm; have := E.inv.below _ (List.mem_append_right _ hm); omega
    · exact E.apart h hh'
  · obtain ⟨bx, t, hl', ht, ow, sz, rd⟩ := E.loc x cs hx
    have lt' := (E.below hl').2
    have ap : Apart p bx := fun pb po pt e h => hl pb po pt e x cs hx (h ▸ hl')
    refine ⟨bx, t, hl', ht, kp.own bx lt' ow, by rw [(kp.root bx _ lt' ow.root).2.1]; exact sz, fun c hc => ?_⟩
    rw [kp.read bx c.1 0 c.2.1 lt' fun pb po pt e => Or.inl (ap pb po pt e)]
    exact rd c hc


end Store


/-! ## `resetControl`, a `memset` and the sentinel -/

/-- What `resetControl(span)` needs: the span, by value, of the `c + 8` control bytes at the start of a
block reached only through its root. -/
private def ResetPre (hb c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr hb 0 0, .int ((c + 8 : Nat) : Int)] ∧ m.Own hb ∧ c + 8 ≤ (m.blocks hb).size ∧ c + 8 < 2 ^ 64

/-- Every control byte empty but the sentinel at `c`; nothing else written. -/
private def ResetPost (hb c : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∀ j < c + 8, m'.read (.ptr hb j 0) i8 = some (.int (if j = c then -1 else -128))) ∧
      Keeps m.next m m' (.ptr hb 0 0) (c + 8) ∧ m'.Own hb ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

private theorem resetControl_grow (hb c : Nat) : Triple program resetControlFn (ResetPre hb c) (ResetPost hb c) := by
  intro orc m vs k ⟨fresh, hvs, owh, fits, clt⟩
  subst hvs
  have hlt : hb < m.next := Nat.lt_of_not_le fun h => by have := fresh hb h; rw [owh.1] at this; cases this
  have acc : resetControlFn.accepts [.ptr hb 0 0, .int (c + 8 : Nat)] = true := by
    simp [Func.accepts, resetControlFn, MemTy.admits, IntTy.holds] <;> omega
  let f := resetControlFn
  have hlen : f.locals.length = 11 := rfl
  let rs : List (Value × Nat) := [(.ptr hb 0 0, c + 8)]
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m rs (fun _ => False) [] [hb] (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1 _ _ _ :=
    ⟨E00.inv.weaken (by simp [hlen]) (by simp [hlen]), E00.nodup, E00.apart,
      fun z hz hm => by simp at hz hm; omega, fun z hz => by simp at hz; rw [enter_next]; omega,
      fun _ _ => rfl, E00.len, E00.loc⟩
  rw [enter_call k acc]
  -- The span into local 2, through local 3.
  obtain ⟨m1, s1, E1, n1⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  obtain ⟨m2, R2, E2, n2⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 1) (x := 3)
    (v := .ptr (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1.next 0 0) E1 rfl rfl rfl
    (fun m' E => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨m3, s3, E3, -⟩ := g_store_loc (P := program) (o := orc) (k := k) (b := 0) (i := 3) (r := 3) (y := 2) (off := 0)
    (ty := .ptr) (cs' := []) E2 rfl rfl (.head _) rfl rfl (by simp [hlen]) rfl (by simp [LocalTy.size, MemTy.width])
    (rvalue_use (E2.var (x := 0) rfl (.head _) rfl)) rfl (by simp [hlen])
  obtain ⟨m4, s4, E4, -⟩ := g_store_loc (P := program) (o := orc) (k := k) (b := 0) (i := 4) (r := 3) (y := 2) (off := 8)
    (ty := u64) (cs' := [(0, .ptr, .ptr hb 0 0)]) E3 rfl rfl (.head _) rfl rfl (by simp [hlen]) rfl
    (by simp [LocalTy.size, MemTy.width]) (rvalue_use (E3.var (x := 1) rfl (.head _) rfl)) (g_u64 clt)
    (by simp [MemTy.width])
  have b2 := E4.below (x := 2) (bx := (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1.next) (by simp [hlen])
  have owS : ∀ (mm mz' : Mem) (L : List Nat) σ, Env f m rs (fun _ => False) [] [hb] mz' mm L σ →
      σ 2 = some [(8, u64, .int (c + 8 : Nat)), (0, .ptr, .ptr hb 0 0)] →
      L[2]? = some (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1.next →
      mm.Own (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1.next ∧
        mm.read (.ptr (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1.next 0 0) .ptr = some (.ptr hb 0 0) ∧
        mm.read (.ptr (m.allocLocals f.locals [.ptr hb 0 0, .int (c + 8 : Nat)]).1.next 8 0) u64 =
          some (.int (c + 8 : Nat)) := fun mm mz' L σ E h2 hl =>
    ⟨(E.cell h2 hl (.head _)).1, (E.cell h2 hl (.tail _ (.head _))).2, (E.cell h2 hl (.head _)).2⟩
  -- `memset(data(), empty, size())`.
  obtain ⟨m5, s5, E5, -⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 5) (x := 4) E4 rfl rfl
  obtain ⟨S5o, S5p, S5n⟩ := owS _ _ _ _ E5 rfl (by simp [hlen])
  obtain ⟨n6, r6, m6, hp6, ha6⟩ := g_call (P := program) (o := orc) (k := k) (b := 0) (i := 6) (f := f)
    (dest := some (.var 4)) rfl (g_ops1 (E5.var (x := 3) rfl (.head _) rfl))
    (by decide +kernel) (spanData8_grow _ 0 (.ptr hb 0 0)) ⟨E5.inv.fresh, rfl, S5o, S5p⟩
  obtain ⟨rfl, ld6⟩ := valPost_val hp6
  obtain ⟨k6, m7, R7, E7, -⟩ := g_backv (E5.loads ld6) rfl ha6 (x := 4) rfl rfl rfl
  obtain ⟨m8, R8, E8, -⟩ := g_live_assign (P := program) (o := orc) (k := k6) (b := 0) (i := 7) (x := 5) (v := .int 128)
    E7 rfl rfl rfl (fun m' E => by rw [rvalue_cast (int_const (-128))]; rfl) (by decide)
  obtain ⟨m9, R9, E9, -⟩ := g_live_assign (P := program) (o := orc) (k := k6) (b := 0) (i := 9) (x := 6) (v := .int 128)
    E8 rfl rfl rfl (fun m' E => rvalue_cast_eq (E.int (x := 5) rfl (.head _) rfl) (by decide)) (by decide)
  obtain ⟨m10, s10, E10, -⟩ := g_live (P := program) (o := orc) (k := k6) (b := 0) (i := 11) (x := 7) E9 rfl rfl
  obtain ⟨S10o, S10p, S10n⟩ := owS _ _ _ _ E10 rfl (by simp [hlen])
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := g_call (P := program) (o := orc) (k := k6) (b := 0) (i := 12) (f := f)
    (dest := some (.var 7)) rfl (g_ops1 (E10.var (x := 3) rfl (.head _) rfl))
    (by decide +kernel) (spanSize8_grow _ 0 (c + 8)) ⟨E10.inv.fresh, rfl, S10o, S10n⟩
  obtain ⟨rfl, ld11⟩ := valPost_val hp11
  obtain ⟨k11, m12, R12, E12, -⟩ := g_backv (E10.loads ld11) rfl ha11 (x := 7) rfl rfl (g_u64 clt)
  have own12 : m12.Own hb := E12.inv.keeps.owned hb hlt id owh
  have sz12 : (m12.blocks hb).size = (m.blocks hb).size := (E12.inv.keeps.root hb _ hlt id owh.root).2.1
  obtain ⟨m13, R13, E13, rd13, kp13, own13, nx13, sz13, -⟩ := g_memset (P := program) (o := orc) (k := k11) (b := 0)
    (i := 13) (od := 0) (n := c + 8) (cc := 128) E12 (by decide +kernel) rfl
    (g_ops3 (E12.var (x := 4) rfl (.head _) rfl) (E12.var (x := 6) rfl (.head _) rfl) (E12.var (x := 7) rfl (.head _) rfl))
    own12 (by rw [sz12]; omega) (Or.inr ⟨c + 8, .head _, Nat.le_refl _⟩)
    (fun x cs hx hl => by have := (E12.below hl).1; omega)
  -- The sentinel: `control[size() - 8] = -1`.
  obtain ⟨m14, s14, E14, -⟩ := g_live (P := program) (o := orc) (k := k11) (b := 0) (i := 14) (x := 8) E13 rfl rfl
  obtain ⟨S14o, S14p, S14n⟩ := owS _ _ _ _ E14 rfl (by simp [hlen])
  obtain ⟨n15, r15, m15, hp15, ha15⟩ := g_call (P := program) (o := orc) (k := k11) (b := 0) (i := 15) (f := f)
    (dest := some (.var 8)) rfl (g_ops1 (E14.var (x := 3) rfl (.head _) rfl))
    (by decide +kernel) (spanSize8_grow _ 0 (c + 8)) ⟨E14.inv.fresh, rfl, S14o, S14n⟩
  obtain ⟨rfl, ld15⟩ := valPost_val hp15
  obtain ⟨k15, m16, R16, E16, -⟩ := g_backv (E14.loads ld15) rfl ha15 (x := 8) rfl rfl (g_u64 clt)
  obtain ⟨m17, R17, E17, -⟩ := g_live_assign (P := program) (o := orc) (k := k15) (b := 0) (i := 16) (x := 9)
    E16 rfl rfl rfl (fun m' E => rvalue_binop' (E.int (x := 8) rfl (.head _) rfl) (int_const 8)
      (VecInt.sub_eval (a := c + 8) (b := 8) clt (by omega))) (g_u64 (n := c + 8 - 8) (by omega))
  obtain ⟨m18, s18, E18, -⟩ := g_live (P := program) (o := orc) (k := k15) (b := 0) (i := 18) (x := 10) E17 rfl rfl
  obtain ⟨S18o, S18p, S18n⟩ := owS _ _ _ _ E18 rfl (by simp [hlen])
  have own18 : m18.Own hb := E18.inv.keeps.owned hb hlt id owh
  have sz18 : (m18.blocks hb).size = (m.blocks hb).size := (E18.inv.keeps.root hb _ hlt id owh.root).2.1
  obtain ⟨n19, r19, m19, hp19, ha19⟩ := g_call (P := program) (o := orc) (k := k15) (b := 0) (i := 19) (f := f)
    (dest := some (.var 10)) rfl (g_ops2 (E18.var (x := 3) rfl (.head _) rfl) (E18.var (x := 9) rfl (.head _) rfl))
    (by decide +kernel) (indexByte_correct _ hb 0 0 (c + 8) (c + 8 - 8))
    ⟨E18.inv.fresh, rfl, by omega, S18o.root.canRead 0, S18p, S18n, own18.1, by rw [sz18]; omega⟩
  rcases r19 with ((_ | p19) | _ | _) <;> try exact hp19.elim
  · obtain ⟨-, rfl, ld19⟩ := hp19
    rw [show 0 + 1 * (c + 8 - 8) = c by omega] at ha19
    obtain ⟨k19, m20, R20, E20, -⟩ := g_backv (E18.loads ld19) rfl ha19 (x := 10) rfl rfl rfl
    have own20 : m20.Own hb := E20.inv.keeps.owned hb hlt id owh
    have sz20 : (m20.blocks hb).size = (m.blocks hb).size := (E20.inv.keeps.root hb _ hlt id owh.root).2.1
    obtain ⟨m21, s21, E21, -, -, -, rd21, dis21, -, -⟩ := g_store_out (P := program) (o := orc) (k := k19) (b := 0)
      (i := 20) (q := .ptr hb 0 0) (n := c + 8) (pb := hb) (po := c) (off := 0) (ty := i8) E20 rfl rfl (.head _) rfl own20
      hlt (by rw [sz20]; simp [MemTy.width]; omega) rvalue_const (by decide) (.head _)
      (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
    have R := (GReach.one s1).trans R2 |>.step s3 |>.step s4 |>.step s5 |>.trans R7 |>.trans R8 |>.trans R9
      |>.step s10 |>.trans R12 |>.trans R13 |>.step s14 |>.trans R16 |>.trans R17 |>.step s18 |>.trans R20 |>.step s21
      |>.step (g_retn rfl)
    refine R.done (r := .ret none) ⟨rfl, rfl⟩ ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := E21.release (b := 0) (i := 21)
    have relhb := E21.relZ (z := hb) (by simp) 0 21
    -- From the `memset` to the store, the block reads as the `memset` left it.
    have keep : ∀ o' ty, m20.read (.ptr hb o' 0) ty = m13.read (.ptr hb o' 0) ty := fun o' ty => by
      rw [read_of_block_eq (E20.frz hb (by simp [hlen])), ld19.read hb o' 0 ty (by have := E18.zlt hb (by simp [hlen]); omega),
        read_of_block_eq (E18.frz hb (by simp [hlen])),
        ld15.read hb o' 0 ty (by have := E14.zlt hb (by simp [hlen]); omega), read_of_block_eq (E14.frz hb (by simp [hlen]))]
    refine ⟨fun j hj => ?_, kF.single, kF.owned hb hlt id owh, freshF, deadF, nextF⟩
    dsimp only
    rw [read_of_block_eq relhb]
    by_cases e : j = c
    · subst e; rw [ite_eq_left rfl]; simpa using rd21
    · rw [ite_eq_right e, dis21 _ _ _ (by simp [MemTy.width]; omega), keep]
      have := rd13 j true hj
      have w : (⟨8, true⟩ : IntTy).wrap ((128 : Int) % 256).toNat = -128 := by decide
      rw [w] at this
      simpa using this
  · exact absurd hp19.1 (by omega)

/-! ## `relocate`, a `memcpy` of the entry -/

/-- What `relocate(target, source)` needs: two entries' 8 bytes, of two blocks reached only through
their root. -/
private def RelocPre (tb to sb so : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr tb to 0, .ptr sb so 0] ∧ tb ≠ sb ∧ m.Own tb ∧ m.Own sb ∧ to + 8 ≤ (m.blocks tb).size ∧
    so + 8 ≤ (m.blocks sb).size

/-- The target reads what the source did; nothing else is written. -/
private def RelocPost (tb to sb so : Nat) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => (∀ off ty, off + ty.width ≤ 8 → m'.read (.ptr tb (to + off) 0) ty = m.read (.ptr sb (so + off) 0) ty) ∧
      Keeps m.next m m' (.ptr tb to 0) 8 ∧ m'.Own tb ∧ m'.Fresh ∧ m'.DeadFrom m.next ∧ m.next ≤ m'.next
  | _, _ => False

private theorem relocate_grow (tb to sb so : Nat) : Triple program relocateFn (RelocPre tb to sb so) (RelocPost tb to sb so) := by
  intro orc m vs k ⟨fresh, hvs, ne, owt, ows, ft, fs⟩
  subst hvs
  have tlt : tb < m.next := Nat.lt_of_not_le fun h => by have := fresh tb h; rw [owt.1] at this; cases this
  have slt : sb < m.next := Nat.lt_of_not_le fun h => by have := fresh sb h; rw [ows.1] at this; cases this
  have acc : relocateFn.accepts [.ptr tb to 0, .ptr sb so 0] = true := by
    simp [Func.accepts, relocateFn, MemTy.admits]
  let f := relocateFn
  have E00 := Env.enter (f := f) fresh acc
  have E0 : Env f m [(.ptr tb to 0, 8)] (fun _ => False) [] [tb] (m.allocLocals f.locals [.ptr tb to 0, .ptr sb so 0]).1 _ _ _ :=
    ⟨E00.inv.weaken (by simp) (by simp), E00.nodup, E00.apart,
      fun z hz hm => by simp at hz hm; omega, fun z hz => by simp at hz; rw [enter_next]; omega,
      fun _ _ => rfl, E00.len, E00.loc⟩
  rw [enter_call k acc]
  have lowE := fun b' (lt : b' < m.next) => enter_low (f := f) (vs := [.ptr tb to 0, .ptr sb so 0]) lt
  obtain ⟨m1, R1, E1, cp1, kp1, own1, -⟩ := g_memcpy (P := program) (o := orc) (k := k) (b := 0) (i := 0) E0
    (by decide +kernel) rfl (g_ops3 (E0.var (x := 0) rfl (.head _) rfl) (E0.var (x := 1) rfl (.head _) rfl) (operand_const 8))
    (Mem.Own.of_block_eq (lowE tb tlt) owt) (Mem.Own.of_block_eq (lowE sb slt) ows) ne (by rw [lowE tb tlt]; exact ft)
    (by rw [lowE sb slt]; exact fs) (Or.inr ⟨8, .head _, Nat.le_refl _⟩)
    (fun x cs hx hl => by have := (E0.below hl).1; omega)
  refine (R1.step (g_retn rfl)).done (r := .ret none) ⟨rfl, rfl⟩ ?_
  obtain ⟨kF, freshF, deadF, nextF⟩ := E1.release (b := 0) (i := 1)
  have bF := E1.relZ (z := tb) (by simp) 0 1
  refine ⟨fun off ty h => ?_, kF.single, kF.owned tb tlt id owt, freshF, deadF, nextF⟩
  rw [read_of_block_eq bF, cp1 off ty h, read_of_block_eq (lowE sb slt)]

section Model

open TbcDs.MapM

/-! ## The model of `rehash`'s loop -/

/-- What `rehash` has built after the old slots below `j`: `cur`, of `c` slots, keeps the invariants, and
holds the entries of the full slots of `s` below `j`, each once, in as many full slots, the others empty. -/
private structure RInv (s : TbcDs.MapM Int Int) (c j : Nat) (cur : TbcDs.MapM Int Int) : Prop where
  mask : cur.mask = c
  inv : cur.Inv
  probe : cur.ProbeInv (start c) tag
  unique : cur.Unique
  bits : ∀ i < c + 8, ∀ b, cur.control i = .full b → b < 128
  keys : ∀ i < c, ∀ k v, cur.entries i = some (k, v) → IntOk k ∧ IntOk v
  noRemoved : ∀ i, cur.control i ≠ .removed
  holds : ∀ k w, cur.Holds k w ↔ ∃ i < j, i < s.mask ∧ (s.control i).isFull = true ∧ s.entries i = some (k, w)
  full : cur.fullCount = countBelow (fun i => (s.control i).isFull) j
  count : cur.emptyCount + cur.fullCount = c

private theorem countBelow_true : ∀ n, countBelow (fun _ => true) n = n
  | 0 => rfl
  | n + 1 => by simp [countBelow, countBelow_true n]

private theorem countBelow_false : ∀ n, countBelow (fun _ => false) n = 0
  | 0 => rfl
  | n + 1 => by simp [countBelow, countBelow_false n]

/-- Two kinds of slot that never meet count no more than the slots. -/
private theorem countBelow_disj {p q : Nat → Bool} (h : ∀ i, ¬ (p i = true ∧ q i = true)) :
    ∀ n, countBelow p n + countBelow q n ≤ n
  | 0 => by simp [countBelow]
  | n + 1 => by
    have := countBelow_disj h n
    have := h n
    simp only [countBelow]
    split <;> split <;> simp_all <;> omega

private theorem full_empty_le (s : TbcDs.MapM Int Int) : s.fullCount + s.emptyCount ≤ s.mask :=
  countBelow_disj (fun i ⟨a, b⟩ => by
    revert a b; cases s.control i <;> simp [Ctrl.isFull]) s.mask

private theorem RInv.fresh (s : TbcDs.MapM Int Int) {j c : Nat} (hc : c + 1 = 2 ^ (j + 3)) :
    RInv s c 0 (TbcDs.MapM.fresh c : TbcDs.MapM Int Int) := by
  have e : c = 2 ^ (j + 3) - 1 := by omega
  obtain ⟨fi, fp⟩ : (TbcDs.MapM.fresh (2 ^ (j + 3) - 1) : TbcDs.MapM Int Int).Inv ∧
      (TbcDs.MapM.fresh (2 ^ (j + 3) - 1) : TbcDs.MapM Int Int).ProbeInv (start c) tag := fresh_inv j _ _
  rw [← e] at fi fp
  have hfull : (TbcDs.MapM.fresh c : TbcDs.MapM Int Int).fullCount = 0 := by
    unfold fullCount
    rw [countBelow_congr (q := fun _ => false) _ fun i hi => by simp only [TbcDs.MapM.fresh]; split <;> rfl]
    exact countBelow_false _
  have hempty : (TbcDs.MapM.fresh c : TbcDs.MapM Int Int).emptyCount = c := by
    unfold emptyCount
    rw [countBelow_congr (q := fun _ => true) _ fun i hi => by
      have : i < c := hi
      simp [TbcDs.MapM.fresh, show i ≠ c by omega]]
    exact countBelow_true _
  refine ⟨rfl, fi, fp, fun i _ j _ k v w _ _ h => by simp [TbcDs.MapM.fresh] at h, fun i _ b h => ?_,
    fun i _ k v h => by simp [TbcDs.MapM.fresh] at h, fun i => ?_, fun k w => ?_, by rw [hfull]; rfl, by rw [hfull, hempty]; rfl⟩
  · simp only [TbcDs.MapM.fresh] at h; split at h <;> cases h
  · simp only [TbcDs.MapM.fresh]; split <;> simp
  · constructor
    · rintro ⟨i, -, -, h⟩; simp [TbcDs.MapM.fresh] at h
    · rintro ⟨i, hi, -⟩; omega

/-- An old slot that is not full adds nothing. -/
private theorem RInv.skip {s cur : TbcDs.MapM Int Int} {c j : Nat} (h : RInv s c j cur) (hf : (s.control j).isFull = false) :
    RInv s c (j + 1) cur := by
  refine ⟨h.mask, h.inv, h.probe, h.unique, h.bits, h.keys, h.noRemoved, fun k w => ?_, ?_, h.count⟩
  · rw [h.holds]
    constructor
    · rintro ⟨i, hi, r⟩; exact ⟨i, by omega, r⟩
    · rintro ⟨i, hi, hm, hfi, he⟩
      rcases Nat.lt_or_ge i j with h' | h'
      · exact ⟨i, h', hm, hfi, he⟩
      · have : i = j := by omega
        subst this; rw [hf] at hfi; cases hfi
  · rw [h.full]; simp [countBelow, hf]

/-- A full old slot, its entry in the first free slot of its key's probe in `cur`. -/
private theorem RInv.put {s cur : TbcDs.MapM Int Int} {c j : Nat} (h : RInv s c j cur) (su : s.Unique) (hj : j < s.mask)
    {k v : Int} (hfj : (s.control j).isFull = true) (he : s.entries j = some (k, v)) (hk : IntOk k ∧ IntOk v)
    {fuel : Nat} {t : Nat} (ht : cur.firstFree fuel (start c k) 0 = some t) (h7 : 7 ≤ c) :
    t < c ∧ cur.control t = .empty ∧ RInv s c (j + 1) (cur.set t (.full (tag k)) (some (k, v))) := by
  have hadd : cur.add (start c) tag k v fuel = some (cur.set t (.full (tag k)) (some (k, v))) := by
    simp [TbcDs.MapM.add, ht]
  have h7' : 7 ≤ cur.mask := by rw [h.mask]; exact h7
  have hs' : start c k ≤ cur.mask := by rw [h.mask]; exact Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
  obtain ⟨t', ht', hfree, hff, he'⟩ := add_slot h.inv h7' hs' hadd
  rw [ht] at hff; cases hff
  have hmt : t < c := by rw [← h.mask]; exact ht'
  have hempty : cur.control t = .empty := by
    have := h.noRemoved t
    revert hfree this; cases cur.control t <;> simp [Ctrl.isFree]
  have absent : ∀ w, ¬ cur.Holds k w := by
    intro w hw
    obtain ⟨i, hi, hm, hfi, hei⟩ := (h.holds k w).1 hw
    exact absurd (su i hm j hj k w v hfi hfj hei he) (by omega)
  obtain ⟨ni, np, -⟩ := add_inv h.inv h7' h.probe hs' hadd
  obtain ⟨nh, nu⟩ := add_holds h.inv h7' hs' hadd absent h.unique
  have tl : tag k < 128 := Nat.mod_lt _ (by decide)
  have fc := set_fullCount (show t < cur.mask by rw [h.mask]; exact hmt) (.full (tag k)) (some (k, v))
  have ec := set_emptyCount (show t < cur.mask by rw [h.mask]; exact hmt) (.full (tag k)) (some (k, v))
  rw [hempty] at fc ec
  simp [Ctrl.isFull] at fc ec
  refine ⟨hmt, hempty, ⟨by simp [set_mask, h.mask], ni, np, nu, fun i hi b hb => ?_,
    fun i hi k' v' he' => ?_, fun i => ?_, fun k' w => ?_, ?_, ?_⟩⟩
  · simp only [TbcDs.MapM.set] at hb
    split at hb
    · cases hb; exact tl
    · exact h.bits i hi b hb
  · rw [set_entries] at he'
    split at he'
    · cases he'; exact hk
    · exact h.keys i hi k' v' he'
  · simp only [TbcDs.MapM.set]
    split
    · simp
    · exact h.noRemoved i
  · rw [nh k' w, h.holds k' w]
    constructor
    · rintro (⟨rfl, rfl⟩ | ⟨i, hi, r⟩)
      · exact ⟨j, by omega, hj, hfj, he⟩
      · exact ⟨i, by omega, r⟩
    · rintro ⟨i, hi, hm, hfi, hei⟩
      by_cases e : i = j
      · subst e; rw [he] at hei; cases hei; exact Or.inl ⟨rfl, rfl⟩
      · exact Or.inr ⟨i, by omega, hm, hfi, hei⟩
  · have := h.full; simp only [countBelow, hfj, ite_true]; omega
  · have := h.count; omega

/-- After every old slot, `cur` holds what `s` held, in as many full slots. -/
private theorem RInv.done {s cur : TbcDs.MapM Int Int} {c : Nat} (h : RInv s c s.mask cur) :
    (∀ k w, cur.Holds k w ↔ s.Holds k w) ∧ cur.fullCount = s.fullCount :=
  ⟨fun k w => by
    rw [h.holds]
    exact ⟨fun ⟨i, _, hm, hf, he⟩ => ⟨i, hm, hf, he⟩, fun ⟨i, hm, hf, he⟩ => ⟨i, hm, hm, hf, he⟩⟩, h.full⟩


/-! ## The capacity `grow` picks -/

/-- A power of two times 9 within `PTRDIFF_MAX` is at most `2^59`. -/
private theorem pow_le59 {j : Nat} (h : 9 * 2 ^ j ≤ ptrdiffMax) : 2 ^ j ≤ 2 ^ 59 := by
  rcases Nat.lt_or_ge j 60 with hj | hj
  · exact Nat.pow_le_pow_right (by decide) (by omega)
  · have : 2 ^ 60 ≤ 2 ^ j := Nat.pow_le_pow_right (by decide) hj
    unfold ptrdiffMax at h
    omega

/-- A mask of storage: one less than a power of two of at least 8, and `2^59` at most. -/
private theorem mask_pow {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) (hp : 9 * (s.mask + 1) ≤ ptrdiffMax) :
    ∃ j, s.mask + 1 = 2 ^ (j + 3) ∧ s.mask + 1 ≤ 2 ^ 59 := by
  obtain ⟨k, hk⟩ := inv.1
  have k3 : 3 ≤ k := by
    rcases Nat.lt_or_ge k 3 with h | h
    · have : 2 ^ k ≤ 2 ^ 2 := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    · exact h
  refine ⟨k - 3, by rw [hk, Nat.sub_add_cancel k3], ?_⟩
  rw [hk] at hp ⊢
  exact pow_le59 hp

private theorem growthW_eq {c : Nat} (hc : c < 2 ^ 63) : growthW c = c - (c + 1) / 8 := by
  unfold growthW
  rw [Nat.mod_eq_of_lt (show c + 1 < 2 ^ 64 by omega)]
  omega

end Model

/-! ## `rehash`'s loop -/

/-- The locals `rehash`'s loop keeps: `this`, the capacity, the new block in local 2 through local 3,
and the index. -/
private def σL (pb off c b2 hbN j : Nat) : Nat → Option Cells := fun x =>
  if x = 0 then some [(0, .ptr, .ptr pb off 0)] else if x = 1 then some [(0, u64, .int c)] else
  if x = 2 then some [(0, .ptr, .ptr hbN 0 0), (8, .ptr, .ptr hbN (c + 9) 0)] else
  if x = 3 then some [(0, .ptr, .ptr b2 0 0)] else if x = 9 then some [(0, u64, .int j)] else none

/-- What `rehash` runs over: the `Map` as it was on entry, in `m0`, with storage `hb`, and the
capacity `c` it rehashes into. -/
private structure RCtx (m0 : Mem) (pb off g : Nat) (st : MapState) (hb c : Nat) : Prop where
  map : MapAt m0 pb off g st
  fresh : m0.Fresh
  h7 : 7 ≤ st.map.mask
  hbpb : hb ≠ pb
  rd8 : m0.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0)
  rd16 : m0.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0)
  sto : StorageAt m0 hb st.map
  small : 9 * (st.map.mask + 1) ≤ ptrdiffMax
  cap : CapOk c
  c7 : 7 ≤ c
  room : st.size < growthW c

/-- `rehash`'s frame at the head of its loop, after the old slots below `j`. -/
private structure LoopAt (m0 : Mem) (pb off c b2 hbN j : Nat) (s cur : TbcDs.MapM Int Int) (mz m : Mem) (L : List Nat) : Prop where
  env : Env rehashFn m0 [] (fun _ => False) [hbN] [hbN] mz m L (σL pb off c b2 hbN j)
  l2 : L[2]? = some b2
  sto : StorageAt m hbN cur
  model : RInv s c j cur
  jle : j ≤ s.mask

private theorem own_lt' {m : Mem} {b : Nat} (o : m.Own b) (fresh : m.Fresh) : b < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh b le; rw [o.1] at this; cases this


/-- Storage whose block did not change. -/
private theorem StorageAt.blk {m m' : Mem} {hb : Nat} {s : TbcDs.MapM Int Int} (h : StorageAt m hb s) (e : m'.blocks hb = m.blocks hb) :
    StorageAt m' hb s :=
  ⟨Mem.Own.of_block_eq e h.own, by rw [e]; exact h.heap, by rw [e]; exact h.size,
    fun i hi => by rw [read_of_block_eq e]; exact h.ctrl i hi,
    fun i hi k v he => by rw [read_of_block_eq e, read_of_block_eq e]; exact h.entries i hi k v he⟩

/-- Storage that a call kept, writing apart from it. -/
private theorem StorageAt.keeps {N : Nat} {m m' : Mem} {hb : Nat} {s : TbcDs.MapM Int Int} {p : Value} {n : Nat}
    (h : StorageAt m hb s) (kp : Keeps N m m' p n) (lt : hb < N) (ap : Apart p hb) : StorageAt m' hb s := by
  have rd : ∀ o ty, m'.read (.ptr hb o 0) ty = m.read (.ptr hb o 0) ty :=
    fun o ty => kp.read hb o 0 ty lt fun pb po pt e => Or.inl (ap pb po pt e)
  exact ⟨kp.own hb lt h.own, by rw [kp.kind hb lt]; exact h.heap, by rw [(kp.root hb _ lt h.own.root).2.1]; exact h.size,
    fun i hi => by rw [rd]; exact h.ctrl i hi, fun i hi k v he => by rw [rd, rd]; exact h.entries i hi k v he⟩

private theorem StorageAt.loads {m m' : Mem} {hb : Nat} {s : TbcDs.MapM Int Int} (h : StorageAt m hb s) (ld : Loads m m')
    (lt : hb < m.next) : StorageAt m' hb s :=
  h.keeps (ld.keeps .null 0) lt fun _ _ _ e => by cases e

private theorem g_wrap32 {x : Int} (h1 : -2 ^ 31 ≤ x) (h2 : x < 2 ^ 31) : (⟨32, true⟩ : IntTy).wrap x = x := by
  simp only [IntTy.wrap]
  exact Int.bmod_eq_of_le (by omega) (by omega)

private theorem g_wrap8 {x : Int} (h1 : -2 ^ 7 ≤ x) (h2 : x < 2 ^ 7) : (⟨8, true⟩ : IntTy).wrap x = x := by
  simp only [IntTy.wrap]
  exact Int.bmod_eq_of_le (by omega) (by omega)

/-- `x < 0` of an `int`. -/
private theorem g_lt32 {x : Int} (h1 : -2 ^ 31 ≤ x) (h2 : x < 2 ^ 31) :
    TbcCore.BinOp.eval .lt ⟨32, true⟩ x 0 = .ok (if x < 0 then 1 else 0) := by
  have e : (⟨32, true⟩ : IntTy).wrap x = x := g_wrap32 h1 h2
  have e0 : (⟨32, true⟩ : IntTy).wrap 0 = 0 := by decide
  simp only [TbcCore.BinOp.eval, e, e0]

private theorem ctrlByte_bounds {c : Ctrl} (h : ∀ b, c = .full b → b < 128) : -128 ≤ ctrlByte c ∧ ctrlByte c < 128 := by
  cases c with
  | full b => have := h b rfl; simp [ctrlByte]; omega
  | _ => simp [ctrlByte]

private theorem ctrlByte_neg {c : Ctrl} : ctrlByte c < 0 ↔ c.isFull = false := by
  cases c <;> simp [ctrlByte, Ctrl.isFull]



/-- The new storage, as the frame keeps it. -/
private theorem StorageAt.env {m0 mz mm : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H L : List Nat}
    {σ : Nat → Option Cells} {hbN : Nat} {s : TbcDs.MapM Int Int} (h : StorageAt mz hbN s)
    (E : Env rehashFn m0 rs own H [hbN] mz mm L σ) : StorageAt mm hbN s :=
  h.blk (E.frz hbN (by simp))


private theorem Env.zne {f : Func} {m0 mz m : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {z x bx : Nat} (hz : z ∈ Z) (hl : L[x]? = some bx) :
    z ≠ bx := fun h => E.zap z hz (h ▸ List.mem_of_getElem? hl)


private theorem countBelow_mono (p : Nat → Bool) {j : Nat} : ∀ {n : Nat}, j ≤ n → TbcDs.MapM.countBelow p j ≤ TbcDs.MapM.countBelow p n
  | 0, h => by rw [show j = 0 by omega]; exact Nat.le_refl _
  | n + 1, h => by
    rcases Nat.lt_or_ge j (n + 1) with h' | h'
    · have := countBelow_mono p (j := j) (n := n) (by omega)
      simp only [TbcDs.MapM.countBelow]; split <;> omega
    · rw [show j = n + 1 by omega]; exact Nat.le_refl _


/-- What `setControl` leaves of the new storage: slot `t`'s byte, and its copy, full. -/
private theorem sto_setc {m m' : Mem} {hbN c t b : Nat} {cur : TbcDs.MapM Int Int} (S : StorageAt m hbN cur)
    (hmc : cur.mask = c) (tlt : t < c) (lt : hbN < m.next)
    (rt : m'.read (.ptr hbN (0 + t) 0) i8 = some (.int (ctrlByte (.full b))))
    (rm : m'.read (.ptr hbN (0 + mirror c t) 0) i8 = some (.int (ctrlByte (.full b))))
    (ro : ∀ j tg ty, j + ty.width ≤ 0 + t ∨ 0 + t + 1 ≤ j → j + ty.width ≤ 0 + mirror c t ∨ 0 + mirror c t + 1 ≤ j →
      m'.read (.ptr hbN j tg) ty = m.read (.ptr hbN j tg) ty)
    (W : Writes m m' (.ptr hbN 0 0) (c + 8)) : StorageAt m' hbN (cur.set t (.full b) (cur.entries t)) := by
  refine ⟨W.keeps.own hbN lt S.own, by rw [W.keeps.kind hbN lt]; exact S.heap,
    by rw [(W.keeps.root hbN _ lt S.own.root).2.1]; exact S.size, fun i hi => ?_, fun i hi k' v' he' => ?_⟩
  · have hi' : i < c + 8 := by simpa [TbcDs.MapM.set, hmc] using hi
    simp only [TbcDs.MapM.set]
    by_cases e1 : i = t
    · subst e1; rw [ite_eq_left (Or.inl rfl)]; exact rt
    by_cases e2 : t < 7 ∧ i = cur.mask + 1 + t
    · rw [ite_eq_left (Or.inr e2)]
      have : i = mirror c t := by simp [mirror, e2.1, e2.2, hmc]
      rw [this]; exact rm
    · rw [ite_eq_right (fun h => by rcases h with h | h; exact e1 h; exact e2 h),
        ro (0 + i) 0 i8 (by simp [MemTy.width]; omega) (by simp [MemTy.width, mirror]; split <;> omega)]
      exact S.ctrl i (by rw [hmc]; omega)
  · have hi' : i < c := by simpa [TbcDs.MapM.set, hmc] using hi
    rw [TbcDs.MapM.set_entries] at he'
    have he'' : cur.entries i = some (k', v') := by
      by_cases e : i = t
      · subst e; rw [ite_eq_left rfl] at he'; exact he'
      · rw [ite_eq_right e] at he'; exact he'
    obtain ⟨r1, r2⟩ := S.entries i (by rw [hmc]; exact hi') k' v' he''
    rw [TbcDs.MapM.set_mask]
    rw [hmc] at r1 r2 ⊢
    refine ⟨?_, ?_⟩
    · rw [ro _ 0 i32 (by simp [MemTy.width]; omega) (by simp [MemTy.width, mirror]; split <;> omega)]; exact r1
    · rw [ro _ 0 i32 (by simp [MemTy.width]; omega) (by simp [MemTy.width, mirror]; split <;> omega)]; exact r2


/-- What `relocate` leaves of the new storage: slot `t`'s entry, the key and value it copied. -/
private theorem sto_reloc {N : Nat} {m m' : Mem} {hbN c t b : Nat} {cur : TbcDs.MapM Int Int} {e : Option (Int × Int)} {k0 v0 : Int}
    (S : StorageAt m hbN (cur.set t (.full b) e)) (hmc : cur.mask = c) (tlt : t < c) (lt : hbN < N)
    (kp : Keeps N m m' (.ptr hbN (c + 9 + 8 * t) 0) 8)
    (rk : m'.read (.ptr hbN (c + 9 + 8 * t) 0) i32 = some (.int k0))
    (rv : m'.read (.ptr hbN (c + 9 + 8 * t + 4) 0) i32 = some (.int v0)) :
    StorageAt m' hbN (cur.set t (.full b) (some (k0, v0))) := by
  have out : ∀ o ty, o + ty.width ≤ c + 9 + 8 * t ∨ c + 9 + 8 * t + 8 ≤ o →
      m'.read (.ptr hbN o 0) ty = m.read (.ptr hbN o 0) ty := fun o ty h =>
    kp.read hbN o 0 ty lt fun pb po pt e' => by cases e'; exact Or.inr h
  refine ⟨kp.own hbN lt S.own, by rw [kp.kind hbN lt]; exact S.heap,
    by rw [(kp.root hbN _ lt S.own.root).2.1]; exact S.size, fun i hi => ?_, fun i hi k' v' he' => ?_⟩
  · have hi' : i < c + 8 := by simpa [TbcDs.MapM.set, hmc] using hi
    rw [out _ _ (Or.inl (by simp [MemTy.width]; omega))]
    exact S.ctrl i hi
  · have hi' : i < c := by simpa [TbcDs.MapM.set, hmc] using hi
    rw [TbcDs.MapM.set_entries] at he'
    rw [TbcDs.MapM.set_mask, hmc]
    by_cases et : i = t
    · subst et; rw [ite_eq_left rfl] at he'; cases he'; exact ⟨rk, rv⟩
    · rw [ite_eq_right et] at he'
      have he'' : (cur.set t (.full b) e).entries i = some (k', v') := by rw [TbcDs.MapM.set_entries, ite_eq_right et]; exact he'
      obtain ⟨r1, r2⟩ := S.entries i hi k' v' he''
      rw [TbcDs.MapM.set_mask, hmc] at r1 r2
      have : i < t ∨ t < i := by omega
      refine ⟨?_, ?_⟩
      · rw [out _ _ (by simp [MemTy.width]; omega)]; exact r1
      · rw [out _ _ (by simp [MemTy.width]; omega)]; exact r2


private theorem idPost_val {q : Value} {m m' : Mem} {vs : List Value} {r : Outcome} (hp : IdPost q m vs r m') :
    r = .ret (some q) ∧ Loads m m' := by
  rcases r with ((_ | w) | _ | _) <;> try exact hp.elim
  obtain ⟨rfl, u⟩ := hp
  exact ⟨rfl, Loads.of_all (KeepsAll.of_blocks u.low) u.fresh u.next u.gone⟩

section Loop

variable {m0 : Mem} {pb off g : Nat} {st : MapState} {hb c : Nat}

/-- Below the frame, what `m0` read. -/
private theorem RCtx.rd (C : RCtx m0 pb off g st hb c) {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells}
    (E : Env rehashFn m0 [] (fun _ => False) H Z mz mm L σ) {b : Nat} (lt : b < m0.next) (o : Nat) (ty : MemTy) :
    mm.read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty :=
  E.inv.keeps.read b o 0 ty lt id (by simp)

private theorem RCtx.own (C : RCtx m0 pb off g st hb c) {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells}
    (E : Env rehashFn m0 [] (fun _ => False) H Z mz mm L σ) {b : Nat} (lt : b < m0.next) (h : m0.Own b) : mm.Own b :=
  E.inv.keeps.owned b lt id h

private theorem RCtx.size (C : RCtx m0 pb off g st hb c) {mm mz : Mem} {H Z L : List Nat} {σ : Nat → Option Cells}
    (E : Env rehashFn m0 [] (fun _ => False) H Z mz mm L σ) {b : Nat} (lt : b < m0.next) (h : m0.Own b) :
    (mm.blocks b).size = (m0.blocks b).size :=
  (E.inv.keeps.root b _ lt id h.root).2.1


/-- Block 3, `++index`, back to the loop's head. -/
private theorem rh_inc (C : RCtx m0 pb off g st hb c) {b2 hbN j : Nat} {cur : TbcDs.MapM Int Int} {mz m : Mem} {L : List Nat}
    {σ : Nat → Option Cells} (E : Env rehashFn m0 [] (fun _ => False) [hbN] [hbN] mz m L σ)
    (h0 : σ 0 = some [(0, .ptr, .ptr pb off 0)]) (h1 : σ 1 = some [(0, u64, .int c)])
    (h2 : σ 2 = some [(0, .ptr, .ptr hbN 0 0), (8, .ptr, .ptr hbN (c + 9) 0)]) (h3 : σ 3 = some [(0, .ptr, .ptr b2 0 0)])
    (h9 : σ 9 = some [(0, u64, .int j)]) (l2 : L[2]? = some b2) (sto : StorageAt m hbN cur)
    (model : RInv st.map c (j + 1) cur) (hj : j < st.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m', GReach program orc (GS m k (GF rehashFn L 3 0)) (GS m' k (GF rehashFn L 1 0)) ∧
      LoopAt m0 pb off c b2 hbN (j + 1) st.map cur mz m' L := by
  have Mlt : st.map.mask < 2 ^ 60 := by have := C.small; unfold ptrdiffMax at this; omega
  obtain ⟨m1, s1, E1, -⟩ := g_assign (P := program) (o := orc) (k := k) (b := 3) (i := 0) (x := 9) (v := .int (j + 1 : Nat))
    E rfl h9 rfl (rvalue_binop' (E.int (x := 9) h9 (.head _) rfl) (int_const 1)
      (g_add_eval (a := j) (b := 1) (by omega) (by decide) (by omega))) (g_u64 (by omega))
  refine ⟨m1, (GReach.one s1).step (g_goto rfl), ⟨E1.weaken fun x cs h => ?_, l2,
    sto.blk ((E1.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm), model, by omega⟩⟩
  simp only [σL] at h
  refine ⟨cs, ?_, fun _ h => h⟩
  split at h
  · cases h; subst_vars; simpa [upd] using h0
  split at h
  · cases h; subst_vars; simpa [upd] using h1
  split at h
  · cases h; subst_vars; simpa [upd] using h2
  split at h
  · cases h; subst_vars; simpa [upd] using h3
  split at h
  · cases h; subst_vars; simp [upd]
  · cases h

set_option maxHeartbeats 8000000 in
private theorem rh_iter (C : RCtx m0 pb off g st hb c) {b2 hbN j : Nat} {cur : TbcDs.MapM Int Int} {mz m : Mem} {L : List Nat}
    (LA : LoopAt m0 pb off c b2 hbN j st.map cur mz m L) (hj : j < st.map.mask) (orc : Oracle) (k : Nat) :
    ∃ m' L' mz' k' cur', GReach program orc (GS m k (GF rehashFn L 1 0)) (GS m' k' (GF rehashFn L' 1 0)) ∧
      LoopAt m0 pb off c b2 hbN (j + 1) st.map cur' mz' m' L' := by
  have E := LA.env
  have hpb : pb < m0.next := own_lt' C.map.own C.fresh
  have hhb : hb < m0.next := own_lt' C.sto.own C.fresh
  have Mlt : st.map.mask < 2 ^ 60 := by have := C.small; unfold ptrdiffMax at this; omega
  let f := rehashFn
  have hlen : L.length = 48 := by rw [E.len]; rfl
  -- Block 1: `index < mask_`.
  obtain ⟨m1, R1, E1, n1⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 1) (i := 0) (x := 11) (v := .int 1)
    E rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 9) rfl (.head _) rfl)
      (E'.atInt (r := 0) rfl (.head _) rfl (C.own E' hpb C.map.own) (by rw [C.rd E' hpb]; exact C.map.mask))
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_left hj])) rfl
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 1) (i := 2) (l := 2) rfl (E1.int (x := 11) rfl (.head _) rfl) rfl
  -- Block 2: `controlView()[index] < 0`.
  obtain ⟨m3, s3, E3, n3⟩ := g_live (P := program) (o := orc) (k := k) (b := 2) (i := 0) (x := 12) E1 rfl rfl
  obtain ⟨m4, R4, E4, n4⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 2) (i := 1) (x := 13)
    (v := .ptr m1.next 0 0) E3 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨o12, z12⟩ := E4.ownsz (x := 12) (bx := m1.next) rfl (by simp [hlen]) rfl
  have b12 := E4.below (x := 12) (bx := m1.next) (by simp [hlen])
  have alhb : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env rehashFn m0 [] (fun _ => False) [hbN] [hbN] mz' mm L' σ' →
      (mm.blocks hb).alive = true ∧ (mm.blocks hb).size = 9 * (st.map.mask + 1) :=
    fun E' => ⟨(C.own E' hhb C.sto.own).1, by rw [C.size E' hhb C.sto.own]; exact C.sto.size⟩
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := g_call (P := program) (o := orc) (k := k) (b := 2) (i := 3) (f := f)
    (dest := none) rfl (g_ops2 (E4.var (x := 13) rfl (.head _) rfl) (E4.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (controlView_correct (.ptr m1.next 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨E4.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o12.root 0,
      fun _ _ _ e => by cases e; rw [z12]; simp [LocalTy.size], C.own E4 hpb C.map.own,
      by rw [C.size E4 hpb C.map.own]; exact C.map.fits, by rw [C.rd E4 hpb]; exact C.rd8,
      by rw [C.rd E4 hpb]; exact C.map.mask, by show st.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hb, 0, rfl, (alhb E4).1⟩,
      fun _ _ _ e => by cases e; omega⟩
  rcases r5 with ((_ | _) | _ | _) <;> try exact hp5.elim
  obtain ⟨rp5, rn5, W5⟩ := hp5
  obtain ⟨k5, R5⟩ := g_back rfl ha5
  have E5 := E4.wrote (x := 12) (by simp [hlen]) rfl rfl W5 [(0, .ptr, .ptr hb 0 0), (8, u64, .int (st.map.mask + 8 : Nat))]
    (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp5; exact rn5)
  -- `controlView()[index]`, the old control byte, and whether it is negative.
  obtain ⟨m6, s6, E6, n6⟩ := g_live (P := program) (o := orc) (k := k5) (b := 2) (i := 4) (x := 14) E5 rfl rfl
  obtain ⟨o12', r12a⟩ := E6.cell (x := 12) rfl (bx := m1.next) (by simp [hlen]) (.head _)
  have r12b := (E6.cell (x := 12) rfl (bx := m1.next) (by simp [hlen]) (.tail _ (.head _))).2
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := g_call (P := program) (o := orc) (k := k5) (b := 2) (i := 5) (f := f)
    (dest := some (.var 14)) rfl (g_ops2 (E6.var (x := 13) rfl (.head _) rfl) (E6.var (x := 9) rfl (.head _) rfl))
    (by decide +kernel) (indexConstByte_correct (.ptr m1.next 0 0) hb 0 0 (st.map.mask + 8) j)
    ⟨E6.inv.fresh, rfl, by omega, o12'.root.canRead 0, r12a, r12b, (alhb E6).1, by rw [(alhb E6).2]; omega⟩
  obtain ⟨p7, rfl⟩ : ∃ p7, r7 = .ret (some p7) := by
    rcases r7 with ((_ | p7) | _ | _)
    · exact hp7.elim
    · exact ⟨p7, rfl⟩
    · exact absurd hp7.1 (by omega)
    · exact hp7.elim
  obtain ⟨-, rfl, ld7⟩ := hp7
  rw [show 0 + 1 * j = j by omega] at ha7
  obtain ⟨k7, m8, R8, E8, -⟩ := g_backv (E6.loads ld7) rfl ha7 (x := 14) rfl rfl rfl
  have cb := ctrlByte_bounds (C.map.bits j (by omega))
  have rdj : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env rehashFn m0 [] (fun _ => False) [hbN] [hbN] mz' mm L' σ' →
      mm.read (.ptr hb (j + 0) 0) i8 = some (.int (ctrlByte (st.map.control j))) :=
    fun E' => by
      rw [C.rd E' hhb, Nat.add_zero]
      have := C.sto.ctrl j (by omega)
      rwa [Nat.zero_add] at this
  obtain ⟨m9, R9, E9, -⟩ := g_live_assign (P := program) (o := orc) (k := k7) (b := 2) (i := 6) (x := 15)
    (v := .int (ctrlByte (st.map.control j))) E8 rfl rfl rfl
    (fun m' E' => rvalue_cast_eq (E'.atInt (r := 14) rfl (.head _) rfl (C.own E' hhb C.sto.own) (rdj E'))
      (g_wrap32 (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  obtain ⟨m10, R10, E10, -⟩ := g_live_assign (P := program) (o := orc) (k := k7) (b := 2) (i := 8) (x := 16)
    (v := .int (if ctrlByte (st.map.control j) < 0 then 1 else 0)) E9 rfl rfl rfl
    (fun m' E' => rvalue_binop' (E'.int (x := 15) rfl (.head _) rfl) (int_const 0) (g_lt32 (by omega) (by omega)))
    (by split <;> rfl)
  obtain ⟨m11, s11, E11, -⟩ := g_dead (P := program) (o := orc) (k := k7) (b := 2) (i := 10) (x := 12) E10 rfl
    (by rw [E10.len]; decide)
  have hN := E.hlt (z := hbN) (by simp)
  have S7 : StorageAt m7 hbN cur :=
    (((LA.sto.blk ((E4.frz hbN (by simp)).trans (E.frz hbN (by simp)).symm)).keeps W5.keeps
      (by have := E4.zlt hbN (by simp); omega) (fun _ _ _ e h => by cases e; omega)).blk
      (E6.frz hbN (by simp))).loads ld7 (by have := E6.zlt hbN (by simp); omega)
  have sto11' : StorageAt m11 hbN cur := S7.env E11
  by_cases hf : (st.map.control j).isFull = true
  · have pos : ¬ ctrlByte (st.map.control j) < 0 := fun h => by rw [ctrlByte_neg] at h; rw [h] at hf; cases hf
    have s12 := g_br (P := program) (o := orc) (k := k7) (b := 2) (i := 11) (l := 5) rfl
      (E11.int (x := 16) rfl (.head _) rfl) (by rw [ite_eq_right pos]; rfl)
    obtain ⟨⟨k0, v0⟩, he⟩ : ∃ e, st.map.entries j = some e := Option.isSome_iff_exists.1 (C.map.inv.2.2.2 j hj hf)
    have hk := C.map.keys j hj k0 v0 he
    obtain ⟨rk, rv⟩ := C.sto.entries j hj k0 v0 he
    -- Block 5: the key's hash, through `entriesView()[index]`.
    obtain ⟨m13, s13, E13, n13⟩ := g_live (P := program) (o := orc) (k := k7) (b := 5) (i := 0) (x := 17) E11 rfl rfl
    obtain ⟨m14, s14, E14, n14⟩ := g_live (P := program) (o := orc) (k := k7) (b := 5) (i := 1) (x := 18) E13 rfl rfl
    obtain ⟨m15, R15, E15, n15⟩ := g_live_assign (P := program) (o := orc) (k := k7) (b := 5) (i := 2) (x := 19)
      (v := .ptr m13.next 0 0) E14 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨o18, z18⟩ := E15.ownsz (x := 18) (bx := m13.next) rfl (by simp [hlen]) rfl
    have b18 := E15.below (x := 18) (bx := m13.next) (by simp [hlen])
    obtain ⟨n16, r16, m16, hp16, ha16⟩ := g_call (P := program) (o := orc) (k := k7) (b := 5) (i := 4) (f := f)
      (dest := none) rfl (g_ops2 (E15.var (x := 19) rfl (.head _) rfl) (E15.var (x := 0) rfl (.head _) rfl))
      (by decide +kernel) (entriesView_correct (.ptr m13.next 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
      ⟨E15.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o18.root 0,
        fun _ _ _ e => by cases e; rw [z18]; simp [LocalTy.size], C.own E15 hpb C.map.own,
        by rw [C.size E15 hpb C.map.own]; exact C.map.fits, by rw [C.rd E15 hpb]; exact C.rd16,
        by rw [C.rd E15 hpb]; exact C.map.mask, by show st.map.mask < 2 ^ 64; omega,
        Or.inr ⟨hb, st.map.mask + 9, rfl, (alhb E15).1⟩, fun _ _ _ e => by cases e; omega⟩
    rcases r16 with ((_ | _) | _ | _) <;> try exact hp16.elim
    obtain ⟨rp16, rn16, W16⟩ := hp16
    obtain ⟨k16, R16⟩ := g_back rfl ha16
    have E16 := E15.wrote (x := 18) (by simp [hlen]) rfl rfl W16
      [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp16; exact rn16)
    obtain ⟨m17, s17, E17, n17⟩ := g_live (P := program) (o := orc) (k := k16) (b := 5) (i := 5) (x := 20) E16 rfl rfl
    obtain ⟨o18', r18a⟩ := E17.cell (x := 18) rfl (bx := m13.next) (by simp [hlen]) (.head _)
    have r18b := (E17.cell (x := 18) rfl (bx := m13.next) (by simp [hlen]) (.tail _ (.head _))).2
    obtain ⟨n18, r18, m18, hp18, ha18⟩ := g_call (P := program) (o := orc) (k := k16) (b := 5) (i := 6) (f := f)
      (dest := some (.var 20)) rfl (g_ops2 (E17.var (x := 19) rfl (.head _) rfl) (E17.var (x := 9) rfl (.head _) rfl))
      (by decide +kernel) (indexConstEntry_correct (.ptr m13.next 0 0) hb (st.map.mask + 9) 0 st.map.mask j)
      ⟨E17.inv.fresh, rfl, by omega, o18'.root.canRead 0, r18a, r18b, (alhb E17).1, by rw [(alhb E17).2]; omega⟩
    obtain ⟨p18, rfl⟩ : ∃ p, r18 = .ret (some p) := by
      rcases r18 with ((_ | p) | _ | _)
      · exact hp18.elim
      · exact ⟨p, rfl⟩
      · exact absurd hp18.1 (by omega)
      · exact hp18.elim
    obtain ⟨-, rfl, ld18⟩ := hp18
    obtain ⟨k18, m19, R19, E19, n19⟩ := g_backv (E17.loads ld18) rfl ha18 (x := 20) rfl rfl rfl
    obtain ⟨m20, s20, E20, n20⟩ := g_live (P := program) (o := orc) (k := k18) (b := 5) (i := 7) (x := 21) E19 rfl rfl
    obtain ⟨n21, r21, m21, hp21, ha21⟩ := g_call (P := program) (o := orc) (k := k18) (b := 5) (i := 8) (f := f)
      (dest := some (.var 21)) rfl (g_ops1 (E20.at (r := 20) (off := 0) rfl (.head _) rfl (C.own E20 hhb C.sto.own)
        (by rw [C.rd E20 hhb, Nat.add_zero]; exact rk)))
      (by decide +kernel) (hashOf_correct k0 hk.1) ⟨E20.inv.fresh, rfl⟩
    obtain ⟨rfl, ld21⟩ := retPost_val hp21
    have hlt := LocateProof.hashOf_lt k0
    obtain ⟨k21, m22, R22, E22, n22⟩ := g_backv (E20.loads ld21) rfl ha21 (x := 21) rfl rfl (g_u64 hlt)
    obtain ⟨m23, s23, E23, n23⟩ := g_assign (P := program) (o := orc) (k := k21) (f := f) (b := 5) (i := 9) (x := 17)
      (v := .int (hashOf k0 : Nat)) E22 rfl rfl rfl (rvalue_use (E22.var (x := 21) rfl (.head _) rfl)) (g_u64 hlt)
    obtain ⟨m24, s24, E24, n24⟩ := g_dead (P := program) (o := orc) (k := k21) (b := 5) (i := 10) (x := 18) E23 rfl
      (by rw [E23.len]; decide)
    -- The new block, through local 2.
    have cap := C.cap
    have hcl := cap.2
    have hmc := LA.model.mask
    obtain ⟨o2, r2a⟩ := E24.cell (x := 2) rfl (bx := b2) (by simp [LA.l2]) (.head _)
    have b2lt := E24.below (x := 2) (bx := b2) (by simp [LA.l2])
    have rd3 : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env rehashFn m0 [] (fun _ => False) [hbN] [hbN] mz' mm L' σ' →
        σ' 2 = some [(0, .ptr, .ptr hbN 0 0), (8, .ptr, .ptr hbN (c + 9) 0)] → L'[2]? = some b2 →
        mm.Own b2 ∧ mm.read (.ptr b2 (0 + 0) 0) .ptr = some (.ptr hbN 0 0) ∧
          mm.read (.ptr b2 (0 + 8) 0) .ptr = some (.ptr hbN (c + 9) 0) := fun E' h2 l2 =>
      ⟨(E'.cell h2 l2 (.head _)).1, (E'.cell h2 l2 (.head _)).2, (E'.cell h2 l2 (.tail _ (.head _))).2⟩
    -- `firstFree(spanOver<const int8_t>(control, controlBytes(capacity)), hash)`.
    obtain ⟨m25, s25, E25, n25⟩ := g_live (P := program) (o := orc) (k := k21) (b := 5) (i := 11) (x := 22) E24 rfl rfl
    obtain ⟨m26, s26, E26, n26⟩ := g_live (P := program) (o := orc) (k := k21) (b := 5) (i := 12) (x := 23) E25 rfl rfl
    obtain ⟨m27, R27, E27, n27⟩ := g_live_assign (P := program) (o := orc) (k := k21) (b := 5) (i := 13) (x := 24)
      (v := .ptr m25.next 0 0) E26 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨m28, R28, E28, n28⟩ := g_live_assign (P := program) (o := orc) (k := k21) (b := 5) (i := 15) (x := 25)
      (v := .ptr hbN 0 0) E27 rfl rfl rfl (fun m' E' => by
        obtain ⟨o, r0, -⟩ := rd3 E' rfl (by simp [LA.l2])
        exact rvalue_use (E'.at (r := 3) rfl (.head _) rfl o r0)) rfl
    obtain ⟨m29, s29, E29, n29⟩ := g_live (P := program) (o := orc) (k := k21) (b := 5) (i := 17) (x := 26) E28 rfl rfl
    obtain ⟨n30, r30, m30, hp30, ha30⟩ := g_call (P := program) (o := orc) (k := k21) (b := 5) (i := 18) (f := f)
      (dest := some (.var 26)) rfl (g_ops1 (E29.var (x := 1) rfl (.head _) rfl))
      (by decide +kernel) (controlBytes_correct c (by omega)) ⟨E29.inv.fresh, rfl⟩
    obtain ⟨rfl, ld30⟩ := retPost_val hp30
    have hc8 : ((c : Int) + 8) % 2 ^ 64 = ((c + 8 : Nat) : Int) := by omega
    rw [hc8] at ha30
    obtain ⟨k30, m31, R31, E31, n31⟩ := g_backv (E29.loads ld30) rfl ha30 (x := 26) rfl rfl (g_u64 (by omega))
    have S21 : StorageAt m21 hbN cur :=
      ((((S7.env E15).keeps W16.keeps (by have := E15.zlt hbN (by simp); omega)
        (fun _ _ _ e h => by cases e; exact E15.zne (x := 18) (bx := m13.next) (by simp) (by simp [hlen]) h)).env E17).loads ld18 (by have := E17.zlt hbN (by simp); omega)).env E20
        |>.loads ld21 (by have := E20.zlt hbN (by simp); omega)
    have S30 : StorageAt m30 hbN cur := (S21.env E29).loads ld30 (by have := E29.zlt hbN (by simp); omega)
    have S31 : StorageAt m31 hbN cur := S30.env E31
    obtain ⟨o23, z23⟩ := E31.ownsz (x := 23) (bx := m25.next) rfl (by simp [hlen]) rfl
    have b23 := E31.below (x := 23) (bx := m25.next) (by simp [hlen])
    have hN := E.hlt (z := hbN) (by simp)
    obtain ⟨n32, r32, m32, hp32, ha32⟩ := g_call (P := program) (o := orc) (k := k30) (b := 5) (i := 19) (f := f)
      (dest := none) rfl (g_ops3 (E31.var (x := 24) rfl (.head _) rfl) (E31.var (x := 25) rfl (.head _) rfl)
        (E31.var (x := 26) rfl (.head _) rfl))
      (by decide +kernel) (spanOverConstByte_correct (.ptr m25.next 0 0) (.ptr hbN 0 0) (c + 8))
      ⟨E31.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o23.root 0,
        fun _ _ _ e => by cases e; rw [z23]; simp [LocalTy.size], by omega,
        Or.inr ⟨hbN, 0, 0, rfl, S31.own.1⟩⟩
    rcases r32 with ((_ | _) | _ | _) <;> try exact hp32.elim
    obtain ⟨rp32, rn32, W32⟩ := hp32
    obtain ⟨k32, R32⟩ := g_back rfl ha32
    have E32 := E31.wrote (x := 23) (by simp [hlen]) rfl rfl W32 [(0, .ptr, .ptr hbN 0 0), (8, u64, .int (c + 8 : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp32; exact rn32)
    have S32 : StorageAt m32 hbN cur := S31.keeps W32.keeps (by have := E31.zlt hbN (by simp); omega)
      (fun _ _ _ e h => by cases e; exact E31.zne (x := 23) (bx := m25.next) (by simp) (by simp [hlen]) h)
    have gle : growthW c ≤ c := by rw [growthW_eq (by omega)]; omega
    have fcnt : cur.fullCount < c := by
      rw [LA.model.full]
      have := countBelow_mono (fun i => (st.map.control i).isFull) (j := j) (n := st.map.mask) (by omega)
      have := C.map.count; have := C.room
      unfold TbcDs.MapM.fullCount at *; omega
    obtain ⟨e0, he0, hemp⟩ := TbcDs.MapM.empty_of_count (m := cur) (by have := LA.model.count; omega)
    obtain ⟨o23', r23a⟩ := E32.cell (x := 23) rfl (bx := m25.next) (by simp [hlen]) (.head _)
    have r23b := (E32.cell (x := 23) rfl (bx := m25.next) (by simp [hlen]) (.tail _ (.head _))).2
    obtain ⟨n33, r33, m33, hp33, ha33⟩ := g_call (P := program) (o := orc) (k := k32) (b := 5) (i := 20) (f := f)
      (dest := some (.var 22)) rfl
      (g_ops3 (E32.at (r := 24) (off := 0) rfl (.head _) rfl o23' r23a) (E32.at (r := 24) (off := 8) rfl (.head _) rfl o23' r23b)
        (E32.var (x := 17) rfl (.head _) rfl))
      (by decide +kernel) (firstFree_correct hbN 0 cur (hashOf k0))
      ⟨E32.inv.fresh, by rw [hmc]; simp, hlt, LA.model.inv, by rw [hmc]; exact C.c7, by rw [hmc]; omega,
        ⟨e0, he0, hemp⟩, by rw [hmc]; exact LA.model.bits, S32.ctrl, S32.own.1,
        S32.own.root.canRead 0, by rw [S32.size, hmc]; omega⟩
    obtain ⟨t, rfl, ld33, fuel, ht⟩ : ∃ t, r33 = .ret (some (.int (t : Nat))) ∧ Loads m32 m33 ∧
        ∃ fuel, cur.firstFree fuel (start c k0) 0 = some t := by
      rcases r33 with ((_ | v) | _ | _) <;> try exact hp33.elim
      cases v with
      | int i =>
        obtain ⟨ld, fuel, n, rfl, hn⟩ := hp33
        exact ⟨n, rfl, ld, fuel, by rw [hmc] at hn; exact hn⟩
      | _ => exact hp33.elim
    obtain ⟨tlt, temp, model'⟩ := LA.model.put C.map.unique hj hf he hk ht C.c7
    obtain ⟨k33, m34, R34, E34, n34⟩ := g_backv (E32.loads ld33) rfl ha33 (x := 22) rfl rfl (g_u64 (by omega))
    have S33 : StorageAt m33 hbN cur := S32.loads ld33 (E32.zlt hbN (by simp))
    obtain ⟨m35, s35, E35, n35⟩ := g_dead (P := program) (o := orc) (k := k33) (b := 5) (i := 21) (x := 23) E34 rfl
      (by rw [E34.len]; decide)
    -- `setControl(spanOver(control, controlBytes(capacity)), target, tagOf(hash))`.
    obtain ⟨m36, s36, E36, n36⟩ := g_live (P := program) (o := orc) (k := k33) (b := 5) (i := 22) (x := 27) E35 rfl rfl
    obtain ⟨m37, R37, E37, n37⟩ := g_live_assign (P := program) (o := orc) (k := k33) (b := 5) (i := 23) (x := 28)
      (v := .ptr m35.next 0 0) E36 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨m38, R38, E38, n38⟩ := g_live_assign (P := program) (o := orc) (k := k33) (b := 5) (i := 25) (x := 29)
      (v := .ptr hbN 0 0) E37 rfl rfl rfl (fun m' E' => by
        obtain ⟨o, r0, -⟩ := rd3 E' rfl (by simp [LA.l2])
        exact rvalue_use (E'.at (r := 3) rfl (.head _) rfl o r0)) rfl
    obtain ⟨m39, s39, E39, n39⟩ := g_live (P := program) (o := orc) (k := k33) (b := 5) (i := 27) (x := 30) E38 rfl rfl
    obtain ⟨n40, r40, m40, hp40, ha40⟩ := g_call (P := program) (o := orc) (k := k33) (b := 5) (i := 28) (f := f)
      (dest := some (.var 30)) rfl (g_ops1 (E39.var (x := 1) rfl (.head _) rfl))
      (by decide +kernel) (controlBytes_correct c (by omega)) ⟨E39.inv.fresh, rfl⟩
    obtain ⟨rfl, ld40⟩ := retPost_val hp40
    rw [hc8] at ha40
    obtain ⟨k40, m41, R41, E41, n41⟩ := g_backv (E39.loads ld40) rfl ha40 (x := 30) rfl rfl (g_u64 (by omega))
    have S41 : StorageAt m41 hbN cur :=
      (((S33.env E39).loads ld40 (by have := E39.zlt hbN (by simp); omega))).env E41
    obtain ⟨o27, z27⟩ := E41.ownsz (x := 27) (bx := m35.next) rfl (by simp [hlen]) rfl
    obtain ⟨n42, r42, m42, hp42, ha42⟩ := g_call (P := program) (o := orc) (k := k40) (b := 5) (i := 29) (f := f)
      (dest := none) rfl (g_ops3 (E41.var (x := 28) rfl (.head _) rfl) (E41.var (x := 29) rfl (.head _) rfl)
        (E41.var (x := 30) rfl (.head _) rfl))
      (by decide +kernel) (spanOverByte_correct (.ptr m35.next 0 0) (.ptr hbN 0 0) (c + 8))
      ⟨E41.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o27.root 0,
        fun _ _ _ e => by cases e; rw [z27]; simp [LocalTy.size], by omega, Or.inr ⟨hbN, 0, 0, rfl, S41.own.1⟩⟩
    rcases r42 with ((_ | _) | _ | _) <;> try exact hp42.elim
    obtain ⟨rp42, rn42, W42⟩ := hp42
    obtain ⟨k42, R42⟩ := g_back rfl ha42
    have E42 := E41.wrote (x := 27) (by simp [hlen]) rfl rfl W42 [(0, .ptr, .ptr hbN 0 0), (8, u64, .int (c + 8 : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp42; exact rn42)
    have S42 : StorageAt m42 hbN cur := S41.keeps W42.keeps (by have := E41.zlt hbN (by simp); omega)
      (fun _ _ _ e h => by cases e; exact E41.zne (x := 27) (bx := m35.next) (by simp) (by simp [hlen]) h)
    obtain ⟨o27', r27a⟩ := E42.cell (x := 27) rfl (bx := m35.next) (by simp [hlen]) (.head _)
    have r27b := (E42.cell (x := 27) rfl (bx := m35.next) (by simp [hlen]) (.tail _ (.head _))).2
    obtain ⟨m43, R43, E43, n43⟩ := g_live_assign (P := program) (o := orc) (k := k42) (b := 5) (i := 30) (x := 31)
      (v := .ptr hbN 0 0) E42 rfl rfl rfl (fun m' E' => by
        obtain ⟨o, r0⟩ := E'.cell (x := 27) rfl (bx := m35.next) (by simp [hlen]) (.head _)
        exact rvalue_use (E'.at (r := 28) (off := 0) rfl (.head _) rfl o r0)) rfl
    obtain ⟨m44, R44, E44, n44⟩ := g_live_assign (P := program) (o := orc) (k := k42) (b := 5) (i := 32) (x := 32)
      (v := .int (c + 8 : Nat)) E43 rfl rfl rfl (fun m' E' => by
        obtain ⟨o, r0⟩ := E'.cell (x := 27) rfl (bx := m35.next) (by simp [hlen]) (.tail _ (.head _))
        exact rvalue_use (E'.at (r := 28) (off := 8) rfl (.head _) rfl o r0)) (g_u64 (by omega))
    obtain ⟨m45, R45, E45, n45⟩ := g_live_assign (P := program) (o := orc) (k := k42) (b := 5) (i := 34) (x := 33)
      (v := .int (t : Nat)) E44 rfl rfl rfl (fun m' E' => rvalue_use (E'.var (x := 22) rfl (.head _) rfl)) (g_u64 (by omega))
    obtain ⟨m46, s46, E46, n46⟩ := g_live (P := program) (o := orc) (k := k42) (b := 5) (i := 36) (x := 34) E45 rfl rfl
    obtain ⟨n47, r47, m47, hp47, ha47⟩ := g_call (P := program) (o := orc) (k := k42) (b := 5) (i := 37) (f := f)
      (dest := some (.var 34)) rfl (g_ops1 (E46.var (x := 17) rfl (.head _) rfl))
      (by decide +kernel) (tagOf_correct (hashOf k0) hlt) ⟨E46.inv.fresh, rfl⟩
    obtain ⟨rfl, ld47⟩ := retPost_val hp47
    have tlt' : hashOf k0 % 128 < 128 := Nat.mod_lt _ (by decide)
    obtain ⟨k47, m48, R48, E48, n48⟩ := g_backv (E46.loads ld47) rfl ha47 (x := 34) rfl rfl
      (by simp [MemTy.admits, IntTy.holds]; omega)
    have S47 : StorageAt m47 hbN cur := (S42.env E46).loads ld47 (by have := E46.zlt hbN (by simp); omega)
    obtain ⟨m49, R49, E49, n49⟩ := g_live_assign (P := program) (o := orc) (k := k47) (b := 5) (i := 38) (x := 35)
      (v := .int (tag k0 : Nat)) E48 rfl rfl rfl (fun m' E' => rvalue_cast_eq (E'.int (x := 34) rfl (.head _) rfl)
        (g_wrap8 (by omega) (by show ((hashOf k0 % 128 : Nat) : Int) < 2 ^ 7; omega)))
      (by show (MemTy.int ⟨8, true⟩).admits (.int ((hashOf k0 % 128 : Nat) : Int)) = true
          simp [MemTy.admits, IntTy.holds]; omega)
    have S49 : StorageAt m49 hbN cur := S47.env E49
    have tg : (tag k0 : Int) < 128 := by show ((hashOf k0 % 128 : Nat) : Int) < 128; omega
    obtain ⟨n50, r50, m50, hp50, ha50⟩ := g_call (P := program) (o := orc) (k := k47) (b := 5) (i := 40) (f := f)
      (dest := none) rfl (g_ops4 (E49.var (x := 31) rfl (.head _) rfl) (E49.var (x := 32) rfl (.head _) rfl)
        (E49.var (x := 33) rfl (.head _) rfl) (E49.var (x := 35) rfl (.head _) rfl))
      (by decide +kernel) (setControl_correct hbN 0 c t (tag k0 : Nat))
      ⟨E49.inv.fresh, by simp, ⟨_, (cap.1.choose_spec)⟩, C.c7, by omega, tlt, by omega, tg,
        TbcHeap.Lowered.BoxInt.Mem.Root.canWrite S49.own.root 0, by rw [S49.size]; omega⟩
    rcases r50 with ((_ | _) | _ | _) <;> try exact hp50.elim
    obtain ⟨rt50, rm50, ro50, W50⟩ := hp50
    obtain ⟨k50, R50⟩ := g_back rfl ha50
    have E50 := E49.keeps W50.keeps W50.fresh W50.dead W50.next (Or.inl fun _ _ _ e => by cases e; exact hN.1)
      (fun pb' po pt e x cs hx hl => by cases e; exact E49.zne (z := hbN) (by simp) hl rfl)
    -- The new block after `setControl`: the slot's byte and its copy, the rest as it was.
    have lt49 : hbN < m49.next := E49.zlt hbN (by simp)
    have S50 : StorageAt m50 hbN (cur.set t (.full (tag k0)) (cur.entries t)) :=
      sto_setc S49 hmc tlt lt49 (by simpa [ctrlByte] using rt50) (by simpa [ctrlByte] using rm50) ro50 W50
    obtain ⟨m51, s51, E51, n51⟩ := g_dead (P := program) (o := orc) (k := k50) (b := 5) (i := 41) (x := 27) E50 rfl
      (by rw [E50.len]; decide)
    -- `&spanOver(entries, capacity)[target]`.
    obtain ⟨m52, s52, E52, n52⟩ := g_live (P := program) (o := orc) (k := k50) (b := 5) (i := 42) (x := 36) E51 rfl rfl
    obtain ⟨m53, R53, E53, n53⟩ := g_live_assign (P := program) (o := orc) (k := k50) (b := 5) (i := 43) (x := 37)
      (v := .ptr m51.next 0 0) E52 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    have S53 : StorageAt m53 hbN (cur.set t (.full (tag k0)) (cur.entries t)) := S50.env E53
    obtain ⟨o36, z36⟩ := E53.ownsz (x := 36) (bx := m51.next) rfl (by simp [hlen]) rfl
    obtain ⟨o2', -, r2b⟩ := rd3 E53 rfl (by simp [LA.l2])
    obtain ⟨n54, r54, m54, hp54, ha54⟩ := g_call (P := program) (o := orc) (k := k50) (b := 5) (i := 45) (f := f)
      (dest := none) rfl (g_ops3 (E53.var (x := 37) rfl (.head _) rfl) (E53.at (r := 3) (off := 8) rfl (.head _) rfl o2' r2b)
        (E53.var (x := 1) rfl (.head _) rfl))
      (by decide +kernel) (spanOverEntry_correct (.ptr m51.next 0 0) (.ptr hbN (c + 9) 0) c)
      ⟨E53.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o36.root 0,
        fun _ _ _ e => by cases e; rw [z36]; simp [LocalTy.size], by omega, Or.inr ⟨hbN, c + 9, 0, rfl, S53.own.1⟩⟩
    rcases r54 with ((_ | _) | _ | _) <;> try exact hp54.elim
    obtain ⟨rp54, rn54, W54⟩ := hp54
    obtain ⟨k54, R54⟩ := g_back rfl ha54
    have E54 := E53.wrote (x := 36) (by simp [hlen]) rfl rfl W54 [(0, .ptr, .ptr hbN (c + 9) 0), (8, u64, .int (c : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp54; exact rn54)
    have S54 : StorageAt m54 hbN (cur.set t (.full (tag k0)) (cur.entries t)) :=
      S53.keeps W54.keeps (E53.zlt hbN (by simp))
        (fun _ _ _ e h => by cases e; exact E53.zne (x := 36) (bx := m51.next) (by simp) (by simp [hlen]) h)
    obtain ⟨m55, s55, E55, n55⟩ := g_live (P := program) (o := orc) (k := k54) (b := 5) (i := 46) (x := 38) E54 rfl rfl
    obtain ⟨o36', r36a⟩ := E55.cell (x := 36) rfl (bx := m51.next) (by simp [hlen]) (.head _)
    have r36b := (E55.cell (x := 36) rfl (bx := m51.next) (by simp [hlen]) (.tail _ (.head _))).2
    have S55 := S54.env E55
    obtain ⟨n56, r56, m56, hp56, ha56⟩ := g_call (P := program) (o := orc) (k := k54) (b := 5) (i := 47) (f := f)
      (dest := some (.var 38)) rfl (g_ops2 (E55.var (x := 37) rfl (.head _) rfl) (E55.var (x := 22) rfl (.head _) rfl))
      (by decide +kernel) (indexEntry_correct (.ptr m51.next 0 0) hbN (c + 9) 0 c t)
      ⟨E55.inv.fresh, rfl, by omega, o36'.root.canRead 0, r36a, r36b, S55.own.1, by rw [S55.size, TbcDs.MapM.set_mask, hmc]; omega⟩
    obtain ⟨p56, rfl⟩ : ∃ p, r56 = .ret (some p) := by
      rcases r56 with ((_ | p) | _ | _)
      · exact hp56.elim
      · exact ⟨p, rfl⟩
      · exact absurd hp56.1 (by omega)
      · exact hp56.elim
    obtain ⟨-, rfl, ld56⟩ := hp56
    obtain ⟨k56, m57, R57, E57, n57⟩ := g_backv (E55.loads ld56) rfl ha56 (x := 38) rfl rfl rfl
    have S56 := S55.loads ld56 (E55.zlt hbN (by simp))
    obtain ⟨m58, s58, E58, n58⟩ := g_live (P := program) (o := orc) (k := k56) (b := 5) (i := 48) (x := 39) E57 rfl rfl
    obtain ⟨n59, r59, m59, hp59, ha59⟩ := g_call (P := program) (o := orc) (k := k56) (b := 5) (i := 49) (f := f)
      (dest := some (.var 39)) rfl (g_ops1 (E58.var (x := 38) rfl (.head _) rfl))
      (by decide +kernel) (rawEntry_correct (.ptr hbN (c + 9 + 8 * t) 0)) ⟨E58.inv.fresh, rfl, rfl⟩
    obtain ⟨rfl, ld59⟩ := idPost_val hp59
    obtain ⟨k59, m60, R60, E60, n60⟩ := g_backv (E58.loads ld59) rfl ha59 (x := 39) rfl rfl rfl
    have S59 := (S56.env E58).loads ld59 (E58.zlt hbN (by simp))
    -- `&entriesMut()[index]`, the old entry.
    obtain ⟨m61, s61, E61, n61⟩ := g_live (P := program) (o := orc) (k := k59) (b := 5) (i := 50) (x := 40) E60 rfl rfl
    obtain ⟨m62, R62, E62, n62⟩ := g_live_assign (P := program) (o := orc) (k := k59) (b := 5) (i := 51) (x := 41)
      (v := .ptr m60.next 0 0) E61 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨o40, z40⟩ := E62.ownsz (x := 40) (bx := m60.next) rfl (by simp [hlen]) rfl
    have b40 := E62.below (x := 40) (bx := m60.next) (by simp [hlen])
    obtain ⟨n63, r63, m63, hp63, ha63⟩ := g_call (P := program) (o := orc) (k := k59) (b := 5) (i := 53) (f := f)
      (dest := none) rfl (g_ops2 (E62.var (x := 41) rfl (.head _) rfl) (E62.var (x := 0) rfl (.head _) rfl))
      (by decide +kernel) (entriesMut_correct (.ptr m60.next 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
      ⟨E62.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o40.root 0,
        fun _ _ _ e => by cases e; rw [z40]; simp [LocalTy.size], C.own E62 hpb C.map.own,
        by rw [C.size E62 hpb C.map.own]; exact C.map.fits, by rw [C.rd E62 hpb]; exact C.rd16,
        by rw [C.rd E62 hpb]; exact C.map.mask, by show st.map.mask < 2 ^ 64; omega,
        Or.inr ⟨hb, st.map.mask + 9, rfl, (alhb E62).1⟩, fun _ _ _ e => by cases e; omega⟩
    rcases r63 with ((_ | _) | _ | _) <;> try exact hp63.elim
    obtain ⟨rp63, rn63, W63⟩ := hp63
    obtain ⟨k63, R63⟩ := g_back rfl ha63
    have E63 := E62.wrote (x := 40) (by simp [hlen]) rfl rfl W63
      [(0, .ptr, .ptr hb (st.map.mask + 9) 0), (8, u64, .int (st.map.mask : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp63; exact rn63)
    have S63 := (S59.env E62).keeps W63.keeps (E62.zlt hbN (by simp))
      (fun _ _ _ e h => by cases e; exact E62.zne (x := 40) (bx := m60.next) (by simp) (by simp [hlen]) h)
    obtain ⟨m64, s64, E64, n64⟩ := g_live (P := program) (o := orc) (k := k63) (b := 5) (i := 54) (x := 42) E63 rfl rfl
    obtain ⟨o40', r40a⟩ := E64.cell (x := 40) rfl (bx := m60.next) (by simp [hlen]) (.head _)
    have r40b := (E64.cell (x := 40) rfl (bx := m60.next) (by simp [hlen]) (.tail _ (.head _))).2
    obtain ⟨n65, r65, m65, hp65, ha65⟩ := g_call (P := program) (o := orc) (k := k63) (b := 5) (i := 55) (f := f)
      (dest := some (.var 42)) rfl (g_ops2 (E64.var (x := 41) rfl (.head _) rfl) (E64.var (x := 9) rfl (.head _) rfl))
      (by decide +kernel) (indexEntry_correct (.ptr m60.next 0 0) hb (st.map.mask + 9) 0 st.map.mask j)
      ⟨E64.inv.fresh, rfl, by omega, o40'.root.canRead 0, r40a, r40b, (alhb E64).1, by rw [(alhb E64).2]; omega⟩
    obtain ⟨p65, rfl⟩ : ∃ p, r65 = .ret (some p) := by
      rcases r65 with ((_ | p) | _ | _)
      · exact hp65.elim
      · exact ⟨p, rfl⟩
      · exact absurd hp65.1 (by omega)
      · exact hp65.elim
    obtain ⟨-, rfl, ld65⟩ := hp65
    obtain ⟨k65, m66, R66, E66, n66⟩ := g_backv (E64.loads ld65) rfl ha65 (x := 42) rfl rfl rfl
    have S65 := (S63.env E64).loads ld65 (E64.zlt hbN (by simp))
    obtain ⟨m67, s67, E67, n67⟩ := g_live (P := program) (o := orc) (k := k65) (b := 5) (i := 56) (x := 43) E66 rfl rfl
    obtain ⟨n68, r68, m68, hp68, ha68⟩ := g_call (P := program) (o := orc) (k := k65) (b := 5) (i := 57) (f := f)
      (dest := some (.var 43)) rfl (g_ops1 (E67.var (x := 42) rfl (.head _) rfl))
      (by decide +kernel) (rawEntry_correct (.ptr hb (st.map.mask + 9 + 8 * j) 0)) ⟨E67.inv.fresh, rfl, rfl⟩
    obtain ⟨rfl, ld68⟩ := idPost_val hp68
    obtain ⟨k68, m69, R69, E69, n69⟩ := g_backv (E67.loads ld68) rfl ha68 (x := 43) rfl rfl rfl
    have S68 := (S65.env E67).loads ld68 (E67.zlt hbN (by simp))
    have S69 := S68.env E69
    -- `relocate(target, source)`.
    have hbne : hbN ≠ hb := by omega
    obtain ⟨n70, r70, m70, hp70, ha70⟩ := g_call (P := program) (o := orc) (k := k68) (b := 5) (i := 58) (f := f)
      (dest := none) rfl (g_ops2 (E69.var (x := 39) rfl (.head _) rfl) (E69.var (x := 43) rfl (.head _) rfl))
      (by decide +kernel) (relocate_grow hbN (c + 9 + 8 * t) hb (st.map.mask + 9 + 8 * j))
      ⟨E69.inv.fresh, rfl, hbne, S69.own, C.own E69 hhb C.sto.own,
        by rw [S69.size, TbcDs.MapM.set_mask, hmc]; omega, by rw [(alhb E69).2]; omega⟩
    rcases r70 with ((_ | _) | _ | _) <;> try exact hp70.elim
    obtain ⟨cp70, kp70, -, fr70, dd70, nx70⟩ := hp70
    obtain ⟨k70, R70⟩ := g_back rfl ha70
    have E70 := E69.keeps kp70 fr70 dd70 nx70 (Or.inl fun _ _ _ e => by cases e; exact hN.1)
      (fun pb' po pt e x cs hx hl => by cases e; exact E69.zne (z := hbN) (by simp) hl rfl)
    have S70 : StorageAt m70 hbN (cur.set t (.full (tag k0)) (some (k0, v0))) :=
      sto_reloc S69 hmc tlt (E69.zlt hbN (by simp)) kp70
        (by rw [← Nat.add_zero (c + 9 + 8 * t), cp70 0 i32 (by simp [MemTy.width]), C.rd E69 hhb, Nat.add_zero]; exact rk)
        (by rw [cp70 4 i32 (by simp [MemTy.width]), C.rd E69 hhb]; exact rv)
    obtain ⟨m71, s71, E71, n71⟩ := g_dead (P := program) (o := orc) (k := k70) (b := 5) (i := 59) (x := 36) E70 rfl
      (by rw [E70.len]; decide)
    obtain ⟨m72, s72, E72, n72⟩ := g_dead (P := program) (o := orc) (k := k70) (b := 5) (i := 60) (x := 40) E71 rfl
      (by rw [E71.len]; decide)
    obtain ⟨m', R', LA'⟩ := rh_inc C E72 rfl rfl rfl rfl rfl (by simp [LA.l2]) (S70.env E72) model' hj orc k70
    refine ⟨m', _, _, k70, _, ?_, LA'⟩
    exact R1.step s2 |>.step s3 |>.trans R4 |>.trans R5 |>.step s6 |>.trans R8 |>.trans R9 |>.trans R10 |>.step s11
      |>.step s12 |>.step s13 |>.step s14 |>.trans R15 |>.trans R16 |>.step s17 |>.trans R19 |>.step s20 |>.trans R22
      |>.step s23 |>.step s24 |>.step s25 |>.step s26 |>.trans R27 |>.trans R28 |>.step s29 |>.trans R31 |>.trans R32
      |>.trans R34 |>.step s35 |>.step s36 |>.trans R37 |>.trans R38 |>.step s39 |>.trans R41 |>.trans R42 |>.trans R43
      |>.trans R44 |>.trans R45 |>.step s46 |>.trans R48 |>.trans R49 |>.trans R50 |>.step s51 |>.step s52 |>.trans R53
      |>.trans R54 |>.step s55 |>.trans R57 |>.step s58 |>.trans R60 |>.step s61 |>.trans R62 |>.trans R63 |>.step s64
      |>.trans R66 |>.step s67 |>.trans R69 |>.trans R70 |>.step s71 |>.step s72 |>.step (g_goto rfl) |>.trans R'
  · -- Not full: on to the next slot.
    have neg : ctrlByte (st.map.control j) < 0 := ctrlByte_neg.2 (by simpa using hf)
    have s12 := g_br (P := program) (o := orc) (k := k7) (b := 2) (i := 11) (l := 3) rfl
      (E11.int (x := 16) rfl (.head _) rfl) (by rw [ite_eq_left neg]; rfl)
    have sto11 : StorageAt m11 hbN cur := sto11'
    obtain ⟨m', R', LA'⟩ := rh_inc C E11 rfl rfl rfl rfl rfl (by simp [LA.l2]) sto11
      (LA.model.skip (by simpa using hf)) hj orc k7
    exact ⟨m', _, _, k7, cur, (GReach.one s2).step s3 |>.trans R4 |>.trans R5 |>.step s6 |>.trans R8 |>.trans R9
      |>.trans R10 |>.step s11 |>.step s12 |>.trans R' |> (GReach.trans R1 ·), LA'⟩

/-- The loop, to its last slot. -/
private theorem rh_loop (C : RCtx m0 pb off g st hb c) {b2 hbN : Nat} (orc : Oracle) :
    ∀ d j (cur : TbcDs.MapM Int Int) (mz m : Mem) (L : List Nat) (k : Nat), st.map.mask - j = d →
      LoopAt m0 pb off c b2 hbN j st.map cur mz m L →
      ∃ m' L' mz' k' cur', GReach program orc (GS m k (GF rehashFn L 1 0)) (GS m' k' (GF rehashFn L' 1 0)) ∧
        LoopAt m0 pb off c b2 hbN st.map.mask st.map cur' mz' m' L'
  | 0, j, cur, mz, m, L, k, hd, LA => by
    have : j = st.map.mask := by have := LA.jle; omega
    subst this
    exact ⟨m, L, mz, k, cur, GReach.refl _, LA⟩
  | d + 1, j, cur, mz, m, L, k, hd, LA => by
    obtain ⟨m1, L1, mz1, k1, cur1, R1, LA1⟩ := rh_iter C LA (by omega) orc k
    obtain ⟨m', L', mz', k', cur', R', LA'⟩ := rh_loop C orc d (j + 1) cur1 mz1 m1 L1 k1 (by omega) LA1
    exact ⟨m', L', mz', k', cur', R1.trans R', LA'⟩

end Loop

/-- A call that freed blocks the frame may own, below it, and wrote nothing else. -/
private theorem Env.keepsOut {f : Func} {m0 m mz m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z mz m L σ) {o' : Nat → Prop}
    (k : KeepsOut m.next m m' [] o') (ho : ∀ b, o' b → own b ∧ b < m0.next) (fresh : m'.Fresh)
    (dead : m'.DeadFrom m.next) (next : m.next ≤ m'.next) : Env f m0 rs own H Z m' m' L σ := by
  have k' : KeepsOut m.next m m' rs own := k.weaken (by simp) fun b h => (ho b h).1
  have I := E.inv.call k' dead fresh next
  refine ⟨I, E.nodup, E.apart, E.zap, fun z hz => by have := E.zlt z hz; omega, fun _ _ => rfl, E.len,
    fun x cs hx => ?_⟩
  obtain ⟨bx, t, hl', ht, ow, sz, rd⟩ := E.loc x cs hx
  have hb := E.below hl'
  have no : ¬ o' bx := fun h => by have := (ho bx h).2; omega
  refine ⟨bx, t, hl', ht, k.owned bx hb.2 no ow, by rw [(k.root bx _ hb.2 no ow.root).2.1]; exact sz, fun c hc => ?_⟩
  rw [k.read bx c.1 0 c.2.1 hb.2 no (by simp)]
  exact rd c hc

/-! ## `rehash(capacity)` -/

/-- What `rehash(capacity)` needs: the `Map`, and a capacity whose growth leaves room past its entries. -/
private def RehashPre (pb off g : Nat) (st : MapState) (c : Nat) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [.ptr pb off 0, .int c] ∧ MapAt m pb off g st ∧ CapOk c ∧ st.size < growthW c

/-- `rehash`'s entry: the block, reset, and the loop's head; or `allocateBlock`'s exception. -/
private theorem rh_entry {pb off g : Nat} {st : MapState} {c : Nat} {m : Mem} (fresh : m.Fresh) (h : MapAt m pb off g st)
    (cap : CapOk c) (orc : Oracle) (k : Nat) (acc : rehashFn.accepts [.ptr pb off 0, .int c] = true) :
    (∃ e s', GReach program orc (rehashFn.call m [.ptr pb off 0, .int c] k) s' ∧ s'.Ends (.unwind e) ∧
        e = "std::bad_alloc" ∧ ¬(Grants orc ∧ 9 * (c + 1) ≤ ptrdiffMax) ∧ Loads m s'.mem) ∨
      ∃ m1 L1 mz1 k1 b2 hbN, GReach program orc (rehashFn.call m [.ptr pb off 0, .int c] k)
          (GS m1 k1 (GF rehashFn L1 1 0)) ∧
        LoopAt m pb off c b2 hbN 0 st.map (TbcDs.MapM.fresh c) mz1 m1 L1 ∧ 9 * (c + 1) ≤ ptrdiffMax := by
  have hcl := cap.2
  have c7 : 7 ≤ c := by
    obtain ⟨j, hj⟩ := cap.1
    have e : 2 ^ (j + 3) = 2 ^ j * 8 := by rw [Nat.pow_add]
    have := Nat.two_pow_pos j; omega
  have plt : pb < m.next := own_lt' h.own fresh
  let f := rehashFn
  have hlen : f.locals.length = 48 := rfl
  have E0 := Env.enter (f := f) fresh acc
  rw [enter_call k acc]
  obtain ⟨m1, s1, E1, n1⟩ := g_live (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) E0 rfl rfl
  obtain ⟨m2, R2, E2, n2⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 1) (x := 3)
    (v := .ptr (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next 0 0) E1 rfl rfl rfl
    (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
  obtain ⟨m3, R3, E3, n3⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 3) (x := 4)
    (v := st.memory) E2 rfl rfl rfl
    (fun m' E' => rvalue_use (E'.at (r := 0) rfl (.head _) rfl (E'.inv.keeps.owned pb plt id h.own)
      (by rw [E'.inv.keeps.read pb _ 0 _ plt id (by simp), Nat.add_zero]; exact h.memory))) h.memoryPtr
  -- `allocateBlock(*memory_, capacity)` into local 2.
  obtain ⟨o2, z2⟩ := E3.ownsz (x := 2) (bx := (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next) rfl
    (by simp [hlen]) rfl
  have hb2 := E3.below (x := 2) (bx := (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next) (by simp [hlen])
  obtain ⟨n4, r4, m4, ⟨hp4, granted⟩, ha4⟩ := g_call_oracle (P := program) (o := orc) (k := k) (b := 0) (i := 5) (f := f)
    (dest := none) rfl (g_ops3 (E3.var (x := 3) rfl (.head _) rfl) (E3.var (x := 4) rfl (.head _) rfl)
      (E3.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (allocateBlock_grow (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next 0 st.memory c)
    ⟨E3.inv.fresh, rfl, o2, by rw [z2]; decide, h.memoryPtr, cap⟩
  match r4, hp4, ha4 with
  | .ret (some _), hp4, _ => exact hp4.elim
  | .trap, hp4, _ => exact hp4.elim
  | .unwind e, hp4, ha4 =>
    obtain ⟨he, ld4⟩ := hp4
    have hU := ha4.unwind_eq
    rw [unwindInto_out (by rfl)] at hU
    have E4 := E3.loads ld4
    refine Or.inl ⟨e, _, (GReach.one s1).trans R2 |>.trans R3 |>.trans (⟨n4, hU⟩ : GReach program orc _ _), ⟨rfl, rfl⟩, he,
      fun ⟨hg, hc⟩ => granted hc hg e rfl, ?_⟩
    obtain ⟨kF, freshF, deadF, nextF⟩ := E4.release (b := 0) (i := 5)
    exact Loads.of_all kF.all freshF nextF deadF
  | .ret none, hp4, ha4 =>
    obtain ⟨hbN, le4, lt4, own4, heap4, sz4, small, rp4, re4, kp4, fresh4, only4, next4⟩ := hp4
    obtain ⟨k4, R4⟩ := g_back rfl ha4
    have E4' := (E3.drop 2).allocK kp4 fresh4 next4 le4 lt4 only4 (fun _ _ _ e => by cases e; exact hb2.1)
      (fun pb' po pt e x cs hx hl => by
        cases e
        simp only [upd] at hx
        split at hx
        · cases hx
        · rename_i ne
          exact nd_ne E3.nodup hl (show _ = some (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next by simp [hlen]) ne rfl)
    have E4'' := E4'.set (x := 2) (bx := (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next) (by simp [hlen]) rfl (kp4.own _ (by omega) o2)
      (by rw [(kp4.root _ _ (by omega) o2.root).2.1, z2])
      [(0, .ptr, .ptr hbN 0 0), (8, .ptr, .ptr hbN (c + 9) 0)]
      (fun c' hc => by simp at hc; rcases hc with rfl | rfl; exact rp4; exact re4)
    have E4 := E4''.track (z := hbN) (E4''.apart hbN (by simp)) lt4
    have HB : ∀ {mm mz' : Mem} {L' : List Nat} {σ'}, Env f m [] (fun _ => False) [hbN] [hbN] mz' mm L' σ' →
        mz'.Own hbN ∧ (mz'.blocks hbN).kind = .heap ∧ (mz'.blocks hbN).size = 9 * (c + 1) →
        mm.Own hbN ∧ (mm.blocks hbN).kind = .heap ∧ (mm.blocks hbN).size = 9 * (c + 1) := fun E' ⟨o, kd, sz⟩ => by
      have e := E'.frz hbN (by simp)
      exact ⟨Mem.Own.of_block_eq e o, by rw [e]; exact kd, by rw [e]; exact sz⟩
    -- `resetControl(spanOver(control, controlBytes(capacity)))`.
    obtain ⟨m5, s5, E5, n5⟩ := g_live (P := program) (o := orc) (k := k4) (b := 0) (i := 6) (x := 5) E4 rfl rfl
    obtain ⟨m6, R6, E6, n6⟩ := g_live_assign (P := program) (o := orc) (k := k4) (b := 0) (i := 7) (x := 6)
      (v := .ptr m4.next 0 0) E5 rfl rfl rfl (fun m' E' => rvalue_use (g_addr (by simp [hlen]))) rfl
    obtain ⟨m7, R7, E7, n7⟩ := g_live_assign (P := program) (o := orc) (k := k4) (b := 0) (i := 9) (x := 7)
      (v := .ptr hbN 0 0) E6 rfl rfl rfl (fun m' E' => by
        obtain ⟨o, r0⟩ := E'.cell (x := 2) rfl (bx := (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next)
          (by simp [hlen]) (.head _)
        exact rvalue_use (E'.at (r := 3) (off := 0) rfl (.head _) rfl o r0)) rfl
    obtain ⟨m8, s8, E8, n8⟩ := g_live (P := program) (o := orc) (k := k4) (b := 0) (i := 11) (x := 8) E7 rfl rfl
    obtain ⟨n9, r9, m9, hp9, ha9⟩ := g_call (P := program) (o := orc) (k := k4) (b := 0) (i := 12) (f := f)
      (dest := some (.var 8)) rfl (g_ops1 (E8.var (x := 1) rfl (.head _) rfl))
      (by decide +kernel) (controlBytes_correct c (by omega)) ⟨E8.inv.fresh, rfl⟩
    obtain ⟨rfl, ld9⟩ := retPost_val hp9
    have hc8 : ((c : Int) + 8) % 2 ^ 64 = ((c + 8 : Nat) : Int) := by omega
    rw [hc8] at ha9
    obtain ⟨k9, m10, R10, E10, n10⟩ := g_backv (E8.loads ld9) rfl ha9 (x := 8) rfl rfl (g_u64 (by omega))
    have hb8 := HB E8 ⟨own4, heap4, sz4⟩
    have hb9 : m9.Own hbN ∧ (m9.blocks hbN).kind = .heap ∧ (m9.blocks hbN).size = 9 * (c + 1) := by
      have lt := E8.zlt hbN (by simp)
      exact ⟨ld9.own hbN lt hb8.1, by rw [ld9.kind hbN lt]; exact hb8.2.1,
        by rw [(ld9.root hbN _ lt hb8.1.root).2.1]; exact hb8.2.2⟩
    have hb10 := HB E10 hb9
    obtain ⟨o5, z5⟩ := E10.ownsz (x := 5) (bx := m4.next) rfl (by simp [hlen]) rfl
    obtain ⟨n11, r11, m11, hp11, ha11⟩ := g_call (P := program) (o := orc) (k := k9) (b := 0) (i := 13) (f := f)
      (dest := none) rfl (g_ops3 (E10.var (x := 6) rfl (.head _) rfl) (E10.var (x := 7) rfl (.head _) rfl)
        (E10.var (x := 8) rfl (.head _) rfl))
      (by decide +kernel) (spanOverByte_correct (.ptr m4.next 0 0) (.ptr hbN 0 0) (c + 8))
      ⟨E10.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o5.root 0,
        fun _ _ _ e => by cases e; rw [z5]; simp [LocalTy.size], by omega, Or.inr ⟨hbN, 0, 0, rfl, hb10.1.1⟩⟩
    rcases r11 with ((_ | _) | _ | _) <;> try exact hp11.elim
    obtain ⟨rp11, rn11, W11⟩ := hp11
    obtain ⟨k11, R11⟩ := g_back rfl ha11
    have E11 := E10.wrote (x := 5) (by simp [hlen]) rfl rfl W11 [(0, .ptr, .ptr hbN 0 0), (8, u64, .int (c + 8 : Nat))]
      (fun c hc => by simp at hc; rcases hc with rfl | rfl; exact rp11; exact rn11)
    have hb11 : m11.Own hbN ∧ (m11.blocks hbN).kind = .heap ∧ (m11.blocks hbN).size = 9 * (c + 1) := by
      have lt := E10.zlt hbN (by simp)
      exact ⟨W11.keeps.own hbN lt hb10.1, by rw [W11.keeps.kind hbN lt]; exact hb10.2.1,
        by rw [(W11.keeps.root hbN _ lt hb10.1.root).2.1]; exact hb10.2.2⟩
    obtain ⟨o5', r5a⟩ := E11.cell (x := 5) rfl (bx := m4.next) (by simp [hlen]) (.head _)
    have r5b := (E11.cell (x := 5) rfl (bx := m4.next) (by simp [hlen]) (.tail _ (.head _))).2
    obtain ⟨n12, r12, m12, hp12, ha12⟩ := g_call (P := program) (o := orc) (k := k11) (b := 0) (i := 14) (f := f)
      (dest := none) rfl (g_ops2 (E11.at (r := 6) (off := 0) rfl (.head _) rfl o5' r5a)
        (E11.at (r := 6) (off := 8) rfl (.head _) rfl o5' r5b))
      (by decide +kernel) (resetControl_grow hbN c)
      ⟨E11.inv.fresh, rfl, hb11.1, by rw [hb11.2.2]; omega, by omega⟩
    rcases r12 with ((_ | _) | _ | _) <;> try exact hp12.elim
    obtain ⟨rd12, kp12, own12, fr12, dd12, nx12⟩ := hp12
    obtain ⟨k12, R12⟩ := g_back rfl ha12
    have E12 := E11.keeps kp12 fr12 dd12 nx12 (Or.inl fun _ _ _ e => by cases e; exact (E11.hlt (z := hbN) (by simp)).1)
      (fun pb' po pt e x cs hx hl => by cases e; exact E11.zne (z := hbN) (by simp) hl rfl)
    have lt11 := E11.zlt hbN (by simp)
    have S12 : StorageAt m12 hbN (TbcDs.MapM.fresh c) := by
      refine ⟨own12, by rw [kp12.kind hbN lt11]; exact hb11.2.1, by rw [(kp12.root hbN _ lt11 hb11.1.root).2.1]; exact hb11.2.2,
        fun i hi => ?_, fun i hi k' v' he => by simp [TbcDs.MapM.fresh] at he⟩
      have hi' : i < c + 8 := hi
      rw [Nat.zero_add, rd12 i hi']
      simp only [TbcDs.MapM.fresh]
      split <;> rfl
    obtain ⟨m13, s13, E13, n13⟩ := g_dead (P := program) (o := orc) (k := k12) (b := 0) (i := 15) (x := 5) E12 rfl
      (by rw [E12.len]; decide)
    obtain ⟨m14, s14, E14, n14⟩ := g_live (P := program) (o := orc) (k := k12) (b := 0) (i := 16) (x := 9) E13 rfl rfl
    obtain ⟨m15, R15, E15, n15⟩ := g_live_assign (P := program) (o := orc) (k := k12) (b := 0) (i := 17) (x := 10)
      (v := .int ((0 : Nat) : Int)) E14 rfl rfl rfl (fun m' E' => rvalue_cast_eq (int_const 0) rfl) rfl
    obtain ⟨m16, s16, E16, n16⟩ := g_assign (P := program) (o := orc) (k := k12) (f := f) (b := 0) (i := 19) (x := 9)
      (v := .int ((0 : Nat) : Int)) E15 rfl rfl rfl (rvalue_use (E15.var (x := 10) rfl (.head _) rfl)) rfl
    obtain ⟨jc, hjc⟩ := cap.1
    refine Or.inr ⟨m16, _, m12, k12, (m.allocLocals f.locals [.ptr pb off 0, .int c]).1.next, hbN, ?_,
      ⟨E16.weaken fun x cs h => ?_, by simp [hlen], S12.env E16, RInv.fresh st.map hjc, Nat.zero_le _⟩, by omega⟩
    · exact (GReach.one s1).trans R2 |>.trans R3 |>.trans R4 |>.step s5 |>.trans R6 |>.trans R7 |>.step s8 |>.trans R10
        |>.trans R11 |>.trans R12 |>.step s13 |>.step s14 |>.trans R15 |>.step s16 |>.step (g_goto rfl)
    · simp only [σL] at h
      refine ⟨cs, ?_, fun _ h => h⟩
      split at h
      · rename_i hx; subst hx; cases h; rfl
      split at h
      · rename_i hx; subst hx; cases h; rfl
      split at h
      · rename_i hx; subst hx; cases h; rfl
      split at h
      · rename_i hx; subst hx; cases h; rfl
      split at h
      · rename_i hx; subst hx; cases h; rfl
      · cases h


/-- One more block kept as it is now. -/
private theorem Env.track' {f : Func} {m0 m : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} (E : Env f m0 rs own H Z m m L σ) {z : Nat} (hz : z ∉ L) (lt : z < m.next) :
    Env f m0 rs own H (z :: Z) m m L σ :=
  ⟨E.inv, E.nodup, E.apart, fun z' h => by rcases List.mem_cons.1 h with rfl | h; exact hz; exact E.zap z' h,
    fun z' h => by rcases List.mem_cons.1 h with rfl | h; exact lt; exact E.zlt z' h, fun _ _ => rfl, E.len, E.loc⟩

/-- Storage a call kept, freeing only blocks other than it. -/
private theorem StorageAt.ko {N : Nat} {m m' : Mem} {hb : Nat} {s : TbcDs.MapM Int Int} {o' : Nat → Prop}
    (h : StorageAt m hb s) (k : KeepsOut N m m' [] o') (lt : hb < N) (no : ¬ o' hb) : StorageAt m' hb s := by
  have rd : ∀ o ty, m'.read (.ptr hb o 0) ty = m.read (.ptr hb o 0) ty :=
    fun o ty => k.read hb o 0 ty lt no (by simp)
  exact ⟨k.owned hb lt no h.own, by rw [k.kind hb lt]; exact h.heap, by rw [(k.root hb _ lt no h.own.root).2.1]; exact h.size,
    fun i hi => by rw [rd]; exact h.ctrl i hi, fun i hi k v he => by rw [rd, rd]; exact h.entries i hi k v he⟩


private theorem StorageAt.envZ {f : Func} {m0 mz mm : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {H Z L : List Nat}
    {σ : Nat → Option Cells} {hbN : Nat} {s : TbcDs.MapM Int Int} (h : StorageAt mz hbN s)
    (E : Env f m0 rs own H Z mz mm L σ) (hz : hbN ∈ Z) : StorageAt mm hbN s :=
  h.blk (E.frz hbN hz)

set_option maxHeartbeats 4000000 in
/-- `rehash`'s exit: the old block freed, the new one stored with its mask and its growth. -/
private theorem rh_exit {pb off g : Nat} {st : MapState} {c b2 hbN : Nat} {cur : TbcDs.MapM Int Int} {m0 mz m : Mem}
    {L : List Nat} (fresh0 : m0.Fresh) (h0 : MapAt m0 pb off g st) (cap : CapOk c) (room : st.size < growthW c)
    (small : 9 * (c + 1) ≤ ptrdiffMax) (LA : LoopAt m0 pb off c b2 hbN st.map.mask st.map cur mz m L)
    (orc : Oracle) (k : Nat) :
    ∃ s', GReach program orc (GS m k (GF rehashFn L 1 0)) s' ∧ s'.Ends (.ret none) ∧
      (s'.mem.globals = m0.globals → GrowPost pb off g st m0 [] (.ret none) s'.mem) ∧
      (∀ hb', Storage s'.mem pb off hb' → m0.next ≤ hb') := by
  have E := LA.env
  have hcl := cap.2
  have c7 : 7 ≤ c := by
    obtain ⟨j, hj⟩ := cap.1
    have e : 2 ^ (j + 3) = 2 ^ j * 8 := by rw [Nat.pow_add]
    have := Nat.two_pow_pos j; omega
  have hpb : pb < m0.next := own_lt' h0.own fresh0
  have hlen : L.length = 48 := by rw [E.len]; rfl
  have hN := E.hlt (z := hbN) (by simp)
  have Mlt : st.map.mask < 2 ^ 60 := by
    rcases h0.storage with ⟨h, -⟩ | ⟨-, -, hp, -⟩
    · omega
    · unfold ptrdiffMax at hp; omega
  obtain ⟨hbO, hbOlt, dpre⟩ : ∃ hbO, hbO < m0.next ∧ (st.map.mask ≠ 0 →
      m0.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbO 0 0) ∧
      hbO ≠ pb ∧ hbO ≠ g ∧ StorageAt m0 hbO st.map ∧ 9 * (st.map.mask + 1) ≤ ptrdiffMax) := by
    rcases h0.storage with ⟨h, -⟩ | ⟨-, -, hp, hb, n1, n2, r8, -, sto⟩
    · exact ⟨pb, hpb, fun h' => absurd h h'⟩
    · exact ⟨hb, own_lt' sto.own fresh0, fun _ => ⟨r8, n1, n2, sto, hp⟩⟩
  have stoO : ∀ b, Storage m0 pb off b → st.map.mask ≠ 0 ∧ b = hbO := by
    intro b ⟨⟨M', rM, pM⟩, r8⟩
    rw [h0.mask] at rM; cases rM
    have hM : st.map.mask ≠ 0 := by omega
    refine ⟨hM, ?_⟩
    rw [(dpre hM).1] at r8; cases r8; rfl
  -- Block 1: the loop ends.
  obtain ⟨m1, R1, E1, n1⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 1) (i := 0) (x := 11) (v := .int 0)
    E rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 9) rfl (.head _) rfl)
      (E'.atInt (r := 0) rfl (.head _) rfl (E'.inv.keeps.owned pb hpb id h0.own)
        (by rw [E'.inv.keeps.read pb _ 0 _ hpb id (by simp)]; exact h0.mask))
      (by rw [VecInt.lt_eval (by omega) (by omega), ite_eq_right (by omega)])) rfl
  have s2 := g_br (P := program) (o := orc) (k := k) (b := 1) (i := 2) (l := 4) rfl (E1.int (x := 11) rfl (.head _) rfl) rfl
  -- Block 4: `deallocate()`.
  have rd1 : ∀ o ty, m1.read (.ptr pb o 0) ty = m0.read (.ptr pb o 0) ty := fun o ty =>
    E1.inv.keeps.read pb o 0 ty hpb id (by simp)
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := g_call (P := program) (o := orc) (k := k) (b := 4) (i := 0) (f := rehashFn)
    (dest := none) rfl (g_ops1 (E1.var (x := 0) rfl (.head _) rfl))
    (by decide +kernel) (deallocate_correct pb off st.memory st.map.mask hbO)
    ⟨E1.inv.fresh, rfl, E1.inv.keeps.owned pb hpb id h0.own,
      by rw [(E1.inv.keeps.root pb _ hpb id h0.own.root).2.1]; exact h0.fits,
      by rw [rd1, ← Nat.add_zero off]; exact h0.memory, h0.memoryPtr, by rw [rd1]; exact h0.mask, by omega,
      fun hM => by
        obtain ⟨r8, n1', -, sto, hp⟩ := dpre hM
        have hlt := own_lt' sto.own fresh0
        exact ⟨by rw [rd1]; exact r8, n1', by rw [E1.inv.keeps.kind hbO hlt]; exact sto.heap,
          TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (E1.inv.keeps.owned hbO hlt id sto.own).root 0, hp⟩⟩
  rcases r3 with ((_ | _) | _ | _) <;> try exact hp3.elim
  obtain ⟨ko3, dead3, fr3, dd3, nx3⟩ := hp3
  obtain ⟨k3, R3⟩ := g_back rfl ha3
  have E1w := E1.widen (rs' := [(.ptr pb off 0, 48)]) (own' := Storage m0 pb off) (by simp) (by simp)
  have E3 := E1w.keepsOut ko3 (fun b ⟨hM, e⟩ => by
      subst e
      exact ⟨⟨⟨st.map.mask, h0.mask, by omega⟩, (dpre hM).1⟩, own_lt' (dpre hM).2.2.2.1.own fresh0⟩)
    fr3 dd3 nx3
  have S3 : StorageAt m3 hbN cur := (((LA.sto.blk (E.frz hbN (by simp)).symm).env E1).ko ko3 (E1.zlt hbN (by simp))
    (fun ⟨hM, e⟩ => by have := own_lt' (dpre hM).2.2.2.1.own fresh0; omega))
  have E3' := (E3.track' (z := hbO) (fun hm => by have := E3.inv.above hbO (List.mem_append_right _ hm); omega)
    (by have := E3.inv.next; omega)).track' (z := pb) (fun hm => by have := E3.inv.above pb (List.mem_append_right _ hm); omega)
    (by have := E3.inv.next; omega)
  -- `control_ = tbc::raw(control)`.
  obtain ⟨m4, s4, E4, n4⟩ := g_live (P := program) (o := orc) (k := k3) (b := 4) (i := 1) (x := 44) E3' rfl rfl
  obtain ⟨o2, r2a⟩ := E4.cell (x := 2) rfl (bx := b2) (by simp [LA.l2]) (.head _)
  have r2b := (E4.cell (x := 2) rfl (bx := b2) (by simp [LA.l2]) (.tail _ (.head _))).2
  obtain ⟨n5, r5, m5, hp5, ha5⟩ := g_call (P := program) (o := orc) (k := k3) (b := 4) (i := 2) (f := rehashFn)
    (dest := some (.var 44)) rfl (g_ops1 (E4.at (r := 3) (off := 0) rfl (.head _) rfl o2 r2a))
    (by decide +kernel) (rawByte_correct (.ptr hbN 0 0)) ⟨E4.inv.fresh, rfl, rfl⟩
  obtain ⟨rfl, ld5⟩ := idPost_val hp5
  obtain ⟨k5, m6, R6, E6, n6⟩ := g_backv (E4.loads ld5) rfl ha5 (x := 44) rfl rfl rfl
  have npb : ¬ Storage m0 pb off pb := fun h => (dpre (stoO pb h).1).2.1 (stoO pb h).2.symm
  have rd6 : ∀ o ty, m6.read (.ptr pb o 0) ty = m0.read (.ptr pb o 0) ty := fun o ty => by
    rw [read_of_block_eq (E6.frz pb (by simp)), ld5.read pb o 0 ty (by have := E4.inv.next; omega),
      read_of_block_eq (E4.frz pb (by simp)),
      ko3.read pb o 0 ty (by have := E1.inv.next; omega) (fun ⟨hM, e⟩ => (dpre hM).2.1 e.symm) (by simp), rd1]
  have own6 : m6.Own pb := E6.inv.keeps.owned pb hpb npb h0.own
  have sz6 : (m6.blocks pb).size = (m0.blocks pb).size := (E6.inv.keeps.root pb _ hpb npb h0.own.root).2.1
  obtain ⟨m7, s7, E7, own7, sz7, -, rd7, dis7, oth7, -⟩ := g_store_out (P := program) (o := orc) (k := k5) (b := 4) (i := 3)
    (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 8) (ty := .ptr) E6 rfl rfl (.head _) rfl own6 hpb
    (by rw [sz6]; have := h0.fits; simp [MemTy.width]; omega) (rvalue_use (E6.var (x := 44) rfl (.head _) rfl)) rfl (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  -- `entries_ = tbc::raw(entries)`.
  obtain ⟨m8, s8, E8, n8⟩ := g_live (P := program) (o := orc) (k := k5) (b := 4) (i := 4) (x := 45) E7 rfl rfl
  obtain ⟨o2', r2b'⟩ := E8.cell (x := 2) rfl (bx := b2) (by simp [LA.l2]) (.tail _ (.head _))
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := g_call (P := program) (o := orc) (k := k5) (b := 4) (i := 5) (f := rehashFn)
    (dest := some (.var 45)) rfl (g_ops1 (E8.at (r := 3) (off := 8) rfl (.head _) rfl o2' r2b'))
    (by decide +kernel) (rawEntry_correct (.ptr hbN (c + 9) 0)) ⟨E8.inv.fresh, rfl, rfl⟩
  obtain ⟨rfl, ld9⟩ := idPost_val hp9
  obtain ⟨k9, m10, R10, E10, n10⟩ := g_backv (E8.loads ld9) rfl ha9 (x := 45) rfl rfl rfl
  have own10 : m10.Own pb := E10.inv.keeps.owned pb hpb npb h0.own
  have sz10 : (m10.blocks pb).size = (m0.blocks pb).size := (E10.inv.keeps.root pb _ hpb npb h0.own.root).2.1
  have pblt : pb < m8.next := by have := E8.inv.next; omega
  -- What the `Map` reads, from the first store on.
  have rd10 : ∀ o ty, m10.read (.ptr pb o 0) ty = m7.read (.ptr pb o 0) ty := fun o ty => by
    rw [read_of_block_eq (E10.frz pb (by simp)), ld9.read pb o 0 ty pblt, read_of_block_eq (E8.frz pb (by simp))]
  obtain ⟨m11, s11, E11, -, -, -, rd11, dis11, oth11, -⟩ := g_store_out (P := program) (o := orc) (k := k9) (b := 4) (i := 6)
    (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 16) (ty := .ptr) E10 rfl rfl (.head _) rfl own10 hpb
    (by rw [sz10]; have := h0.fits; simp [MemTy.width]; omega) (rvalue_use (E10.var (x := 45) rfl (.head _) rfl)) rfl (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  have own11 : m11.Own pb := E11.inv.keeps.owned pb hpb npb h0.own
  have sz11 : (m11.blocks pb).size = (m0.blocks pb).size := (E11.inv.keeps.root pb _ hpb npb h0.own.root).2.1
  obtain ⟨m12, s12, E12, -, -, -, rd12, dis12, oth12, -⟩ := g_store_out (P := program) (o := orc) (k := k9) (b := 4) (i := 7)
    (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 24) (ty := u64) E11 rfl rfl (.head _) rfl own11 hpb
    (by rw [sz11]; have := h0.fits; simp [MemTy.width]; omega) (rvalue_use (E11.var (x := 1) rfl (.head _) rfl))
    (g_u64 (by omega)) (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  -- `growth_left_ = growthOf(capacity) - size_`.
  obtain ⟨m13, s13, E13, n13⟩ := g_live (P := program) (o := orc) (k := k9) (b := 4) (i := 8) (x := 46) E12 rfl rfl
  obtain ⟨n14, r14, m14, hp14, ha14⟩ := g_call (P := program) (o := orc) (k := k9) (b := 4) (i := 9) (f := rehashFn)
    (dest := some (.var 46)) rfl (g_ops1 (E13.var (x := 1) rfl (.head _) rfl))
    (by decide +kernel) (growthOf_correct c (by omega)) ⟨E13.inv.fresh, rfl⟩
  obtain ⟨rfl, ld14⟩ := retPost_val hp14
  have gW : growthW c = c - (c + 1) / 8 := growthW_eq (by omega)
  obtain ⟨k14, m15, R15, E15, n15⟩ := g_backv (E13.loads ld14) rfl ha14 (x := 46) rfl rfl (g_u64 (by omega))
  have pblt13 : pb < m13.next := by have := E13.inv.next; omega
  have rd15 : ∀ o ty, m15.read (.ptr pb o 0) ty = m12.read (.ptr pb o 0) ty := fun o ty => by
    rw [read_of_block_eq (E15.frz pb (by simp)), ld14.read pb o 0 ty pblt13, read_of_block_eq (E13.frz pb (by simp))]
  -- `size_` as it was: no store reached it.
  have sz32 : m15.read (.ptr pb (off + 32) 0) u64 = some (.int st.size) := by
    rw [rd15, dis12 _ _ _ (by simp [MemTy.width]), dis11 _ _ _ (by simp [MemTy.width]), rd10,
      dis7 _ _ _ (by simp [MemTy.width]), rd6]
    exact h0.size
  have szlt : st.size < growthW c := room
  obtain ⟨m16, R16, E16, n16⟩ := g_live_assign (P := program) (o := orc) (k := k14) (b := 4) (i := 10) (x := 47)
    (v := .int (growthW c - st.size : Nat)) E15 rfl rfl rfl (fun m' E' => rvalue_binop' (E'.int (x := 46) rfl (.head _) rfl)
      (E'.atInt (r := 0) (off := 32) rfl (.head _) rfl (E'.inv.keeps.owned pb hpb npb h0.own)
        (by rw [read_of_block_eq (E'.frz pb (by simp)), read_of_block_eq (E15.frz pb (by simp)).symm]; exact sz32))
      (VecInt.sub_eval (by omega) (by omega))) (g_u64 (by omega))
  have own16 : m16.Own pb := E16.inv.keeps.owned pb hpb npb h0.own
  have sz16 : (m16.blocks pb).size = (m0.blocks pb).size := (E16.inv.keeps.root pb _ hpb npb h0.own.root).2.1
  obtain ⟨m17, s17, E17, own17, sz17, -, rd17, dis17, oth17, -⟩ := g_store_out (P := program) (o := orc) (k := k14) (b := 4) (i := 12)
    (q := .ptr pb off 0) (n := 48) (pb := pb) (po := off) (off := 40) (ty := u64) E16 rfl rfl (.head _) rfl own16 hpb
    (by rw [sz16]; have := h0.fits; simp [MemTy.width]; omega) (rvalue_use (E16.var (x := 47) rfl (.head _) rfl))
    (g_u64 (by omega)) (.head _)
    (fun qb qo qt e => by cases e; exact ⟨rfl, by omega, by simp [MemTy.width]⟩) ⟨_, _, _, rfl⟩
  refine ⟨_, R1.step s2 |>.trans R3 |>.step s4 |>.trans R6 |>.step s7 |>.step s8 |>.trans R10 |>.step s11 |>.step s12
    |>.step s13 |>.trans R15 |>.trans R16 |>.step s17 |>.step (g_retn rfl), ⟨rfl, rfl⟩, ?_⟩
  -- The new block, the old one, and the `Map`'s fields at the end.
  have hNO : hbN ≠ hbO := by omega
  have hNP : hbN ≠ pb := by omega
  have lt4 := E4.zlt pb (by simp)
  have lt8 := E8.zlt pb (by simp)
  have lt13 := E13.zlt pb (by simp)
  have ltN4 := E4.zlt hbN (by simp)
  have ltN8 := E8.zlt hbN (by simp)
  have ltN13 := E13.zlt hbN (by simp)
  have S17 : StorageAt m17 hbN cur :=
    ((((((((S3.envZ E4 (by simp)).loads ld5 ltN4).envZ E6 (by simp)).blk (oth7 hbN hNP)).envZ E8 (by simp)).loads ld9
      ltN8).envZ E10 (by simp)).blk ((oth12 hbN hNP).trans (oth11 hbN hNP))).envZ E13 (by simp) |>.loads ld14 ltN13
      |>.envZ E16 (by simp) |>.blk (oth17 hbN hNP)
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := E17.release1 4 13
  have SF := S17.blk bF
  have pF := E17.relZ (z := pb) (by simp) 4 13
  have rd16 : ∀ o ty, m16.read (.ptr pb o 0) ty = m12.read (.ptr pb o 0) ty := fun o ty => by
    rw [read_of_block_eq (E16.frz pb (by simp)), ld14.read pb o 0 ty lt13, read_of_block_eq (E13.frz pb (by simp))]
  have rF : ∀ o ty, (m17.release (GF rehashFn _ 4 13)).read (.ptr pb o 0) ty = m17.read (.ptr pb o 0) ty :=
    fun o ty => read_of_block_eq pF o 0 ty
  have w8 : (MemTy.ptr).width = 8 := rfl
  have w64 : (u64 : MemTy).width = 8 := rfl
  have f40 : m17.read (.ptr pb (off + 40) 0) u64 = some (.int (growthW c - st.size : Nat)) := rd17
  have f24 : m17.read (.ptr pb (off + 24) 0) u64 = some (.int (c : Nat)) := by
    rw [dis17 _ _ _ (by rw [w64]; omega), rd16]; exact rd12
  have f32 : m17.read (.ptr pb (off + 32) 0) u64 = some (.int st.size) := by
    rw [dis17 _ _ _ (by rw [w64]; omega), rd16, ← rd15]; exact sz32
  have f16 : m17.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hbN (c + 9) 0) := by
    rw [dis17 _ _ _ (by rw [w8]; omega), rd16, dis12 _ _ _ (by rw [w8]; omega)]; exact rd11
  have f8 : m17.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbN 0 0) := by
    rw [dis17 _ _ _ (by rw [w8]; omega), rd16, dis12 _ _ _ (by rw [w8]; omega), dis11 _ _ _ (by rw [w8]; omega), rd10]
    exact rd7
  have f0 : m17.read (.ptr pb off 0) .ptr = some st.memory := by
    rw [dis17 _ _ _ (by rw [w8]; omega), rd16, dis12 _ _ _ (by rw [w8]; omega), dis11 _ _ _ (by rw [w8]; omega), rd10,
      dis7 _ _ _ (by rw [w8]; omega), rd6]
    exact h0.memory
  -- The old block, freed.
  have dO : st.map.mask ≠ 0 → ((m17.release (GF rehashFn _ 4 13)).blocks hbO).alive = false := fun hM => by
    have nP : hbO ≠ pb := (dpre hM).2.1
    have ltO4 := E4.zlt hbO (by simp)
    have ltO8 := E8.zlt hbO (by simp)
    have ltO13 := E13.zlt hbO (by simp)
    rw [E17.relZ (z := hbO) (by simp) 4 13, oth17 hbO nP, E16.frz hbO (by simp)]
    apply ld14.dead hbO ltO13
    rw [E13.frz hbO (by simp), oth12 hbO nP, oth11 hbO nP, E10.frz hbO (by simp)]
    apply ld9.dead hbO ltO8
    rw [E8.frz hbO (by simp), oth7 hbO nP, E6.frz hbO (by simp)]
    apply ld5.dead hbO ltO4
    rw [E4.frz hbO (by simp)]
    exact dead3 hM
  -- The global, untouched.
  have gO := h0.global
  have glt : g < m0.next := own_lt' gO.2.1 fresh0
  have ng : ¬ Storage m0 pb off g := fun h => (dpre (stoO g h).1).2.2.1 (stoO g h).2.symm
  have hgp : g ≠ pb := fun e => h0.apart e.symm
  have model := LA.model
  obtain ⟨hold, fullc⟩ := model.done
  have hmc := model.mask
  refine ⟨fun gl => ?_, fun hb' hs => ?_⟩
  have gW : growthW c = c - (c + 1) / 8 := growthW_eq (by omega)
  refine ⟨⟨cur, st.size, growthW c - st.size, st.memory⟩, ?_, rfl, rfl, by show 0 < growthW c - st.size; omega, hold,
    ⟨kF, fun hb' h => ?_, fun b le al => ?_, fun hb' hs => ?_, freshF, nextF⟩⟩
  · refine ⟨Mem.Own.of_block_eq pF own17, by rw [pF, sz17, sz16]; exact h0.fits, h0.apart,
      ⟨by rw [gl]; exact gO.1, kF.owned g glt ng gO.2.1, by rw [(kF.root g _ glt ng gO.2.1.root).2.1]; exact gO.2.2.1,
        fun c' hc => ?_⟩, by rw [rF]; exact f0, h0.memoryPtr, by rw [rF, f24, hmc], by rw [rF]; exact f32,
      by rw [rF]; exact f40, model.inv, by rw [hmc]; exact model.probe, model.unique, by rw [hmc]; exact model.bits,
      by rw [hmc]; exact model.keys, by show st.size = cur.fullCount; rw [fullc]; exact h0.count, Or.inr ?_⟩
    · rw [kF.read g c'.1 0 c'.2.1 glt ng (fun r hr pb' po pt e => by
        simp at hr; subst hr; cases e; exact Or.inl hgp)]
      exact gO.2.2.2 c' hc
    · have hc := model.count
      have hfc : cur.fullCount = st.size := by rw [fullc]; exact h0.count.symm
      refine ⟨by rw [hmc]; omega, by show growthW c - st.size + 1 ≤ cur.emptyCount; omega, by rw [hmc]; exact small,
        hbN, hNP, by omega, by rw [rF]; exact f8, by rw [rF, hmc]; exact f16, SF⟩
  · obtain ⟨hM, rfl⟩ := stoO hb' h
    exact dO hM
  · by_cases e : b = hbN
    · subst e
      exact ⟨⟨c, by rw [rF]; exact f24, by omega⟩, by rw [rF]; exact f8⟩
    · rw [deadF b le e] at al; cases al
  · have r8 := hs.2
    rw [rF, f8] at r8
    cases r8
    exact hN.1
  · have r8 := hs.2
    rw [rF, f8] at r8
    cases r8
    exact hN.1

private theorem rehash_grow (pb off g : Nat) (st : MapState) (c : Nat) :
    TripleO program rehashFn (RehashPre pb off g st c)
      (fun o m vs r m' => GrowPost pb off g st m vs r m' ∧ (r = .ret none → ∀ hb, Storage m' pb off hb → m.next ≤ hb) ∧
        (9 * (c + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs k ⟨fresh, hvs, h, cap, room⟩
  subst hvs
  have hcl := cap.2
  have acc : rehashFn.accepts [.ptr pb off 0, .int c] = true := by
    simp [Func.accepts, rehashFn, MemTy.admits, IntTy.holds] <;> omega
  have glob : ∀ n, (program.run orc n (rehashFn.call m [.ptr pb off 0, .int c] k)).mem.globals = m.globals := fun n =>
    (TbcHeap.LoadFrame.run_globals n _).trans (TbcHeap.LoadFrame.call_globals _ _)
  rcases rh_entry fresh h cap orc k acc with ⟨e, s', ⟨n, hn⟩, hend, he, ng, ld⟩ | ⟨m1, L1, mz1, k1, b2, hbN, R, LA, small⟩
  · refine ⟨n, .unwind e, by rw [hn]; exact hend, ?_⟩
    have gl := glob n
    rw [hn] at gl ⊢
    exact ⟨⟨he, h.locKeep fresh ld gl, ld⟩, ⟨fun e => (by cases e), fun hc hg => absurd ⟨hg, hc⟩ ng⟩⟩
  · obtain ⟨m2, L2, mz2, k2, cur2, R2, LA2⟩ : ∃ m' L' mz' k' cur', GReach program orc (GS m1 k1 (GF rehashFn L1 1 0))
        (GS m' k' (GF rehashFn L' 1 0)) ∧ LoopAt m pb off c b2 hbN st.map.mask st.map cur' mz' m' L' := by
      by_cases hM : st.map.mask = 0
      · rw [hM]
        exact ⟨m1, L1, mz1, k1, _, GReach.refl _, LA⟩
      · rcases h.storage with ⟨h0', -⟩ | ⟨h7, -, hp, hb, n1, n2, r8, r16, sto⟩
        · exact absurd h0' hM
        have c7 : 7 ≤ c := by
          obtain ⟨j, hj⟩ := cap.1
          have e : 2 ^ (j + 3) = 2 ^ j * 8 := by rw [Nat.pow_add]
          have := Nat.two_pow_pos j; omega
        exact rh_loop (hb := hb) ⟨h, fresh, h7, n1, r8, r16, sto, hp, cap, c7, room⟩ orc _ 0 _ mz1 m1 L1 k1 rfl LA
    obtain ⟨s', R3, hend, post, hst⟩ := rh_exit fresh h cap room small LA2 orc k2
    obtain ⟨n, hn⟩ := R.trans R2 |>.trans R3
    refine ⟨n, .ret none, by rw [hn]; exact hend, ?_⟩
    have gl := glob n
    rw [hn] at gl ⊢
    exact ⟨post gl, fun _ => hst, fun _ _ _ e => by cases e⟩

/-! ## `grow()` -/

/-- A `Map` whose blocks did not change. -/
private theorem MapAt.blk {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st)
    (e : ∀ b, b = pb ∨ b = g ∨ Storage m pb off b → m'.blocks b = m.blocks b) (gl : m'.globals = m.globals) :
    MapAt m' pb off g st := by
  have ep := e pb (Or.inl rfl)
  have eg := e g (Or.inr (Or.inl rfl))
  have rp : ∀ o ty, m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun o ty => read_of_block_eq ep o 0 ty
  obtain ⟨gn, gown, gsz, gcells⟩ := h.global
  refine ⟨Mem.Own.of_block_eq ep h.own, by rw [ep]; exact h.fits, h.apart,
    ⟨by rw [gl]; exact gn, Mem.Own.of_block_eq eg gown, by rw [eg]; exact gsz,
      fun c hc => by rw [read_of_block_eq eg]; exact gcells c hc⟩,
    by rw [rp]; exact h.memory, h.memoryPtr, by rw [rp]; exact h.mask, by rw [rp]; exact h.size, by rw [rp]; exact h.growth,
    h.inv, h.probe, h.unique, h.bits, h.keys, h.count, ?_⟩
  rcases h.storage with ⟨h0, h1, r8, r16, ctrl, ent⟩ | ⟨h7, hg, hp, hb, n1, n2, r8, r16, sto⟩
  · exact Or.inl ⟨h0, h1, by rw [rp]; exact r8, by rw [rp]; exact r16,
      fun i hi => by rw [read_of_block_eq eg]; exact ctrl i hi, ent⟩
  · have eb := e hb (Or.inr (Or.inr ⟨⟨st.map.mask, h.mask, by omega⟩, r8⟩))
    exact Or.inr ⟨h7, hg, hp, hb, n1, n2, by rw [rp]; exact r8, by rw [rp]; exact r16, sto.blk eb⟩

/-- `grow`'s call of `rehash(capacity)`, and its return. -/
private theorem grow_tail {pb off g : Nat} {st : MapState} {m0 m1 mz : Mem} {L : List Nat} {σ : Nat → Option Cells}
    {c b i k1 : Nat} {args : List Operand} (fresh0 : m0.Fresh) (h0 : MapAt m0 pb off g st)
    (E : Env growFn m0 [] (fun _ => False) [] [] mz m1 L σ)
    (hs : (GF growFn L b i).stmt? = some (.call none rehashFn.name args))
    (ev : m1.operands (GF growFn L b i) args = .ok (m1, [.ptr pb off 0, .int c]))
    (hu : (GF growFn L b i).unwind? = none) (ht : (GF growFn L b (i + 1)).term? = some (.goto 3))
    (cap : CapOk c) (room : st.size < growthW c) (orc : Oracle) (k : Nat)
    (R0 : GReach program orc (growFn.call m0 [.ptr pb off 0] k) (GS m1 k1 (GF growFn L b i)))
    (small : 18 * (st.map.mask + 1) ≤ ptrdiffMax → 9 * (c + 1) ≤ ptrdiffMax) :
    ∃ n r, (program.run orc n (growFn.call m0 [.ptr pb off 0] k)).Ends r ∧
      (GrowPost pb off g st m0 [.ptr pb off 0] r (program.run orc n (growFn.call m0 [.ptr pb off 0] k)).mem ∧
        (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted orc r)) := by
  have glob : ∀ n, (program.run orc n (growFn.call m0 [.ptr pb off 0] k)).mem.globals = m0.globals := fun n =>
    (TbcHeap.LoadFrame.run_globals n _).trans (TbcHeap.LoadFrame.call_globals _ _)
  have ⟨n0, hn0⟩ := R0
  have gl1 : m1.globals = m0.globals := by have := glob n0; rw [hn0] at this; exact this
  have hpb : pb < m0.next := own_lt' h0.own fresh0
  have K := E.inv.keeps
  have h1 : MapAt m1 pb off g st := h0.locKeep' fresh0 (fun b o ty lt => K.read b o 0 ty lt id (by simp))
    (fun b lt ow => ⟨K.owned b lt id ow, (K.root b _ lt id ow.root).2.1⟩) (fun b lt => K.kind b lt) gl1
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := g_call_oracle (P := program) (o := orc) (k := k1) hs ev (by decide +kernel)
    (rehash_grow pb off g st c) ⟨E.inv.fresh, rfl, h1, cap, room⟩
  match r2, hp2, ha2 with
  | .ret (some _), hp2, _ => exact hp2.1.elim
  | .trap, hp2, _ => exact hp2.1.elim
  | .unwind e, hp2, ha2 =>
    obtain ⟨⟨he, hm2, ld2⟩, -, granted⟩ := hp2
    have hU := ha2.unwind_eq
    rw [unwindInto_out hu] at hU
    have E2 := E.loads ld2
    obtain ⟨kF, freshF, deadF, nextF⟩ := E2.release (b := b) (i := i)
    have ldF : Loads m0 (m2.release (GF growFn L b i)) := Loads.of_all kF.all freshF nextF deadF
    obtain ⟨n, hn⟩ := GReach.trans R0 (⟨n2, hU⟩ : GReach program orc _ _)
    refine ⟨n, .unwind e, by rw [hn]; exact ⟨rfl, rfl⟩, ?_⟩
    have gl := glob n
    rw [hn] at gl ⊢
    exact ⟨⟨he, h0.locKeep fresh0 ldF gl, ldF⟩, fun hs => granted (small hs)⟩
  | .ret none, hp2, ha2 =>
    obtain ⟨⟨st', hm2, hmem, hsize, hgr, hhold, gf⟩, hst, -⟩ := hp2
    have hst := hst rfl
    obtain ⟨k2, R2⟩ := g_back hs ha2
    have R := (GReach.trans R0 R2).step (g_goto ht) |>.step (g_retn rfl)
    obtain ⟨n, hn⟩ := R
    refine ⟨n, .ret none, by rw [hn]; exact ⟨rfl, rfl⟩, ?_⟩
    have gl := glob n
    rw [hn] at gl ⊢
    dsimp only at gl ⊢
    have above : ∀ b ∈ L, m0.next ≤ b := fun b h => E.inv.above b (by simpa using h)
    have below : ∀ b ∈ L, b < m1.next := fun b h => E.inv.below b (by simpa using h)
    have rel : ∀ b, b ∉ L → (m2.release (GF growFn L 3 0)).blocks b = m2.blocks b :=
      fun b h => Mem.release_other _ _ h
    have nL : ∀ b, b < m0.next → b ∉ L := fun b lt h => by have := above b h; omega
    have glt : g < m0.next := own_lt' h0.global.2.1 fresh0
    have rp : ∀ o ty, (m2.release (GF growFn L 3 0)).read (.ptr pb o 0) ty = m2.read (.ptr pb o 0) ty :=
      fun o ty => read_of_block_eq (rel pb (nL pb hpb)) o 0 ty
    have sto10 : ∀ b, Storage m1 pb off b → Storage m0 pb off b := fun b ⟨⟨M, rM, pM⟩, r8⟩ =>
      ⟨⟨M, by rw [← K.read pb _ 0 _ hpb id (by simp)]; exact rM, pM⟩, by rw [← K.read pb _ 0 _ hpb id (by simp)]; exact r8⟩
    have sto01 : ∀ b, Storage m0 pb off b → Storage m1 pb off b := fun b ⟨⟨M, rM, pM⟩, r8⟩ =>
      ⟨⟨M, by rw [K.read pb _ 0 _ hpb id (by simp)]; exact rM, pM⟩, by rw [K.read pb _ 0 _ hpb id (by simp)]; exact r8⟩
    refine ⟨⟨st', hm2.blk (fun b hb => ?_) rfl, hmem, hsize, hgr, hhold, ⟨?_, fun hb h => ?_, fun b le al => ?_,
      fun hb ⟨⟨M, rM, pM⟩, r8⟩ => by
        have := hst hb ⟨⟨M, by rw [← rp]; exact rM, pM⟩, by rw [← rp]; exact r8⟩
        have := E.inv.next
        omega,
      gf.fresh.release _, by rw [Mem.release_next]; have := gf.next; have := E.inv.next; omega⟩⟩, fun _ _ _ e => by cases e⟩
    · rcases hb with rfl | rfl | hs'
      · exact rel _ (nL _ hpb)
      · exact rel _ (nL _ glt)
      · exact rel _ fun h => by have := below b h; have := hst b hs'; omega
    · exact ((K.weaken (rs' := [(.ptr pb off 0, 48)]) (own' := Storage m0 pb off) (by simp) (by simp)).trans
        ((gf.keeps.mono E.inv.next).weaken (by simp) sto10)).trans
        (KeepsOut.of_eq fun b lt => rel b (nL b lt))
    · have d := gf.freed hb (sto01 hb h)
      by_cases e : hb ∈ L
      · exact Mem.release_local _ _ e
      · rw [rel hb e]; exact d
    · have nl : b ∉ L := fun h => by rw [Mem.release_local _ _ h] at al; cases al
      rw [rel b nl] at al
      by_cases lt : b < m1.next
      · cases hm : (m1.blocks b).alive with
        | true => exact absurd (by simpa using E.inv.conf b le hm) nl
        | false => rw [gf.keeps.dead b lt hm] at al; cases al
      · have ⟨⟨M, rM, pM⟩, r8⟩ := gf.only b (by omega) al
        exact ⟨⟨M, by rw [rp]; exact rM, pM⟩, by rw [rp]; exact r8⟩

private theorem grow_main (pb off g : Nat) (st : MapState) :
    TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowPost pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs k ⟨⟨fresh, hvs, h⟩, hg0⟩
  subst hvs
  have acc : growFn.accepts [.ptr pb off 0] = true := by simp [Func.accepts, growFn, MemTy.admits]
  let f := growFn
  have hlen : f.locals.length = 15 := rfl
  have hpb : pb < m.next := own_lt' h.own fresh
  have E0 := Env.enter (f := f) fresh acc
  have R0 : GReach program orc (growFn.call m [.ptr pb off 0] k)
      (GS (m.allocLocals f.locals [.ptr pb off 0]).1 k (GF f (List.range' m.next f.locals.length) 0 0)) := by
    rw [enter_call k acc]; exact GReach.refl _
  have Mlt : st.map.mask < 2 ^ 60 := by
    rcases h.storage with ⟨hz, -⟩ | ⟨-, -, hp, -⟩
    · omega
    · unfold ptrdiffMax at hp; omega
  have szle : st.size ≤ st.map.mask := by
    have := full_empty_le st.map; have := h.count; omega
  have rdM : ∀ {mm mz : Mem} {L : List Nat} {σ}, Env f m [] (fun _ => False) [] [] mz mm L σ →
      mm.Own pb ∧ mm.read (.ptr pb (off + 24) 0) u64 = some (.int st.map.mask) ∧
        mm.read (.ptr pb (off + 32) 0) u64 = some (.int st.size) := fun E => by
    have K := E.inv.keeps
    exact ⟨K.owned pb hpb id h.own, by rw [K.read pb _ 0 _ hpb id (by simp)]; exact h.mask,
      by rw [K.read pb _ 0 _ hpb id (by simp)]; exact h.size⟩
  -- Block 0: `mask_ != 0`.
  obtain ⟨m1, R1, E1, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 1)
    (v := .int ((0 : Nat) : Int)) E0 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 0) rfl) rfl
  obtain ⟨m2, R2, E2, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 0) (i := 2) (x := 2)
    (v := .int (if st.map.mask = 0 then 0 else 1)) E1 rfl rfl rfl
    (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 24) rfl (.head _) rfl (rdM E).1 (rdM E).2.1)
      (E.int (x := 1) rfl (.head _) rfl) (VecInt.ne_eval (by omega) (by decide))) (by split <;> rfl)
  -- Block 2, `mask_ == 0`, into local 8, from the branch it takes.
  have blk2 : ∀ {mm mz : Mem} {L : List Nat} {σ : Nat → Option Cells} {kk : Nat},
      Env f m [] (fun _ => False) [] [] mz mm L σ → L.length = 15 → σ 0 = some [(0, .ptr, .ptr pb off 0)] →
      ∃ mm' L' σ', GReach program orc (GS mm kk (GF f L 2 0)) (GS mm' kk (GF f L' 2 5)) ∧
        Env f m [] (fun _ => False) [] [] mz mm' L' σ' ∧ L'.length = 15 ∧ σ' 0 = some [(0, .ptr, .ptr pb off 0)] ∧
        σ' 6 = some [] ∧ σ' 8 = some [(0, bool, .int (if st.map.mask = 0 then 1 else 0))] := by
    intro mm mz L σ kk E hl hσ0
    obtain ⟨n1, s1, E1', -⟩ := g_live (P := program) (o := orc) (k := kk) (b := 2) (i := 0) (x := 6) E rfl rfl
    obtain ⟨n2, R2', E2', -⟩ := g_live_assign (P := program) (o := orc) (k := kk) (b := 2) (i := 1) (x := 7)
      (v := .int ((0 : Nat) : Int)) E1' rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 0) rfl) rfl
    obtain ⟨n3, R3', E3', -⟩ := g_live_assign (P := program) (o := orc) (k := kk) (b := 2) (i := 3) (x := 8)
      (v := .int (if st.map.mask = 0 then 1 else 0)) E2' rfl rfl rfl
      (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 24) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [upd, hσ0]) (.head _) rfl (rdM E).1 (rdM E).2.1)
        (E.int (x := 7) rfl (.head _) rfl) (VecInt.eq_eval (by omega) (by decide))) (by split <;> rfl)
    exact ⟨n3, _, _, ((GReach.one s1).trans R2').trans R3', E3', by simp [hl], by simp [upd, hσ0], rfl, rfl⟩
  by_cases hM : st.map.mask = 0
  · -- The empty map: `rehash(7)`.
    have s3 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 4) (l := 2) rfl (E2.int (x := 2) rfl (.head _) rfl)
      (by rw [ite_eq_left hM]; rfl)
    obtain ⟨m4, L4, σ4, R4, E4, hl4, h04, h64, h84⟩ := blk2 (kk := k) E2 (by simp [hlen]) rfl
    have s5 := g_br (P := program) (o := orc) (k := k) (b := 2) (i := 5) (l := 5) rfl (E4.int (x := 8) h84 (.head _) rfl)
      (by rw [ite_eq_left hM]; rfl)
    obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 5) (i := 0) (x := 9)
      (v := .int ((1 : Nat) : Int)) E4 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 1) rfl) rfl
    obtain ⟨m7, R7, E7, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 5) (i := 2) (x := 10)
      (v := .int ((7 : Nat) : Int)) E6 rfl rfl rfl (fun m' E => rvalue_binop' (int_const 8)
        (E.int (x := 9) (cs := [(0, u64, .int ((1 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)
        (VecInt.sub_eval (a := 8) (b := 1) (by decide) (by decide))) rfl
    obtain ⟨m8, s8, E8, -⟩ := g_assign (P := program) (o := orc) (k := k) (f := f) (b := 5) (i := 4) (x := 6)
      (v := .int ((7 : Nat) : Int)) (cs := []) E7 rfl (by simp [upd, h64]) rfl
      (rvalue_use (E7.var (x := 10) (cs := [(0, u64, .int ((7 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)) rfl
    have room : st.size < growthW 7 := by
      have := h.count
      rw [show growthW 7 = 6 by decide]
      unfold TbcDs.MapM.fullCount at this; rw [hM] at this; simp [TbcDs.MapM.countBelow] at this; omega
    exact grow_tail fresh h E8 (b := 7) (i := 0) rfl
      (g_ops2 (E8.var (x := 0) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [upd, h04]) (.head _) rfl)
        (E8.var (x := 6) (cs := [(0, u64, .int ((7 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)) rfl rfl
      ⟨⟨0, rfl⟩, by decide⟩ room orc k
      ((R0.trans R1).trans R2 |>.step s3 |>.trans R4 |>.step s5 |>.trans R6 |>.trans R7 |>.step s8 |>.step (g_goto rfl))
      (fun _ => by unfold ptrdiffMax; omega)
  · -- Storage: `rehash(mask_)` when removed slots took the room, else `rehash(2 * mask_ + 1)`.
    obtain ⟨h7, hgr, hp⟩ : 7 ≤ st.map.mask ∧ st.growth + 1 ≤ st.map.emptyCount ∧ 9 * (st.map.mask + 1) ≤ ptrdiffMax := by
      rcases h.storage with ⟨hz, -⟩ | ⟨h7, hgr, hp, -⟩
      · exact absurd hz hM
      · exact ⟨h7, hgr, hp⟩
    obtain ⟨j, hj, h59⟩ := mask_pow h.inv h7 hp
    have hq : st.map.mask + 1 = 2 ^ j * 8 := by rw [hj, Nat.pow_add]
    have sz1 : st.size + 1 ≤ st.map.mask := by
      have := full_empty_le st.map; have := h.count; omega
    have s3 := g_br (P := program) (o := orc) (k := k) (b := 0) (i := 4) (l := 4) rfl (E2.int (x := 2) rfl (.head _) rfl)
      (by rw [ite_eq_right hM]; rfl)
    obtain ⟨m4, R4, E4, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 4) (i := 0) (x := 3)
      (v := .int ((st.size * 32 : Nat) : Int)) E2 rfl rfl rfl
      (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 32) rfl (.head _) rfl (rdM E).1 (rdM E).2.2) (int_const 32)
        (VecInt.mul_eval (a := st.size) (b := 32) (by omega) (by decide) (by omega))) (g_u64 (by omega))
    obtain ⟨m5, R5, E5, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 4) (i := 2) (x := 4)
      (v := .int ((st.map.mask * 25 : Nat) : Int)) E4 rfl rfl rfl
      (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 24) rfl (.head _) rfl (rdM E).1 (rdM E).2.1) (int_const 25)
        (VecInt.mul_eval (a := st.map.mask) (b := 25) (by omega) (by decide) (by omega))) (g_u64 (by omega))
    obtain ⟨m6, R6, E6, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 4) (i := 4) (x := 5)
      (v := .int (if st.size * 32 ≤ st.map.mask * 25 then 1 else 0)) E5 rfl rfl rfl
      (fun m' E => rvalue_binop' (E.int (x := 3) rfl (.head _) rfl) (E.int (x := 4) rfl (.head _) rfl)
        (VecInt.le_eval (by omega) (by omega))) (by split <;> rfl)
    have gWM : growthW st.map.mask = st.map.mask - (st.map.mask + 1) / 8 := growthW_eq (by omega)
    by_cases hle : st.size * 32 ≤ st.map.mask * 25
    · have s7 := g_br (P := program) (o := orc) (k := k) (b := 4) (i := 6) (l := 1) rfl
        (E6.int (x := 5) rfl (.head _) rfl) (by rw [ite_eq_left hle]; rfl)
      exact grow_tail fresh h E6 (b := 1) (i := 0) rfl
        (g_ops2 (E6.var (x := 0) rfl (.head _) rfl) (E6.at (r := 0) (off := 24) rfl (.head _) rfl (rdM E6).1 (rdM E6).2.1))
        rfl rfl ⟨⟨j, hj⟩, by omega⟩ (by rw [gWM]; omega) orc k
        ((R0.trans R1).trans R2 |>.step s3 |>.trans R4 |>.trans R5 |>.trans R6 |>.step s7) (fun h => by omega)
    · have s7 := g_br (P := program) (o := orc) (k := k) (b := 4) (i := 6) (l := 2) rfl
        (E6.int (x := 5) rfl (.head _) rfl) (by rw [ite_eq_right hle]; rfl)
      obtain ⟨m8, L8, σ8, R8, E8, hl8, h08, h68, h88⟩ := blk2 (kk := k) E6 (by simp [hlen]) rfl
      have s9 := g_br (P := program) (o := orc) (k := k) (b := 2) (i := 5) (l := 6) rfl (E8.int (x := 8) h88 (.head _) rfl)
        (by rw [ite_eq_right hM]; rfl)
      obtain ⟨m10, R10, E10, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 0) (x := 11)
        (v := .int ((2 : Nat) : Int)) E8 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 2) rfl) rfl
      obtain ⟨m11, R11, E11, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 2) (x := 12)
        (v := .int ((st.map.mask * 2 : Nat) : Int)) E10 rfl rfl rfl
        (fun m' E => rvalue_binop' (E.atInt (r := 0) (off := 24) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [upd, h08])
            (.head _) rfl (rdM E).1 (rdM E).2.1)
          (E.int (x := 11) (cs := [(0, u64, .int ((2 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)
          (VecInt.mul_eval (a := st.map.mask) (b := 2) (by omega) (by decide) (by omega))) (g_u64 (by omega))
      obtain ⟨m12, R12, E12, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 4) (x := 13)
        (v := .int ((1 : Nat) : Int)) E11 rfl rfl rfl (fun m' E => rvalue_cast_eq (int_const 1) rfl) rfl
      obtain ⟨m13, R13, E13, -⟩ := g_live_assign (P := program) (o := orc) (k := k) (b := 6) (i := 6) (x := 14)
        (v := .int ((st.map.mask * 2 + 1 : Nat) : Int)) E12 rfl rfl rfl
        (fun m' E => rvalue_binop' (E.int (x := 12) (cs := [(0, u64, .int ((st.map.mask * 2 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)
          (E.int (x := 13) (cs := [(0, u64, .int ((1 : Nat) : Int))]) (by simp [upd]) (.head _) rfl)
          (g_add_eval (a := st.map.mask * 2) (b := 1) (by omega) (by decide) (by omega))) (g_u64 (by omega))
      obtain ⟨m14, s14, E14, -⟩ := g_assign (P := program) (o := orc) (k := k) (f := f) (b := 6) (i := 8) (x := 6)
        (v := .int ((st.map.mask * 2 + 1 : Nat) : Int)) (cs := []) E13 rfl (by simp [upd, h68]) rfl
        (rvalue_use (E13.var (x := 14) (cs := [(0, u64, .int ((st.map.mask * 2 + 1 : Nat) : Int))]) (by simp [upd]) (.head _) rfl))
        (g_u64 (by omega))
      have gW2 : growthW (st.map.mask * 2 + 1) = st.map.mask * 2 + 1 - (st.map.mask * 2 + 1 + 1) / 8 := growthW_eq (by omega)
      exact grow_tail fresh h E14 (b := 7) (i := 0) rfl
        (g_ops2 (E14.var (x := 0) (cs := [(0, .ptr, .ptr pb off 0)]) (by simp [upd, h08]) (.head _) rfl)
          (E14.var (x := 6) (cs := [(0, u64, .int ((st.map.mask * 2 + 1 : Nat) : Int))]) (by simp [upd]) (.head _) rfl))
        rfl rfl ⟨⟨j + 1, by rw [show st.map.mask * 2 + 1 + 1 = (st.map.mask + 1) * 2 by omega, hj]; rfl⟩, by omega⟩
        (by rw [gW2]; omega) orc k
        ((R0.trans R1).trans R2 |>.step s3 |>.trans R4 |>.trans R5 |>.trans R6 |>.step s7 |>.trans R8 |>.step s9 |>.trans R10
          |>.trans R11 |>.trans R12 |>.trans R13 |>.step s14 |>.step (g_goto rfl)) (fun h => by omega)

/-- `grow`'s triple, and under an oracle that `Grants` it does not throw where the doubled storage,
`18 * (mask + 1)` bytes, is within `PTRDIFF_MAX`, which every block it may ask for then is. -/
theorem grow_oracle (pb off g : Nat) (st : MapState) :
    TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowPost pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) :=
  grow_main pb off g st

theorem grow_correct (pb off g : Nat) (st : MapState) :
    Triple program growFn (GrowPre pb off g st) (GrowPost pb off g st) :=
  (grow_oracle pb off g st).triple fun _ _ _ _ _ h => h.1

/-- `insert`'s triple, and under an oracle that `Grants` it does not throw where the doubled storage is
within `PTRDIFF_MAX`. -/
theorem insert_oracle (pb off g : Nat) (st : MapState) (k v : Int) :
    TripleO program insertFn (InsertAnyPre pb off g st k v)
      (fun o m vs r m' => InsertPost pb off g st k v m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) :=
  insert_core grow_oracle pb off g st k v

theorem insert_correct (pb off g : Nat) (st : MapState) (k v : Int) :
    Triple program insertFn (InsertAnyPre pb off g st k v) (InsertPost pb off g st k v) :=
  (insert_oracle pb off g st k v).triple fun _ _ _ _ _ h => h.1

/-- Under an oracle that gives every allocation, `insert` returns where the doubled storage, `18 * (mask + 1)`
bytes, is within `PTRDIFF_MAX`: its exception needs `malloc`'s null. -/
theorem insert_grants (pb off g : Nat) (st : MapState) (k v : Int) {o : Oracle} (hg : Grants o)
    (small : 18 * (st.map.mask + 1) ≤ ptrdiffMax) {m : Mem} {vs : List Value} (kk : Nat)
    (h : InsertAnyPre pb off g st k v m vs) :
    ∃ n w, (program.run o n (insertFn.call m vs kk)).Ends (.ret w) := by
  obtain ⟨n, r, e, p, gr⟩ := insert_oracle pb off g st k v o m vs kk h
  match r, e, p, gr with
  | .ret w, e, _, _ => exact ⟨n, w, e⟩
  | .trap, _, p, _ => exact p.elim
  | .unwind x, _, _, gr => exact absurd rfl (gr small hg x)

end TbcHeap.Lowered.MapInt
