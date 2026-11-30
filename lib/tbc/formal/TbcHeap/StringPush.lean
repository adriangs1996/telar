import TbcHeap.StringSpec

/-!
# `ds::String<SystemAllocator>::push(char)`, as lowered

The triple of `push` (`pushFn_2`) against `TbcDs.Str.push`. Three paths: on the heap with room, the
character and the NUL written through two spans over the storage; inline with room, through `atMut` and
`setInlineSize`; and growth, through `grownCapacity(1)` and `reallocate` of a `string_view` over the
`char` parameter's own block. The callees' triples are hypotheses.
-/

namespace TbcHeap.Lowered.StringInt

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)

/-! ## Frames and runs -/

/-- A frame of `push` at block `b`, statement `i`, its locals `L`. -/
private abbrev F (L : List Nat) (b i : Nat) : Frame :=
  { func := pushFn_2, locals := L, block := b, index := i, exn := none }

/-- That frame alone on the stack, running. -/
private abbrev St (m : Mem) (k : Nat) (fr : Frame) : State := { mem := m, made := k, stack := [fr], status := .running }

private def Reach (P : Program) (o : Oracle) (s s' : State) : Prop := ∃ n, P.run o n s = s'

private theorem Reach.one {P : Program} {o : Oracle} {s s' : State} (h : P.step o s = s') : Reach P o s s' := ⟨1, h⟩

private theorem Reach.trans {P : Program} {o : Oracle} {s s' s'' : State} (h : Reach P o s s') (h' : Reach P o s' s'') :
    Reach P o s s'' := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨b, hb⟩ := h'
  exact ⟨a + b, by rw [run_add, ha, hb]⟩

private theorem Reach.step {P : Program} {o : Oracle} {s s' s'' : State} (h : Reach P o s s') (h' : P.step o s' = s'') :
    Reach P o s s'' := h.trans (Reach.one h')

/-- Every run from `s` ends, as `post` says. -/
private def Fin (P : Program) (o : Oracle) (s : State) (post : Outcome → Mem → Prop) : Prop :=
  ∃ n r, (P.run o n s).Ends r ∧ post r (P.run o n s).mem

private theorem Reach.fin {P : Program} {o : Oracle} {s s' : State} {post : Outcome → Mem → Prop} (h : Reach P o s s')
    (f : Fin P o s' post) : Fin P o s post := by
  obtain ⟨a, ha⟩ := h
  obtain ⟨n, r, e, p⟩ := f
  exact ⟨a + n, r, by rw [run_add, ha]; exact e, by rw [run_add, ha]; exact p⟩

private theorem Reach.done {P : Program} {o : Oracle} {s s' : State} {r : Outcome} {post : Outcome → Mem → Prop}
    (h : Reach P o s s') (e : s'.Ends r) (hp : post r s'.mem) : Fin P o s post :=
  h.fin ⟨0, r, e, hp⟩

private theorem Fin.mono {P : Program} {o : Oracle} {s : State} {post post' : Outcome → Mem → Prop}
    (f : Fin P o s post) (w : ∀ r m', post r m' → post' r m') : Fin P o s post' :=
  let ⟨n, r, e, p⟩ := f; ⟨n, r, e, w r _ p⟩

/-- With room, `push` throws only where `TbcDs`'s `push` traps. -/
private theorem PushPost.granted {pb off : Nat} {s : TbcDs.Str} {t : List Char} {c : Char} {m m' : Mem}
    {vs : List Value} {r : Outcome} (o : Oracle) (p : PushPost pb off s t c m vs r m') (room : s.size < s.bytes.cap) :
    s.push maximum c ≠ .trap → Granted o r := fun nt _ e he => by
  subst he
  rcases p.1 with ⟨-, tr⟩ | ⟨-, le, -⟩
  · exact nt tr
  · omega

/-! ## Locals -/

/-- A local into another frame of `push` with its block, a block that did not change. -/
private theorem vmv {m m' : Mem} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F L b i) y c ty v) (hL : L'[y]? = L[y]?) (e : m'.blocks c = m.blocks c) : Val m' (F L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩,
    by rw [read_of_block_eq e]; exact h.read⟩

/-- ... across what keeps every object below `N`. -/
private theorem vmvK {N : Nat} {m m' : Mem} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F L b i) y c ty v) (hL : L'[y]? = L[y]?) (k : KeepsAll N m m') (lt : c < N) : Val m' (F L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, (k .null 0).own c lt h.own,
    ((k .null 0).root c _ lt h.own.root).2.1.trans h.size⟩,
    by rw [(k .null 0).read c 0 0 ty lt fun _ _ _ e => by cases e]; exact h.read⟩

private theorem smvK {N : Nat} {m m' : Mem} {L : List Nat} {b i b' i' y c : Nat} {ty : MemTy}
    (h : Slot m (F L b i) y c ty) (k : KeepsAll N m m') (lt : c < N) : Slot m' (F L b' i') y c ty :=
  ⟨h.loc, (k .null 0).own c lt h.own, ((k .null 0).root c _ lt h.own.root).2.1.trans h.size⟩

private theorem loads_all {m m' : Mem} (l : Loads m m') : KeepsAll m.next m m' := fun p n => l.keeps p n

private theorem store_next {m m' : Mem} {p : Value} {ty : MemTy} {v : Value} (h : m.store p ty v = .ok m') :
    m'.next = m.next := by
  obtain ⟨_, _, _, _, -, -, -, -, rfl⟩ := store_ok h; rfl

/-- A field of the object a pointer local points to, in a block reached only through its root. -/
private theorem op_at' {m : Mem} {fr : Frame} {x b pb o k : Nat} {ty : MemTy} {v : Value}
    (hv : Val m fr x b .ptr (.ptr pb o 0)) (own : m.Own pb) (hr : m.read (.ptr pb (o + k) 0) ty = some v) :
    m.operand fr (.copy (.«at» x k ty)) = .ok (m, v) :=
  operand_at hv.loc hv.own hv.read (offset_of_read (by rw [hr]; simp)) (load_own own hr)

private theorem live_eq (m : Mem) (b0 w : Nat) :
    ∀ c, c ≠ b0 → c ≠ m.next → ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks c = m.blocks c :=
  fun c n1 n2 => by rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]

/-- ... across a call's `KeepsOut` that leaves it. -/
private theorem vmvO {N : Nat} {m m' : Mem} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {v : Value}
    {own : Nat → Prop} (h : Val m (F L b i) y c ty v) (hL : L'[y]? = L[y]?) (k : KeepsOut N m m' [] own) (lt : c < N)
    (no : ¬own c) : Val m' (F L' b' i') y c ty v :=
  ⟨⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, k.owned c lt no h.own,
    (k.root c _ lt no h.own.root).2.1.trans h.size⟩, by rw [k.read c 0 0 ty lt no (by simp)]; exact h.read⟩

private theorem smv {m m' : Mem} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy}
    (h : Slot m (F L b i) y c ty) (hL : L'[y]? = L[y]?) (e : m'.blocks c = m.blocks c) : Slot m' (F L' b' i') y c ty :=
  ⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩

private theorem smvO {N : Nat} {m m' : Mem} {L L' : List Nat} {b i b' i' y c : Nat} {ty : MemTy} {own : Nat → Prop}
    (h : Slot m (F L b i) y c ty) (hL : L'[y]? = L[y]?) (k : KeepsOut N m m' [] own) (lt : c < N) (no : ¬own c) :
    Slot m' (F L' b' i') y c ty :=
  ⟨⟨by show L'[y]? = some c; rw [hL]; exact h.loc.1, h.loc.2⟩, k.owned c lt no h.own,
    (k.root c _ lt no h.own.root).2.1.trans h.size⟩

/-- A `KeepsOut` of no object whose owned blocks are all from `M` on keeps every object below `M`. -/
private theorem kclean {N M : Nat} {m m' : Mem} {own : Nat → Prop} (k : KeepsOut N m m' [] own)
    (no : ∀ b, b < M → ¬own b) (le : M ≤ N) : KeepsAll M m m' := fun _ _ =>
  ⟨fun b off t ty lt _ => k.read b off t ty (by omega) (no b lt) (by simp),
   fun b off t lt _ c => k.can b off t (by omega) (no b lt) (by simp) c, fun b k' lt r => k.root b k' (by omega) (no b lt) r,
   fun b lt o => k.owned b (by omega) (no b lt) o, fun b lt d => k.dead b (by omega) d, fun b lt => k.kind b (by omega)⟩

/-- `live` keeps every block below the next but the local's old one. -/
private theorem live_keeps (m : Mem) (b0 w : Nat) {rs : List (Value × Nat)} :
    KeepsOut m.next m ((m.endBlock b0).alloc (Blk.fresh .«local» w)) rs (· = b0) :=
  KeepsOut.of_blocks (fun c lt ne => live_eq m b0 w c ne (by omega))
    (fun c lt => by
      rw [Mem.alloc_other _ _ (by simp; omega)]
      by_cases e : c = b0
      · subst e; simp [Mem.endBlock]
      · rw [Mem.endBlock_other _ e])
    (fun c lt d => by
      rw [Mem.alloc_other _ _ (by simp; omega)]
      by_cases e : c = b0
      · subst e; simp [Mem.endBlock]
      · rw [Mem.endBlock_other _ e]; exact d)

/-! ### Cells -/

private theorem outside_ptr {b o pb po n : Nat} (w : Nat) {t : Tag} {ty : MemTy} (hw : ty.width = w)
    (h : b ≠ pb ∨ o + w ≤ po ∨ po + n ≤ o) : Outside (.ptr pb po t) n b o ty := by
  intro _ _ _ e; cases e; rw [hw]; exact h

private theorem outs_cons {b o : Nat} {ty : MemTy} {p : Value} {n : Nat} {rs : List (Value × Nat)}
    (h : Outside p n b o ty) (t : ∀ r ∈ rs, Outside r.1 r.2 b o ty) : ∀ r ∈ (p, n) :: rs, Outside r.1 r.2 b o ty := by
  intro r hr
  rcases List.mem_cons.1 hr with rfl | hr
  · exact h
  · exact t r hr

private theorem outs_nil {b o : Nat} {ty : MemTy} : ∀ r ∈ ([] : List (Value × Nat)), Outside r.1 r.2 b o ty := by
  intro r hr; cases hr

private theorem inside_ptr {pb po qb qo n : Nat} (w : Nat) {t t' : Tag} {ty : MemTy} (hw : ty.width = w) (e : pb = qb)
    (h1 : po ≤ qo) (h2 : qo + w ≤ po + n) : ∀ a b c d e' f, Value.ptr pb po t = .ptr a b c → Value.ptr qb qo t' = .ptr d e' f →
      a = d ∧ b ≤ e' ∧ e' + ty.width ≤ b + n := by
  intro _ _ _ _ _ _ x y; cases x; cases y; rw [hw]; exact ⟨e, h1, h2⟩

private theorem within_ptr {b qo po n n' : Nat} {t t' : Tag} (h1 : po ≤ qo) (h2 : qo + n ≤ po + n') :
    Within (.ptr b qo t) n (.ptr b po t') n' := by
  intro _ _ _ e; cases e; exact ⟨po, t', rfl, h1, h2⟩

section Steps

variable {P : Program} {o : Oracle} {k : Nat} {m0 m : Mem} {L : List Nat} {b i x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

/-- `live x` of a scalar local. -/
private theorem live_val {ty : MemTy} (I : Inv rs own m0 m L) (hs : (F L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : pushFn_2.locals[x]? = some (.val ty)) :
    ∃ m', P.step o (St m k (F L b i)) = St m' k (F (L.set x m.next) b (i + 1)) ∧
      Slot m' (F (L.set x m.next) b (i + 1)) x m.next ty ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) ∧
      ∀ rs' : List (Value × Nat), KeepsOut m.next m m' rs' (· = b0) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), live_slot (fr := F L b i) h0 ht, I.live h0 _, by simp,
    live_eq m b0 _, fun _ => live_keeps m b0 _⟩

/-- `live x` of an object local: a fresh block of its size, reached only through its root. -/
private theorem live_obj {n : Nat} (I : Inv rs own m0 m L) (hs : (F L b i).stmt? = some (.live x))
    (h0 : L[x]? = some b0) (ht : pushFn_2.locals[x]? = some (.obj n)) :
    ∃ m', P.step o (St m k (F L b i)) = St m' k (F (L.set x m.next) b (i + 1)) ∧
      m'.Own m.next ∧ (m'.blocks m.next).size = n ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) :=
  ⟨_, step_stmt hs (by simp) (exec_live h0 ht), Mem.own_alloc_fresh _ _ _, size_fresh _ _ _, I.live h0 _, by simp,
    live_eq m b0 _⟩

/-- `live x` then `x = rv`, of a scalar local, `rv` changing nothing. -/
private theorem live_assign {ty : MemTy} {rv : Rvalue} {v : Value} (I : Inv rs own m0 m L)
    (hs1 : (F L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : pushFn_2.locals[x]? = some (.val ty))
    (hs2 : (F L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.rvalue (F (L.set x m.next) b (i + 1)) rv = .ok (m1, v))
    (adm : ty.admits v = true) :
    ∃ m', Reach P o (St m k (F L b i)) (St m' k (F (L.set x m.next) b (i + 2))) ∧
      Val m' (F (L.set x m.next) b (i + 2)) x m.next ty v ∧ Inv rs own m0 m' (L.set x m.next) ∧
      m'.next = m.next + 1 ∧ (∀ c, c ≠ b0 → c ≠ m.next → m'.blocks c = m.blocks c) := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, -⟩ := live_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := sl1.store adm
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  have hn := I.next
  refine ⟨m2, (Reach.one st1).step (step_stmt hs2 (by simp) (exec_assign (hr m1 e1) hw)), v2.next,
    I1.local_ (fun c lt => o2 c (by omega)) (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm), by rw [n2, n1],
    fun c n1' n2' => by rw [o2 c (by omega), e1 c n1' n2']⟩

/-- A step through `dead x` of an object local `x` from `m0.next` on. -/
private theorem step_dead (I : Inv rs own m0 m L) (hs : (F L b i).stmt? = some (.dead x)) (h0 : L[x]? = some b0) :
    P.step o (St m k (F L b i)) = St (m.endBlock b0) k (F L b (i + 1)) ∧ Inv rs own m0 (m.endBlock b0) L := by
  refine ⟨step_stmt hs (by simp) (by simp only [Mem.exec, h0]; rfl), ?_⟩
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  exact I.call' (KeepsOut.of_eq fun c lt => Mem.endBlock_other _ (by omega))
    (fun c _ d => by by_cases e : c = b0 <;> simp [Mem.endBlock, e, d])
    (fun c le => by have := I.fresh c le; by_cases e : c = b0 <;> simp [Mem.endBlock, e, this]) (I.fresh.endBlock _)
    (Nat.le_refl _)

/-- `live x` then `x = g(args)`, `g` returning `U` and only loading. -/
private theorem live_call {ty : MemTy} {g : String} {fn : Func} {args : List Operand} {vs : List Value} {U : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m L) (hs1 : (F L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0)
    (ht : pushFn_2.locals[x]? = some (.val ty))
    (hs2 : (F L b (i + 1)).stmt? = some (.call (some (.var x)) g args))
    (ev : ∀ m1 : Mem, (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      m1.operands (F (L.set x m.next) b (i + 1)) args = .ok (m1, vs))
    (found : P.find g = some fn) (spec : Triple P fn pre post)
    (hpre : ∀ m1 : Mem, Inv rs own m0 m1 (L.set x m.next) → (∀ c, c ≠ b0 → c ≠ m.next → m1.blocks c = m.blocks c) →
      pre m1 vs)
    (hpost : ∀ m1 r m', post m1 vs r m' → r = .ret (some U) ∧ Loads m1 m')
    (adm : ty.admits U = true) :
    ∃ m' k', Reach P o (St m k (F L b i)) (St m' k' (F (L.set x m.next) b (i + 2))) ∧
      Val m' (F (L.set x m.next) b (i + 2)) x m.next ty U ∧ Inv rs own m0 m' (L.set x m.next) ∧
      KeepsOut m.next m m' [] (· = b0) ∧ m.next < m'.next := by
  obtain ⟨m1, st1, sl1, I1, n1, e1, lk⟩ := live_val (P := P) (o := o) (k := k) I hs1 h0 ht
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := St m1 k (F (L.set x m.next) b (i + 1))) spec rfl rfl hs2
    (ev m1 e1) found (hpre m1 I1 e1)
  obtain ⟨rfl, ld⟩ := hpost _ _ _ hp2
  obtain ⟨k2, hs2'⟩ := ha2.ret_ex
  have hn := I.next
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? h0)
  have hl := ld.next
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (smvK (b' := b) (i' := i + 1) sl1 (loads_all ld) (by omega)).store adm
  have I2 := I1.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
  refine ⟨m3, k2, ((Reach.one st1).trans ⟨n2, hs2'⟩).step (step_resume_some hs2 hw), v3.next,
    I2.local_ (fun c lt => o3 c (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm), ?_, by omega⟩
  exact ((lk []).trans (KeepsOut.of_loads ld (by omega))).trans (KeepsOut.of_eq fun c lt => o3 c (by omega))

/-- `*(r + off) = rv` into a block reached only through its root. -/
private theorem assign_at {ty : MemTy} {rv : Rvalue} {v : Value} {r br bo ob off : Nat}
    (hs : (F L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr' : Val m (F L b i) r br .ptr (.ptr bo ob 0))
    (ow : m.Own bo) (fits : ob + off + ty.width ≤ (m.blocks bo).size)
    (hr : m.rvalue (F L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o (St m k (F L b i)) = St m' k (F L b (i + 1)) ∧ m.store (.ptr bo (ob + off) 0) ty v = .ok m' ∧
      m'.read (.ptr bo (ob + off) 0) ty = some v ∧ m'.Own bo ∧ (∀ c, c ≠ bo → m'.blocks c = m.blocks c) := by
  obtain ⟨m', hs', ow', rd, -, -, oth⟩ := store_own (off := ob + off) ow fits adm
  have hoff : m.offset (.ptr bo ob 0) off 1 = .ok (.ptr bo (ob + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  exact ⟨m', step_stmt hs (by simp) (exec_assign hr (write_at hr'.loc hr'.own hr'.read hoff hs')), hs', rd, ow', oth⟩

end Steps

private theorem _root_.TbcHeap.Inv.loadsP {m0 m1 m2 : Mem} {l : List Nat} {rs : List (Value × Nat)} {own : Nat → Prop}
    (I : Inv rs own m0 m1 l) (L : Loads m1 m2) : Inv rs own m0 m2 l :=
  I.call (KeepsOut.of_loads L (Nat.le_refl _)) L.gone L.fresh L.next

/-! ## What the `String` keeps -/

private theorem own_lt {m : Mem} {b : Nat} (o : m.Own b) (fresh : m.Fresh) : b < m.next :=
  Nat.lt_of_not_le fun le => by have := fresh b le; rw [o.1] at this; cases this

private theorem strKeeps {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (k : KeepsAll m.next m m') : StrAt m' pb off s t := by
  have K := k .null 0
  have rd : ∀ b o tg ty, b < m.next → m'.read (.ptr b o tg) ty = m.read (.ptr b o tg) ty :=
    fun b o tg ty lt => K.read b o tg ty lt fun _ _ _ e => by cases e
  have plt := h.lt fresh
  have text : ∀ b o x, b < m.next → TextAt m b o x → TextAt m' b o x :=
    fun b o x lt ht => ht.of_reads fun o' ty => rd b o' 0 ty lt
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, K.own pb plt h.own, by rw [(K.root pb _ plt h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rd _ _ _ _ plt]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hs, text _ _ _ plt ht, by rw [rd _ _ _ _ plt]; exact tg⟩
  · have hlt := own_lt ht.own fresh
    refine Or.inr ⟨hs, c1, c2, hb, ne, by rw [rd _ _ _ _ plt]; exact r8, by rw [rd _ _ _ _ plt]; exact r16,
      by rw [rd _ _ _ _ plt]; exact r24, ⟨K.own hb hlt ht.own, by rw [K.kind hb hlt]; exact ht.heap,
      by rw [(K.root hb _ hlt ht.own.root).2.1]; exact ht.size, text _ _ _ hlt ht.text⟩⟩

/-- A `String` whose block and storage did not change. -/
private theorem strBlocks {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (ep : m'.blocks pb = m.blocks pb) (eh : ∀ hb, Owns m pb off hb → m'.blocks hb = m.blocks hb) :
    StrAt m' pb off s t := by
  have text : ∀ b o x, m'.blocks b = m.blocks b → TextAt m b o x → TextAt m' b o x :=
    fun b o x e ht => ht.of_reads fun o' ty => read_of_block_eq e o' 0 ty
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, Mem.Own.of_block_eq ep h.own, by rw [ep]; exact h.fits,
    ⟨q, by rw [read_of_block_eq ep]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hs, text _ _ _ ep ht, by rw [read_of_block_eq ep]; exact tg⟩
  · have e := eh hb r8
    refine Or.inr ⟨hs, c1, c2, hb, ne, by rw [read_of_block_eq ep]; exact r8, by rw [read_of_block_eq ep]; exact r16,
      by rw [read_of_block_eq ep]; exact r24, ⟨Mem.Own.of_block_eq e ht.own, by rw [e]; exact ht.heap,
      by rw [e]; exact ht.size, text _ _ _ e ht.text⟩⟩

/-- An inline `String` owns no block; a heap one, only its storage. -/
private theorem StrAt.owns {m : Mem} {pb off hb : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (ow : Owns m pb off hb) : s.heap = true ∧ hb ≠ pb ∧ hb < m.next ∧ HeapText m hb s.bytes.cap t := by
  rcases h.repr with ⟨-, ht, -⟩ | ⟨hs, -, -, hb', ne, r8, -, -, ht⟩
  · exfalso
    have : ∃ x, m.read (.ptr pb (off + 8) 0) i8 = some (.int x) := by
      cases t with
      | nil => exact ⟨0, by simpa using ht.2⟩
      | cons a t => exact ⟨_, by simpa using ht.1 0 (by simp)⟩
    obtain ⟨x, hx⟩ := this
    exact read_ptr_of_read_i8 hx ow
  · unfold Owns at ow
    rw [r8] at ow
    cases ow
    exact ⟨hs, ne, own_lt ht.own fresh, ht⟩

/-- What a frame that only loaded leaves on unwinding: the `String` intact. -/
private theorem intact_of {m0 m1 : Mem} {fr : Frame} {pb off : Nat} {s : TbcDs.Str} {t : List Char}
    (I : Inv [] (fun _ => False) m0 m1 fr.locals) (h : StrAt m0 pb off s t) (fresh : m0.Fresh) :
    Intact pb off s t m0 (m1.release fr) := by
  obtain ⟨kF, freshF, deadF, nextF⟩ := I.release (fr := fr) rfl
  exact ⟨strKeeps h fresh kF.all, kF.all, freshF, deadF, nextF⟩

/-! ## The model -/

private theorem grown_ok {s : TbcDs.Str} {g : Nat} (h : TbcDs.Str.grown maximum s 1 = .ok g) :
    s.size + 1 ≤ g ∧ g < 2 ^ 62 := by
  unfold TbcDs.Str.grown at h
  split at h
  · cases h
  · have ge := TbcDs.Str.rounded_ge h
    have m1 := Nat.le_max_left (s.size + 1) (2 * s.bytes.cap)
    unfold TbcDs.Str.rounded at h
    split at h
    · cases h
    · rename_i hc
      cases h
      simp only [maximum] at hc
      omega

private theorem push_full {s : TbcDs.Str} {c : Char} (full : ¬s.size < s.bytes.cap) :
    s.push maximum c = (do let cap ← TbcDs.Str.grown maximum s 1; s.reallocate cap [c]) := by
  simp only [TbcDs.Str.push, full, ite_false]

private theorem i8_holds (c : Char) : (⟨8, true⟩ : IntTy).holds (sbyte c) = true := by
  simp only [IntTy.holds, sbyte, IntTy.wrap, ite_true]
  have h1 := Int.le_bmod (x := (c.toNat : Int)) (m := 2 ^ 8) (by decide)
  have h2 := Int.bmod_lt (x := (c.toNat : Int)) (m := 2 ^ 8) (by decide)
  simp only [decide_eq_true_eq, Bool.and_eq_true]
  constructor <;> omega

/-- `capacity | heap_flag` masked by `~heap_flag`: the capacity. -/
private theorem mask_eval {cap : Nat} (h : cap < 2 ^ 62) :
    BitOp.eval .and ⟨64, false⟩ ((cap : Int) + (heapFlag : Nat)) 9223372036854775807 = cap := by
  have e0 : ((cap : Int) + (heapFlag : Nat)) = ((cap + 2 ^ 63 : Nat) : Int) := by simp [heapFlag]
  have e1 : (((cap + 2 ^ 63 : Nat) : Int) % 2 ^ 64).toNat = cap + 2 ^ 63 := by
    rw [Int.emod_eq_of_lt (by omega) (by omega)]; exact Int.toNat_natCast _
  have e2 : ((9223372036854775807 : Int) % 2 ^ 64).toNat = 2 ^ 63 - 1 := by decide
  have e3 : Nat.land (cap + 2 ^ 63) (2 ^ 63 - 1) = cap := by
    show (cap + 2 ^ 63) &&& (2 ^ 63 - 1) = cap
    rw [Nat.and_two_pow_sub_one_eq_mod]; omega
  simp only [BitOp.eval, IntTy.bitsOf, e0, e1, e2, e3]
  exact TbcHeap.Lowered.VecInt.wrap64 (by omega)

private theorem push_room {s : TbcDs.Str} {t : List Char} (h : s.Rep t) (c : Char) (room : s.size < s.bytes.cap) :
    ∃ s', s.push maximum c = .ok s' ∧ s'.Rep (t ++ [c]) ∧ s'.heap = s.heap ∧ s'.bytes.cap = s.bytes.cap := by
  have e : ∀ M, s.push M c = s.push maximum c := fun M => by simp only [TbcDs.Str.push, room, ite_true]
  obtain ⟨s'', he, hh, -, hcap, -, -, -⟩ := TbcDs.Str.setSize_ok
    (s := { s with bytes := { s.bytes with byte := TbcCore.update s.bytes.byte s.size (some c) } }) (n := s.size + 1)
    (by simp; omega) (by simpa using h.2.2.1)
  have hp : s.push maximum c = .ok s'' := by
    simp only [TbcDs.Str.push, room, ite_true, TbcDs.Bytes.write_ok s.bytes c (Nat.le_of_lt room), Res.ok_bind]
    exact he
  rcases TbcDs.Str.push_rep h (t.length + 1) c (Nat.le_refl _) with ⟨s3, e3, r3⟩ | ⟨e3, -⟩
  · rw [e, hp] at e3; cases e3; exact ⟨s'', hp, r3, hh, by simpa using hcap⟩
  · rw [e, hp] at e3; cases e3

private theorem bytes_push {t : List Char} {c : Char} (h : Bytes8 t) (cl : c.toNat < 256) : Bytes8 (t ++ [c]) := by
  intro x hx
  rcases List.mem_append.1 hx with hx | hx
  · exact h x hx
  · simp at hx; subst hx; exact cl

/-! ## Growth: `reallocate(grownCapacity(1), {&character, 1})` -/

set_option maxHeartbeats 4000000 in
private theorem grow_path (P : Program)
    (found_gr : P.find grownCapacityFn_2.name = some grownCapacityFn_2)
    (found_vc : P.find basic_string_viewFn.name = some basic_string_viewFn)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_gr : ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a))
    (spec_vc : ∀ r p n, Triple P basic_string_viewFn (ViewCtorPre r p n) (ViewCtorPost r p n))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {c : Char} {m0 m : Mem} {L : List Nat} {o : Oracle} {k : Nat}
    {vs0 : List Value}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (cl : c.toNat < 256) (full : ¬s.size < s.bytes.cap)
    (I : Inv [] (fun _ => False) m0 m L) (hm : m0.next + 28 ≤ m.next)
    (v0 : Val m (F L 3 0) 0 m0.next .ptr (.ptr pb off 0))
    (v1 : Val m (F L 3 0) 1 (m0.next + 1) i8 (.int (sbyte c)))
    (l23 : L[23]? = some (m0.next + 23)) (l24 : L[24]? = some (m0.next + 24)) (l25 : L[25]? = some (m0.next + 25))
    (l26 : L[26]? = some (m0.next + 26)) (l27 : L[27]? = some (m0.next + 27)) :
    Fin P o (St m k (F L 3 0)) (fun r m' => PushPost pb off s t c m0 vs0 r m' ∧ (s.push maximum c ≠ .trap → Granted o r)) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have len : 27 < L.length := Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at l27; cases l27
  -- `live 23`; `1` into it.
  obtain ⟨m1, R1, v23, I1, n1, e1⟩ := live_assign (P := P) (o := o) (k := k) (b := 3) (i := 0) (x := 23) (ty := u64)
    (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I rfl l23 rfl rfl
    (fun m1 _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
  generalize hL1 : L.set 23 m.next = L1 at R1 v23 I1
  have g1 : ∀ y, y ≠ 23 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 24`; `grownCapacity(1)` into it.
  obtain ⟨m2, st2, sl2, I2, n2, e2, -⟩ := live_val (P := P) (o := o) (k := k) (b := 3) (i := 2) (ty := u64) I1 rfl
    (by rw [g1 24 (by decide)]; exact l24) rfl
  generalize hL2 : L1.set 24 m1.next = L2 at st2 sl2 I2
  have g2 : ∀ y, y ≠ 24 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v02 : Val m2 (F L2 3 3) 0 m0.next .ptr (.ptr pb off 0) :=
    vmv v0 (by rw [g2 0 (by decide), g1 0 (by decide)]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have v12 : Val m2 (F L2 3 3) 1 (m0.next + 1) i8 (.int (sbyte c)) :=
    vmv v1 (by rw [g2 1 (by decide), g1 1 (by decide)]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have v232 : Val m2 (F L2 3 3) 23 m.next u64 (.int 1) :=
    vmv v23 (by rw [g2 23 (by decide)]) (by rw [e2 _ (by omega) (by omega)])
  have S2 : StrAt m2 pb off s t := strKeeps h0 fresh0 I2.keeps.all
  obtain ⟨n3, r3, m3, hp3, ha3⟩ := call_rule (o := o) (s := St m2 k (F L2 3 3)) (spec_gr pb off s t 1) rfl rfl rfl
    (by simp only [Mem.operands, v02.operand, v232.operand, Res.ok_bind, Res.pure_eq]; rfl) found_gr
    ⟨⟨I2.fresh, rfl, S2⟩, by decide⟩
  have R2 : Reach P o (St m k (F L 3 0)) (St m2 k (F L2 3 3)) := R1.step st2
  cases r3 with
  | trap => exact hp3.elim
  | unwind e =>
    obtain ⟨he, hg, -, L3⟩ := hp3
    have hs3 := ha3.unwind_eq
    rw [unwindInto_out rfl] at hs3
    have htr : s.push maximum c = .trap := by rw [push_full full, hg]; rfl
    exact (R2.trans ⟨n3, hs3⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inl ⟨he, htr⟩, intact_of (fr := F L2 3 3) (I2.loadsP L3) h0 fresh0⟩, fun h' => absurd htr h'⟩
  | ret rv =>
  cases rv with
  | none => exact hp3.elim
  | some w =>
  obtain ⟨g, hg, rfl, S3, L3⟩ := hp3
  obtain ⟨k3, hs3⟩ := ha3.ret_ex
  obtain ⟨gle, glt⟩ := grown_ok hg
  have sz := h0.rep.1
  have K3 := loads_all L3
  have hL3 := L3.next
  have hn2 := I2.next
  obtain ⟨m4, hw4, v24, o4, n4, f4, a4⟩ := (smvK (b' := 3) (i' := 3) sl2 K3 (by omega)).store (v := .int g)
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have I3 := I2.loadsP L3
  have I4 : Inv [] (fun _ => False) m0 m4 L2 := I3.local_ (fun b lt => o4 b (by omega)) (f4 I3.fresh) a4 (by omega)
  have R4 : Reach P o (St m k (F L 3 0)) (St m4 k3 (F L2 3 4)) :=
    (R2.trans ⟨n3, hs3⟩).step (step_resume_some rfl hw4)
  have mv4 : ∀ {y c ty v}, Val m2 (F L2 3 3) y c ty v → c < m2.next → c ≠ m1.next → Val m4 (F L2 3 4) y c ty v :=
    fun h lt ne => vmv (vmvK (b' := 3) (i' := 3) h rfl K3 lt) rfl (o4 _ ne)
  have v04 := mv4 v02 (by omega) (by omega)
  have v14 := mv4 v12 (by omega) (by omega)
  have S4 : StrAt m4 pb off s t := strKeeps h0 fresh0 I4.keeps.all
  have hm4 : m0.next + 30 ≤ m4.next := by have := L3.next; omega
  -- `live 25`, the `string_view`'s object.
  obtain ⟨m5, st5, own5, size5, I5, n5, e5⟩ := live_obj (P := P) (o := o) (k := k3) (b := 3) (i := 4) I4 rfl
    (by rw [g2 25 (by decide), g1 25 (by decide)]; exact l25) rfl
  generalize hL5 : L2.set 25 m4.next = L5 at st5 I5
  have g5 : ∀ y, y ≠ 25 → L5[y]? = L2[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have len2 : 25 < L2.length := by rw [← hL2, ← hL1]; simp; omega
  have l55 : L5[25]? = some m4.next := by rw [← hL5]; exact List.getElem?_set_self len2
  -- `live 26`, `&view` into it.
  obtain ⟨m6, R6, v26, I6, n6, e6⟩ := live_assign (P := P) (o := o) (k := k3) (b := 3) (i := 5) (x := 26) (ty := .ptr)
    (rv := .use (.addr 25)) (v := .ptr m4.next 0 0) I5 rfl
    (by rw [g5 26 (by decide), g2 26 (by decide), g1 26 (by decide)]; exact l26) rfl rfl
    (fun m1 _ => by
      have : (L5.set 26 m5.next)[25]? = some m4.next := by rw [List.getElem?_set_ne (by decide), l55]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL6 : L5.set 26 m5.next = L6 at R6 v26 I6
  have g6 : ∀ y, y ≠ 26 → L6[y]? = L5[y]? := fun y ne => by rw [← hL6, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 27`, `1` into it.
  obtain ⟨m7, R7, v27, I7, n7, e7⟩ := live_assign (P := P) (o := o) (k := k3) (b := 3) (i := 7) (x := 27) (ty := u64)
    (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I6 rfl
    (by rw [g6 27 (by decide), g5 27 (by decide), g2 27 (by decide), g1 27 (by decide)]; exact l27) rfl rfl
    (fun m1 _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
  generalize hL7 : L6.set 27 m6.next = L7 at R7 v27 I7
  have g7 : ∀ y, y ≠ 27 → L7[y]? = L6[y]? := fun y ne => by rw [← hL7, List.getElem?_set_ne (Ne.symm ne)]
  have e57 : ∀ c, c < m4.next → c ≠ m0.next + 25 → c ≠ m0.next + 26 → c ≠ m0.next + 27 → m7.blocks c = m4.blocks c :=
    fun c lt n25 n26 n27 => by
      rw [e7 c n27 (by omega), e6 c n26 (by omega), e5 c n25 (by omega)]
  have v07 : Val m7 (F L7 3 9) 0 m0.next .ptr (.ptr pb off 0) :=
    vmv v04 (by rw [g7 0 (by decide), g6 0 (by decide), g5 0 (by decide)]) (e57 _ (by omega) (by omega) (by omega) (by omega))
  have v17 : Val m7 (F L7 3 9) 1 (m0.next + 1) i8 (.int (sbyte c)) :=
    vmv v14 (by rw [g7 1 (by decide), g6 1 (by decide), g5 1 (by decide)]) (e57 _ (by omega) (by omega) (by omega) (by omega))
  have v247 : Val m7 (F L7 3 9) 24 m1.next u64 (.int g) :=
    vmv v24 (by rw [g7 24 (by decide), g6 24 (by decide), g5 24 (by decide)]) (e57 _ (by omega) (by omega) (by omega) (by omega))
  have v267 : Val m7 (F L7 3 9) 26 m5.next .ptr (.ptr m4.next 0 0) :=
    vmv v26 (by rw [g7 26 (by decide)]) (by rw [e7 _ (by omega) (by omega)])
  have v277 : Val m7 (F L7 3 9) 27 m6.next u64 (.int 1) := v27
  have own7 : m7.Own m4.next := Mem.Own.of_block_eq (by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)]) own5
  have size7 : (m7.blocks m4.next).size = 16 := by rw [e7 _ (by omega) (by omega), e6 _ (by omega) (by omega)]; exact size5
  have S7 : StrAt m7 pb off s t := strKeeps h0 fresh0 I7.keeps.all
  -- `string_view(&character, 1)` into the object.
  have ha1 : m7.operand (F L7 3 9) (.addr 1) = .ok (m7, .ptr (m0.next + 1) 0 0) := by
    simp only [Mem.operand, v17.loc.1]; rfl
  obtain ⟨n8, r8, m8, hp8, ha8⟩ := call_rule (o := o) (s := St m7 k3 (F L7 3 9))
    (spec_vc (.ptr m4.next 0 0) (.ptr (m0.next + 1) 0 0) 1) rfl rfl rfl
    (by simp only [Mem.operands, v267.operand, ha1, v277.operand, Res.ok_bind, Res.pure_eq]; rfl) found_vc
    ⟨I7.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own7.root 0, fun _ _ _ e => by cases e; rw [size7]; decide, rfl, by decide⟩
  cases r8 with
  | trap => exact hp8.elim
  | unwind _ => exact hp8.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp8.elim
  | none =>
  obtain ⟨rp, rn, W⟩ := hp8
  obtain ⟨k8, hs8⟩ := ha8.ret_ex
  have R8 : Reach P o (St m k (F L 3 0)) (St m8 k8 (F L7 3 10)) :=
    ((((R4.step st5).trans R6).trans R7).trans ⟨n8, hs8⟩).step (step_resume rfl)
  have hn7 := I7.next
  have K8 : KeepsAll m0.next m7 m8 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W.keeps.mono hn7) fun _ _ _ e => by cases e; omega
  have I8 : Inv [] (fun _ => False) m0 m8 L7 :=
    I7.call' (KeepsOut.of_all K8) (fun b lt d => W.keeps.dead b lt d) W.dead W.fresh W.next
  have mv8 : ∀ {y c ty v}, Val m7 (F L7 3 9) y c ty v → c < m7.next → c ≠ m4.next → Val m8 (F L7 3 10) y c ty v :=
    fun h lt ne => (h.of_keeps W.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v08 := mv8 v07 (by omega) (by omega)
  have v18 := mv8 v17 (by omega) (by omega)
  have v248 := mv8 v247 (by omega) (by omega)
  have v268 := mv8 v267 (by omega) (by omega)
  have own8 : m8.Own m4.next := W.keeps.own _ (by omega) own7
  have S8 : StrAt m8 pb off s t := strKeeps h0 fresh0 I8.keeps.all
  -- `reallocate(capacity, view)`.
  have rq : m8.read (.ptr m4.next (0 + 0) 0) .ptr = some (.ptr (m0.next + 1) 0 0) := rp
  have rl : m8.read (.ptr m4.next (0 + 8) 0) u64 = some (.int 1) := rn
  have owns_lt : ∀ hb, Owns m8 pb off hb → hb < m0.next := fun hb ow => by
    have : Owns m0 pb off hb := by
      unfold Owns at ow ⊢; rw [← I8.keeps.read pb _ 0 .ptr plt id (by simp)]; exact ow
    exact (h0.owns fresh0 this).2.2.1
  have tf : TextFrom m8 pb off (.ptr (m0.next + 1) 0 0) [c] := by
    refine ⟨rfl, fun x hx => by simp at hx; subst hx; exact cl, Or.inr ⟨m0.next + 1, 0, 0, rfl, v18.own.root.canRead 0,
      by rw [v18.size]; exact Nat.le_refl 1, fun j hj => ?_, by omega, fun hb ow => by have := owns_lt hb ow; omega⟩⟩
    simp at hj; subst hj; exact v18.read
  obtain ⟨n9, r9, m9, ⟨hp9, granted⟩, ha9⟩ := call_rule_oracle (o := o) (s := St m8 k8 (F L7 3 10))
    (spec_re pb off s t g (.ptr (m0.next + 1) 0 0) [c]) rfl rfl rfl
    (by simp only [Mem.operands, v08.operand, v248.operand, op_at' v268 own8 rq, op_at' v268 own8 rl, Res.ok_bind,
      Res.pure_eq]; rfl) found_re
    ⟨⟨I8.fresh, rfl, S8⟩, by simp; omega, glt, tf⟩
  have hn4 : m0.next ≤ m4.next := by have := L3.next; omega
  have hn8 : m4.next + 3 ≤ m8.next := by have := W.next; omega
  cases r9 with
  | trap => exact hp9.elim
  | unwind e =>
    obtain ⟨he, -, ka, fr9, dd9, nx9⟩ := hp9
    have hs9 := ha9.unwind_eq
    rw [unwindInto_out rfl] at hs9
    have I9 : Inv [] (fun _ => False) m0 m9 L7 := I8.call (KeepsOut.of_all ka) dd9 fr9 nx9
    refine (R8.trans ⟨n9, hs9⟩).done (r := .unwind e) ⟨rfl, rfl⟩
      ⟨⟨Or.inr ⟨he, by omega, ?_⟩, intact_of (fr := F L7 3 10) I9 h0 fresh0⟩, fun _ => granted⟩
    obtain ⟨s', hre, -⟩ := TbcDs.Str.reallocate_rep h0.rep [c] (cap := g) (by simp; omega)
    rw [push_full full, hg, Res.ok_bind, hre]; nofun
  | ret rv =>
  cases rv with
  | some _ => exact hp9.elim
  | none =>
  obtain ⟨s', hb, hre, S9, ow9, le9, freed9, mem9, RW⟩ := hp9
  obtain ⟨k9, hs9⟩ := ha9.ret_ex
  have l25' : L7[25]? = some m4.next := by rw [g7 25 (by decide), g6 25 (by decide)]; exact l55
  have st10 : P.step o (St m9 k9 (F L7 3 11)) = St (m9.endBlock m4.next) k9 (F L7 3 12) :=
    step_stmt rfl (by simp) (by simp only [Mem.exec, l25']; rfl)
  have st11 : P.step o (St (m9.endBlock m4.next) k9 (F L7 3 12)) =
      { mem := (m9.endBlock m4.next).release (F L7 3 12), made := k9, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R11 := (((R8.trans ⟨n9, hs9⟩).step (step_resume rfl)).step st10).step st11
  have locs : ∀ b ∈ L7, m0.next ≤ b ∧ b < m8.next := fun b hb => ⟨I8.above b hb, I8.below b hb⟩
  have rel : ∀ b, (b < m0.next ∨ m8.next ≤ b) →
      ((m9.endBlock m4.next).release (F L7 3 12)).blocks b = m9.blocks b := fun b hb => by
    rw [Mem.release_other _ (F L7 3 12) (fun hm => by have := locs b hm; omega), Mem.endBlock_other _ (by omega)]
  have owns_iff : ∀ b, Owns m8 pb off b ↔ Owns m0 pb off b := fun b => by
    unfold Owns; rw [I8.keeps.read pb _ 0 .ptr plt id (by simp)]
  refine R11.done (r := .ret none) ⟨rfl, rfl⟩ ⟨⟨s', by rw [push_full full, hg, Res.ok_bind]; exact hre, ?_,
    by rw [read_of_block_eq (rel pb (Or.inl plt)), mem9, I8.keeps.read pb _ 0 .ptr plt id (by simp)],
    ⟨?_, ?_, ?_, ?_, ?_⟩, Or.inr ⟨by omega, fun hb' ow => ?_, hb, ?_, by omega⟩⟩, fun _ _ _ e => by cases e⟩
  · refine strBlocks S9 (rel pb (Or.inl plt)) fun b ow => rel b (Or.inr ?_)
    unfold Owns at ow ow9; rw [ow9] at ow; cases ow; exact le9
  · exact (I8.keeps.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m0 pb off) (by simp) (by simp)).trans
      ((RW.keeps.mono I8.next).weaken (by simp) fun b o => (owns_iff b).1 o) |>.trans
      (KeepsOut.of_eq fun b lt => rel b (Or.inl lt))
  · intro hb' ow
    have hlt := (h0.owns fresh0 ow).2.2.1
    rcases RW.old hb' ((owns_iff hb').2 ow) with o9 | d9
    · left; unfold Owns at o9 ⊢; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact o9
    · right; rw [rel hb' (Or.inl hlt)]; exact d9
  · intro b le alv
    by_cases hm : b ∈ L7
    · rw [Mem.release_local _ (F L7 3 12) hm] at alv; cases alv
    · rw [Mem.release_other _ (F L7 3 12) hm] at alv
      by_cases e25 : b = m4.next
      · subst e25; simp [Mem.endBlock] at alv
      · rw [Mem.endBlock_other _ e25] at alv
        by_cases lt : b < m8.next
        · exfalso
          cases hm2 : (m8.blocks b).alive with
          | true => exact hm (I8.conf b le hm2)
          | false => rw [RW.keeps.dead b lt hm2] at alv; cases alv
        · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact RW.new b (by omega) alv
  · exact (RW.fresh.endBlock _).release _
  · simp only [Mem.release_next, Mem.endBlock_next]; have := RW.next; omega
  · rw [rel hb' (Or.inl (h0.owns fresh0 ow).2.2.1)]; exact freed9 hb' ((owns_iff hb').2 ow)
  · unfold Owns; rw [read_of_block_eq (rel pb (Or.inl plt))]; exact ow9

/-! ## On the heap with room: `storageOf(heap)[heap.size] = character; ++heap.size; ...= '\0'` -/

set_option maxHeartbeats 8000000 in
private theorem heap_room (P : Program)
    (found_st : P.find storageOfFn.name = some storageOfFn)
    (found_si : P.find operator__Fn_3.name = some operator__Fn_3)
    (spec_st : ∀ r pb off hb cap, Triple P storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap))
    (spec_si : ∀ r b o tg n i, Triple P operator__Fn_3 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {c : Char} {m0 m : Mem} {L : List Nat} {o : Oracle} {k : Nat}
    {vs0 : List Value} {b4 : Nat}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (cl : c.toNat < 256) (hs : s.heap = true)
    (room : s.size < s.bytes.cap)
    (I : Inv [] (fun _ => False) m0 m L) (hm : m0.next + 28 ≤ m.next)
    (v1 : Val m (F L 4 0) 1 (m0.next + 1) i8 (.int (sbyte c)))
    (v4 : Val m (F L 4 0) 4 b4 .ptr (.ptr pb (off + 8) 0)) (b4lo : m0.next + 28 ≤ b4) (b4hi : b4 < m.next)
    (l7 : L[7]? = some (m0.next + 7)) (l8 : L[8]? = some (m0.next + 8)) (l9 : L[9]? = some (m0.next + 9))
    (l10 : L[10]? = some (m0.next + 10)) (l11 : L[11]? = some (m0.next + 11)) (l12 : L[12]? = some (m0.next + 12))
    (l13 : L[13]? = some (m0.next + 13)) :
    Fin P o (St m k (F L 4 0)) (PushPost pb off s t c m0 vs0) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have sz := h0.rep.1
  obtain ⟨-, c1, c2, hb, hbne, r8, r16, r24, ht⟩ := h0.repr.resolve_left fun h => by rw [h.1] at hs; cases hs
  have hblt := own_lt ht.own fresh0
  have room' : t.length < s.bytes.cap := by omega
  obtain ⟨s', hpush, rep', hh', hc'⟩ := push_room h0.rep c room
  have fits0 := h0.fits
  have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m0 m' L' → ∀ b o ty, b < m0.next →
      m'.read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty := fun I' b o ty lt => I'.keeps.read b o 0 ty lt id (by simp)
  have ownI : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m0 m' L' →
      ∀ b, b < m0.next → m0.Own b → m'.Own b ∧ (m'.blocks b).size = (m0.blocks b).size :=
    fun I' b lt ow => ⟨I'.keeps.owned b lt id ow, (I'.keeps.root b _ lt id ow.root).2.1⟩
  -- `live 7`, `character` into it.
  obtain ⟨m1, R1, v7, I1, n1, e1⟩ := live_assign (P := P) (o := o) (k := k) (b := 4) (i := 0) (x := 7) (ty := i8)
    (rv := .use (.copy (.var 1))) (v := .int (sbyte c)) I rfl l7 rfl rfl
    (fun m1 e => rvalue_use (vmv (L' := L.set 7 m.next) (b' := 4) (i' := 1) v1 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (i8_holds c)
  generalize hL1 : L.set 7 m.next = L1 at R1 v7 I1
  have g1 : ∀ y, y ≠ 7 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 8`, the span.
  obtain ⟨m2, st2, own2, size2, I2, n2, e2⟩ := live_obj (P := P) (o := o) (k := k) (b := 4) (i := 2) I1 rfl
    (by rw [g1 8 (by decide)]; exact l8) rfl
  generalize hL2 : L1.set 8 m1.next = L2 at st2 I2
  have g2 : ∀ y, y ≠ 8 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have len1 : 8 < L1.length := by
    rw [← hL1, List.length_set]; exact Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at l8; cases l8
  have l88 : L2[8]? = some m1.next := by rw [← hL2]; exact List.getElem?_set_self len1
  -- `live 9`, `&span` into it.
  obtain ⟨m3, R3, v9, I3, n3, e3⟩ := live_assign (P := P) (o := o) (k := k) (b := 4) (i := 3) (x := 9) (ty := .ptr)
    (rv := .use (.addr 8)) (v := .ptr m1.next 0 0) I2 rfl (by rw [g2 9 (by decide), g1 9 (by decide)]; exact l9) rfl rfl
    (fun m' _ => by
      have : (L2.set 9 m2.next)[8]? = some m1.next := by rw [List.getElem?_set_ne (by decide), l88]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL3 : L2.set 9 m2.next = L3 at R3 v9 I3
  have g3 : ∀ y, y ≠ 9 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have v43 : Val m3 (F L3 4 5) 4 b4 .ptr (.ptr pb (off + 8) 0) :=
    vmv v4 (by rw [g3 4 (by decide), g2 4 (by decide), g1 4 (by decide)])
      (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  have v73 : Val m3 (F L3 4 5) 7 m.next i8 (.int (sbyte c)) :=
    vmv v7 (by rw [g3 7 (by decide), g2 7 (by decide)]) (by rw [e3 _ (by omega) (by omega), e2 _ (by omega) (by omega)])
  have eb8 : m3.blocks m1.next = m2.blocks m1.next := e3 _ (by omega) (by omega)
  have own83 : m3.Own m1.next := Mem.Own.of_block_eq eb8 own2
  have size83 : (m3.blocks m1.next).size = 16 := by rw [eb8]; exact size2
  -- `storageOf(heap)` into the span.
  have opb3 := ownI I3 pb plt h0.own
  have ohb3 := ownI I3 hb hblt ht.own
  obtain ⟨n4, r4, m4, hp4, ha4⟩ := call_rule (o := o) (s := St m3 k (F L3 4 5))
    (spec_st (.ptr m1.next 0 0) pb off hb s.bytes.cap) rfl rfl rfl
    (by simp only [Mem.operands, v9.operand, v43.operand, Res.ok_bind, Res.pure_eq]) found_st
    ⟨I3.fresh, rfl, opb3.1, by rw [opb3.2]; exact fits0, hbne, by unfold Owns; rw [rdI I3 _ _ _ plt]; exact r8,
     by rw [rdI I3 _ _ _ plt]; exact r24, c1, ohb3.1.1, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own83.root 0,
     fun _ _ _ e => by cases e; rw [size83]; decide, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega⟩
  cases r4 with
  | trap => exact hp4.elim
  | unwind _ => exact hp4.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp4.elim
  | none =>
  obtain ⟨rp4, rn4, W4⟩ := hp4
  obtain ⟨k4, hs4⟩ := ha4.ret_ex
  have R4 : Reach P o (St m k (F L 4 0)) (St m4 k4 (F L3 4 6)) :=
    (((R1.step st2).trans R3).trans ⟨n4, hs4⟩).step (step_resume rfl)
  have hn3 := I3.next
  have hW4 := W4.next
  have K4 : KeepsAll m0.next m3 m4 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W4.keeps.mono hn3) fun _ _ _ e => by cases e; omega
  have I4 : Inv [] (fun _ => False) m0 m4 L3 :=
    I3.call' (KeepsOut.of_all K4) (fun b lt d => W4.keeps.dead b lt d) W4.dead W4.fresh W4.next
  have mvW4 : ∀ {y c ty v}, Val m3 (F L3 4 5) y c ty v → c < m3.next → c ≠ m1.next → Val m4 (F L3 4 6) y c ty v :=
    fun h lt ne => (h.of_keeps W4.keeps lt fun _ _ _ e => by cases e; exact ne).retarget rfl rfl
  have v44 := mvW4 v43 (by omega) (by omega)
  have v74 := mvW4 v73 (by omega) (by omega)
  have v94 := mvW4 v9 (by omega) (by omega)
  have rd16_4 : m4.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
    rw [show off + 8 + 8 = off + 16 by omega, rdI I4 _ _ _ plt]; exact r16
  -- `live 10`, `span[heap.size]` into it.
  have l10' : L3[10]? = some (m0.next + 10) := by rw [g3 10 (by decide), g2 10 (by decide), g1 10 (by decide)]; exact l10
  obtain ⟨m5, k5, R5, v10, I5, KO5, lt5⟩ := live_call (P := P) (o := o) (k := k4) (b := 4) (i := 6) (x := 10)
    (ty := .ptr) (U := .ptr hb t.length 0) (vs := [.ptr m1.next 0 0, .int t.length]) I4 rfl l10' rfl rfl
    (fun m' e => by
      have ev9 := vmv (L' := L3.set 10 m4.next) (b' := 4) (i' := 7) v94 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have ev4 := vmv (L' := L3.set 10 m4.next) (b' := 4) (i' := 7) v44 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m4.blocks pb := e _ (by omega) (by omega)
      have ow' : m'.Own pb := Mem.Own.of_block_eq epb (ownI I4 pb plt h0.own).1
      simp only [Mem.operands, ev9.operand, op_at' ev4 ow' (by rw [read_of_block_eq epb]; exact rd16_4), Res.ok_bind,
        Res.pure_eq])
    found_si (spec_si (.ptr m1.next 0 0) hb 0 0 (s.bytes.cap + 1) t.length)
    (fun m' I' e => by
      have eb : m'.blocks m1.next = m4.blocks m1.next := e _ (by omega) (by omega)
      have oh := ownI I' hb hblt ht.own
      refine ⟨I'.fresh, rfl, by omega, canRead_of_block_eq eb W4.write.canRead,
        by rw [read_of_block_eq eb]; exact rp4, ?_, oh.1.1, by rw [oh.2, ht.size]; omega⟩
      show m'.read (.ptr m1.next (0 + 8) 0) u64 = _
      rw [read_of_block_eq eb]; exact rn4)
    (fun m1' r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some p => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨by simp, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  generalize hL5 : L3.set 10 m4.next = L5 at R5 v10 I5
  have g5 : ∀ y, y ≠ 10 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have hn4 := I4.next
  have v45 := vmvO (L' := L5) (b' := 4) (i' := 8) v44 (g5 4 (by decide)) KO5 (by omega) (by omega)
  have v75 := vmvO (L' := L5) (b' := 4) (i' := 8) v74 (g5 7 (by decide)) KO5 (by omega) (by omega)
  have K5 : KeepsAll m0.next m4 m5 := kclean KO5 (fun b lt => by omega) hn4
  have rd16_5 : m5.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
    rw [(K5 .null 0).read _ _ _ _ plt fun _ _ _ e => by cases e]; exact rd16_4
  -- `span[heap.size] = character`.
  let rsA : List (Value × Nat) :=
    [(.ptr pb (off + 16) 0, 8), (.ptr hb t.length 0, 1), (.ptr hb (t.length + 1) 0, 1)]
  have I5' : Inv rsA (fun _ => False) m0 m5 L5 := I5.weaken (by simp) (by simp)
  have ohb5 := ownI I5 hb hblt ht.own
  obtain ⟨m6, st6, hst6, rd6, own6, oth6⟩ := assign_at (P := P) (o := o) (k := k5) (L := L5) (b := 4) (i := 8)
    (r := 10) (off := 0) (ty := i8) (rv := .use (.copy (.var 7))) (v := .int (sbyte c)) rfl v10 ohb5.1
    (by rw [ohb5.2, ht.size]; show t.length + 0 + 1 ≤ _; omega) (rvalue_use v75.operand) (i8_holds c)
  have I6 : Inv rsA (fun _ => False) m0 m6 L5 :=
    I5'.store (p := .ptr hb t.length 0) (n := 1) hst6 (by simp [rsA]) (inside_ptr 1 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  -- `dead 8`.
  have l85 : L5[8]? = some m1.next := by rw [g5 8 (by decide), g3 8 (by decide)]; exact l88
  obtain ⟨st7, I7⟩ := step_dead (P := P) (o := o) (k := k5) (b := 4) (i := 9) I6 rfl l85
  -- `++heap.size`.
  have opb7 := ownI I7 pb plt h0.own
  have v47 : Val (m6.endBlock m1.next) (F L5 4 10) 4 b4 .ptr (.ptr pb (off + 8) 0) :=
    vmv v45 rfl (by rw [Mem.endBlock_other _ (by omega), oth6 _ (by omega)])
  have rd16_7 : (m6.endBlock m1.next).read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
    rw [read_endBlock_other (by omega), read_of_block_eq (oth6 _ hbne.symm)]; exact rd16_5
  obtain ⟨m8, st8, hst8, rd8, own8, oth8⟩ := assign_at (P := P) (o := o) (k := k5) (L := L5) (b := 4) (i := 10)
    (r := 4) (off := 8) (ty := u64) (rv := .binop .add ⟨64, false⟩ (.copy (.«at» 4 8 u64)) (.const 1))
    (v := .int ((t.length + 1 : Nat) : Int)) rfl v47 opb7.1
    (by rw [opb7.2]; show off + 8 + 8 + 8 ≤ _; omega)
    (rvalue_binop' (int_of_operand (op_at' v47 opb7.1 rd16_7)) (int_const 1)
      (TbcHeap.Lowered.VecInt.add_eval (b := 1) (by omega) (by decide) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have I8 : Inv rsA (fun _ => False) m0 m8 L5 :=
    I7.store (p := .ptr pb (off + 16) 0) (n := 8) hst8 (by simp [rsA]) (inside_ptr 8 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  have outsA : ∀ {b o : Nat} {ty : MemTy} (w : Nat), ty.width = w → (b ≠ pb ∨ o + w ≤ off + 16 ∨ off + 16 + 8 ≤ o) →
      (b ≠ hb ∨ o + w ≤ t.length ∨ t.length + 1 ≤ o) → (b ≠ hb ∨ o + w ≤ t.length + 1 ∨ t.length + 1 + 1 ≤ o) →
      ∀ r ∈ rsA, Outside r.1 r.2 b o ty := fun w hw a1 a2 a3 =>
    outs_cons (outside_ptr w hw a1) (outs_cons (outside_ptr w hw a2) (outs_cons (outside_ptr w hw a3) outs_nil))
  have v48 : Val m8 (F L5 4 11) 4 b4 .ptr (.ptr pb (off + 8) 0) := vmv v47 rfl (oth8 _ (by omega))
  -- `live 11`, the second span.
  have l11' : L5[11]? = some (m0.next + 11) := by
    rw [g5 11 (by decide), g3 11 (by decide), g2 11 (by decide), g1 11 (by decide)]; exact l11
  obtain ⟨m9, st9, own9, size9, I9, n9, e9⟩ := live_obj (P := P) (o := o) (k := k5) (b := 4) (i := 11) I8 rfl l11' rfl
  generalize hL9 : L5.set 11 m8.next = L9 at st9 I9
  have g9 : ∀ y, y ≠ 11 → L9[y]? = L5[y]? := fun y ne => by rw [← hL9, List.getElem?_set_ne (Ne.symm ne)]
  have len5 : 11 < L5.length := Nat.lt_of_not_le fun hh => by rw [List.getElem?_eq_none hh] at l11'; cases l11'
  have l119 : L9[11]? = some m8.next := by rw [← hL9]; exact List.getElem?_set_self len5
  have hn8 : m8.next = m5.next := by rw [store_next hst8, Mem.endBlock_next, store_next hst6]
  -- `live 12`, `&span` into it.
  obtain ⟨m10, R10, v12, I10, n10, e10⟩ := live_assign (P := P) (o := o) (k := k5) (b := 4) (i := 12) (x := 12)
    (ty := .ptr) (rv := .use (.addr 11)) (v := .ptr m8.next 0 0) I9 rfl
    (by rw [g9 12 (by decide), g5 12 (by decide), g3 12 (by decide), g2 12 (by decide), g1 12 (by decide)]; exact l12)
    rfl rfl
    (fun m' _ => by
      have : (L9.set 12 m9.next)[11]? = some m8.next := by rw [List.getElem?_set_ne (by decide), l119]
      simp only [Mem.rvalue, Mem.operand, this]; rfl) rfl
  generalize hL10 : L9.set 12 m9.next = L10 at R10 v12 I10
  have g10 : ∀ y, y ≠ 12 → L10[y]? = L9[y]? := fun y ne => by rw [← hL10, List.getElem?_set_ne (Ne.symm ne)]
  have v410 : Val m10 (F L10 4 14) 4 b4 .ptr (.ptr pb (off + 8) 0) :=
    vmv v48 (by rw [g10 4 (by decide), g9 4 (by decide)])
      (by rw [e10 _ (by omega) (by omega), e9 _ (by omega) (by omega)])
  have eb11 : m10.blocks m8.next = m9.blocks m8.next := e10 _ (by omega) (by omega)
  have own11 : m10.Own m8.next := Mem.Own.of_block_eq eb11 own9
  have size11 : (m10.blocks m8.next).size = 16 := by rw [eb11]; exact size9
  have T8a : KeepsOut m0.next m8 m10 [(.ptr hb (t.length + 1) 0, 1)] (fun _ => False) :=
    KeepsOut.of_eq fun b lt => by rw [e10 _ (by omega) (by omega), e9 _ (by omega) (by omega)]
  -- `storageOf(heap)` into the second span.
  have opb10 := ownI I10 pb plt h0.own
  have ohb10 := ownI I10 hb hblt ht.own
  obtain ⟨n11, r11, m11, hp11, ha11⟩ := call_rule (o := o) (s := St m10 k5 (F L10 4 14))
    (spec_st (.ptr m8.next 0 0) pb off hb s.bytes.cap) rfl rfl rfl
    (by simp only [Mem.operands, v12.operand, v410.operand, Res.ok_bind, Res.pure_eq]) found_st
    ⟨I10.fresh, rfl, opb10.1, by rw [opb10.2]; exact fits0, hbne,
     by unfold Owns; rw [I10.keeps.read pb _ 0 _ plt id (outsA 8 rfl (by omega) (by omega) (by omega))]; exact r8,
     by rw [I10.keeps.read pb _ 0 _ plt id (outsA 8 rfl (by omega) (by omega) (by omega))]; exact r24, c1, ohb10.1.1,
     TbcHeap.Lowered.BoxInt.Mem.Root.canWrite own11.root 0,
     fun _ _ _ e => by cases e; rw [size11]; decide, fun _ _ _ _ _ _ e e' => by cases e; cases e'; omega⟩
  cases r11 with
  | trap => exact hp11.elim
  | unwind _ => exact hp11.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp11.elim
  | none =>
  obtain ⟨rp11, rn11, W11⟩ := hp11
  obtain ⟨k11, hs11⟩ := ha11.ret_ex
  have hn10 := I10.next
  have hW11 := W11.next
  have K11 : KeepsAll m0.next m10 m11 := fun _ _ =>
    TbcHeap.Lowered.BoxInt.Keeps.away (W11.keeps.mono hn10) fun _ _ _ e => by cases e; omega
  have I11 : Inv rsA (fun _ => False) m0 m11 L10 :=
    I10.call' (KeepsOut.of_all K11) (fun b lt d => W11.keeps.dead b lt d) W11.dead W11.fresh W11.next
  have v411 : Val m11 (F L10 4 15) 4 b4 .ptr (.ptr pb (off + 8) 0) :=
    (v410.of_keeps W11.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have v1211 : Val m11 (F L10 4 15) 12 m9.next .ptr (.ptr m8.next 0 0) :=
    (v12.of_keeps W11.keeps (by omega) fun _ _ _ e => by cases e; omega).retarget rfl rfl
  have T8b : KeepsOut m0.next m8 m11 [(.ptr hb (t.length + 1) 0, 1)] (fun _ => False) := T8a.trans (KeepsOut.of_all K11)
  have rd16_11 : m11.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int (t.length + 1 : Nat)) := by
    rw [T8b.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)]; exact rd8
  -- `live 13`, `span[heap.size]` into it.
  have l13' : L10[13]? = some (m0.next + 13) := by
    rw [g10 13 (by decide), g9 13 (by decide), g5 13 (by decide), g3 13 (by decide), g2 13 (by decide),
      g1 13 (by decide)]; exact l13
  obtain ⟨m12, k12, R12, v13, I12, KO12, lt12⟩ := live_call (P := P) (o := o) (k := k11) (b := 4) (i := 15) (x := 13)
    (ty := .ptr) (U := .ptr hb (t.length + 1) 0) (vs := [.ptr m8.next 0 0, .int (t.length + 1 : Nat)]) I11 rfl l13' rfl rfl
    (fun m' e => by
      have ev12 := vmv (L' := L10.set 13 m11.next) (b' := 4) (i' := 16) v1211 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have ev4 := vmv (L' := L10.set 13 m11.next) (b' := 4) (i' := 16) v411 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m11.blocks pb := e _ (by omega) (by omega)
      have ow' : m'.Own pb := Mem.Own.of_block_eq epb (ownI I11 pb plt h0.own).1
      simp only [Mem.operands, ev12.operand, op_at' ev4 ow' (by rw [read_of_block_eq epb]; exact rd16_11), Res.ok_bind,
        Res.pure_eq])
    found_si (spec_si (.ptr m8.next 0 0) hb 0 0 (s.bytes.cap + 1) (t.length + 1))
    (fun m' I' e => by
      have eb : m'.blocks m8.next = m11.blocks m8.next := e _ (by omega) (by omega)
      have oh := ownI I' hb hblt ht.own
      refine ⟨I'.fresh, rfl, by omega, canRead_of_block_eq eb W11.write.canRead,
        by rw [read_of_block_eq eb]; exact rp11, ?_, oh.1.1, by rw [oh.2, ht.size]; omega⟩
      show m'.read (.ptr m8.next (0 + 8) 0) u64 = _
      rw [read_of_block_eq eb]; exact rn11)
    (fun m1' r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some p => obtain ⟨-, rfl, ld⟩ := hp; exact ⟨by simp, ld⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  generalize hL12 : L10.set 13 m11.next = L12 at R12 v13 I12
  have hn11 := I11.next
  have K12 : KeepsAll m0.next m11 m12 := kclean KO12 (fun b lt => by omega) hn11
  -- `span[heap.size] = '\0'`.
  have ohb12 := ownI I12 hb hblt ht.own
  obtain ⟨m13, st13, hst13, rd13, own13, oth13⟩ := assign_at (P := P) (o := o) (k := k12) (L := L12) (b := 4) (i := 17)
    (r := 13) (off := 0) (ty := i8) (rv := .use (.const 0)) (v := .int 0) rfl v13 ohb12.1
    (by rw [ohb12.2, ht.size]; show t.length + 1 + 0 + 1 ≤ _; omega) rvalue_const rfl
  have I13 : Inv rsA (fun _ => False) m0 m13 L12 :=
    I12.store (p := .ptr hb (t.length + 1) 0) (n := 1) hst13 (by simp [rsA]) (inside_ptr 1 rfl rfl (by omega) (by omega))
      ⟨_, _, _, rfl⟩
  -- `dead 11`, and the return.
  have l1112 : L12[11]? = some m8.next := by rw [← hL12, List.getElem?_set_ne (by decide), g10 11 (by decide)]; exact l119
  obtain ⟨st14, I14⟩ := step_dead (P := P) (o := o) (k := k12) (b := 4) (i := 18) I13 rfl l1112
  have st15 : P.step o (St (m13.endBlock m8.next) k12 (F L12 4 19)) =
      { mem := (m13.endBlock m8.next).release (F L12 4 19), made := k12, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R : Reach P o (St m k (F L 4 0)) _ :=
    R4.trans R5 |>.step st6 |>.step st7 |>.step st8 |>.step st9 |>.trans R10 |>.trans ⟨n11, hs11⟩
      |>.step (step_resume rfl) |>.trans R12 |>.step st13 |>.step st14 |>.step st15
  obtain ⟨KF, freshF, deadF, nextF⟩ := I14.release (fr := F L12 4 19) rfl
  have lowF : ∀ b, b < m0.next → ((m13.endBlock m8.next).release (F L12 4 19)).blocks b = m13.blocks b := fun b lt => by
    rw [release_low (fr := F L12 4 19) I14.above lt, Mem.endBlock_other _ (by omega)]
  have T8F : KeepsOut m0.next m8 ((m13.endBlock m8.next).release (F L12 4 19)) [(.ptr hb (t.length + 1) 0, 1)]
      (fun _ => False) :=
    ((T8b.trans (KeepsOut.of_all K12)).trans (KeepsOut.of_keeps (Keeps.of_store (p := .ptr hb (t.length + 1) 0) (n := 1) hst13 (inside_ptr 1 rfl rfl (by omega)
      (by omega)) ⟨_, _, _, rfl⟩) ⟨1, by simp, Nat.le_refl _⟩)).trans (KeepsOut.of_eq lowF)
  have T6F : KeepsOut m0.next m6 ((m13.endBlock m8.next).release (F L12 4 19))
      [(.ptr pb (off + 16) 0, 8), (.ptr hb (t.length + 1) 0, 1)] (fun _ => False) :=
    ((KeepsOut.of_eq fun b lt => Mem.endBlock_other _ (by omega)).trans (KeepsOut.of_keeps (Keeps.of_store (p := .ptr pb (off + 16) 0) (n := 8) hst8
      (inside_ptr 8 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩) ⟨8, by simp, Nat.le_refl _⟩)).trans
      (T8F.weaken (by simp) (by simp))
  have rdA : ∀ b o ty, b < m0.next → (∀ r ∈ rsA, Outside r.1 r.2 b o ty) →
      ((m13.endBlock m8.next).release (F L12 4 19)).read (.ptr b o 0) ty = m0.read (.ptr b o 0) ty :=
    fun b o ty lt out => KF.read b o 0 ty lt id out
  obtain ⟨q, rq, aq⟩ := h0.memory
  have memF : ((m13.endBlock m8.next).release (F L12 4 19)).read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr := by
    rw [← Nat.add_zero off, rdA pb _ _ plt (outsA 8 rfl (by omega) (by omega) (by omega))]
  have ownsF : ∀ hb', Owns m0 pb off hb' → Owns ((m13.endBlock m8.next).release (F L12 4 19)) pb off hb' := fun hb' ow => by
    unfold Owns at ow ⊢
    rw [rdA pb _ _ plt (outsA 8 rfl (by omega) (by omega) (by omega))]; exact ow
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', hpush, ⟨rep', bytes_push h0.bytes cl, KF.owned pb plt id h0.own,
    by rw [(KF.root pb _ plt id h0.own.root).2.1]; exact fits0, ⟨q, by rw [memF]; exact rq, aq⟩,
    Or.inr ⟨by rw [hh']; exact hs, by rw [hc']; exact c1, by rw [hc']; exact c2, hb, hbne,
      by rw [rdA pb _ _ plt (outsA 8 rfl (by omega) (by omega) (by omega))]; exact r8, ?_,
      by rw [hc', rdA pb _ _ plt (outsA 8 rfl (by omega) (by omega) (by omega))]; exact r24,
      ⟨KF.owned hb hblt id ht.own, by rw [KF.kind hb hblt]; exact ht.heap,
        by rw [(KF.root hb _ hblt id ht.own.root).2.1, hc']; exact ht.size, ⟨fun i hi => ?_, ?_⟩⟩⟩⟩, memF, ?_,
    Or.inl ⟨room, ownsF, deadF⟩⟩
  · rw [show off + 16 = off + 8 + 8 by omega, T8F.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)]
    simpa using rd8
  · simp only [List.length_append, List.length_singleton] at hi
    by_cases lt : i < t.length
    · rw [List.getElem_append_left lt, rdA hb _ _ hblt (outsA 1 rfl (by omega) (by omega) (by omega))]
      exact ht.text.1 i lt
    · obtain rfl : i = t.length := by omega
      rw [show (t ++ [c])[t.length]'(by simp) = c by simp, show 0 + t.length = t.length + 0 by omega,
        T6F.read hb _ 0 _ hblt id (outs_cons (outside_ptr 1 rfl (by omega)) (outs_cons (outside_ptr 1 rfl (by omega))
          outs_nil))]
      exact rd6
  · rw [List.length_append, List.length_singleton, show 0 + (t.length + 1) = t.length + 1 + 0 by omega,
      read_of_block_eq (lowF hb hblt)]
    exact rd13
  · refine ⟨KF.weaken' (fun r hr => ?_) (fun _ h => h.elim), fun hb' ow => Or.inl (ownsF hb' ow),
      fun b le alv => (by rw [deadF b le] at alv; cases alv), freshF, nextF⟩
    simp only [rsA, List.mem_cons, List.not_mem_nil, or_false] at hr
    rcases hr with rfl | rfl | rfl
    · exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩
    · exact Or.inr fun qb _ _ e => by cases e; exact r8
    · exact Or.inr fun qb _ _ e => by cases e; exact r8

/-! ## Inline with room: `atMut(size) = character; setInlineSize(size + 1)` -/

set_option maxHeartbeats 8000000 in
private theorem inline_room (P : Program)
    (found_am : P.find atMutFn_3.name = some atMutFn_3)
    (found_set : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (spec_am : ∀ b o tg i, Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (spec_set : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    {pb off : Nat} {s : TbcDs.Str} {t : List Char} {c : Char} {m0 m : Mem} {L : List Nat} {o : Oracle} {k : Nat}
    {vs0 : List Value} {b14 : Nat}
    (fresh0 : m0.Fresh) (h0 : StrAt m0 pb off s t) (cl : c.toNat < 256) (hs : s.heap = false)
    (room : s.size < s.bytes.cap)
    (I : Inv [] (fun _ => False) m0 m L) (hm : m0.next + 28 ≤ m.next)
    (v0 : Val m (F L 5 0) 0 m0.next .ptr (.ptr pb off 0))
    (v1 : Val m (F L 5 0) 1 (m0.next + 1) i8 (.int (sbyte c)))
    (v14 : Val m (F L 5 0) 14 b14 u64 (.int t.length)) (b14lo : m0.next + 28 ≤ b14) (b14hi : b14 < m.next)
    (l18 : L[18]? = some (m0.next + 18)) (l19 : L[19]? = some (m0.next + 19)) (l20 : L[20]? = some (m0.next + 20))
    (l21 : L[21]? = some (m0.next + 21)) (l22 : L[22]? = some (m0.next + 22)) :
    Fin P o (St m k (F L 5 0)) (PushPost pb off s t c m0 vs0) := by
  have plt := h0.lt fresh0
  have hn0 := I.next
  have sz := h0.rep.1
  have cap23 : s.bytes.cap = 23 := h0.rep.2.2.1 hs
  obtain ⟨-, ht, tg⟩ := h0.repr.resolve_right fun h => by rw [h.1] at hs; cases hs
  have nlt : t.length < 23 := by omega
  obtain ⟨s', hpush, rep', hh', -⟩ := push_room h0.rep c room
  have fits0 := h0.fits
  have ownI : ∀ {m' : Mem} {L' : List Nat} {rs : List (Value × Nat)}, Inv rs (fun _ => False) m0 m' L' →
      m'.Own pb ∧ (m'.blocks pb).size = (m0.blocks pb).size :=
    fun I' => ⟨I'.keeps.owned pb plt id h0.own, (I'.keeps.root pb _ plt id h0.own.root).2.1⟩
  -- `live 18`, `character` into it.
  obtain ⟨m1, R1, v18, I1, n1, e1⟩ := live_assign (P := P) (o := o) (k := k) (b := 5) (i := 0) (x := 18) (ty := i8)
    (rv := .use (.copy (.var 1))) (v := .int (sbyte c)) I rfl l18 rfl rfl
    (fun m1 e => rvalue_use (vmv (L' := L.set 18 m.next) (b' := 5) (i' := 1) v1 (List.getElem?_set_ne (by decide))
      (e _ (by omega) (by omega))).operand) (i8_holds c)
  generalize hL1 : L.set 18 m.next = L1 at R1 v18 I1
  have g1 : ∀ y, y ≠ 18 → L1[y]? = L[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  -- `live 19`, `&inline_` into it.
  have v01 : Val m1 (F L1 5 2) 0 m0.next .ptr (.ptr pb off 0) := vmv v0 (g1 0 (by decide)) (e1 _ (by omega) (by omega))
  obtain ⟨m2, R2, v19, I2, n2, e2⟩ := live_assign (P := P) (o := o) (k := k) (b := 5) (i := 2) (x := 19) (ty := .ptr)
    (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I1 rfl
    (by rw [g1 19 (by decide)]; exact l19) rfl rfl
    (fun m' e => by
      have ev := vmv (L' := L1.set 19 m1.next) (b' := 5) (i' := 3) v01 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have epb : m'.blocks pb = m1.blocks pb := e _ (by omega) (by omega)
      have ow := ownI I1
      exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact ow.1.1)
        (by rw [epb, ow.2]; omega))) rfl
  generalize hL2 : L1.set 19 m1.next = L2 at R2 v19 I2
  have g2 : ∀ y, y ≠ 19 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
  have v142 : Val m2 (F L2 5 4) 14 b14 u64 (.int t.length) :=
    vmv v14 (by rw [g2 14 (by decide), g1 14 (by decide)]) (by rw [e2 _ (by omega) (by omega), e1 _ (by omega) (by omega)])
  -- `live 20`, `atMut(size)` into it.
  obtain ⟨m3, k3, R3, v20, I3, KO3, lt3⟩ := live_call (P := P) (o := o) (k := k) (b := 5) (i := 4) (x := 20)
    (ty := .ptr) (U := .ptr pb (off + 8 + t.length) 0) (vs := [.ptr pb (off + 8) 0, .int t.length]) I2 rfl
    (by rw [g2 20 (by decide), g1 20 (by decide)]; exact l20) rfl rfl
    (fun m' e => by
      have ev19 := vmv (L' := L2.set 20 m2.next) (b' := 5) (i' := 5) v19 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      have ev14 := vmv (L' := L2.set 20 m2.next) (b' := 5) (i' := 5) v142 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))
      simp only [Mem.operands, ev19.operand, ev14.operand, Res.ok_bind, Res.pure_eq])
    found_am (spec_am pb (off + 8) 0 t.length)
    (fun m' I' e => ⟨I'.fresh, rfl, by omega, (ownI I').1.1, by rw [(ownI I').2]; omega⟩)
    (fun m1' r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some p =>
          obtain ⟨-, rfl, u⟩ := hp
          exact ⟨rfl, Loads.of_all (KeepsAll.of_blocks u.low) u.fresh u.next u.gone⟩
      | trap => exact absurd hp.1 (by omega)
      | unwind _ => exact hp.elim) rfl
  generalize hL3 : L2.set 20 m2.next = L3 at R3 v20 I3
  have g3 : ∀ y, y ≠ 20 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
  have hn2 := I2.next
  have v182 : Val m2 (F L2 5 4) 18 m.next i8 (.int (sbyte c)) := vmv v18 (g2 18 (by decide)) (e2 _ (by omega) (by omega))
  have v02 : Val m2 (F L2 5 4) 0 m0.next .ptr (.ptr pb off 0) := vmv v01 (g2 0 (by decide)) (e2 _ (by omega) (by omega))
  have v183 := vmvO (L' := L3) (b' := 5) (i' := 6) v182 (g3 18 (by decide)) KO3 (by omega) (by omega)
  have v03 := vmvO (L' := L3) (b' := 5) (i' := 6) v02 (g3 0 (by decide)) KO3 (by omega) (by omega)
  have v143 := vmvO (L' := L3) (b' := 5) (i' := 6) v142 (by rw [g3 14 (by decide)]) KO3 (by omega) (by omega)
  -- `atMut(size) = character`.
  let rsI : List (Value × Nat) :=
    [(.ptr pb (off + 8 + t.length) 0, 1), (.ptr pb (off + 8 + (t.length + 1)) 0, 1), (.ptr pb (off + 31) 0, 1)]
  have I3' : Inv rsI (fun _ => False) m0 m3 L3 := I3.weaken (by simp) (by simp)
  have opb3 := ownI I3
  obtain ⟨m4, st4, hst4, rd4, own4, oth4⟩ := assign_at (P := P) (o := o) (k := k3) (L := L3) (b := 5) (i := 6)
    (r := 20) (off := 0) (ty := i8) (rv := .use (.copy (.var 18))) (v := .int (sbyte c)) rfl v20 opb3.1
    (by rw [opb3.2]; show off + 8 + t.length + 0 + 1 ≤ _; omega) (rvalue_use v183.operand) (i8_holds c)
  have I4 : Inv rsI (fun _ => False) m0 m4 L3 :=
    I3'.store (p := .ptr pb (off + 8 + t.length) 0) (n := 1) hst4 (by simp [rsI])
      (inside_ptr 1 rfl rfl (by omega) (by omega)) ⟨_, _, _, rfl⟩
  have hn4 : m4.next = m3.next := store_next hst4
  -- `live 21`, `1`; `live 22`, `size + 1`.
  obtain ⟨m5, R5, v21, I5, n5, e5⟩ := live_assign (P := P) (o := o) (k := k3) (b := 5) (i := 7) (x := 21) (ty := u64)
    (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) I4 rfl
    (by rw [g3 21 (by decide), g2 21 (by decide), g1 21 (by decide)]; exact l21) rfl rfl
    (fun m1 _ => rvalue_cast_eq (int_const 1) (by decide)) (by decide)
  generalize hL5 : L3.set 21 m4.next = L5 at R5 v21 I5
  have g5 : ∀ y, y ≠ 21 → L5[y]? = L3[y]? := fun y ne => by rw [← hL5, List.getElem?_set_ne (Ne.symm ne)]
  have v145 : Val m5 (F L5 5 9) 14 b14 u64 (.int t.length) :=
    vmv v143 (g5 14 (by decide)) (by rw [e5 _ (by omega) (by omega), oth4 _ (by omega)])
  obtain ⟨m6, R6, v22, I6, n6, e6⟩ := live_assign (P := P) (o := o) (k := k3) (b := 5) (i := 9) (x := 22) (ty := u64)
    (rv := .binop .add ⟨64, false⟩ (.copy (.var 14)) (.copy (.var 21))) (v := .int ((t.length + 1 : Nat) : Int)) I5 rfl
    (by rw [g5 22 (by decide), g3 22 (by decide), g2 22 (by decide), g1 22 (by decide)]; exact l22) rfl rfl
    (fun m' e => rvalue_binop'
      (vmv (L' := L5.set 22 m5.next) (b' := 5) (i' := 10) v145 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).int
      (vmv (L' := L5.set 22 m5.next) (b' := 5) (i' := 10) v21 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).int
      (TbcHeap.Lowered.VecInt.add_eval (b := 1) (by omega) (by decide) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  generalize hL6 : L5.set 22 m5.next = L6 at R6 v22 I6
  have v06 : Val m6 (F L6 5 11) 0 m0.next .ptr (.ptr pb off 0) :=
    vmv v03 (by rw [← hL6, List.getElem?_set_ne (by decide), g5 0 (by decide)])
      (by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega), oth4 _ (by omega)])
  -- `setInlineSize(size + 1)`.
  have opb6 := ownI I6
  obtain ⟨n7, r7, m7, hp7, ha7⟩ := call_rule (o := o) (s := St m6 k3 (F L6 5 11)) (spec_set pb off (t.length + 1))
    rfl rfl rfl (by simp only [Mem.operands, v06.operand, v22.operand, Res.ok_bind, Res.pure_eq]) found_set
    ⟨I6.fresh, rfl, opb6.1, by rw [opb6.2]; exact fits0, by omega⟩
  cases r7 with
  | trap => exact absurd hp7.1 (by omega)
  | unwind _ => exact hp7.elim
  | ret rv =>
  cases rv with
  | some _ => exact hp7.elim
  | none =>
  obtain ⟨-, rnul, rtag, -, KO7, fresh7, dead7, next7⟩ := hp7
  obtain ⟨k7, hs7⟩ := ha7.ret_ex
  have I7 : Inv rsI (fun _ => False) m0 m7 L6 := I6.call (KO7.weaken (fun r hr => ⟨r.2, by
    simp only [List.mem_cons, List.not_mem_nil, or_false] at hr; rcases hr with rfl | rfl <;> simp [rsI], Nat.le_refl _⟩)
    (by simp)) dead7 fresh7 next7
  have st8 : P.step o (St m7 k7 (F L6 5 12)) =
      { mem := m7.release (F L6 5 12), made := k7, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have R : Reach P o (St m k (F L 5 0)) _ :=
    R1.trans R2 |>.trans R3 |>.step st4 |>.trans R5 |>.trans R6 |>.trans ⟨n7, hs7⟩ |>.step (step_resume rfl) |>.step st8
  obtain ⟨KF, freshF, deadF, nextF⟩ := I7.release (fr := F L6 5 12) rfl
  have hn6 := I6.next
  have lowF : ∀ b, b < m0.next → (m7.release (F L6 5 12)).blocks b = m7.blocks b := fun b lt =>
    release_low (fr := F L6 5 12) I7.above lt
  have T4F : KeepsOut m0.next m4 (m7.release (F L6 5 12))
      [(.ptr pb (off + 8 + (t.length + 1)) 0, 1), (.ptr pb (off + 31) 0, 1)] (fun _ => False) :=
    ((KeepsOut.of_eq fun b lt => by rw [e6 _ (by omega) (by omega), e5 _ (by omega) (by omega)]).trans
      (KO7.mono hn6)).trans (KeepsOut.of_eq lowF)
  have outsI : ∀ {o' : Nat}, o' + 1 ≤ off + 8 + t.length →
      ∀ r ∈ rsI, Outside r.1 r.2 pb o' i8 := fun h =>
    outs_cons (outside_ptr 1 rfl (by omega)) (outs_cons (outside_ptr 1 rfl (by omega))
      (outs_cons (outside_ptr 1 rfl (by omega)) outs_nil))
  obtain ⟨q, rq, aq⟩ := h0.memory
  have memF : (m7.release (F L6 5 12)).read (.ptr pb off 0) .ptr = m0.read (.ptr pb off 0) .ptr := by
    rw [← Nat.add_zero off, KF.read pb _ 0 _ plt id (outs_cons (outside_ptr 8 rfl (by omega))
      (outs_cons (outside_ptr 8 rfl (by omega)) (outs_cons (outside_ptr 8 rfl (by omega)) outs_nil)))]
  have noOwn : ∀ hb', ¬Owns m0 pb off hb' := fun hb' ow => absurd (h0.owns fresh0 ow).1 (by rw [hs]; decide)
  refine R.done (r := .ret none) ⟨rfl, rfl⟩ ⟨s', hpush, ⟨rep', bytes_push h0.bytes cl, KF.owned pb plt id h0.own,
    by rw [(KF.root pb _ plt id h0.own.root).2.1]; exact fits0, ⟨q, by rw [memF]; exact rq, aq⟩,
    Or.inl ⟨by rw [hh']; exact hs, ⟨fun i hi => ?_, ?_⟩, ?_⟩⟩, memF, ?_,
    Or.inl ⟨room, fun hb' ow => (noOwn hb' ow).elim, deadF⟩⟩
  · simp only [List.length_append, List.length_singleton] at hi
    by_cases lt : i < t.length
    · rw [List.getElem_append_left lt, KF.read pb _ 0 _ plt id (outsI (by omega))]
      exact ht.1 i lt
    · obtain rfl : i = t.length := by omega
      rw [show (t ++ [c])[t.length]'(by simp) = c by simp, show off + 8 + t.length = off + 8 + t.length + 0 by omega,
        T4F.read pb _ 0 _ plt id (outs_cons (outside_ptr 1 rfl (by omega)) (outs_cons (outside_ptr 1 rfl (by omega))
          outs_nil))]
      exact rd4
  · rw [List.length_append, List.length_singleton, read_of_block_eq (lowF pb plt)]
    exact rnul
  · rw [List.length_append, List.length_singleton, read_of_block_eq (lowF pb plt)]
    exact rtag
  · refine ⟨KF.weaken' (fun r hr => ?_) (fun _ h => h.elim),
      fun hb' ow => (noOwn hb' ow).elim, fun b le alv => (by rw [deadF b le] at alv; cases alv), freshF, nextF⟩
    simp only [rsI, List.mem_cons, List.not_mem_nil, or_false] at hr
    rcases hr with rfl | rfl | rfl <;>
      exact Or.inl ⟨(.ptr pb off 0, 32), by simp, within_ptr (by omega) (by omega)⟩

/-! ## `push(char)` -/

set_option maxHeartbeats 8000000 in
/-- `push(character)`: on the heap or inline with room, in place; without, in grown storage. -/
theorem push_oracle (P : Program)
    (found_oh : P.find onHeapFn.name = some onHeapFn) (found_tag : P.find tagFn.name = some tagFn)
    (found_st : P.find storageOfFn.name = some storageOfFn)
    (found_si : P.find operator__Fn_3.name = some operator__Fn_3)
    (found_am : P.find atMutFn_3.name = some atMutFn_3)
    (found_set : P.find setInlineSizeFn.name = some setInlineSizeFn)
    (found_gr : P.find grownCapacityFn_2.name = some grownCapacityFn_2)
    (found_vc : P.find basic_string_viewFn.name = some basic_string_viewFn)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_oh : ∀ pb off s t, Triple P onHeapFn (StrPre pb off s t []) (OnHeapPost pb off s t))
    (spec_tag : ∀ pb off s t, Triple P tagFn (StrPre pb off s t []) (TagPost pb off s t))
    (spec_st : ∀ r pb off hb cap, Triple P storageOfFn (StoragePre r pb off hb cap) (StoragePost r hb cap))
    (spec_si : ∀ r b o tg n i, Triple P operator__Fn_3 (SpanIndexPre r b o tg n i) (SpanIndexPost b o tg n i))
    (spec_am : ∀ b o tg i, Triple P atMutFn_3 (ArrIndexPre b o tg i) (ArrIndexPost b o tg i))
    (spec_set : ∀ pb off n, Triple P setInlineSizeFn (SetInlinePre pb off n) (SetInlinePost pb off n))
    (spec_gr : ∀ pb off s t a, Triple P grownCapacityFn_2 (GrownPre pb off s t a) (GrownPost pb off s t a))
    (spec_vc : ∀ r p n, Triple P basic_string_viewFn (ViewCtorPre r p n) (ViewCtorPost r p n))
    (spec_re : ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r)) :
    ∀ pb off s t c, TripleO P pushFn_2 (PushPre pb off s t c)
      (fun o m vs r m' => PushPost pb off s t c m vs r m' ∧ (s.push maximum c ≠ .trap → Granted o r)) := by
  intro pb off s t c orc m vs k ⟨⟨fresh, hvs, h⟩, cl⟩
  subst hvs
  have plt := h.lt fresh
  have sz := h.rep.1
  have acc : pushFn_2.accepts [.ptr pb off 0, .int (sbyte c)] = true := by
    simp [Func.accepts, pushFn_2, MemTy.admits, i8_holds]
  have v0 : Val (m.allocLocals pushFn_2.locals [.ptr pb off 0, .int (sbyte c)]).1 (F (List.range' m.next 28) 0 0) 0
      m.next .ptr (.ptr pb off 0) := enter_param rfl rfl
  have v1 : Val (m.allocLocals pushFn_2.locals [.ptr pb off 0, .int (sbyte c)]).1 (F (List.range' m.next 28) 0 0) 1
      (m.next + 1) i8 (.int (sbyte c)) := enter_param rfl rfl (i8_holds c)
  have I0 : Inv [] (fun _ => False) m (m.allocLocals pushFn_2.locals [.ptr pb off 0, .int (sbyte c)]).1
      (List.range' m.next 28) := Inv.enter fresh
  have nextE : (m.allocLocals pushFn_2.locals [.ptr pb off 0, .int (sbyte c)]).1.next = m.next + 28 := by
    rw [enter_next]; rfl
  rw [enter_call k acc]
  change Fin P orc (St _ k (F (List.range' m.next 28) 0 0))
    (fun r m' => PushPost pb off s t c m _ r m' ∧ (s.push maximum c ≠ .trap → Granted orc r))
  generalize (m.allocLocals pushFn_2.locals [.ptr pb off 0, .int (sbyte c)]).1 = mE at v0 v1 I0 nextE ⊢
  generalize hL0 : List.range' m.next 28 = L0 at v0 v1 I0 ⊢
  have l0 : ∀ x, x < 28 → L0[x]? = some (m.next + x) := fun x hx => by
    rw [← hL0, List.getElem?_range' hx, Nat.one_mul]
  -- `live 2`, `onHeap()` into it.
  obtain ⟨m1, k1, R1, v2, I1, KO1, lt1⟩ := live_call (P := P) (o := orc) (k := k) (b := 0) (i := 0) (x := 2) (ty := bool)
    (U := .int (if s.heap then 1 else 0)) (vs := [.ptr pb off 0]) I0 rfl (l0 2 (by decide)) rfl rfl
    (fun m' e => by
      simp only [Mem.operands, (vmv (L' := L0.set 2 mE.next) (b' := 0) (i' := 1) v0 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
    found_oh (spec_oh pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, strKeeps h fresh I'.keeps.all⟩)
    (fun _ r m' hp => by
      cases r with
      | ret v =>
        cases v with
        | none => exact hp.elim
        | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
      | trap => exact hp.elim
      | unwind _ => exact hp.elim)
    (by split <;> rfl)
  generalize hL1 : L0.set 2 mE.next = L1 at R1 v2 I1
  have g1 : ∀ y, y ≠ 2 → L1[y]? = L0[y]? := fun y ne => by rw [← hL1, List.getElem?_set_ne (Ne.symm ne)]
  have v01 := vmvO (L' := L1) (b' := 0) (i' := 2) v0 (g1 0 (by decide)) KO1 (by omega) (by omega)
  have v11 := vmvO (L' := L1) (b' := 0) (i' := 2) v1 (g1 1 (by decide)) KO1 (by omega) (by omega)
  cases hs : s.heap
  · -- Inline: `size = 23 - tag()`.
    have stB : P.step orc (St m1 k1 (F L1 0 2)) = St m1 k1 (F L1 2 0) := by
      rw [step_branch' rfl v2.int]; simp [hs]; rfl
    have cap23 : s.bytes.cap = 23 := h.rep.2.2.1 hs
    have nle : t.length ≤ 23 := by have := h.rep.2.1; omega
    obtain ⟨m2, st2, sl14, I2, n2, e2, -⟩ := live_val (P := P) (o := orc) (k := k1) (b := 2) (i := 0) (ty := u64) I1 rfl
      (by rw [g1 14 (by decide)]; exact l0 14 (by decide)) rfl
    generalize hL2 : L1.set 14 m1.next = L2 at st2 sl14 I2
    have g2 : ∀ y, y ≠ 14 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
    have v02 : Val m2 (F L2 2 1) 0 m.next .ptr (.ptr pb off 0) := vmv v01 (g2 0 (by decide)) (e2 _ (by omega) (by omega))
    have v12 : Val m2 (F L2 2 1) 1 (m.next + 1) i8 (.int (sbyte c)) :=
      vmv v11 (g2 1 (by decide)) (e2 _ (by omega) (by omega))
    obtain ⟨m3, k3, R3, v15, I3, KO3, lt3⟩ := live_call (P := P) (o := orc) (k := k1) (b := 2) (i := 1) (x := 15)
      (ty := u64) (U := .int (tagOf s)) (vs := [.ptr pb off 0]) I2 rfl
      (by rw [g2 15 (by decide), g1 15 (by decide)]; exact l0 15 (by decide)) rfl rfl
      (fun m' e => by
        simp only [Mem.operands, (vmv (L' := L2.set 15 m2.next) (b' := 2) (i' := 2) v02 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).operand, Res.ok_bind, Res.pure_eq])
      found_tag (spec_tag pb off s t) (fun m' I' _ => ⟨I'.fresh, rfl, strKeeps h fresh I'.keeps.all⟩)
      (fun _ r m' hp => by
        cases r with
        | ret v =>
          cases v with
          | none => exact hp.elim
          | some v => obtain ⟨rfl, -, ld⟩ := hp; exact ⟨rfl, ld⟩
        | trap => exact hp.elim
        | unwind _ => exact hp.elim)
      (by simp [MemTy.admits, IntTy.holds, tagOf, hs]; omega)
    generalize hL3 : L2.set 15 m2.next = L3 at R3 v15 I3
    have g3 : ∀ y, y ≠ 15 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
    have tle : tagOf s = 23 - t.length := by simp [tagOf, hs, sz]
    -- `live 16`, `23 - tag` into it.
    obtain ⟨m4, R4, v16, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k3) (b := 2) (i := 3) (x := 16) (ty := u64)
      (rv := .binop .sub ⟨64, false⟩ (.const 23) (.copy (.var 15))) (v := .int (t.length : Nat)) I3 rfl
      (by rw [g3 16 (by decide), g2 16 (by decide), g1 16 (by decide)]; exact l0 16 (by decide)) rfl rfl
      (fun m' e => rvalue_binop' (int_const 23)
        (vmv (L' := L3.set 16 m3.next) (b' := 2) (i' := 4) v15 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).int
        (by
          have := TbcHeap.Lowered.VecInt.sub_eval (a := 23) (b := tagOf s) (by decide) (by omega)
          rw [show 23 - tagOf s = t.length by omega] at this; exact this))
      (by simp [MemTy.admits, IntTy.holds]; omega)
    generalize hL4 : L3.set 16 m3.next = L4 at R4 v16 I4
    have g4 : ∀ y, y ≠ 16 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    have hn2 := I2.next
    -- `size = 23 - tag`.
    have sl144 : Slot m4 (F L4 2 5) 14 m1.next u64 :=
      smv (smvO (L' := L3) (b' := 2) (i' := 3) sl14 (g3 14 (by decide)) KO3 (by omega) (by omega))
        (g4 14 (by decide)) (e4 _ (by omega) (by omega))
    obtain ⟨m5, hw5, v14, o5, nn5, f5, a5⟩ := sl144.store (v := .int (t.length : Nat))
      (by simp [MemTy.admits, IntTy.holds]; omega)
    have st5 : P.step orc (St m4 k3 (F L4 2 5)) = St m5 k3 (F L4 2 6) :=
      step_stmt rfl (by simp) (exec_assign (rvalue_use v16.operand) hw5)
    have hn4 := I4.next
    have I5 : Inv [] (fun _ => False) m m5 L4 := I4.local_ (fun b lt => o5 b (by omega)) (f5 I4.fresh) a5 (by omega)
    -- `live 17`, `size < 23` into it.
    obtain ⟨m6, R6, v17, I6, n6, e6⟩ := live_assign (P := P) (o := orc) (k := k3) (b := 2) (i := 6) (x := 17) (ty := bool)
      (rv := .binop .lt ⟨64, false⟩ (.copy (.var 14)) (.const 23)) (v := .int (if t.length < 23 then 1 else 0)) I5 rfl
      (by rw [g4 17 (by decide), g3 17 (by decide), g2 17 (by decide), g1 17 (by decide)]; exact l0 17 (by decide)) rfl rfl
      (fun m' e => rvalue_binop'
        (vmv (L' := L4.set 17 m5.next) (b' := 2) (i' := 7) v14 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))).int (int_const 23)
        (TbcHeap.Lowered.VecInt.lt_eval (b := 23) (by omega) (by decide)))
      (by split <;> rfl)
    generalize hL6 : L4.set 17 m5.next = L6 at R6 v17 I6
    have gg : ∀ y, y ≠ 2 → y ≠ 14 → y ≠ 15 → y ≠ 16 → y ≠ 17 → L6[y]? = L0[y]? := fun y a b c d e => by
      rw [← hL6, List.getElem?_set_ne (Ne.symm e), g4 y d, g3 y c, g2 y b, g1 y a]
    have hn3 := I3.next
    have mv : ∀ {y cc ty v}, Val m2 (F L2 2 1) y cc ty v → y ≠ 15 → y ≠ 16 → y ≠ 17 → cc < m2.next →
        cc ≠ m.next + 15 → cc ≠ m.next + 16 → cc ≠ m.next + 17 → cc ≠ m1.next → Val m6 (F L6 2 8) y cc ty v :=
      fun hv a b d lt n15 n16 n17 n1 =>
        vmv (vmv (L' := L4) (b' := 2) (i' := 5)
          (vmv (L' := L4) (b' := 2) (i' := 5) (vmvO (L' := L3) (b' := 2) (i' := 3) hv (g3 _ a) KO3 lt n15) (g4 _ b)
            (e4 _ n16 (by omega))) rfl (o5 _ n1))
          (by rw [← hL6, List.getElem?_set_ne (Ne.symm d)]) (e6 _ n17 (by omega))
    have v06 := mv v02 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega) (by omega)
    have v16 := mv v12 (by decide) (by decide) (by decide) (by omega) (by omega) (by omega) (by omega) (by omega)
    have v146 : Val m6 (F L6 2 8) 14 m1.next u64 (.int t.length) :=
      vmv v14 (by rw [← hL6, List.getElem?_set_ne (by decide)]) (e6 _ (by omega) (by omega))
    have R6' : Reach P orc (St mE k (F L0 0 0)) (St m6 k3 (F L6 2 8)) :=
      R1.step stB |>.step st2 |>.trans R3 |>.trans R4 |>.step st5 |>.trans R6
    have lg : ∀ y, 18 ≤ y → y < 28 → L6[y]? = some (m.next + y) := fun y a b => by
      rw [gg y (by omega) (by omega) (by omega) (by omega) (by omega)]; exact l0 y b
    by_cases room : s.size < s.bytes.cap
    · have stB2 : P.step orc (St m6 k3 (F L6 2 8)) = St m6 k3 (F L6 5 0) := by
        rw [step_branch' rfl v17.int]; simp [show t.length < 23 by omega]; rfl
      exact (R6'.step stB2).fin ((inline_room P found_am found_set spec_am spec_set fresh h cl hs room I6 (by omega)
        (v06.retarget rfl rfl) (v16.retarget rfl rfl) (v146.retarget rfl rfl) (by omega) (by omega)
        (lg 18 (by decide) (by decide)) (lg 19 (by decide) (by decide)) (lg 20 (by decide) (by decide))
        (lg 21 (by decide) (by decide)) (lg 22 (by decide) (by decide))).mono fun _ _ p => ⟨p, p.granted orc room⟩)
    · have stB3 : P.step orc (St m6 k3 (F L6 2 8)) = St m6 k3 (F L6 3 0) := by
        rw [step_branch' rfl v17.int]; simp [show ¬t.length < 23 by omega]; rfl
      exact (R6'.step stB3).fin (grow_path P found_gr found_vc found_re spec_gr spec_vc spec_re fresh h cl room I6
        (by omega) (v06.retarget rfl rfl) (v16.retarget rfl rfl)
        (lg 23 (by decide) (by decide)) (lg 24 (by decide) (by decide)) (lg 25 (by decide) (by decide))
        (lg 26 (by decide) (by decide)) (lg 27 (by decide) (by decide)))
  · -- On the heap: `heap.size < capacity`.
    have stB : P.step orc (St m1 k1 (F L1 0 2)) = St m1 k1 (F L1 1 0) := by
      rw [step_branch' rfl v2.int]; simp [hs]; rfl
    obtain ⟨-, c1, c2, hb, hbne, r8, r16, r24, ht⟩ := h.repr.resolve_left fun h' => by rw [h'.1] at hs; cases hs
    have rdI : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m m' L' → ∀ b o ty, b < m.next →
        m'.read (.ptr b o 0) ty = m.read (.ptr b o 0) ty := fun I' b o ty lt => I'.keeps.read b o 0 ty lt id (by simp)
    have ownP : ∀ {m' : Mem} {L' : List Nat}, Inv [] (fun _ => False) m m' L' →
        m'.Own pb ∧ (m'.blocks pb).size = (m.blocks pb).size :=
      fun I' => ⟨I'.keeps.owned pb plt id h.own, (I'.keeps.root pb _ plt id h.own.root).2.1⟩
    have fits0 := h.fits
    have tcap : t.length ≤ s.bytes.cap := by have := h.rep.2.1; omega
    -- `live 3`, `&heap_` into it.
    obtain ⟨m2, R2, v3, I2, n2, e2⟩ := live_assign (P := P) (o := orc) (k := k1) (b := 1) (i := 0) (x := 3) (ty := .ptr)
      (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I1 rfl
      (by rw [g1 3 (by decide)]; exact l0 3 (by decide)) rfl rfl
      (fun m' e => by
        have ev := vmv (L' := L1.set 3 m1.next) (b' := 1) (i' := 1) v01 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have epb : m'.blocks pb = m1.blocks pb := e _ (by omega) (by omega)
        have ow := ownP I1
        exact rvalue_offset ev.loc ev.own ev.read (offset_in 8 (by rw [epb]; exact ow.1.1)
          (by rw [epb, ow.2]; omega))) rfl
    generalize hL2 : L1.set 3 m1.next = L2 at R2 v3 I2
    have g2 : ∀ y, y ≠ 3 → L2[y]? = L1[y]? := fun y ne => by rw [← hL2, List.getElem?_set_ne (Ne.symm ne)]
    -- `live 4`, `auto& heap` into it.
    obtain ⟨m3, R3, v4, I3, n3, e3⟩ := live_assign (P := P) (o := orc) (k := k1) (b := 1) (i := 2) (x := 4) (ty := .ptr)
      (rv := .use (.copy (.var 3))) (v := .ptr pb (off + 8) 0) I2 rfl
      (by rw [g2 4 (by decide), g1 4 (by decide)]; exact l0 4 (by decide)) rfl rfl
      (fun m' e => rvalue_use (vmv (L' := L2.set 4 m2.next) (b' := 1) (i' := 3) v3 (List.getElem?_set_ne (by decide))
        (e _ (by omega) (by omega))).operand) rfl
    generalize hL3 : L2.set 4 m2.next = L3 at R3 v4 I3
    have g3 : ∀ y, y ≠ 4 → L3[y]? = L2[y]? := fun y ne => by rw [← hL3, List.getElem?_set_ne (Ne.symm ne)]
    -- `live 5`, the capacity into it.
    obtain ⟨m4, R4, v5, I4, n4, e4⟩ := live_assign (P := P) (o := orc) (k := k1) (b := 1) (i := 4) (x := 5) (ty := u64)
      (rv := .bitop .and ⟨64, false⟩ (.copy (.«at» 4 16 u64)) (.const 9223372036854775807))
      (v := .int (s.bytes.cap : Nat)) I3 rfl
      (by rw [g3 5 (by decide), g2 5 (by decide), g1 5 (by decide)]; exact l0 5 (by decide)) rfl rfl
      (fun m' e => by
        have ev := vmv (L' := L3.set 5 m3.next) (b' := 1) (i' := 5) v4 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have epb : m'.blocks pb = m3.blocks pb := e _ (by omega) (by omega)
        have ow : m'.Own pb := Mem.Own.of_block_eq epb (ownP I3).1
        have rd : m'.read (.ptr pb (off + 8 + 16) 0) u64 = some (.int ((s.bytes.cap : Int) + (heapFlag : Nat))) := by
          rw [read_of_block_eq epb, show off + 8 + 16 = off + 24 by omega, rdI I3 _ _ _ plt]; exact r24
        rw [rvalue_bitop' (int_of_operand (op_at' ev ow rd)) (int_const _), mask_eval c1])
      (by simp [MemTy.admits, IntTy.holds]; omega)
    generalize hL4 : L3.set 5 m3.next = L4 at R4 v5 I4
    have g4 : ∀ y, y ≠ 5 → L4[y]? = L3[y]? := fun y ne => by rw [← hL4, List.getElem?_set_ne (Ne.symm ne)]
    -- `live 6`, `heap.size < capacity` into it.
    obtain ⟨m5, R5, v6, I5, n5, e5⟩ := live_assign (P := P) (o := orc) (k := k1) (b := 1) (i := 6) (x := 6) (ty := bool)
      (rv := .binop .lt ⟨64, false⟩ (.copy (.«at» 4 8 u64)) (.copy (.var 5)))
      (v := .int (if t.length < s.bytes.cap then 1 else 0)) I4 rfl
      (by rw [g4 6 (by decide), g3 6 (by decide), g2 6 (by decide), g1 6 (by decide)]; exact l0 6 (by decide)) rfl rfl
      (fun m' e => by
        have ev4 := vmv (L' := L4.set 6 m4.next) (b' := 1) (i' := 7) v4
          (by rw [List.getElem?_set_ne (by decide), g4 4 (by decide)])
          (by rw [e _ (by omega) (by omega), e4 _ (by omega) (by omega)])
        have ev5 := vmv (L' := L4.set 6 m4.next) (b' := 1) (i' := 7) v5 (List.getElem?_set_ne (by decide))
          (e _ (by omega) (by omega))
        have epb : m'.blocks pb = m3.blocks pb := by rw [e _ (by omega) (by omega), e4 _ (by omega) (by omega)]
        have ow : m'.Own pb := Mem.Own.of_block_eq epb (ownP I3).1
        have rd : m'.read (.ptr pb (off + 8 + 8) 0) u64 = some (.int t.length) := by
          rw [read_of_block_eq epb, show off + 8 + 8 = off + 16 by omega, rdI I3 _ _ _ plt]; exact r16
        exact rvalue_binop' (int_of_operand (op_at' ev4 ow rd)) ev5.int
          (TbcHeap.Lowered.VecInt.lt_eval (by omega) (by omega)))
      (by split <;> rfl)
    generalize hL5 : L4.set 6 m4.next = L5 at R5 v6 I5
    have gg : ∀ y, 7 ≤ y → L5[y]? = L0[y]? := fun y a => by
      rw [← hL5, List.getElem?_set_ne (by omega), g4 y (by omega), g3 y (by omega), g2 y (by omega), g1 y (by omega)]
    have lg : ∀ y, 7 ≤ y → y < 28 → L5[y]? = some (m.next + y) := fun y a b => by rw [gg y a]; exact l0 y b
    have eb : ∀ cc, cc < m1.next → cc ≠ m.next + 3 → cc ≠ m.next + 4 → cc ≠ m.next + 5 → cc ≠ m.next + 6 →
        m5.blocks cc = m1.blocks cc := fun cc lt a b d f => by
      rw [e5 _ f (by omega), e4 _ d (by omega), e3 _ b (by omega), e2 _ a (by omega)]
    have v05 : Val m5 (F L5 1 8) 0 m.next .ptr (.ptr pb off 0) :=
      vmv v01 (by rw [← hL5, List.getElem?_set_ne (by decide), g4 0 (by decide), g3 0 (by decide), g2 0 (by decide)])
        (eb _ (by omega) (by omega) (by omega) (by omega) (by omega))
    have v15 : Val m5 (F L5 1 8) 1 (m.next + 1) i8 (.int (sbyte c)) :=
      vmv v11 (by rw [← hL5, List.getElem?_set_ne (by decide), g4 1 (by decide), g3 1 (by decide), g2 1 (by decide)])
        (eb _ (by omega) (by omega) (by omega) (by omega) (by omega))
    have v45 : Val m5 (F L5 1 8) 4 m2.next .ptr (.ptr pb (off + 8) 0) :=
      vmv v4 (by rw [← hL5, List.getElem?_set_ne (by decide), g4 4 (by decide)])
        (by rw [e5 _ (by omega) (by omega), e4 _ (by omega) (by omega)])
    have R5' : Reach P orc (St mE k (F L0 0 0)) (St m5 k1 (F L5 1 8)) :=
      R1.step stB |>.trans R2 |>.trans R3 |>.trans R4 |>.trans R5
    by_cases room : s.size < s.bytes.cap
    · have stB2 : P.step orc (St m5 k1 (F L5 1 8)) = St m5 k1 (F L5 4 0) := by
        rw [step_branch' rfl v6.int]; simp [show t.length < s.bytes.cap by omega]; rfl
      exact (R5'.step stB2).fin ((heap_room P found_st found_si spec_st spec_si fresh h cl hs room I5 (by omega)
        (v15.retarget rfl rfl) (v45.retarget rfl rfl) (by omega) (by omega)
        (lg 7 (by decide) (by decide)) (lg 8 (by decide) (by decide)) (lg 9 (by decide) (by decide))
        (lg 10 (by decide) (by decide)) (lg 11 (by decide) (by decide)) (lg 12 (by decide) (by decide))
        (lg 13 (by decide) (by decide))).mono fun _ _ p => ⟨p, p.granted orc room⟩)
    · have stB3 : P.step orc (St m5 k1 (F L5 1 8)) = St m5 k1 (F L5 3 0) := by
        rw [step_branch' rfl v6.int]; simp [show ¬t.length < s.bytes.cap by omega]; rfl
      exact (R5'.step stB3).fin (grow_path P found_gr found_vc found_re spec_gr spec_vc spec_re fresh h cl room I5
        (by omega) (v05.retarget rfl rfl) (v15.retarget rfl rfl)
        (lg 23 (by decide) (by decide)) (lg 24 (by decide) (by decide)) (lg 25 (by decide) (by decide))
        (lg 26 (by decide) (by decide)) (lg 27 (by decide) (by decide)))

end TbcHeap.Lowered.StringInt
