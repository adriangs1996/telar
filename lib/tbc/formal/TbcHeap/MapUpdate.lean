import TbcHeap.MapLocate

/-!
# `ds::Map`'s insertion and removal

`firstFree`, `add`, `insert`, `erase` and `remove`: insertion into the first free slot of the key's
probe and removal of the key's slot keep the `Map`'s representation, its invariants among them
(`TbcDs.MapM.add_inv`, `erase_inv`), and change the map it holds by the key alone
(`TbcDs.MapM.add_holds`, `erase_holds`). `erase` empties the slot only when the C++'s test,
`lastFromEnd(before) + first(after) < width`, holds, which gives `TbcDs.MapM.EraseEmpties`
(`eraseEmpties_of_test`).

The runs are followed statement by statement: a frame of the function at a block and statement (`F`),
alone on the stack (`St`), the rest of its run ending as the postcondition says (`Fin`). A local is
tracked by what it holds (`Has`), its block hidden; each step states what it leaves of the other
locals (`Keep`) and of the blocks below the frame (`Lw`), which the locals' distinct blocks (`Dist`)
give. No run changes the globals (`globals_run_update`), which `MapAt`'s global needs and no callee's
triple states.
-/

namespace TbcHeap.Lowered.MapInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.BoxInt (u64 Fits Mem.Root.canWrite)
open TbcHeap.Lowered.StringInt (i8 u8)
open TbcDs (Ctrl)

/-! ## Frames, runs and locals

A frame of a lowered function `fn` at block `b`, statement `i`, its locals' blocks `L`, alone on the
stack; a run reaching another (`Reach`) or ending as a postcondition says (`Fin`). A local is tracked
by what it holds (`Has`), the block hidden: a step states what it leaves of every other local (`Keep`),
which the locals' distinct blocks (`Dist`) give. -/

private abbrev F (fn : Func) (L : List Nat) (b i : Nat) : Frame :=
  { func := fn, locals := L, block := b, index := i, exn := none }

private abbrev St (m : Mem) (k : Nat) (fr : Frame) : State := { mem := m, made := k, stack := [fr], status := .running }

private def Reach (P : Program) (o : Oracle) (s s' : State) : Prop := ∃ n, P.run o n s = s'

private theorem Reach.one {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') : Reach P o s s' := ⟨1, h⟩

private theorem Reach.trans {P : Program} {o : Oracle} {s s' s'' : State} (h : Reach P o s s') (h' : Reach P o s' s'') :
    Reach P o s s'' := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨b, hb⟩ := h'
  exact ⟨a + b, by rw [run_add, ha, hb]⟩

/-- Every run from `s` ends, as `post` says. -/
private def Fin (P : Program) (o : Oracle) (s : State) (post : Outcome → Mem → Prop) : Prop :=
  ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem

private theorem Reach.fin {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} (h : Reach P o s s')
    (f : Fin P o s' post) : Fin P o s post := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨n, r, e, p⟩ := f
  exact ⟨a + n, r, by rw [run_add, ha]; exact e, by rw [run_add, ha]; exact p⟩

private theorem Fin.step {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} (h : P.step o s = s')
    (f : Fin P o s' post) : Fin P o s post := (Reach.one h).fin f

private theorem Fin.done {P : Program} {o : Oracle} {s : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (e : s.Ends r) (hp : post r s.mem) : Fin P o s post := ⟨0, r, e, hp⟩

/-- The blocks of distinct locals are distinct. -/
private def Dist (L : List Nat) : Prop := ∀ x y c : Nat, L[x]? = some c → L[y]? = some c → x = y

private theorem dist_range (N n : Nat) : Dist (List.range' N n) := by
  intro x y c hx hy
  have lx : x < n := by
    rcases Nat.lt_or_ge x n with h | h
    · exact h
    · rw [List.getElem?_eq_none (by simpa using h)] at hx; cases hx
  have ly : y < n := by
    rcases Nat.lt_or_ge y n with h | h
    · exact h
    · rw [List.getElem?_eq_none (by simpa using h)] at hy; cases hy
  rw [List.getElem?_range' lx] at hx
  rw [List.getElem?_range' ly] at hy
  have := Option.some.inj hx
  have := Option.some.inj hy
  omega

private theorem dist_set {L : List Nat} {x n : Nat} (d : Dist L) (h : ∀ c ∈ L, c < n) : Dist (L.set x n) := by
  intro a b c ha hb
  rw [List.getElem?_set] at ha hb
  split at ha <;> split at hb
  · omega
  · split at ha
    · cases ha; have := h _ (List.mem_of_getElem? hb); omega
    · cases ha
  · split at hb
    · cases hb; have := h _ (List.mem_of_getElem? ha); omega
    · cases hb
  · exact d a b c ha hb

/-- A frame entered from `m0`, at `m`, its locals `L`. -/
private structure FS (fn : Func) (rs : List (Value × Nat)) (own : Nat → Prop) (m0 m : Mem) (L : List Nat) : Prop where
  inv : Inv rs own m0 m L
  dist : Dist L
  len : L.length = fn.locals.length

private theorem FS.lt {fn : Func} {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m : Mem} {L : List Nat} {x c : Nat}
    (S : FS fn rs own m0 m L) (h : L[x]? = some c) : m0.next ≤ c ∧ c < m.next :=
  ⟨S.inv.above c (List.mem_of_getElem? h), S.inv.below c (List.mem_of_getElem? h)⟩

private theorem FS.ne {fn : Func} {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m : Mem} {L : List Nat} {x y c d : Nat}
    (S : FS fn rs own m0 m L) (hx : L[x]? = some c) (hy : L[y]? = some d) (ne : x ≠ y) : c ≠ d :=
  fun e => ne (S.dist x y c hx (e ▸ hy))

/-- Scalar local `x` of `fn`, in block `L[x]`, alive, reached only through its root, holds `v`. -/
private def Has (fn : Func) (m : Mem) (L : List Nat) (x : Nat) (v : Value) : Prop :=
  ∃ c ty, L[x]? = some c ∧ fn.locals[x]? = some (.val ty) ∧ m.Own c ∧ (m.blocks c).size = ty.width ∧
    m.read (.ptr c 0 0) ty = some v

/-- ... alive, of type `ty`, whatever it holds. -/
private def Sl (fn : Func) (m : Mem) (L : List Nat) (x : Nat) (ty : MemTy) : Prop :=
  ∃ c, L[x]? = some c ∧ fn.locals[x]? = some (.val ty) ∧ m.Own c ∧ (m.blocks c).size = ty.width

/-- Object local `x` of `fn`, of 16 bytes, is block `c`, alive and reached only through its root. -/
private def Ob (fn : Func) (m : Mem) (L : List Nat) (x c : Nat) : Prop :=
  L[x]? = some c ∧ fn.locals[x]? = some (.obj 16) ∧ m.Own c ∧ (m.blocks c).size = 16

/-- Block `c` holds a span: its data and its count. -/
private def Sp (m : Mem) (c : Nat) (p : Value) (n : Nat) : Prop :=
  m.read (.ptr c 0 0) .ptr = some p ∧ m.read (.ptr c 8 0) u64 = some (.int n)

section Locals

variable {fn : Func} {m m' : Mem} {L L' : List Nat} {x y c : Nat} {v : Value} {ty : MemTy}

private theorem Has.val (h : Has fn m L x v) (b i : Nat) : ∃ c ty, Val m (F fn L b i) x c ty v := by
  obtain ⟨c, ty, h1, h2, h3, h4, h5⟩ := h
  exact ⟨c, ty, ⟨⟨⟨h1, h2⟩, h3, h4⟩, h5⟩⟩

private theorem Has.val' (h : Has fn m L x v) (ht : fn.locals[x]? = some (.val ty)) (b i : Nat) :
    ∃ c, Val m (F fn L b i) x c ty v := by
  obtain ⟨c, ty', h1, h2, h3, h4, h5⟩ := h
  rw [ht] at h2; cases h2
  exact ⟨c, ⟨⟨⟨h1, ht⟩, h3, h4⟩, h5⟩⟩

private theorem Has.op {b i : Nat} (h : Has fn m L x v) : m.operand (F fn L b i) (.copy (.var x)) = .ok (m, v) := by
  obtain ⟨c, ty, hv⟩ := h.val b i; exact hv.operand

private theorem Has.int {b i : Nat} {n : Int} (h : Has fn m L x (.int n)) :
    m.int (F fn L b i) (.copy (.var x)) = .ok (m, n) := by
  obtain ⟨c, ty, hv⟩ := h.val b i; exact hv.int

private theorem Has.sl (h : Has fn m L x v) (ht : fn.locals[x]? = some (.val ty)) : Sl fn m L x ty := by
  obtain ⟨c, ty', h1, h2, h3, h4, -⟩ := h
  rw [ht] at h2; cases h2
  exact ⟨c, h1, ht, h3, h4⟩

private theorem ne_of_nm {y x : Nat} (h : y ∉ [x]) : y ≠ x := fun e => h (e ▸ List.mem_singleton_self _)

/-- Block `c` reads in `m'` as in `m`, keeps its kind and what may read it, and stays reached only
through its root, of its size. -/
private def Same (m m' : Mem) (c : Nat) : Prop :=
  (m.Own c → m'.Own c ∧ (m'.blocks c).size = (m.blocks c).size) ∧
    (∀ off t ty, m'.read (.ptr c off t) ty = m.read (.ptr c off t) ty) ∧ (m'.blocks c).kind = (m.blocks c).kind ∧
    ∀ off t, m.CanRead (.ptr c off t) → m'.CanRead (.ptr c off t)

private theorem Same.of_eq (e : m'.blocks c = m.blocks c) : Same m m' c :=
  ⟨fun o => ⟨Mem.Own.of_block_eq e o, by rw [e]⟩, fun off t ty => read_of_block_eq e off t ty, by rw [e],
   fun _ _ h => canRead_of_block_eq e h⟩

private theorem Same.of_keeps {N : Nat} {p : Value} {n : Nat} (k : Keeps N m m' p n) (lt : c < N) (ap : Apart p c) :
    Same m m' c :=
  ⟨fun o => ⟨k.own c lt o, (k.root c _ lt o.root).2.1⟩,
   fun off t ty => k.read c off t ty lt fun pb poff pt e => Or.inl (ap pb poff pt e), k.kind c lt,
   fun off t h => k.can c off t lt ap h⟩

private theorem Same.trans {m'' : Mem} (h : Same m m' c) (h' : Same m' m'' c) : Same m m'' c :=
  ⟨fun o => let ⟨o1, s1⟩ := h.1 o; let ⟨o2, s2⟩ := h'.1 o1; ⟨o2, s2.trans s1⟩,
   fun off t ty => (h'.2.1 off t ty).trans (h.2.1 off t ty), h'.2.2.1.trans h.2.2.1,
   fun off t c => h'.2.2.2 off t (h.2.2.2 off t c)⟩

/-- What steps from `m`, `L` to `m'`, `L'` leave of every local but those of `xs`: its block, as it was. -/
private def Keep (m m' : Mem) (L L' : List Nat) (xs : List Nat) : Prop :=
  ∀ y, y ∉ xs → L'[y]? = L[y]? ∧ ∀ c, L[y]? = some c → Same m m' c

private theorem Keep.trans {m'' : Mem} {L'' : List Nat} {xs ys : List Nat} (K : Keep m m' L L' xs)
    (K' : Keep m' m'' L' L'' ys) : Keep m m'' L L'' (xs ++ ys) := fun y ne => by
  have n1 : y ∉ xs := fun h => ne (List.mem_append_left _ h)
  have n2 : y ∉ ys := fun h => ne (List.mem_append_right _ h)
  exact ⟨((K' y n2).1).trans (K y n1).1, fun c hc => ((K y n1).2 c hc).trans ((K' y n2).2 c (by rw [(K y n1).1]; exact hc))⟩

private theorem Keep.refl : Keep m m L L [] := fun _ _ => ⟨rfl, fun _ _ => Same.of_eq rfl⟩

private theorem Has.tr {xs : List Nat} (K : Keep m m' L L' xs) (ne : y ∉ xs) (h : Has fn m L y v) : Has fn m' L' y v := by
  obtain ⟨c, ty, h1, h2, h3, h4, h5⟩ := h
  obtain ⟨e1, e2⟩ := K y ne
  obtain ⟨o, sz⟩ := (e2 c h1).1 h3
  exact ⟨c, ty, by rw [e1]; exact h1, h2, o, by rw [sz]; exact h4, by rw [(e2 c h1).2.1]; exact h5⟩

private theorem Sl.tr {xs : List Nat} (K : Keep m m' L L' xs) (ne : y ∉ xs) (h : Sl fn m L y ty) : Sl fn m' L' y ty := by
  obtain ⟨c, h1, h2, h3, h4⟩ := h
  obtain ⟨e1, e2⟩ := K y ne
  obtain ⟨o, sz⟩ := (e2 c h1).1 h3
  exact ⟨c, by rw [e1]; exact h1, h2, o, by rw [sz]; exact h4⟩

private theorem Ob.tr {xs : List Nat} (K : Keep m m' L L' xs) (ne : y ∉ xs) (h : Ob fn m L y c) : Ob fn m' L' y c := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  obtain ⟨e1, e2⟩ := K y ne
  obtain ⟨o, sz⟩ := (e2 c h1).1 h3
  exact ⟨by rw [e1]; exact h1, h2, o, by rw [sz]; exact h4⟩

private theorem Sp.tr {p : Value} {n : Nat} {xs : List Nat} (K : Keep m m' L L' xs) (ne : y ∉ xs) (hy : L[y]? = some c) (h : Sp m c p n) :
    Sp m' c p n := by
  have e := (K y ne).2 c hy
  exact ⟨by rw [e.2.1]; exact h.1, by rw [e.2.1]; exact h.2⟩

/-- The blocks below `N` but those `X` holds are the `Same` in `m'` as in `m`. -/
private def Lw (N : Nat) (X : Nat → Prop) (m m' : Mem) : Prop := ∀ c, c < N → ¬X c → Same m m' c

private theorem Lw.trans {N : Nat} {X : Nat → Prop} {m'' : Mem} (h : Lw N X m m') (h' : Lw N X m' m'') : Lw N X m m'' :=
  fun c lt nx => (h c lt nx).trans (h' c lt nx)

private theorem Lw.mono {N : Nat} {X Y : Nat → Prop} (h : Lw N X m m') (hy : ∀ c, X c → Y c) : Lw N Y m m' :=
  fun c lt ny => h c lt fun hx => ny (hy c hx)

private theorem Lw.of_low {N : Nat} {X : Nat → Prop} (e : ∀ c, c < N → m'.blocks c = m.blocks c) : Lw N X m m' :=
  fun c lt _ => Same.of_eq (e c lt)

private theorem Lw.of_ne {N : Nat} {X : Nat → Prop} (e : ∀ c, c < N → ¬X c → m'.blocks c = m.blocks c) : Lw N X m m' :=
  fun c lt nx => Same.of_eq (e c lt nx)

private theorem Lw.of_keeps {N N' : Nat} {X : Nat → Prop} {p : Value} {n : Nat} (k : Keeps N' m m' p n) (le : N ≤ N')
    (hx : ∀ qb qo qt, p = .ptr qb qo qt → qb < N → X qb) : Lw N X m m' :=
  fun c lt nx => Same.of_keeps k (by omega) fun qb qo qt e ec => nx (ec ▸ hx qb qo qt e (ec ▸ lt))

private theorem Lw.of_loads {N : Nat} {X : Nat → Prop} (h : Loads m m') (le : N ≤ m.next) : Lw N X m m' :=
  Lw.of_keeps (h.keeps .null 0) le fun _ _ _ e => by cases e

/-- The blocks below `N` are the `Same` in `m'` as in `m`. -/
private abbrev Rd (N : Nat) (m m' : Mem) : Prop := Lw N (fun _ => False) m m'

private theorem Rd.trans {N : Nat} {m'' : Mem} (h : Rd N m m') (h' : Rd N m' m'') : Rd N m m'' := Lw.trans h h'

private theorem Rd.of_low {N : Nat} (e : ∀ c, c < N → m'.blocks c = m.blocks c) : Rd N m m' := Lw.of_low e

private theorem Rd.of_loads {N : Nat} (h : Loads m m') (le : N ≤ m.next) : Rd N m m' := Lw.of_loads h le

end Locals

/-! ## Steps -/

section Steps

variable {P : Program} {o : Oracle} {k : Nat} {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m : Mem}
  {L : List Nat} {fn : Func} {b i x : Nat}

private theorem FS.get {t : LocalTy} (S : FS fn rs own m0 m L) (ht : fn.locals[x]? = some t) :
    ∃ b0, L[x]? = some b0 := by
  have lt : x < fn.locals.length := by
    rcases Nat.lt_or_ge x fn.locals.length with h | h
    · exact h
    · rw [List.getElem?_eq_none h] at ht; cases ht
  exact ⟨L[x]'(by rw [S.len]; exact lt), List.getElem?_eq_getElem _⟩

/-- `live x`: a fresh block at `m.next` for `x`; every other local as it was. -/
private theorem s_live {t : LocalTy} (S : FS fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (ht : fn.locals[x]? = some t) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      FS fn rs own m0 m' (L.set x m.next) ∧ m'.next = m.next + 1 ∧ (L.set x m.next)[x]? = some m.next ∧
      m'.Own m.next ∧ (m'.blocks m.next).size = t.size ∧ Keep m m' L (L.set x m.next) [x] ∧
      ∀ c, c < m0.next → m'.blocks c = m.blocks c := by
  obtain ⟨b0, h0⟩ := S.get ht
  have lt : x < L.length := by
    rcases Nat.lt_or_ge x L.length with h | h
    · exact h
    · rw [List.getElem?_eq_none h] at h0; cases h0
  have hb0 := S.lt h0
  refine ⟨_, step_stmt hs (by simp) (exec_live (fr := F fn L b i) h0 ht), ⟨S.inv.live h0 _,
    dist_set S.dist (fun c hc => S.inv.below c hc), by simp [S.len]⟩, by simp, List.getElem?_set_self lt,
    Mem.own_alloc_fresh _ _ _, size_fresh _ _ _, fun y ne => ⟨List.getElem?_set_ne (Ne.symm (ne_of_nm ne)), fun c hc => ?_⟩,
    fun c hc => ?_⟩
  · have := S.lt hc
    refine Same.of_eq ?_
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (S.ne hc h0 (ne_of_nm ne))]
  · rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (by omega)]

/-- `live x` of a scalar local. -/
private theorem s_live_val (S : FS fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (ht : fn.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      FS fn rs own m0 m' (L.set x m.next) ∧ m'.next = m.next + 1 ∧ Sl fn m' (L.set x m.next) x ty ∧
      Keep m m' L (L.set x m.next) [x] ∧ ∀ c, c < m0.next → m'.blocks c = m.blocks c := by
  obtain ⟨m', st, S', nx, hx, ow, sz, K, lo⟩ := s_live (P := P) (o := o) (k := k) S hs ht
  exact ⟨m', st, S', nx, ⟨m.next, hx, ht, ow, sz⟩, K, lo⟩

/-- `live x` of an object local of 16 bytes. -/
private theorem s_live_obj (S : FS fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (ht : fn.locals[x]? = some (.obj 16)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      FS fn rs own m0 m' (L.set x m.next) ∧ m'.next = m.next + 1 ∧ Ob fn m' (L.set x m.next) x m.next ∧
      Keep m m' L (L.set x m.next) [x] ∧ ∀ c, c < m0.next → m'.blocks c = m.blocks c := by
  obtain ⟨m', st, S', nx, hx, ow, sz, K, lo⟩ := s_live (P := P) (o := o) (k := k) S hs ht
  exact ⟨m', st, S', nx, ⟨hx, ht, ow, sz⟩, K, lo⟩

/-- `x = rv`, of a scalar local, `rv` changing nothing. -/
private theorem s_assign {rv : Rvalue} {v : Value} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.assign (.var x) rv)) (hx : Sl fn m L x ty)
    (hr : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FS fn rs own m0 m' L ∧ m'.next = m.next ∧
      Has fn m' L x v ∧ Keep m m' L L [x] ∧ ∀ c, c < m0.next → m'.blocks c = m.blocks c := by
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have hc := S.lt h1
  obtain ⟨m', hw, hv, oth, nx, fr', al⟩ := Slot.store (fr := F fn L b i) ⟨⟨h1, h2⟩, h3, h4⟩ adm
  refine ⟨m', step_stmt hs (by simp) (exec_assign hr hw), ⟨S.inv.local_ (fun c' lt => oth c' (by omega))
    (fr' S.inv.fresh) al (by omega), S.dist, S.len⟩, nx, ⟨c, ty, h1, h2, hv.own, hv.size, hv.read⟩,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_eq (oth c' (S.ne hc' h1 (ne_of_nm ne)))⟩, fun c' lt => oth c' (by omega)⟩

/-- Back from a call, its value into `x`. -/
private theorem s_resume {g : String} {args : List Operand} {v : Value} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (hx : Sl fn m L x ty) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [F fn L b i], status := .ret (some v) } = St m' k (F fn L b (i + 1)) ∧
      FS fn rs own m0 m' L ∧ m'.next = m.next ∧ Has fn m' L x v ∧ Keep m m' L L [x] ∧
      ∀ c, c < m0.next → m'.blocks c = m.blocks c := by
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have hc := S.lt h1
  obtain ⟨m', hw, hv, oth, nx, fr', al⟩ := Slot.store (fr := F fn L b i) ⟨⟨h1, h2⟩, h3, h4⟩ adm
  refine ⟨m', step_resume_some hs hw, ⟨S.inv.local_ (fun c' lt => oth c' (by omega))
    (fr' S.inv.fresh) al (by omega), S.dist, S.len⟩, nx, ⟨c, ty, h1, h2, hv.own, hv.size, hv.read⟩,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_eq (oth c' (S.ne hc' h1 (ne_of_nm ne)))⟩, fun c' lt => oth c' (by omega)⟩

/-- Back from a call without a destination. -/
private theorem s_resume_none {g : String} {args : List Operand} {v : Option Value}
    (hs : (F fn L b i).stmt? = some (.call none g args)) :
    P.step o { mem := m, made := k, stack := [F fn L b i], status := .ret v } = St m k (F fn L b (i + 1)) :=
  step_resume hs

/-- `dead x` of a local. -/
private theorem s_dead (S : FS fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.dead x)) {b0 : Nat}
    (h0 : L[x]? = some b0) :
    P.step o (St m k (F fn L b i)) = St (m.endBlock b0) k (F fn L b (i + 1)) ∧ FS fn rs own m0 (m.endBlock b0) L ∧
      Keep m (m.endBlock b0) L L [x] ∧ ∀ c, c < m0.next → (m.endBlock b0).blocks c = m.blocks c := by
  have hb := S.lt h0
  refine ⟨step_stmt hs (by simp) (by simp only [Mem.exec, h0]; rfl), ⟨S.inv.call'
    (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega))
    (fun c _ d => by by_cases e : c = b0 <;> simp [Mem.endBlock, e, d])
    (fun c le => by have := S.inv.fresh c le; by_cases e : c = b0 <;> simp [Mem.endBlock, e, this])
    (S.inv.fresh.endBlock _) (Nat.le_refl _), S.dist, S.len⟩,
    fun y ne => ⟨rfl, fun c hc => Same.of_eq (Mem.endBlock_other _ (S.ne hc h0 (ne_of_nm ne)))⟩,
    fun c lt => Mem.endBlock_other _ (by omega)⟩

/-- `dead x`, its memory named. -/
private theorem s_dead' (S : FS fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.dead x)) {b0 : Nat}
    (h0 : L[x]? = some b0) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FS fn rs own m0 m' L ∧
      Keep m m' L L [x] ∧ (∀ c, c < m0.next → m'.blocks c = m.blocks c) ∧ ∀ c, c ≠ b0 → m'.blocks c = m.blocks c :=
  let ⟨a, b', c, d⟩ := s_dead (P := P) (o := o) (k := k) S hs h0
  ⟨_, a, b', c, d, fun _ ne => Mem.endBlock_other _ ne⟩

private theorem s_goto {l : Label} (ht : (F fn L b i).term? = some (.goto l)) :
    P.step o (St m k (F fn L b i)) = St m k (F fn L l 0) := step_goto' ht

private theorem s_branch {c : Nat} {yes no : Label} {n : Int} (ht : (F fn L b i).term? = some (.branch (.copy (.var c)) yes no))
    (hv : Has fn m L c (.int n)) :
    P.step o (St m k (F fn L b i)) = St m k (F fn L (if n = 0 then no else yes) 0) := step_branch' ht hv.int

private theorem s_ret {c : Nat} {v : Value} (ht : (F fn L b i).term? = some (.ret (some (.copy (.var c)))))
    (hv : Has fn m L c v) :
    P.step o (St m k (F fn L b i)) = { mem := m.release (F fn L b i), made := k, stack := [], status := .ret (some v) } :=
  step_ret' ht hv.op

/-- `*(r + off) = rv` into an object local `z` that `r` points to. -/
private theorem s_store_obj {r z c off : Nat} {rv : Rvalue} {v : Value} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr : Has fn m L r (.ptr c 0 0))
    (htr : fn.locals[r]? = some (.val .ptr)) (hz : Ob fn m L z c) (fits : off + ty.width ≤ 16) (hv : m.rvalue (F fn L b i) rv = .ok (m, v))
    (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FS fn rs own m0 m' L ∧ m'.next = m.next ∧
      Ob fn m' L z c ∧ m'.read (.ptr c off 0) ty = some v ∧
      (∀ off' ty', off' + ty'.width ≤ off ∨ off + ty.width ≤ off' →
        m'.read (.ptr c off' 0) ty' = m.read (.ptr c off' 0) ty') ∧
      Keep m m' L L [z] ∧ ∀ c', c' < m0.next → m'.blocks c' = m.blocks c' := by
  obtain ⟨h1, h2, h3, h4⟩ := hz
  have hc := S.lt h1
  obtain ⟨cr, vr⟩ := hr.val' htr b i
  obtain ⟨m', hst, own', rd, sz, nx, oth⟩ := store_own (off := 0 + off) h3 (by rw [h4]; omega) adm
  have hoff : m.offset (.ptr c 0 0) off 1 = .ok (.ptr c (0 + off) 0) := offset_in off h3.1 (by rw [h4]; omega)
  have kp : Keeps m.next m m' (.ptr c (0 + off) 0) ty.width :=
    Keeps.of_store hst (fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega) ⟨_, _, _, rfl⟩
  refine ⟨m', step_stmt hs (by simp) (exec_assign hv (write_at vr.loc vr.own vr.read hoff hst)),
    ⟨S.inv.local_ (fun c' lt => oth c' (by omega)) (S.inv.fresh.store hst) (alive_store hst) (by omega), S.dist, S.len⟩,
    nx, ⟨h1, h2, own', by rw [sz]; exact h4⟩, by rw [Nat.zero_add] at rd; exact rd, fun off' ty' d => ?_,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_eq (oth c' (S.ne hc' h1 (ne_of_nm ne)))⟩, fun c' lt => oth c' (by omega)⟩
  exact kp.read c off' 0 ty' hc.2 fun _ _ _ e => by cases e; omega

/-- A call returning into `x` a value `Q` describes, the callee only loading. -/
private theorem s_callq {g : String} {args : List Operand} {f : Func} {vs : List Value} {Q : Value → Prop}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    (hpost : ∀ r m', post m vs r m' → ∃ U, r = .ret (some U) ∧ ty.admits U = true ∧ Q U ∧ Loads m m')
    (hx : Sl fn m L x ty) :
    ∃ U m' k', Q U ∧ Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FS fn rs own m0 m' L ∧
      Has fn m' L x U ∧ Keep m m' L L [x] ∧ Rd m0.next m m' ∧ m.next ≤ m'.next ∧ Lw m0.next (fun _ => False) m m' := by
  obtain ⟨n, r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨U, rfl, adm, hq, ld⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  have S1 : FS fn rs own m0 m1 L :=
    ⟨S.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next, S.dist, S.len⟩
  have K1 : Keep m m1 L L [] := fun y _ => ⟨rfl, fun c hc =>
    Same.of_keeps (ld.keeps .null 0) (S.lt hc).2 fun _ _ _ e => by cases e⟩
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have sm := Same.of_keeps (ld.keeps .null 0) (S.lt h1).2 fun _ _ _ e => by cases e
  obtain ⟨o1, s1⟩ := sm.1 h3
  obtain ⟨m', st, S', nx, hx', K', lo⟩ := s_resume (P := P) (o := o) (k := k1) S1 hs ⟨c, h1, h2, o1, by rw [s1]; exact h4⟩ adm
  have ln := ld.next
  exact ⟨U, m', k1, hq, ⟨n + 1, by rw [run_add, e1]; exact st⟩, S', hx', K1.trans K',
    (Rd.of_loads ld hn).trans (Rd.of_low lo), by omega, (Lw.of_loads ld hn).trans (Lw.of_low lo)⟩

/-- A call returning into `x` a value `U`, the callee only loading. -/
private theorem s_callv {g : String} {args : List Operand} {f : Func} {vs : List Value} {U : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    (hpost : ∀ r m', post m vs r m' → r = .ret (some U) ∧ Loads m m') (hx : Sl fn m L x ty)
    (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FS fn rs own m0 m' L ∧
      Has fn m' L x U ∧ Keep m m' L L [x] ∧ Rd m0.next m m' ∧ m.next ≤ m'.next := by
  obtain ⟨n, r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, ld⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  have S1 : FS fn rs own m0 m1 L :=
    ⟨S.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next, S.dist, S.len⟩
  have K1 : Keep m m1 L L [] := fun y _ => ⟨rfl, fun c hc =>
    Same.of_keeps (ld.keeps .null 0) (S.lt hc).2 fun _ _ _ e => by cases e⟩
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have sm := Same.of_keeps (ld.keeps .null 0) (S.lt h1).2 fun _ _ _ e => by cases e
  obtain ⟨o1, s1⟩ := sm.1 h3
  obtain ⟨m', st, S', nx, hx', K', lo⟩ := s_resume (P := P) (o := o) (k := k1) S1 hs ⟨c, h1, h2, o1, by rw [s1]; exact h4⟩ adm
  have ln := ld.next
  exact ⟨m', k1, ⟨n + 1, by rw [run_add, e1]; exact st⟩, S', hx', K1.trans K',
    (Rd.of_loads ld hn).trans (Rd.of_low lo), by omega⟩

/-- `KeepsOut` below `M` of what keeps every object but one at or above `M`. -/
private theorem keepsOut_above {N M : Nat} {m m' : Mem} {p : Value} {n : Nat} (k : Keeps N m m' p n)
    (hp : ∀ pb poff pt, p = .ptr pb poff pt → M ≤ pb) (le : M ≤ N) : KeepsOut M m m' rs own :=
  ⟨fun b off t ty lt _ _ => k.read b off t ty (by omega) fun pb poff pt e => Or.inl (by have := hp pb poff pt e; omega),
   fun b off t lt _ _ c => k.can b off t (by omega) (fun pb poff pt e => by have := hp pb poff pt e; omega) c,
   fun b k' lt _ r => k.root b k' (by omega) r, fun b lt _ o => k.own b (by omega) o,
   fun b lt d => k.dead b (by omega) d, fun b lt => k.kind b (by omega)⟩

/-- `KeepsOut` below `M` of what keeps every object but one in a block the frame owns or at or above `M`. -/
private theorem keepsOut_of {N M : Nat} {m m' : Mem} {p : Value} {n : Nat} (k : Keeps N m m' p n) (le : M ≤ N)
    (hp : ∀ pb poff pt, p = .ptr pb poff pt → pb < M → own pb) : KeepsOut M m m' rs own :=
  ⟨fun b off t ty lt nb _ => k.read b off t ty (by omega) fun pb poff pt e => Or.inl fun eb =>
      nb (eb ▸ hp pb poff pt e (eb ▸ lt)),
   fun b off t lt nb _ c => k.can b off t (by omega) (fun pb poff pt e eb => nb (eb ▸ hp pb poff pt e (eb ▸ lt))) c,
   fun b k' lt _ r => k.root b k' (by omega) r, fun b lt _ o => k.own b (by omega) o,
   fun b lt d => k.dead b (by omega) d, fun b lt => k.kind b (by omega)⟩

/-- A call without a destination that writes the `n` bytes at `p`, in a block the frame owns or one of its
locals but those of `xs`. -/
private theorem s_call_w {g : String} {args : List Operand} {f : Func} {vs : List Value} {p : Value} {n : Nat}
    {xs : List Nat} {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call none g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    {v0 : Option Value} (hpost : ∀ r m', post m vs r m' → r = .ret v0 ∧ Writes m m' p n)
    (hin : ∀ qb qo qt, p = .ptr qb qo qt → qb < m0.next → own qb)
    (hap : ∀ y c, y ∉ xs → L[y]? = some c → Apart p c) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FS fn rs own m0 m' L ∧
      post m vs (.ret v0) m' ∧ Writes m m' p n ∧ Keep m m' L L xs := by
  obtain ⟨n', r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, w⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  refine ⟨m1, k1, ⟨n' + 1, by rw [run_add, e1]; exact s_resume_none (P := P) (o := o) hs⟩,
    ⟨S.inv.call' (keepsOut_of w.keeps hn hin) w.keeps.dead w.dead w.fresh w.next, S.dist, S.len⟩, hp1, w,
    fun y ny => ⟨rfl, fun c hc => Same.of_keeps w.keeps (S.lt hc).2 (hap y c ny hc)⟩⟩

/-- `*(r + off) = rv` into one of the objects `rs` below the frame, in a block reached only through its root. -/
private theorem s_store_rs {r pb po off n : Nat} {rv : Rvalue} {v : Value} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr : Has fn m L r (.ptr pb po 0))
    (htr : fn.locals[r]? = some (.val .ptr)) (ow : m.Own pb) (hlt : pb < m0.next)
    (fits : po + off + ty.width ≤ (m.blocks pb).size) (mem : (.ptr pb po 0, n) ∈ rs) (inside : off + ty.width ≤ n)
    (hv : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FS fn rs own m0 m' L ∧ m'.next = m.next ∧
      m'.read (.ptr pb (po + off) 0) ty = some v ∧
      (∀ off' ty', off' + ty'.width ≤ po + off ∨ po + off + ty.width ≤ off' →
        m'.read (.ptr pb off' 0) ty' = m.read (.ptr pb off' 0) ty') ∧
      m'.Own pb ∧ (m'.blocks pb).size = (m.blocks pb).size ∧ Keep m m' L L [] ∧
      ∀ c, c ≠ pb → m'.blocks c = m.blocks c := by
  obtain ⟨cr, vr⟩ := hr.val' htr b i
  obtain ⟨m', hst, own', rd, sz, nx, oth⟩ := store_own (off := po + off) ow fits adm
  have hoff : m.offset (.ptr pb po 0) off 1 = .ok (.ptr pb (po + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  have kp : Keeps m.next m m' (.ptr pb (po + off) 0) ty.width :=
    Keeps.of_store hst (fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega) ⟨_, _, _, rfl⟩
  have plt : pb < m.next := Nat.lt_of_lt_of_le hlt S.inv.next
  refine ⟨m', step_stmt hs (by simp) (exec_assign hv (write_at vr.loc vr.own vr.read hoff hst)),
    ⟨S.inv.store hst mem (fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega) ⟨_, _, _, rfl⟩, S.dist, S.len⟩, nx, rd,
    fun off' ty' d => kp.read pb off' 0 ty' plt fun _ _ _ e => by cases e; omega, own', sz,
    fun y _ => ⟨rfl, fun c hc => Same.of_eq (oth c (by have := S.lt hc; omega))⟩, oth⟩

/-- A call without a destination that writes the 16 bytes of an object local `z`, block `c`. -/
private theorem s_call_obj {g : String} {args : List Operand} {f : Func} {vs : List Value} {z c : Nat}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call none g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs) (hz : Ob fn m L z c)
    (hpost : ∀ r m', post m vs r m' → r = .ret none ∧ Writes m m' (.ptr c 0 0) 16) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FS fn rs own m0 m' L ∧
      post m vs (.ret none) m' ∧ Ob fn m' L z c ∧ Keep m m' L L [z] ∧ Rd m0.next m m' ∧ m.next ≤ m'.next ∧
      Lw m0.next (fun _ => False) m m' := by
  obtain ⟨n, r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, w⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  obtain ⟨h1, h2, h3, h4⟩ := hz
  have hc := S.lt h1
  have S1 : FS fn rs own m0 m1 L :=
    ⟨S.inv.call' (keepsOut_above w.keeps (fun _ _ _ e => by cases e; exact hc.1) hn) w.keeps.dead w.dead w.fresh w.next,
      S.dist, S.len⟩
  refine ⟨m1, k1, ⟨n + 1, by rw [run_add, e1]; exact s_resume_none (P := P) (o := o) hs⟩, S1, hp1,
    ⟨h1, h2, w.keeps.own c hc.2 h3, by rw [(w.keeps.root c _ hc.2 h3.root).2.1]; exact h4⟩,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_keeps w.keeps (S.lt hc').2 fun _ _ _ e => by
      cases e; exact S.ne hc' h1 (ne_of_nm ne)⟩,
    Lw.of_keeps w.keeps hn (fun _ _ _ e lt => by cases e; omega), w.next,
    Lw.of_keeps w.keeps hn fun _ _ _ e lt => by cases e; omega⟩

end Steps

/-! ## A frame with blocks beside its locals

After `grow`, `add`'s frame keeps alive the new storage, which is none of its locals and lies above the
frame's start: `FSX X` is `FS` with the blocks `X` alive beside the locals. A step leaves the blocks
below the frame and those of `X` but the ones it writes the `Same` (`Lv`). -/

/-- A frame entered from `m0`, at `m`, its locals `L`, and the blocks `X` alive beside them. -/
private structure FSX (X : List Nat) (fn : Func) (rs : List (Value × Nat)) (own : Nat → Prop) (m0 m : Mem)
    (L : List Nat) : Prop where
  inv : Inv rs own m0 m (X ++ L)
  dist : Dist L
  len : L.length = fn.locals.length
  apart : ∀ c ∈ X, c ∉ L

/-- The blocks below `N` or of `X` but those `Z` holds are the `Same` in `m'` as in `m`. -/
private def Lv (N : Nat) (X : List Nat) (Z : Nat → Prop) (m m' : Mem) : Prop :=
  ∀ c, c < N ∨ c ∈ X → ¬Z c → Same m m' c

section StepsX

variable {P : Program} {o : Oracle} {k : Nat} {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m m' m'' : Mem}
  {L X : List Nat} {fn : Func} {b i x : Nat} {N : Nat} {Z Z' : Nat → Prop} {ty : MemTy}

private theorem Lv.refl : Lv N X Z m m := fun _ _ _ => Same.of_eq rfl

private theorem Lv.trans (h : Lv N X Z m m') (h' : Lv N X Z m' m'') : Lv N X Z m m'' :=
  fun c d z => (h c d z).trans (h' c d z)

private theorem Lv.mono (h : Lv N X Z m m') (hz : ∀ c, Z c → Z' c) : Lv N X Z' m m' :=
  fun c d z => h c d fun e => z (hz c e)

private theorem Lv.of_eq (e : ∀ c, c < N ∨ c ∈ X → ¬Z c → m'.blocks c = m.blocks c) : Lv N X Z m m' :=
  fun c d z => Same.of_eq (e c d z)

private theorem Lv.of_keeps {n : Nat} {p : Value} {w : Nat} (kp : Keeps n m m' p w)
    (hd : ∀ c, c < N ∨ c ∈ X → c < n) (hz : ∀ qb qo qt, p = .ptr qb qo qt → qb < N ∨ qb ∈ X → Z qb) :
    Lv N X Z m m' :=
  fun c d z => Same.of_keeps kp (hd c d) fun qb qo qt e ec => z (by rw [ec]; exact hz qb qo qt e (by rw [← ec]; exact d))

private theorem Lv.of_loads (h : Loads m m') (hd : ∀ c, c < N ∨ c ∈ X → c < m.next) : Lv N X Z m m' :=
  Lv.of_keeps (h.keeps .null 0) hd fun _ _ _ e => by cases e

private theorem FS.toX (S : FS fn rs own m0 m L) : FSX [] fn rs own m0 m L :=
  ⟨S.inv, S.dist, S.len, fun _ h => by simp at h⟩

private theorem FSX.get {t : LocalTy} (S : FSX X fn rs own m0 m L) (ht : fn.locals[x]? = some t) :
    ∃ b0, L[x]? = some b0 := by
  have lt : x < fn.locals.length := by
    rcases Nat.lt_or_ge x fn.locals.length with h | h
    · exact h
    · rw [List.getElem?_eq_none h] at ht; cases ht
  exact ⟨L[x]'(by rw [S.len]; exact lt), List.getElem?_eq_getElem _⟩

private theorem FSX.lt (S : FSX X fn rs own m0 m L) {c : Nat} (h : L[x]? = some c) : m0.next ≤ c ∧ c < m.next :=
  ⟨S.inv.above c (List.mem_append_right _ (List.mem_of_getElem? h)),
   S.inv.below c (List.mem_append_right _ (List.mem_of_getElem? h))⟩

private theorem FSX.ne (S : FSX X fn rs own m0 m L) {y c d : Nat} (hx : L[x]? = some c) (hy : L[y]? = some d)
    (ne : x ≠ y) : c ≠ d :=
  fun e => ne (S.dist x y c hx (e ▸ hy))

/-- A block below the frame or of `X` is below `m.next`. -/
private theorem FSX.dlt (S : FSX X fn rs own m0 m L) {c : Nat} (hc : c < m0.next ∨ c ∈ X) : c < m.next := by
  rcases hc with h | h
  · have := S.inv.next; omega
  · exact S.inv.below c (List.mem_append_left _ h)

/-- ... and none of the locals'. -/
private theorem FSX.nl (S : FSX X fn rs own m0 m L) {c : Nat} (hc : c < m0.next ∨ c ∈ X) : c ∉ L := by
  rcases hc with h | h
  · intro hm; have := S.inv.above c (List.mem_append_right _ hm); omega
  · exact S.apart c h

private theorem FSX.out (S : FSX X fn rs own m0 m L) {y c d : Nat} (hc : c < m0.next ∨ c ∈ X) (hd : L[y]? = some d) :
    c ≠ d :=
  fun e => S.nl hc (by rw [e]; exact List.mem_of_getElem? hd)

/-- `live x`: a fresh block at `m.next` for `x`; every other local and the blocks of `X` as they were. -/
private theorem sx_live {t : LocalTy} (S : FSX X fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (ht : fn.locals[x]? = some t) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      FSX X fn rs own m0 m' (L.set x m.next) ∧ m'.next = m.next + 1 ∧ (L.set x m.next)[x]? = some m.next ∧
      m'.Own m.next ∧ (m'.blocks m.next).size = t.size ∧ Keep m m' L (L.set x m.next) [x] ∧
      Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨b0, h0⟩ := S.get ht
  have lt : x < L.length := by
    rcases Nat.lt_or_ge x L.length with h | h
    · exact h
    · rw [List.getElem?_eq_none h] at h0; cases h0
  have hb0 := S.lt h0
  have h0' : (X ++ L)[X.length + x]? = some b0 := by
    rw [List.getElem?_append_right (by omega)]; simpa using h0
  have e : (X ++ L).set (X.length + x) m.next = X ++ L.set x m.next := by
    rw [List.set_append_right _ _ (by omega)]; simp
  refine ⟨_, step_stmt hs (by simp) (exec_live (fr := F fn L b i) h0 ht), ⟨by rw [← e]; exact S.inv.live h0' _,
    dist_set S.dist (fun c hc => S.inv.below c (List.mem_append_right _ hc)), by simp [S.len],
    fun c hc => Inv.not_mem_set (S.apart c hc) (by have := S.inv.below c (List.mem_append_left _ hc); omega)⟩,
    by simp, List.getElem?_set_self lt, Mem.own_alloc_fresh _ _ _, size_fresh _ _ _,
    fun y ne => ⟨List.getElem?_set_ne (Ne.symm (ne_of_nm ne)), fun c hc => ?_⟩, Lv.of_eq fun c d _ => ?_⟩
  · have := S.lt hc
    refine Same.of_eq ?_
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (S.ne hc h0 (ne_of_nm ne))]
  · have := S.dlt d
    rw [Mem.alloc_other _ _ (by simp only [Mem.endBlock_next]; omega), Mem.endBlock_other _ (S.out d h0)]

private theorem sx_live_val (S : FSX X fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (ht : fn.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      FSX X fn rs own m0 m' (L.set x m.next) ∧ m'.next = m.next + 1 ∧ Sl fn m' (L.set x m.next) x ty ∧
      Keep m m' L (L.set x m.next) [x] ∧ Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨m', st, S', nx, hx, ow, sz, K, lo⟩ := sx_live (P := P) (o := o) (k := k) S hs ht
  exact ⟨m', st, S', nx, ⟨m.next, hx, ht, ow, sz⟩, K, lo⟩

private theorem sx_live_obj (S : FSX X fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.live x))
    (ht : fn.locals[x]? = some (.obj 16)) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn (L.set x m.next) b (i + 1)) ∧
      FSX X fn rs own m0 m' (L.set x m.next) ∧ m'.next = m.next + 1 ∧ Ob fn m' (L.set x m.next) x m.next ∧
      Keep m m' L (L.set x m.next) [x] ∧ Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨m', st, S', nx, hx, ow, sz, K, lo⟩ := sx_live (P := P) (o := o) (k := k) S hs ht
  exact ⟨m', st, S', nx, ⟨hx, ht, ow, sz⟩, K, lo⟩

private theorem sx_assign {rv : Rvalue} {v : Value} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.assign (.var x) rv)) (hx : Sl fn m L x ty)
    (hr : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FSX X fn rs own m0 m' L ∧ m'.next = m.next ∧
      Has fn m' L x v ∧ Keep m m' L L [x] ∧ Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have hc := S.lt h1
  obtain ⟨m', hw, hv, oth, nx, fr', al⟩ := Slot.store (fr := F fn L b i) ⟨⟨h1, h2⟩, h3, h4⟩ adm
  refine ⟨m', step_stmt hs (by simp) (exec_assign hr hw), ⟨S.inv.local_ (fun c' lt => oth c' (by omega))
    (fr' S.inv.fresh) al (by omega), S.dist, S.len, S.apart⟩, nx, ⟨c, ty, h1, h2, hv.own, hv.size, hv.read⟩,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_eq (oth c' (S.ne hc' h1 (ne_of_nm ne)))⟩,
    Lv.of_eq fun c' d _ => oth c' (S.out d h1)⟩

private theorem sx_resume {g : String} {args : List Operand} {v : Value} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (hx : Sl fn m L x ty) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [F fn L b i], status := .ret (some v) } = St m' k (F fn L b (i + 1)) ∧
      FSX X fn rs own m0 m' L ∧ m'.next = m.next ∧ Has fn m' L x v ∧ Keep m m' L L [x] ∧
      Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have hc := S.lt h1
  obtain ⟨m', hw, hv, oth, nx, fr', al⟩ := Slot.store (fr := F fn L b i) ⟨⟨h1, h2⟩, h3, h4⟩ adm
  refine ⟨m', step_resume_some hs hw, ⟨S.inv.local_ (fun c' lt => oth c' (by omega))
    (fr' S.inv.fresh) al (by omega), S.dist, S.len, S.apart⟩, nx, ⟨c, ty, h1, h2, hv.own, hv.size, hv.read⟩,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_eq (oth c' (S.ne hc' h1 (ne_of_nm ne)))⟩,
    Lv.of_eq fun c' d _ => oth c' (S.out d h1)⟩

/-- `dead x`: its block ends, and no other. -/
private theorem sx_dead (S : FSX X fn rs own m0 m L) (hs : (F fn L b i).stmt? = some (.dead x)) {b0 : Nat}
    (h0 : L[x]? = some b0) :
    P.step o (St m k (F fn L b i)) = St (m.endBlock b0) k (F fn L b (i + 1)) ∧ FSX X fn rs own m0 (m.endBlock b0) L ∧
      Keep m (m.endBlock b0) L L [x] ∧ Lv m0.next X (fun _ => False) m (m.endBlock b0) ∧
      ∀ c, c ≠ b0 → (m.endBlock b0).blocks c = m.blocks c := by
  have hb := S.lt h0
  refine ⟨step_stmt hs (by simp) (by simp only [Mem.exec, h0]; rfl), ⟨S.inv.call'
    (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega))
    (fun c _ d => by by_cases e : c = b0 <;> simp [Mem.endBlock, e, d])
    (fun c le => by have := S.inv.fresh c le; by_cases e : c = b0 <;> simp [Mem.endBlock, e, this])
    (S.inv.fresh.endBlock _) (Nat.le_refl _), S.dist, S.len, S.apart⟩,
    fun y ne => ⟨rfl, fun c hc => Same.of_eq (Mem.endBlock_other _ (S.ne hc h0 (ne_of_nm ne)))⟩,
    Lv.of_eq fun c d _ => Mem.endBlock_other _ (S.out d h0), fun _ ne => Mem.endBlock_other _ ne⟩

/-- A call returning into `x` a value `Q` describes, the callee only loading. -/
private theorem sx_callq {g : String} {args : List Operand} {f : Func} {vs : List Value} {Q : Value → Prop}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    (hpost : ∀ r m', post m vs r m' → ∃ U, r = .ret (some U) ∧ ty.admits U = true ∧ Q U ∧ Loads m m')
    (hx : Sl fn m L x ty) :
    ∃ U m' k', Q U ∧ Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FSX X fn rs own m0 m' L ∧
      Has fn m' L x U ∧ Keep m m' L L [x] ∧ m.next ≤ m'.next ∧ Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨n, r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨U, rfl, adm, hq, ld⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have S1 : FSX X fn rs own m0 m1 L :=
    ⟨S.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next, S.dist, S.len, S.apart⟩
  have K1 : Keep m m1 L L [] := fun y _ => ⟨rfl, fun c hc =>
    Same.of_keeps (ld.keeps .null 0) (S.lt hc).2 fun _ _ _ e => by cases e⟩
  obtain ⟨c, h1, h2, h3, h4⟩ := hx
  have sm := Same.of_keeps (ld.keeps .null 0) (S.lt h1).2 fun _ _ _ e => by cases e
  obtain ⟨o1, s1⟩ := sm.1 h3
  obtain ⟨m', st, S', nx, hx', K', lo⟩ := sx_resume (P := P) (o := o) (k := k1) S1 hs ⟨c, h1, h2, o1, by rw [s1]; exact h4⟩ adm
  have ln := ld.next
  exact ⟨U, m', k1, hq, ⟨n + 1, by rw [run_add, e1]; exact st⟩, S', hx', K1.trans K', by omega,
    (Lv.of_loads ld fun c d => S.dlt d).trans lo⟩

/-- A call returning into `x` a value `U`, the callee only loading. -/
private theorem sx_callv {g : String} {args : List Operand} {f : Func} {vs : List Value} {U : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call (some (.var x)) g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    (hpost : ∀ r m', post m vs r m' → r = .ret (some U) ∧ Loads m m') (hx : Sl fn m L x ty)
    (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FSX X fn rs own m0 m' L ∧
      Has fn m' L x U ∧ Keep m m' L L [x] ∧ Lv m0.next X (fun _ => False) m m' ∧ m.next ≤ m'.next := by
  obtain ⟨U', m', k', rfl, R, S', h, K, nx, lv⟩ := sx_callq (P := P) (o := o) (k := k) (Q := fun U' => U' = U) S hs ev
    found spec hp (fun r m' hp => by obtain ⟨rfl, ld⟩ := hpost r m' hp; exact ⟨U, rfl, adm, rfl, ld⟩) hx
  exact ⟨m', k', R, S', h, K, lv, nx⟩

/-- A call without a destination that writes the `n` bytes at `p`, in a block the frame owns or one of its
locals but those of `xs`. -/
private theorem sx_call_w {g : String} {args : List Operand} {f : Func} {vs : List Value} {p : Value} {n : Nat}
    {xs : List Nat} {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call none g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    {v0 : Option Value} (hpost : ∀ r m', post m vs r m' → r = .ret v0 ∧ Writes m m' p n)
    (hin : ∀ qb qo qt, p = .ptr qb qo qt → qb < m0.next → own qb)
    (hap : ∀ y c, y ∉ xs → L[y]? = some c → Apart p c) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FSX X fn rs own m0 m' L ∧
      post m vs (.ret v0) m' ∧ Writes m m' p n ∧ Keep m m' L L xs := by
  obtain ⟨n', r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, w⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  refine ⟨m1, k1, ⟨n' + 1, by rw [run_add, e1]; exact s_resume_none (P := P) (o := o) hs⟩,
    ⟨S.inv.call' (keepsOut_of w.keeps hn hin) w.keeps.dead w.dead w.fresh w.next, S.dist, S.len, S.apart⟩, hp1, w,
    fun y ny => ⟨rfl, fun c hc => Same.of_keeps w.keeps (S.lt hc).2 (hap y c ny hc)⟩⟩

/-- `*(r + off) = rv` into one of the objects `rs` below the frame, in a block reached only through its root. -/
private theorem sx_store_rs {r pb po off n : Nat} {rv : Rvalue} {v : Value} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr : Has fn m L r (.ptr pb po 0))
    (htr : fn.locals[r]? = some (.val .ptr)) (ow : m.Own pb) (hlt : pb < m0.next)
    (fits : po + off + ty.width ≤ (m.blocks pb).size) (mem : (.ptr pb po 0, n) ∈ rs) (inside : off + ty.width ≤ n)
    (hv : m.rvalue (F fn L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FSX X fn rs own m0 m' L ∧ m'.next = m.next ∧
      m'.read (.ptr pb (po + off) 0) ty = some v ∧
      (∀ off' ty', off' + ty'.width ≤ po + off ∨ po + off + ty.width ≤ off' →
        m'.read (.ptr pb off' 0) ty' = m.read (.ptr pb off' 0) ty') ∧
      m'.Own pb ∧ (m'.blocks pb).size = (m.blocks pb).size ∧ Keep m m' L L [] ∧
      ∀ c, c ≠ pb → m'.blocks c = m.blocks c := by
  obtain ⟨cr, vr⟩ := hr.val' htr b i
  obtain ⟨m', hst, own', rd, sz, nx, oth⟩ := store_own (off := po + off) ow fits adm
  have hoff : m.offset (.ptr pb po 0) off 1 = .ok (.ptr pb (po + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  have kp : Keeps m.next m m' (.ptr pb (po + off) 0) ty.width :=
    Keeps.of_store hst (fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega) ⟨_, _, _, rfl⟩
  have plt : pb < m.next := Nat.lt_of_lt_of_le hlt S.inv.next
  refine ⟨m', step_stmt hs (by simp) (exec_assign hv (write_at vr.loc vr.own vr.read hoff hst)),
    ⟨S.inv.store hst mem (fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega) ⟨_, _, _, rfl⟩, S.dist, S.len, S.apart⟩,
    nx, rd, fun off' ty' d => kp.read pb off' 0 ty' plt fun _ _ _ e => by cases e; omega, own', sz,
    fun y _ => ⟨rfl, fun c hc => Same.of_eq (oth c (by have := S.lt hc; omega))⟩, oth⟩

/-- A call without a destination that writes the 16 bytes of an object local `z`, block `c`. -/
private theorem sx_call_obj {g : String} {args : List Operand} {f : Func} {vs : List Value} {z c : Nat}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call none g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs) (hz : Ob fn m L z c)
    (hpost : ∀ r m', post m vs r m' → r = .ret none ∧ Writes m m' (.ptr c 0 0) 16) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FSX X fn rs own m0 m' L ∧
      post m vs (.ret none) m' ∧ Ob fn m' L z c ∧ Keep m m' L L [z] ∧ m.next ≤ m'.next ∧
      Lv m0.next X (fun _ => False) m m' := by
  obtain ⟨n, r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, w⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  obtain ⟨h1, h2, h3, h4⟩ := hz
  have hc := S.lt h1
  have S1 : FSX X fn rs own m0 m1 L :=
    ⟨S.inv.call' (keepsOut_above w.keeps (fun _ _ _ e => by cases e; exact hc.1) hn) w.keeps.dead w.dead w.fresh w.next,
      S.dist, S.len, S.apart⟩
  refine ⟨m1, k1, ⟨n + 1, by rw [run_add, e1]; exact s_resume_none (P := P) (o := o) hs⟩, S1, hp1,
    ⟨h1, h2, w.keeps.own c hc.2 h3, by rw [(w.keeps.root c _ hc.2 h3.root).2.1]; exact h4⟩,
    fun y ne => ⟨rfl, fun c' hc' => Same.of_keeps w.keeps (S.lt hc').2 fun _ _ _ e => by
      cases e; exact S.ne hc' h1 (ne_of_nm ne)⟩, w.next,
    Lv.of_keeps w.keeps (fun _ d => S.dlt d) fun _ _ _ e d => by cases e; exact S.out d h1 rfl⟩

/-- The return of a frame with the blocks `X` alive beside its locals: they stay, every other block from
the frame's start on ends. -/
private theorem FSX.release (S : FSX X fn rs own m0 m L) {fr : Frame} (e : fr.locals = L) :
    KeepsOut m0.next m0 (m.release fr) rs own ∧ (m.release fr).Fresh ∧
      (∀ c, m0.next ≤ c → c ∉ X → ((m.release fr).blocks c).alive = false) ∧ m0.next ≤ (m.release fr).next ∧
      ∀ c, c ∉ L → (m.release fr).blocks c = m.blocks c := by
  subst e
  refine ⟨S.inv.keeps.trans (KeepsOut.of_eq fun c lt => release_low (fun c hc =>
      S.inv.above c (List.mem_append_right _ hc)) lt), S.inv.fresh.release _, fun c le nx => ?_,
    by rw [Mem.release_next]; exact S.inv.next, fun c hc => Mem.release_other _ _ hc⟩
  by_cases hc : c ∈ fr.locals
  · exact Mem.release_local _ _ hc
  · rw [Mem.release_other _ _ hc]
    cases al : (m.blocks c).alive with
    | false => rfl
    | true =>
      rcases List.mem_append.1 (S.inv.conf c le al) with h | h
      · exact absurd h nx
      · exact absurd h hc

end StepsX

/-! ## Operands -/

private theorem ops_cons {m : Mem} {fr : Frame} {op : Operand} {os : List Operand} {v : Value} {vs : List Value}
    (h : m.operand fr op = .ok (m, v)) (t : m.operands fr os = .ok (m, vs)) : m.operands fr (op :: os) = .ok (m, v :: vs) := by
  simp only [Mem.operands, h, t, Res.ok_bind, Res.pure_eq]

private theorem ops_nil {m : Mem} {fr : Frame} : m.operands fr [] = .ok (m, []) := rfl

private theorem rv_addr {m : Mem} {fn : Func} {L : List Nat} {b i x c : Nat} (h : L[x]? = some c) :
    m.rvalue (F fn L b i) (.use (.addr x)) = .ok (m, .ptr c 0 0) := by
  simp [Mem.rvalue, Mem.operand, h, Res.ofOption]

/-- A field of the object a pointer local points to, in a block reached only through its root. -/
private theorem op_at {m : Mem} {fn : Func} {L : List Nat} {b i x c o off : Nat} {ty : MemTy} {v : Value}
    (hr : Has fn m L x (.ptr c o 0)) (htr : fn.locals[x]? = some (.val .ptr)) (own : m.Own c)
    (hv : m.read (.ptr c (o + off) 0) ty = some v) :
    m.operand (F fn L b i) (.copy (.«at» x off ty)) = .ok (m, v) := by
  obtain ⟨cr, vr⟩ := hr.val' htr b i
  exact operand_at vr.loc vr.own vr.read (offset_of_read (by rw [hv]; simp)) (load_own own hv)

private theorem rv_shift {m : Mem} {fr : Frame} {op : ShiftOp} {ty : IntTy} {a c : Operand} {x n r : Int}
    (ha : m.int fr a = .ok (m, x)) (hc : m.int fr c = .ok (m, n)) (he : op.eval ty x n = .ok r) :
    m.rvalue fr (.shift op ty a c) = .ok (m, .int r) := by
  simp only [Mem.rvalue, ha, hc, he, Res.ok_bind, Res.pure_eq]

private theorem untouched_loads {m m' : Mem} (h : Untouched m m') : Loads m m' :=
  Loads.of_all (KeepsAll.of_blocks h.low) h.fresh h.next h.gone

private theorem own_lt {m : Mem} {b : Nat} (o : m.Own b) (fresh : m.Fresh) : b < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh b le; rw [o.1] at this; cases this

/-- A frame entered from `m`, its parameters `Has` what `enter_param` gives. -/
private theorem has_param {f : Func} {m : Mem} {vs : List Value} {i : Nat} {ty : MemTy} {v : Value}
    (hl : f.locals[i]? = some (.val ty)) (hv : vs[i]? = some v) (adm : ty.admits v = true) :
    Has f (m.allocLocals f.locals vs).1 (List.range' m.next f.locals.length) i v := by
  have h := enter_param (m := m) hl hv adm
  exact ⟨_, ty, h.loc.1, hl, h.own, h.size, h.read⟩

private theorem fs_enter {f : Func} {m : Mem} {vs : List Value} {rs : List (Value × Nat)} {own : Nat → Prop}
    (fresh : m.Fresh) : FS f rs own m (m.allocLocals f.locals vs).1 (List.range' m.next f.locals.length) :=
  ⟨Inv.enter fresh, dist_range _ _, by simp⟩

/-! ## No step changes the globals

`Mem.globals` names each global's block as the program was loaded; every step builds its memory with
`{ m with blocks }`, so the name of `empty_group` stays. The callees' triples do not say so: a caller
of one gets it from the run (`globals_run_update`). -/

section Globals

variable {P : Program} {o : Oracle} {fr : Frame} {m m' : Mem}

private theorem g_load {p : Value} {ty : MemTy} {v : Value} (h : m.load p ty = .ok (m', v)) : m'.globals = m.globals := by
  unfold Mem.load at h
  obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨a, -, h⟩ := bind_ok h
  obtain ⟨w, -, h⟩ := bind_ok h
  cases (Prod.mk.inj (pure_ok h)).1
  rfl

private theorem g_store {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') : m'.globals = m.globals := by
  obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok h; rfl

private theorem g_kill {p : Value} {ty : MemTy} (h : m.kill p ty = .ok m') : m'.globals = m.globals := by
  unfold Mem.kill at h
  obtain ⟨⟨b, off, t⟩, -, h⟩ := bind_ok h
  obtain ⟨_, -, h⟩ := bind_ok h
  obtain ⟨a, -, h⟩ := bind_ok h
  cases pure_ok h
  rfl

private theorem g_place {p : Place} {ptr : Value} {ty : MemTy} (h : m.place fr p = .ok (m', ptr, ty)) :
    m'.globals = m.globals := by
  cases p with
  | var x =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | «at» r off ty =>
    unfold Mem.place at h
    obtain ⟨_, -, h⟩ := bind_ok h
    obtain ⟨⟨m1, base⟩, h1, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact g_load h1

private theorem g_operand {op : Operand} {v : Value} (h : m.operand fr op = .ok (m', v)) : m'.globals = m.globals := by
  cases op with
  | const n => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | copy p =>
    unfold Mem.operand at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    exact (g_load h).trans (g_place h1)
  | null => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | addr x =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl
  | global g =>
    unfold Mem.operand at h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    rfl

private theorem g_int {op : Operand} {n : Int} (h : m.int fr op = .ok (m', n)) : m'.globals = m.globals := by
  unfold Mem.int at h
  obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
  cases v with
  | int _ => cases (Prod.mk.inj (pure_ok h)).1; exact g_operand h1
  | _ => cases h

private theorem g_operands {ops : List Operand} {vs : List Value} (h : m.operands fr ops = .ok (m', vs)) :
    m'.globals = m.globals := by
  induction ops generalizing m vs with
  | nil => cases (Prod.mk.inj (pure_ok h)).1; rfl
  | cons op ops ih =>
    unfold Mem.operands at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, vs'⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (ih h2).trans (g_operand h1)

private theorem g_rvalue {rv : Rvalue} {v : Value} (h : m.rvalue fr rv = .ok (m', v)) : m'.globals = m.globals := by
  cases rv with
  | use op => exact g_operand h
  | cast ty a =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact g_int h1
  | binop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_int h2).trans (g_int h1)
  | offset a i scale =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_int h2).trans (g_operand h1)
  | ptrcmp op a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_operand h2).trans (g_operand h1)
  | bitop op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_int h2).trans (g_int h1)
  | shift op ty a b =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    obtain ⟨_, -, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_int h2).trans (g_int h1)
  | count op ty a f =>
    unfold Mem.rvalue at h
    obtain ⟨⟨m1, x⟩, h1, h⟩ := bind_ok h
    obtain ⟨⟨m2, y⟩, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_int h2).trans (g_int h1)

private theorem g_write {p : Place} {v : Value} (h : m.write fr p v = .ok m') : m'.globals = m.globals := by
  unfold Mem.write at h
  obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
  exact (g_store h).trans (g_place h1)

private theorem g_exec {st : Stmt} {fr' : Frame} (h : m.exec fr st = .ok (m', fr')) : m'.globals = m.globals := by
  cases st with
  | assign p rv =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_write h2).trans (g_rvalue h1)
  | kill p =>
    unfold Mem.exec at h
    obtain ⟨⟨m1, ptr, ty⟩, h1, h⟩ := bind_ok h
    obtain ⟨m2, h2, h⟩ := bind_ok h
    cases (Prod.mk.inj (pure_ok h)).1
    exact (g_kill h2).trans (g_place h1)
  | live x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  | dead x =>
    simp only [Mem.exec] at h
    split at h
    · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  | call => cases h

private theorem g_allocLocals (m : Mem) (ts : List LocalTy) (vs : List Value) :
    (m.allocLocals ts vs).1.globals = m.globals := by
  induction ts generalizing m vs with
  | nil => rfl
  | cons t ts ih => exact ih _ vs.tail

private theorem g_extern {k : Nat} {e : Extern} {vs : List Value} {k' : Nat} {v : Option Value}
    (h : e.run o k m vs = .ok (m', k', v)) : m'.globals = m.globals := by
  unfold Extern.run at h
  split at h
  · split at h
    · split at h
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  · split at h
    · split at h
      · split at h
        · obtain ⟨m1, h1, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          exact (g_store h1).trans rfl
        · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
      · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
    · cases h
  · cases (Prod.mk.inj (Res.ok.inj h)).1; rfl
  · split at h
    · obtain ⟨a, ha, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨⟨bs, os, ts⟩, -, h⟩ := bind_ok h
      split at h
      · cases h
      · obtain ⟨a, ha, h⟩ := bind_ok h
        obtain ⟨a', ha', h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨⟨bs, os, ts⟩, -, h⟩ := bind_ok h
      obtain ⟨a, ha, h⟩ := bind_ok h
      obtain ⟨a', ha', h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · split at h
    · simp only at h
      obtain ⟨⟨bd, od, td⟩, -, h⟩ := bind_ok h
      obtain ⟨a, ha, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      rfl
    · cases h
  · cases h

private theorem g_instr {k k' : Nat} {top : List Frame} {st : Status} (h : P.instr o m k fr = .ok (m', k', top, st)) :
    m'.globals = m.globals := by
  unfold Program.instr at h
  split at h
  · cases h
  · split at h
    · obtain ⟨⟨m1, vs⟩, h1, h⟩ := bind_ok h
      dsimp only at h
      split at h
      · obtain ⟨⟨m2, callee⟩, h2, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        unfold Func.enter at h2
        split at h2
        · cases (Prod.mk.inj (Res.ok.inj h2)).1
          exact (g_allocLocals _ _ _).trans (g_operands h1)
        · cases h2
      · split at h
        · obtain ⟨⟨m2, k2, v⟩, h2, h⟩ := bind_ok h
          cases (Prod.mk.inj (pure_ok h)).1
          exact (g_extern h2).trans (g_operands h1)
        · cases h
    · obtain ⟨⟨m1, fr1⟩, h1, h⟩ := bind_ok h
      cases (Prod.mk.inj (pure_ok h)).1
      exact g_exec h1
    · split at h
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · obtain ⟨⟨m1, n⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact g_int h1
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · obtain ⟨⟨m1, v⟩, h1, h⟩ := bind_ok h
        cases (Prod.mk.inj (pure_ok h)).1
        exact (show (m1.release fr).globals = m1.globals from rfl).trans (g_operand h1)
      · cases h
      · cases h
      · cases (Prod.mk.inj (pure_ok h)).1; rfl
      · split at h
        · cases (Prod.mk.inj (pure_ok h)).1; rfl
        · cases h

private theorem g_step (s : State) : (P.step o s).mem.globals = s.mem.globals := by
  obtain ⟨mem, made, stack, status⟩ := s
  unfold Program.step
  cases status with
  | running =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only
      split
      · rename_i h; exact g_instr h
      · rfl
      · rfl
  | ret v =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only
      split
      · rename_i h
        unfold Mem.resume at h
        split at h
        · split at h
          · exact g_write h
          · cases h
        · cases h; rfl
        · cases h
      · rfl
      · rfl
  | unwind e =>
    cases stack with
    | nil => rfl
    | cons fr more =>
      simp only [State.unwindInto]
      split <;> rfl
  | trap => rfl
  | ub => rfl

/-- A run keeps the memory's globals. -/
theorem globals_run_update : ∀ (n : Nat) (s : State), (P.run o n s).mem.globals = s.mem.globals
  | 0, _ => rfl
  | n + 1, s => (globals_run_update n (P.step o s)).trans (g_step s)

end Globals

/-- To end as `post` says, it suffices to end as it says of a memory with the globals of `s`'s. -/
private theorem Fin.glob {P : Program} {o : Oracle} {s : State} {post : Outcome → Mem → Prop}
    (h : Fin P o s fun r m' => m'.globals = s.mem.globals → post r m') : Fin P o s post := by
  obtain ⟨n, r, e, p⟩ := h
  exact ⟨n, r, e, p (globals_run_update n s)⟩

/-! ## Words and offsets -/

private theorem find_range8 (p : Nat → Bool) {r : Nat} (hr : r < 8) (hp : p r = true) (hb : ∀ r' < r, p r' = false) :
    (List.range 8).find? p = some r := by
  have e : List.range 8 = [0, 1, 2, 3, 4, 5, 6, 7] := rfl
  rw [e]
  have : r = 0 ∨ r = 1 ∨ r = 2 ∨ r = 3 ∨ r = 4 ∨ r = 5 ∨ r = 6 ∨ r = 7 := by omega
  rcases this with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp (disch := omega) [List.find?, hp, hb]

private theorem adm64 {n : Nat} (h : n < 2 ^ 64) : (u64 : MemTy).admits (.int (n : Int)) = true := by
  simp [MemTy.admits, IntTy.holds]; omega

private theorem wrapN {n : Nat} (h : n < 2 ^ 64) : (⟨64, false⟩ : IntTy).wrap (n : Int) = n :=
  TbcHeap.Lowered.VecInt.wrap64 h

private theorem bitsN {n : Nat} (h : n < 2 ^ 64) : (⟨64, false⟩ : IntTy).bitsOf (n : Int) = n := by
  simp only [IntTy.bitsOf]
  rw [Int.emod_eq_of_lt (by omega) (by omega)]
  simp

private theorem and64 {x y : Nat} (hx : x < 2 ^ 64) (hy : y < 2 ^ 64) :
    BitOp.eval .and ⟨64, false⟩ x y = ((x &&& y : Nat) : Int) := by
  simp only [BitOp.eval, bitsN hx, bitsN hy]
  exact wrapN (Nat.lt_of_le_of_lt Nat.and_le_left hx)

private theorem shr7 {x : Nat} (hx : x < 2 ^ 64) : ShiftOp.eval .shr ⟨64, false⟩ x 7 = .ok ((x / 128 : Nat) : Int) := by
  have e : (2 : Int) ^ (7 : Int).toNat = ((128 : Nat) : Int) := by decide
  simp only [ShiftOp.eval, bitsN hx, show (0 : Int) ≤ 7 ∧ (7 : Int) < ((⟨64, false⟩ : IntTy).bits : Int) from by decide,
    and_self, ite_true]
  rw [e, ← Int.natCast_ediv]
  exact congrArg Res.ok (wrapN (by omega))

/-- `x & mask` of a mask one less than a power of two. -/
private theorem and_mask {x M k : Nat} (hM : M + 1 = 2 ^ k) : x &&& M = x % (M + 1) := by
  have e : M = 2 ^ k - 1 := by omega
  rw [e, Nat.and_two_pow_sub_one_eq_mod, Nat.sub_add_cancel (Nat.two_pow_pos k)]

private theorem ctrl_rd {N : Nat} {m m' : Mem} {cb co : Nat} {s : TbcDs.MapM Int Int} (h : CtrlAt m cb co s)
    (R : Rd N m m') (lt : cb < N) : CtrlAt m' cb co s :=
  fun i hi => by rw [(R cb lt id).2.1]; exact h i hi

/-- The group at `o` of the word `matchEmptyOrRemoved` reports: its first free slot, or none. -/
private theorem groupFree_of_mask {s : TbcDs.MapM Int Int} {o : Nat} :
    (maskOf (fun r => (s.control (o + r)).isFree) ≠ 0 →
      s.groupFree o = some (firstW (maskOf fun r => (s.control (o + r)).isFree))) ∧
    (maskOf (fun r => (s.control (o + r)).isFree) = 0 → s.groupFree o = none) := by
  refine ⟨fun h => ?_, fun h => ?_⟩
  · have ex : ∃ r < 8, (s.control (o + r)).isFree = true := by
      apply Classical.byContradiction
      intro hn
      apply h
      rw [maskOf_eq_zero]
      intro r hr
      cases e : (s.control (o + r)).isFree
      · rfl
      · exact absurd ⟨r, hr, e⟩ hn
    obtain ⟨lt, hp, hb⟩ := firstW_maskOf _ ex
    exact find_range8 _ lt hp hb
  · have hz := (maskOf_eq_zero _).1 h
    simp only [TbcDs.MapM.groupFree]
    rw [List.find?_eq_none]
    intro r hr
    simp [hz r (List.mem_range.1 hr)]

/-! ## `firstFree` -/

private theorem ffind_subspan : program.find subspanFn.name = some subspanFn :=LocateProof.find_of_index 61 rfl (by decide +kernel)
private theorem ffind_load : program.find loadFn.name = some loadFn :=LocateProof.find_of_index 62 rfl (by decide +kernel)
private theorem ffind_matchFree : program.find matchEmptyOrRemovedFn.name = some matchEmptyOrRemovedFn :=LocateProof.find_of_index 76 rfl (by decide +kernel)
private theorem ffind_first : program.find firstFn.name = some firstFn :=LocateProof.find_of_index 65 rfl (by decide +kernel)
private theorem ffind_size3 : program.find sizeFn_3.name = some sizeFn_3 :=LocateProof.find_of_index 75 rfl (by decide +kernel)

/-- What a function of a word returns: its value, and it only loads. -/
private theorem ret_loads {w : Value} {m : Mem} {vs : List Value} :
    ∀ r m', RetPost w m vs r m' → r = .ret (some w) ∧ Loads m m'
  | .ret (some _), _, ⟨e, u⟩ => ⟨by rw [e], untouched_loads u⟩
  | .ret none, _, h => h.elim
  | .trap, _, h => h.elim
  | .unwind _, _, h => h.elim

/-- The loop of `firstFree` from the head of block 1, at the group at `o`, the stride `st`, with `fu`
groups of fuel the model's `firstFree` needs from there. -/
private theorem ff_loop {orc : Oracle} {m0 : Mem} {cb co c3 h : Nat} {s : TbcDs.MapM Int Int} {vs0 : List Value}
    (hM7 : 7 ≤ s.mask) (hM60 : s.mask < 2 ^ 60) (bits : ∀ i < s.mask + 8, ∀ b, s.control i = .full b → b < 128)
    (hcb : cb < m0.next) {K : Nat} (hK : s.mask + 1 = 2 ^ K) {i0 F0 : Nat}
    (hi0 : s.firstFree F0 (h / 128 % (s.mask + 1)) 0 = some i0) :
    ∀ fu (m : Mem) (kk : Nat) (L : List Nat) (o st : Nat),
      FS firstFreeFn [] (fun _ => False) m0 m L → Ob firstFreeFn m L 3 c3 → Sp m c3 (.ptr cb co 0) (s.mask + 8) →
      Has firstFreeFn m L 4 (.ptr c3 0 0) → Has firstFreeFn m L 5 (.int s.mask) → Has firstFreeFn m L 8 (.int o) →
      Has firstFreeFn m L 12 (.int st) → CtrlAt m cb co s → m.CanRead (.ptr cb co 0) → o ≤ s.mask →
      st + 8 * fu ≤ s.mask + 1 →
      s.firstFree fu o st = some i0 →
      Fin program orc (St m kk (F firstFreeFn L 1 0)) (FirstFreePost s h m0 vs0) := by
  intro fu
  induction fu with
  | zero => intro m kk L o st _ _ _ _ _ _ _ _ _ _ _ hf; cases hf
  | succ fu ih =>
  intro m kk L o st S ob3 sp3 h4 h5 h8 h12 ctrl cr ho hst hf
  have M8 : s.mask + 8 < 2 ^ 64 := by omega
  have c3lt := S.lt ob3.1
  -- `live 14`, `live 15`, `live 16`, `16 = &15`, `live 17`, `17 = offset`.
  obtain ⟨m1, st1, S1, -, sl14, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 1) (i := 0) (x := 14)
    (ty := u64) S rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, st2, S2, -, ob15, K2, lo2⟩ := s_live_obj (P := program) (o := orc) (k := kk) (b := 1) (i := 1) (x := 15)
    S1 rfl rfl
  refine Fin.step st2 ?_
  obtain ⟨m3, st3, S3, -, sl16, K3, lo3⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 1) (i := 2) (x := 16)
    (ty := .ptr) S2 rfl rfl
  refine Fin.step st3 ?_
  have ob15 := ob15.tr K3 (by decide)
  obtain ⟨m4, st4, S4, -, h16, K4, lo4⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 1) (i := 3) S3 rfl sl16 (rv_addr ob15.1) rfl
  refine Fin.step st4 ?_
  obtain ⟨m5, st5, S5, -, sl17, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 1) (i := 4) (x := 17)
    (ty := u64) S4 rfl rfl
  refine Fin.step st5 ?_
  have KA := (((K1.trans K2).trans K3).trans K4).trans K5
  obtain ⟨m6, st6, S6, -, h17, K6, lo6⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 1) (i := 5) S5 rfl sl17
    (rvalue_cast_eq (h8.tr KA (by decide)).int (wrapN (by omega))) (adm64 (by omega))
  refine Fin.step st6 ?_
  have KA := KA.trans K6
  have RA : Rd m0.next m m6 := (((((Rd.of_low lo1).trans (Rd.of_low lo2)).trans (Rd.of_low lo3)).trans
    (Rd.of_low lo4)).trans (Rd.of_low lo5)).trans (Rd.of_low lo6)
  -- `subspan(offset)` into 15.
  have ob15 := ob15.tr (K4.trans (K5.trans K6)) (by decide)
  have h16 := h16.tr (K5.trans K6) (by decide)
  have ob3' := ob3.tr KA (by decide)
  have sp3' := sp3.tr KA (by decide) ob3.1
  have ctrl6 := ctrl_rd ctrl RA hcb
  have rd0 := ctrl6 0 (by omega)
  have rdM := ctrl6 (s.mask + 7) (by omega)
  have al := (Mem.read_bounds rd0).1
  have fits : co + (s.mask + 8) ≤ (m6.blocks cb).size := by have := (Mem.read_bounds rdM).2; simp [MemTy.width] at this; omega
  have c15 := S6.ne ob3'.1 ob15.1 (by decide)
  obtain ⟨m7, kk7, R7, S7, post7, ob15, K7, Rd7, -⟩ := s_call_obj (P := program) (o := orc) (k := kk) (b := 1) (i := 6) S6 rfl
    (ops_cons h16.op (ops_cons (h4.tr KA (by decide)).op (ops_cons h17.op (ops_cons rfl ops_nil)))) ffind_subspan
    (subspan_correct (.ptr m1.next 0 0) (.ptr c3 0 0) cb co (s.mask + 8) o)
    ⟨S6.inv.fresh, rfl, by omega, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob15.2.2.1.root 0, fun _ _ _ e => by cases e; have := ob15.2.2.2; omega,
      ob3'.2.2.1.root.canRead 0, sp3'.1, sp3'.2, M8, al, fits, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact c15⟩
    ob15 (fun r m' hp => by
      cases r with
      | ret v => cases v with
        | none => exact ⟨rfl, hp.2.2.2⟩
        | some _ => exact hp.elim
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim)
  refine R7.fin ?_
  obtain ⟨-, r7p, r7n, -⟩ := post7
  have sp15 : Sp m7 m1.next (.ptr cb (co + o) 0) (s.mask + 8 - o) := ⟨r7p, by
    have e : ((s.mask + 8 - o : Nat) : Int) = ((s.mask + 8 : Nat) : Int) - (o : Int) := by omega
    rw [e]; exact r7n⟩
  have KA := KA.trans K7
  have RA := RA.trans Rd7
  -- `live 18`, `18 = load(group)`, `14 = matchEmptyOrRemoved(18)`.
  obtain ⟨m8, st8, S8, -, sl18, K8, lo8⟩ := s_live_val (P := program) (o := orc) (k := kk7) (b := 1) (i := 7) (x := 18)
    (ty := u64) S7 rfl rfl
  refine Fin.step st8 ?_
  have sp15 := sp15.tr K8 (by decide) ob15.1
  have ob15 := ob15.tr K8 (by decide)
  have h16 := h16.tr (K7.trans K8) (by decide)
  have RA := RA.trans (Rd.of_low lo8)
  have ctrl8 := ctrl_rd ctrl RA hcb
  have fits8 : co + (s.mask + 8) ≤ (m8.blocks cb).size := by
    have := (Mem.read_bounds (ctrl8 (s.mask + 7) (by omega))).2; simp [MemTy.width] at this; omega
  have al8 := (Mem.read_bounds (ctrl8 0 (by omega))).1
  let x : Nat → Int := fun r => ctrlByte (s.control (o + r))
  obtain ⟨m9, kk9, R9, S9, h18, K9, Rd9, -⟩ := s_callv (P := program) (o := orc) (k := kk7) (b := 1) (i := 8) (x := 18)
    (ty := u64) (U := .int (word8 x)) S8 rfl
    (ops_cons (op_at (off := 0) h16 rfl ob15.2.2.1 sp15.1) (ops_cons (op_at (off := 8) h16 rfl ob15.2.2.1 sp15.2) ops_nil))
    ffind_load (load_correct cb (co + o) (s.mask + 8 - o) x)
    ⟨S8.inv.fresh, rfl, by omega, al8, by omega, ((RA cb hcb id).2.2.2 _ _ cr).move (co + o), fun _ r hr => by
      have := ctrl8 (o + r) (by omega); rw [← Nat.add_assoc] at this; exact this⟩
    (fun r m' hp => by
      cases r with
      | ret v => cases v with
        | none => exact hp.elim
        | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim)
    sl18 (adm64 (word8_lt x))
  refine R9.fin ?_
  have KA := (KA.trans K8).trans K9
  have RA := RA.trans Rd9
  have sl14 := sl14.tr ((((((((K2.trans K3).trans K4).trans K5).trans K6).trans K7).trans K8).trans K9)) (by decide)
  obtain ⟨m10, kk10, R10, S10, h14, K10, Rd10, -⟩ := s_callv (P := program) (o := orc) (k := kk9) (b := 1) (i := 9)
    (x := 14) (ty := u64) (U := .int (matchFreeW (word8 x))) S9 rfl (ops_cons h18.op ops_nil) ffind_matchFree
    (matchFree_correct (word8 x)) ⟨S9.inv.fresh, rfl, word8_lt x⟩ ret_loads sl14 (adm64 (by
      have := matchFreeW_wordOf (fun r => s.control (o + r)) (fun r hr b hb => bits _ (by omega) b hb)
      unfold wordOf at this
      rw [this]; exact maskOf_lt _))
  refine R10.fin ?_
  have KA := KA.trans K10
  have RA := RA.trans Rd10
  -- `dead 15`, `19 = 0`, `20 = (14 != 19)`, and the branch.
  have ob15 := ob15.tr (K9.trans K10) (by decide)
  obtain ⟨st11, S11, K11, lo11⟩ := s_dead (P := program) (o := orc) (k := kk10) (b := 1) (i := 10) (x := 15) S10 rfl ob15.1
  refine Fin.step st11 ?_
  obtain ⟨m12, st12, S12, -, sl19, K12, lo12⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 1) (i := 11)
    (x := 19) (ty := u64) S11 rfl rfl
  refine Fin.step st12 ?_
  obtain ⟨m13, st13, S13, -, h19, K13, lo13⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 1) (i := 12) S12 rfl
    sl19 (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) rfl) rfl
  refine Fin.step st13 ?_
  obtain ⟨m14, st14, S14, -, sl20, K14, lo14⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 1) (i := 13)
    (x := 20) (ty := .int ⟨1, false⟩) S13 rfl rfl
  refine Fin.step st14 ?_
  have mlt : matchFreeW (word8 x) < 2 ^ 64 := by
    have := matchFreeW_wordOf (fun r => s.control (o + r)) (fun r hr b hb => bits _ (by omega) b hb)
    unfold wordOf at this
    rw [this]; exact maskOf_lt _
  obtain ⟨m15, st15, S15, -, h20, K15, lo15⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 1) (i := 14) S14 rfl
    sl20 (rvalue_binop' ((h14.tr ((K11.trans K12).trans (K13.trans K14)) (by decide)).int)
      ((h19.tr K14 (by decide)).int) (TbcHeap.Lowered.VecInt.ne_eval mlt (by decide)))
    (by split <;> rfl)
  refine Fin.step st15 ?_
  have KA := (((KA.trans K11).trans K12).trans (K13.trans K14)).trans K15
  have RA := ((((RA.trans (Rd.of_low lo11)).trans (Rd.of_low lo12)).trans (Rd.of_low lo13)).trans
    (Rd.of_low lo14)).trans (Rd.of_low lo15)
  refine Fin.step (s_branch (b := 1) (i := 15) rfl h20) ?_
  have hmask := matchFreeW_wordOf (fun r => s.control (o + r)) (fun r hr b hb => bits _ (by omega) b hb)
  unfold wordOf at hmask
  change matchFreeW (word8 x) = _ at hmask
  have h5 := h5.tr KA (by decide)
  have h8 := h8.tr KA (by decide)
  have h12 := h12.tr KA (by decide)
  by_cases hz : matchFreeW (word8 x) = 0
  · -- No free slot in the group: the next one, `offset = (offset + (stride += 8)) & mask`.
    simp only [hz, ite_true]
    have hg := groupFree_of_mask.2 (hmask ▸ hz)
    simp only [TbcDs.MapM.firstFree, hg] at hf
    obtain ⟨m16, st16, S16, -, h12', K16, lo16⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 3) (i := 0) S15
      rfl (h12.sl rfl) (rvalue_binop' h12.int (int_const 8) (TbcHeap.Lowered.VecInt.add_eval (b := 8) (by omega) (by omega)
        (by omega))) (adm64 (by omega))
    refine Fin.step st16 ?_
    obtain ⟨m17, st17, S17, -, sl28, K17, lo17⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 3) (i := 1)
      (x := 28) (ty := u64) S16 rfl rfl
    refine Fin.step st17 ?_
    obtain ⟨m18, st18, S18, -, h28, K18, lo18⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 3) (i := 2) S17 rfl
      sl28 (rvalue_cast_eq (h12'.tr K17 (by decide)).int (wrapN (by omega))) (adm64 (by omega))
    refine Fin.step st18 ?_
    obtain ⟨m19, st19, S19, -, sl29, K19, lo19⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 3) (i := 3)
      (x := 29) (ty := u64) S18 rfl rfl
    refine Fin.step st19 ?_
    have KB := ((K16.trans K17).trans K18).trans K19
    obtain ⟨m20, st20, S20, -, h29, K20, lo20⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 3) (i := 4) S19 rfl
      sl29 (rvalue_binop' (h8.tr KB (by decide)).int (h28.tr K19 (by decide)).int
        (TbcHeap.Lowered.VecInt.add_eval (a := o) (b := st + 8) (by omega) (by omega) (by omega))) (adm64 (by omega))
    refine Fin.step st20 ?_
    obtain ⟨m21, st21, S21, -, sl30, K21, lo21⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 3) (i := 5)
      (x := 30) (ty := u64) S20 rfl rfl
    refine Fin.step st21 ?_
    have KB := (KB.trans K20).trans K21
    obtain ⟨m22, st22, S22, -, h30, K22, lo22⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 3) (i := 6) S21 rfl
      sl30 (rvalue_cast_eq (h5.tr KB (by decide)).int (wrapN (by omega))) (adm64 (by omega))
    refine Fin.step st22 ?_
    obtain ⟨m23, st23, S23, -, sl31, K23, lo23⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 3) (i := 7)
      (x := 31) (ty := u64) S22 rfl rfl
    refine Fin.step st23 ?_
    obtain ⟨m24, st24, S24, -, h31, K24, lo24⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 3) (i := 8) S23 rfl
      sl31 (rvalue_bitop' (h29.tr ((K21.trans K22).trans K23) (by decide)).int (h30.tr K23 (by decide)).int)
      (by rw [and64 (by omega) (by omega)]; exact adm64 (Nat.lt_of_le_of_lt Nat.and_le_left (by omega)))
    refine Fin.step st24 ?_
    rw [and64 (by omega) (by omega), and_mask hK] at h31
    have KB := (((KB.trans K22).trans K23).trans K24)
    obtain ⟨m25, st25, S25, -, h8', K25, lo25⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 3) (i := 9) S24 rfl
      ((h8.tr KB (by decide)).sl rfl) h31.op (adm64 (by
        have := Nat.mod_lt (o + (st + 8)) (show 0 < s.mask + 1 by omega); omega))
    refine Fin.step st25 ?_
    refine Fin.step (s_goto (b := 3) (i := 10) rfl) ?_
    have KB := KB.trans K25
    have RB : Rd m0.next m m25 := ((((((((((RA.trans (Rd.of_low lo16)).trans (Rd.of_low lo17)).trans (Rd.of_low lo18)).trans
      (Rd.of_low lo19)).trans (Rd.of_low lo20)).trans (Rd.of_low lo21)).trans (Rd.of_low lo22)).trans
      (Rd.of_low lo23)).trans (Rd.of_low lo24)).trans (Rd.of_low lo25))
    have KC := KA.trans KB
    refine ih m25 kk10 _ ((o + (st + 8)) % (s.mask + 1)) (st + 8) S25 (ob3.tr KC (by decide))
      (sp3.tr KC (by decide) ob3.1) (h4.tr KC (by decide)) (h5.tr KB (by decide)) h8'
      (h12'.tr (((((((K17.trans K18).trans K19).trans K20).trans K21).trans K22).trans K23).trans (K24.trans K25))
        (by decide)) (ctrl_rd ctrl RB hcb) ((RB cb hcb id).2.2.2 _ _ cr) (by have := Nat.mod_lt (o + (st + 8)) (show 0 < s.mask + 1 by omega); omega)
      (by omega) ?_
    rw [← Nat.add_assoc]; exact hf
  · -- A free slot: `(offset + first(matches)) & mask`.
    simp only [hz, ite_false]
    have ex : ∃ r < 8, (s.control (o + r)).isFree = true := by
      apply Classical.byContradiction
      intro hn
      apply hz
      rw [hmask, maskOf_eq_zero]
      intro r hr
      cases e : (s.control (o + r)).isFree
      · rfl
      · exact absurd ⟨r, hr, e⟩ hn
    obtain ⟨r0lt, -, -⟩ := firstW_maskOf _ ex
    have hg := groupFree_of_mask.1 (hmask ▸ hz)
    simp only [TbcDs.MapM.firstFree, hg] at hf
    obtain ⟨m16, st16, S16, -, sl21, K16, lo16⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 2) (i := 0)
      (x := 21) (ty := u64) S15 rfl rfl
    refine Fin.step st16 ?_
    obtain ⟨m17, st17, S17, -, h21, K17, lo17⟩ := s_assign (P := program) (o := orc) (k := kk10) (b := 2) (i := 1) S16 rfl
      sl21 (h8.tr K16 (by decide)).op (adm64 (by omega))
    refine Fin.step st17 ?_
    obtain ⟨m18, st18, S18, -, sl22, K18, lo18⟩ := s_live_val (P := program) (o := orc) (k := kk10) (b := 2) (i := 2)
      (x := 22) (ty := u64) S17 rfl rfl
    refine Fin.step st18 ?_
    have h14 := h14.tr ((K11.trans K12).trans ((K13.trans K14).trans (K15.trans ((K16.trans K17).trans K18)))) (by decide)
    obtain ⟨m19, kk19, R19, S19, h22, K19, Rd19, -⟩ := s_callv (P := program) (o := orc) (k := kk10) (b := 2) (i := 3)
      (x := 22) (ty := u64) (U := .int (firstW (matchFreeW (word8 x)))) S18 rfl (ops_cons h14.op ops_nil) ffind_first
      (first_correct (matchFreeW (word8 x))) ⟨S18.inv.fresh, rfl, mlt⟩ ret_loads sl22 (adm64 (by rw [hmask]; omega))
    refine R19.fin ?_
    rw [hmask] at h22
    obtain ⟨m20, st20, S20, -, sl23, K20, lo20⟩ := s_live_val (P := program) (o := orc) (k := kk19) (b := 2) (i := 4)
      (x := 23) (ty := u64) S19 rfl rfl
    refine Fin.step st20 ?_
    obtain ⟨m21, st21, S21, -, h23, K21, lo21⟩ := s_assign (P := program) (o := orc) (k := kk19) (b := 2) (i := 5) S20 rfl
      sl23 (rvalue_cast_eq (h22.tr K20 (by decide)).int (wrapN (by omega))) (adm64 (by omega))
    refine Fin.step st21 ?_
    obtain ⟨m22, st22, S22, -, sl24, K22, lo22⟩ := s_live_val (P := program) (o := orc) (k := kk19) (b := 2) (i := 6)
      (x := 24) (ty := u64) S21 rfl rfl
    refine Fin.step st22 ?_
    obtain ⟨m23, st23, S23, -, h24, K23, lo23⟩ := s_assign (P := program) (o := orc) (k := kk19) (b := 2) (i := 7) S22 rfl
      sl24 (rvalue_binop' (h21.tr ((((K18.trans K19).trans K20).trans K21).trans K22) (by decide)).int
        (h23.tr K22 (by decide)).int (TbcHeap.Lowered.VecInt.add_eval (by omega) (by omega) (by omega)))
      (adm64 (by omega))
    refine Fin.step st23 ?_
    have KB := ((((((((K16.trans K17).trans K18).trans K19).trans K20).trans K21).trans K22).trans K23))
    obtain ⟨m24, st24, S24, -, sl25, K24, lo24⟩ := s_live_val (P := program) (o := orc) (k := kk19) (b := 2) (i := 8)
      (x := 25) (ty := u64) S23 rfl rfl
    refine Fin.step st24 ?_
    obtain ⟨m25, st25, S25, -, h25, K25, lo25⟩ := s_assign (P := program) (o := orc) (k := kk19) (b := 2) (i := 9) S24 rfl
      sl25 (rvalue_cast_eq (h5.tr (KB.trans K24) (by decide)).int (wrapN (by omega))) (adm64 (by omega))
    refine Fin.step st25 ?_
    obtain ⟨m26, st26, S26, -, sl26, K26, lo26⟩ := s_live_val (P := program) (o := orc) (k := kk19) (b := 2) (i := 10)
      (x := 26) (ty := u64) S25 rfl rfl
    refine Fin.step st26 ?_
    obtain ⟨m27, st27, S27, -, h26, K27, lo27⟩ := s_assign (P := program) (o := orc) (k := kk19) (b := 2) (i := 11) S26 rfl
      sl26 (rvalue_bitop' (h24.tr ((K24.trans K25).trans K26) (by decide)).int (h25.tr K26 (by decide)).int)
      (by rw [and64 (by omega) (by omega)]; exact adm64 (Nat.lt_of_le_of_lt Nat.and_le_left (by omega)))
    refine Fin.step st27 ?_
    rw [and64 (by omega) (by omega), and_mask hK] at h26
    have hr : (o + firstW (maskOf fun r => (s.control (o + r)).isFree)) % (s.mask + 1) < 2 ^ 64 := by
      have := Nat.mod_lt (o + firstW (maskOf fun r => (s.control (o + r)).isFree)) (show 0 < s.mask + 1 by omega); omega
    obtain ⟨m28, st28, S28, -, sl27, K28, lo28⟩ := s_live_val (P := program) (o := orc) (k := kk19) (b := 2) (i := 12)
      (x := 27) (ty := u64) S27 rfl rfl
    refine Fin.step st28 ?_
    obtain ⟨m29, st29, S29, -, h27, K29, lo29⟩ := s_assign (P := program) (o := orc) (k := kk19) (b := 2) (i := 13) S28 rfl
      sl27 (rvalue_cast_eq (h26.tr K28 (by decide)).int (wrapN hr)) (adm64 hr)
    refine Fin.step st29 ?_
    refine Fin.step (s_ret (b := 2) (i := 14) rfl h27) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S29.inv.release (fr := F firstFreeFn _ 2 14) rfl
    exact Fin.done (r := .ret (some _)) ⟨rfl, rfl⟩ ⟨Loads.of_all kF.all freshF nextF deadF, F0, i0,
      by rw [Option.some.inj hf], hi0⟩

theorem firstFree_correct (cb co : Nat) (s : TbcDs.MapM Int Int) (h : Nat) :
    Triple program firstFreeFn (FirstFreePre cb co s h) (FirstFreePost s h) := by
  intro orc m vs k ⟨fresh, hvs, hh, inv, hM7, hM60, ⟨e, he, hemp⟩, bits, ctrl, alive, cr, fits⟩
  subst hvs
  have M8 : s.mask + 8 < 2 ^ 64 := by omega
  have hcb : cb < m.next := Nat.lt_of_not_le fun le => by rw [fresh cb le] at alive; cases alive
  obtain ⟨K, hK⟩ : ∃ K, s.mask + 1 = 2 ^ (K + 3) := by
    obtain ⟨k', hk'⟩ := inv.1
    refine ⟨k' - 3, ?_⟩
    rw [hk']
    congr 1
    by_cases lt : k' < 3
    · have : 2 ^ k' ≤ 2 ^ 2 := Nat.pow_le_pow_right (by decide) (by omega)
      omega
    · omega
  have acc : firstFreeFn.accepts [.ptr cb co 0, .int ((s.mask : Int) + 8), .int (h : Int)] = true := by
    simp [Func.accepts, firstFreeFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call k acc]
  show Fin program orc (St _ k (F firstFreeFn _ 0 0)) _
  have S0 : FS firstFreeFn [] (fun _ => False) m _ _ := fs_enter (vs := [.ptr cb co 0, .int ((s.mask : Int) + 8),
    .int (h : Int)]) fresh
  have h0 := has_param (f := firstFreeFn) (m := m) (i := 0) (vs := [.ptr cb co 0, .int ((s.mask : Int) + 8),
    .int (h : Int)]) (ty := .ptr) rfl rfl rfl
  have e8 : ((s.mask : Int) + 8) = ((s.mask + 8 : Nat) : Int) := by omega
  have h1 := has_param (f := firstFreeFn) (m := m) (i := 1) (vs := [.ptr cb co 0, .int ((s.mask : Int) + 8),
    .int (h : Int)]) (ty := u64) rfl rfl (by rw [e8]; exact adm64 M8)
  rw [e8] at h1
  have h2 := has_param (f := firstFreeFn) (m := m) (i := 2) (vs := [.ptr cb co 0, .int ((s.mask : Int) + 8),
    .int (h : Int)]) (ty := u64) rfl rfl (adm64 hh)
  -- The span `control` in local 3, through 4.
  obtain ⟨m1, st1, S1, -, ob3, K1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := k) (b := 0) (i := 0) (x := 3)
    S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, st2, S2, -, sl4, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := k) (b := 0) (i := 1) (x := 4)
    (ty := .ptr) S1 rfl rfl
  refine Fin.step st2 ?_
  have ob3 := ob3.tr K2 (by decide)
  obtain ⟨m3, st3, S3, -, h4, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := k) (b := 0) (i := 2) S2 rfl sl4
    (rv_addr ob3.1) rfl
  refine Fin.step st3 ?_
  have ob3 := ob3.tr K3 (by decide)
  have KA := (K1.trans K2).trans K3
  obtain ⟨m4, st4, S4, -, ob3, rd4, -, K4, lo4⟩ := s_store_obj (P := program) (o := orc) (k := k) (b := 0) (i := 3) (off := 0)
    (ty := .ptr) S3 rfl h4 rfl ob3 (by decide) (h0.tr KA (by decide)).op rfl
  refine Fin.step st4 ?_
  obtain ⟨m5, st5, S5, -, ob3, rd5, keep5, K5, lo5⟩ := s_store_obj (P := program) (o := orc) (k := k) (b := 0) (i := 4)
    (off := 8) (ty := u64) S4 rfl (h4.tr K4 (by decide)) rfl ob3 (by decide) (h1.tr (KA.trans K4) (by decide)).op
    (adm64 M8)
  refine Fin.step st5 ?_
  have sp3 : Sp m5 _ (.ptr cb co 0) (s.mask + 8) := ⟨(keep5 0 .ptr (Or.inl (by decide))).trans rd4, rd5⟩
  have KA := (KA.trans K4).trans K5
  have RA : Rd m.next _ m5 := ((((Rd.of_low lo1).trans (Rd.of_low lo2)).trans (Rd.of_low lo3)).trans (Rd.of_low lo4)).trans
    (Rd.of_low lo5)
  have h4 := h4.tr (K4.trans K5) (by decide)
  -- `mask = control.size() - 8`.
  obtain ⟨m6, st6, S6, -, sl5, K6, lo6⟩ := s_live_val (P := program) (o := orc) (k := k) (b := 0) (i := 5) (x := 5)
    (ty := u64) S5 rfl rfl
  refine Fin.step st6 ?_
  obtain ⟨m7, st7, S7, -, sl6, K7, lo7⟩ := s_live_val (P := program) (o := orc) (k := k) (b := 0) (i := 6) (x := 6)
    (ty := u64) S6 rfl rfl
  refine Fin.step st7 ?_
  have sp3' := sp3.tr (K6.trans K7) (by decide) ob3.1
  have ob3' := ob3.tr (K6.trans K7) (by decide)
  obtain ⟨m8, k8, R8, S8, h6, K8, Rd8, -⟩ := s_callv (P := program) (o := orc) (k := k) (b := 0) (i := 7) (x := 6)
    (ty := u64) (U := .int ((s.mask + 8 : Nat) : Int)) S7 rfl (ops_cons (h4.tr (K6.trans K7) (by decide)).op ops_nil)
    ffind_size3 (TbcHeap.Lowered.MapInt.spanSizeConstByte_correct _ (s.mask + 8))
    ⟨S7.inv.fresh, rfl, ob3'.2.2.1.root.canRead 0, sp3'.2⟩
    (fun r m' hp => by
      cases r with
      | ret v => cases v with
        | none => exact hp.elim
        | some w => obtain ⟨rfl, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    sl6 (adm64 M8)
  refine R8.fin ?_
  obtain ⟨m9, st9, S9, -, sl7, K9, lo9⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 8) (x := 7)
    (ty := u64) S8 rfl rfl
  refine Fin.step st9 ?_
  obtain ⟨m10, st10, S10, -, h7, K10, lo10⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 9) S9 rfl sl7
    (rvalue_binop' (h6.tr K9 (by decide)).int (int_const 8) (TbcHeap.Lowered.VecInt.sub_eval (b := 8) M8 (by omega)))
    (adm64 (by omega))
  refine Fin.step st10 ?_
  obtain ⟨m11, st11, S11, -, h5, K11, lo11⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 10) S10 rfl
    (sl5.tr (((K7.trans K8).trans K9).trans K10) (by decide)) h7.op (adm64 (by omega))
  refine Fin.step st11 ?_
  simp only [Nat.add_sub_cancel] at h5
  -- `offset = (hash >> 7) & mask`.
  have KB := (((((K6.trans K7).trans K8).trans K9).trans K10).trans K11)
  obtain ⟨m12, st12, S12, -, sl8, K12, lo12⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 11) (x := 8)
    (ty := u64) S11 rfl rfl
  refine Fin.step st12 ?_
  obtain ⟨m13, st13, S13, -, sl9, K13, lo13⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 12) (x := 9)
    (ty := u64) S12 rfl rfl
  refine Fin.step st13 ?_
  obtain ⟨m14, st14, S14, -, h9, K14, lo14⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 13) S13 rfl sl9
    (rv_shift (h2.tr (((KA.trans KB).trans K12).trans K13) (by decide)).int (int_const 7) (shr7 hh)) (adm64 (by omega))
  refine Fin.step st14 ?_
  obtain ⟨m15, st15, S15, -, sl10, K15, lo15⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 14)
    (x := 10) (ty := u64) S14 rfl rfl
  refine Fin.step st15 ?_
  obtain ⟨m16, st16, S16, -, h10, K16, lo16⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 15) S15 rfl
    sl10 (rvalue_cast_eq (h5.tr (((K12.trans K13).trans K14).trans K15) (by decide)).int (wrapN (by omega)))
    (adm64 (by omega))
  refine Fin.step st16 ?_
  obtain ⟨m17, st17, S17, -, sl11, K17, lo17⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 16)
    (x := 11) (ty := u64) S16 rfl rfl
  refine Fin.step st17 ?_
  obtain ⟨m18, st18, S18, -, h11, K18, lo18⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 17) S17 rfl
    sl11 (rvalue_bitop' (h9.tr ((K15.trans K16).trans K17) (by decide)).int (h10.tr K17 (by decide)).int)
    (by rw [and64 (by omega) (by omega)]; exact adm64 (Nat.lt_of_le_of_lt Nat.and_le_left (by omega)))
  refine Fin.step st18 ?_
  rw [and64 (by omega) (by omega), and_mask (k := K + 3) hK] at h11
  have hp0 : h / 128 % (s.mask + 1) ≤ s.mask := by
    have := Nat.mod_lt (h / 128) (show 0 < s.mask + 1 by omega); omega
  obtain ⟨m19, st19, S19, -, h8, K19, lo19⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 18) S18 rfl
    (sl8.tr ((((((K13.trans K14).trans K15).trans K16).trans K17).trans K18)) (by decide)) h11.op (adm64 (by omega))
  refine Fin.step st19 ?_
  -- `stride = 0`.
  obtain ⟨m20, st20, S20, -, sl12, K20, lo20⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 19)
    (x := 12) (ty := u64) S19 rfl rfl
  refine Fin.step st20 ?_
  obtain ⟨m21, st21, S21, -, sl13, K21, lo21⟩ := s_live_val (P := program) (o := orc) (k := k8) (b := 0) (i := 20)
    (x := 13) (ty := u64) S20 rfl rfl
  refine Fin.step st21 ?_
  obtain ⟨m22, st22, S22, -, h13, K22, lo22⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 21) S21 rfl
    sl13 (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) rfl) rfl
  refine Fin.step st22 ?_
  obtain ⟨m23, st23, S23, -, h12, K23, lo23⟩ := s_assign (P := program) (o := orc) (k := k8) (b := 0) (i := 22) S22 rfl
    (sl12.tr (K21.trans K22) (by decide)) h13.op rfl
  refine Fin.step st23 ?_
  refine Fin.step (s_goto (b := 0) (i := 23) rfl) ?_
  obtain ⟨i0, hi0⟩ := TbcDs.MapM.firstFree_some inv hK he hemp hp0
  have KC := ((((((((((K12.trans K13).trans K14).trans K15).trans K16).trans K17).trans K18).trans K19).trans K20).trans
    K21).trans K22).trans K23
  have RB : Rd m.next m m23 := ((((((((((((((((((((Rd.of_low fun c lt => enter_low lt).trans RA).trans (Rd.of_low lo6)).trans
    (Rd.of_low lo7)).trans Rd8).trans (Rd.of_low lo9)).trans (Rd.of_low lo10)).trans (Rd.of_low lo11)).trans
    (Rd.of_low lo12)).trans (Rd.of_low lo13)).trans (Rd.of_low lo14)).trans (Rd.of_low lo15)).trans (Rd.of_low lo16)).trans
    (Rd.of_low lo17)).trans (Rd.of_low lo18)).trans (Rd.of_low lo19)).trans (Rd.of_low lo20)).trans (Rd.of_low lo21)).trans
    (Rd.of_low lo22)).trans (Rd.of_low lo23))
  exact ff_loop hM7 hM60 bits hcb (K := K + 3) hK hi0 (2 ^ K) m23 k8 _ _ 0 S23 (ob3'.tr (K8.trans (K9.trans (K10.trans
    (K11.trans KC)))) (by decide)) (sp3'.tr (K8.trans (K9.trans (K10.trans (K11.trans KC)))) (by decide) ob3'.1)
    (h4.tr (KB.trans KC) (by decide)) (h5.tr KC (by decide)) (h8.tr ((K20.trans K21).trans (K22.trans K23)) (by decide))
    h12 (ctrl_rd ctrl RB hcb) ((RB cb hcb id).2.2.2 _ _ cr) hp0 (by rw [Nat.pow_add] at hK; omega) hi0

/-! ## The `Map` across a frame's steps -/

/-- An integer that reads is a value of its type. -/
private theorem read_holds {m : Mem} {p : Value} {ty : IntTy} {n : Int} (h : m.read p (.int ty) = some (.int n)) :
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

private theorem read_u64 {m : Mem} {p : Value} {n : Nat} (h : m.read p u64 = some (.int (n : Int))) : n < 2 ^ 64 := by
  have := read_holds h
  simp [IntTy.holds] at this
  omega

private theorem hashOf_lt (k : Int) : hashOf k < 2 ^ 64 := by unfold hashOf; omega

private theorem ctrlByte_range {c : Ctrl} (h : ∀ b, c = .full b → b < 128) : -128 ≤ ctrlByte c ∧ ctrlByte c < 128 := by
  cases c with
  | full b => have := h b rfl; simp [ctrlByte]; omega
  | _ => simp [ctrlByte]

private theorem ctrlByte_empty (c : Ctrl) : ctrlByte c = -128 ↔ c = .empty := by
  cases c <;> simp [ctrlByte] <;> omega

private theorem wrap32 {x : Int} (h1 : -2 ^ 31 ≤ x) (h2 : x < 2 ^ 31) : (⟨32, true⟩ : IntTy).wrap x = x := by
  simp only [IntTy.wrap, ite_true]
  exact Int.bmod_eq_of_le (by omega) (by omega)

private theorem wrap8 {x : Int} (h1 : -2 ^ 7 ≤ x) (h2 : x < 2 ^ 7) : (⟨8, true⟩ : IntTy).wrap x = x := by
  simp only [IntTy.wrap, ite_true]
  exact Int.bmod_eq_of_le (by omega) (by omega)

private theorem eq32 {a b : Int} (h1 : -2 ^ 31 ≤ a) (h2 : a < 2 ^ 31) (h3 : -2 ^ 31 ≤ b) (h4 : b < 2 ^ 31) :
    TbcCore.BinOp.eval .eq ⟨32, true⟩ a b = .ok (if a = b then 1 else 0) := by
  simp only [TbcCore.BinOp.eval, wrap32 h1 h2, wrap32 h3 h4]

private theorem CtrlAt.same {m m' : Mem} {b o : Nat} {s : TbcDs.MapM Int Int} (h : CtrlAt m b o s) (sm : Same m m' b) :
    CtrlAt m' b o s := fun i hi => by rw [sm.2.1]; exact h i hi

private theorem EntriesAt.same {m m' : Mem} {b o : Nat} {s : TbcDs.MapM Int Int} (h : EntriesAt m b o s)
    (sm : Same m m' b) : EntriesAt m' b o s := fun i hi k v e => by rw [sm.2.1, sm.2.1]; exact h i hi k v e

private theorem StorageAt.same {m m' : Mem} {hb : Nat} {s : TbcDs.MapM Int Int} (h : StorageAt m hb s) (sm : Same m m' hb) :
    StorageAt m' hb s :=
  ⟨(sm.1 h.own).1, by rw [sm.2.2.1]; exact h.heap, by rw [(sm.1 h.own).2]; exact h.size, h.ctrl.same sm, h.entries.same sm⟩

private theorem GlobalAt.same {m m' : Mem} {g : Nat} {gl : Global} (h : GlobalAt gl m g) (sm : Same m m' g)
    (e : m'.globals = m.globals) : GlobalAt gl m' g :=
  ⟨by rw [e]; exact h.1, (sm.1 h.2.1).1, by rw [(sm.1 h.2.1).2]; exact h.2.2.1, fun c hc => by rw [sm.2.1]; exact h.2.2.2 c hc⟩

/-- The `Map` in a memory where its block, the global's and its storage are the `Same`. -/
private theorem MapAt.same {m m' : Mem} {pb off g : Nat} {st : MapState} (h : MapAt m pb off g st)
    (sp : Same m m' pb) (sg : Same m m' g) (sh : ∀ hb, Storage m pb off hb → Same m m' hb)
    (e : m'.globals = m.globals) : MapAt m' pb off g st := by
  refine ⟨(sp.1 h.own).1, by rw [(sp.1 h.own).2]; exact h.fits, h.apart, h.global.same sg e,
    by rw [sp.2.1]; exact h.memory, h.memoryPtr, by rw [sp.2.1]; exact h.mask, by rw [sp.2.1]; exact h.size,
    by rw [sp.2.1]; exact h.growth, h.inv, h.probe, h.unique, h.bits, h.keys, h.count, ?_⟩
  rcases h.storage with ⟨h0, hg0, r8, r16, ct, en⟩ | ⟨h7, hr, hp, hb, n1, n2, r8, r16, sto⟩
  · exact Or.inl ⟨h0, hg0, by rw [sp.2.1]; exact r8, by rw [sp.2.1]; exact r16, ct.same sg, en⟩
  · have shb := sh hb ⟨⟨_, h.mask, by omega⟩, r8⟩
    exact Or.inr ⟨h7, hr, hp, hb, n1, n2, by rw [sp.2.1]; exact r8, by rw [sp.2.1]; exact r16, sto.same shb⟩

/-- What the model's `firstFree` returns from a masked offset is a free slot. -/
private theorem firstFree_lt {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) {p0 fuel n : Nat}
    (hp : p0 ≤ s.mask) (h : s.firstFree fuel p0 0 = some n) : n < s.mask ∧ (s.control n).isFree = true := by
  have h0 : s.probeAt p0 0 = p0 := by
    simp only [TbcDs.MapM.probeAt, TbcDs.tri, Nat.mul_zero, Nat.add_zero]; exact Nat.mod_eq_of_lt (by omega)
  have := TbcDs.MapM.firstFree_spec inv h7 p0 fuel 0 n (by rw [h0]; exact h)
  exact ⟨this.1, this.2.1⟩

/-- The `Map` after `add` wrote slot `slot`, the first free one of the key's probe: its fields, control
bytes and entries as `TbcDs.MapM.set` says, the rest as it was. -/
private theorem add_mapAt {m mF : Mem} {pb off g hb slot fuel : Nat} {st : MapState} {k v : Int}
    (hm : MapAt m pb off g st) (h7 : 7 ≤ st.map.mask) (hroom : st.growth + 1 ≤ st.map.emptyCount) (hg0 : 0 < st.growth)
    (hpd : 9 * (st.map.mask + 1) ≤ ptrdiffMax) (hbpb : hb ≠ pb) (hbg : hb ≠ g)
    (rctl : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0))
    (rent : m.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0)) (sto : StorageAt m hb st.map)
    (hk : IntOk k) (hv : IntOk v) (absent : ∀ w, ¬ st.map.Holds k w)
    (hff : st.map.firstFree fuel (start st.map.mask k) 0 = some slot)
    (opb : mF.Own pb) (spb : (mF.blocks pb).size = (m.blocks pb).size)
    (r0 : mF.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr)
    (r8 : mF.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr)
    (r16 : mF.read (.ptr pb (off + 16) 0) .ptr = m.read (.ptr pb (off + 16) 0) .ptr)
    (r24 : mF.read (.ptr pb (off + 24) 0) u64 = m.read (.ptr pb (off + 24) 0) u64)
    (r32 : mF.read (.ptr pb (off + 32) 0) u64 = some (.int ((st.size + 1 : Nat) : Int)))
    (r40 : mF.read (.ptr pb (off + 40) 0) u64 =
      some (.int ((st.growth - (if st.map.control slot = .empty then 1 else 0) : Nat) : Int)))
    (sg : Same m mF g) (gl : mF.globals = m.globals)
    (ohb : mF.Own hb) (khb : (mF.blocks hb).kind = .heap) (shb : (mF.blocks hb).size = 9 * (st.map.mask + 1))
    (ctl : ∀ i < st.map.mask + 8, mF.read (.ptr hb (0 + i) 0) i8 =
      if i = slot ∨ (slot < 7 ∧ i = st.map.mask + 1 + slot) then some (.int (tag k : Int))
      else m.read (.ptr hb (0 + i) 0) i8)
    (ent : ∀ i < st.map.mask, i ≠ slot →
      mF.read (.ptr hb (st.map.mask + 9 + 8 * i) 0) i32 = m.read (.ptr hb (st.map.mask + 9 + 8 * i) 0) i32 ∧
      mF.read (.ptr hb (st.map.mask + 9 + 8 * i + 4) 0) i32 = m.read (.ptr hb (st.map.mask + 9 + 8 * i + 4) 0) i32)
    (es : mF.read (.ptr hb (st.map.mask + 9 + 8 * slot) 0) i32 = some (.int k) ∧
      mF.read (.ptr hb (st.map.mask + 9 + 8 * slot + 4) 0) i32 = some (.int v)) :
    ∃ st', MapAt mF pb off g st' ∧ st'.memory = st.memory ∧ st'.size = st.size + 1 ∧
      st'.growth = st.growth - (if st.map.control slot = .empty then 1 else 0) ∧
      ∀ k' w, st'.map.Holds k' w ↔ (k' = k ∧ w = v) ∨ st.map.Holds k' w := by
  have hs : start st.map.mask k ≤ st.map.mask := by
    unfold start; have := Nat.mod_lt (hashOf k / 128) (show 0 < st.map.mask + 1 by omega); omega
  have hadd : st.map.add (start st.map.mask) tag k v fuel = some (st.map.set slot (.full (tag k)) (some (k, v))) := by
    simp [TbcDs.MapM.add, hff]
  obtain ⟨slt, sfree⟩ := firstFree_lt hm.inv h7 hs hff
  obtain ⟨inv', probe', -⟩ := TbcDs.MapM.add_inv hm.inv h7 hm.probe hs hadd
  obtain ⟨hold', uniq'⟩ := TbcDs.MapM.add_holds hm.inv h7 hs hadd absent hm.unique
  have fc := TbcDs.MapM.set_fullCount slt (.full (tag k)) (some (k, v))
  have ec := TbcDs.MapM.set_emptyCount slt (.full (tag k)) (some (k, v))
  have nf := TbcDs.MapM.isFree_not_full sfree
  have tk : tag k < 128 := Nat.mod_lt _ (by decide)
  have hcount := hm.count
  refine ⟨MapState.mk (st.map.set slot (.full (tag k)) (some (k, v))) (st.size + 1)
    (st.growth - (if st.map.control slot = .empty then 1 else 0)) st.memory,
    ⟨opb, by rw [spb]; exact hm.fits, hm.apart, hm.global.same sg gl, by rw [r0]; exact hm.memory, hm.memoryPtr,
      by rw [r24]; exact hm.mask, r32, r40, inv', probe', uniq', ?_, ?_, ?_, ?_⟩, rfl, rfl, rfl, hold'⟩
  · intro i hi b hb'
    simp only [TbcDs.MapM.set] at hb'
    split at hb'
    · cases hb'; exact tk
    · exact hm.bits i hi b hb'
  · intro i hi k' v' he
    simp only [TbcDs.MapM.set] at he
    split at he
    · cases he; exact ⟨hk, hv⟩
    · exact hm.keys i hi k' v' he
  · show st.size + 1 = (st.map.set slot (.full (tag k)) (some (k, v))).fullCount
    rw [nf] at fc; simp [Ctrl.isFull] at fc; omega
  · refine Or.inr ⟨h7, ?_, hpd, hb, hbpb, hbg, by rw [r8]; exact rctl, by rw [r16]; exact rent,
      ⟨ohb, khb, shb, fun i hi => ?_, fun i hi k' v' he => ?_⟩⟩
    · show st.growth - (if st.map.control slot = .empty then 1 else 0) + 1 ≤
        (st.map.set slot (.full (tag k)) (some (k, v))).emptyCount
      have e2 : (Ctrl.full (tag k) == Ctrl.empty) = false := rfl
      rw [e2] at ec
      by_cases e : st.map.control slot = .empty
      · have e1 : (st.map.control slot == Ctrl.empty) = true := by rw [e]; rfl
        rw [e1] at ec; rw [if_pos e]; simp only [↓reduceIte, Bool.false_eq_true] at ec; omega
      · have e1 : (st.map.control slot == Ctrl.empty) = false := by simp [e]
        rw [e1] at ec; rw [if_neg e]; simp only [↓reduceIte, Bool.false_eq_true] at ec; omega
    · show mF.read (.ptr hb (0 + i) 0) i8 = some (.int (ctrlByte ((st.map.set slot (.full (tag k)) (some (k, v))).control i)))
      rw [ctl i hi]
      simp only [TbcDs.MapM.set]
      split
      · rfl
      · exact sto.ctrl i hi
    · simp only [TbcDs.MapM.set] at he
      split at he
      · rename_i e; subst e; cases he; exact es
      · rename_i e
        show mF.read (.ptr hb (st.map.mask + 9 + 8 * i) 0) i32 = _ ∧ mF.read (.ptr hb (st.map.mask + 9 + 8 * i + 4) 0) i32 = _
        rw [(ent i hi e).1, (ent i hi e).2]; exact sto.entries i hi k' v' he

private theorem ffind_controlView : program.find controlViewFn.name = some controlViewFn :=LocateProof.find_of_index 22 rfl (by decide +kernel)
private theorem ffind_controlMut : program.find controlMutFn.name = some controlMutFn :=LocateProof.find_of_index 23 rfl (by decide +kernel)
private theorem ffind_entriesMut : program.find entriesMutFn.name = some entriesMutFn :=LocateProof.find_of_index 25 rfl (by decide +kernel)
private theorem ffind_firstFree : program.find firstFreeFn.name = some firstFreeFn :=LocateProof.find_of_index 37 rfl (by decide +kernel)
private theorem ffind_indexByte : program.find operator__Fn.name = some operator__Fn :=LocateProof.find_of_index 49 rfl (by decide +kernel)
private theorem ffind_indexEntry : program.find operator__Fn_2.name = some operator__Fn_2 :=LocateProof.find_of_index 50 rfl (by decide +kernel)
private theorem ffind_tagOf : program.find tagOfFn.name = some tagOfFn :=LocateProof.find_of_index 27 rfl (by decide +kernel)
private theorem ffind_setControl : program.find setControlFn.name = some setControlFn :=LocateProof.find_of_index 34 rfl (by decide +kernel)
private theorem ffind_construct : program.find construct_atFn.name = some construct_atFn :=LocateProof.find_of_index 77 rfl (by decide +kernel)

/-- What a view of the storage leaves: the span, written into the object. -/
private theorem view_post {count : Nat → Nat} {r p : Value} {M : Nat} {m : Mem} {vs : List Value} :
    ∀ o m', FieldViewPost count r p M m vs o m' → o = .ret none ∧ Writes m m' r 16
  | .ret none, _, h => ⟨rfl, h.2.2⟩
  | .ret (some _), _, h => h.elim
  | .trap, _, h => h.elim
  | .unwind _, _, h => h.elim

private theorem countBelow_le (p : Nat → Bool) : ∀ n, TbcDs.MapM.countBelow p n ≤ n
  | 0 => Nat.le_refl _
  | n + 1 => by simp only [TbcDs.MapM.countBelow]; have := countBelow_le p n; split <;> omega

private theorem u64_w : (u64 : MemTy).width = 8 := rfl
private theorem ptr_w : MemTy.ptr.width = 8 := rfl
private theorem i32_w : i32.width = 4 := rfl
private theorem i8_w : i8.width = 1 := rfl

private theorem Reach.glob {P : Program} {o : Oracle} {s s' : State} (h : Reach P o s s') :
    s'.mem.globals = s.mem.globals := by
  obtain ⟨n, e⟩ := h; rw [← e]; exact globals_run_update n s

private theorem step_glob {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') :
    s'.mem.globals = s.mem.globals := by
  rw [← h]; exact globals_run_update 1 s

/-- The storage a `Map` holds is a block below `m.next`. -/
private theorem MapAt.storage_lt {m : Mem} {pb off g hb : Nat} {st : MapState} (h : MapAt m pb off g st) (fresh : m.Fresh)
    (hs : Storage m pb off hb) : hb < m.next := by
  obtain ⟨⟨M, hM, pos⟩, r8⟩ := hs
  rcases h.storage with ⟨h0, -, -, -, -, -⟩ | ⟨-, -, -, hb', -, -, r8', -, sto⟩
  · rw [h.mask] at hM; cases hM; omega
  · rw [r8'] at r8; cases r8; exact own_lt sto.own fresh

/-- The `Map` across what keeps every block below `m.next` but those of `X`, none of its own. -/
private theorem MapAt.lw {m m' : Mem} {pb off g : Nat} {st : MapState} {X : Nat → Prop} (h : MapAt m pb off g st)
    (fresh : m.Fresh) (L : Lw m.next X m m') (xp : ¬X pb) (xg : ¬X g) (xh : ∀ hb, Storage m pb off hb → ¬X hb)
    (e : m'.globals = m.globals) : MapAt m' pb off g st :=
  h.same (L pb (own_lt h.own fresh) xp) (L g (own_lt h.global.2.1 fresh) xg)
    (fun hb hs => L hb (h.storage_lt fresh hs) (xh hb hs)) e

private theorem Storage.same {m m' : Mem} {pb off hb : Nat} (hs : Storage m' pb off hb) (sp : Same m m' pb) :
    Storage m pb off hb := by
  obtain ⟨⟨M, rM, pM⟩, r8⟩ := hs
  exact ⟨⟨M, by rw [← sp.2.1]; exact rM, pM⟩, by rw [← sp.2.1]; exact r8⟩

/-- What `add` leaves from block 2 on, in a frame entered from `M` with the blocks `X` alive beside its
locals: the `Map` holding the key with the value besides what it held, one more entry, in its storage
`hb`; below the frame only the `Map`'s 48 bytes and the blocks `own` changed; from the frame's start on
only the blocks of `X` alive. -/
private def AddTail (M : Mem) (X : List Nat) (pb off g hb : Nat) (own : Nat → Prop) (st : MapState) (k v : Int)
    (r : Outcome) (mF : Mem) : Prop :=
  r = .ret none ∧ (∃ st', MapAt mF pb off g st' ∧ st'.memory = st.memory ∧ st'.size = st.size + 1 ∧
      ∀ k' w, st'.map.Holds k' w ↔ (k' = k ∧ w = v) ∨ st.map.Holds k' w) ∧
    KeepsOut M.next M mF [(.ptr pb off 0, 48)] own ∧ mF.Fresh ∧
    (∀ c, M.next ≤ c → c ∉ X → (mF.blocks c).alive = false) ∧ M.next ≤ mF.next ∧
    ∀ hb', Storage mF pb off hb' ↔ hb' = hb

private theorem Fin.mono {P : Program} {o : Oracle} {s : State} {post post' : Outcome → Mem → Prop}
    (f : Fin P o s post) (h : ∀ r m, post r m → post' r m) : Fin P o s post' :=
  let ⟨n, r, e, p⟩ := f; ⟨n, r, e, h _ _ p⟩

/-- `dead x`, its memory named. -/
private theorem sx_dead' {P : Program} {o : Oracle} {k : Nat} {rs : List (Value × Nat)} {own : Nat → Prop}
    {m0 m : Mem} {L X : List Nat} {fn : Func} {b i x : Nat} (S : FSX X fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.dead x)) {b0 : Nat} (h0 : L[x]? = some b0) :
    ∃ m', P.step o (St m k (F fn L b i)) = St m' k (F fn L b (i + 1)) ∧ FSX X fn rs own m0 m' L ∧
      Keep m m' L L [x] ∧ Lv m0.next X (fun _ => False) m m' ∧ ∀ c, c ≠ b0 → m'.blocks c = m.blocks c :=
  let ⟨a, b', c, d, e⟩ := sx_dead (P := P) (o := o) (k := k) S hs h0
  ⟨_, a, b', c, d, e⟩

set_option maxHeartbeats 4000000 in
/-- Block 4 of `add`, the slot found and `growth_left_` decremented when it was empty: the control byte,
the entry, `++size_`. -/
private theorem add_b4 {orc : Oracle} {M mB m' : Mem} {kk : Nat} {L X : List Nat} {own : Nat → Prop}
    {pb off g hb slot fuel gr : Nat} {st : MapState} {kb ko kt vb vo vt : Nat} {k v : Int} {G : String → Option Nat}
    (S : FSX X addFn [(.ptr pb off 0, 48)] own M m' L)
    (h0 : Has addFn m' L 0 (.ptr pb off 0)) (h1 : Has addFn m' L 1 (.int (hashOf k : Int)))
    (h2 : Has addFn m' L 2 (.ptr kb ko kt)) (h3 : Has addFn m' L 3 (.ptr vb vo vt)) (h6 : Has addFn m' L 6 (.int slot))
    (hm : MapAt mB pb off g st) (hgr0 : 0 < st.growth) (h7 : 7 ≤ st.map.mask)
    (hroom : st.growth + 1 ≤ st.map.emptyCount) (hpd : 9 * (st.map.mask + 1) ≤ ptrdiffMax) (hbpb : hb ≠ pb)
    (hbg : hb ≠ g) (rctl : mB.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0))
    (rent : mB.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0)) (sto : StorageAt mB hb st.map)
    (hk : IntOk k) (hv : IntOk v) (absent : ∀ w, ¬ st.map.Holds k w)
    (hff : st.map.firstFree fuel (start st.map.mask k) 0 = some slot) (slt : slot < st.map.mask)
    (rk : mB.read (.ptr kb ko kt) i32 = some (.int k)) (rv : mB.read (.ptr vb vo vt) i32 = some (.int v))
    (ck : mB.CanRead (.ptr kb ko kt)) (cv : mB.CanRead (.ptr vb vo vt))
    (akb : kb ≠ pb ∧ kb ≠ hb ∧ kb < M.next) (avb : vb ≠ pb ∧ vb ≠ hb ∧ vb < M.next)
    (plt : pb < M.next) (glt : g < M.next) (hbD : hb < M.next ∨ hb ∈ X) (hown : hb < M.next → own hb)
    (LP : Lv M.next X (· = pb) mB m') (opb : m'.Own pb) (spb : (m'.blocks pb).size = (mB.blocks pb).size)
    (rgr : m'.read (.ptr pb (off + 40) 0) u64 = some (.int (gr : Int)))
    (rpb : ∀ off' ty', off' + ty'.width ≤ off + 40 ∨ off + 48 ≤ off' →
      m'.read (.ptr pb off' 0) ty' = mB.read (.ptr pb off' 0) ty')
    (hgr : gr = st.growth - (if st.map.control slot = .empty then 1 else 0)) (hG : G = mB.globals) :
    Fin program orc (St m' kk (F addFn L 4 0)) (fun r mF => mF.globals = G → AddTail M X pb off g hb own st k v r mF) := by
  have hM60 : st.map.mask < 2 ^ 60 := by simp [ptrdiffMax] at hpd; omega
  have hh := hashOf_lt k
  have pD : pb < M.next ∨ pb ∈ X := Or.inl plt
  have gD : g < M.next ∨ g ∈ X := Or.inl glt
  have shb : Same mB m' hb := LP hb hbD hbpb
  have hsz : st.size ≤ st.map.mask := by rw [hm.count]; exact countBelow_le _ _
  -- `controlMut()`, as a span in 15.
  obtain ⟨n1, st1, S1, -, ob15, K1, L1⟩ := sx_live_obj (P := program) (o := orc) (k := kk) (b := 4) (i := 0) (x := 15)
    S rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨n2, st2, S2, -, sl16, K2, L2⟩ := sx_live_val (P := program) (o := orc) (k := kk) (b := 4) (i := 1) (x := 16)
    (ty := .ptr) S1 rfl rfl
  refine Fin.step st2 ?_
  have ob15 := ob15.tr K2 (by decide)
  obtain ⟨n3, st3, S3, -, h16, K3, L3⟩ := sx_assign (P := program) (o := orc) (k := kk) (b := 4) (i := 2) S2 rfl sl16
    (rv_addr ob15.1) rfl
  refine Fin.step st3 ?_
  have ob15 := ob15.tr K3 (by decide)
  have T1 : Lv M.next X (fun _ => False) m' n3 := (L1.trans L2).trans L3
  have KA := (K1.trans K2).trans K3
  have c15 := (S3.lt ob15.1).1
  obtain ⟨n4, kk4, R4, S4, post4, ob15, K4, -, L4⟩ := sx_call_obj (P := program) (o := orc) (k := kk) (b := 4) (i := 3)
    S3 rfl (ops_cons h16.op (ops_cons (h0.tr KA (by decide)).op ops_nil)) ffind_controlMut
    (controlMut_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨S3.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob15.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob15.2.2.2; omega, ((T1 pb pD id).1 opb).1,
      by rw [((T1 pb pD id).1 opb).2, spb]; exact hm.fits,
      by rw [(T1 pb pD id).2.1, rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))]; exact rctl,
      by rw [(T1 pb pD id).2.1, rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask,
      by show st.map.mask + 8 < 2 ^ 64; omega,
      Or.inr ⟨hb, 0, rfl, ((T1 hb hbD id).1 (shb.1 sto.own).1).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob15 view_post
  refine R4.fin ?_
  have sp15 : Sp n4 _ (.ptr hb 0 0) (st.map.mask + 8) := ⟨post4.1, post4.2.1⟩
  have T1 := T1.trans L4
  -- `setControl(control, index, tagOf(hash))`.
  obtain ⟨n5, st5, S5, -, sl17, K5, L5⟩ := sx_live_val (P := program) (o := orc) (k := kk4) (b := 4) (i := 4) (x := 17)
    (ty := .ptr) S4 rfl rfl
  refine Fin.step st5 ?_
  obtain ⟨n6, st6, S6, -, h17, K6, L6⟩ := sx_assign (P := program) (o := orc) (k := kk4) (b := 4) (i := 5) S5 rfl sl17
    (op_at (off := 0) (h16.tr (K4.trans K5) (by decide)) rfl (ob15.tr K5 (by decide)).2.2.1 (sp15.tr K5 (by decide) ob15.1).1)
    rfl
  refine Fin.step st6 ?_
  obtain ⟨n7, st7, S7, -, sl18, K7, L7⟩ := sx_live_val (P := program) (o := orc) (k := kk4) (b := 4) (i := 6) (x := 18)
    (ty := u64) S6 rfl rfl
  refine Fin.step st7 ?_
  have K57 := (K5.trans K6).trans K7
  obtain ⟨n8, st8, S8, -, h18, K8, L8⟩ := sx_assign (P := program) (o := orc) (k := kk4) (b := 4) (i := 7) S7 rfl sl18
    (op_at (off := 8) (h16.tr (K4.trans K57) (by decide)) rfl (ob15.tr K57 (by decide)).2.2.1 (sp15.tr K57 (by decide) ob15.1).2)
    (adm64 (by omega))
  refine Fin.step st8 ?_
  obtain ⟨n9, st9, S9, -, sl19, K9, L9⟩ := sx_live_val (P := program) (o := orc) (k := kk4) (b := 4) (i := 8) (x := 19)
    (ty := u64) S8 rfl rfl
  refine Fin.step st9 ?_
  have KB := (((KA.trans K4).trans K57).trans K8).trans K9
  obtain ⟨n10, st10, S10, -, h19, K10, L10⟩ := sx_assign (P := program) (o := orc) (k := kk4) (b := 4) (i := 9) S9 rfl sl19
    (h6.tr KB (by decide)).op (adm64 (by omega))
  refine Fin.step st10 ?_
  obtain ⟨n11, st11, S11, -, sl20, K11, L11⟩ := sx_live_val (P := program) (o := orc) (k := kk4) (b := 4) (i := 10)
    (x := 20) (ty := .int ⟨8, false⟩) S10 rfl rfl
  refine Fin.step st11 ?_
  have KB := (KB.trans K10).trans K11
  obtain ⟨n12, kk12, R12, S12, h20, K12, L12, -⟩ := sx_callv (P := program) (o := orc) (k := kk4) (b := 4) (i := 11)
    (x := 20) S11 rfl (ops_cons (h1.tr KB (by decide)).op ops_nil) ffind_tagOf (tagOf_correct (hashOf k) hh)
    ⟨S11.inv.fresh, rfl⟩ ret_loads sl20 (by simp [MemTy.admits, IntTy.holds]; omega)
  refine R12.fin ?_
  obtain ⟨n13, st13, S13, -, sl21, K13, L13⟩ := sx_live_val (P := program) (o := orc) (k := kk12) (b := 4) (i := 12)
    (x := 21) (ty := .int ⟨8, true⟩) S12 rfl rfl
  refine Fin.step st13 ?_
  obtain ⟨n14, st14, S14, -, h21, K14, L14⟩ := sx_assign (P := program) (o := orc) (k := kk12) (b := 4) (i := 13) S13 rfl
    sl21 (rvalue_cast_eq (h20.tr K13 (by decide)).int (wrap8 (by omega) (by omega))) (by simp [MemTy.admits, IntTy.holds]; omega)
  refine Fin.step st14 ?_
  have T1 := (((((((((T1.trans L5).trans L6).trans L7).trans L8).trans L9).trans L10).trans L11).trans L12).trans
    L13).trans L14
  have K14' := ((((((K6.trans K7).trans K8).trans K9).trans K10).trans K11).trans K12).trans (K13.trans K14)
  have K7_14 := (((((K7.trans K8).trans K9).trans K10).trans K11).trans K12).trans (K13.trans K14)
  have shb14 : Same mB n14 hb := shb.trans (T1 hb hbD id)
  have ohb14 := (shb14.1 sto.own).1
  obtain ⟨n15, kk15, R15, S15, pc, wc, K15⟩ := sx_call_w (P := program) (o := orc) (k := kk12) (b := 4) (i := 14)
    (p := .ptr hb 0 0) (n := st.map.mask + 8) (xs := []) S14 rfl
    (ops_cons (h17.tr K7_14 (by decide)).op (ops_cons (h18.tr (((((K9.trans K10).trans K11).trans K12).trans K13).trans K14)
      (by decide)).op (ops_cons (h19.tr (((K11.trans K12).trans K13).trans K14) (by decide)).op
      (ops_cons h21.op ops_nil)))) ffind_setControl
    (setControl_correct hb 0 st.map.mask slot ((hashOf k : Int) % 128))
    ⟨S14.inv.fresh, by rw [show ((st.map.mask + 8 : Nat) : Int) = (st.map.mask : Int) + 8 by omega], hm.inv.1, h7, hM60, slt, by omega, by omega,
      TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ohb14.root 0, by rw [(shb14.1 sto.own).2, sto.size]; omega⟩
    (fun r m'' hp => by
      cases r with
      | ret w => cases w with
        | none => exact ⟨rfl, hp.2.2.2⟩
        | some _ => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun qb qo qt e lt => by cases e; exact hown lt)
    (fun y c _ hc qb qo qt e => by cases e; exact (S14.out hbD hc).symm)
  refine R15.fin ?_
  obtain ⟨pc1, pc2, pc3, -⟩ := pc
  have LS : Lv M.next X (· = hb) n14 n15 := Lv.of_keeps wc.keeps (fun _ d => S14.dlt d) fun qb qo qt e _ => by cases e; rfl
  have ohb15 := wc.keeps.own hb (S14.dlt hbD) ohb14
  have zhb15 := (wc.keeps.root hb _ (S14.dlt hbD) ohb14.root).2.1
  have khb15 := wc.keeps.kind hb (S14.dlt hbD)
  -- `entriesMut()[index]`, constructed.
  have K15' := K14'.trans K15
  obtain ⟨st16, S16, K16, L16, -⟩ := sx_dead (P := program) (o := orc) (k := kk15) (b := 4) (i := 15) (x := 15) S15 rfl
    (ob15.tr ((K5.trans K15')) (by decide)).1
  refine Fin.step st16 ?_
  obtain ⟨n17, st17, S17, -, ob22, K17, L17⟩ := sx_live_obj (P := program) (o := orc) (k := kk15) (b := 4) (i := 16)
    (x := 22) S16 rfl rfl
  refine Fin.step st17 ?_
  obtain ⟨n18, st18, S18, -, sl23, K18, L18⟩ := sx_live_val (P := program) (o := orc) (k := kk15) (b := 4) (i := 17)
    (x := 23) (ty := .ptr) S17 rfl rfl
  refine Fin.step st18 ?_
  have ob22 := ob22.tr K18 (by decide)
  obtain ⟨n19, st19, S19, -, h23, K19, L19⟩ := sx_assign (P := program) (o := orc) (k := kk15) (b := 4) (i := 18) S18 rfl
    sl23 (rv_addr ob22.1) rfl
  refine Fin.step st19 ?_
  have ob22 := ob22.tr K19 (by decide)
  have T2 : Lv M.next X (fun _ => False) n15 _ := ((L16.trans L17).trans L18).trans L19
  have KC := (((K15'.trans K16).trans K17).trans K18).trans K19
  have spb19 : Same m' _ pb := ((T1 pb pD id).trans (LS pb pD fun e => hbpb e.symm)).trans (T2 pb pD id)
  have c22 := (S19.lt ob22.1).1
  have shb19 : (_ : Mem).Own hb := ((T2 hb hbD id).1 ohb15).1
  obtain ⟨n20, kk20, R20, S20, post20, ob22, K20, -, L20⟩ := sx_call_obj (P := program) (o := orc) (k := kk15) (b := 4)
    (i := 19) S19 rfl (ops_cons h23.op (ops_cons (h0.tr (((KA.trans K4).trans K5).trans KC) (by decide)).op ops_nil)) ffind_entriesMut
    (entriesMut_correct (.ptr _ 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
    ⟨S19.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob22.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob22.2.2.2; omega, (spb19.1 opb).1,
      by rw [(spb19.1 opb).2, spb]; exact hm.fits,
      by rw [spb19.2.1, rpb (off + 16) .ptr (Or.inl (by rw [ptr_w]; omega))]; exact rent,
      by rw [spb19.2.1, rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask,
      by show st.map.mask < 2 ^ 64; omega, Or.inr ⟨hb, _, rfl, shb19.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob22 view_post
  refine R20.fin ?_
  have sp22 : Sp n20 _ (.ptr hb (st.map.mask + 9) 0) st.map.mask := ⟨post20.1, post20.2.1⟩
  have T2 := T2.trans L20
  obtain ⟨n21, st21, S21, -, sl24, K21, L21⟩ := sx_live_val (P := program) (o := orc) (k := kk20) (b := 4) (i := 20)
    (x := 24) (ty := .ptr) S20 rfl rfl
  refine Fin.step st21 ?_
  have T2 := T2.trans L21
  have ohb21 := ((T2 hb hbD id).1 ohb15).1
  have fits21 : st.map.mask + 9 + 8 * st.map.mask ≤ (n21.blocks hb).size := by
    rw [((T2 hb hbD id).1 ohb15).2, zhb15, (shb14.1 sto.own).2, sto.size]; omega
  obtain ⟨U, n22, kk22, rfl, R22, S22, h24, K22, -, L22⟩ :=
    sx_callq (P := program) (o := orc) (k := kk20) (b := 4) (i := 21) (x := 24) (ty := .ptr)
    (Q := fun U => U = .ptr hb (st.map.mask + 9 + 8 * slot) 0) S21 rfl
    (ops_cons (h23.tr (K20.trans K21) (by decide)).op (ops_cons (h6.tr ((((KA.trans K4).trans K5).trans KC).trans (K20.trans K21))
      (by decide)).op ops_nil)) ffind_indexEntry
    (indexEntry_correct (.ptr _ 0 0) hb (st.map.mask + 9) 0 st.map.mask slot)
    ⟨S21.inv.fresh, rfl, by omega, (ob22.tr K21 (by decide)).2.2.1.root.canRead 0, (sp22.tr K21 (by decide) ob22.1).1,
      (sp22.tr K21 (by decide) ob22.1).2, ohb21.1, fits21⟩
    (fun r m'' hp => by
      cases r with
      | ret w => cases w with
        | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨_, rfl, rfl, rfl, ld⟩
        | none => exact hp.elim
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) sl24
  refine R22.fin ?_
  have T2 := T2.trans L22
  have ohb22 := ((T2 hb hbD id).1 ohb15)
  have zhb22 : (n22.blocks hb).size = 9 * (st.map.mask + 1) := by
    rw [ohb22.2, zhb15, (shb14.1 sto.own).2, sto.size]
  -- The key's and the value's blocks are as they were.
  have kD : kb < M.next ∨ kb ∈ X := Or.inl akb.2.2
  have vD : vb < M.next ∨ vb ∈ X := Or.inl avb.2.2
  have skb : Same mB n22 kb :=
    (((LP kb kD akb.1).trans (T1 kb kD id)).trans (LS kb kD akb.2.1)).trans (T2 kb kD id)
  have svb : Same mB n22 vb :=
    (((LP vb vD avb.1).trans (T1 vb vD id)).trans (LS vb vD avb.2.1)).trans (T2 vb vD id)
  have KD := (KC.trans K20).trans (K21.trans K22)
  obtain ⟨n23, kk23, R23, S23, pk, wk, K23⟩ := sx_call_w (P := program) (o := orc) (k := kk22) (b := 4) (i := 22)
    (p := .ptr hb (st.map.mask + 9 + 8 * slot) 0) (n := 8) (xs := []) S22 rfl
    (ops_cons h24.op (ops_cons (h2.tr (((KA.trans K4).trans K5).trans KD) (by decide)).op
      (ops_cons (h3.tr (((KA.trans K4).trans K5).trans KD) (by decide)).op ops_nil))) ffind_construct
    (construct_correct (.ptr hb (st.map.mask + 9 + 8 * slot) 0) (.ptr kb ko kt) (.ptr vb vo vt) k v)
    ⟨S22.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ohb22.1.root _,
      fun _ _ _ e => by cases e; rw [zhb22]; omega, by rw [skb.2.1]; exact rk, by rw [svb.2.1]; exact rv,
      skb.2.2.2 _ _ ck, svb.2.2.2 _ _ cv, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact fun e => akb.2.1 e.symm,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact fun e => avb.2.1 e.symm⟩
    (fun r m'' hp => by
      cases r with
      | ret w => cases w with
        | some w => exact ⟨by rw [hp.1], hp.2.2.2⟩
        | none => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun qb qo qt e lt => by cases e; exact hown lt)
    (fun y c _ hc qb qo qt e => by cases e; exact (S22.out hbD hc).symm)
  refine R23.fin ?_
  obtain ⟨-, pk1, pk2, -⟩ := pk
  have LC : Lv M.next X (· = hb) n22 n23 := Lv.of_keeps wk.keeps (fun _ d => S22.dlt d) fun qb qo qt e _ => by cases e; rfl
  have ohb23 := wk.keeps.own hb (S22.dlt hbD) ohb22.1
  -- `dead 22`, `++size_`, return.
  obtain ⟨n24, st24, S24, K24, L24, -⟩ := sx_dead' (P := program) (o := orc) (k := kk23) (b := 4) (i := 23) (x := 22) S23 rfl
    (ob22.tr ((K21.trans K22).trans K23) (by decide)).1
  refine Fin.step st24 ?_
  have spb24 : Same m' n24 pb := ((((T1 pb pD id).trans (LS pb pD fun e => hbpb e.symm)).trans (T2 pb pD id)).trans
    (LC pb pD fun e => hbpb e.symm)).trans (L24 pb pD id)
  have rsz : n24.read (.ptr pb (off + 32) 0) u64 = some (.int (st.size : Int)) := by
    rw [spb24.2.1, rpb (off + 32) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.size
  have ssz := read_u64 hm.size
  obtain ⟨n25, st25, S25, -, r32, rother, opb25, spb25, K25, oth25⟩ := sx_store_rs (P := program) (o := orc) (k := kk23)
    (b := 4) (i := 24) (off := 32) (n := 48) S24 rfl (h0.tr (((((KA.trans K4).trans K5).trans KD).trans K23).trans K24) (by decide)) rfl
    (spb24.1 opb).1 plt (by rw [(spb24.1 opb).2, spb]; have := hm.fits; rw [u64_w]; omega) (List.mem_singleton_self _)
    (by rw [u64_w]; omega)
    (rvalue_binop' (int_of_operand (op_at (h0.tr (((((KA.trans K4).trans K5).trans KD).trans K23).trans K24) (by decide)) rfl
      (spb24.1 opb).1 rsz)) (int_const 1) (TbcHeap.Lowered.VecInt.add_eval (b := 1) ssz (by decide) (by omega)))
    (adm64 (by omega))
  refine Fin.step st25 ?_
  refine Fin.step (step_ret_none' (fr := F addFn _ 4 25) rfl) ?_
  obtain ⟨kF, freshF, deadF, nextF, RX⟩ := S25.release (fr := F addFn _ 4 25) rfl
  refine Fin.done (r := .ret none) ⟨rfl, rfl⟩ fun gl => ?_
  have tc : ((tag k : Nat) : Int) = (hashOf k : Int) % 128 := by unfold tag; omega
  have RL := fun c (d : c < M.next ∨ c ∈ X) => RX c (S25.nl d)
  have rdF : ∀ off' ty', off' + ty'.width ≤ off + 32 ∨ off + 40 ≤ off' → off' + ty'.width ≤ off + 40 ∨ off + 48 ≤ off' →
      (n25.release (F addFn _ 4 25)).read (.ptr pb off' 0) ty' = mB.read (.ptr pb off' 0) ty' := fun off' ty' d1 d2 => by
    rw [read_of_block_eq (RL pb pD), rother off' ty' (by rw [u64_w] at *; omega), spb24.2.1, rpb off' ty' d2]
  have ehb : ∀ j ty, (n25.release (F addFn _ 4 25)).read (.ptr hb j 0) ty = n23.read (.ptr hb j 0) ty := fun j ty => by
    rw [read_of_block_eq (RL hb hbD), read_of_block_eq (oth25 hb hbpb), (L24 hb hbD id).2.1]
  have hbR : ∀ j ty, j + ty.width ≤ st.map.mask + 9 + 8 * slot ∨ st.map.mask + 9 + 8 * slot + 8 ≤ j →
      (n25.release (F addFn _ 4 25)).read (.ptr hb j 0) ty = n15.read (.ptr hb j 0) ty := fun j ty d => by
    rw [ehb, wk.keeps.read hb j 0 ty (S22.dlt hbD) fun _ _ _ e => by cases e; exact Or.inr d, (T2 hb hbD id).2.1]
  have ng : g ≠ pb := fun e => hm.apart e.symm
  have sg : Same mB (n25.release (F addFn _ 4 25)) g :=
    (((((((LP g gD ng).trans (T1 g gD id)).trans (LS g gD hbg.symm)).trans (T2 g gD id)).trans
      (LC g gD hbg.symm)).trans (L24 g gD id)).trans (Same.of_eq (oth25 g ng))).trans (Same.of_eq (RL g gD))
  obtain ⟨st', hmF, hmem, hszF, _hgF, hhold⟩ := add_mapAt (mF := n25.release (F addFn _ 4 25)) hm h7 hroom hgr0 hpd hbpb hbg rctl
    rent sto hk hv absent hff (Mem.Own.of_block_eq (RL pb pD) opb25) (by rw [RL pb pD, spb25, (spb24.1 opb).2, spb])
    (rdF off .ptr (Or.inl (by rw [ptr_w]; omega)) (Or.inl (by rw [ptr_w]; omega)))
    (rdF (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega)) (Or.inl (by rw [ptr_w]; omega)))
    (rdF (off + 16) .ptr (Or.inl (by rw [ptr_w]; omega)) (Or.inl (by rw [ptr_w]; omega)))
    (rdF (off + 24) u64 (Or.inl (by rw [u64_w]; omega)) (Or.inl (by rw [u64_w]; omega)))
    (by rw [read_of_block_eq (RL pb pD)]; exact r32)
    (by rw [read_of_block_eq (RL pb pD), rother (off + 40) u64 (Or.inr (by rw [u64_w]; omega)), spb24.2.1, rgr, hgr])
    sg (gl.trans hG)
    (Mem.Own.of_block_eq (RL hb hbD) (Mem.Own.of_block_eq (oth25 hb hbpb) ((L24 hb hbD id).1 ohb23).1))
    (by rw [RL hb hbD, oth25 hb hbpb, (L24 hb hbD id).2.2.1, wk.keeps.kind hb (S22.dlt hbD), (T2 hb hbD id).2.2.1, khb15,
      shb14.2.2.1, sto.heap])
    (by rw [RL hb hbD, oth25 hb hbpb, ((L24 hb hbD id).1 ohb23).2, (wk.keeps.root hb _ (S22.dlt hbD) ohb22.1.root).2.1, zhb22])
    (fun i hi => by
      rw [hbR (0 + i) i8 (Or.inl (by rw [i8_w]; omega))]
      by_cases e1 : i = slot
      · subst e1; rw [if_pos (Or.inl rfl), tc]; exact pc1
      · by_cases e2 : slot < 7 ∧ i = st.map.mask + 1 + slot
        · rw [if_pos (Or.inr e2), tc]
          have : 0 + mirror st.map.mask slot = 0 + i := by simp only [mirror, if_pos e2.1]; omega
          rw [← this]; exact pc2
        · rw [if_neg (fun h => h.elim e1 e2), pc3 (0 + i) 0 i8 (by rw [i8_w]; omega)
            (by unfold mirror; split <;> rw [i8_w] <;> omega), shb14.2.1])
    (fun i hi ne => by
      have d : i + 1 ≤ slot ∨ slot + 1 ≤ i := by omega
      refine ⟨?_, ?_⟩
      · rw [hbR _ i32 (by rw [i32_w]; omega), pc3 _ 0 i32 (by rw [i32_w]; omega)
          (by unfold mirror; split <;> rw [i32_w] <;> omega), shb14.2.1]
      · rw [hbR _ i32 (by rw [i32_w]; omega), pc3 _ 0 i32 (by rw [i32_w]; omega)
          (by unfold mirror; split <;> rw [i32_w] <;> omega), shb14.2.1])
    ⟨by rw [ehb]; exact pk1, by rw [ehb]; exact pk2⟩
  have r8F := rdF (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega)) (Or.inl (by rw [ptr_w]; omega))
  have r24F := rdF (off + 24) u64 (Or.inl (by rw [u64_w]; omega)) (Or.inl (by rw [u64_w]; omega))
  refine ⟨rfl, ⟨st', hmF, hmem, hszF, hhold⟩, kF, freshF, deadF, nextF, fun hb' => ⟨fun hs => ?_, ?_⟩⟩
  · have r8' := hs.2
    rw [r8F, rctl] at r8'; cases r8'; rfl
  · rintro rfl
    exact ⟨⟨st.map.mask, by rw [r24F]; exact hm.mask, by omega⟩, by rw [r8F]; exact rctl⟩

set_option maxHeartbeats 2000000 in
/-- `add` from block 2 on, with room: in a frame entered from `M`, the `Map` at `mB`, its storage `hb`
below the frame or one of the blocks `X` alive beside the locals. -/
private theorem add_b2 {orc : Oracle} {M mB : Mem} {kk : Nat} {L X : List Nat} {own : Nat → Prop} {pb off g hb : Nat}
    {st : MapState} {kb ko kt vb vo vt : Nat} {k v : Int} {G : String → Option Nat}
    (S : FSX X addFn [(.ptr pb off 0, 48)] own M mB L)
    (h0 : Has addFn mB L 0 (.ptr pb off 0)) (h1 : Has addFn mB L 1 (.int (hashOf k : Int)))
    (h2 : Has addFn mB L 2 (.ptr kb ko kt)) (h3 : Has addFn mB L 3 (.ptr vb vo vt))
    (hm : MapAt mB pb off g st) (hgr : 0 < st.growth) (rctl : mB.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0))
    (hk : IntOk k) (hv : IntOk v) (absent : ∀ w, ¬ st.map.Holds k w)
    (rk : mB.read (.ptr kb ko kt) i32 = some (.int k)) (rv : mB.read (.ptr vb vo vt) i32 = some (.int v))
    (ck : mB.CanRead (.ptr kb ko kt)) (cv : mB.CanRead (.ptr vb vo vt))
    (akb : kb ≠ pb ∧ kb ≠ hb ∧ kb < M.next) (avb : vb ≠ pb ∧ vb ≠ hb ∧ vb < M.next)
    (plt : pb < M.next) (glt : g < M.next) (hbD : hb < M.next ∨ hb ∈ X) (hown : hb < M.next → own hb)
    (hG : G = mB.globals) :
    Fin program orc (St mB kk (F addFn L 2 0)) (fun r mF => mF.globals = G → AddTail M X pb off g hb own st k v r mF) := by
  rcases hm.storage with ⟨-, h0', -⟩ | ⟨h7, hroom, hpd, hb', hbpb, hbg, rctl', rent, sto⟩
  · omega
  have e : hb = hb' := by rw [rctl] at rctl'; cases rctl'; rfl
  subst e
  have pD : pb < M.next ∨ pb ∈ X := Or.inl plt
  have hM60 : st.map.mask < 2 ^ 60 := by simp [ptrdiffMax] at hpd; omega
  have hh := hashOf_lt k
  have glt64 : st.growth < 2 ^ 64 := read_u64 hm.growth
  -- `index = firstFree(controlView(), hash)`.
  obtain ⟨m5, st5, S5, -, sl6, K5, L5⟩ := sx_live_val (P := program) (o := orc) (k := kk) (b := 2) (i := 0) (x := 6)
    (ty := u64) S rfl rfl
  refine Fin.step st5 ?_
  obtain ⟨m6, st6, S6, -, ob7, K6, L6⟩ := sx_live_obj (P := program) (o := orc) (k := kk) (b := 2) (i := 1) (x := 7)
    S5 rfl rfl
  refine Fin.step st6 ?_
  obtain ⟨m7, st7, S7, -, sl8, K7, L7⟩ := sx_live_val (P := program) (o := orc) (k := kk) (b := 2) (i := 2) (x := 8)
    (ty := .ptr) S6 rfl rfl
  refine Fin.step st7 ?_
  have ob7 := ob7.tr K7 (by decide)
  obtain ⟨m8, st8, S8, -, h8, K8, L8⟩ := sx_assign (P := program) (o := orc) (k := kk) (b := 2) (i := 3) S7 rfl sl8
    (rv_addr ob7.1) rfl
  refine Fin.step st8 ?_
  have ob7 := ob7.tr K8 (by decide)
  have LA := ((L5.trans L6).trans L7).trans L8
  have KA := ((K5.trans K6).trans K7).trans K8
  have c7 := (S8.lt ob7.1).1
  obtain ⟨m9, kk9, R9, S9, post9, ob7, K9, -, L9⟩ := sx_call_obj (P := program) (o := orc) (k := kk) (b := 2) (i := 4)
    S8 rfl (ops_cons h8.op (ops_cons (h0.tr KA (by decide)).op ops_nil)) ffind_controlView
    (controlView_correct (.ptr m5.next 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨S8.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob7.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob7.2.2.2; omega, ((LA pb pD id).1 hm.own).1,
      by rw [((LA pb pD id).1 hm.own).2]; exact hm.fits, by rw [(LA pb pD id).2.1]; exact rctl,
      by rw [(LA pb pD id).2.1]; exact hm.mask, by show st.map.mask + 8 < 2 ^ 64; omega,
      Or.inr ⟨hb, 0, rfl, ((LA hb hbD id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob7 view_post
  refine R9.fin ?_
  have sp7 : Sp m9 m5.next (.ptr hb 0 0) (st.map.mask + 8) := ⟨post9.1, post9.2.1⟩
  have LA := LA.trans L9
  have hp0 : hashOf k / 128 % (st.map.mask + 1) ≤ st.map.mask := by
    have := Nat.mod_lt (hashOf k / 128) (show 0 < st.map.mask + 1 by omega); omega
  have hemp := TbcDs.MapM.empty_of_count (show 0 < st.map.emptyCount by omega)
  obtain ⟨U, m10, kk10, ⟨slot, rfl, ⟨slt, sfree⟩, fuel, hff⟩, R10, S10, h6, K10, -, L10⟩ :=
    sx_callq (P := program) (o := orc) (k := kk9) (b := 2) (i := 5) (x := 6) (ty := u64)
    (Q := fun U => ∃ n : Nat, U = .int n ∧ (n < st.map.mask ∧ (st.map.control n).isFree = true) ∧
      ∃ fuel, st.map.firstFree fuel (hashOf k / 128 % (st.map.mask + 1)) 0 = some n) S9 rfl
    (ops_cons (op_at (off := 0) (h8.tr K9 (by decide)) rfl ob7.2.2.1 sp7.1)
      (ops_cons (op_at (off := 8) (h8.tr K9 (by decide)) rfl ob7.2.2.1 sp7.2)
      (ops_cons (h1.tr (KA.trans K9) (by decide)).op ops_nil))) ffind_firstFree
    (firstFree_correct hb 0 st.map (hashOf k))
    ⟨S9.inv.fresh, by rw [show ((st.map.mask + 8 : Nat) : Int) = (st.map.mask : Int) + 8 by omega], hh, hm.inv, h7, hM60, hemp, hm.bits, sto.ctrl.same (LA hb hbD id),
      ((LA hb hbD id).1 sto.own).1.1, ((LA hb hbD id).1 sto.own).1.root.canRead 0,
      by rw [((LA hb hbD id).1 sto.own).2, sto.size]; omega⟩
    (fun r m' hp => by
      cases r with
      | ret w => cases w with
        | some w => cases w with
          | int i =>
            obtain ⟨ld, fu, n, rfl, hf⟩ := hp
            have hl := firstFree_lt hm.inv h7 hp0 hf
            exact ⟨_, rfl, adm64 (by omega), ⟨n, rfl, hl, fu, hf⟩, ld⟩
          | _ => exact hp.elim
        | none => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (sl6.tr (((K6.trans K7).trans K8).trans K9) (by decide))
  refine R10.fin ?_
  have LA := LA.trans L10
  have KA := (KA.trans K9).trans K10
  -- `controlView()[index] == empty`.
  have ob7 := ob7.tr K10 (by decide)
  obtain ⟨st11, S11, K11, L11, -⟩ := sx_dead (P := program) (o := orc) (k := kk10) (b := 2) (i := 6) (x := 7) S10 rfl ob7.1
  refine Fin.step st11 ?_
  obtain ⟨m12, st12, S12, -, ob9, K12, L12⟩ := sx_live_obj (P := program) (o := orc) (k := kk10) (b := 2) (i := 7) (x := 9)
    S11 rfl rfl
  refine Fin.step st12 ?_
  obtain ⟨m13, st13, S13, -, sl10, K13, L13⟩ := sx_live_val (P := program) (o := orc) (k := kk10) (b := 2) (i := 8)
    (x := 10) (ty := .ptr) S12 rfl rfl
  refine Fin.step st13 ?_
  have ob9 := ob9.tr K13 (by decide)
  obtain ⟨m14, st14, S14, -, h10, K14, L14⟩ := sx_assign (P := program) (o := orc) (k := kk10) (b := 2) (i := 9) S13 rfl
    sl10 (rv_addr ob9.1) rfl
  refine Fin.step st14 ?_
  have ob9 := ob9.tr K14 (by decide)
  have LA := (((LA.trans L11).trans L12).trans L13).trans L14
  have KA := (((KA.trans K11).trans K12).trans K13).trans K14
  have c9 := (S14.lt ob9.1).1
  obtain ⟨m15, kk15, R15, S15, post15, ob9, K15, -, L15⟩ := sx_call_obj (P := program) (o := orc) (k := kk10) (b := 2)
    (i := 10) S14 rfl (ops_cons h10.op (ops_cons (h0.tr KA (by decide)).op ops_nil)) ffind_controlView
    (controlView_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨S14.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob9.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob9.2.2.2; omega, ((LA pb pD id).1 hm.own).1,
      by rw [((LA pb pD id).1 hm.own).2]; exact hm.fits, by rw [(LA pb pD id).2.1]; exact rctl,
      by rw [(LA pb pD id).2.1]; exact hm.mask, by show st.map.mask + 8 < 2 ^ 64; omega,
      Or.inr ⟨hb, 0, rfl, ((LA hb hbD id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob9 view_post
  refine R15.fin ?_
  have sp9 : Sp m15 _ (.ptr hb 0 0) (st.map.mask + 8) := ⟨post15.1, post15.2.1⟩
  have LA := LA.trans L15
  obtain ⟨m16, st16, S16, -, sl11, K16, L16⟩ := sx_live_val (P := program) (o := orc) (k := kk15) (b := 2) (i := 11)
    (x := 11) (ty := .ptr) S15 rfl rfl
  refine Fin.step st16 ?_
  have KA := (KA.trans K15).trans K16
  have LA := LA.trans L16
  have sp9 := sp9.tr K16 (by decide) ob9.1
  have ob9 := ob9.tr K16 (by decide)
  obtain ⟨U, m17, kk17, rfl, R17, S17, h11, K17, -, L17⟩ :=
    sx_callq (P := program) (o := orc) (k := kk15) (b := 2) (i := 12) (x := 11) (ty := .ptr)
    (Q := fun U => U = .ptr hb (0 + 1 * slot) 0) S16 rfl
    (ops_cons (h10.tr (K15.trans K16) (by decide)).op (ops_cons (h6.tr (((((K11.trans K12).trans K13).trans K14).trans
      K15).trans K16) (by decide)).op ops_nil)) ffind_indexByte
    (indexConstByte_correct (.ptr _ 0 0) hb 0 0 (st.map.mask + 8) slot)
    ⟨S16.inv.fresh, rfl, by omega, ob9.2.2.1.root.canRead 0, sp9.1, sp9.2, ((LA hb hbD id).1 sto.own).1.1,
      by rw [((LA hb hbD id).1 sto.own).2, sto.size]; omega⟩
    (fun r m' hp => by
      cases r with
      | ret w => cases w with
        | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨_, rfl, rfl, rfl, ld⟩
        | none => exact hp.elim
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) sl11
  refine R17.fin ?_
  have LA := LA.trans L17
  have rc : m17.read (.ptr hb (0 + 1 * slot + 0) 0) i8 = some (.int (ctrlByte (st.map.control slot))) := by
    rw [show 0 + 1 * slot + 0 = 0 + slot by omega, (LA hb hbD id).2.1]; exact sto.ctrl slot (by omega)
  have cr := ctrlByte_range (hm.bits slot (by omega))
  obtain ⟨m18, st18, S18, -, sl12, K18, L18⟩ := sx_live_val (P := program) (o := orc) (k := kk17) (b := 2) (i := 13)
    (x := 12) (ty := i32) S17 rfl rfl
  refine Fin.step st18 ?_
  obtain ⟨m19, st19, S19, -, h12, K19, L19⟩ := sx_assign (P := program) (o := orc) (k := kk17) (b := 2) (i := 14) S18 rfl
    sl12 (rvalue_cast_eq (int_of_operand (op_at (h11.tr K18 (by decide)) rfl ((LA.trans L18) hb hbD id |>.1
      sto.own).1 (by rw [(L18 hb hbD id).2.1]; exact rc)))
      (wrap32 (by omega) (by omega))) (by simp [MemTy.admits, IntTy.holds]; omega)
  refine Fin.step st19 ?_
  obtain ⟨m20, st20, S20, -, sl13, K20, L20⟩ := sx_live_val (P := program) (o := orc) (k := kk17) (b := 2) (i := 15)
    (x := 13) (ty := i32) S19 rfl rfl
  refine Fin.step st20 ?_
  obtain ⟨m21, st21, S21, -, h13, K21, L21⟩ := sx_assign (P := program) (o := orc) (k := kk17) (b := 2) (i := 16) S20 rfl
    sl13 (rvalue_cast_eq (int_const (-128)) (wrap32 (by decide) (by decide))) (by decide)
  refine Fin.step st21 ?_
  obtain ⟨m22, st22, S22, -, sl14, K22, L22⟩ := sx_live_val (P := program) (o := orc) (k := kk17) (b := 2) (i := 17)
    (x := 14) (ty := .int ⟨1, false⟩) S21 rfl rfl
  refine Fin.step st22 ?_
  obtain ⟨m23, st23, S23, -, h14, K23, L23⟩ := sx_assign (P := program) (o := orc) (k := kk17) (b := 2) (i := 18) S22 rfl
    sl14 (rvalue_binop' (h12.tr ((K20.trans K21).trans K22) (by decide)).int (h13.tr K22 (by decide)).int
      (eq32 (by omega) (by omega) (by decide) (by decide))) (by split <;> rfl)
  refine Fin.step st23 ?_
  have KA := (((((((KA.trans K17).trans K18).trans K19).trans K20).trans K21).trans K22).trans K23)
  have ob9 := ob9.tr (((((((K17.trans K18).trans K19).trans K20).trans K21).trans K22).trans K23)) (by decide)
  obtain ⟨st24, S24, K24, L24, -⟩ := sx_dead (P := program) (o := orc) (k := kk17) (b := 2) (i := 19) (x := 9) S23 rfl ob9.1
  refine Fin.step st24 ?_
  refine Fin.step (s_branch (b := 2) (i := 20) rfl (h14.tr K24 (by decide))) ?_
  have LA := ((((((LA.trans L18).trans L19).trans L20).trans L21).trans L22).trans L23).trans L24
  have KA := KA.trans K24
  have h0B := h0.tr KA (by decide)
  have h6B := h6.tr (((((((((((((K11.trans K12).trans K13).trans K14).trans K15).trans K16).trans K17).trans K18).trans
    K19).trans K20).trans K21).trans K22).trans K23).trans K24) (by decide)
  have opbB := ((LA pb pD id).1 hm.own)
  by_cases he : st.map.control slot = .empty
  · -- An empty slot: `--growth_left_`.
    have hc : ctrlByte (st.map.control slot) = -128 := (ctrlByte_empty _).2 he
    simp only [hc, ↓reduceIte]
    obtain ⟨mS, stS, SS, -, rS, oS, ownS, szS, KS, othS⟩ := sx_store_rs (P := program) (o := orc) (k := kk17) (b := 3)
      (i := 0) (off := 40) (n := 48) S24 rfl h0B rfl opbB.1 plt (by rw [opbB.2, u64_w]; have := hm.fits; omega)
      (List.mem_singleton_self _) (by rw [u64_w]; omega)
      (rvalue_binop' (int_of_operand (op_at h0B rfl opbB.1 (by rw [(LA pb pD id).2.1]; exact hm.growth))) (int_const 1)
        (TbcHeap.Lowered.VecInt.sub_eval (b := 1) glt64 (by omega))) (adm64 (by omega))
    refine Fin.step stS ?_
    refine Fin.step (s_goto (b := 3) (i := 1) rfl) ?_
    exact add_b4 SS (h0B.tr KS (by decide)) ((h1.tr KA (by decide)).tr KS (by decide))
      ((h2.tr KA (by decide)).tr KS (by decide)) ((h3.tr KA (by decide)).tr KS (by decide)) (h6B.tr KS (by decide))
      hm hgr h7 hroom hpd hbpb hbg rctl rent sto hk hv absent hff slt rk rv ck cv akb avb plt glt hbD hown
      ((Lv.mono LA fun _ h => h.elim).trans (fun c _ ne => Same.of_eq (othS c ne))) ownS
      (by rw [szS, opbB.2]) rS (fun off' ty' d => by rw [oS off' ty' (by rw [u64_w]; omega), (LA pb pD id).2.1])
      (by simp [he]) hG
  · have hc : ctrlByte (st.map.control slot) ≠ -128 := fun e => he ((ctrlByte_empty _).1 e)
    simp only [hc, ↓reduceIte]
    exact add_b4 S24 h0B (h1.tr KA (by decide)) (h2.tr KA (by decide)) (h3.tr KA (by decide)) h6B
      hm hgr h7 hroom hpd hbpb hbg rctl rent sto hk hv absent hff slt rk rv ck cv akb avb plt glt hbD hown
      (Lv.mono LA fun _ h => h.elim) opbB.1 opbB.2
      (by rw [(LA pb pD id).2.1]; exact hm.growth) (fun off' ty' _ => (LA pb pD id).2.1 _ _ _) (by simp [he]) hG

set_option maxHeartbeats 2000000 in
/-- `add` with room, and the storage it leaves is the one it had. -/
private theorem add_room_strong (pb off g : Nat) (st : MapState) (kp vp : Value) (k v : Int) :
    Triple program addFn (fun m vs => AddPre pb off g st kp vp k v m vs ∧ 0 < st.growth)
      (fun m vs r m' => AddPost pb off g st k v m vs r m' ∧ ∀ hb, Storage m' pb off hb → Storage m pb off hb) := by
  intro orc m vs kk ⟨⟨fresh, hvs, hm, hk, hv, absent, rk, rv, ck, cv, ap⟩, hgr⟩
  subst hvs
  obtain ⟨kb, ko, kt, rfl⟩ := ck.ptr
  obtain ⟨vb, vo, vt, rfl⟩ := cv.ptr
  obtain ⟨akp, akg, aklt, akh⟩ := ap _ (List.mem_cons_self ..) kb ko kt rfl
  obtain ⟨avp, avg, avlt, avh⟩ := ap _ (by simp) vb vo vt rfl
  rcases hm.storage with ⟨-, h0, -⟩ | ⟨h7, hroom, hpd, hb, hbpb, hbg, rctl, rent, sto⟩
  · omega
  have hst : Storage m pb off hb := ⟨⟨_, hm.mask, by omega⟩, rctl⟩
  have plt : pb < m.next := own_lt hm.own fresh
  have hblt : hb < m.next := own_lt sto.own fresh
  have glt : g < m.next := own_lt hm.global.2.1 fresh
  have hh := hashOf_lt k
  have glt64 : st.growth < 2 ^ 64 := read_u64 hm.growth
  have acc : addFn.accepts [.ptr pb off 0, .int (hashOf k : Int), .ptr kb ko kt, .ptr vb vo vt] = true := by
    simp [Func.accepts, addFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call kk acc]
  change Fin program orc _ (fun r m' => AddPost pb off g st k v m _ r m' ∧ ∀ hb, Storage m' pb off hb → Storage m pb off hb)
  refine Fin.glob ?_
  show Fin program orc (St _ kk (F addFn _ 0 0)) _
  generalize hvs : [Value.ptr pb off 0, .int (hashOf k : Int), .ptr kb ko kt, .ptr vb vo vt] = vs at *
  have S0 : FS addFn [(.ptr pb off 0, 48)] (Storage m pb off) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has addFn _ _ 0 (.ptr pb off 0) := has_param (f := addFn) (m := m) (vs := vs) (i := 0) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h1 : Has addFn _ _ 1 (.int (hashOf k : Int)) := has_param (f := addFn) (m := m) (vs := vs) (i := 1) (ty := u64) rfl
    (by rw [← hvs]; rfl) (adm64 hh)
  have h2 : Has addFn _ _ 2 (.ptr kb ko kt) := has_param (f := addFn) (m := m) (vs := vs) (i := 2) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h3 : Has addFn _ _ 3 (.ptr vb vo vt) := has_param (f := addFn) (m := m) (vs := vs) (i := 3) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have LE : Lw m.next (fun _ => False) m (m.allocLocals addFn.locals vs).1 := Lw.of_low fun c lt => enter_low lt
  have gE : (m.allocLocals addFn.locals vs).1.globals = m.globals := g_allocLocals _ _ _
  -- `growth_left_ == 0`: no.
  obtain ⟨m1, st1, S1, -, sl4, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 4)
    (ty := u64) S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, st2, S2, -, h4, K2, lo2⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 1) S1 rfl sl4
    (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) rfl) rfl
  refine Fin.step st2 ?_
  obtain ⟨m3, st3, S3, -, sl5, K3, lo3⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 2) (x := 5)
    (ty := .int ⟨1, false⟩) S2 rfl rfl
  refine Fin.step st3 ?_
  have LA := ((LE.trans (Lw.of_low lo1)).trans (Lw.of_low lo2)).trans (Lw.of_low lo3)
  have KA := (K1.trans K2).trans K3
  obtain ⟨m4, st4, S4, -, h5, K4, lo4⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 3) S3 rfl sl5
    (rvalue_binop' (int_of_operand (op_at (h0.tr KA (by decide)) rfl ((LA pb plt id).1 hm.own).1
      (by rw [(LA pb plt id).2.1]; exact hm.growth))) (h4.tr K3 (by decide)).int (TbcHeap.Lowered.VecInt.eq_eval glt64
      (b := 0) (by decide))) (by split <;> rfl)
  refine Fin.step st4 ?_
  refine Fin.step (s_branch (b := 0) (i := 4) rfl h5) ?_
  simp only [show st.growth ≠ 0 by omega, ↓reduceIte]
  have LA := LA.trans (Lw.of_low lo4)
  have KA := KA.trans K4
  have gl4 : m4.globals = m.globals :=
    (step_glob st4).trans ((step_glob st3).trans ((step_glob st2).trans ((step_glob st1).trans gE)))
  have hm4 := hm.lw fresh LA id id (fun _ _ => id) gl4
  have skb := LA kb aklt id
  have svb := LA vb avlt id
  refine (add_b2 S4.toX (h0.tr KA (by decide)) (h1.tr KA (by decide)) (h2.tr KA (by decide)) (h3.tr KA (by decide))
    hm4 hgr (by rw [(LA pb plt id).2.1]; exact rctl) hk hv absent (by rw [skb.2.1]; exact rk) (by rw [svb.2.1]; exact rv)
    (skb.2.2.2 _ _ ck) (svb.2.2.2 _ _ cv) ⟨akp, akh hb hst, aklt⟩ ⟨avp, avh hb hst, avlt⟩ plt glt (Or.inl hblt)
    (fun _ => hst) (gl4.trans gE.symm).symm).mono ?_
  rintro r mF post gl
  obtain ⟨rfl, ⟨st', hmF, hmem, hsz, hhold⟩, kF, freshF, deadF, nextF, stoF⟩ := post gl
  refine ⟨⟨st', hmF, hmem, hsz, hhold, fun _ => ⟨kF, freshF, fun c le => deadF c le (by simp), nextF, fun hb' hs => ?_⟩,
    fun h => absurd h (by omega)⟩, fun hb' hs => ?_⟩
  all_goals rw [(stoF hb').1 hs]; exact hst

/-! ## `erase` -/

/-- A mask with a bit set has a rank its predicate holds of. -/
private theorem maskOf_ne {p : Nat → Bool} (h : maskOf p ≠ 0) : ∃ r < 8, p r = true := by
  apply Classical.byContradiction
  intro hn
  apply h
  rw [maskOf_eq_zero]
  intro r hr
  cases e : p r
  · rfl
  · exact absurd ⟨r, hr, e⟩ hn

/-- **The C++'s removal test gives `EraseEmpties`**: an empty byte in the group before the slot, the
last at `7 - lastFromEnd(before)`, and one in the group from it, the first at `first(after)`, with
`lastFromEnd(before) + first(after) < 8`. This discharges what `TbcDs/Map.lean` trusted. -/
theorem eraseEmpties_of_test {s : TbcDs.MapM Int Int} (inv : s.Inv) (h7 : 7 ≤ s.mask) {i : Nat} (hi : i < s.mask)
    (hb : maskOf (fun r => s.control ((i + (s.mask + 1) - 8) % (s.mask + 1) + r) == .empty) ≠ 0)
    (ha : maskOf (fun r => s.control (i + r) == .empty) ≠ 0)
    (hlt : lastFromEndW (maskOf fun r => s.control ((i + (s.mask + 1) - 8) % (s.mask + 1) + r) == .empty) +
      firstW (maskOf fun r => s.control (i + r) == .empty) < 8) : s.EraseEmpties i := by
  obtain ⟨L8, hL, -⟩ := lastFromEndW_maskOf _ (maskOf_ne hb)
  obtain ⟨F8, hF, -⟩ := firstW_maskOf _ (maskOf_ne ha)
  have ho : (i + (s.mask + 1) - 8) % (s.mask + 1) ≤ s.mask :=
    Nat.le_of_lt_succ (Nat.mod_lt _ (Nat.succ_pos _))
  refine ⟨7 - lastFromEndW (maskOf fun r => s.control ((i + (s.mask + 1) - 8) % (s.mask + 1) + r) == .empty),
    by omega, firstW (maskOf fun r => s.control (i + r) == .empty), by omega, ?_, ?_⟩
  · rw [← Nat.mod_add_mod, ← TbcDs.MapM.control_ring inv h7 ho (by omega)]
    simpa using hL
  · rw [← TbcDs.MapM.control_ring inv h7 (by omega) F8]
    simpa using hF

private theorem sub8_eval {i : Nat} (hi : i < 2 ^ 64) :
    TbcCore.BinOp.eval .sub ⟨64, false⟩ (i : Int) 8 = .ok (((i + 2 ^ 64 - 8) % 2 ^ 64 : Nat) : Int) := by
  have e2 : (⟨64, false⟩ : IntTy).wrap 8 = 8 := wrapN (n := 8) (by decide)
  simp only [TbcCore.BinOp.eval, wrapN hi, e2]
  simp only [IntTy.wrap, Bool.false_eq_true, ite_false]
  congr 1
  omega

/-- `(index - 8) & mask` on `uint64_t`: the offset of the group before the slot, on the ring. -/
private theorem before_offset {i M K : Nat} (hM : M + 1 = 2 ^ K) (hK : K ≤ 64) (hi : i < 2 ^ 64) (h8 : 8 ≤ M + 1) :
    ((i + 2 ^ 64 - 8) % 2 ^ 64) &&& M = (i + (M + 1) - 8) % (M + 1) := by
  rw [and_mask hM]
  have dvd : M + 1 ∣ 2 ^ 64 := by rw [hM]; exact Nat.pow_dvd_pow 2 hK
  rw [Nat.mod_mod_of_dvd _ dvd]
  obtain ⟨q, hq⟩ := dvd
  have : i + 2 ^ 64 - 8 = (i + (M + 1) - 8) + (M + 1) * (q - 1) := by
    have : 1 ≤ q := by
      rcases Nat.eq_zero_or_pos q with h | h
      · rw [h] at hq; simp at hq
      · exact h
    rw [hq, Nat.mul_sub, Nat.mul_one]
    have := Nat.le_mul_of_pos_right (M + 1) this
    omega
  rw [this, Nat.add_mul_mod_self_left]

private theorem countBelow_pos_of {p : Nat → Bool} {i : Nat} (hp : p i = true) :
    ∀ n, i < n → 1 ≤ TbcDs.MapM.countBelow p n
  | 0, h => absurd h (Nat.not_lt_zero _)
  | n + 1, h => by
    simp only [TbcDs.MapM.countBelow]
    by_cases e : i = n
    · subst e; rw [if_pos hp]; omega
    · have := countBelow_pos_of hp n (by omega); omega

private theorem ffind_destroy : program.find destroy_atFn.name = some destroy_atFn :=
  LocateProof.find_of_index 60 rfl (by decide +kernel)
private theorem ffind_matchEmpty : program.find matchEmptyFn.name = some matchEmptyFn :=
  LocateProof.find_of_index 63 rfl (by decide +kernel)
private theorem ffind_lastFromEnd : program.find lastFromEndFn.name = some lastFromEndFn :=
  LocateProof.find_of_index 64 rfl (by decide +kernel)

/-- The `Map` after `erase` of slot `i`: its fields, control bytes and entries as `TbcDs.MapM.erase` says, the
rest as it was. -/
private theorem erase_mapAt {m mF : Mem} {pb off g hb i : Nat} {st : MapState} {empties : Bool}
    (hm : MapAt m pb off g st) (h7 : 7 ≤ st.map.mask) (hroom : st.growth + 1 ≤ st.map.emptyCount)
    (hpd : 9 * (st.map.mask + 1) ≤ ptrdiffMax) (hbpb : hb ≠ pb) (hbg : hb ≠ g)
    (rctl : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0))
    (rent : m.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0)) (sto : StorageAt m hb st.map)
    (hi : i < st.map.mask) (hfull : (st.map.control i).isFull = true)
    (hcond : empties = true → st.map.mask = 7 ∨ st.map.EraseEmpties i)
    (opb : mF.Own pb) (spb : (mF.blocks pb).size = (m.blocks pb).size)
    (r0 : mF.read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr)
    (r8 : mF.read (.ptr pb (off + 8) 0) .ptr = m.read (.ptr pb (off + 8) 0) .ptr)
    (r16 : mF.read (.ptr pb (off + 16) 0) .ptr = m.read (.ptr pb (off + 16) 0) .ptr)
    (r24 : mF.read (.ptr pb (off + 24) 0) u64 = m.read (.ptr pb (off + 24) 0) u64)
    (r32 : mF.read (.ptr pb (off + 32) 0) u64 = some (.int ((st.size - 1 : Nat) : Int)))
    (r40 : mF.read (.ptr pb (off + 40) 0) u64 = some (.int ((st.growth + (if empties then 1 else 0) : Nat) : Int)))
    (sg : Same m mF g) (gl : mF.globals = m.globals)
    (ohb : mF.Own hb) (khb : (mF.blocks hb).kind = .heap) (shb : (mF.blocks hb).size = 9 * (st.map.mask + 1))
    (ctl : ∀ j < st.map.mask + 8, mF.read (.ptr hb (0 + j) 0) i8 =
      if j = i ∨ (i < 7 ∧ j = st.map.mask + 1 + i) then some (.int (if empties then -128 else -2))
      else m.read (.ptr hb (0 + j) 0) i8)
    (ent : ∀ j < st.map.mask, j ≠ i →
      mF.read (.ptr hb (st.map.mask + 9 + 8 * j) 0) i32 = m.read (.ptr hb (st.map.mask + 9 + 8 * j) 0) i32 ∧
      mF.read (.ptr hb (st.map.mask + 9 + 8 * j + 4) 0) i32 = m.read (.ptr hb (st.map.mask + 9 + 8 * j + 4) 0) i32) :
    ∃ st', MapAt mF pb off g st' ∧ st'.memory = st.memory ∧ st'.map = st.map.erase i empties ∧ st'.size + 1 = st.size := by
  obtain ⟨⟨key, val⟩, hkv⟩ := Option.isSome_iff_exists.mp (hm.inv.2.2.2 i hi hfull)
  obtain ⟨inv', probe'⟩ := TbcDs.MapM.erase_inv hm.inv h7 hm.probe hi hcond
  obtain ⟨-, uniq'⟩ := TbcDs.MapM.erase_holds hm.unique hi hfull hkv empties
  have fc := TbcDs.MapM.set_fullCount hi (if empties then .empty else .removed) none
  have ec := TbcDs.MapM.set_emptyCount hi (if empties then .empty else .removed) none
  have hne : st.map.control i ≠ .empty := fun e => by rw [e] at hfull; cases hfull
  have hcount := hm.count
  refine ⟨MapState.mk (st.map.erase i empties) (st.size - 1) (st.growth + (if empties then 1 else 0)) st.memory,
    ⟨opb, by rw [spb]; exact hm.fits, hm.apart, hm.global.same sg gl, by rw [r0]; exact hm.memory, hm.memoryPtr,
      by rw [r24]; exact hm.mask, r32, r40, inv', probe', uniq', ?_, ?_, ?_, ?_⟩, rfl, rfl, ?_⟩
  · intro j hj b hb'
    simp only [TbcDs.MapM.erase, TbcDs.MapM.set] at hb'
    split at hb'
    · cases empties <;> cases hb'
    · exact hm.bits j hj b hb'
  · intro j hj k' v' he
    simp only [TbcDs.MapM.erase, TbcDs.MapM.set] at he
    split at he
    · cases he
    · exact hm.keys j hj k' v' he
  · show st.size - 1 = (st.map.erase i empties).fullCount
    simp only [TbcDs.MapM.erase]
    rw [hfull] at fc
    cases empties <;> simp only [Bool.false_eq_true, ↓reduceIte, Ctrl.isFull] at fc ⊢ <;> omega
  · refine Or.inr ⟨h7, ?_, hpd, hb, hbpb, hbg, by rw [r8]; exact rctl, by rw [r16]; exact rent,
      ⟨ohb, khb, shb, fun j hj => ?_, fun j hj k' v' he => ?_⟩⟩
    · show st.growth + (if empties then 1 else 0) + 1 ≤ (st.map.erase i empties).emptyCount
      simp only [TbcDs.MapM.erase]
      have e1 : (st.map.control i == Ctrl.empty) = false := by simp [hne]
      rw [e1] at ec
      cases empties
      · have e2 : (Ctrl.removed == Ctrl.empty) = false := rfl
        simp only [Bool.false_eq_true, ↓reduceIte, e2] at ec ⊢; omega
      · have e2 : (Ctrl.empty == Ctrl.empty) = true := rfl
        simp only [Bool.false_eq_true, ↓reduceIte, e2] at ec ⊢; omega
    · show mF.read (.ptr hb (0 + j) 0) i8 = some (.int (ctrlByte ((st.map.erase i empties).control j)))
      rw [ctl j hj]
      simp only [TbcDs.MapM.erase, TbcDs.MapM.set]
      split
      · cases empties <;> rfl
      · exact sto.ctrl j hj
    · simp only [TbcDs.MapM.erase, TbcDs.MapM.set] at he
      split at he
      · cases he
      · rename_i e
        show mF.read (.ptr hb (st.map.mask + 9 + 8 * j) 0) i32 = _ ∧ mF.read (.ptr hb (st.map.mask + 9 + 8 * j + 4) 0) i32 = _
        rw [(ent j hj e).1, (ent j hj e).2]; exact sto.entries j hj k' v' he
  · have : 1 ≤ st.size := by
      rw [hfull] at fc
      cases empties <;> simp only [Bool.false_eq_true, ↓reduceIte, Ctrl.isFull] at fc <;> omega
    show st.size - 1 + 1 = st.size; omega

set_option maxHeartbeats 4000000 in
/-- Blocks 2 and 3 of `erase`: the slot's byte set to empty (`++growth_left_`) or removed, as `empties`
says, after `--size_`; then the return. -/
private theorem erase_tail {orc : Oracle} {m mX : Mem} {kk : Nat} {L : List Nat} {pb off g hb i : Nat} {st : MapState}
    {vs : List Value} {G : String → Option Nat} (e : Bool)
    (S : FS eraseFn [(.ptr pb off 0, 48)] (Storage m pb off) m mX L)
    (h0 : Has eraseFn mX L 0 (.ptr pb off 0)) (h1 : Has eraseFn mX L 1 (.int (i : Int)))
    (hm : MapAt m pb off g st) (fresh : m.Fresh) (h7 : 7 ≤ st.map.mask)
    (hroom : st.growth + 1 ≤ st.map.emptyCount) (hpd : 9 * (st.map.mask + 1) ≤ ptrdiffMax) (hbpb : hb ≠ pb)
    (hbg : hb ≠ g) (rctl : m.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0))
    (rent : m.read (.ptr pb (off + 16) 0) .ptr = some (.ptr hb (st.map.mask + 9) 0)) (sto : StorageAt m hb st.map)
    (hi : i < st.map.mask) (hfull : (st.map.control i).isFull = true)
    (hcond : e = true → st.map.mask = 7 ∨ st.map.EraseEmpties i)
    (opb : mX.Own pb) (spb : (mX.blocks pb).size = (m.blocks pb).size)
    (rpb : ∀ off' ty', off' + ty'.width ≤ off + 32 ∨ off + 40 ≤ off' →
      mX.read (.ptr pb off' 0) ty' = m.read (.ptr pb off' 0) ty')
    (r32 : mX.read (.ptr pb (off + 32) 0) u64 = some (.int ((st.size - 1 : Nat) : Int)))
    (ohb : mX.Own hb) (khb : (mX.blocks hb).kind = .heap) (zhb : (mX.blocks hb).size = 9 * (st.map.mask + 1))
    (rhb : ∀ j ty, j + ty.width ≤ st.map.mask + 9 + 8 * i ∨ st.map.mask + 9 + 8 * i + 8 ≤ j →
      mX.read (.ptr hb j 0) ty = m.read (.ptr hb j 0) ty)
    (sg : Same m mX g) (hG : G = m.globals) :
    Fin program orc (St mX kk (F eraseFn L (if e then 2 else 3) 0))
      (fun r mF => mF.globals = G → ErasePost pb off g st i m vs r mF ∧
        ∀ hb', Storage mF pb off hb' → Storage m pb off hb') := by
  have plt : pb < m.next := own_lt hm.own fresh
  have hblt : hb < m.next := own_lt sto.own fresh
  have glt : g < m.next := own_lt hm.global.2.1 fresh
  have hM60 : st.map.mask < 2 ^ 60 := by simp [ptrdiffMax] at hpd; omega
  have hst : Storage m pb off hb := ⟨⟨_, hm.mask, by omega⟩, rctl⟩
  have hgl : st.growth < 2 ^ 64 := read_u64 hm.growth
  have hge : st.growth ≤ st.map.mask := by
    have := countBelow_le (fun j => st.map.control j == .empty) st.map.mask
    have : st.map.emptyCount ≤ st.map.mask := this
    omega
  cases e with
  | true =>
    show Fin program orc (St mX kk (F eraseFn L 2 0)) _
    obtain ⟨n1, st1, S1, -, obx, K1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := kk) (b := 2) (i := 0) (x := 30)
      S rfl rfl
    refine Fin.step st1 ?_
    obtain ⟨n2, st2, S2, -, sly, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 2) (i := 1) (x := 31)
      (ty := .ptr) S1 rfl rfl
    refine Fin.step st2 ?_
    have obx := obx.tr K2 (by decide)
    obtain ⟨n3, st3, S3, -, hy, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 2) (i := 2) S2 rfl sly
      (rv_addr obx.1) rfl
    refine Fin.step st3 ?_
    have obx := obx.tr K3 (by decide)
    have T : Rd m.next mX n3 := ((Rd.of_low lo1).trans (Rd.of_low lo2)).trans (Rd.of_low lo3)
    have KA := (K1.trans K2).trans K3
    have cx := (S3.lt obx.1).1
    obtain ⟨n4, kk4, R4, S4, post4, obx, K4, -, -, L4⟩ := s_call_obj (P := program) (o := orc) (k := kk) (b := 2)
      (i := 3) S3 rfl (ops_cons hy.op (ops_cons (h0.tr KA (by decide)).op ops_nil)) ffind_controlMut
      (controlMut_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) st.map.mask)
      ⟨S3.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite obx.2.2.1.root 0,
        fun _ _ _ e => by cases e; have := obx.2.2.2; omega, ((T pb plt id).1 opb).1,
        by rw [((T pb plt id).1 opb).2, spb]; exact hm.fits,
        by rw [(T pb plt id).2.1, rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))]; exact rctl,
        by rw [(T pb plt id).2.1, rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask,
        by show st.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hb, 0, rfl, ((T hb hblt id).1 ohb).1.1⟩,
        fun _ _ _ e => by cases e; omega⟩
      obx view_post
    refine R4.fin ?_
    have spx : Sp n4 _ (.ptr hb 0 0) (st.map.mask + 8) := ⟨post4.1, post4.2.1⟩
    have T := T.trans L4
    have ohb4 := (T hb hblt id).1 ohb
    obtain ⟨n5, kk5, R5, S5, pc, wc, K5⟩ := s_call_w (P := program) (o := orc) (k := kk4) (b := 2) (i := 4)
      (p := .ptr hb 0 0) (n := st.map.mask + 8) (xs := []) S4 rfl
      (ops_cons (op_at (off := 0) (hy.tr K4 (by decide)) rfl obx.2.2.1 spx.1)
        (ops_cons (op_at (off := 8) (hy.tr K4 (by decide)) rfl obx.2.2.1 spx.2)
        (ops_cons (h1.tr (KA.trans K4) (by decide)).op (ops_cons rfl ops_nil)))) ffind_setControl
      (setControl_correct hb 0 st.map.mask i (-128))
      ⟨S4.inv.fresh, by rw [show ((st.map.mask + 8 : Nat) : Int) = (st.map.mask : Int) + 8 by omega], hm.inv.1, h7, hM60, hi, by decide, by decide,
        TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ohb4.1.root 0, by rw [ohb4.2, zhb]; omega⟩
      (fun r m'' hp => by
        cases r with
        | ret w => cases w with
          | none => exact ⟨rfl, hp.2.2.2⟩
          | some _ => exact hp.elim
        | trap => exact hp.elim
        | unwind _ => exact hp.elim)
      (fun qb qo qt e _ => by cases e; exact hst)
      (fun y c _ hc qb qo qt e => by cases e; have := (S4.lt hc).1; omega)
    refine R5.fin ?_
    obtain ⟨pc1, pc2, pc3, -⟩ := pc
    have hn4 := S4.inv.next
    have LS : Lw m.next (· = hb) n4 n5 := Lw.of_keeps wc.keeps hn4 fun qb qo qt e _ => by cases e; rfl
    have ohb5 := wc.keeps.own hb (by omega) ohb4.1
    obtain ⟨n6, st6, S6, K6, lo6, -⟩ := s_dead' (P := program) (o := orc) (k := kk5) (b := 2) (i := 5) (x := 30) S5 rfl
      (obx.tr K5 (by decide)).1
    refine Fin.step st6 ?_
    have spb6 : Same mX _ pb := ((T pb plt id).trans (LS pb plt fun e => hbpb e.symm)).trans (Same.of_eq (lo6 pb plt))
    have hbR : ∀ j ty, n6.read (.ptr hb j 0) ty = n5.read (.ptr hb j 0) ty := fun j ty =>
      read_of_block_eq (lo6 hb hblt) j 0 ty
    obtain ⟨n7, st7, S7, -, r40, rother, opb7, spb7, K7, oth7⟩ := s_store_rs (P := program) (o := orc) (k := kk5)
      (b := 2) (i := 6) (off := 40) (n := 48) S6 rfl (h0.tr (((KA.trans K4).trans K5).trans K6) (by decide)) rfl
      (spb6.1 opb).1 plt (by rw [(spb6.1 opb).2, spb]; have := hm.fits; rw [u64_w]; omega) (List.mem_singleton_self _)
      (by rw [u64_w]; omega)
      (rvalue_binop' (int_of_operand (op_at (h0.tr (((KA.trans K4).trans K5).trans K6) (by decide)) rfl (spb6.1 opb).1
        (by rw [spb6.2.1, rpb (off + 40) u64 (Or.inr (by omega))]; exact hm.growth))) (int_const 1)
        (TbcHeap.Lowered.VecInt.add_eval (b := 1) hgl (by decide) (by omega))) (adm64 (by omega))
    refine Fin.step st7 ?_
    refine Fin.step (s_goto (b := 2) (i := 7) rfl) ?_
    refine Fin.step (step_ret_none' (fr := F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0) rfl) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S7.inv.release (fr := F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0) rfl
    refine Fin.done (r := .ret none) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := n7) (fr := F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0) S7.inv.above lt
    have pbF : ∀ off' ty', off' + ty'.width ≤ off + 40 → (n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).read (.ptr pb off' 0) ty' =
        mX.read (.ptr pb off' 0) ty' := fun off' ty' d => by
      rw [read_of_block_eq (RL pb plt), rother off' ty' (Or.inl (by rw [u64_w] at *; omega)), spb6.2.1]
    have ehb : ∀ j ty, (n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).read (.ptr hb j 0) ty = n5.read (.ptr hb j 0) ty := fun j ty => by
      rw [read_of_block_eq (RL hb hblt), read_of_block_eq (oth7 hb hbpb), hbR]
    have opbF := Mem.Own.of_block_eq (RL pb plt) opb7
    have spbF : ((n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).blocks pb).size = (m.blocks pb).size := by
      rw [RL pb plt, spb7, (spb6.1 opb).2, spb]
    have r40F : (n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).read (.ptr pb (off + 40) 0) u64 =
        some (.int ((st.growth + (if true then 1 else 0) : Nat) : Int)) := by
      rw [read_of_block_eq (RL pb plt)]; exact r40
    have sgF : Same mX (n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)) g :=
      ((((T g glt id).trans (LS g glt hbg.symm)).trans (Same.of_eq (lo6 g glt))).trans
        (Same.of_eq (oth7 g fun e => hm.apart e.symm))).trans (Same.of_eq (RL g glt))
    have ohbF : (n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).Own hb :=
      Mem.Own.of_block_eq (RL hb hblt) (Mem.Own.of_block_eq (oth7 hb hbpb) (Mem.Own.of_block_eq (lo6 hb hblt) ohb5))
    have khbF : ((n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).blocks hb).kind = .heap := by
      rw [RL hb hblt, oth7 hb hbpb, lo6 hb hblt, wc.keeps.kind hb (by omega), (T hb hblt id).2.2.1, khb]
    have zhbF : ((n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)).blocks hb).size = 9 * (st.map.mask + 1) := by
      rw [RL hb hblt, oth7 hb hbpb, lo6 hb hblt, (wc.keeps.root hb _ (by omega) ohb4.1.root).2.1, ohb4.2, zhb]
    obtain ⟨st', hmF, hmem, hmap, hsz⟩ := erase_mapAt (mF := n7.release (F eraseFn ((L.set 30 mX.next).set 31 n1.next) 4 0)) (empties := true) hm h7 hroom
      hpd hbpb hbg rctl rent sto hi hfull hcond opbF spbF
      (by rw [pbF off .ptr (by rw [ptr_w]; omega), rpb off .ptr (Or.inl (by rw [ptr_w]; omega))])
      (by rw [pbF (off + 8) .ptr (by rw [ptr_w]; omega), rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))])
      (by rw [pbF (off + 16) .ptr (by rw [ptr_w]; omega), rpb (off + 16) .ptr (Or.inl (by rw [ptr_w]; omega))])
      (by rw [pbF (off + 24) u64 (by rw [u64_w]; omega), rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega))])
      (by rw [pbF (off + 32) u64 (by rw [u64_w]; omega)]; exact r32) r40F (sg.trans sgF) (gl.trans hG)
      ohbF khbF zhbF
      (fun j hj => by
        rw [ehb (0 + j) i8]
        by_cases e1 : j = i
        · subst e1; rw [if_pos (Or.inl rfl)]; exact pc1
        · by_cases e2 : i < 7 ∧ j = st.map.mask + 1 + i
          · rw [if_pos (Or.inr e2)]
            have : 0 + mirror st.map.mask i = 0 + j := by simp only [mirror, if_pos e2.1]; omega
            rw [← this]; exact pc2
          · rw [if_neg (fun h => h.elim e1 e2), pc3 (0 + j) 0 i8 (by rw [i8_w]; omega)
              (by unfold mirror; split <;> rw [i8_w] <;> omega), (T hb hblt id).2.1, rhb _ _ (Or.inl (by rw [i8_w]; omega))])
      (fun j hj ne => by
        have d : j + 1 ≤ i ∨ i + 1 ≤ j := by omega
        refine ⟨?_, ?_⟩
        · rw [ehb, pc3 _ 0 i32 (by rw [i32_w]; omega) (by unfold mirror; split <;> rw [i32_w] <;> omega),
            (T hb hblt id).2.1, rhb _ _ (by rw [i32_w]; omega)]
        · rw [ehb, pc3 _ 0 i32 (by rw [i32_w]; omega) (by unfold mirror; split <;> rw [i32_w] <;> omega),
            (T hb hblt id).2.1, rhb _ _ (by rw [i32_w]; omega)])
    refine ⟨⟨st', true, hmF, hmem, hmap, hsz, ⟨kF, freshF, deadF, nextF, ?_⟩⟩, ?_⟩
    all_goals rintro hb' ⟨⟨M', rM, pM⟩, r8'⟩
    all_goals refine ⟨⟨M', ?_, pM⟩, ?_⟩
    all_goals first
      | rw [← rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega)), ← pbF (off + 24) u64 (by rw [u64_w]; omega)]; exact rM
      | rw [← rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega)), ← pbF (off + 8) .ptr (by rw [ptr_w]; omega)]; exact r8'
  | false =>
    show Fin program orc (St mX kk (F eraseFn L 3 0)) _
    obtain ⟨n1, st1, S1, -, obx, K1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := kk) (b := 3) (i := 0) (x := 32)
      S rfl rfl
    refine Fin.step st1 ?_
    obtain ⟨n2, st2, S2, -, sly, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 3) (i := 1) (x := 33)
      (ty := .ptr) S1 rfl rfl
    refine Fin.step st2 ?_
    have obx := obx.tr K2 (by decide)
    obtain ⟨n3, st3, S3, -, hy, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 3) (i := 2) S2 rfl sly
      (rv_addr obx.1) rfl
    refine Fin.step st3 ?_
    have obx := obx.tr K3 (by decide)
    have T : Rd m.next mX n3 := ((Rd.of_low lo1).trans (Rd.of_low lo2)).trans (Rd.of_low lo3)
    have KA := (K1.trans K2).trans K3
    have cx := (S3.lt obx.1).1
    obtain ⟨n4, kk4, R4, S4, post4, obx, K4, -, -, L4⟩ := s_call_obj (P := program) (o := orc) (k := kk) (b := 3)
      (i := 3) S3 rfl (ops_cons hy.op (ops_cons (h0.tr KA (by decide)).op ops_nil)) ffind_controlMut
      (controlMut_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) st.map.mask)
      ⟨S3.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite obx.2.2.1.root 0,
        fun _ _ _ e => by cases e; have := obx.2.2.2; omega, ((T pb plt id).1 opb).1,
        by rw [((T pb plt id).1 opb).2, spb]; exact hm.fits,
        by rw [(T pb plt id).2.1, rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))]; exact rctl,
        by rw [(T pb plt id).2.1, rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask,
        by show st.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hb, 0, rfl, ((T hb hblt id).1 ohb).1.1⟩,
        fun _ _ _ e => by cases e; omega⟩
      obx view_post
    refine R4.fin ?_
    have spx : Sp n4 _ (.ptr hb 0 0) (st.map.mask + 8) := ⟨post4.1, post4.2.1⟩
    have T := T.trans L4
    have ohb4 := (T hb hblt id).1 ohb
    obtain ⟨n5, kk5, R5, S5, pc, wc, K5⟩ := s_call_w (P := program) (o := orc) (k := kk4) (b := 3) (i := 4)
      (p := .ptr hb 0 0) (n := st.map.mask + 8) (xs := []) S4 rfl
      (ops_cons (op_at (off := 0) (hy.tr K4 (by decide)) rfl obx.2.2.1 spx.1)
        (ops_cons (op_at (off := 8) (hy.tr K4 (by decide)) rfl obx.2.2.1 spx.2)
        (ops_cons (h1.tr (KA.trans K4) (by decide)).op (ops_cons rfl ops_nil)))) ffind_setControl
      (setControl_correct hb 0 st.map.mask i (-2))
      ⟨S4.inv.fresh, by rw [show ((st.map.mask + 8 : Nat) : Int) = (st.map.mask : Int) + 8 by omega], hm.inv.1, h7, hM60, hi, by decide, by decide,
        TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ohb4.1.root 0, by rw [ohb4.2, zhb]; omega⟩
      (fun r m'' hp => by
        cases r with
        | ret w => cases w with
          | none => exact ⟨rfl, hp.2.2.2⟩
          | some _ => exact hp.elim
        | trap => exact hp.elim
        | unwind _ => exact hp.elim)
      (fun qb qo qt e _ => by cases e; exact hst)
      (fun y c _ hc qb qo qt e => by cases e; have := (S4.lt hc).1; omega)
    refine R5.fin ?_
    obtain ⟨pc1, pc2, pc3, -⟩ := pc
    have hn4 := S4.inv.next
    have LS : Lw m.next (· = hb) n4 n5 := Lw.of_keeps wc.keeps hn4 fun qb qo qt e _ => by cases e; rfl
    have ohb5 := wc.keeps.own hb (by omega) ohb4.1
    obtain ⟨n6, st6, S6, K6, lo6, -⟩ := s_dead' (P := program) (o := orc) (k := kk5) (b := 3) (i := 5) (x := 32) S5 rfl
      (obx.tr K5 (by decide)).1
    refine Fin.step st6 ?_
    have spb6 : Same mX _ pb := ((T pb plt id).trans (LS pb plt fun e => hbpb e.symm)).trans (Same.of_eq (lo6 pb plt))
    have hbR : ∀ j ty, n6.read (.ptr hb j 0) ty = n5.read (.ptr hb j 0) ty := fun j ty =>
      read_of_block_eq (lo6 hb hblt) j 0 ty
    refine Fin.step (s_goto (b := 3) (i := 6) rfl) ?_
    refine Fin.step (step_ret_none' (fr := F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0) rfl) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S6.inv.release (fr := F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0) rfl
    refine Fin.done (r := .ret none) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := n6) (fr := F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0) S6.inv.above lt
    have pbF : ∀ off' ty', (n6.release (F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0)).read (.ptr pb off' 0) ty' = mX.read (.ptr pb off' 0) ty' :=
      fun off' ty' => by rw [read_of_block_eq (RL pb plt), spb6.2.1]
    have ehb : ∀ j ty, (n6.release (F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0)).read (.ptr hb j 0) ty = n5.read (.ptr hb j 0) ty := fun j ty => by
      rw [read_of_block_eq (RL hb hblt), hbR]
    have sgF : Same mX (n6.release (F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0)) g :=
      (((T g glt id).trans (LS g glt hbg.symm)).trans (Same.of_eq (lo6 g glt))).trans (Same.of_eq (RL g glt))
    obtain ⟨st', hmF, hmem, hmap, hsz⟩ := erase_mapAt (mF := n6.release (F eraseFn ((L.set 32 mX.next).set 33 n1.next) 4 0)) (empties := false) hm h7 hroom
      hpd hbpb hbg rctl rent sto hi hfull hcond (Mem.Own.of_block_eq (RL pb plt) (spb6.1 opb).1)
      (by rw [RL pb plt, (spb6.1 opb).2, spb])
      (by rw [pbF, rpb off .ptr (Or.inl (by rw [ptr_w]; omega))])
      (by rw [pbF, rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))])
      (by rw [pbF, rpb (off + 16) .ptr (Or.inl (by rw [ptr_w]; omega))])
      (by rw [pbF, rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega))])
      (by rw [pbF]; exact r32) (by rw [pbF, rpb (off + 40) u64 (Or.inr (by omega))]; simpa using hm.growth)
      (sg.trans sgF) (gl.trans hG)
      (Mem.Own.of_block_eq (RL hb hblt) (Mem.Own.of_block_eq (lo6 hb hblt) (wc.keeps.own hb (by omega) ohb4.1)))
      (by rw [RL hb hblt, lo6 hb hblt, wc.keeps.kind hb (by omega), (T hb hblt id).2.2.1, khb])
      (by rw [RL hb hblt, lo6 hb hblt, (wc.keeps.root hb _ (by omega) ohb4.1.root).2.1, ohb4.2, zhb])
      (fun j hj => by
        rw [ehb (0 + j) i8]
        by_cases e1 : j = i
        · subst e1; rw [if_pos (Or.inl rfl)]; exact pc1
        · by_cases e2 : i < 7 ∧ j = st.map.mask + 1 + i
          · rw [if_pos (Or.inr e2)]
            have : 0 + mirror st.map.mask i = 0 + j := by simp only [mirror, if_pos e2.1]; omega
            rw [← this]; exact pc2
          · rw [if_neg (fun h => h.elim e1 e2), pc3 (0 + j) 0 i8 (by rw [i8_w]; omega)
              (by unfold mirror; split <;> rw [i8_w] <;> omega), (T hb hblt id).2.1, rhb _ _ (Or.inl (by rw [i8_w]; omega))])
      (fun j hj ne => by
        have d : j + 1 ≤ i ∨ i + 1 ≤ j := by omega
        refine ⟨?_, ?_⟩
        · rw [ehb, pc3 _ 0 i32 (by rw [i32_w]; omega) (by unfold mirror; split <;> rw [i32_w] <;> omega),
            (T hb hblt id).2.1, rhb _ _ (by rw [i32_w]; omega)]
        · rw [ehb, pc3 _ 0 i32 (by rw [i32_w]; omega) (by unfold mirror; split <;> rw [i32_w] <;> omega),
            (T hb hblt id).2.1, rhb _ _ (by rw [i32_w]; omega)])
    refine ⟨⟨st', false, hmF, hmem, hmap, hsz, ⟨kF, freshF, deadF, nextF, ?_⟩⟩, ?_⟩
    all_goals rintro hb' ⟨⟨M', rM, pM⟩, r8'⟩
    all_goals refine ⟨⟨M', ?_, pM⟩, ?_⟩
    all_goals first
      | rw [← rpb (off + 24) u64 (Or.inl (by rw [u64_w]; omega)), ← pbF]; exact rM
      | rw [← rpb (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega)), ← pbF]; exact r8'

private theorem ffind_grow : program.find growFn.name = some growFn := LocateProof.find_of_index 39 rfl (by decide +kernel)

/-- `grow`'s triple, with the storage it returns allocated by the call: from `m.next` on. -/
private def GrowFresh (pb off g : Nat) (st : MapState) (m : Mem) (vs : List Value) (r : Outcome) (m' : Mem) : Prop :=
  GrowPost pb off g st m vs r m' ∧ ∀ hb, r = .ret none → Storage m' pb off hb → m.next ≤ hb

/-- What a `KeepsOut` leaves of a block apart from its objects and not owned. -/
private theorem Same.of_keepsOut {N : Nat} {m m' : Mem} {rs : List (Value × Nat)} {own : Nat → Prop} {c : Nat}
    (k : KeepsOut N m m' rs own) (lt : c < N) (no : ¬own c) (ap : ∀ r ∈ rs, Apart r.1 c) : Same m m' c :=
  ⟨fun o => ⟨k.owned c lt no o, (k.root c _ lt no o.root).2.1⟩,
   fun off t ty => k.read c off t ty lt no fun r hr pb poff pt e => Or.inl (ap r hr pb poff pt e), k.kind c lt,
   fun off t h => k.can c off t lt no ap h⟩

private theorem Storage.fwd {m m' : Mem} {pb off hb : Nat} (hs : Storage m pb off hb) (sp : Same m m' pb) :
    Storage m' pb off hb := by
  obtain ⟨⟨M, rM, pM⟩, r8⟩ := hs
  exact ⟨⟨M, by rw [sp.2.1]; exact rM, pM⟩, by rw [sp.2.1]; exact r8⟩

/-- What keeps every block a frame's locals may be in keeps the locals. -/
private theorem FS.keep {fn : Func} {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m m' : Mem} {L : List Nat}
    (S : FS fn rs own m0 m L) (h : ∀ c, m0.next ≤ c → c < m.next → Same m m' c) : Keep m m' L L [] :=
  fun _ _ => ⟨rfl, fun c hc => h c (S.lt hc).1 (S.lt hc).2⟩

/-- A frame that only loaded, after a call that grew the `Map` into storage `hb` it allocated: from the
memory after the call, a frame entered at the caller's `m.next`, with `hb` alive beside its locals. -/
private theorem FSX.of_grow {fn : Func} {own : Nat → Prop} {m m4 m5 : Mem} {L : List Nat} {pb off hb : Nat}
    (S : FS fn [] (fun _ => False) m m4 L) (GF : GrowFrame m4 m5 pb off)
    (r8 : m5.read (.ptr pb (off + 8) 0) .ptr = some (.ptr hb 0 0)) (le : m4.next ≤ hb) (lt : hb < m5.next) :
    FSX [hb] fn [(.ptr pb off 0, 48)] own { m5 with next := m.next } m5 L := by
  have hn := S.inv.next
  have gn := GF.next
  refine ⟨⟨GF.fresh, fun c lec al => ?_, KeepsOut.of_eq fun _ _ => rfl, by show m.next ≤ m5.next; omega,
    fun c hc => ?_, fun c hc => ?_⟩, S.dist, S.len, fun c hc hl => ?_⟩
  · change m.next ≤ c at lec
    by_cases lt4 : c < m4.next
    · have al4 : (m4.blocks c).alive = true := by
        cases h : (m4.blocks c).alive
        · rw [GF.keeps.dead c lt4 h] at al; cases al
        · rfl
      exact List.mem_append_right _ (S.inv.conf c lec al4)
    · have r8' := (GF.only c (by omega) al).2
      rw [r8] at r8'; cases r8'; simp
  · change m.next ≤ c
    rcases List.mem_append.1 hc with h | h
    · simp at h; omega
    · exact S.inv.above c h
  · rcases List.mem_append.1 hc with h | h
    · simp at h; omega
    · have := S.inv.below c h; omega
  · simp at hc; have := S.inv.below c hl; omega

set_option maxHeartbeats 2000000 in
/-- `add` without room: `grow`, then `add` with room in the storage `grow` allocated; or `grow`'s
exception, the `Map` as it was. -/
private theorem add_grow_strong
    (grow : ∀ pb off g st, TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowFresh pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)))
    (pb off g : Nat) (st : MapState) (kp vp : Value) (k v : Int) :
    TripleO program addFn (fun m vs => AddPre pb off g st kp vp k v m vs ∧ st.growth = 0)
      (fun o m vs r m' => (AddPost pb off g st k v m vs r m' ∧
        ∀ hb, r = .ret none → Storage m' pb off hb → m.next ≤ hb) ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs kk ⟨⟨fresh, hvs, hm, hk, hv, absent, rk, rv, ck, cv, ap⟩, hgr⟩
  subst hvs
  obtain ⟨kb, ko, kt, rfl⟩ := ck.ptr
  obtain ⟨vb, vo, vt, rfl⟩ := cv.ptr
  obtain ⟨akp, akg, aklt, akh⟩ := ap _ (List.mem_cons_self ..) kb ko kt rfl
  obtain ⟨avp, avg, avlt, avh⟩ := ap _ (by simp) vb vo vt rfl
  have plt : pb < m.next := own_lt hm.own fresh
  have glt : g < m.next := own_lt hm.global.2.1 fresh
  have hh := hashOf_lt k
  have glt64 : st.growth < 2 ^ 64 := read_u64 hm.growth
  have acc : addFn.accepts [.ptr pb off 0, .int (hashOf k : Int), .ptr kb ko kt, .ptr vb vo vt] = true := by
    simp [Func.accepts, addFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call kk acc]
  change Fin program orc _ (fun r m' => (AddPost pb off g st k v m _ r m' ∧
    ∀ hb, r = .ret none → Storage m' pb off hb → m.next ≤ hb) ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted orc r))
  refine Fin.glob ?_
  show Fin program orc (St _ kk (F addFn _ 0 0)) _
  generalize hvs : [Value.ptr pb off 0, .int (hashOf k : Int), .ptr kb ko kt, .ptr vb vo vt] = vs at *
  -- Up to `grow`, the frame only loads.
  have S0 : FS addFn [] (fun _ => False) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has addFn _ _ 0 (.ptr pb off 0) := has_param (f := addFn) (m := m) (vs := vs) (i := 0) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h1 : Has addFn _ _ 1 (.int (hashOf k : Int)) := has_param (f := addFn) (m := m) (vs := vs) (i := 1) (ty := u64) rfl
    (by rw [← hvs]; rfl) (adm64 hh)
  have h2 : Has addFn _ _ 2 (.ptr kb ko kt) := has_param (f := addFn) (m := m) (vs := vs) (i := 2) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h3 : Has addFn _ _ 3 (.ptr vb vo vt) := has_param (f := addFn) (m := m) (vs := vs) (i := 3) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have LE : Lw m.next (fun _ => False) m (m.allocLocals addFn.locals vs).1 := Lw.of_low fun c lt => enter_low lt
  have gE : (m.allocLocals addFn.locals vs).1.globals = m.globals := g_allocLocals _ _ _
  -- `growth_left_ == 0`: yes.
  obtain ⟨m1, st1, S1, -, sl4, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 4)
    (ty := u64) S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, st2, S2, -, h4, K2, lo2⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 1) S1 rfl sl4
    (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) rfl) rfl
  refine Fin.step st2 ?_
  obtain ⟨m3, st3, S3, -, sl5, K3, lo3⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 2) (x := 5)
    (ty := .int ⟨1, false⟩) S2 rfl rfl
  refine Fin.step st3 ?_
  have LA := ((LE.trans (Lw.of_low lo1)).trans (Lw.of_low lo2)).trans (Lw.of_low lo3)
  have KA := (K1.trans K2).trans K3
  obtain ⟨m4, st4, S4, -, h5, K4, lo4⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 3) S3 rfl sl5
    (rvalue_binop' (int_of_operand (op_at (h0.tr KA (by decide)) rfl ((LA pb plt id).1 hm.own).1
      (by rw [(LA pb plt id).2.1]; exact hm.growth))) (h4.tr K3 (by decide)).int (TbcHeap.Lowered.VecInt.eq_eval glt64
      (b := 0) (by decide))) (by split <;> rfl)
  refine Fin.step st4 ?_
  refine Fin.step (s_branch (b := 0) (i := 4) rfl h5) ?_
  simp only [hgr, ↓reduceIte, show (1 : Int) ≠ 0 by decide]
  have LA := LA.trans (Lw.of_low lo4)
  have KA := KA.trans K4
  have gl4 : m4.globals = m.globals :=
    (step_glob st4).trans ((step_glob st3).trans ((step_glob st2).trans ((step_glob st1).trans gE)))
  have hm4 := hm.lw fresh LA id id (fun _ _ => id) gl4
  have spb4 := LA pb plt id
  have hn4 := S4.inv.next
  have h0A := h0.tr KA (by decide)
  -- `grow()`.
  obtain ⟨n, out, m5, ⟨⟨hpost, hnew⟩, granted⟩, ha⟩ := call_rule_oracle (o := orc) (s := St m4 kk (F addFn _ 1 0)) (grow pb off g st)
    rfl rfl rfl (ops_cons h0A.op ops_nil) ffind_grow ⟨⟨S4.inv.fresh, rfl, hm4⟩, hgr⟩
  cases out with
  | trap => exact hpost.elim
  | unwind e =>
    -- Its exception leaves `add` too, which only loaded.
    obtain ⟨he, -, ld⟩ := hpost
    have hs := ha.unwind_eq
    rw [unwindInto_out rfl] at hs
    obtain ⟨kF, freshF, deadF, nextF⟩ :=
      (S4.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next).release (fr := F addFn _ 1 0) rfl
    have ldF : Loads m (m5.release (F addFn _ 1 0)) := Loads.of_all kF.all freshF nextF deadF
    refine ⟨n, .unwind e, by rw [hs]; exact ⟨rfl, rfl⟩, ?_⟩
    rw [hs]
    intro gl
    exact ⟨⟨⟨hgr, he, hm.lw fresh (Lw.of_loads ldF (Nat.le_refl _)) id id (fun _ _ => id) (gl.trans gE), ldF⟩,
      fun _ h => by cases h⟩, granted⟩
  | ret rv =>
  cases rv with
  | some _ => exact hpost.elim
  | none =>
  obtain ⟨st', hm5, hmem', hsz', hgr', hhold', GF⟩ := hpost
  obtain ⟨k5, e5⟩ := ha.ret_ex
  have gl5 : m5.globals = m4.globals := Reach.glob ⟨n, e5⟩
  rcases hm5.storage with ⟨-, h0', -⟩ | ⟨h7', -, -, hb', -, -, rctl', -, sto'⟩
  · omega
  have hst' : Storage m5 pb off hb' := ⟨⟨_, hm5.mask, by omega⟩, rctl'⟩
  have hbn : m4.next ≤ hb' := hnew hb' rfl hst'
  -- What `grow` keeps: every block below its frame but the `Map`'s and its old storage.
  have SG : ∀ c, c < m4.next → c ≠ pb → ¬ Storage m pb off c → Same m4 m5 c := fun c lt ne ns =>
    Same.of_keepsOut GF.keeps lt (fun hs => ns (hs.same spb4)) fun r hr => by
      rw [List.mem_singleton] at hr; subst hr; intro _ _ _ e; cases e; exact ne
  have KG := S4.keep fun c le lt => SG c lt (by omega) fun hs => by have := hm.storage_lt fresh hs; omega
  -- From block 2 on, a frame entered at `m.next` with the new storage alive beside its locals.
  have S5 := FSX.of_grow (own := Storage m pb off) S4 GF rctl' hbn (own_lt sto'.own GF.fresh)
  refine (Reach.trans ⟨n, e5⟩ (Reach.one (s_resume_none (b := 1) (i := 0) rfl))).fin ?_
  refine Fin.step (s_goto (b := 1) (i := 1) rfl) ?_
  have skb : Same m m5 kb := (LA kb aklt id).trans (SG kb (by omega) akp fun hs => akh kb hs rfl)
  have svb : Same m m5 vb := (LA vb avlt id).trans (SG vb (by omega) avp fun hs => avh vb hs rfl)
  refine (add_b2 (orc := orc) S5 (h0A.tr KG (by decide)) ((h1.tr KA (by decide)).tr KG (by decide))
    ((h2.tr KA (by decide)).tr KG (by decide)) ((h3.tr KA (by decide)).tr KG (by decide)) hm5 hgr' rctl' hk hv
    (fun w h => absent w ((hhold' k w).1 h)) (by rw [skb.2.1]; exact rk) (by rw [svb.2.1]; exact rv)
    (skb.2.2.2 _ _ ck) (svb.2.2.2 _ _ cv) ⟨akp, by omega, aklt⟩ ⟨avp, by omega, avlt⟩
    plt glt (Or.inr (List.mem_singleton_self _))
    (fun lt => absurd lt (by show ¬ hb' < m.next; omega)) (gE.trans (gl5.trans gl4).symm)).mono ?_
  rintro r mF post gl
  obtain ⟨rfl, ⟨st'', hmF, hmem'', hsz'', hhold''⟩, kT, freshT, deadT, nextT, stoT⟩ := post gl
  have kM : KeepsOut m.next m5 { m5 with next := m.next } [(.ptr pb off 0, 48)] (Storage m pb off) :=
    KeepsOut.of_eq fun _ _ => rfl
  have kT' : KeepsOut m.next m5 mF [(.ptr pb off 0, 48)] (Storage m pb off) := kM.trans kT
  have kA : KeepsOut m.next m m4 [(.ptr pb off 0, 48)] (Storage m pb off) :=
    S4.inv.keeps.weaken (fun r hr => by cases hr) fun _ h => h.elim
  have kG : KeepsOut m.next m4 m5 [(.ptr pb off 0, 48)] (Storage m pb off) :=
    (GF.keeps.mono hn4).weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b hs => hs.same spb4
  refine ⟨⟨⟨st'', hmF, hmem''.trans hmem', by rw [hsz'', hsz'],
    fun k' w => (hhold'' k' w).trans (or_congr Iff.rfl (hhold' k' w)), fun h => absurd h (by omega),
    fun _ => ⟨(kA.trans kG).trans kT', fun hb hs => kT'.dead hb (hm.storage_lt fresh hs) (GF.freed hb (hs.fwd spb4)),
      fun b le al => ?_, fun hb hs => by rw [(stoT hb).1 hs]; omega, freshT, nextT⟩⟩,
    fun hb _ hs => by rw [(stoT hb).1 hs]; omega⟩, fun _ _ _ e => by cases e⟩
  by_cases e : b = hb'
  · subst e; exact (stoT b).2 rfl
  · rw [deadT b le (by simp [e])] at al; cases al

/-- `add`, given that `grow` returns storage it allocated. -/
private theorem add_core_fresh
    (grow : ∀ pb off g st, TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowFresh pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)))
    (pb off g : Nat) (st : MapState) (kp vp : Value) (k v : Int) :
    Triple program addFn (AddPre pb off g st kp vp k v) (AddPost pb off g st k v) := fun o m vs k' h => by
  rcases Nat.eq_zero_or_pos st.growth with h0 | h0
  · obtain ⟨n, r, e, p⟩ := add_grow_strong grow pb off g st kp vp k v o m vs k' ⟨h, h0⟩; exact ⟨n, r, e, p.1.1⟩
  · obtain ⟨n, r, e, p⟩ := add_room_strong pb off g st kp vp k v o m vs k' ⟨h, h0⟩; exact ⟨n, r, e, p.1⟩

/-- `GrowPost` does not say that the storage `grow` returns is a block it allocated, from the call's
`m.next` on: an old block of the caller's that reads as the new table would satisfy it. Without that,
`add`'s writes into the storage could change a block of its caller's, which `GrowFrame.keeps` forbids. -/
private theorem grow_fresh
    (grow : ∀ pb off g st, TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowPost pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r))) :
    ∀ pb off g st, TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowFresh pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro pb off g st o m vs k h
  obtain ⟨n, r, e, p, gr⟩ := grow pb off g st o m vs k h
  refine ⟨n, r, e, ⟨p, fun hb hr hs => ?_⟩, gr⟩
  subst hr
  obtain ⟨st', -, -, -, -, -, GF⟩ := p
  exact GF.new hb hs

theorem add_core (grow : ∀ pb off g st, TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowPost pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)))
    (pb off g : Nat) (st : MapState) (kp vp : Value) (k v : Int) :
    Triple program addFn (AddPre pb off g st kp vp k v) (AddPost pb off g st k v) :=
  add_core_fresh (grow_fresh grow) pb off g st kp vp k v

theorem add_room_correct (pb off g : Nat) (st : MapState) (kp vp : Value) (k v : Int) :
    Triple program addFn (fun m vs => AddPre pb off g st kp vp k v m vs ∧ 0 < st.growth) (AddPost pb off g st k v) :=
  fun o m vs k' h => let ⟨n, r, e, p⟩ := add_room_strong pb off g st kp vp k v o m vs k' h; ⟨n, r, e, p.1⟩

/-! ## `insert` -/

private theorem ne64 {a b : Int} (ha : 0 ≤ a ∧ a < 2 ^ 64) (hb : 0 ≤ b ∧ b < 2 ^ 64) :
    TbcCore.BinOp.eval .ne ⟨64, false⟩ a b = .ok (if a = b then 0 else 1) := by
  have e1 : (⟨64, false⟩ : IntTy).wrap a = a := by
    simp only [IntTy.wrap, Bool.false_eq_true, ite_false]; exact Int.emod_eq_of_lt ha.1 (by omega)
  have e2 : (⟨64, false⟩ : IntTy).wrap b = b := by
    simp only [IntTy.wrap, Bool.false_eq_true, ite_false]; exact Int.emod_eq_of_lt hb.1 (by omega)
  simp only [TbcCore.BinOp.eval, e1, e2]

private theorem op_addr {m : Mem} {fn : Func} {L : List Nat} {b i x c : Nat} (h : L[x]? = some c) :
    m.operand (F fn L b i) (.addr x) = .ok (m, .ptr c 0 0) := by
  simp [Mem.operand, h, Res.ofOption]

private theorem ffind_hashOf : program.find hashOfFn.name = some hashOfFn :=
  LocateProof.find_of_index 21 rfl (by decide +kernel)
private theorem ffind_locate : program.find locateFn.name = some locateFn :=
  LocateProof.find_of_index 36 rfl (by decide +kernel)
private theorem ffind_add : program.find addFn.name = some addFn := LocateProof.find_of_index 38 rfl (by decide +kernel)

private theorem i32_adm {k : Int} (h : IntOk k) : (i32 : MemTy).admits (.int k) = true := by
  unfold IntOk at h; simp [MemTy.admits, IntTy.holds]; omega

/-- The return of a frame that only loaded, after a call that may grow the `Map` below it: what
`GrowFrame` says of the call, it says of the frame's whole run. -/
private theorem FS.grow_release {fn : Func} {m0 m1 m2 : Mem} {L : List Nat} {pb off : Nat} {fr : Frame}
    (S : FS fn [] (fun _ => False) m0 m1 L) (GF : GrowFrame m1 m2 pb off) (plt : pb < m0.next)
    (sto : ∀ hb, Storage m0 pb off hb → hb < m0.next) (spb : Same m0 m1 pb) (e : fr.locals = L) :
    GrowFrame m0 (m2.release fr) pb off := by
  subst e
  have RL := fun c (lt : c < m0.next) => release_low (m := m2) (fr := fr) S.inv.above lt
  refine ⟨((S.inv.keeps.weaken (fun r hr => by cases hr) (fun _ h => h.elim)).trans
      ((GF.keeps.mono S.inv.next).weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b hs => hs.same spb)).trans
      (KeepsOut.of_eq fun b lt => RL b lt), fun hb hs => by rw [RL hb (sto hb hs)]; exact GF.freed hb (hs.fwd spb),
    fun b le al => ?_, fun hb hs => by have := GF.new hb (hs.same (Same.of_eq (RL pb plt))); have := S.inv.next; omega,
    GF.fresh.release _, by rw [Mem.release_next]; have := S.inv.next; have := GF.next; omega⟩
  by_cases hl : b ∈ fr.locals
  · rw [Mem.release_local _ _ hl] at al; cases al
  · rw [Mem.release_other _ _ hl] at al
    by_cases lt : b < m1.next
    · have al1 : (m1.blocks b).alive = true := by
        cases h : (m1.blocks b).alive
        · rw [GF.keeps.dead b lt h] at al; cases al
        · rfl
      exact absurd (S.inv.conf b le al1) hl
    · exact (GF.only b (by omega) al).fwd (Same.of_eq (RL pb plt))

set_option maxHeartbeats 1000000 in
/-- `insert`, given what `add` does without room. -/
private theorem insert_gen (pb off g : Nat) (st : MapState) (k v : Int)
    (addG : st.growth = 0 → (∀ w, ¬ st.map.Holds k w) → ∀ kp vp, TripleO program addFn
      (fun m vs => AddPre pb off g st kp vp k v m vs ∧ st.growth = 0)
      (fun o m vs r m' => (AddPost pb off g st k v m vs r m' ∧ ∀ hb, r = .ret none → Storage m' pb off hb → m.next ≤ hb) ∧
        (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r))) :
    TripleO program insertFn (InsertAnyPre pb off g st k v)
      (fun o m vs r m' => InsertPost pb off g st k v m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) := by
  intro orc m vs kk ⟨⟨fresh, hvs, hm⟩, hk, hv⟩
  subst hvs
  have acc : insertFn.accepts [.ptr pb off 0, .int k, .int v] = true := by
    unfold IntOk at hk hv; simp [Func.accepts, insertFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call kk acc]
  change Fin program orc _ (fun r m' => InsertPost pb off g st k v m _ r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted orc r))
  refine Fin.glob ?_
  show Fin program orc (St _ kk (F insertFn _ 0 0)) _
  generalize hvs : [Value.ptr pb off 0, .int k, .int v] = vs at *
  have S0 : FS insertFn [] (fun _ => False) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has insertFn _ _ 0 (.ptr pb off 0) := has_param (f := insertFn) (m := m) (vs := vs) (i := 0) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h1 : Has insertFn _ _ 1 (.int k) := has_param (f := insertFn) (m := m) (vs := vs) (i := 1) (ty := i32) rfl
    (by rw [← hvs]; rfl) (i32_adm hk)
  have h2 : Has insertFn _ _ 2 (.int v) := has_param (f := insertFn) (m := m) (vs := vs) (i := 2) (ty := i32) rfl
    (by rw [← hvs]; rfl) (i32_adm hv)
  have LE : Lw m.next (fun _ => False) m (m.allocLocals insertFn.locals vs).1 := Lw.of_low fun c lt => enter_low lt
  have gE : (m.allocLocals insertFn.locals vs).1.globals = m.globals := g_allocLocals _ _ _
  have plt := own_lt hm.own fresh
  -- `hash = hashOf(key)`, `index = locate(key, hash)`.
  obtain ⟨m1, st1, S1, -, sl3, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 3)
    (ty := u64) S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, kk2, R2, S2, h3, K2, L2, -⟩ := s_callv (P := program) (o := orc) (k := kk) (b := 0) (i := 1) (x := 3)
    S1 rfl (ops_cons (h1.tr K1 (by decide)).op ops_nil) ffind_hashOf (hashOf_correct k hk) ⟨S1.inv.fresh, rfl⟩
    ret_loads sl3 (adm64 (hashOf_lt k))
  refine R2.fin ?_
  obtain ⟨m3, st3, S3, -, sl4, K3, lo3⟩ := s_live_val (P := program) (o := orc) (k := kk2) (b := 0) (i := 2) (x := 4)
    (ty := u64) S2 rfl rfl
  refine Fin.step st3 ?_
  have LA := ((LE.trans (Lw.of_low lo1)).trans L2).trans (Lw.of_low lo3)
  have gl3 : m3.globals = m.globals := (step_glob st3).trans ((Reach.glob R2).trans ((step_glob st1).trans gE))
  have hm3 := hm.lw fresh LA id id (fun _ _ => id) gl3
  have KA := (K1.trans K2).trans K3
  obtain ⟨U, m4, kk4, ⟨r, rfl, hr⟩, R4, S4, h4, K4, -, -, L4⟩ :=
    s_callq (P := program) (o := orc) (k := kk2) (b := 0) (i := 3) (x := 4) (ty := u64)
    (Q := fun U => ∃ r : Int, U = .int r ∧ ((r = 2 ^ 64 - 1 ∧ ∀ w, ¬ st.map.Holds k w) ∨
      ∃ i : Nat, ∃ w, r = i ∧ i < st.map.mask ∧ (st.map.control i).isFull = true ∧ st.map.entries i = some (k, w))) S3 rfl
    (ops_cons (h0.tr KA (by decide)).op (ops_cons (h1.tr KA (by decide)).op (ops_cons (h3.tr K3 (by decide)).op ops_nil)))
    ffind_locate (locate_correct pb off g st k hk) ⟨S3.inv.fresh, rfl, hm3⟩
    (fun r m' hp => by
      cases r with
      | ret w => cases w with
        | some w => cases w with
          | int r =>
            obtain ⟨ld, -, res⟩ := hp
            refine ⟨_, rfl, ?_, ⟨r, rfl, res⟩, ld⟩
            have := hm.locMaskLt
            rcases res with ⟨e, -⟩ | ⟨i, w, e, hi, -⟩ <;> subst e <;> simp [MemTy.admits, IntTy.holds] <;> omega
          | _ => exact hp.elim
        | none => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) sl4
  refine R4.fin ?_
  have hrr : 0 ≤ r ∧ r < 2 ^ 64 := by
    have := hm.locMaskLt
    rcases hr with ⟨e, -⟩ | ⟨i, w, e, hi, -⟩ <;> subst e <;> omega
  obtain ⟨m5, st5, S5, -, sl5, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := kk4) (b := 0) (i := 4) (x := 5)
    (ty := .int ⟨1, false⟩) S4 rfl rfl
  refine Fin.step st5 ?_
  obtain ⟨m6, st6, S6, -, h5, K6, lo6⟩ := s_assign (P := program) (o := orc) (k := kk4) (b := 0) (i := 5) S5 rfl sl5
    (rvalue_binop' (h4.tr K5 (by decide)).int (int_const _) (ne64 hrr (by decide))) (by split <;> rfl)
  refine Fin.step st6 ?_
  refine Fin.step (s_branch (b := 0) (i := 6) rfl h5) ?_
  have LA := ((LA.trans L4).trans (Lw.of_low lo5)).trans (Lw.of_low lo6)
  have gl6 : m6.globals = m.globals := (step_glob st6).trans ((step_glob st5).trans ((Reach.glob R4).trans gl3))
  rcases hr with ⟨rfl, absent⟩ | ⟨i, w, rfl, hi, hfull, hent⟩
  · -- Not there: `add`.
    simp only [show ((2 : Int) ^ 64 - 1 = 18446744073709551615) from by decide, ↓reduceIte]
    have KB := ((KA.trans K4).trans K5).trans K6
    obtain ⟨c1, v1⟩ := (h1.tr KB (by decide)).val' (ty := i32) rfl 2 0
    obtain ⟨c2, v2⟩ := (h2.tr KB (by decide)).val' (ty := i32) rfl 2 0
    have l1 := S6.lt v1.loc.1
    have l2 := S6.lt v2.loc.1
    have hm6 := hm.lw fresh LA id id (fun _ _ => id) gl6
    have spb := LA pb plt id
    have glt := own_lt hm.global.2.1 fresh
    have hops : m6.operands (F insertFn _ 2 0) [.copy (.var 0), .copy (.var 3), .addr 1, .addr 2] =
        .ok (m6, [.ptr pb off 0, .int (hashOf k : Int), .ptr c1 0 0, .ptr c2 0 0]) :=
      ops_cons (h0.tr KB (by decide)).op (ops_cons (h3.tr (((K3.trans K4).trans K5).trans K6) (by decide)).op
        (ops_cons (op_addr v1.loc.1) (ops_cons (op_addr v2.loc.1) ops_nil)))
    have hpre : AddPre pb off g st (.ptr c1 0 0) (.ptr c2 0 0) k v m6 _ :=
      ⟨S6.inv.fresh, rfl, hm6, hk, hv, absent, v1.read, v2.read, v1.own.root.canRead 0, v2.own.root.canRead 0,
        fun q hq b o t e => by
          simp only [List.mem_cons, List.mem_nil_iff, or_false] at hq
          rcases hq with rfl | rfl <;> cases e <;>
            exact ⟨by omega, by omega, by (try dsimp only); omega, fun hb hs => by
              have := hm.storage_lt fresh (hs.same spb); omega⟩⟩
    rcases Nat.eq_zero_or_pos st.growth with hg0 | hroom'
    · -- No room: `add` grows, or throws `grow`'s exception, which leaves `insert` too.
      obtain ⟨n, out, mA, ⟨⟨hpost, hnew⟩, granted⟩, ha⟩ := call_rule_oracle (o := orc) (s := St m6 kk4 (F insertFn _ 2 0))
        (addG hg0 absent (.ptr c1 0 0) (.ptr c2 0 0)) rfl rfl rfl hops ffind_add ⟨hpre, hg0⟩
      cases out with
      | trap => exact hpost.elim
      | unwind e =>
        obtain ⟨-, he, -, ld⟩ := hpost
        have hs := ha.unwind_eq
        rw [unwindInto_out rfl] at hs
        obtain ⟨kF, freshF, deadF, nextF⟩ :=
          (S6.inv.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next).release (fr := F insertFn _ 2 0) rfl
        have ldF : Loads m (mA.release (F insertFn _ 2 0)) := Loads.of_all kF.all freshF nextF deadF
        refine ⟨n, .unwind e, by rw [hs]; exact ⟨rfl, rfl⟩, ?_⟩
        rw [hs]
        intro gl
        exact ⟨⟨hg0, absent, he, hm.lw fresh (Lw.of_loads ldF (Nat.le_refl _)) id id (fun _ _ => id) (gl.trans gE), ldF⟩,
          granted⟩
      | ret rv =>
      cases rv with
      | some _ => exact hpost.elim
      | none =>
      obtain ⟨st', hmA, hmem, hsz, hhold, -, hgf⟩ := hpost
      obtain ⟨kA, eA⟩ := ha.ret_ex
      refine (Reach.trans ⟨n, eA⟩ (Reach.one (s_resume_none (b := 2) (i := 0) rfl))).fin ?_
      refine Fin.step (step_ret' (fr := F insertFn _ 2 1) rfl (operand_const 1)) ?_
      refine Fin.done (r := .ret (some (.int 1))) ⟨rfl, rfl⟩ fun gl => ?_
      have RL := fun c (lt : c < m.next) => release_low (m := mA) (fr := F insertFn _ 2 1) S6.inv.above lt
      have hmF : MapAt (mA.release (F insertFn _ 2 1)) pb off g st' :=
        hmA.same (Same.of_eq (RL pb plt)) (Same.of_eq (RL g glt))
          (fun hb hs => Same.of_eq (Mem.release_other _ _ fun hl => by
            have := hnew hb rfl hs; have := S6.inv.below hb hl; omega)) rfl
      exact ⟨⟨st', hmF, hmem, Or.inr ⟨rfl, absent, hsz, hhold, fun h => absurd h (by omega),
        fun h => S6.grow_release (hgf h) plt (fun hb hs => hm.storage_lt fresh hs) spb rfl⟩⟩, fun _ _ _ e => by cases e⟩
    obtain ⟨n, out, mA, hpost, ha⟩ := call_rule (o := orc) (s := St m6 kk4 (F insertFn _ 2 0))
      (add_room_strong pb off g st (.ptr c1 0 0) (.ptr c2 0 0) k v) rfl rfl rfl hops ffind_add ⟨hpre, hroom'⟩
    cases out with
    | trap => exact hpost.1.elim
    | unwind e => exact absurd hpost.1.1 (by omega)
    | ret rv =>
    cases rv with
    | some _ => exact hpost.1.elim
    | none =>
    obtain ⟨⟨st', hmA, hmem, hsz, hhold, hfr, -⟩, hsto⟩ := hpost
    obtain ⟨kA, eA⟩ := ha.ret_ex
    have fr := hfr hroom'
    have S7 : FS insertFn [(.ptr pb off 0, 48)] (Storage m pb off) m mA _ :=
      ⟨(S6.inv.weaken (fun r hr => by cases hr) (fun _ h => h.elim)).call
        (fr.keeps.weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) fun b hb => hb.same spb) fr.dead fr.fresh fr.next,
        S6.dist, S6.len⟩
    refine (Reach.trans ⟨n, eA⟩ (Reach.one (s_resume_none (b := 2) (i := 0) rfl))).fin ?_
    refine Fin.step (step_ret' (fr := F insertFn _ 2 1) rfl (operand_const 1)) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S7.inv.release (fr := F insertFn _ 2 1) rfl
    refine Fin.done (r := .ret (some (.int 1))) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := mA) (fr := F insertFn _ 2 1) S7.inv.above lt
    have hmF : MapAt (mA.release (F insertFn _ 2 1)) pb off g st' :=
      hmA.same (Same.of_eq (RL pb plt)) (Same.of_eq (RL g glt))
        (fun hb hs => Same.of_eq (RL hb (hm.storage_lt fresh ((hsto hb hs).same spb)))) rfl
    exact ⟨⟨st', hmF, hmem, Or.inr ⟨rfl, absent, hsz, hhold, fun _ => ⟨kF, freshF, deadF, nextF,
      fun hb hs => (hsto hb (hs.same (Same.of_eq (RL pb plt)))).same spb⟩, fun h => absurd h (by omega)⟩⟩,
      fun _ _ _ e => by cases e⟩
  · -- There: false.
    have hne : ((i : Nat) : Int) ≠ 18446744073709551615 := by have := hm.locMaskLt; omega
    simp only [hne, ↓reduceIte]
    refine Fin.step (step_ret' (fr := F insertFn _ 1 0) rfl (operand_const 0)) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S6.inv.release (fr := F insertFn _ 1 0) rfl
    refine Fin.done (r := .ret (some (.int 0))) ⟨rfl, rfl⟩ fun gl => ?_
    have ld : Loads m (m6.release (F insertFn _ 1 0)) := Loads.of_all kF.all freshF nextF deadF
    exact ⟨⟨st, hm.lw fresh (Lw.of_loads ld (Nat.le_refl _)) id id (fun _ _ => id) (gl.trans gE), rfl,
      Or.inl ⟨rfl, ⟨w, i, hi, hfull, hent⟩, rfl, ld⟩⟩, fun _ _ _ e => by cases e⟩

theorem insert_room_correct (pb off g : Nat) (st : MapState) (k v : Int) :
    Triple program insertFn (InsertPre pb off g st k v) (InsertPost pb off g st k v) :=
  fun orc m vs kk ⟨hp, hk, hv, hroom⟩ => by
    obtain ⟨n, r, e, p, -⟩ := insert_gen pb off g st k v (fun h0 ha => absurd hroom (by
      rintro (h | ⟨w, hw⟩)
      · omega
      · exact ha w hw)) orc m vs kk ⟨hp, hk, hv⟩
    exact ⟨n, r, e, p⟩

theorem insert_core (grow : ∀ pb off g st, TripleO program growFn (GrowPre pb off g st)
      (fun o m vs r m' => GrowPost pb off g st m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)))
    (pb off g : Nat) (st : MapState) (k v : Int) :
    TripleO program insertFn (InsertAnyPre pb off g st k v)
      (fun o m vs r m' => InsertPost pb off g st k v m vs r m' ∧ (18 * (st.map.mask + 1) ≤ ptrdiffMax → Granted o r)) :=
  insert_gen pb off g st k v fun _ _ kp vp => add_grow_strong (grow_fresh grow) pb off g st kp vp k v

/-- A word of a group of control bytes that loads, and `matchEmpty` of it. -/
private theorem loadPost_ok {n : Nat} {x : Nat → Int} {m : Mem} {vs : List Value} (hn : 8 ≤ n) :
    ∀ r m', LoadPost n x m vs r m' → r = .ret (some (.int (word8 x))) ∧ Loads m m'
  | .ret (some _), _, h => by obtain ⟨-, rfl, ld⟩ := h; exact ⟨rfl, ld⟩
  | .ret none, _, h => h.elim
  | .trap, _, h => absurd h.1 (by omega)
  | .unwind _, _, h => h.elim

private theorem subspanPost_ok {r : Value} {b o n i : Nat} {m : Mem} {vs : List Value} (hi : i ≤ n) :
    ∀ out m', SubspanPost r b o n i m vs out m' → out = .ret none ∧ Writes m m' r 16
  | .ret none, _, h => ⟨rfl, h.2.2.2⟩
  | .ret (some _), _, h => h.elim
  | .trap, _, h => absurd h.1 (by omega)
  | .unwind _, _, h => h.elim

set_option maxHeartbeats 8000000 in
/-- `erase`, and the storage it leaves is the one it had. -/
private theorem erase_strong (pb off g : Nat) (st : MapState) (i : Nat) :
    Triple program eraseFn (ErasePre pb off g st i)
      (fun m vs r m' => ErasePost pb off g st i m vs r m' ∧ ∀ hb, Storage m' pb off hb → Storage m pb off hb) := by
  intro orc m vs kk ⟨⟨fresh, hvs, hm⟩, hi, hfull⟩
  subst hvs
  rcases hm.storage with ⟨h0, -⟩ | ⟨h7, hroom, hpd, hb, hbpb, hbg, rctl, rent, sto⟩
  · omega
  have hM60 : st.map.mask < 2 ^ 60 := by simp [ptrdiffMax] at hpd; omega
  have hst : Storage m pb off hb := ⟨⟨_, hm.mask, by omega⟩, rctl⟩
  have plt := own_lt hm.own fresh
  have hblt := own_lt sto.own fresh
  have glt := own_lt hm.global.2.1 fresh
  have hsz := read_u64 hm.size
  have hs1 : 1 ≤ st.size := by rw [hm.count]; exact countBelow_pos_of hfull _ hi
  obtain ⟨⟨ek, ev⟩, hkv⟩ := Option.isSome_iff_exists.mp (hm.inv.2.2.2 i hi hfull)
  have re := sto.entries i hi ek ev hkv
  have bits' : ∀ o, o ≤ st.map.mask → ∀ r < 8, ∀ b, st.map.control (o + r) = .full b → b < 128 :=
    fun o ho r hr b hb' => hm.bits _ (by omega) b hb'
  have acc : eraseFn.accepts [.ptr pb off 0, .int (i : Int)] = true := by
    simp [Func.accepts, eraseFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call kk acc]
  change Fin program orc _ (fun r m' => ErasePost pb off g st i m _ r m' ∧ ∀ hb, Storage m' pb off hb → Storage m pb off hb)
  refine Fin.glob ?_
  show Fin program orc (St _ kk (F eraseFn _ 0 0)) _
  generalize hvs : [Value.ptr pb off 0, .int (i : Int)] = vs at *
  have S0 : FS eraseFn [(.ptr pb off 0, 48)] (Storage m pb off) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has eraseFn _ _ 0 (.ptr pb off 0) := has_param (f := eraseFn) (m := m) (vs := vs) (i := 0) (ty := .ptr) rfl
    (by rw [← hvs]; rfl) rfl
  have h1 : Has eraseFn _ _ 1 (.int (i : Int)) := has_param (f := eraseFn) (m := m) (vs := vs) (i := 1) (ty := u64) rfl
    (by rw [← hvs]; rfl) (adm64 (by omega))
  have LE : Lw m.next (fun _ => False) m (m.allocLocals eraseFn.locals vs).1 := Lw.of_low fun c lt => enter_low lt
  have gE : (m.allocLocals eraseFn.locals vs).1.globals = m.globals := g_allocLocals _ _ _
  -- `destroy_at(entriesMut()[index])`.
  obtain ⟨m1, st1, S1, -, ob2, K1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 2)
    S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, st2, S2, -, sl3, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 1) (x := 3)
    (ty := .ptr) S1 rfl rfl
  refine Fin.step st2 ?_
  have ob2 := ob2.tr K2 (by decide)
  obtain ⟨m3, st3, S3, -, h3, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 2) S2 rfl sl3
    (rv_addr ob2.1) rfl
  refine Fin.step st3 ?_
  have ob2 := ob2.tr K3 (by decide)
  have LA := ((LE.trans (Lw.of_low lo1)).trans (Lw.of_low lo2)).trans (Lw.of_low lo3)
  have KA := (K1.trans K2).trans K3
  have c2 := (S3.lt ob2.1).1
  obtain ⟨m4, kk4, R4, S4, post4, ob2, K4, -, -, L4⟩ := s_call_obj (P := program) (o := orc) (k := kk) (b := 0) (i := 3)
    S3 rfl (ops_cons h3.op (ops_cons (h0.tr KA (by decide)).op ops_nil)) ffind_entriesMut
    (entriesMut_correct (.ptr _ 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
    ⟨S3.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob2.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob2.2.2.2; omega, ((LA pb plt id).1 hm.own).1,
      by rw [((LA pb plt id).1 hm.own).2]; exact hm.fits, by rw [(LA pb plt id).2.1]; exact rent,
      by rw [(LA pb plt id).2.1]; exact hm.mask, by show st.map.mask < 2 ^ 64; omega,
      Or.inr ⟨hb, _, rfl, ((LA hb hblt id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
    ob2 view_post
  refine R4.fin ?_
  have sp2 : Sp m4 _ (.ptr hb (st.map.mask + 9) 0) st.map.mask := ⟨post4.1, post4.2.1⟩
  have LA := LA.trans L4
  obtain ⟨m5, st5, S5, -, sl4, K5, lo5⟩ := s_live_val (P := program) (o := orc) (k := kk4) (b := 0) (i := 4) (x := 4)
    (ty := .ptr) S4 rfl rfl
  refine Fin.step st5 ?_
  have LA := LA.trans (Lw.of_low lo5)
  obtain ⟨U, m6, kk6, rfl, R6, S6, h4, K6, -, -, L6⟩ :=
    s_callq (P := program) (o := orc) (k := kk4) (b := 0) (i := 5) (x := 4) (ty := .ptr)
    (Q := fun U => U = .ptr hb (st.map.mask + 9 + 8 * i) 0) S5 rfl
    (ops_cons (h3.tr (K4.trans K5) (by decide)).op (ops_cons (h1.tr ((KA.trans K4).trans K5) (by decide)).op ops_nil))
    ffind_indexEntry (indexEntry_correct (.ptr _ 0 0) hb (st.map.mask + 9) 0 st.map.mask i)
    ⟨S5.inv.fresh, rfl, by omega, (ob2.tr K5 (by decide)).2.2.1.root.canRead 0, (sp2.tr K5 (by decide) ob2.1).1,
      (sp2.tr K5 (by decide) ob2.1).2, ((LA hb hblt id).1 sto.own).1.1,
      by rw [((LA hb hblt id).1 sto.own).2, sto.size]; omega⟩
    (fun r m' hp => by
      cases r with
      | ret w => cases w with
        | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨_, rfl, rfl, rfl, ld⟩
        | none => exact hp.elim
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) sl4
  refine R6.fin ?_
  have LA := LA.trans L6
  have ohb6 := (LA hb hblt id).1 sto.own
  obtain ⟨m7, kk7, R7, S7, -, wd, K7⟩ := s_call_w (P := program) (o := orc) (k := kk6) (b := 0) (i := 6)
    (p := .ptr hb (st.map.mask + 9 + 8 * i) 0) (n := 8) (xs := []) S6 rfl (ops_cons h4.op ops_nil) ffind_destroy
    (destroy_correct _)
    ⟨S6.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ohb6.1.root _,
      fun _ _ _ e => by cases e; rw [ohb6.2, sto.size]; omega, ⟨ek, by rw [(LA hb hblt id).2.1]; exact re.1⟩,
      ⟨ev, by rw [Value.shift, (LA hb hblt id).2.1]; exact re.2⟩⟩
    (fun r m'' hp => by
      cases r with
      | ret w => cases w with
        | none => exact ⟨rfl, hp.2.2⟩
        | some _ => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (fun qb qo qt e _ => by cases e; exact hst)
    (fun y c _ hc qb qo qt e => by cases e; have := (S6.lt hc).1; omega)
  refine R7.fin ?_
  have hn6 := S6.inv.next
  have LD : Lw m.next (· = hb) m6 m7 := Lw.of_keeps wd.keeps hn6 fun qb qo qt e _ => by cases e; rfl
  obtain ⟨m8, st8, S8, K8, lo8, -⟩ := s_dead' (P := program) (o := orc) (k := kk7) (b := 0) (i := 7) (x := 2) S7 rfl
    (ob2.tr ((K5.trans K6).trans K7) (by decide)).1
  refine Fin.step st8 ?_
  -- `--size_`.
  have spb8 : Same m m8 pb := ((LA pb plt id).trans (LD pb plt fun e => hbpb e.symm)).trans (Same.of_eq (lo8 pb plt))
  have KB := (((((KA.trans K4).trans K5).trans K6).trans K7).trans K8)
  obtain ⟨mS, stS, SS, -, r32S, rotherS, opbS, spbS, KS, othS⟩ := s_store_rs (P := program) (o := orc) (k := kk7)
    (b := 0) (i := 8) (off := 32) (n := 48) S8 rfl (h0.tr KB (by decide)) rfl (spb8.1 hm.own).1 plt
    (by rw [(spb8.1 hm.own).2]; have := hm.fits; rw [u64_w]; omega) (List.mem_singleton_self _) (by rw [u64_w]; omega)
    (rvalue_binop' (int_of_operand (op_at (h0.tr KB (by decide)) rfl (spb8.1 hm.own).1
      (by rw [spb8.2.1]; exact hm.size))) (int_const 1) (TbcHeap.Lowered.VecInt.sub_eval (b := 1) hsz hs1))
    (adm64 (by omega))
  refine Fin.step stS ?_
  have KB := KB.trans KS
  have rpbS : ∀ off' ty', off' + ty'.width ≤ off + 32 ∨ off + 40 ≤ off' →
      mS.read (.ptr pb off' 0) ty' = m.read (.ptr pb off' 0) ty' := fun off' ty' d => by
    rw [rotherS off' ty' (by rw [u64_w]; omega), spb8.2.1]
  have rhbS : ∀ j ty, j + ty.width ≤ st.map.mask + 9 + 8 * i ∨ st.map.mask + 9 + 8 * i + 8 ≤ j →
      mS.read (.ptr hb j 0) ty = m.read (.ptr hb j 0) ty := fun j ty d => by
    rw [read_of_block_eq (othS hb hbpb), read_of_block_eq (lo8 hb hblt),
      wd.keeps.read hb j 0 ty (by omega) (fun _ _ _ e => by cases e; exact Or.inr d), (LA hb hblt id).2.1]
  have ohbS : mS.Own hb :=
    Mem.Own.of_block_eq (othS hb hbpb) (Mem.Own.of_block_eq (lo8 hb hblt) (wd.keeps.own hb (by omega) ohb6.1))
  have khbS : (mS.blocks hb).kind = .heap := by
    rw [othS hb hbpb, lo8 hb hblt, wd.keeps.kind hb (by omega), (LA hb hblt id).2.2.1, sto.heap]
  have zhbS : (mS.blocks hb).size = 9 * (st.map.mask + 1) := by
    rw [othS hb hbpb, lo8 hb hblt, (wd.keeps.root hb _ (by omega) ohb6.1.root).2.1, ohb6.2, sto.size]
  have sgS : Same m mS g := (((LA g glt id).trans (LD g glt hbg.symm)).trans (Same.of_eq (lo8 g glt))).trans
    (Same.of_eq (othS g fun e => hm.apart e.symm))
  have ctlS : ∀ j < st.map.mask + 8, mS.read (.ptr hb (0 + j) 0) i8 = some (.int (ctrlByte (st.map.control j))) :=
    fun j hj => by rw [rhbS _ _ (Or.inl (by rw [i8_w]; omega))]; exact sto.ctrl j hj
  -- What the rest leaves of the `Map`, from `mS` on: `erase_tail` at block 2 or 3.
  have tail : ∀ (e : Bool) (mX : Mem) (kX : Nat) (LX : List Nat),
      FS eraseFn [(.ptr pb off 0, 48)] (Storage m pb off) m mX LX → Has eraseFn mX LX 0 (.ptr pb off 0) →
      Has eraseFn mX LX 1 (.int (i : Int)) → Lw m.next (fun _ => False) mS mX →
      (e = true → st.map.mask = 7 ∨ st.map.EraseEmpties i) →
      Fin program orc (St mX kX (F eraseFn LX (if e then 2 else 3) 0))
        (fun r mF => mF.globals = (m.allocLocals eraseFn.locals vs).1.globals → ErasePost pb off g st i m vs r mF ∧
          ∀ hb', Storage mF pb off hb' → Storage m pb off hb') :=
    fun e mX kX LX SX h0X h1X LX' hc => erase_tail e SX h0X h1X hm fresh h7 hroom hpd hbpb hbg rctl rent sto hi hfull hc
      ((LX' pb plt id).1 opbS).1 (by rw [((LX' pb plt id).1 opbS).2, spbS, (spb8.1 hm.own).2])
      (fun off' ty' d => by rw [(LX' pb plt id).2.1, rpbS off' ty' d])
      (by rw [(LX' pb plt id).2.1]; exact r32S) ((LX' hb hblt id).1 ohbS).1
      (by rw [(LX' hb hblt id).2.2.1, khbS]) (by rw [((LX' hb hblt id).1 ohbS).2, zhbS])
      (fun j ty d => by rw [(LX' hb hblt id).2.1, rhbS j ty d]) (sgS.trans (LX' g glt id)) gE

  have h0S := h0.tr KB (by decide)
  have h1S := h1.tr KB (by decide)
  have SR := SS
  -- `before = matchEmpty(load(controlView().subspan((index - 8) & mask_)))`.
  obtain ⟨q0, s0, T0, -, sl5, J0, lo0⟩ := s_live_val (P := program) (o := orc) (k := kk7) (b := 0) (i := 9) (x := 5)
    (ty := u64) SR rfl rfl
  refine Fin.step s0 ?_
  have LR : Lw m.next (fun _ => False) mS q0 := Lw.of_low lo0
  have KR := J0
  have SR := T0
  obtain ⟨q1, s1, T1, -, ob6, J1, lo1⟩ := s_live_obj (P := program) (o := orc) (k := kk7) (b := 0) (i := 10) (x := 6)
    SR rfl rfl
  refine Fin.step s1 ?_
  obtain ⟨q2, s2, T2, -, sl7, J2, lo2⟩ := s_live_val (P := program) (o := orc) (k := kk7) (b := 0) (i := 11)
    (x := 7) (ty := .ptr) T1 rfl rfl
  refine Fin.step s2 ?_
  have ob6 := ob6.tr J2 (by decide)
  obtain ⟨q3, s3, T3, -, hp7, J3, lo3⟩ := s_assign (P := program) (o := orc) (k := kk7) (b := 0) (i := 12) T2 rfl
    sl7 (rv_addr ob6.1) rfl
  refine Fin.step s3 ?_
  have ob6 := ob6.tr J3 (by decide)
  obtain ⟨q4, s4, T4, -, ob8, J4, lo4⟩ := s_live_obj (P := program) (o := orc) (k := kk7) (b := 0) (i := 13) (x := 8)
    T3 rfl rfl
  refine Fin.step s4 ?_
  obtain ⟨q5, s5, T5, -, sl9, J5, lo5⟩ := s_live_val (P := program) (o := orc) (k := kk7) (b := 0) (i := 14)
    (x := 9) (ty := .ptr) T4 rfl rfl
  refine Fin.step s5 ?_
  have ob8 := ob8.tr J5 (by decide)
  obtain ⟨q6, s6, T6, -, hp9, J6, lo6⟩ := s_assign (P := program) (o := orc) (k := kk7) (b := 0) (i := 15) T5 rfl
    sl9 (rv_addr ob8.1) rfl
  refine Fin.step s6 ?_
  have ob8 := ob8.tr J6 (by decide)
  have LR := (((((LR.trans (Lw.of_low lo1)).trans (Lw.of_low lo2)).trans (Lw.of_low lo3)).trans (Lw.of_low lo4)).trans
    (Lw.of_low lo5)).trans (Lw.of_low lo6)
  have KR := (((((KR.trans J1).trans J2).trans J3).trans J4).trans J5).trans J6
  have c8 := (T6.lt ob8.1).1
  have c6 := (T6.lt (ob6.tr ((J4.trans J5).trans J6) (by decide)).1).1
  obtain ⟨q7, kq7, R7, T7, post7, ob8, J7, -, -, L7⟩ := s_call_obj (P := program) (o := orc) (k := kk7) (b := 0)
    (i := 16) T6 rfl (ops_cons hp9.op (ops_cons (h0S.tr KR (by decide)).op ops_nil)) ffind_controlView
    (controlView_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨T6.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob8.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob8.2.2.2; omega, ((LR pb plt id).1 opbS).1,
      by rw [((LR pb plt id).1 opbS).2, spbS, (spb8.1 hm.own).2]; exact hm.fits,
      by rw [(LR pb plt id).2.1, rpbS (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))]; exact rctl,
      by rw [(LR pb plt id).2.1, rpbS (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask,
      by show st.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hb, 0, rfl, ((LR hb hblt id).1 ohbS).1.1⟩,
      fun _ _ _ e => by cases e; omega⟩
    ob8 view_post
  refine R7.fin ?_
  have sp8 : Sp q7 _ (.ptr hb 0 0) (st.map.mask + 8) := ⟨post7.1, post7.2.1⟩
  have LR := LR.trans L7
  have KR := KR.trans J7
  obtain ⟨Kp, hKp⟩ := hm.inv.1
  have hKp64 : Kp ≤ 64 := by
    apply Nat.le_of_not_lt
    intro hlt
    have := Nat.pow_le_pow_right (show 0 < 2 by decide) (show 65 ≤ Kp by omega)
    omega
  have hob := before_offset (i := i) hKp hKp64 (by omega) (by omega)
  have hob_le : (i + (st.map.mask + 1) - 8) % (st.map.mask + 1) ≤ st.map.mask := by
    have := Nat.mod_lt (i + (st.map.mask + 1) - 8) (show 0 < st.map.mask + 1 by omega); omega
  obtain ⟨q8, s8, T8, -, sl10, J8, lo8⟩ := s_live_val (P := program) (o := orc) (k := kq7) (b := 0) (i := 17) (x := 10)
    (ty := u64) T7 rfl rfl
  refine Fin.step s8 ?_
  obtain ⟨q9, s9, T9, -, h10, J9, lo9⟩ := s_assign (P := program) (o := orc) (k := kq7) (b := 0) (i := 18) T8 rfl sl10
    (rvalue_binop' (h1S.tr (KR.trans J8) (by decide)).int (int_const 8) (sub8_eval (by omega)))
    (adm64 (Nat.mod_lt _ (by decide)))
  refine Fin.step s9 ?_
  obtain ⟨q10, s10, T10, -, sl11, J10, lo10⟩ := s_live_val (P := program) (o := orc) (k := kq7) (b := 0) (i := 19)
    (x := 11) (ty := u64) T9 rfl rfl
  refine Fin.step s10 ?_
  have LR := ((LR.trans (Lw.of_low lo8)).trans (Lw.of_low lo9)).trans (Lw.of_low lo10)
  have KR := ((KR.trans J8).trans J9).trans J10
  have rmX : q10.read (.ptr pb (off + 24) 0) u64 = some (.int st.map.mask) := by
    rw [(LR pb plt id).2.1, rpbS (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask
  obtain ⟨q11, s11, T11, -, h11, J11, lo11⟩ := s_assign (P := program) (o := orc) (k := kq7) (b := 0) (i := 20) T10 rfl
    sl11 (rvalue_bitop' (h10.tr J10 (by decide)).int (int_of_operand (op_at (h0S.tr KR (by decide)) rfl
      ((LR pb plt id).1 opbS).1 rmX)))
    (by rw [and64 (Nat.mod_lt _ (by decide)) (by omega), hob]; exact adm64 (by omega))
  refine Fin.step s11 ?_
  rw [and64 (Nat.mod_lt _ (by decide)) (by omega), hob] at h11
  have LR := LR.trans (Lw.of_low lo11)
  have KR := KR.trans J11
  have J7_11 := (((J7.trans J8).trans J9).trans J10).trans J11
  have ob6' := ob6.tr ((((J4.trans J5).trans J6).trans J7_11)) (by decide)
  have ob8' := ob8.tr ((((J8.trans J9).trans J10).trans J11)) (by decide)
  have sp8' := sp8.tr ((((J8.trans J9).trans J10).trans J11)) (by decide) ob8.1
  obtain ⟨q12, kq12, R12, T12, post12, ob6, J12, -, -, L12⟩ := s_call_obj (P := program) (o := orc) (k := kq7) (b := 0)
    (i := 21) T11 rfl
    (ops_cons (hp7.tr ((((J4.trans J5).trans J6).trans J7_11)) (by decide)).op
      (ops_cons (hp9.tr J7_11 (by decide)).op (ops_cons h11.op (ops_cons rfl ops_nil)))) ffind_subspan
    (subspan_correct (.ptr _ 0 0) (.ptr _ 0 0) hb 0 (st.map.mask + 8) ((i + (st.map.mask + 1) - 8) % (st.map.mask + 1)))
    ⟨T11.inv.fresh, rfl, by omega, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob6'.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob6'.2.2.2; omega, ob8'.2.2.1.root.canRead 0, sp8'.1, sp8'.2,
      by omega, ((LR hb hblt id).1 ohbS).1.1, by rw [((LR hb hblt id).1 ohbS).2, zhbS]; omega,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact T11.ne ob8'.1 ob6'.1 (by decide)⟩
    ob6' (subspanPost_ok (by omega))
  refine R12.fin ?_
  obtain ⟨-, r12p, r12n, -⟩ := post12
  have sp6 : Sp q12 _ (.ptr hb (0 + (i + (st.map.mask + 1) - 8) % (st.map.mask + 1)) 0)
      (st.map.mask + 8 - (i + (st.map.mask + 1) - 8) % (st.map.mask + 1)) := ⟨r12p, by
    have e : ((st.map.mask + 8 - (i + (st.map.mask + 1) - 8) % (st.map.mask + 1) : Nat) : Int) =
        ((st.map.mask + 8 : Nat) : Int) - (((i + (st.map.mask + 1) - 8) % (st.map.mask + 1) : Nat) : Int) := by omega
    rw [e]; exact r12n⟩
  have LR := LR.trans L12
  have KR := KR.trans J12
  obtain ⟨q13, s13, T13, -, sl12, J13, lo13⟩ := s_live_val (P := program) (o := orc) (k := kq12) (b := 0) (i := 22)
    (x := 12) (ty := u64) T12 rfl rfl
  refine Fin.step s13 ?_
  have LR := LR.trans (Lw.of_low lo13)
  have KR := KR.trans J13
  obtain ⟨q14, kq14, R14, T14, h12, J14, L14, -⟩ := s_callv (P := program) (o := orc) (k := kq12) (b := 0) (i := 23)
    (x := 12) (ty := u64)
    (U := .int (word8 fun r => ctrlByte (st.map.control ((i + (st.map.mask + 1) - 8) % (st.map.mask + 1) + r))))
    T13 rfl
    (ops_cons (op_at (off := 0) (hp7.tr ((((J4.trans J5).trans J6).trans J7_11).trans (J12.trans J13)) (by decide)) rfl
      (ob6.tr J13 (by decide)).2.2.1 (sp6.tr J13 (by decide) ob6.1).1)
      (ops_cons (op_at (off := 8) (hp7.tr ((((J4.trans J5).trans J6).trans J7_11).trans (J12.trans J13)) (by decide)) rfl
        (ob6.tr J13 (by decide)).2.2.1 (sp6.tr J13 (by decide) ob6.1).2) ops_nil)) ffind_load
    (load_correct hb _ _ _)
    ⟨T13.inv.fresh, rfl, by omega, ((LR hb hblt id).1 ohbS).1.1, by rw [((LR hb hblt id).1 ohbS).2, zhbS]; omega,
      ((LR hb hblt id).1 ohbS).1.root.canRead _, fun _ r hr => by
        rw [(LR hb hblt id).2.1, Nat.add_assoc]; exact ctlS _ (by omega)⟩
    (loadPost_ok (by omega)) sl12 (adm64 (word8_lt _))
  refine R14.fin ?_
  have LR := LR.trans L14
  have KR := KR.trans J14
  obtain ⟨q15, s15, T15, -, sl13, J15, lo15⟩ := s_live_val (P := program) (o := orc) (k := kq14) (b := 0) (i := 24)
    (x := 13) (ty := u64) T14 rfl rfl
  refine Fin.step s15 ?_
  have hwb := matchEmptyW_wordOf (fun r => st.map.control ((i + (st.map.mask + 1) - 8) % (st.map.mask + 1) + r))
    (bits' _ hob_le)
  unfold wordOf at hwb
  obtain ⟨q16, kq16, R16, T16, h13, J16, L16, -⟩ := s_callv (P := program) (o := orc) (k := kq14) (b := 0) (i := 25)
    (x := 13) (ty := u64) T15 rfl (ops_cons (h12.tr J15 (by decide)).op ops_nil) ffind_matchEmpty
    (matchEmpty_correct _) ⟨T15.inv.fresh, rfl, word8_lt _⟩ ret_loads sl13 (adm64 (by rw [hwb]; exact maskOf_lt _))
  refine R16.fin ?_
  rw [hwb] at h13
  have LR := ((LR.trans (Lw.of_low lo15)).trans L16)
  have KR := (KR.trans J15).trans J16
  obtain ⟨q17, s17, T17, -, hb5, J17, lo17⟩ := s_assign (P := program) (o := orc) (k := kq16) (b := 0) (i := 26) T16 rfl
    (sl5.tr ((((((((((((J1.trans J2).trans J3).trans J4).trans J5).trans J6).trans J7_11).trans J12).trans J13).trans
      J14).trans J15).trans J16)) (by decide)) h13.op (adm64 (maskOf_lt _))
  refine Fin.step s17 ?_
  obtain ⟨q18, s18, T18, J18, lo18, -⟩ := s_dead' (P := program) (o := orc) (k := kq16) (b := 0) (i := 27) (x := 8) T17
    rfl (ob8'.tr ((((((J12.trans J13).trans J14).trans J15).trans J16).trans J17)) (by decide)).1
  refine Fin.step s18 ?_
  obtain ⟨q19, s19, T19, J19, lo19, -⟩ := s_dead' (P := program) (o := orc) (k := kq16) (b := 0) (i := 28) (x := 6) T18
    rfl (ob6.tr ((((((J13.trans J14).trans J15).trans J16).trans J17).trans J18)) (by decide)).1
  refine Fin.step s19 ?_
  have LR := (((LR.trans (Lw.of_low lo17)).trans (Lw.of_low lo18)).trans (Lw.of_low lo19))
  have KR := (((KR.trans J17).trans J18).trans J19)
  have h5 := (hb5.tr (J18.trans J19) (by decide))
  have SR := T19
  -- `after = matchEmpty(load(controlView().subspan(index)))`.
  obtain ⟨q1, s1, T1, -, sl14, J1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kq16) (b := 0) (i := 29) (x := 14)
    (ty := u64) SR rfl rfl
  refine Fin.step s1 ?_
  obtain ⟨q2, s2, T2, -, ob15, J2, lo2⟩ := s_live_obj (P := program) (o := orc) (k := kq16) (b := 0) (i := 30) (x := 15)
    T1 rfl rfl
  refine Fin.step s2 ?_
  obtain ⟨q3, s3, T3, -, sl16, J3, lo3⟩ := s_live_val (P := program) (o := orc) (k := kq16) (b := 0) (i := 31) (x := 16)
    (ty := .ptr) T2 rfl rfl
  refine Fin.step s3 ?_
  have ob15 := ob15.tr J3 (by decide)
  obtain ⟨q4, s4, T4, -, hp16, J4, lo4⟩ := s_assign (P := program) (o := orc) (k := kq16) (b := 0) (i := 32) T3 rfl sl16
    (rv_addr ob15.1) rfl
  refine Fin.step s4 ?_
  have ob15 := ob15.tr J4 (by decide)
  obtain ⟨q5, s5, T5, -, ob17, J5, lo5⟩ := s_live_obj (P := program) (o := orc) (k := kq16) (b := 0) (i := 33) (x := 17)
    T4 rfl rfl
  refine Fin.step s5 ?_
  obtain ⟨q6, s6, T6, -, sl18, J6, lo6⟩ := s_live_val (P := program) (o := orc) (k := kq16) (b := 0) (i := 34) (x := 18)
    (ty := .ptr) T5 rfl rfl
  refine Fin.step s6 ?_
  have ob17 := ob17.tr J6 (by decide)
  obtain ⟨q7, s7, T7, -, hp18, J7, lo7⟩ := s_assign (P := program) (o := orc) (k := kq16) (b := 0) (i := 35) T6 rfl sl18
    (rv_addr ob17.1) rfl
  refine Fin.step s7 ?_
  have ob17 := ob17.tr J7 (by decide)
  have LR := ((((((LR.trans (Lw.of_low lo1)).trans (Lw.of_low lo2)).trans (Lw.of_low lo3)).trans (Lw.of_low lo4)).trans
    (Lw.of_low lo5)).trans (Lw.of_low lo6)).trans (Lw.of_low lo7)
  have KR := ((((((KR.trans J1).trans J2).trans J3).trans J4).trans J5).trans J6).trans J7
  have c17 := (T7.lt ob17.1).1
  obtain ⟨q8, kq8, R8, T8, post8, ob17, J8, -, -, L8⟩ := s_call_obj (P := program) (o := orc) (k := kq16) (b := 0)
    (i := 36) T7 rfl (ops_cons hp18.op (ops_cons (h0S.tr KR (by decide)).op ops_nil)) ffind_controlView
    (controlView_correct (.ptr _ 0 0) pb off (.ptr hb 0 0) st.map.mask)
    ⟨T7.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob17.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob17.2.2.2; omega, ((LR pb plt id).1 opbS).1,
      by rw [((LR pb plt id).1 opbS).2, spbS, (spb8.1 hm.own).2]; exact hm.fits,
      by rw [(LR pb plt id).2.1, rpbS (off + 8) .ptr (Or.inl (by rw [ptr_w]; omega))]; exact rctl,
      by rw [(LR pb plt id).2.1, rpbS (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask,
      by show st.map.mask + 8 < 2 ^ 64; omega, Or.inr ⟨hb, 0, rfl, ((LR hb hblt id).1 ohbS).1.1⟩,
      fun _ _ _ e => by cases e; omega⟩
    ob17 view_post
  refine R8.fin ?_
  have sp17 : Sp q8 _ (.ptr hb 0 0) (st.map.mask + 8) := ⟨post8.1, post8.2.1⟩
  have LR := LR.trans L8
  have KR := KR.trans J8
  have ob15' := ob15.tr (((J5.trans J6).trans J7).trans J8) (by decide)
  obtain ⟨q9, kq9, R9, T9, post9, ob15, J9, -, -, L9⟩ := s_call_obj (P := program) (o := orc) (k := kq8) (b := 0)
    (i := 37) T8 rfl
    (ops_cons (hp16.tr (((J5.trans J6).trans J7).trans J8) (by decide)).op
      (ops_cons (hp18.tr J8 (by decide)).op (ops_cons (h1S.tr KR (by decide)).op (ops_cons rfl ops_nil)))) ffind_subspan
    (subspan_correct (.ptr _ 0 0) (.ptr _ 0 0) hb 0 (st.map.mask + 8) i)
    ⟨T8.inv.fresh, rfl, by omega, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob15'.2.2.1.root 0,
      fun _ _ _ e => by cases e; have := ob15'.2.2.2; omega, ob17.2.2.1.root.canRead 0, sp17.1, sp17.2,
      by omega, ((LR hb hblt id).1 ohbS).1.1, by rw [((LR hb hblt id).1 ohbS).2, zhbS]; omega,
      fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact T8.ne ob17.1 ob15'.1 (by decide)⟩
    ob15' (subspanPost_ok (by omega))
  refine R9.fin ?_
  obtain ⟨-, r9p, r9n, -⟩ := post9
  have sp15 : Sp q9 _ (.ptr hb (0 + i) 0) (st.map.mask + 8 - i) := ⟨r9p, by
    have e : ((st.map.mask + 8 - i : Nat) : Int) = ((st.map.mask + 8 : Nat) : Int) - (i : Int) := by omega
    rw [e]; exact r9n⟩
  have LR := LR.trans L9
  have KR := KR.trans J9
  obtain ⟨q10, s10, T10, -, sl19, J10, lo10⟩ := s_live_val (P := program) (o := orc) (k := kq9) (b := 0) (i := 38)
    (x := 19) (ty := u64) T9 rfl rfl
  refine Fin.step s10 ?_
  have LR := LR.trans (Lw.of_low lo10)
  have KR := KR.trans J10
  obtain ⟨q11, kq11, R11, T11, h19, J11, L11, -⟩ := s_callv (P := program) (o := orc) (k := kq9) (b := 0) (i := 39)
    (x := 19) (ty := u64) (U := .int (word8 fun r => ctrlByte (st.map.control (i + r)))) T10 rfl
    (ops_cons (op_at (off := 0) (hp16.tr ((((J5.trans J6).trans J7).trans J8).trans (J9.trans J10)) (by decide)) rfl
      (ob15.tr J10 (by decide)).2.2.1 (sp15.tr J10 (by decide) ob15.1).1)
      (ops_cons (op_at (off := 8) (hp16.tr ((((J5.trans J6).trans J7).trans J8).trans (J9.trans J10)) (by decide)) rfl
        (ob15.tr J10 (by decide)).2.2.1 (sp15.tr J10 (by decide) ob15.1).2) ops_nil)) ffind_load
    (load_correct hb _ _ _)
    ⟨T10.inv.fresh, rfl, by omega, ((LR hb hblt id).1 ohbS).1.1, by rw [((LR hb hblt id).1 ohbS).2, zhbS]; omega,
      ((LR hb hblt id).1 ohbS).1.root.canRead _, fun _ r hr => by
        rw [(LR hb hblt id).2.1, Nat.add_assoc]; exact ctlS _ (by omega)⟩
    (loadPost_ok (by omega)) sl19 (adm64 (word8_lt _))
  refine R11.fin ?_
  have LR := LR.trans L11
  have KR := KR.trans J11
  obtain ⟨q12, s12, T12, -, sl20, J12, lo12⟩ := s_live_val (P := program) (o := orc) (k := kq11) (b := 0) (i := 40)
    (x := 20) (ty := u64) T11 rfl rfl
  refine Fin.step s12 ?_
  have hwa := matchEmptyW_wordOf (fun r => st.map.control (i + r)) (bits' i (by omega))
  unfold wordOf at hwa
  obtain ⟨q13, kq13, R13, T13, h20, J13, L13, -⟩ := s_callv (P := program) (o := orc) (k := kq11) (b := 0) (i := 41)
    (x := 20) (ty := u64) T12 rfl (ops_cons (h19.tr J12 (by decide)).op ops_nil) ffind_matchEmpty
    (matchEmpty_correct _) ⟨T12.inv.fresh, rfl, word8_lt _⟩ ret_loads sl20 (adm64 (by rw [hwa]; exact maskOf_lt _))
  refine R13.fin ?_
  rw [hwa] at h20
  have LR := ((LR.trans (Lw.of_low lo12)).trans L13)
  have KR := (KR.trans J12).trans J13
  obtain ⟨q14, s14, T14, -, ha14, J14, lo14⟩ := s_assign (P := program) (o := orc) (k := kq13) (b := 0) (i := 42) T13 rfl
    (sl14.tr ((((((((((((J2.trans J3).trans J4).trans J5).trans J6).trans J7).trans J8).trans J9).trans J10).trans
      J11).trans J12).trans J13)) (by decide)) h20.op (adm64 (maskOf_lt _))
  refine Fin.step s14 ?_
  obtain ⟨q15, s15, T15, J15, lo15, -⟩ := s_dead' (P := program) (o := orc) (k := kq13) (b := 0) (i := 43) (x := 17) T14
    rfl (ob17.tr ((((((J9.trans J10).trans J11).trans J12).trans J13).trans J14)) (by decide)).1
  refine Fin.step s15 ?_
  obtain ⟨q16, s16, T16, J16, lo16, -⟩ := s_dead' (P := program) (o := orc) (k := kq13) (b := 0) (i := 44) (x := 15) T15
    rfl (ob15.tr (((((((J10.trans J11).trans J12).trans J13).trans J14).trans J15))) (by decide)).1
  refine Fin.step s16 ?_
  have LR := (((LR.trans (Lw.of_low lo14)).trans (Lw.of_low lo15)).trans (Lw.of_low lo16))
  have KR := (((KR.trans J14).trans J15).trans J16)
  have h14 := ha14.tr (J15.trans J16) (by decide)
  have h5 := h5.tr (((((((((((((((J1.trans J2).trans J3).trans J4).trans J5).trans J6).trans J7).trans J8).trans J9).trans
    J10).trans J11).trans J12).trans J13).trans J14).trans J15).trans J16) (by decide)
  -- `mask_ < 8`.
  obtain ⟨q17, s17, T17, -, sl21, J17, lo17⟩ := s_live_val (P := program) (o := orc) (k := kq13) (b := 0) (i := 45)
    (x := 21) (ty := .int ⟨1, false⟩) T16 rfl rfl
  refine Fin.step s17 ?_
  have LR := LR.trans (Lw.of_low lo17)
  have KR := KR.trans J17
  obtain ⟨q18, s18, T18, -, h21, J18, lo18⟩ := s_assign (P := program) (o := orc) (k := kq13) (b := 0) (i := 46) T17 rfl
    sl21 (rvalue_binop' (int_of_operand (op_at (h0S.tr KR (by decide)) rfl ((LR pb plt id).1 opbS).1
      (by rw [(LR pb plt id).2.1, rpbS (off + 24) u64 (Or.inl (by rw [u64_w]; omega))]; exact hm.mask))) (int_const 8)
      (TbcHeap.Lowered.VecInt.lt_eval (b := 8) (by omega) (by decide))) (by split <;> rfl)
  refine Fin.step s18 ?_
  refine Fin.step (s_branch (b := 0) (i := 47) rfl h21) ?_
  have LR := LR.trans (Lw.of_low lo18)
  have KR := KR.trans J18
  have h5 := h5.tr (J17.trans J18) (by decide)
  have h14 := h14.tr (J17.trans J18) (by decide)
  by_cases one : st.map.mask < 8
  · -- One group: empty.
    simp only [one, ↓reduceIte]
    exact tail true _ _ _ T18 (h0S.tr KR (by decide)) (h1S.tr KR (by decide)) LR fun _ => Or.inl (by omega)
  simp only [one, ↓reduceIte]
  -- `before != 0`.
  obtain ⟨q19, s19, T19, -, sl22, J19, lo19⟩ := s_live_val (P := program) (o := orc) (k := kq13) (b := 5) (i := 0)
    (x := 22) (ty := u64) T18 rfl rfl
  refine Fin.step s19 ?_
  obtain ⟨q20, s20, T20, -, h22, J20, lo20⟩ := s_assign (P := program) (o := orc) (k := kq13) (b := 5) (i := 1) T19 rfl
    sl22 (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) rfl) rfl
  refine Fin.step s20 ?_
  obtain ⟨q21, s21, T21, -, sl23, J21, lo21⟩ := s_live_val (P := program) (o := orc) (k := kq13) (b := 5) (i := 2)
    (x := 23) (ty := .int ⟨1, false⟩) T20 rfl rfl
  refine Fin.step s21 ?_
  obtain ⟨q22, s22, T22, -, h23, J22, lo22⟩ := s_assign (P := program) (o := orc) (k := kq13) (b := 5) (i := 3) T21 rfl
    sl23 (rvalue_binop' (h5.tr ((J19.trans J20).trans J21) (by decide)).int (h22.tr J21 (by decide)).int
      (TbcHeap.Lowered.VecInt.ne_eval (maskOf_lt _) (by decide))) (by split <;> rfl)
  refine Fin.step s22 ?_
  refine Fin.step (s_branch (b := 5) (i := 4) rfl h23) ?_
  have LR := (((LR.trans (Lw.of_low lo19)).trans (Lw.of_low lo20)).trans (Lw.of_low lo21)).trans (Lw.of_low lo22)
  have KR := (((KR.trans J19).trans J20).trans J21).trans J22
  have h5 := h5.tr (((J19.trans J20).trans J21).trans J22) (by decide)
  have h14 := h14.tr (((J19.trans J20).trans J21).trans J22) (by decide)
  by_cases bz : maskOf (fun r => st.map.control ((i + (st.map.mask + 1) - 8) % (st.map.mask + 1) + r) == .empty) = 0
  · simp only [bz, ↓reduceIte]
    exact tail false _ _ _ T22 (h0S.tr KR (by decide)) (h1S.tr KR (by decide)) LR fun h => by cases h
  simp only [bz, ↓reduceIte]
  -- `after != 0`.
  obtain ⟨q23, s23, T23, -, sl24, J23, lo23⟩ := s_live_val (P := program) (o := orc) (k := kq13) (b := 7) (i := 0)
    (x := 24) (ty := u64) T22 rfl rfl
  refine Fin.step s23 ?_
  obtain ⟨q24, s24, T24, -, h24, J24, lo24⟩ := s_assign (P := program) (o := orc) (k := kq13) (b := 7) (i := 1) T23 rfl
    sl24 (v := .int ((0 : Nat) : Int)) (rvalue_cast_eq (int_const 0) rfl) rfl
  refine Fin.step s24 ?_
  obtain ⟨q25, s25, T25, -, sl25, J25, lo25⟩ := s_live_val (P := program) (o := orc) (k := kq13) (b := 7) (i := 2)
    (x := 25) (ty := .int ⟨1, false⟩) T24 rfl rfl
  refine Fin.step s25 ?_
  obtain ⟨q26, s26, T26, -, h25, J26, lo26⟩ := s_assign (P := program) (o := orc) (k := kq13) (b := 7) (i := 3) T25 rfl
    sl25 (rvalue_binop' (h14.tr ((J23.trans J24).trans J25) (by decide)).int (h24.tr J25 (by decide)).int
      (TbcHeap.Lowered.VecInt.ne_eval (maskOf_lt _) (by decide))) (by split <;> rfl)
  refine Fin.step s26 ?_
  refine Fin.step (s_branch (b := 7) (i := 4) rfl h25) ?_
  have LR := (((LR.trans (Lw.of_low lo23)).trans (Lw.of_low lo24)).trans (Lw.of_low lo25)).trans (Lw.of_low lo26)
  have KR := (((KR.trans J23).trans J24).trans J25).trans J26
  have h5 := h5.tr (((J23.trans J24).trans J25).trans J26) (by decide)
  have h14 := h14.tr (((J23.trans J24).trans J25).trans J26) (by decide)
  by_cases az : maskOf (fun r => st.map.control (i + r) == .empty) = 0
  · simp only [az, ↓reduceIte]
    exact tail false _ _ _ T26 (h0S.tr KR (by decide)) (h1S.tr KR (by decide)) LR fun h => by cases h
  simp only [az, ↓reduceIte]
  -- `lastFromEnd(before) + first(after) < 8`.
  have lb := (lastFromEndW_maskOf _ (maskOf_ne bz)).1
  have fa := (firstW_maskOf _ (maskOf_ne az)).1
  obtain ⟨q27, s27, T27, -, sl26, J27, lo27⟩ := s_live_val (P := program) (o := orc) (k := kq13) (b := 6) (i := 0)
    (x := 26) (ty := u64) T26 rfl rfl
  refine Fin.step s27 ?_
  obtain ⟨q28, kq28, R28, T28, h26, J28, L28, -⟩ := s_callv (P := program) (o := orc) (k := kq13) (b := 6) (i := 1)
    (x := 26) (ty := u64) T27 rfl (ops_cons (h5.tr J27 (by decide)).op ops_nil) ffind_lastFromEnd
    (lastFromEnd_correct _) ⟨T27.inv.fresh, rfl, maskOf_lt _⟩ ret_loads sl26 (adm64 (by omega))
  refine R28.fin ?_
  obtain ⟨q29, s29, T29, -, sl27, J29, lo29⟩ := s_live_val (P := program) (o := orc) (k := kq28) (b := 6) (i := 2)
    (x := 27) (ty := u64) T28 rfl rfl
  refine Fin.step s29 ?_
  obtain ⟨q30, kq30, R30, T30, h27, J30, L30, -⟩ := s_callv (P := program) (o := orc) (k := kq28) (b := 6) (i := 3)
    (x := 27) (ty := u64) T29 rfl (ops_cons (h14.tr ((J27.trans J28).trans J29) (by decide)).op ops_nil) ffind_first
    (first_correct _) ⟨T29.inv.fresh, rfl, maskOf_lt _⟩ ret_loads sl27 (adm64 (by omega))
  refine R30.fin ?_
  obtain ⟨q31, s31, T31, -, sl28, J31, lo31⟩ := s_live_val (P := program) (o := orc) (k := kq30) (b := 6) (i := 4)
    (x := 28) (ty := u64) T30 rfl rfl
  refine Fin.step s31 ?_
  obtain ⟨q32, s32, T32, -, h28, J32, lo32⟩ := s_assign (P := program) (o := orc) (k := kq30) (b := 6) (i := 5) T31 rfl
    sl28 (rvalue_binop' (h26.tr ((J29.trans J30).trans J31) (by decide)).int (h27.tr J31 (by decide)).int
      (TbcHeap.Lowered.VecInt.add_eval (by omega) (by omega) (by omega))) (adm64 (by omega))
  refine Fin.step s32 ?_
  obtain ⟨q33, s33, T33, -, sl29, J33, lo33⟩ := s_live_val (P := program) (o := orc) (k := kq30) (b := 6) (i := 6)
    (x := 29) (ty := .int ⟨1, false⟩) T32 rfl rfl
  refine Fin.step s33 ?_
  obtain ⟨q34, s34, T34, -, h29, J34, lo34⟩ := s_assign (P := program) (o := orc) (k := kq30) (b := 6) (i := 7) T33 rfl
    sl29 (rvalue_binop' (h28.tr J33 (by decide)).int (int_const 8)
      (TbcHeap.Lowered.VecInt.lt_eval (b := 8) (by omega) (by decide))) (by split <;> rfl)
  refine Fin.step s34 ?_
  refine Fin.step (s_branch (b := 6) (i := 8) rfl h29) ?_
  have LR := (((((((LR.trans (Lw.of_low lo27)).trans L28).trans (Lw.of_low lo29)).trans L30).trans (Lw.of_low lo31)).trans
    (Lw.of_low lo32)).trans (Lw.of_low lo33)).trans (Lw.of_low lo34)
  have KR := (((((((KR.trans J27).trans J28).trans J29).trans J30).trans J31).trans J32).trans J33).trans J34
  by_cases close : lastFromEndW (maskOf fun r => st.map.control ((i + (st.map.mask + 1) - 8) % (st.map.mask + 1) + r) ==
      .empty) + firstW (maskOf fun r => st.map.control (i + r) == .empty) < 8
  · simp only [close, ↓reduceIte]
    exact tail true _ _ _ T34 (h0S.tr KR (by decide)) (h1S.tr KR (by decide)) LR fun _ =>
      Or.inr (eraseEmpties_of_test hm.inv h7 hi bz az close)
  · simp only [close, ↓reduceIte]
    exact tail false _ _ _ T34 (h0S.tr KR (by decide)) (h1S.tr KR (by decide)) LR fun h => by cases h

theorem erase_correct (pb off g : Nat) (st : MapState) (i : Nat) :
    Triple program eraseFn (ErasePre pb off g st i) (ErasePost pb off g st i) :=
  fun o m vs k h => let ⟨n, r, e, p⟩ := erase_strong pb off g st i o m vs k h; ⟨n, r, e, p.1⟩

/-! ## `remove` -/

/-- What `Option<int>(int&&)` needs: `this`, writable for its 8 bytes, and an `int` that reads at `q`, in
another block. -/
private def OptSomePre (r q : Value) (y : Int) (m : Mem) (vs : List Value) : Prop :=
  m.Fresh ∧ vs = [r, q] ∧ m.CanWrite r ∧ Fits m r 8 ∧ m.read q i32 = some (.int y) ∧ m.CanRead q ∧
    TbcHeap.Lowered.OptionInt.Disjoint r q

/-- It leaves a full `Option` holding the `int`, and writes nothing else. -/
private def OptSomePost (r : Value) (y : Int) (m : Mem) (_ : List Value) : Outcome → Mem → Prop
  | .ret none, m' => TbcHeap.Lowered.OptionInt.OptMut m' r { cell := some y, full := true } (some y) ∧ Writes m m' r 8
  | _, _ => False

private theorem optSome_correct (r q : Value) (y : Int) :
    Triple program OptionFn_2 (OptSomePre r q y) (OptSomePost r y) := by
  intro orc m vs k ⟨fresh, hvs, w, fits, rq, cq, dj⟩
  subst hvs
  obtain ⟨b, off, t, rfl⟩ := w.canRead.ptr
  obtain ⟨qb, qo, qt, rfl⟩ := cq.ptr
  have hne : b ≠ qb := dj _ _ _ _ _ _ rfl rfl
  have hlt : b < m.next := fresh.lt_of_canRead w.canRead
  have acc : OptionFn_2.accepts [.ptr b off t, .ptr qb qo qt] = true := by simp [Func.accepts, OptionFn_2, MemTy.admits]
  let N := m.next
  let mE := (m.allocLocals OptionFn_2.locals [.ptr b off t, .ptr qb qo qt]).1
  let fr := entry OptionFn_2 m
  have v0 : Val mE fr 0 (N + 0) .ptr (.ptr b off t) := enter_param rfl rfl
  have v1 : Val mE fr 1 (N + 1) .ptr (.ptr qb qo qt) := enter_param rfl rfl
  have qlt : qb < m.next := fresh.lt_of_canRead cq
  have bE : ∀ c, c < N → mE.blocks c = m.blocks c := fun c lt => enter_low lt
  have rqE : mE.read (.ptr qb qo qt) i32 = some (.int y) := by rw [read_of_block_eq (bE qb qlt)]; exact rq
  have cqE : mE.CanRead (.ptr qb qo qt) := canRead_of_block_eq (bE qb qlt) cq
  obtain ⟨m1, hl1, rd1, nx1, can1, oth1⟩ := load_of_read rqE cqE
  have q0 : mE.offset (.ptr qb qo qt) ((0 : Nat) : Int) 1 = .ok (.ptr qb qo qt) := by
    simpa using offset_in (m := mE) (t := qt) 0 (Mem.read_bounds rqE).1 (by have := (Mem.read_bounds rqE).2; omega)
  have op1 : mE.operand fr (.copy (.«at» 1 0 i32)) = .ok (m1, .int y) := operand_at v1.loc v1.own v1.read q0 hl1
  have b1 : m1.blocks b = mE.blocks b := oth1 qb qo qt rfl b hne
  have v0' : Val m1 fr 0 (N + 0) .ptr (.ptr b off t) :=
    v0.of_block_eq (oth1 qb qo qt rfl _ (by have := hlt; intro e; omega))
  have wE : m1.CanWrite (.ptr b off t) := canWrite_of_block_eq (b1.trans (bE b hlt)) w
  have fitsE : off + 8 ≤ (m1.blocks b).size := by rw [b1, bE b hlt]; exact fits b off t rfl
  have off0 : m1.offset (.ptr b off t) ((0 : Nat) : Int) 1 = .ok (.ptr b off t) := by
    simpa using offset_in (m := m1) (t := t) 0 wE.alive (by omega)
  obtain ⟨m2, hs2, w2, rd2, sz2, n2, o2⟩ := store_canWrite wE (ty := i32) (v := .int y) (by rw [i32_w]; omega)
    (by have := (read_holds rq); simp [MemTy.admits]; exact this)
  have step1 : program.step orc { mem := mE, made := k, stack := [fr], status := .running } =
      { mem := m2, made := k, stack := [fr.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign op1 (write_at v0'.loc v0'.own v0'.read off0 hs2))
  have v02 : Val m2 fr.next 0 (N + 0) .ptr (.ptr b off t) := (v0'.of_block_eq (o2 _ (by intro e; omega))).next
  have off4 : m2.offset (.ptr b off t) ((4 : Nat) : Int) 1 = .ok (.ptr b (off + 4) t) :=
    offset_in 4 w2.alive (by rw [sz2]; omega)
  obtain ⟨m3, hs3, w3, rf3, sz3, n3, o3⟩ := store_canWrite (w2.move (off + 4)) (ty := bool) (v := .int 1)
    (by rw [TbcHeap.Lowered.OptionInt.bool_width, sz2]; omega) (by simp [MemTy.admits, TbcCore.IntTy.holds])
  have step2 : program.step orc { mem := m2, made := k, stack := [fr.next], status := .running } =
      { mem := m3, made := k, stack := [fr.next.next], status := .running } :=
    step_stmt rfl (by simp) (exec_assign rvalue_const (write_at v02.loc v02.own v02.read off4 hs3))
  have step3 : program.step orc { mem := m3, made := k, stack := [fr.next.next], status := .running } =
      { mem := m3.release fr.next.next, made := k, stack := [], status := .ret none } :=
    step_ret_none rfl rfl rfl
  have hrun : program.run orc 3 (OptionFn_2.call m [.ptr b off t, .ptr qb qo qt] k) =
      { mem := m3.release fr.next.next, made := k, stack := [], status := .ret none } := by
    rw [enter_call k acc, run_three, step1, step2, step3]
  refine ⟨3, .ret none, by rw [hrun]; exact ⟨rfl, rfl⟩, ?_⟩
  rw [hrun]
  have above : ∀ b' ∈ fr.next.next.locals, N ≤ b' := enter_above
  have rel : ∀ b', b' < N → (m3.release fr.next.next).blocks b' = m3.blocks b' := fun b' lt => release_low above lt
  have fresh3 : m3.Fresh := (((enter_fresh fresh).load hl1).store hs2).store hs3
  have hw := canWrite_of_block_eq (rel b hlt) (w3.move off)
  have k3 : Keeps (m3.next) m2 m3 (.ptr b (off + 4) t) 1 := Keeps.of_store hs3
    (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, Nat.le_of_eq (by rw [TbcHeap.Lowered.OptionInt.bool_width])⟩)
    ⟨_, _, _, rfl⟩
  have rv3 : m3.read (.ptr b off t) i32 = some (.int y) := by
    rw [k3.read b off t i32 (by rw [n3, n2, nx1, enter_next]; omega) (fun _ _ _ e => by cases e; right; left; exact Nat.le_of_eq (by rw [i32_w]))]
    exact rd2
  refine ⟨⟨⟨⟨rfl, rfl⟩, hw.canRead, ?_, fun y' hy => ?_⟩, hw⟩, ⟨?_, hw, fresh3.release _,
    by rw [Mem.release_next, n3, n2, nx1, enter_next]; omega, ?_⟩⟩
  · show (m3.release fr.next.next).read (.ptr b (off + 4) t) bool = some (.int 1)
    rw [read_of_block_eq (rel b hlt)]; exact rf3
  · cases hy; rw [read_of_block_eq (rel b hlt)]; exact rv3
  · exact (((Keeps.of_blocks fun b' lt => enter_low lt).trans (Keeps.of_load hl1)).trans (Keeps.of_store hs2
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, Nat.le_refl _, by rw [i32_w]; omega⟩)
      ⟨_, _, _, rfl⟩)).trans ((Keeps.of_store hs3
      (fun _ _ _ _ _ _ hp hq => by cases hp; cases hq; exact ⟨rfl, by omega, by rw [TbcHeap.Lowered.OptionInt.bool_width]; omega⟩)
      ⟨_, _, _, rfl⟩).trans (Keeps.of_blocks rel))
  · refine Confined.release (Confined.of_fresh fresh3 fun b' le lt => ?_)
    rw [n3, n2, nx1, enter_next] at lt
    simp [fr, entry, Frame.next, List.mem_range'_1]
    omega

/-- A call without a destination that writes the `n` bytes at `p`, one of the objects the frame may change,
apart from its locals. -/
private theorem s_call_rs {P : Program} {o : Oracle} {k : Nat} {rs : List (Value × Nat)} {own : Nat → Prop}
    {m0 m : Mem} {L : List Nat} {fn : Func} {b i : Nat} {g : String} {args : List Operand} {f : Func}
    {vs : List Value} {p : Value} {n : Nat} {pre : Mem → List Value → Prop}
    {post : Mem → List Value → Outcome → Mem → Prop} (S : FS fn rs own m0 m L)
    (hs : (F fn L b i).stmt? = some (.call none g args)) (ev : m.operands (F fn L b i) args = .ok (m, vs))
    (found : P.find g = some f) (spec : Triple P f pre post) (hp : pre m vs)
    {v0 : Option Value} (hpost : ∀ r m', post m vs r m' → r = .ret v0 ∧ Writes m m' p n)
    (mem : ∃ n', (p, n') ∈ rs ∧ n ≤ n') (hap : ∀ y c : Nat, L[y]? = some c → Apart p c) :
    ∃ m' k', Reach P o (St m k (F fn L b i)) (St m' k' (F fn L b (i + 1))) ∧ FS fn rs own m0 m' L ∧
      post m vs (.ret v0) m' ∧ Writes m m' p n ∧ Keep m m' L L [] := by
  obtain ⟨n', r, m1, hp1, ha1⟩ := call_rule (o := o) (s := St m k (F fn L b i)) spec rfl rfl hs ev found hp
  obtain ⟨rfl, w⟩ := hpost _ _ hp1
  obtain ⟨k1, e1⟩ := ha1.ret_ex
  have hn := S.inv.next
  refine ⟨m1, k1, ⟨n' + 1, by rw [run_add, e1]; exact s_resume_none (P := P) (o := o) hs⟩,
    ⟨S.inv.call' (KeepsOut.of_keeps (w.keeps.mono hn) mem) w.keeps.dead w.dead w.fresh w.next, S.dist, S.len⟩, hp1, w,
    fun y _ => ⟨rfl, fun c hc => Same.of_keeps w.keeps (S.lt hc).2 (hap y c hc)⟩⟩

/-- An `Option` across what keeps its block's bytes, what may read it and its root. -/
private theorem OptMut.ko {m m' : Mem} {rb roff nr N : Nat} {o : TbcDs.Opt Int} {x : Option Int}
    {rs : List (Value × Nat)} {own : Nat → Prop} (h : TbcHeap.Lowered.OptionInt.OptMut m (.ptr rb roff 0) o x)
    (k : KeepsOut N m m' rs own) (lt : rb < N) (no : ¬own rb) (ap : ∀ r ∈ rs, Apart r.1 rb) (root : m.Root rb nr) :
    TbcHeap.Lowered.OptionInt.OptMut m' (.ptr rb roff 0) o x := by
  have rd : ∀ off ty, m'.read (.ptr rb off 0) ty = m.read (.ptr rb off 0) ty := fun off ty =>
    k.read rb off 0 ty lt no fun r hr pb poff pt e => Or.inl (ap r hr pb poff pt e)
  refine ⟨⟨h.opt.rep, k.can rb roff 0 lt no ap h.opt.can, ?_, fun y hy => ?_⟩,
    TbcHeap.Lowered.BoxInt.Mem.Root.canWrite (k.root rb nr lt no root) roff⟩
  · show m'.read (.ptr rb (roff + 4) 0) bool = _
    rw [rd]; exact h.opt.full
  · rw [rd]; exact h.opt.value y hy

private theorem eq64 {a b : Int} (ha : 0 ≤ a ∧ a < 2 ^ 64) (hb : 0 ≤ b ∧ b < 2 ^ 64) :
    TbcCore.BinOp.eval .eq ⟨64, false⟩ a b = .ok (if a = b then 1 else 0) := by
  have e1 : (⟨64, false⟩ : IntTy).wrap a = a := by
    simp only [IntTy.wrap, Bool.false_eq_true, ite_false]; exact Int.emod_eq_of_lt ha.1 (by omega)
  have e2 : (⟨64, false⟩ : IntTy).wrap b = b := by
    simp only [IntTy.wrap, Bool.false_eq_true, ite_false]; exact Int.emod_eq_of_lt hb.1 (by omega)
  simp only [TbcCore.BinOp.eval, e1, e2]

private theorem optCtor_map (r : Value) :
    Triple program OptionFn (TbcHeap.Lowered.VecInt.OptCtorPre r) (TbcHeap.Lowered.VecInt.OptCtorPost r) :=
  TbcHeap.Lowered.VecInt.optCtor_correct program r

private theorem ffind_option : program.find OptionFn.name = some OptionFn :=
  LocateProof.find_of_index 52 rfl (by decide +kernel)
private theorem ffind_optionSome : program.find OptionFn_2.name = some OptionFn_2 :=
  LocateProof.find_of_index 54 rfl (by decide +kernel)
private theorem ffind_rawEntry : program.find rawFn.name = some rawFn := LocateProof.find_of_index 53 rfl (by decide +kernel)
private theorem ffind_erase : program.find eraseFn.name = some eraseFn := LocateProof.find_of_index 26 rfl (by decide +kernel)

set_option maxHeartbeats 8000000 in
theorem remove_correct (r : Value) (pb off g : Nat) (st : MapState) (k : Int) :
    Triple program removeFn (RemovePre r pb off g st k) (RemovePost r pb off g st k) := by
  intro orc m vs kk ⟨fresh, hvs, hm, hk, rb, roff, nr, hr, rroot, rfits, rbp, rbg, rbh⟩
  subst hvs hr
  have plt := own_lt hm.own fresh
  have glt := own_lt hm.global.2.1 fresh
  have rlt : rb < m.next := fresh.lt_of_canRead (rroot.canRead roff)
  have acc : removeFn.accepts [.ptr rb roff 0, .ptr pb off 0, .int k] = true := by
    unfold IntOk at hk; simp [Func.accepts, removeFn, MemTy.admits, IntTy.holds]; omega
  rw [enter_call kk acc]
  refine Fin.glob ?_
  show Fin program orc (St _ kk (F removeFn _ 0 0)) _
  generalize hvs : [Value.ptr rb roff 0, .ptr pb off 0, .int k] = vs at *
  have S0 : FS removeFn [(.ptr pb off 0, 48), (.ptr rb roff 0, 8)] (Storage m pb off) m _ _ := fs_enter (vs := vs) fresh
  have h0 : Has removeFn _ _ 0 (.ptr rb roff 0) := has_param (f := removeFn) (m := m) (vs := vs) (i := 0) (ty := .ptr)
    rfl (by rw [← hvs]; rfl) rfl
  have h1 : Has removeFn _ _ 1 (.ptr pb off 0) := has_param (f := removeFn) (m := m) (vs := vs) (i := 1) (ty := .ptr)
    rfl (by rw [← hvs]; rfl) rfl
  have h2 : Has removeFn _ _ 2 (.int k) := has_param (f := removeFn) (m := m) (vs := vs) (i := 2) (ty := i32) rfl
    (by rw [← hvs]; rfl) (i32_adm hk)
  have LE : Lw m.next (fun _ => False) m (m.allocLocals removeFn.locals vs).1 := Lw.of_low fun c lt => enter_low lt
  have gE : (m.allocLocals removeFn.locals vs).1.globals = m.globals := g_allocLocals _ _ _
  have nrb : ¬Storage m pb off rb := fun hs => rbh rb hs rfl
  -- `index = locate(key, hashOf(key))`.
  obtain ⟨m1, st1, S1, -, sl3, K1, lo1⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 0) (x := 3)
    (ty := u64) S0 rfl rfl
  refine Fin.step st1 ?_
  obtain ⟨m2, st2, S2, -, sl4, K2, lo2⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 1) (x := 4)
    (ty := i32) S1 rfl rfl
  refine Fin.step st2 ?_
  obtain ⟨m3, st3, S3, -, h4, K3, lo3⟩ := s_assign (P := program) (o := orc) (k := kk) (b := 0) (i := 2) S2 rfl sl4
    (h2.tr (K1.trans K2) (by decide)).op (i32_adm hk)
  refine Fin.step st3 ?_
  obtain ⟨m4, st4, S4, -, sl5, K4, lo4⟩ := s_live_val (P := program) (o := orc) (k := kk) (b := 0) (i := 3) (x := 5)
    (ty := u64) S3 rfl rfl
  refine Fin.step st4 ?_
  have KA := ((K1.trans K2).trans K3).trans K4
  obtain ⟨m5, kk5, R5, S5, h5, K5, L5, -⟩ := s_callv (P := program) (o := orc) (k := kk) (b := 0) (i := 4) (x := 5)
    S4 rfl (ops_cons (h2.tr KA (by decide)).op ops_nil) ffind_hashOf (hashOf_correct k hk) ⟨S4.inv.fresh, rfl⟩
    ret_loads sl5 (adm64 (hashOf_lt k))
  refine R5.fin ?_
  have LA := ((((LE.trans (Lw.of_low lo1)).trans (Lw.of_low lo2)).trans (Lw.of_low lo3)).trans (Lw.of_low lo4)).trans L5
  have gl5 : m5.globals = m.globals := (Reach.glob R5).trans ((step_glob st4).trans ((step_glob st3).trans
    ((step_glob st2).trans ((step_glob st1).trans gE))))
  have hm5 := hm.lw fresh LA id id (fun _ _ => id) gl5
  have KA := KA.trans K5
  obtain ⟨U, m6, kk6, ⟨rv, rfl, hres⟩, R6, S6, h3, K6, -, -, L6⟩ :=
    s_callq (P := program) (o := orc) (k := kk5) (b := 0) (i := 5) (x := 3) (ty := u64)
    (Q := fun U => ∃ r : Int, U = .int r ∧ ((r = 2 ^ 64 - 1 ∧ ∀ w, ¬ st.map.Holds k w) ∨
      ∃ i : Nat, ∃ w, r = i ∧ i < st.map.mask ∧ (st.map.control i).isFull = true ∧ st.map.entries i = some (k, w))) S5 rfl
    (ops_cons (h1.tr KA (by decide)).op (ops_cons (h4.tr (K4.trans K5) (by decide)).op (ops_cons h5.op ops_nil)))
    ffind_locate (locate_correct pb off g st k hk) ⟨S5.inv.fresh, rfl, hm5⟩
    (fun r m' hp => by
      cases r with
      | ret w => cases w with
        | some w => cases w with
          | int r =>
            obtain ⟨ld, -, res⟩ := hp
            refine ⟨_, rfl, ?_, ⟨r, rfl, res⟩, ld⟩
            have := hm.locMaskLt
            rcases res with ⟨e, -⟩ | ⟨i, w, e, hi, -⟩ <;> subst e <;> simp [MemTy.admits, IntTy.holds] <;> omega
          | _ => exact hp.elim
        | none => exact hp.elim
      | trap => exact hp.elim
      | unwind _ => exact hp.elim) (sl3.tr (((K2.trans K3).trans K4).trans K5) (by decide))
  refine R6.fin ?_
  have hrr : 0 ≤ rv ∧ rv < 2 ^ 64 := by
    have := hm.locMaskLt
    rcases hres with ⟨e, -⟩ | ⟨i, w, e, hi, -⟩ <;> subst e <;> omega
  obtain ⟨m7, st7, S7, -, sl6, K7, lo7⟩ := s_live_val (P := program) (o := orc) (k := kk6) (b := 0) (i := 6) (x := 6)
    (ty := .int ⟨1, false⟩) S6 rfl rfl
  refine Fin.step st7 ?_
  obtain ⟨m8, st8, S8, -, h6, K8, lo8⟩ := s_assign (P := program) (o := orc) (k := kk6) (b := 0) (i := 7) S7 rfl sl6
    (rvalue_binop' (h3.tr K7 (by decide)).int (int_const _) (eq64 hrr (by decide))) (by split <;> rfl)
  refine Fin.step st8 ?_
  refine Fin.step (s_branch (b := 0) (i := 8) rfl h6) ?_
  have gl8 : m8.globals = m.globals := (step_glob st8).trans ((step_glob st7).trans ((Reach.glob R6).trans gl5))
  have LA := ((LA.trans L6).trans (Lw.of_low lo7)).trans (Lw.of_low lo8)
  have KA := ((KA.trans K6).trans K7).trans K8
  have h3 := h3.tr (K7.trans K8) (by decide)
  rcases hres with ⟨rfl, absent⟩ | ⟨i, w, rfl, hi, hfull, hent⟩
  · -- Not there: `Option()`.
    simp only [show ((2 : Int) ^ 64 - 1 = 18446744073709551615) from by decide, ↓reduceIte]
    have root8 : m8.Root rb nr := S8.inv.keeps.root rb nr rlt nrb rroot
    obtain ⟨m9, kk9, R9, S9, post9, w9, K9⟩ := s_call_rs (P := program) (o := orc) (k := kk6) (b := 1) (i := 0)
      (p := .ptr rb roff 0) (n := 8) S8 rfl (ops_cons (h0.tr KA (by decide)).op ops_nil) ffind_option (optCtor_map _)
      ⟨S8.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite root8 roff,
        fun _ _ _ e => by cases e; rw [root8.2.1]; omega⟩
      (fun r m' hp => by
        cases r with
        | ret w => cases w with
          | none => exact ⟨rfl, hp.2⟩
          | some _ => exact hp.elim
        | trap => exact hp.elim
        | unwind _ => exact hp.elim)
      ⟨8, by simp, Nat.le_refl _⟩ (fun y c hc _ _ _ e => by cases e; have := (S8.lt hc).1; omega)
    refine R9.fin ?_
    refine Fin.step (step_ret_none' (fr := F removeFn _ 1 1) rfl) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S9.inv.release (fr := F removeFn _ 1 1) rfl
    refine Fin.done (r := .ret none) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := m9) (fr := F removeFn _ 1 1) S9.inv.above lt
    have L9 : Lw m.next (· = rb) m8 m9 := Lw.of_keeps w9.keeps S8.inv.next fun _ _ _ e _ => by cases e; rfl
    have LF := ((Lw.mono LA fun _ h => h.elim).trans L9).trans (Lw.of_low RL)
    refine ⟨st, _, none, hm.lw fresh LF rbp.symm rbg.symm (fun hb hs e => rbh hb hs e.symm) (gl.trans gE), rfl, ⟨rfl, rfl⟩,
      TbcHeap.Lowered.VecInt.OptMut.of_block_eq post9.1 (RL rb rlt), kF, fun hb hs => hs.same (LF pb plt rbp.symm), freshF,
      deadF, nextF, Or.inl ⟨rfl, absent, rfl⟩⟩
  · -- There: the value into the result, then `erase(index)`.
    have hne : ((i : Nat) : Int) ≠ 18446744073709551615 := by have := hm.locMaskLt; omega
    simp only [hne, ↓reduceIte]
    rcases hm.storage with ⟨h00, -⟩ | ⟨h7, hroom, hpd, hb, hbpb, hbg, rctl, rent, sto⟩
    · omega
    have hblt := own_lt sto.own fresh
    have hst : Storage m pb off hb := ⟨⟨_, hm.mask, by omega⟩, rctl⟩
    have rbhb : rb ≠ hb := rbh hb hst
    have rew := sto.entries i hi k w hent
    have hM60 : st.map.mask < 2 ^ 60 := by simp [ptrdiffMax] at hpd; omega
    obtain ⟨m9, st9, S9, -, ob7, K9, lo9⟩ := s_live_obj (P := program) (o := orc) (k := kk6) (b := 2) (i := 0) (x := 7)
      S8 rfl rfl
    refine Fin.step st9 ?_
    obtain ⟨m10, st10, S10, -, sl8, K10, lo10⟩ := s_live_val (P := program) (o := orc) (k := kk6) (b := 2) (i := 1)
      (x := 8) (ty := .ptr) S9 rfl rfl
    refine Fin.step st10 ?_
    have ob7 := ob7.tr K10 (by decide)
    obtain ⟨m11, st11, S11, -, h8, K11, lo11⟩ := s_assign (P := program) (o := orc) (k := kk6) (b := 2) (i := 2) S10 rfl
      sl8 (rv_addr ob7.1) rfl
    refine Fin.step st11 ?_
    have ob7 := ob7.tr K11 (by decide)
    have LA := ((LA.trans (Lw.of_low lo9)).trans (Lw.of_low lo10)).trans (Lw.of_low lo11)
    have KA := ((KA.trans K9).trans K10).trans K11
    have c7 := (S11.lt ob7.1).1
    obtain ⟨m12, kk12, R12, S12, post12, ob7, K12, -, -, L12⟩ := s_call_obj (P := program) (o := orc) (k := kk6)
      (b := 2) (i := 3) S11 rfl (ops_cons h8.op (ops_cons (h1.tr KA (by decide)).op ops_nil)) ffind_entriesMut
      (entriesMut_correct (.ptr _ 0 0) pb off (.ptr hb (st.map.mask + 9) 0) st.map.mask)
      ⟨S11.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ob7.2.2.1.root 0,
        fun _ _ _ e => by cases e; have := ob7.2.2.2; omega, ((LA pb plt id).1 hm.own).1,
        by rw [((LA pb plt id).1 hm.own).2]; exact hm.fits, by rw [(LA pb plt id).2.1]; exact rent,
        by rw [(LA pb plt id).2.1]; exact hm.mask, by show st.map.mask < 2 ^ 64; omega,
        Or.inr ⟨hb, _, rfl, ((LA hb hblt id).1 sto.own).1.1⟩, fun _ _ _ e => by cases e; omega⟩
      ob7 view_post
    refine R12.fin ?_
    have sp7 : Sp m12 _ (.ptr hb (st.map.mask + 9) 0) st.map.mask := ⟨post12.1, post12.2.1⟩
    have LA := LA.trans L12
    obtain ⟨m13, st13, S13, -, sl9, K13, lo13⟩ := s_live_val (P := program) (o := orc) (k := kk12) (b := 2) (i := 4)
      (x := 9) (ty := .ptr) S12 rfl rfl
    refine Fin.step st13 ?_
    have LA := LA.trans (Lw.of_low lo13)
    obtain ⟨U, m14, kk14, rfl, R14, S14, h9, K14, -, -, L14⟩ :=
      s_callq (P := program) (o := orc) (k := kk12) (b := 2) (i := 5) (x := 9) (ty := .ptr)
      (Q := fun U => U = .ptr hb (st.map.mask + 9 + 8 * i) 0) S13 rfl
      (ops_cons (h8.tr (K12.trans K13) (by decide)).op
        (ops_cons (h3.tr ((((K9.trans K10).trans K11).trans K12).trans K13) (by decide)).op ops_nil))
      ffind_indexEntry (indexEntry_correct (.ptr _ 0 0) hb (st.map.mask + 9) 0 st.map.mask i)
      ⟨S13.inv.fresh, rfl, by omega, (ob7.tr K13 (by decide)).2.2.1.root.canRead 0, (sp7.tr K13 (by decide) ob7.1).1,
        (sp7.tr K13 (by decide) ob7.1).2, ((LA hb hblt id).1 sto.own).1.1,
        by rw [((LA hb hblt id).1 sto.own).2, sto.size]; omega⟩
      (fun r m' hp => by
        cases r with
        | ret w => cases w with
          | some w => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨_, rfl, rfl, rfl, ld⟩
          | none => exact hp.elim
        | trap => exact absurd hp.1 (by omega)
        | unwind _ => exact hp.elim) sl9
    refine R14.fin ?_
    have LA := LA.trans L14
    obtain ⟨m15, st15, S15, -, sl10, K15, lo15⟩ := s_live_val (P := program) (o := orc) (k := kk14) (b := 2) (i := 6)
      (x := 10) (ty := .ptr) S14 rfl rfl
    refine Fin.step st15 ?_
    obtain ⟨m16, kk16, R16, S16, h10, K16, L16, -⟩ := s_callv (P := program) (o := orc) (k := kk14) (b := 2) (i := 7)
      (x := 10) S15 rfl (ops_cons (h9.tr K15 (by decide)).op ops_nil) ffind_rawEntry (rawEntry_correct _)
      ⟨S15.inv.fresh, rfl, rfl⟩
      (fun r m' hp => by
        cases r with
        | ret w => cases w with
          | some w => obtain ⟨rfl, u⟩ := hp; exact ⟨rfl, untouched_loads u⟩
          | none => exact hp.elim
        | trap => exact hp.elim
        | unwind _ => exact hp.elim) sl10 rfl
    refine R16.fin ?_
    have LA := (LA.trans (Lw.of_low lo15)).trans L16
    obtain ⟨m17, st17, S17, -, sl11, K17, lo17⟩ := s_live_val (P := program) (o := orc) (k := kk16) (b := 2) (i := 8)
      (x := 11) (ty := .ptr) S16 rfl rfl
    refine Fin.step st17 ?_
    have LA := LA.trans (Lw.of_low lo17)
    have ohb17 := (LA hb hblt id).1 sto.own
    obtain ⟨m18, st18, S18, -, h11, K18, lo18⟩ := s_assign (P := program) (o := orc) (k := kk16) (b := 2) (i := 9) S17 rfl
      sl11 (rvalue_offset' (h10.tr K17 (by decide)).op (int_const ((4 : Nat) : Int))
        (offset_in (m := m17) 4 ohb17.1.1 (by rw [ohb17.2, sto.size]; omega))) rfl
    refine Fin.step st18 ?_
    have LA := LA.trans (Lw.of_low lo18)
    -- `Option(int&&)` of the entry's value into the result.
    have root18 : m18.Root rb nr := S18.inv.keeps.root rb nr rlt nrb rroot
    obtain ⟨m19, kk19, R19, S19, post19, w19, K19⟩ := s_call_rs (P := program) (o := orc) (k := kk16) (b := 2) (i := 10)
      (p := .ptr rb roff 0) (n := 8) S18 rfl
      (ops_cons (h0.tr (KA.trans ((((((K12.trans K13).trans K14).trans K15).trans K16).trans K17).trans K18)) (by decide)).op
        (ops_cons h11.op ops_nil)) ffind_optionSome (optSome_correct _ _ w)
      ⟨S18.inv.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite root18 roff,
        fun _ _ _ e => by cases e; rw [root18.2.1]; omega, by rw [(LA hb hblt id).2.1]; exact rew.2,
        ((LA hb hblt id).1 sto.own).1.root.canRead _, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; exact rbhb⟩
      (fun r m' hp => by
        cases r with
        | ret w => cases w with
          | none => exact ⟨rfl, hp.2⟩
          | some _ => exact hp.elim
        | trap => exact hp.elim
        | unwind _ => exact hp.elim)
      ⟨8, by simp, Nat.le_refl _⟩ (fun y c hc _ _ _ e => by cases e; have := (S18.lt hc).1; omega)
    refine R19.fin ?_
    have L19 : Lw m.next (· = rb) m18 m19 := Lw.of_keeps w19.keeps S18.inv.next fun _ _ _ e _ => by cases e; rfl
    obtain ⟨m20, st20, S20, K20, lo20, -⟩ := s_dead' (P := program) (o := orc) (k := kk19) (b := 2) (i := 11) (x := 7) S19
      rfl (ob7.tr (((((((K13.trans K14).trans K15).trans K16).trans K17).trans K18).trans K19)) (by decide)).1
    refine Fin.step st20 ?_
    -- `erase(index)`.
    have LB : Lw m.next (· = rb) m m20 := ((Lw.mono LA fun _ h => h.elim).trans L19).trans (Lw.of_low lo20)
    have gl20 : m20.globals = m.globals := (step_glob st20).trans ((Reach.glob R19).trans ((step_glob st18).trans
      ((step_glob st17).trans ((Reach.glob R16).trans ((step_glob st15).trans ((Reach.glob R14).trans
      ((step_glob st13).trans ((Reach.glob R12).trans ((step_glob st11).trans ((step_glob st10).trans
      ((step_glob st9).trans gl8)))))))))))
    have hm20 := hm.lw fresh LB rbp.symm rbg.symm (fun hb' hs e => rbh hb' hs e.symm) gl20
    have spb20 : Same m m20 pb := LB pb plt rbp.symm
    have KB := (((((((K12.trans K13).trans K14).trans K15).trans K16).trans K17).trans K18).trans K19).trans K20
    obtain ⟨n, out, mE, hpost, ha⟩ := call_rule (o := orc) (s := St m20 kk19 (F removeFn _ 2 12))
      (erase_strong pb off g st i) rfl rfl rfl
      (ops_cons (h1.tr (KA.trans KB) (by decide)).op (ops_cons (h3.tr ((((K9.trans K10).trans K11)).trans KB) (by decide)).op
        ops_nil)) ffind_erase ⟨⟨S20.inv.fresh, rfl, hm20⟩, hi, hfull⟩
    cases out with
    | trap => exact hpost.1.elim
    | unwind _ => exact hpost.1.elim
    | ret rv =>
    cases rv with
    | some _ => exact hpost.1.elim
    | none =>
    obtain ⟨⟨st', empties, hmE, hmem, hmap, hsz, frE⟩, hsto⟩ := hpost
    obtain ⟨kE, eE⟩ := ha.ret_ex
    have S21 : FS removeFn [(.ptr pb off 0, 48), (.ptr rb roff 0, 8)] (Storage m pb off) m mE _ :=
      ⟨S20.inv.call (frE.keeps.weaken (fun r hr => by simp at hr; subst hr; exact ⟨48, by simp, Nat.le_refl _⟩)
        fun b hb => hb.same spb20) frE.dead frE.fresh frE.next, S20.dist, S20.len⟩
    refine (Reach.trans ⟨n, eE⟩ (Reach.one (s_resume_none (b := 2) (i := 12) rfl))).fin ?_
    refine Fin.step (step_ret_none' (fr := F removeFn _ 2 13) rfl) ?_
    obtain ⟨kF, freshF, deadF, nextF⟩ := S21.inv.release (fr := F removeFn _ 2 13) rfl
    refine Fin.done (r := .ret none) ⟨rfl, rfl⟩ fun gl => ?_
    have RL := fun c (lt : c < m.next) => release_low (m := mE) (fr := F removeFn _ 2 13) S21.inv.above lt
    have hmF := hmE.same (Same.of_eq (RL pb plt)) (Same.of_eq (RL g glt))
      (fun hb' hs => Same.of_eq (RL hb' (hm.storage_lt fresh ((hsto hb' hs).same spb20)))) rfl
    have opt20 := TbcHeap.Lowered.VecInt.OptMut.of_block_eq post19.1 (lo20 rb rlt)
    have rl20 : rb < m20.next := by have := S20.inv.next; omega
    have optE := OptMut.ko opt20 frE.keeps rl20 (fun hs => rbh rb (hs.same spb20) rfl)
      (fun r hr => by simp at hr; subst hr; intro _ _ _ e; cases e; exact rbp) (S20.inv.keeps.root rb nr rlt nrb rroot)
    have optF := TbcHeap.Lowered.VecInt.OptMut.of_block_eq optE (RL rb rlt)
    obtain ⟨hiff, -⟩ := TbcDs.MapM.erase_holds hm.unique hi hfull hent empties
    exact ⟨st', _, some w, hmF, hmem, ⟨rfl, rfl⟩, optF, kF,
      fun hb' hs => (hsto hb' (hs.same (Same.of_eq (RL pb plt)))).same spb20, freshF, deadF, nextF, Or.inr ⟨w, rfl, ⟨i, hi, hfull, hent⟩, hsz, by rw [hmap]; exact hiff⟩⟩

end TbcHeap.Lowered.MapInt
