import TbcHeap.Flow
import TbcHeap.StringSpec

/-!
# `ds::String<SystemAllocator>`'s growth: `reallocate(capacity, text)` and `reserve(count)`

The triples of `reallocate` and `reserve` as `TbcHeap/Lowered/DsInt.lean` holds them, against the Pre/Post
of `TbcHeap/StringSpec.lean`: the inline→heap transition. Each takes its callees' triples proven elsewhere
as hypotheses.
-/

namespace TbcHeap.Lowered.StringInt

open TbcHeap.Flow

open TbcCore (Res Tag IntTy)
open TbcHeap.Lowered.DsInt
open TbcHeap.Lowered.BoxInt (u64 Alloc Free Fits)
open TbcHeap.Lowered.OptionInt (Disjoint)
open TbcHeap.Lowered.VecInt (le_eval lt_eval add_eval)

/-! ## Frames, runs and what a span of steps keeps -/

/-- Local `x` of a frame of `f` with locals `L`, wherever it is. -/
private def LV (f : Func) (m : Mem) (L : List Nat) (x b : Nat) (ty : MemTy) (v : Value) : Prop :=
  Val m (F f L 0 0) x b ty v

private theorem LV.val {f : Func} {m : Mem} {L : List Nat} {x b : Nat} {ty : MemTy} {v : Value}
    (h : LV f m L x b ty v) (blk i : Nat) : Val m (F f L blk i) x b ty v :=
  Val.retarget h rfl rfl

private theorem LV.of_val {f : Func} {m : Mem} {L : List Nat} {x b blk i : Nat} {ty : MemTy} {v : Value}
    (h : Val m (F f L blk i) x b ty v) : LV f m L x b ty v :=
  Val.retarget h rfl rfl

/-- Below `m.next`, every block but those `e` holds reads, can be read, is rooted and owned as it was. -/
private structure Kp (m m' : Mem) (e : Nat → Prop) : Prop where
  read : ∀ b off tg ty, b < m.next → ¬e b → m'.read (.ptr b off tg) ty = m.read (.ptr b off tg) ty
  can : ∀ b off tg, b < m.next → ¬e b → m.CanRead (.ptr b off tg) → m'.CanRead (.ptr b off tg)
  root : ∀ b n, b < m.next → ¬e b → m.Root b n → m'.Root b n
  own : ∀ b, b < m.next → ¬e b → m.Own b → m'.Own b
  kind : ∀ b, b < m.next → ¬e b → (m'.blocks b).kind = (m.blocks b).kind
  dead : ∀ b, b < m.next → ¬e b → (m.blocks b).alive = false → (m'.blocks b).alive = false
  next : m.next ≤ m'.next

private theorem Kp.trans {m m' m'' : Mem} {e e' : Nat → Prop} (h : Kp m m' e) (h' : Kp m' m'' e')
    (sub : ∀ b, b < m.next → e' b → e b) : Kp m m'' e := by
  have nx := h.next
  have ng : ∀ b, b < m.next → ¬e b → ¬e' b := fun b lt ne e2 => ne (sub b lt e2)
  refine ⟨fun b off tg ty lt ne => ?_, fun b off tg lt ne c => ?_, fun b n lt ne r => ?_, fun b lt ne o => ?_,
    fun b lt ne => ?_, fun b lt ne d => h'.dead b (by omega) (ng b lt ne) (h.dead b lt ne d), by have := h'.next; omega⟩
  · rw [h'.read b off tg ty (by omega) (ng b lt ne), h.read b off tg ty lt ne]
  · exact h'.can b off tg (by omega) (ng b lt ne) (h.can b off tg lt ne c)
  · exact h'.root b n (by omega) (ng b lt ne) (h.root b n lt ne r)
  · exact h'.own b (by omega) (ng b lt ne) (h.own b lt ne o)
  · rw [h'.kind b (by omega) (ng b lt ne), h.kind b lt ne]

private theorem Kp.mono {m m' : Mem} {e e' : Nat → Prop} (h : Kp m m' e) (sub : ∀ b, b < m.next → e b → e' b) :
    Kp m m' e' :=
  ⟨fun b off tg ty lt ne => h.read b off tg ty lt fun x => ne (sub b lt x),
   fun b off tg lt ne => h.can b off tg lt fun x => ne (sub b lt x),
   fun b n lt ne => h.root b n lt fun x => ne (sub b lt x), fun b lt ne => h.own b lt fun x => ne (sub b lt x),
   fun b lt ne => h.kind b lt fun x => ne (sub b lt x), fun b lt ne => h.dead b lt fun x => ne (sub b lt x), h.next⟩

private theorem Kp.tr {m m' m'' : Mem} {e e' : Nat → Prop} (h : Kp m m' e) (h' : Kp m' m'' e') :
    Kp m m'' fun b => e b ∨ e' b :=
  (h.mono (e' := fun b => e b ∨ e' b) fun _ _ x => Or.inl x).trans h' fun _ _ x => Or.inr x

private theorem Kp.of_blocks {m m' : Mem} {e : Nat → Prop} (eq : ∀ b, b < m.next → ¬e b → m'.blocks b = m.blocks b)
    (nx : m.next ≤ m'.next) : Kp m m' e :=
  ⟨fun b off tg ty lt ne => read_of_block_eq (eq b lt ne) off tg ty,
   fun b off tg lt ne c => canRead_of_block_eq (eq b lt ne) c, fun b n lt ne r => Mem.Root.of_block_eq (eq b lt ne) r,
   fun b lt ne o => Mem.Own.of_block_eq (eq b lt ne) o, fun b lt ne => by rw [eq b lt ne],
   fun b lt ne d => by rw [eq b lt ne]; exact d, nx⟩

private theorem Kp.of_keeps {N : Nat} {m m' : Mem} {e : Nat → Prop} {p : Value} {n : Nat} (k : Keeps N m m' p n)
    (le : m.next ≤ N) (ap : ∀ b, b < m.next → ¬e b → Apart p b) (nx : m.next ≤ m'.next) : Kp m m' e :=
  ⟨fun b off tg ty lt ne => k.read b off tg ty (by omega) fun pb poff pt hp => Or.inl (ap b lt ne pb poff pt hp),
   fun b off tg lt ne c => k.can b off tg (by omega) (ap b lt ne) c, fun b n lt _ r => k.root b n (by omega) r,
   fun b lt _ o => k.own b (by omega) o, fun b lt _ => k.kind b (by omega), fun b lt _ d => k.dead b (by omega) d, nx⟩

private theorem Kp.of_loads {m m' : Mem} {e : Nat → Prop} (l : Loads m m') : Kp m m' e :=
  Kp.of_keeps (l.keeps .null 0) (Nat.le_refl _) (fun _ _ _ _ _ _ h => by cases h) l.next

/-- What a frame's run has left below where it was entered. -/
private theorem Kp.of_inv {m0 m1 : Mem} {l : List Nat} {e : Nat → Prop} (I : Inv [] (fun _ => False) m0 m1 l) :
    Kp m0 m1 e :=
  ⟨fun b off tg ty lt _ => I.keeps.read b off tg ty lt id (by simp), fun b off tg lt _ c => I.keeps.can b off tg lt id (by simp) c,
   fun b n lt _ r => I.keeps.root b n lt id r, fun b lt _ o => I.keeps.owned b lt id o, fun b lt _ => I.keeps.kind b lt,
   fun b lt _ d => I.keeps.dead b lt d, I.next⟩

private theorem Kp.of_invOwn {m0 m1 : Mem} {l : List Nat} {own : Nat → Prop} (I : Inv [] own m0 m1 l) : Kp m0 m1 own :=
  ⟨fun b off tg ty lt ne => I.keeps.read b off tg ty lt ne (by simp), fun b off tg lt ne c => I.keeps.can b off tg lt ne (by simp) c,
   fun b n lt ne r => I.keeps.root b n lt ne r, fun b lt ne o => I.keeps.owned b lt ne o, fun b lt _ => I.keeps.kind b lt,
   fun b lt _ d => I.keeps.dead b lt d, I.next⟩

private theorem Kp.of_keepsAll {m m' : Mem} {e : Nat → Prop} (k : KeepsAll m.next m m') (nx : m.next ≤ m'.next) : Kp m m' e :=
  Kp.of_keeps (k .null 0) (Nat.le_refl _) (fun _ _ _ _ _ _ h => by cases h) nx

private theorem Kp.refl (m : Mem) (e : Nat → Prop) : Kp m m e := Kp.of_blocks (fun _ _ _ => rfl) (Nat.le_refl _)

private theorem LV.kp {f : Func} {m m' : Mem} {L L' : List Nat} {x b : Nat} {ty : MemTy} {v : Value} {e : Nat → Prop}
    (h : LV f m L x b ty v) (k : Kp m m' e) (lt : b < m.next) (ne : ¬e b) (hL : L'[x]? = L[x]?) : LV f m' L' x b ty v :=
  ⟨⟨⟨by show L'[x]? = some b; rw [hL]; exact h.loc.1, h.loc.2⟩, k.own b lt ne h.own,
    (k.root b _ lt ne h.own.root).2.1.trans h.size⟩, by rw [k.read b 0 0 ty lt ne]; exact h.read⟩

private theorem LV.kps {f : Func} {m m' : Mem} {L : List Nat} {x b y : Nat} {ty : MemTy} {v : Value} {e : Nat → Prop}
    (h : LV f m L x b ty v) (k : Kp m m' e) (lt : b < m.next) (ne : ¬e b) (hxy : y ≠ x) (n : Nat) :
    LV f m' (L.set y n) x b ty v :=
  h.kp k lt ne (List.getElem?_set_ne hxy)

private theorem _root_.TbcHeap.Slot.kpG {f : Func} {m m' : Mem} {L L' : List Nat} {x b : Nat} {ty : MemTy} {e : Nat → Prop}
    (h : Slot m (F f L 0 0) x b ty) (k : Kp m m' e) (lt : b < m.next) (ne : ¬e b) (hL : L'[x]? = L[x]?) :
    Slot m' (F f L' 0 0) x b ty :=
  ⟨⟨by show L'[x]? = some b; rw [hL]; exact h.loc.1, h.loc.2⟩, k.own b lt ne h.own, (k.root b _ lt ne h.own.root).2.1.trans h.size⟩


/-! ## The `String` -/

/-- A memory that keeps every object below `m.next`, as loads leave it, keeps the `String`. -/
private theorem StrAt.keep {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (fresh : m.Fresh) (K : Kp m m' fun _ => False) : StrAt m' pb off s t := by
  have rd : ∀ b o tg ty, b < m.next → m'.read (.ptr b o tg) ty = m.read (.ptr b o tg) ty :=
    fun b o tg ty lt => K.read b o tg ty lt id
  have plt := h.lt fresh
  have text : ∀ b o x, b < m.next → TextAt m b o x → TextAt m' b o x :=
    fun b o x lt ht => ht.of_reads fun o' ty => rd b o' 0 ty lt
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, K.own pb plt id h.own, by rw [(K.root pb _ plt id h.own.root).2.1]; exact h.fits,
    ⟨q, by rw [rd _ _ _ _ plt]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hs, text _ _ _ plt ht, by rw [rd _ _ _ _ plt]; exact tg⟩
  · have hlt := own_lt ht.own fresh
    refine Or.inr ⟨hs, c1, c2, hb, ne, by rw [rd _ _ _ _ plt]; exact r8, by rw [rd _ _ _ _ plt]; exact r16,
      by rw [rd _ _ _ _ plt]; exact r24, ⟨K.own hb hlt id ht.own, by rw [K.kind hb hlt id]; exact ht.heap,
      by rw [(K.root hb _ hlt id ht.own.root).2.1]; exact ht.size, text _ _ _ hlt ht.text⟩⟩

/-- A `String` that owns a block is on the heap, the block its storage. -/
private theorem StrAt.owns {m : Mem} {pb off hb : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (ow : Owns m pb off hb) : s.heap = true ∧ HeapText m hb s.bytes.cap t := by
  rcases h.repr with ⟨hs, ht, -⟩ | ⟨hs, -, -, hb', -, r8, -, -, ht⟩
  · exfalso
    have r : ∃ n, m.read (.ptr pb (off + 8) 0) i8 = some (.int n) := by
      by_cases e : t = []
      · subst e; exact ⟨_, by simpa using ht.2⟩
      · exact ⟨_, by simpa using ht.1 0 (List.length_pos_iff.2 e)⟩
    obtain ⟨n, r⟩ := r
    exact read_ptr_of_read_i8 r ow
  · unfold Owns at ow
    rw [r8] at ow
    cases ow
    exact ⟨hs, ht⟩

/-- The model's `reallocate`: on the heap, of capacity `cap`, holding the text and `extra`. -/
private theorem realloc_ok {s : TbcDs.Str} {t x : List Char} (h : s.Rep t) {cap : Nat}
    (hcap : t.length + x.length ≤ cap) :
    ∃ s', s.reallocate cap x = .ok s' ∧ s'.Rep (t ++ x) ∧ s'.heap = true ∧ s'.bytes.cap = cap := by
  obtain ⟨s', he, hs'⟩ := TbcDs.Str.reallocate_rep h x hcap
  refine ⟨s', he, hs', ?_⟩
  unfold TbcDs.Str.reallocate at he
  rw [h.read] at he
  simp only [Res.ok_bind] at he
  obtain ⟨b1, he1, hc1, -⟩ := TbcDs.Bytes.writeN_ok (t ++ x) (TbcDs.Bytes.fresh cap) 0
    (by simp [TbcDs.Bytes.fresh]; omega)
  rw [he1] at he
  simp only [Res.ok_bind] at he
  rw [TbcDs.Bytes.write_ok b1 '\x00' (by rw [hc1]; simp [TbcDs.Bytes.fresh]; omega)] at he
  simp only [Res.ok_bind, Res.pure_eq, Res.ok.injEq] at he
  subst he
  exact ⟨rfl, by rw [hc1]; rfl⟩

/-! ## Steps of a frame `F f L b i` alone on the stack -/

section Steps

variable {P : Program} {o : Oracle} {k : Nat} {m m0 : Mem} {f : Func} {L l : List Nat} {b i j x b0 : Nat}
  {rs : List (Value × Nat)} {own : Nat → Prop}

private theorem step_liveF {t : LocalTy} (hs : (F f L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0)
    (ht : f.locals[x]? = some t) :
    P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
      { mem := (m.endBlock b0).alloc (Blk.fresh .«local» t.size), made := k, stack := [F f (L.set x m.next) b (i + 1)],
        status := .running } :=
  step_stmt hs (by simp) (exec_live h0 ht)

/-- What `live` leaves of the blocks but the local's old one and the new one. -/
private theorem live_eq (m : Mem) (b0 w : Nat) :
    ∀ b', b' ≠ b0 → b' ≠ m.next → ((m.endBlock b0).alloc (Blk.fresh .«local» w)).blocks b' = m.blocks b' :=
  fun b' n1 n2 => by rw [Mem.alloc_other _ _ (by simpa using n2), Mem.endBlock_other _ n1]

private theorem live_kp (m : Mem) (b0 w : Nat) : Kp m ((m.endBlock b0).alloc (Blk.fresh .«local» w)) (· = b0) :=
  Kp.of_blocks (fun b' lt ne => live_eq m b0 w b' ne (by omega)) (by simp)

/-- `live x` of an object local: a fresh block of its size, reached only through its root. -/
private theorem live_obj {n : Nat} (I : Inv rs own m0 m l) (hl : l[j]? = some b0)
    (hs : (F f L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : f.locals[x]? = some (.obj n)) :
    ∃ m', P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
        { mem := m', made := k, stack := [F f (L.set x m.next) b (i + 1)], status := .running } ∧
      m'.Own m.next ∧ (m'.blocks m.next).size = n ∧ (m'.blocks m.next).kind = .«local» ∧
      Inv rs own m0 m' (l.set j m.next) ∧ Kp m m' (· = b0) ∧ m'.next = m.next + 1 ∧
      ∀ b', b' ≠ b0 → b' ≠ m.next → m'.blocks b' = m.blocks b' :=
  ⟨_, step_liveF hs h0 ht, Mem.own_alloc_fresh _ _ _, size_fresh _ _ _, by simp [Mem.alloc, TbcCore.update, Blk.fresh],
    I.live hl _, live_kp m b0 n, by simp, live_eq m b0 n⟩

/-- `live x` then `x = rv`, of a scalar local, `rv` changing nothing. -/
private theorem live_assign {ty : MemTy} {rv : Rvalue} {v : Value} (I : Inv rs own m0 m l) (hl : l[j]? = some b0)
    (hs1 : (F f L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : f.locals[x]? = some (.val ty))
    (hs2 : (F f L b (i + 1)).stmt? = some (.assign (.var x) rv))
    (hr : ∀ m1 : Mem, (∀ b', b' ≠ b0 → b' ≠ m.next → m1.blocks b' = m.blocks b') →
      m1.rvalue (F f (L.set x m.next) b (i + 1)) rv = .ok (m1, v))
    (adm : ty.admits v = true) :
    ∃ m', Reach P o { mem := m, made := k, stack := [F f L b i], status := .running }
        { mem := m', made := k, stack := [F f (L.set x m.next) b (i + 2)], status := .running } ∧
      LV f m' (L.set x m.next) x m.next ty v ∧ Inv rs own m0 m' (l.set j m.next) ∧ Kp m m' (· = b0) ∧
      m'.next = m.next + 1 ∧ (∀ b', b' ≠ b0 → b' ≠ m.next → m'.blocks b' = m.blocks b') := by
  have step1 := step_liveF (P := P) (o := o) (k := k) (m := m) hs1 h0 ht
  let m1 := (m.endBlock b0).alloc (Blk.fresh .«local» ty.width)
  have I1 : Inv rs own m0 m1 (l.set j m.next) := I.live hl _
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ :=
    (live_slot (fr := F f L b i) (m := m) h0 ht : Slot m1 (F f (L.set x m.next) b (i + 1)) x m.next ty).store adm
  have step2 : P.step o { mem := m1, made := k, stack := [F f (L.set x m.next) b (i + 1)], status := .running } =
      { mem := m2, made := k, stack := [F f (L.set x m.next) b (i + 2)], status := .running } :=
    step_stmt hs2 (by simp) (exec_assign (hr m1 (live_eq m b0 _)) hw)
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? hl)
  have hn := I.next
  have eq : ∀ b', b' ≠ b0 → b' ≠ m.next → m2.blocks b' = m.blocks b' := fun b' n1 n2 => by
    rw [o2 b' n2, live_eq m b0 _ b' n1 n2]
  refine ⟨m2, (Reach.one step1).step step2, LV.of_val v2, I1.local_ (fun b' lt => o2 b' (by simp [m1]; omega))
    (f2 I1.fresh) a2 (Nat.le_of_eq n2.symm), Kp.of_blocks (fun b' lt ne => eq b' ne (by omega)) (by rw [n2]; simp [m1]),
    by rw [n2]; simp [m1], eq⟩

/-- `x = rv` of a scalar local already alive. -/
private theorem assign_var {ty : MemTy} {rv : Rvalue} {v : Value} {bx : Nat} (I : Inv rs own m0 m l)
    (hs : (F f L b i).stmt? = some (.assign (.var x) rv)) (hx : Slot m (F f L 0 0) x bx ty) (lo : m0.next ≤ bx)
    (hr : m.rvalue (F f L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
        { mem := m', made := k, stack := [F f L b (i + 1)], status := .running } ∧
      LV f m' L x bx ty v ∧ Inv rs own m0 m' l ∧ Kp m m' (· = bx) ∧ m'.next = m.next ∧
      (∀ b', b' ≠ bx → m'.blocks b' = m.blocks b') := by
  obtain ⟨m2, hw, v2, o2, n2, f2, a2⟩ := (hx.retarget rfl rfl : Slot m (F f L b i) x bx ty).store adm
  refine ⟨m2, step_stmt hs (by simp) (exec_assign hr hw), LV.of_val v2,
    I.local_ (fun b' lt => o2 b' (by omega)) (f2 I.fresh) a2 (Nat.le_of_eq n2.symm),
    Kp.of_blocks (fun b' _ ne => o2 b' ne) (Nat.le_of_eq n2.symm), n2, o2⟩

/-- A store through the root of a block reached only through it. -/
private theorem store_own_eq {m : Mem} {b off : Nat} {ty : MemTy} {v : Value} (own : m.Own b)
    (fits : off + ty.width ≤ (m.blocks b).size) (adm : ty.admits v = true) :
    m.store (.ptr b off 0) ty v = .ok (m.set b ((m.blocks b).put off ty v)) := by
  obtain ⟨a', ha, -, -⟩ := Blk.access_root_write own.1 (by rw [own.2]; rfl)
  have e := Blk.access_rootOnly own.2 ha
  subst e
  simp only [Mem.store, adm, ite_true, Mem.range, own.1, fits, and_self, ite_true, Res.ok_bind, ha, Res.ofOption]
  rfl

/-- `*(r + off) = rv`, of type `ty`, into a block reached only through its root. -/
private theorem assign_at {ty : MemTy} {rv : Rvalue} {v : Value} {r br bo ob off : Nat} (I : Inv rs own m0 m l)
    (hs : (F f L b i).stmt? = some (.assign (.«at» r off ty) rv)) (hr' : LV f m L r br .ptr (.ptr bo ob 0))
    (ow : m.Own bo) (lo : m0.next ≤ bo) (fits : ob + off + ty.width ≤ (m.blocks bo).size)
    (hr : m.rvalue (F f L b i) rv = .ok (m, v)) (adm : ty.admits v = true) :
    ∃ m', P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
        { mem := m', made := k, stack := [F f L b (i + 1)], status := .running } ∧
      m' = m.set bo ((m.blocks bo).put (ob + off) ty v) ∧ m'.Own bo ∧
      m'.read (.ptr bo (ob + off) 0) ty = some v ∧
      (∀ off' ty' tg, off' + ty'.width ≤ ob + off ∨ ob + off + ty.width ≤ off' →
        m'.read (.ptr bo off' tg) ty' = m.read (.ptr bo off' tg) ty') ∧
      (m'.blocks bo).size = (m.blocks bo).size ∧ (m'.blocks bo).kind = (m.blocks bo).kind ∧
      Inv rs own m0 m' l ∧ Kp m m' (· = bo) ∧ m'.next = m.next ∧ (∀ b', b' ≠ bo → m'.blocks b' = m.blocks b') := by
  have hs' := store_own_eq (off := ob + off) ow (by omega) adm
  have hoff : m.offset (.ptr bo ob 0) off 1 = .ok (.ptr bo (ob + off) 0) :=
    offset_in off ow.1 (by have := ty.width_pos; omega)
  have hw : m.write (F f L b i) (.«at» r off ty) v = .ok _ := write_at (hr'.val b i).loc hr'.own hr'.read hoff hs'
  have oth : ∀ b', b' ≠ bo → (m.set bo ((m.blocks bo).put (ob + off) ty v)).blocks b' = m.blocks b' :=
    fun b' ne => Mem.set_other _ _ ne
  refine ⟨_, step_stmt hs (by simp) (exec_assign hr hw), rfl, ⟨by simp [ow.1], by simp [ow.2]⟩, read_store_same hs',
    fun off' ty' tg d => read_store_disjoint hs' fun _ _ _ _ _ e e' => by cases e; cases e'; exact d, by simp,
    by simp, I.local_ (fun b' lt => oth b' (by omega)) (I.fresh.store hs') (alive_store hs') (Nat.le_refl _),
    Kp.of_blocks (fun b' _ ne => oth b' ne) (Nat.le_refl _), rfl, oth⟩


/-- A call that returned. -/
private theorem After.reach {s : State} {fr : Frame} {more : List Frame} {v : Option Value} {m' : Mem} {n : Nat}
    (h : (P.run o n s).After fr more (.ret v) m') : ∃ k', Reach P o s { mem := m', made := k', stack := fr :: more, status := .ret v } :=
  ⟨_, n, h.ret_eq⟩

/-- `live x` then `x = g(y)`, `g` a call that returns `u` and only loads. -/
private theorem live_call {ty : MemTy} {y yb : Nat} {g : String} {fn : Func} {w u : Value}
    {pre : Mem → List Value → Prop} {post : Mem → List Value → Outcome → Mem → Prop}
    (I : Inv rs own m0 m l) (hl : l[j]? = some b0)
    (hs1 : (F f L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : f.locals[x]? = some (.val ty))
    (hs2 : (F f L b (i + 1)).stmt? = some (.call (some (.var x)) g [.copy (.var y)]))
    (hy : LV f m L y yb .ptr w) (ne : y ≠ x) (nb : yb ≠ b0) (lt : yb < m.next)
    (found : P.find g = some fn) (spec : Triple P fn pre post)
    (hpre : ∀ m1 : Mem, m1.Fresh → (∀ b', b' ≠ b0 → b' ≠ m.next → m1.blocks b' = m.blocks b') → pre m1 [w])
    (hpost : ∀ m1 r m', post m1 [w] r m' → r = .ret (some u) ∧ Loads m1 m')
    (adm : ty.admits u = true) :
    ∃ m' k', Reach P o { mem := m, made := k, stack := [F f L b i], status := .running }
        { mem := m', made := k', stack := [F f (L.set x m.next) b (i + 2)], status := .running } ∧
      LV f m' (L.set x m.next) x m.next ty u ∧ Inv rs own m0 m' (l.set j m.next) ∧ Kp m m' (· = b0) ∧
      m.next < m'.next := by
  have step1 := step_liveF (P := P) (o := o) (k := k) (m := m) hs1 h0 ht
  let m1 := (m.endBlock b0).alloc (Blk.fresh .«local» ty.width)
  let fr1 := F f (L.set x m.next) b (i + 1)
  have I1 : Inv rs own m0 m1 (l.set j m.next) := I.live hl _
  have hy1 : Val m1 fr1 y yb .ptr w := ((hy.val b i).live (w := ty.width) ne nb (by omega))
  have ev : m1.operands fr1 [.copy (.var y)] = .ok (m1, [w]) := by
    simp only [Mem.operands, hy1.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨n2, r2, m2, hp2, ha2⟩ := call_rule (o := o) (s := { mem := m1, made := k, stack := [fr1], status := .running })
    spec rfl rfl hs2 ev found (hpre m1 I1.fresh (live_eq m b0 _))
  obtain ⟨rfl, ld⟩ := hpost _ _ _ hp2
  obtain ⟨k2, hs2'⟩ := After.reach ha2
  have n1 : m1.next = m.next + 1 := by simp [m1]
  obtain ⟨m3, hw, v3, o3, n3, f3, a3⟩ := (((live_slot (fr := F f L b i) (m := m) h0 ht : Slot m1 fr1 x m.next ty).of_block_eq
    rfl).retarget rfl rfl : Slot m1 fr1 x m.next ty) |> fun sl =>
      (Slot.mk sl.loc (ld.own _ (by omega) sl.own) ((ld.root _ _ (by omega) sl.own.root).2.1.trans sl.size) :
        Slot m2 fr1 x m.next ty).store adm
  have stepR : P.step o { mem := m2, made := k2, stack := [fr1], status := .ret (some u) } =
      { mem := m3, made := k2, stack := [F f (L.set x m.next) b (i + 2)], status := .running } :=
    step_resume_some hs2 hw
  have I2 : Inv rs own m0 m2 (l.set j m.next) := I1.call (KeepsOut.of_loads ld (Nat.le_refl _)) ld.gone ld.fresh ld.next
  have hb : m0.next ≤ b0 := I.above b0 (List.mem_of_getElem? hl)
  have hn := I.next
  have l2 := ld.next
  refine ⟨m3, k2, ((Reach.one step1).trans hs2').step stepR, LV.of_val v3,
    I2.local_ (fun b' lt' => o3 b' (by omega)) (f3 I2.fresh) a3 (Nat.le_of_eq n3.symm), ?_⟩
  refine ⟨((live_kp m b0 _).trans (Kp.of_loads (e := fun _ => False) ld) (fun _ _ h => h.elim)).trans
    (Kp.of_blocks (e := (· = m.next)) (fun b' _ ne => o3 b' ne) (Nat.le_of_eq n3.symm)) (fun b' lt h => by omega), ?_⟩
  omega

/-- A local whose block did not change, in a frame with the same block for it. -/
private theorem LV.eqb {m' : Mem} {L' : List Nat} {ty : MemTy} {v : Value} {bx : Nat}
    (h : LV f m L x bx ty v) (e : m'.blocks bx = m.blocks bx) (hL : L'[x]? = L[x]?) : LV f m' L' x bx ty v :=
  ⟨⟨⟨by show L'[x]? = some bx; rw [hL]; exact h.loc.1, h.loc.2⟩, Mem.Own.of_block_eq e h.own, by rw [e]; exact h.size⟩,
    by rw [read_of_block_eq e]; exact h.read⟩

/-- `memcpy(d, s, n)` between two blocks, from a frame. -/
private theorem step_memcpy {a1 a2 a3 : Operand} {bd od bs os n : Nat} {td ts : Tag} (nm : P.find "memcpy" = none)
    (hs : (F f L b i).stmt? = some (.call none "memcpy" [a1, a2, a3]))
    (ev : m.operands (F f L b i) [a1, a2, a3] = .ok (m, [.ptr bd od td, .ptr bs os ts, .int n]))
    (wd : m.CanWrite (.ptr bd od td)) (rs : m.CanRead (.ptr bs os ts)) (ne : bd ≠ bs)
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size) :
    ∃ m', Reach P o { mem := m, made := k, stack := [F f L b i], status := .running }
        { mem := m', made := k, stack := [F f L b (i + 1)], status := .running } ∧
      (∀ off ty tg, off + ty.width ≤ n → m'.read (.ptr bd (od + off) tg) ty = m.read (.ptr bs (os + off) tg) ty) ∧
      (∀ off ty tg, off + ty.width ≤ od ∨ od + n ≤ off → m'.read (.ptr bd off tg) ty = m.read (.ptr bd off tg) ty) ∧
      Kp m m' (· = bd) ∧ (∀ N, Keeps N m m' (.ptr bd od td) n) ∧
      (∀ b', (m'.blocks b').alive = (m.blocks b').alive ∧ (m'.blocks b').size = (m.blocks b').size ∧
        (m'.blocks b').kind = (m.blocks b').kind) ∧
      (∀ b', m.Own b' → m'.Own b') ∧ (m.Fresh → m'.Fresh) ∧ m'.next = m.next ∧
      (∀ b', b' ≠ bd → b' ≠ bs → m'.blocks b' = m.blocks b') := by
  obtain ⟨m', hr, cp, outd, oth, eqo, same, wr, can, root, ownk, nxe⟩ := memcpy_ok (o := o) (k := k) wd rs ne fd fs
  have step1 : P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
      { mem := m', made := k, stack := [F f L b i], status := .ret (some (.ptr bd od td)) } :=
    step_extern (dest := none) hs nm rfl ev hr
  have step2 : P.step o { mem := m', made := k, stack := [F f L b i], status := .ret (some (.ptr bd od td)) } =
      { mem := m', made := k, stack := [F f L b (i + 1)], status := .running } := step_resume hs
  have kp : ∀ N, Keeps N m m' (.ptr bd od td) n := fun N => by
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
  refine ⟨m', (Reach.one step1).step step2, cp, outd,
    Kp.of_keeps (kp m.next) (Nat.le_refl _) (fun b' _ ne' _ _ _ e => by cases e; exact ne') (Nat.le_of_eq nxe.symm),
    kp, same, ownk, fun f => f.extern hr, nxe, eqo⟩

/-- `memmove(d, s, n)` between two distinct blocks, from a frame. -/
private theorem step_memmove {a1 a2 a3 : Operand} {bd od bs os n : Nat} {td ts : Tag} (nm : P.find "memmove" = none)
    (hs : (F f L b i).stmt? = some (.call none "memmove" [a1, a2, a3]))
    (ev : m.operands (F f L b i) [a1, a2, a3] = .ok (m, [.ptr bd od td, .ptr bs os ts, .int n]))
    (wd : m.CanWrite (.ptr bd od td)) (rs : m.CanRead (.ptr bs os ts)) (ne : bd ≠ bs)
    (fd : od + n ≤ (m.blocks bd).size) (fs : os + n ≤ (m.blocks bs).size) :
    ∃ m', Reach P o { mem := m, made := k, stack := [F f L b i], status := .running }
        { mem := m', made := k, stack := [F f L b (i + 1)], status := .running } ∧
      (∀ off ty tg, off + ty.width ≤ n → m'.read (.ptr bd (od + off) tg) ty = m.read (.ptr bs (os + off) tg) ty) ∧
      (∀ off ty tg, off + ty.width ≤ od ∨ od + n ≤ off → m'.read (.ptr bd off tg) ty = m.read (.ptr bd off tg) ty) ∧
      Kp m m' (· = bd) ∧ (∀ N, Keeps N m m' (.ptr bd od td) n) ∧
      (∀ b', (m'.blocks b').alive = (m.blocks b').alive ∧ (m'.blocks b').size = (m.blocks b').size ∧
        (m'.blocks b').kind = (m.blocks b').kind) ∧
      (∀ b', m.Own b' → m'.Own b') ∧ (m.Fresh → m'.Fresh) ∧ m'.next = m.next ∧
      (∀ b', b' ≠ bd → b' ≠ bs → m'.blocks b' = m.blocks b') := by
  obtain ⟨m', hr, cp, outd, oth, eqo, same, wr, can, root, ownk, nxe⟩ := memcpy_ok (o := o) (k := k) wd rs ne fd fs
  have hr' : Extern.run o k m .memmove [.ptr bd od td, .ptr bs os ts, .int n] = .ok (m', k, some (.ptr bd od td)) := by
    have heq : Extern.run o k m .memmove [.ptr bd od td, .ptr bs os ts, .int n] =
        Extern.run o k m .memcpy [.ptr bd od td, .ptr bs os ts, .int n] := by
      simp only [Extern.run, Int.natCast_nonneg, ↓reduceIte, Int.toNat_natCast]
      cases h1 : m.range (.ptr bd od td) n with
      | ok r1 =>
        obtain ⟨bd1, od1, td1⟩ := r1
        cases h2 : m.range (.ptr bs os ts) n with
        | ok r2 =>
          obtain ⟨bs1, os1, ts1⟩ := r2
          have hbd : bd1 = bd := by simp [Mem.range] at h1; split at h1 <;> simp_all
          have hbs : bs1 = bs := by simp [Mem.range] at h2; split at h2 <;> simp_all
          simp [hbd, hbs, ne]
        | ub => rfl
        | trap => rfl
      | ub => rfl
      | trap => rfl
    rw [heq]; exact hr
  have step1 : P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
      { mem := m', made := k, stack := [F f L b i], status := .ret (some (.ptr bd od td)) } :=
    step_extern (dest := none) hs nm rfl ev hr'
  have step2 : P.step o { mem := m', made := k, stack := [F f L b i], status := .ret (some (.ptr bd od td)) } =
      { mem := m', made := k, stack := [F f L b (i + 1)], status := .running } := step_resume hs
  have kp : ∀ N, Keeps N m m' (.ptr bd od td) n := fun N => by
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
  refine ⟨m', (Reach.one step1).step step2, cp, outd,
    Kp.of_keeps (kp m.next) (Nat.le_refl _) (fun b' _ ne' _ _ _ e => by cases e; exact ne') (Nat.le_of_eq nxe.symm),
    kp, same, ownk, fun f => f.extern hr', nxe, eqo⟩

/-- A frame's step that writes only a block from `m0.next` on, as `memcpy` into new storage. -/
private theorem _root_.TbcHeap.Inv.awayG {m1 m2 : Mem} {p : Value} {n : Nat} (I : Inv [] (fun _ => False) m0 m1 l)
    (k : Keeps m0.next m1 m2 p n) (hp : ∀ pb poff pt, p = .ptr pb poff pt → m0.next ≤ pb)
    (al : ∀ b', (m2.blocks b').alive = (m1.blocks b').alive) (fresh : m2.Fresh) (nx : m2.next = m1.next) :
    Inv [] (fun _ => False) m0 m2 l :=
  I.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away k hp) (fun b' _ d => by rw [al]; exact d)
    (fun b' le => fresh b' (by omega)) fresh (by omega)

private theorem sizePost {n : Nat} {m1 m' : Mem} {vs : List Value} {r : Outcome} (hp : ViewSizePost n m1 vs r m') :
    r = .ret (some (.int n)) ∧ Loads m1 m' := by
  rcases r with (_ | _ | _) <;> try exact hp.elim
  rename_i v; rcases v with (_ | v)
  · exact hp.elim
  · exact ⟨by rw [hp.1], hp.2⟩

private theorem dataPost {q : Value} {m1 m' : Mem} {vs : List Value} {r : Outcome} (hp : ViewDataPost q m1 vs r m') :
    r = .ret (some q) ∧ Loads m1 m' := by
  rcases r with (_ | _ | _) <;> try exact hp.elim
  rename_i v; rcases v with (_ | v)
  · exact hp.elim
  · exact ⟨by rw [hp.1], hp.2⟩

private theorem emptyPost {n : Nat} {m1 m' : Mem} {vs : List Value} {r : Outcome} (hp : ViewEmptyPost n m1 vs r m') :
    r = .ret (some (.int (if n = 0 then 1 else 0))) ∧ Loads m1 m' := by
  rcases r with (_ | _ | _) <;> try exact hp.elim
  rename_i v; rcases v with (_ | v)
  · exact hp.elim
  · exact ⟨by rw [hp.1], hp.2⟩

/-- `live x` of a scalar local, assigned later. -/
private theorem live_only {ty : MemTy} (I : Inv rs own m0 m l) (hl : l[j]? = some b0)
    (hs : (F f L b i).stmt? = some (.live x)) (h0 : L[x]? = some b0) (ht : f.locals[x]? = some (.val ty)) :
    ∃ m', P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
        { mem := m', made := k, stack := [F f (L.set x m.next) b (i + 1)], status := .running } ∧
      Slot m' (F f (L.set x m.next) 0 0) x m.next ty ∧ Inv rs own m0 m' (l.set j m.next) ∧ Kp m m' (· = b0) ∧
      m'.next = m.next + 1 :=
  ⟨_, step_liveF hs h0 ht, (live_slot (fr := F f L 0 0) (m := m) h0 ht).retarget rfl rfl, I.live hl _, live_kp m b0 _, by simp⟩

/-- `&x`, of a local. -/
private theorem rvalue_addr {fr : Frame} {bx : Nat} (h : fr.locals[x]? = some bx) :
    m.rvalue fr (.use (.addr x)) = .ok (m, .ptr bx 0 0) := by
  simp [Mem.rvalue, Mem.operand, h, Res.ofOption]

/-- `dead x`: its block ends. -/
private theorem step_dead {bx : Nat} (hs : (F f L b i).stmt? = some (.dead x)) (h0 : L[x]? = some bx) :
    P.step o { mem := m, made := k, stack := [F f L b i], status := .running } =
      { mem := m.endBlock bx, made := k, stack := [F f L b (i + 1)], status := .running } :=
  step_stmt hs (by simp) (by simp [Mem.exec, h0]; rfl)

/-- A frame whose call allocated `hb`, loading below: it keeps `hb` alive with its locals. -/
private theorem _root_.TbcHeap.Inv.allocG {m1 m2 : Mem} {n : Nat} {hb : Nat}
    (h : Inv [] (fun _ => False) m0 m1 l) (al : Alloc m1 m2 n (.ptr hb 0 0)) :
    Inv [] (fun _ => False) m0 m2 (hb :: l) ∧ m1.next ≤ hb ∧ hb < m2.next ∧ m2.blocks hb = Blk.fresh .heap n ∧
      hb ∉ l ∧ ∀ b', b' < m1.next → m2.blocks b' = m1.blocks b' := by
  rcases al.result with ⟨e, -⟩ | ⟨hb', le, e, blk, dead⟩
  · cases e
  cases e
  have hblt : hb < m2.next := Nat.lt_of_not_le fun h' => by have := al.fresh hb h'; rw [blk] at this; cases this
  refine ⟨⟨al.fresh, fun b le' alv => ?_, h.keeps.trans (KeepsOut.of_eq fun b lt => al.low b (by have := h.next; omega)),
    by have := h.next; have := al.next; omega, fun b hb'' => ?_, fun b hb'' => ?_⟩, le, hblt, blk,
    fun hm => by have := h.below hb hm; omega, al.low⟩
  · by_cases lt : b < m1.next
    · rw [al.low b lt] at alv; exact List.mem_cons_of_mem _ (h.conf b le' alv)
    · by_cases e : b = hb
      · exact e ▸ List.mem_cons_self
      · rw [dead b (by omega) e] at alv; cases alv
  · rcases List.mem_cons.1 hb'' with rfl | hl
    · have := h.next; omega
    · exact h.above b hl
  · rcases List.mem_cons.1 hb'' with rfl | hl
    · exact hblt
    · have := h.below b hl; have := al.next; omega

end Steps

/-! ## `if (!view.empty()) { memcpy(end, view.data(), view.size()); end += view.size(); }` -/

set_option maxHeartbeats 1600000 in
/-- The copy of a view's bytes into new storage `hbN` at `end`, local `z`, `end += size`: the block of
`reallocate` that copies the `String`'s bytes, and the one that copies the text. -/
private theorem copy_block {P : Program} {o : Oracle} {k : Nat} {m m0 : Mem} {f : Func} {L : List Nat}
    {blk nxt a b c d y z ba bb bc bd bz yb bo hbN ob n sb so lo : Nat} {st : Tag} (nm : P.find "memcpy" = none)
    (found_vs : P.find sizeFn_4.name = some sizeFn_4) (found_vd : P.find dataFn_5.name = some dataFn_5)
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_vd : ∀ r p n, Triple P dataFn_5 (ViewPre r p n) (ViewDataPost p))
    (hs0 : ∀ L', (F f L' blk 0).stmt? = some (.live a))
    (hs1 : ∀ L', (F f L' blk 1).stmt? = some (.assign (.var a) (.use (.copy (.var z)))))
    (hs2 : ∀ L', (F f L' blk 2).stmt? = some (.live b))
    (hs3 : ∀ L', (F f L' blk 3).stmt? = some (.call (some (.var b)) dataFn_5.name [.copy (.var y)]))
    (hs4 : ∀ L', (F f L' blk 4).stmt? = some (.live c))
    (hs5 : ∀ L', (F f L' blk 5).stmt? = some (.call (some (.var c)) sizeFn_4.name [.copy (.var y)]))
    (hs6 : ∀ L', (F f L' blk 6).stmt? = some (.call none "memcpy" [.copy (.var a), .copy (.var b), .copy (.var c)]))
    (hs7 : ∀ L', (F f L' blk 7).stmt? = some (.live d))
    (hs8 : ∀ L', (F f L' blk 8).stmt? = some (.call (some (.var d)) sizeFn_4.name [.copy (.var y)]))
    (hs9 : ∀ L', (F f L' blk 9).stmt? = some (.assign (.var z) (.offset (.copy (.var z)) (.copy (.var d)) 1)))
    (ht : ∀ L', (F f L' blk 10).term? = some (.goto nxt))
    (ta : f.locals[a]? = some (.val .ptr)) (tb : f.locals[b]? = some (.val .ptr))
    (tc : f.locals[c]? = some (.val u64)) (td : f.locals[d]? = some (.val u64))
    (ha : L[a]? = some ba) (hb : L[b]? = some bb) (hc : L[c]? = some bc) (hd : L[d]? = some bd)
    (nab : a ≠ b) (nac : a ≠ c) (nbc : b ≠ c) (nad : a ≠ d) (nbd : b ≠ d) (ncd : c ≠ d)
    (nya : y ≠ a) (nyb : y ≠ b) (nyc : y ≠ c) (nyd : y ≠ d) (nza : z ≠ a) (nzb : z ≠ b) (nzc : z ≠ c) (nzd : z ≠ d)
    (I : Inv [] (fun _ => False) m0 m (hbN :: L))
    (hz : LV f m L z bz .ptr (.ptr hbN ob 0)) (hy : LV f m L y yb .ptr (.ptr bo 0 0))
    (la : ba < lo) (lb : bb < lo) (lc : bc < lo) (ld : bd < lo) (lz : lo ≤ bz) (ly : lo ≤ yb) (lO : lo ≤ bo) (lN : lo ≤ hbN)
    (zN : bz ≠ hbN) (yN : yb ≠ hbN) (oN : bo ≠ hbN) (yz : yb ≠ bz) (oz : bo ≠ bz)
    (ownO : m.Own bo) (hq : m.read (.ptr bo 0 0) .ptr = some (.ptr sb so st)) (hn : m.read (.ptr bo 8 0) u64 = some (.int n))
    (cr : m.CanRead (.ptr sb so st)) (slo : sb < m0.next) (npos : 0 < n) (nlt : n < 2 ^ 64)
    (last : ∃ v, m.read (.ptr sb (so + (n - 1)) 0) i8 = some v)
    (ownN : m.Own hbN) (fitN : ob + n ≤ (m.blocks hbN).size) :
    ∃ m' k' L', Reach P o { mem := m, made := k, stack := [F f L blk 0], status := .running }
        { mem := m', made := k', stack := [F f L' nxt 0], status := .running } ∧
      (∀ w, w ≠ a → w ≠ b → w ≠ c → w ≠ d → L'[w]? = L[w]?) ∧
      LV f m' L' z bz .ptr (.ptr hbN (ob + n) 0) ∧ Inv [] (fun _ => False) m0 m' (hbN :: L') ∧
      Kp m m' (fun q => q = hbN ∨ q = bz ∨ q = ba ∨ q = bb ∨ q = bc ∨ q = bd) ∧
      m'.Own hbN ∧ (m'.blocks hbN).size = (m.blocks hbN).size ∧ (m'.blocks hbN).kind = (m.blocks hbN).kind ∧
      (∀ j ty, j + ty.width ≤ n → m'.read (.ptr hbN (ob + j) 0) ty = m.read (.ptr sb (so + j) 0) ty) ∧
      (∀ j ty, j + ty.width ≤ ob ∨ ob + n ≤ j → m'.read (.ptr hbN j 0) ty = m.read (.ptr hbN j 0) ty) ∧
      (hbN ∉ L → hbN ∉ L') := by
  have fresh := I.fresh
  have zlt : bz < m.next := I.below _ (List.mem_cons_of_mem _ (List.mem_of_getElem? hz.loc.1))
  have ylt : yb < m.next := I.below _ (List.mem_cons_of_mem _ (List.mem_of_getElem? hy.loc.1))
  have Nlt : hbN < m.next := I.below _ List.mem_cons_self
  have olt := own_lt ownO fresh
  have ga : m0.next ≤ ba := I.above _ (List.mem_cons_of_mem _ (List.mem_of_getElem? ha))
  have hN0 : m0.next ≤ hbN := I.above _ List.mem_cons_self
  have gb : m0.next ≤ bb := I.above _ (List.mem_cons_of_mem _ (List.mem_of_getElem? hb))
  have gc : m0.next ≤ bc := I.above _ (List.mem_cons_of_mem _ (List.mem_of_getElem? hc))
  have gd : m0.next ≤ bd := I.above _ (List.mem_cons_of_mem _ (List.mem_of_getElem? hd))
  have mn := I.next
  -- `a = z`
  obtain ⟨m1, R1, va1, I1, K1, n1, -⟩ := live_assign (P := P) (o := o) (k := k) (x := a) (j := a + 1)
    (rv := .use (.copy (.var z))) (v := .ptr hbN ob 0) I ha (hs0 L) ha ta (hs1 _)
    (fun m1 e => rvalue_use ((hz.eqb (e bz (by omega) (by omega)) (List.getElem?_set_ne (Ne.symm nza))).val blk 1).operand)
    rfl
  have ownO1 : m1.Own bo := K1.own bo olt (by omega) ownO
  have rq1 : m1.read (.ptr bo 0 0) .ptr = some (.ptr sb so st) := by rw [K1.read _ _ _ _ olt (by omega)]; exact hq
  have rn1 : m1.read (.ptr bo 8 0) u64 = some (.int n) := by rw [K1.read _ _ _ _ olt (by omega)]; exact hn
  have hy1 := hy.kps K1 ylt (by omega) (Ne.symm nya) m.next
  have pre1 : ∀ (m2 m1' : Mem) (bx : Nat), m1'.Own bo → m1'.read (.ptr bo 0 0) .ptr = some (.ptr sb so st) →
      m1'.read (.ptr bo 8 0) u64 = some (.int n) → bo ≠ bx → m2.Fresh →
      (∀ b', b' ≠ bx → b' ≠ m1'.next → m2.blocks b' = m1'.blocks b') → bo < m1'.next →
      ViewPre (.ptr bo 0 0) (.ptr sb so st) n m2 [.ptr bo 0 0] := by
    intro m2 m1' bx ow r1 r2 ne fr e lt
    have eb := e bo ne (by omega)
    exact ⟨fr, rfl, (Mem.Own.of_block_eq eb ow).root.canRead 0, by rw [read_of_block_eq eb]; exact r1,
      by rw [Value.shift, read_of_block_eq eb]; exact r2⟩
  -- `b = view.data()`
  obtain ⟨m2, k2, R2, vb2, I2, K2, n2'⟩ := live_call (P := P) (o := o) (k := k) (x := b) (j := b + 1) (ty := .ptr)
    (u := .ptr sb so st) I1 (by show (L.set a m.next)[b]? = _; rw [List.getElem?_set_ne nab]; exact hb) (hs2 _)
    (by rw [List.getElem?_set_ne nab]; exact hb) tb (hs3 _) hy1 nyb (by omega) (by omega) found_vd (spec_vd _ _ n)
    (fun m2 fr e => pre1 m2 m1 bb ownO1 rq1 rn1 (by omega) fr e (by omega)) (fun _ _ _ hp => dataPost hp) rfl
  have n2 := K2.next
  have ownO2 : m2.Own bo := K2.own bo (by omega) (by omega) ownO1
  have rq2 : m2.read (.ptr bo 0 0) .ptr = some (.ptr sb so st) := by rw [K2.read _ _ _ _ (by omega) (by omega)]; exact rq1
  have rn2 : m2.read (.ptr bo 8 0) u64 = some (.int n) := by rw [K2.read _ _ _ _ (by omega) (by omega)]; exact rn1
  have hy2 := hy1.kps K2 (by omega) (by omega) (Ne.symm nyb) m1.next
  -- `c = view.size()`
  obtain ⟨m3, k3, R3, vc3, I3, K3, n3'⟩ := live_call (P := P) (o := o) (k := k2) (x := c) (j := c + 1) (ty := u64)
    (u := .int n) I2
    (by show ((L.set a m.next).set b m1.next)[c]? = _; rw [List.getElem?_set_ne nbc, List.getElem?_set_ne nac]; exact hc)
    (hs4 _) (by rw [List.getElem?_set_ne nbc, List.getElem?_set_ne nac]; exact hc) tc (hs5 _) hy2 nyc (by omega)
    (by omega) found_vs (spec_vs _ _ n)
    (fun m3 fr e => pre1 m3 m2 bc ownO2 rq2 rn2 (by omega) fr e (by omega)) (fun _ _ _ hp => sizePost hp)
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have n3 := K3.next
  let L3 := ((L.set a m.next).set b m1.next).set c m2.next
  -- The memory before the copy: `m`'s, but for the three locals.
  let E3 : Nat → Prop := fun q => q = ba ∨ q = bb ∨ q = bc
  have K03 : Kp m m3 E3 :=
    ((K1.mono (e' := E3) fun q _ h => Or.inl h).trans K2 fun q _ h => by simp only [E3]; omega).trans K3
      fun q _ h => by simp only [E3]; omega
  have ownN3 : m3.Own hbN := K03.own hbN Nlt (by simp only [E3]; omega) ownN
  have sN3 : (m3.blocks hbN).size = (m.blocks hbN).size := (K03.root hbN _ Nlt (by simp only [E3]; omega) ownN.root).2.1
  have nE3s : ¬E3 sb := by simp only [E3]; omega
  obtain ⟨v, hlast⟩ := last
  have fs3 : so + n ≤ (m3.blocks sb).size := by
    have r := hlast
    rw [← K03.read sb _ 0 i8 (by omega) nE3s] at r
    have := (Mem.read_bounds r).2
    simp [MemTy.width] at this
    omega
  have va3 : Val m3 (F f L3 blk 6) a m.next .ptr (.ptr hbN ob 0) :=
    ((va1.kps K2 (by omega) (by omega) (Ne.symm nab) m1.next).kps K3 (by omega) (by omega) (Ne.symm nac) m2.next).val blk 6
  have vb3 : Val m3 (F f L3 blk 6) b m1.next .ptr (.ptr sb so st) :=
    (vb2.kps K3 (by omega) (by omega) (Ne.symm nbc) m2.next).val blk 6
  have ev : m3.operands (F f L3 blk 6) [.copy (.var a), .copy (.var b), .copy (.var c)] =
      .ok (m3, [.ptr hbN ob 0, .ptr sb so st, .int n]) := by
    have vc3' : Val m3 (F f L3 blk 6) c m2.next u64 (.int n) := vc3.val blk 6
    simp only [Mem.operands, va3.operand, vb3.operand, vc3'.operand, Res.ok_bind, Res.pure_eq]
  obtain ⟨m4, R4, cp, outd, K4, kp4, same4, own4, fresh4, nx4, -⟩ := step_memcpy (P := P) (o := o) (k := k3) nm (hs6 _) ev
    (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ownN3.root ob) (K03.can _ _ _ (by omega) nE3s cr) (by omega)
    (by rw [sN3]; exact fitN) fs3
  have I4 : Inv [] (fun _ => False) m0 m4 (hbN :: L3) :=
    (I3 : Inv [] (fun _ => False) m0 m3 (hbN :: L3)).awayG (kp4 m0.next) (fun _ _ _ e => by cases e; exact hN0) (fun b' => (same4 b').1) (fresh4 I3.fresh) nx4
  -- `d = view.size()`
  have hy3 := hy2.kps K3 (by omega) (by omega) (Ne.symm nyc) m2.next
  have hy4 : LV f m4 L3 y yb .ptr (.ptr bo 0 0) := hy3.kp K4 (by omega) yN rfl
  have ownO4 : m4.Own bo := K4.own bo (by omega) oN (K3.own bo (by omega) (by omega) ownO2)
  have rq4 : m4.read (.ptr bo 0 0) .ptr = some (.ptr sb so st) := by
    rw [K4.read _ _ _ _ (by omega) oN, K3.read _ _ _ _ (by omega) (by omega)]; exact rq2
  have rn4 : m4.read (.ptr bo 8 0) u64 = some (.int n) := by
    rw [K4.read _ _ _ _ (by omega) oN, K3.read _ _ _ _ (by omega) (by omega)]; exact rn2
  obtain ⟨m5, k5, R5, vd5, I5, K5, n5'⟩ := live_call (P := P) (o := o) (k := k3) (x := d) (j := d + 1) (ty := u64)
    (u := .int n) I4
    (by show L3[d]? = _; rw [List.getElem?_set_ne ncd, List.getElem?_set_ne nbd, List.getElem?_set_ne nad]; exact hd)
    (hs7 _) (by rw [List.getElem?_set_ne ncd, List.getElem?_set_ne nbd, List.getElem?_set_ne nad]; exact hd) td (hs8 _)
    hy4 nyd (by omega) (by omega) found_vs (spec_vs _ _ n)
    (fun m5 fr e => pre1 m5 m4 bd ownO4 rq4 rn4 (by omega) fr e (by omega)) (fun _ _ _ hp => sizePost hp)
    (by simp [MemTy.admits, IntTy.holds]; omega)
  have n5 := K5.next
  let L5 := L3.set d m4.next
  -- `end += size`
  have hz5 : LV f m5 L5 z bz .ptr (.ptr hbN ob 0) :=
    ((((hz.kps K1 zlt (by omega) (Ne.symm nza) m.next).kps K2 (by omega) (by omega) (Ne.symm nzb) m1.next).kps K3
      (by omega) (by omega) (Ne.symm nzc) m2.next).kp K4 (by omega) zN rfl).kps K5 (by omega) (by omega) (Ne.symm nzd)
        m4.next
  have ownN5 : m5.Own hbN := K5.own hbN (by omega) (by omega) (own4 hbN ownN3)
  have sN5 : (m5.blocks hbN).size = (m.blocks hbN).size := by
    rw [(K5.root hbN _ (by omega) (by omega) (own4 hbN ownN3).root).2.1, (same4 hbN).2.1, sN3]
  have hr6 : m5.rvalue (F f L5 blk 9) (.offset (.copy (.var z)) (.copy (.var d)) 1) = .ok (m5, .ptr hbN (ob + n) 0) :=
    rvalue_offset' (hz5.val blk 9).operand (vd5.val blk 9).int (offset_in n ownN5.1 (by rw [sN5]; exact fitN))
  obtain ⟨m6, step6, vz6, I6, K6, n6, -⟩ := assign_var (P := P) (o := o) (k := k5) (v := .ptr hbN (ob + n) 0) I5 (hs9 _)
    hz5.toSlot (by omega) hr6 rfl
  have step7 : P.step o { mem := m6, made := k5, stack := [F f L5 blk 10], status := .running } =
      { mem := m6, made := k5, stack := [F f L5 nxt 0], status := .running } := step_goto' (ht _)
  have K5' := K5.next
  refine ⟨m6, k5, L5, (((((R1.trans R2).trans R3).trans R4).trans R5).step step6).step step7, ?_, vz6, I6, ?_, ?_, ?_, ?_,
    ?_, ?_, fun hn => Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set hn (by omega)) (by omega))
      (by omega)) (by omega)⟩
  · intro w h1 h2 h3 h4
    simp only [L5, L3, List.getElem?_set_ne (Ne.symm h1), List.getElem?_set_ne (Ne.symm h2),
      List.getElem?_set_ne (Ne.symm h3), List.getElem?_set_ne (Ne.symm h4)]
  · exact ((((K03.mono fun q _ h => by simp only [E3] at h; omega).trans K4 fun q _ h => by omega).trans K5
      fun q _ h => by omega).trans K6 fun q _ h => by omega)
  · exact K6.own hbN (by omega) (by omega) ownN5
  · rw [(K6.root hbN _ (by omega) (by omega) ownN5.root).2.1, sN5]
  · rw [K6.kind hbN (by omega) (by omega), K5.kind hbN (by omega) (by omega), (same4 hbN).2.2,
      K03.kind hbN Nlt (by simp only [E3]; omega)]
  · intro j ty hj
    rw [K6.read _ _ _ _ (by omega) (by omega), K5.read _ _ _ _ (by omega) (by omega), cp j ty 0 hj,
      K03.read _ _ _ _ (by omega) nE3s]
  · intro j ty hj
    rw [K6.read _ _ _ _ (by omega) (by omega), K5.read _ _ _ _ (by omega) (by omega), outd j ty 0 hj,
      K03.read _ _ _ _ Nlt (by simp only [E3]; omega)]


private theorem Kp.of_keepsOut {m m' : Mem} {own : Nat → Prop} (k : KeepsOut m.next m m' [] own) (nx : m.next ≤ m'.next) :
    Kp m m' own :=
  ⟨fun b off tg ty lt ne => k.read b off tg ty lt ne (by simp), fun b off tg lt ne c => k.can b off tg lt ne (by simp) c,
   fun b n lt ne r => k.root b n lt ne r, fun b lt ne o => k.owned b lt ne o, fun b lt _ => k.kind b lt,
   fun b lt _ d => k.dead b lt d, nx⟩

private theorem _root_.TbcHeap.Inv.endB {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m1 : Mem} {l : List Nat}
    (h : Inv rs own m0 m1 l) (b : Nat) (hb : m0.next ≤ b) : Inv rs own m0 (m1.endBlock b) l :=
  ⟨h.fresh.endBlock b, h.conf.endBlock b, h.keeps.trans (KeepsOut.of_eq fun b' lt => Mem.endBlock_other _ (by omega)),
   h.next, h.above, h.below⟩

private theorem rawPost {q : Value} {m1 m' : Mem} {vs : List Value} {r : Outcome} (hp : IdPost q m1 vs r m') :
    r = .ret (some q) ∧ Loads m1 m' := by
  rcases r with (_ | _ | _) <;> try exact hp.elim
  rename_i v; rcases v with (_ | v)
  · exact hp.elim
  · obtain ⟨e, u⟩ := hp
    exact ⟨by rw [e], Loads.of_all (KeepsAll.of_blocks u.low) u.fresh u.next u.gone⟩

private theorem u64_adm {n : Nat} (h : n < 2 ^ 64) : u64.admits (.int n) = true := by
  simp [MemTy.admits, IntTy.holds]; omega

private theorem flag_lt {c : Nat} (h : c < 2 ^ 62) : c + heapFlag < 2 ^ 64 := by
  have e : heapFlag = 9223372036854775808 := rfl
  rw [e]; omega

/-- `capacity | heap_flag`, the capacity below the flag. -/
private theorem or_flag {c : Nat} (h : c < 2 ^ 63) :
    BitOp.eval .or ⟨64, false⟩ (c : Int) 9223372036854775808 = ((c + heapFlag : Nat) : Int) := by
  have e1 : ((c : Int) % 2 ^ 64).toNat = c := by rw [Int.emod_eq_of_lt (by omega) (by omega)]; simp
  have e2 : ((9223372036854775808 : Int) % 2 ^ 64).toNat = 2 ^ 63 := by decide
  have e3 : Nat.lor c (2 ^ 63) = c + heapFlag := by
    have := Nat.two_pow_add_eq_or_of_lt h 1
    simp only [Nat.mul_one] at this
    show c ||| 2 ^ 63 = _
    rw [Nat.or_comm, ← this, heapFlag]; omega
  simp only [BitOp.eval, IntTy.bitsOf, e1, e2, e3]
  exact wrap64 (by simp [heapFlag]; omega)

/-! ## `reallocate(capacity, text)` -/

private theorem _root_.TbcHeap.Mem.Own.kpG {m m' : Mem} {b : Nat} {e : Nat → Prop} (o : m.Own b) (k : Kp m m' e) (lt : b < m.next)
    (ne : ¬e b) : m'.Own b ∧ (m'.blocks b).size = (m.blocks b).size :=
  ⟨k.own b lt ne o, (k.root b _ lt ne o.root).2.1⟩

/-- Lookups in a frame's locals, after `live`s. -/
local macro "om" : tactic => `(tactic| first | omega | (simp only [false_or, or_false, not_or, not_false_eq_true, and_true, true_and]; omega) | (dsimp only; omega) | (simp; omega) | (simp only [] at *; omega) | exact fun hh => hh)

local macro "lk" : tactic => `(tactic| simp +zetaDelta [List.getElem?_set, List.length_set, List.getElem?_range'])
local macro "lks" "[" xs:Lean.Parser.Tactic.simpLemma,* "]" : tactic =>
  `(tactic| simp [List.getElem?_set, List.length_set, List.getElem?_range', $xs,*])

private theorem ops1 {m : Mem} {fr : Frame} {a : Operand} {v : Value} (h1 : m.operand fr a = .ok (m, v)) :
    m.operands fr [a] = .ok (m, [v]) := by
  simp only [Mem.operands, h1, Res.ok_bind, Res.pure_eq]

private theorem ops2 {m : Mem} {fr : Frame} {a b : Operand} {v w : Value} (h1 : m.operand fr a = .ok (m, v))
    (h2 : m.operand fr b = .ok (m, w)) : m.operands fr [a, b] = .ok (m, [v, w]) := by
  simp only [Mem.operands, h1, h2, Res.ok_bind, Res.pure_eq]

private theorem ops3 {m : Mem} {fr : Frame} {a b c : Operand} {v w u : Value} (h1 : m.operand fr a = .ok (m, v))
    (h2 : m.operand fr b = .ok (m, w)) (h3 : m.operand fr c = .ok (m, u)) : m.operands fr [a, b, c] = .ok (m, [v, w, u]) := by
  simp only [Mem.operands, h1, h2, h3, Res.ok_bind, Res.pure_eq]

set_option maxHeartbeats 8000000 in
/-- `reallocate`'s triple, and under an oracle that `Grants` it does not throw: its capacity is below `2^62`. -/
theorem reallocate_oracle (P : Program) (nf : P.find "malloc" = none) (nm : P.find "memcpy" = none) (nmm : P.find "memmove" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2)
    (found_ab : P.find allocateBytesFn.name = some allocateBytesFn)
    (found_view : P.find viewFn_2.name = some viewFn_2) (found_vs : P.find sizeFn_4.name = some sizeFn_4)
    (found_ve : P.find emptyFn_4.name = some emptyFn_4) (found_vd : P.find dataFn_5.name = some dataFn_5)
    (found_raw : P.find rawFn_2.name = some rawFn_2) (found_rel : P.find releaseFn_2.name = some releaseFn_2)
    (spec_view : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_ve : ∀ r p n, Triple P emptyFn_4 (ViewPre r p n) (ViewEmptyPost n))
    (spec_vd : ∀ r p n, Triple P dataFn_5 (ViewPre r p n) (ViewDataPost p))
    (spec_raw : ∀ q, Triple P rawFn_2 (IdPre q) (IdPost q))
    (spec_rel : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off)) :
    ∀ pb off s t cap p x, TripleO P reallocateFn_2 (ReallocPre pb off s t cap p x)
      (fun o m vs r m' => ReallocPost pb off s t cap x m vs r m' ∧ Granted o r) := by
  intro pb off s t cap p x orc m vs k ⟨⟨fresh, hvs, h⟩, hlen, hcap, adp, bx8, tx⟩
  show ∃ n r, _ ∧ (ReallocPost pb off s t cap x m vs r _ ∧ Granted orc r)
  subst hvs
  have plt := h.lt fresh
  have acc : reallocateFn_2.accepts [.ptr pb off 0, .int cap, p, .int x.length] = true := by
    have a1 : u64.admits (.int cap) = true := by simp [MemTy.admits, IntTy.holds]; omega
    have a3 : u64.admits (.int x.length) = true := by simp [MemTy.admits, IntTy.holds]; omega
    have a0 : MemTy.ptr.admits (.ptr pb off 0) = true := rfl
    simp [Func.accepts, reallocateFn_2, adp, a0, a1, a3]
  let f := reallocateFn_2
  let mE := (m.allocLocals f.locals [.ptr pb off 0, .int cap, p, .int x.length]).1
  have hE : reallocateFn_2.call m [.ptr pb off 0, .int cap, p, .int x.length] k =
      { mem := mE, made := k, stack := [F f (List.range' m.next 35) 0 0], status := .running } := enter_call k acc
  rw [hE]
  have nE : mE.next = m.next + 35 := by rw [enter_next]; rfl
  have I0 : Inv [] (fun _ => False) m mE (List.range' m.next 35) := Inv.enter fresh
  have v0 : LV f mE (List.range' m.next 35) 0 (m.next + 0) .ptr (.ptr pb off 0) := Val.retarget (enter_param (m := m) rfl rfl) rfl rfl
  have v1 : LV f mE (List.range' m.next 35) 1 (m.next + 1) u64 (.int cap) := Val.retarget (enter_param (m := m) rfl rfl) rfl rfl
  have v2 : LV f mE (List.range' m.next 35) 2 (m.next + 2) .ptr p := Val.retarget (enter_param (m := m) rfl rfl adp) rfl rfl
  have v3 : LV f mE (List.range' m.next 35) 3 (m.next + 3) u64 (.int x.length) := Val.retarget (enter_param (m := m) rfl rfl) rfl rfl
  -- `std::string_view text` spilled into local 4.
  obtain ⟨mA, stA, ownA, szA, -, IA, KA, nA, -⟩ := live_obj (P := P) (o := orc) (k := k) (f := f) (L := (List.range' m.next 35)) (b := 0)
    (i := 0) (x := 4) (j := 4) (b0 := m.next + 4) (n := 16) I0 (by lk) rfl (by lk) rfl
  obtain ⟨mB, RB, v5B, IB, KB, nB, -⟩ := live_assign (P := P) (o := orc) (k := k) (f := f) (L := (List.range' m.next 35).set 4 mE.next) (b := 0)
    (i := 1) (x := 5) (j := 5) (b0 := m.next + 5) (rv := .use (.addr 4)) (v := .ptr mE.next 0 0) IA (by lk) rfl (by lk) rfl rfl
    (fun m1 _ => rvalue_addr (by lk)) rfl
  have oB : mB.Own mE.next ∧ (mB.blocks mE.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ownA KB (by om) (by om); exact ⟨a, by rw [b, szA]⟩
  obtain ⟨mC, stC, -, oC, rpC, -, szC, -, IC, KC, nC, -⟩ := assign_at (P := P) (o := orc) (k := k) (f := f) (L := ((List.range' m.next 35).set 4 mE.next).set 5 mA.next) (b := 0)
    (i := 3) (r := 5) (off := 0) (ty := .ptr) (v := p) IB rfl v5B oB.1 (by omega) (by rw [oB.2]; simp [MemTy.width])
    (rvalue_use ((v2.kp (KA.tr KB) (by om) (by om)
      (by lk)).val 0 3).operand) adp
  obtain ⟨mD, stD, -, oD, rnD, outD, szD, -, ID, KD, nD, -⟩ := assign_at (P := P) (o := orc) (k := k) (f := f)
    (L := ((List.range' m.next 35).set 4 mE.next).set 5 mA.next) (b := 0) (i := 4) (r := 5) (off := 8) (ty := u64)
    (v := .int x.length) IC rfl (v5B.kp KC (by om) (by om) rfl) oC
    (by omega) (by rw [szC, oB.2]; simp [MemTy.width])
    (rvalue_use ((v3.kp ((KA.tr KB).tr KC) (by om) (by om) (by lk)).val 0 4).operand) (by simp [MemTy.admits, IntTy.holds]; omega)
  have rpD : mD.read (.ptr mE.next 0 0) .ptr = some p := by
    rw [outD 0 .ptr 0 (Or.inl (by simp [MemTy.width]))]; exact rpC
  -- `const auto current = view();` into local 6.
  obtain ⟨mF, stF, ownF, szF, -, IF, KF, nF, -⟩ := live_obj (P := P) (o := orc) (k := k) (f := f)
    (L := ((List.range' m.next 35).set 4 mE.next).set 5 mA.next) (b := 0) (i := 5) (x := 6) (j := 6) (b0 := m.next + 6)
    (n := 16) ID (by lk) rfl (by lk) rfl
  obtain ⟨mG, RG, v7G, IG, KG, nG, -⟩ := live_assign (P := P) (o := orc) (k := k) (f := f)
    (L := (((List.range' m.next 35).set 4 mE.next).set 5 mA.next).set 6 mD.next) (b := 0) (i := 6) (x := 7) (j := 7)
    (b0 := m.next + 7) (rv := .use (.addr 6)) (v := .ptr mD.next 0 0) IF (by lk) rfl (by lk) rfl rfl
    (fun m1 _ => rvalue_addr (by lk)) rfl
  -- The memory up to here keeps everything below the frame.
  have KmG : Kp m mG (fun _ => False) := Kp.of_inv IG
  have hG : StrAt mG pb off s t := h.keep fresh KmG
  have oG : mG.Own mD.next ∧ (mG.blocks mD.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ownF KG (by om) (by om); exact ⟨a, by rw [b, szF]⟩
  have owns_lt : ∀ hb, Owns m pb off hb → hb < m.next := fun hb ow => own_lt (h.owns ow).2.own fresh
  have ownsG : ∀ hb, Owns mG pb off hb → Owns m pb off hb := fun hb ow => by
    unfold Owns at ow ⊢; rw [← KmG.read _ _ _ _ plt id]; exact ow
  let L7 := ((((List.range' m.next 35).set 4 mE.next).set 5 mA.next).set 6 mD.next).set 7 mF.next
  have v0G : LV f mG L7 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    v0.kp ((((((KA.tr KB).tr KC).tr KD).tr KF).tr KG)) (by om) (by om) (by lk)
  have evG : mG.operands (F f L7 0 8) [.copy (.var 7), .copy (.var 0)] = .ok (mG, [.ptr mD.next 0 0, .ptr pb off 0]) :=
    ops2 (v7G.val 0 8).operand (v0G.val 0 8).operand
  obtain ⟨nH, rH, mH, hpH, haH⟩ := call_rule (o := orc) (s := { mem := mG, made := k, stack := [F f L7 0 8], status := .running })
    (spec_view (.ptr mD.next 0 0) pb off s t) rfl rfl rfl evG found_view
    ⟨IG.fresh, rfl, hG, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite oG.1.root 0,
      fun _ _ _ e => by cases e; have := oG.2; omega, fun _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; omega,
      fun hb ow _ _ _ _ _ _ e1 e2 => by cases e1; cases e2; have := owns_lt hb (ownsG hb ow); omega⟩
  rcases rH with ((_ | _) | _ | _) <;> try exact hpH.elim
  obtain ⟨p0, dO, r0H, r8H, hH, WH⟩ := hpH
  obtain ⟨kH, RH⟩ := After.reach haH
  have stH : P.step orc { mem := mH, made := kH, stack := [F f L7 0 8], status := .ret none } =
      { mem := mH, made := kH, stack := [F f L7 0 9], status := .running } := step_resume (args := [.copy (.var 7), .copy (.var 0)]) rfl
  have KH : Kp mG mH (· = mD.next) := Kp.of_keeps WH.keeps (Nat.le_refl _)
    (fun b' _ ne _ _ _ e => by cases e; exact ne) WH.next
  have IH : Inv [] (fun _ => False) m mH L7 :=
    IG.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (WH.keeps.mono IG.next)
      fun _ _ _ e => by cases e; omega) (fun b' lt d => WH.keeps.dead b' lt d) WH.dead WH.fresh WH.next
  have nH := KH.next
  have ownH6 : mH.Own mD.next ∧ (mH.blocks mD.next).size = 16 :=
    ⟨WH.keeps.own _ (by om) oG.1, by rw [(WH.keeps.root _ _ (by om) oG.1.root).2.1, oG.2]⟩
  let E : Nat → Prop := fun b => m.next + 4 ≤ b
  have KRH : Kp mE mH E := (((((((KA.tr KB).tr KC).tr KD).tr KF).tr KG).tr KH).mono fun b _ h => by simp only [E]; om)
  -- `size_type size;`, `current.size() + text.size()` into it.
  obtain ⟨mI, stI, s8I, II, KI, nI⟩ := live_only (P := P) (o := orc) (k := kH) (f := f) (L := L7) (b := 0) (i := 9) (x := 8)
    (j := 8) (b0 := m.next + 8) (ty := u64) IH (by lk) rfl (by lk) rfl
  let L8 := L7.set 8 mH.next
  have ownI6 : mI.Own mD.next ∧ (mI.blocks mD.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ownH6.1 KI (by om) (by om); exact ⟨a, by rw [b, ownH6.2]⟩
  have rI0 : mI.read (.ptr mD.next 0 0) .ptr = some p0 := by rw [KI.read _ _ _ _ (by om) (by om)]; exact r0H
  have rI8 : mI.read (.ptr mD.next 8 0) u64 = some (.int s.size) := by rw [KI.read _ _ _ _ (by om) (by om)]; exact r8H
  have preV : ∀ (m1 m2 : Mem) (bx : Nat) (bo : Nat) (q : Value) (n : Nat), m2.Own bo → m2.read (.ptr bo 0 0) .ptr = some q →
      m2.read (.ptr bo 8 0) u64 = some (.int n) → bo ≠ bx → bo < m2.next → m1.Fresh →
      (∀ b', b' ≠ bx → b' ≠ m2.next → m1.blocks b' = m2.blocks b') → ViewPre (.ptr bo 0 0) q n m1 [.ptr bo 0 0] := by
    intro m1 m2 bx bo q n ow r1 r2 ne lt fr e
    have eb := e bo ne (by omega)
    exact ⟨fr, rfl, (Mem.Own.of_block_eq eb ow).root.canRead 0, by rw [read_of_block_eq eb]; exact r1,
      by rw [Value.shift, read_of_block_eq eb]; exact r2⟩
  obtain ⟨mJ, kJ, RJ, v9J, IJ, KJ, nJ⟩ := live_call (P := P) (o := orc) (k := kH) (f := f) (L := L8) (b := 0) (i := 10)
    (x := 9) (j := 9) (b0 := m.next + 9) (ty := u64) (y := 7) (u := .int s.size) II (by lk) rfl (by lk)
    rfl rfl (v7G.kp (KH.tr KI) (by om) (by om) (by lk)) (by decide) (by om) (by om) found_vs (spec_vs _ p0 s.size)
    (fun m1 fr e => preV m1 mI _ _ _ _ ownI6.1 rI0 rI8 (by om) (by om) fr e) (fun _ _ _ hp => sizePost hp)
    (by simp [MemTy.admits, IntTy.holds]; have := h.rep.1; have := h.rep.2.1; omega)
  let L9 := L8.set 9 mI.next
  have KDJ := KF.tr KG |>.tr KH |>.tr KI |>.tr KJ
  have ownJ4 : mJ.Own mE.next ∧ (mJ.blocks mE.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG oD KDJ (by om) (by om); exact ⟨a, by rw [b, szD, szC, oB.2]⟩
  have rJ0 : mJ.read (.ptr mE.next 0 0) .ptr = some p := by rw [KDJ.read _ _ _ _ (by om) (by om)]; exact rpD
  have rJ8 : mJ.read (.ptr mE.next 8 0) u64 = some (.int x.length) := by rw [KDJ.read _ _ _ _ (by om) (by om)]; exact rnD
  have KBJ := KC.tr KD |>.tr KDJ
  obtain ⟨mK, kK, RK, v10K, IK, KK, nK⟩ := live_call (P := P) (o := orc) (k := kJ) (f := f) (L := L9) (b := 0) (i := 12)
    (x := 10) (j := 10) (b0 := m.next + 10) (ty := u64) (y := 5) (u := .int x.length) IJ (by lk) rfl
    (by lk) rfl rfl (v5B.kp KBJ (by om) (by om) (by lk)) (by decide) (by om) (by om) found_vs
    (spec_vs _ p x.length) (fun m1 fr e => preV m1 mJ _ _ _ _ ownJ4.1 rJ0 rJ8 (by om) (by om) fr e)
    (fun _ _ _ hp => sizePost hp) (by simp [MemTy.admits, IntTy.holds]; omega)
  let L10 := L9.set 10 mJ.next
  have sz : s.size = t.length := h.rep.1
  have hsum : s.size + x.length ≤ cap := by omega
  obtain ⟨mL, RL, v11L, IL, KL, nL, -⟩ := live_assign (P := P) (o := orc) (k := kK) (f := f) (L := L10) (b := 0) (i := 14)
    (x := 11) (j := 11) (b0 := m.next + 11) (rv := .binop .add ⟨64, false⟩ (.copy (.var 9)) (.copy (.var 10)))
    (v := .int ((s.size + x.length : Nat) : Int)) IK (by lk) rfl (by lk) rfl rfl
    (fun m1 e => rvalue_binop'
      (((v9J.kp KK (by om) (by om) (by lk) : LV f mK L10 9 _ u64 _).eqb (e _ (by om) (by om))
        (by lk) : LV f m1 (L10.set 11 mK.next) 9 _ u64 _).val 0 15).int
      ((v10K.eqb (e _ (by om) (by om)) (by lk) : LV f m1 (L10.set 11 mK.next) 10 _ u64 _).val 0 15).int
      (add_eval (by omega) (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  let L11 := L10.set 11 mK.next
  obtain ⟨mM, stM, s8M, IM, KM, nM, -⟩ := assign_var (P := P) (o := orc) (k := kK) (f := f) (L := L11) (b := 0) (i := 16)
    (x := 8) (bx := mH.next) (ty := u64) (rv := .use (.copy (.var 11))) (v := .int ((s.size + x.length : Nat) : Int)) IL rfl
    (s8I.kpG (((KJ.tr KK).tr KL)) (by om) (by om) (by lk)) (by om)
    (rvalue_use (v11L.val 0 16).operand) (by simp [MemTy.admits, IntTy.holds]; omega)
  have KRM : Kp mE mM E := ((((((KRH.tr KI).tr KJ).tr KK).tr KL).tr KM).mono fun b _ h => by simp only [E]; om)
  obtain ⟨mN, RN, v12N, IN, KN, nN, -⟩ := live_assign (P := P) (o := orc) (k := kK) (f := f) (L := L11) (b := 0) (i := 17)
    (x := 12) (j := 12) (b0 := m.next + 12) (rv := .binop .le ⟨64, false⟩ (.copy (.var 8)) (.copy (.var 1)))
    (v := .int 1) IM (by lk) rfl (by lk) rfl rfl
    (fun m1 e => rvalue_binop' ((s8M.eqb (e _ (by om) (by om)) (by lk) : LV f m1 (L11.set 12 mM.next) 8 _ u64 _).val 0 18).int
      (((v1.kp KRM (by om) (by om) (by lk) : LV f mM L11 1 _ u64 _).eqb (e _ (by om) (by om))
        (by lk) : LV f m1 (L11.set 12 mM.next) 1 _ u64 _).val 0 18).int
      (by rw [le_eval (by omega) (by omega), ite_eq_left hsum]))
    rfl
  let L12 := L11.set 12 mM.next
  have stBr : P.step orc { mem := mN, made := kK, stack := [F f L12 0 19], status := .running } =
      { mem := mN, made := kK, stack := [F f L12 2 0], status := .running } := step_branch' rfl (v12N.val 0 19).int
  have R02 : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 35) 0 0], status := .running }
      { mem := mN, made := kK, stack := [F f L12 2 0], status := .running } :=
    (((((((((((((Reach.one stA).trans RB).step stC).step stD).step stF).trans RG).trans RH).step stH).step stI).trans RJ).trans
      RK).trans RL).step stM).trans RN |>.step stBr
  -- What block 0 leaves.
  have nM' := KM.next
  have nN' := KN.next
  have KHN := KI.tr KJ |>.tr KK |>.tr KL |>.tr KM |>.tr KN
  have KDN := KF.tr KG |>.tr KH |>.tr KHN
  have KRN : Kp mE mN E := (KRM.tr KN).mono fun b _ h => by simp only [E]; om
  have hN : StrAt mN pb off s t := h.keep fresh (Kp.of_inv IN)
  have v0N : LV f mN L12 0 (m.next + 0) .ptr (.ptr pb off 0) := v0.kp KRN (by om) (by om) (by lk)
  have v1N : LV f mN L12 1 (m.next + 1) u64 (.int cap) := v1.kp KRN (by om) (by om) (by lk)
  have v5N : LV f mN L12 5 mA.next .ptr (.ptr mE.next 0 0) := v5B.kp (KC.tr KD |>.tr KDN) (by om) (by om) (by lk)
  have v7N : LV f mN L12 7 mF.next .ptr (.ptr mD.next 0 0) := v7G.kp (KH.tr KHN) (by om) (by om) (by lk)
  have v8N : LV f mN L12 8 mH.next u64 (.int ((s.size + x.length : Nat) : Int)) := s8M.kp KN (by om) (by om) (by lk)
  have o4N : mN.Own mE.next ∧ (mN.blocks mE.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG oD KDN (by om) (by om); exact ⟨a, by rw [b, szD, szC, oB.2]⟩
  have r40N : mN.read (.ptr mE.next 0 0) .ptr = some p := by rw [KDN.read _ _ _ _ (by om) (by om)]; exact rpD
  have r48N : mN.read (.ptr mE.next 8 0) u64 = some (.int x.length) := by rw [KDN.read _ _ _ _ (by om) (by om)]; exact rnD
  have o6N : mN.Own mD.next ∧ (mN.blocks mD.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ownH6.1 KHN (by om) (by om); exact ⟨a, by rw [b, ownH6.2]⟩
  have r60N : mN.read (.ptr mD.next 0 0) .ptr = some p0 := by rw [KHN.read _ _ _ _ (by om) (by om)]; exact r0H
  have r68N : mN.read (.ptr mD.next 8 0) u64 = some (.int s.size) := by rw [KHN.read _ _ _ _ (by om) (by om)]; exact r8H
  have nDF : mF.next = mD.next + 1 := nF
  -- Block 2: `auto* storage = allocateBytes(*memory_, capacity + 1, 1); char* end = storage;`
  let G : Nat → Prop := fun b => (m.next + 13 ≤ b ∧ b < m.next + 35) ∨ mN.next ≤ b
  obtain ⟨q, rq, aq⟩ := hN.memory
  obtain ⟨mO, stO, s13O, IO, KO, nO⟩ := live_only (P := P) (o := orc) (k := kK) (f := f) (L := L12) (b := 2) (i := 0)
    (x := 13) (j := 13) (b0 := m.next + 13) (ty := .ptr) IN (by lk) rfl (by lk) rfl
  let L13 := L12.set 13 mN.next
  have ownpbO : mO.Own pb := (Kp.of_inv IO : Kp m mO fun _ => False).own pb plt id h.own
  have rqO : mO.read (.ptr pb (off + 0) 0) .ptr = some q := by
    rw [(Kp.of_inv IO : Kp m mO fun _ => False).read _ _ _ _ plt id, ← (Kp.of_inv IN : Kp m mN fun _ => False).read _ _ _ _ plt id]
    exact rq
  obtain ⟨mP, RP, v14P, IP, KP, nP, -⟩ := live_assign (P := P) (o := orc) (k := kK) (f := f) (L := L13) (b := 2) (i := 1)
    (x := 14) (j := 14) (b0 := m.next + 14) (rv := .use (.copy (.«at» 0 0 .ptr))) (v := q) IO (by lk) rfl (by lk) rfl rfl
    (fun m1 e => by
      have v0' : LV f m1 (L13.set 14 mO.next) 0 (m.next + 0) .ptr (.ptr pb off 0) :=
        ((v0N.kp KO (by om) (by om) (by lk) : LV f mO L13 0 _ _ _).eqb (e _ (by om) (by om)) (by lk))
      have ow := Mem.Own.of_block_eq (e pb (by om) (by om)) ownpbO
      have hr : m1.read (.ptr pb (off + 0) 0) .ptr = some q := by rw [read_of_block_eq (e pb (by om) (by om))]; exact rqO
      exact rvalue_use (operand_at (v0'.val 2 2).loc v0'.own v0'.read (offset_of_read (by rw [hr]; simp)) (load_own ow hr)))
    aq
  let L14 := L13.set 14 mO.next
  obtain ⟨mQ, RQ, v15Q, IQ, KQ, nQ, -⟩ := live_assign (P := P) (o := orc) (k := kK) (f := f) (L := L14) (b := 2) (i := 3)
    (x := 15) (j := 15) (b0 := m.next + 15) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) IP (by lk) rfl (by lk) rfl rfl
    (fun m1 _ => rvalue_cast_eq (int_const 1) rfl) rfl
  let L15 := L14.set 15 mP.next
  have KNQ := KO.tr KP |>.tr KQ
  obtain ⟨mR, RR, v16R, IR, KR, nR, -⟩ := live_assign (P := P) (o := orc) (k := kK) (f := f) (L := L15) (b := 2) (i := 5)
    (x := 16) (j := 16) (b0 := m.next + 16) (rv := .binop .add ⟨64, false⟩ (.copy (.var 1)) (.copy (.var 15)))
    (v := .int ((cap + 1 : Nat) : Int)) IQ (by lk) rfl (by lk) rfl rfl
    (fun m1 e => rvalue_binop'
      ((((v1N.kp KNQ (by om) (by om) (by lk)) : LV f mQ L15 1 _ u64 _).eqb (e _ (by om) (by om)) (by lk) :
        LV f m1 (L15.set 16 mQ.next) 1 _ u64 _).val 2 6).int
      ((v15Q.eqb (e _ (by om) (by om)) (by lk) : LV f m1 (L15.set 16 mQ.next) 15 _ u64 _).val 2 6).int
      (add_eval (b := 1) (by omega) (by omega) (by omega)))
    (by simp [MemTy.admits, IntTy.holds]; omega)
  let L16 := L15.set 16 mQ.next
  obtain ⟨mS, RS, v17S, IS, KS, nS, -⟩ := live_assign (P := P) (o := orc) (k := kK) (f := f) (L := L16) (b := 2) (i := 7)
    (x := 17) (j := 17) (b0 := m.next + 17) (rv := .cast ⟨64, false⟩ (.const 1)) (v := .int 1) IR (by lk) rfl (by lk) rfl rfl
    (fun m1 _ => rvalue_cast_eq (int_const 1) rfl) rfl
  let L17 := L16.set 17 mR.next
  obtain ⟨mT, stT, s18T, IT, KT, nT⟩ := live_only (P := P) (o := orc) (k := kK) (f := f) (L := L17) (b := 2) (i := 9)
    (x := 18) (j := 18) (b0 := m.next + 18) (ty := .ptr) IS (by lk) rfl (by lk) rfl
  let L18 := L17.set 18 mS.next
  have KPT := KQ.tr KR |>.tr KS |>.tr KT
  have evT : mT.operands (F f L18 2 10) [.copy (.var 14), .copy (.var 16), .copy (.var 17)] =
      .ok (mT, [q, .int ((cap + 1 : Nat) : Int), .int 1]) :=
    ops3 ((v14P.kp KPT (by om) (by om) (by lk) : LV f mT L18 14 _ _ _).val 2 10).operand
      ((v16R.kp (KS.tr KT) (by om) (by om) (by lk) : LV f mT L18 16 _ _ _).val 2 10).operand
      ((v17S.kp KT (by om) (by om) (by lk) : LV f mT L18 17 _ _ _).val 2 10).operand
  obtain ⟨nU, rU, mU, ⟨hpU, granted⟩, haU⟩ := call_rule_oracle (o := orc)
    (s := { mem := mT, made := kK, stack := [F f L18 2 10], status := .running })
    (TbcHeap.Lowered.BoxInt.allocateBytes_oracle P nf found_a2 q ((cap + 1 : Nat) : Int) 1) rfl rfl rfl evT found_ab
    ⟨IT.fresh, rfl, aq, by omega, by omega, by omega, by omega⟩
  have R0T : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 35) 0 0], status := .running }
      { mem := mT, made := kK, stack := [F f L18 2 10], status := .running } :=
    ((((R02.step stO).trans RP).trans RQ).trans RR).trans RS |>.step stT
  rcases rU with ((_ | vU) | _ | eU) <;> try exact hpU.elim
  rotate_left
  · -- `malloc` gave null: `std::bad_alloc` unwinds out of `reallocate`.
    obtain ⟨rfl, al⟩ := hpU
    rcases al.result with ⟨-, dead⟩ | ⟨_, -, e, -⟩
    rotate_left
    · cases e
    have hs := haU.unwind_eq
    rw [unwindInto_out (by rfl)] at hs
    have IU : Inv [] (fun _ => False) m mU L18 := IT.call (KeepsOut.of_eq al.low) dead al.fresh al.next
    obtain ⟨kF, freshF, deadF, nextF⟩ := IU.release (fr := F f L18 2 10) rfl
    refine Reach.done (post := fun r m' => ReallocPost pb off s t cap x m _ r m' ∧ Granted orc r) (r := .unwind "std::bad_alloc") (R0T.trans ⟨nU, hs⟩) ⟨rfl, rfl⟩ ⟨⟨rfl, h.keep fresh (Kp.of_keepsAll kF.all nextF), kF.all, freshF, deadF,
      nextF⟩, granted (by show ((cap + 1 : Nat) : Int).toNat ≤ ptrdiffMax; unfold ptrdiffMax; omega)⟩
  obtain ⟨al, nnull⟩ := hpU
  rcases al.result with ⟨e, -⟩ | ⟨hbN, -, rfl, -, -⟩
  · exact absurd e nnull
  obtain ⟨IU, leN, ltN, blkN, hnN, lowU⟩ := IT.allocG al
  have szN : (Int.toNat ((cap + 1 : Nat) : Int)) = cap + 1 := rfl
  rw [szN] at blkN
  obtain ⟨kU, hsU⟩ := After.reach haU
  have KU : Kp mT mU (fun _ => False) := Kp.of_blocks (fun b lt _ => lowU b lt) al.next
  obtain ⟨mV, hwV, v18V, oV, nV, fV, aV⟩ :=
    (s18T.kpG KU (by om) (by om) rfl |>.retarget rfl rfl : Slot mU (F f L18 2 10) 18 mS.next .ptr).store (v := .ptr hbN 0 0) rfl
  have stV : P.step orc { mem := mU, made := kU, stack := [F f L18 2 10], status := .ret (some (.ptr hbN 0 0)) } =
      { mem := mV, made := kU, stack := [F f L18 2 11], status := .running } := step_resume_some rfl hwV
  have IV : Inv [] (fun _ => False) m mV (hbN :: L18) :=
    IU.local_ (fun b lt => oV b (by om)) (fV IU.fresh) aV (Nat.le_of_eq nV.symm)
  have KV : Kp mU mV (· = mS.next) := Kp.of_blocks (fun b _ ne => oV b ne) (Nat.le_of_eq nV.symm)
  have nU' := al.next
  have KOV := KP.tr KQ |>.tr KR |>.tr KS |>.tr KT |>.tr KU |>.tr KV
  obtain ⟨mW, stW, v13W, IW, KW, nW, -⟩ := assign_var (P := P) (o := orc) (k := kU) (f := f) (L := L18) (b := 2) (i := 11)
    (x := 13) (bx := mN.next) (ty := .ptr) (rv := .use (.copy (.var 18))) (v := .ptr hbN 0 0) IV rfl
    (s13O.kpG KOV (by om) (by om) (by lk)) (by om) (rvalue_use (v18V.retarget rfl rfl : Val mV (F f L18 2 11) 18 _ _ _).operand) rfl
  obtain ⟨mX, RX, v19X, IX, KX, nX, -⟩ := live_assign (P := P) (o := orc) (k := kU) (f := f) (L := L18) (b := 2) (i := 12)
    (x := 19) (j := 19 + 1) (b0 := m.next + 19) (rv := .use (.copy (.var 13))) (v := .ptr hbN 0 0) IW (by lk) rfl (by lk)
    rfl rfl (fun m1 e => rvalue_use ((v13W.eqb (e _ (by om) (by om)) (by lk) : LV f m1 (L18.set 19 mW.next) 13 _ _ _).val 2 13).operand)
    rfl
  let L19 := L18.set 19 mW.next
  have KNX := KO.tr KOV |>.tr KW |>.tr KX
  have o6X : mX.Own mD.next ∧ (mX.blocks mD.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG o6N.1 KNX (by om) (by om); exact ⟨a, by rw [b, o6N.2]⟩
  have r60X : mX.read (.ptr mD.next 0 0) .ptr = some p0 := by rw [KNX.read _ _ _ _ (by om) (by om)]; exact r60N
  have r68X : mX.read (.ptr mD.next 8 0) u64 = some (.int s.size) := by rw [KNX.read _ _ _ _ (by om) (by om)]; exact r68N
  obtain ⟨mY, kY, RY, v20Y, IY, KY, nY⟩ := live_call (P := P) (o := orc) (k := kU) (f := f) (L := L19) (b := 2) (i := 14)
    (x := 20) (j := 20 + 1) (b0 := m.next + 20) (ty := bool) (y := 7) (u := .int (if s.size = 0 then 1 else 0)) IX (by lk) rfl
    (by lk) rfl rfl (v7N.kp KNX (by om) (by om) (by lk)) (by decide) (by om) (by om) found_ve (spec_ve _ p0 s.size)
    (fun m1 fr e => preV m1 mX _ _ _ _ o6X.1 r60X r68X (by om) (by om) fr e) (fun _ _ _ hp => emptyPost hp)
    (by split <;> rfl)
  let L20 := L19.set 20 mX.next
  have stBr2 : P.step orc { mem := mY, made := kY, stack := [F f L20 2 16], status := .running } =
      { mem := mY, made := kY, stack := [F f L20 (if s.size = 0 then 4 else 3) 0], status := .running } := by
    rw [step_branch' rfl (v20Y.val 2 16).int]
    by_cases e : s.size = 0 <;> simp [e] <;> rfl
  have R0Y : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 35) 0 0], status := .running }
      { mem := mY, made := kY, stack := [F f L20 (if s.size = 0 then 4 else 3) 0], status := .running } :=
    (((((R0T.trans hsU).step stV).step stW).trans RX).trans RY).step stBr2
  -- What block 2 leaves.
  have nY' := nY
  have IY' : Inv [] (fun _ => False) m mY (hbN :: L20) := IY
  have KXY := KNX.tr KY
  have hY : StrAt mY pb off s t := h.keep fresh (Kp.of_inv IY')
  have v19Y : LV f mY L20 19 mW.next .ptr (.ptr hbN 0 0) := v19X.kp KY (by om) (by om) (by lk)
  have v7Y : LV f mY L20 7 mF.next .ptr (.ptr mD.next 0 0) := v7N.kp KXY (by om) (by om) (by lk)
  have v5Y : LV f mY L20 5 mA.next .ptr (.ptr mE.next 0 0) := v5N.kp KXY (by om) (by om) (by lk)
  have v0Y : LV f mY L20 0 (m.next + 0) .ptr (.ptr pb off 0) := v0N.kp KXY (by om) (by om) (by lk)
  have v1Y : LV f mY L20 1 (m.next + 1) u64 (.int cap) := v1N.kp KXY (by om) (by om) (by lk)
  have v8Y : LV f mY L20 8 mH.next u64 (.int ((s.size + x.length : Nat) : Int)) := v8N.kp KXY (by om) (by om) (by lk)
  have v13Y : LV f mY L20 13 mN.next .ptr (.ptr hbN 0 0) := v13W.kp (KX.tr KY) (by om) (by om) (by lk)
  have o6Y : mY.Own mD.next ∧ (mY.blocks mD.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG o6X.1 KY (by om) (by om); exact ⟨a, by rw [b, o6X.2]⟩
  have r60Y : mY.read (.ptr mD.next 0 0) .ptr = some p0 := by rw [KY.read _ _ _ _ (by om) (by om)]; exact r60X
  have r68Y : mY.read (.ptr mD.next 8 0) u64 = some (.int s.size) := by rw [KY.read _ _ _ _ (by om) (by om)]; exact r68X
  have KNY := KNX.tr KY
  have o4Y : mY.Own mE.next ∧ (mY.blocks mE.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG o4N.1 KNY (by om) (by om); exact ⟨a, by rw [b, o4N.2]⟩
  have r40Y : mY.read (.ptr mE.next 0 0) .ptr = some p := by rw [KNY.read _ _ _ _ (by om) (by om)]; exact r40N
  have r48Y : mY.read (.ptr mE.next 8 0) u64 = some (.int x.length) := by rw [KNY.read _ _ _ _ (by om) (by om)]; exact r48N
  have KUY := KV.tr KW |>.tr KX |>.tr KY
  have oNU : mU.Own hbN := ⟨by rw [blkN]; rfl, by rw [blkN]; rfl⟩
  have oNY : mY.Own hbN ∧ (mY.blocks hbN).size = cap + 1 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG oNU KUY (by om) (by om); exact ⟨a, by rw [b, blkN]; rfl⟩
  have kNY : (mY.blocks hbN).kind = .heap := by rw [KUY.kind _ (by om) (by om), blkN]; rfl
  -- The `String`'s bytes, where `view()` found them.
  have src : ∃ sb so st, p0 = .ptr sb so st ∧ mY.CanRead (.ptr sb so st) ∧ sb < m.next ∧
      ∀ i (hi : i < t.length), mY.read (.ptr sb (so + i) 0) i8 = some (.int (sbyte t[i])) := by
    rcases dO with ⟨hs, rfl⟩ | ⟨hs, hb, ow, rfl⟩
    · rcases hY.repr with ⟨-, ht, -⟩ | ⟨hs', -⟩
      · exact ⟨pb, off + 8, 0, rfl, hY.own.root.canRead _, plt, ht.1⟩
      · rw [hs] at hs'; cases hs'
    · have owY : Owns mY pb off hb := by
        unfold Owns at ow ⊢; rw [(Kp.of_inv IY' : Kp m mY fun _ => False).read _ _ _ _ plt id]; rw [← KmG.read _ _ _ _ plt id]
        exact ow
      have ht := (hY.owns owY).2
      exact ⟨hb, 0, 0, rfl, ht.own.root.canRead _, owns_lt hb (ownsG hb ow), ht.text.1⟩
  obtain ⟨sb, so, st, rfl, crY, sblt, txY⟩ := src
  have hnL20 : hbN ∉ L20 := Inv.not_mem_set (Inv.not_mem_set hnN (by om)) (by om)
  -- Block 3: the `String`'s bytes into the new storage.
  have B3 : ∃ m4 k4 L4, Reach P orc { mem := mY, made := kY, stack := [F f L20 (if s.size = 0 then 4 else 3) 0], status := .running }
        { mem := m4, made := k4, stack := [F f L4 4 0], status := .running } ∧
      (∀ w, w ≠ 21 → w ≠ 22 → w ≠ 23 → w ≠ 24 → L4[w]? = L20[w]?) ∧
      LV f m4 L4 19 mW.next .ptr (.ptr hbN t.length 0) ∧ Inv [] (fun _ => False) m m4 (hbN :: L4) ∧
      Kp mY m4 (fun q => q = hbN ∨ q = mW.next ∨ (m.next + 21 ≤ q ∧ q ≤ m.next + 24)) ∧
      m4.Own hbN ∧ (m4.blocks hbN).size = cap + 1 ∧ (m4.blocks hbN).kind = .heap ∧
      (∀ i (hi : i < t.length), m4.read (.ptr hbN i 0) i8 = some (.int (sbyte t[i]))) ∧ hbN ∉ L4 := by
    by_cases e0 : s.size = 0
    · have tl : t.length = 0 := by omega
      rw [if_pos e0]
      refine ⟨mY, kY, L20, Reach.refl _, fun _ _ _ _ _ => rfl, by rw [tl]; exact v19Y, IY', Kp.refl _ _, oNY.1, oNY.2, kNY,
        fun i hi => by omega, hnL20⟩
    · rw [if_neg e0]
      obtain ⟨m4, k4, L4, R4, hL4, v19, I4, K4, oN4, sN4, kN4, cp4, -, nm4⟩ := copy_block (P := P) (o := orc) (k := kY) (f := f)
        (L := L20) (blk := 3) (nxt := 4) (a := 21) (b := 22) (c := 23) (d := 24) (y := 7) (z := 19) (ba := m.next + 21)
        (bb := m.next + 22) (bc := m.next + 23) (bd := m.next + 24) (lo := m.next + 35) (ob := 0) (n := s.size)
        nm found_vs found_vd spec_vs spec_vd (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl)
        (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) rfl rfl rfl rfl
        (by lk) (by lk) (by lk) (by lk) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        IY' v19Y v7Y (by omega) (by omega) (by omega) (by omega) (by om) (by om) (by om) (by om) (by om) (by om) (by om)
        (by om) (by om) o6Y.1 r60Y r68Y crY sblt (by omega) (by omega)
        ⟨_, txY (s.size - 1) (by omega)⟩ oNY.1 (by rw [oNY.2]; omega)
      refine ⟨m4, k4, L4, R4, hL4, by rw [← sz]; simpa using v19, I4, K4.mono fun q _ h => by om, oN4, by rw [sN4, oNY.2],
        by rw [kN4, kNY], fun i hi => ?_, nm4 hnL20⟩
      have := cp4 i i8 (by simp [MemTy.width]; omega)
      rw [Nat.zero_add] at this
      rw [this]; exact txY i hi
  obtain ⟨m4, k4, L4, R4, hL4, v19_4, I4, K4, oN4, sN4, kN4, tx4, hnL4⟩ := B3
  -- Block 4: `if (!text.empty())`.
  have h25 : L4[25]? = some (m.next + 25) := by rw [hL4 25 (by decide) (by decide) (by decide) (by decide)]; lk
  have o44 : m4.Own mE.next ∧ (m4.blocks mE.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG o4Y.1 K4 (by om) (by om); exact ⟨a, by rw [b, o4Y.2]⟩
  have r404 : m4.read (.ptr mE.next 0 0) .ptr = some p := by rw [K4.read _ _ _ _ (by om) (by om)]; exact r40Y
  have r484 : m4.read (.ptr mE.next 8 0) u64 = some (.int x.length) := by rw [K4.read _ _ _ _ (by om) (by om)]; exact r48Y
  have nK4 := K4.next
  obtain ⟨mZ, kZ, RZ, v25Z, IZ, KZ, nZ⟩ := live_call (P := P) (o := orc) (k := k4) (f := f) (L := L4) (b := 4) (i := 0)
    (x := 25) (j := 25 + 1) (b0 := m.next + 25) (ty := bool) (y := 5) (u := .int (if x.length = 0 then 1 else 0)) I4 h25 rfl
    h25 rfl rfl (v5Y.kp K4 (by om) (by om) (hL4 5 (by decide) (by decide) (by decide) (by decide))) (by decide) (by om)
    (by om) found_ve (spec_ve _ p x.length) (fun m1 fr e => preV m1 m4 _ _ _ _ o44.1 r404 r484 (by om) (by om) fr e)
    (fun _ _ _ hp => emptyPost hp) (by split <;> rfl)
  let L25 := L4.set 25 m4.next
  have stBr4 : P.step orc { mem := mZ, made := kZ, stack := [F f L25 4 2], status := .running } =
      { mem := mZ, made := kZ, stack := [F f L25 (if x.length = 0 then 6 else 5) 0], status := .running } := by
    rw [step_branch' rfl (v25Z.val 4 2).int]
    by_cases e : x.length = 0 <;> simp [e] <;> rfl
  have IZ' : Inv [] (fun _ => False) m mZ (hbN :: L25) := IZ
  have hL25 : ∀ w, w ≠ 21 → w ≠ 22 → w ≠ 23 → w ≠ 24 → w ≠ 25 → L25[w]? = L20[w]? := fun w a b c d e => by
    rw [← hL4 w a b c d]; exact List.getElem?_set_ne (Ne.symm e)
  have v19Z : LV f mZ L25 19 mW.next .ptr (.ptr hbN t.length 0) := v19_4.kps KZ (by om) (by om) (by decide) _
  have v5Z : LV f mZ L25 5 mA.next .ptr (.ptr mE.next 0 0) := (v5Y.kp (K4.tr KZ) (by om) (by om)
    (hL25 5 (by decide) (by decide) (by decide) (by decide) (by decide)))
  have oNZ : mZ.Own hbN ∧ (mZ.blocks hbN).size = cap + 1 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG oN4 KZ (by om) (by om); exact ⟨a, by rw [b, sN4]⟩
  have o4Z : mZ.Own mE.next ∧ (mZ.blocks mE.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG o44.1 KZ (by om) (by om); exact ⟨a, by rw [b, o44.2]⟩
  have r40Z : mZ.read (.ptr mE.next 0 0) .ptr = some p := by rw [KZ.read _ _ _ _ (by om) (by om)]; exact r404
  have r48Z : mZ.read (.ptr mE.next 8 0) u64 = some (.int x.length) := by rw [KZ.read _ _ _ _ (by om) (by om)]; exact r484
  have txZ : ∀ i (hi : i < t.length), mZ.read (.ptr hbN i 0) i8 = some (.int (sbyte t[i])) := fun i hi => by
    rw [KZ.read _ _ _ _ (by om) (by om)]; exact tx4 i hi
  have KmZ : Kp m mZ (fun _ => False) := Kp.of_inv IZ'
  have hnL25 : hbN ∉ L25 := Inv.not_mem_set hnL4 (by om)
  -- Block 5: the text into the new storage, after the `String`'s bytes.
  have B5 : ∃ m6 k6 L6, Reach P orc { mem := mZ, made := kZ, stack := [F f L25 (if x.length = 0 then 6 else 5) 0], status := .running }
        { mem := m6, made := k6, stack := [F f L6 6 0], status := .running } ∧
      (∀ w, w ≠ 26 → w ≠ 27 → w ≠ 28 → w ≠ 29 → L6[w]? = L25[w]?) ∧
      LV f m6 L6 19 mW.next .ptr (.ptr hbN (t.length + x.length) 0) ∧ Inv [] (fun _ => False) m m6 (hbN :: L6) ∧
      Kp mZ m6 (fun q => q = hbN ∨ q = mW.next ∨ (m.next + 26 ≤ q ∧ q ≤ m.next + 29)) ∧
      m6.Own hbN ∧ (m6.blocks hbN).size = cap + 1 ∧ (m6.blocks hbN).kind = .heap ∧
      (∀ i (hi : i < t.length), m6.read (.ptr hbN i 0) i8 = some (.int (sbyte t[i]))) ∧
      (∀ i (hi : i < x.length), m6.read (.ptr hbN (t.length + i) 0) i8 = some (.int (sbyte x[i]))) ∧ hbN ∉ L6 := by
    by_cases e0 : x.length = 0
    · rw [if_pos e0]
      refine ⟨mZ, kZ, L25, Reach.refl _, fun _ _ _ _ _ => rfl, by rw [e0, Nat.add_zero]; exact v19Z, IZ', Kp.refl _ _, oNZ.1,
        oNZ.2, by rw [KZ.kind _ (by om) (by om), kN4], txZ, fun i hi => by omega, hnL25⟩
    · rw [if_neg e0]
      rcases tx with ex | ⟨xb, xo, tg, rfl, cr, fit, rd⟩
      · rw [ex] at e0; exact absurd rfl e0
      have xblt : xb < m.next := fresh.lt_of_canRead cr
      have rdZ : ∀ i (hi : i < x.length), mZ.read (.ptr xb (xo + i) 0) i8 = some (.int (sbyte x[i])) := fun i hi => by
        rw [KmZ.read _ _ _ _ xblt id]; exact rd i hi
      obtain ⟨m6, k6, L6, R6, hL6, v19, I6, K6, oN6, sN6, kN6, cp6, out6, nm6⟩ := copy_block (P := P) (o := orc) (k := kZ) (f := f)
        (L := L25) (blk := 5) (nxt := 6) (a := 26) (b := 27) (c := 28) (d := 29) (y := 5) (z := 19) (ba := m.next + 26)
        (bb := m.next + 27) (bc := m.next + 28) (bd := m.next + 29) (lo := m.next + 35) (ob := t.length) (n := x.length)
        nm found_vs found_vd spec_vs spec_vd (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl)
        (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) (fun _ => rfl) rfl rfl rfl rfl
        (by rw [hL25 26 (by decide) (by decide) (by decide) (by decide) (by decide)]; lk)
        (by rw [hL25 27 (by decide) (by decide) (by decide) (by decide) (by decide)]; lk)
        (by rw [hL25 28 (by decide) (by decide) (by decide) (by decide) (by decide)]; lk)
        (by rw [hL25 29 (by decide) (by decide) (by decide) (by decide) (by decide)]; lk)
        (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide) (by decide)
        IZ' v19Z v5Z (by omega) (by omega) (by omega) (by omega) (by om) (by om) (by om) (by om) (by om) (by om) (by om)
        (by om) (by om) o4Z.1 r40Z r48Z ((Kp.of_inv IZ' : Kp m mZ fun _ => False).can _ _ _ xblt id cr) xblt (by omega)
        (by omega) ⟨_, rdZ (x.length - 1) (by omega)⟩ oNZ.1 (by rw [oNZ.2]; omega)
      refine ⟨m6, k6, L6, R6, hL6, v19, I6, K6.mono fun q _ h => by om, oN6, by rw [sN6, oNZ.2],
        by rw [kN6, KZ.kind _ (by om) (by om), kN4], fun i hi => ?_, fun i hi => ?_, nm6 hnL25⟩
      · rw [out6 i i8 (Or.inl (by simp [MemTy.width]; omega))]; exact txZ i hi
      · rw [cp6 i i8 (by simp [MemTy.width]; omega)]; exact rdZ i hi
  obtain ⟨m6, k6, L6, R6, hL6, v19_6, I6, K6, oN6, sN6, kN6, txt6, txx6, hnL6⟩ := B5
  have lk6 : ∀ w, w < 21 ∨ 29 < w → L6[w]? = L20[w]? := fun w hw => by
    rw [hL6 w (by omega) (by omega) (by omega) (by omega), hL25 w (by omega) (by omega) (by omega) (by omega) (by omega)]
  have len6 : 34 < L6.length := by
    have e : L6[34]? = some (m.next + 34) := by rw [lk6 34 (by omega)]; lk
    rcases Nat.lt_or_ge 34 L6.length with h' | h'
    · exact h'
    · rw [List.getElem?_eq_none h'] at e; cases e
  have KY6 := K4.tr KZ |>.tr K6
  have nK6 := K6.next
  have nKZ := KZ.next
  have I6' : Inv [] (fun _ => False) m m6 (hbN :: L6) := I6
  -- Block 6: `*end = '\0'; release();`
  obtain ⟨m60, st60, -, ow60, rd60, out60, sz60, kd60, I60, K60, n60, -⟩ := assign_at (P := P) (o := orc) (k := k6) (f := f)
    (L := L6) (b := 6) (i := 0) (r := 19) (off := 0) (ty := i8) (v := .int 0) I6' rfl v19_6 oN6 (by om)
    (by rw [sN6]; simp [MemTy.width]; omega) rvalue_const rfl
  have v0_60 : LV f m60 L6 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    v0Y.kp (KY6.tr K60) (by om) (by om) (lk6 0 (by omega))
  have KmI60 : Kp m m60 (fun _ => False) := Kp.of_inv I60
  obtain ⟨nR, rR, mR, hpR, haR⟩ := call_rule (o := orc) (s := { mem := m60, made := k6, stack := [F f L6 6 1], status := .running })
    (spec_rel pb off s t) rfl rfl rfl (ops1 (v0_60.val 6 1).operand) found_rel ⟨I60.fresh, rfl, h.keep fresh KmI60⟩
  rcases rR with ((_ | _) | _ | _) <;> try exact hpR.elim
  obtain ⟨kR, freedR, freshR, deadR, nextR⟩ := hpR
  obtain ⟨kR', RR⟩ := After.reach haR
  have stR : P.step orc { mem := mR, made := kR', stack := [F f L6 6 1], status := .ret none } =
      { mem := mR, made := kR', stack := [F f L6 6 2], status := .running } := step_resume (args := [.copy (.var 0)]) rfl
  have owns60 : ∀ b, Owns m60 pb off b → Owns m pb off b := fun b ow => by
    unfold Owns at ow ⊢; rw [← KmI60.read _ _ _ _ plt id]; exact ow
  have nOwnN : ¬Owns m60 pb off hbN := fun ow => by have := owns_lt hbN (owns60 hbN ow); omega
  have nOwnPb : ¬Owns m60 pb off pb := fun ow => by
    have ow' := owns60 pb ow
    rcases h.repr with ⟨hs, -⟩ | ⟨-, -, -, hb, ne, r8, -⟩
    · have := (h.owns ow').1; rw [hs] at this; cases this
    · unfold Owns at ow'; rw [r8] at ow'; cases ow'; exact ne rfl
  have IR : Inv [] (Owns m60 pb off) m mR (hbN :: L6) :=
    (I60.weaken (rs' := []) (own' := Owns m60 pb off) (by simp) (fun _ h => h.elim)).call kR deadR freshR nextR
  have KR6 : Kp m60 mR (Owns m60 pb off) := Kp.of_keepsOut kR nextR
  have nR6 := KR6.next
  have KR6' : Kp m60 mR (fun b => b < m.next) := KR6.mono fun b _ ow => owns_lt b (owns60 b ow)
  -- `representation_.heap = {raw(storage), size, capacity | heap_flag};` through a temporary, local 30.
  obtain ⟨m62, st62, ow62, sz62, -, I62, K62, n62, -⟩ := live_obj (P := P) (o := orc) (k := kR') (f := f) (L := L6) (b := 6)
    (i := 2) (x := 30) (j := 30 + 1) (b0 := m.next + 30) (n := 24) IR (by show L6[30]? = _; rw [lk6 30 (by omega)]; lk) rfl
    (by rw [lk6 30 (by omega)]; lk) rfl
  let L30 := L6.set 30 mR.next
  obtain ⟨m64, R64, v31, I64, K64, n64, -⟩ := live_assign (P := P) (o := orc) (k := kR') (f := f) (L := L30) (b := 6) (i := 3)
    (x := 31) (j := 31 + 1) (b0 := m.next + 31) (rv := .use (.addr 30)) (v := .ptr mR.next 0 0) I62
    (by show L30[31]? = _; rw [List.getElem?_set_ne (by decide), lk6 31 (by omega)]; lk) rfl
    (by rw [List.getElem?_set_ne (by decide), lk6 31 (by omega)]; lk) rfl rfl (fun m1 _ => rvalue_addr (by
      show (L30.set 31 _)[30]? = _; rw [List.getElem?_set_ne (by decide)]; exact List.getElem?_set_self (by omega))) rfl
  let L31 := L30.set 31 m62.next
  have v13_64 : LV f m64 L31 13 mN.next .ptr (.ptr hbN 0 0) :=
    v13Y.kp (KY6.tr K60 |>.tr KR6' |>.tr K62 |>.tr K64) (by om) (by om)
      (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), lk6 13 (by omega)])
  have K64' := K62.tr K64
  obtain ⟨m66, k66, R66, v32, I66, K66, n66⟩ := live_call (P := P) (o := orc) (k := kR') (f := f) (L := L31) (b := 6) (i := 5)
    (x := 32) (j := 32 + 1) (b0 := m.next + 32) (ty := .ptr) (y := 13) (u := .ptr hbN 0 0) I64
    (by show L31[32]? = _; rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), lk6 32 (by omega)]; lk) rfl
    (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), lk6 32 (by omega)]; lk) rfl rfl v13_64
    (by decide) (by om) (by om) found_raw (spec_raw (.ptr hbN 0 0)) (fun m1 fr _ => ⟨fr, rfl, rfl⟩)
    (fun _ _ _ hp => rawPost hp) rfl
  let L32 := L31.set 32 m64.next
  have B30 : m66.Own mR.next ∧ (m66.blocks mR.next).size = 24 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ow62 (K64.tr K66) (by om) (by om); exact ⟨a, by rw [b, sz62]⟩
  have v31_66 : LV f m66 L32 31 m62.next .ptr (.ptr mR.next 0 0) := v31.kps K66 (by om) (by om) (by decide) _
  obtain ⟨m67, st67, -, ow67, rd67, out67, sz67, -, I67, K67, n67, -⟩ := assign_at (P := P) (o := orc) (k := k66) (f := f)
    (L := L32) (b := 6) (i := 7) (r := 31) (off := 0) (ty := .ptr) (v := .ptr hbN 0 0) I66 rfl v31_66 B30.1 (by om)
    (by rw [B30.2]; simp [MemTy.width]) (rvalue_use (v32.val 6 7).operand) rfl
  have v8_67 : LV f m67 L32 8 mH.next u64 (.int ((s.size + x.length : Nat) : Int)) :=
    v8Y.kp (KY6.tr K60 |>.tr KR6' |>.tr K64' |>.tr K66 |>.tr K67) (by om) (by om)
      (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
        lk6 8 (by omega)])
  obtain ⟨m68, st68, -, ow68, rd68, out68, sz68, -, I68, K68, n68, -⟩ := assign_at (P := P) (o := orc) (k := k66) (f := f)
    (L := L32) (b := 6) (i := 8) (r := 31) (off := 8) (ty := u64) (v := .int ((s.size + x.length : Nat) : Int)) I67 rfl
    (v31_66.kp K67 (by om) (by om) rfl) ow67 (by om) (by rw [sz67, B30.2]; simp [MemTy.width])
    (rvalue_use (v8_67.val 6 8).operand) (by simp [MemTy.admits, IntTy.holds]; omega)
  have v1_68 : LV f m68 L32 1 (m.next + 1) u64 (.int cap) :=
    v1Y.kp (KY6.tr K60 |>.tr KR6' |>.tr K64' |>.tr K66 |>.tr K67 |>.tr K68) (by om) (by om)
      (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
        lk6 1 (by omega)])
  obtain ⟨m70, R70, v33, I70, K70, n70, -⟩ := live_assign (P := P) (o := orc) (k := k66) (f := f) (L := L32) (b := 6) (i := 9)
    (x := 33) (j := 33 + 1) (b0 := m.next + 33)
    (rv := .bitop .or ⟨64, false⟩ (.copy (.var 1)) (.const 9223372036854775808)) (v := .int ((cap + heapFlag : Nat) : Int)) I68
    (by show L32[33]? = _; rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide), lk6 33 (by omega)]; lk) rfl
    (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      lk6 33 (by omega)]; lk) rfl rfl
    (fun m1 e => by
      rw [rvalue_bitop' ((v1_68.eqb (e _ (by om) (by om)) (List.getElem?_set_ne (by decide)) :
        LV f m1 (L32.set 33 m68.next) 1 _ u64 _).val 6 10).int (int_const _), or_flag (by omega)])
    (u64_adm (flag_lt hcap))
  let L33 := L32.set 33 m68.next
  obtain ⟨m71, st71, -, ow71, rd71, out71, sz71, -, I71, K71, n71, -⟩ := assign_at (P := P) (o := orc) (k := k66) (f := f)
    (L := L33) (b := 6) (i := 11) (r := 31) (off := 16) (ty := u64) (v := .int ((cap + heapFlag : Nat) : Int)) I70 rfl
    (v31_66.kp (K67.tr K68 |>.tr K70) (by om) (by om) (List.getElem?_set_ne (by decide))) (ow68.kpG K70 (by om) (by om)).1
    (by om) (by rw [(ow68.kpG K70 (by om) (by om)).2, sz68, sz67, B30.2]; simp [MemTy.width])
    (rvalue_use (v33.val 6 11).operand) (u64_adm (flag_lt hcap))
  have KmI71 : Kp m m71 (Owns m60 pb off) :=
    ⟨fun b o tg ty lt ne => I71.keeps.read b o tg ty lt ne (by simp), fun b o tg lt ne c => I71.keeps.can b o tg lt ne (by simp) c,
     fun b n lt ne r => I71.keeps.root b n lt ne r, fun b lt ne o => I71.keeps.owned b lt ne o, fun b lt _ => I71.keeps.kind b lt,
     fun b lt _ d => I71.keeps.dead b lt d, I71.next⟩
  have ownpb71 : m71.Own pb := KmI71.own pb plt nOwnPb h.own
  have szpb71 : (m71.blocks pb).size = (m.blocks pb).size := (KmI71.root pb _ plt nOwnPb h.own.root).2.1
  have v0_71 : LV f m71 L33 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    v0_60.kp (KR6'.tr K64' |>.tr K66 |>.tr K67 |>.tr K68 |>.tr K70 |>.tr K71) (by om) (by om)
      (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
        List.getElem?_set_ne (by decide)])
  obtain ⟨m72, R72, v34, I72, K72, n72, -⟩ := live_assign (P := P) (o := orc) (k := k66) (f := f) (L := L33) (b := 6) (i := 12)
    (x := 34) (j := 34 + 1) (b0 := m.next + 34) (rv := .offset (.copy (.var 0)) (.const 8) 1) (v := .ptr pb (off + 8) 0) I71
    (by show L33[34]? = _; rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), lk6 34 (by omega)]; lk) rfl
    (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide), lk6 34 (by omega)]; lk) rfl rfl
    (fun m1 e => by
      have v0' := ((v0_71.eqb (e _ (by om) (by om)) (List.getElem?_set_ne (by decide)) :
        LV f m1 (L33.set 34 m71.next) 0 _ _ _).val 6 13)
      exact rvalue_offset v0'.loc v0'.own v0'.read
        (offset_in 8 (by rw [e pb (by om) (by om)]; exact ownpb71.1) (by rw [e pb (by om) (by om), szpb71]; have := h.fits; omega)))
    rfl
  let L34 := L33.set 34 m71.next
  -- `memcpy(&representation_, &temporary, 24)`, then the temporary's end.
  have K72' := K71.tr K72
  have ownpb72 : m72.Own pb ∧ (m72.blocks pb).size = (m.blocks pb).size := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ownpb71 K72 (by om) (by om); exact ⟨a, by rw [b, szpb71]⟩
  have B30_72 : m72.Own mR.next ∧ (m72.blocks mR.next).size = 24 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ow71 K72 (by om) (by om)
    exact ⟨a, by rw [b, sz71, (ow68.kpG K70 (by om) (by om)).2, sz68, sz67, B30.2]⟩
  have v31_72 : LV f m72 L34 31 m62.next .ptr (.ptr mR.next 0 0) :=
    v31_66.kp (K67.tr K68 |>.tr K70 |>.tr K71 |>.tr K72) (by om) (by om)
      (by rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide)])
  obtain ⟨m73, R73, cp73, out73, K73, kp73, same73, own73, fresh73, nx73, eqo73⟩ := step_memmove (P := P) (o := orc) (k := k66)
    (f := f) (L := L34) (b := 6) (i := 14) (n := 24) nmm rfl
    (ops3 (v34.val 6 14).operand (v31_72.val 6 14).operand (operand_const 24))
    (TbcHeap.Lowered.BoxInt.Mem.Root.canWrite ownpb72.1.root (off + 8)) (B30_72.1.root.canRead 0) (by om)
    (by rw [ownpb72.2]; have := h.fits; omega) (by have := B30_72.2; omega)
  have I73 : Inv [(.ptr pb (off + 8) 0, 24)] (Owns m60 pb off) m m73 (hbN :: L34) :=
    (I72.weaken (rs' := [(.ptr pb (off + 8) 0, 24)]) (own' := Owns m60 pb off) (by simp) (fun _ h => h)).call'
      (KeepsOut.of_keeps (kp73 m.next) ⟨24, by simp, Nat.le_refl _⟩) (fun b _ d => by rw [(same73 b).1]; exact d)
      (fun b le => fresh73 I72.fresh b (by omega)) (fresh73 I72.fresh) (by omega)
  have h30 : L34[30]? = some mR.next := by
    show (((((L6.set 30 mR.next).set 31 m62.next).set 32 m64.next).set 33 m68.next).set 34 m71.next)[30]? = _
    rw [List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide), List.getElem?_set_ne (by decide),
      List.getElem?_set_ne (by decide)]
    exact List.getElem?_set_self (by omega)
  have st74 : P.step orc { mem := m73, made := k66, stack := [F f L34 6 15], status := .running } =
      { mem := m73.endBlock mR.next, made := k66, stack := [F f L34 6 16], status := .running } := step_dead rfl h30
  have I74 := I73.endB mR.next (by om)
  have stRet : P.step orc { mem := m73.endBlock mR.next, made := k66, stack := [F f L34 6 16], status := .running } =
      { mem := (m73.endBlock mR.next).release (F f L34 6 16), made := k66, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have RF : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 35) 0 0], status := .running }
      { mem := (m73.endBlock mR.next).release (F f L34 6 16), made := k66, stack := [], status := .ret none } :=
    (((((((((((((((((R0Y.trans R4).trans RZ).step stBr4).trans R6).step st60).trans RR).step stR).step st62).trans R64).trans
      R66).step st67).step st68).trans R70).step st71).trans R72).trans R73).step st74).step stRet
  refine Reach.done (post := fun r m' => ReallocPost pb off s t cap x m _ r m' ∧ Granted orc r) (r := .ret none) RF ⟨rfl, rfl⟩ ⟨?_, fun _ _ e => by cases e⟩
  -- What `reallocate` leaves.
  obtain ⟨s', hre, rep', heap', cap'⟩ := realloc_ok h.rep (cap := cap) hlen
  have hnL34 : hbN ∉ L34 := Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set (Inv.not_mem_set hnL6
    (by om)) (by om)) (by om)) (by om)) (by om)
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I74.release_but (fr := F f L34 6 16) rfl hnL34
  have aboveF : ∀ b ∈ L34, m.next ≤ b := fun b hb => I74.above b (List.mem_cons_of_mem _ hb)
  have lowF : ∀ b, b < m.next → ((m73.endBlock mR.next).release (F f L34 6 16)).blocks b = m73.blocks b := fun b lt => by
    rw [release_low (fr := F f L34 6 16) aboveF lt, Mem.endBlock_other _ (by om)]
  have NF : ((m73.endBlock mR.next).release (F f L34 6 16)).blocks hbN = m72.blocks hbN := by
    rw [bF, Mem.endBlock_other _ (by om), eqo73 hbN (by om) (by om)]
  have rpbF : ∀ o ty, ((m73.endBlock mR.next).release (F f L34 6 16)).read (.ptr pb o 0) ty = m73.read (.ptr pb o 0) ty :=
    fun o ty => read_of_block_eq (lowF pb plt) o 0 ty
  have rNF : ∀ o ty, ((m73.endBlock mR.next).release (F f L34 6 16)).read (.ptr hbN o 0) ty = m72.read (.ptr hbN o 0) ty :=
    fun o ty => read_of_block_eq NF o 0 ty
  -- The temporary's three fields.
  have KB30 := K70.tr K71 |>.tr K72
  have t0 : m72.read (.ptr mR.next 0 0) .ptr = some (.ptr hbN 0 0) := by
    rw [K72.read _ _ _ _ (by om) (by om), out71 0 .ptr 0 (Or.inl (by simp [MemTy.width])), K70.read _ _ _ _ (by om) (by om),
      out68 0 .ptr 0 (Or.inl (by simp [MemTy.width]))]
    exact rd67
  have t8 : m72.read (.ptr mR.next 8 0) u64 = some (.int ((s.size + x.length : Nat) : Int)) := by
    rw [K72.read _ _ _ _ (by om) (by om), out71 8 u64 0 (Or.inl (by simp [MemTy.width])), K70.read _ _ _ _ (by om) (by om)]
    exact rd68
  have t16 : m72.read (.ptr mR.next 16 0) u64 = some (.int ((cap + heapFlag : Nat) : Int)) := by
    rw [K72.read _ _ _ _ (by om) (by om)]
    exact rd71
  have r8F : ((m73.endBlock mR.next).release (F f L34 6 16)).read (.ptr pb (off + 8) 0) .ptr = some (.ptr hbN 0 0) := by
    rw [rpbF, show off + 8 = off + 8 + 0 by rfl, cp73 0 .ptr 0 (by simp [MemTy.width])]; exact t0
  have r16F : ((m73.endBlock mR.next).release (F f L34 6 16)).read (.ptr pb (off + 16) 0) u64 =
      some (.int ((s.size + x.length : Nat) : Int)) := by
    rw [rpbF, show off + 16 = off + 8 + 8 by omega, cp73 8 u64 0 (by simp [MemTy.width])]; exact t8
  have r24F : ((m73.endBlock mR.next).release (F f L34 6 16)).read (.ptr pb (off + 24) 0) u64 =
      some (.int ((cap + heapFlag : Nat) : Int)) := by
    rw [rpbF, show off + 24 = off + 8 + 16 by omega, cp73 16 u64 0 (by simp [MemTy.width])]; exact t16
  -- The new storage.
  have KC := KR6'.tr K64' |>.tr K66 |>.tr K67 |>.tr K68 |>.tr K70 |>.tr K71 |>.tr K72
  have oN72 : m72.Own hbN ∧ (m72.blocks hbN).size = cap + 1 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ow60 KC (by om) (by om); exact ⟨a, by rw [b, sz60, sN6]⟩
  have kN72 : (m72.blocks hbN).kind = .heap := by rw [KC.kind _ (by om) (by om), kd60, kN6]
  have rN72 : ∀ i, m72.read (.ptr hbN i 0) i8 = m60.read (.ptr hbN i 0) i8 := fun i => KC.read _ _ _ _ (by om) (by om)
  have tlen : (t ++ x).length = t.length + x.length := List.length_append
  have textF : TextAt ((m73.endBlock mR.next).release (F f L34 6 16)) hbN 0 (t ++ x) := by
    refine ⟨fun i hi => ?_, ?_⟩
    · rw [Nat.zero_add, rNF, rN72, out60 i i8 0 (Or.inl (by simp [MemTy.width]; omega))]
      by_cases lt : i < t.length
      · rw [List.getElem_append_left lt]; exact txt6 i lt
      · rw [List.getElem_append_right (by omega)]
        have := txx6 (i - t.length) (by omega)
        rw [show t.length + (i - t.length) = i by omega] at this
        exact this
    · rw [Nat.zero_add, rNF, rN72, tlen, ← sz, show s.size + x.length = s.size + x.length + 0 by rfl]
      rw [sz]; exact rd60
  -- What was freed stays freed.
  have KC2 := K64' |>.tr K66 |>.tr K67 |>.tr K68 |>.tr K70 |>.tr K71 |>.tr K72
  have freedF : ∀ hb', Owns m pb off hb' → (((m73.endBlock mR.next).release (F f L34 6 16)).blocks hb').alive = false := by
    intro hb' ow
    have ow60 : Owns m60 pb off hb' := by unfold Owns at ow ⊢; rw [KmI60.read _ _ _ _ plt id]; exact ow
    have lt := owns_lt hb' ow
    rw [lowF hb' lt, (same73 hb').1]
    exact KC2.dead hb' (by om) (by om) (freedR hb' ow60)
  have hpd : ptrdiffMax = 9223372036854775807 := rfl
  have memF : ((m73.endBlock mR.next).release (F f L34 6 16)).read (.ptr pb off 0) .ptr = m.read (.ptr pb off 0) .ptr := by
    rw [rpbF, out73 off .ptr 0 (Or.inl (by simp [MemTy.width])), (Kp.of_invOwn I72).read pb off 0 .ptr plt nOwnPb]
  refine ⟨s', hbN, hre, ⟨rep', fun c hc => (List.mem_append.1 hc).elim (h.bytes c) (bx8 c), ?_, ?_, ?_, Or.inr ⟨heap',
    by rw [cap']; omega, by rw [cap', hpd]; omega, hbN, by om, r8F, by rw [r16F, tlen, sz], by rw [r24F, cap', Int.natCast_add],
    ⟨?_, ?_, ?_, textF⟩⟩⟩, r8F, by om, freedF, memF, ?_⟩
  · exact Mem.Own.of_block_eq (lowF pb plt) (own73 pb ownpb72.1)
  · rw [lowF pb plt, (same73 pb).2.1, ownpb72.2]; exact h.fits
  · refine ⟨q, ?_, aq⟩
    rw [memF, ← (Kp.of_inv IN : Kp m mN fun _ => False).read pb off 0 .ptr plt id]
    exact rq
  · exact Mem.Own.of_block_eq NF oN72.1
  · rw [NF]; exact kN72
  · rw [NF, oN72.2, cap']
  · refine ⟨kF.weaken' (fun r hr => ?_) owns60, fun hb ow => Or.inr (freedF hb ow), fun b le al => ?_, freshF, nextF⟩
    · simp only [List.mem_singleton] at hr
      subst hr
      exact Or.inl ⟨(.ptr pb off 0, 32), List.mem_singleton_self _, fun qb qoff qt e => by
        cases e; exact ⟨off, 0, rfl, by omega, by omega⟩⟩
    · by_cases e : b = hbN
      · subst e; exact r8F
      · rw [deadF b le e] at al; cases al

/-! ## `reserve(count)` -/

/-- A frame whose call left one block `hb` alive from where it was. -/
private theorem _root_.TbcHeap.Inv.addG {rs : List (Value × Nat)} {own : Nat → Prop} {m0 m1 m2 : Mem} {l : List Nat} {hb : Nat}
    (h : Inv rs own m0 m1 l) (k : KeepsOut m0.next m1 m2 rs own)
    (kd : ∀ b, b < m1.next → (m1.blocks b).alive = false → (m2.blocks b).alive = false)
    (one : ∀ b, m1.next ≤ b → (m2.blocks b).alive = true → b = hb) (fresh : m2.Fresh) (nx : m1.next ≤ m2.next)
    (le : m1.next ≤ hb) (lt : hb < m2.next) : Inv rs own m0 m2 (hb :: l) := by
  refine ⟨fresh, fun b le' al => ?_, h.keeps.trans k, by have := h.next; omega, fun b hb' => ?_, fun b hb' => ?_⟩
  · by_cases lt' : b < m1.next
    · cases e : (m1.blocks b).alive with
      | true => exact List.mem_cons_of_mem _ (h.conf b le' e)
      | false => rw [kd b lt' e] at al; cases al
    · rw [one b (by omega) al]; exact List.mem_cons_self
  · rcases List.mem_cons.1 hb' with rfl | hl
    · have := h.next; omega
    · exact h.above b hl
  · rcases List.mem_cons.1 hb' with rfl | hl
    · exact lt
    · have := h.below b hl; omega

private theorem ops4 {m : Mem} {fr : Frame} {a b c d : Operand} {v w u z : Value} (h1 : m.operand fr a = .ok (m, v))
    (h2 : m.operand fr b = .ok (m, w)) (h3 : m.operand fr c = .ok (m, u)) (h4 : m.operand fr d = .ok (m, z)) :
    m.operands fr [a, b, c, d] = .ok (m, [v, w, u, z]) := by
  simp only [Mem.operands, h1, h2, h3, h4, Res.ok_bind, Res.pure_eq]


/-- A `String` whose block and storage did not change. -/
private theorem StrAt.of_eqs {m m' : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t)
    (e : ∀ b, b = pb ∨ Owns m pb off b → m'.blocks b = m.blocks b) : StrAt m' pb off s t := by
  have ep := e pb (Or.inl rfl)
  have rd : ∀ o ty, m'.read (.ptr pb o 0) ty = m.read (.ptr pb o 0) ty := fun o ty => read_of_block_eq ep o 0 ty
  obtain ⟨q, rq, aq⟩ := h.memory
  refine ⟨h.rep, h.bytes, Mem.Own.of_block_eq ep h.own, by rw [ep]; exact h.fits, ⟨q, by rw [rd]; exact rq, aq⟩, ?_⟩
  rcases h.repr with ⟨hs, ht, tg⟩ | ⟨hs, c1, c2, hb, ne, r8, r16, r24, ht⟩
  · exact Or.inl ⟨hs, ht.of_reads fun o ty => rd o ty, by rw [rd]; exact tg⟩
  · have eh := e hb (Or.inr r8)
    exact Or.inr ⟨hs, c1, c2, hb, ne, by rw [rd]; exact r8, by rw [rd]; exact r16, by rw [rd]; exact r24,
      ⟨Mem.Own.of_block_eq eh ht.own, by rw [eh]; exact ht.heap, by rw [eh]; exact ht.size,
        ht.text.of_reads fun o ty => read_of_block_eq eh o 0 ty⟩⟩

private theorem StrAt.cap_lt {m : Mem} {pb off : Nat} {s : TbcDs.Str} {t : List Char} (h : StrAt m pb off s t) :
    s.bytes.cap < 2 ^ 62 := by
  rcases h.repr with ⟨hs, -⟩ | ⟨-, c1, -⟩
  · rw [h.rep.2.2.1 hs]; simp [TbcDs.Str.inline]
  · exact c1

private theorem capPost {pb off : Nat} {s : TbcDs.Str} {t : List Char} {m1 m' : Mem} {vs : List Value} {r : Outcome}
    (hp : CapacityPost pb off s t m1 vs r m') : r = .ret (some (.int s.bytes.cap)) ∧ Loads m1 m' := by
  rcases r with (_ | _ | _) <;> try exact hp.elim
  rename_i v; rcases v with (_ | v)
  · exact hp.elim
  · exact ⟨by rw [hp.1], hp.2.2⟩

set_option maxHeartbeats 8000000 in
/-- `reserve`'s triple, and under an oracle that `Grants` it throws only where `TbcDs`'s `reserve` traps. -/
theorem reserve_oracle (P : Program) (nf : P.find "malloc" = none) (nm : P.find "memcpy" = none) (nmm : P.find "memmove" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2)
    (found_ab : P.find allocateBytesFn.name = some allocateBytesFn)
    (found_view : P.find viewFn_2.name = some viewFn_2) (found_vs : P.find sizeFn_4.name = some sizeFn_4)
    (found_ve : P.find emptyFn_4.name = some emptyFn_4) (found_vd : P.find dataFn_5.name = some dataFn_5)
    (found_raw : P.find rawFn_2.name = some rawFn_2) (found_rel : P.find releaseFn_2.name = some releaseFn_2)
    (found_cp : P.find capacityFn_2.name = some capacityFn_2) (found_rd : P.find roundedCapacityFn.name = some roundedCapacityFn)
    (found_vn : P.find basic_string_viewFn_2.name = some basic_string_viewFn_2)
    (found_re : P.find reallocateFn_2.name = some reallocateFn_2)
    (spec_view : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_ve : ∀ r p n, Triple P emptyFn_4 (ViewPre r p n) (ViewEmptyPost n))
    (spec_vd : ∀ r p n, Triple P dataFn_5 (ViewPre r p n) (ViewDataPost p))
    (spec_raw : ∀ q, Triple P rawFn_2 (IdPre q) (IdPost q))
    (spec_rel : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off))
    (spec_cp : ∀ pb off s t, Triple P capacityFn_2 (StrPre pb off s t []) (CapacityPost pb off s t))
    (spec_rd : ∀ c, Triple P roundedCapacityFn (RoundedPre c) (RoundedPost c))
    (spec_vn : ∀ r, Triple P basic_string_viewFn_2 (ViewNullPre r) (ViewNullPost r)) :
    ∀ pb off s t c, TripleO P reserveFn_2 (ReservePre pb off s t c)
      (fun o m vs r m' => ReservePost pb off s t c m vs r m' ∧ (s.reserve maximum c ≠ .trap → Granted o r)) := by
  intro pb off s t c orc m vs k ⟨⟨fresh, hvs, h⟩, clt⟩
  show ∃ n r, _ ∧ (ReservePost pb off s t c m vs r _ ∧ (s.reserve maximum c ≠ .trap → Granted orc r))
  subst hvs
  have plt := h.lt fresh
  have caplt := h.cap_lt
  have acc : reserveFn_2.accepts [.ptr pb off 0, .int c] = true := by
    have a1 : u64.admits (.int c) = true := u64_adm clt
    have a0 : MemTy.ptr.admits (.ptr pb off 0) = true := rfl
    simp [Func.accepts, reserveFn_2, a0, a1]
  let f := reserveFn_2
  let mE := (m.allocLocals f.locals [.ptr pb off 0, .int c]).1
  have hE : reserveFn_2.call m [.ptr pb off 0, .int c] k =
      { mem := mE, made := k, stack := [F f (List.range' m.next 8) 0 0], status := .running } := enter_call k acc
  rw [hE]
  have nE : mE.next = m.next + 8 := by rw [enter_next]; rfl
  have I0 : Inv [] (fun _ => False) m mE (List.range' m.next 8) := Inv.enter fresh
  have v0 : LV f mE (List.range' m.next 8) 0 (m.next + 0) .ptr (.ptr pb off 0) := Val.retarget (enter_param (m := m) rfl rfl) rfl rfl
  have v1 : LV f mE (List.range' m.next 8) 1 (m.next + 1) u64 (.int c) := Val.retarget (enter_param (m := m) rfl rfl) rfl rfl
  have lowE : ∀ b, b < m.next → mE.blocks b = m.blocks b := fun b lt => enter_low lt
  have owns_lt : ∀ hb, Owns m pb off hb → hb < m.next := fun hb ow => own_lt (h.owns ow).2.own fresh
  -- `count` into local 2, `capacity()` into local 3.
  obtain ⟨mA, RA, v2A, IA, KA, nA, eA⟩ := live_assign (P := P) (o := orc) (k := k) (f := f) (L := List.range' m.next 8)
    (b := 0) (i := 0) (x := 2) (j := 2) (b0 := m.next + 2) (rv := .use (.copy (.var 1))) (v := .int c) I0 (by lk) rfl (by lk)
    rfl rfl (fun m1 e => rvalue_use ((v1.eqb (e _ (by om) (by om)) (by lk) :
      LV f m1 ((List.range' m.next 8).set 2 mE.next) 1 _ _ _).val 0 1).operand) (u64_adm clt)
  let L2 := (List.range' m.next 8).set 2 mE.next
  obtain ⟨mB, kB, RB, v3B, IB, KB, nB⟩ := live_call (P := P) (o := orc) (k := k) (f := f) (L := L2) (b := 0) (i := 2)
    (x := 3) (j := 3) (b0 := m.next + 3) (ty := u64) (y := 0) (u := .int s.bytes.cap) IA (by lk) rfl (by lk) rfl rfl
    (v0.kp KA (by om) (by om) (by lk)) (by decide) (by om) (by om) found_cp (spec_cp pb off s t)
    (fun m1 fr e => ⟨fr, rfl, h.of_eqs fun b hb => by
      have lt : b < m.next := by rcases hb with rfl | ow; exact plt; exact owns_lt b ow
      rw [e b (by om) (by om), eA b (by om) (by om), lowE b lt]⟩)
    (fun _ _ _ hp => capPost hp) (u64_adm (by omega))
  let L3 := L2.set 3 mA.next
  obtain ⟨mC, RC, v4C, IC, KC, nC, -⟩ := live_assign (P := P) (o := orc) (k := kB) (f := f) (L := L3) (b := 0) (i := 4)
    (x := 4) (j := 4) (b0 := m.next + 4) (rv := .binop .lt ⟨64, false⟩ (.copy (.var 3)) (.copy (.var 2)))
    (v := .int (if s.bytes.cap < c then 1 else 0)) IB (by lk) rfl (by lk) rfl rfl
    (fun m1 e => rvalue_binop' ((v3B.eqb (e _ (by om) (by om)) (by lk) : LV f m1 (L3.set 4 mB.next) 3 _ _ _).val 0 5).int
      (((v2A.kp KB (by om) (by om) (by lk) : LV f mB L3 2 _ _ _).eqb (e _ (by om) (by om)) (by lk) :
        LV f m1 (L3.set 4 mB.next) 2 _ _ _).val 0 5).int (lt_eval (by omega) clt))
    (by split <;> rfl)
  let L4 := L3.set 4 mB.next
  have stBr : P.step orc { mem := mC, made := kB, stack := [F f L4 0 6], status := .running } =
      { mem := mC, made := kB, stack := [F f L4 (if s.bytes.cap < c then 1 else 2) 0], status := .running } := by
    rw [step_branch' rfl (v4C.val 0 6).int]
    by_cases e : s.bytes.cap < c <;> simp [e] <;> rfl
  have R0C : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 8) 0 0], status := .running }
      { mem := mC, made := kB, stack := [F f L4 (if s.bytes.cap < c then 1 else 2) 0], status := .running } :=
    ((RA.trans RB).trans RC).step stBr
  have KmC : Kp m mC (fun _ => False) := Kp.of_inv IC
  by_cases big : s.bytes.cap < c
  rotate_left
  · -- Within the capacity: it returns.
    rw [if_neg big] at R0C
    have stR : P.step orc { mem := mC, made := kB, stack := [F f L4 2 0], status := .running } =
        { mem := mC.release (F f L4 2 0), made := kB, stack := [], status := .ret none } := step_ret_none' rfl
    obtain ⟨kF, freshF, deadF, nextF⟩ := IC.release (fr := F f L4 2 0) rfl
    refine Reach.done (post := fun r m' => ReservePost pb off s t c m _ r m' ∧ (s.reserve maximum c ≠ .trap → Granted orc r)) (r := .ret none) (R0C.step stR) ⟨rfl, rfl⟩ ⟨⟨s, ?_, h.keep fresh (Kp.of_keepsAll kF.all nextF),
      (Kp.of_keepsAll (e := fun _ => False) kF.all nextF).read pb off 0 .ptr plt id,
      Or.inl ⟨by omega, Loads.of_all kF.all freshF nextF deadF⟩⟩, fun _ _ _ e => by cases e⟩
    unfold TbcDs.Str.reserve; rw [if_pos (by omega)]
  rw [if_pos big] at R0C
  -- `reallocate(roundedCapacity(count), {})`.
  have nB' := KB.next
  obtain ⟨mD, stD, s5D, ID, KD, nD⟩ := live_only (P := P) (o := orc) (k := kB) (f := f) (L := L4) (b := 1) (i := 0) (x := 5)
    (j := 5) (b0 := m.next + 5) (ty := u64) IC (by lk) rfl (by lk) rfl
  let L5 := L4.set 5 mC.next
  have KAD := KB.tr KC |>.tr KD
  have v1D : LV f mD L5 1 (m.next + 1) u64 (.int c) := v1.kp (KA.tr KAD) (by om) (by om) (by lk)
  obtain ⟨nR, rR, mR, hpR, haR⟩ := call_rule (o := orc) (s := { mem := mD, made := kB, stack := [F f L5 1 1], status := .running })
    (spec_rd c) rfl rfl rfl (ops1 (v1D.val 1 1).operand) found_rd ⟨ID.fresh, rfl, clt⟩
  have R0D : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 8) 0 0], status := .running }
      { mem := mD, made := kB, stack := [F f L5 1 1], status := .running } := R0C.step stD
  rcases rR with ((_ | vR) | _ | eR) <;> try exact hpR.elim
  rotate_left
  · -- Past the maximum: `std::bad_array_new_length`.
    obtain ⟨rfl, tr, u⟩ := hpR
    have hs := haR.unwind_eq
    rw [unwindInto_out (by rfl)] at hs
    have IR : Inv [] (fun _ => False) m mR L5 := ID.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next
    obtain ⟨kF, freshF, deadF, nextF⟩ := IR.release (fr := F f L5 1 1) rfl
    have htr : s.reserve maximum c = .trap := by unfold TbcDs.Str.reserve; rw [if_neg (by omega), tr]; rfl
    exact Reach.done (post := fun r m' => ReservePost pb off s t c m _ r m' ∧ (s.reserve maximum c ≠ .trap → Granted orc r)) (r := .unwind "std::bad_array_new_length") (R0D.trans ⟨nR, hs⟩) ⟨rfl, rfl⟩
      ⟨⟨Or.inl ⟨rfl, htr⟩, h.keep fresh (Kp.of_keepsAll kF.all nextF), kF.all, freshF, deadF, nextF⟩, fun h' => absurd htr h'⟩
  obtain ⟨r, hr, rfl, u⟩ := hpR
  have cr := TbcDs.Str.rounded_ge hr
  have rlt : r < 2 ^ 62 := by
    unfold TbcDs.Str.rounded at hr
    split at hr
    · cases hr
    · cases hr; simp [maximum] at *; omega
  obtain ⟨kR, RR⟩ := After.reach haR
  have uN := u.next
  obtain ⟨m6, hw6, v5_6, o6, n6, f6, a6⟩ :=
    (s5D.kpG (Kp.of_blocks (e := fun _ => False) (fun b lt _ => u.low b lt) u.next) (by om) (by om) rfl |>.retarget rfl rfl :
      Slot mR (F f L5 1 1) 5 mC.next u64).store (v := .int r) (u64_adm (by omega))
  have st6 : P.step orc { mem := mR, made := kR, stack := [F f L5 1 1], status := .ret (some (.int r)) } =
      { mem := m6, made := kR, stack := [F f L5 1 2], status := .running } := step_resume_some rfl hw6
  have I6 : Inv [] (fun _ => False) m m6 L5 :=
    (ID.call (KeepsOut.of_eq u.low) u.gone u.fresh u.next).local_ (fun b lt => o6 b (by om)) (f6 u.fresh) a6
      (Nat.le_of_eq n6.symm)
  have K6 : Kp mD m6 (· = mC.next) :=
    (Kp.of_blocks (e := fun _ => False) (fun b lt _ => u.low b lt) u.next).tr
      (Kp.of_blocks (e := (· = mC.next)) (fun b _ ne => o6 b ne) (Nat.le_of_eq n6.symm)) |>.mono fun b _ h => h.resolve_left id
  -- `std::string_view{}` into local 6.
  obtain ⟨m7, st7, ow7, sz7, -, I7, K7, n7, -⟩ := live_obj (P := P) (o := orc) (k := kR) (f := f) (L := L5) (b := 1) (i := 2)
    (x := 6) (j := 6) (b0 := m.next + 6) (n := 16) I6 (by lk) rfl (by lk) rfl
  obtain ⟨m8, R8, v7_8, I8, K8, n8, -⟩ := live_assign (P := P) (o := orc) (k := kR) (f := f) (L := L5.set 6 m6.next) (b := 1)
    (i := 3) (x := 7) (j := 7) (b0 := m.next + 7) (rv := .use (.addr 6)) (v := .ptr m6.next 0 0) I7 (by lk) rfl (by lk) rfl
    rfl (fun m1 _ => rvalue_addr (by lk)) rfl
  let L7 := (L5.set 6 m6.next).set 7 m7.next
  have o8 : m8.Own m6.next ∧ (m8.blocks m6.next).size = 16 := by
    obtain ⟨a, b⟩ := Mem.Own.kpG ow7 K8 (by om) (by om); exact ⟨a, by rw [b, sz7]⟩
  obtain ⟨n9, r9, m9, hp9, ha9⟩ := call_rule (o := orc) (s := { mem := m8, made := kR, stack := [F f L7 1 5], status := .running })
    (spec_vn (.ptr m6.next 0 0)) rfl rfl rfl (ops1 (v7_8.val 1 5).operand) found_vn
    ⟨I8.fresh, rfl, TbcHeap.Lowered.BoxInt.Mem.Root.canWrite o8.1.root 0, fun _ _ _ e => by
      cases e; show 0 + 16 ≤ (m8.blocks m6.next).size; rw [o8.2]; omega⟩
  rcases r9 with ((_ | _) | _ | _) <;> try exact hp9.elim
  obtain ⟨r90, r98, W9⟩ := hp9
  obtain ⟨k9, R9⟩ := After.reach ha9
  have st9 : P.step orc { mem := m9, made := k9, stack := [F f L7 1 5], status := .ret none } =
      { mem := m9, made := k9, stack := [F f L7 1 6], status := .running } := step_resume (args := [.copy (.var 7)]) rfl
  have K9 : Kp m8 m9 (· = m6.next) := Kp.of_keeps W9.keeps (Nat.le_refl _) (fun b' _ ne _ _ _ e => by cases e; exact ne) W9.next
  have I9 : Inv [] (fun _ => False) m m9 L7 :=
    I8.call' (KeepsOut.of_all fun _ _ => TbcHeap.Lowered.BoxInt.Keeps.away (W9.keeps.mono I8.next)
      fun _ _ _ e => by cases e; om) (fun b' lt d => W9.keeps.dead b' lt d) W9.dead W9.fresh W9.next
  have o9 : m9.Own m6.next := W9.keeps.own _ (by om) o8.1
  have KmC9 : Kp m m9 (fun _ => False) := Kp.of_inv I9
  have h9 : StrAt m9 pb off s t := h.keep fresh KmC9
  have nK9 := K9.next
  have K69 := K7.tr K8 |>.tr K9
  have v0_9 : LV f m9 L7 0 (m.next + 0) .ptr (.ptr pb off 0) :=
    v0.kp (KA.tr KAD |>.tr K6 |>.tr K69) (by om) (by om) (by lk)
  have v5_9 : LV f m9 L7 5 mC.next u64 (.int r) := (LV.of_val v5_6).kp K69 (by om) (by om) (by lk)
  have ev9 : m9.operands (F f L7 1 6) [.copy (.var 0), .copy (.var 5), .copy (.«at» 7 0 .ptr), .copy (.«at» 7 8 u64)] =
      .ok (m9, [.ptr pb off 0, .int r, .null, .int ((0 : Nat) : Int)]) :=
    ops4 (v0_9.val 1 6).operand (v5_9.val 1 6).operand (op_at ((v7_8.kp K9 (by om) (by om) rfl).val 1 6) o9 r90)
      (op_at ((v7_8.kp K9 (by om) (by om) rfl).val 1 6) o9 r98)
  obtain ⟨n10, r10, m10, ⟨hp10, granted⟩, ha10⟩ := call_rule_oracle (o := orc)
    (s := { mem := m9, made := k9, stack := [F f L7 1 6], status := .running })
    (reallocate_oracle P nf nm nmm found_a2 found_ab found_view found_vs found_ve found_vd found_raw found_rel spec_view spec_vs
      spec_ve spec_vd spec_raw spec_rel pb off s t r .null []) rfl rfl rfl ev9 found_re
    ⟨⟨I9.fresh, rfl, h9⟩, by simp; have := h.rep.1; have := h.rep.2.1; omega, rlt, ⟨rfl, (fun _ hc => by cases hc), Or.inl rfl⟩⟩
  have R09 : Reach P orc { mem := mE, made := k, stack := [F f (List.range' m.next 8) 0 0], status := .running }
      { mem := m9, made := k9, stack := [F f L7 1 6], status := .running } :=
    ((((R0D.trans RR).step st6).step st7).trans R8).trans R9 |>.step st9
  rcases r10 with ((_ | _) | _ | e10) <;> try exact hp10.elim
  rotate_left
  · -- `malloc` gave null.
    obtain ⟨rfl, hS, kA, fr10, dead10, nx10⟩ := hp10
    have hs := ha10.unwind_eq
    rw [unwindInto_out (by rfl)] at hs
    have I10 : Inv [] (fun _ => False) m m10 L7 := I9.call (KeepsOut.of_all kA) dead10 fr10 nx10
    obtain ⟨kF, freshF, deadF, nextF⟩ := I10.release (fr := F f L7 1 6) rfl
    refine Reach.done (post := fun r m' => ReservePost pb off s t c m _ r m' ∧ (s.reserve maximum c ≠ .trap → Granted orc r)) (r := .unwind "std::bad_alloc") (R09.trans ⟨n10, hs⟩) ⟨rfl, rfl⟩
      ⟨⟨Or.inr ⟨rfl, big, ?_⟩, h.keep fresh (Kp.of_keepsAll kF.all nextF), kF.all, freshF, deadF, nextF⟩, fun _ => granted⟩
    obtain ⟨s', hre, -⟩ := realloc_ok h.rep (x := []) (cap := r) (by simp; have := h.rep.1; have := h.rep.2.1; omega)
    unfold TbcDs.Str.reserve; rw [if_neg (by omega), hr, Res.ok_bind, hre]; nofun
  obtain ⟨s', hb, hre, hS, ow10, le10, freed10, mem10, Rw⟩ := hp10
  have hS' : StrAt m10 pb off s' t := by simpa using hS
  obtain ⟨k10, R10⟩ := After.reach ha10
  have st11 : P.step orc { mem := m10, made := k10, stack := [F f L7 1 6], status := .ret none } =
      { mem := m10, made := k10, stack := [F f L7 1 7], status := .running } :=
    step_resume (args := [.copy (.var 0), .copy (.var 5), .copy (.«at» 7 0 .ptr), .copy (.«at» 7 8 u64)]) rfl
  have len5 : 7 < L5.length := by
    have e : L5[7]? = some (m.next + 7) := by lk
    rcases Nat.lt_or_ge 7 L5.length with h' | h'
    · exact h'
    · rw [List.getElem?_eq_none h'] at e; cases e
  have h6 : L7[6]? = some m6.next := by
    show ((L5.set 6 m6.next).set 7 m7.next)[6]? = _
    rw [List.getElem?_set_ne (by decide)]
    exact List.getElem?_set_self (by omega)
  have st12 : P.step orc { mem := m10, made := k10, stack := [F f L7 1 7], status := .running } =
      { mem := m10.endBlock m6.next, made := k10, stack := [F f L7 1 8], status := .running } := step_dead rfl h6
  have st13 : P.step orc { mem := m10.endBlock m6.next, made := k10, stack := [F f L7 1 8], status := .running } =
      { mem := m10.endBlock m6.next, made := k10, stack := [F f L7 2 0], status := .running } := step_goto' rfl
  have st14 : P.step orc { mem := m10.endBlock m6.next, made := k10, stack := [F f L7 2 0], status := .running } =
      { mem := (m10.endBlock m6.next).release (F f L7 2 0), made := k10, stack := [], status := .ret none } :=
    step_ret_none' rfl
  have owns9 : ∀ b, Owns m9 pb off b → Owns m pb off b := fun b ow => by
    unfold Owns at ow ⊢; rw [← KmC9.read _ _ _ _ plt id]; exact ow
  have hblt : hb < m10.next := own_lt (hS'.owns ow10).2.own Rw.fresh
  have I10 : Inv [(.ptr pb off 0, 32)] (Owns m pb off) m m10 (hb :: L7) :=
    (I9.weaken (rs' := [(.ptr pb off 0, 32)]) (own' := Owns m pb off) (by simp) (fun _ h => h.elim)).addG
      ((Rw.keeps.mono I9.next).weaken (fun r hr => ⟨r.2, hr, Nat.le_refl _⟩) owns9) (fun b lt d => Rw.keeps.dead b lt d)
      (fun b le al => by
        have ow := Rw.new b le al
        unfold Owns at ow ow10; rw [ow10] at ow; cases ow; rfl)
      Rw.fresh Rw.next le10 hblt
  have I11 := I10.endB m6.next (by om)
  have hnL7 : hb ∉ L7 := fun hm => by have := I9.below hb hm; omega
  obtain ⟨kF, freshF, deadF, nextF, bF⟩ := I11.release_but (fr := F f L7 2 0) rfl hnL7
  have aboveF : ∀ b ∈ L7, m.next ≤ b := fun b hb' => I11.above b (List.mem_cons_of_mem _ hb')
  have lowF : ∀ b, b < m.next → ((m10.endBlock m6.next).release (F f L7 2 0)).blocks b = m10.blocks b := fun b lt => by
    rw [release_low (fr := F f L7 2 0) aboveF lt, Mem.endBlock_other _ (by om)]
  have hbF : ((m10.endBlock m6.next).release (F f L7 2 0)).blocks hb = m10.blocks hb := by
    rw [bF, Mem.endBlock_other _ (by om)]
  have owF : Owns ((m10.endBlock m6.next).release (F f L7 2 0)) pb off hb := by
    unfold Owns; rw [read_of_block_eq (lowF pb plt)]; exact ow10
  refine Reach.done (post := fun r m' => ReservePost pb off s t c m _ r m' ∧ (s.reserve maximum c ≠ .trap → Granted orc r)) (r := .ret none) (((((R09.trans R10).step st11).step st12).step st13).step st14) ⟨rfl, rfl⟩
    ⟨⟨s', ?_, hS'.of_eqs fun b hb' => ?_, by rw [read_of_block_eq (lowF pb plt), mem10, KmC9.read _ _ _ _ plt id],
      Or.inr ⟨big, ⟨kF, fun hb' ow => Or.inr ?_, fun b le al => ?_, freshF, nextF⟩, fun hb' ow => ?_, hb, owF,
        by have := I9.next; omega⟩⟩, fun _ _ _ e => by cases e⟩
  · unfold TbcDs.Str.reserve; rw [if_neg (by omega), hr]; exact hre
  · rcases hb' with rfl | ow
    · exact lowF b plt
    · unfold Owns at ow ow10; rw [ow10] at ow; cases ow; exact hbF
  · rw [lowF hb' (owns_lt hb' ow)]; exact freed10 hb' (by unfold Owns at ow ⊢; rw [KmC9.read _ _ _ _ plt id]; exact ow)
  · by_cases e : b = hb
    · subst e; exact owF
    · rw [deadF b le e] at al; cases al
  · rw [lowF hb' (owns_lt hb' ow)]; exact freed10 hb' (by unfold Owns at ow ⊢; rw [KmC9.read _ _ _ _ plt id]; exact ow)

theorem reallocate_correct (P : Program) (nf : P.find "malloc" = none) (nm : P.find "memcpy" = none) (nmm : P.find "memmove" = none)
    (found_a2 : P.find allocateFn_2.name = some allocateFn_2)
    (found_ab : P.find allocateBytesFn.name = some allocateBytesFn)
    (found_view : P.find viewFn_2.name = some viewFn_2) (found_vs : P.find sizeFn_4.name = some sizeFn_4)
    (found_ve : P.find emptyFn_4.name = some emptyFn_4) (found_vd : P.find dataFn_5.name = some dataFn_5)
    (found_raw : P.find rawFn_2.name = some rawFn_2) (found_rel : P.find releaseFn_2.name = some releaseFn_2)
    (spec_view : ∀ r pb off s t, Triple P viewFn_2 (ViewOfPre r pb off s t) (ViewOfPost r pb off s t))
    (spec_vs : ∀ r p n, Triple P sizeFn_4 (ViewPre r p n) (ViewSizePost n))
    (spec_ve : ∀ r p n, Triple P emptyFn_4 (ViewPre r p n) (ViewEmptyPost n))
    (spec_vd : ∀ r p n, Triple P dataFn_5 (ViewPre r p n) (ViewDataPost p))
    (spec_raw : ∀ q, Triple P rawFn_2 (IdPre q) (IdPost q))
    (spec_rel : ∀ pb off s t, Triple P releaseFn_2 (StrPre pb off s t []) (ReleasePost pb off)) :
    ∀ pb off s t cap p x, Triple P reallocateFn_2 (ReallocPre pb off s t cap p x) (ReallocPost pb off s t cap x) :=
  fun pb off s t cap p x => (reallocate_oracle P nf nm nmm found_a2 found_ab found_view found_vs found_ve found_vd found_raw
    found_rel spec_view spec_vs spec_ve spec_vd spec_raw spec_rel pb off s t cap p x).triple fun _ _ _ _ _ h => h.1

end TbcHeap.Lowered.StringInt
